# Air foreground queue measurements for PR #324

**Follow-up.** The first six pairs showed longer p95 display callback gaps with #324. A separately planned replication on the same simulator and the same two binaries reversed the direction in six of eight pairs. Across all 14 uninstrumented download pairs B admitted faster in 14, drained faster in 12 and had longer p95 gaps in eight. Neither a scrolling regression nor a scrolling improvement is established. The original results below are unchanged. [Replication and phase controls](#replication-on-the-untouched-binaries) follow them.

## Initial comparison

The patch cut download admission by 89% at the median. The 95th-percentile display callback gap grew in every download pair, by 5.54–34.33 ms. The difference persisted in both orders. Only four of six download queues drained sooner. These local results cannot establish SFTP throughput or physical-device smoothness.

## Release simulator, 31 December 2026

Stock 13-inch iPad Pro M5 simulator, iOS 27.2 (24B8117), on an 8-core M3 MacBook Air with 16 GiB, macOS 27.3.1 (26C91), Xcode 27.3 (27C47), Swift 6.4.4. AC power throughout, no host thermal warning, simulated thermal state nominal, low power off. Each cell gives the median and full range in ms over six fresh processes.

| Direction and endpoint | A, original | B, PR #324 | Pairs with lower B |
|---|---:|---:|---:|
| Download admission | 84.66 [78.67–90.59] | 9.21 [8.60–17.57] | 6/6 |
| Download start to drain | 3,572.36 [3,408.71–3,806.16] | 3,401.66 [2,864.36–3,994.87] | 4/6 |
| Download first visible work | 265.67 [251.48–411.79] | 245.07 [118.64–360.80] | 4/6 |
| Download p95 callback gap | 117.16 [102.23–125.61] | 131.95 [107.83–146.43] | 0/6 |
| Download longest gap | 169.14 [149.38–688.76] | 251.32 [199.21–367.36] | 2/6 |
| Upload admission | 107.61 [102.78–118.36] | 106.56 [103.91–124.64] | 3/6 |
| Upload start to drain | 3,529.53 [3,351.66–3,703.36] | 3,492.68 [3,169.12–4,283.04] | 4/6 |
| Upload first visible work | 287.92 [267.95–371.82] | 289.83 [278.45–308.39] | 3/6 |
| Upload p95 callback gap | 110.60 [95.37–124.69] | 120.32 [80.06–132.06] | 3/6 |
| Upload longest gap | 281.79 [153.30–316.33] | 291.61 [164.58–319.26] | 2/6 |

A is `8b6b45477fb62da1b8e5ae290377f57330737ad0`. For B apply the three commits from `db0b3a00..9524213ae090d7efc2290dd31974f06dc1ebab5b` to A in order. The resulting Git tree was `6083f066967fd0079078d5d4d960fea18e6a98a3`. The binary diffs from the respective bases matched exactly. Both builds used the same discovery overlay, nine pinned packages and separate absolute lab homes.

For each revision set an independent absolute `REMOTEFILES_LAB_HOME` and run the build once. Reuse the matching checkout and home for each test. Use a dedicated disposable stock simulator, no guest and a fresh evidence directory per invocation. Run only one command at a time on a quiet host. The Air used a separate fleet lease with a 55% idle threshold for every invocation.

```sh
python3 -B scripts/device-lab.py --simulator "$UDID" build --scheme RemoteFilesCoreCI --configuration Release --jobs 2 --no-provisioning-updates --wait-lock 0
python3 -B scripts/device-lab.py --simulator "$UDID" test --queue-screen "$DIRECTION"
```

The component uses real AppModel, protected files, saved queues and scrolling SwiftUI lists. Its local service implements single-file downloads and upload readback. It never opens a network connection or exercises overlapping SFTP. Each run confirmed 100 distinct completed names and direct equality of all 819,200 bytes after timing. The file named `queue-NNN.bin` contains 8,192 repetitions of byte NNN, 000 through 099. All 24 tests passed, zero skips or retries.

Elapsed time starts before enqueue and stops when the queue has neither active ID nor pending items, polled every 5 ms. Subtract admission per run for residual time. Upload admission awaits asynchronous work. Setup, listing, upload staging, view creation, idle warm-up, verification and teardown are outside this timer. Display intervals use main-run-loop CADisplayLink callback times, from the last pre-admission tick through the first tick after drain. Per-process p95 uses rank ceiling(0.95 × frames). A long interval exceeds twice the median of at least 12 idle intervals plus 1 ms. Active means an active ID and pending work. Visible also requires the foreground list to show more than one cell. The scroll counter requires the offset to change during a 16-point step or wrap. First visibility is an observation at a callback. These measures do not count rendered pixels.

## Paired samples in acquisition order

Pair by block, direction and order. AB pairs positions 1/2 and BA pairs 3/4. Times ending in MS use milliseconds. App CPU is cumulative user plus system time at the last observed sample, including launch, setup, verification and any observed teardown. RSS and physical footprint are sampled maxima in MiB. The external observer polled the simulator test-host process every 50 ms. It missed the first process and then checked new PIDs for up to three seconds. The missing readings are blank. Idle columns are host percentages at lease start and end. All starts met the threshold. Run 14 ended at 42.4% idle and the next run waited for recovery. Omitting its entire pair still gives five of five longer p95 gaps for B, median increase 16.76 ms. All runs remain in the primary results.

