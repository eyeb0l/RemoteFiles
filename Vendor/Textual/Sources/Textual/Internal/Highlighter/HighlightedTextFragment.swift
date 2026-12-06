import SwiftUI
#if os(iOS)
  import UIKit
#endif

// MARK: - Overview
//
// HighlightedTextFragment displays syntax-highlighted code.
// - Plain fences, unknown/empty Prism grammars, and themes without token styling render
//   synchronously on frame 1 with zero model state and zero follow-up frames.
// - Supported languages check a thread-safe LRU cache synchronously on frame 1 so cached or
//   pre-highlighted blocks also render in a single frame. On a cold miss, plain text renders
//   immediately while tokenization and attributed-string construction run off the main actor,
//   publishing a single final result.
// - Tall code blocks (> 36 lines) inside a scrolling viewport are sliced on logical line
//   boundaries into ~24-line chunks inside the same Overflow container so only chunks near the
//   viewport allocate Text/CoreText layouts and ARGB backing stores, while keeping exact full
//   height, widest-line horizontal width, Find reveal, VoiceOver, selection, and newline copy.
//
// The presentationIntent is preserved after highlighting so pasteboard formatters can
// reconstruct the block structure when copying code.

struct HighlightedTextFragment: View {
  @Environment(\.overflowReadinessTracking) private var overflowReadinessTracking
  @Environment(\.overflowViewport) private var overflowViewport
  @Environment(\.overflowMode) private var overflowMode
  @Environment(\.textEnvironment) private var textEnvironment

  private let content: AttributedSubstring
  private let languageHint: String?
  private let theme: StructuredText.HighlighterTheme

  init(
    _ content: AttributedSubstring,
    languageHint: String?,
    theme: StructuredText.HighlighterTheme
  ) {
    self.content = content
    self.languageHint = languageHint
    self.theme = theme
  }

  var body: some View {
    if let languageHint,
      CodeTokenizer.shared != nil,
      CodeTokenizer.supports(language: languageHint),
      !theme.tokenProperties.isEmpty
    {
      AsyncHighlightedCodeFragment(
        content,
        languageHint: languageHint,
        theme: theme,
        overflowReadinessTracking: overflowReadinessTracking,
        overflowViewport: overflowViewport,
        overflowMode: overflowMode,
        textEnvironment: textEnvironment
      )
    } else if theme.tokenProperties[.plain] != nil {
      AsyncHighlightedCodeFragment(
        content,
        languageHint: nil,
        theme: theme,
        overflowReadinessTracking: overflowReadinessTracking,
        overflowViewport: overflowViewport,
        overflowMode: overflowMode,
        textEnvironment: textEnvironment
      )
    } else {
      PlainCodeFragment(
        content,
        theme: theme,
        overflowReadinessTracking: overflowReadinessTracking,
        overflowViewport: overflowViewport,
        overflowMode: overflowMode
      )
    }
  }
}

private struct PlainCodeFragment: View {
  @State private var planCache = PlanCache()

  private let content: AttributedSubstring
  private let theme: StructuredText.HighlighterTheme
  private let overflowReadinessTracking: Bool
  private let overflowViewport: OverflowViewport?
  private let overflowMode: OverflowMode

  init(
    _ content: AttributedSubstring,
    theme: StructuredText.HighlighterTheme,
    overflowReadinessTracking: Bool,
    overflowViewport: OverflowViewport?,
    overflowMode: OverflowMode
  ) {
    self.content = content
    self.theme = theme
    self.overflowReadinessTracking = overflowReadinessTracking
    self.overflowViewport = overflowViewport
    self.overflowMode = overflowMode
  }

  var body: some View {
    if overflowMode == .scroll, let viewport = overflowViewport,
      let plan = planCache.plan(for: content)
    {
      ChunkedCodeFragment(
        attributed: AttributedString(content),
        plan: plan,
        blockID: content.presentationIntent?.components.first?.identity ?? 0,
        theme: theme,
        viewport: viewport,
        isReady: true,
        overflowReadinessTracking: overflowReadinessTracking
      )
    } else {
      let readiness = overflowReadinessTracking
        ? OverflowContentReadiness(ready: true)
        : OverflowContentReadiness()
      TextFragment(content)
        .foregroundStyle(theme.foregroundColor)
        .environment(\.navigationRevealGeometryReady, true)
        .transformPreference(OverflowContentReadyKey.self) { $0.merge(readiness) }
    }
  }

