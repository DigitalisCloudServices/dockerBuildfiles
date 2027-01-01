#!/usr/bin/env bash
# Smoke test: SSH tunnel container exits 0 when TUNNEL_REMOTE_HOST is not set
# (documented clean-exit behaviour for unconfigured deployments)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-ssh-tunnel"
_rm "$NAME"

# Without TUNNEL_REMOTE_HOST the entrypoint exits 0 immediately
docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e VAULT_ADDR="${VAULT_ADDR_CONTAINER}" \
    -e VAULT_TOKEN="${VAULT_TOKEN}" \
    -e VAULT_CACERT=/dev/null \
    "$(image ssh-tunnel)" >/dev/null

if _wait_exit_ok "$NAME" 15; then
    _pass "ssh-tunnel: exits cleanly when TUNNEL_REMOTE_HOST is unset"
else
    _fail "ssh-tunnel: did not exit cleanly within 15s"
fi

_rm "$NAME"
_report
