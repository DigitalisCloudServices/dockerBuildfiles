#!/bin/sh
# Dozzle — Vault-aware entrypoint. Dozzle always runs with its login.
#
# Fetches the Dozzle login from Vault (secrets/app/dozzle.{username,password}) and writes
# /data/users.yml with `dozzle generate` for Dozzle's simple auth provider. Dozzle's own default
# provider is `none`, which serves every container's logs to anyone who can reach it, so this
# entrypoint refuses to start (exit 1) instead of starting without a login.
# It refuses when:
#   - there is no username, or the password is empty, shorter than 32 characters or a placeholder;
#   - DOZZLE_AUTH_PROVIDER is anything but `simple`, or an --auth-provider flag is passed.
# No environment, dev included, has a way round it. No message ever holds the password.
#
# Without Vault (VAULT_ADDR or VAULT_TOKEN unset), DOZZLE_USERNAME and DOZZLE_PASSWORD from the
# environment are used under the same rule. Both are unset before exec: Dozzle v10 reads its
# login from users.yml only.

set -e

. /usr/local/lib/vault-fetch.sh

_MIN_PASSWORD_LENGTH=32

# _refuse REASON: stops the container. REASON never holds the password.
_refuse() {
    printf '[dozzle-vault] ERROR: %s. Refusing to start: Dozzle always requires its login.\n' "$1" >&2
    exit 1
}

# Prints why the password is weak, or nothing when it is strong. Never prints the password.
_password_weakness() {
    _pw="$1"
    if [ -z "${_pw}" ]; then
        echo "is empty"
    elif [ "${#_pw}" -lt "${_MIN_PASSWORD_LENGTH}" ]; then
        echo "is shorter than ${_MIN_PASSWORD_LENGTH} characters"
    else
        case "$(printf '%s' "${_pw}" | tr '[:upper:]' '[:lower:]')" in
            *replace_me* | *replace-me* | *changeme* | *change_me* | *change-me*)
                echo "is a placeholder"
                ;;
        esac
    fi
}

# Writes /data/users.yml readable by its owner only, replacing the file in one step.
_write_users_yml() {
    (umask 077 && /dozzle generate "$1" --name "$1" --password "$2" >/data/users.yml.tmp) ||
        _refuse "dozzle generate could not write /data/users.yml"
    mv -f /data/users.yml.tmp /data/users.yml
}

_wait_for_vault() {
    _delay=2
    printf '[dozzle] Waiting for Vault at %s ...\n' "${VAULT_ADDR}" >&2
    while true; do
        _status="$(curl -sf -o /dev/null -w '%{http_code}' \
            --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
            "${VAULT_ADDR}/v1/sys/health" 2>/dev/null || printf '000')"
        case "${_status}" in
            200|429|473)
                printf '[dozzle] Vault ready (HTTP %s).\n' "${_status}" >&2
                return 0
                ;;
            *)
                printf '[dozzle] Vault not ready (HTTP %s) — retrying in %ds...\n' \
                    "${_status}" "${_delay}" >&2
                sleep "${_delay}"
                _delay=$(( _delay < 30 ? _delay * 2 : 30 ))
                ;;
        esac
    done
}

case "${DOZZLE_AUTH_PROVIDER:-simple}" in
    simple) ;;
    *) _refuse "DOZZLE_AUTH_PROVIDER=${DOZZLE_AUTH_PROVIDER} is not allowed" ;;
esac
for _arg in "$@"; do
    case "${_arg}" in
        --auth-provider*) _refuse "the --auth-provider flag is not allowed" ;;
    esac
done

mkdir -p /data

if [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ]; then
    if [ "${VAULT_WAIT_TIMEOUT_S:-120}" != "0" ]; then
        _wait_for_vault
    fi
    # Dozzle credentials moved from config/app/dozzle → secrets/app/dozzle (fields unchanged).
    vault_secrets_load \
        "DOZZLE_USERNAME ${VAULT_MOUNT_SECRETS:-secrets} app/dozzle username warn" \
        "DOZZLE_PASSWORD ${VAULT_MOUNT_SECRETS:-secrets} app/dozzle password warn"
fi

[ -n "${DOZZLE_USERNAME:-}" ] ||
    _refuse "no Dozzle username: provide secrets/app/dozzle in Vault or DOZZLE_USERNAME"
_why="$(_password_weakness "${DOZZLE_PASSWORD:-}")"
[ -z "${_why}" ] || _refuse "the Dozzle password ${_why}"

_write_users_yml "${DOZZLE_USERNAME}" "${DOZZLE_PASSWORD}"

unset DOZZLE_USERNAME DOZZLE_PASSWORD
export DOZZLE_AUTH_PROVIDER=simple
exec /dozzle "$@"
