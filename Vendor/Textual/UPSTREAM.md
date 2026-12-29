# Textual provenance and local patches

Vendored from https://github.com/gonzalezreal/textual at commit
`01b51875a5406eefc95f52a058cb059e7bc94dc4` (the original preview pin).
The MIT license is retained. On iOS, prose is drawn by an engine added here, `ProseText/`; code, tables and
other platforms keep upstream's rendering.

It was chosen because it renders Foundation's parsed Markdown as native SwiftUI text, with selection and copying
and no web view, and scrolls wide code and tables on their own. `DocumentContentView` is the app's only use of it.

Removed, because the app never used them:

- The Markdown parser, its syntax extensions and custom emoji. The app parses with Foundation and passes
  `StructuredText` an `AttributedString`, now its only initializer.
- Image and emoji loading. Upstream's default loader fetches image URLs with URLSession, and the app
  used to override it with one that refused. Now nothing in this copy can load anything: a run with an
  image URL shows its text. Attachments remain for maths fences, without their PNG export, which only
  images supplied.
- `InlineText`, the GitHub style, the plain highlighter theme, the deprecated API, and the previews of
  the default styles, which used the parser.
- The `swift-concurrency-extras` dependency. `AnyFontProvider+Font.swift` was its only user and now
  uses `OSAllocatedUnfairLock`.

## Local changes

Before/after evidence and limitations are recorded in `../../docs/READER_PERFORMANCE.md`.

### Reading positions

- `OverflowGeometryCache.swift`: exports content-free text/block reading
  snapshots for app-owned persistence and restores them after layout changes. Geometry keys have a
  64-entry / estimated 2 MiB budget, clear on detachment, and expose explicit
  memory-pressure/inactivity eviction. Document identity retains a SHA-256 digest instead of the
  original text. Existing deferred-rendering correction remains. Prose anchors measure the caret
  reconstructed from their saved character offset, matching restoration at paragraph and
  wrapped-line boundaries where two visual carets share that offset. A hosted viewport regression
  reproduces a 47-point jump without relying on swipe timing. Deferred-block correction applies one
  final accumulated layout delta when a main-thread stall outlasts its frame budget, then retires
  without extending the two-second deadline. Active touch scrolling takes precedence over that final
  correction. Hosted controlled-region regressions cover the late frame, bounded retirement and
  touch takeover, alongside the full overflow viewport suite.

  It waits for a replacement viewport/selection model before starting the bounded five-second
  reading-anchor correction window. Attachment waiting has its own ten-second limit. Previously the
  correction deadline ran while SwiftUI was still mounting large rendered content, so a slow
  Source-to-Rendered transition could discard the logical anchor and retain a pixel offset for
  different block heights. The reader regression includes an intentionally delayed attachment and
  keeps the original prose-character test. A resolvable attached anchor starts that correction
  window even while its asynchronous region is unready; it must not first consume the attachment
  wait and then start another correction budget. A controlled attached/unready-region regression
  retains the separate delayed-attachment and prose-character checks.

  Reading-anchor corrections measure from the top of the document's content rather than offset zero,
  so an anchor near the top keeps its position when the scroll view runs under the navigation bar,
  and is no longer clamped below its inset. The reading anchor is sampled inside the content's
  column, at least 10 points in from its left edge, rather than always 30 points from the
  viewport's. A reader that centres a narrower column in a wide window, as RemoteFiles does on a
  full-width iPad, left that point in the empty margin, so no anchor was captured. Positions then
  fell back to raw offsets, and the visible line moved by hundreds of points after a fast jump.
  Where the column starts within 20 points of the viewport's edge, as on an iPhone, the point is
  unchanged. `OverflowViewportTests` covers a 1,180-point-wide window.

  Internal, read-only `isCorrectingGeometry` and `geometryCorrectionCount` let
  `OverflowViewportTests` wait for a jump's deferred-block corrections to finish instead of sleeping
  two seconds. Behaviour is unchanged. The fixed sleep could read the position after a block's
  layout and before the next frame's correction (3 of 13 runs on an iPad Pro 11-inch (M5)
  Simulator).

### Selection

