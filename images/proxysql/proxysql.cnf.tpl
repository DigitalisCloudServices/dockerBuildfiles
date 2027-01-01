# ProxySQL configuration template.
# envsubst replaces ${VAR} placeholders at container startup via vault-entrypoint.sh.
#
# Topology:
#   App → ProxySQL :6033 (MySQL protocol)
#         ProxySQL :6032 (admin, internal only)
#              ↓ hostgroup 10 (writes + SELECT FOR UPDATE) → primary :3306
#              ↓ hostgroup 20 (reads)                      → replica :3306
#                                                            primary as low-weight fallback
#
# Env vars (all required — no envsubst defaults; set in docker-compose.yml or .env):
#   PROXYSQL_ADMIN_USER, PROXYSQL_ADMIN_PASSWORD
#   PROXYSQL_MONITOR_USER, PROXYSQL_MONITOR_PASSWORD
#   MARIADB_USER, MARIADB_PASSWORD, MARIADB_DATABASE
#   PROXYSQL_PRIMARY_HOST     — write backend hostname  (e.g. mariadb-primary)
#   PROXYSQL_REPLICA_HOST     — read backend hostname   (e.g. mariadb-replica-1)
#   PROXYSQL_MAX_CONN_TOTAL   — max frontend connections from app
#   PROXYSQL_MAX_CONN_WRITE   — max backend connections to primary (write HG)
#   PROXYSQL_MAX_CONN_READ    — max backend connections to replica (read HG)
#   PROXYSQL_MAX_CONN_READ_FALLBACK — primary as read fallback (read HG, low weight)
#   PROXYSQL_FRONTEND_REQUIRE_TLS — 1 (default): the app user is refused without TLS; 0: not required

# PROXYSQL_STATS_PASSWORD is random per start (vault-entrypoint.sh): nothing logs in as stats, and
# leaving it unset means ProxySQL's public default, stats:stats.

datadir="/var/lib/proxysql"

admin_variables=
{
    admin_credentials="${PROXYSQL_ADMIN_USER}:${PROXYSQL_ADMIN_PASSWORD}"
    stats_credentials="stats:${PROXYSQL_STATS_PASSWORD}"
    mysql_ifaces="0.0.0.0:6032"
    refresh_interval=2000
}

mysql_variables=
{
    threads=4
    max_connections=${PROXYSQL_MAX_CONN_TOTAL}
    default_query_delay=0
    default_query_timeout=36000000
    interfaces="0.0.0.0:6033"
    # the client port offers TLS (certificate installed by vault-entrypoint.sh from the
    # internal CA) and the app user below may not connect without it.
    have_ssl=true
    default_schema="${MARIADB_DATABASE}"
    server_version="${PROXYSQL_SERVER_VERSION}"

    connect_timeout_server=2000
    # Fail-fast on backend connection failure: immediately SHUNs unreachable servers
    # rather than retrying, eliminating the startup delay when a replica is absent.
    connect_retries_on_failure=0

    monitor_username="${PROXYSQL_MONITOR_USER}"
    monitor_password="${PROXYSQL_MONITOR_PASSWORD}"
    monitor_enabled=true
    monitor_connect_interval=2000
    monitor_connect_timeout=800
    monitor_ping_interval=2000
    monitor_ping_timeout=800
    monitor_replication_lag_interval=1000
    monitor_replication_lag_timeout=2000

    # ── mTLS: ProxySQL → MariaDB backend (P2S encryption) ────────────────────
    # ProxySQL presents its client cert to every MariaDB backend.
    # Cert paths reference the tls_certs volume mounted at /certs.
    ssl_p2s_ca="${PROXYSQL_TLS_CA}"
    ssl_p2s_cert="${PROXYSQL_TLS_CERT}"
    ssl_p2s_key="${PROXYSQL_TLS_KEY}"

    free_connections_pct=10
}

# ── Backend servers ────────────────────────────────────────────────────────────
# hostgroup 10 = primary (writes)
# hostgroup 20 = replica (reads); primary is a low-weight fallback so reads
#               still succeed when no replica is running (single-node deploy).
mysql_servers=
(
    {
        address="${PROXYSQL_PRIMARY_HOST}"
        port=3306
        hostgroup=10
        max_connections=${PROXYSQL_MAX_CONN_WRITE}
        weight=1
        use_ssl=1
        comment="primary-write"
    },
    {
        address="${PROXYSQL_REPLICA_HOST}"
        port=3306
        hostgroup=20
        max_connections=${PROXYSQL_MAX_CONN_READ}
        weight=100
        use_ssl=1
        max_replication_lag=${PROXYSQL_MAX_REPLICATION_LAG}
        comment="replica-read"
    },
    {
        address="${PROXYSQL_PRIMARY_HOST}"
        port=3306
        hostgroup=20
        max_connections=${PROXYSQL_MAX_CONN_READ_FALLBACK}
        weight=1
        use_ssl=1
        comment="primary-read-fallback"
    }
)

mysql_users=
(
    {
        username="${MARIADB_USER}"
        password="${MARIADB_PASSWORD}"
        default_hostgroup=10
        max_connections=500
        use_ssl=${PROXYSQL_FRONTEND_REQUIRE_TLS}
        active=1
    }
)

# ── Query routing rules ────────────────────────────────────────────────────────
# Image default: images/proxysql/query_rules.cnf. A bind mount over this path is authoritative.
@include "/etc/proxysql/conf.d/query_rules.cnf"
