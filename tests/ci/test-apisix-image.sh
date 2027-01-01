#!/usr/bin/env bash
# _pass/_fail always return 0, so `check && _pass || _fail` is a safe if-then-else here.
# shellcheck disable=SC2015
# the APISIX image (images/apisix) run the way a deployment runs it:
# cap_drop ALL plus NET_BIND_SERVICE, config.yaml (with the coraza-filter wasm block) and
# apisix.yaml.tpl mounted read-only, secrets from Vault through APISIX_VAULT_ENV, certificates
# under /certs, APISIX_WAF_WORDPRESS=false. One nginx stub plays Vault (vault:8200) and an
# upstream that requires the gateway's client certificate (api:8443), as api, web and
# phpmyadmin-tls do.
#
#   Image:   no setuid/setgid files, every process non-root, OpenSSL >= 3.5.
#   Secrets: a missing secret, a malformed APISIX_VAULT_ENV entry and an unreadable
#            certificate are refused with FATAL; Vault values reach APISIX's ${{VAR}}, which
#            survive the rendering of apisix.yaml.tpl.
#   TLS:     listener TLS 1.3 only, X25519MLKEM768, SecP384r1MLKEM1024 and X25519 negotiated,
#            any other group and TLS 1.2 refused; upstream mTLS with /certs/apisix/client.*.
#   Health:  tcp active plus passive checks on the mTLS upstream load; passive marks a node
#            answering 503 unhealthy and the tcp check brings it back.
#   WAF:     injected into the rendered apisix.yaml and blocking (SQL injection in the query
#            and in a JSON body); site files under conf/waf/site load in their place in the
#            rule order; a site file that does not compile, or cannot be read, stops the start.
#   Logs:    a logger plugin's default record holds no credential header, cookie or query string
#            (the carried upstream patch), and a log_format still replaces the record.
#   DNS:     discovery: dns honours apisix.dns_resolver_valid (the carried upstream patch), so
#            a name re-pointed in Docker's DNS (TTL 600 s) is followed within seconds, as a
#            blue/green switch needs.
#
# Usage: APISIX_IMAGE=<image> ./tests/ci/test-apisix-image.sh  (CI sets IMAGE)

set -uo pipefail

APISIX_IMAGE="${APISIX_IMAGE:-${IMAGE:-build/apisix:latest}}"
STUB_IMAGE="${STUB_IMAGE:-nginx:stable-alpine}"
WORK="$(mktemp -d)"
NAME="apisix-image-test-$$"
NET="${NAME}-net"
trap 'docker rm -fv "${NAME}" "${NAME}-site" "${NAME}-dns" "${NAME}-blue" "${NAME}-green" "${NAME}-stub" >/dev/null 2>&1; docker network rm "${NET}" >/dev/null 2>&1; rm -rf "${WORK}"' EXIT

PASS=0
FAIL=0
_pass() { echo "  [PASS] $1"; PASS=$((PASS+1)); }
_fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

C="${WORK}/certs"
mkdir -p "${C}/ca" "${C}/apisix" "${C}/stub"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=test-ca \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign \
    -keyout "${WORK}/ca.key" -out "${C}/ca/ca.crt" >/dev/null 2>&1
# cert <dir/name> <cn> <subjectAltName>: an EC P-256 certificate from the test CA.
cert() {
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$2" \
        -keyout "${C}/$1.key" -out "${WORK}/csr" >/dev/null 2>&1
    printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth\n' "$3" > "${WORK}/ext"
    openssl x509 -req -in "${WORK}/csr" -CA "${C}/ca/ca.crt" -CAkey "${WORK}/ca.key" \
        -CAserial "${WORK}/ca.srl" -CAcreateserial -days 1 -extfile "${WORK}/ext" \
        -out "${C}/$1.crt" >/dev/null 2>&1
}
cert apisix/server apisix DNS:apisix,DNS:localhost,IP:127.0.0.1
cert apisix/client apisix-client DNS:apisix-client
cert stub/server stub DNS:api,DNS:vault
chmod -R a+rX "${C}"  # the keys are read by uid 636 in the container

