#!/usr/bin/env bash
# Shared setup for the admin backup smoke tests (test-admin-retention.sh,
# test-admin-integrity.sh). Source this file after lib.sh; do not execute it.
#
# Everything the admin scripts touch is real: MariaDB (with the binary log on,
# as on the production primary), rclone writing to a local-path remote, and
# openssl/tar/gzip in the admin image. Three commands are stubbed through PATH:
#   curl   — backup.sh reads its secrets from Vault with it; the stub answers with a fixed
#            value, or fails or returns empty for the one field named by VAULT_STUB_FAIL /
#            VAULT_STUB_EMPTY. tests/ci/test-admin-vault-read.sh covers the real request.
#   msmtp  — notify.sh's mailer; the stub prints the mail's Subject line, so
#            every alert shows up in the run's output as "[msmtp-stub] ...".
#   date   — only `date -u +%u` (day of week) is faked, and only when STUB_DOW
#            is set; every other call goes to the real date.
#
# The database is set up the way the production primary is: every network
# connection must use TLS, root exists only as root@localhost (the socket), and
# the admin scripts reach it as the `backup` user, which requires the client
# certificate in /certs/backup (REQUIRE X509). The deployment's db-sync hook creates
# that user with the grants in ADMIN_BACKUP_GRANTS; keep the two in step.

ADMIN_IMG="$(image admin)"
ADMIN_PREFIX="${ADMIN_PREFIX:-smoke-admin-bk}"
ADMIN_NET="${ADMIN_PREFIX}-net"
ADMIN_DB="${ADMIN_PREFIX}-db"
ADMIN_DB_PASS="smoke-root-password"
ADMIN_PASSPHRASE="smoke-backup-passphrase"
ADMIN_BACKUP_DB_PASS="smoke-backup-db-password"
ADMIN_STUBS="$(mktemp -d)"
ADMIN_VOLUMES=()

_admin_cleanup() {
    _rm "$ADMIN_DB"
    local v
    for v in ${ADMIN_VOLUMES[@]+"${ADMIN_VOLUMES[@]}"}; do
        docker volume rm -f "$v" >/dev/null 2>&1 || true
    done
    docker network rm "$ADMIN_NET" >/dev/null 2>&1 || true
    rm -rf "$ADMIN_STUBS"
}

# Create the test network and write the PATH stubs.
_admin_setup() {
    docker network create "$ADMIN_NET" >/dev/null 2>&1 || true
    cat > "${ADMIN_STUBS}/curl" <<'EOF'
#!/bin/sh
# Answers backup.sh's KV v2 reads; anything else goes to the real curl.
# VAULT_STUB_FAIL=<field> makes that field unreadable (exit 22, as curl -f on a 4xx);
# VAULT_STUB_EMPTY=<field> makes Vault return it empty — the two ways a required
# secret goes missing.
for a in "$@"; do case "$a" in
    */v1/crypto/data/app/mariadb/innodb-key) f=keyfile ;;
    */v1/crypto/data/app/kek/*)              f=value ;;
    */v1/crypto/data/app/jwt)                f=private_key ;;
    *) continue ;;
    esac
    cat > /dev/null
    [ "$f" = "${VAULT_STUB_FAIL:-}" ] && exit 22
    v="smoke-${f}-value"
    [ "$f" = "${VAULT_STUB_EMPTY:-}" ] && v=""
    printf '{"data":{"data":{"%s":"%s"}}}\n' "$f" "$v"; exit 0
done
exec /usr/bin/curl "$@"
EOF
    cat > "${ADMIN_STUBS}/msmtp" <<'EOF'
#!/bin/sh
printf '[msmtp-stub] '
grep -m1 '^Subject:' || true
cat > /dev/null
EOF
    cat > "${ADMIN_STUBS}/date" <<'EOF'
