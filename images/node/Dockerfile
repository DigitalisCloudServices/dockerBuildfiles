# Generic Node.js runtime container.
#
# Application code is delivered at runtime via the artifact-loader:
#   Production: /run/artifact.tar.gz  — pre-staged by host update.sh
#   Dev:        /run/artifact/        — bind-mounted source tree
#
# Default CMD runs the Next.js standalone server (node server.js).
# Override command: in docker-compose.yml for other entry points.

FROM node:22-alpine3.24
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

LABEL org.opencontainers.image.title="Node.js Runtime"
LABEL org.opencontainers.image.description="Generic Node.js runtime container for artifact-based deployment"

RUN apk add --no-cache bash curl ca-certificates tini \
 && addgroup -g 1001 -S nodejs \
 && adduser -S nextjs -u 1001 -G nodejs \
 && mkdir -p /app && chown nextjs:nodejs /app

COPY artifact-loader.sh /usr/local/bin/artifact-loader.sh
RUN chmod +x /usr/local/bin/artifact-loader.sh \
 && find / -xdev -type f -perm /6000 -exec chmod a-s {} +

# Production runs `node server.js` only. npm, yarn and corepack bundle libraries with known
# vulnerabilities and nothing here calls them; development uses the official node image.
RUN rm -rf /usr/local/lib/node_modules /opt/yarn-v* \
      /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
      /usr/local/bin/yarn /usr/local/bin/yarnpkg \
 && node --version

WORKDIR /app
USER nextjs

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD curl -f http://localhost:3000/api/health || curl -f http://localhost:3000/ || exit 1

EXPOSE 3000

ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/artifact-loader.sh"]
CMD ["node", "server.js"]
