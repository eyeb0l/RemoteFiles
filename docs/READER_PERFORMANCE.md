# Cold-reader performance investigation

Offscreen code and table labels can release rich content after layout. Initial measurement and peak memory on a physical device need separate measurements. The [viewport regressions](../Tests/RemoteFilesCoreTests/OverflowViewportTests.swift) exercise geometry, selection and retained scroll positions.

Measured 22 September 2026 with Xcode 27.0 (27A266a), Swift 6.4 and macOS
27.0 (26A428). This fixes synchronous syntax-highlighter startup on the main
thread and reduces the observed simulator reader stall. It does **not** establish
that all reader hitches or the preview's performance acceptance criteria are resolved.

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
thread while the renderer builds it, and a scroll in flight shows every such stop. The first
version gave views to the pieces within three screens while the document was at rest and within
one screen while it scrolled, one piece at a time. On an iPhone 17 Pro, flinging hard back and
forth, that showed "a little bit of stutter and blanking". On the simulator the cause was plain:
every piece the screen passed was built as it came, one stop of two to three frames for each
two-thirds of a screen, and a scroll fast enough leaves that behind. Three changes followed,
measured with the 2 MiB document in a release build on the simulator.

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
its 42 to 44 pieces once each flick has all but stopped, moving a point a frame or less. The flicks are
not the same in the two columns: six left to stop and three pairs back and forth before, four left
to stop and four pairs after, since the first version's run was made before the pause between
flicks was lengthened to let each one come to rest. Flicks sent before the one before had stopped,
which carry past everything built, were also run: each crossed 3 to 9 frames of empty space at
5,000 points a second or more, built its five or six pieces in one frame of 46 to 85 ms as the
last text left the screen, and stopped among text; no frame at a readable speed (under 1,500
points a second) had less than half the screen covered.

*Where no text is built, lines are drawn.* A third build was flung by hand on the phone "as fast
as possible", flick after flick, and showed "quite a lot of blanking": each flick sent before the
last had stopped carries past everything built, and what isn't built was bare screen. Text can't
be built at that pace, a piece taking a frame or more on the phone for less than half a screen of
text. So the pieces a scroll crosses that have no views are drawn as grey bars, one for each line
the piece is expected to have (`LongDocumentEstimate.lines`): ragged on the right, short at the end
of each block, the same each time a piece is passed. A piece much taller than its text was
expected to be, as one of wide characters or of short lines of code is, has blocks like its own
again down to its foot: until the seventh review the lines stopped at one and a half times the
height expected, 597 points short of the foot of a piece twice as tall, which no test or log here
would have shown, each counting a piece with lines as covered over its whole height. They are shape layers behind the stack, one a
piece and no taller than 800 points, placed as the scroll position changes (key-value observing,
in the same frame) and after each layout; nothing is laid out or drawn on the main thread for
them. They are begun only while a finger is down or a scroll under way, never with the document
still, when the text itself is a moment off; one drawn stays until its piece has views or has left
the screen. Flick after flick sent by the driver before the last had stopped, in the same release
build on the simulator: 233 of 2,351 frames in motion had less than half the screen covered by
text; with the lines none of 2,329 had less than 90% covered by text or lines
(`testAScrollTooFastForItsTextShowsLinesWhereTheTextWillBe` for the rule). The flicks are the
driver's, slower than a hand's, and its reads make the frame times of those runs worthless.
Placing the lines was timed by itself in the hosted tests' process instead, a release build on the
simulator, the position moved 600 times by 120 and by 250 points and 473 times by 900 with no
frame between: 0.02 to 0.07 ms a move with four to six layers drawn, against 0.03 to 0.04 ms with
none, the difference within the spread between runs, and 2.5 ms the slowest single move. It has
not been timed on a device.

With lines on screen the stop that builds the pieces a flick will land among is no longer out of
sight. A finger flicking on says somewhere new a moment later, and those pieces would be a long
frame for nothing each time; so when the screen is already past everything built, they wait until
the scroll has been left alone for a third of a second, unless it has under four and a half
screens to go. A scroll from among built text is not past it that soon unless it is going more
than 16 screens.

