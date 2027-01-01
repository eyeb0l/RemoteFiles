# MacBook Air · untraced folder GET · 31 December 2026

**Neither arm reached the wide window required for the experiment.** In all six 150 ms runs both the largest offered width and the active-file peak were 100. The [B renewal check](https://github.com/eyeb0l/RemoteFiles/blob/ca906b3c059109e28f3265fd870e9274c87f4da4/Sources/RemoteFilesCore/FolderTransferWorker.swift#L415-L444) requires a 256-file window. These untraced measurements establish no speed-up and cannot identify what limited expansion.

The median paired wall difference was +5.1 ms (A minus B), ranging from −24.2 to +48.6 ms. Only pair 3 at 150 ms had nominal readings at both ends of both runs. Its difference was −24.2 ms. The single 0 ms pair peaked at 32 files in each arm.

Steps 1 and 4 (A at 150 ms) and 8 (B at 0 ms) ended at fair thermal status. All other timed readings were nominal. Cooling pauses totalled 838.1 seconds across builds, checks and trials. Launches stopped after step 8. The second 0 ms pair, both 40 ms pairs and the conditional 10,000-file runs did not run. Every completed observation is included.

All eight runs matched the independent SHA-256 manifest. They covered 8,000 files and 80,152 SFTP requests without a failed or outstanding request. Each run recorded 56 journal commits. Both clients passed the seven ordinary checks. A passed all 27 window tests and B passed all 35.

## Paired results

| Files · RTT | Pair | Wall A / B (s) | A − B (s) | Verified A / B (s) | First A / B (s) | Width A / B | Peak files A / B | Peak requests A / B |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 1k · 150 ms | 1 · AB | 9.6837 / 9.6351 | +0.0486 | 9.8078 / 9.7626 | 2.2504 / 2.2400 | 100 / 100 | 100 / 100 | 301 / 301 |
| 1k · 150 ms | 2 · BA | 9.6785 / 9.6734 | +0.0051 | 9.8103 / 9.8043 | 2.2428 / 2.2438 | 100 / 100 | 100 / 100 | 301 / 301 |
| 1k · 150 ms | 3 · AB | 9.6868 / 9.7110 | -0.0242 | 9.8094 / 9.8435 | 2.2370 / 2.2417 | 100 / 100 | 100 / 100 | 301 / 301 |
| 1k · 0 ms | 1 · AB | 0.6938 / 0.6933 | +0.0004 | 0.8054 / 0.8032 | 0.0865 / 0.0894 | 32 / 32 | 32 / 32 | 88 / 77 |

Differences use A minus B within each pair. A positive difference indicates a shorter B time for that pair. Each summary gives the median and, where values varied, [minimum–maximum]. A pair's percentage is 100 × (1 − B/A). These small interleaved samples are descriptive. No samples from other machines or traced arms enter the comparison.

| Files · RTT | Pairs | Wall A − B (s) | Verified A − B (s) | First A − B (s) | Wall difference (%) |
|---|---:|---:|---:|---:|---:|
| 1k · 150 ms | 3 | 0.0051 [-0.0242–0.0486] | 0.0060 [-0.0341–0.0452] | -0.0009 [-0.0047–0.0104] | 0.05 [-0.25–0.50] |
| 1k · 0 ms | 1 | 0.0004 | 0.0023 | -0.0029 | 0.06 |

<details>
<summary>Timing, request counts, client cost and reproduction</summary>

## Timing and request counts

| Files · RTT | Arm | n | Wall (s) | Verified (s) | First (s) | Mean requests in flight | SFTP calls/file | Wire overhead (KiB) | Journal commits |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1k · 150 ms | A | 3 | 9.684 [9.679–9.687] | 9.809 [9.808–9.810] | 2.243 [2.237–2.250] | 158.3 [158.3–158.5] | 10.0190 | 2089.8 [2087.5–2104.1] | 56.0 |
| 1k · 150 ms | B | 3 | 9.673 [9.635–9.711] | 9.804 [9.763–9.844] | 2.242 [2.240–2.244] | 158.7 [158.0–159.2] | 10.0190 | 2104.2 [2102.7–2105.9] | 56.0 |
| 1k · 0 ms | A | 1 | 0.694 | 0.805 | 0.086 | 8.3 | 10.0190 | 2044.2 | 56.0 |
| 1k · 0 ms | B | 1 | 0.693 | 0.803 | 0.089 | 8.6 | 10.0190 | 2048.3 | 56.0 |

Wall time runs from the client timeline start to the folder job finishing. First is the first observed increase in the completed file count. Verified adds the saved-state, ledger and destination checks to wall time. It excludes the separate source rehash. Fixture generation, OpenSSH startup, test launcher overhead, teardown and compilation sit outside these totals. The relay measures both directions of the encrypted stream. Wire overhead subtracts the file payload. Mean request concurrency is summed SFTP request time divided by capture duration. Peak requests, the highest offered width and peak active files measure different things. Neither an arm label nor these peaks establishes that a renewal happened or how long a width lasted.

## Client cost and conditions

| Files · RTT | Arm | Client CPU (s) | Main CPU (ms) | Max main delay (ms) | Late / total ticks | Peak (MiB) | Client energy (J) |
|---|---|---:|---:|---:|---:|---:|---:|
| 1k · 150 ms | A | 2.506 [2.497–2.666] | 197.4 [195.9–197.8] | 2.00 [1.71–2.22] | 0 / 1741 | 15.2 [15.2–15.3] | 2.680 [2.487–2.709] |
| 1k · 150 ms | B | 2.480 [2.470–2.521] | 197.5 [189.6–199.5] | 3.70 [2.52–3.89] | 0 / 1736 | 14.9 [14.8–15.2] | 2.708 [2.678–2.741] |
| 1k · 0 ms | A | 1.046 | 9.4 | 1.19 | 0 / 41 | 11.4 | 3.588 |
| 1k · 0 ms | B | 1.046 | 9.3 | 1.10 | 0 / 41 | 11.5 | 3.526 |

Late ticks are main-actor probe turns at least 16 ms late, counted over all runs per arm. The probe does not measure rendered frames. Peak memory is each client process's lifetime high-water mark. Energy is the per-process resource counter delta where available. It excludes the relay, server and whole-system costs.

Total wall time was 59.4557 s and the total including verification was 60.4465 s. The relay recorded 0 transfer and 0 teardown errors. The independent source rehash and destination manifest matched on every run.

Each launch used an exclusive lease, at least 55% CPU idle at grant, no competing build or test worker, AC power, low power mode off, nominal native thermal state and an 8 GiB disk floor plus a fixture allowance. Grant idle was 74.8–81.7%. The minimum free space at measured boundaries was 12.72 GiB. The three thermal readings are pre-lease, grant and post-command (0 nominal, 1 fair). These are boundary checks. They cannot exclude an intervening change.

## Provenance and reproduction

MacBook Air, 8-core Apple M3, 16 GiB, macOS 27.3.1 (26C91), Apple Swift 6.4.4, Xcode 27.3 (27C47), OpenSSH 10.6p1. Release arm64. The two commits differ only in the worker and its window tests. The [source opt-in](https://github.com/eyeb0l/RemoteFiles/blob/ca906b3c059109e28f3265fd870e9274c87f4da4/Sources/RemoteFilesCore/FolderTransferWorker.swift#L606-L615) applies to a fresh automatic real-service folder download with listed sizes. The client contains no gap traces or policy counters.

| Arm | Commit | Revision | Executable SHA-256 |
|---|---|---|---|
| A | [30c208b3](https://github.com/eyeb0l/RemoteFiles/commit/30c208b319307784e88861d40100da6355e0fd18) | `30c208b319307784e88861d40100da6355e0fd18` | `2bd46ea33c48e2091767770e86cd53740d197db6741e33981ef3aee7f22ab2b4` |
| B | [ca906b3c](https://github.com/eyeb0l/RemoteFiles/commit/ca906b3c059109e28f3265fd870e9274c87f4da4) | `ca906b3c059109e28f3265fd870e9274c87f4da4` | `7029b47808f8b4dd07f193275be885c8afaf0a332691e66d04ac4b0c4d4ab277` |

- Both client and root lockfiles have SHA-256 `6d110644253c1fb55a0debba24c692aff2dcb1e6619eb91ba0375f32f5cb45bc`. All nine checked-out revisions matched. The canonical sorted pin list has SHA-256 `dd2f02b30039e9057aab395dbc49581e4d13878c422031ecf0701c07951315d7`.
- The five runner files have combined SHA-256 `3f42cefe37c24140a279d03a1733ea834578a844c3b10d39371b2aafb7754345`, using the checked-in runner digest.
- The test bundles were frozen before adding the original window tests and their two helpers to a separate test build in the private generated package. All 27 A and 35 B window tests passed. Each ordinary bundle passed seven tests and skipped the two fixture-only entry points. The runner invokes the operation entry point for each timed observation. The recovery entry point was outside this comparison. Both builds emitted the same warning about the clock closure's conversion to a Sendable function.
- Run `python3 -B scripts/benchmark_avalanche.py build "$arm_dir"` on each clean revision with one private SwiftPM cache. This uses forced resolution, Release, two jobs, testing enabled and the standard benchmark define. Keep both bundles outside the client build directory.
- From B with those bundles, run the following once for each CSV row in step order. Set `arm` to A or B and `arm_dir` to the corresponding absolute bundle directory. Set `files` and `rtt` from that row. Each step uses a new output and a free loopback port pair starting at 37610 + 2 × step. Leave all custom benchmark environment variables unset.

```sh
python3 -B scripts/benchmark_avalanche.py run --arm "$arm=$arm_dir" \
  --case "folderget:$files:1024:wide:$rtt:cold" --runs 1 \
  --port "$port" --output "$output"
```

The launcher used a new disposable loopback-only OpenSSH fixture, host identities and client process for each step. No bandwidth limit, jitter, browser work, masked file sizes, manual window, special modes or tracing. Request counting stayed on. A cold run includes the job connection. Warm runs were outside the planned pairs. Observations use independent one-run campaigns, so the CSV pair and position come from the predeclared schedule. All rows for a file count have the same independently generated name, length and SHA-256 manifest.

- 1,000 files, `f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a`

</details>

<details>
<summary>Individual observations and private receipt hashes</summary>

One CSV row per launch. The raw SHA-256 includes the original JSONL line feed. The full JSONL, logs, provenance and both frozen clients remain on the Air. The following CSV includes its final line feed in SHA-256 `b00cacc677a7d408d28c9c6957470058923ae8680daf93b737b0f46038d69596`.

```csv
step,files,rttMS,pair,pos,arm,startUTC,wallMS,verifiedMS,firstMS,lastMS,stateMS,destinationMS,sourceMS,discoveredMS,connectMS,captureMS,width,creditBytes,peakFiles,lastBatchPeakFiles,lastBatchPeakReadBytes,journalCommits,journalChanges,parentSaves,parentBytes,requests,perFile,peakRequests,meanRequests,outstanding,failed,maxLatencyUS,OPEN,OPENDIR,REALPATH,STAT,FSTAT,CLOSE,READ,READDIR,eofREAD,eofREADDIR,peakOPEN,peakREAD,payloadBytes,overheadBytes,downBytes,upBytes,connections,channels,relayErrors,teardownErrors,cpuMS,mainMS,maxDelayMS,ticks,late16,logicalWrites,diskWrites,peakBytes,clientJ,idleStart,idleEnd,load1,load5,load15,freeGiB,ac,thermal,lowPower,leaseSeconds,verified,manifestSHA256,rawSHA256
1,1000,150,1,1,A,2026-12-31T16:56:34.039041+00:00,9683.700792,9807.794707991652,2250.428833,9683.610917,67.573333,56.52058299165219,33.11154094990343,1811.16075,640.9169435501099,9683.815167,100,1048576,100,100,102500,56,3003,4,3637,10019,10.019,301,158.45530418930596,0,0,227483,1000,1,4001,0,2000,1001,2000,16,1000,5,100,200,1024000,2137571,2237034,924537,1,2,0,0,2496.83,195.945042,1.99875,580,0,22180524,11030528,15942304,2.679570595,78.4,82.5,2.53564453125,3.037109375,3.6689453125,12.721538543701172,1,0-0-1,0,12.58,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,73a0e779697be0f256b6b2e476f0af1768c4524cb6c7a71e8394ebd0f080b333
2,1000,150,1,2,B,2026-12-31T16:58:01.901113+00:00,9635.078083,9762.603207985654,2240.039625,9634.9345,70.404333,57.12079198565334,34.306082990951836,1801.8395,636.991024017334,9635.279332999999,100,1048576,100,100,102500,56,3003,4,3633,10019,10.019,301,159.2267024107458,0,0,223513,1000,1,4001,0,2000,1001,2000,16,1000,5,100,200,1024000,2153155,2252618,924537,1,2,0,0,2520.709,199.5305,3.69925,576,0,22233772,11063296,15483600,2.708002453,74.8,81.3,2.5126953125,2.89501953125,3.5478515625,12.719291687011719,1,0-0-0,0,12.35,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,0c2e0a134ad83cec0ffc07c69eeca6316257cee83170859e7829034466a9e187
3,1000,150,2,1,B,2026-12-31T16:58:22.367006+00:00,9673.418249999999,9804.290541000242,2243.752208,9673.332583000001,73.437083,57.43520800024271,34.36824993696064,1802.925583,636.7200613021851,9673.569334000002,100,1048576,100,100,102500,56,3003,4,3645,10019,10.019,301,158.70472810941035,0,0,225598,1000,1,4001,0,2000,1001,2000,16,1000,5,100,200,1024000,2154739,2254202,924537,1,2,0,0,2470.443,189.626958,3.885625,579,0,22516396,11079680,15631032,2.740676716,78.8,81.6,2.14453125,2.78759765625,3.4931640625,12.721080780029297,1,0-0-0,0,12.35,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,04c330e059b9d8c4501cfed39140760bbb70434f2b08f44e9e96a094958c6dcb
4,1000,150,2,2,A,2026-12-31T16:58:39.880121+00:00,9678.531375,9810.281500011837,2242.844041,9678.441041,73.407542,58.34258301183581,40.761042037047446,1804.9095,634.1390609741211,9678.66675,100,1048576,100,100,102500,56,3003,4,3629,10019,10.019,301,158.30145541481733,0,0,224502,1000,1,4001,0,2000,1001,2000,16,1000,5,100,200,1024000,2139979,2239442,924537,1,2,0,0,2505.608,197.420875,1.713917,580,0,22295212,11091968,16073400,2.709186123,81.7,81.1,2.11181640625,2.74853515625,3.466796875,12.720695495605469,1,0-0-1,0,12.33,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,eb55c7e560a463cf38d39d62551cf9750f35122dbac98dc35a07d9983827dcc5
5,1000,150,3,1,A,2026-12-31T17:00:04.044902+00:00,9686.809625,9809.385124994866,2236.978166,9686.664665999999,66.2375,56.33799999486655,34.51391705311835,1802.02625,633.4620714187622,9687.015041999999,100,1048576,100,100,102500,56,3003,4,3629,10019,10.019,301,158.34818944219413,0,0,223970,1000,1,4001,0,2000,1001,2000,16,1000,5,100,200,1024000,2154611,2254074,924537,1,2,0,0,2665.509,197.763417,2.222375,581,0,21918380,11075584,15925920,2.48678698,76.5,81.0,2.30908203125,2.66015625,3.36279296875,12.71993637084961,1,0-0-0,0,12.34,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,38e9418c9f9431c360c8b13510412edf918492dad73feaac449279d5047eb77a
6,1000,150,3,2,B,2026-12-31T17:00:21.391077+00:00,9711.039375,9843.528833917575,2241.717833,9710.896208,74.074709,58.41474991757423,34.34474999085069,1807.681625,637.550950050354,9711.210625,100,1048576,100,100,102500,56,3003,4,3629,10019,10.019,301,157.98229461221268,0,0,225403,1000,1,4001,0,2000,1001,2000,16,1000,5,100,200,1024000,2156391,2255854,924537,1,2,0,0,2479.564,197.516375,2.523334,581,0,21795500,11087872,15925920,2.677902229,81.3,77.4,2.3125,2.6337890625,3.3359375,12.719379425048828,1,0-0-0,0,12.37,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,421800cc9980467a536064003a62571124f4abb3b822d5219c2bcd8f79f63cb2
7,1000,0,1,1,A,2026-12-31T17:00:40.906250+00:00,693.7875,805.4423749784263,86.475333,693.723125,55.544083,56.11079197842628,34.42291705869138,192.399208,23.892998695373535,693.844875,32,1048576,32,32,21525,56,3003,4,3645,10019,10.019,88,8.329263799779454,0,0,77291,1000,1,4001,0,2000,1001,2000,16,1000,5,26,42,1024000,2093239,2192702,924537,1,2,0,0,1045.596,9.364666,1.1855,41,0,21672620,10752000,11977376,3.588164514,79.4,81.1,2.30859375,2.6083984375,3.31005859375,12.719047546386719,1,0-0-0,0,3.34,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,361ef19db9098b5581fc3bd816711244b28a247666b859ab0ec713732a3ab2e8
8,1000,0,1,2,B,2026-12-31T17:00:49.255844+00:00,693.341375,803.1641659326318,89.390625,692.248916,52.311916,57.51087493263185,34.395124996080995,194.386541,25.848984718322754,693.391292,32,1048576,32,32,25625,56,3003,4,3637,10019,10.019,77,8.583022412689889,0,0,79164,1000,1,4001,0,2000,1001,2000,16,1000,5,19,50,1024000,2097491,2196954,924537,1,2,0,0,1045.8739999999998,9.282583,1.103584,41,0,21742252,10752000,12059272,3.526223876,78.2,70.7,2.36376953125,2.61474609375,3.30810546875,12.718585968017578,1,0-0-1,0,3.09,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,be3aef49db76d16f1b27ae768ef959aef2fae00fd785bba19fb5cb498f107f89
```

</details>
