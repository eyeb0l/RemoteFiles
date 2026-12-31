"""Offline fixture regressions. No guest, host SSH configuration, network or third-party imports."""
import asyncio
from contextlib import asynccontextmanager, nullcontext, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, patch

import qemu_sftp_fixture as fixture


ROOT = Path("/private/tmp/remotefiles-openssh.synthetic")


def manifest(data):
    return {name: (len(content), hashlib.sha256(content).hexdigest()) if content is not None else None
            for name, content in data.items()}


class PreparationTests(unittest.TestCase):
    def test_guest_space_uses_sftp_available_blocks_and_inodes_and_fails_closed(self):
        vm = fixture.Fixture(ROOT, 23456, None)
        sftp = SimpleNamespace(statvfs=AsyncMock())
        vm.transfer = lambda operation: asyncio.run(operation(sftp))
        fields = dict(frsize=4096, blocks=2000, bavail=1000, files=5000, favail=3000)
        sftp.statvfs.return_value = SimpleNamespace(**fields)
        vm.require_space(4096000, 3000)
        sftp.statvfs.assert_awaited_once_with(ROOT)
        for change in (dict(bavail=999), dict(favail=2999), dict(frsize=0), dict(bavail=2001),
                       dict(favail=5001), dict(blocks=1 << 40), dict(favail=None),
                       dict(files=(1 << 64) - 1, favail=(1 << 64) - 1)):
            sftp.statvfs.return_value = SimpleNamespace(**dict(fields, **change))
            with self.subTest(change=change), self.assertRaises(OSError):
                vm.require_space(4096000, 3000)
        sftp.statvfs.side_effect = NotImplementedError("statvfs unavailable")
        with self.assertRaisesRegex(NotImplementedError, "statvfs unavailable"):
            vm.require_space(1, 1)

    def test_only_the_authenticated_image_reaches_preparation(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "base"
            source.write_bytes(b"image")
            source.with_suffix(".link").symlink_to(source)
            for name, error in (("base", ValueError), ("base.link", OSError)):
                with self.assertRaises(error):
                    fixture.copy_verified_image(Path(directory) / name, Path(directory) / "bad")
            with patch.object(fixture, "IMAGE_BYTES", 5), self.assertRaisesRegex(ValueError, "digest"):
                fixture.copy_verified_image(source, Path(directory) / "untrusted")
            copy = Path(directory) / "verified"
            with patch.object(fixture, "IMAGE_BYTES", 5), patch.object(fixture, "IMAGE_SHA256", hashlib.sha256(b"image").hexdigest()):
                fixture.copy_verified_image(source, copy)
            self.assertEqual(copy.read_bytes(), b"image")
            self.assertEqual(copy.stat().st_mode & 0o777, 0o400)

    def test_seed_contains_only_the_disposable_identity_and_sftp_jail(self):
        data = fixture.cloud_config(ROOT, "server private", "server public", "client public")
        self.assertNotIn("runcmd", data)
        self.assertNotIn("bootcmd", data)
        self.assertFalse(data["ssh_pwauth"])
        self.assertTrue(data["disable_root"])
        self.assertFalse(data["allow_public_ssh_keys"])
        self.assertEqual(data["users"], [dict(name="rfbench", homedir="/srv/avalanche" + str(ROOT),
                                             shell="/usr/sbin/nologin", lock_passwd=True)])
        files = {item["path"]: item["content"] for item in data["write_files"]}
        self.assertEqual(files["/etc/ssh/avalanche.keys"], 'restrict,command="internal-sftp" client public')
        config = files["/etc/ssh/sshd_config.d/00-avalanche.conf"].splitlines()
        for line in ("AuthenticationMethods publickey", "PermitRootLogin no", "PasswordAuthentication no",
                     "KbdInteractiveAuthentication no", "DisableForwarding yes", "PermitTTY no", "UsePAM yes",
                     "ChrootDirectory /srv/avalanche", f"ForceCommand internal-sftp -d {ROOT}"):
            self.assertIn(line, config)
        with self.assertRaises(ValueError):
            fixture.cloud_config(ROOT / "../untrusted", "", "", "")

    def test_pin_and_client_key_never_come_from_personal_ssh_settings(self):
        client = SimpleNamespace(__version__="2.24.1", import_public_key=lambda key: key, import_private_key=lambda key: key)
        with tempfile.TemporaryDirectory() as directory, patch.dict("sys.modules", asyncssh=client):
            root = Path(directory)
            (root / "host.pub").write_bytes(b"pinned server")
            (root / "plain").write_bytes(b"only client key")
            options = fixture.client_options(root)
        self.assertEqual(options["known_hosts"], ([b"pinned server"], [], []))
        self.assertEqual(options["client_keys"], [b"only client key"])
        self.assertIsNone(options["config"])
        self.assertIsNone(options["agent_path"])
        self.assertTrue(options["disable_trivial_auth"])
        for option in ("password_auth", "kbdint_auth", "host_based_auth", "gss_auth", "gss_kex"):
            self.assertFalse(options[option])

    def test_machine_uses_disposable_writes_and_only_supplied_network(self):
        command = fixture.machine_command(["-netdev", "isolated"])
        self.assertEqual(command[-2:], ["-netdev", "isolated"])
        self.assertIn("-nodefaults", command)
        self.assertIn("-no-user-config", command)
        self.assertEqual(command[command.index("-M") + 1], "virt")
        self.assertNotIn("-virtfs", command)
        self.assertNotIn("-fsdev", command)
        drives = [command[i + 1] for i, arg in enumerate(command) if arg == "-drive"]
        self.assertEqual(len(drives), 4)
        self.assertIn("readonly=on", drives[0])
        self.assertIn("readonly=on", drives[3])
        self.assertTrue(drives[1].endswith("file=vars.fd"))
        self.assertTrue(drives[2].endswith("file=disk.qcow2"))

    def test_startup_failure_stops_the_marker_waiter_immediately(self):
        for machine_code, filter_code in ((1, None), (None, 1)):
            machine = Mock()
            machine.poll.return_value = machine_code
            packet_filter = Mock()
            packet_filter.poll.return_value = filter_code
            waiter = Mock()
            waiter.poll.return_value = None
            with patch.object(fixture.subprocess, "Popen", return_value=nullcontext(waiter)), \
                    self.assertRaisesRegex(RuntimeError, "exited during startup"):
                fixture.wait_for_boot(machine, packet_filter, ROOT)
            waiter.terminate.assert_called_once_with()
            waiter.wait.assert_called_once_with(timeout=10)

    def test_ssh_client_rejects_wrong_jail_before_any_file_operation(self):
        @asynccontextmanager
        async def session(value):
            yield value

        vm = fixture.Fixture(ROOT, 23456, None)
        sftp = SimpleNamespace(realpath=AsyncMock(return_value=str(ROOT)), listdir=AsyncMock(return_value=["private", "etc"]))
        connection = Mock()
        connection.start_sftp_client.return_value = session(sftp)
        client = Mock()
        client.connect.return_value = session(connection)
        operation = AsyncMock()
        with patch.dict("sys.modules", asyncssh=client), patch.object(fixture, "client_options", return_value={}), \
                self.assertRaisesRegex(ValueError, "jail"):
            vm.transfer(operation)
        client.connect.assert_called_once_with("127.0.0.1", 23456)
        connection.start_sftp_client.assert_called_once_with(sftp_version=3)
        operation.assert_not_called()


class LocalSFTP:
    """Only the SFTP file API used by the staging and independent verifier, below a fresh temp root."""

    def __init__(self, local_root, jail):
        self.local_root, self.jail = local_root, jail

    def path(self, remote):
        return self.jail / remote.relative_to(self.local_root)

    async def statvfs(self, path):
        if path != self.local_root:
            raise ValueError("Expected the jailed fixture root")
        return SimpleNamespace(frsize=4096, blocks=2_000_000, bavail=1_000_000, files=500_000, favail=400_000)

    async def mkdir(self, path):
        self.path(path).mkdir()

    async def makedirs(self, path):
        self.path(path).mkdir(parents=True)

    async def rename(self, source, target):
        self.path(source).rename(self.path(target))

    async def lstat(self, path):
        info = self.path(path).lstat()
        return SimpleNamespace(permissions=info.st_mode, size=info.st_size, nlink=info.st_nlink)

    async def scandir(self, path):
        for item in self.path(path).iterdir():
            yield SimpleNamespace(filename=item.name, attrs=await self.lstat(path / item.name))

    @asynccontextmanager
    async def open(self, path, mode):
        with self.path(path).open(mode) as stream:
            async def read(size):
                return stream.read(size)

            async def write(data):
                return stream.write(data)

            yield SimpleNamespace(read=read, write=write)


class GuestCaseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name) / "host"
        self.vm = fixture.Fixture(root, 23456, None)
        self.server = LocalSFTP(root, Path(temporary.name) / "jail")
        self.vm.transfer = lambda operation: asyncio.run(operation(self.server))
        self.data = {".hidden": b"", "empty folder": None, "sub": None, "sub/東京 notes": b"abcdef" * 12000}
        self.expected = manifest(self.data)
        for part in ("empty", "browse", "source"):
            (self.vm.tree / part).mkdir(parents=True)
        for name, data in self.data.items():
            target = self.vm.tree / "source" / name
            target.mkdir() if data is None else target.write_bytes(data)
        self.vm.stage(self.expected, {})
        self.remote = self.server.path(self.vm.tree)
        self.packet = {key: dict(matched_frames=10, queued_frames=0) for key in ("to_guest", "from_guest")}
        self.packet.update(rtt_ms=40, loss_percent=1, seed=19, initial_connections=1)
        control = patch.object(fixture, "configure", side_effect=lambda p, r, l, s: (
            self.packet if (r, l, s) == (0, 0, 0) else dict(rtt_ms=0, loss_percent=0, seed=0)))
        self.configure = control.start()
        self.addCleanup(control.stop)

    def measure(self):
        return self.vm.measure(rtt_ms=40, loss_percent=1, seed=19)

    def test_independent_remote_output_check_and_fresh_arm(self):
        self.assertEqual(self.vm.environment["REMOTEFILES_SFTP_PORT"], "23456")
        with self.measure() as sample:
            self.vm.transfer(lambda sftp: fixture.put_tree(sftp, self.vm.tree / "source",
                                                           self.vm.tree / "output", self.expected))
        self.assertEqual(sample, self.packet)
        self.assertFalse((self.vm.tree / "output").exists())
        with self.assertRaises(RuntimeError), self.measure():
            pass
        self.vm.verify(self.expected, writes=True)
        self.assertFalse((self.remote / "output").exists())
        with self.measure():
            self.assertEqual(list((self.remote / "output").iterdir()), [])
        self.vm.verify(self.expected, writes=False)
        self.vm.stage(self.expected, {})  # a fresh case uses the same path, without stale output
        self.assertTrue((self.remote / "source/.hidden").exists())

    def test_wrong_hash_even_at_same_size_cannot_pass(self):
        with self.measure():
            (self.remote / "source/sub/東京 notes").write_bytes(b"z" * 72000)
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            self.vm.verify(self.expected, writes=False)

    def test_known_hardlink_alias_fails_even_with_the_right_names_and_hashes(self):
        with self.measure():
            self.vm.transfer(lambda sftp: fixture.put_tree(sftp, self.vm.tree / "source",
                                                           self.vm.tree / "output", self.expected))
            output = self.remote / "output/.hidden"
            output.unlink()
            os.link(self.remote / "source/.hidden", output)
        with self.assertRaisesRegex(ValueError, "Hard-linked"):
            self.vm.verify(self.expected, writes=True)

    def test_v3_without_link_counts_still_rechecks_same_size_files_after_every_sample(self):
        original = self.server.lstat

        async def v3(path):
            attrs = await original(path)
            attrs.nlink = None
            return attrs

        self.server.lstat = v3
        with self.measure():
            pass
        self.vm.verify(self.expected, writes=False)
        with self.measure():
            (self.remote / "source/sub/東京 notes").write_bytes(b"x" * 72000)
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            self.vm.verify(self.expected, writes=False)

    def test_upload_stages_no_payload_and_requires_a_fresh_independent_readback(self):
        self.vm.stage(self.expected, {}, upload_only=True)
        self.assertEqual(list((self.remote / "source").iterdir()), [])
        with self.measure():
            self.vm.transfer(lambda sftp: fixture.put_tree(sftp, self.vm.tree / "source",
                                                           self.vm.tree / "output", self.expected))
        self.vm.verify(self.expected, writes=True)
        with self.measure():
            self.assertEqual(list((self.remote / "output").iterdir()), [])
        with self.assertRaisesRegex(ValueError, "requires remote output"):
            self.vm.verify(self.expected, writes=False)
        with self.assertRaisesRegex(ValueError, "Missing"):
            self.vm.verify(self.expected, writes=True)

    def test_upload_reference_cannot_be_changed_by_mutating_the_callers_manifest(self):
        self.vm.stage(self.expected, {}, upload_only=True)
        with self.measure():
            self.expected.clear()
        with self.assertRaisesRegex(ValueError, "manifest changed"):
            self.vm.verify(self.expected, writes=True)

    def test_missing_empty_directory_and_unexpected_output_fail(self):
        with self.measure():
            (self.remote / "source/empty folder").rmdir()
        with self.assertRaisesRegex(ValueError, "Missing"):
            self.vm.verify(self.expected, writes=False)
        (self.remote / "source/empty folder").mkdir()
        (self.remote / "output/.partial").write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "unexpected"):
            self.vm.verify(self.expected, writes=False)

    def test_non_regular_remote_source_is_never_followed(self):
        with self.measure():
            hidden = self.remote / "source/.hidden"
            hidden.unlink()
            hidden.symlink_to(self.vm.tree / "source/.hidden")
        with self.assertRaisesRegex(ValueError, "type"):
            self.vm.verify(self.expected, writes=False)

    def test_failed_sample_disables_shaping_and_blocks_reuse(self):
        with self.assertRaisesRegex(RuntimeError, "interrupted"), self.measure():
            raise RuntimeError("interrupted")
        self.configure.assert_called_with(None, 0, 0, 0)
        with self.assertRaises(RuntimeError), self.measure():
            pass
        with self.assertRaises(RuntimeError):
            self.vm.verify(self.expected, writes=False)

    def test_failed_profile_check_blocks_reuse(self):
        self.packet["seed"] = 99
        with self.assertRaisesRegex(ValueError, "profile"), self.measure():
            pass
        with self.assertRaises(RuntimeError):
            self.vm.stage(self.expected, {})

    def test_verification_must_follow_filter_drain_and_use_original_manifest(self):
        with self.measure():
            with self.assertRaises(RuntimeError):
                self.vm.verify(self.expected, writes=False)
        with self.assertRaisesRegex(ValueError, "manifest changed"):
            self.vm.verify({}, writes=False)

    def test_no_guest_packets_is_not_success(self):
        self.packet["from_guest"]["matched_frames"] = 0
        with self.assertRaisesRegex(ValueError, "Missing"), self.measure():
            pass

    def test_missing_opening_count_is_not_inferred_from_frame_counts(self):
        del self.packet["initial_connections"]
        with self.assertRaisesRegex(ValueError, "guest TCP connection count"), self.measure():
            pass

    def test_unsafe_or_missing_ancestors_cannot_be_uploaded(self):
        for bad in ("../file", "/file", "sub/file", "a\\b", "a\nb", "a\x00b"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                asyncio.run(fixture.put_tree(self.server, self.vm.tree / "source", self.vm.tree / "output", {bad: None}))


class SmokeTests(unittest.TestCase):
    def run_offline(self, output, repeats, openings=1):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "host"
            vm = fixture.Fixture(root, 23456, None)
            server = LocalSFTP(root, Path(directory) / "jail")
            vm.transfer = lambda operation: asyncio.run(operation(server))
            previous = dict(rtt_ms=0, loss_percent=0, seed=0)

            def configure(process, rtt_ms, loss_percent, seed):
                nonlocal previous
                packet = dict(matched_frames=100, queued_frames=0, dropped_frames=loss_percent,
                              repeated_data_ranges=repeats if loss_percent else 0)
                current = dict(rtt_ms=rtt_ms, loss_percent=loss_percent, seed=seed,
                               initial_connections=openings, to_guest=packet, from_guest=packet)
                previous, result = current, previous
                return result

            with patch.object(fixture, "guest", return_value=nullcontext(vm)), \
                    patch.object(fixture, "configure", side_effect=configure), redirect_stdout(output):
                fixture.smoke(None)

    def test_two_verified_records_only_after_complete_smoke(self):
        output = io.StringIO()
        self.run_offline(output, repeats=1)
        records = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertEqual([row["profile"]["loss_percent"] for row in records], [0, 1])
        self.assertTrue(all(row["manifestVerified"] and row["imageSHA256"] == fixture.IMAGE_SHA256 for row in records))

    def test_configured_loss_without_data_recovery_never_emits_a_success(self):
        output = io.StringIO()
        with self.assertRaisesRegex(ValueError, "No repeated TCP"):
            self.run_offline(output, repeats=0)
        self.assertEqual(output.getvalue(), "")

    def test_extra_connection_invalidates_the_single_transfer_smoke(self):
        output = io.StringIO()
        with self.assertRaisesRegex(ValueError, "single guest TCP connection"):
            self.run_offline(output, repeats=1, openings=2)
        self.assertEqual(output.getvalue(), "")


if __name__ == "__main__":
    unittest.main()
