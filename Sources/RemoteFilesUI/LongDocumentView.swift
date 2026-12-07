#if os(iOS)
import SwiftUI
import UIKit
import Textual
import RemoteFilesCore

/// A long rendered document, with views only for the pieces near the screen. The renderer builds a
/// view for every block it is given, so a document of thousands of blocks laid out at once took
/// seconds and gigabytes. Each piece away from the screen is an empty space of the height it had
/// when last shown, or of an estimate until it has been shown; see "Long documents" in docs/READER.md.
///
/// Only the pieces with views are in the view tree. A slot for every piece, most of them empty, made
/// each change of which pieces have views cost time in proportion to the length of the document.
struct LongDocumentView<Header: View, Piece: View>: View {
    let parts: [MarkdownPart]
    let viewportHeight: CGFloat
    let position: DocumentReadingPosition
    let navigation: ReaderNavigationState?
    let header: () -> Header
    let piece: (MarkdownPart) -> Piece
    /// What the stack needs to know of every piece, and which of them are images: an image has its
    /// view wherever the screen is, and fetches nothing until it is near.
    private let pieces: [LongDocumentStack.Piece]
    private let images: [Int]

    init(parts: [MarkdownPart], viewportHeight: CGFloat, position: DocumentReadingPosition, navigation: ReaderNavigationState?,
         @ViewBuilder header: @escaping () -> Header, @ViewBuilder piece: @escaping (MarkdownPart) -> Piece) {
        self.parts = parts; self.viewportHeight = viewportHeight; self.position = position; self.navigation = navigation
        self.header = header; self.piece = piece
        let pieces = parts.map(LongDocumentStack.Piece.init)
        self.pieces = pieces
        images = pieces.indices.filter { pieces[$0].isImage }
    }

    @State private var keeper = LongDocumentKeeper()
    @State private var mounted: Range<Int> = 0..<0
    /// Pieces built where a scroll in flight will stop, apart from those around the screen.
    @State private var apart: Range<Int> = 0..<0
    /// Pieces with a selection in them, which keep their views wherever the screen is.
    @State private var selected: Set<Int> = []
    /// Each piece coordinates its own selection; this has a selection or a tap in one end the others'.
    @State private var selections = StructuredText.SelectionGroup()
    /// No finger on the document and no scroll in flight: the time to build pieces further out.
    @State private var resting = true
    /// Counts the changes in the spacing the pieces ask for, which the stack lays out again for.
    @State private var spacingRevision = 0
    /// When the pieces around the screen last changed.
    @State private var stepped: CFTimeInterval = 0
    /// Speculative off-main code pre-highlighting for upcoming pieces (cancelled on new target).
    @State private var prehighlighter = LongDocumentPrehighlighter()
    @ScaledMetric(relativeTo: .body) private var fontSize: CGFloat = 17

