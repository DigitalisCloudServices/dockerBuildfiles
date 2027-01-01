#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2154
# static-seal, rotation, migration and self-init checks. Sourced by
# test-openbao-image.sh, which owns the helpers (start, bao, wait_log, status_rc, _pass, _fail)
# and the variables (NAME, VOL, WORK, OPENBAO_IMAGE).

STATIC_ID=(-e VAULT_SEAL_TYPE=static -e VAULT_STATIC_SEAL_KEY_ID=key-1)
key_mount() { echo "-v ${WORK}/$1:/run/secrets/$2:ro"; }
new_key() { openssl rand 32 > "${WORK}/$1"; chmod 644 "${WORK}/$1"; }
# reset: a new, empty data volume and no Shamir key files on the host.
reset() { docker rm -fv "${NAME}" >/dev/null 2>&1; docker volume rm "${VOL}" >/dev/null 2>&1; rm -f "${WORK}"/secrets/k?; }
wait_state() { for _ in $(seq "${2:-40}"); do [ "$(status_rc)" = "$1" ] && return 0; sleep 1; done; return 1; }
LOOP_MSG='checking for Docker secret unseal keys'

new_key static1.key; new_key static2.key

echo "Static seal (VAULT_SEAL_TYPE=static)"
reset
# shellcheck disable=SC2046
start "${STATIC_ID[@]}" $(key_mount static1.key vault_static_seal_key)
wait_state 2 && _pass "fresh start on the static seal, uninitialised" \
    || _fail "static start: $(docker logs "${NAME}" 2>&1 | tail -3)"
init="$(bao operator init -recovery-shares=3 -recovery-threshold=2 -format=json 2>&1)"
[ "$(status_rc)" = 0 ] && printf '%s' "${init}" | grep -q recovery_keys \
    && _pass "init with recovery shares leaves it unsealed, no Shamir key file mounted" || _fail "init: ${init}"
! docker logs "${NAME}" 2>&1 | grep -q "${LOOP_MSG}" \
    && _pass "the Shamir unseal loop did not run" || _fail "loop ran under the static seal"
# shellcheck disable=SC2046
start "${STATIC_ID[@]}" $(key_mount static1.key vault_static_seal_key)
wait_state 0 && _pass "restart unseals itself from the key file" \
    || _fail "sealed after restart: $(docker logs "${NAME}" 2>&1 | tail -3)"

echo "Static seal: key rotation (current and previous key)"
ROT=(-e VAULT_SEAL_TYPE=static -e VAULT_STATIC_SEAL_KEY_ID=key-2 -e VAULT_STATIC_SEAL_PREVIOUS_KEY_ID=key-1)
# shellcheck disable=SC2046
start "${ROT[@]}" $(key_mount static2.key vault_static_seal_key) $(key_mount static1.key vault_static_seal_key_previous)
wait_state 0 && _pass "new current key plus previous key: restart unseals" \
    || _fail "rotation: $(docker logs "${NAME}" 2>&1 | grep -iE 'error|fatal' | tail -3)"
[ "$(docker exec "${NAME}" grep -c 'previous_key' /vault/config/vault.hcl)" = 2 ] \
    && _pass "previous_key and previous_key_id rendered" || _fail "previous lines not rendered"
# shellcheck disable=SC2046
start -e VAULT_SEAL_TYPE=static -e VAULT_STATIC_SEAL_KEY_ID=key-2 $(key_mount static2.key vault_static_seal_key)
wait_state 0 && _pass "after rotation the new key alone unseals (previous dropped)" \
    || _fail "new key alone: $(docker logs "${NAME}" 2>&1 | grep -iE 'error|fatal' | tail -3)"
[ "$(docker exec "${NAME}" grep -c 'previous_key' /vault/config/vault.hcl)" = 0 ] \
    && _pass "no previous_key lines without VAULT_STATIC_SEAL_PREVIOUS_KEY_ID" \
    || _fail "stray previous lines: $(docker exec "${NAME}" grep -n 'previous_key' /vault/config/vault.hcl)"

echo "Static seal: refusals and disabled"
# shellcheck disable=SC2046
start -e VAULT_SEAL_TYPE=static $(key_mount static1.key vault_static_seal_key)
wait_log 'FATAL' 10
docker logs "${NAME}" 2>&1 | grep -q 'FATAL: VAULT_SEAL_TYPE=static needs VAULT_STATIC_SEAL_KEY_ID' \
    && _pass "missing key id refused" || _fail "missing id: $(docker logs "${NAME}" 2>&1 | tail -2)"
