#!/usr/bin/env bash
# Regression tests for the replica watchdog's restart policy
# (2026-10-07).
#
# After a remote replica stopped on errno 1032 (a row the primary updated
# was missing on the replica), the watchdog ran `STOP SLAVE; START SLAVE` every
# 60 s for 24 hours. In GTID slave_pos mode restarting the IO thread discards
# the relay log and fetches the whole backlog again, so each attempt re-pulled
# about 230 MB from the primary (roughly 312 GB a day). A data-divergence error never
# clears on a restart, so the attempts could not succeed.
#
# Policy under test:
#   - a stopped SQL thread restarts only the SQL thread (relay log kept);
#   - a stopped IO thread restarts only the IO thread;
#   - attempts back off 30 s, doubling to a 3600 s cap, tracked in a state file
#     across polls (no sleep inside a poll);
#   - after 3 SQL-thread restarts on errno 1032, 1062 or 1452 the watchdog stops
#     restarting and logs an ERROR "re-seed required" line each poll;
#   - a healthy poll clears the state;
#   - errno 1236 still requests a cold re-seed (unchanged).
#
# Runs the real replica-supervisor.sh under `sh` with stub `mariadb`,
# `mariadb-admin`, `date` and `sleep`. No Docker, no database.
#
# Usage: ./tests/ci/test-replica-supervisor.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SUPERVISOR="${REPO_ROOT}/images/mariadb-replica/replica-supervisor.sh"

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

[[ -f "$SUPERVISOR" ]] || { echo "FATAL: missing $SUPERVISOR" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/data"
REAL_DATE="$(command -v date)"
export REAL_DATE

# The data directory is hard-coded in the image; point it at the test's.
sed "s#/var/lib/mysql#${TMP}/data#g" "$SUPERVISOR" > "$TMP/supervisor.sh"
STATE="$TMP/data/.watchdog_backoff"

# mariadb: answer SHOW SLAVE STATUS from the fixture, record anything else.
cat > "$TMP/bin/mariadb" <<'STUB'
#!/bin/sh
for _a; do _last="$_a"; done
case "$_last" in
    *'SHOW SLAVE STATUS'*) cat "$STUB_STATUS" ;;
    *) printf '%s\n' "$_last" >> "$STUB_SQL" ;;
esac
STUB
cat > "$TMP/bin/mariadb-admin" <<'STUB'
#!/bin/sh
printf 'mariadb-admin %s pwd=%s\n' "$*" "${MYSQL_PWD:-}" >> "$STUB_SQL"
STUB
# date: +%s answers the test clock; anything else is the real date.
cat > "$TMP/bin/date" <<'STUB'
#!/bin/sh
case "$*" in
    *%s*) cat "$STUB_NOW" ;;
    *) exec "$REAL_DATE" "$@" ;;
esac
STUB
cat > "$TMP/bin/sleep" <<'STUB'
#!/bin/sh
printf 'sleep %s\n' "$*" >> "$STUB_SLEEP"
STUB
chmod +x "$TMP/bin/"*

# status IO SQL IO_ERRNO SQL_ERRNO — write a SHOW SLAVE STATUS\G fixture in the
# server's own layout (right-aligned names, ": " separator).
status() {
    cat > "$TMP/status" <<EOF
*************************** 1. row ***************************
             Slave_IO_Running: $1
            Slave_SQL_Running: $2
        Seconds_Behind_Master: NULL
                Last_IO_Errno: $3
               Last_SQL_Errno: $4
      Slave_SQL_Running_State:
EOF
}

# poll NOW — run one watchdog poll at epoch NOW; SQL and log are fresh per poll.
poll() {
    printf '%s' "$1" > "$TMP/now"
    : > "$TMP/sql"
    STUB_STATUS="$TMP/status" STUB_SQL="$TMP/sql" STUB_NOW="$TMP/now" \
        STUB_SLEEP="$TMP/sleep" MARIADB_ROOT_PASSWORD=pw MARIADB_SOCK="$TMP/sock" \
        PATH="$TMP/bin:$PATH" "${SUPERVISOR_SH:-sh}" "$TMP/supervisor.sh" > "$TMP/out" 2>&1
    RC=$?
}

