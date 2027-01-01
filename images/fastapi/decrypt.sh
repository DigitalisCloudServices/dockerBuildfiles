#!/usr/bin/env bash
# Verify and decrypt a deployment artifact (format v1 and v2).
#
# Format v1: AES-256-CBC, PBKDF2-SHA256 100k iterations (openssl enc)
# Format v2: AES-256-GCM, PBKDF2-SHA256 600k iterations (Python cryptography)
#
# The format version is read from manifest.json encryption.format_version.
# Artifacts with no format_version field are treated as v1 for backward compat.
#
# Usage:
#   decrypt.sh --bundle <path/to/{type}-{hash}.tar.gz.enc> \
#              --out <extraction_dir> \
#              [--dry-run]
#
# Required environment variables (or Docker secret files):
#   ARTIFACT_AES_KEY                 Base64-encoded AES-256 key
#   ARTIFACT_SIGNING_PUBLIC_KEY      One or more PEM public keys (ML-DSA-87, ECDSA P-384,
#                                    legacy RSA); every key given must verify
#
# --dry-run: perform signature + checksum verification only; do not decrypt or extract.
#
# Exit codes:
#   0  — success (verified + decrypted, or verified only in dry-run)
#   1  — verification failure (signature mismatch or checksum failure)
#   2  — usage / argument error
#   3  — decryption failure

set -euo pipefail

# ── Argument parsing ──────────────────────────────────────────────────────────

BUNDLE_PATH=""
OUTPUT_DIR=""
DRY_RUN=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bundle)   BUNDLE_PATH="$2"; shift 2 ;;
        --out)      OUTPUT_DIR="$2";  shift 2 ;;
        --dry-run)  DRY_RUN=true;     shift   ;;
        *) echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ -z "${BUNDLE_PATH}" ]]; then
    echo "ERROR: --bundle is required" >&2; exit 2
fi

if [[ ! "${DRY_RUN}" == "true" && -z "${OUTPUT_DIR}" ]]; then
    echo "ERROR: --out is required unless --dry-run is set" >&2; exit 2
fi

if [[ ! -f "${BUNDLE_PATH}" ]]; then
    echo "ERROR: bundle file not found: ${BUNDLE_PATH}" >&2; exit 2
fi

# ── Load secrets ──────────────────────────────────────────────────────────────

if [[ -z "${ARTIFACT_AES_KEY:-}" ]]; then
    if [[ -f /run/secrets/artifact_aes_key ]]; then
        ARTIFACT_AES_KEY="$(cat /run/secrets/artifact_aes_key)"
    elif [[ "${DRY_RUN}" == "true" ]]; then
        ARTIFACT_AES_KEY=""   # dry-run does not need the AES key
    else
        echo "ERROR: ARTIFACT_AES_KEY or /run/secrets/artifact_aes_key is required" >&2
        exit 2
    fi
fi

if [[ -z "${ARTIFACT_SIGNING_PUBLIC_KEY:-}" ]]; then
    if [[ -f /run/secrets/artifact_signing_public_key ]]; then
        ARTIFACT_SIGNING_PUBLIC_KEY="$(cat /run/secrets/artifact_signing_public_key)"
    else
        echo "ERROR: ARTIFACT_SIGNING_PUBLIC_KEY or /run/secrets/artifact_signing_public_key is required" >&2
        exit 2
    fi
fi

# ── Setup ─────────────────────────────────────────────────────────────────────

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

EXTRACT_DIR="${WORK_DIR}/bundle"
mkdir -p "${EXTRACT_DIR}"

echo "==> Verifying ${BUNDLE_PATH}"

# ── Step 1: Extract bundle ────────────────────────────────────────────────────

tar xzf "${BUNDLE_PATH}" -C "${EXTRACT_DIR}" --no-same-owner

MANIFEST="${EXTRACT_DIR}/manifest.json"
PAYLOAD_ENC="${EXTRACT_DIR}/payload.enc"
SIG_RSA="${EXTRACT_DIR}/signature.sig"
SIG_ECDSA="${EXTRACT_DIR}/signature.ecdsa-p384.sig"
SIG_MLDSA="${EXTRACT_DIR}/signature.ml-dsa-87.sig"

for f in "${MANIFEST}" "${PAYLOAD_ENC}"; do
    if [[ ! -f "$f" ]]; then
        echo "ERROR: bundle is missing required file: $(basename "$f")" >&2; exit 1
    fi
done

# ── Step 2: Read format version from manifest ─────────────────────────────────
# Default to 1 for backward compatibility with artifacts produced before v2.

FORMAT_VERSION="$(python3 -c "
import json, sys
d = json.load(open('${MANIFEST}'))
print(d.get('encryption', {}).get('format_version', 1))
")"

