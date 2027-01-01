#!/usr/bin/env python3
"""Acceptance environment and skip-policy regressions; no builds or server needed."""
import importlib.util
import contextlib
import errno
import inspect
import io
import json
import os
import re
import signal
import subprocess
import sys
from pathlib import Path
import platform
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

import ci_gate

spec = importlib.util.spec_from_file_location("acceptance", Path(__file__).with_name("test-acceptance.py"))
acceptance = importlib.util.module_from_spec(spec)
spec.loader.exec_module(acceptance)


class FakeRun:
    """Records what execute_lanes would run."""
    root = Path(__file__).resolve().parents[1]
    output = Path("/tmp/unused-evidence")
    metadata = {"commit": "c0ffee", "source_tree_sha256": "abc", "branch": "ignored"}

    def __init__(self, status):
        self.status = status
        self.events, self.commands, self.deadlines, self.inventories, self.skips = [], {}, {}, [], []

    def command(self, name, command, timeout=None):
        self.events.append(name)
        self.commands[name], self.deadlines[name] = command, timeout
        return {"name": name, "log": "unused", "status": self.status}

    def tests(self, lane, expected, allowed_skips=(), xcresult=None):
        self.inventories.append(expected)
        self.skips.append(allowed_skips)


def run_lanes(lanes, status="passed", **options):
    run = FakeRun(status)
    with patch.object(acceptance, "boot_selected_simulator", side_effect=lambda *args: run.events.append("boot")):
        acceptance.execute_lanes(run, lanes, Path("packages"), Path("scratch"), Path("derived"), "simulator-id", **options)
    return run


def option(command, name):
    return command[command.index(name) + 1]


