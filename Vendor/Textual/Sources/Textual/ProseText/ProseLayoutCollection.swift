#if os(iOS)
  import CoreText
  import SwiftUI

  /// `TextLayoutCollection` backed directly by a `ProseLayout` and CoreText `CTLine`/`CTRun`
  /// objects (constructed and queried on the main thread). Requires zero `Mirror` reflection,
  /// supports O(1) identity equality, O(log B + log L) link hit-testing, and strictly logical
  /// line-wide grapheme-cluster slice ordering (never splitting a grapheme across styled `CTRun`
  /// boundaries) for LTR, RTL, mixed bidi, Indic, ligature, and emoji text.
  final class ProseLayoutCollection: TextLayoutCollection {
    let proseLayout: ProseLayout
    let layouts: [any TextLayout]

    init(proseLayout: ProseLayout) {
      self.proseLayout = proseLayout
      self.layouts = proseLayout.blocks.map { ProseTextLayout(block: $0) }
    }

    func isEqual(to other: any TextLayoutCollection) -> Bool {
      guard let other = other as? ProseLayoutCollection else { return false }
      return proseLayout === other.proseLayout
    }

    func needsPositionReconciliation(with other: any TextLayoutCollection) -> Bool {
      guard let other = other as? ProseLayoutCollection else { return true }
      return proseLayout !== other.proseLayout
    }

    func index(of layout: Text.Layout) -> Int? {
      nil
    }

    /// O(log B + log L) link hit-testing by binary-searching blocks and lines in Y, without
    /// materializing runs for unhit lines of long paragraphs.
    func url(for point: CGPoint) -> URL? {
      ProseLayoutEngine.url(at: point, in: proseLayout)
    }
  }

  final class ProseTextLayout: TextLayout {
    private let block: ProseBlockLayout
    private let offset: CGPoint

    var attributedString: NSAttributedString { block.attributedString }
    var origin: CGPoint { CGPoint(x: offset.x + block.frame.minX, y: offset.y + block.frame.minY) }
    var bounds: CGRect { CGRect(origin: .zero, size: block.frame.size) }
    private(set) lazy var lines: [any TextLine] = {
      let nsString = block.attributedString.string as NSString
      return block.lines.map { ProseTextLine(line: $0, nsString: nsString) }
    }()

    /// - Parameter offset: Where the prose is within the text the collection covers.
    init(block: ProseBlockLayout, offset: CGPoint = .zero) {
      self.block = block
      self.offset = offset
    }
  }

  final class ProseTextLine: TextLine {
    private let line: ProseLine
    private let nsString: NSString

    var origin: CGPoint { line.origin }
    var typographicBounds: CGRect { line.typographicBounds }
    private(set) lazy var runs: [any TextRun] = makeRuns()

    init(line: ProseLine, nsString: NSString) {
      self.line = line
      self.nsString = nsString
    }

    private struct RunInfo {
      let start: Int
      let end: Int
      let direction: LayoutDirection
      let url: URL?
      let bounds: CGRect
      let geometry: ProseLayoutEngine.CTRunGlyphGeometry?
    }

    /// Builds runs and slices across the entire `line.stringRange` in logical grapheme-cluster
    /// order, combining geometry across every intersecting `CTRun` so a composed character whose
    /// base and combining mark carry different styles (e.g. bold `e` + plain combining acute)
    /// stays a single indivisible slice.
    private func makeRuns() -> [any TextRun] {
      guard let ctRuns = CTLineGetGlyphRuns(line.ctLine) as? [CTRun], !ctRuns.isEmpty else {
        return [emptyRunFallback()]
      }

      let lineMinY = line.typographicBounds.minY
      let lineHeight = line.typographicBounds.height
      let totalLen = nsString.length
      let lineStart = max(0, min(line.stringRange.lowerBound, totalLen))
      let lineEnd = max(lineStart, min(line.stringRange.upperBound, totalLen))
      guard lineEnd > lineStart else {
        return [emptyRunFallback()]
      }

      var runInfos: [RunInfo] = []
      runInfos.reserveCapacity(ctRuns.count)
      for ctRun in ctRuns where CTRunGetGlyphCount(ctRun) > 0 {
        let cfRange = CTRunGetStringRange(ctRun)
        guard cfRange.length > 0 else { continue }
        let rStart = max(0, min(cfRange.location, totalLen))
        let rEnd = max(rStart, min(cfRange.location + cfRange.length, totalLen))
        guard rEnd > rStart else { continue }

        var firstPos = CGPoint.zero
        CTRunGetPositions(ctRun, CFRange(location: 0, length: 1), &firstPos)
        let width = CGFloat(CTRunGetTypographicBounds(ctRun, CFRange(location: 0, length: 0), nil, nil, nil))
        let runBounds = CGRect(
          x: line.origin.x + firstPos.x,
          y: lineMinY,
          width: max(0, width),
          height: lineHeight
        )
        let status = CTRunGetStatus(ctRun)
        let direction: LayoutDirection = status.contains(.rightToLeft) ? .rightToLeft : .leftToRight
        let url = ProseLayoutEngine.extractURL(from: ctRun)
        let geometry = ProseLayoutEngine.CTRunGlyphGeometry(ctRun: ctRun, lineOriginX: line.origin.x)
        runInfos.append(RunInfo(start: rStart, end: rEnd, direction: direction, url: url, bounds: runBounds, geometry: geometry))
      }
      guard !runInfos.isEmpty else {
        return [emptyRunFallback()]
      }
      runInfos.sort { $0.start < $1.start }

      // Walk the line in logical composed-grapheme-cluster order, combining visual geometry
      // from every CTRun overlapping each grapheme, and group adjacent clusters sharing
      // (direction, url) into logical runs.
      var logicalRuns: [ProseLogicalRun] = []
      var currentDirection: LayoutDirection?
      var currentURL: URL?
      var currentSlices: [any TextRunSlice] = []
      var currentBounds = CGRect.null

      func flushCurrentRun() {
        guard let dir = currentDirection, !currentSlices.isEmpty else { return }
        logicalRuns.append(
          ProseLogicalRun(
            layoutDirection: dir,
            url: currentURL,
            typographicBounds: currentBounds.isNull ? line.typographicBounds : currentBounds,
            slices: currentSlices
          )
        )
        currentDirection = nil
        currentURL = nil
        currentSlices = []
        currentBounds = .null
      }

      var cursor = lineStart
      var firstCandidateRun = 0
      while cursor < lineEnd {
        let composed = nsString.rangeOfComposedCharacterSequence(at: cursor)
        let clusterStart = cursor
        let clusterEnd = min(lineEnd, max(cursor + 1, NSMaxRange(composed)))

        while firstCandidateRun < runInfos.count, runInfos[firstCandidateRun].end <= clusterStart {
          firstCandidateRun += 1
        }

        var minX = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var primaryRun: RunInfo?

        var rIdx = firstCandidateRun
        while rIdx < runInfos.count {
          let info = runInfos[rIdx]
          if info.start >= clusterEnd { break }
          if info.end > clusterStart {
            if primaryRun == nil { primaryRun = info }
            if let span = info.geometry?.span(for: clusterStart..<clusterEnd) {
              minX = min(minX, span.minX)
              maxX = max(maxX, span.maxX)
            }
          }
          rIdx += 1
        }

        let direction = primaryRun?.direction ?? .leftToRight
        let url = primaryRun?.url
        let sliceRect: CGRect
        if minX <= maxX {
          sliceRect = CGRect(x: minX, y: lineMinY, width: max(0, maxX - minX), height: lineHeight)
        } else if let primaryRun {
          let fallbackX = direction == .rightToLeft ? primaryRun.bounds.minX : primaryRun.bounds.maxX
          sliceRect = CGRect(x: fallbackX, y: lineMinY, width: 0, height: lineHeight)
        } else {
          sliceRect = CGRect(x: line.typographicBounds.maxX, y: lineMinY, width: 0, height: lineHeight)
        }

        let slice = ProseTextRunSlice(
          typographicBounds: sliceRect,
          characterRange: clusterStart..<clusterEnd
        )

        if let curDir = currentDirection, curDir == direction, currentURL == url {
          currentSlices.append(slice)
          currentBounds = currentBounds.isNull ? sliceRect : currentBounds.union(sliceRect)
        } else {
          flushCurrentRun()
          currentDirection = direction
          currentURL = url
          currentSlices = [slice]
          currentBounds = sliceRect
        }

        cursor = clusterEnd
      }
      flushCurrentRun()

      return logicalRuns.isEmpty ? [emptyRunFallback()] : logicalRuns
    }

    private func emptyRunFallback() -> any TextRun {
      EmptyRun(
        typographicBounds: line.typographicBounds,
        slice: .init(
          typographicBounds: line.typographicBounds,
          characterRange: line.stringRange
        )
      )
    }
  }

  final class ProseLogicalRun: TextRun {
    let layoutDirection: LayoutDirection
    let url: URL?
    let typographicBounds: CGRect
    let slices: [any TextRunSlice]

    init(
      layoutDirection: LayoutDirection,
      url: URL?,
      typographicBounds: CGRect,
      slices: [any TextRunSlice]
    ) {
      self.layoutDirection = layoutDirection
      self.url = url
      self.typographicBounds = typographicBounds
      self.slices = slices
    }
  }

  struct ProseTextRunSlice: TextRunSlice {
    let typographicBounds: CGRect
    let characterRange: Range<Int>
  }
#endif
