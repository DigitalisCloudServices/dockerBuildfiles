#!/usr/bin/env bash
# Smoke test: APISIX standalone starts, fails closed without secrets, and becomes healthy
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-apisix"
_rm "$NAME"

if docker run --rm "$(image apisix)" >/dev/null 2>&1; then
    _fail "apisix: started without required secrets (should fail closed)"
else
    _pass "apisix: refuses to start without required secrets"
fi

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e APISIX_VAULT_ENV="" \
    "$(image apisix)" >/dev/null

if _wait_running "$NAME" 30; then
    _pass "apisix: container starts"
else
    _fail "apisix: container did not reach running state"
fi

if _wait_healthy "$NAME" 60; then
    _pass "apisix: healthcheck passes"
else
    _fail "apisix: healthcheck did not pass within 60s"
fi

if [[ "$(docker exec "$NAME" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9180/apisix/admin/routes)" == "000" ]]; then
    _pass "apisix: Admin API not listening"
else
    _fail "apisix: Admin API is reachable"
fi

_waf_code() {
    docker exec "$NAME" curl -s -o /dev/null -w '%{http_code}' -H 'Host: smoke.example' "$@"
}

if [[ "$(_waf_code 'http://127.0.0.1:9080/wp-json/wp/v2/posts?per_page=10')" == "404" ]]; then
    _pass "apisix: WAF passes a benign request (no route → 404)"
else
    _fail "apisix: WAF did not pass a benign request"
fi

if [[ "$(_waf_code "http://127.0.0.1:9080/?id=1%27%20OR%20%271%27=%271")" == "403" ]]; then
    _pass "apisix: WAF blocks SQL injection (403)"
else
    _fail "apisix: WAF did not block SQL injection"
fi

_rm "$NAME"
_report
