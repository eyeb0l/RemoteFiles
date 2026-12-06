#if TEXTUAL_ENABLE_TEXT_SELECTION
  import SwiftUI

  extension TextLayoutCollection {
    var stringLength: Int {
      var total = 0
      for index in layouts.indices {
        if index > 0, Self.joinsCodeChunks(layouts[index - 1], layouts[index]) {
          total += 1
        }
        total += layouts[index].attributedString.length
      }
      return total
    }

    func attributedText(in range: TextRange) -> NSAttributedString {
      guard !range.isCollapsed else { return NSAttributedString() }

      let attributedText = NSMutableAttributedString()
      let start = range.start.indexPath.layout
      let end = range.end.indexPath.layout

      for layout in start...end {
        if layout > start, Self.joinsCodeChunks(layouts[layout - 1], layouts[layout]) {
          let previous = layouts[layout - 1].attributedString
          let attributes: [NSAttributedString.Key: Any] =
            previous.length > 0
            ? previous.attributes(at: previous.length - 1, effectiveRange: nil)
            : [:]
          attributedText.append(NSAttributedString(string: "\n", attributes: attributes))
        }

        let attributedString = layouts[layout].attributedString

        let lowerBound =
          (layout == start)
          ? localCharacterIndex(at: range.start)
          : 0
        let upperBound =
          (layout == end)
          ? localCharacterIndex(at: range.end)
          : attributedString.length

        if lowerBound < upperBound {
          attributedText.append(
            attributedString.attributedSubstring(
              from: NSRange(lowerBound..<upperBound)
            )
          )
        }
      }

      return attributedText
    }

    static func joinsCodeChunks(_ lhs: any TextLayout, _ rhs: any TextLayout) -> Bool {
      if let left = lhs.codeChunk, let right = rhs.codeChunk {
        return left.blockID == right.blockID && right.chunkIndex == left.chunkIndex + 1
      }
      // TextKit 2 materializes an all-blank chunk of N lines (N-1 input newlines) with N
      // newlines (`length == lines.count`), so it already carries the trailing boundary newline
      // before the next chunk; do not insert a duplicate separator after it.
      if lhs.codeChunk == nil, !lhs.lines.isEmpty, lhs.attributedString.length == lhs.lines.count,
        lhs.attributedString.string.utf8.allSatisfy({ $0 == 0x0A })
      {
        return false
      }
      // Fallback when an all-blank chunk has no non-empty runs carrying CodeChunkAttribute:
      // two layouts with the exact same `.codeBlock` PresentationIntent identity belong to one fence.
      let leftAttr = lhs.attributedString
      let rightAttr = rhs.attributedString
      guard leftAttr.length > 0, rightAttr.length > 0,
        let leftIntent = leftAttr.attribute(.textual.presentationIntent, at: leftAttr.length - 1, effectiveRange: nil) as? PresentationIntent,
        let rightIntent = rightAttr.attribute(.textual.presentationIntent, at: 0, effectiveRange: nil) as? PresentationIntent,
        let leftLeaf = leftIntent.components.first,
        let rightLeaf = rightIntent.components.first,
        leftLeaf.identity == rightLeaf.identity,
        case .codeBlock = leftLeaf.kind
      else {
        return false
      }
      return true
    }
  }

  extension TextLayout {
    @available(macOS 10.0, *)
    @available(iOS, unavailable)
    @available(visionOS, unavailable)
    func wordRange(containing characterIndex: Int) -> NSRange? {
      #if os(macOS)
        guard
          NSRange(location: 0, length: attributedString.length)
            .contains(characterIndex)
        else {
          return nil
        }
        return attributedString.doubleClick(at: characterIndex)
      #else
        nil
      #endif
    }
  }

  extension NSAttributedString {
    @available(macOS 10.0, *)
    @available(iOS, unavailable)
    @available(visionOS, unavailable)
    func nextWord(from characterIndex: Int) -> Int {
      #if os(macOS)
        nextWord(from: characterIndex, forward: true)
      #else
        0
      #endif
    }

    @available(macOS 10.0, *)
    @available(iOS, unavailable)
    @available(visionOS, unavailable)
    func previousWord(from characterIndex: Int) -> Int {
      #if os(macOS)
        nextWord(from: characterIndex, forward: false)
      #else
        0
      #endif
    }
  }
#endif
