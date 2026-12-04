# Bootstrap ceremony

The unseal key of vault-s and the recovery key of the cluster are the two
secrets Vault cannot protect for itself. As built they are 1-of-1 files in
`.secrets/vault/`. Ceremony mode splits each across three custodians with PGP,
2 of 3, so no plaintext key is stored and no single person can unseal vault-s
or rebuild root. The break-glass drill is "Murder on the Dance Floor".
Threats and leak paths: `docs/bootstrap-threat-model.md`.

## What it proves, and what it only illustrates

- **Proves:** no plaintext key is left on disk or in any output; root is
  revoked and comes back only through two custodians; every step after
  bootstrap is in the audit log; a lost custodian key is survivable; a
  swapped public key is refused; a rekey that cannot be proven never applies.
- **Only illustrates:** custodian separation (for now one person holds the
  three keys, as stand-ins) and the end of the chain (production anchors
  vault-s in an HSM or cloud KMS; a laptop lab cannot).

## Custodians

| Share | Custodian | Holds |
| --- | --- | --- |
| 1 | the operator | one share of each set |
| 2 | a second custodian | one share of each set |
| 3 | a third custodian | one share of each set |

Names below are examples; the real ones live only in
`.secrets/custodians/fingerprints`.

- Threshold 2 of 3 for both sets (`VDNC_CEREMONY_THRESHOLD`). Any two act;
  one alone cannot; one lost key is survivable.
- `make custodian-keygen NAME=` creates RSA 4096 (sign and certify, plus an
  encryption subkey) in the custodian's own `GNUPGHOME`,
  `.secrets/custodians/<name>/gnupg`. pinentry (curses, in the terminal)
  asks the passphrase twice in one dialog: type it, Tab, type it again,
  Enter. It never goes in argv or a file. A failed keygen keeps nothing, so
  it can simply be run again. The UID is
  `<name> (vault_dance stand-in) <name@custodian.vdnc.localhost>`.
- Intake: a random challenge is encrypted to the public key and the custodian
  decrypts it (proof of possession). Only then is the fingerprint pinned in
  `.secrets/custodians/fingerprints`; line order is share order.
- Public keys, pins and revocation certificates stay in
  `.secrets/custodians/`, never in the repo: their UIDs name real people.
- Handover: when a real custodian brings an own key, remove the stand-in's
  line from `fingerprints`, `make custodian-intake NAME= FILE=` their export,
  and rekey again (the current custodians authorise it). The stand-in's
  private key is then destroyed, never handed over.
- GnuPG refuses agent sockets on paths as long as `.secrets/custodians/...`;
  `custodian_gpg` runs gpg through a short symlink in `$TMPDIR` and stops the
  agent after every use, so no passphrase stays cached. It hands pinentry
  the real terminal device (`ps -o tty=`): stdin may be a pipe, and on macOS
  `tty </dev/tty` answers `/dev/tty`, which the agent cannot open.

## Where things live

| Path | What |
| --- | --- |
| `.secrets/ceremony/<set>/<name>.share.b64` | that custodian's share, PGP-encrypted, base64 (safe to copy to the custodian) |
| `.secrets/ceremony/<set>/manifest.json` | threshold, shares, custodians and fingerprints in order, time, the fallback backup |
| `.secrets/ceremony/<set>.superseded-<time>/` | shares of an earlier split; no longer valid |
| `.secrets/ceremony/last-drill.json` | the last drill: times, marker, HMAC of root's accessor |
| `backups/<time>/` | the backup the rekey checked for; with the old plaintext key before the first rekey |

`<set>` is `seal` (vault-s unseal keys) or `vault` (cluster recovery keys).

## The switch

`VDNC_CEREMONY=off` in `config/defaults.conf`, `on` in `.env`. The key sets
themselves decide how to unseal (`ceremony_state`: plaintext, ceremony). The
switch may never be `off` while a set is split: `make unseal`, `make
root-regen`, `make verify` and `make doctor` refuse or report it. `on` is
required to rekey.

With `VDNC_SEAL_S=softhsm` (`docs/bootstrap-hsm.md`) vault-s auto-unseals
through SoftHSM and the seal set's shares are its recovery keys: they no
longer unseal vault-s, they rebuild root and rekey it (through
`sys/rekey-recovery-key`). The migration keeps the same shares, 2 of 3.

## Safety ladder: vault-s must never be locked out

A share encrypted to a key nobody can open would make vault-s unsealable
for good, and the cluster would die at its next restart. Each rung is
enforced in code, and each is drilled by `make ceremony-rehearsal`.

