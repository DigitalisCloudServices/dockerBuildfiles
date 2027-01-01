<?php
/*
 * Optional: WordPress constants from the environment. Load it from WORDPRESS_CONFIG_EXTRA or from
 * your own wp-config.php, before wp-settings.php:
 *
 *   require '/usr/local/share/wordpress/env-config.php';
 *
 * PHP_WORDPRESS_DEFINE_<NAME>=<value> defines the constant <NAME>, unless it is already defined.
 * PHP_WORDPRESS_<KEY> sets one of WordPress's eight keys and salts.
 *
 * A key that is neither defined nor set stops the request. It is never made up here: a value
 * derived from the host name or the browser can be guessed, and with it a login cookie can be
 * forged. The wp-config.php that the WordPress image writes already holds random keys, so with it
 * nothing needs to be set.
 */

foreach ($_SERVER as $name => $value) {
    if (is_string($value) && str_starts_with($name, 'PHP_WORDPRESS_DEFINE_')) {
        $name = substr($name, strlen('PHP_WORDPRESS_DEFINE_'));
        defined($name) || define($name, $value);
    }
}

foreach (['AUTH_KEY', 'SECURE_AUTH_KEY', 'LOGGED_IN_KEY', 'NONCE_KEY',
          'AUTH_SALT', 'SECURE_AUTH_SALT', 'LOGGED_IN_SALT', 'NONCE_SALT'] as $name) {
    if (defined($name)) {
        continue;
    }
    $value = getenv('PHP_WORDPRESS_' . $name);
    if ($value === false || strlen($value) < 32) {
        http_response_code(500);
        error_log("env-config.php: PHP_WORDPRESS_$name is not set or is shorter than 32 characters; refusing to run with a weak key.");
        exit(1);
    }
    define($name, $value);
}
unset($name, $value);