#!/bin/sh
if [ -n "${STUB_DOW:-}" ] && [ "$*" = "-u +%u" ]; then echo "${STUB_DOW}"; exit 0; fi
exec /bin/date "$@"
EOF
    chmod 0755 "$ADMIN_STUBS" "${ADMIN_STUBS}/curl" "${ADMIN_STUBS}/msmtp" "${ADMIN_STUBS}/date"
    _admin_certs
}

# The admin container's user. The deployment's host preparation chowns the archive
# directory to these ids (plus the userns-remap base), so they are a contract.
ADMIN_UID=100
ADMIN_GID=101

# Create a named volume with the given owner and mode, so the test behaves the
# same on Linux and Docker Desktop (a host bind mount has the host's owner).
# The default is what the deployment's host preparation produces: 100:101, mode 0750.
# Usage: _admin_volume <name> [uid:gid] [mode]
_admin_volume() {
    local v="${ADMIN_PREFIX}-$1"
    docker volume rm -f "$v" >/dev/null 2>&1 || true
    docker volume create "$v" >/dev/null
    ADMIN_VOLUMES+=("$v")
    docker run --rm --user root -v "${v}:/mnt" --entrypoint sh "$ADMIN_IMG" \
        -c "chown ${2:-${ADMIN_UID}:${ADMIN_GID}} /mnt && chmod ${3:-0750} /mnt"
}

# Run a shell script in the admin image as admin with the given docker
# arguments (volumes, env). Usage: _admin_sh <script> [docker args...]
_admin_sh() {
    local script="$1"
    shift
    docker run --rm "$@" --entrypoint /bin/bash "$ADMIN_IMG" -c "$script"
}

# Run an admin script the way cron does, with the stubs first on PATH.
# Prints the combined output and returns the script's exit code.
# Usage: _admin_job <command> [docker args...]
_admin_job() {
    local cmd="$1"
    shift
    docker run --rm --network "$ADMIN_NET" \
        -e PATH="/stubs:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        -v "${ADMIN_STUBS}:/stubs:ro" \
        -e MARIADB_HOST="$ADMIN_DB" \
        -e MARIADB_ROOT_PASSWORD="$ADMIN_DB_PASS" \
        -e MARIADB_BACKUP_PASSWORD="$ADMIN_BACKUP_DB_PASS" \
        -v "${ADMIN_CERTS}:/certs:ro" \
        -e VAULT_CACERT=/certs/ca/ca.crt \
        -e BACKUP_PASSPHRASE="$ADMIN_PASSPHRASE" \
        -e VAULT_TOKEN=smoke-vault-token \
        -e ADMIN_EMAIL_TO=ops@example.test \
        -e SMTP_TLS=off \
        "$@" --entrypoint /bin/bash "$ADMIN_IMG" -c "$cmd" 2>&1
}

_admin_sql() {
    MYSQL_PWD="$ADMIN_DB_PASS" docker exec -i -e MYSQL_PWD "$ADMIN_DB" mariadb -uroot -N "$@"
}

