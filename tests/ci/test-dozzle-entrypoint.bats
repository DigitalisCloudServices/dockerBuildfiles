#!/usr/bin/env bats
# Dozzle always requires its login (2026-12-10). Runs the real image with the
# real dozzle binary: the container must refuse to start (exit 1, a message that never holds the
# password) on a missing, empty, short or placeholder password and on any no-login setting, and
# with a good password the log stream must answer only with the login.
#
# Needs Docker and its socket. Builds images/dozzle unless DOZZLE_TEST_IMAGE names a built image.
# Usage: bats tests/ci/test-dozzle-entrypoint.bats

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"

setup_file() {
    if [ -z "${DOZZLE_TEST_IMAGE:-}" ]; then
        export DOZZLE_TEST_IMAGE="dozzle-entrypoint-test:local"
        docker build -q -f "${REPO_ROOT}/images/dozzle/Dockerfile" -t "${DOZZLE_TEST_IMAGE}" \
            "${REPO_ROOT}/images" > /dev/null
    fi
}

setup() {
    NAME="dozzle-entrypoint-test-${BATS_TEST_NUMBER}-$$"
    DOCKER_OPTS=()
}

teardown() {
    docker rm -fv "${NAME}" > /dev/null 2>&1 || true
}

# _start ENV... [-- ARGS...]: starts the image detached with the Docker socket and a loopback port
# (plus any DOCKER_OPTS).
_start() {
    local envs=() args=()
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=(-e "$1"); shift; done
    [ "$#" -eq 0 ] || shift
    args=("$@")
    docker run -d --name "${NAME}" -v /var/run/docker.sock:/var/run/docker.sock:ro \
        -p 127.0.0.1::8080 "${DOCKER_OPTS[@]}" "${envs[@]}" "${DOZZLE_TEST_IMAGE}" "${args[@]}" > /dev/null
}

# _state: "<status> <exit code>" once the container has exited, or "running" after 15 s.
_state() {
    local s
    for _ in $(seq 1 30); do
        s="$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "${NAME}")"
        case "${s}" in exited*) echo "${s}"; return 0 ;; esac
        sleep 0.5
    done
    echo "running"
}

# _refuses SECRET MESSAGE: the container exited 1 with MESSAGE, and SECRET is not in its output.
_refuses() {
    [ "$(_state)" = "exited 1" ] || return 1
    run docker logs "${NAME}"
    [[ "${output}" == *"Refusing to start: Dozzle always requires its login"* ]] || return 1
    [[ "${output}" == *"$2"* ]] || return 1
    [ -z "$1" ] || [[ "${output}" != *"$1"* ]] || return 1
}

_url() {
    printf 'http://%s/api/events/stream' "$(docker port "${NAME}" 8080/tcp | head -1)"
}

# _code URL [CURL ARGS...]: the HTTP status of a short request to the event stream.
_code() {
    local url="$1"; shift
    curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$@" "${url}" || true
}

@test "no credentials: refuses to start" {
    _start
    _refuses "" "no Dozzle username"
}

@test "empty password: refuses to start" {
    _start DOZZLE_USERNAME=admin DOZZLE_PASSWORD=
    _refuses "" "the Dozzle password is empty"
}

@test "short password (31 characters): refuses to start without printing it" {
    local pw="Zs7Qe0kL9pXw2RtY6uVbNa4mC8dF1gH"
    [ "${#pw}" -eq 31 ]
    _start DOZZLE_USERNAME=admin "DOZZLE_PASSWORD=${pw}"
    _refuses "${pw}" "is shorter than 32 characters"
}

@test "placeholder password of 32 characters or more: refuses to start" {
    local pw="CHANGE_ME_generate_with_secrets_token_urlsafe_32"
    _start DOZZLE_USERNAME=admin "DOZZLE_PASSWORD=${pw}"
    _refuses "${pw}" "is a placeholder"
}

@test "DOZZLE_AUTH_PROVIDER=none: refuses to start" {
    _start DOZZLE_USERNAME=admin "DOZZLE_PASSWORD=$(openssl rand -hex 32)" DOZZLE_AUTH_PROVIDER=none
    _refuses "" "DOZZLE_AUTH_PROVIDER=none is not allowed"
}

@test "an --auth-provider flag: refuses to start" {
    _start DOZZLE_USERNAME=admin "DOZZLE_PASSWORD=$(openssl rand -hex 32)" -- --auth-provider none
    _refuses "" "the --auth-provider flag is not allowed"
}

@test "ENV=dev and DOZZLE_ALLOW_NO_AUTH=true open nothing" {
    _start ENV=dev DOZZLE_ALLOW_NO_AUTH=true
    _refuses "" "no Dozzle username"
}

@test "users.yml cannot be written: refuses to start without printing the password" {
    local pw
    pw="$(openssl rand -hex 32)"
    DOCKER_OPTS=(--read-only)
    _start DOZZLE_USERNAME=admin "DOZZLE_PASSWORD=${pw}"
    _refuses "${pw}" "dozzle generate could not write /data/users.yml"
}

@test "good password of exactly 32 characters: the stream needs the login" {
    local pw url
    pw="$(openssl rand -hex 16)"
    _start DOZZLE_USERNAME=admin "DOZZLE_PASSWORD=${pw}"
    [ "$(_state)" = "running" ]
    url="$(_url)"
    for _ in $(seq 1 20); do
        [ "$(_code "${url%/api/events/stream}/healthcheck")" = "200" ] && break
        sleep 0.5
    done

    [ "$(_code "${url}")" = "401" ]

    curl -s -o /dev/null -c "${BATS_TEST_TMPDIR}/jar" --data-urlencode "username=admin" \
        --data-urlencode "password=${pw}" "${url%/api/events/stream}/api/token"
    [ "$(_code "${url}" -b "${BATS_TEST_TMPDIR}/jar")" = "200" ]

    run docker exec "${NAME}" stat -c '%a' /data/users.yml
    [ "${output}" = "600" ]
    run docker logs "${NAME}"
    [[ "${output}" != *"${pw}"* ]] || return 1
}
