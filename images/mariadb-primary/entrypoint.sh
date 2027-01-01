#!/bin/sh
# db-entrypoint.sh — MariaDB primary startup
#
# Secret loading priority:
#   1. Vault mode        (VAULT_ADDR + VAULT_TOKEN set): fetches from HashiCorp Vault
#   2. Docker secrets    (/run/secrets/* files present): loads from Docker secrets
#   3. Standalone mode   (neither available): generates credentials locally
#
# A Vault-configured environment that cannot reach Vault fails hard — it never
# falls back to Docker secrets or standalone, preventing accidental credential
# regeneration on a transient Vault outage.
set -eu

VAULT_ADDR="${VAULT_ADDR:-}"
VAULT_TOKEN="${VAULT_TOKEN:-}"
# class-as-mount taxonomy — InnoDB key lives in `crypto/`, passwords in `secrets/`.
# The legacy `secret/` mount is disabled after migration and config/app/mariadb no longer
# holds the password fields; both old defaults are removed deliberately.
VAULT_MOUNT_CRYPTO="${VAULT_MOUNT_CRYPTO:-crypto}"
VAULT_MOUNT_SECRETS="${VAULT_MOUNT_SECRETS:-secrets}"
VAULT_SECRET_PATH_INNODB="${VAULT_SECRET_PATH_INNODB:-app/mariadb/innodb-key}"
VAULT_SECRET_PATH_MARIADB_ROOT="${VAULT_SECRET_PATH_MARIADB_ROOT:-app/mariadb/root}"
VAULT_SECRET_PATH_MARIADB_APP="${VAULT_SECRET_PATH_MARIADB_APP:-app/mariadb/app}"
VAULT_SECRET_PATH_MARIADB_REPLICATION="${VAULT_SECRET_PATH_MARIADB_REPLICATION:-app/mariadb/replication}"
# fold the mariadb-sync sidecar's job into the primary's own entrypoint.
# Monitor password used by ProxySQL is now fetched here and reconciled after
# mysqld comes up (see reconciler block below).
VAULT_SECRET_PATH_PROXYSQL_MONITOR="${VAULT_SECRET_PATH_PROXYSQL_MONITOR:-app/proxysql/monitor}"

_SG_SVC=mariadb-primary
_DS_SVC=mariadb-primary
. /usr/local/lib/vault-fetch.sh
. /usr/local/lib/docker-secrets.sh
. /usr/local/lib/self-generate.sh
. /usr/local/lib/long-query-time.sh
_DBENC_SVC=mariadb-primary
. /usr/local/lib/db-encryption.sh

_wait_for_vault() {
    _delay=2
    printf '[mariadb-primary] Waiting for Vault at %s ...\n' "${VAULT_ADDR}" >&2
    while true; do
        _status="$(curl -sf -o /dev/null -w '%{http_code}' \
            --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
            "${VAULT_ADDR}/v1/sys/health" 2>/dev/null || printf '000')"
        case "${_status}" in
            200|429|473)
                printf '[mariadb-primary] Vault ready (HTTP %s).\n' "${_status}" >&2
                return 0
                ;;
            *)
                printf '[mariadb-primary] Vault not ready (HTTP %s) — retrying in %ds...\n' \
                    "${_status}" "${_delay}" >&2
                sleep "${_delay}"
                _delay=$(( _delay < 30 ? _delay * 2 : 30 ))
                ;;
        esac
    done
}

# ── Mode selection ─────────────────────────────────────────────────────────────
if [ -n "${VAULT_ADDR}" ] && [ -n "${VAULT_TOKEN}" ]; then
    _SECRET_MODE=vault
    echo "[mariadb-primary] Using Vault for secrets (${VAULT_ADDR})"
elif docker_secrets_available; then
    _SECRET_MODE=docker
    echo "[mariadb-primary] Using Docker secrets from /run/secrets/"
else
    _SECRET_MODE=standalone
    echo "[mariadb-primary] WARN: Using standalone mode (self-generated credentials)"
    echo "[mariadb-primary] WARN: This is not recommended for production use"
fi

if [ "${_SECRET_MODE}" = "vault" ] && [ "${VAULT_WAIT_TIMEOUT_S:-120}" != "0" ]; then
    _wait_for_vault
fi

# ── Encryption at rest: decide from MARIADB_ENCRYPTION + data dir state ───────
dbenc_decide /var/lib/mysql || exit 1

