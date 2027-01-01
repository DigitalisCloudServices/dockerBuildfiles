#!/bin/sh
set -eu

APISIX_HOME=/usr/local/apisix
_VAULT_SVC=apisix

_wait_for_vault() {
  _delay=2
  printf '[apisix] Waiting for Vault at %s ...\n' "${VAULT_ADDR}" >&2
  while true; do
    _status="$(curl -sf -o /dev/null -w '%{http_code}' \
      --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
      "${VAULT_ADDR}/v1/sys/health" 2>/dev/null || printf '000')"
    case "${_status}" in
      200|429|473)
        printf '[apisix] Vault ready (HTTP %s).\n' "${_status}" >&2
        return 0
        ;;
      *)
        printf '[apisix] Vault not ready (HTTP %s) — retrying in %ds...\n' "${_status}" "${_delay}" >&2
        sleep "${_delay}"
        _delay=$(( _delay < 30 ? _delay * 2 : 30 ))
        ;;
    esac
  done
}

_pem_escape() {
  awk 'BEGIN { ORS = "\\n" } { print }'
}

_fatal() {
  printf '[apisix] FATAL: %s — refusing to start.\n' "$1" >&2
  exit 1
}

_vault=false
if [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ]; then
  # shellcheck source=shared/vault-fetch.sh
  . /usr/local/lib/vault-fetch.sh
  [ "${VAULT_WAIT_TIMEOUT_S:-120}" = "0" ] || _wait_for_vault
  printf '[apisix] Fetching secrets from Vault (%s)\n' "${VAULT_ADDR}" >&2
  _vault=true
fi

# APISIX_VAULT_ENV: space-separated ENVVAR=mount/path#field. With Vault configured each
# variable is fetched (a failed fetch keeps the value already in the environment); every one
# must end up non-empty. A multi-line value (a PEM) is also exported as ENVVAR_PEM with its
# newlines written as \n, for a double-quoted "${{ENVVAR_PEM}}" in apisix.yaml.
_missing=""
# shellcheck disable=SC2086
for _ve in ${APISIX_VAULT_ENV:-}; do
  _ve_var="${_ve%%=*}"
  _ve_src="${_ve#*=}"
  case "${_ve_var}" in
    ''|[0-9]*|*[!A-Za-z0-9_]*) _fatal "APISIX_VAULT_ENV entry '${_ve}' does not start with a variable name" ;;
  esac
  case "${_ve_src}" in
    ?*/?*#?*) ;;
    *) _fatal "APISIX_VAULT_ENV entry '${_ve}' is not ENVVAR=mount/path#field" ;;
  esac
  _ve_path="${_ve_src#*/}"
  [ "${_vault}" = false ] || vault_secrets_load "${_ve_var} ${_ve_src%%/*} ${_ve_path%#*} ${_ve_path##*#} warn"
  eval "_val=\${${_ve_var}:-}"
  if [ -z "${_val}" ]; then
    _missing="${_missing} ${_ve_var} (Vault ${_ve_src})"
    continue
  fi
  case "${_val}" in
    *"
"*) export "${_ve_var}_PEM=$(printf '%s\n' "${_val}" | _pem_escape)" ;;
  esac
done
[ -z "${_missing}" ] || _fatal "required secrets missing:${_missing}"

# Certificates from the tls_certs volume, \n-escaped like the multi-line secrets above.
for _pf in "APISIX_UPSTREAM_CA_PEM ${APISIX_UPSTREAM_CA_FILE}" \
  "APISIX_SERVER_CERT_PEM ${APISIX_SERVER_CERT_FILE}" "APISIX_SERVER_KEY_PEM ${APISIX_SERVER_KEY_FILE}" \
  "APISIX_CLIENT_CERT_PEM ${APISIX_CLIENT_CERT_FILE}" "APISIX_CLIENT_KEY_PEM ${APISIX_CLIENT_KEY_FILE}"; do
  _pf_file="${_pf#* }"
  [ -f "${_pf_file}" ] || continue
  [ -r "${_pf_file}" ] || _fatal "${_pf_file} is not readable by uid $(id -u)"
  _pf_pem="$(_pem_escape < "${_pf_file}")"
  export "${_pf%% *}=${_pf_pem}"