reset() { rm -f "$STATE" "$TMP/sleep" "$TMP/data/.reseed_requested"; }
sql() { tr '\n' ' ' < "$TMP/sql" | sed 's/ $//'; }
check() { if [[ "$2" == "$3" ]]; then _pass "$1"; else _fail "$1 (expected [$3], got [$2])"; fi; }
has() { if grep -q -- "$2" "$TMP/out"; then _pass "$1"; else _fail "$1 (log: $(head -c 300 "$TMP/out"))"; fi; }

echo "==============================="
echo "  replica watchdog restart policy"
echo "==============================="

# ── Healthy ──────────────────────────────────────────────────────────────────
reset
printf '120 9999 2' > "$STATE"
status Yes Yes 0 0
poll 1000
check "healthy: exits 0" "$RC" 0
check "healthy: no statement issued" "$(sql)" ""
check "healthy: backoff state cleared" "$([[ -e "$STATE" ]] && echo present || echo gone)" gone

# ── SQL thread stopped: restart only the SQL thread, immediately ─────────────
reset
status Yes No 0 1032
poll 1000
check "sql 1032 first poll: restarts only the SQL thread" "$(sql)" "START SLAVE SQL_THREAD;"
check "sql 1032 first poll: state is 30 s, next at now+30, 1 SQL retry" "$(cat "$STATE")" "30 1030 1"
has "sql 1032 first poll: log names backoff_s 30" '"backoff_s":"30"'
check "no poll ever sleeps" "$(cat "$TMP/sleep" 2>/dev/null)" ""

# ── Inside the backoff window: no restart ────────────────────────────────────
poll 1010
check "inside backoff: no statement issued" "$(sql)" ""
has "inside backoff: says when it retries" '"retry_in_s":"20"'
check "inside backoff: state unchanged" "$(cat "$STATE")" "30 1030 1"

# ── IO thread stopped: restart only the IO thread; doubling to a 3600 s cap ───
reset
status No Yes 2003 0
now=1000
seq=""
for _ in 1 2 3 4 5 6 7 8 9; do
    poll "$now"
    read -r _delay _next _retries < "$STATE"
    seq="${seq}${seq:+ }${_delay}"
    now="$_next"
done
check "io 2003: backoff doubles from 30 s to the 3600 s cap" "$seq" "30 60 120 240 480 960 1920 3600 3600"
check "io 2003: restarts only the IO thread" "$(sql)" "STOP SLAVE IO_THREAD; START SLAVE IO_THREAD;"
check "io 2003: SQL retry count untouched" "$_retries" 0

# ── Both threads stopped: both restarted in one call ─────────────────────────
reset
status No No 2003 1205
poll 1000
check "both stopped: restarts each thread" "$(sql)" "START SLAVE SQL_THREAD; STOP SLAVE IO_THREAD; START SLAVE IO_THREAD;"

# ── Latch: data-divergence errno after 3 SQL retries ─────────────────────────
for errno in 1032 1062 1452; do
    reset
    status Yes No 0 "$errno"
    now=1000
    restarts=0
    for _ in 1 2 3; do
        poll "$now"
        [[ "$(sql)" == "START SLAVE SQL_THREAD;" ]] && restarts=$((restarts+1))
        read -r _ now _ < "$STATE"
    done
    check "latch $errno: three SQL-thread restarts before latching" "$restarts" 3
    before="$(cat "$STATE")"
    poll "$now"
    check "latch $errno: fourth due poll issues no statement" "$(sql)" ""
    has "latch $errno: logs ERROR re-seed required" '"lvl":"ERROR","msg":"re-seed required'
    has "latch $errno: log names the errno" "\"sql_errno\":\"$errno\""
    check "latch $errno: state unchanged" "$(cat "$STATE")" "$before"
    poll $((now + 7200))
    check "latch $errno: stays latched later on" "$(sql)" ""
