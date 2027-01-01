#!/usr/bin/env bash
# Smoke test: ProxySQL entrypoint loads Vault credentials and starts
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-proxysql"
_rm "$NAME"

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e VAULT_ADDR="${VAULT_ADDR_CONTAINER}" \
    -e VAULT_TOKEN="${VAULT_TOKEN}" \
    -e VAULT_CACERT=/dev/null \
    -e MARIADB_PRIMARY_HOST=127.0.0.1 \
    -e MARIADB_REPLICA_HOST=127.0.0.1 \
    "$(image proxysql)" >/dev/null

if _wait_running "$NAME" 30; then
    _pass "proxysql: container starts"
else
    _fail "proxysql: container did not reach running state"
fi

if _wait_healthy "$NAME" 60; then
    _pass "proxysql: healthcheck passes"
else
    _fail "proxysql: healthcheck did not pass within 60s (backends may be unreachable — expected in smoke test)"
fi

_rm "$NAME"
_report
