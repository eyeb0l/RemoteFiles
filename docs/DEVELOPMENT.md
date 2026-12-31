# Build and test

[Documentation](README.md) · [RemoteFiles](../README.md)

This guide is for building and changing the app. Run commands from the repository
root with Xcode 27.0 or newer and an available iOS 27 simulator; substitute your
simulator name in the examples. For a first look at the app, run the Demo workspace
in step 3 below. To validate a change, choose a test command based on the behavior
you changed and use [automated acceptance](AUTOMATED_ACCEPTANCE.md) when you need
the full integration evidence.

## Build and run

1. Open `RemoteFiles.xcodeproj` in Xcode 27.0 or newer.
2. Select the shared **RemoteFiles** scheme and an iOS 27 simulator. Dependencies resolve from the checked-in lockfile.
3. Run. The app starts with an empty real library. **Settings → Explore Demo** is an explicit sample workspace; it is never used as a connection-error fallback. The `--demo` launch argument also selects that mode.
4. The project uses the Iris Giertuga development team for this workspace. For another developer, select your own signing team under Signing & Capabilities and set an available bundle ID if necessary. Keep the paired iPhone unlocked with Developer Mode enabled when installing or running tests.

```sh
xcodebuild -project RemoteFiles.xcodeproj -scheme RemoteFiles \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build
xcodebuild -project RemoteFiles.xcodeproj -scheme RemoteFiles \
  -destination 'generic/platform=iOS' -derivedDataPath DerivedData-device \
  CODE_SIGNING_ALLOWED=NO build
```

Simulator signing is ad hoc and requires no personal development team. The generic device command checks compilation; it does not produce an installable signed iPhone build.

After adding test files, run `python3 -B scripts/generate-project.py` to include them in the hosted Xcode targets.

## Revyl cloud simulator

From the repository root on a Mac with Xcode 27+, run:

```sh
scripts/revyl.py
```