  @MainActor final class PlanCache {
    private var lastContent: AttributedSubstring?
    private var lastPlan: CodeChunkSlicer.Plan?

    func plan(for content: AttributedSubstring) -> CodeChunkSlicer.Plan? {
      if let lastContent,
        lastContent.unicodeScalars.elementsEqual(content.unicodeScalars)
      {
        return lastPlan
      }
      let plan = CodeChunkSlicer.plan(for: String(content.characters[...]))
      lastContent = content
      lastPlan = plan
      return plan
    }
  }
}

private struct AsyncHighlightedCodeFragment: View {
  @State private var sync = SyncLookup()
  @State private var asyncModel = AsyncModel()

  private let content: AttributedSubstring
  private let languageHint: String?
  private let theme: StructuredText.HighlighterTheme
  private let overflowReadinessTracking: Bool
  private let overflowViewport: OverflowViewport?
  private let overflowMode: OverflowMode
  private let textEnvironment: TextEnvironmentValues

  init(
    _ content: AttributedSubstring,
    languageHint: String?,
    theme: StructuredText.HighlighterTheme,
    overflowReadinessTracking: Bool,
    overflowViewport: OverflowViewport?,
    overflowMode: OverflowMode,
    textEnvironment: TextEnvironmentValues
  ) {
    self.content = content
    self.languageHint = languageHint
    self.theme = theme
    self.overflowReadinessTracking = overflowReadinessTracking
    self.overflowViewport = overflowViewport
    self.overflowMode = overflowMode
    self.textEnvironment = textEnvironment
  }

  private struct RequestKey: Equatable {
    let languageHint: String?
    let theme: StructuredText.HighlighterTheme
    let environment: TextEnvironmentValues
    let presentationIntent: PresentationIntent?
  }

  var body: some View {
    let needsChunkPlan = overflowMode == .scroll && overflowViewport != nil
    let resolved = sync.resolve(
      content: content,
      languageHint: languageHint,
      theme: theme,
      environment: textEnvironment,
      needsChunkPlan: needsChunkPlan
    )
    let published = asyncModel.published?.key == resolved.cacheKey ? asyncModel.published : nil
    let highlighted = resolved.cached ?? published?.attributed
    let isReady = resolved.isReadyImmediately || published != nil
    let display = navigationMarked(highlighted ?? AttributedString(content))

    Group {
      if overflowMode == .scroll, let viewport = overflowViewport, let plan = resolved.chunkPlan {
        ChunkedCodeFragment(
          attributed: display,
          plan: plan,
          blockID: content.presentationIntent?.components.first?.identity ?? 0,
          theme: theme,
          viewport: viewport,
          isReady: isReady,
          overflowReadinessTracking: overflowReadinessTracking
        )
      } else {
        let readiness = overflowReadinessTracking
          ? OverflowContentReadiness(ready: isReady)
          : OverflowContentReadiness()
        TextFragment(display)
          .foregroundStyle(theme.foregroundColor)
          .environment(\.navigationRevealGeometryReady, isReady)
          .transformPreference(OverflowContentReadyKey.self) { $0.merge(readiness) }
      }
    }
    .task(id: resolved.cacheKey) {
      CodeHighlightCache.shared.noteObservedStyle(theme: theme, environment: textEnvironment)
      guard !resolved.isReadyImmediately, asyncModel.published?.key != resolved.cacheKey else {
        return
      }
      let result = await CodeHighlightCache.shared.highlight(
        code: resolved.code,
        codeUTF8: resolved.cacheKey.codeUTF8,
        language: languageHint,
        theme: theme,
        environment: textEnvironment,
        presentationIntent: content.presentationIntent,
        isVisible: true
      )
      guard !Task.isCancelled else { return }
      asyncModel.published = .init(key: resolved.cacheKey, attributed: result)
    }
  }

