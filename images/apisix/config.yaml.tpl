apisix:
  enable_admin: false
  enable_control: false
  enable_server_tokens: false
  status:
    ip: 127.0.0.1
    port: 7085
  ssl:
    enable: true
    listen:
      - port: 9443
    ssl_protocols: TLSv1.2 TLSv1.3
    ssl_ciphers: ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384
    ssl_session_tickets: false
    ssl_trusted_certificate: ${APISIX_SSL_TRUSTED_CERTIFICATE}

deployment:
  role: data_plane
  role_data_plane:
    config_provider: yaml

nginx_config:
  error_log_level: warn
  envs:
    - APISIX_BASIC_AUTH_PASSWORD
    - APISIX_PMA_ADMIN_PASSWORD
    - APISIX_JWT_API_PUBLIC_KEY
