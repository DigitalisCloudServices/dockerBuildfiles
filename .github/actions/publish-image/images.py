#!/usr/bin/env python3
"""Everything a build needs to know from images.json, and the rules for image tags.

Tags (see "Versions and tags" in the README):
  <version>-<YYYYMMDD>.<run number>   written once, never moved
  <version>, <major.minor>, latest    move to the newest immutable tag they cover
  dev-<commit>                        builds from any branch but main

Moving tags are worked out from the immutable tags in the registry, not from "what this run
built", so a slow run, a re-run or an older version line cannot move one backwards.

Each platform is built, scanned and tested on a runner of its own architecture and pushed without a
tag. `assemble` joins them into one image only if every platform passed.

Standard library only. Registry writes go through `docker buildx imagetools`, except the joined
image: that command cannot write one without a tag, and an unsigned image must not have a tag.
"""

from __future__ import annotations

import argparse
import base64
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

MANIFEST = "images.json"
FIELDS = {"name", "version", "version-command", "context", "dockerfile", "build-args", "build-contexts", "tests"}
REQUIRED = {"name", "version", "context", "dockerfile"}
# Every image is published for all of these. The runner is a GitHub-hosted machine of that architecture.
PLATFORMS = {"linux/amd64": "ubuntu-24.04", "linux/arm64": "ubuntu-24.04-arm"}

_VERSION = re.compile(r"(\d+(?:\.\d+){0,3})(p\d+|[a-z])?(?:-(alpha|beta|rc)\.?(\d+))?")
_VERSION_IN_TEXT = re.compile(r"(?<![\d.])[vV]?(\d+(?:\.\d+){1,3}(?:p\d+|[a-z](?![a-z0-9]))?(?:-(?:alpha|beta|rc)\.?\d+)?)")
_IMMUTABLE = re.compile(r"(?P<version>.+)-(?P<date>\d{8})\.(?P<run>\d+)")


class Refused(Exception):
    """A rule stops the build; the message says which."""


# ── Versions ────────────────────────────────────────────────────────────────


def _numbers(version: str) -> tuple[int, ...]:
    return tuple(int(n) for n in version.split("."))


def version_key(version: str) -> tuple:
    """Sort key: 1.9 < 1.10, 10.2 < 10.2p1 < 10.2p2, 1.0-rc1 < 1.0."""
    match = _VERSION.fullmatch(version)
    if not match:
        raise Refused(f"'{version}' is not a version this scheme can order")
    numbers, patch, stage, stage_number = match.groups()
    suffix = (0, 0)
    if patch:
        suffix = (1, int(patch[1:])) if patch[1:] else (1, ord(patch))
    release = (1, "", 0) if stage is None else (0, stage, int(stage_number))
    return ((_numbers(numbers) + (0, 0, 0))[:4], suffix, release)


def is_prerelease(version: str) -> bool:
    return version_key(version)[2][0] == 0


def minor_line(version: str) -> str | None:
    """12.3.4 -> 12.3, 10.2p1 -> 10.2; None when there is no separate line to name."""
    numbers = _VERSION.fullmatch(version)[1].split(".")
    line = ".".join(numbers[:2])
    return line if len(numbers) >= 2 and line != version else None


def in_line(version: str, line: str) -> bool:
    """Is 12.3.4 part of the line 12, 12.3 or 12.3.4? 12.30.1 is not part of 12.3."""
    return version == line or re.match(re.escape(line) + r"(?![0-9])", version) is not None


def version_from_output(text: str, line: str) -> str:
    """The version a program printed, checked against the line images.json promises."""
    match = _VERSION_IN_TEXT.search(text)
    if not match:
        raise Refused(f"no version in the output of version-command: {text.strip()[:200]!r}")
    version = match[1]
    version_key(version)
    if not in_line(version, line):
        raise Refused(f"images.json says {line}, the built image contains {version}")
    return version


# ── Tags ────────────────────────────────────────────────────────────────────


def parse_immutable(tag: str) -> tuple | None:
    """(version, sort key) of an immutable tag, or None for any other tag."""
    match = _IMMUTABLE.fullmatch(tag)
    if not match or not _VERSION.fullmatch(match["version"]):
        return None
    return match["version"], (version_key(match["version"]), match["date"], int(match["run"]))


