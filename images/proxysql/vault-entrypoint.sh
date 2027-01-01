#!/bin/sh
# infra/proxysql/vault-entrypoint.sh
#
# Vault-aware entrypoint for the ProxySQL container.
#
# Fetches three credentials from Vault (class-as-mount layout):
#   secrets/app/proxysql/admin.password   → PROXYSQL_ADMIN_PASSWORD
#   secrets/app/proxysql/monitor.password → PROXYSQL_MONITOR_PASSWORD
#   secrets/app/mariadb/app.password      → MARIADB_PASSWORD (read from MariaDB's
#       canonical path, not duplicated under app/proxysql)
#
# Pre-populate in Vault before starting:
#   vault kv put secrets/app/proxysql/admin   password=<value>
#   vault kv put secrets/app/proxysql/monitor password=<value>
#   # The MariaDB app password is owned by the mariadb-primary entrypoint:
#   vault kv put secrets/app/mariadb/app      password=<value>
#
# Writes /tmp/.proxysql_admin_pass (mode 0600) so the healthcheck CMD-SHELL
# can authenticate without a Docker secret or a plain-text env var, since
# CMD-SHELL runs in a separate process and cannot read env vars set here.
#
# Graceful degradation: if Vault is unreachable but env vars are already set
# (e.g. dev without Vault), logs a warning and continues with those values.

set -e

log()  { printf '[proxysql-vault] %s\n' "$*"; }
warn() { printf '[proxysql-vault] WARNING: %s\n' "$*" >&2; }
die()  { printf '[proxysql-vault] ERROR: %s\n' "$*" >&2; exit 1; }

# ── Vault fetch ───────────────────────────────────────────────────────────────
if [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ]; then
    _vault_fetch() {
        # $1=mount $2=path $3=field
        printf 'X-Vault-Token: %s\n' "${VAULT_TOKEN}" | curl -sf \
             -H @- \
             --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
             "${VAULT_ADDR}/v1/${1}/data/${2}" \
            | jq -r ".data.data.${3} // empty"
    }
    # three separate paths, one credential per path. MariaDB's app password
    # is read from `secrets/app/mariadb/app` so it stays single-sourced.
    _MOUNT="${VAULT_MOUNT_SECRETS:-secrets}"

    _admin_pass="$(_vault_fetch "${_MOUNT}" "app/proxysql/admin"   "password" 2>/dev/null || true)"
    _mon_pass="$(  _vault_fetch "${_MOUNT}" "app/proxysql/monitor" "password" 2>/dev/null || true)"
    _app_pass="$(  _vault_fetch "${_MOUNT}" "app/mariadb/app"      "password" 2>/dev/null || true)"

    if [ -n "${_admin_pass}" ]; then
        export PROXYSQL_ADMIN_PASSWORD="${_admin_pass}"
        export PROXYSQL_MONITOR_PASSWORD="${_mon_pass}"
        export MARIADB_PASSWORD="${_app_pass}"
        log "Credentials loaded from Vault."
    elif [ -z "${PROXYSQL_ADMIN_PASSWORD:-}" ]; then
        die "Credentials absent from Vault (${_MOUNT}/app/proxysql/{admin,monitor}, ${_MOUNT}/app/mariadb/app) and PROXYSQL_ADMIN_PASSWORD env var is unset."
    else
        warn "Vault fetch returned no data; using credentials from environment."
    fi
else
    warn "VAULT_ADDR or VAULT_TOKEN not set — using env var credentials."
    [ -n "${PROXYSQL_ADMIN_PASSWORD:-}" ] || \
        die "PROXYSQL_ADMIN_PASSWORD is required but not set."
fi

# ── Resolve user defaults ─────────────────────────────────────────────────────
export PROXYSQL_ADMIN_USER="${PROXYSQL_ADMIN_USER:-proxyadmin}"
export PROXYSQL_MONITOR_USER="${PROXYSQL_MONITOR_USER:-proxysql_monitor}"
export MARIADB_USER="${MARIADB_USER:-app}"
# Replica hostgroup max_replication_lag is env-driven
# with a 2 s default so ProxySQL SHUNS the replica when it's lagging beyond
# what the app can tolerate (or when Seconds_Behind_Master is NULL because
# the IO thread is broken). Previously hardcoded to 1 in the template with
# no way to tune without rebuilding the image.
export PROXYSQL_MAX_REPLICATION_LAG="${PROXYSQL_MAX_REPLICATION_LAG:-2}"

