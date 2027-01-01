#!/usr/bin/env bash
# _pass/_fail always return 0, so `check && _pass || _fail` is a safe if-then-else here.
# shellcheck disable=SC2015
# The fastapi image under the capabilities a hardened compose file leaves it: cap_drop ALL plus
# SETUID, SETGID and CHOWN, and no-new-privileges.
#
#   Image:    API_WRITABLE_DIRS' default exists owned by app, so a new volume starts owned by app.
#   Settings: with no command uvicorn serves UVICORN_APP as uid 10001, over TLS when
#             UVICORN_SSL_* name a key that only root can read.
#   Artifact: an encrypted bundle is verified and decrypted, and the application does not get the
#             key; one signed by another key stops the start.
#   Vault:    only what is asked for is fetched; a missing database password stops the start.
#   Volumes:  root-owned volumes, their contents and a walk cut short are handed to app; a
#             root-owned symlink is not followed; a volume already owned by app is not walked.
#   Faults:   a chown that fails (read-only mount), one that changes nothing (as GCSFuse) and
#             an entry root cannot reach each log a WARNING naming the directory, and the app
#             still starts.
#   TLS:      a root-only key is copied for app into /run/api-tls, also on a restart; a copy
#             that fails stops the start with FATAL.
#   Caps:     without SETUID or SETGID the loader names the missing capabilities and exits
#             non-zero; without KILL it warns that a stop is not clean; API_USER=root still runs
#             as root with no capabilities.
#
# An image built on top of this one can run the same test.
#
# Usage: IMAGE=<image> ./tests/ci/test-fastapi-image.sh

set -uo pipefail

API_IMAGE="${IMAGE:?set IMAGE to the image to test}"
WORK="$(mktemp -d)"
NAME="fastapi-test-$$"
VOLS=("${NAME}-storage" "${NAME}-cache" "${NAME}-cells" "${NAME}-frames" "${NAME}-fresh"
      "${NAME}-ro" "${NAME}-priv" "${NAME}-fuse" "${NAME}-certs" "${NAME}-tlsrun" "${NAME}-uvtls")
trap 'docker rm -fv "${NAME}" "${NAME}-vault" >/dev/null 2>&1; docker volume rm "${VOLS[@]}" >/dev/null 2>&1; docker network rm "${NAME}" >/dev/null 2>&1; rm -rf "${WORK}"' EXIT

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

DIRS="/app/storage /srv/cache /srv/cells /srv/frames"
HARD=(--cap-drop ALL --cap-add SETUID --cap-add SETGID --cap-add CHOWN --security-opt no-new-privileges:true)
MOUNTS=(-v "${NAME}-storage:/app/storage" -v "${NAME}-cache:/srv/cache"
        -v "${NAME}-cells:/srv/cells" -v "${NAME}-frames:/srv/frames")

mkdir -p "${WORK}/art/api"
touch "${WORK}/art/api/__init__.py"
tar czf "${WORK}/artifact.tar.gz" -C "${WORK}/art" api
chmod 644 "${WORK}/artifact.tar.gz"
printf '#!/bin/sh\nexit 0\n' > "${WORK}/chown"
chmod 755 "${WORK}/chown"

# Runs in place of uvicorn, as whatever user the loader dropped to.
# shellcheck disable=SC2016
PROBE='echo "UID $(id -u)"
for d in '"${DIRS}"'; do
    echo "OWN $d $(stat -c %u:%g "$d")"
    touch "$d/.probe" 2>/dev/null && rm -f "$d/.probe" && echo "W $d yes" || echo "W $d no"
    [ -e "$d/sub/old" ] || continue
    echo "OLDOWN $d $(stat -c %u "$d/sub/old")"
    { echo more >> "$d/sub/old"; } 2>/dev/null && echo "OLDW $d yes" || echo "OLDW $d no"
done
[ -L /app/storage/link ] && echo "LINK $(stat -c %u /app/storage/link) $(stat -c %u /etc/passwd)"
true'

# run [docker run args...] -- [command...]: the loader with the artifact, RETRY_BACKOFF=0.
run() { docker run --rm -e RETRY_BACKOFF=0 -e VAULT_SECRET_PATH_MARIADB= -e API_WRITABLE_DIRS="${DIRS}" -v "${WORK}/artifact.tar.gz:/run/artifact.tar.gz:ro" "$@" 2>&1; }
# seed <volume> <shell>: fills a volume as root, the way the root-era app left it.
seed() { docker run --rm --user 0 --entrypoint sh -v "$1:/seed" "${API_IMAGE}" -c "cd /seed && $2" >/dev/null; }
has() { grep -qF -- "$1" <<< "${out}"; }

