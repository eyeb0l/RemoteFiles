#!/usr/bin/env python3
"""Exercise recovery on a frozen Release arm made by benchmark_avalanche.py build.

Run with --arm LABEL=DIRECTORY --output EXCLUSIVE.jsonl. By default all four
direction/fault pairs get independent OpenSSH fixtures. These are correctness
records, not throughput samples. No server, key, existing fixture or PID input.
Retry is strict by default. --direction upload --review-upload authorises
one process to review the ledger's private writes and publication intents.
"""
from __future__ import annotations

import argparse
from collections import Counter, deque
from contextlib import closing, contextmanager, nullcontext
import datetime
import hashlib
import itertools
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import time
import uuid

import avalanche_fixtures as fixtures
import benchmark_avalanche as bench


SCRIPT = Path(__file__).resolve()
LAUNCHER = SCRIPT.with_name("test-openssh.sh")
PROXY = SCRIPT.with_name("latency_proxy.py")
TEST = "AvalancheBenchmarks.InterruptionBenchmarks/testFolderRecovery"
PREFIX = "AVALANCHE INTERRUPTION "
DIRECTIONS = ("download", "upload")
FAULTS = ("disconnect", "crash")
COUNT, SIZE = 10_000, 1024


def require(ok, message):
    if not ok:
        raise ValueError(message)


def runner_digest():
    digest = hashlib.sha256()
    for file in (SCRIPT, Path(bench.__file__), Path(fixtures.__file__), SCRIPT.with_name("avalanche_results.py"),
                 PROXY, LAUNCHER):
        digest.update(file.name.encode() + b"\0" + bytes.fromhex(bench.sha256(file)))
    return digest.hexdigest()


def arm(spec):
    (bundle, build, _, _), = bench.arms([spec], []).values()
    require(build["flags"] == bench.FLAGS and build["pinsSHA256"] == bench.sha256(bench.ROOT / "Package.resolved"),
            "Expected a pinned Release arm built by this harness")
    return bundle, build


def check_receipt(config):
    bundle, build = arm(config["arm"])
    require(config["build"] == build and config["runnerSHA256"] == runner_digest(),
            "Runner or arm changed during this trial")
    return bundle


def lines(process, timeout):
    """Read complete control messages, bounding even a silent child or partial line."""
    deadline = time.monotonic() + timeout
    pending = b""
    while True:
        left = deadline - time.monotonic()
        if left <= 0 or not select.select([process.stdout], [], [], left)[0]:
            raise TimeoutError("Timed out waiting for child output")
        chunk = os.read(process.stdout.fileno(), 65536)
        if not chunk:
            if pending:
                yield pending.decode(errors="replace")
            return
        parts = (pending + chunk).split(b"\n")
        pending = parts.pop()
        require(len(pending) < 1 << 20, "Unterminated child output")
        for part in parts:
            yield part.decode(errors="replace").rstrip("\r")


@contextmanager
def relay(root, listen=0):
    stats = root / "client" / ("reconnected.json" if listen else "initial.json")
    target = os.environ["REMOTEFILES_SFTP_PORT"]
    command = [sys.executable, "-B", str(PROXY), "--bind", "127.0.0.1", "--listen", str(listen),
               "--target", target, "--rtt-ms", "0", "--stats-json", str(stats)]
    with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE) as proxy:
        try:
            ready = next(lines(proxy, 10), "").split()
            require(ready[:2] == ["proxy", "ready"] and ready[3:5] == ["->", target], "Proxy failed to start")
            port = int(ready[2])
            require(1024 <= port <= 65535 and listen in (0, port), "Unexpected proxy endpoint")
            yield proxy, port, stats
        finally:
            if proxy.poll() is None:
                proxy.terminate()
                try:
                    require(proxy.wait(timeout=5) == 0, "Relay failed during shutdown")
                except subprocess.TimeoutExpired:
                    proxy.kill()
                    raise


def wait_for_drain(proxy, stats):
    """After an abrupt XCTest exit the relay can still be forwarding buffered writes."""
    deadline = time.monotonic() + 10
    previous = json.loads(stats.read_text())
    while time.monotonic() < deadline:
        proxy.send_signal(signal.SIGUSR1)
        while time.monotonic() < deadline:
            now = json.loads(stats.read_text())
            if now["sequence"] > previous["sequence"]:
                if now["active"] == 0:
                    require(now["connections"] > 0, "No connection through test relay")
                    return now
                previous = now
                break
            time.sleep(.01)
    raise TimeoutError("Interrupted relay did not drain")


