#if os(iOS)
  import SwiftUI

  // MARK: - Overview
  //
  // `MixedContent` lays out a document that is prose apart from some blocks the prose renderer can't
  // draw, such as code blocks and tables. Each run of prose between them is one `ProseText`, and the
  // blocks themselves are ordinary SwiftUI blocks.
  //
  // The document keeps one selection. Every segment publishes its laid-out text through
  // `MixedTextKey`, in document order, and one overlay answers from all of it through
  // `MixedTextLayoutCollection`. Code blocks and tables that scroll sideways publish nothing and keep
  // a selection of their own, as they do in `BlockContent`.

  extension StructuredText {
    struct MixedContent: View {
      let document: AttributedString
      let style: ProseStyle

      enum Segment {
        case prose(AttributedString)
        case block(PresentationIntent.IntentType?, AttributedSubstring)
      }

      static func segments(of document: AttributedString) -> [Segment] {
        var segments: [Segment] = []
        var prose: Range<AttributedString.Index>?
        func endProse() {
          if let prose { segments.append(.prose(AttributedString(document[prose]))) }
          prose = nil
        }
        for run in document.blockRuns() {
          if ProseEligibility.canRender(document[run.range]) {
            prose = (prose ?? run.range).lowerBound..<run.range.upperBound
          } else {
            endProse()
            segments.append(.block(run.intent, document[run.range]))
          }
        }
        endProse()
        return segments
      }

      var body: some View {
        let segments = Self.segments(of: document)
        BlockVStack(isRoot: true) {
          ForEach(segments.indices, id: \.self) { index in
            switch segments[index] {
            case .prose(let text):
              ProseText(text, style: style, isSegment: true)
            case .block(let intent, let content):
              Block(intent: intent, content: content)
                .backgroundPreferenceValue(Text.LayoutKey.self) { layouts in
                  Color.clear.preference(key: MixedTextKey.self, value: layouts.map(MixedText.text))
                }
            }
          }
        }
      }
    }
  }

  /// A run of prose inside `MixedContent`, which lays itself out for whichever width it is given.
  @MainActor
  final class ProseSegment {
    private let document: AttributedString
    private let style: StructuredText.ProseStyle
    private let traits: ProseTraits
    private let resolver: ProseLayoutResolver
    private var layout: ProseLayout?

    init(document: AttributedString, style: StructuredText.ProseStyle, traits: ProseTraits, resolver: ProseLayoutResolver) {
      self.document = document
      self.style = style
      self.traits = traits
      self.resolver = resolver
    }

    /// The layout the segment's view draws at this width.
    func layout(width: CGFloat) -> ProseLayout? {
      guard let width = ProseLayoutEngine.normalizedWidth(width, displayScale: traits.displayScale) else { return nil }
      // Asked for on every frame of a scroll, when the resolver would compare the whole text.
      if let layout, layout.width == width { return layout }
      layout = resolver.layout(document: document, normalizedWidth: width, style: style, traits: traits)
      return layout
    }
  }

  /// The text of one segment of `MixedContent`, and where it is.
  enum MixedText {
    case prose(ProseSegment, bounds: Anchor<CGRect>)
    case text(Text.LayoutKey.AnchoredLayout)
  }

  struct MixedTextKey: PreferenceKey {
    static var defaultValue: [MixedText] { [] }

    static func reduce(value: inout [MixedText], nextValue: () -> [MixedText]) {
      value += nextValue()
    }
  }

  /// One text collection over prose laid out with CoreText and SwiftUI's own `Text` layouts.
  final class MixedTextLayoutCollection: TextLayoutCollection {
    private enum Part {
      case prose(ProseLayout, origin: CGPoint)
      case text(LiveTextLayout)

      var origin: CGPoint {
        switch self {
        case .prose(_, let origin): origin
        case .text(let layout): layout.origin
        }
      }

      func hasSameText(as other: Part) -> Bool {
        switch (self, other) {
        case (.prose(let lhs, _), .prose(let rhs, _)): lhs === rhs
        case (.text(let lhs), .text(let rhs)): lhs.base == rhs.base
        default: false
        }
      }
    }

    private let parts: [Part]
    private(set) lazy var layouts: [any TextLayout] = parts.flatMap { part -> [any TextLayout] in
      switch part {
      case .prose(let layout, let origin): layout.blocks.map { ProseTextLayout(block: $0, offset: origin) }
      case .text(let layout): [layout]
      }
    }

    @MainActor
    init(_ texts: [MixedText], geometry: GeometryProxy) {
      parts = texts.compactMap { text in
        switch text {
        case .prose(let segment, let bounds):
          let bounds = geometry[bounds]
          return segment.layout(width: bounds.width).map { .prose($0, origin: LiveTextLayout.snapped(bounds.origin)) }
        case .text(let anchored):
          return anchored.layout.isTextFragment ? .text(LiveTextLayout(anchoredLayout: anchored, geometry: geometry)) : nil
        }
      }
    }

    func isEqual(to other: any TextLayoutCollection) -> Bool {
      guard let other = other as? MixedTextLayoutCollection, hasSameText(as: other) else { return false }
      return zip(parts, other.parts).allSatisfy { $0.origin == $1.origin }
    }

    func needsPositionReconciliation(with other: any TextLayoutCollection) -> Bool {
      guard let other = other as? MixedTextLayoutCollection else { return true }
      return !hasSameText(as: other)
    }

    private func hasSameText(as other: MixedTextLayoutCollection) -> Bool {
      parts.count == other.parts.count && zip(parts, other.parts).allSatisfy { $0.hasSameText(as: $1) }
    }

    func index(of layout: Text.Layout) -> Int? {
      layouts.firstIndex { ($0 as? LiveTextLayout)?.base == layout }
    }
  }
#endif
