#!/bin/sh

_DBENC_SVC="${_DBENC_SVC:-mariadb}"
DBENC_MARKER_NAME=".encryption-state"
DBENC_KEYFILE="${DBENC_KEYFILE:-/etc/mysql/encryption/keyfile}"
DBENC_CONF_DEST="${DBENC_CONF_DEST:-/etc/mysql/conf.d/db-encryption.cnf}"
DBENC_PAGE0_MAGIC="$(printf 's\016\014REt\001')"

_dbenc_log() { printf '[%s] %s\n' "${_DBENC_SVC}" "$*" >&2; }

_dbenc_page0_encrypted() {
    [ -f "$1" ] || return 1
    head -c 65536 "$1" 2>/dev/null | LC_ALL=C grep -qaF "${DBENC_PAGE0_MAGIC}"
}

_dbenc_redo_encrypted() {
    [ -s "$1" ] || return 1
    _dbenc_b0="$(od -An -tu1 -N1 "$1" 2>/dev/null | tr -d ' ')"
    [ -n "${_dbenc_b0}" ] && [ "${_dbenc_b0}" -ge 128 ]
}

_dbenc_binlog_encrypted() {
    [ -s "$1" ] || return 1
    _dbenc_fde="$(od -An -tu4 -j13 -N4 "$1" 2>/dev/null | tr -d ' ')"
    case "${_dbenc_fde}" in ''|*[!0-9]*) return 1 ;; esac
    _dbenc_t="$(od -An -tu1 -j$((4 + _dbenc_fde + 4)) -N1 "$1" 2>/dev/null | tr -d ' ')"
    [ "${_dbenc_t}" = "164" ]
}

