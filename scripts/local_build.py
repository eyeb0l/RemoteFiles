#!/usr/bin/env python3
"""Run focused local checks in a stable build directory shared by Git worktrees."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
INPUTS = ("Package.swift", "Package.resolved", "Sources", "Vendor", "Tests", "App", "RemoteFiles.xcodeproj", "Fixtures")
SCHEMES = {"RemoteFilesTests": "RemoteFilesCoreCI", "RemoteFilesUITests": "RemoteFiles",
           "RemoteFilesAccessibilityUITests": "RemoteFilesAccessibility"}
XCODE_RESOLVED = Path("RemoteFiles.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
SKIP_PATTERN = re.compile(r"(?:Test Case '[^']+' skipped|◇ Test .+ skipped|✔ Test .+ skipped)")


def cache_path(override=None):
    common = subprocess.check_output(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
                                     cwd=ROOT, text=True).strip()
    key = hashlib.sha256(os.fsencode(Path(common).resolve())).hexdigest()[:16]
    base = Path(override).expanduser() if override else (Path.home() / "Library/Caches/RemoteFiles/LocalBuilds")
    return base / key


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


def sync_resolved_pins(source):
    """Ensure Xcode's workspace Package.resolved matches Package.resolved and return a stable digest."""
    root_resolved = source / "Package.resolved"
    if not root_resolved.is_file():
        return None
    raw = root_resolved.read_bytes()
    xcode_resolved = source / XCODE_RESOLVED
    xcode_resolved.parent.mkdir(parents=True, exist_ok=True)
    if not xcode_resolved.is_file() or xcode_resolved.read_bytes() != raw:
        xcode_resolved.write_bytes(raw)
    try:
        pins = sorted(json.loads(raw.decode("utf-8")).get("pins", []), key=lambda pin: pin.get("identity", ""))
        canonical = json.dumps(pins, sort_keys=True, separators=(",", ":")).encode("utf-8")
        return hashlib.sha256(canonical).hexdigest()
    except (UnicodeDecodeError, ValueError):
        return hashlib.sha256(raw).hexdigest()


def normalize_selections(only):
    return [only] if isinstance(only, str) else list(only)


def scheme_for_selections(selections):
    schemes = []
    for item in selections:
        bundle = item.split("/")[0]
        if bundle not in SCHEMES:
            raise ValueError("Choose a test bundle from " + ", ".join(SCHEMES))
        scheme = SCHEMES[bundle]
        if scheme not in schemes:
            schemes.append(scheme)
    if len(schemes) != 1:
        raise ValueError("All --only selections in one run must share a single scheme.")
    return schemes[0]


def command(args, cache):
    configuration = getattr(args, "configuration", "Debug")
    if args.action == "swift":
        argv = ["swift", "test", "-j", "2", "--force-resolved-versions"]
        if configuration == "Release":
            argv.extend(["-c", "release"])
        argv.extend(["--filter", args.filter])
        return argv
    selections = normalize_selections(args.only)
    scheme = scheme_for_selections(selections)
    build = ["xcodebuild", "-jobs", "2", "-project", "RemoteFiles.xcodeproj", "-scheme", scheme,
             "-configuration", configuration, "-destination",
             "platform=iOS Simulator,id=" + args.simulator if args.simulator else "generic/platform=iOS Simulator",
             "-derivedDataPath", str(cache / "DerivedData"), "-onlyUsePackageVersionsFromResolvedFile",
             "ARCHS=" + platform.machine(), "CODE_SIGNING_ALLOWED=YES", "CODE_SIGN_IDENTITY=-"]
    if configuration == "Release":
        build.append("ENABLE_TESTABILITY=YES")
    for sel in selections:
        build.append("-only-testing:" + sel)
    if args.simulator:
        return build + ["-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never", "test"]
    return build + ["build-for-testing"]


def acquire_lock(lock_file, wait_seconds=0.0):
    deadline = time.monotonic() + max(0.0, wait_seconds)
    while True:
        try:
            fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except BlockingIOError:
            if time.monotonic() >= deadline:
                raise SystemExit("Local build cache busy. Run in your own checkout or retry later.") from None
            time.sleep(0.25)


