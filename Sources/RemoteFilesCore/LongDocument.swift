import Foundation
import CoreGraphics

/// How a long rendered document is divided into pieces. The renderer builds a view for every block
/// it is given, at about a millisecond and several hundred kilobytes each, so a document of
/// thousands of blocks is laid out a few pieces at a time: see "Long documents" in docs/READER.md.
public enum LongDocument {
    /// A document that costs more than this to lay out is divided. Below it the whole document is
    /// laid out at once, which keeps one selection across it and every reading position exact, for
    /// at most about a second and 450 MiB. Cost is counted in table cells: see `cost(of:)`. This
    /// is 1,000 paragraphs, or 4,000 cells.
    public static let dividedAbove = 4_000

    /// The kind of the anchor that keeps a place in a divided document: stretch, character offset,
    /// and sub-character fraction so saved positions survive future changes to piece cuts.
    public static let placeKind = "piece-v2"
    /// Pre-code-cut anchor kind storing a raw part ordinal (`"piece"`), still accepted on restore
    /// and translated onto the current pieces when a document contains code blocks.
    public static let legacyPlaceKind = "piece"
    /// The blocks a piece has before it ends at the next block that stands on its own. Giving a
    /// piece its views holds the main thread for about 2.5 ms a block in a release build, in one
    /// frame, so a piece is small enough to cost a scroll in flight one frame or two.
    static let pieceBlocks = 8
    /// A heading starts a new piece once the piece before it has this many blocks, so that most
    /// pieces begin where a section does.
    static let pieceBlocksBeforeHeading = 4
    /// The blocks a piece has before it ends between two items of one list. Such a piece draws
    /// the list again, so a shorter one is kept whole.
    static let pieceBlocksInsideContainer = 12
    /// The blocks a piece has before it ends between two blocks of one quotation. The rule down
    /// the side of a quotation breaks where its pieces meet, so they are longer.
    static let pieceBlocksInsideQuotation = 24
    /// Soft limit on displayed code lines in one piece of an already-divided document. A long
    /// listing stays whole (and with its introducing heading), then ends the piece rather than
    /// packing several multi-screen listings into one frame.
    static let pieceCodeLines = 60
    /// Documents whose prose exceeds this UTF-16 length are divided even when their block count
    /// stays under `dividedAbove` (e.g., ~850 long 200-word paragraphs totaling ~900 KiB).
    /// Structural refusal (`maximumPieceCost`) remains strictly block-cost based.
    public static let dividedAboveProseLength = 250_000
    /// Soft limit on prose UTF-16 units in one piece of an already-divided document, preventing
    /// eight multi-paragraph walls of text from packing into one frame.
    static let pieceProseLength = 3_200
    /// The most one piece may cost: as much as a document laid out at once. A table, or everything
    /// within one item of a list, can't be divided; past this the renderer isn't given the document
    /// at all. A table of 4,000 cells measured 420 MiB and three seconds to lay out.
    public static let maximumPieceCost = dividedAbove
    /// The most the pieces with views may cost between them, beyond those in view. Pieces are
    /// ordinarily a few dozen blocks each and the ones near the screen a few hundred between them;
    /// a run of wide tables can put thousands of cells within a screen or two.
    public static let mountedCost = 2 * dividedAbove
    /// Screens either side of the screen whose pieces are built while the document is at rest: as
    /// far as a hard flick carries, so that it stops among text that is there. Each screen of
    /// pieces is about three megabytes on a phone.
    public static let restScreens: CGFloat = 8
    /// Screens either side of the screen within which a piece once built keeps its views, for a
    /// flick back the way it came.
    public static let keptScreens: CGFloat = 10
    /// The cost of the pieces built in one go where a scroll in flight will stop: some eight
    /// pieces of prose, which take a few frames together.
    public static let aheadCost = 256
    /// How many screens off its stopping place a scroll in flight is still too fast for the text
    /// it passes to be read. At the usual rate of slowing a scroll moves each second twice what
    /// it has left to go.
    public static let fastScreens: CGFloat = 1.5

