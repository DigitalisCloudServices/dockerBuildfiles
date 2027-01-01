FROM redis:8.12-alpine3.23
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

# /etc/redis is created here: COPY --chmod=0644 into a missing directory makes the directory
# 0644 too, which root cannot traverse under cap_drop: [ALL].
RUN apk add --no-cache curl jq gettext su-exec \
 && install -d -m 0755 /etc/redis

COPY --chmod=0755 redis8/entrypoint.sh /usr/local/bin/redis-entrypoint.sh
COPY --chmod=0755 redis8/healthcheck.sh /usr/local/bin/redis-healthcheck.sh
COPY --chmod=0644 redis8/redis.conf.tpl /etc/redis/redis.conf.tpl
COPY --chmod=0644 shared/vault-fetch.sh /usr/local/lib/vault-fetch.sh

ENV REDIS_MAXMEMORY=256mb \
    REDIS_IDLE_TIMEOUT=300 \
    REDIS_IO_THREADS=1 \
    REDIS_RUNTIME_DIR=/tmp/redis \
    REDIS_TLS=required \
    REDIS_TLS_PORT=6380 \
    REDIS_TLS_CERT_FILE=/certs/redis/server.crt \
    REDIS_TLS_KEY_FILE=/certs/redis/server.key \
    REDIS_TLS_CA_FILE=/certs/ca/ca.crt \
    REDIS_REQUIRE_PASSWORD=true

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD ["/usr/local/bin/redis-healthcheck.sh"]

ENTRYPOINT ["/usr/local/bin/redis-entrypoint.sh"]
CMD ["redis-server"]
