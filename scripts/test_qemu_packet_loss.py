"""Exercise the optional guest filter with synthetic frames and Unix sockets. No QEMU or VM needed."""
import asyncio
import contextlib
import io
import json
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
import sys
import time
import unittest
from unittest.mock import Mock

import qemu_packet_loss as loss
import qemu_sftp_fixture as guest


BASE = ["--host-port", "23001", "--guest-port", "22401", "--loss-percent", "25", "--seed", "19"]


def frame(to_guest=True, port=22401, ip="10.0.2.15", options=b"", payload=b"synthetic", sequence=1,
          client_port=47000, flags=0x10):
    """Ethernet/IPv4/TCP, no checksums needed by this filter."""
    guest, client = (socket.inet_aton(ip), port), (socket.inet_aton("10.0.2.2"), client_port)
    (source, sport), (destination, dport) = (client, guest) if to_guest else (guest, client)
    tcp = struct.pack("!HHIIBBHHH", sport, dport, sequence, 1, 0x50, flags, 4096, 0, 0) + payload
    ip = struct.pack("!BBHHHBBH4s4s", 0x45 + len(options) // 4, 0, 20 + len(options) + len(tcp),
                     0, 0x4000, 64, 6, 0, source, destination)
    return b"\x00" * 12 + b"\x08\x00" + ip + options + tcp


def packet(data):
    return struct.pack("!I", len(data)) + data


class FilterTests(unittest.TestCase):
    def test_matches_only_the_guest_endpoint_in_the_correct_direction(self):
        for to_guest in (True, False):
            for data in (frame(to_guest), frame(to_guest, options=b"\x01" * 4), frame(to_guest, payload=b"")):
                self.assertTrue(loss.matches(data, to_guest, 22401))
                self.assertFalse(loss.matches(data, not to_guest, 22401))
            for other in (frame(to_guest, port=22), frame(to_guest, ip="10.0.2.16")):
                self.assertFalse(loss.matches(other, to_guest, 22401))

    def test_unsupported_fragmented_and_malformed_frames_pass_through(self):
        data = frame()
        for end in range(len(data)):
            self.assertFalse(loss.matches(data[:end], True, 22401))
        for offset, value in ((12, 0x86), (14, 0x65), (14, 0x44), (17, 20), (20, 0x20), (21, 1),
                              (23, 17), (46, 0x40), (46, 0xf0)):
            changed = bytearray(data)
            changed[offset] = value
            self.assertFalse(loss.matches(changed, True, 22401), offset)

    def test_invalid_arguments_fail_before_binding(self):
        for option, value in (("--loss-percent", "-1"), ("--loss-percent", "101"), ("--loss-percent", "nan"),
                              ("--rtt-ms", "inf"), ("--guest-port", "22"), ("--host-port", "65536"), ("--bind", "0.0.0.0")):
            with self.subTest(option=option, value=value), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                loss.arguments([*BASE, option, value])

    def test_flow_admission_requires_a_fresh_syn_and_rejects_ambiguous_reuse(self):
        flows = loss.ProfileFlows()
        syn = frame(flags=0x02, payload=b"", options=b"\x01" * 4)
        self.assertTrue(flows.admits(syn, True))
        self.assertTrue(flows.admits(syn, True))  # retransmit after a lost SYN
        self.assertTrue(flows.admits(frame(False, flags=0x12), False))
        self.assertFalse(flows.admits(frame(False, client_port=47001), False))
        with self.assertRaisesRegex(ValueError, "reuse"):
            flows.admits(frame(flags=0x02, sequence=2), True)
        self.assertTrue(flows.admits(frame(False, flags=0x11), False))
        self.assertTrue(flows.admits(frame(), True))  # final ACK
        self.assertEqual(flows.initial_connections, 1)
        with self.assertRaisesRegex(ValueError, "reuse"):
            flows.admits(syn, True)
        flows.advance()
        self.assertFalse(flows.admits(frame(), True))
        self.assertFalse(flows.admits(frame(False), False))
        self.assertEqual(flows.initial_connections, 0)
        with self.assertRaisesRegex(ValueError, "reuse"):
            flows.admits(syn, True)


