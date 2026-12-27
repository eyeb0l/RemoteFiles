# CI history

[CI policy and timing](CI.md) · [Automated acceptance](AUTOMATED_ACCEPTANCE.md)

Dated investigations of CI failures and the timing baselines they produced, moved
here from the policy page on 3 November 2026. Each section describes the workflow
as it was at the time it was written; the current selection rules, timing budgets
and cache behaviour are in [CI policy and timing](CI.md). In particular, the UI,
VoiceOver and Release lanes no longer run on every escalated PR, build caches are
saved only from `main`, CI no longer shards the UI journeys, and the VoiceOver lane
no longer builds a disposable project copy.

## 26 December 2026: some runners stop answering once the simulator boots

On 25 and 26 December, 16 of 37 simulator jobs reached their time limit or lost contact with GitHub, on
several pull requests and on unchanged `main`. Good and bad jobs used the same runner image.

**What the evidence shows.** The build ran normally on the bad runners, and the load rose when the simulator
booted, as it always does. There it never fell. The load sampler runs `ps` every 15 seconds with a
10-second limit, and on most bad runners `ps` never answered. The retained artifacts from 20 to 26 December
hold 54 lanes that settled and then started their tests:

| `ps` at the start of the tests | Lanes | Lanes in which any test finished |
|---|---|---|
| No answer at the first four samples or more | 7 | 0 |
| An answer within the first four | 47 | 43 |

No lane whose tests ran went without an answer for more than one sample at the start. The other four lanes
in which nothing finished answered at first. Load does not separate them as well: lanes completed their tests
after settling at 318, 323 and 461, and in November one did at 608.

