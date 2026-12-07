import SwiftUI

#if os(iOS)
  import UIKit
#endif

extension StructuredText {
  /// Typography and spacing metrics for the native CoreText prose renderer.
  ///
  /// When supplied alongside a matching ``StructuredText/Style``, eligible prose-only fragments
  /// render through a single native view backed by CoreText rather than a nested SwiftUI block
  /// view hierarchy, while preserving Textual's selection, copy/HTML formatting, link routing,
  /// Find reveal, and VoiceOver semantics.
  public struct ProseStyle: Hashable, Sendable {
    public var headingFontScales: [CGFloat]
    public var headingLineSpacing: CGFloat
    public var headingTopSpacingLevel1: CGFloat
    public var headingTopSpacingOther: CGFloat
    public var headingBottomSpacing: CGFloat
    public var headingBoldMaxLevel: Int

    public var paragraphLineSpacing: CGFloat
    public var paragraphTopSpacing: CGFloat

    public var blockQuoteLeadingPadding: CGFloat
    public var blockQuoteBarWidth: CGFloat
    public var blockQuoteLineSpacing: CGFloat

    public var listItemTopSpacing: CGFloat
    public var listMarkerMinWidth: CGFloat
    public var listMarkerSpacing: CGFloat
    public var unorderedMarkerScale: CGFloat

    public var thematicBreakTopSpacing: CGFloat
    public var thematicBreakBottomSpacing: CGFloat

    public var inlineCodeFontScale: CGFloat

    public init(
      headingFontScales: [CGFloat] = [1.65, 1.38, 1.18, 1.06, 1.0, 0.94],
      headingLineSpacing: CGFloat = 0.12,
      headingTopSpacingLevel1: CGFloat = 1.2,
      headingTopSpacingOther: CGFloat = 1.5,
      headingBottomSpacing: CGFloat = 0.5,
      headingBoldMaxLevel: Int = 2,
      paragraphLineSpacing: CGFloat = 0.3,
      paragraphTopSpacing: CGFloat = 0.8,
      blockQuoteLeadingPadding: CGFloat = 14,
      blockQuoteBarWidth: CGFloat = 3,
      blockQuoteLineSpacing: CGFloat = 0.3,
      listItemTopSpacing: CGFloat = 0.25,
      listMarkerMinWidth: CGFloat = 1.5,
      listMarkerSpacing: CGFloat = 0.5,
      unorderedMarkerScale: CGFloat = 0.33,
      thematicBreakTopSpacing: CGFloat = 1.6,
      thematicBreakBottomSpacing: CGFloat = 1.6,
      inlineCodeFontScale: CGFloat = 0.94
    ) {
      self.headingFontScales = headingFontScales
      self.headingLineSpacing = headingLineSpacing
      self.headingTopSpacingLevel1 = headingTopSpacingLevel1
      self.headingTopSpacingOther = headingTopSpacingOther
      self.headingBottomSpacing = headingBottomSpacing
      self.headingBoldMaxLevel = headingBoldMaxLevel
      self.paragraphLineSpacing = paragraphLineSpacing
      self.paragraphTopSpacing = paragraphTopSpacing
      self.blockQuoteLeadingPadding = blockQuoteLeadingPadding
      self.blockQuoteBarWidth = blockQuoteBarWidth
      self.blockQuoteLineSpacing = blockQuoteLineSpacing
      self.listItemTopSpacing = listItemTopSpacing
      self.listMarkerMinWidth = listMarkerMinWidth
      self.listMarkerSpacing = listMarkerSpacing
      self.unorderedMarkerScale = unorderedMarkerScale
      self.thematicBreakTopSpacing = thematicBreakTopSpacing
      self.thematicBreakBottomSpacing = thematicBreakBottomSpacing
      self.inlineCodeFontScale = inlineCodeFontScale
    }
  }
}

extension EnvironmentValues {
  @usableFromInline
  @Entry var proseStyle: StructuredText.ProseStyle? = nil
}

extension TextualNamespace where Base: View {
  /// Opts eligible prose-only prepared documents into the native CoreText prose renderer using
  /// `proseStyle`. Downstream style overrides (such as ``paragraphStyle(_:)``) automatically
  /// clear this value so custom styles always use the SwiftUI block renderer.
  @inlinable
  public func proseStyle(_ proseStyle: StructuredText.ProseStyle?) -> some View {
    base.environment(\.proseStyle, proseStyle)
  }
}