  // Highlighting rebuilds the attributed string from lossless tokens. Preserve
  // only the caller's active navigation range and its contrast colors, leaving
  // the syntax theme and pasteboard presentation intent intact elsewhere.
  private func navigationMarked(_ highlighted: AttributedString) -> AttributedString {
    guard content.runs.contains(where: { $0[TextualNavigationTarget.self] != nil }) else {
      return highlighted
    }
    let marked = content.runs.filter { $0[TextualNavigationTarget.self] != nil }
    guard !marked.isEmpty, highlighted.characters.elementsEqual(content.characters) else { return highlighted }
    var result = highlighted
    for run in marked {
      let start = content.characters.distance(from: content.startIndex, to: run.range.lowerBound)
      let length = content.characters.distance(from: run.range.lowerBound, to: run.range.upperBound)
      let lower = result.characters.index(result.startIndex, offsetBy: start)
      let upper = result.characters.index(lower, offsetBy: length)
      result[lower..<upper][TextualNavigationTarget.self] = run[TextualNavigationTarget.self]
      result[lower..<upper].backgroundColor = run.backgroundColor
      result[lower..<upper].foregroundColor = run.foregroundColor
    }
    return result
  }

  /// Non-observed synchronous lookup cache held across body re-evaluations so we don't copy
  /// `content` into a `String`/`Data` or hit the lock repeatedly for the same input.
  @MainActor final class SyncLookup {
    struct Resolution {
      let code: String
      let cacheKey: CodeHighlightCache.HighlightKey
      let cached: AttributedString?
      let isReadyImmediately: Bool
      let chunkPlan: CodeChunkSlicer.Plan?
    }

    private var lastContent: AttributedSubstring?
    private var lastKey: RequestKey?
    private var lastNeedsChunkPlan = false
    private var lastResolution: Resolution?

    func resolve(
      content: AttributedSubstring,
      languageHint: String?,
      theme: StructuredText.HighlighterTheme,
      environment: TextEnvironmentValues,
      needsChunkPlan: Bool
    ) -> Resolution {
      let requestKey = RequestKey(
        languageHint: languageHint,
        theme: theme,
        environment: environment,
        presentationIntent: content.presentationIntent
      )
      if let lastContent, let lastKey, let lastResolution,
        lastKey == requestKey,
        lastNeedsChunkPlan == needsChunkPlan,
        lastContent == content,
        lastContent.unicodeScalars.elementsEqual(content.unicodeScalars)
      {
        if lastResolution.cached != nil || lastResolution.isReadyImmediately {
          return lastResolution
        }
        // Re-check cache in case background highlighting populated it since the last body call.
        if let hit = CodeHighlightCache.shared.cachedHighlight(for: lastResolution.cacheKey) {
          let updated = Resolution(
            code: lastResolution.code,
            cacheKey: lastResolution.cacheKey,
            cached: hit,
            isReadyImmediately: true,
            chunkPlan: lastResolution.chunkPlan
          )
          self.lastResolution = updated
          return updated
        }
        return lastResolution
      }

      let code = String(content.characters[...])
      let codeUTF8 = Data(code.utf8)
      let cacheKey = CodeHighlightCache.HighlightKey(
        codeUTF8: codeUTF8,
        language: languageHint,
        theme: theme,
        environment: environment,
        presentationIntent: content.presentationIntent
      )
      let overLimit =
        codeUTF8.count > CodeTokenizer.maximumCodeBytes || CodeTokenizer.hasLongLine(code)
      let cached = overLimit ? nil : CodeHighlightCache.shared.cachedHighlight(for: cacheKey)
      let chunkPlan = needsChunkPlan ? CodeChunkSlicer.plan(for: code) : nil
      let resolution = Resolution(
        code: code,
        cacheKey: cacheKey,
        cached: cached,
        isReadyImmediately: overLimit || cached != nil,
        chunkPlan: chunkPlan
      )
      self.lastContent = content
      self.lastKey = requestKey
      self.lastNeedsChunkPlan = needsChunkPlan
      self.lastResolution = resolution
      return resolution
    }
  }

  @MainActor @Observable final class AsyncModel {
    struct Published {
      let key: CodeHighlightCache.HighlightKey
      let attributed: AttributedString?
    }

