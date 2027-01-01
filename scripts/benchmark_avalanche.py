#!/usr/bin/env python3
"""Interleaved Release measurements against an isolated OpenSSH fixture. See docs/AVALANCHE.md.

The optional QEMU guest uses the same v3 XCTest binary for upload and download.
The guest TCP frame profile spans the client process, including warm-up and teardown.
Stream bytes cover READY to SETTLED. Guest manifest readback is outside wallMS
and included in verifyMS. Retired guest output consumes space until guest shutdown.
"""
from __future__ import annotations

import argparse
import contextlib
import datetime
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from dataclasses import asdict, dataclass, replace

import avalanche_fixtures as fixtures
import avalanche_results as results

ROOT = Path(__file__).resolve().parents[1]
LAUNCHER_PARENT = Path("/private/tmp")
BROWSE_FILES = 100
PACKAGE = ROOT / ".build/avalanche"
SCHEMA = 3
BUNDLE = "AvalancheBenchmarks.xctest"
TEST = "AvalancheBenchmarks.TransferBenchmarks/testOperation"
FLAGS = ["--force-resolved-versions", "-c", "release", "--jobs", "2", "-Xswiftc", "-enable-testing",
         "-Xswiftc", "-DREMOTEFILES_SFTP_BENCHMARK"]
LIMITS = {"selection": 100, "download": 100, "upload": 500, "copy": 500, "cross": 500, "walk": 10_000,
          "pipeget": 50_000, "pipeput": 50_000}
SHAPES = {"wide", "deep", "extreme", "tree", "project"}


@dataclass(frozen=True)
class Case:
    mode: str
    count: int
    size: str
    shape: str
    rtt: int
    warm: bool

    @classmethod
    def parse(cls, text):
        mode, count, size, shape, rtt, state = text.split(":")
        count, rtt = int(count), int(rtt)
        if (mode not in LIMITS or not 1 <= count <= 50_000 or shape not in SHAPES or
                not 0 <= rtt <= 10_000 or state not in ("cold", "warm") or
                size != "mixed" and not (size.isascii() and size.isdecimal() and int(size) <= 1 << 30)):
            raise ValueError("Invalid workload " + text)
        return cls(mode, count, size if size == "mixed" else str(int(size)), shape, rtt, state == "warm")

    def unsupported(self):
        if self.count > LIMITS[self.mode]:
            return f"{self.mode} accepts at most {LIMITS[self.mode]} files"
        if self.mode != "walk" and self.shape != "wide":
            return "The file selection queue does not accept folders"
        if self.mode == "walk" and self.shape == "extreme":
            return "OfflineFolderDownload permits at most 16 levels"
        if self.mode == "walk":
            directories = {parent for name, _ in fixtures._layout(self.count, self.shape)
                           for parent in (Path(name), *Path(name).parents)}
            if len(directories) > 256 or len(directories) - 1 + self.count > 10_000:
                return "OfflineFolderDownload permits at most 256 directories and 10,000 entries"
            if self.payload() > 512 << 20 or self.size != "mixed" and int(self.size) > 128 << 20:
                return "OfflineFolderDownload permits at most 128 MiB per file and 512 MiB total"
        if self.mode in ("selection", "download") and self.payload() > 64 << 30:
            return "The downloads queue permits at most 64 GiB"
        return None

    def payload(self):
        if self.size == "mixed":
            return sum(map(fixtures._mixed_size, range(self.count)))
        return self.count * int(self.size)

    def required_space(self):
        # Include per-file blocks, packages and journals. Never run a large fixture
        # right up against the space the client reserves on the system volume.
        return 3 * self.payload() + (64 << 10) * self.count + (2 << 30)


def describe(case):
    return f"{case.mode}:{case.count}:{case.size}:{case.shape}:{case.rtt}:" + ("warm" if case.warm else "cold")


def output(*command):
    return subprocess.check_output(command, cwd=ROOT, text=True, stderr=subprocess.STDOUT).strip()


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def benchmark_package():
    """Use an isolated SwiftPM client of the real library, retaining the project's pins."""
    tests = PACKAGE / "Tests/AvalancheBenchmarks"
    tests.mkdir(parents=True, exist_ok=True)
    inputs = {PACKAGE / "Package.swift": ROOT / "Benchmarks/AvalanchePackage.swift",
              PACKAGE / "Package.resolved": ROOT / "Package.resolved"}
    inputs.update({tests / source.name: source for source in (ROOT / "Benchmarks/Avalanche").glob("*.swift")})
    for old in tests.glob("*.swift"):
        if old not in inputs:
            old.unlink()
    for target, source in inputs.items():
        if not target.exists() or sha256(source) != sha256(target):
            shutil.copyfile(source, target)


