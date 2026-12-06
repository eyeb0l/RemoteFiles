import SwiftUI

// MARK: - Overview
//
// TextBuilder constructs SwiftUI.Text from attributed content with inline attachments.
// It caches Text values keyed by attachment sizes to avoid unnecessary rebuilds during
// resize. When the container size changes, attachment sizes are recomputed and the cache
// is consulted. If the new sizes hash to the same key, the cached Text is reused.
//
// The cache key is derived from the hash of [AttachmentKey: CGSize]. Since attachment
// sizes often remain constant or repeat during incremental resize (e.g., window resizing),
// this compact key enables effective caching without storing the full proposal or
// attributed string. The cache has a count limit of 10 to prevent unbounded growth.
//
// Runs with attachments are converted to placeholder images sized by the attachment's
// sizeThatFits(_:in:) result. Placeholders are tagged with AttachmentAttribute so overlays
// can identify and render the actual attachment views at the resolved layout positions.

extension TextFragment {
  @MainActor @Observable final class TextBuilder {
    var text: Text

    @ObservationIgnored let attachments: Set<AnyAttachment>
    @ObservationIgnored let hasLinks: Bool
    @ObservationIgnored let hasNavigationTarget: Bool
    @ObservationIgnored private let content: Content
    @ObservationIgnored private let cache: NSCache<KeyBox<[AttachmentKey: CGSize]>, Box<Text>>
    @ObservationIgnored private var sizes: [AttachmentKey: CGSize]

    init(_ content: Content, environment: TextEnvironmentValues) {
      let metadata = content.fragmentMetadata(for: .unspecified, in: environment)

      self.attachments = metadata.attachments
      self.hasLinks = metadata.hasLinks
      self.hasNavigationTarget = metadata.hasNavigationTarget
      self.text = Text(
        attributedString: content,
        attachmentSizes: metadata.attachmentSizes,
        in: environment
      )
      self.content = content
      self.sizes = metadata.attachmentSizes
      self.cache = NSCache()
      self.cache.countLimit = 10

      self.cache.setObject(Box(self.text), forKey: KeyBox(metadata.attachmentSizes))
    }

    func sizeChanged(_ size: CGSize, environment: TextEnvironmentValues) {
      let attachmentSizes = content.attachmentSizes(for: .init(size), in: environment)
      // Unchanged sizes give the same text; setting it again would lay the fragment out again.
      guard attachmentSizes != sizes else { return }
      sizes = attachmentSizes
      let cacheKey = KeyBox(attachmentSizes)

      if let text = cache.object(forKey: cacheKey) {
        self.text = text.wrappedValue
      } else {
        let text = Text(
          attributedString: content,
          attachmentSizes: attachmentSizes,
          in: environment
        )
        cache.setObject(Box(text), forKey: cacheKey)

        self.text = text
      }
    }
  }
}

extension TextFragment {
  /// Keeps the builder for the content being shown, so its text is there for the first layout.
  @MainActor final class Builders {
    private var held: (content: Content, builder: TextBuilder)?

    func builder(for content: Content, environment: TextEnvironmentValues) -> TextBuilder {
      if let held, held.content == content { return held.builder }
      let builder = TextBuilder(content, environment: environment)
      held = (content, builder)
      return builder
    }
  }
}

