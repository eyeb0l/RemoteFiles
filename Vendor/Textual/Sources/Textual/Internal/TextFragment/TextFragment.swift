import SwiftUI

// MARK: - Overview
//
// TextFragment renders attributed content as SwiftUI.Text with support for inline
// attachments, links, and selection. It uses a TextBuilder to construct and cache
// Text values, minimizing rebuilds during resize by keying on attachment sizes.
//
// Attachments are represented as placeholder images tagged with AttachmentAttribute. The
// actual attachment views are rendered in an overlay using the resolved Text.Layout
// geometry. Three modifiers are applied at the fragment level:
//
// - TextSelectionBackground renders selection highlights on macOS
// - AttachmentOverlay draws attachments at their run locations with selection-aware dimming
// - TextLinkInteraction handles tap gestures on links
//
// These overlays use backgroundPreferenceValue and overlayPreferenceValue to access
// Text.Layout and render in fragment-local coordinates. Fragment-level overlays enable
// coordinate space isolation and keep scrollable regions interactive.
//
// An ancestor view must define a named coordinate space (.textContainer) for the text
// container. TextFragment uses onGeometryChange to observe the container size and rebuild
// Text when attachment sizes need to change.
//
// TextFragment is used by InlineText and StructuredText (via BlockContent) to render
// attributed content with inline attachments, links, and selection.

struct TextFragment<Content: AttributedStringProtocol>: View {
  @Environment(\.overflowReadinessTracking) private var overflowReadinessTracking
  @Environment(\.textEnvironment) private var textEnvironment
  @State private var builders = Builders()

  private let content: Content
  private let codeChunk: CodeChunkAttribute?

  init(_ content: Content, codeChunk: CodeChunkAttribute? = nil) {
    self.content = content
    self.codeChunk = codeChunk
  }

  var body: some View {
    // The builder is made here rather than after a first, empty layout.
    let builder = builders.builder(for: content, environment: textEnvironment)
    let attachments = builder.attachments
    let readiness = overflowReadinessTracking
      ? OverflowContentReadiness(ready: true) : OverflowContentReadiness()
    let baseText =
      if let codeChunk {
        builder.text
          .customAttribute(TextFragmentAttribute())
          .customAttribute(codeChunk)
      } else {
        builder.text
          .customAttribute(TextFragmentAttribute())
      }
    baseText
      .transformPreference(OverflowContentReadyKey.self) { $0.merge(readiness) }
      .modifier(AttachmentSizing(isNeeded: !attachments.isEmpty) { size in
        builder.sizeChanged(size, environment: textEnvironment)
      })
      .modifier(TextSelectionBackground())
      .modifier(AttachmentOverlay(attachments: attachments))
      .modifier(TextLinkInteraction(hasLinks: builder.hasLinks))
      .modifier(NavigationTargetOverlay(hasNavigationTarget: builder.hasNavigationTarget))
  }
}

/// Tells a fragment the size of its container, which only the attachments in it are sized by.
private struct AttachmentSizing: ViewModifier {
  let isNeeded: Bool
  let action: (CGSize) -> Void

  func body(content: Content) -> some View {
    if isNeeded {
      content.onGeometryChange(for: CGSize?.self, of: \.textContainerSize) { size in
        if let size { action(size) }
      }
    } else {
      content
    }
  }
}

struct TextFragmentAttribute: TextAttribute {
}

/// Tags a vertical line-chunk of a tall code block so copy/paste restores the logical newline
/// between adjacent chunks of the same block.
struct CodeChunkAttribute: TextAttribute, Equatable {
  let blockID: Int
  let chunkIndex: Int
}

extension Text.Layout {
  var isTextFragment: Bool {
    for line in self {
      if let first = line.first {
        return first[TextFragmentAttribute.self] != nil
      }
    }
    #if TEXTUAL_ENABLE_TEXT_SELECTION
      // An all-blank code chunk has empty lines with no glyph runs, so SwiftUI
      // never attaches TextFragmentAttribute to a Run; recognize it via its
      // line fragment's `.codeBlock` presentation intent.
      if let attr = self.first?.lineFragment?.attributedString,
        attr.length > 0,
        let intent = attr.attribute(.textual.presentationIntent, at: 0, effectiveRange: nil)
          as? PresentationIntent,
        case .codeBlock = intent.components.first?.kind
      {
        return true
      }
    #endif
    return false
  }

  var codeChunk: CodeChunkAttribute? {
    for line in self {
      if let first = line.first {
        return first[CodeChunkAttribute.self]
      }
    }
    return nil
  }
}

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace {
  static var textContainer: NamedCoordinateSpace {
    .named("textContainer")
  }
}

extension GeometryProxy {
  fileprivate var textContainerSize: CGSize? {
    bounds(of: .textContainer)?.size
  }
}
