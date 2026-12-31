# Why a faster 1,000-file upload can lose at 10,000

**Keep staged admission out of the app.** Spreading uploads across several phases looked promising in the short test. A long transfer can spend most of its life at a safety limit triggered by a single delayed reply. Both the original controller and the experiment exhibit this behaviour.

## Mac mini results

The [individual measurements](mini-stages.csv) use the same M2 and Release settings as the [leaderboard](README.md). Each trial starts a new client and isolated OpenSSH server. One directory of 1 KiB files, cold connection, no bandwidth cap, jitter or loss. The transfer clock includes local capture, connection, durable journal updates, publication and final drain. The verifier then reopens state, compares names and hashes the entire output. A separate source recheck stays outside both clocks.

A uses the original whole-file window. B can overlap preparation, writing, closing and publication. It can charge up to 160 files against the existing recovery limit once 32 files have finished, with at most 80 possible open handles and 500 reserved requests. Both arms keep the 1 MiB payload budget. Staging did not engage in any 0 or 40 ms sample. Eligibility depends on observed latency and spread across the root operations. The configured delay alone does not decide it.

Each cell shows the median and range in seconds. Savings compare the two medians. The last column counts the runs with a timing backoff in A and B.

| Files | RTT ms | Pairs | A wall s | B wall s | Saved s | Speed-up | Backoffs A / B |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1,000 | 150 | 3 | 15.100 (15.096–15.128) | 12.594 (12.533–12.646) | +2.505 | 1.20× | 0 / 0 |
| 1,000 | 0 | 2 | 1.115 (1.088–1.142) | 1.118 (1.112–1.125) | -0.003 | 1.00× | 0 / 0 |
| 1,000 | 40 | 2 | 6.415 (6.377–6.454) | 6.467 (6.458–6.475) | -0.051 | 0.99× | 0 / 0 |
| 10,000 | 150 | 3 | 195.784 (128.677–254.242) | 387.213 (385.399–388.449) | -191.429 | 0.51× | 2 / 3 |
| 10,000 | 0 | 3 | 10.535 (10.528–10.813) | 10.987 (10.958–11.297) | -0.452 | 0.96× | 0 / 0 |

| Files | RTT ms | First file s | With verification s | Files/s | Mean requests in flight | CPU s | Peak MiB | Disk writes MB | Journal commits |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1,000 | 150 | 3.154 → 3.155 | 15.354 → 12.837 | 66.2 → 79.4 | 193.4 → 232.5 | 3.09 → 2.67 | 16.8 → 18.9 | 21.9 → 26.8 | 198.0 → 249.0 |
| 1,000 | 0 | 0.246 → 0.226 | 1.311 → 1.298 | 897.3 → 894.1 | 37.5 → 39.5 | 1.29 → 1.29 | 11.8 → 11.8 | 15.6 → 15.5 | 120.5 → 119.0 |
| 1,000 | 40 | 1.047 → 1.056 | 6.609 → 6.730 | 155.9 → 154.6 | 123.4 → 123.3 | 2.14 → 2.11 | 14.2 → 14.1 | 32.4 → 29.4 | 332.0 → 293.0 |
| 10,000 | 150 | 4.615 → 4.985 | 200.594 → 390.999 | 51.1 → 25.8 | 148.3 → 75.3 | 33.25 → 56.17 | 20.3 → 18.8 | 244.0 → 307.1 | 2155.0 → 2956.0 |
| 10,000 | 0 | 1.569 → 1.491 | 13.143 → 13.774 | 949.2 → 910.1 | 40.8 → 38.7 | 12.69 → 13.39 | 18.7 → 18.7 | 162.1 → 161.9 | 1163.0 → 1163.0 |

## Why the long tail matters

Every 10,000-file run made 190,007 numbered SFTP requests and finished with zero outstanding. All 30,000 negative replies were expected missing-name checks. At 150 ms, eight dependent turns per upload give a steady-state file-slot floor near 120 seconds at 100 slots and 375 seconds at 32 slots. These numbers omit capture, login, directory setup, local work and the time needed to drain. An operation that drops to 32 early can approach the second figure even if the server recovers immediately.

| Step | Arm | Wall s | Root sample ms | Max acknowledgement ms | Admissions above 100 | Timing backoffs | Mean requests in flight |
|---:|:---|---:|---:|---:|---:|---:|---:|
| 15 | A | 128.677 | 154.28 | 172.79 | 0 | 0 | 226.0 |
| 16 | B | 385.399 | 153.62 | 1269.87 | 282 | 1 | 76.3 |
| 17 | B | 387.213 | 153.82 | 209.08 | 125 | 1 | 75.3 |
| 18 | A | 254.242 | 152.79 | 207.16 | 0 | 1 | 114.5 |
| 19 | A | 195.784 | 152.85 | 195.50 | 0 | 1 | 148.3 |
| 20 | B | 388.449 | 154.09 | 861.37 | 90 | 1 | 75.1 |

The per-file deadline is the root latency sample plus the smaller of 40 ms and one quarter of that sample. In step 17 the largest observed acknowledgement was 209.08 ms against a 192.27 ms budget. A also backed off in step 18. The controller reduces new admissions without dropping in-flight operations and does not grow again in this version. These counters identify a backoff, but neither date it precisely nor identify the reason for a late callback. Timing alone cannot separate server queueing from relay, scheduling or local persistence delays.

The workload is identical within each pair, but the policy can change on one tail event. This makes the small-sample median unstable. Keep all runs and inspect the order and range before drawing conclusions.

## Reproduction and limits

Use the [schedule and runner](../air-put-stages/run_sample.py) with the [pinned evaluation branch](https://github.com/eyeb0l/RemoteFiles/tree/05988cb3c0f41a6fbe070752a4d0b92bee55a8ee). The [Air procedure](../../AVALANCHE_AIR_PUT_STAGES.md#provenance-and-reuse) documents the separate clean build and isolated calls. Use fresh output files. The Mini ran the full schedule on its own host, with a separate quiet lease for each step. A and B alternated AB, BA, AB at 150 ms. The 1,000-file controls used AB, BA. The 10,000-file loopback control used AB, BA, AB.

The [first Air pair](../../AVALANCHE_AIR_PUT_STAGES.md) never enabled staging. The [second Air series](../../AVALANCHE_AIR_PUT_SUPPLEMENT.md) triggered two backoffs in two eligible B samples. Keep those different hardware and eligibility conditions separate.

The CSV contains per-process CPU, peak footprint, main-thread CPU, delayed timer ticks, aggregate Unix calls, process energy, journal activity and encrypted relay byte counts. A delayed timer tick does not measure display frames. System calls include network operations. Energy excludes server, relay and external verification. The manager test has no visible UI. All figures describe this laboratory revision, before subsequent recovery and admission changes.

CSV SHA-256 `6b752093c8dfcc97e5fb81fb545af275b69ee41da5d08975f268991af245d423` across 26 independently verified transfers of 134,000 files.
