"""Build repeatable workload lists and compare like-for-like verified measurements."""
from __future__ import annotations

from collections import defaultdict
import itertools
import json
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


def summarise(paths):
    """Separate different binaries, computers, fixtures, profiles and observer settings."""
    grouped = defaultdict(list)
    seen = set()
    for path in paths:
        with path.open(encoding="utf-8") as source:
            for number, line in enumerate(source, 1):
                sample = json.loads(line)
                if "unsupported" in sample:
                    yield sample
                    continue
                if sample.get("verified") is not True:
                    raise ValueError(f"Unverified record in {path}, line {number}")
                key = {name: sample[name] for name in ("schema", "campaign", "case", "label", "link", "environment",
                                                       "manifestSHA256", "build", "runnerSHA256", "settings")}
                identity = json.dumps(key, sort_keys=True)
                stamp = (identity, sample["started"])
                if stamp in seen:
                    raise ValueError(f"Duplicate record in {path}, line {number}")
                seen.add(stamp)
                grouped[identity].append(sample)
    for identity, rows in sorted(grouped.items()):
        result = json.loads(identity)
        result["n"] = len(rows)
        metrics = defaultdict(list)
        for row in rows:
            for group in ("times", "resources"):
                for name, value in row[group].items():
                    metrics[name].append(value)
            if row["network"]["complete"]:
                for name, value in row["network"].items():
                    if name != "complete":
                        metrics[name].append(value)
            for name in ("filesPerSecond", "payloadMbit", "payloadUtilisation", "requestsPerFile",
                         "meanOutstanding", "overheadBytes", "verifyMS", "verifiedMS"):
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
            if row["browseMS"]:
                values = sorted(row["browseMS"])
                metrics["browseMedianMS"].append(statistics.median(values))
                metrics["browseP95MS"].append(values[(95 * len(values) - 1) // 100])
                metrics["browseMaxMS"].append(values[-1])
        result["incompleteNetworkRuns"] = sum(not row["network"]["complete"] for row in rows)
        result["metrics"] = {name: stats(samples) for name, samples in metrics.items() if len(samples) == len(rows)}
        yield result