echo "Image"
out="$(docker run --rm --entrypoint stat -v "${NAME}-fresh:/app/storage" "${API_IMAGE}" -c %u:%g /app/storage)"
[ "${out}" = "10001:10001" ] && _pass "a new named volume starts owned by app" || _fail "new volume: ${out}"

echo "Settings"
mkdir -p "${WORK}/site/shop" "${WORK}/tls"
cat > "${WORK}/site/shop/web.py" <<'PY'
import os
from fastapi import FastAPI

service = FastAPI()


@service.get("/")
def root():
    return {"uid": os.getuid(), "hash": os.environ.get("BUILD_GIT_HASH"), "key": "ARTIFACT_AES_KEY" in os.environ,
            "db": os.environ.get("DATABASE_URL"), "extra": os.environ.get("EXTRA")}
PY
echo '{"git_hash": "abc123"}' > "${WORK}/site/manifest.json"
tar czf "${WORK}/site.tar.gz" -C "${WORK}/site" .
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=localhost \
    -keyout "${WORK}/tls/key" -out "${WORK}/tls/cert" 2>/dev/null
chmod -R a+rX "${WORK}"
docker network create "${NAME}" >/dev/null
# serve <url> [docker run args...]: start the image's own command, print the answer of <url>.
serve() {
    local url=$1
    shift
    docker rm -f "${NAME}" >/dev/null 2>&1
    docker run -d --name "${NAME}" --network "${NAME}" --cap-drop ALL --cap-add SETUID --cap-add SETGID --cap-add CHOWN \
        --security-opt no-new-privileges:true -e RETRY_BACKOFF=0 -e VAULT_SECRET_PATH_MARIADB= \
        -e ARTIFACT_TYPE=shop -e UVICORN_APP=app.shop.web:service "$@" "${API_IMAGE}" uvicorn >/dev/null
    for _ in $(seq 30); do
        docker exec "${NAME}" curl -sk "${url}" 2>/dev/null && return
        [ "$(docker inspect --format '{{.State.Running}}' "${NAME}")" = true ] || break
        sleep 0.5
    done
    docker logs --tail 5 "${NAME}" 2>&1
}
out="$(serve http://127.0.0.1:8000/ -v "${WORK}/site.tar.gz:/run/artifact.tar.gz:ro")"
has '"uid":10001' && has '"hash":"abc123"' && has '"db":null' \
    && _pass "uvicorn serves UVICORN_APP on port 8000 as uid 10001, with the build's hash" || _fail "serve: ${out}"
out="$(serve http://127.0.0.1:9000/ -e UVICORN_PORT=9000 -v "${WORK}/site:/run/artifact:ro")"
has '"uid":10001' && _pass "UVICORN_PORT and a live directory (ARTIFACT_TYPE)" || _fail "development mode: ${out}"
seed "${NAME}-uvtls" "true"
docker run --rm --user 0 --entrypoint sh -v "${WORK}/tls:/in:ro" -v "${NAME}-uvtls:/certs" "${API_IMAGE}" \
    -c 'cp /in/key /in/cert /certs && chmod 600 /certs/key' >/dev/null
out="$(serve https://127.0.0.1:8000/ -v "${WORK}/site.tar.gz:/run/artifact.tar.gz:ro" -v "${NAME}-uvtls:/certs:ro" \
    -e UVICORN_SSL_KEYFILE=/certs/key -e UVICORN_SSL_CERTFILE=/certs/cert)"
has '"uid":10001' && _pass "TLS from UVICORN_SSL_KEYFILE, a key only root can read" || _fail "TLS: ${out}"

echo "Encrypted artifact"
for k in good other; do
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 -out "${WORK}/${k}.key" 2>/dev/null
    openssl pkey -in "${WORK}/${k}.key" -pubout -out "${WORK}/${k}.pub"
done
mkdir "${WORK}/bundle"
AES="$(openssl rand -base64 32)"
# Format v2, encrypted with the image's own cryptography package.
docker run --rm -i --user "$(id -u)" --entrypoint python3 -v "${WORK}:/w" "${API_IMAGE}" - "${AES}" <<'PY'
import base64, hashlib, json, os, sys
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
salt, nonce = os.urandom(32), os.urandom(12)
key = hashlib.pbkdf2_hmac("sha256", base64.b64decode(sys.argv[1]), salt, 600000, dklen=32)
payload = salt + nonce + AESGCM(key).encrypt(nonce, open("/w/site.tar.gz", "rb").read(), None)
open("/w/bundle/payload.enc", "wb").write(payload)
json.dump({"git_hash": "abc123", "payload_checksum": hashlib.sha256(payload).hexdigest(),
           "payload_sha384": hashlib.sha384(payload).hexdigest(), "encryption": {"format_version": 2}},
          open("/w/bundle/manifest.json", "w"))
