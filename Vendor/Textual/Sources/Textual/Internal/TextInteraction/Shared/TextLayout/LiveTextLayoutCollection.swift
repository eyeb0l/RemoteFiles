#if TEXTUAL_ENABLE_TEXT_SELECTION
  import SwiftUI

  final class LiveTextLayoutCollection: TextLayoutCollection {
    let layouts: [any TextLayout]

    private let base: Text.LayoutKey.Value

    init(base: Text.LayoutKey.Value, geometry: GeometryProxy) {
      self.base = base
      // Resolve origins while this overlay's geometry is current. Retaining a proxy
      // and resolving lazily at a later tap can preserve an earlier layout's hit map.
      self.layouts = base
        .filter(\.layout.isTextFragment)
        .map { LiveTextLayout(anchoredLayout: $0, geometry: geometry) }
    }

    func isEqual(to other: any TextLayoutCollection) -> Bool {
      guard let other = other as? LiveTextLayoutCollection,
            base == other.base, layouts.count == other.layouts.count else { return false }
      // Anchor identities can stay equal while the resolved paragraph positions move.
      return zip(layouts, other.layouts).allSatisfy { lhs, rhs in
        lhs.origin == rhs.origin && lhs.bounds == rhs.bounds
      }
    }

    func needsPositionReconciliation(with other: any TextLayoutCollection) -> Bool {
      // Same layouts with different origins do not need position reconciliation
      base.map(\.layout) != (other as? LiveTextLayoutCollection)?.base.map(\.layout)
    }

    func index(of layout: Text.Layout) -> Int? {
      layouts.firstIndex { textLayout in
        (textLayout as? LiveTextLayout)?.base == layout
      }
    }

  }

  final class LiveTextLayout: TextLayout {
    private var hasSyntheticTrailingNewline: Bool {
      guard base.count >= 2 else { return false }
      let last = base.index(before: base.endIndex)
      let prev = base.index(before: last)
      guard base[last].isEmpty, base[prev].isEmpty else { return false }
      let full = joinedAttributedString.joined
      return full.length >= 2 && full.string.utf8.last == 0x0A
    }

    var attributedString: NSAttributedString {
      let full = joinedAttributedString.joined
      if hasSyntheticTrailingNewline {
        return full.attributedSubstring(from: NSRange(location: 0, length: full.length - 1))
      }
      return full
    }

    let origin: CGPoint

    private(set) lazy var bounds: CGRect = makeBounds()
    private(set) lazy var lines: [any TextLine] = makeLines()
    var codeChunk: CodeChunkAttribute? { base.codeChunk }

    let base: Text.Layout

    private lazy var contents = base.materializeContents()
    private lazy var joinedAttributedString = contents.attributedStrings.joined()

    convenience init(
      anchoredLayout: Text.LayoutKey.AnchoredLayout,
      geometry: GeometryProxy
    ) {
      self.init(
        base: anchoredLayout.layout,
        origin: geometry[anchoredLayout.origin]
      )
    }

    init(base: Text.Layout, origin: CGPoint) {
      self.base = base
      self.origin = origin
    }

    private func makeBounds() -> CGRect {
      base.map(\.typographicBounds.rect)
        .reduce(CGRect.null, CGRectUnion)
    }

    private func makeLines() -> [any TextLine] {
      let trimLastEmpty = hasSyntheticTrailingNewline
      let maxOffset = attributedString.length
      guard contents.attributedStrings.count > 1 else {
        let count = base.count
        return base.enumerated().map { index, line in
          let isTrimmedLast = trimLastEmpty && index == count - 1
          return LiveTextLine(base: line, offset: isTrimmedLast ? maxOffset : 0, emptyLength: isTrimmedLast ? 0 : 1)
        }
      }

      // Get the offset mappings on the layout strings to maintain object identity
      let (_, characterOffsets) = contents.layoutAttributedStrings.joined()
      let pairs = Array(zip(base, contents.lineFragments))

      return pairs.enumerated().compactMap { index, pair in
        let (line, lineFragment) = pair
        guard let offset = characterOffsets[.init(lineFragment.attributedString)] else {
          return nil
        }
        let isTrimmedLast = trimLastEmpty && index == pairs.count - 1
        return LiveTextLine(
          base: line,
          offset: min(offset, maxOffset),
          emptyLength: isTrimmedLast ? 0 : 1
        )
      }
    }
  }

  final class LiveTextLine: TextLine {
    var origin: CGPoint {
      base.origin
    }

    var typographicBounds: CGRect {
      base.typographicBounds.rect
    }

    private(set) lazy var runs: [any TextRun] = makeRuns()

    let base: Text.Layout.Line
    let offset: Int
    let emptyLength: Int

    init(base: Text.Layout.Line, offset: Int = 0, emptyLength: Int = 1) {
      self.base = base
      self.offset = offset
      self.emptyLength = emptyLength
    }

    private func makeRuns() -> [any TextRun] {
      if base.isEmpty {
        // Return a newline run for empty lines (zero-length for a trimmed synthetic trailing line)
        return [
          EmptyRun(
            typographicBounds: base.typographicBounds.rect,
            slice: .init(
              typographicBounds: base.typographicBounds.rect,
              characterRange: offset..<(offset + emptyLength)
            )
          )
        ]
      } else {
        return base.map { run in
          LiveTextRun(base: run, offset: offset)
        }
      }
    }
  }

  final class LiveTextRun: TextRun {
    var layoutDirection: LayoutDirection {
      base.layoutDirection
    }

    var typographicBounds: CGRect {
      base.typographicBounds.rect
    }

    var url: URL? {
      base.url
    }

    private(set) lazy var slices: [any TextRunSlice] = makeRunSlices()

    let base: Text.Layout.Run
    let offset: Int

    init(base: Text.Layout.Run, offset: Int) {
      self.base = base
      self.offset = offset
    }

    private func makeRunSlices() -> [any TextRunSlice] {
      zip(base, base.characterRanges).map { slice, characterRange in
        LiveTextRunSlice(
          base: slice,
          characterRange: characterRange.offset(by: offset)
        )
      }
    }
  }

  struct EmptyRun: TextRun {
    let layoutDirection: LayoutDirection = .localeBased()
    let typographicBounds: CGRect
    let url: URL? = nil
    let slice: EmptyRunSlice

    var slices: [any TextRunSlice] {
      [slice]
    }
  }

  final class LiveTextRunSlice: TextRunSlice {
    var typographicBounds: CGRect {
      base.typographicBounds.rect
    }

    let characterRange: Range<Int>
    let base: Text.Layout.RunSlice

    init(base: Text.Layout.RunSlice, characterRange: Range<Int>) {
      self.base = base
      self.characterRange = characterRange
    }
  }

  struct EmptyRunSlice: TextRunSlice {
    let typographicBounds: CGRect
    let characterRange: Range<Int>
  }
#endif
