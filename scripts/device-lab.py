#!/usr/bin/env python3
"""Device lab: build, install and test RemoteFiles on a paired iPhone or iPad with little or no help.

Start every device session with `doctor`; it names what is missing and who has to fix it (lines
starting HUMAN: need a person). Then, typically:

  scripts/device-lab.py doctor
  scripts/device-lab.py server start                 # disposable SSH fixture + fault proxy on this Mac
  scripts/device-lab.py build                        # snapshot of this worktree, separate lab bundle ID
  scripts/device-lab.py test --suite channel         # cancellation/outage/one-channel on the device
  scripts/device-lab.py test --suite ui --look default --look dark --look large-text
  scripts/device-lab.py server stop

Queue screen (opt-in, one cold sample per invocation; no server by default):
  scripts/device-lab.py --device iPad doctor          # add --require-direct before a guest run
  scripts/device-lab.py --device iPad build --scheme RemoteFilesCoreCI --configuration Release --no-provisioning-updates
  scripts/device-lab.py --device iPad test --queue-screen download
  scripts/device-lab.py --device iPad test --queue-screen upload
For a dedicated simulator omit doctor and use --simulator UDID in the build and test commands.
Only --queue-guest ROOT TAILNET_IP:PORT uses SFTP, through an already assigned disposable
rfbench guest. This command never starts, publishes or modifies a server. See QueueScreenTests.swift.
For --queue-guest and --require-direct, set REMOTEFILES_LAB_PEER_UDID to the selected
device's UDID and REMOTEFILES_LAB_PEER to its unique iOS peer name (prefer full MagicDNS).

Everything durable lives outside /private/tmp (wiped on reboot) and outside worktrees:
  ~/Library/Developer/RemoteFilesDeviceLab            fixture, snapshot, DerivedData, saved settings
  ~/Library/Logs/RemoteFilesDeviceLab/<run>            evidence: logs, xcresults, screenshots, summary

The lab app is dev.iris.RemoteFilesLab, shown as "RF Lab": it never replaces or reads the owner's
RemoteFiles app or data, and it is never uninstalled by the lab, so its Local Network grant survives.
See docs/DEVICE_LAB.md.
"""
import argparse
import contextlib
import datetime
import errno
import fcntl
import glob
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import plistlib
import random
import re
import shlex
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent.parent
# No spaces: sshd configs and forced commands name paths inside it unquoted.
HOME = Path(os.environ.get("REMOTEFILES_LAB_HOME", Path.home() / "Library/Developer/RemoteFilesDeviceLab"))
LOGS = Path(os.environ.get("REMOTEFILES_LAB_LOGS", Path.home() / "Library/Logs/RemoteFilesDeviceLab"))
PRODUCTION_BUNDLE = "dev.iris.RemoteFiles"
LAB_BUNDLE = "dev.iris.RemoteFilesLab"
LAB_NAME = "RF Lab"
IDLE_TIMER_KEYS = ("REMOTEFILES_DEVICE_LAB", "REMOTEFILES_LAB_TIMEOUT")
AGENT_DEVICE_RUNNER = "dev.iris.devicelab.runner"
TEAM = "359794K46A"
TAILSCALE = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
PYTHON = "/usr/bin/python3"  # Little Snitch on the shared Mac allows this one for the fixture
BASE_PORT = 22360
SUITES = {
    "channel": ["RemoteFilesTests/DeviceChannelAcceptanceTests"],
    "ui": ["RemoteFilesUITests/RemoteFilesUITests"],
    # The real-server transfer journeys (docs/REAL_SERVER_ACCEPTANCE.md, 21 November 2026), with the Mac doing what a
    # person and a hand-written watcher did then: authorising the app's key, cutting the network mid-copy, comparing
    # the copies. testPreparePublicIdentity sorts first, so the key is in place before any journey connects.
    "transfers": ["RemoteFilesUITests/RealServerUITests/" + name for name in (
        "testPreparePublicIdentity",
        "testTransferStopsWhenItsNetworkIsCutAndRetryContinuesIt",
        "testTransferLeftInTheBackgroundGoesOnOrStopsAndCanBeFinished",
        "testTransferServerDocumentChangedInTheBackgroundIsReadAgainOnReturn",
        "testTwoServersStayConnectedWhileAFileCopiesBetweenThem",
        "testTransferStoppedByDisconnectKeepsItsBytesAndRetryContinuesIt",
        "testTransferCutShortByAForceQuitIsKeptAndRetryContinuesIt",
        "testUploadFilesSendsAFileChosenInTheSystemPicker",
    )],
}
TRANSFER_RATE = "16mbit"  # long enough to interrupt a 96 MiB copy, as on 21 November
TRANSFER_CUT_AT = 25 << 20  # bytes of the partial copy on the server when the network is cut
TRANSFER_CUT_SECONDS = 25
UPLOAD_NAME = "lab-upload.bin"
# Appearance variants for `test --look` and `look --preset`. Keys are devicectl's own option names.
LOOKS = {
    "default": {"mode": "light", "text-size": "large", "larger-accessibility-sizes": "off", "reduce-motion": "off",
                "reduce-transparency": "off", "increase-contrast": "off"},
    "dark": {"mode": "dark"},
    "large-text": {"larger-accessibility-sizes": "on", "text-size": "accessibility-extra-extra-extra-large"},
    "reduce-motion": {"reduce-motion": "on"},
    "reduce-transparency": {"reduce-transparency": "on"},
    "contrast": {"increase-contrast": "on"},
}
OUTCOME = re.compile(r"Test Case '-\[(\w+)\.(\w+) (\w+)\]' (passed|failed|skipped)(?: \(([\d.]+) seconds\))?")
AUTOMATION_PROMPT = "Timed out while enabling automation mode"


class LabError(Exception):
    pass


# MARK: - Processes


def run(command, timeout=120, check=True, cwd=None, env=None, capture=True, input=None):
    try:
        result = subprocess.run(command, cwd=cwd, env=env, timeout=timeout, text=True, input=input,
                                stdout=subprocess.PIPE if capture else None, stderr=subprocess.PIPE if capture else None)
    except subprocess.TimeoutExpired:
        raise LabError(f"timed out after {timeout} s: {shlex.join(map(str, command))}")
    except FileNotFoundError:
        raise LabError(f"not found: {command[0]}")
    if check and result.returncode:
        detail = ((result.stderr or "") + (result.stdout or "")).strip().splitlines()[-12:]
        raise LabError(f"exit {result.returncode}: {shlex.join(map(str, command))}\n" + "\n".join(detail))
    return result


STOP_GRACE = 30  # seconds between asking a timed-out command to stop and killing it


def stream(command, log, timeout, on_line=None, cwd=None, env=None):
    """Run a long command in its own process group, teeing to a log; on timeout, stop the group and kill it if it
    has not gone STOP_GRACE seconds later, whether or not its output has closed."""
    log.parent.mkdir(parents=True, exist_ok=True)
    with open(log, "w") as out:
        process = None
        def signal_group(number):
            # macOS answers "not permitted" for a group that has exited and has not been waited for.
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(process.pid, number)
        killer = threading.Timer(STOP_GRACE, signal_group, (signal.SIGKILL,))
        killer.daemon = True

        def stop():
            signal_group(signal.SIGTERM)
            killer.start()
        timer = threading.Timer(timeout, stop)
        timer.daemon = True
        try:
            with interrupts_deferred(signal.SIGINT, signal.SIGTERM):
                process = subprocess.Popen(command, cwd=cwd, env=env, text=True, stdout=subprocess.PIPE,
                                           stderr=subprocess.STDOUT, start_new_session=True, bufsize=1)
            timer.start()
            for line in process.stdout:
                out.write(line)
                out.flush()
                if on_line:
                    on_line(line.rstrip("\n"))
            return process.wait(), not timer.is_alive()
        finally:
            timer.cancel()
            killer.cancel()
            if process is not None and process.poll() is None:
                signal_group(signal.SIGKILL)
                process.wait()


# MARK: - devicectl


def devicectl(*args, timeout=60):
    """Run devicectl with JSON output and return its result object."""
    with tempfile.TemporaryDirectory() as directory:
        output = Path(directory) / "out.json"
        args = [str(arg) for arg in args]
        # Options go before `--`: anything after it is passed to the launched app.
        split = args.index("--") if "--" in args else len(args)
        command = ["xcrun", "devicectl", *args[:split], "-q", "-j", str(output), *args[split:]]
        result = run(command, timeout=timeout, check=False)
        data = json.loads(output.read_text()) if output.exists() and output.stat().st_size else {}
    if result.returncode:
        error = data.get("error") or {}
        reason = (error.get("userInfo") or {}).get("NSLocalizedDescription") or (result.stderr or "").strip()
        if isinstance(reason, dict):
            reason = reason.get("string") or json.dumps(reason)
        raise LabError(f"devicectl {' '.join(map(str, args[:3]))}: {reason or 'exit ' + str(result.returncode)}")
    return data.get("result") or {}


def physical_devices(listing):
    """Paired iPhones and iPads (no simulators, watches or TVs) from `devicectl list devices`."""
    devices = []
    for device in listing.get("devices", []):
        hardware, properties = device.get("hardwareProperties", {}), device.get("deviceProperties", {})
        connection = device.get("connectionProperties", {})
        if hardware.get("reality") == "simulated" or hardware.get("deviceType") not in ("iPhone", "iPad"):
            continue
        devices.append({"name": properties.get("name", "?"), "udid": hardware.get("udid"), "identifier": device.get("identifier"),
                        "type": hardware.get("deviceType"), "model": hardware.get("marketingName") or hardware.get("productType"),
                        "os": properties.get("osVersionNumber"), "build": properties.get("osBuildUpdate"),
                        "developer_mode": properties.get("developerModeStatus"), "ddi": properties.get("ddiServicesAvailable"),
                        "pairing": connection.get("pairingState"), "tunnel": connection.get("tunnelState"),
                        "transport": connection.get("transportType")})
    return devices


def resolve_device(selector=None):
    selector = selector or os.environ.get("REMOTEFILES_LAB_DEVICE")
    devices = physical_devices(devicectl("list", "devices"))
    if selector:
        wanted = selector.lower()
        matches = [d for d in devices if wanted in (str(d["udid"]).lower(), str(d["identifier"]).lower(), d["name"].lower())
                   or wanted == d["type"].lower()]
        if len(matches) != 1:
            raise LabError(f"--device {selector!r} matches {len(matches)} of: " + ", ".join(f"{d['name']} ({d['udid']})" for d in devices))
        return matches[0]
    connected = [d for d in devices if d["tunnel"] in ("connected", "disconnected")]
    if len(connected) == 1:
        return connected[0]
    if not devices:
        raise LabError("No paired iPhone or iPad. HUMAN: cable the device to this Mac once, trust it, and enable "
                       "Developer Mode; then in Xcode's Devices window tick 'Connect via network'.")
    raise LabError("Several or no reachable devices; pass --device NAME|UDID|iPhone|iPad: " +
                   ", ".join(f"{d['name']} [{d['tunnel']}]" for d in devices))


def lock_state(device):
    return devicectl("device", "info", "lockState", "--device", device["udid"], timeout=30)


def readiness(device):
    """Reasons the device can't run tests now; each (text, human)."""
    problems = []
    if device["pairing"] != "paired":
        problems.append((f"{device['name']} is not paired. HUMAN: cable it, tap Trust and enter the passcode.", True))
    # "disconnected" is an idle wireless tunnel that devicectl reopens on demand; "unavailable" can't be reached.
    if device["tunnel"] not in ("connected", "disconnected"):
        problems.append((f"{device['name']} is not reachable (tunnel {device['tunnel']}). HUMAN: wake and unlock it, and keep it "
                         "on this Mac's Wi-Fi or cable it.", True))
        return problems
    if device["developer_mode"] not in (None, "enabled"):
        problems.append((f"Developer Mode is {device['developer_mode']}. HUMAN: Settings > Privacy & Security > Developer Mode.", True))
    try:
        if lock_state(device).get("passcodeRequired"):  # also reopens an idle tunnel
            problems.append((f"{device['name']} is locked. HUMAN: unlock it and keep it awake until the test app opens.", True))
    except LabError as error:
        problems.append((str(error), False))
    return problems


# MARK: - Paths and locks


def evidence_dir(label):
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    base = LOGS / f"{stamp}-{re.sub(r'[^A-Za-z0-9.-]+', '-', label)}"
    LOGS.mkdir(parents=True, exist_ok=True)
    for attempt in range(1, 1000):
        path = base if attempt == 1 else base.with_name(f"{base.name}-{attempt}")
        try:
            path.mkdir()  # atomic: runs starting in the same second get their own folders
            return path
        except FileExistsError:
            continue
    raise LabError(f"no free evidence folder for {base}")


@contextlib.contextmanager
def exclusive(name, wait=0, shared=False, *, immediate=False):
    """One lab user per device, build or fixture at a time, across agents and worktrees. Shared holders (tests and
    installs reading the build's products) exclude only an exclusive one (a build writing them)."""
    path = HOME / "locks" / f"{name}.lock"
    path.parent.mkdir(parents=True, exist_ok=True)
    handle = open(path, "a+")
    begun = time.monotonic()
    deadline = begun if immediate else begun + max(wait, 3)  # usually allow a moment for doctor to probe
    while True:
        try:
            fcntl.flock(handle, (fcntl.LOCK_SH if shared else fcntl.LOCK_EX) | fcntl.LOCK_NB)
            break
        except OSError as error:
            if error.errno not in (errno.EAGAIN, errno.EACCES):
                raise
            if time.monotonic() >= deadline:
                handle.seek(0)
                raise LabError(f"{name} is in use by another lab run: {handle.read().strip() or 'unknown'}")
            time.sleep(0.1 if time.monotonic() - begun < 3 else 5)
    if not shared:
        handle.seek(0)
        handle.truncate()
    handle.write(f"pid {os.getpid()} since {datetime.datetime.now().isoformat(timespec='seconds')}: {shlex.join(sys.argv)}\n")
    handle.flush()
    try:
        yield
    finally:
        if shared:
            # The last shared holder out clears the record; others still holding it keep theirs.
            with contextlib.suppress(OSError):
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                handle.truncate(0)
        else:
            handle.truncate(0)
        fcntl.flock(handle, fcntl.LOCK_UN)
        handle.close()


def lock_holders(name):
    """Who holds a lock now, or None when nobody does (a record left by a run that was killed doesn't count)."""
    path = HOME / "locks" / f"{name}.lock"
    if not path.exists():
        return None
    with open(path) as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return handle.read().strip() or "unknown"
        fcntl.flock(handle, fcntl.LOCK_UN)
        return None


