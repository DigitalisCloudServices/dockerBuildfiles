#!/usr/bin/env bash
# Smoke test: Redis 8 starts, enforces ACL restrictions, and the healthcheck passes
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-redis8"
_rm "$NAME"

# The capabilities a hardened deployment gives redis: all dropped, then the three the entrypoint
# needs to hand the runtime directory to the redis user and drop to it.
docker run -d \
    --name "$NAME" \
    --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID \
    --security-opt no-new-privileges:true \
    --network "$SMOKE_NET" \
    -e REDIS_PASSWORD=smoke_redis8_password \
    -e REDIS_TLS=off \
    "$(image redis:8.12)" >/dev/null

if _wait_running "$NAME" 20; then
    _pass "redis8: container starts"
else
    _fail "redis8: container did not reach running state"
fi

if _wait_healthy "$NAME" 30; then
    _pass "redis8: healthcheck passes"
else
    _fail "redis8: healthcheck did not pass within 30s"
fi

_cli() { docker exec -u redis -e REDISCLI_AUTH=smoke_redis8_password "$NAME" redis-cli -s /tmp/redis/redis.sock "$@" 2>&1; }

if [[ "$(_cli CONFIG GET maxmemory)" == NOPERM* ]]; then
    _pass "redis8: CONFIG blocked by ACL"
else
    _fail "redis8: CONFIG not blocked"
fi

if [[ "$(_cli ACL SETUSER default +config)" == NOPERM* ]]; then
    _pass "redis8: ACL SETUSER blocked"
else
    _fail "redis8: ACL SETUSER not blocked"
fi

if docker exec "$NAME" ps -o args | grep -q smoke_redis8_password; then
    _fail "redis8: password visible in process list"
else
    _pass "redis8: password not in process list"
fi

docker restart "$NAME" >/dev/null
if _wait_healthy "$NAME" 30; then
    _pass "redis8: healthy again after a restart (runtime dir reclaimed)"
else
    _fail "redis8: not healthy after a restart: $(docker logs --tail 3 "$NAME" 2>&1)"
fi

_rm "$NAME"
_report
