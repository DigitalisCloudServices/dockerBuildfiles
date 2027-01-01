#!/bin/sh
# SSH Geo-Replication Tunnel entrypoint
#
# Fetches SSH credentials from Vault, then launches autossh with three
# remote port-forwards for MariaDB, Redis, and SFTP storage.
#
# Environment variables (all required unless noted):
#   TUNNEL_REMOTE_HOST          — IP or hostname of remote sshd (omit to disable)
#   TUNNEL_REMOTE_PORT          — remote sshd port (default: 22)
#   TUNNEL_REMOTE_USER          — remote SSH user (default: tunnel)
#   TUNNEL_DB_REMOTE_PORT       — port exposed on remote for MariaDB (default: 13306)
#   TUNNEL_REDIS_REMOTE_PORT    — port exposed on remote for Redis   (default: 16380)
#   TUNNEL_SFTP_REMOTE_PORT     — port exposed on remote for SFTP    (default: 12222)
#   VAULT_ADDR                  — Vault address (e.g. https://vault:8200)
#   VAULT_TOKEN                 — Vault token
#   VAULT_CACERT                — path to CA cert for Vault TLS verification
#   VAULT_MOUNT_CONFIG          — KV v2 mount holding non-sensitive config (default: config)
#   VAULT_MOUNT_CRYPTO          — KV v2 mount holding cryptographic key material (default: crypto)
#   VAULT_SECRET_PATH_SSH_PRIVKEY       — KV v2 path under crypto/ for the private key (default: app/ssh-tunnel)
#   VAULT_SECRET_PATH_SSH_KNOWN_HOSTS   — KV v2 path under config/ for known_hosts (default: app/ssh-tunnel)
#   TUNNEL_SSH_KEX_ALGORITHMS   — ssh KexAlgorithms (default: PQ hybrid moved to the front of the OpenSSH defaults)
#   TUNNEL_SSH_CIPHERS          — ssh Ciphers (default: AES-GCM moved to the front of the OpenSSH defaults)
#   TUNNEL_SSH_MACS             — ssh MACs (default: OpenSSH defaults minus umac-64 and hmac-sha1)
#   TUNNEL_RUN_AS               — user autossh runs as after setup (default: tunnel)

set -eu

# ── Guard: tunnel disabled if no remote host configured ──────────────────────
if [ -z "${TUNNEL_REMOTE_HOST:-}" ]; then
    echo "[ssh-tunnel] TUNNEL_REMOTE_HOST is not set — tunnel disabled. Exiting."
    exit 0
fi

# ── Defaults ─────────────────────────────────────────────────────────────────
TUNNEL_REMOTE_PORT="${TUNNEL_REMOTE_PORT:-22}"
TUNNEL_REMOTE_USER="${TUNNEL_REMOTE_USER:-tunnel}"
TUNNEL_DB_REMOTE_PORT="${TUNNEL_DB_REMOTE_PORT:-13306}"
TUNNEL_REDIS_REMOTE_PORT="${TUNNEL_REDIS_REMOTE_PORT:-16380}"
TUNNEL_SFTP_REMOTE_PORT="${TUNNEL_SFTP_REMOTE_PORT:-12222}"
TUNNEL_SSH_KEX_ALGORITHMS="${TUNNEL_SSH_KEX_ALGORITHMS:-^mlkem768x25519-sha256,sntrup761x25519-sha512,curve25519-sha256}"
TUNNEL_SSH_CIPHERS="${TUNNEL_SSH_CIPHERS:-^aes256-gcm@openssh.com,aes128-gcm@openssh.com}"
TUNNEL_SSH_MACS="${TUNNEL_SSH_MACS:--umac-64-etm@openssh.com,umac-64@openssh.com,hmac-sha1-etm@openssh.com,hmac-sha1}"
TUNNEL_RUN_AS="${TUNNEL_RUN_AS:-tunnel}"
# private key moves to crypto/app/ssh-tunnel; known_hosts_line stays in
# config/ but the path collapses (no more `/private-key` and `/known-hosts`
# sub-components — one ssh-tunnel record per class).
VAULT_MOUNT_CONFIG="${VAULT_MOUNT_CONFIG:-config}"
VAULT_MOUNT_CRYPTO="${VAULT_MOUNT_CRYPTO:-crypto}"
VAULT_SECRET_PATH_SSH_PRIVKEY="${VAULT_SECRET_PATH_SSH_PRIVKEY:-app/ssh-tunnel}"
VAULT_SECRET_PATH_SSH_KNOWN_HOSTS="${VAULT_SECRET_PATH_SSH_KNOWN_HOSTS:-app/ssh-tunnel}"

