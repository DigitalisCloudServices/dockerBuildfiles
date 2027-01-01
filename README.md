# dockerBuildfiles

Hardened, generic container images for web stacks: MariaDB, Redis, ProxySQL, APISIX, Kong, OpenBao,
nginx, PHP-FPM, WordPress, Node.js, FastAPI and the tools around them. Every image is scanned, tested and signed before it gets
a tag, and carries an SBOM and build provenance.

Images are published as `<registry>/<name>`. The registry is the `registry` line at the top of
[`images.json`](images.json); that line is the only place that names it.

## Images

| Image | Version lines | Purpose |
|---|---|---|
| `admin` | 1.0 | Scheduled encrypted MariaDB backups, retention, restore checks and mail alerts |
| `apache` | 2.4 | Apache httpd as a proxy to PHP-FPM |
| `apisix` | 3.21 | Apache APISIX gateway in standalone mode, with the Coraza WAF and the OWASP core rules |
| `dante` | 1.4 | SOCKS5 proxy that reaches only the destinations in a mounted rules file |
| `dozzle` | 11.6 | Container log viewer |
| `fastapi` | 0 (FastAPI 0.x) | Python 3.13 with FastAPI and uvicorn; the application arrives as an artifact |
| `kong` | 3.9 | Kong gateway in DB-less mode, with credentials from Vault |
| `mailpit` | 1.35 | Mail catcher for development |
| `mariadb-primary` | 12.3, 11.8 | MariaDB with GTID replication and encryption at rest |
| `mariadb-replica` | 12.3, 11.8 | Read-only replica of `mariadb-primary` |
| `nginx` | 1.30 | Reverse proxy |
| `nginx-spa` | 1.31 | nginx for a single-page application that arrives as an artifact; can mount a storage bucket |
| `node` | 22 | Runs a prebuilt Node.js application as a non-root user; no npm inside |
| `node-npm` | 22 | Node.js with npm, for builds and development |
| `openbao` | 2.7 | OpenBao with raft storage and auto-unseal; also answers to the `vault` command |
| `otel-collector` | 0.167 | OpenTelemetry Collector (contrib) |
| `php-fpm` | 8.5 | PHP-FPM with common extensions |
| `phpmyadmin` | 5.2 | phpMyAdmin |
| `postfix` | 3.11 | Mail relay with mutual TLS or SASL |
| `proxysql` | 3.0 | ProxySQL in front of a MariaDB primary and replica |
| `rclone-sync` | 1.76 | Scheduled rclone sync to cloud storage |
| `redis` | 8.12, 7.4 | Redis with ACLs and TLS |
| `ssh-tunnel` | 10.3 | autossh reverse tunnel |
| `sshd-storage` | 10.3 | SFTP-only storage server |
| `tinyproxy` | 1.11 | Forward proxy with an allowlist |
| `wordpress-apache`, `wordpress-fpm` | 7 | WordPress on Apache or PHP-FPM; themes and plugins arrive as an artifact |
| `wordpress-wpcli` | 3.0 | WP-CLI |

Images that need secrets read them from a Vault-compatible server at startup, through
`images/shared/vault-fetch.sh`, or from environment variables. The comments at the top of each
Dockerfile and entrypoint describe the settings.

### What a deployment supplies

No image holds anything of one application or site. Where an image needs such a part, it comes from
the deployment:

| Image | Supply | Without it |
|---|---|---|
| `dante` | Dante `socks pass` rules at `/etc/socks-proxy/rules.conf` | Refuses to start |
| `admin` | `INTEGRITY_MIN_ROWS`, the smallest row counts a good backup has | The restore check warns and only counts tables |
| `admin` | Commands in `/opt/admin/commands`, cron jobs in `/opt/cron.d` | None are added |
| `fastapi` | The artifact; `UVICORN_*`, `ARTIFACT_TYPE`, `API_WRITABLE_DIRS`; more Python packages in an image built on top | Refuses to start without an artifact |
| `nginx-spa` | The artifact and `/etc/nginx/nginx.conf`; `GCS_MOUNT_*` for a bucket | Refuses to start without an artifact; mounts no bucket |
| `wordpress-*` | The artifact; `WP_TITLE`, `WP_OPTIONS`, `WP_PLUGINS_ENABLE` and steps in `/docker-init.d` for `init-wordpress.sh` | The script sets no options and activates no plugins |
| `kong` | `/etc/kong/kong.yml`, with `__API_JWT_PUBLIC_KEY_PLACEHOLDER__` where the JWT key belongs | Refuses to start |

