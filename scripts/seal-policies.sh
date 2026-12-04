#!/usr/bin/env bash
# scripts/seal-policies.sh (make seal-policies): bring vault-s's two policies
# in line with vault/policies/{autounseal,seal-admin}.hcl. vault-s has no
# Terraform and no standing root, so this rebuilds root (two custodians in
# ceremony mode; the plaintext key otherwise), writes what differs, and
# revokes root again. Idempotent: nothing to do when both already match.
#
# A changed autounseal policy reaches a running cluster node only after it
# restarts (measured 2026-12-04): the transit seal decides at start whether it
# can renew its token. The script says so; make seal-token-rotate NODE=vault-N
# restarts one node at a time.
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"

vault_node "$VDNC_SEAL_NODE"
vault_token seal-admin
vault_get sys/generate-root/attempt >/dev/null 2>&1 || {
  echo "seal-policies: seal-admin may not start generate-root yet: make seal-admin-grant first" >&2
  exit 1
}
same() { # <policy name>: the live policy equals the file (unknown counts as different)
  local live
  live=$(vault read -field=policy "sys/policies/acl/$1" 2>/dev/null) || return 1
  [ "$live" = "$(cat "$VDNC_ROOT/vault/policies/$1.hcl")" ]
}
todo=""
for p in autounseal seal-admin; do same "$p" || todo="$todo $p"; done
unset VAULT_TOKEN
if [ -z "$todo" ]; then
  echo "seal-policies: autounseal and seal-admin on vault-s match vault/policies/; nothing to do"
  exit 0
fi
[ ! -e "$VDNC_STATE/root-seal" ] || {
  echo "seal-policies: a regenerated vault-s root exists; make root-revoke CLUSTER=seal first" >&2
  exit 1
}

echo "seal-policies: to write:$todo (a vault-s root is needed for that)"
"$VDNC_ROOT/scripts/root-regen.sh" seal
trap '"$VDNC_ROOT/scripts/root-regen.sh" --revoke seal' EXIT
for p in $todo; do
  VAULT_TOKEN=$(cat "$VDNC_STATE/root-seal") vault policy write "$p" "$VDNC_ROOT/vault/policies/$p.hcl" >/dev/null
  echo "seal-policies: $p written from vault/policies/$p.hcl"
done
case " $todo " in *" autounseal "*)
  echo "seal-policies: running cluster nodes pick up the autounseal change only after a restart:"
  echo "               make seal-token-rotate NODE=vault-1, then vault-2, then vault-3"
  ;;
esac
