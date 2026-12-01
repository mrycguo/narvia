#!/usr/bin/env python3
"""Regression coverage for pinned downloads, stale redirects and corrupt caches."""
import hashlib
from http.client import IncompleteRead
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError

import cache_apple_binaries as subject


class Response(io.BytesIO):
    status = 200

    def __init__(self, data):
        super().__init__(data)
        self.headers = {"Content-Length": str(len(data))}


class BinaryCacheTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.data = b"pinned binary contents"
        self.artifact = {
            "name": "Libtest",
            "url": "https://github.com/mpvkit/test-build/releases/download/1.0/Test.xcframework.zip",
            "sha256": hashlib.sha256(self.data).hexdigest(),
        }

    def test_cache_key_matches_swiftpm_original_url(self):
        self.assertEqual(subject.cache_key(self.artifact["url"]),
                         "https___github_com_mpvkit_test_build_releases_download_1_0_Test_xcframework_zip")

    def test_cached_file_is_rehashed_without_network(self):
        path = self.directory / subject.cache_key(self.artifact["url"])
        path.write_bytes(self.data)
        with patch.object(subject, "urlopen") as fetch:
            self.assertIn("verified cache", subject.cache_artifact(self.artifact, self.directory))
        fetch.assert_not_called()

    def test_618_gets_fresh_redirect_without_credentials(self):
        requests = []

        def fetch(request, **kwargs):
            requests.append(request)
            if len(requests) == 1:
                raise HTTPError(request.full_url, 618, "stale redirect", {}, None)
            return Response(self.data)

        with patch.object(subject, "urlopen", side_effect=fetch), patch.object(subject.time, "sleep"):
            subject.cache_artifact(self.artifact, self.directory)
        self.assertNotEqual(requests[0].full_url, requests[1].full_url)
        self.assertTrue(all(request.full_url.startswith(self.artifact["url"] + "?") for request in requests))
        self.assertTrue(all(not request.has_header("Authorization") for request in requests))
        self.assertEqual(list(self.directory.iterdir())[0].read_bytes(), self.data)

    def test_bad_checksum_never_replaces_valid_cache_path(self):
        path = self.directory / subject.cache_key(self.artifact["url"])
        path.write_bytes(b"old corrupt cache")
        with patch.object(subject, "urlopen", return_value=Response(b"wrong binary")) as fetch:
            with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                subject.cache_artifact(self.artifact, self.directory)
        fetch.assert_called_once()
        self.assertEqual(path.read_bytes(), b"old corrupt cache")
        self.assertEqual(list(self.directory.iterdir()), [path])

    def test_corrupt_cache_is_atomically_repaired(self):
        path = self.directory / subject.cache_key(self.artifact["url"])
        path.write_bytes(b"corrupt")
        with patch.object(subject, "urlopen", return_value=Response(self.data)):
            subject.cache_artifact(self.artifact, self.directory)
        self.assertEqual(path.read_bytes(), self.data)
        self.assertEqual(list(self.directory.iterdir()), [path])

    def test_permanent_error_is_not_retried_and_leaves_no_partial(self):
        error = HTTPError(self.artifact["url"], 404, "private response", {}, None)
        with patch.object(subject, "urlopen", side_effect=error) as fetch:
            with self.assertRaisesRegex(RuntimeError, "HTTP 404"):
                subject.cache_artifact(self.artifact, self.directory)
        fetch.assert_called_once()
        self.assertEqual(list(self.directory.iterdir()), [])

    def test_retries_are_bounded_and_partial_files_removed(self):
        error = HTTPError(self.artifact["url"], 618, "private response", {}, None)
        with patch.object(subject, "urlopen", side_effect=error) as fetch, patch.object(subject.time, "sleep"):
            with self.assertRaisesRegex(RuntimeError, "after 4 attempts"):
                subject.cache_artifact(self.artifact, self.directory)
        self.assertEqual(fetch.call_count, 4)
        self.assertEqual(list(self.directory.iterdir()), [])

    def test_truncated_http_response_is_retried(self):
        class Truncated(Response):
            def read(self, size=-1):
                raise IncompleteRead(b"partial", 100)
        with patch.object(subject, "urlopen", side_effect=[Truncated(b"x"), Response(self.data)]), patch.object(subject.time, "sleep"):
            subject.cache_artifact(self.artifact, self.directory)
        self.assertEqual(len(list(self.directory.iterdir())), 1)

    def test_upstream_manifest_checksum_and_artifact_set_are_required(self):
        manifest = ('.binaryTarget(name: "Libtest", url: "' + self.artifact["url"]
                    + '", checksum: "' + self.artifact["sha256"] + '")').encode()
        lock = {"revision": "a" * 40, "manifestSha256": hashlib.sha256(manifest).hexdigest(),
                "artifacts": [self.artifact]}
        with patch.object(subject, "urlopen", return_value=Response(manifest)):
            subject.verify_manifest(lock)
        lock["artifacts"] = []
        with patch.object(subject, "urlopen", return_value=Response(manifest)):
            with self.assertRaisesRegex(ValueError, "differs"):
                subject.verify_manifest(lock)
        with patch.object(subject, "urlopen", return_value=Response(b"moved manifest")):
            with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                subject.verify_manifest(lock)

    def test_six_platform_pins_must_match(self):
        lock = subject.validate_lock()
        (self.directory / "scripts").mkdir()
        (self.directory / "scripts/apple-binaries.lock.json").write_text(json.dumps(lock))
        for platform in ("ios", "macos", "tvos"):
            for workspace in ("Runner.xcworkspace", "Runner.xcodeproj/project.xcworkspace"):
                source = subject.ROOT / platform / workspace / "xcshareddata/swiftpm/Package.resolved"
                destination = self.directory / source.relative_to(subject.ROOT)
                destination.parent.mkdir(parents=True)
                destination.write_bytes(source.read_bytes())
        subject.validate_lock(self.directory)
        pins = json.loads(destination.read_text())
        next(pin for pin in pins["pins"] if pin["identity"] == "mpv-build")["state"]["revision"] = "a" * 40
        destination.write_text(json.dumps(pins))
        with self.assertRaisesRegex(ValueError, "does not match"):
            subject.validate_lock(self.directory)

    def test_action_precedes_every_apple_build(self):
        for name, jobs in (("build.yml", ("build-ios", "build-macos")),
                           ("narvia-ci.yml", ("macos", "macos-control"))):
            text = (subject.ROOT / ".github/workflows" / name).read_text()
            import re
            for job in jobs:
                block = re.split(r"\n  [A-Za-z0-9_-]+:\n", text.split("  " + job + ":\n", 1)[1])[0]
                self.assertEqual(block.count("uses: ./.github/actions/cache-apple-binaries"), 1)
                self.assertLess(block.index("uses: ./.github/actions/cache-apple-binaries"),
                                block.index("flutter build"))


if __name__ == "__main__":
    unittest.main()