# ── Stats account ─────────────────────────────────────────────────────────────
PROXYSQL_STATS_PASSWORD="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
[ "${#PROXYSQL_STATS_PASSWORD}" -eq 48 ] || die "could not generate the ProxySQL stats password."
export PROXYSQL_STATS_PASSWORD

# ── Write admin credentials for healthcheck ──────────────────────────────────
# CMD-SHELL healthchecks run in a separate process and cannot read env vars
# set by this entrypoint script. Write a 0600 client option file so mysqladmin
# authenticates as the configured admin user without a password in argv.
umask 077
printf '%s' "${PROXYSQL_ADMIN_PASSWORD}" > /tmp/.proxysql_admin_pass
printf '[client]\nuser="%s"\npassword="%s"\nhost=127.0.0.1\nport=6032\n' \
    "${PROXYSQL_ADMIN_USER}" "$(printf '%s' "${PROXYSQL_ADMIN_PASSWORD}" | sed 's/\\/\\\\/g')" \
    > /tmp/.proxysql-healthcheck.cnf
chmod 0600 /tmp/.proxysql_admin_pass /tmp/.proxysql-healthcheck.cnf

# ── Client-port TLS ──────────────────────────────────────────────────
# ProxySQL reads the certificate it offers on 6033 and 6032 from its datadir, and makes its own
# self-signed one when the files are missing. Install the internal CA's certificate in its place,
# so the api and workers can verify it. Copied on every start: a renewed certificate takes effect
# when the container restarts, and a stale self-signed pair from an older start is replaced.
# Missing certificate files with TLS required: refuse to start, since no client could verify the
# self-signed fallback and the app user is refused without TLS.
_DATADIR="${PROXYSQL_DATADIR:-/var/lib/proxysql}"
if [ -r "${PROXYSQL_FRONTEND_CERT}" ] && [ -r "${PROXYSQL_FRONTEND_KEY}" ] && [ -r "${PROXYSQL_TLS_CA}" ]; then
    cp "${PROXYSQL_FRONTEND_CERT}" "${_DATADIR}/proxysql-cert.pem"
    cp "${PROXYSQL_FRONTEND_KEY}"  "${_DATADIR}/proxysql-key.pem"
    cp "${PROXYSQL_TLS_CA}"        "${_DATADIR}/proxysql-ca.pem"
    chmod 0600 "${_DATADIR}/proxysql-key.pem"
    log "Client-port TLS: internal CA certificate installed from ${PROXYSQL_FRONTEND_CERT}."
elif [ "${PROXYSQL_FRONTEND_REQUIRE_TLS}" = "1" ]; then
    die "PROXYSQL_FRONTEND_REQUIRE_TLS=1 but ${PROXYSQL_FRONTEND_CERT}, ${PROXYSQL_FRONTEND_KEY} or ${PROXYSQL_TLS_CA} is missing (cert-gen has not issued the proxysql server certificate)."
else
    warn "Internal CA certificate not found; ProxySQL will offer its own self-signed certificate."
fi

# ── Render config template ────────────────────────────────────────────────────
RENDERED_CONFIG="/tmp/proxysql.cnf"
envsubst < /etc/proxysql/proxysql.cnf.tpl > "${RENDERED_CONFIG}"

RULES=/etc/proxysql/conf.d/query_rules.cnf
[ -f "${RULES}" ] && [ -r "${RULES}" ] || die "query rules file missing or unreadable: ${RULES}"
log "query rules sha256=$(sha256sum < "${RULES}" | cut -d' ' -f1) path=${RULES}"

log "Starting ProxySQL ..."
exec proxysql --config "${RENDERED_CONFIG}" --foreground --initial
