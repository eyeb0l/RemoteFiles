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

Two arms alternate AB/BA. For larger sets the runner rotates the starting arm, reversing after each full rotation. Each sample uses a new test process, destination and loopback relay. The runner checks the test executable, build receipt and Python and shell drivers before and after each successful sample. The isolated launcher creates ephemeral client and server keys, pins the exact host key, uses the SFTP subsystem and owns cleanup. The default ports are 36512 and 36513. Set `--port` to reserve another adjacent pair. The fixtures are disposable. Use no real profiles, credentials, directories or servers.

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
- `verifiedMS` adds the saved-state check and independent destination manifest time to wall time. The runner checks the source against the deterministic plan. It rehashes the source before accepting each destination sample, outside the wall timer. The verifier rejects extra hard links. Saved rows are matched to their original admissions. Walk packages are mapped to their logical paths. Only the worker's empty UUID scratch directories are ignored. Extra names, links, missing files, bad lengths, duplicates or differing SHA-256 values reject a sample. The independent verifier is outside app throughput.
- `requests` counts numbered SFTP operations, including EOF, missing names during conflict checks and failed writes. It excludes SSH negotiation and SFTP INIT. Mean outstanding requests are the sum of elapsed request lifetimes divided by the capture interval, including deferred replies. Peak active queue rows can include a draining predecessor. Use the transport's last-batch peak where available. Browser runs include both clients in the request and wire counters. A listing that spans the transfer cutoff reports its elapsed and full durations separately. The summary gives the number of runs without a completed listing and the number without a start.
- `network` measures encrypted TCP stream bytes through the relay with snapshots after warm-up and after SFTP drain, before the independent check and teardown. This includes framing, authentication and close traffic but excludes IP/TCP headers and retransmissions. `overheadBytes` subtracts one payload or two for streamed copies. Server-side copies and competing browser runs omit that estimate. Per-direction payload utilisation uses the configured bottleneck.
- CPU is client process time and main-thread CPU, relative to wall time. Peak footprint is process-lifetime physical footprint, including setup. The 16 ms probe measures delayed main-actor turns. It cannot count dropped display frames. Logical and physical writes are kernel counters. Unix calls include non-filesystem calls. Queue counts cover actual JSON encoder/write calls, including protected fallback. Energy is the kernel estimate in joules when available. No server or relay energy is attributed to the app.
- `--no-counters` disables request and queue capture in the measured interval. It still runs the same transfer and verifier. Deferred replies cannot be proven drained in this mode, so wire totals are excluded from comparisons. Use it to estimate observer cost. The runner copies its own package manifest and test sources into .build/avalanche, using RemoteFilesCore as a dependency and copying the project lockfile. The compiler flag `REMOTEFILES_SFTP_BENCHMARK` is absent in ordinary builds. Summaries reject failures and duplicate samples and keep distinct binaries, fixture hashes, environments and link settings separate.

Run the queue-only series with `REMOTEFILES_AVALANCHE_QUEUE=1 REMOTEFILES_BENCHMARK_RUNS=3 xcrun xctest -XCTest AvalancheBenchmarks.QueuePersistenceBenchmarkTests/testQueueOnly "$lab/after/AvalancheBenchmarks.xctest"`. This uses an immediate test transport and real manager, local staging, writes and reopen verification. It does not measure SSH throughput.

## Leaderboard

### What the 150 ms tests show

