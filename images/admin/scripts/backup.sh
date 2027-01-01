#!/usr/bin/env bash
# =============================================================================
# Admin — Backup Script (runs inside admin container)
# =============================================================================
# Produces an AES-256-CBC encrypted backup archive containing:
#   - Vault secrets (innodb-key, master-secret, hmac-secret, jwt-secret)
#   - Full mariadb-dump of the application database, taken as the `backup`
#     user over mutual TLS (backup-db.sh); root is never used
#
# Writes to /backups/<archive>.tar.gz.enc and appends to /backups/backups.sha256
# Sends an email notification on completion or failure.
#
# Environment variables (all required unless noted):
#   MARIADB_HOST            DB host  (default: mariadb-primary)
#   MARIADB_PORT            DB port  (default: 3306)
#   MARIADB_BACKUP_PASSWORD The backup user's password; TLS files: see backup-db.sh
#   MARIADB_DATABASE        Database to dump (default: app)
#   VAULT_ADDR              Vault address (default: http://vault:8200)
#   VAULT_TOKEN             Vault token with read access
#   VAULT_MOUNT_CRYPTO      KV mount holding cryptographic material (default: crypto)
#   VAULT_SECRET_PATH_INNODB   default: app/mariadb/innodb-key  (field: keyfile)
#   VAULT_SECRET_PATH_MASTER   default: app/kek/master          (field: value)
#   VAULT_SECRET_PATH_HMAC     default: app/kek/hmac            (field: value)
#   VAULT_SECRET_PATH_JWT      default: app/jwt                 (field: private_key)
#   BACKUP_PASSPHRASE       AES-256 encryption passphrase
#   BACKUP_OUTPUT_DIR       Output directory (default: /backups)
#   ADMIN_EMAIL_TO          Notification recipient (optional)
#   RCLONE_REMOTE_PATH      If set, upload completed archive to rclone remote
#   BACKUP_RETAIN_DAYS / BACKUP_RETAIN_WEEKLY   Retention, see prune-backups.sh
#   BACKUP_STATUS_FILE      If set, every run's result is recorded there for a
#                           consumer such as an admin panel; see backup-status.sh
#
# Retention runs only after a fully successful run. A failed dump never reaches
# it, and a failed upload is logged at ERROR, alerted, and keeps every archive.
# =============================================================================

set -euo pipefail

# shellcheck source=images/admin/scripts/backup-db.sh
source "$(dirname "${BASH_SOURCE[0]}")/backup-db.sh"
# shellcheck source=images/admin/scripts/backup-status.sh
source "$(dirname "${BASH_SOURCE[0]}")/backup-status.sh"
DB_NAME="${MARIADB_DATABASE:-app}"
VAULT_ADDR="${VAULT_ADDR:-http://vault:8200}"
: "${VAULT_TOKEN}"   # required: set -u stops the run here when it is unset
# All secrets in the archive (InnoDB keyfile, KEKs, JWT private key) live under the
# `crypto/` mount.
VAULT_MOUNT="${VAULT_MOUNT_CRYPTO:-crypto}"
BACKUP_DIR="${BACKUP_OUTPUT_DIR:-/backups}"
PASSPHRASE="${BACKUP_PASSPHRASE}"
TIMESTAMP="$(date -u +%Y%m%d-%H%M%S)"
ARCHIVE_NAME="${DB_NAME}-backup-${TIMESTAMP}"
ENCRYPTED_FILE="${BACKUP_DIR}/${ARCHIVE_NAME}.tar.gz.enc"

# Portable sha256
if command -v sha256sum &>/dev/null; then
  _sha256() { sha256sum "$1" | awk '{print $1}'; }
else
  _sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
fi

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; RESET='\033[0m'; BOLD='\033[1m'
info()  { printf "${GREEN}[backup]${RESET} %s\n" "$*"; }
warn()  { printf "${YELLOW}[backup] WARN:${RESET} %s\n" "$*" >&2; }
error() { printf "${RED}[backup] ERROR:${RESET} %s\n" "$*" >&2; }

