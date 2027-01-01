#!/usr/bin/env bash
# _pass/_fail always return 0, so `check && _pass || _fail` is a safe if-then-else here.
# shellcheck disable=SC2015
# The dante image allows no destination of its own: without rules it refuses to start, and with a
# mounted rules file it reaches what the file names and nothing else. Every container runs under
# the capabilities a hardened compose file leaves it (cap_drop ALL plus NET_BIND_SERVICE, SETUID
# and SETGID, no-new-privileges, 64 processes, 64 MB).
#
# Usage: IMAGE=<image> ./tests/ci/test-dante-image.sh

set -uo pipefail

IMAGE="${IMAGE:?set IMAGE to the image to test}"
N="dante-test-$$"
WORK="$(mktemp -d)"
trap 'docker rm -f "${N}" "${N}-target" >/dev/null 2>&1; docker network rm "${N}" >/dev/null 2>&1; rm -rf "${WORK}"' EXIT

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

RUN=(--network "${N}" --cap-drop ALL --cap-add NET_BIND_SERVICE --cap-add SETUID --cap-add SETGID
     --security-opt no-new-privileges:true --pids-limit 64 --memory 64m)
SUBNET=(-e DOCKER_SUBNET_PROXY_INTERNAL=0.0.0.0/0)
docker network create "${N}" >/dev/null

# refused <label> <message> [docker run args...]: sockd must not run, and the reason is named.
refused() {
    local label=$1 want=$2 out rc=0
    shift 2
    out="$(timeout 20 docker run --rm --name "${N}" "${RUN[@]}" "$@" "${IMAGE}" 2>&1)" || rc=$?
    docker rm -f "${N}" >/dev/null 2>&1
    [ "${rc}" -eq 1 ] && grep -qF -- "${want}" <<< "${out}" && _pass "${label}" \
        || _fail "${label}: rc=${rc} $(tail -2 <<< "${out}")"
}

echo "Without usable rules it refuses to start"
printf '# socks pass { only a comment }\n' > "${WORK}/comment.conf"
printf 'socks block {\n    from: 0.0.0.0/0 to: 0.0.0.0/0\n}\n' > "${WORK}/block.conf"
mkdir "${WORK}/dir.conf"
refused "no rules file" "no rules file at /etc/socks-proxy/rules.conf" "${SUBNET[@]}"
refused "a directory where the file should be" "no rules file at" "${SUBNET[@]}" -v "${WORK}/dir.conf:/etc/socks-proxy/rules.conf:ro"
refused "a file with only comments" "holds no 'socks pass' rule" "${SUBNET[@]}" -v "${WORK}/comment.conf:/etc/socks-proxy/rules.conf:ro"
refused "a file with only a block rule" "holds no 'socks pass' rule" "${SUBNET[@]}" -v "${WORK}/block.conf:/etc/socks-proxy/rules.conf:ro"
refused "no client subnet" "set DOCKER_SUBNET_PROXY_INTERNAL" -v "${WORK}/block.conf:/etc/socks-proxy/rules.conf:ro"

echo "With rules it reaches what they name and nothing else"
# shellcheck disable=SC2016
docker run -d --name "${N}-target" --network "${N}" --entrypoint sh "${IMAGE}" \
    -c 'for p in 8001 8002; do (while :; do echo "port $p" | nc -l -p "$p"; done) & done; wait' >/dev/null
# shellcheck disable=SC2016 # the $ must reach sockd's file unexpanded
printf '# costs $5\nsocks pass {\n    from: 0.0.0.0/0 to: %s port = 8001\n    protocol: tcp\n    log: connect error\n}\n' \
    "${N}-target" > "${WORK}/rules.conf"
docker run -d --name "${N}" "${RUN[@]}" "${SUBNET[@]}" -v "${WORK}/rules.conf:/etc/socks-proxy/rules.conf:ro" "${IMAGE}" >/dev/null
for _ in $(seq 20); do docker exec "${N}" nc -z 127.0.0.1 1080 2>/dev/null && break; sleep 0.5; done
fetch() { docker exec "${N}" sh -c "nc -w 3 -X 5 -x 127.0.0.1:1080 ${N}-target $1 </dev/null" 2>&1; }
out="$(fetch 8001)"
[ "${out}" = "port 8001" ] && _pass "the destination in the rules answers" || _fail "allowed destination: ${out} $(docker logs "${N}" 2>&1 | tail -3)"
direct="$(docker exec "${N}" sh -c "nc -w 3 ${N}-target 8002 </dev/null" 2>&1)"
out="$(fetch 8002)"
[ "${direct}" = "port 8002" ] && ! grep -q "port 8002" <<< "${out}" \
    && _pass "another port of the same host answers directly but not through the proxy" || _fail "blocked port: direct=${direct} proxy=${out}"
grep -qF '# costs $5' <(docker exec "${N}" cat /tmp/danted.conf) \
    && _pass "the rules are copied as they are" || _fail "rules were changed on the way"
users="$(docker exec "${N}" ps -o user,args | awk '/sockd/ && !/awk/ { print $1 }' | sort -u)"
[ "${users}" = sockd ] && _pass "sockd runs unprivileged" || _fail "sockd runs as: ${users}"
[ "$(docker inspect --format '{{.State.Status}} {{.RestartCount}}' "${N}")" = "running 0" ] \
    && _pass "still running" || _fail "stopped: $(docker logs --tail 3 "${N}" 2>&1)"

echo "Passed: ${PASS}  Failed: ${FAIL}"
[ "${FAIL}" -eq 0 ]
