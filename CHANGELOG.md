# Changelog

## Unreleased

### Fixed

- `make up` no longer fails when vault-2 or vault-3 wins the election: `vault_cluster` now picks the active node first. Seconds after an election a standby cannot forward yet and redirected the host CLI to `https://vault-2:8200`, which the Mac cannot resolve (`identity-secrets`).
- `make test-unit` installs `api/` and `web/` dependencies, and the Playwright targets `e2e/` dependencies, when `node_modules` is missing or older than the lockfile.

## 0.3.0 (2026-12-04)

vault-s on a soft HSM.

- `VDNC_SEAL_S=shamir|softhsm` (default shamir): vault-s runs Vault
  Enterprise's `.hsm` build with SoftHSM (from Rocky 10, native arm64) and
  `seal "pkcs11"`. Migration turns the custodians' unseal shares into
  recovery keys, 2 of 3: restarts need nobody, root and rekeys still need
  two custodians. Scripts refuse when the switch and vault-s disagree.
- `make hsm-build`, `hsm-init`, `hsm-status`, `hsm-migrate`, `hsm-proof`,
  `hsm-copy-proof`, `hsm-restore`, `hsm-rollback`. The migration backs up
  the new key in the same run and proves the backup opens a throwaway copy
  of vault-s before it reports success.
- `make hsm-rehearsal`: the ceremony rehearsal plus migration, wrong PIN,
  lost token store, plain image, recovery rekey and the way back to Shamir
  on throwaway nodes (119 checks); `make hsm-migrate` requires a pass the
  same day on the same image.
- Backups on SoftHSM add `hsm.tar.gpg`: token store and PINs, PGP to every
  custodian; the PINs never go into `secrets.tgz`.
- `make upgrade` on SoftHSM needs no custodians: its gate builds the
  candidate's HSM image and opens a live copy of vault-s on it.
- Docs: `docs/bootstrap-hsm.md`; threat model S9, S10, L12 to L14.

## 0.2.0 (2026-12-04)

Bootstrap ceremony and upgrades.

- Ceremony mode (`VDNC_CEREMONY`, default off): the vault-s unseal keys and
  the cluster recovery keys split 2 of 3 across PGP custodians with
  `rekey -verify`; no plaintext key left; `make unseal` and `make
  root-regen` take custodians (`BY=` or the terminal) and stop cleanly
  without a terminal. Custodian keygen with pinentry, proof of possession,
  pinned fingerprints, handover by a fresh rekey.
- `make ceremony-rehearsal`: the whole flow and its failure drills (no
  backup, swapped key, a custodian who cannot decrypt, a lost key, the
  switch off, no terminal, handover) on throwaway nodes, plus a leak scan of
  its output and of the scratch audit log.
- `make drill-break-glass` and `make drill-evidence` ("Murder on the Dance
  Floor").
- `make update` (Docker Hub, read-only) and `make upgrade VERSION=`
  (plugin gate on scratch nodes, backup, rolling, vault-s last, re-pin).
  The lab now runs Vault Enterprise 2.2.2; `make verify` checks every node
  against the pin instead of a fixed version.
- Fix: Vault 2.2 authenticates `sys/generate-root` and rekey. `operator`
  (Terraform) and, for new bootstraps, `seal-admin` carry the paths;
  `make root-regen` sends the token. On a running lab the vault-s policy
  still lacks them: `make seal-admin-grant` adds them once through a
  minutes-long, rehearsed `enable_unauthenticated_access` window.
- Fix: the cluster nodes never renewed their seal tokens. The `autounseal`
  role sets `token_no_default_policy`, so a token could not look itself up
  or renew; the transit seal gave up silently and every token would have
  died after 30 days. `autounseal.hcl` now grants `lookup-self` and
  `renew-self`; `make seal-policies` writes it to vault-s, a restart per
  node applies it. `make seal-token-status` (and so `make verify` and
  `make doctor`) fails on a token its node never renewed.
- `docs/bootstrap-ceremony.md`, `docs/bootstrap-threat-model.md`.

## 0.1.0 (2026-11-05)

First version.

- vault-s and a three-node Vault Enterprise 2.2.1 Raft cluster, Transit
  auto-unseal with one seal token per node, TLS 1.3, no root token after
  bootstrap (scoped `seal-admin`, `terraform`, `operator` tokens;
  `make root-regen` on request).
- OS secrets engine (`vault-plugin-secrets-os` 0.2.2+ent) on Rocky 9 and
  Ubuntu 24.04: parent-managed and self-managed accounts, pinned host keys.
- LDAP secrets engine on OpenLDAP: root-managed roles (period, rotate on read,
  cron schedule) through a write-only-where-needed rotator bind, a
  self-managed role on its own mount, health checks.
- Rotation policy `quick-step` (2 x 2); orphans; three scenarios
  (`host-down`, `ldap-acl`, `password-age`) and `make rotation-test`.
- People: LDAP auth and Keycloak (JWT) to the same policies (`tess`, `otto`,
  `ada`).
- Terraform roots `vault-platform`, `vault-identity`, `vault-rotation`;
  Ansible roles `managed_accounts`, `linux_baseline`.
- Console (Node API + React, Vault daylight glass) that proves every
  credential by logging in with it; Playwright and axe.
- `make probe`: 56 calls against the live cluster, `docs/capabilities.md`.
