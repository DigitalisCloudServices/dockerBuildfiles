#!/usr/bin/env bats
# images/shared/wordpress/init-wordpress.sh: title, options, plugins and the site's own steps come
# from the environment, and nothing is set that was not asked for. wp is stubbed and logs its calls;
# a local listener stands for the database.
#
# Usage: bats tests/ci/test-wordpress-init.bats

INIT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)/images/shared/wordpress/init-wordpress.sh"

setup() {
    T="$BATS_TEST_TMPDIR"
    mkdir -p "$T/bin" "$T/www" "$T/steps"
    cat > "$T/bin/wp" << 'EOF'
#!/bin/bash
echo "$*" >> "$LOG"
case "$*" in
    "core is-installed"*) [[ -n "${INSTALLED:-}" ]] ;;
    "plugin is-installed absent"*) exit 1 ;;
    "plugin is-active running"*) ;;
    "plugin is-active"*) exit 1 ;;
    "plugin activate broken"*) exit 1 ;;
    *"option update readonly"*) exit 1 ;;
esac
EOF
    printf '#!/bin/sh\nexit 0\n' > "$T/bin/chown"
    chmod +x "$T"/bin/*
    python3 -c 'import http.server as h, sys
s = h.HTTPServer(("127.0.0.1", 0), h.BaseHTTPRequestHandler)
open(sys.argv[1], "w").write(str(s.server_port))
s.serve_forever()' "$T/port" 3>&- > /dev/null 2>&1 &
    DB_PID=$!
    while [[ ! -s "$T/port" ]]; do sleep 0.05; done
}

teardown() {
    kill "$DB_PID" 2> /dev/null || true
    wait "$DB_PID" 2> /dev/null || true
}

_init() {
    run env -u WP_TITLE -u WP_OPTIONS -u WP_PLUGINS_ENABLE LOG="$T/log" PATH="$T/bin:$PATH" ARTIFACT_DIR="$T/www" \
        WP_INIT_DIR="$T/steps" WORDPRESS_DB_HOST="127.0.0.1:$(cat "$T/port")" "$@" bash "$INIT"
}

@test "a new site gets the given title, and no option or plugin that was not asked for" {
    _init WP_ADMIN_PASSWORD=pw WP_TITLE="My Site" WORDPRESS_HOST=example.com WORDPRESS_PROTO=https
    [ "$status" -eq 0 ]
    grep -q -- "core install.*--url=https://example.com --title=My Site" "$T/log"
    [ "$(grep -cE "option update|plugin" "$T/log")" -eq 0 ]
    [ "$(grep -c "pw" "$T/log")" -eq 0 ]
    [ -d "$T/www/wp-content/uploads" ]
}

@test "a new site without WP_ADMIN_PASSWORD is not installed" {
    _init WP_TITLE=x
    [ "$status" -eq 1 ]
    [[ "$output" == *"WP_ADMIN_PASSWORD is not set"* ]]
    [ "$(grep -c "core install" "$T/log")" -eq 0 ]
}

@test "an installed site is not installed again; the title defaults to WordPress" {
    _init INSTALLED=1
    [ "$status" -eq 0 ]
    [ "$(grep -c "core install" "$T/log")" -eq 0 ]
    _init WP_ADMIN_PASSWORD=pw
    grep -q -- "--title=WordPress" "$T/log"
}

@test "WP_OPTIONS sets each line; a value may hold = and spaces" {
    _init INSTALLED=1 WP_OPTIONS=$'front_url=https://example.com/?a=b\n\nmotto=two words'
    [ "$status" -eq 0 ]
    grep -q "^option update front_url https://example.com/?a=b --allow-root" "$T/log"
    grep -q "^option update motto two words --allow-root" "$T/log"
}

@test "WP_OPTIONS: a line that is not name=value, and an option WordPress refuses, stop the script" {
    local bad
    for bad in "no value" "--skip-plugins=1" "=1"; do
        _init INSTALLED=1 WP_OPTIONS="$bad"
        [ "$status" -eq 1 ]
        [[ "$output" == *"'$bad' is not name=value"* ]]
    done
    _init INSTALLED=1 WP_OPTIONS="readonly=1"
    [ "$status" -ne 0 ]
}

@test "WP_PLUGINS_ENABLE: absent is skipped, active is left, a failure is reported" {
    _init INSTALLED=1 WP_PLUGINS_ENABLE="absent, running,fresh,,broken"
    [ "$status" -eq 0 ]
    [[ "$output" == *"not installed, skipped: absent"* ]]
    [[ "$output" == *"already active: running"* ]]
    [[ "$output" == *"Plugin activated: fresh"* ]]
    [[ "$output" == *"could not be activated: broken"* ]]
    [[ "$output" == *"1 plugin(s) could not be activated"* ]]
    [ "$(grep -cE "plugin activate (absent|running)" "$T/log")" -eq 0 ]
}

@test "the site's own steps run last, in order, and a failing step stops the script" {
    echo 'echo "step one"; _wp cache flush' > "$T/steps/10-one.sh"
    echo 'echo "step two"' > "$T/steps/20-two.sh"
    _init INSTALLED=1
    [ "$status" -eq 0 ]
    [[ "$output" == *"step one"*"step two"*"WordPress is ready"* ]]
    grep -q "^cache flush" "$T/log"
    echo 'false' > "$T/steps/15-fail.sh"
    _init INSTALLED=1
    [ "$status" -ne 0 ]
    [[ "$output" != *"step two"* ]]
}