def input_identity():
    """Identify all tracked changes, including the index, and any extra compiled sources."""
    files = ["Package.swift", "Package.resolved", "Sources", "Vendor", "Benchmarks"]
    digest = hashlib.sha256(subprocess.check_output(["git", "diff", "--binary", "HEAD", "--", *files], cwd=ROOT))
    for name in subprocess.check_output(["git", "ls-files", "--others", "--exclude-standard", "-z", "--", *files],
                                        cwd=ROOT).split(b"\0"):
        if name:
            digest.update(name + b"\0" + sha256(ROOT / os.fsdecode(name)).encode())
    return {"revision": output("git", "rev-parse", "HEAD"), "sourceDeltaSHA256": digest.hexdigest(),
            "dirty": digest.hexdigest() != hashlib.sha256().hexdigest()}


def runner_digest(*, guest=False):
    names = ("benchmark_avalanche.py", "avalanche_fixtures.py", "avalanche_results.py",
             "latency_proxy.py", "test-openssh.sh")
    if guest:
        names += ("qemu_sftp_fixture.py", "qemu_packet_loss.py", "wait_for_log.py")
    digest = hashlib.sha256()
    for name in names:
        digest.update(name.encode() + b"\0" + bytes.fromhex(sha256(ROOT / "scripts" / name)))
    return digest.hexdigest()


def build(directory):
    """Freeze a built arm independently of later edits and rebuilds in the same checkout."""
    if directory.exists():
        raise ValueError(f"Refusing to replace {directory}")
    identity = input_identity()
    benchmark_package()
    command = ["swift", "build", "--package-path", str(PACKAGE)]
    subprocess.run([*command, "--build-tests", *FLAGS], cwd=ROOT, check=True)
    if input_identity() != identity:
        raise ValueError("Source inputs changed during the build")
    products = Path(output(*command, "-c", "release", "--show-bin-path").splitlines()[-1])
    bundle = products / BUNDLE
    binary = bundle / "Contents/MacOS/AvalancheBenchmarks"
    digest = sha256(binary)
    directory.mkdir(mode=0o700, parents=True)
    shutil.copytree(bundle, directory / BUNDLE)
    info = {**identity, "schema": SCHEMA, "pinsSHA256": sha256(ROOT / "Package.resolved"),
            "binarySHA256": digest, "swift": output("swift", "--version"), "flags": FLAGS}
    (directory / "build.json").write_text(json.dumps(info, indent=2) + "\n")
    print(json.dumps(info))


def arms(specs, windows):
    result = {}
    for text in specs:
        name, path = text.split("=", 1)
        folder = Path(path).resolve()
        info = json.loads((folder / "build.json").read_text())
        if info.get("schema") != SCHEMA:
            raise ValueError("Rebuild both arms with this version of the harness")
        binary = folder / BUNDLE / "Contents/MacOS/AvalancheBenchmarks"
        if sha256(binary) != info["binarySHA256"]:
            raise ValueError("Binary changed after build")
        for window in windows or [None]:
            width = credit = None
            if window is not None:
                values = window.split(":")
                if len(values) not in (1, 2):
                    raise ValueError("Expected WIDTH or WIDTH:BYTES")
                width = int(values[0])
                if len(values) == 2:
                    credit = int(values[1])
                if not 1 <= width <= 128 or credit is not None and not 1 <= credit <= 4 << 20:
                    raise ValueError("The research window is bounded at 128 files and 4 MiB")
            label = name + ("@" + window if window else "")
            if not label or label in result:
                raise ValueError("Missing or duplicate arm label")
            result[label] = (folder / BUNDLE, info, width, credit)
    return result


@contextlib.contextmanager
def checked_launch(arm, runner, *, guest=False):
    """Recheck the initial receipts on both sides of every launch, outside the timer."""
    bundle, info, _, _ = arm

    def check():
        if runner_digest(guest=guest) != runner:
            raise ValueError("Benchmark launcher inputs changed during the campaign")
        if guest and sha256(ROOT / "Package.resolved") != info["pinsSHA256"]:
            raise ValueError("Guest Package.resolved changed during the campaign")
        if (json.loads((bundle.parent / "build.json").read_text()) != info or
                sha256(bundle / "Contents/MacOS/AvalancheBenchmarks") != info["binarySHA256"]):
            raise ValueError("Benchmark arm changed during the campaign")

    check()
    yield
    check()


