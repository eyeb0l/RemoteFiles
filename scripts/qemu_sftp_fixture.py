"""Disposable ARM64 Ubuntu SFTP fixture for packet-loss benchmarks on Apple silicon.

See Tests/LinuxSearchAcceptance/QEMU_PACKET_LOSS.md. Only 'smoke' and guest() launch a VM.
'prepare' checks the pinned image, client keys, seed ISO and private overlay, then removes them.
"""
import argparse
import asyncio
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import random
import re
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
import uuid


# Canonical's signed Ubuntu Minimal 24.04 release-20261211, ubuntu-24.04-minimal-cloudimg-arm64.img
IMAGE_SHA256 = "7796da5675bf13d2a9b7308b51b655433c4d405b5740994c75bab60ecb72b200"
IMAGE_BYTES = 209_584_128
DISK_GIB = 8
DISK_BYTES = DISK_GIB << 30
SCRIPTS = Path(__file__).resolve().parent
EFI = Path("/opt/homebrew/share/qemu")
USER = "rfbench"
MARKER = "RemoteFiles disposable fixture initialised"


def cloud_config(root, host_private, host_public, client_public):
    """Declarative NoCloud configuration only. The guest's stock socket activates OpenSSH."""
    if not re.fullmatch(r"/private/tmp/remotefiles-openssh\.[a-zA-Z0-9_-]+", str(root)):
        raise ValueError("Expected a private fixture root")
    jail = "/srv/avalanche"
    sshd = f"""AllowUsers {USER}
HostKey /etc/ssh/ssh_host_ed25519_key
AuthorizedKeysFile /etc/ssh/avalanche.keys
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
UsePAM yes
DisableForwarding yes
PermitTTY no
PermitUserRC no
ChrootDirectory {jail}
ForceCommand internal-sftp -d {root}
"""
    return {
        "users": [{"name": USER, "homedir": jail + str(root), "shell": "/usr/sbin/nologin", "lock_passwd": True}],
        "disable_root": True, "ssh_pwauth": False, "allow_public_ssh_keys": False,
        "ssh_keys": {"ed25519_private": host_private, "ed25519_public": host_public},
        "write_files": [
            {"path": "/etc/ssh/sshd_config.d/00-avalanche.conf", "permissions": "0600", "content": sshd},
            {"path": "/etc/ssh/avalanche.keys", "permissions": "0644",
             "content": 'restrict,command="internal-sftp" ' + client_public},
            # Root owns the jail and its parents. User creation makes only the innermost home writable.
            {"path": jail + "/private/tmp/.fixture", "permissions": "0644", "content": "Disposable fixture\n"},
        ],
        "final_message": MARKER,
    }


def copy_verified_image(image, destination):
    digest = hashlib.sha256()
    with open(image, "rb", opener=lambda name, flags: os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK)) as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size != IMAGE_BYTES:
            raise ValueError("Expected the pinned regular Ubuntu image")
        with destination.open("xb") as output:
            for block in iter(lambda: source.read(1 << 20), b""):
                if output.tell() + len(block) > IMAGE_BYTES:
                    raise ValueError("Ubuntu image grew during verification")
                digest.update(block)
                output.write(block)
    if digest.hexdigest() != IMAGE_SHA256:
        raise ValueError("Ubuntu image does not match the authenticated release digest")
    destination.chmod(0o400)


def client_options(root):
    import asyncssh
    if asyncssh.__version__ != "2.24.1":
        raise RuntimeError("Use the fixture's pinned asyncssh==2.24.1")
    key = asyncssh.import_private_key((root / "plain").read_bytes())
    host = asyncssh.import_public_key((root / "host.pub").read_bytes())
    return dict(username=USER, client_keys=[key], known_hosts=([host], [], []), config=None, agent_path=None,
                password_auth=False, kbdint_auth=False, host_based_auth=False, gss_auth=False, gss_kex=False,
                x509_trusted_certs=None, disable_trivial_auth=True, preferred_auth="publickey",
                server_host_key_algs=["ssh-ed25519"], login_timeout=20, connect_timeout=20)


