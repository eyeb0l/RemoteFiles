# Missing file sizes in SFTP folder downloads

**With sizes hidden after listing, the bounded worker reduced the median time for 1,000 files at 150 ms from 162.452 s to 13.654 s.** The median paired saving was 148.873 s. Each job still made 1,000 successful STAT calls. The peak number outstanding changed from 1 to 32.

The ordinary OpenSSH controls showed little difference. Both builds issued zero STAT calls when the listing supplied the sizes. At 150 ms the paired median saving was 40 ms, with observations from an 11 ms slowdown to a 69 ms saving. With no added delay the paired median saving was 9 ms, ranging from a 21 ms slowdown to a 62 ms saving. Three pairs per control are too few to establish a small gain or rule out a small regression.

The missing-size result has a cost. At 1,000 files and 150 ms, peak concurrent SFTP requests rose from 300 to 390 while the GET window and peak active files stayed at 100. Each build made 13,019 requests per run. Median client CPU fell from 17.141 s to 2.965 s. Keep the higher peak in mind on servers with request limits.

The third bounded run took 19.437 s, compared with 13.579 and 13.654 s in the first two. Its first completion still arrived in about 3 s. No individual SFTP request took more than 226 ms and the counters showed no failures. The measurements do not establish why it finished later. The median and range include all three runs.

## Matched results

All times below are seconds unless noted. Values show median (minimum to maximum). The two builds alternate serial then bounded, bounded then serial, and serial then bounded for a third pair. Each row is an independent workload. Savings are serial minus bounded within the same run. The factor is the median of serial time divided by bounded time within each pair. Small samples make the ranges more informative than percentage changes close to zero.

| Size in listing | Files | RTT, ms | Pairs | Serial, s | Bounded, s | Paired saving, s | Paired factor | Bounded faster |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Hidden | 33 | 150 | 2 | 7.514 (7.506 to 7.521) | 2.732 (2.723 to 2.742) | +4.781 (+4.764 to +4.799) | 2.750 (2.738 to 2.763)× | 2/2 |
| Hidden | 257 | 40 | 2 | 13.591 (13.546 to 13.636) | 2.903 (2.898 to 2.909) | +10.687 (+10.647 to +10.727) | 4.681 (4.674 to 4.688)× | 2/2 |
| Hidden | 1,000 | 150 | 3 | 162.452 (162.393 to 162.598) | 13.654 (13.579 to 19.437) | +148.873 (+142.957 to +148.944) | 11.908 (8.355 to 11.964)× | 3/3 |
| Present | 1,000 | 150 | 3 | 9.727 (9.711 to 9.761) | 9.671 (9.659 to 9.772) | +0.040 (-0.011 to +0.069) | 1.004 (0.999 to 1.007)× | 2/3 |
| Present | 1,000 | 0 | 3 | 0.946 (0.911 to 0.970) | 0.931 (0.908 to 0.937) | +0.009 (-0.021 to +0.062) | 1.010 (0.978 to 1.068)× | 2/3 |

### Verification and resource costs

| Listing | Files | RTT, ms | Build | First file, s | State check, ms | Destination check, ms | Source rehash, ms | Verified, s | Client CPU, ms | Peak footprint, MiB |
|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|
| Hidden | 33 | 150 | serial | 7.333 (7.325 to 7.341) | 11.6 (9.9 to 13.4) | 4.9 (4.3 to 5.4) | 0.9 (0.7 to 1.1) | 7.530 (7.520 to 7.540) | 749.2 (736.2 to 762.2) | 10.3 (10.2 to 10.3) |
| Hidden | 33 | 150 | bounded | 2.550 (2.540 to 2.559) | 10.2 (10.0 to 10.3) | 4.1 (4.0 to 4.2) | 0.7 (0.7 to 0.7) | 2.747 (2.737 to 2.756) | 344.1 (327.2 to 360.9) | 10.4 (10.2 to 10.6) |
| Hidden | 257 | 40 | serial | 5.011 (4.999 to 5.024) | 20.4 (20.1 to 20.7) | 17.0 (15.5 to 18.6) | 11.4 (10.6 to 12.2) | 13.628 (13.582 to 13.675) | 1876.2 (1757.4 to 1995.0) | 11.0 (10.9 to 11.1) |
| Hidden | 257 | 40 | bounded | 0.913 (0.905 to 0.920) | 16.4 (15.8 to 17.0) | 18.1 (17.6 to 18.6) | 11.2 (10.6 to 11.8) | 2.938 (2.933 to 2.943) | 745.1 (726.4 to 763.8) | 11.3 (11.2 to 11.3) |
| Hidden | 1,000 | 150 | serial | 17.370 (17.361 to 17.386) | 70.9 (66.4 to 85.6) | 92.4 (54.4 to 119.4) | 113.8 (33.6 to 143.6) | 162.592 (162.579 to 162.761) | 17140.5 (16200.3 to 17810.3) | 14.6 (14.4 to 14.9) |
| Hidden | 1,000 | 150 | bounded | 3.014 (2.995 to 3.020) | 66.0 (63.9 to 90.1) | 57.3 (57.1 to 72.0) | 34.5 (34.3 to 47.0) | 13.777 (13.700 to 19.599) | 2964.6 (2817.8 to 3379.8) | 16.5 (16.1 to 16.7) |
| Present | 1,000 | 150 | serial | 2.250 (2.247 to 2.251) | 71.1 (65.6 to 75.7) | 60.6 (57.7 to 60.6) | 39.5 (33.6 to 42.8) | 9.864 (9.842 to 9.884) | 2336.1 (1922.8 to 2456.3) | 15.4 (15.1 to 15.7) |
| Present | 1,000 | 150 | bounded | 2.253 (2.242 to 2.255) | 73.0 (66.9 to 74.4) | 58.2 (56.8 to 58.3) | 35.0 (34.6 to 39.6) | 9.796 (9.789 to 9.905) | 2279.9 (2220.7 to 2367.5) | 15.3 (15.3 to 15.5) |
| Present | 1,000 | 0 | serial | 0.105 (0.104 to 0.107) | 74.5 (69.6 to 75.8) | 65.1 (65.1 to 66.7) | 39.9 (38.1 to 40.3) | 1.087 (1.052 to 1.104) | 1468.6 (1423.0 to 1499.1) | 11.6 (11.5 to 11.6) |
| Present | 1,000 | 0 | bounded | 0.104 (0.103 to 0.114) | 69.4 (67.8 to 71.2) | 63.7 (62.8 to 64.2) | 38.3 (38.2 to 38.9) | 1.065 (1.039 to 1.070) | 1454.4 (1411.5 to 1476.5) | 11.7 (11.5 to 11.7) |

