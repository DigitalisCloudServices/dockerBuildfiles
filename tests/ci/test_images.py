"""Version and tag rules (.github/actions/publish-image/images.py), against a registry kept in memory.

Usage: python3 -m unittest discover -s tests/ci -p 'test_*.py'
"""

import base64
import contextlib
import hashlib
import http.server
import io
import json
import os
import runpy
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
ACTION = ROOT / ".github/actions/publish-image"
sys.path.insert(0, str(ACTION))
import images  # noqa: E402

D1, D2, D3 = ("sha256:" + c * 64 for c in "123")
ENV = {"GITHUB_SHA": "abcdef1234567890", "GITHUB_RUN_NUMBER": "57", "GITHUB_RUN_ATTEMPT": "1"}


class FakeRegistry:
    """Stands in for `docker` (imagetools, run, image inspect) and for the tag list."""

    def __init__(self, **tags):
        self.tags = {t.replace("_", "-"): d for t, d in tags.items()}
        self.labels: dict[str, dict] = {}
        self.writes: list[str] = []
        self.on_list = lambda: None
        self.output = ""
        self.layers = {"tested": ["a"], "pushed": ["a"]}
        self.architecture = "linux/amd64"
        self.platforms: dict[str, list] = {}

    def list_tags(self, _repository):
        self.on_list()
        return list(self.tags)

    def digest(self, reference):
        return reference.split("@")[1] if "@" in reference else self.tags[reference.rsplit(":", 1)[1]]

    def run(self, *command):
        if command[:5] == ("docker", "buildx", "imagetools", "create", "--dry-run"):
            return json.dumps({"mediaType": "index", "manifests": [m for ref in command[5:] for m in self.index(ref)]})
        if command[:4] == ("docker", "buildx", "imagetools", "create"):
            tag = command[5].rsplit(":", 1)[1]
            self.tags[tag] = self.digest(command[6])
            self.writes.append(tag)
            return ""
        if command[:5] == ("docker", "buildx", "imagetools", "inspect", "--raw"):
            return json.dumps({"manifests": self.index(command[5])})
        if command[:4] == ("docker", "buildx", "imagetools", "inspect"):
            if command[-1] in ("{{json .SBOM}}", "{{json .Provenance}}"):
                inner = "SPDX" if "SBOM" in command[-1] else "SLSA"
                return json.dumps({p: {inner: {"of": p}} for p in images.platforms_of(command[4])})
            if command[-1] == "{{.Manifest.Digest}}":
                return self.digest(command[4]) + "\n"
            labels = self.labels.get(self.digest(command[4]))
            return json.dumps({"config": {"Labels": labels}, "rootfs": {"diff_ids": self.layers["pushed"]}})
        if command[:4] == ("docker", "image", "inspect", "--format"):
            return self.architecture + "\n"
        if command[:3] == ("docker", "image", "inspect"):
            return json.dumps([{"RootFS": {"Layers": self.layers["tested"]}}])
        return self.output

    def index(self, reference):
        """The manifests behind a reference: its platforms (both unless set), each with an attestation."""
        digest = self.digest(reference)
        attestation = {"digest": "att", "platform": {"os": "unknown", "architecture": "unknown"}}
        both = [{"digest": a + digest[7:], "platform": {"os": "linux", "architecture": a}} for a in ("amd64", "arm64")]
        return self.platforms.get(digest, [*both, attestation])

    def put(self, _repository, manifest):
        digest = "sha256:" + hashlib.sha256(json.dumps(manifest).encode()).hexdigest()
        self.platforms[digest] = manifest["manifests"]
        return digest

    def installed(self):
        return mock.patch.multiple(images, _run=self.run, list_tags=self.list_tags, put_manifest=self.put)


