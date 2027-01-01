#!/usr/bin/env python3
"""Run acceptance from an immutable source snapshot and retain evidence.

Requires Xcode 27, Swift 6, Python 3, and an available iOS 27 simulator.
Uses only disposable local files/SSH keys and a loopback-only sshd.
"""
import argparse
import contextlib
from collections import Counter, defaultdict
from datetime import datetime, timezone
import fcntl
import hashlib
import json
from itertools import islice
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time


SIMULATOR_ALLOWED_SKIPS = {
    "IdentityTests/testTrustStoreWritesUseCompleteFileProtection": "Data Protection classes require device storage.",
    "IdentityTests/testSimulatedFaceIDReadsTheStoredKey": "Requires a host-sent Face ID match.",
    "IdentityTests/testCancellingFaceIDDismissesThePromptWithoutReading": "Requires an enrolled Face ID fixture.",
    "IdentityTests/testSimulatedEnrolmentChangeInvalidatesTheStoredKey": "Requires changing enrolment on a physical device.",
    "FileManagementUITests/testFullScreenGivesTheReaderTheWholeWorkspace": "Requires an iPad's workspace.",
    "FileManagementUITests/testTheEditorKeepsWhatWasTypedWhileTheWindowIsResized": "Requires an iPad's workspace.",
    "RemoteFilesUITests/testAdaptiveWorkspaceKeepsLibraryFolderAndReaderOnIPad": "Requires an iPad's workspace.",
    "RemoteFilesUITests/testLastFolderRowCanOpenAfterOpeningAReader": "Requires an iPad's workspace.",
}
# Each simulator lane's inventoried sources, scheme and XCTest selection, in execution order. Each
# builds first, and may boot its disposable device between the build and the tests.
SIMULATOR_LANES = {
    "simulator-core": (["Tests/RemoteFilesCoreTests"], "RemoteFilesCoreCI", ["-only-testing:RemoteFilesTests"]),
    "simulator-ui": (["Tests/RemoteFilesUITests"], "RemoteFiles", ["-only-testing:RemoteFilesUITests"]),
    "voiceover": (["Tests/VoiceOverFixtures"], "RemoteFilesAccessibility", ["-only-testing:RemoteFilesAccessibilityUITests"]),
}
LANES = ("macos-openssh", *SIMULATOR_LANES, "release-device-compile")
# A shard is a set of whole classes in the core lane, whose tests share fixtures by class, and of
# single methods in the UI lane, where one class holds most of the journeys.
SHARD_UNITS = {"simulator-core": "class", "simulator-ui": "method"}
DURATIONS = Path(__file__).resolve().parents[1] / ".github/test-durations.json"
# What a built lane needs to run elsewhere: the test configuration, the apps and the test bundles.
PRODUCT_PATTERNS = ("*.xctestrun", "*-iphonesimulator/*.app", "*-iphonesimulator/*.xctest",
                    "*-iphonesimulator/*.bundle", "*-iphonesimulator/PackageFrameworks")
DEFAULT_COMMAND_MINUTES = 30
# Test execution that outgrows the default; an explicit --timeout-minutes still bounds every command.
# VoiceOver's took 1,736 seconds on runner image 20261119.0378 (docs/CI_HISTORY.md, 20 November 2026).
# After the UI inventory grew to 67 journeys, hosted runs reached 61-64 passing tests at 3,600 seconds.
EXECUTION_DEADLINE_SECONDS = {"simulator-ui": 80 * 60, "voiceover": 45 * 60}
# The UI lane's shards together have more than the whole lane's time, so that one slow runner is
# not stopped: a third of the journeys takes about 19 minutes on a settled runner.
SHARD_EXECUTION_SECONDS = 40 * 60
# A new device's first boot on a hosted runner. Of 266 boots from 3 to 9 November the median took
# 104 seconds, 20 took over three minutes and the slowest that finished took 298, counting both
# commands. One was stopped at the old 300-second bound while the load was still 512, so it was
# slow rather than hung (docs/CI_HISTORY.md). The bound leaves that tail twice the room.
BOOT_COMMAND_SECONDS = 60
BOOT_STATUS_SECONDS = 600


def timed(phases, name, operation):
    started = time.monotonic()
    phase = {"name": name, "started_utc": datetime.now(timezone.utc).isoformat(),
             "load_before": list(os.getloadavg()), "status": "failed"}
    phases.append(phase)
    print("Starting phase: " + name, flush=True)
    try:
        result = operation()
        phase["status"] = "passed"
        return result
    finally:
        phase["seconds"] = round(time.monotonic() - started, 3)
        phase["load_after"] = list(os.getloadavg())
        print("Phase " + name + ": " + phase["status"] + " (" + str(phase["seconds"]) + "s)", flush=True)


def ci_build_settings(cache):
    if cache is None:
        return []
    return ["COMPILATION_CACHE_ENABLE_CACHING=YES", "COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES",
            "COMPILATION_CACHE_CAS_PATH=" + str(cache), "COMPILER_INDEX_STORE_ENABLE=NO"]


def boot_selected_simulator(run, simulator):
    # CI created this specific disposable device without booting it. Never touch
    # any other Simulator.
    log = run.output / "simulator-boot.log"
    phases = run.metadata["phases"]
    def boot():
        with log.open("w") as handle:
            for command, timeout in ((["xcrun", "simctl", "boot", simulator], BOOT_COMMAND_SECONDS),
                                     (["xcrun", "simctl", "bootstatus", simulator, "-b"], BOOT_STATUS_SECONDS)):
                subprocess.run(command, stdout=handle, stderr=subprocess.STDOUT, check=True, timeout=timeout)
    timed(phases, "simulator-boot", boot)
    if run.measure_resources:
        settle = run.metadata["simulator_settle"] = timed(phases, "simulator-settle", settle_after_boot)
        if not settle["settled"]:
            timed(phases, "host-check", require_host)