- `TextSelectionCoordinator.swift`, `TextSelectionModel.swift`: `hasActiveSelection`
  is a stored observable flag instead of a computed scan of the observed model
  list. Models register from UIKit representable updates in the middle of SwiftUI
  updates; observing that list let a registration fire an `Overflow` region's
  one-shot observation mid-update, SwiftUI dropped the invalidation, and the later
  deselection went unobserved, so an offscreen code block stayed mounted
  indefinitely (reproduced 3 in 25 relaunched runs under CPU load, and on CI).
  The list is now `@ObservationIgnored`; the flag changes only when a selection
  starts, ends or its model is released (previously a released selected model kept
  the computed value stale without notifying observers).
  A model that moves to another coordinator (or none) unregisters from the previous
  one, which recomputes its flag. `TextSelectionCoordinatorTests` covers
  registration, moving and releasing a selection, and coordinator changes without
  SwiftUI.
- `Overflow.swift`, `TextSelectionCoordinator.swift`: an offscreen region kept
  mounted only for a selection now waits for that selection to end
  (`TextSelectionCoordinator.selectionEnded()`) and then retires itself. It no
  longer depends only on SwiftUI restarting its `.task(id:)` with the changed
  flag. On deselection every region's retention id changes in the same update.
  On a slow host SwiftUI logged "onChange(of: RetentionWork) action tried to
  update multiple times per frame" and never restarted the task, although the
  body had already read the cleared flag. The code block stayed mounted
  indefinitely, on CI and in 2 of 12 local runs with the simulator test host
  duty-cycled to 25% CPU.
  `TextSelectionCoordinatorTests` covers the wait ending on deselection and
  release, staying active while a selection moves between regions, and ending
  on cancellation.
- `TextSelectionCoordinator.swift`: a fragment reports whether it holds a selection
  (`StructuredText.SelectionKey`), so RemoteFiles keeps the views of a selected fragment while it
  is far from the screen. An ordinary document reads no flag and reports `false`.
- `TextSelectionCoordinator.swift`, `TextSelectionModel.swift`, `UITextInteractionView.swift`:
  fragments can share a `StructuredText.SelectionGroup`
  (`.textual.structuredTextSelectionGroup(_:)`). Each fragment has a coordinator of its own, so
  upstream a selection made in one left the selection in another standing, and a tap cleared only
  the fragment tapped. A coordinator in a group ends the selections of the others when text is
  selected in it or a tap dismisses its selection. Without a group nothing changes.
  `LongDocumentViewTests.testASelectionOrATapInOnePieceEndsTheSelectionInAnother` covers both.
- `UIKitTextSelectionInteraction.swift`, `UIKitTextInteractionOverlay.swift`: the native selection overlay is
  given the current text layouts and its coordinator, and passes both to the selection model each time SwiftUI
  updates it.

### Links and navigation

- `NavigationTarget.swift`, `TextBuilder.swift`, `TextFragment.swift` and
  `BlockContent.swift`: a public UUID attribute and one-shot reveal modifier let
  the reader navigate to a selected range using its resolved text geometry.
  A noninteractive iOS bridge reveals the range through nested scroll views;
  offscreen code/table placeholders are staged into view before exact reveal.
  Other platforms retain normal rendering. `HighlightedTextFragment.swift`
  preserves the active target and its contrast colors across lossless code
  tokenization. No link, selection or gesture behavior is replaced.
- `NavigationTarget.swift`: revealing a target keeps it clear of the scroll view's
  adjusted content insets, so a heading or Find match doesn't land under a bar.
- `WithInlineStyle.swift`: link colour no longer overrides a revealed match's colour.

### Code

- `SourceCodeTokenization.swift`: a small public, lossless token API exposes the
  existing actor-isolated Prism tokenizer to the app's source reader. It does not
  add grammars, execute source files, or interpret them as Markdown. The app owns
  filename detection, colors, cancellation, cache limits and plain-text fallback.
- `CodeTokenizer.swift`: constructing the shared actor is cheap; JavaScriptCore
  context creation, bundled Prism loading and evaluation are deferred to a lazy
  actor-isolated property accessed during tokenization. The synchronous actor
  initializer previously ran that work on the main-actor caller. Initialization
  still happens once, actor access stays serialized, and a missing context or
  resource still returns plain tokens.
