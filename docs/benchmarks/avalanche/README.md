# Operation Avalanche measurements

These tests use Release builds, disposable synthetic data, a loopback OpenSSH server and a relay on an M2 Mac mini with 8 GiB of RAM. The host ran macOS 27.3.1, Xcode 27.3, Swift 6.4.4 and OpenSSH 10.6p1. The [harness guide](../../AVALANCHE.md) describes the workloads, dependency pins and reproduction steps.

Each time is a median with the minimum and maximum in parentheses. **n is the number of independent processes per arm**. Savings compare medians. CPU is client process time, which can exceed elapsed time. Footprint is the process peak including setup. Runs rotate the order of arms within each case. Compare rows within the same experiment only. A positive number in the savings column means a reduction. Several of these experiments precede subsequent correctness changes.

Elapsed time starts before the selected operation's preparation. It ends when the worker and its required saves have drained. The verifier separately checks saved state and compares the entire destination manifest, including names, directories and file SHA-256s. Verified time includes those checks. In a cold run the timed operation opens its own connection. In a warm run setup already established that connection. The two have separate results throughout.

## Saved queues after the recovery and pacing changes

[All 80 verified samples](ordinary-17.csv) cover 6,720 files, 70,064 numbered requests and four alternating pairs per workload (AB, BA, AB, BA). Each sample had a new process, new destination and an uncapped relay with no jitter, browsing or artificial loss. The same isolated server accepted both logins in the two-profile case.