done

# MC/DC on the latch decision (SQL stopped AND retries >= 3 AND errno in set).
# Each case flips one condition from the latching case above.
reset
printf '30 1000 3' > "$STATE"
status Yes No 0 1205
poll 1000
check "mc/dc errno not in set (1205): restarts the SQL thread" "$(sql)" "START SLAVE SQL_THREAD;"
check "mc/dc errno not in set (1205): retries counted on" "$(cat "$STATE")" "60 1060 4"

reset
printf '30 1000 2' > "$STATE"
status Yes No 0 1032
poll 1000
check "mc/dc retries 2 < 3: restarts the SQL thread" "$(sql)" "START SLAVE SQL_THREAD;"

reset
printf '30 1000 3' > "$STATE"
status No Yes 2003 1032
poll 1000
check "mc/dc SQL thread running: restarts the IO thread, no latch" "$(sql)" "STOP SLAVE IO_THREAD; START SLAVE IO_THREAD;"

# MC/DC on the backoff decision (now < next attempt).
reset
printf '60 1060 1' > "$STATE"
status Yes No 0 1205
poll 1059
check "mc/dc one second before due: no statement" "$(sql)" ""
poll 1060
check "mc/dc exactly due: restarts" "$(sql)" "START SLAVE SQL_THREAD;"

# ── Healthy resets the latch ─────────────────────────────────────────────────
reset
printf '120 1000 3' > "$STATE"
status Yes Yes 0 0
poll 2000
status Yes No 0 1032
poll 2010
check "after healthy: next failure restarts at once" "$(sql)" "START SLAVE SQL_THREAD;"
check "after healthy: backoff starts again at 30 s" "$(cat "$STATE")" "30 2040 1"

# ── State written by the previous image (a bare number) ──────────────────────
reset
printf '30' > "$STATE"
status Yes No 0 1205
poll 1000
check "legacy state file: treated as due" "$(sql)" "START SLAVE SQL_THREAD;"
check "legacy state file: doubles from it" "$(cat "$STATE")" "60 1060 1"

# ── State file written by a compromised mysql user ───────────────────────────
# The watchdog runs as root and the mysql user can write the file. bash (the UBI image's sh) runs
# a command substitution found inside an arithmetic operand, so each field takes the payload in turn.
for _sh in sh bash dash; do
    command -v "$_sh" >/dev/null || continue
    SUPERVISOR_SH="$_sh"
    for field in 1 2 3; do
        reset
        rm -f "$TMP/pwned"
        evil="PATH[\$(touch\${IFS}$TMP/pwned)0]"
        case "$field" in
            1) printf '%s 0 0' "$evil" > "$STATE" ;;
            2) printf '30 %s 0' "$evil" > "$STATE" ;;
            3) printf '30 1000 %s' "$evil" > "$STATE" ;;
        esac
        status Yes No 0 1032
        poll 1000
        check "$_sh: payload in field $field does not run" "$([[ -e "$TMP/pwned" ]] && echo ran || echo no)" no
        check "$_sh: payload in field $field: still restarts" "$(sql)" "START SLAVE SQL_THREAD;"
    done
done
unset SUPERVISOR_SH
for bad in '-5 0 0' '08 0 0' '99999999999999999999 0 0' '30 9999999999 0' '0x1f 0 0'; do
    reset
    printf '%s' "$bad" > "$STATE"
    status Yes No 0 1032
    poll 1000
    check "bad state [$bad]: exits 0" "$RC" 0
    check "bad state [$bad]: still restarts" "$(sql)" "START SLAVE SQL_THREAD;"
done

# ── errno 1236: unchanged cold re-seed request ───────────────────────────────
reset
status No Yes 1236 0
poll 1000
check "1236: shuts mariadbd down, no thread restart" "$(sql)" "mariadb-admin --socket=$TMP/sock -uroot shutdown pwd=pw"
check "1236: re-seed sentinel written" "$([[ -e "$TMP/data/.reseed_requested" ]] && echo present || echo absent)" present

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
