#!/bin/sh
# entrypoint.sh — Fetch SMTP credentials from Vault, configure Postfix, and start.
#
# Environment variables:
#   TLS_CERT_FILE                Path to smtp-relay server cert (from tls_certs volume)
#   TLS_KEY_FILE                 Path to smtp-relay server private key
#   TLS_CA_FILE                  Path to internal CA cert
#   SMTP_RELAY_HOST              Upstream provider hostname (Mailgun, SendGrid, mailpit…)
#   SMTP_RELAY_PORT              Upstream provider port (default: 587)
#   SMTP_RELAY_TLS               Whether to use TLS to upstream: on|off (default: on)
#   SMTP_RELAY_TLS_VERIFY        Verify the upstream certificate: on|off (default: on;
#                                off = encrypt without verification)
#   SMTP_RELAY_CA_FILE           CA bundle for upstream verification
#                                (default: /etc/ssl/certs/ca-certificates.crt)
#   SMTP_MODE                    dev = allow running without inbound TLS certs
#                                (default: from ENV/ENV_NAME; anything else = prod)
#   SMTP_DEV_MYNETWORKS          Dev mode only: clients allowed to relay on 587
#                                (default: mynetworks_style=subnet)
#   SMTP_RELAY_USER              SASL username for upstream (set by Vault fetch or env)
#   SMTP_RELAY_PASSWORD          SASL password for upstream (set by Vault fetch or env)
#   SMTP_SASL_ENABLE             yes|no (default: no) — enable inbound SMTP AUTH
#   SMTP_SASL_USERS_VAULT_PATH   KV path under VAULT_MOUNT_SECRETS holding per-service
#                                {username, password} entries (one key per service)
#   SMTP_SASL_REALM              SASL realm (default: $myhostname from main.cf)
set -e

case "${SMTP_MODE:-${ENV:-${ENV_NAME:-}}}" in
    dev|development) _SMTP_DEV=true ;;
    *) _SMTP_DEV=false ;;
esac

_vault_curl() {
    printf 'X-Vault-Token: %s\n' "${VAULT_TOKEN}" \
        | curl -sf -H @- --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" "$@"
}

# ── Fetch SMTP credentials from Vault ─────────────────────────────────────────
if [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ]; then
    _vault_fetch() {
        # $1=mount $2=path $3=field
        _vault_curl "${VAULT_ADDR}/v1/${1}/data/${2}" \
            | jq -r ".data.data.${3} // empty"
    }
    # relay creds moved from config/app/smtp.{relay_user,relay_password}
    #       → secrets/app/smtp.{relay_user,relay_password}
    _MOUNT_SECRETS="${VAULT_MOUNT_SECRETS:-secrets}"

    _v_user="$(_vault_fetch "${_MOUNT_SECRETS}" "app/smtp" "relay_user" 2>/dev/null || true)"
    _v_pass="$(_vault_fetch "${_MOUNT_SECRETS}" "app/smtp" "relay_password" 2>/dev/null || true)"

    if [ -n "${_v_user}" ]; then
        SMTP_RELAY_USER="${_v_user}"; export SMTP_RELAY_USER
        SMTP_RELAY_PASSWORD="${_v_pass}"; export SMTP_RELAY_PASSWORD
        echo "[smtp-relay] SMTP credentials loaded from Vault."
    elif [ -z "${SMTP_RELAY_USER:-}" ]; then
        echo "[smtp-relay] WARNING: SMTP credentials absent from Vault and env — relay will be unauthenticated."
    else
        echo "[smtp-relay] WARNING: Vault unreachable; using SMTP credentials from environment."
    fi
else
    echo "[smtp-relay] WARNING: VAULT_ADDR or VAULT_TOKEN not set — skipping Vault fetch; using env var values."
fi

CERT_DIR=/etc/postfix/certs

# ── Render main.cf from template ─────────────────────────────────────────────
# main.cf.tpl is baked into the image; envsubst fills in the tunables.
# Restrict substitution to the three known template variables so that Postfix
# internal references like $mydomain are NOT eaten by envsubst.
# master.cf is static — no templating needed.
if [ -f /etc/postfix/main.cf.tpl ]; then
    envsubst '${SMTP_RELAY_HOSTNAME} ${SMTP_RELAY_DOMAIN} ${SMTP_MESSAGE_SIZE_LIMIT}' \
        < /etc/postfix/main.cf.tpl > /etc/postfix/main.cf
fi

# ── Writable Postfix config working directory ─────────────────────────────────
# postconf writes a temp file alongside main.cf, which fails on a read-only
# mount. Copy the whole config to a tmpfs-backed path and run postfix from there.
POSTFIX_CONF="${POSTFIX_CONF:-/run/postfix-config}"
mkdir -p "$POSTFIX_CONF"
cp -a /etc/postfix/. "$POSTFIX_CONF/"

