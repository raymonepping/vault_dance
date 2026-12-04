#!/usr/bin/env bash
# scripts/vault-update.sh (make update): is there a newer Vault Enterprise
# build than the pinned one? Asks Docker Hub; read only, changes nothing.
# A newer X.Y.Z-ent with an arm64 image counts, and so does the pinned tag
# rebuilt under a new digest.
set -euo pipefail
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"

repo=hashicorp/vault-enterprise
pinned=$(vdnc_conf VAULT_ENT_IMAGE)
cur=${pinned##*:}
# ordering=last_updated (no minus) is newest first on Docker Hub.
tags=$(for page in 1 2 3; do
  curl -sf "https://hub.docker.com/v2/repositories/$repo/tags?page_size=100&page=$page&ordering=last_updated" || true
done | jq -s '[.[].results[]?]')
[ "$(jq length <<<"$tags")" -gt 0 ] || {
  echo "update: Docker Hub did not answer" >&2
  exit 1
}
latest=$(jq -r '.[] | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+-ent$"))
  | select([.images[]? | select(.architecture == "arm64")] | length > 0) | .name' <<<"$tags" | sort -V | tail -1)
hub_digest=$(jq -r --arg t "$cur" '.[] | select(.name == $t) | .digest' <<<"$tags")
local_digests=$(podman image inspect "$pinned" --format '{{json .RepoDigests}}' 2>/dev/null || echo '[]')

echo "pinned:    $cur (config/defaults.conf)"
echo "newest:    $latest (Docker Hub, arm64)"
if [ "$latest" != "$cur" ] && [ "$(printf '%s\n%s\n' "$cur" "$latest" | sort -V | tail -1)" = "$latest" ]; then
  IFS=. read -r a1 b1 _ <<<"${cur%-ent}"
  IFS=. read -r a2 b2 _ <<<"${latest%-ent}"
  if [ "$a1" != "$a2" ]; then kind=major; elif [ "$b1" != "$b2" ]; then kind=minor; else kind="patch"; fi
  echo "verdict:   a newer $kind release: make upgrade VERSION=$latest"
  [ "$kind" = patch ] || echo "           a $kind jump: read the upgrade notes first; make upgrade asks for CONFIRM=yes"
  echo "notes:     https://developer.hashicorp.com/vault/docs/updates/release-notes"
  echo "           https://github.com/hashicorp/vault/blob/main/CHANGELOG.md"
elif [ -n "$hub_digest" ] && ! jq -e --arg d "$hub_digest" 'map(endswith($d)) | any' <<<"$local_digests" >/dev/null; then
  echo "verdict:   $cur was rebuilt on Docker Hub (${hub_digest:7:12}); make upgrade VERSION=$cur pulls it"
else
  echo "verdict:   up to date"
fi
if [ "$(vdnc_conf VDNC_SEAL_S)" = softhsm ]; then
  hsm_tag=$(jq -r --arg t "$latest.hsm" '.[] | select(.name == $t) | select([.images[]? | select(.architecture == "arm64")] | length > 0) | "\(.name) (\(.digest[7:19]))"' <<<"$tags")
  echo "hsm:       vault-s runs the .hsm build: ${hsm_tag:-$latest.hsm NOT FOUND on Docker Hub for arm64 (not in the last 300 tags, or not published)}"
fi
echo "plugin:    vault-plugin-secrets-os $(vdnc_conf VDNC_OS_PLUGIN_VERSION); make upgrade registers it on a scratch node with the candidate first"
