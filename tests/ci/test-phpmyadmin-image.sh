#!/usr/bin/env bash
# The phpMyAdmin image updates two bundled libraries (images/phpmyadmin/Dockerfile). This checks that
# the versions are in, that phpMyAdmin still renders its login page with them, and that every
# template compiles.
#
# Usage: IMAGE=<image> ./tests/ci/test-phpmyadmin-image.sh
set -uo pipefail

IMAGE="${IMAGE:-local/phpmyadmin:test}"
NAME="phpmyadmin-image-test-$$"
trap 'docker rm -fv "${NAME}" >/dev/null 2>&1' EXIT

FAIL=0
_pass() { echo "  [PASS] $1"; }
_fail() { echo "  [FAIL] $1"; FAIL=1; }

docker run -d --name "${NAME}" -e PMA_HOST=127.0.0.1 "${IMAGE}" >/dev/null || exit 1

page=""
for _ in $(seq 1 30); do
    page="$(docker exec "${NAME}" curl -fsS http://127.0.0.1/index.php 2>/dev/null)" && break
    sleep 1
done
if grep -q 'name="pma_username"' <<<"${page}"; then _pass "login page renders"; else _fail "no login form"; fi
if grep -qiE 'fatal error|uncaught|deprecated:|warning:' <<<"${page}"; then _fail "PHP errors on the login page"; else _pass "no PHP errors on the login page"; fi

# Everything upstream bundles must still be there, at the same version, apart from the two updates.
UPSTREAM="$(sed -n 's/^FROM \(phpmyadmin:[^ ]*\) AS upstream$/\1/p' "$(dirname "$0")/../../images/phpmyadmin/Dockerfile")"
# shellcheck disable=SC2016 # PHP variables, not the shell's
list='foreach (json_decode(file_get_contents("/var/www/html/vendor/composer/installed.json"), true)["packages"] as $p) echo $p["name"], " ", $p["version"], "\n";'
before="$(docker run --rm --entrypoint php "${UPSTREAM}" -r "${list}" | sort)"
after="$(docker exec "${NAME}" php -r "${list}" | sort)"
changed="$(diff <(echo "${before}") <(echo "${after}") | grep '^[<>]')"
echo "${changed}"
if [[ -n "${before}" && "$(grep '^>' <<<"${changed}")" == $'> symfony/cache v5.4.59\n> twig/twig v3.32.1' && "$(grep -c '^<' <<<"${changed}")" == 2 ]]; then
    _pass "only twig and symfony/cache differ from ${UPSTREAM}"
else
    _fail "bundled packages differ from ${UPSTREAM}"
fi

compiled="$(docker exec "${NAME}" php -r '
define("ROOT_PATH", "/var/www/html/"); define("PHPMYADMIN", true);
require ROOT_PATH . "libraries/constants.php"; require AUTOLOAD_FILE;
PhpMyAdmin\MoTranslator\Loader::loadFunctions();
$cfg = ["environment" => "production"];
$containerBuilder = PhpMyAdmin\Core::getContainerBuilder();
$twig = PhpMyAdmin\Template::getTwigEnvironment(null);
$n = 0;
foreach (new RecursiveIteratorIterator(new RecursiveDirectoryIterator(ROOT_PATH . "templates")) as $f) {
    if ($f->getExtension() !== "twig") continue;
    $twig->load(substr($f->getPathname(), strlen(ROOT_PATH . "templates/"))); $n++;
}
echo "templates ", $n, "\n";' 2>&1)"
if grep -qE '^templates [1-9][0-9]{2,}$' <<<"${compiled}"; then _pass "${compiled##*$'\n'} compile"; else _fail "templates: $(tail -5 <<<"${compiled}")"; fi

exit "${FAIL}"
