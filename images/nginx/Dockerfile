FROM nginx:1.30-alpine3.24
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN rm /etc/nginx/conf.d/default.conf \
    && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

COPY nginx.conf /etc/nginx/conf.d
COPY 00-edge-hardening.conf /etc/nginx/conf.d/00-edge-hardening.conf
COPY edge.conf.template /etc/nginx/edge/edge.conf.template
COPY wordpress-security.conf /etc/nginx/snippets/wordpress-security.conf
COPY --chmod=0755 25-edge-hardening.sh /docker-entrypoint.d/25-edge-hardening.sh
