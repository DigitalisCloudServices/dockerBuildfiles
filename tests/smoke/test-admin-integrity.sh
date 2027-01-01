#!/usr/bin/env bash
# Smoke test: the monthly backup integrity check, integrity-check.sh
#
# A real backup.sh run writes the archive under test. The check must decrypt
# the newest archive, verify the manifest SHA-256 of db/app.sql.gz, import the
# dump into an isolated schema with the binary log off for its session, check
# row-count minimums there, alert through notify.sh on any failure, and always
# drop the schema and remove its temp files. It must never write to `app`.
#
# Usage: IMAGE_TAG=<tag> tests/smoke/test-admin-integrity.sh
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/smoke/lib.sh
source "${SCRIPT_DIR}/lib.sh"
ADMIN_PREFIX="smoke-admin-int"
# shellcheck source=tests/smoke/admin-lib.sh
source "${SCRIPT_DIR}/admin-lib.sh"
trap _admin_cleanup EXIT
_admin_setup
_admin_volume backups
_admin_volume empty
BK="${ADMIN_PREFIX}-backups"
CHECK_DB="app_integrity_check"
# The fixture database has 3 migrations, 2 users and 3 orders: the minimum
# equals the count, so one row fewer in the archive fails the check.
MIN_OK="_schema_migrations=3 users=2 orders=3"
NOW="$(date +%s)"

# Re-encrypt a modified copy of the newest archive under a newer name.
#   badsha     — manifest SHA-256 of db/app.sql.gz replaced with zeros
#   qualified  — dump gains a statement that names `app` explicitly
#   empty      — dump replaced with one that creates no table
cat > "${ADMIN_STUBS}/forge-archive.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
mode="$1" name="$2" w="$(mktemp -d)"
src="$(printf '%s\n' /backups/app-backup-*.tar.gz.enc | sort | tail -1)"
openssl enc -d -aes-256-cbc -pbkdf2 -iter 262144 -pass env:BACKUP_PASSPHRASE -in "${src}" | tar -xzf - -C "${w}"
d="$(find "${w}" -mindepth 1 -maxdepth 1 -type d)"
case "${mode}" in
  badsha) sha="$(printf '0%.0s' $(seq 64))" ;;
  empty)
    echo "-- nothing" | gzip > "${d}/db/app.sql.gz"
    sha="$(sha256sum "${d}/db/app.sql.gz" | cut -c1-64)" ;;
  qualified)
    { gzip -dc "${d}/db/app.sql.gz"; echo "INSERT INTO \`app\`.\`users\` (name) VALUES ('injected');"; } \
      | gzip > "${w}/db.sql.gz"
    mv "${w}/db.sql.gz" "${d}/db/app.sql.gz"
    sha="$(sha256sum "${d}/db/app.sql.gz" | cut -c1-64)" ;;
esac
jq --arg s "${sha}" '.files["db/app.sql.gz"].sha256 = $s' "${d}/manifest.json" > "${w}/m.json"
mv "${w}/m.json" "${d}/manifest.json"
(cd "${w}" && tar -czf - "$(basename "${d}")") \
  | openssl enc -aes-256-cbc -pbkdf2 -iter 262144 -pass env:BACKUP_PASSPHRASE -out "/backups/${name}"
rm -rf "${w}"
EOF
# Print what the archive's consumers read: seed-restore.sh (replica cold seed)
# and restore-dr.sh take db/app.sql.gz and its manifest SHA-256, and
# seed-restore.sh applies .db.gtid_binlog_pos, which must be the dump's own
# position (the `-- SET GLOBAL gtid_slave_pos` comment mariadb-dump writes).
cat > "${ADMIN_STUBS}/archive-contract.sh" <<'EOF'
#!/bin/bash
set -uo pipefail
w="$(mktemp -d)"
src="$(printf '%s\n' /backups/app-backup-*.tar.gz.enc | sort | tail -1)"
openssl enc -d -aes-256-cbc -pbkdf2 -iter 262144 -pass env:BACKUP_PASSPHRASE -in "${src}" | tar -xzf - -C "${w}"
d="$(find "${w}" -mindepth 1 -maxdepth 1 -type d)"
echo "sha=$(jq -r '.files["db/app.sql.gz"].sha256 // empty' "${d}/manifest.json")"
echo "actual=$(sha256sum "${d}/db/app.sql.gz" 2>/dev/null | cut -c1-64)"
echo "gtid=$(jq -r '.db.gtid_binlog_pos // empty' "${d}/manifest.json")"
echo "dump=$(gzip -dc "${d}/db/app.sql.gz" 2>/dev/null | sed -n "s/^-- SET GLOBAL gtid_slave_pos='\(.*\)';$/\1/p")"
for f in innodb-key master-secret hmac-secret jwt-secret; do
  [[ -f "${d}/vault/${f}.txt" ]] || echo "missing=vault/${f}.txt"
