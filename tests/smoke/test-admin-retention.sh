#!/usr/bin/env bash
# Smoke test: admin backup retention and upload-failure alerting
#
# Retention rule under test (prune-backups.sh): an archive is deleted when the
# timestamp in its name is more than BACKUP_RETAIN_DAYS old, or more than
# BACKUP_RETAIN_WEEKLY old if that timestamp falls on a Sunday (UTC). The
# archive just written is never deleted, names that do not parse are never
# touched, and backups.sha256 loses exactly the lines of deleted archives.
# The same rule applies to the rclone remote. backup.sh runs the prune only
# after a fully successful run: a failed dump or a failed upload deletes
# nothing, and a failed upload is logged at ERROR and alerted.
#
# Usage: IMAGE_TAG=<tag> tests/smoke/test-admin-retention.sh
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/smoke/lib.sh
source "${SCRIPT_DIR}/lib.sh"
ADMIN_PREFIX="smoke-admin-ret"
# shellcheck source=tests/smoke/admin-lib.sh
source "${SCRIPT_DIR}/admin-lib.sh"
trap _admin_cleanup EXIT
_admin_setup
_admin_volume backups
_admin_volume remote
_admin_volume rootbk 0:0 0755   # a host directory nobody gave to the admin user
BK="${ADMIN_PREFIX}-backups"
RM="${ADMIN_PREFIX}-remote"
DAY=86400

# Boundary fixtures sit 60 s either side of a limit, so keep clear of midnight.
sod=$(( $(date +%s) % DAY ))
if (( sod < 120 || sod > DAY - 120 )); then sleep $(( (DAY - sod + 120) % DAY )); fi
NOW="$(date +%s)"
_dow() { _fmt_epoch "$1" '%u'; }

# Daily limit D: both boundary fixtures must be weekdays, so Sunday cannot decide.
D=30
while [[ "$(_dow $((NOW - D*DAY - 60)))" == 7 || "$(_dow $((NOW - D*DAY + 60)))" == 7 ]]; do D=$((D + 1)); done
# Weekly limit W: both boundary fixtures must be Sundays.
W=90
until [[ "$(_dow $((NOW - W*DAY - 60)))" == 7 && "$(_dow $((NOW - W*DAY + 60)))" == 7 ]]; do W=$((W + 1)); done
s=45; until [[ "$(_dow $((NOW - s*DAY)))" == 7 ]]; do s=$((s + 1)); done

KEEP_DAILY="$(_archive_name $((NOW - D*DAY + 60)))"   # one minute inside D
DEL_DAILY="$(_archive_name $((NOW - D*DAY - 60)))"    # one minute past D
KEEP_SUNDAY="$(_archive_name $((NOW - s*DAY)))"       # Sunday, past D, inside W
DEL_MONDAY="$(_archive_name $((NOW - s*DAY + DAY)))"  # the Monday after it: Sunday decides
KEEP_SUN_W="$(_archive_name $((NOW - W*DAY + 60)))"   # Sunday, one minute inside W
DEL_SUN_W="$(_archive_name $((NOW - W*DAY - 60)))"    # Sunday, one minute past W
JUST_WRITTEN="$(_archive_name $((NOW - 200*DAY)))"    # old, but named as the new archive
ODD="app-backup-unparseable.tar.gz.enc"
KEPT=("$KEEP_DAILY" "$KEEP_SUNDAY" "$KEEP_SUN_W" "$JUST_WRITTEN" "$ODD")
DELETED=("$DEL_DAILY" "$DEL_MONDAY" "$DEL_SUN_W")

# Write every fixture with an mtime matching its name, a ledger line for each,
# an unrelated ledger line and an old non-archive file.
_seed() {
    # shellcheck disable=SC2016 # expanded by the container's shell
    _admin_sh '
        for n in ${NAMES}; do
            echo x > "${DIR}/${n}"
            printf "%s  %s\n" "$(sha256sum "${DIR}/${n}" | cut -c1-64)" "${n}" >> "${DIR}/backups.sha256"
            t="${n#app-backup-}"; t="${t%.tar.gz.enc}"
            if [[ "${t}" =~ ^[0-9]{8}-[0-9]{6}$ ]]; then
                touch -d "${t:0:8} ${t:9:2}:${t:11:2}:${t:13:2} UTC" "${DIR}/${n}"
            fi
        done
        printf "deadbeef  unrelated-file.tar.gz\n" >> "${DIR}/backups.sha256"
        echo x > "${DIR}/notes.txt"; touch -d 2020-01-01 "${DIR}/notes.txt"' \
        -e DIR="$1" -e NAMES="${KEPT[*]} ${DELETED[*]}" -v "${BK}:/backups" -v "${RM}:/remote"
}
_listing() { _admin_sh "ls -1 $1; echo ---; cat $1/backups.sha256 2>/dev/null || true" -v "${BK}:/backups" -v "${RM}:/remote"; }

