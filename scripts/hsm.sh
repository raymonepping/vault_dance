#!/usr/bin/env bash
# scripts/hsm.sh status | init | migrate | proof | copy-proof [--live] <dir> | restore [dir] | rollback
#
# vault-s on SoftHSM (docs/bootstrap-hsm.md). Every step that can lock vault-s
# out proves its rung of the HSM ladder first or stops.
#
#   status      seal switch, what vault-s reports, the seal set's role, the
#               token store, the newest token store backup. Exit 0 only when
#               everything agrees (make hsm-status).
#   init        PINs and the SoftHSM token, once (make hsm-init).
#   migrate     Shamir to pkcs11 with two custodians (make hsm-migrate).
#   proof       restart vault-s and one cluster node with nobody present.
#   copy-proof  a backup's token store and vault-s snapshot open a throwaway
#               copy of vault-s (rung 4). --live <dir> takes the running
#               token store and PIN instead (no custodian; make upgrade's
#               HSM gate, on the candidate image).
#   restore     the token store is gone: bring it back from a backup (one
#               custodian decrypts) and start vault-s on it.
#   rollback    pkcs11 back to Shamir with the recovery shares (CONFIRM=yes).
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"
cmd=${1:-status}
real() { [ "$VDNC_SEAL_NODE" = vault-s ]; }
die() {
  echo "hsm: $*" >&2
  exit 1
}
seal_json() { (vault_node "$VDNC_SEAL_NODE" && vault_get sys/seal-status) 2>/dev/null; }
seal_unsealed() { seal_json | jq -e '.sealed == false' >/dev/null 2>&1; }
newest_hsm_backup() { find "$VDNC_BACKUP_ROOT" -mindepth 2 -maxdepth 2 \( -name hsm.tar.gpg -o -name hsm.tar \) 2>/dev/null | sort | tail -1; }
REHEARSAL_MARK="$VDNC_ROOT/.secrets/hsm-rehearsal-pass"

