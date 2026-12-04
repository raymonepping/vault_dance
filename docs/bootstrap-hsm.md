# vault-s on a soft HSM (v3, design)

Status: built and rehearsed (`make hsm-rehearsal`, 2026-12-04). The real
vault-s moves only when the user runs `make hsm-migrate` with two
custodians. Read with `docs/bootstrap-ceremony.md` and
`docs/bootstrap-threat-model.md`.

## What changes

vault-s moves from the Shamir seal to `seal "pkcs11"`, backed by SoftHSM in
the same container. Seal migration turns the custodians' Shamir unseal
shares into recovery shares, so:

- **Restarts of vault-s need nobody.** `make up` after a reboot and the
  vault-s step of `make upgrade` run unattended.
- **Root and rekey on vault-s still need two custodians**, now with recovery
  shares.
- **The cluster does not change.** vault-1..3 keep auto-unsealing through
  vault-s Transit with their own seal tokens.

Lab limit, stated once: a software HSM in the same Podman VM, with its PIN
on the same disk, shows the mechanism. It does not separate the key from the
host the way a network HSM or cloud KMS does.

## The switch

`VDNC_SEAL_S=shamir|softhsm` in `config/defaults.conf`, default `shamir`,
overridable in `.env`. Scripts compare it with `type` in vault-s's
`sys/seal-status` and refuse on any disagreement. It combines with
`VDNC_CEREMONY`:

| `VDNC_SEAL_S` | `VDNC_CEREMONY` | vault-s restart | root on vault-s | rekey of the seal set |
| --- | --- | --- | --- | --- |
| `shamir` | `off` | `make unseal` reads the plaintext key | plaintext unseal key | `rekey` (unseal) |
| `shamir` | `on` | two custodians | two custodians, unseal shares | `rekey`, two custodians |
| `softhsm` | `off` | unattended | plaintext recovery key | `rekey -target=recovery` |
| `softhsm` | `on` | unattended | two custodians, recovery shares | `rekey -target=recovery`, two custodians |

The lab today is `shamir` / `on`. The target is `softhsm` / `on`.

## Pieces

| Piece | Where |
| --- | --- |
| Image | `localhost/vault-dance/vault-hsm:<version>`: `hashicorp/vault-enterprise:<pin>.hsm` (RHEL 10, arm64) plus `libsofthsm2.so` and `softhsm2-util` from a Rocky 10 build stage. The `.hsm` tag is derived from `VAULT_ENT_IMAGE`. |
| Token store | volume `vault-s-hsm`, mounted at `/vault/hsm/tokens`, owner `100:1000`. Holds the AES key and the HMAC key Vault generates at migration. |
| PINs | `.secrets/hsm/user-pin`, `.secrets/hsm/so-pin` (0600). vault-s reads the user PIN at start into `VAULT_HSM_PIN`; it is never in compose or `podman inspect`. |
| Seal stanza | `vault/vault-s/seal-pkcs11.hcl`, mounted only in HSM mode. No PIN. `generate_key` on only during migration. |
| Custodian shares | unchanged files in `.secrets/ceremony/seal/`; their role changes from unseal to recovery. |

## Never lock vault-s out: the HSM ladder

After migration the token store is the only thing that opens vault-s. Every
step below must prove its rung or stop.

1. **Rehearsal first.** `make hsm-rehearsal` runs migration, unattended
   restart, quorum root, wrong PIN, restore from backup and the way back to
   Shamir on the scratch pair, the same day as the real migration.
2. **Fallback kept.** A backup from the last hour before migration. With it
   and two custodians, the Shamir vault-s comes back.
3. **Back up the new key at once.** Vault generates the HSM key during
   migration, so `make hsm-migrate` backs up the token store before it
   reports success.
4. **The backup must open a copy.** That token store backup plus a fresh
   vault-s snapshot, restored into a scratch vault-s on the HSM image, must
   auto-unseal. Only then is the migration done.
5. **Recovery shares proven.** `make root-regen CLUSTER=seal` rebuilds root on vault-s with two
   recovery shares and revokes it.
6. **Way back rehearsed.** pkcs11 to Shamir: the pkcs11 stanza with
   `disabled = "true"`, `vault operator unseal -migrate` with two recovery
   shares. Needs the token store and the PIN.
7. **`generate_key` only for migration.** `make verify` fails while it is on.

## Backups in HSM mode

Under Shamir with the ceremony on, a backup holds ciphertext shares: nobody
opens vault-s from it alone. Under pkcs11, the token store, the PIN and the
vault-s snapshot together open vault-s with no person involved, and through
Transit they open the cluster snapshot in the same backup.

So in HSM mode the token store and `.secrets/hsm/` go into the backup
encrypted with PGP to the three pinned custodian keys (any one of them can
decrypt). Restoring vault-s from a backup then needs one custodian; ordinary
restarts still need nobody. Losing the token store, both PINs and every
backup locks vault-s out for good: the recovery shares cannot unseal it.

## What the Vault docs say

