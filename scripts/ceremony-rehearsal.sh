#!/usr/bin/env bash
# scripts/ceremony-rehearsal.sh (make ceremony-rehearsal): the whole bootstrap
# ceremony, and what can go wrong in it, on a throwaway vault-s and one
# throwaway cluster node (compose/ceremony) with synthetic custodians alice,
# bob and carol (no passphrase). It runs the same scripts the real ceremony
# runs, pointed at the scratch nodes and .secrets/rehearsal/. The real lab is
# not touched. Everything is removed at the end (KEEP=1 keeps it to debug).
#
#   --scratch   only steps 1 and 2: leave the scratch pair running with its
#               scoped tokens (make upgrade's plugin gate uses it, with
#               VAULT_ENT_IMAGE set to the candidate).
#   --teardown  remove the scratch pair and .secrets/rehearsal.
#   --hsm       the full rehearsal, then vault-s's move to SoftHSM, its
#               failures and the way back (make hsm-rehearsal,
#               docs/bootstrap-hsm.md). A pass is recorded for make hsm-migrate.
set -euo pipefail
umask 077
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
R="$ROOT/.secrets/rehearsal"
export VDNC_STATE="$R/vault" VDNC_CEREMONY_DIR="$R/ceremony" VDNC_CUSTODIAN_DIR="$R/custodians" \
  VDNC_BACKUP_ROOT="$R/backups" VDNC_SEAL_NODE=ceremony-s VDNC_CLUSTER_NODES=ceremony-1 \
  VDNC_CEREMONY=on VDNC_CEREMONY_THRESHOLD=2 VDNC_NO_PROMPT=1 VDNC_SEAL_S=shamir VDNC_HSM_DIR="$R/hsm"
# shellcheck source=scripts/common.sh
source "$ROOT/scripts/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$ROOT/scripts/ceremony-lib.sh"
S="$ROOT/scripts"
LOG="$ROOT/.secrets/rehearsal-last.log"

pass=0
fail=0
ok() {
  printf '  \033[32mPASS\033[0m %s\n' "$*"
  pass=$((pass + 1))
}
bad() {
  printf '  \033[31mFAIL\033[0m %s\n' "$*"
  fail=$((fail + 1))
}
expect_ok() {
  local msg=$1
  shift
  if "$@"; then ok "$msg"; else bad "$msg"; fi
}
expect_fail() {
  local msg=$1
  shift
  if "$@"; then bad "$msg"; else ok "$msg"; fi
}
step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
compose() { "$S/compose.sh" ceremony "$@"; }
root_of() { jq -r .root_token "$VDNC_STATE/$1-init.json"; }
with_root() { # <set> <cmd...>: the scratch init root token, rehearsal only
  local set=$1
  shift
  VAULT_TOKEN=$(root_of "$set") "$@"
}
no_rekey_running() { # <set>
  ceremony_node "$1"
  ceremony_auth "$1"
  local rc=0
  vault_get "$(ceremony_api "$1")/init" | jq -e '.started == false' >/dev/null || rc=$?
  unset VAULT_TOKEN
  return "$rc"
}
seal_status_is() { # <node> <t> <n>
  vault_node "$1"
  vault_json | jq -e --argjson t "$2" --argjson n "$3" '.t == $t and .n == $n' >/dev/null
}
unsealed() {
  vault_node "$1"
  vault_json | jq -e '.sealed == false' >/dev/null
}
seal_vault_s() { # with a regenerated root in $VDNC_STATE/root-seal
  vault_node ceremony-s
  VAULT_TOKEN=$(cat "$VDNC_STATE/root-seal") vault operator seal >/dev/null
}
# The rehearsal's backup, the way make backup builds one.
make_backup() {
  local d
  d="$VDNC_BACKUP_ROOT/$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$d"
  vault_node ceremony-s
  with_root seal vault operator raft snapshot save "$d/vault-s.snap" >/dev/null
  vault_node ceremony-1
  with_root vault vault operator raft snapshot save "$d/cluster.snap" >/dev/null
  tar -C "$R" -czf "$d/secrets.tgz" vault
}