class AcceptanceRunnerTests(unittest.TestCase):
    def test_benchmark_runs_once_on_host_and_simulator_and_real_server_is_disabled(self):
        inherited = {"REMOTEFILES_REAL_HOST": "must-not-connect", "TEST_RUNNER_REMOTEFILES_REAL_KEY": "unused",
                     "REMOTEFILES_BENCHMARK_RUNS": "100"}
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, inherited):
            run = acceptance.Run(Path(directory), Path(directory), {})
        for prefix in ("", "TEST_RUNNER_"):
            self.assertEqual(run.env[prefix + "REMOTEFILES_REAL_SERVER"], "0")
            self.assertEqual(run.env[prefix + "REMOTEFILES_BENCHMARK"], "1")
            self.assertEqual(run.env[prefix + "REMOTEFILES_BENCHMARK_RUNS"], "1")
            self.assertEqual(run.env[prefix + "REMOTEFILES_BENCHMARK_LABEL"], "acceptance-loopback")
        self.assertNotIn("REMOTEFILES_REAL_HOST", run.env)
        self.assertNotIn("TEST_RUNNER_REMOTEFILES_REAL_KEY", run.env)

    def check_skipped_result(self, identifier, allowed_skips, expected_status):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "test.log"
            cls, method = identifier.split("/")
            log.write_text(f"Test Case '-[{cls} {method}]' skipped (0.001 seconds).\n")
            run = acceptance.Run(root, root, {"commit": "fixture", "mode": "test", "source_tree_sha256": "fixture"})
            lane = {"name": "fixture", "status": "passed", "errors": [], "log": str(log)}
            run.lanes.append(lane)
            with contextlib.redirect_stdout(io.StringIO()) as console:
                run.tests(lane, {identifier}, allowed_skips)
            if expected_status == "failed":
                self.assertIn("ERROR: Unexpected skips:", console.getvalue())
            self.assertEqual(lane["status"], expected_status, lane["errors"])
            self.assertEqual(lane["counts"], {"skipped": 1})

            if expected_status == "passed":
                self.assertTrue(lane["allowed_skip_reasons"][identifier].strip())

    def test_acceptance_runs_exclusively_reserve_the_selected_simulator(self):
        with tempfile.TemporaryDirectory() as directory:
            locks = Path(directory)
            with acceptance.reserve_simulator("one", locks), acceptance.reserve_simulator("two", locks):
                with self.assertRaisesRegex(RuntimeError, "using simulator one"):
                    with acceptance.reserve_simulator("one", locks):
                        self.fail("Two runs acquired the same simulator")
            with acceptance.reserve_simulator("one", locks):
                pass

    def test_inventory_handles_modifiers_extensions_and_inactive_declarations(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Example.swift").write_text("""final class First: XCTestCase {
    @MainActor func  testBoth() {}
}
#if os(iOS)
extension First {
    func testPhone() {}
}
#else
class Second: XCTestCase { func testMac() {} }
#endif
""")
            self.assertEqual(acceptance.expected_tests(root, "iOS", ["."]), {"First/testBoth", "First/testPhone"})
            self.assertEqual(acceptance.expected_tests(root, "macOS", ["."]), {"First/testBoth", "Second/testMac"})

    def test_inventory_still_rejects_unknown_conditionals_and_duplicates(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            first = "class Example: XCTestCase { func testOne() {} }\n"
            for extra, message in [("  #if DEBUG\n#endif", "Unrecognized test conditional"),
                                   ("extension Example { func testOne() {} }", "Duplicate test identifier")]:
                with self.subTest(extra=extra), self.assertRaisesRegex(RuntimeError, message):
                    (root / "Example.swift").write_text(first + extra)
                    acceptance.expected_tests(root, "iOS", ["."])

    def test_every_simulator_skip_has_a_reason_and_an_inventoried_method(self):
        root = Path(__file__).resolve().parents[1]
        expected = acceptance.expected_tests(root, "iOS", ["Tests/RemoteFilesCoreTests", "Tests/RemoteFilesUITests"])
        for name, reason in acceptance.SIMULATOR_ALLOWED_SKIPS.items():
            with self.subTest(name=name):
                self.assertIn(name, expected)
                self.assertTrue(reason.strip())

    def test_simulator_data_protection_skip_is_reported_and_allowed(self):
        self.check_skipped_result("IdentityTests/testTrustStoreWritesUseCompleteFileProtection",
                                  acceptance.SIMULATOR_ALLOWED_SKIPS, "passed")

    def test_keychain_skip_still_fails_simulator_acceptance(self):
        self.check_skipped_result("IdentityTests/testDeviceKeychainPersistenceAndAccessibility",
                                  acceptance.SIMULATOR_ALLOWED_SKIPS, "failed")

    def test_benchmark_skip_still_fails_host_acceptance(self):
        self.check_skipped_result("LatencyBenchmarkTests/testRoundTripSensitiveOperations", {}, "failed")


class HostLoadSamplerTests(unittest.TestCase):
    def test_ps_rows_are_parsed_and_summarized_by_average_process_share(self):
        rows = acceptance.parse_ps_cpu(" 95.0 /usr/libexec/backboardd\n 40.5 RemoteFiles\nbad line\n 12.0 /a/b/testmanagerd\n")
        self.assertEqual(rows, [(95.0, "backboardd"), (40.5, "RemoteFiles"), (12.0, "testmanagerd")])
        samples = iter(["95 /backboardd\n40.5 RemoteFiles\n12.0 /testmanagerd\n",
                        "2 /backboardd\n3 /backboardd\n30 /SimRenderServer\n"])
        sampler = acceptance.LoadSampler(Path("unused"), read_ps=lambda: next(samples))
        self.assertEqual(sampler.summary()["busiest_processes"], [])
        sampler.sample(io.StringIO())
        sampler.sample(io.StringIO())
        summary = sampler.summary()["busiest_processes"]
        self.assertEqual(summary[0], ["backboardd", 50.0])
        self.assertEqual([name for name, _ in summary], ["backboardd", "RemoteFiles", "SimRenderServer", "testmanagerd"])

    def test_sampler_records_load_while_running_and_survives_ps_failures(self):
        calls, sampled = [], threading.Event()
        def read_ps():
            calls.append(1)
            if len(calls) == 3:
                sampled.set()
            if len(calls) == 2:
                raise OSError("ps unavailable")
            return " 80.0 /System/SimRenderServer\n"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "lane-load.log"
            with acceptance.LoadSampler(path, interval=0.01, read_ps=read_ps) as sampler:
                self.assertTrue(sampled.wait(timeout=5), "sampler stopped after a failed ps")
            summary = sampler.summary()
            self.assertGreaterEqual(summary["samples"], 3)
            count = summary["samples"]
            self.assertEqual(summary["busiest_processes"], [["SimRenderServer", round(80 * (count - 1) / count, 1)]])
            self.assertIsNotNone(summary["load_1m_max"])
            self.assertIn("load ", path.read_text())
            self.assertIn("SimRenderServer 80%", path.read_text())


class SimulatorSettleTests(unittest.TestCase):
    def test_waits_until_load_falls_below_threshold(self):
        loads = iter([520.0, 300.0, 110.0, 90.0])
        sleeps = []
        result = acceptance.settle_after_boot(threshold=120, limit=480, interval=15,
                                              load=lambda: (next(loads), 0, 0), sleep=sleeps.append, clock=lambda: sum(sleeps))
        self.assertTrue(result["settled"])
        self.assertEqual(result["waited_seconds"], 30)
        self.assertEqual(sleeps, [15, 15])
        self.assertEqual(result["samples"], [[0, 520.0], [15, 300.0], [30, 110.0]])

    def test_gives_up_at_the_limit_without_failing(self):
        sleeps = []
        result = acceptance.settle_after_boot(threshold=120, limit=45, interval=15,
                                              load=lambda: (400.0, 0, 0), sleep=sleeps.append, clock=lambda: sum(sleeps))
        self.assertFalse(result["settled"])
        self.assertEqual(result["waited_seconds"], 45)
        self.assertEqual(len(sleeps), 3)

    def test_the_limit_is_real_time_when_every_pause_overruns(self):
        sleeps = []
        result = acceptance.settle_after_boot(threshold=120, limit=45, interval=15,
                                              load=lambda: (400.0, 0, 0), sleep=sleeps.append, clock=lambda: 2 * sum(sleeps))
        self.assertEqual(result["waited_seconds"], 60)
        self.assertEqual(len(sleeps), 2)

    def test_both_boot_commands_are_bounded(self):
        with tempfile.TemporaryDirectory() as directory:
            run = acceptance.Run(Path(directory), Path(directory), {"phases": []})
            with patch.object(acceptance.subprocess, "run") as command:
                acceptance.boot_selected_simulator(run, "UDID")
            self.assertEqual([(call.args[0][2], call.kwargs["timeout"]) for call in command.call_args_list],
                             [("boot", acceptance.BOOT_COMMAND_SECONDS), ("bootstatus", acceptance.BOOT_STATUS_SECONDS)])

    def test_settle_runs_only_for_measured_ci_boots(self):
        with tempfile.TemporaryDirectory() as directory:
            run = acceptance.Run(Path(directory), Path(directory), {"phases": []})
            calls = []
            with patch.object(acceptance.subprocess, "run"), \
                 patch.object(acceptance, "settle_after_boot", side_effect=lambda: calls.append(1) or {"settled": True}):
                acceptance.boot_selected_simulator(run, "UDID")
                self.assertEqual(calls, [])
                run.measure_resources = True
                acceptance.boot_selected_simulator(run, "UDID")
            self.assertEqual(calls, [1])
            self.assertEqual(run.metadata["simulator_settle"], {"settled": True})
            self.assertEqual([phase["name"] for phase in run.metadata["phases"]],
                             ["simulator-boot", "simulator-boot", "simulator-settle"])

    def test_tests_start_only_on_a_host_that_settled_or_still_responds(self):
        for settled, responds, phase in ((True, None, "simulator-settle"), (False, True, "host-check"), (False, False, "host-check")):
            with self.subTest(settled=settled, responds=responds), tempfile.TemporaryDirectory() as directory:
                run = acceptance.Run(Path(directory), Path(directory), {"phases": []})
                run.measure_resources = True
                with patch.object(acceptance.subprocess, "run"), \
                     patch.object(acceptance, "settle_after_boot", return_value={"settled": settled}), \
                     patch.object(acceptance, "host_responds", return_value=responds):
                    stopped = self.assertRaisesRegex(RuntimeError, "stopped answering") if responds is False else contextlib.nullcontext()
                    with stopped, contextlib.redirect_stdout(io.StringIO()):  # GitHub would read the annotation it prints.
                        acceptance.boot_selected_simulator(run, "UDID")
                last = run.metadata["phases"][-1]
                self.assertEqual((last["name"], last["status"]), (phase, "failed" if responds is False else "passed"))

    def test_a_host_responds_if_it_lists_its_processes_twice_in_a_row(self):
        slow, listed = subprocess.TimeoutExpired("ps", 10), "1.0 launchd\n"
        for answers, responds, waits in (([listed, listed], True, 1), ([slow, listed, listed], True, 2),
                                         ([slow, OSError("fork"), ""], False, 2), ([slow, listed, slow, slow], False, 3),
                                         ([slow, slow, listed, listed], True, 3)):
            with self.subTest(answers=answers):
                sleeps, remaining = [], iter(answers)
                def read():
                    answer = next(remaining)
                    if isinstance(answer, Exception):
                        raise answer
                    return answer
                self.assertEqual(acceptance.host_responds(read=read, sleep=sleeps.append), responds)
                self.assertEqual(sleeps, [15] * waits)


class XCTestSetupTests(unittest.TestCase):
    HEADER = ("Command line invocation:\n    xcodebuild -xctestrun test.xctestrun test-without-building\n\n"
              "Writing result bundle at path:\n\t/private/tmp/simulator-ui.xcresult\n\n")
    LOOKUP = ("19:20:06.600 xcodebuild[2529:12420] Setting up test runner session\n"
              "19:20:06.869 xcodebuild[2529:15717] Calling -[SimDevice getenv:error:] for TESTMANAGERD_SIM_SOCK\n")

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.log = self.root / "simulator-ui.log"
        self.log.write_text(self.HEADER)
        self.bundle = self.log.with_suffix(".xcresult")
        self.session = self.bundle / "Staging/1_Test/Diagnostics/UITests/Runner/Session-Runner.log"
        self.session.parent.mkdir(parents=True)
        self.session.write_text(self.LOOKUP)
        self.output = self.session.with_name("StandardOutputAndStandardError.txt")
        self.output.touch()
        self.sampler = acceptance.LoadSampler(self.root / "load.log", read_ps=lambda: "")
        self.sampler.startup_log = self.log

    def sample(self, count=1):
        for _ in range(count):
            self.sampler.sample(io.StringIO())
        return self.sampler.stalled

    def test_only_three_consecutive_misses_at_the_same_lookup_stop_setup(self):
        self.assertIsNone(self.sample(2))
        with patch.object(self.sampler, "read_ps", return_value="5.0 launchd\n"):
            self.assertIsNone(self.sample())
        self.assertIsNone(self.sample(2))
        self.session.write_text(self.LOOKUP.replace("2529", "2530"))
        self.assertIsNone(self.sample(2))
        with patch.object(self.sampler, "read_ps", side_effect=subprocess.TimeoutExpired("ps", 10)):
            self.assertIsNotNone(self.sample())
        with patch.object(self.sampler, "read_ps", return_value="5.0 launchd\n"):
            self.assertIsNone(self.sample())

    def test_no_interrupt_without_positive_prelaunch_evidence(self):
        for extra in ("Test Case '-[Example testSlow]' started.", "file: error: assertion", "Running tests...", "partial"):
            with self.subTest(extra=extra):
                self.log.write_text(self.HEADER + extra)
                self.assertIsNone(self.sample(4))
        self.log.write_text(self.HEADER)
        for session in ("", self.LOOKUP + "Connected socket", self.LOOKUP * 2, "Launch session started.\n" + self.LOOKUP,
                        "x" * 65536 + self.LOOKUP, self.LOOKUP.rstrip()):
            self.session.write_text(session)
            self.assertIsNone(self.sample(4))
        self.session.write_text(self.LOOKUP)
        self.output.write_text("test host output")
        self.assertIsNone(self.sample(4))
        self.output.write_text("")
        extra = self.session.with_name("Session-Other.log")
        extra.touch()
        self.assertIsNone(self.sample(4))
        extra.unlink()
        (self.bundle / "Info.plist").touch()
        self.assertIsNone(self.sample(4))
        (self.bundle / "Info.plist").unlink()
        self.output.unlink()
        self.assertIsNone(self.sample(4))

    def test_process_exit_and_new_output_win_over_a_stale_sample(self):
        self.assertIsNotNone(self.sample(3))
        for change in ("exit", "replacement session", "test started", "host recovered"):
            with self.subTest(change=change), patch.object(subprocess, "Popen") as popen:
                process = popen.return_value
                process.wait.side_effect = [subprocess.TimeoutExpired("xcodebuild", 15), 0]
                process.poll.return_value = 0 if change == "exit" else None
                self.log.write_text(self.HEADER)
                self.session.write_text(self.LOOKUP)
                if change == "replacement session":
                    self.session.write_text(self.LOOKUP.replace("2529", "2531"))
                if change == "test started":
                    self.log.write_text(self.HEADER + "Test Suite 'All tests' started")
                if change == "host recovered":
                    with patch.object(self.sampler, "read_ps", return_value="5.0 launchd\n"):
                        self.sample()
                self.assertIsNone(self.sampler.wait_for_exit(process, 60))

    def test_short_waits_do_not_extend_the_command_deadline(self):
        with patch.object(subprocess, "Popen") as popen, \
             patch.object(acceptance.time, "monotonic", side_effect=[0, 0, 15, 15, 22]):
            process = popen.return_value
            process.wait.side_effect = subprocess.TimeoutExpired("xcodebuild", 15)
            with self.assertRaises(subprocess.TimeoutExpired):
                self.sampler.wait_for_exit(process, 22)
            self.assertEqual([call.kwargs["timeout"] for call in process.wait.call_args_list], [15, 7])

    def test_interrupt_fails_the_lane_and_only_unchanged_setup_can_request_a_retry(self):
        run = acceptance.Run(self.root, self.root, {"commit": "fixture", "mode": "test", "source_tree_sha256": "fixture"})
        run.measure_resources = True
        run.finish_by = time.time() + 3600
        self.sampler.startup_log = None  # Run.command must enable monitoring itself.

        def start(*args, **kwargs):
            self.log.write_text(self.HEADER)
            self.assertIsNotNone(self.sample(3))
            return process

        with patch.object(acceptance.sys, "platform", "darwin"), patch.object(acceptance, "LoadSampler", return_value=self.sampler), \
             patch.object(self.sampler.thread, "start"), patch.object(self.sampler.thread, "join"), \
             patch.object(acceptance.subprocess, "Popen") as popen, patch.object(acceptance.os, "killpg") as kill, \
             contextlib.redirect_stdout(io.StringIO()) as console:
            process = popen.return_value
            process.wait.side_effect = [subprocess.TimeoutExpired("xcodebuild", 15), -signal.SIGINT, -signal.SIGINT]
            process.poll.return_value = None
            process.returncode = -signal.SIGINT
            popen.side_effect = start
            lane = run.command("simulator-ui", ["xcodebuild", "-xctestrun", "test.xctestrun", "test-without-building"])
            kill.assert_called_once_with(process.pid, signal.SIGINT)
            self.assertEqual(lane["status"], "failed")
            self.assertIn("test manager", lane["errors"][0])
            self.log.write_text(self.HEADER + "** BUILD INTERRUPTED **\nTerminated: 15\n"
                                "tail: /private/tmp/remotefiles-openssh.1sDUTh/sshd.log: No such file or directory\n"
                                "time: command terminated abnormally\n")
            with patch.object(acceptance.subprocess, "run", side_effect=subprocess.TimeoutExpired("xcresulttool", 180)):
                run.tests(lane, {"Example/testOne"}, xcresult=self.bundle)
            self.assertEqual(lane["tests"], {})
            self.assertIn("Missing results", lane["errors"][1])
            self.assertNotIn("::error title=", console.getvalue())
            run.report_setup_stall()
            self.assertIn("::error title=Runner stopped answering::", console.getvalue())
        with contextlib.redirect_stdout(io.StringIO()) as console:
            lane["tests"] = {"Example/testOne": "failed"}
            run.report_setup_stall()
            lane["tests"] = {}
            self.session.write_text(self.LOOKUP.replace("2529", "2531"))
            run.report_setup_stall()
            self.session.write_text(self.LOOKUP)
            summary = self.root / "simulator-ui-xcresult-summary.json"
            summary.write_text("partial")
            run.report_setup_stall()
            summary.write_text("")
            self.output.write_text("a test started during shutdown")
            run.report_setup_stall()
            self.output.write_text("")
            self.log.write_text(self.HEADER + "** BUILD INTERRUPTED **\nfile: error: assertion\n")
            run.report_setup_stall()
            self.assertEqual(console.getvalue(), "")


class LogResultTests(unittest.TestCase):
    def test_streamed_log_handles_adjacent_results_and_a_splice_at_eof(self):
        diagnostic = "2026-10-21 01:23:18.442121+0000 TestHost[1:2] [player] diagnostic\n"
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "test.log"
            log.write_text("Test Case '-[Suite testFirst]' passed"
                           "Test Case '-[Suite testSecond]' skipped (0 s).\n"
                           f"Test Ca{diagnostic}se '-[Suite testLast]' failed{diagnostic}")
            with patch.object(Path, "read_text", side_effect=AssertionError("read the entire log")):
                self.assertEqual(acceptance.log_tests(log), {"Suite/testFirst": "passed", "Suite/testSecond": "skipped",
                                                           "Suite/testLast": "failed"})

    def test_failed_lane_prints_only_the_first_twenty_assertions(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "test.log"
            log.write_text("".join(f"file: error: message {n}\n" for n in range(25)))
            run = acceptance.Run(root, root, {"commit": "fixture", "mode": "test", "source_tree_sha256": "fixture"})
            lane = {"name": "fixture", "status": "failed", "errors": [], "log": str(log)}
            with patch.object(Path, "read_text", side_effect=AssertionError("read the entire log")), \
                    contextlib.redirect_stdout(io.StringIO()) as console:
                run.tests(lane, {"Suite/testMissing"})
            self.assertEqual([line for line in console.getvalue().splitlines() if ": error:" in line],
                             [f"file: error: message {n}" for n in range(20)])

    def test_xcresult_timeout_is_reported_when_the_log_has_no_completed_result(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "test.log"
            log.write_text("Test Case '-[ExampleTests testHung]' started.\n")
            run = acceptance.Run(root, root, {"commit": "fixture", "mode": "test", "source_tree_sha256": "fixture"})
            lane = {"name": "fixture", "status": "failed", "errors": [], "log": str(log)}
            run.lanes.append(lane)
            def export(command, stdout, **kwargs):
                summary = {"passedTests": 0, "failedTests": 1, "skippedTests": 0, "expectedFailures": 0,
                           "testFailures": [{"testIdentifierString": "ExampleTests/testHung()",
                                             "failureText": "Test exceeded execution time allowance of 3 minutes"}]}
                json.dump(summary if "summary" in command else {}, stdout)
            with patch.object(acceptance.subprocess, "run", side_effect=export), contextlib.redirect_stdout(io.StringIO()) as console:
                run.tests(lane, {"ExampleTests/testHung"}, xcresult=root / "fixture.xcresult")
            self.assertEqual(lane["status"], "failed")
            self.assertIn("Missing results: ExampleTests/testHung", console.getvalue())
            self.assertIn("ExampleTests/testHung(): Test exceeded execution time allowance of 3 minutes", console.getvalue())

    def test_structured_diagnostic_between_identifier_and_outcome_preserves_the_result(self):
        # Verbatim from simulator-core.log of run 43538623080, attempt 1.
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "test.log"
            log.write_text(
                "Test Case '-[RemoteFilesTests.PlaybackTests testCorruptRefreshPreservesPreviousPlayerAndReportsCodecError]' started.\n"
                "2026-11-14 01:24:21.103006+0000 RemoteFilesTestHost[35848:128801] [] <<<< FFR_Common >>>> signalled err=-12848 at <>:4132\n"
                "Test Case '-[RemoteFilesTests.PlaybackTests testCorruptRefreshPreservesPreviousPlayerAndReportsCodecError]'"
                "2026-11-14 01:24:21.111681+0000 RemoteFilesTestHost[35848:128845] [AQ]        LoudnessManager.mm:1222  "
                "IsHardwareSupported: no plist loaded, returning false\n"
                " passed (0.014 seconds).\n")
            self.assertEqual(acceptance.log_tests(log),
                             {"PlaybackTests/testCorruptRefreshPreservesPreviousPlayerAndReportsCodecError": "passed"})

    def test_structured_diagnostics_at_any_offset_of_a_result_line_preserve_every_outcome(self):
        diagnostic = ("2026-10-21 01:23:18.442121+0000 RemoteFilesTestHost[11405:46073] [player] "
                      "<<<< FigFilePlayer >>>> signalled err=-12864 at <>:10684\n")
        for outcome in ("passed", "failed", "skipped"):
            line = f"Test Case '-[RemoteFilesTests.PlaybackTests testCodec]' {outcome} (0.014 seconds).\n"
            for offset in range(1, len(line)):
                with self.subTest(outcome=outcome, offset=offset), tempfile.TemporaryDirectory() as directory:
                    log = Path(directory) / "test.log"
                    log.write_text(line[:offset] + diagnostic + diagnostic + line[offset:])
                    self.assertEqual(acceptance.log_tests(log), {"PlaybackTests/testCodec": outcome})

    def test_a_result_inside_a_diagnostic_survives_an_earlier_interruption(self):
        # Shortened from simulator-core.log of run 53074087983, attempt 1.
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "test.log"
            log.write_text(
                "XCTest2027-01-01 02:24:01.295330+0000 RemoteFilesTestHost[5748:23478] [hapi]        CHHapticPattern.mm:509   Failed\n"
                "OutputBarrier2027-01-01 02:24:01.302357+0000 RemoteFilesTestHost[5748:23478] [UIKBFeedbackGenerator] <_UIKBFeedbackGenerator: 0x1>\n"
                "2027-01-01 02:24:01.330602+0000 RemoteFilesTestHost[5748:23478] [UIKBFeedbackGenerator] <_UIK"
                "Test Case '-[RemoteFilesTests.AppModelTransferTests testReveal]' passed (0.038 seconds).\n"
                "BFeedbackGenerator: 0x1464fab80>: Error creating CHHapticPattern\n"
                "Test Case '-[RemoteFilesTests.AppModelTransferTests testNext]' failed (0.001 seconds).\n")
            self.assertEqual(acceptance.log_tests(log), {"AppModelTransferTests/testReveal": "passed",
                                                         "AppModelTransferTests/testNext": "failed"})

    def test_a_result_inside_a_diagnostic_keeps_the_result_waiting_before_it(self):
        diagnostic = "2026-10-21 01:23:18.442121+0000 TestHost[1:2] [player] "
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "test.log"
            log.write_text(f"Test Case '-[ExampleTests testOne]' failed{diagnostic}first\n"
                           f"{diagnostic}secTest Case '-[ExampleTests testTwo]' passed (0.001 seconds).\nond\n")
            self.assertEqual(acceptance.log_tests(log), {"ExampleTests/testOne": "failed", "ExampleTests/testTwo": "passed"})

    def test_a_result_at_any_offset_of_a_diagnostic_preserves_every_outcome(self):
        diagnostic = "2026-10-21 01:23:18.442121+0000 TestHost[1:2] [player] diagnostic\n"
        for outcome in ("passed", "failed", "skipped"):
            # The result may itself be interrupted once more.
            for result in (f"Test Case '-[ExampleTests testOne]' {outcome} (0.001 seconds).\n",
                           f"Test Case '-[Exam{diagnostic}pleTests testOne]' {outcome} (0.001 seconds).\n"):
                for before in ("", "XCTest", "XCTest" + diagnostic):
                    for offset in range(len(diagnostic)):
                        with self.subTest(result=result, before=before, offset=offset), tempfile.TemporaryDirectory() as directory:
                            log = Path(directory) / "test.log"
                            log.write_text(before + diagnostic[:offset] + result + diagnostic[offset:])
                            self.assertEqual(acceptance.log_tests(log), {"ExampleTests/testOne": outcome})

    def test_an_interruption_that_is_not_a_complete_spliced_record_creates_no_result(self):
        # Only a complete record that begins mid-line was spliced in. A line break of XCTest's own
        # leaves the result ambiguous, whatever follows it.
        for interruption in ("unknown diagnostic\n", "2026-11-14 01:24:21 TestHost diagnostic\n",
                             "2026-11-14 01:24:21.111681+0000 TestHost[1:2] [AQ] missing newline",
                             "\n2026-11-14 01:24:21.111681+0000 TestHost[1:2] [AQ] diagnostic\n"):
            for before, after in (("Test Ca", "se '-[ExampleTests testOne]' passed"), ("Test Case '-[Exam", "pleTests testOne]' passed"),
                                  ("Test Case '-[ExampleTests testOne]'", " passed")):
                with self.subTest(interruption=interruption, before=before), tempfile.TemporaryDirectory() as directory:
                    log = Path(directory) / "test.log"
                    log.write_text(before + interruption + after + " (0.001 seconds).\n")
                    self.assertEqual(acceptance.log_tests(log), {})

    def test_a_repeated_result_fails_even_when_interrupted(self):
        diagnostic = "2026-10-21 01:23:18.442121+0000 TestHost[1:2] [player] diagnostic\n"
        for repeated in (f"Test Ca{diagnostic}{diagnostic}se '-[ExampleTests testOne]' failed (0.001 seconds).\n",
                         f"Test Case '-[Exam{diagnostic}pleTests testOne]' failed (0.001 seconds).\n",
                         "Test Case '-[ExampleTests testOne]' passed2026-10-19 17:02:35 diagnostic\n (0.001 seconds).\n"):
            with self.subTest(repeated=repeated), tempfile.TemporaryDirectory() as directory:
                log = Path(directory) / "test.log"
                log.write_text("Test Case '-[ExampleTests testOne]' passed (0.001 seconds).\n" + repeated)
                with self.assertRaisesRegex(RuntimeError, "Repeated result"):
                    acceptance.log_tests(log)

    def test_recovered_identifiers_keep_xcresult_and_outcome_validation(self):
        cases = (("passed", (1, 0, 0), "passed"),
                 ("passed", (0, 1, 0), "failed"),
                 ("failed", (0, 1, 0), "failed"),
                 ("skipped", (0, 0, 1), "failed"))
        for outcome, actual, expected_status in cases:
            with self.subTest(outcome=outcome, actual=actual), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                log = root / "test.log"
                log.write_text("Test Case '-[Exam2026-10-20 07:46:30.173137+0000 TestHost[1:2] [player] diagnostic\n"
                               f"pleTests testOne]' {outcome} (0.001 seconds).\n")
                run = acceptance.Run(root, root, {"commit": "fixture", "mode": "test", "source_tree_sha256": "fixture"})
                lane = {"name": "fixture", "status": "passed", "errors": [], "log": str(log)}
                run.lanes.append(lane)
                def export(command, stdout, **kwargs):
                    summary = dict(zip(("passedTests", "failedTests", "skippedTests"), actual))
                    summary["expectedFailures"] = 0
                    json.dump(summary if "summary" in command else {}, stdout)
                with patch.object(acceptance.subprocess, "run", side_effect=export), contextlib.redirect_stdout(io.StringIO()):
                    run.tests(lane, {"ExampleTests/testOne"}, xcresult=root / "fixture.xcresult")
                self.assertEqual(lane["status"], expected_status, lane["errors"])
                if actual != (1, 0, 0) and outcome == "passed":
                    self.assertTrue(any("xcresult/log count mismatch" in error for error in lane["errors"]))

    def test_started_and_incomplete_outcome_names_are_not_results(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "test.log"
            log.write_text("Test Case '-[ExampleTests testOne]' started.\n"
                           "Test Case '-[ExampleTests testTwo]' passedSomething (0.001 seconds).\n")
            self.assertEqual(acceptance.log_tests(log), {})


class LaneSelectionTests(unittest.TestCase):
    def test_ui_inventory_rejects_missing_extra_repeated_failed_and_unexpectedly_skipped_methods(self):
        expected = {"RemoteFilesUITests/testOne", "RemoteFilesUITests/testTwo"}
        selected = sorted(expected)
        cases = ([ (name, "passed") for name in selected[:-1] ],
                 [ (name, "passed") for name in selected + ["RemoteFilesUITests/testThree"] ],
                 [ (name, "passed") for name in selected + [selected[0]] ],
                 [(selected[0], "failed"), (selected[1], "passed")],
                 [(selected[0], "skipped"), (selected[1], "passed")])
        for records in cases:
            with self.subTest(records=records), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                log = root / "ui.log"
                log.write_text("".join(f"Test Case '-[{name.replace('/', ' ')}]' {outcome} (0.001 seconds).\n"
                                       for name, outcome in records))
                run = acceptance.Run(root, root, {"commit": "fixture", "mode": "test", "source_tree_sha256": "fixture"})
                lane = {"name": "simulator-ui", "status": "passed", "errors": [], "log": str(log)}
                run.lanes.append(lane)
                with contextlib.redirect_stdout(io.StringIO()):
                    run.tests(lane, expected)
                self.assertEqual(lane["status"], "failed", lane)

    def test_each_simulator_lane_builds_boots_and_runs_its_whole_inventory(self):
        for lane, directory, scheme, bundle in (
                ("simulator-core", "Tests/RemoteFilesCoreTests", "RemoteFilesCoreCI", "RemoteFilesTests"),
                ("simulator-ui", "Tests/RemoteFilesUITests", "RemoteFiles", "RemoteFilesUITests"),
                ("voiceover", "Tests/VoiceOverFixtures", "RemoteFilesAccessibility", "RemoteFilesAccessibilityUITests")):
            with self.subTest(lane=lane):
                run = run_lanes([lane], boot_simulator=True, compilation_cache=Path("cas"))
                self.assertEqual(run.events, [lane + "-build", "boot", lane])
                self.assertEqual(run.inventories, [acceptance.expected_tests(run.root, "iOS", [directory])])
                build, execution = run.commands[lane + "-build"], run.commands[lane]
                for command in (build, execution):
                    self.assertEqual(option(command, "-scheme"), scheme)
                    self.assertEqual(option(command, "-derivedDataPath"), Path("derived"))
                    self.assertIn("-only-testing:" + bundle, command)
                    self.assertIn("COMPILATION_CACHE_CAS_PATH=cas", command)
                # A generic destination has no architecture of its own, so Xcode would build arm64 and x86_64.
                self.assertEqual(option(build, "-destination"), "generic/platform=iOS Simulator")
                self.assertEqual([word for word in build if str(word).startswith("ARCHS=")], ["ARCHS=" + platform.machine()])
                self.assertEqual(build[-1], "build-for-testing")
                self.assertEqual(execution[0], "xcodebuild" if lane == "voiceover" else "scripts/test-openssh.sh",
                                 "VoiceOver journeys use local fixtures only")
                self.assertEqual(option(execution, "-resultBundlePath"), run.output / (lane + ".xcresult"))
                self.assertEqual(execution[-1], "test-without-building")

    def test_core_and_ui_lanes_divide_the_tests_and_allow_only_the_listed_skips(self):
        core, ui, voiceover = (run_lanes([lane]) for lane in acceptance.SIMULATOR_LANES)
        self.assertIn("IdentityTests/testDeviceKeychainPersistenceAndAccessibility", core.inventories[0])
        self.assertFalse(core.inventories[0] & ui.inventories[0])
        real_server = {name for name in ui.inventories[0] if name.startswith("RealServerUITests/")}
        self.assertTrue(real_server)
        self.assertEqual(set(core.skips[0]), set(acceptance.SIMULATOR_ALLOWED_SKIPS))
        self.assertEqual(set(ui.skips[0]), set(acceptance.SIMULATOR_ALLOWED_SKIPS) | real_server)
        self.assertEqual(voiceover.skips[0], {}, "No VoiceOver method may skip")

    def test_a_failed_build_never_boots_or_runs_cached_tests(self):
        for lane in acceptance.SIMULATOR_LANES:
            with self.subTest(lane=lane):
                run = run_lanes([lane], status="failed", boot_simulator=True)
                self.assertEqual((run.events, run.inventories), ([lane + "-build"], []))

    def test_only_ui_and_voiceover_test_execution_receive_longer_deadlines(self):
        for lane in acceptance.SIMULATOR_LANES:
            self.assertEqual(run_lanes([lane]).deadlines, {lane + "-build": None, lane: acceptance.EXECUTION_DEADLINE_SECONDS.get(lane)})
        self.assertEqual(set(acceptance.EXECUTION_DEADLINE_SECONDS), {"simulator-ui", "voiceover"})

    def check_main_deadlines(self, extra, command_seconds, overrides):
        calls = []
        with tempfile.TemporaryDirectory() as directory:
            metadata = {"commit": "fixture", "mode": "test", "source_tree_sha256": "fixture"}
            argv = ["test-acceptance.py", "--lane", "macos-openssh", *extra, "--output", str(Path(directory) / "evidence")]
            with patch.object(acceptance, "execute_lanes", side_effect=lambda run, *args, **options: calls.append((run.timeout, args[-1]))), \
                 patch.object(acceptance, "capture", return_value="fixture toolchain"), \
                 patch.object(acceptance, "snapshot", return_value=(Path(directory), metadata)), \
                 patch.object(sys, "argv", argv), \
                 contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                acceptance.main()  # Stops after the lanes: the stubbed snapshot wrote no source manifest.
        self.assertEqual(calls, [(command_seconds, overrides)])

    def test_default_timeouts_include_the_ui_and_voiceover_overrides(self):
        self.check_main_deadlines([], acceptance.DEFAULT_COMMAND_MINUTES * 60, acceptance.EXECUTION_DEADLINE_SECONDS)

    def test_explicit_timeout_bounds_ui_execution_as_well(self):
        self.check_main_deadlines(["--timeout-minutes", "5"], 5 * 60, {})

    def test_command_deadline_override_interrupts_and_is_recorded(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            root = Path(directory)
            run = acceptance.Run(root, root, {"commit": "fixture", "mode": "test", "source_tree_sha256": "fixture"})
            lane = run.command("override", ["sleep", "30"], timeout=1)
            self.assertEqual(lane["status"], "failed")
            self.assertEqual(lane["deadline_seconds"], 1)
            self.assertIn("exceeded 1 seconds", lane["errors"][0])
            self.assertEqual(run.command("default", ["true"])["deadline_seconds"], 1800)

    def test_a_command_that_exits_as_its_deadline_passes_is_still_recorded(self):
        def exited(group, _):
            os.kill(group, signal.SIGKILL)
            raise PermissionError(errno.EPERM, "Operation not permitted")  # What macOS says of an exited group.
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()), \
                patch.object(acceptance.os, "killpg", side_effect=exited):
            root = Path(directory)
            run = acceptance.Run(root, root, {"commit": "fixture", "mode": "test", "source_tree_sha256": "fixture"})
            lane = run.command("exited", ["sleep", "30"], timeout=1)
            self.assertEqual((lane["status"], lane["exit_code"]), ("failed", -signal.SIGKILL))
            self.assertIn("exceeded 1 seconds", lane["errors"][0])

    def test_a_command_stops_in_time_for_the_job_to_report(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            root = Path(directory)
            run = acceptance.Run(root, root, {"commit": "fixture", "mode": "test", "source_tree_sha256": "fixture"})
            run.finish_by = time.time() + 3600
            self.assertEqual(run.command("in-time", ["true"], timeout=60)["deadline_seconds"], 60)
            for name, left in (("cut-short", 1), ("too-late", -60)):
                with self.subTest(name):
                    run.finish_by = time.time() + left
                    lane = run.command(name, ["sleep", "30"], timeout=60)
                    self.assertEqual(lane["status"], "failed")
                    self.assertEqual(lane["deadline_seconds"], max(0, left))
                    self.assertIn("running out of time", lane["errors"][0])
                    self.assertIn("running out of time", (root / "SUMMARY.md").read_text())

    def test_boot_flag_accepts_each_staged_lane_alone_before_creating_evidence(self):
        script = Path(__file__).with_name("test-acceptance.py")
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "must-not-exist"
            for args, message in ((["--lane", "macos-openssh"], "--boot-simulator"),
                                  (["--lane", "voiceover", "--lane", "simulator-ui"], "--boot-simulator"),
                                  (["--lane", "voiceover"], "--simulator is required"),
                                  (["--lane", "simulator-core"], "--simulator is required"),
                                  (["--lane", "simulator-ui"], "--simulator is required")):
                with self.subTest(args=args):
                    result = subprocess.run([sys.executable, "-B", str(script), *args, "--boot-simulator",
                                             "--output", str(output)], capture_output=True, text=True)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn(message, result.stderr)
                    self.assertFalse(output.exists())

    def test_mac_lane_never_invokes_xcode_or_a_simulator(self):
        run = run_lanes(["macos-openssh"])
        self.assertEqual(run.events, ["macos-openssh"])
        self.assertEqual(run.commands["macos-openssh"][:3], ["scripts/test-openssh.sh", "swift", "test"])


class WorkflowShapeTests(unittest.TestCase):
    root = Path(__file__).resolve().parents[1]

    def job(self, name):
        workflow = (self.root / ".github/workflows/ci.yml").read_text()
        return workflow.split("\n  " + name + ":\n", 1)[1].split("\n\n  ", 1)[0]

    def test_the_ui_jobs_run_every_shard_of_one_division(self):
        job = self.job("simulator-ui")
        shards = re.search(r"shard: \[(.*)\]", job)[1].split(", ")
        self.assertEqual(shards, ["%d/%d" % (index + 1, len(shards)) for index in range(len(shards))])
        self.assertIn("lane: simulator-ui\n          shard: ${{ matrix.shard }}\n", job)
        for name in ("simulator-core", "voiceover"):
            self.assertNotIn("shard", self.job(name), "This lane runs whole")
        action = (self.root / ".github/actions/validate/action.yml").read_text()
        self.assertIn('lane_options+=(--shard "$SHARD")', action)

    def test_simulator_jobs_test_only_the_build_from_their_own_run(self):
        action = (self.root / ".github/actions/validate/action.yml").read_text()
        self.assertEqual(action.count("name: simulator-products-${{ github.run_id }}\n"), 2)
        self.assertIn('--products "$RUNNER_TEMP/products"', action)
        self.assertIn('--build-products "$RUNNER_TEMP/products.tar.zst"', action)
        self.assertNotIn("run-id:", action)

    def test_every_simulator_job_outlasts_its_own_deadlines(self):
        """Otherwise GitHub ends the job before the runner can stop the slow phase, report it and keep its log."""
        settle = inspect.signature(acceptance.settle_after_boot).parameters["limit"].default
        boot = acceptance.BOOT_COMMAND_SECONDS + acceptance.BOOT_STATUS_SECONDS
        build = acceptance.DEFAULT_COMMAND_MINUTES * 60
        # These jobs test another job's build, so no build time counts against them.
        execution = {**acceptance.EXECUTION_DEADLINE_SECONDS, "simulator-ui": acceptance.SHARD_EXECUTION_SECONDS}
        for name in ("simulator-core", "simulator-ui", "voiceover"):
            with self.subTest(job=name):
                needed = boot + settle + execution.get(name, build)
                ceiling = int(re.search(r"timeout-minutes: (\d+)", self.job(name))[1]) * 60
                self.assertGreater(ceiling - needed, 5 * 60, "Leave time for checkout, caches and evidence upload")

    def test_every_mac_job_tells_the_runner_its_real_limit(self):
        for name in ("macos-openssh", "simulator-build", "simulator-core", "simulator-ui", "voiceover", "release-device-compile"):
            with self.subTest(job=name):
                job = self.job(name)
                self.assertEqual(re.findall(r"job-minutes: (\d+)", job), re.findall(r"timeout-minutes: (\d+)", job))
        action = (self.root / ".github/actions/validate/action.yml").read_text()
        self.assertLess(action.index("Note when the job started"), action.index("Restore dependency and build caches"))
        self.assertIn('--finish-by "$finish_by"', action)

    def test_the_simulator_is_slimmed_by_a_verified_tool_before_the_runner_boots_it(self):
        action = (self.root / ".github/actions/validate/action.yml").read_text()
        steps = [action.index(text) for text in ("xcrun simctl create", "shasum -a 256 --check", "tar -xzf",
                                                 "--no-boot --profile .github/simulator-services.json", "python3 -B scripts/test-acceptance.py")]
        self.assertEqual(steps, sorted(steps))
        self.assertIn('--simulator "$SIMULATOR_UDID" --boot-simulator', action, "Only this boot waits for the load to settle")
        json.loads((self.root / ".github/simulator-services.json").read_text())

    def test_each_job_runs_its_own_lane_when_its_own_output_selects_it(self):
        for name, output in ci_gate.LANE_OUTPUTS.items():
            with self.subTest(job=name):
                job = self.job(name)
                self.assertIn("    if: needs.repository-checks.outputs." + output + " == 'true'\n", job)
                self.assertIn("          lane: " + name + "\n", job)
                self.assertIn("      " + output + ": ${{ steps.scope.outputs." + output + " }}", self.job("repository-checks"))

    def test_nightly_schedule_runs_every_lane_in_its_own_concurrency_group(self):
        workflow = (self.root / ".github/workflows/ci.yml").read_text()
        self.assertIn("github.event_name == 'schedule' && 'nightly' ||", workflow)
        checks = self.job("repository-checks")
        self.assertIn("CI_MAIN_PUSH: ${{ github.event_name == 'push' }}", checks)
        self.assertIn("CI_FORCE_ACCEPTANCE: ${{ github.event_name == 'schedule' || inputs.full_acceptance == true ||", checks)

    def test_a_failed_evidence_upload_is_tried_again_before_it_fails_the_lane(self):
        action = (self.root / ".github/actions/validate/action.yml").read_text()
        first, second = action.split("- name: Retain lane logs and result bundles")[1:]
        self.assertIn("id: evidence\n", first)
        self.assertIn("continue-on-error: true\n", first)
        self.assertIn("if: always() && steps.evidence.outcome == 'failure'\n", second)
        self.assertIn("overwrite: true\n", second)
        # Only the first attempt may fail quietly, and both retain the same evidence under one name.
        self.assertEqual(action.count("continue-on-error"), 1)
        def retained(step):
            return [line for line in step.split("\n    - name:", 1)[0].splitlines() if "env.EVIDENCE" in line or " name: " in line]
        self.assertEqual(retained(first), retained(second))
        self.assertGreater(len(retained(first)), 1)

    def test_build_caches_are_lane_scoped_and_saved_only_from_main(self):
        action = (self.root / ".github/actions/validate/action.yml").read_text()
        self.assertRegex(action, r'echo "prefix=.*-\$LANE"', "Lanes that restore each other's entries outgrow the cache budget")
        save = action.split("- name: Save build progress", 1)[1]
        self.assertIn("github.ref == 'refs/heads/main'", save.split("uses:", 1)[0])


class ShardTests(unittest.TestCase):
    root = Path(__file__).resolve().parents[1]
    LANES = (("simulator-core", "RemoteFilesTests"), ("simulator-ui", "RemoteFilesUITests"))

    def inventory(self, lane):
        return acceptance.expected_tests(self.root, "iOS", acceptance.SIMULATOR_LANES[lane][0])

    def test_shards_divide_the_whole_inventory_without_overlap(self):
        for lane, bundle in self.LANES:
            expected = self.inventory(lane)
            for count in (1, 2, 3, 5):
                with self.subTest(lane=lane, count=count):
                    shards = [acceptance.shard_selection(lane, bundle, expected, shard, count)[0] for shard in range(1, count + 1)]
                    self.assertEqual(sorted(name for shard in shards for name in shard), sorted(expected))

    def test_the_first_shard_runs_the_whole_bundle_except_the_other_shards(self):
        """So a test the source inventory missed still runs, and fails as an unexpected result."""
        for lane, bundle in self.LANES:
            with self.subTest(lane=lane):
                expected = self.inventory(lane)
                _, first = acceptance.shard_selection(lane, bundle, expected, 1, 3)
                others = [argument for shard in (2, 3) for argument in acceptance.shard_selection(lane, bundle, expected, shard, 3)[1]]
                self.assertEqual(first[0], "-only-testing:" + bundle)
                self.assertTrue(all(argument.startswith("-only-testing:" + bundle + "/") for argument in others))
                self.assertEqual(first[1:], [argument.replace("-only-testing:", "-skip-testing:") for argument in others])

    def test_a_test_without_a_recorded_duration_is_never_dropped(self):
        expected = {"UITests/test" + str(index) for index in range(7)}
        durations = {"simulator-ui": {"UITests/test0": 100.0, "UITests/test1": 1.0, "UITests/testRemoved": 50.0}}
        shards = acceptance.shard_units("simulator-ui", expected, 2, durations)
        self.assertEqual(sorted(shards[0] + shards[1]), sorted(expected))
        self.assertEqual(acceptance.shard_units("simulator-ui", expected, 2, {})[0], sorted(expected)[::2])

    def test_recorded_durations_balance_the_ui_shards(self):
        recorded = json.loads(acceptance.DURATIONS.read_text())["simulator-ui"]
        totals = [sum(recorded.get(unit, 0) for unit in shard)
                  for shard in acceptance.shard_units("simulator-ui", self.inventory("simulator-ui"), 3)]
        self.assertLess(max(totals) - min(totals), 0.15 * max(totals), "Record durations again (docs/CI.md)")

    def test_a_shard_must_exist_and_have_tests(self):
        for text in ("0/3", "4/3", "1", "1/0", "a/b", "1/3/5"):
            with self.subTest(text=text), self.assertRaises(acceptance.argparse.ArgumentTypeError):
                acceptance.parse_shard(text)
        with self.assertRaises(ValueError):
            acceptance.shard_units("simulator-ui", {"UITests/testOne"}, 2, {})


class SharedProductsTests(unittest.TestCase):
    METADATA = FakeRun.metadata

    def products(self, directory, source=METADATA):
        products = Path(directory)
        (products / "source.json").write_text(json.dumps(source))
        for scheme in ("RemoteFiles", "RemoteFilesCoreCI", "RemoteFilesAccessibility"):
            (products / (scheme + "_iphonesimulator27.0-arm64.xctestrun")).touch()
        return products

    def test_the_build_job_compiles_each_lane_and_neither_boots_nor_tests(self):
        run = run_lanes(acceptance.SIMULATOR_LANES, build_products=Path("products.tar.zst"), boot_simulator=True)
        self.assertEqual(run.events, [lane + "-build" for lane in acceptance.SIMULATOR_LANES])
        self.assertEqual(run.inventories, [])

    def test_a_test_job_runs_its_shard_of_the_shared_build_without_building(self):
        with tempfile.TemporaryDirectory() as directory:
            run = run_lanes(["simulator-ui"], products=self.products(directory), shard=(2, 3), boot_simulator=True)
            command = run.commands["simulator-ui"]
            self.assertEqual(option(command, "-xctestrun").name, "RemoteFiles_iphonesimulator27.0-arm64.xctestrun")
        self.assertEqual(run.events, ["boot", "simulator-ui"])
        self.assertEqual(command[0], "scripts/test-openssh.sh")
        self.assertEqual(command[-1], "test-without-building")
        self.assertNotIn("-project", command)
        self.assertEqual(run.deadlines["simulator-ui"], acceptance.SHARD_EXECUTION_SECONDS)
        selected = {word.split("/", 1)[1] for word in command if str(word).startswith("-only-testing:")}
        self.assertEqual(run.inventories, [selected])

    def test_products_of_other_source_are_never_tested(self):
        for source in ({**self.METADATA, "commit": "other"}, {**self.METADATA, "source_tree_sha256": "other"}, {}):
            with self.subTest(source=source), tempfile.TemporaryDirectory() as directory, self.assertRaisesRegex(RuntimeError, "other source"):
                run_lanes(["simulator-core"], products=self.products(directory, source))

    def test_a_missing_or_ambiguous_test_configuration_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            products = self.products(directory)
            (products / "RemoteFilesCoreCI_iphonesimulator27.3-arm64.xctestrun").touch()
            with self.assertRaisesRegex(RuntimeError, "found 2"):
                acceptance.test_configuration(products, "RemoteFilesCoreCI", self.METADATA)
            with self.assertRaisesRegex(RuntimeError, "found 0"):
                acceptance.test_configuration(products, "Other", self.METADATA)

    @unittest.skipUnless(sys.platform == "darwin", "Lanes build on a Mac, whose tar reads and writes zstd")
    def test_packed_products_carry_their_source_and_only_what_testing_needs(self):
        with tempfile.TemporaryDirectory() as directory:
            derived, unpacked = Path(directory) / "derived", Path(directory) / "unpacked"
            built = derived / "Build/Products"
            for name in ("Debug-iphonesimulator/App.app", "Debug-iphonesimulator/PackageFrameworks", "Debug-iphonesimulator/Core.swiftmodule"):
                (built / name).mkdir(parents=True)
            (built / "RemoteFiles_iphonesimulator27.0-arm64.xctestrun").touch()
            acceptance.pack_products(derived, Path(directory) / "products.tar.zst", self.METADATA)
            unpacked.mkdir()
            subprocess.run(["tar", "-xf", str(Path(directory) / "products.tar.zst"), "-C", str(unpacked)], check=True)
            self.assertEqual(acceptance.test_configuration(unpacked, "RemoteFiles", self.METADATA).name, "RemoteFiles_iphonesimulator27.0-arm64.xctestrun")
            self.assertEqual(sorted(path.name for path in (unpacked / "Debug-iphonesimulator").iterdir()), ["App.app", "PackageFrameworks"])


class DedicatedCheckoutTests(unittest.TestCase):
    def check_build_mutation(self, mutate, dirty=False, escape=False, changed_head=False):
        with tempfile.TemporaryDirectory() as temporary:
            parent = Path(temporary).resolve()
            repo = parent / "repo"
            repo.mkdir()
            source = repo / "input.swift"
            source.write_text("original")
            def git(*args):
                return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True)
            git("init", "-q")
            if escape:
                (parent / "outside.swift").write_text("outside input")
                (repo / "link.swift").symlink_to(parent / "outside.swift")
            git("add", ".")
            git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                "-c", "commit.gpgsign=false", "commit", "-qm", "Fixture")
            if dirty:
                source.write_text("uncommitted")
            output = parent / "evidence"
            original_capture = acceptance.capture
            def capture(command, cwd=None):
                if command[0] in ("xcodebuild", "swift"):
                    return "fixture toolchain"
                return original_capture(command, cwd)
            def build(run, *args, **options):
                self.assertEqual(run.root, repo)
                self.assertFalse((output / "source").exists(), "CI must not recopy thousands of source files")
                if mutate:
                    source.write_text("unexpected build mutation")
                if changed_head:
                    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                        "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "Unexpected commit")
            argv = ["test-acceptance.py", "--lane", "macos-openssh", "--use-checkout", "--output", str(output)]
            with patch.object(acceptance, "__file__", str(repo / "scripts/test-acceptance.py")), \
                 patch.object(acceptance, "capture", side_effect=capture), \
                 patch.object(acceptance, "execute_lanes", side_effect=build), \
                 patch.object(sys, "argv", argv):
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(acceptance.main(), 1 if mutate or dirty or escape or changed_head else 0)
            if not dirty and not escape:
                self.assertTrue((output / "source-manifest.json").exists())
            if dirty:
                self.assertIn("clean, dedicated checkout", (output / "BLOCKER.txt").read_text())
            if escape:
                self.assertIn("symlink escapes", (output / "BLOCKER.txt").read_text())
            if changed_head:
                self.assertIn("Git state", (output / "BLOCKER.txt").read_text())
            if mutate:
                self.assertIn("changed captured source", (output / "BLOCKER.txt").read_text())

    def test_dirty_dedicated_checkout_is_rejected(self):
        self.check_build_mutation(False, dirty=True)

    def test_source_symlink_cannot_escape_direct_checkout(self):
        self.check_build_mutation(False, escape=True)

    def test_same_source_with_changed_commit_still_fails_identity_validation(self):
        self.check_build_mutation(False, changed_head=True)

    def test_clean_dedicated_checkout_keeps_source_identity_without_copying(self):
        self.check_build_mutation(False)

    def test_build_mutation_still_fails_direct_checkout_validation(self):
        self.check_build_mutation(True)


if __name__ == "__main__":
    unittest.main()