done
rm -rf "${w}"
EOF
chmod 0755 "${ADMIN_STUBS}/forge-archive.sh" "${ADMIN_STUBS}/archive-contract.sh"

_admin_start_db
if out="$(_admin_job /opt/admin/scripts/backup.sh -v "${BK}:/backups" -e BACKUP_OUTPUT_DIR=/backups)"; then
    _pass "setup: backup.sh wrote an archive"
else
    _fail "setup: backup.sh failed"; _indent "$(tail -n 15 <<<"$out")"; _report; exit 1
fi
# A row written after the backup: it must survive every run below, and the
# archive's own counts must not see it.
_admin_sql -e "INSERT INTO app.users (name) VALUES ('sentinel-after-backup')"

# Run the check against INT_VOL (default: the backups volume).
# Usage: _integrity <script args> <min rows> [docker args...]
_integrity() {
    _admin_job "/opt/admin/scripts/integrity-check.sh $1; rc=\$?; echo \"TMP_LEFT=\$(ls -A /tmp | wc -l)\"; exit \$rc" \
        -v "${INT_VOL:-$BK}:/backups" -e BACKUP_OUTPUT_DIR=/backups -e INTEGRITY_MIN_ROWS="$2" "${@:3}"
}
# The schema is gone, temp files are gone and `app` is exactly as it was.
_clean() {
    [[ -z "$(_admin_sql -e "SHOW DATABASES LIKE '${CHECK_DB}'")" ]] \
        && grep -q '^TMP_LEFT=0$' <<<"$1" \
        && [[ "$(_admin_sql -e "SELECT COUNT(*), SUM(name = 'sentinel-after-backup') FROM app.users")" == $'3\t1' ]]
}
# Expect a failed check: non-zero exit, FAILED logged, an alert sent, clean.
_expect_failure() {
    local label="$1" out rc=0
    shift
    out="$(_integrity "$@")" || rc=$?
    if (( rc != 0 )) && grep -q "Integrity check FAILED" <<<"$out" \
        && grep -q "\[msmtp-stub\] Subject: Integrity check FAILED" <<<"$out" && _clean "$out"; then
        _pass "integrity: ${label}"
    else
        _fail "integrity: ${label} (rc=${rc})"; _indent "$(tail -n 12 <<<"$out")"
    fi
}

# --- 0. The archive is in the format every consumer reads ----------------
contract="$(_admin_job /stubs/archive-contract.sh -v "${BK}:/backups")"
c_sha="$(sed -n 's/^sha=//p' <<<"$contract")"; c_actual="$(sed -n 's/^actual=//p' <<<"$contract")"
c_gtid="$(sed -n 's/^gtid=//p' <<<"$contract")"; c_dump="$(sed -n 's/^dump=//p' <<<"$contract")"
if [[ -n "$c_sha" && "$c_sha" == "$c_actual" && -n "$c_gtid" && "$c_gtid" == "$c_dump" ]] \
    && _lacks "missing=" "$contract"; then
    _pass "archive: db/app.sql.gz, its manifest SHA-256, vault files, dump GTID ${c_gtid} in the manifest"
else
    _fail "archive: not in the format seed-restore.sh and restore-dr.sh read"; _indent "$contract"
fi

# --- 1. A good archive passes on the first Sunday and leaves nothing behind -
if out="$(_integrity --first-sunday "$MIN_OK" -e STUB_DOW=7)" && grep -q "Integrity check PASSED" <<<"$out"; then
    _pass "integrity: good archive passes"
else
    _fail "integrity: good archive did not pass"; _indent "$(tail -n 12 <<<"$out")"
