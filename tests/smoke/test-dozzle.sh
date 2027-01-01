#!/usr/bin/env bash
# Smoke test: Dozzle starts with its login from Vault (secrets/app/dozzle, seeded by seed-vault.sh);
# without one it refuses to start (tests/ci/test-dozzle-entrypoint.bats).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-dozzle"
# The image refuses a password under 32 characters.
PW="$(openssl rand -hex 20)"
PROXY="smoke-dozzle-socket-proxy"
SOCKET_PROXY_IMAGE="${SOCKET_PROXY_IMAGE:-tecnativa/docker-socket-proxy:v0.5.0}"
_rm "$NAME"
_rm "$PROXY"

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    "$(image dozzle)" >/dev/null

if _wait_exit_ok "$NAME" 20; then
    _fail "dozzle: started without credentials outside dev (fail-open)"
elif [[ "$(docker inspect --format='{{.State.Status}}' "$NAME" 2>/dev/null)" == "exited" ]]; then
    _pass "dozzle: refuses to start without credentials (non-dev)"
else
    _fail "dozzle: still running without credentials outside dev (fail-open)"
fi
_rm "$NAME"

docker run -d \
    --name "$PROXY" \
    --network "$SMOKE_NET" \
    -e CONTAINERS=1 -e EVENTS=1 -e INFO=1 -e POST=0 \
    -v /var/run/docker.sock:/var/run/docker.sock:ro \
    "$SOCKET_PROXY_IMAGE" >/dev/null

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e VAULT_ADDR="${VAULT_ADDR_CONTAINER}" \
    -e VAULT_TOKEN="${VAULT_TOKEN}" \
    -e VAULT_CACERT=/dev/null \
    -e DOZZLE_USERNAME=admin \
    -e DOZZLE_PASSWORD="$PW" \
    -e DOCKER_HOST="tcp://${PROXY}:2375" \
    "$(image dozzle)" >/dev/null

if _wait_running "$NAME" 20; then
    _pass "dozzle: container starts"
else
    _fail "dozzle: container did not reach running state"
fi

CODE=""
for _ in $(seq 1 20); do
    CODE="$(docker exec "$NAME" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/ 2>/dev/null || true)"
    [[ "$CODE" =~ ^[1-5][0-9][0-9]$ ]] && break
    sleep 1
done
if [[ "$CODE" == "401" || "$CODE" == "302" || "$CODE" == "307" ]]; then
    _pass "dozzle: unauthenticated GET / is refused (${CODE})"
else
    _fail "dozzle: unauthenticated GET / returned '${CODE}' (expected 401/302/307)"
fi

LOGIN="$(docker exec "$NAME" curl -s -o /dev/null -w '%{http_code}' \
    -d "username=admin&password=${PW}" http://127.0.0.1:8080/api/token 2>/dev/null || true)"
if [[ "$LOGIN" == "200" ]]; then
    _pass "dozzle: login with configured credentials succeeds"
else
    _fail "dozzle: login with configured credentials returned '${LOGIN}'"
fi

_rm "$NAME"
_rm "$PROXY"
_report