teardown() {
  # With the HSM override, so its volume and init service go too.
  VDNC_SEAL_S=softhsm compose down -v --remove-orphans >/dev/null 2>&1 || true
  podman rm -f vdnc-hsm_copy vdnc-ceremony_hsm_init vdnc-hsm_plain >/dev/null 2>&1 || true
  podman volume rm -f vdnc-ceremony_ceremony-s-hsm vdnc-hsm_copy_tokens vdnc-hsm_copy_data >/dev/null 2>&1 || true
  podman network rm vdnc-ceremony >/dev/null 2>&1 || true
  rm -rf "$R"
}
finish() {
  local rc=$?
  if [ "${KEEP:-}" = 1 ]; then
    echo "rehearsal: KEEP=1, left vdnc-ceremony_* and ${R#"$ROOT"/} in place"
  else
    teardown
  fi
  exit "$rc"
}

mode=${1:-full}
if [ "$mode" = --teardown ]; then
  teardown
  echo "rehearsal: scratch pair and ${R#"$ROOT"/} removed"
  exit 0
fi
[ -s "$ROOT/.secrets/vault/vault.hclic" ] || {
  echo "rehearsal: no licence (make license)" >&2
  exit 1
}
# The real vault-s, as the rehearsal found it: it must look the same at the end.
real_seal() { bash -c "VDNC_STATE= VDNC_SEAL_NODE=vault-s; source '$S/common.sh'; vault_node vault-s; vault_json | jq -r '\"\(.type) sealed=\(.sealed) \(.t) of \(.n)\"'"; }
real_before=$(real_seal)
teardown
mkdir -p "$VDNC_STATE"
chmod 700 "$R" "$VDNC_STATE"
: >"$R/seal-token"
cp "$ROOT/vault/vault-s/config.hcl" "$R/vault-s.hcl"
export VDNC_SEAL_CONFIG="$R/vault-s.hcl"
trap finish EXIT
exec > >(tee "$LOG") 2>&1

step "1 scratch vault-s, 1-of-1 plaintext key (today's state)"
compose up -d ceremony-s >/dev/null
vault_node ceremony-s
vault_wait reachable 60
vault operator init -format=json -key-shares=1 -key-threshold=1 >"$VDNC_STATE/seal-init.json"
expect_ok "plaintext unseal path (make unseal as built)" "$S/vault-unseal.sh"
vault_wait active 30
with_root seal vault secrets enable transit >/dev/null
with_root seal vault write -f transit/keys/autounseal >/dev/null
# The autounseal policy as the lab had it before 2026-12-04: no renew-self
# (step 2c fixes it with make seal-policies).
sed '/^# The node renews its own token/,$d' "$ROOT/vault/policies/autounseal.hcl" >"$R/autounseal-old.hcl"
with_root seal vault policy write autounseal "$R/autounseal-old.hcl" >/dev/null
# The token role and the token exactly as vault-bootstrap.sh makes them.
with_root seal vault write auth/token/roles/autounseal allowed_policies=autounseal \
  orphan=true renewable=true token_period=720h token_type=service token_no_default_policy=true >/dev/null
mkdir -p "$VDNC_STATE/tokens" "$VDNC_STATE/seal"
# The seal-admin policy as a vault-s from before the ceremony has it: without
# sys/rekey and sys/generate-root (step 2b closes that gap).
sed '/^# Bootstrap ceremony/,$d' "$ROOT/vault/policies/seal-admin.hcl" >"$R/seal-admin-old.hcl"
with_root seal vault policy write seal-admin "$R/seal-admin-old.hcl" >/dev/null
with_root seal vault token create -orphan -period=24h -policy=seal-admin -field=token >"$VDNC_STATE/tokens/seal-admin"
t=$(VAULT_TOKEN=$(cat "$VDNC_STATE/tokens/seal-admin") vault token create -role=autounseal -display-name=vdnc-seal-ceremony-1 -field=token)
printf '%s' "$t" >"$R/seal-token"
printf '%s' "$t" >"$VDNC_STATE/seal/ceremony-1"
unset t

