#!/usr/bin/env python3
"""Check in-memory N-way merge order for parallel PR branches without touching any worktree."""
import argparse
import itertools
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
PROJECT_PATHS = (
    "RemoteFiles.xcodeproj/project.pbxproj",
    "RemoteFiles.xcodeproj/xcshareddata/xcschemes/RemoteFiles.xcscheme",
    "RemoteFiles.xcodeproj/xcshareddata/xcschemes/RemoteFilesCoreCI.xcscheme",
    "RemoteFiles.xcodeproj/xcshareddata/xcschemes/RemoteFilesAccessibility.xcscheme",
)
PIN_PATHS = (
    "Package.resolved",
    "RemoteFiles.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
)


def git(repo, *args, ok=(0,)):
    result = subprocess.run(["git", *args], cwd=repo, capture_output=True, text=True, check=False)
    if result.returncode not in ok:
        raise RuntimeError(result.stderr.strip() or f"git {' '.join(args)} failed ({result.returncode})")
    return result


def check_merges(repo, base_ref, ref_names, forbid_diffs=()):
    base_sha = git(repo, "rev-parse", base_ref + "^{commit}").stdout.strip()
    refs = {}
    changed_counts = {}
    forbidden_hits = {}
    for name in ref_names:
        sha = git(repo, "rev-parse", name + "^{commit}").stdout.strip()
        refs[name] = sha
        changed = [
            line for line in git(repo, "diff", "--name-only", "--merge-base", base_sha, sha).stdout.splitlines()
            if line
        ]
        changed_counts[name] = len(changed)
        hits = sorted(set(changed).intersection(forbid_diffs))
        if hits:
            forbidden_hits[name] = hits

    names = list(ref_names)
    if len(names) <= 4:
        orders = list(itertools.permutations(names))
    else:
        turns = [names[i:] + names[:i] for i in range(len(names))]
        orders = list(itertools.permutations(names, 2)) + turns + [t[::-1] for t in turns]

    trees = set()
    conflicts = {}
    for order in orders:
        head = base_sha
        for name in order:
            merged = git(
                repo, "merge-tree", "--write-tree", "--name-only", "--no-messages", head, refs[name], ok=(0, 1)
            )
            lines = merged.stdout.splitlines()
            tree = lines[0] if lines else ""
            if merged.returncode != 0:
                conflicts.setdefault(name, set()).update(line for line in lines[1:] if line)
                break
            head = git(
                repo,
                "-c", "user.name=merge_check",
                "-c", "user.email=merge_check@localhost",
                "-c", "commit.gpgsign=false",
                "commit-tree", tree, "-p", head, "-p", refs[name], "-m", "merge_check",
            ).stdout.strip()
        else:
            if len(order) == len(names):
                trees.add(tree)

    return {
        "base": base_ref,
        "baseSha": base_sha,
        "refs": {n: {"sha": refs[n], "changedCount": changed_counts[n]} for n in names},
        "ordersTested": len(orders),
        "distinctFullTrees": len(trees),
        "conflicts": {k: sorted(v) for k, v in sorted(conflicts.items())},
        "forbiddenDiffs": forbidden_hits,
        "ok": (not conflicts) and (not forbidden_hits),
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=str(ROOT))
    parser.add_argument("--base", default="origin/main")
    parser.add_argument("--forbid-project-diff", action="store_true",
                        help="Fail if any branch modifies generated RemoteFiles.xcodeproj project/schemes")
    parser.add_argument("--forbid-pin-diff", action="store_true",
                        help="Fail if any branch modifies Package.resolved lockfiles")
    parser.add_argument("--forbid-diff", action="append", default=[])
    parser.add_argument("--json", action="store_true")
    parser.add_argument("refs", nargs="+")
    args = parser.parse_args(argv)

    forbid = list(args.forbid_diff)
    if args.forbid_project_diff:
        forbid.extend(PROJECT_PATHS)
    if args.forbid_pin_diff:
        forbid.extend(PIN_PATHS)

    try:
        report = check_merges(Path(args.repo), args.base, args.refs, tuple(forbid))
    except RuntimeError as exc:
        print(f"merge_check: {exc}", file=sys.stderr)
        return 2

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(f"base {report['base']} ({report['baseSha'][:12]})")
        for name, info in report["refs"].items():
            print(f"  {name} {info['sha'][:12]} ({info['changedCount']} files)")
        if report["forbiddenDiffs"]:
            print("FORBIDDEN DIFFS:", report["forbiddenDiffs"])
        if report["conflicts"]:
            print("CONFLICTS:", report["conflicts"])
        else:
            print(f"no conflicts in {report['ordersTested']} orders; {report['distinctFullTrees']} distinct tree(s)")
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
