return function(conf, ctx)
  local core = require("apisix.core")
  local _, err, kind = core.request.get_body(${APISIX_WAF_REQUEST_BODY_LIMIT}, ctx)
  if kind == "too_large" then
    local ct = string.lower(ctx.var.http_content_type or "")
    if "${APISIX_WAF_OVERSIZE_BODY}" == "pass" or string.find(ct, "multipart/form-data", 1, true) then
      core.log.warn("waf: request body over ${APISIX_WAF_REQUEST_BODY_LIMIT} bytes passed without body inspection")
      return
    end
    core.log.warn("waf: request body over ${APISIX_WAF_REQUEST_BODY_LIMIT} bytes rejected")
    return 413
  end
  if err then
    core.log.error("waf: failed to read request body: ", err)
    return 400
  end
  ngx.var.wasm_process_req_body = "1"
end