```csv
step,block,direction,order,arm,enqueueMS,elapsedMS,firstVisibleMS,idleMedianMS,medianGapMS,p95GapMS,maxGapMS,gapsOverTwiceIdle,frames,activeFrames,visibleFrames,scrollFrames,observed_cpu_ms,max_rss_mib,max_footprint_mib,app_sample_span_s,start_idle,end_idle
1,1,download,AB,A,87.440458,3806.162750,411.788667,17.078667,24.886708,102.289375,688.759958,26,81,79,79,79,,,,,69.2,62.7
2,1,download,AB,B,8.715667,2864.364958,265.264583,16.648292,18.556125,107.828167,240.345208,25,85,84,83,83,8519.949,350.172,40.487,9.167,73.5,78.2
3,1,download,BA,B,8.597958,3085.992000,120.984250,16.670500,19.575292,130.111125,262.301500,26,80,79,79,79,8651.829,351.141,41.846,8.612,72.1,75.6
4,1,download,BA,A,85.910667,3540.383625,254.110083,16.667667,18.954375,102.229542,152.444333,28,100,98,97,97,9252.427,351.547,40.846,9.155,69.5,69.5
5,1,upload,AB,A,118.361292,3535.325417,316.213750,16.684375,18.851958,123.212583,316.331167,30,94,93,93,93,9196.545,352.547,42.268,8.883,73.4,70.9
6,1,upload,AB,B,103.953958,3466.915208,286.537125,16.667583,18.464667,128.287583,210.015458,28,99,98,97,97,8848.974,352.906,42.174,8.653,70.3,76.3
7,1,upload,BA,B,124.639792,4283.044000,308.385667,17.112417,19.218458,132.061375,319.256417,37,104,102,102,102,10332.328,354.031,41.752,9.602,74.2,72.8
8,1,upload,BA,A,105.620625,3703.361417,285.835417,16.976708,19.210833,110.006750,294.687125,31,94,93,93,93,9191.657,351.953,40.846,8.795,69.7,65.2
9,2,upload,AB,A,107.409667,3351.656250,371.817083,16.547458,18.607625,124.687000,247.841000,28,89,88,87,87,8871.430,352.797,42.127,8.439,80.3,71.5
10,2,upload,AB,B,103.914000,3341.413417,293.131208,16.757750,18.657917,117.231250,297.495000,29,91,89,89,89,8846.532,352.516,41.424,8.628,68.9,71.8
11,2,upload,BA,B,105.488667,3518.439625,278.446417,16.955833,18.022917,92.303875,285.720458,31,102,100,100,100,8998.956,352.547,40.581,8.705,67.5,73.1
12,2,upload,BA,A,102.783292,3523.738458,267.953000,17.397000,18.528583,98.616125,268.899208,29,99,97,97,97,8999.521,351.594,40.565,8.697,73.7,71.1
13,2,download,AB,A,78.670458,3604.334750,271.135958,17.095500,22.761542,125.607750,273.356167,23,94,92,92,92,9053.721,352.516,41.206,8.613,76.7,77.0
14,2,download,AB,B,9.609833,3604.343458,224.881667,16.668250,23.450958,131.823458,199.210250,25,91,89,88,88,9758.717,350.031,39.956,9.427,77.0,42.4
15,2,download,BA,B,8.807667,3530.321625,118.636958,16.667000,20.156458,138.989167,235.300750,27,94,92,92,92,9175.406,351.594,41.909,9.180,73.5,78.3
16,2,download,BA,A,90.585750,3626.269875,251.481917,16.671500,23.639917,122.228625,149.381208,35,97,96,95,95,9401.839,352.500,40.659,9.653,77.3,64.5
17,3,download,AB,A,82.204250,3408.713250,262.268167,16.666958,21.866375,112.092833,168.739667,25,91,90,89,89,9149.057,351.281,40.987,8.874,64.7,74.5
18,3,download,AB,B,9.942208,3994.871167,311.673458,17.383250,21.622583,146.425042,280.558417,33,93,92,91,91,10186.169,347.562,45.612,9.617,65.5,65.7
19,3,download,BA,B,17.572125,3272.988708,360.795500,17.143042,21.139125,132.079792,367.363917,26,81,80,80,80,9311.286,350.969,41.424,10.240,70.0,68.0
20,3,download,BA,A,83.405250,3502.698958,269.078833,16.666917,21.961583,124.608917,169.544125,30,94,93,92,92,8943.668,351.281,40.643,8.830,71.8,74.5
21,3,upload,AB,A,107.950500,3578.639375,280.851167,16.667500,18.947917,111.191292,153.297167,33,100,99,98,98,9175.108,351.672,40.612,8.883,79.8,73.6
22,3,upload,AB,B,114.396667,3169.120917,307.336958,16.509458,17.995875,80.056333,314.952292,28,91,89,89,89,8963.110,354.172,41.893,9.059,76.7,70.4
23,3,upload,BA,B,107.623542,3707.134250,285.934333,16.666125,25.041792,123.398917,164.584375,34,97,96,95,95,9415.050,354.156,41.174,9.098,72.4,66.3
24,3,upload,BA,A,107.814750,3430.281583,289.997375,16.826833,18.825833,95.365167,302.583375,30,100,98,98,98,8884.726,352.281,40.237,8.756,73.5,69.6
```

