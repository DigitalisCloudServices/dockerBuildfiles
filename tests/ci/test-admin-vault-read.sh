#!/usr/bin/env bash
# backup.sh reads its secrets from Vault or OpenBao over the KV v2 HTTP API with curl.
#
# Runs the script's own _vault_read and _require_secret against a real HTTP server that
# answers as KV v2 does: the request must be the documented one (GET /v1/<mount>/data/<path>
# with X-Vault-Token), the token must stay out of the process list, and a secret that is
# refused, absent, empty or unreachable must stop the backup.
#
# Runs on the host: needs bash, curl, jq and python3. No Docker. The run inside the admin
# image is tests/smoke/test-admin-backup-user.sh.
#
# Usage: ./tests/ci/test-admin-vault-read.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
BACKUP="${REPO_ROOT}/images/admin/scripts/backup.sh"

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_bad()  { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
_check() { local name="$1"; shift; if "$@"; then _pass "$name"; else _bad "$name"; fi; }

WORK="$(mktemp -d)"
SERVER_PID=""
trap '[[ -z "${SERVER_PID}" ]] || kill "${SERVER_PID}" 2>/dev/null; rm -rf "${WORK}"' EXIT
mkdir "${WORK}/bin"

cat > "${WORK}/server.py" <<'PY'
import http.server, json, sys
SECRETS = {
    "/v1/crypto/data/app/mariadb/innodb-key": {"keyfile": "1;aa\n2;bb"},
    "/v1/crypto/data/app/kek/master": {"value": "", "other": "x"},
}
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(sys.argv[2], "a") as log:
            log.write(self.path + "\n")
        if self.headers.get("X-Vault-Token") != "test-token":
            code, body = 403, {"errors": ["permission denied"]}
        elif self.path in SECRETS:
            code, body = 200, {"data": {"data": SECRETS[self.path], "metadata": {"version": 1}}}
        else:
            code, body = 404, {"errors": []}
        self.send_response(code)
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())
    def log_message(self, *args):
        pass
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w") as port:
    port.write(str(server.server_port))
server.serve_forever()
PY
python3 "${WORK}/server.py" "${WORK}/port" "${WORK}/requests" &
SERVER_PID=$!
disown "${SERVER_PID}"   # no "Terminated" line from the EXIT trap
for _ in $(seq 1 50); do [[ -s "${WORK}/port" ]] && break; sleep 0.1; done
[[ -s "${WORK}/port" ]] || { echo "FATAL: the test server did not start" >&2; exit 1; }

# curl on Linux refuses a --cacert path that does not exist, even for http.
: > "${WORK}/ca.crt"

# Record curl's arguments, then run the real one.
cat > "${WORK}/bin/curl" <<EOF2
#!/bin/sh
printf '%s\n' "\$*" >> "${WORK}/argv"
exec "$(command -v curl)" "\$@"
EOF2
chmod +x "${WORK}/bin/curl"

# The two functions as backup.sh defines them.
sed -n '/^_vault_read() {/,/^}/p; /^_require_secret() {/,/^}/p' "${BACKUP}" > "${WORK}/functions.sh"
[[ "$(grep -c '^}' "${WORK}/functions.sh")" == 2 ]] \
    || { echo "FATAL: _vault_read and _require_secret not found in backup.sh" >&2; exit 1; }

# Read one secret the way backup.sh does. Usage: _read <path> <field> [VAR=value...]
_read() {
    local path="$1" field="$2"
    shift 2
    env PATH="${WORK}/bin:${PATH}" VAULT_ADDR="http://127.0.0.1:$(cat "${WORK}/port")" \
        VAULT_CACERT="${WORK}/ca.crt" VAULT_TOKEN=test-token VAULT_MOUNT=crypto no_proxy='*' "$@" bash -c '
        set -euo pipefail
        _fail() { echo "FAILED: $*"; exit 1; }
        source "$1"
        _require_secret OUT "$2" "$3"
        printf "%s" "${OUT}"' _ "${WORK}/functions.sh" "$path" "$field"
}

echo "==============================="
echo "  Admin backup: secrets from Vault"
echo "==============================="

out="$(_read app/mariadb/innodb-key keyfile)"; rc=$?
_check "a secret is read whole, line breaks included" test "$rc" -eq 0 -a "$out" = $'1;aa\n2;bb'
_check "the request is KV v2's /v1/<mount>/data/<path>" \
    test "$(cat "${WORK}/requests")" = /v1/crypto/data/app/mariadb/innodb-key
_check "the token is not in curl's arguments" \
    test -s "${WORK}/argv" -a "$(grep -c test-token "${WORK}/argv")" -eq 0

# Usage: _refused <name> <expected message> <path> <field> [VAR=value...]
_refused() {
    local name="$1" expected="$2"
    shift 2
    out="$(_read "$@")"; rc=$?
    _check "$name" test "$rc" -ne 0 -a "$out" = "FAILED: ${expected}"
}
_refused "a refused token stops the backup" \
    "Vault secret not found at crypto/app/mariadb/innodb-key (field=keyfile)" \
    app/mariadb/innodb-key keyfile VAULT_TOKEN=wrong
_refused "an absent secret stops the backup" \
    "Vault secret not found at crypto/app/kek/hmac (field=value)" app/kek/hmac value
_refused "an empty field stops the backup" \
    "Vault secret is empty at crypto/app/kek/master (field=value)" app/kek/master value
_refused "an absent field stops the backup" \
    "Vault secret is empty at crypto/app/mariadb/innodb-key (field=value)" \
    app/mariadb/innodb-key value
_refused "an unreachable Vault stops the backup" \
    "Vault secret not found at crypto/app/kek/hmac (field=value)" \
    app/kek/hmac value VAULT_ADDR=http://127.0.0.1:1

echo
echo "Passed: ${PASS}  Failed: ${FAIL}"
[[ "${FAIL}" -eq 0 ]]
