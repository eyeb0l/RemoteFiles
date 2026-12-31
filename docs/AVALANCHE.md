# Operation Avalanche

[Performance history](PERFORMANCE.md) · [Shared Mac builds](DEVELOPMENT.md#focused-checks-on-a-shared-mac)

The goal is to transfer a directory of 10,000 tiny files both ways over ordinary SFTP. Every file still needs its own name, checked contents and a durable outcome. No remote shell, archiver or elevated privileges.

## What to compare

A row with a saved queue includes manager setup, preparation, admission, coalesced and final state changes, SFTP work, local or remote publication, and queue drain. The runner then reopens the saved state and independently checks the complete directory manifest. The clock starts after fixture creation, key import and pinning. Discovery is timed except for the explicitly preselected case. Results are for Release XCTest on Mac unless identified otherwise. There is no SwiftUI renderer in those processes.

| Mode | Start and scope | Limit |
| --- | --- | --- |
| `selection` | Already selected regular files, as in the original 100-file benchmark. Includes the queue's own SSH connection. | 100 |
| `download` | Fresh directory listing on a browsing connection, then the same saved queue. | 100 |
| `upload` | Local enumeration, a local copy into Incoming, upload staging and the saved queue. Does not model provider download latency. | 500 |
| `copy`, `cross` | Source listing, saved copy queue and publication. The former permits server-side copy. The latter streams between two profiles on the same fixture. | 500 |
| `walk` | Existing Offline Files worker, including discovery and SHA-256. Excludes library commit. Supplies a research count limit outside the app's 100-file store. | 10,000 entries, 256 directories, 16 levels, 512 MiB, 600 seconds |
| `pipeget`, `pipeput` | Experimental rolling scheduler on one shared SFTP channel, listing and file operations only. No persistent queue, recovery or upload staging. | 50,000 flat files |

Unsupported cases are recorded explicitly. A single selected tree beyond either queue's cap has no historical queue completion time or finite speed-up. Never divide times across these modes and describe the result as a product improvement.

## Reproduce

On shared Macs use the host’s fleet-run build and bench slots, with quiet gating for benchmarks. Repeat any run marked NOISY. Use a quiet Mac with the pinned dependencies, OpenSSH, Xcode and Python 3.9 or newer. Use the same machine and toolchain for both arms. Keep builds and measurements serial. Each build takes two SwiftPM jobs in the checkout's own build directory. Freeze one copy of each clean revision, including the identical benchmark sources. For a revision predating the harness, apply the instrumentation and harness alone to it and record the resulting SHA.

```sh
lab="$(mktemp -d /private/tmp/rf-avalanche.XXXXXX)"
python3 -B scripts/benchmark_avalanche.py build "$lab/before"
# In the checkout with the candidate and matching instrumentation
python3 -B scripts/benchmark_avalanche.py build "$lab/after"
python3 -B scripts/benchmark_avalanche.py run \
  --arm "old=$lab/before" --arm "new=$lab/after" --runs 5 \
  --case selection:100:8192:wide:150:cold --case upload:100:1024:wide:40:warm \
  --output "$lab/comparison.jsonl"
python3 -B scripts/benchmark_avalanche.py summary "$lab/comparison.jsonl"
```

Two arms alternate AB/BA. For larger sets the runner rotates the starting arm, reversing after each full rotation. Each sample uses a new test process, destination and loopback relay. Arm hashes are checked before running. The isolated launcher creates ephemeral client and server keys, pins the exact host key, uses the SFTP subsystem and owns cleanup. The default ports are 36512 and 36513. Set `--port` to reserve another adjacent pair. The fixtures are disposable. Use no real profiles, credentials, directories or servers.

```sh
python3 -B scripts/benchmark_avalanche.py matrix --mode pipeget --mode pipeput --suite scale > "$lab/scale.txt"
python3 -B scripts/benchmark_avalanche.py run --arm "new=$lab/after" \
  --case-file "$lab/scale.txt" --runs 3 --output "$lab/scale.jsonl"
python3 -B scripts/benchmark_avalanche.py run --arm "new=$lab/after" \
  --case selection:100:8192:wide:40:cold --window 16:196608 --window 64:524288 \
  --mbit 20 --jitter-ms 2 --seed 19 --browse --runs 3 --output "$lab/contention.jsonl"
```

The six fields are mode, file count, byte count or `mixed`, shape, added RTT in milliseconds and connection state. The routine, scale, sizes, latency and shapes suites select representative combinations. The full suite prints a menu of 1,800 cases per mode. Inspect and select cases before launching. It covers 100, 1,000, 5,000, 10,000 and 50,000 files, 0, 1, 4, 16 and 64 KiB or a reproducible mixed distribution, 0/10/40/100/150/300 ms RTT, cold and warm SSH. Wide siblings, branching trees, 16 and 64 levels, and a synthetic node_modules-like project include hidden names, Unicode, repeated basenames and empty subdirectories where applicable. Mixed files range from 64 bytes to 2 MiB. Use --idle-browser to warm the same separate browser without the competing listings. The runner checks free space before generation. Side-by-side window overrides are research controls capped at 128 files and 4 MiB of listed credit. A single larger file can run alone.

Warm means an untimed listing primed each relevant SSH connection. A transfer channel may still need opening. A selected listing or competing browser can be warm even on a cold transfer. Filesystem caches are uncontrolled. `--browse` loops over 100 siblings on the browsing connection with 20 ms between listings. `--mbit` sets a shared decimal rate independently in each direction. Jitter is a seeded perturbation of each half-RTT with ordering preserved. Optional `--stall-every-bytes 262144 --stall-ms 50` models a head-of-line stall. This stream relay cannot inject TCP packet loss. Loopback through it includes relay overhead even at zero added delay.

## Reading the evidence

- `wallMS` is elapsed client work through drain. `firstMS` and `lastMS` use observable completion, including progress callbacks for walks. The last download observation includes up to a polling interval plus scheduling delay. `discoveredMS`, `preparedMS` and `enqueuedMS` are cumulative offsets. Upload staging can overlap transfer.
- `verifiedMS` adds the saved-state check and independent destination manifest time to wall time. The runner rehashes the source before accepting each destination sample, outside the wall timer. Walk packages are mapped to their logical paths. Only the worker's empty UUID scratch directories are ignored. Extra names, links, missing files, bad lengths, duplicates or differing SHA-256 values reject a sample. The independent verifier is outside app throughput.
- `requests` counts numbered SFTP operations, including EOF, missing names during conflict checks and failed writes. It excludes SSH negotiation and SFTP INIT. Mean outstanding requests are the sum of elapsed request lifetimes divided by the capture interval, including deferred replies. Peak active queue rows can include a draining predecessor. Use the transport's last-batch peak where available. Browser runs include both clients in the request and wire counters and finish outstanding listings outside the transfer timer.
- `network` measures encrypted TCP stream bytes through the relay with snapshots after warm-up and after SFTP drain, before the independent check and teardown. This includes framing, authentication and close traffic but excludes IP/TCP headers and retransmissions. `overheadBytes` subtracts one payload or two for streamed copies. Server-side copies and competing browser runs omit that estimate. Per-direction payload utilisation uses the configured bottleneck.
- CPU is client process time and main-thread CPU, relative to wall time. Peak footprint is process-lifetime physical footprint, including setup. The 16 ms probe measures delayed main-actor turns. It cannot count dropped display frames. Logical and physical writes are kernel counters. Unix calls include non-filesystem calls. Queue counts cover actual JSON encoder/write calls, including protected fallback. Energy is the kernel estimate in joules when available. No server or relay energy is attributed to the app.
- `--no-counters` disables request and queue capture in the measured interval. It still runs the same transfer and verifier. Use it to estimate observer cost. The runner copies its own package manifest and test sources into .build/avalanche, using RemoteFilesCore as a dependency and copying the project lockfile. The compiler flag `REMOTEFILES_SFTP_BENCHMARK` is absent in ordinary builds. Summaries reject failures and duplicate samples and keep distinct binaries, fixture hashes, environments and link settings separate.

Run the queue-only series with `REMOTEFILES_AVALANCHE_QUEUE=1 REMOTEFILES_BENCHMARK_RUNS=3 xcrun xctest -XCTest AvalancheBenchmarks.QueuePersistenceBenchmarkTests/testQueueOnly "$lab/after/AvalancheBenchmarks.xctest"`. This uses an immediate test transport and real manager, local staging, writes and reopen verification. It does not measure SSH throughput.

## Leaderboard

31 December 2026. Start point `db0b3a00`. M2 Mac mini, 8 GiB, macOS 27.3.1, Xcode 27.3, Swift 6.4.4, OpenSSH 10.6p1, pinned package SHA-256 `6d110644253c1fb55a0debba24c692aff2dcb1e6619eb91ba0375f32f5cb45bc`. These are local results, independent of review and hosted checks. Times are medians in seconds with min–max in parentheses, three samples per arm in alternating order, except where marked. The saved-queue comparisons used the same test overlay `aedfadb7`, before the separate SwiftPM runner and stricter accounting. All destination hashes matched and all series passed the final shared source check. One of 24 download samples reported a relay error. These runs do not support wire-byte comparisons.

| Order and change | Workload and direction | Before | After | Saved | Factor |
|---|---|---:|---:|---:|---:|
| 1 · [#324](https://github.com/eyeb0l/RemoteFiles/pull/324) selection and encoding | Download admission only, 100 immediate files | .0889 (.0871–.0971) | .0081 (.0074–.0087) | .0808 | 10.96× |
| 1 · #324 | Immediate downloads through queue drain | .411 (.381–.417) | .184 (.164–.184) | .227 | 2.23× |
| 1 · #324 | 100 × 8 KiB selected, cold, 0 ms | .505 (.494–.523) | .280 (.277–.285) | .225 | 1.80× |
| 1 · #324 | 100 × 8 KiB selected, cold, 150 ms | 6.878 (6.853–6.894) | 6.744 (6.723–6.762) | .134 | 1.02× |
| 1 · #324 | 100 × 1 KiB download with discovery, cold, 40 ms | 2.641 (2.576–2.665) | 2.514 (2.449–2.541) | .127 | 1.05× |
| Under review · `be81f69a` | 100 × 1 KiB upload, cold, 40 ms | 27.474 (27.416–27.481) | 2.408 (2.380–2.458) | 25.066 | 11.41× |
| Under review · `be81f69a` | 100 × 1 KiB upload, cold, 0 ms | .764 (.734–.855) | .376 (.346–.516) | .388 | 2.03× |
| Under review · `be81f69a` | 100 empty uploads, warm, 10 ms | 6.831 (6.760–7.051) | .672 (.658–.754) | 6.159 | 10.16× |
| Under review · `be81f69a` | 20 × 1 KiB same-profile copies, cold, 40 ms | 11.551 (11.476–11.590) | 1.989 (1.980–2.050) | 9.561 | 5.81× |
| Under review · `be81f69a` | 20 × 1 KiB cross-profile copies, cold, 40 ms | 10.946 (10.773–11.063) | 2.206 (2.185–2.244) | 8.740 | 4.96× |

- **#324** has moderate confidence on these Mac fixtures and low implementation risk. On the 0 ms selection, median CPU fell from 497 to 302 ms, main-thread CPU from 378 to 187 ms, worst observed main-actor delay per run from 111 to 31 ms and process peak from 11.2 to 10.9 MiB. It keeps the encoded bytes of the retained rows. The 75 focused Release tests passed, including fallback before interruption, reservation checks, accepted and rejected selections, canonical boundaries and retries. Two independent static reviews. Hosted and device coverage separate.
- **Upload overlap** is experimental with high lifecycle risk. At 40 ms median CPU fell from 3,149 to 500 ms and peak footprint rose from 9.8 to 10.7 MiB. The 70 initial Release tests passed. Review found additional cases involving peer cancellation, scoped session cleanup, background handoff, single-channel servers and announcement order. Re-test the fixes before recommending a merge.
- **Citadel response table** is a component measurement only. Seven pairs at 300 pending requests reduced steady insert/remove from 2,741 ns to 96 ns. Updating in place avoids copying pending promises. This cannot explain seconds of transfer time.

### Baseline and scaling

The M3 Air (16 GiB, same OS, compiler and OpenSSH) ran the existing preselected test in alternating 1/16/16/1 order, three independent processes per delay. Six samples per width, 3,600 SHA-256 comparisons passed. At 0, 40 and 150 ms the shipped 16-wide medians were .856 (.728–1.146), 2.134 (2.102–2.249) and 6.856 (6.705–7.091) seconds. Width one on the same revision was 3.572 (2.303–9.231), 23.819 (23.377–24.926) and 81.257 (79.593–83.123). The timer ended at no pending rows, ahead of explicit drain and hash checks. The machine was shared, with substantial load variation, especially on loopback. The test processes and OpenSSH launcher exited zero. An older outer log wrapper failed after being replaced mid-run.

The mini's rolling pipeline, with 32 slots, initially enumerates the whole directory. Cold loopback, one sample per tree of 1 KiB files. These numbers exclude persistence and upload staging. The 50k run still took 6.15 s down and 4.81 s up to finish its first file.

| Files | Get seconds | Files/s | Put seconds | Files/s | Peak MiB get / put |
|---:|---:|---:|---:|---:|---:|
| 5,000 | 1.750 | 2,857 | 3.566 | 1,402 | 14.5 / 14.5 |
| 10,000 | 3.781 | 2,645 | 8.963 | 1,116 | 19.2 / 17.5 |
| 50,000 | 24.790 | 2,017 | 40.696 | 1,229 | 44.3 / 49.0 |

At equivalent payload, one 10,240,000-byte file took .060 (.052–.072) down and .056 (.056–.058) up, one 51,200,000-byte file .108 (.107–.127) and .120 (.116–.121), three samples. The gap is large even before the queue. The existing Offline Files worker at 10,000 files took 12.969 s at 0 ms, including its fingerprinting, with a larger research count allowance and no library commit.

### How much latency is left

The [connection trace](PERFORMANCE.md#connection-setup) accounts for about seven turns to a fresh SFTP channel. A tiny regular download uses nine numbered requests in five dependent groups. Resolve root and target, open, recheck both and inspect the handle, read and probe EOF, then close. Nonempty local uploads on this OpenSSH setup used twelve requests in six turns through confirmed publication and cleanup. Empty uploads used eleven. Status and extension handling can change that count. More requests than turns are expected.

For N equal files, R seconds RTT, C independent file slots occupied until close, d dependent turns, q requests per file and Q request slots, a useful ideal lower bound for this implementation after setup is the largest of `ceil(N/C) × d × R`, `N × q × R / Q`, bytes in each direction divided by its available rate, and unavoidable serial client or server work. Add mandatory setup and discovery on the critical path. This assumes no short reads, stalls or contention. Sum only steps known to be sequential. Different channel negotiation or separately bounded handle and close stages can change the bound.

With 100 selected files at 150 ms and 16 slots, the round-based estimate is 6.30 s cold before scheduling and server costs. With 100 slots it is 1.80 s. A forced 100-file, 800 KiB experiment took 2.176–2.192 s, two verified runs. At 20 Mbit/s the payload alone for 100 × 8 KiB takes 328 ms. A 100-wide queue cannot be assumed safe on arbitrary servers. A directory adds its own open and READDIR stream. At 10,000 files, 64 slots and 150 ms, five turns per download already cost about 118 seconds in file-slot occupancy. This is a constraint of that algorithm and server, not a universal SFTP limit.
