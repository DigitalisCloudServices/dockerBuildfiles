#!/usr/bin/env bash
# _pass/_fail always return 0, so `check && _pass || _fail` is a safe if-then-else here.
# shellcheck disable=SC2015
# the OpenBao image (images/openbao) as built, run the way compose runs vault
# (cap_drop ALL plus the compose caps, the /vault paths, unseal keys under /run/secrets).
#
#   Shamir (default): starts on TLS, initialises through the `vault` shim, and unseals
#   itself from the key files after a restart.
#   KMS switch on: the declarative plugin stanza carries the baked binary's sha256 and
#   OpenBao launches the plugin (no credentials here, so it stops there).
#   Disabled, a missing variable and an unknown type behave as in the Vault image.
#   Static seal: unseals itself from /run/secrets/vault_static_seal_key with no Shamir
#   loop, rotates through a previous key, refuses a missing id or file, migrates from and back
#   to Shamir with `operator unseal -migrate`; self-init files in /vault/config/init.d are
#   applied on first start, the root token is revoked, and they are refused without an auto seal.
#
# Usage: OPENBAO_IMAGE=<image> ./tests/ci/test-openbao-image.sh

# No pipefail: `docker logs | grep -q` stops reading at the first match, and pipefail then reports
# the writer's broken pipe as a failed check (or, after `!`, as a passed one).
set -u

OPENBAO_IMAGE="${OPENBAO_IMAGE:-${IMAGE:-build/openbao:latest}}"
WORK="$(mktemp -d)"
NAME="openbao-image-test-$$"
VOL="${NAME}-data"
trap 'docker rm -fv "${NAME}" >/dev/null 2>&1; docker volume rm "${VOL}" >/dev/null 2>&1; rm -rf "${WORK}"' EXIT

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

mkdir -p "${WORK}/tls/vault" "${WORK}/tls/ca" "${WORK}/secrets"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=vault \
    -addext subjectAltName=IP:127.0.0.1,DNS:vault \
    -keyout "${WORK}/tls/vault/server.key" -out "${WORK}/tls/vault/server.crt" >/dev/null 2>&1
cp "${WORK}/tls/vault/server.crt" "${WORK}/tls/ca/ca.crt"
chmod 644 "${WORK}/tls/vault/server.key"

KMS_ENV=(-e VAULT_SEAL_TYPE=gcpckms -e GOOGLE_PROJECT=p -e GOOGLE_REGION=europe-west2
         -e VAULT_GCPCKMS_SEAL_KEY_RING=kr -e VAULT_GCPCKMS_SEAL_CRYPTO_KEY=ck
         -e GOOGLE_APPLICATION_CREDENTIALS=/run/secrets/none.json)

# start [docker env args...]: the compose vault service, minus networks and healthcheck.
start() {
    docker rm -fv "${NAME}" >/dev/null 2>&1
    local s=()
    for k in 1 2 3; do
        [ -f "${WORK}/secrets/k${k}" ] && s+=(-v "${WORK}/secrets/k${k}:/run/secrets/vault_unseal_key_${k}:ro")
    done
    docker run -d --name "${NAME}" -p 127.0.0.1::8200 --cap-drop ALL --cap-add SETGID --cap-add SETUID \
        --cap-add CHOWN --cap-add DAC_OVERRIDE --security-opt no-new-privileges:true \
        -e VAULT_ADDR=https://127.0.0.1:8200 -e VAULT_CACERT=/vault/tls/ca/ca.crt \
        -v "${VOL}:/vault/data" -v "${WORK}/tls:/vault/tls:ro" ${s[@]+"${s[@]}"} "$@" \
        "${OPENBAO_IMAGE}" >/dev/null
}
# wait_log <pattern> [seconds]: until the log matches or the container stops.
wait_log() {
    for _ in $(seq "${2:-20}"); do
        docker logs "${NAME}" 2>&1 | grep -qiE "$1" && return 0
        [ "$(docker inspect -f '{{.State.Running}}' "${NAME}")" = true ] || return 1
        sleep 1
    done
    return 1
}
bao() { docker exec "${NAME}" vault "$@"; }
status_rc() { local rc=0; bao status >/dev/null 2>&1 || rc=$?; echo "${rc}"; }

echo "Image"
docker run --rm --entrypoint sh "${OPENBAO_IMAGE}" -c \
    'vault version | grep -q "^OpenBao v2\." && [ "$(readlink /usr/local/bin/vault)" = bao ]' \
    && _pass "vault is a shim to bao (OpenBao 2.x)" || _fail "vault shim"
[ "$(docker run --rm --entrypoint sh "${OPENBAO_IMAGE}" -c 'find / -xdev -perm /6000 -type f | wc -l')" -eq 0 ] \
    && _pass "no setuid/setgid files" || _fail "setuid/setgid files present"
docker run --rm --entrypoint sh "${OPENBAO_IMAGE}" -c '[ ! -e /vault/tls ]' \
    && _pass "no /vault/tls (a fresh tls_certs volume keeps root as its owner)" \
    || _fail "/vault/tls exists: an empty tls_certs volume would be seeded with its owner"

echo "Shamir (VAULT_SEAL_TYPE unset)"
start
wait_log 'OpenBao server started|core: security barrier not initialized' \
    && _pass "starts on TLS" || _fail "did not start: $(docker logs "${NAME}" 2>&1 | tail -3)"
docker exec "${NAME}" ps -o user,args | grep -q '^openbao .*bao server' \
    && _pass "server runs as openbao" || _fail "server user: $(docker exec "${NAME}" ps -o user,args)"
