"""Run with python3 -B -m unittest discover -s scripts -p test_avalanche_report.py."""
from contextlib import redirect_stderr, redirect_stdout
import csv
import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest

import avalanche_report as report
import benchmark_avalanche as bench


PINS = bench.sha256(bench.ROOT / "Package.resolved")
HEADER = """series order run arm case mbit jitterMS browse load1 revision executable manifest wallMS verifiedMS
stateCheckMS verifyMS firstMS enqueuedMS preparedMS discoveredMS filesPerSecond payloadBytes payloadMbit
clientBytes serverBytes requests meanOutstanding maxOutstanding filesActive peakReadAllowance queueSaves
queueSaveMS journalCommits journalChanges parentSaves mainMS cpuMS peakMiB diskWriteMB energyJ
peakMainLatenessMS ticksLate16ms browserSamples browserP95MS browserTailMS shutdownErrors""".split()


def fixture(label="base", run=1, position=1, wall=100, spec="selection:2:64:wide:0:cold"):
    case = bench.Case.parse(spec)
    payload = case.payload()
    digest = "a" if label == "base" else "b"
    operations = {name: dict(count=2, failed=0, eof=0, outstanding=0, totalLatencyUS=2000,
                             latencyHistogram=[0, 2]) for name in ("OPEN", "READ", "CLOSE")}
    empty = dict(saves=0, writes=0, totalNS=0, inFlight=0, encodingFailures=0, writeFailures=0,
                 fallbackWrites=0, fallbackFailures=0)
    return dict(
        label=label, position=position, run=run, case=spec, schema=3, verified=True, campaign="private-campaign",
        started=f"private-{spec}-{run}-{position}", load=[10, 5, 1], runnerSHA256="1" * 64, manifestSHA256="2" * 64,
        environment=dict(machine="private-machine", os="private-os", sshd="private-server", xcode="private-xcode"),
        build=dict(schema=3, dirty=False, revision=digest * 40, binarySHA256=digest * 64, pinsSHA256=PINS,
                   sourceDeltaSHA256=hashlib.sha256().hexdigest(), flags=bench.FLAGS, swift="private-compiler"),
        link=dict(browse=False, idleBrowser=False, counters=True, mbit=0, jitterMS=0, seed=0, stallMS=0, stallEveryBytes=0),
        settings=dict(width=2, credit=256, adaptive=0),
        network=dict(complete=True, errors=0, warmupErrors=0, teardownErrors=0, activeAtExit=0,
                     client_to_server_bytes=300, server_to_client_bytes=payload + 272),
        times=dict(firstMS=10, lastMS=wall - 1, wallMS=wall, stateCheckMS=2, requestCaptureMS=wall,
                   enqueuedMS=5, preparedMS=1, discoveredMS=2, lastBatchPeakFiles=2, lastBatchPeakReadBytes=130),
        payloadBytes=payload, filesPerSecond=case.count * 1000 / wall, payloadMbit=payload * .008 / wall,
        overheadBytes=572, verifiedMS=wall + 5, verifyMS=3, sourceCheckMS=8,
        requests=dict(total=6, outstanding=0, maximumOutstanding=2, operations=operations, latencyBucketUpperBoundsUS=[50]),
        requestsPerFile=6 / case.count, meanOutstanding=6 / wall, requestScope="transfer",
        persistence=dict(downloads=dict(empty, writes=1, saves=1, totalNS=1234567), transfers=empty),
        resources=dict(cpuMS=40, mainThreadCPUMS=20, processPeakFootprintBytes=11 << 20, diskWriteBytes=2500000,
                       maxMainDelayMS=24, mainTicksOver16msLate=1, processEnergyJ=.5),
        browseStarts=0, browseCompletions=0, browseMS=[], metadata="/private/home/account",
    )


