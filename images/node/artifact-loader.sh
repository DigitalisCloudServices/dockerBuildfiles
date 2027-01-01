#!/usr/bin/env bash
# Container ENTRYPOINT: extract the pre-decrypted Next.js artifact staged by
# update.sh and exec the application process.
#
# update.sh (host-side) downloads, verifies, and decrypts the bundle
# before docker compose up. No AES key, signing key, or GCS access is needed
# inside this container.
#
# Delivery modes:
#   Production (named volume): /run/artifact/artifact.tar.gz  — named Docker volume
#   Production (legacy):       /run/artifact.tar.gz           — file bind-mount (backwards compat)
#   Development:               /run/artifact/                 — source tree (no artifact.tar.gz inside)
#
# Required env vars:
#   ARTIFACT_DIR   Where to extract the artifact (default: /app)

set -euo pipefail

RETRY_BACKOFF=30

_ts()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
_log()  { echo "  [artifact-loader] [$(_ts)] $*"; }
_fail() {
    echo "FATAL [artifact-loader]: $*" >&2
    sleep "${RETRY_BACKOFF}"
    exit 1
}

ARTIFACT_DIR="${ARTIFACT_DIR:-/app}"

# Resolve artifact source — named-volume path takes priority over legacy file bind-mount;
# a directory without artifact.tar.gz inside is dev mode (source tree).
ARTIFACT_TAR=""
if [[ -f /run/artifact/artifact.tar.gz ]]; then
    ARTIFACT_TAR=/run/artifact/artifact.tar.gz
elif [[ -f /run/artifact.tar.gz ]]; then
    ARTIFACT_TAR=/run/artifact.tar.gz
elif [[ -d /run/artifact ]]; then
    _log "Directory artifact mounted at /run/artifact — dev mode."
    cp -r /run/artifact/. "${ARTIFACT_DIR}/"
    _log "Artifact ready (dev) — exec'ing application…"
    exec "$@"
else
    _fail "No artifact provided. Expected /run/artifact/artifact.tar.gz (named volume), /run/artifact.tar.gz (legacy), or /run/artifact/ (dev). Run update.sh first."
fi

_log "Extracting pre-decrypted artifact bundle from ${ARTIFACT_TAR}…"
# --strip-components=1 removes the top-level directory name (e.g. "frontend/")
# that encrypt.sh adds via: tar -C $(dirname SOURCE_DIR) $(basename SOURCE_DIR)
tar xzf "${ARTIFACT_TAR}" --no-same-owner --strip-components=1 -C "${ARTIFACT_DIR}/"

# Export git hash for version headers / ETags if manifest is present
_MANIFEST_GIT_HASH=""
if tar tzf "${ARTIFACT_TAR}" 2>/dev/null | grep -q 'manifest\.json'; then
    _MANIFEST_GIT_HASH="$(
        tar xzf "${ARTIFACT_TAR}" --strip-components=1 -O manifest.json 2>/dev/null \
        | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('git_hash') or '')" \
        2>/dev/null || true
    )"
fi
export GIT_HASH="${BUILD_GIT_HASH:-${_MANIFEST_GIT_HASH}}"
[[ -n "${GIT_HASH}" ]] && _log "Build hash: ${GIT_HASH:0:12}…"

_log "Artifact ready — exec'ing application…"
exec "$@"
