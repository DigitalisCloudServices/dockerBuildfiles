#!/bin/sh
# Dante SOCKS5 entrypoint: renders danted.conf from the template and the mounted rules, then
# execs sockd.
#
# Environment:
#   DOCKER_SUBNET_PROXY_INTERNAL  Subnet whose clients may connect (required), as in 10.0.0.0/24
#   SOCKS_RULES_FILE              Dante `socks pass` rules naming the allowed destinations
#                                 (default: /etc/socks-proxy/rules.conf)
#   SOCKS_RUN_AS                  User sockd runs as (default: sockd)
#
# The image allows no destination of its own. Without a rules file, or with one that holds no
# `socks pass` rule, it refuses to start: a proxy that runs but reaches nothing looks healthy,
# and one that reaches everything is an open relay.

set -eu

_fatal() { echo "[dante] FATAL: $*" >&2; exit 1; }

[ -n "${DOCKER_SUBNET_PROXY_INTERNAL:-}" ] || _fatal "set DOCKER_SUBNET_PROXY_INTERNAL to the subnet of the clients."

SOCKS_RULES_FILE="${SOCKS_RULES_FILE:-/etc/socks-proxy/rules.conf}"
if ! [ -f "${SOCKS_RULES_FILE}" ] || ! [ -r "${SOCKS_RULES_FILE}" ]; then
    _fatal "no rules file at ${SOCKS_RULES_FILE}. Mount a file of Dante 'socks pass' rules that name the allowed destinations."
fi
grep -Eq '^[[:space:]]*socks[[:space:]]+pass([[:space:]{]|$)' "${SOCKS_RULES_FILE}" \
    || _fatal "${SOCKS_RULES_FILE} holds no 'socks pass' rule, so nothing could be reached."

# Force IPv4-only DNS resolution. The container has an IPv4 external socket
# only, but many hostnames return both A and AAAA records. When Dante picks an
# IPv6 address every connect fails with "can not attempt connect to address
# 2001:... from our IPv4 address-socket on the external side" and the client
# stays disconnected. `options no-aaaa` makes libc skip AAAA queries entirely,
# so getaddrinfo returns only IPv4 results. Supported by musl 1.2.5+ (Alpine
# 3.20+) and glibc 2.31+.
if [ -w /etc/resolv.conf ] && ! grep -qE 'options[[:space:]].*\bno-aaaa\b' /etc/resolv.conf; then
    # Docker bind-mounts /etc/resolv.conf, so `sed -i` / `mv` fail with
    # "Resource busy" — the mount source can't be renamed. Overwrite in
    # place via `>` (open + truncate + write), which works on bind mounts.
    _rc_tmp=$(mktemp)
    if grep -qE '^options[[:space:]]' /etc/resolv.conf; then
        sed -E 's/^(options[[:space:]]+.*)$/\1 no-aaaa/' /etc/resolv.conf > "${_rc_tmp}"
    else
        cp /etc/resolv.conf "${_rc_tmp}"
        printf 'options no-aaaa\n' >> "${_rc_tmp}"
    fi
    cat "${_rc_tmp}" > /etc/resolv.conf
    rm -f "${_rc_tmp}"
fi

# Discover the egress interface from the routing table rather than hard-coding
# eth0 in the template. Docker-Compose's interface-numbering isn't a stable
# contract: adding/removing a network can silently flip which iface points at
# the egress network, and Dante will then bind outbound TCP to the wrong side
# and time out every connect. "The interface with the IPv4
# default route" is the semantic property Dante actually wants, so compute it
# on every boot.
EGRESS_IFACE="$(ip -4 route show default | awk 'NR==1{print $5}')"
if [ -z "${EGRESS_IFACE}" ]; then
    _fatal "no IPv4 default route; the external side cannot be bound."
fi
echo "[dante] external-side interface: ${EGRESS_IFACE}"
export EGRESS_IFACE

CONF_TPL="/etc/socks-proxy/danted.conf.tpl"
CONF_DST="/tmp/danted.conf"

# The rules go in after envsubst, as they are: a `$` in them is not a variable.
# shellcheck disable=SC2016 # envsubst takes the names literally
envsubst '${EGRESS_IFACE} ${DOCKER_SUBNET_PROXY_INTERNAL}' < "${CONF_TPL}" \
    | awk -v rules="${SOCKS_RULES_FILE}" '
        $0 == "@RULES@" { while ((getline line < rules) > 0) print line; next }
        { print }' > "${CONF_DST}"

SOCKS_RUN_AS="${SOCKS_RUN_AS:-sockd}"
if [ "${SOCKS_RUN_AS}" = "root" ]; then
    exec sockd -f "${CONF_DST}" -p /tmp/sockd.pid
fi
# chmod, not chown: the config holds no secrets, root owns it, and a chown needs CAP_CHOWN,
# which hardened compose files drop (cap_drop: [ALL]); the container then crash-looped.
chmod 0644 "${CONF_DST}"
exec su-exec "${SOCKS_RUN_AS}" sockd -f "${CONF_DST}" -p /tmp/sockd.pid