# ── Step 3: Verify signatures (abort immediately if any is invalid) ──────────
#
# ARTIFACT_SIGNING_PUBLIC_KEY may hold several concatenated PEM public keys.
# Every key configured must have a valid signature in the bundle, so adding a
# stronger key can never be undone by an artifact that simply omits that
# signature (no downgrade). Supported keys and the file each one checks:
#
#   ML-DSA-87 (FIPS 204)  signature.ml-dsa-87.sig    over manifest.json
#   ECDSA P-384 / SHA-384 signature.ecdsa-p384.sig   over manifest.json
#   RSA / SHA-256         signature.sig              over payload.enc (deprecated)
#
# The ML-DSA and ECDSA signatures cover manifest.json, which carries
# payload_sha384 — the payload is then bound to the signature by that hash.
# ML-DSA needs OpenSSL 3.5 or later (Debian 13 ships it).

# Splits the PEM public keys in $1 into $2/pubkey.N.pem; prints the count.
_split_public_keys() {
    printf '%s\n' "$1" | awk -v dir="$2" '
        /-----BEGIN PUBLIC KEY-----/ { n++; f = dir "/pubkey." n ".pem" }
        f { print > f }
        /-----END PUBLIC KEY-----/ { close(f); f = "" }
        END { print n + 0 }'
}

# Prints the signature scheme for the public key file $1:
# ml-dsa-87 | ecdsa-p384 | rsa, or "unsupported: <description>".
_key_kind() {
    local text
    text="$(openssl pkey -pubin -in "$1" -noout -text_pub 2> /dev/null)" || {
        echo "unsupported: unreadable public key (ML-DSA needs OpenSSL 3.5 or later)"
        return 0
    }
    if [[ "$(head -1 <<< "$text")" == "ML-DSA-87 Public-Key:"* ]]; then
        echo "ml-dsa-87"
    elif grep -q "ASN1 OID: secp384r1" <<< "$text"; then
        echo "ecdsa-p384"
    elif grep -q "^Modulus:" <<< "$text"; then
        echo "rsa"
    else
        echo "unsupported: $(head -1 <<< "$text")"
    fi
}

# Verifies one key's signature. Returns 1 on a missing or invalid signature.
_verify_one() {
    local kind="$1" key="$2" sig
    case "$kind" in
        ml-dsa-87)
            sig="$SIG_MLDSA"
            [[ -f "$sig" ]] || {
                echo "FATAL: ML-DSA-87 key configured but bundle has no $(basename "$sig")" >&2
                return 1
            }
            openssl pkeyutl -verify -pubin -inkey "$key" -rawin -in "$MANIFEST" -sigfile "$sig" > /dev/null 2>&1
            ;;
        ecdsa-p384)
            sig="$SIG_ECDSA"
            [[ -f "$sig" ]] || {
                echo "FATAL: ECDSA P-384 key configured but bundle has no $(basename "$sig")" >&2
                return 1
            }
            openssl dgst -sha384 -verify "$key" -signature "$sig" "$MANIFEST" > /dev/null 2>&1
            ;;
        rsa)
            sig="$SIG_RSA"
            [[ -f "$sig" ]] || {
                echo "FATAL: RSA key configured but bundle has no $(basename "$sig")" >&2
                return 1
            }
            openssl dgst -sha256 -verify "$key" -signature "$sig" "$PAYLOAD_ENC" > /dev/null 2>&1
            ;;
    esac || {
        echo "FATAL: ${kind} signature verification FAILED" >&2
        return 1
    }
    echo "  ${kind} signature OK."
}

verify_signatures() {
    local key_dir="${WORK_DIR}/pubkeys" count i key kind
    local kinds=()
    mkdir -p "$key_dir"
    count="$(_split_public_keys "${ARTIFACT_SIGNING_PUBLIC_KEY}" "$key_dir")"
    [[ "$count" -gt 0 ]] || {
        echo "FATAL: ARTIFACT_SIGNING_PUBLIC_KEY holds no PEM public key" >&2
        return 1
    }

    for ((i = 1; i <= count; i++)); do
        key="${key_dir}/pubkey.${i}.pem"
        kind="$(_key_kind "$key")"
        if [[ "$kind" == unsupported:* ]]; then
            echo "FATAL: signing public key ${i} is not supported (${kind#unsupported: })" >&2
            return 1
        fi
        _verify_one "$kind" "$key" || return 1
        kinds+=("$kind")
    done

    if [[ " ${kinds[*]} " == *" ml-dsa-87 "* || " ${kinds[*]} " == *" ecdsa-p384 "* ]]; then
        local expected actual
        expected="$(python3 -c "import json; print(json.load(open('${MANIFEST}')).get('payload_sha384', ''))")"
        actual="$(openssl dgst -sha384 -r "${PAYLOAD_ENC}" | awk '{print $1}')"
        [[ -n "$expected" ]] || {
            echo "FATAL: signed manifest has no payload_sha384" >&2
            return 1
        }
        [[ "$actual" == "$expected" ]] || {
            echo "FATAL: payload_sha384 mismatch — expected ${expected}, got ${actual}" >&2
            return 1
        }
        echo "  SHA-384 payload hash OK."
    fi
    if [[ " ${kinds[*]} " != *" ml-dsa-87 "* ]]; then
        echo "  WARNING: no ML-DSA-87 (post-quantum) signing key configured — RSA/ECDSA-only verification is deprecated." >&2
        echo "           Append the ML-DSA-87 and ECDSA P-384 public keys to the signing public key file." >&2
    fi
}

