#!/bin/sh
# vault_secrets_load DESCRIPTOR [DESCRIPTOR ...]
#
# Each DESCRIPTOR is a space-separated string:
#   "VARNAME MOUNT PATH FIELD MODE"
#
# MODE:
#   required           — export env var; exit 1 if Vault unreachable or field empty
#   warn               — export env var; warn and keep existing $VARNAME on failure
#   warn:FBFILE        — export env var; warn and read FBFILE on Vault failure
#   file:DESTFILE      — write to DESTFILE; exit 1 if Vault unreachable or field empty
#   file:DESTFILE:warn — write to DESTFILE; warn and skip on failure
#
# Required env: VAULT_ADDR, VAULT_TOKEN
# Optional env: VAULT_CACERT    (default: /certs/ca/ca.crt)
#               _VAULT_SVC      (default: vault) — log line prefix, set per-service

# _vault_raw MOUNT PATH FIELD
# Fetches a single KV v2 field from Vault. Writes the value to stdout.
# Returns 1 if curl fails (unreachable, auth error, non-2xx); returns 0 if curl
# succeeds even when the field is absent (jq outputs empty string in that case).
_vault_raw() {
    _raw_response="$(
        printf 'X-Vault-Token: %s\n' "${VAULT_TOKEN}" \
            | curl -sf \
                -H @- \
                --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
                "${VAULT_ADDR}/v1/${1}/data/${2}" 2>/dev/null
    )" || return 1
    printf '%s' "${_raw_response}" | jq -r ".data.data.${3} // empty"
}

vault_secrets_load() {
    for _desc; do
        # shellcheck disable=SC2086
        set -- ${_desc}
        if [ "$#" -lt 5 ]; then
            printf '[%s] ERROR: descriptor needs 5 fields (got %d): %s\n' \
                "${_VAULT_SVC:-vault}" "$#" "${_desc}" >&2
            return 1
        fi
        _vsl_var="$1"; _vsl_mount="$2"; _vsl_path="$3"; _vsl_field="$4"; _vsl_mode="$5"

        _vsl_value=""
        _vsl_vault_ok=false
        if [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ]; then
            if _vsl_value="$(_vault_raw "${_vsl_mount}" "${_vsl_path}" "${_vsl_field}")"; then
                _vsl_vault_ok=true
            else
                printf '[%s] WARN: Vault unreachable for %s/%s.%s\n' \
                    "${_VAULT_SVC:-vault}" "${_vsl_mount}" "${_vsl_path}" "${_vsl_field}" >&2
            fi
        fi

        if [ -z "${_vsl_value}" ]; then
            case "${_vsl_mode}" in
                required)
                    printf '[%s] ERROR: Could not fetch %s/%s.%s (%s)\n' \
                        "${_VAULT_SVC:-vault}" "${_vsl_mount}" "${_vsl_path}" "${_vsl_field}" "${_vsl_var}" >&2
                    return 1
                    ;;
                warn)
                    if [ "${_vsl_vault_ok}" = "true" ]; then
                        printf '[%s] WARN: %s/%s.%s is empty in Vault; keeping existing $%s\n' \
                            "${_VAULT_SVC:-vault}" "${_vsl_mount}" "${_vsl_path}" "${_vsl_field}" "${_vsl_var}" >&2
                    else
                        printf '[%s] WARN: Vault unavailable for %s; keeping existing $%s\n' \
                            "${_VAULT_SVC:-vault}" "${_vsl_path}.${_vsl_field}" "${_vsl_var}" >&2
                    fi
                    continue
                    ;;
                warn:*)
                    _vsl_fb="${_vsl_mode#warn:}"
                    if [ -f "${_vsl_fb}" ]; then
                        _vsl_value="$(cat "${_vsl_fb}")"
                    else
                        printf '[%s] WARN: Vault unavailable for %s; no fallback at %s\n' \
                            "${_VAULT_SVC:-vault}" "${_vsl_var}" "${_vsl_fb}" >&2
                        continue
                    fi
                    ;;
                file:*:warn)
                    printf '[%s] WARN: Vault unavailable; skipping file write for %s\n' \
                        "${_VAULT_SVC:-vault}" "${_vsl_var}" >&2
                    continue
                    ;;
                file:*)
                    printf '[%s] ERROR: Could not fetch %s/%s.%s for file write (%s)\n' \
                        "${_VAULT_SVC:-vault}" "${_vsl_mount}" "${_vsl_path}" "${_vsl_field}" "${_vsl_var}" >&2
                    return 1
                    ;;
            esac
        fi

        case "${_vsl_mode}" in
            file:*)
                _vsl_dest="${_vsl_mode#file:}"
                _vsl_dest="${_vsl_dest%:warn}"
                mkdir -p "$(dirname "${_vsl_dest}")"
                printf '%s\n' "${_vsl_value}" > "${_vsl_dest}"
                ;;
            *)
                export "${_vsl_var}=${_vsl_value}"
                ;;
        esac
    done
}
