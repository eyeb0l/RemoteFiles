# Air PUT trial stopped at the capacity check

**Staged admission never ran.** The 1,000-file, 150 ms pair verified all 2,000 transfers. B reached its initial capacity check and fell back to the same 100-file ceiling as A. The 53 ms difference between these two observations cannot estimate the effect of staging.

The Air remained at Foundation’s *fair* thermal state during the final ten-minute readiness check. The other two 150 ms pairs, the 0 and 40 ms controls and the conditional 10,000-file trials were held. No thermal, power or capacity setting was overridden.

## One cold pair on 31 December 2026

Each invocation used one counted `folderput:1000:1024:wide:150:cold`, a fresh disposable loopback OpenSSH server and an empty destination. Both arms used the same Release binary, 1,024-byte synthetic files, automatic width and a 1 MiB byte allowance. The relay imposed 150 ms of round-trip delay with no bandwidth cap, jitter, injected stalls or competing browser. A ran first. Each column contains one observation.

| Measurement | A control | B requested |
|---|---:|---:|
| Occupancy mode / version | 1 / 1 | 2 / 1 |
| Manager wall time (s) | 15.135834 | 15.083266 |
| Wall plus state and destination checks (s) | 15.319645 | 15.251486 |
| First reported completion (s) | 3.127937 | 3.130566 |
| Client CPU (s) | 3.3032 | 3.4351 |
| Main thread CPU (s) | 0.3362 | 0.3394 |
| Peak process footprint (MiB) | 16.751 | 16.688 |
| Root timing sample (ms) | 152.600 | 154.832 |
| Capacity checks / pressure | 0 / 0 | 1 / 1 |
| Staged / admissions above 100 | 0 / 0 | 0 / 0 |
| Width / peak active files | 100 / 100 | 100 / 100 |
| Peak charged / pending review | 131 / 131 | 131 / 131 |
| Peak active bytes / progress including pending completions (KiB) | 100 / 131 | 100 / 131 |
| Mean requests in flight | 193.534 | 193.652 |
| Peak requests in flight | 500 | 500 |
| SSH bytes to server | 3,618,489 | 3,618,489 |
| SSH bytes to client | 1,660,670 | 1,674,018 |
| Journal commits | 177 | 169 |
| CPU idle at lease start | 65.7% | 59.0% |
| CPU idle at lease end | 62.6% | 66.9% |

