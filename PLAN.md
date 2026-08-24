# Cortex LAN Identity & Access Management Project Plan

## 1. Overview
The project delivers a LAN-resident identity and access management (IAM) stack for the Cortex ecosystem. It provides:
- Central user directory (OpenLDAP) synchronized nightly from the org HR source (generic CSV export).
- JWT-based authentication for Cortex-TDM services via Vault-issued tokens.
- Role-based access control (RBAC) enforced at the TDM router.
- Auditable logs stored with Cortex-Vault.

## 2. Goals
| Goal | Success Metric |
|------|----------------|
| Secure user identity store | No clear-text credentials in any repo or container; all secrets in Vault |
| Seamless auth integration | TDM services accept JWT without code changes |
| Automated sync | Nightly cron completes with <5 min latency and <1% drift |
| Documentation & CI | Architecture diagram, HCL policies, and CI checks live in GitHub |

## 3. Architecture
```
+-------------------+   +-------------------+   +-------------------+
|  OpenLDAP (Docker) |<->|   Vault (HTTPS)   |<->|  Cortex-TDM Router |
+-------------------+   +-------------------+   +-------------------+
        ^                     ^                     ^
        |                     |                     |
  Nightly cron          JWT issuance          Service calls
```
- **OpenLDAP** runs in an isolated container with a minimal schema. Data is imported from the org HR export (generic CSV). No employer-specific identifiers remain anywhere in this repo.
- **Vault** stores the LDAP admin credentials and signs JWTs for service accounts. Policies restrict read-only access for services and write-only for the sync cron.
- **TDM Router** validates JWTs via Vault's public key (JWKS endpoint) and maps claims to RBAC roles defined in `cortex-tdm` config.
- **Cron Job** (`ldap-sync.sh`) runs nightly, pulls the CSV, updates LDAP, and logs to Vault.

## 4. Components & Repo Layout
```
/cortex-identity-access-management/
│   README.md               # project description
│   PLAN.md                 # this document
│   docs/architecture.html  # sanitized architecture diagram
│   scripts/ldap-sync.sh    # sync cron script (generic, no org names)
│   policies/vault.hcl      # Vault policies for JWT issuance & LDAP creds
│   terraform/              # optional infra as code for Docker & Vault
│   .github/workflows/ci.yml# CI linting for HCL & shell scripts
└── .gitignore
```
All secrets are referenced via environment variables (`VAULT_ADDR`, `VAULT_TOKEN`) and never committed.

## 5. Deployment Steps
1. **Provision Docker host** (macOS or Linux). Install Docker Engine.
2. **Deploy Vault** (Docker compose `vault.yml`). Enable `jwt` auth and create policies.
3. **Deploy OpenLDAP** (`ldap.yml`). Load sanitized schema.
4. **Add cron job** via systemd or `launchd` (macOS) that runs `scripts/ldap-sync.sh` nightly.
5. **Configure TDM router** to trust Vault's JWKS endpoint.
6. **Run CI** — GitHub Actions lint HCL, shellcheck scripts, and verify the diagram renders.

## 6. Security & Compliance
- **Zero-trust**: All service-to-Vault traffic over HTTPS with mTLS.
- **Secret management**: Vault stores LDAP admin password; the repo only contains the token-creation policy.
- **Audit logging**: Vault audit device writes to `audit.log`; cron logs to `ldap-sync.log`.
- **Boundary compliance**: No employer-specific identifiers appear in any file (checked via CI grep).

## 7. CI/CD Pipeline (GitHub Actions)
```yaml
name: CI
on: [push, pull_request]
jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: HCL lint
        run: terraform fmt -check -recursive
      - name: ShellCheck
        run: shellcheck scripts/*.sh
      - name: Boundary check
        run: |
          if grep -riE 'BNY|RedClaus' . --exclude-dir=.git; then
            echo "Forbidden reference found"; exit 1
          else
            echo "Boundary check passed"
          fi
```
The boundary check guarantees we never push disallowed references.

## 8. Timeline (4 weeks)
| Week | Deliverable |
|------|-------------|
| 1 | Docker compose files, Vault policies, and sanitized architecture diagram committed. |
| 2 | `ldap-sync.sh` script completed, unit-tested locally, and CI passes. |
| 3 | Deploy to a staging LAN, verify JWT flow end-to-end, run security scan. |
| 4 | Production rollout, hand-off documentation, post-deployment monitoring. |

## 9. Risks & Mitigations
| Risk | Likelihood | Impact | Mitigation |
|------|------------|--------|------------|
| LDAP schema drift | Medium | Service auth failures | Version-lock schema, automated schema validation CI step |
| Vault token leakage | Low | Full system compromise | Short-lived tokens, audit logs, rotate daily |
| Cron failure (network) | Medium | Stale user data | Alert on non-zero exit, retry logic with exponential backoff |
| Unauthorized repo exposure | Low | Confidential data leak | Boundary grep CI, code-owner review before merge |

## 10. Next Steps
- Add `scripts/ldap-sync.sh` (generic CSV import).
- Write Vault HCL policies (`policies/vault.hcl`).
- Commit CI workflow (`.github/workflows/ci.yml`).
- Tag the first release `v0.1.0`.

---
*All references to employer or personal identifiers have been removed per the boundary rule.*
