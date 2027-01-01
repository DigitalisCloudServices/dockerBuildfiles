# Dante SOCKS5 configuration template.
# envsubst replaces ${VAR} placeholders at container startup via entrypoint.sh.
#
# No destination is allowed here. The socks pass rules come from the file the deployment
# mounts (SOCKS_RULES_FILE); the final block rule drops everything they do not name.

logoutput: stderr

internal: 0.0.0.0 port = 1080
external: ${EGRESS_IFACE}

# No authentication: put the proxy on an internal Docker network that only its clients join.
socksmethod: none
user.unprivileged: sockd

# ── Client access ─────────────────────────────────────────────────────────────
# Dante evaluates client rules before socks rules.  Without at least one
# client pass rule, all connections to the proxy are rejected before the
# socks pass/block rules are even reached.
#
# Allow only the clients' subnet (DOCKER_SUBNET_PROXY_INTERNAL) and localhost
# (used by the Docker healthcheck).  Everything else is blocked.
client pass {
    from: ${DOCKER_SUBNET_PROXY_INTERNAL} to: 0.0.0.0/0
    log: error
}
client pass {
    from: 127.0.0.0/8 to: 0.0.0.0/0
    log: error
}
client block {
    from: 0.0.0.0/0 to: 0.0.0.0/0
    log: connect error
}

# ── Allowed destinations ──────────────────────────────────────────────────────
# The entrypoint inserts the mounted rules file here.
@RULES@

# ── Deny everything else ──────────────────────────────────────────────────────
socks block {
    from: 0.0.0.0/0 to: 0.0.0.0/0
    log: connect
}