    /// What a block costs to lay out, in table cells. A cell measured about 0.1 MiB, and a
    /// paragraph, heading or list item between 0.2 and 0.45 MiB.
    static func cost(of block: [PresentationIntent.IntentType]) -> Int {
        if case .tableCell = block.first?.kind { return 1 }
        return 4
    }

    /// Batching weight for `LongDocumentLayout.ahead`: a piece with long code listings renders
    /// many more lines per block than prose, so one long listing fills a landing batch by itself
    /// without changing structural admission (`dividedAbove` / `maximumPieceCost`).
    public static func aheadWeight(cost: Int, codeLines: Int) -> Int {
        max(cost, codeLines * 4)
    }

    private static func isCodeBlock(_ components: [PresentationIntent.IntentType]) -> Bool {
        if case .codeBlock = components.first?.kind { return true }
        return false
    }

    private static func utf16Length(_ slice: some AttributedStringProtocol) -> Int {
        var total = 0
        for scalar in slice.unicodeScalars {
            total += scalar.utf16.count
        }
        return total
    }

    /// Accumulates displayed line counts across runs of a single code-block leaf, matching
    /// `CodeBlock`'s trimming of one trailing LF.
    private struct CodeLineCounter {
        var active = false
        private var newlines = 0
        private var nonEmpty = false
        private var lastByte: UInt8 = 0

        mutating func feed(_ utf8: String.UTF8View) {
            guard active else { return }
            for byte in utf8 {
                nonEmpty = true
                if byte == 0x0A { newlines += 1 }
                lastByte = byte
            }
        }

        mutating func finish() -> Int {
            guard active else { return 0 }
            let lines: Int
            if nonEmpty {
                let effectiveNewlines = lastByte == 0x0A ? newlines - 1 : newlines
                lines = max(1, effectiveNewlines + 1)
            } else {
                lines = 0
            }
            active = false; newlines = 0; nonEmpty = false; lastByte = 0
            return lines
        }
    }

    /// Measures the blocks, structural cost, code blocks, displayed code lines, non-code
    /// UTF-16 length, and whether the slice contains only prose blocks (no code, tables, or attachments).
    static func measure(_ slice: some AttributedStringProtocol) -> (blocks: Int, cost: Int, codeBlocks: Int, codeLines: Int, proseLength: Int, isProseOnly: Bool) {
        var blocks = 0, totalCost = 0, codeBlocks = 0, codeLines = 0, proseLength = 0
        var hasTableOrAttachment = false
        var lastLeaf: Int?, first = true
        var codeCounter = CodeLineCounter()

        for run in slice.runs {
            let components = run.presentationIntent?.components ?? []
            let leaf = components.first?.identity
            let runIsCode = isCodeBlock(components)
            if run.imageURL != nil { hasTableOrAttachment = true }
            if !hasTableOrAttachment {
                for component in components {
                    switch component.kind {
                    case .table, .tableHeaderRow, .tableRow, .tableCell:
                        hasTableOrAttachment = true
                    default: break
                    }
                }
            }
            if first || leaf != lastLeaf {
                codeLines += codeCounter.finish()
                blocks += 1
                totalCost += cost(of: components)
                if runIsCode {
                    codeBlocks += 1
                    codeCounter.active = true
                }
            }
            if codeCounter.active {
                let text = String(slice[run.range].characters)
                codeCounter.feed(text.utf8)
            } else {
                proseLength += Self.utf16Length(slice[run.range])
            }
            first = false; lastLeaf = leaf
        }
        codeLines += codeCounter.finish()
        return (blocks, totalCost, codeBlocks, codeLines, proseLength, codeBlocks == 0 && !hasTableOrAttachment)
    }

    struct Cut: Equatable {
        let index: AttributedString.Index
        /// The pieces on both sides belong to one list, so only the space between two of its items
        /// separates them.
        let insideList: Bool
    }

    struct Plan {
        /// Where the text divides, in order. Empty for a document laid out at once.
        var cuts: [Cut] = []
        var blocks = 0
        var cost = 0
        var isDivided = false
    }

