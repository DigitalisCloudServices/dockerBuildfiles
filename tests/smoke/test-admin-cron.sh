#!/usr/bin/env bash
# Smoke test: the admin image's scheduler runs the jobs its entrypoint registers.
#
# With a correct-looking crontab and a scheduler that ignores it, no job ever fires and
# nothing says so. This test starts the image as a hardened compose file does (image
# user, cap_drop ALL, no-new-privileges), registers an every-minute probe job
# through the entrypoint's /opt/cron.d loader, and checks that:
#   1. the probe job runs and its output reaches `docker logs`;
#   2. every crontab line the entrypoint writes runs through /tmp/cron-env.sh;
#   3. every crontab command runs without an "unbound variable" error when it
#      is started with an empty environment, as a scheduler may start it;
#   4. with BACKUP_ENABLED unset (the compose default is false) no backup job
#      is registered and the scheduler still runs the /opt/cron.d jobs;
#   5. a schedule the scheduler cannot parse (minute 99, in a .cron file or in
#      BACKUP_SCHEDULE) is dropped with a warning instead of stopping the
#      scheduler — supercronic refuses to start on such a line, which would
#      stop every job, not just the broken one;
#   6. startup warns when backups have no offsite copy;
#   7. with BACKUP_JOB=host (the host's timer runs the backup)
#      no backup.sh job is registered and the integrity check still is.
#
# Usage: tests/smoke/test-admin-cron.sh
# To test a local build, tag it with the registry name and pick the tag:
#   docker build -t "$(. tests/smoke/lib.sh; IMAGE_TAG=local image admin)" images/admin
#   IMAGE_TAG=local tests/smoke/test-admin-cron.sh
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/smoke/lib.sh
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-admin-cron"
OFF_NAME="smoke-admin-cron-off"
BAD_NAME="smoke-admin-cron-bad"
LOCAL_NAME="smoke-admin-cron-local"
S3_NAME="smoke-admin-cron-s3"
HOST_NAME="smoke-admin-cron-host"
OFFSITE_WARNING="No offsite copy"
CRONTAB="/var/spool/cron/crontabs/admin"
PROBE_MARKER="admin-cron-probe-fired"
# A job scheduled every minute fires at the next minute boundary, so two
# minutes covers container start plus one full minute.
FIRE_TIMEOUT="${FIRE_TIMEOUT:-130}"

FIXTURE="$(mktemp -d)"
cleanup() {
    _rm "$NAME"
    _rm "$OFF_NAME"
    _rm "$BAD_NAME"
    _rm "$LOCAL_NAME"
    _rm "$S3_NAME"
    _rm "$HOST_NAME"
    rm -rf "$FIXTURE" "$BAD_FIXTURE"
}
trap cleanup EXIT

# The probe is a script, not an inline command, so the entrypoint's ${VAR}
# expansion of .cron lines cannot touch it.
cat > "${FIXTURE}/probe.sh" <<EOF
#!/bin/sh
echo "${PROBE_MARKER} uid=\$(id -u)"
EOF
cat > "${FIXTURE}/probe.cron" <<'EOF'
* * * * * /tmp/cron-env.sh /bin/sh /opt/cron.d/probe.sh >> /proc/1/fd/1 2>&1
EOF
chmod 0755 "$FIXTURE"
chmod 0644 "${FIXTURE}/probe.sh" "${FIXTURE}/probe.cron"

# The same probe plus a .cron file whose schedule passes a field-shape check
# but not the scheduler's parser.
BAD_FIXTURE="$(mktemp -d)"
cp -p "${FIXTURE}/probe.sh" "${FIXTURE}/probe.cron" "$BAD_FIXTURE/"
echo '99 * * * * /bin/true' > "${BAD_FIXTURE}/bad.cron"
chmod 0755 "$BAD_FIXTURE"
chmod 0644 "${BAD_FIXTURE}/bad.cron"