done

APISIX_WAF_MODE="${APISIX_WAF_MODE:-On}"
case "${APISIX_WAF_MODE}" in
  On|DetectionOnly|Off) ;;
  *) _fatal "APISIX_WAF_MODE must be On, DetectionOnly or Off (got '${APISIX_WAF_MODE}')" ;;
esac
APISIX_WAF_PARANOIA="${APISIX_WAF_PARANOIA:-1}"
case "${APISIX_WAF_PARANOIA}" in
  1|2|3|4) ;;
  *) _fatal "APISIX_WAF_PARANOIA must be 1-4 (got '${APISIX_WAF_PARANOIA}')" ;;
esac
APISIX_WAF_INBOUND_THRESHOLD="${APISIX_WAF_INBOUND_THRESHOLD:-5}"
APISIX_WAF_OUTBOUND_THRESHOLD="${APISIX_WAF_OUTBOUND_THRESHOLD:-4}"
APISIX_WAF_REQUEST_BODY_LIMIT="${APISIX_WAF_REQUEST_BODY_LIMIT:-131072}"
for _var in APISIX_WAF_INBOUND_THRESHOLD APISIX_WAF_OUTBOUND_THRESHOLD APISIX_WAF_REQUEST_BODY_LIMIT; do
  eval "_val=\${${_var}}"
  case "${_val}" in
    ''|0|*[!0-9]*) _fatal "${_var} must be a positive integer (got '${_val}')" ;;
  esac
done
APISIX_WAF_OVERSIZE_BODY="${APISIX_WAF_OVERSIZE_BODY:-reject}"
case "${APISIX_WAF_OVERSIZE_BODY}" in
  reject|pass) ;;
  *) _fatal "APISIX_WAF_OVERSIZE_BODY must be reject or pass (got '${APISIX_WAF_OVERSIZE_BODY}')" ;;
esac
APISIX_WAF_WORDPRESS="${APISIX_WAF_WORDPRESS:-true}"
case "${APISIX_WAF_WORDPRESS}" in
  true|false) ;;
  *) _fatal "APISIX_WAF_WORDPRESS must be true or false (got '${APISIX_WAF_WORDPRESS}')" ;;
esac

umask 027

if [ ! -f "${APISIX_HOME}/conf/config.yaml" ]; then
  if [ -z "${APISIX_SSL_TRUSTED_CERTIFICATE:-}" ]; then
    if [ -f "${APISIX_UPSTREAM_CA_FILE}" ]; then
      APISIX_SSL_TRUSTED_CERTIFICATE="${APISIX_UPSTREAM_CA_FILE}"
    else
      APISIX_SSL_TRUSTED_CERTIFICATE=system
    fi
  fi
  export APISIX_SSL_TRUSTED_CERTIFICATE
  # shellcheck disable=SC2016
  envsubst '${APISIX_SSL_TRUSTED_CERTIFICATE}' \
    < "${APISIX_HOME}/conf/config.yaml.tpl" > "${APISIX_HOME}/conf/config.yaml"
  if [ "${APISIX_WAF_MODE}" != "Off" ]; then
    cat "${APISIX_HOME}/conf/waf/config-waf.yaml" >> "${APISIX_HOME}/conf/config.yaml"
  fi
fi

