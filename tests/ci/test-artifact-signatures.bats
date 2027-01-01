#!/usr/bin/env bats
# Artifact signature verification: ML-DSA-87, ECDSA P-384 and legacy RSA keys,
# alone and combined, with real keys and signatures.
#
# Covers images/fastapi/decrypt.sh and the POSIX-sh verifier in
# images/shared/wordpress/artifact-loader.sh. Bundles are built by
# _sign_bundle to the format that decrypt.sh describes. ML-DSA tests skip where OpenSSL is older
# than 3.5 (e.g. ubuntu-latest CI).
#
# Usage: bats tests/ci/test-artifact-signatures.bats

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
DECRYPT="${REPO_ROOT}/images/fastapi/decrypt.sh"
WP_LOADER="${REPO_ROOT}/images/shared/wordpress/artifact-loader.sh"

setup_file() {
    local k="$BATS_FILE_TMPDIR/keys"
    mkdir -p "$k"
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 -out "$k/ec.key" 2> /dev/null
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$k/ec256.key" 2> /dev/null
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$k/rsa.key" 2> /dev/null
    openssl genpkey -algorithm ML-DSA-87 -out "$k/ml.key" 2> /dev/null || true
    local n
    for n in ec ec256 rsa ml; do
        [[ -f "$k/$n.key" ]] && openssl pkey -in "$k/$n.key" -pubout -out "$k/$n.pub"
    done
    openssl rand -base64 32 > "$k/aes.b64"
    return 0
}

_k() { echo "$BATS_FILE_TMPDIR/keys/$1"; }
_need_mldsa() { [[ -f "$(_k ml.pub)" ]] || skip "OpenSSL here has no ML-DSA (needs 3.5+)"; }
_need_aesgcm() { python3 -c 'import cryptography' 2> /dev/null || skip "python3 cryptography not installed"; }

# _sign_bundle <signers...>  — signers: rsa ecdsa mldsa. Prints the bundle path.
# The payload is format v1 (AES-256-CBC, openssl enc) unless FORMAT=2
# (AES-256-GCM, as encrypt.sh writes). BAD_SHA384=1 writes a wrong
# payload_sha384; NO_SHA384=1 omits it.
_sign_bundle() {
    local d="$BATS_TEST_TMPDIR/b$RANDOM" s sha256 sha384 sha384_field fmt="${FORMAT:-1}"
    mkdir -p "$d/src" "$d/bundle"
    echo "hello" > "$d/src/app.txt"
    tar czf "$d/payload.tar.gz" -C "$d/src" app.txt
    if [[ "$fmt" == 2 ]]; then
        ARTIFACT_AES_KEY="$(cat "$(_k aes.b64)")" python3 - "$d/payload.tar.gz" "$d/bundle/payload.enc" << 'PYEOF'
import base64, hashlib, os, sys
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
master = base64.b64decode(os.environ['ARTIFACT_AES_KEY'])
salt, nonce = os.urandom(32), os.urandom(12)
key = hashlib.pbkdf2_hmac('sha256', master, salt, 600000, dklen=32)
data = open(sys.argv[1], 'rb').read()
open(sys.argv[2], 'wb').write(salt + nonce + AESGCM(key).encrypt(nonce, data, None))
PYEOF
    else
        base64 -d < "$(_k aes.b64)" > "$d/aes.key"
        openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -pass "file:$d/aes.key" \
            -in "$d/payload.tar.gz" -out "$d/bundle/payload.enc"
    fi
    sha256="$(openssl dgst -sha256 -r "$d/bundle/payload.enc" | awk '{print $1}')"
    sha384="$(openssl dgst -sha384 -r "$d/bundle/payload.enc" | awk '{print $1}')"
    [[ "${BAD_SHA384:-}" == 1 ]] && sha384="$(printf '0%.0s' {1..96})"
    sha384_field="\"payload_sha384\":\"${sha384}\","
    [[ "${NO_SHA384:-}" == 1 ]] && sha384_field=""
    printf '{"git_hash":"abc123","payload_checksum":"%s",%s"encryption":{"format_version":%s}}' \
        "$sha256" "$sha384_field" "$fmt" > "$d/bundle/manifest.json"
    for s in "$@"; do
        case "$s" in
            rsa) openssl dgst -sha256 -sign "$(_k rsa.key)" -out "$d/bundle/signature.sig" "$d/bundle/payload.enc" ;;
            ecdsa) openssl dgst -sha384 -sign "$(_k ec.key)" -out "$d/bundle/signature.ecdsa-p384.sig" "$d/bundle/manifest.json" ;;
            mldsa) openssl pkeyutl -sign -rawin -inkey "$(_k ml.key)" -in "$d/bundle/manifest.json" \
                -out "$d/bundle/signature.ml-dsa-87.sig" ;;
        esac
    done
    tar czf "$d/bundle.tar.gz" -C "$d/bundle" .
    echo "$d/bundle.tar.gz"
}