## SHA-256 verification

| Input or result | SHA-256 |
|---|---|
| PR patch, Git binary diff | `8cf0f7a3a8d5c3f811f7348fb8ac28b11b12eb93a244c5596b25c0b81591d751` |
| Package.resolved | `6d110644253c1fb55a0debba24c692aff2dcb1e6619eb91ba0375f32f5cb45bc` |
| Canonical pins | `dd2f02b30039e9057aab395dbc49581e4d13878c422031ecf0701c07951315d7` |
| QueueScreenTests.swift | `cbefa62a5b474f7e55248492d8370d35cc10a61bd93a86b40c642266e18a4a82` |
| device-lab.py | `31539af7e32791f03c46a0dd48a62e7ba52063b065143105f13a59e341ea203b` |
| A test executable | `31485e4dbae6e09018274c0222eea17377a3f32f4bfd229cbaa035463ccbb7d8` |
| B test executable | `9a0acf53e1951dbb0c8e8f90846416300b8b6e1015d3c07cb7ffcdcd4f383976` |
| Expected 100 payloads, concatenated by ascending index | `661756ee23c39675e3a238a82100d505f4b4149eb8cdde7200de4838afe8fce2` |
| CSV above, UTF-8 including final LF | `8c10d504e812180ca640004a26668bd1de71f4cb7efdde61cf51b49090cb56e1` |
| Original 24 raw marker exports, retained on Air | `c09433fce2029d08f00593fd06e4a384d7255a7ee4f7c7f36bd1d0ecf1b1d670` |

The two executable hashes identify these builds. The fixture hash describes the expected payload. XCTest checked actual bytes directly, without exporting individual result hashes.

## Replication on the untouched binaries

The same stock simulator and A/B Release builds completed 16 more download-only cases in BAAB / ABBA / ABBA / BAAB order. Pair positions 1/2 and 3/4 in each block. All 16 passed all 100 byte comparisons and saved their source and test receipts. No run was skipped. Medians in ms, with full ranges, follow.

| Measure | A | B | Paired B minus A | B lower |
|---|---:|---:|---:|---:|
| enqueueMS | 78.58 [66.93–110.24] | 8.41 [7.44–16.98] | -70.13 [-102.75–-51.92] | 8/8 |
| elapsedMS | 3,426.05 [2,732.30–3,994.35] | 3,038.50 [2,537.07–3,494.59] | -361.40 [-538.91–-97.86] | 8/8 |
| firstVisibleMS | 250.25 [199.02–313.32] | 178.43 [157.80–309.58] | -58.83 [-142.33–76.82] | 7/8 |
| p95GapMS | 124.93 [116.32–153.01] | 118.21 [106.13–145.82] | -4.47 [-46.88–18.85] | 6/8 |
| maxGapMS | 229.83 [169.89–309.05] | 194.09 [157.27–320.79] | -27.62 [-82.29–81.13] | 6/8 |

The two independent series have paired p95 changes of +12.12 and −4.47 ms at the median. B had longer gaps in four out of seven AB pairs and four out of seven BA pairs combined. The before/after sign depended on the series. The shorter download admissions were consistent.

The CSV uses milliseconds for all timing fields with the MS suffix. The same auxiliary observer and idle gate were used. Its UTF-8 SHA-256 with final LF is `59dcf888b476dbb6aef65d1f6fdc46c29aaeed959e27a77f463cc66f7dd08132`.

