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
"""
import argparse
import asyncio
from contextlib import ExitStack
import json
import math
import random
import signal
import tempfile


GUEST = "10.0.2.15"
GUEST_BYTES = bytes(map(int, GUEST.split(".")))
MAX_FRAME = 65536 + 4096  # NET_BUFSIZE in QEMU's include/net/net.h


def arguments(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--host-port", type=int, required=True)
    parser.add_argument("--guest-port", type=int, required=True)
    parser.add_argument("--loss-percent", type=float, required=True)
    parser.add_argument("--rtt-ms", type=float, default=0)
    parser.add_argument("--seed", type=int, default=0)
    args = parser.parse_args(argv)
    if not all(1024 <= port <= 65535 for port in (args.host_port, args.guest_port)):
        parser.error("use dedicated fixture ports from 1024 to 65535")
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


class Direction:
    def __init__(self, args, queue):
        self.args = args
        # QEMU net/filter-mirror.c: TX is sent by the user-mode backend to its peer (the guest NIC).
        self.to_guest = queue == "tx"
        self.rng = random.Random(f"{args.seed}:{queue}")
        self.stats = dict(matched_frames=0, matched_bytes=0, dropped_frames=0, dropped_bytes=0, queued_frames=0)

    def drop(self, frame):
        self.stats["matched_frames"] += 1
        self.stats["matched_bytes"] += len(frame)
        if self.rng.random() * 100 >= self.args.loss_percent:
            return False
        self.stats["dropped_frames"] += 1
        self.stats["dropped_bytes"] += len(frame)
        return True

    async def relay(self, reader, writer):
        # QEMU filter-redirector, vnet_hdr_support off: a big-endian uint32 length then a whole frame.
        loop = asyncio.get_running_loop()
        pending = asyncio.Queue(maxsize=8192)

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
                if matches(frame, self.to_guest, self.args.guest_port):
                    if self.drop(frame):
                        continue
                    self.stats["queued_frames"] += 1
                    await pending.put((loop.time() + self.args.rtt_ms / 2000, header + frame))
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
                writer.write(packet)
                await writer.drain()
                self.stats["queued_frames"] -= 1

        await together(receive(), forward())


async def serve(args):
    loop = asyncio.get_running_loop()
    directions = {queue: Direction(args, queue) for queue in ("tx", "rx")}

    def report(event, **extra):
        print(json.dumps(dict(event=event, seed=args.seed, loss_percent=args.loss_percent, rtt_ms=args.rtt_ms,
                              to_guest=directions["tx"].stats, from_guest=directions["rx"].stats, **extra)), flush=True)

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

        loop.add_signal_handler(signal.SIGUSR1, report, "snapshot")
        for event in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(event, asyncio.current_task().cancel)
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
