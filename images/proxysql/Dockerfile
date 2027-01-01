FROM proxysql/proxysql:3.0.13
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN apt-get update && apt-get install -y --no-install-recommends \
      default-mysql-client \
      gettext-base \
      curl \
      jq \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /var/lib/proxysql \
 && chown proxysql:proxysql /var/lib/proxysql \
 && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

# Config template — envsubst fills in hostnames + credentials at startup
COPY proxysql.cnf.tpl /etc/proxysql/proxysql.cnf.tpl
COPY query_rules.cnf /etc/proxysql/conf.d/query_rules.cnf
# TLS 1.3 only on every ProxySQL connection (see the file).
COPY openssl-tls13.cnf /etc/proxysql/openssl-tls13.cnf

ENV PROXYSQL_PRIMARY_HOST=mariadb-primary \
    PROXYSQL_REPLICA_HOST=mariadb-replica-1 \
    PROXYSQL_SERVER_VERSION="11.0.0-MariaDB" \
    PROXYSQL_MAX_CONN_TOTAL=100 \
    PROXYSQL_MAX_CONN_WRITE=20 \
    PROXYSQL_MAX_CONN_READ=50 \
    PROXYSQL_MAX_CONN_READ_FALLBACK=20 \
    PROXYSQL_TLS_CA=/certs/ca/ca.crt \
    PROXYSQL_TLS_CERT=/certs/proxysql/client.crt \
    PROXYSQL_TLS_KEY=/certs/proxysql/client.key \
    OPENSSL_CONF=/etc/proxysql/openssl-tls13.cnf \
    PROXYSQL_FRONTEND_CERT=/certs/proxysql/server.crt \
    PROXYSQL_FRONTEND_KEY=/certs/proxysql/server.key \
    PROXYSQL_FRONTEND_REQUIRE_TLS=1

COPY vault-entrypoint.sh /vault-entrypoint.sh
RUN chmod +x /vault-entrypoint.sh

EXPOSE 6033 6032

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD ["mysql", "--defaults-extra-file=/tmp/.proxysql-healthcheck.cnf", "-N", "-B", "-e", "SELECT 1"]

USER proxysql

ENTRYPOINT ["/vault-entrypoint.sh"]
