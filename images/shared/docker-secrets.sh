#!/bin/sh
# docker-secrets.sh — Docker secrets loader for MariaDB
#
# Functions:
#   docker_secrets_available      — returns 0 if Docker secrets are mounted
#   docker_secrets_load_innodb    — loads InnoDB key from Docker secret
#   docker_secrets_load_passwords — loads MariaDB passwords from Docker secrets
#   docker_secrets_load_tls       — loads TLS certs from Docker secrets

_DS_SVC="${_DS_SVC:-docker-secrets}"

# docker_secrets_available
# Returns 0 if any required Docker secrets are present, 1 otherwise
docker_secrets_available() {
    [ -f /run/secrets/mariadb_encryption_key ] || \
    [ -f /run/secrets/db_root_password ] || \
    [ -f /run/secrets/db_password ]
}

# docker_secrets_load_innodb
# Exports INNODB_KEY from /run/secrets/mariadb_encryption_key
# Format expected: "1;<64-char hex>" or just "<64-char hex>"
docker_secrets_load_innodb() {
    if [ ! -f /run/secrets/mariadb_encryption_key ]; then
        printf '[%s] ERROR: /run/secrets/mariadb_encryption_key not found\n' "${_DS_SVC}" >&2
        return 1
    fi
    
    _ds_key="$(cat /run/secrets/mariadb_encryption_key)"
    # Strip "1;" prefix if present (format: "1;hexkey")
    _ds_key="${_ds_key#1;}"
    # Validate hex format (should be 64 chars)
    if ! printf '%s' "${_ds_key}" | grep -qE '^[0-9a-fA-F]{64}$'; then
        printf '[%s] ERROR: mariadb_encryption_key is not 64-char hex\n' "${_DS_SVC}" >&2
        return 1
    fi
    
    export INNODB_KEY="${_ds_key}"
    printf '[%s] Loaded InnoDB encryption key from Docker secret\n' "${_DS_SVC}" >&2
}

# docker_secrets_load_passwords
# Exports MARIADB_ROOT_PASSWORD, MARIADB_PASSWORD, and optionally MARIADB_REPLICATION_PASSWORD
docker_secrets_load_passwords() {
    if [ -f /run/secrets/db_root_password ]; then
        MARIADB_ROOT_PASSWORD="$(cat /run/secrets/db_root_password)"
        export MARIADB_ROOT_PASSWORD
        printf '[%s] Loaded MARIADB_ROOT_PASSWORD from Docker secret\n' "${_DS_SVC}" >&2
    else
        printf '[%s] ERROR: /run/secrets/db_root_password not found\n' "${_DS_SVC}" >&2
        return 1
    fi
    
    if [ -f /run/secrets/db_password ]; then
        MARIADB_PASSWORD="$(cat /run/secrets/db_password)"
        export MARIADB_PASSWORD
        printf '[%s] Loaded MARIADB_PASSWORD from Docker secret\n' "${_DS_SVC}" >&2
    else
        printf '[%s] WARN: /run/secrets/db_password not found\n' "${_DS_SVC}" >&2
    fi
    
    # Replication password is optional
    if [ -f /run/secrets/replication_password ]; then
        MARIADB_REPLICATION_PASSWORD="$(cat /run/secrets/replication_password)"
        export MARIADB_REPLICATION_PASSWORD
        printf '[%s] Loaded MARIADB_REPLICATION_PASSWORD from Docker secret\n' "${_DS_SVC}" >&2
    fi
}

# docker_secrets_load_tls
# Copies TLS certs from /run/secrets/ to /etc/mysql/ssl/
docker_secrets_load_tls() {
    if [ ! -f /run/secrets/internal_ca_cert ] || \
       [ ! -f /run/secrets/mariadb_tls_cert ] || \
       [ ! -f /run/secrets/mariadb_tls_key ]; then
        printf '[%s] ERROR: TLS cert files not found in /run/secrets/\n' "${_DS_SVC}" >&2
        return 1
    fi
    
    mkdir -p /etc/mysql/ssl
    cp /run/secrets/internal_ca_cert  /etc/mysql/ssl/ca.crt
    cp /run/secrets/mariadb_tls_cert  /etc/mysql/ssl/server.crt
    cp /run/secrets/mariadb_tls_key   /etc/mysql/ssl/server.key
    chown mysql:mysql /etc/mysql/ssl/ca.crt /etc/mysql/ssl/server.crt /etc/mysql/ssl/server.key
    # Skip chmod - files inherit permissions from tmpfs mount options
    printf '[%s] Loaded TLS certs from Docker secrets\n' "${_DS_SVC}" >&2
}