```csv
step,block,position,arm,enqueueMS,elapsedMS,firstVisibleMS,idleMedianMS,medianGapMS,p95GapMS,maxGapMS,gapsOverTwiceIdle,frames,activeFrames,visibleFrames,scrollFrames,cpuMS,rssMiB,footprintMiB,start_idle,end_idle
1,1,1,B,16.983,2537.068,309.577,16.468,20.534,115.581,320.791,25,70,69,69,69,6771.906,349.844,40.456,74.200,76.900
2,1,2,A,68.899,2917.704,232.760,17.111,18.269,116.375,239.661,25,82,81,81,81,7757.093,351.422,40.737,72.700,76.300
3,1,3,A,66.931,2732.302,199.024,17.170,20.386,153.007,203.306,19,72,71,71,71,7369.645,352.094,40.643,76.200,76.900
4,1,4,B,8.440,2634.443,157.801,16.670,19.842,106.128,212.751,24,72,71,71,71,7326.352,350.656,41.393,74.500,77.000
5,2,1,A,78.231,3513.092,253.089,16.665,21.128,130.323,169.885,27,89,87,86,86,8451.946,351.047,41.018,70.200,74.100
6,2,2,B,8.508,3034.791,174.317,16.670,20.844,110.687,168.103,29,83,82,81,81,8810.976,350.719,41.252,74.800,76.000
7,2,3,B,7.485,3494.592,248.172,16.827,20.292,145.820,226.764,26,90,88,87,87,9494.942,351.672,40.721,73.300,76.800
8,2,4,A,110.240,3994.348,296.871,16.798,31.739,126.974,309.052,40,98,96,96,96,10111.078,351.938,40.034,77.700,69.900
9,3,1,A,94.557,3378.360,260.111,16.666,21.076,138.552,187.674,29,89,87,86,86,9306.412,350.578,40.206,69.700,77.900
10,3,2,B,7.436,3036.187,173.192,16.633,20.417,126.715,185.086,27,78,77,77,77,8660.257,350.016,39.862,75.800,75.700
11,3,3,B,7.685,3233.904,189.964,16.681,19.194,119.304,198.003,27,87,85,85,85,8701.819,350.828,41.393,75.800,75.800
12,3,4,A,79.000,3473.745,247.407,16.666,32.293,122.477,258.582,34,90,88,88,88,9042.848,349.797,39.393,76.800,77.200
13,4,1,B,8.417,3040.813,170.994,16.668,20.106,117.117,157.271,30,80,79,78,78,8474.677,349.234,40.018,77.000,76.000
14,4,2,A,77.870,3579.718,313.322,16.951,21.692,122.881,219.997,31,91,89,88,88,9052.433,350.750,40.659,75.900,73.500
15,4,3,A,78.937,3266.440,242.745,16.666,18.920,116.318,242.829,31,92,91,90,90,8832.736,349.781,39.377,75.200,76.500
16,4,4,B,8.408,3139.983,182.535,17.023,21.214,124.222,190.181,24,86,85,85,85,8725.105,351.891,41.471,71.000,77.200
```

## Separate simulator-only phase controls

Eight variants shared a single instrumented Release test host built from B. They ran in eight blocks with all variants in each block, each variant in every position once and every ordered pair of distinct neighbours in a block once. Compare within a block. None of these 64 diagnostic processes enters the untouched A/B comparison. All use the same foreground, scrolling, completed-name and byte requirements. They additionally decode and check the final saved revision, IDs, names, states and received counts. No network, overlapping SFTP or physical device participated.

The four factorial controls retain the candidate scheduler. Item restores the old per-file AppModel loop. Bulk admits the selection together. Full encodes the entire queue with JSONEncoder. Cache uses the candidate encoder. The reference for all other variants is bulkCache. The following interventions isolate specific work.

- memory keeps the latest encoded list in memory for verification. This diagnostic omits protected list writes. It retains payload protection and the normal queue transitions but cannot provide durability.
- frozen captures the initial and final item and activity snapshots only. It deliberately omits intermediate row updates, while the live status footer still observes background activity.
- pulse refreshes those snapshots on a display callback at most once per 100 ms when the completed count or active set changes. It also publishes the first and last states.
- equal uses an explicitly Equatable row comparing stable ID, state, received and expected bytes, partial version, message, active flag and retry availability. The fixture fixes all other metadata for the ID. It exercises no user actions.

Each callback snapshots main-actor counters after the scroll step. Each run emits the counters after its timing and verification. The counters cover actual function or body visits. They do not measure every SwiftUI update, layout pass or rendered frame. Post-admission persistence includes encoding and the list writer. Do not add those nested times twice. The interior p95 uses consecutive visible observations and excludes the first and post-drain intervals.

| Variant | Admission, ms | Drain, ms | p95 gap, ms | List bodies | Row bodies | Post-admission save, ms |
|---|---:|---:|---:|---:|---:|---:|
| itemFull | 95.5 | 4,094.2 [3,206.7–5,024.1] | 129.3 [113.9–208.9] | 201.0 | 7,230.5 | 472.2 |
| itemCache | 49.7 | 3,678.5 [3,037.2–4,382.2] | 132.8 [105.6–166.0] | 201.0 | 7,082.0 | 208.2 |
| bulkFull | 8.3 | 3,939.8 [3,247.2–4,469.2] | 125.9 [105.7–163.0] | 201.0 | 7,234.5 | 460.2 |
| bulkCache | 8.7 | 3,860.5 [2,982.4–4,077.1] | 129.1 [104.4–162.2] | 201.0 | 7,072.0 | 203.0 |
| memory | 7.1 | 3,263.3 [2,741.3–6,017.7] | 127.8 [99.9–199.4] | 201.0 | 7,076.5 | 51.9 |
| equal | 7.5 | 3,097.0 [2,506.7–3,671.7] | 122.2 [103.9–160.9] | 201.0 | 246.0 | 206.9 |
| pulse | 8.9 | 2,526.4 [2,219.9–9,325.1] | 114.4 [83.8–305.0] | 119.5 | 1,982.5 | 196.9 |
| frozen | 8.5 | 1,782.4 [1,332.1–2,339.6] | 63.0 [48.1–82.7] | 102.0 | 801.0 | 213.9 |