echo "  Verifying signatures…"
verify_signatures || exit 1

# ── Step 4: Verify SHA256 checksum ───────────────────────────────────────────

echo "  Verifying SHA256 payload checksum…"
EXPECTED_CHECKSUM="$(python3 -c "import json,sys; d=json.load(open('${MANIFEST}')); print(d['payload_checksum'])")"
ACTUAL_CHECKSUM="$(sha256sum "${PAYLOAD_ENC}" | awk '{print $1}')"

if [[ "${ACTUAL_CHECKSUM}" != "${EXPECTED_CHECKSUM}" ]]; then
    echo "FATAL: checksum mismatch — expected ${EXPECTED_CHECKSUM}, got ${ACTUAL_CHECKSUM}" >&2
    exit 1
fi

echo "  Checksum OK."

if [[ "${DRY_RUN}" == "true" ]]; then
    GIT_HASH="$(python3 -c "import json,sys; d=json.load(open('${MANIFEST}')); print(d['git_hash'])")"
    echo "==> Dry-run: verification passed for git_hash=${GIT_HASH}"
    exit 0
fi

# ── Step 5: Decrypt ───────────────────────────────────────────────────────────

DECRYPTED_TAR="${WORK_DIR}/payload.tar.gz"

if [[ "${FORMAT_VERSION}" == "1" ]]; then

    echo "  Decrypting payload (v1: AES-256-CBC, PBKDF2 100k iterations)…"
    echo "  WARNING: artifact format v1 (AES-256-CBC) is deprecated — rebuild as v2 (AES-256-GCM)." >&2
    AES_KEY_FILE="${WORK_DIR}/aes.key"
    echo "${ARTIFACT_AES_KEY}" | base64 -d > "${AES_KEY_FILE}"
    chmod 600 "${AES_KEY_FILE}"

    if ! openssl enc -aes-256-cbc -d \
            -pbkdf2 -iter 100000 \
            -pass "file:${AES_KEY_FILE}" \
            -in "${PAYLOAD_ENC}" \
            -out "${DECRYPTED_TAR}"; then
        echo "FATAL: AES-256-CBC decryption failed" >&2; exit 3
    fi

elif [[ "${FORMAT_VERSION}" == "2" ]]; then

    echo "  Decrypting payload (v2: AES-256-GCM, PBKDF2 600k iterations)…"

    if ! ARTIFACT_AES_KEY="${ARTIFACT_AES_KEY}" \
         python3 - "${PAYLOAD_ENC}" "${DECRYPTED_TAR}" <<'PYEOF'
import sys, os, base64, hashlib
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.exceptions import InvalidTag

master_key = base64.b64decode(os.environ['ARTIFACT_AES_KEY'])

with open(sys.argv[1], 'rb') as f:
    data = f.read()

# Layout: salt(32) || nonce(12) || ciphertext+tag
if len(data) < 44:
    sys.exit("FATAL: v2 payload too short — corrupt or wrong format version")

salt  = data[:32]
nonce = data[32:44]
ct    = data[44:]

aes_key = hashlib.pbkdf2_hmac('sha256', master_key, salt, 600000, dklen=32)

try:
    plaintext = AESGCM(aes_key).decrypt(nonce, ct, None)
except InvalidTag:
    sys.exit(
        "FATAL: AES-256-GCM authentication tag mismatch — "
        "artifact tampered or wrong key"
    )

with open(sys.argv[2], 'wb') as f:
    f.write(plaintext)
PYEOF
    then
        echo "FATAL: AES-256-GCM decryption failed" >&2; exit 3
    fi

else
    echo "FATAL: unsupported format_version '${FORMAT_VERSION}' in manifest" >&2; exit 3
fi

# ── Step 6: Extract to output directory ──────────────────────────────────────

echo "  Extracting to ${OUTPUT_DIR}…"
mkdir -p "${OUTPUT_DIR}"
tar xzf "${DECRYPTED_TAR}" -C "${OUTPUT_DIR}" --no-same-owner

GIT_HASH="$(python3 -c "import json,sys; d=json.load(open('${MANIFEST}')); print(d['git_hash'])")"
echo "==> Done: extracted git_hash=${GIT_HASH} to ${OUTPUT_DIR}"