PY
openssl dgst -sha384 -sign "${WORK}/good.key" -out "${WORK}/bundle/signature.ecdsa-p384.sig" "${WORK}/bundle/manifest.json"
tar czf "${WORK}/site.tar.gz.enc" -C "${WORK}/bundle" .
chmod a+r "${WORK}/site.tar.gz.enc"
ENC=(-v "${WORK}/site.tar.gz.enc:/run/artifact.tar.gz.enc:ro" -e ARTIFACT_AES_KEY="${AES}")
out="$(serve http://127.0.0.1:8000/ "${ENC[@]}" -e ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "${WORK}/good.pub")")"
has '"uid":10001' && has '"hash":"abc123"' && has '"key":false' \
    && _pass "verified, decrypted and served; the application does not see the key" || _fail "encrypted: ${out}"
out="$(run "${ENC[@]}" -e ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "${WORK}/other.pub")" "${API_IMAGE}" id -u)"
rc=$?
[ "${rc}" -eq 1 ] && has "the encrypted artifact was refused" && _pass "signed by another key: FATAL, even with a plain artifact beside it" \
    || _fail "wrong signature: rc=${rc} $(tail -2 <<< "${out}")"
out="$(docker run --rm -e RETRY_BACKOFF=0 "${API_IMAGE}" id -u 2>&1)"
rc=$?
[ "${rc}" -eq 1 ] && has "No artifact provided" && _pass "no artifact: FATAL" || _fail "no artifact: rc=${rc} ${out}"

echo "Vault"
cat > "${WORK}/vault.py" <<'PY'
import http.server, json
DATA = {"/v1/secrets/data/app/db": {"password": "pw"}, "/v1/config/data/app/extra": {"value": "more"}}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        known = self.path in DATA and self.headers["X-Vault-Token"] == "t"
        self.send_response(200 if known or self.path == "/v1/sys/health" else 404)
        self.end_headers()
        if known:
            self.wfile.write(json.dumps({"data": {"data": DATA[self.path]}}).encode())


http.server.HTTPServer(("", 8200), Handler).serve_forever()
PY
docker run -d --name "${NAME}-vault" --network "${NAME}" --entrypoint python3 -v "${WORK}/vault.py:/vault.py:ro" "${API_IMAGE}" /vault.py >/dev/null
VAULT=(-e VAULT_ADDR="http://${NAME}-vault:8200" -e VAULT_TOKEN=t -v "${WORK}/site.tar.gz:/run/artifact.tar.gz:ro")
out="$(serve http://127.0.0.1:8000/ "${VAULT[@]}")"
has '"db":null' && _pass "no path given: no credential is asked for" || _fail "Vault without paths: ${out}"
out="$(serve http://127.0.0.1:8000/ "${VAULT[@]}" -e VAULT_SECRET_PATH_MARIADB=app/db -e DATABASE_HOST=db -e DATABASE_PORT=3306 \
    -e API_VAULT_REQUIRED_SECRETS="EXTRA config app/extra value" -e API_VAULT_OPTIONAL_SECRETS="GONE config app/gone value")"
has '"db":"mysql+aiomysql://app:pw@db:3306/app"' && has '"extra":"more"' \
    && _pass "DATABASE_URL composed, a required extra fetched, a missing optional one tolerated" || _fail "Vault: ${out}"
for missing in VAULT_SECRET_PATH_MARIADB=app/gone "API_VAULT_REQUIRED_SECRETS=GONE config app/gone value" SMTP_AUTH_VAULT_PATH=app/gone; do
    out="$(serve http://127.0.0.1:8000/ "${VAULT[@]}" -e "${missing}")"
    has "Required credential(s) missing from Vault" && _pass "missing: ${missing%%=*} stops the start" || _fail "${missing%%=*}: ${out}"
done
docker rm -f "${NAME}" "${NAME}-vault" >/dev/null 2>&1

