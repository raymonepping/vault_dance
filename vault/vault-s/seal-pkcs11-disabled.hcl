# The way back to Shamir (docs/bootstrap-hsm.md, rollback): the same pkcs11
# stanza, disabled. Vault still uses the HSM to decrypt during
# `vault operator unseal -migrate` with the recovery keys, then runs Shamir.
seal "pkcs11" {
  lib            = "/usr/lib64/pkcs11/libsofthsm2.so"
  key_label      = "vdnc-vault-s-aes"
  hmac_key_label = "vdnc-vault-s-hmac"
  disabled       = "true"
}
