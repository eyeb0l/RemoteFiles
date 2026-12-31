import argparse
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest

import local_build as build


class LocalBuildTests(unittest.TestCase):
    def test_switching_trees_compares_bytes_and_removes_old_inputs(self):
        with tempfile.TemporaryDirectory() as directory:
            source, mirror = (Path(directory) / name for name in ("source", "mirror"))
            source.mkdir()
            test = source / "Case.swift"
            test.write_text("old")
            (source / ".build").mkdir()
            build.sync(source, mirror)
            cached = mirror / test.name
            os.utime(cached, (100, 100))
            build.sync(source, mirror)
            self.assertEqual(cached.stat().st_mtime, 100)
            self.assertFalse((mirror / ".build").exists())
            test.write_text("new")
            os.utime(test, (100, 100))
            build.sync(source, mirror)
            self.assertEqual(cached.read_text(), "new")
            test.unlink()
            (source / "New.swift").write_text("added")
            build.sync(source, mirror)
            self.assertFalse(cached.exists())
            self.assertEqual((mirror / "New.swift").read_text(), "added")

    def test_rejects_links_in_either_tree(self):
        with tempfile.TemporaryDirectory() as directory:
            link, file = (Path(directory) / name for name in ("link", "file"))
            file.write_text("content")
            link.symlink_to(file)
            with self.assertRaises(ValueError):
                build.sync(link, file)
            with self.assertRaises(ValueError):
                build.sync(file, link)

    def test_busy_cache_stops_before_touching_source(self):
        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory)
            with (cache / "lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                with self.assertRaisesRegex(SystemExit, "cache busy"):
                    build.run(None, cache)
                self.assertFalse((cache / "source").exists())

    def test_wait_acquires_lock_once_holder_releases(self):
        with tempfile.TemporaryDirectory() as directory:
            lock_path = Path(directory) / "lock"
            holder = lock_path.open("a")
            fcntl.flock(holder, fcntl.LOCK_EX)

            def release_soon():
                time.sleep(0.3)
                fcntl.flock(holder, fcntl.LOCK_UN)
                holder.close()

            t = threading.Thread(target=release_soon)
            t.start()
            try:
                with lock_path.open("a") as waiter:
                    build.acquire_lock(waiter, wait_seconds=5.0)
                    fcntl.flock(waiter, fcntl.LOCK_UN)
            finally:
                t.join()

    def test_sync_resolved_pins_copies_to_xcode_workspace_and_hashes(self):
        with tempfile.TemporaryDirectory() as directory:
            src = Path(directory)
            payload = {"pins": [{"identity": "swift-nio", "state": {"version": "2.103.0"}}], "version": 2}
            (src / "Package.resolved").write_text(json.dumps(payload))
            digest = build.sync_resolved_pins(src)
            self.assertEqual(len(digest), 64)
            xcode_resolved = src / build.XCODE_RESOLVED
            self.assertTrue(xcode_resolved.is_file())
            self.assertEqual(json.loads(xcode_resolved.read_text()), payload)

    def test_commands_always_rebuild_and_preserve_selection(self):
        cache = Path("/path with spaces")
        swift = build.command(argparse.Namespace(action="swift", filter="One|Two"), cache)
        self.assertEqual(swift, ["swift", "test", "-j", "2", "--force-resolved-versions", "--filter", "One|Two"])
        swift_rel = build.command(argparse.Namespace(action="swift", filter="One", configuration="Release"), cache)
        self.assertEqual(swift_rel, ["swift", "test", "-j", "2", "--force-resolved-versions", "-c", "release", "--filter", "One"])
        for bundle, scheme in build.SCHEMES.items():
            args = argparse.Namespace(action="xcode", only=bundle + "/Example/testOne", simulator=None)
            compile_only = build.command(args, cache)
            self.assertEqual(compile_only[-1], "build-for-testing")
            self.assertIn("generic/platform=iOS Simulator", compile_only)
            args.simulator = "dedicated"
            run = build.command(args, cache)
            self.assertEqual(run[-1], "test")
            self.assertIn("platform=iOS Simulator,id=dedicated", run)
            for command in (compile_only, run):
                self.assertIn("-only-testing:" + args.only, command)
                self.assertIn("-onlyUsePackageVersionsFromResolvedFile", command)
                self.assertIn(str(cache / "DerivedData"), command)
                self.assertEqual(command[command.index("-scheme") + 1], scheme)

    def test_xcode_supports_multiple_selections_and_release_testability(self):
        cache = Path("/tmp/cache")
        args = argparse.Namespace(
            action="xcode",
            only=["RemoteFilesTests/A", "RemoteFilesTests/B"],
            simulator=None,
            configuration="Release",
        )
        cmd = build.command(args, cache)
        self.assertIn("-configuration", cmd)
        self.assertEqual(cmd[cmd.index("-configuration") + 1], "Release")
        self.assertIn("ENABLE_TESTABILITY=YES", cmd)
        self.assertIn("-only-testing:RemoteFilesTests/A", cmd)
        self.assertIn("-only-testing:RemoteFilesTests/B", cmd)

        mixed = argparse.Namespace(
            action="xcode",
            only=["RemoteFilesTests/A", "RemoteFilesUITests/B"],
            simulator=None,
        )
        with self.assertRaises(ValueError):
            build.command(mixed, cache)

    def test_fail_on_unexpected_skip_fails_even_when_producer_exits_zero(self):
        with self.assertRaises(SystemExit) as ctx:
            build.run_checking_skips(
                [sys.executable, "-c", "print(\"Test Case '-[X testBench]' skipped (0.001 seconds).\")"]
            )
        self.assertEqual(ctx.exception.code, 1)

        with self.assertRaises(SystemExit) as ctx_ok:
            build.run_checking_skips(
                [sys.executable, "-c", "print(\"Test Case '-[X testPass]' passed (0.001 seconds).\")"]
            )
        self.assertEqual(ctx_ok.exception.code, 0)

    def test_fail_on_unexpected_skip_terminates_child_and_holds_lock_until_stopped(self):
        with tempfile.TemporaryDirectory() as directory:
            lock_path = Path(directory) / "lock"
            child_pid_file = Path(directory) / "child.pid"
            child_script = Path(directory) / "child.py"
            child_script.write_text(
                "import os, sys, time\n"
                "with open(sys.argv[1], 'w') as fh:\n"
                "    fh.write(str(os.getpid()))\n"
                "time.sleep(30)\n"
            )
            wrapper_script = Path(directory) / "wrapper.py"
            wrapper_script.write_text(
                "import fcntl, sys\n"
                "sys.path.insert(0, 'scripts')\n"
                "import local_build as b\n"
                "with open(sys.argv[1], 'a') as lk:\n"
                "    fcntl.flock(lk, fcntl.LOCK_EX)\n"
                "    b.run_checking_skips([sys.executable, sys.argv[2], sys.argv[3]], lock_fd=lk.fileno())\n"
            )
            wrapper = subprocess.Popen(
                [sys.executable, "-B", str(wrapper_script), str(lock_path), str(child_script), str(child_pid_file)],
                cwd=build.ROOT,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                deadline = time.monotonic() + 10
                while not child_pid_file.is_file() and time.monotonic() < deadline:
                    time.sleep(0.05)
                self.assertTrue(child_pid_file.is_file(), f"wrapper stderr={wrapper.stderr.read() if wrapper.poll() is not None else 'running'}")
                child_pid = int(child_pid_file.read_text().strip())

                # Lock must be held while running.
                with lock_path.open("a") as probe:
                    with self.assertRaises(BlockingIOError):
                        fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)

                wrapper.send_signal(signal.SIGTERM)
                wrapper.wait(timeout=10)
                # Child must already be dead when wrapper exits, and lock is now free.
                with self.assertRaises(ProcessLookupError):
                    os.kill(child_pid, 0)
                with lock_path.open("a") as probe:
                    fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    fcntl.flock(probe, fcntl.LOCK_UN)
            finally:
                if wrapper.poll() is None:
                    wrapper.kill()
                    wrapper.wait(timeout=5)
                if wrapper.stdout:
                    wrapper.stdout.close()
                if wrapper.stderr:
                    wrapper.stderr.close()


if __name__ == "__main__":
    unittest.main()