mkdir -p /etc/mysql/encryption
rm -f /etc/mysql/encryption/keyfile
if [ "${DBENC_EFFECTIVE}" = "on" ]; then
    _old_umask="$(umask)"
    umask 077
    case "${_SECRET_MODE}" in
        vault)
            echo "[mariadb-primary] Fetching InnoDB keyfile from Vault..."
            vault_secrets_load \
                "INNODB_KEYFILE ${VAULT_MOUNT_CRYPTO} ${VAULT_SECRET_PATH_INNODB} keyfile file:/etc/mysql/encryption/keyfile" \
                || dbenc_refuse "encryption is required but the key could not be read from Vault (${VAULT_MOUNT_CRYPTO}/${VAULT_SECRET_PATH_INNODB}, field keyfile)"
            echo "[mariadb-primary] InnoDB keyfile written from Vault"
            ;;
        docker)
            docker_secrets_load_innodb \
                || dbenc_refuse "encryption is required but /run/secrets/mariadb_encryption_key is missing or invalid"
            printf '1;%s\n' "${INNODB_KEY}" > /etc/mysql/encryption/keyfile
            unset INNODB_KEY
            ;;
        standalone)
            if [ -s /var/lib/mysql/.innodb_encryption_key ] || { [ "${DBENC_DETECTED}" = "no" ] && [ "${MARIADB_ENCRYPTION_KEY_GENERATE:-0}" = "1" ]; }; then
                selfgen_innodb_key /var/lib/mysql/.innodb_encryption_key
                printf '1;%s\n' "${INNODB_KEY}" > /etc/mysql/encryption/keyfile
                unset INNODB_KEY
            elif [ "${DBENC_DETECTED}" = "yes" ]; then
                dbenc_refuse "the data dir is encrypted (${DBENC_EVIDENCE}) but no key is available (no Vault, no /run/secrets/mariadb_encryption_key, no /var/lib/mysql/.innodb_encryption_key)"
            else
                dbenc_refuse "MARIADB_ENCRYPTION=on needs a key: use Vault (${VAULT_MOUNT_CRYPTO}/${VAULT_SECRET_PATH_INNODB}) or /run/secrets/mariadb_encryption_key. Set MARIADB_ENCRYPTION_KEY_GENERATE=1 only for throwaway dev data (the generated key is stored next to the data)"
            fi
            ;;
    esac
    umask "${_old_umask}"
    dbenc_validate_keyfile /etc/mysql/encryption/keyfile || dbenc_refuse "invalid encryption key"
    chown mysql:mysql /etc/mysql/encryption/keyfile
    chmod 600 /etc/mysql/encryption/keyfile
fi

# ── Fetch or generate passwords ───────────────────────────────────────────────
case "${_SECRET_MODE}" in
    vault)
        echo "[mariadb-primary] Fetching MariaDB passwords from Vault..."
        # each role is now its own KV path with a single `password` field.
        # `secrets/app/mariadb/{root,app,replication}` replaces the single
        # `config/app/mariadb` entry that previously held all three fields.
        vault_secrets_load \
            "MARIADB_ROOT_PASSWORD        ${VAULT_MOUNT_SECRETS} ${VAULT_SECRET_PATH_MARIADB_ROOT}        password required" \
            "MARIADB_PASSWORD             ${VAULT_MOUNT_SECRETS} ${VAULT_SECRET_PATH_MARIADB_APP}         password required" \
            "MARIADB_REPLICATION_PASSWORD ${VAULT_MOUNT_SECRETS} ${VAULT_SECRET_PATH_MARIADB_REPLICATION} password required" \
            "MARIADB_MONITOR_PASSWORD     ${VAULT_MOUNT_SECRETS} ${VAULT_SECRET_PATH_PROXYSQL_MONITOR}    password required"
        echo "[mariadb-primary] MariaDB passwords fetched from Vault"
        ;;
    docker)
        docker_secrets_load_passwords
        ;;
    standalone)
        selfgen_passwords MARIADB_ROOT_PASSWORD MARIADB_PASSWORD MARIADB_REPLICATION_PASSWORD
        ;;
esac

# Export passwords for MariaDB entrypoint and healthcheck.sh

unset MARIADB_ROOT_PASSWORD_FILE MARIADB_PASSWORD_FILE MARIADB_REPLICATION_PASSWORD_FILE

# ── ProxySQL monitor init password ─────────────────────────────────────────────
# Substituted into 000a_proxysql_monitor_grants.sql by run_migrations.sh.
# Must satisfy simple_password_check (≥16 chars, ≥1 digit).
# openssl rand -hex 16 produces 32 hex chars and always contains digits.
# The real password is set by Vault sync (ALTER USER) after first-boot init;
# this value is only used to create the user during docker-entrypoint-initdb.d.
PROXYSQL_MONITOR_INIT_PW="$(openssl rand -hex 16)"
export PROXYSQL_MONITOR_INIT_PW