echo "Root-owned volumes under cap_drop ALL + SETUID, SETGID, CHOWN"
seed "${NAME}-storage" 'mkdir sub && echo old > sub/old && ln -s /etc/passwd link'
seed "${NAME}-cache" 'touch old'
# A walk cut short: the top level already belongs to app, its group and contents do not.
seed "${NAME}-cells" 'mkdir sub && echo old > sub/old && chown 10001:0 .'
seed "${NAME}-frames" 'touch old'
out="$(docker run --rm --entrypoint stat "${MOUNTS[@]}" "${API_IMAGE}" -c '%u:%g %n' ${DIRS})"
[ "$(grep -c '^0:0 ' <<< "${out}")" -eq 3 ] && grep -q '^10001:0 /srv/cells$' <<< "${out}" \
    && _pass "precondition: the seeded volumes are root-owned where mounted" || _fail "precondition: ${out}"
out="$(run "${HARD[@]}" "${MOUNTS[@]}" "${API_IMAGE}" sh -c "${PROBE}")"
rc=$?
[ "${rc}" -eq 0 ] && has "UID 10001" && _pass "the command runs as uid 10001" || _fail "rc=${rc} $(tail -3 <<< "${out}")"
for d in ${DIRS}; do
    has "Giving ${d} and its contents to app" && has "OWN ${d} 10001:10001" && has "W ${d} yes" \
        && _pass "${d} handed to app and writable by uid 10001" || _fail "${d}: $(grep -F " ${d}" <<< "${out}" | tr '\n' ' ')"
done
has "OLDOWN /app/storage 10001" && has "OLDW /app/storage yes" \
    && _pass "existing contents handed over and writable" || _fail "/app/storage contents: $(grep -F OLD <<< "${out}")"
has "OLDOWN /srv/cells 10001" && has "OLDW /srv/cells yes" \
    && _pass "a walk cut short (top level app:root) is finished at the next start" \
    || _fail "cells contents: $(grep -F OLD <<< "${out}")"
has "LINK 10001 0" && _pass "a root-owned symlink is handed over itself, its target (/etc/passwd) is not" \
    || _fail "symlink: $(grep LINK <<< "${out}")"
out="$(run "${HARD[@]}" "${MOUNTS[@]}" "${API_IMAGE}" sh -c "${PROBE}")"
rc=$?
[ "${rc}" -eq 0 ] && ! has "Giving" && ! grep WARNING <<< "${out}" | grep -qv "capability KILL" \
    && _pass "second start: volumes already owned by app are not walked again" || _fail "second start: rc=${rc} $(grep -E 'Giving|WARNING' <<< "${out}")"

echo "Faults: the app still starts and the WARNING names the directory"
seed "${NAME}-ro" 'touch old'
# Root without CAP_DAC_READ_SEARCH cannot enter a 0700 directory owned by app.
seed "${NAME}-priv" 'mkdir private && touch private/f && chown -R 10001:10001 private && chmod 700 private'
out="$(run "${HARD[@]}" -e API_WRITABLE_DIRS="/does-not-exist /app/storage /srv/frames" \
    -v "${NAME}-priv:/app/storage" -v "${NAME}-ro:/srv/frames:ro" "${API_IMAGE}" sh -c "${PROBE}")"
rc=$?
[ "${rc}" -eq 0 ] && has "UID 10001" && _pass "starts despite the failures below" || _fail "rc=${rc} $(tail -3 <<< "${out}")"
has "WARNING: cannot give /srv/frames to app (needs CAP_CHOWN; a FUSE or read-only mount must be mounted as uid 10001)" \
    && has "OWN /srv/frames 0:0" && _pass "read-only mount: chown fails, WARNING names it" \
    || _fail "read-only mount: $(grep -F rain-frames <<< "${out}" | tr '\n' ' ')"
has "WARNING: some entries under /app/storage could not be given to app" && has "OWN /app/storage 10001:10001" \
    && _pass "unreachable entry: WARNING names the volume, its top level is still handed over" \
    || _fail "unreachable entry: $(grep -F /app/storage <<< "${out}" | tr '\n' ' ')"
! has "does-not-exist" && _pass "a listed directory that does not exist is skipped" || _fail "missing directory: ${out}"
seed "${NAME}-fuse" 'mkdir sub && echo old > sub/old'
out="$(run "${HARD[@]}" -e API_WRITABLE_DIRS=/app/storage -v "${WORK}/chown:/usr/local/bin/chown:ro" \
    -v "${NAME}-fuse:/app/storage" "${API_IMAGE}" sh -c "${PROBE}")"
rc=$?
[ "${rc}" -eq 0 ] && has "WARNING: cannot give /app/storage to app" && ! has "Giving /app/storage" \
    && has "OLDOWN /app/storage 0" && _pass "chown that changes nothing (as GCSFuse): WARNING, the volume is not walked" \
    || _fail "no-op chown: rc=${rc} $(grep -E 'WARNING|Giving|OLD' <<< "${out}" | tr '\n' ' ')"

