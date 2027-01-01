FROM redis:7.4.12-alpine
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

# Install curl and jq for Vault credential fetch at startup.
# apk packages are small; total image overhead is ~3 MB.
RUN apk add --no-cache curl jq gettext su-exec \
 && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

COPY --chmod=0755 redis/vault-entrypoint.sh /vault-entrypoint.sh
COPY --chmod=0755 redis/healthcheck.sh /usr/local/bin/redis-healthcheck.sh
COPY redis/redis.conf.tpl /etc/redis/redis.conf.tpl
COPY shared/vault-fetch.sh /usr/local/lib/vault-fetch.sh

ENV REDIS_MAXMEMORY=256mb \
    REDIS_IDLE_TIMEOUT=300 \
    REDIS_IO_THREADS=1 \
    REDIS_IO_THREADS_DO_READS=no \
    REDIS_RUNTIME_DIR=/tmp/redis

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD ["/usr/local/bin/redis-healthcheck.sh"]

ENTRYPOINT ["/vault-entrypoint.sh"]
