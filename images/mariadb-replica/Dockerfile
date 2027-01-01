# 11.8 on the Ubuntu 24.04 image; 12.3 on MARIADB_VERSION=12.3.4-ubi10 (UBI 10,
# OpenSSL 3.5). The UBI image runs as mysql and has microdnf, not apt.
ARG MARIADB_VERSION=11.8
# gosu 1.20, built with a current Go: the binary in the MariaDB image, and gosu's own release, use
# Go 1.24.6, which has fixable HIGH vulnerabilities.
FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS gosu
RUN CGO_ENABLED=0 GOBIN=/out go install -trimpath -ldflags="-s -w" github.com/tianon/gosu@29b939aa5bd4

FROM mariadb:${MARIADB_VERSION}
COPY --from=gosu /out/gosu /usr/local/bin/gosu

# curl + jq for Vault API; openssl for backup-archive decryption (seed-restore.sh);
# coreutils gives us sha256sum for manifest verification. UBI 10 ships curl, openssl and
# sha256sum already.
USER root
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi
# DL3041: unpinned like apt (DL3008, ignored repo-wide): security fixes are picked up on rebuild.
# hadolint ignore=DL3041
RUN if command -v apt-get >/dev/null 2>&1; then \
        apt-get update \
        && apt-get install -y --no-install-recommends curl jq gettext-base openssl coreutils \
        && rm -rf /var/lib/apt/lists/*; \
    else \
        microdnf install -y --nodocs --setopt=install_weak_deps=0 jq gettext-envsubst \
        && microdnf clean all; \
    fi

# TLS key exchange: the UBI image sets OPENSSL_CONF to its FIPS configuration, under
# which OpenSSL 3.5 clients with default groups (ProxySQL, the api, the admin tools) get P-256 and
# X25519-only clients are refused. The distribution's standard configuration applies the system
# crypto policy, whose first tier is the ML-KEM hybrids (X25519MLKEM768 first), then X25519.
# MariaDB has no TLS group setting of its own. On Ubuntu this is OpenSSL's usual file.
RUN mkdir -p /etc/mysql \
 && if [ -f /etc/pki/tls/openssl.cnf ]; then ln -sf /etc/pki/tls/openssl.cnf /etc/mysql/openssl.cnf; \
    else ln -sf /usr/lib/ssl/openssl.cnf /etc/mysql/openssl.cnf; fi
ENV OPENSSL_CONF=/etc/mysql/openssl.cnf

ENV MARIADB_AUTO_UPGRADE=1 \
    MARIADB_AUTO_UPGRADE_DROP_DEPRECATED=0 \
    MARIADB_MAX_CONNECTIONS=100 \
    MARIADB_PERFORMANCE_SCHEMA=OFF \
    MARIADB_EXPIRE_LOGS_DAYS=1 \
    MARIADB_MAX_BINLOG_SIZE=256M \
    MARIADB_LONG_QUERY_TIME=0.5 \
    MARIADB_REPLICA_WATCHDOG_INTERVAL=30 \
    MARIADB_REPLICA_LAG_ALERT_S=300 \
    MARIADB_REPLICA_SEED_ARCHIVE=/seed/latest.tar.gz.enc

# MariaDB config: GTID replication (read-only) — rendered at runtime
COPY mariadb-replica/mariadb-replica.cnf /etc/mysql/conf.d/db-replica.cnf.tpl
COPY mariadb-replica/db-encryption.cnf   /usr/local/share/mariadb/db-encryption.cnf

COPY mariadb-replica/entrypoint.sh          /usr/local/bin/db-entrypoint.sh
COPY mariadb-replica/seed-restore.sh        /usr/local/bin/seed-restore.sh
COPY mariadb-replica/replica-supervisor.sh  /usr/local/bin/replica-supervisor.sh
COPY shared/vault-fetch.sh    /usr/local/lib/vault-fetch.sh
COPY shared/self-generate.sh  /usr/local/lib/self-generate.sh
COPY shared/long-query-time.sh /usr/local/lib/long-query-time.sh
COPY shared/db-encryption.sh  /usr/local/lib/db-encryption.sh
RUN chmod +x /usr/local/bin/db-entrypoint.sh \
             /usr/local/bin/seed-restore.sh \
             /usr/local/bin/replica-supervisor.sh \
 && install -d -o mysql -g mysql -m 0750 /var/lib/mysql-files \
 && { [ -d /run/mysqld ] || install -d -o mysql -g mysql -m 1777 /run/mysqld; } \
 && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD healthcheck.sh --su-mysql --connect --innodb_initialized

ENTRYPOINT ["/usr/local/bin/db-entrypoint.sh"]
CMD ["mariadbd"]
