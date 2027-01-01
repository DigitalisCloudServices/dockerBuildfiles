#!/bin/sh
# Redis vault-entrypoint — fetches requirepass from Vault or Docker secrets.
#
# Secret resolution order:
#   1. Vault (secrets/app/redis → password)               — Multi-site deployments (primary)
#   2. Docker file secrets (/run/secrets/redis_password) — read-only containers
#   3. $REDIS_PASSWORD env var                            — Dev/CI fallback (warn mode)
#   4. No password                                        — requirepass disabled. Dev/CI only.
#
# Vault wait behaviour:
#   When VAULT_ADDR and VAULT_TOKEN are both set, _wait_for_vault polls
#   GET /v1/sys/health with exponential backoff (2 s → 30 s cap) until Vault
#   is initialised and unsealed, then fetches the secret once.  The loop is
#   infinite — the outer Docker restart policy is the kill switch.  Set
#   VAULT_WAIT_TIMEOUT_S=0 to skip the health-wait entirely (dev/CI without
#   Vault).  If the secret is absent from Vault after a successful health check,
#   the entrypoint exits 1 so Docker restarts rather than starting Redis
#   without credentials.
#
# TLS support:
#   TLS files come from /run/secrets/{redis_tls_cert,redis_tls_key,internal_ca_cert}
#   when all three exist, otherwise from the tls-*-file paths in the config. They
#   are copied to ${REDIS_RUNTIME_DIR}/tls/ (default /tmp/redis/tls) owned by redis,
#   because redis-server runs as the redis user (su-exec) and cannot read
#   root-only key files on the tls_certs volume.
#
# The password is never passed on the command line: redis-server gets an ACL line
# with its SHA-256 in the rendered config, and the plaintext goes to the root-only
# /tmp/redis_password for the healthcheck (REDISCLI_AUTH over the unix socket).

set -e

RUN_DIR="${REDIS_RUNTIME_DIR:-/tmp/redis}"
CONF="${RUN_DIR}/redis.conf"

# ────────────────────────────────────────────────────────────────────
# Vault (primary source) — health-wait then single fetch
# ────────────────────────────────────────────────────────────────────

# Polls GET /v1/sys/health until Vault is initialised and unsealed.
# HTTP 200 = active, 429 = HA standby, 473 = performance standby — all safe.
# Anything else (501 uninit, 503 sealed, 000 refused) → keep waiting.
_wait_for_vault() {
    _delay=2
    printf '[redis-vault] Waiting for Vault at %s ...\n' "${VAULT_ADDR}" >&2
    while true; do
        _status="$(curl -sf -o /dev/null -w '%{http_code}' \
            --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
            "${VAULT_ADDR}/v1/sys/health" 2>/dev/null || printf '000')"
        case "${_status}" in
            200|429|473)
                printf '[redis-vault] Vault ready (HTTP %s).\n' "${_status}" >&2
                return 0
                ;;
            *)
                printf '[redis-vault] Vault not ready (HTTP %s) — retrying in %ds...\n' \
                    "${_status}" "${_delay}" >&2
                sleep "${_delay}"
                _delay=$(( _delay < 30 ? _delay * 2 : 30 ))
                ;;
        esac
    done
}

if [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ] && [ -f "/usr/local/lib/vault-fetch.sh" ] && [ -z "${REDIS_PASSWORD:-}" ]; then
    . /usr/local/lib/vault-fetch.sh

    if [ "${VAULT_WAIT_TIMEOUT_S:-120}" != "0" ]; then
        _wait_for_vault
    fi

    # Redis password moved from config/app/redis → secrets/app/redis (field unchanged).
    vault_secrets_load \
        "REDIS_PASSWORD ${VAULT_MOUNT_SECRETS:-secrets} app/redis password warn"

    if [ -n "${REDIS_PASSWORD:-}" ]; then
        printf '[redis-vault] Password loaded from Vault.\n' >&2
    else
        printf '[redis-vault] ERROR: Redis password not found in Vault — refusing to start.\n' >&2
        exit 1
    fi
fi

# ────────────────────────────────────────────────────────────────────
# Fall back to Docker file secrets (read-only container support)
# ────────────────────────────────────────────────────────────────────
if [ -z "${REDIS_PASSWORD:-}" ] && [ -f "/run/secrets/redis_password" ]; then
    REDIS_PASSWORD=$(cat /run/secrets/redis_password)
    if [ -z "$REDIS_PASSWORD" ]; then
        printf '[redis] ERROR: Docker secret redis_password is empty\n' >&2
        exit 1
    fi
    printf '[redis] Using password from Docker file secret\n' >&2
fi

# ────────────────────────────────────────────────────────────────────
# Render config into the runtime dir
# ────────────────────────────────────────────────────────────────────
# A bind-mounted /etc/redis/redis.conf is used as provided; otherwise the baked
# template is rendered.
umask 077
mkdir -p "${RUN_DIR}"
rm -f /tmp/redis_password
if [ -f "/etc/redis/redis.conf" ]; then
    cp /etc/redis/redis.conf "${CONF}"
else
    envsubst < /etc/redis/redis.conf.tpl > "${CONF}"
fi

_conf_get() { awk -v k="$1" '$1 == k { v = $2 } END { print v }' "${CONF}"; }
_tls_copy() {
    _src="$(_conf_get "$1")"
    [ -z "$2" ] || _src="$2"
    [ -n "${_src}" ] && [ -f "${_src}" ] || return 0
    cp "${_src}" "${RUN_DIR}/tls/$3"
    sed -i "s|^$1[[:space:]].*|$1 ${RUN_DIR}/tls/$3|" "${CONF}"
}
mkdir -p "${RUN_DIR}/tls"
if [ -f "/run/secrets/redis_tls_cert" ] && [ -f "/run/secrets/redis_tls_key" ] && [ -f "/run/secrets/internal_ca_cert" ]; then
    _tls_copy tls-cert-file /run/secrets/redis_tls_cert cert.pem
    _tls_copy tls-key-file /run/secrets/redis_tls_key key.pem
    _tls_copy tls-ca-cert-file /run/secrets/internal_ca_cert ca.pem
    printf '[redis] TLS certificates copied from Docker secrets\n' >&2
else
    _tls_copy tls-cert-file "" cert.pem
    _tls_copy tls-key-file "" key.pem
    _tls_copy tls-ca-cert-file "" ca.pem
fi

printf 'unixsocket %s/redis.sock\nunixsocketperm 700\n' "${RUN_DIR}" >> "${CONF}"

if [ -n "${REDIS_PASSWORD:-}" ]; then
    printf 'user default on #%s ~* &* +@all\n' \
        "$(printf '%s' "${REDIS_PASSWORD}" | sha256sum | cut -d' ' -f1)" >> "${CONF}"
    printf '%s' "${REDIS_PASSWORD}" > /tmp/redis_password
else
    printf '[redis] WARNING: No Redis password configured — requirepass disabled. Not for production use.\n' >&2
fi
unset REDIS_PASSWORD

chown -R redis:redis "${RUN_DIR}"

exec su-exec redis redis-server "${CONF}"
