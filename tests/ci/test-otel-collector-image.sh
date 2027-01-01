#!/usr/bin/env bash
# The collector in the image accepts an OTLP-in, OTLP-out configuration.
#
# Usage: IMAGE=<image> ./tests/ci/test-otel-collector-image.sh
set -euo pipefail

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
chmod 755 "$work"
cat > "$work/config.yaml" <<'CONFIG'
receivers:
  otlp:
    protocols:
      grpc: {endpoint: 0.0.0.0:4317}
      http: {endpoint: 0.0.0.0:4318}
processors:
  batch: {}
exporters:
  otlphttp/vendor:
    endpoint: https://otlp.example.com
    headers: {api-key: "${env:VENDOR_KEY}"}
extensions:
  health_check: {endpoint: 0.0.0.0:13133}
service:
  extensions: [health_check]
  pipelines:
    traces: {receivers: [otlp], processors: [batch], exporters: [otlphttp/vendor]}
    metrics: {receivers: [otlp], processors: [batch], exporters: [otlphttp/vendor]}
    logs: {receivers: [otlp], processors: [batch], exporters: [otlphttp/vendor]}
CONFIG
docker run --rm -e VENDOR_KEY=ci-placeholder \
    -v "$work/config.yaml:/etc/otelcol-contrib/config.yaml:ro" \
    --entrypoint /usr/local/bin/otelcol-contrib "${IMAGE:?set IMAGE}" \
    validate --config=/etc/otelcol-contrib/config.yaml
echo "  [PASS] otelcol-contrib validate"
