# SFTP transfers with guest TCP frame loss

The candidate finished all six upload batches sooner. The first file finished later in five of those pairs, and peak memory rose by about 1 MiB. Downloads finished sooner in all three control pairs and in two of three pairs at the 1% loss target.

[All 24 sanitised samples](guest.csv) cover two [disposable QEMU guest campaigns](../../../Tests/LinuxSearchAcceptance/QEMU_PACKET_LOSS.md) after the relay cleanup. Both clients were frozen Release builds. The candidate (`ef136774c513`) used an earlier queue implementation than the pending production changes. The raw build was `178ed10142aa`. The earlier `guest-ordinary9` pilot used the previous relay and logged callback exceptions. Its observations are excluded from the CSV and tables.

Each sample transferred 100 files of 8,192 bytes with 40 ms added RTT, a 20 Mbit/s cap per direction and seed 19. Each started a fresh client without an SSH warm-up or browser. Filesystem caches were uncontrolled. The two targets used separate guest boots. Pair only within a boot, direction and run number.

## Batch completion

Times and speed-ups show the median and range of three observations. Both directions ran raw then candidate, candidate then raw, raw then candidate. Each speed-up divides raw wall time by candidate wall time for the same run. A win means the candidate drained the batch sooner.

| Target | Direction | Raw wall s | Candidate wall s | Paired speed-up | Wins |
| ---: | --- | ---: | ---: | ---: | ---: |
| 0% | Download | 3.080 (3.032–3.139) | 2.926 (2.848–3.050) | 1.053× (1.029–1.065) | 3/3 |
| 1% | Download | 4.274 (3.826–5.041) | 3.798 (3.440–4.022) | 1.242× (0.951–1.327) | 2/3 |
| 0% | Upload | 28.192 (28.163–28.671) | 3.218 (3.127–5.238) | 8.751× (5.474–9.016) | 3/3 |
| 1% | Upload | 48.729 (47.550–51.348) | 8.058 (7.275–8.473) | 6.047× (5.612–7.058) | 3/3 |

At the 1% target, candidate download wall time changed by +196, −834 and −1,243 ms in run order. The first download finished sooner in every pair across both campaigns. Three pairs per condition on one virtualised path provide little evidence about other links or the effect of loss across boots.

## Latency, resources and verification

The first three metrics show median paired changes, candidate minus raw. First completion is the first file the client observed finishing. CPU measures client process time. Peak footprint includes setup. The last two columns show arm medians. Verified time adds saved-state and destination checks to wall time. Guest readback runs outside wall time as part of the destination check. The source recheck is separate.

| Target | Direction | First completion ms | CPU ms | Peak MiB | Guest readback ms, raw → candidate | Verified s, raw → candidate |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 0% | Download | −142 | −166 | −0.156 | 521 → 519 | 3.645 → 3.499 |
| 1% | Download | −96 | −230 | −0.297 | 497 → 530 | 4.803 → 4.357 |
| 0% | Upload | +66 | −1,827 | +0.938 | 587 → 522 | 28.831 → 3.759 |
| 1% | Upload | +486 | −3,427 | +1.125 | 516 → 514 | 49.280 → 8.594 |

All 24 samples passed source, destination and saved-state checks. Both launchers reported `noisy=false` and exited successfully without callback exceptions or pending-task warnings. One sample exceeded the reporter's one-minute load threshold of 10. The third candidate control upload started at 10.019 and finished in 3.127 s. It remains in the results.

The relay recorded no warm-up or in-window errors. It recorded **four errors after SETTLED**, one on each raw control upload and one on the first raw upload at the 1% target. The CSV preserves them as `shutdownErrors`.

## Observed impairment

The control dropped 0 of 29,463 matched frames. At the 1% target the filter dropped 286 of 29,030 matched frames (0.9852%), including 183 carrying data. Observed loss per sample ranged from 0.925% to 1.047%. The filter saw 114 later forwarded matches for dropped data ranges. Resegmentation and the bounded tracker can hide repetitions.

The `qemuGuestTCP` filter observes only the virtual guest leg, over the whole client process including setup and teardown. QEMU terminates host TCP. The relay counts encrypted stream bytes from READY to SETTLED and applies the rate cap without additional RTT. Verification runs outside both intervals. Equal seeds reproduce draw positions, while traffic order and packetisation can vary.

In each direction the reporter subtracts dropped bytes and at least 54 bytes of Ethernet, IPv4 and TCP headers per forwarded frame. The remaining capacity must cover the relay's encrypted stream in that direction, including SSH overhead. This check can reject crossed download and upload evidence, but cannot identify individual connections.

**These 24 samples predate independent connection counts.** The recorded `network.connections` covers only READY to SETTLED. A warm client can reuse a connection opened earlier. Where available, the reporter checks the filter's `guestPackets.initial_connections` against the relay's `network.lifetimeConnections` for each sample. The Markdown summary states whether that check was possible. The CSV keeps its existing columns.

## Reproduce the report

The runner digest starts with `94070e3c47b7bcc7` and the package-lock digest with `6d110644253c1fb5`. The host used an Apple M2, macOS 27.3.1 and Xcode 27.3. QEMU 11.2.0 ran Ubuntu 24.04 with OpenSSH 9.6p1.

For a new measurement, follow the [guest guide](../../../Tests/LinuxSearchAcceptance/QEMU_PACKET_LOSS.md) once per target with separate output files. To replay the retained data offline, set `EVIDENCE` to the private JSONL directory. Run from the repository root with Python 3.9+ and matching package pins. The commands compare the regenerated CSV with the published file and save both paired summaries in a new directory.

```sh
(
  set -eu
  OUT=$(mktemp -d)
  python3 -B scripts/avalanche_report.py csv --guest --runs 3 \
    "$EVIDENCE/guest-relay14-loss-0.jsonl" "$EVIDENCE/guest-relay14-loss-1.jsonl" > "$OUT/guest.csv"
  cmp "$OUT/guest.csv" docs/benchmarks/avalanche/guest.csv
  for loss in 0 1; do
    python3 -B scripts/avalanche_report.py summary --guest --runs 3 --pair raw candidate \
      "$EVIDENCE/guest-relay14-loss-$loss.jsonl" > "$OUT/guest-$loss.md"
  done
  printf '%s\n' "$OUT"
)
```

The guest format requires both arms, the recorded plan, enabled counters, matching profiles and drained frame queues. The reporter rejects a nonzero loss target without observed drops. Keep the original record and investigate the whole campaign if that happens. Check launcher status and warnings separately. Use public series filenames and arm labels because the report retains them.