# _verify <bundle> <pubkey files...>  — runs decrypt.sh (full decrypt + extract).
_verify() {
    local bundle="$1"
    shift
    ARTIFACT_AES_KEY="$(cat "$(_k aes.b64)")" ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "$@")" \
        run bash "$DECRYPT" --bundle "$bundle" --out "$BATS_TEST_TMPDIR/out"
}

# _wp_verify <bundle> <pubkey files...>  — runs the wordpress loader's
# signature functions under dash/sh in the extracted bundle directory.
_wp_verify() {
    local bundle="$1" d="$BATS_TEST_TMPDIR/wp$RANDOM" lib sh
    shift
    mkdir -p "$d/bundle" "$d/keys"
    tar xzf "$bundle" -C "$d/bundle"
    lib="$d/verify-lib.sh"
    sed -n '/^_split_public_keys() {/,/^_log "Verifying signatures..."/p' "$WP_LOADER" | sed '$d' > "$lib"
    sh="$(command -v dash || command -v sh)"
    # shellcheck disable=SC2016 # expanded by the child shell
    ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "$@")" \
        run "$sh" -c '_log() { echo "  [artifact-loader] $*"; }; . "$1"; cd "$2" && _verify_signatures "$3"' \
        _ "$lib" "$d/bundle" "$d/keys"
}

@test "decrypt.sh: ML-DSA-87 + ECDSA P-384 + RSA keys all verify; no deprecation warning (v2)" {
    _need_mldsa
    _need_aesgcm
    FORMAT=2 _sign_bundle rsa ecdsa mldsa > "$BATS_TEST_TMPDIR/path"
    _verify "$(cat "$BATS_TEST_TMPDIR/path")" "$(_k rsa.pub)" "$(_k ec.pub)" "$(_k ml.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ml-dsa-87 signature OK"* ]]
    [[ "$output" == *"ecdsa-p384 signature OK"* ]]
    [[ "$output" == *"rsa signature OK"* ]]
    [[ "$output" == *"SHA-384 payload hash OK"* ]]
    [[ "$output" != *"deprecated"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/out/app.txt")" = "hello" ]
}

@test "decrypt.sh: all three keys verify a v1 bundle, which decrypts with a v1 deprecation warning" {
    _need_mldsa
    _verify "$(_sign_bundle rsa ecdsa mldsa)" "$(_k rsa.pub)" "$(_k ec.pub)" "$(_k ml.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ml-dsa-87 signature OK"* ]]
    [[ "$output" != *"no ML-DSA-87"* ]]
    [[ "$output" == *"format v1 (AES-256-CBC) is deprecated"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/out/app.txt")" = "hello" ]
}

@test "decrypt.sh: RSA-only key file still accepts a triple-signed bundle, with a deprecation warning" {
    _need_mldsa
    _verify "$(_sign_bundle rsa ecdsa mldsa)" "$(_k rsa.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rsa signature OK"* ]]
    [[ "$output" == *"no ML-DSA-87"*"deprecated"* ]]
}