_waf_active=false
APISIX_WAF_GLOBAL_RULE='{"id":"apisix-waf","plugins":{}}'
if [ "${APISIX_WAF_MODE}" != "Off" ]; then
  if grep -q 'name: coraza-filter' "${APISIX_HOME}/conf/config.yaml"; then
    APISIX_WAF_RULE_ENGINE="${APISIX_WAF_MODE}"
    [ "${APISIX_WAF_MODE}" != "DetectionOnly" ] || APISIX_WAF_OVERSIZE_BODY=pass
    export APISIX_WAF_RULE_ENGINE APISIX_WAF_PARANOIA \
      APISIX_WAF_INBOUND_THRESHOLD APISIX_WAF_OUTBOUND_THRESHOLD APISIX_WAF_REQUEST_BODY_LIMIT APISIX_WAF_OVERSIZE_BODY
    # Site overrides, bind-mounted: before.conf goes in ahead of the CRS rules (exclusions,
    # ctl rules, tx overrides), after.conf after them (SecRuleRemoveById/ByTag, extra rules).
    # A file that is there but cannot be read would otherwise drop out of the rule set unnoticed.
    _waf_site_dir="${APISIX_HOME}/conf/waf/site"
    _waf_site=""
    for _sf in before.conf after.conf; do
      [ -e "${_waf_site_dir}/${_sf}" ] || continue
      [ -f "${_waf_site_dir}/${_sf}" ] && [ -r "${_waf_site_dir}/${_sf}" ] \
        || _fatal "${_waf_site_dir}/${_sf} is not a file readable by uid $(id -u)"
      _waf_site="${_waf_site:+${_waf_site},}${_sf}"
    done
    # _waf_site_cat <file>: the site file with a newline after it, so a last line without one
    # cannot run into the directive that follows.
    _waf_site_cat() {
      [ ! -e "${_waf_site_dir}/$1" ] || { cat "${_waf_site_dir}/$1"; printf '\n'; }
    }
    _waf_filter='[]'
    if [ -n "${APISIX_WAF_EXCLUDE_ROUTES:-}" ]; then
      # shellcheck disable=SC2086
      _waf_filter="$(printf '%s\n' ${APISIX_WAF_EXCLUDE_ROUTES} | jq -Rsc 'split("\n") | map(select(length > 0)) | [["route_id", "!", "in", .]]')"
    fi
    APISIX_WAF_GLOBAL_RULE="$(
      {
        # shellcheck disable=SC2016
        envsubst '${APISIX_WAF_RULE_ENGINE} ${APISIX_WAF_PARANOIA} ${APISIX_WAF_INBOUND_THRESHOLD} ${APISIX_WAF_OUTBOUND_THRESHOLD} ${APISIX_WAF_REQUEST_BODY_LIMIT}' \
          < "${APISIX_HOME}/conf/waf/waf.conf.tpl"
        if [ "${APISIX_WAF_WORDPRESS}" = "true" ]; then
          cat "${APISIX_HOME}/conf/waf/wordpress-rule-exclusions-config.conf" \
            "${APISIX_HOME}/conf/waf/wordpress-rule-exclusions-before.conf"
        fi
        _waf_site_cat before.conf
        printf 'Include @owasp_crs/*.conf\n'
        cat "${APISIX_HOME}/conf/waf/waf-after.conf"
        _waf_site_cat after.conf
      } | jq -Rsc --argjson filter "${_waf_filter}" \
        --arg body "$(envsubst '${APISIX_WAF_REQUEST_BODY_LIMIT} ${APISIX_WAF_OVERSIZE_BODY}' < "${APISIX_HOME}/conf/waf/waf-body.lua.tpl")" '
        (if ($filter | length) > 0 then {_meta: {filter: $filter}} else {} end) as $meta
        | {id: "apisix-waf", plugins: {
            "serverless-pre-function": ({phase: "access", functions: [$body]} + $meta),
            "coraza-filter": ({conf: {directives_map: {default: [.]}, default_directives: "default"}} + $meta)
          }}'
    )"
    # APISIX hands the directives to Coraza only on the first request, and a parse error then
    # answers every request with 503 while the status API stays healthy. Compile them here with
    # the same wasm module so a bad rule stops the container instead.
    WAF_CHECK_CONF="$(printf '%s' "${APISIX_WAF_GLOBAL_RULE}" | jq -c '.plugins["coraza-filter"].conf')" \
      /usr/local/openresty/bin/resty -I "${APISIX_HOME}/deps/share/lua/5.1" \
      --main-conf 'env WAF_CHECK_CONF;' --http-conf 'wasm_vm wasmtime;' -e '
        local wasm = require("resty.proxy-wasm")
        local plugin = assert(wasm.load("coraza-filter", "/usr/local/apisix/wasm/coraza-proxy-wasm.wasm"))
        os.exit(wasm.on_configure(plugin, os.getenv("WAF_CHECK_CONF")) and 0 or 1)' \
      || _fatal "the WAF directives do not compile in Coraza (error above; site files: ${_waf_site:-none})"
    _waf_active=true
    printf '[apisix] WAF: Coraza + OWASP CRS, mode=%s paranoia=%s inbound_threshold=%s wordpress=%s body_limit=%s oversize=%s site=%s\n' \
      "${APISIX_WAF_MODE}" "${APISIX_WAF_PARANOIA}" "${APISIX_WAF_INBOUND_THRESHOLD}" "${APISIX_WAF_WORDPRESS}" \
      "${APISIX_WAF_REQUEST_BODY_LIMIT}" "${APISIX_WAF_OVERSIZE_BODY}" "${_waf_site:-none}" >&2
  else
    printf '[apisix] WARNING: config.yaml does not load the coraza-filter wasm plugin — WAF is NOT active.\n' >&2
  fi