status() {
  local mode rep objects b ok=0 gk
  mode=$(seal_mode)
  rep=$(seal_reported)
  echo "seal switch:   VDNC_SEAL_S=$mode"
  echo "vault-s runs:  $rep$(seal_json | jq -r 'if .sealed then ", sealed" else ", unsealed" end' 2>/dev/null)"
  echo "seal set:      $(seal_set_role) keys, $(ceremony_state seal) (ceremony $(ceremony_switch))"
  seal_guard 2>/dev/null || {
    echo "  DISAGREE: $(seal_guard 2>&1 || true)"
    ok=1
  }
  objects=$(hsm_objects)
  echo "token store:   $(hsm_volume): $([ "$objects" = none ] && echo "none" || echo "token $(hsm_token_label), $objects key object(s)")"
  echo "PINs:          ${VDNC_HSM_DIR#"$VDNC_ROOT"/}: $([ -s "$VDNC_HSM_DIR/user-pin" ] && echo "user $(fingerprint "$(cat "$VDNC_HSM_DIR/user-pin")")" || echo none)$([ -s "$VDNC_HSM_DIR/so-pin" ] && echo ", SO $(fingerprint "$(cat "$VDNC_HSM_DIR/so-pin")")")"
  b=$(newest_hsm_backup)
  echo "backup:        $(if [ -n "$b" ]; then echo "${b#"$VDNC_ROOT"/}"; else echo none; fi)"
  if [ "$mode" = softhsm ] && [ "$rep" = pkcs11 ]; then
    [ "$objects" != none ] && [ "$objects" -ge 2 ] || {
      echo "  the token store holds no keys, but vault-s runs pkcs11"
      ok=1
    }
    [ -n "$b" ] || {
      echo "  NO BACKUP OF THE TOKEN STORE: losing it loses vault-s (make backup)"
      ok=1
    }
    gk=$(podman container inspect "$(vault_container "$VDNC_SEAL_NODE")" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | sed -n 's/^VAULT_HSM_GENERATE_KEY=//p')
    [ "$gk" = false ] || {
      echo "  generate_key is '$gk' on $(vault_container "$VDNC_SEAL_NODE"): recreate vault-s (make up) so it is false"
      ok=1
    }
  fi
  return "$ok"
}

# ── migrate ───────────────────────────────────────────────────────────────────
recreate_seal() { # [NAME=value...]: recreate the seal node in HSM mode
  (
    # shellcheck disable=SC2163 # NAME=value pairs, exported as given
    [ "$#" = 0 ] || export "$@"
    hsm_compose up -d --force-recreate --no-deps "$(hsm_service)" >/dev/null 2>&1
  )
}
back_to_shamir() { # before the migrate call only: vault-s unchanged, sealed
  # A vault-s waiting for migration is sealed. Unsealed means Vault finished
  # the migration although the script saw a failure: keep it on the HSM.
  if seal_unsealed; then
    if [ "$(seal_reported)" = pkcs11 ]; then
      echo "hsm: vault-s finished the migration and runs unsealed on the HSM; nothing is reverted. Back up the token store now (make backup) and check make hsm-status." >&2
    else
      echo "hsm: vault-s still runs its Shamir config, unchanged and unsealed; nothing to revert. Fix the cause above and run make hsm-migrate again." >&2
    fi
    return 0
  fi
  echo "hsm: putting vault-s back on its Shamir config (unchanged storage)" >&2
  VDNC_SEAL_S=shamir "$VDNC_ROOT/scripts/compose.sh" "$(hsm_stack)" up -d --force-recreate --no-deps "$(hsm_service)" >/dev/null 2>&1 || true
  echo "hsm: vault-s is sealed: make unseal (custodians) brings it back" >&2
}

migrate() {
  local n need backup dir t_before n_before t_after n_after migrated=no
  [ "$(seal_mode)" = softhsm ] || die "set VDNC_SEAL_S=softhsm in .env first (docs/bootstrap-hsm.md)"
  [ "$(seal_reported)" = shamir ] || die "vault-s reports '$(seal_reported)', not shamir: nothing to migrate"
  seal_unsealed || die "vault-s is sealed; make unseal first"
  for n in $VDNC_CLUSTER_NODES; do
    (vault_node "$n" && vault_json | jq -e '.sealed == false' >/dev/null) || die "$n is not unsealed; fix that first"
  done
  if real; then
    [ -s "$REHEARSAL_MARK" ] && [ "$(cut -d' ' -f1 "$REHEARSAL_MARK")" = "$(date -u +%F)" ] &&
      [ "$(cut -d' ' -f2 "$REHEARSAL_MARK")" = "$(podman image inspect "$(hsm_image)" --format '{{.Id}}' 2>/dev/null)" ] ||
      die "no make hsm-rehearsal pass today on this image: rehearse first (rung 1)"
  fi
  backup=$(ceremony_backup_gate seal 60) || die "rung 2: make backup within the hour before migrating"
  if [ "$(ceremony_state seal)" = ceremony ]; then
    need=$(jq -r .threshold "$VDNC_CEREMONY_DIR/seal/manifest.json")
    [ -n "${BY:-}" ] || [ -t 0 ] || die "$need custodians are needed: run it in a terminal or pass BY=name,name"
  else
    need=1
  fi
  # Keys left by a stopped attempt are unused (vault-s still runs Shamir, checked
  # above); Vault reuses a key with the configured label instead of making one.
  case "$(hsm_objects)" in
  none) die "no token store $(hsm_volume): make hsm-init first" ;;
  0) ;;
  *) echo "   the token store holds $(hsm_objects) key object(s) from an earlier attempt; vault-s still runs Shamir, so nothing uses them yet: Vault reuses them" ;;
  esac
  t_before=$(seal_json | jq -r .t)
  n_before=$(seal_json | jq -r .n)
  echo "== migrate vault-s from Shamir ($t_before of $n_before) to pkcs11; fallback: ${backup}"

  trap 'if [ "$migrated" = no ]; then back_to_shamir; fi' EXIT
  echo "== 1. restart vault-s on the HSM image, generate_key on"
  recreate_seal VDNC_HSM_GENERATE_KEY=true || die "vault-s did not start on the HSM image"
  vault_node "$VDNC_SEAL_NODE"
  vault_wait reachable 60 >/dev/null || die "vault-s does not answer on the HSM image"
  seal_json | jq -e '.sealed == true' >/dev/null || die "vault-s is not waiting for migration: $(seal_json | jq -c '{type,sealed,migration}')"
  echo "   vault-s waits: $(seal_json | jq -r '"type \(.type), migration \(.migration // false)"')"

  echo "== 2. $need custodian(s) unseal with -migrate (their shares become recovery keys)"
  if [ "$(ceremony_state seal)" = ceremony ]; then
    CEREMONY_MIGRATE=1 ceremony_submit "$VDNC_CEREMONY_DIR/seal" sys/unseal "" "$need" '.sealed == false' || die "the migration did not complete"
  else
    key=$(jq -er '.unseal_keys_b64[0]' "$VDNC_STATE/seal-init.json") || die "no plaintext key in seal-init.json"
    printf '{"key":"%s","migrate":true}' "$key" | vault_call PUT sys/unseal >/dev/null || {
      unset key
      die "Vault refused the migration"
    }
    unset key
  fi
  vault_wait unsealed 30 >/dev/null || die "vault-s did not unseal after the migration"
  migrated=yes
  trap - EXIT
  t_after=$(seal_json | jq -r .t)
  n_after=$(seal_json | jq -r .n)
  echo "   vault-s: $(seal_json | jq -r '"type \(.type), recovery_seal \(.recovery_seal)"'), recovery $t_after of $n_after (was unseal $t_before of $n_before)"
  [ "$(seal_reported)" = pkcs11 ] || die "vault-s reports $(seal_reported) after the migration. STOP: read docs/bootstrap-hsm.md, rollback"

  echo "== 3. back up the new HSM key at once (rung 3)"
  dir="$VDNC_BACKUP_ROOT/$(date -u +%Y%m%dT%H%M%SZ)-hsm"
  mkdir -p "$dir"
  chmod 700 "$VDNC_BACKUP_ROOT" "$dir"
  (vault_node "$VDNC_SEAL_NODE" && vault_token seal-admin && vault operator raft snapshot save "$dir/vault-s.snap" >/dev/null) ||
    die "vault-s snapshot failed. vault-s runs on the HSM: back up by hand NOW (make backup)"
  hsm_backup "$dir" || die "token store backup failed. vault-s runs on the HSM: back it up by hand NOW (make backup)"
  echo "   ${dir#"$VDNC_ROOT"/}: vault-s.snap, $(basename "$(find "$dir" -name 'hsm.tar*')")"

  echo "== 4. restart vault-s with generate_key off: it must unseal by itself"
  recreate_seal VDNC_HSM_GENERATE_KEY=false || die "vault-s did not restart"
  vault_node "$VDNC_SEAL_NODE"
  vault_wait unsealed 60 >/dev/null || die "vault-s did not auto-unseal after a restart. STOP: docs/bootstrap-hsm.md"
  echo "   vault-s unsealed with nobody present"

  echo "== 5. the backup opens a copy of vault-s (rung 4)"
  copy_proof "$dir" || die "the fresh backup did not open a copy. vault-s runs; do not delete anything; read docs/bootstrap-hsm.md"
  echo "hsm: migration done. Next: make hsm-proof; make root-regen CLUSTER=seal (two custodians, recovery shares) then make root-revoke CLUSTER=seal; make verify."
}

