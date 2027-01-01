#!/bin/sh
# validate MARIADB_LONG_QUERY_TIME before it is templated into the MariaDB cnf.
#
# A value that is not a positive decimal number would stop mariadbd starting, which is a worse
# outcome than a wrong slow-log threshold, so fall back to the default and say so.
# 0 is rejected too: it logs every statement.

MARIADB_LONG_QUERY_TIME_DEFAULT=0.5

normalise_long_query_time() {
    case "${MARIADB_LONG_QUERY_TIME:-}" in
        ''|*[!0-9.]*|*.*.*|.) _lqt_ok=0 ;;
        *) awk -v v="${MARIADB_LONG_QUERY_TIME}" 'BEGIN { exit !(v + 0 > 0) }' && _lqt_ok=1 || _lqt_ok=0 ;;
    esac
    if [ "${_lqt_ok}" -ne 1 ]; then
        echo "[mariadb] WARN: MARIADB_LONG_QUERY_TIME='${MARIADB_LONG_QUERY_TIME:-}' is not a positive number; using ${MARIADB_LONG_QUERY_TIME_DEFAULT}" >&2
        MARIADB_LONG_QUERY_TIME="${MARIADB_LONG_QUERY_TIME_DEFAULT}"
    fi
    export MARIADB_LONG_QUERY_TIME
}
