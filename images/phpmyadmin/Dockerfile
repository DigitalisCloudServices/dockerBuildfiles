FROM phpmyadmin:5.2.3-apache AS upstream

# phpMyAdmin 5.2.3, the latest release, bundles twig 3.11.3 and symfony/cache 5.4.46, which have
# known vulnerabilities. Both fixed versions are inside the ranges its composer.json allows, and its
# lock file holds every other package where it is. Remove this stage once a release bundles them.
# The optional libraries (PDF export, two-factor login) are development requirements in composer.json,
# so they are moved first, as phpMyAdmin's own release script does; otherwise --no-dev removes them.
# Platform requirements are phpMyAdmin's (PHP 8.3, in the final image), not this stage's.
FROM composer:2.11.4@sha256:e9b7acaf51666397cca0df2e570b7e1bf01a3bb8154737244025b6e215baaa0e AS libraries
COPY --from=upstream /var/www/html /app
RUN chmod -R u+w /app \
 && composer config platform.php 8.3.0 \
 && composer require --no-update --no-interaction --no-scripts --no-plugins \
      tecnickcom/tcpdf:^6.4.4 pragmarx/google2fa-qrcode:^2.1 'bacon/bacon-qr-code:^2.0 || ^3.0' \
      code-lts/u2f-php-server:^1.2 web-auth/webauthn-lib:^3.3.2 thecodingmachine/safe:1.3.3.1 \
 && composer update --no-dev --no-interaction --no-progress --no-scripts --no-plugins --prefer-dist \
      --optimize-autoloader \
      --ignore-platform-req='ext-*' \
      --with twig/twig:3.32.1 --with symfony/cache:5.4.59 twig/twig symfony/cache

FROM upstream
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN rm -rf /var/www/html/vendor
COPY --from=libraries --chmod=a=rX /app/vendor /var/www/html/vendor
COPY --from=libraries --chmod=444 /app/composer.lock /var/www/html/composer.lock

# The upstream entrypoint writes config.secret.inc.php at startup.
# Pre-create it with www-data ownership so the write succeeds whether the
# process is running as root or www-data.
RUN touch /etc/phpmyadmin/config.secret.inc.php && \
    chown www-data:www-data /etc/phpmyadmin/config.secret.inc.php && \
    chown www-data:www-data /etc/phpmyadmin/ && \
    find / -xdev -perm /6000 -type f -exec chmod a-s {} +