@contextlib.contextmanager
def relay(args, root, case, target=None, *, final_stats=None):
    stats = root / "relay.json"
    target = os.environ["REMOTEFILES_SFTP_PORT"] if target is None else str(target)
    command = [sys.executable, "-B", str(ROOT / "scripts/latency_proxy.py"), "--listen", "0",
               "--target", target, "--shared-bandwidth", "--rtt-ms", str(case.rtt),
               "--mbit", str(args.mbit), "--jitter-ms", str(args.jitter_ms), "--seed", str(args.seed),
               "--stall-every-bytes", str(args.stall_every_bytes), "--stall-ms", str(args.stall_ms),
               "--stats-json", str(stats)]
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as proxy:
        try:
            ready = proxy.stdout.readline().split()
            if ready[:2] != ["proxy", "ready"]:
                raise RuntimeError("Loopback relay did not start")

            def snapshot():
                previous = json.loads(stats.read_text())["sequence"]
                proxy.send_signal(signal.SIGUSR1)
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline:
                    data = json.loads(stats.read_text())
                    if data["sequence"] > previous:
                        return data
                    time.sleep(.002)
                raise TimeoutError("No byte counter snapshot")

            yield ready[2], snapshot
            if final_stats is not None:
                last_sequence = json.loads(stats.read_text())["sequence"]
        finally:
            proxy.terminate()
            try:
                proxy.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proxy.kill()
                proxy.wait()
                raise
        if proxy.returncode != 0:
            raise RuntimeError(f"Relay exited {proxy.returncode}")
        if final_stats is not None:
            # SIGTERM publishes a final cumulative snapshot before cancelling active clients.
            final = json.loads(stats.read_text())
            if final["sequence"] <= last_sequence or final["active"]:
                raise ValueError("Missing or undrained relay shutdown snapshot")
            final_stats.update(final)


def run_test(bundle, port, snapshot, timeout, fixture_env=None):
    env = os.environ.copy()
    if fixture_env is not None:
        env.update(fixture_env)
    # XCTest always connects through the byte-counting relay, including for a guest.
    env.update(REMOTEFILES_AVALANCHE="1", REMOTEFILES_SFTP_PORT=port)
    command = ["xcrun", "xctest", "-XCTest", TEST, str(bundle)]
    with subprocess.Popen(command, env=env, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          stdin=subprocess.PIPE, text=True) as test:
        deadline = threading.Timer(timeout, test.kill)
        deadline.start()
        before, after, lines = None, None, []
        try:
            for line in test.stdout:
                if line.rstrip() == "AVALANCHE READY":
                    before = snapshot()
                    test.stdin.write("GO\n")
                    test.stdin.flush()
                elif line.rstrip() == "AVALANCHE SETTLED":
                    after = snapshot()
                    test.stdin.write("CHECK\n")
                    test.stdin.flush()
                elif "Test Case" in line or "error:" in line or "threw error" in line:
                    lines.append(line.strip())
            code = test.wait()
            if code or before is None or after is None or not any("passed (" in line for line in lines):
                raise RuntimeError(f"XCTest exited {code}: " + " ".join(lines[-5:]))
            end = snapshot()
            drain = time.monotonic() + 10
            while end["active"] and time.monotonic() < drain:
                time.sleep(.01)
                end = snapshot()
        finally:
            deadline.cancel()
            if test.poll() is None:
                test.kill()
                test.wait()
    net = {key: after[key] - before[key] for key in after if key not in ("sequence", "active")}
    net.update(activeBefore=before["active"], activeAfter=after["active"], activeAtExit=end["active"],
               warmupErrors=before["errors"], teardownErrors=end["errors"] - after["errors"])
    # Incomplete counters cannot support byte, overhead or utilisation claims.
    net["complete"] = not (after["errors"] or end["active"])
    return net


def actual_manifest(case, source, work, destination):
    if case.mode in ("upload", "copy", "cross", "pipeget", "pipeput"):
        return fixtures.manifest(destination)
    queue = work / "queue"
    found = fixtures.manifest(queue)
    logical = {}
    if case.mode == "walk":
        data = json.loads((work / "walk.json").read_text())
        def relative(path):
            prefix = str(source) + "/"
            if not path.startswith(prefix) or any(part in ("", ".", "..") for part in path[len(prefix):].split("/")):
                raise ValueError("Noncanonical walk member")
            return path[len(prefix):]

        (directories,) = data["directories"]
        if directories.count(str(source)) != 1 or len(set(directories)) != len(directories):
            raise ValueError("Missing root or duplicate walk directory")
        for directory in directories:
            if directory != str(source):
                logical[relative(directory)] = None
        paths = [(relative(path), blob, "original") for path, blob in data["paths"]]
    else:
        saved = json.loads((queue / "downloads.json").read_text())
        del found["downloads.json"]
        paths = [(item["filename"], item["id"], item["filename"]) for item in saved["items"]]
    for name, identifier, leaf in paths:
        if str(uuid.UUID(identifier)).upper() != identifier or name in logical or found.pop(identifier) is not None:
            raise ValueError("Duplicate file or invalid package")
        logical[name] = found.pop(identifier + "/" + leaf)
    # OfflineFolderDownload gives each exporter its own scratch directory. release()
    # removes the exporter's contents but the worker keeps the shell until cleanup.
    # Inventory those separately. Any child, file, symlink or other name still fails.
    if case.mode == "walk":
        for name, value in list(found.items()):
            if value is None and name.startswith(".download-") and "/" not in name:
                identifier = name.removeprefix(".download-")
                if str(uuid.UUID(identifier)).upper() == identifier:
                    del found[name]
    if found:
        raise ValueError(f"{len(found)} unexpected local files or directories")
    return logical