    /// Finds where `document` divides. Its images become views of their own and divide the text
    /// already. Throws `MarkdownLimitError.blockTooLarge` for a block that costs too much to be one piece.
    static func plan(_ document: AttributedString, dividedAbove: Int = dividedAbove,
                     dividedAboveProseLength: Int = dividedAboveProseLength,
                     useCodeLineBudget: Bool = true,
                     useProseLengthBudget: Bool = true) throws -> Plan {
        var plan = Plan()
        var totalProseLength = 0
        var previous: [PresentationIntent.IntentType]?, previousLeaf: Int?, started = false
        for run in document.runs {
            let components = run.presentationIntent?.components ?? []
            let leaf = components.first?.identity
            if !started || leaf != previousLeaf { plan.blocks += 1; plan.cost += cost(of: components) }
            if run.imageURL == nil, !isCodeBlock(components) {
                totalProseLength += Self.utf16Length(document[run.range])
            }
            started = true; previousLeaf = leaf
        }
        let exceedsProse = dividedAbove < .max && totalProseLength > dividedAboveProseLength
        guard plan.cost > dividedAbove || exceedsProse else { return plan }
        plan.isDivided = true
        try Task.checkCancellation()

        var count = 0, pieceCost = 0, pieceCodeLines = 0, pieceProseChars = 0, afterHeading = false
        var codeCounter = CodeLineCounter()
        // The last place the piece could have ended and didn't, and what it held by then.
        var passed: (cut: Cut, count: Int, cost: Int, codeLines: Int, proseChars: Int)?
        started = false; previousLeaf = nil
        for run in document.runs {
            if run.imageURL != nil {
                // An image ends the text before it, whatever block it is in.
                pieceCodeLines += codeCounter.finish()
                started = false; count = 0; pieceCost = 0; pieceCodeLines = 0; pieceProseChars = 0; afterHeading = false; passed = nil
                continue
            }
            let components = run.presentationIntent?.components ?? []
            let leaf = components.first?.identity
            let heading: Bool = { if case .header = components.first?.kind { return true }; return false }()
            let runIsCode = isCodeBlock(components)
            defer { previous = components; previousLeaf = leaf; started = true; afterHeading = heading }
            if !started {
                count = 1; pieceCost = cost(of: components); pieceCodeLines = 0; pieceProseChars = 0
                let text = String(document[run.range].characters)
                if runIsCode {
                    codeCounter.active = true
                    codeCounter.feed(text.utf8)
                } else {
                    pieceProseChars += text.utf16.count
                }
                continue
            }
            if leaf == previousLeaf {
                let text = String(document[run.range].characters)
                if codeCounter.active {
                    codeCounter.feed(text.utf8)
                } else {
                    pieceProseChars += text.utf16.count
                }
                continue
            }
            pieceCodeLines += codeCounter.finish()
            if let shared = Self.shared(previous ?? [], components) {
                let insideList = shared.last.map(Self.isList) ?? false
                let limit = shared.isEmpty ? (heading ? pieceBlocksBeforeHeading : pieceBlocks)
                    : insideList ? pieceBlocksInsideContainer : pieceBlocksInsideQuotation
                let cut = Cut(index: run.range.lowerBound, insideList: insideList)
                let codeBudgetReached = useCodeLineBudget && shared.isEmpty && pieceCodeLines >= Self.pieceCodeLines
                let proseBudgetReached = useProseLengthBudget && shared.isEmpty && pieceProseChars >= Self.pieceProseLength
                // A heading stays with what it introduces.
                if (count >= limit || codeBudgetReached || proseBudgetReached), !afterHeading || count >= pieceBlocksInsideContainer * 2 {
                    plan.cuts.append(cut)
                    count = 0; pieceCost = 0; pieceCodeLines = 0; pieceProseChars = 0; passed = nil
                } else {
                    passed = (cut, count, pieceCost, pieceCodeLines, pieceProseChars)
                }
            }
            count += 1; pieceCost += cost(of: components)
            if runIsCode {
                codeCounter.active = true
                let text = String(document[run.range].characters)
                codeCounter.feed(text.utf8)
            } else {
                pieceProseChars += Self.utf16Length(document[run.range])
            }
            guard pieceCost > maximumPieceCost else { continue }
            // A large table after a few paragraphs: the piece ends before it after all.
            if let earlier = passed {
                plan.cuts.append(earlier.cut)
                count -= earlier.count; pieceCost -= earlier.cost; pieceCodeLines -= earlier.codeLines; pieceProseChars -= earlier.proseChars; passed = nil
            }
            if pieceCost > maximumPieceCost { throw MarkdownLimitError.blockTooLarge }
        }
        pieceCodeLines += codeCounter.finish()
        return plan
    }

