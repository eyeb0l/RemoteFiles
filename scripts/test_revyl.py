import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import revyl


CONFIG = {"configuration": {
    "session": {"idle_timeout_seconds": 300},
    "build": {"profiles": {"preview": {"ios": {
        "app_id": "existing",
        "build_commands": ["xcodebuild -destination 'generic/platform=iOS Simulator' build"],
        "output_path": "DerivedData-Revyl/Build/Products/Debug-iphonesimulator/RemoteFiles.app",
    }}}},
}}
FREE = {"plan": "free", "payg_enrolled": False, "free_minutes": {"ios_left": 60}}
TARGETS = {"ios": [{"Model": "iPhone 18 Pro", "Runtime": "iOS 27.0"},
                   {"Model": "iPhone 18 Pro", "Runtime": "iOS 26.2"},
                   {"Model": "iPad", "Runtime": "iOS 26.2"}]}


class RevylCommandTests(unittest.TestCase):
    def test_only_shared_configuration_is_trackable(self):
        private = [".revyl/scripts/.env", ".revyl/modules/.env.production", ".revyl/tests/test.p12",
                   ".revyl/build.lock"]
        ignored = subprocess.check_output(
            ["git", "check-ignore", "--no-index", *private, ".revyl/config.yaml", ".revyl/.gitignore"],
            cwd=revyl.ROOT, text=True)
        self.assertEqual(ignored.splitlines(), private)

    def test_upload_error_shows_host_without_signed_url(self):
        error = 'Put "https://storage.example/org/build.zip?X-Amz-Signature=secret": i/o timeout'
        with patch.object(revyl.subprocess, "run", return_value=subprocess.CompletedProcess(
                ["revyl"], 1, stdout="", stderr=error)) as run, patch("sys.stderr", new_callable=io.StringIO) as output:
            with self.assertRaises(subprocess.CalledProcessError):
                revyl.revyl("build", "upload", pass_fds=(7,))
        self.assertEqual(run.call_args.kwargs["pass_fds"], (7,))
        self.assertIn("storage.example", output.getvalue())
        self.assertIn("i/o timeout", output.getvalue())
        self.assertNotIn("secret", output.getvalue())


class RevylTests(unittest.TestCase):
    def setUp(self):
        checkout = tempfile.TemporaryDirectory()
        self.addCleanup(checkout.cleanup)
        root = Path(checkout.name)
        (root / ".revyl").mkdir()
        root_patch = patch.object(revyl, "ROOT", root)
        root_patch.start()
        self.addCleanup(root_patch.stop)
        cli = patch.object(revyl, "revyl")
        run = patch.object(revyl.subprocess, "run")
        self.cli = cli.start()
        self.run = run.start()
        self.addCleanup(cli.stop)
        self.addCleanup(run.stop)

    def test_build_only_never_signs_in_uploads_or_starts_a_session(self):
        self.cli.return_value = CONFIG
        revyl.main(["--build-only"])
        self.cli.assert_called_once_with("config", "show")
        build, verify = self.run.call_args_list
        self.assertEqual(build.args[0], ["xcodebuild", "-destination", "generic/platform=iOS Simulator", "build"])
        self.assertEqual(verify.args[0][0], "codesign")

    def test_unknown_exhausted_or_paid_allowance_stops_before_build(self):
        for billing in ({}, {**FREE, "payg_enrolled": True}, {**FREE, "plan": "starter"},
                        {**FREE, "free_minutes": None}, {**FREE, "free_minutes": {"ios_left": 0}}):
            with self.subTest(billing=billing), self.assertRaisesRegex(SystemExit, "free iOS minutes"):
                self.cli.side_effect = [CONFIG, {"authenticated": True}, billing]
                revyl.main([])
        self.run.assert_not_called()

    def test_incompatible_model_stops_before_build(self):
        self.cli.side_effect = [CONFIG, {"authenticated": True}, FREE, TARGETS]
        with self.assertRaisesRegex(SystemExit, "No iOS 27"):
            revyl.main(["--model", "iPad"])
        self.run.assert_not_called()

    def test_demo_uses_exact_upload_and_reuses_existing_app(self):
        self.cli.side_effect = [CONFIG, {"authenticated": True}, FREE, TARGETS,
                                {"build": {"build_id": "just-uploaded"}}, FREE]
        revyl.main(["--no-open"])
        upload = self.cli.call_args_list[-2].args
        self.assertEqual(upload[:3], ("build", "upload", "--file"))
        self.assertTrue(upload[3].endswith("/RemoteFiles.app"))
        self.assertEqual(upload[-2:], ("--app", "existing"))
        start = self.run.call_args.args[0]
        self.assertEqual(start[:3], ["revyl", "device", "start"])
        for flag, value in [("--timeout", "300"), ("--build-version-id", "just-uploaded"),
                            ("--os-version", "iOS 27.0")]:
            self.assertEqual(start[start.index(flag) + 1], value)
        self.assertIn("--launch-arg=--demo", start)
        self.assertIn("--no-open", start)

    def test_first_run_rechecks_shared_balance_after_upload(self):
        self.cli.side_effect = [CONFIG, {"authenticated": False}, FREE, TARGETS,
                                {"build": {"build_id": "build"}},
                                {**FREE, "free_minutes": {"ios_left": 0}}]
        with self.assertRaisesRegex(SystemExit, "free iOS minutes"):
            revyl.main([])
        self.assertEqual(self.run.call_args_list[0].args[0], ["revyl", "auth", "login"])
        self.assertEqual(self.run.call_args.args[0][0], "codesign")

    def test_build_only_cannot_replace_verified_bundle_during_upload(self):
        def command(*args, pass_fds=()):
            if args[:2] == ("build", "upload"):
                self.assertEqual(self.run.call_args.args[0][0], "codesign")
                self.assertEqual(self.run.call_args_list[0].kwargs["pass_fds"], pass_fds)
                self.assertEqual(self.run.call_args.kwargs["pass_fds"], pass_fds)
                # Model an uploader still holding its descriptor when its parent exits.
                inherited.append(os.dup(pass_fds[0]))
                with self.assertRaisesRegex(SystemExit, "already building"):
                    revyl.main(["--build-only"])
                self.assertEqual(self.run.call_count, 2)
                raise subprocess.CalledProcessError(1, "upload")
            return {"config": CONFIG, "auth": {"authenticated": True},
                    "billing": FREE, "device": TARGETS}[args[0]]

        inherited = []
        self.cli.side_effect = command
        try:
            with self.assertRaises(subprocess.CalledProcessError):
                revyl.main([])
            with self.assertRaisesRegex(SystemExit, "already building"):
                revyl.main(["--build-only"])
        finally:
            for descriptor in inherited:
                os.close(descriptor)
        # The next build can start once the last process releases the lock.
        revyl.main(["--build-only"])
        self.assertEqual(self.run.call_count, 4)


if __name__ == "__main__":
    unittest.main()
