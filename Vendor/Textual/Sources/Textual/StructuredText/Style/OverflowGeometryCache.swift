import SwiftUI
import CryptoKit
#if os(iOS)
import UIKit
#endif

/// Reader-owned measured extents with bounded attributed-text keys; no views are retained.
@MainActor public final class OverflowGeometryCache: NSObject {
  struct Key: Hashable {
    let revision: AttributedString
    let environment: TextEnvironmentValues
    let width: CGFloat
  }
  struct Extent {
    let size: CGSize
    let spacing: StructuredText.TableCell.Spacing
  }
  private var extents: [Key: Extent] = [:]
  private var extentCost = 0
  public var retainedExtentCount: Int { extents.count }
  public var retainedExtentCost: Int { extentCost }
  public func clearLayoutCache() { extents.removeAll(); extentCost = 0 }
  /// No document text, attributes or layout environment is retained in a saved anchor.
  public struct Snapshot: Codable, Equatable, Sendable {
    public var kind: String
    public var ordinal: Int
    public var character: Int
    public var fraction: Double
    public var viewportY: Double
    public init(kind: String, ordinal: Int, character: Int, fraction: Double, viewportY: Double) {
      self.kind = kind; self.ordinal = ordinal; self.character = character
      self.fraction = fraction; self.viewportY = viewportY
    }
  }
  public var snapshot: Snapshot?


  public override init() { super.init() }

  func extent(for key: Key) -> Extent? { extents[key] }
  func record(_ extent: Extent, for key: Key) {
    guard extent.size.width > 0, extent.size.height > 0 else { return }
    guard extents[key] == nil else { extents[key] = extent; return }
    let cost = key.revision.characters.count * 8 + key.revision.runs.count * 256 + 512
    guard cost <= 2 * 1024 * 1024 else { return }
    if extents.count >= 64 || extentCost + cost > 2 * 1024 * 1024 { clearLayoutCache() }
    extents[key] = extent; extentCost += cost
  }

  #if os(iOS) && TEXTUAL_ENABLE_TEXT_SELECTION
  enum RegionID: Hashable { case image(String), overflow(Key) }
  private final class WeakRegion {
    weak var view: ReadingAnchorRegionBridge.Probe?
    init(_ view: ReadingAnchorRegionBridge.Probe) { self.view = view }
  }
  private enum ReadingAnchor {
    case prose(ordinal: Int, character: Int, viewportY: CGFloat)
    case region(id: RegionID, occurrence: Int, localY: CGFloat, viewportY: CGFloat)
    var viewportY: CGFloat {
      switch self {
      case .prose(_, _, let y), .region(_, _, _, let y): return y
      }
    }
  }
  private weak var scroll: UIScrollView?
  private weak var reader: UIView?
  private var regions: [ObjectIdentifier: WeakRegion] = [:]
  private var geometryAnchor: ReadingAnchor?
  private var readingAnchor: ReadingAnchor?
  private var documentY: CGFloat = 0
  private var until: CFTimeInterval = 0
  private var geometryDeadline: CFTimeInterval = 0
  private var link: CADisplayLink?
  private var document: SHA256.Digest?
  private var restoring = false
  private var restorationDeadline: CFTimeInterval = 0
  private var attachmentDeadline: CFTimeInterval = 0
  private var restorationCompletion: ((CGPoint) -> Void)?

  public var isRestoringReadingAnchor: Bool { restoring }
  public var hasReadingAnchor: Bool { readingAnchor != nil || snapshot != nil }
  /// Whether deferred-block geometry is still being corrected, and how many corrections have
  /// started, so a test can wait for their bounded windows rather than sleep a fixed time.
  var isCorrectingGeometry: Bool { geometryAnchor != nil }
  private(set) var geometryCorrectionCount = 0

  public func documentDidChange(_ text: String) {
    let digest = SHA256.hash(data: Data(text.utf8))
    guard document != digest else { return }
    // The first attachment may already have a snapshot loaded from disk.
    if document != nil { snapshot = nil }
    needsPreReflowAnchorCapture = false
    cancelAnchor(); readingAnchor = nil; clearLayoutCache(); document = digest
  }

