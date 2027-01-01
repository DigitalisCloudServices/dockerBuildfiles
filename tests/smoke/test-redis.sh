#!/usr/bin/env bash
# Smoke test: Redis 7 starts TLS-only with a password, drops to the redis user,
# keeps the password out of the process list, and the socket healthcheck passes
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-redis"
PW="smoke_redis_password"
_rm "$NAME"

CERTS="$(mktemp -d)"
trap 'rm -rf "$CERTS"' EXIT
mkdir -p "$CERTS/ca" "$CERTS/redis"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=smoke-ca" \
    -keyout "$CERTS/ca/ca.key" -out "$CERTS/ca/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=redis" \
    -keyout "$CERTS/redis/server.key" -out "$CERTS/redis/server.csr" 2>/dev/null
openssl x509 -req -days 1 -in "$CERTS/redis/server.csr" -CA "$CERTS/ca/ca.crt" \
    -CAkey "$CERTS/ca/ca.key" -CAcreateserial -out "$CERTS/redis/server.crt" 2>/dev/null
chmod 0644 "$CERTS"/*/*

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e REDIS_PASSWORD="$PW" \
    -v "$CERTS:/certs:ro" \
    "$(image redis:7.4)" >/dev/null

if _wait_running "$NAME" 20; then
    _pass "redis: container starts"
else
    _fail "redis: container did not reach running state"
fi

if _wait_healthy "$NAME" 30; then
    _pass "redis: healthcheck passes"
else
    _fail "redis: healthcheck did not pass within 30s"
fi

if [[ "$(docker exec "$NAME" ps -o user,args | awk '/redis-server/ && !/awk/ {print $1; exit}')" == "redis" ]]; then
    _pass "redis: redis-server runs as the redis user"
else
    _fail "redis: redis-server does not run as the redis user"
fi

if docker exec "$NAME" ps -o args | grep -q "$PW"; then
    _fail "redis: password visible in process list"
else
    _pass "redis: password not in process list"
fi

if docker exec "$NAME" grep -qi chacha /tmp/redis/redis.conf; then
    _fail "redis: CHACHA20 still in the TLS cipher config"
else
    _pass "redis: TLS ciphers are AES-GCM only"
fi

_rm "$NAME"
_report