    var body: some View {
        let kept = kept
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header()
                LongDocumentStack(keeper: keeper, pieces: pieces, fontSize: fontSize, spacingRevision: spacingRevision) {
                    ForEach(shown(kept: kept)) { part in
                        LongDocumentSlot(part: part, viewportHeight: viewportHeight) { piece(part) } selection: { has in
                            guard has != selected.contains(part.id) else { return }
                            if has { selected.insert(part.id) } else { selected.remove(part.id) }
                        } spacing: { asked in
                            if keeper.note(asked, for: part.id, fontSize: fontSize) { spacingRevision &+= 1 }
                        }
                        // Scrolling changes which pieces have views many times a second. Only one
                        // that gains them is built, not the content of every other.
                        .equatable()
                        // Outside the equatable view, which passes no layout value up from within.
                        .layoutValue(key: LongDocumentStack.IndexKey.self, value: part.id)
                    }
                }
                .background { LongDocumentBridge(keeper: keeper).accessibilityHidden(true) }
            }
            // LongDocumentView manages piece-level mounting and unmounting across keptScreens, and
            // tall code blocks virtualize their own line chunks against this viewport, so code-block
            // Overflow containers stay mounted without 250 ms retire/remount churn (while tables
            // continue retiring offscreen).
            .textual.viewportOverflowRendering(in: "readerViewport", viewportHeight: viewportHeight,
                                               retiresOffscreenCodeBlocks: false)
            .textual.structuredTextSelectionGroup(selections)
            .padding(20)
            // A wide iPad window keeps lines at a comfortable length.
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onScrollGeometryChange(for: CGRect.self, of: \.visibleRect) { _, _ in
            refresh()
            record()
        }
        .onScrollPhaseChange { before, phase in
            keeper.userIsScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
            keeper.isMoving = phase != .idle
            keeper.fingerIsDown = phase == .tracking || phase == .interacting
            let came = keeper.fingerIsDown && before != .tracking && before != .interacting
            if came { keeper.fingerCame() }
            resting = phase == .idle
            if resting { keeper.forgetLanding() }
            // A finger that comes down and stays still moves nothing, and nothing else would ask.
            if resting || came { refresh() }
        }
        // Changes nothing about where a scroll stops; it is how the keeper learns where that is.
        .scrollTargetBehavior(LongDocumentLanding(keeper: keeper))
        // Pieces come one at a time; the next follows the last without waiting for a scroll. Once
        // the screen is full and the document at rest there is no hurry, and the main thread is left
        // free between them for a finger arriving.
        .onChange(of: mounted) { _, _ in
            Task { @MainActor in
                if resting || keeper.hasNearlyStopped, !keeper.isHolding, keeper.screenIsWithin(mounted) {
                    prehighlightNextRestPiece()
                    try? await Task.sleep(for: .milliseconds(30))
                }
                refresh()
            }
        }
        .onChange(of: apart) { _, _ in
            Task { @MainActor in refresh() }
        }
        // A Find result or a heading asked for is where the reader now means to be: a place still
        // being held from opening, or through a turn of the device, is where the pieces would go on
        // being built, leaving none here, and where a change of layout would draw the screen back.
        .onChange(of: navigation?.pendingRevealID) { _, id in
            if id != nil { keeper.letGo() }
        }
        .onAppear {
            let parts = parts, pieces = pieces, prehighlighter = prehighlighter
            keeper.onLandingPredicted = { [weak prehighlighter] indices in
                prehighlighter?.prehighlight(indices: indices, in: parts, pieces: pieces)
            }
            restore()
        }
        .onDisappear {
            keeper.onLandingPredicted = nil
            prehighlighter.cancel()
        }
    }

    /// The first piece, before the first layout says which are near.
    private var held: Range<Int> { mounted.isEmpty ? 0..<min(parts.count, 1) : mounted }

    /// Pieces with views wherever the screen is: one with a selection, and the one holding a Find
    /// result or heading on its way to being shown. The renderer scrolls to the exact range once
    /// that piece has views, as it does in a document laid out at once.
    private var kept: Set<Int> {
        guard navigation?.pendingRevealID != nil, let reveal = navigation?.reveal, !reveal.inSource,
              let part = reveal.target.partID, parts.indices.contains(part) else { return selected }
        return selected.union([part])
    }

    /// A piece takes a frame or more to build, which a scroll in flight shows as a stutter. So the
    /// pieces within some screens are built while the document is at rest, where a flick ends, and
    /// stay built for a flick back. A scroll in flight that will stop beyond them builds the pieces
    /// it will stop among, and none of those it passes too fast to read; once it is near, what lies
    /// between the screen and where it stops; and under a finger, what is within one screen.
    private func refresh() {
        let screen = max(viewportHeight, 400)
        if !resting, let next = keeper.ahead(holding: apart, beside: mounted) {
            if next != apart { apart = next }
            return
        }
        var held = mounted
        if !apart.isEmpty {
            let settled = keeper.settled(held, apart: apart, keep: screen * LongDocument.keptScreens)
            held = settled.held
            if settled.apart != apart { apart = settled.apart }
            // The same views under the other name, so at once: left for the step below, which can
            // wait, the pieces handed over would have neither and be built again.
            if held != mounted { mounted = held }
        }
        // A scroll that has all but stopped moves too little for a frame missed to show.
        let calm = resting || keeper.hasNearlyStopped
        // Scrolling asks every frame, and so does a piece built above the screen as the screen is
        // kept still around it; the pieces further out come no faster than one after a pause. The
        // pause runs from when the last piece had its views: building one takes as long as the
        // pause, which counted from the asking would be over before it began.
        if calm, !keeper.isHolding, CACurrentMediaTime() - max(stepped, keeper.changed) < 0.025, keeper.screenIsWithin(held) {
            // Asked again once the pause is over. With the document still nothing else would, and
            // a scroll that ended a moment after a piece was built would leave it at that.
            lookAgain()
            return
        }
        // Asked again until the finger has stayed, slowed or gone.
        if keeper.fingerMayFlickOn {
            lookAgain()
            return
        }
        // A finger that has just come down may be flicking on: what it can't yet see waits a moment.
        let reach = calm ? screen * LongDocument.restScreens : keeper.knowsLanding || keeper.fingerHasJustCome ? 0 : screen
        let wanted = keeper.wanted(holding: held, reach: reach, keep: screen * LongDocument.keptScreens)
        if wanted != mounted { stepped = CACurrentMediaTime(); mounted = wanted }
    }

    private func lookAgain() {
        guard !keeper.isOwedALook else { return }
        keeper.isOwedALook = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(30))
            keeper.isOwedALook = false
            refresh()
        }
    }

    /// The parts with views, in the order of the document.
    private func shown(kept: Set<Int>) -> [MarkdownPart] {
        Set(held).union(apart).union(kept).union(images).sorted().compactMap { parts.indices.contains($0) ? parts[$0] : nil }
    }

    private func prehighlightNextRestPiece() {
        let screen = max(viewportHeight, 400)
        let next = keeper.wanted(holding: mounted, reach: screen * LongDocument.restScreens, keep: screen * LongDocument.keptScreens)
        guard next != mounted else { return }
        let added = next.filter { !mounted.contains($0) && pieces.indices.contains($0) && pieces[$0].codeBlocks > 0 }
        guard !added.isEmpty else { return }
        prehighlighter.prehighlight(indices: added, in: parts, pieces: pieces)
    }

    private func restore() {
        guard !keeper.isHolding, navigation?.pendingRevealID == nil else { return }
        let width = keeper.layout.width > 0 ? keeper.layout.width : 350
        if let place = LongDocumentPlace.saved(position.overflowGeometry.snapshot, in: parts, width: width, fontSize: fontSize) {
            mounted = place.piece..<place.piece + 1
            keeper.hold(place)
        } else if position.rendered.y > 1, !pieces.isEmpty {
            // Bounded fallback when an upgraded or unmappable anchor cannot be resolved to a piece:
            // estimate the piece corresponding to the saved vertical coordinate instead of snapping to top.
            let estimate = LongDocumentEstimate(width: 390, fontSize: fontSize)
            let heights = pieces.map {
                estimate.height(blocks: $0.blocks, characters: $0.length,
                                codeBlocks: $0.codeBlocks, codeLines: $0.codeLines,
                                proseCharacters: $0.proseLength)
            }
            let gaps = pieces.indices.map { $0 == 0 ? CGFloat(0) : fontSize * 0.8 }
            let estimatedLayout = LongDocumentLayout(heights: heights, gaps: gaps, width: 390)
            let clampedY = min(position.rendered.y, max(0, estimatedLayout.height - max(viewportHeight, 400)))
            if let place = estimatedLayout.place(at: clampedY) {
                mounted = place.piece..<place.piece + 1
                keeper.hold(place)
            }
        }
    }

    private func record() {
        // A place being restored, or a result being revealed, isn't yet where the reader is.
        guard keeper.isAttached, !keeper.isHolding, navigation?.pendingRevealID == nil else { return }
        let y = keeper.scrolled
        position.overflowGeometry.snapshot = y > 1 ? keeper.place().map { LongDocumentPlace.snapshot($0, in: parts) } : nil
        if abs(position.rendered.y - y) >= 0.5 { position.rendered = CGPoint(x: 0, y: y) }
    }
}

/// Owns the cancellable speculative off-main code pre-highlighting task separately from
/// `LongDocumentKeeper` so landing callbacks never form a retain cycle back to the view state.
@MainActor final class LongDocumentPrehighlighter {
    private var task: Task<Void, Never>?

    deinit { task?.cancel() }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func prehighlight(indices: [Int], in parts: [MarkdownPart], pieces: [LongDocumentStack.Piece]) {
        // Always cancel stale prefetch work even when the new target is empty.
        task?.cancel()
        task = nil
        let documents = indices.compactMap { index -> AttributedString? in
            guard parts.indices.contains(index), pieces.indices.contains(index),
                  pieces[index].codeBlocks > 0,
                  case .text(let attributed) = parts[index].content else { return nil }
            return attributed
        }
        guard !documents.isEmpty else { return }
        task = Task.detached(priority: .utility) {
            for document in documents {
                guard !Task.isCancelled else { return }
                await StructuredText.prehighlightCodeBlocks(in: document)
            }
        }
    }
}

/// A place in a long document as the reading history keeps it: cut-independent stretch + character
/// offset for text pieces, or image ordinal for images, with migration from legacy `"piece"` anchors.
enum LongDocumentPlace {
    static let kind = LongDocument.placeKind

