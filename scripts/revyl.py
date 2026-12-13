#!/usr/bin/env python3
"""Build RemoteFiles locally and open the demo on one free Revyl simulator."""

import argparse
import fcntl
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def revyl(*args, pass_fds=()):
    result = subprocess.run(["revyl", *args, "--json"], cwd=ROOT, text=True, capture_output=True,
                            pass_fds=pass_fds)
    # Upload failures can include the entire signed storage URL.
    if result.stderr:
        print(re.sub(r'(https://[^/\s"]+)/[^\s"]*\?[^\s"]+', r'\1/[redacted]', result.stderr),
              file=sys.stderr, end="")
    result.check_returncode()
    return json.loads(result.stdout)


def require_free_minutes():
    billing = revyl("billing", "status")
    minutes = (billing.get("free_minutes") or {}).get("ios_left")
    if (billing.get("plan") != "free" or billing.get("payg_enrolled") is not False
            or type(minutes) is not int or minutes < 1):
        sys.exit("Cannot confirm free iOS minutes with pay-as-you-go off. Check 'revyl billing status'.")
    print(f"Revyl Free: {minutes} iOS simulator minutes remaining.", flush=True)


def runtime_for(model):
    targets = revyl("device", "targets", "--platform", "ios")["ios"]
    versions = [target["Runtime"] for target in targets if target["Model"] == model]
    compatible = [version for version in versions if int(version.split()[1].split(".")[0]) >= 27]
    if not compatible:
        sys.exit(f"No iOS 27+ target for {model}. Check 'revyl device targets --platform ios'.")
    return max(compatible, key=lambda version: tuple(map(int, version.split()[1].split("."))))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-only", action="store_true", help="Build locally without login or upload")
    parser.add_argument("--model", default="iPhone 18 Pro", help="Revyl iOS 27+ model (default: %(default)s)")
    parser.add_argument("--no-open", action="store_true", help="Print the viewer URL without opening it")
    args = parser.parse_args(argv)
    config = revyl("config", "show")["configuration"]
    recipe = config["build"]["profiles"]["preview"]["ios"]
    if not args.build_only:
        if not revyl("auth", "status")["authenticated"]:
            subprocess.run(["revyl", "auth", "login"], cwd=ROOT, check=True)
        require_free_minutes()
        runtime = runtime_for(args.model)

    # The bundle stays mutable until the CLI has archived it for upload.
    with (ROOT / ".revyl/build.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit("Another Revyl launcher is already building or uploading in this checkout.")
        # Keep the lock if the launcher is terminated while a child still uses the bundle.
        held = (lock.fileno(),)
        for command in recipe["build_commands"]:
            subprocess.run(shlex.split(command), cwd=ROOT, check=True, pass_fds=held)
        bundle = ROOT / recipe["output_path"]
        subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True, pass_fds=held)
        print(bundle, flush=True)
        if args.build_only:
            return

        print(f"Uploading {bundle.name} to Revyl…", flush=True)
        upload = revyl("build", "upload", "--file", str(bundle), "--platform", "ios",
                       "--app", recipe["app_id"], pass_fds=held)
    build_id = upload["build"]["build_id"]
    if not build_id:
        sys.exit("Revyl returned no build ID. No simulator started.")
    # A first build may take a while, and the allowance is shared across the organisation.
    require_free_minutes()
    subprocess.run([
        "revyl", "device", "start", "--platform", "ios", "--computer=none",
        "--device-model", args.model, "--os-version", runtime, "--build-version-id", build_id,
        "--timeout", str(config["session"]["idle_timeout_seconds"]),
        "--fast", "--no-inherited-launch-vars", "--launch-arg=--demo",
        *(["--no-open"] if args.no_open else []),
    ], cwd=ROOT, check=True)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
    except (OSError, KeyError, TypeError, ValueError) as error:
        sys.exit(f"Revyl setup failed: {error}")
