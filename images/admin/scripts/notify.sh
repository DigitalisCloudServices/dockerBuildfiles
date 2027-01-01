#!/usr/bin/env bash
# =============================================================================
# Admin — Email notification via msmtp
# =============================================================================
# Usage: notify.sh --subject "Subject" --body "Body text"
#
# Environment variables:
#   ADMIN_EMAIL_TO        Recipient address (required; skip if empty)
#   ADMIN_EMAIL_FROM      Sender address (default: admin@localhost)
#   SMTP_HOST             SMTP host (default: mailpit in dev, or your relay)
#   SMTP_PORT             SMTP port (default: 1025 for Mailpit, 587 for prod)
#   SMTP_USER             SMTP username (optional)
#   SMTP_PASSWORD         SMTP password (optional)
#   SMTP_TLS              "on" | "off" (default: off for dev, on for prod)
# =============================================================================

set -euo pipefail

SUBJECT=""
BODY=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subject) SUBJECT="$2"; shift 2 ;;
    --body)    BODY="$2";    shift 2 ;;
    *)         shift ;;
  esac
done

EMAIL_TO="${ADMIN_EMAIL_TO:-}"

# Skip silently if no recipient configured
[[ -n "${EMAIL_TO}" ]] || exit 0

EMAIL_FROM="${ADMIN_EMAIL_FROM:-admin@localhost}"
SMTP_HOST="${SMTP_HOST:-mailpit}"
SMTP_PORT="${SMTP_PORT:-1025}"
SMTP_TLS="${SMTP_TLS:-off}"

# ── Render msmtp config ───────────────────────────────────────────────────────
MSMTP_CONF="$(mktemp)"
trap 'rm -f "${MSMTP_CONF}"' EXIT
chmod 600 "${MSMTP_CONF}"

cat > "${MSMTP_CONF}" <<CONF
defaults
auth           off
tls            ${SMTP_TLS}
logfile        /dev/stderr

account        app
host           ${SMTP_HOST}
port           ${SMTP_PORT}
from           ${EMAIL_FROM}
CONF

# Add SMTP auth if credentials are provided
if [[ -n "${SMTP_USER:-}" && -n "${SMTP_PASSWORD:-}" ]]; then
  cat >> "${MSMTP_CONF}" <<AUTH
auth           on
user           ${SMTP_USER}
password       ${SMTP_PASSWORD}
AUTH
fi

if [[ "${SMTP_TLS}" == "on" ]]; then
  echo "tls_trust_file /etc/ssl/certs/ca-certificates.crt" >> "${MSMTP_CONF}"
fi

echo "account default: app" >> "${MSMTP_CONF}"

# ── Send email ────────────────────────────────────────────────────────────────
{
  printf 'To: %s\n' "${EMAIL_TO}"
  printf 'From: %s\n' "${EMAIL_FROM}"
  printf 'Subject: %s\n' "${SUBJECT}"
  printf 'Content-Type: text/plain; charset=UTF-8\n'
  printf '\n'
  printf '%s\n' "${BODY}"
} | msmtp --file="${MSMTP_CONF}" "${EMAIL_TO}" 2>/dev/null \
  && echo "[notify] Email sent to ${EMAIL_TO}" \
  || echo "[notify] WARNING: Failed to send email to ${EMAIL_TO}" >&2