    static func snapshot(_ place: LongDocumentLayout.Place, in parts: [MarkdownPart]) -> OverflowGeometryCache.Snapshot {
        let clamped = min(1, max(0, Double(place.fraction)))
        if parts.indices.contains(place.piece), let piece = parts[place.piece].piece {
            let count = max(1, piece.characters)
            let exact = Double(count) * clamped
            let offset = min(count - 1, max(0, Int(exact.rounded(.down))))
            let remainder = min(1, max(0, exact - Double(offset)))
            return .init(kind: kind, ordinal: piece.stretch,
                         character: piece.charactersBefore + offset,
                         fraction: remainder, viewportY: 0)
        }
        if parts.indices.contains(place.piece) {
            let imageOrdinal = parts[..<place.piece].reduce(0) { total, part in
                if case .image = part.content { return total + 1 }
                return total
            }
            return .init(kind: "image", ordinal: imageOrdinal, character: 0, fraction: clamped, viewportY: 0)
        }
        return .init(kind: LongDocument.legacyPlaceKind, ordinal: place.piece, character: 0, fraction: clamped, viewportY: 0)
    }

    private enum EstimatedBlockKind { case prose, mathCodeBlock, codeBlock, table }
    private struct EstimatedBlock {
        var kind: EstimatedBlockKind
        var utf16Length: Int
        var heightWeight: Double
    }

    /// Estimates relative rendered vertical heights for the ordered blocks of a text part using
    /// the same line/block proportions as `LongDocumentEstimate`, so legacy `"prose"` and
    /// `"overflow"` fractions land near the real visual position even when a piece mixes tall
    /// short-line code listings or tables with long prose paragraphs. Matches `BlockContent` by
    /// treating `math`-fenced code blocks as non-overflow `MathCodeBlock` attachments (1 UTF-16 unit).
    private static func estimatedBlocks(
        in attributed: AttributedString,
        width: CGFloat,
        fontSize: CGFloat
    ) -> [EstimatedBlock] {
        let safeFont = max(8, Double(fontSize))
        let perLine = max(8.0, Double(width) / (safeFont * 0.5))
        var result: [EstimatedBlock] = []

        var currentKind: EstimatedBlockKind?
        var currentID: Int?
        var currentUTF16 = 0
        var codeNewlines = 0
        var codeNonEmpty = false
        var codeLastScalarIsLF = false
        var tableRowIDs: Set<Int> = []

        func flush() {
            guard let kind = currentKind else { return }
            let weight: Double
            let effectiveUTF16: Int
            switch kind {
            case .codeBlock:
                let lines: Int
                if codeNonEmpty {
                    let effectiveNewlines = codeLastScalarIsLF ? codeNewlines - 1 : codeNewlines
                    lines = max(1, effectiveNewlines + 1)
                } else {
                    lines = 1
                }
                weight = Double(lines) * safeFont * 1.33 + (24.0 + safeFont * 0.9)
                effectiveUTF16 = currentUTF16
            case .mathCodeBlock:
                // Rendered by Textual's MathCodeBlock as a single "\u{FFFC}" attachment paragraph
                // outside Overflow.
                weight = safeFont * 2.5 + safeFont * 0.8
                effectiveUTF16 = 1
            case .table:
                weight = Double(max(1, tableRowIDs.count)) * safeFont * 2.2 + (16.0 + safeFont * 0.9)
                effectiveUTF16 = currentUTF16
            case .prose:
                let lines = Double(currentUTF16) / perLine + 0.5
                weight = lines * safeFont * 1.5 + safeFont * 0.8
                effectiveUTF16 = currentUTF16
            }
            result.append(EstimatedBlock(kind: kind, utf16Length: effectiveUTF16, heightWeight: max(1, weight)))
            currentKind = nil
            currentID = nil
            currentUTF16 = 0
            codeNewlines = 0
            codeNonEmpty = false
            codeLastScalarIsLF = false
            tableRowIDs.removeAll(keepingCapacity: true)
        }

        for run in attributed.runs {
            let components = run.presentationIntent?.components ?? []
            let blockComponent = components.first {
                switch $0.kind {
                case .codeBlock, .table: true
                default: false
                }
            }
            let kind: EstimatedBlockKind
            let identity: Int
            if let blockComponent {
                switch blockComponent.kind {
                case .codeBlock(let languageHint) where languageHint?.lowercased() == "math":
                    kind = .mathCodeBlock
                case .codeBlock:
                    kind = .codeBlock
                default:
                    kind = .table
                }
                identity = blockComponent.identity
            } else {
                kind = .prose
                identity = components.first?.identity ?? -1
            }

            if currentKind != kind || currentID != identity {
                flush()
                currentKind = kind
                currentID = identity
            }

            for scalar in attributed[run.range].unicodeScalars {
                currentUTF16 += scalar.utf16.count
                if kind == .codeBlock {
                    codeNonEmpty = true
                    if scalar.value == 0x0A {
                        codeNewlines += 1
                        codeLastScalarIsLF = true
                    } else {
                        codeLastScalarIsLF = false
                    }
                }
            }
            if kind == .table {
                if let row = components.first(where: {
                    switch $0.kind {
                    case .tableHeaderRow, .tableRow: true
                    default: false
                    }
                }) {
                    tableRowIDs.insert(row.identity)
                }
            }
        }
        flush()
        return result
    }

