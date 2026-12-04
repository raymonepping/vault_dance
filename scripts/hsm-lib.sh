#!/usr/bin/env bash
# scripts/hsm-lib.sh: vault-s on SoftHSM (docs/bootstrap-hsm.md). Sourced by
# ceremony-lib.sh, so every ceremony script knows the seal mode. Do not execute.
#
# VDNC_SEAL_S=shamir: vault-s opens with unseal keys (the seal key set).
# VDNC_SEAL_S=softhsm: vault-s auto-unseals through pkcs11; the seal key set
# is its recovery keys. Scripts refuse when the switch and vault-s disagree.
# The rehearsal points everything at the scratch vault-s and $VDNC_HSM_DIR.

VDNC_HSM_DIR=${VDNC_HSM_DIR:-$VDNC_ROOT/.secrets/hsm}

seal_mode() { printf '%s' "${VDNC_SEAL_S:-$(vdnc_conf VDNC_SEAL_S)}"; }

# What the seal node reports in sys/seal-status (no token needed): shamir,
# pkcs11, or unreachable.
seal_reported() {
  local t
  t=$( (vault_node "$VDNC_SEAL_NODE" && vault_get sys/seal-status) 2>/dev/null | jq -r '.type // empty' 2>/dev/null) || true
  printf '%s' "${t:-unreachable}"
}

# The switch must agree with what vault-s runs. Unreachable is not a
# disagreement: callers that need vault-s wait for it themselves.
seal_guard() {
  local mode reported
  mode=$(seal_mode)
  case "$mode" in
  shamir | softhsm) ;;
  *)
    echo "seal: VDNC_SEAL_S is '$mode': shamir or softhsm" >&2
    return 64
    ;;
  esac
  reported=$(seal_reported)
  case "$mode:$reported" in
  *:unreachable | shamir:shamir | softhsm:pkcs11) return 0 ;;
  softhsm:shamir) echo "seal: VDNC_SEAL_S is softhsm but $VDNC_SEAL_NODE still runs Shamir: make hsm-migrate moves it (docs/bootstrap-hsm.md), or set VDNC_SEAL_S=shamir. See make hsm-status." >&2 ;;
  *) echo "seal: VDNC_SEAL_S is '$mode' but $VDNC_SEAL_NODE runs a '$reported' seal. See make hsm-status." >&2 ;;
  esac
  return 1
}

# The seal key set opens vault-s (unseal) or only rebuilds root and rekeys
# (recovery).
seal_set_role() { if [ "$(seal_mode)" = softhsm ]; then echo recovery; else echo unseal; fi; }

# ── The token store ───────────────────────────────────────────────────────────

hsm_image() { "$VDNC_ROOT/scripts/hsm-image.sh"; }
hsm_stack() { if [ "$VDNC_SEAL_NODE" = ceremony-s ]; then echo ceremony; else echo seal; fi; }
hsm_service() { if [ "$(hsm_stack)" = ceremony ]; then echo ceremony-s; else echo vault-s; fi; }
hsm_init_service() { if [ "$(hsm_stack)" = ceremony ]; then echo ceremony-hsm-init; else echo hsm-init; fi; }
hsm_volume() { if [ "$(hsm_stack)" = ceremony ]; then echo vdnc-ceremony_ceremony-s-hsm; else echo vdnc-seal_vault-s-hsm; fi; }
# The seal node's stack with the HSM override, whatever .env says.
hsm_compose() { VDNC_SEAL_S=softhsm "$VDNC_ROOT/scripts/compose.sh" "$(hsm_stack)" "$@"; }

# Both PINs, created once, never overwritten, never printed.
hsm_pins() {
  local f
  mkdir -p "$VDNC_HSM_DIR"
  chmod 700 "$VDNC_HSM_DIR"
  for f in user-pin so-pin; do
    [ -s "$VDNC_HSM_DIR/$f" ] && continue
    head -c 96 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-32 | tr -d '\n' >"$VDNC_HSM_DIR/$f"
    chmod 600 "$VDNC_HSM_DIR/$f"
    [ "$(wc -c <"$VDNC_HSM_DIR/$f" | tr -d ' ')" = 32 ] || {
      echo "hsm: could not create ${VDNC_HSM_DIR#"$VDNC_ROOT"/}/$f" >&2
      return 1
    }
    echo "hsm: ${VDNC_HSM_DIR#"$VDNC_ROOT"/}/$f created (fingerprint $(fingerprint "$(cat "$VDNC_HSM_DIR/$f")"))"
  done
}

