#!/usr/bin/env bash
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

expect_lines "redis8: tls-groups puts the ML-KEM hybrids in a tier ahead of X25519" \
    images/redis8/entrypoint.sh '^tls-groups (.*)$' \
    "X25519MLKEM768:SecP384r1MLKEM1024/X25519:prime256v1"

expect_lines "postfix: tls_eecdh_auto_curves puts the ML-KEM hybrids in a tier ahead of X25519" \
    images/postfix/main.cf.tpl '^tls_eecdh_auto_curves = (.*)$' \
    "X25519MLKEM768:SecP384r1MLKEM1024/X25519:X448:prime256v1:secp384r1:secp521r1"

echo "mlkem-first-groups: ${PASS} passed, ${FAIL} failed"
[[ $FAIL -eq 0 ]]
