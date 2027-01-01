#!/usr/bin/env bash
# Smoke test: rclone-sync exits 0 when RCLONE_CONFIG_REMOTE_TYPE=local
# (documented clean-exit behaviour when no remote backend is configured), and
# exits non-zero for an s3 remote with no credentials outside dev
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-rclone"
_rm "$NAME"

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e RCLONE_CONFIG_REMOTE_TYPE=local \
    "$(image rclone-sync)" >/dev/null

if _wait_exit_ok "$NAME" 15; then
    _pass "rclone-sync: exits cleanly when RCLONE_CONFIG_REMOTE_TYPE=local"
else
    _fail "rclone-sync: did not exit cleanly within 15s"
fi

_rm "$NAME"

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e RCLONE_CONFIG_REMOTE_TYPE=s3 \
    -e RCLONE_REMOTE_PATH=remote:smoke \
    "$(image rclone-sync)" >/dev/null

if _wait_exit_ok "$NAME" 15; then
    _fail "rclone-sync: exited 0 with an s3 remote and no credentials (fail-open)"
elif [[ "$(docker inspect --format='{{.State.Status}}' "$NAME" 2>/dev/null)" == "exited" ]]; then
    _pass "rclone-sync: refuses an s3 remote without credentials (non-dev)"
else
    _fail "rclone-sync: still running with an s3 remote and no credentials (fail-open)"
fi

_rm "$NAME"
_report