dbenc_detect() {
    _dbenc_dir="${1:-/var/lib/mysql}"
    DBENC_EVIDENCE=""
    if [ -f "${_dbenc_dir}/${DBENC_MARKER_NAME}" ] && grep -q '^state=on$' "${_dbenc_dir}/${DBENC_MARKER_NAME}"; then
        DBENC_EVIDENCE="marker ${_dbenc_dir}/${DBENC_MARKER_NAME}"
        return 0
    fi
    for _dbenc_f in "${_dbenc_dir}"/ib_logfile*; do
        if _dbenc_redo_encrypted "${_dbenc_f}"; then
            DBENC_EVIDENCE="encrypted redo log ${_dbenc_f}"
            return 0
        fi
    done
    for _dbenc_f in "${_dbenc_dir}/ibdata1" "${_dbenc_dir}"/undo[0-9]*; do
        if _dbenc_page0_encrypted "${_dbenc_f}"; then
            DBENC_EVIDENCE="encrypted tablespace ${_dbenc_f}"
            return 0
        fi
    done
    _dbenc_hit="$(find "${_dbenc_dir}" -mindepth 2 -maxdepth 2 -name '*.ibd' -type f 2>/dev/null | while IFS= read -r _dbenc_f; do
        if _dbenc_page0_encrypted "${_dbenc_f}"; then printf '%s\n' "${_dbenc_f}"; break; fi
    done)"
    if [ -n "${_dbenc_hit}" ]; then
        DBENC_EVIDENCE="encrypted tablespace ${_dbenc_hit}"
        return 0
    fi
    for _dbenc_f in "${_dbenc_dir}"/*.[0-9][0-9][0-9][0-9][0-9][0-9]; do
        if _dbenc_binlog_encrypted "${_dbenc_f}"; then
            DBENC_EVIDENCE="encrypted binary log ${_dbenc_f}"
            return 0
        fi
    done
    if [ -s "${_dbenc_dir}/.innodb_encryption_key" ]; then
        DBENC_EVIDENCE="persisted standalone key ${_dbenc_dir}/.innodb_encryption_key"
        return 0
    fi
    return 1
}

dbenc_decide() {
    _dbenc_dir="${1:-/var/lib/mysql}"
    _dbenc_req="$(printf '%s' "${MARIADB_ENCRYPTION:-auto}" | tr '[:upper:]' '[:lower:]')"
    case "${_dbenc_req}" in
        on|off|auto) ;;
        ''|unset) _dbenc_req=auto ;;
        *)
            _dbenc_log "ERROR: MARIADB_ENCRYPTION='${MARIADB_ENCRYPTION}' is not one of on, off, auto (unset = auto)"
            return 1
            ;;
    esac
    DBENC_DETECTED=no
    if dbenc_detect "${_dbenc_dir}"; then
        DBENC_DETECTED=yes
    fi
    if [ "${_dbenc_req}" = "on" ]; then
        DBENC_EFFECTIVE=on
        if [ "${DBENC_DETECTED}" = "yes" ]; then
            _dbenc_log "Encryption at rest: ON (MARIADB_ENCRYPTION=on; data dir already encrypted: ${DBENC_EVIDENCE})"
        else
            _dbenc_log "Encryption at rest: ON (MARIADB_ENCRYPTION=on; no encrypted data yet, new and existing tablespaces will be encrypted)"
        fi
    elif [ "${DBENC_DETECTED}" = "yes" ]; then
        DBENC_EFFECTIVE=on
        if [ "${_dbenc_req}" = "off" ]; then
            _dbenc_log "WARNING: MARIADB_ENCRYPTION=off but the data dir holds encrypted data (${DBENC_EVIDENCE}). Encryption stays ON and the key is still required; decrypting is a separate manual operation (docs/db-encryption-at-rest.md)."
        else
            _dbenc_log "Encryption at rest: ON (MARIADB_ENCRYPTION unset/auto; data dir already encrypted: ${DBENC_EVIDENCE})"
        fi
    else
        DBENC_EFFECTIVE=off
        _dbenc_log "Encryption at rest: OFF (MARIADB_ENCRYPTION=${_dbenc_req}; no encrypted data found in ${_dbenc_dir})"
    fi
    export DBENC_EFFECTIVE DBENC_DETECTED
}

dbenc_validate_keyfile() {
    _dbenc_kf="${1:-${DBENC_KEYFILE}}"
    if [ ! -s "${_dbenc_kf}" ]; then
        _dbenc_log "ERROR: encryption key file ${_dbenc_kf} is missing or empty"
        return 1
    fi
    if grep -v '^[[:space:]]*$' "${_dbenc_kf}" | grep -v '^#' | grep -qvE '^[0-9]+;([0-9a-fA-F]{32}|[0-9a-fA-F]{48}|[0-9a-fA-F]{64})[[:space:]]*$'; then
        _dbenc_log "ERROR: encryption key file ${_dbenc_kf} is not in '<id>;<32|48|64 hex>' format"
        return 1
    fi
    if ! grep -qE '^1;' "${_dbenc_kf}"; then
        _dbenc_log "ERROR: encryption key file ${_dbenc_kf} has no key id 1"
        return 1
    fi
}

dbenc_refuse() {
    _dbenc_log "ERROR: $*"
    _dbenc_log "ERROR: refusing to start. The data directory has not been modified."
    exit 1
}

dbenc_write_marker() {
    _dbenc_dir="${1:-/var/lib/mysql}"
    _dbenc_m="${_dbenc_dir}/${DBENC_MARKER_NAME}"
    if [ -f "${_dbenc_m}" ] && grep -q '^state=on$' "${_dbenc_m}"; then
        return 0
    fi
    mkdir -p "${_dbenc_dir}"
    {
        printf 'state=on\n'
        printf 'since=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'by=%s\n' "${_DBENC_SVC}"
        printf 'reason=%s\n' "${DBENC_EVIDENCE:-MARIADB_ENCRYPTION=on}"
    } > "${_dbenc_m}.tmp"
    mv "${_dbenc_m}.tmp" "${_dbenc_m}"
    chown mysql:mysql "${_dbenc_m}" 2>/dev/null || true
    chmod 0644 "${_dbenc_m}"
    _dbenc_log "Wrote ${_dbenc_m}: this data dir now always starts with the key plugin loaded"
}

dbenc_apply_conf() {
    _dbenc_src="$1"
    if [ "${DBENC_EFFECTIVE:-off}" = "on" ]; then
        cp "${_dbenc_src}" "${DBENC_CONF_DEST}"
        chown mysql:mysql "${DBENC_CONF_DEST}" 2>/dev/null || true
        chmod 0644 "${DBENC_CONF_DEST}"
    else
        rm -f "${DBENC_CONF_DEST}"
    fi
}