  func attach(_ view: UIView, deferring: Bool) {
    guard view.window != nil else { return }
    var ancestor = view.superview
    while let value = ancestor {
      if let value = value as? UIScrollView { reader = view; scroll = value; return }
      ancestor = value.superview
    }
  }

  public func releaseInactiveContent() {
    needsPreReflowAnchorCapture = false
    cancelAnchor(); readingAnchor = nil; clearLayoutCache(); regions.removeAll()
    reader = nil; scroll = nil
  }

  func detach(_ view: UIView) {
    guard reader === view else { return }
    // Teardown may already have removed the visible regions; keep the last live snapshot.
    // A replacement subtree may begin restoration before the old bridge detaches.
    // Keep that bounded request alive until the replacement attaches.
    needsPreReflowAnchorCapture = false
    if !restoring { cancelAnchor() }
    readingAnchor = nil; clearLayoutCache(); reader = nil; scroll = nil
  }

  func register(_ view: ReadingAnchorRegionBridge.Probe) {
    regions[ObjectIdentifier(view)] = WeakRegion(view)
    geometryDidChange()
  }

  func unregister(_ view: ReadingAnchorRegionBridge.Probe) {
    regions.removeValue(forKey: ObjectIdentifier(view))
  }

  private func visibleRegions(in scroll: UIScrollView) -> [ReadingAnchorRegionBridge.Probe] {
    regions = regions.filter { $0.value.view != nil }
    return regions.values.compactMap { $0.view }.filter {
      $0.window === scroll.window && $0.isDescendant(of: scroll) && $0.bounds.height > 0
    }.sorted {
      let lhs = $0.convert($0.bounds, to: scroll), rhs = $1.convert($1.bounds, to: scroll)
      return lhs.minY == rhs.minY ? lhs.minX < rhs.minX : lhs.minY < rhs.minY
    }
  }

  private func prose(in scroll: UIScrollView) -> [UITextInteractionView] {
    var result: [UITextInteractionView] = []
    func visit(_ root: UIView) {
      if root !== scroll, root is UIScrollView { return }
      if let value = root as? UITextInteractionView { result.append(value) }
      for child in root.subviews { visit(child) }
    }
    visit(scroll); return result
  }

  private func visibleAnchor() -> ReadingAnchor? {
    guard let scroll, let window = scroll.window else { return nil }
    let viewport = scroll.convert(scroll.bounds, to: window)
    // Sample inside the content, not at the viewport's edge: a reader can centre a column
    // narrower than a wide window, which leaves the edge in an empty margin.
    let content = reader.map { $0.convert($0.bounds, to: window) }
    let point = CGPoint(x: max(viewport.minX + 30, (content?.minX ?? viewport.minX) + 10),
                        y: viewport.minY + min(60, viewport.height / 4))
    let candidates = visibleRegions(in: scroll)
    // Block geometry takes precedence over the enclosing prose selection model,
    // which can represent a code/table attachment with only one logical character.
    for value in candidates where value.ready {
      let frame = value.convert(value.bounds, to: window)
      guard frame.contains(point) else { continue }
      let matching = candidates.filter { $0.id == value.id }
      guard let occurrence = matching.firstIndex(where: { $0 === value }) else { continue }
      return .region(id: value.id, occurrence: occurrence,
                     localY: point.y - frame.minY, viewportY: point.y - viewport.minY)
    }
    for (ordinal, value) in prose(in: scroll).enumerated() {
      guard value.model.hasText, value.convert(value.bounds, to: window).contains(point),
            let position = value.model.closestPosition(to: value.convert(point, from: window)) else { continue }
      let character = value.model.offset(from: value.model.startPosition, to: position)
      // A paragraph or wrapped-line boundary can have two visual carets for one
      // character offset. Measure the same resolved caret restoration will use.
      guard let resolved = value.model.position(from: value.model.startPosition, offset: character) else { continue }
      let caret = value.convert(value.model.caretRect(for: resolved), to: window)
      guard abs(caret.minY - point.y) < 160 else { continue }
      return .prose(ordinal: ordinal,
                    character: character,
                    viewportY: caret.minY - viewport.minY)
    }
    return nil
  }