start "${STATIC_ID[@]}"
wait_log 'FATAL' 10
docker logs "${NAME}" 2>&1 | grep -q 'FATAL: VAULT_SEAL_TYPE=static needs the key file /run/secrets/vault_static_seal_key' \
    && _pass "missing key file refused" || _fail "missing file: $(docker logs "${NAME}" 2>&1 | tail -2)"
# shellcheck disable=SC2046
start "${ROT[@]}" $(key_mount static2.key vault_static_seal_key)
wait_log 'FATAL' 10
docker logs "${NAME}" 2>&1 | grep -q 'FATAL: VAULT_STATIC_SEAL_PREVIOUS_KEY_ID is set but the key file /run/secrets/vault_static_seal_key_previous is missing' \
    && _pass "previous id without its key file refused" || _fail "missing previous: $(docker logs "${NAME}" 2>&1 | tail -2)"
# shellcheck disable=SC2046
start "${STATIC_ID[@]}" -e VAULT_SEAL_DISABLED=true $(key_mount static2.key vault_static_seal_key)
wait_log 'Seal: static' 10
docker exec "${NAME}" grep -E 'disabled +=  *"true"' /vault/config/vault.hcl >/dev/null \
    && _pass "disabled=true rendered into the static seal block" || _fail "static disabled not rendered"
wait_log "${LOOP_MSG}" 20 && _pass "with the seal disabled the Shamir loop runs" \
    || _fail "no Shamir loop with disabled=true"

echo "Self-init (/vault/config/init.d)"
mkdir -p "${WORK}/init.d"
cat > "${WORK}/init.d/10-mounts.hcl" <<'HCL'
initialize "mounts" {
  request "enable-kv" {
    operation = "update"
    path      = "sys/mounts/selfinit"
    data      = { type = "kv", options = { version = "2" } }
  }
  request "enable-userpass" {
    operation = "update"
    path      = "sys/auth/userpass"
    data      = { type = "userpass" }
  }
}
HCL
cat > "${WORK}/init.d/20-policy.hcl" <<'HCL'
initialize "policy" {
  request "probe-policy" {
    operation = "update"
    path      = "sys/policies/acl/probe"
    data      = { policy = "path \"selfinit/data/*\" { capabilities = [\"create\", \"read\", \"update\"] }\npath \"sys/mounts\" { capabilities = [\"read\"] }" }
  }
  request "probe-user" {
    operation = "update"
    path      = "auth/userpass/users/probe"
    data      = { password = "probe-pass-${NOT_A_VAR}", token_policies = ["probe"] }
  }
}
HCL
reset
# shellcheck disable=SC2046
start "${STATIC_ID[@]}" $(key_mount static1.key vault_static_seal_key) -v "${WORK}/init.d:/vault/config/init.d:ro"
wait_state 0 60 && _pass "self-init on empty storage: initialised and unsealed with no operator init" \
    || _fail "self-init: $(docker logs "${NAME}" 2>&1 | grep -iE 'error|fatal|initialize' | tail -4)"
[ "$(docker exec "${NAME}" sh -c 'grep -c "^initialize" /vault/config/vault.hcl')" = 2 ] \
    && grep -q 'Self-init: appended /vault/config/init.d/10-mounts.hcl' <<<"$(docker logs "${NAME}" 2>&1)" \
    && _pass "init.d files appended in sorted order" \
    || _fail "init.d not appended: $(docker exec "${NAME}" grep -n '^initialize' /vault/config/vault.hcl)"
docker exec "${NAME}" grep -q 'probe-pass-${NOT_A_VAR}' /vault/config/vault.hcl \
    && _pass "init.d content is not run through envsubst" || _fail "init.d went through envsubst"
# Self-init's root token is never returned; the audit log shows it revoking itself at the end.
lg="$(docker logs "${NAME}" 2>&1)"
grep -q '"type":"response".*"path":"auth/token/revoke-self"' <<<"${lg}" \
    && _pass "self-init revoked its root token (audit: auth/token/revoke-self)" || _fail "no root token revocation in the audit log"
ut="$(docker exec "${NAME}" vault write -field=token auth/userpass/login/probe password='probe-pass-${NOT_A_VAR}' 2>&1)"
vt() { docker exec -e VAULT_TOKEN="${ut}" "${NAME}" vault "$@"; }
vt secrets list 2>&1 | grep -q '^selfinit/' && _pass "self-init mount enabled and the policy-bound user works" \
    || _fail "self-init result: ${ut} / $(vt secrets list 2>&1 | tail -3)"
kvout="$(vt kv put -mount=selfinit probe k=v 2>&1)" && _pass "kv-v2 mount at selfinit/ is writable under the policy" \
    || _fail "kv put under the self-init policy: ${kvout}"
