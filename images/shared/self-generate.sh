#!/bin/sh
# self-generate.sh — standalone credential and TLS generation for MariaDB
#
# Sourced by entrypoints when VAULT_ADDR/VAULT_TOKEN are absent.
# All functions are idempotent: generation only runs when artefacts are missing.
#
# Functions:
#   selfgen_innodb_key PERSIST_PATH
#   selfgen_passwords  ROOT_VAR [APP_VAR] [REPL_VAR]
#   selfgen_tls        PERSIST_DIR CN

_SG_SVC="${_SG_SVC:-selfgen}"

# selfgen_innodb_key PERSIST_PATH
# Exports INNODB_KEY. Generates and persists on first call; reuses on restart.
selfgen_innodb_key() {
    _sg_persist="$1"
    if [ -f "${_sg_persist}" ]; then
        INNODB_KEY="$(cat "${_sg_persist}")"
        printf '[%s] Reusing existing InnoDB key from %s\n' "${_SG_SVC}" "${_sg_persist}" >&2
    else
        mkdir -p "$(dirname "${_sg_persist}")"
        INNODB_KEY="$(openssl rand -hex 32)"
        printf '%s\n' "${INNODB_KEY}" > "${_sg_persist}"
        chmod 600 "${_sg_persist}"
        printf '[%s] Generated new InnoDB encryption key (persisted to %s)\n' \
            "${_SG_SVC}" "${_sg_persist}" >&2
    fi
    export INNODB_KEY
}

# selfgen_passwords ROOT_VAR [APP_VAR] [REPL_VAR]
# Each var: kept if already set and non-empty; otherwise generated and echoed to stdout.
# Pass an empty string "" to skip a slot (e.g. replica has no app password).
selfgen_passwords() {
    _sg_root_var="${1:-}"
    _sg_app_var="${2:-}"
    _sg_repl_var="${3:-}"

    for _sg_var in "${_sg_root_var}" "${_sg_app_var}" "${_sg_repl_var}"; do
        [ -z "${_sg_var}" ] && continue
        eval "_sg_cur=\${${_sg_var}:-}"
        if [ -z "${_sg_cur}" ]; then
            _sg_val="$(openssl rand -base64 24 | tr -d '/')"
            eval "export ${_sg_var}='${_sg_val}'"
            printf '[%s] Generated %s=%s\n' "${_SG_SVC}" "${_sg_var}" "${_sg_val}"
        else
            printf '[%s] Using provided %s\n' "${_SG_SVC}" "${_sg_var}" >&2
        fi
    done
}

# selfgen_tls PERSIST_DIR CN
# Generates a self-signed CA and server cert under PERSIST_DIR on first call, or when the server
# key from an older image is not ECDSA P-256 (post-quantum plan 2.1: the CA is ECDSA P-384
# signing with SHA-384, the server key is ECDSA P-256, which every current client accepts; an RSA key
# is replaced at the next start).
# Copies ca.crt, server.crt, server.key to ${_SG_SSL_DIR} (/etc/mysql/ssl) with mysql ownership.
selfgen_tls() {
    _sg_dir="$1"
    _sg_cn="$2"
    _sg_ssl="${_SG_SSL_DIR:-/etc/mysql/ssl}"

    if [ -f "${_sg_dir}/server.crt" ] && [ -f "${_sg_dir}/server.key" ] &&
        openssl pkey -in "${_sg_dir}/server.key" -noout -text 2>/dev/null | grep -q 'ASN1 OID: prime256v1'; then
        printf '[%s] Reusing existing TLS certificate from %s\n' "${_SG_SVC}" "${_sg_dir}" >&2
    else
        mkdir -p "${_sg_dir}"
        rm -f "${_sg_dir}/ca.key" "${_sg_dir}/ca.crt" "${_sg_dir}/ca.srl" "${_sg_dir}/server.key" \
            "${_sg_dir}/server.crt" "${_sg_dir}/server.csr"

        openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:secp384r1 \
            -pkeyopt ec_param_enc:named_curve -out "${_sg_dir}/ca.key" 2>/dev/null
        openssl req -new -x509 -sha384 -days 3650 \
            -key "${_sg_dir}/ca.key" \
            -out "${_sg_dir}/ca.crt" \
            -subj "/CN=${_sg_cn}-ca" 2>/dev/null

        openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 \
            -pkeyopt ec_param_enc:named_curve -out "${_sg_dir}/server.key" 2>/dev/null
        openssl req -new \
            -key "${_sg_dir}/server.key" \
            -out "${_sg_dir}/server.csr" \
            -subj "/CN=${_sg_cn}" 2>/dev/null
        openssl x509 -req -sha384 -days 3650 \
            -in "${_sg_dir}/server.csr" \
            -CA "${_sg_dir}/ca.crt" \
            -CAkey "${_sg_dir}/ca.key" \
            -CAcreateserial \
            -out "${_sg_dir}/server.crt" 2>/dev/null
        rm "${_sg_dir}/server.csr"

        chmod 600 "${_sg_dir}/ca.key" "${_sg_dir}/server.key"
        chmod 644 "${_sg_dir}/ca.crt" "${_sg_dir}/server.crt"
        printf '[%s] Generated self-signed TLS certificate for %s (ECDSA P-256, CA ECDSA P-384)\n' \
            "${_SG_SVC}" "${_sg_cn}" >&2
    fi

    mkdir -p "${_sg_ssl}"
    cp "${_sg_dir}/ca.crt"     "${_sg_ssl}/ca.crt"
    cp "${_sg_dir}/server.crt" "${_sg_ssl}/server.crt"
    cp "${_sg_dir}/server.key" "${_sg_ssl}/server.key"
    chown mysql:mysql "${_sg_ssl}/ca.crt" "${_sg_ssl}/server.crt" "${_sg_ssl}/server.key"
    chmod 644 "${_sg_ssl}/ca.crt" "${_sg_ssl}/server.crt"
    chmod 600 "${_sg_ssl}/server.key"
}