def successes(operations, name):
    op = operations.get(name)
    return op["count"] - op["failed"] - op["eof"] if op else 0


def copy_path(case, metrics, payload, net, operations):
    """Only streamed bytes cross the relay. Count successful files, not extension attempts."""
    copies = metrics["serverSideCopies"]
    sent = metrics["bytesSent"]
    if (metrics["fileOperations"] != case.count or not 0 <= copies <= case.count
            or metrics["bytesReceived"] != sent or (not payload and copies)):
        raise ValueError("Inconsistent copy transport totals")
    streamed = case.count - copies if payload else 0
    if case.size == "mixed":
        sizes = sorted(map(fixtures._mixed_size, range(case.count)))
        low, high = sum(sizes[:streamed]), sum(sizes[copies:])
    else:
        low = high = streamed * int(case.size)
    if not low <= sent <= high:
        raise ValueError("Inconsistent streamed copy bytes")
    if sent > min(net["client_to_server_bytes"], net["server_to_client_bytes"]):
        raise ValueError("Incomplete streamed copy byte accounting")
    if operations is not None:
        published = sum(successes(operations, name) for name in ("HARDLINK", "RENAME", "POSIX-RENAME"))
        # One file can require many COPY-DATA requests. A refused first request
        # can legitimately be followed by a full streamed fallback.
        copied = successes(operations, "COPY-DATA")
        # Empty files need only the destination handle. Other copies also
        # open a source handle, whether streamed or copied on the server.
        required_opens = case.count + copies + streamed
        if (successes(operations, "OPEN") < required_opens or published < case.count or
                copied < copies or (not copies and copied) or
                successes(operations, "READ") < streamed or successes(operations, "WRITE") < streamed):
            raise ValueError("Missing SFTP copy evidence")
    if not payload:
        return "empty"
    if not copies:
        return "streamed"
    return "mixed" if streamed else "copy-data"


def validate_metrics(case, data, observe, payload, net):
    if data.get("schema") != SCHEMA:
        raise ValueError("Unexpected benchmark output version")
    operations = None
    if observe:
        requests = data["requests"]
        operations = requests["operations"]
        capture = data["times"]["requestCaptureMS"]
        if (requests["outstanding"] or requests["total"] <= 0 or capture <= 0 or
                sum(value["count"] for value in operations.values()) != requests["total"] or
                any(value["outstanding"] or sum(value["latencyHistogram"]) != value["count"]
                    or min(value["failed"], value["eof"]) < 0 or value["failed"] + value["eof"] > value["count"]
                    for value in operations.values())):
            raise ValueError("Unbalanced SFTP accounting")
        closed = successes(operations, "CLOSE")
        if (closed != operations.get("CLOSE", {}).get("count", 0) or
                closed != successes(operations, "OPEN") + successes(operations, "OPENDIR")):
            raise ValueError("Missing or unsuccessful SFTP CLOSE")
        if case.mode in ("selection", "download", "upload", "copy", "cross"):
            queue = data["persistence"]["downloads" if case.mode in ("selection", "download") else "transfers"]
            if (queue["saves"] != queue["writes"] or queue["writes"] <= 0 or
                    any(queue[key] for key in ("inFlight", "encodingFailures", "writeFailures",
                                               "fallbackWrites", "fallbackFailures"))):
                raise ValueError("Missing or failed queue saves")
    else:
        # Capture-off never waits on the deferred CLOSE probe. Even a clean
        # process exit cannot establish which replies preceded SETTLED.
        net["complete"] = False
    if case.mode == "copy":
        data["copyPath"] = copy_path(case, data["copy"], payload, net, operations)
    else:
        if case.mode in ("cross", "upload", "pipeput") and net["client_to_server_bytes"] < payload:
            raise ValueError("Incomplete upload byte accounting")
        if case.mode not in ("upload", "pipeput") and net["server_to_client_bytes"] < payload:
            raise ValueError("Incomplete download byte accounting")


def order(arms, iteration):
    """Rotate every arm through every position. Reverse successive full rotations."""
    items = list(arms.items())
    cycle, shift = divmod(iteration, len(items))
    if cycle % 2 and len(items) > 2:
        items.reverse()
    return items[shift:] + items[:shift]