# shellcheck disable=SC2034
NOTIFY_STATUS="success"
NOTIFY_DETAIL=""

# Send an alert email: _alert <subject> <detail>
_alert() {
  /opt/admin/scripts/notify.sh \
    --subject "$1 — ${TIMESTAMP}" \
    --body "$1 at $(date -u +%Y-%m-%dT%H:%M:%SZ).

Error: $2

Host: $(hostname)" || true
}

_fail() {
  # shellcheck disable=SC2034
  NOTIFY_STATUS="failure"
  NOTIFY_DETAIL="$*"
  error "$*"
  _backup_status_write false 0 "${NOTIFY_DETAIL}"
  _alert "Backup FAILED" "${NOTIFY_DETAIL}"
  exit 1
}
trap '_fail "Unexpected error on line ${LINENO}."' ERR

DB_UNUSABLE="$(_db_unusable)"
[[ -z "${DB_UNUSABLE}" ]] || _fail "cannot connect as the backup user: ${DB_UNUSABLE}"

# The directory is a host bind mount; the host must hand it to this
# container's user.
mkdir -p "${BACKUP_DIR}" 2>/dev/null || true
[[ -w "${BACKUP_DIR}" ]] \
  || _fail "${BACKUP_DIR} is not writable by $(id -un) ($(id -u):$(id -g)); the host directory must belong to the admin container's user."
chmod 700 "${BACKUP_DIR}"

TMPDIR_WORK="$(mktemp -d)"
trap 'rm -rf "${TMPDIR_WORK}"' EXIT
chmod 700 "${TMPDIR_WORK}"

WORKDIR="${TMPDIR_WORK}/${ARCHIVE_NAME}"
mkdir -p "${WORKDIR}/vault" "${WORKDIR}/db"

_write_secret() { printf '%s' "$2" > "$1"; chmod 600 "$1"; }

# ── 1. Export Vault secrets ───────────────────────────────────────────────────
info "Exporting secrets from Vault ..."

# Print one field of a secret in the configured KV v2 mount: _vault_read <path> <field>.
# The token goes to curl on stdin, so it is never in the process list. A secret that
# cannot be read fails; a missing field prints nothing, which _require_secret refuses.
_vault_read() {
  printf 'X-Vault-Token: %s\n' "${VAULT_TOKEN}" \
    | curl -sf --max-time 60 --retry 2 \
        -H @- \
        --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
        "${VAULT_ADDR}/v1/${VAULT_MOUNT}/data/$1" \
    | jq -r --arg field "$2" '.data.data[$field] // empty'
}

# The field name varies by path: InnoDB stores
# the full keyfile contents in `keyfile`, KEKs keep `value`, JWT private key
# lives in `private_key`. _require_secret takes (variable, path, field), reads
# exactly that field from the configured mount and stores it in the variable.
#
# It must run in this shell, never inside "$( ... )": _fail exits the shell it
# runs in, and in a command substitution that is only the subshell, so the run
# would carry on and archive an empty secret. An
# unreadable or empty secret stops the run here, before any archive exists.
_require_secret() {
  local value
  value="$(_vault_read "$2" "$3" 2>/dev/null)" \
    || _fail "Vault secret not found at ${VAULT_MOUNT}/$2 (field=$3)"
  [[ -n "${value}" ]] || _fail "Vault secret is empty at ${VAULT_MOUNT}/$2 (field=$3)"
  printf -v "$1" '%s' "${value}"
}

_require_secret INNODB_KEY    "${VAULT_SECRET_PATH_INNODB:-app/mariadb/innodb-key}" keyfile
_require_secret MASTER_SECRET "${VAULT_SECRET_PATH_MASTER:-app/kek/master}"          value
_require_secret HMAC_SECRET   "${VAULT_SECRET_PATH_HMAC:-app/kek/hmac}"              value
_write_secret "${WORKDIR}/vault/innodb-key.txt"    "${INNODB_KEY}"
_write_secret "${WORKDIR}/vault/master-secret.txt" "${MASTER_SECRET}"
_write_secret "${WORKDIR}/vault/hmac-secret.txt"   "${HMAC_SECRET}"

