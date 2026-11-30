#!/usr/bin/env python3
"""Build the matched, relocatable WPE SDK used by Narvia Linux packages."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / "linux/packaging/wpe-runtime.lock.json"


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def prepare(cache, lock):
    archive = cache / ("wpewebkit-" + lock["version"] + ".tar.xz")
    if not archive.exists() or digest(archive) != lock["sha256"]:
        fd, temporary = tempfile.mkstemp(prefix="wpe-download-", suffix=".part", dir=cache)
        try:
            with os.fdopen(fd, "wb") as output, urllib.request.urlopen(lock["url"], timeout=60) as response:
                shutil.copyfileobj(response, output, length=1024 * 1024)
            if digest(Path(temporary)) != lock["sha256"]:
                raise RuntimeError("WPE source checksum mismatch")
            os.replace(temporary, archive)
        finally:
            Path(temporary).unlink(missing_ok=True)
    source = cache / ("wpewebkit-" + lock["version"])
    if not source.exists():
        with tarfile.open(archive) as bundle:
            bundle.extractall(cache, filter="data")
    path = source / "Source/WebKit/Shared/glib/ProcessExecutablePathGLib.cpp"
    original = path.read_text()
    marker = "// Narvia: packaged helpers are selectable in release builds."
    if marker not in original:
        old = """#if ENABLE(DEVELOPER_MODE)
    static const char* execDirectory = g_getenv("WEBKIT_EXEC_PATH");
    if (execDirectory) {"""
        new = """    // Narvia: packaged helpers are selectable in release builds.
    static const char* execDirectory = g_getenv("WEBKIT_EXEC_PATH");
    if (execDirectory && g_path_is_absolute(execDirectory)) {"""
        continuation = "    static String executablePath = getExecutablePath();"
        if original.count(old) != 1 or original.count(continuation) != 1:
            raise RuntimeError("WPE process launcher changed; review relocation patch")
        path.write_text(original.replace(old, new).replace(
            continuation, "#if ENABLE(DEVELOPER_MODE)\n" + continuation
        ))
    return source, archive


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prepare-only", action="store_true")
    args = parser.parse_args()
    lock = json.loads(LOCK.read_text())
    cache = ROOT / ".cache/wpe-runtime"
    cache.mkdir(parents=True, exist_ok=True)
    source, archive = prepare(cache, lock)
    if args.prepare_only:
        print(json.dumps({"sourceVerified": True, "patchApplied": True, "version": lock["version"]}))
        return
    build = cache / "build"
    sdk = cache / "sdk"
    # Keep the full web platform and production sandbox. WPEPlatform replaces
    # the legacy backend; the Flutter plugin uses its headless rendering API.
    options = [
        "-DPORT=WPE", "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_INSTALL_PREFIX=" + str(sdk), "-DCMAKE_INSTALL_LIBDIR=lib",
        "-DDEVELOPER_MODE=OFF", "-DENABLE_BUBBLEWRAP_SANDBOX=ON",
        "-DENABLE_WPE_PLATFORM=ON", "-DENABLE_WPE_PLATFORM_HEADLESS=ON",
        "-DENABLE_WPE_LEGACY_API=OFF", "-DENABLE_WPE_QT_API=OFF",
        "-DENABLE_DOCUMENTATION=OFF", "-DENABLE_INTROSPECTION=OFF",
        "-DENABLE_WEBDRIVER=OFF", "-DENABLE_API_TESTS=OFF",
        "-DENABLE_LAYOUT_TESTS=OFF", "-DUSE_LIBBACKTRACE=OFF",
        "-DUSE_SYSPROF_CAPTURE=OFF", "-DUSE_LD_LLD=ON",
    ]
    subprocess.run(["cmake", "-S", str(source), "-B", str(build), "-G", "Ninja", *options], check=True)
    subprocess.run(["cmake", "--build", str(build), "--parallel", os.environ.get("CMAKE_BUILD_PARALLEL_LEVEL", "2")], check=True)
    subprocess.run(["cmake", "--install", str(build), "--strip"], check=True)
    for pc in sdk.rglob("*.pc"):
        locations = {
            "prefix": "${pcfiledir}/../..", "exec_prefix": "${prefix}",
            "libdir": "${prefix}/lib", "includedir": "${prefix}/include",
            "datarootdir": "${prefix}/share", "datadir": "${prefix}/share",
        }
        pc.write_text("\n".join(
            (line.split("=", 1)[0] + "=" + locations[line.split("=", 1)[0]])
            if "=" in line and line.split("=", 1)[0] in locations else line
            for line in pc.read_text().splitlines()
        ) + "\n")
    library = next(sdk.glob("lib/libWPEWebKit-2.0.so.1.*"))
    if b"WEBKIT_EXEC_PATH\0" not in library.read_bytes():
        raise RuntimeError("Release WPE library lacks the helper-path override")
    for name in ("WPEWebProcess", "WPENetworkProcess", "WPEGPUProcess"):
        if not (sdk / "libexec/wpe-webkit-2.0" / name).is_file():
            raise RuntimeError("Missing WPE helper: " + name)
    legal = sdk / "share/narvia-wpe"
    legal.mkdir(parents=True, exist_ok=True)
    shutil.copy2(archive, legal / archive.name)
    shutil.copy2(Path(__file__), legal / "build_wpe_runtime.py")
    shutil.copy2(LOCK, legal / LOCK.name)
    for name in ("COPYING", "COPYING.LIB", "LICENSE"):
        if (source / name).is_file():
            shutil.copy2(source / name, legal / name)
    (legal / "runtime-inputs.json").write_text(json.dumps({
        "source": lock, "builderSha256": digest(Path(__file__)),
        "architecture": os.uname().machine, "cmakeOptions": options,
    }, indent=2) + "\n")
    print(json.dumps({"sdkBuilt": True, "version": lock["version"], "architecture": os.uname().machine}))


if __name__ == "__main__":
    main()