All 26 processes passed. Each destination and the unchanged source matched the deterministic manifest of paths, sizes and SHA-256 digests. The client also reopened the saved folder record and ledger, checked completion and rechecked each member. The 19,160 file transfers covered 19,619,840 bytes. Across these different cases, client wall times sum to 651.496 s and verified times to 654.192 s. The four campaign commands took 671.15 s, including fixture creation and teardown. These totals combine every workload and repetition.

The clock starts just before manager construction and stops at queue drain, including the cold job connection, listing, size checks, reads and local publication. Process launch, key import, fixture generation, initial trust setup, validation and teardown fall outside that timer. Verified time adds the saved-state check and independent destination manifest to wall time. The separate source rehash falls outside both figures. First file is the first observed completion. CPU covers all threads of the test client during the operation. Peak physical footprint covers process lifetime through the last sample, including setup. The server and relay are separate processes.

### Operations per process

| Listing | Files | RTT, ms | Build | STAT | Peak STAT | REALPATH | FSTAT | GET window | Peak files | Peak requests | Total requests |
|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Hidden | 33 | 150 | serial | 33 | 1 | 199 | 66 | 100 | 33 | 99 | 440 |
| Hidden | 33 | 150 | bounded | 33 | 32 | 199 | 66 | 100 | 33 | 99 | 440 |
| Hidden | 257 | 40 | serial | 257 | 1 | 1543 | 514 | 32 | 32 | 99 | 3352 |
| Hidden | 257 | 40 | bounded | 257 | 32 | 1543 | 514 | 32 | 32 | 157 | 3352 |
| Hidden | 1,000 | 150 | serial | 1000 | 1 | 6001 | 2000 | 100 | 100 | 300 | 13019 |
| Hidden | 1,000 | 150 | bounded | 1000 | 32 | 6001 | 2000 | 100 | 100 | 390 | 13019 |
| Present | 1,000 | 150 | serial | 0 | 0 | 4001 | 2000 | 100 | 100 | 301 | 10019 |
| Present | 1,000 | 150 | bounded | 0 | 0 | 4001 | 2000 | 100 | 100 | 301 | 10019 |
| Present | 1,000 | 0 | serial | 0 | 0 | 4001 | 2000 | 32 | 32 | 73, 75, 83 | 10019 |
| Present | 1,000 | 0 | bounded | 0 | 0 | 4001 | 2000 | 32 | 32 | 79, 80, 81 | 10019 |

Each of the six hidden-size downloads at 150 ms and 1,000 files made **1,000 extra STAT and 2,000 extra REALPATH calls** against the matching size-present control on that build. Across these comparisons the difference in total requests was 3,000. The GET path retained two handle-based FSTAT checks per file. Across all observations there were 7,160 successful STAT requests, 213,510 numbered operations, no failed or outstanding requests, balanced opens and closes, and no relay or teardown errors. EOF replies count as operations. SFTP operation counts exclude SSH negotiation and SFTP INIT.

Where a cell lists several numbers, these are the observed values. Peak STAT counts the concurrent STAT requests. The total request peak also includes path checks, directory operations, file reads and closes. The adaptive GET window is a separate limit. The CSV records the longest observed SFTP request in microseconds and the longest STAT duration separately. Main-actor delay is measured by a 16 ms probe in the client process. It can respond to the original listing, so use the comparison within a listing condition to isolate the worker change. The configured credit was 1 MiB throughout.

## Conditions and scope

