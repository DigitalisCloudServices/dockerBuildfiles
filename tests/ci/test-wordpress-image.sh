#!/usr/bin/env bash
# _pass/_fail always return 0, so `check && _pass || _fail` is a safe if-then-else here.
# shellcheck disable=SC2015
# The wordpress-fpm and wordpress-apache images: they deliver a mounted artifact, carry nothing of
# any one site, and never run with keys and salts that can be guessed.
#
# Usage: IMAGE=<image> ./tests/ci/test-wordpress-image.sh

set -uo pipefail

IMAGE="${IMAGE:?set IMAGE to the image to test}"
N="wordpress-test-$$"
WORK="$(mktemp -d)"
trap 'docker rm -fv "${N}-1" "${N}-2" >/dev/null 2>&1; rm -rf "${WORK}"' EXIT

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

mkdir -p "${WORK}/site/wp-content/mu-plugins"
echo '<?php // from the artifact' > "${WORK}/site/wp-content/mu-plugins/mine.php"
tar czf "${WORK}/artifact.tar.gz" -C "${WORK}" site
chmod -R a+rX "${WORK}"

echo "Delivery"
out="$(timeout 60 docker run --rm "${IMAGE}" 2>&1)"
rc=$?
[ "${rc}" -eq 1 ] && grep -q "No artifact provided" <<< "${out}" && _pass "no artifact: FATAL" || _fail "no artifact: rc=${rc} ${out}"
for i in 1 2; do
    docker run -d --name "${N}-${i}" -e WORDPRESS_DB_HOST=db -v "${WORK}/artifact.tar.gz:/run/artifact.tar.gz:ro" "${IMAGE}" >/dev/null
done
ok=no
for _ in $(seq 60); do
    docker exec "${N}-1" test -f /var/www/html/wp-config.php 2>/dev/null \
        && docker exec "${N}-2" test -f /var/www/html/wp-config.php 2>/dev/null && { ok=yes; break; }
    sleep 1
done
[ "${ok}" = yes ] && docker exec "${N}-1" test -f /var/www/html/wp-content/mu-plugins/mine.php \
    && _pass "the artifact is in place and WordPress is configured" || _fail "start: $(docker logs --tail 5 "${N}-1" 2>&1)"
grep -qE 'apache2|php-fpm' <<< "$(docker top "${N}-1")" && _pass "the server runs" || _fail "server: $(docker logs --tail 5 "${N}-1" 2>&1)"

echo "Keys and salts"
# keys <container>: the eight values, one per line.
keys() {
    # shellcheck disable=SC2016 # PHP, not shell
    docker exec "$1" php -r 'define("ABSPATH", "/tmp/none/"); mkdir("/tmp/none"); touch("/tmp/none/wp-settings.php");
        require "/var/www/html/wp-config.php";
        foreach (["AUTH_KEY","SECURE_AUTH_KEY","LOGGED_IN_KEY","NONCE_KEY","AUTH_SALT","SECURE_AUTH_SALT","LOGGED_IN_SALT","NONCE_SALT"] as $k) echo constant($k), "\n";' 2>/dev/null
}
all="$(keys "${N}-1"; keys "${N}-2")"
[ "$(wc -l <<< "${all}")" -eq 16 ] && [ "$(sort -u <<< "${all}" | wc -l)" -eq 16 ] \
    && [ "$(awk 'length($0) < 40' <<< "${all}" | wc -l)" -eq 0 ] \
    && _pass "every container gets its own random keys and salts" || _fail "keys and salts: $(sort <<< "${all}" | uniq -c | sort -rn | cut -c1-20 | head -3)"

# config <php after the require> [docker run args...]: run env-config.php on its own.
config() {
    local code=$1
    shift
    docker run --rm --entrypoint php "$@" "${IMAGE}" -r "require '/usr/local/share/wordpress/env-config.php'; ${code}" 2>&1
}
out="$(config 'echo "RAN";' -e SERVER_NAME=example.com)"
rc=$?
[ "${rc}" -eq 1 ] && grep -q "PHP_WORDPRESS_AUTH_KEY is not set" <<< "${out}" && ! grep -q RAN <<< "${out}" \
    && _pass "env-config.php refuses to run without keys" || _fail "no keys: rc=${rc} ${out}"
SALTS=()
for k in AUTH_KEY SECURE_AUTH_KEY LOGGED_IN_KEY NONCE_KEY AUTH_SALT SECURE_AUTH_SALT LOGGED_IN_SALT; do
    SALTS+=(-e "PHP_WORDPRESS_${k}=$(openssl rand -hex 32)")
done
out="$(config 'echo "RAN";' "${SALTS[@]}" -e PHP_WORDPRESS_NONCE_SALT=short)"
rc=$?
[ "${rc}" -eq 1 ] && grep -q "PHP_WORDPRESS_NONCE_SALT is not set or is shorter" <<< "${out}" && ! grep -q RAN <<< "${out}" \
    && _pass "env-config.php refuses a short key" || _fail "short key: rc=${rc} ${out}"
# shellcheck disable=SC2016
out="$(config 'echo strlen(AUTH_KEY), " ", NONCE_SALT, " ", WP_MEMORY_LIMIT, " ", PHP_VERSION === "x" ? "overwritten" : "kept";' "${SALTS[@]}" \
    -e PHP_WORDPRESS_DEFINE_NONCE_SALT=already-defined -e PHP_WORDPRESS_DEFINE_WP_MEMORY_LIMIT=64M -e PHP_WORDPRESS_DEFINE_PHP_VERSION=x)"
[ "${out}" = "64 already-defined 64M kept" ] && _pass "env-config.php defines what the environment names and keeps what is defined" \
    || _fail "constants: ${out}"

echo "Setup script"
# shellcheck disable=SC2016
out="$(docker run --rm --entrypoint sh "${IMAGE}" -c 'for c in init-wordpress.sh wp bash; do command -v $c; done')"
[ "$(wc -l <<< "${out}")" -eq 3 ] && _pass "init-wordpress.sh and the tools it needs are in the image" || _fail "tools: ${out}"

echo "Passed: ${PASS}  Failed: ${FAIL}"
[ "${FAIL}" -eq 0 ]