def settle_after_boot(threshold=None, limit=480, interval=15, load=os.getloadavg, sleep=time.sleep, clock=time.monotonic):
    """A freshly booted simulator starts its widgets and system services for several minutes.
    On a three-CPU hosted runner the 1-minute load then sits at 400-600 and falls to about
    100 within 10-15 minutes. Tests launched into that start under several times the later
    load, so wait (bounded) until it drops below 40 per logical CPU. A 90-second bound was
    tried on 3 November: the load was still rising at 530 when the UI journeys started and
    the first long journey exceeded its allowance (docs/CI_HISTORY.md). Never fails the lane."""
    threshold = threshold or 40 * (os.cpu_count() or 1)
    samples, started = [], clock()
    while True:
        # By the clock: adding up the pauses let this take 12 minutes on an overloaded runner.
        current, waited = load()[0], round(clock() - started)
        samples.append([waited, round(current, 1)])
        if current <= threshold or waited >= limit:
            return {"threshold": threshold, "limit_seconds": limit, "waited_seconds": waited,
                    "settled": current <= threshold, "samples": samples}
        sleep(interval)


def read_ps():
    return subprocess.run(["ps", "-Aro", "pcpu=,comm="], capture_output=True, text=True, timeout=10).stdout


def host_responds(interval=15, read=read_ps, sleep=time.sleep):
    """Whether the host lists its processes within ten seconds twice in a row, before failing to
    three times. One answer is not enough: a runner gave one and then none for 30 minutes. Load
    alone does not tell, because lanes have passed after settling at 600 (docs/CI_HISTORY.md,
    26 December 2026)."""
    answered = missed = 0
    while True:
        try:
            answers = bool(parse_ps_cpu(read()))
        except (OSError, subprocess.SubprocessError):
            answers = False
        answered, missed = (answered + 1, missed) if answers else (0, missed + 1)
        if answered == 2 or missed == 3:
            return answered == 2
        sleep(interval)


def require_host():
    if not host_responds():
        report_stopped_host()
        raise RuntimeError("The runner stopped answering after the simulator booted. No test was started, "
                           "so this says nothing about the code. Run the job again.")


def report_stopped_host():
    # .github/workflows/rerun-lost-macs.yml runs a job again when it finds this title.
    print("::error title=Runner stopped answering::No test was started, so this says nothing about the code.", flush=True)


def pending_test_manager(log, interrupted=False):
    """Identify Xcode's first, still pending testmanagerd socket lookup, before launching the test host.

    This is an optimisation for a known Xcode 27 diagnostic layout. Missing, ambiguous or changed
    evidence must leave the normal deadline and failure handling in charge.
    """
    bundle = log.with_suffix(".xcresult")
    try:
        if (bundle / "Info.plist").exists():
            return None
        session, = bundle.glob("Staging/*/Diagnostics/*/*/Session-*.log")
        if session.with_name("StandardOutputAndStandardError.txt").stat().st_size:
            return None
        # Read only small startup logs, and never mistake a truncated prefix for the end.
        with session.open("rb") as handle, log.open("rb") as console:
            data, output = handle.read(65536), console.read(65536)
        if len(data) == 65536 or len(output) == 65536:
            return None
        if (data.count(b"Setting up test runner session\n") != 1 or data.count(b"TESTMANAGERD_SIM_SOCK") != 1
                or not data.endswith(b"Calling -[SimDevice getenv:error:] for TESTMANAGERD_SIM_SOCK\n")
                or any(marker in data for marker in (b"Launch session started", b"Test Suite '", b"Test Case '", b": error:"))):
            return None
        # Nothing from a test, even a partial line, may appear after the invocation and bundle path.
        header = re.match(rb"Command line invocation:\n    [^\n]+\n\nWriting result bundle at path:\n\t[^\n]+\.xcresult\n\n", output)
        if not header:
            return None
        tail = output[header.end():]
        # Only known teardown from xcodebuild, time and the interrupted OpenSSH fixture is benign.
        if tail and not interrupted:
            return None
        for line in tail.splitlines(keepends=True):
            if line in (b"** BUILD INTERRUPTED **\n", b"Terminated: 15\n", b"time: command terminated abnormally\n"):
                continue
            if not re.fullmatch(rb"(?:tail|scripts/test-openssh.sh: line \d+): /private/tmp/remotefiles-openssh\.\w+/"
                                rb"sshd\.(?:log|stop): No such file or directory\n", line):
                return None
        return session, data, header[0]
    except (OSError, ValueError):
        return None


def parse_shard(text):
    match = re.fullmatch(r"(\d+)/(\d+)", text)
    if not match or not 1 <= int(match[1]) <= int(match[2]):
        raise argparse.ArgumentTypeError("Expected SHARD/COUNT, such as 1/3")
    return int(match[1]), int(match[2])


