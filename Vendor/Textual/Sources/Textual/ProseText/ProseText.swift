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
    #if TEXTUAL_ENABLE_TEXT_SELECTION
      @Environment(\.textSelection) private var textSelection
    #endif

    @State private var hasActiveSelection = false

    private let document: AttributedString
    private let style: StructuredText.ProseStyle

    init(_ document: AttributedString, style: StructuredText.ProseStyle) {
      self.document = document
      self.style = style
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
    private var resolvedEdgeSpacing: StructuredText.BlockSpacing {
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
      let selectionEnabled: Bool = {
        #if TEXTUAL_ENABLE_TEXT_SELECTION
          return textSelection.allowsSelection
        #else
          return false
        #endif
      }()

      ProseTextRepresentable(
        document: document,
        style: style,
        traits: traits,
        fragment: fragment,
        openURL: openURL,
        selectionEnabled: selectionEnabled,
        selectionGroup: selectionGroup,
        revealID: navigationRevealID,
        revealCoordinator: navigationRevealCoordinator,
        geometryCache: overflowViewport?.cache,
        onSelectionChanged: { active in
          if hasActiveSelection != active {
            hasActiveSelection = active
          }
        }
      )
      .preference(key: StructuredText.EdgeSpacingKey.self, value: resolvedEdgeSpacing)
      .preference(key: StructuredText.SelectionKey.self, value: fragment != nil && hasActiveSelection)
    }
  }

  private struct ProseTextRepresentable: UIViewRepresentable {
    let document: AttributedString
    let style: StructuredText.ProseStyle
    let traits: ProseTraits
    let fragment: StructuredText.Fragment?
    let openURL: OpenURLAction
    let selectionEnabled: Bool
    let selectionGroup: StructuredText.SelectionGroup?
    let revealID: UUID?
    let revealCoordinator: NavigationRevealCoordinator?
    let geometryCache: OverflowGeometryCache?
    let onSelectionChanged: (Bool) -> Void

    @MainActor
    final class Coordinator {
      struct Inputs {
        let document: AttributedString
        let style: StructuredText.ProseStyle
        let traits: ProseTraits
        let fragment: StructuredText.Fragment?
        let openURL: OpenURLAction
        let selectionEnabled: Bool
        let selectionGroup: StructuredText.SelectionGroup?
        let revealID: UUID?
        let revealCoordinator: NavigationRevealCoordinator?
        let geometryCache: OverflowGeometryCache?
        let onSelectionChanged: (Bool) -> Void
      }

      var inputs: Inputs?
      var lastWidthBits: UInt64 = 0
      var lastScalarCount: Int = -1
      var lastDocument: AttributedString?
      var lastStyle: StructuredText.ProseStyle?
      var lastTraits: ProseTraits?
      var lastFragment: StructuredText.Fragment?
      var lastLayout: ProseLayout?

      func resolvedLayout(
        document: AttributedString,
        normalizedWidth: CGFloat,
        style: StructuredText.ProseStyle,
        traits: ProseTraits,
        fragment: StructuredText.Fragment?
      ) -> ProseLayout {
        let widthBits = Double(normalizedWidth).bitPattern
        let scalarCount = document.unicodeScalars.count
        if let lastLayout,
          lastWidthBits == widthBits,
          lastScalarCount == scalarCount,
          lastStyle == style,
          lastTraits == traits,
          lastFragment == fragment,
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
          traits: traits,
          fragment: fragment
        )
        self.lastWidthBits = widthBits
        self.lastScalarCount = scalarCount
        self.lastDocument = document
        self.lastStyle = style
        self.lastTraits = traits
        self.lastFragment = fragment
        self.lastLayout = layout
        return layout
      }

      func applyIfPossible(to uiView: ProsePieceView, width: CGFloat) {
        guard let inputs,
          let normalized = ProseLayoutEngine.normalizedWidth(width, displayScale: inputs.traits.displayScale)
        else { return }
        let layout = resolvedLayout(
          document: inputs.document,
          normalizedWidth: normalized,
          style: inputs.style,
          traits: inputs.traits,
          fragment: inputs.fragment
        )
        uiView.apply(
          layout: layout,
          traits: inputs.traits,
          openURL: inputs.openURL,
          selectionEnabled: inputs.selectionEnabled,
          selectionGroup: inputs.selectionGroup,
          revealID: inputs.revealID,
          revealCoordinator: inputs.revealCoordinator,
          geometryCache: inputs.geometryCache,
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
      let layout = context.coordinator.resolvedLayout(
        document: document,
        normalizedWidth: width,
        style: style,
        traits: traits,
        fragment: fragment
      )
      if uiView.layout !== layout {
        context.coordinator.inputs = currentInputs()
        context.coordinator.applyIfPossible(to: uiView, width: width)
      }
      return CGSize(width: width, height: layout.size.height)
    }

    func updateUIView(_ uiView: ProsePieceView, context: Context) {
      context.coordinator.inputs = currentInputs()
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

    private func currentInputs() -> Coordinator.Inputs {
      Coordinator.Inputs(
        document: document,
        style: style,
        traits: traits,
        fragment: fragment,
        openURL: openURL,
        selectionEnabled: selectionEnabled,
        selectionGroup: selectionGroup,
        revealID: revealID,
        revealCoordinator: revealCoordinator,
        geometryCache: geometryCache,
        onSelectionChanged: onSelectionChanged
      )
    }
  }
#endif
