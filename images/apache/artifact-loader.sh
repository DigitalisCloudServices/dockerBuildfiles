#!/usr/bin/env sh
# images/apache/artifact-loader.sh
#
# Container ENTRYPOINT shim for the generic apache image.
#
# Two delivery modes:
#   External: ARTIFACT_DIR (default /var/www/html) is populated from outside
#             the container — host bind, named volume, or shared volume from a
#             sibling container (e.g. php-fpm). The loader is a no-op.
#   Artifact: A pre-decrypted tarball staged at /run/artifact.tar.gz by the
#             host-side update.sh. The loader extracts it into ARTIFACT_DIR,
#             normalises ownership/perms, then exec's the CMD.
#
# Detection rule: presence of /run/artifact.tar.gz is the only trigger for
# extraction. Anything else is treated as external and left untouched.
#
# Env vars:
#   ARTIFACT_DIR     Extraction target (default /var/www/html).
#   ARTIFACT_OWNER   chown spec applied after extraction (default 82:82,
#                    Alpine www-data — matches the Alpine php-fpm image).
#                    Set to 33:33 if sharing the docroot with a Debian
#                    php-fpm sidecar.
#   ARTIFACT_FORCE   When 1, extract even if ARTIFACT_DIR is non-empty.
#                    Default 0; refuses to clobber an external mount.

set -eu

ARTIFACT_DIR="${ARTIFACT_DIR:-/var/www/html}"
ARTIFACT_OWNER="${ARTIFACT_OWNER:-82:82}"
ARTIFACT_FORCE="${ARTIFACT_FORCE:-0}"
ARTIFACT_TARBALL="/run/artifact.tar.gz"

_ts()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
_log()  { echo "  [artifact-loader] [$(_ts)] $*"; }
_fail() { echo "FATAL [artifact-loader]: $*" >&2; sleep 30; exit 1; }

if [ ! -f "${ARTIFACT_TARBALL}" ]; then
    _log "No artifact tarball at ${ARTIFACT_TARBALL}; assuming external mount at ${ARTIFACT_DIR}."
    exec "$@"
fi

mkdir -p "${ARTIFACT_DIR}"

if [ -n "$(ls -A "${ARTIFACT_DIR}" 2>/dev/null)" ] && [ "${ARTIFACT_FORCE}" != "1" ]; then
    _fail "${ARTIFACT_DIR} is non-empty; refusing to extract over existing content. Set ARTIFACT_FORCE=1 to override."
fi

_log "Extracting ${ARTIFACT_TARBALL} into ${ARTIFACT_DIR}…"
tar xzf "${ARTIFACT_TARBALL}" --no-same-owner -C "${ARTIFACT_DIR}/"

_log "Applying ownership ${ARTIFACT_OWNER} and standard perms…"
chown -R "${ARTIFACT_OWNER}" "${ARTIFACT_DIR}"
find "${ARTIFACT_DIR}" -type d -exec chmod 755 {} +
find "${ARTIFACT_DIR}" -type f -exec chmod 644 {} +

_log "Artifact ready — exec'ing httpd…"
exec "$@"