# Start the image in schedule mode as compose does. The variables are the ones
# compose gives the service that backup.sh requires. VAULT_TOKEN without
# VAULT_ADDR keeps the entrypoint from waiting for a Vault server, and
# MARIADB_PORT=1 makes any database call fail at once: the test only needs
# backup.sh to get past its environment checks. Extra docker arguments follow
# the container name.
_start_admin() {
    local name="$1"
    shift
    _rm "$name"
    docker run -d \
        --name "$name" \
        --cap-drop ALL \
        --security-opt no-new-privileges:true \
        -v "${CRON_FIXTURE:-$FIXTURE}:/opt/cron.d:ro" \
        -e BACKUP_PASSPHRASE=smoke-backup-passphrase \
        -e MARIADB_BACKUP_PASSWORD=smoke-backup-db-password \
        -e MARIADB_HOST=127.0.0.1 \
        -e MARIADB_PORT=1 \
        -e VAULT_TOKEN=smoke-vault-token \
        "$@" \
        "$(image admin)" schedule >/dev/null
}

_start_admin "$NAME" -e BACKUP_ENABLED=true
_start_admin "$OFF_NAME"
CRON_FIXTURE="$BAD_FIXTURE" _start_admin "$BAD_NAME" -e BACKUP_ENABLED=true -e "BACKUP_SCHEDULE=99 * * * *"
_start_admin "$LOCAL_NAME" -e BACKUP_ENABLED=true -e RCLONE_REMOTE_PATH=remote:backups -e RCLONE_CONFIG_REMOTE_TYPE=local
_start_admin "$S3_NAME" -e BACKUP_ENABLED=true -e RCLONE_REMOTE_PATH=remote:backups -e RCLONE_CONFIG_REMOTE_TYPE=s3
_start_admin "$HOST_NAME" -e BACKUP_ENABLED=true -e BACKUP_JOB=host

# True once the probe marker appears in the container's logs; false when the
# container stops or FIRE_TIMEOUT passes first.
_probe_fired() {
    local name="$1"
    for _ in $(seq 1 "$FIRE_TIMEOUT"); do
        grep -q "$PROBE_MARKER" <<<"$(docker logs "$name" 2>&1)" && return 0
        [[ "$(docker inspect --format='{{.State.Status}}' "$name" 2>/dev/null)" == "running" ]] || return 1
        sleep 1
    done
    return 1
}

# --- 1. A registered every-minute job runs and reaches docker logs ---------
if _probe_fired "$NAME"; then
    _pass "admin: every-minute job registered via /opt/cron.d ran and logged"
else
    _fail "admin: every-minute job registered via /opt/cron.d did not run within ${FIRE_TIMEOUT}s"
    docker logs "$NAME" 2>&1 | tail -n 20 | sed 's/^/      /'
fi

# --- 2. Every crontab line runs through the environment wrapper ------------
commands=()
unwrapped=()
crontab_text="$(docker exec "$NAME" cat "$CRONTAB" 2>/dev/null || true)"
while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*= ]] && continue
    if [[ "$line" =~ ^[[:space:]]*@ ]]; then
        read -r _ cmd <<<"$line"
    else
        read -r _ _ _ _ _ cmd <<<"$line"
    fi
    commands+=("$cmd")
    [[ "$cmd" == "/tmp/cron-env.sh "* ]] || unwrapped+=("$cmd")
done <<<"$crontab_text"

if ! grep -q "backup.sh" <<<"$crontab_text"; then
    _fail "admin: crontab ${CRONTAB} has no backup.sh entry"
elif ! grep -qE '^0 3 1-7 \* \* .*/integrity-check\.sh --first-sunday ' <<<"$crontab_text"; then
    _fail "admin: crontab ${CRONTAB} has no first-Sunday integrity-check.sh entry"
