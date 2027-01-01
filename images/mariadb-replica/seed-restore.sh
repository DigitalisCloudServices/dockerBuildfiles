#!/bin/bash
# seed-restore.sh — cold-seed a MariaDB replica from an encrypted backup archive
#
# Runs BEFORE mariadbd, so it must leave a populated /var/lib/mysql that
# docker-entrypoint.sh will see as "already initialised" (mysql/ dir present).
#
# The dump written by the host backup script (mariadb-dump --master-data=2
# --gtid) carries its consistent snapshot position as a comment:
#   -- SET GLOBAL gtid_slave_pos='...';
# This script applies that position after the load, so the calling
# entrypoint's `CHANGE MASTER TO ... MASTER_USE_GTID = slave_pos` + `START SLAVE`
# picks up exactly from the snapshot — no gap, no drift.
#
# Env:
#   MARIADB_REPLICA_SEED_ARCHIVE   default: /seed/latest.tar.gz.enc
#                                  If unset or missing, glob /seed/*.tar.gz.enc
#                                  for the most recent by mtime.
#   BACKUP_PASSPHRASE              plain passphrase (usually unset)
#   BACKUP_PASSPHRASE_FILE         path to a file holding the passphrase
#                                  default: /run/secrets/backup_passphrase
#   VAULT_MOUNT_SECRETS + VAULT_ADDR + VAULT_TOKEN
#                                  fallback: fetch from Vault at
#                                  ${VAULT_MOUNT_SECRETS}/app/backup, field "passphrase"
#
# Exits non-zero on any failure. The caller decides whether to abort the
# container or wipe and retry.

set -eu
# `set -o pipefail` is not available in POSIX sh; enable via bash if present.
# Without pipefail, `foo | tee log >/dev/null` masks foo's exit code and lets
# silent failures through — cost us an hour of misdirection during development.
if [ -n "${BASH_VERSION:-}" ]; then
    set -o pipefail
fi

_log() { printf '[seed-restore] %s\n' "$*" >&2; }
_die() { _log "ERROR: $*"; exit 1; }

SEED_ARCHIVE="${MARIADB_REPLICA_SEED_ARCHIVE:-/seed/latest.tar.gz.enc}"
PASSPHRASE_FILE="${BACKUP_PASSPHRASE_FILE:-/run/secrets/backup_passphrase}"
DATADIR="${MARIADB_DATADIR:-/var/lib/mysql}"
WORKDIR="$(mktemp -d -t seed-restore.XXXXXX)"
trap 'rm -rf "${WORKDIR}"' EXIT

# ── Locate archive ────────────────────────────────────────────────────────────
if [ ! -f "${SEED_ARCHIVE}" ]; then
    # Fall back to most-recent *.tar.gz.enc under /seed. -printf '%T@ %p\n'
    # emits mtime + path so we can sort numerically without piping to xargs ls
    # (avoids shellcheck SC2038 + handles filenames with whitespace).
    _candidate="$(find /seed -maxdepth 1 -name '*.tar.gz.enc' -type f \
        -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)"
    if [ -z "${_candidate}" ]; then
        _die "No backup archive found at ${SEED_ARCHIVE} nor in /seed/*.tar.gz.enc"
    fi
    SEED_ARCHIVE="${_candidate}"
    _log "Using most-recent archive: ${SEED_ARCHIVE}"
fi

# ── Resolve passphrase ────────────────────────────────────────────────────────
PASSPHRASE=""
if [ -n "${BACKUP_PASSPHRASE:-}" ]; then
    PASSPHRASE="${BACKUP_PASSPHRASE}"
elif [ -f "${PASSPHRASE_FILE}" ]; then
    PASSPHRASE="$(cat "${PASSPHRASE_FILE}")"
elif [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ]; then
    . /usr/local/lib/vault-fetch.sh
    _VAULT_SVC="seed-restore"
    vault_secrets_load \
        "BACKUP_PASSPHRASE ${VAULT_MOUNT_SECRETS:-secrets} app/backup passphrase required"
    PASSPHRASE="${BACKUP_PASSPHRASE:-}"
fi
[ -n "${PASSPHRASE}" ] || _die "No backup passphrase available (checked env, ${PASSPHRASE_FILE}, and Vault)"

# ── Decrypt + extract ─────────────────────────────────────────────────────────
_log "Decrypting ${SEED_ARCHIVE} ..."
openssl enc -d -aes-256-cbc -pbkdf2 -iter 262144 \
    -pass fd:3 3<<<"${PASSPHRASE}" \
    -in "${SEED_ARCHIVE}" \
    | tar -xzf - -C "${WORKDIR}" \
    || _die "Decryption or extraction failed (pubkey-mode archives are not supported for replica seeding)"

