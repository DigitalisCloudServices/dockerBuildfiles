#!/usr/bin/env bash
# Regression test for images/php-fpm/php-custom.ini and the FPM pool config
# (PFPM-05, P1-12).
#
# Usage: IMAGE=php-fpm:test ./tests/ci/test-php-custom-ini.sh
#        (without IMAGE the image is built from images/php-fpm)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
INI="${REPO_ROOT}/images/php-fpm/php-custom.ini"
IMAGE="${IMAGE:-}"
DOCKER="${DOCKER:-docker}"
PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

if grep -nE '^[[:space:]]*#' "$INI"; then
    _fail "php-custom.ini uses '#' comments (PHP INI comments are ';')"
else
    _pass "php-custom.ini has no '#' comment lines"
fi

if grep -nE '^[[:space:]]*(register_globals|session\.hash_function|safe_mode|magic_quotes_[a-z]+)[[:space:]]*=' "$INI"; then
    _fail "php-custom.ini sets directives that PHP no longer has"
else
    _pass "php-custom.ini has no removed directives"
fi

if [[ -z "$IMAGE" ]]; then
    IMAGE="ci-php-fpm-ini:local"
    "$DOCKER" build -q -t "$IMAGE" "$REPO_ROOT/images/php-fpm" >/dev/null || { echo "FATAL: build failed" >&2; exit 1; }
fi

php_in_image() {
    "$DOCKER" run --rm --entrypoint php "$@"
}

out="$(php_in_image "$IMAGE" -d display_startup_errors=1 -d display_errors=stderr --ini 2>&1)"
if grep -q 'conf.d/php-custom.ini' <<<"$out"; then
    _pass "php --ini lists php-custom.ini"
else
    _fail "php --ini does not list php-custom.ini"
fi
if grep -qiE 'warning|parse error|syntax error|deprecated' <<<"$out"; then
    _fail "php --ini reports startup problems: $(grep -iE 'warning|error|deprecated' <<<"$out" | head -3)"
else
    _pass "php --ini reports no warnings or parse errors"
fi

expect() {
    local key=$1 want=$2 got
    got="$(php_in_image "${@:3}" "$IMAGE" -r "echo var_export(ini_get('$key'), true);" 2>&1)"
    if [[ "$got" == "$want" ]]; then
        _pass "$key = $want"
    else
        _fail "$key: expected $want, got $got"
    fi
}

expect expose_php "''"
expect allow_url_fopen "''"
expect allow_url_include "''"
expect display_errors "'0'"
expect session.use_strict_mode "'1'"
expect session.cookie_httponly "'1'"
expect session.cookie_samesite "'Lax'"
expect date.timezone "'UTC'"
expect memory_limit "'256M'"
expect upload_max_filesize "'64M'"
expect post_max_size "'64M'"
expect memory_limit "'512M'" -e PHP_MEMORY_LIMIT=512M
expect upload_max_filesize "'128M'" -e PHP_UPLOAD_LIMIT=128M
expect session.cookie_secure "'1'" -e PHP_SESSION_COOKIE_SECURE=1

if "$DOCKER" run --rm --entrypoint php-fpm "$IMAGE" -t >/dev/null 2>&1; then
    _pass "php-fpm -t accepts the pool configuration"
else
    _fail "php-fpm -t rejects the pool configuration"
fi

if "$DOCKER" run --rm --entrypoint php-fpm "$IMAGE" -tt 2>&1 | grep -qE 'clear_env = no'; then
    _pass "pool passes the container environment by default"
else
    _fail "pool does not pass the container environment by default"
fi

echo "Passed: $PASS  Failed: $FAIL"
[[ $FAIL -eq 0 ]]
