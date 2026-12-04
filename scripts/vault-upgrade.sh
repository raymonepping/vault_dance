#!/usr/bin/env bash
# scripts/vault-upgrade.sh <X.Y.Z-ent> (make upgrade VERSION=): rolling
# upgrade of every Vault node to a newer Vault Enterprise image.
#
#   1. Refuse a downgrade (Raft data is not downgrade-safe); a minor or
#      major jump needs CONFIRM=yes.
#   2. Pull the arm64 image and check its architecture.
#   3. Gate: a scratch pair on the candidate (make ceremony-rehearsal
#      --scratch) must register and mount the OS plugin. GATE_ONLY=1 stops
#      here, so the gate can be proven without touching the lab.
#   4. make backup.
#   5. vault-1..3 one at a time: followers first, each must come back
#      unsealed on the new version with three voters; then the leader steps
#      down and is upgraded last.
#   6. vault-s last. On Shamir its restart seals it: in ceremony mode that
#      needs the custodians (BY=name,name or a terminal), checked before
#      step 4. On SoftHSM (VDNC_SEAL_S=softhsm) it unseals by itself: the
#      gate builds the candidate's HSM image and proves it opens a copy of
#      vault-s from the live token store and a fresh snapshot.
#   7. Re-pin VAULT_ENT_IMAGE in config/defaults.conf; the .hsm image
#      follows the pin (scripts/hsm-image.sh).
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"
cd "$VDNC_ROOT"
S="$VDNC_ROOT/scripts"

