#!/usr/bin/env python3
"""User-space fault proxy for the device lab's disposable SSH fixture.

The phone connects to a proxy port; the proxy forwards to a loopback-only sshd. Faults apply to one
proxied port at a time, without root, firewall rules or traffic control:

  shape DELAY JITTER LOSS RATE|none   delay (and jitter) replies by DELAY and pace them at RATE; a
                                      server's reset isn't delayed
  blackhole                           stop moving bytes both ways; new connections are held silent
  restore                             move held bytes again
  clear                               no shaping and no blackhole
  forget                              lose everything on the connections open now, for good; new ones work
  reset                               end every open connection with a TCP reset

But for forget, the grammar is the one Tests/DeviceAcceptance/fault-gate.sh accepts, so the device
suites run unchanged. LOSS must be 0%: packet loss needs a kernel (tc netem on a Linux host, see
Tests/NetworkFaultAcceptance). A blackhole here stops the proxy reading and writing; the phone's own
TCP stack still sees the proxy alive, exactly as it does when a route drops packets silently.

It prints, with the time, each connection's opening, each fault, and how each side ended, 'hidden' if
'forget' kept that from the phone. Ports and connection numbers only.

  device_lab_proxy.py serve --control SOCKET --listen HOST:PORT=TARGET_HOST:TARGET_PORT ...
  device_lab_proxy.py send --control SOCKET 'PORT ACTION ...'
  device_lab_proxy.py gate --control SOCKET --ports 22360,22362   (forced command; reads SSH_ORIGINAL_COMMAND)
"""
import argparse
import asyncio
import json
import os
import random
import re
import signal
import socket
import struct
import sys
import time

CHUNK = 16 * 1024
QUEUE_BYTES = 4 * 1024 * 1024
SHAPE = re.compile(r"^(\d+)ms (\d+)ms (\d+)% (\d+mbit|none)$")


class FaultError(ValueError):
    pass


def parse_command(line, ports):
    """Validate 'PORT ACTION ARGS' against the gate grammar. Returns (port, action, shape-or-None)."""
    parts = line.strip().split(" ", 2)
    if len(parts) < 2 or not parts[0].isdigit():
        raise FaultError("expected: PORT shape|blackhole|restore|clear|forget|reset")
    port, action = int(parts[0]), parts[1]
    rest = parts[2] if len(parts) == 3 else ""
    if port not in ports:
        raise FaultError(f"denied port {port}")
    if action == "shape":
        match = SHAPE.match(rest)
        if not match:
            raise FaultError("denied shape: DELAYms JITTERms LOSS% RATEmbit|none")
        delay, jitter, loss, rate = int(match[1]), int(match[2]), int(match[3]), match[4]
        if loss:
            raise FaultError("packet loss needs a Linux host with tc (Tests/NetworkFaultAcceptance)")
        return port, action, {"delay_ms": delay, "jitter_ms": jitter,
                              "rate_bps": None if rate == "none" else int(rate[:-4]) * 1_000_000}
    if action in ("blackhole", "restore", "clear", "forget", "reset"):
        if rest:
            raise FaultError("denied")
        return port, action, None
    raise FaultError("denied action")


class Faults:
    """Per-listener fault state shared by its connections."""

    def __init__(self, port=0):
        self.port = port
        self.delay = 0.0
        self.jitter = 0.0
        self.rate = None  # bytes per second, replies only, as netem shapes the fixture's egress
        self.flowing = asyncio.Event()
        self.flowing.set()
        self.connections = set()
        self.handlers = set()  # one task per proxied connection
        self.clients = 0
        self.opened = self.forgotten = 0  # connections so far, and how many of the first are forgotten

    def log(self, event):
        now = time.time()
        print(f"{time.strftime('%H:%M:%S', time.localtime(now))}.{int(now * 1000) % 1000:03d} {self.port} {event}", flush=True)

    def apply(self, action, shape):
        if action == "shape":
            self.delay, self.jitter = shape["delay_ms"] / 1000, shape["jitter_ms"] / 1000
            self.rate = shape["rate_bps"] / 8 if shape["rate_bps"] else None
        elif action == "blackhole":
            self.flowing.clear()
        elif action == "restore":
            self.flowing.set()
        elif action == "clear":
            self.delay, self.jitter, self.rate = 0.0, 0.0, None
            self.flowing.set()
        elif action == "forget":
            self.forgotten = self.opened
            self.log(f"forgets #1 to #{self.opened}")
        elif action == "reset":
            for writer in list(self.connections):
                reset(writer)
            # A connection held by a blackhole has no backend yet; ending its handler keeps it from dialling one
            # when the blackhole lifts.
            for task in list(self.handlers):
                task.cancel()

    def describe(self):
        return {"delay_ms": round(self.delay * 1000), "jitter_ms": round(self.jitter * 1000),
                "rate_mbit": None if self.rate is None else self.rate * 8 / 1_000_000,
                "blackhole": not self.flowing.is_set(), "connections": self.clients}


def reset(writer):
    sock = writer.get_extra_info("socket")
    if sock is not None:
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        except OSError:
            pass
    writer.transport.abort()


