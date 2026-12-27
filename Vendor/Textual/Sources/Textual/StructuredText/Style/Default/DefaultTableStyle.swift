import SwiftUI

extension StructuredText {
  /// The default table style used by ``StructuredText/DefaultStyle``.
  public struct DefaultTableStyle: TableStyle {
    private static let borderWidth: CGFloat = 1

    /// Creates the default table style.
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
      configuration.label
        .textual.tableCellSpacing(horizontal: Self.borderWidth, vertical: Self.borderWidth)
        .textual.blockSpacing(.fontScaled(top: 1.6, bottom: 1.6))
        .textual.tableOverlay { layout in
          Canvas { context, _ in
            for divider in layout.dividers() {
              context.fill(
                Path(divider),
                with: .style(DynamicColor.grayTertiary)
              )
            }
          }
        }
        .padding(Self.borderWidth)
    }
  }
}

extension StructuredText.TableStyle where Self == StructuredText.DefaultTableStyle {
  /// The default table style.
  public static var `default`: Self {
    .init()
  }
}
