#!/bin/sh
# db-entrypoint.sh — MariaDB replica startup
#
# Vault mode  (VAULT_ADDR + VAULT_TOKEN set): fetches InnoDB key, passwords,
#             and TLS certs from HashiCorp Vault; replication uses mTLS.
# Standalone  (either var absent): generates credentials and self-signed TLS
#             locally; replication uses SSL transport without cert verification.
#
# A Vault-configured environment that cannot reach Vault fails hard — no
# fallback to standalone.
set -eu

VAULT_ADDR="${VAULT_ADDR:-}"
VAULT_TOKEN="${VAULT_TOKEN:-}"
# class-as-mount taxonomy — InnoDB key lives in `crypto/`, passwords in `secrets/`.
# The replica reads root + replication; it does NOT read the app password (per the
# new mariadb-replica-policy.hcl that no longer inherits primary grants).
VAULT_MOUNT_CRYPTO="${VAULT_MOUNT_CRYPTO:-crypto}"
VAULT_MOUNT_SECRETS="${VAULT_MOUNT_SECRETS:-secrets}"
VAULT_SECRET_PATH_INNODB="${VAULT_SECRET_PATH_INNODB:-app/mariadb/innodb-key}"
VAULT_SECRET_PATH_MARIADB_ROOT="${VAULT_SECRET_PATH_MARIADB_ROOT:-app/mariadb/root}"
VAULT_SECRET_PATH_MARIADB_REPLICATION="${VAULT_SECRET_PATH_MARIADB_REPLICATION:-app/mariadb/replication}"

MARIADB_SERVER_ID="${MARIADB_SERVER_ID:-2}"
PRIMARY_HOST="${MARIADB_PRIMARY_HOST:-mariadb-primary}"
REPL_USER="${MARIADB_REPLICATION_USER:-replicator}"

# Local admin ops go over the mariadb Unix socket, not `-h127.0.0.1`.
# The root grant only exists as `root@localhost` (socket only) — there is no
# `root@127.0.0.1` unless something has explicitly created it, and neither the
# official docker-entrypoint first-init path nor the primary's `mysql.user`
# (which a seeded replica inherits) creates one. Using TCP causes ERROR 1045
# "Access denied for user 'root'@'127.0.0.1'" that reads like a bad password
# but is actually a missing user. `MARIADB_SOCK` lets tests point elsewhere.
SOCK="${MARIADB_SOCK:-/run/mysqld/mysqld.sock}"
_root_sql() { MYSQL_PWD="${ROOT_PASS}" mariadb --socket="${SOCK}" -uroot "$@"; }

_SG_SVC=mariadb-replica
. /usr/local/lib/vault-fetch.sh
. /usr/local/lib/self-generate.sh
. /usr/local/lib/long-query-time.sh
_DBENC_SVC=mariadb-replica
. /usr/local/lib/db-encryption.sh

_wait_for_vault() {
    _delay=2
    printf '[mariadb-replica] Waiting for Vault at %s ...\n' "${VAULT_ADDR}" >&2
    while true; do
        _status="$(curl -sf -o /dev/null -w '%{http_code}' \
            --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
            "${VAULT_ADDR}/v1/sys/health" 2>/dev/null || printf '000')"
        case "${_status}" in
            200|429|473)
                printf '[mariadb-replica] Vault ready (HTTP %s).\n' "${_status}" >&2
                return 0
                ;;
            *)
                printf '[mariadb-replica] Vault not ready (HTTP %s) — retrying in %ds...\n' \
                    "${_status}" "${_delay}" >&2
                sleep "${_delay}"
                _delay=$(( _delay < 30 ? _delay * 2 : 30 ))
                ;;
        esac
    done
}

# ── Mode selection ─────────────────────────────────────────────────────────────
if [ -n "${VAULT_ADDR}" ] && [ -n "${VAULT_TOKEN}" ]; then
    _USE_VAULT=true
else
    _USE_VAULT=false
    echo "[mariadb-replica] WARN: VAULT_ADDR/VAULT_TOKEN not set — standalone mode (not for production)"
fi

if [ "${_USE_VAULT}" = "true" ] && [ "${VAULT_WAIT_TIMEOUT_S:-120}" != "0" ]; then
    _wait_for_vault
fi

