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
(cd scripts && python3 -B -m unittest test_latency_proxy test_qemu_packet_loss test_qemu_sftp_fixture test_avalanche_fixtures test_benchmark_avalanche test_benchmark_avalanche_guest)
```

Preparation builds a NoCloud ISO with fresh Ed25519 keys, checks the client configuration and creates an overlay, then removes the temporary workspace. Unit tests use synthetic Ethernet frames over private Unix sockets and file-backed SFTP doubles. Neither proves that a guest boots or retransmits.

## Explicit guest smoke

Only when the Mac is available for a guest run, execute

```sh
python3 -B scripts/qemu_sftp_fixture.py smoke --image "$IMAGE"
```

This boots one new guest with an eight-minute smoke timeout plus cleanup. QEMU's [restricted user network and frame redirectors](https://www.qemu.org/docs/master/system/invocation.html) expose one ephemeral loopback forward to guest port 22. No tap, bridge, host file share, management login or host traffic-control settings are involved. NoCloud provisions a password-locked fixture user, a root-owned jail and forced `internal-sftp`. Access uses the generated client key and a pinned host key. The verifier requires the expected working directory and jail root before touching the synthetic tree. Keep keys, seed media, console and disks inside the private temporary directory. Save only the redacted JSON records and process status.

The smoke stages an empty directory, a hidden empty file and a 1 MiB synthetic Unicode-named file. It reads and writes them under a 0% control and then 1% seeded loss, both at 40 ms added RTT. Each arm gets a fresh output directory and uses one SFTP connection for the measured round trip. The filter must see exactly one opening in that interval. The verifier reads the complete guest tree back, checking exact names, directory presence, file types, sizes and SHA-256. Success requires a repeated data range after a drop in the impaired arm, both manifests and clean fixture shutdown. Discard incomplete runs and report failures. The context manager stops the guest before the filter and removes the disposable files on exit.

## Using the schema 3 benchmark harness

Without `--guest-image`, the [Release driver](../../docs/AVALANCHE.md) uses the local OpenSSH launcher. For the optional guest, point `BASE` and `CANDIDATE` at frozen schema 3 arm directories built with the checkout's `Package.resolved`. Set `IMAGE` as above, `PERCENT` to 0 for a control or 1 for a separate impaired campaign, and `OUTPUT` to a fresh JSONL path for each invocation.

```sh
python3 -B scripts/benchmark_avalanche.py run \
  --guest-image "$IMAGE" --loss-percent "$PERCENT" --seed 19 \
  --arm "raw=$BASE" --arm "candidate=$CANDIDATE" --runs 3 --mbit 20 \
  --case download:100:8192:wide:40:cold --case upload:100:8192:wide:40:cold \
  --output "$OUTPUT"
