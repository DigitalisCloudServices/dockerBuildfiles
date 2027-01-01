#!/usr/bin/env sh
# images/php-fpm/artifact-loader.sh
#
# Container ENTRYPOINT shim for the generic php-fpm image.
#
# Two delivery modes:
#   External: ARTIFACT_DIR (default /var/www/html) is populated from outside
#             the container — host bind, named volume, or shared volume from a
#             sibling container (e.g. apache). The loader is a no-op.
#   Artifact: A pre-decrypted tarball staged at /run/artifact.tar.gz by the
#             host-side update.sh. The loader extracts it into ARTIFACT_DIR,
#             normalises ownership/perms, then exec's the CMD.
#
# Detection rule: presence of /run/artifact.tar.gz is the only trigger for
# extraction. Anything else is treated as external and left untouched.
#
# Runtime context: the php-fpm master must run as root for this loader to
# chown the extracted tree. Workers drop to www-data via the `user =` /
# `group =` directives in the pool config (www.conf), so the request-handling
# surface is still unprivileged.
#
# Env vars:
#   ARTIFACT_DIR     Extraction target (default /var/www/html).
#   ARTIFACT_OWNER   chown spec applied after extraction (default 82:82,
#                    Alpine www-data — matches the pool's worker uid).
#   ARTIFACT_FORCE   When 1, extract even if ARTIFACT_DIR is non-empty.
#                    Default 0; refuses to clobber an external mount.
#   PHP_FPM_CLEAR_ENV         no (default) or yes.
#   PHP_FPM_ENV_PASSTHROUGH   Extra variable names passed to workers.
#   PHP_FPM_STATUS_PATH       Enables the status page (off by default).
#   PHP_FPM_STATUS_LISTEN     Status listener (default 127.0.0.1:9001).

set -eu

ARTIFACT_DIR="${ARTIFACT_DIR:-/var/www/html}"
ARTIFACT_OWNER="${ARTIFACT_OWNER:-82:82}"
ARTIFACT_FORCE="${ARTIFACT_FORCE:-0}"
ARTIFACT_TARBALL="/run/artifact.tar.gz"
FPM_RUNTIME_CONF="/usr/local/etc/php-fpm.d/zz-runtime.conf"

_ts()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
_log()  { echo "  [artifact-loader] [$(_ts)] $*"; }
_fail() { echo "FATAL [artifact-loader]: $*" >&2; sleep 30; exit 1; }

_render_fpm_runtime_conf() {
    if ! touch "${FPM_RUNTIME_CONF}" 2>/dev/null; then
        _log "${FPM_RUNTIME_CONF} not writable; using static pool settings (clear_env = no, no status page)."
        return 0
    fi
    _names="$( { env | sed -n 's/^\(\(PHP_\)\{0,1\}WORDPRESS_[A-Za-z0-9_]*\)=.*/\1/p'
                 printf '%s\n' "${PHP_FPM_ENV_PASSTHROUGH:-}" | tr ', ' '\n\n'; } | sort -u)"
    {
        echo "[www]"
        case "${PHP_FPM_CLEAR_ENV:-no}" in
            yes|1|true)
                echo "clear_env = yes"
                for _n in ${_names}; do
                    case "${_n}" in
                        ''|[0-9]*|*[!A-Za-z0-9_]*) continue ;;
                    esac
                    printenv "${_n}" >/dev/null 2>&1 || continue
                    echo "env[${_n}] = \$${_n}"
                done
                ;;
            *)
                echo "clear_env = no"
                ;;
        esac
        if [ -n "${PHP_FPM_STATUS_PATH:-}" ]; then
            case "${PHP_FPM_STATUS_PATH}" in
                /*[!A-Za-z0-9/_.-]*|[!/]*) _fail "PHP_FPM_STATUS_PATH must be a path such as /status" ;;
            esac
            case "${PHP_FPM_STATUS_LISTEN:-127.0.0.1:9001}" in
                *[!A-Za-z0-9/_.:\[\]-]*) _fail "PHP_FPM_STATUS_LISTEN must be host:port or a socket path" ;;
            esac
            echo "pm.status_path = ${PHP_FPM_STATUS_PATH}"
            echo "pm.status_listen = ${PHP_FPM_STATUS_LISTEN:-127.0.0.1:9001}"
        fi
    } > "${FPM_RUNTIME_CONF}"
}

_render_fpm_runtime_conf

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

_log "Artifact ready — exec'ing php-fpm…"
exec "$@"
