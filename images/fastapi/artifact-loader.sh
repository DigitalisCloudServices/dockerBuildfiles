#!/usr/bin/env bash
# Entrypoint: put the application in place, fetch its credentials from Vault, drop to an
# unprivileged user and start the command.
#
# Delivery modes, in the order they are checked:
#   Development: /run/artifact/           a source tree holding ${ARTIFACT_TYPE}/, used live
#   Encrypted:   /run/artifact.tar.gz.enc a signed, encrypted bundle; decrypt.sh verifies every
#                                         configured signing key and then decrypts it
#   Decrypted:   /run/artifact.tar.gz     a tar that the host has verified and decrypted
#
# Environment:
#   ARTIFACT_DIR        Where the artifact is extracted (default: /app/app)
#   ARTIFACT_TYPE       Top-level directory of the application in the artifact (default: api)
#   ARTIFACT_AES_KEY, ARTIFACT_SIGNING_PUBLIC_KEY
#                       For an encrypted bundle; or the files /run/secrets/artifact_aes_key and
#                       /run/secrets/artifact_signing_public_key
#   API_USER            User the command runs as (default: app, uid 10001; root = stay root)
#   API_WRITABLE_DIRS   Directories that user must be able to write (default: /app/storage)
#   BUILD_TREE_HASH, BUILD_GIT_HASH, BUILD_BUILT_AT
#                       Build metadata for the application; read from the artifact's manifest.json
#                       when BUILD_TREE_HASH is unset
#   RETRY_BACKOFF       Seconds to wait before a fatal exit, so that a restart loop stays slow
#
# ── Credentials from Vault ────────────────────────────────────────────────────
# Used when VAULT_ADDR and VAULT_TOKEN are set. Each credential is a descriptor that the shared
# vault_secrets_load helper processes, with a mode:
#
#   required  stop the start when it is missing or Vault cannot be reached
#   warn      log a warning and continue
#
#   VAULT_SECRET_PATH_MARIADB   Path of the database password (field `password`); required once
#                               set. DATABASE_URL is composed from it with MARIADB_USER,
#                               MARIADB_DATABASE, DATABASE_HOST and DATABASE_PORT.
#   SMTP_AUTH_VAULT_PATH        Path of SMTP credentials (fields `username`, `password`);
#                               required once set. Exported as SMTP_RELAY_AUTH_USER/_PASSWORD.
#   API_VAULT_REQUIRED_SECRETS  Further descriptors, one per line: "VARNAME MOUNT PATH FIELD"
#   API_VAULT_OPTIONAL_SECRETS  The same, in `warn` mode
#
# A credential that is asked for is required by default: an application that starts with a stale
# DATABASE_URL answers its health check while every request that needs the database fails.

set -euo pipefail

RETRY_BACKOFF="${RETRY_BACKOFF:-30}"   # seconds to sleep before exit on fatal error — throttles Docker restart loop

_ts()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
_log()  { echo "  [artifact-loader] [$(_ts)] $*"; }
_fail() {
    echo "FATAL [artifact-loader]: $*" >&2
    sleep "${RETRY_BACKOFF}"
    exit 1
}

# Service-name prefix consumed by vault-fetch.sh log lines.
_VAULT_SVC="api"
export _VAULT_SVC

# Source the shared Vault descriptor helper.  Provides vault_secrets_load.
# shellcheck source=/dev/null
. /usr/local/lib/vault-fetch.sh

# Blocks until Vault is initialised and unsealed, with a growing delay (2 s to 30 s). It never
# gives up and starts without credentials: when Vault is down the container waits for it.
_wait_for_vault() {
    local delay=2 max_delay=30 status
    while true; do
        status=$(curl -sf -o /dev/null -w "%{http_code}" \
            ${VAULT_CACERT:+--cacert "${VAULT_CACERT}"} \
            "${VAULT_ADDR}/v1/sys/health" 2>/dev/null || echo "000")
        case "${status}" in
            200|429|473)
                # 200 active, 429 HA standby, 473 perf-standby — all unsealed
                _log "Vault ready (HTTP ${status})."
                return 0
                ;;
        esac
        _log "Waiting for Vault (HTTP ${status}) — retrying in ${delay}s …"
        sleep "${delay}"
        delay=$(( delay * 2 ))
        [[ "${delay}" -gt "${max_delay}" ]] && delay="${max_delay}"
    done
}

