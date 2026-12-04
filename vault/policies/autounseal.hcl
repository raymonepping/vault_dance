# autounseal (vault-s): the only thing a cluster node's seal token may do.
path "transit/encrypt/autounseal" {
  capabilities = ["update"]
}

path "transit/decrypt/autounseal" {
  capabilities = ["update"]
}

# The node renews its own token. The role sets token_no_default_policy, so
# without these two paths the transit seal cannot look itself up or renew,
# gives up without a word, and the token dies at its TTL (measured
# 2026-12-04: all three were a day from expiry). Renewal resets the TTL to
# the role's token_period.
path "auth/token/lookup-self" {
  capabilities = ["read"]
}

path "auth/token/renew-self" {
  capabilities = ["update"]
}
