# Cortex LAN Identity & Access Management — Project Plan (v2)

Revised 2026-08-24 after a critical review of v1. Major changes: corrected the
Vault token model, made goals measurable, added identity lifecycle handling,
documented known defects blocking deployment, and stopped embedding copies of
files that drift (the CI workflow is now referenced, not duplicated).

## 1. Overview

A LAN-resident identity and access management (IAM) stack for the Cortex
ecosystem:

- **OpenLDAP** as the central user directory, synced from a generic HR CSV export.
- **Vault** as the secret store and issuer of signed identity tokens (JWT) for
  Cortex-TDM services.
- **RBAC** enforced at the TDM router by validating JWT claims.
- **Auditable** sync and token activity.

**Status (2026-08-24):** documentation, initial sync script, Vault policy, and
CI workflow are committed. CI is red (see §10). Nothing is deployed.

## 2. Goals

| Goal | Metric | How it is measured |
|------|--------|--------------------|
| No secrets at rest in repo or images | Zero findings | Secret scan in CI + code-owner review |
| Service auth via short-lived JWTs | Router accepts only Vault-issued tokens; TTL ≤ 1 h | Staging end-to-end test (M3) |
| Directory stays current | Sync completes < 5 min; joiner/leaver reflected within one cycle | Sync log entry counts + alert on failure |
| Offboarding exposure bounded | Leaver access revocable in < 1 h via runbook; ≤ 24 h worst case via nightly sync | Runbook drill in M4 |
| CI trustworthy | All checks pass on `main`; boundary scan cannot self-match | Green pipeline as merge gate |

Two v1 goals were restated because they were unfalsifiable or wrong:

- *"TDM services accept JWT without code changes"* — the router necessarily
  needs JWT-validation configuration. Revised claim: **config-only change at
  the router, no changes to individual TDM services.**
- *"No clear-text credentials in any container"* — runtime env vars are
  clear-text by definition. Revised claim: **no secrets at rest in repo or
  images; runtime secrets fetched from Vault with short TTLs.**

## 3. Non-Goals (v2 scope cut)

- Human single sign-on / web login flows (future project).
- High-availability Vault or LDAP clustering — single node per service is
  acceptable on a LAN, provided backup/restore and unseal runbooks exist (§8).
- Terraform/IaC — listed in v1's layout but never created; deferred until the
  Docker topology stabilizes.

## 4. Architecture

```
HR CSV export ──(nightly cron: ldap-sync.sh)──> OpenLDAP (ldaps://, container)
                                                      │
                                                      │ read-only lookups (user → role)
                                                      ▼
Cortex-TDM services ──(AppRole login)──> Vault ──(identity token JWT)──> presented to
                                            │                            TDM Router
                                            └────── JWKS public keys ◄───────┘
                                                     (router validates offline)
```

Two distinct authentication concerns, which v1 conflated:

1. **Service authentication.** Each TDM service authenticates to Vault via
   AppRole and requests a **Vault identity token** from
   `identity/oidc/token/cortex-tdm`. The router validates tokens against
   Vault's JWKS endpoint (`/v1/identity/oidc/.well-known/keys`) and maps
   claims to RBAC roles.
   *Correction from v1:* the plan and policy were modeled on Vault's `jwt`
   **auth method**, which is for logging *into* Vault with an externally
   issued JWT — the opposite direction. Vault issuing JWTs is the identity
   token / OIDC-provider feature.
2. **User directory.** LDAP holds users and roles from the HR CSV. The router
   (or services that need user context) performs read-only LDAP lookups with a
   dedicated low-privilege bind DN.

**Sync path.** The nightly cron authenticates to Vault via AppRole, fetches
the LDAP admin bind password from KV at runtime (short-TTL token), applies the
CSV delta over `ldaps://`, and records a status entry. No long-lived
credentials in environment files.

## 5. Repository Layout (actual)

```
/cortex-identity-access-management/
│   README.md
│   PLAN.md                       # this document
│   docs/architecture.html        # sanitized architecture diagram
│   docs/boundary-check-reference.md
│   scripts/ldap-sync.sh          # nightly sync (defects open — §10)
│   policies/cortex_iam_policy.hcl# Vault policy (defects open — §10)
│   .github/workflows/ci.yml      # lint + boundary scan (defects open — §10)
```

Planned additions: `deploy/vault.yml`, `deploy/ldap.yml` (Docker Compose),
`docs/runbooks/` (unseal, break-glass, manual offboarding).

## 6. Identity Lifecycle (new in v2)

v1's sync script only emitted `changetype: modify` — it could never create a
new hire's entry or remove a leaver. v2 defines full joiner/mover/leaver
handling:

| Event | Behavior |
|-------|----------|
| **Joiner** (in CSV, not in LDAP) | Entry added with role from CSV |
| **Mover** (attributes differ) | Attributes replaced |
| **Leaver** (in LDAP, not in CSV) | Entry **disabled** (not deleted) same cycle; deleted after 30-day retention |

**Offboarding SLA.** Nightly sync means up to 24 h of residual access for a
leaver. Mitigations: a manual revocation runbook (immediate LDAP disable +
Vault token/lease revocation, target < 1 h) now; event-driven revocation as a
future enhancement.

## 7. Security Model

- **Transport:** `ldaps://` with certificates issued by Vault's PKI engine;
  Vault served over TLS; mTLS for service→Vault where the client supports it.
  (v1 claimed "zero-trust mTLS" while the script used plain `ldap://`.)
- **Secrets:** the LDAP bind password lives only in Vault KV. The sync script
  fetches it at runtime and passes it to `ldapmodify` via a `-y` password
  file (mode 0600 on tmpfs) — never `-w` on the command line, which exposes
  it in the process list.
