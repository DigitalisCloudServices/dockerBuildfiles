#!/bin/bash
# Installs WordPress when the database is empty and applies the site's settings. No entrypoint
# calls it. Run it once the container is up, because WordPress's own entrypoint writes
# wp-config.php at the start:
#
#   docker exec <container> init-wordpress.sh
#
# Environment:
#   WORDPRESS_DB_HOST   Database as host or host:port (default: db)
#   WORDPRESS_PROTO, WORDPRESS_HOST   Site address (default: http, localhost)
#   WP_ADMIN_PASSWORD   Administrator's password; required for the first install
#   WP_ADMIN_USER, WP_ADMIN_EMAIL     Administrator (default: admin, admin@example.com)
#   WP_TITLE            Site title of a new install (default: WordPress)
#   WP_OPTIONS          Options to set on every run, one `name=value` per line
#   WP_PLUGINS_ENABLE   Plugins to activate, separated by commas (default: none)
#   WP_INIT_DIR         Directory with the site's own steps (default: /docker-init.d). Its *.sh
#                       files are sourced in name order at the end. A step that fails stops the
#                       script, which then exits non-zero.

set -e

log_info() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $1"; }
log_error() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $1" >&2; }

WP_ROOT="${ARTIFACT_DIR:-/var/www/html}"
_wp() { wp "$@" --allow-root --path="${WP_ROOT}"; }

log_info "Waiting for the database..."
_db="${WORDPRESS_DB_HOST:-db}"
[[ "${_db}" == *:* ]] || _db="${_db}:3306"
until (exec 3<> "/dev/tcp/${_db%:*}/${_db##*:}") 2>/dev/null; do
    sleep 2
done

mkdir -p "${WP_ROOT}"/wp-content/{uploads,plugins,cache}
chown -R www-data:www-data "${WP_ROOT}"/wp-content/{uploads,plugins,cache} 2>/dev/null || true
chmod 775 "${WP_ROOT}"/wp-content/{uploads,cache}

if ! _wp core is-installed 2>/dev/null; then
    log_info "Installing WordPress..."
    if [ -z "${WP_ADMIN_PASSWORD:-}" ]; then
        log_error "WP_ADMIN_PASSWORD is not set; WordPress is not installed."
        exit 1
    fi
    _wp core install --quiet \
        --url="${WORDPRESS_PROTO:-http}://${WORDPRESS_HOST:-localhost}" \
        --title="${WP_TITLE:-WordPress}" \
        --admin_user="${WP_ADMIN_USER:-admin}" \
        --admin_email="${WP_ADMIN_EMAIL:-admin@example.com}" \
        --skip-email
    # The password goes through the environment, never on a command line.
    # shellcheck disable=SC2016 # PHP, not shell
    WP_ADMIN_USER="${WP_ADMIN_USER:-admin}" WP_ADMIN_PASSWORD="${WP_ADMIN_PASSWORD}" _wp eval \
        '$u = get_user_by("login", getenv("WP_ADMIN_USER")); if (!$u) { exit(1); } wp_set_password(getenv("WP_ADMIN_PASSWORD"), $u->ID);'
    log_info "WordPress installed."
fi

_wp rewrite structure '/%postname%/'
_wp rewrite flush --hard

while IFS= read -r _option; do
    [ -n "${_option}" ] || continue
    if ! [[ "${_option}" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*= ]]; then
        log_error "WP_OPTIONS: '${_option}' is not name=value."
        exit 1
    fi
    _wp option update "${_option%%=*}" "${_option#*=}"
done <<< "${WP_OPTIONS:-}"

_failed=0
IFS=',' read -ra PLUGINS <<< "${WP_PLUGINS_ENABLE:-}"
for plugin in "${PLUGINS[@]}"; do
    plugin="${plugin//[[:space:]]/}"
    [ -n "${plugin}" ] || continue
    if ! _wp plugin is-installed "${plugin}" 2>/dev/null; then
        log_info "Plugin not installed, skipped: ${plugin}"
    elif _wp plugin is-active "${plugin}" 2>/dev/null; then
        log_info "Plugin already active: ${plugin}"
    elif _wp plugin activate "${plugin}"; then
        log_info "Plugin activated: ${plugin}"
    else
        log_error "Plugin could not be activated: ${plugin}"
        _failed=$((_failed + 1))
    fi
done

for _step in "${WP_INIT_DIR:-/docker-init.d}"/*.sh; do
    [ -f "${_step}" ] || continue
    log_info "Running ${_step}"
    # shellcheck source=/dev/null
    . "${_step}"
done

log_info "WordPress is ready; ${_failed} plugin(s) could not be activated."