class Versions(unittest.TestCase):
    def test_order(self):
        ordered = ["1.0-alpha1", "1.0-beta.2", "1.0-rc1", "1.0-rc2", "1.0", "1.0.1", "1.4", "1.4g", "1.9", "1.10",
                   "10.2", "10.2p1", "10.2p2", "10.10p1", "22"]
        self.assertEqual(sorted(reversed(ordered), key=images.version_key), ordered)

    def test_unknown_forms_are_refused(self):
        for version in ("latest", "1.2.3+build", "1.2.3.4.5", "1.2-foo", "v1.2", ""):
            with self.subTest(version), self.assertRaises(images.Refused):
                images.version_key(version)

    def test_minor_line(self):
        for version, line in {"12.3.4": "12.3", "10.2p1": "10.2", "2.11.4.1": "2.11", "8.12": None, "22": None}.items():
            with self.subTest(version):
                self.assertEqual(images.minor_line(version), line)

    def test_in_line(self):
        for version, line, expected in (("12.3.4", "12.3", True), ("12.30.1", "12.3", False), ("10.3p1", "10.3", True),
                                        ("22.9.0", "22", True), ("12.3.4", "12.3.4", True), ("1123", "11.3", False)):
            with self.subTest(version=version, line=line):
                self.assertEqual(images.in_line(version, line), expected)

    def test_version_from_real_output(self):
        for text, line, version in (
            ("mariadbd  Ver 12.3.4-MariaDB for Linux on x86_64 (MariaDB Server)", "12.3", "12.3.4"),
            ("OpenSSH_10.3p1, OpenSSL 3.5.4 30 Sep 2026", "10.3", "10.3p1"),
            ("nginx version: nginx/1.30.4", "1.30", "1.30.4"),
            ("Redis server v=8.12.1 sha=00000000:0 malloc=jemalloc-5.3.0 bits=64", "8.12", "8.12.1"),
            ("v22.22.3", "22", "22.22.3"),
            ("    public const VERSION = '5.2.3';", "5.2", "5.2.3"),
            ("ProxySQL version 3.0.14-247-g663aed3, codename Truls", "3.0", "3.0.14"),
            ("tool 2.0.0-rc.1", "2.0", "2.0.0-rc.1"),
        ):
            with self.subTest(text):
                self.assertEqual(images.version_from_output(text, line), version)

    def test_the_image_must_contain_the_promised_line(self):
        with self.assertRaisesRegex(images.Refused, "says 12.3, the built image contains 11.8.6"):
            images.version_from_output("mariadbd Ver 11.8.6-MariaDB", "12.3")
        with self.assertRaisesRegex(images.Refused, "no version"):
            images.version_from_output("command not found", "12.3")


class MovingTags(unittest.TestCase):
    def test_all_three_move_to_a_newer_version(self):
        tags = ["12.3.3-20270101.9", "12.3.4-20270102.10", "latest", "dev-abc1234", "20260101-101010", "x-20270101.1"]
        new = "12.3.4-20270102.10"
        self.assertEqual(images.moving_tags(tags, "12.3.4", True), {"12.3.4": new, "12.3": new, "latest": new})

    def test_an_older_line_keeps_its_own_tags_and_never_latest(self):
        tags = ["12.3.4-20270101.9", "11.8.6-20270105.20"]
        expected = {"11.8.6": "11.8.6-20270105.20", "11.8": "11.8.6-20270105.20"}
        self.assertEqual(images.moving_tags(tags, "11.8.6", False), expected)
        # not even before the newer line has been published
        self.assertNotIn("latest", images.moving_tags(tags[1:], "11.8.6", False))

    def test_the_top_line_does_not_downgrade(self):
        tags = ["12.3.4-20270101.9", "12.3.3-20270109.30", "13.0.1-20270108.29"]
        plan = images.moving_tags(tags, "12.3.3", True)
        self.assertEqual(plan, {"12.3.3": "12.3.3-20270109.30", "12.3": "12.3.4-20270101.9", "latest": "13.0.1-20270108.29"})

    def test_same_version_orders_by_date_then_run_as_a_number(self):
        tags = ["1.2.3-20270102.9", "1.2.3-20270102.10", "1.2.3-20270101.99"]
        self.assertEqual(images.moving_tags(tags, "1.2.3", True)["latest"], "1.2.3-20270102.10")

    def test_a_prerelease_moves_only_its_own_tag(self):
        tags = ["2.0.0-rc1-20270109.9", "1.9.0-20270101.1"]
        self.assertEqual(images.moving_tags(tags, "2.0.0-rc1", True), {"2.0.0-rc1": tags[0]})
        self.assertEqual(images.moving_tags(tags, "1.9.0", True)["latest"], tags[1])

    def test_version_forms_without_a_separate_minor_line(self):
        self.assertEqual(images.moving_tags(["22-20270101.1"], "22", True), {"22": "22-20270101.1", "latest": "22-20270101.1"})
        self.assertEqual(set(images.moving_tags(["10.3p1-20270101.1"], "10.3p1", True)), {"10.3p1", "10.3", "latest"})

    def test_published_by_run(self):
        tags = ["latest", "12.3.4-20270101.57", "11.8.6-20270101.57", "12.3.4-20270102.58"]
        self.assertEqual(images.published_by_run(tags, "11.8", 57), "11.8.6-20270101.57")
        self.assertIsNone(images.published_by_run(tags, "12.3", 59))

    def test_newest_in_line(self):
        tags = ["latest", "12.3.3-20270109.9", "12.3.4-20270101.10", "12.3.4-20270101.9", "11.8.6-20270201.1"]
        self.assertEqual(images.newest_in_line(tags, "12.3"), "12.3.4-20270101.10")
        self.assertIsNone(images.newest_in_line(tags, "10.6"))


