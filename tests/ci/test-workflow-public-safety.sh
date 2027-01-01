#!/usr/bin/env bash
# This repository is public: anyone can open a pull request that changes its code, and read its
# logs and artifacts. Static analysis only.
#
# Usage: ./tests/ci/test-workflow-public-safety.sh [repo root]

set -uo pipefail

REPO_ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
# none <description> <lines found>: passes when nothing was found
none() { if [[ -z "$2" ]]; then _pass "$1"; else _fail "$1: $(tr '\n' ' ' <<<"$2")"; fi; }

cd "$REPO_ROOT" || exit 1
shopt -s nullglob
workflows=(.github/workflows/*.yml .github/workflows/*.yaml)
(( ${#workflows[@]} )) || { echo "FATAL: no workflows under ${REPO_ROOT}" >&2; exit 1; }
actions=(.github/actions/*/action.yml)
code() { grep -HnvE '^[[:space:]]*#' "$@"; }

# A version label, not ubuntu-latest: an organisation runner has carried that label.
# A matrix job takes its runner from PLATFORMS in images.py, one GitHub-hosted runner per architecture.
none "every job runs on a GitHub-hosted ubuntu-24.04 runner" \
    "$(code "${workflows[@]}" | grep -E 'runs-on:' | grep -vE 'runs-on: (ubuntu-24\.04|\$\{\{ matrix\.runner \}\})$'
       python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import images
print("\n".join(r for r in images.PLATFORMS.values() if r not in ("ubuntu-24.04", "ubuntu-24.04-arm")))' \
           .github/actions/publish-image 2>&1)"
none "no trigger runs untrusted code with this repository's rights" \
    "$(code "${workflows[@]}" | grep -E '\b(pull_request_target|workflow_run|issue_comment)\b')"
none "no checkout leaves its token behind" \
    "$(for wf in "${workflows[@]}"; do
        (( $(grep -c 'uses: actions/checkout@' "$wf") == $(grep -c 'persist-credentials: false' "$wf") )) || echo "$wf"
    done)"
none "every action is pinned to a commit" \
    "$(code "${workflows[@]}" "${actions[@]}" | grep -E '^[^ ]+ *(- )?uses: ' | grep -vE 'uses: (\./|[^ ]+@[0-9a-f]{40}( |$))')"
none "every workflow declares top-level permissions" "$(grep -LE '^permissions:' "${workflows[@]}")"

from_forks=()
for wf in "${workflows[@]}"; do
    grep -qE '^  pull_request:|^on:.*pull_request' "$wf" && from_forks+=("$wf")
done
if (( ${#from_forks[@]} )); then
    _pass "pull requests are checked by: ${from_forks[*]}"
    none "pull-request workflows use no secret, write permission, registry login or push" \
        "$(code "${from_forks[@]}" .github/workflows/tests.yml \
            | grep -E "secrets[.[]|secrets: inherit|: write|write-all|login-action|push: '?true|publish\.yml")"
else
    _fail "no workflow checks pull requests"
fi
# An environment gives its secrets only to the branches it names; a repository secret reaches them all.
none "secrets are read only in jobs that run in an environment" \
    "$(awk '/^  [a-z-]+:$/ { job = $1; env = 0 } /^    environment: / { env = 1 }
            /secrets[.[]|secrets: inherit/ && !env { print FILENAME ": " job " " $0 }' "${workflows[@]}")"
none "the publish action pushes only when its caller asks" \
    "$(awk '/^    - name:/ { ok = 0 } /if: .*(inputs\.push == .true.|steps\.push\.outputs\.digest)/ { ok = 1 }
            /push=true|cosign (sign|attest)|images\.py" publish/ && !ok { print FILENAME ": " $0 }' "${actions[@]}")"
none "no scan report is uploaded as a public artifact" \
    "$(awk '/upload-artifact@/ { on = 1 } /^      - name:/ { on = 0 } on && /(sarif|outputs\.evidence }}$)/ { print FILENAME ": " $0 }' "${workflows[@]}")"

none "no private path is in the tree" "$(ls -d .vscode docs/compliance 2>/dev/null)"

echo "passed: ${PASS}, failed: ${FAIL}"
[[ "$FAIL" -eq 0 ]]
