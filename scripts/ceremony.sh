#!/usr/bin/env bash
# scripts/ceremony.sh status | selftest <set> <name> | rekey <set> | cancel <set> | live-proof
#
#   status    per key set: plaintext or split, threshold, custodians, what
#             Vault reports, a rekey in progress. Never a share.
#   selftest  one custodian decrypts their own share and learns whether it
#             is a valid share. Nothing is sent to Vault.
#   rekey     split a set across the pinned custodians (2 of 3 by default)
#             with PGP and -verify. The new shares take effect only after
#             <threshold> custodians prove theirs to Vault; any failure
#             before that cancels the rekey and the old key stays valid.
#             Old key: the plaintext file, or (a handover) the custodians of
#             the current split, BY=name,name.
#   cancel    cancel a rekey in progress; the current keys stay valid.
#   live-proof  rebuild root on vault-s, seal it, unseal it, revoke root:
#             the split works for real (custodians twice).
#
# <set>: seal (vault-s unseal keys) or vault (cluster recovery keys).
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"

cmd=${1:-status}
set_arg() {
  ceremony_key_field "${1:-}" >/dev/null || exit 64
  printf '%s' "$1"
}

status() {
  local set st m vs rk
  echo "ceremony mode: $(ceremony_switch) (threshold $(ceremony_threshold))"
  echo "seal mode: $(seal_mode) (vault-s reports $(seal_reported); the seal set is its $(seal_set_role) keys)"
  if [ -s "$VDNC_CUSTODIAN_DIR/fingerprints" ]; then
    echo "custodians (share order):"
    while read -r name fpr; do
      printf '  %-10s %s  %s\n' "$name" "${fpr:0:16}" "$(custodian_has_secret "$name" && echo "private key on this Mac" || echo "public key only")"
    done <"$VDNC_CUSTODIAN_DIR/fingerprints"
    custodian_check_all >/dev/null 2>&1 && echo "  every public key matches its pin" || echo "  A PUBLIC KEY DOES NOT MATCH ITS PIN (make ceremony-rekey will refuse)"
  else
    echo "custodians: none pinned (make custodian-keygen NAME=...)"
  fi
  for set in seal vault; do
    st=$(ceremony_state "$set")
    printf '%s: %s' "$set" "$st"
    m="$VDNC_CEREMONY_DIR/$set/manifest.json"
    [ "$st" = ceremony ] && printf ', %s of %s, custodians %s, since %s' \
      "$(jq -r .threshold "$m")" "$(jq -r .shares "$m")" "$(jq -r '[.custodians[].name] | join(",")' "$m")" "$(jq -r .rekeyed_at "$m")"
    echo
    if ceremony_node "$set" 2>/dev/null && vs=$(vault_json 2>/dev/null); then
      ceremony_auth "$set" 2>/dev/null || true
      echo "  Vault says: $(jq -r '"\(.t) of \(.n)\(if .recovery_seal then " (recovery keys)" else "" end), sealed=\(.sealed)"' <<<"$vs")"
      rk=$(vault_get "$(ceremony_api "$set")/init" 2>/dev/null) || true
      jq -e '.started' <<<"$rk" >/dev/null 2>&1 && echo "  A REKEY IS IN PROGRESS (verification required: $(jq -r .verification_required <<<"$rk")); make ceremony-cancel SET=$set"
      jq -e '.errors' <<<"$rk" >/dev/null 2>&1 && echo "  THE $(ceremony_token_name "$set") TOKEN MAY NOT CALL $(ceremony_api "$set") (Vault 2.2 authenticates rekey and generate-root; see docs/bootstrap-ceremony.md)"
      unset VAULT_TOKEN
    fi
    [ -d "$VDNC_CEREMONY_DIR/$set.pending" ] && echo "  pending shares from an unfinished rekey: ${VDNC_CEREMONY_DIR#"$VDNC_ROOT"/}/$set.pending"
  done
  return 0
}

selftest() { # <set> <name>
  local set name dir s
  set=$(set_arg "${1:-}")
  name=${2:?Usage: ceremony.sh selftest <set> <name>}
  dir="$VDNC_CEREMONY_DIR/$set"
  [ -d "$VDNC_CEREMONY_DIR/$set.pending" ] && dir="$VDNC_CEREMONY_DIR/$set.pending"
  s=$(share_decrypt "$dir" "$name") || return 1
  echo "selftest $set/$name: decrypts, valid share ($(if [[ "$s" =~ ^[0-9a-f]+$ ]]; then echo $((${#s} / 2)); else printf '%s' "$s" | base64 -d | wc -c | tr -d ' '; fi) bytes)"
  unset s
}

