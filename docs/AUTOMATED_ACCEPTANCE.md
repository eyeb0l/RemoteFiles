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

Retain the output directory: `SUMMARY.md` is the readable report; `summary.json`
contains commands, exit codes, timing, suite counts, test identifiers, source
identity and exclusions. Compiler/test logs, source/lockfile copies, simulator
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
a dropped connection can be attributed to the client or the server. The fixture
disables OpenSSH per-source penalties: tests deliberately abandon handshakes, and
penalised loopback connections would otherwise fail later, unrelated tests.
sshd runs with an empty `TZ` (UTC): otherwise macOS reloads a zoneinfo file for
the long name of every listed entry, which made the 1,000-entry folder exceed its
deadline under a fresh simulator's boot load. The two directory-service lookups
per entry remain, so fixture listings stay sensitive to host load. On iOS, XCTest
can report a different error than the test threw when another task throws as the
test fails; fixture tests therefore disconnect in an async teardown block, after
the failure has been recorded, not from `defer`.
In a restricted agent environment, use
the supported approved shell execution workflow for compiler caches,
CoreSimulator and the loopback fixture. Do not change system permissions or
disable sandbox/security checks to make a test pass. Each command has a 30-minute
deadline, including test-host startup, except test execution in the VoiceOver lane, which has
45 minutes, and in the UI lane, which has 60 minutes for its whole journey inventory.
`--timeout-minutes` replaces them all; use
`--timeout-minutes 5` for a bounded infrastructure check. A timeout interrupts only that stage's process group and
allows its fixture cleanup trap to finish before escalation to termination.

## CI selection

[Preview the CI selection for your change](CI.md#selection-rules). The local runner records the lanes you select in `summary.json`.

For a shorter local run, use `--lane simulator-ui --ui-shard 1` or `--ui-shard 2`
with a fresh output directory for each; CI no longer shards. The sorted full UI
inventory is split into alternating methods, including future methods automatically.
Each shard still builds the complete UI target and fails for missing, extra, repeated,
failed or unexpectedly skipped results. Its metadata and summary identify partial
coverage; both shards are needed for full UI acceptance. Omit `--ui-shard` for the
whole-UI run. Sharding cannot be combined with other lanes, and command/per-method
timeouts are unchanged. Run shards serially when sharing a simulator or build cache.

## Required lanes and failure rules

| Lane | What it establishes | Required outcome |
|---|---|---|
| macOS + loopback OpenSSH | All host core tests, key import/trust, read/stream caps, cancellation and generated server fixtures; actual large-image decode | Every inventoried method runs, no failures or skips; benchmark operations run once on loopback |
| Signed iOS Simulator | Hosted Keychain/UI lifecycle tests, loopback SFTP, generated large-image decode and ordinary demo UI journeys | Every inventoried method runs; only real-server opt-in methods, the physical-device Data Protection assertion and the opt-in Face ID checks may skip |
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

The VoiceOver checks can also be run independently, from the
`RemoteFilesAccessibility` scheme in Xcode or with the script below, which takes an
optional derived-data directory and test identifier. Set
`REMOTEFILES_SOURCE_PACKAGES_DIR` to reuse a locked package checkout directory;
otherwise it uses normal Xcode package resolution:

```sh
REMOTEFILES_SOURCE_PACKAGES_DIR=/private/tmp/remotefiles-acceptance-SourcePackages \
  scripts/test-voiceover.sh SIMULATOR_UDID /private/tmp/remotefiles-voiceover-NEW_RUN
```

## UI journeys on an iPad

CI runs the demo UI journeys on an iPhone simulator only. On a physical iPad in the first iPad
session, 22 of them failed ([18 November](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session)).
Run again on an iPad Pro 11-inch (M5) Simulator (iOS 27.2, portrait) on 18 November, those 22 now
come out as follows:

- Two passed already, after the first session's fixes: the arrow-key journey and the offline copy
  journey.
- Six failed because the workspace's column identifiers (`workspace-library`, `workspace-folder`,
  `workspace-reader`) replaced the identifier of every element inside their column: the reader's
  source text reported `workspace-reader`, not `Bounded source text`. Each column is now a container
  element that carries its own identifier, and the six pass, among them the keyboard journey whose
  first ⌘F had seemed iPad-specific.
- `testSearchingSubfoldersFindsNestedNamesKeepsResultsAndSwitchesBack` tapped the iPhone's Back
  button; on the iPad that button is the folder's title, whose menu then swallowed the next tap. The
  journey goes back only on a stack now, and passes.

