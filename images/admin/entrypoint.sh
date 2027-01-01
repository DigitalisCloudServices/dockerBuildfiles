#!/usr/bin/env bash
# =============================================================================
# Admin Container — Entrypoint
# =============================================================================
# CMD modes:
#   schedule         Run backups on BACKUP_SCHEDULE cron expression (default);
#                    with BACKUP_JOB=host the host runs the backup and only the
#                    integrity check and /opt/cron.d jobs are scheduled here
#   backup now       Run a single backup immediately and exit
#   (a restore runs on the host, inside the primary's container, the only place root may log in)
#   shell            Drop to an interactive bash shell (for manual ops)
# =============================================================================

set -euo pipefail

SCRIPTS="/opt/admin/scripts"
# Overridable so the cron-registration logic can be exercised in tests.
CRONTAB_FILE="${CRONTAB_FILE:-/var/spool/cron/crontabs/admin}"
BACKUP_SCHEDULE="${BACKUP_SCHEDULE:-0 2 * * *}"   # Default: 02:00 UTC daily
CMD="${1:-schedule}"

GREEN='\033[0;32m'; YELLOW='\033[0;33m'; RESET='\033[0m'
info() { printf "${GREEN}[admin]${RESET} %s\n" "$*"; }
warn() { printf "${YELLOW}[admin] WARNING${RESET} %s\n" "$*" >&2; }

# ── Crontab line validation ───────────────────────────────────────────────────
# A malformed schedule must never reach the scheduler. Busybox crond (used
# before 2026-10-05) silently ignored such a line, so it looked like a job that
# was not due yet; supercronic refuses to start at all, which would stop every
# job. Two rendering mistakes produce one, and both went unnoticed in
# production for months:
#
#   1. `envsubst` does NOT implement shell default-expansion. A .cron file
#      written as `${SCHEDULE:-0 7 * * *} /path/cmd` is passed through
#      verbatim, and the scheduler then reads `${SCHEDULE:-0` as the minute field.
#      Schedules must be a bare `${SCHEDULE}`, with the default supplied by
#      docker-compose.yml (Compose *does* implement `:-`).
#   2. If that bare variable is unset — e.g. the .cron file was updated but the
#      container was not recreated — the line renders with no schedule at all
#      and begins with the command path.
#
# Both are caught here and reported loudly rather than disappearing.

# True when "$1" begins with a parseable cron schedule followed by a command.
_cron_schedule_ok() {
    local line="$1" first rest
    read -r first rest <<< "${line}"
    # @reboot / @daily / @hourly … take a command and no other fields.
    if [[ "${first}" =~ ^@[a-z]+$ ]]; then
        [[ -n "${rest}" ]]
        return
    fi
    # Field one must look like a cron field — digits and , - / * only. This is
    # what rejects a leftover `${VAR…` and a command path in field one.
    [[ "${first}" =~ ^[0-9*,/-]+$ ]] || return 1
    # Five schedule fields, then a non-empty command.
    [[ "${line}" =~ ^[[:space:]]*([^[:space:]]+[[:space:]]+){5}[^[:space:]] ]] || return 1
    _supercronic_accepts "${line}"
}

# The shape checks above catch rendering mistakes cheaply; supercronic is the
# authority on the rest (minute 99, month 13 ...). It refuses to start on any
# line it cannot parse, which would stop every job, so each line is put to it
# alone before it reaches the crontab.
_supercronic_accepts() {
    local probe rc
    probe="$(mktemp)"
    printf '%s\n' "$1" > "${probe}"
    supercronic -test "${probe}" > /dev/null 2>&1 && rc=0 || rc=1
    rm -f "${probe}"
    return "${rc}"
}