# JWT private key — optional in Vault; fall back to env var.
if JWT_VAL="$(_vault_read "${VAULT_SECRET_PATH_JWT:-app/jwt}" private_key 2>/dev/null)" && [[ -n "${JWT_VAL}" ]]; then
  _write_secret "${WORKDIR}/vault/jwt-secret.txt" "${JWT_VAL}"
elif [[ -n "${APP_JWT_SECRET:-}" ]]; then
  _write_secret "${WORKDIR}/vault/jwt-secret.txt" "${APP_JWT_SECRET}"
else
  warn "jwt private key not found in Vault or env — archiving as empty."
  _write_secret "${WORKDIR}/vault/jwt-secret.txt" ""
fi

info "Secrets exported."

# ── 2. Database dump ──────────────────────────────────────────────────────────
info "Dumping database ${DB_NAME} from ${MARIADB_HOST}:${MARIADB_PORT} ..."

# The dump's stderr is kept: a refused login or a missing grant must reach the
# log and the alert in the server's own words.
DUMP_ERR="${TMPDIR_WORK}/dump.err"
_db_client mariadb-dump \
  --single-transaction \
  --master-data=2 \
  --gtid \
  --hex-blob \
  --routines \
  --triggers \
  --events \
  --add-drop-database \
  --databases "${DB_NAME}" \
  2>"${DUMP_ERR}" \
| gzip -9 > "${WORKDIR}/db/app.sql.gz" \
  || _fail "mariadb-dump of ${DB_NAME} failed: $(tail -n 5 "${DUMP_ERR}")"
[[ ! -s "${DUMP_ERR}" ]] || warn "mariadb-dump: $(cat "${DUMP_ERR}")"

chmod 600 "${WORKDIR}/db/app.sql.gz"
DB_SIZE="$(wc -c < "${WORKDIR}/db/app.sql.gz" | tr -d ' ')"
info "Database dump complete (${DB_SIZE} bytes compressed)."

# The dump's own replication position, which the replica cold seed applies
# (seed-restore.sh reads .db.gtid_binlog_pos). awk reads the whole stream, so
# no early exit breaks the pipe.
DB_GTID="$(gzip -dc "${WORKDIR}/db/app.sql.gz" \
  | awk -F"'" '/^-- SET GLOBAL gtid_slave_pos=/ && g == "" { g = $2 } END { print g }')"

# ── 3. Checksums ──────────────────────────────────────────────────────────────
DB_CHECKSUM="$(_sha256 "${WORKDIR}/db/app.sql.gz")"
INNODB_CHECKSUM="$(_sha256 "${WORKDIR}/vault/innodb-key.txt")"
MASTER_CHECKSUM="$(_sha256 "${WORKDIR}/vault/master-secret.txt")"
HMAC_CHECKSUM="$(_sha256 "${WORKDIR}/vault/hmac-secret.txt")"
JWT_CHECKSUM="$(_sha256 "${WORKDIR}/vault/jwt-secret.txt")"

# ── 4. Manifest ───────────────────────────────────────────────────────────────
cat > "${WORKDIR}/manifest.json" <<MANIFEST
{
  "schema_version": "1",
  "backup_tool": "admin backup.sh (container)",
  "created_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "hostname": "$(hostname)",
  "database": "${DB_NAME}",
  "db": { "gtid_binlog_pos": "${DB_GTID}" },
  "encrypted": true,
  "encryption_algorithm": "AES-256-CBC PBKDF2-HMAC-SHA256 (262144 iterations)",
  "files": {
    "db/app.sql.gz":            { "sha256": "${DB_CHECKSUM}",      "bytes": ${DB_SIZE} },
    "vault/innodb-key.txt":     { "sha256": "${INNODB_CHECKSUM}"  },
    "vault/master-secret.txt":  { "sha256": "${MASTER_CHECKSUM}"  },
    "vault/hmac-secret.txt":    { "sha256": "${HMAC_CHECKSUM}"    },
    "vault/jwt-secret.txt":     { "sha256": "${JWT_CHECKSUM}"     }
  }
}
MANIFEST
chmod 600 "${WORKDIR}/manifest.json"

