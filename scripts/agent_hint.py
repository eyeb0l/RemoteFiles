"""Suggest faster local checks to agents without changing or authorising commands."""
import json
import re
import shlex
import sys


def hint(command):
    # Recognize common invocations only. Never evaluate or repeat shell input in model context.
    try:
        words = shlex.split(command)
    except ValueError:
        return None
    if words[:1] in (["scripts/test-openssh.sh"], ["./scripts/test-openssh.sh"]):
        words = words[1:]
    if words[:1] == ["xcrun"]:
        words = words[1:]
    if words[:2] == ["swift", "test"]:
        flags = [word.split("=", 1)[0] for word in words[2:] if word.startswith("-")]
        if flags.count("--filter") == 1 and set(flags) <= {"--filter", "-j", "--jobs", "--force-resolved-versions"}:
            return ("For the next focused package test, use python3 -B scripts/local_build.py swift --filter PATTERN "
                    "when compatible. Keep required fixture wrappers.")
    if words[:2] == ["swift", "build"]:
        flags = [word.split("=", 1)[0] for word in words[2:] if word.startswith("-")]
        if "--force-resolved-versions" not in flags or not ({"-j", "--jobs"} & set(flags)):
            return ("For direct swift build runs on a shared Mac, pass --force-resolved-versions and -j 2 "
                    "so dependency versions stay pinned and compiler fan-out stays bounded.")
    if words[:1] == ["xcodebuild"]:
        if "-derivedDataPath" in words and "-onlyUsePackageVersionsFromResolvedFile" not in words:
            return ("Pass -onlyUsePackageVersionsFromResolvedFile (with Package.resolved synced) on direct "
                    "xcodebuild runs so package versions match the tracked lockfile.")
        selections = [w for w in words if w.startswith("-only-testing:")]
        if len(selections) != 1 or not re.fullmatch(
                r"-only-testing:RemoteFiles(?:AccessibilityUI|UI)?Tests(?:/[^/]+){0,2}", selections[0]):
            return None
        if set(words).intersection({"clean", "Release", "-xctestrun", "-resultBundlePath", "-testPlan",
                                    "-workspace", "-xcconfig", "-sdk", "-skip-testing"}):
            return None
        if any(w.startswith("-skip-testing:") for w in words):
            return None
        if "test" in words and any(w.startswith("platform=iOS Simulator,id=") for w in words):
            return ("For the next compatible Debug simulator test, use python3 -B scripts/local_build.py xcode "
                    "--only BUNDLE/CLASS/METHOD --simulator UDID. Keep required fixture wrappers.")
        if "build-for-testing" in words and "generic/platform=iOS Simulator" in words:
            return ("For the next compatible Debug simulator build, python3 -B scripts/local_build.py xcode "
                    "--only BUNDLE builds for testing without launching a simulator.")
    if words[:1] in (["find"], ["rg"]) and any(
            w == "~" or w.startswith(("~/", "$HOME", "/Users/", "/Volumes/")) for w in words[1:]):
        return ("Keep representative corpus scans inside this checkout with git ls-files or generated fixtures; "
                "do not scan home folders, other projects, or external volumes.")
    polling = (words[:2] == ["until", "grep"] or words[:3] == ["while", "!", "grep"]
               or (words[:1] == ["for"] and "grep" in words and "break;" in words))
    if polling and "sleep" in words:
        return ("For a literal milestone in a fresh local log, use python3 -B scripts/wait_for_log.py LOG MARKER "
                "--timeout SECONDS. Check the producer's exit status separately.")
    return None


def main():
    try:
        event = json.load(sys.stdin)
    except (ValueError, RecursionError):
        return
    if not isinstance(event, dict) or event.get("tool_name") != "Bash" or event.get("hook_event_name") != "PreToolUse":
        return
    args = event.get("tool_input")
    if isinstance(args, dict) and isinstance(args.get("command"), str):
        message = hint(args["command"])
        if message:
            print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": message}}))


if __name__ == "__main__":
    main()
