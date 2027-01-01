# SSH Geo-Replication Tunnel
#
# Runs autossh to maintain a persistent reverse SSH tunnel to a remote site.
# Three remote port-forwards are established:
#
#   Remote localhost:TUNNEL_DB_REMOTE_PORT    →  mariadb-primary:3306
#   Remote localhost:TUNNEL_REDIS_REMOTE_PORT →  redis:6380
#   Remote localhost:TUNNEL_SFTP_REMOTE_PORT  →  sshd-storage:22
#
# SSH keypair and known_hosts are fetched from Vault at startup so no
# credential material lives in the image or Compose environment.
#
# If TUNNEL_REMOTE_HOST is unset the container logs a message and exits 0.

FROM alpine:3.25
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN apk add --no-cache \
        autossh \
        'openssh-client>=10.3_p1-r2' \
        curl \
        jq \
        su-exec \
    && addgroup -S tunnel \
    && adduser -S -D -G tunnel -h /home/tunnel -s /sbin/nologin tunnel

COPY ssh-tunnel/entrypoint.sh /entrypoint.sh
COPY shared/vault-fetch.sh /usr/local/lib/vault-fetch.sh
RUN chmod +x /entrypoint.sh \
    && find / -xdev -type f -perm /6000 -exec chmod a-s {} +

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD pgrep -x autossh > /dev/null || exit 1

ENTRYPOINT ["/entrypoint.sh"]
