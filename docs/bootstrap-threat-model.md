# Bootstrap threat model

Where the secrets of Vault's own bootstrap live in this lab, how each can
leak, and what closes it. Read with `docs/bootstrap-ceremony.md`. The leaks
that matter are ordinary paths (a file, a backup, a process list, a terminal),
not attacks.

## The secrets

| Id | Secret | Lives (as built) | Lives (ceremony on) |
| --- | --- | --- | --- |
| S1 | vault-s unseal key | `.secrets/vault/seal-init.json`, 1 of 1, plaintext | 3 PGP shares, 2 of 3, `.secrets/ceremony/seal/` |
| S2 | cluster recovery key | `.secrets/vault/vault-init.json`, 1 of 1, plaintext | 3 PGP shares, 2 of 3, `.secrets/ceremony/vault/` |
| S3 | initial root tokens | the init files, for the minutes of `make vault-bootstrap`; then revoked and removed | the same |
| S4 | a regenerated root token | `.secrets/vault/root-<cluster>` (0600) until `make root-revoke` | the same, but only two custodians can make one |
| S5 | per-node seal tokens | `.secrets/vault/seal/vault-N`, mounted into each node | the same |
| S6 | scoped tokens | `.secrets/vault/tokens/{seal-admin,terraform,operator}` | the same |
| S7 | custodian private keys and passphrases | none | `.secrets/custodians/<name>/gnupg` (passphrase-protected); passphrases in a password manager |
| S8 | a decrypted share | none | a shell variable for one call, never a file |
| S9 | HSM user PIN and SO PIN (v3, `VDNC_SEAL_S=softhsm`) | none | `.secrets/hsm/` (0600); the user PIN in vault-s's process environment |
| S10 | HSM token store: the AES and HMAC keys that open vault-s (v3) | none | volume `vault-s-hsm`; non-exportable keys, but the SoftHSM files are the keys |

## Leak paths

| Id | Path | Secrets | Control |
| --- | --- | --- | --- |
| L1 | init files on disk | S1, S2, S3 | Root removed by bootstrap (`make verify` checks). Ceremony: the plaintext key is removed in the same step that commits the rekey (`ceremony.sh rekey`); `make verify` checks none is left. |
| L2 | `backups/*/secrets.tgz` | S1, S2 (plaintext before the rekey) | The pre-rekey backup is the way back and keeps the old key on purpose. Delete it once the drill passed. Later backups hold ciphertext and passphrase-protected keys only; `make backup` says which. |
| L3 | `.secrets/legacy/` after `make clean-slate` | S1, S2, S5, S6 | Moved, not deleted, so a mistake can be undone. Ceremony shares move too; `.secrets/custodians` stays. |
| L4 | process list (`ps`, argv) | S1, S2, S8, tokens | Ceremony code sends shares with `printf` (a builtin) into `curl --data-binary @-` and tokens as a header from a file descriptor. As built, the plaintext path passes the 1-of-1 key in argv to `vault operator unseal` and `generate-root` for a moment; the ceremony removes that key altogether. |
| L5 | shell history | all | Nothing secret is typed on a command line: make targets, hidden prompts, pinentry. |
| L6 | terminal and logs | all | Scripts print fingerprints and counts, never a share or token. The rehearsal searches its own full log for every share, key and token it handled: none. |
| L7 | Vault's audit log | S8, S4 | Audit HMACs request values: the shares sent to `sys/generate-root/update` and the rekey endpoints, and the root token and its accessor. A sealed Vault audits nothing, so `sys/unseal` is not in the log at all. The rehearsal searches the scratch cluster's audit log for every share and token: none in plaintext. The drill finds root's requests by the HMAC of its accessor. |
| L8 | gpg-agent cache | S7 | Each custodian has an own `GNUPGHOME`; the agent is stopped after every use, so no passphrase stays cached. |
| L9 | git | all | `.secrets/` and `backups/` are ignored; gitleaks runs in CI. Custodian public keys and fingerprints stay in `.secrets/custodians/` too: their UIDs name real people. |
| L10 | a swapped public key | S1, S2 | Fingerprints are pinned at intake after proof of possession. Every rekey re-checks every key file against its pin and checks that Vault encrypted share *i* to pinned key *i*. |
| L11 | a share nobody can open | availability of S1 | The safety ladder in `docs/bootstrap-ceremony.md`: rehearsal, proof of possession, a fresh backup, `-verify`, all custodians decrypt before Vault commits. |
| L12 | `podman inspect`, compose files | S9 | The PIN is read from a file by the entrypoint into `VAULT_HSM_PIN`, never set in compose. It stays readable in `/proc/<pid>/environ` inside the container for its own user: accepted, stated. |
| L13 | a backup in HSM mode | S9, S10, then all of vault-s and the cluster | Token store plus PIN plus snapshot open vault-s with nobody present. In HSM mode the token store and `.secrets/hsm/` are PGP-encrypted to the three pinned custodians in every backup (`docs/bootstrap-hsm.md`). |
| L14 | losing the token store | availability of vault-s, then the cluster | The HSM ladder in `docs/bootstrap-hsm.md`: back up the key in the migration run, prove the backup opens a scratch copy, keep a rehearsed way back to Shamir. Recovery shares cannot unseal. |

## What PGP cannot fix

- **Seal tokens (S5) sit on disk by design.** Each cluster node reads its
  token at start to unseal without a person. The token may only
  `transit/encrypt` and `transit/decrypt` on `autounseal`, it is never in the
  repo, and `make seal-token-rotate NODE=` replaces one. Production anchors
  this in an HSM or cloud KMS instead.
- **Scoped tokens (S6) can start and cancel a rekey or generate-root.**
  Vault 2.2 authenticates those endpoints; `seal-admin` and `operator` carry
  the paths. Without the custodians' shares a holder can only start or
  cancel an attempt, never finish one.
- **The birth of a cluster is not audited.** `vault operator init` runs
  before an audit device exists. Bootstrap enables audit first with the
  root token; everything after, revocation and every ceremony included, is
  in the audit log.
