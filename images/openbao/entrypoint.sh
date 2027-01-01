#!/bin/sh
# OpenBao entrypoint (`vault` is a shim to `bao`)
#
# Renders vault.hcl from template (production) then delegates to the official
# Vault binary.  Dev mode is invoked directly by docker-compose.dev.yml via
# a CMD override and bypasses this rendering step.
#
# Auto-unseal (file-based):
#   If Vault starts in server mode and any of the following Docker secret files
#   exist, the entrypoint will unseal Vault automatically after it becomes ready:
#     /run/secrets/vault_unseal_key_1
#     /run/secrets/vault_unseal_key_2
#     /run/secrets/vault_unseal_key_3
#
#   Add these secrets to your docker-compose.yml vault service and populate
#   infra/secrets/vault_unseal_key_1/2/3 after running `vault operator init`.
#   If no key files are present, Vault must be unsealed manually.
#
# GCP Cloud KMS seal, off by default:
#   VAULT_SEAL_TYPE=gcpckms appends seal-gcpckms.hcl.tpl to vault.hcl. It needs
#   GOOGLE_PROJECT, GOOGLE_REGION, VAULT_GCPCKMS_SEAL_KEY_RING and
#   VAULT_GCPCKMS_SEAL_CRYPTO_KEY; VAULT_SEAL_DISABLED=true marks the seal disabled for a
#   migration back to Shamir. Any other value of VAULT_SEAL_TYPE is refused. The on-disk
#   keys below become recovery keys once migrated and are then not used to unseal.

set -eu

CONFIG_SRC="/vault/config/vault.hcl.tpl"
CONFIG_DST="/vault/config/vault.hcl"
SEAL_SRC="/vault/config/seal-gcpckms.hcl.tpl"
STATIC_SRC="/vault/config/seal-static.hcl.tpl"
INIT_DIR="/vault/config/init.d"
STATIC_KEY="/run/secrets/vault_static_seal_key"
STATIC_KEY_PREVIOUS="/run/secrets/vault_static_seal_key_previous"

if [ "${1:-}" = "server" ]; then
  echo "[openbao] Rendering vault.hcl from template ..."
  envsubst < "${CONFIG_SRC}" > "${CONFIG_DST}"
  case "${VAULT_SEAL_TYPE:-}" in
    "") ;;
    gcpckms)
      for _v in GOOGLE_PROJECT GOOGLE_REGION VAULT_GCPCKMS_SEAL_KEY_RING VAULT_GCPCKMS_SEAL_CRYPTO_KEY; do
        eval "[ -n \"\${${_v}:-}\" ]" || { echo "[openbao] FATAL: VAULT_SEAL_TYPE=gcpckms needs ${_v}" >&2; exit 1; }
      done
      VAULT_SEAL_DISABLED="${VAULT_SEAL_DISABLED:-false}" envsubst < "${SEAL_SRC}" >> "${CONFIG_DST}"
      echo "[openbao] Seal: gcpckms (disabled=${VAULT_SEAL_DISABLED:-false})"
      ;;
    static)
      [ -n "${VAULT_STATIC_SEAL_KEY_ID:-}" ] || { echo "[openbao] FATAL: VAULT_SEAL_TYPE=static needs VAULT_STATIC_SEAL_KEY_ID" >&2; exit 1; }
      [ -s "${STATIC_KEY}" ] || { echo "[openbao] FATAL: VAULT_SEAL_TYPE=static needs the key file ${STATIC_KEY}" >&2; exit 1; }
      export VAULT_SEAL_DISABLED="${VAULT_SEAL_DISABLED:-false}"
      if [ -n "${VAULT_STATIC_SEAL_PREVIOUS_KEY_ID:-}" ]; then
        [ -s "${STATIC_KEY_PREVIOUS}" ] || { echo "[openbao] FATAL: VAULT_STATIC_SEAL_PREVIOUS_KEY_ID is set but the key file ${STATIC_KEY_PREVIOUS} is missing" >&2; exit 1; }
        envsubst < "${STATIC_SRC}" >> "${CONFIG_DST}"
      else
        envsubst < "${STATIC_SRC}" | sed '/previous_key/d' >> "${CONFIG_DST}"
      fi
      _AUTO_SEAL=true
      echo "[openbao] Seal: static (key id ${VAULT_STATIC_SEAL_KEY_ID}, previous=${VAULT_STATIC_SEAL_PREVIOUS_KEY_ID:-none}, disabled=${VAULT_SEAL_DISABLED})"
      ;;
    *) echo "[openbao] FATAL: unsupported VAULT_SEAL_TYPE=${VAULT_SEAL_TYPE}" >&2; exit 1 ;;
  esac
  # Self-init: declarative initialize stanzas, appended verbatim and never through
  # envsubst (they may hold template syntax). OpenBao runs them only on empty storage and
  # refuses them without an auto-unseal seal, so a Shamir start with files here is refused early.
  _init_files="$(find "${INIT_DIR}" -maxdepth 1 -name '*.hcl' 2>/dev/null | sort)"
  if [ -n "${_init_files}" ]; then
    case "${VAULT_SEAL_TYPE:-}" in
      static|gcpckms) ;;
      *) echo "[openbao] FATAL: ${INIT_DIR} has self-init files but VAULT_SEAL_TYPE is not static or gcpckms (self-init needs an auto-unseal seal)" >&2; exit 1 ;;
    esac
    for _f in ${_init_files}; do
      { echo; echo "# self-init: ${_f}"; cat "${_f}"; } >> "${CONFIG_DST}"
      echo "[openbao] Self-init: appended ${_f}"
    done
  fi
  # The config file is the one source of the seal: Vault would also build one from this variable.
  unset VAULT_SEAL_TYPE
