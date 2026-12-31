# Does a separate Activity footer improve the queue screen?

The separate footer did not consistently improve callback timing. Compared with rows alone, download p95 split evenly and the estimated missed-refresh share rose in four of six groups. Upload p95 was 5.77 ms lower at the paired median with rows first and 14.57 ms higher with the footer first. The small upload missed-share improvement also changed sign with order.

Downloads drained earlier with the footer in five of six groups. The observed upload drain difference shrank to 3.19 ms in the four pairs with both exit readings at or above 55% idle. The combined rows and footer build drained sooner than #324 in all 12 groups, although its median paired missed share rose in both directions. This supports faster queue completion on this simulator. These measurements cannot establish smoother scrolling.

**Download** · p95 ms -0.65 (3/6) · missed pp +0.88 (2/6) · drain ms -185.64 (5/6)

**Upload** · p95 ms +12.26 (2/6) · missed pp -0.46 (4/6) · drain ms -48.98 (4/6)

These are paired changes for the footer alone. Negative values mean a lower result with the footer. Brackets in the change tables give the count of lower results over all matched groups. Missed-share changes use percentage points (pp).

## Study design

On 31 December 2026, each group ran R (#324), A (Activity row equality) and B (the same rows with the separate footer) in independent test processes. B minus A isolates the footer change. The new #324 observations let us compare the whole candidate with a contemporary reference. Neither the [previous series](AVALANCHE_AIR_ACTIVITY_V2.md) nor the original v1 timings entered the calculations.

| Direction | Change | p95 gap, ms | Missed, pp | Drain, ms | First visible, ms | CPU, ms | Peak RSS, MiB |
|---|---|---:|---:|---:|---:|---:|---:|
| Download | B-A | -0.65 (3/6) | +0.88 (2/6) | -185.64 (5/6) | -34.55 (5/6) | -108.86 (3/6) | +0.74 (3/6) |
| Download | B-R | -0.18 (3/6) | +1.37 (1/6) | -522.62 (6/6) | -0.68 (3/6) | -531.66 (4/6) | -1.68 (6/6) |
| Download | A-R | +4.94 (1/6) | +1.32 (1/6) | -348.75 (5/6) | -1.29 (3/6) | -387.56 (4/6) | -2.48 (6/6) |
| Upload | B-A | +12.26 (2/6) | -0.46 (4/6) | -48.98 (4/6) | -13.69 (4/6) | -62.22 (4/6) | +0.71 (1/6) |
| Upload | B-R | -2.85 (4/6) | +1.00 (3/6) | -355.24 (6/6) | -13.42 (4/6) | -396.63 (6/6) | -2.37 (6/6) |
| Upload | A-R | -10.76 (4/6) | +1.06 (0/6) | -313.58 (5/6) | +6.21 (2/6) | -365.62 (4/6) | -3.04 (6/6) |

The first four download groups ran RAB, BAR, ABR and RBA. Uploads ran ABR, RBA, RAB and BAR. Each group put A and B next to each other. The schedule balanced which comparator ran first and which end of the group contained R. The predefined rule was to add two groups in each direction if either callback p95 or estimated missed share fell in at least three of four B versus A pairs in either direction. The trigger was met for upload missed share. Both directions were extended to six groups. The extension was conditional, so interpret these results as exploratory.

| Direction | Subset | Pairs | p95 gap Δ ms | Missed Δ pp | Drain Δ ms |
|---|---|---:|---:|---:|---:|
| Download | Initial four | 4 | +8.85 (1/4) | +1.35 (0/4) | -229.57 (3/4) |
| Download | Rows first | 3 | +2.49 (1/3) | +1.74 (1/3) | -62.72 (2/3) |
| Download | Footer first | 3 | -13.61 (2/3) | +0.80 (1/3) | -211.68 (3/3) |
| Download | Both ended ≥55% idle | 6 | -0.65 (3/6) | +0.88 (2/6) | -185.64 (5/6) |
| Upload | Initial four | 4 | +12.26 (1/4) | -0.46 (3/4) | -3.19 (2/4) |
| Upload | Rows first | 3 | -5.77 (2/3) | -0.65 (3/3) | -27.68 (2/3) |
| Upload | Footer first | 3 | +14.57 (0/3) | +0.84 (1/3) | -70.27 (2/3) |
| Upload | Both ended ≥55% idle | 4 | +2.09 (2/4) | -0.64 (3/4) | -3.19 (2/4) |

The final subset uses the two A and B idle readings at exit, regardless of R. No observation was discarded from the primary comparison. Small samples and changes in simulator scheduling limit confidence in the direction of tail effects.

## Download

Per-arm cells show median [minimum to maximum]. Individual changes compare B with A in the same group.

| Endpoint | R · #324 | A · rows | B · rows and footer |
|---|---:|---:|---:|
| Queue admission, ms | 8.50 [7.40 to 18.41] | 8.18 [7.67 to 10.67] | 8.53 [7.52 to 9.17] |
| First visible, ms | 188.51 [162.09 to 345.46] | 214.40 [171.75 to 232.42] | 180.77 [123.25 to 202.81] |
| Start to drain, ms | 3,337.09 [3,024.58 to 3,688.91] | 2,885.08 [2,568.98 to 3,496.51] | 2,758.73 [2,684.02 to 2,914.08] |
| After admission, ms | 3,328.94 [3,015.86 to 3,679.51] | 2,877.17 [2,561.30 to 3,485.84] | 2,750.71 [2,675.06 to 2,905.99] |
| Median gap, ms | 20.12 [18.97 to 26.73] | 19.05 [18.11 to 19.65] | 19.03 [18.68 to 19.29] |
| p95 gap, ms | 130.76 [70.89 to 139.59] | 132.38 [118.69 to 148.38] | 130.78 [124.61 to 158.90] |
| Maximum gap, ms | 198.82 [171.53 to 317.52] | 218.01 [174.95 to 287.60] | 187.71 [157.99 to 240.35] |
| Missed share, % | 55.75 [53.80 to 59.73] | 57.99 [54.24 to 60.34] | 57.94 [54.71 to 60.49] |
| Host CPU, ms | 8,899.58 [7,299.24 to 9,798.69] | 8,614.66 [8,261.61 to 9,612.04] | 8,619.40 [8,249.16 to 9,228.63] |
| Peak RSS, MiB | 351.12 [350.50 to 351.97] | 348.46 [347.64 to 349.70] | 349.58 [348.25 to 350.16] |

| Group | Order | p95 gap Δ ms | Missed Δ pp | Drain Δ ms | First visible Δ ms | Both ended ≥55% idle |
|---:|---|---:|---:|---:|---:|---|
| 1 | RAB | +15.21 | +2.55 | -247.46 | -51.65 | yes |
| 2 | BAR | +27.33 | +0.80 | -582.43 | -24.99 | yes |
| 3 | ABR | +2.49 | +1.74 | +329.52 | -88.55 | yes |
| 4 | RBA | -20.71 | +0.96 | -211.68 | +31.06 | yes |
| 5 | RAB | -3.78 | -1.43 | -62.72 | -44.11 | yes |
| 6 | BAR | -13.61 | -3.72 | -159.61 | -2.39 | yes |

## Upload

| Endpoint | R · #324 | A · rows | B · rows and footer |
|---|---:|---:|---:|
| Queue admission, ms | 107.34 [103.09 to 113.51] | 110.40 [100.64 to 126.82] | 107.38 [104.13 to 127.49] |
| First visible, ms | 288.80 [272.43 to 309.27] | 293.11 [275.20 to 313.85] | 280.77 [258.30 to 365.71] |
| Start to drain, ms | 3,506.28 [3,356.86 to 3,976.37] | 3,268.91 [3,006.32 to 3,475.18] | 3,084.43 [3,030.08 to 3,337.00] |
| After admission, ms | 3,400.81 [3,249.30 to 3,862.86] | 3,158.51 [2,879.49 to 3,352.23] | 2,980.22 [2,902.59 to 3,228.85] |
| Median gap, ms | 18.93 [17.98 to 20.05] | 18.64 [17.67 to 22.73] | 18.68 [18.17 to 18.89] |
| p95 gap, ms | 121.77 [96.38 to 125.70] | 109.39 [95.11 to 123.75] | 118.85 [94.53 to 130.71] |
| Maximum gap, ms | 237.25 [156.30 to 305.19] | 286.13 [189.84 to 321.64] | 248.63 [164.96 to 290.99] |
| Missed share, % | 53.69 [49.58 to 56.36] | 55.26 [53.30 to 57.42] | 54.62 [52.60 to 56.28] |
| Host CPU, ms | 9,115.50 [8,900.44 to 9,475.56] | 8,661.91 [8,341.72 to 9,446.72] | 8,604.34 [8,579.82 to 8,923.06] |
| Peak RSS, MiB | 352.85 [352.38 to 354.36] | 349.71 [349.06 to 350.53] | 350.58 [348.36 to 351.39] |

| Group | Order | p95 gap Δ ms | Missed Δ pp | Drain Δ ms | First visible Δ ms | Both ended ≥55% idle |
|---:|---|---:|---:|---:|---:|---|
| 1 | ABR | +30.51 | -0.65 | +59.67 | -47.66 | yes |
| 2 | RBA | +9.95 | +2.20 | +21.30 | +85.45 | yes |
| 3 | RAB | -14.49 | -0.62 | -27.68 | -8.56 | yes |
| 4 | BAR | +14.57 | -0.30 | -70.27 | -18.82 | no |
| 5 | ABR | -5.77 | -4.81 | -322.92 | -38.16 | yes |
| 6 | RBA | +18.48 | +0.84 | -360.68 | +10.65 | no |

## Display and sink totals

| Direction | Arm | Time s | Files | Bytes | Intervals | Active | Visible | Scrolled | Long | Eligible | Excluded | Missed | Pooled % |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Download | R | 19.886 | 600 | 4,915,200 | 520 | 512 | 509 | 509 | 171 | 520 | 0 | 675 | 56.49 |
| Download | A | 17.650 | 600 | 4,915,200 | 449 | 441 | 440 | 440 | 146 | 449 | 0 | 613 | 57.72 |
| Download | B | 16.716 | 600 | 4,915,200 | 426 | 420 | 418 | 418 | 138 | 426 | 0 | 585 | 57.86 |
| Upload | R | 21.387 | 600 | 4,915,200 | 596 | 589 | 586 | 586 | 176 | 596 | 0 | 687 | 53.55 |
| Upload | A | 19.441 | 600 | 4,915,200 | 523 | 513 | 512 | 512 | 166 | 523 | 0 | 646 | 55.26 |
| Upload | B | 18.741 | 600 | 4,915,200 | 511 | 500 | 497 | 497 | 171 | 511 | 0 | 616 | 54.66 |

All 36 jobs passed and compared 3,600 files totalling 29,491,200 bytes directly. Each job verified every file name, completed state and 8,192-byte payload. Downloads read the protected local file, uploads read the component sink. The expected concatenated payload in ascending filename order has SHA-256 `661756ee23c39675e3a238a82100d505f4b4149eb8cdde7200de4838afe8fce2`. The sampler reports direct equality, with no exported device files.

Measured wall time totals 113.821 s across jobs. Command time totals 399.95 s, excluding host waits. The component uses the real queue and foreground SwiftUI views with an immediate serial fake service. The results do not measure SFTP throughput, presented pixels or performance on a physical device.

## Boundaries and resources

- Version 2 starts timing before admission and stops when the 5 ms poll sees drain. Listing, staging, idle cadence acquisition and verification lie outside that interval. First visible means more than one visible cell during active foreground work. Scrolled counts actual 16-point advances or wraps.
- Main-loop callback intervals include the tick before admission through the first callback after drain. P95 is nearest rank. Long intervals exceed twice the idle median plus 1 ms. Estimated misses use the rounded display timestamp gap in units of the prior effective refresh period, minus one. Invalid pairs and cadence changes above 5% of the shorter period are excluded. The pooled rate uses total misses divided by eligible intervals plus misses, weighting longer jobs more heavily than the typical matched change.
- Stock 13-inch M5 iPad Pro simulator, iOS 27.2 (24B8117), ARM64. The Air has an 8-core M3 with 16 GiB, macOS 27.3.1 (26C91), Xcode 27.3 (27C47), Swift 6.4.4. AC power, no thermal warnings at boundaries, simulated thermal state nominal and low power off. CPU uses cumulative user and system time through the last host-process reading. RSS and footprint are sampled maxima in MiB at about 50 ms intervals. They include parts of launch and verification and may miss peaks.
- Exclusive build and benchmark leases, with no concurrent builds and 55% minimum launch idle. Launch idle ranged from 57.1% to 78.2%. One-minute load ranged from 3.96 to 9.47. Steps ending under 55% idle were 16, 35. Low readings prompted a pause and a fresh host check.

## Reproduction and receipts

| Arm | Production commit | Release XCTest SHA-256 |
|---|---|---|
| R | `9524213ae090d7efc2290dd31974f06dc1ebab5b` | `44a00df23be19a222ba861b6211ccdaae636b844b4c05add2393c8b056911b3e` |
| A | `ee327967daed6a4a409d7c1f997ceeea728f7919` | `2718509c8ed224ac435328b316026e4e05d56badb6dc697067f9f0b7337a2b85` |
| B | `760e126af39d80b6fd172a537f5f0e3d8e853d53` | `ed8041b2a34e9b89219b815847a79405c971ec272221abac2611c66df0e0ee6b` |

The R and A executables were reused unchanged. B adds `75ef66b4` and `5aa80d87` to the corrected rows. The A-to-B patch touches only DownloadsView.swift, TransferViews.swift and one test. The focused `testActivityFooterObservesBackgroundStatusOnlyInItsOwnBody` passed on B. It checks that the footer notices starts and finishes, ignores intermediate progress for this fixture and leaves the parent unsubscribed. The test does not count production view evaluations.

Apply the identical five files from `acf61c2285bf4307e69f666b5d1d1650fe19b9ac` to each production commit as in the [v2 build instructions](AVALANCHE_AIR_ACTIVITY_V2.md#source-and-build-receipts). Use one independent absolute lab home per revision, Release RemoteFilesCoreCI with testability and two jobs. Only `--simulator UDID test --queue-screen download` or `upload` was used for timings. No stale receipts. The common overlay has SHA-256 `cd1d6c1624b481a52733435dbd1d91acc421df63dcd344f401d28b26d62049ca`. Source and instrumented `git diff --binary` matched for each contrast.

- B minus A SHA-256 `1b2ca8e86016e9f4d1481ff469928bfd44e72f585d6e53b073e7b86db27bca9a`
- B minus R SHA-256 `596ef5abe901b307d1212417e4c78c947b3429b329362bb8fb9c844c16177fdc`
- A minus R SHA-256 `3457d109cc3e8c5a7ae2c39763f7015e1beea80c389ccf89c1df8e3b99534035`
- All nine package revisions verified, lock SHA-256 `6d110644253c1fb55a0debba24c692aff2dcb1e6619eb91ba0375f32f5cb45bc`
- Common Xcode Release plan SHA-256 `76b12972a337e8aa204b40ea4faeadbab4bb10b1918e7ead75fd2bb9be56525c`
- Shared v2 sampler SHA-256 `dd41f07621686d287f79d2f8cd53d37f3c128bfaa679c1ab0ea46c35b3610079`

## Paired observations

Order is chronological within each three-job group. The pair column is the group number within direction. Each marker digest covers the exact UTF-8 JSON without prefix or line ending. The CSV below has SHA-256 `1f51ced4663b5edf4289f124aae6a7a86d19fba821abea068c95fbd6b9784e41` including the final LF.

```csv
step,direction,pair,order,arm,enqueueMS,elapsedMS,firstVisibleMS,idleMedianMS,medianGapMS,p95GapMS,maxGapMS,gapsOverTwiceIdle,frames,activeFrames,visibleFrames,scrollFrames,estimatedRefreshGaps,excludedRefreshGaps,estimatedMissedRefreshes,verifiedFiles,bytesPerFile,missedPct,sinkBytes,cpuMS,rssMiB,footprintMiB,observations,idleStartPct,idleEndPct,loadStart,loadEnd,thermalStart,thermalEnd,lowPower,markerSHA256
1,download,1,RAB,R,18.4096,3041.8702,345.4585,16.6755,20.2469,70.8888,317.5155,25,85,84,83,83,85,0,99,100,8192,53.8043,819200,7299.2401,351.3906,40.4868,159,71.7000,75.7000,9.4697,9.4512,0,0,0,bc78a9d222b880b264a0f55f58a32d0847341d7dd0dfe2e41fecf07f0ecc825f
2,download,1,RAB,A,8.2353,2948.9485,232.4220,16.6678,19.2900,118.6871,216.5086,29,81,80,79,79,81,0,96,100,8192,54.2373,819200,8778.9188,348.3906,39.6431,150,72.2000,61.2000,8.9346,8.8818,0,0,0,8d314a7c4fec3173026c861200622c8b9c5bb52a27537d1a572ee1212b042821
3,download,1,RAB,B,8.5440,2701.4871,180.7750,17.0367,18.6837,133.8952,191.6558,19,70,69,69,69,70,0,92,100,8192,56.7901,819200,8812.5348,348.2500,39.3618,153,78.2000,71.4000,8.3306,7.7441,0,0,0,028f4f5f32aebdd0b6e13fcdcefa2c83a7e3bedd52f3e8cf650cb9a67c03b8b9
4,download,2,BAR,B,8.0948,2914.0825,192.0292,16.6701,19.0824,158.8973,177.0053,23,72,71,70,70,72,0,104,100,8192,59.0909,819200,9228.6321,350.1094,39.2681,156,74.6000,68.2000,8.1646,7.7148,0,0,0,a4abc1242bb58237388a222c84eddb6555c9e4ead2fad4524be66cbfc27061ef
5,download,2,BAR,A,10.6727,3496.5130,217.0180,16.6738,19.6537,131.5646,287.5996,29,88,86,86,86,88,0,123,100,8192,58.2938,819200,9612.0427,348.2656,39.6431,162,76.7000,72.8000,7.2568,7.1133,0,0,0,04c7aea8cee76428fb230b847386b3b085dce15f6dffba0e75374c2ea267b237
6,download,2,BAR,R,8.2740,3261.4602,177.2043,16.6672,20.3165,130.6395,232.4007,31,87,85,84,84,87,0,111,100,8192,56.0606,819200,8632.2760,350.5000,40.4868,149,73.3000,69.5000,6.7837,7.1367,0,0,0,6fec0592b5e8fab3303b3bda071429ca53e23a2cd195d1e39e1874908e64deb4
7,upload,1,ABR,A,126.8245,3006.3151,305.9609,16.7060,17.6660,97.2112,310.0343,26,81,79,79,79,81,0,100,100,8192,55.2486,819200,8645.5605,349.9844,39.3306,154,69.9000,66.3000,7.0454,6.3457,0,0,0,c1d647bc99f265e37919624b436ea140c223a2c767ba49cf229eac4b73331073
8,upload,1,ABR,B,104.1349,3065.9892,258.2989,16.6668,18.7900,127.7205,187.2971,29,84,82,81,81,84,0,101,100,8192,54.5946,819200,8579.8171,350.7031,38.7681,148,67.2000,75.4000,5.9175,5.3950,0,0,0,e46e211b8dbffa09fa91d260a273c8ccd43bf601052f9a4193eec80cf27794a2
9,upload,1,ABR,R,104.9477,3389.5706,290.9560,17.0937,17.9846,113.9938,291.9645,28,91,90,90,90,91,0,111,100,8192,54.9505,819200,8900.4434,352.3750,40.3149,152,73.3000,59.3000,5.9238,5.4902,0,0,0,21977b932f2aff5bda39c6dfe7e37ab0154e2ab8a6132a87b6e37353237758e2
10,upload,2,RBA,R,103.0917,3473.3985,272.4298,16.6658,19.0025,125.7039,156.3012,28,98,96,95,95,98,0,108,100,8192,52.4272,819200,9017.0482,352.8281,41.2837,157,73.9000,66.2000,5.3706,5.1724,0,0,0,5255fbe7022a77f6ddee3883b60402c700e7ac6a9243a89478c952888ef56367
11,upload,2,RBA,B,127.4896,3030.0802,365.7084,16.6695,18.5809,119.7169,223.2118,25,81,80,79,79,81,0,101,100,8192,55.4945,819200,8837.4727,348.3594,38.6118,159,74.4000,74.9000,4.9180,4.9912,0,0,0,577366c76a3248a1e07e1b13eb81a62d60e2df664118d752368c10859c2dbe73
12,upload,2,RBA,A,104.3770,3008.7783,280.2585,16.8521,18.6466,109.7630,286.3544,28,85,84,84,84,85,0,97,100,8192,53.2967,819200,8540.6815,349.1406,38.2993,146,75.5000,76.3000,4.9917,4.6299,0,0,0,bf2526f1fca12dd63b66d349a15ad41a8d113a4925456da7cea0b59a5d32fadc
13,upload,3,RAB,R,113.5093,3976.3721,294.4020,17.0571,18.8660,96.3795,305.1884,28,121,120,120,120,121,0,119,100,8192,49.5833,819200,9475.5634,353.4531,40.6431,165,77.5000,59.4000,4.4189,5.1611,0,0,0,d939d4a41a001b769266e09bc3d158d12665419c511534c45321cae6bda6be24
14,upload,3,RAB,A,111.9255,3130.5478,276.9166,16.9665,18.2968,109.0171,285.9087,24,85,83,83,83,85,0,105,100,8192,55.2632,819200,8678.2543,349.0625,39.0024,151,58.7000,72.6000,4.9019,5.1567,0,0,0,d800f03adc7f40fea1b4baf3eb39af49366e854b078d813b53cffac517556969
15,upload,3,RAB,B,104.2777,3102.8650,268.3555,17.0819,18.8850,94.5321,274.0472,30,83,81,81,81,83,0,100,100,8192,54.6448,819200,8619.5658,350.4531,38.4399,152,72.1000,67.4000,5.0522,5.2969,0,0,0,879180dcf42e523811edda4794fd02cdf4ed7f9ff7ea3575d3dfbbf298f44445
16,upload,4,BAR,B,108.1551,3337.0004,288.2884,17.0557,18.7746,130.7108,290.9898,32,87,85,85,85,87,0,112,100,8192,56.2814,819200,8923.0550,351.3906,39.6587,153,72.8000,49.7000,5.1128,6.6519,0,0,0,93e7c1df53ccd0ff3b9da76bd894e2bd2209e620703e760a8d403b909010bfb6
17,upload,4,BAR,A,108.8791,3407.2680,307.1038,16.7488,18.6242,116.1365,189.8417,29,89,87,86,86,89,0,116,100,8192,56.5854,819200,8341.7160,350.5312,39.6118,145,75.2000,71.2000,4.9111,5.9951,0,0,0,8a92f7b5ca0797ba88c94c0a67793dab986ae5895712bc244ed8e7811b97d78d
18,upload,4,BAR,R,107.1171,3651.1810,280.1282,16.9040,20.0497,121.7058,287.6047,31,96,95,95,95,96,0,124,100,8192,56.3636,819200,9171.3507,352.8750,41.9399,159,73.4000,65.4000,5.7549,5.1772,0,0,0,5d89568d04cf1790ce0f28eb23ab4a5ac7737375a7c570c4a3ab3e234d1ba716
19,download,3,ABR,A,7.6737,2568.9781,211.7918,16.8194,18.1103,133.1913,219.5145,19,66,65,65,65,66,0,90,100,8192,57.6923,819200,8261.6081,348.5312,38.4243,145,73.1000,69.5000,5.0825,4.9956,0,0,0,42e4c6a72f1531a0e932fe4070e32f0e43493bb613eaf795b7536e10cfc09122
20,download,3,ABR,B,9.1663,2898.4968,123.2457,17.3640,18.9718,135.6805,240.3487,27,71,70,70,70,71,0,104,100,8192,59.4286,819200,8855.3003,350.1562,40.2993,152,61.3000,77.7000,5.1558,5.0708,0,0,0,c0343491cf1cbfc598ed4f7c5442f2c0c1dd4eebde8a7c5a3b62e694bc41704f
21,download,3,ABR,R,9.3983,3688.9108,202.8183,16.8026,18.9690,130.8093,205.8423,31,89,88,88,88,89,0,132,100,8192,59.7285,819200,9798.6925,351.2344,40.9712,165,70.9000,76.3000,5.0649,5.5093,0,0,0,d9912533993f18b1fc31ee9bf7eddfdc1d9b61f32df1c648a14231ce8f8f3ebf
22,download,4,RBA,R,7.4030,3456.8595,190.2352,16.5940,26.7319,132.8862,190.3942,31,85,83,83,83,85,0,122,100,8192,58.9372,819200,8978.6877,351.9688,41.2993,154,77.7000,68.4000,5.3081,5.2388,0,0,0,df6c6d5467df05507ec3522296fa680a54ef9d8ce00543dc553600a962058a85
23,download,4,RBA,B,8.9660,2684.0230,202.8103,16.8110,19.2391,127.6613,214.9969,23,64,63,63,63,64,0,98,100,8192,60.4938,819200,8309.5645,349.5625,39.8149,142,68.9000,74.9000,4.9790,5.2026,0,0,0,e13d599bcd43843f23c34d66d88ec0921606423e549f10194d1caf81d0aa9e2c
24,download,4,RBA,A,7.7105,2895.7005,171.7507,16.6629,19.1710,148.3759,174.9515,22,70,69,69,69,70,0,103,100,8192,59.5376,819200,8560.8942,349.7031,39.3306,147,68.7000,69.7000,4.9458,6.6992,0,0,0,885be19a41d947843e6019a3e97cc168de496f77ee6792df3eba734c4076bcc1
25,download,5,RAB,R,8.7184,3024.5768,162.0938,16.6718,19.9964,139.5923,171.5324,25,84,83,82,82,84,0,99,100,8192,54.0984,819200,8820.4742,350.6875,41.2368,155,77.8000,68.2000,5.7314,5.5386,0,0,0,264f741f65ba0ba6a9c31a664d3068dfef71c3ae36dbc27fb1f1e185a5c3afa3
26,download,5,RAB,A,8.2813,2865.3291,224.8649,16.8335,18.8312,131.0104,228.9642,24,75,73,73,73,75,0,96,100,8192,56.1404,819200,8288.8061,347.6406,38.7993,143,63.5000,74.1000,5.4150,5.5171,0,0,0,fc258176be564d70264b8cd2458d01593efd936743c4b69f540e36655c653338
27,download,5,RAB,B,8.5238,2802.6069,180.7574,16.9680,18.7115,127.2271,183.7557,22,77,76,76,76,77,0,93,100,8192,54.7059,819200,8426.2746,349.5938,40.1118,147,69.7000,72.6000,5.1299,5.3237,0,0,0,42ce36b1de0d27f00257902184a06535dc92acb0abfb83aacfb28b7855e106a4
28,download,6,BAR,B,7.5242,2714.8547,172.8426,16.6636,19.2904,124.6139,157.9873,24,72,71,70,70,72,0,94,100,8192,56.6265,819200,8249.1566,348.7500,39.0337,140,71.3000,62.5000,4.9771,4.7524,0,0,0,eca212a7a2c385905a58604476a22bd1b7d477962e21a607e6b98f3e7c5d2934
29,download,6,BAR,A,8.1211,2874.4664,175.2300,17.0149,18.9335,138.2233,183.1665,23,69,68,68,68,69,0,105,100,8192,60.3448,819200,8668.4332,349.4688,39.7524,149,68.3000,69.3000,4.6118,4.6104,0,0,0,416b1d6d3076e7d8c830fda586a94f6a43c7afb9b8de386006db54bd9b0db3ff
30,download,6,BAR,R,8.0235,3412.7148,186.7825,17.1098,19.9663,130.7168,191.8028,28,90,89,89,89,90,0,112,100,8192,55.4455,819200,9025.7682,351.0156,41.5181,157,68.2000,66.3000,4.2886,4.0161,0,0,0,369a9a420c551986cc3b5b0d313d81f1b1f76a32b6f698a3e4560030a21080d0
31,upload,5,ABR,A,122.9480,3475.1794,313.8546,16.8055,22.7259,123.7490,321.6435,29,89,88,88,88,89,0,120,100,8192,57.4163,819200,9412.3747,350.5312,39.2993,161,60.6000,64.3000,4.5752,4.2129,0,0,0,2dbba489c7f694586f828262a3be68f6d0237a8a83d267e30848a463db81c4fc
32,upload,5,ABR,B,106.5976,3152.2626,275.6963,17.0683,18.1715,117.9814,286.9548,26,91,89,89,89,91,0,101,100,8192,52.6042,819200,8589.1185,350.8594,39.4712,150,73.8000,71.2000,3.9556,4.4712,0,0,0,5133ff4e359c844efc02fe03ec2362fa05084e8d1655ecec4955764da8a57e49
33,upload,5,ABR,R,107.8481,3539.1606,309.2657,16.6695,19.1476,121.8368,186.8996,31,93,92,91,91,93,0,119,100,8192,56.1321,819200,9249.6288,352.5938,40.6587,159,65.7000,67.8000,4.5933,6.2085,0,0,0,7d53de0a88670e87de2fb9e337f7ab36fb695d43913baeb62959500fa99d69c3
34,upload,6,RBA,R,107.5581,3356.8577,286.6412,16.6678,18.7856,122.0772,170.9826,30,97,96,95,95,97,0,106,100,8192,52.2167,819200,9059.6500,354.3594,40.9868,160,71.9000,71.4000,6.5698,6.0269,0,0,0,c667b76cef754e74aabcf3a506216fae02ebca06b40cd1d2ae2a2add10fa1bce
35,upload,6,RBA,B,113.7437,3052.6380,285.8529,16.6720,18.3247,113.5907,164.9634,29,85,83,82,82,85,0,101,100,8192,54.3011,819200,8587.0160,350.1406,38.4556,150,76.3000,51.5000,5.7842,6.5474,0,0,0,1ac6259128b6b12365a452e9aa00474b952139387ebfdec3430186374b2da96b
36,upload,6,RBA,A,100.6352,3413.3150,275.1980,16.7287,19.9251,95.1100,275.7136,30,94,92,92,92,94,0,108,100,8192,53.4653,819200,9446.7155,349.4375,38.1587,182,57.1000,59.5000,6.9551,7.8330,0,0,0,06ac5cb9f4093c26cf08281782f4fba0fcf58253e77593bf1f83370cc55bdc1f
```