    /// The blocks two neighbouring blocks are both inside, outermost first, or nil if the text can't
    /// divide between them: a table is one view, and a second piece of a list item would draw its
    /// marker again.
    private static func shared(_ lhs: [PresentationIntent.IntentType], _ rhs: [PresentationIntent.IntentType]) -> [PresentationIntent.IntentType]? {
        var result: [PresentationIntent.IntentType] = []
        for (a, b) in zip(lhs.reversed(), rhs.reversed()) {
            guard a.identity == b.identity else { break }
            switch a.kind {
            case .listItem, .table, .tableHeaderRow, .tableRow, .tableCell: return nil
            default: result.append(a)
            }
        }
        return result
    }

    private static func isList(_ intent: PresentationIntent.IntentType) -> Bool {
        switch intent.kind {
        case .orderedList, .unorderedList: return true
        default: return false
        }
    }

    /// Translates a legacy `"piece"` reading-position snapshot (saved before soft code-line and
    /// prose-length piece cuts were introduced) onto the current `parts` of the same document revision.
    public static func legacyPlace(forLegacyPart ordinal: Int, fraction: Double, in parts: [MarkdownPart]) -> LongDocumentLayout.Place? {
        guard ordinal >= 0 else { return nil }
        let clamped = min(1, max(0, fraction))
        // Without code blocks or soft prose-length cuts, legacy block-count-only ordinals match directly.
        if !parts.contains(where: { ($0.piece?.codeBlocks ?? 0) > 0 || ($0.piece?.proseLength ?? 0) >= Self.pieceProseLength }) {
            guard parts.indices.contains(ordinal) else { return nil }
            return .init(piece: ordinal, fraction: CGFloat(clamped))
        }

        var legacyOrdinal = 0
        var index = 0
        while index < parts.count {
            if case .image = parts[index].content {
                if legacyOrdinal == ordinal {
                    return .init(piece: parts[index].id, fraction: CGFloat(clamped))
                }
                legacyOrdinal += 1
                index += 1
                continue
            }
            // Collect one contiguous stretch of text parts between images.
            let stretchStart = index
            while index < parts.count {
                if case .text = parts[index].content { index += 1 } else { break }
            }
            let stretchParts = parts[stretchStart..<index]

            // Replay the pre-code-cut block-count-only cut rules across this stretch's runs.
            var previous: [PresentationIntent.IntentType]?, previousLeaf: Int?, started = false
            var count = 0, pieceCost = 0, afterHeading = false
            var passed: (charOffset: Int, count: Int, cost: Int)?
            var stretchChars = 0
            var pieceStartChar = 0

            func mapRange(start: Int, length: Int) -> LongDocumentLayout.Place? {
                let exactChar = Double(start) + Double(max(1, length)) * clamped
                let targetChar = Int(exactChar.rounded(.down))
                let part = stretchParts.last(where: { ($0.piece?.charactersBefore ?? 0) <= targetChar }) ?? stretchParts.first
                guard let part, let piece = part.piece else { return nil }
                let within = (exactChar - Double(piece.charactersBefore)) / Double(max(1, piece.characters))
                return .init(piece: part.id, fraction: CGFloat(min(1, max(0, within))))
            }

            for part in stretchParts {
                guard case .text(let attributed) = part.content else { continue }
                for run in attributed.runs {
                    let components = run.presentationIntent?.components ?? []
                    let leaf = components.first?.identity
                    let heading: Bool = { if case .header = components.first?.kind { return true }; return false }()
                    let runChars = attributed[run.range].characters.count
                    if !started {
                        count = 1; pieceCost = cost(of: components)
                    } else if leaf != previousLeaf {
                        if let shared = Self.shared(previous ?? [], components) {
                            let insideList = shared.last.map(Self.isList) ?? false
                            let limit = shared.isEmpty ? (heading ? pieceBlocksBeforeHeading : pieceBlocks)
                                : insideList ? pieceBlocksInsideContainer : pieceBlocksInsideQuotation
                            if count >= limit, !afterHeading || count >= pieceBlocksInsideContainer * 2 {
                                if legacyOrdinal == ordinal {
                                    return mapRange(start: pieceStartChar, length: stretchChars - pieceStartChar)
                                }
                                legacyOrdinal += 1
                                pieceStartChar = stretchChars
                                count = 0; pieceCost = 0; passed = nil
                            } else {
                                passed = (stretchChars, count, pieceCost)
                            }
                        }
                        count += 1; pieceCost += cost(of: components)
                        if pieceCost > maximumPieceCost, let earlier = passed {
                            if legacyOrdinal == ordinal {
                                return mapRange(start: pieceStartChar, length: earlier.charOffset - pieceStartChar)
                            }
                            legacyOrdinal += 1
                            pieceStartChar = earlier.charOffset
                            count -= earlier.count; pieceCost -= earlier.cost; passed = nil
                        }
                    }
                    stretchChars += runChars
                    previous = components; previousLeaf = leaf; started = true; afterHeading = heading
                }
            }
            if started {
                if legacyOrdinal == ordinal {
                    return mapRange(start: pieceStartChar, length: stretchChars - pieceStartChar)
                }
                legacyOrdinal += 1
            }
        }
        return nil
    }
}