# ── TLS certs ─────────────────────────────────────────────────────────────────
case "${_SECRET_MODE}" in
    vault)
        # tls_certs volume is :ro and keys are 600 root:root; copy to container layer
        # and set mysql ownership so mariadbd can read after privilege drop.
        mkdir -p /etc/mysql/ssl
        cp /certs/ca/ca.crt          /etc/mysql/ssl/ca.crt
        cp /certs/mariadb/server.crt /etc/mysql/ssl/server.crt
        cp /certs/mariadb/server.key /etc/mysql/ssl/server.key
        chown mysql:mysql /etc/mysql/ssl/ca.crt /etc/mysql/ssl/server.crt /etc/mysql/ssl/server.key
        chmod 644 /etc/mysql/ssl/ca.crt /etc/mysql/ssl/server.crt
        chmod 600 /etc/mysql/ssl/server.key
        echo "[mariadb-primary] TLS certs copied from Vault volume"
        ;;
    docker)
        docker_secrets_load_tls
        ;;
    standalone)
        selfgen_tls /var/lib/mysql/ssl mariadb-primary
        ;;
esac

# ── Add internal CA to system trust store ─────────────────────────────────────
# This allows MariaDB client tools (mariadb-dump, mariadb, etc.) to verify
# server certificates signed by our internal CA without ssl-verify-server-cert=FALSE.
# Debian/Ubuntu (11.8 base) or RHEL/UBI (12.3 base).
if [ -f /etc/mysql/ssl/ca.crt ]; then
    if [ -d /usr/local/share/ca-certificates ]; then
        cp /etc/mysql/ssl/ca.crt /usr/local/share/ca-certificates/mariadb-internal-ca.crt
        update-ca-certificates --fresh >/dev/null 2>&1
    else
        cp /etc/mysql/ssl/ca.crt /etc/pki/ca-trust/source/anchors/mariadb-internal-ca.crt
        update-ca-trust extract >/dev/null 2>&1
    fi
    echo "[mariadb-primary] Internal CA added to system trust store"
fi

# ── Render MariaDB config from template ───────────────────────────────────────
normalise_long_query_time
if [ -f /etc/mysql/conf.d/db-primary.cnf.tpl ]; then
    envsubst '${MARIADB_MAX_CONNECTIONS} ${MARIADB_PERFORMANCE_SCHEMA} ${MARIADB_EXPIRE_LOGS_DAYS} ${MARIADB_MAX_BINLOG_SIZE} ${MARIADB_LONG_QUERY_TIME}' \
        < /etc/mysql/conf.d/db-primary.cnf.tpl \
        > /etc/mysql/conf.d/db-primary.cnf
    chown mysql:mysql /etc/mysql/conf.d/db-primary.cnf
fi
dbenc_apply_conf /usr/local/share/mariadb/db-encryption.cnf
if [ "${DBENC_EFFECTIVE}" = "on" ]; then
    dbenc_write_marker /var/lib/mysql
fi

