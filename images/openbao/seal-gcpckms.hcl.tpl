
# ── Seal: GCP Cloud KMS ────────────────────────────────────────
# Appended by entrypoint.sh only when VAULT_SEAL_TYPE=gcpckms. From OpenBao 2.7 gcpckms
# is an external KMS plugin: the binary is baked into the image (no download at boot)
# and its sha256 is pinned at build time. The plugin process gets only the environment
# listed here, so the credentials path and the egress proxy are passed explicitly.
# VAULT_SEAL_DISABLED=true keeps the block for a migration back to Shamir.
plugin_directory     = "/usr/local/libexec/openbao"
plugin_auto_download = false

plugin "kms" "gcpckms" {
  command   = "openbao-plugin-kms-gcp"
  sha256sum = "@KMS_GCP_SHA256@"
  env       = ["HTTPS_PROXY=${HTTPS_PROXY}", "NO_PROXY=${NO_PROXY}"]
}

seal "gcpckms" {
  credentials = "${GOOGLE_APPLICATION_CREDENTIALS}"
  project     = "${GOOGLE_PROJECT}"
  region      = "${GOOGLE_REGION}"
  key_ring    = "${VAULT_GCPCKMS_SEAL_KEY_RING}"
  crypto_key  = "${VAULT_GCPCKMS_SEAL_CRYPTO_KEY}"
  disabled    = "${VAULT_SEAL_DISABLED}"
}
