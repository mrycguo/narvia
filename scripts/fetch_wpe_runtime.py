#!/usr/bin/env python3
"""Fetch the checksum-locked WPE SDK; --archive supports offline rebuilds."""
import argparse
import hashlib
import json
import platform
from pathlib import Path
import shutil
import subprocess
import tempfile
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dest", required=True, type=Path)
    parser.add_argument("--archive", type=Path, help="use an already downloaded, still checksum-verified SDK")
    parser.add_argument("--artifact-fallback", action="store_true",
                        help="bootstrap an unpublished SDK from its immutable Actions run")
    args = parser.parse_args()
    lock = json.loads((ROOT / "linux/packaging/wpe-runtime.lock.json").read_text())
    machine = platform.machine()
    entry = lock["assets"].get(machine)
    if entry is None:
        raise RuntimeError("No WPE SDK for architecture: " + machine)
    cache = ROOT / ".cache/wpe-runtime"
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="fetch-", dir=cache) as temporary:
        archive = args.archive or Path(temporary) / entry["name"]
        if args.archive is None:
            try:
                with urllib.request.urlopen(lock["assetBase"] + "/" + entry["name"], timeout=60) as response, archive.open("wb") as output:
                    shutil.copyfileobj(response, output, length=1024 * 1024)
            except urllib.error.HTTPError as error:
                if not args.artifact_fallback or error.code != 404:
                    raise
                subprocess.run([
                    "gh", "run", "download", str(lock["sdkBuildRun"]),
                    "--repo", "mrycguo/narvia", "--name", entry["name"].removesuffix(".tar.zst"),
                    "--dir", temporary,
                ], check=True)
        if digest(archive) != entry["sha256"]:
            raise RuntimeError("WPE SDK checksum mismatch; nothing extracted")
        args.dest.mkdir(parents=True, exist_ok=True)
        subprocess.run(["tar", "--zstd", "-xf", str(archive), "-C", str(args.dest)], check=True)
    metadata = json.loads((args.dest / "share/narvia-wpe/runtime-inputs.json").read_text())
    if metadata["source"]["sha256"] != lock["sha256"] or metadata["architecture"] != machine:
        raise RuntimeError("WPE SDK build metadata does not match this source/architecture")
    print("Verified and extracted WPE " + lock["version"] + " SDK for " + machine)


if __name__ == "__main__":
    main()
