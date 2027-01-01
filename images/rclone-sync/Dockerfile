# rclone from its own source with a fixed golang.org/x/net (CVE-2026-97044): no rclone release has it
# yet. The commit is tag v1.76.1; Go checks every module against its public checksum database. Once
# a release has the fix, go back to that release's binary: drop this stage and its COPY below.
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS build
ARG TARGETARCH
ARG RCLONE_VERSION=1.76.1
ARG RCLONE_COMMIT=90b51bb9bccc1df9ab0edb9524b30345315ab00b
RUN apk add --no-cache git
WORKDIR /src
RUN git init -q . \
 && git fetch -q --depth 1 https://github.com/rclone/rclone "${RCLONE_COMMIT}" \
 && git checkout -q FETCH_HEAD \
 && go get golang.org/x/net@v0.64.0 \
 && CGO_ENABLED=0 GOOS=linux GOARCH="${TARGETARCH}" go build -trimpath -buildvcs=false \
      -ldflags "-s -X github.com/rclone/rclone/fs.Version=v${RCLONE_VERSION}" -o /out/rclone .

FROM rclone/rclone:1.76.1
COPY --from=build --chown=root:root --chmod=0755 /out/rclone /usr/local/bin/rclone
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

# inotify-tools for near-realtime watch; tini for clean signal handling
# curl + jq for Vault credential fetch at startup
RUN apk add --no-cache inotify-tools tini curl jq \
 && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

COPY sync-entrypoint.sh /usr/local/bin/sync-entrypoint.sh
COPY vault-entrypoint.sh /usr/local/bin/vault-entrypoint.sh
RUN chmod +x /usr/local/bin/sync-entrypoint.sh /usr/local/bin/vault-entrypoint.sh

VOLUME ["/data"]

USER rclone

ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/vault-entrypoint.sh"]
