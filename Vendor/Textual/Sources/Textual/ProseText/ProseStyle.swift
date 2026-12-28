import SwiftUI

#if os(iOS)
  import UIKit
#endif

extension StructuredText {
  /// Typography and spacing metrics for the native CoreText prose renderer.
  ///
  /// When supplied alongside a matching ``StructuredText/Style``, prose, including the prose around
  /// code blocks and tables, renders through native views backed by CoreText rather than a nested
  /// SwiftUI block view hierarchy, while preserving Textual's selection, copy/HTML formatting, link routing,
  /// Find reveal, and VoiceOver semantics.
  public struct ProseStyle: Hashable, Sendable {
    public var headingFontScales: [CGFloat] = [1.65, 1.38, 1.18, 1.06, 1.0, 0.94]
    public var headingLineSpacing: CGFloat = 0.12
    public var headingTopSpacingLevel1: CGFloat = 1.2
    public var headingTopSpacingOther: CGFloat = 1.5
    public var headingBottomSpacing: CGFloat = 0.5
    public var headingBoldMaxLevel: Int = 2

    public var paragraphLineSpacing: CGFloat = 0.3
    public var paragraphTopSpacing: CGFloat = 0.8

    public var blockQuoteLeadingPadding: CGFloat = 14
    public var blockQuoteBarWidth: CGFloat = 3
    public var blockQuoteLineSpacing: CGFloat = 0.3

    public var listItemTopSpacing: CGFloat = 0.25
    public var listMarkerMinWidth: CGFloat = 1.5
    public var listMarkerSpacing: CGFloat = 0.5
    public var unorderedMarkerScale: CGFloat = 0.33

    public var thematicBreakTopSpacing: CGFloat = 1.6
    public var thematicBreakBottomSpacing: CGFloat = 1.6

    public var inlineCodeFontScale: CGFloat = 0.94

    public init() {}
  }
}

extension EnvironmentValues {
  @usableFromInline
  @Entry var proseStyle: StructuredText.ProseStyle? = nil
}
