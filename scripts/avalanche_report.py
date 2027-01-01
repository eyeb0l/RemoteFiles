#!/usr/bin/env python3
"""Publish verified schema 3 Avalanche Release JSONL offline, using this checkout's package pins.

    python3 -B scripts/avalanche_report.py csv one.jsonl two.jsonl > samples.csv
    python3 -B scripts/avalanche_report.py summary one.jsonl --pair stock trial --runs 6
    python3 -B scripts/avalanche_report.py summary --guest loss.jsonl --runs 3

One complete campaign per file. Use public, lower-case series filenames and arm labels.
Guest reports require both arms and the complete recorded plan. Ordinary campaigns
have no plan. Use --runs to detect a missing final rotation and check the case menu.
"""
from __future__ import annotations

import argparse
import csv
from dataclasses import replace
import hashlib
import io
import json
import math
from pathlib import Path
import re
import statistics
import sys

import avalanche_results as results
import benchmark_avalanche as bench


FIELDS = """series order run arm case mbit jitterMS browse load1 revision executable manifest
wallMS verifiedMS stateCheckMS verifyMS firstMS enqueuedMS preparedMS discoveredMS
filesPerSecond payloadBytes payloadMbit clientBytes serverBytes requests meanOutstanding
maxOutstanding filesActive peakReadAllowance queueSaves queueSaveMS journalCommits journalChanges
parentSaves mainMS cpuMS peakMiB diskWriteMB energyJ peakMainLatenessMS ticksLate16ms
browserSamples browserP95MS browserTailMS shutdownErrors""".split()
FRAME_COUNTS = {"matchedFrames": "Matched frames", "droppedFrames": "Dropped frames",
                "droppedDataFrames": "Dropped data frames", "repeatedDataRanges": "Repeated data ranges"}
FRAME_FIELDS = dict(matchedFrames="matched_frames", droppedFrames="dropped_frames",
                    droppedDataFrames="dropped_data_frames", repeatedDataRanges="repeated_data_ranges",
                    matchedBytes="matched_bytes", droppedBytes="dropped_bytes")
BY_DIRECTION = {prefix + name[0].upper() + name[1:]: (direction, key)
                for direction, prefix in (("to_guest", "toGuest"), ("from_guest", "fromGuest"))
                for name, key in FRAME_FIELDS.items()}
GUEST_FIELDS = """transport packetScope streamScope seed rttMS lossPercent observedLossPercent
lossObserved guestVerifyMS""".split() + list(FRAME_COUNTS) + list(BY_DIRECTION)
GUEST_LINK = dict(transport="qemuGuestTCP", packetScope="wholeClientProcess", streamScope="readyToSettled",
                  guestFileCache="uncontrolled", guestInodeEvidence=False, relayRTTMS=0,
                  jitterMS=0, stallMS=0, stallEveryBytes=0, browse=False, idleBrowser=False, counters=True)
DECIMALS = """load1 wallMS verifiedMS stateCheckMS verifyMS firstMS enqueuedMS preparedMS discoveredMS
filesPerSecond payloadMbit meanOutstanding queueSaveMS mainMS cpuMS peakMiB diskWriteMB energyJ
peakMainLatenessMS browserP95MS browserTailMS""".split()
SLUG = r"[a-z0-9][a-z0-9_.-]*"
ARM = re.compile(SLUG + r"(?:@([1-9][0-9]*)(?::([1-9][0-9]*))?)?")
FOLDER_STREAMS = {"folderget": "pipeget", "folderput": "pipeput"}


class Invalid(ValueError):
    """Safe to print, even when a raw diagnostic or field contains private data."""


def require(ok, message):
    if not ok:
        raise Invalid(message)


def unique_object(pairs):
    value = dict(pairs)
    require(len(value) == len(pairs), "duplicate JSON key")
    return value


def numbers(data, fields, *, counts=False):
    for key in fields.split():
        value = data[key]
        require((type(value) is int or not counts and type(value) is float)
                and math.isfinite(value) and value >= 0, f"invalid {key}")