fi

# Docker named volumes mount as root-owned on first use, hiding the vault-owned
# /vault/data that the base image sets up in its layer. Vault runs as the vault
# user (uid 100) and cannot mkdir /vault/data/raft itself on a fresh volume.
# The Dockerfile sets USER root so we run here as root; fix ownership before
# dropping privileges for the server exec below.
if [ "${1:-}" = "server" ]; then
  mkdir -p /vault/data/raft /vault/logs
  chown -R openbao:openbao /vault/data /vault/logs 2>/dev/null || true
fi

# ── File-based auto-unseal (background) ──────────────────────────────────────
# Runs only when starting in server mode. Polls until Vault is ready, then
# applies unseal keys from Docker secret files if Vault is sealed.
# Exits cleanly if already unsealed or no key files are present.
# Failures in this background process do not affect the Vault server process.
if [ "${1:-}" = "server" ]; then
  _auto_unseal() {
    # Wait up to 300 s for Vault to become responsive enough to report its
    # seal state. `vault status` exits 0 when unsealed and 2 when sealed-but-
    # initialized; any other code means it isn't ready yet (e.g. raft replay
    # returning 503, or connection refused before the listener binds).
    #
    # Historical bug: the window was 60 s and the
    # break condition was exit 0 only. After a disk-full incident, raft
    # replay took longer than 60 s; the loop ran out, the post-loop check
    # saw a non-2 exit code, and the function returned without applying any
    # keys. Vault stayed sealed, the services behind it failed at
    # CloudFlare until an operator unsealed manually.
    i=0
    while [ "$i" -lt 150 ]; do
      vault_exit=0
      vault status > /dev/null 2>&1 || vault_exit=$?
      if [ "${vault_exit}" -eq 0 ] || [ "${vault_exit}" -eq 2 ]; then
        break
      fi
      i=$((i + 1))
      sleep 2
    done

    # Determine seal status: exit code 2 means initialized+sealed
    vault_exit=0
    vault status > /dev/null 2>&1 || vault_exit=$?
    [ "${vault_exit}" -eq 2 ] || return 0

    echo "[openbao] Vault is sealed — checking for Docker secret unseal keys..."
    for key_file in \
        /run/secrets/vault_unseal_key_1 \
        /run/secrets/vault_unseal_key_2 \
        /run/secrets/vault_unseal_key_3; do
      [ -f "${key_file}" ] || continue
      vault operator unseal "$(cat "${key_file}")" \
        && echo "[openbao] Applied unseal key: $(basename "${key_file}")" \
        || echo "[openbao] WARNING: Failed to apply: $(basename "${key_file}")"
    done

    # Report final status
    vault_exit=0
    vault status > /dev/null 2>&1 || vault_exit=$?
    if [ "${vault_exit}" -eq 0 ]; then
      echo "[openbao] Auto-unseal complete — Vault is unsealed."
    elif [ "${vault_exit}" -eq 2 ]; then
      echo "[openbao] WARNING: Vault is still sealed — check unseal key count or unseal manually."
    else
      echo "[openbao] WARNING: No unseal key files found — manual unsealing required."
    fi
  }
  # A static or KMS seal unseals itself; the Shamir loop runs only without an auto seal, or
  # with the seal disabled (a migration back to Shamir).
  if [ "${_AUTO_SEAL:-}" != true ] || [ "${VAULT_SEAL_DISABLED:-}" = true ]; then
    _auto_unseal &
  fi
fi

if [ "${1:-}" = "server" ]; then
  exec su-exec openbao bao server -config="${CONFIG_DST}"
else
  exec su-exec openbao bao "$@"
fi
