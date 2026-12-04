#!/usr/bin/env bash
# scripts/vault-unseal.sh: idempotent unseal of vault-s only. The cluster
# unseals itself through vault-s's Transit key.
#
# Plaintext state: the saved 1-of-1 key. Ceremony state: custodians decrypt
# their own shares until the threshold is met (BY=name,name or asked in the
# terminal). Without a terminal and without BY it stops with exit 3.
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"

vault_node "$VDNC_SEAL_NODE"
INIT_FILE="$VDNC_STATE/seal-init.json"
[ -s "$INIT_FILE" ] || {
  echo "unseal: .secrets/vault/seal-init.json not found: run make vault-bootstrap first" >&2
  exit 1
}
ceremony_guard
# On SoftHSM a wrong PIN, a missing token store or the plain image make
# vault-s exit at start (measured), so "not answering" is the HSM's symptom.
vault_wait reachable 30 || {
  [ "$(seal_mode)" != softhsm ] ||
    echo "unseal: vault-s does not answer. On SoftHSM that is an HSM fault at start: podman logs $(vault_container "$VDNC_SEAL_NODE") (look for 'error parsing Seal configuration'), make hsm-status." >&2
  exit 1
}
state=$(vault_json) || {
  echo "unseal: vault-s unreachable at $VAULT_ADDR" >&2
  exit 1
}
jq -e '.initialized' <<<"$state" >/dev/null || {
  echo "unseal: vault-s reports uninitialized but saved keys exist: its volume was lost." >&2
  exit 1
}
if jq -e '.sealed | not' <<<"$state" >/dev/null; then
  echo "unseal: vault-s is already unsealed"
  exit 0
fi

# SoftHSM (docs/bootstrap-hsm.md): vault-s unseals itself. The seal key set
# is recovery keys now and cannot unseal it, so never ask for custodians.
if [ "$(seal_mode)" = softhsm ]; then
  echo "unseal: vault-s auto-unseals through SoftHSM; waiting"
  vault_wait unsealed 30 >/dev/null 2>&1 || {
    echo "unseal: vault-s answers but stays sealed. An auto-unseal Vault opens only when it starts, so a manual seal needs a restart (make vault-up). Custodians cannot help: their shares are recovery keys. If a restart does not open it: podman logs $(vault_container "$VDNC_SEAL_NODE"), make hsm-status." >&2
    exit 1
  }
  echo "unseal: vault-s is unsealed"
  exit 0
fi

if [ "$(ceremony_state seal)" = ceremony ]; then
  need=$(jq -r '.t' <<<"$state")
  echo "unseal: vault-s is sealed and needs $need custodians"
  if [ -z "${BY:-}" ] && ! [ -t 0 ]; then
    echo "unseal: vault-s is sealed and needs $need custodians: run make unseal in a terminal (or BY=name,name)" >&2
    exit 3
  fi
  ceremony_submit "$VDNC_CEREMONY_DIR/seal" sys/unseal "" "$need" '.sealed == false'
else
  unseal_key=$(jq -er '.unseal_keys_b64[0]' "$INIT_FILE") || {
    echo "unseal: could not read the unseal key from .secrets/vault/seal-init.json" >&2
    exit 1
  }
  echo "unseal: vault-s is sealed, unsealing"
  vault operator unseal "$unseal_key" >/dev/null
  unset unseal_key
fi
if vault_json | jq -e '.sealed | not' >/dev/null; then
  echo "unseal: vault-s is unsealed"
else
  echo "unseal: vault-s still reports sealed: the key does not match this storage" >&2
  exit 1
fi
