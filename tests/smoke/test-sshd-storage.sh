#!/usr/bin/env bash
# Smoke test: SFTP storage container fetches authorized_keys from Vault and starts sshd
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-sshd-storage"
_rm "$NAME"

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e VAULT_ADDR="${VAULT_ADDR_CONTAINER}" \
    -e VAULT_TOKEN="${VAULT_TOKEN}" \
    -e VAULT_CACERT=/dev/null \
    "$(image sshd-storage)" >/dev/null

if _wait_running "$NAME" 20; then
    _pass "sshd-storage: container starts"
else
    _fail "sshd-storage: container did not reach running state"
fi

if _wait_healthy "$NAME" 30; then
    _pass "sshd-storage: healthcheck passes (port 22 accepting connections)"
else
    _fail "sshd-storage: healthcheck did not pass within 30s"
fi

SSHD_T="$(docker exec "$NAME" sshd -T 2>/dev/null || true)"
if grep -qx 'maxauthtries 3' <<<"$SSHD_T" && grep -qx 'permitrootlogin no' <<<"$SSHD_T"; then
    _pass "sshd-storage: MaxAuthTries 3 and PermitRootLogin no"
else
    _fail "sshd-storage: MaxAuthTries/PermitRootLogin not hardened"
fi
if grep -q '^kexalgorithms mlkem768x25519-sha256,' <<<"$SSHD_T" && ! grep -q '^macs .*umac-64' <<<"$SSHD_T"; then
    _pass "sshd-storage: PQ hybrid KEX first, no umac-64"
else
    _fail "sshd-storage: algorithm lists not as expected"
fi

if [ "$(docker exec "$NAME" stat -c '%U:%a' /etc/ssh/authorized_keys/sftp-data 2>/dev/null)" = "root:644" ]; then
    _pass "sshd-storage: authorized_keys root-owned 0644"
else
    _fail "sshd-storage: authorized_keys ownership/mode wrong"
fi

_rm "$NAME"
_report
