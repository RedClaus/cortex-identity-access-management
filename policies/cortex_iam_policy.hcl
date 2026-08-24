# Vault policy file – cortex_iam_policy.hcl
# Defines JWT issuance roles and secret storage paths.
#
# Roles:
#   - role_jwt_cortex_tdm: Allows services in the TDM fleet to request a signed JWT.
#   - role_ldap_sync: Grants read access to the generic CSV source path.
#
# Policies are applied via `vault policy write` from CI.

# Enable JWT auth method at /auth/jwt
# path "jwt" {
#   capabilities = ["read"]
# }

# Role mapping for Cortex‑TDM services
path "jwt-auth/checkout-token" {
  capabilities = ["update"]
  allowed_parameters {
    role_name = { values = ["cortex-tdm"] }
  }
}

# Read‑only access for LDAP sync cron jobs
path "secret/data/generic-csv-source" {
  capabilities = ["read"]
  # No write permissions – only the sync script's service account can update it
}