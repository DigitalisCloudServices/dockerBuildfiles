#!/bin/sh
# Kong — Vault-aware entrypoint wrapper.
#
# Fetches KONG_BASIC_AUTH_PASSWORD from Vault, exports it, then execs
# the upstream Kong entrypoint so kong.yml's ${KONG_BASIC_AUTH_PASSWORD}
# env-var substitution sees the Vault-sourced value.
#
# If Vault is unreachable and the env var is already set, logs a warning and
# continues. If KONG_BASIC_AUTH_PASSWORD is absent from both, the container
# refuses to start unless ENV=dev or KONG_ALLOW_MISSING_SECRETS=true.

set -e

_VAULT_SVC="kong"
# shellcheck source=shared/vault-fetch.sh
. /usr/local/lib/vault-fetch.sh

_wait_for_vault() {
    _delay=2
    printf '[kong] Waiting for Vault at %s ...\n' "${VAULT_ADDR}" >&2
    while true; do
        _status="$(curl -sf -o /dev/null -w '%{http_code}' \
            --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
            "${VAULT_ADDR}/v1/sys/health" 2>/dev/null || printf '000')"
        case "${_status}" in
            200|429|473)
                printf '[kong] Vault ready (HTTP %s).\n' "${_status}" >&2
                return 0
                ;;
            *)
                printf '[kong] Vault not ready (HTTP %s) — retrying in %ds...\n' \
                    "${_status}" "${_delay}" >&2
                sleep "${_delay}"
                _delay=$(( _delay < 30 ? _delay * 2 : 30 ))
                ;;
        esac
    done
}

if [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ]; then
    if [ "${VAULT_WAIT_TIMEOUT_S:-120}" != "0" ]; then
        _wait_for_vault
    fi
    printf '[kong] Fetching secrets from Vault (%s)\n' "${VAULT_ADDR:-unset}" >&2
    # Each of Kong's three credentials has its own path under `secrets/`. The JWT *public* key stays in `config/app/jwt` (it is
    # not a secret) — Kong never reads the JWT private key.
    vault_secrets_load \
        "KONG_BASIC_AUTH_PASSWORD  ${VAULT_MOUNT_SECRETS:-secrets} app/kong/basic-auth password   warn" \
        "KONG_PMA_ADMIN_PASSWORD   ${VAULT_MOUNT_SECRETS:-secrets} app/kong/pma-admin  password   warn" \
        "KONG_SESSION_SECRET       ${VAULT_MOUNT_SECRETS:-secrets} app/kong/session    secret     warn" \
        "KONG_JWT_API_PUBLIC_KEY   ${VAULT_MOUNT_CONFIG:-config}   app/jwt             public_key warn"
fi

case "${ENV:-${ENV_NAME:-}}" in
    dev|development) _KONG_DEV=true ;;
    *) _KONG_DEV=false ;;
esac
export _KONG_DEV

if [ -z "${KONG_BASIC_AUTH_PASSWORD:-}" ]; then
    if [ "${_KONG_DEV}" = "true" ] || [ "${KONG_ALLOW_MISSING_SECRETS:-false}" = "true" ]; then
        printf '[kong] WARNING: KONG_BASIC_AUTH_PASSWORD is not set; basic-auth has no real credential (allowed: ENV=%s, KONG_ALLOW_MISSING_SECRETS=%s).\n' \
            "${ENV:-${ENV_NAME:-}}" "${KONG_ALLOW_MISSING_SECRETS:-false}" >&2
    else
        printf '[kong] ERROR: KONG_BASIC_AUTH_PASSWORD is empty (not in Vault %s/app/kong/basic-auth.password nor in the environment). Refusing to start; set ENV=dev or KONG_ALLOW_MISSING_SECRETS=true to override.\n' \
            "${VAULT_MOUNT_SECRETS:-secrets}" >&2
        exit 1
    fi
fi

# Guard: if CMD was not passed (missing Dockerfile CMD), default to the
# standard Kong start command rather than exec-ing with no arguments.
[ $# -eq 0 ] && set -- kong docker-start

printf '[kong] Starting upstream entrypoint: /docker-entrypoint.sh %s\n' "$*" >&2

exec /docker-entrypoint.sh "$@"