vt token lookup 2>&1 | grep -q 'policies.*probe' && _pass "login token carries the self-init policy" || _fail "token lookup"
[ "$(docker exec "${NAME}" sh -c 'ls /run/secrets' | tr '\n' ' ')" = "vault_static_seal_key " ] \
    && _pass "only the static key is on the host side: no Shamir shares, no root token file" \
    || _fail "unexpected secrets: $(docker exec "${NAME}" ls /run/secrets)"
d_order="$(docker exec "${NAME}" grep -n '^# self-init:' /vault/config/vault.hcl | sed 's/.*init.d\///' | tr '\n' ' ')"
[ "${d_order}" = "10-mounts.hcl 20-policy.hcl " ] && _pass "init.d files appended sorted: ${d_order}" || _fail "init.d order: ${d_order}"

echo "Self-init refused without an auto-unseal seal"
# shellcheck disable=SC2046
start -v "${WORK}/init.d:/vault/config/init.d:ro"
wait_log 'FATAL' 10
docker logs "${NAME}" 2>&1 | grep -q 'FATAL: /vault/config/init.d has self-init files but VAULT_SEAL_TYPE is not static or gcpckms' \
    && _pass "init.d files with no seal type refused" || _fail "init.d no seal: $(docker logs "${NAME}" 2>&1 | tail -2)"
mkdir -p "${WORK}/empty.d"
reset
start -v "${WORK}/empty.d:/vault/config/init.d:ro"
wait_log 'core: security barrier not initialized' 20 && _pass "an empty init.d changes nothing" \
    || _fail "empty init.d: $(docker logs "${NAME}" 2>&1 | tail -2)"

echo "Migration Shamir to static and back (operator unseal -migrate)"
reset
start
wait_state 2
init="$(bao operator init -key-shares=3 -key-threshold=2 -format=json 2>&1)"
shamir=(); while IFS= read -r k; do shamir+=("$k"); done < <(printf '%s' "${init}" | sed -n 's/^ *"\([0-9a-f]\{64,\}\)",\{0,1\}$/\1/p' | head -3)
root="$(printf '%s' "${init}" | sed -n 's/^ *"root_token": *"\([^"]*\)".*/\1/p')"
tok() { docker exec -e VAULT_TOKEN="${root}" "${NAME}" vault "$@"; }
bao operator unseal "${shamir[0]}" >/dev/null; bao operator unseal "${shamir[1]}" >/dev/null
tok secrets enable -path=mig kv-v2 >/dev/null 2>&1; tok kv put -mount=mig probe v=kept >/dev/null 2>&1
# shellcheck disable=SC2046
start "${STATIC_ID[@]}" $(key_mount static1.key vault_static_seal_key)
wait_state 2 && _pass "Shamir volume under a static seal config starts sealed, awaiting migration" || _fail "migrate start"
mig="$(bao operator unseal -migrate "${shamir[0]}" 2>&1; bao operator unseal -migrate "${shamir[1]}" 2>&1)"
[ "$(status_rc)" = 0 ] && _pass "unseal -migrate with the Shamir keys moves it to the static seal" || _fail "migrate: ${mig}"
# shellcheck disable=SC2046
start "${STATIC_ID[@]}" $(key_mount static1.key vault_static_seal_key)
wait_state 0 && [ "$(tok kv get -mount=mig -field=v probe 2>&1)" = kept ] \
    && _pass "plain restart unseals itself, data and root token kept" || _fail "after migrate restart: $(tok kv get -mount=mig probe 2>&1 | tail -2)"
# shellcheck disable=SC2046
start "${STATIC_ID[@]}" -e VAULT_SEAL_DISABLED=true $(key_mount static1.key vault_static_seal_key)
wait_state 2 && _pass "static seal disabled=true starts sealed, awaiting migration back" || _fail "back start"
mig="$(bao operator unseal -migrate "${shamir[0]}" 2>&1; bao operator unseal -migrate "${shamir[1]}" 2>&1)"
[ "$(status_rc)" = 0 ] && _pass "unseal -migrate with the recovery keys moves it back to Shamir" || _fail "migrate back: ${mig}"
for k in 0 1 2; do printf '%s' "${shamir[$k]}" > "${WORK}/secrets/k$((k+1))"; done
start
wait_state 0 && [ "$(tok kv get -mount=mig -field=v probe 2>&1)" = kept ] \
    && _pass "Shamir restart auto-unseals from the key files, data kept" || _fail "after back-migrate restart: $(docker logs "${NAME}" 2>&1 | grep '\[openbao\]' | tail -3)"
