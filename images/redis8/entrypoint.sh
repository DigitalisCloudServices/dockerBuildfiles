#!/bin/sh
set -eu

if [ "${1:-}" != "redis-server" ] || [ "$#" -ne 1 ]; then
  exec "$@"
fi

RUN_DIR="${REDIS_RUNTIME_DIR:-/tmp/redis}"
CONF="${RUN_DIR}/redis.conf"

_wait_for_vault() {
  _delay=2
  printf '[redis8] Waiting for Vault at %s ...\n' "${VAULT_ADDR}" >&2
  while true; do
    _status="$(curl -sf -o /dev/null -w '%{http_code}' \
      --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
      "${VAULT_ADDR}/v1/sys/health" 2>/dev/null || printf '000')"
    case "${_status}" in
      200|429|473)
        printf '[redis8] Vault ready (HTTP %s).\n' "${_status}" >&2
        return 0
        ;;
      *)
        printf '[redis8] Vault not ready (HTTP %s) — retrying in %ds...\n' "${_status}" "${_delay}" >&2
        sleep "${_delay}"
        _delay=$(( _delay < 30 ? _delay * 2 : 30 ))
        ;;
    esac
  done
}

if [ -z "${REDIS_PASSWORD:-}" ] && [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ]; then
  # shellcheck source=shared/vault-fetch.sh
  . /usr/local/lib/vault-fetch.sh
  _VAULT_SVC=redis8
  [ "${VAULT_WAIT_TIMEOUT_S:-120}" = "0" ] || _wait_for_vault
  vault_secrets_load "REDIS_PASSWORD ${VAULT_MOUNT_SECRETS:-secrets} app/redis password warn"
  if [ -z "${REDIS_PASSWORD:-}" ]; then
    printf '[redis8] ERROR: Redis password not found in Vault — refusing to start.\n' >&2
    exit 1
  fi
  printf '[redis8] Password loaded from Vault.\n' >&2
fi

if [ -z "${REDIS_PASSWORD:-}" ] && [ -f /run/secrets/redis_password ]; then
  REDIS_PASSWORD="$(cat /run/secrets/redis_password)"
  [ -n "${REDIS_PASSWORD}" ] || { printf '[redis8] ERROR: Docker secret redis_password is empty\n' >&2; exit 1; }
  printf '[redis8] Using password from Docker file secret.\n' >&2
fi

umask 077
mkdir -p "${RUN_DIR}"
# A restart finds the directory as the last start left it: redis-owned and 0700, which root
# cannot enter without DAC_OVERRIDE. Take it back before touching anything inside. Busybox
# chown -R enters a directory before it changes it, so each level is reclaimed top-down first.
chown root:root "${RUN_DIR}"
[ ! -d "${RUN_DIR}/tls" ] || chown root:root "${RUN_DIR}/tls"
chown -R root:root "${RUN_DIR}"
rm -f "${RUN_DIR}/.auth"

if [ -n "${REDIS_PASSWORD:-}" ]; then
  REDIS_DEFAULT_USER_AUTH="on #$(printf '%s' "${REDIS_PASSWORD}" | sha256sum | cut -d' ' -f1)"
  printf '%s' "${REDIS_PASSWORD}" > "${RUN_DIR}/.auth"
elif [ "${REDIS_REQUIRE_PASSWORD:-true}" = "true" ]; then
  printf '[redis8] ERROR: no password from Vault, /run/secrets/redis_password or REDIS_PASSWORD (set REDIS_REQUIRE_PASSWORD=false for dev).\n' >&2
  exit 1
else
  printf '[redis8] WARNING: no password configured — default user is nopass. Not for production use.\n' >&2
  REDIS_DEFAULT_USER_AUTH="on nopass"
fi
unset REDIS_PASSWORD
export REDIS_DEFAULT_USER_AUTH REDIS_RUNTIME_DIR="${RUN_DIR}"

# shellcheck disable=SC2016
envsubst '${REDIS_RUNTIME_DIR} ${REDIS_IO_THREADS} ${REDIS_MAXMEMORY} ${REDIS_IDLE_TIMEOUT} ${REDIS_DEFAULT_USER_AUTH}' \
  < /etc/redis/redis.conf.tpl > "${CONF}"
unset REDIS_DEFAULT_USER_AUTH

_tls_src() {
  if [ -f "/run/secrets/$1" ]; then printf '%s' "/run/secrets/$1"; else printf '%s' "$2"; fi
}
TLS_CERT="$(_tls_src redis_tls_cert "${REDIS_TLS_CERT_FILE}")"
TLS_KEY="$(_tls_src redis_tls_key "${REDIS_TLS_KEY_FILE}")"
TLS_CA="$(_tls_src internal_ca_cert "${REDIS_TLS_CA_FILE}")"

if [ "${REDIS_TLS}" != "off" ] && [ -f "${TLS_CERT}" ] && [ -f "${TLS_KEY}" ] && [ -f "${TLS_CA}" ]; then
  mkdir -p "${RUN_DIR}/tls"
  cp "${TLS_CERT}" "${RUN_DIR}/tls/server.crt"
  cp "${TLS_KEY}" "${RUN_DIR}/tls/server.key"
  cp "${TLS_CA}" "${RUN_DIR}/tls/ca.crt"
  cat >> "${CONF}" <<EOF
port 0
tls-port ${REDIS_TLS_PORT}
tls-cert-file ${RUN_DIR}/tls/server.crt
tls-key-file ${RUN_DIR}/tls/server.key
tls-ca-cert-file ${RUN_DIR}/tls/ca.crt
tls-auth-clients yes
tls-protocols "TLSv1.3"
tls-ciphers ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256
tls-ciphersuites TLS_AES_256_GCM_SHA384:TLS_AES_128_GCM_SHA256
tls-groups X25519MLKEM768:SecP384r1MLKEM1024/X25519:prime256v1
EOF
  printf '[redis8] TLS enabled on port %s (mutual TLS).\n' "${REDIS_TLS_PORT}" >&2
elif [ "${REDIS_TLS}" = "required" ]; then
  printf '[redis8] ERROR: REDIS_TLS=required but cert/key/CA not found (%s, %s, %s).\n' "${TLS_CERT}" "${TLS_KEY}" "${TLS_CA}" >&2
  exit 1
else
  printf '[redis8] WARNING: TLS disabled — plaintext on port 6379. Not for production use.\n' >&2
  printf 'port 6379\n' >> "${CONF}"
fi

if ls /etc/redis/conf.d/*.conf > /dev/null 2>&1; then
  printf 'include /etc/redis/conf.d/*.conf\n' >> "${CONF}"
fi

# The whole runtime dir, .auth included, belongs to redis: the healthcheck runs as redis too,
# because under cap_drop: [ALL] root cannot enter a 0700 directory it does not own.
# .auth holds only the password the server already checks against.
chown -R redis:redis "${RUN_DIR}"

exec su-exec redis redis-server "${CONF}"
