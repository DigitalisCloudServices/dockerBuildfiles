#!/bin/sh
# TinyProxy entrypoint — renders tinyproxy.conf from template then execs tinyproxy.
#
# Env vars (all optional — defaults match the baked template):
#   TINYPROXY_MAX_CLIENTS  (default: 20)
#   TINYPROXY_TIMEOUT      (default: 60)
#   TINYPROXY_SOCKS5_UPSTREAM  host:port of a SOCKS5 proxy (e.g. socks-proxy:1080)
#   TINYPROXY_SOCKS5_HOSTS     space-separated exact hosts sent via that upstream.
#     Both must be set for either to apply. Exact hosts only: tinyproxy 1.11
#     does not match a bare domain against a leading-dot rule. Every other
#     destination keeps the direct route.
#
# Domain allowlist:
#   /etc/tinyproxy/filter must be provided as a bind mount by the project.
#   The file contains POSIX BRE patterns, one per line.
#   tinyproxy.stats is appended automatically (required for the healthcheck).

set -eu

CONF_TPL="/etc/tinyproxy/tinyproxy.conf.tpl"
CONF_DST="/tmp/tinyproxy.conf"

envsubst < "${CONF_TPL}" > "${CONF_DST}"

UPSTREAM="${TINYPROXY_SOCKS5_UPSTREAM:-}"
HOSTS="${TINYPROXY_SOCKS5_HOSTS:-}"
if [ -n "${UPSTREAM}" ] && [ -n "${HOSTS}" ]; then
    # Both values land in the config file, so reject anything that could
    # smuggle in another directive.
    case "${UPSTREAM}" in
        *[!A-Za-z0-9.:-]* | *:*:* | :* | *: | *[!0-9]) echo "invalid TINYPROXY_SOCKS5_UPSTREAM" >&2; exit 1 ;;
    esac
    case "${UPSTREAM}" in *:*) ;; *) echo "TINYPROXY_SOCKS5_UPSTREAM needs host:port" >&2; exit 1 ;; esac
    set -f # split HOSTS on spaces without globbing
    for host in ${HOSTS}; do
        case "${host}" in
            *[!A-Za-z0-9.-]* | .*) echo "invalid host in TINYPROXY_SOCKS5_HOSTS: ${host}" >&2; exit 1 ;;
        esac
        printf 'Upstream socks5 %s "%s"\n' "${UPSTREAM}" "${host}" >> "${CONF_DST}"
    done
    set +f
fi

exec tinyproxy -d -c "${CONF_DST}"
