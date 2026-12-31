"""Run with python3 -B -m unittest discover -s scripts -p 'test_*avalanche*.py'."""
import json
from pathlib import Path
import tempfile
import unittest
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
            (root / "build.json").write_text(json.dumps({"binarySHA256": bench.sha256(binary)}))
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


class EvidenceTests(unittest.TestCase):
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
            (scratch / "leftover").write_bytes(b"")
            with self.assertRaisesRegex(ValueError, "unexpected"):
                bench.actual_manifest(case, source, f, f)

    @staticmethod
    def sample(time, stamp, build="a"):
        return {"case": "selection:1:1:wide:40:cold", "label": "stock", "environment": {}, "link": {},
                "manifestSHA256": "x", "build": {"binarySHA256": build}, "started": stamp, "verified": True,
                "times": {"wallMS": time}, "resources": {"cpuMS": time, "mainThreadCPUMS": time * 0.5},
                "network": {}, "browseMS": [14, 1, 3]}

    def test_measured_groups(self):
        with tempfile.TemporaryDirectory() as parent:
            f = Path(parent) / "measurements"
            samples = [self.sample(10, "1"), self.sample(30, "2"), self.sample(13, "3"), self.sample(2, "4", "b")]
            f.write_text("".join(json.dumps(row) + "\n" for row in samples))
            a, b = list(results.summarise([f]))
            self.assertEqual((a["n"], b["n"]), (3, 1))
            self.assertEqual(a["metrics"]["wallMS"], {"median": 13, "min": 10, "max": 30})
            self.assertEqual(a["metrics"]["browseP95MS"]["median"], 14)
            self.assertEqual(a["metrics"]["mainThreadCPUPercent"]["median"], 50)
            with self.assertRaisesRegex(ValueError, "Duplicate"):
                list(results.summarise([f, f]))
            f.write_text(json.dumps(dict(samples[0], verified=False)))
            with self.assertRaisesRegex(ValueError, "Unverified"):
                list(results.summarise([f]))