echo "TLS key readable only by root, named in the command"
seed "${NAME}-certs" 'mkdir api && echo key > api/server.key && chmod 600 api/server.key &&
    echo key > api/other.key && chown 999:999 api/other.key && chmod 600 api/other.key'
TLS=(-v "${NAME}-certs:/certs:ro")
# shellcheck disable=SC2016
KEYCHECK=(sh -c 'head -c 1 "$2" >/dev/null && echo "KEY $2"' sh --ssl-keyfile)
docker create --name "${NAME}" -e RETRY_BACKOFF=0 -v "${WORK}/artifact.tar.gz:/run/artifact.tar.gz:ro" \
    "${HARD[@]}" "${TLS[@]}" "${API_IMAGE}" "${KEYCHECK[@]}" /certs/api/server.key >/dev/null
out="$(docker start -a "${NAME}" 2>&1)"
has "KEY /run/api-tls/4-server.key" && _pass "app reads its private copy of the key" || _fail "key copy: $(tail -3 <<< "${out}")"
out="$(docker start -a "${NAME}" 2>&1)"
has "KEY /run/api-tls/4-server.key" && _pass "a restart (/run/api-tls already there) copies it again" \
    || _fail "key copy on restart: $(tail -3 <<< "${out}")"
docker rm -fv "${NAME}" >/dev/null 2>&1
# copy_refused <label> <key> [docker run args...]: the copy fails, so the start stops.
copy_refused() {
    local label=$1 key=$2 rc=0
    shift 2
    out="$(run --cap-drop ALL --cap-add SETUID --cap-add SETGID --security-opt no-new-privileges:true \
        "${TLS[@]}" "$@" "${API_IMAGE}" "${KEYCHECK[@]}" "${key}")" || rc=$?
    [ "${rc}" -ne 0 ] && has "FATAL [artifact-loader]: cannot give app a private copy of ${key} (error above)" \
        && ! has "KEY " && _pass "${label}" || _fail "${label}: rc=${rc} $(tail -2 <<< "${out}")"
}
copy_refused "no CHOWN: /run/api-tls cannot be made, FATAL" /certs/api/server.key
seed "${NAME}-tlsrun" 'chown 0:10001 . && chmod 750 .'
copy_refused "no CHOWN, /run/api-tls already there: the copy cannot be given to app, FATAL" \
    /certs/api/server.key -v "${NAME}-tlsrun:/run/api-tls"
copy_refused "a key root cannot read (owned by uid 999): FATAL" /certs/api/other.key --cap-add CHOWN

echo "Capabilities"
# refused <label> <missing> [docker run args...]
refused() {
    local label=$1 missing=$2 rc=0
    shift 2
    out="$(run --cap-drop ALL --security-opt no-new-privileges:true "$@" "${API_IMAGE}" id -u)" || rc=$?
    [ "${rc}" -ne 0 ] && has "FATAL [artifact-loader]: cannot drop privileges to app: the container lacks capabilities ${missing}; run it with cap_add: [SETUID, SETGID, CHOWN, KILL]." \
        && _pass "${label}" || _fail "${label}: rc=${rc} $(tail -2 <<< "${out}")"
}
refused "cap_drop ALL alone: names SETUID SETGID CHOWN, exits non-zero" "SETUID SETGID CHOWN"
refused "without SETUID: names SETUID only" "SETUID" --cap-add SETGID --cap-add CHOWN
refused "without SETGID: names SETGID only" "SETGID" --cap-add SETUID --cap-add CHOWN
out="$(run "${HARD[@]}" "${API_IMAGE}" true)"
has "WARNING: the container lacks capability KILL, so tini cannot pass SIGTERM on to app" \
    && _pass "without KILL: WARNING that a stop is not clean" || _fail "no KILL warning: $(tail -2 <<< "${out}")"
out="$(run "${HARD[@]}" --cap-add KILL "${API_IMAGE}" true)"
! has "capability KILL" && _pass "with KILL: no warning" || _fail "KILL warning with KILL added"
out="$(run --cap-drop ALL --security-opt no-new-privileges:true -e API_USER=root "${API_IMAGE}" id -u)"
rc=$?
[ "${rc}" -eq 0 ] && [ "$(tail -1 <<< "${out}")" = 0 ] && ! has FATAL && ! has Giving \
    && _pass "API_USER=root: stays root, needs no capabilities" || _fail "API_USER=root: rc=${rc} $(tail -2 <<< "${out}")"

echo "Passed: ${PASS}  Failed: ${FAIL}"
[ "${FAIL}" -eq 0 ]
