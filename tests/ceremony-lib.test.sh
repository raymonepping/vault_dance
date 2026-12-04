#!/usr/bin/env bash
# tests/ceremony-lib.test.sh: the ceremony's pure helpers (no Vault, no gpg):
# key-set state, the switch guard, share shape, custodian names, the seal
# mode guard and the HSM image name.
set -euo pipefail
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export VDNC_STATE="$T/vault" VDNC_CEREMONY_DIR="$T/ceremony" VDNC_CUSTODIAN_DIR="$T/custodians"
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/../scripts/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"
mkdir -p "$VDNC_STATE" "$VDNC_CEREMONY_DIR/seal"
# No Vault here: what vault-s "reports" is set per test.
seal_reported() { printf '%s' "${FAKE_SEAL:-unreachable}"; }
export VDNC_SEAL_S=shamir

pass=0
fail=0
is() { # <want> <got> <what>
  if [ "$1" = "$2" ]; then pass=$((pass + 1)); else
    echo "FAIL $3: want '$1', got '$2'"
    fail=$((fail + 1))
  fi
}
ok() { if "$@" >/dev/null 2>&1; then echo yes; else echo no; fi; }

is none "$(ceremony_state seal)" "no init file"
echo '{"unseal_keys_b64":["k"]}' >"$VDNC_STATE/seal-init.json"
is plaintext "$(ceremony_state seal)" "plaintext key"
echo '{"set":"seal"}' >"$VDNC_CEREMONY_DIR/seal/manifest.json"
is mixed "$(ceremony_state seal)" "key and manifest"
echo '{}' >"$VDNC_STATE/seal-init.json"
is ceremony "$(ceremony_state seal)" "manifest only"
is no "$(ok ceremony_key_field bogus)" "unknown set"

VDNC_CEREMONY=off is no "$(VDNC_CEREMONY=off ok ceremony_guard)" "switch off, keys split"
is yes "$(VDNC_CEREMONY=on ok ceremony_guard)" "switch on, keys split"
rm "$VDNC_CEREMONY_DIR/seal/manifest.json"
echo '{"unseal_keys_b64":["k"]}' >"$VDNC_STATE/seal-init.json"
is yes "$(VDNC_CEREMONY=off ok ceremony_guard)" "switch off, plaintext"
is yes "$(VDNC_CEREMONY=on ok ceremony_guard)" "switch on, plaintext (before the rekey)"

is yes "$(ok share_valid "$(printf '%066d' 0 | tr 0 a)")" "hex 33 bytes"
is yes "$(ok share_valid "$(head -c 32 /dev/zero | base64)")" "base64 32 bytes"
is no "$(ok share_valid "$(printf '%064d' 0 | tr 0 a)x")" "not hex, not base64"
is no "$(ok share_valid 'abc", "x":"')" "JSON injection"
is no "$(ok share_valid "$(head -c 16 /dev/zero | base64)")" "too short"
is yes "$(ok custodian_valid_name carol)" "plain name"
is no "$(ok custodian_valid_name 'Carol; rm')" "bad name"

# Seal mode: the switch must agree with what vault-s reports.
for c in shamir:shamir:yes softhsm:pkcs11:yes shamir:pkcs11:no softhsm:shamir:no shamir:unreachable:yes softhsm:unreachable:yes bogus:shamir:no; do
  IFS=: read -r mode rep want <<<"$c"
  is "$want" "$(VDNC_SEAL_S=$mode FAKE_SEAL=$rep ok seal_guard)" "seal_guard $mode vs $rep"
done
is no "$(VDNC_SEAL_S=shamir FAKE_SEAL=pkcs11 ok ceremony_guard)" "ceremony_guard includes the seal mode"
is sys/rekey "$(VDNC_SEAL_S=shamir ceremony_api seal)" "seal set rekeys unseal keys on Shamir"
is sys/rekey-recovery-key "$(VDNC_SEAL_S=softhsm ceremony_api seal)" "seal set rekeys recovery keys on SoftHSM"
is sys/rekey-recovery-key "$(VDNC_SEAL_S=shamir ceremony_api vault)" "cluster set is always recovery keys"
is recovery "$(VDNC_SEAL_S=softhsm seal_set_role)" "seal set role on SoftHSM"

# The HSM image follows the pin; odd tags are refused.
H="$VDNC_ROOT/scripts/hsm-image.sh"
is localhost/x/vault-hsm:2.2.2-ent "$(VDNC_IMAGE_PREFIX=localhost/x "$H" docker.io/hashicorp/vault-enterprise:2.2.2-ent)" "hsm image name"
is docker.io/hashicorp/vault-enterprise:2.3.0-ent.hsm "$("$H" --base docker.io/hashicorp/vault-enterprise:2.3.0-ent)" "hsm base image"
is no "$(ok "$H" docker.io/hashicorp/vault-enterprise:2.2.2-ent.hsm)" "refuses an .hsm tag as the pin"
is no "$(ok "$H" docker.io/hashicorp/vault-enterprise:2.2.2-ent.fips1403)" "refuses a fips tag"
is no "$(ok "$H" docker.io/hashicorp/vault-enterprise:latest)" "refuses latest"

# PINs: created once, 32 characters, never overwritten.
export VDNC_HSM_DIR="$T/hsm"
hsm_pins >/dev/null
first=$(cat "$VDNC_HSM_DIR/user-pin")
is 32 "$(wc -c <"$VDNC_HSM_DIR/user-pin" | tr -d ' ')" "user PIN length"
hsm_pins >/dev/null
is "$first" "$(cat "$VDNC_HSM_DIR/user-pin")" "PIN never overwritten"
is no "$([ "$first" = "$(cat "$VDNC_HSM_DIR/so-pin")" ] && echo yes || echo no)" "user and SO PIN differ"

echo "ceremony-lib: $pass passed, $fail failed"
[ "$fail" = 0 ]
