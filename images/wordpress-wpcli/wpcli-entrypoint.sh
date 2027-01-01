#!/bin/sh
# Docker entrypoint wrapper for WP-CLI.
#
# Adds the internal PKI CA cert (/run/secrets/internal_ca_cert) to the Alpine
# system trust store before running WP-CLI commands. Required because MariaDB
# uses a TLS cert signed by the internal CA (require_secure_transport = ON),
# and PHP's MySQLi must verify it against a trusted CA to establish the
# connection set by MYSQL_CLIENT_FLAGS = MYSQLI_CLIENT_SSL in wp-config.php.
set -eu

CA_SECRET=/run/secrets/internal_ca_cert
CA_DEST=/usr/local/share/ca-certificates/internal-ca.crt
WPCLI_USER="${WPCLI_USER:-www-data}"

if [ "$(id -u)" != "0" ]; then
    if [ -f "$CA_SECRET" ]; then
        echo "WARNING [wpcli-entrypoint]: not running as root; ${CA_SECRET} not added to the trust store." >&2
    fi
    exec docker-entrypoint.sh "$@"
fi

if [ -f "$CA_SECRET" ]; then
    cp "$CA_SECRET" "$CA_DEST"
    update-ca-certificates >/dev/null 2>&1 \
        || echo "ERROR [wpcli-entrypoint]: update-ca-certificates failed; TLS to MariaDB will not verify." >&2
fi

if [ "$WPCLI_USER" = "root" ]; then
    exec docker-entrypoint.sh "$@"
fi
exec su-exec "$WPCLI_USER" docker-entrypoint.sh "$@"
