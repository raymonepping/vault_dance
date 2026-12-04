#!/usr/bin/env bash
# tests/ceremony-lib.test.sh: the ceremony's pure helpers (no Vault, no gpg):
# key-set state, the switch guard, share shape, custodian names.
set -euo pipefail
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export VDNC_STATE="$T/vault" VDNC_CEREMONY_DIR="$T/ceremony" VDNC_CUSTODIAN_DIR="$T/custodians"
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/../scripts/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"
mkdir -p "$VDNC_STATE" "$VDNC_CEREMONY_DIR/seal"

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
is yes "$(ok custodian_valid_name cojan)" "plain name"
is no "$(ok custodian_valid_name 'Cojan; rm')" "bad name"

echo "ceremony-lib: $pass passed, $fail failed"
[ "$fail" = 0 ]
