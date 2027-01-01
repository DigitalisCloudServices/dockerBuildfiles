#!/usr/bin/env bash
# Run the admin backup smoke tests against the image CI just built, before it is published.
#
# Usage: IMAGE=<image reference> ./tests/ci/test-admin-image.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1

export IMAGE_TAG="ci-$$" IMAGE_PREFIX="local"
# shellcheck source=tests/smoke/lib.sh
source tests/smoke/lib.sh
ref="$(image admin)"
docker tag "${IMAGE:?set IMAGE to the image to test}" "${ref}" || exit 1
trap 'docker rmi "${ref}" >/dev/null 2>&1' EXIT

rc=0
# An application's own commands: a mounted directory is on PATH but cannot replace an image tool,
# and a file mounted over a path the image does not have works on a read-only root.
work="$(mktemp -d)"
trap 'rm -rf "${work}"; docker rmi "${ref}" >/dev/null 2>&1' EXIT
chmod 755 "${work}"
printf '#!/bin/sh\necho from-the-application\n' | tee "${work}/hello" > "${work}/jq"
chmod 755 "${work}/hello" "${work}/jq"
out="$(docker run --rm --read-only --entrypoint sh -v "${work}:/opt/admin/commands:ro" \
    -v "${work}/hello:/opt/admin/scripts/hello:ro" "${ref}" \
    -c 'hello; /opt/admin/scripts/hello; command -v jq')"
if [[ "${out}" == $'from-the-application\nfrom-the-application\n/usr/bin/jq' ]]; then
    echo "  [PASS] mounted commands run and do not replace the image's tools"
else
    echo "  [FAIL] mounted commands: ${out}"; rc=1
fi

for t in backup-user cron integrity retention; do
    timeout 600 bash "tests/smoke/test-admin-${t}.sh" || { echo "FAILED: test-admin-${t}.sh"; rc=1; }
done
exit "${rc}"
