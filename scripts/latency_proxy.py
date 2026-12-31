"""Delay and pace a TCP stream in front of a loopback fixture, without changing the network.

Each direction gets half the RTT. Jitter is uniform per read, clamped to non-negative delay.
A seed repeats the draws for the same connection order and read boundaries. TCP can split reads
differently between runs. Stalls pause the stream before the next byte after each interval. Neither
stalls nor jitter drop or reorder bytes, or model TCP loss, congestion control or retransmission.

--stats-json writes cumulative snapshots atomically at readiness, on SIGUSR1 (wait for sequence
to increase), and on SIGTERM/SIGINT (wait for exit). Use one path per proxy. Bytes count writes
drained to each destination across all connections, including SSH framing and encryption, excluding
TCP/IP overhead and retransmissions. They are not acknowledgements. A connection stays active
through pipe and writer cleanup. Errors count failed connections once. The termination snapshot
precedes cancellation so interrupted streams remain visible. Check active and errors before
treating a snapshot as a complete transfer. No contents or endpoint addresses are recorded.
"""
import argparse
import asyncio
import json
import math
import os
from pathlib import Path
import random
import signal
import tempfile


CHUNK = 65536
DIRECTIONS = ("client_to_server", "server_to_client")


def arguments(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--listen", type=int, required=True, help="listen port, 0 chooses a free port")
    parser.add_argument("--target", type=int, required=True, help="fixture port on 127.0.0.1")
    parser.add_argument("--bind", default="127.0.0.1", help="address to listen on, loopback by default")
    parser.add_argument("--rtt-ms", type=float, required=True)
    parser.add_argument("--mbit", type=float, default=0, help="per-direction Mbit/s per connection, 0 = unlimited")
    parser.add_argument("--shared-bandwidth", action="store_true", help="share each direction's cap across connections")
    parser.add_argument("--jitter-ms", type=float, default=0, help="maximum variation either way per direction")
    parser.add_argument("--seed", type=int, default=0, help="seed for independent jitter streams")
    parser.add_argument("--stall-every-bytes", type=int, default=0, help="byte interval per connection and direction")
    parser.add_argument("--stall-ms", type=float, default=0, help="modelled stream pause per interval")
    parser.add_argument("--stats-json", type=Path, help="write directional byte and stall counters to PATH")
    args = parser.parse_args(argv)
    if not (0 <= args.listen <= 65535 and 1 <= args.target <= 65535):
        parser.error("invalid listen or target port")
    for name in ("rtt_ms", "mbit", "jitter_ms", "stall_ms"):
        value = getattr(args, name)
        if not math.isfinite(value) or value < 0:
            parser.error(f"--{name.replace('_', '-')} must be finite and non-negative")
    if args.stall_every_bytes < 0 or bool(args.stall_every_bytes) != bool(args.stall_ms):
        parser.error("--stall-every-bytes and --stall-ms must both be positive or both zero")
    return args


class Bandwidth:
    """One serial link. Reserve only the next ready write per stream, never a whole read-ahead queue."""

    def __init__(self, mbit):
        self.rate = mbit * 125_000  # decimal Mbit/s to bytes/s
        self.free_at = 0.0

    def reserve(self, size, ready, now):
        # Absorb timer granularity without saving more than a chunk of credit under backpressure.
        self.free_at = max(self.free_at, ready, now - CHUNK / self.rate) + size / self.rate
        return self.free_at


class Pipe:
    """Read ahead through a bounded FIFO so propagation delay is pipelined across writes."""

    def __init__(self, args, number, direction, link, stats):
        self.args, self.direction, self.link, self.stats = args, direction, link, stats
        self.rng = random.Random(f"{args.seed}:{number}:{direction}")
        self.queue = asyncio.Queue(maxsize=256)  # at most 16 MiB per direction

    def delay(self):
        jitter = self.args.jitter_ms
        variation = self.rng.uniform(-jitter, jitter) if jitter else 0
        return max(0, self.args.rtt_ms / 2 + variation) / 1000

    async def receive(self, reader):
        loop = asyncio.get_running_loop()
        interval = self.args.stall_every_bytes
        position = 0
        while True:
            # Split at exact byte boundaries even when TCP reads straddle several intervals.
            size = min(CHUNK, interval - position % interval) if interval else CHUNK
            data = await reader.read(size)
            stall = interval and position > 0 and position % interval == 0
            await self.queue.put((loop.time() + self.delay(), data, stall))
            if not data:
                return
            position += len(data)

    async def send(self, writer):
        loop = asyncio.get_running_loop()
        while True:
            ready, data, stall = await self.queue.get()
            wait = ready - loop.time()
            if wait > 0:
                await asyncio.sleep(wait)
            if not data:
                # The other side can still have a response to send after the request EOF.
                writer.write_eof()
                return
            if stall:
                self.stats[self.direction + "_stalls"] += 1
                await asyncio.sleep(self.args.stall_ms / 1000)
                ready = loop.time()
            if self.link.rate:
                finish = self.link.reserve(len(data), ready, loop.time())
                wait = finish - loop.time()
                if wait > 0:
                    await asyncio.sleep(wait)
            writer.write(data)
            await writer.drain()
            self.stats[self.direction + "_bytes"] += len(data)


class Proxy:
    def __init__(self, args):
        self.args = args
        self.stats = dict(sequence=0, connections=0, active=0, errors=0,
                          client_to_server_bytes=0, server_to_client_bytes=0,
                          client_to_server_stalls=0, server_to_client_stalls=0)
        self.links = {direction: Bandwidth(args.mbit) for direction in DIRECTIONS}
        self.handlers = {}  # handler task -> still forwarding, safe to cancel
        self.stopping = False

    def snapshot(self):
        self.stats["sequence"] += 1
        destination = self.args.stats_json
        output = tempfile.NamedTemporaryFile(mode="w", dir=destination.parent, delete=False)
        try:
            with output:
                json.dump(self.stats, output, sort_keys=True)
                output.write("\n")
            os.replace(output.name, destination)
        except BaseException:
            Path(output.name).unlink(missing_ok=True)
            raise

    async def handle(self, client_reader, client_writer):
        if self.stopping:  # accepted just before the listener closed
            client_writer.close()
            return
        # The client protocol can release its task while the response pipe
        # still awaits data. The event loop alone only holds weak references.
        handler = asyncio.current_task()
        self.handlers[handler] = True
        self.stats["connections"] += 1
        number = self.stats["connections"]
        self.stats["active"] += 1
        writers = [client_writer]
        tasks = []
        failed = False
        try:
            server_reader, server_writer = await asyncio.open_connection("127.0.0.1", self.args.target)
            writers.append(server_writer)
            for direction, reader, writer in zip(DIRECTIONS, (client_reader, server_reader), (server_writer, client_writer)):
                link = self.links[direction] if self.args.shared_bandwidth else Bandwidth(self.args.mbit)
                pipe = Pipe(self.args, number, direction, link, self.stats)
                tasks.extend((asyncio.create_task(pipe.receive(reader)), asyncio.create_task(pipe.send(writer))))
            await asyncio.gather(*tasks)
        except OSError:
            self.stats["errors"] += 1
            failed = True
        finally:
            self.handlers[handler] = False
            try:
                # A failed writer can strand a producer on a full queue or the opposite reader on EOF.
                for task in tasks:
                    task.cancel()
                for writer in writers:
                    writer.close()
                await asyncio.gather(*tasks, return_exceptions=True)
                for writer in writers:
                    try:
                        await writer.wait_closed()
                    except OSError:
                        # A reset can surface at both drain and close. Count it once per connection.
                        if not failed and not self.stopping:
                            self.stats["errors"] += 1
                            failed = True
            finally:
                del self.handlers[handler]
                self.stats["active"] -= 1

    async def shutdown(self):
        self.stopping = True
        # Join an ongoing close without interrupting its wait_closed or child cleanup.
        for handler, forwarding in self.handlers.items():
            if forwarding:
                handler.cancel()
        await asyncio.gather(*self.handlers, return_exceptions=True)


async def serve(args):
    proxy = Proxy(args)
    server = await asyncio.start_server(proxy.handle, args.bind, args.listen)
    try:
        if args.stats_json:
            signals = asyncio.Queue()
            loop = asyncio.get_running_loop()
            for event in (signal.SIGUSR1, signal.SIGTERM, signal.SIGINT):
                loop.add_signal_handler(event, signals.put_nowait, event)
            proxy.snapshot()
        port = server.sockets[0].getsockname()[1]
        ready = f"proxy ready {port} -> {args.target} rtt={args.rtt_ms}ms mbit={args.mbit or 'unlimited'}"
        if args.shared_bandwidth:
            ready += " shared-bandwidth"
        if args.jitter_ms:
            ready += f" jitter={args.jitter_ms}ms seed={args.seed}"
        if args.stall_every_bytes:
            ready += f" modelled-stall={args.stall_ms}ms/{args.stall_every_bytes}B"
        print(ready, flush=True)
        if not args.stats_json:
            # start_server is already accepting. Cancel handlers before waiting for clients to close.
            return await asyncio.Future()
        while True:
            event = await signals.get()
            proxy.snapshot()  # include active streams, before cancelling them on shutdown
            if event != signal.SIGUSR1:
                return
    finally:
        server.close()
        await proxy.shutdown()
        await server.wait_closed()


if __name__ == "__main__":
    asyncio.run(serve(arguments()))
