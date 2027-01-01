#!/usr/bin/env bash
# =============================================================================
# Admin — backup status file (sourced by backup.sh; defines one function)
# =============================================================================
# Records the result of each backup run where a consumer can read it: point
# BACKUP_STATUS_FILE at a small directory shared read-only with the application.
# The shape is:
#
#   { "targets": [ { "name": "database", "last_run_at": <unix>, "success": <bool>,
#                    "size_bytes": <int>, "error": "<reason, failures only>" } ],
#     "written_at": <unix> }
#
# Environment:
#   BACKUP_STATUS_FILE   Path of the status file (optional). Unset: no status
#                        is written, for deployments with no consumer.
# =============================================================================

# Record this run: _backup_status_write <true|false> <size_bytes> [reason]
#
# The file is replaced by a rename from a temporary file in the same
# directory, so a reader never sees it half written, and it is left 0644: the
# reader is another container's user, neither the owner nor in the group.
# A status that cannot be written is reported on stderr and never fails the
# backup, whose archive is what matters.
_backup_status_write() {
  [[ -n "${BACKUP_STATUS_FILE:-}" ]] || return 0
  local _now _tmp=""
  _now="$(date -u +%s)"
  if _tmp="$(mktemp "${BACKUP_STATUS_FILE}.XXXXXX" 2>/dev/null)" \
    && jq -n --argjson ok "$1" --argjson size "$2" --arg reason "${3:-}" --argjson now "${_now}" \
         '{targets: [{name: "database", last_run_at: $now, success: $ok, size_bytes: $size}
                     + (if $reason == "" then {} else {error: $reason} end)],
           written_at: $now}' >"${_tmp}" \
    && chmod 0644 "${_tmp}" \
    && mv -f "${_tmp}" "${BACKUP_STATUS_FILE}"; then
    return 0
  fi
  [[ -z "${_tmp}" ]] || rm -f "${_tmp}"
  printf '[backup] WARN: could not write the backup status to %s; its consumer will not see this run.\n' \
    "${BACKUP_STATUS_FILE}" >&2
}
