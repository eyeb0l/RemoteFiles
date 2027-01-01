# Activity rows on the Air · stock iPad simulator, sampler v2

Six matched Release pairs per direction, 31 December 2026. A is PR #324. B adds Activity row equality and action handling. Changes below are B minus A. Negative times mean B finished sooner. A positive missed-share change means a larger proportion of estimated refresh opportunities were missed. Each effect is the median of the six paired differences.

**Download** · drain -481.95 ms (5/6 lower) · p95 callback +7.92 ms (3/6 lower) · missed share +1.68 pp (1/6 lower)

**Upload** · drain -143.89 ms (5/6 lower) · p95 callback +14.68 ms (1/6 lower) · missed share +1.34 pp (1/6 lower)

The Activity build drained sooner in 10 of 12 pairs. Its estimated missed share was higher in 10 of 12, including all eight pairs whose two idle readings at exit were at least 55%. Callback p95 was longer in five of six upload pairs. Download p95 split three each way and its direction depended on order. This supports a completion-time benefit with a possible responsiveness cost. No scrolling improvement was established.

These local component jobs exercise the foreground SwiftUI queue and protected storage with an immediate serial fake. They cannot establish SFTP throughput, rendered frame rate or performance on a physical iPad. The [previous queue measurements](AVALANCHE_AIR_QUEUE_324.md) used a different end boundary and include separate diagnostic controls. No v1 timings enter this comparison.

## Download

Each cell shows the median [minimum to maximum]. The change in missed share uses percentage points (pp). CPU covers observed host process lifetime, including some setup and verification.

| Measure | #324 | Activity rows | Paired change | B lower |
|---|---:|---:|---:|---:|
| Admission, ms | 8.28 [7.10 to 16.86] | 7.65 [6.80 to 16.83] | -0.15 [-9.57 to 0.44] | 3/6 |
| First visible, ms | 183.34 [144.29 to 532.81] | 182.13 [151.19 to 301.60] | -1.51 [-231.21 to 23.77] | 4/6 |
| Start to drain, ms | 3,115.34 [2,312.37 to 5,658.14] | 2,297.68 [2,110.31 to 3,149.95] | -481.95 [-3,547.83 to 101.36] | 5/6 |
| After admission, ms | 3,103.16 [2,305.02 to 5,641.72] | 2,290.39 [2,093.49 to 3,141.87] | -477.02 [-3,548.23 to 100.92] | 5/6 |
| Callback median, ms | 19.59 [18.01 to 32.42] | 19.42 [18.72 to 22.28] | -0.12 [-13.70 to 2.88] | 3/6 |
| Callback p95, ms | 108.59 [83.43 to 166.88] | 126.98 [92.46 to 164.31] | 7.92 [-41.12 to 64.34] | 3/6 |
| Callback max, ms | 253.10 [143.37 to 536.64] | 189.87 [160.05 to 306.31] | -55.07 [-230.33 to 19.06] | 3/6 |
| Missed share, % | 54.08 [48.92 to 70.50] | 57.32 [54.62 to 61.24] | 1.68 [-14.15 to 11.77] | 1/6 |
| Host CPU, ms | 8,488.55 [7,031.55 to 14,285.77] | 7,103.00 [6,537.83 to 9,160.23] | -539.02 [-7,747.94 to 248.37] | 5/6 |
| Sampled peak RSS, MiB | 350.33 [348.62 to 351.27] | 349.37 [347.94 to 349.70] | -0.92 [-2.20 to 0.28] | 5/6 |

| Pair | Order | Drain Δ ms | First visible Δ ms | p95 Δ ms | Missed Δ pp | Both ended ≥55% idle |
|---|---|---:|---:|---:|---:|---|
| 1 | AB | -259.55 | -143.66 | +33.33 | +0.52 | yes |
| 2 | BA | -438.76 | -2.85 | +64.34 | +6.78 | yes |
| 3 | AB | -3,547.83 | -231.21 | -41.12 | -14.15 | no |
| 4 | BA | -525.14 | +23.77 | -17.66 | +0.91 | no |
| 5 | AB | +101.36 | +21.71 | +44.77 | +11.77 | yes |
| 6 | BA | -676.91 | -0.18 | -17.48 | +2.46 | yes |