cancel() { # <set>
  local set api nonce
  set=$(set_arg "${1:-}")
  api=$(ceremony_api "$set")
  ceremony_node "$set"
  ceremony_auth "$set"
  nonce=$(vault_get "$api/init" | jq -r '.nonce // empty')
  if [ -n "$nonce" ]; then
    printf '{"nonce":"%s"}' "$nonce" | vault_call DELETE "$api/init" >/dev/null
    echo "ceremony: $set rekey cancelled; the current keys stay valid"
  else
    echo "ceremony: no $set rekey in progress"
  fi
  rm -rf "$VDNC_CEREMONY_DIR/$set.pending"
}

# set, api, nonce, pending and committed are global: the EXIT trap reads them
# after rekey() has returned.
rekey() { # <set>
  local st n t keys init_resp resp vnonce name i old want got backup s
  set=$(set_arg "${1:-}")
  api=$(ceremony_api "$set")
  ceremony_require_on
  ceremony_guard
  st=$(ceremony_state "$set")
  case "$st" in plaintext | ceremony) ;; *)
    echo "ceremony: the $set key set is '$st'; nothing to rekey" >&2
    return 1
    ;;
  esac
  custodian_check_all
  n=$(custodian_names | wc -l | tr -d ' ')
  t=$(ceremony_threshold)
  [ "$t" -ge 2 ] && [ "$t" -le "$n" ] || {
    echo "ceremony: threshold $t does not fit $n custodians" >&2
    return 1
  }
  backup=$(ceremony_backup_gate "$set")
  echo "ceremony: fallback backup $backup"
  pending="$VDNC_CEREMONY_DIR/$set.pending"
  [ ! -e "$pending" ] || {
    echo "ceremony: ${pending#"$VDNC_ROOT"/} exists from an unfinished rekey; make ceremony-cancel SET=$set first" >&2
    return 1
  }
  ceremony_node "$set"
  ceremony_auth "$set"
  vault_get "$api/init" | jq -e '.started | not' >/dev/null || {
    echo "ceremony: Vault already has a $set rekey in progress; make ceremony-cancel SET=$set" >&2
    return 1
  }

  # Public keys in share order.
  keys=$(for name in $(custodian_names); do jq -Rs . <"$VDNC_CUSTODIAN_DIR/$name/public.b64"; done | jq -s -c .)
  init_resp=$(jq -n -c --argjson k "$keys" --argjson n "$n" --argjson t "$t" \
    '{secret_shares: $n, secret_threshold: $t, pgp_keys: $k, require_verification: true}' |
    vault_call PUT "$api/init") || {
    echo "ceremony: Vault refused to start the rekey: $(jq -r '.errors | join("; ")' <<<"$init_resp" 2>/dev/null)" >&2
    return 1
  }
  nonce=$(jq -r .nonce <<<"$init_resp")
  # From here until Vault confirms the verification, any exit cancels: the
  # old key stays valid and nobody can be locked out.
  committed=no
  trap 'if [ "$committed" = no ]; then printf "{\"nonce\":\"%s\"}" "$nonce" | vault_call DELETE "$api/init" >/dev/null 2>&1 || true; rm -rf "$pending"; echo "ceremony: rekey CANCELLED; the current $set keys stay valid" >&2; fi' EXIT
  echo "ceremony: $set rekey started ($t of $n, PGP, verification required)"

  # Authorise with the current key.
  if [ "$st" = plaintext ]; then
    old=$(jq -r --arg f "$(ceremony_key_field "$set")" '.[$f][0]' "$VDNC_STATE/$set-init.json")
    resp=$(printf '{"key":"%s","nonce":"%s"}' "$old" "$nonce" | vault_call PUT "$api/update") || {
      unset old
      echo "ceremony: the current key was refused: $(jq -r '.errors | join("; ")' <<<"$resp" 2>/dev/null)" >&2
      return 1
    }
    unset old
  else
    ceremony_submit "$VDNC_CEREMONY_DIR/$set" "$api/update" "$nonce" \
      "$(jq -r .threshold "$VDNC_CEREMONY_DIR/$set/manifest.json")" '.complete == true'
    resp=$CEREMONY_LAST
  fi
  jq -e '.complete == true' <<<"$resp" >/dev/null || {
    echo "ceremony: Vault did not return the new shares" >&2
    return 1
  }

  # Save the ciphertext before anything else can fail.
  mkdir -p "$pending"
  chmod 700 "$VDNC_CEREMONY_DIR" "$pending"
  i=0
  for name in $(custodian_names); do
    jq -r --argjson i "$i" '.keys_base64[$i]' <<<"$resp" >"$pending/$name.share.b64"
    i=$((i + 1))
  done
  jq -e '.verification_required == true' <<<"$resp" >/dev/null || {
    committed=yes
    echo "ceremony: Vault did not require verification; the shares in ${pending#"$VDNC_ROOT"/} ARE the keys now. Do not delete them." >&2
    return 1
  }
  vnonce=$(jq -r .verification_nonce <<<"$resp")

  # Vault encrypted share i to the key we pinned as custodian i.
  want=$(custodian_names | while read -r name; do custodian_pinned "$name"; done | paste -sd, -)
  got=$(jq -r '.pgp_fingerprints | map(ascii_downcase) | join(",")' <<<"$resp")
  [ "$want" = "$got" ] || {
    echo "ceremony: Vault encrypted the shares to other keys than the pinned ones" >&2
    return 1
  }
  echo "ceremony: shares encrypted to the pinned keys, in order"

  # Every custodian, not only the ones who verify, proves their share opens.
  for name in $(custodian_names); do
    s=$(share_decrypt "$pending" "$name") || {
      echo "ceremony: $name cannot open their share" >&2
      return 1
    }
    unset s
    echo "ceremony: $name's share decrypts and is valid"
  done

  # Vault applies the new shares only now, once t of them come back.
  ceremony_submit "$pending" "$api/verify" "$vnonce" "$t" '.complete == true'
  committed=yes
  trap - EXIT

  jq -n --arg set "$set" --argjson n "$n" --argjson t "$t" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg backup "$backup" --argjson c "$(custodian_names | while read -r name; do
      jq -n --arg n "$name" --arg f "$(custodian_pinned "$name")" '{name: $n, fingerprint: $f}'
    done | jq -s -c .)" \
    '{set: $set, shares: $n, threshold: $t, custodians: $c, rekeyed_at: $at, fallback_backup: $backup}' >"$pending/manifest.json"
  if [ -d "$VDNC_CEREMONY_DIR/$set" ]; then
    mv "$VDNC_CEREMONY_DIR/$set" "$VDNC_CEREMONY_DIR/$set.superseded-$(date -u +%Y%m%dT%H%M%SZ)"
  fi
  mv "$pending" "$VDNC_CEREMONY_DIR/$set"
  if [ "$st" = plaintext ]; then
    local tmp
    tmp=$(mktemp "$VDNC_STATE/$set-init.pending.XXXXXX")
    jq 'del(.unseal_keys_b64, .unseal_keys_hex, .recovery_keys_b64, .recovery_keys_hex)' "$VDNC_STATE/$set-init.json" >"$tmp"
    mv "$tmp" "$VDNC_STATE/$set-init.json"
    chmod 600 "$VDNC_STATE/$set-init.json"
  fi
  echo "ceremony: $set is now $t of $n; the old key no longer works and was removed from ${VDNC_STATE#"$VDNC_ROOT"/}/$set-init.json"
  echo "ceremony: Vault says $(vault_json | jq -r '"\(.t) of \(.n)"')"
}