31 December 2026. Apple M3 MacBook Air, 8 cores, 16 GiB, arm64, macOS 27.3.1 (26C91), Xcode 27.3 (27C47), Swift 6.4.4, Python 3.14.7 and OpenSSH 10.6p1. Each campaign used a disposable loopback-only OpenSSH fixture under a non-root account, with its generated host key pinned. Each operation used a fresh test process, TCP relay, connection, queue and destination. No competing browser, bandwidth cap, jitter, stalls, file-window override or cache flush. Request counters were enabled. The relay adds the specified round-trip delay to loopback traffic. These results cover the macOS Release client with synthetic flat folders and cold connections. iOS devices, real WAN links and servers that actually omit metadata remain untested.

The harness hides SIZE after decoding real READDIR replies in the benchmark-only branch of FolderTransferWorker. Both builds still receive ordinary OpenSSH listing bytes. A missing size requires two path checks and a STAT before admitting that file. The bounded worker earns overlap after a single successful check, then permits up to 32 independent names in one wave from a journal page. The original checks, quota accounting and file delivery remain in the path. This test covers successful transfers. Cancellation, recovery and error handling require separate regression tests.

| Lease | Slot | Held, s | Idle at start/end, % | 1-min load at start/end | Free at start/end, GiB | Exit |
|---|---|---:|---:|---:|---:|---:|
| probe | bench | 1.56 | 66.8 / 74.5 | 3.84 / 3.84 | 12.87 / 12.87 | 0 |
| serial | build | 206.54 | 74.3 / 51.6 | 3.71 / 9.81 | 12.87 / 11.86 | 0 |
| bounded | build | 70.38 | 65.4 / 78.2 | 6.09 / 8.46 | 11.73 / 11.69 | 0 |
| smoke | bench | 58.94 | 63.3 / 65.7 | 6.92 / 4.48 | 11.69 / 11.67 | 0 |
| missing150 | bench | 539.73 | 67.9 / 52.3 | 4.36 / 3.20 | 11.67 / 11.48 | 0 |
| listed150 | bench | 63.86 | 63.1 / 53.6 | 3.13 / 3.62 | 11.48 / 11.48 | 0 |
| listed0 | bench | 10.47 | 70.8 / 68.6 | 3.28 / 3.46 | 11.47 / 11.47 | 0 |

Each job took an exclusive lease capped at 1,200 s and started at or above 55% idle. AC power and no thermal or performance warnings were recorded at the boundaries. CPU idle fell below 55% at the end of serial, missing150, listed150. Shared-host work delayed the second build until CPU idle recovered. Sample-start one-minute load ranged from 3.07 to 6.92. All samples are retained in launch order. The load columns use the one-, five- and fifteen-minute averages reported by macOS.

## Build and fixture receipts

| Build | Clean evaluation commit | ARM64 test executable SHA-256 |
|---|---|---|
| serial | `b954f88f8200a2f18b8ae9e98a174285482f513b` | `14487dd1e428b37f3830de7b75d7c0a6b8e672b5a3963c03f1effa5dbf73a8ed` |
| bounded | `e30e89db96a1856dec59e7bf1904eb72113f5241` | `1b1fa05765293e28d7e9045e5fb68236a23854371a6c6c196e13805dd14b66b2` |

Each executable was built once in Release with testing and REMOTEFILES_SFTP_BENCHMARK enabled, two compiler jobs and forced resolved versions. The client and source lockfiles had the same SHA-256 `6d110644253c1fb55a0debba24c692aff2dcb1e6619eb91ba0375f32f5cb45bc`. The canonical digest of the nine sorted dependency pins was `dd2f02b30039e9057aab395dbc49581e4d13878c422031ecf0701c07951315d7`. All nine resolved checkout revisions matched. Both source deltas were empty. The five-script runner SHA-256 was `3f42cefe37c24140a279d03a1733ea834578a844c3b10d39371b2aafb7754345`. The binary Git diff between the two commits had SHA-256 `a57c8ad1fe2534e0e19f04cb24643250737b537f4c93ac740d8b9bba79a992f7`. The benchmark sources and runner were identical in both commits. The incremental bounded build reported four distinct warning messages, all present in the serial build. Each frozen executable and its build receipt were checked around every launch.

| Fixture | SHA-256 of the deterministic manifest |
|---|---|
| 33 × 1,024 B | `c552807e6bb87686acef119db23e4612c126df0a1788f2276e8f70f390bae1eb` |
| 257 × 1,024 B | `0bb50b6975bf81bd9348385b70b225afe3acd9f11dcfce540f0edcbca16cb267` |
| 1,000 × 1,024 B | `f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a` |

| Campaign | Rows | Raw JSONL SHA-256 |
|---|---:|---|
| smoke | 8 | `2de66ce5255cbf647e740431150a634fefcce680f808f279d71aef5a97a163c1` |
| missing150 | 6 | `445d6a1237cb6d2b02afd4b4863b993c24e464064d34da2b82b81ecc042a5bfb` |
| listed150 | 6 | `7b5303d7ea05aad6f621a5fa46238d1781b8576fd76539040b94eae4d14a4ff3` |
| listed0 | 6 | `1d57839952bc05086903368f1d6aa22873436fcb5ae93ceac39ba06e43fb7193` |

### Reproduce

