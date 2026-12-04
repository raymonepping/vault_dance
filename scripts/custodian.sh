#!/usr/bin/env bash
# scripts/custodian.sh keygen <name> | intake <name> [public key file]
#
#   keygen  RSA 4096 in the custodian's own GNUPGHOME
#           (.secrets/custodians/<name>/gnupg). pinentry asks the passphrase:
#           it never goes in argv or a file. Exports the public key and the
#           revocation certificate next to it, then runs intake.
#   intake  pin a custodian's public key after proof of possession: they
#           decrypt a random challenge encrypted to it. With a file (a real
#           custodian's export, binary, armoured or base64) it is normalised
#           to base64 of the binary export first.
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"
# shellcheck source=scripts/ceremony-lib.sh
source "$VDNC_ROOT/scripts/ceremony-lib.sh"

cmd=${1:-}
name=${2:-}
custodian_valid_name "$name" || {
  echo "Usage: custodian.sh keygen <name> | intake <name> [file] (name: lower case, 2-32 chars)" >&2
  exit 64
}
mkdir -p "$VDNC_CUSTODIAN_DIR"
chmod 700 "$VDNC_CUSTODIAN_DIR"

case "$cmd" in
keygen)
  [ -t 0 ] || {
    echo "custodian keygen asks for a passphrase: run it in a terminal" >&2
    exit 3
  }
  echo "custodian $name: generating RSA 4096. Choose a passphrase you can type again later;"
  echo "save it in your password manager first. A passphrase nobody can type is a lost key."
  custodian_genkey "$name"
  echo "custodian $name: key ${VDNC_CUSTODIAN_DIR#"$VDNC_ROOT"/}/$name (fingerprint $(pubkey_fingerprint "$VDNC_CUSTODIAN_DIR/$name/public.b64" | cut -c1-16))"
  custodian_intake "$name"
  ;;
intake)
  if [ -n "${3:-}" ]; then
    mkdir -p "$VDNC_CUSTODIAN_DIR/$name"
    chmod 700 "$VDNC_CUSTODIAN_DIR/$name"
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/vp.XXXXXX")
    trap 'GNUPGHOME="$tmp" gpgconf --kill gpg-agent >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT
    if base64 -d <"$3" 2>/dev/null | gpg --batch --show-keys >/dev/null 2>&1; then
      base64 -d <"$3" >"$tmp/in"
    else
      cp "$3" "$tmp/in"
    fi
    GNUPGHOME="$tmp" gpg --batch --quiet --import "$tmp/in" 2>/dev/null
    GNUPGHOME="$tmp" gpg --batch --export | base64 | tr -d '\n' >"$VDNC_CUSTODIAN_DIR/$name/public.b64"
    chmod 600 "$VDNC_CUSTODIAN_DIR/$name/public.b64"
  fi
  custodian_intake "$name"
  ;;
*)
  echo "Usage: custodian.sh keygen <name> | intake <name> [file]" >&2
  exit 64
  ;;
esac
