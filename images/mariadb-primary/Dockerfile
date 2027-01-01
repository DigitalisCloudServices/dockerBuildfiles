# 11.8 builds on the Ubuntu 24.04 image (OpenSSL 3.0, no ML-KEM). 12.3 builds on
# MARIADB_VERSION=12.3.4-ubi10: UBI 10, OpenSSL 3.5. The UBI image runs as mysql and has
# microdnf, not apt; this image runs its entrypoint as root, as on Ubuntu.
ARG MARIADB_VERSION=11.8

# gosu 1.20, built with a current Go: the binary in the MariaDB image, and gosu's own release, use
# Go 1.24.6, which has fixable HIGH vulnerabilities.
FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS gosu
RUN CGO_ENABLED=0 GOBIN=/out go install -trimpath -ldflags="-s -w" github.com/tianon/gosu@29b939aa5bd4

FROM mariadb:${MARIADB_VERSION}
COPY --from=gosu /out/gosu /usr/local/bin/gosu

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
        apt-get update -qq && apt-get install -y --no-install-recommends curl jq gettext-base \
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
    MARIADB_LONG_QUERY_TIME=0.5

# MariaDB config: GTID replication (rendered at runtime). The encryption fragment is
# copied into conf.d by the entrypoint when MARIADB_ENCRYPTION resolves to on.
COPY mariadb-primary/mariadb-primary.cnf /etc/mysql/conf.d/db-primary.cnf.tpl
COPY mariadb-primary/db-encryption.cnf   /usr/local/share/mariadb/db-encryption.cnf

# Custom entrypoint wraps the official one
COPY mariadb-primary/entrypoint.sh        /usr/local/bin/db-entrypoint.sh
COPY mariadb-primary/mariadbd-wrapper.sh  /usr/local/bin/mariadbd-wrapper.sh
COPY shared/vault-fetch.sh    /usr/local/lib/vault-fetch.sh
COPY shared/docker-secrets.sh /usr/local/lib/docker-secrets.sh
COPY shared/self-generate.sh  /usr/local/lib/self-generate.sh
COPY shared/long-query-time.sh /usr/local/lib/long-query-time.sh
COPY shared/db-encryption.sh  /usr/local/lib/db-encryption.sh
# Replace /usr/sbin/mariadbd with the wrapper so docker-entrypoint.sh still sees
# "$1 = mariadbd" (running its full init + gosu privilege-drop), while the wrapper
# strips --skip-ssl and injects real cert paths for the temp server so
# require_secure_transport = ON is honoured throughout init without any override.
# The real binary is preserved as mariadbd-real so the wrapper can chain into it.
# conf.d/ owned by mysql for general operational flexibility.
RUN chmod +x /usr/local/bin/db-entrypoint.sh /usr/local/bin/mariadbd-wrapper.sh \
 && mv /usr/sbin/mariadbd /usr/sbin/mariadbd-real \
 && ln -s /usr/local/bin/mariadbd-wrapper.sh /usr/sbin/mariadbd \
 && chown mysql:mysql /etc/mysql/conf.d \
 && chmod 750 /etc/mysql/conf.d \
 && install -d -o mysql -g mysql -m 0750 /var/lib/mysql-files \
 && { [ -d /run/mysqld ] || install -d -o mysql -g mysql -m 1777 /run/mysqld; } \
 && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD healthcheck.sh --su-mysql --connect --innodb_initialized

ENTRYPOINT ["/usr/local/bin/db-entrypoint.sh"]
CMD ["mariadbd"]
