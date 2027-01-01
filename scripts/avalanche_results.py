"""Build repeatable workload lists and compare like-for-like verified measurements."""
from __future__ import annotations

from collections import defaultdict
import itertools
import json
import math
import statistics

COUNTS = (100, 1_000, 5_000, 10_000, 50_000)
SIZES = ("0", "1024", "4096", "16384", "65536", "mixed")
DELAYS = (0, 10, 40, 100, 150, 300)
SHAPES = ("wide", "tree", "deep", "extreme", "project")
SUITES = ("routine", "scale", "sizes", "latency", "shapes", "full")


def matrix(modes, suite):
    """Full factorial is a menu, never the default run on a shared machine."""
    if suite == "routine":
        rows = [(100, "1024", "wide", 0, "cold"), (100, "8192", "wide", 150, "cold"),
                (100, "4096", "wide", 40, "warm"), (1_000, "mixed", "wide", 10, "warm"),
                (1_000, "1024", "project", 40, "cold"), (10_000, "1024", "wide", 0, "cold")]
    else:
        full = suite == "full"
        rows = itertools.product(COUNTS if full or suite == "scale" else [100],
                                 SIZES if full or suite == "sizes" else ["1024"],
                                 SHAPES if full or suite == "shapes" else ["wide"],
                                 DELAYS if full or suite == "latency" else [0],
                                 ["cold", "warm"] if full or suite == "latency" else ["cold"])
    for row in rows:
        for mode in modes:
            yield ":".join(map(str, (mode, *row)))


def stats(values):
    return {"median": statistics.median(values), "min": min(values), "max": max(values)}


def validate_browse(row, enabled):
    """Every admitted listing finishes either by the wall cutoff or once afterwards."""
    starts, completed = row["browseStarts"], row["browseCompletions"]
    values = row["browseMS"]
    trailing = row.get("trailingBrowseMS")
    elapsed = row.get("browseElapsedAtCutoffMS")
    wall = row["times"]["wallMS"]
    if (completed != len(values) or starts != completed + int(trailing is not None)
            or (starts and not enabled) or (elapsed is None) != (trailing is None)
            or any(not 0 <= latency <= wall for latency in values)):
        raise ValueError("Inconsistent competing listing counts or latencies")
    if trailing is not None and not (math.isfinite(trailing) and 0 <= elapsed <= min(wall, trailing)):
        raise ValueError("Invalid trailing listing interval")


def complete_network(row):
    # Older capture-off rows could claim complete even with a deferred reply
    # still pending when the relay took its snapshot.
    close = (row.get("requests") or {}).get("operations", {}).get("CLOSE", {})
    return (row["network"]["complete"] and row["link"].get("counters") is not False
            and not close.get("failed") and not close.get("eof"))


def validate_guest_campaign(rows):
    """A guest file is a whole campaign. A verified prefix cannot stand in for a pair."""
    plan = rows[0].get("guestPlan")
    if not isinstance(plan, dict):
        raise ValueError("Incomplete guest campaign or missing plan")
    cases, labels, runs = plan.get("cases"), plan.get("labels"), plan.get("runs")
    if (not isinstance(cases, list) or not isinstance(labels, list) or type(runs) is not int or runs < 1
            or len(cases) * len(labels) * runs != len(rows) or any("guestPlan" in row for row in rows[1:])
            or any(not isinstance(name, str) for name in cases + labels)):
        raise ValueError("Incomplete guest campaign or missing plan")
    expected = set(itertools.product(cases, labels, range(1, runs + 1)))
    observed = {(row["case"], row["label"], row["run"]) for row in rows}
    if len(expected) != len(rows) or observed != expected:
        raise ValueError("Incomplete guest campaign membership")


