#!/usr/bin/env bash
# Regression test for ProxySQL query routing (2026-11-02).
#
# Rule 1 was "^SELECT .* FOR UPDATE" without dot-all, so the multi-line locking
# reads SQLAlchemy emits fell to rule 2 and ran on the read-only replica
# (MariaDB 1290). Rules now live in images/proxysql/query_rules.cnf, pulled in
# with @include; a bind mount over that path replaces them.
#
# Runs the built image with no backends. ProxySQL authenticates the client and
# applies the query rules before it needs a backend, so the per-rule hit
# counters in stats_mysql_query_rules show where each statement would go.
#
# Usage: IMAGE=proxysql:test ./tests/ci/test-proxysql-query-rules.sh
#        (without IMAGE the image is built from images/proxysql)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
IMAGE="${IMAGE:-}"
DOCKER="${DOCKER:-docker}"
NAME="ci-proxysql-rules-$$"
PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

TMP="$(mktemp -d)"
cleanup() { "$DOCKER" rm -fv "$NAME" "$NAME-ovr" "$NAME-missing" >/dev/null 2>&1; rm -rf "$TMP"; }
trap cleanup EXIT

if [[ -z "$IMAGE" ]]; then
    IMAGE="ci-proxysql-rules:local"
    "$DOCKER" build -q -t "$IMAGE" "$REPO_ROOT/images/proxysql" >/dev/null || { echo "FATAL: build failed" >&2; exit 1; }
fi

run_proxysql() {
    local name=$1; shift
    "$DOCKER" run -d --name "$name" \
        -e PROXYSQL_ADMIN_PASSWORD=ci-admin-pass \
        -e PROXYSQL_MONITOR_PASSWORD=ci-monitor-pass \
        -e MARIADB_PASSWORD=ci-app-pass \
        -e PROXYSQL_FRONTEND_REQUIRE_TLS=0 \
        -e PROXYSQL_PRIMARY_HOST=192.0.2.10 \
        -e PROXYSQL_REPLICA_HOST=192.0.2.20 \
        "$@" "$IMAGE" >/dev/null
}

admin() {
    "$DOCKER" exec -i "$1" sh -c 'MYSQL_PWD=ci-admin-pass mysql -h 127.0.0.1 -P 6032 -u proxyadmin -N -B' 2>/dev/null
}

wait_admin() {

    for _ in $(seq 1 30); do
        [[ "$(echo 'SELECT 1' | admin "$1")" == "1" ]] && return 0
        sleep 1
    done
    return 1
}

hits() { echo "SELECT rule_id, hits FROM stats_mysql_query_rules ORDER BY rule_id" | admin "$NAME" | tr '\t\n' ': '; }

# Sends one statement through the client port; the backend is unreachable, so
# the statement itself fails. Prints which rule took it: 1, 2 or "default".
route() {
    local before after
    before="$(hits)"
    printf '%s' "$1" | "$DOCKER" exec -i "$NAME" sh -c \
        'MYSQL_PWD=ci-app-pass mysql --comments -h 127.0.0.1 -P 6033 -u app app' >/dev/null 2>&1
    after="$(hits)"
    if [[ "$before" == "$after" ]]; then echo default; return; fi
    local r
    for r in 1 2; do
        [[ "$before" =~ (^| )$r:([0-9]+) ]] && local b=${BASH_REMATCH[2]}
        [[ "$after" =~ (^| )$r:([0-9]+) ]] && local a=${BASH_REMATCH[2]}
        [[ "${a:-0}" != "${b:-0}" ]] && { echo "$r"; return; }
    done
    echo unknown
}

expect() {
    local want=$1 label=$2 sql=$3 got
    got="$(route "$sql")"
    if [[ "$got" == "$want" ]]; then _pass "$label -> rule $want"; else _fail "$label: expected rule $want, got $got"; fi
}

NL=$'\n'
C=" /*db_driver='aiomysql',traceparent='00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01'*/"

echo "Image default rules"
run_proxysql "$NAME"
wait_admin "$NAME" || { _fail "admin interface did not come up"; "$DOCKER" logs "$NAME" 2>&1 | tail -20; exit 1; }
admin "$NAME" <<'SQL'
SET mysql-connect_timeout_server_max=1000;
SET mysql-connect_retries_on_failure=0;
LOAD MYSQL VARIABLES TO RUNTIME;
SQL