step "2 scratch cluster node, auto-unseal through it, 1-of-1 recovery key"
compose up -d ceremony-1 >/dev/null
vault_node ceremony-1
vault_wait reachable 60
vault operator init -format=json -recovery-shares=1 -recovery-threshold=1 >"$VDNC_STATE/vault-init.json"
vault_wait active 60
ok "ceremony-1 unsealed itself through the scratch vault-s"
renewed_by_node() { "$S/seal-token-status.sh" | awk '$1 == "ceremony-1" && $4 != "never"' | grep -c accepted; }
expect_fail "as built: the node cannot renew its own seal token" renewed_by_node
with_root vault vault policy write operator "$ROOT/vault/policies/operator.hcl" >/dev/null
with_root vault vault token create -orphan -period=24h -policy=operator -field=token >"$VDNC_STATE/tokens/operator"
with_root vault vault secrets enable -path=kv kv-v2 >/dev/null
with_root vault vault audit enable file file_path=/vault/audit/vault-audit.log mode=0600 >/dev/null
expect_ok "both sets start plaintext" test "$(ceremony_state seal)$(ceremony_state vault)" = plaintextplaintext
step "2b the vault-s token gap: seal-admin from before the ceremony"
seal_admin_may() { (vault_node ceremony-s && vault_token seal-admin && vault_get sys/generate-root/attempt >/dev/null 2>&1); }
expect_fail "the old seal-admin may not call sys/generate-root" seal_admin_may
expect_ok "make seal-admin-grant" "$S/seal-admin-grant.sh"
expect_ok "seal-admin may now call sys/generate-root" seal_admin_may
expect_ok "the config is byte for byte as before" cmp -s "$ROOT/vault/vault-s/config.hcl" "$R/vault-s.hcl"
expect_fail "generate-root needs a token again" bash -c "source '$S/common.sh'; source '$S/ceremony-lib.sh'; vault_node ceremony-s; vault_get sys/generate-root/attempt"
expect_ok "no regenerated root left behind" test ! -e "$VDNC_STATE/root-seal"
expect_ok "make seal-admin-grant again: nothing to do" "$S/seal-admin-grant.sh"

step "2c seal tokens the node renews: make seal-policies, then a restart"
expect_ok "make seal-policies (plaintext key, seal-admin token)" "$S/seal-policies.sh"
expect_ok "no regenerated root left behind" test ! -e "$VDNC_STATE/root-seal"
compose restart ceremony-1 >/dev/null 2>&1
vault_node ceremony-1
vault_wait unsealed 60
expect_ok "after a restart the node renews its own seal token (make seal-token-status)" renewed_by_node
expect_ok "make seal-policies again: nothing to do" "$S/seal-policies.sh"

if [ "$mode" = --scratch ]; then
  trap - EXIT
  echo "rehearsal: scratch pair up on $(vault_json | jq -r .version) (ceremony-s, ceremony-1); --teardown removes it"
  exit 0
fi

step "3 custodians: synthetic keys, proof of possession, pins"
for c in alice bob carol; do
  custodian_genkey "$c" --no-protection
  expect_ok "$c: proof of possession and pin (make custodian-intake)" "$S/custodian.sh" intake "$c"
done
custodian_genkey mallory --no-protection
expect_ok "three custodians pinned, keys match" custodian_check_all

step "4 drill: no fresh backup"
expect_fail "rekey refused without a backup" "$S/ceremony.sh" rekey vault
expect_ok "no rekey started" no_rekey_running vault
make_backup
ok "backup taken (snapshots and init files)"

step "5 drill: a swapped public key"
cp "$VDNC_CUSTODIAN_DIR/carol/public.b64" "$R/carol.pub.keep"
cp "$VDNC_CUSTODIAN_DIR/mallory/public.b64" "$VDNC_CUSTODIAN_DIR/carol/public.b64"
expect_fail "rekey refused: carol's key file no longer matches her pin" "$S/ceremony.sh" rekey vault
expect_ok "no rekey started" no_rekey_running vault
cp "$R/carol.pub.keep" "$VDNC_CUSTODIAN_DIR/carol/public.b64"