elif [[ ${#unwrapped[@]} -eq 0 ]]; then
    _pass "admin: all ${#commands[@]} crontab commands run through /tmp/cron-env.sh"
else
    _fail "admin: ${#unwrapped[@]} crontab command(s) bypass /tmp/cron-env.sh"
    printf '      %s\n' "${unwrapped[@]}"
fi

# --- 3. Every crontab command survives an empty environment ----------------
for cmd in ${commands[@]+"${commands[@]}"}; do
    docker exec "$NAME" timeout 60 env -i /bin/sh -c "$cmd" || true
done
unbound="$(docker logs "$NAME" 2>&1 | grep "unbound variable" || true)"
if [[ ${#commands[@]} -gt 0 && -z "$unbound" ]]; then
    _pass "admin: crontab commands find every variable they need under env -i"
else
    _fail "admin: crontab commands fail under an empty environment"
    [[ -n "$unbound" ]] && printf '      %s\n' "${unbound//$'\n'/$'\n'      }"
fi

# --- 4. BACKUP_ENABLED unset: no backup job, scheduler still running -------
# The probe firing proves the entrypoint has finished writing the crontab.
if ! _probe_fired "$OFF_NAME"; then
    _fail "admin: /opt/cron.d job did not run with BACKUP_ENABLED unset"
    docker logs "$OFF_NAME" 2>&1 | tail -n 10 | sed 's/^/      /'
elif grep -qE "backup.sh|integrity-check.sh" <<<"$(docker exec "$OFF_NAME" cat "$CRONTAB")"; then
    _fail "admin: backup or integrity job registered although BACKUP_ENABLED is unset"
else
    _pass "admin: BACKUP_ENABLED unset registers no backup or integrity job and still runs /opt/cron.d jobs"
fi

# --- 5. An unparseable schedule is dropped, not fatal ----------------------
if ! _probe_fired "$BAD_NAME"; then
    _fail "admin: an unparseable schedule stopped the scheduler"
    docker logs "$BAD_NAME" 2>&1 | tail -n 10 | sed 's/^/      /'
else
    bad_logs="$(docker logs "$BAD_NAME" 2>&1)"
    bad_crontab="$(docker exec "$BAD_NAME" cat "$CRONTAB")"
    if ! grep -q "bad.cron: unusable schedule" <<<"$bad_logs"; then
        _fail "admin: unparseable .cron line was not reported"
    elif ! grep -q "BACKUP_SCHEDULE.*will NEVER run" <<<"$bad_logs"; then
        _fail "admin: unparseable BACKUP_SCHEDULE was not reported"
    elif grep -qE "^99 |backup.sh" <<<"$bad_crontab"; then
        _fail "admin: unparseable schedule reached the crontab"
    else
        _pass "admin: unparseable schedules are reported and dropped; other jobs still run"
    fi
fi

# --- 6. Startup warns when backups have no offsite copy --------------------
# By now every container has finished its entrypoint (checks 1, 4 and 5 waited
# for a probe run); each case is BACKUP_ENABLED, remote path, remote type.
offsite_bad=()
for spec in "$NAME:warn" "$LOCAL_NAME:warn" "$S3_NAME:quiet" "$OFF_NAME:quiet"; do
    name="${spec%%:*}"
    # Capture first: under pipefail, grep -q exiting early fails the pipe.
    logs="$(docker logs "$name" 2>&1)"
    if grep -q "$OFFSITE_WARNING" <<<"$logs"; then got=warn; else got=quiet; fi
    [[ "$got" == "${spec#*:}" ]] || offsite_bad+=("${name}: expected ${spec#*:}, got ${got}")
done
if [[ ${#offsite_bad[@]} -eq 0 ]]; then
    _pass "admin: offsite warning only when backups are on and the remote is unset or local"
else
    _fail "admin: offsite startup warning wrong"
    printf '      %s\n' "${offsite_bad[@]}"
fi

# --- 7. BACKUP_JOB=host: no backup.sh job, integrity check kept ----------
if ! _probe_fired "$HOST_NAME"; then
    _fail "admin: /opt/cron.d job did not run with BACKUP_JOB=host"
    docker logs "$HOST_NAME" 2>&1 | tail -n 10 | sed 's/^/      /'
else
    host_crontab="$(docker exec "$HOST_NAME" cat "$CRONTAB")"
    if grep -q "backup.sh" <<<"$host_crontab"; then
        _fail "admin: backup.sh registered although BACKUP_JOB=host"
    elif ! grep -qE '^0 3 1-7 \* \* .*/integrity-check\.sh --first-sunday ' <<<"$host_crontab"; then
        _fail "admin: BACKUP_JOB=host lost the first-Sunday integrity-check.sh entry"
    else
        _pass "admin: BACKUP_JOB=host registers the integrity check but no backup.sh job"
    fi
fi

_report
