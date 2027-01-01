"""Offline schema 3 guest routing and evidence contracts. No QEMU, Swift, server or network."""
from contextlib import contextmanager, nullcontext, redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
from uuid import uuid4

import avalanche_results as results
import benchmark_avalanche as bench


def arguments(*options):
    argv = ["bench", "run", "--arm", "raw=arm", "--output", "results", "--case", "download:1:3:wide:40:cold",
            *options]
    with patch.object(sys, "argv", argv), patch.object(bench, "run") as run, redirect_stderr(io.StringIO()):
        bench.main()
    return run.call_args.args[0]


class RoutingTests(unittest.TestCase):
    def test_local_v3_uses_the_normal_launcher_and_receipt_without_guest_dependencies(self):
        args = arguments("--port", "34567")
        with patch.dict(sys.modules, qemu_sftp_fixture=None), patch.object(bench, "arms", return_value={}), \
                patch.object(bench.subprocess, "run") as launch:
            bench.run(args)
        command = launch.call_args.args[0]
        self.assertEqual(Path(command[0]).name, "test-openssh.sh")
        self.assertEqual(command[-1], "--inside")
        env = launch.call_args.kwargs["env"]
        self.assertEqual((env["REMOTEFILES_TEST_PORT"], env["REMOTEFILES_TEST_JUMP_PORT"]), ("34567", "34568"))
        self.assertEqual(len(env["REMOTEFILES_AVALANCHE_INPUTS"]), 64)

    def test_guest_control_and_invalid_or_ambiguous_profiles(self):
        guest = ["--guest-image", "ubuntu.img"]
        self.assertEqual(arguments(*guest).loss_percent, 0)
        self.assertEqual(arguments(*guest, "--loss-percent", "0.5", "--mbit", "20").loss_percent, 0.5)
        for options in (["--loss-percent", "0"], ["--loss-percent", "1"], [*guest, "--inside"],
                        [*guest, "--jitter-ms", "1"], [*guest, "--stall-ms", "10", "--stall-every-bytes", "1"],
                        *([*guest, "--loss-percent", p] for p in ("nan", "inf", "-1", "101"))):
            with self.subTest(options=options), self.assertRaises(SystemExit):
                arguments(*options)

    def test_relay_targets_the_guest_and_xctest_only_sees_the_relay_port(self):
        args = arguments("--guest-image", "ubuntu.img", "--mbit", "20")
        proxy = Mock(returncode=0, stdout=io.StringIO("proxy ready 34567 -> backend\n"))
        guest = dict(REMOTEFILES_SFTP_PORT="45678", REMOTEFILES_SFTP_USER="rfbench", REMOTEFILES_SFTP_FIXTURE="root")
        with patch.dict(os.environ, REMOTEFILES_SFTP_PORT="11111"), \
                patch.object(bench.subprocess, "Popen", return_value=nullcontext(proxy)) as popen:
            with bench.relay(args, Path("root"), bench.Case.parse("download:1:3:wide:0:cold"), 45678) as (port, _):
                command = popen.call_args.args[0]
                self.assertEqual(command[command.index("--target") + 1], "45678")
                self.assertEqual(command[command.index("--mbit") + 1], "20.0")
            client = Mock(stdout=io.StringIO("AVALANCHE READY\nAVALANCHE SETTLED\nTest Case passed (0.1s)\n"))
            client.poll.return_value = client.wait.return_value = 0
            popen.return_value = nullcontext(client)
            snapshots = iter([dict(active=1, connections=2, errors=0, sent=5),
                              dict(active=1, connections=2, errors=0, sent=105),
                              dict(active=0, connections=2, errors=1, sent=120)])
            with patch.object(bench.threading, "Timer"):
                net = bench.run_test("bundle", port, lambda: next(snapshots), 10, guest)
            self.assertEqual((net["sent"], net["teardownErrors"], net["activeAtExit"]), (100, 1, 0))
            self.assertEqual(net["connections"], 0)  # both connections predate READY
            env = popen.call_args.kwargs["env"]
            self.assertEqual((env["REMOTEFILES_SFTP_PORT"], env["REMOTEFILES_SFTP_USER"],
                              env["REMOTEFILES_SFTP_FIXTURE"]), ("34567", "rfbench", "root"))
            self.assertEqual(os.environ["REMOTEFILES_SFTP_PORT"], "11111")

    def test_relay_lifetime_uses_a_fresh_drained_shutdown_snapshot(self):
        args = arguments("--guest-image", "ubuntu.img")
        case = bench.Case.parse("download:1:3:wide:0:warm")
        with tempfile.TemporaryDirectory() as directory:
            stats = Path(directory) / "relay.json"
            for sequence, active in ((5, 0), (4, 0), (5, 1)):
                stats.write_text(json.dumps(dict(sequence=4, connections=2, active=0)))
                final = dict(sequence=sequence, connections=3, active=active)
                proxy = Mock(returncode=0, stdout=io.StringIO("proxy ready 34567 -> backend\n"))
                proxy.wait.side_effect = lambda timeout: stats.write_text(json.dumps(final))
                valid = sequence == 5 and active == 0
                outcome = nullcontext() if valid else self.assertRaisesRegex(ValueError, "shutdown snapshot")
                captured = {}
                with self.subTest(final=final), patch.object(bench.subprocess, "Popen", return_value=nullcontext(proxy)):
                    with outcome, bench.relay(args, stats.parent, case, 45678, final_stats=captured):
                        self.assertEqual(captured, {})
                    self.assertEqual(captured, final if valid else {})

    def test_missing_or_inconsistent_connection_evidence_fails_closed(self):
        for opened, lifetime, measured in ((0, 0, 0), (1, 2, 1), (1, 1, 2), (1, 1, -1),
                                            (None, 1, 1), (1, None, 1), (1, 1, None),
                                            (True, 1, 1), (1, 1.0, 1), (1, 1, False)):
            with self.subTest(counts=(opened, lifetime, measured)), self.assertRaisesRegex(ValueError, "connection"):
                bench.guest_connections(dict(initial_connections=opened), dict(connections=measured),
                                        dict(connections=lifetime))


class GuestDriverTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.parent = Path(temporary.name)
        self.root = self.parent / "remotefiles-openssh.synthetic"
        (self.root / "files").mkdir(parents=True)
        self.tree = self.root / "files/avalanche"
        self.args = arguments("--guest-image", "ubuntu.img", "--loss-percent", "1", "--seed", "19", "--runs", "1")
        self.args.output = self.parent / "result.jsonl"
        self.args.arm = ["raw=" + str(self.parent)]
        self.binary = self.parent / bench.BUNDLE / "Contents/MacOS/AvalancheBenchmarks"
        self.binary.parent.mkdir(parents=True)
        self.binary.write_bytes(b"executable")
        self.lock = self.parent / "Package.resolved"
        self.lock.write_bytes((bench.ROOT / "Package.resolved").read_bytes())
        self.info = dict(schema=3, binarySHA256=bench.sha256(self.binary), pinsSHA256=bench.sha256(self.lock))
        self.receipt = self.parent / "build.json"
        self.receipt.write_text(json.dumps(self.info))
        scripts = self.parent / "scripts"
        scripts.mkdir()
        for name in ("benchmark_avalanche.py", "avalanche_fixtures.py", "avalanche_results.py", "latency_proxy.py",
                     "test-openssh.sh", "qemu_sftp_fixture.py", "qemu_packet_loss.py", "wait_for_log.py"):
            (scripts / name).write_text(name)
        checkout = patch.object(bench, "ROOT", self.parent)
        checkout.start()
        self.addCleanup(checkout.stop)
        self.vm = Mock(root=self.root, port=45678, environment={"REMOTEFILES_SFTP_PORT": "45678"},
                       server_version="guest OpenSSH", measure=self.measure)
        self.module = SimpleNamespace(guest=Mock(return_value=nullcontext(self.vm)), IMAGE_SHA256="image",
                                      DISK_BYTES=8 << 30, IMAGE_BYTES=209_584_128, SCRIPTS=scripts)
        self.host_free = 4 << 30
        self.profiles = []
        self.active = False
        self.drops = 1
        self.opened = self.lifetime = self.measured = 1
        self.vm.verify.side_effect = self.verify
        self.writes = []
        self.corrupt = None
        self.change = None

    @contextmanager
    def measure(self, **profile):
        self.profiles.append(profile)
        packets = {}
        self.active = True
        try:
            yield packets
        finally:
            self.active = False
            packets.update(profile, initial_connections=self.opened,
                           to_guest=dict(matched_frames=75, dropped_frames=self.drops),
                           from_guest=dict(matched_frames=25, dropped_frames=0))

    @contextmanager
    def relay(self, args, root, case, target, *, final_stats=None):
        yield "34567", None
        if final_stats is not None:
            self.assertTrue(self.active)
            final_stats.update(connections=self.lifetime)

    def verify(self, expected, *, writes):
        self.assertFalse(self.active)
        self.assertEqual(len(expected), 1)
        self.writes.append(writes)
        if self.corrupt == "remote":
            raise ValueError("Remote SHA-256 mismatch")

    def client(self, bundle, port, snapshot, timeout, environment):
        guest = self.args.guest_image is not None
        self.assertEqual(self.active, guest)
        self.assertEqual((port, environment), ("34567", self.vm.environment if guest else None))
        request = json.loads((self.root / "request.json").read_text())
        self.assertEqual(request["rtt"], 40)
        mode = request["mode"]
        source, = (self.tree / "source").iterdir()
        if mode == "download":
            queue = self.root / "client/queue"
            blob = queue / str(uuid4()).upper()
            blob.mkdir(parents=True)
            (blob / source.name).write_bytes(b"bad" if self.corrupt == "local" else source.read_bytes())
            (queue / "downloads.json").write_text(json.dumps(dict(items=[dict(id=blob.name, filename=source.name)])))
        if mode == "copy" or self.corrupt == "stray":
            (self.tree / "output" / source.name).write_bytes(source.read_bytes())
        if self.corrupt == "source":
            source.write_bytes(b"bad")
        if self.change:
            self.change.write_bytes(b"{}")
        data = dict(schema=3, settings={"width": 16}, browseMS=[], browseStarts=0, browseCompletions=0,
                    resources={"cpuMS": 2, "mainThreadCPUMS": 1},
                    times=dict(firstMS=1, wallMS=10, stateCheckMS=1, requestCaptureMS=10, sourceChannels=1))
        if request["browse"]:
            data.update(browseStarts=1, trailingBrowseMS=12, browseElapsedAtCutoffMS=5)
        if request["observe"]:
            counts = {"OPEN": 1, "CLOSE": 1, "READ" if mode == "download" else "WRITE": 1}
            if mode == "copy":
                counts = {"OPEN": 2, "CLOSE": 2, "HARDLINK": 1, "COPY-DATA": 1}
                data["copy"] = dict(fileOperations=1, serverSideCopies=1, bytesSent=0, bytesReceived=0)
            operations = {key: dict(count=count, outstanding=0, failed=0, eof=0,
                                    latencyHistogram=[count], totalLatencyUS=1000) for key, count in counts.items()}
            if self.corrupt == "close":
                operations["CLOSE"]["failed"] = 1
            data["requests"] = dict(total=sum(counts.values()), outstanding=0, maximumOutstanding=1, operations=operations)
            queue = "downloads" if mode == "download" else "transfers"
            data["persistence"] = {queue: dict(saves=1, writes=1, inFlight=0, encodingFailures=0, writeFailures=0,
                                               fallbackWrites=0, fallbackFailures=0, bytes=50, totalNS=150, encodingNS=75)}
        (self.root / "client/result.json").write_text(json.dumps(data))
        return dict(complete=True, connections=self.measured, client_to_server_bytes=100, server_to_client_bytes=200)

    def campaign(self):
        with patch.dict(sys.modules, qemu_sftp_fixture=self.module), patch.object(bench, "LAUNCHER_PARENT", self.parent), \
                patch.dict(os.environ, {"REMOTEFILES_SFTP_FIXTURE": str(self.root)}, clear=True), \
                patch.object(bench, "output", return_value="host"), \
                patch.object(bench.shutil, "disk_usage", return_value=SimpleNamespace(free=self.host_free)), \
                patch.object(bench, "relay", side_effect=self.relay) as relay, \
                patch.object(bench, "run_test", side_effect=self.client), redirect_stdout(io.StringIO()):
            bench.run(self.args)
        expected = (0, self.vm.port) if self.args.guest_image is not None else (40, None)
        for call in relay.call_args_list:
            self.assertEqual((call.args[2].rtt, call.args[3]), expected)
        return [json.loads(line) for line in self.args.output.read_text().splitlines()]

    def test_stage_once_per_case_and_preserve_v3_metrics_and_distinct_scopes(self):
        self.args.case.append("upload:1:3:wide:40:cold")
        self.args.runs = 2
        rows = self.campaign()
        self.module.guest.assert_called_once_with(Path("ubuntu.img"))
        budgets = bench.guest_storage(list(map(bench.Case.parse, self.args.case)), 2)
        self.assertEqual([call.args for call in self.vm.require_space.call_args_list],
                         [budgets[bench.Case.parse(case)] for case in self.args.case])
        self.assertEqual([call.kwargs["upload_only"] for call in self.vm.stage.call_args_list], [False, True])
        self.assertTrue(all(len(call.args[1]) == 100 for call in self.vm.stage.call_args_list))
        self.assertEqual(self.writes, [False, False, True, True])
        self.assertEqual(self.profiles, [dict(rtt_ms=40, loss_percent=1, seed=19)] * 4)
        self.assertEqual(rows[0]["persistence"]["downloads"]["writes"], 1)
        self.assertEqual(rows[2]["persistence"]["transfers"]["writes"], 1)
        for row in rows:
            self.assertEqual((row["schema"], row["label"], row["settings"]["width"]), (3, "raw", 16))
            self.assertEqual(row["build"], self.info)
            self.assertEqual(row["resources"]["cpuMS"], 2)
            self.assertEqual(row["times"]["sourceChannels"], 1)
            self.assertEqual(row["requestsPerFile"], 3)
            self.assertEqual(row["network"]["server_to_client_bytes"], 200)
            self.assertEqual(row["network"]["lifetimeConnections"], 1)
            self.assertEqual(row["guestPackets"]["initial_connections"], 1)
            self.assertEqual(row["guestPackets"]["observedLossPercent"], 1)
            self.assertTrue(row["verified"] and row["link"]["lossObserved"])
            self.assertFalse(row["link"]["guestInodeEvidence"])
            self.assertEqual(row["link"]["streamScope"], "readyToSettled")
            self.assertEqual(row["link"]["packetScope"], "wholeClientProcess")
            self.assertEqual(row["environment"]["sshd"], "guest OpenSSH")
            self.assertEqual(row["environment"]["guestImageSHA256"], "image")
            self.assertEqual(row["runnerSHA256"], bench.runner_digest(guest=True))
            self.assertNotEqual(row["runnerSHA256"], bench.runner_digest())
            self.assertGreaterEqual(row["verifyMS"], row["guestVerifyMS"])
        self.assertEqual([group["n"] for group in results.summarise([self.args.output])], [2, 2])

    def test_warm_control_counts_connections_opened_before_ready(self):
        self.args.case = ["download:1:3:wide:40:warm"]
        self.args.loss_percent = self.drops = self.measured = 0
        self.opened = self.lifetime = 2
        row, = self.campaign()
        self.assertTrue(row["verified"])
        self.assertEqual(row["network"]["connections"], 0)
        self.assertEqual(row["network"]["lifetimeConnections"], 2)
        self.assertEqual(row["guestPackets"]["initial_connections"], 2)
        self.assertFalse(row["link"]["lossObserved"])

    def test_extra_guest_connection_cannot_supply_the_samples_only_drop(self):
        self.opened = 2
        with self.assertRaisesRegex(ValueError, "2 openings, 1 relay lifetime"):
            self.campaign()
        self.vm.verify.assert_not_called()
        self.assertFalse(json.loads(self.args.output.read_text())["verified"])

    def test_local_copy_preserves_copy_path_and_has_no_guest_metadata_or_dependencies(self):
        self.args.guest_image = self.args.loss_percent = None
        self.args.inside = True
        self.args.case = ["copy:1:3:wide:40:cold"]
        for name in ("qemu_sftp_fixture.py", "qemu_packet_loss.py", "wait_for_log.py"):
            (self.module.SCRIPTS / name).unlink()
        row, = self.campaign()
        self.module.guest.assert_not_called()
        self.assertEqual(row["copyPath"], "copy-data")
        self.assertNotIn("guestPackets", row)
        self.assertNotIn("lifetimeConnections", row["network"])
        self.assertNotIn("lossPercent", row["link"])
        self.assertEqual(row["runnerSHA256"], bench.runner_digest())

    def test_unsupported_guest_modes_rejected_before_boot_even_after_a_valid_case(self):
        for mode in ("copy", "cross", "selection", "walk", "pipeget", "pipeput"):
            self.args.case = ["download:1:3:wide:40:cold", mode + ":1:3:wide:40:cold"]
            with self.subTest(mode=mode), self.assertRaisesRegex(ValueError, "only download and upload"):
                self.campaign()
        self.module.guest.assert_not_called()

    def test_equivalent_case_file_is_rejected_before_boot(self):
        menu = self.parent / "cases"
        menu.write_text("download:01:03:wide:040:cold\n")
        self.args.case_file = [menu]
        with self.assertRaisesRegex(ValueError, "distinct workloads"):
            self.campaign()
        self.module.guest.assert_not_called()

    def test_unsupported_case_cannot_leave_an_incomplete_guest_menu(self):
        self.args.case.append("download:101:3:wide:40:cold")
        with self.assertRaisesRegex(ValueError, "Unsupported guest workload"):
            self.campaign()
        self.module.guest.assert_not_called()

    def test_remaining_storage_counts_staged_downloads_once_and_each_upload_output(self):
        download = bench.Case.parse("download:100:8192:wide:40:cold")
        upload = bench.Case.parse("upload:100:8192:wide:40:cold")
        estimates = bench.guest_storage([download, upload], 6)
        total_bytes, total_inodes = estimates[download]
        last_bytes, last_inodes = estimates[upload]
        self.assertEqual(last_inodes, 1024 + 5 + 100 + 6 + 6 * upload.count)
        self.assertEqual(last_bytes, (512 << 20) + 6 * upload.payload() + (last_inodes - 1024) * (64 << 10))
        self.assertEqual(total_inodes - last_inodes, 5 + 100 + 6 + download.count)
        self.assertEqual(total_bytes - last_bytes, download.payload() + (total_inodes - last_inodes) * (64 << 10))

    def test_reject_impossible_campaigns_without_generating_files_or_booting(self):
        self.host_free = 7 << 30
        self.args.arm.append("candidate=" + str(self.parent))
        self.args.runs = 3
        for size, error in ((16777216, "virtual disk"), (8388608, "host space")):
            self.args.case = [f"upload:100:{size}:wide:40:cold"]
            self.assertLess(bench.Case.parse(self.args.case[0]).required_space(), self.host_free)
            with self.subTest(size=size), patch.object(bench.fixtures, "generate") as generate, \
                    self.assertRaisesRegex(OSError, error):
                self.campaign()
            generate.assert_not_called()
        self.module.guest.assert_not_called()

    def test_actual_guest_capacity_must_pass_before_creating_any_tree(self):
        self.vm.require_space.side_effect = OSError("Insufficient guest space")
        with patch.object(bench.fixtures, "generate") as generate, self.assertRaisesRegex(OSError, "guest space"):
            self.campaign()
        generate.assert_not_called()
        self.vm.stage.assert_not_called()
        self.assertFalse(json.loads(self.args.output.read_text())["verified"])

    def test_low_space_before_second_case_invalidates_the_whole_campaign(self):
        self.args.case.append("upload:1:3:wide:40:cold")
        self.vm.require_space.side_effect = [None, OSError("Insufficient guest space")]
        with self.assertRaisesRegex(OSError, "guest space"):
            self.campaign()
        self.assertEqual(self.vm.stage.call_count, 1)
        self.assertEqual(self.writes, [False])
        self.assertFalse(json.loads(self.args.output.read_text())["verified"])

    def test_guest_helper_changes_are_checked_before_and_after_each_launch(self):
        arm = bench.arms(self.args.arm, None)["raw"]
        runner = bench.runner_digest(guest=True)
        ordinary = bench.runner_digest()
        for filename in ("qemu_sftp_fixture.py", "qemu_packet_loss.py", "wait_for_log.py"):
            target = self.module.SCRIPTS / filename
            with self.subTest(filename=filename), self.assertRaisesRegex(ValueError, "launcher inputs changed"):
                with bench.checked_launch(arm, runner, guest=True):
                    target.write_text("updated")
            with self.assertRaisesRegex(ValueError, "launcher inputs changed"), bench.checked_launch(arm, runner, guest=True):
                self.fail("Started a sample with stale guest helpers")
            self.assertEqual(bench.runner_digest(), ordinary)
            target.write_text(filename)

    def test_changed_binary_prevents_emission_of_verified_guest_results(self):
        self.change = self.binary
        with self.assertRaisesRegex(ValueError, "arm changed"):
            self.campaign()
        self.assertFalse(json.loads(self.args.output.read_text())["verified"])

    def test_changed_pins_invalidate_the_active_guest_sample(self):
        self.change = self.lock
        with self.assertRaisesRegex(ValueError, "Package.resolved changed"):
            self.campaign()
        self.assertFalse(json.loads(self.args.output.read_text())["verified"])

    def test_mismatched_arm_pins_rejected_before_boot(self):
        self.receipt.write_text(json.dumps(dict(self.info, pinsSHA256="other")))
        with self.assertRaisesRegex(ValueError, "Package.resolved"):
            self.campaign()
        self.module.guest.assert_not_called()

    def test_guest_helper_outside_the_hashed_checkout_is_rejected_before_boot(self):
        self.module.SCRIPTS = self.parent / "another-checkout/scripts"
        with self.assertRaisesRegex(ValueError, "benchmark checkout"):
            self.campaign()
        self.module.guest.assert_not_called()

    def test_zero_loss_guest_control_still_uses_the_frame_filter_and_real_rtt(self):
        self.drops = self.args.loss_percent = 0
        row, = self.campaign()
        self.assertEqual(self.profiles, [dict(rtt_ms=40, loss_percent=0, seed=19)])
        self.assertEqual(row["link"]["transport"], "qemuGuestTCP")
        self.assertFalse(row["link"]["lossObserved"])
        self.assertEqual(row["guestPackets"]["observedLossPercent"], 0)

    def test_no_counters_suppresses_derived_stream_costs(self):
        self.args.no_counters = True
        self.args.mbit = 20
        row, = self.campaign()
        self.assertFalse(row["network"]["complete"])
        self.assertNotIn("overheadBytes", row)
        self.assertNotIn("payloadUtilisation", row)

    def test_competing_browser_tail_and_window_label_survive(self):
        self.args.browse = True
        self.args.window = ["16"]
        row, = self.campaign()
        self.assertEqual(row["label"], "raw@16")
        self.assertEqual(row["requestScope"], "with-browser")
        self.assertTrue(row["browseNoCompletions"])
        self.assertEqual(row["trailingBrowseMS"], 12)

    def test_positive_target_without_observed_drops_is_explicit(self):
        self.drops = 0
        row, = self.campaign()
        self.assertEqual(row["link"]["lossPercent"], 1)
        self.assertFalse(row["link"]["lossObserved"])

    def test_unexpected_control_drops_invalidate_the_sample(self):
        self.args.loss_percent = 0
        with self.assertRaisesRegex(ValueError, "Unexpected drops"):
            self.campaign()
        self.assertFalse(json.loads(self.args.output.read_text())["verified"])

    def assert_rejected(self, corrupt, mode):
        self.corrupt = corrupt
        self.args.case = [mode + ":1:3:wide:40:cold"]
        with self.assertRaises(ValueError):
            self.campaign()
        self.assertFalse(json.loads(self.args.output.read_text())["verified"])

    def test_failed_close_invalidates_a_verified_manifest(self):
        self.assert_rejected("close", "download")

    def test_remote_upload_mismatch(self):
        self.assert_rejected("remote", "upload")

    def test_changed_guest_source_invalidates_a_correct_local_download(self):
        self.assert_rejected("remote", "download")

    def test_stray_host_copy_cannot_pass_as_guest_upload(self):
        self.assert_rejected("stray", "upload")

    def test_local_download_mismatch(self):
        self.assert_rejected("local", "download")

    def test_changed_local_upload_source(self):
        self.assert_rejected("source", "upload")

    def test_failed_shutdown_invalidates_previously_checked_rows(self):
        @contextmanager
        def fail():
            yield self.vm
            self.assertFalse(self.args.output.exists())
            raise RuntimeError("filter failed")

        self.module.guest.return_value = fail()
        with self.assertRaisesRegex(RuntimeError, "filter failed"):
            self.campaign()
        row = json.loads(self.args.output.read_text())
        self.assertFalse(row["verified"])
        self.assertIn("filter failed", row["error"])
        with self.assertRaisesRegex(ValueError, "Unverified"):
            list(results.summarise([self.args.output]))

    def test_failed_final_copy_does_not_publish_the_first_verified_arm(self):
        self.args.arm.append("candidate=" + str(self.parent))

        def interrupt(source, destination):
            row = source.readline()
            self.assertTrue(json.loads(row)["verified"])
            self.assertTrue(source.readline())
            destination.write(row)
            destination.flush()
            self.assertFalse(self.args.output.exists())
            raise SystemExit(143)

        with patch.object(bench.shutil, "copyfileobj", side_effect=interrupt), self.assertRaises(SystemExit) as failure:
            self.campaign()
        self.assertEqual(failure.exception.code, 143)
        self.assertFalse(self.args.output.exists())
        self.assertEqual(list(self.parent.glob(".avalanche-pending-*")), [])

    def test_refuse_existing_output_before_boot_and_never_clobber_racing_writer(self):
        self.args.output.write_text("previous")
        with self.assertRaisesRegex(FileExistsError, "fresh"):
            self.campaign()
        self.module.guest.assert_not_called()
        self.assertEqual(self.args.output.read_text(), "previous")
        self.args.output.unlink()
        with self.assertRaises(FileExistsError), bench.publish_guest(self.args.output) as pending:
            pending.write("new")
            self.args.output.write_text("competing writer")
        self.assertEqual(self.args.output.read_text(), "competing writer")

    def test_summary_requires_every_planned_arm_case_and_repetition(self):
        self.args.arm.append("candidate=" + str(self.parent))
        self.args.case.append("upload:1:3:wide:40:cold")
        self.args.runs = 2
        rows = self.campaign()
        self.assertEqual(len(rows), 8)
        self.assertEqual([group["n"] for group in results.summarise([self.args.output])], [2] * 4)
        duplicate = dict(rows[0], started="different", position=2)
        del duplicate["guestPlan"]
        for partial in (rows[:1], rows[1:], rows[:-1], rows[:4], [rows[0], duplicate, *rows[2:]]):
            self.args.output.write_text("".join(json.dumps(row) + "\n" for row in partial))
            with self.subTest(size=len(partial)), self.assertRaisesRegex(ValueError, "Incomplete guest campaign"):
                list(results.summarise([self.args.output]))