    var published: Published?
  }
}

/// Splits a tall code block along logical line boundaries (`\n`) so both plain and highlighted
/// versions share identical chunk boundaries and chunk counts.
enum CodeChunkSlicer {
  static let minimumLinesToChunk = 37
  static let linesPerChunk = 24
  static let minimumTrailingLines = 8

  struct ChunkSpec: Equatable, Sendable {
    let lineCount: Int
    let scalarStart: Int
    let scalarEnd: Int
  }

  struct Plan: Equatable, Sendable {
    let chunks: [ChunkSpec]
    /// Up to two candidate widest lines (max UTF-16 length and max display-column width,
    /// deduplicated when identical) so CJK/fullwidth/tabbed lines keep accurate scroll width.
    let widestLines: [String]
    let totalLines: Int
  }

  private static func displayColumnWidth(of scalar: Unicode.Scalar) -> Int {
    let v = scalar.value
    if v == 0x09 { return 8 }
    switch scalar.properties.generalCategory {
    case .nonspacingMark, .enclosingMark, .format:
      return 0
    default:
      break
    }
    if (0x1100...0x115F).contains(v)
      || (0x2E80...0xA4CF).contains(v)
      || (0xAC00...0xD7A3).contains(v)
      || (0xF900...0xFAFF).contains(v)
      || (0xFE10...0xFE6F).contains(v)
      || (0xFF00...0xFF60).contains(v)
      || (0xFFE0...0xFFE6).contains(v)
      || (0x1F300...0x1FAFF).contains(v)
      || (0x20000...0x3FFFD).contains(v)
    {
      return 2
    }
    return 1
  }

  static func plan(for text: String) -> Plan? {
    var lineRanges: [(start: Int, end: Int)] = []
    let scalars = text.unicodeScalars
    var lineStartScalar = 0
    var lineStartIndex = scalars.startIndex
    var lineUTF16 = 0
    var lineColumns = 0
    var scalarOffset = 0
    var widestUTF16 = -1
    var widestUTF16Range: Range<String.Index>?
    var widestColumns = -1
    var widestColumnsRange: Range<String.Index>?

    func finishLine(endIndex: String.Index) {
      lineRanges.append((lineStartScalar, scalarOffset))
      if lineUTF16 > widestUTF16 {
        widestUTF16 = lineUTF16
        widestUTF16Range = lineStartIndex..<endIndex
      }
      if lineColumns > widestColumns {
        widestColumns = lineColumns
        widestColumnsRange = lineStartIndex..<endIndex
      }
    }

    var index = scalars.startIndex
    while index < scalars.endIndex {
      let scalar = scalars[index]
      if scalar.value == 0x0A {
        finishLine(endIndex: index)
        scalarOffset += 1
        index = scalars.index(after: index)
        lineStartScalar = scalarOffset
        lineStartIndex = index
        lineUTF16 = 0
        lineColumns = 0
      } else {
        lineUTF16 += scalar.utf16.count
        lineColumns += displayColumnWidth(of: scalar)
        scalarOffset += 1
        index = scalars.index(after: index)
      }
    }
    finishLine(endIndex: scalars.endIndex)

    guard lineRanges.count >= minimumLinesToChunk else { return nil }
    // An entirely blank fence has zero glyphs and negligible rasterization cost; keep it whole.
    guard lineRanges.contains(where: { $0.start < $0.end }) else { return nil }

    let maximumFoldedBlankLines = linesPerChunk * 4
    var chunks: [ChunkSpec] = []
    var startLine = 0
    while startLine < lineRanges.count {
      var endLine = min(startLine + linesPerChunk, lineRanges.count)
      if lineRanges.count - endLine > 0, lineRanges.count - endLine < minimumTrailingLines {
        endLine = lineRanges.count
      }
      // Avoid emitting an all-blank chunk when a nearby non-blank line can anchor it: all-blank
      // Text layouts have no glyph runs for CodeChunkAttribute or Find reveal, and TextKit 2
      // materializes an extra trailing newline on an all-blank trailing chunk.
      let hasContent = (startLine..<endLine).contains { lineRanges[$0].start < lineRanges[$0].end }
      if !hasContent {
        let searchLimit = min(lineRanges.count, startLine + maximumFoldedBlankLines)
        if let nextNonBlank = (endLine..<searchLimit).first(where: { lineRanges[$0].start < lineRanges[$0].end }) {
          endLine = nextNonBlank + 1
          if lineRanges.count - endLine > 0, lineRanges.count - endLine < minimumTrailingLines {
            endLine = lineRanges.count
          }
        } else if endLine == lineRanges.count, let previous = chunks.last,
          previous.lineCount + (endLine - startLine) <= maximumFoldedBlankLines
        {
          // Trailing blank lines fold into the preceding non-blank chunk.
          chunks[chunks.count - 1] = ChunkSpec(
            lineCount: previous.lineCount + (endLine - startLine),
            scalarStart: previous.scalarStart,
            scalarEnd: lineRanges[endLine - 1].end
          )
          break
        }
      }
      chunks.append(
        ChunkSpec(
          lineCount: endLine - startLine,
          scalarStart: lineRanges[startLine].start,
          scalarEnd: lineRanges[endLine - 1].end
        )
      )
      startLine = endLine
    }
    guard chunks.count > 1 else { return nil }

    var widestLines: [String] = []
    if let widestUTF16Range, !widestUTF16Range.isEmpty {
      widestLines.append(String(text[widestUTF16Range]))
    }
    if let widestColumnsRange, !widestColumnsRange.isEmpty, widestColumnsRange != widestUTF16Range {
      let candidate = String(text[widestColumnsRange])
      if widestLines.first != candidate {
        widestLines.append(candidate)
      }
    }
    if widestLines.isEmpty {
      widestLines = [" "]
    }
    return Plan(chunks: chunks, widestLines: widestLines, totalLines: lineRanges.count)
  }

