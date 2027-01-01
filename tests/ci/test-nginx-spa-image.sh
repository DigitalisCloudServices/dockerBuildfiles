#!/usr/bin/env bash
# _pass/_fail always return 0, so `check && _pass || _fail` is a safe if-then-else here.
# shellcheck disable=SC2015
# The nginx-spa image: serves the site from a mounted artifact with the edge headers, refuses to
# start without one, and hands gcsfuse the bucket settings under both their current and earlier
# names. gcsfuse and mountpoint are stubbed: a real mount needs a bucket and /dev/fuse.
#
# Usage: IMAGE=<image> ./tests/ci/test-nginx-spa-image.sh

set -uo pipefail

IMAGE="${IMAGE:?set IMAGE to the image to test}"
N="nginx-spa-test-$$"
WORK="$(mktemp -d)"
trap 'docker rm -f "${N}" >/dev/null 2>&1; rm -rf "${WORK}"' EXIT

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

mkdir -p "${WORK}/site" "${WORK}/source/src" "${WORK}/bin"
echo "single page" > "${WORK}/site/index.html"
tar czf "${WORK}/artifact.tar.gz" -C "${WORK}/site" .
echo '{}' > "${WORK}/key.json"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "GCSFUSE $GOOGLE_APPLICATION_CREDENTIALS $*"\n' > "${WORK}/bin/gcsfuse"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ -z "$NO_MOUNT" ]\n' > "${WORK}/bin/mountpoint"
chmod -R a+rX "${WORK}"
chmod 755 "${WORK}"/bin/*
ART=(-v "${WORK}/artifact.tar.gz:/run/artifact.tar.gz:ro")
STUB=(-v "${WORK}/bin:/stubs:ro" -e PATH=/stubs:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin)
KEY=(-v "${WORK}/key.json:/run/secrets/gcs_service_account:ro")
run() { docker run --rm "$@" 2>&1; }

echo "The site"
docker run -d --name "${N}" "${ART[@]}" "${IMAGE}" >/dev/null
out=""
for _ in $(seq 20); do out="$(docker exec "${N}" curl -si http://127.0.0.1/ 2>/dev/null)" && [ -n "${out}" ] && break; sleep 0.5; done
grep -q "single page" <<< "${out}" && _pass "serves the site from the artifact" || _fail "no site: $(docker logs --tail 3 "${N}" 2>&1)"
grep -qi '^x-content-type-options: nosniff' <<< "${out}" && grep -qi '^server: nginx' <<< "${out}" \
    && ! grep -qi '^server: nginx/' <<< "${out}" && _pass "security headers present, nginx version hidden" || _fail "headers: ${out}"
grep -q "no bucket mounted" <<< "$(docker logs "${N}" 2>&1)" && _pass "mounts nothing unless a bucket is named" || _fail "bucket message missing"
out="$(run "${IMAGE}")"
rc=$?
[ "${rc}" -eq 1 ] && grep -q "No artifact found" <<< "${out}" && _pass "refuses to start without an artifact" || _fail "no artifact: rc=${rc} ${out}"
out="$(run -v "${WORK}/source:/run/artifact:ro" "${IMAGE}")"
rc=$?
[ "${rc}" -eq 1 ] && grep -q "looks like source code" <<< "${out}" && _pass "refuses an unbuilt source tree" || _fail "source tree: rc=${rc} ${out}"

echo "The bucket"
# mounted <label> <bucket> <directory> <prefix> [docker run args...]
mounted() {
    local label=$1 bucket=$2 dir=$3 prefix=$4 out rc=0
    shift 4
    out="$(run "${ART[@]}" "${STUB[@]}" "${KEY[@]}" "$@" "${IMAGE}" true)" || rc=$?
    [ "${rc}" -eq 0 ] && grep -q "^GCSFUSE /run/secrets/gcs_service_account .*--only-dir ${prefix} .* -o ro,allow_other ${bucket} ${dir}\$" <<< "${out}" \
        && _pass "${label}" || _fail "${label}: rc=${rc} ${out}"
}
mounted "current names" data /srv/data public -e GCS_MOUNT_BUCKET=data -e GCS_MOUNT_DIR=/srv/data -e GCS_MOUNT_PREFIX=public
mounted "earlier names" old /srv/old maps -e GCS_TILE_BUCKET=old -e TILE_MOUNT=/srv/old -e GCS_TILE_BUCKET_SUBDIR=maps
mounted "only the earlier bucket name: the defaults are unchanged" old /app/tiles tiles -e GCS_TILE_BUCKET=old
mounted "the current name wins over the earlier one" new /app/tiles tiles -e GCS_MOUNT_BUCKET=new -e GCS_TILE_BUCKET=old
out="$(run "${ART[@]}" "${STUB[@]}" -e GCS_MOUNT_BUCKET=data "${IMAGE}" true)"
rc=$?
[ "${rc}" -eq 1 ] && grep -q "credentials missing" <<< "${out}" && _pass "a bucket without a key stops the start" || _fail "no key: rc=${rc} ${out}"
out="$(run "${ART[@]}" "${STUB[@]}" "${KEY[@]}" -e NO_MOUNT=yes -e GCS_MOUNT_BUCKET=data "${IMAGE}" true)"
rc=$?
[ "${rc}" -eq 1 ] && grep -q "is not a mountpoint" <<< "${out}" && _pass "a mount that did not happen stops the start" || _fail "failed mount: rc=${rc} ${out}"
grep -q "gcsfuse version" <<< "$(run --entrypoint gcsfuse "${IMAGE}" --version)" && _pass "the real gcsfuse runs" || _fail "gcsfuse --version"

echo "Passed: ${PASS}  Failed: ${FAIL}"
[ "${FAIL}" -eq 0 ]
