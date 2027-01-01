#!/usr/bin/env bash
# =============================================================================
# Admin — database connection for backup.sh and integrity-check.sh
# =============================================================================
# Source this file. Both scripts reach the primary as the dedicated `backup`
# user over mutual TLS, never as root: the primary accepts root only on its own
# unix socket, so a root login over the network is refused with 1045. The user
# is created with REQUIRE X509 and its grants by the deployment.
#
# Environment:
#   MARIADB_HOST / MARIADB_PORT   Primary (default: mariadb-primary:3306)
#   MARIADB_BACKUP_PASSWORD       The backup user's password (required)
#   VAULT_CACERT                  Internal CA that signed the server certificate
#                                 (default: /certs/ca/ca.crt)
#   BACKUP_SSL_CERT               Client certificate (default: /certs/backup/client.crt)
#   BACKUP_SSL_KEY                Client key         (default: /certs/backup/client.key)
# =============================================================================

MARIADB_HOST="${MARIADB_HOST:-mariadb-primary}"
MARIADB_PORT="${MARIADB_PORT:-3306}"
BACKUP_SSL_CA="${VAULT_CACERT:-/certs/ca/ca.crt}"
BACKUP_SSL_CERT="${BACKUP_SSL_CERT:-/certs/backup/client.crt}"
BACKUP_SSL_KEY="${BACKUP_SSL_KEY:-/certs/backup/client.key}"

# Print why the backup user cannot be used; print nothing when it can.
_db_unusable() {
  if [[ -z "${MARIADB_BACKUP_PASSWORD:-}" ]]; then
    echo "MARIADB_BACKUP_PASSWORD is not set (Vault secrets/app/mariadb/backup, loaded through the admin VAULT_KV_SECRETS)."
    return
  fi
  local f
  for f in "${BACKUP_SSL_CA}" "${BACKUP_SSL_CERT}" "${BACKUP_SSL_KEY}"; do
    [[ -r "${f}" ]] || { echo "TLS file ${f} is missing or unreadable."; return; }
  done
}

# Run a MariaDB client as the backup user: _db_client <mariadb|mariadb-dump> [args...]
# The password goes through MYSQL_PWD so it never appears in the process list.
_db_client() {
  local tool="$1"
  shift
  MYSQL_PWD="${MARIADB_BACKUP_PASSWORD}" "${tool}" \
    -h "${MARIADB_HOST}" -P "${MARIADB_PORT}" -u backup \
    --ssl-ca="${BACKUP_SSL_CA}" --ssl-cert="${BACKUP_SSL_CERT}" --ssl-key="${BACKUP_SSL_KEY}" \
    "$@"
}