def guest_upload(case):
    # SFTP v3 cannot establish that remote copies have independent inodes.
    if case.mode not in ("download", "upload"):
        raise ValueError("Guest measurements support only download and upload")
    return case.mode == "upload"


def guest_storage(cases, samples):
    """Remaining space including retained wide trees and all arms, without generating files."""
    remaining_bytes, inodes = 512 << 20, 1024  # leave room for the guest OS and temporary files
    budgets = {}
    for case in reversed(cases):
        copies = samples if guest_upload(case) else 1
        # Allow for files/avalanche, source, empty, browse, its files and
        # one new output directory per sample (even for downloads).
        entries = 5 + BROWSE_FILES + samples + case.count * copies
        remaining_bytes += case.payload() * copies + (64 << 10) * entries
        inodes += entries
        budgets[case] = remaining_bytes, inodes
    return budgets


def guest_connections(packets, net, final_stats):
    """Reject unaccounted guest openings, including those outside READY–SETTLED."""
    opened = packets.get("initial_connections")
    lifetime = final_stats.get("connections")
    measured = net.get("connections")
    if (any(type(n) is not int for n in (opened, lifetime, measured))
            or opened <= 0 or opened != lifetime or not 0 <= measured <= lifetime):
        raise ValueError(f"Guest TCP connection mismatch: {opened} openings, {lifetime} relay lifetime, "
                         f"{measured} during measurement")
    return lifetime


def sample(args, root, case, arm, expected, vm=None):
    remote_output = vm is not None and guest_upload(case)
    bundle, info, width, credit = arm
    tree = root / "files/avalanche"
    source = tree / "source"
    work = root / "client"
    destination = tree / "output"
    work.mkdir()
    destination.mkdir()
    try:
        request = dict(asdict(case), browse=args.browse, idleBrowser=args.idle_browser, observe=not args.no_counters,
                       width=width, credit=credit)
        (root / "request.json").write_text(json.dumps(request))
        # Impose RTT once, below guest TCP. The stream relay still counts bytes
        # between READY and SETTLED and can provide a shared bandwidth cap.
        profile = contextlib.nullcontext()
        relay_case, target, fixture_env = case, None, None
        if vm is not None:
            profile = vm.measure(rtt_ms=case.rtt, loss_percent=args.loss_percent, seed=args.seed)
            relay_case, target, fixture_env = replace(case, rtt=0), vm.port, vm.environment
        final_stats = {} if vm is not None else None
        with profile as packets:
            with relay(args, root, relay_case, target, final_stats=final_stats) as (port, snapshot):
                net = run_test(bundle, port, snapshot, args.timeout, fixture_env)
        if vm is not None:
            net["lifetimeConnections"] = guest_connections(packets, net, final_stats)
        data = json.loads((work / "result.json").read_text())
        started = time.monotonic()
        if vm is not None:
            # measure() has drained and disabled the packet profile. Independently
            # check the complete jailed tree and retire this arm's output.
            vm.verify(expected, writes=remote_output)
            data["guestVerifyMS"] = (time.monotonic() - started) * 1000
            frame_counts = (packets["to_guest"], packets["from_guest"])
            matched = sum(d["matched_frames"] for d in frame_counts)
            dropped = sum(d["dropped_frames"] for d in frame_counts)
            if not args.loss_percent and dropped:
                raise ValueError("Unexpected drops in the guest control")
            data["guestPackets"] = dict(packets, observedLossPercent=100 * dropped / matched)
        if remote_output:
            # A stray local copy must never stand in for a verified guest write.
            fixtures.verify({}, fixtures.manifest(destination))
        else:
            fixtures.verify(expected, actual_manifest(case, source, work, destination))
        verify_ms = (time.monotonic() - started) * 1000
        started = time.monotonic()
        fixtures.verify(expected, fixtures.manifest(source))
        data["sourceCheckMS"] = (time.monotonic() - started) * 1000
        wall = data["times"]["wallMS"]
        if not wall > 0 or not data["times"].get("firstMS") or data["times"]["firstMS"] > wall:
            raise ValueError("Missing first completion or invalid duration")
        results.validate_browse(data, args.browse)
        if args.browse:
            data["browseNoCompletions"] = not data["browseCompletions"]
        payload = sum(entry[0] for entry in expected.values() if entry is not None)
        validate_metrics(case, data, not args.no_counters, payload, net)
        data.update(build=info, network=net, payloadBytes=payload, filesPerSecond=case.count * 1000 / wall,
                    verifyMS=verify_ms, verifiedMS=wall + data["times"]["stateCheckMS"] + verify_ms,
                    payloadMbit=payload * .008 / wall, verified=True)
        if data.get("requests"):
            requests = data["requests"]
            data["requestsPerFile"] = requests["total"] / case.count
            # Includes competing browser traffic when enabled. Report that scope in
            # the row to keep it out of file-only service demand calculations.
            data["requestScope"] = "with-browser" if args.browse else "transfer"
            capture = data["times"].get("requestCaptureMS")
            if capture:
                data["meanOutstanding"] = sum(v["totalLatencyUS"] for v in requests["operations"].values()) / (capture * 1000)
        if net["complete"] and not args.browse and case.mode != "copy":
            directions = 2 if case.mode == "cross" else 1
            data["overheadBytes"] = net["server_to_client_bytes"] + net["client_to_server_bytes"] - directions * payload
            if data["overheadBytes"] < 0:
                raise ValueError("Incomplete SSH stream byte accounting")
        if net["complete"] and args.mbit and not args.browse and case.mode != "copy":
            data["payloadUtilisation"] = data["payloadMbit"] / args.mbit
        return data
    finally:
        shutil.rmtree(destination)
        shutil.rmtree(work)


