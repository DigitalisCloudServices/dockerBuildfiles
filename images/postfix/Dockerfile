# Generic Postfix SMTP relay container.
# main.cf is baked in as a template; entrypoint.sh renders it via envsubst then
# applies runtime overrides (TLS certs, relay credentials) via postconf.
# master.cf is static and baked in as-is.
# TLS certificates and relay credentials are configured by entrypoint.sh
# from environment variables.

FROM alpine:3.25
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN apk add --no-cache postfix openssl ca-certificates libsasl cyrus-sasl curl jq gettext

# Cyrus SASL config for Postfix smtpd. The SASL DB path is overridden to a
# tmpfs-backed location populated by entrypoint.sh, so this works under a
# read-only root filesystem.
RUN mkdir -p /etc/sasl2 && printf '%s\n' \
    'pwcheck_method: auxprop' \
    'auxprop_plugin: sasldb' \
    'mech_list: PLAIN LOGIN' \
    'sasldb_path: /run/sasldb2' \
    > /etc/sasl2/smtpd.conf

COPY main.cf.tpl /etc/postfix/main.cf.tpl
COPY master.cf   /etc/postfix/master.cf
COPY entrypoint.sh /entrypoint.sh

# POSTFIX_CONF is the writable config dir the daemon actually runs from.
# Shared with the healthcheck so both inspect the same configuration.
ENV SMTP_RELAY_HOSTNAME=smtp-relay.app.internal \
    SMTP_RELAY_DOMAIN=app.internal \
    SMTP_MESSAGE_SIZE_LIMIT=10240000 \
    POSTFIX_CONF=/run/postfix-config

RUN chmod +x /entrypoint.sh \
 && mkdir -p /var/spool/postfix /etc/postfix/certs \
 && newaliases

EXPOSE 587

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD postfix -c "$POSTFIX_CONF" status

ENTRYPOINT ["/entrypoint.sh"]