for _ in $(seq 20); do [ "$(status_rc)" = 2 ] && break; sleep 1; done
init="$(bao operator init -key-shares=5 -key-threshold=3 -format=json 2>&1)"
for k in 1 2 3; do
    printf '%s' "${init}" | sed -n 's/^ *"\([0-9a-f]\{64,\}\)",\{0,1\}$/\1/p' | sed -n "${k}p" > "${WORK}/secrets/k${k}"
done
[ -s "${WORK}/secrets/k3" ] && _pass "initialised through the vault shim" || _fail "init: ${init}"
start
for _ in $(seq 30); do [ "$(status_rc)" = 0 ] && break; sleep 1; done
[ "$(status_rc)" = 0 ] && _pass "auto-unseals from /run/secrets after restart" \
    || _fail "still sealed: $(docker logs "${NAME}" 2>&1 | grep '\[openbao\]' | tail -3)"
port="$(docker port "${NAME}" 8200/tcp | head -1 | sed 's/.*://')"
root="$(printf '%s' "${init}" | sed -n 's/^ *"root_token": *"\([^"]*\)".*/\1/p')"
tok() { docker exec -e VAULT_TOKEN="${root}" "${NAME}" vault "$@"; }
tok audit list 2>/dev/null | grep -q '^file/ *file' && _pass "declared audit device file/ is live" \
    || _fail "audit: $(tok audit list 2>&1 | tail -2)"
tok secrets enable -path=t kv-v2 >/dev/null 2>&1
tok kv put -mount=t probe v=AUDIT-SENTINEL-42 >/dev/null 2>&1
sleep 1
docker logs "${NAME}" 2>&1 | grep -q '"type":"request".*"path":"t/data/probe"' \
    && ! docker logs "${NAME}" 2>&1 | grep -q 'AUDIT-SENTINEL-42' \
    && _pass "audit logs the write to stdout, value hashed (log_raw=false)" \
    || _fail "audit log: $(docker logs "${NAME}" 2>&1 | grep -c '"type":"request"') request lines"
hs() { openssl s_client -connect "127.0.0.1:${port}" "$@" </dev/null 2>&1; }
# "New, TLSv1.3, Cipher is TLS_..." is printed only for a completed handshake. A "Protocol" line is no
# evidence: some OpenSSL versions print it on failure, others only once a session ticket has arrived.
tls13="$(hs -tls1_3)"
grep -q '^New, TLSv1\.3, Cipher is TLS_' <<<"${tls13}" && _pass "TLS 1.3 handshake accepted" \
    || _fail "TLS 1.3: $(grep -E 'Cipher is|error|alert' <<<"${tls13}" | head -3)"
# The server's own refusal: s_client prints "Protocol: TLSv1.2" even when the handshake fails.
hs -tls1_2 | grep -q 'alert protocol version' && _pass "TLS 1.2 handshake refused (tls_min_version = tls13)" \
    || _fail "TLS 1.2 not refused: $(hs -tls1_2 | grep -E 'Cipher is|error' | head -3)"

echo "KMS switch on (VAULT_SEAL_TYPE=gcpckms)"
start "${KMS_ENV[@]}"
wait_log 'plugin process exited|FATAL' 20
hcl="$(docker exec "${NAME}" cat /vault/config/vault.hcl 2>/dev/null || docker cp "${NAME}:/vault/config/vault.hcl" - 2>/dev/null)"
printf '%s' "${hcl}" | grep -qE 'sha256sum = "[0-9a-f]{64}"' \
    && printf '%s' "${hcl}" | grep -q 'plugin_auto_download = false' \
    && printf '%s' "${hcl}" | grep -qE 'key_ring +=  *"kr"' \
    && printf '%s' "${hcl}" | grep -qE 'disabled +=  *"false"' \
    && _pass "plugin stanza pinned, auto-download off, seal rendered" || _fail "on: ${hcl}"
docker logs "${NAME}" 2>&1 | grep -q 'GCP CKMS wrapper' \
    && docker logs "${NAME}" 2>&1 | grep -q 'plugin=/usr/local/libexec/openbao/openbao-plugin-kms-gcp' \
    && _pass "OpenBao launched the baked KMS plugin" \
    || _fail "no plugin launch: $(docker logs "${NAME}" 2>&1 | tail -4)"

echo "Disabled and refusals"
start -e VAULT_SEAL_DISABLED=true "${KMS_ENV[@]}"
wait_log 'plugin process exited|FATAL' 10
docker cp "${NAME}:/vault/config/vault.hcl" "${WORK}/disabled.hcl" >/dev/null 2>&1
grep -qE 'disabled +=  *"true"' "${WORK}/disabled.hcl" && _pass "disabled=true rendered" \
    || _fail "disabled: $(tail -4 "${WORK}/disabled.hcl")"
start -e VAULT_SEAL_TYPE=gcpckms -e GOOGLE_PROJECT=p
wait_log 'FATAL' 10
docker logs "${NAME}" 2>&1 | grep -q 'FATAL: VAULT_SEAL_TYPE=gcpckms needs GOOGLE_REGION' \
    && _pass "missing variable refused" || _fail "missing: $(docker logs "${NAME}" 2>&1 | tail -2)"
start -e VAULT_SEAL_TYPE=awskms
wait_log 'FATAL' 10
docker logs "${NAME}" 2>&1 | grep -q 'FATAL: unsupported VAULT_SEAL_TYPE=awskms' \
    && _pass "unknown type refused" || _fail "unknown: $(docker logs "${NAME}" 2>&1 | tail -2)"

# shellcheck source=tests/ci/openbao-static-seal-tests.sh
. "$(dirname "${BASH_SOURCE[0]}")/openbao-static-seal-tests.sh"

echo "Passed: ${PASS}  Failed: ${FAIL}"
[ "${FAIL}" -eq 0 ]
