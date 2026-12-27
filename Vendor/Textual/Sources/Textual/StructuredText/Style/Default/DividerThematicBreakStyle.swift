import SwiftUI

extension StructuredText {
  /// A thematic break style that renders a `Divider`.
  public struct DividerThematicBreakStyle: ThematicBreakStyle {
    /// Creates a divider thematic break style.
    public init() {}

    public func makeBody(configuration _: Configuration) -> some View {
      Divider()
        .frame(minHeight: 1)
        .overlay(DynamicColor.grid)
        .textual.blockSpacing(.fontScaled(top: 1.6, bottom: 1.6))
    }
  }
}

extension StructuredText.ThematicBreakStyle where Self == StructuredText.DividerThematicBreakStyle {
  /// A thematic break style that uses a `Divider`.
  public static var divider: Self {
    .init()
  }
}
