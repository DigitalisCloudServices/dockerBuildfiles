#!/usr/bin/env bash
# ProxySQL's client port offers a certificate from the internal CA, accepts TLS 1.3
# only, and refuses the app user without TLS. Runs the built image with no backends: ProxySQL
# authenticates the client before it needs one, so the login outcome is what is checked.
#
# Usage: IMAGE=proxysql:test ./tests/ci/test-proxysql-frontend-tls.sh
#        (without IMAGE the image is built from images/proxysql)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
IMAGE="${IMAGE:-}"
DOCKER="${DOCKER:-docker}"
NAME="ci-proxysql-tls-$$"
PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

TMP="$(mktemp -d)"
cleanup() { "$DOCKER" rm -fv "$NAME" "$NAME-nocert" "$NAME-open" >/dev/null 2>&1; rm -rf "$TMP"; }
trap cleanup EXIT

if [[ -z "$IMAGE" ]]; then
    IMAGE="ci-proxysql-tls:local"
    "$DOCKER" build -q -t "$IMAGE" "$REPO_ROOT/images/proxysql" >/dev/null || { echo "FATAL: build failed" >&2; exit 1; }
fi

# A CA and a server certificate for the host name "proxysql", made the way cert-gen makes them
# (ECDSA P-384 CA, ECDSA P-256 leaf, dual EKU is not needed here).
mkdir -p "$TMP/certs/ca" "$TMP/certs/proxysql"
"$DOCKER" run --rm --user root --entrypoint sh -v "$TMP/certs:/certs" "$IMAGE" -c '
set -e
cd /certs
openssl ecparam -name secp384r1 -genkey -noout -out ca/ca.key
openssl req -x509 -new -key ca/ca.key -sha384 -days 2 -subj /CN=ci-internal-ca \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign -out ca/ca.crt
openssl ecparam -name prime256v1 -genkey -noout -out proxysql/server.key
openssl req -new -key proxysql/server.key -subj /CN=proxysql \
    -addext subjectAltName=DNS:proxysql,DNS:localhost,IP:127.0.0.1 -out proxysql/server.csr
openssl x509 -req -in proxysql/server.csr -CA ca/ca.crt -CAkey ca/ca.key -CAcreateserial -days 2 \
    -copy_extensions copy -out proxysql/server.crt
rm -f ca/ca.key proxysql/server.csr ca/ca.srl
chmod -R a+rX /certs' >/dev/null 2>&1 || { echo "FATAL: could not make the test certificates" >&2; exit 1; }

run_proxysql() {
    local name=$1; shift
    "$DOCKER" run -d --name "$name" \
        -e PROXYSQL_ADMIN_PASSWORD=ci-admin-pass \
        -e PROXYSQL_MONITOR_PASSWORD=ci-monitor-pass \
        -e MARIADB_PASSWORD=ci-app-pass \
        -e PROXYSQL_PRIMARY_HOST=192.0.2.10 \
        -e PROXYSQL_REPLICA_HOST=192.0.2.20 \
        "$@" "$IMAGE" >/dev/null
}

wait_admin() {
    for _ in $(seq 1 30); do
        "$DOCKER" exec "$1" sh -c 'MYSQL_PWD=ci-admin-pass mysql -h 127.0.0.1 -P 6032 -u proxyadmin -N -B -e "SELECT 1"' 2>/dev/null | grep -q 1 && return 0
        sleep 1
    done
    return 1
}

# Handshake with a client that has no OPENSSL_CONF (the image's own would stop it speaking TLS 1.2).
handshake() { # container port extra-s_client-args...
    local c=$1 p=$2; shift 2
    "$DOCKER" exec "$c" sh -c "echo | env -u OPENSSL_CONF openssl s_client -connect 127.0.0.1:$p -starttls mysql $* 2>&1"
}

login() { # container mysql-args... (the statement is cut off after 5 s: no backend is reachable)
    local c=$1; shift
    "$DOCKER" exec "$c" sh -c "MYSQL_PWD=ci-app-pass timeout 5 mysql -h 127.0.0.1 -P 6033 -u app $* -e 'SELECT 1' 2>&1"
}

echo "TLS required, internal CA certificate present"
run_proxysql "$NAME" -v "$TMP/certs:/certs:ro"
wait_admin "$NAME" || { _fail "admin interface did not come up"; "$DOCKER" logs "$NAME" 2>&1 | tail -20; exit 1; }

for port in 6033 6032; do
    out="$(handshake "$NAME" "$port" -tls1_2 -CAfile /certs/ca/ca.crt)"
    if grep -q '^New, (NONE)' <<<"$out"; then _pass ":$port refuses a TLS 1.2 client"; else _fail ":$port accepted TLS 1.2"; fi
    out="$(handshake "$NAME" "$port" -tls1_3 -CAfile /certs/ca/ca.crt -verify_hostname proxysql -verify_return_error)"
    if grep -q 'Verify return code: 0 (ok)' <<<"$out" && grep -q '^New, TLSv1.3' <<<"$out"; then
        _pass ":$port: TLS 1.3, certificate verifies against the internal CA for the host name proxysql"
    else
        _fail ":$port: TLS 1.3 handshake with the internal CA failed: $(grep -m1 -E 'verify error|error' <<<"$out")"
    fi
done
out="$(handshake "$NAME" 6033 -groups X25519MLKEM768:X25519 -CAfile /certs/ca/ca.crt)"
if grep -q '^Negotiated TLS1.3 group: X25519MLKEM768' <<<"$out"; then _pass ":6033 negotiates X25519MLKEM768"; else _fail ":6033 group: $(grep -m1 -i group <<<"$out")"; fi

out="$(login "$NAME" --skip-ssl)"
if grep -q 'SSL is required' <<<"$out"; then _pass "plaintext login of the app user is refused (SSL is required)"; else _fail "plaintext login not refused: $out"; fi
out="$(login "$NAME" --ssl-ca=/certs/ca/ca.crt --ssl-verify-server-cert)"
if grep -q 'Access denied' <<<"$out"; then _fail "TLS login of the app user was refused: $out"; else _pass "TLS login of the app user passes authentication"; fi

stats_login() { "$DOCKER" exec "$NAME" sh -c 'MYSQL_PWD=stats mysql -h 127.0.0.1 -P 6032 -u stats -e "SELECT 1" 2>&1'; }
if grep -q 'Access denied' <<<"$(stats_login)"; then _pass "the default stats:stats login is refused"; else _fail "stats:stats can log in to the admin port"; fi

echo "TLS required, certificate missing"
run_proxysql "$NAME-nocert"
sleep 3
if [[ "$("$DOCKER" inspect -f '{{.State.Running}}' "$NAME-nocert")" == "false" ]] &&
    "$DOCKER" logs "$NAME-nocert" 2>&1 | grep -q 'PROXYSQL_FRONTEND_REQUIRE_TLS=1 but'; then
    _pass "refuses to start without the certificate, and says why"
else
    _fail "started without the certificate, or gave no reason"
fi

echo "TLS not required (rollback), certificate missing"
run_proxysql "$NAME-open" -e PROXYSQL_FRONTEND_REQUIRE_TLS=0
wait_admin "$NAME-open" || { _fail "rollback: admin interface did not come up"; exit 1; }
out="$(login "$NAME-open" --skip-ssl)"
if grep -q 'Access denied' <<<"$out"; then _fail "rollback: plaintext login refused: $out"; else _pass "rollback: plaintext login passes authentication"; fi

echo "tls: ${PASS} passed, ${FAIL} failed"
[[ $FAIL -eq 0 ]]