# The archive contains one top-level directory named "<project>-backup-<timestamp>"
_archive_root="$(find "${WORKDIR}" -mindepth 1 -maxdepth 1 -type d | head -1)"
[ -d "${_archive_root}" ] || _die "Archive layout unexpected: no top-level directory found under ${WORKDIR}"
[ -f "${_archive_root}/manifest.json" ] || _die "Manifest missing at ${_archive_root}/manifest.json"
[ -f "${_archive_root}/db/app.sql.gz" ] || _die "Dump missing at ${_archive_root}/db/app.sql.gz"

# ── Verify dump checksum ──────────────────────────────────────────────────────
_expected="$(jq -r '.files."db/app.sql.gz".sha256 // ""' "${_archive_root}/manifest.json")"
[ -n "${_expected}" ] || _die "Manifest does not record a SHA-256 for db/app.sql.gz"
_actual="$(sha256sum "${_archive_root}/db/app.sql.gz" | awk '{print $1}')"
[ "${_expected}" = "${_actual}" ] || _die "Checksum mismatch on db/app.sql.gz (expected ${_expected}, got ${_actual})"

# ── Replication position: the dump's own snapshot, not the manifest ──────────
# Archives made by older host backup scripts record in
# manifest.json the primary's live position read after the dump finished, which
# is later than the snapshot by every transaction committed during the dump. A
# replica seeded from it skips those transactions and stops on errno 1032. The
# manifest value is only the fallback for a dump with no position comment.
_dump_gtid="$(gunzip -c "${_archive_root}/db/app.sql.gz" |
    awk -F"'" '/^-- SET GLOBAL gtid_slave_pos=/ && g == "" { g = $2 } END { print g }')"
_manifest_gtid="$(jq -r '.db.gtid_binlog_pos // ""' "${_archive_root}/manifest.json")"
_gtid="${_dump_gtid:-${_manifest_gtid}}"
if [ -n "${_dump_gtid}" ] && [ -n "${_manifest_gtid}" ] && [ "${_dump_gtid}" != "${_manifest_gtid}" ]; then
    _log "WARNING: manifest GTID ${_manifest_gtid} differs from the dump's ${_dump_gtid}; using the dump's."
fi
_ver="$(jq -r '.db.mariadb_version // ""' "${_archive_root}/manifest.json")"
_log "Archive validated. Source MariaDB ${_ver:-unknown}, GTID position ${_gtid:-<not-recorded>}"

# ── Initialise data dir + load dump ───────────────────────────────────────────
mkdir -p "${DATADIR}"
chown -R mysql:mysql "${DATADIR}"

_log "Initialising empty data dir with mariadb-install-db ..."
# mariadb-install-db reads /etc/mysql/my.cnf → conf.d/*.cnf, which pulls in our
# db-replica.cnf. That config declares super_read_only, server_audit_*, and
# file_key_management — all of which fail at install time because the plugins
# aren't loaded and the keyfile is unreadable to the mysql user during
# bootstrap. Move our conf.d entries aside for the duration of install-db;
# they're restored on exit (trap covers success + failure + kill).
_hidden_cnfs="${WORKDIR}/cnf-hidden"
mkdir -p "${_hidden_cnfs}"
for _cnf in /etc/mysql/conf.d/db-replica.cnf /etc/mysql/conf.d/db-server-id.cnf; do
    [ -f "${_cnf}" ] && mv "${_cnf}" "${_hidden_cnfs}/$(basename "${_cnf}")"