Install the [Revyl CLI](https://docs.revyl.com/install) first if needed
(`uv tool install revyl`, tested with v0.2.213). On first use, follow the
CLI sign-in link and approve the matching code for the organization that owns
the RemoteFiles project. If sign-in times out, check `revyl ping` and access to
`backend.revyl.ai` over HTTPS. Uploads also use a separate S3 connection.

The [launcher](../scripts/revyl.py) checks for a Free account with pay-as-you-go
off and iOS minutes remaining, then builds the [preview profile](../.revyl/config.yaml)
locally. It uploads the simulator bundle to the linked **RemoteFiles** iOS app,
checks the balance again and opens that exact build on an iPhone 18 Pro in
Demo mode. Try **Projects → Reports**. Revyl retains
session video and device logs, so keep real server details and keys out of the session.

**Stop the session when finished** using the stop command printed by Revyl.
Closing the viewer can leave it running. The five-minute timeout applies to
inactivity only. Use `revyl device list` to find the session ID if needed.

```sh
revyl device stop --session-id <session-id> --wait
revyl billing status                         # current shared allowance
scripts/revyl.py --build-only                # no sign-in, upload or session
scripts/revyl.py --no-open                   # print the live link for another browser
revyl device targets --platform ios          # choose a model with iOS 27 or later
scripts/revyl.py --model "iPhone Duo"
```

Each launch requests one simulator. The linked project has automatic PR
reviews disabled. The launcher uses no cloud build or CI trigger. A bare
`revyl build` defaults to uploading source for a remote build and bypasses
the launcher's allowance checks. For the local regression
tests, run `python3 -B scripts/test_revyl.py`.

## Focused checks across worktrees

A new Git worktree has no compiled dependencies. For repeated local checks in
trusted worktrees of the same clone, use the shared incremental build:

```sh
python3 -B scripts/local_build.py swift --filter RemotePathBoundaryTests
python3 -B scripts/local_build.py --wait 600 --fail-on-unexpected-skip xcode --configuration Release --only RemoteFilesTests/FolderBrowsingTests --only RemoteFilesTests/FolderListingTests
python3 -B scripts/local_build.py xcode --only RemoteFilesUITests/RemoteFilesUITests/testAdaptiveWorkspaceKeepsLibraryFolderAndReaderOnIPad --simulator IPAD_UDID
python3 -B scripts/merge_check.py --base origin/main --forbid-project-diff BRANCH_A BRANCH_B
```

The Xcode command builds for testing unless you supply a dedicated simulator
UDID. Choose one or more bundles, classes or methods within a single scheme
(`RemoteFilesTests`, `RemoteFilesUITests`, or `RemoteFilesAccessibilityUITests`).
`local_build.py` syncs `Package.resolved` into the Xcode workspace and prints
`PACKAGES_SHA256=...` so paired benchmark arms can confirm identical resolved
packages; pass `--cache-dir` to place the shared cache on another volume,
`--wait SECONDS` to queue on a busy cache instead of failing immediately, and
`--fail-on-unexpected-skip` to mirror CI's rejection of unexpected `XCTSkip`s.
For tests that need OpenSSH, prefix the command with `scripts/test-openssh.sh`
and reserve the ports as below.

The first run builds from scratch. Subsequent runs copy changed build inputs
(including local edits and new test files), remove deleted ones and let SwiftPM
or Xcode decide what to rebuild. Diagnostics refer to the printed copy. Edit
the original worktree. Avoid editing during the copy. One check can use a
clone’s cache at a time. If busy, use the direct commands below. To reclaim
space, remove that copy’s parent directory under
`~/Library/Caches/RemoteFiles/LocalBuilds` while idle. Use the acceptance
runner for recorded source identity and complete test inventories.

## Reproducible verification

The package tests are a useful starting point. Use the OpenSSH launcher when a
change touches transport or its fixture, and the signed Simulator host for iOS
and Keychain behavior. The commands below do not establish physical-device
acceptance.

```sh
swift test                         # unit tests; real-server cases explicitly skip without a fixture
scripts/test-openssh.sh swift test  # isolated real OpenSSH fixture, generated temporary keys
scripts/test-openssh.sh xcodebuild -project RemoteFiles.xcodeproj \
  -scheme RemoteFiles -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath DerivedData -collect-test-diagnostics never \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- test
python3 -B Fixtures/generate-fixtures.py /private/tmp/remotefiles-fixtures
# Optional actual iOS VoiceOver speech/focus checks (Xcode 27, local fixtures):
python3 -B scripts/test-acceptance.py --lane voiceover --simulator SIMULATOR_UDID \
  --output /private/tmp/remotefiles-voiceover-run
```

The optional VoiceOver lane builds the generated `RemoteFilesAccessibility` scheme, whose app puts a local fixture entry point around the production packages. It tests the current production reader/image views, records actual `XCUIVoiceOverService` utterances and screenshots, and restores the original Simulator VoiceOver enabled state after each test. It does not install on a physical phone or open external links. Simulator speech/focus checks do not establish touch gestures, rotor behaviour, Braille, or physical-device acceptance.

Use the signed simulator test command for the actual Keychain tests: an unsigned simulator test host returns Keychain error `-34018`. The fixture launcher forwards its environment into iOS XCTest through `TEST_RUNNER_REMOTEFILES_*`; do not run the integration test command without the launcher and count skipped server tests as passed. `-collect-test-diagnostics never` avoids diagnostic collection unrelated to this bounded test run.

The OpenSSH fixture binds loopback port 22222 (override `REMOTEFILES_TEST_PORT`) and starts a separate bastion on the next port (override `REMOTEFILES_TEST_JUMP_PORT`). Reserve both ports. Each server authorises only its own generated test keys in a temporary file, uses its own host keys/config, disables passwords/PAM, and cleans up on exit. The bastion forwards only to loopback test listeners, and its log is kept as `<lane>-sshd-jump.log`. It does not edit the Mac’s SSH configuration or existing keys. It runs under the current account, so tests intentionally touch only its generated fixture directory. Starting this fixture requires permission to run local loopback networking in restricted environments.

### Focused checks on a shared Mac

A Swift test filter limits execution. A fresh build can still compile the entire test
target and its dependencies. Group the affected suites and let the build system
update the same output directory after each edit. For example, for a search change
that affects query options and folder matching, run

```sh
python3 -B scripts/local_build.py swift --filter 'SearchQueryOptionsTests|FolderSearchTests'
```

Use the [shared runner](#focused-checks-across-worktrees) for a single simulator
selection. For multiple selections, a busy cache or a clean build, use one
`xcodebuild test` with `-jobs 2`, a worktree-local
`-derivedDataPath`, `-onlyUsePackageVersionsFromResolvedFile` and one
`-only-testing:` argument per affected suite. Keep the fixture and signing setup
above when required. Check the result lists every requested suite and investigate
unexpected skips. Rebuild after edits. Reserve `test-without-building` for the
exact inputs and configuration already built.

When coordinating work, give one agent the build for a given checkout. Share the
commit, any uncommitted diff, command, destination and result with reviewers.
Independent builds need separate output directories. Avoid starting competing builds
during timing measurements.

For profiling, start with a short recording of one interaction. Check free space
on both the temporary and output volumes before extending it. An external trace
destination can still leave large working files on the internal disk. Collect
Allocations separately when a CPU sample or hitch recording leaves a memory
question open. Keep the evidence needed to reproduce failures and clean up only
your own disposable products.

### Agent reminders

[AGENTS.md](../AGENTS.md) gives the defaults before a command runs. Claude Code
imports it from [CLAUDE.md](../CLAUDE.md). The repository also supplies
[Codex](https://developers.openai.com/codex/hooks/) and
[Claude Code](https://code.claude.com/docs/en/hooks) PreToolUse hooks.
Review the project hooks in `/hooks` in each client. Codex skips new or changed
definitions until you trust them. Only use these in a trusted checkout.

For common direct filtered tests, simulator builds and grep/sleep loops,
the hook gives the agent a reminder for its **next** command. The original
command still runs with its existing permissions. The hook never executes
the command text, records it or sends it elsewhere. Complex shell commands
may go unrecognized. Run `python3 -B scripts/test_agent_hint.py` to check
both configurations without starting an agent.

To assess adoption after rollout, sample local command history for focused
checks that either runner could express. Count helper uses and eligible
direct calls separately, excluding clean builds, unsupported options and
cache contention. Compare median and p95 durations for equivalent checks.
A reminder alone does not establish that an agent used the helper.

### Latency benchmark

Loopback has almost no latency, so it hides round-trip costs. `scripts/benchmark-latency.sh` starts the same isolated fixture and puts `scripts/latency_proxy.py`, a loopback TCP proxy that delays each direction by half the RTT, in front of it. It then times cold connect, listings, a symlink lookup, small and large reads, an unchanged reopen, a 3 MiB download, and [saving an edit, renaming, moving and deleting](FILE_MANAGEMENT.md#how-fast). Arguments are RTT in milliseconds (default 40), per-direction Mbit/s (default 0, unlimited) and runs (default 5); each `BENCH` line reports the median and fastest run.

```sh
scripts/benchmark-latency.sh 40        # Tailscale or good Wi-Fi
scripts/benchmark-latency.sh 150 20    # cellular-like: 150 ms RTT, 20 Mbit/s
```

The proxy models fixed delay only, with no loss, jitter or reordering, and it changes no system network settings. Use it to compare revisions on the same Mac, not to predict field timings.

For optimized builds, more scenarios, memory and physical-device runs, use `scripts/benchmark_performance.py`; see [Performance](PERFORMANCE.md).

See [real-server acceptance](REAL_SERVER_ACCEPTANCE.md) for what has passed on devices, [manual acceptance](MANUAL_ACCEPTANCE.md) for what is outstanding, [SSH transport](SSH_TRANSPORT.md) for how connections are used, and [ROADMAP.md](../ROADMAP.md) for deferred scope. Citadel is vendored from an exact upstream commit with cancellation, authentication, SFTP and output-bound fixes; its original license is retained. See [its provenance](../Vendor/Citadel/UPSTREAM.md) before replacing it with a published package.

## Full acceptance

For repeatable verification of the current source, use
[scripts/test-acceptance.py](../scripts/test-acceptance.py) with an available iOS 27
Simulator and a fresh evidence directory. It records the exact source snapshot,
requires all macOS/OpenSSH, signed hosted/demo UI, actual VoiceOver and Release
compile lanes, and reports missing tests or unexpected skips as failures.
[Automated acceptance](AUTOMATED_ACCEPTANCE.md) distinguishes these results
from the physical-device and human checks that remain.

## GitHub Actions CI

[Preview the lanes for a change](CI.md#selection-rules) or [investigate a failed run](CI.md#investigating-a-failure).

## Renderer performance

Textual is locally vendored at the original pinned revision with focused startup and reader accessibility fixes. [Provenance](../Vendor/Textual/UPSTREAM.md) records the changes and license; [performance evidence](READER_PERFORMANCE.md) records simulator and physical-iPhone measurements, tests, and remaining limits.
