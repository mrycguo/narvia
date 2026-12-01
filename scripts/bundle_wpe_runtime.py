#!/usr/bin/env python3
"""Stage the matched WPE library, workers and resources inside a Linux bundle."""
import argparse
import json
from pathlib import Path
import shutil

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", required=True, type=Path)
    parser.add_argument("--bundle", required=True, type=Path)
    args = parser.parse_args()
    sdk, bundle = args.sdk.resolve(), args.bundle.resolve()
    lock = json.loads((ROOT / "linux/packaging/wpe-runtime.lock.json").read_text())
    metadata = json.loads((sdk / "share/narvia-wpe/runtime-inputs.json").read_text())
    if metadata["source"]["sha256"] != lock["sha256"]:
        raise RuntimeError("WPE SDK does not match the source lock")
    required = [
        sdk / "lib/libWPEWebKit-2.0.so.1",
        sdk / "lib/wpe-webkit-2.0/injected-bundle/libWPEInjectedBundle.so",
        *[sdk / "libexec/wpe-webkit-2.0" / name for name in
          ("WPEWebProcess", "WPENetworkProcess", "WPEGPUProcess")],
    ]
    for path in required:
        if not path.is_file():
            raise RuntimeError("Missing WPE runtime input: " + str(path))
    lib = bundle / "lib"
    lib.mkdir(parents=True, exist_ok=True)
    for path in (sdk / "lib").glob("libWPEWebKit-2.0.so*"):
        target = lib / path.name
        target.unlink(missing_ok=True)
        if path.is_symlink():
            target.symlink_to(path.readlink())
        else:
            shutil.copy2(path, target)
    runtime = lib / "wpe-webkit-2.0"
    shutil.copytree(sdk / "lib/wpe-webkit-2.0", runtime, dirs_exist_ok=True)
    shutil.copytree(sdk / "libexec/wpe-webkit-2.0", runtime, dirs_exist_ok=True)
    shutil.copytree(sdk / "share/wpe-webkit-2.0", runtime / "share", dirs_exist_ok=True)
    shutil.copy2(ROOT / "linux/packaging/wpe-runtime-env.sh", runtime / "runtime-env.sh")
    # The verified source archive and relocation builder travel with each
    # package, so recipients can rebuild this LGPL dependency independently.
    shutil.copytree(sdk / "share/narvia-wpe", bundle / "data/licenses/narvia-wpe", dirs_exist_ok=True)
    print("Bundled matched WPE library, three workers, injected bundle and resources.")


if __name__ == "__main__":
    main()