  /// Slices `attributed` into one `AttributedString` per chunk in a single forward pass.
  /// Returns the chunk strings and the set of chunk indices carrying a `TextualNavigationTarget`,
  /// stripping duplicate target UUIDs if a single match spans a chunk boundary so only the starting
  /// chunk drives reveal completion, and pinning a boundary-only match (`\n`) to its adjacent chunk.
  static func slice(
    _ attributed: AttributedString,
    using plan: Plan
  ) -> (chunks: [AttributedString], pinnedTargets: Set<Int>) {
    let scalars = attributed.unicodeScalars
    var cursor = scalars.startIndex
    var cursorOffset = 0
    var result: [AttributedString] = []
    result.reserveCapacity(plan.chunks.count)
    var pinned: Set<Int> = []
    var claimedTargets: Set<UUID> = []

    for (chunkIndex, spec) in plan.chunks.enumerated() {
      let startDelta = max(0, spec.scalarStart - cursorOffset)
      let start = scalars.index(cursor, offsetBy: startDelta, limitedBy: scalars.endIndex) ?? scalars.endIndex
      let lenDelta = max(0, spec.scalarEnd - spec.scalarStart)
      let end = scalars.index(start, offsetBy: lenDelta, limitedBy: scalars.endIndex) ?? scalars.endIndex
      cursor = end
      cursorOffset = spec.scalarEnd

      var chunk = AttributedString(attributed[start..<end])
      if chunk.runs.contains(where: { $0[TextualNavigationTarget.self] != nil }) {
        pinned.insert(chunkIndex)
        for run in chunk.runs {
          guard let targetID = run[TextualNavigationTarget.self] else { continue }
          if claimedTargets.contains(targetID) {
            chunk[run.range][TextualNavigationTarget.self] = nil
          } else {
            claimedTargets.insert(targetID)
          }
        }
      }
      result.append(chunk)
    }

    // If a Find target covered strictly the dropped `\n` separator between two chunks, attach it
    // to the preceding (or following) chunk so reveal still mounts and scrolls to that boundary.
    if attributed.runs.contains(where: {
      if let targetID = $0[TextualNavigationTarget.self] {
        return !claimedTargets.contains(targetID)
      }
      return false
    }) {
      for run in attributed.runs {
        guard let targetID = run[TextualNavigationTarget.self],
          !claimedTargets.contains(targetID)
        else { continue }
        let targetOffset = scalars.distance(from: scalars.startIndex, to: run.range.lowerBound)
        let boundaryChunk =
          plan.chunks.lastIndex(where: { $0.scalarEnd <= targetOffset }) ?? 0
        if result.indices.contains(boundaryChunk) {
          var chunk = result[boundaryChunk]
          if let lastVisible = chunk.characters.indices.last(where: { chunk.characters[$0] != "\n" }) {
            let afterVisible = chunk.characters.index(after: lastVisible)
            chunk[lastVisible..<afterVisible][TextualNavigationTarget.self] = targetID
            result[boundaryChunk] = chunk
            pinned.insert(boundaryChunk)
            claimedTargets.insert(targetID)
          } else if result.indices.contains(boundaryChunk + 1) {
            var nextChunk = result[boundaryChunk + 1]
            if let firstVisible = nextChunk.characters.indices.first(where: { nextChunk.characters[$0] != "\n" }) {
              let afterVisible = nextChunk.characters.index(after: firstVisible)
              nextChunk[firstVisible..<afterVisible][TextualNavigationTarget.self] = targetID
              result[boundaryChunk + 1] = nextChunk
              pinned.insert(boundaryChunk + 1)
              claimedTargets.insert(targetID)
            }
          }
        }
      }
    }

    return (result, pinned)
  }
}

