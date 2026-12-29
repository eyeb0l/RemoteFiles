#!/usr/bin/env python3
"""Run a failed CI run's jobs again when every one of them failed because its Mac did.

Run by .github/workflows/rerun-lost-macs.yml. A run with any other failure is left alone, so no test
that ran and failed gets a second chance. Someone reads those.
"""
import json
import os
import subprocess
import sys
from urllib.parse import quote

# GitHub's annotation on a job whose runner went silent. Such a job keeps no log.
LOST = "The hosted runner lost communication with the server."
# The title scripts/test-acceptance.py gives its own annotation when the Mac stops answering before any test starts.
STOPPED = "Runner stopped answering"
# Fails whenever a job it needs does, so it says nothing of its own.
GATE_JOB = "CI gate"
# The first attempt and two more. A run that loses its Mac three times needs a person.
ATTEMPTS = 3


def gh_api(path, *options):
    output = subprocess.run(["gh", "api", *options, path], check=True, capture_output=True, text=True, timeout=30).stdout
    return json.loads(output) if output.strip() else None


def lost_its_mac(job, annotations):
    """Whether the Mac is all that failed. A test can fail and the Mac be lost afterwards, during the upload."""
    if any(item["title"] == STOPPED for item in annotations):
        return True  # No test started, so the exit code beside it is the same failure.
    failures = [item["message"] for item in annotations if item["annotation_level"] == "failure"]
    return (bool(failures) and all(message.startswith(LOST) for message in failures)
            and all(step["conclusion"] != "failure" for step in job["steps"]))


def reason_to_leave(root, run_id, api):
    """Why this run should not be run again, or None if it should."""
    run = api(f"{root}actions/runs/{run_id}")
    if run["status"] != "completed" or run["conclusion"] != "failure":
        return f"it is {run['status']} with conclusion {run['conclusion']}"
    if (run["head_repository"] or {}).get("full_name") != run["repository"]["full_name"]:
        return "it comes from a fork"
    if run["run_attempt"] >= ATTEMPTS:
        return f"it has had {run['run_attempt']} attempts"
    listing = api(f"{root}actions/runs/{run_id}/jobs?filter=latest&per_page=100")
    if listing["total_count"] != len(listing["jobs"]):
        return "its job listing is incomplete"
    failed = [job for job in listing["jobs"] if job["conclusion"] not in ("success", "skipped") and job["name"] != GATE_JOB]
    if not failed:
        return "no job but the gate failed"
    for job in failed:
        if not lost_its_mac(job, api(f"{root}check-runs/{job['id']}/annotations?per_page=100")):
            return f"{job['name']} failed for another reason"
        print(f"{job['name']} lost its Mac")
    # A re-run joins its concurrency group again and would cancel a newer commit's run. Nightly runs have their own group.
    recent = api(f"{root}actions/workflows/{run['workflow_id']}/runs?branch={quote(run['head_branch'], safe='')}&per_page=50")
    for other in recent["workflow_runs"]:
        if other["id"] > run["id"] and (other["event"] == "schedule") == (run["event"] == "schedule"):
            return f"run {other['id']} is newer"
    return None


def main(api=gh_api):
    root = f"repos/{os.environ['GITHUB_REPOSITORY']}/"
    run_id = int(os.environ["RUN_ID"])
    reason = reason_to_leave(root, run_id, api)
    if reason:
        print(f"Run {run_id} is left as it is: {reason}")
        return 0
    api(f"{root}actions/runs/{run_id}/rerun-failed-jobs", "--method", "POST")
    print(f"::notice::Every failed job in run {run_id} lost its Mac, so they are running again.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
