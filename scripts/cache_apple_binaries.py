#!/usr/bin/env python3
"""Populate SwiftPM's binary cache without changing package pins or checksums.

SwiftPM 6.2 keys artifacts by the mangled ORIGINAL URL. Download with a unique
query to obtain a fresh GitHub redirect, then verify the pinned manifest SHA-256
before atomically installing the file. SwiftPM also performs its own check.
No credentials are read or attached to these public requests.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from http.client import IncompleteRead
import hashlib
import json
from pathlib import Path
import re
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import Request, urlopen
import uuid

ROOT = Path(__file__).resolve().parents[1]
RETRYABLE = {408, 429, 500, 502, 503, 504, 618}
MAX_BYTES = 1024 * 1024 * 1024


def validate_lock(root: Path = ROOT) -> dict:
    lock = json.loads((root / "scripts/apple-binaries.lock.json").read_text())
    if lock.get("schemaVersion") != 1 or lock.get("package") != "mpv-build":
        raise ValueError("unsupported Apple binary lock")
    if lock.get("repository") != "https://github.com/edde746/mpv-build":
        raise ValueError("unexpected Apple package repository")
    if not re.fullmatch(r"[0-9a-f]{40}", lock.get("revision", "")):
        raise ValueError("invalid Apple package revision")
    if not re.fullmatch(r"[0-9a-f]{64}", lock.get("manifestSha256", "")):
        raise ValueError("invalid Apple manifest checksum")
    for platform in ("ios", "macos", "tvos"):
        for workspace in ("Runner.xcworkspace", "Runner.xcodeproj/project.xcworkspace"):
            path = root / platform / workspace / "xcshareddata/swiftpm/Package.resolved"
            pins = json.loads(path.read_text())["pins"]
            matches = [pin for pin in pins if pin["identity"] == lock["package"]]
            if len(matches) != 1 or matches[0]["location"] != lock["repository"] or matches[0]["state"]["revision"] != lock["revision"]:
                raise ValueError(f"{path}: binary lock does not match SwiftPM pin")
    artifacts = lock.get("artifacts", [])
    if not artifacts:
        raise ValueError("empty Apple binary lock")
    names, keys = set(), set()
    for artifact in artifacts:
        name, url, checksum = artifact["name"], artifact["url"], artifact["sha256"]
        parts = urlsplit(url)
        if (not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name)
                or parts.scheme != "https" or parts.netloc != "github.com"
                or parts.query or parts.fragment or not url.isascii()
                or not re.fullmatch(r"/(?:mpvkit|edde746)/[A-Za-z0-9_.-]+/releases/download/[^/]+/[^/]+\.zip", parts.path)
                or not re.fullmatch(r"[0-9a-f]{64}", checksum)):
            raise ValueError(f"invalid Apple artifact: {name}")
        key = cache_key(url)
        if name in names or key in keys:
            raise ValueError(f"duplicate Apple artifact: {name}")
        names.add(name)
        keys.add(key)
    return lock


def cache_key(url: str) -> str:
    # Accepted URLs are ASCII and start with https, so the extended C99
    # Unicode/prefix rules reduce to this replacement.
    return re.sub(r"[^A-Za-z0-9_]", "_", url)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def verify_manifest(lock: dict) -> None:
    url = f"https://raw.githubusercontent.com/edde746/mpv-build/{lock['revision']}/Package.swift"
    with urlopen(Request(url, headers={"User-Agent": "Narvia-build"}), timeout=60) as response:
        manifest = response.read(1024 * 1024 + 1)
    if hashlib.sha256(manifest).hexdigest() != lock["manifestSha256"]:
        raise ValueError("pinned upstream Apple manifest checksum mismatch")
    targets = [dict(zip(("name", "url", "sha256"), match)) for match in re.findall(
        r'\.binaryTarget\(\s*name:\s*"([^"]+)",\s*url:\s*"([^"]+)",\s*checksum:\s*"([0-9a-f]{64})"\s*\)',
        manifest.decode(),
    )]
    if targets != lock["artifacts"]:
        raise ValueError("Apple binary lock differs from pinned upstream manifest")


def cache_artifact(artifact: dict, cache_dir: Path, attempts: int = 4) -> str:
    name = artifact["name"]
    destination = cache_dir / cache_key(artifact["url"])
    if destination.is_file() and sha256(destination) == artifact["sha256"]:
        return f"verified cache: {name}"
    cache_dir.mkdir(parents=True, exist_ok=True)
    for attempt in range(attempts):
        # Never log signed redirect URLs, response bodies, or request headers.
        request = Request(artifact["url"] + "?narvia_download=" + uuid.uuid4().hex,
                          headers={"Accept": "application/octet-stream", "User-Agent": "Narvia-build"})
        temporary = None
        try:
            with tempfile.NamedTemporaryFile(dir=cache_dir, prefix=".narvia-download-", delete=False) as output:
                temporary = Path(output.name)
                with urlopen(request, timeout=120) as response:
                    if response.status != 200:
                        raise ValueError(f"{name}: unexpected HTTP status {response.status}")
                    size = 0
                    while block := response.read(1024 * 1024):
                        size += len(block)
                        if size > MAX_BYTES:
                            raise ValueError(f"{name}: binary archive exceeds size limit")
                        output.write(block)
                    length = response.headers.get("Content-Length")
                    if length is not None and size != int(length):
                        raise URLError("incomplete binary archive")
            if sha256(temporary) != artifact["sha256"]:
                raise ValueError(f"{name}: upstream binary checksum mismatch")
            temporary.replace(destination)
            return f"downloaded and verified: {name}"
        except (HTTPError, URLError, TimeoutError, ConnectionError, IncompleteRead) as error:
            if isinstance(error, HTTPError) and error.code not in RETRYABLE:
                raise RuntimeError(f"{name}: HTTP {error.code}") from None
            if attempt + 1 == attempts:
                status = f"HTTP {error.code}" if isinstance(error, HTTPError) else type(error).__name__
                raise RuntimeError(f"{name}: download failed after {attempts} attempts ({status})") from None
            print(f"retrying {name}: attempt {attempt + 2}/{attempts}", flush=True)
            time.sleep(2 ** attempt)
        finally:
            if temporary is not None:
                temporary.unlink(missing_ok=True)
    raise AssertionError("unreachable")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-dir", type=Path)
    parser.add_argument("--check", action="store_true", help="validate local locks only")
    args = parser.parse_args()
    lock = validate_lock()
    if args.check:
        print(f"Apple binary lock matches all six SwiftPM locks ({len(lock['artifacts'])} artifacts).")
        return 0
    if args.cache_dir is None:
        parser.error("--cache-dir is required for downloads")
    verify_manifest(lock)
    with ThreadPoolExecutor(max_workers=4) as pool:
        for result in pool.map(lambda artifact: cache_artifact(artifact, args.cache_dir), lock["artifacts"]):
            print(result, flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
