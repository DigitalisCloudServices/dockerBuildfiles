FROM apache/apisix:3.21.0-debian AS build

ARG CORAZA_PROXY_WASM_VERSION=0.6.0
ARG CORAZA_PROXY_WASM_SHA256=cca4e3c75cf6b2e615907f936a1b6dcd0955250e0fb7d3b1c2ecef807d84603c
ARG CRS_WORDPRESS_PLUGIN_VERSION=1.2.0
ARG CRS_WORDPRESS_PLUGIN_SHA256=8a1fc80dcf6030b13f856dcaa72dcac898b4375fe5a41689ed96d6e895929439

USER root
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl unzip ca-certificates patch \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /out/wasm /out/waf /tmp/dl \
 && curl -fsSL -o /tmp/dl/coraza.zip \
      "https://github.com/corazawaf/coraza-proxy-wasm/releases/download/${CORAZA_PROXY_WASM_VERSION}/coraza-proxy-wasm-${CORAZA_PROXY_WASM_VERSION}.zip" \
 && echo "${CORAZA_PROXY_WASM_SHA256}  /tmp/dl/coraza.zip" | sha256sum -c - \
 && unzip -j /tmp/dl/coraza.zip coraza-proxy-wasm.wasm -d /out/wasm \
 && curl -fsSL -o /tmp/dl/wp.tar.gz \
      "https://github.com/coreruleset/wordpress-rule-exclusions-plugin/archive/refs/tags/v${CRS_WORDPRESS_PLUGIN_VERSION}.tar.gz" \
 && echo "${CRS_WORDPRESS_PLUGIN_SHA256}  /tmp/dl/wp.tar.gz" | sha256sum -c - \
 && tar -xzf /tmp/dl/wp.tar.gz -C /tmp/dl --strip-components=2 \
      "wordpress-rule-exclusions-plugin-${CRS_WORDPRESS_PLUGIN_VERSION}/plugins" \
 && for f in wordpress-rule-exclusions-config.conf wordpress-rule-exclusions-before.conf; do \
      sed -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' "/tmp/dl/${f}" > "/out/waf/${f}"; \
    done

# Upstream fix carried until apache/apisix ships it (draft: upstream-patch/PR-DESCRIPTION.md).
# apisix/discovery/dns/init.lua builds its DNS client without validTtl, so `discovery: dns`
# ignores apisix.dns_resolver_valid and keeps the record TTL: Docker's 600 s, during which a
# new blue/green colour gets no traffic. --forward and --fuzz=0 fail the build when a new
# base changes the file or already carries the fix, so the patch is revisited, not dropped.
COPY apisix/upstream-patch/apisix-dns-discovery-valid-ttl.patch /tmp/dl/
RUN patch -d /usr/local/apisix -p1 --forward --fuzz=0 --no-backup-if-mismatch \
      < /tmp/dl/apisix-dns-discovery-valid-ttl.patch

# Local hardening, not an upstream fix. Every logger plugin without a log_format writes all request
# and response headers and the query string, so bearer tokens and cookies end up in the logs. Keep a
# few harmless headers only (apisix/utils/log-util.lua, get_full_log).
COPY apisix/upstream-patch/apisix-log-util-no-credentials.patch /tmp/dl/
RUN patch -d /usr/local/apisix -p1 --forward --fuzz=0 --no-backup-if-mismatch \
      < /tmp/dl/apisix-log-util-no-credentials.patch

FROM apache/apisix:3.21.0-debian

USER root
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl jq gettext-base ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && rm -f /usr/local/apisix/conf/config.yaml \
 && install -d -m 0755 /usr/local/apisix/conf/waf /usr/local/apisix/conf/waf/site /usr/local/apisix/wasm \
 && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

COPY --chmod=0644 apisix/config.yaml.tpl /usr/local/apisix/conf/config.yaml.tpl
COPY --chown=apisix:root --chmod=0640 apisix/apisix.yaml /usr/local/apisix/conf/apisix.yaml
COPY --chmod=0755 apisix/entrypoint.sh /usr/local/bin/apisix-entrypoint.sh
COPY --chmod=0644 shared/vault-fetch.sh /usr/local/lib/vault-fetch.sh
COPY --from=build --chmod=0644 /out/waf/wordpress-rule-exclusions-config.conf /out/waf/wordpress-rule-exclusions-before.conf /usr/local/apisix/conf/waf/
COPY --chmod=0644 apisix/waf.conf.tpl apisix/waf-after.conf apisix/waf-body.lua.tpl apisix/config-waf.yaml /usr/local/apisix/conf/waf/
COPY --from=build --chmod=0644 /out/wasm/coraza-proxy-wasm.wasm /usr/local/apisix/wasm/coraza-proxy-wasm.wasm
COPY --from=build --chmod=0644 /usr/local/apisix/apisix/discovery/dns/init.lua /usr/local/apisix/apisix/discovery/dns/init.lua
COPY --from=build --chmod=0644 /usr/local/apisix/apisix/utils/log-util.lua /usr/local/apisix/apisix/utils/log-util.lua

USER apisix

ENV APISIX_STAND_ALONE=true \
    APISIX_VAULT_ENV="APISIX_BASIC_AUTH_PASSWORD=secrets/app/kong/basic-auth#password APISIX_PMA_ADMIN_PASSWORD=secrets/app/kong/pma-admin#password APISIX_JWT_API_PUBLIC_KEY=config/app/jwt#public_key" \
    APISIX_UPSTREAM_CA_FILE=/certs/ca/ca.crt \
    APISIX_SERVER_CERT_FILE=/certs/apisix/server.crt \
    APISIX_SERVER_KEY_FILE=/certs/apisix/server.key \
    APISIX_CLIENT_CERT_FILE=/certs/apisix/client.crt \
    APISIX_CLIENT_KEY_FILE=/certs/apisix/client.key \
    APISIX_WAF_MODE=On \
    APISIX_WAF_PARANOIA=1 \
    APISIX_WAF_INBOUND_THRESHOLD=5 \
    APISIX_WAF_OUTBOUND_THRESHOLD=4 \
    APISIX_WAF_WORDPRESS=true \
    APISIX_WAF_REQUEST_BODY_LIMIT=131072 \
    APISIX_WAF_OVERSIZE_BODY=reject \
    APISIX_WAF_EXCLUDE_ROUTES=""

EXPOSE 9080 9443

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD ["curl", "-fsS", "-o", "/dev/null", "http://127.0.0.1:7085/status"]

ENTRYPOINT ["/usr/local/bin/apisix-entrypoint.sh"]
CMD ["docker-start"]