/// Where the pieces of a long document sit in its column, from the heights last given to them. A
/// piece away from the screen holds no views, only its height: the one measured when it was last
/// shown, or an estimate until it has been.
public struct LongDocumentLayout: Equatable, Sendable {
    /// A point in the document that survives its pieces changing height: so far through one piece.
    public struct Place: Equatable, Sendable {
        public var piece: Int
        public var fraction: CGFloat
        public init(piece: Int, fraction: CGFloat) { self.piece = piece; self.fraction = fraction }
    }

    public private(set) var tops: [CGFloat] = []
    public private(set) var heights: [CGFloat] = []
    public private(set) var width: CGFloat = 0
    public private(set) var height: CGFloat = 0
    public var isEmpty: Bool { tops.isEmpty }

    public init() {}

    /// `gaps[i]` is the space above piece `i`; the first is ignored.
    public init(heights: [CGFloat], gaps: [CGFloat], width: CGFloat) {
        var y: CGFloat = 0
        tops.reserveCapacity(heights.count)
        for (index, height) in heights.enumerated() {
            if index > 0 { y += gaps[index] }
            tops.append(y); y += height
        }
        self.heights = heights; self.width = width; height = y
    }

    /// The last piece that starts at or above `y`.
    public func piece(at y: CGFloat) -> Int {
        var low = 0, high = tops.count
        while low < high {
            let middle = (low + high) / 2
            if tops[middle] <= y { low = middle + 1 } else { high = middle }
        }
        return max(0, low - 1)
    }

    public func place(at y: CGFloat) -> Place? {
        guard !tops.isEmpty else { return nil }
        let piece = piece(at: y)
        return .init(piece: piece, fraction: heights[piece] > 0 ? min(1, max(0, (y - tops[piece]) / heights[piece])) : 0)
    }

    public func y(of place: Place) -> CGFloat? {
        guard tops.indices.contains(place.piece) else { return nil }
        return tops[place.piece] + heights[place.piece] * min(1, max(0, place.fraction))
    }

    /// The pieces any part of which lies between `top` and `bottom`.
    public func pieces(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        guard !tops.isEmpty, bottom >= top else { return 0..<0 }
        var first = piece(at: top)
        // The space under a piece belongs to neither.
        if tops[first] + heights[first] < top, first + 1 < tops.count { first += 1 }
        let last = piece(at: bottom)
        return first..<max(first, last) + 1
    }

