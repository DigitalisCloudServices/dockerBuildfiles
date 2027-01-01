# Postfix main.cf template.
# envsubst replaces ${VAR} placeholders at container startup via entrypoint.sh.
# Runtime values (relay host, TLS certs) are applied by entrypoint.sh via
# postconf after this template is rendered.
#
# Env vars (defaults set in Dockerfile ENV):
#   SMTP_RELAY_HOSTNAME      (default: smtp-relay.app.internal)
#   SMTP_RELAY_DOMAIN        (default: app.internal)
#   SMTP_MESSAGE_SIZE_LIMIT  (default: 10240000 — 10 MB)

# ── Identity ──────────────────────────────────────────────────────────────────
myhostname   = ${SMTP_RELAY_HOSTNAME}
mydomain     = ${SMTP_RELAY_DOMAIN}
myorigin     = $mydomain
inet_interfaces  = all
inet_protocols   = ipv4

# ── Logging ───────────────────────────────────────────────────────────────────
# Without this, Postfix logs every delivery to syslog, which does not run in the
# container -- so per-message "status=sent/deferred/bounced" lines are discarded
# and there is no way to tell whether mail actually left. postlogd is already
# declared in master.cf; this points it at container stdout so `docker logs`
# shows delivery outcomes.
maillog_file = /dev/stdout

# ── No local delivery — pure relay ───────────────────────────────────────────
local_transport       = error:local delivery disabled
local_recipient_maps  =
mydestination         =
alias_maps            =
alias_database        =

# ── Access control ────────────────────────────────────────────────────────────
mynetworks_style = subnet

# ── TLS — inbound (smtpd, port 587) ──────────────────────────────────────────
# Defaults: entrypoint.sh overrides these to "encrypt" / yes when certs exist.
smtpd_tls_security_level  = may
# every submitting client (the api and admin, OpenSSL 3) speaks TLS 1.3.
smtpd_tls_protocols           = >=TLSv1.3
smtpd_tls_mandatory_protocols = >=TLSv1.3
smtpd_tls_req_ccert       = no
smtpd_tls_loglevel        = 1
smtpd_tls_received_header = yes

# ── TLS — outbound (smtp, to upstream relay) ──────────────────────────────────
# entrypoint.sh sets smtp_tls_security_level to "secure" (default), "encrypt"
# (SMTP_RELAY_TLS_VERIFY=off) or "none" (SMTP_RELAY_TLS=off)
smtp_tls_loglevel = 1
smtp_tls_CApath   = /etc/ssl/certs
tls_eecdh_auto_curves = X25519MLKEM768:SecP384r1MLKEM1024/X25519:X448:prime256v1:secp384r1:secp521r1

# ── Queue behaviour ───────────────────────────────────────────────────────────
queue_run_delay         = 30s
minimal_backoff_time    = 60s
maximal_backoff_time    = 5m
maximal_queue_lifetime  = 1h
bounce_queue_lifetime   = 1h

# ── Limits ────────────────────────────────────────────────────────────────────
message_size_limit = ${SMTP_MESSAGE_SIZE_LIMIT}

# ── Compatibility ─────────────────────────────────────────────────────────────
compatibility_level = 3.6
