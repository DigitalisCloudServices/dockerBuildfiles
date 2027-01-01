#!/bin/sh
# replica-supervisor.sh — single poll of SHOW SLAVE STATUS, invoked by a
# background loop in the replica entrypoint every MARIADB_REPLICA_WATCHDOG_INTERVAL
# seconds (default 30).
#
# Behaviour:
#   Slave_IO_Running != Yes OR Slave_SQL_Running != Yes:
#     - errno 1236 (Could not find first log file):
#         touch /var/lib/mysql/.reseed_requested and exit 0 — the entrypoint
#         on next container restart will honour the sentinel by wiping the
#         data dir and re-entering the cold-seed path.
#     - any other errno: restart only the thread that stopped. A stopped SQL
#         thread gets START SLAVE SQL_THREAD, which keeps the relay log. A
#         stopped IO thread gets STOP/START SLAVE IO_THREAD. Never a full
#         STOP SLAVE; START SLAVE: in GTID slave_pos mode that discards the
#         relay log and fetches the whole backlog from the primary again
#         (2026-10-07: about 312 GB a day of egress).
#         Attempts back off 30 s, doubling to a 3600 s cap. The state file
#         /var/lib/mysql/.watchdog_backoff holds "<delay_s> <next_epoch>
#         <sql_retries>" across polls; a poll never sleeps.
#     - SQL thread stopped on errno 1032, 1062 or 1452 after 3 SQL-thread
#         restarts: the replica's data has diverged from the primary and no
#         restart can fix it. Stop restarting and log an ERROR "re-seed
#         required" line every poll until an operator re-seeds.
#   Healthy: clear the state file (resets backoff and the latch).
#   Seconds_Behind_Master > MARIADB_REPLICA_LAG_ALERT_S (default 300):
#     log WARN, no corrective action.
#
# Exits 0 on success, 1 on unexpected failure. Never blocks longer than one
# poll interval — long-running actions live in the entrypoint's cold-seed path.

set -eu

_json() {
    # Print a single JSON log line: {"ts":"...","lvl":"...","msg":"...","...":"..."}
    _lvl="$1"; shift
    _msg="$1"; shift
    _extra=""
    while [ "$#" -ge 2 ]; do
        _extra="${_extra},\"$1\":\"$(printf '%s' "$2" | sed 's/"/\\"/g')\""
        shift 2
    done
    printf '{"ts":"%s","svc":"mariadb-replica-watchdog","lvl":"%s","msg":"%s"%s}\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${_lvl}" "${_msg}" "${_extra}"
}

_root_pass() {
    if [ -n "${MARIADB_ROOT_PASSWORD:-}" ]; then
        printf '%s' "${MARIADB_ROOT_PASSWORD}"
    elif [ -f /run/secrets/mariadb_root_password ]; then
        cat /run/secrets/mariadb_root_password
    else
        return 1
    fi
}

ROOT_PASS="$(_root_pass)" || { _json ERROR "no root password available"; exit 1; }
LAG_ALERT_S="${MARIADB_REPLICA_LAG_ALERT_S:-300}"
BACKOFF_FILE="/var/lib/mysql/.watchdog_backoff"
RESEED_FLAG="/var/lib/mysql/.reseed_requested"
# Local admin ops use the Unix socket. `root@127.0.0.1` does not exist in
# `mysql.user` — root is a socket-only grant. See entrypoint.sh for detail.
SOCK="${MARIADB_SOCK:-/run/mysqld/mysqld.sock}"
_root_sql() { MYSQL_PWD="${ROOT_PASS}" mariadb --socket="${SOCK}" -uroot "$@"; }

_status="$(_root_sql -e 'SHOW SLAVE STATUS\G' 2>/dev/null || true)"
if [ -z "${_status}" ]; then
    _json WARN "SHOW SLAVE STATUS returned nothing (replica not configured yet?)"
    exit 0
fi

_field() { printf '%s' "${_status}" | awk -F': ' -v k="$1" '$1 ~ k {print $2; exit}' | tr -d ' '; }

_io="$(_field 'Slave_IO_Running')"
_sql="$(_field 'Slave_SQL_Running')"
_io_errno="$(_field 'Last_IO_Errno')"
_sql_errno="$(_field 'Last_SQL_Errno')"
_lag="$(_field 'Seconds_Behind_Master')"