step "6 drill: a custodian cannot open her share (rekey cancelled before it applies)"
mv "$VDNC_CUSTODIAN_DIR/carol/gnupg" "$R/carol.gnupg.keep"
expect_fail "rekey stops when carol cannot decrypt" env BY=alice,bob "$S/ceremony.sh" rekey seal
mv "$R/carol.gnupg.keep" "$VDNC_CUSTODIAN_DIR/carol/gnupg"
expect_ok "Vault has no rekey in progress (cancelled)" no_rekey_running seal
expect_ok "seal set still plaintext, no pending shares" test "$(ceremony_state seal)" = plaintext -a ! -e "$VDNC_CEREMONY_DIR/seal.pending"
vault_node ceremony-s
with_root seal vault operator seal >/dev/null
expect_ok "the OLD key still unseals vault-s after the cancelled rekey" "$S/vault-unseal.sh"

step "7 rekey the cluster's recovery keys (low stakes first)"
expect_ok "rekey vault: 2 of 3, verified by alice and bob" env BY=alice,bob "$S/ceremony.sh" rekey vault
expect_ok "vault set is split, no plaintext recovery key on disk" test "$(ceremony_state vault)" = ceremony
expect_ok "Vault reports recovery 2 of 3" seal_status_is ceremony-1 2 3

step "8 rekey vault-s's unseal keys"
expect_ok "rekey seal: 2 of 3, verified by bob and carol" env BY=bob,carol "$S/ceremony.sh" rekey seal
expect_ok "seal set is split, no plaintext unseal key on disk" test "$(ceremony_state seal)" = ceremony
expect_ok "Vault reports unseal 2 of 3" seal_status_is ceremony-s 2 3
for set in seal vault; do
  for c in alice bob carol; do expect_ok "selftest $set/$c" "$S/ceremony.sh" selftest "$set" "$c"; done
done
"$S/ceremony.sh" status
expect_ok "make ceremony-live-proof by alice and bob" env BY=alice,bob "$S/ceremony.sh" live-proof
expect_ok "no regenerated root left behind" test ! -e "$VDNC_STATE/root-seal"

step "9 live proof: quorum root, seal vault-s, the cluster keeps serving, unseal by custodians"
expect_ok "root-regen seal by alice and carol" env BY=alice,carol "$S/root-regen.sh" seal
seal_vault_s
expect_ok "vault-s is sealed" test "$(vault_node ceremony-s && vault_json | jq -r .sealed)" = true
expect_ok "ceremony-1 still serves while vault-s is sealed" unsealed ceremony-1
rc=0
"$S/vault-unseal.sh" </dev/null || rc=$?
expect_ok "no terminal and no BY: make unseal stops with exit 3, never hangs ($rc)" test "$rc" = 3
expect_fail "switch off while the keys are split: refused" env VDNC_CEREMONY=off "$S/vault-unseal.sh"
expect_ok "unseal by alice and bob" env BY=alice,bob "$S/vault-unseal.sh"
compose restart ceremony-1 >/dev/null
vault_node ceremony-1
expect_ok "ceremony-1 restarted and unsealed itself through vault-s" vault_wait unsealed 60
expect_ok "root-revoke seal" "$S/root-regen.sh" --revoke seal

step "10 drill: alice's key is lost"
mv "$VDNC_CUSTODIAN_DIR/alice/gnupg" "$R/alice.gnupg.lost"
expect_fail "alice cannot open her share" "$S/ceremony.sh" selftest seal alice
expect_ok "root-regen seal by bob and carol" env BY=bob,carol "$S/root-regen.sh" seal
seal_vault_s
expect_ok "bob and carol unseal vault-s without alice" env BY=bob,carol "$S/vault-unseal.sh"
expect_ok "root-revoke seal" "$S/root-regen.sh" --revoke seal
expect_ok "root-regen vault (recovery keys) by bob and carol" env BY=bob,carol "$S/root-regen.sh" vault
vault_node ceremony-1
token_works() { VAULT_TOKEN=$(cat "$VDNC_STATE/root-vault") vault token lookup >/dev/null 2>&1; }
expect_ok "that root token works on the cluster" token_works
expect_ok "root-revoke vault" "$S/root-regen.sh" --revoke vault