def moving_tags(tags: list[str], version: str, top_line: bool) -> dict[str, str]:
    """Where each moving tag of `version` belongs: {moving tag: immutable tag}.

    top_line is false for an image's older version lines; those never touch latest, even while
    the newer line has not been published yet. A pre-release moves only its own version tag.
    """
    published = {tag: parsed for tag in tags if (parsed := parse_immutable(tag))}

    def newest(wanted) -> str:
        return max((t for t, (v, _) in published.items() if wanted(v)), key=lambda t: published[t][1])

    plan = {version: newest(lambda v: v == version)}
    if is_prerelease(version):
        return plan
    line = minor_line(version)
    if line:
        plan[line] = newest(lambda v: not is_prerelease(v) and in_line(v, line))
    if top_line:
        plan["latest"] = newest(lambda v: not is_prerelease(v))
    return plan


def published_by_run(tags: list[str], line: str, run: int) -> str | None:
    """The immutable tag an earlier attempt of this run already wrote for this version line."""
    for tag in tags:
        parsed = parse_immutable(tag)
        if parsed and parsed[1][2] == run and in_line(parsed[0], line):
            return tag
    return None


def newest_in_line(tags: list[str], line: str) -> str | None:
    """The newest immutable tag of a version line, or None."""
    covered = [(parsed[1], tag) for tag in tags if (parsed := parse_immutable(tag)) and in_line(parsed[0], line)]
    return max(covered)[1] if covered else None


# ── images.json ─────────────────────────────────────────────────────────────


def load_manifest(text: str) -> list[dict]:
    """The entries of images.json, each with repository and top-line added. Raises on anything malformed."""
    manifest = json.loads(text)
    registry, entries = manifest.get("registry", ""), manifest["images"]
    if not re.fullmatch(r"[a-z0-9.:-]+(/[a-z0-9._-]+)+", registry):
        raise Refused(f"registry '{registry}' must be a host and a namespace, like docker.io/example")
    seen = set()
    for entry in entries:
        name = entry.get("name", "?")
        if missing := REQUIRED - entry.keys():
            raise Refused(f"{name}: missing {', '.join(sorted(missing))}")
        if unknown := entry.keys() - FIELDS:
            raise Refused(f"{name}: unknown field {', '.join(sorted(unknown))}")
        if not re.fullmatch(r"[a-z][a-z0-9-]*[a-z0-9]", name):
            raise Refused(f"{name}: not a valid image name")
        if not re.fullmatch(r"\d+(\.\d+){0,3}", entry["version"]):
            raise Refused(f"{name}: version '{entry['version']}' must be numbers and dots")
        if "version-command" not in entry and entry["version"].count(".") != 2:
            raise Refused(f"{name}: without version-command the version must be complete, like 1.0.0")
        if (name, entry["version"]) in seen:
            raise Refused(f"{name}: version {entry['version']} is listed twice")
        seen.add((name, entry["version"]))
    for entry in entries:
        lines = [e["version"] for e in entries if e["name"] == entry["name"]]
        entry["top-line"] = entry["version"] == max(lines, key=version_key)
        entry["repository"] = f"{registry}/{entry['name']}"
    return entries


def is_affected(entry: dict, old_entries: list[dict], changed: list[str], dockerfile_text: str) -> bool:
    """Does a change to these files, or to images.json itself, change this image?"""
    if entry not in old_entries:
        return True
    watched = [str(Path(entry["dockerfile"]).parent) + "/", *entry.get("build-contexts", {}).values()]
    if "shared/" in dockerfile_text:
        watched.append(entry["context"].rstrip("/") + "/shared/")
    # A submodule shows up in a diff as its own path, with no trailing slash and no file names.
    return any(f.startswith(w) or w.startswith(f + "/") for f in changed for w in watched)


