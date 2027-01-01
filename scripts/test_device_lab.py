#!/usr/bin/env python3
"""Device lab regressions: fault proxy behaviour on loopback, device parsing, result checks and snapshot
rewrites. No device, Xcode, sshd or Tailscale needed."""
import asyncio
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parent))
import device_lab_proxy as proxy  # noqa: E402

spec = importlib.util.spec_from_file_location("device_lab", Path(__file__).with_name("device-lab.py"))
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class GateGrammarTests(unittest.TestCase):
    def test_accepts_the_device_suites_commands(self):
        self.assertEqual(proxy.parse_command("22360 shape 0ms 0ms 0% 8mbit", {22360}),
                         (22360, "shape", {"delay_ms": 0, "jitter_ms": 0, "rate_bps": 8_000_000}))
        self.assertEqual(proxy.parse_command("22360 shape 150ms 20ms 0% none", {22360})[2]["rate_bps"], None)
        for action in ("blackhole", "restore", "clear", "reset"):
            self.assertEqual(proxy.parse_command(f"22362 {action}", {22360, 22362}), (22362, action, None))

    def test_refuses_anything_else(self):
        for line in ("22360 shape 0ms 0ms 2% 8mbit", "22999 clear", "22360 clear now", "22360 shell", "ls /",
                     "22360 shape 1s 0ms 0% none", "22360", "", "22360 shape 0ms 0ms 0% 8mbit; rm -rf /"):
            with self.assertRaises(proxy.FaultError, msg=line):
                proxy.parse_command(line, {22360})

    def test_gate_rejects_before_contacting_the_proxy(self):
        with tempfile.TemporaryDirectory() as directory:
            env = dict(os.environ, SSH_ORIGINAL_COMMAND="22360 shape 0ms 0ms 5% none")
            result = subprocess.run([sys.executable, "-B", str(Path(proxy.__file__)), "gate", "--control",
                                     str(Path(directory) / "missing.sock"), "--ports", "22360"], env=env,
                                    capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 2)
        self.assertIn("packet loss", result.stderr)


class ProxyBehaviourTests(unittest.TestCase):
    """A real proxy in front of a loopback server that streams on request."""

    def run_scenario(self, scenario):
        async def main():
            self.dials, self.peers = 0, []

            async def server(reader, writer):
                self.dials += 1
                self.peers.append(writer)
                with contextlib.suppress(ConnectionError):
                    while True:
                        line = await reader.readline()
                        if not line:
                            break
                        writer.write(b"x" * int(line))
                        await writer.drain()
                writer.close()

            target = await asyncio.start_server(server, "127.0.0.1", 0)
            target_port = target.sockets[0].getsockname()[1]
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                listen_port = probe.getsockname()[1]
            with tempfile.TemporaryDirectory() as directory:
                control = str(Path(directory) / "proxy.sock")
                serving = asyncio.ensure_future(proxy.serve(control, [("127.0.0.1", listen_port, "127.0.0.1", target_port)]))
                for _ in range(100):
                    if os.path.exists(control):
                        break
                    await asyncio.sleep(0.02)

                async def fault(line):
                    return await asyncio.get_running_loop().run_in_executor(None, proxy.send, control, f"{listen_port} {line}")

                self.ports = {control: listen_port}
                reader, writer = await asyncio.open_connection("127.0.0.1", listen_port)
                await asyncio.sleep(0.1)
                self.dials = 0
                try:
                    return await scenario(reader, writer, fault, control)
                finally:
                    writer.close()
                    serving.cancel()
                    target.close()
                    with contextlib.suppress(BaseException):
                        await serving
        return asyncio.run(asyncio.wait_for(main(), 60))

    def listen_port(self, control):
        return self.ports[control]

    @staticmethod
    async def fetch(reader, writer, size):
        started = time.monotonic()
        writer.write(f"{size}\n".encode())
        await writer.drain()
        await reader.readexactly(size)
        return time.monotonic() - started

    def test_delay_applies_to_replies(self):
        async def scenario(reader, writer, fault, control):
            plain = await self.fetch(reader, writer, 100)
            self.assertTrue((await fault("shape 300ms 0ms 0% none")).startswith("ok"))
            delayed = await self.fetch(reader, writer, 100)
            return plain, delayed
        plain, delayed = self.run_scenario(scenario)
        self.assertGreaterEqual(delayed, 0.29)
        self.assertLess(plain, delayed)

    def test_rate_paces_replies(self):
        async def scenario(reader, writer, fault, control):
            await fault("shape 0ms 0ms 0% 8mbit")  # 1 MB/s
            return await self.fetch(reader, writer, 1_000_000)
        self.assertGreaterEqual(self.run_scenario(scenario), 0.8)

    def test_blackhole_holds_bytes_until_restore(self):
        async def scenario(reader, writer, fault, control):
            await fault("blackhole")
            writer.write(b"1000\n")
            await writer.drain()
            with self.assertRaises(asyncio.TimeoutError):
                await asyncio.wait_for(reader.readexactly(1000), 0.5)
            status = json.loads(await asyncio.get_running_loop().run_in_executor(None, proxy.send, control, "status"))
            await fault("restore")
            return await asyncio.wait_for(reader.readexactly(1000), 10), status
        data, status = self.run_scenario(scenario)
        self.assertEqual(len(data), 1000)
        self.assertTrue(next(iter(status.values()))["blackhole"])

    def test_forget_silences_open_connections_and_not_new_ones(self):
        async def scenario(reader, writer, fault, control):
            await self.fetch(reader, writer, 10)
            await fault("forget")
            writer.write(b"10\n")
            await writer.drain()
            with self.assertRaises(asyncio.TimeoutError):
                await asyncio.wait_for(reader.read(10), 0.5)
            later = await asyncio.open_connection("127.0.0.1", self.listen_port(control))
            await asyncio.wait_for(self.fetch(*later, 1000), 5)
            await fault("clear")
            with self.assertRaises(asyncio.TimeoutError):
                await asyncio.wait_for(reader.read(10), 0.5)
            later[1].close()
        self.run_scenario(scenario)

    def test_a_server_ending_a_forgotten_connection_is_hidden_and_logged(self):
        endings = {"EOF": lambda writer: writer.close(), "reset": proxy.reset}
        for how, end in endings.items():
            # Afterwards, and while the ending is already on its way to the phone.
            for ends_first in (False, True):
                async def scenario(reader, writer, fault, control):
                    await self.fetch(reader, writer, 10)
                    if ends_first:
                        await fault("shape 500ms 0ms 0% none")
                        writer.write(b"10\n")
                        await writer.drain()
                        await asyncio.sleep(0.1)
                        end(self.peers[0])
                        await asyncio.sleep(0.1)
                    await fault("forget")
                    if not ends_first:
                        end(self.peers[0])
                    with self.assertRaises(asyncio.TimeoutError):
                        await asyncio.wait_for(reader.read(10), 1)
                with self.subTest(how=how, ends_first=ends_first), contextlib.redirect_stdout(io.StringIO()) as output:
                    self.run_scenario(scenario)
                events = [line.split(" ", 2)[2] for line in output.getvalue().splitlines() if line[:1].isdigit()]
                ending = f"#1 server {how}" + ("" if ends_first else " hidden")
                expected = [ending, "fault forget"] if ends_first else ["fault forget", ending]
                self.assertEqual([event for event in events if event in expected], expected, events)
                self.assertEqual(events[0], "#1 opened")

    @contextlib.asynccontextmanager
    async def relayed(self):
        """One connection through `handle`: its faults, and the phone's and the server's (reader, writer)."""
        faults, accepted = proxy.Faults(), asyncio.get_running_loop().create_future()
        faults.log = lambda event: None

        async def server(reader, writer):
            accepted.set_result((reader, writer))
        target = await asyncio.start_server(server, "127.0.0.1", 0)
        front = await asyncio.start_server(
            lambda reader, writer: proxy.handle(reader, writer, target.sockets[0].getsockname()[:2], faults), "127.0.0.1", 0)
        phone = await asyncio.open_connection(*front.sockets[0].getsockname()[:2])
        backend = await asyncio.wait_for(accepted, 5)
        try:
            yield faults, phone, backend
        finally:
            for writer in (phone[1], backend[1]):
                writer.close()
            for task in list(faults.handlers):
                task.cancel()
            front.close()
            target.close()

    @staticmethod
    async def left(faults):
        """Clients, sockets and handlers still held once the handlers have had time to finish."""
        if faults.handlers:
            await asyncio.wait(list(faults.handlers), timeout=1)
        return faults.clients, len(faults.connections), len(faults.handlers)

    @staticmethod
    async def seen(reader, seconds=0.3):
        """What the phone notices: bytes, an ending, or None."""
        try:
            return await asyncio.wait_for(reader.read(10), seconds) or "EOF"
        except asyncio.TimeoutError:
            return None
        except ConnectionError:
            return "reset"

    def test_a_forgotten_connection_is_released_once_both_sides_have_ended(self):
        endings = {"EOF": lambda writer: writer.close(), "reset": proxy.reset}
        orders = {"phone, forget, server": "pfs", "forget, phone, server": "fps", "forget, server, phone": "fsp",
                  "server still queued, forget, phone": "qfp", "server still queued, phone, forget": "qpf"}

        async def scenario(order, phone_ends, server_ends):
            async with self.relayed() as (faults, phone, server):
                noticed = None
                for step in orders[order]:
                    if step == "p":
                        endings[phone_ends](phone[1])
                    elif step == "f":
                        faults.apply("forget", None)
                    else:
                        if step == "q":
                            faults.delay = 0.3
                            server[1].write(b"late")
                            await asyncio.sleep(0.05)
                        endings[server_ends](server[1])
                    await asyncio.sleep(0.05)
                    if step == "s" and order.endswith("phone") or step == "f" and orders[order] == "qfp":
                        noticed = await self.seen(phone[0], 0.6)
                        self.assertEqual(faults.clients, 1, "held until the phone ends")
                return noticed, await self.left(faults)

        async def main():
            cases = [(order, a, b) for order in orders for a in endings for b in endings]
            return dict(zip(cases, await asyncio.gather(*(scenario(*case) for case in cases))))
        for case, result in asyncio.run(main()).items():
            with self.subTest(case):
                self.assertEqual(result, (None, (0, 0, 0)))

    def test_either_side_of_an_ordinary_connection_can_go_on_after_the_other_ends(self):
        async def scenario(phone_first):
            async with self.relayed() as (faults, phone, server):
                first, second = (phone, server) if phone_first else (server, phone)
                first[1].write_eof()
                self.assertEqual(await asyncio.wait_for(second[0].read(), 1), b"")
                for _ in range(2):
                    second[1].write(b"more")
                    self.assertEqual(await asyncio.wait_for(first[0].readexactly(4), 1), b"more")
                    await asyncio.sleep(0.05)
                self.assertEqual(faults.clients, 1)
                second[1].write_eof()
                self.assertEqual(await asyncio.wait_for(first[0].read(), 1), b"")
                return await self.left(faults)
        for phone_first in (True, False):
            with self.subTest(phone_first=phone_first):
                self.assertEqual(asyncio.run(scenario(phone_first)), (0, 0, 0))

    def test_faults_still_apply_to_a_forgotten_connection_its_server_has_ended(self):
        async def scenario(action):
            async with self.relayed() as (faults, phone, server):
                faults.apply("forget", None)
                if action != "reset":
                    faults.apply("blackhole", None)
                server[1].close()
                self.assertIsNone(await self.seen(phone[0]))
                faults.apply(action, None)
                noticed = await self.seen(phone[0])
                phone[1].close()
                return noticed, await self.left(faults)
        for action, noticed in (("reset", "reset"), ("restore", None), ("clear", None)):
            with self.subTest(action):
                self.assertEqual(asyncio.run(scenario(action)), (noticed, (0, 0, 0)))

    def test_reset_ends_open_connections(self):
        async def scenario(reader, writer, fault, control):
            await self.fetch(reader, writer, 10)
            await fault("reset")
            data = await asyncio.wait_for(reader.read(10), 5)
            return data
        with contextlib.suppress(ConnectionError):
            self.assertEqual(self.run_scenario(scenario), b"")

    def test_reset_ends_connections_held_by_a_blackhole_without_dialling_later(self):
        async def scenario(reader, writer, fault, control):
            await fault("blackhole")
            extra_reader, extra_writer = await asyncio.open_connection("127.0.0.1", self.listen_port(control))
            await asyncio.sleep(0.2)
            await fault("reset")
            await asyncio.sleep(0.2)
            await fault("restore")
            await asyncio.sleep(0.2)
            status = json.loads(await asyncio.get_running_loop().run_in_executor(None, proxy.send, control, "status"))
            extra_writer.close()
            return next(iter(status.values()))["connections"], self.dials
        connections, dials = self.run_scenario(scenario)
        self.assertEqual(connections, 0)
        self.assertEqual(dials, 0, "a reset connection must not reach the server after restore")

    def test_clear_removes_shaping_and_blackhole(self):
        async def scenario(reader, writer, fault, control):
            await fault("shape 500ms 0ms 0% 1mbit")
            await fault("blackhole")
            await fault("clear")
            return await self.fetch(reader, writer, 1000)
        self.assertLess(self.run_scenario(scenario), 0.4)


