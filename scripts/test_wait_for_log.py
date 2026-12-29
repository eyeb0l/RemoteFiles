import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import wait_for_log


class WaitForLogTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "build.log"

    def test_missing_then_split_marker_without_newline(self):
        def append(piece):
            with self.path.open("ab") as log:
                log.write(piece)
        parts = iter([b"started\xff\n** TEST BU", b"ILD SUCCEEDED **"])
        with patch.object(wait_for_log.time, "sleep", side_effect=lambda _: append(next(parts))):
            self.assertTrue(wait_for_log.wait_for_log(self.path, b"TEST BUILD SUCCEEDED", 5))

    def test_existing_marker_across_chunk_boundary(self):
        self.path.write_bytes(b"x" * 65535 + b"done")
        self.assertTrue(wait_for_log.wait_for_log(self.path, b"done", 5))

    def test_truncate_and_replace_discard_partial_match(self):
        for replace in (True, False):
            with self.subTest(replace=replace):
                self.path.write_bytes(b"old start")
                def update(_):
                    if replace:
                        fresh = self.path.with_suffix(".new")
                        fresh.write_bytes(b"end" + b"x" * 12)
                        fresh.replace(self.path)
                    else:
                        self.path.write_bytes(b"end")
                with patch.object(wait_for_log.time, "sleep", side_effect=update), \
                     patch.object(wait_for_log.time, "monotonic", side_effect=[0, 0, 0, 1, 1]):
                    self.assertFalse(wait_for_log.wait_for_log(self.path, b"startend", 1))

    def test_no_match_sleeps_only_until_deadline(self):
        with patch.object(wait_for_log.time, "sleep") as sleep, \
             patch.object(wait_for_log.time, "monotonic", side_effect=[0, 0, 0.02]):
            self.assertFalse(wait_for_log.wait_for_log(self.path, b"end", 0.02))
        sleep.assert_called_once_with(0.02)

    def test_does_not_block_on_a_pipe(self):
        os.mkfifo(self.path)
        with self.assertRaisesRegex(ValueError, "regular log"):
            wait_for_log.wait_for_log(self.path, b"end", 1)


if __name__ == "__main__":
    unittest.main()
