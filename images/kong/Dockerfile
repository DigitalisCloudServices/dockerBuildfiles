# Kong — Vault-aware API gateway image.
#
# Extends the upstream kong:3.9.5 image (Ubuntu 24.04-based, ships with bash) with
# curl, jq, and a Vault entrypoint wrapper that injects KONG_BASIC_AUTH_PASSWORD
# before Kong reads its declarative configuration.

FROM kong:3.9.5

USER root
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi
RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends curl jq && \
    rm -rf /var/lib/apt/lists/* && \
    find / -xdev -perm /6000 -type f -exec chmod a-s {} +

COPY --chmod=0755 kong/entrypoint.sh /vault-entrypoint.sh
COPY --chmod=0755 kong/kong-start.sh /kong-start.sh
COPY --chmod=0644 shared/vault-fetch.sh /usr/local/lib/vault-fetch.sh

USER kong
ENTRYPOINT ["/vault-entrypoint.sh"]
# Explicit CMD required: overriding ENTRYPOINT does not reliably inherit the
# parent image's CMD across all build environments (Cloud Build, BuildKit, etc.).
CMD ["/bin/sh", "/kong-start.sh"]