Start from a clean isolated checkout at the serial commit, with an empty private output directory named by LAB. Run each build under a separate exclusive build lease. Switch the same checkout to the bounded commit before the second build and keep it there for all four independent benchmark leases. Use unused, unprivileged loopback ports. The benchmark script starts and removes its own OpenSSH fixture. Stop on any build or verification failure, and run the larger masked case only after the smoke data pass validation.

```sh
set -eu
umask 077
test -d "$LAB"
test -z "$(git status --porcelain)"
test "$(git rev-parse HEAD)" = b954f88f8200a2f18b8ae9e98a174285482f513b
python3 -B scripts/benchmark_avalanche.py build "$LAB/serial"
git switch --detach e30e89db96a1856dec59e7bf1904eb72113f5241
test -z "$(git status --porcelain)"
test "$(git rev-parse HEAD)" = e30e89db96a1856dec59e7bf1904eb72113f5241
python3 -B scripts/benchmark_avalanche.py build "$LAB/bounded"
python3 -B scripts/benchmark_avalanche.py run \
  --arm "serial=$LAB/serial" --arm "bounded=$LAB/bounded" \
  --omit-listed-sizes \
  --case folderget:33:1024:wide:150:cold \
  --case folderget:257:1024:wide:40:cold \
  --runs 2 --port 36844 --output "$LAB/smoke.jsonl"
python3 -B scripts/benchmark_avalanche.py run \
  --arm "serial=$LAB/serial" --arm "bounded=$LAB/bounded" \
  --omit-listed-sizes \
  --case folderget:1000:1024:wide:150:cold \
  --runs 3 --port 36846 --output "$LAB/missing150.jsonl"
python3 -B scripts/benchmark_avalanche.py run \
  --arm "serial=$LAB/serial" --arm "bounded=$LAB/bounded" \
  --case folderget:1000:1024:wide:150:cold \
  --runs 3 --port 36848 --output "$LAB/listed150.jsonl"
python3 -B scripts/benchmark_avalanche.py run \
  --arm "serial=$LAB/serial" --arm "bounded=$LAB/bounded" \
  --case folderget:1000:1024:wide:0:cold \
  --runs 3 --port 36850 --output "$LAB/listed0.jsonl"
```

## Portable measurements

CSV SHA-256 `69107cda70635987b2f90df41bf22b4931b3250c0319a1b7acbaddc5042a2937` including its final line feed. Each row represents one process. The sample digest covers the original JSONL line without its final line feed. Private logs, generated identities, machine names, campaign identifiers and local paths are omitted. The per-sample manifest and timing columns remain at source precision. The `load1`, `load5` and `load15` columns are the load averages at launch. Wire totals count encrypted stream bytes, including setup and protocol framing, through the settled snapshot. They exclude IP and TCP headers.

<details>
<summary>All 26 observations in launch order</summary>

