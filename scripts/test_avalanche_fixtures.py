import hashlib
import os
from pathlib import Path
import tempfile
import unicodedata
import unittest
from unittest.mock import patch
import zlib

import avalanche_fixtures as fixtures
from avalanche_fixtures import generate, manifest, verify


class FixtureTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name)
        self.root = self.base / "fixture"

    def test_invalid_parameters_never_create_a_root(self):
        for count in (0, -1, 50_001, True, 1.5):
            with self.subTest(count=count), self.assertRaises(ValueError):
                generate(self.root, count, "1", "wide")
        for size in ("", " 2", "-1", "+5", "0x10", "1_000", "1.0", "２", "Mixed", 1024):
            with self.subTest(size=size), self.assertRaises(ValueError):
                generate(self.root, 1, size, "wide")
        with self.assertRaises(ValueError):
            generate(self.root, 1, "0", "other")
        self.assertFalse(self.root.exists())

    def test_refuses_existing_roots_without_modifying_them(self):
        self.root.mkdir()
        existing = self.root / "keep"
        existing.write_bytes(b"original")
        link = self.base / "link"
        link.symlink_to(self.root)
        dangling = self.base / "dangling"
        dangling.symlink_to(self.base / "absent")
        for root in (self.root, existing, link, dangling):
            with self.subTest(root=root), self.assertRaises(FileExistsError):
                generate(root, 1, "0", "wide")
        self.assertEqual(list(self.root.iterdir()), [existing])
        self.assertEqual(existing.read_bytes(), b"original")
        self.assertFalse(dangling.exists())

    def test_wide_sizes_names_and_hashes(self):
        for size in ("0", "1", "2", "0019", "1024", "4096", "8192", "16384", "65536"):
            with self.subTest(size=size):
                root = self.base / size
                self.assertIsNone(generate(root, 4, size, "wide"))
                files = list(root.iterdir())
                self.assertEqual(len(files), 4)
                self.assertTrue(any(p.name.startswith(".") for p in files))
                self.assertTrue(any(" " in p.name and not p.name.isascii() for p in files))
                data = {p.name: p.read_bytes() for p in files}
                self.assertEqual({len(content) for content in data.values()}, {int(size)})
                self.assertEqual(len(set(data.values())), 4 if int(size) else 1)
                self.assertEqual(manifest(root), {
                    name: (len(content), hashlib.sha256(content).hexdigest()) for name, content in data.items()
                })

    def test_nested_profiles_have_empty_directories_and_exact_depths(self):
        for shape, depth in (("deep", 16), ("extreme", 64), ("tree", 3), ("project", 4)):
            for count in (1, 65):
                with self.subTest(shape=shape, count=count):
                    root = self.base / f"{shape}-{count}"
                    generate(root, count, "2", shape)
                    entries = manifest(root)
                    files = [name for name, item in entries.items() if item is not None]
                    folders = [name for name, item in entries.items() if item is None]
                    self.assertEqual(len(files), count)
                    self.assertEqual(len({entries[name] for name in files}), count)
                    self.assertTrue(any(not list((root / name).iterdir()) for name in folders))
                    if shape != "project" or count > 1:
                        self.assertEqual(max(name.count("/") for name in files), depth)
                    if shape in ("deep", "extreme"):
                        deepest = max(files, key=lambda name: name.count("/"))
                        self.assertEqual(len(folders), depth + 1)
                        self.assertEqual(sum(deepest.startswith(name + "/") for name in folders), depth)
                    if shape == "tree" and count > 1:
                        self.assertGreaterEqual(len({name.split("/")[0] for name in files}), 4)

    def test_project_has_scopes_repeated_basenames_and_distinct_payloads(self):
        generate(self.root, 32, "1024", "project")
        entries = manifest(self.root)
        packages = [name for name in entries if name.endswith("/package.json")]
        self.assertEqual(len(packages), 2)
        self.assertEqual(sum(name.startswith("node_modules/@") for name in packages), 1)
        self.assertNotEqual(entries[packages[0]], entries[packages[1]])
        for package in packages:
            for child in ("src", "types", "assets", "docs"):
                self.assertIsNone(entries[str(Path(package).parent / child)])

    def test_rejects_a_wrong_first_manifest_even_if_the_file_count_matches(self):
        generate(self.root, 3, "mixed", "tree")
        observed = manifest(self.root)
        fixtures.verify_plan(observed, 3, "mixed", "tree")
        file = next(name for name, item in observed.items() if item)
        empty = next(name for name in observed if name.endswith("/empty"))
        for entry, new_name in ((file, "other"), (empty, "other")):
            renamed = dict(observed)
            renamed[new_name] = renamed.pop(entry)
            with self.assertRaises(ValueError):
                fixtures.verify_plan(renamed, 3, "mixed", "tree")
        (self.root / file).write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "wrong-sized"):
            fixtures.verify_plan(manifest(self.root), 3, "mixed", "tree")

    def test_mixed_is_reproducible_with_the_same_size_mix_across_profiles(self):
        sizes = []
        for name, shape in (("one", "wide"), ("two", "wide"), ("three", "project")):
            root = self.base / name
            generate(root, 100, "mixed", shape)
            entries = manifest(root)
            sizes.append(sorted(value[0] for value in entries.values() if value is not None))
            if name == "one":
                original = entries
            elif name == "two":
                self.assertIsNone(verify(original, entries))
        self.assertEqual(sizes[0], sizes[1])
        self.assertEqual(sizes[0], sizes[2])
        self.assertLess(sizes[0][50], 4096)
        self.assertLess(sizes[0][90], 65536)
        self.assertGreaterEqual(sizes[0][-1], 256 * 1024)

    def test_multiblock_payload_is_dense_and_a_final_byte_change_is_detected(self):
        length = (1 << 20) + 17
        generate(self.root, 1, str(length), "wide")
        file = next(self.root.iterdir())
        data = file.read_bytes()
        self.assertEqual(len(data), length)
        self.assertGreater(len(zlib.compress(data)), length * 0.99)
        expected = {file.name: (length, hashlib.sha256(data).hexdigest())}
        verify(expected, manifest(self.root))
        with file.open("r+b") as handle:
            handle.seek(-1, os.SEEK_END)
            handle.write(bytes([data[-1] ^ 1]))
        with self.assertRaisesRegex(ValueError, "Mismatch"):
            verify(expected, manifest(self.root))

    def test_full_scale_layouts_cover_every_index_once(self):
        # Check the largest plans without creating 250,000 files in Repository checks.
        for shape in ("wide", "deep", "extreme", "tree", "project"):
            with self.subTest(shape=shape):
                indices = [i for _, files in fixtures._layout(50_000, shape) for i, _ in files]
                self.assertEqual(sorted(indices), list(range(50_000)))


class ManifestTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name)
        self.root = self.base / "result"
        self.root.mkdir()

    def test_independent_tree_includes_empty_hidden_and_nested_entries(self):
        self.assertEqual(manifest(self.root), {})
        (self.root / "nested" / ".empty").mkdir(parents=True)
        (self.root / "nested" / "hello").write_bytes(b"abc")
        (self.root / ".zero").touch()
        expected = {
            "nested": None, "nested/.empty": None,
            "nested/hello": (3, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ".zero": (0, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
        }
        self.assertEqual(manifest(self.root), expected)
        verify(expected, dict(reversed(list(expected.items()))))
        for change in ({"nested": expected[".zero"]}, {"nested/hello": (2, expected["nested/hello"][1])},
                       {".rf-upload-partial": expected[".zero"]}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                verify(expected, {**expected, **change})
        (self.root / "nested" / ".empty").rmdir()
        with self.assertRaisesRegex(ValueError, "Missing"):
            verify(expected, manifest(self.root))

    def test_long_decomposed_and_case_conflicting_names_are_never_folded(self):
        long_name = "x" * 251 + ".bin"
        (self.root / long_name).touch()
        (self.root / "Cafe\u0301").mkdir()
        (self.root / "Case").touch()
        observed = {p.name for p in self.root.iterdir()}
        entries = manifest(self.root)
        self.assertEqual(set(entries), observed)
        spelling = next(name for name in observed if name.startswith("Caf"))
        form = "NFD" if unicodedata.is_normalized("NFC", spelling) else "NFC"
        alternate = unicodedata.normalize(form, spelling)
        for original, changed in ((long_name, long_name[:-1]), (spelling, alternate), ("Case", "case")):
            renamed = dict(entries)
            renamed[changed] = renamed.pop(original)
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                verify(entries, renamed)
        # An insensitive filesystem can collapse two distinct source entries to one.
        with self.assertRaises(ValueError):
            verify({**entries, "case": entries["Case"]}, entries)

    def test_rejects_traversal_and_non_relative_keys(self):
        for name in ("", ".", "..", "/absolute", "a/../b", "a/./b", "a//b", "a/", "a\0b"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                verify({name: None}, {name: None})
        root = self.root / ".." / "escape"
        with self.assertRaises(ValueError):
            generate(root, 1, "0", "wide")
        self.assertFalse((self.base / "escape").exists())
        with self.assertRaises(ValueError):
            manifest(self.root / "..")

    def test_rejects_symlinks_special_files_and_non_directory_roots(self):
        outside = self.base / "outside"
        outside.write_bytes(b"elsewhere")
        link = self.root / "link"
        for target in (outside, self.base, self.base / "missing"):
            link.symlink_to(target)
            for root in (self.root, link):
                with self.subTest(target=target, root=root), self.assertRaises(ValueError):
                    manifest(root)
            link.unlink()
        with self.assertRaises(ValueError):
            manifest(outside)
        os.mkfifo(self.root / "pipe")
        with self.assertRaises(ValueError):
            manifest(self.root)

    def test_copy_must_be_independent_even_when_all_bytes_match(self):
        source = self.base / "source"
        generate(source, 1, "1024", "wide")
        expected = manifest(source)
        original = next(source.iterdir())
        output = self.root / original.name
        os.link(original, output)
        for tree in (self.root, source):
            with self.subTest(tree=tree), self.assertRaisesRegex(ValueError, "Hard-linked"):
                manifest(tree)
        output.unlink()
        partial = self.root / ".partial"
        partial.write_bytes(original.read_bytes())
        os.link(partial, output)
        partial.unlink()
        verify(expected, manifest(self.root))
        verify(expected, manifest(source))

    def test_swapping_an_entry_for_a_symlink_between_stat_and_open_never_reads_it(self):
        real_open = os.open

        def swap(name, flags, **kwargs):
            if name == victim.name:
                victim.rename(saved)
                victim.symlink_to(saved)
            return real_open(name, flags, **kwargs)

        for kind in ("file", "directory"):
            victim = self.root / kind
            saved = self.base / kind
            if kind == "directory":
                victim.mkdir()
                (victim / "content").write_bytes(b"original")
            else:
                victim.write_bytes(b"original")
            with self.subTest(kind=kind), patch.object(os, "open", side_effect=swap), \
                    patch.object(os, "read", side_effect=AssertionError("read through link")):
                with self.assertRaises(OSError):
                    manifest(self.root)
            self.assertTrue(victim.is_symlink())
            victim.unlink()

    def test_failure_to_read_short_read_and_unlink_while_open_all_fail(self):
        file = self.root / "source"
        file.write_bytes(b"hello")
        with patch.object(os, "read", side_effect=PermissionError), self.assertRaises(PermissionError):
            manifest(self.root)
        with patch.object(os, "read", return_value=b""), self.assertRaises(ValueError):
            manifest(self.root)
        real_read = os.read

        def disappear(fd, length):
            data = real_read(fd, length)
            if data:
                file.unlink()
            return data

        with patch.object(os, "read", side_effect=disappear), self.assertRaises(FileNotFoundError):
            manifest(self.root)


if __name__ == "__main__":
    unittest.main()