# ── Encryption at rest: decide from MARIADB_ENCRYPTION + data dir state ───────
# The replica encrypts its own data files independently (row-format replication
# re-encrypts at the replica), so its InnoDB key need not match the primary's.
# A .reseed_requested wipe keeps the decision made here: an encrypted replica
# is re-seeded encrypted.
dbenc_decide /var/lib/mysql || exit 1

mkdir -p /etc/mysql/encryption
rm -f /etc/mysql/encryption/keyfile
if [ "${DBENC_EFFECTIVE}" = "on" ]; then
    _old_umask="$(umask)"
    umask 077
    if [ "${_USE_VAULT}" = "true" ]; then
        echo "[mariadb-replica] Fetching InnoDB keyfile from Vault ..."
        vault_secrets_load \
            "INNODB_KEYFILE ${VAULT_MOUNT_CRYPTO} ${VAULT_SECRET_PATH_INNODB} keyfile file:/etc/mysql/encryption/keyfile" \
            || dbenc_refuse "encryption is required but the key could not be read from Vault (${VAULT_MOUNT_CRYPTO}/${VAULT_SECRET_PATH_INNODB}, field keyfile)"
        echo "[mariadb-replica] InnoDB keyfile written."
    elif [ -s /var/lib/mysql/.innodb_encryption_key ] || { [ "${DBENC_DETECTED}" = "no" ] && [ "${MARIADB_ENCRYPTION_KEY_GENERATE:-0}" = "1" ]; }; then
        selfgen_innodb_key /var/lib/mysql/.innodb_encryption_key
        printf '1;%s\n' "${INNODB_KEY}" > /etc/mysql/encryption/keyfile
        unset INNODB_KEY
    elif [ "${DBENC_DETECTED}" = "yes" ]; then
        dbenc_refuse "the data dir is encrypted (${DBENC_EVIDENCE}) but no key is available (no Vault, no /var/lib/mysql/.innodb_encryption_key)"
    else
        dbenc_refuse "MARIADB_ENCRYPTION=on needs a key from Vault (${VAULT_MOUNT_CRYPTO}/${VAULT_SECRET_PATH_INNODB}). Set MARIADB_ENCRYPTION_KEY_GENERATE=1 only for throwaway dev data (the generated key is stored next to the data)"
    fi
    umask "${_old_umask}"
    dbenc_validate_keyfile /etc/mysql/encryption/keyfile || dbenc_refuse "invalid encryption key"
    # mariadbd runs as `mysql` after gosu drops root, so the keyfile must be
    # readable by that user.
    chown mysql:mysql /etc/mysql/encryption/keyfile
    chmod 600 /etc/mysql/encryption/keyfile
fi

# ── Fetch or generate passwords ───────────────────────────────────────────────
if [ "${_USE_VAULT}" = "true" ]; then
    echo "[mariadb-replica] Fetching MariaDB passwords from Vault ..."
    # root and replication are now separate paths under `secrets/`; the
    # replica is intentionally NOT granted the app password (mariadb-replica-policy.hcl).
    vault_secrets_load \
        "MARIADB_ROOT_PASSWORD        ${VAULT_MOUNT_SECRETS} ${VAULT_SECRET_PATH_MARIADB_ROOT}        password required" \
        "MARIADB_REPLICATION_PASSWORD ${VAULT_MOUNT_SECRETS} ${VAULT_SECRET_PATH_MARIADB_REPLICATION} password required"
    echo "[mariadb-replica] MariaDB passwords fetched."
else
    # If MARIADB_REPLICATION_PASSWORD is not passed via compose it will be generated;
    # ensure the primary uses the same value (pass it explicitly in compose, or read it
    # from the primary's startup logs).
    selfgen_passwords MARIADB_ROOT_PASSWORD "" MARIADB_REPLICATION_PASSWORD
fi

ROOT_PASS="${MARIADB_ROOT_PASSWORD}"
REPL_PASS="${MARIADB_REPLICATION_PASSWORD}"

unset MARIADB_ROOT_PASSWORD_FILE MARIADB_REPLICATION_PASSWORD_FILE

