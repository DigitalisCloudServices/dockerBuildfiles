#!/bin/sh
# Runs as redis: the runtime dir is redis-owned 0700, and under cap_drop: [ALL] root cannot
# enter it. su-exec needs SETUID/SETGID, which the compose service keeps.
[ "$(id -u)" = 0 ] && exec su-exec redis "$0" "$@"
d="${REDIS_RUNTIME_DIR:-/tmp/redis}"
if [ -s "${d}/.auth" ]; then
  REDISCLI_AUTH="$(cat "${d}/.auth")"
  export REDISCLI_AUTH
fi
[ "$(redis-cli -s "${d}/redis.sock" ping 2>/dev/null)" = "PONG" ] || exit 1
