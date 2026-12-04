#!/usr/bin/env bash
# scripts/hsm-build.sh (make hsm-build): build vault-s's HSM image for the
# pinned Vault (or VAULT_ENT_IMAGE in the environment: make upgrade's
# candidate). The build context is staged to $TMPDIR: macOS TCC can refuse
# Podman reads under ~/Documents, and xattrs break builds.
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
cd "$VDNC_ROOT"

image=$(scripts/hsm-image.sh)
base=$(scripts/hsm-image.sh --base)
ctx=$(mktemp -d "${TMPDIR:-/tmp}/vdnc-vault-hsm.XXXXXX")
trap 'rm -rf "$ctx"' EXIT
COPYFILE_DISABLE=1 cp images/vault-hsm/Containerfile images/vault-hsm/softhsm2.conf "$ctx/"
printf '._*\n.DS_Store\n' >"$ctx/.containerignore"
xattr -rc "$ctx" 2>/dev/null || true
chmod 755 "$ctx"
chmod 644 "$ctx"/*

echo "hsm-build: $image from $base"
podman build -q --format docker --platform linux/arm64 \
  --build-arg "ROCKY10_IMAGE=$(vdnc_conf ROCKY10_IMAGE)" --build-arg "VAULT_HSM_BASE=$base" \
  -t "$image" "$ctx" >/dev/null
arch=$(podman image inspect "$image" --format '{{.Architecture}}')
[ "$arch" = arm64 ] || {
  echo "hsm-build: $image is $arch, not arm64" >&2
  exit 1
}
version=$(podman run --rm --platform linux/arm64 --entrypoint vault "$image" version | awk '{print $2}')
case "$version" in
*+ent.hsm) ;;
*)
  echo "hsm-build: $image runs $version, not an Enterprise HSM build" >&2
  exit 1
  ;;
esac
echo "hsm-build: $image built ($arch, Vault $version, $(podman image inspect "$image" --format '{{.Id}}' | cut -c1-12))"