def check_receipt(row, pins, *, guest):
    build, link = row["build"], row["link"]
    require(all(type(s) is int and s == 3 for s in (row["schema"], build["schema"])), "expected schema 3")
    require(build["flags"] == bench.FLAGS and build["dirty"] is False
            and build["sourceDeltaSHA256"] == hashlib.sha256().hexdigest(), "expected a clean Release build")
    require(build["pinsSHA256"] == pins, "package pins differ from Package.resolved")
    require(re.fullmatch("[0-9a-f]{40}", build["revision"]) and
            all(re.fullmatch("[0-9a-f]{64}", digest) for digest in
                (build["binarySHA256"], row["runnerSHA256"], row["manifestSHA256"])), "invalid receipt digest")
    require(all(isinstance(v, str) and v for v in (build["swift"], row["campaign"], row["started"],
                *(row["environment"][key] for key in ("machine", "os", "sshd", "xcode")))), "missing provenance")
    # Guest campaigns have a distinct, strictly validated frame profile.
    if not guest:
        require(set(link) == {"mbit", "jitterMS", "stallMS", "stallEveryBytes", "seed",
                              "counters", "browse", "idleBrowser"}
                and not any(key.startswith("guest") for key in row), "unsupported network profile")
    require(not (set(row["settings"]) - {"width", "credit", "adaptive"}), "unlabelled experiment")
    numbers(link, "mbit jitterMS stallMS")
    numbers(link, "stallEveryBytes", counts=True)
    require(type(link["seed"]) is int and bool(link["stallMS"]) == bool(link["stallEveryBytes"])
            and link["counters"] is True and type(link["browse"]) is type(link["idleBrowser"]) is bool
            and not (link["browse"] and link["idleBrowser"]), "invalid link or counters disabled")
    require(row["requestScope"] == ("with-browser" if link["browse"] else "transfer"), "wrong request scope")


def report_case(spec):
    """Return the recorded workload and the case used to check stream direction."""
    mode, separator, fields = spec.partition(":")
    if mode in FOLDER_STREAMS and mode not in bench.LIMITS:
        # Older runners understand the same shapes, sizes and stream accounting
        # but cannot launch folder jobs. Keep that distinction local to reporting.
        transport = bench.Case.parse(FOLDER_STREAMS[mode] + separator + fields)
        case = replace(transport, mode=mode)
        # Folder jobs accept every parsed shape, up to 50,000 files and 64 GiB.
        # The pipeline's wide-only admission rule does not apply to these jobs.
        require(case.payload() <= 64 << 30, "folder payload exceeds 64 GiB")
    else:
        case = transport = bench.Case.parse(spec)
        require(not case.unsupported(), "unsupported case")
    require(bench.describe(case) == spec, "noncanonical case")
    return case, transport


def frame_totals(packets):
    return {name: packets["to_guest"][key] + packets["from_guest"][key]
            for name, key in FRAME_FIELDS.items() if name in FRAME_COUNTS}


