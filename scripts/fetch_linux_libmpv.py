#!/usr/bin/env python3
"""Fetch the locked Linux libmpv prefix and optional ABI compatibility library.

Every archive is verified before extraction. Compatibility libraries are staged
inside the prefix, never installed into the build machine's system directories.
"""

import argparse
import hashlib
import json
import platform
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_LOCK = ROOT / "mpv-build.lock.json"
DOWNLOAD_CHUNK_SIZE = 1024 * 1024


def fetch_checked(url: str, checksum: str, destination: Path) -> bool:
    print(f"fetching {url}", flush=True)
    digest = hashlib.sha256()
    with urllib.request.urlopen(url) as response, destination.open("wb") as archive:
        while chunk := response.read(DOWNLOAD_CHUNK_SIZE):
            digest.update(chunk)
            archive.write(chunk)
    if digest.hexdigest() != checksum:
        print(
            f"Error: {destination.name}: SHA-256 {digest.hexdigest()} does not match "
            f"locked {checksum}",
            file=sys.stderr,
        )
        return False
    return True


def stage_compatibility(lock_path: Path, machine: str, scratch: Path) -> tuple[Path, Path] | None:
    lock = json.loads(lock_path.read_text(encoding="utf-8"))
    if lock.get("formatVersion") != 1 or lock.get("package") != "libdisplay-info1":
        raise ValueError("Unsupported libmpv compatibility manifest")
    entry = lock["assets"].get(machine)
    if entry is None:
        raise ValueError(f"{lock_path}: no compatibility asset for {machine!r}")
    archive = scratch / "libdisplay-info1.deb"
    if not fetch_checked(entry["url"], entry["sha256"], archive):
        return None
    extracted = scratch / "compat"
    subprocess.run(["dpkg-deb", "-x", str(archive), str(extracted)], check=True)
    libraries = [
        path for path in (extracted / "usr/lib").rglob("libdisplay-info.so.*")
        if path.is_file() and not path.is_symlink()
    ]
    if len(libraries) != 1:
        raise ValueError("Compatibility package must contain exactly one display-info library")
    notice = extracted / "usr/share/doc/libdisplay-info1/copyright"
    if not notice.is_file():
        raise ValueError("Compatibility package is missing its copyright notice")
    return libraries[0], notice


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lock", type=Path, default=DEFAULT_LOCK)
    parser.add_argument("--dest", type=Path, default=Path("libmpv-prefix"))
    parser.add_argument(
        "--compat-lock",
        type=Path,
        help="stage the checksum-locked libdisplay-info.so.1 package for this architecture",
    )
    args = parser.parse_args()
    if shutil.which("zstd") is None:
        print("Error: zstd is required to extract the libmpv archive", file=sys.stderr)
        return 1
    if args.compat_lock is not None and shutil.which("dpkg-deb") is None:
        print("Error: dpkg-deb is required to extract the compatibility package", file=sys.stderr)
        return 1

    lock = json.loads(args.lock.read_text(encoding="utf-8"))
    group = lock["artifacts"]["linux"]
    machine = platform.machine()
    entry = group["assets"].get(machine)
    if entry is None:
        print(
            f"Error: {args.lock}: no linux asset for {machine!r} "
            f"(locked: {', '.join(sorted(group['assets']))})",
            file=sys.stderr,
        )
        return 1
    with tempfile.TemporaryDirectory(prefix="narvia-libmpv-") as temporary:
        scratch = Path(temporary)
        archive = scratch / entry["asset"]
        if not fetch_checked(f"{group['assetBase']}/{entry['asset']}", entry["checksum"], archive):
            return 1
        compatibility = None
        if args.compat_lock is not None:
            try:
                compatibility = stage_compatibility(args.compat_lock, machine, scratch)
            except ValueError as error:
                print(f"Error: {error}", file=sys.stderr)
                return 1
            if compatibility is None:
                return 1
        args.dest.mkdir(parents=True, exist_ok=True)
        subprocess.run(["tar", "--zstd", "-xf", str(archive), "-C", str(args.dest)], check=True)
        if compatibility is not None:
            library, notice = compatibility
            destination = args.dest / "lib"
            destination.mkdir(parents=True, exist_ok=True)
            shutil.copy2(library, destination / library.name)
            soname = destination / "libdisplay-info.so.1"
            soname.unlink(missing_ok=True)
            soname.symlink_to(library.name)
            licenses = args.dest / "share/licenses/libdisplay-info1"
            licenses.mkdir(parents=True, exist_ok=True)
            shutil.copy2(notice, licenses / "copyright")
    return 0


if __name__ == "__main__":
    sys.exit(main())
