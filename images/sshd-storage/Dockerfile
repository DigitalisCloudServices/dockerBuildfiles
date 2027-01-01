# SFTP Storage Server (geo-replication)
#
# Minimal OpenSSH daemon configured for SFTP-only access.
# Exposes app_storage over SFTP to the remote site via the SSH tunnel.
# Authorised keys are fetched from Vault at container startup so no
# credential material lives in the image.
#
# The remote site connects via the tunnel's SFTP forward:
#   ssh -p TUNNEL_SFTP_REMOTE_PORT sftp-user@remote-host

FROM alpine:3.25
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN apk add --no-cache \
        'openssh-server>=10.3_p1-r2' \
        curl \
        jq \
    && mkdir -p /var/run/sshd \
    && rm -f /etc/ssh/ssh_host_* \
    && addgroup -S sftp \
    && adduser -S -G sftp -h /data -s /sbin/nologin sftp-data \
    && sed -i 's/^sftp-data:!:/sftp-data:*:/' /etc/shadow

COPY sshd-storage/sshd_config /etc/ssh/sshd_config
COPY sshd-storage/entrypoint.sh /entrypoint.sh
COPY shared/vault-fetch.sh /usr/local/lib/vault-fetch.sh
RUN chmod +x /entrypoint.sh \
    && find / -xdev -type f -perm /6000 -exec chmod a-s {} +

# app_storage is mounted read-only at /data by docker-compose.yml
VOLUME ["/data"]

EXPOSE 22

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD nc -z 127.0.0.1 22 || exit 1

ENTRYPOINT ["/entrypoint.sh"]
