# ── Seal: static key ──────────────────────────────────────────────────
# Appended by entrypoint.sh only when VAULT_SEAL_TYPE=static. The key file holds 32 random
# bytes (an AES-256-GCM-96 key), mounted as a Docker secret. Rotation: set the new key and
# its id as current_*, and the key that encrypts storage today as previous_*. The entrypoint
# drops the two previous_* lines unless VAULT_STATIC_SEAL_PREVIOUS_KEY_ID is set.
# VAULT_SEAL_DISABLED=true keeps the block for a migration back to Shamir.
seal "static" {
  current_key_id  = "${VAULT_STATIC_SEAL_KEY_ID}"
  current_key     = "file:///run/secrets/vault_static_seal_key"
  previous_key_id = "${VAULT_STATIC_SEAL_PREVIOUS_KEY_ID}"
  previous_key    = "file:///run/secrets/vault_static_seal_key_previous"
  disabled        = "${VAULT_SEAL_DISABLED}"
}
