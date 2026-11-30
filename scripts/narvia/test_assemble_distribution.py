#!/usr/bin/env python3
"""Exercise complete assembly, incomplete builds and publication tamper rejection."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).parent))
from assemble_distribution import assemble
from prepare_release import validate
sys.path.insert(0, str(ROOT / "scripts"))
from pubspec_version import parse_pubspec_version


class DistributionAssemblyTest(unittest.TestCase):
    def stage(self, root):
        tag = parse_pubspec_version((ROOT / "pubspec.yaml").read_text())[0].split("+")[0]
        contract = json.loads((ROOT / "docs/narvia/release-contract.json").read_text())
        for entry in contract["assets"]:
            (root / entry["narvia"]).write_bytes(b"asset fixture")
        enclosures = "".join(
            f'<enclosure url="https://github.com/mrycguo/narvia/releases/download/{tag}/{name}"/>'
            for name in ("narvia-macos.dmg", "narvia-windows-installer.exe")
        )
        (root / "appcast.xml").write_text("<rss><channel><item>" + enclosures + "</item></channel></rss>")
        return tag

    def test_complete_build_can_be_assembled_and_validated(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tag = self.stage(root)
            manifest = assemble(root, tag, "a" * 40)
            metadata = json.loads(manifest.read_text())
            self.assertEqual(len(metadata["sha256"]), 23)
            self.assertEqual(len(validate(root, tag, "a" * 40)), 25)

    def test_missing_platform_asset_is_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tag = self.stage(root)
            (root / "narvia-linux-arm64.flatpak").unlink()
            with self.assertRaisesRegex(ValueError, "narvia-linux-arm64.flatpak"):
                assemble(root, tag, "a" * 40)

    def test_modified_installer_is_rejected_at_publication(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tag = self.stage(root)
            assemble(root, tag, "a" * 40)
            (root / "narvia-macos.dmg").write_bytes(b"changed after assembly")
            with self.assertRaisesRegex(ValueError, "hash missing or mismatched"):
                validate(root, tag, "a" * 40)

    def test_tag_from_another_source_version_is_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.stage(root)
            with self.assertRaisesRegex(ValueError, "source version"):
                assemble(root, "9999.0.0", "a" * 40)


if __name__ == "__main__":
    unittest.main()
