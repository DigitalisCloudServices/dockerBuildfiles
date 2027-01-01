#!/bin/sh
# Artifact loader of the WordPress images (wordpress-fpm and wordpress-apache).
#
# Delivery modes (checked in priority order):
#   1. /run/artifact/artifact.tar.gz  Production: named Docker volume (isolated per-service)
#   2. /run/artifact.tar.gz           Production: legacy file bind-mount (backwards compat)
#   3. /run/artifact/                 Dev: bind-mounted source tree (no artifact.tar.gz inside)
#   4. SKIP_ARTIFACT_DOWNLOAD         Skip entirely (testing / shell access)
#   5. ARTIFACT_CHANNEL / ARTIFACT_GIT_HASH  Legacy: download from Google Cloud Storage, with
#                                     signature check and decryption; GCS_BUCKET names the bucket
#
# ARTIFACT_DIR defaults to /var/www/html. Artifacts are structured relative to
# the WordPress root — a wp-content overlay includes wp-content/ as a prefix,
# so ARTIFACT_DIR never needs to be overridden per project.

set -e

ARTIFACT_DIR="${ARTIFACT_DIR:-/var/www/html}"
RETRY_BACKOFF=30

_ts()   { date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date; }
_log()  { echo "  [artifact-loader] [$(_ts)] $*"; }
_fail() {
    echo "FATAL [artifact-loader]: $*" >&2
    sleep "${RETRY_BACKOFF}"
    exit 1
}

# ── Mode 1: named volume (artifact.tar.gz inside /run/artifact/) ──────────────

if [ -f /run/artifact/artifact.tar.gz ]; then
    _log "Named-volume artifact at /run/artifact/artifact.tar.gz."
    mkdir -p "${ARTIFACT_DIR}"
    # --strip-components=1: encrypt.sh packs as -C $(dirname SRC) $(basename SRC),
    # so the archive has one top-level wrapper dir (e.g. "backend/") to strip.
    tar xzf /run/artifact/artifact.tar.gz --no-same-owner --strip-components=1 -C "${ARTIFACT_DIR}/"

    _GIT_HASH=""
    if tar tzf /run/artifact/artifact.tar.gz 2>/dev/null | grep -q 'manifest\.json'; then
        _GIT_HASH="$(tar xzf /run/artifact/artifact.tar.gz -O manifest.json 2>/dev/null \
            | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('git_hash') or '')" \
            2>/dev/null || true)"
    fi
    export GIT_HASH="${BUILD_GIT_HASH:-${_GIT_HASH}}"
    [ -n "${GIT_HASH}" ] && _log "Build hash: $(echo "${GIT_HASH}" | cut -c1-12)..."

    _log "Artifact ready (named volume) — exec'ing entrypoint..."
    exec "$@"
fi

# ── Mode 2: legacy file bind-mount (backwards compat) ────────────────────────

if [ -f /run/artifact.tar.gz ]; then
    _log "Host-staged artifact at /run/artifact.tar.gz — legacy mode."
    mkdir -p "${ARTIFACT_DIR}"
    tar xzf /run/artifact.tar.gz --no-same-owner --strip-components=1 -C "${ARTIFACT_DIR}/"

    _GIT_HASH=""
    if tar tzf /run/artifact.tar.gz 2>/dev/null | grep -q 'manifest\.json'; then
        _GIT_HASH="$(tar xzf /run/artifact.tar.gz -O manifest.json 2>/dev/null \
            | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('git_hash') or '')" \
            2>/dev/null || true)"
    fi
    export GIT_HASH="${BUILD_GIT_HASH:-${_GIT_HASH}}"
    [ -n "${GIT_HASH}" ] && _log "Build hash: $(echo "${GIT_HASH}" | cut -c1-12)..."

    _log "Artifact ready (legacy) — exec'ing entrypoint..."
    exec "$@"
fi

# ── Mode 3: dev bind-mount (source tree — no artifact.tar.gz inside) ─────────

