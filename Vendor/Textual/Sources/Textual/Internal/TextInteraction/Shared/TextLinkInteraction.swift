import SwiftUI

// MARK: - Overview
//
// `TextLinkInteraction` adds lightweight link tapping to a `Text` fragment.
//
// SwiftUI resolves a `Text.Layout` for each fragment and publishes it through the `Text.LayoutKey`
// preference. This modifier reads the anchored layout, converts tap locations to layout-local
// coordinates, and looks for the first run whose typographic bounds contains the tap. When a run
// has a `url`, the modifier invokes the environment’s `openURL` action.

struct TextLinkInteraction: ViewModifier {
  @Environment(\.openURL) private var openURL
  #if TEXTUAL_ENABLE_TEXT_SELECTION && canImport(UIKit)
    @Environment(\.textSelection) private var textSelection
  #endif

  /// Whether the fragment holds a link. One without has nothing to tap, and gets no overlay.
  let hasLinks: Bool

  private var needsLinkOverlay: Bool {
    #if TEXTUAL_ENABLE_LINKS
      #if TEXTUAL_ENABLE_TEXT_SELECTION && canImport(UIKit)
        // On UIKit when text selection is enabled, UITextInteractionView sits over the content
        // (and inside every Overflow container) and already handles link taps via model.url(for:).
        return hasLinks && !textSelection.allowsSelection
      #else
        return hasLinks
      #endif
    #else
      return false
    #endif
  }

  func body(content: Content) -> some View {
    #if TEXTUAL_ENABLE_LINKS
      if needsLinkOverlay {
        content
          .overlayPreferenceValue(Text.LayoutKey.self) { value in
            if let anchoredLayout = value.first {
              GeometryReader { geometry in
                Color.clear
                  .contentShape(.rect)
                  .gesture(
                    tap(
                      origin: geometry[anchoredLayout.origin],
                      layout: anchoredLayout.layout
                    )
                  )
              }
            }
          }
      } else {
        content
      }
    #else
      content
    #endif
  }

  #if TEXTUAL_ENABLE_LINKS
    private func tap(origin: CGPoint, layout: Text.Layout) -> some Gesture {
      SpatialTapGesture()
        .onEnded { value in
          let localPoint = CGPoint(
            x: value.location.x - origin.x,
            y: value.location.y - origin.y
          )
          let runs = layout.flatMap(\.self)
          let run = runs.first { run in
            run.typographicBounds.rect.contains(localPoint)
          }
          guard let url = run?.url else {
            return
          }
          openURL(url)
        }
    }
  #endif
}
