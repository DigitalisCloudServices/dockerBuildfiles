# Generic Apache Proxy Container
# Apache 2.4 web server configured to proxy PHP requests to PHP-FPM
#
# Features:
# - Apache 2.4 on Alpine Linux
# - FastCGI proxy support for PHP-FPM
# - URL rewriting (mod_rewrite)
# - Compression (mod_deflate)
# - Caching headers (mod_expires)
# - Security headers
# - Configurable PHP-FPM backend via environment variable
#
# Usage:
#   Use this as a base image for PHP web applications
#   FROM <registry>/apache:2.4-alpine
#
# Environment Variables:
#   PHP_FPM_HOST   - PHP-FPM backend host (default: php-fpm)
#   PHP_FPM_PORT   - PHP-FPM backend port (default: 9000)
#   ARTIFACT_DIR   - Document root extraction target (default: /var/www/html)
#   ARTIFACT_OWNER - chown spec applied after extraction (default: 82:82,
#                    Alpine www-data; set to 33:33 when sharing the docroot
#                    with a Debian php-fpm sidecar)
#   ARTIFACT_FORCE - When 1, extract over a non-empty ARTIFACT_DIR (default: 0)
#
# Document root delivery (handled by /usr/local/bin/artifact-loader.sh):
#   External (default) - ARTIFACT_DIR is populated from outside the container
#                        (host bind, named volume, or shared volume from a
#                        sibling container). Loader is a no-op.
#   Artifact           - /run/artifact.tar.gz staged by host-side update.sh.
#                        Loader extracts into ARTIFACT_DIR, fixes ownership
#                        and perms, then exec's httpd.
#

FROM httpd:2.4-alpine3.24
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

# Labels
LABEL org.opencontainers.image.title="Generic Apache Proxy Base"
LABEL org.opencontainers.image.description="Apache 2.4 with PHP-FPM proxy support"

# PHP-FPM backend configuration (can be overridden)
ENV PHP_FPM_HOST=php-fpm
ENV PHP_FPM_PORT=9000

# Generic version string surfaced as X-Version response header.
# Override at runtime via compose env (e.g. APP_VERSION=${GIT_HASH}).
ENV APP_VERSION=unknown

# Optional artifact-loader configuration (see artifact-loader.sh).
ENV ARTIFACT_DIR=/var/www/html \
    ARTIFACT_OWNER=82:82 \
    ARTIFACT_FORCE=0

# Install curl for health checks and tini for proper signal handling.
# Note: Apache modules (mod_proxy, mod_proxy_fcgi, etc.) are already
# included in httpd:2.4-alpine image - they just need to be enabled
RUN apk add --no-cache curl tini \
    && rm -rf /var/cache/apk/* \
    && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

# Enable required Apache modules
RUN sed -i \
    -e 's/^#\(LoadModule .*mod_rewrite.so\)/\1/' \
    -e 's/^#\(LoadModule .*mod_proxy.so\)/\1/' \
    -e 's/^#\(LoadModule .*mod_proxy_fcgi.so\)/\1/' \
    -e 's/^#\(LoadModule .*mod_setenvif.so\)/\1/' \
    -e 's/^#\(LoadModule .*mod_headers.so\)/\1/' \
    -e 's/^#\(LoadModule .*mod_expires.so\)/\1/' \
    -e 's/^#\(LoadModule .*mod_deflate.so\)/\1/' \
    /usr/local/apache2/conf/httpd.conf

# Copy generic Apache proxy configuration
COPY proxy.conf /usr/local/apache2/conf/extra/proxy.conf

# Include proxy configuration in main config
RUN echo "Include conf/extra/proxy.conf" >> /usr/local/apache2/conf/httpd.conf

# Create log directory and mount target for the document root.
# The document root is normally provided at runtime as an external mount
# (host bind, named volume, or shared volume from a sibling container).
# No VOLUME directive — it would mask the mount.
RUN mkdir -p /usr/local/apache2/logs /var/www/html

# Optional artifact loader: extracts /run/artifact.tar.gz into ARTIFACT_DIR
# when present, otherwise no-ops and trusts the external mount.
COPY artifact-loader.sh /usr/local/bin/artifact-loader.sh
RUN chmod +x /usr/local/bin/artifact-loader.sh

# Expose HTTP port
EXPOSE 80

# Health check
HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
    CMD curl -f http://localhost/ || exit 1

# tini handles PID 1 signal forwarding so SIGTERM reaches httpd cleanly.
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/artifact-loader.sh"]
CMD ["httpd-foreground"]
