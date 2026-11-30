#!/usr/bin/env python3
"""Assemble source-identity and byte-hash metadata for a complete distribution.

This runs in the protected main build. It does not create a GitHub Release.
Installed application acceptance remains a separate publication requirement.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

from prepare_release import validate

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from pubspec_version import parse_pubspec_version


def assemble(directory, tag, commit):
    version, _ = parse_pubspec_version((ROOT / "pubspec.yaml").read_text())
    if tag.removeprefix("v") != version.split("+", 1)[0]:
        raise ValueError("Distribution tag does not match the source version")
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise ValueError("Distribution source requires a full commit")
    subprocess.run([sys.executable, str(ROOT / "scripts/checks/check_narvia_identity.py")], check=True)
    contract = json.loads((ROOT / "docs/narvia/release-contract.json").read_text())
    hashes = {}
    for entry in contract["assets"]:
        name = entry["narvia"]
        matches = [path for path in directory.rglob(name) if path.is_file() and not path.is_symlink()]
        if len(matches) != 1 or matches[0].stat().st_size == 0:
            raise ValueError("Distribution asset must exist exactly once and be nonempty: " + name)
        with matches[0].open("rb") as stream:
            hashes[name] = hashlib.file_digest(stream, "sha256").hexdigest()
    metadata_dir = directory / "metadata"
    metadata_dir.mkdir(parents=True, exist_ok=True)
    manifest = metadata_dir / "narvia-distribution.json"
    manifest.write_text(json.dumps({
        "repository": contract["repository"],
        "commit": commit,
        "tag": tag,
        "displayName": contract["identity"]["displayName"],
        "bundleId": contract["identity"]["bundleId"],
        "identityEvidence": "Source platform configurations passed check_narvia_identity.py; installed acceptance is a separate release gate.",
        "sha256": hashes,
    }, indent=2) + "\n")
    # Reuse the publication validator, including appcast ownership and every
    # exact byte hash, so assembly cannot invent a weaker release contract.
    validate(directory, tag, commit)
    return manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--assets", type=Path, required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--commit", required=True)
    args = parser.parse_args()
    try:
        manifest = assemble(args.assets, args.tag, args.commit)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Distribution assembly failed: {error}\n")
    print("Assembled complete source-identity/hash manifest: " + str(manifest))


if __name__ == "__main__":
    main()
