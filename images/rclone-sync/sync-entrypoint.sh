#!/bin/sh
# sync-entrypoint.sh — near-realtime rclone sync for application storage volume.
#
# Strategy:
#   1. inotifywait watches /data recursively for CLOSE_WRITE, MOVED_TO, DELETE.
#   2. On any event, runs rclone sync /data → $RCLONE_REMOTE_PATH.
#   3. crond runs a full sync every $RCLONE_SYNC_INTERVAL seconds as a fallback.
#
# All rclone credentials are supplied via environment variables:
#   RCLONE_CONFIG_REMOTE_TYPE, RCLONE_CONFIG_REMOTE_*, etc.
# No rclone config file is written to disk.
set -eu

REMOTE="${RCLONE_REMOTE_PATH:-remote:app-backup}"
SYNC_INTERVAL="${RCLONE_SYNC_INTERVAL:-300}"
DATA_DIR="/data"

# Build rclone remote name from env vars (rclone reads RCLONE_CONFIG_<NAME>_* vars)
# Using the name "remote" to match RCLONE_REMOTE_PATH prefix.
RCLONE_OPTS="--config /dev/null --log-level INFO"

do_sync() {
  echo "[rclone-sync] Syncing ${DATA_DIR} → ${REMOTE} ..."
  rclone sync ${DATA_DIR} "${REMOTE}" ${RCLONE_OPTS} || \
    echo "[rclone-sync] WARNING: rclone sync exited non-zero (will retry)" >&2
}

# ── Periodic fallback via background sleep loop ──────────────────────────────
# Runs as the same non-root user; no crond or root required.
periodic_loop() {
  while true; do
    sleep "${SYNC_INTERVAL}"
    echo "[rclone-sync] Periodic sync (every ${SYNC_INTERVAL}s) ..."
    do_sync
  done
}
periodic_loop &

# ── Initial full sync on startup ────────────────────────────────────────────
echo "[rclone-sync] Initial sync on startup ..."
do_sync

# ── inotifywait event loop ──────────────────────────────────────────────────
echo "[rclone-sync] Starting inotifywait watch on ${DATA_DIR} ..."
inotifywait -m -r -e close_write -e moved_to -e delete \
  --format '%w%f' \
  "${DATA_DIR}" | while read -r CHANGED_PATH; do
  echo "[rclone-sync] Change detected: ${CHANGED_PATH}"
  do_sync
done