# ── post-start user-password reconciliation ─────────────────────────────
# Absorbs the standalone mariadb-sync container's job. On first boot the official
# entrypoint (docker-entrypoint.sh) creates users from the MARIADB_* env vars —
# ALTER is a no-op. On every subsequent boot the on-disk users retain whatever
# password they had when the datadir was initialised; this reconciler updates
# them to match the current Vault-fetched values so rotation drift heals on
# restart without needing a separate sidecar.
#
# Runs as a detached subshell so it does not block mysqld startup. It waits for
# the real server (TCP listener up; the init/upgrade temp server has
# --skip-networking), on the socket the server config actually uses. Only
# passwords supplied by Vault or Docker secrets are reconciled; standalone
# self-generated values never overwrite the database. Root is done last, keeps
# unix_socket as an alternative for the container's root user so a rotated root
# password can always be applied, and is verified with the new password.
if [ "${_SECRET_MODE}" != "standalone" ] && [ -n "${MARIADB_ROOT_PASSWORD:-}" ]; then
    _rc_cfg="$(mariadbd-real --verbose --help 2>/dev/null || true)"
    _rc_sock="$(printf '%s\n' "${_rc_cfg}" | awk '$1 == "socket" { print $2; exit }')"
    _rc_port="$(printf '%s\n' "${_rc_cfg}" | awk '$1 == "port" { print $2; exit }')"
    _rc_sock="${_rc_sock:-/run/mysqld/mysqld.sock}"
    _rc_port="${_rc_port:-3306}"
    unset _rc_cfg
    (
        _log() { echo "[mariadb-primary] reconcile: $*" >&2; }
        _q() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e "s/'/\\\\'/g"; }
        _hexport="$(printf ':%04X ' "${_rc_port}")"
        _listening() { cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | grep -q "${_hexport}[0-9A-F:]* 0A "; }
        _pw_sql() { MYSQL_PWD="${MARIADB_ROOT_PASSWORD}" mariadb --protocol=socket --socket="${_rc_sock}" -uroot -N -B "$@"; }
        _sk_sql() { env -u MYSQL_PWD mariadb --protocol=socket --socket="${_rc_sock}" -uroot -N -B "$@"; }
        _sql=""
        _i=0
        while [ "${_i}" -lt "${MARIADB_RECONCILE_WAIT_S:-900}" ]; do
            if _listening; then
                if _pw_sql -e 'SELECT 1' >/dev/null 2>&1; then _sql=_pw_sql; break; fi
                if _sk_sql -e 'SELECT 1' >/dev/null 2>&1; then _sql=_sk_sql; break; fi
            fi
            sleep 2
            _i=$((_i + 2))
        done
        if [ -z "${_sql}" ]; then
            _log "WARN: could not log in as root on ${_rc_sock} (neither the supplied root password nor socket auth worked) within ${MARIADB_RECONCILE_WAIT_S:-900} s; passwords not reconciled"
            exit 0
        fi
        _changed=""
        _skipped=""
        _alter() {
            _a_user="$1"; _a_pw="$2"; _a_root="${3:-}"
            if [ -z "${_a_pw}" ]; then
                _skipped="${_skipped} ${_a_user}(no password supplied)"
                return 0
            fi
            _a_qpw="$(_q "${_a_pw}")"
            _a_quser="$(_q "${_a_user}")"
            _a_rows="$(printf '%s;\n' "SELECT host, IF(JSON_VALUE(priv, '$.authentication_string') = PASSWORD('${_a_qpw}') OR JSON_VALUE(priv, '$.auth_or[0].authentication_string') = PASSWORD('${_a_qpw}'), 1, 0), IF(JSON_SEARCH(priv, 'one', 'unix_socket', NULL, '$.auth_or[*].plugin') IS NULL, 0, 1) FROM mysql.global_priv WHERE user = '${_a_quser}'" | "${_sql}" 2>/dev/null)" || {
                _log "WARN: could not read accounts for ${_a_user}"
                return 0
            }
            if [ -z "${_a_rows}" ]; then
                _log "WARN: account ${_a_user} does not exist, so its password was not reconciled"
                return 0
            fi
            printf '%s\n' "${_a_rows}" > "${_rc_tmp}"
            while IFS="$(printf '\t')" read -r _a_host _a_same _a_sock; do
                _a_qhost="$(_q "${_a_host}")"
                if [ -n "${_a_root}" ] && [ "${_a_host}" = "localhost" ]; then
                    [ "${_a_same}" = "1" ] && [ "${_a_sock}" = "1" ] && continue
                    _a_stmt="ALTER USER IF EXISTS '${_a_quser}'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('${_a_qpw}') OR unix_socket"
                else
                    [ "${_a_same}" = "1" ] && continue
                    _a_stmt="ALTER USER IF EXISTS '${_a_quser}'@'${_a_qhost}' IDENTIFIED BY '${_a_qpw}'"
                fi
                if printf '%s;\n' "${_a_stmt}" | "${_sql}" 2>/dev/null; then
                    _changed="${_changed} ${_a_user}@${_a_host}"
                else
                    _log "WARN: ALTER USER failed for ${_a_user}@${_a_host}"
                fi
            done < "${_rc_tmp}"
        }
        _rc_tmp="$(mktemp)"
        _alter "${MARIADB_USER:-app}" "${MARIADB_PASSWORD:-}"
        _alter "${MARIADB_REPLICATION_USER:-replicator}" "${MARIADB_REPLICATION_PASSWORD:-}"
        _alter "${MARIADB_MONITOR_USER:-proxysql_monitor}" "${MARIADB_MONITOR_PASSWORD:-}"
        _alter root "${MARIADB_ROOT_PASSWORD}" root
        rm -f "${_rc_tmp}"
        if MYSQL_PWD="${MARIADB_ROOT_PASSWORD}" gosu mysql mariadb --protocol=socket --socket="${_rc_sock}" -uroot -e 'SELECT 1' >/dev/null 2>&1; then
            _log "root password verified"
        else
            _log "ERROR: root password could not be verified after reconcile; root@localhost keeps socket auth for the container's root user"
        fi
        _log "changed:${_changed:- none}"
        [ -n "${_skipped}" ] && _log "skipped:${_skipped}"
        exit 0
    ) &
fi

# ── Delegate to official MariaDB entrypoint ────────────────────────────────────
exec docker-entrypoint.sh "$@"