Each per-file admission run saved the list 100 times on entry. Batch admission saved it once. Both had 299 more saves after admission. Relative to bulkCache, median within-block changes in start-to-drain time were -392.89 ms (7/8 lower) for memory, -731.70 ms (7/8 lower) for equal, -1,005.96 ms (7/8 lower) for pulse and -1,724.80 ms (8/8 lower) for frozen. The corresponding p95 differences were -9.73 ms (5/8 lower), -7.43 ms (5/8 lower), -15.58 ms (5/8 lower) and -58.80 ms (8/8 lower). Rates and p95 alone obscure the different numbers of callbacks, so the data also include counts above 100 ms.

The reference spent a median 3.46% [3.06–3.70%] of long-interval wall time in persistence, of which protected writes accounted for 2.46 percentage points at the median. Times align counters at callback exit by adding the current callback cost and subtracting the previous one. The remaining time includes unmeasured layout, rendering and scheduling. With batch admission held constant, incremental encoding removed 269.7 ms of post-admission persistence time at the paired median, in the same direction for all eight blocks. Switching both admission and encoding from itemFull to bulkCache shifted p95 by −1.3 ms with equal wins and losses. This does not implicate either acceleration as a consistent cause of the long gaps.

Dropping pairs with a low reading at release for sensitivity only, the median drain differences were −625.9 ms for equal, −1,249.4 ms for pulse and −1,680.3 ms for frozen. The benefits varied. In block eight the equal variant reduced row evaluations from 7,115 to 225 but took 629 ms longer to drain.

First test a presentation optimisation with live action state and complete persistence. Reduce redundant row-body evaluations by comparing all displayed state and resolving actions by current ID. Isolate status text in its own observing subview. Verify mutable fields, identity changes, menus, accessibility and cancellation separately. Freezing rows or dropping writes are diagnostic bounds only.

All 64 processes passed. Host idle at launch ranged from 56.3% to 82.8%. Steps 3, 8, 27, 60, 64 finished below 55% idle. Further launches waited for recovery. The primary values retain all samples. Step 27 coincided with acute contention and remains visible in the range.

The CSV uses ms, MiB and host idle percentages. Rows, factories, lists and projections are call counts. The SHA-256 of the UTF-8 CSV with final LF is `ffc49faa9437b09a91a48a590b52fa50cf78b797398fc218f9868132405a56b1`. The generated diagnostic source diff is retained locally with SHA-256 `5cb875f77f3f17a5b7da28161961d134fba0ec90f2ed9b8e44cf89e314d28674`. The instrumented test executable is `778ca674939883aa456fed0c96c50b61e689fd7547befa7b31c3cc6ee01b779e`. The raw interval CSV is retained locally with SHA-256 `37168a7ddeda38281093546429e10c7605d48996cd4c2e58b28bd8374d1409dd`.