LISTING = {"devices": [
    {"identifier": "WATCH", "connectionProperties": {"pairingState": "paired", "tunnelState": "unavailable"},
     "deviceProperties": {"name": "Watch"}, "hardwareProperties": {"deviceType": "appleWatch", "platform": "watchOS", "udid": "W"}},
    {"identifier": "CORE-1", "connectionProperties": {"pairingState": "paired", "tunnelState": "disconnected", "transportType": "localNetwork"},
     "deviceProperties": {"name": "Test iPhone", "osVersionNumber": "27.2.1", "developerModeStatus": "enabled", "osBuildUpdate": "24B156"},
     "hardwareProperties": {"deviceType": "iPhone", "platform": "iOS", "udid": "00008150-TEST", "marketingName": "iPhone 17 Pro"}},
    {"identifier": "SIM", "connectionProperties": {"pairingState": "paired", "tunnelState": "disconnected"},
     "deviceProperties": {"name": "iPad Simulator"}, "hardwareProperties": {"deviceType": "iPad", "reality": "simulated", "udid": "S"}},
]}


class DeviceTests(unittest.TestCase):
    def test_only_paired_phones_and_tablets_count(self):
        devices = lab.physical_devices(LISTING)
        self.assertEqual([d["udid"] for d in devices], ["00008150-TEST"])
        self.assertEqual(devices[0]["tunnel"], "disconnected")

    def test_an_idle_wireless_tunnel_is_selectable_and_unavailable_is_not(self):
        with patch.object(lab, "devicectl", return_value=LISTING):
            self.assertEqual(lab.resolve_device()["udid"], "00008150-TEST")
            self.assertEqual(lab.resolve_device("iphone")["name"], "Test iPhone")
            with self.assertRaises(lab.LabError):
                lab.resolve_device("iPad")

    def test_locked_device_needs_a_person(self):
        device = lab.physical_devices(LISTING)[0]
        with patch.object(lab, "lock_state", return_value={"passcodeRequired": True}):
            problems = lab.readiness(device)
        self.assertEqual(len(problems), 1)
        self.assertIn("HUMAN: unlock", problems[0][0])
        unreachable = dict(device, tunnel="unavailable")
        self.assertIn("not reachable", lab.readiness(unreachable)[0][0])

    @patch.dict(os.environ, REMOTEFILES_LAB_PEER="", REMOTEFILES_LAB_PEER_UDID="")
    def test_tailnet_peer_matches_the_magicdns_name_ios_reports(self):
        status = {"Peer": {"a": {"HostName": "localhost", "DNSName": "test-iphone.example.ts.net.", "OS": "iOS"},
                           "b": {"HostName": "test-ipad", "DNSName": "test-ipad.example.ts.net.", "OS": "iOS"}}}
        device = lab.physical_devices(LISTING)[0]
        self.assertEqual(lab.tailnet_peer(status, device)["DNSName"], "test-iphone.example.ts.net.")
        self.assertEqual(lab.tailnet_peer(status, dict(device, type="iPad"))["HostName"], "test-ipad")


class ProcessTests(unittest.TestCase):
    def test_a_reused_pid_is_not_the_fixtures(self):
        with patch.object(lab, "run", return_value=subprocess.CompletedProcess([], 0, "Mon Dec  7 04:00:00 2026 vim /lab/server/notes\n", "")):
            self.assertFalse(lab.process_alive(1, "/lab/server", None), "no recorded start time, nothing is the lab's")
            self.assertFalse(lab.process_alive(1, "/lab/server", "Mon Dec  7 03:00:00 2026"))
            self.assertTrue(lab.process_alive(1, "/lab/server", "Mon Dec  7 04:00:00 2026"))

    def test_a_finished_cut_watcher_never_acts(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "proxy", side_effect=AssertionError("no fault after the test ended")):
            records = []
            cut = lab.TransferCut(22360, lambda *item: records.append(item))
            cut.start()
            cut.finish()
            self.assertFalse(cut.is_alive())
            self.assertIn("not made", records[-1][1])

    def test_a_cut_is_restored_when_its_test_ends_early(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)):
            inbox = Path(directory) / "server/files/transfer/inbox"
            inbox.mkdir(parents=True)
            (inbox / ".rf-upload-x.part").write_bytes(b"\0" * lab.TRANSFER_CUT_AT)
            sent = []
            with patch.object(lab, "proxy", side_effect=lambda line: sent.append(line) or "ok"):
                cut = lab.TransferCut(22360, lambda *item: None)
                cut.start()
                for _ in range(100):
                    if len(sent) >= 2:
                        break
                    time.sleep(0.05)
                cut.finish()
            self.assertEqual(sent, ["22360 blackhole", "22360 reset", "22360 restore"])

    def test_a_cut_is_restored_even_when_the_reset_fails(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)):
            inbox = Path(directory) / "server/files/transfer/inbox"
            inbox.mkdir(parents=True)
            (inbox / ".rf-upload-x.part").write_bytes(b"\0" * lab.TRANSFER_CUT_AT)
            sent = []

            def fake(line):
                sent.append(line)
                if line.endswith("reset"):
                    raise lab.LabError("proxy refused")
                return "ok"
            with patch.object(lab, "proxy", side_effect=fake):
                cut = lab.TransferCut(22360, lambda *item: None)
                cut.start()
                cut.join(10)
            self.assertEqual(sent, ["22360 blackhole", "22360 reset", "22360 restore"])

    def test_proxy_errors_are_not_mistaken_for_success(self):
        failing = subprocess.CompletedProcess([], 0, "error: denied port 1\n", "")
        with patch.object(lab, "run", return_value=failing), self.assertRaisesRegex(lab.LabError, "denied port"):
            lab.proxy("1 clear")
        with patch.object(lab, "run", return_value=failing):
            self.assertEqual(lab.proxy("status", check=False), "error: denied port 1")


class DevicectlTests(unittest.TestCase):
    def test_options_stay_before_the_launched_apps_arguments(self):
        calls = []

        def fake_run(command, **_):
            calls.append(command)
            Path(command[command.index("-j") + 1]).write_text(json.dumps({"result": {"process": {"processIdentifier": 7}}}))
            return subprocess.CompletedProcess(command, 0, "", "")
        with patch.object(lab, "run", fake_run):
            result = lab.devicectl("device", "process", "launch", "dev.iris.RemoteFilesLab", "--", "--demo")
        self.assertEqual(result["process"]["processIdentifier"], 7)
        command = calls[0]
        self.assertLess(command.index("-j"), command.index("--"))
        self.assertEqual(command[-2:], ["--", "--demo"])

    def test_failures_report_devicectls_own_reason(self):
        def fake_run(command, **_):
            Path(command[command.index("-j") + 1]).write_text(json.dumps(
                {"error": {"userInfo": {"NSLocalizedDescription": {"string": "not supported by this device."}}}}))
            return subprocess.CompletedProcess(command, 1, "", "")
        with patch.object(lab, "run", fake_run), self.assertRaisesRegex(lab.LabError, "not supported by this device"):
            lab.devicectl("device", "capture", "screen-record")


class ResultTests(unittest.TestCase):
    LOG = """Test Case '-[RemoteFilesTests.DeviceChannelAcceptanceTests testCancellationOnThePhone]' passed (12.512 seconds).
Test Case '-[RemoteFilesTests.DeviceChannelAcceptanceTests testOutagesOnThePhonesSocket]' failed (40.000 seconds).
Test Case '-[RemoteFilesUITests.RealServerUITests testPreparePublicIdentity]' skipped (0.100 seconds).
"""

    def test_outcomes_and_missing_targets(self):
        results = lab.outcomes(self.LOG)
        self.assertEqual(results["RemoteFilesTests/DeviceChannelAcceptanceTests/testOutagesOnThePhonesSocket"]["status"], "failed")
        self.assertEqual(lab.missing_targets(["RemoteFilesTests/DeviceChannelAcceptanceTests",
                                              "RemoteFilesTests/DeviceChannelAcceptanceTests/testCancellationOnThePhone"], results), [])
        self.assertEqual(lab.missing_targets(["RemoteFilesUITests/RemoteFilesUITests",
                                              "RemoteFilesTests/DeviceChannelAcceptanceTests/testOneChannelServerOnThePhone"], results),
                         ["RemoteFilesUITests/RemoteFilesUITests", "RemoteFilesTests/DeviceChannelAcceptanceTests/testOneChannelServerOnThePhone"])
        self.assertEqual(lab.missing_targets(["RemoteFilesTests/DeviceChannel"], results), ["RemoteFilesTests/DeviceChannel"])
        # A selection that only skipped proves nothing.
        self.assertEqual(lab.missing_targets(["RemoteFilesUITests/RealServerUITests/testPreparePublicIdentity"], results),
                         ["RemoteFilesUITests/RealServerUITests/testPreparePublicIdentity"])