def base_image(dockerfile_text: str, build_args: dict[str, str]) -> str:
    """The external image the last stage is built on, with build arguments filled in."""
    args: dict[str, str] = {}
    stages: dict[str, str] = {}
    base = ""
    for line in dockerfile_text.splitlines():
        if not base and (arg := re.match(r"ARG\s+(\w+)=(\S*)", line)):
            args[arg[1]] = build_args.get(arg[1], arg[2].strip("\"'"))
        elif stage := re.match(r"FROM\s+(?:--\S+\s+)*(\S+)(?:\s+AS\s+(\S+))?", line, re.IGNORECASE):
            base = re.sub(r"\$\{?(\w+)\}?", lambda m: args[m[1]], stage[1])
            base = stages.get(base.lower(), base)
            if stage[2]:
                stages[stage[2].lower()] = base
    if not base:
        raise Refused("the Dockerfile has no FROM line")
    return base


# ── Registry ────────────────────────────────────────────────────────────────


def _run(*command: str) -> str:
    return subprocess.run(command, check=True, text=True, stdout=subprocess.PIPE).stdout


def _registry(repository: str) -> tuple[str, str, str]:
    """(API base URL, path, key in Docker's config.json)."""
    host, path = repository.split("/", 1)
    if host == "docker.io":
        return "https://registry-1.docker.io", path, "https://index.docker.io/v1/"
    return ("http://" if host.startswith("localhost:") else "https://") + host, path, host


def _stored_login(key: str) -> str:
    config = Path(os.environ.get("DOCKER_CONFIG", Path.home() / ".docker")) / "config.json"
    auths = json.loads(config.read_text()).get("auths", {}) if config.exists() else {}
    return auths.get(key, {}).get("auth", "")


def put_manifest(repository: str, manifest: dict) -> str:
    """Write a manifest without a tag and return its digest."""
    body = json.dumps(manifest).encode()
    digest = "sha256:" + hashlib.sha256(body).hexdigest()
    api, path, key = _registry(repository)
    login, authorization = _stored_login(key), ""
    while True:
        headers = {"Content-Type": manifest["mediaType"]} | ({"Authorization": authorization} if authorization else {})
        request = urllib.request.Request(f"{api}/v2/{path}/manifests/{digest}", body, headers, method="PUT")
        try:
            with urllib.request.urlopen(request, timeout=60):
                return digest
        except urllib.error.HTTPError as error:
            if error.code != 401 or authorization:
                raise
            challenge = error.headers["WWW-Authenticate"]
            authorization = f"Basic {login}" if challenge.lower().startswith("basic") else _bearer(challenge, login)


def _get(url: str, authorization: str) -> tuple[dict, str]:
    request = urllib.request.Request(url, headers={"Authorization": authorization} if authorization else {})
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.load(response), response.headers.get("Link", "")


def _bearer(challenge: str, login: str) -> str:
    fields = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
    realm = fields.pop("realm")
    token, _ = _get(f"{realm}?{urllib.parse.urlencode(fields)}", f"Basic {login}" if login else "")
    return "Bearer " + (token.get("token") or token["access_token"])


def list_tags(repository: str) -> list[str]:
    """Every tag in the repository; empty only if the registry says it does not exist."""
    api, path, key = _registry(repository)
    url, authorization, tags = f"{api}/v2/{path}/tags/list?n=1000", "", []
    while url:
        try:
            body, link = _get(url, authorization)
        except urllib.error.HTTPError as error:
            if error.code == 401 and not authorization:
                authorization = _bearer(error.headers["WWW-Authenticate"], _stored_login(key))
                continue
            if error.code == 404:
                return []
            raise
        tags += body.get("tags") or []
        following = re.match(r"<([^>]+)>", link)
        url = urllib.parse.urljoin(api, following[1]) if following else ""
    return tags


def digest_of(reference: str) -> str:
    return _run("docker", "buildx", "imagetools", "inspect", reference, "--format", "{{.Manifest.Digest}}").strip()


def platforms_of(reference: str) -> dict[str, str]:
    """{platform: manifest digest} of a multi-platform image; attestations are left out."""
    manifests = json.loads(_run("docker", "buildx", "imagetools", "inspect", "--raw", reference)).get("manifests", [])
    named = {"/".join(filter(None, (m["platform"]["os"], m["platform"]["architecture"]))): m["digest"] for m in manifests}
    return {platform: digest for platform, digest in named.items() if platform != "unknown/unknown"}