step "10b Murder on the Dance Floor on the scratch cluster, alice still missing"
expect_ok "drill-break-glass by bob and carol" env BY=bob,carol "$S/drill.sh" break-glass
expect_ok "no regenerated root left behind" test ! -e "$VDNC_STATE/root-vault"
"$S/drill.sh" evidence | tee "$R/evidence.txt"
expect_ok "evidence: the generate-root calls are audited" grep -c 'sys/generate-root/update' "$R/evidence.txt"
expect_ok "evidence: the root's own requests are audited" grep -c 'the rebuilt root' "$R/evidence.txt"
expect_ok "evidence: the marker write is audited" grep -c 'kv/data/dance/drill/' "$R/evidence.txt"
expect_ok "evidence: the revoke is audited" grep -c 'auth/token/revoke-self' "$R/evidence.txt"

step "11 handover: dave replaces alice (a fresh rekey from the current shares)"
custodian_genkey dave --no-protection
grep -v '^alice ' "$VDNC_CUSTODIAN_DIR/fingerprints" >"$R/fp.new"
mv "$R/fp.new" "$VDNC_CUSTODIAN_DIR/fingerprints"
expect_ok "dave: proof of possession and pin (make custodian-intake)" "$S/custodian.sh" intake dave
make_backup
expect_ok "rekey seal from the current split, authorised by bob and carol" env BY=bob,carol "$S/ceremony.sh" rekey seal
expect_ok "the superseded shares are kept aside, not reused" test -n "$(find "$VDNC_CEREMONY_DIR" -maxdepth 1 -name 'seal.superseded-*')"
expect_ok "manifest names bob, carol, dave" test "$(jq -r '[.custodians[].name] | join(",")' "$VDNC_CEREMONY_DIR/seal/manifest.json")" = bob,carol,dave
expect_ok "root-regen seal by dave and bob (new shares)" env BY=dave,bob "$S/root-regen.sh" seal
seal_vault_s
expect_ok "carol and dave unseal vault-s" env BY=carol,dave "$S/vault-unseal.sh"
expect_ok "root-revoke seal" "$S/root-regen.sh" --revoke seal

