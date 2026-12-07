#if os(iOS)
  import CoreText
  import SwiftUI
  import UIKit

  /// Shared per-`UIScrollView` viewport observer so any number of mounted `ProsePieceView`s share
  /// a single `contentOffset` + `bounds` KVO subscription and coalesce strip updates across scroll
  /// travel (every 64 pt, well inside the 1-screen strip buffer).
  @MainActor
  private final class ProseScrollViewportObserver {
    private static var observers = NSMapTable<UIScrollView, ProseScrollViewportObserver>.weakToStrongObjects()

    private weak var scrollView: UIScrollView?
    private var offsetObservation: NSKeyValueObservation?
    private var boundsObservation: NSKeyValueObservation?
    private var contentSizeObservation: NSKeyValueObservation?
    private var views = NSHashTable<ProsePieceView>.weakObjects()
    private var lastOffsetY: CGFloat = -.greatestFiniteMagnitude
    private var lastBoundsHeight: CGFloat = 0
    private var lastContentHeight: CGFloat = 0

    static func observer(for scrollView: UIScrollView) -> ProseScrollViewportObserver {
      if let existing = observers.object(forKey: scrollView) {
        return existing
      }
      let created = ProseScrollViewportObserver(scrollView: scrollView)
      observers.setObject(created, forKey: scrollView)
      return created
    }

    private init(scrollView: UIScrollView) {
      self.scrollView = scrollView
      self.lastOffsetY = scrollView.contentOffset.y
      self.lastBoundsHeight = scrollView.bounds.height
      self.lastContentHeight = scrollView.contentSize.height

      offsetObservation = scrollView.observe(\.contentOffset) { [weak self] scroll, _ in
        MainActor.assumeIsolated {
          self?.handleOffsetChange(scroll.contentOffset.y)
        }
      }
      boundsObservation = scrollView.observe(\.bounds) { [weak self] scroll, _ in
        MainActor.assumeIsolated {
          self?.handleBoundsHeightChange(scroll.bounds.height)
        }
      }
      contentSizeObservation = scrollView.observe(\.contentSize) { [weak self] scroll, _ in
        MainActor.assumeIsolated {
          self?.handleContentHeightChange(scroll.contentSize.height)
        }
      }
    }

    deinit {
      offsetObservation?.invalidate()
      boundsObservation?.invalidate()
      contentSizeObservation?.invalidate()
    }

    func register(_ view: ProsePieceView) {
      views.add(view)
    }

    func unregister(_ view: ProsePieceView) {
      views.remove(view)
      if views.count == 0, let scrollView {
        offsetObservation?.invalidate()
        offsetObservation = nil
        boundsObservation?.invalidate()
        boundsObservation = nil
        contentSizeObservation?.invalidate()
        contentSizeObservation = nil
        Self.observers.removeObject(forKey: scrollView)
      }
    }

    private func handleOffsetChange(_ offsetY: CGFloat) {
      guard abs(offsetY - lastOffsetY) >= 64 else { return }
      lastOffsetY = offsetY
      notifyAll()
    }

    private func handleBoundsHeightChange(_ height: CGFloat) {
      guard abs(height - lastBoundsHeight) >= 1 else { return }
      lastBoundsHeight = height
      notifyAll()
    }

    private func handleContentHeightChange(_ height: CGFloat) {
      guard abs(height - lastContentHeight) >= 64 else { return }
      lastContentHeight = height
      notifyAll()
    }

    private func notifyAll() {
      for view in views.allObjects {
        view.updateVisibleStrips()
      }
    }
  }

  /// Stable logical identity for `ProsePieceView` accessibility elements across cache refreshes.
  private enum ProseAccessibilityKey: Equatable {
    case orderedMarker(decorationIndex: Int, ordinal: Int)
    case blockText(Int)
    case link(blockIndex: Int, spanIndex: Int, url: URL)
  }

  /// Base accessibility element carrying a stable `ProseAccessibilityKey` so the Links rotor keeps
  /// its exact logical position even when layout or trait updates rebuild `accessibilityElements`.
  @MainActor
  private class ProseAccessibilityElement: UIAccessibilityElement {
    let elementKey: ProseAccessibilityKey

    init(accessibilityContainer container: Any, elementKey: ProseAccessibilityKey) {
      self.elementKey = elementKey
      super.init(accessibilityContainer: container)
    }
  }

  /// Accessibility element for a link inside `ProsePieceView` that routes VoiceOver activation
  /// directly to the host view's current `openURL` action.
  @MainActor
  private final class ProseLinkAccessibilityElement: ProseAccessibilityElement {
    let url: URL
    weak var host: ProsePieceView?

    init(
      accessibilityContainer container: Any,
      elementKey: ProseAccessibilityKey,
      url: URL,
      host: ProsePieceView
    ) {
      self.url = url
      self.host = host
      super.init(accessibilityContainer: container, elementKey: elementKey)
    }

    override func accessibilityActivate() -> Bool {
      host?.openLinkURL(url)
      return true
    }
  }

  /// Lightweight UIKit container for a `ProseLayout`.
  ///
  /// - Deliberately does NOT override `draw(_:)` so UIKit never allocates a backing store on the
  ///   piece container itself.
  /// - Renders via 768 pt vertical `ProseStripView` child views mounted only within ±1 screen of
  ///   the enclosing `UIScrollView` viewport (so offscreen mounted pieces and tall undivided
  ///   documents allocate zero offscreen backing stores and zero offscreen rasterization).
  /// - Hosts Textual's own `UITextInteractionView` backed by `ProseLayoutCollection` with deferred
  ///   `UITextInteraction` installation when selection is enabled, and installs a lightweight link
  ///   tap recognizer when selection is disabled so links work independently of selection.
  final class ProsePieceView: UIView {
    private static let stripHeight: CGFloat = 768

    private(set) var layout: ProseLayout?
    private var traits: ProseTraits = .init()
    private var openURL: OpenURLAction = OpenURLAction { _ in .discarded }

    #if TEXTUAL_ENABLE_TEXT_SELECTION
      private let selectionModel = TextSelectionModel()
      private let selectionCoordinator = TextSelectionCoordinator()
      private var interactionView: UITextInteractionView?
      private weak var selectionModelLayout: ProseLayout?
      private weak var selectionGroup: StructuredText.SelectionGroup?
      private var selectionEnabled = false
      private var hasReportedSelection = false
      var onSelectionChanged: ((Bool) -> Void)?
    #endif

    // Direct link tap recognizer used only when text selection overlay is disabled.
    private var fallbackLinkTap: UITapGestureRecognizer?

    // Viewport-gated vertical drawing strips (1 strip for ordinary pieces ≤ 768 pt, N for taller).
    private var activeStrips: [Int: ProseStripView] = [:]
    private weak var observedScrollView: UIScrollView?
    private weak var viewportObserver: ProseScrollViewportObserver?
    private var superviewObservation: NSKeyValueObservation?

    // One-shot Find / Heading reveal probe.
    private var revealProbe: NavigationRevealBridge.Probe?

    // Lazily materialized VoiceOver elements and Links rotor.
    private var cachedAccessibilityElements: [Any]?
    private var cachedCustomRotors: [UIAccessibilityCustomRotor]?

    /// Invoked when UIKit assigns or updates non-zero bounds width so `ProsePieceView` always
    /// receives a layout even if SwiftUI called `updateUIView` before `sizeThatFits`.
    var onBoundsWidthChanged: ((CGFloat) -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      isOpaque = false
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    override var center: CGPoint {
      didSet {
        if abs(oldValue.y - center.y) >= 1, superview != nil {
          updateVisibleStrips()
        }
      }
    }

    func openLinkURL(_ url: URL) {
      openURL(url)
    }

    func apply(
      layout: ProseLayout,
      traits: ProseTraits,
      openURL: OpenURLAction,
      selectionEnabled: Bool,
      selectionGroup: StructuredText.SelectionGroup?,
      revealID: UUID?,
      revealCoordinator: NavigationRevealCoordinator?,
      geometryCache: OverflowGeometryCache?,
      onSelectionChanged: ((Bool) -> Void)?
    ) {
      let layoutChanged = self.layout !== layout
      let traitsChanged = self.traits != traits
      self.layout = layout
      self.traits = traits
      self.openURL = openURL

      #if TEXTUAL_ENABLE_TEXT_SELECTION
        self.onSelectionChanged = onSelectionChanged
        if self.selectionGroup !== selectionGroup {
          self.selectionGroup = selectionGroup
          selectionCoordinator.group = selectionGroup
          selectionGroup?.join(selectionCoordinator)
        }
        selectionModel.setCoordinator(selectionCoordinator)

        if selectionEnabled {
          removeFallbackLinkTapIfNeeded()
          let createdOverlay = interactionView == nil
          if interactionView == nil {
            let view = UITextInteractionView(
              model: selectionModel,
              exclusionRects: [],
              openURL: openURL,
              deferInteractionSetup: true
            )
            view.frame = bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(view)
            interactionView = view
          } else if let interactionView {
            interactionView.openURL = openURL
          }
          if createdOverlay || layoutChanged || selectionModelLayout !== layout {
            // Capture any pending deferred reading anchor against ALL stretches' OUTGOING layouts
            // once before the first width-changed layout collection installs, so neither an already
            // captured idle anchor nor an earlier stretch's pre-reflow capture is overwritten.
            if let oldLayout = selectionModelLayout,
              oldLayout !== layout,
              abs(oldLayout.width - layout.width) >= 0.5,
              let geometryCache,
              geometryCache.needsPreReflowAnchorCapture,
              !geometryCache.isRestoringReadingAnchor,
              geometryCache.hasAttachedViewport
            {
              geometryCache.recordReadingAnchor()
            }
            selectionModel.setLayoutCollection(ProseLayoutCollection(proseLayout: layout))
            selectionModelLayout = layout
          }
        } else {
          if let existing = interactionView {
            existing.removeFromSuperview()
            interactionView = nil
          }
          if selectionModel.selectedRange != nil {
            selectionModel.selectedRange = nil
          }
          selectionModelLayout = nil
          if hasReportedSelection {
            hasReportedSelection = false
            onSelectionChanged?(false)
          }
          if layout.blocks.contains(where: { !$0.linkSpans.isEmpty }) {
            installFallbackLinkTapIfNeeded()
          } else {
            removeFallbackLinkTapIfNeeded()
          }
        }
        self.selectionEnabled = selectionEnabled
        installSelectionObserverIfNeeded()
      #else
        if layout.blocks.contains(where: { !$0.linkSpans.isEmpty }) {
          installFallbackLinkTapIfNeeded()
        } else {
          removeFallbackLinkTapIfNeeded()
        }
      #endif

      if layoutChanged || traitsChanged {
        invalidateAccessibilityCaches()
        if superview != nil {
          attachScrollObserverIfNeeded()
          updateVisibleStrips(forceReconfigure: true)
        }
      }

      #if TEXTUAL_ENABLE_TEXT_SELECTION
        if let interactionView {
          bringSubviewToFront(interactionView)
        }
      #endif

      updateRevealProbe(
        revealID: revealID,
        coordinator: revealCoordinator,
        geometryCache: geometryCache,
        layout: layout
      )
    }

    private func installFallbackLinkTapIfNeeded() {
      guard fallbackLinkTap == nil else { return }
      let tap = UITapGestureRecognizer(target: self, action: #selector(handleFallbackLinkTap(_:)))
      addGestureRecognizer(tap)
      fallbackLinkTap = tap
    }

    private func removeFallbackLinkTapIfNeeded() {
      guard let tap = fallbackLinkTap else { return }
      removeGestureRecognizer(tap)
      fallbackLinkTap = nil
    }

    @objc private func handleFallbackLinkTap(_ gesture: UITapGestureRecognizer) {
      guard let layout else { return }
      let point = gesture.location(in: self)
      if let url = ProseLayoutEngine.url(at: point, in: layout) {
        openURL(url)
      }
    }

    #if TEXTUAL_ENABLE_TEXT_SELECTION
      private var observingSelection = false

      private func installSelectionObserverIfNeeded() {
        guard !observingSelection else { return }
        observingSelection = true
        trackSelection()
      }

      private func trackSelection() {
        let active = withObservationTracking {
          selectionCoordinator.hasActiveSelection
        } onChange: { [weak self] in
          Task { @MainActor [weak self] in
            self?.trackSelection()
          }
        }
        if active != hasReportedSelection {
          hasReportedSelection = active
          onSelectionChanged?(active)
        }
      }
    #endif

    func tearDown() {
      detachScrollObserver()
      disarmRevealProbe()
      clearStrips()
      removeFallbackLinkTapIfNeeded()
      invalidateAccessibilityCaches()
      #if TEXTUAL_ENABLE_TEXT_SELECTION
        if hasReportedSelection {
          hasReportedSelection = false
          onSelectionChanged?(false)
        }
        if selectionModel.selectedRange != nil {
          selectionModel.selectedRange = nil
        }
        selectionModelLayout = nil
      #endif
    }

    override func didMoveToSuperview() {
      super.didMoveToSuperview()
      if superview == nil {
        detachScrollObserver()
        clearStrips()
      } else {
        attachScrollObserverIfNeeded()
        updateVisibleStrips()
      }
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window == nil {
        detachScrollObserver()
      } else {
        attachScrollObserverIfNeeded()
        updateVisibleStrips()
      }
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      if bounds.width > 0, layout == nil || abs((layout?.width ?? 0) - bounds.width) >= 0.5 {
        onBoundsWidthChanged?(bounds.width)
      }
      #if TEXTUAL_ENABLE_TEXT_SELECTION
        if let interactionView, interactionView.frame != bounds {
          interactionView.frame = bounds
        }
      #endif
      if let revealProbe, revealProbe.frame != bounds {
        revealProbe.frame = bounds
      }
      attachScrollObserverIfNeeded()
      updateVisibleStrips()
    }

    // MARK: - Viewport-Gated Strip Tiling

    private func attachScrollObserverIfNeeded() {
      guard let host = superview else { return }
      var ancestor: UIView? = host
      var found: UIScrollView?
      while let view = ancestor {
        if let scroll = view as? UIScrollView {
          found = scroll
          break
        }
        ancestor = view.superview
      }
      guard found !== observedScrollView else { return }
      detachScrollObserver()
      observedScrollView = found
      if let found {
        let observer = ProseScrollViewportObserver.observer(for: found)
        observer.register(self)
        viewportObserver = observer
        if host !== found {
          superviewObservation = host.observe(\.center) { [weak self] _, _ in
            MainActor.assumeIsolated {
              self?.updateVisibleStrips()
            }
          }
        }
      }
    }

    private func detachScrollObserver() {
      superviewObservation?.invalidate()
      superviewObservation = nil
      viewportObserver?.unregister(self)
      viewportObserver = nil
      observedScrollView = nil
    }

    private func clearStrips() {
      guard !activeStrips.isEmpty else { return }
      for strip in activeStrips.values {
        strip.removeFromSuperview()
      }
      activeStrips.removeAll(keepingCapacity: false)
    }

    func updateVisibleStrips(forceReconfigure: Bool = false) {
      guard superview != nil, let layout else { return }
      let totalHeight = max(bounds.height, layout.size.height)
      let totalWidth = max(bounds.width, layout.size.width)
      guard totalHeight > 0, totalWidth > 0 else { return }

      let stripCount = Int(ceil(totalHeight / Self.stripHeight))
      guard stripCount > 0 else { return }

      let visibleMinY: CGFloat
      let visibleMaxY: CGFloat
      if let scroll = observedScrollView {
        if scroll.bounds.height > 0 {
          let scrollRect = convert(scroll.bounds, from: scroll)
          let pad = max(scroll.bounds.height, Self.stripHeight)
          visibleMinY = scrollRect.minY - pad
          visibleMaxY = scrollRect.maxY + pad
        } else {
          return
        }
      } else {
        visibleMinY = 0
        visibleMaxY = totalHeight
      }

      guard visibleMaxY >= 0, visibleMinY <= totalHeight else {
        clearStrips()
        return
      }

      let clampedMinY = max(0, min(totalHeight, visibleMinY))
      let clampedMaxY = max(clampedMinY, min(totalHeight, visibleMaxY))
      let firstStrip = min(stripCount - 1, max(0, Int(floor(clampedMinY / Self.stripHeight))))
      let lastStrip = min(stripCount - 1, max(firstStrip, Int(floor(clampedMaxY / Self.stripHeight))))
      let wanted = firstStrip...lastStrip

      for (index, strip) in activeStrips where !wanted.contains(index) {
        strip.removeFromSuperview()
        activeStrips.removeValue(forKey: index)
      }

      for index in wanted {
        let y = CGFloat(index) * Self.stripHeight
        let h = min(Self.stripHeight, totalHeight - y)
        let frame = CGRect(x: 0, y: y, width: totalWidth, height: h)
        if let existing = activeStrips[index] {
          if existing.frame != frame { existing.frame = frame }
          if forceReconfigure {
            existing.configure(layout: layout, traits: traits, yOffset: y)
          }
        } else {
          let strip = ProseStripView(frame: frame)
          strip.configure(layout: layout, traits: traits, yOffset: y)
          #if TEXTUAL_ENABLE_TEXT_SELECTION
            if let interactionView {
              insertSubview(strip, belowSubview: interactionView)
            } else {
              addSubview(strip)
            }
          #else
            addSubview(strip)
          #endif
          activeStrips[index] = strip
        }
      }
    }

    // MARK: - Find / Heading Reveal

    private func disarmRevealProbe() {
      guard let probe = revealProbe else { return }
      probe.stop()
      probe.id = nil
      probe.coordinator = nil
      probe.geometryCache = nil
      probe.target = .zero
      probe.removeFromSuperview()
      revealProbe = nil
    }

    private func updateRevealProbe(
      revealID: UUID?,
      coordinator: NavigationRevealCoordinator?,
      geometryCache: OverflowGeometryCache?,
      layout: ProseLayout
    ) {
      guard let revealID,
        let coordinator,
        coordinator.isPending(revealID),
        let targetRect = layout.navigationTargets[revealID]
      else {
        disarmRevealProbe()
        return
      }
      let probe: NavigationRevealBridge.Probe
      if let existing = revealProbe {
        probe = existing
      } else {
        probe = NavigationRevealBridge.Probe(frame: bounds)
        probe.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        insertSubview(probe, at: 0)
        revealProbe = probe
      }
      probe.frame = bounds
      probe.id = revealID
      probe.target = targetRect
      probe.coordinator = coordinator
      probe.geometryCache = geometryCache
      probe.stageOnly = false
      probe.schedule()
    }

    // MARK: - CoreText Drawing

    static func draw(
      layout: ProseLayout,
      traits: ProseTraits,
      in ctx: CGContext,
      dirtyRect: CGRect,
      yOffset: CGFloat
    ) {
      // Pad slightly above/below strip bounds so protruding glyph ink (accents/descenders)
      // never clips across 768 pt strip seams.
      let pieceDirty = dirtyRect.offsetBy(dx: 0, dy: yOffset).insetBy(dx: 0, dy: -4)
      let uiTraits = traits.uiTraitCollection
      let pixelScale = max(1, traits.displayScale)

      // 1. Decorations (blockquote bars, thematic breaks, list markers)
      if !layout.decorations.isEmpty {
        let barColor = UIColor.quaternaryLabel.resolvedColor(with: uiTraits)
        let gridColor =
          traits.isDark
          ? UIColor(red: 66 / 255, green: 66 / 255, blue: 69 / 255, alpha: 1)
          : UIColor(red: 210 / 255, green: 210 / 255, blue: 215 / 255, alpha: 1)
        let labelColor = UIColor.label.resolvedColor(with: uiTraits)
        let secondaryColor = UIColor.secondaryLabel.resolvedColor(with: uiTraits)

        for decoration in layout.decorations {
          guard decoration.boundingRect.intersects(pieceDirty) else { continue }
          switch decoration {
          case .blockQuoteBar(let rect):
            let local = rect.offsetBy(dx: 0, dy: -yOffset)
            let path = UIBezierPath(roundedRect: local, cornerRadius: local.width * 0.5)
            ctx.saveGState()
            ctx.setFillColor(barColor.cgColor)
            ctx.addPath(path.cgPath)
            ctx.fillPath()
            ctx.restoreGState()

          case .thematicBreak(let rect):
            let local = rect.offsetBy(dx: 0, dy: -yOffset)
            ctx.saveGState()
            ctx.setFillColor(gridColor.cgColor)
            ctx.fill(local)
            ctx.restoreGState()

          case .bulletMarker(let center, let radius, let isQuoted):
            let local = CGRect(
              x: center.x - radius,
              y: center.y - yOffset - radius,
              width: radius * 2,
              height: radius * 2
            )
            ctx.saveGState()
            ctx.setFillColor((isQuoted ? secondaryColor : labelColor).cgColor)
            ctx.fillEllipse(in: local)
            ctx.restoreGState()

          case .orderedMarker(_, let ctLine, let origin, _, _):
            let snappedY = ((origin.y - yOffset) * pixelScale).rounded() / pixelScale
            ctx.saveGState()
            ctx.scaleBy(x: 1, y: -1)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: origin.x, y: -snappedY)
            CTLineDraw(ctLine, ctx)
            ctx.restoreGState()
          }
        }
      }

      // 2. Binary search for the first block whose maxY >= pieceDirty.minY
      let blocks = layout.blocks
      guard !blocks.isEmpty else { return }
      var low = 0
      var high = blocks.count
      while low < high {
        let mid = (low + high) / 2
        if blocks[mid].frame.maxY < pieceDirty.minY {
          low = mid + 1
        } else {
          high = mid
        }
      }

      // 3. Draw Find highlight backgrounds behind the visible blocks' glyphs.
      for idx in low..<blocks.count {
        let block = blocks[idx]
        if block.frame.minY > pieceDirty.maxY { break }
        guard !block.highlightRects.isEmpty, block.frame.intersects(pieceDirty) else { continue }
        ctx.saveGState()
        for highlight in block.highlightRects {
          guard highlight.rect.intersects(pieceDirty) else { continue }
          ctx.setFillColor(highlight.uiColor.cgColor)
          ctx.fill(highlight.rect.offsetBy(dx: 0, dy: -yOffset))
        }
        ctx.restoreGState()
      }

      // 4. Draw all visible CoreText lines under one flipped graphics state, binary-searching
      // lines within each block so tall single-paragraph pieces remain O(log L + visible lines).
      ctx.saveGState()
      ctx.scaleBy(x: 1, y: -1)
      ctx.textMatrix = .identity
      for idx in low..<blocks.count {
        let block = blocks[idx]
        if block.frame.minY > pieceDirty.maxY { break }
        guard block.frame.intersects(pieceDirty) else { continue }

        let lines = block.lines
        guard !lines.isEmpty else { continue }
        let localDirtyMinY = pieceDirty.minY - block.frame.minY
        let localDirtyMaxY = pieceDirty.maxY - block.frame.minY

        var lLow = 0
        var lHigh = lines.count
        while lLow < lHigh {
          let mid = (lLow + lHigh) / 2
          if lines[mid].typographicBounds.maxY < localDirtyMinY {
            lLow = mid + 1
          } else {
            lHigh = mid
          }
        }

        let originX = block.frame.minX
        let originY = block.frame.minY - yOffset
        for lIdx in lLow..<lines.count {
          let line = lines[lIdx]
          if line.typographicBounds.minY > localDirtyMaxY { break }
          let snappedY = ((originY + line.origin.y) * pixelScale).rounded() / pixelScale
          ctx.textPosition = CGPoint(x: originX + line.origin.x, y: -snappedY)
          CTLineDraw(line.ctLine, ctx)
        }
      }
      ctx.restoreGState()

      // 5. Draw strikethrough decorations over glyphs (CTLineDraw ignores NSStrikethroughStyle).
      for idx in low..<blocks.count {
        let block = blocks[idx]
        if block.frame.minY > pieceDirty.maxY { break }
        guard !block.strikeSegments.isEmpty, block.frame.intersects(pieceDirty) else { continue }
        ctx.saveGState()
        for strike in block.strikeSegments {
          guard strike.rect.intersects(pieceDirty) else { continue }
          let local = strike.rect.offsetBy(dx: 0, dy: -yOffset)
          let snappedY = (local.minY * pixelScale).rounded() / pixelScale
          let snappedH = max(1 / pixelScale, (local.height * pixelScale).rounded() / pixelScale)
          ctx.setFillColor(strike.uiColor.cgColor)
          ctx.fill(CGRect(x: local.minX, y: snappedY, width: local.width, height: snappedH))
        }
        ctx.restoreGState()
      }
    }

    // MARK: - VoiceOver Accessibility & Links Rotor

    private func invalidateAccessibilityCaches() {
      cachedAccessibilityElements = nil
      cachedCustomRotors = nil
    }

    override var isAccessibilityElement: Bool {
      get { false }
      set {}
    }

    override var accessibilityElements: [Any]? {
      get {
        if let cached = cachedAccessibilityElements {
          return cached
        }
        guard let layout else { return [] }

        // Build ordered-list markers, prose blocks, and inline link elements sorted in reading
        // order so every Links rotor target is an in-tree accessibility element and VoiceOver
        // swiping stays anchored after jumping via the rotor.
        var orderedGroups: [(sortY: CGFloat, isMarker: Bool, elements: [UIAccessibilityElement])] = []
        orderedGroups.reserveCapacity(layout.blocks.count)

        for (decorationIndex, decoration) in layout.decorations.enumerated() {
          if case .orderedMarker(let ordinal, _, _, let bounds, _) = decoration {
            let markerElement = ProseAccessibilityElement(
              accessibilityContainer: self,
              elementKey: .orderedMarker(decorationIndex: decorationIndex, ordinal: ordinal)
            )
            markerElement.accessibilityLabel = "\(ordinal)."
            markerElement.accessibilityFrameInContainerSpace = bounds
            markerElement.accessibilityTraits = .staticText
            orderedGroups.append((bounds.midY, true, [markerElement]))
          }
        }

        for (blockIndex, block) in layout.blocks.enumerated() {
          let text = block.attributedString.string
          guard !text.isEmpty else { continue }

          let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
          let isLinkOnly =
            block.linkSpans.count == 1
            && block.linkSpans[0].text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedText

          var groupElements: [UIAccessibilityElement] = []

          if isLinkOnly {
            let linkElem = ProseLinkAccessibilityElement(
              accessibilityContainer: self,
              elementKey: .link(blockIndex: blockIndex, spanIndex: 0, url: block.linkSpans[0].url),
              url: block.linkSpans[0].url,
              host: self
            )
            linkElem.accessibilityTraits = block.headingLevel != nil ? [.header, .link] : .link
            linkElem.accessibilityLabel = text
            linkElem.accessibilityFrameInContainerSpace = block.frame
            groupElements.append(linkElem)
          } else {
            let textElem = ProseAccessibilityElement(
              accessibilityContainer: self,
              elementKey: .blockText(blockIndex)
            )
            textElem.accessibilityTraits = block.headingLevel != nil ? [.staticText, .header] : .staticText
            textElem.accessibilityLabel = text
            textElem.accessibilityFrameInContainerSpace = block.frame

            if !block.linkSpans.isEmpty {
              let attributedLabel = NSMutableAttributedString(string: text)
              for span in block.linkSpans {
                if NSMaxRange(span.range) <= attributedLabel.length {
                  attributedLabel.addAttribute(.link, value: span.url, range: span.range)
                }
              }
              textElem.accessibilityAttributedLabel = attributedLabel
              textElem.accessibilityCustomActions = block.linkSpans.map { span in
                UIAccessibilityCustomAction(name: "Open \(span.text)") { [weak self] _ in
                  self?.openLinkURL(span.url)
                  return true
                }
              }
            }
            groupElements.append(textElem)

            // Expose each inline link directly after its paragraph as an activatable in-tree
            // element so both Links rotor navigation and VoiceOver double-tap work seamlessly.
            for (spanIndex, span) in block.linkSpans.enumerated() {
              let rects = ProseLayoutEngine.rectsForRange(span.range, in: block.lines, blockOrigin: block.frame.origin)
              let frame = rects.reduce(CGRect.null, CGRectUnion)
              let linkElem = ProseLinkAccessibilityElement(
                accessibilityContainer: self,
                elementKey: .link(blockIndex: blockIndex, spanIndex: spanIndex, url: span.url),
                url: span.url,
                host: self
              )
              linkElem.accessibilityLabel = span.text
              linkElem.accessibilityTraits = .link
              linkElem.accessibilityFrameInContainerSpace = frame.isNull ? block.frame : frame
              groupElements.append(linkElem)
            }
          }

          let firstLineMidY = block.lines.first.map { block.frame.minY + $0.typographicBounds.midY } ?? block.frame.minY
          orderedGroups.append((firstLineMidY, false, groupElements))
        }

        orderedGroups.sort { lhs, rhs in
          if abs(lhs.sortY - rhs.sortY) < 4 {
            return lhs.isMarker && !rhs.isMarker
          }
          return lhs.sortY < rhs.sortY
        }

        let elements: [Any] = orderedGroups.flatMap(\.elements)
        cachedAccessibilityElements = elements
        return elements
      }
      set {
        cachedAccessibilityElements = newValue
      }
    }

    override var accessibilityCustomRotors: [UIAccessibilityCustomRotor]? {
      get {
        if let cached = cachedCustomRotors {
          return cached
        }
        guard let layout, layout.blocks.contains(where: { !$0.linkSpans.isEmpty }) else {
          return nil
        }
        let linkRotor = UIAccessibilityCustomRotor(systemType: .link) { [weak self] predicate in
          guard let self,
            let tree = self.accessibilityElements as? [UIAccessibilityElement],
            !tree.isEmpty
          else { return nil }

          let currentTarget = predicate.currentItem.targetElement
          var currentTreeIndex = currentTarget.flatMap { cur in tree.firstIndex { $0 === (cur as AnyObject) } }
          if currentTreeIndex == nil,
            let curProseElem = currentTarget as? ProseAccessibilityElement,
            (curProseElem.accessibilityContainer as AnyObject?) === self
          {
            currentTreeIndex = tree.firstIndex {
              ($0 as? ProseAccessibilityElement)?.elementKey == curProseElem.elementKey
            }
          }

          func linkElements() -> [ProseLinkAccessibilityElement] {
            tree.compactMap { $0 as? ProseLinkAccessibilityElement }
          }

          let target: ProseLinkAccessibilityElement?
          switch predicate.searchDirection {
          case .next:
            if let idx = currentTreeIndex {
              target = tree[(idx + 1)...].compactMap { $0 as? ProseLinkAccessibilityElement }.first
            } else if let curElem = currentTarget as? UIAccessibilityElement,
              (curElem.accessibilityContainer as AnyObject?) === self
            {
              let curFrame = curElem.accessibilityFrameInContainerSpace
              target = linkElements().first { elem in
                let f = elem.accessibilityFrameInContainerSpace
                if f.midY > curFrame.midY + 4 { return true }
                if abs(f.midY - curFrame.midY) <= 4 { return f.midX > curFrame.midX + 0.5 }
                return false
              }
            } else if let curObj = currentTarget as? NSObject,
              self.window != nil,
              !curObj.accessibilityFrame.isEmpty
            {
              let curScreenY = curObj.accessibilityFrame.midY
              target = linkElements().first {
                UIAccessibility.convertToScreenCoordinates($0.accessibilityFrameInContainerSpace, in: self).midY >= curScreenY
              }
            } else {
              target = linkElements().first
            }
          case .previous:
            if let idx = currentTreeIndex {
              target = tree[..<idx].reversed().compactMap { $0 as? ProseLinkAccessibilityElement }.first
            } else if let curElem = currentTarget as? UIAccessibilityElement,
              (curElem.accessibilityContainer as AnyObject?) === self
            {
              let curFrame = curElem.accessibilityFrameInContainerSpace
              target = linkElements().reversed().first { elem in
                let f = elem.accessibilityFrameInContainerSpace
                if f.midY < curFrame.midY - 4 { return true }
                if abs(f.midY - curFrame.midY) <= 4 { return f.midX < curFrame.midX - 0.5 }
                return false
              }
            } else if let curObj = currentTarget as? NSObject,
              self.window != nil,
              !curObj.accessibilityFrame.isEmpty
            {
              let curScreenY = curObj.accessibilityFrame.midY
              target = linkElements().reversed().first {
                UIAccessibility.convertToScreenCoordinates($0.accessibilityFrameInContainerSpace, in: self).midY <= curScreenY
              }
            } else {
              target = linkElements().last
            }
          @unknown default:
            return nil
          }

          guard let target else { return nil }
          return UIAccessibilityCustomRotorItemResult(targetElement: target, targetRange: nil)
        }
        let rotors = [linkRotor]
        cachedCustomRotors = rotors
        return rotors
      }
      set {
        cachedCustomRotors = newValue
      }
    }
  }

  /// One vertical drawing strip of a `ProsePieceView`.
  private final class ProseStripView: UIView {
    private weak var layout: ProseLayout?
    private var traits: ProseTraits = .init()
    private var yOffset: CGFloat = 0

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      isOpaque = false
      isUserInteractionEnabled = false
      isAccessibilityElement = false
      accessibilityElementsHidden = true
      contentMode = .redraw
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func configure(layout: ProseLayout, traits: ProseTraits, yOffset: CGFloat) {
      if self.layout === layout, self.traits == traits, abs(self.yOffset - yOffset) < 0.5 {
        return
      }
      self.layout = layout
      self.traits = traits
      self.yOffset = yOffset
      setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
      guard let layout, let ctx = UIGraphicsGetCurrentContext() else { return }
      ProsePieceView.draw(layout: layout, traits: traits, in: ctx, dirtyRect: rect, yOffset: yOffset)
    }
  }
#endif
