#!/usr/bin/env bash
# Every internal TLS server in these images accepts TLS 1.3 only. A client
# that speaks only TLS 1.2 must be refused, so the line that says so is checked in each image.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

expect_lines() { # label file regex expected-value
    local found
    found="$(sed -nE "s/$3/\\1/p" "$REPO_ROOT/$2")"
    if [[ "$found" == "$4" ]]; then
        _pass "$1"
    else
        _fail "$1: expected '$4', found '${found//$'\n'/ | }'"
    fi
}

expect_lines "redis8: tls-protocols is TLSv1.3 only" \
    images/redis8/entrypoint.sh '^tls-protocols "(.*)"$' "TLSv1.3"
expect_lines "redis (7, the rollback image): tls-protocols is TLSv1.3 only" \
    images/redis/redis.conf.tpl '^tls-protocols "(.*)"$' "TLSv1.3"
expect_lines "mariadb-primary: tls_version is TLSv1.3 only" \
    images/mariadb-primary/mariadb-primary.cnf '^tls_version[[:space:]]*=[[:space:]]*(.*)$' "TLSv1.3"
expect_lines "mariadb-replica: tls_version is TLSv1.3 only" \
    images/mariadb-replica/mariadb-replica.cnf '^tls_version[[:space:]]*=[[:space:]]*(.*)$' "TLSv1.3"
expect_lines "postfix: smtpd_tls_protocols is TLSv1.3 or later" \
    images/postfix/main.cf.tpl '^smtpd_tls_protocols[[:space:]]*=[[:space:]]*(.*)$' ">=TLSv1.3"
expect_lines "postfix: smtpd_tls_mandatory_protocols is TLSv1.3 or later" \
    images/postfix/main.cf.tpl '^smtpd_tls_mandatory_protocols[[:space:]]*=[[:space:]]*(.*)$' ">=TLSv1.3"

# PQ plan 4.5: the no-op rotate setting is gone from both images.
for f in images/mariadb-primary/db-encryption.cnf images/mariadb-replica/db-encryption.cnf; do
    if grep -q '^innodb_encryption_rotate_key_age' "$REPO_ROOT/$f"; then
        _fail "$f still sets innodb_encryption_rotate_key_age"
    else
        _pass "$f does not set innodb_encryption_rotate_key_age"
    fi
done

echo "tls13-only: ${PASS} passed, ${FAIL} failed"
[[ $FAIL -eq 0 ]]
