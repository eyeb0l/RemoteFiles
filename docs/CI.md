# CI policy and timing

[Build and test](DEVELOPMENT.md) · [Automated acceptance](AUTOMATED_ACCEPTANCE.md) · [CI history](CI_HISTORY.md)

This page explains which checks a change receives, how to reproduce them, and
where to find the evidence. A green CI run covers only the jobs selected for
that change; it is not by itself evidence of a physical-device or real-server
check. For the full local suite and its failure rules, see
[Automated acceptance](AUTOMATED_ACCEPTANCE.md). Known failures, by
symptom, are in [CI history](CI_HISTORY.md).

## Tiers

The [workflow](../.github/workflows/ci.yml) defines each job and its schedule. The [lane selector](../scripts/ci_scope.py) prints the jobs a change needs.

The quick tier finds logic, transport, Keychain, persistence and reader regressions
within about twenty-five minutes and rarely fails for environmental reasons. The UI and
extended tiers run on three-CPU hosted runners, failed about one first attempt in
three during October, and were re-run on the same commit 39 times, 22 of which then
passed without a code change. They now run once per merged change, nightly, and
before merge only when a change can be exercised nowhere else. No lane waits for
another's tests: every simulator lane starts as soon as the shared build is ready, and the macOS
and Release lanes start at once. A lane that fails first therefore no longer saves the others' time.

## Selection rules

Changes confined to test suites run only the suites they touch, on pull requests and on
`main`. Core tests select both quick jobs, UI tests select all three UI shards, and
VoiceOver fixtures select VoiceOver. Each simulator lane still requires its build.
A change to shared code also selects its normal lanes, including UI on `main`.
Nightly runs and explicit full acceptance still exercise every lane.

A push to `main` considers changes since the last validated base, because a new push can cancel the previous run. For an evidence-based skip, the [selector tests](../scripts/test_ci_scope.py) cover tree identity, ancestry, fork exclusion and completeness of the job listing.

Any API error, timeout, rate limit or malformed response runs every selected lane, and the
job log names the cause. The log also names the run behind each skip. A head that was behind `main`
at merge never qualifies, even if its test merge matched the merged tree, because the API
does not report which merge commit a run tested. The nightly run still executes every
lane on `main`.

On 14 November 2026, for example, `e3c59a5` changed a workflow, which selects every lane,
and its run on `main` was cancelled 26 minutes later by `76f8213`, whose own diff selected
only the UI journeys. VoiceOver and the Release compile reached that workflow change only in
the next nightly run.

Preview a decision with
`python3 -B scripts/ci_scope.py --base "$(git merge-base origin/main HEAD)" --head "$(git rev-parse HEAD)"`;
add `--main-push` to see what the merge will run. That preview classifies from `--base`
and assumes no evidence unless `GITHUB_REPOSITORY=eyeb0l/RemoteFiles` is set, which reads
the real earlier runs and evidence with your `gh` login. `scripts/test_ci_scope.py` covers each rule.

## Required merge checks

Require **Repository checks** and **CI gate** on `main`, bound to the **GitHub
Actions** app (ID `15368`). Do not require individual Mac jobs: they intentionally
skip for changes outside their tier. GitHub accepts skipped required jobs, so
requiring those names alone would not prove that a selected lane actually ran.

The [gate checks](../scripts/test_ci_gate.py) exercise success, failure, cancellation, skipped jobs and missing selection outputs.

Protection must apply to administrators, block force pushes and deletions, and
require PRs with zero mandatory approvals. Keep **Require branches to be up to
date before merging** off: the gate requires the current PR's selected checks
without forcing another run after each unrelated merge. This does not guarantee
that a PR tested against an older base still works with newer changes; the push
and nightly runs continue to validate `main`. Repository administrators can still
edit the protection settings.

On 4 November 2026, the live branch API reported `protected: false`, both the
ruleset and effective branch-rule APIs returned empty collections, and GraphQL
reported no branch-protection rules. The protection below was then installed
with administration access and verified by reading the API back. Existing PRs
must incorporate the gate workflow before they can merge; the gate's own PR
provides it during this transition. The initial setup command was:

