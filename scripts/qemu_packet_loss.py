"""Seeded packet loss and fixed RTT on one disposable QEMU guest's SFTP port.

Start this helper before launching a fresh guest as in Tests/LinuxSearchAcceptance/README.md:
  python3 -B scripts/qemu_packet_loss.py --host-port 22401 --guest-port 22401 --loss-percent 1 --rtt-ms 40 --seed 19

Use the ready JSON line's qemu_args IN PLACE OF the guest's -netdev and network -device arguments.
The helper starts no guest and opens only private Unix sockets. Use a disposable, isolated SFTP
fixture listening on the guest NIC (10.0.2.15), reachable only via the host's loopback forward.
Wait for connected. SIGUSR1 prints cumulative snapshots. Stop the guest first, then check for
closed and exit 0. SIGTERM cancels the helper, including an incomplete attachment.

QEMU terminates the Mac's TCP connection. Loss here is on the guest TCP leg only. Every matching
untagged, unfragmented IPv4/TCP frame, including ACKs and retries, gets an independent draw.
Matched bytes include the Ethernet header as supplied by QEMU, before drops. Check matched_frames
in both directions, dropped_frames and queued_frames before claiming an impairment. Use the same
filter at 0 percent loss for controls. No payloads are recorded. The helper runs no guest
commands and never changes host traffic control.

Only qemu_sftp_fixture.py uses --sftp-only-guest (stock guest port 22, no management login)
and --control-stdin. The latter accepts one atomic JSON line containing loss_percent, rtt_ms,
and seed per request, with a configured or busy response. Each controlled profile admits
only connections opened by a fresh SYN. initial_connections counts each opening once,
even if the SYN is dropped and retransmitted. Late packets on retired connections pass
through without consuming a draw, adding delay or affecting the quiet interval.
"""
import argparse
import asyncio
from contextlib import ExitStack
import json
import math
import os
import random
import signal
import sys
import tempfile
import time


GUEST = "10.0.2.15"
GUEST_BYTES = bytes(map(int, GUEST.split(".")))
MAX_FRAME = 65536 + 4096  # NET_BUFSIZE in QEMU's include/net/net.h


def arguments(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--host-port", type=int, required=True)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--guest-port", type=int)
    target.add_argument("--sftp-only-guest", action="store_true", help="disposable SFTP-only guest on port 22")
    parser.add_argument("--control-stdin", action="store_true", help="local profile control over an inherited pipe")
    parser.add_argument("--loss-percent", type=float, required=True)
    parser.add_argument("--rtt-ms", type=float, default=0)
    parser.add_argument("--seed", type=int, default=0)
    args = parser.parse_args(argv)
    if not 1024 <= args.host_port <= 65535 or not args.sftp_only_guest and not 1024 <= args.guest_port <= 65535:
        parser.error("use dedicated fixture ports from 1024 to 65535")
    if args.sftp_only_guest:
        args.guest_port = 22
    if not 0 <= args.loss_percent <= 100:
        parser.error("--loss-percent must be between 0 and 100")
    if args.rtt_ms < 0 or not math.isfinite(args.rtt_ms):
        parser.error("--rtt-ms must be finite and non-negative")
    return args


def matches(frame, to_guest, port):
    """Pass unrelated traffic unchanged, including management, DHCP, ARP and unsupported frames."""
    if len(frame) < 54 or frame[12:14] != b"\x08\x00" or frame[14] >> 4 != 4 or frame[23] != 6:
        return False
    if int.from_bytes(frame[20:22], "big") & 0x3fff:  # more fragments or a non-zero offset
        return False
    tcp = 14 + (frame[14] & 15) * 4
    end = 14 + int.from_bytes(frame[16:18], "big")
    if tcp < 34 or tcp + 20 > end or end > len(frame):
        return False
    if not 20 <= (frame[tcp + 12] >> 4) * 4 <= end - tcp:
        return False
    address = 30 if to_guest else 26
    service = tcp + 2 if to_guest else tcp
    return frame[address:address + 4] == GUEST_BYTES and int.from_bytes(frame[service:service + 2], "big") == port


async def together(*coroutines):
    """Don't strand a peer waiting for input or a delayed frame when another task fails."""
    tasks = [asyncio.create_task(coroutine) for coroutine in coroutines]
    try:
        await asyncio.gather(*tasks)
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