# MARK: - Doctor


def check(name, status, detail, fix=None):
    return {"check": name, "status": status, "detail": detail, "fix": fix}


def local_snapshot_count():
    result = run(["tmutil", "listlocalsnapshots", "/"], check=False, timeout=5)
    if result.returncode != 0:
        return 0
    return sum(1 for line in (result.stdout or "").splitlines() if "com.apple.TimeMachine." in line)


def profile_directories():
    return (
        Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles",
        Path.home() / "Library/MobileDevice/Provisioning Profiles",
    )


def decode_profile(path):
    """Return the parsed plist dict for a .mobileprovision file, or None if unreadable."""
    result = run(["security", "cms", "-D", "-i", str(path)], check=False, timeout=10)
    raw = (result.stdout or "").encode("utf-8", errors="ignore")
    if result.returncode == 0 and raw:
        try:
            return plistlib.loads(raw)
        except Exception:
            return None
    return None


def application_id_matches(app_id, bundle_id, team=TEAM):
    if not app_id or "." not in app_id:
        return False
    prefix, pattern = app_id.split(".", 1)
    if team and prefix != team:
        return False
    if pattern == "*":
        return True
    if pattern.endswith(".*"):
        return bundle_id.startswith(pattern[:-1])
    return pattern == bundle_id


def matching_profiles(device_udid, bundle_id=LAB_BUNDLE, team=TEAM, directories=None, now=None):
    """Find non-expired installed provisioning profiles covering device_udid, bundle_id, and team."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    found = []
    seen = set()
    for directory in (profile_directories() if directories is None else directories):
        if not directory.is_dir():
            continue
        for path in sorted(directory.glob("*.mobileprovision")):
            resolved = str(path.resolve())
            if resolved in seen:
                continue
            seen.add(resolved)
            plist = decode_profile(path)
            if not isinstance(plist, dict):
                continue
            expiry = plist.get("ExpirationDate")
            if isinstance(expiry, datetime.datetime):
                exp_utc = expiry if expiry.tzinfo else expiry.replace(tzinfo=datetime.timezone.utc)
                if exp_utc <= now:
                    continue
            else:
                continue
            teams = plist.get("TeamIdentifier") or []
            if team and team not in teams:
                continue
            entitlements = plist.get("Entitlements") or {}
            app_id = entitlements.get("application-identifier") or ""
            if not application_id_matches(app_id, bundle_id, team=team):
                continue
            devices = plist.get("ProvisionedDevices") or []
            if not (plist.get("ProvisionsAllDevices") or device_udid in devices):
                continue
            found.append({
                "path": str(path),
                "name": plist.get("Name") or path.stem,
                "uuid": plist.get("UUID") or path.stem,
                "expires": exp_utc.date().isoformat(),
                "app_id": app_id,
            })
    return found


def host_checks():
    checks = []
    load = os.getloadavg()[0]
    cores = os.cpu_count() or 1
    checks.append(check("host", "warn" if load > 2 * cores else "ok", f"{socket.gethostname()}, load {load:.1f} on {cores} cores",
                        "Builds and device runs crawl at this load; wait or move simulator work to the MacBook Air." if load > 2 * cores else None))
    free = shutil.disk_usage(Path.home()).free / 2**30
    snap_note = ""
    if free < 15:
        snaps = local_snapshot_count()
        if snaps:
            snap_note = f" ({snaps} Time Machine local snapshot(s) may pin deleted blocks until macOS thins them)"
    checks.append(check("disk", "fail" if free < 5 else "warn" if free < 15 else "ok", f"{free:.0f} GiB free on the home volume{snap_note}",
                        "Free space: macOS purges model caches and builds fail below a few GiB." if free < 15 else None))
    try:
        checks.append(check("xcode", "ok", run(["xcodebuild", "-version"]).stdout.split("\n")[0]))
    except LabError as error:
        checks.append(check("xcode", "fail", str(error)))
    identities = run(["security", "find-identity", "-v", "-p", "codesigning"], check=False).stdout or ""
    checks.append(check("signing", "ok" if "Apple Development" in identities else "fail",
                        "Apple Development identity present" if "Apple Development" in identities else "no Apple Development identity",
                        None if "Apple Development" in identities else "Sign in to the team in Xcode > Settings > Accounts."))
    if os.environ.get("SSH_CONNECTION"):
        checks.append(check("session", "warn", "running over SSH",
                            "Signed device builds fail over SSH (errSecInternalComponent: the login keychain is locked there). "
                            "Build from an agent running on the Mac that has the device."))
    try:
        checks.append(check("python", "ok", f"project scripts use {modern_python()}"))
    except LabError as error:
        checks.append(check("python", "fail", str(error)))
    tools = run(["DevToolsSecurity", "-status"], check=False).stdout or ""
    enabled = "enabled" in tools and "disabled" not in tools
    checks.append(check("devtools", "ok" if enabled else "warn", tools.strip() or "unknown",
                        None if enabled else "Only `drive` needs it. HUMAN: run `sudo DevToolsSecurity -enable` once on this Mac."))
    return checks


def tailscale_status():
    if not Path(TAILSCALE).exists():
        return None
    result = run([TAILSCALE, "status", "--json"], check=False, timeout=20)
    try:
        return json.loads(result.stdout)
    except ValueError:
        return None


DIRECT_PEER_HELP = ("Set REMOTEFILES_LAB_PEER_UDID to the selected device's UDID and "
                    "REMOTEFILES_LAB_PEER to its unique iOS peer name (prefer full MagicDNS).")


def tailnet_peer(status, device, *, require_mapping=False):
    """Only advisory doctor output may infer a device from its type."""
    if not status:
        return None
    kind = device["type"].lower()
    named = os.environ.get("REMOTEFILES_LAB_PEER", "").strip().lower().rstrip(".")
    udid = os.environ.get("REMOTEFILES_LAB_PEER_UDID", "").strip()
    if (require_mapping and not (named and udid)) or (udid and udid.lower() != device["udid"].lower()):
        return None
    matches = []
    for peer in (status.get("Peer") or {}).values():
        if peer.get("OS") != "iOS":
            continue
        # iOS reports HostName "localhost"; the MagicDNS name carries the device's name.
        dns = (peer.get("DNSName") or "").lower().rstrip(".")
        names = {(peer.get("HostName") or "").lower(), dns, dns.split(".")[0]} - {"", "localhost"}
        if (named and named in names) or (not named and any(kind in name for name in names)):
            matches.append(peer)
    if len(matches) != 1:
        return None
    peer = matches[0]
    if require_mapping and not (isinstance(peer.get("ID"), str) and peer["ID"].strip()):
        return None
    return peer


def direct_route(peer):
    return peer.get("Online") is True and isinstance(peer.get("CurAddr"), str) and bool(peer["CurAddr"].strip())


def device_checks(device, tailnet, require_direct=False):
    checks = [check("device", "ok", f"{device['name']}: {device['model']}, iOS {device['os']} ({device['build']}), {device['udid']}, "
                                    f"{device['transport'] or 'no transport'}")]
    profiles = matching_profiles(device["udid"])
    if profiles:
        best = sorted(profiles, key=lambda item: item["expires"])[-1]
        checks.append(check("profile", "ok", f"{best['name']} covers {device['udid']} for {LAB_BUNDLE} (expires {best['expires']})"))
    else:
        checks.append(check(
            "profile", "fail",
            f"no valid provisioning profile covers {device['udid']} for {LAB_BUNDLE}",
            "HUMAN: sign in to Xcode > Settings > Accounts on this Mac and refresh provisioning profiles; "
            "do not copy or delete profiles manually because Xcode can evict older duplicate profiles.",
        ))
    problems = readiness(device)
    for text, human in problems:
        checks.append(check("ready", "fail", text))
    if not problems:
        checks.append(check("ready", "ok", "paired, reachable, unlocked, Developer Mode on"))
        try:
            apps = devicectl("device", "info", "apps", "--device", device["udid"], "--bundle-id", LAB_BUNDLE).get("apps", [])
            manifest = read_json(HOME / "build/manifest.json")
            if not apps:
                checks.append(check("lab app", "warn", f"{LAB_NAME} is not installed", "Run `build`, then `install` or `test`."))
            else:
                installed = apps[0].get("bundleVersion")
                stale = manifest and str(manifest.get("stamp")) != installed
                checks.append(check("lab app", "warn" if stale else "ok", f"{LAB_NAME} build {installed} installed" +
                                    (f"; last lab build is {manifest.get('stamp')}" if stale else ""), "Run `install`." if stale else None))
        except LabError as error:
            checks.append(check("lab app", "warn", str(error)))
    peer = tailnet_peer(tailnet, device, require_mapping=require_direct)
    if tailnet is not None:
        if peer is None:
            checks.append(check("tailnet", "fail" if require_direct else "warn", f"no unique Tailscale peer for {device['name']}",
                                DIRECT_PEER_HELP))
        else:
            relayed = peer.get("Online") and not direct_route(peer)
            route = peer.get("CurAddr") or (f"relay {peer.get('Relay')}" if peer.get("Relay") else "no route yet")
            fix = ("HUMAN: open Tailscale on the device and connect it." if not peer.get("Online") else
                   "Traffic goes through a DERP relay until a direct path forms: fine for faults and UI, but do not record "
                   "throughput from it. Sending a little traffic (`server start`, then a suite) usually upgrades the route." if relayed else None)
            bad_status = "fail" if require_direct else "warn"
            checks.append(check("tailnet", "ok" if direct_route(peer) else bad_status,
                                f"{(peer.get('DNSName') or peer.get('HostName')).split('.')[0]} {', '.join(peer.get('TailscaleIPs', [])[:1])} "
                                f"{'online' if peer.get('Online') else 'offline'}, {route}", fix))
    elif require_direct:
        checks.append(check("tailnet", "fail", "direct Tailscale route required but Tailscale is unavailable"))
    return checks


def doctor(args):
    checks = host_checks()
    tailnet = tailscale_status()
    if tailnet is None:
        checks.append(check("tailscale", "warn", "Tailscale is not available on this Mac",
                            "The fixture then needs --address with a LAN address, a Local Network grant and Little Snitch rules."))
    else:
        own = (tailnet.get("Self") or {}).get("TailscaleIPs", [])
        checks.append(check("tailscale", "ok" if own else "warn", "this Mac is " + (", ".join(own[:1]) or "not connected")))
    if Path("/Library/SystemExtensions").exists() and "littlesnitch" in (run(["systemextensionsctl", "list"], check=False).stdout or "").lower():
        checks.append(check("firewall", "ok", "Little Snitch filters agent-started listeners on the LAN; the fixture listens on the "
                                              "tailnet address, which it does not filter."))
    devices = []
    try:
        devices = [resolve_device(args.device)] if args.device else physical_devices(devicectl("list", "devices"))
    except LabError as error:
        checks.append(check("device", "fail", str(error)))
    if not devices and not args.device:
        checks.append(check("device", "fail", "no paired iPhone or iPad", "HUMAN: cable the device to this Mac once, trust it, enable "
                                                                          "Developer Mode, then tick 'Connect via network' in Xcode."))
    for device in devices:
        checks.extend(device_checks(device, tailnet, require_direct=getattr(args, "require_direct", False)))
    state = read_json(HOME / "server/state.json")
    alive = state and fixture_alive(state)
    if alive:
        checks.append(check("server", "ok", f"fixture on {state['address']}:{state['port']}"))
    else:
        dead = [name for name, pid in (state or {}).get("pids", {}).items()
                if not process_alive(pid, HOME / "server", state.get("starts", {}).get(name))]
        checks.append(check("server", "warn", f"fixture started {state.get('started')} lost {', '.join(dead) or 'its processes'} without "
                            "`server stop` (see its logs)" if state else "fixture not running",
                            "Run `server start` before device suites that need a server."))
    for name in sorted(glob.glob(str(HOME / "locks/*.lock"))):
        holder = lock_holders(Path(name).stem)
        if holder:
            checks.append(check("in use", "warn", f"{Path(name).stem}: {holder}"))
    if args.json:
        print(json.dumps(checks, indent=2))
    else:
        for item in checks:
            mark = {"ok": "ok  ", "warn": "WARN", "fail": "FAIL"}[item["status"]]
            print(f"{mark} {item['check']:<10} {item['detail']}")
            if item["fix"]:
                print(f"     {'':<10} -> {item['fix']}")
    humans = [item for item in checks if item["status"] == "fail" and "HUMAN:" in (item["detail"] + (item["fix"] or ""))]
    if humans and not args.json:
        print("\nNeeds a person: " + " ".join((item["fix"] or item["detail"]).split("HUMAN:")[-1].strip() for item in humans))
    return 1 if any(item["status"] == "fail" for item in checks) else 0


def wait_ready(device, timeout, quiet=False):
    """Poll until the device can run tests. Returns the fresh device record."""
    deadline, said = time.monotonic() + timeout, None
    while True:
        fresh = resolve_device(device["udid"])
        problems = readiness(fresh)
        if not problems:
            if said:
                print(f"{fresh['name']} is ready.", flush=True)
            return fresh
        text = " ".join(text for text, _ in problems)
        if text != said:
            print(text, flush=True)
            said = text
        if time.monotonic() >= deadline:
            raise LabError(f"not ready after {timeout} s: {text}")
        time.sleep(5)


def wait_command(args):
    wait_ready(resolve_device(args.device), args.timeout)
    return 0


# MARK: - Fixture server


def read_json(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None


def process_start(pid):
    result = run(["ps", "-o", "lstart=", "-p", str(pid)], check=False)
    return result.stdout.strip() if result.returncode == 0 else None


def process_alive(pid, marker, started):
    """The fixture's own process: its command names the lab's files and it started when the lab started it, so a
    reused PID is never taken for it. Without a recorded start time nothing is known to be the lab's."""
    if not started:
        return False
    result = run(["ps", "-ww", "-o", "lstart=,command=", "-p", str(pid)], check=False)
    return result.returncode == 0 and str(marker) in result.stdout and result.stdout.strip().startswith(started)


def fixture_alive(state):
    starts = state.get("starts", {})
    pids = state.get("pids", {})
    return bool(pids) and all(process_alive(pid, HOME / "server", starts.get(name)) for name, pid in pids.items())