# Fetches the credentials and composes DATABASE_URL from MARIADB_PASSWORD. A descriptor is
# "VARNAME MOUNT PATH FIELD MODE"; see shared/vault-fetch.sh.
_fetch_vault_credentials() {
    [[ -n "${VAULT_ADDR:-}" && -n "${VAULT_TOKEN:-}" ]] || {
        _log "VAULT_ADDR/VAULT_TOKEN unset — skipping Vault fetch (dev / env-var mode)."
        return 0
    }

    _wait_for_vault

    local _secrets_mount="${VAULT_MOUNT_SECRETS:-secrets}"
    local _db_path="${VAULT_SECRET_PATH_MARIADB:-}"
    local -a _descriptors=()

    [[ -z "${_db_path}" ]] || _descriptors+=("MARIADB_PASSWORD ${_secrets_mount} ${_db_path} password required")

    if [[ -n "${SMTP_AUTH_VAULT_PATH:-}" ]]; then
        _descriptors+=("SMTP_RELAY_AUTH_USER     ${_secrets_mount} ${SMTP_AUTH_VAULT_PATH} username required")
        _descriptors+=("SMTP_RELAY_AUTH_PASSWORD ${_secrets_mount} ${SMTP_AUTH_VAULT_PATH} password required")
    fi

    if [[ -n "${API_VAULT_OPTIONAL_SECRETS:-}" ]]; then
        local _line
        while IFS= read -r _line; do
            [[ -z "${_line// }" ]] && continue
            _descriptors+=("${_line} warn")
        done <<< "${API_VAULT_OPTIONAL_SECRETS}"
    fi

    if [[ -n "${API_VAULT_REQUIRED_SECRETS:-}" ]]; then
        local _line
        while IFS= read -r _line; do
            [[ -z "${_line// }" ]] && continue
            _descriptors+=("${_line} required")
        done <<< "${API_VAULT_REQUIRED_SECRETS}"
    fi

    (( ${#_descriptors[@]} > 0 )) || return 0
    _log "Fetching ${#_descriptors[@]} credential(s) from Vault …"
    if ! vault_secrets_load "${_descriptors[@]}"; then
        _fail "Required credential(s) missing from Vault — aborting startup. See preceding ERROR lines."
    fi

    if [[ -n "${_db_path}" && -n "${MARIADB_PASSWORD:-}" ]]; then
        export DATABASE_URL="mysql+aiomysql://${MARIADB_USER:-app}:${MARIADB_PASSWORD}@${DATABASE_HOST:-proxysql}:${DATABASE_PORT:-6033}/${MARIADB_DATABASE:-app}"
        _log "DATABASE_URL composed from Vault credentials (${_secrets_mount}/${_db_path})."
    fi

    if [[ -n "${SMTP_RELAY_AUTH_USER:-}" && -n "${SMTP_RELAY_AUTH_PASSWORD:-}" ]]; then
        _log "SMTP AUTH credentials loaded from Vault (${_secrets_mount}/${SMTP_AUTH_VAULT_PATH})."
    fi
}

API_USER="${API_USER:-app}"
API_TLS_RUN_DIR=/run/api-tls

_as_api_user() {
    setpriv --reuid="${API_USER}" --regid="${API_USER}" --init-groups --no-new-privs "$@"
}

_tls_copy_for_api_user() {
    local _src=$1 _idx=$2 _dst
    if [[ ! -f "${_src}" ]] || _as_api_user test -r "${_src}"; then
        printf '%s' "${_src}"
        return 0
    fi
    _dst="${API_TLS_RUN_DIR}/${_idx}-$(basename "${_src}")"
    # Without CAP_DAC_OVERRIDE or CAP_FOWNER root can neither write into a directory owned by
    # app nor chmod a file it has given away: the directory stays root's, the mode is set first.
    if ! install -d -o root -g "${API_USER}" -m 0750 "${API_TLS_RUN_DIR}" \
        || ! install -m 0600 "${_src}" "${_dst}" || ! chown "${API_USER}:${API_USER}" "${_dst}"; then
        _fail "cannot give ${API_USER} a private copy of ${_src} (error above): root must be able to read it, and the container needs CAP_CHOWN."
    fi
    echo "  [artifact-loader] [$(_ts)] ${_src} is not readable by ${API_USER}; using a private copy at ${_dst}." >&2
    printf '%s' "${_dst}"
}

# setpriv needs CAP_SETUID and CAP_SETGID; without them it exits 127 and the
# container crash-loops with no hint. Fail closed with the cap_add to fix it.
# Root tini needs CAP_KILL to signal the app; without it the app only loses a clean stop.
_require_drop_caps() {
    local _eff _missing=""
    _eff=$((16#$(awk '/^CapEff:/ {print $2}' /proc/self/status)))
    (( _eff >> 7 & 1 )) || _missing+=" SETUID"
    (( _eff >> 6 & 1 )) || _missing+=" SETGID"
    if [[ -n "${_missing}" ]]; then
        (( _eff & 1 )) || _missing+=" CHOWN"
        _fail "cannot drop privileges to ${API_USER}: the container lacks capabilities${_missing}; run it with cap_add: [SETUID, SETGID, CHOWN, KILL]."
    fi
    (( _eff >> 5 & 1 )) \
        || _log "WARNING: the container lacks capability KILL, so tini cannot pass SIGTERM on to ${API_USER} and a stop kills the app at once; add KILL to cap_add."
}

# Hands each directory in API_WRITABLE_DIRS to API_USER. Volumes written while the
# app ran as root are root-owned, and without CAP_DAC_OVERRIDE neither side can
# write into the other's directory. A directory already owned user:group is left
# alone, so a large volume is walked once.
_own_writable_dirs() {
    local _uid _gid _d
    _uid="$(id -u "${API_USER}")"
    _gid="$(id -g "${API_USER}")"
    for _d in ${API_WRITABLE_DIRS:-}; do
        [[ -d "${_d}" && "$(stat -c %u:%g "${_d}")" != "${_uid}:${_gid}" ]] || continue
        # A FUSE mount (GCSFuse) can accept chown and change nothing: never walk one.
        if ! chown "${_uid}" "${_d}" || [[ "$(stat -c %u "${_d}")" != "${_uid}" ]]; then
            _log "WARNING: cannot give ${_d} to ${API_USER} (needs CAP_CHOWN; a FUSE or read-only mount must be mounted as uid ${_uid}). ${API_USER} may not be able to write there."
            continue
        fi
        _log "Giving ${_d} and its contents to ${API_USER}…"
        # -depth hands the top level over last, so a walk cut short is redone at the next start.
        find "${_d}" -xdev -depth \( ! -user "${_uid}" -o ! -group "${_gid}" \) \
            -exec chown -h "${_uid}:${_gid}" {} + \
            || _log "WARNING: some entries under ${_d} could not be given to ${API_USER} (see above). ${API_USER} may not be able to write them."
    done
}

_exec_app() {
    if [[ "$(id -u)" != "0" || "${API_USER}" == "root" || "${API_USER}" == "0" ]]; then
        exec "${PASSTHROUGH_ARGS[@]}"
    fi
    _require_drop_caps
    _own_writable_dirs
    local _i _arg _new
    for _i in "${!PASSTHROUGH_ARGS[@]}"; do
        _arg="${PASSTHROUGH_ARGS[${_i}]}"
        case "${_arg}" in
            --ssl-keyfile|--ssl-certfile|--ssl-ca-certs)
                if [[ -n "${PASSTHROUGH_ARGS[$((_i + 1))]:-}" ]]; then
                    _new="$(_tls_copy_for_api_user "${PASSTHROUGH_ARGS[$((_i + 1))]}" "${_i}")"
                    PASSTHROUGH_ARGS[_i + 1]="${_new}"
                fi
                ;;
            --ssl-keyfile=*|--ssl-certfile=*|--ssl-ca-certs=*)
                _new="$(_tls_copy_for_api_user "${_arg#*=}" "${_i}")"
                PASSTHROUGH_ARGS[_i]="${_arg%%=*}=${_new}"
                ;;
        esac
    done
    for _i in UVICORN_SSL_KEYFILE UVICORN_SSL_CERTFILE UVICORN_SSL_CA_CERTS; do
        [[ -z "${!_i:-}" ]] || export "${_i}=$(_tls_copy_for_api_user "${!_i}" "${_i}")"
    done
    HOME="$(getent passwd "${API_USER}" | cut -d: -f6)"
    export HOME
    _log "Dropping privileges to ${API_USER}."
    exec setpriv --reuid="${API_USER}" --regid="${API_USER}" --init-groups --no-new-privs \
        "${PASSTHROUGH_ARGS[@]}"
}

# ── Argument parsing ──────────────────────────────────────────────────────────

PASSTHROUGH_ARGS=()
for arg in "$@"; do
    PASSTHROUGH_ARGS+=("${arg}")
done

ARTIFACT_DIR="${ARTIFACT_DIR:-/app/app}"
ARTIFACT_TYPE="${ARTIFACT_TYPE:-api}"

# ── Detect delivery mode ──────────────────────────────────────────────────────

if [[ -d /run/artifact ]]; then
    _log "Directory artifact mounted at /run/artifact — dev mode, symlinking to live bind-mount…"
    rm -rf "${ARTIFACT_DIR:?}/${ARTIFACT_TYPE:?}"
    ln -sfn "/run/artifact/${ARTIFACT_TYPE}" "${ARTIFACT_DIR}/${ARTIFACT_TYPE}"

    export BUILD_TREE_HASH=""
    export BUILD_GIT_HASH=""
    export BUILD_BUILT_AT=""

    _fetch_vault_credentials
    _log "Artifact ready (dev, live) — exec'ing application…"
    _exec_app
fi

# ── Artifact file ─────────────────────────────────────────────────────────────

if [[ -f /run/artifact.tar.gz.enc ]]; then
    _ARTIFACT=/run/artifact.tar.gz.enc
    _log "Encrypted artifact mounted; verifying and decrypting…"
    /app/infra/artifact-crypto/decrypt.sh --bundle "${_ARTIFACT}" --out "${ARTIFACT_DIR}" \
        || _fail "the encrypted artifact was refused; see the error above."
    # The application has no use for the key.
    unset ARTIFACT_AES_KEY
elif [[ -f /run/artifact.tar.gz ]]; then
    _ARTIFACT=/run/artifact.tar.gz
    _log "Extracting pre-decrypted artifact bundle…"
    tar xzf "${_ARTIFACT}" --no-same-owner -C "${ARTIFACT_DIR}/"
else
    _fail "No artifact provided. Mount it at /run/artifact.tar.gz.enc, /run/artifact.tar.gz or /run/artifact/ (development)."
fi

# ── Build metadata ────────────────────────────────────────────────────────────
BUILD_TREE_HASH="${BUILD_TREE_HASH:-}"
BUILD_GIT_HASH="${BUILD_GIT_HASH:-}"
BUILD_BUILT_AT="${BUILD_BUILT_AT:-}"
if [[ -z "${BUILD_TREE_HASH:-}" ]]; then
    _MANIFEST="$(tar xzf "${_ARTIFACT}" -O manifest.json ./manifest.json 2>/dev/null || true)"
    if [[ -n "${_MANIFEST}" ]]; then
        BUILD_TREE_HASH="$(printf '%s' "${_MANIFEST}" | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(d.get('tree_hash') or d.get('git_hash') or '')
" 2>/dev/null || true)"
        BUILD_GIT_HASH="$(printf '%s' "${_MANIFEST}" | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(d.get('git_hash') or '')
" 2>/dev/null || true)"
        BUILD_BUILT_AT="$(printf '%s' "${_MANIFEST}" | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(d.get('created_at') or d.get('creation_time') or '')
" 2>/dev/null || true)"
    fi
fi

export BUILD_TREE_HASH BUILD_GIT_HASH BUILD_BUILT_AT
_log "Build metadata: tree_hash=${BUILD_TREE_HASH:0:12}… built_at=${BUILD_BUILT_AT}"

# ── Exec application ──────────────────────────────────────────────────────────

_fetch_vault_credentials
_log "Artifact ready — exec'ing application…"
_exec_app