- `CodeTokenizer.swift`, `Prism/prism-bundle.js`: Prism input is capped at
  256 KiB before entering JavaScriptCore. Flattening uses bounded iterative
  traversal with 16,000-token and lossless-output limits; invalid or over-budget
  bridge results fall back to one plain token containing the exact source. This
  applies the app's existing source-highlighting budget to rendered Markdown
  fences and prevents token amplification from growing an unbounded Swift array.
- `Prism/prism-bundle.js`, `CodeTokenizer.swift`: the SPARQL grammar is removed. It extends Turtle, which
  upstream's bundle leaves out, so it threw while loading and none of the grammars after it existed: diff,
  git, HTTP, regex, Docker and nginx. They are now supported, and a load failure is logged. Flattening gives
  each changed line of a diff its `inserted` or `deleted` type, which Prism records only as an alias.
- `CodeTokenizer.swift`, `CodeBlock.swift`, `HighlightedTextFragment.swift`, `Overflow.swift`,
  `TextSelectionInteraction.swift`, `TextLayoutCollection.swift`, `LiveTextLayoutCollection.swift`,
  `TextLayoutCollection+AttributedStringAccess.swift`, `TextLayoutCollection+Positioning.swift`:
  plain fences, unknown or empty Prism grammars (`plain`, `plaintext`, `text`, `txt`), oversized
  inputs and single lines over 4 KiB skip Prism tokenization and follow-up highlight frames (short
  blocks render synchronously on frame 1; tall chunked blocks resolve their visible slice on initial
  `onGeometryChange`). Supported languages drop the wasted intermediate plain-token build, highlight
  off the main thread in one pass with pre-resolved theme containers and merged unstyled spans, and
  keep approximate byte- and count-bounded thread-safe LRU token and highlight caches
  (`StructuredText.prehighlightCodeBlocks` and `StructuredText.clearCodeHighlightCache`). Tall
  code blocks (>36 lines) in horizontal-scroll viewports virtualize into ~24-line `TextFragment`
  chunks inside the same `Overflow` container with hidden UTF-16 and display-column widest-line
  keepers, exact newline joining and offset accounting across chunk boundaries, `CodeChunkAttribute`
  selection reconciliation as offscreen chunks mount, and all-chunk retention scoped to that code
  block's local `TextSelectionModel` or assistive technologies. `viewportOverflowRendering` accepts
  `retiresOffscreenCodeBlocks: false` (scoped to `CodeBlock` via `overflowIsCodeBlock`, leaving
  table retirement unchanged) for divided documents whose outer window already manages piece lifetime.

### Prose drawn without SwiftUI text (iOS)

- `ProseText/` (`ProseStyle.swift`, `ProseLayoutEngine.swift`, `ProseLayoutCollection.swift`,
  `ProsePieceView.swift`, `ProseText.swift`), `StructuredText.swift`, `Style.swift`, `View+Textual.swift`,
  `UITextInteractionView.swift`, `UITextInteractionView+UITextInput.swift`, `TextLayoutCollection.swift`:
  `StructuredText.Style` adds an optional `proseStyle: StructuredText.ProseStyle?` (cleared by
  downstream custom block, inline, and `listItemSpacing` modifiers). On iOS, eligible prose-only
  prepared documents (no code blocks, tables, images or attachments) with text selection on render
  via a single main-actor CoreText leaf view (`ProseText` / `ProsePieceView`) with bounded LRU piece and
  per-block line caches (`StructuredText.clearProseLayoutCache()`; a piece is keyed by its text,
  width, style and traits, not by its place in the document), viewport-gated 768 pt drawing
  strips backed by a shared per-scroll-view observer, logical grapheme-cluster `ProseLayoutCollection`
  slices and per-`CTRun` visual span geometry for LTR/RTL/mixed bidi/Indic/ligatures/ZWJ emoji,
  O(log B + log L) link hit-testing (`TextLayoutCollection.url(for:)`), deferred `UITextInteraction`
  installation (`deferInteractionSetup`), disarmed reveal probes, and VoiceOver headings,
  ordered-list markers, merged link actions, `accessibilityActivate()`, activation points on the
  link's text and Links rotor.
