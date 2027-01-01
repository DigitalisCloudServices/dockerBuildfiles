#!/usr/bin/env bash
# _pass/_fail always return 0, so `check && _pass || _fail` is a safe if-then-else here.
# shellcheck disable=SC2015
# The kong image: refuses to start without its credential outside development, starts with one, and
# puts the JWT public key where kong.yml has __API_JWT_PUBLIC_KEY_PLACEHOLDER__.
#
# Usage: IMAGE=<image> ./tests/ci/test-kong-image.sh

set -uo pipefail

IMAGE="${IMAGE:?set IMAGE to the image to test}"
N="kong-test-$$"
WORK="$(mktemp -d)"
trap 'docker rm -f "${N}" >/dev/null 2>&1; rm -rf "${WORK}"' EXIT

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${WORK}/key" 2>/dev/null
openssl pkey -in "${WORK}/key" -pubout -out "${WORK}/pub"
# shellcheck disable=SC2016 # the variable is for the image to expand
printf '%s\n' '_format_version: "3.0"' 'consumers:' '  - username: test' \
    '    basicauth_credentials:' '      - username: test' '        password: $KONG_BASIC_AUTH_PASSWORD' \
    '    jwt_secrets:' '      - key: test' '        algorithm: RS256' \
    '        rsa_public_key: __API_JWT_PUBLIC_KEY_PLACEHOLDER__' > "${WORK}/kong.yml"
chmod 755 "${WORK}"
chmod 644 "${WORK}/kong.yml"
RUN=(-e KONG_DATABASE=off -v "${WORK}/kong.yml:/etc/kong/kong.yml:ro")

out="$(timeout 60 docker run --rm --name "${N}" "${RUN[@]}" "${IMAGE}" 2>&1)"
rc=$?
[ "${rc}" -eq 1 ] && grep -q "KONG_BASIC_AUTH_PASSWORD is empty" <<< "${out}" \
    && _pass "refuses to start without the credential" || _fail "no credential: rc=${rc} $(tail -2 <<< "${out}")"

docker run -d --name "${N}" "${RUN[@]}" -e KONG_BASIC_AUTH_PASSWORD=ci-test-only \
    -e KONG_JWT_API_PUBLIC_KEY="$(cat "${WORK}/pub")" "${IMAGE}" >/dev/null
ok=no
for _ in $(seq 45); do docker exec "${N}" kong health >/dev/null 2>&1 && { ok=yes; break; }; sleep 1; done
[ "${ok}" = yes ] && _pass "starts with the credential and the JWT public key" || _fail "does not start: $(docker logs --tail 5 "${N}" 2>&1)"
# One YAML line, with the key's line breaks as \n escapes. Kong has parsed it to get this far.
line="$(docker exec "${N}" grep rsa_public_key /tmp/kong-rendered.yml)"
got="$(printf '%b' "$(sed -n 's/.*rsa_public_key: "\(.*\)"$/\1/p' <<< "${line}")")"
[ "${got}" = "$(cat "${WORK}/pub")" ] && _pass "the placeholder holds the public key" || _fail "rendered: ${line}"

echo "Passed: ${PASS}  Failed: ${FAIL}"
[ "${FAIL}" -eq 0 ]
