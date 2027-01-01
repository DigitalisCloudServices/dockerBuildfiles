# Upstream drafts

Drafts only. Nothing here has been submitted to Apache APISIX or API7.

- PR 1 and PR 2: client certificates in active HTTPS health checks.
- PR 3: `discovery: dns` ignores `apisix.dns_resolver_valid`. The image carries this patch
  (applied in the Dockerfile build stage) until upstream ships it.

## Client certificates in active HTTPS health checks

Our API upstream requires mutual TLS. APISIX's active `https` health check connects
without the upstream's client certificate, so every probe fails with
`400 No required SSL certificate was sent` and the node is marked unhealthy. Until both
changes below ship, our gateway uses an active `tcp` check plus a passive `https`
check (see `tests/ci/test-apisix-image.sh`).

Two separate defects stop the client certificate from reaching the health check probe, in two
repositories. Both fixes are needed. Neither works alone (see "Verification").

| File | Target repository | Applies to |
|---|---|---|
| `apisix-healthcheck-client-cert.patch` | apache/apisix | master at a1ad219f127b (2026-12-09), `git apply` |
| `lua-resty-core-tcp-setclientcert.patch` | api7/apisix-nginx-module | `lib/resty/core/socket/tcp.lua` as installed by apisix-runtime, which is the new file inside `patch/<openresty>/lua-resty-core-tlshandshake.patch` |
| `apisix-dns-discovery-valid-ttl.patch` | apache/apisix | master at a1ad219f127b and 3.21.0 (the file is the same in both), `patch -p1`; also applied by `images/apisix/Dockerfile` |

---

## PR 1: apache/apisix

**Title:** feat(healthcheck): present the upstream client certificate in active https checks

### Description

An upstream with `scheme: https` and a client certificate (`tls.client_cert` and
`tls.client_key`, or `tls.client_cert_id`) is proxied with mutual TLS, but its active `https`
health check connects without a client certificate. Against an upstream that requires a client
certificate (`ssl_verify_client on`), every probe fails the handshake or gets
`400 No required SSL certificate was sent`, so the node is reported unhealthy while the proxied
traffic works.

`lua-resty-healthcheck` already supports this: `healthcheck.new()` accepts `ssl_cert` and
`ssl_key` and presents them with `sock:setclientcert()`. `create_checker()` in
`apisix/healthcheck_manager.lua` never passes them.

Changes:

- `fetch_client_cert(up_conf)` resolves the client certificate the same way the proxy path
  does (`resolve_upstream_client_cert` in `apisix/init.lua`, `set_http_upstream_tls` in
  `apisix/upstream.lua`): inline `tls.client_cert`/`tls.client_key`, or the `client` SSL object
  named by `tls.client_cert_id`, with secret references resolved, parsed by
  `apisix.ssl.fetch_cert`/`fetch_pkey`.
- `create_checker()` passes the parsed certificate and key as `ssl_cert`/`ssl_key` when the
  active check type is `https`. A certificate that cannot be resolved is logged as an error
  and the checker is created without it, which is the current behaviour.
- The working pool also records `upstream.tls`, and a checker is reused only when both
  `checks` and `tls` are unchanged. Without this, adding or removing a client certificate
  while leaving `checks` untouched would keep the old checker.
- Docs: one paragraph in `docs/en/latest/tutorials/health-check.md`.
- Tests: `t/node/healthcheck-https-mtls.t`, against an upstream whose `/healthz` returns 200
  only when `$ssl_client_verify = SUCCESS`:
  1. no client certificate: unhealthy (the current behaviour, kept);
  2. `tls.client_cert` and `tls.client_key`: healthy;
  3. `tls.client_cert_id`: healthy;
  4. removing the certificate with `checks` unchanged rebuilds the checker: healthy, then
     unhealthy.

**Depends on** the api7/apisix-nginx-module fix below. On the current apisix-runtime,
`sock:setclientcert()` followed by `sock:sslhandshake()` sends no certificate, so tests 2 to 4
fail until a runtime that carries that fix is in `.requirements`.

Known limitations:

