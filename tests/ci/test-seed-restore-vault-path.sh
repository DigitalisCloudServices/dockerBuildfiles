#!/usr/bin/env bash
# Regression test for the replica cold seed's Vault passphrase lookup
# (2026-10-06).
#
# seed-restore.sh asked vault_secrets_load for mount "secrets", path
# "app/backup/passphrase", field "passphrase", i.e. KV v2 URL
# /v1/secrets/data/app/backup/passphrase. The passphrase is actually stored at
# secrets/app/backup, field "passphrase",
# so the live cold seed restart-looped with "Could not fetch ...".
#
# Runs the real seed-restore.sh and the real vault-fetch.sh against a stub
# `curl` that serves a KV v2 response only for the correct URL. No Docker, no
# network.
#
# Usage: ./tests/ci/test-seed-restore-vault-path.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SEED_RESTORE="${REPO_ROOT}/images/mariadb-replica/seed-restore.sh"
VAULT_FETCH="${REPO_ROOT}/images/shared/vault-fetch.sh"

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

for f in "$SEED_RESTORE" "$VAULT_FETCH"; do
    [[ -f "$f" ]] || { echo "FATAL: missing $f" >&2; exit 1; }
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

# Stub curl: record the requested URL; serve the passphrase only at the
# canonical KV v2 location, fail like `curl -f` (exit 22) everywhere else.
cat > "$TMP/bin/curl" <<'STUB'
#!/bin/sh
for _a; do _url="$_a"; done
printf '%s\n' "$_url" >> "$STUB_URL_LOG"
case "$_url" in
    */v1/secrets/data/app/backup)
        printf '{"data":{"data":{"passphrase":"stub-passphrase"}}}' ;;
    *) exit 22 ;;
esac
STUB
chmod +x "$TMP/bin/curl"

# The script sources the library from its in-image path; point it at the repo copy.
sed "s#/usr/local/lib/vault-fetch.sh#${VAULT_FETCH}#" "$SEED_RESTORE" > "$TMP/seed-restore.sh"
: > "$TMP/archive.tar.gz.enc"

echo "==============================="
echo "  seed-restore Vault path"
echo "==============================="

STUB_URL_LOG="$TMP/urls" PATH="$TMP/bin:$PATH" \
    VAULT_ADDR=https://vault.invalid VAULT_TOKEN=t VAULT_MOUNT_SECRETS=secrets \
    MARIADB_REPLICA_SEED_ARCHIVE="$TMP/archive.tar.gz.enc" \
    BACKUP_PASSPHRASE_FILE="$TMP/absent" \
    bash "$TMP/seed-restore.sh" > "$TMP/out" 2>&1

if grep -q '/v1/secrets/data/app/backup$' "$TMP/urls" 2>/dev/null; then
    _pass "requests KV v2 path secrets/data/app/backup"
else
    _fail "did not request secrets/data/app/backup (asked: $(tr '\n' ' ' < "$TMP/urls" 2>/dev/null))"
fi

if grep -q 'Decrypting' "$TMP/out"; then
    _pass "passphrase resolved from Vault; seed proceeds to decryption"
else
    _fail "passphrase not resolved: $(grep -m1 'ERROR' "$TMP/out")"
fi

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