if grep -q "query rules sha256=$(sha256sum < "$REPO_ROOT/images/proxysql/query_rules.cnf" | cut -d' ' -f1) path=/etc/proxysql/conf.d/query_rules.cnf" <<<"$("$DOCKER" logs "$NAME" 2>&1)"; then
    _pass "entrypoint logs the sha256 of the image default rules"
else
    _fail "entrypoint sha256 log line missing or wrong"
fi
if [[ "$(echo 'SELECT comment FROM runtime_mysql_query_rules WHERE rule_id=1' | admin "$NAME")" == "locking reads to primary (image default v2)" ]]; then
    _pass "runtime rule 1 comes from the image default file"
else
    _fail "runtime rule 1 comment is not the image default"
fi

expect 1 "one-line FOR UPDATE" "SELECT a FROM t FOR UPDATE"
expect 1 "multi-line FOR UPDATE (the incident)" "SELECT t.a ${NL}FROM t ${NL}WHERE t.id = 1 FOR UPDATE"
expect 1 "multi-line FOR UPDATE with sqlcommenter" "SELECT t.a ${NL}FROM t ${NL}WHERE t.id = 1 FOR UPDATE${C}"
expect 1 "lower case" "select t.a ${NL}from t for update"
expect 1 "FOR UPDATE NOWAIT" "SELECT t.a ${NL}FROM t FOR UPDATE NOWAIT"
expect 1 "FOR UPDATE SKIP LOCKED" "SELECT t.a ${NL}FROM t FOR UPDATE SKIP LOCKED"
expect 1 "LOCK IN SHARE MODE" "SELECT t.a ${NL}FROM t ${NL}WHERE t.id = 1 LOCK IN SHARE MODE"
expect 1 "FOR SHARE" "SELECT t.a ${NL}FROM t FOR SHARE"
expect 1 "mixed whitespace between keywords" "SELECT t.a ${NL}FROM t FOR"$'\t\r\n'"UPDATE"
expect 1 "subselect" "SELECT t.a ${NL}FROM t ${NL}WHERE t.id IN (SELECT u.id ${NL}FROM u) FOR UPDATE"
expect 2 "plain one-line read" "SELECT a FROM t"
expect 2 "plain multi-line read" "SELECT t.a ${NL}FROM t ${NL}WHERE t.id = 1"
expect 2 "plain multi-line read with sqlcommenter" "SELECT t.a ${NL}FROM t ${NL}WHERE t.id = 1${C}"
expect 2 "identifiers containing update/share" "SELECT t.last_update, t.for_update_flag ${NL}FROM t"
expect 2 "share_mode / lock_in identifiers" "SELECT s.update_count ${NL}FROM share_mode AS s JOIN lock_in AS l ON l.id = s.id"
expect default "INSERT" "INSERT INTO t (a) VALUES (1)"
expect default "UPDATE" "UPDATE t SET a=1 ${NL}WHERE t.id = 1"
expect default "DELETE" "DELETE FROM t ${NL}WHERE t.id = 1"

echo "Override file"
cat > "$TMP/override.cnf" <<'EOF'
mysql_query_rules=
(
    {
        rule_id=1
        active=1
        match_pattern="^SELECT "
        destination_hostgroup=10
        apply=1
        comment="ci override"
    }
)
EOF
chmod 0644 "$TMP/override.cnf"
run_proxysql "$NAME-ovr" -v "$TMP/override.cnf:/etc/proxysql/conf.d/query_rules.cnf:ro"
if wait_admin "$NAME-ovr" && [[ "$(echo 'SELECT COUNT(*), MAX(comment) FROM runtime_mysql_query_rules' | admin "$NAME-ovr")" == $'1\tci override' ]]; then
    _pass "a mounted override replaces the whole rule list"
else
    _fail "override not authoritative"
fi

echo "Missing rules file"
mkdir "$TMP/empty"
run_proxysql "$NAME-missing" -v "$TMP/empty:/etc/proxysql/conf.d:ro"
sleep 3
if [[ "$("$DOCKER" inspect -f '{{.State.Running}}' "$NAME-missing")" == "false" ]] \
    && grep -q "query rules file missing or unreadable" <<<"$("$DOCKER" logs "$NAME-missing" 2>&1)"; then
    _pass "missing rules file stops the container with a clear error"
else
    _fail "missing rules file did not fail closed"
fi

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