def check_guest(row, case):
    link, packets, net = row["link"], row["guestPackets"], row["network"]
    require(case.mode in ("download", "upload")
            and set(link) == GUEST_LINK.keys() | {"mbit", "seed", "lossPercent", "lossObserved"}
            and all(link[k] == v for k, v in GUEST_LINK.items()) and link["guestInodeEvidence"] is False,
            "unexpected guest profile")
    require(set(row["settings"]) <= {"width", "credit", "adaptive"}
            and all(not k.startswith("guest") or k in {"guestPlan", "guestPackets", "guestVerifyMS"} for k in row),
            "unlabelled guest experiment")
    numbers(row, "guestVerifyMS")
    require(0 < row["guestVerifyMS"] <= row["verifyMS"], "missing or inconsistent guest verification")
    numbers(link, "lossPercent relayRTTMS")
    numbers(packets, "loss_percent observedLossPercent rtt_ms")
    fields = {"seed", "rtt_ms", "loss_percent", "observedLossPercent", "to_guest", "from_guest"}
    require(("initial_connections" in packets) == ("lifetimeConnections" in net),
            "incomplete guest and relay connection counts")
    if "initial_connections" in packets:
        fields.add("initial_connections")
        numbers(packets, "initial_connections", counts=True)
        numbers(net, "lifetimeConnections connections", counts=True)
        # The relay's READY–SETTLED delta can be zero on a warm client.
        require(0 < packets["initial_connections"] == net["lifetimeConnections"]
                and net["connections"] <= net["lifetimeConnections"],
                "inconsistent guest and relay connection counts")
    require(set(packets) == fields
            and type(packets["seed"]) is int and packets["seed"] == link["seed"]
            and packets["rtt_ms"] == case.rtt and packets["loss_percent"] == link["lossPercent"] < 100,
            "applied guest profile differs from requested profile")
    for direction, stream in (("to_guest", "client_to_server_bytes"), ("from_guest", "server_to_client_bytes")):
        d = packets[direction]
        numbers(d, "queued_frames " + " ".join(FRAME_FIELDS.values()), counts=True)
        forwarded = d["matched_frames"] - d["dropped_frames"]
        # The whole-process frames must be able to carry the shorter relay
        # interval's encrypted stream, even with minimum Ethernet + IPv4 + TCP headers.
        headers = 14 + 20 + 20
        capacity = d["matched_bytes"] - d["dropped_bytes"] - headers * forwarded
        require(set(d) == set(FRAME_FIELDS.values()) | {"queued_frames"} and not d["queued_frames"]
                and forwarded > 0 and d["repeated_data_ranges"] <= forwarded
                and d["repeated_data_ranges"] <= d["dropped_data_frames"] <= d["dropped_frames"]
                and bool(d["dropped_bytes"]) == bool(d["dropped_frames"])
                and d["dropped_bytes"] >= headers * d["dropped_frames"] + d["dropped_data_frames"]
                and capacity >= d["repeated_data_ranges"],
                "inconsistent or undrained guest frames")
        require(capacity >= net[stream], f"insufficient forwarded {direction} bytes for the relay stream")
    totals = frame_totals(packets)
    dropped = totals["droppedFrames"]
    require(link["lossObserved"] is bool(dropped) and bool(dropped) == bool(link["lossPercent"])
            and math.isclose(packets["observedLossPercent"], 100 * dropped / totals["matchedFrames"]),
            "guest loss was unobserved or inconsistent")


def check_guest_plan(rows, arms):
    from qemu_sftp_fixture import IMAGE_SHA256

    try:
        results.validate_guest_campaign(rows)
    except ValueError:
        raise Invalid("incomplete guest campaign or missing plan") from None
    plan = rows[0]["guestPlan"]
    require(len({"initial_connections" in row["guestPackets"] for row in rows}) == 1,
            "mixed guest connection evidence")
    require(set(plan) == {"cases", "labels", "runs"} and len(arms) == 2 and plan["labels"] == list(arms)
            and rows[0]["case"] == plan["cases"][0]
            and rows[0]["run"] == rows[0]["position"] == 1, "expected a paired guest plan in recorded arm order")
    environment = rows[0]["environment"]
    packages = json.loads((bench.ROOT / "Package.resolved").read_bytes())["pins"]
    canonical = json.dumps(sorted(packages, key=lambda pin: pin["identity"]), sort_keys=True, separators=(",", ":"))
    require(environment.get("guestImageSHA256") == IMAGE_SHA256
            and environment.get("packagesSHA256") == hashlib.sha256(canonical.encode()).hexdigest()
            and isinstance(environment.get("qemu"), str) and environment["qemu"].strip(), "invalid guest provenance")


