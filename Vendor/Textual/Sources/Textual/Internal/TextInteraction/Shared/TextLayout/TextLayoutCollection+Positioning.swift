#if TEXTUAL_ENABLE_TEXT_SELECTION
  import SwiftUI

  extension TextLayoutCollection {
    var startPosition: TextPosition {
      TextPosition(
        indexPath: .init(runSlice: 0, run: 0, line: 0, layout: 0),
        affinity: layouts.count > 0 ? .downstream : .upstream
      )
    }

    var endPosition: TextPosition {
      guard
        let layout = layouts.last,
        let line = layout.lines.last,
        let run = line.runs.last
      else {
        return startPosition
      }
      return TextPosition(
        indexPath: .init(
          runSlice: run.slices.endIndex - 1,
          run: line.runs.endIndex - 1,
          line: layout.lines.endIndex - 1,
          layout: layouts.endIndex - 1
        ),
        affinity: .upstream
      )
    }

    func position(from position: TextPosition, offset: Int) -> TextPosition? {
      let from = characterIndex(at: position)
      let target = from + offset

      guard (0...stringLength).contains(target) else {
        return nil
      }

      // Map target to layout and local character index

      var localTarget = target
      var layout = 0

      while layout < layouts.count {
        let length = layouts[layout].attributedString.length

        guard localTarget > length else {
          break
        }

        localTarget -= length
        if layout + 1 < layouts.count, Self.joinsCodeChunks(layouts[layout], layouts[layout + 1]) {
          localTarget -= 1
        }
        layout += 1
      }

      guard layout < layouts.count else {
        return endPosition
      }

      return self.position(at: layout, localCharacterIndex: localTarget)
    }

    func characterIndex(at position: TextPosition) -> Int {
      var base = 0
      for index in 0..<position.indexPath.layout {
        base += layouts[index].attributedString.length
        if index + 1 < layouts.count, Self.joinsCodeChunks(layouts[index], layouts[index + 1]) {
          base += 1
        }
      }
      return base + localCharacterIndex(at: position)
    }

    func localCharacterIndex(at position: TextPosition) -> Int {
      let range = localCharacterRange(at: position.indexPath)
      switch position.affinity {
      case .downstream: return range.lowerBound
      case .upstream: return range.upperBound
      }
    }

    func localCharacterRange(at indexPath: IndexPath) -> Range<Int> {
      let line = layouts[indexPath.layout].lines[indexPath.line]
      return line.runs[indexPath.run]
        .slices[indexPath.runSlice]
        .characterRange
    }

    func layoutDirection(at indexPath: IndexPath) -> LayoutDirection {
      let line = layouts[indexPath.layout].lines[indexPath.line]
      return line.runs[indexPath.run].layoutDirection
    }

    func position(at layoutIndex: Int, localCharacterIndex: Int) -> TextPosition? {
      guard localCharacterIndex > 0 else {
        return TextPosition(
          indexPath: .init(layout: layoutIndex),
          affinity: .downstream
        )
      }

      let layout = layouts[layoutIndex]
      let stringLength = layout.attributedString.length

      guard localCharacterIndex <= stringLength else {
        if let line = layout.lines.last, let run = line.runs.last {
          return TextPosition(
            indexPath: .init(
              runSlice: run.slices.endIndex - 1,
              run: line.runs.endIndex - 1,
              line: layout.lines.endIndex - 1,
              layout: layoutIndex
            ),
            affinity: .upstream
          )
        } else {
          return TextPosition(
            indexPath: .init(runSlice: 0, run: 0, line: 0, layout: layoutIndex),
            affinity: .upstream
          )
        }
      }

      for (i, line) in zip(layout.lines.indices, layout.lines) {
        for (j, run) in zip(line.runs.indices, line.runs) {
          for (k, slice) in zip(run.slices.indices, run.slices) {
            if slice.characterRange.contains(localCharacterIndex) {
              return TextPosition(
                indexPath: .init(
                  runSlice: k,
                  run: j,
                  line: i,
                  layout: layoutIndex
                ),
                affinity: .downstream
              )
            } else if slice.characterRange.upperBound == localCharacterIndex {
              return TextPosition(
                indexPath: .init(
                  runSlice: k,
                  run: j,
                  line: i,
                  layout: layoutIndex
                ),
                affinity: .upstream
              )
            }
          }
        }
      }

      return nil
    }

    func reconcileRange(_ range: TextRange, from other: any TextLayoutCollection) -> TextRange? {
      let sameCount = layouts.count == other.layouts.count
      let hasChunkMatch =
        other.layouts.indices.contains(range.start.indexPath.layout)
        && other.layouts.indices.contains(range.end.indexPath.layout)
        && Self.codeBlockID(of: other.layouts[range.start.indexPath.layout]) != nil
        && Self.codeBlockID(of: other.layouts[range.end.indexPath.layout]) != nil
      guard
        sameCount || hasChunkMatch,
        let start = reconcilePosition(range.start, from: other),
        let end = reconcilePosition(range.end, from: other)
      else {
        return nil
      }

      return TextRange(start: start, end: end)
    }

    @available(macOS 10.0, *)
    @available(iOS, unavailable)
    @available(visionOS, unavailable)
    func nextWord(from position: TextPosition) -> TextPosition? {
      guard layouts.indices.contains(position.indexPath.layout) else {
        return nil
      }
      let layout = layouts[position.indexPath.layout]
      let characterIndex = localCharacterIndex(at: position)
      let nextCharacterIndex = layout.attributedString.nextWord(from: characterIndex)

      if nextCharacterIndex >= layout.attributedString.length {
        // try next layout
        guard position.indexPath.layout + 1 < layouts.endIndex else {
          return endPosition
        }

        return self.position(
          at: position.indexPath.layout + 1,
          localCharacterIndex: 0
        )
      }

      return self.position(
        at: position.indexPath.layout,
        localCharacterIndex: nextCharacterIndex
      )
    }

    @available(macOS 10.0, *)
    @available(iOS, unavailable)
    @available(visionOS, unavailable)
    func previousWord(from position: TextPosition) -> TextPosition? {
      guard layouts.indices.contains(position.indexPath.layout) else {
        return nil
      }
      let layout = layouts[position.indexPath.layout]
      let characterIndex = localCharacterIndex(at: position)
      let previousCharacterIndex = layout.attributedString.previousWord(from: characterIndex)

      if previousCharacterIndex == 0 && characterIndex == 0 {
        // Try previous layout
        guard position.indexPath.layout > 0 else {
          return startPosition
        }

        let previousLayout = layouts[position.indexPath.layout - 1]

        guard
          let position = self.position(
            at: position.indexPath.layout - 1,
            localCharacterIndex: previousLayout.attributedString.length - 1
          )
        else {
          return nil
        }

        return previousWord(from: position)
      }

      return self.position(
        at: position.indexPath.layout,
        localCharacterIndex: previousCharacterIndex
      )
    }

    func blockStart(for position: TextPosition) -> TextPosition? {
      guard layouts.indices.contains(position.indexPath.layout) else {
        return nil
      }

      let start = TextPosition(
        indexPath: .init(layout: position.indexPath.layout),
        affinity: .downstream
      )

      // if we are already at the start, move to the previous block
      if position == start, position.indexPath.layout > 0 {
        return TextPosition(
          indexPath: .init(layout: position.indexPath.layout - 1),
          affinity: .downstream
        )
      }

      return start
    }

    func blockEnd(for position: TextPosition) -> TextPosition? {
      guard layouts.indices.contains(position.indexPath.layout) else {
        return nil
      }

      let layout = layouts[position.indexPath.layout]

      guard
        let line = layout.lines.last,
        let run = line.runs.last
      else {
        return nil
      }

      let end = TextPosition(
        indexPath: .init(
          runSlice: run.slices.endIndex - 1,
          run: line.runs.endIndex - 1,
          line: layout.lines.endIndex - 1,
          layout: position.indexPath.layout
        ),
        affinity: .upstream
      )

      // if we are already at the end, move to the next block
      if position == end, position.indexPath.layout + 1 < layouts.endIndex {
        let layout = layouts[position.indexPath.layout + 1]

        guard
          let line = layout.lines.last,
          let run = line.runs.last
        else {
          return nil
        }

        return TextPosition(
          indexPath: .init(
            runSlice: run.slices.endIndex - 1,
            run: line.runs.endIndex - 1,
            line: layout.lines.endIndex - 1,
            layout: position.indexPath.layout + 1
          ),
          affinity: .upstream
        )
      }

      return end
    }
  }

  extension TextLayoutCollection {
    fileprivate static func codeBlockID(of layout: any TextLayout) -> Int? {
      if let chunk = layout.codeChunk { return chunk.blockID }
      let attr = layout.attributedString
      guard attr.length > 0,
        let intent = attr.attribute(.textual.presentationIntent, at: 0, effectiveRange: nil)
          as? PresentationIntent,
        let leaf = intent.components.first,
        case .codeBlock = leaf.kind
      else { return nil }
      return leaf.identity
    }

    fileprivate func reconcilePosition(
      _ position: TextPosition,
      from other: any TextLayoutCollection
    ) -> TextPosition? {
      let sourceIndex = position.indexPath.layout
      let targetLayout: Int
      if other.layouts.indices.contains(sourceIndex),
        let chunk = other.layouts[sourceIndex].codeChunk
      {
        guard let matched = layouts.firstIndex(where: { $0.codeChunk == chunk }) else {
          return nil
        }
        targetLayout = matched
      } else if other.layouts.indices.contains(sourceIndex),
        let blockID = Self.codeBlockID(of: other.layouts[sourceIndex])
      {
        // All-blank code chunk has no glyph runs carrying CodeChunkAttribute; infer its target
        // layout from the nearest sibling chunk of the same code block.
        if let siblingIndex = other.layouts.indices.min(by: { lhs, rhs in
          let lhsValid = other.layouts[lhs].codeChunk?.blockID == blockID
          let rhsValid = other.layouts[rhs].codeChunk?.blockID == blockID
          if lhsValid != rhsValid { return lhsValid }
          return abs(lhs - sourceIndex) < abs(rhs - sourceIndex)
        }),
          let siblingChunk = other.layouts[siblingIndex].codeChunk,
          siblingChunk.blockID == blockID,
          let matchedSibling = layouts.firstIndex(where: { $0.codeChunk == siblingChunk })
        {
          let inferred = matchedSibling + (sourceIndex - siblingIndex)
          guard layouts.indices.contains(inferred),
            Self.codeBlockID(of: layouts[inferred]) == blockID
          else { return nil }
          targetLayout = inferred
        } else if layouts.indices.contains(sourceIndex),
          Self.codeBlockID(of: layouts[sourceIndex]) == blockID
        {
          targetLayout = sourceIndex
        } else {
          return nil
        }
      } else {
        targetLayout = sourceIndex
      }
      return self.position(
        at: targetLayout,
        localCharacterIndex: other.localCharacterIndex(at: position)
      )
    }
  }
#endif
