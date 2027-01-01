#!/usr/bin/env bash
# =============================================================================
# Admin — Backup Integrity Check (runs inside admin container)
# =============================================================================
# Usage: integrity-check.sh [--first-sunday]
#
# Proves the newest archive in BACKUP_OUTPUT_DIR restores: decrypts it, checks
# db/app.sql.gz against the SHA-256 in its manifest, imports the dump into a
# scratch schema on the primary and checks row-count minimums there. It
# connects as the `backup` user over mutual TLS (backup-db.sh), which can read
# the live database and write only the scratch schema.
#
# The live database is never written:
#   - the import session runs with sql_log_bin=0, so nothing reaches the binary
#     log and nothing replicates to the replicas or the DR host;
#   - mysqldump --databases writes DROP DATABASE / CREATE DATABASE / USE lines
#     for the live database; they are removed, so the dump lands in the scratch
#     schema (the connection's default database);
#   - a dump that still names the live database, or switches database, is
#     refused before anything is imported.
# The scratch schema and temp files are always removed. Any failure is logged
# at ERROR, alerted through notify.sh, and exits 1.
#
# --first-sunday  Do nothing unless today (UTC) is a Sunday. The entrypoint's
#                 cron line runs on days 1-7 at 03:00, so with this guard the
#                 check runs on the first Sunday of each month. Cron cannot say
#                 that in one expression: a day-of-month and a day-of-week
#                 field together match either one, not both.
#
# Environment:
#   MARIADB_HOST / MARIADB_PORT / MARIADB_BACKUP_PASSWORD (see backup-db.sh)
#   MARIADB_DATABASE           Live database (default: app)
#   BACKUP_OUTPUT_DIR          Archive directory (default: /backups)
#   BACKUP_PASSPHRASE          Archive passphrase
#   INTEGRITY_CHECK_DATABASE   Scratch schema (default: app_integrity_check; the
#                              backup user's write grants cover this name only)
#   INTEGRITY_MIN_ROWS         Space-separated table=minimum pairs, such as
#                              "users=1 orders=1000". Set it: without it the
#                              check proves only that the dump imports and holds
#                              at least one table, so a truncated dump can pass
# =============================================================================

set -euo pipefail

if [[ "${1:-}" == "--first-sunday" && "$(date -u +%u)" != 7 ]]; then
  echo "[integrity] Today is not the first Sunday of the month; nothing to do."
  exit 0
fi

# shellcheck source=images/admin/scripts/backup-db.sh
source "$(dirname "${BASH_SOURCE[0]}")/backup-db.sh"
DB_NAME="${MARIADB_DATABASE:-app}"
BACKUP_DIR="${BACKUP_OUTPUT_DIR:-/backups}"
CHECK_DB="${INTEGRITY_CHECK_DATABASE:-app_integrity_check}"
# Floors far below normal volume catch an empty or truncated dump, not normal churn.
MIN_ROWS="${INTEGRITY_MIN_ROWS:-}"
TIMESTAMP="$(date -u +%Y%m%d-%H%M%S)"
SCHEMA_CREATED=false

info()  { printf '[integrity] %s\n' "$*"; }
warn()  { printf '[integrity] WARNING: %s\n' "$*" >&2; }
error() { printf '[integrity] ERROR: %s\n' "$*" >&2; }

_fail() {
  error "Integrity check FAILED: $*"
  /opt/admin/scripts/notify.sh \
    --subject "Integrity check FAILED — ${TIMESTAMP}" \
    --body "The monthly backup integrity check failed at $(date -u +%Y-%m-%dT%H:%M:%SZ).

Archive: ${ARCHIVE:-none}
Error:   $*

Host: $(hostname)" || true
  exit 1
}
trap '_fail "unexpected error on line ${LINENO}"' ERR

# Every statement, the import included, runs with binary logging off.
_mysql() {
  _db_client mariadb --init-command="SET SESSION sql_log_bin=0" -N -B "$@"
}

WORK="$(mktemp -d)"
_cleanup() {
  if [[ "${SCHEMA_CREATED}" == true ]]; then
    _mysql -e "DROP DATABASE IF EXISTS \`${CHECK_DB}\`" \
      || error "could not drop ${CHECK_DB}; drop it by hand."
  fi
  rm -rf "${WORK}"
}
trap _cleanup EXIT

# ── Settings ──────────────────────────────────────────────────────────────────
[[ -n "${BACKUP_PASSPHRASE:-}" ]] || _fail "BACKUP_PASSPHRASE must be set."
DB_UNUSABLE="$(_db_unusable)"
[[ -z "${DB_UNUSABLE}" ]] || _fail "cannot connect as the backup user: ${DB_UNUSABLE}"
[[ "${CHECK_DB}" =~ ^[A-Za-z0-9_]+$ && "${CHECK_DB}" != "${DB_NAME}" ]] \
  || _fail "INTEGRITY_CHECK_DATABASE='${CHECK_DB}' must be a plain name other than ${DB_NAME}."