def shard_units(lane, expected, count, durations=None):
    """Divide a lane's inventory into `count` disjoint lists of XCTest identifiers of similar length.

    Every shard computes the same division from the same source, so together they are the inventory.
    Recorded durations only balance it: a unit without one counts as the median and is never dropped.
    """
    recorded = (json.loads(DURATIONS.read_text()) if durations is None else durations).get(lane, {})
    ordinary = sorted(recorded.values())[len(recorded) // 2] if recorded else 1
    units = {name.split("/")[0] if SHARD_UNITS[lane] == "class" else name for name in expected}
    if len(units) < count:
        raise ValueError(lane + " has too few tests for " + str(count) + " shards")
    shards = [[0, index, []] for index in range(count)]
    for unit in sorted(units, key=lambda unit: (-recorded.get(unit, ordinary), unit)):
        shortest = min(shards, key=lambda shard: (shard[0], shard[1]))
        shortest[0] += recorded.get(unit, ordinary)
        shortest[2].append(unit)
    return [sorted(units) for _, _, units in shards]


def shard_selection(lane, bundle, expected, shard, count, durations=None):
    """This shard's expected results and its XCTest selection.

    The first shard runs the whole bundle except what the others run, rather than a list of its own.
    A test the source inventory missed therefore still runs, and fails the lane as an unexpected result.
    """
    shards = shard_units(lane, expected, count, durations)
    mine = set(shards[shard - 1])
    selected = {name for name in expected if name in mine or name.split("/")[0] in mine}
    if shard > 1:
        return selected, ["-only-testing:" + bundle + "/" + unit for unit in shards[shard - 1]]
    return selected, ["-only-testing:" + bundle] + [
        "-skip-testing:" + bundle + "/" + unit for others in shards[1:] for unit in others]


def pack_products(derived, archive, metadata):
    """Archive what other jobs need to test this build, labelled with the source it came from."""
    products = derived / "Build/Products"
    write_json(products / "source.json", {key: metadata[key] for key in ("commit", "source_tree_sha256")})
    paths = sorted(str(path.relative_to(products)) for pattern in PRODUCT_PATTERNS for path in products.glob(pattern))
    subprocess.run(["tar", "--zstd", "-cf", str(archive), "-C", str(products), "source.json", *paths], check=True, timeout=600)


def test_configuration(products, scheme, metadata):
    """The built scheme's .xctestrun file, only if it was built from exactly this source."""
    built = json.loads((products / "source.json").read_text())
    if any(built.get(key) != metadata[key] for key in ("commit", "source_tree_sha256")):
        raise RuntimeError("The build products came from other source: " + str(built.get("commit")))
    found = sorted(products.glob(scheme + "_*.xctestrun"))
    if len(found) != 1:
        raise RuntimeError("Expected one test configuration for " + scheme + ", found " + str(len(found)))
    return found[0]


def capture(command, cwd=None, timeout=300):
    return subprocess.check_output(command, cwd=cwd, text=True, timeout=timeout).strip()


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def source_files(repo):
    return sorted(set(subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=repo
    ).decode().split("\0")) - {""})


