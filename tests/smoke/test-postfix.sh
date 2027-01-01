#!/usr/bin/env bash
# Smoke test: Postfix relay entrypoint runs (credentials loaded from Vault in warn mode)
# and — critically — that the configuration the entrypoint computes is the configuration
# Postfix actually runs with, proven by relaying a real message to a Mailpit sink.
#
# the entrypoint wrote every runtime setting into /run/postfix-config but started
# Postfix without -c, so it ran from /etc/postfix and silently discarded all of them.
# Postfix still started and still reported healthy, so a start/health-only assertion
# passed while 100% of production mail failed. Assert on effect, never on the banner.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

NAME="smoke-postfix"
SINK="smoke-postfix-sink"
_rm "$NAME"
_rm "$SINK"

# Mail sink standing in for the upstream provider.
docker run -d \
    --name "$SINK" \
    --network "$SMOKE_NET" \
    "$(image mailpit)" >/dev/null

_wait_running "$SINK" 20 || { _fail "postfix: mail sink did not start"; _report; exit 1; }

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e SMTP_RELAY_HOST="$SINK" \
    "$(image postfix)" >/dev/null

if _wait_exit_ok "$NAME" 20; then
    _fail "postfix: started without inbound TLS certs outside dev mode (fail-open)"
elif [[ "$(docker inspect --format='{{.State.Status}}' "$NAME" 2>/dev/null)" == "exited" ]]; then
    _pass "postfix: refuses to start without inbound TLS certs (non-dev)"
else
    _fail "postfix: still running without inbound TLS certs outside dev mode (fail-open)"
fi
_rm "$NAME"

docker run -d \
    --name "$NAME" \
    --network "$SMOKE_NET" \
    -e SMTP_MODE=dev \
    -e VAULT_ADDR="${VAULT_ADDR_CONTAINER}" \
    -e VAULT_TOKEN="${VAULT_TOKEN}" \
    -e VAULT_CACERT=/dev/null \
    -e SMTP_RELAY_HOST="$SINK" \
    -e SMTP_RELAY_PORT=1025 \
    -e SMTP_RELAY_TLS=off \
    -e SMTP_RELAY_USER=smoke-relay-user \
    -e SMTP_RELAY_PASSWORD=smoke-relay-pass \
    "$(image postfix)" >/dev/null

if _wait_running "$NAME" 20; then
    _pass "postfix: container starts"
else
    _fail "postfix: container did not reach running state"
fi

# Only meaningful when the image declares a healthcheck. Locally built images use
# podman's OCI format, which silently drops HEALTHCHECK; deployments get one from
# compose instead. Asserting unconditionally would fail for reasons unrelated to mail.
if [[ "$(docker inspect "$NAME" --format '{{if .Config.Healthcheck}}yes{{end}}' 2>/dev/null)" == "yes" ]]; then
    if _wait_healthy "$NAME" 30; then
        _pass "postfix: healthcheck passes"
    else
        _fail "postfix: healthcheck did not pass within 30s"
    fi
else
    echo "  (image declares no HEALTHCHECK — skipped; compose supplies one in deployments)"
fi

# ── The configuration Postfix is actually running with ───────────────────────
# Do not trust the startup banner, and do not rely on pgrep (busybox lacks -x).
# Probe both candidate config dirs: the entrypoint's writable working copy and
# the image default. At least one must carry the relayhost, and the end-to-end
# check below proves the daemon is actually reading that one.
CANDIDATE_DIRS="${POSTFIX_CONF_DIR:-/run/postfix-config} /etc/postfix"

CFG=""
for d in $CANDIDATE_DIRS; do
    v="$(docker exec "$NAME" /usr/sbin/postconf -c "$d" -h relayhost 2>/dev/null || true)"
    if [[ -n "$v" ]]; then CFG="$d"; break; fi
done

if [[ -n "$CFG" ]]; then
    RELAYHOST="$(docker exec "$NAME" /usr/sbin/postconf -c "$CFG" -h relayhost 2>/dev/null || true)"
    if [[ "$RELAYHOST" == "[${SINK}]:1025" ]]; then
        _pass "postfix: relayhost configured in ${CFG} (${RELAYHOST})"
    else
        _fail "postfix: relayhost wrong in ${CFG} — expected [${SINK}]:1025, got '${RELAYHOST}'"
    fi
else
    _fail "postfix: no relayhost in any of:${CANDIDATE_DIRS// / } — upstream relay not configured"
fi

# The upstream SASL map type must be one this Postfix build supports (lmdb, not hash).
MAPS=""
[[ -n "$CFG" ]] && MAPS="$(docker exec "$NAME" /usr/sbin/postconf -c "$CFG" -h smtp_sasl_password_maps 2>/dev/null || true)"
if [[ -z "$MAPS" ]]; then
    echo "  (no upstream SASL configured in this scenario — map type check skipped)"
else
    MAP_TYPE="${MAPS%%:*}"
    if docker exec "$NAME" /usr/sbin/postconf -m 2>/dev/null | grep -qx "$MAP_TYPE"; then
        _pass "postfix: SASL password map type '${MAP_TYPE}' is supported by this build"
    else
        _fail "postfix: SASL password map type '${MAP_TYPE}' unsupported (postconf -m omits it)"
    fi
fi

# ── End-to-end: does a message actually reach the upstream sink? ─────────────
docker exec "$NAME" sh -c \
    'printf "Subject: smoke\r\nFrom: relay@app.internal\r\nTo: sink@example.com\r\n\r\nbody\r\n" \
     | /usr/sbin/sendmail -f relay@app.internal sink@example.com' >/dev/null 2>&1 || true

DELIVERED=0
for _ in $(seq 1 30); do
    COUNT="$(docker exec "$SINK" sh -c \
        'wget -qO- http://127.0.0.1:8025/api/v1/messages 2>/dev/null' 2>/dev/null \
        | grep -oE '"total"[[:space:]]*:[[:space:]]*[0-9]+' | grep -oE '[0-9]+$' | head -1)"
    if [[ -n "${COUNT:-}" ]] && (( COUNT > 0 )); then DELIVERED=1; break; fi
    sleep 1
done

if (( DELIVERED == 1 )); then
    _pass "postfix: message relayed end-to-end to upstream sink"
else
    _fail "postfix: message never reached upstream sink (queue: $(docker exec "$NAME" postqueue -p 2>&1 | tail -1))"
fi

_rm "$NAME"
_rm "$SINK"
_report