## Upload

| Measure | #324 | Activity rows | Paired change | B lower |
|---|---:|---:|---:|---:|
| Admission, ms | 113.15 [86.58 to 125.66] | 114.79 [88.08 to 146.37] | 5.46 [-15.48 to 36.31] | 1/6 |
| First visible, ms | 278.31 [228.19 to 349.25] | 368.23 [246.42 to 433.26] | 52.96 [-28.92 to 196.29] | 2/6 |
| Start to drain, ms | 3,578.59 [2,653.23 to 3,977.32] | 3,310.82 [2,505.61 to 3,834.72] | -143.89 [-460.49 to 109.69] | 5/6 |
| After admission, ms | 3,465.44 [2,566.65 to 3,851.67] | 3,177.92 [2,417.53 to 3,701.16] | -149.04 [-496.80 to 101.94] | 5/6 |
| Callback median, ms | 19.22 [17.79 to 19.91] | 19.10 [18.13 to 20.21] | 0.28 [-1.78 to 1.55] | 2/6 |
| Callback p95, ms | 98.39 [92.03 to 110.84] | 114.76 [98.82 to 166.76] | 14.68 [-1.95 to 74.73] | 1/6 |
| Callback max, ms | 286.86 [232.70 to 359.15] | 302.04 [256.47 to 547.78] | 25.09 [-70.28 to 220.52] | 2/6 |
| Missed share, % | 53.40 [50.64 to 57.08] | 55.15 [50.99 to 61.35] | 1.34 [-1.38 to 5.90] | 1/6 |
| Host CPU, ms | 9,541.14 [7,103.58 to 10,522.52] | 9,106.39 [7,501.90 to 10,610.62] | -54.97 [-671.47 to 676.69] | 3/6 |
| Sampled peak RSS, MiB | 352.41 [351.94 to 353.81] | 349.86 [349.47 to 350.91] | -2.56 [-3.47 to -1.94] | 6/6 |

| Pair | Order | Drain Δ ms | First visible Δ ms | p95 Δ ms | Missed Δ pp | Both ended ≥55% idle |
|---|---|---:|---:|---:|---:|---|
| 1 | AB | -460.49 | +97.06 | +74.73 | +2.70 | yes |
| 2 | BA | -75.06 | -20.28 | +16.03 | +5.90 | yes |
| 3 | AB | -140.16 | +196.29 | +13.33 | +0.96 | yes |
| 4 | BA | -185.06 | -28.92 | +20.94 | -1.38 | no |
| 5 | AB | +109.69 | +193.63 | +1.35 | +1.72 | yes |
| 6 | BA | -147.62 | +8.86 | -1.95 | +0.35 | no |

## Totals and order checks

All 24 scheduled samples are included. Each ran in a distinct test host with its own result bundle. Summed measured queue time was 75.834 s. The 24 commands took 294.30 s combined, excluding waits for the host. The sink checks compared all 2,400 files and 19,660,800 bytes directly. The pooled rate divides total estimated misses by misses plus eligible gaps. Shorter jobs have fewer opportunities to accumulate counts.

| Direction | Arm | Drain s | Files | Bytes | Callbacks | Active | Visible | Scrolled | Long | Eligible | Excluded | Missed | Pooled % |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Download | A | 20.317 | 600 | 4,915,200 | 505 | 496 | 495 | 495 | 154 | 505 | 0 | 712 | 58.50 |
| Download | B | 14.971 | 600 | 4,915,200 | 375 | 367 | 366 | 366 | 125 | 375 | 0 | 518 | 58.01 |
| Upload | A | 20.723 | 600 | 4,915,200 | 569 | 561 | 561 | 561 | 177 | 569 | 0 | 667 | 53.96 |
| Upload | B | 19.824 | 600 | 4,915,200 | 528 | 520 | 517 | 517 | 158 | 528 | 0 | 662 | 55.63 |