# ── Happy path ────────────────────────────────────────────────────────────────
if [ "${_io}" = "Yes" ] && [ "${_sql}" = "Yes" ]; then
    # Reset backoff on healthy state
    rm -f "${BACKOFF_FILE}"
    if [ "${_lag}" != "NULL" ] && [ "${_lag}" != "" ] && [ "${_lag}" -gt "${LAG_ALERT_S}" ] 2>/dev/null; then
        _json WARN "replica lag above threshold" "seconds_behind" "${_lag}" "threshold_s" "${LAG_ALERT_S}"
    else
        _json INFO "replica healthy" "seconds_behind" "${_lag:-null}"
    fi
    exit 0
fi

# ── Errno 1236 → wipe + reseed on next boot ──────────────────────────────────
# Fatal binlog gap. Restarting SLAVE won't help — the primary can no longer
# provide the binlog stream the replica needs. Only a fresh cold-seed recovers.
if [ "${_io_errno}" = "1236" ] || [ "${_sql_errno}" = "1236" ]; then
    _json ERROR "binlog gap detected (errno 1236) — requesting cold reseed on next start" \
        "io_running" "${_io}" "sql_running" "${_sql}"
    touch "${RESEED_FLAG}"
    # Also tell mariadbd to shut down cleanly so restart: unless-stopped kicks in.
    MYSQL_PWD="${ROOT_PASS}" mariadb-admin --socket="${SOCK}" -uroot shutdown 2>/dev/null || true
    exit 0
fi

# ── Any other error → restart the stopped thread, with backoff ─────────────
BACKOFF_MIN_S=30
BACKOFF_MAX_S=3600
SQL_RETRY_LIMIT=3
_now="$(date +%s)"
# A file from the previous image holds a bare delay; the missing fields read as 0.
_delay=0 _next_at=0 _sql_retries=0
[ -f "${BACKOFF_FILE}" ] && read -r _delay _next_at _sql_retries < "${BACKOFF_FILE}" || true
# The mysql user can write the file and this script runs as root: bash runs a command substitution
# inside a $((...)) operand, so anything but a plain number of at most 10 digits reads as 0.
_uint() {
    case "$1" in
        '' | *[!0-9]* | 0?* | ???????????*) echo 0 ;;
        *) echo "$1" ;;
    esac
}
_delay="$(_uint "${_delay}")" _next_at="$(_uint "${_next_at}")" _sql_retries="$(_uint "${_sql_retries}")"
[ "${_next_at}" -le $((_now + BACKOFF_MAX_S)) ] || _next_at=0

if [ "${_sql}" != "Yes" ] && [ "${_sql_retries}" -ge "${SQL_RETRY_LIMIT}" ]; then
    case "${_sql_errno}" in
        1032 | 1062 | 1452)
            _json ERROR "re-seed required — replica data has diverged from the primary; the watchdog has stopped restarting the SQL thread" \
                "sql_errno" "${_sql_errno}" "sql_retries" "${_sql_retries}"
            exit 0
            ;;
    esac
fi

if [ "${_now}" -lt "${_next_at}" ]; then
    _json WARN "replica unhealthy — waiting for backoff" \
        "io_running" "${_io}" "sql_running" "${_sql}" \
        "io_errno" "${_io_errno}" "sql_errno" "${_sql_errno}" \
        "retry_in_s" "$((_next_at - _now))"
    exit 0
fi

if [ "${_delay}" -eq 0 ]; then
    _delay="${BACKOFF_MIN_S}"
else
    _delay=$((_delay * 2))
    [ "${_delay}" -le "${BACKOFF_MAX_S}" ] || _delay="${BACKOFF_MAX_S}"
fi
_stmt=""
if [ "${_sql}" != "Yes" ]; then
    _sql_retries=$((_sql_retries + 1))
    _stmt="START SLAVE SQL_THREAD;"
fi
if [ "${_io}" != "Yes" ]; then
    _stmt="${_stmt}${_stmt:+ }STOP SLAVE IO_THREAD; START SLAVE IO_THREAD;"
fi
printf '%s %s %s' "${_delay}" "$((_now + _delay))" "${_sql_retries}" > "${BACKOFF_FILE}"

_json WARN "replica unhealthy — restarting stopped replication threads" \
    "io_running" "${_io}" "sql_running" "${_sql}" \
    "io_errno" "${_io_errno}" "sql_errno" "${_sql_errno}" \
    "backoff_s" "${_delay}" "sql_retries" "${_sql_retries}"

_root_sql -e "${_stmt}" 2>&1 | while read -r _l; do
    _json INFO "restart-output" "line" "${_l}"
done