def tailnet_address():
    if Path(TAILSCALE).exists():
        result = run([TAILSCALE, "ip", "-4"], check=False, timeout=20)
        if result.returncode == 0 and result.stdout.strip():
            return result.stdout.split()[0]
    raise LabError("No tailnet address; pass --address (a LAN address needs a Local Network grant and firewall rules).")


# A fixture client can make links anywhere under files/. The lab's own reads and writes there go through folder
# descriptors opened one name at a time without following links, so none of them lands outside the fixture.
NO_FOLLOW_FOLDER = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def regular_file(path, folder=None):
    try:
        return stat.S_ISREG(os.stat(path, dir_fd=folder, follow_symlinks=False).st_mode)
    except (FileNotFoundError, PermissionError):
        return False  # a folder a client made unreadable counts as missing, and is rebuilt


@contextlib.contextmanager
def fixture_folder(*names, create=False):
    """A descriptor for server/files/NAMES, reached without following a link; `create` makes missing folders."""
    descriptor = os.open(HOME / "server", os.O_RDONLY | os.O_DIRECTORY)
    try:
        for name in ("files",) + names:
            if create:
                with contextlib.suppress(FileExistsError):
                    os.mkdir(name, 0o755, dir_fd=descriptor)
            try:
                inner = os.open(name, NO_FOLLOW_FOLDER, dir_fd=descriptor)
            except OSError as error:
                raise LabError(f"fixture folder files/{'/'.join(names)}: {name} is not a folder ({error.strerror})") from error
            os.close(descriptor)
            descriptor = inner
        yield descriptor
    finally:
        os.close(descriptor)


@contextlib.contextmanager
def fixture_file(folder, name):
    """A regular file in a fixture folder (a descriptor), opened for reading without following a link."""
    try:
        descriptor = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    except OSError as error:
        raise LabError(f"{name}: {error.strerror}") from error
    with os.fdopen(descriptor, "rb") as handle:
        if not stat.S_ISREG(os.fstat(descriptor).st_mode):
            raise LabError(f"{name} is not a regular file")
        yield handle


def remove_entry(folder, name):
    """Delete NAME from a fixture folder (a descriptor), and everything under it, without following a link."""
    if stat.S_ISDIR(os.stat(name, dir_fd=folder, follow_symlinks=False).st_mode):
        inner = os.open(name, NO_FOLLOW_FOLDER, dir_fd=folder)
        try:
            with os.scandir(inner) as entries:
                names = [entry.name for entry in entries]
            for child in names:
                remove_entry(inner, child)
        finally:
            os.close(inner)
        os.rmdir(name, dir_fd=folder)
    else:
        os.unlink(name, dir_fd=folder)