    static func saved(
        _ snapshot: OverflowGeometryCache.Snapshot?,
        in parts: [MarkdownPart],
        width: CGFloat = 350,
        fontSize: CGFloat = 17
    ) -> LongDocumentLayout.Place? {
        guard let snapshot else { return nil }
        if snapshot.kind == kind {
            let candidates = parts.filter { $0.piece?.stretch == snapshot.ordinal }
            guard let part = candidates.last(where: { ($0.piece?.charactersBefore ?? 0) <= snapshot.character }) ?? candidates.first,
                  let piece = part.piece else { return nil }
            let within = (Double(snapshot.character - piece.charactersBefore) + snapshot.fraction) / Double(max(1, piece.characters))
            return .init(piece: part.id, fraction: CGFloat(min(1, max(0, within))))
        }
        if snapshot.kind == "image" {
            let images = parts.filter { if case .image = $0.content { return true }; return false }
            guard images.indices.contains(snapshot.ordinal) else { return nil }
            return .init(piece: images[snapshot.ordinal].id, fraction: CGFloat(min(1, max(0, snapshot.fraction))))
        }
        if snapshot.kind == LongDocument.legacyPlaceKind {
            return LongDocument.legacyPlace(forLegacyPart: snapshot.ordinal, fraction: snapshot.fraction, in: parts)
        }
        // A place saved on a code block or table when the document was laid out at once.
        // Map the block-relative fraction into the block's estimated vertical span inside its piece.
        if snapshot.kind == "overflow" {
            guard snapshot.ordinal >= 0 else { return nil }
            var overflowIndex = 0
            for part in parts {
                guard case .text(let attributed) = part.content else { continue }
                let blocks = estimatedBlocks(in: attributed, width: width, fontSize: fontSize)
                let totalWeight = max(1.0, blocks.reduce(0.0) { $0 + $1.heightWeight })
                var weightBefore = 0.0
                for block in blocks {
                    if block.kind == .codeBlock || block.kind == .table {
                        if overflowIndex == snapshot.ordinal {
                            let clampedBlockFraction = min(1, max(0, snapshot.fraction))
                            let piecePos = weightBefore + block.heightWeight * clampedBlockFraction
                            return .init(piece: part.id, fraction: CGFloat(min(1, max(0, piecePos / totalWeight))))
                        }
                        overflowIndex += 1
                    }
                    weightBefore += block.heightWeight
                }
            }
            return nil
        }
        // A place saved when the document was laid out at once: UTF-16 offset into the outer
        // prose selection model of one stretch between images (which excludes code blocks and
        // tables hosted inside their own Overflow selection models, while MathCodeBlock renders
        // inline as a single "\u{FFFC}" attachment). Map the prose offset through height-weighted
        // blocks so a paragraph following a tall short-line code listing lands at the rendered
        // prose position rather than inside the listing.
        guard snapshot.kind == "prose" else { return nil }
        let candidates = parts.filter { $0.piece?.stretch == snapshot.ordinal }
        guard !candidates.isEmpty else { return nil }
        let targetUTF16 = max(0, snapshot.character)
        var utf16Before = 0
        var lastProseCandidate: (part: MarkdownPart, lastProseEndWeight: Double, totalWeight: Double)?
        for part in candidates {
            guard case .text(let attributed) = part.content else { continue }
            let blocks = estimatedBlocks(in: attributed, width: width, fontSize: fontSize)
            if blocks.allSatisfy({ $0.kind == .prose }) {
                let partUTF16 = blocks.reduce(0) { $0 + $1.utf16Length }
                guard partUTF16 > 0 else { continue }
                if targetUTF16 < utf16Before + partUTF16 {
                    let within = CGFloat(targetUTF16 - utf16Before) / CGFloat(partUTF16)
                    return .init(piece: part.id, fraction: min(1, max(0, within)))
                }
                lastProseCandidate = (part, Double(partUTF16), Double(partUTF16))
                utf16Before += partUTF16
                continue
            }
            let totalWeight = max(1.0, blocks.reduce(0.0) { $0 + $1.heightWeight })
            var weightBefore = 0.0
            var partProseUTF16 = 0
            var lastProseEndWeight = 0.0
            for block in blocks {
                if block.kind == .prose || block.kind == .mathCodeBlock {
                    if targetUTF16 >= utf16Before + partProseUTF16,
                       targetUTF16 < utf16Before + partProseUTF16 + block.utf16Length {
                        let withinBlock = Double(targetUTF16 - (utf16Before + partProseUTF16)) / Double(max(1, block.utf16Length))
                        let piecePos = weightBefore + block.heightWeight * withinBlock
                        return .init(piece: part.id, fraction: CGFloat(min(1, max(0, piecePos / totalWeight))))
                    }
                    partProseUTF16 += block.utf16Length
                    lastProseEndWeight = weightBefore + block.heightWeight
                }
                weightBefore += block.heightWeight
            }
            guard partProseUTF16 > 0 else { continue }
            lastProseCandidate = (part, lastProseEndWeight, totalWeight)
            utf16Before += partProseUTF16
        }
        if let last = lastProseCandidate {
            return .init(piece: last.part.id, fraction: CGFloat(min(1, max(0, last.lastProseEndWeight / last.totalWeight))))
        }
        return nil
    }
}

/// One piece with views. It reports whether it holds a selection and the spacing its outer blocks ask for.
private struct LongDocumentSlot<Content: View>: View, Equatable {
    let part: MarkdownPart
    /// The content is built for a part and a viewport; one view serves a document, whose parts
    /// don't change. What the content observes, such as a Find result, builds it again by itself.
    let viewportHeight: CGFloat
    @ViewBuilder let content: () -> Content
    let selection: (Bool) -> Void
    let spacing: (StructuredText.BlockSpacing) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.part.id == rhs.part.id && lhs.viewportHeight == rhs.viewportHeight
    }

    var body: some View {
        content()
            .textual.structuredTextFragment(part.piece.map {
                .init(continuesListBefore: $0.continuesListBefore, continuesListAfter: $0.continuesListAfter)
            })
            .onPreferenceChange(StructuredText.EdgeSpacingKey.self) { value in
                Task { @MainActor in spacing(value) }
            }
            .onPreferenceChange(StructuredText.SelectionKey.self) { value in
                Task { @MainActor in selection(value) }
            }
    }
}

/// Stacks the pieces: each one with views at the height it takes, and space for each one without at
/// the height the keeper has for it, with the space between two pieces that their outer blocks ask
/// for. Its subviews are the pieces with views only; the rest is arithmetic.
struct LongDocumentStack: Layout {
    struct Piece: Equatable {
        var isImage: Bool
        var blocks: Int
        var cost: Int
        var aheadWeight: Int
        var length: Int
        var codeBlocks: Int
        var codeLines: Int
        var proseLength: Int
        var isProseOnly: Bool
        init(_ part: MarkdownPart) {
            if case .image = part.content { isImage = true } else { isImage = false }
            blocks = part.piece?.blocks ?? 1
            cost = part.piece?.cost ?? 1
            length = part.piece?.length ?? 0
            codeBlocks = part.piece?.codeBlocks ?? 0
            codeLines = part.piece?.codeLines ?? 0
            proseLength = part.piece?.proseLength ?? length
            isProseOnly = part.piece?.isProseOnly ?? false
            aheadWeight = LongDocument.aheadWeight(cost: cost, codeLines: codeLines)
        }
    }
    struct IndexKey: LayoutValueKey { static let defaultValue = -1 }
    /// The last arrangement, for the several times one layout pass asks for the same one.
    struct Cache {
        var width: CGFloat = -1
        var fontSize: CGFloat = -1
        var generation = -1
        var heights: [Int: CGFloat] = [:]
        var layout = LongDocumentLayout()
    }
    struct Arrangement {
        var layout: LongDocumentLayout
        /// The height of each piece with views.
        var heights: [Int: CGFloat]
    }