class Writing(unittest.TestCase):
    def test_an_immutable_tag_is_never_overwritten(self):
        registry = FakeRegistry(**{"1.2.3-20270101.57": D1})
        with registry.installed(), self.assertRaisesRegex(images.Refused, "never written twice"):
            images.write_once("docker.io/x/y", "1.2.3-20270101.57", D2)
        self.assertEqual((registry.writes, registry.tags["1.2.3-20270101.57"]), ([], D1))

    def test_a_tag_that_did_not_arrive_fails_the_build(self):
        registry = FakeRegistry()
        with registry.installed(), mock.patch.object(images, "digest_of", return_value=D2):
            with self.assertRaisesRegex(images.Refused, "after writing"):
                images.point_tag("docker.io/x/y", "latest", D1)

    def test_moving_tags_follow_a_build_that_another_run_publishes_meanwhile(self):
        registry = FakeRegistry(**{"1.2.3-20270101.57": D1})
        calls = iter([None, lambda: registry.tags.update({"1.2.3-20270101.58": D2}), None])
        registry.on_list = lambda: (next(calls, None) or (lambda: None))()
        with registry.installed(), contextlib.redirect_stderr(io.StringIO()):
            images.move_tags("docker.io/x/y", "1.2.3", True)
        self.assertEqual({registry.tags[t] for t in ("1.2.3", "1.2", "latest")}, {D2})

    def test_only_tags_that_changed_are_written_again(self):
        registry = FakeRegistry(**{"1.2.3-20270101.57": D1})
        calls = iter([None, lambda: registry.tags.update({"1.3.0-20270101.58": D2}), None])
        registry.on_list = lambda: (next(calls, None) or (lambda: None))()
        with registry.installed(), contextlib.redirect_stderr(io.StringIO()):
            images.move_tags("docker.io/x/y", "1.2.3", True)
        self.assertEqual(registry.writes, ["1.2.3", "1.2", "latest", "latest"])