- `ProseText/MixedContent.swift`, `StructuredText.swift`, `TextSelectionInteraction.swift`,
  `UIKitTextSelectionInteraction.swift`, `View+TextLayoutCollection.swift`: a document that would be
  eligible but for some top-level blocks, such as code blocks, tables or a list with a listing in it, is
  drawn as runs of `ProseText` with those blocks between them as SwiftUI views. One selection overlay
  covers them all, over a `MixedTextLayoutCollection` of the prose layouts and SwiftUI's own, so
  selection, copying, link taps and reading anchors span the document as they do in `BlockContent`.

### Blocks and lists

- `StructuredText.swift`: an `AttributedString` initializer renders an
  already prepared document without a parsing state transition. Attribute-only
  navigation updates and refreshed text retain the same rendering subtree,
  avoiding an intermediate empty layout that can reset the reader's scroll.
- `BlockContent.swift`: type erase at the existing heterogeneous block boundary
  with explicit `AnyView` returns. This avoids a nested `ConditionalContent`
  metadata tree spanning all Markdown block implementations on first display;
  the selected view, formatting and block identifiers remain the same.
- `BlockVStack.swift`, `BlockContent.swift`: a `StructuredText` can be told it is a fragment of
  a longer document (`.textual.structuredTextFragment`, `StructuredText.Fragment`). The root
  block stack then reports the spacing its first block asks for above and its last below
  (`StructuredText.EdgeSpacingKey`), the list-item spacing where the fragment continues a list
  from the fragment before or into the one after. RemoteFiles lays a long document out as
  fragments in a layout of its own and collapses the spacing between two of them as
  `BlockVStackLayout` does between two blocks. Without a fragment nothing is reported and
  rendering is unchanged.
- `BlockVStack.swift`: before `BlockSpacingKey` preferences arrive on frame 1, `BlockVStackLayout.makeCache`
  returns a default 12 pt gap instead of querying `subview.spacing.distance(...)`, avoiding an extra
  CoreText typeset pass on every block for spacing that is immediately replaced on the next update
  (and `.onAppear` unlocks the fallback for styles that emit no `BlockSpacingKey` change).
- `OrderedList.swift`: a list marker is laid out at the width it needs (`fixedSize()`). Beside a
  paragraph the item's stack offered a three-digit marker less than that, so "100." wrapped to
  "10" over "0." and reported the narrower width, and the marker column never grew. Seen in any
  numbered list of a hundred items, laid out at once or in pieces.
- `BlockVStack.swift`: the marker of a list item with a code block in it is level with the item's first
  line. Upstream worked out that line's height from the whole item's, less what its text baselines span.
  A code block reports no baseline, so its height counted as the first line's and moved the marker down.
  `LongDocumentViewTests.testAListMarkerStaysOnTheFirstLineOfAnItemWithSeveralBlocks` covers it.

### SwiftUI text

- `WithInlineStyle.swift`, `TextFragment.swift`, `TextBuilder.swift`: a paragraph's text is there
  for its first layout. Upstream styled the inline runs in an `onChange` after a first layout with
  an empty string, and built the `Text` in another after that, so each paragraph was laid out
  three times and was briefly a line high. The styled string and the builder are now made while
  the body is evaluated, and kept for an unchanged input in a reference held by `@State`.
  `TextBuilder.sizeChanged` no longer sets `text` when the attachment sizes are the ones it
  already has, which laid the fragment out once more for the same text. Overflow readiness, which
  waited for both steps, is reported at once.
- `TextLinkInteraction.swift`, `AttachmentOverlay.swift`, `TextFragment.swift`: a fragment with no
  link has no link overlay, and one with no attachment has neither the attachment overlay nor the
  observer of its container's size. Upstream gave every paragraph both overlays, each with a
  `GeometryReader` over the text's layout, and a tap gesture over its whole area. Links and
  attachments behave as before. A tap on a paragraph without a link is no longer taken by that
  gesture.
  Together these took the main-thread time to build eight paragraphs from about 40 ms to about
  29 ms, and stopped it growing with the number of paragraphs already built (48 to 54 ms with
  twice as many, now 29 to 33 ms); figures and method in `../../docs/READER_PERFORMANCE.md`.
