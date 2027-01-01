# Dozzle — Vault-aware live log viewer.
#
# The upstream amir20/dozzle image uses a scratch base with no shell.
# This image uses Alpine, copies the dozzle binary, and adds curl + jq
# so the entrypoint can fetch credentials from Vault at startup.
#
# Auth: Dozzle v10+ removed DOZZLE_USERNAME/DOZZLE_PASSWORD env vars.
# The entrypoint generates /data/users.yml via `dozzle generate` instead, and
# refuses to start without a strong login (2026-12-10).

FROM alpine:3.24
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi
RUN apk add --no-cache curl jq ca-certificates && mkdir -p /data && \
    find / -xdev -perm /6000 -type f -exec chmod a-s {} +

COPY --from=amir20/dozzle:v11.6.7@sha256:2bfe2e4a8616969a5a6e640a9c56919b11ac10257537d05ce4d250fede45a4b9 /dozzle /dozzle
COPY dozzle/entrypoint.sh /entrypoint.sh
COPY shared/vault-fetch.sh /usr/local/lib/vault-fetch.sh
RUN chmod +x /entrypoint.sh /dozzle

# Dozzle's own default is no login; even with the entrypoint bypassed it reads users.yml.
ENV DOZZLE_AUTH_PROVIDER=simple

ENTRYPOINT ["/entrypoint.sh"]
