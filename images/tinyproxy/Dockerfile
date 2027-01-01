FROM alpine:3.24
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN apk add --no-cache tinyproxy curl gettext \
 && mkdir -p /var/run/tinyproxy /var/log/tinyproxy /etc/tinyproxy \
 && chown tinyproxy:tinyproxy /var/run/tinyproxy /var/log/tinyproxy

COPY tinyproxy.conf.tpl /etc/tinyproxy/tinyproxy.conf.tpl
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh \
 && chown tinyproxy:tinyproxy /etc/tinyproxy/tinyproxy.conf.tpl \
 && find / -xdev -type f -perm /6000 -exec chmod a-s {} +

ENV TINYPROXY_MAX_CLIENTS=20 \
    TINYPROXY_TIMEOUT=60

USER tinyproxy

EXPOSE 3128

ENTRYPOINT ["/entrypoint.sh"]