def write_fixture(root, seed=2026):
    """The trees the device suites expect: see Tests/DeviceAcceptance and Tests/LinuxSearchAcceptance."""
    rng = random.Random(seed)
    device = root / "device"
    (device / "tree").mkdir(parents=True)
    (device / "big.bin").write_bytes(rng.randbytes(8 << 20) if hasattr(rng, "randbytes") else os.urandom(8 << 20))
    for folder in range(4):
        (device / "tree" / f"folder {folder}").mkdir()
        for index in range(12):
            size = rng.randint(40_000, 150_000)
            data = rng.randbytes(size) if hasattr(rng, "randbytes") else os.urandom(size)
            (device / "tree" / f"folder {folder}" / f"file-{index:02}.bin").write_bytes(data)
    (device / "needle.txt").write_text("network needle\n")
    large = root / "search" / "large"
    large.mkdir(parents=True)
    for index in range(500):
        (large / f"file-{index:04}.txt").write_text("x" * 65500 + "needle\n")
    reports = root / "reader" / "Fixtures"
    reports.mkdir(parents=True)
    (reports / "Live-server-report.md").write_text("# Live server report\n\nRead over the initial connection.\n")
    lines = []
    for path in sorted(p for p in device.rglob("*") if p.is_file()):
        lines.append(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  ./{path.relative_to(device).as_posix()}")
    (root / "manifest.sha256").write_text("\n".join(lines) + "\n")


def sshd_config(server, name, port, keys, extra="", sftp="internal-sftp"):
    user = os.environ.get("USER") or run(["id", "-un"]).stdout.strip()
    text = f"""Port {port}
ListenAddress 127.0.0.1
HostKey {server}/host_ed25519
PidFile {server}/run/{name}.pid
AuthorizedKeysFile {keys}
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
UsePAM no
PermitRootLogin no
AllowUsers {user}
Subsystem sftp {sftp}
LogLevel VERBOSE
MaxStartups 50
{extra}PerSourcePenalties no
"""
    # PerSourcePenalties: the suites break connections on purpose; OpenSSH 9.8+ would lock later tests out.
    path = server / f"{name}.sshd_config"
    path.write_text(text)
    return path


# What the fixture's long-lived processes inherit. An agent's session variables and tokens stay out: the daemons
# outlive the agent that started them and have no use for its credentials.
DAEMON_ENVIRONMENT = ("PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE")


def daemon_environment(**extra):
    return {**{name: os.environ[name] for name in DAEMON_ENVIRONMENT if name in os.environ}, **extra}


def spawn(command, log, env=None):
    env = env if env is not None else daemon_environment()
    with open(log, "a") as out:
        process = subprocess.Popen(command, stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                   start_new_session=True, env=env, close_fds=True)
    return process


def wait_banner(host, port, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with socket.create_connection((host, port), timeout=3) as sock:
                if sock.recv(64).startswith(b"SSH-2.0"):
                    return
        except OSError:
            pass
        time.sleep(0.2)
    raise LabError(f"no SSH banner from {host}:{port}")


# The data daemons serve SFTP only, from an SFTP server confined by a sandbox profile to the fixture's files: no
# shell, exec, TTY or forwarding, and no reading or writing anywhere else the Mac user could. sshd itself can't run
# inside sandbox-exec (its own privilege-separation sandbox refuses to nest), so only the session's server is. The
# reads it keeps are the server binary, the system's libraries and the account names it lists files with.
SFTP_PROFILE = """(version 1)
(allow default)
(deny file-read-data file-write*)
(allow file-read-data (literal "/") (literal "/usr/libexec/sftp-server") (subpath "/usr/lib") (subpath "/System")
       (subpath "/dev") (literal "/private/etc/passwd") (literal "/private/etc/group"))
(allow file-write* (subpath "/dev"))
(allow file-read-data file-write* (subpath "{files}"))
"""


def confined_sftp(server):
    files = server.resolve() / "files"  # never through a link a client left in its place
    profile = server / "sftp.sb"
    profile.write_text(SFTP_PROFILE.format(files=files))
    return f"/usr/bin/sandbox-exec -f {profile} /usr/libexec/sftp-server -d {files}"


def sftp_only(server):
    command = confined_sftp(server)
    return command, f"ForceCommand {command}\nDisableForwarding yes\nPermitTTY no\n"


def server_start(args):
    server = HOME / "server"
    with exclusive("fixture", wait=getattr(args, "wait_lock", 0)):
        state = read_json(server / "state.json")
        if state and fixture_alive(state):
            print(f"Fixture already running on {state['address']}:{state['port']}.")
            return 0
        if " " in str(server) or '"' in str(server):
            raise LabError(f"The lab home must not contain spaces or quotes: {server}")
        stop_fixture(server, quiet=True)
        return start_fixture(server, args)


def start_fixture(server, args):
    address = args.address or tailnet_address()
    port = args.port
    (server / "run").mkdir(parents=True, exist_ok=True)
    (server / "logs").mkdir(exist_ok=True)
    os.chmod(server, 0o700)
    for key in ("host_ed25519", "client", "control"):
        if not (server / key).exists():
            run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", f"remotefiles-device-lab-{key}", "-f", str(server / key)])
    files = server / "files"
    for leftover in [*server.glob("files.new-*"), *server.glob("files.old-*")]:
        discard(leftover)  # from a start that was interrupted; a failure is reported and never blocks this one
    with contextlib.suppress(FileNotFoundError):
        if not stat.S_ISDIR(os.lstat(files).st_mode):
            files.unlink()  # a link or file a client left in the folder's place: removed, never followed
    if args.fresh or not regular_file(files / "manifest.sha256"):
        # Built where no client can reach and moved in whole, so a session still draining never writes into it, and
        # the old tree leaves the confined path before it is deleted.
        staging, retired = server / f"files.new-{os.getpid()}", server / f"files.old-{os.getpid()}"
        write_fixture(staging)
        if os.path.lexists(files):
            os.rename(files, retired)
        os.rename(staging, files)
        discard(retired)
    shutil.copy2(Path(__file__).with_name("device_lab_proxy.py"), server / "device_lab_proxy.py")
    (server / "authorized_keys").write_text("restrict " + (server / "client.pub").read_text())
    (server / "authorized_keys.app").touch()
    gate = f"{PYTHON} -I -B {server}/device_lab_proxy.py gate --control {server}/run/proxy.sock --ports {port},{port + 2}"
    (server / "control_keys").write_text(f'command="{gate}",restrict ' + (server / "control.pub").read_text())
    keys = f"{server}/authorized_keys {server}/authorized_keys.app"
    sftp, only = sftp_only(server)
    configs = {"main": sshd_config(server, "main", port + 100, keys, only, sftp),
               "one-channel": sshd_config(server, "one-channel", port + 102, keys, only + "MaxSessions 1\n", sftp),
               "control": sshd_config(server, "control", port + 103, f"{server}/control_keys", "DisableForwarding yes\n")}
    env = daemon_environment(TZ="")  # UTC: macOS otherwise reloads zoneinfo for every listed entry
    state = {"address": address, "port": port, "one_channel_port": port + 2, "control_port": port + 3, "pids": {}, "starts": {},
             "user": os.environ.get("USER"), "root": str(files / "device"), "search_root": str(files / "search"),
             "reader_root": str(files / "reader"), "host_key": (server / "host_ed25519.pub").read_text().strip(),
             "fingerprint": run(["ssh-keygen", "-lf", str(server / "host_ed25519.pub")]).stdout.split()[1],
             "started": datetime.datetime.now().isoformat(timespec="seconds")}

    children = []

    def started(name, command, log, environment=None):
        # Kept as soon as it exists, so a failed or interrupted start stops it; recorded with its start time, without
        # which `server stop` could never tell it from a process that reused its PID.
        with interrupts_deferred(signal.SIGINT):
            children.append(spawn(command, log, environment))
        pid = children[-1].pid
        state["pids"][name], state["starts"][name] = pid, process_start(pid)
        (server / "state.json").write_text(json.dumps(state, indent=2))
        if not state["starts"][name]:
            raise LabError(f"could not read when {name} (pid {pid}) started")

    try:
        for name, config in configs.items():
            started(name, ["/usr/sbin/sshd", "-D", "-e", "-f", str(config)], server / "logs" / f"{name}-sshd.log", env)
        for offset in (100, 102, 103):
            wait_banner("127.0.0.1", port + offset)
        command = [PYTHON, "-I", "-B", str(server / "device_lab_proxy.py"), "serve", "--control", str(server / "run/proxy.sock")]
        for n in (0, 2, 3):
            command += ["--listen", f"{address}:{port + n}=127.0.0.1:{port + 100 + n}"]
        started("proxy", command, server / "logs" / "proxy.log")
        for n in (0, 2, 3):
            wait_banner(address, port + n)
    except BaseException:
        end_children(children)
        stop_fixture(server, quiet=True, state=state)
        raise
    print(f"Fixture on {address}: SFTP {port}, one-channel {port + 2}, fault control {port + 3}; host key {state['fingerprint']}.")
    print(f"Logs in {server / 'logs'}. Stop with `server stop`; suites that need it start it again if it has gone.")
    return 0


def discard(path):
    """Delete a file, link or tree in the lab's private folder without following links. A client may have left
    folders it made unreadable; the lab owns them, so it opens them up first. Whatever still cannot be deleted is
    reported and left in place: it is outside the fixture's files and must not stop the fixture starting."""
    try:
        mode = os.lstat(path).st_mode
    except FileNotFoundError:
        return True
    try:
        if stat.S_ISDIR(mode):
            os.chmod(path, 0o700)
            for top, folders, _ in os.walk(path):  # lists links to folders but never enters them
                for name in folders:
                    inner = os.path.join(top, name)
                    if not os.path.islink(inner):
                        os.chmod(inner, 0o700)
            shutil.rmtree(path)  # does not follow links inside the tree on this platform
        else:
            os.unlink(path)
        return True
    except OSError as error:
        print(f"device-lab: left {path} in place: {error}", file=sys.stderr, flush=True)
        return False


@contextlib.contextmanager
def interrupts_deferred(*signals):
    """Finish taking ownership of a child or releasing device state before unwinding."""
    received = []
    previous = {}
    try:
        for s in signals:
            previous[s] = signal.signal(s, lambda number, frame: received.append(number))
        yield
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)
        if signal.SIGTERM in received:
            raise SystemExit(128 + signal.SIGTERM)
        if received:
            raise KeyboardInterrupt


def end_children(children, grace=5):
    """Stop processes this run started, by their handles: nothing else can have taken their PIDs while unreaped."""
    for child in children:
        if child.poll() is None:
            child.terminate()
    for child in children:
        try:
            child.wait(grace)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


def sftp_sessions(files, listing=None):
    """PIDs of SFTP servers still serving the fixture's files. sshd's sessions outlive the daemon that accepted them."""
    if listing is None:
        listing = run(["ps", "-x", "-ww", "-o", "pid=,command="], check=False).stdout
    pids = []
    for line in listing.splitlines():
        pid, _, command = line.strip().partition(" ")
        if pid.isdigit() and command.strip().endswith(f"/usr/libexec/sftp-server -d {files}"):
            pids.append(int(pid))
    return pids


def server_stop(args, quiet=False):
    server = HOME / "server"
    with exclusive("fixture", wait=getattr(args, "wait_lock", 0)):
        return stop_fixture(server, purge=getattr(args, "purge", False), quiet=quiet)


def stop_fixture(server, purge=False, quiet=False, state=None):
    state = state if state is not None else (read_json(server / "state.json") or {})
    starts = state.get("starts", {})
    stopped = []
    for name, pid in state.get("pids", {}).items():
        if process_alive(pid, server, starts.get(name)):
            os.kill(pid, signal.SIGTERM)
            stopped.append(name)
    deadline = time.monotonic() + 5
    for name, pid in state.get("pids", {}).items():
        while process_alive(pid, server, starts.get(name)) and time.monotonic() < deadline:
            time.sleep(0.1)
        if process_alive(pid, server, starts.get(name)):
            os.kill(pid, signal.SIGKILL)
    # Open sessions would otherwise keep serving the files, with keys this removes, while the lab rewrites them.
    sessions = server.resolve() / "files"
    for pid in sftp_sessions(sessions):
        with contextlib.suppress(ProcessLookupError):
            os.kill(pid, signal.SIGTERM)
            stopped.append(f"session {pid}")
    deadline = time.monotonic() + 5
    while sftp_sessions(sessions) and time.monotonic() < deadline:
        time.sleep(0.1)
    for pid in sftp_sessions(sessions):
        with contextlib.suppress(ProcessLookupError):
            os.kill(pid, signal.SIGKILL)
    with contextlib.suppress(FileNotFoundError):
        (server / "state.json").unlink()
    # Keys the lab app generated stop working with the fixture; the next transfers run authorises them again.
    with contextlib.suppress(FileNotFoundError):
        (server / "authorized_keys.app").write_text("")
    if purge and server.exists():
        shutil.rmtree(server)
    if not quiet:
        print("Stopped " + (", ".join(stopped) or "nothing") + (" and removed the fixture." if purge else "."))
    return 0


def running_fixture():
    """The fixture's state, starting it again if it has gone. On 7 December 2026 its processes were killed outright
    (SIGKILL, nothing logged) several times on the shared Mac by something not identified, so a run does not depend on
    a fixture started earlier. The caller holds the fixture lock. App keys go with a restart; the transfer runs
    authorise theirs again."""
    server = HOME / "server"
    state = read_json(server / "state.json")
    if state and fixture_alive(state):
        return state
    print("device-lab: " + (f"the fixture started {state.get('started')} has stopped without `server stop`; starting it again."
                            if state else "starting the fixture."), flush=True)
    stop_fixture(server, quiet=True)
    start_fixture(server, argparse.Namespace(address=(state or {}).get("address"), port=(state or {}).get("port", BASE_PORT),
                                             fresh=False))
    return server_state()


def server_state():
    state = read_json(HOME / "server/state.json")
    if not state or not fixture_alive(state):
        raise LabError("The fixture is not running: `scripts/device-lab.py server start`.")
    return state


def suite_environment(state):
    server = HOME / "server"
    return {"DEVICE_HOST": state["address"], "DEVICE_PORT": str(state["port"]), "DEVICE_ONE_CHANNEL_PORT": str(state["one_channel_port"]),
            "DEVICE_CONTROL_PORT": str(state["control_port"]), "DEVICE_USER": state["user"], "DEVICE_ROOT": state["root"],
            "DEVICE_SEARCH_ROOT": state["search_root"], "DEVICE_CLIENT_KEY": (server / "client").read_text(),
            "DEVICE_CONTROL_KEY": (server / "control").read_text(), "DEVICE_HOST_KEY": state["host_key"],
            "DEVICE_MANIFEST": fixture_text("manifest.sha256"),
            # This fixture is macOS: no procfs, so the app searches over SFTP instead of running its server helper.
            "DEVICE_SERVER_HELPER": "0"}


def fixture_text(name):
    with fixture_folder() as folder, fixture_file(folder, name) as handle:
        return handle.read().decode()


def server_status(args):
    state = server_state()
    if args.env:
        for key, value in suite_environment(state).items():
            if "KEY" not in key or key == "DEVICE_HOST_KEY":
                print(f"TEST_RUNNER_{key}={shlex.quote(value)}")
        return 0
    faults = proxy("status", check=False)
    print(json.dumps({**{k: v for k, v in state.items() if k != "host_key"}, "faults": json.loads(faults)}, indent=2))
    return 0


def proxy(line, check=True):
    """Send a fault command to the fixture's proxy. Unless check is off, anything but an `ok` reply is an error."""
    server = HOME / "server"
    result = run([PYTHON, "-I", "-B", str(server / "device_lab_proxy.py"), "send", "--control", str(server / "run/proxy.sock"), line],
                 check=False, timeout=20)
    reply = (result.stdout or result.stderr).strip()
    if check and not reply.startswith("ok"):
        raise LabError(f"proxy refused {line!r}: {reply or 'no reply'}")
    return reply


def fault_command(args):
    # Faults belong to whichever run holds the fixture; a second agent must not clear or add one under it.
    with exclusive("fixture", wait=getattr(args, "wait_lock", 0)):
        server_state()
        reply = proxy(" ".join([str(args.port)] + args.action), check=False)
    print(reply)
    return 0 if reply.startswith("ok") else 1


def authorize(public_key):
    """Let a key generated inside the app reach the fixture (the RealServer UI journeys print one)."""
    key = public_key.strip()
    if not re.match(r"^(ssh-ed25519|ecdsa-sha2-nistp\d+|ssh-rsa|sk-\S+) [A-Za-z0-9+/=]+( .*)?$", key):
        raise LabError("not an OpenSSH public key")
    keys = HOME / "server/authorized_keys.app"
    line = "restrict " + key
    if line not in keys.read_text().splitlines():
        with open(keys, "a") as out:
            out.write(line + "\n")
    return keys


def write_lifecycle_document(title):
    """Replace the document testTransferServerDocumentChangedInTheBackgroundIsReadAgainOnReturn reads twice."""
    # Moved in like big.bin, never written through a name a client could redirect.
    staged = HOME / "server" / "lifecycle.md.staged"
    staged.write_text(f"# {title}\n")
    with fixture_folder("transfer") as folder:
        os.replace(staged, "lifecycle.md", dst_dir_fd=folder)


def transfer_fixture(state, device, out):
    """A folder with a 96 MiB big.bin, a small document and an empty inbox, and a 5 MiB file in the lab app's
    Documents for the Files picker. Returns the settings the transfer journeys read."""
    with fixture_folder("transfer", create=True) as folder:
        if not regular_file("big.bin", folder):
            with contextlib.suppress(FileNotFoundError):
                remove_entry(folder, "big.bin")
            # Written where only the lab can reach it, then moved in: never through a name a client could redirect.
            staged = HOME / "server" / "big.bin.staged"
            with open(staged, "wb") as handle:
                for _ in range(96):
                    handle.write(os.urandom(1 << 20))
            os.replace(staged, "big.bin", dst_dir_fd=folder)
        with contextlib.suppress(FileNotFoundError):
            remove_entry(folder, "inbox")  # every copy found afterwards is this run's
        os.mkdir("inbox", 0o755, dir_fd=folder)
    write_lifecycle_document("Before the background")
    upload = HOME / "server" / UPLOAD_NAME
    if not upload.exists():
        upload.write_bytes(os.urandom(5 << 20))
    devicectl("device", "copy", "to", "--device", device["udid"], "--domain-type", "appDataContainer",
              "--domain-identifier", LAB_BUNDLE, "--source", str(upload), "--destination", "Documents/" + UPLOAD_NAME, timeout=300)
    directory = HOME / "server/files/transfer"
    print(f"Transfer fixture: {directory}, link shaped to {TRANSFER_RATE}; {UPLOAD_NAME} placed in {LAB_NAME}'s Documents.", flush=True)
    return {"REMOTEFILES_REAL_SERVER": "1", "REMOTEFILES_TRANSFER_HOST": state["address"],
            "REMOTEFILES_TRANSFER_PORT": str(state["port"]), "REMOTEFILES_TRANSFER_USER": state["user"],
            "REMOTEFILES_TRANSFER_DIRECTORY": str(directory),
            # The app shows SHA256:<base64>; the journeys look for this text before trusting the host.
            "REMOTEFILES_TRANSFER_FINGERPRINT": state["fingerprint"].split(":", 1)[-1],
            "REMOTEFILES_TRANSFER_PICK": UPLOAD_NAME, "REMOTEFILES_TRANSFER_PICK_FOLDER": LAB_NAME}


def digest(handle):
    value = hashlib.sha256()
    for block in iter(lambda: handle.read(1 << 20), b""):
        value.update(block)
    return value.hexdigest()


# What each real-server journey leaves in the transfer inbox when it passes, including those that run only when
# their setting says it is safe (REMOTEFILES_TRANSFER_LOCK, REMOTEFILES_TRANSFER_PHOTO).
TRANSFER_OUTPUTS = {
    "testTransferStopsWhenItsNetworkIsCutAndRetryContinuesIt": "copy",
    "testTransferLeftInTheBackgroundGoesOnOrStopsAndCanBeFinished": "copy",
    "testTwoServersStayConnectedWhileAFileCopiesBetweenThem": "copy",
    "testTransferStoppedByDisconnectKeepsItsBytesAndRetryContinuesIt": "copy",
    "testTransferCutShortByAForceQuitIsKeptAndRetryContinuesIt": "copy",
    "testTransferLeftWhileTheDeviceIsLockedGoesOnOrStopsAndCanBeFinished": "copy",
    "testUploadFilesSendsAFileChosenInTheSystemPicker": "upload",
    "testUploadPhotosSendsAnItemChosenInTheSystemPicker": "photo",
}


def expected_transfers(results):
    """What the journeys that passed must have left in the inbox: a passing journey whose file the server never
    kept is a failure. Skipped and failed journeys are not counted."""
    counts = {"copy": 0, "upload": 0, "photo": 0}
    for name, result in results.items():
        kind = TRANSFER_OUTPUTS.get(name.rsplit("/", 1)[-1]) if "/RealServerUITests/" in name else None
        if kind and result["status"] == "passed":
            counts[kind] += 1
    return counts


def verify_transfers(expected=None):
    """What the inbox holds after the journeys: every copy and upload identical to its source, exactly as many of
    each as `expected` (from expected_transfers), and no partial file left. A photo's source is unknown, so it is
    only counted. Anything in the inbox that is not a regular file (a link, a folder) is reported, never followed."""
    with open(HOME / "server" / UPLOAD_NAME, "rb") as handle:
        upload = digest(handle)
    found, problems = [], []
    with fixture_folder("transfer") as folder:
        try:
            with fixture_file(folder, "big.bin") as handle:
                big = digest(handle)
        except LabError as error:
            big = None
            problems.append(f"source: {error}")
    with fixture_folder("transfer", "inbox") as inbox:
        with os.scandir(inbox) as entries:
            names = sorted(entry.name for entry in entries)
        for name in names:
            info = os.stat(name, dir_fd=inbox, follow_symlinks=False)
            if name.startswith(".rf-upload-"):
                problems.append(f"partial file left: {name} ({info.st_size} bytes)")
                continue
            kind = "upload" if name.startswith(Path(UPLOAD_NAME).stem) else "copy" if name.startswith("big") else "photo"
            if kind == "photo":
                regular = stat.S_ISREG(info.st_mode)
                found.append({"name": name, "bytes": info.st_size, "identical": None if regular else False, "kind": kind})
                if not regular:
                    problems.append(f"{name} is not a regular file")
                continue
            try:
                with fixture_file(inbox, name) as handle:
                    source = upload if kind == "upload" else big
                    same = source is not None and digest(handle) == source
            except LabError as error:
                same = False
                problems.append(f"{name}: {error}")
            found.append({"name": name, "bytes": info.st_size, "identical": same, "kind": kind})
            if not same:
                problems.append(f"{name} differs from its source")
    if expected is not None:
        # A journey can report a finished copy the server never kept: count what is there.
        for kind, label in (("copy", "copies of big.bin"), ("upload", "uploads"), ("photo", "photos")):
            made = sum(1 for item in found if item["kind"] == kind and item["identical"] is not False)
            if made != expected[kind]:
                problems.append(f"{label} in the inbox: expected {expected[kind]}, found {made} intact")
    for item in found:
        del item["kind"]
    return {"inbox": found, "problems": problems}


def largest_partial():
    """Size of the largest in-progress upload in the transfer inbox, without following a link."""
    try:
        with fixture_folder("transfer", "inbox") as inbox, os.scandir(inbox) as entries:
            return max((entry.stat(follow_symlinks=False).st_size for entry in entries
                        if entry.name.startswith(".rf-upload-") and entry.is_file(follow_symlinks=False)), default=0)
    except (LabError, OSError):
        return 0  # not there yet, or renamed as it finished


class TransferCut(threading.Thread):
    """Cuts the fixture's network once the copy's partial file on the server reaches TRANSFER_CUT_AT bytes, holds
    it down for TRANSFER_CUT_SECONDS, then brings it back. Open connections end with a reset and new ones are held
    silent, as when a route goes away. Belongs to one test: `finish` ends it, restoring the network if it is cut,
    so it never acts on a later journey."""

    def __init__(self, port, record):
        super().__init__(daemon=True)
        self.port, self.record, self.stopping = port, record, threading.Event()

    def run(self):
        deadline = time.monotonic() + 300
        size = 0
        while time.monotonic() < deadline and not self.stopping.is_set():
            size = largest_partial()
            if size >= TRANSFER_CUT_AT:
                break
            self.stopping.wait(0.25)
        else:
            self.record("cut", f"not made: no partial copy reached {TRANSFER_CUT_AT} bytes (largest {size})")
            return
        try:
            self.record("cut", f"at {size} bytes: " + proxy(f"{self.port} blackhole"))
            self.record("cut", proxy(f"{self.port} reset"))
            self.stopping.wait(TRANSFER_CUT_SECONDS)
        except LabError as error:
            self.record("cut", f"error: {error}")
        finally:
            try:
                self.record("cut", "restored: " + proxy(f"{self.port} restore"))
            except LabError as error:
                self.record("cut", f"restore failed: {error}")

    def finish(self):
        self.stopping.set()
        self.join(60)
        if self.is_alive():
            raise LabError("the network-cut watcher did not stop; the fixture may still be cut (`fault PORT clear`)")


# MARK: - Build


def git(*args):
    return run(["git", *args], cwd=ROOT).stdout.strip()


def modern_python():
    """generate-project.py needs Python 3.12 or later; the lab itself runs on the system 3.9."""
    for candidate in (shutil.which("python3"), "/opt/homebrew/bin/python3", "/usr/local/bin/python3"):
        if not candidate:
            continue
        result = subprocess.run([candidate, "-c", "import sys; print(sys.version_info >= (3, 12))"],
                                capture_output=True, text=True)
        if result.stdout.strip() == "True":
            return candidate
    raise LabError("generate-project.py needs Python 3.12 or later on PATH (brew install python)")


# What the lab build reads. Docs, the lab's own scripts and other files can change without making a build stale.
BUILD_INPUTS = ("App", "Fixtures", "Package.resolved", "Package.swift", "RemoteFiles.xcodeproj", "Sources", "Tests", "Vendor",
                "scripts/generate-project.py")


def build_inputs_digest(tree):
    """Use this checkout's index, but enumerate and hash the actual files in each tree independently."""
    tree = tree.resolve()
    names = run(["git", f"--work-tree={tree}", "ls-files", "-z", "-co", "--exclude-standard", "--", *BUILD_INPUTS],
                cwd=ROOT).stdout.split("\0")
    files = []
    for name in sorted(set(names)):
        if not name or name.endswith(".md"):
            continue
        path = tree / name
        if "\n" in name or path.resolve() != path:
            raise LabError(f"Cannot verify a linked or multiline build input: {name!r}")
        if path.is_file():  # A tracked deletion is represented by its absence.
            files.append(name)
    blobs = run(["git", "hash-object", "--stdin-paths", "--no-filters"], cwd=ROOT,
                input="".join(f"{tree / name}\n" for name in files)).stdout.split()
    if not files or len(blobs) != len(files):
        raise LabError("Could not fingerprint every lab build input.")
    return hashlib.sha256("\n".join(f"{blob} {name}" for name, blob in zip(files, blobs)).encode()).hexdigest()


def source_identity():
    """Head and branch for the record; `inputs` is a digest of the build inputs' current content, tracked or not."""
    dirty = bool(git("status", "--porcelain=v1", "--", *BUILD_INPUTS))
    return {"head": git("rev-parse", "HEAD"), "branch": git("rev-parse", "--abbrev-ref", "HEAD"), "dirty": dirty,
            "inputs": build_inputs_digest(ROOT), "worktree": str(ROOT)}


def lab_rewrites(source, bundle, stamp):
    """Give the snapshot its own bundle IDs, name and build number. Returns the files changed."""
    changed = []
    candidates = [source / "RemoteFiles.xcodeproj/project.pbxproj", source / "App/Info.plist"]
    for folder in ("Sources", "Tests", "App"):
        candidates += [Path(p) for p in glob.glob(str(source / folder / "**/*.swift"), recursive=True)]
    for path in candidates:
        text = path.read_text()
        new = text.replace(PRODUCTION_BUNDLE, bundle) if bundle != PRODUCTION_BUNDLE else text
        if path.name == "project.pbxproj":
            new = new.replace("CURRENT_PROJECT_VERSION = 1;", f"CURRENT_PROJECT_VERSION = {stamp};")
            if bundle != PRODUCTION_BUNDLE:
                new = new.replace("INFOPLIST_KEY_CFBundleDisplayName = RemoteFiles;", f'INFOPLIST_KEY_CFBundleDisplayName = "{LAB_NAME}";')
        if path == source / "App/Info.plist" and bundle != PRODUCTION_BUNDLE:
            # The lab app alone lists its Documents folder in Files, so a journey can pick a file the lab put there
            # (`push`) without touching anything else on the device.
            plist = plistlib.loads(new.encode())
            plist.update({"UIFileSharingEnabled": True, "LSSupportsOpeningDocumentsInPlace": True})
            new = plistlib.dumps(plist).decode()
        if new != text:
            path.write_text(new)
            changed.append(str(path.relative_to(source)))
    return changed


def add_lab_idle_timer(source):
    """Compile the same helper into all three foreground apps, only in the build snapshot."""
    helper = (source / "Tests/DeviceLab/DeviceLabIdleTimer.swift").read_text()
    entries = ["App/RemoteFilesApp.swift", "App/RemoteFilesTestHost.swift",
               "Tests/VoiceOverFixtures/RemoteFilesAccessibilityApp.swift"]
    for entry in entries:
        path = source / entry
        text = path.read_text()
        if text.count(": App {") != 1:
            raise LabError(f"Cannot attach the device lab idle timer to {entry}; check its App declaration.")
        text = text.replace(": App {", ": App {\n    private let labIdleTimer = DeviceLabIdleTimer.shared")
        path.write_text(text + "\n" + helper)
    return entries


def unique_test_plan(products, scheme, sdk):
    plans = list(products.glob(f"{scheme}_*{sdk}*.xctestrun"))
    if len(plans) != 1 or plans[0].is_symlink() or not plans[0].is_file():
        raise LabError(f"Expected one regular {scheme} {sdk} test plan, found {len(plans)}. Rebuild the lab.")
    return plans[0]


def build(args):
    from local_build import sync_resolved_pins

    device = resolve_device(args.device) if args.device else None
    bundle = LAB_BUNDLE  # never the owner's: a lab build installs beside RemoteFiles, not over it
    build_home = HOME / ("build-simulator" if args.simulator else "build")
    source, derived = build_home / "source", build_home / "DerivedData"
    products = derived / "Build/Products"
    sdk = "iphonesimulator" if args.simulator else "iphoneos"
    out = evidence_dir("build")
    with exclusive("build", wait=args.wait_lock):
        identity = source_identity()
        # The products are about to change: no install or test may use the old manifest's paths from here on.
        with contextlib.suppress(FileNotFoundError):
            (build_home / "manifest.json").unlink()
        source.mkdir(parents=True, exist_ok=True)
        # Content-compared copy: a stale mtime must never let the incremental build keep old objects.
        run(["rsync", "-rlpc", "--delete", "--exclude", ".git", "--exclude", ".build", "--exclude", "DerivedData*",
             "--exclude", "*.xcresult", "--exclude", ".swiftpm", "--exclude", "__pycache__", "--filter", ":- .gitignore",
             f"{ROOT}/", f"{source}/"], timeout=600)
        if build_inputs_digest(source) != identity["inputs"] or source_identity() != identity:
            raise LabError("The lab snapshot does not match the checkout. Check for edits during the copy and rebuild.")
        suites = sorted((source / "Tests/DeviceAcceptance").glob("*.swift"))
        for suite in suites:
            shutil.copy2(suite, source / "Tests/RemoteFilesCoreTests")
        run([modern_python(), "-B", "scripts/generate-project.py"], cwd=source)
        pins = sync_resolved_pins(source)
        if not pins:
            raise LabError("The lab snapshot is missing Package.resolved.")
        resolved = hashlib.sha256((source / "Package.resolved").read_bytes()).hexdigest()
        print(f"PACKAGE_RESOLVED_SHA256={resolved}", flush=True)
        print(f"PACKAGES_SHA256={pins}", flush=True)
        stamp = int(time.time())
        changed = lab_rewrites(source, bundle, stamp)
        changed.extend(add_lab_idle_timer(source))
        destination = f"id={device['udid']}" if device else "generic/platform=iOS"
        if args.simulator:
            destination = "platform=iOS Simulator,id=" + args.simulator
        command = ["xcodebuild", "build-for-testing", "-project", "RemoteFiles.xcodeproj", "-scheme", args.scheme,
                   "-configuration", args.configuration, "-destination", destination, "-derivedDataPath", str(derived),
                   "-onlyUsePackageVersionsFromResolvedFile", "COMPILER_INDEX_STORE_ENABLE=NO"]
        if args.simulator:
            command.append("CODE_SIGN_IDENTITY=-")
        elif not args.no_provisioning_updates:
            command.append("-allowProvisioningUpdates")
        if getattr(args, "jobs", None):
            command.extend(["-jobs", str(args.jobs)])
        if args.configuration == "Release":
            # Hosted tests import the app's modules with @testable; this is the "Release with testability" of the
            # performance measurements in docs/PERFORMANCE.md and docs/READER_PERFORMANCE.md.
            command.append("ENABLE_TESTABILITY=YES")
        print(f"Building {identity['branch']} @ {identity['head'][:9]}{' + uncommitted changes' if identity['dirty'] else ''} "
              f"as {bundle} ({args.configuration}); log: {out / 'build.log'}", flush=True)
        # Plan names omit the configuration. Retire only this scheme/platform under the build
        # lock so that even a later-dated Debug plan from another SDK cannot win selection.
        for old in products.glob(f"{args.scheme}_*{sdk}*.xctestrun"):
            if old.is_symlink() or not old.is_file():
                raise LabError("Unexpected non-file in the lab's test plans.")
            old.unlink()
        started = time.monotonic()
        code, timed_out = stream(command, out / "build.log", args.timeout_minutes * 60, cwd=source)
        if code or timed_out:
            errors = [line for line in (out / "build.log").read_text(errors="replace").splitlines() if " error: " in line or "error:" in line[:8]]
            raise LabError(("build timed out" if timed_out else f"build failed (exit {code})") + "\n" + "\n".join(errors[:15]) +
                           f"\nFull log: {out / 'build.log'}")
        source_plan = unique_test_plan(products, args.scheme, sdk)
        payload = source_plan.read_bytes()
        executables = {}
        if args.scheme == "RemoteFilesCoreCI" and args.configuration == "Release":
            _, _, executables = read_test_plan(payload, products, queue_sdk=sdk)
        apps = [p for p in glob.glob(str(products / f"{args.configuration}-{sdk}/*.app")) if not p.endswith("-Runner.app")]
        manifest = {"stamp": stamp, "bundle": bundle, "scheme": args.scheme, "configuration": args.configuration, **identity,
                    "suites": [Path(s).name for s in suites], "rewritten": changed, "xctestrun": str(source_plan),
                    "xctestrun_sha256": hashlib.sha256(payload).hexdigest(),
                    "apps": apps, "sdk": sdk, "packages_sha256": pins, "package_resolved_sha256": resolved,
                    "built": datetime.datetime.now().isoformat(timespec="seconds"),
                    "seconds": round(time.monotonic() - started), "log": str(out / "build.log")}
        if executables:
            manifest["queue_executables_sha256"] = executables
        (build_home / "manifest.json").write_text(json.dumps(manifest, indent=2))
        (out / "manifest.json").write_text(json.dumps(manifest, indent=2))
    print(f"Built in {manifest['seconds']} s, build {stamp}: {manifest['xctestrun']}")
    return 0


def current_manifest(allow_stale, simulator=False):
    manifest = read_json(HOME / ("build-simulator" if simulator else "build") / "manifest.json")
    if not manifest:
        raise LabError("No lab build yet: `scripts/device-lab.py build`.")
    identity = source_identity()
    same = manifest.get("inputs") == identity["inputs"]
    if not same:
        message = (f"The lab build is of {manifest['worktree']} @ {manifest['head'][:9]}"
                   f"{' (dirty)' if manifest['dirty'] else ''}, not this source @ {identity['head'][:9]}"
                   f"{' (dirty)' if identity['dirty'] else ''}, whose app or test sources differ. Rebuild, or pass --allow-stale "
                   f"to test that build knowingly.")
        if not allow_stale:
            raise LabError(message)
        print("WARNING: " + message, flush=True)
    return manifest, same


# MARK: - Device actions


def app_bundle(args):
    return PRODUCTION_BUNDLE if getattr(args, "production", False) else LAB_BUNDLE


def installed_app(device, bundle):
    apps = devicectl("device", "info", "apps", "--device", device["udid"], "--bundle-id", bundle).get("apps", [])
    return apps[0] if apps else None


def lab_manifest(allow_stale, simulator=False):
    """The last build, refused unless it is the lab app: nothing the lab installs may replace the owner's."""
    manifest, fresh = current_manifest(allow_stale, simulator)
    if manifest.get("bundle") != LAB_BUNDLE:
        raise LabError(f"The last build is {manifest.get('bundle')}, not the lab app; rebuild.")
    return manifest, fresh


def install(args):
    device = resolve_device(args.device)
    wait_ready(device, args.wait)
    # Shared with other readers of the build's products, exclusive of a build rewriting them.
    with exclusive("build", wait=args.wait_lock, shared=True), exclusive(f"device-{device['udid']}", wait=args.wait_lock):
        manifest, _ = lab_manifest(args.allow_stale)
        app = next((a for a in manifest["apps"] if a.endswith("/RemoteFiles.app")), None)
        if not app:
            raise LabError("The lab build has no RemoteFiles.app.")
        devicectl("device", "install", "app", "--device", device["udid"], app, timeout=600)
    installed = installed_app(device, manifest["bundle"])
    if not installed or installed.get("bundleVersion") != str(manifest["stamp"]):
        raise LabError(f"Installed build is {installed and installed.get('bundleVersion')}, expected {manifest['stamp']}.")
    print(f"Installed {manifest['bundle']} build {manifest['stamp']} on {device['name']}.")
    return 0


def processes_for(device, bundle):
    app = installed_app(device, bundle)
    if not app:
        return []
    prefix = app["url"].rstrip("/")
    found = devicectl("device", "info", "processes", "--device", device["udid"]).get("runningProcesses", [])
    return [p["processIdentifier"] for p in found if (p.get("executable") or "").startswith(prefix + "/")]


def device_lock(args, device):
    """Held by every command that changes the device, so none of them alters a device a run is using. They refuse
    after a moment rather than queueing behind a long run."""
    return exclusive(f"device-{device['udid']}", wait=getattr(args, "wait_lock", 0))


def app_command(args):
    device = resolve_device(args.device)
    if args.action == "state":
        return app_actions(args, device)
    with device_lock(args, device):
        return app_actions(args, device)


def app_actions(args, device):
    bundle = app_bundle(args)
    if args.action == "launch":
        command = ["device", "process", "launch", "--device", device["udid"], "--terminate-existing"]
        if args.env:
            command += ["--environment-variables", json.dumps(dict(item.split("=", 1) for item in args.env))]
        arguments = (["--demo"] if args.demo else []) + args.arguments
        result = devicectl(*command, bundle, *(["--"] + arguments if arguments else []))
        print(f"Launched {bundle}: pid {(result.get('process') or {}).get('processIdentifier', '?')}")
        return 0
    pids = processes_for(device, bundle)
    if args.action == "state":
        print(json.dumps({"bundle": bundle, "running": bool(pids), "pids": pids, "installed": bool(installed_app(device, bundle))}))
        return 0
    if not pids:
        raise LabError(f"{bundle} is not running.")
    for pid in pids:
        if args.action == "terminate":
            devicectl("device", "process", "terminate", "--device", device["udid"], "--pid", pid, "--kill")
        else:
            devicectl("device", "process", "signal", "--device", device["udid"], "--pid", pid,
                      "--signal", "SIGSTOP" if args.action == "suspend" else "SIGCONT")
    print(f"{args.action}: {bundle} pid {', '.join(map(str, pids))}")
    return 0


def appearance(device):
    result = devicectl("device", "info", "appearance", "--device", device["udid"])
    voiceover = devicectl("device", "info", "voiceover", "--device", device["udid"]).get("enabled")
    return {"mode": result.get("userInterfaceStyle"),
            "text-size": re.sub(r"\s+", "-", str(result.get("textSize", "")).strip().lower()),
            "larger-accessibility-sizes": "on" if result.get("largerAccessibilitySizesEnabled") else "off",
            "reduce-motion": "on" if (result.get("reduceMotion") or {}).get("enabled") else "off",
            "reduce-transparency": "on" if (result.get("reduceTransparency") or {}).get("enabled") else "off",
            "increase-contrast": "on" if result.get("increaseContrast") else "off",
            "voiceover": "on" if voiceover else "off"}


def baseline_path(device):
    return HOME / "devices" / device["udid"] / "settings-baseline.json"


def apply_look(device, settings):
    """Change settings, saving the owner's originals the first time so `look --restore` can put them back."""
    path = baseline_path(device)
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(appearance(device), indent=2))
    look = {k: v for k, v in settings.items() if k != "voiceover"}
    # Accessibility sizes need the larger sizes switch first.
    if look.get("text-size", "").startswith("accessibility") and "larger-accessibility-sizes" not in look:
        look["larger-accessibility-sizes"] = "on"
    if look:
        command = ["device", "settings", "appearance", "--device", device["udid"]]
        for key in ("larger-accessibility-sizes", "mode", "text-size", "reduce-motion", "reduce-transparency", "increase-contrast"):
            if key in look:
                command += [f"--{key}", look[key]]
        devicectl(*command)
    if "voiceover" in settings:
        devicectl("device", "settings", "voiceover", "--device", device["udid"], "--enable" if settings["voiceover"] == "on" else "--disable")