# Wrapper so all postconf calls target the working copy, not /etc/postfix.
postconf() { /usr/sbin/postconf -c "$POSTFIX_CONF" "$@"; }

# ── Inbound TLS (api / admin → smtp-relay) ────────────────────────────────────
if [ -n "$TLS_CERT_FILE" ] && [ -f "$TLS_CERT_FILE" ]; then
    mkdir -p "$CERT_DIR"
    cp "$TLS_CERT_FILE" "$CERT_DIR/server.crt"
    cp "$TLS_KEY_FILE"  "$CERT_DIR/server.key"
    cp "$TLS_CA_FILE"   "$CERT_DIR/ca.crt"
    chmod 600 "$CERT_DIR/server.key"

    postconf "smtpd_tls_cert_file=$CERT_DIR/server.crt"
    postconf "smtpd_tls_key_file=$CERT_DIR/server.key"
    postconf "smtpd_tls_CAfile=$CERT_DIR/ca.crt"
    postconf "smtpd_tls_security_level=encrypt"
    postconf "smtpd_tls_req_ccert=yes"

    echo "[smtp-relay] mTLS enabled (inbound port 587: STARTTLS + client cert required)"

    # ── Inbound SASL AUTH (optional, layered on top of mTLS) ─────────────────
    if [ "${SMTP_SASL_ENABLE:-no}" = "yes" ]; then
        if [ -z "${VAULT_ADDR:-}" ] || [ -z "${VAULT_TOKEN:-}" ]; then
            echo "[smtp-relay] WARNING: SMTP_SASL_ENABLE=yes but VAULT_ADDR/VAULT_TOKEN unset — skipping SASL provisioning."
        elif [ -z "${SMTP_SASL_USERS_VAULT_PATH:-}" ]; then
            echo "[smtp-relay] WARNING: SMTP_SASL_ENABLE=yes but SMTP_SASL_USERS_VAULT_PATH unset — skipping SASL provisioning."
        else
            # per-service SMTP clients moved from config/app/smtp-clients/<svc>
            #       → secrets/app/smtp-clients/<svc>; LIST is against the same mount's metadata.
            _sasl_mount="${VAULT_MOUNT_SECRETS:-secrets}"
            _sasl_realm="${SMTP_SASL_REALM:-$(/usr/sbin/postconf -c "$POSTFIX_CONF" -h myhostname 2>/dev/null || echo localhost)}"
            _sasl_db=/run/sasldb2
            : > "${_sasl_db}.tmp"
            chmod 0600 "${_sasl_db}.tmp"

            _sasl_keys="$(
                _vault_curl -X LIST \
                     "${VAULT_ADDR}/v1/${_sasl_mount}/metadata/${SMTP_SASL_USERS_VAULT_PATH}" \
                  | jq -r '.data.keys[]?' 2>/dev/null || true
            )"

            if [ -z "${_sasl_keys}" ]; then
                echo "[smtp-relay] WARNING: No SASL users at ${_sasl_mount}/${SMTP_SASL_USERS_VAULT_PATH} — SASL stays disabled."
            else
                _sasl_count=0
                for _key in ${_sasl_keys}; do
                    # Drop the trailing slash that vault list returns for sub-paths.
                    _key="${_key%/}"
                    _entry="$(
                        _vault_curl \
                             "${VAULT_ADDR}/v1/${_sasl_mount}/data/${SMTP_SASL_USERS_VAULT_PATH}/${_key}"
                    )"
                    _user="$(printf '%s' "${_entry}" | jq -r '.data.data.username // empty')"
                    _pass="$(printf '%s' "${_entry}" | jq -r '.data.data.password // empty')"
                    if [ -z "${_user}" ] || [ -z "${_pass}" ]; then
                        echo "[smtp-relay] WARNING: ${SMTP_SASL_USERS_VAULT_PATH}/${_key} missing username/password — skipped."
                        continue
                    fi
                    printf '%s' "${_pass}" \
                      | saslpasswd2 -p -c -u "${_sasl_realm}" -a smtpd -f "${_sasl_db}.tmp" "${_user}"
                    _sasl_count=$((_sasl_count + 1))
                done

                if [ "${_sasl_count}" -gt 0 ]; then
                    mv "${_sasl_db}.tmp" "${_sasl_db}"
                    chown postfix:postfix "${_sasl_db}" 2>/dev/null || true
                    chmod 0640 "${_sasl_db}"

                    postconf "smtpd_sasl_auth_enable=yes"
                    postconf "smtpd_sasl_type=cyrus"
                    postconf "smtpd_sasl_path=smtpd"
                    postconf "smtpd_sasl_security_options=noanonymous"
                    postconf "smtpd_sasl_local_domain=${_sasl_realm}"
                    postconf "smtpd_tls_auth_only=yes"
                    postconf "broken_sasl_auth_clients=no"
                    echo "[smtp-relay] SASL AUTH enabled — ${_sasl_count} user(s) loaded from ${_sasl_mount}/${SMTP_SASL_USERS_VAULT_PATH} (realm=${_sasl_realm})."
                else
                    rm -f "${_sasl_db}.tmp"
                    echo "[smtp-relay] WARNING: No valid SASL users provisioned — SASL stays disabled."
                fi
            fi
        fi
    fi