def config_of(reference: str) -> dict:
    """The image configuration (labels, layer list) of one platform of an image."""
    image = json.loads(_run("docker", "buildx", "imagetools", "inspect", reference, "--format", "{{json .Image}}"))
    return image if "config" in image else next(iter(image.values()))


def labels_of(reference: str) -> dict[str, str]:
    return config_of(reference).get("config", {}).get("Labels") or {}


def point_tag(repository: str, tag: str, digest: str, source: str = "") -> None:
    """Point a tag at a digest, copying the image from `source` if that is another repository."""
    _run("docker", "buildx", "imagetools", "create", "--tag", f"{repository}:{tag}", f"{source or repository}@{digest}")
    if (actual := digest_of(f"{repository}:{tag}")) != digest:
        raise Refused(f"{repository}:{tag} is {actual} after writing {digest}")
    print(f"{repository}:{tag} -> {digest}", file=sys.stderr)


def write_once(repository: str, tag: str, digest: str) -> None:
    if tag in list_tags(repository):
        raise Refused(f"{repository}:{tag} exists already; an immutable tag is never written twice")
    point_tag(repository, tag, digest)


def move_tags(repository: str, version: str, top_line: bool) -> None:
    """Bring the moving tags up to date, and again if another run published meanwhile."""
    done: dict[str, str] = {}
    while (plan := moving_tags(list_tags(repository), version, top_line)) != done:
        for tag, target in plan.items():
            if done.get(tag) != target:
                point_tag(repository, tag, digest_of(f"{repository}:{target}"))
        done = plan


def rebuild_reason(entry: dict, base: str) -> str:
    """Why the published image needs a rebuild although nothing changed here; '' if it does not."""
    repository = entry["repository"]
    newest = newest_in_line(list_tags(repository), entry["version"])
    if not newest:
        return "never published"
    reference = f"{repository}:{newest}"
    if labels_of(reference).get("org.opencontainers.image.base.digest") != digest_of(base):
        return f"{base} has moved"
    if missing := PLATFORMS.keys() - platforms_of(reference).keys():
        return f"not published for {', '.join(sorted(missing))}"
    for platform in PLATFORMS:
        scan = ["trivy", "image", "--quiet", "--exit-code", "10", "--ignore-unfixed", "--scanners", "vuln"]
        scan += ["--severity", "CRITICAL,HIGH", "--ignorefile", ".trivyignore", "--platform", platform, reference]
        if code := subprocess.run(scan, stdout=sys.stderr).returncode:
            # Rebuilding is the safe answer to a scan that failed: the build scans again.
            found = "a fix is available for a critical or high vulnerability" if code == 10 else "the scan failed"
            return f"{found} ({platform})"
    return ""


def earlier_attempt(entry: dict) -> str:
    """The version an earlier attempt of this run already published from this commit, or ''."""
    if int(os.environ["GITHUB_RUN_ATTEMPT"]) == 1:
        return ""
    repository = entry["repository"]
    tag = published_by_run(list_tags(repository), entry["version"], int(os.environ["GITHUB_RUN_NUMBER"]))
    if tag and labels_of(f"{repository}:{tag}").get("org.opencontainers.image.revision") == os.environ["GITHUB_SHA"]:
        return parse_immutable(tag)[0]
    return ""


# ── Commands ────────────────────────────────────────────────────────────────


def _output(**values: str) -> None:
    lines = "".join(f"{k.replace('_', '-')}<<EOF_{k}\n{v}\nEOF_{k}\n" for k, v in values.items())
    with open(os.environ.get("GITHUB_OUTPUT", "/dev/stdout"), "a", encoding="utf-8") as output:
        output.write(lines)


def _manifest_at(commit: str) -> list[dict]:
    shown = subprocess.run(["git", "show", f"{commit}:{MANIFEST}"], text=True, capture_output=True)
    return load_manifest(shown.stdout) if shown.returncode == 0 else []


