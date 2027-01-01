#!/usr/bin/env bash
# Regression test for the standalone MariaDB TLS fallback (post-quantum plan 2.1).
#
# selfgen_tls (images/shared/self-generate.sh) makes the self-signed CA and server certificate a
# MariaDB container uses when it has neither Vault nor Docker secrets. They were RSA-2048; the
# CA is now ECDSA P-384 signing with SHA-384 and the server key ECDSA P-256, as in our
# internal CA, and an RSA certificate left by an older image is replaced at the next start.
#
# Runs the real function against a temporary persist directory and a temporary stand-in for
# /etc/mysql/ssl (_SG_SSL_DIR); `chown` is stubbed because the mysql user is only in the image.
# No Docker, no network.
#
# Usage: ./tests/ci/test-selfgen-tls-ec.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SELFGEN="${REPO_ROOT}/images/shared/self-generate.sh"

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

[[ -f "$SELFGEN" ]] || { echo "FATAL: missing $SELFGEN" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/chown"
chmod +x "$TMP/bin/chown"

PERSIST="$TMP/persist"
SSL="$TMP/ssl"
export _SG_SSL_DIR="$SSL"

# run_selfgen — selfgen_tls in a fresh shell, as an entrypoint sources it.
run_selfgen() {
    PATH="$TMP/bin:$PATH" sh -c '. "$1"; selfgen_tls "$2" test-db' sh "$SELFGEN" "$PERSIST" 2>&1
}

# mode <file> — the permission bits, on GNU and BSD stat.
mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

echo "==============================="
echo "  selfgen_tls: ECDSA, not RSA"
echo "==============================="

out="$(run_selfgen)"
[[ "$out" == *"Generated self-signed TLS certificate"* ]] && _pass "a fresh directory generates a certificate" ||
    _fail "no certificate generated: $out"

ca_text="$(openssl x509 -in "$PERSIST/ca.crt" -noout -text)"
srv_text="$(openssl x509 -in "$PERSIST/server.crt" -noout -text)"

[[ "$ca_text" == *"ASN1 OID: secp384r1"* ]] && _pass "the CA key is ECDSA P-384" || _fail "the CA key is not P-384"
[[ "$srv_text" == *"ASN1 OID: prime256v1"* ]] && _pass "the server key is ECDSA P-256" || _fail "the server key is not P-256"
[[ "$ca_text" == *"Signature Algorithm: ecdsa-with-SHA384"* ]] && _pass "the CA is signed with SHA-384" || _fail "the CA signature is not SHA-384"
[[ "$srv_text" == *"Signature Algorithm: ecdsa-with-SHA384"* ]] && _pass "the server certificate is signed with SHA-384" || _fail "the server signature is not SHA-384"
if grep -rqE 'BEGIN RSA PRIVATE KEY|rsaEncryption' "$PERSIST" "$SSL" 2>/dev/null ||
    [[ "$ca_text$srv_text" == *rsaEncryption* ]]; then
    _fail "an RSA key or certificate is left behind"
else
    _pass "no RSA key or certificate anywhere"
fi
openssl verify -CAfile "$PERSIST/ca.crt" "$PERSIST/server.crt" > /dev/null 2>&1 &&
    _pass "the server certificate verifies against the CA" || _fail "the server certificate does not verify"

for f in ca.crt server.crt server.key; do
    cmp -s "$PERSIST/$f" "$SSL/$f" && _pass "$f is installed in the SSL directory" || _fail "$f is not in the SSL directory"
done
[[ "$(mode "$SSL/server.key")" == 600 ]] && _pass "the installed server key is mode 600" ||
    _fail "the installed server key is mode $(mode "$SSL/server.key")"
[[ "$(mode "$PERSIST/ca.key")" == 600 ]] && _pass "the CA key is mode 600" || _fail "the CA key is mode $(mode "$PERSIST/ca.key")"

echo ""
echo "==============================="
echo "  selfgen_tls: reuse and migration"
echo "==============================="

before="$(cksum "$PERSIST/server.crt" "$PERSIST/server.key")"
out="$(run_selfgen)"
[[ "$out" == *"Reusing existing TLS certificate"* && "$(cksum "$PERSIST/server.crt" "$PERSIST/server.key")" == "$before" ]] &&
    _pass "a current ECDSA certificate is reused unchanged" || _fail "the ECDSA certificate was not reused: $out"

# An RSA pair left by an image from before 2026-12.
openssl genrsa -out "$PERSIST/server.key" 2048 2> /dev/null
openssl req -new -x509 -days 30 -key "$PERSIST/server.key" -out "$PERSIST/server.crt" -subj "/CN=old" 2> /dev/null
out="$(run_selfgen)"
if [[ "$out" == *"Generated self-signed TLS certificate"* ]] &&
    [[ "$(openssl x509 -in "$PERSIST/server.crt" -noout -text)" == *"ASN1 OID: prime256v1"* ]]; then
    _pass "an RSA server key from an older image is replaced by ECDSA P-256"
else
    _fail "the RSA key was kept: $out"
fi

# A key without its certificate is not a certificate to reuse.
rm "$PERSIST/server.crt"
out="$(run_selfgen)"
[[ "$out" == *"Generated self-signed TLS certificate"* && -f "$PERSIST/server.crt" ]] &&
    _pass "a missing server certificate is generated again" || _fail "a missing certificate was not regenerated: $out"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
