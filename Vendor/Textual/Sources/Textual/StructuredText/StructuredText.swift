import SwiftUI

/// A view that displays a prepared document: paragraphs, headings, lists, block quotes, code blocks
/// and tables, laid out from the presentation intents of an `AttributedString`.
///
/// It loads nothing. A run with an image URL shows its text.
///
/// Links go through SwiftUI's `openURL` environment. `.lineLimit()` is disabled, because per-block
/// truncation would break the document's layout. Styles are set through ``TextualNamespace``.
public struct StructuredText: View {
  #if os(iOS)
    @Environment(\.proseStyle) private var proseStyle
    @Environment(\.textSelection) private var textSelection
  #endif

  private let document: AttributedString

  /// Changes to characters or attributes update the retained rendering subtree directly, without an
  /// intermediate empty document.
  public init(_ document: AttributedString) {
    self.document = document
  }

  public var body: some View {
    #if os(iOS)
      if let proseStyle, textSelection.allowsSelection, ProseEligibility.canRender(document) {
        ProseText(document, style: proseStyle)
          .coordinateSpace(.textContainer)
      } else if let proseStyle, textSelection.allowsSelection {
        // The prose view draws the text around the blocks it can't.
        MixedContent(document: document, style: proseStyle)
          .modifier(TextSelectionInteraction(mixesProse: true))
          .modifier(TextSelectionCoordination())
          .coordinateSpace(.textContainer)
          .lineLimit(nil)
      } else {
        swiftUIBody
      }
    #else
      swiftUIBody
    #endif
  }

  private var swiftUIBody: some View {
    BlockContent(content: document)
      .modifier(TextSelectionInteraction())
      .modifier(TextSelectionCoordination())
      .coordinateSpace(.textContainer)
      // Disable line limit to avoid per-fragment truncation
      .lineLimit(nil)
  }
}
