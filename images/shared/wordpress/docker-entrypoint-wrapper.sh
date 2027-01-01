#!/bin/sh
# Entrypoint wrapper of the WordPress images.
#
# Adds an internal CA certificate to the system trust store when the
# Docker secret is present, making all PHP SSL connections (phpredis TLS,
# cURL, openssl_*) trust the internal CA without per-plugin configuration.
#
# Without the Docker secret this script only passes the command on.
set -eu

CA_SECRET=/run/secrets/internal_ca_cert
CA_DEST=/usr/local/share/ca-certificates/internal-ca.crt

if [ -f "$CA_SECRET" ]; then
    cp "$CA_SECRET" "$CA_DEST"
    update-ca-certificates 2>/dev/null || true
fi

exec /usr/local/bin/docker-entrypoint.sh "$@"