done
_restore_cnfs() {
    for _hcnf in "${_hidden_cnfs}"/*.cnf; do
        [ -f "${_hcnf}" ] || continue
        mv "${_hcnf}" /etc/mysql/conf.d/
    done
}
trap '_restore_cnfs; rm -rf "${WORKDIR}"' EXIT

if ! mariadb-install-db \
        --user=mysql \
        --datadir="${DATADIR}" \
        --auth-root-authentication-method=normal \
        >"${WORKDIR}/install-db.log" 2>&1; then
    _log "mariadb-install-db failed. Output:"
    sed 's/^/[install-db] /' "${WORKDIR}/install-db.log" >&2 || true
    _die "cold-seed aborted: mariadb-install-db did not succeed"
fi
if [ ! -d "${DATADIR}/mysql" ]; then
    _log "mariadb-install-db exited 0 but ${DATADIR}/mysql was not created. Output:"
    sed 's/^/[install-db] /' "${WORKDIR}/install-db.log" >&2 || true
    _die "cold-seed aborted: system schema missing after install-db"
fi
_restore_cnfs

# Socket must live somewhere the mysql user can write to. The tmp workdir is
# root-owned (mktemp default) — mariadbd --user=mysql cannot bind there.
_SOCK="${DATADIR}/seed-init.sock"
_log "Starting init-only mariadbd (socket only, no plugins) ..."
# --no-defaults skips /etc/mysql/conf.d/*.cnf so the init server does not bind
# SSL or load the audit plugin. When encryption is on (the entrypoint installed
# db-encryption.cnf and wrote the keyfile) the init server reads only that
# fragment instead, so every tablespace the dump creates is encrypted (MDR-01).
# We deliberately do NOT pass --skip-grant-tables: mariadb-install-db has just
# created root@localhost with no password, which is all we need over the local
# socket. skip-grant-tables would prevent the subsequent ALTER USER call from
# aligning the root password with MARIADB_ROOT_PASSWORD.
_ENC_CNF="${MARIADB_ENCRYPTION_CNF:-/etc/mysql/conf.d/db-encryption.cnf}"
if [ -f "${_ENC_CNF}" ]; then
    _log "Encryption on: init server reads ${_ENC_CNF}"
    _defaults="--defaults-file=${_ENC_CNF}"
else
    _defaults="--no-defaults"
fi
mariadbd \
    "${_defaults}" \
    --user=mysql \
    --datadir="${DATADIR}" \
    --socket="${_SOCK}" \
    --skip-networking \
    --skip-log-bin \
    &
_INIT_PID=$!

# Wait for the socket to accept connections
_tries=0
while ! mariadb-admin --socket="${_SOCK}" ping >/dev/null 2>&1; do
    _tries=$(( _tries + 1 ))
    if [ "${_tries}" -gt 60 ]; then
        kill "${_INIT_PID}" 2>/dev/null || true
        _die "Init server did not become ready within 60s"
    fi
    sleep 1
done

_log "Loading dump (this can take several minutes on large databases) ..."
gunzip -c "${_archive_root}/db/app.sql.gz" \
    | mariadb --socket="${_SOCK}" -u root \
    || {
        kill "${_INIT_PID}" 2>/dev/null || true
        _die "mariadb client failed while loading dump"
    }

# mariadb-dump --master-data=2 writes the GTID position as a SQL COMMENT
# (`-- SET GLOBAL gtid_slave_pos='…';`) which the loader ignores. We must
# apply it explicitly (resolved above) so START SLAVE picks up from the right
# point. Without this, the replica requests binlogs from position 0-0-0.
if [ -n "${_gtid}" ]; then
    _log "Applying GTID position ${_gtid} ..."
    mariadb --socket="${_SOCK}" -u root \
        -e "SET GLOBAL gtid_slave_pos = '${_gtid}';" \
        || _die "Failed to apply gtid_slave_pos"
fi

# The dump is `--databases app` — it does NOT include the mysql schema.
# mariadb-install-db created root@localhost, root@127.0.0.1, root@::1 all with
# no password. The main entrypoint authenticates via TCP as root@127.0.0.1
# using MARIADB_ROOT_PASSWORD, so align every listed root@ to the env password.
# `CREATE USER IF NOT EXISTS ... IDENTIFIED BY` no-ops the IDENTIFIED BY when
# the user already exists — we must use ALTER USER explicitly.
if [ -n "${MARIADB_ROOT_PASSWORD:-}" ]; then
    _log "Aligning root password on seeded data dir ..."
    mariadb --socket="${_SOCK}" -u root <<SQL || _die "Failed to align root password after seed"
ALTER USER 'root'@'localhost' IDENTIFIED BY '${MARIADB_ROOT_PASSWORD}';
ALTER USER 'root'@'127.0.0.1' IDENTIFIED BY '${MARIADB_ROOT_PASSWORD}';
ALTER USER 'root'@'::1'       IDENTIFIED BY '${MARIADB_ROOT_PASSWORD}';
FLUSH PRIVILEGES;
SQL
fi

_log "Dump loaded. Flushing + shutting down init server ..."
# Root password was just aligned above; pass it here to reach the shutdown.
MYSQL_PWD="${MARIADB_ROOT_PASSWORD:-}" mariadb-admin --socket="${_SOCK}" -u root shutdown
wait "${_INIT_PID}" || true

# Remove any lingering skip-grant-tables state — the dump's own GRANT/CREATE USER
# lines have re-established the privilege tables cleanly. The main mariadbd
# starts fresh with the config file, not our init flags.

_log "Cold-seed complete. Data dir populated at ${DATADIR}."
