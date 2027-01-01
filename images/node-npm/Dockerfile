FROM node:22-alpine3.24
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

# npm 10, the line Node 22 ships, bundles libraries with known vulnerabilities that only npm 11
# fixes. tar is the exception: see .trivyignore.
ARG NPM_VERSION=11.21.3
RUN npm install -g --ignore-scripts "npm@${NPM_VERSION}" && npm cache clean --force && npm --version

RUN find / -xdev -type f -perm /6000 -exec chmod a-s {} +