def check_counters(row, case, transport):
    net, requests = row["network"], row["requests"]
    numbers(net, "client_to_server_bytes server_to_client_bytes warmupErrors errors activeAtExit teardownErrors",
            counts=True)
    require(net["complete"] is True and not (net["warmupErrors"] or net["errors"] or net["activeAtExit"]),
            "incomplete network or errors before teardown")
    require(net["client_to_server_bytes"] and net["server_to_client_bytes"], "missing SSH stream bytes")
    if not row["link"]["browse"] and case.mode != "copy":
        numbers(row, "overheadBytes", counts=True)
        stream = net["client_to_server_bytes"] + net["server_to_client_bytes"]
        require(stream == row["overheadBytes"] + row["payloadBytes"] * (2 if case.mode == "cross" else 1),
                "inconsistent stream byte counters")
        if row["link"]["mbit"]:
            numbers(row, "payloadUtilisation")
            require(math.isclose(row["payloadUtilisation"], row["payloadMbit"] / row["link"]["mbit"]),
                    "inconsistent payload utilisation")
    numbers(requests, "total maximumOutstanding outstanding", counts=True)
    require(0 < requests["maximumOutstanding"] <= requests["total"], "invalid peak outstanding requests")
    operations = requests["operations"]
    buckets = requests["latencyBucketUpperBoundsUS"]
    require(isinstance(buckets, list) and buckets and all(type(n) is int and n > 0 for n in buckets)
            and buckets == sorted(set(buckets)), "invalid histogram buckets")
    for op in operations.values():
        numbers(op, "count failed eof outstanding totalLatencyUS", counts=True)
        require(len(op["latencyHistogram"]) == len(buckets) + 1
                and all(type(n) is int and n >= 0 for n in op["latencyHistogram"]), "invalid latency histogram")
    require(set(row["persistence"]) == {"downloads", "transfers"}, "missing or unknown queue")
    failures = "inFlight encodingFailures writeFailures fallbackWrites fallbackFailures"
    for queue in row["persistence"].values():
        numbers(queue, "saves writes totalNS " + failures, counts=True)
        require(queue["saves"] == queue["writes"] and not any(queue[k] for k in failures.split()),
                "incomplete queue persistence")
    # Reuse the producer's histogram, OPEN/CLOSE, payload direction and copy checks.
    # validate_metrics writes a derived copyPath, so compare against an untouched row.
    checked = row.copy()
    bench.validate_metrics(transport, checked, True, row["payloadBytes"], net)
    require(bench.successes(operations, "OPEN") >= case.count, "missing file handles")
    if case.mode == "copy":
        require(checked["copyPath"] == row["copyPath"], "wrong copy path")
    else:
        require("copyPath" not in row and "copy" not in row, "unexpected copy metrics")
    if case.mode in FOLDER_STREAMS:
        folder = row["folder"]
        keys = "journalCommits journalChanges parentSaves parentBytes peakFiles"
        numbers(folder, keys, counts=True)
        require(all(folder[k] for k in keys.split())
                and folder["peakFiles"] <= min(case.count, row["settings"]["width"]),
                "invalid folder accounting")
    else:
        require("folder" not in row, "unexpected folder accounting")
    numbers(row, "browseStarts browseCompletions", counts=True)
    require(isinstance(row["browseMS"], list) and all(type(v) in (float, int) for v in row["browseMS"]),
            "invalid browse samples")
    if "trailingBrowseMS" in row:
        numbers(row, "trailingBrowseMS browseElapsedAtCutoffMS")
    results.validate_browse(row, row["link"]["browse"])
    if row["link"]["browse"]:
        require(row["browseNoCompletions"] is (not row["browseCompletions"]), "inconsistent browse completion flag")


def validate(row, pins, guest=False):
    require(isinstance(row, dict) and row.get("verified") is True and "unsupported" not in row and "error" not in row,
            "unsupported or unverified sample")
    check_receipt(row, pins, guest=guest)
    numbers(row, "position run payloadBytes", counts=True)
    require(row["position"] and row["run"], "expected positive position and run")
    require(isinstance(row["load"], list) and len(row["load"]) == 3
            and all(type(v) in (float, int) and math.isfinite(v) and v >= 0 for v in row["load"]), "invalid load")
    case, transport = report_case(row["case"])
    if guest:
        check_guest(row, case)
    else:
        require("transport" not in row["link"] and not any(key.startswith("guest") for key in row)
                and "guestImageSHA256" not in row["environment"], "guest samples require --guest")
    require(row["payloadBytes"] == case.payload(), "case count or size disagrees with payload")
    arm, settings = ARM.fullmatch(row["label"]), row["settings"]
    numbers(settings, "width credit", counts=True)
    require(arm and settings["width"] > 0
            and (not arm[1] or int(arm[1]) == settings["width"])
            and (not arm[2] or int(arm[2]) == settings["credit"]), "invalid arm or mismatched window")
    if "adaptive" in settings:
        numbers(settings, "adaptive", counts=True)
        require(settings["adaptive"] in (0, 1), "invalid adaptive setting")
    require(("adaptive" in settings) == (case.mode in ("download", "selection")),
            "wrong scheduler settings for case")
    times, resources = row["times"], row["resources"]
    numbers(times, "wallMS firstMS lastMS stateCheckMS requestCaptureMS")
    wall = times["wallMS"]
    require(0 < times["firstMS"] <= times["lastMS"] <= wall <= times["requestCaptureMS"], "invalid timing interval")
    for key in ("enqueuedMS", "preparedMS", "discoveredMS", "lastBatchPeakFiles", "lastBatchPeakReadBytes"):
        if key in times:
            numbers(times, key, counts=not key.endswith("MS"))
            require(not key.endswith("MS") or times[key] <= wall, "phase outside wall interval")
    numbers(resources, "mainThreadCPUMS cpuMS maxMainDelayMS")
    numbers(resources, "mainTicksOver16msLate", counts=True)
    for key in ("processPeakFootprintBytes", "diskWriteBytes", "processEnergyJ"):
        if key in resources:
            numbers(resources, key)
    numbers(row, "verifiedMS verifyMS sourceCheckMS filesPerSecond payloadMbit requestsPerFile meanOutstanding")
    check_counters(row, case, transport)
    requests = row["requests"]
    latency = sum(op["totalLatencyUS"] for op in requests["operations"].values())
    expected = dict(verifiedMS=wall + times["stateCheckMS"] + row["verifyMS"],
                    filesPerSecond=case.count * 1000 / wall, payloadMbit=row["payloadBytes"] * .008 / wall,
                    requestsPerFile=requests["total"] / case.count,
                    meanOutstanding=latency / (1000 * times["requestCaptureMS"]))
    for key, value in expected.items():
        require(math.isclose(row[key], value, rel_tol=1e-10, abs_tol=1e-9), f"inconsistent {key}")


