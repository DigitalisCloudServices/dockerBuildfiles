#!/usr/bin/env bash
# Run every container smoke test.
#
# Usage:
#   ./tests/smoke/run-all.sh [--tag IMAGE_TAG] [--skip-teardown]
#
# Environment variables (override defaults in lib.sh):
#   IMAGE_TAG      Image tag to test (default: latest)
#   IMAGE_PREFIX   Registry and namespace, such as docker.io/example (required)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/smoke/lib.sh
source "${SCRIPT_DIR}/lib.sh"

SKIP_TEARDOWN=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag)      IMAGE_TAG="$2"; shift 2 ;;
        --skip-teardown) SKIP_TEARDOWN=true; shift ;;
        *) echo "Unknown argument: $1"; exit 1 ;;
    esac
done
export IMAGE_TAG IMAGE_PREFIX

echo "==============================="
echo "  Smoke Tests"
echo "  IMAGE_TAG=${IMAGE_TAG}"
echo "  IMAGE_PREFIX=${IMAGE_PREFIX}"
echo "==============================="
echo ""

cleanup() {
    if [[ "$SKIP_TEARDOWN" == "false" ]]; then
        echo ""
        echo "Cleaning up..."
        _stop_vault
        _teardown_network
    fi
}
trap cleanup EXIT

_setup_network
_start_vault
source "${SCRIPT_DIR}/seed-vault.sh"

echo ""
echo "Running service smoke tests..."
echo ""

# Run each service test — continue even if individual tests fail
for test_script in "${SCRIPT_DIR}"/test-*.sh; do
    echo "--- $(basename "$test_script") ---"
    bash "$test_script" || true
    echo ""
done

_report