# Rung 8: rebuild root on vault-s with two custodians, seal vault-s, unseal
# it with custodians, revoke root. The cluster keeps serving throughout.
live_proof() {
  local n
  ceremony_require_on
  [ "$(seal_mode)" = shamir ] || {
    echo "ceremony: vault-s runs on SoftHSM: custodians no longer unseal it. make hsm-proof restarts it unattended; make root-regen CLUSTER=seal proves the recovery shares." >&2
    return 1
  }
  [ "$(ceremony_state seal)" = ceremony ] || {
    echo "ceremony: vault-s's keys are not split yet" >&2
    return 1
  }
  for n in $VDNC_CLUSTER_NODES; do
    vault_node "$n"
    vault_json | jq -e '.sealed == false' >/dev/null || {
      echo "ceremony: $n is not unsealed; fix that before sealing vault-s" >&2
      return 1
    }
  done
  echo "== 1. rebuild root on vault-s (two custodians)"
  "$VDNC_ROOT/scripts/root-regen.sh" seal
  echo "== 2. seal vault-s"
  vault_node "$VDNC_SEAL_NODE"
  VAULT_TOKEN=$(cat "$VDNC_STATE/root-seal") vault operator seal
  vault_cluster
  vault_json | jq -e '.sealed == false' >/dev/null && echo "ceremony: vault-s sealed; the cluster still serves"
  echo "== 3. unseal vault-s (two custodians)"
  "$VDNC_ROOT/scripts/vault-unseal.sh" || {
    echo "ceremony: vault-s did not unseal. The cluster keeps serving while no node restarts. Try other custodians (make unseal); the way back is the backup in the manifest." >&2
    return 1
  }
  echo "== 4. revoke root"
  "$VDNC_ROOT/scripts/root-regen.sh" --revoke seal
  echo "ceremony: live proof passed"
}

case "$cmd" in
status) status ;;
live-proof) live_proof ;;
selftest) selftest "${2:-}" "${3:-}" ;;
rekey) rekey "${2:-}" ;;
cancel) cancel "${2:-}" ;;
*)
  echo "Usage: ceremony.sh status | selftest <set> <name> | rekey <set> | cancel <set> | live-proof" >&2
  exit 64
  ;;
esac