- `TextBuilder.swift`, `TextFragment.swift`, `NavigationTarget.swift`: consecutive runs with no
  attachment, link or navigation target coalesce into a single `Text(AttributedString)` instead
  of concatenating one `Text` per run (which built a >500-deep `ConcatenatedTextStorage` chain
  for syntax-highlighted code); multiple segments join as a balanced binary tree. Attachment, link,
  and navigation-target presence are scanned once per builder. `NavigationTargetOverlay` attaches
  `overlayPreferenceValue(Text.LayoutKey.self)` only on fragments carrying a navigation target
  (matching `TextLinkInteraction`'s `hasLinks` gating). `Text.Layout.isTextFragment` inspects the first
  non-empty line (and falls back to the line fragment's `.codeBlock` presentation intent for
  all-blank chunks) so fragments starting on or consisting solely of blank lines are not dropped
  from `LiveTextLayoutCollection`.
- `LiveTextLayoutCollection.swift`, `TextSelectionModel.swift`: `LiveTextLayoutCollection.isEqual(to:)`
  compares each layout's `Text.Layout` and resolved origin instead of the `Text.LayoutKey` anchors,
  and `LiveTextLayout` snaps a resolved origin to 1/1024 pt. In a scroll view the anchors change on
  every frame while the layouts and their resolved origins don't (beyond about 1e-12 pt of rounding
  at 3x), so the selection model was
  handed a new collection each frame and the reader's per-frame anchor read materialized every
  paragraph again through `Mirror`. `TextSelectionModel.layoutCollection` is readable
  (`private(set)`) so a test can check that scrolling keeps it.

### Accessibility

- `Heading.swift`, `UnorderedList.swift`, `Table.swift`, `TableCell.swift`, `UITextInteractionView.swift`: headings carry the heading trait; decorative unordered-list
  markers are hidden from assistive technologies. The transparent UIKit text
  selection overlay is hidden from accessibility so VoiceOver reads the underlying
  text and links without a duplicate editable-field hint. `UITextInteractionView`
  overrides its `isAccessibilityElement`/`accessibilityElementsHidden` getters:
  once assistive technologies load, UIKit's accessibility bundle replaces UIView's
  getter and reported the overlay as an element despite the stored `false`.
  Table cells combine
  plain content with column-header and row/column context; linked cells retain
  their child link targets. Header cells carry the heading trait. These changes target the iOS reader; selection gestures remain
  on the existing overlay. Actual iOS VoiceOver regressions use the production
  package through the `RemoteFilesAccessibility` scheme.
- `AssistiveTechnology.swift`: with VoiceOver, Switch Control, Speak Screen or AssistiveTouch on, code blocks
  and tables stay complete away from the screen. `Overflow.swift` and `HighlightedTextFragment.swift` share it.

### Package and shared helpers

- Package manifest: omit the snapshot-testing dependency, the upstream test target and watchOS, which has
  no JavaScriptCore. The tokenizer tests kept from upstream are in the app's `CodeTokenizerTests`.
- `Internal/Helpers/LRUCache.swift`: the one bounded cache behind code tokens, highlighted code, laid-out
  prose and its lines.
- `Internal/Helpers/RenderingWarmUp.swift`: a public, nonisolated
  `StructuredText.prepareRendering(shouldContinue:)` lets the app move first-display
  Swift runtime lookups off the main thread. On the caller's thread it resolves the body
  types and `View`/`ViewModifier` conformances of the default block views, styles and
  interaction modifiers, checks stored property types for `DynamicProperty`, converts a
  one-character string through the SwiftUI and Textual attribute scopes, and reflects four
  body fonts into the existing lock-isolated provider cache. It creates no views, evaluates
  no bodies, reads no environment and performs no I/O; repeated calls only hit runtime
  caches. Types missing from its lists are simply resolved on first display as before.
  `TextualNavigationRevealTests` covers it.

Keep this fork small and return to the pinned upstream package when an equivalent verified fix is available.
