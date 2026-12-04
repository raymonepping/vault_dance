# Changelog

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