```sh
gh api --method PUT repos/eyeb0l/RemoteFiles/branches/main/protection --input - <<'JSON'
{
  "required_status_checks": {
    "strict": false,
    "checks": [
      {"context": "Repository checks", "app_id": 15368},
      {"context": "CI gate", "app_id": 15368}
    ]
  },
  "enforce_admins": true,
  "required_pull_request_reviews": {"required_approving_review_count": 0},
  "restrictions": null,
  "allow_force_pushes": false,
  "allow_deletions": false
}
JSON
```

For repositories with existing protection, preserve their other requirements
instead of replacing them with this initial setup. Verify the result with
`gh api repos/eyeb0l/RemoteFiles/branches/main/protection`: both checks must appear
with the expected app ID, `enforce_admins.enabled` must be `true`, and
`required_status_checks.strict` must be `false`. Without administration access,
use Settings → Branches → Add branch protection rule, pattern `main`, and apply
the requirements above. Run `python3 -B -m unittest discover -s scripts -p 'test_ci_gate.py' -v`
for the focused gate and workflow-wiring regressions.

## Gate guard

Both required checks are defined by files a pull request can edit: the workflow and its
actions, `scripts/ci_scope.py`, which chooses the lanes, `scripts/ci_gate.py`, which judges
them, and the runner. A pull request that weakens one of them can then pass it, and a change
to `ci_scripts/` alone starts no Mac lane at all, although those scripts run in Xcode Cloud
with signing access.

`.github/workflows/gate-guard.yml` reports this as a separate check, **Gate unchanged**. It runs
on `pull_request_target`, so its definition and `scripts/gate_guard.py` come from the base
branch and the pull request cannot alter them. It checks out only the base branch's `scripts`,
never the pull request's code, holds a read-only token and uses no secret. It lists the pull
request's changed files through the API and fails if any is part of the gate: everything
`ci_scope.py` lists as `INFRASTRUCTURE`, `scripts/gate_guard.py` itself, `scripts/rerun_lost_macs.py`, and `ci_scripts/`. A
file renamed out of the gate counts, and a pull request with too many files to list in full
fails as well. It runs again when a pull request's base changes, because retargeting a stacked
pull request can bring gate changes from its old base into its diff without a new commit. It also
runs again when only the title or description changes. Until 27 December 2026 it skipped those, and
the skipped result replaced a failed one: an edit to #233's description hid its failure.

The check is deliberately not required. A failure does not mean the change is wrong; it means
the other checks passing proves less than usual, so a person reads the diff and merges. GitHub
then reports the pull request as unstable rather than clean, which stops an agent that merges
only clean pull requests. Run `python3 -B -m unittest discover -s scripts -p 'test_gate_guard.py' -v`
for its regressions. Because the workflow is read from the base branch, a change to it takes
effect only after it merges, and cannot be tried on the pull request that makes it.

