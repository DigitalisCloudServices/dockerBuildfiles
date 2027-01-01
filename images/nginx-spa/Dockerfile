# nginx for a single-page application that is delivered as an artifact at start.
#
# No nginx.conf is baked in beyond nginx's own: mount yours at /etc/nginx/nginx.conf.
# The application's files are not in the image either. artifact-loader.sh takes them from
# /run/artifact.tar.gz or /run/artifact/ and then starts nginx.
#
# gcsfuse is included so that the loader can mount a Google Cloud Storage bucket read-only
# beside the site (GCS_MOUNT_BUCKET). That needs cap_add: SYS_ADMIN and /dev/fuse. Without
# GCS_MOUNT_BUCKET nothing is mounted and neither is needed.
#
# There is deliberately no USER directive (CIS nginx 5.1, CIS Docker 4.1). The nginx master
# starts as root so that it can run its workers as the unprivileged nginx user ("user nginx;"
# in nginx.conf), the loader writes the site as root, and gcsfuse mounts as root.
#
# The plain `nginx` image serves a site that is mounted or built in. Use it unless you need the
# artifact loader or the bucket mount.

FROM nginx:1.31-alpine3.24
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

# Alpine has no gcsfuse package; the official release ships .deb and .rpm only. The binary is
# statically linked, so it is taken out of the .deb with ar and tar, without dpkg or any
# Debian library. fuse3 provides fusermount3, which gcsfuse needs.
ARG GCSFUSE_VERSION=3.11.8
ARG GCSFUSE_SHA256_AMD64=d832f27dd9a383fed4ea4e5813ca776984fbe7c39e46cd14d2a2c92f4941d118
ARG GCSFUSE_SHA256_ARM64=ac7ad7cbcfc15bf1bc380b4381b4a4898b4042bedec9f850154a50e023cd8fd9
ARG TARGETARCH
RUN apk add --no-cache bash curl openssl fuse3 ca-certificates binutils \
 && case "${TARGETARCH}" in \
        amd64) GCSFUSE_SHA256="${GCSFUSE_SHA256_AMD64}" ;; \
        arm64) GCSFUSE_SHA256="${GCSFUSE_SHA256_ARM64}" ;; \
        *) echo "unsupported TARGETARCH '${TARGETARCH}'" >&2; exit 1 ;; \
    esac \
 && GCSFUSE_DEB="gcsfuse_${GCSFUSE_VERSION}_${TARGETARCH}.deb" \
 && GCSFUSE_URL="https://github.com/GoogleCloudPlatform/gcsfuse/releases/download/v${GCSFUSE_VERSION}/${GCSFUSE_DEB}" \
 && curl -fsSL --retry 3 --retry-connrefused --retry-delay 2 -o "/tmp/${GCSFUSE_DEB}" "${GCSFUSE_URL}" \
 && printf '%s  %s\n' "${GCSFUSE_SHA256}" "/tmp/${GCSFUSE_DEB}" > /tmp/gcsfuse.sha256 \
 && sha256sum -c /tmp/gcsfuse.sha256 \
 && cd /tmp \
 && ar x "${GCSFUSE_DEB}" data.tar.xz \
 && tar xJf data.tar.xz --strip-components=3 -C /usr/local/bin ./usr/bin/gcsfuse \
 && chmod 0755 /usr/local/bin/gcsfuse \
 && rm -f "/tmp/${GCSFUSE_DEB}" /tmp/data.tar.xz /tmp/gcsfuse.sha256 \
 && apk del binutils \
 && mkdir -p /app/tiles /var/cache/gcsfuse \
 && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

ENV ARTIFACT_TYPE=web \
    ARTIFACT_DIR=/usr/share/nginx/html \
    GCSFUSE_CACHE_MB=20480 \
    GCSFUSE_META_TTL=3600

COPY --chmod=0755 artifact-loader.sh /app/infra/scripts/artifact-loader.sh
COPY 00-edge-hardening.conf /etc/nginx/conf.d/00-edge-hardening.conf
COPY edge.conf.template /etc/nginx/edge/edge.conf.template
COPY --chmod=0755 25-edge-hardening.sh /docker-entrypoint.d/25-edge-hardening.sh
RUN mkdir -p /usr/share/nginx/html

EXPOSE 8443 8444

ENTRYPOINT ["/app/infra/scripts/artifact-loader.sh"]
CMD ["nginx", "-g", "daemon off;"]