cat > "${WORK}/stub.conf" <<'EOF'
worker_processes 1;
events { worker_connections 64; }
http {
    access_log off;
    ssl_protocols TLSv1.3;
    ssl_certificate /certs/stub/server.crt;
    ssl_certificate_key /certs/stub/server.key;
    server {
        listen 8200 ssl;
        location = /v1/sys/health { return 200 '{}'; }
        location = /v1/secrets/data/app/kong/basic-auth {
            if ($http_x_vault_token != "test-token") { return 403; }
            return 200 '{"data":{"data":{"password":"vault-gate-pw"}}}';
        }
        location = /v1/config/data/app/jwt {
            if ($http_x_vault_token != "test-token") { return 403; }
            return 200 '{"data":{"data":{"public_key":"-----BEGIN PUBLIC KEY-----\\nTEST\\n-----END PUBLIC KEY-----"}}}';
        }
        location / { return 404; }
    }
    server {
        listen 8443 ssl;
        ssl_client_certificate /certs/ca/ca.crt;
        ssl_verify_client on;
        location = /api/fail { return 503; }
        location / {
            add_header Set-Cookie "s=leak-setcookie" always;
            add_header X-Upstream-Client $ssl_client_verify always;
            add_header X-Upstream-Client-DN $ssl_client_s_dn always;
            add_header X-Upstream-Group $ssl_curve always;
            return 200 "$request_uri\n";
        }
    }
}
EOF

cat > "${WORK}/config.yaml" <<'EOF'
apisix:
  enable_admin: false
  enable_server_tokens: false
  enable_control: true                    # test only: the health-check state is read from it
  control: {ip: 127.0.0.1, port: 9090}
  status: {ip: 127.0.0.1, port: 7085}     # the image HEALTHCHECK
  ssl:
    enable: true
    listen: [{port: 9443}]
    ssl_protocols: TLSv1.3
    ssl_trusted_certificate: /certs/ca/ca.crt
    fallback_sni: apisix                  # Traefik dials 127.0.0.1 and sends no SNI
deployment:
  role: data_plane
  role_data_plane: {config_provider: yaml}
nginx_config:
  worker_processes: 1
  error_log_level: error
  http_server_configuration_snippet: |
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519;
wasm:                                     # as images/apisix/config-waf.yaml
  plugins:
    - name: coraza-filter
      priority: 7999
      file: /usr/local/apisix/wasm/coraza-proxy-wasm.wasm
      http_request_phase: access
EOF

# Rendered by the entrypoint (envsubst of ${APISIX_*}), which appends the WAF global rule.
cat > "${WORK}/apisix.yaml.tpl" <<'EOF'
ssls:
  - {id: listener, snis: [apisix, localhost],
     cert: "${{APISIX_SERVER_CERT_PEM}}", key: "${{APISIX_SERVER_KEY_PEM}}"}
  - {id: gateway-client, type: client,
     cert: "${{APISIX_CLIENT_CERT_PEM}}", key: "${{APISIX_CLIENT_KEY_PEM}}"}
consumers:
  - username: gate_access
    plugins:
      basic-auth: {username: site, password: "${{APISIX_BASIC_AUTH_PASSWORD}}"}
upstreams:
  # Active checks cannot present the client certificate, so the active check is a TCP
  # connect and the passive check judges the proxied answers.
  - id: api
    type: roundrobin
    scheme: https
    pass_host: node
    nodes: {"api:8443": 1}
    tls: {client_cert_id: gateway-client, verify: true}
    checks:
      active: {type: tcp, timeout: 2, healthy: {interval: 5, successes: 3},
               unhealthy: {interval: 2, tcp_failures: 2, timeouts: 2}}
      passive: {type: https, healthy: {http_statuses: [200], successes: 3},
                unhealthy: {http_statuses: [503], http_failures: 2, tcp_failures: 2, timeouts: 2}}
  - {id: no-client-cert, type: roundrobin, scheme: https, pass_host: node,
     nodes: {"api:8443": 1}, tls: {verify: true}}
  - {id: wrong-name, type: roundrobin, scheme: https, pass_host: node,
     nodes: {"wrongname:8443": 1}, tls: {client_cert_id: gateway-client, verify: true}}