    let keeper: LongDocumentKeeper
    let pieces: [Piece]
    let fontSize: CGFloat
    /// Not read: a change in it has the stack laid out again with the spacing the keeper now has.
    let spacingRevision: Int

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let width = proposal.width, width > 0, width.isFinite else { return .zero }
        return CGSize(width: width, height: arrange(subviews, width: width, cache: &cache).layout.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard bounds.width > 0 else { return }
        let arranged = arrange(subviews, width: bounds.width, cache: &cache)
        let layout = arranged.layout
        MainActor.assumeIsolated {
            keeper.commit(layout, measured: arranged.heights.filter { !pieces[$0.key].isImage }, fontSize: fontSize, pieces: pieces)
        }
        for subview in subviews {
            let index = subview[IndexKey.self]
            guard index >= 0, index < layout.tops.count else { continue }
            subview.place(at: CGPoint(x: bounds.minX, y: bounds.minY + layout.tops[index]),
                          proposal: .init(width: bounds.width, height: layout.heights[index]))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat, cache: inout Cache) -> Arrangement {
        var heights: [Int: CGFloat] = [:]
        for subview in subviews {
            let index = subview[IndexKey.self]
            guard pieces.indices.contains(index) else { continue }
            heights[index] = subview.sizeThatFits(.init(width: width, height: nil)).height
        }
        let remembered = MainActor.assumeIsolated { keeper.heights(width: width, fontSize: fontSize) }
        if cache.width == width, cache.fontSize == fontSize, cache.generation == remembered.generation, cache.heights == heights {
            return .init(layout: cache.layout, heights: heights)
        }
        var all: [CGFloat] = [], gaps: [CGFloat] = []
        all.reserveCapacity(pieces.count); gaps.reserveCapacity(pieces.count)
        var below: CGFloat?
        for (index, piece) in pieces.enumerated() {
            // What the piece asked for when it last had views, which it need not have now.
            let edge = remembered.edges[index] ?? StructuredText.BlockSpacing()
            if index == 0 { gaps.append(0) }
            else if piece.isImage || pieces[index - 1].isImage { gaps.append(12) }
            // As between two blocks of one document: the larger of what the two ask for.
            else { gaps.append([below, edge.top].compactMap(\.self).max() ?? fontSize * 0.8) }
            below = edge.bottom
            all.append(heights[index] ?? remembered.height(index, piece))
        }
        let layout = LongDocumentLayout(heights: all, gaps: gaps, width: width)
        cache = .init(width: width, fontSize: fontSize, generation: remembered.generation, heights: heights, layout: layout)
        return .init(layout: layout, heights: heights)
    }
}

/// Holds what the stack last laid out, and moves the scroll view with it. When a piece above the
/// screen takes its real height, everything under it moves; the keeper moves the scroll position by
/// as much within the same frame, so what is on screen stays where it was.
@MainActor final class LongDocumentKeeper {
    struct Heights: Sendable {
        var measured: [Int: CGFloat]
        /// The spacing the outer blocks of each piece last asked for.
        var edges: [Int: StructuredText.BlockSpacing]
        var estimate: LongDocumentEstimate
        /// Changes whenever anything else here does.
        var generation: Int
        func height(_ index: Int, _ piece: LongDocumentStack.Piece) -> CGFloat {
            measured[index] ?? estimate.height(blocks: piece.blocks, characters: piece.length,
                                               codeBlocks: piece.codeBlocks, codeLines: piece.codeLines,
                                               proseCharacters: piece.proseLength)
        }
    }
    private struct Hold {
        var place: LongDocumentLayout.Place
        var until: CFTimeInterval
        let limit: CFTimeInterval
    }

    private(set) var layout = LongDocumentLayout()
    private var fontSize: CGFloat = 0
    /// The height each piece last had with views, at `layout.width` and `fontSize`; none survive a
    /// change of either.
    private var measured: [Int: CGFloat] = [:]
    private var edges: [Int: (spacing: StructuredText.BlockSpacing, fontSize: CGFloat)] = [:]
    private var generation = 0
    /// The pieces with views at the last layout, whose heights may not have settled.
    private var shown: Set<Int> = []
    private var correction: CGFloat = 1
    private var costs: [Int] = []
    private var aheadWeights: [Int] = []
    /// Called when a flick's landing zone is known so off-main code highlighting can warm it
    /// during the wait before landing pieces mount.
    var onLandingPredicted: (([Int]) -> Void)?
    private weak var scroll: UIScrollView?
    private weak var bridge: UIView?
    /// A move of the scroll position owed for a layout not yet on screen.
    private var pending: CGFloat = 0
    private var hold: Hold?
    /// Where the top of the screen will be, in the stack, when the scroll in flight stops.
    private var landing: CGFloat?
    var userIsScrolling = false { didSet { if userIsScrolling { hold = nil } } }
    /// Moves made to keep the screen still, for tests.
    private(set) var corrections = 0
    /// When a piece last gained or lost its views.
    private(set) var changed: CFTimeInterval = 0
    /// The pieces wanted are to be looked at again once the pause between them is over.
    var isOwedALook = false
    /// A finger on the document, or a scroll on its way somewhere.
    var isMoving = false
    /// A finger on the document.
    var fingerIsDown = false
    /// How fast the finger is taken to be moving, in points a second, for tests: they have no finger.
    var fingerSpeedForTests: CGFloat?
    private var pieces: [LongDocumentStack.Piece] = []
    private let sketch = LongDocumentSketch()
    private var watch: NSKeyValueObservation?
    /// When the finger last left a scroll to go where it was going.
    private var launched: CFTimeInterval = 0
    /// Where the scroll position last was, when it last changed, and its observed offset speed (pt/s).
    private var moved: (y: CGFloat, at: CFTimeInterval) = (0, 0)
    private var observedSpeed: CGFloat = 0

    var isAttached: Bool { scroll != nil }
    var isHolding: Bool { activeHold != nil }
    /// How far the document is scrolled from its top.
    var scrolled: CGFloat { scroll.map { max(0, $0.contentOffset.y + $0.adjustedContentInset.top) } ?? 0 }
    private var activeHold: Hold? {
        guard let hold else { return nil }
        if CACurrentMediaTime() > min(hold.until, hold.limit) { self.hold = nil; return nil }
        return hold
    }

    func heights(width: CGFloat, fontSize: CGFloat) -> Heights {
        var estimate = LongDocumentEstimate(width: width, fontSize: fontSize)
        var currentEdges: [Int: StructuredText.BlockSpacing] = [:]
        currentEdges.reserveCapacity(edges.count)
        for (idx, entry) in edges where abs(entry.fontSize - fontSize) < 0.01 {
            currentEdges[idx] = entry.spacing
        }
        guard abs(width - layout.width) < 0.5, fontSize == self.fontSize else {
            return .init(measured: [:], edges: currentEdges, estimate: estimate, generation: generation)
        }
        estimate.correction = correction
        return .init(measured: measured, edges: currentEdges, estimate: estimate, generation: generation)
    }

    /// The top of the screen within the stack, once the moves owed have been made.
    private var top: CGFloat? {
        guard let scroll, let bridge, bridge.window != nil else { return nil }
        return scroll.contentOffset.y + scroll.adjustedContentInset.top - bridge.convert(CGPoint.zero, to: scroll).y + pending
    }

