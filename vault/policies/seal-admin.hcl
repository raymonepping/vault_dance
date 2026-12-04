# seal-admin (vault-s): issue, inspect and revoke the per-node seal tokens.
# It cannot change the Transit key, policies or the seal itself. With the
# custodians (ceremony) it can rekey and rebuild root; alone it cannot.

# Mint a seal token through the token role (orphan, periodic, autounseal only).
path "auth/token/create/autounseal" {
  capabilities = ["update"]
}

path "auth/token/roles/autounseal" {
  capabilities = ["read"]
}

# Inspect and revoke seal tokens.
path "auth/token/lookup" {
  capabilities = ["update"]
}

path "auth/token/lookup-accessor" {
  capabilities = ["update"]
}

path "auth/token/revoke-accessor" {
  capabilities = ["update"]
}

# Facts for status and verify.
path "transit/keys/autounseal" {
  capabilities = ["read"]
}

path "sys/policies/acl/autounseal" {
  capabilities = ["read"]
}

# make seal-policies compares the live policy with the file.
path "sys/policies/acl/seal-admin" {
  capabilities = ["read"]
}

path "sys/mounts" {
  capabilities = ["read"]
}

path "sys/audit" {
  capabilities = ["read", "sudo"]
}

path "sys/license/status" {
  capabilities = ["read"]
}

path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}

# Bootstrap ceremony. Vault 2.2 authenticates rekey and generate-root: they
# need this token AND the custodians' key shares. The token alone can only
# start or cancel an attempt.
path "sys/rekey/*" {
  capabilities = ["read", "update", "delete"]
}

# vault-s on SoftHSM: the seal key set is recovery keys (docs/bootstrap-hsm.md).
path "sys/rekey-recovery-key/*" {
  capabilities = ["read", "update", "delete"]
}

path "sys/generate-root/*" {
  capabilities = ["read", "update", "delete"]
}
