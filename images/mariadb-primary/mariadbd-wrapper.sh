#!/bin/sh
# mariadbd-wrapper — ensures the temp (init/upgrade) server uses real TLS certs.
#
# The official MariaDB Docker entrypoint always starts its temp server with
# --skip-networking --skip-ssl --ssl-cert='' --ssl-key='' --ssl-ca=''.
# With require_secure_transport = ON in the config, MariaDB 11.8 auto-generates an
# ephemeral self-signed cert that init clients cannot verify against our CA
# (ERROR 2026).  Disabling require_secure_transport for init is not acceptable.
#
# --skip-networking is the reliable sentinel distinguishing temp from real exec:
#
#   Temp server  (--skip-networking present): strip SSL-clearing flags and inject
#                                             real cert paths so the server uses
#                                             CA-signed material throughout —
#                                             require_secure_transport = ON is
#                                             honoured with no security compromise.
#
#   Real server  (--skip-networking absent):  cert paths come from mariadb-primary.cnf;
#                                             pass args through unchanged.
#
# entrypoint.sh (vault/docker/standalone) places certs at /etc/mysql/ssl/ before
# exec-ing docker-entrypoint.sh, so they are always present when this wrapper runs.

case " $* " in
    *" --skip-networking "*)
        _filtered=
        for _arg; do
            case "${_arg}" in
                --skip-ssl|--ssl-cert=*|--ssl-key=*|--ssl-ca=*) ;;
                *) _filtered="${_filtered} ${_arg}" ;;
            esac
        done
        # shellcheck disable=SC2086
        set -- ${_filtered}
        exec mariadbd-real "$@" \
            --ssl-cert=/etc/mysql/ssl/server.crt \
            --ssl-key=/etc/mysql/ssl/server.key \
            --ssl-ca=/etc/mysql/ssl/ca.crt
        ;;
    *)
        exec mariadbd-real "$@"
        ;;
esac