@contextlib.contextmanager
def publish_guest(output_path):
    """Publish one complete file, atomically and without replacing existing evidence."""
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=output_path.parent,
                                     prefix=".avalanche-pending-") as stream:
        yield stream
        stream.flush()
        os.fsync(stream.fileno())
        # The sibling is on the same filesystem. link() also rejects a destination
        # created by another process since the initial fresh-path check.
        os.link(stream.name, output_path)


@contextlib.contextmanager
def campaign_output(output_path, campaign, guest):
    """Only publish successful guest samples after QEMU and the filter exit cleanly."""
    if not guest:
        with output_path.open("a", encoding="utf-8") as stream:
            yield stream
        return

    def cancel(signum, _frame):
        raise SystemExit(128 + signum)

    # The fleet queue may terminate the process group. Unwind the guest's
    # private disks and key directory even when the driver receives SIGTERM.
    with tempfile.TemporaryFile(mode="w+", encoding="utf-8", dir=output_path.parent) as pending:
        previous = signal.signal(signal.SIGTERM, cancel)
        try:
            yield pending
        except BaseException as error:
            # Preserve diagnostics and any completed arms, but keep an
            # interrupted campaign out of the verified summary.
            pending.seek(0)
            with publish_guest(output_path) as stream:
                recorded = False
                for row in map(json.loads, pending):
                    if "unsupported" not in row:
                        row["verified"] = False
                        row.setdefault("error", f"Guest campaign aborted: {error}")
                        recorded = True
                    print(json.dumps(row, sort_keys=True, allow_nan=False), file=stream)
                if not recorded:
                    print(json.dumps(dict(campaign=campaign, verified=False, error=str(error))), file=stream)
            raise
        else:
            pending.seek(0)
            with publish_guest(output_path) as stream:
                shutil.copyfileobj(pending, stream)
        finally:
            signal.signal(signal.SIGTERM, previous)


def prepare_tree(root):
    if root.parent != LAUNCHER_PARENT or not root.name.startswith("remotefiles-openssh."):
        raise ValueError("Expected disposable launcher directory")
    tree = root / "files/avalanche"
    tree.mkdir()
    (tree / "empty").mkdir()
    fixtures.generate(tree / "browse", BROWSE_FILES, "0", "wide")
    return tree