- **100 × 8 KiB folder download** — [three Release runs each](benchmarks/avalanche/folder.csv) at `f7083a6c` took 2.525 s cold (2.510–2.529) and 1.493 s with a prepared private connection (1.468–1.517). With independent state and destination checks those medians were 2.556 and 1.521 s. The first completed file was reported at 2.290 and 1.261 s respectively. Only the preconnected experiment was under two seconds. The app cannot claim that time for the first folder a person selects while browsing. The separate connection isolates the browser from a stalled transfer and binds the job to its saved host keys.
- **10,000 × 1 KiB folder download** — in the [fixed window sweep](benchmarks/avalanche/README.md#fixed-window-research), moving from 100 to 256 occupied file slots cut the median from 80.022 to 32.926 s. A 512-slot experiment reached 18.198 s. All 100,111 numbered requests remained. These are fixed-window stress tests on a Mac.
- **10,000 × 1 KiB folder upload** — the [staged experiment](benchmarks/avalanche/staged-uploads.md) lost all three pairs, taking 387.21 s at the median against 195.78 s for the control. A late acknowledgement reduced the window for the rest of every staged run.
- **1,000 × 1 KiB on the MacBook Air** — the [automatic download window](AVALANCHE_AIR_GET_GAP.md) never admitted more than 100 files in six 150 ms trials. It could not exercise the proposed 256-file renewal rule. The medians were 9.684 s and 9.673 s. Capacity checks prevented staged uploads in the [first upload pair](AVALANCHE_AIR_PUT_STAGES.md). Of [two more pairs](AVALANCHE_AIR_PUT_SUPPLEMENT.md) the staging experiment won once and lost once. Neither Air series reached 10,000 files.

The latest folder upload tests include private creation, before-publication checkpoints, checked publication and cleanup. Older upload rows that predate this protocol remain labelled by revision. They are not interchangeable controls.

### Later controlled comparisons

[Full leaderboard and samples](benchmarks/avalanche/README.md) · [Independent iPad simulator runs](AVALANCHE_AIR_QUEUE_324.md)

These are measurements of separate changes. Multiplying the factors would double count shared work. The larger folder engine uses its own journal. The original app cannot admit one 10,000-file folder as a saved selection.

| Priority | Scope | Baseline → candidate | Time saved | Factor | Confidence and risk |
|---|---|---:|---:|---:|---|
| 1 · [#324](https://github.com/eyeb0l/RemoteFiles/pull/324) | Save a selection of 100 downloads | 88.9 → 8.1 ms | 80.8 ms | 10.96× | High for admission, low risk. Simulator display gaps inconclusive. |
| 2 · [#326](https://github.com/eyeb0l/RemoteFiles/pull/326) | 100 × 64 KiB downloads, warm 10 ms | 2.507 → 2.473 s | 0.034 s | 1.01× | Six pairs. Valuable for fewer saves and disk writes. Keep lifecycle and relaunch tests. |
| 3 · [#335](https://github.com/eyeb0l/RemoteFiles/pull/335) parallel uploads | 100 × 1 KiB uploads, cold 40 ms | 27.843 → 2.525 s | 25.318 s | 11.03× | Four pairs. CPU 2.86 → 0.51 s, peak 9.7 → 10.8 MiB. Verify independent cancellation and safe retry with shared channels. |
| 3 · Same-profile copies | 20 × 8 KiB, warm 40 ms | 10.970 → 1.387 s | 9.583 s | 7.91× | Four pairs. Server copy extension. Keep the single-channel and streaming fallback tests. |
| 3 · Two-profile copies | 20 × 8 KiB, warm 40 ms | 10.249 → 1.624 s | 8.625 s | 6.31× | Four pairs on one server. First completion 121 ms later. Check both connections and changed sources. |
| 4 · [#337](https://github.com/eyeb0l/RemoteFiles/pull/337) paced reads | 100 × 8 KiB selected downloads, cold 150 ms | 6.758 → 4.469 s | 2.289 s | 1.51× | Four pairs. Warm 6.135 → 3.859 s. CPU 1.00 → 0.69 s and peak 11.3 → 13.0 MiB cold. Check slow replies, refusals and LAN latency. |
| 5 · Folder journal locality | 50,000 × 1 KiB folder download, cold loopback | 37.382 → 32.123 s | 5.259 s | 1.16× | Two pairs, low timing confidence. Keep rebuild, low-space and interrupted-commit tests. |
| 6 · Early folder channel | 100 × 8 KiB folder download, cold 150 ms, fixed 100 | 3.001 → 2.587 s | 0.415 s | 1.16× | Three pairs. Check recovery when the server permits only one channel. |
| 7 · [Missing file sizes](AVALANCHE_AIR_LISTED_SIZES.md) | 1,000 × 1 KiB folder downloads, cold 150 ms, size withheld | 162.452 → 13.654 s | 148.798 s | 11.90× | Three pairs on M3 Air. Applies only to missing metadata. Peak outstanding requests rose from 300 to 390. |
| Rejected · [Fewer directory reads](benchmarks/avalanche/README.md#fewer-directory-reads-in-offline-files) | 1,000 × 1 KiB tree, cold 0 ms, Offline Files | 1.277 → 1.363 s | −0.086 s | 0.94× | Three pairs. 762 fewer requests gave no wall-time gain. |
| Rejected · [Staged uploads](benchmarks/avalanche/staged-uploads.md) | 1,000 × 1 KiB folder upload, cold 150 ms | 15.100 → 12.594 s | +2.505 s | 1.20× | Three pairs. Higher peak memory and more journal commits. |
| Rejected · [Staged uploads](benchmarks/avalanche/staged-uploads.md) | 10,000 × 1 KiB folder upload, cold 150 ms | 195.784 → 387.213 s | -191.429 s | 0.51× | Three pairs. Both arms backed off. High timing variability. |
| Research only · Fixed window | 10,000 × 1 KiB folder download, cold 150 ms, 100 → 512 | 80.022 → 18.198 s | 61.824 s | 4.40× | Three pairs. Requires real device and descriptor-limit evidence before adoption. Peak memory climbed from 20 to 38 MiB. |

The upload, copy and paced read rows use the [newer combined client](benchmarks/avalanche/README.md#saved-queues-after-the-recovery-and-pacing-changes). Uploads and copies finished sooner in all four pairs for every workload tested. Loopback selected downloads of 100 × 1 KiB were slower in three pairs (0.276 → 0.286 s at the median). In the [12-pair loopback recheck](benchmarks/avalanche/README.md#rechecking-the-selected-download-regression) the 1 KiB candidate won five pairs, the 8 KiB candidate six. The same driver confirmed a 0.763 s loss against the earlier paced candidate for cold 150 ms downloads. These are saved-queue results on the Mac. Folder transfers have a separate journal and admission policy.

The missing-size row uses the difference and ratio of medians. The median of the paired savings was 148.873 s and the median paired speed-up was 11.91×. With ordinary OpenSSH listings the change saved only 0.040 s per pair at the median, and one of the three pairs was slower.

Each row uses the stated implementation revision in the linked data. These measurements precede subsequent correctness work. The report distinguishes original controls, isolated research branches, release candidates and the first standalone folder workload. The folder-specific modes require the folder engine and its corresponding harness extension.

**Review order.** [#325](https://github.com/eyeb0l/RemoteFiles/pull/325) documents the experiments. [#328](https://github.com/eyeb0l/RemoteFiles/pull/328) adds an opt-in foreground measurement and device readiness checks. Neither changes production scheduling. Keep the activity-row and footer experiments separate. Their [simulator measurements](AVALANCHE_AIR_FOOTER_V2.md) show a shorter drain with more estimated missed refreshes. [#329](https://github.com/eyeb0l/RemoteFiles/pull/329) adds the bounded folder journal and [#330](https://github.com/eyeb0l/RemoteFiles/pull/330) adds its integrity-checked capture. These are prerequisites for recovery. Neither enables folder transfer by itself. The locality experiment above measures an additional change.

Use [#333](https://github.com/eyeb0l/RemoteFiles/pull/333) on top of [#325](https://github.com/eyeb0l/RemoteFiles/pull/325) to reproduce packet loss in a disposable Linux guest with ordinary OpenSSH. Follow #326 with [#337](https://github.com/eyeb0l/RemoteFiles/pull/337) for selected downloads. Follow #332 with [#335](https://github.com/eyeb0l/RemoteFiles/pull/335) for uploads and copies. These two paths can be reviewed independently. The full folder stack depends on both and on #330.

### First pass

31 December 2026. Start point `db0b3a00`. M2 Mac mini, 8 GiB, macOS 27.3.1, Xcode 27.3, Swift 6.4.4, OpenSSH 10.6p1, pinned package SHA-256 `6d110644253c1fb55a0debba24c692aff2dcb1e6619eb91ba0375f32f5cb45bc`. These are local results, independent of review and hosted checks. Times are medians in seconds with min–max in parentheses, three samples per arm in alternating order, except where marked. The saved-queue comparisons used the same test overlay `aedfadb7`, before the separate SwiftPM runner and stricter accounting. All destination hashes matched and all series passed the final shared source check. One of 24 download samples reported a relay error. These runs do not support wire-byte comparisons. New work uses schema 3. Older measurements remain here for comparison with later corrections.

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

### Measurements after the first reviews

The following campaigns used the isolated Release package and schema 2 (`e1639aaa`), interleaved three times per arm. Copy checks then compared paths and bytes only. Schema 3 also rejects aliases and checks which copy mechanism ran. The checked SFTP interval ends at transfer drain, including acknowledged close, in-process persistence and finalisation. Independent verification follows. Clean build receipts name each arm and hash the binary. The baseline revision was e1639aaa. Selection does not include the prior listing. Warm starts prime the relevant SSH transports. OpenSSH is on the same Mac behind the loopback relay. Load was variable and briefly high during the first download pair. Treat differences of a few percent with caution.

| Change | Scenario | Before in s | After in s | Saved in s | Speed-up |
|---|---|---:|---:|---:|---:|
| Adaptive download `6442531c` | 100 × 8 KiB selected downloads cold, 150 ms | 6.827 (6.820–6.930) | 3.822 (3.818–3.831) | 3.005 | 1.79× |
| Same | 100 × 1 KiB downloads with discovery warm, 40 ms | 2.066 (2.047–2.095) | 2.129 (2.082–2.132) | -0.063 | 0.97× |
| Same | 100 × 8 KiB selected downloads cold, 0 ms | 0.443 (0.426–0.464) | 0.441 (0.427–0.453) | 0.002 | 1.00× |
| Same | 100 empty selected downloads warm, 100 ms | 4.335 (4.317–4.346) | 4.335 (4.321–4.363) | 0.001 | 1.00× |
| Same | 100 × 64 KiB selected downloads warm, 10 ms | 2.685 (2.675–2.785) | 2.762 (2.742–2.832) | -0.076 | 0.97× |
| Upload overlap `23655852` | 100 × 1 KiB uploads cold, 40 ms | 27.873 (27.864–27.972) | 2.562 (2.485–2.572) | 25.311 | 10.88× |
| Same | 100 empty uploads warm, 10 ms | 7.079 (7.079–7.384) | 0.709 (0.705–0.728) | 6.371 | 9.99× |
| Same | 100 × 1 KiB uploads cold, 0 ms | 0.503 (0.483–0.543) | 0.298 (0.293–0.301) | 0.205 | 1.69× |
| Same | 20 × 8 KiB same-profile copies warm, 40 ms | 11.053 (11.019–11.076) | 1.401 (1.400–1.420) | 9.653 | 7.89× |
| Same | 20 × 8 KiB cross-profile copies warm, 40 ms | 10.205 (10.159–10.322) | 1.432 (1.405–1.483) | 8.773 | 7.13× |

- Adaptive download (arm 314f9bb7) widened from 16 to 48 for the 8 KiB delayed case. Median client CPU went from 1,077 to 680 ms and memory from 11.8 to 12.8 MiB. It did not widen in the other cases. First completion took 2.01 vs 2.05 seconds at 150 ms. Remaining main-thread pauses exceeded 100 ms in several cases. This is an intermediate result, before the separate tiny-file rule or queue changes.
- Upload overlap (arm 3bd19b22) reduced median CPU from 2,965 to 608 ms at 40 ms. Peak process footprint increased from 10.0 to 10.5 MiB. First completion took 703 vs 721 ms. Copies used two profiles of a single isolated host in the cross-profile case. These runs preceded the independent-link check, the retry on a full staging volume, and the late waiter fix. No different-host claim.
- Independent M3 Air validation of #324 used the same selected entries as AppModel and a separate Release test overlay. Six pairs at each delay, ordered ABBA three times, 36 cold processes, 3,600 verified 8 KiB files. Median elapsed at 0 ms was .400 (.385–.683) to .249 (.237–.404), at 40 ms 2.109 (2.094–2.115) to 2.023 (2.018–2.067), at 150 ms 6.800 (6.793–6.819) to 6.701 (6.692–6.712). Manager admission through the first no-pending poll excludes listing, final active-ID drain, disconnect, hashing and UI. Total CPU fell across the series. Elapsed time fell in all 18 pairs. At 40 ms the median paired system CPU cost rose 48 ms, offset by 116 ms less user CPU.

### Baseline and scaling

The M3 Air (16 GiB, same OS, compiler and OpenSSH) ran the existing preselected test in alternating 1/16/16/1 order, three independent processes per delay. Six samples per width, 3,600 SHA-256 comparisons passed. At 0, 40 and 150 ms the shipped 16-wide medians were .856 (.728–1.146), 2.134 (2.102–2.249) and 6.856 (6.705–7.091) seconds. Width one on the same revision was 3.572 (2.303–9.231), 23.819 (23.377–24.926) and 81.257 (79.593–83.123). The timer ended at no pending rows, ahead of explicit drain and hash checks. The machine was shared, with substantial load variation, especially on loopback. The test processes and OpenSSH launcher exited zero. An older outer log wrapper failed after being replaced mid-run.

The mini's rolling pipeline, with 32 slots, initially enumerates the whole directory. Cold loopback, one sample per tree of 1 KiB files. These numbers exclude persistence and upload staging. The 50k run still took 6.15 s down and 4.81 s up to finish its first file.

| Files | Get seconds | Files/s | Put seconds | Files/s | Peak MiB get / put |
|---:|---:|---:|---:|---:|---:|
| 5,000 | 1.750 | 2,857 | 3.566 | 1,402 | 14.5 / 14.5 |
| 10,000 | 3.781 | 2,645 | 8.963 | 1,116 | 19.2 / 17.5 |
| 50,000 | 24.790 | 2,017 | 40.696 | 1,229 | 44.3 / 49.0 |

At equivalent payload, one 10,240,000-byte file took .060 (.052–.072) down and .056 (.056–.058) up, one 51,200,000-byte file .108 (.107–.127) and .120 (.116–.121), three samples. The gap is large even before the queue. The existing Offline Files worker at 10,000 files took 12.969 s at 0 ms, including its fingerprinting, with a larger research count allowance and no library commit.

### First complete folder jobs

The original 100-download and 500-transfer queues cannot admit these trees. The experimental folder path uses one saved parent and a private protected SQLite member journal. Timed work includes directory discovery, upload capture, admission, permissions, transfer, publication, commits at synchronous FULL, queue drain and close. Every saved job and member is reopened afterwards, with independent SHA-256 verification of every name and file. These app-core measurements exclude the picker, file provider costs and UI rendering. They are early controls for later work, with no finite comparison against an unsupported selection.

One sample per size, 1 KiB files, cold 0 ms loopback, width 32, 1 MiB payload credit, combined branch at `84d5410b`. Subsequent changes added upload directory markers, stricter quota checks and changed-source handling. The last column includes saved-state and content verification.

| Direction | Files | Wall s | Files/s | First s | Main CPU ms | Peak MiB | Disk writes MB | Commits | Parent writes | Verified s |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Download | 1,000 | 0.694 | 1,441 | 0.109 | 11 | 11.2 | 12.4 | 56 | 4 | 0.808 |
| Upload | 1,000 | 0.837 | 1,194 | 0.204 | 15 | 10.8 | 10.9 | 52 | 3 | 1.007 |
| Download | 5,000 | 3.238 | 1,544 | 0.110 | 45 | 14.3 | 89.4 | 252 | 4 | 3.811 |
| Upload | 5,000 | 4.104 | 1,218 | 0.750 | 61 | 13.7 | 74.1 | 241 | 3 | 4.898 |
| Download | 10,000 | 6.700 | 1,492 | 0.110 | 95 | 18.1 | 229.8 | 497 | 4 | 8.850 |
| Upload | 10,000 | 10.947 | 914 | 4.079 | 139 | 17.3 | 187.3 | 475 | 3 | 14.552 |
| Download | 50,000 | 38.314 | 1,305 | 0.168 | 525 | 45.1 | 2047.6 | 2,459 | 4 | 49.727 |
| Upload | 50,000 | 59.781 | 836 | 24.230 | 792 | 44.5 | 1757.1 | 2,349 | 3 | 81.963 |

At 50,000 files, macOS reported 2.05 GB of client disk writes for a 51.2 MB download. Capturing the upload took 24.06 seconds before any local file could be sent. Memory is a process lifetime peak. Neither every byte written nor the full peak can be attributed to SQLite.

A separate sweep after the first directory marker and quota fixes (`91511a69`, two samples per setting) varied only the folder file limit. Each run kept the same 1 MiB credit cap. Times in seconds.

| Workload | 32 | 64 | 100 | First at 32 / 100 | Peak MiB at 32 / 100 |
|---|---:|---:|---:|---:|---:|
| 100 × 8 KiB download folder cold, 150 ms | 5.327 (5.249–5.405) | 3.741 (3.733–3.749) | 2.919 (2.890–2.948) | 2.748 / 2.708 | 11.3 / 14.0 |
| 100 × 8 KiB download folder warm, 150 ms | 4.684 (4.673–4.696) | 3.187 (3.113–3.261) | 2.309 (2.302–2.317) | 2.109 / 2.101 | 11.8 / 14.6 |
| 100 × 1 KiB upload folder cold, 40 ms | 1.876 (1.867–1.885) | 1.392 (1.378–1.406) | 1.153 (1.149–1.157) | 0.926 / 0.934 | 9.9 / 12.7 |
| 100 × 1 KiB upload folder warm, 150 ms | 5.517 (5.492–5.541) | 3.641 (3.641–3.641) | 2.776 (2.774–2.779) | 2.066 / 2.073 | 10.2 / 12.7 |
| 1,000 × 1 KiB download folder cold, 0 ms | 0.699 (0.698–0.699) | 0.714 (0.700–0.729) | 0.702 (0.702–0.702) | 0.106 / 0.117 | 11.3 / 13.9 |
| 1,000 × 1 KiB upload folder cold, 0 ms | 0.899 (0.894–0.904) | 0.859 (0.845–0.873) | 0.850 (0.841–0.859) | 0.201 / 0.223 | 10.9 / 13.5 |

### How much latency is left

The [connection trace](PERFORMANCE.md#connection-setup) accounts for about seven turns to a fresh SFTP channel. A tiny regular download uses nine numbered requests in five dependent groups. Resolve root and target, open, recheck both and inspect the handle, read and probe EOF, then close. Nonempty local uploads on this OpenSSH setup used twelve requests in six turns through confirmed publication and cleanup. Empty uploads used eleven. Status and extension handling can change that count. More requests than turns are expected.

For N equal files, R seconds RTT, C independent file slots occupied until close, d dependent turns, q requests per file and Q request slots, a useful ideal lower bound for this implementation after setup is the largest of `ceil(N/C) × d × R`, `N × q × R / Q`, bytes in each direction divided by its available rate, and unavoidable serial client or server work. Add mandatory setup and discovery on the critical path. This assumes no short reads, stalls or contention. Sum only steps known to be sequential. Different channel negotiation or separately bounded handle and close stages can change the bound.

With 100 selected files at 150 ms and 16 slots, the round-based estimate is 6.30 s cold before scheduling and server costs. With 100 slots it is 1.80 s. A forced 100-file, 800 KiB experiment took 2.176–2.192 s, two verified runs. At 20 Mbit/s the payload alone for 100 × 8 KiB takes 328 ms. A 100-wide queue cannot be assumed safe on arbitrary servers. A directory adds its own open and READDIR stream. At 10,000 files, 64 slots and 150 ms, five turns per download already cost about 118 seconds in file-slot occupancy. This is a constraint of that algorithm and server, not a universal SFTP limit.

### Floor for the checked folder path

For the 100-file cold folder job, a first estimate is seven turns to open the SFTP service, at least two for root checks and the first directory page, then five dependent groups for the first complete download. At 150 ms this is approximately 2.10 s before local publication. The observed first completion was 2.29 s. The ceiling on stored payloads, availability of the file channel, directory batching, server scheduling and the final drain all matter. A warm test deliberately removes the connection work from the timed interval. Hiding it after the tap would not count as an improvement.

Each 1 KiB checked folder download in the 10,000-file sweep used four REALPATHs, one OPEN, two handle checks, two READs (including EOF) and one CLOSE. Add one root REALPATH, OPENDIR, 108 READDIRs and one directory CLOSE. With five turns per file, holding slots through completion gives 75.0, 30.0 and 15.0 s of occupancy at 100, 256 and 512 slots respectively. The measured medians are 5.02, 2.93 and 3.20 s above those partial floors. Discovery overlaps file work, so adding its full time would count some of the same wait twice.

The [later upload path](benchmarks/avalanche/staged-uploads.md) measured 190,007 requests for 10,000 files, including no-follow existence checks and acknowledged cleanup. Eight dependent turns at 100 slots cost about 120 s in file occupancy. The payload alone takes only 4.096 s at 20 Mbit/s. On that shaped connection the encrypted protocol traffic must also fit, with client and server directions considered separately. The latency estimate describes the tested implementation. A design that safely releases individual resources at different points can have a different bound.