if [ -d /run/artifact ]; then
    _log "Directory artifact at /run/artifact — dev mode."
    mkdir -p "${ARTIFACT_DIR}"
    cp -r /run/artifact/. "${ARTIFACT_DIR}/"
    export GIT_HASH="${BUILD_GIT_HASH:-dev}"
    _log "Artifact ready (dev) — exec'ing entrypoint..."
    exec "$@"
fi

# ── Mode 4: skip flag ─────────────────────────────────────────────────────────

if [ "${SKIP_ARTIFACT_DOWNLOAD:-false}" = "true" ]; then
    _log "SKIP_ARTIFACT_DOWNLOAD set — skipping artifact download."
    exec "$@"
fi

# ── Mode 5: legacy GCS download ──────────────────────────────────────────────

ARTIFACT_TYPE="wordpress"
TEMP_DIR="/tmp/artifact-download"
CACHE_DIR="${ARTIFACT_CACHE_DIR:-/var/cache/artifacts}"
MAX_CACHED_VERSIONS=3

echo "============================================"
echo "  WordPress Artifact Loader — GCS mode"
echo "============================================"

if [ -n "${ARTIFACT_GIT_HASH:-}" ]; then
    _log "Manual pin: ${ARTIFACT_GIT_HASH}"
    RESOLVED_GIT_HASH="$ARTIFACT_GIT_HASH"
    [ -n "${GCS_BUCKET:-}${ARTIFACT_URL:-}" ] || _fail "GCS_BUCKET is not set. Name the bucket that holds the artifact."
elif [ -n "${ARTIFACT_CHANNEL:-}" ]; then
    _log "Fetching channel metadata: ${ARTIFACT_CHANNEL}"
    [ -n "${GCS_BUCKET:-}" ] || _fail "GCS_BUCKET is not set. Name the bucket that holds the channel metadata."
    CHANNEL_URL="https://storage.googleapis.com/${GCS_BUCKET}/channels/${ARTIFACT_CHANNEL}-latest.json"
    mkdir -p "$TEMP_DIR"
    curl -fsSL --retry 3 --retry-delay 2 "${CHANNEL_URL}" -o "${TEMP_DIR}/channel.json" \
        || _fail "Failed to download channel metadata from: ${CHANNEL_URL}"
    RESOLVED_GIT_HASH=$(jq -r ".${ARTIFACT_TYPE}_git_hash // empty" "${TEMP_DIR}/channel.json") \
        || _fail "jq not available or field missing"
    [ -n "$RESOLVED_GIT_HASH" ] || _fail "Channel metadata missing '${ARTIFACT_TYPE}_git_hash'"
    _log "Resolved: ${RESOLVED_GIT_HASH} from channel ${ARTIFACT_CHANNEL}"
else
    _fail "No artifact provided. Expected /run/artifact/artifact.tar.gz (named volume), /run/artifact.tar.gz (legacy), /run/artifact/ (dev), SKIP_ARTIFACT_DOWNLOAD=true, or ARTIFACT_CHANNEL / ARTIFACT_GIT_HASH (legacy GCS)."
fi

export ARTIFACT_GIT_HASH="$RESOLVED_GIT_HASH"

ARTIFACT_URL="${ARTIFACT_URL:-https://storage.googleapis.com/${GCS_BUCKET:-}/${ARTIFACT_TYPE}/${RESOLVED_GIT_HASH}.tar.gz.enc}"

SECRETS_DIR="/run/secrets"
AES_KEY_FILE="${SECRETS_DIR}/artifact_aes_key"
PUBLIC_KEY_FILE="${SECRETS_DIR}/artifact_signing_public_key"
[ -f "$AES_KEY_FILE" ]    || _fail "Docker secret not found: artifact_aes_key"
[ -f "$PUBLIC_KEY_FILE" ] || _fail "Docker secret not found: artifact_signing_public_key"
ARTIFACT_SIGNING_PUBLIC_KEY=$(cat "$PUBLIC_KEY_FILE")

mkdir -p "$TEMP_DIR" "$CACHE_DIR" "$ARTIFACT_DIR"
cd "$TEMP_DIR"

