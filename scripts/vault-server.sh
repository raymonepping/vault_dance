#!/bin/sh
# scripts/vault-server.sh: entrypoint of every Vault server container.
set -eu

# Podman runs uid 100 without a usable HOME for the vault CLI's token helper.
export HOME=/tmp

# The Transit seal token is a file, never an environment variable in a compose
# file. vault-s has none (Shamir). It is read once, here: a replaced token is
# used from the next start on. Vault renews it while it runs.
if [ -e /run/secrets/transit-token ]; then
  [ -s /run/secrets/transit-token ] || {
    echo '[vault-server] the seal token file is empty; run make vault-bootstrap.' >&2
    exit 1
  }
  VAULT_TOKEN=$(cat /run/secrets/transit-token)
  export VAULT_TOKEN
fi

# vault-s in HSM mode (docs/bootstrap-hsm.md): the PIN is a file, read here
# into the variable the pkcs11 seal reads, never set in a compose file.
if [ -e /run/secrets/hsm-pin ]; then
  [ -s /run/secrets/hsm-pin ] || {
    echo '[vault-server] the HSM PIN file is empty; run make hsm-init.' >&2
    exit 1
  }
  VAULT_HSM_PIN=$(cat /run/secrets/hsm-pin)
  export VAULT_HSM_PIN
fi

mkdir -p /vault/file /vault/file/plugins /vault/audit /vault/logs
chmod 0750 /vault/file/plugins
touch /vault/audit/vault-audit.log
if [ -e /vault/config/seal.hcl ]; then
  exec vault server -config=/vault/config/config.hcl -config=/vault/config/seal.hcl
fi
exec vault server -config=/vault/config/config.hcl
