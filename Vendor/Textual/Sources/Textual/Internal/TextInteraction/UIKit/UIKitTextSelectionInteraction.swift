#if TEXTUAL_ENABLE_TEXT_SELECTION && canImport(UIKit)
  import SwiftUI

  // MARK: - Overview
  //
  // `UIKitTextSelectionInteraction` presents the platform-specific text selection overlay for iOS.
  //
  // The modifier receives a `TextSelectionModel` from `TextSelectionInteraction` and overlays
  // `UIKitTextInteractionOverlay`, which wraps a `UIView` that handles selection gestures and
  // integrates with system edit actions (copy/share). SwiftUI continues to render the text while
  // UIKit manages the selection interaction.

  typealias PlatformTextSelectionInteraction = UIKitTextSelectionInteraction

  struct UIKitTextSelectionInteraction: ViewModifier {
    private let model: TextSelectionModel
    private let coordinator: TextSelectionCoordinator?
    private let mixesProse: Bool
    @State private var overflowFrames: [CGRect] = []

    init(model: TextSelectionModel, coordinator: TextSelectionCoordinator?, mixesProse: Bool) {
      self.model = model
      self.mixesProse = mixesProse
      self.coordinator = coordinator
    }

    func body(content: Content) -> some View {
      content
        .onPreferenceChange(OverflowFrameKey.self) { @MainActor frames in
          overflowFrames = frames
        }
        .overlayTextLayoutCollection(mixesProse: mixesProse) { layoutCollection in
          UIKitTextInteractionOverlay(model: model, layoutCollection: layoutCollection,
                                      coordinator: coordinator, overflowFrames: overflowFrames)
            .accessibilityHidden(true)
        }
    }
  }
#endif