## Versions and tags

| Tag | Example for `mariadb-primary` | Moves |
|---|---|---|
| `<version>-<YYYYMMDD>.<run number>` | `12.3.4-20270104.57` | Never |
| `<version>` | `12.3.4` | To each rebuild of that version |
| `<major.minor>` | `12.3` | To the newest patch version |
| `latest` | `latest` | To the newest version; an older line such as 11.8 never touches it |
| `dev-<commit>` | `dev-1a2b3c4` | Build of the `dev` branch; not for production |

- **Deploy the immutable tag with its digest**, `name:12.3.4-20270104.57@sha256:...`, and let
  Renovate or Dependabot propose updates.
- The version is that of the main software, read from the built image (`version-command`). The
  build fails if it is not in the line `images.json` promises.
- A pre-release version gets its immutable tag and its own version tag, nothing else. A version with
  only one number has no separate `<major.minor>` tag. A version that cannot be ordered, such as
  `nightly`, is refused.
- The moving tags are worked out from the immutable tags in the registry, so a slow or repeated run
  cannot move them backwards. A build never overwrites an immutable tag. A repeated run reuses the
  image its first attempt published.
- Every tag covers linux/amd64 and linux/arm64, and Docker picks the one that fits the machine. Each
  is built, scanned and tested on a runner of its own architecture. If one of them fails, the image
  is not published and its tags stay where they are.

The rules are in [`images.py`](.github/actions/publish-image/images.py), and
`tests/ci/test_images.py` checks them.

## Verify an image

```bash
cosign verify \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/DigitalisCloudServices/dockerBuildfiles/.github/workflows/publish.yml@refs/heads/main \
  <registry>/<name>@sha256:<digest>
```

The signature is on the digest a tag points at, which covers every architecture. The SBOM and
provenance attestations are on the digest of each architecture's own image.

The identity names the repository and workflow that built the image, not the registry, so it stays
the same if the images move to another registry account.

## Add or change an image

1. Put the build context in `images/<name>/`. The name has no version in it.
2. Add an entry to `images.json`: name, version line, the command that prints the version, build
   context, Dockerfile, and optionally build arguments and tests that run against the built image.
3. Build it with `./scripts/build-local.sh <name>`, which pushes nothing.

A second version line of an image is a second entry with the same name.

## Workflows

| Workflow | Runs on | Does |
|---|---|---|
| `pr-checks.yml` | Pull request | Lint, secret scan, tests, build and scan of the affected images on both architectures. No secrets, no push |
| `publish.yml` | Push to `main` or `dev` | Builds, scans, tests, signs and tags the affected images |
| `publish.yml` | Daily | The same, for images whose base image moved or that have a fixable critical or high vulnerability |
| `security-scan.yml` | Weekly | Lint, secret and file system scan of the repository |

`publish.yml` runs in the `docker-hub` environment, which admits only `main` and `dev`. The
environment holds the secret `DOCKERHUB_TOKEN`. Under a Docker organisation, the repository variable
`DOCKERHUB_OIDC_CONNECTIONID` replaces that secret with short-lived tokens.

To publish somewhere else, change `registry` in `images.json` and replace the credential. The next
build publishes every image there; the images at the old address stay as they are.

## Licence

The files in this repository are licensed under the [Apache License 2.0](LICENSE). That covers the
Dockerfiles, scripts, configuration and tests, not the software inside the images. Each image
bundles third-party software that keeps its own licence, such as the GPL for MariaDB and WordPress,
and by using an image you accept those licences. The SBOM attached to each image lists its packages
and the licences they declare. The label `org.opencontainers.image.licenses` is therefore `NOASSERTION`.
