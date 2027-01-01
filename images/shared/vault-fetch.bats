#!/usr/bin/env bats
# Tests for shared/vault-fetch.sh
#
# Run from repo root:  bats shared/vault-fetch.bats
# Requires: bats-core (https://github.com/bats-core/bats-core)

VAULT_FETCH_SH="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)/vault-fetch.sh"

# ── Helpers ───────────────────────────────────────────────────────────────────

setup() {
    # Provide a fake curl and jq on PATH so no real Vault is needed.
    BATS_TMPDIR="$(mktemp -d)"
    export PATH="${BATS_TMPDIR}/bin:${PATH}"
    mkdir -p "${BATS_TMPDIR}/bin"

    # Default mock curl: succeeds, returns a valid KV v2 JSON response.
    _mock_curl_response='{"data":{"data":{"the_field":"the_value"},"metadata":{}}}'
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
cat "${BATS_TMPDIR}/curl_response"
exit "${BATS_TMPDIR_CURL_RC:-0}"
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    # Wrapper so tests can change the curl response easily.
    _set_curl_response() {
        printf '%s' "$1" > "${BATS_TMPDIR}/curl_response"
    }
    _set_curl_rc() {
        printf '%s' "$1" > "${BATS_TMPDIR}/curl_rc"
    }

    # Real jq for JSON parsing.
    export VAULT_ADDR="https://vault.test:8200"
    export VAULT_TOKEN="test-token"
    export VAULT_CACERT="/dev/null"

    _set_curl_response "${_mock_curl_response}"
}

teardown() {
    rm -rf "${BATS_TMPDIR}"
    unset VAULT_ADDR VAULT_TOKEN VAULT_CACERT _VAULT_SVC
    unset TEST_VAR
}

# Source the library under test in a subshell so each test is isolated.
_run_load() {
    # $@: descriptors passed to vault_secrets_load
    # Captures exported var TEST_VAR via stdout trick.
    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load $(printf "'%s' " "$@")
        # Print exported vars so the test can inspect them.
        printf 'TEST_VAR=%s\n' \"\${TEST_VAR:-__unset__}\"
    "
}

# ── _vault_raw ────────────────────────────────────────────────────────────────

@test "_vault_raw returns field value on success" {
    # Write a mock curl script that outputs valid KV v2 JSON.
    cat > "${BATS_TMPDIR}/bin/curl" <<EOF
#!/bin/sh
printf '%s' '{"data":{"data":{"password":"s3cr3t"},"metadata":{}}}'
exit 0
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        _vault_raw config app/test password
    "
    [ "${status}" -eq 0 ]
    [ "${output}" = "s3cr3t" ]
}

@test "_vault_raw returns 1 when curl fails" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
exit 22
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        _vault_raw config app/test password
    "
    [ "${status}" -ne 0 ]
}

@test "_vault_raw returns empty string when field is absent" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
printf '%s' '{"data":{"data":{},"metadata":{}}}'
exit 0
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        _vault_raw config app/test missing_field
    "
    [ "${status}" -eq 0 ]
    [ "${output}" = "" ]
}

# ── vault_secrets_load — required mode ───────────────────────────────────────

@test "required mode exports var on success" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
printf '%s' '{"data":{"data":{"the_field":"hello"},"metadata":{}}}'
exit 0
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load 'TEST_VAR config app/test the_field required'
        printf 'TEST_VAR=%s\n' \"\${TEST_VAR}\"
    "
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"TEST_VAR=hello"* ]]
}

@test "required mode exits 1 when curl fails" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
exit 22
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load 'TEST_VAR config app/test the_field required'
    "
    [ "${status}" -ne 0 ]
    [[ "${output}" == *"ERROR"* ]]
}

@test "required mode exits 1 when field absent in Vault" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
printf '%s' '{"data":{"data":{},"metadata":{}}}'
exit 0
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load 'TEST_VAR config app/test missing_field required'
    "
    [ "${status}" -ne 0 ]
    [[ "${output}" == *"ERROR"* ]]
}

# ── vault_secrets_load — warn mode ───────────────────────────────────────────

