#!/usr/bin/env bash
# Unit tests for images/admin/scripts/backup-status.sh.
#
# backup.sh records each run in BACKUP_STATUS_FILE, where a
# consumer can see when the backup last ran and whether it failed. The written file is parsed with Python's json module, a reader
# independent of the jq that writes it, so an escaping fault in a failure
# reason (quotes, backslashes, newlines from mariadb-dump) shows up here.
#
# Runs on the host: needs bash, jq and python3. No Docker. The end-to-end run
# inside the admin image is tests/smoke/test-admin-backup-user.sh.
#
# Usage: ./tests/ci/test-admin-backup-status.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=images/admin/scripts/backup-status.sh
source "${REPO_ROOT}/images/admin/scripts/backup-status.sh"

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
_check() { local name="$1"; shift; if "$@"; then _pass "$name"; else _fail "$name"; fi; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
_inode() { stat -c '%i' "$1" 2>/dev/null || stat -f '%i' "$1"; }

# Assert one field of the status file with python: _field <file> <python expr> <expected repr>
_field() {
    python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
t = d["targets"][0]
sys.exit(0 if repr(eval(sys.argv[2])) == sys.argv[3] else 1)
' "$@"
}

echo "==============================="
echo "  Admin backup status writer"
echo "==============================="

echo "No consumer configured:"
unset BACKUP_STATUS_FILE
out="$(cd "${WORK}" && _backup_status_write true 10 2>&1)"; rc=$?
_check "unset BACKUP_STATUS_FILE returns 0" test "$rc" -eq 0
_check "unset BACKUP_STATUS_FILE writes nothing and says nothing" \
    test -z "$(ls -A "${WORK}")" -a -z "${out}"

echo "Successful run:"
export BACKUP_STATUS_FILE="${WORK}/backup-status.json"
_backup_status_write true 52428
_check "file is 0644 so another container's user can read it" \
    test "$(_mode "${BACKUP_STATUS_FILE}")" = 644
_check "top-level keys are exactly targets and written_at" \
    _field "${BACKUP_STATUS_FILE}" 'sorted(d)' "['targets', 'written_at']"
_check "one database target" _field "${BACKUP_STATUS_FILE}" '[x["name"] for x in d["targets"]]' "['database']"
_check "success is JSON true" _field "${BACKUP_STATUS_FILE}" 't["success"]' 'True'
_check "size_bytes is the number given" _field "${BACKUP_STATUS_FILE}" 't["size_bytes"]' '52428'
_check "no error key on success" _field "${BACKUP_STATUS_FILE}" '"error" in t' 'False'
_check "last_run_at equals written_at, a current unix time" \
    _field "${BACKUP_STATUS_FILE}" 't["last_run_at"] == d["written_at"] > 1700000000' 'True'

echo "Failed run:"
reason=$'mariadb-dump of app failed: ERROR 1045 (28000): Access denied for user \'backup\'@\'10.0.0.5\'\n"quoted" back\\slash\ttab'
before="$(_inode "${BACKUP_STATUS_FILE}")"
_backup_status_write false 0 "${reason}"
_check "success is JSON false" _field "${BACKUP_STATUS_FILE}" 't["success"]' 'False'
_check "error is the reason, byte for byte (quotes, backslash, newline, tab)" \
    _field "${BACKUP_STATUS_FILE}" 't["error"]' "$(python3 -c 'import sys; print(repr(sys.argv[1]))' "${reason}")"
_check "replaced by rename (new inode), never rewritten in place" \
    test "$(_inode "${BACKUP_STATUS_FILE}")" != "${before}"
_check "no temporary file left behind" test "$(ls -A "${WORK}")" = "backup-status.json"

echo "Write fails after the temporary file exists:"
out="$(_backup_status_write true not-a-number 2>&1)"; rc=$?
_check "returns 0 and warns" test "$rc" -eq 0 -a -n "${out}"
_check "the previous status is kept" _field "${BACKUP_STATUS_FILE}" 't["success"]' 'False'
_check "the temporary file is removed" test "$(ls -A "${WORK}")" = "backup-status.json"

echo "Unwritable status directory:"
export BACKUP_STATUS_FILE="${WORK}/missing/backup-status.json"
out="$(_backup_status_write true 10 2>&1)"; rc=$?
_check "returns 0: a lost status never fails the backup" test "$rc" -eq 0
_check "warns naming the path" grep -qF "could not write the backup status to ${BACKUP_STATUS_FILE}" <<<"${out}"
_check "writes nothing" test ! -e "${BACKUP_STATUS_FILE}"

echo "==============================="
echo "  PASS: ${PASS}  FAIL: ${FAIL}"
echo "==============================="
[[ "$FAIL" -eq 0 ]]