GitHub blocks `pull_request_target` in public repositories unless an Actions policy allows it, so
the check depends on a repository setting as well as on these files. The policy is **Allow Gate
guard on pull_request_target** under Settings → Actions → Policies: active, for
`.github/workflows/gate-guard.yml` alone, with one event rule that allows `pull_request_target`.
`gh api repos/eyeb0l/RemoteFiles/actions/policies` lists it. Without it every run ends as a
startup failure with no job, so a pull request shows no **Gate unchanged** check at all rather
than a failed one, and nothing marks it unstable. A pull request with no such check has not been
looked at by the guard; see
[18 December 2026](CI_HISTORY.md#18-december-2026-gate-guard-had-not-run-since-2-december).

## Lost Macs

GitHub sometimes loses contact with a hosted Mac, usually about 47 minutes into a simulator job, and on others the
Mac stops answering before any test starts
([why](CI_HISTORY.md#26-december-2026-some-runners-stop-answering-once-the-simulator-boots)). Neither says anything
about the code. When a CI run fails, `.github/workflows/rerun-lost-macs.yml` reads why each job failed, and runs
the failed ones again if all of them ended that way. It recognises GitHub's own "lost communication with the
server" annotation, if nothing else in the job is recorded as failed, and the "Runner stopped answering" one that `scripts/test-acceptance.py` leaves.

The Mac can also [stop answering during XCTest setup](CI_HISTORY.md#29-december-2026-xctest-stuck-before-launch).
In a simulator test job, three consecutive empty process samples must all show the same Xcode session
still waiting for its first test-manager socket, with no test output. The runner checks again before
interrupting that command. It keeps the failed lane and its evidence. Only a signal exit with the same
setup evidence, no results and a verified source tree can request a retry. An unfamiliar Xcode log
format leaves the normal command deadline in force.

It leaves a run alone if any job failed for another reason, after its third attempt, if it came from a fork, or if a
newer run exists that the re-run would cancel. So a test that ran and failed is never given a second chance, and a person still sees it.

The workflow runs from `main`, never checks out a pull request's code, and holds a token that can re-run and cancel
workflow runs but not write to the repository. A change to it takes effect only after it merges.
[Its script](../scripts/rerun_lost_macs.py) prints the reason for each decision in the job log;
`scripts/test_rerun_lost_macs.py` covers each rule.

## Lanes

Each Mac job runs `scripts/test-acceptance.py` against its dedicated checkout, with a
fresh evidence directory. **Build / simulator** runs `build-for-testing` once for the
selected core, UI and VoiceOver lanes, for `generic/platform=iOS Simulator` and only for
the Mac's own architecture, and passes the products to their jobs as an artifact of the
same run. The archive names the commit and source hash it was built from, and a test job
refuses one from any other source. Those jobs restore no cache and compile nothing: they
record source identity and toolchain/device inventory while their disposable simulator is
still shut down, boot it, allowing its first boot ten minutes,
wait up to eight minutes for the 1-minute load average to fall below 40 per logical
CPU, then run the same products with `test-without-building`. The wait costs almost no
wall-clock time: without it the boot's load spike lengthens the tests instead, and two of
five simulator-core jobs failed ([settle experiment](CI_HISTORY.md#17-november-2026-the-post-boot-settle-wait-is-not-dead-time)).
If the load has not fallen by then, the host must still list its processes within ten seconds twice in a
row. If it misses three checks first, the lane fails without starting a test.
Before that boot, [simslim](https://github.com/MobAI-App/simslim) turns off about 130 background services
in the disposable simulator, such as Weather, Home and Wallet
([why](CI_HISTORY.md#26-december-2026-some-runners-stop-answering-once-the-simulator-boots)). What stays on is
in `.github/simulator-services.json`. If a journey fails only in CI because a service is missing, add it there;
`simslim profiles` lists them. The action pins the release and its SHA-256, so change both together.
A failed build starts no simulator job, and the gate fails. Each command receives a 30-minute
deadline, except test execution in the VoiceOver lane, which receives 45 minutes, and in the UI
lane, which receives 40 minutes for each shard, or 80 for the whole
journey inventory run locally. Job ceilings are 55 minutes for the macOS lane, 45 for Release, 75 for the
build and the core lane, 85 for each UI shard and 90 for VoiceOver, each longer than its phases may take together. GitHub keeps no log or evidence from
a job it ends itself, so the runner also stops a build or test command still running 15 minutes before the
ceiling, and reports it as a failure. Booting and settling keep their own limits, about 20 minutes in all; methods receive 180/360-second allowances, and the Document actions
VoiceOver journey asks for the 360-second maximum. The OpenSSH
fixture surrounds core and UI test execution.

Each lane inventories the XCTest methods in its platform-specific sources and fails
on a missing, extra, repeated, failed or unexpectedly skipped result, or an
xcresult/log count mismatch. Only `SIMULATOR_ALLOWED_SKIPS` in the runner and the
explicit real-server opt-in methods may skip. The UI journeys are divided between three jobs. Each works out the same
division from the source inventory, balanced by `.github/test-durations.json`, and fails on any
result but its own part's. The first shard runs the whole bundle except the other shards' methods,
so a test the inventory missed still runs and fails the lane. A new test needs no entry in the
durations: it counts as an average one until they are recorded again, and a repository check fails
when the shards drift more than 15% apart. The macOS lane runs `swift test` with
the fixture. The VoiceOver lane runs the `RemoteFilesAccessibility` scheme: a fixture
app around the production reader and image views and the
`RemoteFilesAccessibilityUITests` bundle it hosts, generated in the real project so
they share DerivedData and the compilation cache with the app and UI targets. Its
journeys use local fixtures only, so no OpenSSH fixture runs and no method may skip.
The Release lane compiles the app for `generic/platform=iOS` without signing.
No test is ever retried automatically. The one automatic re-run is for [a Mac that was lost](#lost-macs).

## Runner timing budgets

Hosted `xcode-27-arm64` runners have three logical CPUs and 7 GiB of RAM. Their
1-minute load average reaches 400 to 600 in the minutes after a simulator boots and
sits near 100 while tests run. Measured there: WebKit content processes have taken
13 seconds or more to launch, fixture SSH authentication 2.5 seconds, a trivial
remote command 1.5 seconds, and app termination between UI tests over a minute.
On image 20261119.0378 the load has not fallen during the settle wait and averaged 100 to 500
through the tests ([20 November 2026](CI_HISTORY.md#20-november-2026-a-nightly-on-a-slower-runner-image-failed-a-spinner-wait-and-a-first-launch)).
Budget every wait for that:

- Give a test's first WebKit navigation a 60-second cold-start bound; later
  navigations keep their ordinary waits.
- Hosted Find-focus regression tests allow 30 seconds per state transition. A
  covered-focus wait returned after 13.99 seconds with the expected UIKit state
  after its former five-second deadline had already failed; initial editing focus
  took 8.16 seconds. These assert responder ownership, not keyboard latency.
- When an operation must succeed, never give the test a shorter wait than the
  production guard, and make UI waits outlast the app's own guard so the app reports
  the failure. The HTML preview guard is 30 seconds; SVG keeps 15 and Markdown 20.
- Only tests of a deadline itself use short bounds.
- After pressing Home, use `waitForBackground`, which allows 30 seconds: XCTest has still reported
  the app in the foreground five seconds after the Home screen appeared.
- Wait for a loading placeholder by its text, not its spinner. `LoadingPlaceholder` shows the
  spinner only after 1.5 seconds, so a wait for an activity indicator to go can pass before one
  exists.
- A performance test asserts a count of the work done wherever one exists, such as the editor's
  `charactersCompared` or the highlighter's `stretchesCompared`, and times many samples two ways
  (`Timings` in `DocumentEditorTests`): the median of the main thread's time on the CPU, for the work,
  and the fastest sample by the clock, for waits on a lock, I/O or another thread, which CPU time
  leaves out. Never assert one sample, an average or the slowest sample by the clock. The load holds a
  thread off the CPU for whole scheduler slices: the slowest of 40 keystrokes failed at 9.8 ms against
  8 ms with nothing wrong, while a real regression stayed under the limit on a Mac
  ([editor keystroke timing](CI_HISTORY.md#editor-keystroke-timing)). A starved runner slows some
  samples, but a blocking call slows every one, so the fastest still catches it
  ([editor timing by work](CI_HISTORY.md#editor-timing-by-work)). Time different kinds of operation
  separately, so that many fast ones can't hide a slow one.
- When a timeout fails in CI, read `phase-timings.json`, `<lane>-load.log` and the
  method durations in the lane artifact before changing a limit.
- To reproduce slow WebKit locally, pause each new `com.apple.WebKit.WebContent`
  process of a dedicated simulator with `SIGSTOP` for about 13 seconds.
- A `UISwitch` ignores a touch whose start and end the main thread handles together, so a
  journey holds a switch with `pressSwitch` and never taps it. Pausing the app with `SIGSTOP`
  for 150 ms in every 200 reproduces that locally.
- SpringBoard takes ⌘F, ⌘G and ⇧⌘G until UIKit has registered the app's shortcuts, which
  follows one of the first chords after launch. Send another chord first, and open Find with
  `openFindWithShortcut`, which repeats a ⌘F that did nothing.
- A `Wait for … to idle` that takes 60 seconds and logs `App animations complete notification
  not received` means XCTest counted more animations starting than stopping. Every later wait
  in that launch does the same. `XCTestAnimationCount` corrects the count when an animation is freed
  with a stop missing, so a stall now means an animation that is still alive: find it rather than raising a wait.

## Caches and evidence

Each job records its exact clean commit and source manifest, then verifies that
builds leave source and lockfiles unchanged; dirty direct-checkout runs are rejected.
Build caches live outside the evidence folder under one key per toolchain,
architecture, platform, building job, dependency hash and source hash: the simulator build, the
macOS lane and the Release compile. A restore falls back
only to the same job's most recent entry. Until December 2026 it could take any lane's, so every
entry grew by what it had restored; five of up to 4.6 GB then evicted each other from the 10 GB budget. Only pushes to
`main` and the nightly run save new entries, so PR branches build on top of recently
merged state and the repository's cache budget holds a recent entry for every lane. A push
that skips a lane on evidence saves no entry for it, so that lane restores the nightly
run's or an earlier merge's. The nightly run still runs every lane, which refreshes them all.
Xcode's native compilation cache and its CAS are stored inside the cache root, and IDE
indexing is disabled for CI builds.

Phase timings record source preparation, toolchain queries, device inventory, boot
and settle separately with host load averages; `<lane>-load.log` samples the busiest
processes every 15 seconds; `/usr/bin/time -l` records CPU, memory and page faults
per command. Logs, each fixture-backed lane's complete `<lane>-sshd.log`, summaries
and xcresults are uploaded for seven days as `validation-<lane>-<run>-<attempt>`.
An upload that fails is tried once more, and only the second failure fails the job.
Failed method identifiers and assertions are printed in the job log. New commits
cancel superseded runs for the same PR or branch; the nightly run has its own
concurrency group, so a merge neither cancels it nor is cancelled by it.

## Local reproduction

Run a single lane with fresh evidence outside the checkout:

```sh
python3 -B scripts/test-acceptance.py --lane macos-openssh \
  --output /private/tmp/remotefiles-macos-NEW_RUN
python3 -B scripts/test-acceptance.py --lane simulator-core \
  --simulator SIMULATOR_UDID --output /private/tmp/remotefiles-core-NEW_RUN
python3 -B scripts/test-acceptance.py --lane simulator-ui \
  --simulator SIMULATOR_UDID --output /private/tmp/remotefiles-ui-NEW_RUN
```

Other choices are `voiceover` and `release-device-compile`. Repeat `--lane` to run
several, or omit it to run them all. Use `--allow-dirty` only when the
report should identify a working-tree snapshot rather than an exact commit.

## Investigating a failure

`gh run view RUN_ID --log-failed` prints the failing methods; the artifact keeps
the full logs, xcresults and the fixture's server log. Investigate before rerunning,
and rerun only a failure shown to be unrelated, naming the method and the suspected
cause in the PR. A same-commit rerun that passes is not a diagnosis. Treat an app
termination failure or a `simctl bootstatus` timeout as runner infrastructure once
the log shows that pattern. `InvalidTransition { phase: idle … }` beside a hosted
failure is XCTest's report of something the frameworks threw while the test's window
was taken down; the assertion before it is the failure. A UI or VoiceOver failure on
`main` after a merge
belongs to that merge: fix it forward or show it unrelated. Known failures,
by symptom, are in [CI history](CI_HISTORY.md).

## Local VoiceOver fixture state

Use a fresh disposable simulator for a full VoiceOver lane. The small-feature fixtures retain
installation and recent-entry state across app launches. Reusing their app container can start
with an already-installed mock public key or an already-removed seeded recent entry. A fresh
output directory alone does not reset that simulator state. Diagnose these failures before
rerunning the affected methods on a fresh device; retain both the original failure and rerun evidence.

The demo reader and image-viewer speech journeys launch their fixture with VoiceOver
already enabled. Launch alone does not guarantee focus on an asynchronously loaded
image: the image journey uses the same tap, speech verification and double-tap helper
as JSON/SVG navigation. After closing the system share sheet it waits for Close to
disappear before starting the existing backward traversal to Done. The final automatic
focus return to the invoking image is still asserted. Retain the speech and traversal
assertions when diagnosing these setup failures.

`XCUIVoiceOverService` has no wait or notification. `enable()` returns before the
simulator's `vot` process can answer, and `currentSpeech()` reads its last phrase and
fails with `No speech available` within about a second if `vot` has not spoken or is too
busy to reply. So the first read after each enable waits up to 30 seconds and prints
`VO FIRST SPEECH after N s`. Classify a failure by its message:

- `VoiceOverNeverSpoke`: no first speech was returned within 30 seconds. Compare the
  read count and durations and last focus in the error with the screen recording and
  `voiceover-load.log`. A cursor can appear without a speech reply. The load log lists
  only the busiest processes. Treat it as runner infrastructure only with evidence
  that `vot` stalled or was missing.
- `No speech available`, or `Failed to send moveForward command` (the same error code
  from `moveForward()`), after a `VO FIRST SPEECH` line: not this startup race. Investigate
  it as a mid-journey failure.

To reproduce one, pause `vot` with `SIGSTOP`; see
[First VoiceOver speech](CI_HISTORY.md#first-voiceover-speech).

A double tap can return before VoiceOver acts on it: the tap waits for the app to idle, and the
app is idle until VoiceOver activates the control. Speech read at that point still names the
control, and a traversal started from it skips the first element of whatever opened. The row-opening
helper and the Document actions journey therefore wait for speech to leave the control's phrase and
print `VO FOCUS moved from <control> after N s`; see
[20 November 2026](CI_HISTORY.md#20-november-2026-the-menu-journey-read-speech-before-voiceover-opened-the-menu).

Now and then the simulator gives a touch to the app as well as to VoiceOver, and a double tap on a row
or button then opens nothing. The VoiceOver app records such touches. Only when there is a record do the
tests start VoiceOver again and repeat the tap, printing `VO TOUCH REACHED THE APP`. On a menu's button
the touch opens the menu, and VoiceOver's press then chooses its first item, which the menu puts where
the button was. The Document actions journey sees this by speech landing on the Back button, prints
`VO DOUBLE TAP CHOSE REFRESH`, and opens the menu again; see
[22 November 2026](CI_HISTORY.md#22-november-2026-a-double-tap-voiceover-did-not-take-chose-refresh-from-the-document-actions-menu).

Just after a screen's contents are replaced, VoiceOver on a slow simulator can step from the bar
above a document straight to the bar below it, as though the new contents weren't there yet. The
cached-refresh journey reads again when a pass meets nothing of the document, and prints
`VO STEPPED PAST THE DOCUMENT`; see
[22 November 2026](CI_HISTORY.md#22-november-2026-voiceover-stepped-past-a-document-whose-contents-had-just-been-replaced).

If speech instead reads the standalone refusal and the rendered document is gone, the
cached copy was replaced. Check the hierarchy and recording before investigating traversal.
See [18 December 2026](CI_HISTORY.md#18-december-2026-three-different-voiceover-failures).

The lane's first launch is cold and, made just after VoiceOver starts, has taken 18 to 73 seconds
and once timed out. `setUpWithError` therefore launches the lightest fixture once per runner
process with VoiceOver off and prints `VO WARM LAUNCH took N s`.

Speech can lag focus, so do not use it to decide where VoiceOver went. The JSON, slow-load,
SVG, demo Markdown and focused row-opening journeys print the elements VoiceOver focused,
from `UIAccessibility.elementFocusedNotification`. The Markdown and image-file row checks
record the initial cursor and assert the completed, settled hand-off before traversal; a stale
row or persistent bottom control fails as `VoiceOverReaderLanding`. The focused Markdown check also runs on an iPad workspace.
Compare `VO READER TITLE` in teardown (the fixture app's record of the reader's decision to post or skip the title
request) with the timestamps in the focus log. A post does not prove focus reached the title.
JSON/SVG and the slow-load fixture use that recorder for the opening helper too: speech can
still name the old row after the title has actually received focus. Their preview speech
assertions remain unchanged.
Every VoiceOver method starts with VoiceOver off and stages rows in touch mode: `setUp`
turns it off if the simulator had it on, and XCTest teardown restores that original state.
A method killed for exceeding its allowance skips its teardown and leaves VoiceOver on, so
`setUp` must not trust the state it finds; see
[17 November 2026](CI_HISTORY.md#17-november-2026-a-killed-voiceover-journey-left-voiceover-on-for-the-key-journey).
See [Fast-load focus](CI_HISTORY.md#fast-load-focus), [SVG placeholder focus](CI_HISTORY.md#svg-placeholder-focus)
and [Folder-row reader landing](CI_HISTORY.md#7-november-2026-folder-row-reader-landing).

The scheme also runs from Xcode, or [one journey at a time](AUTOMATED_ACCEPTANCE.md#one-voiceover-journey)
from the command line.

## Release builds

TestFlight builds run in Xcode Cloud only from a `testflight/*` tag, as
[Release to TestFlight](TESTFLIGHT.md) describes. They add no job to this workflow, use no
GitHub secrets and consume no Mac runner time. `ci_scripts/` is in the repository-only tier
because no Mac lane executes it; Repository checks run its regressions in
`scripts/test_testflight_release.py`.
