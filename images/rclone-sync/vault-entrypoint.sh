#!/bin/sh
# rclone-sync vault-entrypoint — fetches remote storage credentials from Vault
# then execs the sync loop.
#
# If Vault is unreachable and the env vars are already set, logs a warning and
# continues. For an s3 remote with no access key from either source the
# container exits non-zero, unless ENV=dev, RCLONE_CONFIG_REMOTE_ENV_AUTH=true
# (instance/workload credentials) or RCLONE_ALLOW_MISSING_CREDENTIALS=true.

set -e

log()  { printf '[rclone-vault] %s\n' "$*"; }
warn() { printf '[rclone-vault] WARNING: %s\n' "$*" >&2; }

# No remote backend configured — exit cleanly.
# RCLONE_CONFIG_REMOTE_TYPE=local (the default) means there is no offsite
# destination. The compose service uses restart:on-failure so exit 0 here
# stops the container without triggering a restart loop.
if [ "${RCLONE_CONFIG_REMOTE_TYPE:-local}" = "local" ]; then
    log "RCLONE_CONFIG_REMOTE_TYPE is 'local' — no remote backend configured. Exiting cleanly."
    exit 0
fi

if [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ]; then
    _vault_fetch() {
        # $1=mount $2=path $3=field
        printf 'X-Vault-Token: %s\n' "${VAULT_TOKEN}" \
            | curl -sf -H @- \
                 --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
                 "${VAULT_ADDR}/v1/${1}/data/${2}" \
            | jq -r ".data.data.${3} // empty"
    }
    # rclone access keys are cryptographic material for an external vendor,
    # so they move from config/app/rclone → crypto/external/rclone (fields unchanged).
    _MOUNT_CRYPTO="${VAULT_MOUNT_CRYPTO:-crypto}"

    _v_key="$(_vault_fetch "${_MOUNT_CRYPTO}" "external/rclone" "access_key_id"     2>/dev/null || true)"
    _v_sec="$(_vault_fetch "${_MOUNT_CRYPTO}" "external/rclone" "secret_access_key" 2>/dev/null || true)"

    if [ -n "${_v_key}" ] && [ -n "${_v_sec}" ]; then
        RCLONE_CONFIG_REMOTE_ACCESS_KEY_ID="${_v_key}"; export RCLONE_CONFIG_REMOTE_ACCESS_KEY_ID
        RCLONE_CONFIG_REMOTE_SECRET_ACCESS_KEY="${_v_sec}"; export RCLONE_CONFIG_REMOTE_SECRET_ACCESS_KEY
        log "rclone remote credentials loaded from Vault."
    elif [ -z "${RCLONE_CONFIG_REMOTE_ACCESS_KEY_ID:-}" ]; then
        warn "rclone credentials absent from Vault and env — offsite sync will not authenticate."
    else
        warn "Vault unreachable; using rclone credentials from environment."
    fi
else
    warn "VAULT_ADDR or VAULT_TOKEN not set — skipping Vault fetch; using env var values."
fi

if [ "${RCLONE_CONFIG_REMOTE_TYPE}" = "s3" ] \
   && [ "${RCLONE_CONFIG_REMOTE_ENV_AUTH:-false}" != "true" ] \
   && { [ -z "${RCLONE_CONFIG_REMOTE_ACCESS_KEY_ID:-}" ] || [ -z "${RCLONE_CONFIG_REMOTE_SECRET_ACCESS_KEY:-}" ]; }; then
    case "${ENV:-${ENV_NAME:-}}" in
        dev|development) _dev=true ;;
        *) _dev=false ;;
    esac
    if [ "${_dev}" = "true" ] || [ "${RCLONE_ALLOW_MISSING_CREDENTIALS:-false}" = "true" ]; then
        warn "s3 remote credentials missing — offsite sync will not authenticate (allowed: ENV=${ENV:-${ENV_NAME:-}}, RCLONE_ALLOW_MISSING_CREDENTIALS=${RCLONE_ALLOW_MISSING_CREDENTIALS:-false})."
    else
        printf '[rclone-vault] ERROR: %s\n' "s3 remote credentials missing (Vault ${VAULT_MOUNT_CRYPTO:-crypto}/external/rclone {access_key_id,secret_access_key} or RCLONE_CONFIG_REMOTE_ACCESS_KEY_ID/SECRET_ACCESS_KEY). Refusing to run an unauthenticated offsite sync; set ENV=dev, RCLONE_CONFIG_REMOTE_ENV_AUTH=true or RCLONE_ALLOW_MISSING_CREDENTIALS=true to override." >&2
        exit 1
    fi
fi

exec /usr/local/bin/sync-entrypoint.sh
