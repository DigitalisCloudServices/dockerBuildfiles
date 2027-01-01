#!/bin/sh
# OpenTelemetry Collector — Vault-aware entrypoint wrapper.
#
# Fetches NR_LICENSE_KEY from Vault at ${VAULT_MOUNT_SECRETS}/external/newrelic
# field license_key, exports it, then execs the collector. The collector
# config (infra/otel-collector/config.yaml) references ${env:NR_LICENSE_KEY}
# in the otlphttp/newrelic exporter's api-key header.
#
# Graceful degradation: if Vault is unreachable AND NR_LICENSE_KEY is already
# set (e.g. set in compose .env as the Phase 1 fallback), keeps the existing
# value. If both absent, the otlphttp exporter will fail to authenticate at
# runtime and traces will be dropped (no impact on application traffic).

set -e

_VAULT_SVC="otel-collector"
# shellcheck source=shared/vault-fetch.sh
. /usr/local/lib/vault-fetch.sh

_wait_for_vault() {
    _delay=2
    printf '[otel-collector] Waiting for Vault at %s ...\n' "${VAULT_ADDR}" >&2
    while true; do
        _status="$(curl -sf -o /dev/null -w '%{http_code}' \
            --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
            "${VAULT_ADDR}/v1/sys/health" 2>/dev/null || printf '000')"
        case "${_status}" in
            200|429|473)
                printf '[otel-collector] Vault ready (HTTP %s).\n' "${_status}" >&2
                return 0
                ;;
            *)
                printf '[otel-collector] Vault not ready (HTTP %s) — retrying in %ds...\n' \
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
    printf '[otel-collector] Fetching secrets from Vault (%s)\n' "${VAULT_ADDR:-unset}" >&2
    # New Relic license key is a vendor credential — moves from
    # config/app/newrelic → secrets/external/newrelic (field unchanged).
    vault_secrets_load \
        "NR_LICENSE_KEY  ${VAULT_MOUNT_SECRETS:-secrets} external/newrelic license_key warn"
fi

[ $# -eq 0 ] && set -- /usr/local/bin/otelcol-contrib --config=/etc/otelcol-contrib/config.yaml

printf '[otel-collector] Starting: %s\n' "$*" >&2
exec "$@"
