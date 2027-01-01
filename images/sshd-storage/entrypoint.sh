#!/bin/sh
# sshd-storage entrypoint
#
# Fetches the SFTP authorised public key from Vault and writes it to the
# location referenced by sshd_config before starting sshd.
#
# Environment variables:
#   VAULT_ADDR                         — Vault address
#   VAULT_TOKEN                        — Vault token
#   VAULT_CACERT                       — path to CA cert for Vault TLS
#   VAULT_MOUNT_CRYPTO                 — KV v2 mount (default: crypto)
#   VAULT_SECRET_PATH_SFTP_AUTH_KEYS   — KV v2 path (default: app/sshd-storage)
#
# authorized_keys are SSH key material and are owned by this container —
# they used to live under `config/app/ssh-tunnel/sftp-authorized-keys`, which lied
# about both class (crypto, not config) and ownership (sshd-storage, not ssh-tunnel).

set -eu

VAULT_MOUNT_CRYPTO="${VAULT_MOUNT_CRYPTO:-crypto}"
VAULT_SECRET_PATH_SFTP_AUTH_KEYS="${VAULT_SECRET_PATH_SFTP_AUTH_KEYS:-app/sshd-storage}"

AUTH_KEYS_DIR="/etc/ssh/authorized_keys"
mkdir -p "${AUTH_KEYS_DIR}"
chmod 755 "${AUTH_KEYS_DIR}"

. /usr/local/lib/vault-fetch.sh

echo "[sshd-storage] Fetching SFTP authorised keys from Vault..."

vault_secrets_load \
    "SFTP_KEYS ${VAULT_MOUNT_CRYPTO} ${VAULT_SECRET_PATH_SFTP_AUTH_KEYS} authorized_keys file:${AUTH_KEYS_DIR}/sftp-data"

chown root:root "${AUTH_KEYS_DIR}/sftp-data"
chmod 644 "${AUTH_KEYS_DIR}/sftp-data"
unset VAULT_TOKEN

# Host keys are made per container at start, never baked into the image (where every container
# would share one private key and the registry would hold it).
ssh-keygen -A >/dev/null
echo "[sshd-storage] Authorised keys written. Starting sshd..."
exec /usr/sbin/sshd -D -e