class FramingTests(unittest.IsolatedAsyncioTestCase):
    async def test_fresh_extra_syn_counts_even_when_it_is_the_only_drop(self):
        flows = loss.ProfileFlows()
        self.assertTrue(flows.admits(frame(flags=0x02, payload=b""), True))
        flows.advance()
        syn = frame(client_port=47001, flags=0x02, payload=b"")
        ack = frame(client_port=47001, payload=b"")
        late = frame(flags=0x11, payload=b"")
        extra = frame(client_port=47002, flags=0x02, payload=b"")
        # Seed 19 drops eligible TX frame four. The retired FIN consumes
        # no draw, so an unrelated new connection supplies the only drop.
        reader = asyncio.StreamReader()
        reader.feed_data(b"".join(map(packet, (syn, syn, ack, late, extra))))
        reader.feed_eof()
        writer = Mock(spec=asyncio.StreamWriter)
        tx = loss.Direction(loss.arguments(BASE), "tx", flows)
        await tx.relay(reader, writer)
        self.assertEqual([call.args[0] for call in writer.write.call_args_list],
                         list(map(packet, (syn, syn, ack, late))))
        self.assertEqual((tx.stats["matched_frames"], tx.stats["dropped_frames"]), (4, 1))
        self.assertEqual(flows.initial_connections, 2)
        self.assertTrue(flows.admits(extra, True))  # retry of the dropped opening
        self.assertEqual(flows.initial_connections, 2)

    async def test_truncated_or_unbounded_chardev_records_cannot_be_forwarded(self):
        original = asyncio.all_tasks()
        for data, error in ((b"\x00", asyncio.IncompleteReadError), (packet(frame())[:-1], asyncio.IncompleteReadError),
                            (packet(b""), ValueError), (struct.pack("!I", loss.MAX_FRAME + 1), ValueError)):
            reader = asyncio.StreamReader()
            reader.feed_data(data)
            reader.feed_eof()
            with self.subTest(size=len(data)), self.assertRaises(error):
                await loss.Direction(loss.arguments(BASE), "tx").relay(reader, None)
            self.assertEqual(asyncio.all_tasks(), original)


