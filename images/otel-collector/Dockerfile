# OpenTelemetry Collector — Vault-aware OTLP hub.
#
# The upstream otel/opentelemetry-collector-contrib image is FROM scratch, so it
# has no shell, curl, or jq — we can't run the Vault-fetch entrypoint there.
# This image installs the otelcol-contrib release binary (SHA-256 verified per
# architecture) into a debian:trixie-slim base that has the tools we need.

FROM debian:trixie-slim AS otelcol

ARG OTEL_VERSION=0.167.0
ARG OTEL_SHA256_AMD64=d18d46290e760f6bdd3bed1a5d867e3431609532f429976d70082f37418872b8
ARG OTEL_SHA256_ARM64=2d5c09d39b8bfb3d5d86c6d5646388ffbd59c08262129e1efa0e24a969ee14ad
ARG TARGETARCH

SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends curl ca-certificates && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/otelcol
RUN case "${TARGETARCH}" in \
      amd64) sum="${OTEL_SHA256_AMD64}" ;; \
      arm64) sum="${OTEL_SHA256_ARM64}" ;; \
      *) echo "unsupported TARGETARCH '${TARGETARCH}'" >&2; exit 1 ;; \
    esac && \
    curl -fsSL --retry 3 -o otelcol-contrib.tar.gz \
      "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${OTEL_VERSION}/otelcol-contrib_${OTEL_VERSION}_linux_${TARGETARCH}.tar.gz" && \
    echo "${sum}  otelcol-contrib.tar.gz" | sha256sum -c - && \
    tar -xzf otelcol-contrib.tar.gz otelcol-contrib && \
    install -m 0755 otelcol-contrib /usr/local/bin/otelcol-contrib && \
    /usr/local/bin/otelcol-contrib --version

FROM debian:trixie-slim
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends curl jq ca-certificates && \
    rm -rf /var/lib/apt/lists/*

COPY --from=otelcol /usr/local/bin/otelcol-contrib /usr/local/bin/otelcol-contrib

COPY --chmod=0755 otel-collector/entrypoint.sh /vault-entrypoint.sh
COPY --chmod=0644 shared/vault-fetch.sh /usr/local/lib/vault-fetch.sh

RUN useradd --system --no-create-home --uid 10001 --shell /usr/sbin/nologin otelcol && \
    find / -xdev -type f -perm /6000 -exec chmod a-s {} +
USER otelcol

ENTRYPOINT ["/vault-entrypoint.sh"]
# Default CMD is the collector binary; docker-compose's `command:` overrides it
# with the --config flag pointing at the bind-mounted config.yaml.
CMD ["/usr/local/bin/otelcol-contrib", "--config=/etc/otelcol-contrib/config.yaml"]

# OTLP gRPC, OTLP HTTP, and the health_check extension.
EXPOSE 4317 4318 13133