# ── 5. Encrypt and bundle ─────────────────────────────────────────────────────
info "Bundling and encrypting → ${ENCRYPTED_FILE} ..."
(cd "${TMPDIR_WORK}" && tar -czf - "${ARCHIVE_NAME}") \
  | PASSPHRASE="${PASSPHRASE}" openssl enc -aes-256-cbc -pbkdf2 -iter 262144 \
      -pass env:PASSPHRASE \
      -out "${ENCRYPTED_FILE}"
chmod 600 "${ENCRYPTED_FILE}"

ARCHIVE_CHECKSUM="$(_sha256 "${ENCRYPTED_FILE}")"
ARCHIVE_SIZE="$(wc -c < "${ENCRYPTED_FILE}" | tr -d ' ')"

# Append to sidecar checksum file
printf '%s  %s\n' "${ARCHIVE_CHECKSUM}" "${ARCHIVE_NAME}.tar.gz.enc" \
  >> "${BACKUP_DIR}/backups.sha256"

# ── 6. Upload to rclone remote (if configured) ────────────────────────────────
PROBLEM=""
if [[ -n "${RCLONE_REMOTE_PATH:-}" ]]; then
  info "Uploading to ${RCLONE_REMOTE_PATH} ..."
  if rclone copy "${ENCRYPTED_FILE}" "${RCLONE_REMOTE_PATH}/" --config /dev/null; then
    info "Upload complete."
  else
    PROBLEM="rclone upload to ${RCLONE_REMOTE_PATH} FAILED; ${ARCHIVE_NAME}.tar.gz.enc is on local disk only."
    error "${PROBLEM}"
    _alert "Backup upload FAILED" "${PROBLEM}"
  fi
fi

# ── 7. Retention ──────────────────────────────────────────────────────────────
if [[ -n "${PROBLEM}" ]]; then
  warn "Retention skipped because the upload failed; no archive deleted."
elif ! /opt/admin/scripts/prune-backups.sh "${ARCHIVE_NAME}.tar.gz.enc"; then
  PROBLEM="Retention failed (see the [prune] lines in the log); old archives may remain."
  error "${PROBLEM}"
  _alert "Backup retention FAILED" "${PROBLEM}"
fi
if [[ -n "${PROBLEM}" ]]; then
  _backup_status_write false "${ARCHIVE_SIZE}" "${PROBLEM}"
  exit 1
fi
_backup_status_write true "${ARCHIVE_SIZE}"

# ── 8. Notification ───────────────────────────────────────────────────────────
/opt/admin/scripts/notify.sh \
  --subject "Backup OK — ${TIMESTAMP}" \
  --body "Backup completed successfully at $(date -u +%Y-%m-%dT%H:%M:%SZ).

Archive:   ${ARCHIVE_NAME}.tar.gz.enc
Size:      ${ARCHIVE_SIZE} bytes
SHA-256:   ${ARCHIVE_CHECKSUM}
Database:  ${DB_SIZE} bytes (compressed dump)
Remote:    ${RCLONE_REMOTE_PATH:-not configured}" || true

printf '\n%b\n' "${BOLD}${GREEN}Backup complete.${RESET}"
printf "  File:    %s\n" "${ENCRYPTED_FILE}"
printf "  Size:    %s bytes\n" "${ARCHIVE_SIZE}"
printf "  SHA-256: %s\n" "${ARCHIVE_CHECKSUM}"