class SnapshotTests(unittest.TestCase):
    def test_idle_timer_attaches_to_each_foreground_app_in_the_lab_snapshot(self):
        entries = ["App/RemoteFilesApp.swift", "App/RemoteFilesTestHost.swift",
                   "Tests/VoiceOverFixtures/RemoteFilesAccessibilityApp.swift"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in entries + ["Tests/DeviceLab/DeviceLabIdleTimer.swift"]:
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_bytes((lab.ROOT / name).read_bytes())
            self.assertCountEqual(lab.add_lab_idle_timer(root), entries)
            for name in entries:
                text = (root / name).read_text()
                self.assertEqual(text.count("DeviceLabIdleTimer.shared"), 1, name)
                self.assertIn("class DeviceLabIdleTimer", text)
            (root / entries[0]).write_text("// entry point moved")
            with self.assertRaisesRegex(lab.LabError, "RemoteFilesApp.swift"):
                lab.add_lab_idle_timer(root)

    def make_tree(self, root):
        (root / "RemoteFiles.xcodeproj").mkdir()
        (root / "App").mkdir()
        (root / "Sources/RemoteFilesUI").mkdir(parents=True)
        (root / "RemoteFiles.xcodeproj/project.pbxproj").write_text(
            "PRODUCT_BUNDLE_IDENTIFIER = dev.iris.RemoteFiles; PRODUCT_BUNDLE_IDENTIFIER = dev.iris.RemoteFilesTests; "
            "INFOPLIST_KEY_CFBundleDisplayName = RemoteFiles; CURRENT_PROJECT_VERSION = 1;")
        (root / "App/Info.plist").write_bytes(plistlib.dumps({"BGTaskSchedulerPermittedIdentifiers": ["dev.iris.RemoteFiles.download.*"]}))
        (root / "Sources/RemoteFilesUI/Downloads.swift").write_text('let id = "dev.iris.RemoteFiles.download." + uuid')

    def test_lab_bundle_rewrites_every_identifier_consistently(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.make_tree(root)
            changed = lab.lab_rewrites(root, lab.LAB_BUNDLE, 1765000000)
            project = (root / "RemoteFiles.xcodeproj/project.pbxproj").read_text()
            self.assertIn("= dev.iris.RemoteFilesLab;", project)
            self.assertIn("= dev.iris.RemoteFilesLabTests;", project)
            self.assertIn('CFBundleDisplayName = "RF Lab";', project)
            self.assertIn("CURRENT_PROJECT_VERSION = 1765000000;", project)
            # Background task identifiers must keep the bundle ID as their prefix.
            info = plistlib.loads((root / "App/Info.plist").read_bytes())
            self.assertEqual(info["BGTaskSchedulerPermittedIdentifiers"], ["dev.iris.RemoteFilesLab.download.*"])
            self.assertTrue(info["UIFileSharingEnabled"], "the lab app lists its Documents folder in Files")
            self.assertIn('"dev.iris.RemoteFilesLab.download."', (root / "Sources/RemoteFilesUI/Downloads.swift").read_text())
            self.assertEqual(len(changed), 3)

    def test_production_bundle_changes_only_the_build_number(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.make_tree(root)
            self.assertEqual(lab.lab_rewrites(root, lab.PRODUCTION_BUNDLE, 7), ["RemoteFiles.xcodeproj/project.pbxproj"])
            self.assertNotIn("UIFileSharingEnabled", plistlib.loads((root / "App/Info.plist").read_bytes()))
            project = (root / "RemoteFiles.xcodeproj/project.pbxproj").read_text()
            self.assertIn("= dev.iris.RemoteFiles;", project)
            self.assertIn("DisplayName = RemoteFiles;", project)


class FixtureAndStateTests(unittest.TestCase):
    def test_fixture_matches_what_the_device_suite_expects(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            lab.write_fixture(root)
            manifest = (root / "manifest.sha256").read_text().splitlines()
            self.assertEqual(len(manifest), 1 + 48 + 1)
            self.assertTrue(any(line.endswith("  ./big.bin") for line in manifest))
            self.assertTrue(any(line.endswith("  ./tree/folder 3/file-11.bin") for line in manifest))
            self.assertEqual(sorted(p.name for p in (root / "device/tree").iterdir()), [f"folder {i}" for i in range(4)])
            self.assertEqual(len(list((root / "search/large").iterdir())), 500)
            self.assertEqual((root / "device/big.bin").stat().st_size, 8 << 20)

    def test_lock_names_its_holder(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)):
            with lab.exclusive("device-x"):
                child = subprocess.run([sys.executable, "-B", "-c", f"""
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location('lab', {str(Path(lab.__file__))!r})
lab = importlib.util.module_from_spec(spec); spec.loader.exec_module(lab)
lab.HOME = Path({directory!r})
try:
    with lab.exclusive('device-x'): print('acquired')
except lab.LabError as error: print(error)
"""], capture_output=True, text=True, timeout=30)
            self.assertIn("in use by another lab run: pid", child.stdout)
            with lab.exclusive("device-x"):
                pass

    def test_shared_holders_leave_no_record_once_the_last_one_goes(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)):
            with lab.exclusive("build", shared=True):
                with lab.exclusive("build", shared=True):
                    self.assertEqual(lab.lock_holders("build").count("pid"), 2)
                self.assertIsNotNone(lab.lock_holders("build"))
            self.assertIsNone(lab.lock_holders("build"))
            self.assertEqual((Path(directory) / "locks/build.lock").read_text(), "")
            (Path(directory) / "locks/build.lock").write_text("pid 1 since then: killed run\n")
            self.assertIsNone(lab.lock_holders("build"), "a killed run's record is not a holder")

    def test_hooks_authorize_only_keys_and_only_for_a_run_holding_the_fixture(self):
        key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOmUrr0Ccg1Yy1uX8EZb6Kz3k2N4Y8Wb5f4u0aK9sQ1x RemoteFiles iPhone"
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)):
            keys = Path(directory) / "server/authorized_keys.app"
            keys.parent.mkdir(parents=True)
            keys.touch()
            lab.Hooks(fixture=False)("REMOTEFILES_PUBLIC_KEY=" + key)
            self.assertEqual(keys.read_text(), "")
            hooks = lab.Hooks(fixture=True)
            hooks("REMOTEFILES_PUBLIC_KEY=" + key)
            hooks("REMOTEFILES_PUBLIC_KEY=" + key)
            hooks('REMOTEFILES_PUBLIC_KEY=command="sh" ' + key)
            self.assertEqual(keys.read_text(), "restrict " + key + "\n")
            self.assertTrue(hooks.handled[-1]["reply"].startswith("error"))
            # The removed DEVICE_LAB protocol does nothing.
            hooks("DEVICE_LAB: authorize " + key.replace("iPhone", "other"))
            self.assertEqual(keys.read_text(), "restrict " + key + "\n")

    def test_sftp_profile_confines_the_server_to_the_fixture(self):
        with tempfile.TemporaryDirectory() as directory:
            server = Path(directory) / "server"
            (server / "files").mkdir(parents=True)
            command, options = lab.sftp_only(server)
            profile = (server / "sftp.sb").read_text()
            self.assertIn("(deny file-read-data file-write*)", profile)
            self.assertIn(f'(allow file-read-data file-write* (subpath "{(server / "files").resolve()}"))', profile)
            self.assertNotIn(f'(subpath "{server.resolve()}")', profile, "the lab's keys stay out of reach")
            self.assertTrue(command.startswith("/usr/bin/sandbox-exec -f "))
            self.assertIn("ForceCommand " + command, options)
            self.assertIn("DisableForwarding yes", options)
            self.assertNotIn('(subpath "/usr")', profile, "/usr/local holds other software's settings and keys")

    @unittest.skipUnless(sys.platform == "darwin" and Path("/usr/bin/sandbox-exec").exists(), "macOS sandbox")
    def test_the_confined_sftp_server_reaches_nothing_outside_the_fixture(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            server = root / "server"
            (server / "files").mkdir(parents=True)
            (server / "client").write_text("lab private key\n")
            canary = root / "canary.txt"
            canary.write_text("outside\n")
            command = lab.confined_sftp(server)
            files = server / "files"
            batch = root / "batch"
            batch.write_text("\n".join([
                f"-get {canary} {root}/got-direct", f"-get /System/Volumes/Data{canary} {root}/got-firmlink",
                f"-get {server}/client {root}/got-key", f"-ln {canary} {files}/hard", f"-ls /usr/local",
                f"-put {canary} {root}/put-outside", f"-put {canary} {files}/inside", f"-ln {files}/inside {files}/inside-link",
                f"-symlink {canary} {files}/link", f"-get {files}/link {root}/got-link", ""]))
            result = subprocess.run(["sftp", "-b", str(batch), "-D", command], capture_output=True, text=True, timeout=60)
            output = result.stdout + result.stderr
            for name in ("got-direct", "got-firmlink", "got-key", "got-link", "put-outside"):
                self.assertFalse((root / name).exists(), f"{name}: {output}")
            self.assertFalse((files / "hard").exists(), output)
            self.assertIn('readdir("/usr/local/"): Permission denied', output)
            self.assertEqual((files / "inside").read_text(), "outside\n", output)
            self.assertEqual(os.stat(files / "inside-link").st_ino, os.stat(files / "inside").st_ino, output)
            self.assertEqual(canary.read_text(), "outside\n")


class FixtureFileTests(unittest.TestCase):
    """A fixture client can create links anywhere under files/: the lab never writes, deletes or reads through one."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        home = patch.object(lab, "HOME", self.root / "lab")
        home.start()
        self.addCleanup(home.stop)
        self.server = self.root / "lab/server"
        self.transfer = self.server / "files/transfer"
        self.outside = self.root / "outside"
        self.outside.mkdir()
        self.canary = self.outside / "canary.bin"
        self.canary.write_bytes(b"outside")
        devicectl = patch.object(lab, "devicectl", return_value={})
        devicectl.start()
        self.addCleanup(devicectl.stop)

    def prepare(self):
        with contextlib.redirect_stdout(open(os.devnull, "w")):
            return lab.transfer_fixture({"address": "100.64.0.1", "port": 22360, "user": "lab", "fingerprint": "SHA256:abc"},
                                        {"udid": "TEST"}, self.root)

    def test_preparing_transfers_replaces_links_instead_of_writing_through_them(self):
        self.transfer.mkdir(parents=True)
        (self.transfer / "big.bin").symlink_to(self.canary)
        (self.transfer / "inbox").symlink_to(self.outside)
        self.prepare()
        self.assertEqual(self.canary.read_bytes(), b"outside")
        self.assertEqual(sorted(p.name for p in self.outside.iterdir()), ["canary.bin"])
        self.assertTrue(lab.regular_file(self.transfer / "big.bin"))
        self.assertEqual((self.transfer / "big.bin").stat().st_size, 96 << 20)
        self.assertTrue((self.transfer / "inbox").is_dir() and not (self.transfer / "inbox").is_symlink())

    def test_emptying_the_inbox_never_deletes_through_a_link(self):
        inbox = self.transfer / "inbox"
        (inbox / "folder").mkdir(parents=True)
        (inbox / "folder" / "link").symlink_to(self.outside)
        (inbox / "canary").symlink_to(self.canary)
        (self.transfer / "big.bin").write_bytes(b"source")
        self.prepare()
        self.assertEqual(list(inbox.iterdir()), [])
        self.assertEqual(self.canary.read_bytes(), b"outside")
        self.assertEqual((self.transfer / "big.bin").read_bytes(), b"source", "a regular source is kept")

    def test_the_document_changes_only_when_its_journey_is_in_the_background(self):
        document = self.transfer / "lifecycle.md"
        self.transfer.mkdir(parents=True)
        document.symlink_to(self.canary)
        self.prepare()
        self.assertEqual(document.read_text(), "# Before the background\n")
        with contextlib.redirect_stdout(open(os.devnull, "w")):
            lab.Hooks(fixture=True)("REMOTEFILES_LIFECYCLE_BACKGROUND_READY")
            self.assertEqual(document.read_text(), "# Before the background\n", "a run without the transfer fixture leaves it")
            hooks = lab.Hooks(fixture=True, transfer_port=22360)
            hooks("REMOTEFILES_LIFECYCLE_BACKGROUND_READY\n")
        self.assertEqual(document.read_text(), "# Changed in the background\n")
        self.assertEqual(hooks.handled[-1]["reply"], "lifecycle.md changed")
        self.assertEqual(self.canary.read_bytes(), b"outside")
        journey = (Path(__file__).resolve().parents[1] / "Tests/RemoteFilesUITests/RemoteFilesUITests.swift").read_text()
        for text in ("REMOTEFILES_LIFECYCLE_BACKGROUND_READY", "Before the background", "Changed in the background"):
            self.assertIn(f'"{text}"', journey)

    def test_a_linked_transfer_folder_is_refused(self):
        (self.server / "files").mkdir(parents=True)
        self.transfer.symlink_to(self.outside)
        with self.assertRaisesRegex(lab.LabError, "not a folder"):
            self.prepare()
        self.assertEqual(sorted(p.name for p in self.outside.iterdir()), ["canary.bin"])

    def test_verifying_reports_links_without_reading_them(self):
        inbox = self.transfer / "inbox"
        inbox.mkdir(parents=True)
        (self.transfer / "big.bin").write_bytes(b"source")
        (self.server / lab.UPLOAD_NAME).write_bytes(b"upload")
        (inbox / "big.bin").write_bytes(b"source")
        (inbox / "big copy.bin").symlink_to(self.canary)
        (inbox / ".rf-upload-1").symlink_to(self.canary)
        report = lab.verify_transfers()
        self.assertEqual([(i["name"], i["identical"]) for i in report["inbox"]], [("big copy.bin", False), ("big.bin", True)])
        self.assertTrue(any("big copy.bin" in p for p in report["problems"]))
        self.assertTrue(any("partial file left" in p for p in report["problems"]))
        self.assertEqual(lab.largest_partial(), 0, "a link named like a partial is not one")

    def test_a_copy_the_server_never_kept_fails_the_check(self):
        inbox = self.transfer / "inbox"
        inbox.mkdir(parents=True)
        (self.transfer / "big.bin").write_bytes(b"source")
        (self.server / lab.UPLOAD_NAME).write_bytes(b"upload")
        (inbox / "big.bin").write_bytes(b"source")
        (inbox / lab.UPLOAD_NAME).write_bytes(b"upload")
        cls = "RemoteFilesUITests/RealServerUITests/"
        passed, skipped = {"status": "passed"}, {"status": "skipped"}
        results = {cls + name: passed for name in lab.TRANSFER_OUTPUTS if name != "testUploadPhotosSendsAnItemChosenInTheSystemPicker"}
        results[cls + "testUploadPhotosSendsAnItemChosenInTheSystemPicker"] = skipped
        results[cls + "testPreparePublicIdentity"] = passed
        self.assertEqual(lab.expected_transfers(results), {"copy": 6, "upload": 1, "photo": 0})
        report = lab.verify_transfers(lab.expected_transfers(results))
        self.assertEqual(report["problems"], ["copies of big.bin in the inbox: expected 6, found 1 intact"])
        locked_alone = {cls + "testTransferLeftWhileTheDeviceIsLockedGoesOnOrStopsAndCanBeFinished": passed}
        self.assertEqual(lab.verify_transfers(lab.expected_transfers(locked_alone))["problems"],
                         ["uploads in the inbox: expected 0, found 1 intact"])
        (inbox / "IMG_0001.HEIC").write_bytes(b"photo")
        photo = {cls + "testUploadPhotosSendsAnItemChosenInTheSystemPicker": passed,
                 cls + "testUploadFilesSendsAFileChosenInTheSystemPicker": passed,
                 cls + "testTransferStopsWhenItsNetworkIsCutAndRetryContinuesIt": passed}
        report = lab.verify_transfers(lab.expected_transfers(photo))
        self.assertEqual(report["problems"], [])
        self.assertIn({"name": "IMG_0001.HEIC", "bytes": 5, "identical": None}, report["inbox"])
        (inbox / "big.bin").unlink()
        self.assertEqual(lab.verify_transfers(lab.expected_transfers(photo))["problems"],
                         ["copies of big.bin in the inbox: expected 1, found 0 intact"])
        (inbox / "big.bin").write_bytes(b"source")
        (inbox / "IMG_0001.HEIC").unlink()
        (inbox / "IMG_0002.HEIC").symlink_to(self.root / "missing")
        self.assertEqual(lab.verify_transfers(lab.expected_transfers(photo))["problems"],
                         ["IMG_0002.HEIC is not a regular file", "photos in the inbox: expected 1, found 0 intact"])

    def test_the_manifest_is_never_read_through_a_link(self):
        (self.server / "files").mkdir(parents=True)
        (self.server / "files/manifest.sha256").symlink_to(self.canary)
        with self.assertRaises(lab.LabError):
            lab.fixture_text("manifest.sha256")


class QueueScreenTests(unittest.TestCase):
    """Only mock launchers and synthetic strings. No device, simulator, keys or network."""
    simulator = "11111111-2222-3333-4444-555555555555"
    sample = {"measurementVersion": 2, "direction": "download", "transport": "component", "platform": "simulator",
              "verifiedFiles": 100, "bytesPerFile": 8192, "frames": 10, "activeFrames": 9, "visibleFrames": 8, "scrollFrames": 7,
              "elapsedMS": 200, "enqueueMS": 25, "firstVisibleMS": 35, "maxGapMS": 40.5, "p95GapMS": 40.5,
              "medianGapMS": 17, "idleMedianMS": 16.6, "gapsOverTwiceIdle": 1, "estimatedRefreshGaps": 9,
              "excludedRefreshGaps": 1, "estimatedMissedRefreshes": 3, "estimatedMissedRefreshShare": 0.25,
              "thermalStart": 0, "thermalEnd": 1, "lowPower": False, "systemVersion": "27.2"}

    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.device = dict(lab.physical_devices(LISTING)[0], type="iPad", name="Test iPad")
        self.peer = {"OS": "iOS", "HostName": "localhost", "DNSName": "test-ipad.example.ts.net.", "ID": "node-1",
                     "Online": True, "CurAddr": "192.0.2.1:5555"}
        self.route = {"Peer": {"a": self.peer}}
        stack.enter_context(patch.dict(os.environ, REMOTEFILES_LAB_PEER="test-ipad", REMOTEFILES_LAB_PEER_UDID=self.device["udid"]))
        stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        stack.enter_context(contextlib.redirect_stderr(io.StringIO()))
        for name in ("HOME", "LOGS", "GUEST_PARENT"):
            stack.enter_context(patch.object(lab, name, self.home))
        for name in ("run", "running_fixture", "authorize", "proxy", "apply_look", "crash_reports", "stream"):
            stack.enter_context(patch.object(lab, name, side_effect=AssertionError("Unexpected " + name)))
        self.read_identity = lab.source_identity
        stack.enter_context(patch.object(lab, "source_identity", return_value={"inputs": "same"}))
        stack.enter_context(patch.object(lab, "resolve_device", return_value=self.device))
        stack.enter_context(patch.object(lab, "wait_ready", return_value=self.device))
        stack.enter_context(patch.object(lab, "devicectl"))
        stack.enter_context(patch.object(lab, "tailscale_status", return_value=self.route))
        stack.enter_context(patch.object(lab, "tailnet_address", return_value="100.64.0.1"))
        stack.enter_context(patch.object(lab, "matching_profiles", return_value=[{}]))

    def write_plan(self, products, sdk, *, overrides=None, v2=False):
        host = products / f"Release-{sdk}/RemoteFilesTestHost.app"
        bundle = host / "PlugIns/RemoteFilesTests.xctest"
        bundle.mkdir(parents=True, exist_ok=True)
        self.executables = (host / "RemoteFilesTestHost", bundle / "RemoteFilesTests")
        for binary in self.executables:
            binary.write_bytes(binary.name.encode())
        self.source = products / f"RemoteFilesCoreCI_{sdk}27.3-arm64.xctestrun"
        target = {"BlueprintName": "RemoteFilesTests", "TestHostBundleIdentifier": lab.LAB_BUNDLE + "TestHost",
                  "TestHostPath": f"__TESTROOT__/Release-{sdk}/RemoteFilesTestHost.app",
                  "TestBundlePath": "__TESTHOST__/PlugIns/RemoteFilesTests.xctest", **(overrides or {})}
        self.plan = ({"__xctestrun_metadata__": {"FormatVersion": 2}, "TestConfigurations": [{"TestTargets": [target]}]}
                     if v2 else {"RemoteFilesTests": target})
        self.source.write_bytes(plistlib.dumps(self.plan))

    def manifest(self, simulator=True, *, overrides=None, v2=False, **changes):
        folder = self.home / ("build-simulator" if simulator else "build")
        sdk = "iphonesimulator" if simulator else "iphoneos"
        self.write_plan(folder / "DerivedData/Build/Products", sdk, overrides=overrides, v2=v2)
        details = dict(inputs="same", scheme="RemoteFilesCoreCI", configuration="Release", bundle=lab.LAB_BUNDLE,
                       packages_sha256="a" * 64, package_resolved_sha256="b" * 64,
                       queue_executables_sha256={p.name: lab.hashlib.sha256(p.read_bytes()).hexdigest() for p in self.executables},
                       sdk=sdk, xctestrun=str(self.source), xctestrun_sha256=lab.hashlib.sha256(self.source.read_bytes()).hexdigest())
        (folder / "manifest.json").write_text(json.dumps({**details, **changes}))

    def run_sample(self, command, log, timeout, on_line):
        self.assertEqual(command[1], "test-without-building")
        plan = Path(command[command.index("-xctestrun") + 1])
        self.assertEqual(plan.stat().st_mode & 0o777, 0o600)
        target = plistlib.loads(plan.read_bytes())["RemoteFilesTests"]
        self.environment = target["EnvironmentVariables"]
        self.assertTrue(lab.lock_holders("build"))
        self.assertTrue(lab.lock_holders("device-" + (self.simulator if self.record["platform"] == "simulator" else self.device["udid"])))
        self.assertEqual(bool(lab.lock_holders("fixture")), self.record["transport"] == "sftp")
        on_line("REMOTEFILES_PUBLIC_KEY=ssh-ed25519 ignored")
        method = "test" + self.record["direction"].capitalize() + "s"
        self.assertIn("-only-testing:RemoteFilesTests/QueueScreenTests/" + method, command)
        log.write_text("DEVICE_QUEUE_SCREEN " + json.dumps(self.record) + "\n"
                       f"Test Case '-[RemoteFilesTests.QueueScreenTests {method}]' passed (0.3 seconds).\n")
        return 0, False

    def mock_build(self, sim, existing_only=False, *, count=1, overrides=None, on_lock=None, during_copy=None):
        # Only the underlying commands are fake. Exercise input enumeration, pin sync and manifest selection.
        repo = self.home / "repo"
        overlay = repo / "Tests/DeviceAcceptance/QueueScreenTests.swift"
        overlay.parent.mkdir(parents=True, exist_ok=True)
        overlay.write_text("// mock")
        (repo / "Tests/RemoteFilesCoreTests").mkdir(parents=True, exist_ok=True)
        (repo / "Package.resolved").write_text('{"pins":[]}')
        sdk = "iphonesimulator" if sim else "iphoneos"
        home = self.home / ("build-simulator" if sim else "build")
        source = home / "source"
        products = home / "DerivedData/Build/Products"
        debug = {"TestHostPath": f"__TESTROOT__/Debug-{sdk}/RemoteFilesTestHost.app"}
        self.write_plan(products, sdk, overrides=debug)
        stale = self.source.rename(products / f"RemoteFilesCoreCI_{sdk}27.2-arm64.xctestrun")
        os.utime(stale, (time.time() + 3600,) * 2)
        unrelated = products / f"RemoteFiles_{sdk}27.3-arm64.xctestrun"
        unrelated.touch()

        exclusive = lab.exclusive

        @contextlib.contextmanager
        def locked(name, **kwargs):
            with exclusive(name, **kwargs):
                if on_lock:
                    on_lock(overlay)
                yield

        def run(command, **kwargs):
            if command[0] == "rsync":
                self.assertTrue(lab.lock_holders("build"))
                shutil.rmtree(source)
                shutil.copytree(repo, source)
                if during_copy:
                    during_copy(source / overlay.relative_to(repo))
            elif command[0] == "python3":
                self.assertEqual(command[2], "scripts/generate-project.py")
            elif command[:2] == ["git", "hash-object"]:
                blobs = [lab.hashlib.sha256(Path(name).read_bytes()).hexdigest() for name in kwargs["input"].splitlines()]
                return SimpleNamespace(stdout="\n".join(blobs))
            elif command[0] == "git" and command[2] == "ls-files":
                tree = Path(command[1].removeprefix("--work-tree="))
                return SimpleNamespace(stdout="\0".join(str(p.relative_to(tree)) for p in tree.rglob("*") if p.is_file()))
            else:
                self.fail(f"Unexpected command: {command}")

        def produce(*args, **kwargs):
            self.assertTrue(lab.lock_holders("build"))
            self.assertFalse(stale.exists())
            self.assertTrue(unrelated.exists())
            if count:
                self.write_plan(products, sdk, overrides=overrides, v2=sim)
            if count > 1:
                stale.write_bytes(self.source.read_bytes())
            return 0, False

        lab.stream.side_effect = produce
        lab.run.side_effect = run
        destination = ["--simulator", self.simulator] if sim else ["--device", "iPad"]
        with patch.object(lab, "ROOT", repo), patch.object(lab, "modern_python", return_value="python3"), \
                patch.object(lab, "exclusive", locked), patch.object(lab, "git", side_effect=lambda cmd, *args: "" if cmd == "status" else "test-sha"), \
                patch.object(lab, "lab_rewrites", return_value=[]), patch.object(lab, "add_lab_idle_timer", return_value=[]):
            args = destination + ["build", "--scheme", "RemoteFilesCoreCI", "--configuration", "Release", "--jobs", "1"]
            lab.source_identity.return_value.update(self.read_identity())  # The original checkout when testing this receipt.
            with patch.object(lab, "source_identity", self.read_identity):
                return lab.main(args + (["--no-provisioning-updates"] if existing_only else []))

    def test_build_keeps_device_products_separate_and_records_the_pins(self):
        for sim, existing_only in ((True, False), (False, True), (False, False)):
            sdk = "iphonesimulator" if sim else "iphoneos"
            self.assertEqual(self.mock_build(sim, existing_only), 0)
            command = lab.stream.call_args[0][0]
            self.assertEqual(command[command.index("-jobs") + 1], "1")
            self.assertIn("-onlyUsePackageVersionsFromResolvedFile", command)
            self.assertIn("ENABLE_TESTABILITY=YES", command)
            self.assertEqual("-allowProvisioningUpdates" in command, not sim and not existing_only)
            self.assertEqual("CODE_SIGN_IDENTITY=-" in command, sim)
            manifest, fresh = lab.lab_manifest(False, simulator=sim)
            self.assertTrue(fresh)
            self.assertEqual((manifest["sdk"], manifest["xctestrun"]), (sdk, str(self.source)))
            self.assertEqual(manifest["xctestrun_sha256"], lab.hashlib.sha256(self.source.read_bytes()).hexdigest())
            self.assertEqual(manifest["queue_executables_sha256"],
                             {p.name: lab.hashlib.sha256(p.read_bytes()).hexdigest() for p in self.executables})
            self.assertEqual(manifest["packages_sha256"], lab.hashlib.sha256(b"[]").hexdigest())
            self.assertEqual(manifest["package_resolved_sha256"], lab.hashlib.sha256(b'{"pins":[]}').hexdigest())
            self.assertEqual(manifest["suites"], ["QueueScreenTests.swift"])
        self.assertEqual([call.args for call in lab.resolve_device.call_args_list], [("iPad",), ("iPad",)])

    def test_build_captures_queued_changes_and_uses_only_the_verified_overlay(self):
        live = self.home / "repo/Tests/DeviceAcceptance/QueueScreenTests.swift"
        copied = self.home / "build-simulator/source/Tests/RemoteFilesCoreTests/QueueScreenTests.swift"
        copy = shutil.copy2

        def edit_before_overlay(suite, target):
            if target == copied.parent:
                live.write_text("// edited after verification")
            return copy(suite, target)

        with patch.object(shutil, "copy2", edit_before_overlay):
            self.assertEqual(self.mock_build(True, on_lock=lambda suite: suite.write_text("// edited while queued")), 0)
        self.assertEqual(live.read_text(), "// edited after verification")
        self.assertEqual(copied.read_text(), "// edited while queued")
        with self.assertRaisesRegex(lab.LabError, "sources differ"):
            lab.lab_manifest(False, simulator=True)  # A second checkout with the pre-lock contents.

    def test_build_rejects_mixed_or_extra_snapshot_inputs_before_generation(self):
        home = self.home / "build-simulator"
        home.mkdir()
        for edit in (lambda suite: suite.write_text("// changed during copy"),
                     lambda suite: suite.with_name("Extra.swift").write_text("// new untracked input"),
                     lambda suite: suite.unlink()):
            (home / "manifest.json").write_text("{}")
            lab.run.reset_mock()
            self.assertNotEqual(self.mock_build(True, during_copy=edit), 0)
            self.assertFalse((home / "manifest.json").exists())
            self.assertFalse(any(call.args[0][0] == "python3" for call in lab.run.call_args_list))
            lab.stream.assert_not_called()

    def test_build_refuses_missing_ambiguous_and_debug_plans(self):
        for options in ({"count": 0}, {"count": 2}, {"overrides": {"TestHostPath": "__TESTROOT__/Debug-iphonesimulator/RemoteFilesTestHost.app"}}):
            with self.subTest(options=options):
                self.assertNotEqual(self.mock_build(True, **options), 0)
                self.assertFalse((self.home / "build-simulator/manifest.json").exists())

    def test_simulator_uses_its_own_snapshot_and_never_calls_physical_tools(self):
        self.manifest()
        self.record = self.sample
        lab.stream.side_effect = self.run_sample
        self.assertEqual(lab.main(["--simulator", self.simulator, "test", "--queue-screen", "download"]), 0)
        self.assertIn("platform=iOS Simulator,id=" + self.simulator, lab.stream.call_args[0][0])
        for mock in (lab.resolve_device, lab.wait_ready, lab.devicectl, lab.matching_profiles, lab.tailscale_status):
            mock.assert_not_called()
        self.assertEqual(self.environment, {lab.QUEUE_SCREEN: "component"})
        summary = json.loads(next(self.home.glob("*/summary.json")).read_bytes())
        self.assertEqual(summary["runs"][0]["queue_screen"], self.sample)
        self.assertEqual(plistlib.loads(self.source.read_bytes()), self.plan)
        self.assertFalse(list(self.source.parent.glob(".lab-*")))

    def test_guest_passes_only_the_disposable_data_key_under_all_three_locks(self):
        self.manifest(simulator=False)
        self.record = dict(self.sample, direction="upload", platform="device", transport="sftp", systemVersion=self.device["os"])
        lab.stream.side_effect = self.run_sample
        with tempfile.TemporaryDirectory(prefix="remotefiles-openssh.", dir=self.home) as root:
            self.keys(Path(root))
            self.assertEqual(lab.main(["--device", "iPad", "test", "--queue-screen", "upload",
                                       "--queue-guest", root, "100.64.0.1:2048"]), 0)
        lab.wait_ready.assert_called_once_with(self.device, 0)
        lab.matching_profiles.assert_called_once_with(self.device["udid"], lab.LAB_BUNDLE + "TestHost")
        self.assertEqual(lab.tailscale_status.call_count, 2)
        self.assertEqual(self.environment[lab.QUEUE_SCREEN], "sftp")
        self.assertIn("TEST ONLY", self.environment[lab.QUEUE_SCREEN + "_KEY"])
        self.assertFalse(any(k.startswith("DEVICE_") for k in self.environment))
        self.assertNotIn("TEST ONLY", str(lab.stream.call_args))
        self.assertNotIn("TEST ONLY", next(self.home.glob("*/summary.json")).read_text())
        self.assertFalse(list(self.source.parent.glob(".lab-*")))
        self.assertIsNone(lab.lock_holders("fixture"))

    def test_physical_measurement_uses_the_refreshed_os_with_only_trailing_zeroes_ignored(self):
        self.manifest(simulator=False)
        args = ["--device", "iPad", "test", "--queue-screen", "download"]
        lab.stream.side_effect = self.run_sample
        for refreshed, reported, valid in (("27.2.1", "27.2", False), ("27.2", "27.2.1", False),
                                         ("27.2.0", "27.2", True), ("27.2", "27.2.0", True), ("27.0.0", "27.0", True)):
            with self.subTest(refreshed=refreshed, reported=reported):
                before = set(self.home.glob("*/summary.json"))
                lab.wait_ready.return_value = dict(self.device, os=refreshed)
                self.record = dict(self.sample, platform="device", systemVersion=reported)
                self.assertEqual(lab.main(args) == 0, valid)
                evidence, = set(self.home.glob("*/summary.json")) - before
                summary = json.loads(evidence.read_bytes())
                self.assertEqual(summary["device"]["os"], refreshed)
                self.assertEqual(summary["runs"][0]["queue_screen"], self.record if valid else None)

    def test_guest_refuses_a_missing_host_profile_and_rejects_a_relay_before_or_after_the_run(self):
        self.manifest(simulator=False)
        self.record = dict(self.sample, transport="sftp", platform="device", systemVersion=self.device["os"])
        with tempfile.TemporaryDirectory(prefix="remotefiles-openssh.", dir=self.home) as root:
            self.keys(Path(root))
            args = ["--device", "iPad", "test", "--queue-screen", "download", "--queue-guest", root, "100.64.0.1:2048"]
            lab.matching_profiles.return_value = []
            self.assertNotEqual(lab.main(args), 0)
            lab.matching_profiles.return_value = [{}]
            relay = {"Peer": {"a": dict(self.peer, CurAddr="", Relay="lhr")}}
            lab.tailscale_status.return_value = relay
            self.assertNotEqual(lab.main(args), 0)
            lab.stream.assert_not_called()
            lab.stream.side_effect = self.run_sample
            lab.tailscale_status.side_effect = [self.route, relay]
            self.assertNotEqual(lab.main(args), 0)
            lab.stream.assert_called_once()
            samples = [run for p in self.home.glob("*/summary.json") for run in json.loads(p.read_bytes())["runs"]]
            self.assertEqual([run["status"] for run in samples], ["failed"])
            self.assertIsNone(samples[0]["queue_screen"])

    def test_direct_requires_a_unique_mapping_to_the_selected_udid(self):
        def doctor_route():
            with patch.object(lab, "matching_profiles", return_value=[]), patch.object(lab, "readiness", return_value=[("locked", True)]):
                checks = lab.device_checks(self.device, self.route, require_direct=True)
                return next(c["status"] for c in checks if c["check"] == "tailnet")

        self.assertEqual(doctor_route(), "ok")
        for udid, name in (("", "test-ipad"), ("other", "test-ipad"), (self.device["udid"], ""),
                           (self.device["udid"], "localhost")):
            with patch.dict(os.environ, REMOTEFILES_LAB_PEER_UDID=udid, REMOTEFILES_LAB_PEER=name):
                self.assertEqual(doctor_route(), "fail")
                with self.assertRaisesRegex(lab.LabError, "no unique mapped peer"):
                    lab.assert_direct_tailnet(self.device)
        for invalid in (dict(self.peer, ID=None), dict(self.peer, OS="macOS")):
            lab.tailscale_status.return_value = {"Peer": {"a": invalid}}
            with self.assertRaisesRegex(lab.LabError, "no unique mapped peer"):
                lab.assert_direct_tailnet(self.device)
        other = dict(self.peer, ID="node-2", DNSName="test-ipad.other.ts.net.")
        lab.tailscale_status.return_value = {"Peer": {"a": self.peer, "b": other}}
        with self.assertRaisesRegex(lab.LabError, "no unique mapped peer"):
            lab.assert_direct_tailnet(self.device)
        with patch.dict(os.environ, REMOTEFILES_LAB_PEER="TEST-IPAD.EXAMPLE.TS.NET"):
            self.assertEqual(lab.assert_direct_tailnet(self.device), "node-1")
        for invalid in (dict(self.peer, Online=False), dict(self.peer, CurAddr=" "), dict(self.peer, Online="false")):
            lab.tailscale_status.return_value = {"Peer": {"a": invalid}}
            with self.assertRaisesRegex(lab.LabError, "not direct"):
                lab.assert_direct_tailnet(self.device)

    def test_guest_rejects_a_different_direct_ipad_in_both_orders_and_a_replaced_peer(self):
        self.manifest(simulator=False)
        self.record = dict(self.sample, transport="sftp", platform="device", systemVersion=self.device["os"])
        other = dict(self.peer, ID="node-2", DNSName="other-ipad.example.ts.net.")
        relay = dict(self.peer, CurAddr="", Relay="lhr")
        with tempfile.TemporaryDirectory(prefix="remotefiles-openssh.", dir=self.home) as root:
            self.keys(Path(root))
            args = ["--device", "iPad", "test", "--queue-screen", "download", "--queue-guest", root, "100.64.0.1:2048"]
            for peers in ({"b": other, "a": relay}, {"a": relay, "b": other}):
                lab.tailscale_status.return_value = {"Peer": peers}
                self.assertNotEqual(lab.main(args), 0)
                with patch.dict(os.environ, REMOTEFILES_LAB_PEER="", REMOTEFILES_LAB_PEER_UDID=""):
                    self.assertNotEqual(lab.main(args), 0)
            lab.stream.assert_not_called()
            lab.stream.side_effect = self.run_sample
            lab.tailscale_status.side_effect = [self.route, {"Peer": {"b": dict(self.peer, ID="new-node")}}]
            self.assertNotEqual(lab.main(args), 0)
            lab.stream.assert_called_once()
            runs = [r for p in self.home.glob("*/summary.json") for r in json.loads(p.read_bytes())["runs"]]
            self.assertEqual([(r["status"], r["queue_screen"]) for r in runs], [("failed", None)])

    def test_occupied_queue_locks_are_never_waited_out(self):
        self.manifest(simulator=False)
        args = ["--device", "iPad", "test", "--queue-screen", "download", "--queue-guest", "unused", "100.64.0.1:2048"]
        for name in ("build", "fixture", "device-" + self.device["udid"]):
            with lab.exclusive(name), patch.object(lab.time, "sleep", side_effect=AssertionError("unattended retry")):
                self.assertNotEqual(lab.main(args), 0)
        lab.wait_ready.assert_not_called()
        lab.stream.assert_not_called()

    @staticmethod
    def keys(root):
        for name in ("host.pub", "plain.pub"):
            (root / name).write_text("ssh-ed25519 AAAA disposable\n")
        (root / "plain").write_text("-----BEGIN OPENSSH PRIVATE KEY-----\nTEST ONLY\n-----END OPENSSH PRIVATE KEY-----\n")
        (root / "plain").chmod(0o600)

    def test_guest_refuses_unsafe_endpoints_files_and_links(self):
        address = "100.64.0.1:2048"
        with tempfile.TemporaryDirectory(prefix="remotefiles-openssh.", dir=self.home) as root:
            folder = Path(root)
            self.keys(folder)
            for endpoint in ("localhost:2048", "127.0.0.1:2048", "192.168.1.1:2048", "8.8.8.8:2048",
                             "100.64.0.2:2048", "100.64.0.1:22", "100.64.0.1:65536", "100.64.0.1:2048/user"):
                with self.assertRaises(lab.LabError):
                    lab.queue_guest_environment(root, endpoint)
            for unsafe in (root + "/..", root + "/.", str(self.home)):
                with self.assertRaises(lab.LabError):
                    lab.queue_guest_environment(unsafe, address)
            key = folder / "plain"
            key.chmod(0o644)
            with self.assertRaises(lab.LabError):
                lab.queue_guest_environment(root, address)
            key.rename(folder / "other")
            (folder / "other").chmod(0o600)
            key.symlink_to("other")
            with self.assertRaises(lab.LabError):
                lab.queue_guest_environment(root, address)

    def test_screen_options_cannot_enable_other_actions_or_even_an_implicit_device(self):
        measure = ["test", "--queue-screen", "download"]
        sim = ["--simulator", self.simulator]
        for argv in (measure, sim + ["install"], sim + ["test", "--suite", "ui"], sim + ["build"], sim + measure + ["--require-direct"],
                     sim + measure + ["--queue-guest", "x", "100.64.0.1:2048"],
                     ["--simulator", "fake"] + measure, ["test", "--queue-guest", "x", "x", "--suite", "ui"],
                     ["test", "--only", "Hosted", "--env", lab.QUEUE_SCREEN + "_KEY=bad"],
                     *[["--device", "iPad"] + measure + option for option in
                       (["--allow-stale"], ["--env", "OTHER=x"], ["--look", "dark"], ["--suite", "channel"], ["--only", "T"])]):
            with self.subTest(argv=argv):
                self.assertNotEqual(lab.main(argv), 0)
        lab.resolve_device.assert_not_called()

    def test_debug_wrong_platform_and_wrong_host_never_launch(self):
        args = ["--simulator", self.simulator, "test", "--queue-screen", "download"]
        for invalid in ({"configuration": "Debug"}, {"sdk": "iphoneos"}, {"scheme": "RemoteFiles"},
                        {"packages_sha256": None}, {"packages_sha256": "stale"}, {"package_resolved_sha256": None},
                        {"xctestrun_sha256": None}, {"queue_executables_sha256": None}, {"queue_executables_sha256": {}}):
            self.manifest(**invalid)
            self.assertNotEqual(lab.main(args), 0)
        for overrides in ({"TestHostBundleIdentifier": lab.PRODUCTION_BUNDLE},
                          {"TestHostPath": "__TESTROOT__/Debug-iphonesimulator/RemoteFilesTestHost.app"},
                          {"TestHostPath": "__TESTROOT__/Release-iphoneos/RemoteFilesTestHost.app"},
                          {"TestBundlePath": "__TESTROOT__/Debug-iphonesimulator/RemoteFilesTestHost.app/PlugIns/RemoteFilesTests.xctest"},
                          {"TestBundlePath": "__TESTHOST__/PlugIns/Different.xctest"}, {"IsUITestBundle": True},
                          {"UseDestinationArtifacts": True}):
            for v2 in (False, True):
                with self.subTest(overrides=overrides, v2=v2):
                    self.manifest(overrides=overrides, v2=v2)
                    self.assertNotEqual(lab.main(args), 0)
        lab.stream.assert_not_called()

    def test_queue_revalidates_the_plan_receipt_location_and_products_at_launch(self):
        args = ["--simulator", self.simulator, "test", "--queue-screen", "download"]
        self.manifest()
        self.source.write_bytes(plistlib.dumps(self.plan, fmt=plistlib.FMT_BINARY))
        self.assertNotEqual(lab.main(args), 0, "different plan bytes after the build")
        self.manifest()
        elsewhere = self.home / self.source.name
        elsewhere.write_bytes(self.source.read_bytes())
        self.manifest(xctestrun=str(elsewhere))
        self.assertNotEqual(lab.main(args), 0, "matching plan outside this build")
        self.manifest()
        extra = self.source.with_name("RemoteFilesCoreCI_iphonesimulator27.2-arm64.xctestrun")
        extra.write_bytes(self.source.read_bytes())
        self.assertNotEqual(lab.main(args), 0, "ambiguous plans")
        extra.unlink()
        for binary in self.executables:
            with self.subTest(replaced=binary.name):
                replacement = self.home / binary.name
                replacement.write_bytes(b"other build")
                replacement.replace(binary)
                self.assertNotEqual(lab.main(args), 0, "regular executable replaced at the same path")
                self.manifest()
        binary = self.executables[1]
        binary.unlink()
        self.assertNotEqual(lab.main(args), 0, "missing test bundle executable")
        debug = self.home / "Debug"
        debug.touch()
        binary.symlink_to(debug)
        self.assertNotEqual(lab.main(args), 0, "redirected test bundle executable")
        lab.stream.assert_not_called()
        self.assertFalse(list(self.source.parent.glob(".lab-*")))

    def test_v2_plan_is_configured_only_for_the_receipted_target(self):
        self.manifest(v2=True)
        manifest, _ = lab.lab_manifest(False, simulator=True)
        with lab.configured_xctestrun(self.source, {lab.QUEUE_SCREEN: "component"}, "sample", queue_manifest=manifest) as plan:
            target = plistlib.loads(plan.read_bytes())["TestConfigurations"][0]["TestTargets"][0]
            self.assertEqual(target["EnvironmentVariables"], {lab.QUEUE_SCREEN: "component"})
        self.assertFalse(plan.exists())
        self.manifest()
        with self.assertRaises(lab.LabError), lab.configured_xctestrun(self.source, {lab.QUEUE_SCREEN: "component"}, "sample"):
            self.fail("unreceipted plan")

    def test_callback_context_and_estimates_are_required_and_consistent(self):
        def parsed(record):
            args = SimpleNamespace(queue_screen="download", queue_guest=None, simulator=self.simulator)
            return lab.queue_screen_result("DEVICE_QUEUE_SCREEN " + json.dumps(record), args)

        self.assertEqual(parsed(self.sample), self.sample)
        for key in self.sample:
            record = self.sample.copy()
            del record[key]
            with self.subTest(missing=key):
                self.assertIsNone(parsed(record))
        for key, values in {
            "measurementVersion": (1, 2.0), "verifiedFiles": (100.0,), "activeFrames": (10,),
            "firstVisibleMS": (0, -1, 201, float("nan"), float("inf"), True),
            "elapsedMS": (246, 1000), "p95GapMS": (39,),
            "gapsOverTwiceIdle": (-1, 0, True, 1.5, 5, 10, 11), "lowPower": ("false", 0),
            "thermalStart": (-1, 4, False), "thermalEnd": (1.0, "nominal"), "systemVersion": (None, " ", 27.2),
            "estimatedRefreshGaps": (False, 0, 8, 10), "excludedRefreshGaps": (-1, True, 2),
            "estimatedMissedRefreshes": (-1, 2, 3.0), "estimatedMissedRefreshShare": (0.3, 1, False, float("nan")),
        }.items():
            for value in values:
                with self.subTest(key=key, value=value):
                    self.assertIsNone(parsed({**self.sample, key: value}))
        smooth = dict(self.sample, p95GapMS=25, maxGapMS=25, gapsOverTwiceIdle=0, estimatedMissedRefreshes=0,
                      estimatedMissedRefreshShare=0, estimatedRefreshGaps=10, excludedRefreshGaps=0)
        self.assertEqual(parsed(smooth), smooth)
        # Several missed opportunities can occur in a single callback gap.
        stall = dict(self.sample, estimatedMissedRefreshes=27, estimatedMissedRefreshShare=0.75)
        self.assertEqual(parsed(stall), stall)

    def test_timing_window_bounds_use_the_swift_quantile_ranks_and_strict_threshold(self):
        args = SimpleNamespace(queue_screen="download", queue_guest=None, simulator=self.simulator)

        def check(valid, **changes):
            record = dict(self.sample, **changes)
            self.assertEqual(lab.queue_screen_result("DEVICE_QUEUE_SCREEN " + json.dumps(record), args), record if valid else None)

        # Ten gaps: at most six times 17, three times 34.2 and one time 40.5.
        check(True, elapsedMS=245.1 + 1e-8)
        check(False, elapsedMS=245.1 + 1e-4)
        check(True, gapsOverTwiceIdle=4)
        # With twenty gaps, ranks 11 and 19 are the upper median and p95. Exactly 34 ms is short.
        twenty = dict(frames=20, idleMedianMS=16.5, estimatedRefreshGaps=19, estimatedMissedRefreshShare=3 / 22)
        check(True, **twenty, p95GapMS=34, gapsOverTwiceIdle=1)
        check(False, **twenty, p95GapMS=34, gapsOverTwiceIdle=2)
        check(False, **twenty, p95GapMS=35, gapsOverTwiceIdle=1)
        check(True, **twenty, p95GapMS=35, gapsOverTwiceIdle=2)
        for median, long_count, wrong_count in ((34, 9, 10), (35, 10, 9)):
            # At least eight of the ten gaps at or above the median are wholly inside the timer.
            check(False, **twenty, elapsedMS=200, medianGapMS=median, gapsOverTwiceIdle=long_count)
            check(True, **twenty, elapsedMS=540, medianGapMS=median, gapsOverTwiceIdle=long_count)
            check(False, **twenty, elapsedMS=540, medianGapMS=median, gapsOverTwiceIdle=wrong_count)

        # The shortest 58 of 60 gaps include ranks 31–40 at >=17, 41–56 above 34 and 57–58
        # at >=40.5. Their infimum is 795 ms. Apply the same rounding tolerance as at the top.
        sixty = dict(frames=60, idleMedianMS=16.5, gapsOverTwiceIdle=20, estimatedRefreshGaps=59,
                     estimatedMissedRefreshShare=3 / 62)
        check(True, **sixty, elapsedMS=795 - 1e-8)
        check(False, **sixty, elapsedMS=795 - 1e-4)

    def test_queue_window_allows_both_endpoints_to_cut_through_the_longest_gaps(self):
        for count in (2, 3, 19, 20, 21, 40, 61, 120):
            # A late callback across synchronous admission and another just after drain.
            gaps = [85.5] + [1000 / (60 if i % 2 else 120) for i in range(count - 2)] + [67.25]
            ordered = sorted(gaps)
            record = dict(frames=count, idleMedianMS=16.5, gapsOverTwiceIdle=2,
                          medianGapMS=ordered[count // 2], p95GapMS=ordered[(count * 95 - 1) // 100],
                          maxGapMS=ordered[-1], elapsedMS=sum(gaps[1:-1]) + 0.01)
            with self.subTest(count=count):
                self.assertTrue(lab.consistent_queue_window(record))

    def test_missing_duplicate_or_mislabelled_evidence_fails_even_when_xctest_passes(self):
        self.manifest()
        args = ["--simulator", self.simulator, "test", "--queue-screen", "download"]
        for record in (None, dict(self.sample, verifiedFiles=99), dict(self.sample, transport="sftp"),
                       dict(self.sample, visibleFrames=0), dict(self.sample, scrollFrames=0), dict(self.sample, frames=2),
                       dict(self.sample, maxGapMS=0), dict(self.sample, platform="device"), dict(self.sample, activeFrames=9.5),
                       dict(self.sample, medianGapMS=45), dict(self.sample, enqueueMS=201), dict(self.sample, firstVisibleMS=201),
                       dict(self.sample, measurementVersion=1), dict(self.sample, estimatedMissedRefreshShare=0),
                       dict(self.sample, elapsedMS=1000), dict(self.sample, gapsOverTwiceIdle=10),
                       "duplicate"):
            def run(command, log, *_, **kwargs):
                line = "DEVICE_QUEUE_SCREEN " + json.dumps(self.sample if record == "duplicate" else record) + "\n"
                log.write_text((line * 2 if record == "duplicate" else line if record else "") +
                               "Test Case '-[RemoteFilesTests.QueueScreenTests testDownloads]' passed (0.3 seconds).\n")
                return 0, False
            lab.stream.side_effect = run
            with self.subTest(record=record):
                self.assertNotEqual(lab.main(args), 0)


class StartAndRunTests(unittest.TestCase):
    def test_idle_timer_settings_are_reserved_for_test_runs(self):
        for command in (["app", "launch"], ["test", "--suite", "ui"]):
            for key in ("REMOTEFILES_DEVICE_LAB", "REMOTEFILES_LAB_TIMEOUT"):
                with self.subTest(command=command, key=key), \
                        patch.object(lab, "resolve_device", side_effect=AssertionError("reached device")), \
                        patch("sys.stderr") as error:
                    self.assertEqual(lab.main(command + ["--env", key + "=0"]), 1)
                    self.assertIn("reserved", str(error.write.call_args_list))
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "resolve_device", return_value=lab.physical_devices(LISTING)[0]), \
                patch.object(lab, "devicectl", return_value={}) as control:
            self.assertEqual(lab.main(["app", "launch", "--env", "OTHER=value"]), 0)
            self.assertIn(json.dumps({"OTHER": "value"}), control.call_args[0])

    def test_sigterm_stops_the_test_runner_and_releases_the_idle_timer(self):
        # Isolate real signals from unittest, including cancellation before Popen hands back the runner.
        program = """
from test_device_lab import lab, LISTING
import os, signal, sys, plistlib
from pathlib import Path
lab.HOME = lab.LOGS = Path(sys.argv[1])
plan = lab.HOME / 'Lab.xctestrun'
plan.write_bytes(plistlib.dumps({'Hosted': {}}))
lab.lab_manifest = lambda stale: ({'xctestrun': str(plan)}, True)
lab.resolve_device = lambda selector: lab.physical_devices(LISTING)[0]
lab.wait_ready = lambda device, timeout: device
phase = sys.argv[2]
def interrupt(at):
    if phase == at:
        os.kill(os.getpid(), signal.SIGTERM)
def control(*args):
    interrupt("release")
    assert lab.lock_holders("device-00008150-TEST")
    print(*args, flush=True)
lab.devicectl = control
if phase == "handover":
    # Signal at the first line after the run completes, before teardown can defer interrupts.
    def trace(frame, event, arg):
        if frame.f_code is lab.run_tests.__code__:
            if event == "line" and frame.f_locals.get("completed"):
                sys.settrace(None)
                print("handover", frame.f_lasti, flush=True)
                interrupt("handover")
            return trace
    sys.settrace(trace)
outcomes = lab.outcomes
def before_teardown(text):
    install = signal.signal
    def install_once(number, handler):
        if number == signal.SIGTERM:
            signal.signal = install
            interrupt("teardown")
        return install(number, handler)
    signal.signal = install_once
    return outcomes(text)
if phase == "teardown":
    lab.outcomes = before_teardown
popen = lab.subprocess.Popen
def runner(command, **kwargs):
    script = 'echo started; exec sleep 15' if phase in ('spawn', 'output') else 'echo started'
    process = popen(['/bin/sh', '-c', script], **kwargs)
    print('runner', process.pid, flush=True)
    interrupt("spawn")
    return process
lab.subprocess.Popen = runner
lab.Hooks.__call__ = lambda self, line: interrupt("output")
sys.exit(lab.main(['test', '--suite', 'ui', '--no-crash-reports']))
"""
        for phase in ("spawn", "output", "handover", "teardown", "release"):
            with self.subTest(phase=phase), tempfile.TemporaryDirectory() as directory:
                result = subprocess.run([sys.executable, "-B", "-c", program, directory, phase], cwd=Path(__file__).parent,
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 128 + signal.SIGTERM, result.stderr)
                pid = int(next(line.split()[1] for line in result.stdout.splitlines() if line.startswith("runner ")))
                with self.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)
                self.assertEqual(result.stdout.count("device notification post --device 00008150-TEST "
                                                     "--name dev.iris.devicelab.testsEnded"), 1, result.stdout)
                self.assertEqual([p.name for p in Path(directory).glob("*.xctestrun")], ["Lab.xctestrun"])

    def test_idle_timer_reaches_the_foreground_apps_and_is_released_even_on_interrupt(self):
        device = lab.physical_devices(LISTING)[0]
        targets = [{"BlueprintName": "Hosted"}, {"BlueprintName": "UI", "IsUITestBundle": True,
                                                "UITargetAppEnvironmentVariables": {"EXISTING": "yes"}}]
        for version in (1, 2):
            with self.subTest(version=version), tempfile.TemporaryDirectory() as directory, \
                    patch.object(lab, "HOME", Path(directory)), patch.object(lab, "LOGS", Path(directory)), \
                    patch.object(lab, "resolve_device", return_value=device), patch.object(lab, "wait_ready", return_value=device), \
                    patch.object(lab, "devicectl") as control:
                source = Path(directory) / "Lab.xctestrun"
                plan = ({"Hosted": targets[0], "UI": targets[1]} if version == 1 else
                        {"__xctestrun_metadata__": {"FormatVersion": 2}, "TestConfigurations": [{"TestTargets": targets}]})
                source.write_bytes(plistlib.dumps(plan))

                def run(command, log, timeout, on_line):
                    configured = plistlib.loads(Path(command[command.index("-xctestrun") + 1]).read_bytes())
                    hosted, ui = ((configured["Hosted"], configured["UI"]) if version == 1 else
                                  configured["TestConfigurations"][0]["TestTargets"])
                    flags = {"REMOTEFILES_DEVICE_LAB": "1", "REMOTEFILES_LAB_TIMEOUT": "420"}
                    for target in (hosted, ui):
                        self.assertEqual(target["EnvironmentVariables"], {**flags, "DEVICE_CLIENT_KEY": "secret"})
                    self.assertNotIn("UITargetAppEnvironmentVariables", hosted)
                    self.assertEqual(ui["UITargetAppEnvironmentVariables"], {**flags, "EXISTING": "yes"})
                    control.assert_not_called()
                    if version == 2:
                        raise KeyboardInterrupt
                    log.write_text("Test Case '-[Hosted.Example testOne]' passed (0.1 seconds).\n")
                    return 0, False

                with patch.object(lab, "lab_manifest", return_value=({"xctestrun": str(source)}, True)), \
                        patch.object(lab, "stream", side_effect=run):
                    args = ["test", "--only", "Hosted/Example/testOne", "--timeout-minutes", "7",
                            "--env", "DEVICE_CLIENT_KEY=secret", "--no-crash-reports"]
                    if version == 2:
                        with self.assertRaises(KeyboardInterrupt):
                            lab.main(args)
                    else:
                        self.assertEqual(lab.main(args), 0)
                control.assert_called_once_with("device", "notification", "post", "--device", device["udid"],
                                                "--name", "dev.iris.devicelab.testsEnded")
                self.assertEqual(plistlib.loads(source.read_bytes()), plan)

    def test_a_start_that_cannot_identify_its_daemon_stops_it(self):
        children = []

        def spawn(command, log, env=None):
            children.append(subprocess.Popen(["/bin/sleep", "60"], start_new_session=True))
            return children[-1]
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "spawn", spawn), patch.object(lab, "process_start", return_value=None), \
                patch.object(lab, "write_fixture", lambda root, seed=0: root.mkdir(parents=True)), contextlib.redirect_stdout(open(os.devnull, "w")):
            server = Path(directory) / "server"
            args = type("Args", (), {"address": "127.0.0.1", "port": 22360, "fresh": False})()
            with self.assertRaisesRegex(lab.LabError, "could not read when main"):
                lab.start_fixture(server, args)
            self.assertFalse((server / "state.json").exists())
        self.assertEqual(len(children), 1)
        self.assertIsNotNone(children[0].poll(), "the daemon was stopped")

    def test_ctrl_c_as_a_daemon_starts_still_stops_it(self):
        children = []

        def spawn(command, log, env=None):
            children.append(subprocess.Popen(["/bin/sleep", "60"], start_new_session=True))
            os.kill(os.getpid(), signal.SIGINT)  # arrives before the lab has the handle
            return children[-1]
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "spawn", spawn), patch.object(lab, "write_fixture", lambda root, seed=0: root.mkdir(parents=True)), \
                contextlib.redirect_stdout(open(os.devnull, "w")):
            args = type("Args", (), {"address": "127.0.0.1", "port": 22360, "fresh": False})()
            with self.assertRaises(KeyboardInterrupt):
                lab.start_fixture(Path(directory) / "server", args)
        self.assertEqual(len(children), 1)
        self.assertIsNotNone(children[0].poll(), "the daemon was stopped")

    def test_the_fixture_is_rebuilt_out_of_a_clients_reach_and_moved_in_whole(self):
        seen = []

        def write(root, seed=2026):
            seen.append(root)
            (root / "device").mkdir(parents=True)
            (root / "manifest.sha256").write_text("new\n")
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "write_fixture", write), patch.object(lab, "spawn", side_effect=KeyboardInterrupt), \
                contextlib.redirect_stdout(open(os.devnull, "w")):
            server = Path(directory) / "server"
            outside = Path(directory) / "outside"
            outside.mkdir()
            (server / "files").mkdir(parents=True)
            (server / "files/kept-by-a-client").symlink_to(outside)
            args = type("Args", (), {"address": "127.0.0.1", "port": 22360, "fresh": True})()
            with self.assertRaises(KeyboardInterrupt):
                lab.start_fixture(server, args)
            self.assertEqual(seen, [server / f"files.new-{os.getpid()}"], "built outside the confined files/ path")
            self.assertEqual(sorted(p.name for p in (server / "files").iterdir()), ["device", "manifest.sha256"])
            self.assertEqual(sorted(p.name for p in server.iterdir() if p.name.startswith("files")), ["files"])
            self.assertTrue(outside.is_dir())

    def test_a_folder_a_client_locked_never_stops_the_fixture_starting(self):
        def write(root, seed=2026):
            root.mkdir(parents=True)
            (root / "manifest.sha256").write_text("new\n")
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "write_fixture", write), patch.object(lab, "spawn", side_effect=KeyboardInterrupt), \
                contextlib.redirect_stdout(open(os.devnull, "w")), contextlib.redirect_stderr(open(os.devnull, "w")):
            server = Path(directory) / "server"
            outside = Path(directory) / "outside"
            outside.mkdir(mode=0o500)
            locked = server / "files/locked"
            (locked / "deeper").mkdir(parents=True)
            (locked / "outside").symlink_to(outside)
            (server / "files/manifest.sha256").write_text("old\n")
            locked.chmod(0)
            for fresh in (True, False):
                args = type("Args", (), {"address": "127.0.0.1", "port": 22360, "fresh": fresh})()
                with self.assertRaises(KeyboardInterrupt, msg="reached the daemons"):
                    lab.start_fixture(server, args)
                self.assertEqual((server / "files/manifest.sha256").read_text(), "new\n")
            self.assertEqual(sorted(p.name for p in server.iterdir() if p.name.startswith("files")), ["files"])
            self.assertEqual(outside.stat().st_mode & 0o777, 0o500, "a link's target is never opened up")

    def test_an_unreadable_fixture_is_rebuilt_on_an_ordinary_start(self):
        def write(root, seed=2026):
            root.mkdir(parents=True)
            (root / "manifest.sha256").write_text("new\n")
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "write_fixture", write), patch.object(lab, "spawn", side_effect=KeyboardInterrupt), \
                contextlib.redirect_stdout(open(os.devnull, "w")):
            server = Path(directory) / "server"
            (server / "files").mkdir(parents=True)
            (server / "files/manifest.sha256").write_text("old\n")
            (server / "files").chmod(0)
            args = type("Args", (), {"address": "127.0.0.1", "port": 22360, "fresh": False})()
            with self.assertRaises(KeyboardInterrupt, msg="reached the daemons"):
                lab.start_fixture(server, args)
            self.assertEqual((server / "files/manifest.sha256").read_text(), "new\n")

    def test_device_changes_refuse_while_a_run_holds_the_device(self):
        device = {"udid": "TEST", "name": "Test iPhone"}
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "resolve_device", return_value=device), \
                patch.object(lab, "devicectl", side_effect=AssertionError("changed a device in use")), \
                patch.object(lab, "apply_look", side_effect=AssertionError("changed a device in use")), \
                patch.object(lab, "restore_look", side_effect=AssertionError("changed a device in use")), \
                patch.object(lab, "time", wraps=time) as clock:
            clock.monotonic.side_effect = iter(range(0, 10_000, 5)).__next__  # the 3-second grace passes at once
            clock.sleep = lambda seconds: None
            Args = type("Args", (), {"device": None, "production": False, "demo": False})
            with lab.exclusive("device-TEST"):
                for command, extra in [(lab.look_command, {"restore": True, "show": False}),
                                       (lab.voiceover_command, {"state": "on"}),
                                       (lab.rotate_command, {"orientation": "landscapeLeft"}),
                                       (lab.push_command, {"source": "a", "path": "b"}),
                                       (lab.app_command, {"action": "terminate"})]:
                    args = Args()
                    args.__dict__.update(extra)
                    with self.assertRaisesRegex(lab.LabError, "in use", msg=command.__name__):
                        command(args)

    def test_a_fault_waits_for_no_run_holding_the_fixture(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "proxy", side_effect=AssertionError("changed a fault under a run")), \
                patch.object(lab, "time", wraps=time) as clock:
            clock.monotonic.side_effect = iter(range(0, 10_000, 5)).__next__
            clock.sleep = lambda seconds: None
            args = type("Args", (), {"port": 22360, "action": ["clear"]})()
            with lab.exclusive("fixture"), self.assertRaisesRegex(lab.LabError, "in use"):
                lab.fault_command(args)

    def test_a_run_starts_a_fixture_that_was_killed_again_where_it_was(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "start_fixture") as start, patch.object(lab, "stop_fixture"), \
                patch.object(lab, "server_state", return_value={"port": 22370}), \
                contextlib.redirect_stdout(open(os.devnull, "w")):
            (Path(directory) / "server").mkdir()
            (Path(directory) / "server/state.json").write_text(json.dumps(
                {"address": "100.64.0.1", "port": 22370, "pids": {"proxy": 1}, "starts": {"proxy": "long ago"}, "started": "then"}))
            self.assertEqual(lab.running_fixture(), {"port": 22370})
            args = start.call_args[0][1]
            self.assertEqual((args.address, args.port, args.fresh), ("100.64.0.1", 22370, False))
            with patch.object(lab, "fixture_alive", return_value=True):
                start.reset_mock()
                self.assertEqual(lab.running_fixture()["port"], 22370)
                start.assert_not_called()

    def test_driving_a_device_waits_for_no_run_using_it(self):
        device = {"udid": "TEST", "name": "Test iPhone"}
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)), \
                patch.object(lab, "resolve_device", return_value=device), \
                patch.object(lab, "run", return_value=subprocess.CompletedProcess([], 0, "enabled", "")), \
                patch.object(lab, "agent_device_binary", return_value="/usr/bin/true"), \
                patch.object(lab.subprocess, "call", return_value=0) as call, \
                patch.object(lab, "time", wraps=time) as clock:
            clock.monotonic.side_effect = iter(range(0, 10_000, 5)).__next__
            clock.sleep = lambda seconds: None
            Args = type("Args", (), {"device": None})
            tap, listing = Args(), Args()
            tap.words, listing.words = ["--", "press", "@e3"], ["devices"]
            with lab.exclusive("device-TEST"):
                with self.assertRaisesRegex(lab.LabError, "in use"):
                    lab.drive_command(tap)
                self.assertEqual(lab.drive_command(listing), 0, "listing devices changes nothing")
            call.assert_called_once()
            self.assertEqual(lab.drive_command(tap), 0)

    def test_every_transfer_journey_starts_on_the_shaped_link(self):
        sent = []
        with patch.object(lab, "proxy", side_effect=lambda line: sent.append(line) or "ok"), \
                contextlib.redirect_stdout(open(os.devnull, "w")):
            hooks = lab.Hooks(fixture=True, transfer_port=22360)
            hooks("Test Case '-[RemoteFilesTests.DeviceChannelAcceptanceTests testOutagesOnThePhonesSocket]' started.")
            hooks("Test Case '-[RemoteFilesUITests.RealServerUITests testUploadFilesSendsAFileChosenInTheSystemPicker]' started.")
            hooks("Test Case '-[RemoteFilesUITests.RealServerUITests testUploadFilesSendsAFileChosenInTheSystemPicker]' passed (9.0 seconds).")
            lab.Hooks(fixture=True)("Test Case '-[RemoteFilesUITests.RealServerUITests testPreparePublicIdentity]' started.")
        self.assertEqual(sent, [f"22360 shape 0ms 0ms 0% {lab.TRANSFER_RATE}"])

    def test_only_the_apps_own_recent_crash_reports_are_copied(self):
        def entry(path, directory=False):
            return {"relativePath": path, "resources": {"isDirectory": directory}}

        listing = {"files": [entry("RemoteFiles-2026-12-28-120000.ips"), entry("Retired/RemoteFiles-2026-12-28-120001.ips"),
                             entry("RemoteFiles-2026-12-28-115900.ips"), entry("Gmail-2026-12-28-120000.ips"),
                             entry("RemoteFiles-2026-12-28-120002", directory=True), entry("RemoteFiles.ips")]}
        copied = []

        def devicectl(*args, **_):
            if args[:3] == ("device", "info", "files"):
                return listing
            copied.append((args[args.index("--source") + 1], args[args.index("--destination") + 1]))
            return {}

        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "devicectl", devicectl):
            kept = lab.crash_reports({"udid": "U"}, lab.datetime.datetime(2026, 12, 28, 12, 0, 3), Path(directory) / "crashes")
        self.assertEqual(kept, ["RemoteFiles-2026-12-28-120000.ips", "RemoteFiles-2026-12-28-120001.ips"])
        self.assertEqual(copied, [(name, str(Path(directory) / "crashes" / Path(name).name)) for name in
                                  ("RemoteFiles-2026-12-28-120000.ips", "Retired/RemoteFiles-2026-12-28-120001.ips")])

    def test_evidence_folders_started_in_the_same_second_are_separate(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "LOGS", Path(directory)):
            first, second = lab.evidence_dir("test-ui"), lab.evidence_dir("test-ui")
            self.assertNotEqual(first, second)
            self.assertTrue(first.is_dir() and second.is_dir())

    def test_a_command_ignoring_sigterm_is_killed_after_its_timeout(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "STOP_GRACE", 0.5):
            begun = time.monotonic()
            code, timed_out = lab.stream(["/bin/sh", "-c", "trap '' TERM; echo ready; sleep 30"], Path(directory) / "log", 0.5)
            self.assertTrue(timed_out)
            self.assertNotEqual(code, 0)
            self.assertLess(time.monotonic() - begun, 10)

    def test_a_command_that_exits_as_it_is_stopped_does_not_hide_why(self):
        def exited(group, _):
            os.kill(group, signal.SIGKILL)
            raise PermissionError("Operation not permitted")  # What macOS says of an exited group.

        def interrupt(_):
            raise KeyboardInterrupt
        with tempfile.TemporaryDirectory() as directory, patch.object(lab.os, "killpg", side_effect=exited), \
                self.assertRaises(KeyboardInterrupt):
            lab.stream(["/bin/sh", "-c", "echo ready; exec sleep 30"], Path(directory) / "log", 60, on_line=interrupt)

    def test_fixture_daemons_do_not_inherit_an_agents_session(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.dict(os.environ, {"CLAUDE_CODE_SESSION_ID": "agent", "SOME_TOKEN": "secret", "PATH": "/usr/bin:/bin"}):
            log = Path(directory) / "env.log"
            lab.spawn(["/usr/bin/env"], log).wait()
            names = {line.split("=", 1)[0] for line in log.read_text().splitlines()}
        self.assertIn("PATH", names)
        self.assertFalse(names & {"CLAUDE_CODE_SESSION_ID", "SOME_TOKEN"})

    def test_a_transfer_journey_chosen_alone_still_gets_the_apps_key_authorised(self):
        Args = type("Args", (), {})
        journey = "RemoteFilesUITests/RealServerUITests/testUploadFilesSendsAFileChosenInTheSystemPicker"
        alone = Args(); alone.suite, alone.only = [], [journey]
        targets, channel, transfers, fixture = lab.selection(alone)
        self.assertEqual(targets, [lab.SUITES["transfers"][0], journey])
        self.assertTrue(transfers and fixture and not channel)
        suite = Args(); suite.suite, suite.only = ["transfers"], []
        self.assertEqual(lab.selection(suite)[0], lab.SUITES["transfers"], "no duplicate")
        channel_only = Args(); channel_only.suite, channel_only.only = ["channel"], []
        self.assertEqual(lab.selection(channel_only)[0], lab.SUITES["channel"])
        whole = Args(); whole.suite, whole.only = [], ["RemoteFilesUITests/RealServerUITests"]
        with self.assertRaisesRegex(lab.LabError, "--suite transfers"):
            lab.selection(whole)

    def test_a_lock_probed_for_an_instant_is_not_in_use(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(lab, "HOME", Path(directory)):
            (Path(directory) / "locks").mkdir()
            probe = open(Path(directory) / "locks/fixture.lock", "a+")
            lab.fcntl.flock(probe, lab.fcntl.LOCK_EX | lab.fcntl.LOCK_NB)
            release = __import__("threading").Timer(0.5, lambda: lab.fcntl.flock(probe, lab.fcntl.LOCK_UN))
            release.start()
            with lab.exclusive("fixture"):
                pass
            release.join()
            probe.close()

    def test_stop_finds_sessions_serving_the_fixture_only(self):
        listing = ("  101 /usr/libexec/sftp-server -d /lab/server/files\n"
                   "  102 /usr/bin/sandbox-exec -f /lab/server/sftp.sb /usr/libexec/sftp-server -d /lab/server/files\n"
                   "  103 /usr/libexec/sftp-server -d /elsewhere/files\n  104 vim /lab/server/files\n")
        self.assertEqual(lab.sftp_sessions("/lab/server/files", listing), [101, 102])

    def test_the_runner_plan_is_private_and_removed_however_the_run_ends(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "Lab.xctestrun"
            with open(source, "wb") as handle:
                plistlib.dump({"__xctestrun_metadata__": {"FormatVersion": 2},
                               "TestConfigurations": [{"TestTargets": [{"BlueprintName": "T"}]}]}, handle)
            with self.assertRaises(RuntimeError):
                with lab.configured_xctestrun(source, {"DEVICE_CLIENT_KEY": "secret"}, "dark look") as plan:
                    self.assertEqual(os.stat(plan).st_mode & 0o777, 0o600)
                    with open(plan, "rb") as handle:
                        target = plistlib.load(handle)["TestConfigurations"][0]["TestTargets"][0]
                    self.assertEqual(target["EnvironmentVariables"]["DEVICE_CLIENT_KEY"], "secret")
                    raise RuntimeError("hooks.finish failed")
            self.assertEqual(sorted(p.name for p in Path(directory).iterdir()), ["Lab.xctestrun"])

    def test_provisioning_profile_matching_and_require_direct(self):
        self.assertTrue(lab.application_id_matches(f"{lab.TEAM}.*", "dev.iris.RemoteFilesLab"))
        self.assertTrue(lab.application_id_matches(f"{lab.TEAM}.dev.iris.*", "dev.iris.RemoteFilesLab"))
        self.assertTrue(lab.application_id_matches(f"{lab.TEAM}.dev.iris.RemoteFilesLab", "dev.iris.RemoteFilesLab"))
        self.assertFalse(lab.application_id_matches(f"{lab.TEAM}.dev.other.*", "dev.iris.RemoteFilesLab"))
        self.assertFalse(lab.application_id_matches("OTHERTEAM1.*", "dev.iris.RemoteFilesLab"))

        now = lab.datetime.datetime(2026, 12, 31, tzinfo=lab.datetime.timezone.utc)
        valid_plist = {
            "Name": "iOS Team Provisioning Profile: *",
            "UUID": "valid-uuid",
            "TeamIdentifier": [lab.TEAM],
            "ExpirationDate": lab.datetime.datetime(2027, 11, 17, tzinfo=lab.datetime.timezone.utc),
            "Entitlements": {"application-identifier": f"{lab.TEAM}.*"},
            "ProvisionedDevices": ["UDID-IPAD"],
        }
        other_team_plist = {
            **valid_plist,
            "UUID": "other-team-uuid",
            "TeamIdentifier": ["OTHERTEAM1"],
            "Entitlements": {"application-identifier": "OTHERTEAM1.*"},
        }
        expired_plist = {**valid_plist, "UUID": "old-uuid",
                         "ExpirationDate": lab.datetime.datetime(2026, 1, 1, tzinfo=lab.datetime.timezone.utc)}
        iphone_only = {**valid_plist, "UUID": "phone-uuid", "ProvisionedDevices": ["UDID-IPHONE"]}

        with tempfile.TemporaryDirectory() as directory:
            pdir = Path(directory)
            (pdir / "valid.mobileprovision").write_bytes(b"v")
            (pdir / "other-team.mobileprovision").write_bytes(b"o")
            (pdir / "expired.mobileprovision").write_bytes(b"e")
            (pdir / "phone.mobileprovision").write_bytes(b"p")
            mapping = {
                str((pdir / "valid.mobileprovision").resolve()): valid_plist,
                str((pdir / "other-team.mobileprovision").resolve()): other_team_plist,
                str((pdir / "expired.mobileprovision").resolve()): expired_plist,
                str((pdir / "phone.mobileprovision").resolve()): iphone_only,
            }
            with patch.object(lab, "decode_profile", side_effect=lambda p: mapping.get(str(p.resolve()))):
                ipad_matches = lab.matching_profiles("UDID-IPAD", directories=[pdir], now=now)
                self.assertEqual([m["uuid"] for m in ipad_matches], ["valid-uuid"])
                missing = lab.matching_profiles("UDID-OTHER", directories=[pdir], now=now)
                self.assertEqual(missing, [])
            with patch.object(lab, "decode_profile", side_effect=lambda p: other_team_plist if p.name == "other-team.mobileprovision" else None):
                self.assertEqual(lab.matching_profiles("UDID-IPAD", directories=[pdir], now=now), [])

        device = {"name": "Iris iPad", "model": "iPad", "type": "iPad", "os": "27.3", "build": "1",
                  "udid": "UDID-IPAD", "transport": "wifi"}
        relayed_tailnet = {"Peer": {"p1": {"OS": "iOS", "HostName": "localhost", "DNSName": "iris-ipad.ts.net.",
                                           "Online": True, "CurAddr": "", "Relay": "lhr", "TailscaleIPs": ["100.64.0.2"]}}}
        with patch.object(lab, "matching_profiles", return_value=[]), \
                patch.object(lab, "readiness", return_value=[("locked", True)]):
            checks = lab.device_checks(device, relayed_tailnet, require_direct=True)
            by_name = {c["check"]: c for c in checks}
            self.assertEqual(by_name["profile"]["status"], "fail")
            self.assertIn("HUMAN:", by_name["profile"]["fix"])
            self.assertEqual(by_name["tailnet"]["status"], "fail")

        with patch.object(lab, "tailscale_status", return_value=relayed_tailnet):
            with self.assertRaisesRegex(lab.LabError, "--require-direct"):
                lab.assert_direct_tailnet(device)


if __name__ == "__main__":
    unittest.main()