version=${1:-}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+-ent$ ]] || {
  echo "Usage: make upgrade VERSION=X.Y.Z-ent (make update shows the newest)" >&2
  exit 64
}
pinned=$(vdnc_conf VAULT_ENT_IMAGE)
cur=${pinned##*:}
new="${pinned%:*}:$version"
want="${version%-ent}+ent"
# vault-s on SoftHSM runs the .hsm build: 2.2.2+ent.hsm.
want_s=$want
[ "$(seal_mode)" = softhsm ] && want_s="$want.hsm"
if [ "$(printf '%s\n%s\n' "$cur" "$version" | sort -V | tail -1)" != "$version" ]; then
  echo "upgrade: $version is older than the pinned $cur. Raft data is not downgrade-safe; restore a backup instead." >&2
  exit 1
fi
IFS=. read -r a1 b1 _ <<<"${cur%-ent}"
IFS=. read -r a2 b2 _ <<<"${version%-ent}"
if { [ "$a1" != "$a2" ] || [ "$b1" != "$b2" ]; } && [ "${CONFIRM:-}" != yes ]; then
  echo "upgrade: $cur to $version is a minor or major jump. Read the upgrade notes, then CONFIRM=yes." >&2
  exit 1
fi
if grep -qE '^VAULT_ENT_IMAGE=' .env 2>/dev/null; then
  echo "upgrade: .env overrides VAULT_ENT_IMAGE; remove that line first so the pin in config/defaults.conf rules." >&2
  exit 1
fi

echo "== pull $new (arm64)"
podman pull -q --platform linux/arm64 "$new" >/dev/null
[ "$(podman image inspect "$new" --format '{{.Architecture}}')" = arm64 ] || {
  echo "upgrade: $new is not arm64 here; it would run emulated" >&2
  exit 1
}

echo "== gate: the OS plugin on a scratch pair running $version"
gate_env=(VDNC_STATE="$VDNC_ROOT/.secrets/rehearsal/vault" VDNC_CLUSTER_NODES=ceremony-1 VDNC_SEAL_NODE=ceremony-s VAULT_ENT_IMAGE="$new")
gate() {
  env "${gate_env[@]}" "$S/ceremony-rehearsal.sh" --scratch >/dev/null
  env "${gate_env[@]}" "$S/plugin-register.sh"
  env "${gate_env[@]}" bash -c '
    source "$1/common.sh"
    vault_node ceremony-1
    [ "$(vault_json | jq -r .version)" = "$2" ] || { echo "upgrade: the scratch node is not on $2" >&2; exit 1; }
    VAULT_TOKEN=$(jq -r .root_token "$VDNC_STATE/vault-init.json") vault secrets enable -path=os \
      -plugin-version="v$(vdnc_conf VDNC_OS_PLUGIN_VERSION)" vault-plugin-secrets-os >/dev/null
    VAULT_TOKEN=$(jq -r .root_token "$VDNC_STATE/vault-init.json") vault read -format=json os/config >/dev/null
    echo "upgrade: gate passed: the OS plugin mounts and answers on $2"
  ' _ "$S" "$want"
}
hsm_gate() { # vault-s on SoftHSM: the candidate's HSM image opens a copy of it
  local snap rc=0
  echo "== gate: vault-s's HSM image on $version opens a copy of vault-s"
  VAULT_ENT_IMAGE="$new" "$S/hsm-build.sh"
  snap=$(mktemp -d "${TMPDIR:-/tmp}/vdnc-gate.XXXXXX")
  (vault_node vault-s && vault_token seal-admin && vault operator raft snapshot save "$snap/vault-s.snap" >/dev/null) || rc=$?
  [ "$rc" = 0 ] && { VAULT_ENT_IMAGE="$new" "$S/hsm.sh" copy-proof --live "$snap" || rc=$?; }
  rm -rf "$snap"
  return "$rc"
}
rc=0
gate || rc=$?
"$S/ceremony-rehearsal.sh" --teardown >/dev/null
[ "$rc" != 0 ] || [ "$(seal_mode)" != softhsm ] || hsm_gate || rc=$?
[ "$rc" = 0 ] || {
  echo "upgrade: the gate failed on $version; nothing in the lab was changed" >&2
  exit 1
}
if [ "${GATE_ONLY:-}" = 1 ]; then
  echo "upgrade: GATE_ONLY=1, stopping before the lab"
  exit 0
fi

ceremony_guard
if [ "$(seal_mode)" = shamir ] && [ "$(ceremony_state seal)" = ceremony ] && [ -z "${BY:-}" ] && ! [ -t 0 ]; then
  echo "upgrade: vault-s's key is split; its restart needs custodians. Run in a terminal or pass BY=name,name." >&2
  exit 3
fi

echo "== backup"
"$S/backup.sh"

node_on() { # <node> [version]: unsealed on the new version
  vault_node "$1"
  vault_json 2>/dev/null | jq -e --arg v "${2:-$want}" '.sealed == false and .version == $v' >/dev/null
}
three_voters() {
  vault_cluster
  vault_token operator
  vault operator raft list-peers -format=json 2>/dev/null | jq -e '[.data.config.servers[] | select(.voter)] | length == 3' >/dev/null
  local rc=$?
  unset VAULT_TOKEN
  return "$rc"
}
upgrade_node() { # <node>
  local _
  echo "== $1"
  VAULT_ENT_IMAGE="$new" "$S/compose.sh" vault up -d --no-deps --force-recreate "$1" >/dev/null
  for _ in $(seq 1 60); do
    node_on "$1" && three_voters && {
      echo "upgrade: $1 on $want, three voters"
      return 0
    }
    sleep 3
  done
  echo "upgrade: $1 did not come back on $want with three voters. Stop here: make vault-status." >&2
  echo "         Roll this node back: ./scripts/compose.sh vault up -d --no-deps --force-recreate $1 (pinned image)" >&2
  return 1
}
leader() {
  local n
  for n in $VDNC_CLUSTER_NODES; do
    vault_node "$n"
    curl -sf --cacert "$VAULT_CACERT" "$VAULT_ADDR/v1/sys/leader" | jq -e '.is_self' >/dev/null 2>&1 && {
      echo "$n"
      return 0
    }
  done
  return 1
}

first=$(leader)
for n in $VDNC_CLUSTER_NODES; do
  [ "$n" = "$first" ] || node_on "$n" || upgrade_node "$n"
done
if ! node_on "$first"; then
  "$S/vault-stepdown.sh"
  upgrade_node "$first"
fi

echo "== vault-s"
VAULT_ENT_IMAGE="$new" "$S/compose.sh" seal up -d --no-deps --force-recreate vault-s >/dev/null
"$S/vault-unseal.sh"
node_on vault-s "$want_s" || {
  echo "upgrade: vault-s is not unsealed on $want_s" >&2
  exit 1
}

sed -i '' "s|^VAULT_ENT_IMAGE=.*|VAULT_ENT_IMAGE=$new|" config/defaults.conf
echo "upgrade: every node on $want; config/defaults.conf now pins $version"
echo "next: make verify && make plugin-register && make probe && make proof && make rotation-test"