# Render one .cron file through envsubst and append only usable lines.
_register_cron_file() {
    local file="$1" name line kept=0 skipped=0
    name="$(basename "${file}")"
    while IFS= read -r line || [[ -n "${line}" ]]; do
        # Comments, blanks and environment assignments are valid crontab
        # content with no schedule of their own — pass them through untouched.
        if [[ -z "${line//[[:space:]]/}" ]] || [[ "${line}" =~ ^[[:space:]]*# ]] \
            || [[ "${line}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
            printf '%s\n' "${line}" >> "${CRONTAB_FILE}"
            continue
        fi
        if _cron_schedule_ok "${line}"; then
            printf '%s\n' "${line}" >> "${CRONTAB_FILE}"
            kept=$((kept + 1))
        else
            skipped=$((skipped + 1))
            warn "${name}: unusable schedule — this job will NEVER run: ${line}"
        fi
    done < <(envsubst < "${file}")
    if [[ "${skipped}" -gt 0 ]]; then
        warn "${name}: ${kept} job(s) registered, ${skipped} skipped as unusable."
    else
        info "Registered ${kept} cron entry/entries from ${name}."
    fi
}

# ── Wait for Vault to be ready ────────────────────────────────────────────────
# Polls /v1/sys/health until Vault is initialised and unsealed.  Loops
# indefinitely with exponential backoff (2 s → 30 s cap) so that containers
# always obtain their credentials even when Vault starts after them (e.g.
# after an unclean DinD host restart).
_wait_for_vault() {
    local delay=2 max_delay=30 status
    while true; do
        status=$(curl -sf -o /dev/null -w "%{http_code}" \
            --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
            "${VAULT_ADDR}/v1/sys/health" 2>/dev/null || echo "000")
        case "${status}" in
            200|429|473)
                # 200 active, 429 HA standby, 473 perf-standby — all unsealed
                info "Vault ready (HTTP ${status})."
                return 0
                ;;
            *)
                info "Vault not ready (HTTP ${status}) — retrying in ${delay}s ..."
                sleep "${delay}"
                delay=$(( delay * 2 ))
                [[ "${delay}" -gt "${max_delay}" ]] && delay="${max_delay}"
                ;;
        esac
    done
}

# ── Fetch credentials from Vault ──────────────────────────────────────────────
if [[ -n "${VAULT_ADDR:-}" && -n "${VAULT_TOKEN:-}" ]]; then
    _wait_for_vault
    _vault_fetch() {
        # $1=mount $2=path $3=field
        printf 'X-Vault-Token: %s\n' "${VAULT_TOKEN}" \
            | curl -sf \
                -H @- \
                --cacert "${VAULT_CACERT:-/certs/ca/ca.crt}" \
                "${VAULT_ADDR}/v1/${1}/data/${2}" \
            | jq -r ".data.data.${3} // empty"
    }
    # One mount per class of secret: passwords/passphrases live in `secrets/`,
    # rclone keys in `crypto/external/rclone`; PII stays in `pii/`. Admin no
    # longer reads from `config/` for any of these — `config/` is now operational
    # settings only.
    _S="${VAULT_MOUNT_SECRETS:-secrets}"
    _C="${VAULT_MOUNT_CRYPTO:-crypto}"
    _P="${VAULT_MOUNT_PII:-pii}"

    _v="$(_vault_fetch "${_S}" "app/mariadb/root" "password" 2>/dev/null || true)"
    if [[ -n "${_v}" ]]; then
        MARIADB_ROOT_PASSWORD="${_v}"; export MARIADB_ROOT_PASSWORD
        info "MARIADB_ROOT_PASSWORD loaded from Vault."
    else
        info "WARNING: MARIADB_ROOT_PASSWORD absent from Vault — jobs that need root will fail (backups use the backup user)."
    fi

    _v="$(_vault_fetch "${_S}" "app/proxysql/admin" "password" 2>/dev/null || true)"
    if [[ -n "${_v}" ]]; then
        PROXYSQL_ADMIN_PASSWORD="${_v}"; export PROXYSQL_ADMIN_PASSWORD
        info "PROXYSQL_ADMIN_PASSWORD loaded from Vault."
    else
        info "WARNING: PROXYSQL_ADMIN_PASSWORD absent from Vault — jobs that change ProxySQL will fail."
    fi

    _v="$(_vault_fetch "${_S}" "app/backup" "passphrase" 2>/dev/null || true)"
    if [[ -n "${_v}" ]]; then
        BACKUP_PASSPHRASE="${_v}"; export BACKUP_PASSPHRASE
        info "BACKUP_PASSPHRASE loaded from Vault."
    elif [[ -z "${BACKUP_PASSPHRASE:-}" ]]; then
        info "WARNING: BACKUP_PASSPHRASE absent from Vault and env — backup encryption will fail."
    fi

    _v_key="$(_vault_fetch "${_C}" "external/rclone" "access_key_id" 2>/dev/null || true)"
    _v_sec="$(_vault_fetch "${_C}" "external/rclone" "secret_access_key" 2>/dev/null || true)"
    if [[ -n "${_v_key}" ]]; then
        RCLONE_CONFIG_REMOTE_ACCESS_KEY_ID="${_v_key}"; export RCLONE_CONFIG_REMOTE_ACCESS_KEY_ID
        RCLONE_CONFIG_REMOTE_SECRET_ACCESS_KEY="${_v_sec}"; export RCLONE_CONFIG_REMOTE_SECRET_ACCESS_KEY
        info "rclone credentials loaded from Vault."
    elif [[ -z "${RCLONE_CONFIG_REMOTE_ACCESS_KEY_ID:-}" ]]; then
        info "WARNING: rclone credentials absent from Vault and env — offsite backup upload will not work."
    fi

    _v="$(_vault_fetch "${_P}" "app/admin-contact" "email_to" 2>/dev/null || true)"
    if [[ -n "${_v}" ]]; then
        ADMIN_EMAIL_TO="${_v}"; export ADMIN_EMAIL_TO
        info "ADMIN_EMAIL_TO loaded from Vault."
    elif [[ -z "${ADMIN_EMAIL_TO:-}" ]]; then
        info "WARNING: ADMIN_EMAIL_TO absent from Vault and env — email notifications disabled."
    fi

    # ── Generic extra KV secrets (project-supplied) ────────────────────────
    # VAULT_KV_SECRETS: JSON array of objects, each with keys:
    #   env    — name of the environment variable to export
    #   mount  — Vault KV v2 mount name (one of: "config", "secrets", "crypto", "pii")
    #   path   — secret path within the mount (e.g. "app/mariadb/app")
    #   field  — field name within the secret's data map
    # Example (set in docker-compose.yml or .env):
    #   VAULT_KV_SECRETS='[{"env":"MY_TOKEN","mount":"secrets","path":"app/myapp","field":"token"}]'
    if [[ -n "${VAULT_KV_SECRETS:-}" ]]; then
        _count=$(printf '%s' "${VAULT_KV_SECRETS}" | jq 'length' 2>/dev/null || echo "0")
        for _i in $(seq 0 "$((_count - 1))"); do
            _env=$(printf '%s' "${VAULT_KV_SECRETS}" | jq -r ".[$_i].env")
            _mount=$(printf '%s' "${VAULT_KV_SECRETS}" | jq -r ".[$_i].mount")
            _path=$(printf '%s' "${VAULT_KV_SECRETS}" | jq -r ".[$_i].path")
            _field=$(printf '%s' "${VAULT_KV_SECRETS}" | jq -r ".[$_i].field")
            _v="$(_vault_fetch "${_mount}" "${_path}" "${_field}" 2>/dev/null || true)"
            if [[ -n "${_v}" ]]; then
                export "${_env}=${_v}"
                info "${_env} loaded from Vault (${_mount}/${_path}#${_field})."
            else
                info "WARNING: ${_env} absent from Vault (${_mount}/${_path}#${_field}) — skipping."
            fi
        done
    fi
else
    info "WARNING: VAULT_ADDR or VAULT_TOKEN not set — using env var credentials only."
fi

case "${CMD}" in

  schedule)
    info "Starting admin container."

    # Write the crontab directly; admin owns its directory (pre-created in
    # the Dockerfile), so no crontab binary or privilege is needed. Backups are
    # opt-in: the job is registered only when BACKUP_ENABLED=true. It goes
    # through /tmp/cron-env.sh like every /opt/cron.d job, because backup.sh
    # stops on an unset MARIADB_BACKUP_PASSWORD and must not depend on the
    # environment the scheduler happens to pass.
    : > "${CRONTAB_FILE}"
    chmod 600 "${CRONTAB_FILE}"
    if [[ "${BACKUP_ENABLED:-false}" == "true" ]]; then
        _backup_line="${BACKUP_SCHEDULE} /tmp/cron-env.sh /bin/bash ${SCRIPTS}/backup.sh >> /proc/1/fd/1 2>&1"
        # BACKUP_JOB=host: a timer on the host runs the backup and calls this
        # container only for the upload, retention and mail. This
        # container then registers no backup.sh job; the integrity check stays.
        if [[ "${BACKUP_JOB:-}" == "host" ]]; then
            info "Nightly backup: run by the host's timer (BACKUP_JOB=host); no backup.sh job registered."
        elif _cron_schedule_ok "${_backup_line}"; then
            printf '%s\n' "${_backup_line}" >> "${CRONTAB_FILE}"
            info "Backup schedule: ${BACKUP_SCHEDULE}"
            info "Output: ${BACKUP_OUTPUT_DIR:-/backups}"
        else
            warn "BACKUP_SCHEDULE='${BACKUP_SCHEDULE}' is unusable — scheduled backups will NEVER run."
        fi
        # Restore test on the first Sunday of each month (the script's guard
        # turns "days 1-7" into "first Sunday"; see integrity-check.sh).
        _integrity_line="0 3 1-7 * * /tmp/cron-env.sh /bin/bash ${SCRIPTS}/integrity-check.sh --first-sunday >> /proc/1/fd/1 2>&1"
        _cron_schedule_ok "${_integrity_line}" && printf '%s\n' "${_integrity_line}" >> "${CRONTAB_FILE}" \
            && info "Integrity check: first Sunday of each month, 03:00 UTC."
        [[ -n "${RCLONE_REMOTE_PATH:-}" && "${RCLONE_CONFIG_REMOTE_TYPE:-}" != "local" ]] \
            || warn "No offsite copy: RCLONE_REMOTE_PATH is unset or RCLONE_CONFIG_REMOTE_TYPE=local, so archives stay on this host."
    else
        info "Scheduled backups disabled (BACKUP_ENABLED=${BACKUP_ENABLED:-false}); no backup job registered."
    fi

    # ── Generate the cron environment wrapper ─────────────────────────────
    # /tmp/cron-env.sh restores this process's full exported environment
    # (compose variables plus every Vault-fetched secret) and then execs its
    # arguments, so a job sees the same environment however it is started:
    # by the scheduler, by `docker exec`, or under `env -i`. Secrets stay out
    # of the crontab. umask 077 keeps the file private from the moment it is
    # created. Usage in a .cron file:
    #   ${SCHEDULE} /tmp/cron-env.sh /bin/bash /opt/cron.d/my-script.sh >> /proc/1/fd/1 2>&1
    (
        umask 077
        {
            printf '#!/usr/bin/env bash\n# Auto-generated at %s — do not edit\n' \
                "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
            export -p
            printf 'exec "$@"\n'
        } > /tmp/cron-env.sh
    )
    chmod 700 /tmp/cron-env.sh
    info "Cron environment wrapper written to /tmp/cron-env.sh."

    # ── Register project-supplied cron jobs from /opt/cron.d/ ─────────────
    # Files matching /opt/cron.d/*.cron are appended to the user crontab.
    # Each file is processed with envsubst so the schedule expression can
    # reference environment variables, e.g.:
    #   ${MIGRATION_CRON_SCHEDULE} /tmp/cron-env.sh /bin/bash /opt/cron.d/migrate.sh >> /proc/1/fd/1 2>&1
    # Lines beginning with # are treated as comments and passed through as-is.
    # The schedule MUST be a bare ${VAR}: envsubst does not implement shell
    # default-expansion, so ${VAR:-default} reaches the scheduler verbatim and the job
    # never fires. _register_cron_file validates every rendered line and warns
    # rather than letting a malformed entry look like an idle one.
    if compgen -G "/opt/cron.d/*.cron" > /dev/null 2>&1; then
        for _cron_file in /opt/cron.d/*.cron; do
            _register_cron_file "${_cron_file}"
        done
    fi

    info "Cron schedule registered.  Waiting for first trigger ..."

    # ── Migration trigger (project-supplied, optional) ──────────────────────
    # A script at this path runs in the background from startup, for work that
    # cannot wait for the first cron tick, such as applying migrations and then
    # watching for new files with inotifywait.
    if [[ -f /opt/cron.d/migration-trigger.sh ]]; then
        info "Starting migration trigger (startup run + file watch)..."
        /tmp/cron-env.sh /bin/bash /opt/cron.d/migration-trigger.sh >> /proc/1/fd/1 2>&1 &
    fi

    # Send a startup notification
    "${SCRIPTS}/notify.sh" \
      --subject "Admin container started" \
      --body "Admin container started at $(date -u +%Y-%m-%dT%H:%M:%SZ).
Backup schedule: ${BACKUP_SCHEDULE} (BACKUP_ENABLED=${BACKUP_ENABLED:-false})
Host: $(hostname)" || true

    # supercronic runs every job as admin and logs each run to stderr, which
    # is `docker logs`. It needs no root and no capabilities, so it works under
    # the compose service's cap_drop ALL and no-new-privileges.
    exec supercronic "${CRONTAB_FILE}"
    ;;

  backup)
    # Allow: backup now  OR  backup (no arg)
    info "Running backup now ..."
    exec "${SCRIPTS}/backup.sh"
    ;;

  shell)
    info "Dropping to interactive shell ..."
    exec /bin/bash
    ;;

  *)
    echo "Unknown command: ${CMD}"
    echo "Valid commands: schedule | backup [now] | shell (a restore runs on the host)"
    exit 1
    ;;

esac