routes:
  - {id: api, uri: /api/*, upstream_id: api}
  - {id: logged, uri: /api/logged, upstream_id: api, plugins: {file-logger: {path: /dev/stdout}}}
  - {id: logged-format, uri: /api/format, upstream_id: api,
     plugins: {file-logger: {path: /dev/stdout, log_format: {only: "$status"}}}}
  - {id: gated, uri: /gated, upstream_id: api, plugins: {basic-auth: {}}}
  - {id: no-client-cert, uri: /nocert, upstream_id: no-client-cert}
  - {id: wrong-name, uri: /wrongname, upstream_id: wrong-name}
#END
EOF

docker network create "${NET}" >/dev/null
docker run -d --name "${NAME}-stub" --network "${NET}" --network-alias api --network-alias vault \
    --network-alias wrongname -v "${C}:/certs:ro" -v "${WORK}/stub.conf:/etc/nginx/nginx.conf:ro" \
    "${STUB_IMAGE}" >/dev/null

VAULT_ENV="APISIX_BASIC_AUTH_PASSWORD=secrets/app/kong/basic-auth#password APISIX_JWT_API_PUBLIC_KEY=config/app/jwt#public_key"
RUN=(--network "${NET}" --cap-drop ALL --cap-add NET_BIND_SERVICE --security-opt no-new-privileges:true
     -v "${C}:/certs:ro" -e VAULT_ADDR=https://vault:8200 -e VAULT_CACERT=/certs/ca/ca.crt
     -e VAULT_TOKEN=test-token)

echo "Image"
[ "$(docker run --rm --user 0 --entrypoint sh "${APISIX_IMAGE}" -c 'find / -xdev -perm /6000 -type f | wc -l')" -eq 0 ] \
    && _pass "no setuid/setgid files" || _fail "setuid/setgid files present"

echo "Secrets (APISIX_VAULT_ENV)"
# refused <label> <expected FATAL text> [docker run args...]
refused() {
    local label=$1 want=$2 out rc=0
    shift 2
    out="$(docker run --rm "${RUN[@]}" "$@" "${APISIX_IMAGE}" 2>&1)" || rc=$?
    [ "${rc}" -ne 0 ] && grep -qF "FATAL: ${want}" <<< "${out}" \
        && _pass "${label}" || _fail "${label}: rc=${rc} $(tail -2 <<< "${out}")"
}
refused "image default refuses to start without its secrets" \
    "required secrets missing: APISIX_BASIC_AUTH_PASSWORD (Vault secrets/app/kong/basic-auth#password)" -e VAULT_ADDR=
refused "secret missing in Vault refused" \
    "required secrets missing: APISIX_PMA_ADMIN_PASSWORD (Vault secrets/app/kong/pma-admin#password)" \
    -e APISIX_VAULT_ENV="${VAULT_ENV} APISIX_PMA_ADMIN_PASSWORD=secrets/app/kong/pma-admin#password"
refused "entry without a variable name refused" \
    "APISIX_VAULT_ENV entry '1X=secrets/a#b' does not start with a variable name" -e APISIX_VAULT_ENV=1X=secrets/a#b
refused "entry without #field refused" \
    "APISIX_VAULT_ENV entry 'X=secrets/a' is not ENVVAR=mount/path#field" -e APISIX_VAULT_ENV=X=secrets/a
refused "unreadable certificate refused" "/etc/shadow is not readable by uid 636" \
    -e APISIX_VAULT_ENV= -e APISIX_SERVER_KEY_FILE=/etc/shadow
# The entrypoint execs any other command after it has loaded the environment.
env_out="$(docker run --rm "${RUN[@]}" -e APISIX_VAULT_ENV="${VAULT_ENV}" "${APISIX_IMAGE}" env 2>/dev/null)"
grep -qx 'APISIX_BASIC_AUTH_PASSWORD=vault-gate-pw' <<< "${env_out}" \
    && ! grep -q '^APISIX_BASIC_AUTH_PASSWORD_PEM=' <<< "${env_out}" \
    && _pass "Vault value loaded from APISIX_VAULT_ENV (token sent, single line: no _PEM)" \
    || _fail "basic-auth password not loaded from the Vault stub"
grep -qxF 'APISIX_JWT_API_PUBLIC_KEY_PEM=-----BEGIN PUBLIC KEY-----\nTEST\n-----END PUBLIC KEY-----\n' <<< "${env_out}" \
    && _pass "multi-line Vault value also exported \\n-escaped as _PEM" || _fail "no escaped JWT key _PEM"
[ "$(grep -cE '^APISIX_(UPSTREAM_CA|SERVER_CERT|SERVER_KEY|CLIENT_CERT|CLIENT_KEY)_PEM=-----BEGIN' <<< "${env_out}")" -eq 5 ] \
    && _pass "certificates under /certs exported as _PEM" || _fail "certificate _PEM variables missing"
[ "$(docker run --rm -e APISIX_VAULT_ENV= "${APISIX_IMAGE}" env 2>/dev/null | grep -c '_PEM=')" -eq 0 ] \
    && _pass "no /certs: no certificate variables" || _fail "certificate variables without /certs"

echo "Gateway (config.yaml and apisix.yaml.tpl read-only)"
GW=("${RUN[@]}" -e APISIX_VAULT_ENV="${VAULT_ENV}" -e APISIX_WAF_WORDPRESS=false
    -v "${WORK}/config.yaml:/usr/local/apisix/conf/config.yaml:ro"
    -v "${WORK}/apisix.yaml.tpl:/usr/local/apisix/conf/apisix.yaml.tpl:ro")
docker run -d --name "${NAME}" "${GW[@]}" "${APISIX_IMAGE}" >/dev/null
ax() { docker exec "${NAME}" "$@"; }
for _ in $(seq 30); do ax curl -fsS -o /dev/null http://127.0.0.1:7085/status 2>/dev/null && break; sleep 1; done
ax curl -fsS -o /dev/null http://127.0.0.1:7085/status 2>/dev/null \
    && _pass "starts under cap_drop ALL + NET_BIND_SERVICE (HEALTHCHECK status API up)" \
    || _fail "did not start: $(docker logs "${NAME}" 2>&1 | tail -3)"
uids="$(ax sh -c 'cat /proc/[0-9]*/status 2>/dev/null' | awk '/^Uid:/ {print $2}' | sort -u | tr '\n' ' ')"
[ "${uids}" = "636 " ] && _pass "every process runs as uid 636 (apisix)" || _fail "process uids: ${uids}"
caps="$(ax awk '/^CapEff:/ {print $2}' /proc/1/status)"
[ "${caps}" = "0000000000000000" ] && _pass "no effective capabilities" || _fail "CapEff ${caps}"
ossl="$(ax /usr/local/openresty/bin/openresty -V 2>&1 | sed -n 's/.*built with OpenSSL \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p')"
IFS=. read -r maj min _ <<< "${ossl}"
(( maj > 3 || (maj == 3 && min >= 5) )) && _pass "OpenResty built with OpenSSL ${ossl} (>= 3.5)" \
    || _fail "OpenSSL '${ossl}' is older than 3.5"
logs="$(docker logs "${NAME}" 2>&1)"
grep -q 'failed to check' <<< "${logs}" \
    && _fail "apisix.yaml schema errors: $(grep 'failed to check' <<< "${logs}" | head -2)" \
    || _pass "apisix.yaml (tcp active + passive checks) loads without schema errors"

echo "Listener TLS (the image's own OpenSSL 3.5 client, no SNI as Traefik)"
hs() {
    ax sh -c '/usr/local/openresty/openssl3/bin/openssl s_client -connect 127.0.0.1:9443 \
        -CAfile /certs/ca/ca.crt -verify_return_error -verify_ip 127.0.0.1 "$@" </dev/null 2>&1' sh "$@"
}
# OpenSSL prints a hybrid (ML-KEM) group as "Negotiated TLS1.3 group", a classical one as "Peer Temp Key".
for g in X25519MLKEM768 SecP384r1MLKEM1024 X25519; do
    out="$(hs -groups "${g}")"
    grep -qE "^(Negotiated TLS1.3 group: ${g}|Peer Temp Key: ${g},)" <<< "${out}" \
        && grep -q '^New, TLSv1.3,' <<< "${out}" && grep -q 'Verify return code: 0 (ok)' <<< "${out}" \
        && _pass "${g} negotiated over TLS 1.3" || _fail "${g}: $(grep -E 'group|Temp Key|alert' <<< "${out}" | head -2)"
done
out="$(hs -groups prime256v1)"
grep -q 'alert handshake failure' <<< "${out}" && _pass "prime256v1 refused (not in the group list)" \
    || _fail "prime256v1: $(grep -E 'group|Cipher is' <<< "${out}" | head -2)"
out="$(hs -tls1_2)"
grep -q 'alert protocol version' <<< "${out}" && _pass "TLS 1.2 refused" \
    || _fail "TLS 1.2: $(grep -E 'Protocol|Cipher is' <<< "${out}" | head -2)"

echo "Upstream mTLS (client /certs/apisix/client.*, CA /certs/ca/ca.crt)"
code() { ax curl -s -o /dev/null -w '%{http_code}' --cacert /certs/ca/ca.crt "https://127.0.0.1:9443$1" "${@:2}"; }
hdr="$(ax curl -s -D - -o /dev/null --cacert /certs/ca/ca.crt https://127.0.0.1:9443/api/hello | tr -d '\r')"
grep -q '^HTTP/[0-9.]* 200' <<< "${hdr}" && grep -qix 'X-Upstream-Client: SUCCESS' <<< "${hdr}" \
    && grep -qix 'X-Upstream-Client-DN: CN=apisix-client' <<< "${hdr}" \
    && _pass "upstream verified the gateway client certificate ($(grep -i '^X-Upstream-Group:' <<< "${hdr}"))" \
    || _fail "mTLS: $(head -1 <<< "${hdr}") $(grep -i '^X-Upstream' <<< "${hdr}" | tr '\n' ' ')"
[ "$(code /nocert)" = 400 ] && _pass "upstream without client_cert_id refused by the stub (400)" \
    || _fail "/nocert: $(code /nocert)"
[ "$(code /wrongname)" = 502 ] && _pass "upstream name outside its certificate refused (502, verify on)" \
    || _fail "/wrongname: $(code /wrongname)"
[ "$(code /gated -u site:vault-gate-pw)" = 200 ] && [ "$(code /gated -u site:wrong)" = 401 ] \
    && _pass "basic-auth uses the Vault password through \${{APISIX_BASIC_AUTH_PASSWORD}}" \
    || _fail "basic-auth: $(code /gated -u site:vault-gate-pw)/$(code /gated -u site:wrong)"

echo "WAF (Coraza + CRS, injected into the rendered apisix.yaml)"
grep -q '^\[apisix\] WAF: Coraza + OWASP CRS, mode=On paranoia=1 inbound_threshold=5 wordpress=false .* site=none$' <<< "${logs}" \
    && _pass "WAF on by default (On, PL1, threshold 5; wordpress=false as set; no site files)" \
    || _fail "WAF line: $(grep -E '\[apisix\] (WAF|WARNING)' <<< "${logs}" | head -2)"
rendered="$(ax cat /usr/local/apisix/conf/apisix.yaml)"
grep -qF 'password: "${{APISIX_BASIC_AUTH_PASSWORD}}"' <<< "${rendered}" \
    && grep -qF 'cert: "${{APISIX_SERVER_CERT_PEM}}"' <<< "${rendered}" \
    && grep -q '^global_rules: \[{"id":"apisix-waf"' <<< "${rendered}" && [ "$(tail -n 1 <<< "${rendered}")" = "#END" ] \
    && _pass "apisix.yaml.tpl rendered: \${{VAR}} refs untouched, WAF global rule added before #END" \
    || _fail "rendered apisix.yaml: $(grep -n 'APISIX_\|global_rules' <<< "${rendered}" | cut -c1-120 | head -4)"
SQLI="id=1%27%20OR%20%271%27%3D%271"
[ "$(code "/api/x?${SQLI}")" = 403 ] && _pass "SQL injection in the query blocked (403)" \
    || _fail "query SQLi: $(code "/api/x?${SQLI}")"
json=(-X POST -H 'Content-Type: application/json')
[ "$(code /api/x "${json[@]}" --data "{\"id\": \"1' OR '1'='1' --\"}")" = 403 ] \
    && _pass "SQL injection in a JSON body blocked (403)" \
    || _fail "JSON SQLi: $(code /api/x "${json[@]}" --data "{\"id\": \"1' OR '1'='1' --\"}")"
[ "$(code /api/x "${json[@]}" --data '{"id": 42}')" = 200 ] && _pass "benign JSON body passes (200)" \
    || _fail "benign JSON: $(code /api/x "${json[@]}" --data '{"id": 42}')"

echo "Logger plugins (default record)"
probe_auth='Authorization: Bearer leak-auth' # gitleaks:allow (dummy value)
ax curl -s -o /dev/null --cacert /certs/ca/ca.crt -A probe-agent -H "$probe_auth" \
    -H 'Cookie: s=leak-cookie' -H 'X-Api-Key: leak-key' 'https://127.0.0.1:9443/api/logged?jwt=leak-query'
ax curl -s -o /dev/null --cacert /certs/ca/ca.crt https://127.0.0.1:9443/api/format
sleep 1
record="$(docker logs "${NAME}" 2>/dev/null | grep '^{.*"route_id":"logged"')"
jq -e '.request.uri == "/api/logged" and (.request.url | endswith("/api/logged")) and .request.method == "GET"
       and .request.headers["user-agent"] == "probe-agent" and .response.status == 200
       and (.client_ip | length > 0)' <<< "${record}" >/dev/null 2>&1 \
    && _pass "the record keeps path, method, status, client address and user agent" || _fail "record: ${record:0:300}"
[ -n "${record}" ] && ! grep -q 'leak-' <<< "${record}" \
    && _pass "no Authorization, Cookie, API key, query string or Set-Cookie in the record" \
    || _fail "record leaks: $(grep -o 'leak-[a-z]*' <<< "${record}" | sort -u | tr '\n' ' ')"
docker logs "${NAME}" 2>/dev/null | grep '"route_id":"logged-format"' | jq -e '.only == 200 or .only == "200"' >/dev/null 2>&1 \
    && _pass "log_format still replaces the default record" || _fail "log_format ignored"

echo "Health checks on the mTLS upstream (tcp active + passive)"
hc() { ax sh -c 'curl -s http://127.0.0.1:9090/v1/healthcheck/upstreams/api | jq -r ".nodes[0].status"' 2>/dev/null; }
wait_hc() { for _ in $(seq "$2"); do [ "$(hc)" = "$1" ] && return 0; sleep 1; done; return 1; }
wait_hc healthy 15 && _pass "tcp active check keeps the mTLS upstream healthy" || _fail "status: $(hc)"
ax sh -c 'for i in 1 2 3; do curl -s -o /dev/null --cacert /certs/ca/ca.crt https://127.0.0.1:9443/api/fail; done'
# mostly_unhealthy: still unhealthy (not balanced to), the tcp check has begun counting successes.
case "$(hc)" in
    unhealthy|mostly_unhealthy) _pass "passive check marks the node unhealthy after 503s" ;;
    *) _fail "after 503s: $(hc)" ;;