# ── proof ─────────────────────────────────────────────────────────────────────
proof() {
  local node stack
  [ "$(seal_mode)" = softhsm ] && [ "$(seal_reported)" = pkcs11 ] || die "vault-s is not on SoftHSM (make hsm-status)"
  echo "== restart vault-s, nobody at the keyboard"
  hsm_compose restart "$(hsm_service)" >/dev/null 2>&1
  vault_node "$VDNC_SEAL_NODE"
  vault_wait unsealed 60 >/dev/null || die "vault-s did not unseal by itself"
  echo "   vault-s unsealed by itself"
  node=${VDNC_CLUSTER_NODES##* }
  stack=$([ "${node%%-*}" = ceremony ] && echo ceremony || echo vault)
  echo "== restart $node: it unseals through vault-s Transit"
  "$VDNC_ROOT/scripts/compose.sh" "$stack" restart "$node" >/dev/null 2>&1
  vault_node "$node"
  vault_wait unsealed 90 >/dev/null || die "$node did not unseal through vault-s"
  echo "   $node unsealed"
  "$VDNC_ROOT/scripts/seal-token-status.sh"
}

# ── copy-proof (rung 4) ───────────────────────────────────────────────────────
COPY=vdnc-hsm_copy COPY_VOL=vdnc-hsm_copy_tokens COPY_DATA=vdnc-hsm_copy_data
copy_cleanup() {
  podman rm -f "$COPY" >/dev/null 2>&1 || true
  podman volume rm -f "$COPY_VOL" "$COPY_DATA" >/dev/null 2>&1 || true
}
# The copy, its volumes and its PINs are removed on every path.
copy_proof() { # [--live] <backup dir>
  local rc=0 pins live=no
  if [ "${1:-}" = --live ]; then
    live=yes
    shift
  fi
  pins=$(mktemp -d "${TMPDIR:-/tmp}/vdnc-hsmcopy.XXXXXX")
  copy_proof_run "$1" "$pins" "$live" || rc=$?
  copy_cleanup
  rm -rf "$pins"
  return "$rc"
}
copy_proof_run() { # <backup dir with vault-s.snap [and hsm.tar(.gpg)]> <scratch dir> <live yes|no>
  local dir=${1:?backup dir} pins=$2 live=$3 c=$COPY vol=$COPY_VOL data=$COPY_DATA rc=0 want got root gone out
  [ -s "$dir/vault-s.snap" ] || {
    echo "hsm: no vault-s.snap in ${dir#"$VDNC_ROOT"/}" >&2
    return 1
  }
  # A snapshot does not carry the cluster id; the recovery config does: the
  # copy is initialised 1 of 1, so the source's t and n prove the restore.
  want=$(seal_json | jq -r '"\(.t) \(.n)"')
  chmod 755 "$pins"
  copy_cleanup
  podman volume rm -f "$vol" "$data" >/dev/null 2>&1 || true
  if [ "$live" = yes ]; then
    podman volume create "$vol" >/dev/null
    podman volume export "$(hsm_volume)" | podman volume import "$vol" - || return 1
    mkdir -p "$pins/hsm"
    cp "$VDNC_HSM_DIR/user-pin" "$pins/hsm/user-pin"
  else
    VDNC_HSM_DIR="$pins/hsm" hsm_restore "$dir" "$vol" || return 1
  fi
  chmod 644 "$pins/hsm/user-pin"
  podman run -d --name "$c" --hostname vault-s --network none --user 100:1000 --cap-drop ALL \
    --security-opt no-new-privileges -e VAULT_ADDR=https://127.0.0.1:8200 -e VAULT_CACERT=/vault/config/tls/ca-chain.pem \
    -e VAULT_LICENSE_PATH=/vault/config/vault.hclic -e "VAULT_HSM_TOKEN_LABEL=$(vdnc_conf VDNC_HSM_TOKEN_LABEL)" \
    -e VAULT_HSM_GENERATE_KEY=false -v "$vol:/vault/hsm/tokens" -v "$data:/vault/file" \
    -v "$VDNC_ROOT/vault/vault-s/config.hcl:/vault/config/config.hcl:ro" \
    -v "$VDNC_ROOT/vault/vault-s/seal-pkcs11.hcl:/vault/config/seal.hcl:ro" \
    -v "$VDNC_ROOT/vault-tls:/vault/config/tls:ro" -v "$VDNC_ROOT/scripts/vault-server.sh:/vdnc/vault-server.sh:ro" \
    -v "$VDNC_ROOT/.secrets/vault/vault.hclic:/vault/config/vault.hclic:ro" \
    -v "$pins/hsm/user-pin:/run/secrets/hsm-pin:ro" -v "$dir/vault-s.snap:/snap/vault-s.snap:ro" \
    --entrypoint /bin/sh "$(hsm_image)" /vdnc/vault-server.sh >/dev/null || return 1
  copy_status() { podman exec "$c" vault status -format=json 2>/dev/null || true; }
  for _ in $(seq 30); do copy_status | jq -e '.initialized == false' >/dev/null 2>&1 && break || sleep 1; done
  # A throwaway init on the restored HSM key; its root restores the snapshot
  # and dies with the copy. Never printed.
  root=$(podman exec "$c" vault operator init -format=json -recovery-shares=1 -recovery-threshold=1 2>/dev/null | jq -r .root_token) || true
  [ -n "$root" ] && [ "$root" != null ] || {
    echo "hsm: the copy could not initialise on the restored token store: $(podman logs --tail 5 "$c" 2>&1)" >&2
    return 1
  }
  for _ in $(seq 30); do copy_status | jq -e '.sealed == false' >/dev/null 2>&1 && break || sleep 1; done
  sleep 3
  out=$(podman exec -i "$c" sh -c 'VAULT_TOKEN=$(cat) vault operator raft snapshot restore -force /snap/vault-s.snap' <<<"$root" 2>&1) || rc=$?
  [ "$rc" = 0 ] || {
    unset root
    echo "hsm: the copy refused the snapshot: $out" >&2
    return 1
  }
  # The restore lands asynchronously; a restart before it has, keeps the copy's
  # own data (measured). It has landed when the copy's own root is gone.
  gone=no
  for _ in $(seq 30); do
    podman exec -i "$c" sh -c 'VAULT_TOKEN=$(cat) vault token lookup' <<<"$root" >/dev/null 2>&1 || {
      gone=yes
      break
    }
    sleep 1
  done
  unset root
  [ "$gone" = yes ] || {
    echo "hsm: the restore did not land within 30s (restore said: ${out:-nothing}); $(podman logs --tail 3 "$c" 2>&1)" >&2
    return 1
  }
  podman restart "$c" >/dev/null
  for _ in $(seq 60); do copy_status | jq -e '.sealed == false' >/dev/null 2>&1 && break || sleep 1; done
  got=$(copy_status | jq -r '"\(.type) \(.sealed) \(.t) \(.n)"')
  [ "$got" = "pkcs11 false $want" ] && [ "$gone" = yes ] || {
    echo "hsm: the copy says '$got' (init root gone: $gone), expected 'pkcs11 false $want' and gone" >&2
    return 1
  }
  echo "   a throwaway copy ($([ "$live" = yes ] && echo "live token store, " )${dir#"$VDNC_ROOT"/}) on $(podman exec "$c" vault version | awk '{print $2}') auto-unsealed after a restart with vault-s's data (recovery $want, as the source)"
}

# ── restore ───────────────────────────────────────────────────────────────────
restore() { # [backup dir]
  local dir=${1:-$(dirname "$(newest_hsm_backup)")}
  [ "$(seal_mode)" = softhsm ] || die "VDNC_SEAL_S is not softhsm"
  [ -d "$dir" ] || die "no backup with a token store (backups/*/hsm.tar.gpg)"
  ! podman volume exists "$(hsm_volume)" || die "the token store $(hsm_volume) exists. Restore only replaces a lost one; look at it (make hsm-status) before removing anything"
  echo "== restore the token store from ${dir#"$VDNC_ROOT"/}"
  hsm_compose rm -fs "$(hsm_service)" >/dev/null 2>&1 || true
  ! podman volume exists "$(hsm_volume)" || die "the token store came back while stopping vault-s; stop and look"
  hsm_restore "$dir" "$(hsm_volume)" || die "restore failed; nothing was started"
  hsm_compose up -d --no-deps "$(hsm_service)" >/dev/null 2>&1
  vault_node "$VDNC_SEAL_NODE"
  vault_wait unsealed 60 >/dev/null || die "vault-s did not unseal on the restored token store: wrong backup? (podman logs $(vault_container "$VDNC_SEAL_NODE"))"
  echo "hsm: vault-s unsealed on the restored token store ($(hsm_objects) key objects)"
}

# ── rollback ──────────────────────────────────────────────────────────────────
rollback() {
  local need
  [ "${CONFIRM:-}" = yes ] || die "rollback moves vault-s back to Shamir: every restart needs custodians again. CONFIRM=yes"
  [ "$(seal_reported)" = pkcs11 ] || die "vault-s reports '$(seal_reported)', not pkcs11"
  seal_unsealed || die "vault-s is sealed; it needs the HSM to roll back (make hsm-status)"
  ceremony_backup_gate seal 60 >/dev/null || die "make backup within the hour before rolling back"
  need=$([ "$(ceremony_state seal)" = ceremony ] && jq -r .threshold "$VDNC_CEREMONY_DIR/seal/manifest.json" || echo 1)
  echo "== 1. restart vault-s with the pkcs11 stanza disabled"
  recreate_seal VDNC_HSM_SEAL_FILE=seal-pkcs11-disabled.hcl || die "vault-s did not restart"
  vault_node "$VDNC_SEAL_NODE"
  vault_wait reachable 60 >/dev/null || die "vault-s does not answer"
  echo "== 2. $need custodian(s) migrate back with their recovery shares"
  if [ "$(ceremony_state seal)" = ceremony ]; then
    CEREMONY_MIGRATE=1 ceremony_submit "$VDNC_CEREMONY_DIR/seal" sys/unseal "" "$need" '.sealed == false' || die "the way back did not complete; vault-s still has its HSM: restart it in HSM mode (make up)"
  else
    key=$(jq -er '.unseal_keys_b64[0]' "$VDNC_STATE/seal-init.json")
    printf '{"key":"%s","migrate":true}' "$key" | vault_call PUT sys/unseal >/dev/null
    unset key
  fi
  vault_wait unsealed 30 >/dev/null || die "vault-s did not unseal"
  echo "   vault-s: $(seal_json | jq -r '"type \(.type), \(.t) of \(.n)"')"
  echo "== 3. restart on the Shamir config; custodians unseal it"
  VDNC_SEAL_S=shamir "$VDNC_ROOT/scripts/compose.sh" "$(hsm_stack)" up -d --force-recreate --no-deps "$(hsm_service)" >/dev/null 2>&1
  VDNC_SEAL_S=shamir "$VDNC_ROOT/scripts/vault-unseal.sh"
  echo "hsm: vault-s is back on Shamir. Set VDNC_SEAL_S=shamir in .env now; keep the token store until you are sure."
}

case "$cmd" in
status) status ;;
init)
  hsm_init
  echo "hsm: token $(hsm_token_label) on $(hsm_volume), $(hsm_objects) key object(s)"
  ;;
migrate) migrate ;;
proof) proof ;;
copy-proof)
  if [ "${2:-}" = --live ]; then copy_proof --live "${3:?backup dir with vault-s.snap}"; else copy_proof "${2:-$(dirname "$(newest_hsm_backup)")}"; fi
  ;;
restore) restore "${2:-}" ;;
rollback) rollback ;;
*)
  echo "Usage: hsm.sh status | init | migrate | proof | copy-proof [--live] [backup dir] | restore [backup dir] | rollback" >&2
  exit 64
  ;;
esac
