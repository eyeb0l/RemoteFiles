#if os(iOS)
  import SwiftUI
  import UIKit

  /// SwiftUI wrapper over `ProsePieceView`, rendering an eligible prose-only `AttributedString`
  /// as a single native CoreText leaf view while reporting `StructuredText.EdgeSpacingKey` and
  /// `StructuredText.SelectionKey` identically to `BlockContent` + `TextSelectionCoordination`.
  struct ProseText: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.legibilityWeight) private var legibilityWeight
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openURL) private var openURL
    @Environment(\.structuredTextFragment) private var fragment
    @Environment(\.structuredTextSelectionGroup) private var selectionGroup
    @Environment(\.navigationRevealID) private var navigationRevealID
    @Environment(\.navigationRevealCoordinator) private var navigationRevealCoordinator
    @Environment(\.overflowViewport) private var overflowViewport

    @State private var hasActiveSelection = false
    @State private var resolver = ProseLayoutResolver()

    private let document: AttributedString
    private let style: StructuredText.ProseStyle
    private let isSegment: Bool

    /// - Parameter isSegment: Whether this is one run of the prose in a `MixedContent`, which handles
    ///   selection and links for all of its segments and spaces them apart.
    init(_ document: AttributedString, style: StructuredText.ProseStyle, isSegment: Bool = false) {
      self.document = document
      self.style = style
      self.isSegment = isSegment
    }

    private var traits: ProseTraits {
      ProseTraits(
        dynamicTypeSize: dynamicTypeSize,
        legibilityWeight: legibilityWeight,
        colorScheme: colorScheme,
        colorSchemeContrast: colorSchemeContrast,
        layoutDirection: layoutDirection,
        displayScale: displayScale
      )
    }

    /// Computes outer edge spacing synchronously using the exact same `ProseBlockSpacing` rules
    /// as `ProseLayoutEngine` (zero preference feedback pass).
    private func edgeSpacing(in fragment: StructuredText.Fragment?) -> StructuredText.BlockSpacing {
      guard let fragment else { return .init() }
      let fonts = ProseLayoutEngine.resolvedFonts(for: style, traits: traits)
      return ProseBlockSpacing.edgeSpacing(
        for: document,
        style: style,
        bodySize: fonts.bodySize,
        fragment: fragment
      )
    }

    var body: some View {
      if isSegment {
        let segment = ProseSegment(document: document, style: style, traits: traits, resolver: resolver)
        representable
          .anchorPreference(key: MixedTextKey.self, value: .bounds) { [.prose(segment, bounds: $0)] }
          .preference(key: StructuredText.BlockSpacingKey.self, value: edgeSpacing(in: .init()))
      } else {
        representable
          .preference(key: StructuredText.EdgeSpacingKey.self, value: edgeSpacing(in: fragment))
          .preference(key: StructuredText.SelectionKey.self, value: fragment != nil && hasActiveSelection)
      }
    }

    private var representable: some View {
      ProseTextRepresentable(
        document: document,
        style: style,
        traits: traits,
        openURL: openURL,
        selectionGroup: selectionGroup,
        revealID: navigationRevealID,
        revealCoordinator: navigationRevealCoordinator,
        geometryCache: overflowViewport?.cache,
        isSelectable: !isSegment,
        resolver: resolver,
        onSelectionChanged: { active in
          if hasActiveSelection != active {
            hasActiveSelection = active
          }
        }
      )
    }
  }

  /// Remembers the last layout of one `ProseText`, for its view and, in a `MixedContent`, for the selection over it.
  @MainActor
  final class ProseLayoutResolver {
    private var lastWidthBits: UInt64 = 0
    private var lastScalarCount: Int = -1
    private var lastDocument: AttributedString?
    private var lastStyle: StructuredText.ProseStyle?
    private var lastTraits: ProseTraits?
    private var lastLayout: ProseLayout?

    func layout(
      document: AttributedString,
      normalizedWidth: CGFloat,
      style: StructuredText.ProseStyle,
      traits: ProseTraits
    ) -> ProseLayout {
      let widthBits = Double(normalizedWidth).bitPattern
      let scalarCount = document.unicodeScalars.count
      if let lastLayout,
        lastWidthBits == widthBits,
        lastScalarCount == scalarCount,
        lastStyle == style,
        lastTraits == traits,
        let lastDocument,
        lastDocument == document,
        lastDocument.unicodeScalars.elementsEqual(document.unicodeScalars)
      {
        return lastLayout
      }
      let layout = ProseLayoutCache.shared.layout(
        for: document,
        width: normalizedWidth,
        style: style,
        traits: traits
      )
      self.lastWidthBits = widthBits
      self.lastScalarCount = scalarCount
      self.lastDocument = document
      self.lastStyle = style
      self.lastTraits = traits
      self.lastLayout = layout
      return layout
    }
  }

  private struct ProseTextRepresentable: UIViewRepresentable {
    let document: AttributedString
    let style: StructuredText.ProseStyle
    let traits: ProseTraits
    let openURL: OpenURLAction
    let selectionGroup: StructuredText.SelectionGroup?
    let revealID: UUID?
    let revealCoordinator: NavigationRevealCoordinator?
    let geometryCache: OverflowGeometryCache?
    let isSelectable: Bool
    let resolver: ProseLayoutResolver
    let onSelectionChanged: (Bool) -> Void

    @MainActor
    final class Coordinator {
      var inputs: ProseTextRepresentable?

      func applyIfPossible(to uiView: ProsePieceView, width: CGFloat) {
        guard let inputs,
          let normalized = ProseLayoutEngine.normalizedWidth(width, displayScale: inputs.traits.displayScale)
        else { return }
        let layout = inputs.resolver.layout(
          document: inputs.document,
          normalizedWidth: normalized,
          style: inputs.style,
          traits: inputs.traits
        )
        uiView.apply(
          layout: layout,
          traits: inputs.traits,
          openURL: inputs.openURL,
          selectionGroup: inputs.selectionGroup,
          revealID: inputs.revealID,
          revealCoordinator: inputs.revealCoordinator,
          geometryCache: inputs.geometryCache,
          isSelectable: inputs.isSelectable,
          onSelectionChanged: inputs.onSelectionChanged
        )
      }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ProsePieceView {
      let view = ProsePieceView()
      let coordinator = context.coordinator
      view.onBoundsWidthChanged = { [weak view, weak coordinator] width in
        guard let view, let coordinator else { return }
        coordinator.applyIfPossible(to: view, width: width)
      }
      return view
    }

    func sizeThatFits(
      _ proposal: ProposedViewSize,
      uiView: ProsePieceView,
      context: Context
    ) -> CGSize? {
      let rawWidth = proposal.width ?? uiView.bounds.width
      guard let width = ProseLayoutEngine.normalizedWidth(rawWidth, displayScale: traits.displayScale) else {
        return nil
      }
      let layout = resolver.layout(
        document: document,
        normalizedWidth: width,
        style: style,
        traits: traits
      )
      if uiView.layout !== layout {
        context.coordinator.inputs = self
        context.coordinator.applyIfPossible(to: uiView, width: width)
      }
      return CGSize(width: width, height: layout.size.height)
    }

    func updateUIView(_ uiView: ProsePieceView, context: Context) {
      context.coordinator.inputs = self
      let width = uiView.bounds.width > 0 ? uiView.bounds.width : (uiView.layout?.width ?? 0)
      if ProseLayoutEngine.normalizedWidth(width, displayScale: traits.displayScale) != nil {
        context.coordinator.applyIfPossible(to: uiView, width: width)
      }
      if uiView.superview != nil {
        uiView.updateVisibleStrips()
      }
    }

    static func dismantleUIView(_ uiView: ProsePieceView, coordinator: Coordinator) {
      uiView.onBoundsWidthChanged = nil
      uiView.tearDown()
    }
  }
#endif