if [ "$mode" = --hsm ]; then
  step "H1 vault-s's HSM: image, PINs, token"
  hsm_img=$("$S/hsm-image.sh")
  podman image exists "$hsm_img" || "$S/hsm-build.sh"
  expect_ok "make hsm-init (scratch PINs and token)" env VDNC_SEAL_S=softhsm "$S/hsm.sh" init
  expect_ok "make hsm-init again: nothing to do" env VDNC_SEAL_S=softhsm "$S/hsm.sh" init
  expect_ok "the token holds no keys yet" test "$(hsm_objects)" = 0
  cluster_id=$(vault_node ceremony-s && vault_json | jq -r .cluster_id)

  step "H2 refusals before the migration"
  export VDNC_SEAL_S=softhsm
  expect_fail "switch says softhsm, vault-s still Shamir: make unseal refuses" "$S/vault-unseal.sh"
  expect_fail "make hsm-migrate refuses without a backup from the last hour" env VDNC_BACKUP_ROOT="$R/no-backups" BY=bob,carol "$S/hsm.sh" migrate
  rc=0
  "$S/hsm.sh" migrate </dev/null >/dev/null 2>&1 || rc=$?
  expect_ok "make hsm-migrate refuses without a terminal and without BY ($rc)" test "$rc" != 0
  expect_ok "vault-s untouched: Shamir, unsealed" test "$(seal_reported)" = shamir -a "$(vault_node ceremony-s && vault_json | jq -r .sealed)" = false

  step "H3a a migration that stops half way goes back to Shamir"
  make_backup
  mv "$VDNC_CUSTODIAN_DIR/carol/gnupg" "$R/carol.gnupg.keep"
  rc=0
  out=$(env BY=bob,carol "$S/hsm.sh" migrate 2>&1) || rc=$?
  mv "$R/carol.gnupg.keep" "$VDNC_CUSTODIAN_DIR/carol/gnupg"
  printf '%s\n' "$out" | sed 's/^/  | /'
  expect_ok "make hsm-migrate stops when carol cannot decrypt ($rc)" test "$rc" != 0
  expect_ok "the revert ran: vault-s back on its Shamir config" grep -c 'putting vault-s back on its Shamir config' <<<"$out"
  expect_ok "vault-s runs Shamir, sealed" bash -c "source '$S/common.sh'; vault_node ceremony-s; vault_json | jq -e '.type == \"shamir\" and .sealed == true' >/dev/null"
  expect_ok "bob and dave unseal it with their unseal shares" env VDNC_SEAL_S=shamir BY=bob,dave "$S/vault-unseal.sh"
  expect_ok "same data after the stopped attempt" test "$(vault_node ceremony-s && vault_json | jq -r .cluster_id)" = "$cluster_id"
  echo "  measured: $(hsm_objects) key object(s) left in the token store by the stopped attempt"
  compose restart ceremony-1 >/dev/null 2>&1
  vault_node ceremony-1
  expect_ok "ceremony-1 restarts and unseals through the Shamir vault-s" vault_wait unsealed 60

  step "H3 migrate the scratch vault-s to SoftHSM (two custodians)"
  make_backup
  expect_ok "make hsm-migrate by bob and carol" env BY=bob,carol "$S/hsm.sh" migrate
  expect_ok "vault-s reports pkcs11 with recovery keys" bash -c "source '$S/common.sh'; vault_node ceremony-s; vault_json | jq -e '.type == \"pkcs11\" and .recovery_seal == true' >/dev/null"
  expect_ok "the custodians' shares carried over: recovery 2 of 3" seal_status_is ceremony-s 2 3
  echo "  measured: $(hsm_objects) key objects in the token store"
  expect_ok "Vault created its keys in the token store (2 or more objects)" test "$(hsm_objects)" -ge 2
  expect_ok "same storage: cluster id unchanged" test "$(vault_node ceremony-s && vault_json | jq -r .cluster_id)" = "$cluster_id"
  expect_ok "generate_key is off again on the running vault-s" bash -c "podman container inspect vdnc-ceremony_s --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -x VAULT_HSM_GENERATE_KEY=false"
  expect_ok "make hsm-status agrees" "$S/hsm.sh" status
  expect_ok "the backup in the migration run holds the token store, PGP to the custodians" test -s "$(find "$VDNC_BACKUP_ROOT" -name hsm.tar.gpg | sort | tail -1)"
  expect_fail "no PIN inside any secrets.tgz" bash -c "for f in \$(find '$VDNC_BACKUP_ROOT' -name secrets.tgz); do tar -tzf \"\$f\"; done | grep -c 'hsm/'"

  step "H4 restarts need nobody"
  expect_ok "make hsm-proof: vault-s and ceremony-1 restart, both unseal" "$S/hsm.sh" proof
  expect_ok "make unseal on an unsealed HSM vault-s: nothing asked" "$S/vault-unseal.sh" </dev/null
  expect_fail "ceremony live-proof refuses on SoftHSM" env BY=bob,carol "$S/ceremony.sh" live-proof

  step "H5 the custodians still hold root (recovery shares)"
  expect_ok "rekeys of the seal set now go to sys/rekey-recovery-key" test "$(ceremony_api seal)" = sys/rekey-recovery-key
  expect_ok "root-regen seal with recovery shares by dave and bob" env BY=dave,bob "$S/root-regen.sh" seal
  vault_node ceremony-s
  echo "  measured: sys/sealwrap/rewrap says $(VAULT_TOKEN=$(cat "$VDNC_STATE/root-seal") vault read -format=json sys/sealwrap/rewrap 2>&1 | jq -c '.data // .' 2>/dev/null | head -c 200)"
  expect_ok "root-revoke seal" "$S/root-regen.sh" --revoke seal
  expect_ok "make seal-policies on SoftHSM (quorum with recovery shares)" env BY=bob,carol "$S/seal-policies.sh"
  expect_ok "rekey the seal set (recovery keys) by bob and carol, 2 of 3" env BY=bob,carol "$S/ceremony.sh" rekey seal
  expect_ok "Vault reports recovery 2 of 3 after the rekey" seal_status_is ceremony-s 2 3
  expect_ok "root-regen seal with the NEW recovery shares by carol and dave" env BY=carol,dave "$S/root-regen.sh" seal
  expect_ok "root-revoke seal" "$S/root-regen.sh" --revoke seal

  step "H6 a wrong PIN"
  cp "$VDNC_HSM_DIR/user-pin" "$R/user-pin.keep"
  printf 'wrong-pin-0000' >"$VDNC_HSM_DIR/user-pin"
  hsm_compose restart ceremony-s >/dev/null 2>&1 || true
  sleep 8
  expect_fail "with a wrong PIN vault-s does not unseal" bash -c "source '$S/common.sh'; vault_node ceremony-s; vault_json 2>/dev/null | jq -e '.sealed == false' >/dev/null"
  echo "  measured: container $(vdnc_container_state vdnc-ceremony_s); Vault says: $(podman logs --tail 40 vdnc-ceremony_s 2>&1 | grep -A1 'error parsing Seal' | tail -2 | tr '\n' ' ' | cut -c1-300)"
  rc=0
  out=$("$S/vault-unseal.sh" </dev/null 2>&1) || rc=$?
  expect_ok "make unseal fails ($rc), names the HSM and asks nobody" bash -c "[ '$rc' != 0 ] && grep -q 'HSM fault at start' <<<\"\$1\" && ! grep -q 'custodian' <<<\"\$1\"" _ "$out"
  cp "$R/user-pin.keep" "$VDNC_HSM_DIR/user-pin"
  hsm_compose up -d --force-recreate --no-deps ceremony-s >/dev/null 2>&1
  vault_node ceremony-s
  expect_ok "the right PIN again: vault-s unseals by itself" vault_wait unsealed 60
  expect_ok "same data after the wrong PIN" test "$(vault_json | jq -r .cluster_id)" = "$cluster_id"

  step "H7 the token store is lost: restore it from the backup (one custodian)"
  hsm_compose stop ceremony-s >/dev/null 2>&1
  hsm_compose rm -f ceremony-s >/dev/null 2>&1
  podman volume rm -f "$(hsm_volume)" >/dev/null
  hsm_compose up -d --no-deps ceremony-s >/dev/null 2>&1 || true
  sleep 8
  expect_fail "without its token store vault-s does not unseal" bash -c "source '$S/common.sh'; vault_node ceremony-s; vault_json 2>/dev/null | jq -e '.sealed == false' >/dev/null"
  echo "  measured: container $(vdnc_container_state vdnc-ceremony_s); Vault says: $(podman logs --tail 40 vdnc-ceremony_s 2>&1 | grep 'error parsing Seal' | tail -1 | cut -c1-300)"
  hsm_compose rm -fs ceremony-s >/dev/null 2>&1
  podman volume rm -f "$(hsm_volume)" >/dev/null
  latest=$(dirname "$(find "$VDNC_BACKUP_ROOT" -name hsm.tar.gpg | sort | tail -1)")
  expect_ok "make hsm-restore from ${latest#"$ROOT"/} (carol decrypts): vault-s unseals on it" env BY=carol "$S/hsm.sh" restore "$latest"
  expect_fail "make hsm-restore again: refuses, the token store exists" env BY=carol "$S/hsm.sh" restore "$latest"
  vault_node ceremony-s
  expect_ok "same data" test "$(vault_json | jq -r .cluster_id)" = "$cluster_id"
  expect_ok "make hsm-copy-proof: the backup opens a throwaway copy" env BY=dave "$S/hsm.sh" copy-proof "$latest"

  step "H8 the plain image cannot run the pkcs11 stanza"
  podman rm -f vdnc-hsm_plain >/dev/null 2>&1 || true
  podman run -d --name vdnc-hsm_plain --network none --user 100:1000 -e VAULT_LICENSE_PATH=/vault/config/vault.hclic \
    -v "$ROOT/vault/vault-s/config.hcl:/vault/config/config.hcl:ro" -v "$ROOT/vault/vault-s/seal-pkcs11.hcl:/vault/config/seal.hcl:ro" \
    -v "$ROOT/vault-tls:/vault/config/tls:ro" -v "$ROOT/.secrets/vault/vault.hclic:/vault/config/vault.hclic:ro" \
    --entrypoint vault "$(vdnc_conf VAULT_ENT_IMAGE)" server -config=/vault/config/config.hcl -config=/vault/config/seal.hcl >/dev/null
  sleep 5
  echo "  measured: $(vdnc_container_state vdnc-hsm_plain); Vault says: $(podman logs vdnc-hsm_plain 2>&1 | grep -v '^$' | tail -2 | tr '\n' ' ' | cut -c1-300)"
  expect_fail "the plain image does not run with a pkcs11 seal" test "$(vdnc_container_state vdnc-hsm_plain)" = running
  podman rm -f vdnc-hsm_plain >/dev/null 2>&1 || true

  step "H9 the way back to Shamir with the recovery shares"
  make_backup
  expect_fail "make hsm-rollback refuses without CONFIRM=yes" env BY=bob,carol "$S/hsm.sh" rollback
  expect_ok "make hsm-rollback CONFIRM=yes by bob and carol" env CONFIRM=yes BY=bob,carol "$S/hsm.sh" rollback
  export VDNC_SEAL_S=shamir
  expect_ok "vault-s runs Shamir again, unseal 2 of 3" bash -c "source '$S/common.sh'; vault_node ceremony-s; vault_json | jq -e '.type == \"shamir\" and .t == 2 and .n == 3 and .sealed == false' >/dev/null"
  expect_ok "same data" test "$(vault_node ceremony-s && vault_json | jq -r .cluster_id)" = "$cluster_id"
  compose restart ceremony-1 >/dev/null 2>&1
  vault_node ceremony-1
  expect_ok "ceremony-1 restarted and unsealed through the Shamir vault-s" vault_wait unsealed 60
  expect_ok "rekeys of the seal set go to sys/rekey again" test "$(ceremony_api seal)" = sys/rekey
