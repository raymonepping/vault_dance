#!/usr/bin/env bash
# scripts/clean-slate.sh: DESTRUCTIVE. Removes this lab's containers and
# volumes (vdnc- only) and moves its Vault credentials, Terraform state and
# host keys aside to .secrets/legacy/<timestamp>/. Keeps the lab CA, the
# licence, the Ansible key and the images. Type DELETE to confirm.
# Back up first (make backup).
set -euo pipefail
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
cd "$VDNC_ROOT"

if podman volume exists vdnc-seal_vault-s-hsm; then
  echo "vault-s runs on SoftHSM: its token store (volume vdnc-seal_vault-s-hsm) is the only key to vault-s's data and goes too."
  echo "Your backups still restore it (hsm.tar.gpg, one custodian). The PINs move to .secrets/legacy."
fi
printf 'This removes every vdnc- container and volume (Vault data, directory, realm) and moves credentials aside. Type DELETE: '
read -r answer
[ "$answer" = DELETE ] || {
  echo "Aborted."
  exit 1
}
for stack in app hosts identity vault seal; do
  "$VDNC_ROOT/scripts/compose.sh" "$stack" down -v --remove-orphans 2>/dev/null || true
  [ "$stack" != seal ] || VDNC_SEAL_S=softhsm "$VDNC_ROOT/scripts/compose.sh" seal down -v --remove-orphans 2>/dev/null || true
done
# Anything left with the prefix (one-shot containers, external volumes).
podman ps -a --filter name=^vdnc- --format '{{.Names}}' | xargs -r podman rm -f >/dev/null
podman volume ls -q --filter name=^vdnc- | xargs -r podman volume rm -f >/dev/null
podman network exists vdnc-internal && podman network rm vdnc-internal >/dev/null
legacy=".secrets/legacy/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$legacy"
# .secrets/custodians stays: the custodians' keys outlive any one cluster.
for p in .secrets/vault/seal-init.json .secrets/vault/vault-init.json .secrets/vault/seal .secrets/vault/tokens .secrets/ceremony \
  .secrets/vault/identity .secrets/vault/rotator .secrets/terraform .secrets/hosts .secrets/hsm .secrets/hsm-rehearsal-pass; do
  [ -e "$p" ] && mv "$p" "$legacy/"
done
echo "clean-slate: containers, volumes and network removed; credentials moved to $legacy"
echo "clean-slate: start again with make bootstrap"
[ "$(vdnc_conf VDNC_SEAL_S)" != softhsm ] ||
  echo "clean-slate: VDNC_SEAL_S is softhsm: set it to shamir for make bootstrap, then migrate again (docs/bootstrap-hsm.md)"