# ── TLS certs ─────────────────────────────────────────────────────────────────
if [ "${_USE_VAULT}" = "true" ]; then
    mkdir -p /etc/mysql/ssl
    cp /certs/ca/ca.crt          /etc/mysql/ssl/ca.crt
    cp /certs/mariadb/server.crt /etc/mysql/ssl/server.crt
    cp /certs/mariadb/server.key /etc/mysql/ssl/server.key
    chown mysql:mysql /etc/mysql/ssl/ca.crt /etc/mysql/ssl/server.crt /etc/mysql/ssl/server.key
    chmod 644 /etc/mysql/ssl/ca.crt /etc/mysql/ssl/server.crt
    chmod 600 /etc/mysql/ssl/server.key
    echo "[mariadb-replica] TLS certs copied to /etc/mysql/ssl/."
else
    selfgen_tls /var/lib/mysql/ssl mariadb-replica
fi

# ── Healthcheck credentials (2026-07-03) ──────────────────────────────────────
# docker-compose.replicas.yml runs `mariadb-admin --defaults-file=.my-healthcheck.cnf`
# as its healthcheck. The official mariadb docker-entrypoint.sh only writes this
# file during first-init (empty data dir path), so a seed-restored or long-lived
# volume never gets one and the healthcheck fails auth. Write it ourselves,
# idempotently, on every boot so the file is guaranteed present. It names the socket:
# healthcheck.sh reads only this file, and the UBI 10 client's built-in default is
# /var/lib/mysql/mysql.sock, not the server's /run/mysqld/mysqld.sock.
mkdir -p /var/lib/mysql
cat > /var/lib/mysql/.my-healthcheck.cnf <<CNF
[client]
user=root
password=${ROOT_PASS}
socket=${SOCK}
CNF
chown mysql:mysql /var/lib/mysql/.my-healthcheck.cnf
chmod 600 /var/lib/mysql/.my-healthcheck.cnf

# ── Inject server_id into config ───────────────────────────────────────────────
cat > /etc/mysql/conf.d/db-server-id.cnf <<CNF
[mariadb]
server_id = ${MARIADB_SERVER_ID}
CNF

# ── Render MariaDB config from template ───────────────────────────────────────
normalise_long_query_time
if [ -f /etc/mysql/conf.d/db-replica.cnf.tpl ]; then
    envsubst '${MARIADB_MAX_CONNECTIONS} ${MARIADB_PERFORMANCE_SCHEMA} ${MARIADB_EXPIRE_LOGS_DAYS} ${MARIADB_MAX_BINLOG_SIZE} ${MARIADB_LONG_QUERY_TIME}' \
        < /etc/mysql/conf.d/db-replica.cnf.tpl \
        > /etc/mysql/conf.d/db-replica.cnf
fi
dbenc_apply_conf /usr/local/share/mariadb/db-encryption.cnf

