# Articles

Four articles on Medium follow this lab from password rotation to a seal Vault that opens itself. Read them in order: each part builds on the lab state the one before it left.

## Part I: HashiCorp Vault Now Rotates Linux and LDAP Passwords

[Read part I on Medium](https://medium.com/@raymonepping/f0ee49b2f3e1?source=friends_link&sk=e899768399c21aba791c76ff05237679)

Vault Enterprise 2.2.1 rotates six local Linux accounts on Rocky 9 and Ubuntu 24.04 (OS secrets engine) and four OpenLDAP service accounts (LDAP static roles). Three failure scenarios break a host, a directory permission and a password policy, and show how rotation policies, retries and orphaned credentials behave. The console proves every password by logging in with it.

In the lab: `make proof`, `make scenario-{host-down,ldap-acl,password-age}`, `make rotation-test`, [scenarios.md](scenarios.md).

## Part II: Who Holds the Keys to Vault?

[Read part II on Medium](https://medium.com/@raymonepping/d486725ca4c2?source=friends_link&sk=2b6839ec6a1b3e4cc8fbf5e5df41e7f2)

The unseal and recovery keys move from plaintext files to PGP shares held by three custodians, 2 of 3. A rehearsal on a throwaway pair tries to lock the lab out before the real rekey runs, and the "Murder on the Dance Floor" drill rebuilds root from a quorum and revokes it within seconds, with the audit log as evidence.

In the lab: `make ceremony-status`, `make ceremony-rehearsal`, [bootstrap-ceremony.md](bootstrap-ceremony.md), [bootstrap-threat-model.md](bootstrap-threat-model.md).

## Part III: The HashiCorp Vault Upgrade Was One Command

[Read part III on Medium](https://medium.com/@raymonepping/f85b14ac3ba2?source=friends_link&sk=b8d1d79fdb7e8b50e6097d1f9b306d6a)

A rolling upgrade from 2.2.1 to 2.2.2: `make update` finds the release, a plugin gate proves the OS secrets engine on a scratch pair, followers go first, the leader last, `vault-s` after the cluster with two custodians at the restart. Before it, the transit seal tokens turned out never to have been renewed. After it, a flaky SSH check traced back to the `keyboard-interactive` login method.

In the lab: `make update`, `GATE_ONLY=1 make upgrade VERSION=`, `make seal-token-status`, [operations.md](operations.md).

## Part IV: My HashiCorp Vault Seal Opens Itself

[Read part IV on Medium](https://medium.com/@raymonepping/de95768d8b38?source=friends_link&sk=ee950a22d1f5dca466df6eeef5c43d23)

Root still takes two people. vault-s moves from Shamir keys to SoftHSM over PKCS#11 on Vault Enterprise's `.hsm` build, native arm64. The migration turns the custodians' unseal shares into recovery keys, 2 of 3: restarts need nobody, root and rekeys still need two custodians. The token store is backed up encrypted to the custodians, and the migration proves that backup opens a throwaway copy of vault-s before it reports success.

In the lab: `make hsm-rehearsal`, `make hsm-migrate`, `make hsm-status`, `make hsm-copy-proof`, [bootstrap-hsm.md](bootstrap-hsm.md).
