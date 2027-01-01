"""Network benchmark regressions using only private loopback sockets and synthetic data."""
import asyncio
import contextlib
import gc
import io
import json
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch
import weakref

import latency_proxy as proxy


BASE = ["--listen", "0", "--target", "12345", "--rtt-ms", "40"]


class ShapeTests(unittest.IsolatedAsyncioTestCase):
    async def test_default_is_half_the_rtt_without_jitter_or_rate(self):
        args = proxy.arguments(BASE)
        self.assertEqual((args.bind, args.stats_json, args.mbit, args.shared_bandwidth), ("127.0.0.1", None, 0, False))
        self.assertEqual(proxy.Pipe(args, 1, "client_to_server", None, {}).delay(), 0.020)

    async def test_seeded_jitter_is_independent_for_each_direction_and_connection(self):
        def draws(number=1, direction="client_to_server", seed=13, jitter=10):
            args = proxy.arguments([*BASE, "--jitter-ms", str(jitter), "--seed", str(seed)])
            pipe = proxy.Pipe(args, number, direction, None, {})
            return [pipe.delay() for _ in range(64)]

        sample = draws()
        self.assertEqual(sample, draws())
        self.assertTrue(all(0.010 <= delay <= 0.030 for delay in sample))
        self.assertLess(min(sample), 0.020)
        self.assertGreater(max(sample), 0.020)
        for other in (draws(number=2), draws(direction="server_to_client"), draws(seed=42)):
            self.assertNotEqual(sample, other)
        self.assertEqual(min(draws(jitter=40)), 0)

    def test_reservations_share_capacity_within_one_direction(self):
        up, down = proxy.Bandwidth(8), proxy.Bandwidth(8)
        self.assertAlmostEqual(up.reserve(50_000, 2, 2), 2.05)
        self.assertAlmostEqual(up.reserve(50_000, 2, 2), 2.10)
        self.assertAlmostEqual(down.reserve(50_000, 2, 2), 2.05)
        self.assertAlmostEqual(up.reserve(500, 3, 3), 3.0005)  # no credit from an idle link
        self.assertAlmostEqual(up.reserve(proxy.CHUNK, 3, 30), 30)  # at most one chunk of late timer credit

    def test_invalid_profiles_and_packet_loss_are_rejected(self):
        invalid = (("--mbit", "-1"), ("--rtt-ms", "nan"), ("--jitter-ms", "inf"), ("--stall-ms", "1"),
                   ("--stall-every-bytes", "1"), ("--stall-every-bytes", "-1", "--stall-ms", "4"),
                   ("--target", "0"), ("--listen", "65536"), ("--loss", "1"))
        for extra in invalid:
            with self.subTest(extra=extra), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                proxy.arguments([*BASE, *extra])


class RelayTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.stats = Path(directory.name) / "stats.json"
        self.target = socket.socket()
        self.addCleanup(self.target.close)
        self.target.settimeout(5)
        self.target.bind(("127.0.0.1", 0))
        self.port = self.target.getsockname()[1]

    def start(self, *options, stats=True):
        self.target.listen()
        command = [sys.executable, "-B", proxy.__file__, "--listen", "0", "--target", str(self.port),
                   "--rtt-ms", "0", *options]
        if stats:
            command.extend(("--stats-json", str(self.stats)))
        self.process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(self.stop)
        self.assertTrue(select.select([self.process.stdout], [], [], 5)[0], "proxy did not report readiness")
        ready = self.process.stdout.readline().strip()
        self.assertTrue(ready.startswith("proxy ready "), ready)
        self.address = ("127.0.0.1", int(ready.split()[2]))
        return ready

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
        try:
            _, errors = self.process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.communicate()
            self.fail("proxy failed to exit")
        self.assertEqual(errors, "")

    def connect(self):
        client = socket.create_connection(self.address, timeout=5)
        self.addCleanup(client.close)
        server, _ = self.target.accept()
        self.addCleanup(server.close)
        server.settimeout(5)
        return client, server

    def snapshot(self, *, wait_for_drain=False):
        sequence = json.loads(self.stats.read_text())["sequence"]
        self.process.send_signal(signal.SIGUSR1)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            result = json.loads(self.stats.read_text())
            if result["sequence"] > sequence:
                if not wait_for_drain or not result["active"]:
                    return result
                # A peer can see EOF before the proxy has joined both writers.
                sequence = result["sequence"]
                self.process.send_signal(signal.SIGUSR1)
            time.sleep(0.005)
        self.fail("relay did not drain" if wait_for_drain else "missing SIGUSR1 snapshot")

    @staticmethod
    def receive_all(peer):
        with peer.makefile("rb") as stream:
            return stream.read()

    def test_original_cli_and_response_after_request_eof(self):
        ready = self.start("--bind", "127.0.0.1", "--mbit", "0", stats=False)
        self.assertEqual(ready, f"proxy ready {self.address[1]} -> {self.port} rtt=0.0ms mbit=unlimited")
        client, server = self.connect()
        client.sendall(b"request")
        client.shutdown(socket.SHUT_WR)
        self.assertEqual(self.receive_all(server), b"request")
        server.sendall(b"response")
        server.shutdown(socket.SHUT_WR)
        self.assertEqual(self.receive_all(client), b"response")
        self.assertFalse(self.stats.exists())

    def test_counts_drained_bytes_and_exact_stall_boundaries_without_reordering(self):
        ready = self.start("--rtt-ms", "40", "--jitter-ms", "4", "--seed", "19",
                           "--stall-every-bytes", "16384", "--stall-ms", "5")
        self.assertIn("modelled-stall=5.0ms/16384B", ready)
        self.assertEqual(json.loads(self.stats.read_text())["connections"], 0)
        client, server = self.connect()
        request = bytes(range(256)) * 320  # exactly five intervals, no trailing stall
        reply = bytes(range(253, -1, -1)) * 130  # two full intervals and a tail
        started = time.monotonic()
        client.sendall(request)
        client.shutdown(socket.SHUT_WR)
        self.assertEqual(self.receive_all(server), request)
        first = self.snapshot()
        self.assertEqual((first["active"], first["client_to_server_bytes"], first["server_to_client_bytes"]),
                         (1, len(request), 0))
        server.sendall(reply)
        server.shutdown(socket.SHUT_WR)
        self.assertEqual(self.receive_all(client), reply)
        # At least 16 ms each way, plus six 5 ms stream stalls.
        self.assertGreaterEqual(time.monotonic() - started, 0.055)
        drained = self.snapshot(wait_for_drain=True)
        self.process.terminate()
        self.assertEqual(self.process.wait(timeout=5), 0)
        self.assertEqual(json.loads(self.stats.read_text()), dict(
            sequence=drained["sequence"] + 1, connections=1, active=0, errors=0,
            client_to_server_bytes=len(request), server_to_client_bytes=len(reply),
            client_to_server_stalls=4, server_to_client_stalls=2))

    def test_two_simultaneous_connections_share_the_cap_and_counters(self):
        self.start("--mbit", "4", "--shared-bandwidth")
        pairs = [self.connect(), self.connect()]
        data = bytes(range(256)) * 256
        started = time.monotonic()
        for client, _ in pairs:
            client.sendall(data)
            client.shutdown(socket.SHUT_WR)
        for _, server in pairs:
            self.assertEqual(self.receive_all(server), data)
        # Serialization alone takes 262 ms shared, 131 ms with two independent caps.
        self.assertGreaterEqual(time.monotonic() - started, 0.24)
        for client, server in pairs:
            server.sendall(b"a")
            server.shutdown(socket.SHUT_WR)
            self.assertEqual(self.receive_all(client), b"a")
        sample = self.snapshot(wait_for_drain=True)
        self.assertEqual((sample["active"], sample["connections"], sample["errors"]), (0, 2, 0))
        self.assertEqual((sample["client_to_server_bytes"], sample["server_to_client_bytes"]), (2 * len(data), 2))

    def test_termination_reports_active_stream_and_excludes_buffered_bytes(self):
        self.start("--stall-every-bytes", "1", "--stall-ms", "60000")
        client, server = self.connect()
        client.sendall(b"abcdef")
        self.assertEqual(server.recv(1), b"a")
        self.process.send_signal(signal.SIGINT)
        self.assertEqual(self.process.wait(timeout=5), 0)
        sample = json.loads(self.stats.read_text())
        self.assertEqual((sample["active"], sample["client_to_server_bytes"]), (1, 1))


class ConnectionFailureTests(unittest.IsolatedAsyncioTestCase):
    async def test_unreachable_fixture_is_not_a_successful_measurement(self):
        relay = proxy.Proxy(proxy.arguments(BASE))
        client = Mock(spec=asyncio.StreamWriter)
        with patch.object(asyncio, "open_connection", side_effect=ConnectionRefusedError):
            await relay.handle(None, client)
        client.close.assert_called_once()
        sample = relay.stats
        self.assertEqual((sample["active"], sample["connections"], sample["errors"]), (0, 1, 1))
        self.assertEqual((sample["client_to_server_bytes"], sample["server_to_client_bytes"]), (0, 0))


class LifetimeTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.relay = proxy.Proxy(proxy.arguments([*BASE, "--rtt-ms", "0"]))
        self.client = Mock(spec=asyncio.StreamWriter)
        self.server = Mock(spec=asyncio.StreamWriter)

    async def test_late_reply_survives_collection_after_request_eof(self):
        request = asyncio.StreamReader()
        request.feed_eof()
        eof = asyncio.Event()
        self.server.write_eof.side_effect = eof.set
        response = None

        async def connect(*_):
            nonlocal response
            reader = asyncio.StreamReader()
            response = weakref.ref(reader)
            return reader, self.server

        # Model the protocol releasing its handler reference. Keeping the reader
        # alive here would also keep its waiter and the entire task group alive.
        with patch.object(asyncio, "open_connection", connect):
            handler = weakref.ref(asyncio.create_task(self.relay.handle(request, self.client)))
            await asyncio.wait_for(eof.wait(), 2)
            await asyncio.sleep(0)  # release the completed request pipe's callbacks
            gc.collect()
            task = handler()
            self.assertIsNotNone(task)
            self.assertEqual(self.relay.stats["active"], 1)
            response().feed_data(b"reply")
            response().feed_eof()
            await asyncio.wait_for(task, 2)
        self.client.write.assert_called_once_with(b"reply")
        self.assertEqual(self.relay.stats["server_to_client_bytes"], 5)
        self.assertEqual((self.relay.stats["active"], self.relay.stats["errors"]), (0, 0))

    async def test_transport_error_is_visible_until_pipe_and_writer_cleanup_finishes(self):
        cancelling, release = asyncio.Event(), asyncio.Event()

        async def read(_):
            try:
                await asyncio.Future()
            finally:
                cancelling.set()
                await release.wait()

        async def close():
            self.assertEqual(self.relay.stats["active"], 1)
            raise BrokenPipeError  # the same failure can surface again during close

        request, response = asyncio.StreamReader(), Mock(spec=asyncio.StreamReader)
        request.feed_data(b"request")
        response.read.side_effect = read
        self.server.drain.side_effect = BrokenPipeError
        self.server.wait_closed.side_effect = close
        with patch.object(asyncio, "open_connection", return_value=(response, self.server)):
            task = asyncio.create_task(self.relay.handle(request, self.client))
            try:
                await asyncio.wait_for(cancelling.wait(), 2)
                self.assertEqual((self.relay.stats["active"], self.relay.stats["errors"]), (1, 1))
            finally:
                release.set()
                await asyncio.wait_for(task, 2)
        self.assertEqual(self.relay.stats["client_to_server_bytes"], 0)
        self.assertEqual((self.relay.stats["active"], self.relay.stats["errors"]), (0, 1))
        for writer in (self.client, self.server):
            writer.close.assert_called_once()
            writer.wait_closed.assert_awaited_once()

    async def test_shutdown_joins_normal_close_and_keeps_its_error(self):
        closing, release = asyncio.Event(), asyncio.Event()

        async def close():
            closing.set()
            await release.wait()

        request, response = asyncio.StreamReader(), asyncio.StreamReader()
        request.feed_eof()
        response.feed_eof()
        self.client.wait_closed.side_effect = ConnectionResetError
        self.server.wait_closed.side_effect = close
        with patch.object(asyncio, "open_connection", return_value=(response, self.server)):
            task = asyncio.create_task(self.relay.handle(request, self.client))
            await asyncio.wait_for(closing.wait(), 2)
            self.assertEqual((self.relay.stats["active"], self.relay.stats["errors"]), (1, 1))
            asyncio.get_running_loop().call_soon(release.set)
            await self.relay.shutdown()
        self.assertIsNone(task.result())  # shutdown joined the close without cancelling it
        self.assertEqual((self.relay.stats["active"], self.relay.stats["errors"]), (0, 1))

    async def test_shutdown_joins_handlers_without_charging_a_forced_close_to_the_sample(self):
        connected = asyncio.Event()

        async def connect(*_):
            connected.set()
            return asyncio.StreamReader(), self.server

        self.client.wait_closed.side_effect = ConnectionResetError
        with patch.object(asyncio, "open_connection", connect):
            task = asyncio.create_task(self.relay.handle(asyncio.StreamReader(), self.client))
            await asyncio.wait_for(connected.wait(), 2)
            self.assertEqual(self.relay.stats["active"], 1)
            await asyncio.wait_for(self.relay.shutdown(), 2)
        self.assertTrue(task.cancelled())
        self.assertFalse(self.relay.handlers)
        self.assertEqual((self.relay.stats["active"], self.relay.stats["errors"]), (0, 0))
        for writer in (self.client, self.server):
            writer.wait_closed.assert_awaited_once()


if __name__ == "__main__":
    unittest.main()