def manifest(repo, files):
    entries = []
    for relative in files:
        path = repo / relative
        if not path.exists() and not path.is_symlink():
            continue  # A tracked deletion is represented by its absence and the patch.
        if path.is_symlink():
            data, kind = os.readlink(path).encode(), "symlink"
        elif path.is_file():
            data, kind = path.read_bytes(), "file"
        else:
            raise RuntimeError("Unsupported source entry (e.g. submodule): " + relative)
        entries.append({"path": relative, "kind": kind, "executable": bool(path.lstat().st_mode & 0o111),
                        "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()})
    return entries


def tree_hash(entries):
    return hashlib.sha256(json.dumps(entries, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def snapshot(repo, output, allow_dirty, use_checkout=False):
    head = capture(["git", "rev-parse", "HEAD"], repo)
    status = capture(["git", "status", "--porcelain=v1", "--untracked-files=all"], repo)
    if use_checkout and (status or allow_dirty):
        raise RuntimeError("Direct checkout validation requires a clean, dedicated checkout; do not use --allow-dirty")
    if status and not allow_dirty:
        raise RuntimeError("Working tree is dirty. Commit tested changes or pass --allow-dirty to identify the exact snapshot.")
    files = source_files(repo)
    before = manifest(repo, files)
    for entry in before:
        if entry["kind"] == "symlink" and not (repo / entry["path"]).resolve().is_relative_to(repo):
            raise RuntimeError("Source symlink escapes repository: " + entry["path"])
    target = repo if use_checkout else output / "source"
    if not use_checkout:
        target.mkdir()
        for entry in before:
            src, dst = repo / entry["path"], target / entry["path"]
            dst.parent.mkdir(parents=True, exist_ok=True)
            if entry["kind"] == "symlink":
                dst.symlink_to(os.readlink(src))
            else:
                shutil.copy2(src, dst)
    after = manifest(repo, source_files(repo))
    if before != after or (not use_checkout and manifest(target, files) != before) or capture(["git", "rev-parse", "HEAD"], repo) != head:
        raise RuntimeError("Source changed during snapshot. Re-run after concurrent edits finish.")
    patch = subprocess.check_output(["git", "diff", "--binary", "HEAD"], cwd=repo)
    (output / "source.patch").write_bytes(patch)
    (output / "source-status.txt").write_text(status + "\n")
    write_json(output / "source-manifest.json", before)
    return target, {"commit": head, "git_tree": capture(["git", "rev-parse", "HEAD^{tree}"], repo),
                    "branch": capture(["git", "branch", "--show-current"], repo), "dirty": bool(status),
                    "mode": "working-tree snapshot" if status else "exact commit",
                    "source_tree_sha256": tree_hash(before), "patch_sha256": hashlib.sha256(patch).hexdigest(),
                    "source_capture": "dedicated checkout" if use_checkout else "immutable copy"}


def expected_tests(root, platform, directories):
    """Fail closed on unrecognized conditionals or a test outside a known class.

    This small repository uses XCTest methods and os(iOS)/os(macOS) conditionals.
    Source inventory catches a new test file omitted from the Xcode project.
    """
    tests = set()
    for directory in directories:
        for path in sorted((root / directory).glob("*.swift")):
            active, stack, classname = True, [], None
            for line in path.read_text().splitlines():
                # Most lines are test bodies. Only run a pattern if its literal text is present.
                directive = re.match(r"\s*#(if|elseif|else|endif)\b(.*)", line) if "#" in line else None
                if directive:
                    kind, expression = directive.groups()
                    if kind in ("if", "elseif"):
                        condition = re.fullmatch(r"\s*os\((iOS|macOS)\)\s*", expression)
                        if not condition:
                            raise RuntimeError("Unrecognized test conditional in " + str(path) + ": " + line)
                        selected = condition[1] == platform
                    if kind == "if":
                        stack.append([active, selected])
                        active = active and selected
                    elif kind == "elseif":
                        parent, previous = stack[-1]
                        active = parent and not previous and selected
                        stack[-1][1] = previous or selected
                    elif kind == "else":
                        parent, previous = stack[-1]
                        active = parent and not previous
                        stack[-1][1] = True
                    else:
                        active = stack.pop()[0]
                    continue
                if not active:
                    continue
                if "class" in line or "extension" in line:
                    cls = re.search(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b|\bextension\s+(\w+)\s*\{", line)
                    if cls:
                        classname = cls[1] or cls[2]
                if "func" not in line or "test" not in line:
                    continue
                method = re.search(r"\bfunc\s+(test\w+)\s*\(", line)
                if method:
                    if not classname:
                        raise RuntimeError("Test without inventoried XCTest class: " + str(path))
                    identifier = classname + "/" + method[1]
                    if identifier in tests:
                        raise RuntimeError("Duplicate test identifier: " + identifier)
                    tests.add(identifier)
            if stack:
                raise RuntimeError("Unbalanced test conditionals: " + str(path))
    if not tests:
        raise RuntimeError("No expected tests inventoried for " + platform)
    return tests


RESULT_PREFIX = "Test Case '-["


def xctest_lines(handle):
    # The test host's runtime log records share the output with XCTest and can
    # land at any point inside a result line: in the "Test Case '-[" prefix, in
    # the identifier, before or after the outcome. A record that begins in the
    # middle of a line was spliced into other output, so remove it and rejoin
    # the line. Only complete, structured records ending in a newline go; an
    # unknown or unterminated interruption leaves the result unreadable, and
    # the inventory fails. XCTest can interrupt a record in turn, so a result
    # that begins inside one is kept.
    diagnostic = re.compile(r"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+[+-]\d{4} "
                            r"[\w.-]+\[\d+:\d+\] \[[^\]\n]+\] [^\n]*\n")
    parts = []
    for line in handle:
        # Only a second consecutive diagnostic can start in column zero.
        match = diagnostic.search(line, 0 if parts else 1) if "] [" in line else None
        while match:
            if match.start():
                parts.append(line[:match.start()])
            result = line.find(RESULT_PREFIX, match.start())
            if result < 0:
                break
            line = line[result:]
            match = diagnostic.search(line, 1)
        if match:
            continue
        if parts:
            line = "".join(parts) + line
            parts.clear()
        yield line
    if parts:
        yield "".join(parts)


def log_tests(path):
    tests = {}
    pattern = re.compile(r"Test Case '-\[(?:[\w]+\.)?(\w+) (test\w+)\]' (passed|failed|skipped)(?=\s|$|\d{4}-\d{2}-\d{2} )")
    with path.open(errors="replace") as handle:
        for line in xctest_lines(handle):
            # A second result can follow the first without even a space between them.
            if RESULT_PREFIX not in line:
                continue
            for fragment in line.split(RESULT_PREFIX)[1:]:
                match = pattern.match(RESULT_PREFIX + fragment)
                if not match:
                    continue
                identifier = match[1] + "/" + match[2]
                if identifier in tests:
                    raise RuntimeError("Repeated result (retries are not acceptance): " + identifier)
                tests[identifier] = match[3]
    return tests


def parse_ps_cpu(text):
    """Parse `ps -Aro pcpu=,comm=` output into (percent, process name) pairs."""
    rows = []
    for line in text.splitlines():
        fields = line.strip().split(None, 1)
        if len(fields) != 2:
            continue
        try:
            rows.append((float(fields[0]), fields[1].rsplit("/", 1)[-1]))
        except ValueError:
            continue
    return rows


class LoadSampler:
    """Records the host load average and busiest processes while a lane runs, so a slow
    runner's CPU consumers can be read from evidence instead of guessed."""
    def __init__(self, path, interval=15, read_ps=read_ps):
        self.path, self.interval, self.read_ps = path, interval, read_ps
        self.cpu_totals, self.loads = defaultdict(float), []
        self.stopped = threading.Event()
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.startup_log = None
        self.stalled = self.last_wait = None
        self.misses = 0

    def sample(self, handle):
        load = list(os.getloadavg())
        try:
            rows = parse_ps_cpu(self.read_ps())
        except (OSError, subprocess.SubprocessError):
            rows = []
        # Keep totals by process name, not every process on every poll.
        for percent, name in rows:
            self.cpu_totals[name] += percent
        self.loads.append(load[0])
        busiest = ", ".join("%s %.0f%%" % (name, percent) for percent, name in rows[:8])
        handle.write(datetime.now(timezone.utc).strftime("%H:%M:%S") + " load %.1f %.1f %.1f | " % tuple(load) + busiest + "\n")
        handle.flush()
        if self.startup_log:
            waiting = None if rows else pending_test_manager(self.startup_log)
            if not waiting or waiting != self.last_wait:
                self.misses = 0
            if waiting:
                self.misses += 1
            self.last_wait = waiting
            self.stalled = waiting if self.misses >= 3 else None

    def wait_for_exit(self, process, timeout):
        """Return an unchanged setup snapshot only if this live process should be interrupted early."""
        end = time.monotonic() + timeout
        while True:
            try:
                process.wait(timeout=max(0, min(self.interval, end - time.monotonic())))
                return None
            except subprocess.TimeoutExpired:
                if time.monotonic() >= end:
                    raise
                stalled = self.stalled
                if (stalled and pending_test_manager(self.startup_log) == stalled
                        and self.stalled == stalled and time.monotonic() < end and process.poll() is None):
                    return stalled

    def _run(self):
        with self.path.open("w") as handle:
            while True:
                self.sample(handle)
                if self.stopped.wait(self.interval):
                    return

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *exc):
        self.stopped.set()
        self.thread.join(timeout=30)

    def summary(self):
        count = len(self.loads)
        busiest = sorted(self.cpu_totals.items(), key=lambda item: -item[1])[:12]
        return {"log": str(self.path), "samples": count,
                "load_1m_max": round(max(self.loads), 1) if self.loads else None,
                "load_1m_mean": round(sum(self.loads) / len(self.loads), 1) if self.loads else None,
                "busiest_processes": [[name, round(total / count, 1)] for name, total in busiest]}


class Run:
    def __init__(self, root, output, metadata, timeout=1800):
        self.root, self.output, self.metadata = root, output, metadata
        self.timeout = timeout
        # When, in seconds since 1970, the last command must stop so that the job can still report.
        self.finish_by = None
        self.lanes = []
        self.complete = False
        self.measure_resources = False
        self.stalled_setup = None
        self.env = dict(os.environ)
        # A caller's opt-in real-server environment must never expand this runner's scope.
        for key in list(self.env):
            if key.startswith(("REMOTEFILES_REAL_", "TEST_RUNNER_REMOTEFILES_REAL_")):
                del self.env[key]
        self.env["REMOTEFILES_REAL_SERVER"] = "0"
        self.env["TEST_RUNNER_REMOTEFILES_REAL_SERVER"] = "0"
        # Exercise the opt-in operations once against this runner's disposable
        # fixture. These timings are a smoke check, not a network-latency claim.
        for key, value in {"REMOTEFILES_BENCHMARK": "1", "REMOTEFILES_BENCHMARK_RUNS": "1",
                           "REMOTEFILES_BENCHMARK_LABEL": "acceptance-loopback"}.items():
            self.env[key] = value
            self.env["TEST_RUNNER_" + key] = value

    def command(self, name, command, cwd=None, log=None, timeout=None):
        deadline = self.timeout if timeout is None else timeout
        exceeded = "Command exceeded " + str(deadline) + " seconds"
        if self.finish_by is not None and self.finish_by - time.time() < deadline:
            deadline = max(0, round(self.finish_by - time.time()))
            exceeded = "The job was running out of time, so this was stopped after " + str(deadline) + " seconds"
        path = log or self.output / (name + ".log")
        print("Starting " + name + ": " + shlex.join(map(str, command)), flush=True)
        started = time.monotonic()
        errors = []
        invocation = list(map(str, command))
        resources = self.output / (name + "-resources.log")
        if self.measure_resources and sys.platform == "darwin":
            invocation = ["/usr/bin/time", "-l", "-o", str(resources)] + invocation
        # Lanes wrapped by scripts/test-openssh.sh retain the fixture's complete server log.
        env = dict(self.env, REMOTEFILES_SSHD_LOG=str(self.output / (name + "-sshd.log")))
        sampler = LoadSampler(self.output / (name + "-load.log")) if self.measure_resources and sys.platform == "darwin" else None
        if sampler and self.finish_by is not None and name in SIMULATOR_LANES and "-xctestrun" in invocation:
            sampler.startup_log = path
        stalled = None
        interrupted = set()
        with path.open("w") as handle, (sampler or contextlib.nullcontext()):
            process = subprocess.Popen(invocation, cwd=cwd or self.root,
                                       env=env, stdout=handle, stderr=subprocess.STDOUT, start_new_session=True)
            try:
                if sampler and sampler.startup_log:
                    stalled = sampler.wait_for_exit(process, deadline)
                    if stalled:
                        errors.append("Three process listings failed while Xcode was waiting for the test manager")
                else:
                    process.wait(timeout=deadline)
            except subprocess.TimeoutExpired:
                errors.append(exceeded + "; its process group was interrupted")
            if errors:
                # Only this stage's process group is affected. Give the fixture's
                # EXIT/INT trap time to retire sshd and its generated keys/files.
                for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
                    try:
                        os.killpg(process.pid, sig)
                        if stalled:
                            interrupted.update((-sig, 128 + sig))
                    except (ProcessLookupError, PermissionError):  # macOS refuses a group that has just exited.
                        break
                    try:
                        process.wait(timeout=30 if sig == signal.SIGINT else 10)
                        break
                    except subprocess.TimeoutExpired:
                        continue
                process.wait()
            exit_code = process.returncode
        if stalled and exit_code in interrupted:
            self.stalled_setup = (path, stalled)
        lane = {"name": name, "command": list(map(str, command)), "exit_code": exit_code,
                "seconds": round(time.monotonic() - started, 3), "deadline_seconds": deadline, "log": str(path),
                "status": "passed" if exit_code == 0 and not errors else "failed", "errors": errors}
        if resources.exists():
            lane["resource_log"] = str(resources)
        if sampler is not None:
            lane["host_load"] = sampler.summary()
        self.lanes.append(lane)
        print(name + ": " + lane["status"] + " (log: " + str(path) + ")", flush=True)
        if sampler is not None:
            load = lane["host_load"]
            print(name + " host load: 1-minute max " + str(load["load_1m_max"]) + ", mean " + str(load["load_1m_mean"]) +
                  "; busiest: " + ", ".join("%s %s%%" % (n, p) for n, p in load["busiest_processes"][:8]), flush=True)
        self.save()
        return lane

    def report_setup_stall(self):
        # A launch or failure could have raced our interrupt. Only invite a retry after checking
        # results and source integrity, with the original, still unlaunched session intact.
        if not self.stalled_setup or len(self.lanes) != 1 or self.lanes[0].get("tests") != {}:
            return
        log, stalled = self.stalled_setup
        summary = self.output / (self.lanes[0]["name"] + "-xcresult-summary.json")
        try:
            if summary.stat().st_size == 0 and pending_test_manager(log, interrupted=True) == stalled:
                report_stopped_host()
        except OSError:
            pass  # Unknown evidence leaves this failure for a person.

    def tests(self, lane, expected, allowed_skips=None, xcresult=None):
        if allowed_skips is None:
            allowed_skips = {}
        try:
            results = log_tests(Path(lane["log"]))
            missing, extra = sorted(expected - results.keys()), sorted(results.keys() - expected)
            if missing:
                lane["errors"].append("Missing results: " + ", ".join(missing))
            if extra:
                lane["errors"].append("Unexpected results: " + ", ".join(extra))
            unexpected_skips = [key for key, value in results.items() if value == "skipped" and key not in allowed_skips]
            if unexpected_skips:
                lane["errors"].append("Unexpected skips: " + ", ".join(unexpected_skips))
            if any(value == "failed" for value in results.values()):
                lane["errors"].append("One or more XCTest methods failed")
            lane["allowed_skip_reasons"] = {name: allowed_skips[name] for name, result in results.items()
                                           if result == "skipped" and name in allowed_skips}
            lane["tests"] = results
            lane["expected_test_count"] = len(expected)
            lane["counts"] = dict(Counter(results.values()))
            suites = defaultdict(Counter)
            for key, value in results.items():
                suites[key.split("/")[0]][value] += 1
            lane["suites"] = {key: dict(value) for key, value in sorted(suites.items())}
            if xcresult:
                lane["xcresult"] = str(xcresult)
                summary_path = self.output / (lane["name"] + "-xcresult-summary.json")
                tests_path = self.output / (lane["name"] + "-xcresult-tests.json")
                for kind, path in [("summary", summary_path), ("tests", tests_path)]:
                    with path.open("w") as handle:
                        subprocess.run(["xcrun", "xcresulttool", "get", "test-results", kind, "--path", str(xcresult)],
                                       stdout=handle, stderr=subprocess.PIPE, check=True, timeout=180)
                summary = json.loads(summary_path.read_text())
                # A test timeout can kill its host before a completed-result log
                # line. Surface the primary xcresult failure, not just the missing
                # method or a downstream assertion logged during cancellation.
                for failure in summary.get("testFailures", []):
                    lane["errors"].append("XCTest " + failure["testIdentifierString"] + ": " + failure["failureText"])
                actual = (summary["passedTests"], summary["failedTests"], summary["skippedTests"])
                counted = tuple(lane["counts"].get(key, 0) for key in ("passed", "failed", "skipped"))
                if actual != counted or summary["expectedFailures"]:
                    lane["errors"].append("xcresult/log count mismatch or expected failure: " + str(actual))
        except Exception as error:
            lane["errors"].append(str(error))
        if lane["errors"]:
            lane["status"] = "failed"
        counts = lane.get("counts", {})
        print(lane["name"] + ": " + lane["status"] + " " + str(counts), flush=True)
        for identifier, outcome in lane.get("tests", {}).items():
            if outcome == "failed":
                print("FAILED: " + identifier, flush=True)
        for error in lane["errors"]:
            print("ERROR: " + error, flush=True)
        if lane["status"] == "failed":
            # Make the first actionable assertions visible while later lanes run.
            log = Path(lane["log"])
            if log.exists():
                with log.open(errors="replace") as handle:
                    for line in islice((line for line in handle if ": error:" in line), 20):
                        print(line.rstrip("\n"), flush=True)
        self.save()

    def save(self):
        report = {"schema_version": 1, "source": self.metadata, "lanes": self.lanes,
                  "status": ("failed" if any(lane["status"] == "failed" for lane in self.lanes) else
                             "passed" if self.complete else "running")}
        write_json(self.output / "summary.json", report)
        lines = ["# RemoteFiles automated validation", "", "Requested lanes: " + ", ".join(self.metadata.get("requested_lanes", LANES)), "", "Result: **" + report["status"] + "**", "",
                 "Source: `" + self.metadata["commit"] + "` (" + self.metadata["mode"] + ")",
                 "Source manifest SHA-256: `" + self.metadata["source_tree_sha256"] + "`", "",
                 "| Lane | Result | Passed | Failed | Skipped |", "|---|---|---:|---:|---:|"]
        for lane in self.lanes:
            counts = lane.get("counts", {})
            lines.append("| " + lane["name"] + " | " + lane["status"] + " | " + " | ".join(str(counts.get(k, "—")) for k in ("passed", "failed", "skipped")) + " |")
        if self.metadata.get("phases"):
            lines += ["", "## Runner phases", "", "| Phase | Result | Seconds |", "|---|---|---:|"]
            for phase in self.metadata["phases"]:
                lines.append("| " + phase["name"] + " | " + phase["status"] + " | " + str(phase.get("seconds", "running")) + " |")
        for lane in self.lanes:
            if lane.get("suites"):
                lines += ["", "## " + lane["name"], "", "| Suite | Passed | Failed | Skipped |", "|---|---:|---:|---:|"]
                for name, counts in lane["suites"].items():
                    lines.append("| " + name + " | " + " | ".join(str(counts.get(k, 0)) for k in ("passed", "failed", "skipped")) + " |")
            lines += ["", "Log: `" + lane["log"] + "`"]
            lines += ["- " + error for error in lane["errors"]]
        (self.output / "SUMMARY.md").write_text("\n".join(lines) + "\n")


@contextlib.contextmanager
def reserve_simulator(udid, directory):
    """Coordinate acceptance runs across checkouts. Closing the file releases the lock, even on process death."""
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (directory / udid).open("a") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError(f"Another acceptance run is using simulator {udid}") from None
        yield


def execute_lanes(run, lanes, packages, scratch, derived, simulator=None, boot_simulator=False, compilation_cache=None, execution_deadlines=EXECUTION_DEADLINE_SECONDS,
                  shard=None, products=None, build_products=None):
    root, output = run.root, run.output
    base = ["xcodebuild", "-jobs", "2", "-project", "RemoteFiles.xcodeproj", "-scheme", "RemoteFiles",
            "-clonedSourcePackagesDirPath", packages, "-onlyUsePackageVersionsFromResolvedFile", "-derivedDataPath", derived] + ci_build_settings(compilation_cache)
    if "macos-openssh" in lanes:
        mac = run.command("macos-openssh", ["scripts/test-openssh.sh", "swift", "test", "-j", "2", "--scratch-path", scratch, "--force-resolved-versions"])
        run.tests(mac, expected_tests(root, "macOS", ["Tests/RemoteFilesCoreTests"]))
    for lane, (directories, scheme, selection) in SIMULATOR_LANES.items():
        if lane not in lanes:
            continue
        expected = expected_tests(root, "iOS", directories)
        # VoiceOver journeys use only local fixtures: no server wrapper, and no method may skip.
        wrapper = [] if lane == "voiceover" else ["scripts/test-openssh.sh"]
        ordinary_skips = {} if lane == "voiceover" else {
            **SIMULATOR_ALLOWED_SKIPS,
            **dict.fromkeys((name for name in expected if name.startswith("RealServerUITests/")), "Requires an opt-in real server."),
        }
        if shard:
            expected, execution_selection = shard_selection(lane, selection[0].split(":")[1], expected, *shard)
        else:
            execution_selection = selection
        sim_result = output / (lane + ".xcresult")
        simulator_base = list(base)
        simulator_base[simulator_base.index("-scheme") + 1] = scheme
        if products:
            # Another job built these from the same source; see test_configuration.
            if boot_simulator:
                boot_selected_simulator(run, simulator)
            simulator_base = ["xcodebuild", "-xctestrun", test_configuration(products, scheme, run.metadata)]
        else:
            # Compilation must not consume the journeys' execution deadline.
            # CI keeps the disposable device shut down until these products exist.
            build = run.command(lane + "-build", simulator_base + ["-configuration", "Debug",
                "-destination", "generic/platform=iOS Simulator",
                # A generic destination ignores ONLY_ACTIVE_ARCH and would compile everything again for Intel.
                "ARCHS=" + platform.machine(), "CODE_SIGNING_ALLOWED=YES", "CODE_SIGN_IDENTITY=-"] + selection + ["build-for-testing"])
            if build["status"] != "passed":
                continue  # Never execute stale cached binaries after a failed build.
            if build_products:
                continue
            if boot_simulator:
                boot_selected_simulator(run, simulator)
        # A test configuration is already built and signed, and xcodebuild rejects build settings beside one.
        settings = [] if products else ["-configuration", "Debug"]
        signing = [] if products else ["CODE_SIGNING_ALLOWED=YES", "CODE_SIGN_IDENTITY=-"]
        sim = run.command(lane, wrapper + simulator_base + settings + ["-destination", "platform=iOS Simulator,id=" + simulator,
            "-resultBundlePath", sim_result, "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never",
            "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "180", "-maximum-test-execution-time-allowance", "360"]
            + signing + execution_selection + ["test-without-building"],
            timeout=min(SHARD_EXECUTION_SECONDS, execution_deadlines[lane]) if shard and lane in execution_deadlines else execution_deadlines.get(lane))
        run.tests(sim, expected, ordinary_skips, sim_result)
    if "release-device-compile" in lanes:
        run.command("release-device-compile", base + ["-configuration", "Release", "-destination", "generic/platform=iOS", "CODE_SIGNING_ALLOWED=NO", "build"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--simulator", help="Available iOS 27 simulator UDID; required for Simulator/VoiceOver lanes")
    parser.add_argument("--lane", choices=LANES, action="append",
                        help="Run only this lane (repeatable); default is every lane")
    parser.add_argument("--output", required=True, type=Path, help="Fresh evidence directory outside the repository")
    parser.add_argument("--use-checkout", action="store_true", help="Validate a dedicated clean checkout directly (CI), with source hashes checked before/after")
    parser.add_argument("--boot-simulator", action="store_true", help="Boot the selected disposable device after building; requires a single core, UI or VoiceOver lane")
    parser.add_argument("--ci-compilation-cache", type=Path, help="Enable CI compiler caching at this external CAS directory, disable indexing, and record resource usage")
    parser.add_argument("--shard", type=parse_shard, metavar="SHARD/COUNT", help="Run one disjoint part of a single core or UI lane, such as 1/3")
    parser.add_argument("--build-products", type=Path, metavar="ARCHIVE", help="Only build the selected Simulator lanes, and archive what --products needs to test them")
    parser.add_argument("--products", type=Path, metavar="DIR", help="Test an unpacked --build-products archive of this exact source instead of building")
    parser.add_argument("--allow-dirty", action="store_true", help="Capture current files with exact manifest/patch hashes")
    parser.add_argument("--source-packages", type=Path, help="Optional reusable Xcode locked-dependency checkout directory")
    parser.add_argument("--swift-scratch", type=Path, help="Optional reusable Swift build directory")
    parser.add_argument("--derived-data", type=Path, help="Optional reusable Xcode DerivedData directory")
    parser.add_argument("--port", type=int, default=22222, help="Disposable loopback sshd port (default 22222)")
    parser.add_argument("--timeout-minutes", type=int, help="Deadline for every command, including build/test startup (default 30, 45 for VoiceOver, and 80 for the UI lane's test execution)")
    parser.add_argument("--finish-by", type=int, metavar="EPOCH", help="Stop any command still running at this time, in seconds since 1970, so that a CI job can report before its own limit")
    args = parser.parse_args()
    lanes = tuple(dict.fromkeys(args.lane or LANES))
    if args.boot_simulator and not (len(lanes) == 1 and lanes[0] in SIMULATOR_LANES):
        parser.error("--boot-simulator requires exactly one of --lane " + ", ".join(SIMULATOR_LANES))
    if args.shard and not (len(lanes) == 1 and lanes[0] in SHARD_UNITS):
        parser.error("--shard requires exactly one of --lane " + ", ".join(SHARD_UNITS))
    if args.build_products and args.products:
        parser.error("Choose --build-products or --products, not both")
    if (args.build_products or args.products) and not all(lane in SIMULATOR_LANES for lane in lanes):
        parser.error("--build-products and --products apply only to --lane " + ", ".join(SIMULATOR_LANES))
    needs_simulator = not args.build_products and any(lane in SIMULATOR_LANES for lane in lanes)
    if needs_simulator and not args.simulator:
        parser.error("--simulator is required for the selected lanes")
    repo = Path(__file__).resolve().parents[1]
    output = args.output.expanduser().resolve()
    if output.is_relative_to(repo) or output.exists():
        parser.error("--output must be a fresh directory outside the repository")
    if not 1024 <= args.port <= 65535:
        parser.error("--port must be between 1024 and 65535")
    if args.timeout_minutes is not None and args.timeout_minutes < 1:
        parser.error("--timeout-minutes must be positive")
    output.mkdir(parents=True)
    run = None
    phases = []
    try:
        root, metadata = timed(phases, "source-preparation", lambda: snapshot(repo, output, args.allow_dirty, args.use_checkout))
        metadata["phases"] = phases
        metadata["started_utc"] = datetime.now(timezone.utc).isoformat()
        metadata["xcode"] = timed(phases, "xcode-version", lambda: capture(["xcodebuild", "-version"]))
        metadata["swift"] = timed(phases, "swift-version", lambda: capture(["swift", "--version"]))
        metadata["requested_lanes"] = [lane + (" (shard %d of %d)" % args.shard if args.shard else "") +
                                       (" (build only)" if args.build_products else "") for lane in lanes]
        if needs_simulator:
            inventory = timed(phases, "simulator-inventory", lambda: json.loads(capture(["xcrun", "simctl", "list", "devices", "available", "-j"])))
            runtimes = timed(phases, "simulator-runtimes", lambda: json.loads(capture(["xcrun", "simctl", "list", "runtimes", "-j"])))
            device = [(runtime, device) for runtime, devices in inventory["devices"].items() for device in devices if device["udid"] == args.simulator]
            if len(device) != 1 or not device[0][0].startswith("com.apple.CoreSimulator.SimRuntime.iOS-27"):
                raise RuntimeError("Selected UDID is not an available iOS 27 simulator")
            metadata["simulator_runtime"], metadata["simulator"] = device[0]
            write_json(output / "simulator-inventory.json", inventory)
            write_json(output / "simulator-runtimes.json", runtimes)
        run = Run(root, output, metadata, timeout=(args.timeout_minutes or DEFAULT_COMMAND_MINUTES) * 60)
        run.env["REMOTEFILES_TEST_PORT"] = str(args.port)
        run.finish_by = args.finish_by
        run.measure_resources = args.ci_compilation_cache is not None
        compilation_cache = args.ci_compilation_cache.expanduser().resolve() if args.ci_compilation_cache else None
        if compilation_cache and compilation_cache.is_relative_to(root):
            raise RuntimeError("Compilation cache must be outside captured source")
        if run.measure_resources and sys.platform == "darwin":
            metadata["host_hardware"] = timed(phases, "host-hardware", lambda: capture(["sysctl", "-n", "hw.logicalcpu", "hw.memsize"]))
        packages = (args.source_packages or output / "SourcePackages").expanduser().resolve()
        scratch = (args.swift_scratch or output / "SwiftBuild").expanduser().resolve()
        derived = (args.derived_data or output / "DerivedData").expanduser().resolve()
        reservation = (reserve_simulator(device[0][1]["udid"], Path.home() / "Library/Caches/RemoteFilesAcceptance/simulators")
                       if needs_simulator else contextlib.nullcontext())
        with reservation:
            execute_lanes(run, lanes, packages, scratch, derived, args.simulator, args.boot_simulator, compilation_cache,
                          {} if args.timeout_minutes else EXECUTION_DEADLINE_SECONDS, shard=args.shard,
                          products=args.products and args.products.expanduser().resolve(), build_products=args.build_products)
        if args.build_products and all(lane["status"] == "passed" for lane in run.lanes):
            timed(phases, "pack-products", lambda: pack_products(derived, args.build_products, metadata))
        frozen_manifest = json.loads((output / "source-manifest.json").read_text())
        verified_files = source_files(root) if args.use_checkout else [entry["path"] for entry in frozen_manifest]
        if manifest(root, verified_files) != frozen_manifest:
            raise RuntimeError("A build command changed captured source or lockfiles")
        if args.use_checkout and (capture(["git", "rev-parse", "HEAD"], repo) != metadata["commit"] or
                                  capture(["git", "status", "--porcelain=v1", "--untracked-files=all"], repo)):
            raise RuntimeError("A build command changed the dedicated checkout's Git state")
        metadata["finished_utc"] = datetime.now(timezone.utc).isoformat()
        run.complete = True
        run.save()
        print("Evidence: " + str(output / "SUMMARY.md"), flush=True)
        run.report_setup_stall()
        return 0 if all(lane["status"] == "passed" for lane in run.lanes) else 1
    except Exception as error:
        (output / "BLOCKER.txt").write_text(str(error) + "\n")
        if run:
            run.lanes.append({"name": "runner", "status": "failed", "exit_code": 1, "log": str(output / "BLOCKER.txt"), "errors": [str(error)]})
            run.save()
        print("Acceptance blocked: " + str(error), file=sys.stderr)
        return 1
    finally:
        write_json(output / "phase-timings.json", phases)


if __name__ == "__main__":
    sys.exit(main())