```csv
step,block,position,mode,enqueueMS,elapsedMS,firstVisibleMS,idleMedianMS,p95GapMS,maxGapMS,visibleInteriorP95MS,over100,gapsOverTwiceIdle,frames,activeFrames,visibleFrames,scrollFrames,admit_saves,admit_persistMS,post_saves,post_persistMS,post_encodeMS,post_writeMS,changeMS,lists,factories,rows,projections,cpuMS,rssMiB,footprintMiB,startIdle,endIdle
1,1,1,bulkCache,17.554,3985.279,376.012,16.691,124.367,384.590,105.900,7,33,94,93,93,93,1,4.375,299,209.780,42.600,147.445,84.141,201,7785,6938,0,11563.109,349.422,40.643,60.200,60.500
2,1,2,itemFull,110.364,4634.352,425.707,16.676,208.885,293.491,182.578,11,36,98,96,95,95,100,101.374,299,467.147,289.747,156.712,84.628,201,8120,7376,0,11402.378,351.797,41.206,62.100,66.500
3,1,3,equal,8.319,2826.047,190.253,16.671,120.680,182.778,116.884,6,23,76,75,74,74,1,2.441,299,178.471,34.969,126.639,67.190,201,5048,249,0,8662.362,349.609,39.987,66.900,49.800
4,1,4,pulse,16.099,2735.894,258.164,16.667,85.335,222.997,84.797,3,22,70,69,68,68,1,2.832,299,231.536,45.368,164.373,91.481,120,2962,1922,20,10735.565,350.047,39.706,59.700,58.600
5,1,5,bulkFull,13.678,4469.213,216.057,16.663,128.046,319.394,128.046,10,46,101,100,100,100,1,2.771,299,536.549,347.006,167.552,86.787,201,7873,7075,0,11957.227,351.766,40.706,56.300,71.900
6,1,6,memory,7.817,3860.254,233.312,16.328,142.190,245.041,128.885,8,34,90,88,88,88,1,2.381,299,59.336,41.851,0.616,78.874,201,8045,7277,0,11268.486,351.703,41.987,75.800,69.400
7,1,7,itemCache,54.644,3980.494,274.108,16.693,147.905,294.837,118.760,8,34,92,90,90,90,100,48.082,299,227.120,42.452,163.413,84.913,201,7997,7195,0,10963.743,351.672,40.659,74.800,71.900
8,1,8,frozen,12.854,1886.045,215.614,17.150,62.965,221.938,60.446,1,13,72,71,71,71,1,2.615,299,239.234,46.307,170.447,95.079,102,2185,725,2,8207.775,349.906,41.752,63.800,41.800
9,2,1,itemFull,85.247,4115.113,310.365,16.657,150.817,315.309,149.945,10,40,92,90,90,90,100,77.483,299,501.439,314.752,166.440,81.227,201,8002,7196,0,10990.134,352.328,41.034,72.300,73.300
10,2,2,pulse,8.519,2620.421,215.569,16.668,145.343,191.888,114.319,6,16,72,71,70,70,1,2.686,299,198.208,37.473,142.450,71.351,120,3032,1965,20,9495.605,350.188,39.909,72.700,71.300
11,2,3,bulkCache,7.125,3060.069,160.468,16.669,106.281,168.190,101.522,6,27,88,86,86,86,1,2.421,299,166.670,31.185,120.004,64.113,201,7878,7074,0,8156.135,351.312,41.174,77.500,76.400
12,2,4,memory,6.263,2828.267,175.769,16.818,108.142,175.882,107.846,5,24,78,77,77,77,1,1.575,299,42.558,30.013,0.474,55.992,201,7853,7161,0,8184.860,350.891,41.081,80.000,77.400
13,2,5,equal,7.341,2506.710,235.955,16.684,131.618,236.067,126.113,6,20,67,66,66,66,1,2.475,299,168.925,31.996,121.276,62.299,201,5208,243,0,8187.693,349.703,39.440,80.900,74.100
14,2,6,frozen,7.355,1379.770,165.219,16.668,58.842,144.655,55.084,1,13,53,51,50,50,1,2.546,299,171.370,33.550,121.382,65.300,102,2125,588,2,7403.801,350.516,41.393,78.900,71.500
15,2,7,bulkFull,7.370,3590.244,164.217,16.669,123.688,150.160,117.612,8,32,93,92,91,91,1,2.467,299,410.928,258.481,134.787,83.331,201,7912,7203,0,9015.636,351.594,41.456,79.800,82.500
16,2,8,itemCache,43.484,3177.212,213.345,16.675,123.998,222.534,111.957,7,24,87,85,85,85,100,37.675,299,174.908,32.648,125.931,67.893,201,7823,7104,0,8701.560,351.500,40.612,80.500,78.500
17,3,1,pulse,7.976,2219.910,198.188,17.306,96.141,198.374,96.141,3,18,60,58,58,58,1,2.990,299,174.473,34.140,123.613,66.709,118,2826,1832,18,8708.220,349.625,40.721,69.200,81.700
18,3,2,memory,6.194,2758.026,170.260,16.719,99.863,178.146,96.642,3,23,79,78,78,78,1,1.651,299,45.782,32.252,0.499,62.326,201,7776,7038,0,8001.415,349.375,39.846,79.000,78.900
19,3,3,itemFull,78.243,3206.747,255.924,16.669,113.855,256.044,103.728,7,27,90,88,88,88,100,72.396,299,371.713,233.308,122.885,66.749,201,7819,7143,0,8807.095,350.250,39.721,81.700,82.600
20,3,4,frozen,6.834,1332.055,110.319,16.909,61.584,120.427,49.223,1,13,52,51,51,51,1,2.328,299,174.222,34.115,123.352,67.065,102,2140,694,2,7024.825,350.156,42.346,81.200,81.700
21,3,5,bulkCache,7.003,2982.444,171.991,16.661,117.790,244.152,98.997,4,27,79,77,77,77,1,2.411,299,161.159,30.302,115.836,61.496,201,7873,7142,0,8438.642,350.844,41.377,82.800,82.100
22,3,6,itemCache,42.484,3300.059,194.766,16.785,116.499,199.663,111.373,6,29,92,90,90,90,100,37.076,299,177.726,33.223,128.011,68.879,201,7847,7101,0,8599.853,352.547,41.096,81.400,77.500
23,3,7,equal,6.679,2548.182,159.419,16.637,122.058,167.995,102.878,5,26,68,66,66,66,1,2.446,299,168.559,32.429,120.535,61.060,201,5210,408,0,7988.012,350.031,39.737,82.200,81.300
24,3,8,bulkFull,7.041,3247.200,166.342,16.831,115.776,203.810,114.554,9,26,88,87,87,87,1,2.528,299,373.769,234.802,123.619,66.876,201,8089,7370,0,8560.305,352.031,41.081,81.100,79.800
25,4,1,memory,6.138,2741.282,184.580,16.828,128.493,190.266,116.976,7,25,67,66,66,66,1,1.538,299,43.585,30.786,0.500,56.481,201,7710,6960,0,7998.114,350.078,39.737,75.300,79.500
26,4,2,frozen,7.028,1357.364,180.628,16.835,48.071,185.532,47.748,1,10,54,53,53,53,1,2.502,299,172.931,33.879,122.297,66.225,102,2092,724,2,6699.711,349.484,40.940,79.600,82.100
27,4,3,pulse,26.190,9325.089,575.940,16.751,305.019,828.839,284.314,24,74,119,118,118,118,1,6.257,299,519.686,87.739,367.999,215.797,148,5010,4050,49,23704.149,346.047,44.549,79.500,15.300
28,4,4,itemCache,71.495,4382.226,498.966,16.672,105.643,508.864,105.577,9,32,104,102,102,102,100,52.278,299,244.879,47.208,163.992,112.066,201,7812,7072,0,11674.818,350.031,39.768,64.700,73.600
29,4,5,itemFull,96.093,4070.024,359.421,16.668,121.991,244.474,119.014,10,42,98,96,95,95,100,89.604,299,461.611,286.297,154.397,84.642,201,8111,7386,0,10205.423,352.750,41.846,66.700,68.600
30,4,6,bulkFull,8.103,4459.313,231.551,16.670,162.984,232.792,150.616,10,40,106,104,103,103,1,2.515,299,513.861,316.853,173.031,92.536,201,7611,6890,0,11611.694,350.250,39.643,63.100,69.700
31,4,7,bulkCache,7.824,4077.058,146.201,16.669,151.704,292.607,150.717,11,30,89,88,88,88,1,3.349,299,225.932,42.616,158.868,86.973,201,7800,7070,0,10689.156,350.203,39.956,73.300,60.000
32,4,8,equal,7.438,3154.132,198.476,16.668,122.246,200.358,122.246,6,25,81,79,79,79,1,2.639,299,206.498,40.729,145.747,80.384,201,5057,254,0,9773.479,349.453,40.393,66.200,64.500
33,5,1,frozen,9.828,2258.960,251.583,16.669,82.745,220.452,79.877,1,17,78,77,76,76,1,3.405,299,248.951,50.017,173.764,106.329,102,2154,877,2,9887.215,349.984,41.362,67.800,55.900
34,5,2,itemCache,47.693,3565.967,231.587,16.634,122.662,258.821,109.801,9,30,94,92,92,92,100,41.745,299,205.037,39.790,145.668,80.274,201,7619,6893,0,10420.556,350.938,39.377,62.700,66.000
35,5,3,memory,8.200,3474.277,211.049,16.686,127.107,211.222,122.404,7,31,91,90,90,90,1,2.058,299,55.985,39.116,0.641,75.394,201,7887,7037,0,10760.765,351.719,41.862,66.800,67.800
36,5,4,bulkFull,7.610,4002.929,202.276,16.682,138.471,216.752,107.016,6,38,98,97,97,97,1,2.568,299,477.806,296.746,159.775,82.039,201,7869,7081,0,10466.595,352.031,41.299,67.700,66.200
37,5,5,pulse,9.258,2261.998,246.457,16.671,83.781,253.891,73.198,3,16,69,67,67,67,1,3.412,299,193.282,38.612,135.639,75.111,118,2913,1825,18,8797.918,349.125,39.784,63.500,62.400
38,5,6,equal,9.017,3190.763,219.324,16.683,122.708,222.091,112.533,6,26,75,74,74,74,1,3.150,299,220.375,41.532,157.753,87.488,201,5044,223,0,9877.432,349.562,40.206,66.900,59.300
39,5,7,itemFull,102.161,4160.979,294.045,16.671,136.674,302.612,135.327,10,39,96,94,94,94,100,93.878,299,477.270,298.044,159.056,81.015,201,7951,7265,0,10616.130,351.281,40.393,68.700,64.300
40,5,8,bulkCache,20.814,4028.256,541.118,16.669,133.872,466.446,130.809,8,33,90,89,88,88,1,2.765,299,201.316,38.420,143.971,87.511,201,7791,7022,0,10650.496,349.812,40.612,62.500,59.200
41,6,1,itemCache,47.973,3791.077,255.167,16.665,141.551,263.566,139.292,9,30,91,90,90,90,100,40.391,299,215.490,41.406,153.182,83.383,201,7602,6832,0,10755.012,350.656,40.752,62.600,66.200
42,6,2,bulkFull,8.573,4128.338,196.028,16.668,146.458,285.947,137.204,9,35,98,96,96,96,1,2.203,299,469.674,296.533,152.529,81.898,201,7994,7287,0,11007.293,351.750,41.737,58.800,60.000
43,6,3,frozen,9.364,2088.249,243.988,16.677,75.264,251.827,74.927,1,13,72,71,71,71,1,3.145,299,240.164,47.006,169.105,100.164,102,2107,889,2,9249.079,350.344,41.659,67.300,62.800
44,6,4,equal,7.491,3084.146,195.157,16.668,103.925,180.374,103.925,5,29,80,79,78,78,1,2.995,299,208.081,40.119,148.206,80.490,201,4866,334,0,9482.067,348.000,39.143,63.000,61.900
45,6,5,memory,6.335,3377.809,186.536,16.665,136.592,190.647,126.491,8,23,82,81,81,81,1,1.587,299,56.459,38.936,0.767,78.021,201,7740,7026,0,10184.199,349.453,40.096,64.700,64.500
46,6,6,bulkCache,9.499,3988.111,250.881,16.713,162.236,261.510,144.997,11,31,92,91,91,91,1,2.991,299,204.727,39.170,146.307,77.503,201,8102,7309,0,10623.465,351.000,40.799,68.000,61.800
47,6,7,pulse,10.351,2560.753,226.237,16.696,113.781,235.931,87.887,4,18,70,68,68,68,1,2.783,299,201.688,40.775,141.345,77.334,120,2989,2000,20,9175.377,349.781,40.674,57.900,67.800
48,6,8,itemFull,99.421,5024.129,304.096,16.692,161.958,308.114,158.167,13,44,103,101,101,101,100,93.320,299,557.601,342.307,188.557,104.029,201,7706,7014,0,11572.187,351.484,41.049,67.700,66.900
49,7,1,bulkFull,10.708,3857.778,211.077,16.704,120.402,268.526,115.674,6,34,99,97,97,97,1,2.360,299,450.653,284.076,147.165,78.648,201,8064,7266,0,10348.254,352.078,40.674,68.200,66.200
50,7,2,equal,7.404,3109.880,208.778,16.727,115.781,217.957,115.781,8,26,82,80,80,80,1,2.773,299,219.193,41.302,157.380,83.539,201,5023,222,0,9621.814,347.906,38.846,66.400,67.500
51,7,3,itemCache,51.463,3993.288,261.105,16.792,165.985,271.862,146.330,10,31,88,86,86,86,100,45.823,299,211.265,40.686,150.450,82.737,201,7734,7065,0,11056.002,350.859,39.706,64.900,56.700
52,7,4,bulkCache,7.017,3735.781,274.412,16.829,139.163,250.978,128.183,7,28,91,90,89,89,1,2.674,299,211.833,40.605,150.707,81.114,201,7654,6949,0,10457.708,351.250,41.315,61.900,67.500
53,7,5,frozen,8.221,2339.622,212.634,16.666,74.590,186.433,74.431,2,17,81,80,79,79,1,2.810,299,262.713,52.062,182.324,114.323,102,2233,1062,2,9314.721,350.406,40.971,65.500,67.900
54,7,6,itemFull,93.659,3934.055,295.308,16.796,121.127,303.503,110.609,7,35,93,91,91,91,100,86.591,299,459.519,283.107,155.486,87.999,201,7870,7065,0,10233.152,352.406,41.690,67.700,61.500
55,7,7,memory,11.772,3148.853,213.890,16.670,126.472,222.524,126.472,8,26,81,80,80,80,1,2.241,299,47.891,33.398,0.542,68.532,201,7974,7309,0,9498.981,350.844,40.987,68.700,65.900
56,7,8,pulse,7.478,2330.088,125.648,16.607,129.651,177.131,91.765,4,18,68,66,66,66,1,2.599,299,184.496,36.817,127.649,70.072,119,3415,2159,19,8204.993,351.828,42.487,70.500,63.800
57,8,1,equal,25.590,3671.728,474.998,16.687,160.932,482.686,159.453,8,26,71,70,70,70,1,4.123,299,207.254,38.694,145.798,97.157,201,5045,225,0,9844.217,348.391,41.237,65.800,66.200
58,8,2,bulkCache,16.837,3042.675,269.459,16.680,104.407,237.352,83.296,5,27,83,82,81,81,1,3.989,299,174.085,33.283,124.317,69.376,201,7828,7115,0,8765.441,350.562,40.846,62.500,63.600
59,8,3,bulkFull,11.847,3876.681,221.919,16.667,105.690,331.236,105.690,6,38,100,99,98,98,1,2.761,299,448.488,275.721,151.717,86.154,201,8093,7320,0,9778.946,351.047,40.674,58.400,66.600
60,8,4,itemFull,94.928,4073.226,280.713,16.669,114.945,170.232,102.452,7,43,99,98,97,97,100,85.964,299,478.134,288.264,164.803,98.607,201,8030,7285,0,9775.016,351.344,41.456,63.400,41.000
61,8,5,itemCache,52.256,3037.227,232.234,16.726,151.129,241.078,111.840,6,24,84,83,83,83,100,38.323,299,180.345,33.796,129.503,72.042,201,7860,7092,0,8756.760,351.516,40.596,70.600,71.800
62,8,6,pulse,7.989,2492.006,198.586,16.687,114.932,175.420,82.793,4,19,76,74,73,73,1,2.577,299,195.575,38.514,137.386,78.969,119,3569,2282,19,8930.827,351.609,41.456,73.900,73.600
63,8,7,frozen,8.718,1678.727,229.092,16.664,63.059,232.918,54.014,1,14,63,62,62,62,1,2.538,299,188.609,37.740,132.242,78.136,102,1901,1022,2,8205.899,350.188,40.924,76.400,70.500
64,8,8,memory,8.048,6017.662,233.842,16.652,199.420,396.351,175.997,19,41,104,103,103,103,1,2.467,299,88.636,62.472,1.504,133.764,201,7880,7115,0,13079.364,349.531,48.706,60.800,35.900
```