def parse_event(line, child_pid):
    # Preserve the entire JSON array, including spaces in filenames.
    pid, kind, identifier, count, *extra = line[len(PREFIX):].split(" ", 4)
    require(int(pid) == child_pid, "The reporting XCTest is not the launched child")
    require(str(uuid.UUID(identifier)).upper() == identifier, "Noncanonical transfer ID")
    if kind == "REVIEW" and extra:
        entries = json.loads(extra[0])
        require(isinstance(entries, list) and 1 <= len(entries) <= 160
                and all(isinstance(entry, dict) and type(entry.get("size")) is int
                        and type(entry.get("canAcceptFinal")) is bool for entry in entries),
                "Malformed review cohort")
        return dict(event=kind, id=identifier, maximumReadBytes=int(count), entries=entries)
    if kind == "REFUSED" and not extra:
        return dict(event=kind, id=identifier, awaitingConfirmation=int(count))
    require(kind in ("CUT", "RESUMED", "DRAINED") and len(extra) == int(kind == "RESUMED"),
            "Unexpected recovery event")
    event = dict(event=kind, id=identifier, completedFiles=int(count))
    if kind == "CUT":
        require(COUNT // 2 <= event["completedFiles"] < COUNT, "Cut outside the halfway window")
    if extra:
        event["bytes"] = int(extra[0])
    return event


def run_phase(config, connection, record, retry_id=None):
    proxy, port, _ = connection
    bundle = check_receipt(config)
    request = dict(direction=config["direction"], fault=config["fault"], retryID=retry_id, timeout=config["timeout"])
    if config.get("reviewUpload"):
        require(config["reviewUpload"] is True and config["direction"] == "upload", "Upload review only")
        if retry_id is not None:
            interrupted = record["interrupted"]
            require(interrupted["job"]["id"] == retry_id, "Wrong job for upload review")
            if entries := unresolved(interrupted):
                request["reviewUpload"] = entries
    env = dict(os.environ, REMOTEFILES_AVALANCHE_INTERRUPTION=json.dumps(request), REMOTEFILES_SFTP_PORT=str(port))
    # Launch xctest itself so the tracked child is never a build tool or wrapper.
    command = [bench.output("xcrun", "--find", "xctest"), "-XCTest", TEST, str(bundle)]
    crash = retry_id is None and config["fault"] == "crash"
    sequence = (["RESUMED", "DRAINED"] if retry_id else ["CUT"] if crash else ["CUT", "DRAINED"])
    if "reviewUpload" in request:
        sequence.insert(0, "REVIEW")
    phase = record["retry" if retry_id else "initial"] = {"events": []}
    tail = deque(maxlen=15)
    passed = settled = False
    with subprocess.Popen(command, cwd=bench.ROOT, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as test:
        try:
            for line in lines(test, config["timeout"]):
                if not line.startswith(PREFIX):
                    tail.append(line[:1500])
                    if "testFolderRecovery" in line and "passed (" in line:
                        passed = True
                    continue
                event = parse_event(line, test.pid)
                if retry_id is not None:
                    require(event["id"] == retry_id, "Job changed across phases")
                if event["event"] == "REFUSED":
                    require(request["retryID"] and request["direction"] == "upload" and "reviewUpload" not in request
                            and sequence == ["DRAINED"] and "refusal" not in phase, "Unexpected refusal")
                    phase["refusal"] = event
                    continue  # A refusal cannot substitute for a completed retry.
                require(sequence and event["event"] == sequence[0] and "refusal" not in phase,
                        "Wrong phase or duplicate control event")
                sequence.pop(0)
                if event["event"] == "REVIEW":
                    phase["review"] = event
                    continue  # Keep RESUMED as the first measured progress event.
                phase["events"].append(event)
                if event["event"] == "CUT":
                    retry_id = event["id"]
                    # The reported PID is only an assertion. The only signal
                    # targets are the two Popen handles created by this trial.
                    target = test if crash else proxy
                    require(target.poll() is None, "Fault target already exited")
                    target.kill()
                    phase["faultExit"] = target.wait(timeout=5)
                    require(phase["faultExit"] == -signal.SIGKILL, "Did not interrupt the intended child")
                    if not crash:
                        test.stdin.write(b"\x01")
                        test.stdin.flush()
            code = test.wait(timeout=5)
            require(not sequence and (code == -signal.SIGKILL if crash else code == 0 and passed),
                    f"XCTest exited {code}, missing {sequence} or did not pass")
            settled = True
        finally:
            if test.poll() is None:
                test.kill()
            phase["exit"] = test.wait(timeout=5)
            if not settled:
                phase["tail"] = list(tail)
    check_receipt(config)
    return retry_id


def names(directory):
    require(stat.S_ISDIR(directory.lstat().st_mode), f"Expected a real directory: {directory.name!r}")
    return {child.name for child in directory.iterdir()}


def regular(file):
    info = file.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, f"Expected one regular file: {file.name!r}")
    return file


def digest(manifest):
    return hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()


def differences(expected, actual):
    return {key: sorted(items) for key, items in (("missing", expected - actual), ("unexpected", actual - expected))
            if items}


def verify_tree(directory, expected, evidence, errors, label):
    """Check this copy even when another copy or the XCTest has already failed."""
    result = evidence[label] = {}
    try:
        observed = names(directory)
        result.update(differences(expected.keys(), observed))
        actual = fixtures.manifest(directory)
        result.update(files=len(actual), manifestSHA256=digest(actual))
        changed = {k: actual[k] for k in sorted(actual.keys() & expected.keys()) if actual[k] != expected[k]}
        if changed:
            result["mismatched"] = changed
        fixtures.verify(expected, actual)
        # Older fixture helpers accepted multiply linked payloads. Never accept
        # an alias of the source as evidence of an independent, finished copy.
        for name in observed:
            regular(directory / name)
    except (ValueError, OSError) as error:
        errors.append(f"{label}: {error}")
        result["error"] = str(error)


def ledger_snapshot(directory, copy):
    # Inspect an offline copy *including* any hot rollback journal. Even a
    # SELECT on the real database could recover it before the product does.
    copy.mkdir()
    for name in names(directory) & {"members.sqlite", "members.sqlite-journal"}:
        shutil.copyfile(regular(directory / name), copy / name)
    database = regular(copy / "members.sqlite")
    with closing(sqlite3.connect(database.as_uri() + "?mode=rw", uri=True, timeout=2)) as db:
        db.execute("PRAGMA trusted_schema=OFF")
        require(db.execute("PRAGMA quick_check").fetchall() == [("ok",)], "Damaged folder ledger")
        db.row_factory = sqlite3.Row
        rows = db.execute("SELECT path, id, kind, state, size, bytes, problem, modified, versionSize, versionDate "
                          "FROM members").fetchall()
    members = {row["path"]: row for row in rows}
    require(len(members) == len(rows) == len({row["id"] for row in rows}), "Duplicate ledger member")
    require(all(str(uuid.UUID(row["id"])).upper() == row["id"] for row in rows), "Invalid ledger ID")
    return members


def partial_name(row):
    return f".rf-upload-{row['id'].lower()}.part"


def cohort(files, state):
    """Canonical raw identities, independent of the order returned by SQLite or Swift."""
    entries = []
    for name, row in files.items():
        if row["state"] == state:
            require(row["size"] == row["versionSize"] == str(SIZE) and row["modified"] == row["versionDate"]
                    and row["bytes"] == (str(SIZE) if state == "confirmed" else "0"),
                    f"Invalid {state} ledger member: {name!r}")
            entries.append(dict(id=row["id"], path=name, size=int(row["size"]), temporaryPath=partial_name(row),
                                canAcceptFinal=state != "writing"))
    require(len(entries) <= 160, f"Oversized {state} cohort")
    return sorted(entries, key=lambda entry: entry["id"])


def unresolved(snapshot):
    entries = snapshot["writing"] + snapshot["publishing"]
    require(len(entries) <= 160, "Oversized combined upload review")
    return sorted(entries, key=lambda entry: entry["id"])


def publications(directory, expected):
    # A download may legitimately have two links until the worker retires the
    # partial. Unlinking it changes ctime and nlink, but not this fingerprint.
    result = {}
    for name in names(directory) & expected.keys():
        info = (directory / name).lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_size == SIZE, f"Invalid publication: {name!r}")
        result[name] = (info.st_dev, info.st_ino, info.st_mtime_ns)
    return result