# Initialise the token once. The one-shot container is removed only after it
# succeeded, so a failure keeps its log (podman logs <container>).
# The house rule: vdnc-<service>, the service's own dashes as underscores.
hsm_init_container() {
  local svc
  svc=$(hsm_init_service)
  printf 'vdnc-%s' "${svc//-/_}"
}
hsm_init() {
  local svc out rc=0
  hsm_pins
  podman image exists "$(hsm_image)" || "$VDNC_ROOT/scripts/hsm-build.sh"
  svc=$(hsm_init_service)
  out=$(hsm_compose up --no-deps --exit-code-from "$svc" "$svc" 2>&1) || rc=$?
  sed -n 's/^.*| \(hsm-init: .*\)$/\1/p' <<<"$out"
  [ "$rc" = 0 ] || {
    echo "hsm: token initialisation failed (exit $rc); podman logs $(hsm_init_container)" >&2
    return 1
  }
  hsm_compose rm -f "$svc" >/dev/null 2>&1 || true
  ! podman container exists "$(hsm_init_container)" || {
    echo "hsm: $(hsm_init_container) was not removed" >&2
    return 1
  }
}

# Key objects in the token store (SoftHSM keeps one file per object; the
# token's own token.object is not a key). "none" when there is no store.
hsm_objects() {
  podman volume exists "$(hsm_volume)" || {
    echo none
    return 0
  }
  podman run --rm --network none -v "$(hsm_volume):/vault/hsm/tokens:ro" --entrypoint /bin/sh "$(hsm_image)" \
    -c 'find /vault/hsm/tokens -name "*.object" ! -name token.object | wc -l' | tr -d ' '
}
hsm_token_label() {
  podman volume exists "$(hsm_volume)" || return 0
  podman run --rm --network none -v "$(hsm_volume):/vault/hsm/tokens:ro" --entrypoint softhsm2-util "$(hsm_image)" --show-slots 2>/dev/null |
    awk '/Label:/ && $2 != "" {print $2; exit}'
}

# stdin to stdout, PGP-encrypted to every pinned custodian: any one of them
# can decrypt. Public keys only; the pins are checked first.
hsm_encrypt() {
  local g name rc=0 args=()
  custodian_check_all >/dev/null || return 1
  g=$(mktemp -d "${TMPDIR:-/tmp}/vh.XXXXXX")
  for name in $(custodian_names); do
    base64 -d <"$VDNC_CUSTODIAN_DIR/$name/public.b64" | GNUPGHOME=$g gpg --batch --quiet --import 2>/dev/null
    args+=(-r "$(custodian_pinned "$name")")
  done
  GNUPGHOME=$g gpg --batch --quiet --trust-model always --encrypt "${args[@]}" || rc=$?
  GNUPGHOME=$g gpgconf --kill gpg-agent >/dev/null 2>&1 || true
  rm -rf "$g"
  return "$rc"
}

