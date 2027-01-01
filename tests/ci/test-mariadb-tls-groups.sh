#!/usr/bin/env bash
# the MariaDB 12 images negotiate the ML-KEM hybrid first, and fall back to X25519.
#
# MariaDB has no TLS group setting; it takes OpenSSL's. The UBI 10 base sets OPENSSL_CONF to its
# FIPS configuration, under which a client with OpenSSL 3.5's default groups (ProxySQL, the api,
# the admin tools) gets P-256 and an X25519-only client is refused. The image points OPENSSL_CONF
# at the distribution's standard configuration (the system crypto policy, ML-KEM hybrids first).
# This boots the image standalone and handshakes with the running server, three clients:
#   OpenSSL defaults          -> X25519MLKEM768
#   X25519 offered before ML-KEM -> X25519MLKEM768 (the server asks again for the hybrid)
#   X25519 only (no ML-KEM)   -> X25519
#
# Usage: IMAGE=mariadb-primary:test ./tests/ci/test-mariadb-tls-groups.sh
#        (without IMAGE the primary is built from images/mariadb-primary at 12.3.4-ubi10)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
IMAGE="${IMAGE:-}"
DOCKER="${DOCKER:-docker}"
NAME="ci-mariadb12-tls-$$"
PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
cleanup() { "$DOCKER" rm -fv "$NAME" >/dev/null 2>&1; }
trap cleanup EXIT

if [[ -z "$IMAGE" ]]; then
    IMAGE="ci-mariadb-primary:$$"
    "$DOCKER" build -q --build-arg MARIADB_VERSION=12.3.4-ubi10 \
        -f "$REPO_ROOT/images/mariadb-primary/Dockerfile" -t "$IMAGE" "$REPO_ROOT/images" >/dev/null \
        || { echo "build failed"; exit 1; }
fi

conf="$("$DOCKER" run --rm --entrypoint sh "$IMAGE" -c 'printf "%s %s" "$OPENSSL_CONF" "$(readlink -f "$OPENSSL_CONF")"')"
if [[ "$conf" == "/etc/mysql/openssl.cnf /etc/pki/tls/openssl.cnf" ]]; then
    _pass "OPENSSL_CONF is the standard configuration, not the FIPS one ($conf)"
else
    _fail "OPENSSL_CONF: expected '/etc/mysql/openssl.cnf /etc/pki/tls/openssl.cnf', found '$conf'"
fi

# Boot mariadbd through the official entrypoint only, so the same check serves the primary and
# the replica image (whose own entrypoint waits for a primary). The server certificate is made
# inside the container and handed to mysql.
"$DOCKER" run -d --name "$NAME" --user root --entrypoint sh -e MARIADB_ROOT_PASSWORD="ci-$$-Root-pw-1234" "$IMAGE" -c '
d=/etc/mysql/ssl; mkdir -p $d &&
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -days 1 -subj /CN=mariadb \
    -keyout $d/server.key -out $d/server.crt >/dev/null 2>&1 && cp $d/server.crt $d/ca.crt &&
chown mysql $d/* &&
exec docker-entrypoint.sh mariadbd --ssl-cert=$d/server.crt --ssl-key=$d/server.key --ssl-ca=$d/ca.crt' >/dev/null

up=0
for _ in $(seq 1 60); do
    if "$DOCKER" exec "$NAME" sh -c 'echo | openssl s_client -connect 127.0.0.1:3306 -starttls mysql 2>/dev/null | grep -q "^Protocol"' 2>/dev/null; then
        up=1; break
    fi
    sleep 2
done
if (( ! up )); then
    _fail "server did not accept TLS within 120 s"
    "$DOCKER" logs "$NAME" 2>&1 | tail -20
    echo "mariadb-tls-groups: ${PASS} passed, ${FAIL} failed"
    exit 1
fi

group() { # client groups ("" = OpenSSL's built-in defaults, no system policy)
    "$DOCKER" exec "$NAME" sh -c "echo | OPENSSL_CONF=/dev/null openssl s_client -connect 127.0.0.1:3306 \
        -starttls mysql ${1:+-groups $1} 2>&1" |
        sed -nE 's/^Negotiated TLS1.3 group: (.*)$/\1/p; s/^Peer Temp Key: ([^,]*),.*$/\1/p' | head -1
}
expect() { # label client-groups expected
    local got
    got="$(group "$2")"
    if [[ "$got" == "$3" ]]; then _pass "$1: $got"; else _fail "$1: expected $3, got '${got}'"; fi
}
expect "client with OpenSSL 3.5 default groups" "" X25519MLKEM768
expect "client sending an X25519 key share first" "X25519:X25519MLKEM768" X25519MLKEM768
expect "client without ML-KEM" "X25519" X25519

echo "mariadb-tls-groups: ${PASS} passed, ${FAIL} failed"
[[ $FAIL -eq 0 ]]
