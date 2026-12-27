import SwiftUI

extension StructuredText {
  /// The default list item style used by ``StructuredText/DefaultStyle``.
  public struct DefaultListItemStyle: ListItemStyle {
    private let markerSpacing: FontScaled<CGFloat>

    /// Creates a list item style with a custom marker spacing.
    ///
    /// - Parameter markerSpacing: The font-relative horizontal spacing between the marker and the item content.
    public init(markerSpacing: FontScaled<CGFloat>) {
      self.markerSpacing = markerSpacing
    }

    public func makeBody(configuration: Configuration) -> some View {
      WithFontScaledValue(markerSpacing) {
        HStack(alignment: .firstTextCenter, spacing: $0) {
          configuration.marker
          configuration.block
        }
      }
    }
  }
}

extension StructuredText.ListItemStyle where Self == StructuredText.DefaultListItemStyle {
  /// The default list item style.
  public static var `default`: Self {
    .init(markerSpacing: .fontScaled(0.5))
  }

  /// The default list item style with a custom marker spacing.
  ///
  /// - Parameter markerSpacing: The font-relative horizontal spacing between the marker and the item content.
  public static func `default`(markerSpacing: FontScaled<CGFloat>) -> Self {
    .init(markerSpacing: markerSpacing)
  }
}