@contextmanager
def prepared(image):
    if os.geteuid() == 0:
        raise RuntimeError("Use an unprivileged account")
    import asyncssh

    with tempfile.TemporaryDirectory(prefix="remotefiles-openssh.", dir="/private/tmp") as directory:
        root = Path(directory)
        (root / "files").mkdir(mode=0o700)
        copy_verified_image(image, root / "base.qcow2")
        for name in ("plain", "host"):
            subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "disposable", "-f", name],
                           cwd=root, check=True)
        # Parse every client option now, before a boot. This opens no connection.
        asyncssh.SSHClientConnectionOptions(host="127.0.0.1", **client_options(root))
        config = cloud_config(root, (root / "host").read_text(), (root / "host.pub").read_text(),
                              (root / "plain.pub").read_text())
        seed = root / "seed"
        seed.mkdir(mode=0o700)
        (seed / "meta-data").write_text(json.dumps({"instance-id": str(uuid.uuid4()), "local-hostname": "avalanche"}))
        (seed / "user-data").write_text("#cloud-config\n" + json.dumps(config) + "\n")
        (seed / "user-data").chmod(0o600)
        subprocess.run(["/usr/bin/hdiutil", "makehybrid", "-quiet", "-o", "seed.iso", "-iso", "-joliet",
                        "-default-volume-name", "cidata", "seed"], cwd=root, check=True)
        (root / "seed.iso").chmod(0o400)
        shutil.copyfile(EFI / "edk2-aarch64-vars.fd", root / "vars.fd")
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", "base.qcow2",
                        "disk.qcow2", f"{DISK_GIB}G"], cwd=root, check=True)
        yield root


def machine_command(network):
    return ["qemu-system-aarch64", "-no-user-config", "-M", "virt", "-accel", "hvf",
            "-cpu", "host", "-smp", "2", "-m", "2048",
            "-nodefaults", "-no-reboot", "-display", "none", "-monitor", "none", "-serial", "file:console.log",
            "-drive", f"if=pflash,format=raw,readonly=on,file={EFI}/edk2-aarch64-code.fd",
            "-drive", "if=pflash,format=raw,file=vars.fd", "-drive", "if=virtio,format=qcow2,file=disk.qcow2",
            "-drive", "if=virtio,format=raw,readonly=on,file=seed.iso", *network]


@contextmanager
def child(command, root, **options):
    with subprocess.Popen(command, cwd=root, **options) as process:
        try:
            yield process
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                    raise


def event(process, *expected, timeout=10):
    if not select.select([process.stdout], [], [], timeout)[0]:
        raise TimeoutError(f"No packet filter event for {expected}")
    line = process.stdout.readline()
    if not line:
        raise RuntimeError("Packet filter closed unexpectedly")
    record = json.loads(line)
    if record["event"] not in expected:
        raise RuntimeError(f"Unexpected packet filter event {record['event']!r}")
    return record


def configure(process, rtt_ms, loss_percent, seed):
    """Switch profiles only after draining previously queued frames and a quiet interval."""
    data = dict(rtt_ms=rtt_ms, loss_percent=loss_percent, seed=seed)
    line = (json.dumps(data, allow_nan=False) + "\n").encode()
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        if len(line) > 512 or process.stdin.write(line) != len(line):
            raise ValueError("Invalid packet control request")
        response = event(process, "configured", "busy")
        if response["event"] == "configured":
            if any(response[field] != value for field, value in data.items()):
                raise ValueError("Packet profile mismatch")
            return response["previous"]
        time.sleep(.05)
    raise TimeoutError("Packet filter did not drain")


def valid_name(name):
    return isinstance(name, str) and name not in ("", ".", "..") and not any(c in name for c in "/\\\0\r\n")


