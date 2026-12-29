import SwiftUI

// MARK: - Overview
//
// BlockVStack arranges blocks vertically with CSS-style margin collapsing behavior. Adjacent
// blocks' top and bottom spacing collapses by taking the maximum value rather than summing,
// matching how CSS margins work.
//
// List items can override block spacing with environment-driven list item spacing for consistent
// spacing within lists regardless of individual block preferences.

extension StructuredText {
  struct BlockVStack<Content: View>: View {
    @Environment(\.multilineTextAlignment) private var textAlignment
    @Environment(\.structuredTextFragment) private var fragment

    private let content: Content
    private let isRoot: Bool

    init(isRoot: Bool = false, @ViewBuilder content: () -> Content) {
      self.isRoot = isRoot
      self.content = content()
    }

    var body: some View {
      Group(subviews: content) { children in
        BlockVStackLayout(textAlignment: textAlignment) {
          ForEach(children) { child in
            // RemoteFiles: only a document shown as a fragment of a longer one reports the spacing
            // of its outer blocks; see `StructuredText.EdgeSpacingKey`.
            BlockLayoutView(
              child,
              edge: isRoot
                ? fragment.map {
                  .init(
                    fragment: $0, isFirst: child.id == children.first?.id,
                    isLast: child.id == children.last?.id)
                } : nil)
          }
        }
      }
    }
  }
}

extension StructuredText {
  /// One piece of a longer document that an app lays out in pieces.
  public struct Fragment: Hashable, Sendable {
    /// The fragment begins between two items of a list that the fragment before it also shows.
    public var continuesListBefore: Bool
    /// The fragment ends between two items of a list that the fragment after it also shows.
    public var continuesListAfter: Bool

    public init(continuesListBefore: Bool = false, continuesListAfter: Bool = false) {
      self.continuesListBefore = continuesListBefore
      self.continuesListAfter = continuesListAfter
    }
  }

  /// The spacing a fragment's first block asks for above it and its last block below it, which
  /// nothing inside the fragment applies. A container can collapse them between neighbouring
  /// fragments as the spacing between two blocks of one document collapses: the larger wins.
  ///
  /// Reported only inside ``TextualNamespace/structuredTextFragment(_:)``.
  public struct EdgeSpacingKey: PreferenceKey {
    public static let defaultValue = BlockSpacing()

    public static func reduce(value: inout BlockSpacing, nextValue: () -> BlockSpacing) {
      let next = nextValue()
      value = BlockSpacing(top: value.top ?? next.top, bottom: next.bottom ?? value.bottom)
    }
  }

  fileprivate struct FragmentEdge {
    let fragment: Fragment
    let isFirst: Bool
    let isLast: Bool
  }

  fileprivate struct EdgeSpacingReport: ViewModifier {
    @Environment(\.listItemSpacing) private var listItemSpacing
    @Environment(\.textEnvironment) private var textEnvironment

    let edge: FragmentEdge
    let blockSpacing: BlockSpacing

    func body(content: Content) -> some View {
      // Blocks inside this one report to their own stacks, not to the fragment's container.
      content.transformPreference(EdgeSpacingKey.self) { value in
        let item = listItemSpacing.resolve(in: textEnvironment)
        value = BlockSpacing(
          top: edge.isFirst ? (edge.fragment.continuesListBefore ? item.top ?? 0 : blockSpacing.top) : nil,
          bottom: edge.isLast ? (edge.fragment.continuesListAfter ? item.bottom ?? 0 : blockSpacing.bottom) : nil)
      }
    }
  }
}

extension EnvironmentValues {
  @Entry var structuredTextFragment: StructuredText.Fragment? = nil
}

extension TextualNamespace where Base: View {
  /// Marks the structured text in this view as one fragment of a longer document, so that it
  /// reports ``StructuredText/EdgeSpacingKey`` to the container that lays the fragments out.
  public func structuredTextFragment(_ fragment: StructuredText.Fragment?) -> some View {
    base.environment(\.structuredTextFragment, fragment)
  }
}

extension StructuredText {
  struct BlockAlignmentKey: LayoutValueKey {
    static let defaultValue: TextAlignment? = nil
  }

  fileprivate struct BlockSpacingReadyKey: LayoutValueKey {
    static let defaultValue = false
  }

  fileprivate struct BlockLayoutView<Content: View>: View {
    @Environment(\.listItemSpacingEnabled) private var listItemSpacingEnabled
    @Environment(\.resolvedListItemSpacing) private var resolvedListItemSpacing

    @State private var blockSpacing = BlockSpacing()
    @State private var hasReportedSpacing = false

    private let content: Content
    private let edge: FragmentEdge?

    init(_ content: Content, edge: FragmentEdge? = nil) {
      self.content = content
      self.edge = edge
    }

    var body: some View {
      // Read the block spacing preference and apply it as a layout value
      let block = content
        .onPreferenceChange(BlockSpacingKey.self) { @MainActor value in
          // Override with the resolved list item spacing if enabled
          blockSpacing = listItemSpacingEnabled ? resolvedListItemSpacing : value
          hasReportedSpacing = true
        }
        .onAppear {
          // Styles that never set BlockSpacingKey may not emit an initial preference change;
          // once frame 1 has appeared, allow BlockVStackLayout to fall back to preferred spacing.
          if !hasReportedSpacing { hasReportedSpacing = true }
        }
        .layoutValue(key: BlockSpacingKey.self, value: blockSpacing)
        .layoutValue(key: BlockSpacingReadyKey.self, value: hasReportedSpacing)
      if let edge {
        block.modifier(EdgeSpacingReport(edge: edge, blockSpacing: blockSpacing))
      } else {
        block
      }
    }
  }