The instrumented client at `2fee0263` combines the branches for upload and copy ([#335](https://github.com/eyeb0l/RemoteFiles/pull/335)), paced downloads ([#337](https://github.com/eyeb0l/RemoteFiles/pull/337)), saved queues, traversal and folder staging. Its sources and tests match the combined production build at `ef30bf35`. The instrumented build also includes the reporting package and Citadel counters. Each comparison uses the same driver (digest `a09b78ed3b7d4a1d`). The references were `178ed101` for uploads and copies and `75d6826f` for selected downloads with protected checkpoints. These measurements describe the whole combination. They predate the explicit strong capture in upload cleanup and the interrupted-download guard that makes an uncertain retry run alone.

The upload clock includes enumerating and staging local files, admission, queue writes, service setup, all remote changes, confirmation and client drain. Copy starts before fetching the source listing. The selected download starts with entries already chosen and does not enumerate a folder. Verification adds a fresh read of saved state and independent destination and SHA-256 checks. It does not include manufacturing the reference data. CPU and footprint refer to the client process. The 16 ms timer in the CSV measures main-thread scheduling delays. It cannot detect dropped frames.

| Workload | Baseline s | Candidate s | Saved s | Speed-up | Faster pairs | First completion s | Including verification s | CPU s | Peak MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Selected download · 100 × 8 KiB, 150 ms cold | 6.758 (6.729–6.811) | 4.469 (4.427–4.495) | +2.289 | 1.51× | 4/4 | 1.982 → 1.975 | 6.792 → 4.495 | 1.00 → 0.69 | 11.3 → 13.0 |
| Selected download · 100 × 8 KiB, 150 ms warm | 6.135 (6.099–6.165) | 3.859 (3.810–3.891) | +2.276 | 1.59× | 4/4 | 1.330 → 1.352 | 6.179 → 3.890 | 1.06 → 0.70 | 11.5 → 12.7 |
| Selected download · 100 × 1 KiB, 0 ms cold | 0.276 (0.263–0.276) | 0.286 (0.269–0.373) | -0.011 | 0.96× | 1/4 | 0.088 → 0.093 | 0.299 → 0.310 | 0.30 → 0.30 | 10.1 → 10.3 |
| Selected download · 100 × empty, 100 ms warm | 4.196 (4.121–4.222) | 3.221 (3.163–3.238) | +0.975 | 1.30× | 4/4 | 0.921 → 0.935 | 4.228 → 3.255 | 0.80 → 0.57 | 10.2 → 10.8 |
| Selected download · 100 × 64 KiB, 10 ms warm | 2.523 (2.468–2.814) | 2.496 (2.461–2.635) | +0.026 | 1.01× | 3/4 | 0.185 → 0.184 | 2.552 → 2.523 | 0.96 → 0.95 | 10.3 → 10.6 |
| Upload · 100 × 1 KiB, 40 ms cold | 27.843 (27.758–27.961) | 2.525 (2.505–2.554) | +25.318 | 11.03× | 4/4 | 0.700 → 0.712 | 27.883 → 2.559 | 2.86 → 0.51 | 9.7 → 10.8 |
| Upload · 100 × 1 KiB, 0 ms cold | 0.511 (0.497–0.519) | 0.314 (0.306–0.391) | +0.197 | 1.63× | 4/4 | 0.141 → 0.149 | 0.527 → 0.331 | 0.31 → 0.31 | 9.6 → 10.6 |
| Upload · 100 × empty, 10 ms warm | 7.053 (6.820–7.194) | 0.711 (0.695–0.714) | +6.343 | 9.92× | 4/4 | 0.211 → 0.211 | 7.071 → 0.728 | 1.01 → 0.30 | 9.7 → 10.4 |
| Same profile · 20 × 8 KiB, 40 ms warm | 10.970 (10.934–11.016) | 1.387 (1.375–1.417) | +9.583 | 7.91× | 4/4 | 0.770 → 0.783 | 10.984 → 1.395 | 0.93 → 0.16 | 8.2 → 9.0 |
| Two profiles · 20 × 8 KiB, 40 ms warm | 10.249 (10.118–10.278) | 1.624 (1.566–1.636) | +8.625 | 6.31× | 4/4 | 0.860 → 0.981 | 10.262 → 1.632 | 0.97 → 0.22 | 8.6 → 11.1 |

### Requests, persistence and responsiveness

The upload rows use 1 KiB and 40 ms. The download rows use 8 KiB and 150 ms. Each column gives the median of four values computed separately for each run. TCP counts encrypted stream bytes in both directions, including setup. The worst delay is the largest amount by which the main actor missed a scheduled tick in a run. The energy counter estimates process energy on this Mac. It excludes the server and display.

| Cold, 100 files | Files/s | Mean outstanding | TCP / payload | Queue saves | Time saving queue (ms) | Main CPU / wall | Worst delay (ms) | Process J |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Upload, original | 3.6 | 1.9 | 3.59× | 314.0 | 422.7 | 3.8% | 78.2 | 1.197 |
| Upload, combined | 39.6 | 19.0 | 3.37× | 302.0 | 188.0 | 10.4% | 82.2 | 0.796 |
| Download, protected | 14.8 | 20.5 | 1.24× | 136.0 | 104.9 | 7.8% | 63.9 | 0.982 |
| Download, combined | 22.4 | 31.0 | 1.24× | 117.5 | 86.4 | 6.6% | 64.5 | 0.534 |

The upload queue spent 1.056 → 0.262 CPU seconds on the main thread. Its share of wall time rose because the batch got much shorter. Faster completion did little for the longest scheduling delay. These ticks cannot establish how many display frames were lost.

### What changed on the wire

- For the 40 ms upload, two no-follow metadata lookups replaced the previous lookups of both names and a separate link probe. There were 1,100 requests instead of 1,200, with 64 in flight at peak instead of five. Each transfer still opened, wrote, set metadata, closed, published by hard link and retired its temporary name. All 200 missing-name responses per candidate run were expected. Most of the 25.32 seconds saved came after the first file.
- Cross-profile copy still used 519 requests per run. It rechecked the destination before creation after staging a small source. The first file took 121 ms longer at the median, despite the large reduction in total time. Same-profile copy used the server's copy extension.
- The 150 ms download needed 900 requests on both arms. The median peak rose from 48 to 144. The first completion barely moved. The later paced result was slower than the [earlier candidate](#combined-queues-with-four-pairs-per-workload) in a separate campaign with a different driver. The matched follow-up below checks both effects. Keep the safety checks in place when investigating these costs.
- All timed and warm-up relay intervals were error-free. Five errors occurred on the original arm after the final stream snapshot in three runs (one upload and two cross-profile copies). The completed manifests and queue state were checked in every case. All numbered requests drained. The measurement retains every shutdown count.

### Rechecking the selected download regression

The [72-run recheck](ordinary-18-recheck.csv) used one driver, alternating AB/BA order, the same pinned dependencies, no competing browser or bandwidth cap, and fresh destinations. Every row transferred 100 files and passed the manifest and queue checks. The relay reported no errors during setup, measurement or shutdown. All 64,000 numbered requests drained. Values are medians and full ranges in milliseconds. A win means the second arm took less wall time than the first in that pair. The paired difference is the median of second minus first, so positive numbers mean time lost.

| Workload | First arm | Second arm | Pairs | First time | Second time | Paired difference | Wins | First completed file | Peak requests |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| 8 KiB, 150 ms cold | old | current | 4 | 3,689.3 (3,654.3–3,704.3) | 4,452.1 (4,446.3–4,530.9) | 771.0 (747.6–854.7) | 0/4 | 1,999.7 → 1,969.0 | 144.0 → 144.0 |
| 8 KiB, 150 ms warm | old | current | 4 | 2,991.3 (2,969.8–3,081.6) | 3,863.1 (3,825.6–3,881.4) | 854.1 (799.8–891.0) | 0/4 | 1,339.9 → 1,355.8 | 144.0 → 144.0 |
| Empty, 100 ms warm | old | current | 4 | 2,667.9 (2,596.4–2,690.6) | 3,236.9 (3,228.2–3,255.9) | 569.5 (560.5–635.6) | 0/4 | 913.0 → 943.6 | 96.0 → 96.0 |
| 1 KiB, 0 ms cold | protected | current | 12 | 265.5 (248.4–470.3) | 277.0 (261.2–370.4) | 6.1 (-145.0–110.7) | 5/12 | 84.0 → 86.3 | 40.0 → 43.0 |
| 8 KiB, 0 ms cold | protected | current | 12 | 323.3 (248.4–828.0) | 299.6 (282.2–670.7) | -4.0 (-415.1–297.3) | 6/12 | 95.9 → 92.1 | 44.5 → 42.0 |

The high-latency comparison uses two paced versions, old (`ef136774`) and current (`2fee0263`). The first file finished at a similar time and the same number of requests could be in flight. The new version was slower in all twelve pairs. The earlier version could grant new work while a slow group was still outstanding. Restoring that behaviour would discard a safeguard. The loopback comparison uses the protected 16-file queue (`75d6826f`) as its first arm. Neither size shows a consistent win on loopback. Both comparisons predate the additional guard for interrupted retries.

### Why the selected download waited again

We traced the transition from the initial 16 places to a 48-file limit in [six more samples and four checks with tracing off](selection-admission.csv). These use one instrumented build (`76e7b898`) and 100 × 8 KiB at 150 ms. The trace and disabled checks ran in separate blocks. The observed median time with the trace was 4.496 s cold and 3.830 s warm (three samples each), compared with 4.474 and 3.817 s with the trace off (two each). The trace identifies a sequence of events. These blocks cannot establish the cost of tracing.

All six runs admitted file 17 separately. The next group, files 18–64, started a median 23.7 ms later (19.2–28.7). Its READ replies arrived within 5.5 ms (1.6–9.5). The 16 replies used for the next rate decision spanned 37.3 ms (30.6–44.9) against a 12.5 ms allowance for 120 KiB after the first reply. In each case the scheduler reached 80 admissions, then refused to widen again. The later files had to wait for another group to finish. The split in admission is a candidate explanation for the spread. The trace alone does not separate client scheduling from service or network delays.

## Combined queues with four pairs per workload

[All 80 verified samples](ordinary.csv). Four interleaved pairs per workload, in AB, BA, AB, BA order. The driver ran on the Mac mini. Each run used a fresh process, a flat directory and an uncapped stream relay with no jitter, competing browser or simulated loss. The two profiles in the last row connect to the same isolated OpenSSH server. The transfer still reads from one profile and writes to the other.

For downloads, compare the protected checkpoint queue at `75d6826f` with the combined queue at `ef136774`. The files were already selected. For sends and copies, compare the instrumented original at `178ed101` with the same combined candidate. Both comparisons use the same runner digest beginning `2ac7e6b42cc2e817`. The candidate combines the saved-queue, checkpoint, listing, download and upload branches with identical benchmark counters. Gains belong to this combination. Later changes to refusal handling, symbolic links and response timing require separate checks.

| Workload | Baseline s | Candidate s | Saved s | Factor | First completion s | Including verification s | CPU s | Peak MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Selected downloads · 100 × 8 KiB, 150 ms cold | 6.770 (6.730–6.850) | 3.655 (3.625–3.666) | +3.115 | 1.85× | 1.982 → 1.964 | 6.809 → 3.681 | 1.00 → 0.58 | 11.6 → 12.5 |
| Selected downloads · 100 × 8 KiB, 150 ms warm | 6.119 (6.115–6.149) | 3.044 (3.010–3.082) | +3.075 | 2.01× | 1.324 → 1.343 | 6.155 → 3.076 | 0.95 → 0.57 | 11.5 → 12.6 |
| Selected downloads · 100 × 1 KiB, 0 ms cold | 0.272 (0.252–0.277) | 0.270 (0.252–0.274) | +0.001 | 1.01× | 0.081 → 0.082 | 0.295 → 0.294 | 0.30 → 0.30 | 10.1 → 10.1 |
| Selected downloads · 100 × empty, 100 ms warm | 4.205 (4.195–4.220) | 2.653 (2.617–2.679) | +1.553 | 1.59× | 0.941 → 0.910 | 4.242 → 2.683 | 0.77 → 0.49 | 10.2 → 10.7 |
| Selected downloads · 100 × 64 KiB, 10 ms warm | 2.494 (2.438–2.554) | 2.510 (2.419–2.532) | -0.016 | 0.99× | 0.173 → 0.162 | 2.524 → 2.537 | 0.95 → 0.94 | 10.7 → 10.4 |
| Uploads · 100 × 1 KiB, 40 ms cold | 27.773 (27.726–27.818) | 2.536 (2.505–2.551) | +25.237 | 10.95× | 0.699 → 0.716 | 27.811 → 2.565 | 2.60 → 0.56 | 9.7 → 10.7 |
| Uploads · 100 × 1 KiB, 0 ms cold | 0.522 (0.495–0.688) | 0.320 (0.309–0.333) | +0.202 | 1.63× | 0.146 → 0.143 | 0.538 → 0.337 | 0.32 → 0.31 | 9.6 → 10.4 |
| Uploads · 100 × empty, 10 ms warm | 7.168 (6.866–7.266) | 0.708 (0.699–0.721) | +6.460 | 10.12× | 0.213 → 0.214 | 7.193 → 0.729 | 1.12 → 0.31 | 9.8 → 10.4 |
| Same profile · 20 × 8 KiB, 40 ms warm | 10.919 (10.884–10.956) | 1.383 (1.359–1.423) | +9.536 | 7.89× | 0.766 → 0.791 | 10.937 → 1.391 | 0.80 → 0.14 | 8.3 → 9.0 |
| Two profiles · 20 × 8 KiB, 40 ms warm | 10.216 (10.209–10.270) | 1.481 (1.443–1.482) | +8.735 | 6.90× | 0.858 → 0.904 | 10.226 → 1.490 | 0.89 → 0.22 | 8.6 → 10.5 |

The cold 150 ms download still issued nine numbered requests per file. The median peak rose from 48 to 144 outstanding requests. For cold 40 ms upload the two arms issued twelve requests per file, with peaks of 5 and 80. First completion barely changed. Most of the gain came after the first file. The 64 KiB download medians differ by 16 ms in the slower direction with overlapping ranges. The loopback download change is also too small to support a claim.

The proxy reported nine shutdown errors on the original send and copy arm across eight samples after the timed stream snapshot. All 80 samples had zero setup and timed network errors, a drained request table and verified output. All shutdown counts remain in the CSV. CPU and memory describe the client process. The queue's first completion can follow the actual file close because it includes publication. Independent verification covers persisted state and complete hashed output. No screen rendering is measured here.

### Foreground control

[Activity rows](../../AVALANCHE_AIR_ACTIVITY_V2.md) and [the separate footer](../../AVALANCHE_AIR_FOOTER_V2.md) use the stock iPad simulator on the M3 Air with an immediate test service. The combined changes drained sooner in 12 of 12 pairs against #324. Median paired changes were −523 ms for downloads and −355 ms for uploads. Estimated missed refresh share rose by 1.37 and 1.00 percentage points. The footer alone showed an order-sensitive result. Hold both changes pending a consistent responsiveness improvement. These measurements describe callbacks, so they cannot establish a rendered frame rate or physical iPad performance.

## Saved queues

These use the application's queue managers. The original selection path handles at most 100 downloads and the upload queue at most 500 entries. The new 10,000-file folder workload has no historical single-action time on that path. The larger widths labelled forced here are controls. They are independent of the shipping limits.

The independent [Air queue measurements](../../AVALANCHE_AIR_QUEUE_324.md) cover foreground rendering on a stock iPad simulator. Admission fell in all 14 download pairs. Display callback gaps went in different directions across the first series and its replication. The Mac runner's main-actor probe cannot determine which frames would be displayed.

[Individual measurements](selection.csv)

| Change | Workload | n | Baseline seconds | Candidate seconds | Saved s | Factor | CPU s | Peak MiB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| #326 after #324 | selection 100 × 8 KiB, 0 ms cold | 6 | 0.272 (0.257–0.288) | 0.266 (0.256–0.280) | +0.006 | 1.02× | 0.31 → 0.31 | 10.9 → 10.9 |
| #326 after #324 | selection 100 × 64 KiB, 10 ms warm | 6 | 2.507 (2.447–2.647) | 2.473 (2.392–2.585) | +0.034 | 1.01× | 0.98 → 0.94 | 10.7 → 10.6 |
| #326 after #324 | selection 100 × 1 KiB, 40 ms cold | 6 | 2.052 (1.989–2.086) | 2.044 (2.004–2.058) | +0.008 | 1.00× | 0.56 → 0.56 | 10.4 → 10.3 |
| #326 forced 100 | selection 100 × 8 KiB, 150 ms cold | 3 | 2.024 (1.995–2.041) | 2.029 (2.027–2.082) | -0.005 | 1.00× | 0.35 → 0.36 | 15.1 → 15.3 |
| #326 forced 100 | selection 100 × 8 KiB, 150 ms warm | 3 | 1.421 (1.412–1.424) | 1.412 (1.394–1.414) | +0.009 | 1.01× | 0.37 → 0.38 | 15.0 → 15.0 |
| #326 forced 100 | selection 100 × 8 KiB, 0 ms cold | 3 | 0.188 (0.183–0.200) | 0.183 (0.178–0.197) | +0.004 | 1.02× | 0.22 → 0.21 | 15.1 → 15.0 |
| Parallel writes v8 | upload 100 × 1 KiB, 40 ms cold | 3 | 27.730 (27.499–27.804) | 2.509 (2.465–2.542) | +25.220 | 11.05× | 2.58 → 0.51 | 10.0 → 10.5 |
| Parallel writes v8 | upload 100 × empty, 10 ms warm | 3 | 7.073 (7.006–7.180) | 0.719 (0.702–0.947) | +6.354 | 9.84× | 0.98 → 0.31 | 9.8 → 10.2 |
| Parallel writes v8 | upload 100 × 1 KiB, 0 ms cold | 3 | 0.468 (0.458–0.537) | 0.340 (0.307–0.342) | +0.128 | 1.38× | 0.30 → 0.32 | 9.6 → 10.2 |
| Parallel writes v8 | copy 20 × 8 KiB, 40 ms warm | 3 | 10.979 (10.781–10.996) | 1.399 (1.375–1.434) | +9.579 | 7.85× | 0.75 → 0.20 | 8.2 → 8.8 |
| Parallel writes v8 | cross 20 × 8 KiB, 40 ms warm | 3 | 10.294 (10.231–10.338) | 1.420 (1.394–1.423) | +8.874 | 7.25× | 0.75 → 0.12 | 8.5 → 9.9 |
| Paced reads v6 | selection 100 × 8 KiB, 150 ms cold | 3 | 6.797 (6.794–6.905) | 3.734 (3.717–3.822) | +3.064 | 1.82× | 1.11 → 0.63 | 11.5 → 12.9 |
| Paced reads v6 | selection 100 × 16 KiB, 100 ms warm | 3 | 5.380 (5.380–5.467) | 5.390 (5.361–5.731) | -0.010 | 1.00× | 1.12 → 1.23 | 11.6 → 11.8 |
| Paced reads v6 | download 100 × empty, 10 ms warm | 3 | 0.890 (0.850–0.953) | 0.892 (0.851–1.025) | -0.002 | 1.00× | 0.59 → 0.61 | 10.4 → 10.5 |
| Smallest reads v7 | selection 100 × 64 B, 150 ms cold | 3 | 6.824 (6.804–6.877) | 4.658 (4.605–5.342) | +2.166 | 1.47× | 1.08 → 0.72 | 10.8 → 11.3 |
| Smallest reads v7 | selection 100 × 64 B, 0 ms cold | 3 | 0.436 (0.428–0.485) | 0.444 (0.438–0.470) | -0.008 | 0.98× | 0.46 → 0.46 | 10.4 → 10.4 |
| v7 at 16 Mbit/s | selection 100 × 64 B, 150 ms cold | 3 | 6.836 (6.829–6.879) | 4.644 (4.610–5.397) | +2.191 | 1.47× | 1.11 → 0.81 | 10.5 → 11.2 |
| v7 at 16 Mbit/s with browsing | selection 100 × 64 B, 150 ms cold | 3 | 6.822 (6.813–6.824) | 6.113 (5.396–6.802) | +0.708 | 1.12× | 1.18 → 0.99 | 10.9 → 11.6 |
| v7 at 4 Mbit/s with browsing | selection 100 × 64 B, 150 ms cold | 3 | 6.907 (6.892–6.949) | 6.875 (6.232–6.900) | +0.032 | 1.00× | 1.09 → 1.05 | 11.0 → 11.1 |

The main gain in #326 is persistence cost. With 100 × 64 KiB at 10 ms, saves fell from 297 to 201 and process disk writes from 25.96 to 19.67 MB. End-to-end time improved about 1.4%. A larger automatic download window is a separate experiment. The 4 Mbit/s browsing comparison had high host load on seven of nine runs, including the additional arm in the CSV.

## Journalled folders

These include discovery, the folder manager, the private journal, verified capture of a picked upload source, transfer and finalisation. Runs at `f7083a6c` use automatic admission. The preconnected rows are laboratory controls. Each standalone app job uses a new private login. A cold selection and a cold folder therefore carry different work. The five- and ten-thousand-file series had two runs with one-minute host load above 10. All 42 folder samples verified.

[Individual measurements](folder.csv)

| Folder job | n | Wall s | Files/s | First s | Including verification s | CPU s | Peak MiB | Requests/file |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| folderget 100 × 8 KiB, 150 ms cold | 3 | 2.525 (2.510–2.529) | 39.6 | 2.290 | 2.556 | 0.40 | 14.5 | 10.11 |
| folderput 100 × 1 KiB, 40 ms cold | 3 | 1.266 (1.259–1.269) | 79.0 | 0.796 | 1.307 | 0.20 | 12.0 | 13.07 |
| folderget 100 × 8 KiB, 150 ms warm | 3 | 1.493 (1.468–1.517) | 67.0 | 1.261 | 1.521 | 0.28 | 14.3 | 10.11 |
| folderput 100 × 1 KiB, 150 ms warm | 3 | 2.335 (2.309–2.346) | 42.8 | 1.621 | 2.365 | 0.42 | 13.6 | 13.07 |
| folderget 1,000 × 1 KiB, 0 ms cold | 3 | 0.818 (0.783–0.832) | 1,221.8 | 0.112 | 0.944 | 1.21 | 11.7 | 10.02 |
| folderput 1,000 × 1 KiB, 0 ms cold | 3 | 0.985 (0.967–1.028) | 1,015.1 | 0.220 | 1.171 | 1.00 | 11.4 | 13.01 |
| folderget 100 × mixed, project, 40 ms cold | 3 | 2.456 (2.426–2.521) | 40.7 | 0.981 | 2.481 | 0.43 | 12.9 | 15.92 |
| folderput 100 × mixed, project, 40 ms cold | 3 | 4.399 (4.388–4.458) | 22.7 | 2.238 | 4.443 | 0.50 | 13.9 | 17.29 |
| folderget 1,000 × 1 KiB, tree, 10 ms warm | 3 | 2.561 (2.553–2.565) | 390.4 | 0.393 | 2.716 | 1.67 | 11.9 | 11.54 |
| folderput 1,000 × 1 KiB, tree, 10 ms warm | 3 | 3.900 (3.879–3.961) | 256.4 | 1.201 | 4.130 | 1.41 | 11.9 | 13.90 |
| folderget 5,000 × 1 KiB, 0 ms cold | 3 | 3.816 (3.542–3.992) | 1,310.4 | 0.121 | 4.803 | 6.30 | 14.8 | 10.01 |
| folderput 5,000 × 1 KiB, 0 ms cold | 3 | 4.862 (4.782–4.929) | 1,028.3 | 0.826 | 5.862 | 5.14 | 14.4 | 13.00 |
| folderget 10,000 × 1 KiB, 0 ms cold | 3 | 7.263 (7.166–7.626) | 1,376.8 | 0.136 | 9.011 | 12.18 | 18.2 | 10.01 |
| folderput 10,000 × 1 KiB, 0 ms cold | 3 | 13.303 (11.661–13.423) | 751.7 | 4.233 | 19.597 | 10.67 | 18.4 | 13.00 |

### When a listing omits the file size

The [M3 Air study](../../AVALANCHE_AIR_LISTED_SIZES.md) includes 26 samples, the raw fields needed to check every comparison, the exact driver revisions and a portable verifier. It used the folder manager on macOS with a new SSH login and full source, destination and reopened-state checks. The test adapter hid the size fields **after** parsing ordinary OpenSSH directory pages. Both builds retained all path and identity checks. After one successful lookup the bounded version can ask for up to 32 missing sizes concurrently. It applies the replies in listing order.

| 1,000 × 1 KiB, three pairs each | Serial wall s | Bounded wall s | First file s | Through verification s | CPU s | Peak MiB |
|---|---:|---:|---:|---:|---:|---:|
| Hidden sizes, 150 ms | 162.452 (162.393–162.598) | 13.654 (13.579–19.437) | 17.370 → 3.014 | 162.592 → 13.777 | 17.14 → 2.96 | 14.6 → 16.5 |
| Normal listing, 150 ms | 9.727 (9.711–9.761) | 9.671 (9.659–9.772) | 2.250 → 2.253 | 9.864 → 9.796 | 2.34 → 2.28 | 15.4 → 15.3 |
| Normal listing, loopback | 0.946 (0.911–0.970) | 0.931 (0.908–0.937) | 0.105 → 0.104 | 1.087 → 1.065 | 1.47 → 1.45 | 11.6 → 11.7 |

For each masked run, 1,000 STATs and 2,000 additional REALPATHs brought the total to 13,019 requests. At one STAT in flight, 1,000 × 150 ms already costs at least 150 s. A first successful lookup followed by groups of at most 32 needs at least 33 waves or 4.95 s for STAT alone. Listing boundaries can add waves. Transfer, discovery and path checks also need time. These phases overlap. The third bounded run took 19.437 s and is retained. The normal-listing controls made zero STAT calls and show no consistent time saving. The tests cover missing or failed attributes, ordered emission across out-of-order replies, cancellation and a blocked first lookup. Retest against servers with tight request limits before widening this group.

## Controlled experiments

The table isolates one change per paired series. The early-opening experiment starts a second channel handshake while the root is listed or prepared. The 100-file limit and 1 MiB allowance are fixed in both arms. Temporary lookup indexes are rebuilt from durable rows. They retain the identity digest, transaction settings, journal rebuild and exact name verification.

[Individual measurements](experiments.csv)

| Change | Workload | n | Baseline seconds | Candidate seconds | Saved s | Factor | CPU s | Peak MiB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Open second channel earlier | folderget 100 × 8 KiB, 150 ms cold | 3 | 3.001 (2.976–3.023) | 2.587 (2.548–2.596) | +0.415 | 1.16× | 0.45 → 0.40 | 14.0 → 14.4 |
| Open second channel earlier | folderget 100 × 8 KiB, 150 ms warm | 3 | 1.879 (1.862–1.894) | 1.458 (1.450–1.487) | +0.421 | 1.29× | 0.37 → 0.21 | 14.3 → 14.3 |
| Open second channel earlier | folderput 100 × 1 KiB, 40 ms cold | 3 | 1.155 (1.146–1.160) | 1.030 (1.021–1.032) | +0.125 | 1.12× | 0.25 → 0.25 | 12.7 → 12.3 |
| Open second channel earlier | folderput 100 × 1 KiB, 150 ms warm | 3 | 2.784 (2.782–2.795) | 2.322 (2.268–2.331) | +0.462 | 1.20× | 0.45 → 0.43 | 12.8 → 12.4 |
| Open second channel earlier | folderget 1,000 × 1 KiB, 0 ms cold | 3 | 0.710 (0.708–0.731) | 0.706 (0.703–0.710) | +0.004 | 1.01× | 1.12 → 1.12 | 14.1 → 13.8 |
| Open second channel earlier | folderput 1,000 × 1 KiB, 0 ms cold | 3 | 0.856 (0.841–0.893) | 0.850 (0.850–0.876) | +0.005 | 1.01× | 1.10 → 1.06 | 13.2 → 13.1 |
| Journal lookup locality | folderget 10,000 × 1 KiB, 0 ms cold | 3 | 6.429 (6.366–6.531) | 6.231 (6.222–6.269) | +0.197 | 1.03× | 11.09 → 10.86 | 18.2 → 18.6 |
| Journal lookup locality | folderput 10,000 × 1 KiB, 0 ms cold | 3 | 8.279 (8.014–8.538) | 8.121 (8.066–8.347) | +0.158 | 1.02× | 10.74 → 10.55 | 17.4 → 18.1 |
| Journal lookup locality | folderget 50,000 × 1 KiB, 0 ms cold | 2 | 37.382 (34.935–39.829) | 32.123 (31.965–32.281) | +5.259 | 1.16× | 59.18 → 55.98 | 45.7 → 48.6 |
| Journal lookup locality | folderput 50,000 × 1 KiB, 0 ms cold | 2 | 56.502 (55.805–57.199) | 55.041 (54.701–55.381) | +1.461 | 1.03× | 58.09 → 56.90 | 44.5 → 47.1 |
| Dropped reply-table experiment | selection 100 × 8 KiB, 150 ms cold | 3 | 2.164 (2.156–2.252) | 2.182 (2.171–2.226) | -0.017 | 0.99× | 0.50 → 0.55 | 15.0 → 15.6 |
| Dropped READDIR experiment | walk 100 × 1 KiB, project, 40 ms warm | 3 | 2.165 (2.157–2.201) | 2.169 (2.139–2.276) | -0.004 | 1.00× | 0.42 → 0.45 | 9.5 → 9.5 |
| Dropped READDIR experiment | walk 1,000 × 1 KiB, tree, 0 ms cold | 3 | 1.277 (1.277–1.479) | 1.363 (1.271–1.376) | -0.086 | 0.94× | 2.79 → 2.66 | 12.6 → 12.8 |

At 50,000 files the derived indexes reduced process disk writes from 2,045 to 571 MB for downloads and 1,758 to 509 MB for uploads. The two samples per arm only provide preliminary timing evidence. The alternative pending-reply table improved a component operation from 2,741 ns to 96 ns, with no material transfer benefit. Starting short listings with fewer requests reduced READDIRs on the project fixture from 360 to 96 without improving wall time. We excluded both changes.

## Fixed-window research

Tests at `9012925a` use one file channel, a second channel for discovery and the same byte budget. Width is the number of admitted files, independently of numbered SFTP requests. The backing macOS process has a high descriptor limit. Smaller process or server limits can make the largest settings inappropriate. No device result follows from these measurements.

[Individual measurements](windows.csv)

| Change | Workload | n | Baseline seconds | Candidate seconds | Saved s | Factor | CPU s | Peak MiB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 100 → 256, browser idle | folderget 1,000 × 1 KiB, 150 ms cold | 3 | 9.517 (9.487–9.564) | 4.955 (4.951–4.987) | +4.562 | 1.92× | 2.54 → 1.66 | 14.5 → 20.2 |
| 100 → 512, browser idle | folderget 1,000 × 1 KiB, 150 ms cold | 3 | 9.517 (9.487–9.564) | 4.042 (3.998–4.071) | +5.475 | 2.35× | 2.54 → 1.54 | 14.5 → 30.3 |
| 100 → 256, browsing | folderget 1,000 × 1 KiB, 150 ms cold | 3 | 9.496 (9.482–9.522) | 4.960 (4.934–4.996) | +4.536 | 1.91× | 2.08 → 1.64 | 14.5 → 20.4 |
| 100 → 512, browsing | folderget 1,000 × 1 KiB, 150 ms cold | 3 | 9.496 (9.482–9.522) | 4.003 (3.929–4.022) | +5.493 | 2.37× | 2.08 → 1.56 | 14.5 → 30.3 |
| 100 → 256, uncapped | folderget 10,000 × 1 KiB, 150 ms cold | 3 | 80.022 (80.007–83.029) | 32.926 (32.858–32.992) | +47.096 | 2.43× | 22.39 → 15.28 | 20.0 → 27.0 |
| 100 → 512, uncapped | folderget 10,000 × 1 KiB, 150 ms cold | 3 | 80.022 (80.007–83.029) | 18.198 (17.905–18.578) | +61.824 | 4.40× | 22.39 → 13.98 | 20.0 → 38.2 |

Both browser comparisons used a 16 Mbit/s connection with 2 ms jitter. During concurrent directory browsing the medians of per-run p95 listing latency at 100, 256 and 512 were 341, 342 and 349 ms. With the idle browser the first completed file at 512 arrived about 0.21 seconds later than at 100. The CSV includes one-run exploration of the intermediate widths. These results motivate a bounded adaptive policy, subject to separate tests with restrictive servers.

In the 10,000-file series, verified wall time fell from 83.649 s at 100 slots to 35.748 s at 256 and 20.582 s at 512. The median time to the first file remained close to 2.28 s at all three widths. Client process energy rose from 31.22 to 40.06 and 45.39 J. One of the nine runs started above a one-minute load of 10, at width 256. At 512 the worst observed main-actor lateness across runs was 56.1 ms. It was 17.7 ms in the median run. This is a reason to test a lower cap. It is not a count of dropped frames.

Five dependent turns per file at 150 ms put the idealised transfer phase at 75 s with 100 slots, 30 s with 256, and 15 s with 512. Add roughly seven turns to set up a fresh SFTP channel and the time to obtain the first safe page. The first-file and final-time measurements show why width helps long jobs much more than short ones. These are bounds for this design. They assume no server stalls, perfectly aligned groups, and sufficient bandwidth.

## Interruption and recovery

For each trial the harness requested a cut after at least 5,000 of 10,000 files were durable. Each row below represents one fresh fixture, build `f7083a6c`. The counter can advance while a disconnect drains. Each successful restart compared all 10,000 files to the expected tree. It also checked that no published file had been replaced. Killing the macOS XCTest process tests journal recovery independently of the iOS lifecycle.

| Direction and cut | Durable before retry | Existing names confirmed by review | Final outcome |
|---|---:|---:|---|
| Download, disconnect | 5,092 | — | 10,000 verified |
| Download, process killed | 5,025 | — | 10,000 verified |
| Upload, disconnect | 5,171 | 13 | 10,000 verified |
| Upload, process killed | 5,025 | 3 | 10,000 verified |
| Upload, strict disconnect control | 5,133 | 0 | Refused with 19 unresolved |
| Upload, strict process-kill control | 5,153 | 0 | Refused with 31 unresolved |

The two strict controls deliberately lacked permission to reconcile uncertain uploads. Both exited unsuccessfully. Each reported exactly the unresolved cohort with an unchanged journal and output. Neither is a successful transfer sample. The two successful upload trials explicitly authorised verification of the displayed cohort. A matching final file can only be considered for a recorded publication intent. A private-write intent can only authorise checking the private file. SFTP v3 cannot prove which writer created an independently matching final file.

## Fewer directory reads in Offline Files

The 24 `traversal-v3-ab` rows in [experiments.csv](experiments.csv) compare `178ed101` with `93b9d206`. This **rejected experiment** used prior child-directory hints to reduce speculative READDIR calls. It measured the Offline Files walk, including discovery and hashing but excluding the library commit. It does not measure [#332](https://github.com/eyeb0l/RemoteFiles/pull/332), which provides checked, streaming directory pages for the new folder jobs. Three pairs per case, 1 KiB files.

| Files and path | RTT ms | A wall s | B wall s | Saved s | Factor | READDIR per job | First s | CPU s | Peak MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 100 wide, cold | 0 | 0.237 (0.176–0.269) | 0.284 (0.238–0.310) | -0.047 | 0.83× | 8 → 8 | 0.081 → 0.099 | 0.304 → 0.322 | 9.28 → 9.23 |
| 100 project, warm | 40 | 2.165 (2.157–2.201) | 2.169 (2.139–2.276) | -0.004 | 1.00× | 360 → 96 | 0.873 → 0.866 | 0.420 → 0.450 | 9.55 → 9.45 |
| 1,000 tree, cold | 0 | 1.277 (1.277–1.479) | 1.363 (1.271–1.376) | -0.086 | 0.94× | 1,024 → 262 | 0.101 → 0.108 | 2.791 → 2.661 | 12.61 → 12.80 |
| 100 deep, warm | 10 | 0.582 (0.571–0.586) | 0.577 (0.569–0.592) | +0.005 | 1.01× | 144 → 42 | 0.203 → 0.199 | 0.288 → 0.273 | 9.25 → 9.22 |

All three wide-directory pairs were slower, even though they used identical request counts. Two of three 1,000-file tree pairs improved, but the medians worsened. The count reduction on branching trees removed mostly requests that already overlapped. The warmer project medians differ by less than 5 ms. Neither the extra hint plumbing nor a claim of faster enumeration is justified by these results. Reconsider only if a different server or topology shows an actual improvement on the critical path.

## Upload admission and acknowledgement delays

[Staged upload measurements](staged-uploads.md) include the Mac mini samples and separate MacBook Air controls. The original and experimental windows use the same journal, security checks and request sequence. A short trial on one machine overstated the gain. Do not select a default using only the 1,000-file rows.

## Interpreting the CSV files

Each row identifies the series, acquisition order, repetition, label, workload, shaping and load. Revision, executable and expected-manifest identifiers are abbreviated. Fields ending in MS are milliseconds. Disk MB is decimal. Peak MiB is binary. CPU, energy and disk counts describe the client process, excluding the verifier. The relay counts encrypted TCP stream bytes during the interval. Requests include expected EOF and missing-name replies. Outstanding counts include other SFTP work captured in the same process. Browser samples are included only where requested. A blank field means that the metric was unavailable or inapplicable. A shutdown error occurs after the measured interval and is retained as a qualification even if verification succeeded.

## Reporting saved runs

From the repository root, use Python 3.9 or newer with one complete schema 3 Release campaign per JSONL file. Counters must be enabled and package pins must match `Package.resolved`. Choose public, lower-case filename stems and arm labels because both appear in the output.

```sh
python3 -B scripts/avalanche_report.py csv comparison.jsonl > samples.csv
python3 -B scripts/avalanche_report.py summary comparison.jsonl --pair old new --runs 5 > comparison.md
```

`csv` accepts multiple files and keeps campaigns separate. `summary` reports every arm in one file. With `--pair`, use exact arm labels. Each run contributes a change (new − old) for each metric and a wall-time speed-up (old ÷ new) before the report calculates medians and ranges. Use `--runs` to catch a missing final round. The reader also accepts folder and wide-window results recorded by an extended harness.