def summarise(paths):
    """Separate different binaries, computers, fixtures, profiles and observer settings."""
    grouped = defaultdict(list)
    seen = set()
    for path in paths:
        guest_campaigns = defaultdict(list)
        with path.open(encoding="utf-8") as source:
            for number, line in enumerate(source, 1):
                sample = json.loads(line)
                if "unsupported" in sample:
                    yield sample
                    continue
                if sample.get("verified") is not True:
                    raise ValueError(f"Unverified record in {path}, line {number}")
                if sample["schema"] not in (2, 3):
                    raise ValueError(f"Unknown benchmark schema in {path}, line {number}")
                if sample["schema"] == 3:
                    validate_browse(sample, sample["link"]["browse"])
                if sample["link"].get("transport") == "qemuGuestTCP":
                    guest_campaigns[sample["campaign"]].append(sample)
                key = {name: sample[name] for name in ("schema", "campaign", "case", "label", "link", "environment",
                                                       "manifestSHA256", "build", "runnerSHA256", "settings")}
                if sample["case"].startswith("copy:"):
                    key["copyPath"] = sample["copyPath"] if sample["schema"] == 3 else "unrecorded"
                identity = json.dumps(key, sort_keys=True)
                stamp = (identity, sample["started"])
                if stamp in seen:
                    raise ValueError(f"Duplicate record in {path}, line {number}")
                seen.add(stamp)
                grouped[identity].append(sample)
        for rows in guest_campaigns.values():
            validate_guest_campaign(rows)
    for identity, rows in sorted(grouped.items()):
        result = json.loads(identity)
        result["n"] = len(rows)
        result["legacySchema"] = result["schema"] == 2
        metrics = defaultdict(list)
        for row in rows:
            for group in ("times", "resources"):
                for name, value in row[group].items():
                    metrics[name].append(value)
            if complete_network(row):
                for name, value in row["network"].items():
                    if name != "complete":
                        metrics[name].append(value)
                for name in ("payloadUtilisation", "overheadBytes"):
                    if name in row:
                        metrics[name].append(row[name])
            for name, value in (row.get("copy") or {}).items():
                metrics["copy." + name].append(value)
            for name in ("filesPerSecond", "payloadMbit", "requestsPerFile", "meanOutstanding", "verifyMS", "verifiedMS"):
                if name in row:
                    metrics[name].append(row[name])
            if row.get("requests"):
                metrics["maximumOutstanding"].append(row["requests"]["maximumOutstanding"])
            if row.get("persistence"):
                queues = row["persistence"].values()
                for name in ("writes", "bytes", "totalNS", "encodingNS"):
                    metrics["persistence." + name].append(sum(queue[name] for queue in queues))
            wall = row["times"]["wallMS"]
            for name in ("cpuMS", "mainThreadCPUMS"):
                metrics[name[:-2] + "Percent"].append(100 * row["resources"][name] / wall)
            values = sorted(row["browseMS"])
            if row["link"].get("browse"):
                metrics["browseCompletions"].append(len(values))
                if not result["legacySchema"]:
                    metrics["browseStarts"].append(row["browseStarts"])
            if values:
                metrics["browseMedianMS"].append(statistics.median(values))
                metrics["browseP95MS"].append(values[(95 * len(values) - 1) // 100])
                metrics["browseInWindowMaxMS"].append(values[-1])
            if row.get("trailingBrowseMS") is not None:
                metrics["trailingBrowseMS"].append(row["trailingBrowseMS"])
                values.append(row["trailingBrowseMS"])
                if not result["legacySchema"]:
                    metrics["browseElapsedAtCutoffMS"].append(row["browseElapsedAtCutoffMS"])
            if values:
                metrics["browseMaxMS"].append(max(values))
        if result["link"].get("browse"):
            result["browseRunsWithoutCompletions"] = sum(not row["browseMS"] for row in rows)
            result["trailingBrowseRuns"] = sum(row.get("trailingBrowseMS") is not None for row in rows)
            if not result["legacySchema"]:
                result["browseRunsWithoutStarts"] = sum(not row["browseStarts"] for row in rows)
        result["incompleteNetworkRuns"] = sum(not complete_network(row) for row in rows)
        # Never pool just the fast runs for a percentile. The tail exists only
        # when a listing straddled the cutoff, with its own explicit denominator.
        observed = {"trailingBrowseMS", "browseElapsedAtCutoffMS", "browseMaxMS"}
        result["metrics"] = {name: stats(samples) for name, samples in metrics.items()
                             if len(samples) == len(rows) or name in observed}
        yield result