def restore_look(device):
    path = baseline_path(device)
    baseline = read_json(path)
    if not baseline:
        return False
    settings = dict(baseline)
    if not settings.get("text-size"):
        settings.pop("text-size", None)
    apply_look(device, settings)
    path.unlink()
    return True


def look_command(args):
    device = resolve_device(args.device)
    if args.show:
        print(json.dumps(appearance(device), indent=2))
        return 0
    with device_lock(args, device):
        return look_changes(args, device)


def look_changes(args, device):
    if args.restore:
        print("Restored the saved settings." if restore_look(device) else "Nothing to restore: no saved settings.")
        return 0
    settings = {}
    for preset in args.preset:
        settings.update(LOOKS[preset])
    for key in ("mode", "text_size", "reduce_motion", "reduce_transparency", "increase_contrast"):
        if getattr(args, key):
            settings[key.replace("_", "-")] = getattr(args, key)
    if not settings:
        raise LabError("Nothing to change: pass --preset, a setting, --show or --restore.")
    apply_look(device, settings)
    print(json.dumps(appearance(device)))
    print("Restore the owner's settings with `look --restore` (`test` does it by itself).")
    return 0


def voiceover_command(args):
    device = resolve_device(args.device)
    with device_lock(args, device):
        apply_look(device, {"voiceover": args.state})
    print(f"VoiceOver {args.state}. Restore with `look --restore`.")
    return 0


