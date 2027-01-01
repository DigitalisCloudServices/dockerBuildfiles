# TinyProxy configuration template.
# envsubst replaces ${VAR} placeholders at container startup via entrypoint.sh.
#
# Domain allowlist is provided by the project as a bind mount at
# /etc/tinyproxy/filter (POSIX BRE patterns, one per line).
# FilterDefaultDeny Yes blocks all destinations not matched by the filter.

Port 3128
Listen 0.0.0.0

MaxClients ${TINYPROXY_MAX_CLIENTS}
Timeout ${TINYPROXY_TIMEOUT}

# No LogFile — logs to stderr, captured by Docker's json-file driver.
LogLevel Warning

# Only allow CONNECT tunnels to port 443 (HTTPS).
ConnectPort 443

Filter "/etc/tinyproxy/filter"
FilterDefaultDeny Yes

# TinyProxy stats page — required for the Docker healthcheck.
StatHost "tinyproxy.stats"
