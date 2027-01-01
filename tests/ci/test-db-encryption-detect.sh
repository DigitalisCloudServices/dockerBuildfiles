#!/usr/bin/env bash
# Unit test for images/shared/db-encryption.sh: offline detection of encrypted data
# and the MARIADB_ENCRYPTION decision. Synthetic data-dir files carry the byte
# patterns measured on MariaDB 11.8.10 and 12.3.4. No Docker, no database.
#
# Usage: ./tests/ci/test-db-encryption-detect.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${SCRIPT_DIR}/../../images/shared/db-encryption.sh"

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

page() { head -c "$1" /dev/zero; }
plain_dir() {
    rm -rf "$TMP/d" && mkdir -p "$TMP/d/app"
    { printf 'Phys'; page 4092; } > "$TMP/d/ib_logfile0"
    page 65536 > "$TMP/d/ibdata1"
    page 65536 > "$TMP/d/undo001"
    page 65536 > "$TMP/d/app/t1.ibd"
    { printf '\376bin'; printf '\0\0\0\0\017\001\0\0\0\020\0\0\0'; page 3; printf '\0\0\0\0\243'; page 20; } > "$TMP/d/mariadb-bin.000001"
}

detect() { (sh -c ". '$LIB'; dbenc_detect '$TMP/d' && echo \"yes \${DBENC_EVIDENCE}\" || echo no") 2>/dev/null; }
decide() { local o; o="$(MARIADB_ENCRYPTION="$1" sh -c ". '$LIB'; dbenc_decide '$TMP/d' && echo \"\${DBENC_EFFECTIVE}\"" 2>"$TMP/err")"; echo "${o:+${o} }rc=$?"; }
# shellcheck disable=SC2053
check() { if [[ "$2" == $3 ]]; then _pass "$1"; else _fail "$1 (got [$2], want [$3])"; fi; }

echo "== detection"
plain_dir
check "plain data dir is not encrypted" "$(detect)" "no"

plain_dir; { printf '\360\237\227\235'; page 4092; } > "$TMP/d/ib_logfile0"
check "encrypted redo header (11.8/12.3 format)" "$(detect)" "yes encrypted redo log*"

plain_dir; { printf '\200\0\0\147'; page 4092; } > "$TMP/d/ib_logfile0"
check "encrypted redo header (pre-10.8 format bit)" "$(detect)" "yes encrypted redo log*"

plain_dir; { page 1000; printf 's\016\014REt\001'; page 2000; } > "$TMP/d/undo001"
check "encrypted undo tablespace page 0" "$(detect)" "yes encrypted tablespace*undo001"

plain_dir; { page 1000; printf 's\016\014REt\001'; page 2000; } > "$TMP/d/app/t1.ibd"
check "encrypted .ibd page 0" "$(detect)" "yes encrypted tablespace*t1.ibd"

plain_dir; { page 1000; printf 's\016\014REt\000'; page 2000; } > "$TMP/d/app/t1.ibd"
check "crypt data with scheme 0 (unencrypted) is not encrypted" "$(detect)" "no"

plain_dir; { printf '\376bin'; printf '\0\0\0\0\017\001\0\0\0\020\0\0\0'; page 3; printf '\0\0\0\0\244'; page 20; } > "$TMP/d/mariadb-bin.000001"
check "binlog START_ENCRYPTION event" "$(detect)" "yes encrypted binary log*"

plain_dir; printf 'state=on\n' > "$TMP/d/.encryption-state"
check "state marker" "$(detect)" "yes marker*"

plain_dir; printf 'abc\n' > "$TMP/d/.innodb_encryption_key"
check "persisted standalone key" "$(detect)" "yes persisted standalone key*"

echo "== decision"
plain_dir
check "unset + plain => off" "$(decide '')" "off rc=0"
check "auto + plain => off" "$(decide auto)" "off rc=0"
check "off + plain => off" "$(decide off)" "off rc=0"
check "on + plain => on" "$(decide on)" "on rc=0"
check "ON (case) + plain => on" "$(decide ON)" "on rc=0"
check "invalid value => error" "$(decide yes)" "rc=1"
plain_dir; printf 'state=on\n' > "$TMP/d/.encryption-state"
check "unset + encrypted => on" "$(decide '')" "on rc=0"
out="$(decide off)"
check "off + encrypted => on" "${out}" "on rc=0"
if grep -q 'WARNING: MARIADB_ENCRYPTION=off' "$TMP/err"; then _pass "off + encrypted logs a WARNING"; else _fail "off + encrypted logs a WARNING"; fi

echo "== key file validation"
kv() { printf "$1" > "$TMP/k"; (sh -c ". '$LIB'; dbenc_validate_keyfile '$TMP/k'" 2>/dev/null); echo "rc=$?"; }
check "valid 256-bit key" "$(kv "1;$(printf '%064d' 7)\n")" "rc=0"
check "empty key" "$(kv '')" "rc=1"
check "hex without id" "$(kv "$(printf '%064d' 7)\n")" "rc=1"
check "short hex" "$(kv '1;abcd\n')" "rc=1"
check "no key id 1" "$(kv "2;$(printf '%064d' 7)\n")" "rc=1"

echo "== marker"
plain_dir
(sh -c ". '$LIB'; dbenc_write_marker '$TMP/d'" 2>/dev/null)
check "marker written with state=on" "$(head -1 "$TMP/d/.encryption-state")" "state=on"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
