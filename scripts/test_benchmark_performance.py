from pathlib import Path
import random
import tempfile
import unittest
from unittest.mock import patch

import benchmark_performance as bench


class BenchmarkFixtureTests(unittest.TestCase):
    def test_transfers_have_a_warmup_listing_and_a_write_destination(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bench.generate_fixture(root, False, "upload,copy")
            self.assertEqual({p.name for p in root.iterdir()}, {"d10", "uploads"})
            self.assertEqual(len(list((root / "d10").iterdir())), 10)
            self.assertTrue((root / "uploads").is_dir())

    def test_omitting_disk_writes_preserves_later_random_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            states = []
            for write in (True, False):
                root = Path(directory) / str(write)
                rng = random.Random(77)
                bench.mixed_folder(root / "mixed", 50, rng, write=write)
                bench.tree(root / "tree", 2, rng, write=write)
                self.assertEqual(root.exists(), write)
                states.append(rng.getstate())
            self.assertEqual(states[0], states[1])

    def test_list_prefix_includes_larger_matching_sizes_and_preserves_huge(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(bench, "mixed_folder") as mixed:
            bench.generate_fixture(Path(directory), True, "list.10")
            written = [call.args[1] for call in mixed.call_args_list if call.kwargs.get("write", True)]
            self.assertEqual(written, [10, 100, 1000, 100000])

    def test_download_and_read_share_the_same_payload_as_an_unfiltered_run(self):
        # Keep Repository checks small. Substitute short draws and tiny folders for the large fixture.
        mixed, tree = bench.mixed_folder, bench.tree
        def small_folder(path, count, rng, **kwargs):
            mixed(path, 2, rng, **kwargs)
        def small_tree(path, depth, rng, **kwargs):
            tree(path, 0, rng, **kwargs)
        with tempfile.TemporaryDirectory() as directory, patch.object(bench, "mixed_folder", small_folder), \
                patch.object(bench, "tree", small_tree), patch.object(bench, "offline_trees"), \
                patch.object(bench, "text_tree") as texts, patch.object(random.Random, "randbytes", lambda rng, n: bytes([rng.randrange(256)])):
            for only in (None, "download", "read", "new-scenario"):
                root = Path(directory) / str(only)
                bench.generate_fixture(root, False, only)
                if only is None:
                    full = root
                else:
                    for name in ("big-2m.bin", "big-64m.bin"):
                        if (only, name) in (("download", "big-2m.bin"), ("read", "big-64m.bin")):
                            self.assertFalse((root / name).exists())
                        else:
                            self.assertEqual((root / name).read_bytes(), (full / name).read_bytes())
                self.assertEqual((root / "wide").exists(), only in (None, "new-scenario"))
            self.assertEqual(texts.call_count, 2)