class ProfileFlows:
    """Attribute both directions to one profile for the lifetime of a controlled filter."""

    def __init__(self):
        self.current = {}
        self.retired = set()

    def advance(self):
        self.retired.update(self.current)
        self.current.clear()

    @property
    def initial_connections(self):
        # Entries survive FIN/RST until advance(). A repeated SYN shares its first entry.
        return len(self.current)

    def admits(self, frame, to_guest):
        # matches() already validated the header and the fixed guest IP/port.
        tcp = 14 + (frame[14] & 15) * 4
        client = ((frame[26:30], frame[tcp:tcp + 2]) if to_guest else
                  (frame[30:34], frame[tcp + 2:tcp + 4]))
        flags = frame[tcp + 13]
        if to_guest and flags & 0x17 == 0x02:  # SYN without ACK, RST or FIN
            sequence = frame[tcp + 4:tcp + 8]
            # A retransmitted opening SYN is eligible, including after a drop.
            # Reuse could misattribute delayed packets from the old connection.
            if client in self.retired or self.current.setdefault(client, sequence) != sequence:
                raise ValueError("Ambiguous guest TCP endpoint reuse")
        if client not in self.current:
            self.retired.add(client)
            return False
        if flags & 0x05:  # Keep counting teardown, but disallow a new SYN after FIN/RST.
            self.current[client] = None
        return True


class Direction:
    def __init__(self, args, queue, flows=None):
        self.args = args
        self.flows = flows
        # QEMU net/filter-mirror.c: TX is sent by the user-mode backend to its peer (the guest NIC).
        self.to_guest = queue == "tx"
        self.queue = queue
        self.reset()

    def reset(self):
        self.rng = random.Random(f"{self.args.seed}:{self.queue}")
        self.stats = dict(matched_frames=0, matched_bytes=0, dropped_frames=0, dropped_bytes=0, queued_frames=0,
                          dropped_data_frames=0, repeated_data_ranges=0)
        self.missing = set()
        self.last_frame = 0.0

    def drop(self, frame):
        self.last_frame = time.monotonic()
        self.stats["matched_frames"] += 1
        self.stats["matched_bytes"] += len(frame)
        # Count a conservative subset of retransmissions: a later, forwarded segment with the
        # same endpoints, sequence number and nonempty data length. Never retain the payload.
        tcp = 14 + (frame[14] & 15) * 4
        length = 14 + int.from_bytes(frame[16:18], "big") - tcp - (frame[tcp + 12] >> 4) * 4
        identity = (frame[26:34], frame[tcp:tcp + 8], length)
        if self.rng.random() * 100 >= self.args.loss_percent:
            if identity in self.missing:
                self.missing.remove(identity)
                self.stats["repeated_data_ranges"] += 1
            return False
        self.stats["dropped_frames"] += 1
        self.stats["dropped_bytes"] += len(frame)
        if length:
            self.stats["dropped_data_frames"] += 1
            if len(self.missing) < 4096:
                self.missing.add(identity)
        return True

    async def relay(self, reader, writer):
        # QEMU filter-redirector, vnet_hdr_support off: a big-endian uint32 length then a whole frame.
        loop = asyncio.get_running_loop()
        pending = asyncio.Queue(maxsize=8192)

        async def send_measured(packet):
            writer.write(packet)
            await writer.drain()
            self.stats["queued_frames"] -= 1

        async def receive():
            while True:
                try:
                    header = await reader.readexactly(4)
                except asyncio.IncompleteReadError as error:
                    if error.partial:
                        raise
                    await pending.put(None)
                    return
                size = int.from_bytes(header, "big")
                if not 0 < size <= MAX_FRAME:
                    raise ValueError("invalid QEMU frame size")
                frame = await reader.readexactly(size)
                if (matches(frame, self.to_guest, self.args.guest_port)
                        and (self.flows is None or self.flows.admits(frame, self.to_guest))):
                    if self.drop(frame):
                        continue
                    self.stats["queued_frames"] += 1
                    if self.args.rtt_ms:
                        await pending.put((loop.time() + self.args.rtt_ms / 2000, header + frame))
                    else:
                        # At zero RTT a later bypassed frame must not overtake
                        # an eligible frame waiting for the forwarding task.
                        await send_measured(header + frame)
                else:
                    writer.write(header + frame)
                    await writer.drain()

        async def forward():
            # Pipeline propagation delay across frames, never sleep for half an RTT per packet.
            while True:
                item = await pending.get()
                if item is None:
                    return
                due, packet = item
                wait = due - loop.time()
                if wait > 0:
                    await asyncio.sleep(wait)
                await send_measured(packet)

        await together(receive(), forward())