async def check_tree(sftp, root, expected):
    """Read the whole quiescent tree afresh. SFTP v3 provides no portable inode or link count."""
    if not stat.S_ISDIR((await sftp.lstat(root)).permissions):
        raise ValueError("Unexpected remote root type")
    pending = [""]
    seen = set()
    while pending:
        parent = pending.pop()
        async for entry in sftp.scandir(root / parent):
            name = entry.filename
            if name in (".", ".."):
                continue
            if not valid_name(name):
                raise ValueError("Unsafe remote component")
            relative = f"{parent}/{name}" if parent else name
            if relative in seen or relative not in expected:
                raise ValueError("Duplicate or unexpected remote entry")
            seen.add(relative)
            value = expected[relative]
            # Fetch current, non-following attributes independently of the listing.
            attrs = await sftp.lstat(root / relative)
            if value is None and stat.S_ISDIR(attrs.permissions):
                pending.append(relative)
                continue
            if value is None or not stat.S_ISREG(attrs.permissions) or attrs.size != value[0]:
                raise ValueError("Remote type or size mismatch")
            # Some file-backed doubles and newer protocol versions expose nlink.
            # Missing link counts cannot establish independent remote copies.
            if getattr(attrs, "nlink", None) not in (None, 1):
                raise ValueError("Hard-linked remote fixture file")
            digest = hashlib.sha256()
            size = 0
            async with sftp.open(root / relative, "rb") as handle:
                while block := await handle.read(1 << 16):
                    size += len(block)
                    if size > value[0]:
                        raise ValueError("Remote file grew during verification")
                    digest.update(block)
            if (size, digest.hexdigest()) != value:
                raise ValueError("Remote SHA-256 or size mismatch")
    if seen != expected.keys():
        raise ValueError("Missing remote entries")


async def put_tree(sftp, local, remote, expected):
    """Only stage the named synthetic fixtures. Create remote files exclusively."""
    if not stat.S_ISDIR(local.lstat().st_mode):
        raise ValueError("Expected a private synthetic source directory")
    for relative, value in sorted(expected.items()):
        components = relative.split("/")
        parent = "/".join(components[:-1])
        if not all(map(valid_name, components)) or parent and (parent not in expected or expected[parent] is not None):
            raise ValueError("Unsafe or missing fixture ancestor")
        source = local / relative
        mode = source.lstat().st_mode
        if value is None and stat.S_ISDIR(mode):
            await sftp.mkdir(remote / relative)
        elif value is not None and stat.S_ISREG(mode):
            with open(source, "rb", opener=lambda name, flags: os.open(name, flags | os.O_NOFOLLOW)) as handle:
                async with sftp.open(remote / relative, "xb") as output:
                    for data in iter(lambda: handle.read(1 << 16), b""):
                        await output.write(data)
        else:
            raise ValueError("Unexpected local fixture type")


def subtree(name, manifest):
    return {name: None, **{f"{name}/{path}": value for path, value in manifest.items()}}


