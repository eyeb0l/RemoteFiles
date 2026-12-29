# Automated acceptance

Use the acceptance runner after integration, from Xcode 27 on a Mac with an
available iOS 27 simulator. It does not require an iPhone, a saved connection,
existing SSH keys, or changes to the Mac's Remote Login/security settings.
The default run combines host, Simulator, VoiceOver and device-compilation
checks. It does not replace a physical-device or real-server journey; see
[manual acceptance](MANUAL_ACCEPTANCE.md) for those checks.

```sh
xcrun simctl list devices available
scripts/test-acceptance.py \
  --simulator SIMULATOR_UDID \
  --output /private/tmp/remotefiles-acceptance-NEW_RUN
```

The output must be a fresh directory outside the checkout. The default mode
requires a clean checkout and identifies the exact commit. While preparing a
local change, add `--allow-dirty`: the runner captures tracked and nonignored
untracked files, records the base commit, full source manifest SHA-256, binary
patch SHA-256, and Git status, then builds that snapshot. A snapshot taken while
another agent changes files fails rather than mixing source versions. Dirty
results describe a working-tree snapshot and must not be attributed to HEAD.

When investigating a running local build, use a fresh log for each invocation.
If you need to act at a particular milestone, you can wait for literal text
without repeatedly searching the entire file:

```sh
python3 -B scripts/wait_for_log.py /private/tmp/remotefiles-acceptance-NEW_RUN/simulator-core-build.log '** TEST BUILD' --timeout 300
```

This reads existing and appended bytes, checking every 100 ms. Exit 0 means
the marker appeared (including a failed build in this example), 1 means the
deadline expired, and 2 means an input or I/O error. Check the runner’s exit
status and report for the actual outcome. Use normal process completion when
you only need the final result.

Retain the output directory: `SUMMARY.md` is the readable report; `summary.json`
contains commands, exit codes, timing, suite counts, test identifiers, source
identity. Compiler/test logs, source/lockfile copies, simulator
inventory, raw xcresult summaries and the signed Simulator/VoiceOver xcresults
remain available for investigation. The runner checks that builds did not alter
captured source or lockfiles. Dependencies use the checked-in resolved versions.

For repeated integration runs, these optional absolute paths reuse build and
dependency caches without reusing an evidence directory:

```sh
scripts/test-acceptance.py --allow-dirty \
  --simulator SIMULATOR_UDID \
  --output /private/tmp/remotefiles-acceptance-NEW_RUN \
  --source-packages /private/tmp/remotefiles-acceptance-SourcePackages \
  --swift-scratch /private/tmp/remotefiles-acceptance-SwiftBuild \
  --derived-data /private/tmp/remotefiles-acceptance-DerivedData
```

Use separate shared build caches for concurrent runs. Builds use two
compiler jobs to keep an 8 GB Mac responsive. The isolated sshd binds
`127.0.0.1:22222`; pass `--port 22223` if another disposable fixture owns that
port. A port collision fails the lane. Each fixture-backed lane keeps the
server's complete, timestamped log as `<lane>-sshd.log` in the output folder, so
a dropped connection can be attributed to the client or the server. `scripts/test-openssh.sh`
explains the fixture's settings. On iOS, XCTest
can report a different error than the test threw when another task throws as the
test fails; fixture tests therefore disconnect in an async teardown block, after
the failure has been recorded, not from `defer`.
In a restricted agent environment, use
the supported approved shell execution workflow for compiler caches,
CoreSimulator and the loopback fixture. Do not change system permissions or
disable sandbox/security checks to make a test pass. Each command has a 30-minute
deadline, including test-host startup, except test execution in the VoiceOver lane, which has
45 minutes, and in the UI lane, which has 80 minutes for its whole journey inventory.
`--timeout-minutes` replaces them all; use
`--timeout-minutes 5` for a bounded infrastructure check. A timeout interrupts only that stage's process group and
allows its fixture cleanup trap to finish before escalation to termination.

## CI selection