python3 -B scripts/benchmark_avalanche.py summary "$OUTPUT"
```

Omitting `--loss-percent` with a guest selects 0%. Compare against this guest control at the same RTT, seed and optional shared stream cap (`--mbit`). Stream jitter and modelled stalls are rejected on this route. The case RTT is applied once on the virtual guest leg, with zero extra delay in the byte-counting relay. XCTest connects only to the relay. The fixture uses the same absolute source and output names on the Mac and in its separate SFTP jail.

Only `download` and `upload` are accepted for guest measurements. Local copies retain the normal inode and transport checks. SFTP v3 has no portable inode or link count, so matching remote hashes cannot establish that a server-side copy is independent. The verifier rejects known hard links when a link count is available. It never treats an unknown count as inode evidence.

The driver validates the local reference against the workload plan. It stages downloads once per case and keeps upload inputs on the Mac. Each arm gets a new guest output directory. After the frame filter drains and returns to zero impairment, a separate SFTP session enumerates the complete active tree and reads every file afresh. Download verification also checks the actual saved queue contents. Upload verification requires the expected guest output and an empty local output directory. Every sample rechecks the original local source. Guest readback is outside `wallMS`, included in `verifyMS` and reported separately as `guestVerifyMS`. Staging and verification can warm filesystem caches. Cold and warm refer to client connections only.

The launcher checks the driver, helpers, arm receipt, executable and pins around each sample. Guest output requires a new path on a filesystem supporting hard links. Success rows are held until the guest and frame filter exit cleanly, then published together from a sibling temporary file without overwriting an existing file. The first row carries a `guestPlan`. The summary requires all planned cases, arm labels and repetitions in the same file. It rejects incomplete or older guest files without that plan. Local OpenSSH runs retain their usual append behaviour.

Discard failed or interrupted runs. Retired trees and outputs remain on the disposable 8 GiB overlay until shutdown. The driver budgets each staged download once and every uploaded output across all labels and repetitions, including browse trees and per-sample directories. It allows 64 KiB per entry, 512 MiB guest headroom and 1,024 spare inodes. Before boot, host space must cover the largest local working set, cumulative guest growth, the private image copy and an additional 512 MiB for boot files and overlay overhead.

The smoke and benchmark require the guest's SFTP `statvfs@openssh.com` extension. The benchmark checks unprivileged available bytes and inodes for the remaining menu before each case and rechecks host space. Missing or inconsistent capacity information aborts the campaign. Other processes can still consume space after these checks. Use small campaigns and allow time for serial readback. Each invocation boots its own guest.

## Interpreting observations

The [paired Release results and sanitised samples](../../docs/benchmarks/avalanche/guest.md) use the command above in separate guest boots at 0% and 1% target loss. The report includes the observed frame counts, teardown events and offline replay commands.

- The relay's `network` counters cover encrypted stream bytes from READY to SETTLED, excluding TCP headers and retransmissions. With `--no-counters` the deferred CLOSE drain is unproven and stream accounting is marked incomplete. The raw `guestPackets` profile covers the whole client process, including setup, warm-up and teardown. Verification traffic is outside both intervals.
- QEMU terminates the host TCP connection. Frame loss occurs only between QEMU's user network backend and the guest. This measures one virtualised TCP path. A stream-level stall is a separate modelled impairment.
- The controlled filter admits both directions of a connection only after seeing its opening SYN towards the guest in the current profile. Changing profiles retires the connection. Late traffic then passes through without delay, loss, counters or random draws. Ambiguous reuse of the same client IP and port fails the campaign. Use a fresh guest if this happens.
- `guestPackets.initial_connections` counts distinct openings in that profile. A dropped SYN counts immediately and its retransmissions share the same entry. The benchmark requires this positive count to match `network.lifetimeConnections` from the relay's final shutdown snapshot, including warm-up and teardown. An extra connection directly to the guest forward invalidates the campaign even if it supplied the only drop. The counts corroborate attribution without identifying individual clients.
- `network.connections` remains the READY–SETTLED change and can be zero when a warm client reuses existing connections. Older schema 3 records without the two lifetime counts lack this cross-check. Neither the interval count nor the number of active streams can reconstruct it.
- Each direction gets a separate seeded draw sequence over matching unfragmented IPv4/TCP frames, including ACKs and retries. The seed reproduces draw positions given the same traffic order. Packetisation, timing and connection order can still vary. Half the requested RTT is added in each direction. The filter leaves unrelated traffic untouched.
- Inspect `guestPackets.to_guest` and `guestPackets.from_guest` in the raw JSONL. `matched_bytes` counts Ethernet bytes supplied by QEMU before dropping frames. `guestPackets.observedLossPercent` uses total drops divided by total matched frames across both directions. `link.lossPercent` records the target. The summary groups zero-drop samples separately via `link.lossObserved`. Require traffic both ways, zero queued frames and actual drops to claim an impaired sample. Avoid silently retrying or selecting favourable samples.
- `dropped_data_frames` excludes pure ACKs. `repeated_data_ranges` counts subsequent forwarded frames with the same addresses, ports, TCP sequence and non-empty payload length as a dropped segment. At most 4,096 unresolved ranges are tracked per direction. Resegmentation can hide repetitions. No packet contents are logged. Confirm recovery using both the observed repeats and independent file verification.