read -ra SPECS <<< "${MIN_ROWS}"
[[ -n "${MIN_ROWS}" ]] || warn "INTEGRITY_MIN_ROWS is not set; only the import and the number of tables are checked."
for spec in "${SPECS[@]}"; do
  [[ "${spec}" =~ ^[A-Za-z0-9_]+=[0-9]+$ ]] || _fail "INTEGRITY_MIN_ROWS entry '${spec}' is not table=minimum."
done

# ── Newest archive ────────────────────────────────────────────────────────────
shopt -s nullglob
# A manual pubkey-mode archive (with a <stem>.key.enc beside it) needs the
# private key, not the passphrase, so it is not this check's to open.
ARCHIVES=()
for f in "${BACKUP_DIR}/${DB_NAME}-backup-"[0-9]*.tar.gz.enc; do
  [[ -e "${f%.tar.gz.enc}.key.enc" ]] || ARCHIVES+=("${f}")
done
(( ${#ARCHIVES[@]} > 0 )) || _fail "no archive found in ${BACKUP_DIR}."
ARCHIVE="$(printf '%s\n' "${ARCHIVES[@]}" | sort | tail -n 1)"
ARCHIVE="${ARCHIVE##*/}"
info "Checking ${ARCHIVE} ..."

openssl enc -d -aes-256-cbc -pbkdf2 -iter 262144 -pass env:BACKUP_PASSPHRASE \
    -in "${BACKUP_DIR}/${ARCHIVE}" | tar -xzf - -C "${WORK}" \
  || _fail "cannot decrypt or unpack the archive."
EXTRACTED="$(find "${WORK}" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
DUMP="${EXTRACTED}/db/app.sql.gz"
[[ -f "${EXTRACTED}/manifest.json" && -f "${DUMP}" ]] || _fail "archive has no manifest.json or db/app.sql.gz."

EXPECTED="$(jq -r '.files["db/app.sql.gz"].sha256 // empty' "${EXTRACTED}/manifest.json")" \
  || _fail "manifest.json is not valid JSON."
ACTUAL="$(sha256sum "${DUMP}" | cut -c1-64)"
[[ -n "${EXPECTED}" && "${ACTUAL}" == "${EXPECTED}" ]] \
  || _fail "checksum mismatch for db/app.sql.gz: manifest ${EXPECTED:-missing}, actual ${ACTUAL}."
info "db/app.sql.gz matches its manifest SHA-256."

# ── Import into the scratch schema ────────────────────────────────────────────
_scoped_dump() {
  gzip -dc "${DUMP}" | sed -E '/^(\/\*![0-9]+ )?(DROP|CREATE) (DATABASE|SCHEMA) /d; /^USE /d'
}
# grep -c reads the whole stream: grep -q would stop early and break the pipe.
UNSAFE="$(_scoped_dump | grep -ciE "^[[:space:]]*(/\*![0-9]+[[:space:]]*)?(USE|CREATE[[:space:]]+(DATABASE|SCHEMA)|DROP[[:space:]]+(DATABASE|SCHEMA))([[:space:]]|$)|\`${DB_NAME}\`\." || true)"
[[ "${UNSAFE}" == 0 ]] \
  || _fail "dump still switches database or names \`${DB_NAME}\` (${UNSAFE} line(s)); refusing to import."

SCHEMA_CREATED=true
_mysql -e "DROP DATABASE IF EXISTS \`${CHECK_DB}\`; CREATE DATABASE \`${CHECK_DB}\`" \
  || _fail "cannot create ${CHECK_DB} on ${MARIADB_HOST}."
_scoped_dump | _mysql "${CHECK_DB}" || _fail "import into ${CHECK_DB} failed."
info "Dump imported into ${CHECK_DB}."

# ── Row-count minimums ────────────────────────────────────────────────────────
TABLES="$(_mysql -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '${CHECK_DB}'")" \
  || _fail "cannot count the restored tables."
(( TABLES > 0 )) || _fail "the restored dump holds no tables."
COUNTS=("${TABLES} table(s)")
for spec in "${SPECS[@]}"; do
  table="${spec%%=*}"
  minimum="${spec#*=}"
  count="$(_mysql -e "SELECT COUNT(*) FROM \`${CHECK_DB}\`.\`${table}\`")" \
    || _fail "table ${table} is missing from the restored dump."
  (( count >= minimum )) || _fail "${table} has ${count} row(s), below the minimum of ${minimum}."
  COUNTS+=("${table}=${count}")
done

info "Integrity check PASSED: ${ARCHIVE} restores; ${COUNTS[*]}."
