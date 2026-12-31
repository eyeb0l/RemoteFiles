"""Deterministic local transfer fixtures and an independent, full-content verifier.

The caller supplies a trusted parent directory and owns the disposable root,
including cleanup after a failed write. Capture manifests outside transfer timing.
"""
from __future__ import annotations

from contextlib import contextmanager, suppress
import hashlib
import os
from pathlib import Path
import stat
from typing import Optional


Manifest = dict[str, Optional[tuple[int, str]]]
_DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
_BLOCK = 256 * 1024
_DEPTH = {"deep": 16, "extreme": 64}
_PACKAGE = (
    "package.json", "README.md", "src/index.ts", "types/index.d.ts",
    "docs/Getting started.md", "assets/東京.svg", ".npmignore", "LICENSE",
    "src/config.ts", "src/helpers.ts", "src/parser.ts", "types/parser.d.ts",
    "docs/API.md", "assets/banner.png", "dist/index.js", "dist/index.js.map",
)


def _mixed_size(index: int) -> int:
    """Use the same synthetic size distribution for every shape and generation order."""
    sample = hashlib.sha256(f"size/{index}".encode()).digest()
    offset, percentile = divmod(int.from_bytes(sample[:8], "little"), 100)
    # 70% tiny, 20% small, 9% medium, 1% large (256 KiB to 2 MiB).
    if percentile < 70:
        return 64 + offset % (4096 - 64)
    if percentile < 90:
        return 4096 + offset % (16384 - 4096)
    if percentile < 99:
        return 16384 + offset % (65536 - 16384)
    return (256 << 10) + offset % ((2 << 20) - (256 << 10))


def _write(handle, relative: str, index: int, length: int) -> None:
    # An odd multiplier permutes the low 8 and 16 bits. Even very short files
    # are distinct up to the number of possible payloads of that length.
    handle.write(((index * 40503 + 97) & 0xffff).to_bytes(2, "little")[:length])
    seed = relative.encode() + b"\0"
    for position in range(2, length, _BLOCK):
        block = hashlib.shake_256(seed + position.to_bytes(8, "little"))
        handle.write(block.digest(min(_BLOCK, length - position)))


def _name(index: int) -> str:
    stem = {1: "東京 notes", 2: ".hidden"}.get(index % 32, "file")
    return f"{stem}-{index:05d}.bin"