The pooled download percentage moves in the opposite direction from the typical paired difference. A single 5.66 s A run at step 13 had 70.50% estimated misses and ended at 35.4% host idle. It receives more weight in the pooled rate. Upload first visibility also varied by order. The median change was +193.63 ms with A first and -20.28 ms with B first.

AB and BA rows split the same observations by which arm ran first. The final subset checks sensitivity to low exit idle. It is descriptive and was calculated after collection. Six pairs do not establish a stable tail effect.

| Direction and subset | Pairs | Drain Δ ms | Callback p95 Δ ms | Missed Δ pp |
|---|---:|---:|---:|---:|
| Download, A first | 3 | -259.55 | +33.33 | +0.52 |
| Download, B first | 3 | -525.14 | -17.48 | +2.46 |
| Download, Both ended ≥55% idle | 4 | -349.16 | +39.05 | +4.62 |
| Upload, A first | 3 | -140.16 | +13.33 | +1.72 |
| Upload, B first | 3 | -147.62 | +16.03 | +0.35 |
| Upload, Both ended ≥55% idle | 4 | -107.61 | +14.68 | +2.21 |

## Measurement and environment

Stock iOS 27.2 (24B8117) iPad Pro 13-inch M5 simulator, ARM64, Xcode 27.3 (27C47) and Swift 6.4.4 on an 8-core M3 Air with 16 GiB and macOS 27.3.1 (26C91). AC power, no host thermal warnings at boundaries, nominal simulator state, low power off. Exclusive two-job builds, one process at a time, both fleet slots otherwise idle at launch. Launch idle ranged from 55.1% to 75.8%. Steps ending under 55% idle were 11, 12, 13, 14, 16, 23, 24. After each low reading, a fresh quiet check preceded any further work. All scheduled jobs ran once.

- Three ABBA blocks per direction, pairing consecutive jobs within each block. Downloads ran first in blocks one and three, uploads first in block two. The CSV gives chronological step, within-direction pair and order. Each process used a new synthetic fixture.
- `elapsedMS` starts immediately before admission and ends at the 5 ms poll observing queue idle. It excludes initial listing, staging, waiting for baseline cadence, verification and teardown. `firstVisibleMS` is the first active foreground callback with more than one visible cell. Scrolling moves 16 points or wraps, counting only an actual offset change.
- `frames` counts main-loop callback intervals from the tick preceding admission through precisely the first callback after observed drain. Long gaps exceed twice the idle median plus 1 ms. The p95 uses nearest rank. V2 separately rounds each valid display timestamp gap to the nearest prior effective period and counts slots beyond the first as misses. Invalid pairs and effective period shifts above 5% of the shorter period are excluded.
- Downloaded files were compared on disk. Uploaded data were read back from the component sink. Each job checked all names, completed states and 100 × 8,192 bytes. Expected bytes in ascending file order have SHA-256 `661756ee23c39675e3a238a82100d505f4b4149eb8cdde7200de4838afe8fce2`. This digest describes the reference fixture. Each marker digest covers its exact UTF-8 JSON bytes, excluding prefix and line ending.
- Each host was sampled from macOS every 50 ms. CPU is cumulative user plus system time at the last observation. RSS and footprint are sampled maxima in MiB. These may miss peaks and include work beyond the callback window. The two load columns are one-minute host readings.

## Source and build receipts

A `9524213ae090d7efc2290dd31974f06dc1ebab5b`. B `ee327967daed6a4a409d7c1f997ceeea728f7919` including `a51447780dcd7f02fca89c6b5938a1c01daf0831` and the five new tests. For each arm, take only `Tests/DeviceAcceptance/QueueScreenTests.swift`, `scripts/device-lab.py`, `scripts/local_build.py`, `scripts/test_device_lab.py` and `docs/DEVICE_LAB.md` from `acf61c2285bf4307e69f666b5d1d1650fe19b9ac`. Local build controls supply the pinned package synchronisation. No compiled production file or existing core test differs from its respective parent.