elif [ "${_SMTP_DEV}" = "true" ]; then
    # Dev mode — rewrite the submission service to accept plaintext connections
    # from mynetworks (network isolation provides access control instead of mTLS).
    postconf "smtpd_tls_security_level=none"
    postconf "smtpd_tls_req_ccert=no"

    postconf -P "submission/inet/smtpd_tls_security_level=none"
    postconf -P "submission/inet/smtpd_tls_req_ccert=no"
    postconf -P "submission/inet/smtpd_sasl_auth_enable=no"
    postconf -P "submission/inet/smtpd_relay_restrictions=permit_mynetworks,reject"
    if [ -n "${SMTP_DEV_MYNETWORKS:-}" ]; then
        postconf "mynetworks=${SMTP_DEV_MYNETWORKS}"
    fi

    echo "[smtp-relay] Dev mode: inbound TLS disabled — relay limited to mynetworks ($(/usr/sbin/postconf -c "$POSTFIX_CONF" -h mynetworks | tr '\n' ' '))"
else
    echo "[smtp-relay] ERROR: TLS_CERT_FILE is unset or missing ('${TLS_CERT_FILE:-}'). Refusing to start the relay without inbound mTLS; set SMTP_MODE=dev (or ENV=dev) for a plaintext dev relay." >&2
    exit 1
fi

# ── Outbound relay (smtp-relay → upstream provider) ───────────────────────────
if [ -n "$SMTP_RELAY_HOST" ]; then
    postconf "relayhost=[$SMTP_RELAY_HOST]:${SMTP_RELAY_PORT:-587}"

    # Upstream TLS
    if [ "${SMTP_RELAY_TLS:-on}" = "on" ]; then
        if [ "${SMTP_RELAY_TLS_VERIFY:-on}" = "off" ]; then
            postconf "smtp_tls_security_level=encrypt"
            echo "[smtp-relay] WARNING: Upstream TLS: mandatory STARTTLS WITHOUT certificate verification (SMTP_RELAY_TLS_VERIFY=off)"
        else
            _relay_ca="${SMTP_RELAY_CA_FILE:-/etc/ssl/certs/ca-certificates.crt}"
            if [ ! -s "${_relay_ca}" ]; then
                echo "[smtp-relay] ERROR: SMTP_RELAY_CA_FILE '${_relay_ca}' not found; cannot verify upstream certificate (set SMTP_RELAY_TLS_VERIFY=off to override)." >&2
                exit 1
            fi
            postconf "smtp_tls_security_level=secure"
            postconf "smtp_tls_CAfile=${_relay_ca}"
            echo "[smtp-relay] Upstream TLS: mandatory STARTTLS with certificate verification (secure, CA ${_relay_ca})"
        fi
    else
        postconf "smtp_tls_security_level=none"
        echo "[smtp-relay] Upstream TLS: disabled (dev mode)"
    fi

    # SASL credentials for upstream (Mailgun, SendGrid, etc.)
    if [ -n "$SMTP_RELAY_USER" ] && [ -n "$SMTP_RELAY_PASSWORD" ]; then
        SASL_FILE=/etc/postfix/sasl_passwd
        printf '[%s]:%s %s:%s\n' \
            "$SMTP_RELAY_HOST" "${SMTP_RELAY_PORT:-587}" \
            "$SMTP_RELAY_USER" "$SMTP_RELAY_PASSWORD" \
            > "$SASL_FILE"
        chmod 600 "$SASL_FILE"
        postmap "$SASL_FILE"

        postconf "smtp_sasl_auth_enable=yes"
        postconf "smtp_sasl_password_maps=lmdb:$SASL_FILE"
        postconf "smtp_sasl_security_options=noanonymous"
        postconf "smtp_sasl_tls_security_options=noanonymous"
        echo "[smtp-relay] SASL auth configured for upstream $SMTP_RELAY_HOST"
    fi

    echo "[smtp-relay] Upstream relay: [$SMTP_RELAY_HOST]:${SMTP_RELAY_PORT:-587}"
else
    echo "[smtp-relay] WARNING: SMTP_RELAY_HOST not set — queued mail cannot be delivered"
fi

# ── Start Postfix ─────────────────────────────────────────────────────────────
echo "[smtp-relay] Starting Postfix..."
# -c is mandatory. Every postconf call above targeted $POSTFIX_CONF, so
# without it Postfix starts from /etc/postfix and discards all of them --
# no relayhost, no TLS cert, no SASL -- while still reporting healthy.
exec /usr/sbin/postfix -c "$POSTFIX_CONF" start-fg
