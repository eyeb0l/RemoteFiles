# CI history

[CI policy and timing](CI.md) · [Automated acceptance](AUTOMATED_ACCEPTANCE.md)

Known CI failures: what each looks like, its cause, the fix, how to reproduce it, and what is still not known.
Read this before rerunning a job or raising a limit. The current lanes, budgets and rules are in
[CI policy](CI.md).

The full investigations, with their run tables, traces and local checks, were cut on 27 December 2026. Read them with
`git show 9ad353c:docs/CI_HISTORY.md`. Dates below match its headings. "Inferred" and "not reproduced" mean what they
say: those causes were never shown directly.

## Find a symptom

| What the log or recording shows | Look at |
|---|---|
| Three process listings failed while Xcode was waiting for the test manager | [29 December](#29-december-2026-xctest-stuck-before-launch) |
| "The runner stopped answering after the simulator booted", or a job with no log | [26 December](#26-december-2026-some-runners-stop-answering-once-the-simulator-boots) |
| No **Gate unchanged** check on a pull request | [Gate guard](#18-december-2026-gate-guard-had-not-run-since-2-december) |
| `simctl bootstatus` times out, or tests fail soon after boot at a load of 400 or more | [Runner load](#runner-load-and-post-boot-settling) |
| `[Errno 5] Input/output error` in a local lane | [23 November](#23-november-2026-a-lane-that-stopped-with-an-io-error-and-four-reader-tests-on-a-loaded-mac) |
| The macOS suite stops with no failing test named | [Fixture teardown](#14-november-2026-an-integration-suite-hang-was-a-fixture-teardown-not-the-transport-change) |
| `NIOSSHError.channelSetupRejected` on a one-channel server | [A refused download](#17-november-2026-a-download-after-a-failed-preview-was-refused-once-and-not-asked-again) |
| "The server refused an SSH channel" on a one-channel server | [A refused search](#31-december-2026-a-search-on-a-one-channel-server-was-refused-just-after-its-helpers-channel-closed) |
| `InvalidTransition { phase: idle … }` | [Beside hosted failures](#invalidtransition-beside-hosted-failures) |
| `App animations complete notification not received`, or a 60-second idle wait | [One animation started twice](#29-december-2026-idle-waits-one-animation-started-twice), [After Find closes](#idle-waits-after-find-closes), [with a menu open](#19-november-2026-an-open-menu-holds-xctests-idle-wait-twice) |
| Typed text is missing, or a button pressed after typing does nothing | [29 December](#29-december-2026-tests-acted-before-typed-text-arrived) |
| ⌘F does nothing | [A ⌘F taken by SpringBoard](#a-f-taken-by-springboard) |
| A row is hittable but a tap on it does nothing | [Taps under the home indicator](#16-november-2026-ios-270-does-not-deliver-taps-under-the-home-indicator-to-folder-rows) |
| A switch or the Rendered/Source control ignores a tap | [Switches](#switch-presses), [Source-mode tap](#source-mode-tap) |
| Tab leaves no focus ring, or arrows move the wrong list | [Tab report](#9-november-2026-portrait-library-overlay-tab-report-pr-66) |
| A Find-focus wait times out | [Find focus](#13-november-2026-find-focus-regression-needs-phase-specific-ci-evidence) |
| A saved reading position is a few dozen points out | [Fixed sleep](#18-november-2026-a-fixed-sleep-read-a-reading-anchor-mid-correction), [Offline reader](#8-november-2026-offline-reader-back-readiness-race) |
| `VoiceOverNeverSpoke`, or `No speech available` | [First VoiceOver speech](#first-voiceover-speech), [18 December](#18-december-2026-three-different-voiceover-failures) |
| `VoiceOverReaderLanding`, or speech starts partway down a document | [Row landing](#7-november-2026-folder-row-reader-landing), [Fast-load focus](#fast-load-focus) |
| `VO STEPPED PAST THE DOCUMENT` | [Replaced contents](#22-november-2026-voiceover-stepped-past-a-document-whose-contents-had-just-been-replaced) |
| `VO DOUBLE TAP CHOSE REFRESH` | [Document actions menu](#22-november-2026-a-double-tap-voiceover-did-not-take-chose-refresh-from-the-document-actions-menu) |
| Every later VoiceOver method logs `original=true` | [VoiceOver left on](#17-november-2026-a-killed-voiceover-journey-left-voiceover-on-for-the-key-journey) |
| An editor timing test fails by a millisecond or two | [Editor timing](#editor-timing-by-work) |

To reproduce a starved runner, pause a process of a dedicated simulator with `SIGSTOP` for part of every 200 ms: the
app for lost taps, `vot` for lost speech, `com.apple.WebKit.WebContent` for slow pages. Loading the Mac itself
reproduced almost none of these.

## 31 December 2026: a search on a one-channel server was refused just after its helper's channel closed

`testOneChannelServerLendsBrowsingToTransfersOnOneConnection` failed once with "The server refused an SSH channel".

**Cause, inferred.** The [17 November race](#17-november-2026-a-download-after-a-failed-preview-was-refused-once-and-not-asked-again)
on browsing's side. The SFTP search that replaces a helper that can't run was refused, and the helper's channel closed
before the refusal was handled, so browsing saw nothing to wait for.

**Fix.** Browsing also asks once more when a channel closed within `slotReleaseAllowance`.
`testOneChannelSearchRefusedAfterItsHelperClosedAsksAgain` forces the order.

## 29 December 2026: XCTest stuck before launch

[UI shard 1 of run 52584672082](https://github.com/eyeb0l/RemoteFiles/actions/runs/52584672082/job/162713051652)
passed the post-boot check at a load of 95.7 against a limit of 120. Five process listings succeeded,
then 24 returned no rows. The session log stopped at the first `TESTMANAGERD_SIM_SOCK` lookup at
19:20:06 UTC. Test output was empty. The 40-minute command reported failure at 19:55:24 and the job
finished at 20:18:36. GitHub stayed connected, so the [automatic retry](https://github.com/eyeb0l/RemoteFiles/actions/runs/52605492886/job/162782018813)
left the run alone.

In the [saved evidence](https://github.com/eyeb0l/RemoteFiles/actions/runs/52584672082/artifacts/18181135428),
the third consecutive miss came at 19:27:13, about 28 minutes before the command reported failure.
That is a replay estimate. Scheduling, interruption and evidence upload still take time. Of 740 samples
from 11 successful simulator jobs, two were empty, both on the same job. The [runner](CI.md#lost-macs)
therefore needs three misses at the same pre-launch step. A successful listing or a change of session
resets the count. The cause of the Mac's loss of responsiveness remains unknown.

## 29 December 2026: idle waits, one animation started twice

On some runs one step waited 60 seconds for the app to idle (`App animations complete notification not received`), and so did
every step after it, until the test ran out of time. It was seen as Find opened or closed, and in the editor as ⌃⌘F left full
screen with the keyboard up (run 52419985255). Nothing was wrong on screen.

**Cause.** XCTest adds one to a count when `UIViewAnimationState` hears `animationDidStart:` and takes one off at
`animationDidStop:finished:`. A tracer loaded into the app caught it twice in the editor. The second time it named the
animation: the glass behind the bottom bar began to move with the keyboard, and SwiftUI removed the view and freed its layer
23 ms later. Core Animation then reported that one animation started twice and stopped once, so the count never returned to zero.

**Reproduce.** Calling `animationDidStart:` a second time for one animation stalls every later step. For the natural fault, toggle
the editor's full screen in a loop with the keyboard up, while `SIGSTOP` pauses the app for 10 to 200 ms at random moments:
two stalls in about 600 cycles, none in 240 without the pauses.

**Fix.** `XCTestAnimationCount`, in Debug builds only, compares each animation's starts and stops. When an animation is freed with a
stop missing, it reports that stop to XCTest's counter and logs `XCTEST ANIMATION COUNT` in the simulator's log. A second start
is not wrong by itself: one animation object can serve several layers. Nor is every faulty block freed, so the check is per animation.
In 2,000 cycles with the fix, five faults brought five corrections and no stall.

**Not known.** Whether the stalls around Find had this cause: the fault was only traced in the editor, so for Find it is inferred.
Also, which step makes Core Animation report the second start. Freeing an animated view before, between and after commits,
in 27 orders, never did.

## 29 December 2026: tests acted before typed text arrived

Two editing journeys failed in run 52403464664, each among the first tests on a new simulator, at a load of 70 to 130.
One read a name 0.3 seconds after typing it and got the old one. The other pressed **Save Copy** and nothing happened.

**Cause.** `typeText` can return before the text reaches the field. The second recording shows **Save Copy** still
disabled when it was pressed, and the name appearing about two seconds after it was typed. iOS had just replaced the
keyboard with its first-use tip, "Speed up your typing by sliding your finger across the letters", which each new
simulator can show once. The first recording was cut short, so its cause is inferred.

**Not reproduced.** An erased simulator with CI's services shows the tip at the same moment, but on a development Mac the
text still arrived in time, also with the app or the keyboard's processes (`InputUI`, `kbd`) paused for most of each second.

**Fix.** `typeAndWait` waits up to 20 seconds for the field to hold the text. Use it before reading a field or pressing a
button that needs the text. Tests that wait for a result of typing, such as a Find count, do not need it.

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

**Since then.** From midday on 27 December to the evening of the 28th, with the services off, 5 of 163 finished simulator jobs lost
their Mac, each 46 to 48 minutes after it started. Those jobs now [run again by themselves](CI.md#lost-macs).

## 18 December 2026: Gate guard had not run since 2 December

GitHub now blocks `pull_request_target` in public repositories unless an Actions policy allows it, so 72 **Gate guard** runs ended as
startup failures. Such a run has no job: the pull request shows no **Gate unchanged** check at all, and GitHub does not
call it unstable. Two pull requests that changed gate files, #188 and #213, merged in that time without the guard saying so.

**Fix.** An Actions policy, described in [Gate guard](CI.md#gate-guard). A blocked run cannot be run again.

**Still true.** Nothing tells anyone if the check stops appearing. It is not required, and `CI gate` does not look for it.

## 18 December 2026: a ⌘F in full screen taken by SpringBoard

`testControlCommandFTogglesFullScreenInTheReaderAndTheEditor` lost a ⌘F that was the third chord after launch. The
app was answering everything else within half a second. Inferred to be [SpringBoard](#a-f-taken-by-springboard), from the
earlier diagnosis; a `UI SHORTCUT` line in a later log would confirm it. The test now opens Find with
`openFindWithShortcut`.

**Seen once, not explained.** In the same test, a ⌃⌘F sent 2.5 seconds after the one that left full screen did nothing.
SpringBoard has no ⌃⌘F.

## 18 December 2026: the PDF page indicator was asserted between PDFKit's two answers

After a return to halfway down page 4, PDFKit first reports page 4 as current and then, within 200 ms and with no scroll, page
5, because all of page 5 is on screen below it. A slow runner saw the second answer. The test now accepts either and still
checks the reading anchor. The indicator can therefore show the page below the one a reader was returned to. That is PDFKit's
choice, and was left alone.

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

Local lanes only, with their output and the simulator runtime on an external SSD.

- **I/O error, not explained.** The `voiceover` lane printed nothing after launching an app, and eight minutes later
  the runner stopped with `[Errno 5] Input/output error`. The runner's own output file, on the same SSD, stopped short
  too. The SSD passed a read and write check afterwards. If it recurs, look at the SSD first: the file stopping short
  is the sign.
- **Reader tests on a loaded Mac.** Four `OverflowViewportTests` failed together while other builds took the load to
  90, and passed with nothing else running. The load is what was going on, not a cause shown.
- **`simctl shutdown all`** in a lane's own commands also stops other work's simulators. Name the simulator.
- **Free space.** `DownloadManagerTests.testOriginalBytesPersistAndCanBeRemoved` failed because a download's limit is
  lowered to the free space less 1 GiB, and the test had come to need 17 GiB free. Tests now set the free space they
  assume.
- **Seen once, not explained.** `testDocumentActionsVoiceOverJourney`: "focus stayed on Document actions Button", with
  no menu open seven seconds after the double tap.
- **Seen once, not investigated.** `testSubfolderSearchRecoversListingsInterruptedByAPeersDeadline`: a peer reported
  `timedOut`, not `connectionEnded`, with the load near 139.

## 22 November 2026: VoiceOver stepped past a document whose contents had just been replaced

`testCachedRefreshingAndFailureSpeech` waits for a banner to replace "Updating…", steps back to the top and reads
forward. Twice in about 57 local runs VoiceOver stepped from the bar above the document straight to the bar below it,
with the banner and document on screen.

**Fix.** A pass that meets nothing of the document is made again, three passes in all, three seconds apart, printing
`VO STEPPED PAST THE DOCUMENT`. The idea was that VoiceOver was still going by what had been on screen. In 60 runs made
to test it, the skip came back once and the second pass read everything.

**Not reproduced on demand** by erasing the simulator, a cold boot, a busy Mac, or pausing the app or VoiceOver for 160 ms
of every 200. The line three times in one log would show the idea wrong.

## 22 November 2026: a double tap VoiceOver did not take chose Refresh from the Document actions menu

`testDocumentActionsVoiceOverJourney` heard the Back button, not the menu's first item, and then never found
**Refresh**. It happened in 4 of 24, 1 of 24 and 1 of 36 local repeats, on `main` too, and not in CI.

**Cause.** The simulator now and then gives a touch to the app as well as to VoiceOver. The touch opens the menu, and
VoiceOver's own press then lands on Refresh, which the menu puts where the button was. A person's touches go to VoiceOver
alone.

**Why, found on 29 December 2026.** XCTest attaches a new virtual touchscreen for every tap. In the simulator's log
the finger normally goes down within a few milliseconds of that, and only VoiceOver sees it. When it goes down a frame
later (16 to 18 ms), the app gets the start of the touch too, but never its end: UIKit cancels it half a second later.
That was so for 31 of 32 touches that reached the app and none of 710 that did not. Nothing a test can set decides when
the finger goes down. On a row or a button, VoiceOver's press then opens nothing, because the app still has a finger
down, and a tap to focus can cut VoiceOver's phrase short. This failed
`testLongJSONAndSVGHaveReadOnlyVoiceOverPreviews` and `testImageViewerFailureRetryShareAndReturn` in local runs.

**Fix for rows and buttons, 29 December 2026.** The VoiceOver app records touches that UIKit cancels while VoiceOver is
on. Only when there is such a record is VoiceOver started again and the tap made again, printing
`VO TOUCH REACHED THE APP`. A double tap that opened nothing without a record still fails. Opening one row over and over
failed 3 times in 137 with only the first tap checked, and not once in 175 with this, which repeated 11 taps.

**Fix for the menu.** When speech lands on Back, the journey prints `VO DOUBLE TAP CHOSE REFRESH`, waits for the document
and opens the menu again.

**Tried, and does not work.** Waiting longer after VoiceOver starts: touches reached the app 6 and 8 seconds in. Double
tapping an empty part of the screen: nothing opened. Tapping the title, on the idea that VoiceOver activates whatever it
is on: nothing in 16 runs. Stepping forward from Back to find the button: it goes into the document's text.

**From the same runs.** A full lane needs a simulator no VoiceOver run has used: the key and Recents journeys leave state
behind. Straight after `simctl erase`, the first journey can fail with no speech; booting it and waiting four minutes
avoided that.

## 20 November 2026: a nightly on a slower runner image failed a spinner wait and a first launch

**The image.** On runner image 20261119.0378 the load did not fall during the settle wait (582 to 499, and 665 rising
to 817), where on 20261104.0337 it fell from 587 to 108 in six minutes. Mean load during tests was 102 to 499 against
46 to 214, and the VoiceOver tests took 1,294 to 1,736 seconds against 1,093 to 1,245. The busiest processes were the same,
so what held the load up was not identified. Hosted runners cannot be held on an older image.

**A spinner wait passed too soon.** `LoadingPlaceholder` shows its spinner after 1.5 seconds, so a wait for the activity
indicator to go can pass before there is one. Wait for the placeholder's text instead. Reproduced by pausing
WebKit's content processes for 180 ms in every 200 with preparation delayed 1.2 seconds.

**The VoiceOver lane's first launch timed out.** It is the slowest launch: 18 to 34 seconds on the older image, 50, 73
and one timeout on the newer. The class now launches the lightest fixture once with VoiceOver off and prints
`VO WARM LAUNCH took N s`. This rests on comparing logs and was not reproduced.

**The app reported in the foreground after Home.** The recording showed the Home screen within a second, but XCTest still
reported the foreground after five. `waitForBackground` allows 30 seconds and prints `BACKGROUND state`. Not reproduced.

**Budgets raised:** the method maximum from 240 to 360 seconds, VoiceOver execution from 30 to 45 minutes and its job from
60 to 90. The settle wait stayed: no longer bound was measured on the newer image.

## 20 November 2026: the menu journey read speech before VoiceOver opened the menu

The Document actions journey read `Document actions Button`, then `Download Button`, and never **Refresh**.

**Cause.** XCTest's tap waits for the app to idle, and the app is idle until VoiceOver acts on the double tap, 0.8 to 1.0
second later. The journey read speech in that gap, and its first step forward then left **Refresh** as the menu took
focus.

**Reproduce.** Pause `vot` for 160 ms in every 200, for 3 seconds, from 1.55 seconds after focus reaches the button. Starting
at the focus itself loses the double tap, and a solid pause gives `No speech available` instead.

**Fix.** `waitForSpeechToLeave` waits up to 30 seconds for speech to leave the control's phrase and prints
`VO FOCUS moved from <control> after N s`. Two checks still read speech straight after an action, the image viewer's
focus return and the Recents action. Neither has a recorded failure.

## 19 November 2026: an open menu holds XCTest's idle wait twice

A VoiceOver journey exceeded its allowance. The tap that opened **Document actions** and the next tap each waited 60
seconds for the app to idle (`App animations complete notification not received`). Once the menu closed, waits were
normal.

**Cause, in part.** On a starved main thread the menu can open without XCTest's idle check completing while it stays
open. A tracer found no UIKit animation left open, so what it waits for is not known.

**Reproduce.** Pause the app for 150 to 160 ms in every 200, for 15 to 20 seconds from the double tap: 2 of 5 runs stalled.

**Fix.** The menu has its own journey, which reaches it about 50 seconds in and has room for both waits: 360 seconds, against
79 to 120 unstalled. Double-tapping through SpringBoard's coordinates, to keep XCTest from waiting on the app, was tried
and does not work: VoiceOver ignores the taps and XCTest waits anyway. A third 60-second wait has not been seen.

## 18 November 2026: a fixed sleep read a reading anchor mid-correction

`OverflowViewportTests.testLargeFastJumpKeepsVisibleProseAnchorAndSourceReturnRestoresSameCharacter` read a position 36
points out, 3 times in 13 on an iPad simulator.

**Cause.** After a jump, each deferred block's correction runs for up to two seconds and its last shift can start another.
The test slept for two seconds and read in between. The reader was not at fault.

**Fix.** The test waits for a correction to start and then for a second with none active. Pausing the test host for 150 ms
in every 200 reproduces the old failure, 8 of 8.

**Still open.** With the host paused that hard, the fixed test failed 5 of 16 runs, 124 points out: the first correction ran out
of its two seconds, and the next one followed a table instead of the line of prose. That is a real limitation of the
reader, seen only there. One run was also 88 points out after returning from Source, never seen again or explained.

## 18 November 2026: shared stores on a device

Ten tests about windows sharing a store failed on a physical iPad and pass on every simulator.

**Cause.** The registries keyed files by `standardizedFileURL.path`, and Foundation drops a leading `/private` only once the
shorter path exists. A library in the temporary folder changed its key when its file was created. The app's own
library path has no `/private`, so released builds were not affected.

**Fix.** Every registry uses `LocalStoreKey`. Two tests use a `/private` folder that exists on each platform.

**Not fixed.** Seven reading-position tests failed in both device runs: two in `HTMLReadingPositionTests` (page zoom and root
zoom) and five in `OverflowViewportTests`. By hand, an HTML position held through text size, rotation and resizing.
They are not device evidence until someone looks into them. Most of the iPhone UI journeys also failed there, because
they expect one column ([UI journeys on an iPad](AUTOMATED_ACCEPTANCE.md#ui-journeys-on-an-ipad)).

## 17 November 2026: a killed VoiceOver journey left VoiceOver on for the key journey

The key journey tapped **Settings** and nothing happened. An earlier journey had exceeded its allowance.

**Cause.** XCTest kills the runner with the method, so nothing restores VoiceOver, and the next `setUp` recorded it as the
simulator's original state. Every later method logs `original=true`. Under VoiceOver a plain tap only moves focus. On 14
November the same failure had been read as a lost tap, and a second tap added, which could not help.

**Fix.** `setUp` turns VoiceOver off whenever it finds it on. **Reproduce** with a method that enables VoiceOver and sleeps
past its allowance.

## 17 November 2026: a download after a failed preview was refused once and not asked again

`testOneChannelServerLendsBrowsingToTransfersOnOneConnection` failed with `NIOSSHError.channelSetupRejected`.

**Cause.** A product race. A refused transfer asked again only if a browsing channel was still closing when it handled the
refusal. On a loaded host the close could arrive between the refusal and that check, before the server had freed the slot.

**Fix.** A transfer also waits and asks again when a channel closed within the last second (`slotReleaseAllowance`).
`testOneChannelDownloadRefusedAfterBrowsingClosedAsksAgain` forces the order. **Reproduce** with 16 busy processes on an
eight-core Mac: 4 of 40 runs.

## 17 November 2026: the post-boot settle wait is not dead time

Ten simulator-core jobs of one commit, alternating, five with no settle wait and five with the 480-second bound:

| | No wait | 480-second bound |
|---|---|---|
| Lane passed | 3 of 5 | 5 of 5 |
| 1-minute load at test start | 429–558 | 102–340 |
| Settle phase | 0 s | 257–485 s |
| Test phase, median | 903 s | 621 s |
| Job wall clock, median | 23.4 min | 23.0 min |

Without the wait the boot's load moves into the tests, so the job is no shorter and two failed. Measured on runner image
20261104.0337 and before simslim. The bound has not been tested again since either changed.

## 17 November 2026: CI cost audit and repeated work on `main`

From 3 to 16 November the Mac jobs used about 155 hours a week. They are not billed for a public repository; the cost
is shared capacity and waiting. 62 of 74 pushes to `main` repeated what a pull request had passed on the same tree, so a
push now skips every lane with such evidence.

- Evidence must match the exact tree, and `main` is compared with the last commit whose run passed. Comparing with the
  previous commit once let a workflow change through untested, when its own run had been cancelled.
- Nightly runs keep every lane. They refresh the build caches and catch a changed runner image on an unchanged tree.
- UI journeys start beside the quick lanes on a pull request. That gives feedback about 22 minutes sooner and costs about 4
  Mac-hours a week, because 10 of 78 such runs failed a quick lane first.

## 16 November 2026: iOS 27.0 does not deliver taps under the home indicator to folder rows

A journey tapped a row near the bottom of the screen, XCTest reported it hittable, and it did not open.

**Cause.** On iOS 27.0, two system views behind `.safeAreaBar(edge: .top)` stop UIKit's hit-testing where the bottom safe area
starts, so rows drawn under the home indicator take no taps. The app keeps `safeAreaBar`, so this is true for a person
on 27.0 too. iOS 27.2 opens the row at every point.

**Fix.** `revealFolderRow` scrolls until the row's centre is at least 44 points above the window's bottom edge. Requiring
the whole row to clear it fails for the last row of a list.

## 14 November 2026: an integration suite hang was a fixture teardown, not the transport change

`scripts/test-openssh.sh swift test …` stopped for ten minutes, in about one run in six.

**Cause.** `Process.waitUntilExit()` in the limited server's teardown never returned although the server had exited and
`isRunning` was false. Why is inside Foundation and was not established. CI had not hit it.

**Fix.** The teardown polls `isRunning` for up to 60 seconds, then kills the server and fails the test.

**Reading such a log.** `xctest` buffers its output, so the log stops well before the test that hung. The `limited-*` sshd logs
identify it, because a teardown copies its server's log only after the wait. `NIOSSHError.tcpShutdown` lines are ordinary
disconnects.

## 13 November 2026: Find focus regression needs phase-specific CI evidence

Hosted Find-focus tests failed a five-second wait. With each phase named, one run showed focus arriving after 13.99
seconds, with both expected states reached, and initial focus after 8.16. The tests assert which responder has focus, not how fast,
so they now allow 30 seconds. Keyboard-service XPC messages appear beside these failures; their part is not known.

## 10 November 2026: lost mode taps, ignored switch presses and idle waits traced to their causes

### Source-mode tap

A tap on Rendered/Source did nothing. **Cause:** UIKit moves a segmented control's selection when the touch ends and reports it
after the next commit. SwiftUI's `Picker` writes its binding back on every update, and one in between restores the old mode.
The reader updates several times in the two seconds after a document arrives, so a person could lose this tap too.

**Fix.** `ReadingModePicker` writes to the control only when the mode changed somewhere else. `ReaderBottomBarTests` replays
the order. With the app paused for 150 ms in every 200, 38 of 39 taps worked before and 60 of 60 after.

### Switch presses

A `UISwitch` acts only once its long-press recognizer has begun, which needs a 10 ms timer to fire between touch-down and
touch-up. If the main thread is busy until both are waiting, the switch does nothing. A longer hold only makes that less
likely. `pressSwitch` holds for half a second and presses again if the value does not change, printing `UI SWITCH`. The app is
not at fault, and a person's tap is lost only if the main thread stalls for all of it.

### Idle waits after Find closes

After Find closed, every `Wait for … to idle` in that launch took 60 seconds. **Cause:** UIKit animates whatever changes while the
keyboard hides, including the Find bar's own fade. Its layers are freed first, some animations never report stopping,
and XCTest counts starts against stops.

**Fix.** `ReaderFindBar` leaves at once. It had stalled within 2 to 19 closes in five of six runs; afterwards three runs of 60 closes
did not. Endless `_UILiquidLensView` animations are by design and do not hold XCTest's idle wait.

### `InvalidTransition` beside hosted failures

`InvalidTransition { phase: idle targetPhase: failed(deinit) }` is something the frameworks throw and catch while a
window with the reader's toolbar is taken down. XCTest prints it in place of the test's own error when the test throws within about
half a second of that. The assertion before it is the failure.

### A ⌘F taken by SpringBoard

SpringBoard takes ⌘F, ⌘G and ⇧⌘G until UIKit has registered the app's shortcuts, which happens after one of the first
few chords since launch, not always the first. The simulator's `backboardd` log then reads `KCMD: match in pid:`
SpringBoard. `openFindWithShortcut` repeats ⌘F until Find opens and logs `UI SHORTCUT` for each one lost.

## 9 November 2026: portrait library-overlay Tab report (PR #66)

**Open: neither reproduced nor explained.** On an iPad simulator in portrait, with a reader open, a run with injected
keys dismissed a missing link's alert with Escape and opened the library over the folder. The first Tab and Down showed no focus ring. A
second put the ring on Offline Files, while Down still moved the folder's selection beneath.

**What to know before trying again.** The keyboard router counts a focus move as made by Tab only if it arrives within one
second (`focusMoved(to:)` in `KeyboardCommands.swift`). Real presses took 1.48, 2.07 and 0.75 seconds. A move that passes
through no focus is forgotten as well. Either would give the reported symptom, but in these runs Tab always went to the
search field, so neither was shown.

**Input.** XCTest's `typeKey` drops focus about a second after each key, and the T3 device tool sends no hardware keys. Injecting
keys through SimulatorKit worked for PR #66 and later stopped delivering, with no error. A physical iPad with a keyboard is
the likely way forward.

## 9 November 2026: first shortcut after launch

UIKit registers the app's shortcuts only while a hardware keyboard is attached, and `typeKey` attaches a virtual one and
types at once. The registration arrived 48 ms after the first chord had been routed, so SpringBoard took ⌘F, ⌘G and ⇧⌘G. ⌘R,
⌥⌘U, ⇧⌘J and ⇧⌘. are not SpringBoard's and reach the app even as the first key. Tests send one of those first. A real keyboard
attached before launch should be registered before any key is pressed; that was not tested on a device.

## 8 November 2026: offline reader Back readiness race

`testLinkedReadersReleaseCoveredLeasesAndReverifyOnBackAndForeground` returned to the top, not to 500 points.

**Cause, inferred for the CI failure.** The test set its offset after the page had drawn but before the reader had restored its position
and begun recording scrolls, so the reader recorded 0 and later restored that. A fixture that holds the renderer's completion
shows the same thing on demand.

**Fix.** The test waits until the reader has restored its position and is recording. It is still fragile on a loaded Mac, where
WebKit has taken 27 seconds to start a content process.

## 7 November 2026: folder-row reader landing

Opening a document from a row low on the screen left VoiceOver on Source or Rendered in 6 of 8 launches. An app bug.

**Cause.** The row and the loading placeholder go away with no named target, so VoiceOver chooses for itself.

**Fix.** The reader's title is a native label that stays while the document loads. Once the push has completed and the label
has a window, the reader posts one `screenChanged` naming it. 8 of 8 then started at the top, some after touching the
bottom bar for up to 0.86 seconds. It posts once, so later layout never pulls focus back.

**Tried, and does not work.** `accessibilityDefaultFocus` with a focus request on appearing; the SwiftUI toolbar focus
binding from `viewDidAppear`; posting earlier, from `viewIsAppearing`.

**Reading such a failure.** Use the focus log, not speech: `currentSpeech()` kept the old row's phrase for 30 seconds after the title
had focus. The title was still missed once in CI on [18 December](#18-december-2026-three-different-voiceover-failures).

## 5 November 2026: nightly VoiceOver and playback failures

### SVG placeholder focus

The journey swiped while VoiceOver was still on `Preparing image…`, and the swipe went past the image to **Find in Source**.
VoiceOver moves to the image by itself, about five seconds later on iOS 27.0. The journey now waits for the placeholder to go
and for focus to settle. Someone who swipes in the moment the image replaces the placeholder can still skip it; the app
was left alone, because announcing the image would interrupt a person who had already moved on.

**Reproduce.** Pause each new WebKit content process for 7 seconds and move focus to the placeholder.

### Playback background rate

`testMediaViewStopsWhenAppBackgrounds` found a player with no item and a rate of 1, four times on hosted runners.
**Cause not established.** An `AVPlayer` with no item keeps a rate of 1 after `play()`, which fits a test that played a player
the app had already emptied, but no log shows which player it was. 380 local runs did not reproduce it.

The test now waits for a player with an item, and then for one with no item and a rate of 0. A player that keeps playing still
fails and prints its state. None of the next 64 jobs failed.

### First line not reached

VoiceOver landed on the third line of the JSON sample and stayed there. An app bug: the reader named line 1 and never checked
that VoiceOver went there. Why nothing sent it back in that run is not known.

**Fix.** `VoiceOverLandingWatch` checks for six seconds after the document arrives and names line 1 again, up to twice, if focus
rests on another line for 1.25 seconds. It stops once focus reaches a different line, since a person chose that, and does
nothing at a saved position. The start of the wrong line can still be heard. Someone who means to stay on the line they
landed on is moved within those six seconds.

App-only pull requests do not run the VoiceOver lane, so a change like this meets it on `main` or in the nightly, unless
`full-acceptance` is set.

## Runner load and post-boot settling

- **The boot is the load spike.** On three-CPU runners the 1-minute load reaches 400 to 600 after a simulator boots, from
  widget extensions and system services, and fell to 40 to 150 within 10 to 15 minutes. Screen recording is not a
  significant cost.
- **A shorter wait failed.** A 90-second bound, tried on 3 November, started the UI journeys at a load of 530 and the first long one
  exceeded its allowance. See [the controlled comparison](#17-november-2026-the-post-boot-settle-wait-is-not-dead-time).
- **A slow boot is not a hung one.** Of 266 boots from 3 to 9 November the median took 104 seconds, 20 took more than three
  minutes and the slowest took 298. One was stopped at the old 300-second bound with the load at 512. The bound is 600.
- **WebKit starts slowly.** GPU and WebContent processes have taken 13 to 27 seconds to launch, which exhausted the app's own
  15-second HTML guard more than once. That guard is now 30 seconds; SVG keeps 15 and Markdown 20.
- **Neural Engine models compile once.** With a purged cache, Vision's first compile took a whole 30-second OCR budget on an Apple
  silicon Mac.
- **Ending an app can take over a minute** between UI tests. That is XCTest's own work, and the app registers nothing that would
  slow it. Treat it as infrastructure once the log shows it.
- **UI-tested apps launch with `OS_ACTIVITY_DT_MODE=NO`.** Without it XCTest's logging of every attribute goes to stderr, xcodebuild
  drains it too slowly, and the app's main thread blocks in `writev` while XCTest waits for an answer.

## Saved-index automatic switch

A tap on **Update Automatically** had no effect. The likely cause is under [Switch presses](#switch-presses), found later. A touch on a
row that is still moving is also swallowed without an error, and after a build the list inserts rows above the switch. The
journey waits until the switch's frame reads the same twice.

## First VoiceOver speech

Seven journeys failed with `No speech available` between 18 October and 4 November, all at the first read after VoiceOver
started.

**Cause.** `currentSpeech()` asks for VoiceOver's last phrase without waiting, and `enable()` returns before the
simulator's `vot` process can answer. A read also fails while `vot` is too busy to reply. Launching with VoiceOver
already on only changes the timing.

**Reproduce.** Pause `vot` with `SIGSTOP`: `enable()` still returns, and reads fail in about a second for as long as the pause
lasts. `moveForward()` is no use as a wait: it fails after about 3.3 seconds, or returns the pending `VoiceOver on`.

**Fix.** The first read after each enable waits up to 30 seconds, prints `VO FIRST SPEECH after N s`, and otherwise fails
as `VoiceOverNeverSpoke`. It accepts any phrase, and no assertion depends on it. The 30 seconds is a budget, not a measurement.
It has been exceeded since: see [18 December](#18-december-2026-three-different-voiceover-failures).

## Reader loading focus

An app bug. When a document replaced `Reading document…` while VoiceOver was on that placeholder, focus landed partway
down or near the end. The reader now posts `screenChanged` when the placeholder goes, and
`testFocusStartsAtTheTopOfADocumentThatLoadsSlowly` covers it with a 3-second read. VoiceOver often starts on Back as a
result, about five swipes before the content.

### Fast-load focus

VoiceOver could still land on the JSON sample's third line, which is taller than the screen. **Cause.** When VoiceOver has to choose for
itself, a line that covers the screen wins. That happens when the focused element goes away with no target named, and when syntax
colours replace the text while VoiceOver is still acting on a target: 2 of 7 runs with colours 300 ms after the screen
change, and none of 7 without.

**Fix.** The reader names the first line, at least 1.5 seconds after opening and 250 ms after the placeholder goes, and again when
colours arrive within 10 seconds. It posts nothing away from the top, which would lose a saved position. 32 of 32 fixture
runs then reached line 1.

**Tried, and does not work.** Hiding the placeholder and announcing it, which removes only the first trigger. Naming the text view
as the target: VoiceOver once chose the third line that way.

**Limits.** A swipe in the moments after opening can be interrupted by the move. Rendered Markdown, HTML and SVG were not measured
for this. See also [First line not reached](#first-line-not-reached).

## Editor keystroke timing

A test held the slowest of 40 keystrokes to 8 ms by the clock and failed at 9.8 ms with no editor change. Pausing the test host for
6 ms in every 10 failed it 3 of 3 times. Yet with the optimisation it protects removed, the slowest keystroke took 4.4 ms and
the test passed. It now counts `charactersCompared`, which must be the same in a 256 KiB and a 2 MiB file, and measures the main
thread's time on the CPU.

## Editor timing by work

The other four editor benchmarks had the same fault. Each now holds the work to a count that must not grow with the document
(`charactersRecoloured`, `stretchesCompared`, `charactersReadForIndentation`, `charactersCompared`), and `Timings`
asserts two times against the old limit:

- the **median of the main thread's time on the CPU**, for the work;
- the **fastest sample by the clock**, for a wait on a lock, I/O or another thread, which CPU time leaves out. A starved runner
  slows some samples; a blocking call slows every one.

Checked by breaking the editor on purpose:

| Change to the editor | Old tests | New tests |
|---|---|---|
| None, host paused at random | pass | pass |
| Every colour laid on again | pass | fail on the count |
| Colours compared a character at a time | pass | fail on the count |
| Return finds its line from the top of the file | pass | fail on the count |
| Return copies the whole text | pass | fail on CPU time |
| A 20 ms wait in each pass, Return or keystroke | fail | fail on the fastest by the clock |
| A 20 ms wait only after a line break | pass | fail on the fastest by the clock |

**Limits.** A runner that starves every sample still fails, and the message says so. A wait shorter than the limit in every
sample passes. `stretchesCompared` depends on the test file having six colours a line, so a grammar change can alter it.

## Test races, fixed

Failures whose cause was in the test. None needed an app change, and each is only useful as a pattern to recognise.

| Test or symptom | What it had assumed |
|---|---|
| `testEnteringDemoInOneWindowKeepsAnotherWindowsDownloadRunning` (14 November) | That a fake records a cancellation before the queue marks the item interrupted |
| `testGrowthBeyondInitialStatIsRejectedWhileReceiving` (14 November) | That two concurrent reads arrive in order. The fake now answers by offset |
| `testAnIndexKeepsOnlyWhatItCanReadAndStopsListingThere` (12 November) | That the first folder's listing finishes before later ones start |
| `testOverlappingFilesCommitInWalkOrderWithinTheWindow` (8 November) | That transfers with 0 to 18 ms delays overlap. They are now held until all have started |
| `testExplicitTransfersOutsideTheStartingFolderStayWithinTheChosenItem` (7 November), `busy` | That a rejected save has released its slot when it throws. Join `waitForCancelledTransfer` first |
| `testStopDuringPreparationCannotPublishAPlayer` (4 November) | That AVFoundation reports a cancelled load as `CancellationError`, not `AVError.operationCancelled`. The app now checks for cancellation first |
| Search dismissal (13 November) | That the button is labelled **Close**. iOS also calls it **Cancel** |
| A tap covered by a toolbar (8 November) | That a row inside the list's frame is visible. The list extends under the reader's bottom bar |
| Swipes that did not scroll a form (9 November) | That a swipe starting in the middle of the screen misses the keyboard |
| Result missing, `xcresult/log count mismatch` (14 November) | That a result line is never split by a system log line. The parser removes complete records wherever they fall |
| Share sheet empty after 5 seconds (1 November) | That a list from another process is ready when its popover is. It has 30 seconds |
| Hittable check with infinite geometry (October) | That a just-launched app's hierarchy has sizes. The wait requires finite ones |
