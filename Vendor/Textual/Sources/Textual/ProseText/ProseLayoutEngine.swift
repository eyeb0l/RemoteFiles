#if os(iOS)
  import CoreText
  import Foundation
  import SwiftUI
  import UIKit

  /// Resolved environment traits that affect CoreText prose metrics and colors.
  /// Built explicitly from SwiftUI's `EnvironmentValues` so `.environment(\.dynamicTypeSize, ...)`
  /// overrides in tests and previews take effect identically to SwiftUI `Text`.
  struct ProseTraits: Hashable, Sendable {
    let dynamicTypeSize: DynamicTypeSize
    let legibilityWeight: LegibilityWeight?
    let colorScheme: ColorScheme
    let colorSchemeContrast: ColorSchemeContrast
    let layoutDirection: LayoutDirection
    let displayScale: CGFloat

    init(
      dynamicTypeSize: DynamicTypeSize = .large,
      legibilityWeight: LegibilityWeight? = nil,
      colorScheme: ColorScheme = .light,
      colorSchemeContrast: ColorSchemeContrast = .standard,
      layoutDirection: LayoutDirection = .leftToRight,
      displayScale: CGFloat = 3
    ) {
      self.dynamicTypeSize = dynamicTypeSize
      self.legibilityWeight = legibilityWeight
      self.colorScheme = colorScheme
      self.colorSchemeContrast = colorSchemeContrast
      self.layoutDirection = layoutDirection
      self.displayScale = displayScale
    }

    struct MetricsKey: Hashable, Sendable {
      let dynamicTypeSize: DynamicTypeSize
      let legibilityWeight: LegibilityWeight?
      let layoutDirection: LayoutDirection
    }

    var metricsKey: MetricsKey {
      MetricsKey(
        dynamicTypeSize: dynamicTypeSize,
        legibilityWeight: legibilityWeight,
        layoutDirection: layoutDirection
      )
    }

    var uiContentSizeCategory: UIContentSizeCategory {
      switch dynamicTypeSize {
      case .xSmall: .extraSmall
      case .small: .small
      case .medium: .medium
      case .large: .large
      case .xLarge: .extraLarge
      case .xxLarge: .extraExtraLarge
      case .xxxLarge: .extraExtraExtraLarge
      case .accessibility1: .accessibilityMedium
      case .accessibility2: .accessibilityLarge
      case .accessibility3: .accessibilityExtraLarge
      case .accessibility4: .accessibilityExtraExtraLarge
      case .accessibility5: .accessibilityExtraExtraExtraLarge
      @unknown default: .large
      }
    }

    var uiTraitCollection: UITraitCollection {
      UITraitCollection(mutations: { traits in
        traits.preferredContentSizeCategory = uiContentSizeCategory
        traits.legibilityWeight = legibilityWeight == .bold ? .bold : .regular
        traits.userInterfaceStyle = colorScheme == .dark ? .dark : .light
        traits.accessibilityContrast = colorSchemeContrast == .increased ? .high : .normal
        traits.layoutDirection = layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        traits.displayScale = displayScale
      })
    }

    var isDark: Bool { colorScheme == .dark }
  }

  /// Fast eligibility check for whether a prepared `AttributedString` can render through the
  /// native CoreText prose path without falling back to SwiftUI `BlockContent`.
  enum ProseEligibility {
    static func canRender(_ document: AttributedString) -> Bool {
      guard !document.characters.isEmpty else { return false }
      for run in document.runs {
        if run.imageURL != nil || run.textual.emojiURL != nil || run.textual.attachment != nil {
          return false
        }
        if let components = run.presentationIntent?.components {
          for component in components {
            switch component.kind {
            case .paragraph, .header, .orderedList, .unorderedList, .listItem, .blockQuote, .thematicBreak:
              break
            case .codeBlock, .table, .tableHeaderRow, .tableRow, .tableCell:
              return false
            @unknown default:
              return false
            }
          }
        }
      }
      return true
    }
  }

  /// Single source of truth for SwiftUI-identical `BlockSpacingKey` preference calculation across
  /// leaf blocks, containers (lists, blockquotes), and fragment edges.
  enum ProseBlockSpacing {
    static func leafSpacing(
      for kind: PresentationIntent.Kind?,
      style: StructuredText.ProseStyle,
      bodySize: CGFloat
    ) -> StructuredText.BlockSpacing {
      switch kind {
      case .header(let level):
        let clamped = min(max(level, 1), 6)
        let topScale = clamped == 1 ? style.headingTopSpacingLevel1 : style.headingTopSpacingOther
        // Matches ReaderHeadingStyle: `.textual.blockSpacing(.fontScaled(...))` wraps
        // `.textual.fontScale(...)`, so spacing scales with the outer body font size.
        return StructuredText.BlockSpacing(
          top: topScale * bodySize,
          bottom: style.headingBottomSpacing * bodySize
        )
      case .thematicBreak:
        return StructuredText.BlockSpacing(
          top: style.thematicBreakTopSpacing * bodySize,
          bottom: style.thematicBreakBottomSpacing * bodySize
        )
      default:
        return StructuredText.BlockSpacing(top: style.paragraphTopSpacing * bodySize)
      }
    }

    /// Mirrors SwiftUI `BlockSpacingKey.reduce` (`union` across every descendant leaf block in a
    /// block subtree, before any enclosing list-item spacing override is applied).
    static func preferenceUnion(
      for slice: AttributedSubstring,
      style: StructuredText.ProseStyle,
      bodySize: CGFloat
    ) -> StructuredText.BlockSpacing {
      var result = StructuredText.BlockSpacing()
      var lastLeafID: Int?
      var sawLeaf = false
      for run in slice.runs {
        let leaf = run.presentationIntent?.components.first
        let leafID = leaf?.identity
        if !sawLeaf || leafID != lastLeafID {
          result = result.union(leafSpacing(for: leaf?.kind, style: style, bodySize: bodySize))
          sawLeaf = true
          lastLeafID = leafID
        }
      }
      return result
    }

    /// Computes a prose fragment's outer `BlockSpacing` identically to root `BlockVStack`.
    static func edgeSpacing(
      for document: AttributedString,
      style: StructuredText.ProseStyle,
      bodySize: CGFloat,
      fragment: StructuredText.Fragment
    ) -> StructuredText.BlockSpacing {
      let full = document[document.startIndex..<document.endIndex]
      let topRuns = full.blockRuns(parent: nil)
      let listItemTop = style.listItemTopSpacing * bodySize

      let firstSpacing = topRuns.first.map {
        preferenceUnion(for: full[$0.range], style: style, bodySize: bodySize)
      } ?? StructuredText.BlockSpacing()
      let lastSpacing = topRuns.last.map {
        preferenceUnion(for: full[$0.range], style: style, bodySize: bodySize)
      } ?? StructuredText.BlockSpacing()

      let top: CGFloat? = fragment.continuesListBefore ? listItemTop : firstSpacing.top
      let bottom: CGFloat? = fragment.continuesListAfter ? 0 : lastSpacing.bottom
      return StructuredText.BlockSpacing(top: top, bottom: bottom)
    }
  }

  /// One laid-out CoreText line inside a leaf block. Created and consumed exclusively on the main
  /// actor by `ProseLayoutEngine` / `ProsePieceView` to honor CoreText's single-executor contract.
  final class ProseLine {
    let ctLine: CTLine
    /// Baseline origin in block-local coordinates (UIKit +y down).
    let origin: CGPoint
    /// Visual bounding box of this line in block-local coordinates (UIKit +y down).
    let typographicBounds: CGRect
    /// UTF-16 character range inside the owning block's `attributedString`.
    let stringRange: Range<Int>
    let ascent: CGFloat
    let descent: CGFloat
    let leading: CGFloat

    init(
      ctLine: CTLine,
      origin: CGPoint,
      typographicBounds: CGRect,
      stringRange: Range<Int>,
      ascent: CGFloat,
      descent: CGFloat,
      leading: CGFloat
    ) {
      self.ctLine = ctLine
      self.origin = origin
      self.typographicBounds = typographicBounds
      self.stringRange = stringRange
      self.ascent = ascent
      self.descent = descent
      self.leading = leading
    }
  }

  /// A highlight background rect inside a block (e.g. Find match).
  struct ProseHighlightRect: Sendable {
    let rect: CGRect
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat
    let alpha: CGFloat

    var uiColor: UIColor {
      UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }
  }

  /// A strikethrough line segment inside a block (drawn over glyphs because `CTLineDraw`
  /// ignores `NSAttributedString.Key.strikethroughStyle`).
  struct ProseStrikeSegment: Sendable {
    let rect: CGRect
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat
    let alpha: CGFloat

    var uiColor: UIColor {
      UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }
  }

  struct ProseNavigationTarget: Sendable {
    let id: UUID
    /// Rect in piece coordinates.
    let rect: CGRect
  }

  /// One merged logical link span inside a block (consecutive runs sharing a URL are coalesced).
  struct ProseLinkSpan: Sendable {
    let url: URL
    let text: String
    /// UTF-16 range inside the owning block's `attributedString`.
    let range: NSRange
  }

  /// One laid-out leaf block (paragraph or heading) in piece coordinates.
  final class ProseBlockLayout {
    /// Block bounding box in piece coordinates.
    let frame: CGRect
    /// Semantic attributed string preserving `NSPresentationIntent`, `NSInlinePresentationIntent`,
    /// and `.link` so `Formatter` produces exact plain text and HTML copy.
    let attributedString: NSAttributedString
    let lines: [ProseLine]
    let headingLevel: Int?
    let isQuoted: Bool
    /// Highlight rects in piece coordinates (drawn behind text).
    let highlightRects: [ProseHighlightRect]
    /// Strikethrough segments in piece coordinates (drawn over text).
    let strikeSegments: [ProseStrikeSegment]
    let navigationTargets: [ProseNavigationTarget]
    let linkSpans: [ProseLinkSpan]

    init(
      frame: CGRect,
      attributedString: NSAttributedString,
      lines: [ProseLine],
      headingLevel: Int?,
      isQuoted: Bool,
      highlightRects: [ProseHighlightRect],
      strikeSegments: [ProseStrikeSegment] = [],
      navigationTargets: [ProseNavigationTarget],
      linkSpans: [ProseLinkSpan]
    ) {
      self.frame = frame
      self.attributedString = attributedString
      self.lines = lines
      self.headingLevel = headingLevel
      self.isQuoted = isQuoted
      self.highlightRects = highlightRects
      self.strikeSegments = strikeSegments
      self.navigationTargets = navigationTargets
      self.linkSpans = linkSpans
    }
  }

  enum ProseDecoration {
    case blockQuoteBar(CGRect)
    case bulletMarker(center: CGPoint, radius: CGFloat, isQuoted: Bool)
    case orderedMarker(ordinal: Int, ctLine: CTLine, origin: CGPoint, bounds: CGRect, isQuoted: Bool)
    case thematicBreak(CGRect)

    var boundingRect: CGRect {
      switch self {
      case .blockQuoteBar(let rect): rect
      case .bulletMarker(let center, let radius, _):
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
      case .orderedMarker(_, _, _, let bounds, _): bounds
      case .thematicBreak(let rect): rect
      }
    }
  }

  /// Immutable laid-out prose piece (created and consumed exclusively on the main actor).
  final class ProseLayout {
    let size: CGSize
    let width: CGFloat
    let edgeSpacing: StructuredText.BlockSpacing
    let blocks: [ProseBlockLayout]
    let decorations: [ProseDecoration]
    let navigationTargets: [UUID: CGRect]
    let hasHighlightsOrTargets: Bool
    /// Estimated heap footprint in bytes for LRU cache budgeting.
    let estimatedBytes: Int

    init(
      size: CGSize,
      width: CGFloat,
      edgeSpacing: StructuredText.BlockSpacing,
      blocks: [ProseBlockLayout],
      decorations: [ProseDecoration],
      navigationTargets: [UUID: CGRect],
      hasHighlightsOrTargets: Bool,
      estimatedBytes: Int
    ) {
      self.size = size
      self.width = width
      self.edgeSpacing = edgeSpacing
      self.blocks = blocks
      self.decorations = decorations
      self.navigationTargets = navigationTargets
      self.hasHighlightsOrTargets = hasHighlightsOrTargets
      self.estimatedBytes = estimatedBytes
    }
  }

  // MARK: - Main-Actor CoreText Layout Engine

  @MainActor
  enum ProseLayoutEngine {
    static let maxLayoutWidth: CGFloat = 100_000

    static func normalizedWidth(_ width: CGFloat, displayScale: CGFloat) -> CGFloat? {
      guard width.isFinite, width > 0, width <= maxLayoutWidth else { return nil }
      let scale = max(1, displayScale.isFinite ? displayScale : 1)
      return max(1, (width * scale).rounded() / scale)
    }

    private struct FontCacheKey: Hashable {
      let style: StructuredText.ProseStyle
      let metrics: ProseTraits.MetricsKey
    }

    private static var fontCache: [FontCacheKey: ResolvedFonts] = [:]

    static func resolvedFonts(for style: StructuredText.ProseStyle, traits: ProseTraits) -> ResolvedFonts {
      let key = FontCacheKey(style: style, metrics: traits.metricsKey)
      if let existing = fontCache[key] {
        return existing
      }
      if fontCache.count >= 32 {
        fontCache.removeAll(keepingCapacity: true)
      }
      let created = ResolvedFonts(style: style, traits: traits)
      fontCache[key] = created
      return created
    }

    static func clearCaches() {
      fontCache.removeAll(keepingCapacity: false)
      blockLinesCache.clear()
    }

    struct ResolvedFonts {
      let bodySize: CGFloat
      let bodyRegular: UIFont
      let bodyBold: UIFont
      let bodyItalic: UIFont
      let bodyBoldItalic: UIFont
      let bodyCode: UIFont
      let bodyCodeBold: UIFont
      let bodyCodeItalic: UIFont
      let bodyCodeBoldItalic: UIFont
      let bodyOrderedMarker: UIFont
      let headingFonts: [HeadingFontSet]
      let defaultLineHeight: CGFloat

      struct HeadingFontSet {
        let size: CGFloat
        let base: UIFont
        let bold: UIFont
        let italic: UIFont
        let boldItalic: UIFont
        let code: UIFont
        let codeBold: UIFont
        let codeItalic: UIFont
        let codeBoldItalic: UIFont
      }

      init(style: StructuredText.ProseStyle, traits: ProseTraits) {
        let uiTraits = traits.uiTraitCollection
        let isBoldText = traits.legibilityWeight == .bold
        let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: uiTraits)
        let size = body.pointSize
        self.bodySize = size
        self.bodyRegular = body
        let strongWeight: UIFont.Weight = isBoldText ? .bold : .semibold
        self.bodyBold = Self.systemFont(size: size, weight: strongWeight, italic: false)
        self.bodyItalic = Self.systemFont(size: size, weight: isBoldText ? .semibold : .regular, italic: true)
        self.bodyBoldItalic = Self.systemFont(size: size, weight: strongWeight, italic: true)

        let codeSize = size * style.inlineCodeFontScale
        let codeBaseWeight: UIFont.Weight = isBoldText ? .semibold : .regular
        self.bodyCode = Self.monospacedFont(size: codeSize, weight: codeBaseWeight, italic: false)
        self.bodyCodeBold = Self.monospacedFont(size: codeSize, weight: strongWeight, italic: false)
        self.bodyCodeItalic = Self.monospacedFont(size: codeSize, weight: codeBaseWeight, italic: true)
        self.bodyCodeBoldItalic = Self.monospacedFont(size: codeSize, weight: strongWeight, italic: true)

        self.bodyOrderedMarker = UIFont.monospacedDigitSystemFont(
          ofSize: size,
          weight: isBoldText ? .semibold : .regular
        )
        self.defaultLineHeight = body.lineHeight

        var headings: [HeadingFontSet] = []
        headings.reserveCapacity(6)
        for level in 1...6 {
          let scaleIndex = min(level - 1, max(0, style.headingFontScales.count - 1))
          let scale = style.headingFontScales.isEmpty ? 1.0 : style.headingFontScales[scaleIndex]
          let hSize = size * scale
          let baseWeight: UIFont.Weight
          if level <= style.headingBoldMaxLevel {
            baseWeight = isBoldText ? .heavy : .bold
          } else {
            baseWeight = isBoldText ? .bold : .semibold
          }
          let hStrongWeight: UIFont.Weight = isBoldText ? .heavy : .bold
          let base = Self.systemFont(size: hSize, weight: baseWeight, italic: false)
          let bold = Self.systemFont(size: hSize, weight: hStrongWeight, italic: false)
          let italic = Self.systemFont(size: hSize, weight: baseWeight, italic: true)
          let boldItalic = Self.systemFont(size: hSize, weight: hStrongWeight, italic: true)

          let hCodeSize = hSize * style.inlineCodeFontScale
          let code = Self.monospacedFont(size: hCodeSize, weight: baseWeight, italic: false)
          let codeBold = Self.monospacedFont(size: hCodeSize, weight: hStrongWeight, italic: false)
          let codeItalic = Self.monospacedFont(size: hCodeSize, weight: baseWeight, italic: true)
          let codeBoldItalic = Self.monospacedFont(size: hCodeSize, weight: hStrongWeight, italic: true)

          headings.append(
            HeadingFontSet(
              size: hSize,
              base: base,
              bold: bold,
              italic: italic,
              boldItalic: boldItalic,
              code: code,
              codeBold: codeBold,
              codeItalic: codeItalic,
              codeBoldItalic: codeBoldItalic
            )
          )
        }
        self.headingFonts = headings
      }

      private static func systemFont(size: CGFloat, weight: UIFont.Weight, italic: Bool) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        guard italic else { return base }
        if let desc = base.fontDescriptor.withSymbolicTraits(
          base.fontDescriptor.symbolicTraits.union(.traitItalic)
        ) {
          return UIFont(descriptor: desc, size: size)
        }
        return base
      }

      private static func monospacedFont(size: CGFloat, weight: UIFont.Weight, italic: Bool) -> UIFont {
        let base = UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        guard italic else { return base }
        if let desc = base.fontDescriptor.withSymbolicTraits(
          base.fontDescriptor.symbolicTraits.union(.traitItalic)
        ) {
          return UIFont(descriptor: desc, size: size)
        }
        // Fallback synthetic oblique matrix if system monospaced face lacks a true italic variant.
        let oblique = base.fontDescriptor.withMatrix(CGAffineTransform(a: 1, b: 0, c: 0.18, d: 1, tx: 0, ty: 0))
        return UIFont(descriptor: oblique, size: size)
      }

      func font(
        headingLevel: Int?,
        isCode: Bool,
        isStrong: Bool,
        isEmphasis: Bool
      ) -> UIFont {
        if let level = headingLevel {
          let set = headingFonts[min(max(level, 1), 6) - 1]
          if isCode {
            if isStrong && isEmphasis { return set.codeBoldItalic }
            if isStrong { return set.codeBold }
            if isEmphasis { return set.codeItalic }
            return set.code
          }
          if isStrong && isEmphasis { return set.boldItalic }
          if isStrong { return set.bold }
          if isEmphasis { return set.italic }
          return set.base
        } else {
          if isCode {
            if isStrong && isEmphasis { return bodyCodeBoldItalic }
            if isStrong { return bodyCodeBold }
            if isEmphasis { return bodyCodeItalic }
            return bodyCode
          }
          if isStrong && isEmphasis { return bodyBoldItalic }
          if isStrong { return bodyBold }
          if isEmphasis { return bodyItalic }
          return bodyRegular
        }
      }
    }

    private struct ResolvedColors {
      let label: UIColor
      let secondaryLabel: UIColor
      let link: UIColor

      init(traits: ProseTraits) {
        let uiTraits = traits.uiTraitCollection
        self.label = UIColor.label.resolvedColor(with: uiTraits)
        self.secondaryLabel = UIColor.secondaryLabel.resolvedColor(with: uiTraits)
        self.link =
          traits.isDark
          ? UIColor(red: 0 / 255, green: 153 / 255, blue: 255 / 255, alpha: 1)
          : UIColor(red: 51 / 255, green: 102 / 255, blue: 255 / 255, alpha: 1)
      }
    }

    // Per-block CoreText line cache so Find stepping / heading navigation in undivided documents
    // re-typesets only the 1–2 blocks whose attributes changed instead of the entire document.
    private struct BlockLinesKey: Hashable {
      let attributedString: NSAttributedString
      let utf16Length: Int
      let widthBits: UInt64
      let lineSpacingBits: UInt64
      let isRTL: Bool

      init(attributedString: NSAttributedString, width: CGFloat, lineSpacing: CGFloat, isRTL: Bool) {
        self.attributedString = attributedString
        self.utf16Length = attributedString.length
        self.widthBits = Double(width).bitPattern
        self.lineSpacingBits = Double(lineSpacing).bitPattern
        self.isRTL = isRTL
      }

      static func == (lhs: BlockLinesKey, rhs: BlockLinesKey) -> Bool {
        lhs.utf16Length == rhs.utf16Length
          && lhs.widthBits == rhs.widthBits
          && lhs.lineSpacingBits == rhs.lineSpacingBits
          && lhs.isRTL == rhs.isRTL
          && lhs.attributedString.isEqual(to: rhs.attributedString)
      }

      func hash(into hasher: inout Hasher) {
        hasher.combine(utf16Length)
        hasher.combine(widthBits)
        hasher.combine(lineSpacingBits)
        hasher.combine(isRTL)
        let ns = attributedString.string as NSString
        let prefixCount = min(utf16Length, 16)
        for i in 0..<prefixCount {
          hasher.combine(ns.character(at: i))
        }
        if utf16Length > 16 {
          let tailStart = max(prefixCount, utf16Length - 16)
          for i in tailStart..<utf16Length {
            hasher.combine(ns.character(at: i))
          }
        }
      }
    }

    private struct BlockLinesValue {
      let lines: [ProseLine]
      let height: CGFloat
      let maxLineWidth: CGFloat
      let firstLineCenterY: CGFloat?
      let estimatedBytes: Int
      var stamp: UInt64
    }

    @MainActor
    private final class BlockLinesCache {
      private var entries: [BlockLinesKey: BlockLinesValue] = [:]
      private var totalBytes = 0
      private var clock: UInt64 = 0
      private let maxEntries = 4_000
      private let maxBytes = 24 * 1024 * 1024

      func get(_ key: BlockLinesKey) -> BlockLinesValue? {
        guard var value = entries[key] else { return nil }
        clock &+= 1
        value.stamp = clock
        entries[key] = value
        return value
      }

      func insert(_ value: BlockLinesValue, for key: BlockLinesKey) {
        if entries[key] != nil { return }
        clock &+= 1
        var stamped = value
        stamped.stamp = clock
        entries[key] = stamped
        totalBytes += value.estimatedBytes
        while entries.count > maxEntries || totalBytes > maxBytes {
          guard let oldestKey = entries.min(by: { $0.value.stamp < $1.value.stamp })?.key,
            let removed = entries.removeValue(forKey: oldestKey)
          else {
            break
          }
          totalBytes = max(0, totalBytes - removed.estimatedBytes)
        }
      }

      func clear() {
        entries.removeAll(keepingCapacity: false)
        totalBytes = 0
      }
    }

    private static let blockLinesCache = BlockLinesCache()

    private static let presentationIntentNSKey = NSAttributedString.Key(
      AttributeScopes.FoundationAttributes.PresentationIntentAttribute.name
    )
    private static let inlinePresentationIntentNSKey = NSAttributedString.Key(
      AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.name
    )

    private struct LayoutResult {
      var height: CGFloat
      /// Raw `BlockSpacingKey` preference union of all descendant leaf blocks (before any list override).
      var rawSpacing: StructuredText.BlockSpacing
      /// Y offset from this node's top to the vertical center of its first text line (for list marker alignment).
      var firstLineCenterY: CGFloat?
    }

    /// Lays out `document` at `width` (already normalized to the display pixel grid) on the main actor.
    static func layout(
      _ document: AttributedString,
      width: CGFloat,
      style: StructuredText.ProseStyle,
      traits: ProseTraits,
      fragment: StructuredText.Fragment?
    ) -> ProseLayout {
      let safeWidth = normalizedWidth(width, displayScale: traits.displayScale) ?? 1
      let fonts = resolvedFonts(for: style, traits: traits)
      let colors = ResolvedColors(traits: traits)
      var blocks: [ProseBlockLayout] = []
      var decorations: [ProseDecoration] = []
      var navTargets: [UUID: CGRect] = [:]
      var hasHighlights = false
      var estimatedBytes = 512

      let rootResult = layoutBlockContent(
        document[document.startIndex..<document.endIndex],
        parent: nil,
        originX: 0,
        originY: 0,
        width: safeWidth,
        isQuoted: false,
        inList: false,
        style: style,
        fonts: fonts,
        colors: colors,
        traits: traits,
        blocks: &blocks,
        decorations: &decorations,
        navTargets: &navTargets,
        hasHighlights: &hasHighlights,
        estimatedBytes: &estimatedBytes
      )

      let edgeSpacing: StructuredText.BlockSpacing
      if let fragment {
        edgeSpacing = ProseBlockSpacing.edgeSpacing(
          for: document,
          style: style,
          bodySize: fonts.bodySize,
          fragment: fragment
        )
      } else {
        edgeSpacing = rootResult.rawSpacing
      }

      return ProseLayout(
        size: CGSize(width: safeWidth, height: max(0, ceil(rootResult.height))),
        width: safeWidth,
        edgeSpacing: edgeSpacing,
        blocks: blocks,
        decorations: decorations,
        navigationTargets: navTargets,
        hasHighlightsOrTargets: hasHighlights || !navTargets.isEmpty,
        estimatedBytes: estimatedBytes
      )
    }

    private static func layoutBlockContent(
      _ content: AttributedSubstring,
      parent: PresentationIntent.IntentType?,
      originX: CGFloat,
      originY: CGFloat,
      width: CGFloat,
      isQuoted: Bool,
      inList: Bool,
      style: StructuredText.ProseStyle,
      fonts: ResolvedFonts,
      colors: ResolvedColors,
      traits: ProseTraits,
      blocks: inout [ProseBlockLayout],
      decorations: inout [ProseDecoration],
      navTargets: inout [UUID: CGRect],
      hasHighlights: inout Bool,
      estimatedBytes: inout Int
    ) -> LayoutResult {
      let runs = content.blockRuns(parent: parent)
      guard !runs.isEmpty else {
        return LayoutResult(height: 0, rawSpacing: .init(), firstLineCenterY: nil)
      }

      let listOverride = StructuredText.BlockSpacing(top: style.listItemTopSpacing * fonts.bodySize)
      let defaultGap: CGFloat = 8  // SwiftUI default vertical spacing fallback when neither block specifies spacing.

      var currentY: CGFloat = 0
      var previousEffectiveSpacing: StructuredText.BlockSpacing?
      var unionRawSpacing = StructuredText.BlockSpacing()
      var firstLineCenterY: CGFloat?

      for index in runs.indices {
        let run = runs[index]
        let slice = content[run.range]
        // Exact pre-override preference union for this child block subtree (matches SwiftUI BlockSpacingKey).
        let childRawSpacing = ProseBlockSpacing.preferenceUnion(
          for: slice,
          style: style,
          bodySize: fonts.bodySize
        )
        let childEffectiveSpacing = inList ? listOverride : childRawSpacing

        if let prev = previousEffectiveSpacing {
          let gap = [prev.bottom, childEffectiveSpacing.top].compactMap(\.self).max() ?? defaultGap
          currentY += gap
        }

        let childResult = layoutSingleBlock(
          intent: run.intent,
          content: slice,
          originX: originX,
          originY: originY + currentY,
          width: width,
          isQuoted: isQuoted,
          inList: inList,
          style: style,
          fonts: fonts,
          colors: colors,
          traits: traits,
          blocks: &blocks,
          decorations: &decorations,
          navTargets: &navTargets,
          hasHighlights: &hasHighlights,
          estimatedBytes: &estimatedBytes
        )

        if firstLineCenterY == nil, let center = childResult.firstLineCenterY {
          firstLineCenterY = currentY + center
        }
        unionRawSpacing = unionRawSpacing.union(childResult.rawSpacing)
        previousEffectiveSpacing = childEffectiveSpacing
        currentY += childResult.height
      }

      return LayoutResult(height: currentY, rawSpacing: unionRawSpacing, firstLineCenterY: firstLineCenterY)
    }

    private static func layoutSingleBlock(
      intent: PresentationIntent.IntentType?,
      content: AttributedSubstring,
      originX: CGFloat,
      originY: CGFloat,
      width: CGFloat,
      isQuoted: Bool,
      inList: Bool,
      style: StructuredText.ProseStyle,
      fonts: ResolvedFonts,
      colors: ResolvedColors,
      traits: ProseTraits,
      blocks: inout [ProseBlockLayout],
      decorations: inout [ProseDecoration],
      navTargets: inout [UUID: CGRect],
      hasHighlights: inout Bool,
      estimatedBytes: inout Int
    ) -> LayoutResult {
      switch intent?.kind {
      case .header(let level):
        let clamped = min(max(level, 1), 6)
        let spacing = ProseBlockSpacing.leafSpacing(for: .header(level: clamped), style: style, bodySize: fonts.bodySize)
        return layoutLeafText(
          content,
          headingLevel: clamped,
          // Matches ReaderHeadingStyle: lineSpacing(.fontScaled(...)) resolves against outer bodySize.
          lineSpacing: style.headingLineSpacing * fonts.bodySize,
          rawSpacing: spacing,
          originX: originX,
          originY: originY,
          width: width,
          isQuoted: isQuoted,
          fonts: fonts,
          colors: colors,
          traits: traits,
          blocks: &blocks,
          navTargets: &navTargets,
          hasHighlights: &hasHighlights,
          estimatedBytes: &estimatedBytes
        )

      case .blockQuote:
        let inset = style.blockQuoteLeadingPadding
        let innerWidth = max(1, width - inset)
        let innerX = traits.layoutDirection == .rightToLeft ? originX : originX + inset
        let result = layoutBlockContent(
          content,
          parent: intent,
          originX: innerX,
          originY: originY,
          width: innerWidth,
          isQuoted: true,
          // Matches SwiftUI environment propagation: list-item spacing stays active inside a quoted list item.
          inList: inList,
          style: style,
          fonts: fonts,
          colors: colors,
          traits: traits,
          blocks: &blocks,
          decorations: &decorations,
          navTargets: &navTargets,
          hasHighlights: &hasHighlights,
          estimatedBytes: &estimatedBytes
        )
        if result.height > 0 {
          let barX = traits.layoutDirection == .rightToLeft ? (originX + width - style.blockQuoteBarWidth) : originX
          decorations.append(
            .blockQuoteBar(CGRect(x: barX, y: originY, width: style.blockQuoteBarWidth, height: result.height))
          )
        }
        return result

      case .unorderedList:
        return layoutUnorderedList(
          intent: intent,
          content: content,
          originX: originX,
          originY: originY,
          width: width,
          isQuoted: isQuoted,
          style: style,
          fonts: fonts,
          colors: colors,
          traits: traits,
          blocks: &blocks,
          decorations: &decorations,
          navTargets: &navTargets,
          hasHighlights: &hasHighlights,
          estimatedBytes: &estimatedBytes
        )

      case .orderedList:
        return layoutOrderedList(
          intent: intent,
          content: content,
          originX: originX,
          originY: originY,
          width: width,
          isQuoted: isQuoted,
          style: style,
          fonts: fonts,
          colors: colors,
          traits: traits,
          blocks: &blocks,
          decorations: &decorations,
          navTargets: &navTargets,
          hasHighlights: &hasHighlights,
          estimatedBytes: &estimatedBytes
        )

      case .thematicBreak:
        let spacing = ProseBlockSpacing.leafSpacing(for: .thematicBreak, style: style, bodySize: fonts.bodySize)
        let rect = CGRect(x: originX, y: originY, width: width, height: 1)
        decorations.append(.thematicBreak(rect))
        return LayoutResult(height: 1, rawSpacing: spacing, firstLineCenterY: 0.5)

      default:
        let spacing = ProseBlockSpacing.leafSpacing(for: .paragraph, style: style, bodySize: fonts.bodySize)
        return layoutLeafText(
          content,
          headingLevel: nil,
          lineSpacing: (isQuoted ? style.blockQuoteLineSpacing : style.paragraphLineSpacing) * fonts.bodySize,
          rawSpacing: spacing,
          originX: originX,
          originY: originY,
          width: width,
          isQuoted: isQuoted,
          fonts: fonts,
          colors: colors,
          traits: traits,
          blocks: &blocks,
          navTargets: &navTargets,
          hasHighlights: &hasHighlights,
          estimatedBytes: &estimatedBytes
        )
      }
    }

    private static func layoutUnorderedList(
      intent: PresentationIntent.IntentType?,
      content: AttributedSubstring,
      originX: CGFloat,
      originY: CGFloat,
      width: CGFloat,
      isQuoted: Bool,
      style: StructuredText.ProseStyle,
      fonts: ResolvedFonts,
      colors: ResolvedColors,
      traits: ProseTraits,
      blocks: inout [ProseBlockLayout],
      decorations: inout [ProseDecoration],
      navTargets: inout [UUID: CGRect],
      hasHighlights: inout Bool,
      estimatedBytes: inout Int
    ) -> LayoutResult {
      let items = content.blockRuns(parent: intent)
      guard !items.isEmpty else { return LayoutResult(height: 0, rawSpacing: .init(), firstLineCenterY: nil) }

      let markerWidth = style.listMarkerMinWidth * fonts.bodySize
      let markerGap = style.listMarkerSpacing * fonts.bodySize
      let itemGap = style.listItemTopSpacing * fonts.bodySize
      let contentWidth = max(1, width - markerWidth - markerGap)
      let isRTL = traits.layoutDirection == .rightToLeft
      let contentX = isRTL ? originX : originX + markerWidth + markerGap
      let bulletRadius = max(2, style.unorderedMarkerScale * fonts.bodySize * 0.5)

      var currentY: CGFloat = 0
      var unionRawSpacing = StructuredText.BlockSpacing()
      var firstLineCenterY: CGFloat?

      for idx in items.indices {
        if idx > 0 { currentY += itemGap }
        let item = items[idx]
        let itemResult = layoutBlockContent(
          content[item.range],
          parent: item.intent,
          originX: contentX,
          originY: originY + currentY,
          width: contentWidth,
          isQuoted: isQuoted,
          inList: true,
          style: style,
          fonts: fonts,
          colors: colors,
          traits: traits,
          blocks: &blocks,
          decorations: &decorations,
          navTargets: &navTargets,
          hasHighlights: &hasHighlights,
          estimatedBytes: &estimatedBytes
        )
        let centerY = originY + currentY + (itemResult.firstLineCenterY ?? (fonts.defaultLineHeight * 0.5))
        let centerX = isRTL
          ? (originX + width - markerWidth + bulletRadius)
          : (originX + markerWidth - bulletRadius)
        decorations.append(.bulletMarker(center: CGPoint(x: centerX, y: centerY), radius: bulletRadius, isQuoted: isQuoted))

        if firstLineCenterY == nil {
          firstLineCenterY = currentY + (itemResult.firstLineCenterY ?? (fonts.defaultLineHeight * 0.5))
        }
        unionRawSpacing = unionRawSpacing.union(itemResult.rawSpacing)
        currentY += itemResult.height
      }

      return LayoutResult(height: currentY, rawSpacing: unionRawSpacing, firstLineCenterY: firstLineCenterY)
    }

    private static func layoutOrderedList(
      intent: PresentationIntent.IntentType?,
      content: AttributedSubstring,
      originX: CGFloat,
      originY: CGFloat,
      width: CGFloat,
      isQuoted: Bool,
      style: StructuredText.ProseStyle,
      fonts: ResolvedFonts,
      colors: ResolvedColors,
      traits: ProseTraits,
      blocks: inout [ProseBlockLayout],
      decorations: inout [ProseDecoration],
      navTargets: inout [UUID: CGRect],
      hasHighlights: inout Bool,
      estimatedBytes: inout Int
    ) -> LayoutResult {
      let items = content.blockRuns(parent: intent)
      guard !items.isEmpty else { return LayoutResult(height: 0, rawSpacing: .init(), firstLineCenterY: nil) }

      let markerColor = isQuoted ? colors.secondaryLabel : colors.label
      let markerAttrs: [NSAttributedString.Key: Any] = [
        .font: fonts.bodyOrderedMarker,
        .foregroundColor: markerColor,
      ]

      // Compute exact marker column width synchronously in ONE pass (no GeometryReader/MarkerWidthKey second pass).
      var markerLines: [(ordinal: Int, ctLine: CTLine, width: CGFloat, ascent: CGFloat, descent: CGFloat)] = []
      markerLines.reserveCapacity(items.count)
      var markerColWidth = style.listMarkerMinWidth * fonts.bodySize
      for item in items {
        let ordinal: Int
        if case .listItem(let value) = item.intent?.kind { ordinal = value } else { ordinal = 0 }
        let attrStr = NSAttributedString(string: "\(ordinal).", attributes: markerAttrs)
        let ctLine = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let w = ceil(CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading)))
        markerColWidth = max(markerColWidth, w)
        markerLines.append((ordinal, ctLine, w, ascent, descent))
      }

      let markerGap = style.listMarkerSpacing * fonts.bodySize
      let itemGap = style.listItemTopSpacing * fonts.bodySize
      let contentWidth = max(1, width - markerColWidth - markerGap)
      let isRTL = traits.layoutDirection == .rightToLeft
      let contentX = isRTL ? originX : originX + markerColWidth + markerGap

      var currentY: CGFloat = 0
      var unionRawSpacing = StructuredText.BlockSpacing()
      var firstLineCenterY: CGFloat?

      for idx in items.indices {
        if idx > 0 { currentY += itemGap }
        let item = items[idx]
        let itemResult = layoutBlockContent(
          content[item.range],
          parent: item.intent,
          originX: contentX,
          originY: originY + currentY,
          width: contentWidth,
          isQuoted: isQuoted,
          inList: true,
          style: style,
          fonts: fonts,
          colors: colors,
          traits: traits,
          blocks: &blocks,
          decorations: &decorations,
          navTargets: &navTargets,
          hasHighlights: &hasHighlights,
          estimatedBytes: &estimatedBytes
        )

        let marker = markerLines[idx]
        let markerHeight = marker.ascent + marker.descent
        let targetCenterY = originY + currentY + (itemResult.firstLineCenterY ?? (markerHeight * 0.5))
        let markerTopY = targetCenterY - markerHeight * 0.5
        let baselineY = markerTopY + marker.ascent
        let markerX = isRTL
          ? (originX + width - markerColWidth)
          : (originX + markerColWidth - marker.width)
        let markerBounds = CGRect(x: markerX, y: markerTopY, width: marker.width, height: markerHeight)
        decorations.append(
          .orderedMarker(
            ordinal: marker.ordinal,
            ctLine: marker.ctLine,
            origin: CGPoint(x: markerX, y: baselineY),
            bounds: markerBounds,
            isQuoted: isQuoted
          )
        )

        if firstLineCenterY == nil {
          firstLineCenterY = currentY + (itemResult.firstLineCenterY ?? (markerHeight * 0.5))
        }
        unionRawSpacing = unionRawSpacing.union(itemResult.rawSpacing)
        currentY += itemResult.height
      }

      return LayoutResult(height: currentY, rawSpacing: unionRawSpacing, firstLineCenterY: firstLineCenterY)
    }

    private static func layoutLeafText(
      _ content: AttributedSubstring,
      headingLevel: Int?,
      lineSpacing: CGFloat,
      rawSpacing: StructuredText.BlockSpacing,
      originX: CGFloat,
      originY: CGFloat,
      width: CGFloat,
      isQuoted: Bool,
      fonts: ResolvedFonts,
      colors: ResolvedColors,
      traits: ProseTraits,
      blocks: inout [ProseBlockLayout],
      navTargets: inout [UUID: CGRect],
      hasHighlights: inout Bool,
      estimatedBytes: inout Int
    ) -> LayoutResult {
      var highlightRanges: [(range: NSRange, r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)] = []
      var strikeRanges: [(range: NSRange, font: UIFont, r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)] = []
      var targetRanges: [(id: UUID, range: NSRange)] = []
      var blockLinkSpans: [ProseLinkSpan] = []

      let defaultColor = isQuoted ? colors.secondaryLabel : colors.label
      var runSpecs: [(range: NSRange, attrs: [NSAttributedString.Key: Any])] = []
      var combinedString = ""
      var utf16Offset = 0

      for run in content.runs {
        let runString = String(content[run.range].characters)
        let utf16Len = runString.utf16.count
        guard utf16Len > 0 else { continue }
        let nsRange = NSRange(location: utf16Offset, length: utf16Len)

        let inlineIntent = run.inlinePresentationIntent
        let isCode = inlineIntent?.contains(.code) ?? false
        let isStrong = inlineIntent?.contains(.stronglyEmphasized) ?? false
        let isEmphasis = inlineIntent?.contains(.emphasized) ?? false
        let isStrikethrough = (inlineIntent?.contains(.strikethrough) ?? false) || run.strikethroughStyle != nil
        let navID = run[TextualNavigationTarget.self]

        let font = fonts.font(
          headingLevel: headingLevel,
          isCode: isCode,
          isStrong: isStrong,
          isEmphasis: isEmphasis
        )

        let foreground: UIColor
        if let explicitFG = run.foregroundColor {
          foreground = UIColor(explicitFG).resolvedColor(with: traits.uiTraitCollection)
        } else if run.link != nil, navID == nil {
          foreground = colors.link
        } else {
          foreground = defaultColor
        }

        var attrs: [NSAttributedString.Key: Any] = [
          .font: font,
          .foregroundColor: foreground,
        ]
        if isStrikethrough {
          attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
          let strikeColor = foreground.resolvedColor(with: traits.uiTraitCollection)
          var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
          if !strikeColor.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var white: CGFloat = 0
            if strikeColor.getWhite(&white, alpha: &a) {
              r = white; g = white; b = white
            }
          }
          strikeRanges.append((nsRange, font, r, g, b, a))
        }
        if let link = run.link {
          attrs[.link] = link
          // Merge contiguous runs sharing the same URL (e.g. bold or Find-split link text).
          if let last = blockLinkSpans.last, last.url == link, NSMaxRange(last.range) == utf16Offset {
            blockLinkSpans[blockLinkSpans.count - 1] = ProseLinkSpan(
              url: link,
              text: last.text + runString,
              range: NSRange(location: last.range.location, length: last.range.length + utf16Len)
            )
          } else {
            blockLinkSpans.append(ProseLinkSpan(url: link, text: runString, range: nsRange))
          }
        }
        if let intent = run.presentationIntent {
          attrs[presentationIntentNSKey] = intent
        }
        if let inlineIntent,
          let objcInline = try? AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.objectiveCValue(for: inlineIntent)
        {
          attrs[inlinePresentationIntentNSKey] = objcInline
        }
        if let bg = run.backgroundColor {
          let resolvedBG = UIColor(bg).resolvedColor(with: traits.uiTraitCollection)
          var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
          resolvedBG.getRed(&r, green: &g, blue: &b, alpha: &a)
          highlightRanges.append((nsRange, r, g, b, a))
          hasHighlights = true
        }
        if let navID {
          targetRanges.append((navID, nsRange))
        }

        combinedString.append(runString)
        runSpecs.append((nsRange, attrs))
        utf16Offset += utf16Len
      }

      guard utf16Offset > 0 else {
        return LayoutResult(height: 0, rawSpacing: rawSpacing, firstLineCenterY: nil)
      }

      let immutableNS: NSAttributedString
      if runSpecs.count == 1 {
        immutableNS = NSAttributedString(string: combinedString, attributes: runSpecs[0].attrs)
      } else {
        let mutable = NSMutableAttributedString(string: combinedString)
        mutable.beginEditing()
        for spec in runSpecs {
          mutable.setAttributes(spec.attrs, range: spec.range)
        }
        mutable.endEditing()
        immutableNS = mutable
      }

      let isRTL = traits.layoutDirection == .rightToLeft
      let linesKey = BlockLinesKey(
        attributedString: immutableNS,
        width: width,
        lineSpacing: lineSpacing,
        isRTL: isRTL
      )

      let lines: [ProseLine]
      let blockHeight: CGFloat
      let maxLineWidth: CGFloat
      let firstLineCenterY: CGFloat?
      let blockBytes: Int

      if let cached = blockLinesCache.get(linesKey) {
        lines = cached.lines
        blockHeight = cached.height
        maxLineWidth = cached.maxLineWidth
        firstLineCenterY = cached.firstLineCenterY
        blockBytes = cached.estimatedBytes
      } else {
        let totalLength = immutableNS.length
        let nsRawString = immutableNS.string as NSString
        let typesetter = CTTypesetterCreateWithAttributedString(immutableNS)
        let doubleWidth = Double(width)
        let flush: CGFloat = isRTL ? 1.0 : 0.0
        var builtLines: [ProseLine] = []
        var index = 0
        var y: CGFloat = 0
        var maxW: CGFloat = 0
        var firstCenter: CGFloat?

        while index < totalLength {
          let suggested = CTTypesetterSuggestLineBreak(typesetter, index, doubleWidth)
          let safeCount: Int
          if suggested > 0 {
            safeCount = min(suggested, totalLength - index)
          } else {
            // Never split a surrogate pair or composed grapheme cluster on an ultra-narrow column.
            let clusterLen = nsRawString.rangeOfComposedCharacterSequence(at: index).length
            safeCount = max(1, min(clusterLen, totalLength - index))
          }
          let cfRange = CFRange(location: index, length: safeCount)
          let ctLine = CTTypesetterCreateLine(typesetter, cfRange)

          var ascent: CGFloat = 0
          var descent: CGFloat = 0
          var leading: CGFloat = 0
          let rawWidth = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
          // Keep exact fractional line height across wrapped lines (matching TextKit / SwiftUI Text),
          // rounding only the block's final total height.
          let lineHeight = max(1, ascent + descent + max(0, leading))
          let penOffset = CGFloat(CTLineGetPenOffsetForFlush(ctLine, flush, doubleWidth))
          let lineX = max(0, penOffset)

          if !builtLines.isEmpty {
            y += lineSpacing
          }
          let baselineY = y + ascent
          let bounds = CGRect(x: lineX, y: y, width: min(width, max(rawWidth, 1)), height: lineHeight)
          if firstCenter == nil {
            firstCenter = y + lineHeight * 0.5
          }
          builtLines.append(
            ProseLine(
              ctLine: ctLine,
              origin: CGPoint(x: lineX, y: baselineY),
              typographicBounds: bounds,
              stringRange: index..<(index + safeCount),
              ascent: ascent,
              descent: descent,
              leading: leading
            )
          )
          maxW = max(maxW, bounds.maxX)
          y += lineHeight
          index += safeCount
        }

        let roundedHeight = ceil(y)
        let est = totalLength * 24 + builtLines.count * 512 + 512
        blockLinesCache.insert(
          BlockLinesValue(
            lines: builtLines,
            height: roundedHeight,
            maxLineWidth: maxW,
            firstLineCenterY: firstCenter,
            estimatedBytes: est,
            stamp: 0
          ),
          for: linesKey
        )
        lines = builtLines
        blockHeight = roundedHeight
        maxLineWidth = maxW
        firstLineCenterY = firstCenter
        blockBytes = est
      }

      let blockFrame = CGRect(x: originX, y: originY, width: min(width, max(maxLineWidth, 1)), height: blockHeight)

      // Compute piece-coordinate highlight rects and navigation targets using bidi/run-aware geometry.
      var highlightRects: [ProseHighlightRect] = []
      if !highlightRanges.isEmpty {
        for item in highlightRanges {
          for rect in rectsForRange(item.range, in: lines, blockOrigin: blockFrame.origin) {
            highlightRects.append(
              ProseHighlightRect(rect: rect, red: item.r, green: item.g, blue: item.b, alpha: item.a)
            )
          }
        }
      }

      var blockNavTargets: [ProseNavigationTarget] = []
      if !targetRanges.isEmpty {
        for item in targetRanges {
          let rects = rectsForRange(item.range, in: lines, blockOrigin: blockFrame.origin)
          if let first = rects.first {
            // Union rects on the first line so a multi-run bidi match reveals its full visual span.
            let firstLineY = first.minY
            let firstLineUnion = rects
              .filter { abs($0.minY - firstLineY) < 1 }
              .reduce(first, CGRectUnion)
            let safeRect = CGRect(
              x: firstLineUnion.minX,
              y: firstLineUnion.minY,
              width: max(1, firstLineUnion.width),
              height: max(1, firstLineUnion.height)
            )
            blockNavTargets.append(ProseNavigationTarget(id: item.id, rect: safeRect))
            if navTargets[item.id] == nil {
              navTargets[item.id] = safeRect
            }
          }
        }
      }

      // Compute piece-coordinate strikethrough segments (CTLineDraw ignores NSStrikethroughStyle).
      var strikeSegments: [ProseStrikeSegment] = []
      if !strikeRanges.isEmpty {
        let minThickness = 1.0 / max(1, traits.displayScale)
        for item in strikeRanges {
          let ctFont = item.font as CTFont
          let thickness = max(minThickness, CTFontGetUnderlineThickness(ctFont))
          let xHeight = CTFontGetXHeight(ctFont)
          let strikeOffset = xHeight > 0 ? xHeight * 0.5 : CTFontGetAscent(ctFont) * 0.35
          let targetStart = item.range.location
          let targetEnd = NSMaxRange(item.range)
          for line in lines {
            let overlapStart = max(targetStart, line.stringRange.lowerBound)
            let overlapEnd = min(targetEnd, line.stringRange.upperBound)
            guard overlapEnd > overlapStart else { continue }
            let spans = visualHorizontalSpans(for: overlapStart..<overlapEnd, in: line)
            guard !spans.isEmpty else { continue }
            let trailingWS =
              overlapEnd == line.stringRange.upperBound
              ? CGFloat(CTLineGetTrailingWhitespaceWidth(line.ctLine))
              : 0
            let rawLineWidth = trailingWS > 0 ? CGFloat(CTLineGetTypographicBounds(line.ctLine, nil, nil, nil)) : 0
            let strikeY = blockFrame.origin.y + line.origin.y - strikeOffset - thickness * 0.5
            for span in spans {
              var minX = span.minX
              var maxX = span.maxX
              if trailingWS > 0 {
                if isRTL {
                  minX = max(minX, line.origin.x + trailingWS)
                } else {
                  maxX = min(maxX, line.origin.x + max(0, rawLineWidth - trailingWS))
                }
                guard maxX > minX else { continue }
              }
              strikeSegments.append(
                ProseStrikeSegment(
                  rect: CGRect(
                    x: blockFrame.origin.x + minX,
                    y: strikeY,
                    width: max(1, maxX - minX),
                    height: thickness
                  ),
                  red: item.r,
                  green: item.g,
                  blue: item.b,
                  alpha: item.a
                )
              )
            }
          }
        }
      }

      blocks.append(
        ProseBlockLayout(
          frame: blockFrame,
          attributedString: immutableNS,
          lines: lines,
          headingLevel: headingLevel,
          isQuoted: isQuoted,
          highlightRects: highlightRects,
          strikeSegments: strikeSegments,
          navigationTargets: blockNavTargets,
          linkSpans: blockLinkSpans
        )
      )
      estimatedBytes += blockBytes
      return LayoutResult(height: blockHeight, rawSpacing: rawSpacing, firstLineCenterY: firstLineCenterY)
    }

    /// Computes exact visual rectangles for logical UTF-16 `nsRange` across `lines`, handling LTR,
    /// pure RTL, mixed bidi (`abc אבג def`), nonmonotonic Indic runs (`किं`), and ligatures by
    /// intersecting each visual `CTRun` individually instead of taking line-level primary caret offsets.
    static func rectsForRange(
      _ nsRange: NSRange,
      in lines: [ProseLine],
      blockOrigin: CGPoint
    ) -> [CGRect] {
      let targetStart = nsRange.location
      let targetEnd = NSMaxRange(nsRange)
      guard targetEnd > targetStart else { return [] }

      var rects: [CGRect] = []
      for line in lines {
        let overlapStart = max(targetStart, line.stringRange.lowerBound)
        let overlapEnd = min(targetEnd, line.stringRange.upperBound)
        guard overlapEnd > overlapStart else { continue }

        let lineRects = visualRectsForRange(
          overlapStart..<overlapEnd,
          in: line,
          blockOrigin: blockOrigin
        )
        rects.append(contentsOf: lineRects)
      }
      return rects
    }

    /// Visual horizontal spans inside one `ProseLine` for logical UTF-16 range `queryRange`.
    static func visualRectsForRange(
      _ queryRange: Range<Int>,
      in line: ProseLine,
      blockOrigin: CGPoint
    ) -> [CGRect] {
      let merged = visualHorizontalSpans(for: queryRange, in: line)
      guard !merged.isEmpty else { return [] }
      let rectY = blockOrigin.y + line.typographicBounds.minY
      let rectH = line.typographicBounds.height
      return merged.map { span in
        CGRect(
          x: blockOrigin.x + span.minX,
          y: rectY,
          width: max(1, span.maxX - span.minX),
          height: rectH
        )
      }
    }

    private static func visualHorizontalSpans(
      for queryRange: Range<Int>,
      in line: ProseLine
    ) -> [(minX: CGFloat, maxX: CGFloat)] {
      guard queryRange.lowerBound < queryRange.upperBound,
        let ctRuns = CTLineGetGlyphRuns(line.ctLine) as? [CTRun],
        !ctRuns.isEmpty
      else {
        return []
      }

      var intervals: [(minX: CGFloat, maxX: CGFloat)] = []
      for ctRun in ctRuns {
        let runCF = CTRunGetStringRange(ctRun)
        let runStart = runCF.location
        let runEnd = runStart + runCF.length
        let qStart = max(queryRange.lowerBound, runStart)
        let qEnd = min(queryRange.upperBound, runEnd)
        guard qStart < qEnd else { continue }

        if let span = visualHorizontalSpan(for: qStart..<qEnd, in: ctRun, lineOriginX: line.origin.x) {
          intervals.append(span)
        }
      }

      guard !intervals.isEmpty else { return [] }
      intervals.sort { $0.minX < $1.minX }

      // Coalesce touching/overlapping horizontal intervals on the same line.
      var merged: [(minX: CGFloat, maxX: CGFloat)] = [intervals[0]]
      for next in intervals.dropFirst() {
        let lastIndex = merged.count - 1
        if next.minX <= merged[lastIndex].maxX + 0.5 {
          merged[lastIndex].maxX = max(merged[lastIndex].maxX, next.maxX)
        } else {
          merged.append(next)
        }
      }
      return merged
    }

    /// Pre-extracted logical-sorted glyph geometry for a single `CTRun`, enabling O(log G)
    /// visual horizontal span queries for LTR, RTL, nonmonotonic Indic runs, and ligatures.
    nonisolated struct CTRunGlyphGeometry {
      private struct GlyphEntry {
        let gStart: Int
        let gEnd: Int
        let minX: CGFloat
        let width: CGFloat
      }

      let runStart: Int
      let runEnd: Int
      let isRTL: Bool
      private let entries: [GlyphEntry]
      private let maxPrefixEnd: [Int]

      init?(ctRun: CTRun, lineOriginX: CGFloat) {
        let glyphCount = CTRunGetGlyphCount(ctRun)
        guard glyphCount > 0 else { return nil }

        let runCF = CTRunGetStringRange(ctRun)
        self.runStart = runCF.location
        self.runEnd = runCF.location + runCF.length
        self.isRTL = CTRunGetStatus(ctRun).contains(.rightToLeft)

        var indices: [CFIndex]
        if let ptr = CTRunGetStringIndicesPtr(ctRun) {
          indices = Array(UnsafeBufferPointer(start: ptr, count: glyphCount))
        } else {
          indices = Array(repeating: 0, count: glyphCount)
          CTRunGetStringIndices(ctRun, CFRange(location: 0, length: glyphCount), &indices)
        }

        var positions: [CGPoint]
        if let ptr = CTRunGetPositionsPtr(ctRun) {
          positions = Array(UnsafeBufferPointer(start: ptr, count: glyphCount))
        } else {
          positions = Array(repeating: .zero, count: glyphCount)
          CTRunGetPositions(ctRun, CFRange(location: 0, length: glyphCount), &positions)
        }

        var advances: [CGSize]
        if let ptr = CTRunGetAdvancesPtr(ctRun) {
          advances = Array(UnsafeBufferPointer(start: ptr, count: glyphCount))
        } else {
          advances = Array(repeating: .zero, count: glyphCount)
          CTRunGetAdvances(ctRun, CFRange(location: 0, length: glyphCount), &advances)
        }

        // Compute each distinct logical start's logical end (next strictly greater start or runEnd).
        let sortedUnique = Array(Set(indices)).sorted()
        var nextBoundary: [Int: Int] = [:]
        nextBoundary.reserveCapacity(sortedUnique.count)
        for idx in sortedUnique.indices {
          let cur = sortedUnique[idx]
          let next = (idx + 1 < sortedUnique.count) ? sortedUnique[idx + 1] : runEnd
          nextBoundary[cur] = max(cur + 1, next)
        }

        var built: [GlyphEntry] = []
        built.reserveCapacity(glyphCount)
        for i in 0..<glyphCount {
          let gStart = indices[i]
          let gEnd = nextBoundary[gStart] ?? runEnd
          built.append(
            GlyphEntry(
              gStart: gStart,
              gEnd: gEnd,
              minX: lineOriginX + positions[i].x,
              width: max(0, advances[i].width)
            )
          )
        }
        built.sort { $0.gStart < $1.gStart }
        self.entries = built

        var prefixEnds: [Int] = []
        prefixEnds.reserveCapacity(built.count)
        var runningMax = Int.min
        for entry in built {
          runningMax = max(runningMax, entry.gEnd)
          prefixEnds.append(runningMax)
        }
        self.maxPrefixEnd = prefixEnds
      }

      func span(for queryRange: Range<Int>) -> (minX: CGFloat, maxX: CGFloat)? {
        let qStart = max(queryRange.lowerBound, runStart)
        let qEnd = min(queryRange.upperBound, runEnd)
        guard qStart < qEnd, !entries.isEmpty else { return nil }

        // Binary search for first entry whose prefix max gEnd > qStart.
        var low = 0
        var high = entries.count
        while low < high {
          let mid = (low + high) / 2
          if maxPrefixEnd[mid] <= qStart {
            low = mid + 1
          } else {
            high = mid
          }
        }

        var minX = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        for i in low..<entries.count {
          let entry = entries[i]
          if entry.gStart >= qEnd { break }
          let overlapStart = max(qStart, entry.gStart)
          let overlapEnd = min(qEnd, entry.gEnd)
          guard overlapStart < overlapEnd else { continue }

          let spanLen = max(1, entry.gEnd - entry.gStart)
          if overlapStart == entry.gStart && overlapEnd == entry.gEnd {
            minX = min(minX, entry.minX)
            maxX = max(maxX, entry.minX + entry.width)
          } else {
            let f0 = CGFloat(overlapStart - entry.gStart) / CGFloat(spanLen)
            let f1 = CGFloat(overlapEnd - entry.gStart) / CGFloat(spanLen)
            if isRTL {
              minX = min(minX, entry.minX + entry.width * (1 - f1))
              maxX = max(maxX, entry.minX + entry.width * (1 - f0))
            } else {
              minX = min(minX, entry.minX + entry.width * f0)
              maxX = max(maxX, entry.minX + entry.width * f1)
            }
          }
        }
        return minX <= maxX ? (minX, maxX) : nil
      }
    }

    /// O(log B + log L) link hit-testing in piece coordinates, avoiding run materialization on
    /// unhit blocks and lines.
    nonisolated static func url(at point: CGPoint, in layout: ProseLayout) -> URL? {
      let blocks = layout.blocks
      guard !blocks.isEmpty else { return nil }

      var low = 0
      var high = blocks.count
      while low < high {
        let mid = (low + high) / 2
        if blocks[mid].frame.maxY < point.y {
          low = mid + 1
        } else {
          high = mid
        }
      }

      for blockIdx in low..<blocks.count {
        let block = blocks[blockIdx]
        if block.frame.minY > point.y { break }
        guard block.frame.contains(point), !block.linkSpans.isEmpty else { continue }

        let localPoint = CGPoint(x: point.x - block.frame.minX, y: point.y - block.frame.minY)
        let lines = block.lines
        guard !lines.isEmpty else { continue }

        var lLow = 0
        var lHigh = lines.count
        while lLow < lHigh {
          let mid = (lLow + lHigh) / 2
          if lines[mid].typographicBounds.maxY < localPoint.y {
            lLow = mid + 1
          } else {
            lHigh = mid
          }
        }

        for lineIdx in lLow..<lines.count {
          let line = lines[lineIdx]
          if line.typographicBounds.minY > localPoint.y { break }
          guard line.typographicBounds.contains(localPoint) else { continue }
          guard let ctRuns = CTLineGetGlyphRuns(line.ctLine) as? [CTRun] else { continue }
          for ctRun in ctRuns {
            guard CTRunGetGlyphCount(ctRun) > 0,
              let url = extractURL(from: ctRun)
            else { continue }
            var firstPos = CGPoint.zero
            CTRunGetPositions(ctRun, CFRange(location: 0, length: 1), &firstPos)
            let width = CGFloat(CTRunGetTypographicBounds(ctRun, CFRange(location: 0, length: 0), nil, nil, nil))
            let runRect = CGRect(
              x: line.origin.x + firstPos.x,
              y: line.typographicBounds.minY,
              width: max(0, width),
              height: line.typographicBounds.height
            )
            if runRect.contains(localPoint) {
              return url
            }
          }
        }
      }
      return nil
    }

    nonisolated static func extractURL(from ctRun: CTRun) -> URL? {
      guard let attrs = CTRunGetAttributes(ctRun) as? [NSAttributedString.Key: Any] else { return nil }
      if let linkURL = attrs[.link] as? URL {
        return linkURL
      }
      if let linkString = attrs[.link] as? String {
        return URL(string: linkString)
      }
      return nil
    }

    /// Computes the visual `[minX, maxX]` span (in block-local X coordinates) of logical UTF-16
    /// subrange `queryRange` within a single `CTRun`.
    static func visualHorizontalSpan(
      for queryRange: Range<Int>,
      in ctRun: CTRun,
      lineOriginX: CGFloat
    ) -> (minX: CGFloat, maxX: CGFloat)? {
      CTRunGlyphGeometry(ctRun: ctRun, lineOriginX: lineOriginX)?.span(for: queryRange)
    }
  }

  // MARK: - Bounded Main-Actor LRU Layout Cache

  @MainActor
  final class ProseLayoutCache {
    static let shared = ProseLayoutCache()

    struct Key: Hashable {
      let document: AttributedString
      let scalarCount: Int
      let widthBits: UInt64
      let style: StructuredText.ProseStyle
      let traits: ProseTraits
      let fragment: StructuredText.Fragment?

      init(
        document: AttributedString,
        normalizedWidth: CGFloat,
        style: StructuredText.ProseStyle,
        traits: ProseTraits,
        fragment: StructuredText.Fragment?
      ) {
        self.document = document
        self.scalarCount = document.unicodeScalars.count
        self.widthBits = Double(normalizedWidth).bitPattern
        self.style = style
        self.traits = traits
        self.fragment = fragment
      }

      static func == (lhs: Key, rhs: Key) -> Bool {
        lhs.scalarCount == rhs.scalarCount
          && lhs.widthBits == rhs.widthBits
          && lhs.fragment == rhs.fragment
          && lhs.traits == rhs.traits
          && lhs.style == rhs.style
          && lhs.document == rhs.document
          // Distinguish canonically equivalent but code-unit-distinct text (e.g. composed é vs é)
          // so UTF-16 selection offsets and backing NSAttributedStrings never alias.
          && lhs.document.unicodeScalars.elementsEqual(rhs.document.unicodeScalars)
      }

      func hash(into hasher: inout Hasher) {
        hasher.combine(scalarCount)
        hasher.combine(widthBits)
        hasher.combine(fragment)
        hasher.combine(traits)
        hasher.combine(style)
        // O(1) Hashable-compliant content fingerprint (consistent with Key.== requiring scalar equality).
        let scalars = document.unicodeScalars
        for s in scalars.prefix(32) {
          hasher.combine(s.value)
        }
        if scalarCount > 32 {
          for s in scalars.suffix(32) {
            hasher.combine(s.value)
          }
        }
      }
    }

    private struct Entry {
      let layout: ProseLayout
      var stamp: UInt64
    }

    private var entries: [Key: Entry] = [:]
    private var totalBytes = 0
    private var clock: UInt64 = 0
    private var generation: UInt64 = 0
    private let maxEntries = 160
    private let maxBytes = 16 * 1024 * 1024

    func layout(
      for document: AttributedString,
      width: CGFloat,
      style: StructuredText.ProseStyle,
      traits: ProseTraits,
      fragment: StructuredText.Fragment?
    ) -> ProseLayout {
      let normalized = ProseLayoutEngine.normalizedWidth(width, displayScale: traits.displayScale) ?? 1
      let key = Key(
        document: document,
        normalizedWidth: normalized,
        style: style,
        traits: traits,
        fragment: fragment
      )
      if var existing = entries[key] {
        clock &+= 1
        existing.stamp = clock
        entries[key] = existing
        return existing.layout
      }

      let startGen = generation
      let computed = ProseLayoutEngine.layout(
        document,
        width: normalized,
        style: style,
        traits: traits,
        fragment: fragment
      )

      // Avoid caching transient Find/navigation-decorated whole-document layouts (which carry one-off
      // UUIDs and would evict steady-state entries; their unchanged blocks already hit blockLinesCache).
      let isTransientLargeOverlay = computed.hasHighlightsOrTargets && computed.blocks.count > 48
      if startGen == generation, !isTransientLargeOverlay, entries[key] == nil {
        clock &+= 1
        entries[key] = Entry(layout: computed, stamp: clock)
        totalBytes += computed.estimatedBytes
        evictIfNeeded()
      }
      return computed
    }

    func clear() {
      generation &+= 1
      entries.removeAll(keepingCapacity: false)
      totalBytes = 0
      ProseLayoutEngine.clearCaches()
    }

    private func evictIfNeeded() {
      while entries.count > maxEntries || totalBytes > maxBytes {
        guard let oldestKey = entries.min(by: { $0.value.stamp < $1.value.stamp })?.key,
          let removed = entries.removeValue(forKey: oldestKey)
        else {
          break
        }
        totalBytes = max(0, totalBytes - removed.layout.estimatedBytes)
      }
    }
  }

  extension StructuredText {
    /// Clears cached native prose CoreText layouts (e.g. on memory warnings).
    public static func clearProseLayoutCache() {
      ProseLayoutCache.shared.clear()
    }
  }
#else
  extension StructuredText {
    public static func clearProseLayoutCache() {}
  }
#endif
