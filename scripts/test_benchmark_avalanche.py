"""Run with python3 -B -m unittest discover -s scripts -p 'test_*avalanche*.py'."""
from contextlib import nullcontext
import json
from types import SimpleNamespace
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4

import avalanche_fixtures as fixtures
import avalanche_results as results
import benchmark_avalanche as bench


class WorkloadTests(unittest.TestCase):
    def test_full_matrix_round_trips(self):
        rows = list(results.matrix(["pipeget", "pipeput"], "full"))
        self.assertEqual(len(rows), 2 * 5 * 6 * 5 * 6 * 2)
        self.assertEqual(len(set(rows)), len(rows))
        for spec in rows:
            self.assertEqual(bench.describe(bench.Case.parse(spec)), spec)

    def test_reject_invalid_inputs(self):
        for value in ("", "download:1:0:wide:-1:cold", "upload:50001:0:tree:100:warm",
                      "copy:100:1:wide:0:both", "selection:0:0:wide:10:cold", "no:1:0:wide:0:cold"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                bench.Case.parse(value)

    def test_equivalent_workloads_do_not_restart_rotation(self):
        with tempfile.TemporaryDirectory() as parent, patch.object(bench, "arms", return_value={}), \
                patch.object(bench.subprocess, "run") as launch:
            menu = Path(parent) / "cases"
            args = SimpleNamespace(case=["selection:100:8192:wide:10:cold"], case_file=[menu],
                                   window=None, arm=[], port=22222, inside=False, omit_listed_sizes=False)
            for alias in ("0100:8192:wide:10", "100:8192:wide:010", "100:08192:wide:10"):
                with self.subTest(alias=alias):
                    menu.write_text(f"selection:{alias}:cold\n")
                    with self.assertRaisesRegex(ValueError, "distinct workloads"):
                        bench.run(args)
                    launch.assert_not_called()
            menu.write_text("selection:100:8192:wide:100:cold\n")
            bench.run(args)
            launch.assert_called_once()

    def test_product_guards(self):
        for value in ("selection:101:1:wide", "download:100:1:tree", "upload:501:0:wide",
                      "walk:1:1:extreme", "walk:1000:0:project", "walk:10000:0:tree",
                      "walk:10000:65536:wide", "walk:1:134217729:wide"):
            with self.subTest(value=value):
                self.assertIsNotNone(bench.Case.parse(value + ":0:cold").unsupported())
        for value in ("selection:100:1:wide", "upload:500:0:wide", "walk:10000:1024:wide",
                      "walk:100:1:deep", "walk:100:mixed:project", "pipeput:50000:65536:wide"):
            with self.subTest(value=value):
                self.assertIsNone(bench.Case.parse(value + ":0:cold").unsupported())

    def test_hidden_sizes_require_counted_folder_downloads_before_launch(self):
        with patch.object(bench.subprocess, "run") as launch:
            for mode, no_counters in [("folderput", False), ("pipeget", False), ("folderget", True)]:
                args = SimpleNamespace(arm=[], window=None, case_file=None, inside=False, port=22222,
                                       case=[f"{mode}:2:1:wide:0:cold"], no_counters=no_counters, omit_listed_sizes=True)
                with self.subTest(mode=mode), self.assertRaisesRegex(ValueError, "counted folderget"):
                    bench.run(args)
            launch.assert_not_called()

    def test_space_estimate_and_mixed_payload(self):
        with tempfile.TemporaryDirectory() as parent:
            f = Path(parent) / "source"
            fixtures.generate(f, 100, "mixed", "project")
            case = bench.Case.parse("walk:100:mixed:project:10:warm")
            self.assertEqual(case.payload(), sum(v[0] for v in fixtures.manifest(f).values() if v))
            self.assertGreater(case.required_space(), 2 * case.payload() + (1 << 30))

    def test_arm_integrity_and_bounds(self):
        with tempfile.TemporaryDirectory() as parent:
            root = Path(parent)
            binary = root / bench.BUNDLE / "Contents/MacOS/AvalancheBenchmarks"
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b"fixture")
            (root / "build.json").write_text(json.dumps({"schema": bench.SCHEMA, "binarySHA256": bench.sha256(binary)}))
            spec = "arm=" + str(root)
            self.assertEqual(list(bench.arms([spec], ["16", "64:256"])), ["arm@16", "arm@64:256"])
            for windows in [["0"], ["129"], ["1:0"], ["64:4194305"], ["16", "16"]]:
                with self.assertRaises(ValueError):
                    bench.arms([spec], windows)
            with self.assertRaises(ValueError):
                bench.arms([spec, spec], None)
            binary.write_bytes(b"different")
            with self.assertRaisesRegex(ValueError, "changed"):
                bench.arms([spec], None)

    def test_unchanged_initial_receipts_are_required_before_and_after_each_sample(self):
        with tempfile.TemporaryDirectory() as parent, patch.object(bench, "ROOT", Path(parent)):
            root = Path(parent)
            scripts = root / "scripts"
            scripts.mkdir()
            for name in ("benchmark_avalanche.py", "avalanche_fixtures.py", "avalanche_results.py",
                         "latency_proxy.py", "test-openssh.sh"):
                (scripts / name).write_text(name)
            binary = root / bench.BUNDLE / "Contents/MacOS/AvalancheBenchmarks"
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b"executable")
            receipt = root / "build.json"
            receipt.write_text(json.dumps({"schema": bench.SCHEMA, "binarySHA256": bench.sha256(binary)}))
            arm = bench.arms(["arm=" + str(root)], None)["arm"]
            runner = bench.runner_digest()
            with bench.checked_launch(arm, runner):
                pass
            for target in (binary, receipt, scripts / "latency_proxy.py", scripts / "benchmark_avalanche.py"):
                original = target.read_bytes()
                with self.subTest(target=target), self.assertRaisesRegex(ValueError, "changed"):
                    with bench.checked_launch(arm, runner):
                        target.write_bytes(b"{}")
                with self.subTest(target=target), self.assertRaisesRegex(ValueError, "changed"):
                    with bench.checked_launch(arm, runner):
                        self.fail("Started the next sample with a stale receipt")
                target.write_bytes(original)
            args = SimpleNamespace(arm=["arm=" + str(root)], window=None, case=["download:1:1:wide:0:cold"],
                                   case_file=None, inside=True, omit_listed_sizes=False)
            with patch.dict(bench.os.environ, REMOTEFILES_AVALANCHE_INPUTS="stale"), \
                    self.assertRaisesRegex(ValueError, "fixture launcher"):
                bench.run(args)

    def test_arm_rotation_balances_each_position(self):
        for count in range(1, 7):
            arms = dict.fromkeys(range(count))
            runs = [bench.order(arms, i) for i in range(count)]
            for position in range(count):
                self.assertEqual({row[position][0] for row in runs}, set(arms))