def cmd_matrix(args: argparse.Namespace) -> None:
    """Which images to build, as two GitHub Actions matrices: per image, and per image and platform."""
    entries = load_manifest(Path(MANIFEST).read_text())
    if args.only:
        if unknown := set(args.only.split()) - {e["name"] for e in entries}:
            raise Refused(f"not in {MANIFEST}: {', '.join(sorted(unknown))}")
        entries = [e for e in entries if e["name"] in args.only.split()]
    elif args.stale:
        reasons = {
            (e["name"], e["version"]): rebuild_reason(e, base_image(Path(e["dockerfile"]).read_text(), e.get("build-args", {})))
            for e in entries
        }
        for (name, version), reason in reasons.items():
            print(f"{name} {version}: {reason or 'up to date'}", file=sys.stderr)
        entries = [e for e in entries if reasons[e["name"], e["version"]]]
    elif args.since and args.since.strip("0"):
        changed = _run("git", "diff", "--name-only", f"{args.since}...HEAD").split()
        old = _manifest_at(args.since)
        if not any(f.startswith(tuple(args.rebuild_all_on)) for f in changed):
            entries = [e for e in entries if is_affected(e, old, changed, Path(e["dockerfile"]).read_text())]
    # Resolved once, so that every platform of an image is built on the same release of its base.
    for e in entries:
        e["base"] = base_image(Path(e["dockerfile"]).read_text(), e.get("build-args", {}))
        e["base-digest"] = digest_of(e["base"])
    builds = [{**e, "platform": p, "runner": runner} for e in entries for p, runner in PLATFORMS.items()]
    _output(any=str(bool(entries)).lower(), matrix=json.dumps({"include": entries}), builds=json.dumps({"include": builds}))


def cmd_prepare(args: argparse.Namespace) -> None:
    """Pin the base image; find out whether an earlier attempt of this run already published."""
    entry = json.loads(os.environ["IMAGE_JSON"])
    build_args = entry.get("build-args", {})
    base, digest = entry["base"], entry["base-digest"]
    name = base.split("@")[0]
    contexts = dict(entry.get("build-contexts", {}))
    if "@" not in base:
        contexts[base] = f"docker-image://{name}@{digest}"
    _output(
        base_name=name,
        base_digest=digest,
        build_args="\n".join(f"{k}={v}" for k, v in build_args.items()),
        build_contexts="\n".join(f"{k}={v}" for k, v in contexts.items()),
        created=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        published_version=earlier_attempt(entry) if args.release else "",
    )


def cmd_version(args: argparse.Namespace) -> None:
    """Read the software's version from the built image, and check its architecture."""
    entry = json.loads(os.environ["IMAGE_JSON"])
    platform = _run("docker", "image", "inspect", "--format", "{{.Os}}/{{.Architecture}}", args.image).strip()
    if platform != entry["platform"]:
        raise Refused(f"the image is {platform}, not {entry['platform']}")
    version = entry["version"]
    if "version-command" in entry:
        command = entry["version-command"] + " 2>&1"
        run = ["docker", "run", "--rm", "--network", "none", "--entrypoint", "sh", args.image, "-c", command]
        version = version_from_output(_run(*run), version)
    _output(version=version)


def cmd_same_layers(args: argparse.Namespace) -> None:
    """The pushed image must be the one that was scanned and tested, apart from its labels."""
    tested = json.loads(_run("docker", "image", "inspect", args.tested))[0]["RootFS"]["Layers"]
    if config_of(args.pushed)["rootfs"]["diff_ids"] != tested:
        raise Refused(f"{args.pushed} does not have the layers of the image that was scanned and tested")


def cmd_record(args: argparse.Namespace) -> None:
    """Note what this platform's build pushed, for `assemble`."""
    platform = json.loads(os.environ["IMAGE_JSON"])["platform"]
    folder = Path(args.folder)
    folder.mkdir(parents=True, exist_ok=True)
    built = {"platform": platform, "version": args.version, "digest": args.digest}
    (folder / f"{platform.replace('/', '-')}.json").write_text(json.dumps(built))


