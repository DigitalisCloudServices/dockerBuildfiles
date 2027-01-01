#!/bin/sh
set -eu

template=/etc/nginx/edge/edge.conf.template
out_dir=/var/cache/nginx/edge
out="${out_dir}/edge.conf"

: "${NGINX_LIMIT_ENABLED:=true}"
: "${NGINX_LIMIT_GENERAL_RATE:=50r/s}"
: "${NGINX_LIMIT_GENERAL_BURST:=200}"
: "${NGINX_LIMIT_LOGIN_RATE:=20r/m}"
: "${NGINX_LIMIT_LOGIN_BURST:=20}"
: "${NGINX_HSTS=max-age=31536000; includeSubDomains}"
: "${NGINX_CSP=frame-ancestors 'self'}"
: "${NGINX_CSP_REPORT_ONLY=default-src 'self'; base-uri 'self'; object-src 'none'; frame-ancestors 'self'; form-action 'self'; img-src 'self' data: https:; font-src 'self' data:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'}"
: "${NGINX_FRAME_OPTIONS=SAMEORIGIN}"
: "${NGINX_REFERRER_POLICY=strict-origin-when-cross-origin}"
: "${NGINX_PERMISSIONS_POLICY=camera=(), microphone=(), geolocation=(), usb=()}"
export NGINX_LIMIT_GENERAL_RATE NGINX_LIMIT_GENERAL_BURST NGINX_LIMIT_LOGIN_RATE NGINX_LIMIT_LOGIN_BURST \
    NGINX_HSTS NGINX_CSP NGINX_CSP_REPORT_ONLY NGINX_FRAME_OPTIONS NGINX_REFERRER_POLICY NGINX_PERMISSIONS_POLICY

mkdir -p "${out_dir}"
envsubst '${NGINX_LIMIT_GENERAL_RATE} ${NGINX_LIMIT_GENERAL_BURST} ${NGINX_LIMIT_LOGIN_RATE} ${NGINX_LIMIT_LOGIN_BURST} ${NGINX_HSTS} ${NGINX_CSP} ${NGINX_CSP_REPORT_ONLY} ${NGINX_FRAME_OPTIONS} ${NGINX_REFERRER_POLICY} ${NGINX_PERMISSIONS_POLICY}' \
    < "${template}" > "${out}.tmp"
if [ "${NGINX_LIMIT_ENABLED}" = "false" ]; then
    sed -i '/^limit_req zone=/d' "${out}.tmp"
fi
mv "${out}.tmp" "${out}"
echo "$(basename "$0"): rendered ${out} (rate limiting: ${NGINX_LIMIT_ENABLED})"