**What a stuck runner is doing.** Run [52010764255](https://github.com/eyeb0l/RemoteFiles/actions/runs/52010764255),
from the unmerged branch `experiment/stuck-runner`, recorded one with a load of about 710. All CPU time went to
the kernel, `/usr/bin/true` took 17 seconds and `ps` a minute. About 840 processes were running, and those
waiting for a CPU were mostly the simulator's own services: Weather, Home, Wallet, Reminders, Siri suggestions.
Restarting the simulator there did not help enough to keep: its shutdown timed out after three minutes and the
load then stayed near 430.

**Change.** `simslim` 0.19.0 turns off the services the tests don't use, by writing them to the new simulator's
launchd overrides before its first boot. Search, photos, speech and the accessibility assets stay on. On one
Mac it took an iPhone 18 Pro simulator from 230 processes and 2.19 GB to 129 and 1.05 GB.

Two runs used it, with the usual methods skipped. Run [52019925822](https://github.com/eyeb0l/RemoteFiles/actions/runs/52019925822)
passed every lane. In run [52027514775](https://github.com/eyeb0l/RemoteFiles/actions/runs/52027514775) the
simulator-ui runner lost contact with GitHub after 57 minutes and left no log, so nobody can say whether it was
overloaded. That lane passed when run again, and every other lane passed the first time. Against the 13 core and
12 UI jobs that passed on 26 December without it:

| | Stock | Slimmed |
|---|---|---|
| Settle wait | 300 s to the 480 s limit | 91–166 s |
| Mean load during simulator-core | 51–140 | 26 and 31 |
| Mean load during simulator-ui | 27–101 | 11 and 12 |
| simulator-core job | 33–42 min, median 38 | 22 and 23 min |
| simulator-ui job | 59–88 min, median 82 | 63 and 66 min |

One stock UI job was quicker than both slimmed ones, at 59 minutes; the next quickest took 79.

**When a runner still sticks.** If the load has not fallen by the end of the settle wait, the runner now makes
the `ps` check itself, and three misses before two answers in a row fail the lane at once, with that reason. The
first version accepted a single answer, and a stuck runner gave one. Replayed on the 54 lanes, the rule stops
the seven and none in which a test finished.

**Not known.** Why the kernel takes all the CPU time on some runners and not others, and whether slimming
prevents it or only makes it rarer. A runner that loses contact still leaves nothing behind.

## 18 December 2026: Gate guard had not run since 2 December

Every **Gate guard** run from 2 December 23:05 UTC to 17 December, 72 of them, ended as a
startup failure. The last to pass was at 16:54 UTC that day, and neither the workflow nor
`scripts/gate_guard.py` had changed since 14 November. The run page's one annotation gives the
cause:

> GitHub restricts `pull_request_target` on public repositories by default. To allow the event
> trigger, configure an Actions policy.

The repository had no Actions policy. A blocked run has no job, so the pull request showed no
**Gate unchanged** check, failed or otherwise, and GitHub did not report it as unstable. Of the 30
pull requests merged in that time, two changed gate files without the guard saying so: #188
(`.github/workflows/ci.yml`, `scripts/ci_scope.py`, `scripts/test-acceptance.py`) and #213
(`.github/workflows/ci.yml`, `scripts/test-acceptance.py`).

**Change.** A repository policy, **Allow Gate guard on pull_request_target** (id 35488), created
on 18 December: active, for `.github/workflows/gate-guard.yml` alone, with one
`restrict_action_events` rule whose only allowed event is `pull_request_target`. No workflow file
changed. [Gate guard](CI.md#gate-guard) records the dependency.

**Limits.** A blocked run cannot be re-run ("This workflow run cannot be retried"), and the event
fires only for a pull request, so the first evidence that the policy lifts the block is the
**Gate unchanged** check on the pull request that adds this entry. Nothing yet tells anyone if the
check stops appearing again: it is not required, and `CI gate` does not look for it.

## 18 December 2026: a ⌘F in full screen taken by SpringBoard

`FileManagementUITests/testControlCommandFTogglesFullScreenInTheReaderAndTheEditor` failed at
`⌘F opens Find in full screen` on 9 December (run 48237583507, attempt 1) and 17 December (run
49985782251, attempt 1), and passed when each job was run again. In the second, the lane log has
the app answering every step within half a second: ⌘R at 18.8 s, ⌃⌘F at 19.5 s and full screen
by 21.4 s, ⌘F synthesised at 22.6 s, then ten seconds of polling in which Find never appeared and
the reader stayed in full screen. The chord was lost, not slow. It was the third after launch, and
[A ⌘F taken by SpringBoard](#a-f-taken-by-springboard) found that UIKit registers the app's
shortcuts after one of the first few chords, not always the first, with SpringBoard taking ⌘F until
then. The test sent ⌘R first, as [CI policy](CI.md) asks, but pressed ⌘F once.

**Change.** `openFindWithShortcut`, which repeats a ⌘F that did nothing and logs `UI SHORTCUT`
for each one lost, is now a method of `XCUIApplication`, and this test opens Find with it. With
Find open ⌘F only focuses its field, in full screen as elsewhere, so a repeat cannot undo a chord
that worked.

**Local checks.** On a new iPhone 18 Pro simulator, iOS 27.0 (24A434), the changed test and
`testReaderShortcutsDriveAnOfflineCopy` each passed 4 of 4 and lost no ⌘F. With the test changed
for the purpose to enter full screen from Document actions, so that ⌘F was the first chord after
launch, the first ⌘F was lost and its repeat opened Find in full screen in 4 of 4 runs.

**Limits.** The hosted artefacts hold no `backboardd` log, so SpringBoard taking the third chord
on the runner is inferred from the earlier diagnosis and from the app being idle; a `UI SHORTCUT`
line in a later lane log would confirm it. Six retained lane logs have none from the offline
journey. The same test failed once at `and goes back in` (run 49870796317,
attempt 2, 16 December): a ⌃⌘F sent 2.5 seconds after the one that left full screen in the editor
did nothing for five seconds, again with the app answering promptly. SpringBoard has no ⌃⌘F, so
that is a different loss, seen once and not explained.

## 18 December 2026: the PDF page indicator was asserted between PDFKit's two answers

`PDFReadingPositionTests/testSavedPageRestoresAfterLayoutAndLaterScrollIsPersisted` failed three
times on hosted `simulator-core` with `("4") is not equal to ("3") - The page indicator follows
the restored page`: 13 December (run 49134324071), 16 December (run 49756501790, attempt 2) and
17 December (run 49940874809, attempt 1), at 1-minute loads peaking between 221 and 406. Its
other assertions, on the restored anchor, passed each time.

**Cause.** The indicator reports `PDFView.currentPage`, and after a restoration to halfway down
page 4 PDFKit gives two answers. `go(to:)` makes the destination's page current at once. PDFKit
then changes it to page 5 by itself, with no scroll: on a 402 by 778 point view that position
shows the lower half of page 4 above the whole of page 5. A probe on an iPhone 18 Pro simulator,
iOS 27.0 (24A434), read index 3 when restoration finished and index 4 at the next sample, 200 ms
later, and at every one after it; the indicator followed both times and the reading anchor stayed
at page 4, fraction 0.50. The assertion ran straight after restoration and so usually saw the
first answer. A runner slow enough to let PDFKit's change in first saw the second.

**Change.** The test holds the indicator to `currentPage`, whichever answer that is, and to
being index 3 or 4 rather than the first layout's page 1. Nothing in the reader changed.
`PDFReadingPositionTests` then passed 25 of 25 on that simulator.

**Limits.** The indicator settling on the page below the one a reader was returned to is PDFKit's
choice of current page, and was left alone. Showing the page at the top edge, as the saved anchor
does, would be a change to the reader.

## 18 December 2026: three different VoiceOver failures

**The cached copy actually disappeared.** In [16 December's nightly](https://github.com/eyeb0l/RemoteFiles/actions/runs/49810092749)
at `660e538` and [attempts 2](https://github.com/eyeb0l/RemoteFiles/actions/runs/49940874809/attempts/2)
and [3](https://github.com/eyeb0l/RemoteFiles/actions/runs/49940874809/attempts/3) of #213 at merge
`dd04aef`, the recording and hierarchy show the cached report and Updating, then the full
Too Large to Preview screen. All three passes read the refusal and its 2 MiB explanation.
The wait for a label containing "Too Large to Preview" matched either screen. Unlike the
[November skip](#22-november-2026-voiceover-stepped-past-a-document-whose-contents-had-just-been-replaced),
there was no banner or document left to read.

`c709c4d` (#205) extended the log-tail refusal to every too-large read, replacing even an
existing Markdown preview. The demo service always throws that error for Too large.md.
`fe82314` (#213) already fixed this by retaining cached text except when offering a log tail,
with coverage in ReaderCancellationTests. The journey now reports a spoken standalone
refusal with a missing document immediately. It still requires both parts of the banner in
one utterance and keeps the November handling for a traversal that skips the document.

On an erased iPhone 18 Pro (iOS 27.0, 24A434), temporarily returning `.tooLarge` for
every too-large read reproduced the CI sequence from the title through Save Original,
Document actions, the standalone refusal and its explanation. The new check failed on
pass one. The first attempt at this probe failed earlier, as described below. For the
second, the simulator was booted separately and the runner's settling function sampled
load for 180 s before testing. Load fell to 155.8, still above the probe's target of 50.
This comparison does not establish a load threshold for VoiceOver.

**The demo report opened on its first heading.** In attempt 3, after the Weekly review.md
double tap, the focus recorder saw Back at 03:48:57.450 UTC, then the header "A little closer
to home" 242 ms later. The recording shows the cursor staying on that heading through the
settling interval, before any traversal. There was no title event. Attempt 2 reached the
title 766 ms after the placeholder. This is a missed [title hand-off](READER.md), not a
stale speech read. The recording cannot say whether the app posted the title request.
The fixture now logs that decision separately from focus events. On another failure,
compare its time with the actual events before changing the one-shot post. Accepting the
first content heading would conceal the missing title and leave Document actions behind
the cursor. No landing assertion or focus behaviour changed.

**No first speech.** [5 December](https://github.com/eyeb0l/RemoteFiles/actions/runs/47512343117)
failed both journeys in the first speech read, before either later failure was possible.
The other ten passed. The job log reports a one-minute load averaging 311.7 and peaking
at 563.7, with `vot` among the busiest processes. That is consistent with runner starvation,
but the run had no remaining artefacts on 18 December. Without the per-sample load log
and recordings we cannot establish a stall during either 30-second window. The cached refusal and the missed title above both had speech and are separate.

On [17 December, attempt 2](https://github.com/eyeb0l/RemoteFiles/actions/runs/50013041060/attempts/2)
the same two methods and the slow JSON journey got no first speech. The recordings show
the intact cached report with its banner, and Home, neither with a visible cursor. The
demo focus log is empty. The slow fixture **does** show a cursor on its title before
teardown. No row was activated. `vot` used 100% at 11:33:56 UTC and 24% at 11:39:29.
Its absence from the busiest eight between those samples does not establish that it exited.
Document actions got "VoiceOver on" after 14 s. The next two successful starts took 8.6 and
17.8 s. [Attempt 3](https://github.com/eyeb0l/RemoteFiles/actions/runs/50013041060/attempts/3)
got all six first phrases within 0.1 s. Both attempts exhausted the 480 s settling budget.
The failed lane peaked at 650.9, but load alone does not distinguish a stuck service from
a late or missing speech reply.

A fresh local iPhone 18 Pro on iOS 27.0 (24A434) also failed with VoiceOverNeverSpoke
while testing the old refusal. The recording shows no cursor even before the refusal.
testmanagerd logged "no settled VoiceOver speech within 5.0s" before launch. A one-second
sample near teardown found the main thread of `vot` in a dispatch group wait throughout.
It does not show where it was during the whole read window or prove a common underlying
stall in CI. The error now includes the read count, elapsed and longest read times and
last recorded focus where available. The startup bound is unchanged.

**Local checks.** The original cached and demo journeys both passed on `917c4fa`.
After restoring #213's logic and erasing the simulator again, the three affected methods
passed with the diagnostics. The first pass spoke the combined banner, Retry, Dismiss
and the cached heading. The demo title received focus 1.086 s after the recorded post.
All three first reads succeeded immediately. This verifies the passing path and the
separation of requests from focus events. It does not reproduce the missed title or
establish that the intermittent startup failure is fixed.

## 23 November 2026: a lane that stopped with an I/O error, and four reader tests on a loaded Mac

Two local lanes for the uploads work failed one after the other on a MacBook Air (M3), an iPhone 18
Pro simulator on iOS 27.2, the lanes' output and the simulator runtime on an external SSD over USB.
The same tree (source manifest `d4b8335c…65b36e`) passed both an hour later.

**`voiceover`.** Seven journeys passed. The eighth, `testLongJSONAndSVGHaveReadOnlyVoiceOverPreviews`,
got as far as ending the app the seventh had left and launching it again, at 19:41:19, and printed
nothing more. Eight minutes later the runner stopped with `[Errno 5] Input/output error` in
`BLOCKER.txt`. The runner's own output, a file on the same SSD, ends where the lane's tests began
and has neither the lane's result nor the runner's "Acceptance blocked" line, which suggests that
writes to that file had been failing. The SSD read and wrote 512 MB without error afterwards; the system log has nothing
about the disk for those minutes, and the Mac did not sleep. The lane's warm launch had taken 40.1
seconds, against 12.6 and 13.9 in the passing runs either side.

**`simulator-core`**, started as that ended: 903 passed and four of `OverflowViewportTests` failed,
three with "Timed out waiting for settled overflow viewport state" and
`testLargeInitialMountDefersRegionsWithoutLosingFullProseCopyOrSelectAll` with `144` not less than
`144`. The runner recorded load averages of 22.6, 90.1 and 83.1 as the lane began; in the run of 16:19
that passed they were 2.0, 19.8 and 38.6. Other work was building RemoteFiles on the Mac in the half
hour before: five build folders under `~/Library/Developer/Xcode/DerivedData`, none of them these
lanes', were written to between 19:05 and 19:18. Reader drawing tests had timed out in the same way on
22 November with lanes run side by side.

**Whose it is.** Since the lanes last passed, the tree differed in how a window's scene phases reach
its model (`RemoteFilesRootView.swift`), in tests of that, and in opt-in device journeys the lanes
skip. The VoiceOver journey's last line is its attempt to launch the app, with nothing to say whether the
launch completed, and the four reader tests are in reader code that has not changed. The load and
the other builds are what was going on around the failures, not a cause shown. That does not prove the change innocent; the rerun is what there is.
With nothing else running (load 1.9 at the start), `voiceover` passed 12 of 12 and `simulator-core`
907 with the four allowed skips, on the same manifest, and `simulator-ui` after them, 37 with the 19
opt-in device journeys skipped.

**Not found.** What made the runner stop, or the reader tests fail. If it recurs, look at the SSD
first: the runner's output file stopping short is the sign.

**Three more that night.** After two small changes (the line the Downloads sheet ends with, and
then a test), the lanes were run again and failed three more times, each on its own, before all
three passed on one tree (source manifest `2e1c8130…d4b9e2`: `voiceover` 12, `simulator-core` 907
with the four allowed skips, `simulator-ui` 37 with 19 skipped). One more small change followed,
to what a download received under lock tells iOS, and the three passed again at the first
attempt (source manifest `2eac6a52…997aef`, `simulator-core` 908).

- `simulator-core`, 22:18: `OfflineReaderLifecycleTests.testLinkedReadersReleaseCoveredLeasesAndReverifyOnBackAndForeground`
  failed with "Offline reader lifecycle did not settle" after 43.9 seconds, against 12.8 in the run
  that passed. The lane's log has "WebContent process took 26.717261 seconds to launch" beside it.
  The load averages when the lane ended were 45, 214 and 198; another project's simulator was booted
  and three of its build folders were written at 22:37 and 22:38. The lane's own commands had until
  then begun with `xcrun simctl shutdown all`, which shuts down other work's simulators too; they
  now name this work's simulator. The test is in reader code that had not changed.
- `simulator-core`, 22:41: `DownloadManagerTests.testOriginalBytesPersistAndCanBeRemoved` failed,
  the limit handed to the transport being `13566779392` and not `DownloadManager.maximumFileBytes`.
  That one is this work's doing. A download's limit is lowered to what the device has free, less
  1 GiB, and the uploads work raised the limit from 4 GiB to 16: the test had needed 5 GiB free on
  the machine running it and now needed 17, and the Mac had about 13.6 at that moment. The test now
  sets the free space it assumes, as the two tests beside it that deal in gigabytes already did.
  No other test was found to depend on the machine's free space.
- `voiceover`, 23:37: `testDocumentActionsVoiceOverJourney` failed with "VoiceOver focus stayed on
  Document actions Button after opening Document actions". A frame of the recording seven seconds
  after the double tap shows the document with no menu open. That is not either of the ways this
  journey has failed before (the entries below); whether the double tap reached VoiceOver, the app
  or neither was not found. The
  only difference from the tree whose lane had passed it two hours earlier was the test of the
  download queue just described. It passed in the run after, and was not seen again in that one
  run; how often the simulator does this is not known, and the journey has no answer for it.

**The macOS suite, the same evening.** One run of `scripts/test-openssh.sh swift test`, made while
simulator tests and a device build were also running and the load average was about 139, failed
`SFTPIntegrationTests.testSubfolderSearchRecoversListingsInterruptedByAPeersDeadline` (a peer
reported `timedOut` where the test expects `connectionEnded`, and the counts that follow from it)
and passed the other 657 that ran. The method passed alone straight after, in 10 seconds against
22.7 in the failing run, and the suite passed by itself later, 659 tests with one skipped. The cause
was not looked for beyond that.

## 22 November 2026: VoiceOver stepped past a document whose contents had just been replaced

A local run of the `voiceover` lane for the uploads work, on a MacBook Air (M3) with an iPhone 18 Pro
simulator on iOS 27.2, failed `VoiceOverChecks.testCachedRefreshingAndFailureSpeech`, the lane's first
method, and passed the other eleven. The journey waits for the banner that replaces "Updating…" when a
refresh fails, steps VoiceOver back to the top, and reads forward for the banner. The banner was on
screen, with its Retry and Dismiss buttons and the document beneath it, and VoiceOver stepped from the
bar above them straight to the bar below:

```
VO REFRESH FAILED CURRENT: Too large.md Heading
VO REFRESH FAILED 0: Save Original to Files Button
VO REFRESH FAILED 1: Document actions Button
VO REFRESH FAILED 2: Find in Document Button
```

where a passing run reads `Previously loaded copy · Too Large to Preview. The limit is 2.1 MB.`,
`Retry Button`, `Dismiss Button`, `Cached local report Heading` and `Previously loaded report text.`
between the last two. Seconds earlier in the same run, before the banner, the same traversal had read
the document ("Updating…", the heading, the text). The same thing had happened once that morning, on
a tree from before most of that day's changes.

**Whose it is.** The reader's refresh and its banner are not touched by the uploads change, which
alters one menu action in that file. Run alternately, six times each, the working tree and `main`
(`3ccc272`) both passed every time. Counting every run of the day, the working tree failed it twice in
about 36 and `main` not once in 11, which does not tell them apart: in both failures the lane's warm
launch had taken about 21 seconds, and in every passing run for which it was printed, 6 to 15. Both
were the first run on a simulator that had just been erased or just been given a new build.

**Not reproduced.** Three runs on a simulator erased and left to settle for four minutes, and four
with every core of the Mac kept busy, did not step past the document once. (The last of the busy
runs, at a load average over 400, failed differently: VoiceOver said nothing in its first 30
seconds.) Nor did two runs with the simulator's `VoiceOverTouch` process held stopped for 160 ms
of every 200, or three with the app itself held stopped as much, which brought the warm launch to
between 17 and 24 seconds, the range of the two failures. So neither a slow app nor a slow
VoiceOver is enough on its own. Nor did eight runs made straight after a cold boot, four of them
on a simulator just erased and settled, which is how the lane meets this journey. In all, the
skip was seen twice in about 57 runs and never when looked for.

**Seen to work.** The changed journey was then run sixty times on the same simulator, with a cold
boot before every sixth. In the twenty-sixth, with a warm launch of 8.3 seconds, VoiceOver stepped
past the document exactly as before; the journey printed `VO STEPPED PAST THE DOCUMENT 1`, stepped
back, and its second pass read the banner, Retry, Dismiss, the heading and the text. All sixty
passed. So the supposition holds for the one skip seen since, and a slow launch is not what brings
the skip about.

**Change, on a supposition.** The supposition is that VoiceOver was still going by what had been on
screen and would have read the banner a moment later. A pass that meets nothing of the document,
neither the banner nor the cached copy's heading, is therefore made again, three passes in all, three
seconds apart, printing `VO STEPPED PAST THE DOCUMENT`; the banner must be read in the last. When
the change was made nothing had shown the supposition right: neither failing run made a second pass,
and no run had stepped past the document since. A log with that line followed by the banner would show it; one with the line three
times would show it wrong.
The second pass itself was run once, by discarding what the first had read: the journey printed the
line, stepped back, read the banner on its second pass and passed. That shows the passes work, not
that the supposition is right. The lane then passed, twelve of twelve, with a warm launch of 19.3
seconds and this journey reading the banner on its first pass, so a slow start alone does not bring
the skip about.

## 22 November 2026: a double tap VoiceOver did not take chose Refresh from the Document actions menu

Local runs of the `voiceover` lane for the uploads work, on a MacBook Air (M3) with an iPhone 18 Pro
simulator on iOS 27.2, failed `VoiceOverChecks.testDocumentActionsVoiceOverJourney` twice in five. Both
times the double tap on **Document actions** was followed, a second later, by speech from the Back
button and not from the menu's first item:

```
VO FOCUS moved from Document actions after 1.0 s: Projects Back button
VO ACTIONS 0: Weekly review.md Heading
```

where a passing run logs `VO FOCUS moved from Document actions after 0.0 s: Refresh Button`. The
traversal then reads the document, finds no **Refresh**, and fails as `VoiceOverTargetNotReached`. The
wait added on 20 November does its job here: speech did leave the button. The menu was not open.

That work adds an item to this menu, so `main` was tried on its own. The lane's first three journeys
were run in turn on `3ccc272` (`main`) and on the working tree, on one simulator, six times each. One
of `main`'s runs did not start. Of its other five, one failed this journey with exactly the lines
above; the working tree's six passed it. So the failure is not the new menu item's.

**Cause.** The failing run's screen recording shows the button's press highlight and then
**Updating…** under the title, with the document blank for a frame: Refresh ran. The menu opens over
its own button, and its first item, Refresh, is where the button was. For that moment the simulator was
handing touches to the app and not to VoiceOver, so the double tap was two plain taps: the first opened
the menu and the second chose the item under it. The menu closed, the document loaded again, and focus
went back to the start of the screen. That touches were bypassing VoiceOver is shown by a later run:
straight after a stray Refresh, one plain tap on the button opened the menu, where VoiceOver would only
have moved to the button. A person using VoiceOver cannot do this; their touches go to VoiceOver. Why
the simulator lets touches through now and then was not found: it happened in 4 of 24 repeats of the
journey, then 1 of 24 and 1 of 36. It has not been seen in CI, whose history has this journey failing
only as described in the two entries below.

**Fix.** The journey reads where speech went after the double tap. If that is the Back button, and not
an item of the menu, it prints `VO DOUBLE TAP CHOSE REFRESH`, waits for the document to be back and
touches the button: if VoiceOver takes the touch, focus is on the button and it is double tapped; if
the touch still goes to the app, the menu is open. Either way the journey goes on to read the menu.
The 36 repeats passed, one of them by this path. Two earlier attempts did not work and are recorded so
they are not tried again: tapping the title, on the idea that VoiceOver takes a double tap anywhere as
activating the control it is on, opened nothing in any of sixteen runs; and stepping forward from the
Back button to find the button again went into the document's text, because the toolbar's buttons do
not follow the title in that order once the document has reloaded.

Two other things from the same runs:

- A full lane needs a simulator no VoiceOver run has used, as [the policy page](CI.md) says. A second
  run on one simulator failed `testPublicKeyConfirmationVoiceOverAccountKeyCancelAndResult` on "This
  public key is already listed" and
  `testRecentRemovalVoiceOverActionDiscoveryAndSwipeControlKeepHomeAccessible` on a recent the first
  run had removed.
- Straight after `simctl erase`, the first journey failed twice as VoiceOver's first speech did not
  come (`VoiceOverNeverSpoke`, and once an empty first phrase). Booting the erased simulator and
  leaving it four minutes before the lane avoided it in the runs that followed.

## 20 November 2026: a nightly on a slower runner image failed a spinner wait and a first launch

The nightly run [44718262394](https://github.com/eyeb0l/RemoteFiles/actions/runs/44718262394) on
`main` at `59bbc56` failed **Acceptance / simulator-ui** and **Acceptance / voiceover** in one
method each. Neither is the speech race fixed earlier the same day (the entry below), and that fix
held: the Document actions journey logged `VO FOCUS moved from Document actions after 0.1 s:
Refresh Button` and passed.

### The runners

Both lanes ran on runner image `xcode-27-arm64` 20261119.0378, published on 19 November, which adds
Xcode 27.3 beta and its simulator SDKs. Jobs have landed on it and on its predecessor, 20261104.0337,
in turn since. The job logs of 13 runs from 18 to 20 November give 24 simulator lanes:

| | 20261104.0337 | 20261119.0378 |
|---|---|---|
| Lanes | 18 | 6 |
| Settle wait ran its full 480 seconds | 6 | 6 |
| Mean 1-minute load during tests | 46–214 (11 lanes that logged it) | 102–499 |
| VoiceOver test command in the retained artifacts (1,800-second deadline) | 1,093–1,245 s (4 lanes) | 1,294–1,736 s (3 lanes) |
| Lanes that failed | 1 | 3 |

On the older image the load fell through the settle wait, for example from 587 to 108 in 360
seconds. On the newer one it did not fall: the samples of this run's VoiceOver lane ran from 582 to
499 over the full wait, and those of PR #171's run rose from 665 to 817. The load then took 12 to
20 minutes of the test phase to reach 150 to 200. The busiest processes by CPU are the same on both
images, so what holds the load up was not identified. The three failures on the newer image are
the speech race below and the two here. The one on the older image is the
[19 November](#19-november-2026-an-open-menu-holds-xctests-idle-wait-twice) stall.

### UI lane: a wait for the spinner to go passed before the spinner appeared

`RemoteFilesUITests.testLongJSONAndSVGRenderedSourcePreview` failed after 46 seconds at its assertion
that the SVG image is hittable. The wait before it, 20 seconds for the first activity indicator to
stop existing, began at 40.51 seconds and returned after its first check, at 41.59. The hierarchy
captured 0.6 seconds later holds the indicator, `Preparing image…` and a web view whose content
process had no accessibility server yet. Nothing timed out: the page was still loading.

**Cause.** `LoadingPlaceholder` adds its spinner 1.5 seconds after it appears, so a quick load never
flashes one, and has done since #80 on 5 November. Its text is there from the start. `SVGContentView`
replaces one placeholder with another when the web view is created, which restarts that delay, so
for 1.5 seconds the image element exists and no indicator does. A check inside that window passes
the wait. Usually the check comes later, or the page has loaded by then.

**Reproduction.** On an iPhone 18 Pro simulator with iOS 27.0 (24A434) the test at `59bbc56` passed
unaided: its first check found the spinner and the second found it gone. Pausing WebKit's content
processes outright blocks the accessibility snapshot and fails the hittability check with a
different message. With the content processes paused for 180 ms in every 200 and, in a build used
only for this, SVG preparation delayed by 1.2 seconds as the runner delayed it, the test failed with
the hosted signature: the wait returned after one check, XCTest logged the same
`kAXErrorServerNotFound` for the content process, and line 769 failed.

**Fix.** The test waits for the placeholder's text to go, as the VoiceOver SVG journey already does.
Under the same conditions it passed 2 of 2 runs, waiting 13.2 and 9.2 seconds. No other test waits
on an activity indicator.

### VoiceOver lane: the first launch timed out

`VoiceOverChecks.testCachedRefreshingAndFailureSpeech`, the lane's first method, failed with
`Timed out while launching application via Xcode`. It asked for the launch 13.4 seconds in and was
in teardown at 101.5. The method then ran to 301.9 seconds, the runner was restarted for exceeding
the allowance, and the other 11 methods passed.

The lane's first launch is its slowest. From the launch to `Setting up automation session`, in
seconds:

| Run | Image | First launch | Second | Later |
|---|---|---|---|---|
| 44286118535 | 20261104.0337 | 34 | 4 | 0–3 |
| 44507525028 | 20261104.0337 | 24 | 3 | 1–4 |
| 44555357142 | 20261104.0337 | 32 | 3 | 0–6 |
| 44571430047 | 20261104.0337 | 18 | 5 | 1–5 |
| 44600565533 | 20261119.0378 | 73 | 38 | 2–12 |
| 44654727936 | 20261119.0378 | 50 | 12 | 2–11 |
| 44718262394 | 20261119.0378 | timed out | 8 | 2–10 |

That method switches VoiceOver on and then launches. The UI lane, which never runs VoiceOver, took
8 and 15 seconds over its first launch in runs 44600565533 and 44718262394, the second of them on
the newer image with a higher load than the VoiceOver lane had.

**Fix.** The class launches the lightest fixture once, with VoiceOver off, before the first journey
of each runner process, and prints `VO WARM LAUNCH took N s`. The cold launch then no longer shares
its time with VoiceOver starting. This rests on the comparison above and was not reproduced: locally
the warm launch took 8.6 and 10.7 seconds, and the first method and the Document actions journey
each passed once with it.

### The PR's own run: a third wait, for the app to reach the background

Run [44778788601](https://github.com/eyeb0l/RemoteFiles/actions/runs/44778788601) of PR #172 put
its two lanes on different images.

**Acceptance / voiceover** ran on 20261104.0337, settled, and passed all 12 methods in 989 seconds.
The warm launch took 22.8 seconds, 5.9 of them from the launch to `Setting up automation session`,
and the first launch with VoiceOver on then took 11, where it had taken 18 to 34 on that image. So
the comparison holds there, in one run; the newer image has not been measured.

**Acceptance / simulator-ui** ran on 20261119.0378, did not settle (770 falling to 376 and back to
608), and averaged a load of 316. The fixed SVG test passed, waiting 11.5 seconds for the
placeholder's text to go. One other method failed:
`testOfflineFolderSnapshotBrowsesSubfoldersAfterDisconnectBackgroundAndRelaunch`, at
`Expected a live background app, got XCUIApplicationState(rawValue: 4)`. `waitForBackground` allowed
five seconds after the Home press for XCTest to report the app in the background. The method's
screen recording shows the Home screen within about a second of the press, so the press was not
lost: the state XCTest reports lagged the screen. The same wait took 0.7 to 1.8 seconds in the eight
other uses across this run and two earlier ones.

**Fix.** `waitForBackground` looks for either background state each second for up to 30 seconds and
prints `BACKGROUND state N after N s`. This was not reproduced, and if the report never arrives a
longer wait will fail the same way with that line showing 30 seconds.

### Not fixed: the open-menu stall, and the lane's budgets

In the same run `testDocumentActionsVoiceOverJourney` stalled as on
[19 November](#19-november-2026-an-open-menu-holds-xctests-idle-wait-twice), waiting 60 seconds
after the **Document actions** tap and 60 before the **Refresh** tap, and passed in 239.6 seconds
of its 240. Double-tapping through SpringBoard's coordinates, to keep XCTest from waiting on the
app, was tried and does not work: VoiceOver did not act on the taps, speech stayed on the button
for 30 seconds, and XCTest still waited for the app to idle while checking for interrupting
elements.

The stall costs at most 120 seconds, and without it the journey took about 120 on this run, so
240 seconds leaves nothing on the newer image. The VoiceOver test command took 1,736 of its 1,800
seconds, about 200 of them after the failed launch, and the job 53 of its 60 minutes. The method
maximum, the command deadline and the settle wait all belong to the runner, which this change
leaves alone.

**Budgets raised.** A following change raises the method maximum from 240 to 360 seconds, which the
Document actions journey now asks for, VoiceOver test execution from 30 to 45 minutes and the
VoiceOver job from 60 to 90. Unstalled, the journey has taken 79 to 120 seconds on hosted runners,
so 360 leaves it twice that beside both waits. Nothing runs longer unless it would otherwise have
been stopped. The settle wait is unchanged: on the newer image the load did not fall however long
the wait ran, and no longer bound was measured. CI already selects Xcode 27.0 and boots iOS 27.0,
and both images carry the same simulator runtimes, so there is no newer toolchain to opt out of;
hosted runners cannot be held on an older image.

## 20 November 2026: the menu journey read speech before VoiceOver opened the menu

The `main` run [44600565533](https://github.com/eyeb0l/RemoteFiles/actions/runs/44600565533) for
PR #169 failed **Acceptance / voiceover** in the journey that PR added:
`VoiceOverChecks.testDocumentActionsVoiceOverJourney` failed its new assertion that the menu speaks
**Refresh** as a button, after 122 seconds. The other 11 methods passed. This is not the
[19 November](#19-november-2026-an-open-menu-holds-xctests-idle-wait-twice) stall: the double tap
on **Document actions** returned within 3 seconds and no wait ran long.

The traversal began on `Document actions Button` and its first step read `Download Button`, so
**Refresh** was never read. The app's focus log shows VoiceOver focused **Refresh** at 20:36:19.175
and **Download** at 20:36:19.458. In the four other retained runs, two of them under the old
journey, the traversal began on `Refresh Button`.

**Cause.** VoiceOver can act on a double tap after XCTest's tap has returned. The tap's idle wait
watches the app, which has nothing to do until VoiceOver activates the button, so the wait can end
before the menu opens. Locally VoiceOver focused the menu's first item 0.8 seconds after the tap's
events ended, and on the failed run 1.0 second. The journey read speech in that gap, got the
button's own phrase, and its first step forward then left **Refresh** as the menu took focus. The
old journey read the menu the same way but asserted nothing about **Refresh**, so #169's assertion
exposed the race rather than creating it. Its stalled hosted run could not show it: there the tap
waited 60 seconds.

**Reproduction.** On an iPhone 18 Pro simulator with iOS 27.0 (24A434), the journey at `e8231aa`
passed unaided, with **Refresh** and **Download** focused 0.2 seconds apart. Pausing `vot` with
`SIGSTOP` for 160 ms in every 200, for 3 seconds from 1.55 seconds after the app logged focus on
**Document actions**, failed it with the hosted signature: the same two phrases and the one
assertion. The start matters. Pausing from the focus itself spans the taps and VoiceOver no longer
sees a double tap, and a solid pause fails the read with `No speech available` instead.

**Fix.** After the double tap the journey waits, for up to 30 seconds, until speech has left the
button's phrase, then reads the menu. `open(_:_:)` already waited this way after opening a row; both
now use `waitForSpeechToLeave`, which prints `VO FOCUS moved from <control> after N s`. With the
same pausing the fixed journey passed 4 of 4 runs. The three run after the elapsed time was added
to that line waited 0.4 to 0.5 seconds, and unpaused it waited 0.0 seconds. The image-viewer journey, which uses the shared wait through
`open`, passed once.

**Limits.** The 19 November stall is unchanged, with the same 25-second margin: in a stalled run
the tap has already waited 60 seconds, so this wait adds nothing to it. Two other checks read
speech straight after an action without waiting, the image viewer's focus return and the Recents
action. Neither has a recorded failure and neither is changed.

## 19 November 2026: an open menu holds XCTest's idle wait twice

The nightly runs [44286118535](https://github.com/eyeb0l/RemoteFiles/actions/runs/44286118535)
and [44507525028](https://github.com/eyeb0l/RemoteFiles/actions/runs/44507525028) on `main` failed
**Acceptance / voiceover** in one method each night: `VoiceOverChecks.testDemoReaderVoiceOverJourney`
exceeded its 240-second allowance. The other 10 passed, and the
[17 November](#17-november-2026-a-killed-voiceover-journey-left-voiceover-on-for-the-key-journey)
fix held: every later method started with VoiceOver off.

Both runs show the same sequence. The double tap on **Document actions**, at 112 and 119 seconds,
waited its full 60 seconds for the app to idle (`App animations complete notification not received`).
The journey read the open menu, focused **Refresh** and double-tapped it at 189 and 196 seconds,
and that tap's wait *before* its event ran into the allowance. In the four passing runs retained
from 16 to 18 November both waits took about a second.

**Cause.** On a starved main thread the menu can open without XCTest's idle check ever completing
while it stays open, so the tap that opens it and the next tap each wait 60 seconds. The cost is
bounded: once the menu closes, waits are normal again. 17 November budgeted one 60-second wait
(173 + 60 = 233); the second puts a 140 to 173-second journey past any allowance the lane allows.

**Reproduction.** On an iPhone 18 Pro simulator with iOS 27.0 (24A434), the unchanged journey passed
in 133 seconds. Pausing the app with `SIGSTOP` for 150 to 160 ms in every 200 for 15 to 20 seconds
from the **Document actions** double tap stalled 2 of 5 runs, four of them with the tracer below
loaded. Both stalled runs logged the two
60-second waits and nothing else: one reported the second wait's timeout at 239.5 seconds and was
killed at 240, as on the hosted runs, and
the other, given 600 seconds, closed the menu with **Refresh** and finished in 257 seconds with every
later wait normal. A tracer of UIKit view animations that started without stopping found none
left open during the stall, so the animation XCTest is waiting for was not identified.

**Fix.** The menu, **Refresh** and the return to Projects move to `testDocumentActionsVoiceOverJourney`,
which opens the report the same way and then focuses **Document actions** next to the title, so it
reaches the menu about 50 seconds in rather than 115. It keeps the 240-second maximum and now
asserts that the menu speaks **Refresh** and **Disconnect** as buttons. The demo reader journey
ends by switching back to Rendered and asserts the source view has gone; it no longer opens a menu
and takes the default allowance. Locally the reader journey took 91 seconds, and the new journey
70 to 75 seconds in three starved runs without a stall and 190 seconds in the one with it. The old hosted
journey reached the menu at about 54 seconds and needed about 37 more after it; applied to the new
journey that projects about 211 seconds for a hosted stalled run.

**Hosted result.** PR #169's run [44555357142](https://github.com/eyeb0l/RemoteFiles/actions/runs/44555357142/attempts/2)
(attempt 2) stalled in the new journey and passed. It double-tapped **Document actions** at 58.6
seconds, and both waits ran their full 60 seconds, ending at 120.2 and 195.4. It finished in 215.4
seconds, 25 short of the allowance. The reader journey took 118.0 seconds and all 12 methods passed.

**Limits.** A third 60-second wait in one launch would still exceed 240 seconds. The app is
unchanged, and why the idle check does not complete while the menu is open was not found.

## 18 November 2026: a fixed sleep read a reading anchor mid-correction

`OverflowViewportTests.testLargeFastJumpKeepsVisibleProseAnchorAndSourceReturnRestoresSameCharacter`
failed 3 of 13 times on an iPad Pro 11-inch (M5) Simulator (iOS 27.2) during the first iPad
session: character 45642 settled 36 points high (52.92 → 16.88), at offset 32461.5 instead of
32425.5. In one of those runs it was also about 88 points away after returning from Source.

**Reproduction.** Unchanged, it passed 12 of 12 runs alone and 5 of 5 alongside the other overflow
and HTML reading-position tests. Pausing the simulator's test host with `SIGSTOP` for 100 ms in
every 200 still passed 8 of 8; 150 ms in every 200 failed 8 of 8, once with exactly the recorded
numbers.

**Cause.** The jump mounts deferred code and table blocks near the viewport. The first to arrive
starts a correction that keeps the visible line in place for at most two seconds plus a final frame,
and when that last shift brings further blocks near it can start another. Each block replaces a
120-point placeholder with its measured height, and a frame later the correction compensates. Logs
of the correction showed the last one, −36 points for an 84-point code block, landing 1.8–1.9
seconds after the jump on an idle simulator; the test read the position after a fixed two-second
sleep. In the reproduced failure a correction was still active when that block's layout landed, and
the test read the position before the next frame applied it. The reader was not at fault; the
sleep was shorter than the corrections it measured. Of 21 runs with that logging, none showed a block's layout
landing after the jump with no correction active.

**Fix.** Textual's geometry cache exposes two internal read-only values, whether a correction is
active and how many have started, and the test waits for one to start and then for a second with
none active. Afterwards the test passed 12 of 12 runs unthrottled and 8 of 8 at 100 ms in 200, and
the whole `OverflowViewportTests` class passed. The return from Source did not fail in any of the
36 runs of the fixed test, including the slowed ones below, so the 88-point failure's cause is not
established.

**Remaining.** At 150 ms in every 200 the fixed test still failed 2 of 8 and then 3 of 8 runs, with
the character 124 points low. In each failure the first correction used up its two-second budget
before every block had measured. The next correction then sampled a table whose frame still
overlapped the prose line, and block geometry takes precedence over prose, so it followed the table
instead of the line. That is a real limitation of the bounded correction, but only seen with the
test host stopped three-quarters of the time, and it is left open. Logs are on the external SSD in
`remotefiles-followup-20261118/` (`diag-combo.log`, `duty-run-*.log`, `fixed-*.log`, `diag75.log`).

## 18 November 2026: shared stores on a device

The hosted core suite ran on a physical iPad for the first time (iPad Pro 11-inch (M5),
iOS 27.2.1, signed Debug build of `d883793`). Ten tests about several windows and shared stores
failed there that pass on every simulator, among them
`OfflineFileTests.testSharedStoreReusesDirectoryAfterCreationAndAcrossURLVariants` and
`AppModelLifecycleTests.testOfflineStoreIsSharedWhenAnotherWindowOpensAfterLibraryCreation`, which
failed even for an identical URL.

**Cause.** The metadata, trust, history, offline, download and resource-cache registries keyed each
file by `standardizedFileURL.path`. Foundation drops a leading `/private` from that path only when
the shorter path exists. A test library under the app's temporary folder, `/private/var/mobile/…`,
was therefore spelt with `/private` before its file or folder was created and without it after, and
a second window opened a separate store over the same files. Simulator paths have no `/private`
alias, so CI could not see it. The search index registry had already avoided this with its own key.

**Reach.** A probe on the iPad printed the app's library folder as `/var/mobile/…/Library/Application
Support/RemoteFiles`, with no `/private`, and standardizing left it unchanged. Released builds were
therefore not affected; only tests whose library lived in the temporary folder were.

**Fix.** Every registry now uses that search index key, `LocalStoreKey`: dot components removed
lexically, the deepest existing ancestor resolved, the last component left unresolved.
`testSharedStoresKeepOneSpellingWhileTheirFilesAreCreated` and
`testSharedStoreKeepsOneActorWhenItsPrivateDirectoryIsCreated` use a `/private` folder that exists on
each platform (the temporary folder on a device, `/private/tmp` elsewhere). Without the fix they
failed under `swift test` on macOS (four failures); with it they pass there and on the iPad, where
the six affected suites then passed (166 tests, three opt-in Face ID skips).

**Not fixed.** Seven reading-position tests failed in both device runs. Two are HTML (WebKit):
`HTMLReadingPositionTests.testTextAnchorRestoresAfterPageZoomChangesCSSPixelScale` and
`testTextAnchorRestoresAfterRootZoomTextSizeChanges` (the attached renderer never reached the
expected state in 15 seconds; at page zoom 1.6 the content widened to 576 points instead of
reflowing). Five are Markdown, through the Textual reader: `OverflowViewportTests` (`testDominantCodeBlockReturnsAcrossRepeatedSourceSwitches`,
`testDominantTableReturnsAcrossRepeatedSourceSwitches`,
`testLargeFastJumpKeepsVisibleProseAnchorAndSourceReturnRestoresSameCharacter`,
`testProseBoundaryAnchorRestoresTheSameViewport`,
`testReadingAnchorRestorationWaitsForTheReplacementViewportToAttach`). By hand on the iPad an HTML
position held through text size, rotation and resizing ([18 November session](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session)),
matching the root-zoom test; nothing recorded matches the page-zoom test or the Markdown tests. Both groups need investigating on a device before
they can count as device evidence.

**UI journeys on the iPad.** The demo `RemoteFilesUITests` class passed 13, failed 22 and skipped 1
on the device. Most failures assert the iPhone's stack navigation (navigation bar titles, Back
buttons, hittability in one column), which CI only runs on an iPhone. The iPad workspace journey
passed. Run again on an iPad simulator later that day, six of the failures came from the workspace's
column identifiers hiding the identifiers inside each column, and thirteen remain iPhone-only
([UI journeys on an iPad](AUTOMATED_ACCEPTANCE.md#ui-journeys-on-an-ipad)).

## 17 November 2026: a killed VoiceOver journey left VoiceOver on for the key journey

The nightly run [44069815284](https://github.com/eyeb0l/RemoteFiles/actions/runs/44069815284)
on `main` at 6471d9a failed **Acceptance / voiceover** in two methods. 9 passed.

- `VoiceOverChecks.testDemoReaderVoiceOverJourney` exceeded its three-minute allowance. After the
  double tap on **Document actions** at 123 seconds, the wait for the app to idle ran its full 60
  seconds (`App animations complete notification not received`), and XCTest killed the runner
  at 180. Its result is missing from the summary; its recording and spindump were truncated by
  the kill.
- `VoiceOverChecks.testPublicKeyConfirmationVoiceOverAccountKeyCancelAndResult` tapped **Settings**
  twice, 20 seconds apart, and **SSH Keys** never appeared.

**Cause.** The first failure caused the second. A method that exceeds its allowance is killed
with the runner, so neither its `withVoiceOver` restore nor `setUp`'s teardown block runs, and
VoiceOver stays on in the simulator. The restarted runner's next `setUp` recorded that as the
simulator's original state: every later method logs `VO TEARDOWN RESTORED enabled=true,
original=true`, where the first logs `false`. Most journeys still passed, because they enable
VoiceOver anyway or turn it off before staging rows. The key journey stages Settings and the key
form with ordinary taps before it enables VoiceOver. Under VoiceOver a single tap only moves
focus. The screen recording shows VoiceOver's cursor on the title at launch and on the Settings
button after each tap, with the home screen unchanged.

**The 14 November diagnosis was wrong.** PR #145's run
[43595831815](https://github.com/eyeb0l/RemoteFiles/actions/runs/43595831815) (attempt 1) shows
the same sequence: the demo reader journey was killed at its allowance after the same idle wait
on **Document actions**, every later method's teardown reports `original=true`, and the key
journey's Settings tap left the home screen showing. That entry read it as a tap not delivered
or a slow push and added a second tap, which cannot help while VoiceOver is on.

**Reproduction.** On an iPhone 18 Pro simulator with iOS 27.2 on the MacBook Air, a scratch
method that enabled VoiceOver and slept past a 60-second allowance ran before the key journey,
with the lane's own timeout flags. With `main`'s test file, XCTest killed and restarted the
runner, the key journey tapped **Settings** at 9 and 25 seconds, and it failed at the same
assertion with the home screen showing. With the fix it passed in 84 seconds. The cascade does
not depend on the runtime: it needs only VoiceOver on when a touch-staged journey starts.

**Fix.** `setUp` turns VoiceOver off when it finds it on, so every method starts in touch mode
whatever the previous one left. Teardown still restores the state `setUp` found, so a developer's
simulator keeps its setting. The per-method `disable()` calls this replaces are gone, and so is
the 14 November second tap on **Settings**. The demo reader journey asks for the lane's
240-second maximum: its 16 completed runs retained from 11 to 17 November took 140 to 173
seconds, and the idle wait adds a fixed 60, which 180 cannot absorb and 240 can (173 + 60 = 233).
In both stalled runs the journey continued with the menu open after the wait.

**Not found.** Why the idle wait after **Document actions** sometimes never ends. It happened in
2 of the 18 VoiceOver lane logs retained from 11 to 17 November, both on iOS 27.0 (24A434)
hosted runners and both at that double tap. No artifact holds a recording or spindump of it,
and the 27.0 runtime is not installed on the machine used for the reproduction. A second stall
in one demo run would still exceed 240 seconds, but would no longer leave VoiceOver on for the
methods after it.

## 17 November 2026: a download after a failed preview was refused once and not asked again

PR #155 run [44086908805](https://github.com/eyeb0l/RemoteFiles/actions/runs/44086908805) failed
**Quick / macos-openssh** in `SFTPIntegrationTests.testOneChannelServerLendsBrowsingToTransfersOnOneConnection`
with `NIOSSHError.channelSetupRejected` after 4.4 s; the other 617 tests passed, and the PR changed
only workflow, documentation and Python files. The method had not failed in the 11 failed jobs of
the lane from 3 to 16 November. The fixture's `MaxSessions 1` log, read session by session, shows
the third refusal arriving while the failed preview's retired browsing channel was still counted,
its `Close session` straight after, and no further channel open: the download never asked again.

**Cause.** A transfer refused while browsing holds no channel waits for retired browsing channels to
close and asks again, but only if one is still closing when the refusal is handled. The count it read
is updated on the event loop as the server's close arrives, independently of the service actor. On a
loaded host the close of the preview's channel could arrive between the server's refusal and that
check, so the transfer saw nothing closing and gave up, although the server had not yet freed the
slot. This is a product race, not a test fault: the same download straight after a failed preview
fails the same way in the app.

**Reproduction.** Locally, with 16 busy processes on an 8-core Mac, the unchanged method failed 4 of
40 runs, and 10 of 40 with tracing, which slows the client further. Every failure was this download;
in each, the refusal was handled with browsing's close already complete or completing. Delaying the
server's session exit with a `ForceCommand` wrapper did not reproduce it on its own, because OpenSSH
then holds its close until the session's process exits.

**Fix.** The transfer now also waits and asks again when one of the connection's channels closed
within the last second (`slotReleaseAllowance`), as browsing already did. The new
`testOneChannelDownloadRefusedAfterBrowsingClosedAsksAgain` uses that wrapper to make the server
refuse the download every time, and a task-local observer to hold the refusal until browsing's close
has arrived; without the fix it failed 3 of 3 runs. With it, under the same load, the original method
passed 40 of 40 runs and the new one 20 of 20.

## 17 November 2026: the post-boot settle wait is not dead time

The CI cost audit below counted `simulator-settle` as roughly a third of simulator-core and the
largest item left. A controlled experiment on the hosted runners shows the wait costs almost
nothing in wall-clock time and prevents failures, so it stays at 480 seconds.

**Method.** Run [44087050810](https://github.com/eyeb0l/RemoteFiles/actions/runs/44087050810),
from the unmerged branch `experiment/settle-wait` at `main`'s `cf5cdc1`, ran simulator-core ten
times: five jobs with no settle wait and five with the current bound, alternating and at most
two at once, so both arms shared the same hours and runner conditions. Only an environment
override of the bound differed. The decision rule, fixed before any result, was to drop the wait
for simulator-core only if all five jobs without it passed, its slowest test stayed under half
its 180-second allowance, and the job got shorter. The ten jobs used about 4.1 Mac-hours.

| | No wait | 480-second bound |
|---|---|---|
| Lane passed | 3 of 5 | 5 of 5 |
| 1-minute load at test start | 429–558 | 102–340 |
| Mean load during tests | 410–516 | 55–162 |
| Settle phase | 0 s | 257–485 s (one reached the bound) |
| Test phase, median (range) | 903 s (611–963) | 621 s (499–644) |
| Boot + settle + tests, median | 1,039 s | 1,000 s |
| Job wall clock, median | 23.4 min | 23.0 min |
| Slowest test | 20.8–60.7 s | 22.5–35.5 s |

Without the wait the tests started inside the boot's load spike, so the spike moved into the test
phase rather than going away. Two of the five jobs failed:
`testAnswersWithoutWaitingForCloseStillCloseEveryHandleAndKeepTheChannel` threw "Already closed"
after 71.6 seconds, where it takes at most 17 seconds settled, and in another job five SFTP
integration tests hit `Connect timeout (10 s)` or an unfulfilled 5-second expectation, among them
`testJumpHostCancellationAndDeadlineCloseTheSilentDestinationTunnel` and
`testGeneratedEd25519AndReadOnlyJourney`. All five settled jobs passed.

The rule failed on its first condition, and the job was not shorter either. A shorter bound would
save time only where the load has already fallen, which is what the threshold already detects,
so no intermediate bound was tried. Booting during the build to overlap the spike remains
untested; it slows a three-CPU build and costs as much again to measure, for a few minutes at most.

## 17 November 2026: CI cost audit and repeated work on `main`

**Baseline.** `ci.yml` runs created from 3 to 16 November (13.7 days): 319 runs, 2,379
jobs. Mac jobs used 305 runner-hours, about 155 a week, and Linux 1.6. Runner minutes
on these standard hosted runners are not billed for this public repository, so the cost
is shared Mac capacity and wall-clock time rather than money. By job: simulator-core 37%,
UI journeys 37% (8% of it the two former shards), VoiceOver 15%, macos-openssh 9%, Release
compile 2%. By event: pull requests 65%, pushes to `main` 24%, nightly runs 10%. 30 hours
went to failed jobs and 23 to cancelled ones, 9 of them on `main`.

Successful job medians: macos-openssh 5.3 minutes, simulator-core 23.1, UI journeys 51.1,
VoiceOver 28.5, Release compile 4.2. In 20 lane artifacts, simulator-core spent 76–259 s
booting and 227–491 s in `simulator-settle`, against 467–760 s of tests; the settle wait
reached its 480-second bound in about half of them. Time from push to the last job of a
first-attempt successful run: PR quick tier median 28 minutes (p90 42), PR with UI journeys
77 (p90 93), push to `main` with only quick lanes 23. Mac queueing was 0.1 minutes at the
median and 4.5 at p90.

**Repeated work.** 29 of 80 runs on `main` were cancelled by the next push. Of the 74 push
runs that ran the quick lanes, 62 merged a tree that a same-repository pull request run had
already passed them on, with the head containing the previous `main` tip: about 30 Mac-hours.
The UI journeys already skipped on that evidence (26 times). All 13 nightly runs also re-ran
quick lanes that had passed on that commit's push.

**Changes.** A push to `main` now skips every lane, not only the UI journeys, that a pull
request run passed on the same tree, and acceptance lanes no longer wait for skipped quick
lanes. It classifies from the last commit whose run on `main` passed rather than from the
previous tip: on 14 November `e3c59a5`, a workflow change, was cancelled by `76f8213`, whose
own diff selected only the UI journeys, so VoiceOver and Release first ran on it in the
nightly run. Scripts that no lane executes no longer start the quick lanes. The TestFlight
command accepts the same evidence for a merge that skipped the quick lanes.

**Replay.** Replaying the window's 80 pushes with each run's real lane durations (lane medians
where a lane had not run): pushes used 4,364 Mac-minutes, including cancelled runs; with the
evidence rule alone they would have used 2,632, and with the new base as well 3,035. The base
selects 19 lane runs the old diff missed (VoiceOver 7, Release 6, quick 3, UI 3). 28 of the 80
pushes would start no Mac job. Eight pull request runs that changed only such scripts used
260 Mac-minutes. Together that is about 26 Mac-hours, roughly 9% of the window, and a push
to `main` that needs no Mac job reports in about a minute instead of 23 to 77.

**Not changed.** Nightly runs keep every lane: they refresh the build caches that pushes now
save less often and catch runner-image drift on an unchanged tree. The UI journeys still waited
for the quick lanes on a pull request: starting them in parallel would cut that PR's feedback
from about 77 to about 55 minutes, but 10 of 78 such runs failed a quick lane first, about 4
extra Mac-hours a week. Iris chose the shorter feedback the same day, in a follow-up PR. The post-boot settle wait looked like the largest single item left (roughly a
third of simulator-core), but [Runner load and post-boot settling](#runner-load-and-post-boot-settling)
records why a shorter bound failed. The controlled comparison above, run the same day, keeps it.

OpenClaw's [CI cost reduction](https://vincent.build/openclaw-ci-cost-reduction/) was the
prompt for this audit. Most of its saving came from import-graph test selection inside a
large TypeScript suite, smaller paid runners and deleting tests. Here, two Swift modules,
one test bundle per lane, free fixed-size hosted runners and a fail-closed inventory make
per-file test selection unsafe and runner sizing moot. Its rule of not trusting a stale green
run does carry over, which is why evidence must match the exact tree.

## 16 November 2026: iOS 27.0 does not deliver taps under the home indicator to folder rows

The nightly run [43845184892](https://github.com/eyeb0l/RemoteFiles/actions/runs/43845184892)
on `main` at 62167d2 failed **Acceptance / simulator-ui** in
`RemoteFilesUITests.testDemoAudioAndVideoHaveNativePlaybackControls`. The other 35 tests
passed, and the previous nightly and the push run had passed the same commit. After the
audio half of the test, `revealFolderRow` returned **Sample video.mp4** at y 821.7–873.7 on
the iPhone 18 Pro's 874-point screen. The synthesized tap landed at its centre, y 847.7. The
folder list stayed on screen until the 20-second wait for the player ended.

This failure was reproduced on an iPhone 18 Pro simulator with the CI runtime, iOS 27.0
(24A434). With the row held across y 840, every tap at y 839.5 or above opened the row. Every
tap at y 840.5 or below did nothing, at any x from 30 to 372, although XCTest still reported
the row as hittable. 840 is where the bottom safe area starts. backboardd's and UIKit's logs
showed both the touch-down and the touch-up reaching the app's window, and no system gesture
claimed them. LLDB `hitTest:withEvent:` on that window returned the row cell at y 838 and the
navigation stack's hosting view at y 852. Between them, the cell's ancestors include two
SwiftUI `_UIInteractionView`s for `_UIScrollPocketCollectorInteraction`, with window frame
(0, 170, 402, 670). Both end at y 840, so UIKit hit-testing stops above the rows the List
draws under the home indicator. The two views come from `FolderView`'s
`.safeAreaBar(edge: .top)` and the one inside `.contentStatus`. Replacing both with
`safeAreaInset` made every tap in that strip open the row. The same build on iOS 27.2
(24B8117) opened the row at every point down to y 866, which is why the failure did not
appear on local simulators with the newer runtime.

The test fails only when the scroll leaves a row's top between about y 814 and 822, because
only then does the whole row fit in the list frame while its centre is in the strip.
`revealFolderRow` now also scrolls until the row's centre, where XCTest taps, is at least 44
points above the window's bottom edge. It does not require the whole row to clear the strip.
At maximum scroll the last row, **Weekly review.md**, ends at y 840, so a whole-row limit made
two journeys that open it fail with `Could not reveal folder row`. With the row placed at
y 821.3 on iOS 27.0, the old helper tapped it in place and failed with the nightly's assertion,
while the new one scrolled it to y 684 before tapping and the video opened. The app keeps `safeAreaBar`, so on iOS 27.0 the parts of rows under the home
indicator still do not respond to taps.

## 14 November 2026: the VoiceOver key journey opened SSH Keys before Settings had appeared

PR #145 run [43595831815](https://github.com/eyeb0l/RemoteFiles/actions/runs/43595831815) failed
**Acceptance / voiceover** on a change that adds a workflow, a script and documentation; every
other lane passed. Two tests were involved, 9 others passed, and that morning's nightly on `main`
had passed all 11 with the same test code.

- `VoiceOverChecks.testDemoReaderVoiceOverJourney` exceeded its three-minute allowance. After the
  double tap on **Document actions**, the wait for the app to idle ran its full 60 seconds
  (`App animations complete notification not received`), the stall described under
  [10 November](#10-november-2026-lost-mode-taps-ignored-switch-presses-and-idle-waits-traced-to-their-causes).
  The menu had opened. Nothing was changed for it.
- `VoiceOverChecks.testPublicKeyConfirmationVoiceOverAccountKeyCancelAndResult` tapped **Settings**
  and then **SSH Keys** with no wait between. The hierarchy captured 7.5 seconds after the first tap
  was still the home screen, so the second found nothing. The log cannot tell a tap that was not
  delivered from a push that was slow. The test now waits up to 15 seconds for the Settings screen
  and taps **Settings** once more only if the home screen is still showing.
  [17 November](#17-november-2026-a-killed-voiceover-journey-left-voiceover-on-for-the-key-journey)
  found the real cause: the killed demo journey had left VoiceOver on.

Neither was reproduced.

## 14 November 2026: a download test read its fake before the transfer saw cancellation

PR #141 run [43577671711](https://github.com/eyeb0l/RemoteFiles/actions/runs/43577671711) failed
**Quick / simulator-core** in `AppModelLifecycleTests.testEnteringDemoInOneWindowKeepsAnotherWindowsDownloadRunning`
with `[]` where it expected `["/file.bin"]`; the other 796 tests passed, and the same commit's
parent had passed the whole lane an hour earlier. The test waited for the queue to mark the
item interrupted and then read the fake transport's list of cancelled transfers at once. The
fake records a cancellation from its own task, when its ten-millisecond sleep throws, which can
be after the queue has already marked the item. The test now waits for that record instead of
reading it once. The cause is from reading the test, not from reproducing the failure.

## 14 November 2026: an integration suite hang was a fixture teardown, not the transport change

While PR #127 was being prepared, `scripts/test-openssh.sh swift test --filter SFTPIntegrationTests
--filter SFTPDirectoryReadTests --filter PublicKeyInstall --filter Jump --filter Transport` stopped
for ten minutes after `testOfflineFolderFailsClosedWhenMembersAreReplacedByLinksDuringTheSave`
started, under a first version of that PR that closed the connection on any handshake error. The
change did not cause it. Looping the same command on the MacBook Air (macOS 27.2.1) hung 3 of 15
runs of `main` at 953b024, 1 of 10 of the PR's final version and 1 of 5 of the first version.
Each hung process was sampled before it was killed, and each had its main thread in the teardown
block that `limitedServer(sessions:options:)` adds, inside `server.waitUntilExit()`.

The limited sshd had already exited in every hang: it was not in the process table. One hung
process was kept alive and attached with LLDB. Its `Process` for that server reported
`isRunning == false`, yet `-[NSConcreteTask waitUntilExit]` was still running the run loop in
62.5 ms slices sixteen minutes later. Its disassembly shows it returns when the task's state
records termination, or when the task is missing from a per-thread registry it reads once on
entry. The state word matched that of two servers whose waits had returned. Why this wait missed
the termination is inside Foundation and was not established. All eight event loops were idle and
no thread was blocked on a lock.

The log did not show the hung test. `xctest`'s output is buffered, so in the hangs on `main` the
visible log stopped, as in the original, at the offline-folder test's start, about 1.7 KB of output
before the hang in one of the next limited-server tests (`testOneChannelServer…`). The `limited-*`
sshd logs identify the test: the teardown copies its server's log only after the wait. The
`[Citadel] SSH Server Error: NIOSSHError.tcpShutdown` line above the start is Citadel's SFTP channel
handler logging an ordinary disconnect; it appears in passing runs too.

The teardown now polls `isRunning` for at most 60 seconds, then kills the server and fails the test.
On 5d295f8 the unchanged command then hung 4 of 20 runs and, with only that change, 0 of 20; all 50
unchanged runs together hung 9 times. The other `waitUntilExit()` calls in the tests wait for
short-lived children whose output they have read to the end, off the teardown path; none was seen to
hang, and they are unchanged. The macos-openssh lane has not exceeded its deadline in the 400 CI
runs since 19 October; why CI has not hit this was not established.

## 14 November 2026: a result line split by a system log line counted as missing

PR #124 run [43538623080, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/43538623080/attempts/1)
failed **Quick / simulator-core** with `Missing results:
PlaybackTests/testCorruptRefreshPreservesPreviousPlayerAndReportsCodecError` and
`xcresult/log count mismatch`: the xcresult held 760 passes and four allowed skips, the
log 759. No test failed. In `simulator-core.log` the test's result line was split by an
audio log line from the test host, written between the test's name and its outcome:

```
Test Case '-[RemoteFilesTests.PlaybackTests testCorruptRefresh…]'2026-11-14 01:24:21.111681+0000 RemoteFilesTestHost[35848:128845] [AQ]        LoudnessManager.mm:1222  IsHardwareSupported: no plist loaded, returning false
 passed (0.014 seconds).
```

`log_tests` in `scripts/test-acceptance.py` already removes such records from inside a
test's identifier and from inside the `Test Case '-[` prefix. This one fell between the
closing quote and the outcome, which it does not handle, so the test had a start and no
result. The PR changed image decoding only. The job was rerun once, with this cause named
on the PR.

Later the same day, #138 replaced the position-specific cases with one rule: `log_tests`
removes every complete structured record that starts mid-line, wherever it falls in a result
line. Of the 90 simulator-core logs still retained (7–14 November), 29 had such a record in a
result line, and this run's was the only one at this position; the old and new parsers agree
on every other log. Interruptions that are not complete records still leave no result.

## 14 November 2026: a preview-reader test assumed its two reads arrive in order

`BoundedPreviewReaderTests.testGrowthBeyondInitialStatIsRejectedWhileReceiving` failed
**Quick / simulator-core** on two unrelated pull requests within a few hours: #135 run
[43547113181](https://github.com/eyeb0l/RemoteFiles/actions/runs/43547113181) (761 other tests
passed) and #134 run [43560296011](https://github.com/eyeb0l/RemoteFiles/actions/runs/43560296011)
(776 passed). Both reported the requests `[5, 4, 1]` where the test expected `[4, 5]`. Neither
pull request touched the reader; #135 passed when rerun.

`BoundedPreviewReader.stream` starts its reads as task-group tasks, which begin in either order.
The test's fake handed out its chunks in the order requests arrived, whatever their offsets. When
the probe's task ran first it received the first chunk, came back short and was topped up with a
one-byte read, which is exactly `[5, 4, 1]`. The neighbouring test already notes that requests
start in any order.

The test now reads from a fake that answers each request by its offset, and compares the
requests sorted by offset. The reader is unchanged. The cause is from reading the code and the
two failures' identical output; the failure was not reproduced locally.

## 13 November 2026: Find focus regression needs phase-specific CI evidence

PR #121 run [43432298598, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/43432298598/attempts/1)
passed 755 simulator-core tests, skipped four allowed methods and failed only
`PlainKeyCommandsTests.testFindRelinquishesFocusWhenCoveredAndCanBeFocusedAgain`.
Nine of the ten keyboard tests passed, including native Escape responder
restoration. The failing method took 15.107 seconds and reported a five-second
predicate timeout at the shared helper, which served four different focus waits.

The retained log contains keyboard-service XPC invalidation near the assertion,
but neither the activity tree nor the unsymbolicated call stack identifies the
failed phase. Those messages and the runner's load do not establish causation.
The same ten-test patch had passed on iOS 27.2; this hosted run used iOS 27.0.
The attempted follow-up on the MacBook executed no tests because no local
simulator was available; its older checkout also lacked settings definitions
referenced by the rebased source.

The focus helper now names each phase in XCTest activities and expectation
descriptions, and records elapsed time, field attachment, first-responder state,
key-window state and the Find request counter before and after the wait. The
four predicates, five-second deadlines and query assertions are unchanged.
This is diagnostic coverage, not a confirmed fix or an assertion that a rerun
will pass. Production code is unchanged.

The first diagnostic push, run
[43438262146](https://github.com/eyeb0l/RemoteFiles/actions/runs/43438262146),
failed compilation before executing tests: the logging function nested inside
the XCTest activity closure lost main-actor isolation. Moving its declaration
into the enclosing actor-isolated helper preserves isolation without scheduling
another task. The corrected diagnostic structure type-checks against the iOS
simulator SDK in Swift 5 language mode; the original focus failure remains open.

Run [43439431031](https://github.com/eyeb0l/RemoteFiles/actions/runs/43439431031)
passed all four labelled focus phases: initial editing focus took 3.273 seconds,
covering took 1.543 seconds, uncovering 1.007 seconds and the explicit Find
request 1.037 seconds. Instead,
`testFindRestoresANativeEscapeResponderAfterHeadings` failed its native-responder
wait. Its log also recorded SwiftUI's state-during-view-update warning at the
responder handoff. Again, the lane had 755 passes, four allowed skips and one
failure; neither a timeout increase nor a production workaround is justified
by these observations alone.

The restoration fixture had waited only for view attachment before presenting
Headings, and assigned a new hosting root without checking that its covered or
uncovered state had reached UIKit. It now waits for initial editing focus, then
for the field to relinquish focus and the cancel responder to become disabled,
and finally for the uncovered state before requesting native restoration. The
editing-focus test also checks that the cancel responder reflects each coverage
transition. This removes unverified setup ordering from the tests while retaining
their five-second deadlines, actual first-responder assertion, Escape dispatch,
query preservation and reader-preservation checks. CI must verify the corrected
fixture; the warning's causal role remains unconfirmed.

Run [43443777813](https://github.com/eyeb0l/RemoteFiles/actions/runs/43443777813)
identified the failing phase as **Headings relinquishes Find focus**. The wait
returned after 13.992 seconds with the field attached, no longer first responder,
and the cancel responder disabled: both required states had arrived by the end
of the wait, after XCTest had reported its five-second deadline failure. Initial
editing focus took 8.163 seconds; uncovering and explicit refocus then passed in
1.086 and 1.617 seconds. Native Escape restoration passed in 5.492 seconds, and
the log contained no state-during-view-update warning. Host load was 79.6 near
the start and 92.7 after the two tests; keyboard-service invalidation appeared in
the log. This does not isolate the service's internal cause, but it does show
that a five-second test deadline rejects an eventually correct focus transition.

The two hosted focus tests now allow 30 seconds for each asserted focus/coverage
state. This deliberately relaxes the test-only timing bound, which is not a
product performance requirement. It retains every state predicate, setup
ordering check, Escape action, query assertion and reader assertion, with phase
diagnostics kept for future failures. Presentation/dismissal completion waits
and production behaviour are unchanged. No retries or skips were added.

## 13 November 2026: live search dismissal exposed as Cancel rather than Close

After #118, main run [43328502119, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/43328502119/attempts/1)
passed both quick lanes but failed
`RemoteFilesUITests.testLivePDFAndOCRSearchFindsPagesWithExplicitOptions` at its
first `closeLiveSearch()` call. The UI lane had 35 passing methods, one failure
and nine expected skips. The failure was unrelated to #118's core-test-only fix.

The retained xcresult accessibility hierarchy shows the `Search samples`
navigation bar containing a search field with `INVOICE`, the selected `Contents`
scope and a button labelled **Cancel**. The completed search correctly reported
no matching contents and three excluded files. The test instead waited five
seconds for a button labelled **Close**, which was absent throughout the wait.
This is a locator mismatch, not evidence of a search timeout or OCR failure;
extraction had not yet been enabled.

The dismissal query now accepts either native label, scoped to buttons in that
same navigation bar. Its five-second wait, both dismissal taps and all PDF/OCR
result and page assertions remain unchanged. No retry or production change was
added. The original logs, xcresult, recording and accessibility attachments were
preserved before editing the test.

## 12 November 2026: index stop-listing test assumed a listing completion order

Main run [43317582167, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/43317582167/attempts/1)
failed only `SearchReadAheadTests.testAnIndexKeepsOnlyWhatItCanReadAndStopsListingThere`
in `Quick / macos-openssh`: 549 tests passed, but the test counted 31 listings
(the root and all 30 children) where it expected fewer than 30. Its ten-file read
limit, document order and partial-index assertions passed. The simulator-core job passed.

**Cause.** The test used the default adaptive listing window of 8 to 64, but assumed
the first child's listing would be accepted before most later children started.
Later completions can free slots and grow that window while the first child is
still outstanding. The file limit is not known until that child's entries are
accepted in walk order, so all 30 children can legitimately have started already.
The unchanged 11-test read-ahead suite passed locally; a diagnostic-only 100 ms
delay on `/r/folder-0` reproduced the exact 31-versus-30 failure with production
code unchanged. The original logs and fixture evidence were retained before testing.

**Fix.** This test fixes both listing concurrency settings at one, while retaining
the service's concurrent file reads, and now requires exactly `/r` and `/r/folder-0`
to be listed. That tests the stop decision independently of completion order and
still checks the same ten documents and reads. Other read-ahead and listing-ahead
tests continue to exercise concurrent listings. No production limit, wait or retry
changes are needed; simply rerunning the original test would leave the race in place.

**Validation.** All 11 corrected read-ahead tests passed locally. Temporarily
removing the outer index stop-listing check made the corrected test fail with all
31 paths instead of the expected two, confirming it still detects a broken stop
decision. The diagnostic delay was removed, production code restored, and the
corrected test passed again.

## 10 November 2026: lost mode taps, ignored switch presses and idle waits traced to their causes

An independent pass over the items [9 November](#9-november-2026-unresolved-control-input-and-playback-causes)
left open. Three things made the difference:

- **CI's own runtime.** iOS 27.0 (24A434) was installed beside 27.2, on a new iPhone 18 Pro
  simulator for each. Every result below names its runtime.
- **A tracer outside the app.** A small library loaded with `DYLD_INSERT_LIBRARIES` logged each
  touch, gesture-recognizer state, write to a `UISwitch` or `UISegmentedControl`, control action,
  main-thread wait over 40 ms, and each UIKit animation that started without stopping. The app
  under test was the unchanged build.
- **Stalls on demand.** A script paused the app with `SIGSTOP` for 150 ms in every 200. That stands
  in for a starved main thread on a runner whose load is in the hundreds, without loading the Mac.

### Source-mode tap

**Cause.** UIKit moves a segmented control's selection when the touch ends, and sends its
`valueChanged` action later, from a block it runs after the next Core Animation commit
(`_UIAfterCACommitBlock`, called by the update cycle). SwiftUI's segmented `Picker` writes its
binding's value to the control in every `updateUIView`. An update in between writes the old mode
back, so the action then reports no change. The reader updates several times in the two seconds
after a document arrives, which is when the journey taps.

| Evidence | iOS | Result |
|---|---|---|
| Hosted run [42274841878, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/42274841878/attempts/1), recording | 27.0 | The control lifts under the touch, with Source dimmed, and settles on Rendered: the touch arrived |
| Same value written 25 ms into the touch | 27.2 | 8 of 8 taps still selected Source, so a write during the touch is harmless |
| Old value written when the touch ended | 27.0 | 5 of 5 taps lost, with that recording's appearance |
| Nothing forced, taps 0.6 to 1.2 s after the control appeared, app paused as above | 27.0 | 1 of 39 lost; its trace is below |
| Both controls with touch-down and touch-up handled together | 27.0, 27.2 | Segmented control 12 of 12 selected, so a stall alone does not lose this tap |

The lost tap's trace, in seconds:

```
403522.1908 touch ended on the control          (selection now Source)
403522.2144 setSelectedSegmentIndex 0 (was 1)   (SwiftUI's update writes Rendered back)
403522.2188 sendActions valueChanged            (reads Rendered; the binding does not change)
```

Before the fix the reader wrote the unchanged selection to the control at about 0.15, 0.75 and
1.55 seconds after it appeared, and five times after each tap. Giving the picker its own view did
not stop that: two of the three remained.

**Fix.** `ReadingModePicker` replaces the `Picker` in `ReaderBottomBar` with the same
`UISegmentedControl`, and writes to it only when the mode changed somewhere else. It looks the same
on iOS 27.0, exposes the same Rendered and Source buttons to XCTest, and still follows ⌥⌘U, Find in
an HTML document and heading links. A person could lose this tap too, in the frame a document
finished loading.

**Proof.** `ReaderBottomBarTests` replays the three steps of the trace. It fails on the SwiftUI
picker, alone or in its own view, and passes on the new control. In the app the only writes left
are each control's first and real mode changes. The paused-app taps above went from 38 of 39 to
60 of 60, with no other write in that trace.

### Switch presses

**Cause.** A `UISwitch` acts on a touch only once its long-press recognizer has begun, and that
needs a 10 ms timer to fire between touch-down and touch-up. If the main thread is busy until both
events are waiting, the run loop handles them one after the other and the timer never gets its
turn. The recognizer fails and the switch does nothing. This is the trace
[5 November](#switch-touches-that-do-nothing) recorded without its cause, and it explains why a
217 ms press could still be ignored: what matters is whether the run loop comes round while the
touch is down, which the length of the press only makes more likely.

| Touch, app paused 150 ms in every 200 | iOS | Toggled | Ignored |
|---|---|---|---|
| Tap, touch-down and touch-up handled within 30 ms | 27.0 | 0 | 6 |
| Tap, handled within 30 ms | 27.2 | 0 | 1 |
| Tap, handled further apart | 27.0 | 14 | 0 |
| Tap, handled further apart | 27.2 | 13 | 1 (paused 160 ms straight after touch-down) |
| Half-second press | 27.2 | 15 | 0 |
| Tap, app not paused | 27.0, 27.2 | 24 | 0 |

Unlike the segmented control, the switch changes its value and sends its action together, so a
SwiftUI update cannot undo it: 5 of 5 taps survived the old value being written at touch-up.

**What stays.** `pressSwitch` already holds for half a second and presses again if nothing
changes. That is the right shape for this cause, since a longer hold needs a longer stall to fail,
and its comment now says so. No app change follows: the switch is UIKit's, and a person's tap is
lost only if the main thread stalls for the whole of it.

### Idle waits after Find closes

**Cause.** [#66](https://github.com/eyeb0l/RemoteFiles/pull/66) blamed a never-ending lens
animation on the segmented control. It is the keyboard. Closing Find removes the focused field,
the keyboard hides, and UIKit animates every change made while it hides, including the Find bar's
own fade, layout and symbol colours. Those layers are freed when the bar goes, and some of their
animations then never report stopping. XCTest counts starts against stops, so from then on every
`Wait for … to idle` runs its full 60 seconds and logs `App animations complete notification not
received`.

| Find bar | iOS | Tracer loaded | Result |
|---|---|---|---|
| Original | 27.2 | Yes | Stalled at the 4th, 12th and 19th close in three runs |
| Original | 27.0 | Yes | Stalled at the 11th close |
| Original | 27.0 | No | Stalled at the 2nd close |
| Original | 27.2 | No | 60 closes, none stalled |
| Leaves at once | 27.0 | Yes | 60 closes, none stalled |
| Leaves at once | 27.0 | No | 60 closes, none stalled |
| Leaves at once | 27.2 | No | 60 closes, none stalled |

Each run opened Find, searched, tapped Done and switched modes twice, again and again in one
launch, and stopped at its first stalled wait. In the traced stalls, between one and four
animations of the keyboard's own 0.38-second block were left open: `position`, `bounds.size` or
`contentsMultiplyColor` on layers of the Find field, its buttons and their symbols, all freed by
then.

**Fix.** `ReaderFindBar` leaves at once, with `.transition(.identity)`, and takes no animation
from the transaction. Nothing of the bar is then animated by the keyboard that its removal hides.
The bar used to fade for the 0.38 seconds the keyboard took; it already appeared and, with a
hardware keyboard, went without one.

**Limits.** No hosted log has shown this: the nine UI lane logs retained from 3 to 9 November have
no such message. The lens animations 9 November's sampler found are infinite by design and do not
count against XCTest's idle check.

### `InvalidTransition` beside hosted failures

`InvalidTransition { phase: idle targetPhase: failed(deinit) }` is not the failure it appears
beside. A hosted test that throws within half a second of taking down a window holding the reader's
toolbar reports that text in place of its own error. Two seconds later the same throw is reported
correctly, a window holding only `Text` or a bare `NavigationStack` never shows it, and the error
caught inside the test is the test's own `NSError`. So the description comes from something the
frameworks throw and catch while the toolbar is freed, which XCTest prints in place of the test's
error. The assertion printed before it, such as `Offline reader lifecycle did not settle`, is the
real failure.

### A ⌘F taken by SpringBoard

`testReaderShortcutsDriveAnOfflineCopy` failed 2 of 15 local runs with these changes, at `⌘F opens
Find in an offline copy`, and passed 6 of 6 without them, which is too few to tell the two apart.
The simulator's `backboardd` log shows the cause, and it is not the reader.
[9 November](#9-november-2026-first-shortcut-after-launch) took UIKit to register the app's
shortcuts just after the first chord. It registers them after one of the first few, on iOS 27.0:

| Run | App's shortcuts registered | ⌘F |
|---|---|---|
| Passed, with the changes | After the second ⌥⌘U, 1.8 s before ⌘F | Reached the app |
| Passed, without them | 5 ms before ⌘F was routed | Reached the app |
| Failed, with the changes | 0.34 s after ⌘F was routed | `KCMD: match in pid:` SpringBoard |

The journey now opens Find with `openFindWithShortcut`, which repeats ⌘F until Find opens and logs
`UI SHORTCUT` for each one lost. With Find open ⌘F only focuses its field, so a repeat cannot undo
a chord that worked. Sent as the very first chord after launch, ⌘F was lost and its repeat opened
Find in 4 of 4 runs. The keyboard journey sends five other chords before its ⌘F and is unchanged.

### Playback rate after backgrounding

Not reproduced. The test as it was when it failed ran 40 times on iOS 27.0 with its host paused as
above, and the rate was 0 every time the item had gone. The four hosted failures do narrow it,
though. Each took 5 to 6 seconds where a pass takes 0.13 to 0.38, and run 42004987008's assertion
failed within half a second, so the time went on taking the player down afterwards. A rate that
was only late would not slow that. A player told to play with no item keeps its rate of 1. So the
test played a player the app had already emptied, as [5 November](#playback-background-rate)
supposed, and which path emptied it first is still not known. The gate added then has held: 4
failures in 59 core jobs from 3 November until it merged, and none in the 64 since.

### Simulator boot bound

Nightly run [42598591962](https://github.com/eyeb0l/RemoteFiles/actions/runs/42598591962)'s first
attempt stopped at `simctl bootstatus` after 300 seconds. Its phase record shows the 1-minute load
at 512 when it stopped, against 8 before the boot: the device was booting slowly, not hung. Of 266
boots from 3 to 9 November the median took 104 seconds, 20 took more than three minutes, and the
slowest to finish took 298, counting `simctl boot` as well. The bound is now 600 seconds, and the
UI job's ceiling still has eleven minutes to spare.

### Evidence upload

Run [42296553075](https://github.com/eyeb0l/RemoteFiles/actions/runs/42296553075)'s first attempt
passed all 36 UI journeys and failed because `upload-artifact` could not reach GitHub
(`Failed to CreateArtifact: Unable to make request: ETIMEDOUT`). The upload now gets a second
attempt in a following step, and only that one can fail the job, so evidence that cannot be
retained still fails the lane. This is the one exception to the rule against `continue-on-error`,
and a runner test pins it to that step.

### Evidence

Traces, logs, result bundles, the tracer and the pause script are under
`/private/tmp/remotefiles-ci-indep/`. The lost tap is `runs/v270-early-throttle`, the switch
tables `runs/throttle1`, `runs/v270-throttle1` and `runs/throttle2-press`, and the Find runs
`runs/*findclose*` and `runs/n27*`, and the shortcut runs `runs/seq-*`. No hosted job was rerun.
Nothing here was tried on a device.

## 9 November 2026: abandoned VoiceOver and Release jobs (PR #106)

Run 42667473091 selected every lane for PR #106. The quick lanes and the UI journeys
passed. The VoiceOver and Release jobs were never created: the run lists no job,
log or annotation for either. GitHub reported both to **CI gate** as `abandoned`, so
the gate failed closed, as intended. Both lanes had passed in that morning's nightly
run, and nothing in the repository explains why GitHub did not schedule them.

Only an unknown path had selected them: the PR's new opt-in
`Tests/ServerCompatibilityAcceptance/` suite. Like `Tests/LinuxSearchAcceptance/`,
no CI target compiles it; its launcher copies it into an isolated snapshot. The
scope now classifies its README as repository-only and its other files as quick
validation. Because that fix changes `scripts/ci_scope.py`, its own push still
selects every lane, which gives the two lanes a fresh chance to run.

## 9 November 2026: portrait library-overlay Tab report (PR #66)

The PR #66 report came from one hardware-HID run on an iPad simulator, recorded in
that PR's thread. The iPad was in portrait with a reader open. The run tapped a
missing link, dismissed the alert with Escape, then tapped Show Sidebar to overlay
the library. One Tab and one Down left no visible focus ring and did not move the
folder selection. A second Tab and Down put the focus ring on the library's Offline
Files button. That Down and the following ones still moved the folder selection
beneath the overlay. The run logged no key events, and its screenshots have since
been deleted.

This investigation could not reproduce that state on unchanged `5a23f69`. The
dedicated iPad Pro 11-inch (M5) simulator (iOS 27.2, Xcode 27.2) ran an uncommitted
diagnostic build. It logged every key press that reached `UIApplication.sendEvent`,
each focus update, the first responder and each key-command decision.

- **Input limits.** The T3 device tool has no hardware-key command, and its `type`
  refuses to run unless a text field has focus (`TEXT_INPUT_NOT_FOCUSED`), so it
  cannot send Tab or arrows. XCTest's `typeKey` sends Tab (HID 43) and the arrows as
  real key presses. About a second after each key, though, focus drops to nil, and
  the next `typeKey` restores it before its key arrives. The simulator's hardware
  keyboard also detached, so the software keyboard appeared.
- **Where Tab went.** In each of four portrait runs, with or without the link alert,
  the first Tab focused the folder's search field beneath the library overlay.
  Arrows were then declined because a text field was being edited. XCTest never
  moved focus from that field into the library. Return through `typeText("\n")` did
  not end editing, and a second Tab left focus in the field.
- **Router timing.** The router counts a focus move as made by Tab only if the focus
  update arrives within one second of the Tab. Real Tab presses produced focus
  updates after 1.48 s, 2.07 s and 0.75 s, so two of the three moves were counted as
  focus the system restored. A Tab-counted move is also forgotten when focus
  passes through nil, and focus restored afterwards without Tab doesn't count again.
  Either path would produce the reported symptom if the focused item were in the
  library. In these runs the focused item was always the search field, whose own
  check declined the arrows.

Hardware-key injection was then tried with Iris's approval, using the SimulatorKit
`SimDeviceLegacyHIDClient` route that PR #66 had used. Its messages were accepted
without error but never reached the simulator: neither the app's log nor
`backboardd` saw them. That held after a reboot, with the hardware keyboard enabled
through `SimDevice setHardwareKeyboardEnabled:keyboardType:error:`, after an XCTest
key press had run on that boot, after a touch, and with the T3 Device panel closed.
Calling `resetHIDSession` left the client with `machPortNotConnected`. The message
builder still takes the HID usage and direction that the PR #66 tool passed. Sending
Tab and the arrows as one synthesized XCTest event record didn't help either. Only
the first key of each record arrived, and the Tab's key-up never did.

The existing `testArrowKeysSelectFilteredRowsAndSubfolderSearchResults` passed on the
same build (87 s), with the diagnostic hooks compiled in.

The cause of the reported run therefore remains unproven, and the keyboard router
was not changed. Confirming it needs a working hardware-key path on a simulator, or
a physical iPad with a keyboard, with the diagnostic log through the Offline Files
step. Diagnostic logs, screenshots and xcresults are outside the checkout in
`/private/tmp/remotefiles-kbfocus/` (`diag1b`, `diag2`, `diag3`, `diag4`, `diag6`,
`warmup` and `diag5-runner-crash.ips`, the crash of an earlier record attempt).

## 9 November 2026: unresolved control-input and playback causes

This follow-up starts at `5a23f69`, after #101 and #102. The earlier switch and playback
changes in #81 are mitigations, not established root-cause fixes. Green subsequent
runs do not establish why UIKit ignored a touch or which AVPlayer the old test held.

**Hosted evidence refreshed.** [#101's main run 42526282580](https://github.com/eyeb0l/RemoteFiles/actions/runs/42526282580)
and [#102's PR run 42527516008](https://github.com/eyeb0l/RemoteFiles/actions/runs/42527516008)
both passed the browse/read/refresh, keyboard-shortcuts, automatic-index and PDF/OCR
journeys. Their retained `simulator-ui.log` files contain no `UI SWITCH` rescue lines.
[#102's main run 42538381333](https://github.com/eyeb0l/RemoteFiles/actions/runs/42538381333)
passed Repository checks, both quick lanes and CI gate; its UI job was skipped, not
another execution of those journeys. Its core artifact records
`testMediaViewStopsWhenAppBackgrounds` passing in 0.131 seconds. The offline-reader Back
and offline-folder test fixes in #101 are separate from these four investigations;
the old `InvalidTransition` message remains untraced.

**Switches.** The earlier trace in [Switch touches that do nothing](#switch-touches-that-do-nothing)
establishes delivery to an enabled UISwitch without its long-press recognizer beginning;
it does not establish why. The current automatic-index binding updates its local
Boolean synchronously before starting persistence work; OCR uses a direct state binding.
Neither explains a touch that never reaches either setter. `pressSwitch`'s existing
hold/repeat remains a mitigation for those index journeys, not a touch-delivery fix or
evidence about a physical finger. There is no basis to apply that repeat to unrelated
controls.

**Source-mode tap.** The [#84 comment](https://github.com/eyeb0l/RemoteFiles/pull/84#issuecomment-6694488824)
explicitly distinguishes an observation (Rendered stayed selected) from a theory
(a dropped tap under load). The original failing UI artifact of
[42274841878, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/42274841878/attempts/1)
was retained again. Its synthesized-event attachment puts the touch at
`(243.419, 822.664)`, inside Source's final accessibility frame
`{{201, 798.7}, {85, 48}}`. The recording still shows Rendered selected after the tap.
This weakens a simple wrong-coordinate explanation, but neither attachment records
the view receiving the touch or its recognizer states. The screenshot taken before
the tap still shows the document skeleton, although the rendered scroll container
already exists. A container's existence therefore does not prove that the whole
reader has finished presenting. That is not, by itself, proof that a readiness gate
would fix this tap. No retry or timeout increase follows from these artifacts.

**Playback.** The retained core artifact of
[42004987008, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/42004987008/attempts/1)
confirms the immediate `rate == 0` assertion failed with 1 after the wait for an
empty current item. It does not capture player identity or the sequence of `play`,
`pause` and item removal. The existing mounted-player/item gate and final-state wait
cover the two proposed races; they do not distinguish them. #78's cancellation-error
mapping is a different, resolved issue.

**Liquid Glass idle waits.** [#66's description](https://github.com/eyeb0l/RemoteFiles/pull/66)
reports the endless lens animation on the reading-mode segmented control after Find
closes, including reproduction on then-unmodified main. That report does not identify
the animation key, its owner, the triggering transition or whether XCTest alone
misclassified it as non-idle. It must not be conflated with the first-key routing or
portrait iPad focus investigations.

**Local baseline.** On the reserved iPhone Air simulator (`6264A288`, iOS 27.2), the
unchanged test behaviour passed 17 PlaybackTests (13.312 seconds, no failures or
skips), then the four named UI methods (355.155 seconds, no failures or skips).
The background method took 0.142 seconds. Browse/read/refresh took 37.937 seconds,
keyboard shortcuts 85.762, PDF/OCR 105.788 and automatic indexing 125.668.
There were no `UI SWITCH`, `PLAYBACK MOUNT` or `PLAYBACK BACKGROUND` failure lines.
This is one focused local execution, not a rate estimate or a physical-device check.

**Bounded diagnostic pass.** Temporary `UIWindow.sendEvent`/recognizer logging and a
two-second layer-animation sampler were then installed only in this checkout's demo
app. Six additional Source/Rendered round trips each required the requested content
to appear; no failed selection was retried. The OCR journey measured twelve 0.2-second
presses separately before performing its original assertions. All twelve changed the
switch value. The touch timestamps give 0.216667 seconds for each, delivery reached an
enabled UISwitch, and the observed 0.01-second long-press recognizer entered its begun
state. This provides a successful trace for comparison, not an ignored-touch cause;
instrumentation can itself affect scheduling.

The instrumented browse, keyboard and OCR methods passed in 75.732, 81.147 and
134.720 seconds respectively (3 tests, 291.598 seconds, no failures or skips).
The sampler found `_UILiquidLensView.punchout.matchPosition` and `CASDFElementLayer`
`match-*` animations with `duration=inf`, `removed=false`, while XCTest repeatedly
completed idle waits and mode changes. An infinite lens/matching animation's presence
alone is therefore not a sufficient signature for #66's stall. The stall itself did
not recur in either keyboard execution, so its specific animation/transition cause
remains unresolved. No UIKit animation was removed or modified.

The diagnostic patch, raw `touch-animation.log` and `focused-probe.xcresult` were
retained; the temporary app/test edits were removed and the original app binary was
restored to the reserved simulator. No code fix is justified by these passing probes.

Original failing and recent passing logs, xcresults and extracted Source attachments
are retained locally under `/private/tmp/remotefiles-ci-causes-20261109/`. No hosted
job was retried and no workflow, assertion, timeout or skip policy was changed.

## 9 November 2026: small-screen public-key installation review

The unchanged `VoiceOverChecks.testPublicKeyConfirmationVoiceOverAccountKeyCancelAndResult`
reproduced the iPhone 17e failure before VoiceOver started: after typing the
fixture password, five `app.swipeUp()` gestures did not expose Review Installation.
The recording still showed the form's first sections and the keyboard. Retained
input events put the swipe start at y=522, over the keyboard rather than the form.
The failure was not a disappearing confirmation control or an installation refusal.

The test now drags only inside the exposed form band, below its navigation bar
and above the current keyboard frame. It retains the five-scroll bound and all
confirmation, account/key/fingerprint, Cancel, second-review and result assertions.
No production installation code, test deadline, skip or VoiceOver traversal changed.

On the same signed iPhone 17e simulator, iOS 27.2 / Xcode 27.2, the unchanged
baseline failed (1 method, 147.710 seconds) and the corrected complete journey
passed (1 method, 102.716 seconds, zero failures/skips). These durations are not
a performance comparison: the baseline also logged a 60-second XCTest event-loop
idle notification stall, which this change does not claim to fix. Teardown restored
VoiceOver to its original disabled state. No real server or private key was used.
Logs, recording, input traces and xcresults are retained under
`/private/tmp/remotefiles-geometry-small-screen-ac1a/{baseline-install,install-green}/`.

## 9 November 2026: deferred Markdown geometry after a main-thread stall

The earlier overflow investigation left a visible-line jump under heavy layout
unresolved. A controlled native-region regression now reproduces the deadline
mechanism on current main: capture the visible region, deliberately block the
main thread for 2.1 seconds, then deliver a 62-point geometry change and the
display-link callback. The old callback discarded its anchor before compensating
the change because its wall-clock correction budget had already expired. The
viewport stayed at 1000 instead of 1062, and the visible region moved by 62 points.

The callback now applies that final accumulated delta before retiring the anchor,
without extending its two-second budget or starting another wait. Active touch
tracking, dragging or deceleration takes precedence at expiry. The controlled
regressions require both the correction and its retirement, and verify touch
takeover; the existing deferred-prose, code/table, Source-return and attachment
tests remain unchanged.

The first regression failed before the fix. Afterward all 12
`OverflowViewportTests` passed with zero failures or skips on the signed iPhone
17e simulator, iOS 27.2 / Xcode 27.2. This demonstrates the correction mechanism,
not a physical-device performance improvement or a replay of the historical
loaded-run trace. Before/after logs, xcresults and source evidence are retained
under `/private/tmp/remotefiles-geometry-small-screen-ac1a/geometry-{red,green}/`.

## 9 November 2026: first shortcut after launch

[#75](https://github.com/eyeb0l/RemoteFiles/pull/75) recorded that the first ⌘ shortcut after launch
was dropped "while UIKit lazily builds its menu system", so `testReaderShortcutsDriveAnOfflineCopy`
pressed a ⌘G that did nothing first. Investigated on an iPhone 18 Pro simulator (iOS 27.2) with
XCTest `typeKey`, temporary logging in the app (`sendEvent`, GameController key input, UIKit's
key-command registration) and the simulator's `backboardd` and SpringBoard logs.

**Cause.** Neither the app's responder chain nor its menu caused it. A dropped ⌘F never reached the app process.
`backboardd` sends a ⌘ chord to the deepest process in the keyboard-focus chain (SpringBoard, then
the app) that has registered it. UIKit registers the app's shortcuts only while a hardware keyboard is
attached (`_shouldUpdateSerializableKeyCommandsForResponder:` answered no until then). Each `typeKey`
attaches a new virtual keyboard and sends its keys at once. The app's registration arrived 48 ms after
the chord had been routed, and the lazy menu build was part of that registration. SpringBoard
registers ⌘F, ⌘G and ⇧⌘G, among other edit keys, so it took those and did nothing. Its log reads
`KCMD: match in pid:<SpringBoard> keyboardFocus` and the events end in `SBMainSwitcherWindow`.
⌘R, ⌥⌘U, ⇧⌘J and ⇧⌘. match nothing in SpringBoard and reach the app, even as the
first key. The app's registration outlives XCTest's keyboard, so later chords
reach it. Once that keyboard had attached and gone, later launches started without a registration.
A newly created simulator registered at launch, and its first ⌘F worked, once.

| First chord after launch | Runs | Reached the app |
|---|---|---|
| ⌘F, Offline Files | 6 | 0 |
| ⌘F, connected reader or folder, app not registered at launch | 6 | 0 |
| ⌘F, connected reader, app registered at launch (new simulator) | 1 | 1 |
| ⌘F, connected reader, uninstrumented first run | 1 | 1 |
| ⌘R, ⌥⌘U, ⇧⌘J or ⇧⌘. | 8 | 8 |

**Change.** No app change. The offline test now presses ⌥⌘U first and checks that it acts, so the
first key after launch is covered rather than absorbed. The workspace test keeps ⇧⌘. first.

**Limits.** Simulator only, on two simulators: the first was deleted partway through, so the
later runs used a new one. A physical keyboard attached before launch should be registered before
any key is pressed, and one attached later is registered within about 50 ms, but neither was tested
on a device.

## 8 November 2026: offline reader Back readiness race

Main [run 42513803390, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/42513803390/attempts/1),
job 128832543913, failed
`OfflineReaderLifecycleTests.testLinkedReadersReleaseCoveredLeasesAndReverifyOnBackAndForeground`
at its Back assertion. The diagnostic reported `y=0`, height 3559, and one web view,
still in the window and last in the hierarchy. This weakens the obsolete-view theory in
[Offline reader's Back position](#offline-readers-back-position). The subsequent
`InvalidTransition { phase: idle targetPhase: failed(deinit) }` remains untraced.

A diagnostic-only local run on unchanged `f8a73c2` behaviour passed the journey, but
logged hop 7 returning from `reader()` before that renderer's restoration callback.
The helper checked the DOM title, native content height and absence of an animating
`UIActivityIndicatorView`. `LoadingPlaceholder` initially displays skeleton lines;
it adds a spinner only after 1.5 seconds. That placeholder replaced the immediate
spinner in `2ce971d` (#80) on 5 November, before the #82 failure. A rendered document can therefore satisfy
those checks before the Markdown coordinator applies its saved offset and starts
recording scrolls. Setting the test's initial 500-point offset during that interval
leaves the route's recorded position at zero, and restoration replaces the premature
offset with zero. Back subsequently restores that recorded zero correctly.

The helper now requires an attached web view whose actual Markdown coordinator has
finished restoration and enabled scroll recording. It rechecks readiness after the
asynchronous title lookup. The original 500-point Back assertion, twelve linked
readers, lease limits and corruption check remain. A controlled renderer fixture
holds render completion after the DOM is laid out, so the readiness regression does
not depend on host load or a longer wait. Production lifecycle and restoration code
are unchanged. The archived CI run has no coordinator trace, so the attribution of
that particular failure to the demonstrated readiness race remains an inference.

On a dedicated iPhone 18 Pro simulator, iOS 27.2 / Xcode 27.2 (27B52), the controlled
regression failed the old readiness check once (one assertion, 16.577 seconds).
With the check fixed, the original twelve-link lifecycle test passed in 32.106 seconds
and the controlled regression passed in 2.408 seconds: **2 tests, 0 failures, 0 skips**.
The controlled fixture also confirms that a premature native offset of 500 is not
recorded, is restored to zero at completion, and is recorded as 500 once ready.
No production file, dependency pin, test deadline or allowed skip changed. Both
`python3 -B scripts/generate-project.py` and `git diff --check` passed.
Logs, before/after xcresults, the diagnostic baseline trace and exact commands are
retained in `/private/tmp/remotefiles-offline-back-fa81c951/`.

## 8 November 2026: deterministic offline-folder overlap assertions

The supplied failure from [main run 42513803390, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/42513803390/attempts/1),
`macos-openssh` job `128832543907`, reported a peak of 15 instead of 16 in
`OfflineFolderConcurrencyTests.testOverlappingFilesCommitInWalkOrderWithinTheWindow`
on `f8a73c2934c5d99e1da9c1abf6227b036e107730`; the unchanged retry passed.
Its 0–18 ms fixture delays could expire before every scheduled transfer started.
The pool-bound test used the same mechanism with 20 ms delays, and the byte/count-limit
cases also asserted overlap without ensuring the transfers stayed active together.

The fixture now gates transfers until the expected set has started, then acknowledges
each controlled completion. The window and pool tests finish files in a specified
reverse order while retaining exact peak, pool-bound, saved-order and byte assertions.
The byte/count cases hold their first two transfers until both start. Teardown releases
every gate before draining cancelled work; the existing cancellation-ignoring transport
checks remain. No production scheduling, sleeps, retries or timeout increases are added.

The locked-version portable focused suite passed all 15 methods with no failures or
skips. Isolated scheduling mutations failed for serial execution, a 17-file window,
an unchecked read pool and commits made in completion order; the restored suite passed.

## 8 November 2026: complete iPad workspace journey

On unchanged `main` at `f8a73c2`, the complete
`RemoteFilesUITests/testAdaptiveWorkspaceKeepsLibraryFolderAndReaderOnIPad`
failed at “Opening a preview keeps its folder visible”. A diagnostic run with
all assertions enabled reproduced it. Screenshots show the library, folder and
reader still tiled: the tapped Latest report row was at the bottom of the
folder, where opening the first reader adds a bottom toolbar shared by the
content/detail columns and covers that row. The list's accessibility frame still
covers the whole column, including the toolbar area, so being inside that frame
alone did not keep the row hittable.

The test now scrolls its selected row into the middle half of the folder viewport
before opening the first preview. All original assertions, deadlines and later
navigation steps remain enabled; no production layout change was needed. The
complete method passed (1 test, 0 failures, 0 skips, 233.804 seconds) on a dedicated
local iPad Pro 11-inch (M5), iOS 27.2, Xcode 27.2 (27B52), with ad-hoc signing and
locked package resolution. The passing run separately reported an app event-loop
idle notification stall; its retained app sample was waiting in the main run loop.
No timeout or idle-wait setting was changed.

Local evidence is outside the checkout at
`/private/tmp/remotefiles-audit-4317/`: `workspace-baseline.xcresult`,
`workspace-diagnostic.xcresult`, `workspace-fixed.xcresult`, matching logs,
exported screenshots/recording and process samples. The narrower VoiceOver check
from PR #91 was not used as proof of this journey, and no VoiceOver lane was run.

The PR #66 portrait library-overlay/alert/Tab report remains unresolved. The
production callers and focus router were inspected, but T3 discovery omitted the
new local iPad even though `simctl` marked it available. `device_open` returned
“No device E3ECD011-1FB1-4ECA-A13A-23D25096B7A6 on 'This machine'”; following its
advice to refresh discovery and opening again produced the same error. Interactive
device work stopped there. There is no new real-input or physical-keyboard evidence,
and the keyboard router was not changed on an unproved hypothesis. Physical iPad
touch/gesture feel, hardware keys and real window resizing remain untested.

## 7 November 2026: folder-row reader landing

The demo Markdown journey failed on PR #89's [run 42404712919, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/42404712919/attempts/1)
and passed on rerun. Its supplied log started on the old `Weekly review.md` folder row,
then read `Find in Document`. This investigation reproduced the app failure on unchanged
`main` at `b9bdcd1`, independently of that PR's row-button implementation. The earlier
`616a7a3` results supplied with the report were not rerun here.

**Initial-focus diagnostic.** Eight fresh app launches of `VoiceOverChecks.testFolderRowReaderLanding`
on iPhone 17 `98EBE9C6-A089-4506-B4F7-B6EC6EE19885`, iOS 27.2, Xcode 27.2 (27B52),
Debug and ad-hoc signing gave **6/8 failures of an initial-focus assertion**. Each invocation used
`scripts/test-voiceover.sh` with the same derived-data directory. Production code was
unchanged; the fixture recorded actual focus and asserted the landing. The row was staged
near the bottom in touch mode, then focused and double-tapped with VoiceOver enabled.

| Baseline opening | Initial destination | Settled destination / result |
|---|---|---|
| 1 | Source | Bad |
| 2 | No destination focus event within 30 s | Bad; recording confirms the reader loaded |
| 3 | Back | Back; first content heading reached |
| 4 | Source | Bad |
| 5 | Reading document… | Source; bad |
| 6 | Back | Back; first content heading reached |
| 7 | Source | Bad |
| 8 | No destination focus event within 30 s | Bad; recording confirms the reader loaded |

The focus log placed the row at y=788 and Source at about y=799. In opening 5,
Source followed the placeholder by 1.3 s. These observations are consistent with spatial
relocation; they do not establish VoiceOver's internal selection algorithm. Speech was
not used to classify the landing. The separate table traversal failure was outside this
focused comparison.

**Matched completed-hand-off comparison.** A fresh set of eight openings on unchanged
`b9bdcd1`, followed by eight valid openings on the fix, used the same iPhone 17, runtime,
Debug configuration, signed fixture scheme, derived-data directory and landing assertion.
The assertion was byte-for-byte identical between these two cohorts and only observed
focus until the hand-off; it did not send gestures to repair a bad landing.

| Build | Completed at the top and reached the first content heading | Persistent wrong landing |
|---|---|---|
| Main, `b9bdcd1` | 2/8 | 6/8: four Source, one Rendered, one with no destination focus event |
| Fix | 8/8 | 0/8 |

The no-event failure's recording confirms the reader had loaded. Five of the eight valid
fix openings briefly focused Source or Rendered before the title. With no intervening
gesture, the app moved focus to the title within **0.86 s** in all five, and it stayed there
through loading. This is evidence that the persistent focus loss is corrected; it is not a
claim that VoiceOver never has an intermediate toolbar cursor during navigation. Main's
bottom-control failures never completed that hand-off within the 30-second bound.

The matching artefacts are `baseline-settled-1` through `8` and `fixed-settled-1`, `2`, `3`,
`4`, `6`, `7`, `8`, `9`, under the retained output directory below. There were nine fix
attempts for eight valid activations; the excluded pre-double-tap setup failure is described
below. `comparison.json` records each initial, landing and settled event, the heading
assertion, and the matching assertion hash. Earlier probes are separate from these rates.

**Cause and rejected approaches.** The row or loading placeholder disappears without a
stable, explicit destination target for rendered Markdown. The existing delayed
`screenChanged` post had a first-line target only for bounded source; rendered documents
received a nil target. It therefore still left VoiceOver to choose a destination. A
SwiftUI title with `accessibilityDefaultFocus` and an `onAppear` focus request still
landed on Source. A `viewDidAppear` callback with the SwiftUI toolbar focus binding also
failed: temporary logging confirmed the callback ran with its view attached, but there
was no title focus event. One natural Back landing in that variant was not counted as
proof. Longer speech waits were not an app fix.

Moving the concrete target post earlier, to `viewIsAppearing`, also failed: a trial stayed
on Source after the placeholder disappeared. Waiting until completed appearance was retained.
One of four later probes briefly focused Source, then the native title 0.8 s later. The
completed hand-off and first cursor event are therefore measured separately, rather than
claiming there can be no intermediate cursor during navigation.

**Fix.** The principal title is a native header label that remains mounted while the
placeholder becomes content. A per-reader hand-off waits for UIKit appearance completion
and for that label to have a window and non-empty bounds, then posts `screenChanged`
with the label itself. Both readiness orders are handled, with weak view references and
an active-reader check. Disappearance closes the appearance gate, and the decision is
consumed once, including when VoiceOver is off, so later layout or enabling VoiceOver
does not pull focus back to the title. There is no new delay or retry window. Bounded
source retains its existing first-line/highlighting watch, with posts only when a concrete
first-line target exists; rendered content no longer sends the delayed nil-target post.

**Regression.** The full demo journey and the focused row checks record the initial cursor,
require the hand-off to reach the top, and assert settled focus before any traversal. Merely
leaving the row is insufficient. A navigation cursor can briefly visit Source before the
app's targeted post is delivered, so the matched completed-hand-off comparison is separate
from the initial-focus diagnostic above. The focused Markdown check then requires an actual
focus event for the first content heading; speech can omit it even when focus reaches it. An image-file row check exercises the production
reader too; the existing inline image viewer journey is separate. Touch staging explicitly
disables VoiceOver where needed, and teardown restores its original state. The iPad
check waits for a real folder row before scrolling, because its first cold attempt stalled
on a blank folder before any reader existed, exceeded the execution allowance, and was
interrupted. The retained sample was in SwiftUI/CoreText font and symbol resolution;
that sample does not prove a precise cause for the stall. A subsequent workspace check
reached the title and content with the folder retained. No CoreSimulator restart was used.

**Other journeys and speech synchronisation.** The scoped regression batch passed the
full Markdown journey (including table traversal, mode changes, Refresh and Back), slow
JSON, the image-file row and image-viewer failure/retry/share/return. Its JSON/SVG method
passed JSON but reported that SVG stayed on the old row. A diagnostic repeat established
that the native SVG title had actually received focus while `currentSpeech()` kept the
row's phrase for 30 s. The recording also showed the rendered SVG. This was a false focus
failure in the speech-based helper, not a missing title hand-off.

The JSON/SVG and slow-load calls now use their existing focus recorder to wait for departure
from the row/reading placeholder. Their existing preview speech, first-line, image and
read-only assertions remain intact. With temporary production logging removed, the combined
JSON/SVG journey passed in `json-svg-confirmation` (134.176 s). The full focus log is also
printed on failure, so a speech/focus disagreement remains diagnosable. The production
reader checksum is unchanged from the matched comparison. The slow-load check also passed
with that helper in `slow-confirmation` (40.366 s). These local checks continued into
8 November; they do not constitute hosted iOS 27.0 or physical-device evidence.

The final iPad Pro 11-inch (M5), iOS 27.2 workspace check, `ipad-final`, passed
`testFolderRowReaderLanding` in 146.720 s with the final app and fixture code. Its first
destination and settled focus were the native title heading. Forward traversal reached
`A little closer to home`, and the folder remained alongside the reader. Across the
iPad investigation there were two passes and one interrupted cold-folder setup attempt;
the interrupted attempt never opened a reader. Only one simulator was used at a time,
and the final simulator was shut down after restoring its original VoiceOver state.

![iPad workspace after forward traversal from the reader title](screenshots/voiceover-reader-landing-ipad.png)

One matched-fix attempt, `fixed-settled-5`, failed in the existing `open` helper before
its landing observation: the first tap had already opened the reader, so the named row
no longer existed for the intended double-tap. The retained issue hierarchy shows the
reader's navigation bar and rendered document at that point. This is consistent with the
known VoiceOver-enable/touch-interception setup race; its precise cause was not proved.
It is excluded from the focus rate and replaced by one additional valid activation, with
both attempt results retained. No app failure after a valid activation is excluded.

Exploratory full-demo attempts that misclassified Back's actual `Projects` label, or
failed on stale SpringBoard speech before opening a file, are excluded from the rates.
So are the failed candidates and the instrumented native-title trial. Temporary production
logging was removed. Local logs and xcresults are retained under
`/private/tmp/remotefiles-reader-landing-20261107/`; no physical device, real server or
new hosted CI run has been used for this investigation.

PR #91's first [hosted run 42429957070](https://github.com/eyeb0l/RemoteFiles/actions/runs/42429957070)
failed Repository checks before the Mac lanes ran. The runner regression
`test_voiceover_builds_its_generated_targets_in_the_real_project_and_shared_caches`
still expected nine VoiceOver methods; the two new row checks make eleven. The same
`11 != 9` failure reproduced locally. Its expected count was updated to eleven,
preserving the exact source-inventory comparison and no-skips assertion. CI gate
correctly failed because Repository checks had failed before producing lane selections;
there was no independent gate defect. The complete 145-test Python repository suite
then passed locally. The fix is a new commit and CI run, not a retry of that failed run.

## 7 November 2026: rejected offline transfer races the next folder save

PR #84's [run 42335596504, attempt 1](https://github.com/eyeb0l/RemoteFiles/actions/runs/42335596504/attempts/1)
reported `OfflineFileError.busy` in
`SFTPIntegrationTests.testExplicitTransfersOutsideTheStartingFolderStayWithinTheChosenItem`,
at `pinFolder`'s occupied-slot guard. The
[initial diagnosis](https://github.com/eyeb0l/RemoteFiles/pull/84#issuecomment-6701946374)
identified a possible race between a rejected `pin` and the following `pinFolder`.

**Reproduction.** A temporary two-second delay before `worker.cancelAndDrain()` in
`pin`'s unstructured error-drain task reproduced `busy` at that guard in the unchanged
test against the local OpenSSH fixture (one test, one unexpected failure). The store
intentionally keeps its slot until the drain calls `finish`; throwing the boundary
error does not mean another transfer can start.

**Fix and validation.** The test supplies an explicit operation ID for the rejected
`pin`, then joins `waitForCancelledTransfer` with that ID before calling `pinFolder`.
The drain is installed before `pin` throws, and the join returns after `finish` has
released the slot, or immediately if that operation has already finished. The same
test passed with the two-second delay retained. The delay was then removed; no
production behaviour or timeout changed. With the delay removed,
`scripts/test-openssh.sh swift test --filter SFTPIntegrationTests` passed all 45 tests
with no skips, including the changed method; `git diff --check` also passed. No full
local lane or simulator tests were run. An audit of other rejected `pin` and
`pinFolder` test sequences found no other instance requiring the same fix: they
already drain, reject before acquiring a slot, or deliberately assert `busy`.

## 5 November 2026: nightly VoiceOver and playback failures

Nightly run [42004987008](https://github.com/eyeb0l/RemoteFiles/actions/runs/42004987008) on
`2ce971d` failed all three attempts, for two different reasons:

| Attempt | Failure |
|---|---|
| 1 | `testMediaViewStopsWhenAppBackgrounds` in simulator-core, so the acceptance lanes were skipped |
| 2, 3 | `testLongJSONAndSVGHaveReadOnlyVoiceOverPreviews`, at the assertion that speech reaches the image |

Attempts 2 and 3 took the same traversal, so this was not a one-off, and a rerun was only a second
try at a race. The push run of the same commit,
[41996288670](https://github.com/eyeb0l/RemoteFiles/actions/runs/41996288670), had passed it.

### SVG placeholder focus

**Cause.** The journey swiped before VoiceOver had left a placeholder that was going away. Focus
either starts at Back, and traversal reaches the image, or lands on `Preparing image…`, where the
result depends on about a second:

| Run | Focus after opening | Speech when traversal starts | Traversal |
|---|---|---|---|
| PR #80's last run, passed | `Projects` Back | Back | Title, Save, Actions, the image, `Find in Source` |
| Push run of `2ce971d`, passed | `Preparing image…` | The image | `Find in Source`, `Rendered`, `Source` |
| Nightly attempts 2 and 3, failed | `Preparing image…` | `Preparing image…` | `Find in Source`, `Rendered`, `Source` |

The two runs that landed on the placeholder differ only in whether VoiceOver had moved to the image
before the first swipe. The journey read speech as soon as its own wait ended. That wait looked for
an activity indicator, which proved nothing about focus, and it could not look for the image, because
that element exists, hidden from VoiceOver, throughout the load. The placeholder comes after the web
view in the view order, which may be why a swipe from it goes past the image; no run tested that.

**Reproduction.** On a dedicated iOS 27.2 simulator, a temporary test paused each new WebKit content
process for 7 seconds, moved focus to the placeholder and swiped as soon as the placeholder went. It
gave the nightly traversal, `Preparing image…` then `Find in Source`, with no focus notification for
the web view. The two other runs of that variant stopped earlier, as the next paragraph explains. Adding
only the wait below gave `Rendered SVG image` as the current speech in 4 of 4 runs, and the focus
log recorded `WKWebView` straight after the placeholder. So VoiceOver does move to the image by
itself, and this is not the fast-load bug in [Fast-load focus](#fast-load-focus).

**Fix.** The journey waits for `Preparing image…` to go, then for the focus log to be quiet and no
longer on the placeholder, and prints that log. `open(_:_:)` also waits past `VoiceOver on`, the
first phrase on iOS 27.2: a tap before anything in the app has focus acts as an ordinary tap, and two
of the local runs above failed that way. iOS 27.0, which CI uses, says something else first, so this
does not affect CI today.

**iOS 27.0.** The fix's own job,
[42048542312](https://github.com/eyeb0l/RemoteFiles/actions/runs/42048542312), landed on the
placeholder. Its focus log went from `Preparing image…` to `WKWebView` about five seconds later,
speech started on the image, and the method took 107 seconds. With the push run above, that makes two
iOS 27.0 runs in which VoiceOver moved to the image by itself.

**Limits.** A VoiceOver user who swipes in the moment the image replaces the placeholder can still
skip it, and has to swipe back. The app was not changed: a screen change naming the image would not
close that moment, and it would interrupt someone who has already moved on. Moving the placeholder
ahead of the web view in accessibility order was not tried. Locally the journey usually lands on Back,
so staging focus needed the temporary test. Later nightly `VO FOCUS LOG` lines show which path each
run took. No VoiceOver journey covers the HTML placeholder, and the demo reader journey, which reads
Markdown, wasn't measured for this.

### Playback background rate

`testMediaViewStopsWhenAppBackgrounds` failed with a rate of 1 on an already empty player in four
runs from 3 to 5 November (41556774386, 41681318140, 41853063475 and this one), each on a first
attempt, and passed on rerun.

**Cause not established.** It did not reproduce locally in 40 iterations on an idle simulator or
300 with 24 busy processes (load about 170), with the rate 0 every time the item was gone. An
`AVPlayer` with no item reports a rate of 1 straight after `play()`, in all 3 local checks. That
would explain the failure if the controller still held a player that had already been stopped, since
the test's `play()` would come after the only `pause()`. No CI log shows which player it held.

**Fix.** The test waits for a player that still has an item before playing, and then for an empty
player with a rate of 0, so a rate that only arrives late passes too. A player that keeps playing
still fails, after 10 seconds, and prints its state. If this recurs, those lines say which it was.

### Switch touches that do nothing

`testSavedSearchIndexUpdatesAutomaticallyWhenItsFolderOpens` failed twice more after the changes in
[Saved-index automatic switch](#saved-index-automatic-switch) (41757810352 and 41970406757), and
`testSavedPDFAndOCRIndexPersistsRecognizedContents` failed on the same kind of wait on 3 November
(41568670077). That section left open why the touch was lost. It reproduces locally on iOS 27.2, often
enough to measure.

| Touch | Journey | Result |
|---|---|---|
| XCTest tap | Update Automatically | First tap ignored in 5 of 15 iterations, plus one run that ignored two taps in a row |
| `press(forDuration: 0.2)` | Update Automatically | 0 of 8 |
| `press(forDuration: 0.2)` | OCR | 3 of 12 |
| `press(forDuration: 0.5)` and a repeat | All three switch journeys, 6 runs each | All passed; OCR ignored 2 first presses and the repeat worked |

**What is established.** With every touch logged in a temporary `UIWindow.sendEvent` hook, the touch
reached the real `UISwitch`, which was enabled, and the binding did not fire. At touch-up in an
ignored press, the switch's long-press recognizer had not begun; in a press that worked, it had. So
this is not a missed target or a moving row, and the app's binding and saved state are not involved.

**What is not.** Why the recognizer doesn't begin. Length does not explain it. An ignored tap lasted
27.5 ms where working ones lasted 46 to 86 ms, which looked like the answer, but every 0.2-second
press had the same 217 ms by its touch timestamps and one was still ignored. The app received that
one's two events 127 ms apart while another worked at 57 ms, and an ignored 0.5-second press arrived
558 ms apart. The switches sit in a sheet's scrolling list, which adds gesture recognizers of its own.
It was not tested with a finger or on a device, so whether a person can ever hit this is unknown.

**Fix.** `pressSwitch` holds for half a second, waits 10 seconds for the value to change and presses
again, up to three times, printing `UI SWITCH <name> ignored press <n>`. This reverses that section's
choice not to retry, because the journeys test index behaviour rather than touch delivery, and a
switch that never turns still fails. The binding sets the value at once, so a repeat should not undo
a press that worked, unless the main thread stalls for more than 10 seconds. The jump-host journey
shares the helper. The Local Network switch in the Settings app keeps its own handling. `UI SWITCH`
lines in the UI lane's log show how often this happens on iOS 27.0: the fix's own job had none, which
is one run.

### First line not reached

The push run of the merge, [42073908510](https://github.com/eyeb0l/RemoteFiles/actions/runs/42073908510)
on `58d08e1`, failed `testLongJSONAndSVGHaveReadOnlyVoiceOverPreviews` at its first-line assertion, before
the SVG half. The VoiceOver job only ran because that PR changed its fixtures. It is the same journey as
above but a different defect, this one in the app:

| Run | Focus after opening | Then |
|---|---|---|
| 41902107255, 42048542312, 42061912014, passed | `{` | Reads on |
| 41996288670 and attempt 3 of 42004987008 | `Reading document…`, Back | `{` under a second later |
| Attempt 2 of 42004987008 | `Reading document…`, `"prompt"` | `{` 0.9 s later |
| 42073908510, failed | `Reading document…`, `"prompt"` | Nothing for 5.4 s; swipes then read `"ready"`, `}`, `Find in Document` |

**Cause.** The reader named line 1 and never checked that VoiceOver went there. [Fast-load
focus](#fast-load-focus) recorded the return from `"prompt"` as a limit, and it was treated as reliable;
when nothing sends VoiceOver back, a VoiceOver user starts on the third line. What is not established is
why nothing did in that run: the CI log has no record of the reader's posts, and a local run could not
catch it. Ten runs of the journey under 24 CPU burners gave 5 passes, 2 of which returned from `"prompt"`,
and 5 failures in VoiceOver's start or the row's tap, before the reader.

One guess was tested and dropped: VoiceOver scrolling on landing does not defeat the at-the-top check. Five
seconds after landing the reader was still at offset 0 on iOS 27.2, and 1.4 seconds after on 27.0, and a post
still returned focus to `{`. Another is not excluded. A post can go out with no target, because a text view's
elements can be unavailable when the document first appears. At low load the post after colours followed
within a second, but the failed run was far busier, with a load of about 260, and colours arriving after its
swipes would fit its log.

**Reproduction.** Temporarily dropping the posts gave the failed run's exact traversal: 1 of 6 iterations
on iOS 27.2, where 2 of the others went to Back. Back skips nothing, so it needs no correction.

**Fix.** After posting, the reader polls where VoiceOver is, until it reaches line 1 or 6 seconds have
passed since the document arrived. If it stays on another line for 1.25 seconds, longer than the 0.8 to 1.0 s of VoiceOver's own returns, the reader
names line 1 again, up to twice. It stops once focus reaches a different line, since a person chose that, and
posts nothing at a saved position. `VoiceOverLandingWatch` holds the decision and has unit tests. The journeys'
settle wait goes from 4 to 6 seconds of quiet, because a second correction would land about 3.9 seconds after
the landing, close to the old bound. Six seconds of quiet after a landing also outlasts the window, so correcting
that landing cannot start during traversal. It adds about 2 seconds to each of the 3 uses.

| Proof | Result |
|---|---|
| Posts dropped, with the watch, iOS 27.2 | `"prompt"`, corrected, `{`, then reads on |
| Posts dropped, with the watch, iOS 27.0, run [42096064380](https://github.com/eyeb0l/RemoteFiles/actions/runs/42096064380) | The same, in `testFocusStartsAtTheTopOfADocumentThatLoadsSlowly`: `{` 2.3 s after `"prompt"`. The VoiceOver lane passed |
| Real code, iOS 27.2 | JSON half 9 of 9; whole journey 8 of 9; slow journey 4 of 4 that launched. The last 2 runs of each came before the watch's window moved to arrival |

The real JSON journey's SVG half failed once, in `VoiceOverFocusNotMoved` with speech on `Reading document…`
for 30 s, while the Mac was still recovering from the burners. The watch does not run for SVG, and the 5 runs
after the load fell passed. This error is not new: 3 retained runs of the #80 branch, 41952808251, 41961676643
and 41970406757, have it with focus on the row. None of the 18 retained `main` and fix-branch logs has it.

**Limits.** This corrects a landing rather than preventing it, so a reader can hear about 2.3 seconds of
`"prompt"` first, or about 4 if a correction is lost. Someone who means to stay on a line they reached without
passing line 1, such as the line VoiceOver landed on or `}` after a swipe back from the bottom bar, is sent to
line 1 after 1.25 seconds if that falls within the window. The watch covers every source-mode
document, and landings have only been seen on the JSON sample. Colours replace the elements, so a focused
element from before them may not count as a line, and the watch would not correct it; that is safe for the reader. The
natural landing has no committed test, because staging it needs a hook in the app. App-only PRs do not select
the VoiceOver job, so a change like this first meets it on `main`'s nightly unless the `full-acceptance` label is
used. No physical device was tested.

### Offline reader's Back position

This fix's own run, [42104593398](https://github.com/eyeb0l/RemoteFiles/actions/runs/42104593398), failed
`testLinkedReadersReleaseCoveredLeasesAndReverifyOnBackAndForeground` in simulator-core when going Back: the
offset did not come within 5 points of 500 in 15 seconds. XCTest also reported `InvalidTransition { phase: idle
targetPhase: failed(deinit) }`, which appears nowhere in this repository and which nobody traced. The landing
watch returns at once with VoiceOver off, and this test's readers are web views, so it does not run here. This is
the first such failure in the last 100 runs, which go back to 1 November. An earlier one at this step was fixed in
#52; see [Console back-pressure and readiness fixes](#console-back-pressure-and-readiness-fixes).

The cause is unknown. The wait ran at a load of 209 to 232, with a lane peak of about 237. A new web view was
very probably created, because the log reaches the next WebKit session number, but it behaved differently: four
passing runs log 9 `cannot add handler` lines after hop 12, three per web view, while this one logs 3 and then
none during the wait. `reader()` still returned, and it matches on the title alone, which is the same for hop 12's
route and the first. So a lost position and a test watching the wrong view both fit.

It did not reproduce. All 19 local runs that reached this step restored `y=500` within 0.1 s: 11 near idle and
8 under 16 CPU burners, far below that load. Under those burners the other 2 of 10 timed out at earlier steps, on
the 15-second waits of a hop, so the test is fragile under load. One near-idle run failed its cold first render
instead. A failure now prints the offset, content height and whether that web view is still the window's last, and
no limit changes until one shows what it should be.

### Performance

No lane changed. The stability of the first attempt is the larger saving: attempt 1's failure cost 25
minutes and skipped every acceptance lane. In this run simulator-core spent 8 minutes of its 24 in
`simulator-settle`, against 6.5 minutes of tests, and VoiceOver spent 5 to 7 of its 22 to 24. Medians
over the last 70 runs are 4 minutes for macos-openssh, 20 for simulator-core, 25 for VoiceOver, 51 for the
UI journeys when they run and 3 for the Release compile. The settle bound stays as [Runner load and post-boot
settling](#runner-load-and-post-boot-settling) left it, because this run adds no comparison of load
against failures.

## 4 November 2026: playback preparation cancellation

[Run 41837893351](https://github.com/eyeb0l/RemoteFiles/actions/runs/41837893351)
failed `PlaybackTests/testStopDuringPreparationCannotPublishAPlayer` at its
error-type assertion, after 2.876 seconds; the player remained nil. The older
[run 40965184249](https://github.com/eyeb0l/RemoteFiles/actions/runs/40965184249)
failed the same assertion. Neither artifact/log records the thrown error itself.
A native macOS AVFoundation probe using the bundled MP4 waited for the playable
property to enter `.loading`, then cancelled its task. `asset.cancelLoading()`
caused `asset.load(.isPlayable)` to throw `AVError.operationCancelled` (-11878),
not Swift's `CancellationError`. Preparation mapped this to `.unplayable`.

Preparation now checks task cancellation before reporting playable-load failure,
including a load that returns false. It also checks cancellation when detached
file setup throws; that task runs independently of its caller. Deterministic
regressions hold the playable load at a continuation until stop/cancellation,
then return a framework error or false, and exercise a cancelled missing-file
request. The production loader remains AVFoundation. No timeout is shortened.
Both `RemoteMediaView` and the offline reader suppress errors from cancelled
load tasks, so this investigation did not establish a user-visible codec banner
from cancellation.

Native before/after probes confirmed that the new checks return
`CancellationError` for both the AVFoundation loading error and a detached
filesystem failure. Original and fixed iOS test bundles compiled with Xcode
27.2 for arm64 and x86_64. Local XCTest execution produced no method results:
the dedicated simulator initially lacked process capacity, then its screen hub
failed and Xcode remained in test-host startup until interruption after 537.7
seconds. The shared process limit stayed unchanged and other simulators were
left alone. No local XCTest pass is claimed.

[Run 41853063475](https://github.com/eyeb0l/RemoteFiles/actions/runs/41853063475)
failed `testMediaViewStopsWhenAppBackgrounds`: the current item was removed,
but the retained player's rate was 1 rather than 0. The production background
path calls `stop()`, which pauses the player before removing its item. A native
macOS probe of 100 play/pause/remove-item cycles did not reproduce a nonzero
rate. The CI activities contain only the assertion, without rate-transition
timings. This remains a separate, unconfirmed iOS/AVKit issue; neither its
production behavior nor its test wait is changed by the cancellation fix.

## 4 November 2026: require the selected CI jobs before merging

After the tier redesign in PR #68, a live audit found `main` unprotected: the
branch API returned `protected: false`, the branch-protection endpoint returned
404 `Branch not protected`, rulesets and effective branch rules were empty, and
GraphQL returned no branch-protection rules. The authenticated account had
administration access. This resolves the earlier audit's ambiguous 403 response.

The new Linux **CI gate** runs with `always()` after all other jobs. It requires
repository checks and every explicitly selected lane to succeed; only unselected
lanes may skip. Failures, cancellations, missing results and malformed scope
outputs fail closed. The gate does not build or rerun tests, change the 02:30 UTC
nightly schedule, or expand ordinary PR selection. Changes to its implementation
are CI infrastructure and exercise all lanes under the existing policy.

The installed branch protection requires **Repository checks** and **CI
gate** from GitHub Actions, enforces the requirements for administrators, requires
a PR with zero mandatory approvals, and blocks force pushes and deletions. It
does not require branches to be up to date, avoiding extra runs after unrelated
merges. A fresh API read confirmed both checks bound to app ID `15368`, admin
enforcement, zero mandatory approvals, and disabled force pushes and deletions.
The exact setup and verification commands are in [CI policy](CI.md).
Focused gate regressions cover selected success, failure, cancellation and skips,
documentation-only skips, absent or malformed data, CLI exit status, and the
workflow's unconditional gate wiring.

## UI lane deadline regression

[PR #36](https://github.com/eyeb0l/RemoteFiles/pull/36) passed only on its second
UI attempt. Its tested source tree, toolchain and lane selection matched
[main run 40606036577](https://github.com/eyeb0l/RemoteFiles/actions/runs/40606036577),
which failed twice. This was not a merge-only source or scope change.

The UI lane previously ran `xcodebuild test`, sharing one 30-minute command
budget between compilation, test-host startup and all UI journeys. The passing
PR attempt needed 281 seconds before the first XCTest and 1,274 seconds for its
23 UI methods. Main took 761 and 637 seconds before the first XCTest; the runner
interrupted both attempts with methods still missing. The second main attempt
had passed every completed method before that interruption. A rerun could pass
or fail depending on preparation time without fixing the underlying budget.

The UI lane now follows the core lane's build-before-boot sequence and separates
build and execution deadlines. It retains the complete UI inventory, nine explicit
real-server skips, per-method deadlines, failure checks and 45-minute job ceiling.
A failed build never boots the simulator or executes cached products. Separate
`simulator-ui-build.log` and `simulator-ui.log` files and summary rows expose where
time was spent. There are no automatic retries.

Main's first attempt also hit the production HTML preview deadline. Its app log
recorded GPU and WebContent launches taking 13.25 and 13.62 seconds, consuming
most of the 15-second rendering allowance. The runners had three logical CPUs
and 7 GiB RAM; preparation load averages were in the hundreds after simulator
boot. Deferring boot removes overlap with compilation; this is a contention
mitigation, not proof of which background process caused the load. Production
rendering limits and preview assertions remain unchanged. Require full hosted
acceptance, including HTML/SVG journeys, on the fix and inspect the resulting
main run rather than treating a successful rerun as a diagnosis.

The first validation of this runner fix also exposed an unrelated setup race in
`testMemoryWarningAndInactivityReleaseAttributedKeysButRetainAnchor`: it timed
out waiting for asynchronous highlighting/layout to populate the cache, before
posting any memory warning. The cleanup test now mounts readable prose and seeds
distinct real cache entries directly before invoking the production notification
handler. It refills the cache before checking inactivity cleanup too, so both
paths must evict nonempty state while retaining the anchor. It does not require
80 repeated code blocks to finish layout within an eight-second setup wait.

The next hosted run completed UI compilation in 153 seconds and executed the
UI lane within its independent deadline; HTML, SVG, core, VoiceOver and Release
checks passed. One offline-reader journey still exceeded its three-minute
method allowance: app-wide link queries traversed the underlying library and
hit an XCTest remote-query timeout. Document-link queries now stay within the
reader scroll view, retaining the same visibility, navigation and position
assertions. Background checks accept both running and suspended background
states, while still rejecting a terminated or foreground app. No deadlines were
extended. The runner prints structured xcresult failures as well as log assertions,
so an interrupted test reports its primary timeout even if no completed-result
line was emitted and a later assertion failed during cancellation.

PR #39's [run 40996701531](https://github.com/eyeb0l/RemoteFiles/actions/runs/40996701531)
then exhausted the execution-only 1,800-second budget twice on the same source.
Attempt 1 completed 24 UI methods and nine expected skips before interrupting
the final wrap-lines journey while it was progressing. Attempt 2 completed 21
UI methods and nine expected skips before interrupting the saved-index journey,
also without an assertion or per-method timeout. The newly completed PDF/OCR
journey passed in both attempts. The unchanged wrap-lines test passed locally.
The expanded UI suite therefore now runs in the two independent shards above.
The 30-minute command, 180/240-second per-method and 45-minute Mac job limits
remain unchanged; no method, assertion or skip policy was removed and there are
no automatic retries.

## WebKit cold-start regression

The first WebKit navigation in the core test host pays WebKit's cold start.
`testRendererDefensesBlockActiveMarkupAndResourceRequests` normally runs first.
On a just-booted Simulator under a host load average near 94, the GPU and
WebContent processes each took over 8 seconds to launch, and the networking
process took another 1.9 seconds. The local attack document then missed its old
10-second wait. On a quieter fresh Simulator the same navigation took 2.3
seconds, while compiling `SVGResourceBlocker` rules took 0.11 seconds. The test
now loads an inert SVG in the production configuration first, with a 60-second
cold-start bound. It then times the attack document against the production
15-second SVG deadline. After warm-up, that document finished in 0.6–0.7 seconds
on three fresh-Simulator lane runs. The `finished` precondition and the
script/resource assertions are unchanged. The test log prints
`RENDERER DEFENSES TIMING`, which separates rule, WebKit-start and document time.

## Historical baseline: the first workflow

[The original main run](https://github.com/eyeb0l/RemoteFiles/actions/runs/39261247900)
spent 57 minutes 54 seconds in its Mac job. It ran everything serially on every
code or documentation change, even after a failure:

| Original command | Elapsed | Measured test execution |
|---|---:|---:|
| macOS/OpenSSH | 8m 38s | 25s for 129 tests |
| Combined iOS Simulator | 22m 18s | 2m 31s hosted core + 12m 04s UI journeys |
| VoiceOver | 14m 01s | 10m 26s for eight journeys |
| Release device compile | 6m 02s | compile only |

The commands total about 51 minutes; boot, toolchain/source/result preparation
and cleanup account for the remainder. Copying/hashing the source alone delayed
the first command by 2m 39s; CI now avoids that redundant copy while preserving
the before/after source guard. Dependencies and Debug/Release products
were cold, and the old cache action skipped saving because the job failed.
Consequently a failed test also forced later runs to repeat the expensive build.
The original default was too broad for ordinary PR validation.

The new policy removes UI/VoiceOver/Release from ordinary PRs, parallelizes
independent work, gates expensive work behind quick checks and preserves build
progress after failures. Cold builds still take longer than warm ones. Use each
job's timestamps and retained summary to measure actual elapsed time rather than
treating a compiler cache hit as proof that tests passed.

## Quick-run comparison baseline

[Main run 39311217923](https://github.com/eyeb0l/RemoteFiles/actions/runs/39311217923)
finished in 13m02s on `3e4c9851875412813cdf762b63be6cfb135acb50`:

| Critical-path phase | Time |
|---|---:|
| Workflow/repository/runner/checkout/toolchain/cache setup | 48s |
| Simulator creation and boot | 1m21s |
| Runner preparation | 2m54s |
| Fixture, build and test-host startup | 5m00s |
| 205 iOS methods (204 passed, one allowed skip) | 2m27s |
| Evidence, cleanup, cache save and completion | 32s |

The parallel macOS lane took 3m02s and passed 140 methods. Compare hosted runs
using this same inventory, a first run that populates the native compilation
cache, a warm rerun of the unchanged commit, and a one-test-file change. Report
cache state, build/test/boot phases and full workflow duration separately. Keep
full acceptance before merging CI/scheme changes and verify the resulting main
push as well. The implementation does not assert a speedup until those hosted
measurements exist; first-boot contention is a hypothesis to test.

## UI journey method deadlines

[Main run 41046564410](https://github.com/eyeb0l/RemoteFiles/actions/runs/41046564410)
failed UI shard 1 while all other lanes passed. Its second attempt reached the
heading journey's final screenshot at 179 seconds, then exceeded the 180-second
method allowance during teardown. The saved-index journey was still progressing
through its final deletion/reopen assertions at that deadline; the native Files
picker alone had taken about 30 seconds. Neither failure was an assertion about
production behavior.

Find plus same-document heading navigation and outline plus linked-document
heading navigation now run as independent methods. Outline queries and swipes
stay within its collection view. Saved-index persistence/deletion and exporting
an original from a reopened index also run separately; each builds and reopens
its own synthetic snapshot. All original assertions remain covered. The complete
method inventory is still distributed across both UI shards, with unchanged
180/240-second method, 30-minute command and 45-minute job limits. No skip or
retry was added.

The first hosted validation of this split also exposed a core-test setup race in
`TextualNavigationRevealTests`: after changing the fixture's `.id`, its wait could
accept the old tall scroll view before SwiftUI replaced the subtree. A fixed
300-millisecond sleep did not establish that the replacement document scroll
had usable geometry, and its unwrap failed. The test now waits for a different document
scroll view using the original 12-second bound, then retains the settling delay
and verifies that the new view remains mounted at the top. Exact target-range,
horizontal visibility and fulfilled-request assertions are unchanged.

The next validation passed the heading journeys in 84 and 55 seconds, reopened
index export in 151 seconds, and index persistence/deletion in 156 seconds.
It also exposed the combined live PDF/OCR and saved-index journey: after 130
seconds of successful assertions, XCTest spent another 60 seconds awaiting an
animation-idle notification on the return from PDF preview. Live extraction
options/results and saved extraction/build/preview/deletion now run independently,
each opening its own synthetic sample folder. The saved-index form already
defaults PDF extraction on and explicitly enables OCR, so it does not depend on
live-search options. All original assertions and deadlines remain in place.
The saved form also waits up to five seconds for the OCR switch's accessible
value to become enabled before building. A focused iOS 27.2 run read its old
value immediately after the tap; temporary before/after screenshots confirmed
the switch updated when given time to settle. The enabled-state assertion is
retained, and the diagnostic screenshots are not part of the final test.

## Post-merge UI follow-up

[Main run 41086051385](https://github.com/eyeb0l/RemoteFiles/actions/runs/41086051385)
passed core, macOS, VoiceOver and Release validation after PR #43, but exposed two
other UI checks. The single-file offline journey spent 132 seconds pinning and
opening its document, then exhausted the method budget during accessibility
queries before its link, foreground, relaunch and removal checks were complete.
Link navigation and lifecycle/removal now run independently, each preparing its
own saved copy. Reader queries use the first matching scroll view and keep
heading lookups inside it; every original assertion remains covered.

The SVG check counted zero purple pixels even though its retained screen recording
showed the complete painted fixture during that interval. It now samples the same
full-screen capture API used for test attachments, and keeps the bitmap buffer
pinned while CoreGraphics draws into it. The existing 5,000-pixel threshold and
ten-second paint bound remain unchanged. The rendered screenshot is attached
before asserting, so any future mismatch retains the exact visible screen.

Focused follow-up validation also caught the generic background predicate timing
out while its failure message reported the accepted running-background state.
Background checks now use XCTest's native state wait, then explicitly assert
running-background or suspended-background. The five-second bound is unchanged;
a foreground or terminated app still fails.

The follow-up PR also caught content-search setup asking XCTest for hittability
while its entire launch-time accessibility hierarchy still had infinite origins
and zero sizes. The shared tappability wait now requires finite, positive element
geometry before evaluating hittability. It still requires an actually hittable
element within the same timeout; invalid geometry never counts as ready.

## HTML anchor fixture presentation

[Main run 41116836414](https://github.com/eyeb0l/RemoteFiles/actions/runs/41116836414)
loaded the visual-block HTML fixture, but its initial native scroll was reset to
zero before anchor capture. The retained DOM was complete and 3,000 pixels high;
native and DOM offsets were both zero. Local baseline traversal-budget checks
also reproduced this initial-scroll failure.

The bare HTML fixture now waits for an after-screen-updates WebKit snapshot
before returning to its caller. This synchronizes its initial presentation before
the test establishes a nonzero reading position. Initial-offset, traversal-limit,
anchor and post-resize assertions remain unchanged, as do all existing deadlines.

## Console back-pressure and readiness fixes

Several journeys failed intermittently on `main` and unrelated PRs in late October.
Each one was investigated before any rerun:

- **UI snapshot timeouts.** Content search, adaptive workspace and linked-folder
  journeys timed out while XCTest asked a just-launched or idle app for elements;
  queries took 14–31 seconds and logged `(retry 1)`/`(retry 2)`. The spindump that
  XCTest captured in [run 41228358818](https://github.com/eyeb0l/RemoteFiles/actions/runs/41228358818)
  showed the app's main thread blocked in `writev` to its stderr pseudo-terminal while
  serving the query. XCTest's in-app automation logs every attribute it fetches (about
  9 MB per journey), and Xcode's `OS_ACTIVITY_DT_MODE` mirrors that output to stderr.
  xcodebuild drains the terminal through its main thread, which runs at utility priority
  on CI runners and was runnable but starved. Pausing xcodebuild locally reproduced the
  same failure line and retries. UI-tested apps now launch with `OS_ACTIVITY_DT_MODE=NO`;
  the messages still reach the unified log. With the same pause, queries answered in
  0.14 seconds and the journey passed.
- **VoiceOver JSON speech.** The preview opened, but VoiceOver had not yet moved focus
  off the activated row, so traversal skipped to the end of the JSON. Opening a row now
  waits up to 10 seconds for the focused utterance to change before reading speech.
- **Offline reader Back position.** The rich Markdown renderer restored its saved offset
  as soon as `render()` resolved, while the native scroll view still had the empty
  template's 772-point height. A later WebKit commit could reset that offset, and scroll
  tracking then saved the top. Restoration and tracking now wait until native geometry
  covers the rendered document, as the HTML reader does. A hosted regression failed 4 of
  5 runs before the change. The offline lifecycle test waits for the reader's progress
  indicator to disappear before scrolling. Its first reader also gets a 60-second bound
  for WebKit's process cold start, measured at 23–28 seconds on a loaded Mac; later steps
  keep 15 seconds.
- **Saved-index OCR budget.** On an Apple silicon Mac with a purged Neural Engine cache,
  Vision's first model compile used the index's whole 30-second budget. The boundary test
  now compiles the model once before its timed build. Virtual CI Macs use the fast model
  and were unaffected.
- **Static HTML defenses.** After #52 merged, main's
  [run 41280678027](https://github.com/eyeb0l/RemoteFiles/actions/runs/41280678027)
  failed `testHTMLCannotRunDocumentScriptsOrLoadResources`: its document did not finish
  within the test's 15-second wait, although its DOM was readable afterwards and the next two
  HTML tests passed in 1.6 and 1.3 seconds. The host log shows a second WebContent process
  starting 12.6 seconds into the test; the attack document's cross-site frame is the likely
  reason, though the log does not prove it. Launches of that length were recorded on these
  runners before. The wait was a hang guard, not the production deadline, which
  `HTMLContentView` keeps at 15 seconds and the UI lane's HTML journey still exercises. The
  three `HTMLDisplayTests` now wait the same 60-second
  cold-start bound as the SVG defenses, print `HTML DISPLAY TIMING`, and report a failed or
  terminated navigation by reason instead of as a timeout.
- **Search helper allowance.** The same run failed
  `testBoundedSearchExecClosesOnOutputOverflowCancellationAndDeadlineWithoutClosingSFTP`
  with an uncaught `timedOut` from its final command. The fixture `sshd` log shows
  authentication taking 2.5 seconds and `printf` 1.5 seconds; the Python search helper then
  missed the test's 5-second allowance, which production never uses: `serverSearch` allows
  the 30-second search time limit plus 16 seconds. The output-bound and helper commands now
  get that production allowance. The cancellation and deadline commands keep their own
  5- and 1-second bounds and their 2- and 3-second return-time assertions.
- **HTML rendering guard.** `testHTMLRenderedSourceAndRefresh` hit the app's 15-second
  HTML rendering guard on main twice: on the first render in
  [run 41268255736](https://github.com/eyeb0l/RemoteFiles/actions/runs/41268255736), and after
  returning from Source in attempt 1 of
  [run 41317772450](https://github.com/eyeb0l/RemoteFiles/actions/runs/41317772450). The
  recording shows the spinner for the whole 15 seconds; the first render of that run took
  about 11 seconds, and attempt 2 rendered in about 7 and 5 seconds. Each rendered view starts
  a new WebKit content process, and launches of 13 seconds or more were recorded on these
  runners. This revisits the decision above to keep production rendering limits: the guard
  catches hung renders, and 15 seconds also failed slow but healthy ones. It is now
  30 seconds, and the journey's three render waits are 35 seconds so the app, not the test,
  decides. To reproduce, each new WebContent process of a local iOS 27.2 simulator was paused
  with `SIGSTOP` for 13 seconds, and WebKit then logged 14.6–15.2-second launches. The
  unchanged journey failed its first render with the app's "could not finish rendering"
  message. After the change all three renders finished in about 22 seconds and the journey
  passed. With 20-second pauses the change still failed the second render: under memory
  pressure WebKit had also relaunched its network and GPU processes, and that render needed
  about 32 seconds. The guard covers the launches recorded on hosted runners, not unlimited
  ones. SVG keeps 15 seconds and Markdown 20 seconds; neither has failed on main.

HTML reading-position timeouts were seen only while several local simulator jobs ran;
those methods took 75–189 seconds each. Hosted runs took at most 5.1 seconds, so their
15-second waits are unchanged. No lane budget, allowed skip or retry changed.

## Offline reader and share sheet waits

On 1 November, [PR #56](https://github.com/eyeb0l/RemoteFiles/pull/56) failed UI shard 1
in all three attempts of [run 41335073198](https://github.com/eyeb0l/RemoteFiles/actions/runs/41335073198),
each time in a different method that the PR did not touch. Each was investigated
before a rerun:

- **Offline copy after relaunch.** In attempt 2,
  `testOfflineCopyOpensAfterDisconnectAndRelaunchAndCanBeRemoved` relaunched the app,
  opened the saved copy, and still found `Opening saved copy…` when its 15-second wait
  ended. The UI hierarchy captured at the failure showed no error. Earlier opens of the
  same copy in that run took 1–3 seconds. Reading a saved copy (lease, fingerprint check,
  text preview and heading index) has no app deadline, so the test's wait was the only
  bound, and the first read in a fresh process paid that process's cold start on a loaded
  runner. That wait is now 60 seconds, the cold-start bound the offline lifecycle test
  already gives its first reader. The other offline reader waits stay at 15 seconds.
- **Share sheet contents.** In the same attempt, `testOfflineShareOriginalPresentsAndCancels`
  found the share popover within 1 second, but its `ShareSheet.RemoteContainerView` was
  still empty when the 5-second wait for `Save to Files` ended. That list comes from a
  system service outside the app. The cell wait is now 30 seconds; the popover's own
  15-second wait is unchanged.
- **App termination.** Attempt 1's `testDemoAudioAndVideoHaveNativePlaybackControls`
  finished its steps in 55 seconds, then XCTest's own `Tear Down` took 131 seconds to
  terminate the app and exceeded the 180-second method allowance. Its spindump
  recorded no samples. In attempt 3, launching
  `testKeyDetailsShowFingerprintAndPublicKeyWithoutAddedHyphens` spent 65 seconds
  terminating the previous instance and failed with `Failed to terminate`. The app
  registers no termination work (no `willTerminate` handler or background task), so the
  test code cannot shorten these steps. Treat a termination failure as runner
  infrastructure once its log shows this pattern.

Neither wait change was reproduced locally: pausing the app or the simulator's sharing
services with `SIGSTOP` made XCTest's queries block until they resumed, and then
succeed, rather than letting the wait run out. Both changed methods pass locally. No lane
budget, allowed skip or retry changed.

## Runner load and post-boot settling

Measured lanes now keep `<lane>-load.log`: every 15 seconds, the host's load averages
and its busiest processes. Each lane's evidence also records a `host_load` summary,
which the job log prints. The baseline in
[run 41360147250](https://github.com/eyeb0l/RemoteFiles/actions/runs/41360147250)
attempt 2 (three-vCPU `xcode-27-arm64` runners) showed:

- **The simulator boot is the load spike.** The 1-minute load was 400–600 in the first
  minutes after a lane's simulator booted. It fell to about 40–150 within 10–15 minutes
  while tests kept running. The busiest processes early on were iOS widget
  extensions and system daemons (`NewsToday2`, `PassbookLockedWidgetsExtension`,
  `fitnesscoachingd`, `profiled`) together with both `diagnosticd` instances.
- **Steady consumers.** Over whole lanes, `diagnosticd` averaged 43–53% of a CPU and
  `apsd` 13–15%, next to the app under test (45–53%). Nothing in the repository streams
  logs. Setting `TEST_RUNNER_OS_ACTIVITY_DT_MODE=NO` for the core test host did not
  change `diagnosticd`'s CPU use locally.
- **Screen recording was not a significant cost.** XCTest's automatic screen recording
  for UI tests did not appear among the busiest processes: the simulator's render
  services used 4–5%. The capture format is unchanged.

Core and UI lanes boot their simulator just before testing, so tests started inside
that spike. After boot, CI now waits until the 1-minute load is at most 40 per
logical CPU (120 on these runners), for at most 8 minutes, as the
`simulator-settle` phase. The wait never fails a lane; the evidence records each
sample and whether it settled. Local runs without `--ci-compilation-cache` skip it.
Quick jobs' ceiling rose from 35 to 45 minutes so a five-minute boot, the eight-minute
wait and the core lane's 30-minute command deadline still leave time for evidence upload.
The VoiceOver lane boots before its build, so the spike overlaps compilation; its
mean load was about half that of the other simulator lanes, and it is unchanged.

Larger runners with more CPUs and GPU acceleration would address the load itself.
That is a billing choice outside this repository.

On 3 November, [PR #68](https://github.com/eyeb0l/RemoteFiles/pull/68) tried a
90-second bound, because the eight-minute wait had idled 4.5 to 8 minutes in each
of 18 measured lanes and its effect could not be separated from the test fixes that
landed with it. Its first run, [41699160577](https://github.com/eyeb0l/RemoteFiles/actions/runs/41699160577),
started UI shard 1 while the load was still rising, 407 to 530 over the 90 seconds;
the lane's mean load was 353 against 65 to 160 in the twelve preceding shard runs,
and `testImportRSAAndECDSAKeysShowsTheirAlgorithmsAndPublicKeys` exceeded its
three-minute allowance (it takes about 70 seconds on a settled runner). The bound
returned to 480 seconds in the same PR. Revisit it only with a comparison of load
at test start against failures across `main` and nightly runs.

## Saved-index automatic switch

On 3 November, attempt 1 of [run 41707864792](https://github.com/eyeb0l/RemoteFiles/actions/runs/41707864792)
failed UI shard 2 in `testSavedSearchIndexUpdatesAutomaticallyWhenItsFolderOpens`:
the Update Automatically switch did not read `1` within the journey's five-second
wait. The runner had settled, with a 1-minute load of about 80 around the tap, and
attempt 2 passed the journey in 109 seconds.

The lane artifact points to a tap with no effect rather than a late value, but does
not show why the tap was lost. The synthesized touch landed at (349, 545.3), inside
the real switch at x 309 to 372 and y 531 to 559, which was clear of the bottom
search field. XCTest's idle wait then returned at once, where attempt 2's took about
two seconds for the first toggle while the switch animated and the update ran. About
two and six seconds after the touch the switch still read `0` and its frame had not
moved, although turning it on inserts progress and result rows above it. The app
answered accessibility queries throughout, and its binding sets the value
synchronously. Passing methods discard their recordings, so there is no reference
for the failed attempt's own, which shows no reaction but stops within two seconds of
the touch.

The wait's bound is now 30 seconds. It costs nothing when the switch responds, and
it separates the two explanations: a failure at 30 seconds means the tap had no
effect, and a longer bound will not help. No retry was added and every assertion
remains. The OCR switch's five-second wait in the saved PDF and OCR journey is
unchanged.

The journey now also waits, before the tap, until the switch's frame reads the same
twice a quarter of a second apart while hittable. Right after a build the list inserts
the Rebuild and summary rows above the switch, and a touch synthesized on a row that is
still moving is swallowed without an error; the stability wait is a precondition with a
15-second hang guard, not a retry, and a tap that still has no effect fails the journey.

## Generated VoiceOver fixture and one UI job

The audit behind PR #68 found two follow-ups. Successful jobs across the 40 most
recent runs with acceptance lanes, as of 3 November, took a median of 25.0 minutes for
VoiceOver (17.9 to 35.5) and 25.7 and 25.3 minutes for UI shards 1 and 2 (18.1 to 39.4).

**VoiceOver.** About 12 of the lane's minutes were the eight journeys. About 8 went to
rebuilding: `scripts/test-voiceover.sh` copied `RemoteFiles.xcodeproj` into the
evidence folder with rewritten paths, so Xcode treated it as a different project. The
composite action also booted the simulator before the runner started, which slowed
source hashing to 40 to 154 seconds. The fixture is now the generated
`RemoteFilesAccessibility` app and `RemoteFilesAccessibilityUITests` bundle in the real
project, and the lane builds, boots, settles and tests in the same order as the core
and UI lanes.

The old order hid a cost: the eight-minute build absorbed the boot's load spike, so the
lane's mean load was about half that of the other simulator lanes. Testing after a
short incremental build instead needs the same settle wait, for which the 3 November
90-second experiment above gives no safe shortcut. That wait, up to 8 minutes, offsets
part of the rebuild saving, so compare the lane's `simulator-settle` phase with its
build when judging the result.

**UI.** Each shard paid about 12 minutes of checkout, cache restore, build, boot, settle
and cache save. With the journeys now running on `main` rather than on most PRs, runner
time matters more than wall clock, so one `Acceptance / simulator-ui` job runs the whole
inventory. Its test execution has a 60-minute command deadline and the job a 120-minute
ceiling; the 180/240-second method allowances, inventory checks and no-retry policy are
unchanged. Expect about 45 minutes in place of two jobs of about 25. `--ui-shard` stayed
for local use until 26 December. One job also means one failure point: a stalled journey now holds up the
whole inventory rather than half of it, within the same per-method allowances.

## First VoiceOver speech

Investigated on 4 November. Of the 156 VoiceOver jobs that passed or failed between 18
October and 4 November, 16 failed, and 7 of those failed with `No speech available`.
All 7 failed at the first speech read after VoiceOver started, none later in a journey:

| Run | Journey | Started VoiceOver |
|---|---|---|
| [41728614227](https://github.com/eyeb0l/RemoteFiles/actions/runs/41728614227) | Demo reader | Before launch |
| [41727264350](https://github.com/eyeb0l/RemoteFiles/actions/runs/41727264350) | Table links | On a settled screen |
| [41348807002](https://github.com/eyeb0l/RemoteFiles/actions/runs/41348807002) | Demo reader | Before launch |
| [40972458529](https://github.com/eyeb0l/RemoteFiles/actions/runs/40972458529) | Image viewer | Before launch |
| [40967154869](https://github.com/eyeb0l/RemoteFiles/actions/runs/40967154869) | Image viewer | On a settled screen |
| [40241708814](https://github.com/eyeb0l/RemoteFiles/actions/runs/40241708814) | JSON and SVG | On a settled screen |
| [39609125193](https://github.com/eyeb0l/RemoteFiles/actions/runs/39609125193) | Demo reader | On a settled screen |

The other nine are different failures, which this does not address. Six were in the JSON
and SVG journey: five assertions that an expected phrase was missing and one row not
found. One was `VoiceOverFocusNotMoved`, one `VoiceOverTargetNotReached`, and one a lane
with missing results. Earlier tallies counted all eight JSON and SVG failures as this
error, but only one was.

**Cause.** The headers and disassembly of Xcode 27.2's XCUIAutomation show
`currentSpeech()` asks testmanagerd for VoiceOver's last spoken phrase. It does not wait
for speech, and it does not ask VoiceOver to speak. `enable()` returned while the
simulator's `vot` process was paused, so its return says nothing about `vot` being able
to answer. Reading speech straight after it is a race, and on 3 November `vot` was at 99 to
100% CPU around the demo failure. Moving the enable before launch changed the timing
without closing the window, which is why PR #34 and PR #52 reduced the failure but did
not remove it. Load does not separate the failures: the two most recent came at 1-minute
loads of about 350 and about 70.

**Evidence from the failed runs.** In the recordings of runs 41728614227, 41727264350
and 41348807002, VoiceOver's cursor lands on the screen's first element shortly before it
disappears, which the recordings' timing fits with the journey's `disable()` after the
failed read. VoiceOver was working and had a focus, so these reads raced its speech rather
than meeting a VoiceOver that would stay silent. In 41728614227 and 40972458529 the time from the last XCTest step to teardown,
less `disable()`'s 5.2 seconds, is about a second, so the read failed quickly.

**Reproduction.** On an iOS 27.2 simulator on a lightly loaded Mac, a read on a settled
screen with no intervention failed for 5.7 seconds after `enable()` in one of three
cycles. Pausing `vot` with `SIGSTOP` made it deterministic:

- `enable()` still returned, and reads failed in about a second with code 3 for as long
  as the pause lasted. When `vot` resumed, the phrase arrived with no action by the test.
- A read also failed while `vot` was paused after it had already spoken, so the error
  means `vot` did not answer, not only that nothing has been said yet. The failed runs
  cannot tell these two apart.
- The unchanged table journey and demo journey then failed at the same first read, with
  the same message and no `VO FOCUS` line, as in CI.
- `moveForward()` is not a usable wait, although it takes a timeout. With `vot` paused it
  failed in about 3.3 seconds with `Failed to send moveForward command`, so it would fail
  inside a stall the first read now outlasts. Without a pause it could return the pending
  `VoiceOver on` instead of an element. That message appears in none of this window's failed
  job logs or retained artifacts.

**Fix.** The service has no wait or notification, so the first read after each enable now
waits up to 30 seconds for `vot` to answer, and rethrows any other error. This is a
readiness precondition on the session, not a retry of an expected utterance: it accepts any
phrase and no assertion relies on it, every expected phrase is still asserted during
traversal, and each later read fails at once. With the fix, the same pauses passed the table
journey after 12.0 seconds and the demo journey after 7.0. A 70-second pause failed in
`VoiceOverNeverSpoke` at 30 seconds, so a silent VoiceOver still fails.

**Limits.** CI runs iOS 27.0, and only 27.2 was available locally. The `VoiceOver on`
phrase seen locally appears in no CI log, so startup speech differs between them, and the
reproduction does not by itself prove the CI window. The 30 seconds is a budget, not a
measured CI bound; each nightly run now records the real wait in its `VO FIRST SPEECH`
lines. Read those before changing it.

## Reader loading focus

Investigated on 4 November. Nightly run
[41809294994](https://github.com/eyeb0l/RemoteFiles/actions/runs/41809294994) failed
`testLongJSONAndSVGHaveReadOnlyVoiceOverPreviews` on commit `a6b5509`, whose push run
[41788639339](https://github.com/eyeb0l/RemoteFiles/actions/runs/41788639339) had passed it
hours earlier. The two logs differ from the moment the row opened:

| Run | Focus after opening | Traversal |
|---|---|---|
| Passed | `{` | `"version"`, `"prompt"`, `"ready"`, `}` |
| Failed | `Reading document…` | `Reading document…`, `"ready"`, `}`, `}`, `}` |

**Cause.** This is an app bug that the journey catches only when the read is slow.
`ReaderView` replaces its `Reading document…` placeholder with the document without telling
VoiceOver. If VoiceOver has focused the placeholder, its focus goes with it and lands partway
through the document, or near its end. The failed run's hierarchy had the vertical scroll bar at
100%, with the first line far above the viewport. The test's own helper also accepted the
placeholder as the destination.

**Reproduction.** A temporary 3-second delay on the demo read, on an iOS 27.2 simulator,
produced the failed run's traversal, assertion and scroll position. The new fixture without the
fix landed on `"prompt"`, skipping `{` and `"version"`, so where focus lands varies.

**Fix.** When the placeholder goes, the reader posts `screenChanged`. On a slow load, VoiceOver
restarts from the top of the screen with the document at its start.
`testFocusStartsAtTheTopOfADocumentThatLoadsSlowly` covers this with a 3-second read, and the
helper no longer treats the placeholder as the destination.

**Still open at the time.** This was a partial fix: a fast load could still skip the start. In the
fix's VoiceOver job, [41829303481](https://github.com/eyeb0l/RemoteFiles/actions/runs/41829303481)
on iOS 27.0, the JSON journey landed on `"prompt"`, skipping `{` and `"version"`, and passed because
it only looked for the sample text. "Fast-load focus" below follows this up.

**Limits.** VoiceOver now often starts on the Back button, about five swipes before the content.
That can also happen on a fast load: with the fix, the JSON journey started on `{` on an iPhone
17e and on Back on an iPhone 18 Pro. No physical device or real server was tested. This section's
evidence covers one failure; the earlier JSON and SVG failures listed under
[First VoiceOver speech](#first-voiceover-speech) were not rechecked. On an iPhone 17e,
`testPublicKeyConfirmationVoiceOverAccountKeyCancelAndResult` could not tap `Review Installation`
after typing, before VoiceOver started. It passed on an iPhone 18 Pro and was not investigated.

### Fast-load focus

Investigated on 4 November. **All local results here are iOS 27.2 on a dedicated iPhone 18 Pro
simulator; they are not iOS 27.0 evidence.** The landing on `"prompt"` had only been seen on 27.0.
Runs used a temporary fixture and a log of `UIAccessibility.elementFocusedNotification`, because
speech cannot answer this: `moveForward()` returned the old row's phrase while focus had moved on,
and in one run focus passed through `"prompt"` without that phrase being returned.

**Cause.** An app bug, with a test that could not see it. Two things hand VoiceOver a choice, and a
line tall enough to cover the screen wins it:

1. *The focused element goes away.* With the placeholder or row gone and no target named, VoiceOver
   relocates by itself. Destroying a focused button in place, with no notification, sent it to the
   tall `"prompt"` line from a height of 248 and of 628 points (one run each). With 120 short lines
   the same action went to the title and then `line 1` (four runs), so a document needs such a line
   to be affected.
2. *Syntax colours arrive while VoiceOver resolves its target.* `SourceCodeView` highlights after
   the text is on screen. If the update lands in the second or so VoiceOver takes to act, it speaks
   the stale `{` and focus goes to `"prompt"`, with no focus notification for `{` or `"version"`.
   Forcing colours 300 ms after the screen change gave this in 2 of 7 runs, and in 3 of 7 when
   colours were applied in place on `textStorage`; the other runs had already moved on. With no
   colour update it never appeared in 7 runs. Colours arriving 5 s later, after VoiceOver had
   settled, did not cause it (10 runs).

This explains the unmerged attempt to hide the placeholder and announce it: it removes the first
trigger only, so a natural landing on `{` can still lose the race. That attempt in the real journey
did not reproduce the skip in four launches, which fits a race that depends on highlight timing.
Highlighting took 0.3 to 0.7 s locally in the three runs that timed it. It would plausibly finish later on a loaded runner, which
could explain why CI landed there more often, but no CI timing was measured.

**Ruled out.** The scroll bar at 100% is not where focus landed: VoiceOver scrolls to 3070 points
when it reaches `"prompt"`, and the hierarchy was captured after traversal. Traversal itself does
not skip: in all 84 runs that reached `{`, focus then went to `"version"` and `"prompt"`. #77's screen change did not cause the stale-row stall, because it also happened with
no post (1 of 12, against 2 of 16 with it). Naming the text view as the target is unsafe: VoiceOver
once chose `"prompt"` that way.

**Fix.** The reader names the document's first line in its screen change, at least 1.5 s after
opening and 250 ms after the placeholder goes, so the push's own screen change does not replace it.
Colours arriving within 10 s of the document name it again, since they replace the elements. It
posts no target when the reader is away from the top, because focusing line 1 would scroll a
returning reader away from their saved position, or for documents other than bounded source.

| Read, in the fixture | Reached `{` and read on | Stale-row stall |
|---|---|---|
| Colours forced 300 ms after the post | 8 of 8 | 0 |
| 180 ms | 8 of 8 | 0 |
| 0 ms | 8 of 8 | 0 |
| 3 s | 8 of 8 | 0 |

The real JSON and slow journeys also went straight from the row to `{`. Without the fix, the JSON
journey's first open went to Back in all eight runs that opened the row through VoiceOver. Sending focus to `"prompt"` on purpose makes
the journeys fail, so their assertion can catch this. They now read the focus log and wait for focus
to settle first, because a swipe during the reader's move can be lost.

**Limits.** In 2 of those 32 runs VoiceOver focused the placeholder, went to `"prompt"` by itself,
then returned to `{` under a second later, so a reader can hear the start of that line first. A
later run did not return: see [First line not reached](#first-line-not-reached). A swipe
in the moments after opening can be interrupted by the move to line 1. A rendered Markdown, HTML or
SVG document gets a screen change with no target, and was not measured for this. Only the JSON
sample was tested. Reopening at a saved position has only the unit test: demo mode does not persist
positions. No physical device or real server was tested. This section's local runs predate the fix's
own CI job, which is the first iOS 27.0 evidence for it.

## Editor keystroke timing

`DocumentEditorTests.testEditsFarApartAndASaveLandingAreNotSlowedByTheDocumentsSize` failed in
simulator-core on #197 when its slowest of 40 keystrokes took 9.8 ms against 8 ms, with no editor
change. The test exists to show that, with edits at both ends of a 2 MiB file, the check for unsaved
changes starts at the difference it found last time rather than reading the file again.

**Why the clock was wrong for it.** A keystroke there takes about 0.2 ms on a Mac's simulator.
Pausing the test host for 6 ms in every 10 with `SIGSTOP`, as a starved runner's scheduler does,
failed the old assertion in 3 of 3 runs (9.1 to 9.3 ms). The limit didn't catch the regression it
was there for, either: with the remembered difference removed, so that every keystroke compares all
2,097,151 characters, the slowest keystroke took 4.4 ms and the old test passed.

**Fix.** `DocumentEditorSession.charactersCompared` counts the characters the check reads. The test
runs the same edits in a 256 KiB and a 2 MiB file and requires each keystroke, and each save that
lands, to read the same number in both, at most a line (64); it reads 1. Time is the main thread's
`CLOCK_THREAD_CPUTIME_ID`, the median of 40 keystrokes taken in turn in the two files: under 8 ms, and
the larger file's under twice the smaller's plus 0.5 ms. With the 6-in-10 ms pauses the new test passed
3 of 3, its median on the CPU 0.26 ms while the slowest by the clock was 8.1 to 9.6 ms.

| Change to the editor | Old test | New test |
|---|---|---|
| None | passes; fails under pauses | passes, also under pauses |
| Every keystroke compares the whole file | passes (4.4 ms) | fails: 2,097,151 against 262,143 characters, and 3.19 against 0.92 ms on the CPU |
| A save landing compares the whole file | not measured | fails: 2,097,152 characters with nothing typed |

`testEditsThatKeepTheLengthAreNotSlowedByTheDocumentsSize` also counts now: typing a character and
deleting it compares nothing.

**Limits.** Time on the CPU doesn't include time the main thread spends blocked, on a lock or I/O,
so the test prints the clock's median and slowest without asserting them. The other editor timing
tests still use the clock: three average 100 or 200 keystrokes against 16 ms, opening 2 MiB is held to
2 s, and the recolouring test holds a single pass to 16 ms. Measured on an iOS 27.2 simulator; the first iOS 27.0 evidence is this
change's own CI run.

## Editor timing by work

[Editor keystroke timing](#editor-keystroke-timing) left four `DocumentEditorTests` benchmarks on
the clock. The recolouring test held one pass to 16 ms: in the last 13 simulator-core runs on main
it took 3.4 to 11.9 ms with no change to the editor, the same pass each time. The typing,
same-length and Return tests averaged 100 or 200 keystrokes against 16 ms, and opening 2 MiB was one
sample against 2 s. The far-apart test, moved to time on the CPU there, no longer caught a call that
blocks.

**Counts.** Each test now holds the work to a count, the same in a small file as in a large one:

| Test | Count | Small, large | Typical |
|---|---|---|---|
| Recolouring after typing at the start | `EditorHighlighter.charactersRecoloured` | 7.5 KB, 60 KB | 3 characters a pass |
| The same | `EditorHighlighter.stretchesCompared` | at most 6 a line, and 1 | 10,374 in 1,729 lines |
| Return | `Coordinator.charactersReadForIndentation` | 256 KiB, 2 MiB | the line, then 9 |
| Typing a letter or a line break | `DocumentEditorSession.charactersCompared` | 256 KiB, 2 MiB | 0 |

**Time.** `Timings` takes many samples of each kind of operation and asserts two things against the
old limit: the median of the main thread's `CLOCK_THREAD_CPUTIME_ID`, for the work, and the fastest
sample by the clock, for a wait on a lock, I/O or another thread that time on the CPU leaves out. A
starved runner holds the thread off the CPU now and then, so it slows some samples; a call that
blocks slows every one. Return and typing are also timed in turn in 256 KiB and 2 MiB, the larger
held under twice the smaller plus 0.5 ms, as the far-apart test is. Letters and line breaks are timed
apart, and only the recolouring passes after typing are timed, not those that put the file back, so
that many fast samples can't hide a slow kind.

**Mutations.** Run on an iOS 27.2 iPhone 18 Pro simulator on a MacBook Air whose load average was
250 to 490 from builds. "Old" is main's tests, "new" this change's. Starvation is `SIGSTOP` of the
test host, 6 ms in every 10 or 20 ms at random about every 40 ms, three runs of each; mutations are
to `EditorTextView.swift`.

| Change | Old tests | New tests |
|---|---|---|
| None, starved | pass 6 of 6 | pass 6 of 6 |
| Every colour laid on again | pass | fail: 60,025 characters recoloured against 7,533 |
| Colours compared a character at a time | pass | fail: 60,025 stretches against at most 10,375 |
| Return finds its line from the top of the file | pass | fail: 236,557 characters read against at most 64 |
| Return copies the whole text | pass | fail: 3.27 ms on the CPU in 2 MiB against 0.60 ms in 256 KiB |
| A 20 ms wait in each colouring pass, Return or keystroke | fail | fail on the fastest by the clock (20.5 to 44.5 ms), with 0.6 to 3.5 ms on the CPU |
| A 20 ms wait only in the pass after typing at the start | fail | fail: fastest of 10 by the clock 24.3 ms, 2.8 ms on the CPU |
| A 20 ms wait only after a line break | pass | fail: fastest of 20 by the clock 23.1 ms, 1.9 ms on the CPU |

The recolouring test alone, repeated in one run with the host paused:

| Pauses | Old test | New test |
|---|---|---|
| 15 ms at random about every 30 ms, 10 repeats | pass 10 of 10, slowest 7.8 ms | pass 10 of 10, slowest pass 26.6 ms, fastest at most 3.3 ms |
| 14 ms in every 18, 5 repeats | fail 5 of 5, 20.3 to 23.9 ms | pass 5 of 5, clock median up to 22.1 ms, fastest 1.9 to 3.3 ms |

**Limits.** A runner that starves every sample of a kind still fails the fastest-by-the-clock gate,
and the failure message says so. A wait shorter than the limit in every sample passes, as it did
when the clock's average was asserted. CPU time is the guest's, so on a virtual runner whose host is
overcommitted it may include time the host took the CPU away; the median keeps that from a few
samples. `stretchesCompared` is bound by the test file's six colours a line, so a change to the
grammar's tokens for that line can change it without an editor change. Measured on an iOS 27.2
simulator; the first iOS 27.0 evidence is this change's own CI run.
