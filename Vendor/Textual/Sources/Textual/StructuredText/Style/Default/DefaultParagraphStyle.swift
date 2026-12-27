import SwiftUI

extension StructuredText {
  /// The default paragraph style used by ``StructuredText/DefaultStyle``.
  public struct DefaultParagraphStyle: ParagraphStyle {
    /// Creates the default paragraph style.
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
      configuration.label
        .textual.lineSpacing(.fontScaled(0.23))
        .textual.blockSpacing(.fontScaled(top: 0.8))
    }
  }
}

extension StructuredText.ParagraphStyle where Self == StructuredText.DefaultParagraphStyle {
  /// The default paragraph style.
  public static var `default`: Self {
    .init()
  }
}