def interrupted_content(file, info, prefix=None):
    # The interrupted tree can contain one owned final/part hard-link pair.
    # Open each name without following links and hash even unfinished parts.
    with os.fdopen(os.open(file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as handle:
        require(os.path.samestat(info, os.fstat(handle.fileno())), "Publication replaced on open")
        payload = handle.read(SIZE + 1)
    after = file.lstat()
    require(len(payload) == info.st_size and os.path.samestat(info, after) and info.st_ctime_ns == after.st_ctime_ns
            and info.st_mtime_ns == after.st_mtime_ns and info.st_nlink == after.st_nlink,
            "Publication changed while hashing")
    payload = payload[:prefix]
    return len(payload), hashlib.sha256(payload).hexdigest()


def interrupted_upload(directory, published, present, files, marker, facts):
    """An interrupted, unresolved publication may still have its own second name."""
    parts = {partial_name(row): name for name, row in files.items()}
    require(set(parts.values()) == files.keys(), "Duplicate partial name")
    aliases = facts["publicationAliases"] = {}
    work = facts["remoteWork"] = {}
    if marker in present:
        require(not names(directory / marker), "Unexpected marker contents")
        info = (directory / marker).lstat()
        work[marker] = dict(device=info.st_dev, inode=info.st_ino, mtimeNS=info.st_mtime_ns)
    for part in present & parts.keys():
        name = parts[part]
        info = (directory / part).lstat()
        require(stat.S_ISREG(info.st_mode) and 0 <= info.st_size <= SIZE, "Invalid remote work file")
        if info.st_nlink != 1:
            require(files[name]["state"] != "writing" and info.st_nlink == 2 and name in published and
                    os.path.samestat(info, (directory / name).lstat()), "Unrelated remote work file link")
            aliases[name] = part
        size, checksum = interrupted_content(directory / part, info)
        work[part] = dict(device=info.st_dev, inode=info.st_ino, mtimeNS=info.st_mtime_ns, size=size, sha256=checksum)
    result = {}
    for name in published:
        file = directory / name
        info = file.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_size == SIZE and
                info.st_nlink == 1 + int(name in aliases), "Unrelated or invalid remote publication")
        result[name] = interrupted_content(file, info)
    return result, parts.keys() | {marker}


def check_upload_retry(record, expected, destination, previous, members, published, current, check):
    before, final, retry = record["interrupted"], record["final"], record.get("retry", {})
    job = final["job"]
    intents = unresolved(before)
    authorised = record.get("reviewUpload") is True and bool(intents)
    matched = before["matchedBeforeRetry"] if authorised else []
    if authorised:
        proof = dict(event="REVIEW", id=before["job"]["id"], entries=intents,
                     maximumReadBytes=sum((entry["size"] + 1) * (2 if entry["canAcceptFinal"] else 1) for entry in intents))
        check(retry.get("review") == proof, "public review differs from durable publication intents")
        missing = before["missingBeforeRetry"]
        uploaded = final["uploadedAfterReview"] = []
        reused = final["reusedPublicationParts"] = []
        for entry in missing:
            name = entry["path"]
            part = before["remoteWork"].get(entry["temporaryPath"])
            # A write through the old private inode can also change its mtime.
            if part and current.get(name, ())[:2] == (part["device"], part["inode"]):
                reused.append(name)
            elif (name in current and name in members and members[name]["state"] == "complete"
                  and members[name]["id"] == entry["id"] and members[name]["problem"] is None
                  and members[name]["size"] == members[name]["bytes"] == str(entry["size"])):
                uploaded.append(entry)
        check(final["uploadedAfterReview"] == missing, "missing reviewed names were not uploaded normally")
    else:
        check("review" not in retry, "unexpected upload review")
    check(set(before["publishedAheadOfLedger"]) == {entry["path"] for entry in matched},
          "published name lacks an authorised matching intent")
    check(final["confirmed"] == matched and job["acceptedMatches"] == len(matched),
          "confirmed publications differ from the matched review subset")
    check(not unresolved(final) and job["awaitingConfirmation"] == 0, "unresolved upload intents")

    if intents and not authorised:
        # A strict refusal is useful evidence, but never a verified transfer.
        # Recheck the interrupted names even if the finished-tree check failed
        # on a marker or an outstanding hard-linked temporary name.
        check(False, "strict retry cannot resolve upload intents")
        control = final["strictRefusal"] = {}
        files = {name: row for name, row in previous.items() if row["kind"] == "file"}
        marker = partial_name(previous[""]) + ".folder"
        present = names(destination)
        observed, allowed = interrupted_upload(destination, current, present, files, marker, control)
        control["unchangedLedger"] = members == previous
        control["unchangedOutput"] = (current == published and not present - expected.keys() - allowed
                                      and control["remoteWork"] == before["remoteWork"]
                                      and all(value == expected[name] for name, value in observed.items()))
        control["reported"] = (retry.get("refusal") == dict(event="REFUSED", id=before["job"]["id"],
                                                            awaitingConfirmation=len(intents))
                               and job["state"] == "failed" and job["awaitingConfirmation"] == len(intents)
                               and job["completedFiles"] == before["ledger"]["complete"]
                               and job["bytes"] == job["completedFiles"] * SIZE
                               and job["acceptedMatches"] == 0 and unresolved(final) == intents)
        check(control["reported"] and control["unchangedLedger"] and control["unchangedOutput"],
              "strict retry did not preserve unresolved publications")
    else:
        check("refusal" not in retry, "unexpected strict refusal")


def checkpoint(root, expected, record, before=None):
    final = before is not None
    stage = "final" if final else "interrupted"
    facts = record[stage] = {}
    errors = record["errors"]
    upload = record["direction"] == "upload"
    tree, work = root / "files/avalanche", root / "client"
    queue, output = work / "queue", tree / "output"

    def check(condition, problem):
        if not condition:
            errors.append(f"{stage}: {problem}")

    def layout(directory, required, optional=()):
        actual = names(directory)
        delta = differences(set(required), actual - set(optional))
        if delta:
            facts.setdefault("layout", {})[str(directory.relative_to(root))] = delta
            check(False, f"wrong contents of {directory.relative_to(root)}")

    layout(tree, {"source", "output"})
    verify_tree(tree / "source", expected, facts, errors, "source")
    layout(output, {"source"} if upload else set())
    if final and upload:
        verify_tree(output / "source", expected, facts, errors, "destination")
    events = record.get("initial", {}).get("events", [])
    cut = events[0] if events else {}
    names(queue)
    # Inspect the job that actually armed this sample even if a retry lost or
    # replaced the parent record. A missing cut is never accepted as success.
    identifier = cut.get("id")
    if not identifier:
        job, = json.loads(regular(queue / "folders.json").read_bytes())["items"]
        identifier = job["id"]
    require(str(uuid.UUID(identifier)).upper() == identifier, "Unsafe job ID")
    layout(queue, {"folders.json", identifier})
    job_dir = queue / identifier
    layout(job_dir, {"Ledger", "Contents", "Partials"})
    layout(job_dir / "Contents", {"source"})
    local = job_dir / "Contents/source"
    destination = output / "source" if upload else local
    if upload or final:
        verify_tree(local, expected, facts, errors, "staged" if upload else "destination")
    saved = json.loads(regular(queue / "folders.json").read_bytes())
    job, = saved["items"]
    facts["revision"] = saved["revision"]
    facts["job"] = {key: job.get(key) for key in ("id", "direction", "state", "prepared", "files", "completedFiles",
                                                  "bytes", "totalBytes", "discoveryComplete", "failed", "skipped", "message")}
    private = names(job_dir / "Partials")
    facts["privatePartials"] = sorted(private)
    check(not private or not (final or upload), "unexpected private partials")
    layout(job_dir / "Ledger", {"members.sqlite"}, () if final else ("members.sqlite-journal",))
    members = ledger_snapshot(job_dir / "Ledger", work / f"snapshot-{stage}")
    files = {path: row for path, row in members.items() if row["kind"] == "file"}
    complete = {name for name, row in files.items() if row["state"] == "complete"}
    if upload:
        facts["writing"] = cohort(files, "writing")
        facts["publishing"] = cohort(files, "publishing")
        facts["confirmed"] = cohort(files, "confirmed")
        facts["job"].update(awaitingConfirmation=job.get("unacknowledged", 0), acceptedMatches=job.get("matching", 0))
        check(all(type(facts["job"][key]) is int for key in ("awaitingConfirmation", "acceptedMatches")),
              "invalid publication summary")
        if final:
            complete.update(entry["path"] for entry in facts["confirmed"])
        else:
            check(not facts["confirmed"] and facts["job"]["acceptedMatches"] == 0, "pre-existing confirmation")
            if record["fault"] == "disconnect":
                check(facts["job"]["awaitingConfirmation"] == len(unresolved(facts)), "wrong publication summary")
    else:
        check(not any(row["state"] in ("writing", "publishing", "confirmed") for row in members.values()),
              "upload-only state in download ledger")
    facts["ledger"] = dict(Counter(row["state"] for row in files.values()))
    facts["memberProblems"] = {name: row["problem"] for name, row in members.items()
                               if row["problem"] is not None or row["state"] == "failed"}
    check("" in members and members[""]["kind"] == "directory" and len(members) == len(files) + 1,
          "wrong ledger root or unexpected directories")
    delta = differences(expected.keys(), files.keys())
    if delta:
        facts["membership"] = delta
        check(not (final or upload or "unexpected" in delta), "wrong ledger membership")
    invalid = sorted(name for name in complete if files[name]["bytes"] != str(SIZE) or
                     files[name]["size"] != str(SIZE) or files[name]["problem"] is not None)
    if invalid:
        facts["invalidCompleted"] = invalid
        check(False, "invalid completed members")
    credentials = {name: bench.sha256(regular(work / name)) for name in ("trust.json", "metadata.json")}
    facts["connection"] = dict(profileID=job["profile"]["id"], identityID=job["profile"]["identityID"],
                               pinsSHA256=digest(job["trusted"]), savedSHA256=credentials)
    check(cut.get("event") == "CUT" and job["id"] == identifier and job["name"] == "source" and
          job["direction"] == record["direction"] and job["prepared"] and
          job["remotePath"] == str((output if upload else tree) / "source"), "wrong saved job")
    if not final:
        check(COUNT // 2 <= cut.get("completedFiles", 0) <= len(complete) < COUNT, "ledger does not substantiate the cut")
        if record["fault"] == "crash":
            # The parent summary can lag committed member rows after SIGKILL.
            check(job["state"] == "running" and job["completedFiles"] <= len(complete), "wrong crash checkpoint")
        else:
            check(job["state"] in ("failed", "interrupted") and job.get("message") and
                  job["completedFiles"] == len(complete) and job["bytes"] == len(complete) * SIZE and
                  events and events[-1]["event"] == "DRAINED" and events[-1]["completedFiles"] == len(complete),
                  "wrong disconnect checkpoint")
        present = names(destination)
        published = present & expected.keys()
        facts["published"] = len(published)
        facts["publishedAheadOfLedger"] = sorted(published - complete)
        facts["missingCommitted"] = sorted(complete - published)
        facts["remoteWorkFiles"] = sorted(present - expected.keys()) if upload else []
        check(not facts["missingCommitted"], "committed output is missing")
        allowed = set()
        if upload:
            marker = partial_name(members[""]) + ".folder"
            observed, allowed = interrupted_upload(destination, published, present, files, marker, facts)
            facts["mismatchedPublications"] = sorted(name for name in published if observed.get(name) != expected[name])
            check(not facts["mismatchedPublications"], "interrupted upload published unexpected content")
            facts["matchedBeforeRetry"] = [entry for entry in facts["publishing"]
                                           if entry["path"] in observed and observed[entry["path"]] == expected[entry["path"]]]
            facts["unexpectedWritingFinals"] = sorted(entry["path"] for entry in facts["writing"] if entry["path"] in present)
            check(not facts["unexpectedWritingFinals"], "private writing intent has an unexpected final")
            intents = unresolved(facts)
            facts["missingBeforeRetry"] = [entry for entry in intents if entry["path"] not in present]
            for entry in intents:
                part = facts["remoteWork"].get(entry["temporaryPath"])
                if part is None:
                    continue
                name = entry["path"]
                require(name in expected, "Unknown private part owner")
                target = expected[name]
                if not entry["canAcceptFinal"]:
                    # A private write can have stopped anywhere from zero to
                    # the full source length. Compare exactly its observed prefix.
                    source = regular(tree / "source" / name)
                    target = interrupted_content(source, source.lstat(), prefix=part["size"])
                check((part["size"], part["sha256"]) == target, f"wrong private part for {name!r}")
        facts["unexpected"] = sorted(present - expected.keys() - allowed)
        check(not facts["unexpected"] and private <= {row["id"] for row in files.values()},
              "unowned output or partial")
        return saved, members, credentials, publications(destination, expected)

    prior, previous, original_credentials, published = before
    old, = prior["items"]
    check(saved["revision"] > prior["revision"] and credentials == original_credentials and
          all(job[k] == old[k] for k in ("id", "profile", "trusted")), "saved connection or job changed")
    changed = sorted(name for name, row in previous.items() if name not in members or members[name]["id"] != row["id"])
    if changed:
        facts["changedMemberIDs"] = changed
        check(False, "retry replaced existing ledger entries")
    current = publications(destination, expected)
    facts["replacedPublications"] = sorted(name for name, stamp in published.items() if current.get(name) != stamp)
    check(not facts["replacedPublications"], "retry replaced an already published file")
    if upload:
        check_upload_retry(record, expected, destination, previous, members, published, current, check)
    retry = record.get("retry", {}).get("events", [])
    resumed = retry[0] if retry else {}
    durable = record["interrupted"]["ledger"].get("complete", 0)
    check(resumed.get("event") == "RESUMED" and resumed["completedFiles"] == durable and
          resumed["bytes"] == durable * SIZE, "retry did not recover the committed progress")
    check(job["state"] == "completed" and job["discoveryComplete"] and not job.get("message") and
          job["failed"] == job["skipped"] == 0 and job["files"] == job["completedFiles"] == len(complete) == COUNT and
          job["bytes"] == job["totalBytes"] == COUNT * SIZE and retry and retry[-1]["event"] == "DRAINED" and
          retry[-1]["completedFiles"] == COUNT,
          "incomplete saved result")
    check(not facts["memberProblems"] and members[""]["state"] == "complete" and members[""]["bytes"] == "0",
          "unfinished root, skipped items or member errors")


def exercise(config, record):
    root = Path(os.environ["REMOTEFILES_SFTP_FIXTURE"])
    info = root.lstat()
    require(re.fullmatch(r"/private/tmp/remotefiles-openssh\.[a-zA-Z0-9]{6}", str(root)) and
            stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o077,
            "Expected the launcher's private fixture")
    target = int(os.environ["REMOTEFILES_SFTP_PORT"])
    require(target == config["port"] and 1024 <= target < 65535 and
            f"Server listening on 127.0.0.1 port {target}." in regular(root / "sshd.log").read_text(),
            "Fixture server did not bind the requested loopback port")
    check_receipt(config)
    names(root / "files")
    tree = root / "files/avalanche"
    tree.mkdir()
    (root / "client").mkdir()
    (tree / "output").mkdir()
    case = bench.Case("folderget" if record["direction"] == "download" else "folderput", COUNT, str(SIZE), "wide", 0, False)
    require(shutil.disk_usage(tree).free > case.required_space(), "Insufficient fixture space")
    fixtures.generate(tree / "source", COUNT, str(SIZE), "wide")
    expected = fixtures.manifest(tree / "source")
    require(expected.keys() == {fixtures._name(i) for i in range(COUNT)} and
            all(value and value[0] == SIZE for value in expected.values()), "Wrong source names or sizes")
    record.update(case=bench.describe(case), manifestSHA256=digest(expected))
    with relay(root) as initial:
        proxy, port, stats = initial
        try:
            identifier = run_phase(config, initial, record)
            if record["fault"] == "crash":
                record["interruptedRelay"] = wait_for_drain(proxy, stats)
        except Exception as exc:
            record["errors"].append(f"initial: {exc}")
        before = checkpoint(root, expected, record)
        if record["errors"]:
            return
        # A lost relay is replaced only after the failure has drained. A killed
        # XCTest leaves the original relay running. The endpoint never changes.
        recovery = relay(root, port) if record["fault"] == "disconnect" else nullcontext(initial)
        with recovery as connection:
            try:
                run_phase(config, connection, record, identifier)
            except Exception as exc:
                record["errors"].append(f"retry: {exc}")
            try:
                record["finalRelay"] = wait_for_drain(connection[0], connection[2])
                require(record["finalRelay"]["connections"] > record.get("interruptedRelay", {}).get("connections", 0),
                        "No new connection for retry")
            except Exception as exc:
                record["errors"].append(f"retry relay: {exc}")
            # The observer never adopts, renames or deletes an upload.
            checkpoint(root, expected, record, before)
    check_receipt(config)


def private_trial():
    """Called by the fixed launcher command below, with one private request on stdin."""
    config = json.load(sys.stdin)
    record = dict(direction=config["direction"], fault=config["fault"], errors=[])
    try:
        if config.get("reviewUpload"):
            require(config["reviewUpload"] is True and record["direction"] == "upload", "Upload review only")
            record["reviewUpload"] = True
        exercise(config, record)
    except Exception as exc:
        record["errors"].append(f"{type(exc).__name__}: {exc}")
    print(json.dumps(record, sort_keys=True, allow_nan=False), flush=True)
    if record["errors"]:
        raise SystemExit(1)


def launch(config):
    # The public runner always starts test-openssh.sh. Never inherit a fixture,
    # log destination, or test configuration from an earlier invocation.
    env = {k: v for k, v in os.environ.items() if not k.startswith(("REMOTEFILES_", "TEST_RUNNER_REMOTEFILES_"))}
    env.update(REMOTEFILES_TEST_PORT=str(config["port"]), REMOTEFILES_TEST_JUMP_PORT=str(config["port"] + 1))
    command = [str(LAUNCHER), sys.executable, "-B", "-c",
               "from avalanche_interruption import private_trial; private_trial()"]
    result = subprocess.run(command, cwd=SCRIPT.parent, env=env, input=json.dumps(config), text=True,
                            stdout=subprocess.PIPE)
    try:
        row = json.loads(result.stdout)
    except ValueError as exc:
        raise RuntimeError(f"OpenSSH launcher exited {result.returncode} without a trial record") from exc
    if result.returncode:
        row["errors"].append(f"OpenSSH launcher exited {result.returncode}")
    require(row["fault"] == config["fault"] and row["direction"] == config["direction"]
            and row.get("reviewUpload", False) is config.get("reviewUpload", False), "Mismatched trial record")
    if not row["errors"]:
        require(all(key in row for key in ("initial", "interrupted", "retry", "final", "finalRelay")),
                "Missing interruption evidence")
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arm", required=True, metavar="LABEL=DIRECTORY")
    parser.add_argument("--direction", choices=DIRECTIONS, help="default: both directions")
    parser.add_argument("--review-upload", action="store_true",
                        help="with --direction upload, authorise one review of durable upload intents on retry")
    parser.add_argument("--fault", choices=FAULTS, help="default: both faults")
    parser.add_argument("--output", type=Path, required=True, help="new JSONL evidence file")
    parser.add_argument("--port", type=int, default=36518, help="first of two unprivileged fixture ports")
    parser.add_argument("--timeout", type=int, default=240, help="seconds per XCTest process")
    args = parser.parse_args()
    if args.review_upload and args.direction != "upload":
        parser.error("--review-upload requires --direction upload")
    if not 1024 <= args.port < 65535 or args.timeout < 1:
        parser.error("Need two unprivileged ports and a positive timeout")
    bundle, build = arm(args.arm)
    label = args.arm.split("=", 1)[0]
    receipt = dict(arm=f"{label}={bundle.parent}", build=build, runnerSHA256=runner_digest(),
                   timeout=args.timeout, port=args.port)
    campaign = str(uuid.uuid4())
    failed = False
    with args.output.open("x", encoding="utf-8") as stream:
        for direction, fault in itertools.product([args.direction] if args.direction else DIRECTIONS,
                                                   [args.fault] if args.fault else FAULTS):
            config = dict(receipt, direction=direction, fault=fault)
            row = dict(schema="avalanche-interruption-v1", campaign=campaign, label=label, build=build,
                       runnerSHA256=receipt["runnerSHA256"], direction=direction, fault=fault, errors=[],
                       started=datetime.datetime.now(datetime.timezone.utc).isoformat())
            if args.review_upload:
                config["reviewUpload"] = row["reviewUpload"] = True
            try:
                check_receipt(config)
                row.update(launch(config))
                check_receipt(config)
            except Exception as exc:
                row["errors"].append(f"{type(exc).__name__}: {exc}")
            row["verified"] = not row["errors"]
            stream.write(json.dumps(row, sort_keys=True, allow_nan=False) + "\n")
            stream.flush()
            failed |= not row["verified"]
            print(f"{label} {direction} {fault}: " + ("verified" if row["verified"] else str(row["errors"])), flush=True)
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
