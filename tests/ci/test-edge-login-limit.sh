#!/usr/bin/env bash
# The login rate limit must key every path PHP answers with wp-login.php or xmlrpc.php, including
# one with PATH_INFO after the script name, and nothing else.
#
# Usage: ./tests/ci/test-edge-login-limit.sh

set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
FAIL=0
_check() { # template uri expected(yes|no)
    local got=no
    grep -qiE -- "$pattern" <<<"$2" && got=yes
    if [[ "$got" == "$3" ]]; then echo "  [PASS] $1: $2 limited=$3"; else echo "  [FAIL] $1: $2 limited=$got"; FAIL=1; fi
}

for template in images/*/edge.conf.template; do
    # The regex of the one map entry that names wp-login, without nginx's "~* prefix.
    pattern="$(sed -n 's/^ *"~\*\(.*wp-login.*\)" \$edge_client;$/\1/p' "$template")"
    [[ -n "$pattern" ]] || { echo "  [FAIL] $template: login map entry not found"; FAIL=1; continue; }
    for uri in /wp-login.php /WP-Login.php /blog/wp-login.php /xmlrpc.php /wp-login.php/ /wp-login.php/x /xmlrpc.php/a/b; do
        _check "$template" "$uri" yes
    done
    for uri in / /wp-login /wp-login.phpx /index.php /my-wp-login.php; do
        _check "$template" "$uri" no
    done
done
exit "$FAIL"
