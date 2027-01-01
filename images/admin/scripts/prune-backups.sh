#!/usr/bin/env bash
# =============================================================================
# Admin — Backup Retention (runs inside admin container, called by backup.sh)
# =============================================================================
# Usage: prune-backups.sh <archive-just-written>
#
# Deletes archives named <db>-backup-YYYYMMDD-HHMMSS.tar.gz.enc whose name
# timestamp (UTC) is more than BACKUP_RETAIN_DAYS old, or more than
# BACKUP_RETAIN_WEEKLY old when that timestamp falls on a Sunday. Age comes from
# the name, not the file's mtime, so one rule serves the local directory and
# any rclone remote, and a copy that resets mtimes cannot change it. The
# archive named on the command line is never deleted, and names that do not
# parse are never touched. A deleted archive takes with it its <stem>.key.enc
# (an archive encrypted to a public key) and its line in either ledger:
# backups.sha256 (this image) or app-backups.sha256 (a backup taken on the host).
#
# Environment:
#   BACKUP_OUTPUT_DIR      Local archive directory (default: /backups)
#   BACKUP_RETAIN_DAYS     Days to keep daily archives (default: 30)
#   BACKUP_RETAIN_WEEKLY   Days to keep Sunday archives (default: 90)
#   MARIADB_DATABASE       Database name, the archive name prefix (default: app)
#   RCLONE_REMOTE_PATH     If set, the same rule is applied to this remote
# =============================================================================

set -euo pipefail

KEEP="${1:?Usage: prune-backups.sh <archive-just-written>}"
BACKUP_DIR="${BACKUP_OUTPUT_DIR:-/backups}"
RETAIN_DAYS="${BACKUP_RETAIN_DAYS:-30}"
RETAIN_WEEKLY="${BACKUP_RETAIN_WEEKLY:-90}"
PREFIX="${MARIADB_DATABASE:-app}-backup-"

info()  { printf '[prune] %s\n' "$*"; }
error() { printf '[prune] ERROR: %s\n' "$*" >&2; }

if ! [[ "${RETAIN_DAYS}" =~ ^[1-9][0-9]*$ && "${RETAIN_WEEKLY}" =~ ^[1-9][0-9]*$ ]] \
    || (( RETAIN_WEEKLY < RETAIN_DAYS )); then
  error "BACKUP_RETAIN_DAYS=${RETAIN_DAYS} and BACKUP_RETAIN_WEEKLY=${RETAIN_WEEKLY} must be whole days, WEEKLY >= DAYS. Nothing deleted."
  exit 1
fi

NOW="$(date -u +%s)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Read archive names on stdin; print the ones the rule expires.
_expired() {
  local name ts epoch limit
  while IFS= read -r name; do
    [[ "${name}" == "${KEEP}" ]] && continue
    ts="${name#"${PREFIX}"}"
    ts="${ts%.tar.gz.enc}"
    [[ "${name}" == "${PREFIX}${ts}.tar.gz.enc" ]] || continue
    [[ "${ts}" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})-([0-9]{2})([0-9]{2})([0-9]{2})$ ]] || continue
    epoch="$(date -u -d "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}" +%s 2>/dev/null)" \
      || continue
    limit="${RETAIN_DAYS}"
    [[ "$(date -u -d "@${epoch}" +%u)" == 7 ]] && limit="${RETAIN_WEEKLY}"
    if (( NOW - epoch > limit * 86400 )); then
      printf '%s\n' "${name}"
    fi
  done
}

# ── Local ─────────────────────────────────────────────────────────────────────
shopt -s nullglob
for f in "${BACKUP_DIR}/${PREFIX}"*.tar.gz.enc; do
  printf '%s\n' "${f##*/}"
done | _expired > "${WORK}/local"

deleted=0
while IFS= read -r name; do
  rm -f -- "${BACKUP_DIR:?}/${name}" "${BACKUP_DIR:?}/${name%.tar.gz.enc}.key.enc"
  info "Deleted ${name}"
  deleted=$((deleted + 1))
done < "${WORK}/local"

for ledger in "${BACKUP_DIR}/backups.sha256" "${BACKUP_DIR}/app-backups.sha256"; do
  (( deleted > 0 )) && [[ -f "${ledger}" ]] || continue
  # Keep every ledger line except those whose file name was just deleted.
  awk 'NR == FNR { gone[$0]; next } !($2 in gone)' "${WORK}/local" "${ledger}" > "${ledger}.new"
  chmod --reference="${ledger}" "${ledger}.new"
  mv "${ledger}.new" "${ledger}"
done
info "Local retention: ${deleted} archive(s) deleted from ${BACKUP_DIR} (daily ${RETAIN_DAYS}d, Sunday ${RETAIN_WEEKLY}d)."

# ── Remote ────────────────────────────────────────────────────────────────────
if [[ -n "${RCLONE_REMOTE_PATH:-}" ]]; then
  rclone lsf "${RCLONE_REMOTE_PATH}/" --files-only --include "${PREFIX}*.tar.gz.enc" --config /dev/null \
    | _expired > "${WORK}/remote"
  if [[ -s "${WORK}/remote" ]]; then
    rclone delete "${RCLONE_REMOTE_PATH}/" --files-from-raw "${WORK}/remote" --config /dev/null
  fi
  info "Remote retention: $(wc -l < "${WORK}/remote" | tr -d ' ') archive(s) deleted from ${RCLONE_REMOTE_PATH}."
fi