Each invocation finished 1,000 files with 1,000 tiny WRITE acknowledgements. Each recorded 19,007 requests, with no requests, files, close waiters or uncommitted completions left at drain. The 3,000 negative LSTAT replies per arm match two [absence checks at preflight](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/SFTPRemoteFileService.swift#L2688-L2702) and the [destination recheck before linking](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/SFTPRemoteFileService.swift#L3103-L3110) per file. [Only a missing name passes](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/SFTPRemoteFileService.swift#L3004-L3008). All 1,000 OPEN, WRITE, CLOSE and HARDLINK operations per arm succeeded. Both launchers exited zero. No launcher warnings, relay errors, teardown errors or active connections at exit appeared.

[Wall time](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Benchmarks/Avalanche/TransferBenchmarks.swift#L134-L196) covers manager work, local capture, cold connection, transfer, durable publication and drain. The first completion is the first increase the [manager reports](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Benchmarks/Avalanche/FolderBenchmarks.swift#L72-L80). Individual phase times overlap across files and cannot be added to obtain wall time. Client CPU and lifetime peak physical footprint describe the XCTest process. Wire bytes cover the two relay directions between snapshots. Fixture generation, process startup, host pin setup and post-run validation fall outside wall time. Verified time adds the saved-state and destination checks. The source rehash is separate.

The runner checks the restored job and ledger, matches the private capture against the remote output, verifies filenames, sizes and SHA-256 against the expected manifest, then hashes the original source again. Both arms matched `f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a`. The independent verifier regenerates this digest. Raw outputs, logs, identities and local paths stay off the data branch.

## What the pressure flag establishes

1. [The initial gate](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/FolderPutOccupancy.swift#L39-L59) runs only for qualifying B cohorts. B’s one capacity check proves it passed the size, count, freshness and distance tests. The measured root value is the shorter of [two dependent operations](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/FolderTransferService.swift#L139-L151), subject to the [spread check](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/FolderTransferWorker.swift#L52-L68). A bypassed this gate. Its zero pressure flag gives no independent reading of available capacity.
2. B reported `putCapacityChecks=1`, `putPressure=1` and `putStaged=0`. This isolates the initial decision to another folder worker in the process or capacity below 160. Later checks require staging. There was no timing backoff, missing hard-link capability or refusal. The counter does not distinguish the initial causes.
3. [The real macOS capacity check](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/FolderTransferWorker.swift#L344-L396) requires low power mode off, nominal thermal state and available file descriptors. The smallest positive capacity step is 192, with another 192 slots reserved. A failed limit query, an effective limit below 384 or fewer than 384 provably free slots in the scanned prefix can also return zero. The parent shell’s generous limits do not establish the child’s free descriptors. This macOS path has no mobile memory-headroom test.
4. The local lease tool sampled CPU idle with `top`. The launch wrapper separately read `pmset -g therm`. The local pmset(1) manual describes CPU-speed conditions. Its clear result means no warning was reported. The installed Foundation header defines fair as slightly elevated. The portable receipt names that warning check `pmsetClear`. No Foundation thermal sample was recorded inside either timed job. The first direct reading, 19 seconds after B’s lease ended, was fair. Thermal veto is plausible and remains unconfirmed.

### Can measurement change eligibility?

[The benchmark](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Benchmarks/Avalanche/FolderBenchmarks.swift#L6-L15) requires automatic width and request counters. It launches one folder job. [The real SFTP worker](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/FolderTransferWorker.swift#L475-L505) uses the shared process-local activity counter and actual capacity. The separate fixture server and proxy cannot increment that in-process counter. The seven deterministic tests inject capacity and are separate from the two workload runs.

Both modes collect [locked request counters](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Vendor/Citadel/Sources/Citadel/SFTP/Client/SFTPRequestMetrics.swift#L64-L115), [main-actor ticks](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Benchmarks/Avalanche/Measurements.swift#L49-L81), capture observations, [database totals and awaited phase callbacks](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/FolderTransferWorker.swift#L1508-L1554). These add work and can perturb timing, descriptor use or heat. The root check happens before the per-file callbacks. Only staging enables [close admission waits](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/FolderPutOccupancy.swift#L163-L174) and [single-WRITE pacing](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/SFTPRemoteFileService.swift#L3666-L3671). Neither applied to this pair. The data do not isolate the effect of instrumentation on eligibility.

### Foreground observations, separate from the workloads

The final no-workload window ran from 15:05:47 to 15:15:47 UTC. All 11 scheduled Foundation readings, including both boundaries, were fair with low power mode off. The [read-only monitor](benchmarks/air-put-stages/observe_readiness.js) read the property before registering for notifications as required by the installed SDK. Earlier monitors registered first, so no conclusion relies on the absence of events in those earlier windows. In 3 separate foreground cross-checks, Foundation was fair while `pmset` reported no thermal or performance warning. These readings do not increase the sample count of the single A/B pair.

## Provenance and reuse

- Evaluation revision [`05988cb3c0f4`](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/FolderPutOccupancy.swift), tree `1d06e837d28c964863c2e47e34c550b3d5d4425a`. The [parent revision](https://github.com/eyeb0l/RemoteFiles/commit/b168850533485be0390ce854e4298c781fd922d9) failed Swift exclusivity checks at lines 31 and 96 in FolderTransferWorker.swift. It produced no test binary or samples. [The correction](https://github.com/eyeb0l/RemoteFiles/commit/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee) snapshots inputs before mutation.
- Apple M3 MacBook Air, 8 cores, 16 GiB, macOS 27.3.1 (26C91), Xcode 27.3 (27C47), Swift 6.4.4, OpenSSH 10.6p1. One incremental two-job Release build after the correction, nine pinned dependencies, arm64 executable `cb7115ca6a4ef55bb5b5d00b4b8e44f7c00c6c3017b17de3517875dcbfa580cf`. All seven [deterministic tests](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Benchmarks/Avalanche/FolderPutOccupancyTests.swift) passed without skips. The new compiler warning concerns conversion of the default clock closure to Sendable at [line 479](https://github.com/eyeb0l/RemoteFiles/blob/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee/Sources/RemoteFilesCore/FolderTransferWorker.swift#L479).
- Separate exclusive leases, 55% minimum idle at launch, AC power, 8 GiB free-space floor, 1,200 seconds maximum per lease. The corrected build left 11.01 GiB free. No device, simulator, real server or user file was used.
- The two sanitised observations inside [the evidence receipt](benchmarks/air-put-stages/evidence.json) retain all 39 emitted PUT fields per invocation, timings, settings, operation histograms, relay counters, host boundaries and private-row hashes. The campaign identifier was removed. Benchmark JSONL files stay local. The same receipt records the build, tests, scheduled readings, held steps and script digests.
- Run `python3 -B docs/benchmarks/air-put-stages/verify.py` from this data revision. [The verifier](benchmarks/air-put-stages/verify.py) needs only the Python standard library. It checks exported digests and accounting. Recomputing the original launcher-log and raw-row hashes requires the private files.

For a separate reproduction, keep [run_sample.py](benchmarks/air-put-stages/run_sample.py) outside a clean checkout of the evaluation revision. Use an exclusive checkout and a fresh private output directory. Replace the shell variables with absolute paths. The arm directory must be new. Under the same power, **nominal** thermal, disk, idle and lease controls, freeze the arm with `python3 -B scripts/benchmark_avalanche.py build "$arm"`. Run `xcrun xctest -XCTest AvalancheBenchmarks.FolderPutOccupancyTests "$arm/AvalancheBenchmarks.xctest"` and require all seven passes. For each separately leased observation run `python3 -B "$driver" STEP "$arm" "$output"`. The driver selects exactly one numbered case, one validated arm, two free loopback ports and a new result file. It checks nominal state before launch. This stricter foreground check was added after the original pair.

The original plan assigns steps 1–6 to 1,000 files at 150 ms in AB, BA, AB order. Steps 7–10 and 11–14 are AB, BA at 0 and 40 ms. Steps 15–20 and 21–26 are conditional 10,000-file groups at 150 and 0 ms. Only steps 1 and 2 ran here. Before scaling, require successful integrity checks and actual engagement in distant B, with both `putStaged=1` and `putAbove100>0`.
