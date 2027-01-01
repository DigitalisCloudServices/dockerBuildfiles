#!/usr/bin/env bash
# Smoke test: OpenBao container starts (dev mode) and becomes healthy
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-openbao-svc"
_rm "$NAME"

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e BAO_DEV_ROOT_TOKEN_ID=test-token \
    -e BAO_DEV_LISTEN_ADDRESS=0.0.0.0:8200 \
    -e BAO_ADDR=http://127.0.0.1:8200 \
    -e BAO_HEALTH_ADDR=http://127.0.0.1:8200 \
    "$(image openbao)" server -dev >/dev/null

if _wait_running "$NAME" 20; then
    _pass "openbao: container starts"
else
    _fail "openbao: container did not reach running state"
fi

if _wait_healthy "$NAME" 60; then
    _pass "openbao: healthcheck passes"
else
    _fail "openbao: healthcheck did not pass within 60s"
fi

if docker exec -e BAO_TOKEN=test-token "$NAME" bao kv put secret/smoke ok=1 >/dev/null 2>&1; then
    _pass "openbao: KV v2 write succeeds"
else
    _fail "openbao: KV v2 write failed"
fi

_rm "$NAME"
_report