def run(args):
    use_guest = getattr(args, "guest_image", None) is not None
    runner = runner_digest(guest=use_guest)
    built = arms(args.arm, args.window)
    specs = list(args.case or [])
    for filename in args.case_file or []:
        specs.extend(line.strip() for line in filename.read_text().splitlines() if line.strip())
    cases = [Case.parse(text) for text in specs]
    if not cases or len(set(cases)) != len(cases):
        raise ValueError("Provide a nonempty set of distinct workloads with --case or --case-file")
    if args.window and any(c.mode not in ("download", "selection", "walk", "pipeget", "pipeput") for c in cases):
        raise ValueError("Window overrides require a supported scheduler")
    if args.window and any(c.mode == "walk" for c in cases) and any(":" in value for value in args.window):
        raise ValueError("Offline walks have fixed byte limits")
    if use_guest:
        for case in cases:
            guest_upload(case)  # Validate the full menu before starting a guest.
            if reason := case.unsupported():
                raise ValueError(f"Unsupported guest workload {describe(case)}: {reason}")
        if os.path.lexists(args.output):
            raise FileExistsError("Guest campaigns require a fresh --output path")
    # Carry the outer process's receipt through the fixture launcher, which
    # re-enters this driver in a new interpreter before the first sample.
    receipts = {label: arm[1] for label, arm in built.items()}
    launch = hashlib.sha256(json.dumps([runner, receipts], sort_keys=True).encode()).hexdigest()
    if not use_guest and not args.inside:
        env = dict(os.environ, REMOTEFILES_TEST_PORT=str(args.port), REMOTEFILES_TEST_JUMP_PORT=str(args.port + 1),
                   REMOTEFILES_AVALANCHE_INPUTS=launch)
        command = [str(ROOT / "scripts/test-openssh.sh"), sys.executable, "-B", str(Path(__file__).resolve()),
                   *sys.argv[1:], "--inside"]
        subprocess.run(command, check=True, env=env)
        return
    if not use_guest:
        if os.environ.get("REMOTEFILES_AVALANCHE_INPUTS", launch) != launch:
            raise ValueError("Benchmark inputs changed across the fixture launcher")
        root = Path(os.environ["REMOTEFILES_SFTP_FIXTURE"])
        tree = prepare_tree(root)
    environment = dict(machine=output("sysctl", "-n", "machdep.cpu.brand_string"), os=platform.mac_ver()[0],
                       xcode=output("xcodebuild", "-version"))
    link = dict(mbit=args.mbit, jitterMS=args.jitter_ms, seed=args.seed, stallMS=args.stall_ms,
                stallEveryBytes=args.stall_every_bytes, browse=args.browse, idleBrowser=args.idle_browser,
                counters=not args.no_counters)
    server = contextlib.nullcontext()
    if use_guest:
        # Use the exact helpers covered by checked_launch. The local OpenSSH
        # route needs neither QEMU nor the guest's Python dependencies.
        import qemu_sftp_fixture as guest
        if guest.SCRIPTS != ROOT / "scripts":
            raise ValueError("Use the guest helpers from the benchmark checkout")
        budgets = guest_storage(cases, args.runs * len(built))
        retained = budgets[cases[0]][0]
        if retained > guest.DISK_BYTES:
            raise OSError(f"Guest campaign needs {retained} bytes including headroom, exceeding the virtual disk")
        # Only one local case is live at a time. Every guest case remains on
        # the host's sparse overlay, alongside the private base copy and boot files.
        host_bytes = max(case.required_space() for case in cases) + retained + guest.IMAGE_BYTES + (512 << 20)
        if host_bytes > shutil.disk_usage(LAUNCHER_PARENT).free:
            raise OSError(f"Insufficient host space for local cases and cumulative guest disk growth ({host_bytes} bytes)")
        lockfile = ROOT / "Package.resolved"
        raw = lockfile.read_bytes()
        pins = hashlib.sha256(raw).hexdigest()
        if any(info.get("pinsSHA256") != pins for _, info, _, _ in built.values()):
            raise ValueError("Guest arms must use the same project Package.resolved")
        packages = sorted(json.loads(raw)["pins"], key=lambda pin: pin["identity"])
        canonical = json.dumps(packages, sort_keys=True, separators=(",", ":")).encode()
        server = guest.guest(args.guest_image)
        environment.update(guestImageSHA256=guest.IMAGE_SHA256, packagesSHA256=hashlib.sha256(canonical).hexdigest(),
                           qemu=output("qemu-system-aarch64", "--version").splitlines()[0])
        link.update(transport="qemuGuestTCP", lossPercent=args.loss_percent, relayRTTMS=0,
                    guestInodeEvidence=False, guestFileCache="uncontrolled",
                    packetScope="wholeClientProcess", streamScope="readyToSettled")
    else:
        environment["sshd"] = output("/usr/sbin/sshd", "-V")
    campaign = str(uuid.uuid4())
    with campaign_output(args.output, campaign, use_guest) as stream, server as vm:
        if use_guest:
            root = vm.root
            vm.require_space(*budgets[cases[0]])
            tree = prepare_tree(root)

        def emit(record):
            stream.write(json.dumps(record, sort_keys=True, allow_nan=False) + "\n")
            stream.flush()

        for case in cases:
            spec = describe(case)
            if reason := case.unsupported():
                emit(dict(case=spec, unsupported=reason))
                print(f"{spec} unsupported: {reason}", flush=True)
                continue
            source = tree / "source"
            required = case.required_space()
            if use_guest:
                if case != cases[0]:
                    vm.require_space(*budgets[case])
                # Retired cases are already reflected in current host and guest
                # free space. Only charge future overlay growth again.
                required += budgets[case][0]
            if required > shutil.disk_usage(tree).free:
                raise OSError("Insufficient free space for this fixture and its verified copies")
            fixtures.generate(source, case.count, case.size, case.shape)
            expected = fixtures.manifest(source)
            fixtures.verify_plan(expected, case.count, case.size, case.shape)
            if vm is not None:
                vm.stage(expected, fixtures.manifest(tree / "browse"), upload_only=guest_upload(case))
                environment["sshd"] = vm.server_version
            digest = hashlib.sha256(json.dumps(expected, sort_keys=True).encode()).hexdigest()
            for iteration in range(args.runs):
                for position, (label, arm) in enumerate(order(built, iteration), 1):
                    record = dict(case=spec, label=label, run=iteration + 1, link=link, environment=environment,
                                  campaign=campaign, position=position, runnerSHA256=runner,
                                  started=datetime.datetime.now(datetime.timezone.utc).isoformat(), load=os.getloadavg(),
                                  manifestSHA256=digest)
                    try:
                        with checked_launch(arm, runner, guest=use_guest):
                            record.update(sample(args, root, case, arm, expected, vm))
                        if vm is not None:
                            if case == cases[0] and iteration == 0 and position == 1:
                                record["guestPlan"] = dict(cases=list(map(describe, cases)), labels=list(built),
                                                           runs=args.runs)
                            # A small sample can get zero drops even with a positive
                            # target. Keep it, but never pool it with observed loss.
                            record["link"] = dict(link, lossObserved=record["guestPackets"]["observedLossPercent"] > 0)
                    except Exception as error:
                        emit(dict(record, verified=False, error=str(error)))
                        raise
                    emit(record)
                    state = "verified" if vm is None else "manifests verified, pending guest shutdown"
                    print(f"{spec} {label} #{iteration+1}: {record['times']['wallMS']:.1f} ms, "
                          f"{record['filesPerSecond']:.1f} files/s, {state}", flush=True)
            shutil.rmtree(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    command = sub.add_parser("build", help="build and save a Release arm")
    command.add_argument("directory", type=Path)
    command = sub.add_parser("matrix", help="print workloads for --case-file without running them")
    command.add_argument("--mode", choices=sorted(LIMITS), action="append", required=True)
    command.add_argument("--suite", choices=results.SUITES, default="routine")
    command = sub.add_parser("summary", help="summarise verified JSONL with n, median, minimum and maximum")
    command.add_argument("results", type=Path, nargs="+")
    command = sub.add_parser("run", help="measure one or more alternating Release arms")
    command.add_argument("--arm", action="append", metavar="LABEL=DIRECTORY", required=True)
    command.add_argument("--case", action="append", metavar="MODE:COUNT:BYTES:SHAPE:RTT:STATE")
    command.add_argument("--case-file", action="append", type=Path)
    command.add_argument("--window", action="append", metavar="WIDTH[:BYTES]")
    command.add_argument("--output", required=True, type=Path)
    command.add_argument("--port", type=int, default=36512, help="first port of the local sshd launcher's port pair")
    command.add_argument("--guest-image", type=Path, help="use the pinned disposable QEMU SFTP guest for download "
                         "and upload only (see Tests/LinuxSearchAcceptance/QEMU_PACKET_LOSS.md)")
    command.add_argument("--loss-percent", type=float, help="seeded frame loss on the guest TCP leg, default 0 "
                         "with --guest-image. The case RTT applies on that leg only")
    command.add_argument("--runs", type=int, default=3)
    command.add_argument("--timeout", type=int, default=900, help="seconds per sample")
    command.add_argument("--mbit", type=float, default=0)
    command.add_argument("--jitter-ms", type=float, default=0)
    command.add_argument("--seed", type=int, default=0)
    command.add_argument("--stall-every-bytes", type=int, default=0)
    command.add_argument("--stall-ms", type=float, default=0)
    browser = command.add_mutually_exclusive_group()
    browser.add_argument("--browse", action="store_true")
    browser.add_argument("--idle-browser", action="store_true", help="matched preconnected, idle browser control")
    command.add_argument("--no-counters", action="store_true")
    command.add_argument("--inside", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.action == "build":
        build(args.directory)
    elif args.action == "matrix":
        for spec in results.matrix(args.mode, args.suite):
            print(spec)
    elif args.action == "summary":
        for summary in results.summarise(args.results):
            print(json.dumps(summary, sort_keys=True, allow_nan=False))
    elif (not all(math.isfinite(value) and value >= 0 for value in (args.mbit, args.stall_ms, args.jitter_ms))
          or args.stall_every_bytes < 0 or bool(args.stall_every_bytes) != bool(args.stall_ms)):
        parser.error("Expected nonnegative finite rates and a complete stall configuration")
    elif args.runs < 1 or args.timeout <= 0 or not 1024 <= args.port < 65535:
        parser.error("Use positive runs and timeout, and two unprivileged ports")
    elif args.loss_percent is not None and (args.guest_image is None or not 0 <= args.loss_percent <= 100):
        parser.error("--loss-percent requires --guest-image and a percentage between 0 and 100")
    elif args.guest_image is not None and (args.inside or args.jitter_ms or args.stall_ms):
        parser.error("Use the guest without the local launcher, stream jitter or modelled stalls")
    else:
        if args.guest_image is not None and args.loss_percent is None:
            args.loss_percent = 0.0
        run(args)


if __name__ == "__main__":
    main()