    /// The pieces to hold views for: those within `reach` of what is visible, and of those held
    /// already, the ones within `keep`. A piece a little way off is neither built again nor
    /// dropped as the screen moves back and forth across the nearer line, and the pieces built
    /// further out while the scroll was at rest are there when it moves.
    public func mounted(holding current: Range<Int>, visibleFrom top: CGFloat, to bottom: CGFloat, reach: CGFloat, keep: CGFloat) -> Range<Int> {
        let wanted = pieces(from: top - reach, to: bottom + reach)
        guard !current.isEmpty, current.overlaps(wanted) || current.upperBound == wanted.lowerBound || wanted.upperBound == current.lowerBound else { return wanted }
        let kept = pieces(from: top - max(reach, keep), to: bottom + max(reach, keep))
        let lower = min(wanted.lowerBound, max(current.lowerBound, kept.lowerBound))
        let upper = max(wanted.upperBound, min(current.upperBound, kept.upperBound))
        return lower..<upper
    }

    /// `near` cut back to the pieces `visible` and as many of those around them, the next below
    /// and the next above in turn, as cost `budget` between them all. The pieces in view have
    /// views whatever they cost.
    public func limited(_ near: Range<Int>, visible: Range<Int>, budget: Int, cost blocks: (Int) -> Int) -> Range<Int> {
        guard !near.isEmpty, !visible.isEmpty, visible.overlaps(near) else { return near }
        var lower = max(visible.lowerBound, near.lowerBound), upper = min(visible.upperBound, near.upperBound)
        var used = (lower..<upper).reduce(0) { $0 + blocks($1) }
        var below = true, above = true
        while below || above {
            if below {
                if upper < near.upperBound, used + blocks(upper) <= budget { used += blocks(upper); upper += 1 } else { below = false }
            }
            if above {
                if lower > near.lowerBound, used + blocks(lower - 1) <= budget { used += blocks(lower - 1); lower -= 1 } else { above = false }
            }
        }
        return lower..<upper
    }

    /// One step from the pieces held towards those `wanted`: one more piece, those on screen first
    /// and below before above. Giving a piece its views takes a frame or more, so around the screen
    /// they are given one at a time, and the screen is never stopped for longer than one piece
    /// takes. Pieces no longer wanted go at once.
    public func step(from current: Range<Int>, towards wanted: Range<Int>, visible: Range<Int>, start: Int? = nil) -> Range<Int> {
        guard !wanted.isEmpty else { return wanted }
        guard !current.isEmpty, current.overlaps(wanted) || current.upperBound == wanted.lowerBound || wanted.upperBound == current.lowerBound else {
            // Somewhere else altogether: start with a piece on screen, `start` when one of them has
            // views already, as the piece a heading was just shown in has.
            let first = min(max(start ?? visible.lowerBound, wanted.lowerBound), wanted.upperBound - 1)
            return first..<first + 1
        }
        var lower = max(wanted.lowerBound, min(current.lowerBound, wanted.upperBound))
        var upper = min(wanted.upperBound, max(current.upperBound, wanted.lowerBound))
        let screen = visible.clamped(to: wanted)
        if !screen.isEmpty, upper < screen.upperBound { upper += 1 }
        else if !screen.isEmpty, lower > screen.lowerBound { lower -= 1 }
        else if upper < wanted.upperBound { upper += 1 }
        else if lower > wanted.lowerBound { lower -= 1 }
        return lower..<max(lower, upper)
    }

    /// The pieces a scroll in flight will stop among, with the top of the screen at `landing`
    /// having been at `top`: the screenful it stops at and the two screens it passes last, where
    /// it is slow enough for text to be made out.
    public func landing(from top: CGFloat, at landing: CGFloat, viewport: CGFloat) -> Range<Int> {
        landing >= top
            ? pieces(from: max(top, landing - viewport * 2), to: landing + viewport)
            : pieces(from: landing, to: min(top + viewport, landing + viewport * 3))
    }

