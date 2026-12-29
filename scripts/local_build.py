#!/usr/bin/env python3
"""Run focused local checks in a stable build directory shared by Git worktrees."""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
INPUTS = ("Package.swift", "Package.resolved", "Sources", "Vendor", "Tests", "App", "RemoteFiles.xcodeproj", "Fixtures")
SCHEMES = {"RemoteFilesTests": "RemoteFilesCoreCI", "RemoteFilesUITests": "RemoteFiles",
           "RemoteFilesAccessibilityUITests": "RemoteFilesAccessibility"}


def cache_path():
    common = subprocess.check_output(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
                                     cwd=ROOT, text=True).strip()
    key = hashlib.sha256(os.fsencode(Path(common).resolve())).hexdigest()[:16]
    return Path.home() / "Library/Caches/RemoteFiles/LocalBuilds" / key


def sync(source, target):
    """Keep unchanged mtimes. Git checkout times need not reflect content changes."""
    if source.is_symlink() or target.is_symlink():
        raise ValueError(f"Unexpected symlink at {source} or {target}")
    if source.is_dir():
        if target.is_file():
            target.unlink()
        target.mkdir(exist_ok=True)
        names = {p.name for p in source.iterdir()} - {".git", ".build", ".swiftpm", "xcuserdata", ".DS_Store"}
        for old in target.iterdir():
            if old.name not in names:
                if old.is_dir() and not old.is_symlink():
                    shutil.rmtree(old)
                else:
                    old.unlink()
        for name in names:
            sync(source / name, target / name)
    elif source.is_file():
        if target.is_dir():
            shutil.rmtree(target)
        if not target.exists() or source.read_bytes() != target.read_bytes():
            shutil.copy(source, target)
    else:
        raise ValueError(f"Missing or unsupported input {source}")


def command(args, cache):
    if args.action == "swift":
        return ["swift", "test", "-j", "2", "--force-resolved-versions", "--filter", args.filter]
    bundle = args.only.split("/")[0]
    build = ["xcodebuild", "-jobs", "2", "-project", "RemoteFiles.xcodeproj", "-scheme", SCHEMES[bundle],
             "-configuration", "Debug", "-destination",
             "platform=iOS Simulator,id=" + args.simulator if args.simulator else "generic/platform=iOS Simulator",
             "-derivedDataPath", str(cache / "DerivedData"), "-onlyUsePackageVersionsFromResolvedFile",
             "ARCHS=" + platform.machine(), "CODE_SIGNING_ALLOWED=YES", "CODE_SIGN_IDENTITY=-",
             "-only-testing:" + args.only]
    if args.simulator:
        return build + ["-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never", "test"]
    return build + ["build-for-testing"]


def run(args, cache):
    cache.mkdir(mode=0o700, parents=True, exist_ok=True)
    source = cache / "source"
    if cache.is_symlink() or source.is_symlink():
        raise ValueError(f"Unexpected symlink in build cache {cache}")
    with (cache / "lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit("Local build cache busy. Run in your own checkout or retry later.") from None
        source.mkdir(exist_ok=True)
        for name in INPUTS:
            sync(ROOT / name, source / name)
        print(f"Local build in {source}", flush=True)
        os.chdir(source)
        # The build itself owns the lock, including while tests run.
        os.set_inheritable(lock.fileno(), True)
        argv = command(args, cache)
        os.execvp(argv[0], argv)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    swift = actions.add_parser("swift", help="Run matching macOS package tests")
    swift.add_argument("--filter", required=True)
    xcode = actions.add_parser("xcode", help="Build for testing, or run selected tests on a designated simulator")
    xcode.add_argument("--only", required=True, help="Bundle[/Class[/method]]")
    xcode.add_argument("--simulator", help="Dedicated simulator UDID. Omit to compile only.")
    args = parser.parse_args()
    if args.action == "xcode" and args.only.split("/")[0] not in SCHEMES:
        parser.error("Choose a test bundle from " + ", ".join(SCHEMES))
    run(args, cache_path())


if __name__ == "__main__":
    main()