extension Text {
  fileprivate init(
    attributedString: some AttributedStringProtocol,
    attachmentSizes: [AttachmentKey: CGSize],
    in environment: TextEnvironmentValues
  ) {
    // Coalesce consecutive runs that carry no attachment, link, or navigation target into one
    // Text(AttributedString). Building a separate Text per styled run produced a deep
    // ConcatenatedTextStorage recursion tree (hundreds of frames for syntax-highlighted code).
    var segments: [Text] = []
    var plainRange: Range<AttributedString.Index>?

    func flushPlain() {
      guard let range = plainRange else { return }
      if range.lowerBound == attributedString.startIndex,
        range.upperBound == attributedString.endIndex,
        let full = attributedString as? AttributedString
      {
        segments.append(Text(full))
      } else {
        segments.append(Text(AttributedString(attributedString[range])))
      }
      plainRange = nil
    }

    for run in attributedString.runs {
      let attachment = run.textual.attachment
      let link = run.link
      let navigationTarget = run[TextualNavigationTarget.self]

      var key: AttachmentKey?
      var attachmentSize: CGSize?
      var runEnvironment = environment
      if let attachment {
        runEnvironment.font = run.font ?? environment.font
        let candidate = AttachmentKey(attachment: attachment, font: runEnvironment.font)
        if let size = attachmentSizes[candidate] {
          key = candidate
          attachmentSize = size
        }
      }

      if attachmentSize == nil && link == nil && navigationTarget == nil {
        if let existing = plainRange {
          plainRange = existing.lowerBound..<run.range.upperBound
        } else {
          plainRange = run.range
        }
        continue
      }

      flushPlain()

      var text: Text
      if let key, let size = attachmentSize {
        // Create placeholder
        text = Text(placeholderSize: size)
          .baselineOffset(key.attachment.baselineOffset(in: runEnvironment))
          .customAttribute(
            AttachmentAttribute(
              key.attachment,
              presentationIntent: run.presentationIntent
            )
          )
      } else {
        text = Text(AttributedString(attributedString[run.range]))
      }

      // Add link attribute for TextLinkInteraction
      if let link {
        text = text.customAttribute(LinkAttribute(link))
      }

      if let navigationTarget {
        text = text.customAttribute(NavigationTargetAttribute(id: navigationTarget))
      }

      segments.append(text)
    }

    flushPlain()

    if segments.isEmpty {
      self = Text(verbatim: "")
    } else if segments.count == 1 {
      self = segments[0]
    } else {
      self = Self.balancedJoin(segments[...])
    }
  }

  /// Joins multiple segments as a balanced binary tree so resolution depth is O(log n) rather than O(n).
  private static func balancedJoin(_ slice: ArraySlice<Text>) -> Text {
    if slice.count == 1 {
      return slice[slice.startIndex]
    }
    let mid = slice.startIndex + slice.count / 2
    return balancedJoin(slice[slice.startIndex..<mid]) + balancedJoin(slice[mid..<slice.endIndex])
  }

  private init(placeholderSize size: CGSize) {
    self.init(SwiftUI.Image(size: size) { _ in })
  }
}

private struct FragmentMetadata {
  var attachments: Set<AnyAttachment> = []
  var attachmentSizes: [AttachmentKey: CGSize] = [:]
  var hasLinks = false
  var hasNavigationTarget = false
}

extension AttributedStringProtocol {
  fileprivate func fragmentMetadata(
    for proposal: ProposedViewSize, in environment: TextEnvironmentValues
  ) -> FragmentMetadata {
    var metadata = FragmentMetadata()
    for run in self.runs {
      if run.link != nil {
        metadata.hasLinks = true
      }
      if run[TextualNavigationTarget.self] != nil {
        metadata.hasNavigationTarget = true
      }
      if let attachment = run.textual.attachment {
        metadata.attachments.insert(attachment)
        var runEnvironment = environment
        runEnvironment.font = run.font ?? environment.font
        let key = AttachmentKey(attachment: attachment, font: runEnvironment.font)
        if metadata.attachmentSizes[key] == nil {
          metadata.attachmentSizes[key] = attachment.sizeThatFits(proposal, in: runEnvironment)
        }
      }
    }
    return metadata
  }

  fileprivate func attachmentSizes(
    for proposal: ProposedViewSize, in environment: TextEnvironmentValues
  ) -> [AttachmentKey: CGSize] {
    Dictionary(
      self.runs.compactMap { run in
        guard let attachment = run.textual.attachment else {
          return nil
        }
        var environment = environment
        environment.font = run.font ?? environment.font
        return (
          AttachmentKey(
            attachment: attachment,
            font: environment.font
          ),
          attachment.sizeThatFits(proposal, in: environment)
        )
      },
      uniquingKeysWith: { existing, _ in existing }
    )
  }
}

private struct AttachmentKey: Hashable {
  let attachment: AnyAttachment
  let font: Font?
}