fi

step "12 nothing secret in the rehearsal's own output"
patterns="$R/patterns"
: >"$patterns"
for c in bob carol dave; do share_decrypt "$VDNC_CEREMONY_DIR/seal" "$c" 2>/dev/null >>"$patterns" && echo >>"$patterns"; done
for c in bob carol; do share_decrypt "$VDNC_CEREMONY_DIR/vault" "$c" 2>/dev/null >>"$patterns" && echo >>"$patterns"; done
tar -xOzf "$(find "$VDNC_BACKUP_ROOT" -name secrets.tgz | sort | head -1)" vault/seal-init.json vault/vault-init.json |
  jq -r '.root_token, (.unseal_keys_b64 // [])[], (.unseal_keys_hex // [])[], (.recovery_keys_b64 // [])[], (.recovery_keys_hex // [])[]' >>"$patterns"
for f in "$VDNC_HSM_DIR/user-pin" "$VDNC_HSM_DIR/so-pin"; do [ -s "$f" ] && { cat "$f"; echo; } >>"$patterns"; done
sed -i '' '/^$/d' "$patterns"
expect_ok "$(wc -l <"$patterns" | tr -d ' ') shares, keys and tokens collected to search for" test "$(wc -l <"$patterns" | tr -d ' ')" -ge 9
expect_fail "none of them appears in the log" grep -F -c -f "$patterns" "$LOG"
expect_fail "no hvs. token appears in the log" grep -E -c 'hvs\.[A-Za-z0-9_-]{20,}' "$LOG"
podman exec vdnc-ceremony_1 cat /vault/audit/vault-audit.log >"$R/audit.log"
expect_fail "none of them appears in the scratch cluster's audit log" grep -F -c -f "$patterns" "$R/audit.log"
expect_ok "the audit log does hold the generate-root and rekey calls (HMACed)" grep -c 'sys/rekey-recovery-key/verify' "$R/audit.log"
rm -f "$patterns"

step "13 the real lab was not touched"
expect_ok "real vault-s unsealed, still $real_before" test "$(real_seal)" = "$real_before"

printf '\nrehearsal: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ] || exit 1
# make hsm-migrate requires a pass today on the image it will run.
if [ "$mode" = --hsm ]; then
  printf '%s %s\n' "$(date -u +%F)" "$(podman image inspect "$("$S/hsm-image.sh")" --format '{{.Id}}')" >"$ROOT/.secrets/hsm-rehearsal-pass"
  echo "rehearsal: HSM pass recorded for make hsm-migrate (.secrets/hsm-rehearsal-pass)"
fi