```csv
study,files,rttMS,omitted,run,position,arm,startUTC,load1,load5,load15,wallMS,verifiedMS,stateMS,destinationMS,rehashMS,firstMS,lastMS,discoveryMS,sourceConnectMS,captureMS,cpuMS,mainThreadMS,maxMainDelayMS,logicalWriteBytes,peakFootprintBytes,bytes,width,credit,peakFiles,parentSaves,journalCommits,journalChanges,parentBytes,STAT,okSTAT,peakSTAT,REALPATH,okREALPATH,OPEN,OPENDIR,CLOSE,FSTAT,READ,READDIR,maxLatencyUS,maxSTATLatencyUS,requests,peakRequests,meanRequests,left,failed,connections,channels,uploadWireBytes,downloadWireBytes,relayErrors,teardownErrors,verified,manifestSHA256,sampleSHA256
smoke,33,150,1,1,1,serial,2026-12-31T14:26:31.907339+00:00,6.923828125,7.39794921875,6.9462890625,7521.3373329999995,7540.192874934826,13.410334,5.4452079348266125,1.1082919081673026,7340.700042,7521.199458,1619.623042,639.4220590591431,7521.543208,736.217,170.26725,3.573708,1142880,10666680,33792,100,1048576,33,4,7,102,3613,33,33,1,199,199,33,1,34,66,66,8,163037,155327,440,99,9.004314690097836,0,0,1,2,46029,94210,0,0,1,c552807e6bb87686acef119db23e4612c126df0a1788f2276e8f70f390bae1eb,a5979ad04151902921f1614c07501c048590dc246194d3a24213177114fee76d
smoke,33,150,1,1,2,bounded,2026-12-31T14:26:40.226608+00:00,6.40673828125,7.26953125,6.9052734375,2722.583917,2736.6762919467583,10.047875,4.044499946758151,0.7209160830825567,2539.555584,2722.498417,1599.754875,636.9220018386841,2722.778875,327.229,62.018291,1.283417,999520,11092664,33792,100,1048576,33,4,7,102,3613,33,33,32,199,199,33,1,34,66,66,8,159271,153370,440,99,24.86323058459898,0,0,1,2,46029,93758,0,0,1,c552807e6bb87686acef119db23e4612c126df0a1788f2276e8f70f390bae1eb,d0ea3439d0034468c576e62a4cfa0df9dcc36f5800afa4975348c5a346ba610f
smoke,33,150,1,2,1,bounded,2026-12-31T14:26:43.625852+00:00,6.40673828125,7.26953125,6.9052734375,2741.876459,2756.336501072326,10.28775,4.172292072325945,0.7324590114876628,2559.467584,2741.718959,1616.361542,634.7019672393799,2742.033417,360.87100000000004,66.519,1.184542,1065056,10666632,33792,100,1048576,33,4,7,102,3613,33,33,32,199,199,33,1,34,66,66,8,163496,155933,440,99,24.788120224429782,0,0,1,2,46029,94214,0,0,1,c552807e6bb87686acef119db23e4612c126df0a1788f2276e8f70f390bae1eb,a4b49dac679b03a4b3618fe71dcf8542e64a24c34bd48f36f2faf550ee9018c5
smoke,33,150,1,2,2,serial,2026-12-31T14:26:46.698467+00:00,6.1337890625,7.1982421875,6.88232421875,7505.975375000001,7520.123250070606,9.854417,4.293458070605993,0.7365409983322024,7325.3605,7505.86625,1610.513833,633.3209276199341,7506.069708,762.1500000000001,170.940041,6.215125,1093728,10830496,33792,100,1048576,33,4,7,102,3613,33,33,1,199,199,33,1,34,66,66,8,161985,155158,440,99,9.038780165828964,0,0,1,2,46029,93710,0,0,1,c552807e6bb87686acef119db23e4612c126df0a1788f2276e8f70f390bae1eb,df595c6a8876cd59344688b4f59bd76aa35f9ded6332853a8d97d365ead0e60a
smoke,257,40,1,1,1,serial,2026-12-31T14:26:54.567806+00:00,5.72265625,7.09521484375,6.84765625,13545.503667,13581.61187593289,20.655917,15.452291932888329,12.184084043838084,4998.534583000001,13499.649958000002,4765.372292,188.25697898864746,13545.582667,1757.431,338.088583,1.298958,6013156,11633312,263168,32,1048576,32,4,18,774,3619,257,257,1,1543,1543,257,1,258,514,514,8,77594,45345,3352,99,10.807412098753389,0,0,1,2,337453,696474,0,0,1,0bb50b6975bf81bd9348385b70b225afe3acd9f11dcfce540f0edcbca16cb267,bc4dedd9aa01b14eda77ea2ae4ee2460be10d6c9e83bc05108557bbddc8688dc
smoke,257,40,1,1,2,bounded,2026-12-31T14:27:08.364802+00:00,5.18603515625,6.91015625,6.78564453125,2898.011708,2932.592916946195,16.975292,17.605916946195066,10.63575001899153,905.345833,2851.847333,675.324458,188.90392780303955,2898.094167,763.754,54.962541,1.399375,5959908,11747976,263168,32,1048576,32,4,18,774,3619,257,257,32,1543,1543,257,1,258,514,514,8,74792,45892,3352,157,50.396180932653586,0,0,1,2,337453,699798,0,0,1,0bb50b6975bf81bd9348385b70b225afe3acd9f11dcfce540f0edcbca16cb267,843d4ca2bdf0df8ea8ca70f133d121f03c2e62978a01dc1a5f40a095e5b8aa57
smoke,257,40,1,2,1,bounded,2026-12-31T14:27:11.513195+00:00,5.1708984375,6.87841796875,6.77490234375,2908.727875,2943.112791105728,15.791958,18.59295810572803,11.829332914203405,920.454584,2863.211875,685.173125,189.5819902420044,2908.780917,726.408,54.105375,2.197459,5677284,11862712,263168,32,1048576,32,4,18,774,3619,257,257,32,1543,1543,257,1,258,514,514,8,77552,44920,3352,157,50.28599615224992,0,0,1,2,337453,697534,0,0,1,0bb50b6975bf81bd9348385b70b225afe3acd9f11dcfce540f0edcbca16cb267,d3b54beeac92309cbd006bc754259afa284527d90df985249052b7ccf74162b9
smoke,257,40,1,2,2,serial,2026-12-31T14:27:14.675437+00:00,5.1708984375,6.87841796875,6.77490234375,13636.133959,13674.787084921627,20.086792,18.56633392162621,10.613000020384789,5023.530292,13590.656625,4790.090208999999,188.46499919891357,13636.218125,1995.035,378.617875,2.672334,5964004,11469496,263168,32,1048576,32,4,18,774,3619,257,257,1,1543,1543,257,1,258,514,514,8,78584,45181,3352,99,10.772753680925737,0,0,1,2,337453,699370,0,0,1,0bb50b6975bf81bd9348385b70b225afe3acd9f11dcfce540f0edcbca16cb267,e773fee1305a2afb7077e07e0b0061a18de14c0dc3b5717eadcbd95549a1f60c
missing150,1000,150,1,1,1,serial,2026-12-31T14:27:43.247672+00:00,4.36083984375,6.50927734375,6.64306640625,162451.99429099998,162592.0428750328,85.620042,54.42854203283787,33.58795796521008,17370.249750000003,162451.89870800002,1793.800666,635.6379985809326,162452.08458300002,17140.502999999997,4368.302916,13.169625,23544492,15663776,1024000,100,1048576,100,4,56,3003,3629,1000,1000,1,6001,6001,1000,1,1001,2000,2000,16,225843,157620,13019,300,12.29330537755984,0,0,1,2,1304537,2728686,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,0e6ddc03b4465a0749aa151f336ec9f05c9fdfad71018b9f14624b555928623d
missing150,1000,150,1,1,2,bounded,2026-12-31T14:30:26.175289+00:00,3.6318359375,5.2412109375,6.0849609375,13578.625083,13699.903375012627,63.940834,57.337458012625575,34.506916999816895,3013.83375,13578.513916,1786.61125,629.0889978408813,13578.724291,2964.573,299.493916,2.232333,22921900,17515192,1024000,100,1048576,100,4,56,3003,3629,1000,1000,32,6001,6001,1000,1,1001,2000,2000,16,223095,158852,13019,390,147.30025443742915,0,0,1,2,1304537,2715958,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,b6cec1c5aaf3c4979e99a79763942e7ed0dd01bcbbdd6d3dfbc0dbd9fffa632a
missing150,1000,150,1,2,1,bounded,2026-12-31T14:30:40.229390+00:00,3.47314453125,5.12939453125,6.0302734375,13654.084541,13777.212791000395,66.013625,57.11462500039488,34.332375042140484,3020.10575,13653.957916,1795.455791,625.8140802383423,13654.200542,2817.846,274.42025,2.074375,22721196,17285840,1024000,100,1048576,100,4,56,3003,3629,1000,1000,32,6001,6001,1000,1,1001,2000,2000,16,225665,158235,13019,390,146.32054039740643,0,0,1,2,1304537,2717794,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,b42847adcaebdd0bd1f2187d2474ae6b20d9ce61a8cad1946b4301ffcb82818b
missing150,1000,150,1,2,2,serial,2026-12-31T14:30:54.351911+00:00,4.69384765625,5.32470703125,6.087890625,162597.724917,162761.00983300147,70.895416,92.38950000144541,113.79904195200652,17385.614833,162597.62366699998,1796.809583,635.5600357055664,162597.825458,17810.341,4537.344708,6.575042,22688428,15090336,1024000,100,1048576,100,4,56,3003,3629,1000,1000,1,6001,6001,1000,1,1001,2000,2000,16,223120,161080,13019,300,12.30924259511077,0,0,1,2,1304537,2731334,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,edc2cabedf7df4174e000b746061b6cda04d3119f70e14ebb799208456c44cbf
missing150,1000,150,1,3,1,serial,2026-12-31T14:33:37.523266+00:00,4.84228515625,4.87939453125,5.744140625,162393.33625000002,162579.1486670577,66.43825,119.37416705768555,143.55216594412923,17360.944583,162391.96012499998,1801.153541,634.5350742340088,162393.387875,16200.334,4149.951959,12.842666,22737580,15303352,1024000,100,1048576,100,4,56,3003,3629,1000,1000,1,6001,6001,1000,1,1001,2000,2000,16,225782,159321,13019,300,12.316795838631062,0,0,1,2,1304537,2739110,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,5e6dda4d5e77357ac3e0a075bc1f2792598bc2514612b015ab0b3c423717fc0d
missing150,1000,150,1,3,2,bounded,2026-12-31T14:36:20.582117+00:00,3.06689453125,4.1044921875,5.26806640625,19436.783875,19598.806707972024,90.062833,71.95999997202307,46.9505829969421,2994.780667,19436.651041999998,1780.210834,626.8210411071777,19436.923042,3379.833,389.276791,3.933667,22205100,16876216,1024000,100,1048576,100,4,56,3003,3629,1000,1000,32,6001,6001,1000,1,1001,2000,2000,16,225688,157198,13019,390,102.90063636503439,0,0,1,2,1304537,2723158,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,eef38e49413aea47195831118a17ada3260b1253af1a7f62f948c77f0aac70e7
listed150,1000,150,0,1,1,serial,2026-12-31T14:37:20.410714+00:00,3.2822265625,3.96337890625,5.1337890625,9727.498540999999,9863.777957979253,75.711875,60.56754197925329,39.536832948215306,2251.153166,9727.345208,1812.078125,639.4189596176147,9727.724375,2336.092,181.461292,4.559208,22069932,16417488,1024000,100,1048576,100,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,229582,0,10019,301,157.51644402445356,0,0,1,2,924537,2260566,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,97b01639d11d8c1879cb01be8d9ef01191757533684c03a8f983589bae522b29
listed150,1000,150,0,1,2,bounded,2026-12-31T14:37:30.678635+00:00,4.13525390625,4.1279296875,5.17822265625,9658.895625,9788.655667050272,72.964209,56.79583305027336,39.596375077962875,2242.422334,9658.8065,1806.878375,633.4830522537231,9659.056708999999,2220.669,168.820042,2.999458,22454956,15991480,1024000,100,1048576,100,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,227848,0,10019,301,158.82720696427378,0,0,1,2,924537,2247610,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,bc22da0620d6c175e5af2fe70cf489f94e8487fe82224040b29c23cf37c184fa
listed150,1000,150,0,2,1,bounded,2026-12-31T14:37:40.816728+00:00,4.107421875,4.123046875,5.16357421875,9670.681625,9795.76804202189,66.860542,58.225875021889806,34.561125095933676,2253.1495,9670.543249999999,1809.250459,638.152003288269,9670.799332999999,2279.941,191.551625,1.315958,22221484,16089808,1024000,100,1048576,100,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,226092,0,10019,301,158.51379314314227,0,0,1,2,924537,2247926,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,5835d6118b9cca863dcb728f5345a40bef0a173b64a0510734752ed2be65c85a
listed150,1000,150,0,2,2,serial,2026-12-31T14:37:50.955114+00:00,4.01025390625,4.1015625,5.14404296875,9710.756540999999,9842.435040934455,71.104916,60.57358393445611,42.81875002197921,2250.0615,9710.712666,1814.758291,637.7379894256592,9710.850542,1922.7859999999998,162.063958,1.729833,22643372,15844048,1024000,100,1048576,100,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,228563,0,10019,301,158.35194902333407,0,0,1,2,924537,2252770,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,b77df4fa573d49d0c3ff7c39331d9fcfe8ccb7fbd917b0e4b4988a218d8b9730
listed150,1000,150,0,3,1,serial,2026-12-31T14:38:01.171343+00:00,3.86083984375,4.06494140625,5.11865234375,9761.054124999999,9884.38216700806,65.597042,57.73100000806153,33.62879203632474,2246.541083,9760.918541,1808.975916,637.734055519104,9761.216875,2456.286,209.119917,1.81375,22565548,16171728,1024000,100,1048576,100,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,227267,0,10019,301,157.09010860390293,0,0,1,2,924537,2256486,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,6e5cbb70b998ed7e89a440d79d91623e25303b0f0e9b44051d4427f572e875d2
listed150,1000,150,0,3,2,bounded,2026-12-31T14:38:11.414513+00:00,3.814453125,4.0458984375,5.09912109375,9772.453084,9905.166667037365,74.374833,58.33875003736466,34.979332936927676,2255.489209,9772.350584,1813.113209,640.9900188446045,9772.592041999998,2367.475,200.5005,1.582709,22479532,16253624,1024000,100,1048576,100,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,226430,0,10019,301,157.10909822096514,0,0,1,2,924537,2248678,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,d60b389b0ff43ebcd17662d5e4cb6b7f32a42e50f5e8112779bafb23b8309fca
listed0,1000,0,0,1,1,serial,2026-12-31T14:39:00.959345+00:00,3.41552734375,3.8857421875,4.9775390625,945.976584,1087.1712929537127,74.507417,66.6872919537127,40.269749937579036,106.66825,945.912667,225.568042,27.474045753479004,946.089084,1468.5790000000002,16.093708,1.25925,21639852,12059272,1024000,32,1048576,32,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,101331,0,10019,75,7.957917628822362,0,0,1,2,924537,2214882,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,9166c8cea8635f1514ad8e83320fa53d1656925b8c0e5a31cbfa30bae0767140
listed0,1000,0,0,1,2,bounded,2026-12-31T14:39:02.359309+00:00,3.41552734375,3.8857421875,4.9775390625,936.874625,1070.4302919897511,69.378625,64.17704198975116,38.878625025972724,113.504167,936.775333,233.326125,28.163909912109375,936.976958,1476.541,16.862625,1.160584,21602988,12305056,1024000,32,1048576,32,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,104145,0,10019,81,6.984538887668143,0,0,1,2,924537,2224294,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,e8d11c497a0f95f70abe048510e62be64e6c4e78dd0a275dfae585659ef5f71b
listed0,1000,0,0,2,1,bounded,2026-12-31T14:39:03.721688+00:00,3.41552734375,3.8857421875,4.9775390625,907.509875,1039.0620000425724,67.846375,63.70575004257262,38.244166993536055,103.419291,907.466041,219.19575,26.431918144226074,907.592458,1411.478,14.689791,1.132958,21578412,12255928,1024000,32,1048576,32,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,100407,0,10019,80,7.930647656395576,0,0,1,2,924537,2218674,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,04aaa94b28ba8906f99006b104c2f2e913c236520f28e01e1a4aacdae43f9c68
listed0,1000,0,0,2,2,serial,2026-12-31T14:39:05.044176+00:00,3.41552734375,3.8857421875,4.9775390625,969.672833,1104.4303739770683,69.628,65.12954097706825,39.90795905701816,104.656083,969.628208,231.266,27.40490436553955,969.757959,1499.131,16.872875,1.141292,22033068,12141240,1024000,32,1048576,32,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,103735,0,10019,73,7.939666726674424,0,0,1,2,924537,2208486,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,386ecccca5c32a981b5f8865092959b271282710a793b1899a81b160b366087a
listed0,1000,0,0,3,1,serial,2026-12-31T14:39:06.436189+00:00,3.4619140625,3.88720703125,4.9716796875,910.663625,1051.585833009276,75.837208,65.08500000927597,38.12829207163304,104.289291,910.628416,220.171291,24.66607093811035,910.735459,1422.99,15.07525,1.120792,21656236,12124832,1024000,32,1048576,32,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,99612,0,10019,83,7.72592735954953,0,0,1,2,924537,2223382,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,edcc2520692de0fcd2b08cfa41bdc4b53246e0674419891b4c64f2649bd2efb6
listed0,1000,0,0,3,2,bounded,2026-12-31T14:39:07.773890+00:00,3.4619140625,3.88720703125,4.9716796875,931.192834,1065.1790420793677,71.231625,62.754583079367876,38.34216599352658,103.714917,931.114084,221.697542,25.483012199401855,931.264959,1454.375,16.247958,1.171416,21537452,12108448,1024000,32,1048576,32,4,56,3003,3633,0,0,0,4001,4001,1000,1,1001,2000,2000,16,99869,0,10019,79,7.653994635054232,0,0,1,2,924537,2217466,0,0,1,f0f60635bdc66bff3b223ff9acd3ce65993b8f1c0deab274fec8dc6f13bb6f0a,1d085cb54f392ed53616b0d57ab54c53e3f3acbfd34202c9a0f3998fde37ac4b
```