The common five-file `git diff --binary` has SHA-256 `cd1d6c1624b481a52733435dbd1d91acc421df63dcd344f401d28b26d62049ca`. The byte-identical A-to-B source and comparison patches have SHA-256 `3457d109cc3e8c5a7ae2c39763f7015e1beea80c389ccf89c1df8e3b99534035`. The sampler source has SHA-256 `dd41f07621686d287f79d2f8cd53d37f3c128bfaa679c1ab0ea46c35b3610079`. The root and Xcode locks match `6d110644253c1fb55a0debba24c692aff2dcb1e6619eb91ba0375f32f5cb45bc`, all nine checkouts verified.

Use independent, absolute lab homes. Build once per arm with `python3 -B scripts/device-lab.py --simulator UDID build --scheme RemoteFilesCoreCI --configuration Release --jobs 2 --no-provisioning-updates --wait-lock 0`. Run `python3 -B scripts/device-lab.py --simulator UDID test --queue-screen DIRECTION` in the matching checkout and lab home. The production source delta and all three build receipts were verified before reuse. Xcode generated format-1 plans with a single Release RemoteFilesTests target inside the lab host.

| Run | Build s | Plan SHA-256 | Embedded XCTest SHA-256 |
|---|---:|---|---|
| Standalone | 312 | `76b12972a337e8aa204b40ea4faeadbab4bb10b1918e7ead75fd2bb9be56525c` | `27ac8110944ebb19f6db95ed549bfdcff218e0334c2933c928f990211276dd4b` |
| A | 365 | `76b12972a337e8aa204b40ea4faeadbab4bb10b1918e7ead75fd2bb9be56525c` | `44a00df23be19a222ba861b6211ccdaae636b844b4c05add2393c8b056911b3e` |
| B | 267 | `76b12972a337e8aa204b40ea4faeadbab4bb10b1918e7ead75fd2bb9be56525c` | `2718509c8ed224ac435328b316026e4e05d56badb6dc697067f9f0b7337a2b85` |

The original candidate `bef9531578ab4398433261eaa43a9010d4e57836` passed three of the five tests. Two failed without any skip. At line 349 in AppModelTransferTests.swift, a retry ended in the failed state. At line 399 the completed URL threw `unavailable`. Both cases selected files through AppModel, which sets a canonical root. The HostService fixture implemented only ordinary downloads, so snapshot calls reached the default `unsupportedFile`. The real component measurement uses a separate service. The initial failed xcresult summary has SHA-256 `cdc828d1bdf9b760964b6a3936598297abef7edb3caba6d92361649b0d6aa148`.