def folder_fixture(mode, shape, width=32):
    # Build the raw receipt independently of the runner's enabled modes.
    row = fixture(f"trial@{width}:1048576", spec="selection:2:1024:wide:150:cold")
    row.update(case=f"{mode}:2:1024:{shape}:150:cold", settings=dict(width=width, credit=1048576),
               folder=dict(peakFiles=1, journalCommits=2, journalChanges=5, parentSaves=3, parentBytes=100))
    row["persistence"]["downloads"] = row["persistence"]["transfers"].copy()
    row["times"].update(lastBatchPeakFiles=1, lastBatchPeakReadBytes=1025)
    if mode == "folderput":
        net = row["network"]
        net["client_to_server_bytes"], net["server_to_client_bytes"] = (
            net["server_to_client_bytes"], net["client_to_server_bytes"])
        operations = row["requests"]["operations"]
        operations["WRITE"] = operations.pop("READ")
    return row


def paired(spec="selection:2:64:wide:0:cold"):
    # Median of paired changes is zero, while subtracting arm medians gives -100.
    walls = {"base": [100, 400, 300], "trial": [200, 100, 300]}
    rows = []
    for run, order in enumerate((("base", "trial"), ("trial", "base"), ("base", "trial")), 1):
        for position, arm in enumerate(order, 1):
            row = fixture(arm, run, position, walls[arm][run - 1], spec)
            if arm == "trial":
                row["settings"].update(width=4, credit=512, adaptive=1)
                row["resources"].update(cpuMS=60, processPeakFootprintBytes=12 << 20)
            rows.append(row)
    return rows