    /// The pieces to have views apart from those `held` around the screen, for a scroll in flight
    /// that will stop among `zone`, showing `stop`. They are built when it can't be seen: once no
    /// piece on screen has views (`blind`), or at once when the zone reaches those held, with no
    /// empty stretch to cross before it. Several come in one go, since together they take little
    /// longer than one: as many as `cost` no more than `batch` between them, and always one, which
    /// is by itself if it costs more than that.
    public func ahead(of held: Range<Int>, apart: Range<Int>, zone: Range<Int>, stop: Range<Int>, blind: Bool,
                      batch: Int, cost: (Int) -> Int) -> Range<Int> {
        func touch(_ a: Range<Int>, _ b: Range<Int>) -> Bool { a.overlaps(b) || a.upperBound == b.lowerBound || b.upperBound == a.lowerBound }
        guard !zone.isEmpty, zone.clamped(to: held) != zone, blind || touch(zone, held) else { return apart }
        // Pieces built there before, on the way back to them, stay.
        var range = !apart.isEmpty && touch(apart, zone) ? apart : 0..<0
        let wanted = range.isEmpty ? zone : min(range.lowerBound, zone.lowerBound)..<max(range.upperBound, zone.upperBound)
        var spent = 0
        while spent < batch {
            let next = step(from: range, towards: wanted, visible: stop)
            guard next != range, !next.isEmpty else { break }
            let added = next.lowerBound < range.lowerBound || range.isEmpty ? next.lowerBound : next.upperBound - 1
            if !held.contains(added) {
                // A piece that costs more than is left of the batch is built in the next, by itself.
                let price = max(1, cost(added))
                if spent > 0, spent + price > batch { break }
                spent += price
            }
            range = next
        }
        return range
    }

    /// The pieces around the screen and those built apart from them, for a scroll that has come
    /// near where it stops or been caught on the way. The screen grows its pieces from whichever
    /// it is among; the others stay while they are `within` what is kept, and the two become one
    /// range when they meet.
    public func settled(_ held: Range<Int>, apart: Range<Int>, visible: Range<Int>, within kept: Range<Int>) -> (held: Range<Int>, apart: Range<Int>) {
        var held = held, apart = apart
        if !held.overlaps(visible), apart.overlaps(visible) { swap(&held, &apart) }
        apart = apart.clamped(to: kept)
        guard !apart.isEmpty else { return (held, 0..<0) }
        guard !held.isEmpty else { return (apart, 0..<0) }
        if held.overlaps(apart) || held.upperBound == apart.lowerBound || apart.upperBound == held.lowerBound {
            return (min(held.lowerBound, apart.lowerBound)..<max(held.upperBound, apart.upperBound), 0..<0)
        }
        return (held, apart)
    }

    /// Where the top of the screen belongs in this layout, having been at `top` in `old`, so that
    /// what is on screen stays where it is: the first piece in view whose height is unchanged keeps
    /// its place, and before any other a piece that `hasViews`. Pieces above it that took a new
    /// height then move nothing the reader can see. A piece given views can change height more
    /// than once on the way, as every piece did when the renderer first laid its text out empty:
    /// were the empty piece above it the one kept in place, the screen would be left higher by
    /// the difference each time.
    public func top(keeping top: CGFloat, viewport: CGFloat, from old: LongDocumentLayout, hasViews: (Int) -> Bool = { _ in true }) -> CGFloat {
        guard !old.isEmpty, old.tops.count == tops.count, top > 0 else { return top }
        let visible = old.pieces(from: top, to: top + max(0, viewport))
        let unchanged = visible.filter { abs(old.heights[$0] - heights[$0]) < 0.5 }
        if let still = unchanged.first(where: hasViews) ?? unchanged.first {
            return top + tops[still] - old.tops[still]
        }
        // Everything in view changed: stay as far below the top of the piece the screen began in.
        guard let piece = visible.first else { return top }
        let within = top - old.tops[piece]
        return tops[piece] + (within > 0 ? min(within, heights[piece]) : within)
    }
}

/// What a piece of a long document is expected to need before it has been measured, in points for a
/// column `width` wide set in a body font of `fontSize`.
public struct LongDocumentEstimate: Sendable {
    public var width: CGFloat
    public var fontSize: CGFloat
    /// Measured heights over the estimates for the same pieces, so far.
    public var correction: CGFloat = 1
    public init(width: CGFloat, fontSize: CGFloat) { self.width = width; self.fontSize = fontSize }

