#!/usr/bin/env bash
# Regression test for the replica cold seed's GTID position
# (2026-10-07).
#
# The host backup script recorded a manifest GTID read from the live primary
# after the dump finished (2026-10-07). The prod archive
# app-backup-20261006-080307 carries 0-1-590206 in manifest.json while its dump
# says `-- SET GLOBAL gtid_slave_pos='0-1-590184';`. seed-restore.sh applied the
# manifest value, so the seeded replica skipped the 22 transactions committed
# during the dump and stopped on errno 1032. Archives made before that fix
# keep that wrong manifest value, so the seed must take the dump's own position.
#
# Runs the real seed-restore.sh with stub binaries: the archive decryption stub
# passes the (unencrypted) test archive through, and the MariaDB stubs record
# the SQL they are given. Real tar, jq and sha256sum. No Docker, no database.
#
# Usage: ./tests/ci/test-seed-restore-gtid.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SEED_RESTORE="${REPO_ROOT}/images/mariadb-replica/seed-restore.sh"

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

[[ -f "$SEED_RESTORE" ]] || { echo "FATAL: missing $SEED_RESTORE" >&2; exit 1; }
for t in tar jq sha256sum gzip; do
    command -v "$t" >/dev/null || { echo "FATAL: $t not installed" >&2; exit 1; }
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

# Decryption is not under test: pass the -in file through unchanged.
cat > "$TMP/bin/openssl" <<'STUB'
#!/bin/sh
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-in" ]; then cat "$2"; exit; fi
    shift
done
exit 1
STUB
# MariaDB: install-db creates the system schema directory, the init server and
# ping succeed, and the client records every -e statement (and drains the dump
# on stdin). chown is a no-op: the test does not run as root.
cat > "$TMP/bin/mariadb" <<'STUB'
#!/bin/sh
_e="" _prev=""
for _a; do
    [ "$_prev" = "-e" ] && _e="$_a"
    _prev="$_a"
done
if [ -n "$_e" ]; then printf '%s\n' "$_e" >> "$STUB_SQL"; else cat > /dev/null; fi
STUB
cat > "$TMP/bin/mariadb-install-db" <<'STUB'
#!/bin/sh
for _a; do case "$_a" in --datadir=*) mkdir -p "${_a#--datadir=}/mysql" ;; esac; done
STUB
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/mariadbd"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/mariadb-admin"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/chown"
chmod +x "$TMP/bin/"*

# archive DUMP_GTID MANIFEST_GTID — build a backup archive whose dump header
# carries DUMP_GTID (none when empty) and whose manifest records MANIFEST_GTID,
# in the layout the host backup script writes.
archive() {
    local root="$TMP/build/app-backup-20261006-080307"
    rm -rf "$TMP/build" && mkdir -p "$root/db"
    {
        echo "-- MariaDB dump"
        echo "-- CHANGE MASTER TO MASTER_LOG_FILE='mariadb-bin.000064', MASTER_LOG_POS=8091;"
        [[ -n "$1" ]] && echo "-- SET GLOBAL gtid_slave_pos='$1';"
        echo "CREATE DATABASE IF NOT EXISTS app;"
    } | gzip > "$root/db/app.sql.gz"
    local sum
    sum="$(sha256sum "$root/db/app.sql.gz" | awk '{print $1}')"
    cat > "$root/manifest.json" <<EOF
{"db": {"gtid_binlog_pos": "$2", "mariadb_version": "11.4.2-MariaDB"},
 "files": {"db/app.sql.gz": {"sha256": "$sum"}}}
EOF
    tar -czf "$TMP/archive.tar.gz.enc" -C "$TMP/build" app-backup-20261006-080307
}

seed() {
    rm -rf "$TMP/data" && : > "$TMP/sql"
    STUB_SQL="$TMP/sql" PATH="$TMP/bin:$PATH" \
        MARIADB_REPLICA_SEED_ARCHIVE="$TMP/archive.tar.gz.enc" BACKUP_PASSPHRASE=pw \
        MARIADB_DATADIR="$TMP/data" MARIADB_ROOT_PASSWORD=rootpw \
        bash "$SEED_RESTORE" > "$TMP/out" 2>&1 < /dev/null
    RC=$?
}

applied() { grep -o "gtid_slave_pos = '[^']*'" "$TMP/sql" | tr '\n' ' ' | sed 's/ $//'; }
check() { if [[ "$2" == "$3" ]]; then _pass "$1"; else _fail "$1 (expected [$3], got [$2]; log: $(tail -c 300 "$TMP/out"))"; fi; }

echo "==============================="
echo "  seed-restore GTID position"
echo "==============================="

archive 0-1-590184 0-1-590206
seed
check "prod archive shape: seed completes" "$RC" 0
check "prod archive shape: applies the dump's position, not the manifest's" "$(applied)" "gtid_slave_pos = '0-1-590184'"
if grep -q "0-1-590206" "$TMP/out" && grep -q "WARNING" "$TMP/out"; then
    _pass "prod archive shape: warns that the manifest disagrees"
else
    _fail "prod archive shape: no warning naming the manifest value ($(grep -m1 GTID "$TMP/out"))"
fi

archive 0-1-590184,1-2-77 0-1-590184,1-2-77
seed
check "agreeing archive: applies the multi-domain position whole" "$(applied)" "gtid_slave_pos = '0-1-590184,1-2-77'"
check "agreeing archive: no warning" "$(grep -c WARNING "$TMP/out")" 0

archive "" 0-1-590184
seed
check "dump without a position: falls back to the manifest" "$(applied)" "gtid_slave_pos = '0-1-590184'"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