fi
_check "integrity: schema dropped, temp files removed, app untouched" _clean "$out"
_check "integrity: no alert on success" _lacks "msmtp-stub" "$out"
binlog="$(docker exec "$ADMIN_DB" sh -c 'for f in /var/lib/mysql/mysql-bin.[0-9][0-9][0-9][0-9][0-9][0-9]; do mariadb-binlog "$f"; done' 2>/dev/null)"
_check "integrity: binary log is recording (sentinel insert present)" grep -q "sentinel-after-backup" <<<"$binlog"
_check "integrity: nothing about ${CHECK_DB} reached the binary log" _lacks "$CHECK_DB" "$binlog"

# --- 2. The first-Sunday guard ---------------------------------------------
out="$(_integrity --first-sunday "$MIN_OK" -e STUB_DOW=3)" && rc=0 || rc=$?
if (( rc == 0 )) && grep -q "not the first Sunday" <<<"$out" && ! grep -q "Integrity check" <<<"$out"; then
    _pass "integrity: --first-sunday skips on a weekday without checking"
else
    _fail "integrity: --first-sunday did not skip on a weekday (rc=${rc})"; _indent "$out"
fi

out="$(_integrity "" "")" && rc=0 || rc=$?
if (( rc == 0 )) && grep -q "WARNING: INTEGRITY_MIN_ROWS is not set" <<<"$out" && grep -q "PASSED: .* table(s)\." <<<"$out"; then
    _pass "integrity: without INTEGRITY_MIN_ROWS it warns and checks the import and the table count"
else
    _fail "integrity: without INTEGRITY_MIN_ROWS (rc=${rc})"; _indent "$(tail -n 6 <<<"$out")"
fi

# --- 3. A newer pubkey-mode manual archive is skipped, not failed ---------
PUBKEY="$(_archive_name $((NOW + 7200)))"
_admin_sh "head -c 4096 /dev/urandom > /backups/${PUBKEY}; echo k > /backups/${PUBKEY%.tar.gz.enc}.key.enc" \
    -v "${BK}:/backups"
out="$(_integrity "" "$MIN_OK")" && rc=0 || rc=$?
if (( rc == 0 )) && grep -q "Integrity check PASSED" <<<"$out" && _lacks "${PUBKEY}" "$(grep PASSED <<<"$out")"; then
    _pass "integrity: a pubkey-mode archive (.key.enc sibling) is skipped"
else
    _fail "integrity: a pubkey-mode archive was not skipped (rc=${rc})"; _indent "$(tail -n 6 <<<"$out")"
fi
_admin_sh "rm -f /backups/${PUBKEY} /backups/${PUBKEY%.tar.gz.enc}.key.enc" -v "${BK}:/backups"

# --- 4. Failures alert and clean up ----------------------------------------
_expect_failure "row count below its minimum fails" "" "_schema_migrations=3 users=3 orders=3"
_expect_failure "missing key table fails" "" "no_such_table=1"
_expect_failure "malformed INTEGRITY_MIN_ROWS fails before import" "" "users;DROP=1"
_expect_failure "refuses INTEGRITY_CHECK_DATABASE=app" "" "$MIN_OK" -e INTEGRITY_CHECK_DATABASE=app
INT_VOL="${ADMIN_PREFIX}-empty" _expect_failure "no archive at all fails" "" "$MIN_OK"

FORGED="$(_archive_name $((NOW + 3600)))"
_admin_sh "head -c 4096 /dev/urandom > /backups/${FORGED}" -v "${BK}:/backups"
_expect_failure "corrupt newest archive fails" "" "$MIN_OK"
for mode in badsha empty qualified; do
    _admin_sh "rm -f /backups/${FORGED}" -v "${BK}:/backups"
    _admin_job "/stubs/forge-archive.sh ${mode} ${FORGED}" -v "${BK}:/backups" >/dev/null
    case "$mode" in
        badsha)    _expect_failure "manifest checksum mismatch fails" "" "$MIN_OK" ;;
        empty)     _expect_failure "a dump with no tables fails without INTEGRITY_MIN_ROWS" "" "" ;;
        qualified) _expect_failure "dump naming \`app\` is refused" "" "$MIN_OK" ;;
    esac
done
_check "integrity: refused dump wrote nothing to app" \
    test "$(_admin_sql -e "SELECT COUNT(*) FROM app.users WHERE name = 'injected'")" = 0

_report
