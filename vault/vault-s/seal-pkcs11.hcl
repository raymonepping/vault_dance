# vault-s auto-unseals through SoftHSM (VDNC_SEAL_S=softhsm, docs/bootstrap-hsm.md).
# Mounted next to config.hcl only in HSM mode. The PIN is never here: the
# entrypoint reads it from a file into VAULT_HSM_PIN. The token label comes
# from VAULT_HSM_TOKEN_LABEL (VDNC_HSM_TOKEN_LABEL), generate_key from
# VAULT_HSM_GENERATE_KEY, true only while make hsm-migrate runs.
seal "pkcs11" {
  lib            = "/usr/lib64/pkcs11/libsofthsm2.so"
  key_label      = "vdnc-vault-s-aes"
  hmac_key_label = "vdnc-vault-s-hmac"
}
