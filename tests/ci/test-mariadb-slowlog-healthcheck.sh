#!/usr/bin/env bash
# Regression tests for the MariaDB images: slow-log threshold templating and the
# replica healthcheck cnf. No Docker, no network, no MariaDB: envsubst renders the real cnf
# templates.
#
# Covers:
#   - both cnf templates size the MyISAM key buffer and Aria page cache down
#   - shared/long-query-time.sh validation (unset / bad / zero / valid)
#   - both cnf templates render long_query_time (default and override) and log_slow_verbosity,
#     using the envsubst allowlist read from the real entrypoint
#   - both entrypoints source the validator, and the replica still writes its healthcheck cnf
#     (the compose healthcheck command itself is pinned where it is deployed,
#     app/api/tests/unit/test_infra_compose_mariadb_healthcheck.py), and names the socket
#
# Usage: ./tests/ci/test-mariadb-slowlog-healthcheck.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
IMG="${REPO_ROOT}/images"
LQT="${IMG}/shared/long-query-time.sh"

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
_check() { # description, command...
    local d="$1"; shift
    if "$@"; then _pass "$d"; else _fail "$d"; fi
}

for f in "$LQT" "${IMG}/mariadb-primary/mariadb-primary.cnf" "${IMG}/mariadb-replica/mariadb-replica.cnf"; do
    [[ -f "$f" ]] || { echo "FATAL: missing $f" >&2; exit 1; }
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "== long_query_time validation"
_lqt() { # prints the value normalise_long_query_time settles on; $1 unset => variable unset
    if [[ $# -eq 0 ]]; then
        env -u MARIADB_LONG_QUERY_TIME sh -c ". '$LQT'; normalise_long_query_time 2>/dev/null; echo \"\$MARIADB_LONG_QUERY_TIME\""
    else
        MARIADB_LONG_QUERY_TIME="$1" sh -c ". '$LQT'; normalise_long_query_time 2>/dev/null; echo \"\$MARIADB_LONG_QUERY_TIME\""
    fi
}
_check "unset falls back to 0.5" test "$(_lqt)" = "0.5"
_check "empty falls back to 0.5" test "$(_lqt '')" = "0.5"
_check "0.5 kept" test "$(_lqt 0.5)" = "0.5"
_check "integer kept" test "$(_lqt 2)" = "2"
_check ".25 kept" test "$(_lqt .25)" = ".25"
_check "zero rejected" test "$(_lqt 0)" = "0.5"
_check "0.0 rejected" test "$(_lqt 0.0)" = "0.5"
_check "negative rejected" test "$(_lqt -1)" = "0.5"
_check "text rejected" test "$(_lqt abc)" = "0.5"
_check "two dots rejected" test "$(_lqt 1.2.3)" = "0.5"
_check "lone dot rejected" test "$(_lqt .)" = "0.5"
_check "fallback warns on stderr" test -n "$(MARIADB_LONG_QUERY_TIME=abc sh -c ". '$LQT'; normalise_long_query_time" 2>&1 >/dev/null)"
_check "valid value does not warn" test -z "$(MARIADB_LONG_QUERY_TIME=1 sh -c ". '$LQT'; normalise_long_query_time" 2>&1 >/dev/null)"

echo "== cnf templates render the slow-log settings"
_allowlist() { # the envsubst variable list of the real entrypoint
    grep -o "envsubst '[^']*'" "$1" | head -1 | sed "s/envsubst '//; s/'\$//"
}
_render() { # entrypoint, template, value-or-empty => rendered cnf on stdout
    local ep="$1" tpl="$2" val="$3" allow
    allow="$(_allowlist "$ep")"
    MARIADB_MAX_CONNECTIONS=100 MARIADB_PERFORMANCE_SCHEMA=OFF MARIADB_EXPIRE_LOGS_DAYS=1 \
        MARIADB_MAX_BINLOG_SIZE=256M MARIADB_LONG_QUERY_TIME="$val" envsubst "$allow" < "$tpl"
}
for role in primary replica; do
    ep="${IMG}/mariadb-${role}/entrypoint.sh"
    tpl="${IMG}/mariadb-${role}/mariadb-${role}.cnf"
    _check "${role}: entrypoint allowlist contains MARIADB_LONG_QUERY_TIME" \
        bash -c "grep -o \"envsubst '[^']*'\" '$ep' | grep -q 'MARIADB_LONG_QUERY_TIME'"
    default="$(MARIADB_LONG_QUERY_TIME=$(sh -c ". '$LQT'; unset MARIADB_LONG_QUERY_TIME; normalise_long_query_time 2>/dev/null; echo \$MARIADB_LONG_QUERY_TIME"); _render "$ep" "$tpl" "$MARIADB_LONG_QUERY_TIME")"
    _check "${role}: default renders long_query_time = 0.5" grep -Eq '^long_query_time +\= 0\.5$' <<<"$default"
    override="$(_render "$ep" "$tpl" 1.25)"
    _check "${role}: override renders long_query_time = 1.25" grep -Eq '^long_query_time +\= 1\.25$' <<<"$override"
    _check "${role}: log_slow_verbosity = query_plan,explain" grep -Eq '^log_slow_verbosity +\= query_plan,explain$' <<<"$default"
    _check "${role}: slow_query_log is ON with a file on the data volume" \
        bash -c "grep -Eq '^slow_query_log +\= ON' <<<\"\$1\" && grep -Eq '^slow_query_log_file +\= /var/lib/mysql/' <<<\"\$1\"" _ "$default"
    # shellcheck disable=SC2016 # the single-quoted bash -c body is meant to expand in the child
    _check "${role}: no unresolved \${...} placeholders remain" bash -c '! grep -q "\${" <<<"$1"' _ "$default"
    _check "${role}: key_buffer_size = 8M (no MyISAM tables)" grep -Eq '^key_buffer_size +\= 8M$' <<<"$default"
    _check "${role}: aria_pagecache_buffer_size = 32M (internal temp tables only)" \
        grep -Eq '^aria_pagecache_buffer_size +\= 32M$' <<<"$default"
    _check "${role}: slow-log comment no longer claims stderr" bash -c "! grep -qi 'logged to stderr' '$tpl'"
    _check "${role}: entrypoint sources and calls the validator before envsubst" \
        bash -c "grep -q 'long-query-time.sh' '$ep' && awk '/^normalise_long_query_time/{n=NR} /envsubst/{e=NR} END{exit !(n && e && n<e)}' '$ep'"
    _check "${role}: Dockerfile ships the validator and a 0.5 default" \
        bash -c "grep -q 'shared/long-query-time.sh' '${IMG}/mariadb-${role}/Dockerfile' && grep -q 'MARIADB_LONG_QUERY_TIME=0.5' '${IMG}/mariadb-${role}/Dockerfile'"
done
_check "replica: entrypoint writes the healthcheck cnf on every boot" \
    grep -q '/var/lib/mysql/.my-healthcheck.cnf' "${IMG}/mariadb-replica/entrypoint.sh"
# healthcheck.sh reads only this file, and the UBI 10 client's built-in socket is
# /var/lib/mysql/mysql.sock, so every healthcheck cnf the replica writes names the socket.
_check "replica: every healthcheck cnf it writes names the server socket" \
    bash -c "[ \"\$(grep -c '^socket=\${SOCK}\$' '${IMG}/mariadb-replica/entrypoint.sh')\" = \"\$(grep -c 'cat > /var/lib/mysql/.my-healthcheck.cnf' '${IMG}/mariadb-replica/entrypoint.sh')\" ]"

echo
echo "passed: ${PASS}, failed: ${FAIL}"
[[ $FAIL -eq 0 ]]