| Rung | Enforced by |
| --- | --- |
| 1. Rehearse first, on throwaway nodes | `make ceremony-rehearsal`: the whole flow and the failure drills on `vdnc-ceremony_s` and `vdnc-ceremony_1` |
| 2. Proof of possession before a key is pinned | `custodian_intake` |
| 3. A fallback: backup from the last 24 hours | `ceremony_backup_gate`; the snapshot plus the old key restores the pre-rekey state |
| 4. Every public key matches its pin, and Vault encrypted share *i* to pinned key *i* | `custodian_check_all`, `pgp_fingerprints` check |
| 5. All custodians open their share before anything applies | rekey decrypts every share, not only the two that verify |
| 6. No commit without proof | `require_verification`: Vault rotates the key only when two new shares come back. Any failure before that cancels the rekey; the old key stays valid |
| 7. Low stakes first | recovery keys (cluster) before unseal keys (vault-s) |
| 8. Live proof | `make ceremony-live-proof`: rebuild root on vault-s with two custodians, seal it, unseal it, revoke root, while the cluster keeps serving |

The plaintext key is removed from the init file in the step that commits:
from that moment it no longer opens anything.

## Running it

```bash
# 0. Once: rehearse (54+ checks, about two minutes, throwaway nodes)
make ceremony-rehearsal

# 1. Custodians (in a terminal; save each passphrase first)
make custodian-keygen NAME=alice
make custodian-keygen NAME=bob
make custodian-keygen NAME=carol
echo VDNC_CEREMONY=on >> .env       # or edit .env
make ceremony-status

# 2. Fallback, then the recovery keys
make backup
make ceremony-rekey SET=vault        # asks two custodians for verification

# 3. The unseal keys of vault-s
make seal-admin-grant                # once, on a vault-s from before 0.2.0
make ceremony-rekey SET=seal
make ceremony-live-proof             # root on vault-s, seal, unseal, revoke: custodians twice

# 4. Checks
make ceremony-status && make verify && make doctor && make proof
```

`BY=name,name` passes the custodians without questions, for example
`make unseal BY=bob,carol`. Without a terminal and without `BY`,
`make unseal` stops with exit 3 and says why: it never hangs.

## Daily life in ceremony mode

- `make up` after a `make down`, a Mac sleep that stopped the machine, or a
  Podman machine restart needs two custodians at `make unseal`. The cluster
  nodes unseal themselves as long as vault-s is unsealed; they need vault-s
  only when they start.
- `make root-regen CLUSTER=seal|vault` needs two custodians; `make
  drill-break-glass` is the presentable version on the cluster.
- `make upgrade` restarts vault-s last; it checks for custodians before it
  changes anything.
- On SoftHSM none of the restarts above needs custodians; `make root-regen
  CLUSTER=seal`, `make drill-break-glass` and rekeys still do.

## Vault 2.2.1 facts (measured in the rehearsal, 2026-12-04)

- `sys/rekey/*`, `sys/rekey-recovery-key/*` and `sys/generate-root/*` need a
  token as well as the key shares (since 2.2.0;
  `enable_unauthenticated_access` restores the old behaviour, SIGHUP
  reloads it). `read`, `update` and `delete` on those paths are enough; no
  `sudo`. `seal-admin` (vault-s) and `operator` (cluster) carry them.
- `sys/unseal` and `sys/seal-status` need no token.
- Public keys go to the API as base64 of the binary export. RSA 4096 works.
  The docs say ECC needs GnuPG 2.2.21 or later; not tried.
- A decrypted share is 33 bytes (hex); `sys/seal-status` reports `t` and
  `n` of the recovery keys on an auto-unsealed node.
- With `require_verification`, the old key keeps working until the
  verification completes; a cancelled rekey leaves it valid (drilled).
- A cluster node keeps serving while vault-s is sealed, and restarts and
  unseals itself as soon as vault-s is unsealed again (drilled).

## The vault-s token gap

A vault-s bootstrapped before this add-on has a `seal-admin` policy without
`sys/rekey/*` and `sys/generate-root/*`, and only root can add them. Nothing
is locked out (unsealing needs no token), but neither a vault-s rekey nor a
vault-s root rebuild can start. The cluster is not affected: `operator`'s
policy is Terraform's. New bootstraps write the new `seal-admin` policy from
birth. `make ceremony-status` reports the gap while it exists.

`make seal-admin-grant` closes it once, while vault-s still has its
plaintext key:

1. append `enable_unauthenticated_access = ["generate-root"]` to
   `vault/vault-s/config.hcl` (in place: a single-file bind mount) and
   SIGHUP vault-s;
2. rebuild root with the plaintext key;
3. write `vault/policies/seal-admin.hcl`;
4. revoke root;
5. restore the config byte for byte and SIGHUP. A trap does this on every
   path, and the script checks that generate-root needs a token again.

Minutes, loopback only, no restart, no reseal. Rehearsed in `make
ceremony-rehearsal` (step 2b) against a scratch vault-s with the old policy
and its own copy of the config. A second run does nothing.

## What audit can and cannot see

- `vault operator init` runs before any audit device exists: the birth of a
  cluster is never in the audit log. Bootstrap enables audit first.
- A sealed Vault audits nothing: unsealing is not in the log.
- Everything else is: the rekey and its verification, every generate-root
  call (under the scoped token), every request the rebuilt root makes
  (matched by the HMAC of its accessor), and its revoke. `make
  drill-evidence` prints that trail.