/// Renders a tall code block as viewport-virtualized ~24-line `TextFragment` chunks inside the
/// enclosing `Overflow` horizontal scroll container.
private struct ChunkedCodeFragment: View {
  @Environment(\.lineSpacing) private var lineSpacing
  @Environment(\.textEnvironment) private var textEnvironment
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
  #if TEXTUAL_ENABLE_TEXT_SELECTION
    @Environment(\.localTextSelectionModel) private var localSelectionModel
  #endif

  @State private var visibleRange: Range<Int>?
  @State private var measuredLineHeight: CGFloat?
  @State private var chunkHeights: [Int: CGFloat] = [:]
  @State private var sliceCache = SliceCache()
  @State private var assistiveRequired = Self.isAssistiveActive

  let attributed: AttributedString
  let plan: CodeChunkSlicer.Plan
  let blockID: Int
  let theme: StructuredText.HighlighterTheme
  let viewport: OverflowViewport
  let isReady: Bool
  let overflowReadinessTracking: Bool

  private static var isAssistiveActive: Bool {
    #if os(iOS)
      UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
        || UIAccessibility.isSpeakScreenEnabled || UIAccessibility.isAssistiveTouchRunning
    #else
      false
    #endif
  }

  private var retainAllChunks: Bool {
    #if TEXTUAL_ENABLE_TEXT_SELECTION
      voiceOverEnabled || assistiveRequired || (localSelectionModel?.selectedRange != nil)
    #else
      voiceOverEnabled || assistiveRequired
    #endif
  }

  private func heightForChunk(_ index: Int) -> CGFloat {
    if let measured = chunkHeights[index] { return measured }
    let lines = plan.chunks[index].lineCount
    let lineHeight = measuredLineHeight ?? 18.0
    return CGFloat(lines) * lineHeight + CGFloat(max(0, lines - 1)) * lineSpacing
  }

  private nonisolated static func visibleChunkRange(
    in frame: CGRect,
    heights: [CGFloat],
    lineSpacing: CGFloat,
    viewportHeight: CGFloat
  ) -> Range<Int> {
    let bandMin = -viewportHeight * 0.5
    let bandMax = viewportHeight * 1.5
    if frame.maxY < bandMin || frame.minY > bandMax {
      return 0..<0
    }
    var y = frame.minY
    var first: Int?
    var last = -1
    for index in heights.indices {
      let height = heights[index]
      let bottom = y + height
      if bottom >= bandMin && y <= bandMax {
        if first == nil { first = index }
        last = index
      } else if first != nil && y > bandMax {
        break
      }
      y = bottom + lineSpacing
    }
    guard let first, last >= first else { return 0..<0 }
    return first..<(last + 1)
  }