def read_campaign(path, pins, runs=None, *, guest=False):
    """Keep input order for CSV, but form complete pairs by case, label and run."""
    rows, cases = [], {}
    builds, fixtures, configurations, starts = {}, {}, {}, set()
    require(re.fullmatch(SLUG, path.stem), "use a public lower-case series filename")
    with path.open(encoding="utf-8") as stream:
        for line, raw in enumerate(stream, 1):
            try:
                row = json.loads(raw, object_pairs_hook=unique_object)
                validate(row, pins, guest)
                spec, label, run = row["case"], row["label"], row["run"]
                if rows:
                    first = rows[0]
                    require(all(row[k] == first[k] for k in ("campaign", "environment", "link", "runnerSHA256"))
                            and row["build"]["swift"] == first["build"]["swift"], "mixed campaigns or configuration")
                require(builds.setdefault(label, row["build"]) == row["build"], "arm changed build")
                fixture = (row["manifestSHA256"], row.get("copyPath"))
                require(fixtures.setdefault(spec, fixture) == fixture, "incompatible manifest or copy path")
                require(configurations.setdefault((spec, label), row["settings"]) == row["settings"],
                        "arm changed settings within a case")
                samples = cases.setdefault(spec, {}).setdefault(label, {})
                require(run not in samples and row["started"] not in starts, "duplicate arm/run or sample")
                samples[run] = row
                starts.add(row["started"])
                rows.append(row)
            except Invalid as error:
                raise Invalid(f"{path.stem}, line {line}: {error}") from None
            except (ValueError, KeyError, TypeError, AttributeError, IndexError, ArithmeticError, RecursionError):
                raise Invalid(f"{path.stem}, line {line}: malformed or incomplete schema 3 data") from None
    require(rows, "empty campaign")
    # Positive IDs and unique (case, arm, run) tuples make equality sufficient
    # to prove the rectangular grid, even for a file presented out of order.
    n = max(r["run"] for r in rows)
    require((runs is None or n == runs) and len(rows) == len(cases) * len(builds) * n,
            "missing case, arm or run, or unexpected run count")
    first_case = next(iter(cases.values()))
    arms = dict.fromkeys(sorted(first_case, key=lambda label: first_case[label][1]["position"]))
    if guest:
        check_guest_plan(rows, arms)
    for group in cases.values():
        for run in range(1, n + 1):
            for position, (label, _) in enumerate(bench.order(arms, run - 1), 1):
                require(group[label][run]["position"] == position, "invalid arm positions or rotation")
    return rows, cases


def scaled(value, divisor=1):
    return None if value is None else value / divisor