@test "warn mode exports var on success" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
printf '%s' '{"data":{"data":{"the_field":"from_vault"},"metadata":{}}}'
exit 0
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load 'TEST_VAR config app/test the_field warn'
        printf 'TEST_VAR=%s\n' \"\${TEST_VAR}\"
    "
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"TEST_VAR=from_vault"* ]]
}

@test "warn mode keeps existing env var when Vault unreachable" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
exit 22
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        export TEST_VAR='pre_existing'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load 'TEST_VAR config app/test the_field warn'
        printf 'TEST_VAR=%s\n' \"\${TEST_VAR}\"
    "
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"TEST_VAR=pre_existing"* ]]
    [[ "${output}" == *"WARN"* ]]
}

@test "warn mode warns when Vault unreachable vs field absent" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
exit 22
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load 'TEST_VAR config app/test the_field warn' 2>&1
    "
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"Vault unreachable"* ]]
}

@test "warn mode still succeeds when VAULT_ADDR unset" {
    run sh -c "
        unset VAULT_ADDR; unset VAULT_TOKEN
        BATS_TMPDIR='${BATS_TMPDIR}'
        export TEST_VAR='fallback'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load 'TEST_VAR config app/test the_field warn'
        printf 'TEST_VAR=%s\n' \"\${TEST_VAR}\"
    "
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"TEST_VAR=fallback"* ]]
}

# ── vault_secrets_load — warn:FILE mode ──────────────────────────────────────

@test "warn:FILE mode reads fallback file when Vault unreachable" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
exit 22
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"
    printf 'file_secret' > "${BATS_TMPDIR}/secret.txt"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load \"TEST_VAR config app/test the_field warn:${BATS_TMPDIR}/secret.txt\"
        printf 'TEST_VAR=%s\n' \"\${TEST_VAR}\"
    "
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"TEST_VAR=file_secret"* ]]
}

@test "warn:FILE mode warns and continues when fallback file missing" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
exit 22
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load 'TEST_VAR config app/test the_field warn:/no/such/file' 2>&1
    "
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"WARN"* ]]
}

# ── vault_secrets_load — file: mode ──────────────────────────────────────────

@test "file: mode writes secret to dest file" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
printf '%s' '{"data":{"data":{"the_field":"written_value"},"metadata":{}}}'
exit 0
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"
    DEST="${BATS_TMPDIR}/out/secret.txt"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load \"TEST_VAR config app/test the_field file:${DEST}\"
        cat '${DEST}'
    "
    [ "${status}" -eq 0 ]
    [[ "${output}" == "written_value" ]]
}

@test "file: mode exits 1 when Vault unreachable" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
exit 22
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"
    DEST="${BATS_TMPDIR}/out/secret.txt"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load \"TEST_VAR config app/test the_field file:${DEST}\"
    "
    [ "${status}" -ne 0 ]
    [[ "${output}" == *"ERROR"* ]]
}

@test "file::warn mode skips write and continues when Vault unreachable" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
exit 22
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"
    DEST="${BATS_TMPDIR}/out/secret.txt"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load \"TEST_VAR config app/test the_field file:${DEST}:warn\" 2>&1
    "
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"WARN"* ]]
    [ ! -f "${DEST}" ]
}

# ── vault_secrets_load — validation ──────────────────────────────────────────

@test "exits 1 on malformed descriptor (fewer than 5 fields)" {
    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load 'ONLY_FOUR config app/test field' 2>&1
    "
    [ "${status}" -ne 0 ]
    [[ "${output}" == *"ERROR"* ]]
}

# ── _VAULT_SVC log prefix ─────────────────────────────────────────────────────

@test "_VAULT_SVC prefix appears in warn log lines" {
    cat > "${BATS_TMPDIR}/bin/curl" <<'EOF'
#!/bin/sh
exit 22
EOF
    chmod +x "${BATS_TMPDIR}/bin/curl"

    run sh -c "
        VAULT_ADDR='${VAULT_ADDR}' VAULT_TOKEN='${VAULT_TOKEN}' VAULT_CACERT='${VAULT_CACERT}'
        BATS_TMPDIR='${BATS_TMPDIR}'
        _VAULT_SVC='myservice'
        . '${VAULT_FETCH_SH}'
        vault_secrets_load 'TEST_VAR config app/test the_field warn' 2>&1
    "
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"[myservice]"* ]]
}