class EvidenceTests(unittest.TestCase):
    def test_verified_destination_does_not_hide_a_changed_source(self):
        with tempfile.TemporaryDirectory() as parent:
            root = Path(parent)
            tree = root / "files/avalanche"
            tree.mkdir(parents=True)
            source = tree / "source"
            source.mkdir()
            original = source / "a"
            original.write_bytes(b"abc")
            expected = fixtures.manifest(source)
            case = bench.Case.parse("pipeput:1:3:wide:0:cold")
            args = SimpleNamespace(browse=False, idle_browser=False, no_counters=True, timeout=1, omit_listed_sizes=False)

            def corrupt(*unused):
                (tree / "output/a").write_bytes(original.read_bytes())
                original.write_bytes(b"xyz")
                (root / "client/result.json").write_text("{}")
                return {}

            with patch.object(bench, "relay", return_value=nullcontext((0, None))), \
                    patch.object(bench, "run_test", side_effect=corrupt), self.assertRaises(ValueError):
                bench.sample(args, root, case, (None, None, None, None), expected)

    def test_empty_walk_scratch_never_hides_payload(self):
        with tempfile.TemporaryDirectory() as parent:
            f = Path(parent)
            queue = f / "queue"
            source = f / "source"
            blob = queue / str(uuid4()).upper()
            blob.mkdir(parents=True)
            (blob / "original").write_bytes(b"abc")
            scratch = queue / (".download-" + str(uuid4()).upper())
            scratch.mkdir()
            (f / "walk.json").write_text(json.dumps({"directories": [[str(source)]],
                "paths": [[str(source / "a"), blob.name]]}))
            case = bench.Case.parse("walk:1:3:wide:0:cold")
            self.assertEqual(list(bench.actual_manifest(case, source, f, f)), ["a"])
            for bad in ({"directories": [[str(source)] * 2], "paths": []},
                        {"directories": [[str(source)]], "paths": [[str(source) + "/./a", blob.name]]}):
                good = (f / "walk.json").read_bytes()
                (f / "walk.json").write_text(json.dumps(bad))
                with self.assertRaises(ValueError):
                    bench.actual_manifest(case, source, f, f)
                (f / "walk.json").write_bytes(good)
            (scratch / "leftover").write_bytes(b"")
            with self.assertRaisesRegex(ValueError, "unexpected"):
                bench.actual_manifest(case, source, f, f)

    @staticmethod
    def sample(time, stamp, build="a"):
        return {"case": "selection:1:1:wide:40:cold", "label": "stock", "environment": {}, "link": {"browse": True},
                "manifestSHA256": "x", "build": {"binarySHA256": build}, "started": stamp, "verified": True,
                "times": {"wallMS": time}, "resources": {"cpuMS": time, "mainThreadCPUMS": time * 0.5},
                "network": {"complete": True}, "browseMS": [14, 1, 3], "schema": bench.SCHEMA,
                "browseStarts": 3, "browseCompletions": 3,
                "campaign": "1", "settings": {}, "runnerSHA256": "r"}

    @staticmethod
    def summaries(*samples):
        with tempfile.TemporaryDirectory() as parent:
            path = Path(parent) / "measurements"
            path.write_text("".join(json.dumps(row) + "\n" for row in samples))
            return list(results.summarise([path]))

    @staticmethod
    def operation(count=1, failed=0, eof=0):
        return dict(count=count, failed=failed, eof=eof, outstanding=0, latencyHistogram=[count])

    def test_hidden_sizes_require_a_matching_binary_and_independent_stat_receipts(self):
        case = bench.Case.parse("folderget:2:1:wide:150:cold")
        data = {"settings": {}, "requests": {"operations": {}}}
        bench.validate_listed_sizes(case, data, omitted=False, browse=False)
        with self.assertRaisesRegex(ValueError, "Binary disagrees"):
            bench.validate_listed_sizes(case, data, omitted=True, browse=False)
        data["settings"]["labOmitListedSizes"] = 1
        with self.assertRaisesRegex(ValueError, "Binary disagrees"):
            bench.validate_listed_sizes(case, data, omitted=False, browse=False)
        for ops in ({}, {"STAT": self.operation()}, {"STAT": self.operation(2, failed=1)}, {"STAT": self.operation(3)}):
            data["requests"]["operations"] = ops
            with self.subTest(ops=ops), self.assertRaisesRegex(ValueError, "successful STAT"):
                bench.validate_listed_sizes(case, data, omitted=True, browse=False)
        data["requests"]["operations"] = {"STAT": self.operation(2)}
        bench.validate_listed_sizes(case, data, omitted=True, browse=False)
        data["requests"]["operations"] = {"STAT": self.operation(3)}
        bench.validate_listed_sizes(case, data, omitted=True, browse=True)

    def test_copy_requires_publication_and_a_nonempty_copy_data_or_stream_path(self):
        case = bench.Case.parse("copy:1:1024:wide:0:cold")
        net = dict(client_to_server_bytes=99, server_to_client_bytes=73)
        copy = dict(fileOperations=1, serverSideCopies=1, bytesSent=0, bytesReceived=0)
        discovery = {"OPENDIR": self.operation(), "READDIR": self.operation(2, eof=1)}
        publish = {"OPEN": self.operation(2), "HARDLINK": self.operation()}
        copied = {**publish, "COPY-DATA": self.operation()}
        self.assertEqual(bench.copy_path(case, copy, 1024, net, copied), "copy-data")
        for missing in (discovery, publish, {**copied, "COPY-DATA": self.operation(failed=1)},
                        {**copied, "OPEN": self.operation()}, {**copied, "HARDLINK": self.operation(failed=1)}):
            with self.assertRaisesRegex(ValueError, "SFTP copy"):
                bench.copy_path(case, copy, 1024, net, missing)
        with self.assertRaisesRegex(ValueError, "transport totals"):
            bench.copy_path(case, dict(copy, fileOperations=0), 1024, net, None)

        stream = dict(copy, serverSideCopies=0, bytesSent=1024, bytesReceived=1024)
        fallback = {**publish, "COPY-DATA": self.operation(failed=1),
                    "READ": self.operation(2, eof=1), "WRITE": self.operation()}
        net.update(client_to_server_bytes=2000, server_to_client_bytes=2000)
        self.assertEqual(bench.copy_path(case, stream, 1024, net, fallback), "streamed")
        for direction in net:
            with self.subTest(direction=direction), self.assertRaisesRegex(ValueError, "byte accounting"):
                bench.copy_path(case, stream, 1024, {**net, direction: 1023}, fallback)
        for change in (dict(bytesReceived=0), dict(bytesSent=1, bytesReceived=1)):
            with self.assertRaises(ValueError):
                bench.copy_path(case, {**stream, **change}, 1024, net, fallback)
        with self.assertRaises(ValueError):
            bench.copy_path(case, stream, 1024, net, {**fallback, "READ": self.operation(eof=1)})
        empty = bench.Case.parse("copy:1:0:wide:0:cold")
        self.assertEqual(bench.copy_path(empty, dict(copy, serverSideCopies=0), 0, net,
                                         {**publish, "OPEN": self.operation()}), "empty")
        with self.assertRaises(ValueError):
            bench.copy_path(empty, copy, 0, net, copied)

    def test_balanced_discovery_alone_cannot_substitute_for_copy_evidence(self):
        case = bench.Case.parse("copy:2:1024:wide:0:cold")
        net = dict(client_to_server_bytes=2000, server_to_client_bytes=2000)
        queue = dict(saves=1, writes=1, inFlight=0, encodingFailures=0, writeFailures=0, fallbackWrites=0,
                     fallbackFailures=0)
        data = dict(schema=bench.SCHEMA, times=dict(requestCaptureMS=10), persistence=dict(transfers=queue),
                    copy=dict(fileOperations=2, serverSideCopies=1, bytesSent=1024, bytesReceived=1024))
        ops = {"OPENDIR": self.operation(), "READDIR": self.operation(2, eof=1), "CLOSE": self.operation()}
        data["requests"] = dict(operations=ops, outstanding=0, total=4)
        with self.assertRaisesRegex(ValueError, "SFTP copy"):
            bench.validate_metrics(case, data, True, 2048, net)
        ops.update(OPEN=self.operation(4), CLOSE=self.operation(5), RENAME=self.operation(2),
                   READ=self.operation(), WRITE=self.operation())
        ops["COPY-DATA"] = self.operation()
        data["requests"]["total"] = sum(op["count"] for op in ops.values())
        bench.validate_metrics(case, data, True, 2048, net)
        self.assertEqual(data["copyPath"], "mixed")

    def test_failed_eof_and_missing_close_invalidate_a_balanced_request_total(self):
        case = bench.Case.parse("pipeget:1:3:wide:0:cold")
        net = {"server_to_client_bytes": 10}
        for close in (None, self.operation(eof=1), self.operation(failed=1)):
            operations = {"OPENDIR": self.operation()}
            if close:
                operations["CLOSE"] = close
            data = dict(schema=bench.SCHEMA, times=dict(requestCaptureMS=10),
                        requests=dict(operations=operations, outstanding=0, total=len(operations)))
            with self.subTest(close=close), self.assertRaisesRegex(ValueError, "SFTP CLOSE"):
                bench.validate_metrics(case, data, True, 3, net)

    def test_capture_off_suppresses_costs_and_keeps_a_starved_browser_sample(self):
        with tempfile.TemporaryDirectory() as parent:
            root = Path(parent)
            tree = root / "files/avalanche"
            tree.mkdir(parents=True)
            source = tree / "source"
            fixtures.generate(source, 1, "3", "wide")
            original = next(source.iterdir())
            expected = fixtures.manifest(source)
            case = bench.Case.parse("pipeput:1:3:wide:0:cold")
            args = SimpleNamespace(browse=False, idle_browser=False, no_counters=True, timeout=1, mbit=20,
                                   omit_listed_sizes=False)

            def client(*unused):
                (tree / "output" / original.name).write_bytes(original.read_bytes())
                data = dict(schema=bench.SCHEMA, times=dict(wallMS=10, firstMS=1, lastMS=9, stateCheckMS=1),
                            browseMS=[], browseStarts=int(args.browse), browseCompletions=0)
                if args.browse:
                    data.update(trailingBrowseMS=90, browseElapsedAtCutoffMS=8)
                (root / "client/result.json").write_text(json.dumps(data))
                return dict(complete=True, client_to_server_bytes=500, server_to_client_bytes=200)

            for browse in (False, True):
                args.browse = browse
                with patch.object(bench, "relay", return_value=nullcontext((0, None))), \
                        patch.object(bench, "run_test", side_effect=client):
                    row = bench.sample(args, root, case, (None, {}, None, None), expected)
                self.assertTrue(row["verified"])
                self.assertFalse(row["network"]["complete"])
                self.assertNotIn("overheadBytes", row)
                self.assertNotIn("payloadUtilisation", row)
                if args.browse:
                    self.assertTrue(row["browseNoCompletions"])
                    self.assertEqual(row["trailingBrowseMS"], 90)

    def test_browser_maximum_includes_trailing_latency_but_percentiles_stop_at_wall(self):
        quick = dict(self.sample(100, "1"), browseStarts=2, browseCompletions=1, browseMS=[12],
                     browseElapsedAtCutoffMS=68, trailingBrowseMS=900)
        summary, = self.summaries(quick)
        self.assertEqual(summary["metrics"]["browseP95MS"]["median"], 12)
        self.assertEqual(summary["metrics"]["browseInWindowMaxMS"]["max"], 12)
        self.assertEqual(summary["metrics"]["browseMaxMS"]["max"], 900)
        self.assertEqual(summary["metrics"]["browseElapsedAtCutoffMS"]["max"], 68)
        starved = dict(quick, started="2", browseStarts=1, browseCompletions=0, browseMS=[],
                       browseElapsedAtCutoffMS=99, trailingBrowseMS=1200)
        unscheduled = dict(self.sample(100, "3"), browseStarts=0, browseCompletions=0, browseMS=[])
        summary, = self.summaries(quick, starved, unscheduled)
        self.assertEqual(summary["n"], 3)
        self.assertEqual(summary["browseRunsWithoutCompletions"], 2)
        self.assertEqual(summary["browseRunsWithoutStarts"], 1)
        self.assertEqual(summary["trailingBrowseRuns"], 2)
        self.assertEqual(summary["metrics"]["browseMaxMS"]["max"], 1200)
        self.assertEqual(summary["metrics"]["trailingBrowseMS"]["min"], 900)
        self.assertNotIn("browseP95MS", summary["metrics"])
        self.assertNotIn("browseMedianMS", summary["metrics"])
        for change in (dict(browseStarts=0), dict(browseCompletions=1), dict(browseElapsedAtCutoffMS=101),
                       dict(trailingBrowseMS=50), dict(trailingBrowseMS=None)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.summaries({**starved, **change})

    def test_legacy_copy_and_capture_off_summaries_distinguish_missing_evidence(self):
        legacy = dict(self.sample(100, "1"), schema=2, case="copy:1:3:wide:0:cold",
                      link=dict(counters=False, browse=True), overheadBytes=73, payloadUtilisation=0.1,
                      trailingBrowseMS=700)
        del legacy["browseStarts"], legacy["browseCompletions"]
        summary, = self.summaries(legacy)
        self.assertTrue(summary["legacySchema"])
        self.assertEqual(summary["copyPath"], "unrecorded")
        self.assertEqual(summary["incompleteNetworkRuns"], 1)
        self.assertNotIn("overheadBytes", summary["metrics"])
        self.assertNotIn("payloadUtilisation", summary["metrics"])
        self.assertNotIn("browseStarts", summary["metrics"])
        self.assertNotIn("browseElapsedAtCutoffMS", summary["metrics"])
        self.assertEqual(summary["metrics"]["browseMaxMS"]["max"], 700)

        copied = dict(self.sample(100, "2"), case=legacy["case"], link=legacy["link"], copyPath="copy-data",
                      copy=dict(fileOperations=1, serverSideCopies=1, bytesSent=0, bytesReceived=0))
        streamed = dict(copied, started="3", copyPath="streamed",
                        copy=dict(fileOperations=1, serverSideCopies=0, bytesSent=3, bytesReceived=3))
        groups = {row["copyPath"]: row for row in self.summaries(legacy, copied, streamed)}
        self.assertEqual(set(groups), {"unrecorded", "copy-data", "streamed"})
        self.assertFalse(groups["copy-data"]["legacySchema"])
        self.assertEqual(groups["copy-data"]["metrics"]["copy.serverSideCopies"]["median"], 1)
        self.assertEqual(groups["streamed"]["metrics"]["copy.bytesSent"]["median"], 3)

    def test_failed_accounting_is_not_a_throughput_sample(self):
        case = bench.Case.parse("upload:1:3:wide:40:cold")
        net = {"client_to_server_bytes": 0, "server_to_client_bytes": 50}
        with self.assertRaisesRegex(ValueError, "upload byte"):
            bench.validate_metrics(case, self.sample(10, "1"), False, 3, net)
        net["client_to_server_bytes"] = 100
        with self.assertRaises(KeyError):
            bench.validate_metrics(case, self.sample(10, "1"), True, 3, net)

    def test_measured_groups(self):
        with tempfile.TemporaryDirectory() as parent:
            f = Path(parent) / "measurements"
            samples = [self.sample(10, "1"), self.sample(30, "2"), self.sample(13, "3"), self.sample(2, "4", "b")]
            for row in samples:
                row["schema"] = 2
                del row["browseStarts"], row["browseCompletions"]
            f.write_text("".join(json.dumps(row) + "\n" for row in samples))
            a, b = list(results.summarise([f]))
            self.assertEqual((a["n"], b["n"]), (3, 1))
            self.assertEqual(a["metrics"]["wallMS"], {"median": 13, "min": 10, "max": 30})
            self.assertEqual(a["metrics"]["browseP95MS"]["median"], 14)
            self.assertEqual(a["metrics"]["mainThreadCPUPercent"]["median"], 50)
            samples[0]["network"] = {"complete": False, "server_to_client_bytes": 10}
            f.write_text("".join(json.dumps(row) + "\n" for row in samples))
            self.assertEqual(next(results.summarise([f]))["incompleteNetworkRuns"], 1)
            with self.assertRaisesRegex(ValueError, "Duplicate"):
                list(results.summarise([f, f]))
            f.write_text(json.dumps(dict(samples[0], verified=False)))
            with self.assertRaisesRegex(ValueError, "Unverified"):
                list(results.summarise([f]))
