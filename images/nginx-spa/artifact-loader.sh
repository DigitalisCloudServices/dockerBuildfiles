#!/usr/bin/env bash
# Entrypoint: put the site into the nginx webroot, mount a storage bucket when one is named,
# then start nginx.
#
# Delivery modes:
#   Production:  /run/artifact.tar.gz  a decrypted tar, mounted read-only from the host
#   Development: /run/artifact/        a directory with the built site, used live
#
# Environment:
#   ARTIFACT_DIR           nginx webroot (default: /usr/share/nginx/html)
#   GCS_MOUNT_BUCKET       Bucket to mount with gcsfuse, without gs://; unset = mount nothing
#   GCS_MOUNT_DIR          Where to mount it (default: /app/tiles)
#   GCS_MOUNT_PREFIX       Prefix inside the bucket to mount (default: tiles)
#   GOOGLE_APPLICATION_CREDENTIALS  Service account key (default: /run/secrets/gcs_service_account)
#   GCSFUSE_CACHE_DIR      Local file cache (default: /var/cache/gcsfuse)
#   GCSFUSE_CACHE_MB       Its ceiling in MiB (default: 20480)
#   GCSFUSE_META_TTL       Metadata cache lifetime in seconds (default: 3600)
#
# The earlier names GCS_TILE_BUCKET, TILE_MOUNT and GCS_TILE_BUCKET_SUBDIR still work; the
# names above win when both are set.

set -euo pipefail

_ts()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
_log()  { echo "  [nginx-spa] [$(_ts)] $*"; }
_fail() { echo "FATAL [nginx-spa]: $*" >&2; exit 1; }

ARTIFACT_DIR="${ARTIFACT_DIR:-/usr/share/nginx/html}"

# ── The site ──────────────────────────────────────────────────────────────────
if [[ -f /run/artifact.tar.gz ]]; then
    _log "Compressed tar artifact mounted — extracting to ${ARTIFACT_DIR}…"
    tar xzf /run/artifact.tar.gz --no-same-owner -C "${ARTIFACT_DIR}/"
    _log "Artifact ready."
elif [[ -d /run/artifact ]]; then
    _log "Directory artifact mounted — dev mode, symlinking webroot to live bind-mount…"
    # Guard: detect source tree mounted instead of built dist.
    # Built dist has assets/ but no src/; source root has src/ but no assets/.
    if [[ -d /run/artifact/src && ! -d /run/artifact/assets ]]; then
        _fail "The mounted directory looks like source code (src/ present, assets/ absent). Build the site and mount its output."
    fi
    rm -rf "${ARTIFACT_DIR}/dist"
    ln -sfn /run/artifact "${ARTIFACT_DIR}/dist"
    _log "Artifact ready (dev, live)."
else
    _fail "No artifact found. Mount the site at /run/artifact.tar.gz (production) or /run/artifact/ (development)."
fi

# ── Storage bucket ────────────────────────────────────────────────────────────
MOUNT_BUCKET="${GCS_MOUNT_BUCKET:-${GCS_TILE_BUCKET:-}}"
MOUNT_DIR="${GCS_MOUNT_DIR:-${TILE_MOUNT:-/app/tiles}}"
# Only this subtree is mounted, so a bucket can also hold files that the site does not serve.
MOUNT_PREFIX="${GCS_MOUNT_PREFIX:-${GCS_TILE_BUCKET_SUBDIR:-tiles}}"
CACHE_DIR="${GCSFUSE_CACHE_DIR:-/var/cache/gcsfuse}"
CACHE_MB="${GCSFUSE_CACHE_MB:-20480}"
META_TTL="${GCSFUSE_META_TTL:-3600}"
GCS_KEY_FILE="${GOOGLE_APPLICATION_CREDENTIALS:-/run/secrets/gcs_service_account}"

if [[ -z "${MOUNT_BUCKET}" ]]; then
    _log "GCS_MOUNT_BUCKET unset; no bucket mounted."
elif [[ ! -f "${GCS_KEY_FILE}" ]]; then
    _fail "gcsfuse credentials missing: ${GCS_KEY_FILE} not found. Check Docker secrets mount."
else
    mkdir -p "${MOUNT_DIR}" "${CACHE_DIR}"

    _log "Mounting gs://${MOUNT_BUCKET} at ${MOUNT_DIR} (cache=${CACHE_MB} MB, meta-ttl=${META_TTL}s)…"
    GOOGLE_APPLICATION_CREDENTIALS="${GCS_KEY_FILE}" gcsfuse \
        --file-mode 0444 \
        --dir-mode 0555 \
        --implicit-dirs \
        --only-dir "${MOUNT_PREFIX}" \
        --cache-dir "${CACHE_DIR}" \
        --file-cache-max-size-mb "${CACHE_MB}" \
        --metadata-cache-ttl-secs "${META_TTL}" \
        --stat-cache-max-size-mb 64 \
        -o ro,allow_other \
        "${MOUNT_BUCKET}" "${MOUNT_DIR}"

    if ! mountpoint -q "${MOUNT_DIR}"; then
        _fail "gcsfuse mount failed — ${MOUNT_DIR} is not a mountpoint."
    fi
    _log "gcsfuse mount ready."

    # Clean unmount on container stop; the kernel handles cleanup on SIGKILL.
    trap 'fusermount3 -u "${MOUNT_DIR}" 2>/dev/null || true' EXIT TERM
fi

# ── nginx ─────────────────────────────────────────────────────────────────────
if [[ -x /docker-entrypoint.d/25-edge-hardening.sh ]]; then
    /docker-entrypoint.d/25-edge-hardening.sh || _log "WARNING: edge hardening config not rendered."
fi
_log "Starting nginx."
exec "$@"
