#!/usr/bin/env bash
# scripts/backup.sh: Raft snapshots of vault-s and the cluster, plus .secrets,
# into backups/<timestamp>/ (0700). Scoped tokens only (seal-admin, operator).
# vault-s on SoftHSM: the token store and PINs go in hsm.tar.gpg, encrypted to
# the custodians, never inside secrets.tgz (docs/bootstrap-threat-model.md L13).
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"
cd "$VDNC_ROOT"

dest="backups/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$dest"
chmod 700 backups "$dest"
vault_node vault-s
vault_token seal-admin
vault operator raft snapshot save "$dest/vault-s.snap"
unset VAULT_TOKEN
vault_active
vault_token operator
vault operator raft snapshot save "$dest/cluster.snap"
unset VAULT_TOKEN
tar -C "$VDNC_ROOT" --exclude .secrets/hsm --exclude .secrets/rehearsal -czf "$dest/secrets.tgz" .secrets
echo "backup: $dest (vault-s.snap, cluster.snap, secrets.tgz)"
if [ "$(seal_mode)" = softhsm ]; then
  hsm_backup "$dest"
  echo "backup: $(basename "$(find "$dest" -name 'hsm.tar*')"): vault-s's token store and PINs$([ -s "$dest/hsm.tar.gpg" ] && echo ", PGP to every custodian (any one decrypts)")"
fi
if [ -d .secrets/ceremony ]; then
  echo "backup: split key sets are PGP ciphertext; the custodians' private keys in it are passphrase-protected"
else
  echo "backup: secrets.tgz holds the plaintext unseal and recovery keys: it is the way back after a rekey, keep it safe"
fi
du -sh "$dest" | awk '{print "backup: " $1}'