*Under a hand.* Instruments could not be made to record a hand flinging (below), so a trial build
noted, in the app, the time, the position and how much of the screen had text, lines or pictures
at each change of the scroll position, and the notes were read off the phone afterwards. This
sees a frame the app was late for and not one the render server was. An iPhone 17 Pro, release
build, `largest.md`, flung "as fast as possible" for 82 seconds: 184 flicks, the finger noted as
down for 49 ms from its first move (32 to 71; it rests some tens of milliseconds before that, which
the log has no note of) and away for 0.22 seconds (0.17 to 0.30), the scroll at up to 250,000
points a second, drawn 80 times a second at that speed. Of 5,481 moving frames 3,117 had text over less
than half the screen and none had text, lines and pictures over less than 92% of it: no bare
screen, and "I didn't really notice any blanking" (`largest.md` is prose in Latin script, whose
pieces are near the height expected). Of 4,498 frames with the scroll coasting 233 came later than
the pace of those before them, none by two frames. 169 of them were more than half a second after
the finger left and under 300 points a second, where the display slows its own pace and the app is
not late. 57 were between 0.2 and 0.25 seconds after the finger left, which is the wait above as it
then was, a fifth of a second, running out just before the next flick. It is a third of a second for that. What was seen was "a little bit of text flickering in
and out": 106 times the text under a finger just come down was built, a frame of 16 to 18 ms as
the finger began to move, and gone as it flicked on. A finger that comes down where no text is
built now gets none for 80 ms, nor while it moves at 2,000 points a second or more
(`fingerMayFlickOn`, `testAFingerComeDownOnLinesGetsNoTextWhileItMayFlickOn`); one that stays, or
slows, gets it then, about 60 ms later than before, and one that stays without moving at all now
gets it without waiting to be lifted. A finger that stops dead after moving fast is told of by
nothing, and the gesture goes on giving the speed of its last move: with nothing moved for 50 ms
it is taken to have stopped (asked in the seventh review, not tried by hand). Flung by hand again with both changes, 44 flicks with the
finger away for 0.27 seconds (0.21 to 0.35): text came and went under the finger twice, two frames
were late within 0.3 seconds of the finger leaving and six between 0.35 and 0.4, where a flick left
alone for a third of a second has its landing place built (19 to 37 ms against 12.5, once by two
frames), and none of 1,949 moving frames had less than 94% of the screen covered: "that feels
much better now". The build before these two changes, flicked by the driver, one flick at a time
left to stop: 135 MB at the peak, and never less than 94% of the screen with text. XCTest's
scrolling measurement gave no hitch time in three runs, and 3.2 ms a second on the build before
(one run of three), but a frame count of zero each time, so neither figure is relied on.

The build with the seventh review's fixes was then flung by hand through three documents, 180
flicks in all: `largest.md`, a document of Japanese and Chinese text and one of listings of 60 to
140 short lines, the last two for the lines of a piece taller than expected. No moving frame had
less than 91% of the screen covered, no bare band was seen in either new document, and a finger
that stopped dead on lines, or came down and stayed, had its text at once; the lines were looked
at in the light appearance too. Text came and went under the finger six times. In the document of
listings the landing place of a flick left alone took 41 and then 71 ms in successive frames,
three times, with the scroll at 25,000 points a second and lines on screen; prose takes 19 to 37
ms in one. Counting a piece there for its text as well as its blocks, so that fewer went in one
batch, was tried and flung by hand again: 43 and 57, 39 and 66, and 50 ms. It changed nothing and
was taken out. The screens a flick lands among are one or two such pieces whatever a batch
allows, and a listing is one block and one view, so a piece is never smaller than its longest
listing. Why a screen of listings costs more than a screen of prose is not established. On the
simulator a jump far into the listings held the main thread for 400 to 700 ms where one into
prose took about 80, and ending a piece after one long listing and not two did not change that:
it was tried and taken out too.

The measuring went wrong once and is worth recording. The touches came from the simulator driver,
which reads the app's whole accessibility tree before and after each gesture, on the main thread
and for longer the more text has views. Those reads were a quarter of the main thread's time in
the first runs and were counted as the reader's own stalls; a wider kept region and building ahead
of a flick both measured worse than they are, and were rejected. A profile (`sample`) showed the
reads, and counters in the layout separated frames with no layout in them from frames that built
a piece. The cost of a piece is measured with no driver at all, by moving the scroll position from
the test and timing the main run loop's turns.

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

At rest the pieces further out are built with a pause of 25 ms or more between them, those above
the screen included, which the keeping-still move would otherwise ask for one a frame. The pause
runs from when the last piece had its views, since building one takes as long as the pause, and a
look that finds it not yet over asks again when it is: counted from the asking and not asked
again, a scroll that ended with no finger on it a moment after a piece was built left the text
further out unbuilt until the screen was touched, in 7 of 16 such scrolls
(`testTextFurtherOutIsBuiltWhereverAScrollWithNoFingerEnds`). After a heading jump the eight
pieces above the screen came 44 to 51 ms apart, in a debug build on the simulator. The pieces a
flick stops among pass to the ones kept around the screen in the same update, with their views;
that has no test of its own.

A piece with views is preferred to an empty one because, until the renderer was changed, a piece
newly given views was briefly a tenth of its height. When the piece under the top of the screen
was given its views and the empty piece above it was the one kept in place, the piece shrank
towards the text below and then grew away from the piece above, and the screen ended a piece
higher. The next piece up then did the same: a heading shown in a piece without views drifted six
pieces up the document and went on drifting. Kept by the text below, the piece shrinks and grows on
the same side and nothing on screen moves. The rule stays for any piece whose height changes after
its first layout.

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

**Flung by a real touch, first version.** A test held the 900 KB document half-way through in a release build on
the same simulator while touches were injected: five flings up and three down, 1,000 to 1,360
points each over about 160 frames. Every fling ran its deceleration out. Text was never out of
place by more than 0.3 points, no frame was without text, and none moved backwards. Each fling had
two to four frames of double length. With counters in the layout, most frames of that length had no
layout call and no piece built in them, so at this size a piece given its views can't be told from
the simulator's own jitter; a 50 ms frame with one piece built in it was the longest seen. Before
the pieces built at rest were spaced out, three were built in one 166 ms gap as a fling ended.
These flings were gentle, and the frames with no layout in them were the driver's reads described
above, not jitter.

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