CACHE_KEY="${RESOLVED_GIT_HASH}.tar.gz.enc"
CACHED_ARTIFACT="${CACHE_DIR}/${CACHE_KEY}"

if [ -f "$CACHED_ARTIFACT" ]; then
    _log "Cache hit: ${CACHE_KEY}"
    cp "$CACHED_ARTIFACT" artifact.tar.gz.enc
else
    _log "Downloading artifact..."
    curl -fsSL --retry 3 --retry-delay 5 "${ARTIFACT_URL}" -o artifact.tar.gz.enc \
        || _fail "Failed to download: ${ARTIFACT_URL}"
    cp artifact.tar.gz.enc "$CACHED_ARTIFACT"
    # Prune old cached versions
    ls -1t "${CACHE_DIR}"/*.tar.gz.enc 2>/dev/null | tail -n +$((MAX_CACHED_VERSIONS + 1)) | xargs rm -f 2>/dev/null || true
fi

tar -xzf artifact.tar.gz.enc
for f in manifest.json payload.enc; do
    [ -f "$f" ] || _fail "Invalid artifact — missing: $f"
done

# ── Signature verification ───────────────────────────────────────────────────
# POSIX-sh port of verify_signatures in images/fastapi/decrypt.sh; both must
# accept exactly the same bundles.
# Every PEM public key in artifact_signing_public_key must verify (no downgrade):
#   ML-DSA-87             signature.ml-dsa-87.sig   over manifest.json (OpenSSL 3.5+)
#   ECDSA P-384 / SHA-384 signature.ecdsa-p384.sig  over manifest.json
#   RSA / SHA-256         signature.sig             over payload.enc (deprecated)
# ML-DSA and ECDSA bind the payload through manifest payload_sha384.
# Runs in the directory holding the extracted bundle.

_split_public_keys() {
    printf '%s\n' "$1" | awk -v dir="$2" '
        /-----BEGIN PUBLIC KEY-----/ { n++; f = dir "/pubkey." n ".pem" }
        f { print > f }
        /-----END PUBLIC KEY-----/ { close(f); f = "" }
        END { print n + 0 }'
}

_key_kind() {
    _kk_text="$(openssl pkey -pubin -in "$1" -noout -text_pub 2>/dev/null)" || {
        echo "unsupported: unreadable public key (ML-DSA needs OpenSSL 3.5 or later)"
        return 0
    }
    _kk_first="$(printf '%s\n' "$_kk_text" | head -1)"
    case "$_kk_first" in
        "ML-DSA-87 Public-Key:"*) echo "ml-dsa-87"; return 0 ;;
    esac
    if printf '%s\n' "$_kk_text" | grep -q "ASN1 OID: secp384r1"; then
        echo "ecdsa-p384"
    elif printf '%s\n' "$_kk_text" | grep -q "^Modulus:"; then
        echo "rsa"
    else
        echo "unsupported: ${_kk_first}"
    fi
}

_verify_one() {
    case "$1" in
        ml-dsa-87)  _vo_sig="signature.ml-dsa-87.sig";  _vo_name="ML-DSA-87" ;;
        ecdsa-p384) _vo_sig="signature.ecdsa-p384.sig"; _vo_name="ECDSA P-384" ;;
        rsa)        _vo_sig="signature.sig";            _vo_name="RSA" ;;
    esac
    [ -f "$_vo_sig" ] || {
        echo "FATAL [artifact-loader]: ${_vo_name} key configured but bundle has no ${_vo_sig}" >&2
        return 1
    }
    case "$1" in
        ml-dsa-87)  openssl pkeyutl -verify -pubin -inkey "$2" -rawin -in manifest.json -sigfile "$_vo_sig" >/dev/null 2>&1 ;;
        ecdsa-p384) openssl dgst -sha384 -verify "$2" -signature "$_vo_sig" manifest.json >/dev/null 2>&1 ;;
        rsa)        openssl dgst -sha256 -verify "$2" -signature "$_vo_sig" payload.enc >/dev/null 2>&1 ;;
    esac || {
        echo "FATAL [artifact-loader]: $1 signature verification FAILED" >&2
        return 1
    }
    _log "$1 signature OK."
}

# _verify_signatures <empty scratch dir for the split public keys>
_verify_signatures() {
    _vs_count="$(_split_public_keys "$ARTIFACT_SIGNING_PUBLIC_KEY" "$1")"
    [ "$_vs_count" -gt 0 ] || {
        echo "FATAL [artifact-loader]: artifact_signing_public_key holds no PEM public key" >&2
        return 1
    }
    _vs_kinds=" "
    _vs_i=1
    while [ "$_vs_i" -le "$_vs_count" ]; do
        _vs_key="$1/pubkey.${_vs_i}.pem"
        _vs_kind="$(_key_kind "$_vs_key")"
        case "$_vs_kind" in
            unsupported:*)
                echo "FATAL [artifact-loader]: signing public key ${_vs_i} is not supported (${_vs_kind#unsupported: })" >&2
                return 1
                ;;
        esac
        _verify_one "$_vs_kind" "$_vs_key" || return 1
        _vs_kinds="${_vs_kinds}${_vs_kind} "
        _vs_i=$((_vs_i + 1))
    done
    case "$_vs_kinds" in
        *" ml-dsa-87 "* | *" ecdsa-p384 "*)
            _vs_expected="$(jq -r '.payload_sha384 // empty' manifest.json 2>/dev/null || true)"
            _vs_actual="$(openssl dgst -sha384 -r payload.enc | awk '{print $1}')"
            [ -n "$_vs_expected" ] || {
                echo "FATAL [artifact-loader]: signed manifest has no payload_sha384" >&2
                return 1
            }
            [ "$_vs_actual" = "$_vs_expected" ] || {
                echo "FATAL [artifact-loader]: payload_sha384 mismatch — expected ${_vs_expected}, got ${_vs_actual}" >&2
                return 1
            }
            _log "SHA-384 payload hash OK."
            ;;
    esac
    case "$_vs_kinds" in
        *" ml-dsa-87 "*) ;;
        *)
            echo "  WARNING [artifact-loader]: no ML-DSA-87 (post-quantum) signing key configured — RSA/ECDSA-only verification is deprecated." >&2
            echo "           Append the ML-DSA-87 and ECDSA P-384 public keys to the signing public key file." >&2
            ;;
    esac
}

_log "Verifying signatures..."
rm -rf "${TEMP_DIR}/pubkeys"
mkdir -p "${TEMP_DIR}/pubkeys"
_verify_signatures "${TEMP_DIR}/pubkeys" || _fail "Signature verification FAILED"

if command -v jq > /dev/null 2>&1; then
    EXPECTED_CHECKSUM=$(jq -r '.payload_checksum // .payload.checksum_sha256 // empty' manifest.json)
    if [ -n "${EXPECTED_CHECKSUM}" ]; then
        _log "Verifying checksum..."
        ACTUAL_CHECKSUM=$(sha256sum payload.enc | awk '{print $1}')
        [ "$EXPECTED_CHECKSUM" = "$ACTUAL_CHECKSUM" ] || _fail "Checksum mismatch"
        _log "Checksum OK."
    fi
fi

_log "Decrypting artifact..."
openssl enc -aes-256-cbc -d -pbkdf2 -iter 100000 \
    -in payload.enc -out artifact.tar.gz \
    -pass "file:${AES_KEY_FILE}" 2>/dev/null \
    || _fail "Decryption failed"

_log "Extracting to ${ARTIFACT_DIR}..."
tar -xzf artifact.tar.gz -C "$ARTIFACT_DIR"

mkdir -p "${ARTIFACT_DIR}/wp-content/uploads"
export GIT_HASH="${ARTIFACT_GIT_HASH}"

rm -rf "$TEMP_DIR"
_log "WordPress artifact loaded (GCS). git_hash=$(echo "${GIT_HASH}" | cut -c1-12)..."

exec "$@"