def sample(series, row):
    """Allow-list the public fields. Keep full precision until rendering."""
    t, link, net, build = row["times"], row["link"], row["network"], row["build"]
    stats, q, folder = row["resources"], row["requests"], row.get("folder", {})
    saves = row["persistence"].values()
    browse = sorted(row["browseMS"])
    public = dict(
        series=series, order=row["position"], run=row["run"], arm=row["label"], case=row["case"],
        mbit=link["mbit"], jitterMS=link["jitterMS"], browse=int(link["browse"]), load1=row["load"][0],
        revision=build["revision"][:12], executable=build["binarySHA256"][:16], manifest=row["manifestSHA256"][:16],
        wallMS=t["wallMS"], verifiedMS=row["verifiedMS"], stateCheckMS=t["stateCheckMS"], verifyMS=row["verifyMS"],
        firstMS=t["firstMS"], enqueuedMS=t.get("enqueuedMS"), preparedMS=t.get("preparedMS"),
        discoveredMS=t.get("discoveredMS"), filesPerSecond=row["filesPerSecond"], payloadBytes=row["payloadBytes"],
        payloadMbit=row["payloadMbit"], clientBytes=net["client_to_server_bytes"],
        serverBytes=net["server_to_client_bytes"], requests=q["total"], meanOutstanding=row["meanOutstanding"],
        maxOutstanding=q["maximumOutstanding"], filesActive=folder.get("peakFiles", t.get("lastBatchPeakFiles")),
        peakReadAllowance=t.get("lastBatchPeakReadBytes"), queueSaves=sum(s["saves"] for s in saves),
        queueSaveMS=sum(s["totalNS"] for s in saves) / 1e6, journalCommits=folder.get("journalCommits"),
        journalChanges=folder.get("journalChanges"), parentSaves=folder.get("parentSaves"),
        mainMS=stats["mainThreadCPUMS"], cpuMS=stats["cpuMS"], peakMiB=scaled(stats.get("processPeakFootprintBytes"), 2**20),
        diskWriteMB=scaled(stats.get("diskWriteBytes"), 1e6), energyJ=stats.get("processEnergyJ"),
        peakMainLatenessMS=stats["maxMainDelayMS"], ticksLate16ms=stats["mainTicksOver16msLate"],
        browserSamples=len(browse), browserP95MS=browse[(95 * len(browse) - 1) // 100] if browse else None,
        browserTailMS=row.get("trailingBrowseMS"), shutdownErrors=net["teardownErrors"],
    )
    if "guestPackets" in row:
        public.update(guest_sample(row))
    return public


def guest_sample(row):
    link, packets = row["link"], row["guestPackets"]
    public = dict(transport=link["transport"], packetScope=link["packetScope"], streamScope=link["streamScope"],
                  seed=packets["seed"], rttMS=packets["rtt_ms"], lossPercent=packets["loss_percent"],
                  observedLossPercent=packets["observedLossPercent"], lossObserved=int(link["lossObserved"]),
                  guestVerifyMS=row["guestVerifyMS"], **frame_totals(packets))
    for name, (direction, key) in BY_DIRECTION.items():
        public[name] = packets[direction][key]
    return public


def extract(paths, pins, runs=None, *, guest=False):
    output = io.StringIO(newline="")
    writer = csv.DictWriter(output, fieldnames=FIELDS + (GUEST_FIELDS if guest else []), lineterminator="\n")
    writer.writeheader()
    campaigns, names = set(), set()
    for path in paths:
        rows, _ = read_campaign(path, pins, runs, guest=guest)
        campaign = rows[0]["campaign"]
        require(path.stem not in names and campaign not in campaigns, "duplicate series or split campaign")
        names.add(path.stem)
        campaigns.add(campaign)
        for row in rows:
            public = sample(path.stem, row)
            for key in DECIMALS:
                if public[key] is not None:
                    public[key] = round(float(public[key]), 4)
            writer.writerow(public)
    return output.getvalue()


def spread(values):
    if None in values:
        return f"unavailable ({len(values) - values.count(None)}/{len(values)} recorded)"
    if len(values) == 1:
        return f"{values[0]:.3f}"
    return f"{statistics.median(values):.3f} [{min(values):.3f}, {max(values):.3f}]"


def summary(path, pins, pair=None, runs=None, *, guest=False):
    rows, cases = read_campaign(path, pins, runs, guest=guest)
    link = rows[0]["link"]
    browser = "competing" if link["browse"] else "idle" if link["idleBrowser"] else "off"
    rate = f"{link['mbit']} Mbit/s" if link["mbit"] else "uncapped"
    profile = (f"Relay {rate}, jitter {link['jitterMS']} ms, seed {link['seed']}. Browser {browser}. "
               + (f"Stall {link['stallMS']} ms every {link['stallEveryBytes']} bytes." if link["stallMS"]
                  else "Stalls off."))
    if guest:
        packets = rows[0]["guestPackets"]
        profile = (f"Transport `{link['transport']}`. Relay {rate}. No relay delay, stalls or browser. "
                   f"Applied seed {packets['seed']}, target loss {packets['loss_percent']}%. "
                   "The case RTT applies on the guest leg only.")
    lines = [
        f"# Avalanche Release · `{path.stem}`",
        "",
        f"{len(rows)} verified samples. Recorded revisions identify the measured builds only. "
        f"Package pins `{pins}`. Runner `{rows[0]['runnerSHA256'][:16]}`.",
        "",
        profile,
        "",
        "Case fields are mode, files, bytes per file, shape, added RTT in ms and SSH state. "
        "Warm primes SSH with a listing. Cold omits that warm-up. Transfer channels may still open. "
        "Selection excludes its prior listing. Filesystem caches are uncontrolled.",
        "",
        "Wall runs through client drain. First is the first observed completion. Verified adds saved-state "
        "and destination manifest checks to wall. The source recheck is separate. Rates use wall. "
        "CPU is client process time. Peak memory covers the process lifetime. "
        "Load flags count starts above 10 (one-minute average). Teardown errors follow the relay snapshot.",
        "",
        "Median [minimum, maximum] across runs. A single observation is descriptive only and has no range. "
        "Load flags and teardown errors are totals. All runs are retained.",
    ]
    metrics = {
        "wallMS": "Wall ms", "firstMS": "First ms", "verifiedMS": "Verified ms",
        "filesPerSecond": "Files/s", "payloadMbit": "Payload Mbit/s",
        "clientBytes": "Client → server bytes", "serverBytes": "Server → client bytes",
        "requests": "SFTP requests", "meanOutstanding": "Mean outstanding", "maxOutstanding": "Peak outstanding",
        "cpuMS": "CPU ms", "mainMS": "Main CPU ms", "peakMiB": "Peak MiB", "diskWriteMB": "Disk writes MB",
        "energyJ": "Energy J", "peakMainLatenessMS": "Peak main lateness ms",
    }
    if guest:
        pair = pair or rows[0]["guestPlan"]["labels"]
        counts = [frame_totals(row["guestPackets"]) for row in rows]
        total = {k: sum(r[k] for r in counts) for k in FRAME_COUNTS}
        lines += ["", f"Dropped {total['droppedFrames']} of {total['matchedFrames']} matched frames, "
                  f"including {total['droppedDataFrames']} data frames. "
                  f"Repeated data ranges {total['repeatedDataRanges']}. "
                  f"Frame totals cover `{link['packetScope']}`, including setup and teardown. "
                  f"Stream bytes cover `{link['streamScope']}`. Independent guest readback is in verification, "
                  "outside both intervals. Repeated ranges count forwarded matches after data drops. "
                  "They do not measure all retransmissions. Remote inode independence is unproven."]
        if "initial_connections" in packets:
            connections = sum(row["guestPackets"]["initial_connections"] for row in rows)
            lines += ["", f"The filter counted {connections} initial guest connections across all samples. "
                      "Each sample matched the relay's lifetime connection count."]
        else:
            lines += ["", "This campaign lacks independent guest and relay lifetime connection counts. "
                      "Only the directional byte bounds could be checked against the relay."]
        metrics.update(guestVerifyMS="Guest verification ms")
    if link["browse"]:
        lines += ["", "Requests and stream bytes include the competing browser. "
                  "Its p95 uses in-window completions per run. A trailing listing finishes after the wall cutoff."]
        metrics.update(browserSamples="Completed listings", browserP95MS="Listing p95 ms",
                       browserTailMS="Trailing listing ms")
    if pair:
        require(pair[0] != pair[1] and all(label in next(iter(cases.values())) for label in pair),
                "expected two distinct exact arm labels in this campaign")
        lines += ["", f"Paired by run. Deltas are `{pair[1]}` minus `{pair[0]}` before aggregation. "
                  "A win means lower wall time for the second arm. Speed-up is first wall divided by second wall."]

    def table_row(*cells):
        lines.append("| " + " | ".join(map(str, cells)) + " |")

    for spec, group in cases.items():
        arms = sorted(group, key=lambda label: group[label][1]["position"])
        n = len(group[arms[0]])
        samples = {a: [sample(path.stem, group[a][run]) for run in range(1, n + 1)] for a in arms}
        first = samples[arms[0]][0]
        copy = group[arms[0]][1].get("copyPath")
        lines += ["", f"## `{spec}`", "", f"{first['payloadBytes']} payload bytes. Manifest `{first['manifest']}`. "
                  f"n = {n} per arm." + (f" Copy path `{copy}`." if copy else ""), ""]
        table_row("Metric", *(f"`{a}`" for a in arms), *(["Paired delta"] if pair else []))
        table_row("---", *(["---:"] * (len(arms) + int(bool(pair)))))
        suffix = ["—"] if pair else []
        table_row("Revision", *(f"`{samples[a][0]['revision']}`" for a in arms), *suffix)
        table_row("Executable", *(f"`{samples[a][0]['executable']}`" for a in arms), *suffix)
        settings = [group[a][1]["settings"] for a in arms]
        table_row("Width / credit B / adaptive", *(f"{s['width']} / {s['credit']} / {s.get('adaptive', '—')}"
                                                 for s in settings), *suffix)
        table_row("Load > 10", *(sum(r["load1"] > 10 for r in samples[a]) for a in arms), *suffix)
        table_row("Teardown errors", *(sum(r["shutdownErrors"] for r in samples[a]) for a in arms), *suffix)
        if guest:
            totals = {a: {k: sum(r[k] for r in samples[a]) for k in FRAME_COUNTS} for a in arms}
            for key, title in FRAME_COUNTS.items():
                table_row(title + " (total)", *(totals[a][key] for a in arms), *suffix)
            table_row("Observed frame loss", *(f"{100 * t['droppedFrames'] / t['matchedFrames']:.4f}%"
                                               for t in totals.values()), *suffix)
        for field, title in metrics.items():
            values = {a: [r[field] for r in samples[a]] for a in arms}
            cells = [spread(values[a]) for a in arms]
            if pair:
                cells.append(spread([b - a if a is not None and b is not None else None
                                     for a, b in zip(values[pair[0]], values[pair[1]])]))
            table_row(title, *cells)
        if pair:
            pairs = list(zip(samples[pair[0]], samples[pair[1]]))
            ratios = [a["wallMS"] / b["wallMS"] for a, b in pairs]
            wins = sum(b["wallMS"] < a["wallMS"] for a, b in pairs)
            ties = sum(b["wallMS"] == a["wallMS"] for a, b in pairs)
            ab = sum(a["order"] < b["order"] for a, b in pairs)
            lines += ["", f"Paired wall speed-up (×) {spread(ratios)}. "
                      f"Wins/ties/losses {wins}/{ties}/{n - wins - ties}. Relative order AB/BA {ab}/{n - ab}."]
    return "\n".join(lines) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="action", required=True)
    raw = commands.add_parser("csv", help="extract sanitised sample rows without pooling files")
    raw.add_argument("files", nargs="+", type=Path)
    report = commands.add_parser("summary", help="write Markdown for one campaign")
    report.add_argument("file", type=Path)
    report.add_argument("--pair", nargs=2, metavar=("BEFORE", "AFTER"), help="compare two exact arm labels by run")
    for command in (raw, report):
        command.add_argument("--runs", type=int, help="require this many runs per case and arm")
        command.add_argument("--guest", action="store_true", help="require a paired QEMU guest plan and report frame loss")
    args = parser.parse_args(argv)
    try:
        pins = bench.sha256(bench.ROOT / "Package.resolved")
        if args.action == "csv":
            output = extract(args.files, pins, args.runs, guest=args.guest)
        else:
            output = summary(args.file, pins, args.pair, args.runs, guest=args.guest)
    except Invalid as error:
        parser.error(str(error))
    except (OSError, UnicodeError):
        parser.error("could not read input or package pins")
    sys.stdout.write(output)


if __name__ == "__main__":
    main()