def terminate_group(proc, grace=3.0):
    if proc is None or proc.poll() is not None:
        return
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    deadline = time.monotonic() + grace
    while proc.poll() is None and time.monotonic() < deadline:
        time.sleep(0.05)
    if proc.poll() is None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        pass


def run_checking_skips(argv, lock_fd=None):
    popen_kwargs = dict(stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
                        start_new_session=True)
    if lock_fd is not None:
        popen_kwargs["pass_fds"] = (lock_fd,)
    proc = subprocess.Popen(argv, **popen_kwargs)
    assert proc.stdout is not None
    interrupted = {"sig": None}

    def on_signal(signum, _frame):
        interrupted["sig"] = signum
        terminate_group(proc)

    old_int = signal.signal(signal.SIGINT, on_signal)
    old_term = signal.signal(signal.SIGTERM, on_signal)
    skipped = []
    try:
        for line in proc.stdout:
            sys.stdout.write(line)
            sys.stdout.flush()
            if SKIP_PATTERN.search(line):
                skipped.append(line.strip())
    finally:
        if proc.poll() is None:
            terminate_group(proc)
        proc.stdout.close()
        rc = proc.wait()
        signal.signal(signal.SIGINT, old_int)
        signal.signal(signal.SIGTERM, old_term)

    if interrupted["sig"] is not None:
        raise SystemExit(128 + interrupted["sig"])
    if rc == 0 and skipped:
        print(f"local_build: {len(skipped)} unexpected skipped test(s) detected:", file=sys.stderr)
        for line in skipped[:10]:
            print(f"  {line}", file=sys.stderr)
        raise SystemExit(1)
    raise SystemExit(128 + (-rc) if rc < 0 else rc)


def run(args, cache):
    cache.mkdir(mode=0o700, parents=True, exist_ok=True)
    source = cache / "source"
    if cache.is_symlink() or source.is_symlink():
        raise ValueError(f"Unexpected symlink in build cache {cache}")
    wait_seconds = float(getattr(args, "wait", 0.0)) if args is not None else 0.0
    fail_on_skip = bool(getattr(args, "fail_on_unexpected_skip", False)) if args is not None else False
    with (cache / "lock").open("a") as lock:
        acquire_lock(lock, wait_seconds=wait_seconds)
        source.mkdir(exist_ok=True)
        for name in INPUTS:
            sync(ROOT / name, source / name)
        pins_digest = sync_resolved_pins(source)
        print(f"Local build in {source}", flush=True)
        if pins_digest:
            print(f"PACKAGES_SHA256={pins_digest}", flush=True)
        os.chdir(source)
        argv = command(args, cache)
        if fail_on_skip:
            run_checking_skips(argv, lock_fd=lock.fileno())
        # The build itself owns the lock, including while tests run.
        os.set_inheritable(lock.fileno(), True)
        os.execvp(argv[0], argv)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-dir", help="Override root directory for shared LocalBuilds cache (e.g. external disk)")
    parser.add_argument("--wait", type=float, default=0.0, help="Seconds to wait for busy cache lock before failing (default 0)")
    parser.add_argument("--fail-on-unexpected-skip", action="store_true",
                        help="Exit non-zero if any test reports skipped, mirroring CI acceptance rules")
    actions = parser.add_subparsers(dest="action", required=True)
    swift = actions.add_parser("swift", help="Run matching macOS package tests")
    swift.add_argument("--filter", required=True)
    swift.add_argument("--configuration", default="Debug", choices=["Debug", "Release"])
    xcode = actions.add_parser("xcode", help="Build for testing, or run selected tests on a designated simulator")
    xcode.add_argument("--only", action="append", required=True, help="Bundle[/Class[/method]] (repeatable within one scheme)")
    xcode.add_argument("--simulator", help="Dedicated simulator UDID. Omit to compile only.")
    xcode.add_argument("--configuration", default="Debug", choices=["Debug", "Release"])
    args = parser.parse_args()
    if args.action == "xcode":
        try:
            scheme_for_selections(args.only)
        except ValueError as exc:
            parser.error(str(exc))
    run(args, cache_path(args.cache_dir))


if __name__ == "__main__":
    main()
