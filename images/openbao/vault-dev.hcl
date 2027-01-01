# OpenBao — dev mode configuration, for reference only.
# Used by docker-compose.dev.yml which overrides the CMD to:
#   vault server -dev -dev-root-token-id=${VAULT_DEV_ROOT_TOKEN}
#
# In dev mode Vault starts pre-initialised, pre-unsealed, with an in-memory
# backend. No unsealing step is needed. All data is lost on container restart.
#
# This file is provided for reference; vault server -dev ignores -config.

storage "inmem" {}

listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = true
}

ui        = true
log_level = "info"