esac
wait_hc healthy 15 && _pass "tcp active check brings the node back" || _fail "no recovery: $(hc)"
docker rm -fv "${NAME}" >/dev/null 2>&1

echo "WAF site overrides (conf/waf/site/before.conf and after.conf)"
mkdir -p "${WORK}/site"
# The last line is a comment without a newline: run into the next line, it would swallow the
# CRS Include.
printf '%s\n%s\n%s' '# test site: SQL injection allowed under /site-allow' \
    'SecRule REQUEST_URI "@beginsWith /site-allow" "id:1100,phase:1,pass,nolog,ctl:ruleRemoveByTag=attack-sqli"' \
    '# end' > "${WORK}/site/before.conf"
# Removing by tag only reaches rules defined before it, so this needs the CRS rules loaded.
printf 'SecRuleRemoveByTag attack-xss\n' > "${WORK}/site/after.conf"
chmod a+r "${WORK}/site/"*.conf
docker run -d --name "${NAME}-site" "${GW[@]}" -v "${WORK}/site:/usr/local/apisix/conf/waf/site:ro" \
    "${APISIX_IMAGE}" >/dev/null
for _ in $(seq 30); do
    docker exec "${NAME}-site" curl -fsS -o /dev/null http://127.0.0.1:7085/status 2>/dev/null && break
    sleep 1
