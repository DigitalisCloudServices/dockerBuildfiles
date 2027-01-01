#!/bin/sh
# Kong 3.x does not expand $VAR references in the declarative config YAML.
# This script runs after the Vault entrypoint has exported all secrets as env
# vars (KONG_BASIC_AUTH_PASSWORD, KONG_PMA_ADMIN_PASSWORD, etc.) via
# "exec $@".  We preprocess kong.yml with envsubst so Kong loads real values.
set -e
umask 077

TEMPLATE=/etc/kong/kong.yml
RENDERED=/tmp/kong-rendered.yml

# envsubst (gettext) is not present in the Kong image; replicate it with awk.
# Processes each $VARNAME token left-to-right; the suffix after each match is
# fed back into the next iteration so substituted values are never re-scanned.
awk '
{
    line = $0
    out  = ""
    while (match(line, /\$[A-Za-z_][A-Za-z0-9_]*/)) {
        varname = substr(line, RSTART + 1, RLENGTH - 1)
        out = out substr(line, 1, RSTART - 1) \
              (varname in ENVIRON ? ENVIRON[varname] : "$" varname)
        line = substr(line, RSTART + RLENGTH)
    }
    print out line
}
' "${TEMPLATE}" > "${RENDERED}"
export KONG_DECLARATIVE_CONFIG="${RENDERED}"

_missing=""
for _var in $(grep -o '\$KONG_[A-Za-z0-9_]*' "${TEMPLATE}" | sort -u | sed 's/^\$//'); do
    [ -n "$(printenv "${_var}")" ] || _missing="${_missing} ${_var}"
done
if [ -n "${_missing}" ]; then
    if [ "${_KONG_DEV:-false}" = "true" ] || [ "${KONG_ALLOW_MISSING_SECRETS:-false}" = "true" ]; then
        printf '[kong] WARNING: %s referenced by %s but empty/unset; rendered as literal or empty values.\n' "${_missing# }" "${TEMPLATE}" >&2
    else
        printf '[kong] ERROR: %s referenced by %s but empty/unset. Refusing to start with predictable credentials; set ENV=dev or KONG_ALLOW_MISSING_SECRETS=true to override.\n' "${_missing# }" "${TEMPLATE}" >&2
        rm -f "${RENDERED}"
        exit 1
    fi
fi

# Append the internal CA as a ca_certificates entity.
# Kong 3.x db-less mode sets proxy_ssl_trusted_certificate at the nginx location
# level from ca_certificates entities linked to each service. The env var
# KONG_LUA_SSL_TRUSTED_CERTIFICATE only covers Lua cosocket connections (Redis,
# Vault); it does not affect upstream proxy_pass SSL verification.
# This block reads the cert at runtime (cert-gen runs before us) so no PEM
# content needs to be hardcoded in the template.
if [ -f /certs/ca/ca.crt ]; then
    printf '\nca_certificates:\n' >> "${RENDERED}"
    printf '  - id: 00000000-0000-0000-0000-000000000001\n' >> "${RENDERED}"
    printf '    cert: |\n' >> "${RENDERED}"
    sed 's/^/      /' /certs/ca/ca.crt >> "${RENDERED}"
fi

# Append the Kong mTLS client certificate as a certificates entity.
# Kong support confirmed: upstream.client_certificate is used by Kong's active
# health checker when probing upstream targets (prior to Kong 3.4 it was
# exclusively for health checks; from 3.4+ it covers both).  This lets the
# api-upstream active health check present a client cert to satisfy the API's
# CERT_REQUIRED mTLS, enabling automatic recovery without a Kong restart.
if [ -f /certs/kong/client.crt ] && [ -f /certs/kong/client.key ]; then
    printf '\ncertificates:\n' >> "${RENDERED}"
    printf '  - id: 00000000-0000-0000-0000-000000000002\n' >> "${RENDERED}"
    printf '    cert: |\n' >> "${RENDERED}"
    sed 's/^/      /' /certs/kong/client.crt >> "${RENDERED}"
    printf '    key: |\n' >> "${RENDERED}"
    sed 's/^/      /' /certs/kong/client.key >> "${RENDERED}"
fi

# Put the public key that verifies the API's JWTs into the consumer that uses it.
# kong.yml declares `rsa_public_key: __API_JWT_PUBLIC_KEY_PLACEHOLDER__`;
# replace that whole line with a proper YAML block scalar containing the PEM.
# The placeholder string is deliberately awk-safe (no leading `$`) so the
# env-var substitution pass above leaves it untouched.
if [ -n "${KONG_JWT_API_PUBLIC_KEY:-}" ]; then
    printf '[kong] API JWT public key injected (%d bytes raw)\n' "${#KONG_JWT_API_PUBLIC_KEY}" >&2
    # Convert any real newlines back to literal `\n` two-char escapes for
    # YAML double-quoted scalar inclusion. lua-resty-openssl rejects the
    # multi-line block scalar form (Kong's YAML loader normalises newlines to
    # spaces in `|` blocks for some scalar shapes), so we force the value into
    # a single YAML line. The double-quoted scalar then interprets the `\n`
    # escapes back into real newlines at parse time, giving the PEM lua expects.
    # Convert real newlines to literal `\n` two-char escapes; export so awk's
    # ENVIRON reads the value RAW (awk's -v form re-interprets `\n` itself).
    KONG_JWT_API_PEM_ESCAPED=$(printf '%s' "${KONG_JWT_API_PUBLIC_KEY}" | perl -pe 'BEGIN{$/=undef} s/\n/\\n/g')
    export KONG_JWT_API_PEM_ESCAPED
    awk '
        {
            n = index($0, "__API_JWT_PUBLIC_KEY_PLACEHOLDER__")
            if (n > 0) {
                print substr($0, 1, n-1) "\"" ENVIRON["KONG_JWT_API_PEM_ESCAPED"] "\"" substr($0, n + length("__API_JWT_PUBLIC_KEY_PLACEHOLDER__"))
            } else {
                print
            }
        }
    ' "${RENDERED}" > "${RENDERED}.new"
    mv "${RENDERED}.new" "${RENDERED}"
    unset KONG_JWT_API_PEM_ESCAPED
else
    printf '[kong] WARN: KONG_JWT_API_PUBLIC_KEY env not set; JWT verification will refuse every request (401) on routes that need it.\n' >&2
fi

exec kong start