[Preview the CI selection for your change](CI.md#selection-rules). The local runner records the lanes you select in `summary.json`.

## Required lanes and failure rules

| Lane | What it establishes | Required outcome |
|---|---|---|
| macOS + loopback OpenSSH | All host core tests, key import/trust, read/stream caps, cancellation and generated server fixtures; actual large-image decode | Every inventoried method runs, no failures or skips; benchmark operations run once on loopback |
| Signed iOS Simulator (core and UI lanes) | Hosted Keychain/UI lifecycle tests, loopback SFTP, generated large-image decode and ordinary demo UI journeys | Every inventoried method runs; only real-server opt-in methods, the physical-device Data Protection assertion and the opt-in Face ID checks may skip |
| Actual VoiceOver service | `XCUIVoiceOverService` speech/focus checks against production reader/image views in the generated `RemoteFilesAccessibility` fixture app | Every VoiceOver method passes; original VoiceOver enabled state is restored |
| Release generic iOS compile | Optimized device-target compilation | Build succeeds; this is not an installable/signed device run |

The runner inventories XCTest methods in platform-specific source and compares
that list with completed method results. An omitted new Xcode test file, crash,
unexpected skip, unexpected retry, nonzero command exit, missing xcresult, or
xcresult/log count mismatch fails acceptance. The inventory deliberately supports
the repository's `os(iOS)`/`os(macOS)` conditionals; a new conditional form must be
handled explicitly, otherwise acceptance fails closed.

There are no automatic retries. An investigated rerun uses a fresh evidence
directory; retain and disclose the first failure. Summary status stays `running`
until all required lanes finish, or `failed` as soon as a lane fails.

For reader landing, use an iPad as well as an iPhone. The iPad retains the folder during detail selection. Consult the [focus investigation](CI_HISTORY.md#reader-loading-focus) and [first-speech timings](CI_HISTORY.md#first-voiceover-speech) when interpreting failures. Physical gestures, rotor navigation and Braille require device acceptance.

Read `allowed_skip_reasons` in the lane summary for each permitted skip. [Face ID setup](KEY_SUPPORT.md) and the [physical iPad results](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session) describe the device requirements. Benchmark timings in the loopback lanes are smoke checks. Measure network latency separately with the [performance harness](PERFORMANCE.md).

## One VoiceOver journey

The runner's `--lane voiceover` runs all of them. To run one, use the `RemoteFilesAccessibility`
scheme in Xcode, or:

```sh
xcodebuild test -project RemoteFiles.xcodeproj -scheme RemoteFilesAccessibility \
  -destination 'platform=iOS Simulator,id=SIMULATOR_UDID' -derivedDataPath DerivedData \
  -only-testing:RemoteFilesAccessibilityUITests/VoiceOverChecks/TEST_NAME \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -maximum-test-execution-time-allowance 360 CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-
```

## UI journeys on an iPad

CI runs the demo UI journeys on an iPhone simulator only. Four need an iPad's workspace, so an iPhone skips them:
run them on an iPad simulator after changing the workspace, the resizing of a window or full screen
(`testAdaptiveWorkspaceKeepsLibraryFolderAndReaderOnIPad`, `testFullScreenGivesTheReaderTheWholeWorkspace`,
`testLastFolderRowCanOpenAfterOpeningAReader`, `testTheEditorKeepsWhatWasTypedWhileTheWindowIsResized`).

Thirteen others are iPhone-only and fail
on an iPad. Six are written for the iPhone's stack: they tap Back or wait for a pushed screen's title
(`testBrowseReadRefreshAndReturn`,
`testDisconnectFromNestedFolderClearsStackAndReconnectsFromHome`,
`testHeadingOutlineAndLinkedDocumentHeadingInReader`, `testLargeFolderKeepsScrollPositionAfterOpeningFile`,
`testLinkedFolderOpensInOneTapAndSortBySizeReordersFiles`,
`testRelativeDocumentNavigationKeepsBackReadingPosition`). Six expect the iPhone's presentation or
layout, such as a sheet's Close button or a folder row clear of the bars
(`testGeneratingAKeyShowsItsDetailsAndDeletesIt`,
`testLivePDFAndOCRSearchFindsPagesWithExplicitOptions`,
`testOriginalExportSystemPickerCancellationKeepsReaderUsable`,
`testSavedPDFAndOCRIndexPersistsRecognizedContents`, and the two `testSavedSearchIndex…` journeys).
Their reasons come from the step each fails at, not from investigating them one by one, so check
that step by hand before treating an iPad failure in one of them as an app bug.

CI runs VoiceOver on an iPhone too. On an iPad simulator the two landing checks,
`testFolderRowReaderLanding` and `testImageFileRowReaderLanding`, passed, but on 18 November 2026 at
least five other VoiceOver journeys failed there on `main`, mostly unable to reach a target by
traversal in the wider layout. Compare with `main` before calling such a failure a regression.

## Verifying search scheduling

When changing scheduling, run the affected suites in Debug and Release.

```sh
swift test -c release --filter 'FolderSearchTests|FileContentSearchTests|OfflineFileTests'
```

The loopback relay stalls encrypted replies while OpenSSH continues working. Check cellular or Tailscale interruption, backgrounding and post-recovery navigation separately on an iPhone.
