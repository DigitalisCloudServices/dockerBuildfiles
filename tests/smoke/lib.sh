#!/usr/bin/env bash
# Shared helpers for smoke tests.
# Source this file; do not execute it directly.

SMOKE_NET="${SMOKE_NET:-smoke-test-net}"
VAULT_CONTAINER="${VAULT_CONTAINER:-smoke-vault}"
VAULT_ADDR_HOST="${VAULT_ADDR_HOST:-http://127.0.0.1:18200}"
VAULT_ADDR_CONTAINER="${VAULT_ADDR_CONTAINER:-http://smoke-vault:8200}"
VAULT_TOKEN="${VAULT_TOKEN:-smoke-root-token}"

# Where the images under test are: a registry and namespace, or "build" for local builds
# (scripts/build-local.sh).
IMAGE_PREFIX="${IMAGE_PREFIX:?set IMAGE_PREFIX, such as docker.io/example}"
IMAGE_TAG="${IMAGE_TAG:-latest}"

# image <name>[:<tag>]; images with more than one version line name the line
image() { [[ "$1" == *:* ]] && echo "${IMAGE_PREFIX}/$1" || echo "${IMAGE_PREFIX}/$1:${IMAGE_TAG}"; }

PASS=0
FAIL=0

_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

_setup_network() {
    docker network create "$SMOKE_NET" 2>/dev/null || true
}

_teardown_network() {
    docker network rm "$SMOKE_NET" 2>/dev/null || true
}

_start_vault() {
    echo "Starting Vault dev server..."
    docker rm -f "$VAULT_CONTAINER" 2>/dev/null || true
    docker run -d \
        --name "$VAULT_CONTAINER" \
        --network "$SMOKE_NET" \
        -p 18200:8200 \
        -e VAULT_DEV_ROOT_TOKEN_ID="$VAULT_TOKEN" \
        -e VAULT_DEV_LISTEN_ADDRESS="0.0.0.0:8200" \
        hashicorp/vault:1.21.4 server -dev >/dev/null

    for _ in $(seq 1 30); do
        if docker exec -e VAULT_ADDR=http://127.0.0.1:8200 \
                       -e VAULT_TOKEN="$VAULT_TOKEN" \
                       "$VAULT_CONTAINER" vault status >/dev/null 2>&1; then
            echo "  Vault dev ready."
            return 0
        fi
        sleep 1
    done
    echo "  ERROR: Vault dev server failed to start."
    return 1
}

_stop_vault() {
    docker rm -f "$VAULT_CONTAINER" 2>/dev/null || true
}

_vault() {
    docker exec \
        -e VAULT_ADDR=http://127.0.0.1:8200 \
        -e VAULT_TOKEN="$VAULT_TOKEN" \
        "$VAULT_CONTAINER" vault "$@"
}

# Common env vars for all vault-integrated containers
_vault_env() {
    echo "-e VAULT_ADDR=${VAULT_ADDR_CONTAINER}"
    echo "-e VAULT_TOKEN=${VAULT_TOKEN}"
    echo "-e VAULT_CACERT=/dev/null"
}

_rm() {
    docker rm -f "$1" 2>/dev/null || true
}

_wait_running() {
    local container="$1" timeout="${2:-30}"
    for _ in $(seq 1 "$timeout"); do
        local s
        s=$(docker inspect --format='{{.State.Status}}' "$container" 2>/dev/null || echo "gone")
        case "$s" in
            running) return 0 ;;
            exited|dead) return 1 ;;
        esac
        sleep 1
    done
    return 1
}

_wait_healthy() {
    local container="$1" timeout="${2:-90}"
    for _ in $(seq 1 "$timeout"); do
        local s
        s=$(docker inspect --format='{{.State.Health.Status}}' "$container" 2>/dev/null || echo "unknown")
        case "$s" in
            healthy)   return 0 ;;
            unhealthy) return 1 ;;
        esac
        sleep 1
    done
    return 1
}

_wait_exit_ok() {
    local container="$1" timeout="${2:-30}"
    for _ in $(seq 1 "$timeout"); do
        local s
        s=$(docker inspect --format='{{.State.Status}}' "$container" 2>/dev/null || echo "unknown")
        if [[ "$s" == "exited" ]]; then
            local code
            code=$(docker inspect --format='{{.State.ExitCode}}' "$container" 2>/dev/null || echo "1")
            [[ "$code" == "0" ]] && return 0 || return 1
        fi
        sleep 1
    done
    return 1
}

_report() {
    echo ""
    echo "==============================="
    echo "  Smoke test results"
    echo "  Passed: $PASS"
    echo "  Failed: $FAIL"
    echo "==============================="
    [[ $FAIL -eq 0 ]]
}
