# Cold-reader performance investigation

What makes a document slow to open or scroll in the reader, what was changed, what was tried and
dropped, and the figures behind the constants in the code. Long documents come first, then earlier
work, then [how to reproduce it](#reproduction). Unless a section says otherwise, its figures are from a
simulator: expect the same proportions on a phone, not the same times.

Offscreen code and table labels can release rich content after layout. Initial measurement and peak memory on a physical device need separate measurements. The [viewport regressions](../Tests/RemoteFilesCoreTests/OverflowViewportTests.swift) exercise geometry, selection and retained scroll positions.

## Long documents: views for the parts near the screen (5 December 2026)

**What was wrong.** On an iPhone 17 Pro a 2 MiB Markdown file of about 7,700 blocks took a very long
time to open and then the app was ended. The renderer builds a view for every block it is given, and
the reader gave it the whole document. In a debug build on the iPhone 18 Pro simulator (iOS 27.2) on
a MacBook Air (M3, 16 GB) each block cost about 1.2 ms and 0.45 MiB, so 2 MiB of prose in about
9,500 blocks took 10 to 12 seconds and about 4.4 GiB before anything was shown. No crash report was
found on the phone; memory is the inference from these figures.

**What the reader does now.** `DocumentTextIndex` divides a document that costs more than 4,000 to
lay out, where a table cell costs 1 and any other leaf block 4: a thousand paragraphs, or 4,000
cells. It is divided into pieces at block boundaries (`LongDocument.plan`): about 8 blocks each,
ending after 4 before a heading so that most pieces begin where a section does, between two items
of one list only after 12, and between two blocks of one quotation only after 24, because the rule
down a quotation's side breaks where two pieces meet. A table and everything within one list item
stay whole. Headings, Find results and links point into the piece that holds them.
`LongDocumentView` gives each piece a slot in a layout of its own (`LongDocumentStack`). A piece
with views is measured in the same layout pass; every other slot is empty, with the height it had
when last shown or an estimate from its characters and blocks, corrected by the pieces measured so
far. Views for pieces out of sight are also held to a cost of 8,000 between them, which only a run
of very wide tables reaches.

**Which pieces have views, and when they get them.** Giving a piece its views stops the main
thread while the renderer builds it, and a scroll in flight shows every such stop. A first version
built each piece as the screen reached it, which on an iPhone 17 Pro showed "a little bit of stutter
and blanking". These rules replaced it, measured with the 2 MiB document in a release build on the
simulator.

*Only the pieces with views are in the view tree.* A slot for each of 3,000 pieces, most of them
empty, made each change of which pieces had views cost time in proportion to the document: the
work for one jump in a 560-piece document went from 203 ms to 90 ms. The stack lays out the pieces
without views by arithmetic. A layout value set inside a view wrapped in `.equatable()` doesn't
reach the layout, so the piece's index is set outside the wrapper.

*A paragraph costs less to build.* The renderer laid each paragraph out three times, the first two
with no text in it, and gave every paragraph a link overlay and an attachment overlay whether or
not it held either (see `Vendor/Textual/UPSTREAM.md`). Moving a screen at a time through the
document with nothing else on the main thread, a piece of eight paragraphs took 39 to 42 ms of it
before and 25 to 32 ms after. With twelve screens of pieces kept instead of four it took 48 to
54 ms before, because those overlays were laid out again in every piece each time one was added,
and 29 to 33 ms after. A piece now has its full height at its first layout.

*Text is built where a scroll will stop, not where it passes.* While the document is at rest, or
within 16 points of where it will stop, the pieces within eight screens of the screen are given
views, with 30 ms between one and the next once the screen itself is full so that a finger arriving
isn't kept waiting; a piece once given views keeps them within ten screens. A hard flick carried
five to six screens in these tests, so it stops among text that is there and a flick back finds
the text it left. When the finger leaves a scroll, SwiftUI says where it will stop
(`ScrollTargetBehavior`, which here changes nothing). If that is beyond the pieces with views, the
ones it will stop among are built in one go (the screenful it stops at and the two screens before
it, where a scroll is slow enough for text to be made out: it moves each second twice what it has
left to go) and nothing it passes on the way is. They are built once no text is on screen, so the
stop can't be seen; when they adjoin the pieces already there, there is no such moment and they are
built as the finger leaves. Five or six pieces built together took 46 to 85 ms, little more than
one, so a zone comes in batches of about eight pieces of prose and a costly piece comes alone. Under a finger the pieces within one screen are built as before, except in the first 150 ms,
when the finger may be flicking on.

| Fifteen hard flicks by touch (680 points in 70 ms, about 4,900 points of travel each) | Before | After |
| --- | ---: | ---: |
| Pieces built while the text was moving | 85 | 0 |
| Frames longer than 25 ms with a piece built in them and text moving | 40 | 0 |
| Frames with less than half the screen covered by text | 0 | 0 |
| Pieces with views at most | 12 | 30 |

Release build of the test host, iPhone 18 Pro simulator (iOS 27.2), MacBook Air (M3, 16 GB),
5 December 2026. "Before" is the first version's rule with the renderer changes in; "after" builds
its 42 to 44 pieces once each flick has all but stopped.

*Where no text is built, lines are drawn.* Flick after flick on the phone carried past everything
built and showed "quite a lot of blanking". Text can't be built at that pace, a piece taking a frame
or more on the phone for less than half a screen of text. So the pieces a scroll crosses that have no
views are drawn as grey bars down to their foot, one for each line the piece is expected to have
(`LongDocumentEstimate.lines`). They are shape layers behind the stack, one a piece and no taller
than 800 points, placed in the same frame as the scroll position changes, and begun only while a
finger is down or a scroll under way. Placing them took 0.02 to 0.07 ms a move. With flicks sent by
the simulator driver before the last had stopped, 233 of 2,351 frames in motion had less than half
the screen covered by text; with the lines none of 2,329 had less than 90% covered by text or lines.

*What a finger needs.* These limits come from an iPhone 17 Pro flung by hand in a release trial build
that logged each change of the scroll position. In 184 flicks the finger was down for 49 ms from its
first move (32 to 71) and away for 0.22 seconds (0.17 to 0.30).

- A finger that comes down where no text is built gets none for 80 ms, nor while it moves at 2,000
  points a second or more (`fingerMayFlickOn`). Text had been built under a finger and dropped again
  106 times in those 184 flicks; with the rule, twice in 44.
- When the screen is already past everything built, the pieces a flick will land among wait until the
  scroll has been left alone for a third of a second, unless it has under four and a half screens to
  go. At a fifth of a second the wait ran out just before the next flick came, and 57 frames were late
  for it.
- With nothing moved for 50 ms a finger is taken to have stopped, because the gesture goes on giving
  the speed of its last move.

With all three, 180 flicks through Latin prose, Japanese and Chinese text and code listings left no
moving frame with less than 91% of the screen covered by text, lines or pictures.

*Measuring it.* The simulator driver reads the app's whole accessibility tree on the main thread
before and after each gesture, for longer the more text has views. Those reads were a quarter of the
main thread's time and were first counted as the reader's own stalls, which made a wider kept region
and building ahead of a flick look worse than they are. So the cost of a piece is measured with no
driver, by moving the scroll position from the test and timing the main run loop's turns. XCTest's
scrolling measurement reported a frame count of zero each time, so its lack of hitches isn't relied
on. Instruments records the phone only over a cable, and lost every recording of a hand flinging.

**Keeping the screen still.** When a piece above the screen takes its real height, everything under
it moves. The stack tells `LongDocumentKeeper` each layout it makes; the keeper finds the first
piece in view whose height is unchanged, one with views before an empty one, and moves the scroll
position so that piece stays where it was. The move is made in a UIKit view's `layoutSubviews` in
the same frame, by setting `contentOffset`, which leaves a scroll in flight to carry on. A place
being restored, a turned device or a new text size is held as a piece and a fraction of it until
the pieces around it settle, for at most five seconds or until the reader scrolls. A heading or
Find result asked for in that time ends the hold: the pieces are built around a place held, so
without that the screen at the heading stayed blank until it was touched
(`testAHeadingAskedForWhileAPlaceIsBeingRestoredIsWhereTheScreenStays`).

At rest the pieces further out are built with a pause of 25 ms or more between them, counted from when
the last piece had its views. Counted from the asking instead, a scroll that ended with no finger on
it left the text further out unbuilt in 7 of 16 cases
(`testTextFurtherOutIsBuiltWhereverAScrollWithNoFingerEnds`).

A piece with views is preferred to an empty one because, until the renderer was changed, a piece
newly given views was briefly a tenth of its height. Kept by an empty piece above it, a heading
drifted six pieces up the document and went on drifting. The rule stays for any piece whose height
changes after its first layout.

| | Laid out at once | In pieces |
| --- | ---: | ---: |
| 2 MiB of prose in 1,457 pieces: shown after | 10 to 12 s | 0.4 to 0.5 s |
| Memory added once it has come to rest, with eight screens built below the first | about 4,400 MiB | 55 MiB |
| 900 KB: a heading half-way through, shown after | at once | 0.11 s |
| Scrolling up 9,000 points from that heading, through pieces not yet measured | | 0 of 212 frames with text out of place |
| 700 KB with images in 526 pieces, read to the end: most memory added on the way | | 34 MiB |
| Pieces with views at once | all | 6 on opening (8.5 screens of them), 24 at most (20 screens) |

Debug build, iPhone 18 Pro simulator (iOS 27.2), MacBook Air (M3, 16 GB), 5 December 2026, from
`LongDocumentViewTests`; the footprint is the process's `phys_footprint`. The 0.3 s runs from
handing the parsed document to the view, and parsing, which is the same either way, comes before
it. A frame counts as out of place when text that kept its height moved by other than what was
scrolled since the frame before, sampled from a display link.

**Where the line is.** A document below it is laid out at once, with everything that brings: one
selection across the whole text, reading positions exact to the character after a change of width,
and the deferred code and table regions that `OverflowViewportTests` covers. At the line that costs
about 1.2 seconds and 450 MiB for prose in this build, and 3 seconds and 420 MiB for one table of
4,000 cells. A first version divided at 400 blocks and counted a cell as a block, which put a
24-section document with small tables on the new path and took those properties from documents that
had never been slow. Cells measured about a quarter of a paragraph's memory, hence the weight.

**What was tried first.** Each was built and measured with the same 2 MiB document.

| Approach | Result |
| --- | --- |
| `LazyVStack` of pieces | No frame out of place and exact jumps, but it keeps every row it has shown: 580 MiB after reading to the end |
| `LazyVStack` whose rows drop their content when they leave | Flat memory, but it loses its place scrolling back: blank frames, and a content size that shrinks under the reader |
| `List` | Row estimates far from the heights; hundreds of frames out of place, and jumps that don't land |
| `VStack` with `scrollPosition(id:)` | SwiftUI doesn't keep the place when a row above changes height |
| `VStack`, moving the scroll view from a row's geometry change | The move arrives a frame late |

**Limits.** [Long documents](READER.md#long-documents) lists what a divided document gives up. One
table of more than 4,000 cells, or one list item of more than 1,000 blocks, is refused
([structure limits](MARKDOWN_RENDERING.md#structure-limits)): one piece measured 150 MiB and 1.1 s as
a table of 1,500 cells, 420 MiB and 3.0 s as one of 4,000, and 280 MiB and 1.7 s as a list item of
1,500 blocks.

`LongDocumentTests` covers the division and the geometry, and `LongDocumentViewTests` hosts the
reader with the 2 MiB document.

**On the phone.** Instruments (Animation Hitches) recorded an iPhone 17 Pro while a UI test flicked
the 2 MiB document thirteen times at 9,000 points a second. With the text moving faster than a line or
so a frame, one frame was late, by 8 ms, for the app's own work. Each flick ended with two to five
frames late by 17 ms, the pieces further out being built, as intended. Memory peaked at 133 MB. An
iPad Pro 11-inch (M5) passed the same hand checks. VoiceOver through a long document has not been
checked on a device.

### Follow-up: code listings as cheap as prose (6 December 2026)

**What was wrong.** A 1 ms `sample` profile of a Release build (`ENABLE_TESTABILITY=YES`) on the
iPhone 18 Pro simulator (iOS 27.2) jumping through 60- to 140-line Swift listings isolated five
compounding causes:

1. **Monolithic ARGB backing stores rasterized on the main thread (52% of baseline main-thread CPU).**
   A 140-line `SwiftUI.Text` (~2,200 pt tall, ~6,600 px at 3×) inside `Overflow` allocates one
   synchronous `CGDrawingLayer` backing store in `CABackingStoreUpdate_`. Plain monochrome text uses
   an 8-bit `A8` mask (~7 MiB), while syntax-highlighted colors force 32-bit `ARGB` (~27–30 MiB per
   listing, 4× memory and bandwidth), rasterizing all 140 lines even when only ~35 are visible.
2. **Two to three full builds per listing (13% of baseline CPU, plus a second full rasterization).**
   `HighlightedTextFragment` mounted plain text on frame 1, then `.task` set `tokens = [plain]`
   before awaiting Prism (triggering a wasted second build on every fence, even unlabelled or unknown
   ones), then published Prism tokens to run token-by-token `AttributedString.append` (`replaceSubrange`)
   on `@MainActor`.
3. **Deep `ConcatenatedTextStorage` recursion (~18% of baseline CPU).** `TextBuilder` mapped every
   syntax run into a separate `Text(AttributedString(slice))` and reduced with `+`, producing a
   >500-frame recursive `ConcatenatedTextStorage.resolve` chain (truncating `sample`'s stack walker).
4. **Oversized code pieces, underestimated heights, and `Overflow` retirement churn.** `LongDocument.plan`
   cut only by block count (packing up to 8 listings / ~800 lines into one piece in pure-listing
   documents) and estimated height from character wrap without counting hard newlines. Meanwhile
   `LongDocumentView` passed `viewportOverflowRendering`, leaving `Overflow`'s 250 ms offscreen
   retirement active so code blocks in prebuilt `restScreens` pieces were built, retired 250 ms
   later, and rebuilt from scratch on scroll.
5. **Extra CoreText typeset pass on frame 1 (`BlockVStack`).** Before `BlockSpacingKey` preferences
   arrived on frame 1, `BlockVStackLayout.makeCache` fell back to `subview.spacing.distance(...)`,
   forcing CoreText to typeset every block (85 of 188 layout samples after fixing 1–4) for spacing
   replaced on the next update.

**What changed.** Highlighted runs are coalesced into one `Text`, highlighting makes one pass off the
main thread and is skipped for plain and unknown languages, and a tall listing is mounted in chunks of
about 24 lines near the screen ([Textual patches](../Vendor/Textual/UPSTREAM.md)). `LongDocument` also
ends a piece after 60 code lines and estimates code by its lines. Reading positions are saved
independently of where pieces are cut (`"piece-v2"`), and older ones are translated.

**Before and after (Release simulator, iPhone 18 Pro, iOS 27.2, main run-loop turns ≥ 8 ms).** Four
cold jumps, one warm return and one 4-screen scroll within the pieces built at rest, with unique
listings per block, from a temporary harness that is not kept.

| Fixture | Baseline cold jump peaks / over-16 ms | After cold jump peaks / over-16 ms | Baseline `WITHIN_REST` | After `WITHIN_REST` | Baseline mem | After mem (standalone run) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `prose-900k` | 32–519 ms / 77–1,049 ms | 25–131 ms / 25–162 ms | 339 ms / 793 ms | 26 ms / 26 ms | 85–90 MiB | 82–87 MiB |
| `plain-mixed-1200b` | 47–138 ms / 144–335 ms | 16–31 ms / 0–41 ms | 107 ms / 290 ms | 33 ms / 33 ms | 77–79 MiB | 80–82 MiB |
| `unknown-mixed-1200b` | 64–223 ms / 143–413 ms | 17–73 ms / 17–166 ms | 234 ms / 340 ms | 30 ms / 30 ms | 77–79 MiB | 85–86 MiB |
| `swift-mixed-1200b` | 85–371 ms / 360–1,275 ms | 33–81 ms / 74–205 ms | 384 ms / 944 ms | 43 ms / 43 ms | 116–164 MiB | 95–100 MiB |
| `swift-pure-1050b` | 290–1,131 ms / 1,006–2,062 ms | 42–80 ms / 82–179 ms | — | 41 ms / 41 ms | 349–438 MiB | 113–118 MiB |

**On the phone (iPhone 17 Pro, Release, flung by hand).** Main run-loop turns of 10 ms or more, logged
in a trial build:

| Fixture | Flicks | Landing turns, median / max | Coasting frame, p50 / p99 / max | Least of the screen covered | `phys_footprint` |
| --- | ---: | ---: | ---: | ---: | ---: |
| Listings, previous build | — | 41 + 71 ms in successive frames | — | — | — |
| `swift-mixed-1200b` (40,825 Swift lines) | 63 | 12.2 / 31.0 ms | 12.4 / 16.9 / 32.7 ms | 96.6% | 45–123 MiB |
| `swift-pure-1050b` (107,389 Swift lines) | 24 | 11.7 / 36.5 ms | 12.4 / 16.7 / 20.8 ms | 97.4% | 79–151 MiB |
| `prose` (~1.8 MiB, same build and hand) | 20 | 26.6 / 32.5 ms | 12.5 / 16.7 / 26.2 ms | 93.3% | 95–138 MiB |

Dragging the scroll indicator's thumb had stalled the main thread for 40–193 ms a turn, because UIKit
then reports a pan velocity of 0. `LongDocumentKeeper` now uses the larger of that and the speed it
observes. Flinging listings on an iPad and VoiceOver through chunked listings have not been checked on
hardware.

### Follow-up: native CoreText prose rendering (7 December 2026)

**What was wrong.** A 1 ms `sample` profile of a Release build (`ENABLE_TESTABILITY=YES`) on the
iPhone 18 Pro simulator (iOS 27.2) across plain prose (`prose-900k`, `prose-1900k`), rich prose
(`prose-rich-900k` with headings, inline formatting, links, lists and blockquotes), long-paragraph
prose (`prose-long-para-900k`), and undivided prose (`160 KiB`) showed the inverse of the
code-listing profile:

1. **SwiftUI `AG::Graph::update` dominated prose (80–84% of busy main-thread CPU; raster was only 6.7–10.0%).**
   Mounting a single 8-block prose piece constructed ~50–120 SwiftUI view/preference/layout nodes
   (`DynamicPreferenceCombiner` accounted for 1,676 of 3,006 busy plain samples and 1,272 of 3,632
   busy rich samples; `BlockVStackLayout`/`Group(subviews:)` took 507–560 plain and 1,470 rich;
   `TextLayoutQuery` took 572 plain and 592 rich; `GeometryReader` took 266 plain and 167 rich).
   Piece builds scaled linearly (~8–10 ms per plain piece, ~12 ms per rich piece).
2. **Eager `UITextInteraction` setup per mounted piece**, even for pieces nobody touches.
3. **Undivided scrolling re-read the whole document every frame.** `recordReadingAnchor()` on every
   scroll-geometry change reached `TextSelectionModel.hasText`, which walks every SwiftUI
   `Text.Layout` through `Mirror`: a 400–500 ms peak per frame on 160 KiB.
4. **Long-paragraph documents bypassed division.** An 850-paragraph, 901 KiB prose document stays
   under `dividedAbove = 4,000` (structural cost 3,400), so it opened undivided in about 8 s and
   allocated about 1.4 GiB.

**What changed.** On iOS, content that is only prose is laid out with CoreText in one `UIView` per piece
(`ProseText`, [Textual patches](../Vendor/Textual/UPSTREAM.md)), which installs its `UITextInteraction`
at the first touch. `LongDocument` also divides a document with more than 250,000 UTF-16 units of prose
(`dividedAboveProseLength`), and ends a piece at 3,200.

**Before and after (Release simulator, iPhone 18 Pro, iOS 27.2).** Medians of three interleaved runs
with a temporary harness, not kept. Turns are main run-loop turns; "over 16 ms" sums the turns that
exceeded 16 ms.

| Fixture / metric | Baseline (`b41014e`) | After | Change |
| --- | ---: | ---: | ---: |
| `prose-900k` cold jumps: mean peak / over 16 ms | 42.5 / 513.6 ms | 19.4 / 69.8 ms | 2.2× / 7.4× |
| `prose-900k` warm 25% / within rest / rest-piece peak | 58.8 / 31.8 / 18.1 ms | 24.2 / 12.6 / 12.8 ms | 1.4–2.5× |
| `prose-900k` memory delta | +39.7 MiB | +17.8 MiB | −55% |
| `prose-1900k` cold jumps: mean peak / over 16 ms | 46.2 / 585.4 ms | 21.9 / 87.5 ms | 2.1× / 6.7× |
| `prose-1900k` memory delta | +36.1 MiB | +13.0 MiB | −64% |
| `prose-rich-900k` open peak / over 16 ms | 58.6 / 125.2 ms | 28.5 / 28.5 ms | 2.1× / 4.4× |
| `prose-rich-900k` cold jumps: mean peak / over 16 ms | 74.5 / 1,517 ms | 22.8 / 84.6 ms | 3.3× / 18× |
| `prose-rich-900k` memory delta | +93.2 MiB | +36.4 MiB | −61% |
| `prose-long-para-900k` open / memory delta | 7,779 ms / +1,405 MiB | 22.3 ms / −3.7 MiB | 349× |
| `prose-long-para-900k` within rest peak | 1,589 ms | 15.0 ms | 106× |
| Undivided 160 KiB open / 80-frame scroll peak | 1,939 / 517 ms | 232 / 2.4 ms | 8.3× / 216× |
| Piece builds, plain `n = 1, 4, 8` | 6.7 / 48.3 / 66.5 ms | 2.9 / 19.8 / 23.5 ms | 2.3–2.8× |
| Piece builds, rich `n = 1, 4, 8` | 33.9 / 66.9 / 91.0 ms | 11.6 / 22.9 / 31.8 ms | 2.9× |
| Teardown of 30 pieces (`drop30` / `swap30->1`) | 32.0 / 48.6 ms | 17.2 / 21.5 ms | 1.9–2.3× |
| Turns over 16 ms, summed over every scenario above | 21,636 ms | 662 ms | 33× |

**What else was tried.** Each part of a broader first version was removed in turn and the same
benchmark rerun. Without the CoreText renderer, divided prose kept 5% of the gain. A lean SwiftUI
path (one `Text` per block in a `VStack`, keeping selection) kept 50% of the divided-prose gain and
34% of the piece-build gain, and still opened undivided 160 KiB in 2.4 s. A TextKit 2 `UITextView`
per piece kept 67% of the divided-prose gain, built pieces more slowly than the baseline, and did not
reduce memory. Debouncing undivided anchor capture, an anchor-only recorder, the Textual fast paths
for `TextLinkInteraction`, `WithAttachments`, `WithInlineStyle` and `TextSelectionModel.hasText`, and
skipping no-op spacing relayouts each changed no measured group by more than 4% once the renderer
was in place, so they are not included. Removing the renderer's two caches left medians unchanged
but brought back 50–87 ms scroll turns and an 806 ms open in two of three undivided runs, so they
stay.

Physical iPhone and iPad flinging, real touch selection gestures and VoiceOver Links rotor traversal
remain to be checked on hardware.

### Follow-up: scrolling a document laid out at once (7 December 2026)

**What was wrong.** `PREVIEW_STATUS.md` (110 KB, 485 lines, a table and a code block; now only in Git, at `9ad353c`) is below both
division thresholds and not eligible for the native prose renderer, so it is laid out at once with
SwiftUI's text. Scrolling it stuttered in a way that read as flicker. Flung in the hosted reader on the
iPhone 18 Pro simulator (iOS 27.2), Release build with testability, half the frames were late, and a
1 ms `sample` put 65% of the main thread in `DocumentScrollPreservation`'s scroll-geometry action:
`OverflowGeometryCache.recordReadingAnchor()` → `TextSelectionModel.hasText` →
`LiveTextLayout.contents`, which materializes a paragraph's text through `Mirror`, for all 232
paragraphs on every frame. Each layout caches that text, but the selection overlay handed the model a
new `LiveTextLayoutCollection` every frame: its equality compared the `Text.LayoutKey` anchors, which
change as the content scrolls, and the origins resolved from them, which differ by about 1e-12 pt of
rounding although no paragraph moved.

**What changed.** The collection is equal when each layout and its resolved origin are, and an
origin is snapped to 1/1024 pt as it is resolved, so that rounding doesn't count and equality stays
exact for the macOS selection path, which compares successive collections. The model keeps the
collection, and the text it has already materialized, across a scroll
([Textual patches](../Vendor/Textual/UPSTREAM.md)).
`OverflowViewportTests.testScrollingKeepsTheSelectionModelsLayoutCollection` scrolls a document of this
kind and fails without the change.

| Four flings of 825 frames, two interleaved passes, frames over 20 ms | Before | After |
| --- | ---: | ---: |
| Pass 1 | 424–454 per fling | 0 |
| Pass 2 | 387–406 per fling | 0 |
| p95 frame gap | 37.0–37.7 ms | 16.7 ms |

Measured with a temporary probe that moves the scroll position on each display-link frame; the
simulator draws at 60 Hz. The fault needs a 3× display: there a paragraph's position is a third of a
point, which resolving it through a moved anchor rounds, where at 2× it is exact. An iPad Pro 11-inch
(M5), simulator and device, had no late frames in motion with or without the change.

An iPhone holds a display link to 60 Hz, so on an iPhone 17 Pro (3×) the probe timed each turn of the
main run loop instead:

| iPhone 17 Pro, four flings each | Before | After |
| --- | ---: | ---: |
| Main thread busy per turn, median | 14.3–15.5 ms | 5.9 ms |
| Turns over 8.3 ms, a frame at 120 Hz | 683–824 per fling | 0–3 |
| Turns over 16.7 ms | 5–43 per fling | 0–1 |
| Longest turn | 42–71 ms | 6.4–18.7 ms |

A finger scrolls at 120 Hz on that phone, so before the change almost every frame was late.

### Follow-up: text around code blocks and tables (28 December 2026)

**What was wrong.** The native prose renderer drew a text only if all of it was prose. One code block or
table sent the whole of an undivided document through SwiftUI's text, so on an iPhone 17 Pro a 60 KB file
took about 0.67 s to appear, where one of 1.5 MB, which is divided, took 0.06 s.

**What changed.** The runs of prose between those blocks are now drawn natively (`MixedContent`,
[Textual patches](../Vendor/Textual/UPSTREAM.md)), and only the blocks themselves by SwiftUI. One selection
still covers the document, and the positions the reader saves count the same characters. A list or
quotation with a code block or table inside it is one block, so SwiftUI still draws all of it.

SwiftUI's text also left out the body font's leading, which put its lines about 1.7 pt closer together
than the native renderer's at the default size. `ReaderParagraphStyle` now adds it, so text is spaced alike
wherever it is drawn. `LongDocumentViewTests.testTextIsSpacedAlikeByBothRenderers` compares the two.

| Time to appear, and longest main-thread turn in a scroll | Before | After |
| --- | ---: | ---: |
| 60 KB, one code block | 748 / 45 ms | 135 / 12 ms |
| 60 KB, one table | 792 / 61 ms | 151 / 17 ms |
| 60 KB, a code block every 20 paragraphs | 792 / 64 ms | 204 / 15 ms |
| 120 KB, a code block every 20 paragraphs | 1,494 / 388 ms | 320 / 31 ms |
| 10 KB, a code block every 20 paragraphs | 167 / 16 ms | 69 / 15 ms |
| 60 KB, text only | same | 106 / 6 ms |

Medians of six, from three generated documents opened twice each in one process, in a Release build with
testability on a simulator (iOS 27) with a temporary harness that is not kept. "Before" is the same build with the
native renderer off. As the first document a process opens, after the app's warm-up, the 60 KB file with one
code block took 867 to 1,113 ms before and 237 to 258 ms after, in three processes each.

## Markdown preparation: one parse (14 November 2026)

Measured on a MacBook Air (M3, 8 cores, 16 GB) with macOS 27.2.1 and Xcode 27.2, in a release
build. No simulator or iPhone figures were taken: expect the same proportions on a phone, not the
same seconds.

**What opening a document parsed.** `ReaderNavigationState.prepare` builds the reader's
`DocumentTextIndex`, which parsed the text with `AttributedString(markdown:)`. `DocumentContentView`
reused the index's parts, but then parsed the text again, with source positions, for
`EnhancedMarkdownPolicy.requiresEnhancedRendering` whenever it held `$`, `<`, `\` or `mermaid`.
Most READMEs do: one `<` in a code span is enough. It also prepared a document again when the limits
had refused it after parsing, only to learn that it failed. Now the index takes source positions when
that pre-check passes, decides the renderer, removes the positions (the runs they split join again,
and the document equals an ordinary parse's) and applies the policy. The content view takes the
index's parts, renderer choice and refusal. A content view without a matching index, as in tests and
fixtures, builds an index of its own.

| Path | Parses before | After |
| --- | ---: | ---: |
| Live or offline reader, text holding `$`, `<`, `\` or `mermaid` | 2 | 1 |
| Live or offline reader, text holding none of them | 1 | 1 |
| Document refused after parsing (too many runs, too deep) | 2 | 1 |
| Document refused before parsing (markers, table width) | 0 | 0 |
| Content view with no matching index, text holding one of them | 2 | 1 |

**Method.** A throwaway SwiftPM executable, not committed, depends on this package by path and is
built with `swift build -c release`. Each case and operation runs in a process of its own, three
times. The table gives the median wall time of the operation and the process's lifetime peak
physical footprint (`proc_pid_rusage`, `ri_lifetime_max_phys_footprint`), which includes 3 to 10 MiB
present before the document exists. **Open** is what the reader does: build the index, then what the
content view does with it (before: the renderer check, the scan for links to confirm and, for a
refused document, preparing it again). **Stops** cancels preparation 200 ms after it starts and
times the return, including those 200 ms.

| Case | Content | KiB | Runs |
| --- | --- | ---: | ---: |
| `readme-300k`, `readme-1900k` | Headings, prose with inline formatting and `Array<String>` in code, links, lists, tasks, code blocks, tables, some images | 300, 1,900 | 11,866, 74,688 |
| `links` | `[a](https://a.io)b ` × 99,990 | 1,855 | 199,980 |
| `table` | 254 columns (255 bars) × 781 rows: under the bar and run limits | 389 | 198,374 |
| `nesting` | Paragraphs inside 31 quotes, to the 2 MiB cap | 2,046 | 16,124 |
| `images` | `![a](i.png) ` × 99,990: all but 128 become alternative text | 1,171 | 199,979 |
| `tasks` | `- [ ] a` × 124,990 | 976 | 124,990 |
| `links-refused` | `[a](u)b ` × 249,990: one counted marker gives two runs; refused after parsing | 1,953 | 499,980 |

| Case | Parse alone | Open before | Open after | Stops before | Stops after |
| --- | ---: | ---: | ---: | ---: | ---: |
| `readme-300k` | 0.12 s, 18 MiB | 0.32 s, 34 MiB | 0.20 s, 26 MiB | 0.21 s | 0.21 s |
| `readme-1900k` | 0.79 s, 100 MiB | 2.12 s, 172 MiB | 1.31 s, 130 MiB | 0.95 s | 0.96 s |
| `nesting` | 0.14 s, 40 MiB | 0.32 s, 42 MiB | 0.20 s, 41 MiB | 0.21 s | 0.27 s |

The other cases are over the present limits. They were measured under the limits of the time and are
quoted below. A document that finishes within 200 ms stops at its end either way.

**Where the time goes.** Foundation's parse is most of every case, and it alone sets the peak: in
every large case but `images` the parse's own footprint is within 2 MiB of the whole preparation's.
Parsing with source positions costs 10 to 35% more time and 10 to 40% more memory (`table`: 2.73 s
and 375 MiB), so the index asks for them only when the pre-check passes. After the parse, 200,000 runs cost about 0.3 s
of passes over them, each bare enumeration about 55 ms; merging passes would save at most about
0.1 s and wasn't done. Two policy steps cost as much as the parse: every image after the 128th
becomes its alternative text and every task marker a checkbox, each an `AttributedString` edit of
14 to 19 µs whatever the document's size (1.86 s for 99,862 images, 1.78 s for 124,990 tasks).

**Also changed.**

- **Cancellation.** Preparation checks before the parse, after it and through each pass. Cancelled
  200 ms in, `images` stops at 1.84 s instead of 3.66 s and `tasks` at 1.32 s instead of 3.17 s: the
  end of the parse, which cannot be interrupted. A cancelled index throws instead of recording the
  document as refused.
- **Links to confirm.** `ExternalLinkPolicy.linksNeedingConfirmation` ran on the main actor after
  preparation: 0.32 s for `links` and 0.05 s for `readme-1900k`. The index finds them on its own task.
- **Renderer pre-check.** The locale-aware search for `mermaid` took 0.12 s on 2 MiB holding no `$`,
  `<` or `\`. One pass over the bytes rules the rich renderer out first, in 3 ms, when none of those
  characters, `&` or the word in any ASCII case appear; without them the full check can only say no.

**Tried and rejected.**

- Rebuilding the string once from pieces instead of one `replaceSubrange` per image or task:
  1.83 s for `images` (0.49 s to build the replacements, 1.34 s to append) against 1.86 s, and
  1.85 s for `tasks` against 1.92 s, each including finding what to edit. Appending costs about what
  replacing does.
- Editing through the character view, which keeps the run's attributes: 1.70 s for `tasks`, 2.29 s
  for `images`.
- Parsing in pieces to lower the peak: block structure, link reference definitions and the
  identities that group headings and list items span the whole document, so the output would change.
  Not attempted.

**The limits, lowered afterwards.** With the limits as they were then (250,000 markers and 200,000
runs), the worst cases measured were 2.8 s and 274 MiB (`table`) or 4.1 s (`images`) for a document
the limits accepted, and 4.6 s and 461 MiB for one refused after parsing (`links-refused`). Real
documents are far from either, so `maximumRuns` is now 100,000 and `maximumMarkers` 175,000.

Two surveys chose the values. Of 260 Markdown files over 16 KB on the measuring Mac (changelogs,
READMEs and documentation up to 1.0 MB), the most demanding has 47,750 markers and the most runs
28,862. A second look at 55 files, scaling each to the 2 MiB cap, found the densest prose at about
83,000 runs, and two references that are mostly tables at about 135,000 and 170,000 markers. So
100,000 runs clears everything measured, and markers stay above the tables: at 125,000, a
reference like those would have stopped rendering above about 1.5 MiB.

What a document that still renders can cost is now set by the run limit, and what one refused
after parsing can cost by the marker limit, which is all that bounds the parse. Measured at the
new limits on the same Mac, release build, each case three times in its own process (they agreed
to within 0.03 s). These time preparing the index alone, which is the one parse and everything
after it:

| Case at the new limits | Outcome | Time | Peak |
| --- | --- | ---: | ---: |
| Runs (`*a* ` × 49,990) | Rendered | 0.99 s | 98 MiB |
| Markers (`**a** ` × 43,740) | Rendered | 0.86 s | 86 MiB |
| Table (254 columns × 391 rows) | Rendered | 1.36 s | 138 MiB |
| Table (254 columns × 683 rows) | Refused after parsing | 2.09 s | 240 MiB |
| Links (`[a](u)b ` × 174,990: 349,980 runs) | Refused after parsing | 3.20 s | 324 MiB |

Images and tasks were measured earlier at the same run limit and are not bounded by markers:
1.96 s and 119 MiB for 49,990 images, 1.59 s and 143 MiB for 62,500 tasks. At 125,000 markers the
links case took 2.32 s and 232 MiB; the extra second at 175,000 is the price of leaving
table-heavy references rendered.

A 2 MiB document of unusually dense formatting, such as a table of several hundred thousand cells,
now shows **Rendered Preview Unavailable**, with its source and **Find** as before.

**Reproducing.** Make a SwiftPM executable outside the checkout that depends on this package by path
and imports `RemoteFilesCore`. Generate each case in the process, record `getrusage` and
`proc_pid_rusage` around one call (`AttributedString(markdown:)`, `DocumentPolicy.prepareMarkdown`,
`DocumentTextIndex(text:markdown:)`), build with `swift build -c release` and run each case in a
fresh process. To count parses, copy `Sources/RemoteFilesCore` and wrap both
`AttributedString(markdown:)` calls in a counter. Equivalence with the previous preparation is
checked by `DocumentTextIndexTests`, which keeps a verbatim copy of it.

## Interface overhaul: update cost and journey hangs (4 November 2026)

Measured on the iPhone 18 Pro simulator (iOS 27.2), Release with `ENABLE_TESTABILITY=YES`, against `72bec2d`. No physical-device profile was recorded.

**Source view.** `BoundedSourceTextView.updateUIView` used to build a new attributed string and compare it with the current text on every SwiftUI update, including each Find keystroke. It now returns at once unless the text, highlight, font, wrapping or reveal changed. Main-thread time per update, averaged over 40 updates of a hosted view that gets a new closure each time, as the reader's does:

| Document | Before | After |
| ---: | ---: | ---: |
| 64 KiB | 3.2 ms | 0.5 ms |
| 256 KiB | 7.9 ms | 0.5 ms |
| 1 MiB | 27.9 ms | 0.8 ms |
| 2 MiB | 53.6 ms | 0.6 ms |

`ResponsivenessTests.testSourceViewBuildsItsTextOncePerRealChange` fails if the early return is removed.

**Opening a folder.** Through `scripts/benchmark-latency.sh 40 0 3` (40 ms round trip, loopback OpenSSH), listing a folder takes a median 188 ms. A folder already listed ahead of time or remembered shows its rows without waiting for that, then checks them quietly.

**Whole journey: no measurable change.** A 60-second journey of folders, reports, scrolling and
filtering, profiled over twelve alternating runs, had a median potential-hang time of 10.4 s before and
10.1 s after. The largest hang, about 5 s, is the system's first software-keyboard setup. An earlier
three-pair run that always measured the baseline first appeared to show a 25–30% improvement; that was
run order.

**Rich previews.** Mermaid is 5.5 MB of script, parsed for every rich Markdown document until now. It's injected only for documents containing the word `mermaid`. In a hosted test, the page's total load was 3.6 s with it and 3.2 s without, of which about 3.3 s is WebKit starting its content process on the simulator. A shared in-memory data store did not shorten that and wasn't kept.

## Follow-up: off-main runtime warm-up (19 October 2026)

Measured with Xcode 27.0 on the iPhone 18 Pro simulator (iOS 27.0) under XCTest automation, which loads
extra images. No physical-device profile was recorded.

**What dominated.** 75–88% of main-thread samples in the reader's potential hang were cold Swift
conformance lookups (`swift_conformsToProtocolMaybeInstantiateSuperclasses`), called by SwiftUI's
`DynamicProperty` checks, body-type resolution and `Text` attribute scopes. One reader open made 882 of
them at roughly 0.35 ms each, the cost of scanning every loaded system image. Loading an image that
contains Swift conformances clears the whole cache, and attaching XCTest loads about 250, so a warm-up at
launch was lost before the test opened a folder.

**Change.** `ReaderWarmUp`, with Textual's `StructuredText.prepareRendering(shouldContinue:)`, resolves
those types on a background thread. Each `FolderView` starts it 1 s after appearing: started at once, it
could overlap the folder's own first layout. No view is created, no body is evaluated, and nothing
touches disk or the network. Types SwiftUI and Textual keep private can't be named, so their lookups
remain.

| Reader open, 1.8 s window | Baseline | Warm-up |
| --- | ---: | ---: |
| Runs with a reader potential hang | 5 of 5 | 2 of 5 |
| Potential-hang duration | 368–530 ms (median 488) | 262 and 281 ms; none in 3 runs |
| Median main-thread busy samples (≈1 ms each) | 660 | 459 |
| Median main-thread samples with a conformance-lookup leaf | 326 | 144 |

Five alternating runs of each build. The folder's own opening was unchanged (384 busy samples before,
390 after).

## September 2026: highlighter start-up

Textual's tokenizer evaluated Prism in its initialiser, on whichever thread first asked for it. The
context is now created lazily inside the actor, and the block switch returns an `AnyView` at each
branch. One simulator trace of each build had a reader hang of 627 ms before and 315 ms after; they
measured both changes together, so nothing shows what the `AnyView` alone is worth. An iPhone 17 Pro had
no hang over 250 ms before or after. How soon a cached document first appears has not been measured on a
device.

## Reproduction

Build and test the phone with the existing signing configuration, replacing `DEVICE_UDID` with
the phone's identifier from `xcrun xctrace list devices`:

```sh
xcodebuild build-for-testing -project RemoteFiles.xcodeproj -scheme RemoteFiles \
  -configuration Release -destination 'id=DEVICE_UDID' \
  -derivedDataPath DerivedData-device -allowProvisioningUpdates ENABLE_TESTABILITY=YES
xcodebuild test-without-building -project RemoteFiles.xcodeproj -scheme RemoteFiles \
  -configuration Release -destination 'id=DEVICE_UDID' \
  -derivedDataPath DerivedData-device -parallel-testing-enabled NO \
  -collect-test-diagnostics never
```

For profiling, install the corresponding Release app, terminate any prior
process, launch `dev.iris.RemoteFiles --demo`, and attach Time Profiler before
opening the report. In a separate terminal drive only the browse UI test using
`TEST_RUNNER_REMOTEFILES_PROFILE_EXISTING_APP=1` and
`-only-testing:RemoteFilesUITests/RemoteFilesUITests/testBrowseReadRefreshAndReturn`.
The environment override only affects the test harness, not app behavior.

Export tables with `xcrun xctrace export --input TRACE --xpath
'/trace-toc/run[@number="1"]/data/table[@schema="potential-hangs"]' --output FILE`;
use schema `time-profile` for sample stacks. Resolve XML `ref` attributes against
IDs and exclude sentinel rows without `tagged-backtrace` when counting samples.