def cmd_assemble(args: argparse.Namespace) -> None:
    """Join the platforms into one image, without a tag."""
    entry = json.loads(os.environ["IMAGE_JSON"])
    repository = entry["repository"]
    if args.release and (earlier := earlier_attempt(entry)):
        _output(version=earlier, digest="")
        return
    built = {b["platform"]: b for b in (json.loads(f.read_text()) for f in sorted(Path(args.folder).glob("*.json")))}
    if missing := PLATFORMS.keys() - built.keys():
        raise Refused(f"{entry['name']} {entry['version']}: {', '.join(sorted(missing))} did not pass, so nothing is published")
    versions = {b["version"] for b in built.values()}
    if len(versions) != 1:
        raise Refused(f"the platforms contain different versions: {', '.join(sorted(versions))}")
    sources = [f"{repository}@{built[p]['digest']}" for p in PLATFORMS]
    joined = json.loads(_run("docker", "buildx", "imagetools", "create", "--dry-run", *sources))
    digest = put_manifest(repository, joined)
    if (published := platforms_of(f"{repository}@{digest}").keys()) != PLATFORMS.keys():
        raise Refused(f"the joined image has {', '.join(sorted(published))}")
    _output(version=versions.pop(), digest=digest)


def cmd_evidence(args: argparse.Namespace) -> None:
    """Save the SBOM and provenance of every platform, and list the platform digests they belong to."""
    folder = Path(args.folder)
    folder.mkdir(parents=True, exist_ok=True)
    platforms = platforms_of(args.reference)
    for field, inner, name in (("SBOM", "SPDX", "sbom"), ("Provenance", "SLSA", "provenance")):
        found = json.loads(_run("docker", "buildx", "imagetools", "inspect", args.reference, "--format", "{{json .%s}}" % field))
        for platform in platforms:
            (folder / f"{name}-{platform.replace('/', '-')}.json").write_text(json.dumps(found[platform][inner]))
    _output(platforms="\n".join(f"{p.replace('/', '-')} {digest}" for p, digest in platforms.items()))


def cmd_publish(args: argparse.Namespace) -> None:
    """Write this build's tags."""
    entry = json.loads(os.environ["IMAGE_JSON"])
    repository = entry["repository"]
    if not args.release:
        suffix = "" if entry["top-line"] else f"-{entry['version']}"
        point_tag(repository, f"dev-{os.environ['GITHUB_SHA'][:7]}{suffix}", args.digest)
        return
    if args.digest:
        date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d")
        write_once(repository, f"{args.version}-{date}.{os.environ['GITHUB_RUN_NUMBER']}", args.digest)
    move_tags(repository, args.version, entry["top-line"])


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    matrix = commands.add_parser("matrix", help=cmd_matrix.__doc__)
    matrix.add_argument("--since", default="", help="commit: only images that changed after it")
    matrix.add_argument("--stale", action="store_true", help="only images whose published copy is out of date")
    matrix.add_argument("--only", default="", help="image names, separated by spaces")
    matrix.add_argument("--rebuild-all-on", action="append", default=[], help="with --since: path that affects every image")
    prepare = commands.add_parser("prepare", help=cmd_prepare.__doc__)
    version = commands.add_parser("version", help=cmd_version.__doc__)
    version.add_argument("image")
    layers = commands.add_parser("same-layers", help=cmd_same_layers.__doc__)
    layers.add_argument("tested")
    layers.add_argument("pushed")
    publish = commands.add_parser("publish", help=cmd_publish.__doc__)
    publish.add_argument("--version", default="")
    publish.add_argument("--digest", default="", help="empty: an earlier attempt wrote the immutable tag")
    record = commands.add_parser("record", help=cmd_record.__doc__)
    record.add_argument("folder")
    record.add_argument("--version", required=True)
    record.add_argument("--digest", required=True)
    assemble = commands.add_parser("assemble", help=cmd_assemble.__doc__)
    assemble.add_argument("folder", help="what `record` wrote for every platform")
    evidence = commands.add_parser("evidence", help=cmd_evidence.__doc__)
    evidence.add_argument("reference")
    evidence.add_argument("folder")
    for command in (prepare, assemble, publish):
        command.add_argument("--release", action="store_true", help="a build of main")
    args = parser.parse_args(argv)
    try:
        globals()["cmd_" + args.command.replace("-", "_")](args)
    except Refused as refusal:
        print(f"::error::{refusal}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
