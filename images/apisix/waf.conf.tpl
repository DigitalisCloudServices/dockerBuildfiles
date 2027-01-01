Include @recommended-conf
SecRuleEngine ${APISIX_WAF_RULE_ENGINE}
SecRequestBodyAccess On
SecRequestBodyLimit ${APISIX_WAF_REQUEST_BODY_LIMIT}
SecRequestBodyInMemoryLimit ${APISIX_WAF_REQUEST_BODY_LIMIT}
SecRequestBodyLimitAction ProcessPartial
SecResponseBodyAccess Off
SecAuditEngine Off
Include @crs-setup-conf
SecAction "id:900000,phase:1,pass,t:none,nolog,setvar:tx.blocking_paranoia_level=${APISIX_WAF_PARANOIA}"
SecAction "id:900110,phase:1,pass,t:none,nolog,setvar:tx.inbound_anomaly_score_threshold=${APISIX_WAF_INBOUND_THRESHOLD},setvar:tx.outbound_anomaly_score_threshold=${APISIX_WAF_OUTBOUND_THRESHOLD}"
SecAction "id:900200,phase:1,pass,t:none,nolog,setvar:'tx.allowed_methods=GET HEAD POST OPTIONS PUT PATCH DELETE'"
SecRule REQUEST_FILENAME "@unconditionalMatch" "id:10001,phase:1,pass,t:none,nolog,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:password,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:json.password,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:passwd,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:json.passwd,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:pass,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:json.pass,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:pwd,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:json.pwd,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:current_password,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:json.current_password,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:new_password,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:json.new_password,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:password_confirmation,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:json.password_confirmation,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:client_secret,ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:json.client_secret"
