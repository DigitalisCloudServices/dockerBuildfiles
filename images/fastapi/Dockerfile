# Python 3.13 with FastAPI and uvicorn, for an application that is delivered as an artifact.
#
# The application is not in the image. At start artifact-loader.sh takes it from a mounted
# artifact (encrypted and signed, or already decrypted), fetches credentials from Vault when it
# is told to, drops to an unprivileged user and starts uvicorn.
#
# uvicorn takes its options from the environment (UVICORN_APP, UVICORN_PORT, UVICORN_WORKERS,
# UVICORN_SSL_KEYFILE ...), so a deployment needs no command of its own. To add Python packages,
# build an image on top of this one; pip is removed, so start with `python -m ensurepip`.

FROM python:3.15-slim-trixie
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

RUN apt-get update \
 && apt-get install -y --no-install-recommends curl openssl tini jq \
 && rm -rf /var/lib/apt/lists/*

COPY fastapi/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt && rm /tmp/requirements.txt
# Nothing installs packages at runtime, and the libraries bundled inside pip have known vulnerabilities.
RUN python -m pip uninstall -y pip

ENV PYTHONPATH=/app \
    ARTIFACT_TYPE=api \
    ARTIFACT_DIR=/app/app \
    TINI_SUBREAPER=1 \
    API_USER=app \
    API_WRITABLE_DIRS="/app/storage" \
    UVICORN_APP=app.api.main:app \
    UVICORN_HOST=0.0.0.0 \
    UVICORN_PORT=8000

# An artifact that holds api/main.py is extracted to /app/app/api/main.py, which UVICORN_APP names
# as app.api.main. The app package marker must exist before the artifact is extracted.
RUN mkdir -p /app/app && touch /app/app/__init__.py

COPY fastapi/artifact-loader.sh /app/infra/scripts/artifact-loader.sh
COPY fastapi/decrypt.sh         /app/infra/artifact-crypto/decrypt.sh
COPY shared/vault-fetch.sh /usr/local/lib/vault-fetch.sh
RUN chmod +x /app/infra/scripts/artifact-loader.sh \
              /app/infra/artifact-crypto/decrypt.sh \
 && mkdir -p /var/cache/artifacts \
 && groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid app --home-dir /home/app --create-home --shell /usr/sbin/nologin app \
 && mkdir -p ${API_WRITABLE_DIRS} \
 && chown app:app /var/cache/artifacts ${API_WRITABLE_DIRS} \
 && find / -xdev -type f -perm /6000 -exec chmod a-s {} +

EXPOSE 8000

ENTRYPOINT ["/usr/bin/tini", "--", "/app/infra/scripts/artifact-loader.sh"]
CMD ["uvicorn"]
