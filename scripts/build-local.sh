#!/usr/bin/env bash
# Build images on this machine, for this machine: build/<name>:<version line>. Pushes nothing;
# only CI publishes.
#
# Usage: ./scripts/build-local.sh redis nginx       # every version line of each image
#        ./scripts/build-local.sh --arch amd64 redis
#        DOCKER=podman ./scripts/build-local.sh redis
set -euo pipefail

arch=()
if [[ "${1:-}" == --arch ]]; then
    arch=(--platform "linux/$2")
    shift 2
fi
(( $# )) || { sed -n '5,7s/^# \{0,1\}//p' "$0" >&2; exit 2; }
for name in "$@"; do
    jq -e --arg n "$name" 'any(.images[]; .name == $n)' images.json >/dev/null \
        || { echo "${name} is not in images.json" >&2; exit 1; }
    while IFS= read -r entry; do
        args=()
        while IFS= read -r arg; do args+=("$arg"); done < <(jq -r '
            (."build-args" // {} | to_entries[] | "--build-arg", "\(.key)=\(.value)"),
            (."build-contexts" // {} | to_entries[] | "--build-context", "\(.key)=\(.value)")' <<<"$entry")
        "${DOCKER:-docker}" build ${arch[@]+"${arch[@]}"} ${args[@]+"${args[@]}"} \
            -t "$(jq -r '"build/\(.name):\(.version)"' <<<"$entry")" \
            -f "$(jq -r .dockerfile <<<"$entry")" "$(jq -r .context <<<"$entry")"
    done < <(jq -c --arg n "$name" '.images[] | select(.name == $n)' images.json)
done
