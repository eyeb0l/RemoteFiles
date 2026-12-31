# Disposable SFTP packet-loss fixture

Use [qemu_sftp_fixture.py](../../scripts/qemu_sftp_fixture.py) for an opt-in, synthetic transfer benchmark on Apple silicon. This fixture gives the guest's Linux TCP stack a chance to recover from dropped frames. It accepts SFTP only. It cannot run the Linux search suite's remote commands.

## Prerequisites

- Run unprivileged with Python 3.10+ and `asyncssh==2.24.1` in an isolated Python environment. That is the client version pinned by [server compatibility tests](../../scripts/test-server-compatibility.py). The offline unit tests use only Python's standard library.
- Use `qemu-system-aarch64` and `qemu-img` with HVF, the user network backend, `filter-redirector`, and AArch64 EDK2 `code` and `vars` images under `/opt/homebrew/share/qemu`. The fixture also uses macOS `hdiutil` and `ssh-keygen`. Reserve 2 virtual CPUs, 2 GiB guest RAM (allow around 3 GiB host RAM) and enough free space for an 8 GiB sparse overlay, copied firmware, base image and synthetic data.
- Obtain `ubuntu-24.04-minimal-cloudimg-arm64.img` from [Canonical's 20261211 release](https://cloud-images.ubuntu.com/minimal/releases/noble/release-20261211/). Follow [Canonical's image verification instructions](https://documentation.ubuntu.com/_/downloads/public-images/en/latest/pdf/#page=18) to authenticate `SHA256SUMS.gpg` and check the `SHA256SUMS` entry. This release's Ubuntu cloud image signing key fingerprint is `D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81`. The fixture checks a private copy against the pinned size of 209,584,128 bytes and SHA-256 `7796da5675bf13d2a9b7308b51b655433c4d405b5740994c75bab60ecb72b200` before invoking QEMU tools. It accepts no alternate image or backing-chain override.

## Preflight without booting

Set `IMAGE` to the absolute path to the verified regular file. From the repository root, run

```sh
python3 -B scripts/qemu_sftp_fixture.py prepare --image "$IMAGE"
(cd scripts && python3 -B -m unittest test_qemu_packet_loss test_qemu_sftp_fixture)
```

Preparation builds a NoCloud ISO with fresh Ed25519 keys, checks the client configuration and creates an overlay, then removes the temporary workspace. Unit tests use synthetic Ethernet frames over private Unix sockets and file-backed SFTP doubles. Neither proves that a guest boots or retransmits.

## Explicit guest smoke

Only when the Mac is available for a guest run, execute

```sh
python3 -B scripts/qemu_sftp_fixture.py smoke --image "$IMAGE"
```

This boots one new guest with an eight-minute smoke timeout plus cleanup. QEMU's [restricted user network and frame redirectors](https://www.qemu.org/docs/master/system/invocation.html) expose one ephemeral loopback forward to guest port 22. No tap, bridge, host file share, management login or host traffic-control settings are involved. NoCloud provisions a password-locked fixture user, a root-owned jail and forced `internal-sftp`. Access uses the generated client key and a pinned host key. The verifier requires the expected working directory and jail root before touching the synthetic tree. Keep keys, seed media, console and disks inside the private temporary directory. Save only the redacted JSON records and process status.

The smoke stages an empty directory, a hidden empty file and a 1 MiB synthetic Unicode-named file. It reads and writes them under a 0% control and then 1% seeded loss, both at 40 ms added RTT. Each arm gets a fresh output directory. The verifier reads the complete guest tree back, checking exact names, directory presence, file types, sizes and SHA-256. Success requires a repeated data range after a drop in the impaired arm, both manifests and clean fixture shutdown. Discard incomplete runs and report failures. The context manager stops the guest before the filter and removes the disposable files on exit.

## Using the benchmark harness

The `guest(image)` context replaces the local sshd launcher. In the benchmark process, use `vm.root` as the fixture directory and supply `vm.environment` to the relay and XCTest launcher. It contains `REMOTEFILES_SFTP_FIXTURE`, `REMOTEFILES_SFTP_USER` and `REMOTEFILES_SFTP_PORT`. Both the local and jailed `files/avalanche` paths use the same absolute spelling. Swift can continue to load `plain` and `host.pub` from the fixture root. The client process receives the relay's listening port, and the relay targets `vm.port`.

Use this sequence inside the context with the benchmark's existing helpers.

```python
# Generate vm.tree/{source,browse,empty} locally once per case.
expected = fixtures.manifest(vm.tree / "source")
vm.stage(expected, fixtures.manifest(vm.tree / "browse"))

# Per sample, create the usual local client, request and output directories.
with vm.measure(rtt_ms=case.rtt, loss_percent=percent, seed=args.seed) as packets:
    with relay(args, vm.root, dataclasses.replace(case, rtt=0)) as (port, snapshot):
        network = run_test(bundle, port, snapshot, args.timeout)
writes = case.mode in {"upload", "copy", "cross", "pipeput"}
vm.verify(expected, writes=writes)
if not writes:
    fixtures.verify(expected, actual_manifest(case, vm.tree / "source", work, vm.tree / "output"))
```

Keep relay jitter and modelled stalls off for the packet-loss comparison. Use the same bandwidth setting across arms. Check the local source again after the case. For uploads and remote copies the guest output is authoritative. For downloads, including `pipeget`, also check the local destination. Stage and verify outside transfer timing with the packet profile disabled. Retired guest directories remain on the disposable overlay until shutdown, so use a fresh guest for a new campaign before filling it. Record the guest image digest and `vm.server_version` after staging alongside the host, binary, driver, seed and arm order.

## Interpreting observations

- The relay counts encrypted stream bytes after forwarding, excluding headers and retries. A READY-to-exit delta is a narrower interval than the frame profile, which wraps the whole client process, including connection setup, warmup and drain.
- QEMU terminates the host TCP connection. Frame loss occurs only between QEMU's user network backend and the guest. This measures one virtualised TCP path. A stream-level stall is a separate modelled impairment.
- Each direction gets a separate seeded draw sequence over matching unfragmented IPv4/TCP frames, including ACKs and retries. The seed reproduces draw positions given the same traffic order. Packetisation, timing and connection order can still vary. Half the requested RTT is added in each direction. The filter leaves unrelated traffic untouched.
- Read `to_guest` and `from_guest` after leaving `measure`. `matched_bytes` counts Ethernet bytes supplied by QEMU before dropping frames. Compute observed loss from `dropped_frames / matched_frames`. Require traffic both ways, zero queued frames and actual drops to claim an impaired sample. Report zero-drop arms as such. Avoid silently retrying or selecting favourable samples.
- `dropped_data_frames` excludes pure ACKs. `repeated_data_ranges` counts subsequent forwarded frames with the same addresses, ports, TCP sequence and non-empty payload length as a dropped segment. At most 4,096 unresolved ranges are tracked per direction. Resegmentation can hide repetitions. No packet contents are logged. Confirm recovery using both the observed repeats and independent file verification.
