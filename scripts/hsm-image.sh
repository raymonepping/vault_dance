#!/bin/sh
# scripts/hsm-image.sh [--base] [vault-enterprise image]: the one place the
# vault-s HSM image name is derived (docs/bootstrap-hsm.md).
#
#   hsm-image.sh          localhost/vault-dance/vault-hsm:2.2.2-ent
#   hsm-image.sh --base   docker.io/hashicorp/vault-enterprise:2.2.2-ent.hsm
#
# The Vault image is the argument, else VAULT_ENT_IMAGE from the environment
# (make upgrade's candidate), .env, then config/defaults.conf. POSIX sh:
# compose.sh calls it.
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
conf() {
  v=$(grep -E "^$1=" "$root/.env" 2>/dev/null | tail -1 | cut -d= -f2-) || true
  [ -n "$v" ] || v=$(grep -E "^$1=" "$root/config/defaults.conf" | tail -1 | cut -d= -f2-) || true
  printf '%s' "$v"
}
base=no
if [ "${1:-}" = --base ]; then
  base=yes
  shift
fi
ent=${1:-${VAULT_ENT_IMAGE:-$(conf VAULT_ENT_IMAGE)}}
tag=${ent##*:}
if ! printf '%s' "$tag" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+-ent$'; then
  echo "hsm-image: '$tag' is not a plain x.y.z-ent tag" >&2
  exit 64
fi
if [ "$base" = yes ]; then
  printf '%s.hsm\n' "$ent"
else
  printf '%s/vault-hsm:%s\n' "${VDNC_IMAGE_PREFIX:-$(conf VDNC_IMAGE_PREFIX)}" "$tag"
fi
