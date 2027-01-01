#!/usr/bin/env bash
# Smoke test: MariaDB 12 primary fetches secrets from Vault and initialises
# Note: first boot takes ~30-60s for InnoDB to initialise
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME_PRIMARY="smoke-mariadb12-primary"
NAME_REPLICA="smoke-mariadb12-replica"
_rm "$NAME_PRIMARY"
_rm "$NAME_REPLICA"

CERTS="$(mktemp -d)"
trap 'rm -rf "$CERTS"' EXIT
mkdir -p "$CERTS/ca" "$CERTS/mariadb"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=smoke-ca" \
    -keyout "$CERTS/ca/ca.key" -out "$CERTS/ca/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=mariadb" \
    -keyout "$CERTS/mariadb/server.key" -out "$CERTS/mariadb/server.csr" 2>/dev/null
openssl x509 -req -days 1 -in "$CERTS/mariadb/server.csr" -CA "$CERTS/ca/ca.crt" \
    -CAkey "$CERTS/ca/ca.key" -CAcreateserial -out "$CERTS/mariadb/server.crt" 2>/dev/null
chmod 0644 "$CERTS"/*/*

docker run -d \
    --name "$NAME_PRIMARY" \
    --network "$SMOKE_NET" \
    -e VAULT_ADDR="${VAULT_ADDR_CONTAINER}" \
    -e VAULT_TOKEN="${VAULT_TOKEN}" \
    -e VAULT_CACERT=/dev/null \
    -v "$CERTS:/certs:ro" \
    -e VAULT_MOUNT_CONFIG=config \
    -e VAULT_MOUNT_SECRETS=secrets \
    -e VAULT_MOUNT_CRYPTO=crypto \
    -e MARIADB_ENCRYPTION=on \
    "$(image mariadb-primary:12.3)" >/dev/null

if _wait_running "$NAME_PRIMARY" 30; then
    _pass "mariadb12-primary: container starts"
else
    _fail "mariadb12-primary: container did not reach running state"
    _rm "$NAME_PRIMARY"
    _report
    exit 0
fi

if _wait_healthy "$NAME_PRIMARY" 120; then
    _pass "mariadb12-primary: healthcheck passes (InnoDB initialised)"
else
    _fail "mariadb12-primary: healthcheck did not pass within 120s"
fi

if docker logs "$NAME_PRIMARY" 2>&1 | grep 'Encryption at rest: ON' >/dev/null \
   && docker exec "$NAME_PRIMARY" sh -c 'od -An -tu1 -N1 /var/lib/mysql/ib_logfile0' | awk '{ exit !($1 >= 128) }' \
   && docker exec "$NAME_PRIMARY" grep -q '^state=on$' /var/lib/mysql/.encryption-state; then
    _pass "mariadb12-primary: MARIADB_ENCRYPTION=on encrypts the redo log and writes the state marker"
else
    _fail "mariadb12-primary: encryption at rest not on with MARIADB_ENCRYPTION=on"
fi

# Replica smoke test — starts, fetches credentials, then exits when primary is unavailable
# (CHANGE MASTER TO will fail without a reachable primary, but container startup is what we test)
docker run -d \
    --name "$NAME_REPLICA" \
    --network "$SMOKE_NET" \
    -e VAULT_ADDR="${VAULT_ADDR_CONTAINER}" \
    -e VAULT_TOKEN="${VAULT_TOKEN}" \
    -e VAULT_CACERT=/dev/null \
    -v "$CERTS:/certs:ro" \
    -e VAULT_MOUNT_CONFIG=config \
    -e VAULT_MOUNT_SECRETS=secrets \
    -e VAULT_MOUNT_CRYPTO=crypto \
    -e MARIADB_PRIMARY_HOST="${NAME_PRIMARY}" \
    "$(image mariadb-replica:12.3)" >/dev/null

if _wait_running "$NAME_REPLICA" 30; then
    _pass "mariadb12-replica: container starts"
else
    _fail "mariadb12-replica: container did not reach running state"
fi

_rm "$NAME_REPLICA"
_rm "$NAME_PRIMARY"
_report
