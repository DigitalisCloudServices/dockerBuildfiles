# Dante, a SOCKS5 proxy that reaches only the destinations in a mounted rules file.

FROM alpine:3.25
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN apk add --no-cache dante-server gettext netcat-openbsd su-exec \
 && (getent group sockd || addgroup -S sockd) \
 && (getent passwd sockd || adduser -S -G sockd sockd) \
 && mkdir -p /etc/socks-proxy

COPY danted.conf.tpl /etc/socks-proxy/danted.conf.tpl
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh \
 && chown sockd:sockd /etc/socks-proxy/danted.conf.tpl \
 && find / -xdev -type f -perm /6000 -exec chmod a-s {} +

EXPOSE 1080

ENTRYPOINT ["/entrypoint.sh"]
