# Generic PHP-FPM Base Container
# Provides PHP 8.5 with common extensions for any PHP application
#
# Features:
# - PHP 8.5 FPM on Alpine Linux
# - Common PHP extensions (gd, mysqli, zip, redis, imagick)
# - OPcache optimization
# - Health check endpoint
# - Security-hardened configuration
#
# Usage:
#   Use this as a base image for PHP applications
#   FROM <registry>/php-fpm:8.5-alpine

ARG PHP_BASE_IMAGE=php:8.5-fpm-alpine3.24

FROM ${PHP_BASE_IMAGE} AS build

ARG PECL_REDIS_VERSION=6.3.0
ARG PECL_IMAGICK_VERSION=3.8.1

RUN apk add --no-cache \
    $PHPIZE_DEPS \
    freetype-dev \
    libpng-dev \
    libjpeg-turbo-dev \
    libwebp-dev \
    libzip-dev \
    imagemagick-dev

RUN docker-php-ext-configure gd \
    --with-freetype \
    --with-jpeg \
    --with-webp \
    && docker-php-ext-install -j"$(nproc)" \
    gd \
    mysqli \
    zip \
    exif \
    && docker-php-ext-enable \
    gd \
    mysqli \
    zip \
    exif

RUN pecl install --onlyreqdeps --force "redis-${PECL_REDIS_VERSION}" \
    && pecl install "imagick-${PECL_IMAGICK_VERSION}" \
    && docker-php-ext-enable redis imagick \
    && rm -rf /tmp/pear

FROM ${PHP_BASE_IMAGE}
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

# Labels
LABEL org.opencontainers.image.title="Generic PHP-FPM Base"
LABEL org.opencontainers.image.description="PHP-FPM 8.5 with common extensions for PHP applications"

# PHP environment defaults (can be overridden)
ENV PHP_OPCACHE_MAX_FILES=20000
ENV PHP_REALPATH_SIZE=5M
ENV PHP_REALPATH_TTL=3600
ENV PHP_OPCACHE_VALIDATE_TIMESTAMPS=1
ENV PHP_OPCACHE_REVALIDATE_FREQ=2
ENV PHP_SESSION_COOKIE_SECURE=0
ENV PHP_OPCACHE_ENABLE=1
ENV PHP_OPCACHE_MEMORY_CONSUMPTION=256
ENV PHP_OPCACHE_MAX_ACCELERATED_FILES=20000
ENV PHP_MEMORY_LIMIT=256M
ENV PHP_MAX_EXECUTION_TIME=300
ENV PHP_UPLOAD_MAX_FILESIZE=64M
ENV PHP_POST_MAX_SIZE=64M
ENV PHP_UPLOAD_LIMIT=64M
ENV PHP_POST_LIMIT=64M

# Optional artifact-loader configuration (see artifact-loader.sh).
# Triggered only when /run/artifact.tar.gz is staged by host-side update.sh;
# otherwise the loader is a no-op and the document root is taken from whatever
# external mount is provided (host bind, named volume, or shared volume from a
# sibling container such as apache).
ENV ARTIFACT_DIR=/var/www/html \
    ARTIFACT_OWNER=82:82 \
    ARTIFACT_FORCE=0

RUN apk add --no-cache \
    curl \
    openssl \
    ca-certificates \
    jq \
    mariadb-client \
    less \
    bash \
    fcgi \
    freetype \
    libpng \
    libjpeg-turbo \
    libwebp \
    libzip \
    imagemagick \
    imagemagick-jpeg \
    imagemagick-webp

COPY --from=build /usr/local/lib/php/extensions/ /usr/local/lib/php/extensions/
COPY --from=build /usr/local/etc/php/conf.d/ /usr/local/etc/php/conf.d/

# Copy PHP configuration
COPY php-custom.ini $PHP_INI_DIR/conf.d/php-custom.ini

# Copy FPM pool configuration
COPY www.conf /usr/local/etc/php-fpm.d/www.conf

# Health check for PHP-FPM
# Check if PHP-FPM is accepting connections on port 9000
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD php-fpm-healthcheck || exit 1

# Create simple healthcheck script
RUN echo '#!/bin/sh' > /usr/local/bin/php-fpm-healthcheck \
    && echo 'SCRIPT_NAME=/ping SCRIPT_FILENAME=/ping REQUEST_METHOD=GET cgi-fcgi -bind -connect 127.0.0.1:9000 | grep -q "pong"' >> /usr/local/bin/php-fpm-healthcheck \
    && chmod +x /usr/local/bin/php-fpm-healthcheck

# Expose PHP-FPM port (internal only, not published)
EXPOSE 9000

# Optional artifact loader: extracts /run/artifact.tar.gz into ARTIFACT_DIR
# when present, otherwise no-ops and trusts the external mount.
COPY artifact-loader.sh /usr/local/bin/artifact-loader.sh
RUN chmod +x /usr/local/bin/artifact-loader.sh \
    && find / -xdev -type f -perm /6000 -exec chmod a-s {} +

# NOTE: We intentionally do NOT set `USER www-data` here.
#
# The php-fpm master process runs as root so the artifact-loader entrypoint
# can chown the extracted document root to ARTIFACT_OWNER. This matches the
# upstream php:8.5-fpm-alpine default — the master is supposed to be root.
#
# Privilege drop happens inside php-fpm itself: the `user = www-data` and
# `group = www-data` directives in www.conf cause the master to fork worker
# processes as uid 82, so the request-handling surface (where user code
# actually executes) remains unprivileged.
#
# If a deployment forbids root in containers entirely, restore the directive
# below — the loader's chown step will become a no-op (tar's --no-same-owner
# already produces uid-82-owned files when the master runs as www-data).
#USER www-data

# Start PHP-FPM in foreground via the artifact loader.
ENTRYPOINT ["/usr/local/bin/artifact-loader.sh"]
CMD ["php-fpm", "-F"]