# Issue an internal CA, the database's server certificate (named for the
# database container, which the client verifies) and the backup user's client
# certificate into a volume laid out like production's /certs.
ADMIN_CERTS="${ADMIN_PREFIX}-certs"
_admin_certs() {
    cat > "${ADMIN_STUBS}/issue-certs.sh" <<'EOF'
#!/bin/sh
set -e
cd /certs && mkdir -p ca mariadb backup
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=Smoke CA' \
    -keyout ca/ca.key -out ca/ca.crt 2>/dev/null
issue() {
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$1" -keyout "$2.key" -out "$2.csr" 2>/dev/null
    printf '%s\n' "$3" > ext.cnf
    openssl x509 -req -in "$2.csr" -CA ca/ca.crt -CAkey ca/ca.key -CAcreateserial \
        -days 2 -extfile ext.cnf -out "$2.crt" 2>/dev/null
}
issue "${DB_NAME}" mariadb/server "subjectAltName=DNS:${DB_NAME}"
issue backup-client backup/client "extendedKeyUsage=clientAuth"
rm -f ext.cnf ./*/*.csr ./*/*.srl
chmod 0644 ./*/*
EOF
    chmod 0755 "${ADMIN_STUBS}/issue-certs.sh"
    _admin_volume certs 0:0 0755
    docker run --rm --user root -v "${ADMIN_CERTS}:/certs" -v "${ADMIN_STUBS}:/stubs:ro" \
        -e DB_NAME="$ADMIN_DB" --entrypoint /bin/sh "$ADMIN_IMG" /stubs/issue-certs.sh
}

# The backup user's grants, as the deployment's db-sync hook applies them.
ADMIN_BACKUP_GRANTS="
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, SHOW CREATE ROUTINE ON \`app\`.* TO 'backup'@'%';
GRANT SELECT, INSERT, CREATE, DROP, ALTER, LOCK TABLES ON \`app_integrity_check\`.* TO 'backup'@'%';
GRANT BINLOG ADMIN ON *.* TO 'backup'@'%';"

# Start MariaDB the way the production primary runs (binary log on, TLS
# required, root on the socket only), seed a small `app` database and create
# the backup user.
_admin_start_db() {
    _rm "$ADMIN_DB"
    docker run -d --name "$ADMIN_DB" --network "$ADMIN_NET" \
        -v "${ADMIN_CERTS}:/certs:ro" \
        -e MARIADB_ROOT_PASSWORD="$ADMIN_DB_PASS" \
        -e MARIADB_ROOT_HOST=localhost \
        mariadb:11.8 --log-bin=mysql-bin --server-id=1 \
        --require-secure-transport=ON --ssl-ca=/certs/ca/ca.crt \
        --ssl-cert=/certs/mariadb/server.crt --ssl-key=/certs/mariadb/server.key >/dev/null
    # The socket also answers during the image's init phase, from a temporary
    # server started with --skip-networking; wait for the real one.
    for _ in $(seq 1 90); do
        [[ "$(_admin_sql -e 'SELECT @@skip_networking' 2>/dev/null)" == 0 ]] && break
        sleep 1
    done
    _admin_sql <<'SQL'
CREATE DATABASE app;
USE app;
CREATE TABLE _schema_migrations (script_id VARCHAR(255) PRIMARY KEY, checksum CHAR(64) NOT NULL);
INSERT INTO _schema_migrations VALUES ('001_initial_schema.sql', REPEAT('a', 64)),
    ('002_pilot_profile.sql', REPEAT('b', 64)), ('004_orders.sql', REPEAT('c', 64));
CREATE TABLE users (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(64) NOT NULL);
INSERT INTO users (name) VALUES ('alpha'), ('bravo');
CREATE TABLE orders (icao CHAR(4) PRIMARY KEY);
INSERT INTO orders VALUES ('EGLL'), ('EGKK'), ('EGLM');
SQL
    # Kept out of the binary log, which test-admin-integrity.sh reads to prove
    # that nothing about the scratch schema is logged; the grants name it.
    _admin_sql <<SQL
SET SESSION sql_log_bin = 0;
CREATE USER 'backup'@'%' IDENTIFIED BY '${ADMIN_BACKUP_DB_PASS}' REQUIRE X509;
${ADMIN_BACKUP_GRANTS}
SQL
}

# Record a labelled pass or fail on whether a command succeeds.
_check() {
    local label="$1"
    shift
    if "$@"; then _pass "$label"; else _fail "$label"; fi
}

# True when text "$2" does not contain pattern "$1".
_lacks() { ! grep -q "$1" <<<"$2"; }

# Print captured output indented under a failure.
_indent() { printf '      %s\n' "${1//$'\n'/$'\n'      }"; }

# Format an epoch second as UTC with a date(1) format, on GNU or BSD date.
_fmt_epoch() {
    date -u -d "@$1" "+$2" 2>/dev/null || date -u -r "$1" "+$2"
}

# Archive name for an epoch second, as backup.sh names it.
_archive_name() {
    echo "app-backup-$(_fmt_epoch "$1" '%Y%m%d-%H%M%S').tar.gz.enc"
}