    /// Keeps the spacing the outer blocks of a piece ask for; true only if a collapsed seam gap
    /// differs from what `layout` actually arranged (preventing small cumulative drift).
    func note(_ asked: StructuredText.BlockSpacing, for index: Int, fontSize currentFont: CGFloat) -> Bool {
        // A piece losing its views reports nothing in place of what it asked: that stays known.
        guard asked != StructuredText.BlockSpacing() else { return false }
        if let existing = edges[index], existing.spacing == asked, abs(existing.fontSize - currentFont) < 0.01 {
            return false
        }
        edges[index] = (asked, currentFont)
        guard !pieces.isEmpty, currentFont > 0, layout.tops.count == pieces.count, layout.heights.count == pieces.count else {
            generation += 1
            return true
        }
        func edgeFor(_ i: Int) -> StructuredText.BlockSpacing {
            guard let entry = edges[i], abs(entry.fontSize - currentFont) < 0.01 else { return .init() }
            return entry.spacing
        }
        func seamGap(upper: StructuredText.BlockSpacing, lower: StructuredText.BlockSpacing) -> CGFloat {
            [upper.bottom, lower.top].compactMap(\.self).max() ?? currentFont * 0.8
        }
        func arrangedGap(before i: Int) -> CGFloat {
            layout.tops[i] - (layout.tops[i - 1] + layout.heights[i - 1])
        }
        var changed = false
        if index > 0, index < pieces.count, !pieces[index].isImage, !pieces[index - 1].isImage {
            let wanted = seamGap(upper: edgeFor(index - 1), lower: asked)
            if abs(arrangedGap(before: index) - wanted) >= 0.5 {
                changed = true
            }
        }
        if index + 1 < pieces.count, !pieces[index].isImage, !pieces[index + 1].isImage {
            let wanted = seamGap(upper: asked, lower: edgeFor(index + 1))
            if abs(arrangedGap(before: index + 1) - wanted) >= 0.5 {
                changed = true
            }
        }
        guard changed else { return false }
        generation += 1
        return true
    }

    func commit(_ new: LongDocumentLayout, measured now: [Int: CGFloat], fontSize: CGFloat, pieces: [LongDocumentStack.Piece]) {
        let old = layout
        // After whatever this layout moves: a piece given its views is drawn no longer.
        defer { sketchMissing() }
        if self.pieces.count != pieces.count { self.pieces = pieces }
        let fontChanged = fontSize != self.fontSize
        let reflowed = abs(old.width - new.width) >= 0.5 || fontChanged
        if fontChanged {
            edges = edges.filter { abs($0.value.fontSize - fontSize) < 0.01 }
        }
        if reflowed { measured = [:]; correction = 1; generation += 1 }
        for (index, height) in now where measured[index] != height { measured[index] = height; generation += 1 }
        let showing = Set(now.keys), before = shown
        if showing != before { changed = CACurrentMediaTime() }
        if showing != shown || reflowed {
            shown = showing
            let was = correction
            calibrate(LongDocumentEstimate(width: new.width, fontSize: fontSize), pieces: pieces)
            if correction != was { generation += 1 }
        }
        layout = new; self.fontSize = fontSize
        if costs.count != pieces.count {
            costs = pieces.map(\.cost)
            aheadWeights = pieces.map(\.aheadWeight)
        }
        guard new != old, let current = top else { return }
        if reflowed, activeHold == nil, !old.isEmpty, current > 1, let place = old.place(at: current) {
            // A turned device or a new text size moves everything; the place read is held until
            // the pieces around it have settled at their new heights.
            let now = CACurrentMediaTime()
            hold = .init(place: place, until: now + 1, limit: now + 5)
        }
        var wanted: CGFloat?
        if var held = activeHold {
            wanted = new.y(of: held.place)
            held.until = min(held.limit, max(held.until, CACurrentMediaTime() + 0.35))
            hold = held
        } else if !old.isEmpty, !reflowed {
            // Text on screen before and still: not a piece given its views by this layout.
            wanted = new.top(keeping: current, viewport: scroll?.bounds.height ?? 0, from: old) {
                before.contains($0) && showing.contains($0) || ($0 < pieces.count && pieces[$0].isImage)
            }
        }
        guard let wanted, abs(wanted - current) >= 0.5 else { return }
        pending += wanted - current
        // A scroll in flight goes as far as it was going to, from wherever it has been moved to.
        if let landing { self.landing = landing + wanted - current }
        corrections += 1
        // Applied as UIKit lays out this frame, after the stack and before anything is drawn.
        bridge?.setNeedsLayout()
    }

    /// Sets how far the estimates are out from the pieces measured and since let go, whose heights
    /// had settled. A script with wide characters, or a document of code, is far from the estimate
    /// for prose. A small difference isn't worth moving every piece not yet shown.
    private func calibrate(_ estimate: LongDocumentEstimate, pieces: [LongDocumentStack.Piece]) {
        var heights: CGFloat = 0, estimates: CGFloat = 0, count = 0
        for (index, height) in measured where !shown.contains(index) && index < pieces.count {
            heights += height
            estimates += estimate.height(blocks: pieces[index].blocks, characters: pieces[index].length,
                                         codeBlocks: pieces[index].codeBlocks, codeLines: pieces[index].codeLines,
                                         proseCharacters: pieces[index].proseLength)
            count += 1
        }
        guard count >= 4, estimates > 0, heights > 0 else { return }
        let ratio = min(3, max(1 / 3, heights / estimates))
        if abs(ratio / correction - 1) > 0.1 { correction = ratio }
    }

    func applyPending() {
        guard pending != 0, let scroll else { pending = 0; return }
        let move = pending
        pending = 0
        // The property, unlike `setContentOffset(_:animated:)`, leaves a scroll in flight to go on.
        scroll.contentOffset.y = max(-scroll.adjustedContentInset.top, scroll.contentOffset.y + move)
    }