</details>

### Independent calculation

Save this Python snippet separately and pass the Markdown file as its only argument. It checks the CSV digest, regenerates the expected fixture hashes, validates matched order and request accounting, then prints median, minimum and maximum for serial seconds, bounded seconds, paired seconds saved and paired ratios. The raw-line digests link these rows to the private logs. Only the original harness can repeat the live destination and saved-state checks.

<details>
<summary>Python 3 verification script</summary>

```python
"""Recalculate the paired measurements from the published Markdown alone."""
import csv, hashlib, io, json, math, pathlib, statistics, sys
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
table = text.split("\n```csv\n", 1)[1].split("```", 1)[0]
sha = lambda b: hashlib.sha256(b).hexdigest()
assert "CSV SHA-256 `" + sha(table.encode()) + "`" in text
rows = list(csv.DictReader(io.StringIO(table)))
assert len(rows) == len({r["sampleSHA256"] for r in rows}) == 26
assert len({r["startUTC"] for r in rows}) == 26
def manifest(n):
    files = {}
    for i in range(n):
        stem = {1: "東京 notes", 2: ".hidden"}.get(i % 32, "file")
        name = f"{stem}-{i:05d}.bin"
        head = ((40503*i+97) & 65535).to_bytes(2, "little")
        seed = name.encode() + b"\0" + (2).to_bytes(8, "little")
        files[name] = [1024, sha(head + hashlib.shake_256(seed).digest(1022))]
    return sha(json.dumps(files, sort_keys=True).encode())
def stats(x):
    return [round(f, 6) for f in (statistics.median(x), min(x), max(x))]
cases = [("smoke",33,150,2,1), ("smoke",257,40,2,1), ("missing150",1000,150,3,1),
         ("listed150",1000,150,3,0), ("listed0",1000,0,3,0)]
matched = {}
for label,n,rtt,reps,mask in cases:
    rr = [r for r in rows if r["study"] == label and int(r["files"]) == n]
    assert len(rr) == 2*reps
    digest = manifest(n)
    values = {"serial": [], "bounded": []}
    for i,r in enumerate(rr):
        run = i//2 + 1
        arm = ("serial","bounded","bounded","serial")[i % 4]
        assert (int(r["run"]),int(r["position"]),r["arm"]) == (run,i%2+1,arm)
        assert int(r["omitted"]) == mask and int(r["rttMS"]) == rtt
        assert r["manifestSHA256"] == digest and int(r["bytes"]) == 1024*n
        assert int(r["verified"]) == 1 and int(r["STAT"]) == int(r["okSTAT"]) == mask*n
        assert int(r["peakSTAT"]) <= (1 if arm == "serial" else 32)
        assert int(r["OPEN"]) == n and int(r["OPENDIR"]) == 1 and int(r["CLOSE"]) == n+1
        assert int(r["FSTAT"]) == 2*n and int(r["REALPATH"]) == int(r["okREALPATH"])
        assert all(int(r[k]) == 0 for k in ("failed","left","relayErrors","teardownErrors"))
        assert int(r["requests"]) == sum(int(r[k]) for k in ("CLOSE","OPEN","OPENDIR","READ","READDIR","REALPATH","FSTAT","STAT"))
        total = sum(float(r[k]) for k in ("wallMS","stateMS","destinationMS"))
        assert math.isclose(total, float(r["verifiedMS"]), rel_tol=0, abs_tol=1e-6)
        values[arm].append(float(r["wallMS"])/1000)
        if n == 1000 and rtt == 150:
            matched[mask,arm,run] = r
    a,b = values["serial"],values["bounded"]
    print(label,n,rtt,stats(a),stats(b),stats([x-y for x,y in zip(a,b)]),stats([x/y for x,y in zip(a,b)]))
for arm in ("serial","bounded"):
    for run in (1,2,3):
        m,c = matched[1,arm,run],matched[0,arm,run]
        assert m["manifestSHA256"] == c["manifestSHA256"]
        assert int(m["STAT"]) - int(c["STAT"]) == 1000
        assert int(m["REALPATH"]) - int(c["REALPATH"]) == 2000
assert sum(int(r["files"]) for r in rows) == 19160
assert sum(int(r["STAT"]) for r in rows) == 7160
```

</details>