The other thirteen are iPhone-only. Six are written for the iPhone's stack: they tap Back or wait
for a pushed screen's title (`testBrowseReadRefreshAndReturn`,
`testDisconnectFromNestedFolderClearsStackAndReconnectsFromHome`,
`testHeadingOutlineAndLinkedDocumentHeadingInReader`, `testLargeFolderKeepsScrollPositionAfterOpeningFile`,
`testLinkedFolderOpensInOneTapAndSortBySizeReordersFiles`,
`testRelativeDocumentNavigationKeepsBackReadingPosition`). Seven expect the iPhone's presentation or
layout, such as a sheet's Close button or a folder row clear of the bars
(`testKeyDetailsShowFingerprintAndPublicKeyWithoutAddedHyphens`,
`testLivePDFAndOCRSearchFindsPagesWithExplicitOptions`,
`testOriginalExportSystemPickerCancellationKeepsReaderUsable`,
`testSavedPDFAndOCRIndexPersistsRecognizedContents`, and the three `testSavedSearchIndex…` journeys).
Their reasons come from the step each fails at, not from investigating them one by one, so check
that step by hand before treating an iPad failure in one of them as an app bug. The workspace
journey, `testAdaptiveWorkspaceKeepsLibraryFolderAndReaderOnIPad`, covers the iPad layout itself.

On the same simulator the VoiceOver checks' two landing checks, `testFolderRowReaderLanding` and
`testImageFileRowReaderLanding`, passed with and without the container change. Seven of the other
VoiceOver journeys failed on `main` there as well, mostly unable to reach a target by traversal in
the wider layout; with the change, five of those seven still failed and none newly did. CI runs
VoiceOver on an iPhone.

## Verifying search scheduling

When changing scheduling, run the affected suites in Debug and Release.

```sh
swift test -c release --filter 'FolderSearchTests|FileContentSearchTests|OfflineFileTests'
```

Run just this investigation's suites on a supported Mac with:

```sh
scripts/test-openssh.sh swift test --filter 'FolderSearchTests|SFTPIntegrationTests'
```

The loopback relay stalls encrypted replies while OpenSSH continues working. Check cellular or Tailscale interruption, backgrounding and post-recovery navigation separately on an iPhone.

<a id="october-3-baseline"></a>
## Historical baseline: October 3

The initial source snapshot was copied from clean commit
`5522b660651412d3d42fd8b05286e95f176e8d49` on
`codex/remote-files-preview`. Toolchain: Xcode 27.0 (27A266a), Swift 6.4;
selected destination: iPhone 18 Pro, iOS 27.0 (24A434), UDID
`2AD111FE-5A34-4EBF-A9E4-6302E9255002`.

Baseline evidence is retained locally under
`/private/tmp/remotefiles-baseline-acceptance-5522b660` with source at
`/private/tmp/remotefiles-baseline-5522b660.DnSr5B`. These are local run paths,
not portable dependencies or committed test results.

| Baseline lane | Passed | Failed | Skipped | Interpretation |
|---|---:|---:|---:|---|
| macOS without SSH fixture | 40 | 1 | 6 | Persistence write failed; real SSH was deliberately absent |
| macOS with loopback SSH | 40 | 7 | 0 | Persistence plus all six SSH methods failed during fixture metadata creation, before authentication |
| Signed Simulator initial attempt | 0 | — | — | Products compiled/signed; no method results during 10 minutes; explicitly interrupted |
| Signed Simulator bounded retry | 0 | — | — | Existing signed products; no method results during six minutes; explicitly interrupted |
| Baseline VoiceOver | — | — | — | Not run after the bounded Simulator startup attempts stalled |

The host failures exposed unconditional use of iOS complete-file protection in
`MetadataStore` on macOS. An independent disposable write probe passed plain and
atomic writes, while complete-file-protection writes failed with `EPERM`. This
baseline does not establish SSH or persistence success. The compatibility fix
and feature changes require a new aggregate run of their own exact snapshot.

The baseline large-image method did execute: 73,533,330 input bytes became
1600 × 800 pixels / 5,120,000 decoded bytes. This measures the decoded thumbnail
allocation, not peak process RSS. XCTest snapshot latency does not establish a
sub-200 ms cached first display.

## Remaining user/device participation

| Check | Minimum participation |
|---|---|
| Repeat automated lanes | None once the Mac's checkout, Xcode and simulator are available |
| Physical build and Keychain/network lifecycle regression | Connect and unlock the iPhone; keep it available for the device run |
| Local Network denial and Settings recovery | Grant authorization for the controlled permission exercise and perform requested device Settings changes |
| Changed-server refresh/background recovery | Authorize a disposable server fixture; keep the device connected/unlocked; real-server mutation remains separate authorization |
| Touch selection/copy and original Save to Files | Perform text-selection gestures; choose a Files destination and reopen/compare the exported file |
| VoiceOver continuous reading, focus return and rotor | Enable VoiceOver and perform the documented touch/rotor gestures on the current build |
| Braille reading/navigation | Pair a Braille display and exercise navigation/readback |
| Physical cached-first-display timing | Make the iPhone available for an instrumented Release measurement; no snapshot-timing proxy |

Keep device tests distinct from simulator results. No unavailable physical test
is counted as passed.
