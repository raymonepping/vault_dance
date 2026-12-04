#!/bin/sh
# scripts/hsm-token-init.sh: runs INSIDE the one-shot hsm-init container
# (network none, uid 100) on vault-s's token store. Idempotent: an existing
# token is left alone. softhsm2-util takes the PINs only as arguments; they
# are visible to this container's own process list for a moment, nowhere else.
set -eu
label=${HSM_TOKEN_LABEL:?}
if softhsm2-util --show-slots | grep -E "Label: +$label +\$" >/dev/null; then
  echo "hsm-init: token $label already initialised"
  exit 0
fi
softhsm2-util --init-token --free --label "$label" \
  --pin "$(cat /run/secrets/hsm/user-pin)" --so-pin "$(cat /run/secrets/hsm/so-pin)" >/dev/null
echo "hsm-init: token $label initialised"