async def pump(reader, writer, faults, replies, number):
    """Copy one direction. Reading runs ahead of delayed writes through a bounded queue."""
    queue = asyncio.Queue()
    budget = asyncio.Semaphore(QUEUE_BYTES // CHUNK)

    def ended(how):
        hidden = " hidden" if replies and number <= faults.forgotten else ""
        faults.log(f"#{number} {'server' if replies else 'phone'} {how}{hidden}")

    async def read():
        try:
            while True:
                await faults.flowing.wait()
                data = await reader.read(CHUNK)
                if data and number <= faults.forgotten:
                    continue
                await budget.acquire()
                due = time.monotonic()
                if replies and faults.delay:
                    due += faults.delay + (random.uniform(-faults.jitter, faults.jitter) if faults.jitter else 0)
                await queue.put((due, data))
                if not data:
                    ended("EOF")
                    return
        except (ConnectionError, OSError) as error:
            ended("reset" if isinstance(error, ConnectionResetError) else type(error).__name__)
            await queue.put((time.monotonic(), b""))

    async def write():
        last_send = line_free = time.monotonic()
        try:
            while True:
                due, data = await queue.get()
                budget.release()
                send_at = max(due, last_send)  # replies keep their order, as one netem queue does
                await faults.flowing.wait()
                if replies and faults.rate and data:
                    send_at = max(send_at, line_free)
                    line_free = send_at + len(data) / faults.rate
                last_send = send_at
                wait = send_at - time.monotonic()
                if wait > 0:
                    await asyncio.sleep(wait)
                await faults.flowing.wait()
                if number <= faults.forgotten and (data or replies):
                    if data:
                        continue
                    # Nor is the phone told that the server ended or reset the connection: `handle` closes both
                    # sides once the phone has ended too.
                    return
                if not data:
                    if writer.can_write_eof():
                        writer.write_eof()
                    return
                writer.write(data)
                await writer.drain()
        except (ConnectionError, OSError):
            pass

    reading = asyncio.ensure_future(read())
    try:
        await write()
    finally:
        reading.cancel()


async def handle(client_reader, client_writer, target, faults):
    task = asyncio.current_task()
    faults.handlers.add(task)
    faults.connections.add(client_writer)
    faults.clients += 1
    faults.opened += 1
    number = faults.opened
    faults.log(f"#{number} opened")
    server_writer = None
    try:
        # A blackholed port takes the connection but says nothing, like a route that drops replies.
        await faults.flowing.wait()
        server_reader, server_writer = await asyncio.open_connection(*target)
        faults.connections.add(server_writer)
        await asyncio.gather(pump(client_reader, server_writer, faults, False, number),
                             pump(server_reader, client_writer, faults, True, number))
    except (ConnectionError, OSError, asyncio.CancelledError):
        pass
    finally:
        faults.handlers.discard(task)
        faults.clients -= 1
        for writer in (client_writer, server_writer):
            if writer is not None:
                faults.connections.discard(writer)
                writer.close()


async def serve(control, listens):
    faults, servers = {}, []
    for listen_host, listen_port, target_host, target_port in listens:
        state = faults[listen_port] = Faults(listen_port)

        def accept(reader, writer, state=state, target=(target_host, target_port)):
            return handle(reader, writer, target, state)
        servers.append(await asyncio.start_server(accept, listen_host, listen_port))

    async def command(reader, writer):
        line = (await reader.readline()).decode(errors="replace").strip()
        try:
            if line == "status":
                reply = json.dumps({str(port): state.describe() for port, state in faults.items()})
            else:
                port, action, shape = parse_command(line, set(faults))
                faults[port].log("fault " + line.split(" ", 1)[1])
                faults[port].apply(action, shape)
                reply = "ok " + json.dumps(faults[port].describe())
        except FaultError as error:
            reply = "error: " + str(error)
        writer.write((reply + "\n").encode())
        await writer.drain()
        writer.close()

    if os.path.exists(control):
        os.unlink(control)
    servers.append(await asyncio.start_unix_server(command, control))
    os.chmod(control, 0o600)
    print(f"device-lab proxy ready at {time.strftime('%Y-%m-%d %H:%M:%S')} (pid {os.getpid()})", json.dumps({str(port): None for port in faults}), flush=True)
    await asyncio.gather(*(server.serve_forever() for server in servers))


def send(control, line, timeout=10):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(timeout)
        sock.connect(control)
        sock.sendall((line.strip() + "\n").encode())
        chunks = []
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
    return b"".join(chunks).decode().strip()


def listen_spec(text):
    match = re.match(r"^(.+):(\d+)=(.+):(\d+)$", text)
    if not match:
        raise argparse.ArgumentTypeError("HOST:PORT=TARGET_HOST:TARGET_PORT")
    return match[1], int(match[2]), match[3], int(match[4])


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    serving = commands.add_parser("serve")
    serving.add_argument("--control", required=True)
    serving.add_argument("--listen", action="append", type=listen_spec, required=True)
    sending = commands.add_parser("send")
    sending.add_argument("--control", required=True)
    sending.add_argument("line")
    gating = commands.add_parser("gate")
    gating.add_argument("--control", required=True)
    gating.add_argument("--ports", required=True)
    args = parser.parse_args(argv)
    if args.command == "serve":
        # Say when and why it stops: a proxy that vanished without this line was killed outright.
        def stopping(number, frame):
            print(f"device-lab proxy stopping on signal {number} at {time.strftime('%Y-%m-%d %H:%M:%S')}", flush=True)
            os._exit(0)
        for number in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(number, stopping)
        asyncio.run(serve(args.control, args.listen))
        return 0
    if args.command == "gate":
        # The control key's forced command: validate here too, so a bad line never reaches the proxy.
        line = os.environ.get("SSH_ORIGINAL_COMMAND", "")
        try:
            parse_command(line, {int(port) for port in args.ports.split(",")})
        except FaultError as error:
            print(str(error), file=sys.stderr)
            return 2
        args.line = line
    reply = send(args.control, args.line)
    print(reply)
    return 0 if reply.startswith("ok") or args.line == "status" else 1


if __name__ == "__main__":
    sys.exit(main())