# ── Secure temp dir in RAM ────────────────────────────────────────────────────
SSH_DIR="/dev/shm/ssh-tunnel-$$"
mkdir -p "${SSH_DIR}"
chmod 700 "${SSH_DIR}"

cleanup() {
    rm -rf "${SSH_DIR}"
}
trap cleanup EXIT INT TERM

KEY_FILE="${SSH_DIR}/id_ed25519"
KNOWN_HOSTS_FILE="${SSH_DIR}/known_hosts"

# ── Fetch credentials from Vault ─────────────────────────────────────────────
. /usr/local/lib/vault-fetch.sh

echo "[ssh-tunnel] Fetching SSH credentials from Vault..."

vault_secrets_load \
    "SSH_KEY         ${VAULT_MOUNT_CRYPTO} ${VAULT_SECRET_PATH_SSH_PRIVKEY}     private_key      file:${KEY_FILE}" \
    "SSH_KNOWN_HOSTS ${VAULT_MOUNT_CONFIG} ${VAULT_SECRET_PATH_SSH_KNOWN_HOSTS} known_hosts_line file:${KNOWN_HOSTS_FILE}"

printf '\n' >> "${KEY_FILE}"
printf '\n' >> "${KNOWN_HOSTS_FILE}"
chmod 600 "${KEY_FILE}" "${KNOWN_HOSTS_FILE}"
unset VAULT_TOKEN

if [ "${TUNNEL_RUN_AS}" = "root" ]; then
    RUN_AS=""
else
    chown -R "${TUNNEL_RUN_AS}:" "${SSH_DIR}"
    RUN_AS="su-exec ${TUNNEL_RUN_AS}"
fi

echo "[ssh-tunnel] Credentials loaded. Establishing tunnel to ${TUNNEL_REMOTE_HOST}:${TUNNEL_REMOTE_PORT}..."

# ── Launch autossh ────────────────────────────────────────────────────────────
# AUTOSSH_GATETIME=0:  allow autossh to restart even if SSH exits very quickly
# AUTOSSH_POLL=30:     poll tunnel health every 30 s (complement to ServerAlive*)
# No monitoring port (-M 0): rely on ServerAliveInterval/ServerAliveCountMax instead.
export AUTOSSH_GATETIME=0
export AUTOSSH_POLL=30

# shellcheck disable=SC2086
exec ${RUN_AS} autossh -M 0 -N \
    -i "${KEY_FILE}" \
    -o "UserKnownHostsFile=${KNOWN_HOSTS_FILE}" \
    -o "StrictHostKeyChecking=yes" \
    -o "IdentitiesOnly=yes" \
    -o "BatchMode=yes" \
    -o "ServerAliveInterval=30" \
    -o "ServerAliveCountMax=3" \
    -o "ExitOnForwardFailure=yes" \
    -o "TCPKeepAlive=yes" \
    -o "KexAlgorithms=${TUNNEL_SSH_KEX_ALGORITHMS}" \
    -o "Ciphers=${TUNNEL_SSH_CIPHERS}" \
    -o "MACs=${TUNNEL_SSH_MACS}" \
    -p "${TUNNEL_REMOTE_PORT}" \
    -R "0.0.0.0:${TUNNEL_DB_REMOTE_PORT}:mariadb-primary:3306" \
    -R "0.0.0.0:${TUNNEL_REDIS_REMOTE_PORT}:redis:6380" \
    -R "0.0.0.0:${TUNNEL_SFTP_REMOTE_PORT}:sshd-storage:22" \
    "${TUNNEL_REMOTE_USER}@${TUNNEL_REMOTE_HOST}"