- With `tls.client_cert_id`, the upstream's `tls` table holds only the id. Replacing the
  certificate in that SSL object without changing the upstream keeps the old certificate in
  the checker until the upstream changes or the worker reloads. The proxy path reads the SSL
  object on every request, so it is not affected.
- The error branch of `fetch_client_cert` (unknown id or an SSL object that is not of type
  `client`) cannot be reached through the Admin API: route and upstream validation already
  reject such an id. It is kept as a guard and logs instead of failing.

#### Which issue(s) this PR fixes:

Fixes # (no issue filed yet)

### Checklist

- [x] I have explained the need for this PR and the problem it solves
- [x] I have explained the changes or the new features added to this PR
- [x] I have added tests corresponding to this change
- [x] I have updated the documentation to reflect this change
- [x] I have verified that this change is backward compatible (If not, please discuss on the [APISIX mailing list](https://github.com/apache/apisix/tree/master#community) first)

Backward compatibility: upstreams without a client certificate, and checks of type `http` or
`tcp`, build the same checker as before.

🤖 Generated with [Claude Code](https://claude.com/claude-code)

---

## PR 2: api7/apisix-nginx-module

**Title:** fix: tcpsock:sslhandshake ignores the certificate set with tcpsock:setclientcert

### Description

`lua-resty-core-tlshandshake.patch` adds `lib/resty/core/socket/tcp.lua`, which wraps
`ngx.socket.tcp` and gives every socket its own `sslhandshake`. That wrapper calls
`tlshandshake()`, which takes the client certificate only from its options table. The
certificate and key stored by `tcpsock:setclientcert()` (`resty.core.socket`, at index 6 and 7
of the cosocket) are never read, so this sequence completes the handshake without presenting
a certificate:

```lua
sock:setclientcert(cert, key)   -- returns true
sock:sslhandshake(nil, "upstream", false)
```

The method in the cosocket metatable (`resty.core.socket`'s FFI `sslhandshake`) does present
it; only the per-socket override loses it. `lua-resty-healthcheck` uses exactly this sequence
for its `ssl_cert`/`ssl_key` options.

The fix: when a certificate was set with `setclientcert()`, the wrapper hands the call to the
metatable `sslhandshake`, which presents it. Sockets without one keep the `tlshandshake()`
path. The change belongs in the `tcp.lua` added by every
`patch/*/lua-resty-core-tlshandshake.patch` (all of them carry the same override); the file
here is the diff of the installed `tcp.lua`.

Proposed test for `t/cosocket_mtls.t` (not run: no Test::Nginx harness was available):

```
=== TEST 3: sslhandshake presents the certificate set with setclientcert
--- http_config
    server {
        listen unix:$TEST_NGINX_HTML_DIR/nginx.sock ssl;
        ssl_certificate ../../certs/mtls_server.crt;
        ssl_certificate_key ../../certs/mtls_server.key;
        ssl_client_certificate ../../certs/mtls_ca.crt;
        ssl_verify_client on;

        location / {
            return 200 'ok\n';
        }
    }
--- config
    location /t {
        content_by_lua_block {
            local ssl = require("ngx.ssl")
            local function read(path)
                local f = assert(io.open(path))
                local s = f:read("*a")
                f:close()
                return s
            end

            for _, with_cert in ipairs({true, false}) do
                local sock = ngx.socket.tcp()
                assert(sock:connect("unix:$TEST_NGINX_HTML_DIR/nginx.sock"))
                if with_cert then
                    assert(sock:setclientcert(
                        assert(ssl.parse_pem_cert(read("t/certs/mtls_client.crt"))),
                        assert(ssl.parse_pem_priv_key(read("t/certs/mtls_client.key")))))
                end
                assert(sock:sslhandshake(nil, nil, false))
                assert(sock:send("GET / HTTP/1.0\r\nHost: test\r\n\r\n"))
                ngx.say(sock:receive("*l"))
                sock:close()
            end
        }
    }
--- response_body
HTTP/1.1 200 OK
HTTP/1.1 400 Bad Request
```

🤖 Generated with [Claude Code](https://claude.com/claude-code)

---

## Verification (2026-12-09)

Run in `build/apisix:latest` (apache/apisix:3.21.0-debian base: OpenResty 1.31.9.1,
ngx_lua 0.10.32, OpenSSL 3.5.9). The upstream was nginx with `ssl_verify_client on`, a
`client` SSL object (`client_cert_id`) and an inline `client_cert` upstream, and an active
`https` check on `/health`. The patched files were bind-mounted read-only over the image's
copies.

| `healthcheck_manager.lua` | `resty/core/socket/tcp.lua` | Node status | Upstream log for `/health` |
|---|---|---|---|
| stock | stock | unhealthy | `400 verify=NONE` |
| patched | stock | unhealthy | `400 verify=NONE` |
| stock | patched | unhealthy | `400 verify=NONE` |
| patched | patched | **healthy** | `200 verify=SUCCESS` |

The runtime defect on its own, with `resty` against `openssl s_server -verify 1 -www` (TLS 1.2
and TLS 1.3 gave the same result):

| Call sequence | Before the fix | After the fix |
|---|---|---|
| `setclientcert` then `sock:sslhandshake` | no client certificate | client certificate |
| `setclientcert` then the metatable `sslhandshake` | client certificate | client certificate |
| `sock:tlshandshake{client_cert=, client_priv_key=}` | client certificate | client certificate |

The Test::Nginx files in both drafts were not run; the APISIX test file was checked only for
Lua syntax and the project's 100-character line limit.

---

## PR 3: apache/apisix

**Title:** fix(discovery/dns): honour apisix.dns_resolver_valid

### Description

`apisix.dns_resolver_valid` overrides the TTL of DNS answers. `core.utils.dns_parse` (domain
nodes in an upstream) passes it to the DNS client as `validTtl`, but the DNS service
discovery (`apisix/discovery/dns/init.lua`) builds its client without it. Upstreams with
`discovery_type: dns` therefore cache each answer for the record's own TTL.

This matters wherever the record TTL is long and the address changes. Docker's embedded DNS
answers with a TTL of 600 s, so in a blue/green deployment that moves a network alias from
one container to the other, APISIX keeps sending traffic to the old address, and gets no
answer once it is gone, for up to 10 minutes. Setting `dns_resolver_valid` has no effect on
these upstreams today.

The change passes `apisix.dns_resolver_valid` as `validTtl` when the discovery client is
created, the same way `core.utils.dns_parse` does. When the option is not set, `validTtl`
stays nil and the record TTL applies, as before.

Note: `resty.dns.client` keeps its configuration at module level, so both callers of
`core.dns_client.new()` share one configuration, and the one that runs `init` last wins.
With this change both pass the same `validTtl`, so the result no longer depends on the order.

Test plan for `t/discovery/dns/`: with `dns_resolver_valid: 1` and a test DNS server that
answers with a long TTL, change the answer and check that the next request after about 2 s
goes to the new address. Not written yet: the DNS discovery tests need the CI DNS server
setup, which was not available here.

Docs: `docs/en/latest/discovery/dns.md` could say that `apisix.dns_resolver_valid` applies.

#### Which issue(s) this PR fixes:

Fixes # (no issue filed yet)

### Checklist

- [x] I have explained the need for this PR and the problem it solves
- [x] I have explained the changes or the new features added to this PR
- [ ] I have added tests corresponding to this change
- [ ] I have updated the documentation to reflect this change
- [x] I have verified that this change is backward compatible (If not, please discuss on the [APISIX mailing list](https://github.com/apache/apisix/tree/master#community) first)

🤖 Generated with [Claude Code](https://claude.com/claude-code)

### Verification (2026-12-09)

`tests/ci/test-apisix-image.sh`, section "DNS discovery follows a re-pointed name":
Docker's embedded DNS (`127.0.0.11:53`) as `discovery.dns.servers`, `dns_resolver_valid: 10`,
a route to `service_name: colour:8080`. The `colour` alias moves from the blue container to
the green one. With the patch, APISIX follows the name within the time reported by the test.
With the stock file bind-mounted over the patched one, it does not follow it within 30 s.