def rotate_command(args):
    device = resolve_device(args.device)
    with device_lock(args, device):
        devicectl("device", "orientation", "set", "--device", device["udid"], args.orientation)
    print(f"Orientation {args.orientation}.")
    return 0


def screenshot(device, path):
    devicectl("device", "capture", "screenshot", "--device", device["udid"], "--destination", str(path), timeout=60)
    return path


def screenshot_command(args):
    device = resolve_device(args.device)
    path = Path(args.output) if args.output else evidence_dir("screenshot") / "screen.png"
    print(screenshot(device, path))
    return 0


def record_command(args):
    device = resolve_device(args.device)
    path = Path(args.output) if args.output else evidence_dir("recording") / "screen.mp4"
    devicectl("device", "capture", "screen-record", "--device", device["udid"], "--destination", str(path),
              "--duration", args.seconds, timeout=args.seconds + 60)
    print(path)
    return 0


def pull_command(args):
    device = resolve_device(args.device)
    destination = Path(args.destination) if args.destination else evidence_dir("pull")
    devicectl("device", "copy", "from", "--device", device["udid"], "--domain-type", "appDataContainer",
              "--domain-identifier", app_bundle(args), "--source", args.path, "--destination", str(destination), timeout=600)
    print(destination)
    return 0


def push_command(args):
    device = resolve_device(args.device)
    with device_lock(args, device):
        devicectl("device", "copy", "to", "--device", device["udid"], "--domain-type", "appDataContainer",
                  "--domain-identifier", app_bundle(args), "--source", args.source, "--destination", args.path, timeout=600)
    print(f"Copied {args.source} to {app_bundle(args)}:{args.path}")
    return 0


CRASH_TIME = re.compile(r"(\d{4}-\d{2}-\d{2}-\d{6})")


def crash_reports(device, since, destination):
    """Copy the device's crash reports for RemoteFiles processes written at or after `since`.

    They are picked from a listing: the whole folder can hold gigabytes of other diagnostics."""
    logs = ("--device", device["udid"], "--domain-type", "systemCrashLogs")
    since = since.replace(microsecond=0) - datetime.timedelta(seconds=5)
    kept = []
    for entry in devicectl("device", "info", "files", *logs, timeout=120).get("files", []):
        path = Path(entry["relativePath"])
        match = CRASH_TIME.search(path.name)
        if entry["resources"]["isDirectory"] or "RemoteFiles" not in path.name or not match:
            continue
        if datetime.datetime.strptime(match[1], "%Y-%m-%d-%H%M%S") >= since:
            destination.mkdir(parents=True, exist_ok=True)
            devicectl("device", "copy", "from", *logs, "--source", str(path),
                      "--destination", str(destination / path.name), timeout=300)
            kept.append(path.name)
    return kept


def crashes_command(args):
    device = resolve_device(args.device)
    since = datetime.datetime.fromisoformat(args.since) if args.since else datetime.datetime.now() - datetime.timedelta(hours=24)
    destination = evidence_dir("crashes")
    found = crash_reports(device, since, destination)
    print("\n".join(str(destination / name) for name in found) or "No RemoteFiles crash reports since " + since.isoformat())
    return 0


def agent_device_binary():
    configured = os.environ.get("REMOTEFILES_LAB_AGENT_DEVICE")
    if configured:
        return configured
    found = sorted(glob.glob(str(Path.home() / ".t3/device/tools/agent-device@*/node_modules/.bin/agent-device")),
                   key=lambda p: [int(n) for n in re.findall(r"\d+", p.split("agent-device@")[1].split("/")[0])])
    if found:
        return found[-1]
    on_path = shutil.which("agent-device")
    if on_path:
        return on_path
    raise LabError("agent-device not found; set REMOTEFILES_LAB_AGENT_DEVICE.")


def drive_command(args):
    """Interactive taps, typing and accessibility snapshots on the device, through agent-device."""
    device = resolve_device(args.device)
    tools = run(["DevToolsSecurity", "-status"], check=False).stdout or ""
    if "disabled" in tools:
        raise LabError("agent-device's XCTest runner needs developer tools security enabled on this Mac. "
                       "HUMAN: run `sudo DevToolsSecurity -enable` once. Until then use `test`, `screenshot` and `app`.")
    state = HOME / "agent-device"
    state.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, AGENT_DEVICE_STATE_DIR=str(state), AGENT_DEVICE_IOS_TEAM_ID=TEAM,
               AGENT_DEVICE_IOS_BUNDLE_ID=AGENT_DEVICE_RUNNER, PATH="/opt/homebrew/bin:" + os.environ.get("PATH", ""))
    words = list(args.words)
    if words and words[0] == "--":
        words = words[1:]
    if not words:
        raise LabError("Pass agent-device arguments, e.g. `drive -- open dev.iris.RemoteFilesLab --relaunch`.")
    if "--udid" not in words and words[0] not in ("help", "devices", "close"):
        words += ["--udid", device["udid"]]
    if "--session" not in words and words[0] not in ("help", "devices"):
        words += ["--session", "lab"]
    if words[0] in ("help", "devices"):
        return subprocess.call([agent_device_binary(), *words], env=env)
    with device_lock(args, device):  # it can tap, type and relaunch apps: never under a running test
        return subprocess.call([agent_device_binary(), *words], env=env)


# MARK: - Tests


def outcomes(log_text):
    results = {}
    for match in OUTCOME.finditer(log_text):
        results[f"{match[1]}/{match[2]}/{match[3]}"] = {"status": match[4], "seconds": float(match[5]) if match[5] else None}
    return results


def missing_targets(requested, results):
    """Requested -only-testing identifiers that nothing passed under: a selection that ran nothing, or skipped all of
    it, is a failure, not a pass. A class needs one passing test; a named test must pass."""
    missing = []
    for target in requested:
        parts = target.split("/")
        if not any(name.split("/")[:len(parts)] == parts and result["status"] == "passed" for name, result in results.items()):
            missing.append(target)
    return missing


class Hooks:
    """React to what the device tests print while they run: authorise the key the app generated
    (`REMOTEFILES_PUBLIC_KEY=`), cut the network during the transfer journey that expects it, and change the
    document another has open once its app is in the background. Only a run that holds the fixture acts on it. Add reactions here rather than in one-off watchers."""

    CUT_TEST = "RealServerUITests testTransferStopsWhenItsNetworkIsCutAndRetryContinuesIt]' "
    JOURNEY_START = re.compile(r"Test Case '-\[RemoteFilesUITests\.RealServerUITests \w+\]' started")
    PUBLIC_KEY = re.compile(r"REMOTEFILES_PUBLIC_KEY=(\S+ \S+.*)$")

    def __init__(self, fixture=False, transfer_port=None):
        self.fixture, self.transfer_port, self.cut, self.handled, self.warned = fixture, transfer_port, None, [], False

    def record(self, action, reply, argument=""):
        self.handled.append({"action": action, "argument": argument[:200], "reply": reply[:200]})
        print(f"[device-lab] {action}: {reply}", flush=True)

    def __call__(self, line):
        line = line.rstrip("\n")
        if self.transfer_port and self.JOURNEY_START.search(line):
            # Every journey starts on the shaped link, even after a channel test in the same run cleared its faults.
            try:
                self.record("shape", proxy(f"{self.transfer_port} shape 0ms 0ms 0% {TRANSFER_RATE}"))
            except LabError as error:
                self.record("shape", f"error: {error}")
        key = self.PUBLIC_KEY.search(line)
        if key and self.fixture:
            try:
                self.record("authorize", str(authorize(key[1])), key[1])
            except LabError as error:
                self.record("authorize", f"error: {error}", key[1])
        elif self.transfer_port and self.CUT_TEST in line:
            self.finish()
            if line.rstrip().endswith("started."):
                self.cut = TransferCut(self.transfer_port, self.record)
                self.cut.start()
                self.record("cut", f"armed for {TRANSFER_CUT_AT} bytes")
        elif self.transfer_port and "REMOTEFILES_LIFECYCLE_BACKGROUND_READY" in line:
            try:
                write_lifecycle_document("Changed in the background")
                self.record("change", "lifecycle.md changed")
            except (LabError, OSError) as error:
                self.record("change", f"error: {error}")
        elif not self.warned and ("because the device is locked" in line or ("Unlock" in line and "to continue" in line)):
            self.warned = True
            print("HUMAN: the device locked during the run; unlock it to let the run continue.", flush=True)

    def finish(self):
        """End the cut watcher of a test that has finished, or of a run that has ended."""
        if self.cut is not None:
            self.cut.finish()
            self.cut = None


QUEUE_SCREEN = "REMOTEFILES_QUEUE_SCREEN"
GUEST_PARENT = Path("/private/tmp")


def queue_guest_environment(root, endpoint):
    """Read only a qemu_sftp_fixture guest's disposable data key and pinned host key.
    The owner supplies a private endpoint reaching that guest. Never open a listener here."""
    host, _, port = endpoint.partition(":")
    try:
        address = ipaddress.IPv4Address(host)
    except ValueError:
        address = None
    if (not address or address not in ipaddress.ip_network("100.64.0.0/10")
            or not re.fullmatch("[0-9]{4,5}", port) or not 1024 <= int(port) <= 65535):
        raise LabError("Expected an assigned guest endpoint on the tailnet with an unprivileged port.")
    if host != tailnet_address():
        raise LabError("The assigned guest endpoint must be on this Mac's direct tailnet route to the device.")
    if (str(Path(root)) != root or Path(root).parent != GUEST_PARENT
            or not re.fullmatch(r"remotefiles-openssh\.[a-zA-Z0-9_-]+", Path(root).name)):
        raise LabError("Expected a disposable guest root.")
    try:
        directory = os.open(root, NO_FOLLOW_FOLDER)
        try:
            info = os.fstat(directory)
            if info.st_uid != os.geteuid() or info.st_mode & 0o077:
                raise LabError("Expected a private guest directory owned by the caller.")

            def read(name):
                with fixture_file(directory, name) as handle:
                    info = os.fstat(handle.fileno())
                    if (info.st_uid != os.geteuid() or info.st_nlink != 1
                            or info.st_mode & (0o077 if name == "plain" else 0o022) or info.st_size > 4096):
                        raise LabError("Unsafe guest key file.")
                    return handle.read(4097).decode("ascii").strip()

            public, pin = read("plain.pub"), read("host.pub")
            if not all(re.fullmatch(r"ssh-ed25519 [A-Za-z0-9+/=]+ disposable", key) for key in (public, pin)):
                raise LabError("Expected the disposable guest's Ed25519 keys.")
            client = read("plain")
            if not client.startswith("-----BEGIN OPENSSH PRIVATE KEY-----\n") or not client.endswith("\n-----END OPENSSH PRIVATE KEY-----"):
                raise LabError("Expected the disposable guest's OpenSSH key.")
        finally:
            os.close(directory)
    except (OSError, UnicodeError) as error:
        raise LabError("Cannot read the disposable guest's keys safely.") from error
    return {QUEUE_SCREEN + "_HOST": host, QUEUE_SCREEN + "_PORT": port, QUEUE_SCREEN + "_ROOT": root + "/files/avalanche",
            QUEUE_SCREEN + "_PIN": pin, QUEUE_SCREEN + "_KEY": client + "\n"}