  public var hasAttachedViewport: Bool {
    scroll?.window != nil
  }

  /// Incremented each time `recordReadingAnchor()` actually captures against an attached viewport
  /// so callers can tell when a pre-reflow layout already captured the outgoing reading anchor.
  public private(set) var anchorCaptureRevision: UInt64 = 0

  /// Set by deferred scroll-anchor recorders when a scroll offset has not yet been captured.
  /// The first `ProsePieceView` to reflow at a new width consumes this flag once against all
  /// stretches' outgoing layouts so neither idle anchors nor earlier stretches' pre-reflow
  /// captures are overwritten during multi-stretch width changes.
  public var needsPreReflowAnchorCapture = false

  public func recordReadingAnchor() {
    guard !restoring, let scroll, scroll.window != nil else { return }
    // A gap or an unavailable block must invalidate an earlier prose anchor.
    // The caller can then use its saved native coordinate instead of stale content.
    needsPreReflowAnchorCapture = false
    readingAnchor = scroll.contentOffset.y + scroll.adjustedContentInset.top > 1 ? visibleAnchor() : nil
    snapshot = readingAnchor.flatMap { persistent($0, in: scroll) }
    anchorCaptureRevision &+= 1
  }

  public func restoreReadingAnchor(completion: @escaping (CGPoint) -> Void) {
    guard readingAnchor != nil || snapshot != nil else { return }
    needsPreReflowAnchorCapture = false
    cancelAnchor(); restoring = true; restorationCompletion = completion
    // SwiftUI can announce appearance before the replacement selection model
    // attaches. Do not spend its geometry-correction budget waiting for a view.
    attachmentDeadline = CACurrentMediaTime() + 10
    restorationDeadline = 0
    until = 0
    startLink()
  }

  private func persistent(_ anchor: ReadingAnchor, in scroll: UIScrollView) -> Snapshot? {
    switch anchor {
    case .prose(let ordinal, let character, let y):
      return Snapshot(kind: "prose", ordinal: ordinal, character: character, fraction: 0, viewportY: Double(y))
    case .region(let id, let occurrence, let localY, let y):
      let all = visibleRegions(in: scroll)
      let matching = all.filter { $0.id == id }
      guard matching.indices.contains(occurrence) else { return nil }
      let view = matching[occurrence]
      let kind = regionKind(view.id)
      guard let ordinal = all.filter({ regionKind($0.id) == kind }).firstIndex(where: { $0 === view }) else { return nil }
      return Snapshot(kind: kind, ordinal: ordinal, character: 0,
                      fraction: Double(min(1, max(0, localY / max(1, view.bounds.height)))), viewportY: Double(y))
    }
  }
  private func regionKind(_ id: RegionID) -> String {
    switch id { case .image: return "image"; case .overflow: return "overflow" }
  }
  private func materialize(_ snapshot: Snapshot, in scroll: UIScrollView) -> ReadingAnchor? {
    if snapshot.kind == "prose" {
      return .prose(ordinal: snapshot.ordinal, character: snapshot.character, viewportY: CGFloat(snapshot.viewportY))
    }
    let candidates = visibleRegions(in: scroll).filter { regionKind($0.id) == snapshot.kind }
    guard candidates.indices.contains(snapshot.ordinal) else { return nil }
    let view = candidates[snapshot.ordinal]
    let matching = candidates.filter { $0.id == view.id }
    guard let occurrence = matching.firstIndex(where: { $0 === view }) else { return nil }
    return .region(id: view.id, occurrence: occurrence, localY: view.bounds.height * snapshot.fraction,
                   viewportY: snapshot.viewportY)
  }