# Back up the token store and the PINs into <dir>/hsm.tar.gpg (custodians
# present) or <dir>/hsm.tar (ceremony off: the backup already holds the
# plaintext keys, docs/bootstrap-threat-model.md L2). With a vault-s snapshot
# they open vault-s, so never plaintext next to split keys.
hsm_backup() { # <dir>
  local dir=$1 tmp rc=0
  podman volume exists "$(hsm_volume)" || {
    echo "hsm: no token store $(hsm_volume) to back up" >&2
    return 1
  }
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/vdnc-hsm.XXXXXX")
  podman run --rm --network none -v "$(hsm_volume):/vault/hsm/tokens:ro" --entrypoint tar "$(hsm_image)" \
    -C /vault/hsm -cf - tokens >"$tmp/tokens.tar" || rc=$?
  [ "$rc" = 0 ] && tar -C "$(dirname "$VDNC_HSM_DIR")" -cf "$tmp/pins.tar" "$(basename "$VDNC_HSM_DIR")" || rc=1
  if [ "$rc" = 0 ]; then
    if [ "$(ceremony_switch)" = on ]; then
      tar -C "$tmp" -cf - tokens.tar pins.tar | hsm_encrypt >"$dir/hsm.tar.gpg" || rc=$?
    else
      tar -C "$tmp" -cf "$dir/hsm.tar" tokens.tar pins.tar || rc=$?
    fi
  fi
  rm -rf "$tmp"
  [ "$rc" = 0 ] || {
    rm -f "$dir/hsm.tar.gpg" "$dir/hsm.tar"
    echo "hsm: token store backup failed" >&2
    return 1
  }
}

# Unpack a backup's token store into a NEW volume, and its PINs into
# $VDNC_HSM_DIR when that holds none (never overwrites a PIN). Encrypted
# backups need one custodian (BY=name or asked in the terminal).
hsm_restore() { # <backup dir> <new volume>
  local dir=$1 vol=$2 tmp name rc=0
  podman volume exists "$vol" && {
    echo "hsm: volume $vol exists; restore only into a new one" >&2
    return 1
  }
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/vdnc-hsm.XXXXXX")
  if [ -s "$dir/hsm.tar.gpg" ]; then
    name=$(ceremony_pick 1 "$VDNC_CEREMONY_DIR/seal" | head -1) || rc=$?
    [ "$rc" = 0 ] && custodian_valid_name "$name" || rc=64
    [ "$rc" = 0 ] && echo "hsm: custodian $name decrypts the token store backup" >&2
    [ "$rc" = 0 ] && { custodian_gpg "$name" --quiet --decrypt <"$dir/hsm.tar.gpg" >"$tmp/hsm.tar" 2>/dev/null || rc=$?; }
  elif [ -s "$dir/hsm.tar" ]; then
    cp "$dir/hsm.tar" "$tmp/hsm.tar"
  else
    echo "hsm: no token store in ${dir#"$VDNC_ROOT"/}" >&2
    rc=1
  fi
  [ "$rc" = 0 ] && { tar -C "$tmp" -xf "$tmp/hsm.tar" || rc=$?; }
  # The stack's own volume gets compose's labels, so compose adopts it.
  local labels=()
  [ "$vol" = "$(hsm_volume)" ] && labels=(--label "com.docker.compose.project=vdnc-$(hsm_stack)"
    --label "com.docker.compose.volume=${vol#vdnc-"$(hsm_stack)"_}" --label io.vdnc.data=true)
  [ "$rc" = 0 ] && { podman volume create ${labels[@]+"${labels[@]}"} "$vol" >/dev/null || rc=$?; }
  [ "$rc" = 0 ] && { podman run --rm -i --network none -v "$vol:/vault/hsm/tokens" --entrypoint tar "$(hsm_image)" \
    -C /vault/hsm -xf - <"$tmp/tokens.tar" || rc=$?; }
  # PINs only into an empty or missing directory: never over a live PIN.
  if [ "$rc" = 0 ] && [ -z "$(find "$VDNC_HSM_DIR" -mindepth 1 2>/dev/null | head -1)" ]; then
    mkdir -p "$tmp/pins"
    tar -C "$tmp/pins" -xf "$tmp/pins.tar"
    rmdir "$VDNC_HSM_DIR" 2>/dev/null || true
    mkdir -p "$(dirname "$VDNC_HSM_DIR")"
    mv "$tmp/pins/$(tar -tf "$tmp/pins.tar" | head -1 | cut -d/ -f1)" "$VDNC_HSM_DIR"
  fi
  rm -rf "$tmp"
  [ "$rc" = 0 ] || echo "hsm: restore from ${dir#"$VDNC_ROOT"/} failed" >&2
  return "$rc"
}