else
  printf '[apisix] WARNING: APISIX_WAF_MODE=Off — WAF is NOT active.\n' >&2
fi
export APISIX_WAF_GLOBAL_RULE

_waf_inject() {
  _file="${APISIX_HOME}/conf/apisix.yaml"
  if grep -q '"id":"apisix-waf"' "${_file}" && ! grep -q '^global_rules: \[{"id":"apisix-waf"' "${_file}"; then
    return 0
  fi
  _base="$(grep -v -e '^#END' -e '^global_rules: \[{"id":"apisix-waf"' "${_file}")"
  if printf '%s\n' "${_base}" | grep -q '^global_rules:'; then
    printf '[apisix] WARNING: apisix.yaml defines its own global_rules without the WAF rule — add "- ${APISIX_WAF_GLOBAL_RULE}" to it; WAF is NOT active.\n' >&2
    return 0
  fi
  printf '%s\nglobal_rules: [%s]\n#END\n' "${_base}" "${APISIX_WAF_GLOBAL_RULE}" > "${_file}"
}

if [ -f "${APISIX_HOME}/conf/apisix.yaml.tpl" ]; then
  umask 077
  _vars="$(env | sed -n 's/^\(APISIX_[A-Za-z0-9_]*\)=.*/${\1}/p' | tr '\n' ' ')"
  envsubst "${_vars}" < "${APISIX_HOME}/conf/apisix.yaml.tpl" > "${APISIX_HOME}/conf/apisix.yaml"
  tail -n 1 "${APISIX_HOME}/conf/apisix.yaml" | grep -q '^#END' \
    || printf '[apisix] WARNING: rendered apisix.yaml does not end with #END — APISIX will not load it.\n' >&2
  printf '[apisix] Rendered apisix.yaml from template.\n' >&2
  [ "${_waf_active}" = "false" ] || _waf_inject
elif [ "${_waf_active}" = "true" ]; then
  if grep -q ' /usr/local/apisix/conf/apisix.yaml ' /proc/self/mountinfo 2>/dev/null; then
    grep -q 'coraza-filter' "${APISIX_HOME}/conf/apisix.yaml" \
      || printf '[apisix] WARNING: mounted apisix.yaml has no WAF global rule — mount apisix.yaml.tpl instead to get it injected; WAF is NOT active.\n' >&2
  else
    _waf_inject
  fi
fi
unset APISIX_WAF_GLOBAL_RULE

exec /docker-entrypoint.sh "$@"