  private func resolve(_ saved: ReadingAnchor, in scroll: UIScrollView) -> (y: CGFloat, ready: Bool)? {
    guard let window = scroll.window else { return nil }
    switch saved {
    case .prose(let ordinal, let character, _):
      let models = prose(in: scroll)
      guard models.indices.contains(ordinal), models[ordinal].model.hasText,
            let position = models[ordinal].model.position(from: models[ordinal].model.startPosition, offset: character) else { return nil }
      return (models[ordinal].convert(models[ordinal].model.caretRect(for: position), to: window).minY, true)
    case .region(let id, let occurrence, let localY, _):
      let matching = visibleRegions(in: scroll).filter { $0.id == id }
      guard matching.indices.contains(occurrence) else { return nil }
      let value = matching[occurrence], frame = value.convert(value.bounds, to: window)
      // Move toward an unloaded image/overflow region to trigger its viewport load,
      // then wait for its real geometry before completing restoration.
      return (frame.minY + min(localY, frame.height), value.ready)
    }
  }

  private func startLink() {
    guard link == nil else { return }
    let display = CADisplayLink(target: self, selector: #selector(correctAnchor))
    display.add(to: .main, forMode: .common); link = display
  }

  func captureAnchor() {
    guard !restoring, geometryAnchor == nil, let scroll, scroll.contentOffset.y + scroll.adjustedContentInset.top > 1,
          let saved = visibleAnchor(), resolve(saved, in: scroll) != nil else { return }
    geometryAnchor = saved; readingAnchor = saved; geometryCorrectionCount += 1
    documentY = saved.viewportY + scroll.contentOffset.y
    geometryDeadline = CACurrentMediaTime() + 2
    until = min(geometryDeadline, CACurrentMediaTime() + 1)
    startLink()
  }

  func geometryDidChange() {
    if geometryAnchor != nil { until = min(geometryDeadline, CACurrentMediaTime() + 0.3) }
    if restoring, restorationDeadline > 0 { until = min(restorationDeadline, CACurrentMediaTime() + 0.3) }
  }

  @objc private func correctAnchor() {
    if restoring { restoreFrame(); return }
    guard let saved = geometryAnchor, let scroll, let window = scroll.window,
          let point = resolve(saved, in: scroll) else {
      cancelAnchor(); recordReadingAnchor(); return
    }
    let finished = CACurrentMediaTime() >= until
    if finished, scroll.isTracking || scroll.isDragging || scroll.isDecelerating {
      cancelAnchor(); recordReadingAnchor(); return
    }
    let viewport = scroll.convert(scroll.bounds, to: window)
    let currentY = point.y - viewport.minY + scroll.contentOffset.y
    let delta = currentY - documentY
    if abs(delta) > 0.5 {
      scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x,
                                     y: max(-scroll.adjustedContentInset.top, scroll.contentOffset.y + delta)), animated: false)
      documentY = currentY
    }
    // Synchronous layout can occupy the entire budget before a display-link tick.
    // Apply its accumulated delta once before retiring, without extending the budget.
    if finished { cancelAnchor(); recordReadingAnchor() }
  }

  private func restoreFrame() {
    let now = CACurrentMediaTime()
    let deadline = restorationDeadline > 0 ? restorationDeadline : attachmentDeadline
    guard let scroll, let window = scroll.window else {
      if now >= deadline { cancelAnchor() }
      return
    }
    if scroll.isTracking || scroll.isDragging {
      finishRestoration(scroll); recordReadingAnchor(); return
    }
    let saved = snapshot.flatMap { materialize($0, in: scroll) } ?? readingAnchor
    guard let saved, let point = resolve(saved, in: scroll) else {
      if now >= deadline { finishRestoration(scroll) }
      return
    }
    // A resolvable anchor has attached even if its asynchronous content is not
    // ready yet. Bound correction from attachment, rather than waiting out the
    // attachment limit and then starting another full correction window.
    if restorationDeadline == 0 {
      restorationDeadline = now + 5
      until = now + 0.3
    }
    let viewport = scroll.convert(scroll.bounds, to: window)
    let delta = point.y - viewport.minY - saved.viewportY
    if abs(delta) > 0.5 {
      scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x,
                                     y: max(-scroll.adjustedContentInset.top, scroll.contentOffset.y + delta)), animated: false)
    }
    if (point.ready && now >= until) || now >= restorationDeadline { finishRestoration(scroll) }
  }

  private func finishRestoration(_ scroll: UIScrollView) {
    let completed = restorationCompletion
    let point = CGPoint(x: max(0, scroll.contentOffset.x + scroll.adjustedContentInset.left),
                        y: max(0, scroll.contentOffset.y + scroll.adjustedContentInset.top))
    cancelAnchor(); completed?(point); recordReadingAnchor()
  }

  func cancelAnchor() {
    link?.invalidate(); link = nil; geometryAnchor = nil
    restoring = false; restorationCompletion = nil
    restorationDeadline = 0; attachmentDeadline = 0
  }
  func cancelGeometryAnchor() { if !restoring { cancelAnchor() } }
  #else
  public func releaseInactiveContent() { clearLayoutCache() }
  func captureAnchor() {}
  func geometryDidChange() {}
  func cancelAnchor() {}
  func cancelGeometryAnchor() {}
  public var isRestoringReadingAnchor: Bool { false }
  public var hasReadingAnchor: Bool { false }
  var isCorrectingGeometry: Bool { false }
  var geometryCorrectionCount: Int { 0 }
  public func documentDidChange(_ text: String) {}
  public var hasAttachedViewport: Bool { false }
  public private(set) var anchorCaptureRevision: UInt64 = 0
  public var needsPreReflowAnchorCapture = false

  public func recordReadingAnchor() {}
  public func restoreReadingAnchor(completion: @escaping (CGPoint) -> Void) {}
  #endif
}