  var body: some View {
    let readiness = overflowReadinessTracking
      ? OverflowContentReadiness(ready: isReady)
      : OverflowContentReadiness()
    let hasFindTargets = attributed.runs.contains { $0[TextualNavigationTarget.self] != nil }
    let needsAnyChunk =
      retainAllChunks || hasFindTargets || !(visibleRange?.isEmpty ?? true)
    let sliced = needsAnyChunk ? sliceCache.slice(attributed, using: plan) : nil
    let pinned = sliced?.pinnedTargets ?? []
    let currentHeights = plan.chunks.indices.map { heightForChunk($0) }
    let currentLineSpacing = lineSpacing
    let coordinateSpaceName = viewport.coordinateSpaceName
    let viewportHeight = viewport.height

    ZStack(alignment: .topLeading) {
      // Zero-height width & line-height keeper: preserves the widest line's horizontal extent
      // (both max UTF-16 and max display-column candidate for CJK/tabs) and measures the exact
      // monospaced single-line height without allocating a tall backing store.
      ZStack(alignment: .topLeading) {
        ForEach(plan.widestLines.indices, id: \.self) { index in
          Text(verbatim: plan.widestLines[index])
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
              if index == 0, height > 0, abs((measuredLineHeight ?? 0) - height) >= 0.5 {
                measuredLineHeight = height
              }
            }
        }
      }
      .hidden()
      .accessibilityHidden(true)
      .frame(height: 0, alignment: .top)

      VStack(alignment: .leading, spacing: lineSpacing) {
        ForEach(plan.chunks.indices, id: \.self) { index in
          let isMounted =
            retainAllChunks || (visibleRange?.contains(index) ?? false) || pinned.contains(index)
          if isMounted, let chunk = sliced?.chunks[index] {
            TextFragment(
              chunk,
              codeChunk: CodeChunkAttribute(blockID: blockID, chunkIndex: index)
            )
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
              if height > 0, abs((chunkHeights[index] ?? 0) - height) >= 0.5 {
                chunkHeights[index] = height
              }
            }
          } else {
            Color.clear
              .frame(height: heightForChunk(index))
              .accessibilityHidden(true)
          }
        }
      }
    }
    .foregroundStyle(theme.foregroundColor)
    .environment(\.navigationRevealGeometryReady, isReady)
    .transformPreference(OverflowContentReadyKey.self) { $0.merge(readiness) }
    .onGeometryChange(for: Range<Int>.self) { geometry in
      Self.visibleChunkRange(
        in: geometry.frame(in: .named(coordinateSpaceName)),
        heights: currentHeights,
        lineSpacing: currentLineSpacing,
        viewportHeight: viewportHeight
      )
    } action: { range in
      visibleRange = range
    }
    .onChange(of: textEnvironment) { _, _ in
      chunkHeights.removeAll()
    }
    .onChange(of: plan) { _, _ in
      chunkHeights.removeAll()
    }
    #if os(iOS)
      .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in assistiveRequired = Self.isAssistiveActive }
      .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.switchControlStatusDidChangeNotification)) { _ in assistiveRequired = Self.isAssistiveActive }
      .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.speakScreenStatusDidChangeNotification)) { _ in assistiveRequired = Self.isAssistiveActive }
      .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.assistiveTouchStatusDidChangeNotification)) { _ in assistiveRequired = Self.isAssistiveActive }
    #endif
  }

  @MainActor final class SliceCache {
    private var lastAttributed: AttributedString?
    private var lastPlan: CodeChunkSlicer.Plan?
    private var lastResult: (chunks: [AttributedString], pinnedTargets: Set<Int>)?

    func slice(
      _ attributed: AttributedString,
      using plan: CodeChunkSlicer.Plan
    ) -> (chunks: [AttributedString], pinnedTargets: Set<Int>) {
      if let lastAttributed, let lastPlan, let lastResult,
        lastPlan == plan,
        lastAttributed == attributed,
        lastAttributed.unicodeScalars.elementsEqual(attributed.unicodeScalars)
      {
        return lastResult
      }
      let result = CodeChunkSlicer.slice(attributed, using: plan)
      lastAttributed = attributed
      lastPlan = plan
      lastResult = result
      return result
    }
  }
}
