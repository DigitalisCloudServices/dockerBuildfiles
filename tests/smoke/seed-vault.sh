#!/usr/bin/env bash
# Seed a Vault dev server with all secrets the smoke tests need.
# Requires VAULT_CONTAINER and VAULT_TOKEN to be set (sourced from lib.sh).
# Safe to run multiple times — kv put overwrites.
#
# Layout (class as mount): secrets/ for passwords and vendor
# credentials, crypto/ for key material, config/ for non-sensitive settings,
# pii/ for personal data. Paths and fields match the image entrypoints.

set -euo pipefail

_vault() {
    docker exec -i \
        -e VAULT_ADDR=http://127.0.0.1:8200 \
        -e VAULT_TOKEN="${VAULT_TOKEN}" \
        "${VAULT_CONTAINER}" vault "$@"
}

echo "Seeding Vault with test secrets..."

for _mount in secrets crypto config pii; do
    _vault secrets enable -path="${_mount}" kv-v2 >/dev/null 2>&1 || true
done

# ── MariaDB ───────────────────────────────────────────────────────────────────
_vault kv put secrets/app/mariadb/root        password="smoke_root_password_2026" >/dev/null
_vault kv put secrets/app/mariadb/app         password="smoke_app_password_2026" >/dev/null
_vault kv put secrets/app/mariadb/replication password="smoke_replication_password_2026" >/dev/null

# InnoDB file_key_management keyfile — the whole `<id>;<hex>` line.
_vault kv put crypto/app/mariadb/innodb-key keyfile="1;$(openssl rand -hex 32)" >/dev/null

# ── ProxySQL ──────────────────────────────────────────────────────────────────
_vault kv put secrets/app/proxysql/admin   password="smoke_proxysql_admin" >/dev/null
_vault kv put secrets/app/proxysql/monitor password="smoke_proxysql_monitor" >/dev/null

# ── Redis ─────────────────────────────────────────────────────────────────────
_vault kv put secrets/app/redis password="smoke_redis_password" >/dev/null

# ── Dozzle ────────────────────────────────────────────────────────────────────
# secrets/app/dozzle. The image refuses a password under 32 characters.
_vault secrets enable -path=secrets kv-v2 2>/dev/null || true
_vault kv put secrets/app/dozzle \
    username="admin" \
    password="$(openssl rand -hex 32)"

# ── API gateway ──────────────────────────────────────────────────────────────────────
_vault kv put secrets/app/kong/basic-auth password="smoke_gateway_password" >/dev/null
_vault kv put secrets/app/kong/pma-admin  password="smoke_gateway_pma_password" >/dev/null
_vault kv put secrets/app/kong/session    secret="$(openssl rand -hex 32)" >/dev/null

# ── SMTP ──────────────────────────────────────────────────────────────────────
_vault kv put secrets/app/smtp relay_user="smoke_smtp_user" relay_password="smoke_smtp_password" >/dev/null

# ── Admin backups ─────────────────────────────────────────────────────────────
_vault kv put secrets/app/backup passphrase="smoke_backup_passphrase" >/dev/null
_vault kv put crypto/app/kek/master value="$(openssl rand -hex 32)" >/dev/null
_vault kv put crypto/app/kek/hmac   value="$(openssl rand -hex 32)" >/dev/null
_vault kv put pii/app/admin-contact email_to="ops@example.test" >/dev/null

# ── rclone ────────────────────────────────────────────────────────────────────
_vault kv put crypto/external/rclone \
    access_key_id="smoke_access_key" \
    secret_access_key="smoke_secret_key" >/dev/null

# ── New Relic (otel-collector) ───────────────────────────────────────────────
_vault kv put secrets/external/newrelic license_key="smoke_newrelic_license" >/dev/null

# ── JWT (API signing key in crypto/, public key in config/) ──────────────────
_TMPDIR=$(mktemp -d)
trap 'rm -rf "$_TMPDIR"' EXIT

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$_TMPDIR/jwt.pem" 2>/dev/null
openssl pkey -in "$_TMPDIR/jwt.pem" -pubout -out "$_TMPDIR/jwt.pub" 2>/dev/null
_vault kv put crypto/app/jwt private_key="$(cat "$_TMPDIR/jwt.pem")" >/dev/null
_vault kv put config/app/jwt public_key="$(cat "$_TMPDIR/jwt.pub")" >/dev/null

# ── SSH tunnel ────────────────────────────────────────────────────────────────
ssh-keygen -t ed25519 -f "$_TMPDIR/tunnel_key" -N "" -q 2>/dev/null
_vault kv put crypto/app/ssh-tunnel private_key="$(cat "$_TMPDIR/tunnel_key")" >/dev/null
# Dummy known_hosts line — tunnel won't connect in smoke test
_vault kv put config/app/ssh-tunnel \
    known_hosts_line="[127.0.0.1]:22222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" >/dev/null

# ── SFTP storage ──────────────────────────────────────────────────────────────
ssh-keygen -t ed25519 -f "$_TMPDIR/sftp_key" -N "" -q 2>/dev/null
_vault kv put crypto/app/sshd-storage authorized_keys="$(cat "$_TMPDIR/sftp_key.pub")" >/dev/null

echo "Vault seeding complete."