# ── cold-seed on empty / reseed-requested data dir ─────────────────────
# A resync by hand and the supervisor's errno-1236 path leave the
# .reseed_requested sentinel behind. On next boot we wipe and let seed-restore
# pull the latest encrypted backup archive so replication can bootstrap from a
# known GTID position instead of an empty binlog-pos "0-0-0".
if [ -f /var/lib/mysql/.reseed_requested ]; then
    echo "[mariadb-replica] .reseed_requested sentinel present — wiping data dir before seed."
    rm -rf /var/lib/mysql/* /var/lib/mysql/.[!.]* 2>/dev/null || true
    if [ "${DBENC_EFFECTIVE}" = "on" ] && [ "${_USE_VAULT}" != "true" ]; then
        (umask 077; sed -n 's/^1;//p' /etc/mysql/encryption/keyfile > /var/lib/mysql/.innodb_encryption_key)
    fi
    cat > /var/lib/mysql/.my-healthcheck.cnf <<CNF
[client]
user=root
password=${ROOT_PASS}
socket=${SOCK}
CNF
    chown mysql:mysql /var/lib/mysql/.my-healthcheck.cnf
    chmod 600 /var/lib/mysql/.my-healthcheck.cnf
fi

if [ "${DBENC_EFFECTIVE}" = "on" ]; then
    dbenc_write_marker /var/lib/mysql
fi

if [ ! -f /var/lib/mysql/ibdata1 ] && [ -x /usr/local/bin/seed-restore.sh ]; then
    if find /seed -maxdepth 1 -name '*.tar.gz.enc' -type f 2>/dev/null | grep -q .; then
        echo "[mariadb-replica] Cold seed: data dir empty + archive present — running seed-restore.sh"
        MARIADB_REPLICA_SEED_ARCHIVE="${MARIADB_REPLICA_SEED_ARCHIVE:-/seed/latest.tar.gz.enc}" \
        VAULT_MOUNT_SECRETS="${VAULT_MOUNT_SECRETS}" \
            /usr/local/bin/seed-restore.sh
    else
        echo "[mariadb-replica] No seed archive under /seed — replica will start from empty binlog position 0-0-0."
        echo "[mariadb-replica] This only works if the primary's earliest binlog is still present."
    fi
fi

# ── Replication password rotation (MDP-14 ordering) ─────────────────────────────
# After the primary's reconciler applies a new replicator password from Vault, the
# stored MASTER_PASSWORD is stale and the IO thread gets 1045, so nothing more
# (including the primary's root password change) can replicate. Update the stored
# password while mariadbd is stopped; positions are untouched.
if [ -f /var/lib/mysql/master.info ] && [ "$(sed -n '6p' /var/lib/mysql/master.info)" != "${REPL_PASS}" ]; then
    _mi_tmp="$(mktemp /var/lib/mysql/.master.info.XXXXXX)"
    DBENC_RPW="${REPL_PASS}" awk 'NR == 6 { print ENVIRON["DBENC_RPW"]; next } { print }' /var/lib/mysql/master.info > "${_mi_tmp}"
    chown mysql:mysql "${_mi_tmp}"
    chmod 660 "${_mi_tmp}"
    mv "${_mi_tmp}" /var/lib/mysql/master.info
    echo "[mariadb-replica] Replication password changed in Vault — updated the stored MASTER_PASSWORD (positions kept)."
fi

# ── Start MariaDB via official entrypoint (background) ────────────────────────
docker-entrypoint.sh mariadbd &
MARIADBD_PID=$!

echo "[mariadb-replica] Waiting for MariaDB to accept authenticated socket connections ..."
# `mariadb-admin ping --silent` swallows access-denied and returns 0 on 1045,
# which used to hide credential problems until the next SQL step. Use a real
# `SELECT 1` so the loop only exits once the root password actually works.
_sock_sql() { env -u MYSQL_PWD mariadb --socket="${SOCK}" -uroot "$@"; }
_waited=0
until _root_sql -e 'SELECT 1' >/dev/null 2>&1; do
  if _sock_sql -e 'SELECT 1' >/dev/null 2>&1; then
    printf "SET SESSION sql_log_bin = 0;\nALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('%s') OR unix_socket;\n" \
      "$(printf '%s' "${ROOT_PASS}" | sed -e 's/\\/\\\\/g' -e "s/'/\\\\'/g")" | _sock_sql \
      && echo "[mariadb-replica] root@localhost password aligned with Vault (socket auth, not binlogged)."
    sleep 2
    continue
  fi
  _waited=$((_waited + 2))
  if [ $((_waited % 60)) -eq 0 ]; then
    echo "[mariadb-replica] WARN: root password from Vault not accepted yet (${_waited}s); waiting for the primary's change to replicate." >&2
  fi
  sleep 2
done
echo "[mariadb-replica] MariaDB is ready."

# ── CHANGE MASTER TO (idempotent — skip if already configured) ────────────────
ALREADY_CONFIGURED=$(_root_sql \
  -e "SHOW SLAVE STATUS\G" 2>/dev/null | grep -c "Master_Host" || true)

if [ "${ALREADY_CONFIGURED}" -eq 0 ]; then
  # The official mariadb docker-entrypoint.sh honours
  # $MARIADB_REPLICATION_USER during first-init and executes a CREATE USER
  # WITH sql_log_bin ON. That produces a local binlog event whose GTID uses
  # the replica's server_id (e.g. 0-2-2). When START SLAVE later replays the
  # primary's own CREATE USER '<repl_user>' event (GTID 0-1-<n>) with
  # gtid_strict_mode=1, the SQL thread aborts with errno 1950:
  #   "would create an out-of-order sequence number with existing GTID 0-2-2".
  # Drop the local user + RESET MASTER (both with sql_log_bin=0 so no new
  # local binlog event is emitted) so the primary's history can replay cleanly.
  # The replicator user's real home is the primary; the replica never needs
  # it locally. This is a no-op on a resumed data-dir where the user is
  # already gone.
  echo "[mariadb-replica] Clearing pre-replication local binlog + entrypoint-created ${REPL_USER} user (avoids GTID strict-mode conflict) ..."
  _root_sql <<SQL
SET SESSION sql_log_bin = 0;
DROP USER IF EXISTS '${REPL_USER}'@'%';
RESET MASTER;
SQL

  echo "[mariadb-replica] Configuring replication from ${PRIMARY_HOST} ..."

  if [ "${_USE_VAULT}" = "true" ]; then
    _root_sql <<SQL
CHANGE MASTER TO
  MASTER_HOST='${PRIMARY_HOST}',
  MASTER_USER='${REPL_USER}',
  MASTER_PASSWORD='${REPL_PASS}',
  MASTER_USE_GTID=slave_pos,
  MASTER_SSL=1,
  MASTER_SSL_CA='/etc/mysql/ssl/ca.crt',
  MASTER_SSL_CERT='/etc/mysql/ssl/server.crt',
  MASTER_SSL_KEY='/etc/mysql/ssl/server.key';
START SLAVE;
SQL
  else
    # Standalone: SSL transport without mutual cert verification (no shared CA).
    _root_sql <<SQL
CHANGE MASTER TO
  MASTER_HOST='${PRIMARY_HOST}',
  MASTER_USER='${REPL_USER}',
  MASTER_PASSWORD='${REPL_PASS}',
  MASTER_USE_GTID=slave_pos,
  MASTER_SSL=1;
START SLAVE;
SQL
  fi

  echo "[mariadb-replica] Replication started."
else
  echo "[mariadb-replica] Replication already configured — skipping CHANGE MASTER TO."
fi

# ── Supervisor loop — auto-recover from replication errors ──────────────
# Runs one poll every MARIADB_REPLICA_WATCHDOG_INTERVAL seconds (default 30).
# Emits JSON log lines for Dozzle; restarts only the stopped replication thread
# with backoff (30 s doubling to 3600 s), stops retrying with an ERROR
# "re-seed required" line when the replica's data has diverged (errno 1032,
# 1062 or 1452 after 3 attempts); touches .reseed_requested on errno 1236 so
# the next container start re-enters the cold-seed path.
#
# Liveness check: `[ -d /proc/$pid ]` instead of `kill -0 $pid` — the previous
# pattern silently exited the subshell on prod (no error emitted, no ps entry)
# despite working in an isolated shell test. Suspected interaction between
# PID 1 signal handling and dash's job-control state after several background
# jobs. `/proc` inspection is a plain filesystem read and has no such coupling.
# Each iteration emits an "entered" / "exiting" JSON line so future silent
# failures are visible in docker logs immediately.
if [ -x /usr/local/bin/replica-supervisor.sh ]; then
    export MARIADB_ROOT_PASSWORD="${ROOT_PASS}"
    _wd_interval="${MARIADB_REPLICA_WATCHDOG_INTERVAL:-30}"
    (
        printf '{"ts":"%s","svc":"mariadb-replica-watchdog","lvl":"INFO","msg":"supervisor loop started","interval_s":"%s","watch_pid":"%s"}\n' \
            "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${_wd_interval}" "${MARIADBD_PID}"
        while [ -d "/proc/${MARIADBD_PID}" ]; do
            sleep "${_wd_interval}"
            /usr/local/bin/replica-supervisor.sh || true
        done
        printf '{"ts":"%s","svc":"mariadb-replica-watchdog","lvl":"WARN","msg":"supervisor loop exiting","reason":"mariadbd pid gone","watch_pid":"%s"}\n' \
            "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${MARIADBD_PID}"
    ) &
    SUPERVISOR_PID=$!
    echo "[mariadb-replica] Supervisor loop backgrounded as pid ${SUPERVISOR_PID} (poll every ${_wd_interval}s, watching mariadbd pid ${MARIADBD_PID})."
fi

# ── Keep container alive ───────────────────────────────────────────────────────
# `wait` (no arg) unblocks on the first child to exit. If mariadbd dies we want
# the container to exit; if the supervisor dies we want to know about it (and
# still keep the container up on mariadbd) — the second branch below covers it.
wait "${MARIADBD_PID}"
_mariadbd_rc=$?

# Clean up the supervisor if it's still running (mariadbd was the one that died).
if [ -n "${SUPERVISOR_PID:-}" ] && [ -d "/proc/${SUPERVISOR_PID}" ]; then
    kill "${SUPERVISOR_PID}" 2>/dev/null || true
fi

exit "${_mariadbd_rc}"
