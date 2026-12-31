import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from agent_hint import hint

ROOT = Path(__file__).resolve().parents[1]
TEST = "xcodebuild test -destination 'platform=iOS Simulator,id=DEVICE' -only-testing:RemoteFilesTests/Example/testOne"


class AgentHintTests(unittest.TestCase):
    def test_project_hooks_return_only_context_from_a_subdirectory(self):
        for config in (".codex/hooks.json", ".claude/settings.json"):
            group, = json.loads((ROOT / config).read_text())["hooks"]["PreToolUse"]
            self.assertEqual(group["matcher"], "^Bash$")
            hook, = group["hooks"]
            self.assertEqual(hook["type"], "command")
            env = dict(os.environ, CLAUDE_PROJECT_DIR=str(ROOT))
            def invoke(payload):
                result = subprocess.run(["/bin/sh", "-c", hook["command"]], input=payload, cwd=ROOT / "scripts",
                                        env=env, capture_output=True, text=True, check=True, timeout=5)
                self.assertEqual(result.stderr, "")
                return result.stdout

            def event(command):
                return json.dumps({"hook_event_name": "PreToolUse", "tool_name": "Bash",
                                   "tool_input": {"command": command}}, indent=2)

            with self.subTest(config=config), tempfile.TemporaryDirectory() as directory:
                sentinel = Path(directory) / "executed"
                for command, expected in [
                        (f"swift test --filter 'PRIVATE$(touch {sentinel})'", "local_build.py swift"),
                        (TEST, "local_build.py xcode"),
                        ("until grep -q 'built' build.log; do sleep 5; done", "wait_for_log.py")]:
                    output = json.loads(invoke(event(command)))
                    self.assertEqual(set(output), {"hookSpecificOutput"})
                    context = output["hookSpecificOutput"]
                    self.assertEqual(set(context), {"hookEventName", "additionalContext"})
                    self.assertEqual(context["hookEventName"], "PreToolUse")
                    self.assertIn(expected, context["additionalContext"])
                    self.assertNotIn("PRIVATE", context["additionalContext"])
                self.assertFalse(sentinel.exists())
                for payload in [event("git status"), event("python3 scripts/local_build.py swift --filter Case"),
                                event("swift test --filter One").replace("Bash", "Edit"), '{"bad":"--filter"',
                                event("swift test --filter 'broken")]:
                    self.assertEqual(invoke(payload), "")

    def test_compatible_variants(self):
        for command, expected in [
                ("scripts/test-openssh.sh swift test -j 2 --force-resolved-versions --filter 'One|Two'", "fixture"),
                ("xcrun swift test --filter=One", "local_build.py swift"),
                ("xcrun " + TEST, "--simulator"),
                ("xcodebuild -destination 'generic/platform=iOS Simulator' -only-testing:RemoteFilesUITests build-for-testing",
                 "without launching"),
                ("for i in 1 2 3; do grep -q done output && break; sleep 5; done", "wait_for_log.py"),
                ("while ! grep -Fq done output; do sleep 10; done", "wait_for_log.py"),
                ("swift build -c release", "--force-resolved-versions"),
                ("xcodebuild -project RemoteFiles.xcodeproj -derivedDataPath DD build", "-onlyUsePackageVersionsFromResolvedFile"),
                ("find ~/Developer -name '*.md'", "git ls-files")]:
            with self.subTest(command=command):
                self.assertIn(expected, hint(command))

    def test_custom_checks_and_non_commands_are_quiet(self):
        for command in ["swift test", "swift test -c release --filter One", "swift test --filter Case --skip-build",
                        "swift build -j 2 --force-resolved-versions",
                        "xcodebuild -project RemoteFiles.xcodeproj -derivedDataPath DD -onlyUsePackageVersionsFromResolvedFile build",
                        "rg pattern Sources/",
                        "swift test --filter One --filter Two", "swift test --scratch-path=custom --filter Case",
                        TEST.replace("iOS Simulator", "iOS"), TEST.replace(" test ", " test-without-building "),
                        TEST + " -configuration Release", TEST + " -only-testing:RemoteFilesTests/Other",
                        TEST + " -resultBundlePath Result", TEST + " -skip-testing:RemoteFilesTests/Other",
                        "echo 'swift test --filter Example'", "grep -q done output", "sleep 1", ""]:
            with self.subTest(command=command):
                self.assertIsNone(hint(command))

    def test_claude_reads_the_same_instructions(self):
        self.assertEqual((ROOT / "CLAUDE.md").read_text().strip(), "@AGENTS.md")
        self.assertTrue((ROOT / "AGENTS.md").is_file())


if __name__ == "__main__":
    unittest.main()