def _layout(count: int, shape: str):
    """Yield directories and their (index, filename) pairs, one group at a time."""
    if shape == "wide":
        yield "", ((i, _name(i)) for i in range(count))
    elif shape in _DEPTH:
        yield "empty", ()
        depth = _DEPTH[shape]
        levels = [f"d{level:02d}" for level in range(1, depth + 1)]
        for first in range(min(count, depth)):
            # Even a one-file fixture reaches the full requested depth.
            yield "/".join(levels[:depth - first]), ((i, _name(i)) for i in range(first, count, depth))
    elif shape == "tree":
        yield "group 0/empty", ()
        leaves = min(6 * 4 * 4, max(6, (count + 7) // 8))
        for first in range(min(count, leaves)):
            folder = f"group {first % 6}/section-{first // 6 % 4}/set-{first // 24}"
            yield folder, ((i, _name(i)) for i in range(first, count, leaves))
    else:
        yield "node_modules/.cache", ()
        # Interleave each unscoped package with a scoped sibling. Reused
        # basenames exercise path-sensitive checks across many distinct modules.
        for pair, start in enumerate(range(0, count, 2 * len(_PACKAGE))):
            for parity, scope in enumerate(("", f"@team-{pair % 8}/")):
                module = f"node_modules/{scope}module-{pair:04d}"
                groups = {}
                for i, path in zip(range(start + parity, count, 2), _PACKAGE):
                    parent, _, name = path.rpartition("/")
                    groups.setdefault(parent, []).append((i, name))
                for parent, files in groups.items():
                    yield f"{module}/{parent}" if parent else module, files


@contextmanager
def _output_folder(root: int, relative: str):
    folder = os.dup(root)
    try:
        for part in Path(relative).parts:
            with suppress(FileExistsError):
                os.mkdir(part, dir_fd=folder)
            child = os.open(part, _DIRECTORY, dir_fd=folder)
            os.close(folder)
            folder = child
        yield folder
    finally:
        os.close(folder)


def generate(root: Path, count: int, size: str, shape: str) -> None:
    """Create a fresh child of an existing directory. The caller owns cleanup."""
    if ".." in root.parts:
        raise ValueError("Root must not contain '..'")
    if type(count) is not int or not 1 <= count <= 50_000:
        raise ValueError("Expected a file count from 1 to 50000")
    if shape not in ("wide", "deep", "extreme", "tree", "project"):
        raise ValueError(f"Unknown fixture shape: {shape!r}")
    if not isinstance(size, str) or not (size == "mixed" or (size.isascii() and size.isdecimal())):
        raise ValueError("Expected 'mixed' or a decimal byte count")
    fixed = None if size == "mixed" else int(size)
    root.mkdir()
    descriptor = os.open(root, _DIRECTORY)
    try:
        for relative, files in _layout(count, shape):
            with _output_folder(descriptor, relative) as folder:
                for index, name in files:
                    length = _mixed_size(index) if fixed is None else fixed
                    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644, dir_fd=folder)
                    with os.fdopen(fd, "wb") as handle:
                        _write(handle, f"{relative}/{name}" if relative else name, index, length)
    finally:
        os.close(descriptor)


def manifest(root: Path) -> Manifest:
    """Hash every regular file in a quiescent tree, preserving the observed POSIX spelling."""
    if ".." in root.parts:
        raise ValueError("Root must not contain '..'")
    result = {}

    def visit(parent, name, relative):
        before = os.stat(name, dir_fd=parent, follow_symlinks=False)
        directory = stat.S_ISDIR(before.st_mode)
        if not directory and (not relative or not stat.S_ISREG(before.st_mode)):
            raise ValueError(f"Unexpected entry type: {relative or root!r}")
        # A hard link to a source file has a perfect digest but is not an
        # independent copy. Publication must have retired its partial by now.
        if not directory and before.st_nlink != 1:
            raise ValueError(f"Hard-linked fixture file: {relative!r}")
        flags = _DIRECTORY if directory else os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        fd = os.open(name, flags, dir_fd=parent)
        try:
            if not os.path.samestat(before, os.fstat(fd)):
                raise ValueError(f"Entry replaced while opening: {relative or root!r}")
            if directory:
                if relative:
                    result[relative] = None
                with os.scandir(fd) as entries:
                    for entry in entries:
                        if entry.name in ("", ".", "..") or "/" in entry.name:
                            raise ValueError(f"Invalid directory entry: {entry.name!r}")
                        child = f"{relative}/{entry.name}" if relative else entry.name
                        visit(fd, entry.name, child)
            else:
                digest = hashlib.sha256()
                length = 0
                while chunk := os.read(fd, _BLOCK):
                    digest.update(chunk)
                    length += len(chunk)
                if length != before.st_size:
                    raise ValueError(f"Unexpected file length: {relative!r}")
                result[relative] = (length, digest.hexdigest())
            # Recheck the name, not just the open descriptor: unlinking an open
            # file does not stop a successful read of its old contents.
            after = os.stat(name, dir_fd=parent, follow_symlinks=False)
            if (not os.path.samestat(before, after) or before.st_size != after.st_size or before.st_nlink != after.st_nlink
                    or before.st_mtime_ns != after.st_mtime_ns or before.st_ctime_ns != after.st_ctime_ns):
                raise ValueError(f"Entry changed during verification: {relative or root!r}")
        finally:
            os.close(fd)

    visit(None, root, "")
    return result


def verify_plan(observed: Manifest, count: int, size: str, shape: str) -> None:
    """Check the first source inventory against the plan before using it as the reference."""
    fixed = None if size == "mixed" else int(size)
    directories = set()
    for folder, files in _layout(count, shape):
        parent = Path(folder)
        directories.update(p.as_posix() for p in (parent, *parent.parents) if p.parts)
        for index, name in files:
            path = f"{folder}/{name}" if folder else name
            item = observed.get(path)
            length = _mixed_size(index) if fixed is None else fixed
            if item is None or item[0] != length:
                raise ValueError(f"Missing or wrong-sized fixture file: {path!r}")
    if len(observed) != count + len(directories) or any(p not in observed or observed[p] is not None for p in directories):
        raise ValueError("Unexpected fixture inventory")


def verify(expected: Manifest, actual: Manifest) -> None:
    """Require exact relative names, directory membership, lengths and SHA-256 hashes."""
    for path, value in expected.items():
        if any(part in ("", ".", "..") for part in path.split("/")) or "\0" in path:
            raise ValueError(f"Invalid manifest path: {path!r}")
        if path not in actual:
            raise ValueError(f"Missing entry: {path!r}")
        if value != actual[path]:
            raise ValueError(f"Mismatch for {path!r}: expected {value!r}, got {actual[path]!r}")
    for path in actual:
        if path not in expected:
            raise ValueError(f"Unexpected entry: {path!r}")