# Assert which fixtures survive in a directory. Usage: _expect <label> <dir> <listing> <deleted...>
_expect() {
    local label="$1" dir="$2" listing="$3" files ledger n bad=()
    shift 3
    files="${listing%%---*}"
    ledger="${listing#*---}"
    for n in "${KEPT[@]}"; do grep -qxF "$n" <<<"$files" || bad+=("kept file missing: $n"); done
    for n in "$@"; do grep -qxF "$n" <<<"$files" && bad+=("expired file still there: $n"); done
    if [[ "$dir" == /backups ]]; then
        grep -qxF notes.txt <<<"$files" || bad+=("notes.txt touched")
        for n in "${KEPT[@]}"; do grep -q "  ${n}\$" <<<"$ledger" || bad+=("ledger lost: $n"); done
        for n in "$@"; do grep -q "  ${n}\$" <<<"$ledger" && bad+=("ledger kept: $n"); done
        grep -q '  unrelated-file.tar.gz$' <<<"$ledger" || bad+=("ledger lost unrelated line")
    fi
    if [[ ${#bad[@]} -eq 0 ]]; then _pass "$label"; else _fail "$label"; printf '      %s\n' "${bad[@]}"; fi
}

_prune() {
    _admin_job "/opt/admin/scripts/prune-backups.sh '$1'" -v "${BK}:/backups" -v "${RM}:/remote" \
        -e BACKUP_OUTPUT_DIR=/backups -e RCLONE_REMOTE_PATH=/remote "${@:2}"
}

echo "Retention limits: daily ${D}d, weekly ${W}d; mid-range Sunday ${s}d ago."

# --- 0. The archive directory contract -------------------------------------
# shellcheck disable=SC2016 # expanded by the container's shell
_check "image: admin is ${ADMIN_UID}:${ADMIN_GID}" \
    test "$(_admin_sh 'echo "$(id -u admin):$(id -g admin)"')" = "${ADMIN_UID}:${ADMIN_GID}"
if out="$(_admin_job /opt/admin/scripts/backup.sh -v "${ADMIN_PREFIX}-rootbk:/backups" -e BACKUP_OUTPUT_DIR=/backups)"; then
    _fail "backup: succeeded into a root-owned 0755 /backups"
elif grep -q "/backups is not writable" <<<"$out" && grep -q "\[msmtp-stub\] Subject: Backup FAILED" <<<"$out"; then
    _pass "backup: a root-owned 0755 /backups fails loudly, naming the cause"
else
    _fail "backup: a root-owned 0755 /backups failed without naming the cause"; _indent "$(tail -n 6 <<<"$out")"
fi

# --- 1. Bad limits delete nothing ----------------------------------------
_seed /backups; _seed /remote
# A backup taken on the host can share the directory: pubkey-mode
# archives have a <stem>.key.enc sibling, and it keeps its own ledger.
DEL_STEM="${DEL_DAILY%.tar.gz.enc}"; KEEP_STEM="${KEEP_DAILY%.tar.gz.enc}"
_admin_sh "for n in ${DEL_STEM} ${KEEP_STEM}; do echo k > /backups/\${n}.key.enc; printf 'abc  %s\n' \${n}.tar.gz.enc >> /backups/app-backups.sha256; done" \
    -v "${BK}:/backups"
for bad in "-e BACKUP_RETAIN_DAYS=abc" "-e BACKUP_RETAIN_DAYS=30 -e BACKUP_RETAIN_WEEKLY=7"; do
    # shellcheck disable=SC2086 # $bad is a list of docker arguments
    if out="$(_prune "$JUST_WRITTEN" $bad)"; then _fail "prune: accepted bad limits ($bad)"; else
        _check "prune: refuses bad limits ($bad)" grep -q "ERROR" <<<"$out"
    fi
done
_expect "prune: bad limits deleted nothing locally" /backups "$(_listing /backups)"
_expect "prune: bad limits deleted nothing remotely" /remote "$(_listing /remote)"

# --- 2. The rule, locally and on the remote -------------------------------
if out="$(_prune "$JUST_WRITTEN" -e BACKUP_RETAIN_DAYS="$D" -e BACKUP_RETAIN_WEEKLY="$W")"; then
    _pass "prune: exits 0"
else
    _fail "prune: exited non-zero"; _indent "$out"
fi
_check "prune: logs the local count" grep -q "Local retention: 3 archive(s) deleted" <<<"$out"
_check "prune: logs the remote count" grep -q "Remote retention: 3 archive(s) deleted" <<<"$out"
_expect "prune: local archives follow the daily/Sunday rule; ledger pruned" /backups "$(_listing /backups)" "${DELETED[@]}"
_expect "prune: remote archives follow the same rule" /remote "$(_listing /remote)" "${DELETED[@]}"
extras="$(_admin_sh "ls -1 /backups; echo ---; cat /backups/app-backups.sha256" -v "${BK}:/backups")"
if ! grep -qxF "${DEL_STEM}.key.enc" <<<"${extras%%---*}" && grep -qxF "${KEEP_STEM}.key.enc" <<<"${extras%%---*}" \
    && ! grep -q "  ${DEL_DAILY}\$" <<<"${extras#*---}" && grep -q "  ${KEEP_DAILY}\$" <<<"${extras#*---}"; then
    _pass "prune: a deleted archive takes its .key.enc and its app-backups.sha256 line with it"
else
    _fail "prune: .key.enc sibling or app-backups.sha256 not kept in step"; _indent "$extras"
fi

# --- 3. backup.sh: prune only after a fully successful run ----------------
STALE_EPOCH=$((NOW - 60*DAY)); [[ "$(_dow "$STALE_EPOCH")" == 7 ]] && STALE_EPOCH=$((STALE_EPOCH - DAY))
STALE="$(_archive_name "$STALE_EPOCH")"
_admin_sh "echo x > /backups/${STALE}; echo x > /remote/${STALE}" -v "${BK}:/backups" -v "${RM}:/remote"
_admin_start_db
_backup() {
    _admin_job "/opt/admin/scripts/backup.sh" -v "${BK}:/backups" "$@" \
        -e BACKUP_OUTPUT_DIR=/backups -e RCLONE_REMOTE_PATH=/remote \
        -e BACKUP_RETAIN_DAYS="$D" -e BACKUP_RETAIN_WEEKLY="$W"
}
_has() { _admin_sh "test -e $1" -v "${BK}:/backups" -v "${RM}:/remote"; }

if _backup -v "${RM}:/remote" -e MARIADB_PORT=1 >/dev/null; then
    _fail "backup: succeeded with the database unreachable"
elif _has "/backups/${STALE}" && _has "/remote/${STALE}"; then
    _pass "backup: a failed dump deletes nothing"
else
    _fail "backup: a failed dump deleted an expired archive"
fi

if out="$(_backup -v "${RM}:/remote:ro")"; then
    _fail "backup: exited 0 although the upload failed"
else
    _check "backup: upload failure logged at ERROR" grep -q "ERROR.*upload" <<<"$out"
    _check "backup: upload failure alert sent" grep -q "\[msmtp-stub\] Subject: Backup upload FAILED" <<<"$out"
    _check "backup: a failed upload deletes nothing" _has "/backups/${STALE}"
fi

if out="$(_backup -v "${RM}:/remote")"; then
    newest="$(sed -n 's/^  File: *\/backups\///p' <<<"$out" | tail -1)"
    if ! _has "/backups/${STALE}" && ! _has "/remote/${STALE}" && [[ -n "$newest" ]] \
        && _has "/backups/${newest}" && _has "/remote/${newest}"; then
        _pass "backup: success uploads the new archive and prunes both sides"
    else
        _fail "backup: success run did not upload ${newest:-?} and prune ${STALE}"
    fi
    _check "backup: new archive in the ledger" grep -q "  ${newest}\$" <<<"$(_listing /backups)"
else
    _fail "backup: successful run exited non-zero"; _indent "$(tail -n 15 <<<"$out")"
fi

_report