class SocketTests(unittest.TestCase):
    def start(self, percent, rtt=0, controlled=False):
        options = ["--host-port", "23001", "--sftp-only-guest", "--control-stdin"] if controlled else BASE
        port = 22 if controlled else 22401
        self.process = subprocess.Popen([sys.executable, "-B", loss.__file__, *options,
                                         "--loss-percent", str(percent), "--rtt-ms", str(rtt)],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
        self.addCleanup(self.stop)
        args = self.event("ready")["qemu_args"]
        self.assertEqual(args[:4], ["-netdev", f"user,id=n0,restrict=on,ipv6=off,hostfwd=tcp:127.0.0.1:23001-10.0.2.15:{port}",
                                    "-device", "virtio-net-pci,netdev=n0"])
        self.paths = {}
        for kind, spec in zip(args[4::2], args[5::2]):
            if kind == "-chardev":
                fields = dict(field.split("=", 1) for field in spec.split(",")[1:])
                self.paths[fields["id"]] = Path(fields["path"])
        self.assertEqual(len(self.paths), 4)
        self.directory = next(iter(self.paths.values())).parent
        self.assertEqual(self.directory.stat().st_mode & 0o777, 0o700)
        for queue in ("tx", "rx"):
            self.assertIn(f"filter-redirector,id=rf-{queue},netdev=n0,queue={queue},"
                          f"outdev=rf-{queue}-out,indev=rf-{queue}-in", args)

    def event(self, expected):
        self.assertTrue(select.select([self.process.stdout], [], [], 5)[0], f"missing {expected}")
        record = json.loads(self.process.stdout.readline())
        self.assertEqual(record["event"], expected)
        return record

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
        try:
            _, errors = self.process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.communicate()
            self.fail("filter failed to stop")
        self.assertEqual(errors, b"")
        self.assertEqual(self.process.returncode, 0)
        self.assertFalse(self.directory.exists())

    def connect(self):
        self.channels = {}
        for name, path in self.paths.items():
            channel = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.addCleanup(channel.close)
            channel.settimeout(5)
            channel.connect(str(path))
            self.channels[name] = channel
        self.event("connected")

    def exchange(self, queue, data, expected):
        outgoing = self.channels[f"rf-{queue}-out"]
        outgoing.sendall(data[:2])  # a split prefix and multiple frames in one stream
        outgoing.sendall(data[2:])
        received = bytearray()
        while len(received) < len(expected):
            part = self.channels[f"rf-{queue}-in"].recv(len(expected) - len(received))
            if not part:
                break
            received.extend(part)
        self.assertEqual(received, expected)

    def finish(self):
        for queue in ("tx", "rx"):
            self.channels[f"rf-{queue}-out"].shutdown(socket.SHUT_WR)
        report = self.event("closed")
        self.assertEqual(self.process.wait(timeout=5), 0)
        for queue in ("tx", "rx"):
            self.assertEqual(self.channels[f"rf-{queue}-in"].recv(1), b"")  # no extra frames
        return report

    def test_complete_matching_frames_are_lost_and_management_frames_are_intact(self):
        self.start(100)
        self.connect()
        for queue in ("tx", "rx"):
            target = packet(frame(queue == "tx"))
            management = packet(frame(queue == "tx", port=22))
            self.exchange(queue, target + management + target + management, management * 2)
        self.process.send_signal(signal.SIGUSR1)
        live = self.event("snapshot")
        final = self.finish()
        for direction in ("to_guest", "from_guest"):
            self.assertEqual(live[direction], final[direction])
            self.assertEqual(final[direction], dict(matched_frames=2, matched_bytes=2 * len(frame()),
                                                    dropped_frames=2, dropped_bytes=2 * len(frame()), queued_frames=0,
                                                    dropped_data_frames=2, repeated_data_ranges=0))

    def test_zero_loss_control_preserves_all_frames_and_delays_the_fixture(self):
        self.start(0, rtt=40)
        self.connect()
        data = b"".join(packet(frame(payload=bytes([n]) * n)) for n in range(1, 16))
        started = time.monotonic()
        self.exchange("tx", data, data)
        self.assertGreaterEqual(time.monotonic() - started, 0.017)
        report = self.finish()
        self.assertEqual(report["to_guest"], dict(matched_frames=15, matched_bytes=len(data) - 4 * 15,
                                                  dropped_frames=0, dropped_bytes=0, queued_frames=0,
                                                  dropped_data_frames=0, repeated_data_ranges=0))
        self.assertEqual(report["from_guest"]["matched_frames"], 0)

    def test_seeded_loss_has_independent_reproducible_positions_in_each_direction(self):
        self.start(25)
        self.connect()
        # Seed 19, one independent draw per eligible frame, numbered from 1.
        drops = {"tx": {4, 5, 8, 12, 16, 24, 27, 28, 30}, "rx": {3, 4, 12, 16, 18, 23, 24, 25, 32}}
        for queue, positions in drops.items():
            frames = [packet(frame(queue == "tx", payload=bytes([n]), sequence=n)) for n in range(1, 33)]
            expected = b"".join(data for index, data in enumerate(frames, 1) if index not in positions)
            self.exchange(queue, b"".join(frames), expected)
        report = self.finish()
        for direction in ("to_guest", "from_guest"):
            self.assertEqual(report[direction]["matched_frames"], 32)
            self.assertEqual(report[direction]["dropped_frames"], 9)
            self.assertEqual(report[direction]["repeated_data_ranges"], 0)

    def test_guest_profile_switch_brackets_data_range_repeats_and_resets_the_seed(self):
        self.start(0, controlled=True)
        self.connect()
        self.process.stdin.write(b'{"loss_percent":100,"rtt_ms":0,"seed":false}\n')
        self.event("invalid")
        for client in (47000, 47001):
            syn = packet(frame(port=22, payload=b"", client_port=client, flags=0x02))
            ack = packet(frame(port=22, payload=b"", client_port=client))
            data = packet(frame(port=22, payload=b"repeated", client_port=client))
            previous = guest.configure(self.process, 0, 25, 19)
            self.assertEqual(previous["loss_percent"], 0)
            # Seed 19 drops the fourth (data) and fifth (ACK) of these six frames.
            self.exchange("tx", syn + ack * 2 + data + ack + data, syn + ack * 2 + data)
            sample = guest.configure(self.process, 0, 0, 0)
            self.assertEqual(sample["initial_connections"], 1)
            self.assertEqual(sample["to_guest"]["dropped_frames"], 2)
            self.assertEqual(sample["to_guest"]["dropped_data_frames"], 1)
            self.assertEqual(sample["to_guest"]["repeated_data_ranges"], 1)
        self.exchange("tx", data, data)
        self.assertEqual(self.finish()["to_guest"]["matched_frames"], 0)

    def test_late_previous_flow_cannot_become_the_new_profiles_only_drop(self):
        self.start(0, controlled=True)
        self.connect()
        old = packet(frame(port=22, flags=0x02, payload=b""))
        self.exchange("tx", old, old)
        samples = []
        for client, late in ((47001, True), (47002, False)):
            guest.configure(self.process, 0, 25, 19)
            # Seed 19 would drop the fourth TX frame and the third RX frame.
            # Neither of these late FINs belongs to the new profile.
            for queue, flags in (("tx", [0x02, 0x10, 0x10]), ("rx", [0x12, 0x10])):
                outgoing = queue == "tx"
                frames = b"".join(packet(frame(outgoing, port=22, client_port=client, flags=flag, payload=b""))
                                  for flag in flags)
                if late:
                    frames += packet(frame(outgoing, port=22, flags=0x11, payload=b""))
                self.exchange(queue, frames, frames)
            samples.append(guest.configure(self.process, 0, 0, 0))
        self.assertEqual(samples[0], samples[1])
        self.assertEqual(samples[0]["initial_connections"], 1)
        for name, count in (("to_guest", 3), ("from_guest", 2)):
            self.assertEqual(samples[0][name]["matched_frames"], count)
            self.assertEqual(samples[0][name]["dropped_frames"], 0)
        self.finish()

    def test_retired_packets_bypass_the_new_delay_queue(self):
        self.start(0, controlled=True)
        self.connect()
        old = packet(frame(port=22, flags=0x02, payload=b""))
        self.exchange("tx", old, old)
        guest.configure(self.process, 400, 0, 19)
        new = packet(frame(port=22, flags=0x02, client_port=47001, payload=b""))
        late = packet(frame(port=22, flags=0x11, payload=b""))
        self.exchange("tx", new + late, late + new)
        self.assertEqual(self.finish()["to_guest"]["matched_frames"], 1)

    def test_pending_frame_prevents_profile_switch_and_is_delivered_once(self):
        self.start(0, rtt=400, controlled=True)
        self.connect()
        data, unrelated = packet(frame(port=22, flags=0x02, payload=b"")), packet(frame())
        self.exchange("tx", data + unrelated, unrelated)
        self.process.stdin.write(b'{"loss_percent":100,"rtt_ms":0,"seed":1}\n')
        self.assertEqual(self.event("busy")["rtt_ms"], 400)
        self.exchange("tx", b"", data)
        final = self.finish()["to_guest"]
        self.assertEqual((final["matched_frames"], final["queued_frames"], final["dropped_frames"]), (1, 0, 0))

    def test_can_cancel_before_guest_attachment(self):
        self.start(1)
        self.process.terminate()
        self.event("stopped")
        self.assertEqual(self.process.wait(timeout=5), 0)


if __name__ == "__main__":
    unittest.main()