**Limits, and what was given up.** Selection doesn't cross pieces. The scroll indicator moves as
estimates become measurements. After a change of width or text size the place is a proportion of
the piece, not a character, so it can be a few lines out where a piece mixes prose with a table or
code (in prose it moved 18 characters for a larger text size and 30 for a narrower column, under a
line); the same width and text size restore exactly. A numbered list divided between pieces sizes
its marker column in each, which shows where the numbers gain a digit; a quotation's rule breaks
between pieces. A table or code block scrolled sideways starts again once its piece has
lost its views. One table of more than 4,000 cells, or one list item of more than 1,000 blocks, is
refused, as [structure limits](MARKDOWN_RENDERING.md#structure-limits) describes: one piece measured
150 MiB and 1.1 s as a table of 1,500 cells, 420 MiB and 3.0 s as one of 4,000, and 280 MiB and
1.7 s as a list item of 1,500 blocks. Documents the rich renderer takes are not divided.

**Regression checks.** `LongDocumentTests` covers the division (nothing lost or reordered, headings
and Find results in the right piece, lists divided only between top-level items with their numbers
kept, tables and list items whole, a piece ended before a large table, the weight of a cell, the refusal)
and the geometry (which pieces are near at rest and in flight, one piece a step with those on
screen first, the pieces a scroll in flight will stop among and when they are built, how they join
those around the screen, the bound on what the pieces with views cost, the piece that stays put, text kept in
place while the piece above it is given its views, estimates). `DocumentTextIndexTests` compares a
divided index with the undivided one for every document in its corpus, this repository's
documentation included. `LongDocumentViewTests` hosts the reader: the 2 MiB document shown within
five seconds with no more than eleven screens of text views and under 200 MiB added; reading 700 KB
with images to the end with no more than twenty-three screens of them; a heading in a piece without views shown, then 9,000 points
scrolled up, down and up again with no frame out of place and no gap in the middle of the screen;
a place saved through `ReadingPositionStore` on disk shown on opening (the store refused the
anchor kind at first, and a document opened again began at its top: `ReadingPositionStoreTests`
now round-trips the kind); the place kept through a larger text size and a narrower column; a
selected piece keeping its views far from the screen and letting them go once deselected. With the
scroll move taken out, the scrolling, restoring and resizing tests fail.

**Found on the way.** A numbered list's hundredth marker wrapped to "10" over "0." in any document,
divided or not: the marker was offered less than its width and reported the narrower one. Markers
now take the width they need ([Textual patches](../Vendor/Textual/UPSTREAM.md)).

**On the phone.** The second version was tried by hand on the iPhone 17 Pro, in a Release build:
flinging hard back and forth, which had shown the stutter and blanking, behaved as expected. An
XCTest scrolling measurement (`scrollingAndDecelerationMetric`, eighteen hard flicks) reported no
hitches and 95 frames a second, but also a frame count of zero, so its zeros are not relied on; the
first version was never measured this way. On an iPad Pro 11-inch (M5) the same build passed the
same hand checks, the hard flinging among them.

Instruments (Animation Hitches) then recorded the third build on the same phone while a UI test
flicked the 2 MiB document thirteen times, half a screen at 9,000 points a second. With the text
moving faster than a line or so a frame, one frame was late by 8 ms for the app's own work in the
whole recording. Each flick ended with two to five frames late by 17 ms: the pieces further out
being built, 19 to 22 ms each, once the scroll had under 16 points left to go, as intended. Seven
more frames, late by 8 to 33 ms, were charged to rendering or to nothing and not to the app's
updates: five on a five-second beat that nothing in the app keeps, and two straight after another.
One of 1.43 s fell where the recording's own profile ends, 68 seconds in, with nothing to say what
it was. The driver's reads of the accessibility tree, seven of 40 to 85 ms before each flick, stall
the main thread while nothing moves and are not hitches. The same test with XCTest's memory
measure: 133 MB at most, and 129 MB after each round of six flicks.

**Not measured.** The render server's share of a frame under a hand: Instruments recorded the
phone only over a cable, and of five recordings made over one the two with flinging in them lost
their data as they were stopped, the rest having none in them; two before those were lost to the
link over Wi-Fi. The second hand run was 44 flicks, a quarter of the first. Where the time goes
when listings are built where a flick lands: the driver's flicks don't carry far enough to leave
the text, so only a hand shows it, and a hand is what Instruments lost. VoiceOver through a long
document.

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

**What changed.**
- **Textual `TextBuilder` / `TextFragment` / `NavigationTarget`:** coalesce runs without attachments,
  links or navigation targets into a single `Text(AttributedString)` (balanced binary tree when
  multiple segments exist); compute attachment, link, and navigation-target flags once per builder;
  attach `NavigationTargetOverlay`'s `Text.LayoutKey` preference reader only on fragments that
  carry a target (matching `TextLinkInteraction`'s `hasLinks` gating); scan the first non-empty
  line (plus `.codeBlock` intent fallback for all-blank chunks) in `Text.Layout.isTextFragment`.
- **Textual `CodeTokenizer` / `HighlightedTextFragment`:** skip Prism tokenization and follow-up
  highlight frames for plain, unknown, and empty Prism grammars (`plain`, `plaintext`, `text`,
  `txt`) and lines over 4 KiB; single off-main highlight pass with pre-resolved theme containers and
  merged unstyled spans; approximate byte- and count-bounded thread-safe LRU token (2 MiB / 256
  entries) and highlight (4 MiB / 128 entries) caches cleared on memory warnings; prioritized
  off-main pre-highlighting from `LongDocumentView` during flick-landing waits and rest pauses that
  abandons between blocks (and inside `CodeTokenizer` before invoking JS) on visible demand.
- **Viewport-virtualized line chunks inside `Overflow`:** tall code blocks (>36 lines) in
  horizontal-scroll viewports slice along logical `\n` boundaries into ~24-line `TextFragment`
  chunks inside the same `Overflow` container (folding blank runs so chunks stay anchored to
  visible text), mounting only chunks within ±0.5 screen of the viewport (resolved on initial
  `onGeometryChange`) while keeping hidden UTF-16 and display-column widest-line keepers, exact
  newline restoration and offset accounting across chunk boundaries (`CodeChunkAttribute`),
  chunk-aware selection reconciliation, Find-target pinning (including boundary `\n`), and
  all-chunk retention scoped to that code block's local `TextSelectionModel` or assistive
  technologies. `LongDocumentView` passes `retiresOffscreenCodeBlocks: false` to stop 250 ms
  code-block retirement churn while keeping offscreen table retirement enabled.
- **`LongDocument` planning, estimates & reading-position compatibility:** preserve structural
  `cost(of:)`, `dividedAbove`, and `maximumPieceCost` unchanged; add a soft 60-code-line piece cut
  inside already-divided documents, code-line-weighted `ahead` batching, and separate unwrapped
  code-line height estimation. Save cut-independent `"piece-v2"` anchors (stretch + character offset
  + sub-character fraction) and `"image"` anchors going forward, while translating legacy `"piece"`
  snapshots saved before code-line cuts onto the new pieces.
- **Textual `BlockVStack`:** use a 12 pt gap on frame 1 until `BlockSpacingKey` preferences report
  (or `.onAppear` unlocks the fallback for styles with default spacing).

**Before and after (Release simulator, iPhone 18 Pro, iOS 27.2, main run-loop turns ≥ 8 ms).**
Measured with a temporary Release simulator benchmark harness (not kept in the checked-in suite)
across four cold disjoint jumps (25%, 55%, 80%, 40%), one warm return (25%), and one 4-screen
scroll within `restScreens`, with unique listings per block. Cold-jump peaks fell 4–14× and
rest-piece turns matched prose (8.7–12.4 ms vs 8.0–12.6 ms), while pure-Swift within-rest turns
(41 ms vs 26 ms) and footprint (113–118 MiB vs 82–87 MiB) remained modestly above prose due to
syntax coloring and per-listing horizontal scroll containers.

| Fixture | Baseline cold jump peaks / over-16 ms | After cold jump peaks / over-16 ms | Baseline `WITHIN_REST` | After `WITHIN_REST` | Baseline mem | After mem (standalone run) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `prose-900k` | 32–519 ms / 77–1,049 ms | 25–131 ms / 25–162 ms | 339 ms / 793 ms | 26 ms / 26 ms | 85–90 MiB | 82–87 MiB |
| `plain-mixed-1200b` | 47–138 ms / 144–335 ms | 16–31 ms / 0–41 ms | 107 ms / 290 ms | 33 ms / 33 ms | 77–79 MiB | 80–82 MiB |
| `unknown-mixed-1200b` | 64–223 ms / 143–413 ms | 17–73 ms / 17–166 ms | 234 ms / 340 ms | 30 ms / 30 ms | 77–79 MiB | 85–86 MiB |
| `swift-mixed-1200b` | 85–371 ms / 360–1,275 ms | 33–81 ms / 74–205 ms | 384 ms / 944 ms | 43 ms / 43 ms | 116–164 MiB | 95–100 MiB |
| `swift-pure-1050b` | 290–1,131 ms / 1,006–2,062 ms | 42–80 ms / 82–179 ms | — | 41 ms / 41 ms | 349–438 MiB | 113–118 MiB |

In the 1 ms `sample` profile of `swift-mixed-1200b`, `ConcatenatedTextStorage` dropped from >500-frame
recursion to 0 samples, `AsyncHighlightedCodeFragment` from 62 to 3 samples, `ripc_DrawGlyphs` from
80 to 44 samples, peak process footprint from 229.6 MiB to 117.7 MiB, and rest-piece turns fell to
8.7–12.4 ms (matching prose's 8.0–12.6 ms).

**On the phone (iPhone 17 Pro, Release, hand-flung, 6 December 2026).** Measured in a Release trial
build of `RemoteFiles` flung by hand across three built-in fixtures, logging main run-loop turns
(≥ 10 ms), per-frame scroll deltas, screen coverage (text + sketch lines), and `phys_footprint` to
an in-memory buffer flushed only at rest:

| Fixture (iPhone 17 Pro, Release, hand-flung) | Flicks | Landing turns (`0.25–1.2 s`) median / max | Max coasting turn (≥ 40 ms) | Coasting frame `dt` (p50 / p95 / p99 / max) | Min coverage | `phys_footprint` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Previous build (listings, 5 December) | — | 41 + 71 ms (successive frames) | 71 ms | — | — | — |
| `swift-mixed-1200b` (40,825 Swift lines, 0–48 s flinging) | 63 | 12.2 / 31.0 ms | 35.0 ms (0) | 12.4 / 13.0 / 16.9 / 32.7 ms | 96.6% (0 < 90%) | 45–123 MiB |
| `swift-pure-1050b` (107,389 Swift lines) | 24 | 11.7 / 36.5 ms | 36.5 ms (0) | 12.4 / 13.0 / 16.7 / 20.8 ms | 97.4% (0 < 90%) | 79–151 MiB |
| `prose` (~1.8 MiB, same build and hand) | 20 | 26.6 / 32.5 ms | 32.5 ms (0) | 12.5 / 13.1 / 16.7 / 26.2 ms | 93.3% (0 < 90%) | 95–138 MiB |

The double-frame 40–70 ms landings did not recur: across 87 code-listing flicks, zero coasting turns
reached 40 ms, the largest consecutive coasting turn pair was 27.5 ms + 10.6 ms (54 ms apart), and
scrolling felt smooth with horizontal scroll and selection working as expected. The trace also
surfaced a separate stall during fast scrollbar-thumb scrubbing (40–193 ms turns when dragging the
scrubber across 500k pt, because UIKit's scrubber leaves `panGestureRecognizer.velocity == 0` and
bypassed `fingerMayFlickOn`); `LongDocumentKeeper` now checks `max(panVelocity, observedOffsetSpeed)`
so fast scrubbing holds off text builds like a fast flick until the thumb slows or pauses. Physical
iPad Pro flinging and VoiceOver through chunked listings remain to be checked on hardware.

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

**What changed.**
- **Textual `ProseText` (`Vendor/Textual/Sources/Textual/ProseText/`).** `StructuredText.Style` gains an
  optional `proseStyle`, which `ReaderMarkdownStyle` fills and any downstream custom block, inline or
  list style modifier clears. On iOS, prose-only content (paragraphs, headings, inline formatting,
  links, Find highlights, lists, blockquotes and thematic breaks; no code blocks, tables, images or
  attachments) is laid out with CoreText in one `UIView` per piece instead of a SwiftUI view per
  block. It keeps bounded piece and per-block line caches (cleared on memory warnings and reader
  detachment), draws in 768 pt strips only near the viewport, and adapts its layout to Textual's
  `TextLayoutCollection` so selection, copy, Find, links, bidi and Indic text, VoiceOver (headings,
  list numbers, link actions, the Links rotor) and Dynamic Type keep working. `UITextInteractionView`
  can defer installing `UITextInteraction` until the first touch, focus or selection
  (`deferInteractionSetup`); the prose view uses it. Because the selection model's layouts are now
  plain values, the per-frame undivided anchor read (3) no longer shows in scroll turns (2.4 ms peak)
  without changing `DocumentScrollPreservation`.
- **`LongDocument` divides by prose length too.** A document with more than 250,000 UTF-16 units of
  prose (`dividedAboveProseLength`) is divided even when its block cost is under 4,000, and a piece
  closes once it holds 3,200 units of prose. Places saved under the previous cuts still resolve
  through `legacyPlace`. An undivided `"prose"` place, a UTF-16 offset into the text selected
  together (no code blocks, tables or rules; one character per `math` listing), maps to the piece
  holding it and, within that piece, by the blocks' `LongDocumentEstimate` heights, so a place after
  a tall listing lands below it. As [long documents](READER.md#long-documents) describes, a place
  saved in a table or code block of a newly divided document starts at the top once.

**Before and after (Release simulator, iPhone 18 Pro, iOS 27.2, `ENABLE_TESTABILITY=YES`).**
Medians of three interleaved runs with a temporary harness (not kept in the checked-in suite): four
cold disjoint jumps (25%, 55%, 80%, 40%), a warm return to 25%, a 4-screen scroll within
`restScreens`, rest-piece builds, an 80-frame scroll of 160 KiB undivided prose, and isolated piece
build and teardown. Turns are main run-loop turns; "over 16 ms" sums the turns that exceeded 16 ms.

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

The first fixture in a cold process (`prose-900k` open, 157–235 ms either way) includes app warm-up
and varies more between runs than between builds; it is not counted as a gain.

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

**What was wrong.** `PREVIEW_STATUS.md` (110 KB, 485 lines, a table and a code block) is below both
division thresholds and not eligible for the native prose renderer, so it is laid out at once with
SwiftUI's text. Scrolling it stuttered in a way that read as flicker. Flung in the hosted reader on the
iPhone 18 Pro simulator (iOS 27.2), Release build with testability, half the frames were late, and a
1 ms `sample` put 65% of the main thread in `DocumentScrollPreservation`'s scroll-geometry action:
`OverflowGeometryCache.recordReadingAnchor()` → `TextSelectionModel.hasText` →
`LiveTextLayout.contents`, which materializes a paragraph's text through `Mirror`, for all 232
paragraphs on every frame. Each layout caches that text, but the selection overlay handed the model a
new `LiveTextLayoutCollection` every frame: its equality compared the `Text.LayoutKey` anchors, which
change as the content scrolls, and the origins resolved from them, which differ by about 1e-12 pt of
rounding although no paragraph moved. The per-frame anchor read was measured in the native renderer's
work (item 3 above) only for prose that renderer takes.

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

Measured with a temporary probe (not kept) that moves the scroll position by a decelerating speed on
each display-link frame from 2,500 points a second; the simulator draws at 60 Hz.

It depends on the display scale. In the documents measured, a paragraph's position at 3× was a third
of a point, which resolving it through an anchor that has moved rounds by about 1e-12 pt; at 2× it was
a half, which resolves exactly. A position that lay within that rounding of a 1/2048-point boundary
could still snap differently from frame to frame and bring the replacement back; none was seen, and
it would cost time, not correctness. The same probe without the change
on an iPad Pro 11-inch (M5) simulator (2×) and on the physical iPad Pro 11-inch (M5, iPadOS 27.2.1,
120 Hz, Release with testability, through `scripts/device-lab.py`) had no frame over 20 ms after the
first fling's start, and every frame at 8.3 ms on the iPad; with it, the same on the iPad.

On the physical iPhone 17 Pro (3×, iOS 27.2.1, same build settings, through the lab) the frame gaps
hid it: an iPhone holds a display link to 60 Hz, and the main thread's work fitted in 16.7 ms just.
The probe also timed each turn of the main run loop while the scroll moved:

| iPhone 17 Pro, four flings each | Before | After |
| --- | ---: | ---: |
| Main thread busy per turn, median | 14.3–15.5 ms | 5.9 ms |
| Turns over 8.3 ms, a frame at 120 Hz | 683–824 per fling | 0–3 |
| Turns over 16.7 ms | 5–43 per fling | 0–1 |
| Longest turn | 42–71 ms | 6.4–18.7 ms |

A finger scrolls at 120 Hz on that phone, so before the change almost every frame was late.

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

Counted with a copy of the core in which a counter wraps both `AttributedString(markdown:)` calls,
driven through the calls the reader makes, for every case below.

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
| `prose-escapes` | Paragraphs with a `\\` and `` `a<b>` ``, so the renderer check reads every run | 1,899 | 135,738 |
| `runs` | `*a* ` × 99,990: just under the run limit | 390 | 199,979 |
| `links` | `[a](https://a.io)b ` × 99,990 | 1,855 | 199,980 |
| `markers` | `**a** ` × 62,490: just under the marker limit | 366 | 124,979 |
| `table` | 254 columns (255 bars) × 781 rows: under the bar and run limits | 389 | 198,374 |
| `nesting` | Paragraphs inside 31 quotes, to the 2 MiB cap | 2,046 | 16,124 |
| `images` | `![a](i.png) ` × 99,990: all but 128 become alternative text | 1,171 | 199,979 |
| `tasks` | `- [ ] a` × 124,990 | 976 | 124,990 |
| `brackets` | `[a ` × 249,990: unclosed, just under the marker limit | 732 | 1 |
| `table-refused` | 254 columns × 961 rows: refused for its runs after parsing | 479 | 244,094 |
| `links-refused` | `[a](u)b ` × 249,990: one counted marker gives two runs; refused after parsing | 1,953 | 499,980 |

| Case | Parse alone | Open before | Open after | Stops before | Stops after |
| --- | ---: | ---: | ---: | ---: | ---: |
| `readme-300k` | 0.12 s, 18 MiB | 0.32 s, 34 MiB | 0.20 s, 26 MiB | 0.21 s | 0.21 s |
| `readme-1900k` | 0.79 s, 100 MiB | 2.12 s, 172 MiB | 1.31 s, 130 MiB | 0.95 s | 0.96 s |
| `prose-escapes` | 1.28 s, 144 MiB | 3.23 s, 243 MiB | 1.97 s, 204 MiB | 1.43 s | 1.57 s |
| `runs` | 1.71 s, 193 MiB | 2.10 s, 193 MiB | 2.07 s, 193 MiB | 1.88 s | 1.67 s |
| `links` | 1.80 s, 195 MiB | 2.75 s, 195 MiB | 2.52 s, 195 MiB | 2.13 s | 1.91 s |
| `markers` | 1.04 s, 122 MiB | 1.30 s, 122 MiB | 1.26 s, 122 MiB | 1.15 s | 1.23 s |
| `table` | 2.39 s, 274 MiB | 2.85 s, 274 MiB | 2.81 s, 274 MiB | 2.63 s | 2.43 s |
| `nesting` | 0.14 s, 40 MiB | 0.32 s, 42 MiB | 0.20 s, 41 MiB | 0.21 s | 0.27 s |
| `images` | 1.82 s, 187 MiB | 4.30 s, 218 MiB | 4.07 s, 218 MiB | 3.66 s | 1.84 s |
| `tasks` | 1.33 s, 283 MiB | 3.97 s, 283 MiB | 3.38 s, 283 MiB | 3.17 s | 1.32 s |
| `brackets` | 0.07 s, 105 MiB | 0.11 s, 105 MiB | 0.07 s, 105 MiB | 0.20 s | 0.20 s |
| `table-refused` | 2.96 s, 337 MiB | 6.04 s, 337 MiB | 2.99 s, 337 MiB | 3.03 s | 3.04 s |
| `links-refused` | 4.73 s, 461 MiB | 9.26 s, 461 MiB | 4.62 s, 461 MiB | 4.76 s | 4.68 s |

A document that finishes within 200 ms stops at its end either way. **Stops after** was measured
before the pre-check change below, which `nesting` still paid then. The parse-alone figure for
`links-refused` is a single run.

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

**Whole journey: no measurable change.** A 60-second journey (open folders and reports, scroll 1,000 rows, type a filter) was driven by coordinates with no XCTest accessibility queries and profiled with Time Profiler. Builds alternated new, base, base, new, and so on over twelve runs; the first two were discarded as warm-up. Median potential-hang time was 10.4 s before and 10.1 s after, and the median count was 8 in both. The largest single hang, about 5 s, is the system's first software-keyboard setup, which no app code runs in. An earlier three-pair run that always measured the baseline first appeared to show a 25-30% improvement; that was run order. These figures are from a simulator with an automation runner attached, so they say little about absolute hangs on hardware.

**Rich previews.** Mermaid is 5.5 MB of script, parsed for every rich Markdown document until now. It's injected only for documents containing the word `mermaid`. In a hosted test, the page's total load was 3.6 s with it and 3.2 s without, of which about 3.3 s is WebKit starting its content process on the simulator. A shared in-memory data store did not shorten that and wasn't kept.

## Follow-up: off-main runtime warm-up (19 October 2026)

Measured with Xcode 27.0 on the iPhone 18 Pro simulator (iOS 27.0). This reduces,
but does not remove, the residual simulator stall. No physical-device profile was
recorded for this change.

### What dominated

In the baseline, 75–88% of main-thread samples in the reader potential hang were in
`swift_conformsToProtocolMaybeInstantiateSuperclasses`: cold Swift conformance-cache
lookups. Callers were SwiftUI's stored-property `DynamicProperty` checks
(`DynamicPropertyCache.fields`), body-type resolution (`BodyAccessor.makeBody`, via
mangled-name requirement checks), and `Text` attribute-scope descriptions. JavaScriptCore
and Prism had no main-thread samples. An LLDB breakpoint on the runtime's cache insertion
counted 882 main-thread misses during one baseline reader open. Each one costs roughly
0.35 ms on the simulator. The app binary has only 2,675 conformance records, so the per-miss
cost is the scan over all loaded system images. Hardware may scan far less; that was not measured.

Loading an image that contains Swift conformances clears the whole runtime cache. When
XCTest attached, accessibility support loaded about 250 images. A warm-up run at launch was
therefore lost before the UI test opened a folder, so warm-up starts from the folder view.

### Change

- Textual: `StructuredText.prepareRendering(shouldContinue:)` runs on the caller's thread.
  For the default block views, styles and interaction modifiers, it resolves body types and
  `View`/`ViewModifier` conformances. It also checks their stored property types for
  `DynamicProperty`. It converts a one-character string through the SwiftUI and Textual
  attribute scopes and reflects four body fonts into the existing provider cache. See the
  [provenance](../Vendor/Textual/UPSTREAM.md).
- App: `ReaderWarmUp` does the same for the reader chrome, the document switch, the source
  view, inline images and Home's Recents section, then calls Textual. Each `FolderView`
  waits 1 s for its own first layout and then starts warm-up as a detached utility task.
  One run is in flight at a time, so a repeated run only hits caches. Leaving the folder
  within 1 s skips warm-up, and backgrounding the app cancels it between types.
- No view is created, no body or environment is evaluated, and nothing touches disk or the
  network. Types that are not listed are resolved on first display as before. Most remaining
  misses are SwiftUI-internal types, private Textual environment keys and closure-typed
  properties, which cannot be named here.

### Before and after

The build was Release with `ENABLE_TESTABILITY=YES`. Each run used this sequence:

1. Install the app and launch it once, discarding that first launch.
2. Launch a fresh `--demo` process and attach Time Profiler (`xctrace --attach RemoteFiles`, 45 s).
3. Run only `testBrowseReadRefreshAndReturn` with `TEST_RUNNER_REMOTEFILES_PROFILE_EXISTING_APP=1`.

Baseline (HEAD `e7ffec0`) and patched runs alternated, five of each. The measurement window
is 1.8 s from the UI test's synthesized tap on *Latest report*, aligned using the trace and
test start times.

| Reader open, 1.8 s window | Baseline | Warm-up |
| --- | ---: | ---: |
| Runs with a reader potential hang | 5 of 5 | 2 of 5 |
| Potential-hang duration | 368–530 ms (median 488) | 262 and 281 ms; none in 3 runs |
| Median main-thread busy samples (≈1 ms each) | 660 | 459 |
| Median main-thread samples with a conformance-lookup leaf | 326 | 144 |

The folder open, measured over 1.5 s from the *Projects* tap, was unchanged. Median busy
samples were 384 before and 390 after. Folder potential hangs occurred in both builds (3 of 5
and 5 of 5), and every one began before warm-up ran. Warm-up itself took 225–291
background-thread samples, about 1 s after the folder appeared.

An earlier batch of five pairs started warm-up immediately when the folder appeared. It
recorded 418–557 ms baseline reader hangs against one 322 ms hang in five patched runs. That
warm-up could overlap the folder's own first layout, which is why the 1 s delay was added.

These are simulator results under XCTest automation, which loads extra images. They show
less main-thread work and fewer, shorter reader hangs. They do not establish the sub-200 ms
cached-display target or any improvement on a physical device.

### Regression checks

- `swift test --package-path Vendor/Textual` passed 5 tests. Two are new warm-up tests: one
  covers off-thread, complete and repeatable runs, and one checks that it stops when asked.
- `swift test` ran 129 tests: 13 skipped, 0 failures.
- `REMOTEFILES_TEST_PORT=22422 scripts/test-openssh.sh xcodebuild … test` ran on the
  iPhone 18 Pro simulator:
  - Hosted: 194 tests, 2 skipped (device-only file protection and the latency benchmark).
  - UI: 23 tests, 14 passed and 9 opt-in real-server tests skipped, 0 failures.
- `ReaderWarmUpTests` covers three behaviours:
  - warm-up runs off the main thread, coalesces runs and repeats cheaply;
  - it stops between types when cancelled;
  - a rendered Markdown document's pixels are identical before and after warm-up.

Evidence (not committed) is in `/private/tmp/remotefiles-reader-evidence/`:

- `final2-{base,warm}-N.trace` with `-hangs.xml`, `-samples.xml`, `-test.log` and `.xcresult`.
  Warm run 2 was lost to an `xctrace` save hang, and run 6 replaces it.
- The earlier `final-*` batch.
- LLDB miss logs: `conf2-conformances.tsv` (baseline) and `conf11-conformances.tsv` (patched).
- Test logs: `ios-tests.log`, `swift-test.log` and `textual-tests.log`.

## Cause and implementation

The original Debug and Release recordings showed approximately 0.6 seconds of
cold-reader main-thread unresponsiveness. Main-thread samples implicated SwiftUI
view/type metadata and text layout, plus Textual's first JavaScriptCore/Prism
initialization. Markdown preparation already ran on its own actor; this was not
an SFTP or document-parsing stall.

Textual's shared tokenizer was an actor with a synchronous initializer. That
initializer still executed on its caller, so first access from SwiftUI created
a JavaScript context and loaded/evaluated Prism on the main thread before the
actor hop. The context is now a lazy, actor-isolated property first accessed by
`tokenize`. Initialization remains once per tokenizer, serialized by the actor;
failure still returns plain code tokens. Highlighting is retained.

The heterogeneous Markdown block switch now returns an `AnyView` explicitly at
each branch, avoiding a single nested conditional view type spanning every block
implementation. Type erasure is confined to that existing block boundary.
Block IDs, formatting, text selection and overflow behavior remain unchanged. The measurements below cover both changes together and do not isolate
the type-erasure change's contribution.

The small local fork is based on the exact original Textual commit; its MIT
license and Prism resources are retained. Only two production source files differ
from that upstream checkout. See [provenance](../Vendor/Textual/UPSTREAM.md).

## Before and after

| Measurement | Original | Patched |
| --- | ---: | ---: |
| iPhone 18 Pro simulator, iOS 27.0, Release: cold-reader potential-hang duration | 627.30 ms | 314.92 ms |
| Same simulator: reader-interval main-thread leaf samples in Swift protocol-conformance lookup | 189 | 172 |
| Physical iPhone 17 Pro, iOS 27.0 (24A437): potential hangs over 250 ms during 60-second journey | 0 | 0 |
| Physical iPhone: inclusive tokenizer main-thread samples | 38 | 0 |
| Physical iPhone: inclusive tokenizer background-thread samples | 1 | 39 |

These are individual before/after traces, not a statistically established 50%
speedup. CPU samples were approximately 1 ms; inclusive counts overlap and are
not elapsed-time allocations. The device result demonstrates moving work off the
main thread, not eliminating its CPU cost. The original simulator stall did not
reproduce on the physical phone, so no 0.6-second iPhone improvement is claimed.

Both physical builds used optimized Release with `ENABLE_TESTABILITY=YES`,
required by the hosted core tests' `@testable` imports. Simulator main-app builds
used ordinary Release. No compilation ran during either recording. Each journey
used a fresh process and the same demo report. The physical UI test activated the
already launched process so Instruments retained its attachment, then exercised
Home → Projects → report → Source → Rendered → Refresh → Projects → Home.

The simulator recording also included an earlier, separate navigation/runtime
startup event: 524.84 ms before and 494.99 ms after. It must not be mistaken for
the reader event. The residual 314.92 ms reader interval is dominated by Swift
protocol-conformance/metadata work and SwiftUI text/layout initialization. The
patch does not meet a universal no-hitch target. Representative large-document,
1,000-entry directory, cellular/Tailscale and sub-200 ms cached-display acceptance
remain outstanding.

## Regression checks

- Optimized simulator and signed physical-device builds passed. The patched app
  remains installed; the phone locked after testing, preventing the final normal relaunch.
- Final physical run: **27 core tests + 2 UI tests passed, zero failures**;
  **5 real-SFTP tests skipped** because the fixture is host-local.
- Three focused Textual tests passed: exact Swift token output, unsupported-language
  fallback, and eight concurrent first-use requests preserving Unicode text and
  keyword highlighting.
- The patched simulator reader was visually checked at the top and at its table
  and highlighted code block; rendered/source switching and scrolling succeeded.
- Root and Xcode dependency lockfiles retain matching arrays of 11 remote pins;
  Textual is now local and its original revision is recorded in its provenance.

## Reproduction and local evidence

Run the tokenizer regression tests:

```sh
swift test --package-path Vendor/Textual
```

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

Temporary evidence (not committed binary artifacts):

- `/private/tmp/remotefiles-device-before.trace` and `remotefiles-device-after.trace`:
  60-second Time Profiler recordings; adjacent `-hangs.xml` and `-samples.xml` exports.
- `/private/tmp/remotefiles-sim-before.trace` and `remotefiles-sim-after.trace`:
  40-second recordings; adjacent `-hangs.xml` and `-samples.xml` exports.
- `/private/tmp/remotefiles-device-before.xcresult` and `remotefiles-device-after.xcresult`:
  successful profiled UI journeys.
- `/private/tmp/remotefiles-performance-final.xcresult` and `.log`:
  final full device tests, completed 14:40:42 local time.
- `/private/tmp/remotefiles-textual-tests.log`: focused tokenizer tests.

Export tables with `xcrun xctrace export --input TRACE --xpath
'/trace-toc/run[@number="1"]/data/table[@schema="potential-hangs"]' --output FILE`;
use schema `time-profile` for sample stacks. Resolve XML `ref` attributes against
IDs and exclude sentinel rows without `tagged-backtrace` when counting samples.