class Fixture:
    def __init__(self, root, port, packet_filter):
        self.root, self.port, self.packet_filter = root, port, packet_filter
        self.tree = root / "files/avalanche"
        self.user = USER
        self.environment = dict(REMOTEFILES_SFTP_FIXTURE=str(root), REMOTEFILES_SFTP_USER=self.user,
                                REMOTEFILES_SFTP_PORT=str(port))
        self.server_version = None
        self.staged = None
        self.expected = None
        self.upload_only = False
        self.state = "new"

    def transfer(self, operation):
        import asyncssh

        async def run():
            async with asyncssh.connect("127.0.0.1", self.port, **client_options(self.root)) as connection:
                self.server_version = connection.get_extra_info("server_version")
                async with connection.start_sftp_client(sftp_version=3) as sftp:
                    if (await sftp.realpath(".") != str(self.root)
                            or set(await sftp.listdir("/")) - {".", ".."} != {"private"}):
                        raise ValueError("Unexpected SFTP jail")
                    return await operation(sftp)

        return asyncio.run(asyncio.wait_for(run(), timeout=600))

    def require_space(self, required_bytes, required_inodes):
        """Check the actual unprivileged SFTP volume before staging. No shell fallback."""
        fs = self.transfer(lambda sftp: sftp.statvfs(self.root))
        fields = ("frsize", "blocks", "bavail", "files", "favail")
        if (any(type(getattr(fs, name, None)) is not int for name in fields)
                or not 0 < fs.frsize <= 64 << 10 or not 0 <= fs.bavail <= fs.blocks
                or not 0 <= fs.favail <= fs.files <= fs.blocks * fs.frsize <= DISK_BYTES):
            raise OSError("Invalid SFTP statvfs capacity for the disposable guest")
        available = fs.bavail * fs.frsize
        if available < required_bytes or fs.favail < required_inodes:
            raise OSError(f"Insufficient guest space: need {required_bytes} bytes and {required_inodes} inodes, "
                          f"have {available} bytes and {fs.favail} inodes")

    def stage(self, expected, browse, *, upload_only=False):
        if self.state not in ("new", "staged"):
            raise RuntimeError("Unverified previous sample")
        self.state = "staging"
        # Uploads originate on the Mac. Never preload their payload under the
        # same remote path, where a link to it could masquerade as a copy.
        source = {**subtree("source", {} if upload_only else expected), **subtree("browse", browse), "empty": None}

        async def upload(sftp):
            if self.staged is not None:
                await sftp.rename(self.tree, self.root / f"old-case-{uuid.uuid4().hex}")
            await sftp.makedirs(self.tree)
            await put_tree(sftp, self.tree, self.tree, source)
            await check_tree(sftp, self.tree, source)

        self.transfer(upload)
        self.staged = source
        # Snapshot the reference, never the results of a previous verification.
        self.expected = dict(expected)
        self.upload_only = upload_only
        self.state = "staged"

    @contextmanager
    def measure(self, *, rtt_ms, loss_percent, seed):
        if self.state != "staged":
            raise RuntimeError("Stage a case and verify the previous sample first")
        self.state = "measuring"
        self.transfer(lambda sftp: sftp.mkdir(self.tree / "output"))
        previous = configure(self.packet_filter, rtt_ms, loss_percent, seed)
        if previous["rtt_ms"] or previous["loss_percent"]:
            raise ValueError("Setup ran under an unexpected packet profile")
        stats = {}
        try:
            yield stats
        finally:
            stats.update(configure(self.packet_filter, 0, 0, 0))
        if (stats["rtt_ms"], stats["loss_percent"], stats["seed"]) != (rtt_ms, loss_percent, seed):
            raise ValueError("Unexpected measured packet profile")
        if any(not stats[key]["matched_frames"] or stats[key]["queued_frames"] for key in ("to_guest", "from_guest")):
            raise ValueError("Missing or undrained guest packets")
        openings = stats.get("initial_connections")
        if type(openings) is not int or not 0 < openings <= stats["to_guest"]["matched_frames"]:
            raise ValueError("Missing or inconsistent guest TCP connection count")
        self.state = "verify"

    def verify(self, expected, *, writes):
        if self.state != "verify":
            raise RuntimeError("No pending sample")
        if self.expected != expected:
            raise ValueError("Source manifest changed between staging and verification")
        if self.upload_only and not writes:
            raise ValueError("An upload-only fixture requires remote output")
        complete = {**self.staged, **subtree("output", self.expected if writes else {})}

        async def verify_and_retire(sftp):
            await check_tree(sftp, self.tree, complete)
            # Never reuse or delete a previous arm's output. The disposable disk owns cleanup.
            await sftp.rename(self.tree / "output", self.root / f"old-output-{uuid.uuid4().hex}")

        self.transfer(verify_and_retire)
        self.state = "staged"


def wait_for_boot(machine, packet_filter, root):
    """Stop waiting for the serial marker if either producer has already exited."""
    command = [sys.executable, "-B", str(SCRIPTS / "wait_for_log.py"), "console.log", MARKER, "--timeout", "180"]
    with child(command, root) as waiter:
        while waiter.poll() is None:
            if machine.poll() is not None or packet_filter.poll() is not None:
                raise RuntimeError("QEMU or its packet filter exited during startup")
            try:
                waiter.wait(timeout=1)
            except subprocess.TimeoutExpired:
                continue
        if waiter.returncode:
            raise RuntimeError("No guest initialisation marker")