    public func height(blocks: Int, characters: Int, codeBlocks: Int = 0, codeLines: Int = 0, proseCharacters: Int? = nil) -> CGFloat {
        // Prose wraps to the column width; code blocks scroll horizontally at 0.86x font scale
        // with 0.35x line spacing and 24 pt vertical padding, so count hard code lines directly
        // rather than estimating them from character width.
        let proseBlocks = max(0, blocks - codeBlocks)
        let proseChars = max(0, proseCharacters ?? (codeBlocks > 0 ? 0 : characters))
        let proseHeight: CGFloat
        if proseBlocks > 0 || proseChars > 0 {
            let perLine = max(8, width / (fontSize * 0.5))
            let lines = CGFloat(proseChars) / perLine + CGFloat(proseBlocks) * 0.5
            proseHeight = lines * fontSize * 1.5 + CGFloat(proseBlocks) * fontSize * 0.8
        } else {
            proseHeight = 0
        }
        let codeHeight: CGFloat
        if codeBlocks > 0 || codeLines > 0 {
            // 0.86 font scale * (~1.2 line height + 0.35 line spacing) ≈ 1.33 * fontSize per line,
            // plus 24 pt vertical padding and 0.9 * fontSize block spacing per code block.
            codeHeight = CGFloat(codeLines) * fontSize * 1.33 + CGFloat(codeBlocks) * (24 + fontSize * 0.9)
        } else {
            codeHeight = 0
        }
        return max(1, (proseHeight + codeHeight) * correction)
    }

    /// Lines to draw where the text of a piece will be, while a scroll crosses it too fast for the
    /// text to be built: a bar for each line the estimate expects, ragged on the right and short
    /// at the end of each block, within `height`. They say nothing of what the text is; drawn in
    /// grey they are what text looks like at that speed. `piece` makes the same piece look the
    /// same each time it is passed.
    public func lines(piece: Int, blocks: Int, characters: Int, height: CGFloat) -> [CGRect] {
        guard height > 0, width > 0, fontSize > 0 else { return [] }
        let blocks = max(1, blocks), perLine = max(8, width / (fontSize * 0.5))
        var state = UInt64(truncatingIfNeeded: piece) &* 0x9E37_79B9_7F4A_7C15 &+ 0x1234_5678_9ABC_DEF1
        // Between 0 and 1, the same for the same piece.
        func next() -> CGFloat {
            state ^= state >> 30; state &*= 0xBF58_476D_1CE4_E5B9
            state ^= state >> 27; state &*= 0x94D0_49BB_1331_11EB
            state ^= state >> 31
            return CGFloat(state % 10_000) / 10_000
        }
        // Blocks of unequal length sharing the piece's characters.
        let shares = (0..<blocks).map { _ in 0.4 + next() * 1.2 }, whole = shares.reduce(0, +)
        let counts = shares.map { max(1, CGFloat(characters) * $0 / whole) }
        let expected = counts.reduce(0) { $0 + ($1 / perLine).rounded(.up) }
        // The pitch the estimate allows for, stretched or squeezed a little to end where the piece does.
        let natural = (expected * 1.5 + CGFloat(blocks) * 0.8) * fontSize
        let scale = min(1.5, max(0.8, height / natural))
        let pitch = fontSize * 1.5 * scale, gap = fontSize * 0.8 * scale, bar = fontSize * 0.62
        var rects: [CGRect] = [], y: CGFloat = 0, block = 0
        // A piece much taller than was expected, as one of wide characters or of short lines of
        // code is, has blocks like its own again down to its foot, and no bare screen there.
        while true {
            let count = counts[block % counts.count]
            block += 1
            let lines = Int((count / perLine).rounded(.up))
            let last = max(0.18, min(1, count / perLine - CGFloat(lines - 1)))
            for line in 0..<lines {
                guard y + pitch <= height + 0.5 else { return rects }
                let part = line == lines - 1 ? last : 0.86 + next() * 0.14
                rects.append(CGRect(x: 0, y: y + (pitch - bar) / 2, width: (width * part).rounded(), height: bar))
                y += pitch
            }
            y += gap
        }
    }
}