    func attach(_ view: UIView) {
        bridge = view
        let before = scroll
        var ancestor = view.superview
        while let value = ancestor {
            if let value = value as? UIScrollView { scroll = value; break }
            ancestor = value.superview
        }
        if scroll !== before || watch == nil {
            // As the position changes, in the same frame, which is sooner than SwiftUI tells of it.
            watch = scroll?.observe(\.contentOffset) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.positionChanged() }
            }
        }
        seek()
    }

    private func positionChanged() {
        if let y = scroll?.contentOffset.y, y != moved.y {
            let now = CACurrentMediaTime()
            let dt = now - moved.at
            observedSpeed = (moved.at > 0 && dt > 0.001 && dt < 0.1) ? abs(y - moved.y) / CGFloat(dt) : 0
            moved = (y, now)
        }
        sketchMissing()
    }

    /// Draws the lines of the pieces a scroll is crossing that have no views. A flick carries the
    /// screen past more text than can be built on the way, and what isn't built would be bare
    /// screen: at that speed lines of grey are what text looks like. One drawn stays until its
    /// piece has views, as a scroll caught by a finger gives it, or is off the screen; none is
    /// begun with the document still, when the pieces themselves are a moment away.
    func sketchMissing() {
        guard let scroll, let bridge, bridge.window != nil, let top, !layout.isEmpty, activeHold == nil else { sketch.clear(); return }
        // A screen either side, for a scroll that covers that much in a frame.
        let screen = scroll.bounds.height, from = top - screen, to = top + screen * 2
        var frames: [Int: CGRect] = [:]
        for index in layout.pieces(from: from, to: to) where !shown.contains(index) && index < pieces.count && !pieces[index].isImage {
            guard isMoving || sketch.has(index) else { continue }
            frames[index] = CGRect(x: 0, y: layout.tops[index], width: layout.width, height: layout.heights[index])
        }
        guard !frames.isEmpty || !sketch.isEmpty else { return }
        let estimate = LongDocumentEstimate(width: layout.width, fontSize: fontSize)
        let color = UIColor.label.resolvedColor(with: bridge.traitCollection).withAlphaComponent(LongDocumentSketch.strength).cgColor
        sketch.show(frames, from: from, to: to, on: bridge.layer, color: color) { [pieces] index, height in
            estimate.lines(piece: index, blocks: pieces[index].blocks, characters: pieces[index].length, height: height)
        }
    }

    /// Ends a hold, for a move made on purpose to somewhere else.
    func letGo() {
        // What was owed towards the place held is owed no longer.
        if hold != nil { pending = 0 }
        hold = nil; landing = nil
    }

    /// Keeps `place` at the top of the screen while the pieces around it take their heights, for at
    /// most `limit` seconds, or until the reader scrolls.
    func hold(_ place: LongDocumentLayout.Place, limit: CFTimeInterval = 5) {
        let now = CACurrentMediaTime()
        hold = .init(place: place, until: now + 1, limit: now + limit)
        seek()
    }

    private func seek() {
        guard let held = activeHold, let top, let wanted = layout.y(of: held.place), abs(wanted - top) >= 0.5 else { return }
        pending += wanted - top
        bridge?.setNeedsLayout()
    }

    /// The place at the top of the screen.
    func place() -> LongDocumentLayout.Place? { top.flatMap { layout.place(at: $0) } }

    /// Whether every piece on screen is among `current`.
    func screenIsWithin(_ current: Range<Int>) -> Bool {
        guard !layout.isEmpty, let scroll, let top else { return false }
        let visible = layout.pieces(from: top, to: top + scroll.bounds.height - scroll.adjustedContentInset.top)
        return visible.clamped(to: current) == visible
    }

    /// Notes where a scroll will stop, as the finger leaves it: `offset` is how far the document
    /// will then be scrolled from its top.
    func willStop(at offset: CGFloat) {
        guard let scroll, let bridge, bridge.window != nil else { landing = nil; return }
        let target = offset - bridge.convert(CGPoint.zero, to: scroll).y + pending
        landing = target
        launched = CACurrentMediaTime()
        if !layout.isEmpty, let currentTop = top, let onLandingPredicted {
            let stop = layout.pieces(from: target, to: target + height)
            let zone = layout.landing(from: currentTop, at: target, viewport: height)
            // Prioritize the stopping screen first, then approach pieces, bounded to a few pieces.
            var ordered: [Int] = []
            for index in stop where !shown.contains(index) { ordered.append(index) }
            for index in zone where !stop.contains(index) && !shown.contains(index) { ordered.append(index) }
            // Always notify so stale code prefetch cancels even on prose-only or already-shown landings.
            onLandingPredicted(Array(ordered.prefix(6)))
        }
    }

    func forgetLanding() { landing = nil }

    private var height: CGFloat { scroll.map { $0.bounds.height - $0.adjustedContentInset.top } ?? 0 }

    private var touched: CFTimeInterval = 0
    /// Where the scroll it caught was going no longer says where this one will stop.
    func fingerCame() { touched = CACurrentMediaTime(); landing = nil; observedSpeed = 0; onLandingPredicted?([]) }
    var fingerHasJustCome: Bool { CACurrentMediaTime() - touched < 0.15 }

    /// A finger come down where a flick has carried the screen past everything built. It is more
    /// likely to flick on than to stop and read, and text built for it would be there for a moment
    /// and gone again, a long frame just as the finger starts to move. So none is built for a
    /// moment, nor while the finger moves as fast as a flick does; the lines are there meanwhile.
    /// A finger that stops dead is told of by nothing, and the gesture goes on giving the speed
    /// of its last move: with nothing moved for a twentieth of a second it has stopped.
    var fingerMayFlickOn: Bool {
        guard let scroll, fingerIsDown || scroll.isTracking, activeHold == nil, !layout.isEmpty, let top else { return false }
        guard !layout.pieces(from: top, to: top + height).contains(where: shown.contains) else { return false }
        let now = CACurrentMediaTime()
        if now - touched < 0.08 { return true }
        guard now - moved.at < 0.05 else { return false }
        // Scrollbar thumb scrubbing drives contentOffset without updating panGestureRecognizer velocity.
        let speed = fingerSpeedForTests ?? max(abs(scroll.panGestureRecognizer.velocity(in: scroll).y), observedSpeed)
        return speed >= 2_000
    }

    /// Whether a scroll is in flight to a known place.
    var knowsLanding: Bool { flight != nil }
    /// A scroll in flight with less than a line left to go.
    var hasNearlyStopped: Bool { flight.map { abs($0.landing - $0.top) < 16 } ?? false }

    private var flight: (landing: CGFloat, top: CGFloat)? {
        guard let landing, activeHold == nil, !layout.isEmpty, let scroll, scroll.isDecelerating, !scroll.isTracking, let top else { return nil }
        return (landing, top)
    }

    /// The pieces to have views where a scroll in flight will stop, for as long as it is far from
    /// there and fast; nil once it is near, or when it isn't known where it will stop.
    func ahead(holding current: Range<Int>, beside held: Range<Int>) -> Range<Int>? {
        guard let flight, abs(flight.landing - flight.top) > height * LongDocument.fastScreens else { return nil }
        let visible = layout.pieces(from: flight.top, to: flight.top + height)
        let stop = layout.pieces(from: flight.landing, to: flight.landing + height)
        var zone = layout.landing(from: flight.top, at: flight.landing, viewport: height)
        zone = layout.limited(zone, visible: stop, budget: LongDocument.mountedCost) { $0 < costs.count ? costs[$0] : 1 }
        // A finger flicking again and again says somewhere new each time, a moment after the last:
        // the pieces for a stop it won't make are a long frame each, for nothing. A hand flicking
        // as fast as it can was away 0.17 to 0.3 seconds between flicks. A scroll left to run is
        // still far from its stop a third of a second on, unless it had no distance to go.
        let ripe = CACurrentMediaTime() - launched >= 0.35 || abs(flight.landing - flight.top) <= height * 4.5
        return layout.ahead(of: held, apart: current, zone: zone, stop: stop, blind: ripe && !visible.contains(where: shown.contains),
                            batch: LongDocument.aheadCost) { $0 < aheadWeights.count ? aheadWeights[$0] : 1 }
    }

    /// The pieces around the screen and those built `apart`, once the scroll is near where it stops.
    func settled(_ held: Range<Int>, apart: Range<Int>, keep: CGFloat) -> (held: Range<Int>, apart: Range<Int>) {
        guard !layout.isEmpty, let top else { return (held, apart) }
        return layout.settled(held, apart: apart, visible: layout.pieces(from: top, to: top + height),
                              within: layout.pieces(from: top - keep, to: top + height + keep))
    }

    /// The pieces to have views next: one step from those `current` towards those near the screen.
    func wanted(holding current: Range<Int>, reach: CGFloat, keep: CGFloat) -> Range<Int> {
        guard !layout.isEmpty, let scroll, let top else { return current }
        var first = top, last = top + scroll.bounds.height - scroll.adjustedContentInset.top
        // The place being restored has views before the scroll position reaches it.
        if let held = activeHold, let y = layout.y(of: held.place) { first = y; last = y + scroll.bounds.height }
        let visible = layout.pieces(from: first, to: last)
        // A scroll in flight wants what lies between the screen and where it will stop.
        if let flight { first = min(first, flight.landing); last = max(last, flight.landing + height) }
        var near = layout.mounted(holding: current, visibleFrom: first, to: last, reach: reach, keep: keep)
        near = layout.limited(near, visible: visible, budget: LongDocument.mountedCost) { $0 < costs.count ? costs[$0] : 1 }
        return layout.step(from: current, towards: near, visible: visible, start: visible.first(where: shown.contains))
    }
}

