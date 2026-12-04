#!/usr/bin/env bash
# scripts/seal-admin-grant.sh (make seal-admin-grant): close "the vault-s
# token gap" once, on a vault-s that was bootstrapped before the ceremony.
#
# Vault 2.2 authenticates generate-root and rekey. The running seal-admin
# policy lacks those paths and only root can add them, so for a few minutes:
#
#   1. append enable_unauthenticated_access = ["generate-root"] to vault-s's
#      config (in place: the file is a single-file bind mount) and SIGHUP;
#   2. rebuild root with the plaintext unseal key (make root-regen);
#   3. write vault/policies/seal-admin.hcl with it;
#   4. revoke root;
#   5. restore the config and SIGHUP. An EXIT trap does 5 on every path.
#
# No restart, no reseal; vault-s listens on loopback only. Needs the
# plaintext key (before the vault-s rekey). Idempotent: does nothing when
# seal-admin may already call sys/generate-root.
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"

cfg=${VDNC_SEAL_CONFIG:-$VDNC_ROOT/vault/vault-s/config.hcl}
container=$(vault_container "$VDNC_SEAL_NODE")
vault_node "$VDNC_SEAL_NODE"

may_generate_root() { vault_token seal-admin && vault_get sys/generate-root/attempt >/dev/null 2>&1; }
open_to_anyone() { (unset VAULT_TOKEN && vault_get sys/generate-root/attempt >/dev/null 2>&1); }
reload() {
  podman kill --signal HUP "$container" >/dev/null
  sleep 2
}

if may_generate_root; then
  echo "seal-admin-grant: seal-admin may already call sys/generate-root; nothing to do"
  exit 0
fi
unset VAULT_TOKEN
[ "$(ceremony_state seal)" = plaintext ] || {
  echo "seal-admin-grant: needs vault-s's plaintext unseal key (before the rekey); the seal set is $(ceremony_state seal)" >&2
  exit 1
}
[ ! -e "$VDNC_STATE/root-seal" ] || {
  echo "seal-admin-grant: a regenerated vault-s root exists; make root-revoke CLUSTER=seal first" >&2
  exit 1
}
grep -q 'enable_unauthenticated_access' "$cfg" && {
  echo "seal-admin-grant: ${cfg#"$VDNC_ROOT"/} already holds enable_unauthenticated_access; restore it by hand first" >&2
  exit 1
}

# Keep the exact bytes; write them back in place (the inode must not change).
orig=$(
  cat "$cfg"
  echo x
)
orig=${orig%x}
close_window() {
  printf '%s' "$orig" >"$cfg"
  reload
  if open_to_anyone; then
    echo "seal-admin-grant: WARNING: generate-root still answers without a token; check ${cfg#"$VDNC_ROOT"/} and SIGHUP $container" >&2
  else
    echo "seal-admin-grant: window closed: generate-root needs a token again"
  fi
}
trap close_window EXIT

printf '\n# TEMPORARY (make seal-admin-grant): removed again by the script.\nenable_unauthenticated_access = ["generate-root"]\n' >>"$cfg"
reload
open_to_anyone || {
  echo "seal-admin-grant: vault-s did not open generate-root after SIGHUP" >&2
  exit 1
}
echo "seal-admin-grant: window open (generate-root without a token)"

VDNC_ROOT_REGEN_UNAUTH=1 "$VDNC_ROOT/scripts/root-regen.sh" seal
VAULT_TOKEN=$(cat "$VDNC_STATE/root-seal") vault policy write seal-admin "$VDNC_ROOT/vault/policies/seal-admin.hcl" >/dev/null
echo "seal-admin-grant: seal-admin policy written from vault/policies/seal-admin.hcl"
"$VDNC_ROOT/scripts/root-regen.sh" --revoke seal

trap - EXIT
close_window
may_generate_root || {
  echo "seal-admin-grant: seal-admin still may not call sys/generate-root" >&2
  exit 1
}
vault_get sys/rekey/init >/dev/null
unset VAULT_TOKEN
echo "seal-admin-grant: done: seal-admin may now start rekey and generate-root (with the key shares)"