#if os(iOS) && TEXTUAL_ENABLE_TEXT_SELECTION
struct OverflowAnchorBridge: UIViewRepresentable {
  let cache: OverflowGeometryCache
  let deferring: Bool
  func makeUIView(context: Context) -> Probe { Probe(cache, deferring: deferring) }
  func updateUIView(_ view: Probe, context: Context) {
    view.cache = cache; view.deferring = deferring; cache.attach(view, deferring: deferring)
  }
  final class Probe: UIView {
    var cache: OverflowGeometryCache
    var deferring: Bool
    init(_ cache: OverflowGeometryCache, deferring: Bool) {
      self.cache = cache; self.deferring = deferring; super.init(frame: .zero)
      isUserInteractionEnabled = false; isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window == nil { cache.detach(self) } else { cache.attach(self, deferring: deferring) }
    }
    override func layoutSubviews() { super.layoutSubviews(); cache.attach(self, deferring: deferring) }
  }
}
#endif

#if os(iOS) && TEXTUAL_ENABLE_TEXT_SELECTION
struct ReadingAnchorRegionBridge: UIViewRepresentable {
  let cache: OverflowGeometryCache
  let id: OverflowGeometryCache.RegionID
  let ready: Bool
  func makeUIView(context: Context) -> Probe { Probe(cache, id: id, ready: ready) }
  func updateUIView(_ view: Probe, context: Context) {
    view.id = id; view.ready = ready
    if view.window != nil { cache.register(view) }
  }
  final class Probe: UIView {
    let cache: OverflowGeometryCache
    var id: OverflowGeometryCache.RegionID
    var ready: Bool
    init(_ cache: OverflowGeometryCache, id: OverflowGeometryCache.RegionID, ready: Bool) {
      self.cache = cache; self.id = id; self.ready = ready; super.init(frame: .zero)
      isUserInteractionEnabled = false; isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window == nil { cache.unregister(self) } else { cache.register(self) }
    }
    override func layoutSubviews() {
      super.layoutSubviews()
      if window != nil { cache.register(self) }
    }
  }
}
#endif

extension TextualNamespace where Base: View {
  /// Identifies an inline image across reader subtree replacement without retaining its pixels.
  public func readingAnchorRegion(id: String, geometryCache: OverflowGeometryCache?, ready: Bool) -> some View {
    base.background {
      #if os(iOS) && TEXTUAL_ENABLE_TEXT_SELECTION
      if let geometryCache {
        ReadingAnchorRegionBridge(cache: geometryCache, id: .image(id), ready: ready)
      }
      #endif
    }
  }
}