done
plain() { docker exec "${NAME}-site" curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:9080$1"; }
XSS="q=%3Cscript%3Ealert(1)%3C/script%3E"
site_logs="$(docker logs "${NAME}-site" 2>&1)"
grep -q '^\[apisix\] WAF: .* site=before.conf,after.conf$' <<< "${site_logs}" \
    && _pass "WAF line names the site files loaded" \
    || _fail "site WAF line: $(grep -E 'WAF|FATAL' <<< "${site_logs}" | head -2)"
[ "$(plain "/x?${SQLI}")" = 403 ] && _pass "CRS still loaded after a before.conf without a final newline (SQLi 403)" \
    || _fail "SQLi /x: $(plain "/x?${SQLI}")"
[ "$(plain "/site-allow?${SQLI}")" = 404 ] \
    && _pass "before.conf ctl rule applies (SQLi under /site-allow reaches routing: 404)" \
    || _fail "SQLi /site-allow: $(plain "/site-allow?${SQLI}")"
[ "$(plain "/x?${XSS}")" = 404 ] && _pass "after.conf SecRuleRemoveByTag applies to the CRS rules (XSS 404)" \
    || _fail "XSS /x: $(plain "/x?${XSS}")"
docker rm -fv "${NAME}-site" >/dev/null 2>&1

WAF_ONLY=(-e APISIX_VAULT_ENV= -v "${WORK}/config.yaml:/usr/local/apisix/conf/config.yaml:ro")
printf 'SecRule ARGS "@rx (" "id:1101,phase:2,deny"\n' > "${WORK}/bad.conf"
chmod a+r "${WORK}/bad.conf"
rc=0
out="$(docker run --rm "${RUN[@]}" "${WAF_ONLY[@]}" \
    -v "${WORK}/bad.conf:/usr/local/apisix/conf/waf/site/after.conf:ro" "${APISIX_IMAGE}" 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] && grep -q 'Failed to parse directives: .*error parsing regexp: missing closing )' <<< "${out}" \
    && grep -qF 'FATAL: the WAF directives do not compile in Coraza (error above; site files: after.conf)' <<< "${out}" \
    && _pass "a site file that does not compile stops the start, with Coraza's error" \
    || _fail "bad site file: rc=${rc} $(grep -E 'FATAL|Failed to parse|WAF' <<< "${out}" | cut -c1-160 | head -2)"
chmod 000 "${WORK}/bad.conf"
refused "unreadable site file refused" "/usr/local/apisix/conf/waf/site/before.conf is not a file readable by uid 636" \
    "${WAF_ONLY[@]}" -v "${WORK}/bad.conf:/usr/local/apisix/conf/waf/site/before.conf:ro"

echo "DNS discovery follows a re-pointed name (apisix.dns_resolver_valid: 10)"
cat > "${WORK}/colour.conf" <<'EOF'
worker_processes 1;
events { worker_connections 64; }
http {
    access_log off;
    server { listen 8080; location / { return 200 "$hostname"; } }
}
EOF
cat > "${WORK}/config-dns.yaml" <<'EOF'
apisix:
  enable_admin: false
  status: {ip: 127.0.0.1, port: 7085}
  dns_resolver_valid: 10                  # seconds; Docker's embedded DNS answers with TTL 600
deployment:
  role: data_plane
  role_data_plane: {config_provider: yaml}
discovery:
  dns:
    servers: ["127.0.0.11:53"]            # Docker's embedded DNS
nginx_config:
  worker_processes: 1
  error_log_level: error
EOF
cat > "${WORK}/apisix-dns.yaml" <<'EOF'
routes:
  - id: colour
    uri: /colour
    upstream: {type: roundrobin, discovery_type: dns, service_name: "colour:8080",
               timeout: {connect: 1, send: 2, read: 2}}
#END
EOF
docker run -d --name "${NAME}-blue" --network "${NET}" --network-alias colour --hostname blue \
    -v "${WORK}/colour.conf:/etc/nginx/nginx.conf:ro" "${STUB_IMAGE}" >/dev/null
docker run -d --name "${NAME}-green" --network "${NET}" --hostname green \
    -v "${WORK}/colour.conf:/etc/nginx/nginx.conf:ro" "${STUB_IMAGE}" >/dev/null
docker run -d --name "${NAME}-dns" "${RUN[@]}" -e APISIX_VAULT_ENV= \
    -v "${WORK}/config-dns.yaml:/usr/local/apisix/conf/config.yaml:ro" \
    -v "${WORK}/apisix-dns.yaml:/usr/local/apisix/conf/apisix.yaml:ro" "${APISIX_IMAGE}" >/dev/null
for _ in $(seq 30); do
    docker exec "${NAME}-dns" curl -fsS -o /dev/null http://127.0.0.1:7085/status 2>/dev/null && break
    sleep 1
done
colour() { docker exec "${NAME}-dns" curl -s -m 3 http://127.0.0.1:9080/colour; }
[ "$(colour)" = blue ] && _pass "service_name colour:8080 resolves to blue" || _fail "before the switch: '$(colour)'"
# The blue/green switch: green takes the name (an alias is set only when connecting), then blue
# leaves the network.
docker network disconnect "${NET}" "${NAME}-green"
docker network connect --alias colour "${NET}" "${NAME}-green"
docker network disconnect "${NET}" "${NAME}-blue"
start=$(date +%s)
took=""
while (( $(date +%s) - start < 30 )); do
    [ "$(colour)" = green ] && { took=$(( $(date +%s) - start )); break; }
    sleep 1
done
[ -n "${took}" ] && (( took <= 20 )) \
    && _pass "re-pointed name followed after ${took} s (dns_resolver_valid 10 s, record TTL 600 s)" \
    || _fail "re-pointed name not followed within 20 s (took '${took:-over 30}' s, now '$(colour)')"
docker rm -fv "${NAME}-dns" "${NAME}-blue" "${NAME}-green" >/dev/null 2>&1

echo "Passed: ${PASS}  Failed: ${FAIL}"
[ "${FAIL}" -eq 0 ]
