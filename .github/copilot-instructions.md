# Instructions for AI agents

Generic container images, built from `images.json` and published for anyone to use. Make small
changes that follow the existing Dockerfile and entrypoint patterns. Read the
[README](../README.md) first: it describes the images, versions, tags and workflows.

**This repository is public.** Never commit internal host names, IP addresses, customer or product
names, real configuration values, or notes on open weaknesses. Site-specific values are runtime
variables or mounted files, and have no default that belongs to one site.

## Layout

| Path | Content |
|---|---|
| `images.json` | Every published image: version line, build context, arguments, tests. The registry, in one line |
| `images/<name>/` | One build context per image |
| `images/shared/` | Libraries that several images copy in. An image that uses them has the build context `images` |
| `.github/actions/publish-image/` | Build, scan, test and push one image for one architecture; `images.py` holds the version and tag rules |
| `scripts/build-local.sh` | Local build, no push |
| `tests/ci/` | Tests. Those listed in `images.json` need the built image; the others run on the host |
| `tests/smoke/` | Tests against running containers: `IMAGE_PREFIX=<registry> tests/smoke/run-all.sh` |

## Conventions

- Prefer editing entrypoint scripts over changing what a Dockerfile does. Do not rename environment
  variables: deployments set them.
- `images/shared/vault-fetch.sh` fetches secrets at startup. Keep its function names and environment
  variables backwards compatible. Never bake a secret into an image.
- Keep secrets out of process arguments: `MYSQL_PWD` not `-p`, `REDISCLI_AUTH` not `-a`,
  `openssl -pass file:` or `env:` not `pass:`, and the Vault token through `curl -H @-`.
- Fail closed: `ENV` (or `ENV_NAME`) set to `dev` or `development` relaxes the secret checks;
  anything else, including unset, is strict. Each image keeps an explicit opt-out variable.
- Final stages strip setuid and setgid bits unless a binary needs them.
- Every image must build and pass its tests on linux/amd64 and linux/arm64. Select downloads and
  their checksums by `TARGETARCH`.
- Pin actions to a commit. Jobs run on `ubuntu-24.04` or `ubuntu-24.04-arm`, never on a self-hosted runner.
  `tests/ci/test-workflow-public-safety.sh` checks these and the other rules for a public repository.

## Checks

```bash
python3 -m unittest discover -s tests/ci -p 'test_*.py'
bash tests/ci/test-workflow-public-safety.sh
actionlint && shellcheck --severity=warning <script> && hadolint <Dockerfile>
```