def consistent_queue_window(result):
    """Bound elapsed time using QueueTiming's sorted ranks and long-gap count."""
    count = result["frames"]
    short = count - result["gapsOverTwiceIdle"]
    threshold = 2 * result["idleMedianMS"] + 1
    if short < 0:
        return False
    # One-based ranks. A gap above the threshold must lie strictly after the short prefix.
    ranks = ((count // 2 + 1, result["medianGapMS"]), ((count * 95 - 1) // 100 + 1, result["p95GapMS"]),
             (count, result["maxGapMS"]))
    covered, previous, upper_ms = 0, 0, 0
    for rank, gap in ranks:
        if gap < previous or (rank == covered and gap != previous) or (rank > short) != (gap > threshold):
            return False
        if covered < short < rank:
            upper_ms += (short - covered) * threshold
            covered = short
        upper_ms += (rank - covered) * gap
        covered, previous = rank, gap
    # Only the first and last gaps can straddle admission and drain. The shortest count - 2
    # gaps must fit even if those endpoints absorbed the two longest. Each known rank sets
    # a floor up to the next higher rank, including the threshold at the first long gap.
    lower_ms = 0
    stop = count - 1  # Exclusive end of the interior ranks, using one-based indexing.
    for rank, floor in sorted((*ranks, (short + 1, threshold)), reverse=True):
        if rank < stop:
            lower_ms += (stop - rank) * floor
            stop = rank
    return lower_ms - 1e-6 <= result["elapsedMS"] <= upper_ms + 1e-6  # Allow 1 ns for rounding.


def queue_screen_result(text, args, *, device_os=None):
    """Accept complete v2 samples only. V1 callback gaps had a polling-dependent tail."""
    lines = re.findall(r"^DEVICE_QUEUE_SCREEN (.*)$", text, re.M)
    expected = {"measurementVersion": 2, "direction": args.queue_screen, "transport": "sftp" if args.queue_guest else "component",
                "platform": "simulator" if args.simulator else "device", "verifiedFiles": 100, "bytesPerFile": 8192}
    try:
        result = json.loads(lines[0]) if len(lines) == 1 else None
    except ValueError:
        return None
    if not isinstance(result, dict) or any(type(result.get(k)) is not type(v) or result[k] != v for k, v in expected.items()):
        return None
    for key in ("frames", "activeFrames", "visibleFrames", "scrollFrames", "estimatedRefreshGaps"):
        if type(result.get(key)) is not int or result[key] <= 0:
            return None
    for key in ("gapsOverTwiceIdle", "estimatedMissedRefreshes", "excludedRefreshGaps"):
        if type(result.get(key)) is not int or result[key] < 0:
            return None
    for key in ("elapsedMS", "maxGapMS", "p95GapMS", "medianGapMS", "idleMedianMS", "enqueueMS", "firstVisibleMS"):
        if type(result.get(key)) not in (int, float) or not 0 < result[key] < float("inf"):
            return None
    if (type(result.get("lowPower")) is not bool or not isinstance(result.get("systemVersion"), str)
            or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", result["systemVersion"])
            or any(type(result.get(k)) is not int or result[k] not in range(4) for k in ("thermalStart", "thermalEnd"))):
        return None
    if device_os and (not isinstance(device_os, str)
                      or re.sub(r"(?:\.0)+$", "", device_os) != re.sub(r"(?:\.0)+$", "", result["systemVersion"])):
        return None
    missed, eligible, share = result["estimatedMissedRefreshes"], result["estimatedRefreshGaps"], result.get("estimatedMissedRefreshShare")
    if (type(share) not in (int, float) or not 0 <= share < 1 or abs(share - missed / (eligible + missed)) > 1e-12
            or eligible + result["excludedRefreshGaps"] != result["frames"]):
        return None
    if not (result["scrollFrames"] <= result["visibleFrames"] <= result["activeFrames"] < result["frames"]
            and max(result["enqueueMS"], result["firstVisibleMS"]) <= result["elapsedMS"]
            and consistent_queue_window(result)):
        return None
    return result


def read_test_plan(payload, products, *, queue_sdk=None):
    try:
        plan = plistlib.loads(payload)
    except plistlib.InvalidFileException as error:
        raise LabError("Invalid lab test plan. Rebuild the lab.") from error
    targets = []
    if plan.get("__xctestrun_metadata__", {}).get("FormatVersion", 1) >= 2:
        for configuration in plan.get("TestConfigurations", []):
            targets += configuration.get("TestTargets", [])
    else:
        targets = [value for key, value in plan.items() if not key.startswith("__") and isinstance(value, dict)]
    executables = {}
    if queue_sdk:
        if (len(targets) != 1 or targets[0].get("BlueprintName") != "RemoteFilesTests"
                or targets[0].get("IsUITestBundle") or targets[0].get("UseDestinationArtifacts")
                or targets[0].get("TestHostBundleIdentifier") != LAB_BUNDLE + "TestHost"):
            raise LabError("Queue measurements require the separate lab test host alone.")
        target = targets[0]
        host_path = f"Release-{queue_sdk}/RemoteFilesTestHost.app"
        bundle_path = "PlugIns/RemoteFilesTests.xctest"
        host = products / host_path
        bundle = host / bundle_path
        if (target.get("TestHostPath") not in (f"__TESTROOT__/{host_path}", str(host))
                or target.get("TestBundlePath") not in (f"__TESTHOST__/{bundle_path}",
                                                       f"__TESTROOT__/{host_path}/{bundle_path}", str(bundle))):
            raise LabError("Queue measurements require the Release host and test bundle for this platform.")
        for binary in (host / "RemoteFilesTestHost", bundle / "RemoteFilesTests"):
            if not binary.is_file() or binary.resolve() != products.resolve() / binary.relative_to(products):
                raise LabError("The queue's Release executables are missing or redirected. Rebuild the lab.")
            with binary.open("rb") as handle:
                executables[binary.name] = digest(handle)
    return plan, targets, executables


@contextlib.contextmanager
def configured_xctestrun(xctestrun, environment, label, *, queue_manifest=None):
    """A copy of the xctestrun with the run's settings in every target's environment. Xcode 27.2 no longer hands
    TEST_RUNNER_ variables to tests run from an xctestrun, so they go into the file. The copy sits beside the original,
    because its paths are relative to __TESTROOT__. It can hold fixture keys, so only this user can read it, and it is
    removed however the run ends."""
    source = Path(xctestrun)
    sdk = None
    if QUEUE_SCREEN in environment:
        if not queue_manifest:
            raise LabError("Queue measurements need a fresh Release receipt.")
        sdk = queue_manifest["sdk"]
        products = HOME / ("build-simulator" if sdk == "iphonesimulator" else "build") / "DerivedData/Build/Products"
        if source != unique_test_plan(products, "RemoteFilesCoreCI", sdk):
            raise LabError("The queue test plan is outside this build's products.")
    payload = source.read_bytes()
    if sdk and hashlib.sha256(payload).hexdigest() != queue_manifest.get("xctestrun_sha256"):
        raise LabError("The queue test plan does not match its build receipt. Rebuild the lab.")
    plan, targets, executables = read_test_plan(payload, source.parent, queue_sdk=sdk)
    if sdk and executables != queue_manifest.get("queue_executables_sha256"):
        raise LabError("The queue's Release executables do not match their build receipt. Rebuild the lab.")
    # The UI runner is not the foreground app. Never forward fixture keys or arbitrary --env values.
    idle_settings = {key: environment[key] for key in IDLE_TIMER_KEYS if key in environment}
    for target in targets:
        target.setdefault("EnvironmentVariables", {}).update(environment)  # the runner's; UI tests read theirs there
        if target.get("IsUITestBundle") and idle_settings:
            target.setdefault("UITargetAppEnvironmentVariables", {}).update(idle_settings)
    copy = source.with_name(f".lab-{os.getpid()}-{re.sub(r'[^A-Za-z0-9-]+', '-', label)}.xctestrun")
    with contextlib.suppress(FileNotFoundError):
        copy.unlink()  # left by an earlier process with this PID
    try:
        with os.fdopen(os.open(copy, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as handle:
            plistlib.dump(plan, handle)
        yield copy
    finally:
        with contextlib.suppress(FileNotFoundError):
            copy.unlink()


def selection(args):
    """The tests to run, and what they need: (targets, channel, transfers, fixture)."""
    if getattr(args, "queue_screen", None):
        if args.only or args.suite or args.look or args.env or args.allow_stale:
            raise LabError("--queue-screen needs a fresh build and runs alone, without --look or --env.")
        if not (args.device or args.simulator) or (args.simulator and args.queue_guest):
            raise LabError("Specify --device for queue measurements, or --simulator UDID for the local component only.")
        return ["RemoteFilesTests/QueueScreenTests/test" + args.queue_screen.capitalize() + "s"], False, False, bool(args.queue_guest)
    if getattr(args, "queue_guest", None):
        raise LabError("--queue-guest needs --queue-screen.")
    targets = [t for suite in args.suite for t in SUITES[suite]] + args.only
    if not targets:
        raise LabError("Choose --suite and/or --only TARGET/Class[/testMethod].")
    if "RemoteFilesUITests/RealServerUITests" in [t.rstrip("/") for t in args.only]:
        # The class also holds real-server checks the lab has no server or settings for; run what it supports.
        raise LabError("RealServerUITests as a whole needs servers the lab doesn't provide. Use `--suite transfers`, or "
                       "name journeys: --only RemoteFilesUITests/RealServerUITests/testTransfer...")
    channel = "channel" in args.suite or any("DeviceChannel" in t for t in args.only)
    transfers = "transfers" in args.suite or any("RealServerUITests/testTransfer" in t or "RealServerUITests/testUpload" in t
                                                 or "RealServerUITests/testTwo" in t for t in args.only)
    identity = SUITES["transfers"][0]
    if transfers and identity not in targets:
        # The app's key reaches the fixture only by this test printing it, and `server stop` revokes it, so a journey
        # chosen on its own needs it too. It sorts before every journey.
        targets.insert(0, identity)
    # Anything that may use the fixture's keys, faults or files holds it for the whole run.
    fixture = channel or transfers or any("RealServerUITests" in t for t in targets)
    return targets, channel, transfers, fixture


def assert_direct_tailnet(device, expected_id=None):
    peer = tailnet_peer(tailscale_status(), device, require_mapping=True)
    if not peer:
        raise LabError(f"--require-direct: no unique mapped peer for {device['name']}. {DIRECT_PEER_HELP}")
    if expected_id is not None and peer["ID"] != expected_id:
        raise LabError("--require-direct: the mapped Tailscale peer changed during this sample.")
    if not direct_route(peer):
        route = (f"relay {peer.get('Relay')}" if peer.get("Relay") else "offline or unavailable")
        raise LabError(f"--require-direct: {device['name']} Tailscale route is not direct ({route}). "
                       "Do not record throughput until a direct route is established.")
    return peer["ID"]


def test(args):
    def terminate(number, frame):
        # Unwind stream's process group and the device cleanup on cancellation.
        raise SystemExit(128 + number)

    targets, channel, transfers, fixture = selection(args)
    device = {"name": "iOS Simulator", "udid": args.simulator} if args.simulator else resolve_device(args.device)
    if args.require_direct and not args.queue_guest:
        assert_direct_tailnet(device)
    if args.queue_screen:
        # Never launch later on a newly unlocked or newly available device.
        args.wait = args.wait_lock = 0
        args.no_crash_reports = True
    with contextlib.ExitStack() as locks:
        # The build's products stay as they are for the whole run.
        immediate = bool(args.queue_screen)
        locks.enter_context(exclusive("build", wait=args.wait_lock, shared=True, immediate=immediate))
        if fixture:
            locks.enter_context(exclusive("fixture", wait=args.wait_lock, immediate=immediate))
        locks.enter_context(exclusive(f"device-{device['udid']}", wait=args.wait_lock, immediate=immediate))
        previous = signal.signal(signal.SIGTERM, terminate)
        locks.callback(signal.signal, signal.SIGTERM, previous)
        return run_tests(args, device, targets, channel, transfers, fixture, locks)


def run_tests(args, device, targets, channel, transfers, fixture, locks):
    manifest, fresh = lab_manifest(False, simulator=True) if args.simulator else lab_manifest(args.allow_stale)
    xctestrun = manifest.get("xctestrun")
    if not xctestrun or not Path(xctestrun).exists():
        raise LabError("The lab build has no xctestrun; rebuild.")
    state = running_fixture() if channel or transfers else None
    faulted = ([state["port"], state["one_channel_port"]] if channel else []) + ([state["port"]] if transfers and not channel else [])
    environment = {} if args.simulator else {"REMOTEFILES_DEVICE_LAB": "1", "REMOTEFILES_LAB_TIMEOUT": str(args.timeout_minutes * 60)}
    if args.queue_screen:
        if (not fresh or not re.fullmatch("[0-9a-f]{64}", manifest.get("packages_sha256") or "")
                or not re.fullmatch("[0-9a-f]{64}", manifest.get("package_resolved_sha256") or "")
                or manifest["scheme"] != "RemoteFilesCoreCI" or manifest["configuration"] != "Release"
                or manifest.get("sdk") != ("iphonesimulator" if args.simulator else "iphoneos")):
            raise LabError("Rebuild for this platform with --scheme RemoteFilesCoreCI --configuration Release.")
        if not args.simulator and not matching_profiles(device["udid"], LAB_BUNDLE + "TestHost"):
            raise LabError("HUMAN: refresh the development profile for the lab test host in Xcode.")
        environment[QUEUE_SCREEN] = "sftp" if args.queue_guest else "component"
    if channel:
        environment.update(suite_environment(state))
    for item in args.env:
        key, _, value = item.partition("=")
        environment[key] = value
    evidence = evidence_dir("test-" + "-".join(args.suite or ["only"]))
    looks = args.look or [None]
    summary = {"device": device if args.simulator else {k: device[k] for k in ("name", "model", "os", "build", "udid")},
               "build": manifest, "fresh_build": fresh,
               "targets": targets, "looks": looks, "runs": [], "evidence": str(evidence),
               "started": datetime.datetime.now().isoformat(timespec="seconds")}
    started = datetime.datetime.now()
    status, completed, problems = 0, False, []
    release_pending = False
    transfer_port = state["port"] if transfers else None

    def cleanup(name, step):
        try:
            return step()
        except Exception as error:
            problems.append(f"{name}: {error}")
            print(f"device-lab: {name} failed: {error}", flush=True)

    def release_idle_timer():
        nonlocal release_pending
        if release_pending:
            release_pending = False
            cleanup("releasing the idle timer", lambda: devicectl(
                "device", "notification", "post", "--device", device["udid"], "--name", "dev.iris.devicelab.testsEnded"))

    # Keep a fallback under the device lock in case a signal interrupts entry to finally itself.
    locks.callback(release_idle_timer)
    try:
        if not args.simulator:
            device = wait_ready(device, args.wait)
            if args.queue_screen:
                summary["device"].update({k: device[k] for k in summary["device"] if device.get(k) is not None})
        if args.queue_guest:
            peer_id = assert_direct_tailnet(device)
            environment.update(queue_guest_environment(*args.queue_guest))
        for look in looks:
            label = look or "as-is"
            applied = None
            if look:
                # Each variant starts from the same neutral settings, whatever ran before it.
                wanted = {**LOOKS["default"], **LOOKS[look]}
                apply_look(device, wanted)
                applied = appearance(device)
                differ = {k: (v, applied.get(k)) for k, v in wanted.items() if applied.get(k) != v}
                if differ:
                    raise LabError(f"The device did not take look {look}: wanted vs read back {differ}")
                time.sleep(2)
            if transfers:
                # Every variant starts with an empty inbox: the journeys expect their copies and upload to be new.
                environment.update(transfer_fixture(state, device, evidence))
                print("Shaping: " + proxy(f"{transfer_port} shape 0ms 0ms 0% {TRANSFER_RATE}"), flush=True)
            result_bundle = evidence / f"{label}.xcresult"
            with configured_xctestrun(xctestrun, environment, label, queue_manifest=manifest if args.queue_screen else None) as plan:
                destination = ("platform=iOS Simulator," if args.simulator else "") + f"id={device['udid']}"
                command = ["xcodebuild", "test-without-building", "-xctestrun", str(plan), "-destination", destination,
                           "-resultBundlePath", str(result_bundle), "-parallel-testing-enabled", "NO",
                           "-collect-test-diagnostics", "never", "-test-timeouts-enabled", "YES",
                           "-default-test-execution-time-allowance", str(args.test_allowance),
                           "-maximum-test-execution-time-allowance", str(args.test_allowance * 2)]
                command += [f"-only-testing:{t}" for t in targets]
                hooks = Hooks(fixture and not args.queue_screen, transfer_port)
                print(f"Running {', '.join(targets)} on {device['name']}" + (f" with look {label}" if look else "") +
                      f"; log: {evidence / (label + '.log')}", flush=True)
                begun = time.monotonic()
                try:
                    for attempt in (1, 2):
                        release_pending = not args.simulator
                        code, timed_out = stream(command, evidence / f"{label}.log", args.timeout_minutes * 60, on_line=hooks)
                        text = (evidence / f"{label}.log").read_text(errors="replace")
                        if args.queue_screen or AUTOMATION_PROMPT not in text or attempt == 2:
                            break
                        # iOS asks for the passcode before XCTest may drive a device's UI, and gives up after a
                        # minute. It asks again on the next run, so the person gets a second chance.
                        print("HUMAN: the device is asking for its passcode for \"XCTest\" (Enable UI Automation). Enter it on "
                              "the device; the lab tries once more now.", flush=True)
                        shutil.move(str(evidence / f"{label}.log"), str(evidence / f"{label}-automation-refused.log"))
                        shutil.rmtree(result_bundle, ignore_errors=True)
                finally:
                    hooks.finish()  # the plan goes whatever this raises
            results = outcomes(text)
            missing = missing_targets(targets, results)
            failed = sorted(name for name, r in results.items() if r["status"] == "failed")
            run = {"look": label, "settings": applied, "exit": code, "timed_out": timed_out, "seconds": round(time.monotonic() - begun),
                   "passed": sum(r["status"] == "passed" for r in results.values()), "failed": failed,
                   "skipped": sorted(n for n, r in results.items() if r["status"] == "skipped"),
                   "missing": missing, "hooks": hooks.handled, "xcresult": str(result_bundle),
                   "markers": sorted(set(re.findall(r"^(DEVICE_[A-Z_]+ .*)$", text, re.M)))[:40]}
            if args.queue_screen:
                run["markers"] = []  # Keep only validated measurements in the summary.
                run["queue_screen"] = queue_screen_result(text, args, device_os=summary["device"].get("os"))
                if not run["queue_screen"]:
                    problems.append("Expected one verified foreground queue sample for this platform and transport.")
                if args.queue_guest:
                    try:
                        assert_direct_tailnet(device, expected_id=peer_id)
                    except LabError as error:
                        problems.append(str(error))
                        run["queue_screen"] = None
            if transfers:
                proxy(f"{transfer_port} clear")
                run["transfers"] = verify_transfers(expected_transfers(results))
                for item in run["transfers"]["inbox"]:
                    print(f"  inbox: {item['name']} {item['bytes']} bytes, {'source unknown (photo)' if item['identical'] is None else 'identical to its source' if item['identical'] else 'DIFFERENT'}")
                for problem in run["transfers"]["problems"]:
                    print("  transfer problem: " + problem)
            run["status"] = ("passed" if code == 0 and not missing and not failed and not timed_out
                             and (not args.queue_screen or run["queue_screen"])
                             and not (run.get("transfers") or {}).get("problems") else "failed")
            summary["runs"].append(run)
            print(f"{label}: {run['status']} - {run['passed']} passed, {len(failed)} failed, {len(run['skipped'])} skipped"
                  + (f", nothing passed for {', '.join(missing)}" if missing else "") + (" (timed out)" if timed_out else ""), flush=True)
            if run["status"] != "passed":
                status = 1
                for line in re.findall(r"^.*error: .*$", text, re.M)[:8]:
                    print("  " + line[:300])
        completed = True
    except Exception as error:
        problems.append(f"run: {error}")
        raise
    finally:
        # Even a cancellation while installing the handlers must run teardown. The stack
        # delivers deferred signals before dropping the device lock.
        try:
            locks.enter_context(interrupts_deferred(signal.SIGINT, signal.SIGTERM))
        finally:
            # Each step runs whatever happened before it, and the evidence says if any of them failed.
            release_idle_timer()
            if args.look:
                cleanup("restoring settings", lambda: restore_look(device))
            for port in faulted:
                # A test that ended early may have left its fault in place.
                cleanup(f"clearing faults on {port}", lambda port=port: proxy(f"{port} clear"))
            summary["crash_reports"] = None if args.no_crash_reports else cleanup(
                "collecting crash reports", lambda: crash_reports(device, started, evidence / "crashes"))
            if summary["crash_reports"]:
                print("Crash reports: " + ", ".join(summary["crash_reports"]))
            if not completed or problems or summary["crash_reports"]:
                status = 1
            summary["problems"] = problems
            summary["finished"] = datetime.datetime.now().isoformat(timespec="seconds")
            summary["status"] = "passed" if status == 0 else "failed"
            (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
            print(f"Evidence: {evidence}")
    return status


# MARK: - CLI


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    destination = parser.add_mutually_exclusive_group()
    destination.add_argument("--device", help="name, UDID, 'iPhone' or 'iPad' (default: the only reachable one; or REMOTEFILES_LAB_DEVICE)")
    destination.add_argument("--simulator", help="dedicated simulator UDID, only for Release queue screen builds and local samples")
    commands = parser.add_subparsers(dest="command", required=True)

    sub = commands.add_parser("doctor", help="what is ready, what isn't, and who must fix it")
    sub.add_argument("--json", action="store_true")
    sub.add_argument("--require-direct", action="store_true",
                     help="fail if the device's Tailscale route is relayed or offline")
    sub.set_defaults(func=doctor)

    sub = commands.add_parser("wait", help="wait until the device is reachable and unlocked")
    sub.add_argument("--timeout", type=int, default=1800)
    sub.set_defaults(func=wait_command)

    server = commands.add_parser("server", help="disposable SSH fixture and fault proxy on this Mac").add_subparsers(dest="action", required=True)
    sub = server.add_parser("start")
    sub.add_argument("--address", help="address the device reaches (default: this Mac's tailnet IPv4)")
    sub.add_argument("--port", type=int, default=BASE_PORT)
    sub.add_argument("--fresh", action="store_true", help="regenerate the fixture files")
    sub.set_defaults(func=server_start)
    sub = server.add_parser("stop")
    sub.add_argument("--purge", action="store_true", help="also delete keys and files")
    sub.set_defaults(func=server_stop)
    sub = server.add_parser("status")
    sub.add_argument("--env", action="store_true", help="print the TEST_RUNNER_ settings (without private keys)")
    sub.set_defaults(func=server_status)

    sub = commands.add_parser("fault", help="PORT shape DELAYms JITTERms 0%% RATEmbit|none | blackhole | restore | clear | reset")
    sub.add_argument("port", type=int)
    sub.add_argument("action", nargs="+")
    sub.set_defaults(func=fault_command)

    sub = commands.add_parser("build", help="build this worktree for the device into the lab's durable snapshot")
    sub.add_argument("--scheme", default="RemoteFiles", choices=["RemoteFiles", "RemoteFilesCoreCI", "RemoteFilesAccessibility"])
    sub.add_argument("--configuration", default="Debug", choices=["Debug", "Release"],
                     help="Release is built with testability, as the performance measurements are")
    sub.add_argument("--jobs", type=int, default=2, help="max parallel compile jobs passed to xcodebuild -jobs (default 2)")
    sub.add_argument("--no-provisioning-updates", action="store_true", help="use existing signing assets only")
    sub.add_argument("--timeout-minutes", type=int, default=90)
    sub.add_argument("--wait-lock", type=int, default=3600)
    sub.set_defaults(func=build)

    sub = commands.add_parser("install", help="install the last lab build and verify the installed build number")
    sub.add_argument("--allow-stale", action="store_true")
    sub.add_argument("--wait", type=int, default=600, help="seconds to wait for an unlocked device")
    sub.add_argument("--wait-lock", type=int, default=1800)
    sub.set_defaults(func=install)

    sub = commands.add_parser("test", help="run device suites from the last lab build and keep the evidence")
    sub.add_argument("--queue-screen", choices=["download", "upload"], help="measure a foreground queue on the separate Release test host")
    sub.add_argument("--queue-guest", nargs=2, metavar=("ROOT", "TAILNET_IP:PORT"),
                     help="use the assigned disposable SFTP guest instead of the immediate local component")
    sub.add_argument("--suite", action="append", default=[], choices=sorted(SUITES))
    sub.add_argument("--only", action="append", default=[], help="TARGET/Class[/testMethod] (repeatable)")
    sub.add_argument("--look", action="append", choices=sorted(LOOKS), help="run once per appearance (repeatable); settings are restored")
    sub.add_argument("--env", action="append", default=[], help="KEY=VALUE for the test runner (TEST_RUNNER_ is added)")
    sub.add_argument("--allow-stale", action="store_true")
    sub.add_argument("--wait", type=int, default=1800, help="seconds to wait for an unlocked device")
    sub.add_argument("--wait-lock", type=int, default=1800)
    sub.add_argument("--timeout-minutes", type=int, default=90)
    sub.add_argument("--test-allowance", type=int, default=600, help="seconds per test before XCTest stops it")
    sub.add_argument("--require-direct", action="store_true",
                     help="refuse to run if the device's Tailscale route is relayed or offline")
    sub.add_argument("--no-crash-reports", action="store_true")
    sub.set_defaults(func=test)

    sub = commands.add_parser("app", help="launch, force-quit, freeze or thaw the lab app")
    sub.add_argument("action", choices=["launch", "terminate", "suspend", "resume", "state"])
    sub.add_argument("--production", action="store_true", help="act on dev.iris.RemoteFiles instead of the lab app")
    sub.add_argument("--demo", action="store_true")
    sub.add_argument("--env", action="append", default=[])
    sub.add_argument("arguments", nargs="*")
    sub.set_defaults(func=app_command)

    sub = commands.add_parser("look", help="appearance and accessibility settings, saved and restorable")
    sub.add_argument("--preset", action="append", default=[], choices=sorted(LOOKS))
    sub.add_argument("--mode", choices=["light", "dark"])
    sub.add_argument("--text-size")
    sub.add_argument("--reduce-motion", choices=["on", "off"])
    sub.add_argument("--reduce-transparency", choices=["on", "off"])
    sub.add_argument("--increase-contrast", choices=["on", "off"])
    sub.add_argument("--show", action="store_true")
    sub.add_argument("--restore", action="store_true")
    sub.set_defaults(func=look_command)

    sub = commands.add_parser("voiceover", help="turn VoiceOver on or off (restorable with look --restore)")
    sub.add_argument("state", choices=["on", "off"])
    sub.set_defaults(func=voiceover_command)

    sub = commands.add_parser("rotate", help="portrait, landscapeLeft, landscapeRight, portraitUpsideDown")
    sub.add_argument("orientation")
    sub.set_defaults(func=rotate_command)

    sub = commands.add_parser("screenshot")
    sub.add_argument("--output")
    sub.set_defaults(func=screenshot_command)

    sub = commands.add_parser("record", help="record the screen")
    sub.add_argument("--seconds", type=int, default=15)
    sub.add_argument("--output")
    sub.set_defaults(func=record_command)

    sub = commands.add_parser("pull", help="copy a path out of the lab app's data container")
    sub.add_argument("path")
    sub.add_argument("--destination")
    sub.add_argument("--production", action="store_true")
    sub.set_defaults(func=pull_command)

    sub = commands.add_parser("push", help="copy a file into the lab app's data container")
    sub.add_argument("source")
    sub.add_argument("path")
    sub.add_argument("--production", action="store_true")
    sub.set_defaults(func=push_command)

    sub = commands.add_parser("crashes", help="copy RemoteFiles crash reports from the device")
    sub.add_argument("--since", help="ISO time (default: 24 hours ago)")
    sub.set_defaults(func=crashes_command)

    sub = commands.add_parser("drive", help="agent-device on the physical device: drive -- snapshot -i")
    sub.add_argument("words", nargs=argparse.REMAINDER)
    sub.set_defaults(func=drive_command)

    args = parser.parse_args(argv)
    try:
        if args.simulator is not None:
            if not re.fullmatch(r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", args.simulator):
                raise LabError("Specify a dedicated simulator UDID.")
            args.simulator = args.simulator.upper()
            if not ((args.command == "build" and args.scheme == "RemoteFilesCoreCI" and args.configuration == "Release") or
                    (args.command == "test" and args.queue_screen and not args.queue_guest and not args.require_direct)):
                raise LabError("--simulator supports only a RemoteFilesCoreCI Release build or a local --queue-screen test.")
        if args.command in ("app", "test"):
            for item in args.env:
                key = item.partition("=")[0]
                if key in IDLE_TIMER_KEYS or key.startswith(QUEUE_SCREEN):
                    raise LabError(f"{key} is reserved for device lab tests.")
        return args.func(args)
    except LabError as error:
        print(f"device-lab: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
