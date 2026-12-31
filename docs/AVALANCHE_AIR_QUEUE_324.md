# Air foreground queue measurements for PR #324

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
