#if TEXTUAL_ENABLE_TEXT_SELECTION
  import SwiftUI

  extension TextLayoutCollection {
    var hasText: Bool {
      layouts.contains { $0.attributedString.length > 0 }
    }

    var stringLength: Int {
      var total = 0
      for index in layouts.indices {
        if joinsCodeChunk(before: index) {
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
        if layout > start, joinsCodeChunk(before: layout) {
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

    /// Whether a synthetic `\n` separator is needed immediately before `layouts[index]`.
    func joinsCodeChunk(before index: Int) -> Bool {
      guard index > 0, index < layouts.count else { return false }
      let lhs = layouts[index - 1]
      let rhs = layouts[index]
      if let left = lhs.codeChunk, let right = rhs.codeChunk {
        return left.blockID == right.blockID && right.chunkIndex == left.chunkIndex + 1
      }
      guard let leftBlockID = Self.codeBlockID(of: lhs),
        Self.codeBlockID(of: rhs) == leftBlockID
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
