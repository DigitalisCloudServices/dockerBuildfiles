# WordPress Apache Container
#
# Built on the official WordPress Apache image (Debian). WP core lives in the
# image; application code (themes, plugins, mu-plugins) is delivered at runtime
# via the artifact-loader. Apache is preferred for WordPress when plugins rely
# on .htaccess rewrites.
#
# Pinned to the same WordPress + PHP version as wordpress-fpm (suffix differs:
# `-apache` is Debian-based, `-fpm-alpine` is Alpine).
#
# Delivery modes (handled by artifact-loader.sh):
#   Production: /run/artifact/artifact.tar.gz — named Docker volume (isolated)
#   Legacy:     /run/artifact.tar.gz          — file bind-mount (backwards compat)
#   Dev:        /run/artifact/                — bind-mounted source tree
#   Legacy GCS: ARTIFACT_CHANNEL / ARTIFACT_GIT_HASH, with GCS_BUCKET
#
# The scripts are shared by both WordPress images and live in images/shared/wordpress/.
#
# Artifact structure: paths are relative to the WordPress root (/var/www/html).

ARG WP_PHP_VERSION=7-php8.5-apache
FROM wordpress:${WP_PHP_VERSION}

LABEL org.opencontainers.image.title="WordPress Apache"
LABEL org.opencontainers.image.description="WordPress Apache with artifact-based deployment"

USER root
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

# igbinary: faster PHP serialisation for Redis object cache
# zstd:     fast compression for cached objects
# jq:       channel metadata parsing in legacy GCS mode
# openssl:  legacy GCS artifact decryption
# libfcgi-bin: cgi-fcgi (kept for parity with FPM tooling)
# hadolint ignore=DL3008,DL4006
RUN set -eux \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        ${PHPIZE_DEPS} \
        libzstd-dev \
        libzstd1 \
        jq \
        openssl \
        ca-certificates \
        curl \
    && pecl install --onlyreqdeps --force igbinary \
    && pecl install --onlyreqdeps --force zstd \
    && printf "yes\nno\nno\nno\n" | pecl install redis \
    && docker-php-ext-enable igbinary zstd redis \
    && echo "extension=redis" > /usr/local/etc/php/conf.d/docker-php-ext-redis.ini \
    && apt-get purge -y --auto-remove ${PHPIZE_DEPS} libzstd-dev \
    && rm -rf /var/lib/apt/lists/* /tmp/pear

# WP-CLI — pinned version with sha512 checksum verification
ENV WP_CLI_VERSION=2.12.0
RUN curl -fsSL "https://github.com/wp-cli/wp-cli/releases/download/v${WP_CLI_VERSION}/wp-cli-${WP_CLI_VERSION}.phar" \
        -o "/tmp/wp-cli-${WP_CLI_VERSION}.phar" \
    && curl -fsSL "https://github.com/wp-cli/wp-cli/releases/download/v${WP_CLI_VERSION}/wp-cli-${WP_CLI_VERSION}.phar.sha512" \
        -o "/tmp/wp-cli-${WP_CLI_VERSION}.phar.sha512" \
    && WPCLI_HASH="$(cat /tmp/wp-cli-${WP_CLI_VERSION}.phar.sha512)" \
    && printf '%s  wp-cli-%s.phar\n' "${WPCLI_HASH}" "${WP_CLI_VERSION}" \
           > /tmp/wp-cli-${WP_CLI_VERSION}.phar.sha512 \
    && (cd /tmp && sha512sum -c "wp-cli-${WP_CLI_VERSION}.phar.sha512") \
    && mv "/tmp/wp-cli-${WP_CLI_VERSION}.phar" /usr/local/bin/wp \
    && chmod +x /usr/local/bin/wp \
    && rm "/tmp/wp-cli-${WP_CLI_VERSION}.phar.sha512"

# Enable mod_rewrite for WordPress permalinks (.htaccess driven)
RUN a2enmod rewrite headers expires

COPY wordpress-apache/zz-hardening.conf /etc/apache2/conf-available/zz-hardening.conf
RUN a2enconf zz-hardening \
    && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

# Artifact extraction root — always the WordPress web root.
ENV ARTIFACT_DIR=/var/www/html

COPY shared/wordpress/artifact-loader.sh           /usr/local/bin/artifact-loader.sh
COPY shared/wordpress/docker-entrypoint-wrapper.sh /docker-entrypoint-wrapper.sh
# Optional helpers that no entrypoint calls: site setup, and constants from the environment.
COPY shared/wordpress/init-wordpress.sh /usr/local/bin/init-wordpress.sh
COPY shared/wordpress/env-config.php    /usr/local/share/wordpress/env-config.php

RUN chmod +x \
        /usr/local/bin/artifact-loader.sh \
        /docker-entrypoint-wrapper.sh \
        /usr/local/bin/init-wordpress.sh

EXPOSE 80

HEALTHCHECK --interval=30s --timeout=10s --start-period=120s --retries=3 \
    CMD curl -fsS http://localhost/ -o /dev/null \
        || curl -fsS http://localhost/wp-admin/install.php -o /dev/null \
        || exit 1

# artifact-loader → docker-entrypoint-wrapper (CA cert) → docker-entrypoint.sh (wp-config) → apache2-foreground
ENTRYPOINT ["/usr/local/bin/artifact-loader.sh"]
CMD ["/docker-entrypoint-wrapper.sh", "apache2-foreground"]