- **Input hardening:** the HR CSV is untrusted input. Strict header check,
  `uid` restricted to `[a-z0-9._-]+`, all values escaped before LDIF
  generation to prevent DN/LDIF injection.
- **Audit:** a Vault file audit device captures token activity; sync results
  are logged locally and written to `secret/data/cortex-iam/sync-status`.
  (v1 posted JSON to `sys/audit-hash/...`, which computes HMACs of input and
  cannot store log entries — those writes silently did nothing useful.)
- **Break-glass:** sealed-envelope root token procedure documented in
  `docs/runbooks/` before production.

## 8. Operations

- **Backups:** nightly `slapcat` LDIF dump + Vault storage snapshot, retained
  14 days off-host. Restore drill is an M3 exit criterion.
- **Vault availability:** single node is acceptable, but *Vault seals on
  restart* — the most likely LAN outage is a host reboot leaving auth down.
  An unseal runbook (Shamir 3-of-5 or auto-unseal) is required before M4.
- **Monitoring:** non-zero cron exit triggers a notification; an entry-count
  delta alarm (> 10% change vs. previous run) requires acknowledgment before
  the next cycle.

## 9. CI

Source of truth: `.github/workflows/ci.yml` — intentionally **not** duplicated
here (v1 embedded a copy that immediately drifted from the real workflow).

Checks, in order:

1. **ShellCheck** on `scripts/` — the action fails on warnings, so the script
   must be warning-clean, not merely error-free.
2. **Policy validation** — `vault policy fmt`/parse check. Note that v1's
   `terraform fmt` step validated nothing: it only formats `.tf` files and
   ignores standalone `.hcl` policies (and was skipped when terraform was
   absent).
3. **Forbidden-identifier scan** over tracked files (`git grep`). Design
   constraint learned from v1: **the scan pattern must never appear literally
   in any tracked file — including the workflow that defines it.** v1's
   workflow contained its own pattern and could therefore never pass. v2
   assembles the pattern at runtime from split string fragments.

   Scope caveat: one forbidden term is also the repository owner's account
   name, so it inherently appears in remote URLs and commit metadata. The
   boundary being enforced is **file contents only**; metadata is out of
   scope by design and noted here so the check's guarantee is honest.

## 10. Known Defects (block deployment; fix order matters)

| # | Defect | Location | Fixed by |
|---|--------|----------|----------|
| 1 | ShellCheck SC2034 (`ou` read but unused) fails the lint job and masks everything after it | `scripts/ldap-sync.sh:52` | M1 |
| 2 | Boundary scan matches its own pattern in the workflow file — CI can never pass | `.github/workflows/ci.yml:29` | M1 |
| 3 | Invalid policy syntax: `allowed_parameters` must be an attribute (`allowed_parameters = { "role_name" = [...] }`), and `jwt-auth/checkout-token` is not a real Vault path — should be `identity/oidc/token/cortex-tdm` | `policies/cortex_iam_policy.hcl` | M2 |
| 4 | Audit writes target `sys/audit-hash/...` (an HMAC utility endpoint) and cannot store entries | `scripts/ldap-sync.sh:34,82` | M2 |
| 5 | Plain `ldap://` transport and bind password via `-w` (visible in process list) | `scripts/ldap-sync.sh:70` | M2 |
| 6 | Sync only modifies existing entries — no joiner/leaver handling (§6) | `scripts/ldap-sync.sh` | M2 |
| 7 | No retry/backoff, though the v1 risk table claimed it as an implemented mitigation | `scripts/ldap-sync.sh` | M2 |
| 8 | CSV parsed with naive `IFS=','` split and unescaped LDIF interpolation — injection risk | `scripts/ldap-sync.sh:52-68` | M2 |

## 11. Milestones (exit criteria, not just dates)

| Milestone | Exit criteria |
|-----------|---------------|
| **M1 — Green CI** | Defects 1–2 fixed; all three CI checks pass on `main`. |
| **M2 — Correct core** | Defects 3–8 fixed; policy loads into a local Vault dev server; sync runs against a containerized OpenLDAP with a sample CSV covering joiner/mover/leaver; smoke test wired into CI. |
| **M3 — Staging** | End-to-end on the LAN: a service obtains an identity token via AppRole, the router validates it via JWKS, sync runs on schedule; one backup **and restore** drill completed. |
| **M4 — Production** | Rollout with a documented rollback (router falls back to a static allowlist); monitoring live; runbooks written (unseal, break-glass, manual offboarding); tag `v0.1.0`. |

Target pace is roughly one milestone per week, but **a milestone ships only
when its exit criteria are demonstrably met** — the v1 timeline had dates with
no acceptance criteria.

## 12. Risks

| Risk | Likelihood | Impact | Mitigation |
|------|------------|--------|------------|
| Vault sealed after host reboot → auth outage | High | High | Unseal runbook, service auto-restart, alerting (§8) |
| Residual access up to 24 h after offboarding | Medium | High | Manual revocation runbook now; event-driven revocation later (§6) |
| HR CSV as an injection vector | Medium | High | Strict validation + LDIF escaping (§7) |
| LDAP schema drift breaks sync | Medium | Medium | Version-locked schema; validation step in CI (M2) |
| Boundary scan gives false confidence (contents pass, metadata leaks) | Low | Medium | Scope documented in §9; code-owner review before merge |
| Cron failure → stale directory | Medium | Medium | Non-zero-exit alerting, retry with backoff (defect 7) |

---
*No employer or personal identifiers appear in this document, per the
boundary rule. The scan pattern itself is deliberately not reproduced here.*