@test "decrypt.sh: legacy RSA-only bundle and key still verify and decrypt" {
    _verify "$(_sign_bundle rsa)" "$(_k rsa.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rsa signature OK"* ]]
    [[ "$output" == *"no ML-DSA-87"*"deprecated"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/out/app.txt")" = "hello" ]
}

@test "decrypt.sh: --dry-run verifies without the AES key" {
    run env -u ARTIFACT_AES_KEY ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "$(_k ec.pub)")" \
        bash "$DECRYPT" --bundle "$(_sign_bundle ecdsa)" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"Dry-run: verification passed for git_hash=abc123"* ]]
}

@test "decrypt.sh: ECDSA P-384 alone verifies" {
    _verify "$(_sign_bundle ecdsa)" "$(_k ec.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ecdsa-p384 signature OK"* ]]
}

@test "decrypt.sh: a configured ML-DSA key with no ML-DSA signature fails (no downgrade)" {
    _need_mldsa
    _verify "$(_sign_bundle rsa ecdsa)" "$(_k rsa.pub)" "$(_k ec.pub)" "$(_k ml.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ML-DSA-87 key configured but bundle has no signature.ml-dsa-87.sig"* ]]
}

@test "decrypt.sh: RSA signature missing while the RSA key is still configured fails" {
    _verify "$(_sign_bundle ecdsa)" "$(_k ec.pub)" "$(_k rsa.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RSA key configured but bundle has no signature.sig"* ]]
}

@test "decrypt.sh: a tampered manifest fails ML-DSA verification" {
    _need_mldsa
    local b d
    b="$(_sign_bundle mldsa)"
    d="$BATS_TEST_TMPDIR/t"
    mkdir -p "$d"
    tar xzf "$b" -C "$d"
    sed -i.bak 's/abc123/evil00/' "$d/manifest.json" && rm "$d/manifest.json.bak"
    tar czf "$b" -C "$d" .
    _verify "$b" "$(_k ml.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ml-dsa-87 signature verification FAILED"* ]]
}

@test "decrypt.sh: a tampered payload fails RSA verification" {
    local b d
    b="$(_sign_bundle rsa)"
    d="$BATS_TEST_TMPDIR/t"
    mkdir -p "$d"
    tar xzf "$b" -C "$d"
    printf 'x' >> "$d/payload.enc"
    tar czf "$b" -C "$d" .
    _verify "$b" "$(_k rsa.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"rsa signature verification FAILED"* ]]
}

@test "decrypt.sh: a payload that does not match payload_sha384 fails" {
    _verify "$(BAD_SHA384=1 _sign_bundle ecdsa)" "$(_k ec.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"payload_sha384 mismatch"* ]]
}

@test "decrypt.sh: a signed manifest without payload_sha384 fails" {
    _verify "$(NO_SHA384=1 _sign_bundle ecdsa)" "$(_k ec.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no payload_sha384"* ]]
}

@test "decrypt.sh: an unsupported key type (ECDSA P-256) is rejected" {
    _verify "$(_sign_bundle ecdsa)" "$(_k ec256.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"is not supported"* ]]
}

@test "decrypt.sh: a key value with no PEM block is rejected" {
    local junk="$BATS_TEST_TMPDIR/junk.pem"
    echo "not a key" > "$junk"
    _verify "$(_sign_bundle ecdsa)" "$junk"
    [ "$status" -eq 1 ]
    [[ "$output" == *"holds no PEM public key"* ]]
}

@test "wordpress loader: ML-DSA-87 + ECDSA P-384 + RSA keys all verify; no deprecation warning" {
    _need_mldsa
    _wp_verify "$(_sign_bundle rsa ecdsa mldsa)" "$(_k rsa.pub)" "$(_k ec.pub)" "$(_k ml.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ml-dsa-87 signature OK"* ]]
    [[ "$output" == *"ecdsa-p384 signature OK"* ]]
    [[ "$output" == *"rsa signature OK"* ]]
    [[ "$output" == *"SHA-384 payload hash OK"* ]]
    [[ "$output" != *"deprecated"* ]]
}