def guest_campaign(loss=1):
    from qemu_sftp_fixture import IMAGE_SHA256

    packages = sorted(json.loads((bench.ROOT / "Package.resolved").read_bytes())["pins"], key=lambda p: p["identity"])
    digest = hashlib.sha256(json.dumps(packages, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    cases = [mode + ":100:8192:wide:40:cold" for mode in ("download", "upload")]
    rows = []
    for spec in cases:
        for row in paired(spec):
            row.update(campaign=f"private-guest-{loss}", guestVerifyMS=2.5, requestsPerFile=3,
                       payloadUtilisation=row["payloadMbit"] / 20)
            row["environment"].update(guestImageSHA256=IMAGE_SHA256, packagesSHA256=digest, qemu="private-version")
            row["link"].update(mbit=20, seed=19, transport="qemuGuestTCP", lossPercent=loss,
                               lossObserved=bool(loss), guestFileCache="uncontrolled", guestInodeEvidence=False,
                               relayRTTMS=0, packetScope="wholeClientProcess", streamScope="readyToSettled")
            counts = dict(matched_frames=1000, queued_frames=0,
                          dropped_frames=10 * loss, dropped_bytes=8000 * loss,
                          dropped_data_frames=7 * loss, repeated_data_ranges=5 * loss)
            row["requests"]["total"] = 300
            operations = row["requests"]["operations"]
            for op in operations.values():
                op.update(count=100, latencyHistogram=[0, 100])
            # The first impaired download and upload in guest-relay14 have
            # these encrypted stream and forwarded frame sizes. Counts are synthetic.
            if spec.startswith("upload"):
                row["settings"].pop("adaptive")
                row["persistence"]["transfers"] = row["persistence"]["downloads"].copy()
                operations["WRITE"] = operations.pop("READ")
                sent, received, to_guest, from_guest = 983145, 96551, 1093577, 157407
            else:
                sent, received, to_guest, from_guest = 94042, 937978, 167428, 991988
            row["network"].update(client_to_server_bytes=sent, server_to_client_bytes=received)
            row["overheadBytes"] = sent + received - row["payloadBytes"]
            row["guestPackets"] = dict(seed=19, loss_percent=loss, rtt_ms=40, observedLossPercent=float(loss),
                                       to_guest=dict(counts, matched_bytes=to_guest + counts["dropped_bytes"]),
                                       from_guest=dict(counts, matched_bytes=from_guest + counts["dropped_bytes"]))
            rows.append(row)
    rows[0]["guestPlan"] = dict(cases=cases, labels=["base", "trial"], runs=3)
    return rows


class ReportTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)

    def write(self, rows, name="public"):
        path = self.root / (name + ".jsonl")
        path.write_text("".join(json.dumps(r) + "\n" for r in rows), encoding="utf-8")
        return path

    def test_experimental_profiles_cannot_appear_as_ordinary_transfers(self):
        for section, field in (("link", "lossPercent"), ("link", "transport"),
                               ("settings", "labPutWindow"), ("settings", "labOmitListedSizes"),
                               (None, "guestPackets")):
            with self.subTest(field=field):
                row = fixture()
                (row[section] if section else row)[field] = 1
                with self.assertRaises(report.Invalid):
                    report.extract([self.write([row])], PINS)
                with self.assertRaises(report.Invalid):
                    report.summary(self.write([row]), PINS)

    def test_csv_contract_and_no_private_fields(self):
        row = fixture()
        row["network"]["teardownErrors"] = 2
        path = self.write([row])
        raw = report.extract([path], PINS)
        self.assertNotIn("\r", raw)
        header, data = list(csv.reader(io.StringIO(raw)))
        self.assertEqual(header, HEADER)
        self.assertEqual(data, list(map(str, [
            "public", 1, 1, "base", row["case"], 0, 0, 0, 10.0, "a" * 12, "a" * 16, "2" * 16,
            100.0, 105.0, 2.0, 3.0, 10.0, 5.0, 1.0, 2.0, 20.0, 128, .0102, 300, 400, 6, .06, 2,
            2, 130, 1, 1.2346, "", "", "", 20.0, 40.0, 11.0, 2.5, .5, 24.0, 1, 0, "", "", 2,
        ])))
        markdown = report.summary(path, PINS)
        for output in (raw, markdown):
            self.assertNotIn("private", output)
            self.assertNotIn(str(self.root), output)
        self.assertIn("| Teardown errors | 2 |", markdown)
        self.assertIn("| Verified ms | 105.000 |", markdown)
        self.assertIn("Warm primes SSH", markdown)
        self.assertIn("Cold omits", markdown)
        self.assertIn("source recheck is separate", markdown)
        self.assertNotIn("speed-up", markdown)

    def test_pair_by_run_not_file_order_or_ratio_of_medians(self):
        rows = paired()
        rows[0]["network"]["teardownErrors"] = 2
        rows[1]["load"][0] = 10.00001
        path = self.write([rows[i] for i in (5, 1, 2, 0, 4, 3)])
        text = report.summary(path, PINS, ("base", "trial"), runs=3)
        self.assertIn("| Wall ms | 300.000 [100.000, 400.000] | 200.000 [100.000, 300.000] | "
                      "0.000 [-300.000, 100.000] |", text)
        self.assertIn("speed-up (×) 1.000 [0.500, 4.000]", text)
        self.assertIn("AB/BA 2/1", text)
        self.assertIn("Wins/ties/losses 1/1/1", text)
        self.assertIn("| Load > 10 | 0 | 1 |", text)
        self.assertIn("| Teardown errors | 2 | 0 |", text)
        self.assertIn("2 / 256 / 0 | 4 / 512 / 1", text)
        self.assertIn("20.000 [20.000, 20.000]", text)
        self.assertIn("| Peak MiB | 11.000 [11.000, 11.000] | 12.000 [12.000, 12.000] | 1.000", text)
        self.assertEqual([int(r["run"]) for r in csv.DictReader(report.extract([path], PINS).splitlines())],
                         [3, 1, 2, 1, 3, 2])

    def test_guest_reports_keep_applied_profile_frame_totals_verification_and_shutdown(self):
        control = self.write(guest_campaign(0), "control")
        rows = guest_campaign()
        rows[0]["network"]["teardownErrors"] = 2
        rows[0]["guestPackets"]["to_guest"].update(dropped_frames=11, repeated_data_ranges=4)
        rows[0]["guestPackets"]["from_guest"].update(dropped_frames=9, repeated_data_ranges=6)
        loss = self.write(rows, "loss")
        with redirect_stdout(io.StringIO()) as out:
            report.main(["csv", "--guest", "--runs", "3", str(control), str(loss)])
        data = list(csv.DictReader(io.StringIO(out.getvalue())))
        self.assertEqual(len(data), 24)
        self.assertEqual(list(data[0])[:len(HEADER)], HEADER)
        self.assertEqual((data[0]["lossObserved"], data[0]["droppedFrames"]), ("0", "0"))
        self.assertEqual([data[12][k] for k in ("transport", "packetScope", "streamScope", "seed", "rttMS",
                         "lossPercent", "observedLossPercent", "lossObserved", "guestVerifyMS", "matchedFrames",
                         "droppedFrames", "droppedDataFrames", "repeatedDataRanges", "toGuestDroppedFrames",
                         "fromGuestDroppedFrames", "fromGuestRepeatedDataRanges", "shutdownErrors")],
                         ["qemuGuestTCP", "wholeClientProcess", "readyToSettled", "19", "40", "1", "1.0",
                          "1", "2.5", "2000", "20", "14", "10", "11", "9", "6", "2"])
        text = report.summary(loss, PINS, guest=True)
        self.assertNotIn("private", text + out.getvalue())
        for phrase in ("qemuGuestTCP", "wholeClientProcess", "readyToSettled", "Applied seed 19", "target loss 1%",
                       "Dropped 240 of 24000 matched frames", "Repeated data ranges 120",
                       "| Guest verification ms | 2.500", "| Teardown errors | 2 | 0 |",
                       "| Dropped frames (total) | 60 | 60 |", "| Repeated data ranges (total) | 30 | 30 |",
                       "| Observed frame loss | 1.0000% | 1.0000% |", "Wins/ties/losses 1/1/1"):
            self.assertIn(phrase, text)

    def test_guest_requires_whole_plan_two_arms_and_explicit_format(self):
        rows = guest_campaign()
        single = [dict(r, position=1) for r in rows if r["label"] == "base"]
        single[0]["guestPlan"] = dict(rows[0]["guestPlan"], labels=["base"])
        for bad in (rows[:-1], rows[:6], [r for r in rows if r["run"] < 3], single,
                    [dict(rows[0], guestPlan=None)] + rows[1:],
                    [dict(rows[0], guestPlan=dict(rows[0]["guestPlan"], labels=["trial", "base"]))] + rows[1:],
                    rows[:1] + [dict(rows[1], guestPlan=rows[0]["guestPlan"])] + rows[2:]):
            with self.subTest(length=len(bad)), self.assertRaises(report.Invalid):
                report.summary(self.write(bad), PINS, guest=True)
        path = self.write(rows)
        with self.assertRaises(report.Invalid):
            report.summary(path, PINS)
        with self.assertRaises(report.Invalid):
            report.extract([path], PINS, runs=2, guest=True)
        with self.assertRaises(report.Invalid):
            report.extract([path, self.write(paired(), "ordinary")], PINS, guest=True)

    def test_guest_rejects_crossed_download_and_upload_packets(self):
        rows = guest_campaign()
        download, upload = rows[0], rows[6]
        report.extract([self.write(rows)], PINS, guest=True)
        download["guestPackets"], upload["guestPackets"] = upload["guestPackets"], download["guestPackets"]
        with self.assertRaisesRegex(report.Invalid, "insufficient forwarded from_guest"):
            report.extract([self.write(rows)], PINS, guest=True)
        download["guestPackets"] = upload["guestPackets"]  # Isolate the crossed upload.
        with self.assertRaisesRegex(report.Invalid, "insufficient forwarded to_guest"):
            report.summary(self.write(rows), PINS, guest=True)

    def test_guest_bounds_both_encrypted_streams_after_drops_and_headers(self):
        for direction, stream in (("to_guest", "client_to_server_bytes"), ("from_guest", "server_to_client_bytes")):
            rows = guest_campaign()
            packets = rows[0]["guestPackets"][direction]
            # The 990 forwarded frames need at least 53,460 header bytes.
            packets["matched_bytes"] = rows[0]["network"][stream] + 53460 + packets["dropped_bytes"]
            report.extract([self.write(rows)], PINS, guest=True)
            packets["matched_bytes"] -= 1
            with self.subTest(direction=direction), self.assertRaisesRegex(report.Invalid, "insufficient forwarded"):
                report.extract([self.write(rows)], PINS, guest=True)

    def test_guest_connection_evidence_is_paired_and_campaign_wide(self):
        rows = guest_campaign()
        self.assertIn("lacks independent guest and relay lifetime connection counts",
                      report.summary(self.write(rows), PINS, guest=True))
        for row in rows:
            row["case"] = row["case"].replace("cold", "warm")
            row["guestPackets"]["initial_connections"] = 2
            row["network"].update(lifetimeConnections=2, connections=0)
        rows[0]["guestPlan"]["cases"] = list(dict.fromkeys(r["case"] for r in rows))
        self.assertIn("24 initial guest connections", report.summary(self.write(rows), PINS, guest=True))
        del rows[-1]["guestPackets"]["initial_connections"]
        del rows[-1]["network"]["lifetimeConnections"]
        with self.assertRaisesRegex(report.Invalid, "mixed guest connection evidence"):
            report.extract([self.write(rows)], PINS, guest=True)

    def test_guest_rejects_missing_impossible_or_mismatched_connection_counts(self):
        for initial, lifetime, window in ((None, 1, 1), (1, None, 1), (0, 0, 0), (2, 1, 1), (1, 2, 1),
                                          (1, 1, 2), (1, 1, -1), (1, 1, True), (True, 1, 1), (1, 1.0, 1)):
            rows = guest_campaign()
            for row in rows:
                if initial is not None:
                    row["guestPackets"]["initial_connections"] = initial
                if lifetime is not None:
                    row["network"]["lifetimeConnections"] = lifetime
                row["network"]["connections"] = window
            with self.subTest(counts=(initial, lifetime, window)), self.assertRaises(report.Invalid):
                report.extract([self.write(rows)], PINS, guest=True)

    def test_guest_rejects_unmarked_or_impossible_observations(self):
        changes = [
            ("guestVerifyMS", 0), ("guestVerifyMS", 4), ("guestVerifyMS", None),
            ("settings.labOmitListedSizes", 1), ("link.transport", "unknown"), ("link.lossObserved", 1),
            ("link.packetScope", "partial"), ("link.streamScope", "unknown"), ("link.guestInodeEvidence", True),
            ("link.guestFileCache", "cold"), ("link.relayRTTMS", 40), ("link.experimental", "/private/host"),
            ("guestPackets.seed", 20), ("guestPackets.rtt_ms", 0), ("guestPackets.loss_percent", 2),
            ("guestPackets.observedLossPercent", float("nan")), ("guestPackets.observedLossPercent", 2),
            ("guestPackets.to_guest.queued_frames", 1), ("guestPackets.to_guest.matched_frames", 0),
            ("guestPackets.from_guest.matched_bytes", 8100), ("guestPackets.to_guest.dropped_bytes", 100),
            ("guestPackets.to_guest.dropped_frames", -1), ("guestPackets.to_guest.dropped_bytes", 0),
            ("guestPackets.from_guest.dropped_data_frames", 11), ("guestPackets.from_guest.repeated_data_ranges", 8),
            ("guestPackets.from_guest.repeated_data_ranges", True), ("guestPackets.to_guest", None),
            ("environment.qemu", ""), ("environment.guestImageSHA256", "0" * 64),
            ("environment.packagesSHA256", "0" * 64),
        ]
        for key, value in changes:
            with self.subTest(key=key), self.assertRaises(report.Invalid):
                rows = guest_campaign()
                for row in rows:
                    target = row
                    *parts, name = key.split(".")
                    for part in parts:
                        target = target[part]
                    target[name] = value
                report.extract([self.write(rows)], PINS, guest=True)

    def test_guest_missing_loss_evidence_never_becomes_a_control(self):
        for target in (0, 1):
            rows = guest_campaign(1 - target)
            for row in rows:
                row["link"]["lossPercent"] = row["guestPackets"]["loss_percent"] = target
            with self.subTest(target=target), self.assertRaises(report.Invalid):
                report.summary(self.write(rows), PINS, guest=True)
        rows = guest_campaign()
        for row in rows:
            for direction in ("to_guest", "from_guest"):
                row["guestPackets"][direction].update(dropped_data_frames=0, repeated_data_ranges=0)
        self.assertIn("| Dropped data frames (total) | 0 | 0 |", report.summary(self.write(rows), PINS, guest=True))
        del rows[-1]["guestPackets"]["to_guest"]["repeated_data_ranges"]
        with self.assertRaises(report.Invalid):
            report.summary(self.write(rows), PINS, guest=True)

    def test_multiple_cases_keep_arms_and_settings_separate(self):
        rows = []
        for width, state in ((2, "cold"), (3, "warm")):
            for i, arm in enumerate(("one", "two", "three"), 1):
                row = fixture(arm, position=i, spec=f"selection:2:mixed:wide:10:{state}")
                row["settings"]["width"] = width
                rows.append(row)
        path = self.write(rows)
        text = report.summary(path, PINS, ("one", "three"))
        self.assertEqual(text.count("n = 1 per arm"), 2)
        self.assertEqual(text.count("| Metric | `one` | `two` | `three` | Paired delta |"), 2)
        for pair in (("one", "one"), ("one", "Three"), ("one", "typo")):
            with self.subTest(pair=pair), self.assertRaises(report.Invalid):
                report.summary(path, PINS, pair)

    def test_browse_percentile_excludes_tail_and_does_not_pool_missing_runs(self):
        rows = [fixture(run=i) for i in (1, 2)]
        for row in rows:
            row["link"]["browse"] = True
            row["requestScope"] = "with-browser"
            row.pop("overheadBytes")
            row.update(browseStarts=1, browseElapsedAtCutoffMS=20, trailingBrowseMS=120, browseNoCompletions=True)
        rows[0].update(browseMS=list(range(20, 0, -1)), browseStarts=21, browseCompletions=20, browseNoCompletions=False)
        rows[1]["resources"].pop("processPeakFootprintBytes")
        path = self.write(rows)
        a, b = csv.DictReader(io.StringIO(report.extract([path], PINS)))
        self.assertEqual((a["browserP95MS"], a["browserTailMS"], b["browserP95MS"], b["peakMiB"]),
                         ("19.0", "120.0", "", ""))
        text = report.summary(path, PINS)
        self.assertIn("| Listing p95 ms | unavailable (1/2 recorded) |", text)
        self.assertIn("| Peak MiB | unavailable (1/2 recorded) |", text)

    def test_folder_window_and_journal(self):
        row = folder_fixture("folderget", "wide", width=192)
        data, = csv.DictReader(io.StringIO(report.extract([self.write([row])], PINS)))
        self.assertEqual((data["arm"], data["case"]), ("trial@192:1048576", "folderget:2:1024:wide:150:cold"))
        self.assertEqual([data[k] for k in ("filesActive", "journalCommits", "journalChanges", "parentSaves")],
                         ["1", "2", "5", "3"])
        row["folder"]["peakFiles"] = 3
        with self.assertRaises(report.Invalid):
            report.extract([self.write([row])], PINS)

    def test_folder_checks_preserve_mode_and_require_bytes_in_the_right_direction(self):
        enabled = bench.LIMITS.copy()
        for mode in ("folderget", "folderput"):
            for shape in ("tree", "project", "deep", "extreme"):
                with self.subTest(mode=mode, shape=shape):
                    row = folder_fixture(mode, shape)
                    path = self.write([row])
                    self.assertIn(f"## `{row['case']}`", report.summary(path, PINS))
                    data, = csv.DictReader(io.StringIO(report.extract([path], PINS)))
                    self.assertEqual(data["case"], row["case"])
                    # Preserve the total and overhead so only the direction check can fail.
                    net = row["network"]
                    net["client_to_server_bytes"], net["server_to_client_bytes"] = (
                        net["server_to_client_bytes"], net["client_to_server_bytes"])
                    with self.assertRaises(report.Invalid):
                        report.extract([self.write([row])], PINS)
                    if mode not in enabled:
                        with self.assertRaises(ValueError):
                            bench.Case.parse(row["case"])
        self.assertEqual(bench.LIMITS, enabled)

    def test_folder_admission_limits_and_spelling_do_not_relax_pipeline_checks(self):
        for mode in ("folderget", "folderput"):
            for fields in ("50000:0:tree:0:warm", "64:1073741824:extreme:0:cold", "10:mixed:project:10:warm"):
                spec = f"{mode}:{fields}"
                case, _ = report.report_case(spec)
                self.assertEqual(bench.describe(case), spec)
            for fields in ("50001:0:wide:0:cold", "65:1073741824:tree:0:warm", "2:64:bogus:150:cold",
                           "02:64:tree:0:cold", "2:064:tree:0:cold", "2:64:tree:00:cold"):
                with self.subTest(mode=mode, fields=fields), self.assertRaises(ValueError):
                    report.report_case(f"{mode}:{fields}")
        for mode in ("pipeget", "pipeput", "foldergets", "folder"):
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                report.report_case(f"{mode}:2:1024:tree:0:cold")

    def test_computed_copy_path_must_match_the_record(self):
        row = fixture(spec="copy:2:64:wide:0:warm")
        row["settings"].pop("adaptive")
        row.pop("overheadBytes")
        row["copy"] = dict(fileOperations=2, serverSideCopies=2, bytesSent=0, bytesReceived=0)
        row["copyPath"] = "copy-data"
        q = row["persistence"]
        q["downloads"], q["transfers"] = q["transfers"], q["downloads"]
        op = row["requests"]["operations"]["OPEN"]
        handles = dict(op, count=4, latencyHistogram=[0, 4], totalLatencyUS=4000)
        row["requests"].update(total=12, operations={"OPEN": handles, "CLOSE": handles, "HARDLINK": op, "COPY-DATA": op})
        row.update(requestsPerFile=6, meanOutstanding=.12)
        self.assertIn("Copy path `copy-data`", report.summary(self.write([row]), PINS))
        row["copyPath"] = "streamed"
        with self.assertRaisesRegex(report.Invalid, "copy path"):
            report.summary(self.write([row]), PINS)

    def test_invalid_or_unverified_rows_fail_closed(self):
        changes = [
            ("schema", 2), ("verified", 1), ("verified", False), ("unsupported", "skipped"), ("error", "failure"),
            ("build.schema", 2), ("build.pinsSHA256", "c" * 64), ("build.revision", "/private/path"),
            ("build.flags", ["-c", "debug"]), ("build.dirty", True), ("build.sourceDeltaSHA256", "0" * 64),
            ("build.binarySHA256", "bad"), ("manifestSHA256", "x" * 64), ("campaign", ""),
            ("case", "selection:02:64:wide:0:cold"), ("case", "selection:2:064:wide:0:cold"),
            ("case", "selection:2:64:wide:00:cold"), ("case", "selection:2:64:wide:0:Cold"),
            ("case", "selection:2:64:tree:0:cold"), ("case", "selection:2:mixed:wide:0:cold"),
            ("label", "base@02"), ("label", "base@3"), ("label", "base@2:512"), ("label", "=formula"),
            ("label", "base\nsecret"), ("run", True), ("position", 0), ("settings.width", 0),
            ("load", [float("nan"), 1, 1]), ("link.counters", False), ("link.mbit", "10"),
            ("link.stallMS", 10), ("requestScope", "with-browser"), ("payloadBytes", 127),
            ("filesPerSecond", 2), ("payloadMbit", 512), ("requestsPerFile", 5), ("meanOutstanding", 9),
            ("verifiedMS", 113), ("sourceCheckMS", -1), ("times.firstMS", 0), ("times.lastMS", 102),
            ("times.stateCheckMS", -1), ("times.requestCaptureMS", 0), ("times.discoveredMS", "/private/path"),
            ("resources.cpuMS", float("inf")), ("resources.mainThreadCPUMS", True), ("resources.diskWriteBytes", -3),
            ("network.complete", False), ("network.activeAtExit", 1), ("network.errors", 1),
            ("network.warmupErrors", 1), ("network.teardownErrors", -1), ("network.server_to_client_bytes", 127),
            ("network.client_to_server_bytes", "=formula"), ("overheadBytes", 573), ("requests.total", 7),
            ("requests.outstanding", 1), ("requests.maximumOutstanding", 7),
            ("requests.operations.READ.latencyHistogram", [1, 0]), ("requests.operations.READ.latencyHistogram", [2]),
            ("requests.operations.CLOSE.failed", 1), ("requests.operations.CLOSE.eof", 1),
            ("persistence.downloads.inFlight", 1), ("persistence.downloads.writes", 0),
            ("persistence.transfers.fallbackFailures", 1), ("browseStarts", 1), ("browseMS", [1]),
        ]
        for key, value in changes:
            with self.subTest(key=key, value=value), self.assertRaises(report.Invalid):
                row = fixture()
                target = row
                *parts, name = key.split(".")
                for part in parts:
                    target = target[part]
                target[name] = value
                report.extract([self.write([row])], PINS)

    def test_missing_critical_fields_and_ambiguous_json(self):
        for key in ("verified", "requests", "network", "environment", "link", "settings", "build", "sourceCheckMS"):
            with self.subTest(key=key), self.assertRaises(report.Invalid):
                row = fixture()
                row.pop(key)
                report.extract([self.write([row])], PINS)
        row = fixture()
        row["network"].pop("teardownErrors")
        with self.assertRaises(report.Invalid):
            report.extract([self.write([row])], PINS)
        path = self.write([])
        for raw in ("", "\n", "[1]", "{", '{"verified":false,' + json.dumps(fixture())[1:]):
            path.write_text(raw)
            with self.subTest(raw=raw[:15]), self.assertRaises(report.Invalid):
                report.extract([path], PINS)

    def test_reject_mixed_campaigns_settings_builds_or_manifests(self):
        for key, value in [
            ("campaign", "another"), ("runnerSHA256", "3" * 64), ("environment", dict(fixture()["environment"], os="other")),
            ("manifestSHA256", "2" * 63 + "3"), ("link", dict(fixture()["link"], seed=3)),
            ("settings", dict(fixture()["settings"], width=3)), ("label", "misspelt"),
            ("build", dict(fixture()["build"], binarySHA256="d" * 64)),
            ("build", dict(fixture()["build"], swift="other")),
        ]:
            with self.subTest(key=key), self.assertRaises(report.Invalid):
                rows = paired()
                rows[-2][key] = value
                report.summary(self.write(rows), PINS, ("base", "trial"))

    def test_detect_missing_and_duplicated_samples_and_order(self):
        rows = paired()
        duplicate = dict(rows[0], started="different-start")
        for bad in (rows[:-1], rows[2:], rows[:2] + rows[4:], rows + [duplicate],
                    rows[:1] + [dict(rows[1], started=rows[0]["started"])] + rows[2:],
                    [dict(rows[0], position=2)] + rows[1:],
                    rows[:2] + [dict(rows[2], position=2), dict(rows[3], position=1)] + rows[4:]):
            with self.subTest(length=len(bad)), self.assertRaises(report.Invalid):
                report.extract([self.write(bad)], PINS)
        with self.assertRaises(report.Invalid):
            report.extract([self.write(rows[:-2])], PINS, runs=3)

    def test_independent_historical_fixtures_are_never_paired(self):
        first = self.write([fixture()])
        second = self.write([dict(fixture(), campaign="second", manifestSHA256="3" * 64)], "historical")
        data = list(csv.DictReader(io.StringIO(report.extract([first, second], PINS))))
        self.assertEqual([r["manifest"] for r in data], ["2" * 16, "3" * 16])
        self.assertEqual([r["series"] for r in data], ["public", "historical"])
        with self.assertRaises(report.Invalid):
            report.extract([first, self.write([fixture()], "split")], PINS)
        with self.assertRaises(report.Invalid):
            report.extract([first, first], PINS)
        with self.assertRaises(report.Invalid):
            report.extract([self.write([fixture()], "-bad")], PINS)

    def test_cli_does_not_emit_partial_output_or_raw_errors(self):
        good = self.write([fixture()])
        bad = self.write([dict(fixture(), verified=False, error="/private/home/account")], "broken")
        with redirect_stdout(io.StringIO()) as out, redirect_stderr(io.StringIO()) as err:
            with self.assertRaises(SystemExit) as failure:
                report.main(["csv", str(good), str(bad)])
        self.assertEqual(failure.exception.code, 2)
        self.assertEqual(out.getvalue(), "")
        self.assertIn("broken, line 1", err.getvalue())
        self.assertNotIn("private", err.getvalue())
        self.assertNotIn(str(self.root), err.getvalue())
        with redirect_stdout(io.StringIO()) as out:
            report.main(["summary", str(self.write(paired())), "--runs", "3", "--pair", "base", "trial"])
        self.assertIn("6 verified samples", out.getvalue())


if __name__ == "__main__":
    unittest.main()