async def serve(args):
    loop = asyncio.get_running_loop()
    flows = ProfileFlows() if args.control_stdin else None
    directions = {queue: Direction(args, queue, flows) for queue in ("tx", "rx")}

    def snapshot():
        stats = dict(seed=args.seed, loss_percent=args.loss_percent, rtt_ms=args.rtt_ms,
                     to_guest=directions["tx"].stats, from_guest=directions["rx"].stats)
        if flows is not None:
            stats["initial_connections"] = flows.initial_connections
        return stats

    def report(event, **extra):
        print(json.dumps(dict(event=event, **snapshot(), **extra)), flush=True)

    def configure():
        # The fixture writes a single line smaller than PIPE_BUF, then waits for our response.
        line = os.read(sys.stdin.fileno(), 512)
        if not line:
            owner.cancel()
            return
        try:
            data = json.loads(line)
            if not isinstance(data, dict) or set(data) != {"loss_percent", "rtt_ms", "seed"}:
                raise ValueError()
            loss, rtt, seed = data["loss_percent"], data["rtt_ms"], data["seed"]
            if (type(seed) is not int or type(loss) not in (float, int) or type(rtt) not in (float, int)
                    or not 0 <= loss <= 100 or not 0 <= rtt <= 10000):
                raise ValueError()
        except ValueError:
            report("invalid")
            return
        now = time.monotonic()
        if any(d.stats["queued_frames"] or now - d.last_frame < 0.25 + args.rtt_ms / 1000 for d in directions.values()):
            report("busy")
            return
        previous = snapshot()
        flows.advance()
        args.loss_percent, args.rtt_ms, args.seed = loss, rtt, seed
        for direction in directions.values():
            direction.reset()
        report("configured", previous=previous)

    # A fresh 0700 directory keeps the frame sockets private and their names short on macOS.
    with tempfile.TemporaryDirectory(prefix="rf-packets-", dir="/tmp") as directory, ExitStack() as resources:
        qemu = ["-netdev", f"user,id=n0,restrict=on,ipv6=off,hostfwd=tcp:127.0.0.1:{args.host_port}-{GUEST}:{args.guest_port}",
                "-device", "virtio-net-pci,netdev=n0"]
        peers = {}
        for queue in directions:
            for role in ("out", "in"):
                name = f"rf-{queue}-{role}"
                path = f"{directory}/{name}"
                peer = peers[queue, role] = loop.create_future()

                def accept(reader, writer, peer=peer):
                    if peer.done():
                        writer.close()
                        return
                    resources.callback(writer.close)
                    peer.set_result((reader, writer))

                server = await asyncio.start_unix_server(accept, path)
                resources.callback(server.close)
                qemu.extend(("-chardev", f"socket,id={name},path={path},server=off"))
            qemu.extend(("-object", f"filter-redirector,id=rf-{queue},netdev=n0,queue={queue},"
                                    f"outdev=rf-{queue}-out,indev=rf-{queue}-in"))

        owner = asyncio.current_task()
        if args.control_stdin:
            loop.add_reader(sys.stdin.fileno(), configure)
            resources.callback(loop.remove_reader, sys.stdin.fileno())
        loop.add_signal_handler(signal.SIGUSR1, report, "snapshot")
        for event in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(event, owner.cancel)
        report("ready", qemu_args=qemu)
        try:
            await asyncio.gather(*peers.values())
            report("connected")
            await together(*(direction.relay(peers[queue, "out"].result()[0], peers[queue, "in"].result()[1])
                             for queue, direction in directions.items()))
        except asyncio.CancelledError:
            report("stopped")
        except (OSError, ValueError, asyncio.IncompleteReadError):
            report("error")
            raise
        else:
            report("closed")


if __name__ == "__main__":
    asyncio.run(serve(arguments()))