/// Lines of grey where the text of pieces without views will be, as layers behind the stack. A
/// layer is a rounded bar for each line of one piece, and of no more than `span` of a tall one, so
/// that none is larger than a screen or so however long a table or a listing is.
@MainActor final class LongDocumentSketch {
    /// How much of the text's colour the lines have: about the ink of a line of text.
    static let strength: CGFloat = 0.13
    static let span: CGFloat = 800
    static let name = "LongDocumentSketch"
    private struct Key: Hashable { var piece: Int; var part: Int }
    private struct Lines { var height: CGFloat; var width: CGFloat; var rects: [CGRect] }
    private var layers: [Key: CAShapeLayer] = [:]
    private var lines: [Int: Lines] = [:]

    var isEmpty: Bool { layers.isEmpty && lines.isEmpty }
    func has(_ piece: Int) -> Bool { lines[piece] != nil }

    func clear() {
        guard !isEmpty else { return }
        for layer in layers.values { layer.removeFromSuperlayer() }
        layers = [:]; lines = [:]
    }

    /// Shows the pieces whose `frames` are given, and no others, where they lie between `top` and `bottom`.
    func show(_ frames: [Int: CGRect], from top: CGFloat, to bottom: CGFloat, on host: CALayer, color: CGColor,
              lines make: (_ piece: Int, _ height: CGFloat) -> [CGRect]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for piece in lines.keys where frames[piece] == nil { lines[piece] = nil }
        var wanted: Set<Key> = []
        for (piece, frame) in frames {
            if let known = lines[piece], abs(known.height - frame.height) >= 0.5 || abs(known.width - frame.width) >= 0.5 {
                // A new estimate, or a column of another width: other lines.
                lines[piece] = nil
                for key in layers.keys where key.piece == piece { layers.removeValue(forKey: key)?.removeFromSuperlayer() }
            }
            let known = lines[piece] ?? Lines(height: frame.height, width: frame.width, rects: make(piece, frame.height))
            lines[piece] = known
            let first = Int(max(0, max(top, frame.minY) - frame.minY) / Self.span)
            let last = Int(max(0, min(bottom, frame.maxY) - frame.minY) / Self.span)
            guard first <= last else { continue }
            for part in first...last {
                let key = Key(piece: piece, part: part), offset = CGFloat(part) * Self.span
                let rect = CGRect(x: frame.minX, y: frame.minY + offset, width: frame.width, height: min(Self.span, frame.height - offset))
                guard rect.height > 0 else { continue }
                let layer: CAShapeLayer
                if let made = layers[key] {
                    layer = made
                } else {
                    let path = CGMutablePath()
                    for line in known.rects where line.midY >= offset && line.midY < offset + Self.span {
                        let radius = min(line.height, line.width) * 0.35
                        path.addRoundedRect(in: line.offsetBy(dx: 0, dy: -offset), cornerWidth: radius, cornerHeight: radius)
                    }
                    // The foot of a piece, shorter than a line: nothing to draw.
                    guard !path.isEmpty else { continue }
                    layer = CAShapeLayer()
                    layer.name = Self.name
                    layer.path = path
                    host.addSublayer(layer)
                    layers[key] = layer
                }
                wanted.insert(key)
                if layer.frame != rect { layer.frame = rect }
                if layer.fillColor != color { layer.fillColor = color }
            }
        }
        for key in layers.keys where !wanted.contains(key) { layers.removeValue(forKey: key)?.removeFromSuperlayer() }
    }
}

/// Tells the keeper where a scroll will stop when the finger leaves it, and leaves it to stop there.
private struct LongDocumentLanding: ScrollTargetBehavior {
    let keeper: LongDocumentKeeper
    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        // Asked with no velocity when the content changes size, of a place that isn't where the scroll is.
        guard context.velocity.dy != 0 else { return }
        let offset = target.rect.minY
        MainActor.assumeIsolated { keeper.willStop(at: offset) }
    }
}

struct LongDocumentBridge: UIViewRepresentable {
    let keeper: LongDocumentKeeper
    func makeUIView(context: Context) -> Probe { Probe(keeper) }
    func updateUIView(_ view: Probe, context: Context) { view.keeper = keeper; if view.window != nil { keeper.attach(view) } }

    final class Probe: UIView {
        var keeper: LongDocumentKeeper
        init(_ keeper: LongDocumentKeeper) {
            self.keeper = keeper; super.init(frame: .zero)
            isUserInteractionEnabled = false; isAccessibilityElement = false
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func didMoveToWindow() { super.didMoveToWindow(); if window != nil { keeper.attach(self) } }
        override func layoutSubviews() {
            super.layoutSubviews()
            keeper.applyPending()
        }
    }
}
#endif