class Manifest(unittest.TestCase):
    ENTRY = {"name": "redis", "version": "8.12", "version-command": "v", "context": "images", "dockerfile": "images/redis8/Dockerfile"}

    def load(self, *changes):
        return images.load_manifest(json.dumps({"registry": "docker.io/x", "images": [{**self.ENTRY, **c} for c in changes]}))

    def test_this_repository(self):
        entries = images.load_manifest((ROOT / "images.json").read_text())
        listed = {e["dockerfile"] for e in entries}
        present = {str(p.relative_to(ROOT)) for p in (ROOT / "images").glob("*/Dockerfile")}
        self.assertEqual(listed, present, "every Dockerfile is in images.json, and only those")
        for entry in entries:
            with self.subTest(entry["name"], version=entry["version"]):
                self.assertTrue((ROOT / entry["context"]).is_dir())
                for test in entry.get("tests", []):
                    self.assertTrue((ROOT / test).is_file(), test)
                base = images.base_image((ROOT / entry["dockerfile"]).read_text(), entry.get("build-args", {}))
                self.assertNotRegex(base, r"(?i)(:latest|[-:](rc|beta|alpha))", "a tag upstream never republishes, or any version")
        for name in {e["name"] for e in entries}:
            self.assertEqual(sum(e["top-line"] for e in entries if e["name"] == name), 1)

    def test_top_line(self):
        old, new = self.load({"version": "7.4"}, {"version": "8.12"})
        self.assertEqual((old["top-line"], new["top-line"]), (False, True))

    def test_mistakes_are_refused(self):
        for message, changes in {
            "missing": ({"name": "a"},),
            "unknown field gar": ({"gar": 1},),
            "not a valid image name": ({"name": "Redis"},),
            "numbers and dots": ({"version": "8.x"},),
            "listed twice": ({}, {}),
        }.items():
            with self.subTest(message), self.assertRaisesRegex(images.Refused, message):
                if message == "missing":
                    images.load_manifest('{"registry": "docker.io/x", "images": [{"name": "a"}]}')
                self.load(*changes)
        own = {k: v for k, v in self.ENTRY.items() if k != "version-command"}
        with self.assertRaisesRegex(images.Refused, "complete"):
            images.load_manifest(json.dumps({"registry": "docker.io/x", "images": [own]}))
        self.assertTrue(images.load_manifest(json.dumps({"registry": "docker.io/x", "images": [{**own, "version": "1.0.0"}]})))

    def test_the_registry_is_set_in_one_place(self):
        self.assertEqual(self.load({})[0]["repository"], "docker.io/x/redis")
        for registry in ("", "docker.io", "example/", "https://docker.io/x"):
            with self.subTest(registry), self.assertRaisesRegex(images.Refused, "host and a namespace"):
                images.load_manifest(json.dumps({"registry": registry, "images": []}))
        moved = images.load_manifest(json.dumps({"registry": "docker.io/y", "images": [self.ENTRY]}))[0]
        self.assertTrue(images.is_affected(moved, self.load({}), [], ""), "a new registry publishes every image there")
        namespace = json.loads((ROOT / "images.json").read_text())["registry"].split("/", 1)[1]
        tracked = subprocess.run(["git", "grep", "-lF", namespace + "/"], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(tracked.stdout, "", "only images.json names the account")

    def test_is_affected(self):
        entry = self.load({"build-contexts": {"common": "public/images/shared"}})[0]
        uses, plain = "COPY shared/x.sh /x", "COPY x /x"
        for changed, dockerfile, expected in (
            (["images/redis8/entrypoint.sh"], plain, True),
            (["images/redis/entrypoint.sh"], plain, False),
            (["images/shared/x.sh"], uses, True),
            (["images/shared/x.sh"], plain, False),
            (["public"], plain, True),
            (["README.md"], uses, False),
        ):
            with self.subTest(changed=changed, dockerfile=dockerfile):
                self.assertEqual(images.is_affected(entry, [entry], changed, dockerfile), expected)
        self.assertTrue(images.is_affected(entry, [{**entry, "version": "8.11"}], [], plain), "its images.json entry changed")

    def test_base_image(self):
        for dockerfile, args, base in (
            ("ARG V=11.8\nARG W='2'\nFROM golang:1 AS gosu\nFROM mariadb:${V}\nARG X=1\nCOPY --from=gosu /a /a", {"V": "12.3"}, "mariadb:12.3"),
            ("FROM --platform=linux/amd64 a:1 AS Up\nFROM b:1\nFROM up", {}, "a:1"),
            ("FROM a:1@sha256:0", {}, "a:1@sha256:0"),
        ):
            with self.subTest(base):
                self.assertEqual(images.base_image(dockerfile, args), base)
        with self.assertRaisesRegex(images.Refused, "no FROM"):
            images.base_image("RUN true", {})


class Registry(unittest.TestCase):
    """list_tags against a real HTTP server: sign-in, paging, and errors that must not look like 'no tags'."""

    def setUp(self):
        seen = self.seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def reply(self, code, body, **headers):
                self.send_response(code)
                for name, value in headers.items():
                    self.send_header(name.replace("_", "-"), value)
                self.end_headers()
                self.wfile.write(json.dumps(body).encode())

            def do_PUT(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                seen.append((self.path, self.headers.get("Authorization"), self.headers["Content-Type"], body))
                me = f"http://localhost:{self.server.server_port}"
                if "/basic/" in self.path and not self.headers.get("Authorization"):
                    self.reply(401, {}, WWW_Authenticate='Basic realm="r"')
                elif "/basic/" not in self.path and self.headers.get("Authorization") != "Bearer T" or "/forbidden/" in self.path:
                    self.reply(401, {}, WWW_Authenticate=f'Bearer realm="{me}/token",scope="repository:x:pull,push"')
                else:
                    self.reply(201, {})

            def do_GET(self):
                seen.append((self.path, self.headers.get("Authorization")))
                me = f"http://localhost:{self.server.server_port}"
                if self.path.startswith("/token"):
                    self.reply(200, {"access_token": "T"} if "private" in self.path else {"token": "T"})
                elif "/gone/" in self.path:
                    self.reply(404, {})
                elif "/broken/" in self.path:
                    self.reply(500, {})
                elif "/forbidden/" in self.path or self.headers.get("Authorization") != "Bearer T":
                    self.reply(401, {}, WWW_Authenticate=f'Bearer realm="{me}/token",service="s",scope="{self.path.split("/")[2]}"')
                elif "last=" in self.path:
                    self.reply(200, {"tags": ["c"]})
                elif "/empty/" in self.path:
                    self.reply(200, {"tags": None})
                else:
                    self.reply(200, {"tags": ["a", "b"]}, Link=f'<{self.path}&last=b>; rel="next"')

        self.server = http.server.ThreadingHTTPServer(("localhost", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.host = f"localhost:{self.server.server_port}"
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.home = Path(home.name)
        patched = mock.patch.dict(os.environ, {"DOCKER_CONFIG": home.name})
        patched.start()
        self.addCleanup(patched.stop)

    def test_pages_and_anonymous_sign_in(self):
        self.assertEqual(images.list_tags(f"{self.host}/public/x"), ["a", "b", "c"])
        self.assertEqual(next(a for p, a in self.seen if p.startswith("/token")), None)

    def test_uses_the_login_docker_stored(self):
        login = base64.b64encode(b"user:pass").decode()
        (self.home / "config.json").write_text(json.dumps({"auths": {self.host: {"auth": login}}}))
        images.list_tags(f"{self.host}/private/x")
        self.assertIn("Basic " + login, [a for _, a in self.seen])

    def test_no_repository_and_no_tags(self):
        self.assertEqual(images.list_tags(f"{self.host}/gone/x"), [])
        self.assertEqual(images.list_tags(f"{self.host}/empty/x"), [])

    def test_any_other_error_stops_the_build(self):
        for path in ("broken", "forbidden"):
            with self.subTest(path), self.assertRaises(images.urllib.error.HTTPError) as caught:
                images.list_tags(f"{self.host}/{path}/x")
            caught.exception.close()

    def test_writes_a_manifest_under_its_own_digest(self):
        login = base64.b64encode(b"user:pass").decode()
        (self.home / "config.json").write_text(json.dumps({"auths": {self.host: {"auth": login}}}))
        for path, authorization in (("bearer", "Bearer T"), ("basic", "Basic " + login)):
            with self.subTest(path):
                digest = images.put_manifest(f"{self.host}/{path}/x", {"mediaType": "index", "manifests": []})
                address, sent, media_type, body = self.seen[-1]
                self.assertEqual(address, f"/v2/{path}/x/manifests/{digest}")
                self.assertEqual((sent, media_type), (authorization, "index"))
                self.assertEqual("sha256:" + hashlib.sha256(body).hexdigest(), digest)
        self.assertIn("Basic " + login, [s[1] for s in self.seen if s[0].startswith("/token")])
        with self.assertRaises(images.urllib.error.HTTPError) as caught:
            images.put_manifest(f"{self.host}/forbidden/x", {"mediaType": "index"})
        caught.exception.close()

    def test_registry_addresses(self):
        self.assertEqual(images._registry("docker.io/a/b"), ("https://registry-1.docker.io", "a/b", "https://index.docker.io/v1/"))
        self.assertEqual(images._registry("r.example/a/b"), ("https://r.example", "a/b", "r.example"))

    def test_run_returns_output_and_raises(self):
        self.assertEqual(images._run("echo", "x"), "x\n")
        with self.assertRaises(subprocess.CalledProcessError):
            images._run("false")

    def test_labels_of_a_multi_platform_index(self):
        answer = json.dumps({"linux/amd64": {"config": {"Labels": {"a": "b"}}}})
        with mock.patch.object(images, "_run", return_value=answer):
            self.assertEqual(images.labels_of("x"), {"a": "b"})


class Commands(unittest.TestCase):
    """The command line, in a small repository with two images."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(folder.name)
        self.out = Path(folder.name, "out")
        environment = mock.patch.dict(os.environ, {**ENV, "GITHUB_OUTPUT": str(self.out)})
        environment.start()
        self.addCleanup(environment.stop)
        common = {"version-command": "v", "context": "images"}
        self.entries = [
            {"name": "db", "version": "12.3", "dockerfile": "images/db/Dockerfile", "build-args": {"V": "12.3.4"}, **common},
            {"name": "db", "version": "11.8", "dockerfile": "images/db/Dockerfile", **common},
            {"name": "own", "version": "1.0.0", "dockerfile": "images/own/Dockerfile", "context": "images"},
        ]
        self.write("images.json", json.dumps({"registry": "docker.io/x", "images": self.entries}))
        self.write("images/db/Dockerfile", "ARG V=11.8\nFROM base/db:${V}\n")
        self.write("images/own/Dockerfile", "FROM base/own:1@sha256:0\n")
        self.git("init", "-q")
        self.commit()
        self.registry = FakeRegistry(**{"12.3.4": D3, "11.8": D3, "1": D3})
        self.platform = "linux/amd64"

    def git(self, *args):
        identity = ("-c", "user.name=t", "-c", "user.email=t@example.test")
        return subprocess.run(["git", *identity, *args], check=True, capture_output=True, text=True).stdout.strip()

    def commit(self):
        self.git("add", "images.json", "images")
        self.git("commit", "-qm", "x")
        return self.git("rev-parse", "HEAD")

    def write(self, path, text):
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        Path(path).write_text(text)

    def call(self, *args, entry=None):
        """(exit code, GITHUB_OUTPUT values, stderr)"""
        self.out.write_text("")
        loaded = images.load_manifest(Path("images.json").read_text())
        chosen = loaded[entry or 0]
        base = images.base_image(Path(chosen["dockerfile"]).read_text(), chosen.get("build-args", {}))
        chosen |= {"base": base, "base-digest": D3, "platform": self.platform}
        os.environ["IMAGE_JSON"] = json.dumps(chosen)
        errors = io.StringIO()
        with self.registry.installed() as _, contextlib.redirect_stderr(errors):
            code = images.main(list(args))
        parts = self.out.read_text().split("EOF_")
        values = {parts[i].split("\n")[-1][:-2]: parts[i + 1].partition("\n")[2].rstrip("\n") for i in range(0, len(parts) - 1, 2)}
        return code, values, errors.getvalue()

    def chosen(self, *args):
        real = subprocess.run
        with mock.patch.object(FakeRegistry, "run", lambda _, *c: real(c, check=True, text=True, stdout=subprocess.PIPE).stdout):
            with mock.patch.object(images, "digest_of", return_value=D3):
                code, values, _ = self.call("matrix", *args)
        self.assertEqual(code, 0)
        names = [(e["name"], e["version"]) for e in json.loads(values["matrix"])["include"]]
        self.assertEqual(values["any"], str(bool(names)).lower())
        self.builds = json.loads(values["builds"])["include"]
        self.assertEqual([(b["name"], b["version"], b["platform"]) for b in self.builds],
                         [(*name, platform) for name in names for platform in images.PLATFORMS])
        return names

    ALL = [("db", "12.3"), ("db", "11.8"), ("own", "1.0.0")]

    def test_matrix(self):
        self.assertEqual(self.chosen(), self.ALL)
        self.assertEqual(self.chosen("--only", "own"), self.ALL[2:])
        self.assertEqual(self.chosen("--since", "0" * 40), self.ALL)
        self.assertEqual(self.chosen("--since", "HEAD"), [])
        start = self.git("rev-parse", "HEAD")
        self.entries[1]["build-args"] = {"V": "11.8.6"}
        self.write("images.json", json.dumps({"registry": "docker.io/x", "images": self.entries}))
        entry_changed = self.commit()
        self.assertEqual(self.chosen("--since", start), self.ALL[1:2])
        self.write("images/own/run.sh", "x")
        self.commit()
        self.assertEqual(self.chosen("--since", entry_changed), self.ALL[2:])
        self.assertEqual(self.chosen("--since", entry_changed, "--rebuild-all-on", "images/own/"), self.ALL)

    def test_each_platform_is_built_on_its_own_runner_from_one_base(self):
        self.chosen("--only", "own")
        self.assertEqual({b["platform"]: b["runner"] for b in self.builds},
                         {"linux/amd64": "ubuntu-24.04", "linux/arm64": "ubuntu-24.04-arm"})
        self.assertEqual({(b["base"], b["base-digest"]) for b in self.builds}, {("base/own:1@sha256:0", D3)})

    def test_matrix_when_images_json_is_new(self):
        self.git("rm", "-q", "--cached", "images.json")
        self.git("commit", "-qm", "x")
        before = self.git("rev-parse", "HEAD")
        self.commit()
        self.assertEqual(self.chosen("--since", before), self.ALL)

    def test_matrix_refuses_an_unknown_name(self):
        code, _, errors = self.call("matrix", "--only", "own nope")
        self.assertEqual((code, "nope" in errors), (1, True))

    def stale(self, trivy=0):
        with mock.patch.object(images.subprocess, "run", return_value=mock.Mock(returncode=trivy)) as run:
            _, values, errors = self.call("matrix", "--stale")
        return [e["name"] for e in json.loads(values["matrix"])["include"]], errors, run

    def test_matrix_of_stale_images(self):
        base = {"org.opencontainers.image.base.digest": D3}
        self.registry.tags |= {"12.3.4-20270101.1": D1, "12.3.4-20270101.2": D2, "1.0.0-20270101.1": D2}
        self.registry.labels = {D1: {}, D2: base}
        names, errors, run = self.stale()
        self.assertEqual(names, ["db", "own"])  # 11.8 was never published; own is built on another digest
        self.assertIn("db 12.3: up to date", errors)
        self.assertIn("db 11.8: never published", errors)
        self.assertIn("own 1.0.0: base/own:1@sha256:0 has moved", errors)
        self.assertEqual(run.call_args[0][0][-1], "docker.io/x/db:12.3.4-20270101.2")
        self.assertIn("db 12.3: a fix is available", self.stale(trivy=10)[1])
        self.assertIn("db 12.3: the scan failed", self.stale(trivy=1)[1])
        scanned = [call[0][0][call[0][0].index("--platform") + 1] for call in run.call_args_list]
        self.assertEqual(scanned.count("linux/arm64"), scanned.count("linux/amd64"))
        self.registry.platforms[D2] = [{"digest": "a", "platform": {"os": "linux", "architecture": "amd64"}}]
        self.assertIn("db 12.3: not published for linux/arm64", self.stale()[1])

    def test_prepare_pins_the_base(self):
        code, values, _ = self.call("prepare")
        self.assertEqual((code, values["base-name"], values["base-digest"]), (0, "base/db:12.3.4", D3))
        self.assertEqual(values["build-args"], "V=12.3.4")
        self.assertEqual(values["build-contexts"], f"base/db:12.3.4=docker-image://base/db:12.3.4@{D3}")
        self.assertEqual(self.call("prepare", entry=2)[1]["build-contexts"], "", "a base with a digest needs no pin")

    def attempt(self, number, *args):
        with mock.patch.dict(os.environ, {"GITHUB_RUN_ATTEMPT": str(number)}):
            return self.call("prepare", *args)[1]["published-version"]

    def test_a_rerun_reuses_what_the_first_attempt_published(self):
        self.registry.tags["12.3.4-20270101.57"] = D1
        self.registry.labels[D1] = {"org.opencontainers.image.revision": ENV["GITHUB_SHA"]}
        self.assertEqual(self.attempt(2, "--release"), "12.3.4")
        self.assertEqual(self.attempt(1, "--release"), "")
        self.assertEqual(self.attempt(2), "")
        self.registry.labels[D1] = {"org.opencontainers.image.revision": "other"}
        self.assertEqual(self.attempt(2, "--release"), "")
        del self.registry.tags["12.3.4-20270101.57"]
        self.assertEqual(self.attempt(2, "--release"), "")

    def test_version(self):
        self.registry.output = "db 12.3.4"
        self.assertEqual(self.call("version", "candidate")[1]["version"], "12.3.4")
        self.assertEqual(self.call("version", "candidate", entry=2)[1]["version"], "1.0.0")
        self.registry.output = "db 12.4.0"
        self.assertEqual(self.call("version", "candidate")[0], 1)
        self.registry.output, self.platform = "db 12.3.4", "linux/arm64"
        code, _, errors = self.call("version", "candidate")
        self.assertEqual((code, "the image is linux/amd64, not linux/arm64" in errors), (1, True))

    def record(self, platform, digest, version="12.3.4"):
        self.platform = platform
        self.assertEqual(self.call("record", "built", "--version", version, "--digest", digest)[0], 0)
        arch = platform.split("/")[1]
        self.registry.platforms[digest] = [{"digest": arch, "platform": {"os": "linux", "architecture": arch}}]

    def test_assemble_joins_the_platforms_without_a_tag(self):
        self.record("linux/arm64", D2)
        self.record("linux/amd64", D1)
        code, values, _ = self.call("assemble", "built", "--release")
        self.assertEqual((code, values["version"], self.registry.writes), (0, "12.3.4", []))
        with self.registry.installed():
            self.assertEqual(images.platforms_of(f"x@{values['digest']}"), {"linux/amd64": "amd64", "linux/arm64": "arm64"})
        evidence = self.call("evidence", f"x@{values['digest']}", "evidence")[1]
        self.assertEqual(evidence["platforms"], "linux-amd64 amd64\nlinux-arm64 arm64")
        self.assertEqual(json.loads(Path("evidence/sbom-linux-arm64.json").read_text()), {"of": "linux/arm64"})
        self.assertEqual(json.loads(Path("evidence/provenance-linux-amd64.json").read_text()), {"of": "linux/amd64"})

    def test_assemble_refuses_an_image_with_a_platform_missing(self):
        code, _, errors = self.call("assemble", "built", "--release")
        self.assertEqual((code, "linux/amd64, linux/arm64 did not pass" in errors), (1, True))
        self.record("linux/amd64", D1)
        code, _, errors = self.call("assemble", "built", "--release")
        self.assertEqual((code, "db 12.3: linux/arm64 did not pass" in errors, self.registry.writes), (1, True, []))

    def test_assemble_refuses_platforms_that_differ(self):
        self.record("linux/amd64", D1)
        self.record("linux/arm64", D2, version="12.3.5")
        code, _, errors = self.call("assemble", "built", "--release")
        self.assertEqual((code, "different versions: 12.3.4, 12.3.5" in errors), (1, True))
        self.record("linux/arm64", D2)
        self.registry.platforms[D2] = []
        code, _, errors = self.call("assemble", "built", "--release")
        self.assertEqual((code, "the joined image has linux/amd64" in errors), (1, True))

    def test_assemble_after_an_attempt_that_published(self):
        self.registry.tags["12.3.4-20270101.57"] = D1
        self.registry.labels[D1] = {"org.opencontainers.image.revision": ENV["GITHUB_SHA"]}
        with mock.patch.dict(os.environ, {"GITHUB_RUN_ATTEMPT": "2"}):
            code, values, _ = self.call("assemble", "built", "--release")
        self.assertEqual((code, values["version"], values["digest"]), (0, "12.3.4", ""))

    def test_same_layers(self):
        self.assertEqual(self.call("same-layers", "candidate", f"x@{D1}")[0], 0)
        self.registry.layers["pushed"] = ["b"]
        self.assertEqual(self.call("same-layers", "candidate", f"x@{D1}")[0], 1)

    def publish(self, *args, entry=0):
        return self.call("publish", *args, entry=entry)[0]

    def test_publish_release(self):
        self.assertEqual(self.publish("--release", "--version", "12.3.4", "--digest", D1), 0)
        immutable = [t for t in self.registry.writes if images.parse_immutable(t)]
        self.assertRegex(immutable[0], r"^12\.3\.4-\d{8}\.57$")
        self.assertEqual(self.registry.writes, [*immutable, "12.3.4", "12.3", "latest"])
        # The same run number again: refused, and nothing moves.
        self.assertEqual(self.publish("--release", "--version", "12.3.4", "--digest", D2), 1)
        self.assertEqual(self.registry.tags["latest"], D1)
        # An older line: its own tags only.
        self.assertEqual(self.publish("--release", "--version", "11.8.6", "--digest", D2, entry=1), 0)
        self.assertEqual((self.registry.tags["latest"], self.registry.tags["11.8"]), (D1, D2))

    def test_publish_after_a_failed_attempt_only_moves_tags(self):
        self.registry.tags = {"12.3.4-20270101.57": D1}
        self.assertEqual(self.publish("--release", "--version", "12.3.4", "--digest", ""), 0)
        self.assertEqual(self.registry.writes, ["12.3.4", "12.3", "latest"])

    def test_publish_from_a_branch_writes_only_a_dev_tag(self):
        self.publish("--version", "12.3.4", "--digest", D1)
        self.publish("--version", "11.8.6", "--digest", D2, entry=1)
        self.assertEqual(self.registry.writes, ["dev-abcdef1", "dev-abcdef1-11.8"])

    def test_as_a_script(self):
        script = str(ACTION / "images.py")
        with mock.patch.object(sys, "argv", [script, "matrix", "--only", "nope"]), contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as caught:
                runpy.run_path(script, run_name="__main__")
        self.assertEqual(caught.exception.code, 1)


if __name__ == "__main__":
    unittest.main()