From [Seal/Unseal](https://developer.hashicorp.com/vault/docs/concepts/seal)
and [PKCS11 seal](https://developer.hashicorp.com/vault/docs/configuration/seal/pkcs11),
read 2026-12-04 (v2.x):

- Shamir to auto seal: "add the new auto seal block to the configuration",
  then unseal with `-migrate`. "Once you enter the required threshold of
  unseal keys, Vault migrates the unseal keys to recovery keys."
- Downtime and backup: "You cannot perform the seal migration process
  without downtime." "You should make sure to create a backup before you
  start the seal migration process."
- Back to Shamir: add `disabled = true` to the seal block, then "run the
  unseal process with the `-migrate` flag and use the recovery keys". "The
  service backing the auto unseal must be available during the migration."
- Recovery keys alone: "Recovery keys cannot decrypt the root key and
  therefore are not sufficient to unseal Vault if the auto unseal mechanism
  isn't working."
- Seal HA is out: "Seal HA does not support migrating Shamir seals", and
  the licence does not carry it.
- pkcs11 parameters used: `lib`, `token_label`, `key_label`,
  `hmac_key_label` (all required with slot or token label), `pin` via
  `VAULT_HSM_PIN` ("strongly recommended to set this value via environment
  variables"), `generate_key` ("Once the initial key creation has occurred
  post cluster initialization, it is advisable to disable this flag"),
  `mechanism` left at "best available" (AES-CBC-PAD first, which needs the
  HMAC key).
- "Auto-unseal and seal wrapping for PKCS11 require Vault Enterprise." The
  page lists GNU libltdl as a requirement and does not name the `.hsm`
  build.

## Targets

| Target | What |
| --- | --- |
| `make hsm-status` | switch, what vault-s runs, the seal set's role, token store, newest backup; exit 0 only when all agree |
| `make hsm-build`, `make hsm-init` | the image; the PINs and the token, once |
| `make hsm-rehearsal` | the v2 rehearsal, then migration, failures and the way back on throwaway nodes; records a pass for today |
| `make hsm-migrate` | the migration (needs that pass, a backup from the last hour, two custodians) |
| `make hsm-proof` | restart vault-s and one cluster node with nobody present |
| `make hsm-copy-proof [DIR=]` | a backup opens a throwaway copy of vault-s (rung 4) |
| `make hsm-restore [DIR=]` | a lost token store comes back from a backup; one custodian decrypts |
| `make hsm-rollback CONFIRM=yes` | back to Shamir with two custodians' recovery shares |

`make backup`, `make verify`, `make doctor`, `make upgrade` and
`make clean-slate` know the mode. On SoftHSM `make upgrade` needs no
custodians: its gate builds the candidate's HSM image and opens a copy of
vault-s on it from the live token store and a fresh snapshot.

## The copy proof (rung 4)

`make hsm-copy-proof` starts `vdnc-hsm_copy` on network `none`: the token
store from the backup (decrypted by one custodian), the PIN from the same
backup, a fresh data volume. It initialises a throwaway Vault on that HSM
key, restores the backup's vault-s snapshot over it with `-force`, and
restarts it. It passes when the copy auto-unseals with the source's recovery
threshold and share count (the copy was initialised 1 of 1) and its own init
root token no longer exists. A Raft snapshot does not carry the cluster id:
every copy gets a new one, so the id is not the test. The copy, its volumes
and its PIN are removed on every path.

## Measured (make hsm-rehearsal, 2026-12-04, Vault 2.2.2+ent.hsm)

- **The shares carry over.** After `unseal -migrate` with two custodians,
  vault-s reports `type pkcs11, recovery_seal true`, recovery 2 of 3, the
  same 2 of 3 as the Shamir unseal keys. The same PGP shares rebuild root.
- **Vault creates two objects** in the token store (`generate_key`): the
  AES key and the HMAC key.
- **No libltdl needed.** The `.hsm` image loads `libsofthsm2.so` from Rocky
  10 without it.
- **The plain image refuses**: `error parsing Seal configuration: KMS type
  'pkcs11' requires the Vault Enterprise HSM binary`, and exits.
- **A wrong PIN**: vault-s exits with `error parsing Seal configuration:
  error opening session to detect key type: error logging in to HSM:`. The
  data is untouched; the right PIN and a restart bring it back.
- **A missing token store**: `error creating HSM context: slot not found;
  available slots are [0]`, and exits. Restored from the backup, vault-s
  unseals on it.
- **Seal wrapping turns on.** `sys/sealwrap/rewrap` reports 376 entries
  processed, 0 failed, right after the migration.
- **A manually sealed auto-unseal vault-s stays sealed** until it restarts,
  so `make ceremony-live-proof` refuses on SoftHSM; `make hsm-proof`
  restarts it instead.
- **The way back works**: the pkcs11 stanza with `disabled = "true"` and two
  recovery shares migrate vault-s to Shamir 2 of 3; the same custodians
  unseal it after a restart; the cluster node unseals through it.