  fileprivate struct BlockVStackLayout: Layout {
    struct Cache {
      let spacings: [CGFloat]
    }

    let textAlignment: TextAlignment

    func makeCache(subviews: Subviews) -> Cache {
      return Cache(
        spacings: subviews.indices.dropLast().map { index in
          let current = subviews[index]
          let next = subviews[index + 1]
          let currentBottom = current[BlockSpacingKey.self].bottom
          let nextTop = next[BlockSpacingKey.self].top

          // Take the maximum block spacing, otherwise the preferred view spacing once reported.
          // Querying `subview.spacing` before the first preference arrives forces CoreText to
          // typeset every block just to compute a spacing that is replaced on the next pass.
          if let explicit = [currentBottom, nextTop].compactMap(\.self).max() {
            return explicit
          }
          guard current[BlockSpacingReadyKey.self] || next[BlockSpacingReadyKey.self] else {
            return 12
          }
          return current.spacing.distance(to: next.spacing, along: .vertical)
        }
      )
    }

    func sizeThatFits(
      proposal: ProposedViewSize,
      subviews: Subviews, cache: inout Cache
    ) -> CGSize {
      if let width = proposal.width, width <= 0 {
        return .zero
      }

      var size = CGSize.zero

      for view in subviews {
        let viewSize = view.sizeThatFits(.init(width: proposal.width, height: nil))
        size.height += viewSize.height
        size.width = max(size.width, viewSize.width)
      }

      size.height += cache.spacings.reduce(0, +)

      return size
    }

    // RemoteFiles: a list marker lines up with the first line of the item's first block. The guide's
    // default value would count a later block with no text baseline, such as a code block, in that line.
    func explicitAlignment(
      of guide: VerticalAlignment,
      in bounds: CGRect,
      proposal: ProposedViewSize,
      subviews: Subviews, cache: inout Cache
    ) -> CGFloat? {
      guard let first = subviews.first else { return nil }
      let dimensions = first.dimensions(in: .init(width: proposal.width, height: nil))
      if guide == .firstTextCenter { return bounds.minY + dimensions[guide] }
      return dimensions[explicit: guide].map { bounds.minY + $0 }
    }

    func placeSubviews(
      in bounds: CGRect,
      proposal: ProposedViewSize,
      subviews: Subviews, cache: inout Cache
    ) {
      var currentY: CGFloat = 0

      for (index, view) in zip(subviews.indices, subviews) {
        let viewProposal = ProposedViewSize(width: proposal.width, height: nil)
        let viewSize = view.sizeThatFits(viewProposal)

        var point = bounds.origin
        let alignment = view[BlockAlignmentKey.self] ?? textAlignment

        switch alignment {
        case .leading:
          break  // do nothing
        case .center:
          point.x += (bounds.width - viewSize.width) / 2
        case .trailing:
          point.x += bounds.width - viewSize.width
        }

        point.y += currentY

        view.place(at: point, proposal: viewProposal)

        currentY += viewSize.height

        if index < subviews.count - 1 {
          currentY += cache.spacings[index]
        }
      }
    }
  }
}

@available(tvOS, unavailable)
@available(watchOS, unavailable)
#Preview {
  @Previewable @State var textAlignment = TextAlignment.leading
  @Previewable @State var blockSpacing: CGFloat = 1

  VStack {
    GroupBox {
      Picker("Text Alignment", selection: $textAlignment) {
        Text("Leading").tag(TextAlignment.leading)
        Text("Center").tag(TextAlignment.center)
        Text("Trailing").tag(TextAlignment.trailing)
      }
      .pickerStyle(.segmented)
      HStack {
        Text("2nd / 3rd Spacing")
        Slider(value: $blockSpacing, in: 0...3)
      }
    }
    Spacer()
    StructuredText.BlockVStack {
      Text(
        """
        Listen to your sister, Morty. To live is to risk it all, otherwise you’re just an inert \
        chunk of randomly assembled molecules drifting wherever the universe blows you.
        """
      )
      .textual.blockSpacing(.fontScaled(bottom: 1))
      Text(
        """
        Listen, Morty, I hate to break it to you but what people call "love" is just a chemical \
        reaction that compels animals to breed. It hits hard, Morty, then it slowly fades, \
        leaving you stranded in a failing marriage. I did it. Your parents are gonna do it. \
        Break the cycle, Morty. Rise above. Focus on science.
        """
      )
      .textual.blockSpacing(.fontScaled(bottom: blockSpacing))
      Text(
        """
        Wow, I really Cronenberged up the whole place, huh Morty? Just a bunch a Cronenbergs \
        walkin' around.
        """
      )
      .textual.blockSpacing(.fontScaled(top: 1, bottom: 1))
    }
    .border(Color.red)
    Spacer()
  }
  .multilineTextAlignment(textAlignment)
  .padding()
}
