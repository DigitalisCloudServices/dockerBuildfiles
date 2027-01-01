# WP-CLI container for WordPress management tasks.
#
# Adds ca-certificates so the internal PKI CA can be trusted at runtime
# (required for MySQLi TLS connections to MariaDB with require_secure_transport).
# The entrypoint installs the CA from /run/secrets/internal_ca_cert as root,
# then drops to www-data with su-exec before handing off to the upstream
# docker-entrypoint.sh.

FROM wordpress:cli-3.0-php8.5

LABEL org.opencontainers.image.title="WP-CLI"
LABEL org.opencontainers.image.description="WP-CLI with internal CA trust for TLS-secured MariaDB connections"

USER root
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN apk add --no-cache ca-certificates su-exec

COPY wpcli-entrypoint.sh /usr/local/bin/wpcli-entrypoint.sh
RUN chmod +x /usr/local/bin/wpcli-entrypoint.sh \
    && find / -xdev -type f -perm /6000 -exec chmod a-s {} +

ENTRYPOINT ["/usr/local/bin/wpcli-entrypoint.sh"]
