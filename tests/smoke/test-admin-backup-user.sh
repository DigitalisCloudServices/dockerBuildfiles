#!/usr/bin/env bash
# Smoke test: the scheduled backup reaches the primary as the `backup` user.
#
# The mariadb-primary image refuses root over the network, so a backup.sh that
# dumps as root fails with 1045 at every scheduled run. The database here is
# set up the same way (admin-lib.sh): TLS required, root on the socket only,
# and a `backup` user that requires a client certificate. The backup must
# succeed as that user, the user must be unable to change `app`, and a dump
# that fails must print the server's own error rather than a bare line number.
#
# Every run, good or bad, must also leave its result in BACKUP_STATUS_FILE,
# for a consumer in another container. The file is read back the way such a
# consumer reads it: as root with every capability dropped, so only its "other"
# permission bits count.
#
# Usage: IMAGE_TAG=<tag> tests/smoke/test-admin-backup-user.sh
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/smoke/lib.sh
source "${SCRIPT_DIR}/lib.sh"
ADMIN_PREFIX="smoke-admin-user"
# shellcheck source=tests/smoke/admin-lib.sh
source "${SCRIPT_DIR}/admin-lib.sh"
trap _admin_cleanup EXIT
_admin_setup
_admin_volume backups
BK="${ADMIN_PREFIX}-backups"
_admin_volume status "${ADMIN_UID}:${ADMIN_GID}" 0755
ST="${ADMIN_PREFIX}-status"

echo "=== Admin backup user ==="
_admin_start_db

# Run the mariadb client in the admin image over TLS. Usage: _client <password> <args...>
_client() {
    local pw="$1"
    shift
    MYSQL_PWD="$pw" _admin_job "mariadb -h${ADMIN_DB} --ssl-ca=/certs/ca/ca.crt --connect-timeout=5 $*" -e MYSQL_PWD
}
_backup_sql() {
    _client "${ADMIN_BACKUP_DB_PASS}" "-ubackup --ssl-cert=/certs/backup/client.crt" \
        "--ssl-key=/certs/backup/client.key -e \"$1\""
}
_archives() { _admin_job 'ls /backups/*.tar.gz.enc 2>/dev/null | wc -l' -v "${BK}:/backups"; }
_backup() {
    _admin_job /opt/admin/scripts/backup.sh -v "${BK}:/backups" -e BACKUP_OUTPUT_DIR=/backups \
        -v "${ST}:/backup-status" -e BACKUP_STATUS_FILE=/backup-status/backup-status.json "$@"
}
# Answer a jq query on the status file as the API container would read it.
_status() {
    docker run --rm --user 0:0 --cap-drop ALL -v "${ST}:/backup-status:ro" \
        --entrypoint jq "$ADMIN_IMG" -r "$1" /backup-status/backup-status.json 2>&1
}

# The fixture is only a faithful copy of production if these two hold.
out="$(_client "${ADMIN_DB_PASS}" "-uroot -e 'SELECT 1'" || true)"
_check "primary refuses root over the network, as production does" grep -q "1045" <<<"$out"
out="$(_client "${ADMIN_BACKUP_DB_PASS}" "-ubackup -e 'SELECT 1'" || true)"
_check "backup user without its client certificate is refused (REQUIRE X509)" grep -q "1045" <<<"$out"

if out="$(_backup)"; then
    _check "backup: succeeds as the backup user over TLS and writes one archive" \
        test "$(_archives)" = 1
    _check "status: a successful run is recorded, readable by the API's user" \
        test "$(_status '.targets[0].success')" = true
    _check "status: the successful run records the archive size" \
        test "$(_status '.targets[0].size_bytes > 0 and (.targets[0] | has("error") | not)')" = true
else
    _fail "backup: failed as the backup user over TLS"; _indent "$(tail -n 8 <<<"$out")"
fi

for stmt in "INSERT INTO app.users (name) VALUES ('x')" "UPDATE app.users SET name = 'x'" \
    "DELETE FROM app.users" "CREATE TABLE app.t (i INT)" "DROP TABLE app.orders" \
    "ALTER TABLE app.users ADD COLUMN c INT" "CREATE DATABASE app_other"; do
    out="$(_backup_sql "$stmt" || true)"
    _check "backup user cannot run: ${stmt}" grep -qE "ERROR (1044|1142)" <<<"$out"
done
_check "app is unchanged after the denied writes" \
    test "$(_admin_sql -e 'SELECT COUNT(*) FROM app.users; SELECT COUNT(*) FROM app.orders' | tr '\n' ' ')" = "2 3 "

if out="$(_backup -e MARIADB_BACKUP_PASSWORD=wrong-password)"; then
    _fail "backup: succeeded with a wrong backup user password"
else
    _check "backup: a refused login prints the server's error, not a line number" \
        grep -q "Access denied for user 'backup'" <<<"$out"
    _check "backup: a refused login leaves no new archive" test "$(_archives)" = 1
    _check "status: a failed run is recorded as failed" \
        test "$(_status '.targets[0].success')" = false
    _check "status: the failed run records the server's error as its reason" \
        grep -q "Access denied for user 'backup'" <<<"$(_status '.targets[0].error')"
fi

if out="$(_backup -e MARIADB_BACKUP_PASSWORD=)"; then
    _fail "backup: succeeded without a backup user password"
else
    _check "backup: no backup user password fails naming MARIADB_BACKUP_PASSWORD" \
        grep -q "MARIADB_BACKUP_PASSWORD" <<<"$out"
fi

# A required secret that cannot be read, or comes back empty, must stop the run
# before any archive exists. The InnoDB key
# (field keyfile) and the master secret (field value) stand for the three.
for mode in FAIL EMPTY; do
    for field in keyfile value; do
        if out="$(_backup -e "VAULT_STUB_${mode}=${field}")"; then
            _fail "backup: succeeded with Vault field ${field} ${mode}"
        else
            _check "backup: Vault field ${field} ${mode} names the secret" \
                grep -q "field=${field}" <<<"$out"
            _check "backup: Vault field ${field} ${mode} sends no Backup OK" _lacks "Backup OK" "$out"
        fi
        _check "backup: Vault field ${field} ${mode} leaves no new archive" test "$(_archives)" = 1
        _check "status: Vault field ${field} ${mode} is recorded as failed" \
            test "$(_status '.targets[0].success')" = false
        _check "status: Vault field ${field} ${mode} names the secret in its reason" \
            grep -q "field=${field}" <<<"$(_status '.targets[0].error')"
    done
done

# The JWT key is optional: an empty value is treated as absent, with a warning,
# not archived silently as if it were a real key.
if out="$(_backup -e VAULT_STUB_EMPTY=private_key)"; then
    _check "backup: an empty JWT key is reported, not archived silently" \
        grep -q "jwt private key not found" <<<"$out"
else
    _fail "backup: an empty optional JWT key failed the run"; _indent "$(tail -n 8 <<<"$out")"
fi

_report
