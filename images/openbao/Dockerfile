# OpenBao on alpine:3.23 (PQ plan 3.5). Drop-in for the retired images/vault: same paths
# (/vault/config, /vault/data, /vault/tls), same secrets, same entrypoint contract, and a
# `vault` shim to `bao` so the stack's scripts keep working during cutover and rollback.
#
# Supply chain: the official static release binary is GPG-verified against the OpenBao release
# key (vendored, fingerprint pinned below and cross-checked against
# https://openbao.org/assets/openbao-gpg-pub-20240618.asc), and its archive is checked against a
# sha256 pinned here. Bumping the version means updating the pin for both architectures from the
# signed checksum file. The GCP KMS plugin is built from its pinned source commit (next stage).

# ── GCP KMS plugin ────────────────────────────────────────────────────────────
# Built here with a fixed golang.org/x/net and Go standard library (CVE-2026-97044, -97048, -97049,
# -97050, -97053): no plugin release has them yet. The commit is tag kms-gcp-v0.1.1; Go checks every
# module against its public checksum database. Once a release has the fixes, go back to the signed
# release binary.
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS kms-gcp
ARG TARGETARCH
ARG KMS_GCP_COMMIT=229bc6b32bc58a1fe971a50edbfef534ad59efe8
RUN apk add --no-cache git
WORKDIR /src
RUN git init -q . \
 && git fetch -q --depth 1 https://github.com/openbao/openbao-plugins "${KMS_GCP_COMMIT}" \
 && git checkout -q FETCH_HEAD \
 && go get golang.org/x/net@v0.64.0 \
 && CGO_ENABLED=0 GOOS=linux GOARCH="${TARGETARCH}" go build -trimpath -buildvcs=false \
      -ldflags "-s -w" \
      -o /out/openbao-plugin-kms-gcp ./kms/gcp/cmd \
 && sha256sum /out/openbao-plugin-kms-gcp > /out/sha256

# ── Fetch and verify ──────────────────────────────────────────────────────────
FROM alpine:3.23 AS fetch
ARG TARGETARCH
ARG OPENBAO_VERSION=2.7.4
ARG OPENBAO_GPG_FPR=66D15FDD87287219C8E15478D200CD702853E6D0
ARG OPENBAO_SHA256_amd64=07da74902ea02b35acf06dd5e446e02fd8dd982f82ca06a0ae6c4e27a38d0cd4
ARG OPENBAO_SHA256_arm64=983ce6e4c9bc431d2f8767f72286bb4989859c3526ecc30c529d2c36a7c098b8

SHELL ["/bin/ash", "-eo", "pipefail", "-c"]
RUN apk add --no-cache curl gnupg
COPY openbao-gpg-pub-20240618.asc /fetch/key.asc
WORKDIR /fetch
# Keep a shell builtin last: ash execs a final external command, and busybox tar as PID 1 spins
# forever on the gpg-agent that gpg leaves behind.
RUN set -eu; \
    case "${TARGETARCH}" in \
      amd64) bao_sha="${OPENBAO_SHA256_amd64}" ;; \
      arm64) bao_sha="${OPENBAO_SHA256_arm64}" ;; \
      *) echo "unsupported arch ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    export GNUPGHOME=/fetch/gnupg; mkdir -m 700 "${GNUPGHOME}"; \
    gpg --batch --import key.asc; \
    gpg --batch --with-colons --fingerprint | grep -qx "fpr:::::::::${OPENBAO_GPG_FPR}:"; \
    verify() { gpg --batch --status-fd 1 --verify "$1" "$2" 2>/dev/null | grep -qE "^\[GNUPG:\] VALIDSIG .* ${OPENBAO_GPG_FPR}\$"; }; \
    rel=https://github.com/openbao/openbao/releases/download/v${OPENBAO_VERSION}; \
    tgz=openbao_${OPENBAO_VERSION}_linux_${TARGETARCH}.tar.gz; \
    curl -fsSLO "${rel}/checksums.txt" -O "${rel}/checksums.txt.gpgsig" -O "${rel}/${tgz}"; \
    verify checksums.txt.gpgsig checksums.txt; \
    grep -qx "${bao_sha}  ${tgz}" checksums.txt; \
    echo "${bao_sha}  ${tgz}" | sha256sum -c -; \
    mkdir bao; tar -xzf "${tgz}" -C bao bao; \
    test -s bao/bao

# ── Runtime ───────────────────────────────────────────────────────────────────
FROM alpine:3.23

# envsubst renders the config templates; su-exec drops to the openbao user.
RUN apk add --no-cache ca-certificates gettext su-exec \
 && addgroup -S -g 1000 openbao \
 && adduser -S -D -H -u 100 -G openbao -h /vault -s /sbin/nologin openbao

COPY --from=fetch --chown=root:root --chmod=0755 /fetch/bao/bao /usr/local/bin/bao
# Shim: the stack's scripts and the compose healthcheck call `vault` (plan 3.5).
RUN ln -s bao /usr/local/bin/vault \
 && install -d -m 0755 /usr/local/libexec/openbao \
 && install -d -o root -g openbao -m 0775 /vault/config \
 && install -d -o openbao -g openbao -m 0755 /vault/data /vault/logs
# No /vault/tls: Docker seeds an empty named volume from the mount point,
# and tls_certs, which cert-gen writes as root with no capabilities, would take openbao's owner.
COPY --from=kms-gcp --chown=root:root --chmod=0755 /out/openbao-plugin-kms-gcp /usr/local/libexec/openbao/openbao-plugin-kms-gcp

COPY vault.hcl.tpl vault-dev.hcl /vault/config/
COPY --from=kms-gcp /out/sha256 /tmp/kms-gcp.sha256
COPY seal-gcpckms.hcl.tpl seal-static.hcl.tpl /vault/config/
# Pin the baked plugin binary's digest into the declarative plugin stanza.
RUN sed -i "s/@KMS_GCP_SHA256@/$(cut -d' ' -f1 /tmp/kms-gcp.sha256)/" /vault/config/seal-gcpckms.hcl.tpl \
 && grep -q 'sha256sum *= *"[0-9a-f]\{64\}"' /vault/config/seal-gcpckms.hcl.tpl \
 && rm /tmp/kms-gcp.sha256

COPY --chmod=0755 entrypoint.sh /usr/local/bin/vault-entrypoint.sh

RUN find / -xdev -type f -perm /6000 -exec chmod a-s {} +

ENV VAULT_SERVICE_HOSTNAME=vault \
    VAULT_NODE_ID=vault-node-1 \
    VAULT_UI=false

EXPOSE 8200

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD vault status -address=https://127.0.0.1:8200 -ca-cert=/vault/tls/ca/ca.crt

# Runs as root only to fix volume ownership and render config; the server runs as openbao.
USER root
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi
ENTRYPOINT ["/usr/local/bin/vault-entrypoint.sh"]
CMD ["server"]