@contextmanager
def guest(image):
    with prepared(image) as root:
        with socket.socket() as reserve:
            reserve.bind(("127.0.0.1", 0))
            port = reserve.getsockname()[1]
        command = [sys.executable, "-B", str(SCRIPTS / "qemu_packet_loss.py"), "--control-stdin",
                   "--host-port", str(port), "--sftp-only-guest", "--loss-percent", "0"]
        with child(command, root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0) as packet_filter:
            network = event(packet_filter, "ready")["qemu_args"]
            with child(machine_command(network), root, stdin=subprocess.DEVNULL) as machine:
                event(packet_filter, "connected", timeout=30)
                wait_for_boot(machine, packet_filter, root)
                if machine.poll() is not None:
                    raise RuntimeError("Guest exited during startup")
                fixture = Fixture(root, port, packet_filter)
                yield fixture
                if fixture.state not in ("new", "staged"):
                    raise RuntimeError("Guest fixture exited with an unverified sample")
                if machine.poll() is not None:
                    raise RuntimeError("Guest exited during measurement")
            if machine.returncode not in (0, -signal.SIGTERM):
                raise RuntimeError(f"QEMU exited {machine.returncode}")
            event(packet_filter, "closed")
            if packet_filter.wait(timeout=10):
                raise RuntimeError("Packet filter exited unsuccessfully")


def smoke(image):
    """Verify a no-loss control, then real guest-leg loss with a repeated data range."""
    records = []
    with guest(image) as vm:
        # Exercise the same SFTP capacity check before staging the 1 MiB
        # source and retaining two upload outputs, with ample OS headroom.
        vm.require_space((512 + 8) << 20, 1024 + 32)
        for name in ("source", "source/empty folder", "browse", "empty"):
            (vm.tree / name).mkdir(parents=True)
        expected = {"empty folder": None}
        for name, data in ((".hidden", b""), ("東京 notes.bin", random.Random(19).randbytes(1 << 20))):
            (vm.tree / "source" / name).write_bytes(data)
            expected[name] = (len(data), hashlib.sha256(data).hexdigest())
        vm.stage(expected, {})

        async def roundtrip(sftp):
            await check_tree(sftp, vm.tree / "source", expected)
            await put_tree(sftp, vm.tree / "source", vm.tree / "output", expected)

        for percent in (0, 1):
            with vm.measure(rtt_ms=40, loss_percent=percent, seed=19) as stats:
                vm.transfer(roundtrip)
            if stats["initial_connections"] != 1:
                raise ValueError("Expected a single guest TCP connection for the smoke transfer")
            vm.verify(expected, writes=True)
            repeats = sum(stats[key]["repeated_data_ranges"] for key in ("to_guest", "from_guest"))
            dropped = sum(stats[key]["dropped_frames"] for key in ("to_guest", "from_guest"))
            if not percent and dropped:
                raise ValueError("Unexpected drops in the control")
            if percent and not repeats:
                raise ValueError("No repeated TCP data range observed after a drop")
            records.append(dict(profile=stats, manifestVerified=True, imageSHA256=IMAGE_SHA256, sshd=vm.server_version))
    for record in records:
        print(json.dumps(record), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "smoke"))
    parser.add_argument("--image", type=Path, required=True)
    args = parser.parse_args()

    # A cancelled CLI run must unwind the temporary workspace and child contexts.
    def cancel(signum, _frame):
        if signum == signal.SIGALRM:
            raise TimeoutError("Guest smoke exceeded eight minutes")
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, cancel)
    if args.action == "prepare":
        with prepared(args.image):
            print(f"Prepared disposable disk and seed, no boot. Image SHA-256 {IMAGE_SHA256}")
    else:
        signal.signal(signal.SIGALRM, cancel)
        signal.alarm(8 * 60)
        try:
            smoke(args.image)
        finally:
            signal.alarm(0)


if __name__ == "__main__":
    main()