[Fixture correction ee327967](https://github.com/eyeb0l/RemoteFiles/commit/ee327967daed6a4a409d7c1f997ceeea728f7919) added seven lines to HostService, checking the canonical boundary and forwarding to the existing fake download. It changed no production code or assertions. Patch SHA-256 `14ac5ee06bd27a164de8d99693197be33d2368c8de16b4bae2b11d00e8f9bb4b`. The initial protocol, original Release build and failing result were preserved. No timed pair used the old fixture.

The corrected candidate passed all five new AppModelTransferTests in a single grouped retest, with zero failures or skips. This covered download and transfer row equality, foreground and saved-host rechecks, delayed conflict actions and window, queue and export-picker identity. The real plan was checked with seven controlled invalid claims per build. Wrong digest, absent receipt, outside location, different host, Debug path, different bundle and missing executables were all rejected without changing any product.

## Matched observations

CSV SHA-256 including final LF `1a691c5229ecf11700d12e64cec9b1021821b8f483b7a246c1ef70f12715dd95`.

```csv
step,direction,pair,order,arm,enqueueMS,elapsedMS,firstVisibleMS,idleMedianMS,medianGapMS,p95GapMS,maxGapMS,gapsOverTwiceIdle,frames,activeFrames,visibleFrames,scrollFrames,estimatedRefreshGaps,excludedRefreshGaps,estimatedMissedRefreshes,verifiedFiles,bytesPerFile,missedPct,sinkBytes,cpuMS,rssMiB,footprintMiB,observations,idleStartPct,idleEndPct,loadStart,loadEnd,thermalStart,thermalEnd,lowPower,markerSHA256
1,download,1,AB,A,9.0440,3409.5056,324.8787,17.2501,18.0098,107.2475,334.6845,23,87,85,85,85,87,0,119,100,8192,57.7670,819200,9177.5956,350.7188,40.8774,185,67.9000,57.9000,6.3716,6.1606,0,0,0,04854b5043ad8bbe2a9747a1f14f46a12a5dbfc7e66cad33a1d1a99b05742c65
2,download,1,AB,B,8.0829,3149.9535,181.2219,16.6730,19.7898,140.5759,212.6925,21,78,77,77,77,78,0,109,100,8192,58.2888,819200,9160.2345,349.5625,39.5024,166,71.7000,67.7000,5.5942,5.7427,0,0,0,7392f83f67612983020aa0e41df027c497fc1ebcffc29a31351f99312a740b70
3,download,2,BA,B,7.2915,2969.3457,204.5638,16.6650,19.0443,164.3090,196.3575,21,69,68,67,67,69,0,109,100,8192,61.2360,819200,8671.3375,349.6719,39.7993,152,69.2000,63.4000,5.5229,5.1348,0,0,0,55796698b1217c0233cd94c9a073dfdb69fa44d53e0d4e399a220f39b8364efb
4,download,2,BA,A,16.8620,3408.1088,207.4132,16.6699,20.1091,99.9733,392.5638,28,92,91,91,91,92,0,110,100,8192,54.4554,819200,9181.6831,349.9375,40.6899,191,61.4000,62.9000,5.4673,6.7378,0,0,0,381392a6cd6e920730c73ee4192f8cefc195c8906393e8430dcd1f22d2b0350f
5,upload,1,AB,A,110.0588,3620.4882,319.0546,16.6646,19.9050,92.0294,330.9417,27,100,99,99,99,100,0,117,100,8192,53.9171,819200,9437.7935,352.9375,41.1274,174,69.4000,66.6000,6.3706,6.0298,0,0,0,92f65a4b72a9be865b99ed5f411ac007af5b27cb60ebeb20fd755cbcb5cea249
6,upload,1,AB,B,146.3724,3159.9990,416.1186,16.7300,18.1261,166.7640,260.6605,23,82,80,79,79,82,0,107,100,8192,56.6138,819200,9239.7609,349.4688,39.1743,184,65.7000,70.8000,5.7070,9.4478,0,0,0,4d140724dcc327aa22958af5317f4723c212d8a6c42fa5365e994094b9847900
7,upload,2,BA,B,119.4151,3461.6341,302.1995,16.6676,18.8547,126.8785,547.7815,26,80,78,77,77,80,0,127,100,8192,61.3527,819200,8973.0234,349.8438,39.5337,162,70.9000,70.0000,9.0112,8.3271,0,0,0,6f925cee7be3ec306b3c90ab1df83d8c77679f65f2a74fc6e346904dd6299d33
8,upload,2,BA,A,116.2495,3536.6980,322.4842,16.6685,19.7282,110.8445,327.2580,31,94,92,92,92,94,0,117,100,8192,55.4502,819200,9644.4901,351.9375,42.3931,194,68.0000,69.9000,8.1406,7.8677,0,0,0,9f92bea291a884d6ad8b6d0a0bbbcdfdbcd355a5050f2bcfb4b1c3a6c72ac972
9,upload,3,AB,A,124.7651,3974.8811,236.9672,16.6637,19.1668,95.9485,246.4582,36,113,112,112,112,113,0,125,100,8192,52.5210,819200,9808.6268,352.3750,41.9243,180,58.4000,63.4000,7.6377,6.9785,0,0,0,48a132b5ab173fa3cb06725448ff267e9533795480e6a413128650c887d4550a
10,upload,3,AB,B,133.5601,3834.7174,433.2585,16.6667,19.4840,109.2756,280.9762,29,107,106,105,105,107,0,123,100,8192,53.4783,819200,10034.4074,349.8281,39.3462,202,55.1000,58.7000,6.5796,8.0645,0,0,0,dfe24a5ddeaaf890e4943bcab7929f5af0046f39be56beaa5affa1ca35af46aa
11,upload,4,BA,B,110.1735,3792.2603,320.3318,16.6661,20.2149,120.2495,323.1057,33,101,100,100,100,101,0,127,100,8192,55.7018,819200,10610.6182,349.8750,38.3306,208,62.2000,49.2000,7.6587,6.7549,0,0,0,44ab071cf7d66216cd2cfff01d3d3c4564232b4e4bb54decd9688abc1aeb86f4
12,upload,4,BA,A,125.6585,3977.3247,349.2529,16.6671,19.2682,99.3107,359.1527,36,103,102,102,102,103,0,137,100,8192,57.0833,819200,10522.5203,352.4531,40.8931,198,56.7000,52.9000,5.4785,6.1655,0,0,0,2a192d68a5d75a2ce71b0dbcc3b32006f07bb63fc8538a7507e06dd37735a3be
13,download,3,AB,A,16.4188,5658.1370,532.8119,16.7990,32.4212,166.8842,536.6390,36,100,99,99,99,100,0,239,100,8192,70.5015,819200,14285.7711,348.6250,41.6274,321,59.5000,35.4000,5.6104,7.6138,0,0,0,c8b5e480c0d1762a1f9a52b010560b4181026732403e61cf16cb3181fbfa2e46
14,download,3,AB,B,16.8262,2110.3119,301.6015,16.6547,18.7238,125.7632,306.3077,18,55,54,54,54,55,0,71,100,8192,56.3492,819200,6537.8324,347.9375,40.0649,171,55.2000,39.8000,5.0684,7.0981,0,0,0,0db49b550e6d0a8ed48864a7c1222f6a9cdc8b4ce4ac7fbbdff0c000eb4eda1d
15,download,4,BA,B,6.8033,2181.6425,183.0380,16.7934,18.9478,101.8183,183.3738,21,59,58,58,58,59,0,71,100,8192,54.6154,819200,6888.8196,349.1719,40.6431,126,70.6000,64.2000,5.4580,6.3511,0,0,0,76a528e3deed24787c91e7b4c94658617b3b19e0f45e94e178db1319da07becf
16,download,4,BA,A,7.0993,2706.7866,159.2631,16.8216,19.7877,119.4749,171.5155,23,75,73,73,73,75,0,87,100,8192,53.7037,819200,7456.5070,351.2656,40.8149,128,59.6000,48.0000,6.0024,5.7739,0,0,0,b47a667a0331c8b5aa37bffb08bac5f88721b7aa072e4cbf8701f5ed7bd0088e
17,download,5,AB,A,7.3414,2312.3658,144.2913,16.8802,19.4005,83.4276,152.5292,21,71,69,69,69,71,0,68,100,8192,48.9209,819200,7031.5525,351.1406,41.5337,148,63.6000,64.0000,2.9873,3.8984,0,0,0,b253919eaa72b1e51c8d9ba8c4f84c19121036ad71451debf32581a64fa6c953
18,download,5,AB,B,7.7808,2413.7210,166.0019,16.6628,22.2821,128.1988,171.5917,22,57,55,55,55,57,0,88,100,8192,60.6897,819200,7279.9226,348.9375,39.8774,126,68.8000,61.8000,3.8262,3.7783,0,0,0,6f21b98f6d0cf22973e225bf340e5d0c6c57c631249868539cf5ec4276e22a2d
19,download,6,BA,B,7.5145,2145.6659,151.1945,17.0755,19.8717,92.4565,160.0500,22,57,55,55,55,57,0,70,100,8192,55.1181,819200,6926.0702,349.7031,39.4556,122,57.2000,58.8000,3.8057,4.2095,0,0,0,c87259dfea76b2486b5f357694b3b590db75a864928a444fc58368c77090e15f
20,download,6,BA,A,7.5139,2822.5780,151.3740,16.6646,19.2633,109.9394,143.3669,23,80,79,78,78,80,0,89,100,8192,52.6627,819200,7799.5023,349.4219,39.8306,133,66.2000,60.6000,4.0322,4.0269,0,0,0,a7059065c5abba915d7f7cfa522dc813ffa765ec1a13b4bbc9e725dcb9ec58ba
21,upload,5,AB,A,89.6378,2959.9027,228.1867,16.6745,18.4965,97.4666,232.7026,26,82,81,81,81,82,0,92,100,8192,52.8736,819200,7882.9534,353.8125,40.9556,135,65.3000,63.0000,3.9443,4.6411,0,0,0,f3e88e4c26997aade3cefbd0575e5acc46c89bbb2953a41f5935534369d06899
22,upload,5,AB,B,97.3873,3069.5880,421.8209,17.0513,18.7460,98.8189,432.9041,27,84,83,83,83,84,0,101,100,8192,54.5946,819200,7501.9049,350.9062,39.3149,167,64.2000,64.6000,5.1855,5.4512,0,0,0,80389e3b291ab86c40497c452b096c1aefdedcac0e0bca342d0be06219b32ed5
23,upload,6,BA,B,88.0762,2505.6095,246.4205,17.0044,19.3467,102.6891,256.4717,20,74,73,73,73,74,0,77,100,8192,50.9934,819200,7780.2717,350.0156,39.1743,146,61.6000,48.8000,5.2549,6.6006,0,0,0,e673cc584eed0a694c1fd1e29414a7cc903a40f732ccf8e6e731702184524ff2
24,upload,6,BA,A,86.5839,2653.2325,237.5605,17.0890,17.7917,104.6396,240.8071,21,77,75,75,75,77,0,79,100,8192,50.6410,819200,7103.5843,351.9531,41.3618,126,75.8000,49.0000,3.5649,4.4868,0,0,0,db3bc83b4a664855f11cfcca453687d8b210090a27d23020d07e744b3388794e
```

## Standalone v2 validation at acf61c22

The deterministic callback-delay and drain-boundary test passed. One real download and one real upload each verified 100 files. These two samples provided a functional check only and do not enter the six pairs. The deterministic invocation and standalone upload finished with low host idle, followed by fresh quiet checks.

CSV SHA-256 including final LF `6416ec2af0ba13b41163e910bb92fefbea254efabfc1027dcf83db85c74db7b5`.

```csv
step,direction,pair,order,arm,enqueueMS,elapsedMS,firstVisibleMS,idleMedianMS,medianGapMS,p95GapMS,maxGapMS,gapsOverTwiceIdle,frames,activeFrames,visibleFrames,scrollFrames,estimatedRefreshGaps,excludedRefreshGaps,estimatedMissedRefreshes,verifiedFiles,bytesPerFile,missedPct,sinkBytes,cpuMS,rssMiB,footprintMiB,observations,idleStartPct,idleEndPct,loadStart,loadEnd,thermalStart,thermalEnd,lowPower,markerSHA256
1,download,0,solo,D,106.9703,4256.8285,484.1939,16.8847,23.0207,199.7165,490.6928,28,87,86,86,86,87,0,168,100,8192,65.8824,819200,10134.7055,352.5312,41.7681,216,72.4000,65.9000,11.1255,10.0737,0,0,0,96f028c67bfaf68484f0fe230a19a7ad8214b4e09ff1fdae8fc72efd91a7309a
2,upload,0,solo,D,143.4181,3413.4699,387.2969,16.6718,18.8218,99.1286,397.5982,26,96,94,94,94,96,0,109,100,8192,53.1707,819200,9061.4199,351.2812,40.1118,180,56.2000,34.7000,9.5869,12.5317,0,0,0,635adf1612560111263f59d0f567dcd82d97e6a857a9d6975a9e6e6d6b24e3e4
```
