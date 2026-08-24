#!/usr/bin/env bash
# ldap-sync.sh — generic CSV import into OpenLDAP
# Nightly cron: pulls a CSV export, updates LDAP entries, logs to Vault.
set -euo pipefail

# Environment variables (set via systemd / launchd / Vault)
: "${VAULT_ADDR:?VAULT_ADDR required}"
: "${VAULT_TOKEN:?VAULT_TOKEN required}"
: "${LDAP_HOST:?LDAP_HOST required}"
: "${LDAP_BIND_DN:?LDAP_BIND_DN required}"
: "${LDAP_BIND_PW:?LDAP_BIND_PW required}"
: "${LDAP_BASE_DN:?LDAP_BASE_DN required}"
: "${CSV_SOURCE:?CSV_SOURCE required (local path or s3:// URI)}"

LOG_FILE="${LOG_FILE:-/var/log/cortex-iam/ldap-sync.log}"
TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

log() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$LOG_FILE"; }

log "=== LDAP sync started at $TIMESTAMP ==="

# 1. Pull the CSV export (generic org directory)
TMP_CSV="$(mktemp -t ldap-sync.XXXXXX)"
trap 'rm -f "$TMP_CSV"' EXIT

if [[ "$CSV_SOURCE" =~ ^s3:// ]]; then
  aws s3 cp "$CSV_SOURCE" "$TMP_CSV"
elif [[ "$CSV_SOURCE" =~ ^gs:// ]]; then
  gsutil cp "$CSV_SOURCE" "$TMP_CSV"
elif [[ -f "$CSV_SOURCE" ]]; then
  cp "$CSV_SOURCE" "$TMP_CSV"
else
  log "ERROR: CSV_SOURCE $CSV_SOURCE is not reachable"
  curl -fsS -X POST -H "X-Vault-Token: $VAULT_TOKEN" \
    -d "{\"timestamp\":\"$TIMESTAMP\",\"status\":\"error\",\"reason\":\"csv_unreachable\"}" \
    "$VAULT_ADDR/v1/sys/audit-hash/cortex-iam-ldap-sync" >/dev/null || true
  exit 1
fi

# 2. Validate CSV header (expected: uid,cn,mail,role,ou)
EXPECTED_HEADER="uid,cn,mail,role,ou"
ACTUAL_HEADER="$(head -1 "$TMP_CSV")"
if [[ "$ACTUAL_HEADER" != "$EXPECTED_HEADER" ]]; then
  log "ERROR: CSV header mismatch. Expected '$EXPECTED_HEADER', got '$ACTUAL_HEADER'"
  exit 2
fi

# 3. Apply changes via ldapmodify batch file
BATCH_FILE="$(mktemp -t ldap-batch.XXXXXX)"
trap 'rm -f "$TMP_CSV" "$BATCH_FILE"' EXIT

while IFS=',' read -r uid cn mail role ou; do
  [[ "$uid" == "uid" ]] && continue  # skip header
  cat >> "$BATCH_FILE" <<EOF
dn: uid=$uid,$LDAP_BASE_DN
changetype: modify
replace: cn
cn: $cn
-
replace: mail
mail: $mail
-
replace: employeeType
employeeType: $role
-

EOF
done < "$TMP_CSV"

if ldapmodify -H "ldap://$LDAP_HOST" -D "$LDAP_BIND_DN" -w "$LDAP_BIND_PW" -f "$BATCH_FILE"; then
  log "LDAP sync OK"
  STATUS="ok"
else
  log "ERROR: ldapmodify failed"
  STATUS="error"
fi

COUNT="$(grep -c '^dn:' "$BATCH_FILE" 2>/dev/null || echo 0)"
log "Processed entries: $COUNT"

# 4. Push summary to Vault (for audit + monitoring)
curl -fsS -X POST -H "X-Vault-Token: $VAULT_TOKEN" \
  -d "{\"timestamp\":\"$TIMESTAMP\",\"status\":\"$STATUS\",\"entries\":$COUNT}" \
  "$VAULT_ADDR/v1/sys/audit-hash/cortex-iam-ldap-sync" >/dev/null || \
  log "WARN: vault audit push failed"

log "=== LDAP sync complete ==="
exit 0