#!/bin/sh
d="${REDIS_RUNTIME_DIR:-/tmp/redis}"
if [ -s /tmp/redis_password ]; then
  REDISCLI_AUTH="$(cat /tmp/redis_password)"
  export REDISCLI_AUTH
fi
[ "$(redis-cli -s "${d}/redis.sock" ping 2>/dev/null)" = "PONG" ] || exit 1
