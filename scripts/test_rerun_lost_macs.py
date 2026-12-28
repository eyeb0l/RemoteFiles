import contextlib
import importlib.util
import io
import os
from pathlib import Path
import re
import unittest
from unittest import mock

import gate_guard
import rerun_lost_macs

ROOT = Path(__file__).resolve().parents[1]
EXIT = {"annotation_level": "failure", "title": "", "message": "Process completed with exit code 1."}
LOST = {"annotation_level": "failure", "title": "", "message": rerun_lost_macs.LOST + " Anything in your workflow that terminates the runner process can cause this error."}
STOPPED = {"annotation_level": "failure", "title": rerun_lost_macs.STOPPED, "message": "No test was started."}


class RerunLostMacsTests(unittest.TestCase):
    def decide(self, failed, others=(), steps=("success", None), **changes):
        """Run the script over failed jobs, given as {name: annotations}, and return (whether it re-ran them, output)."""
        run = {"id": 100, "status": "completed", "conclusion": "failure", "run_attempt": 1, "workflow_id": 9, "event": "pull_request",
               "head_branch": "fix/a&b", "repository": {"full_name": "owner/repository"},
               "head_repository": {"full_name": "owner/repository"}, **changes}
        jobs = [{"id": 1, "name": "Repository checks", "conclusion": "success"}, {"id": 2, "name": "Acceptance / voiceover", "conclusion": "skipped"},
                {"id": 3, "name": "CI gate", "conclusion": "failure"}]
        jobs += [{"id": 10 + index, "name": name, "conclusion": "failure", "steps": [{"conclusion": step} for step in steps]}
                 for index, name in enumerate(failed)]
        root = "repos/owner/repository/"
        answers = {root + "actions/runs/100": run,
                   root + "actions/runs/100/jobs?filter=latest&per_page=100": {"total_count": len(jobs), "jobs": jobs},
                   root + "actions/workflows/9/runs?branch=fix%2Fa%26b&per_page=50": {"workflow_runs": [run, *others]}}
        answers |= {f"{root}check-runs/{10 + index}/annotations?per_page=100": notes for index, notes in enumerate(failed.values())}
        posted = []

        def api(path, *options):
            if options:
                posted.append((path, options))
                return None
            return answers[path]

        output = io.StringIO()
        with mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "owner/repository", "RUN_ID": "100"}), contextlib.redirect_stdout(output):
            self.assertEqual(rerun_lost_macs.main(api), 0)
        self.assertIn(posted, ([], [(root + "actions/runs/100/rerun-failed-jobs", ("--method", "POST"))]))
        return bool(posted), output.getvalue()

    def test_reruns_jobs_whose_macs_were_lost_or_stopped_answering(self):
        self.assertTrue(self.decide({"Quick / simulator-core": [LOST]})[0])
        self.assertTrue(self.decide({"Quick / simulator-core": [EXIT, STOPPED], "Acceptance / simulator-ui 1/3": [LOST]}, run_attempt=2)[0])

    def test_any_other_failure_leaves_the_run_alone(self):
        for annotations in ([EXIT], []):
            with self.subTest(annotations=annotations):
                reran, output = self.decide({"Quick / simulator-core": [LOST], "Acceptance / simulator-ui 1/3": annotations})
                self.assertFalse(reran)
                self.assertIn("simulator-ui 1/3 failed for another reason", output)
        self.assertFalse(self.decide({})[0])

    def test_a_failure_before_the_mac_was_lost_still_counts(self):
        self.assertFalse(self.decide({"Quick / simulator-core": [EXIT, LOST]})[0])
        self.assertFalse(self.decide({"Quick / simulator-core": [LOST]}, steps=("failure", None))[0])
        warning = {"annotation_level": "warning", "title": "", "message": "No files were found"}
        self.assertTrue(self.decide({"Quick / simulator-core": [warning, LOST]})[0])

    def test_runs_that_are_not_ours_to_repeat_are_left_alone(self):
        for changes in ({"run_attempt": 3}, {"status": "in_progress", "conclusion": None}, {"conclusion": "cancelled"},
                        {"head_repository": {"full_name": "fork/repository"}}, {"head_repository": None}):
            with self.subTest(changes=changes):
                self.assertFalse(self.decide({"Quick / simulator-core": [LOST]}, **changes)[0])

    def test_a_rerun_never_cancels_a_newer_run(self):
        failed = {"Quick / simulator-core": [LOST]}
        self.assertFalse(self.decide(failed, [{"id": 101, "event": "pull_request"}])[0])
        self.assertTrue(self.decide(failed, [{"id": 99, "event": "pull_request"}, {"id": 101, "event": "schedule"}])[0])
        self.assertFalse(self.decide(failed, [{"id": 101, "event": "schedule"}], event="schedule")[0])

    def test_the_workflow_and_the_runner_use_the_names_this_script_looks_for(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        workflow = (ROOT / ".github/workflows/rerun-lost-macs.yml").read_text()
        self.assertIn("name: " + rerun_lost_macs.GATE_JOB + "\n", ci)
        self.assertEqual(re.search(r"workflows: \[(.*)\]", workflow).group(1), re.search(r"^name: (.*)$", ci, re.M).group(1))
        self.assertNotIn("ref:", workflow)
        specification = importlib.util.spec_from_file_location("acceptance", ROOT / "scripts/test-acceptance.py")
        acceptance = importlib.util.module_from_spec(specification)
        specification.loader.exec_module(acceptance)
        output = io.StringIO()
        with mock.patch.object(acceptance, "host_responds", return_value=False), contextlib.redirect_stdout(output), \
             self.assertRaisesRegex(RuntimeError, "stopped answering"):
            acceptance.require_host()
        self.assertIn("::error title=" + rerun_lost_macs.STOPPED + "::", output.getvalue())

    def test_both_files_belong_to_the_gate(self):
        for path in (".github/workflows/rerun-lost-macs.yml", "scripts/rerun_lost_macs.py"):
            self.assertTrue(gate_guard.gate_paths([{"filename": path}]), path)


if __name__ == "__main__":
    unittest.main()