@test "wordpress loader: legacy RSA-only bundle and key still verify, with a deprecation warning" {
    _wp_verify "$(_sign_bundle rsa)" "$(_k rsa.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rsa signature OK"* ]]
    [[ "$output" == *"deprecated"* ]]
}

@test "wordpress loader: a configured ML-DSA key with no ML-DSA signature fails (no downgrade)" {
    _need_mldsa
    _wp_verify "$(_sign_bundle rsa ecdsa)" "$(_k rsa.pub)" "$(_k ec.pub)" "$(_k ml.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ML-DSA-87 key configured but bundle has no signature.ml-dsa-87.sig"* ]]
}

@test "wordpress loader: RSA signature missing while the RSA key is still configured fails" {
    _wp_verify "$(_sign_bundle ecdsa)" "$(_k ec.pub)" "$(_k rsa.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RSA key configured but bundle has no signature.sig"* ]]
}

@test "wordpress loader: a tampered payload fails RSA verification" {
    local b d
    b="$(_sign_bundle rsa)"
    d="$BATS_TEST_TMPDIR/t"
    mkdir -p "$d"
    tar xzf "$b" -C "$d"
    printf 'x' >> "$d/payload.enc"
    tar czf "$b" -C "$d" .
    _wp_verify "$b" "$(_k rsa.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"rsa signature verification FAILED"* ]]
}

@test "wordpress loader: payload_sha384 mismatch and absence both fail" {
    _wp_verify "$(BAD_SHA384=1 _sign_bundle ecdsa)" "$(_k ec.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"payload_sha384 mismatch"* ]]
    _wp_verify "$(NO_SHA384=1 _sign_bundle ecdsa)" "$(_k ec.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no payload_sha384"* ]]
}

@test "wordpress loader: unsupported key types and non-PEM values are rejected" {
    _wp_verify "$(_sign_bundle ecdsa)" "$(_k ec256.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"is not supported"* ]]
    echo "not a key" > "$BATS_TEST_TMPDIR/junk.pem"
    _wp_verify "$(_sign_bundle ecdsa)" "$BATS_TEST_TMPDIR/junk.pem"
    [ "$status" -eq 1 ]
    [[ "$output" == *"holds no PEM public key"* ]]
}

# _wp_gcs <env assignments...>  — runs the whole wordpress loader in its download mode, with curl
# stubbed to print the address it is asked for and fail.
_wp_gcs() {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/sh\necho "CURL $*"\nexit 22\n' > "$BATS_TEST_TMPDIR/bin/curl"
    printf '#!/bin/sh\n' > "$BATS_TEST_TMPDIR/bin/sleep"
    chmod +x "$BATS_TEST_TMPDIR"/bin/*
    run env -u GCS_BUCKET -u ARTIFACT_URL -u ARTIFACT_CHANNEL -u ARTIFACT_GIT_HASH \
        PATH="$BATS_TEST_TMPDIR/bin:$PATH" ARTIFACT_DIR="$BATS_TEST_TMPDIR/www" "$@" sh "$WP_LOADER" true
}

@test "wordpress loader: a download without GCS_BUCKET fails by name and contacts nothing" {
    local mode
    for mode in ARTIFACT_CHANNEL=stable ARTIFACT_GIT_HASH=abc123; do
        _wp_gcs "$mode"
        [ "$status" -eq 1 ]
        [[ "$output" == *"GCS_BUCKET is not set"* ]]
        [[ "$output" != *"CURL"* ]]
    done
}

@test "wordpress loader: GCS_BUCKET names the bucket; ARTIFACT_URL needs none" {
    _wp_gcs ARTIFACT_CHANNEL=stable GCS_BUCKET=example
    [ "$status" -eq 1 ]
    [[ "$output" == *"CURL"*"storage.googleapis.com/example/channels/stable-latest.json"* ]]
    _wp_gcs ARTIFACT_GIT_HASH=abc123 ARTIFACT_URL=https://example.com/a.enc
    [ "$status" -eq 1 ]
    [[ "$output" != *"GCS_BUCKET is not set"* ]]
    [[ "$output" == *"Docker secret not found"* ]]
}
