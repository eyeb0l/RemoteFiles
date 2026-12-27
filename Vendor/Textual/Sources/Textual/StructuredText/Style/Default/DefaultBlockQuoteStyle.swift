import SwiftUI

extension StructuredText {
  /// The default block quote style used by ``StructuredText/DefaultStyle``.
  public struct DefaultBlockQuoteStyle: BlockQuoteStyle {
    private let backgroundColor: DynamicColor
    private let borderColor: DynamicColor

    /// Creates a block quote style with a background and a leading border.
    public init(backgroundColor: DynamicColor, borderColor: DynamicColor) {
      self.backgroundColor = backgroundColor
      self.borderColor = borderColor
    }

    public func makeBody(configuration: Configuration) -> some View {
      configuration.label
        .frame(maxWidth: .infinity, alignment: .leading)
        .textual.lineSpacing(.fontScaled(0.471))
        .textual.padding(.fontScaled(0.941))
        .background {
          ZStack(alignment: .leading) {
            Rectangle()
              .fill(backgroundColor)
            Rectangle()
              .fill(borderColor)
              .frame(width: 6, alignment: .leading)
          }
          .clipShape(RoundedRectangle(cornerRadius: 4))
        }
    }
  }
}

extension StructuredText.BlockQuoteStyle where Self == StructuredText.DefaultBlockQuoteStyle {
  /// The default block quote style.
  public static var `default`: Self {
    .init(backgroundColor: .asideBackground, borderColor: .asideBorder)
  }
}
