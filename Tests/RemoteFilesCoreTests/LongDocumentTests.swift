import XCTest
@testable import RemoteFilesCore

final class LongDocumentTests: XCTestCase {
    private func texts(_ index: DocumentTextIndex) -> [AttributedString] {
        index.parts.compactMap { if case .text(let value) = $0.content { return value }; return nil }
    }

    private static func prose(sections: Int, paragraphs: Int = 6) -> String {
        (0..<sections).map { section in
            "## Section \(section)\n\n" + (0..<paragraphs).map { "Paragraph \(section).\($0) keeps the *reader* busy with marker\(section)x\($0).\n\n" }.joined()
        }.joined()
    }

    func testADocumentOfFewBlocksIsLaidOutAtOnce() throws {
        let index = try DocumentTextIndex(text: Self.prose(sections: 20), markdown: true)
        XCTAssertFalse(index.isDivided)
        XCTAssertEqual(index.parts.count, 1)
        XCTAssertNil(index.parts.first?.piece)
    }

    func testALongDocumentDividesBetweenItsBlocksAndLosesNothing() throws {
        let text = Self.prose(sections: 200)
        let whole = try DocumentTextIndex(text: text, markdown: true, dividedAbove: .max)
        let divided = try DocumentTextIndex(text: text, markdown: true)
        XCTAssertTrue(divided.isDivided); XCTAssertFalse(whole.isDivided)
        let pieces = texts(divided)
        XCTAssertGreaterThan(pieces.count, 50)
        XCTAssertEqual(pieces.reduce(AttributedString(), +), texts(whole)[0])
        XCTAssertEqual(divided.parts.map(\.id), Array(divided.parts.indices))
        for part in divided.parts {
            let piece = try XCTUnwrap(part.piece)
            XCTAssertLessThanOrEqual(piece.blocks, LongDocument.pieceBlocksInsideContainer * 2)
            XCTAssertGreaterThan(piece.blocks, 0)
            XCTAssertFalse(piece.continuesListBefore || piece.continuesListAfter)
            XCTAssertEqual(piece.stretch, 0)
        }
        XCTAssertEqual(divided.parts.compactMap(\.piece).map(\.blocks).reduce(0, +), 200 * 7)
        XCTAssertEqual(divided.parts.compactMap(\.piece).map(\.characters).reduce(0, +), String(texts(whole)[0].characters).count)
        // A heading begins a piece wherever the piece before it was long enough to end.
        let beginWithHeading = pieces.filter { if case .header = $0.runs.first?.presentationIntent?.components.first?.kind { return true }; return false }
        XCTAssertEqual(beginWithHeading.count, pieces.count)
    }

    func testHeadingsAndFindPointIntoThePieces() throws {
        let text = Self.prose(sections: 200)
        let whole = try DocumentTextIndex(text: text, markdown: true, dividedAbove: .max)
        let divided = try DocumentTextIndex(text: text, markdown: true)
        XCTAssertEqual(divided.headings.map(\.id), whole.headings.map(\.id))
        XCTAssertEqual(divided.headings.map(\.title), whole.headings.map(\.title))
        let pieces = Dictionary(uniqueKeysWithValues: divided.parts.compactMap { part -> (Int, String)? in
            if case .text(let value) = part.content { return (part.id, String(value.characters)) }; return nil
        })
        for heading in divided.headings {
            let piece = try XCTUnwrap(heading.target.partID.flatMap { pieces[$0] })
            XCTAssertEqual((piece as NSString).substring(with: heading.target.range), heading.title)
        }
        XCTAssertEqual(Set(divided.headings.compactMap(\.target.partID)).count, texts(divided).count)
        for query in ["marker150x3", "Section 199", "reader"] {
            let found = try divided.matches(query, inSource: false, limit: 5_000)
            XCTAssertEqual(found.targets.count, try whole.matches(query, inSource: false, limit: 5_000).targets.count, query)
            for target in found.targets {
                let piece = try XCTUnwrap(target.partID.flatMap { pieces[$0] })
                XCTAssertEqual((piece as NSString).substring(with: target.range).lowercased(), query.lowercased())
            }
        }
        XCTAssertEqual(try divided.matches("marker150x3", inSource: false).targets.count, 1)
        XCTAssertEqual(divided.heading(fragment: "")?.target.partID, 0)
    }

    func testALongListDividesBetweenItsItemsAndKeepsTheirNumbers() throws {
        let text = (1...1_200).map { "\($0). Item number \($0)\n" }.joined()
        let divided = try DocumentTextIndex(text: text, markdown: true)
        XCTAssertTrue(divided.isDivided)
        let pieces = divided.parts
        XCTAssertGreaterThan(pieces.count, 20)
        var next = 1
        for (offset, part) in pieces.enumerated() {
            guard case .text(let value) = part.content, let piece = part.piece else { return XCTFail("A list has only text") }
            XCTAssertEqual(piece.continuesListBefore, offset > 0)
            XCTAssertEqual(piece.continuesListAfter, offset < pieces.count - 1)
            var ordinals: [Int] = []
            for run in value.runs {
                for component in run.presentationIntent?.components ?? [] {
                    if case .listItem(let ordinal) = component.kind, ordinals.last != ordinal { ordinals.append(ordinal) }
                }
            }
            XCTAssertEqual(ordinals, Array(next..<next + ordinals.count))
            next += ordinals.count
        }
        XCTAssertEqual(next, 1_201)
    }

    func testALongQuotationDividesBetweenItsBlocksInLongPieces() throws {
        let text = (1...1_300).map { "> Quoted paragraph \($0).\n>\n" }.joined()
        let divided = try DocumentTextIndex(text: text, markdown: true)
        XCTAssertTrue(divided.isDivided)
        let pieces = divided.parts.compactMap(\.piece)
        XCTAssertEqual(pieces.map(\.blocks).reduce(0, +), 1_300)
        XCTAssertEqual(pieces.dropLast().map(\.blocks), Array(repeating: LongDocument.pieceBlocksInsideQuotation, count: pieces.count - 1))
        // Only the space between two paragraphs separates them, not that between two items of a list.
        XCTAssertFalse(pieces.contains { $0.continuesListBefore || $0.continuesListAfter })
        XCTAssertEqual(texts(divided).reduce(AttributedString(), +), texts(try DocumentTextIndex(text: text, markdown: true, dividedAbove: .max))[0])
    }

    func testATableAndEverythingInOneListItemStayWhole() throws {
        let table = "| A | B |\n|---|---|\n" + (0..<120).map { "| a\($0) | b\($0) |\n" }.joined()
        let nested = "- Outer\n" + (0..<120).map { "  - inner \($0)\n" }.joined()
        let text = Self.prose(sections: 60) + "\n" + table + "\n" + Self.prose(sections: 60) + "\n" + nested + "\n" + Self.prose(sections: 60)
        let divided = try DocumentTextIndex(text: text, markdown: true)
        XCTAssertTrue(divided.isDivided)
        let pieces = texts(divided).map { String($0.characters) }
        XCTAssertEqual(pieces.filter { $0.contains("a0") || $0.contains("b119") }.count, 1)
        XCTAssertEqual(pieces.filter { $0.contains("Outer") || $0.contains("inner 119") }.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(divided.parts.compactMap(\.piece).map(\.blocks).max()), 240)
    }

    func testABlockTooCostlyToBeOnePieceLeavesTheSourceToRead() throws {
        func table(cells: Int) -> String {
            "| A | B | C | D |\n|---|---|---|---|\n" + (0..<cells / 4 - 1).map { "| a\($0) | b | c | d |\n" }.joined()
        }
        // A table past what a whole document may cost can be neither laid out at once nor divided.
        let large = table(cells: LongDocument.maximumPieceCost + 8)
        let index = try DocumentTextIndex(text: large, markdown: true)
        XCTAssertTrue(index.isSourceOnly)
        XCTAssertNil(index.renderableParts)
        XCTAssertEqual(try index.matches("a7 ", inSource: true).targets.count, 1)
        XCTAssertThrowsError(try LongDocument.plan(try DocumentPolicy.prepareMarkdown(large))) {
            XCTAssertEqual($0 as? MarkdownLimitError, .blockTooLarge)
        }
        // One within it is laid out at once on its own, and is one piece of a long document.
        let allowed = table(cells: LongDocument.maximumPieceCost - 8)
        let alone = try DocumentTextIndex(text: allowed, markdown: true)
        XCTAssertFalse(alone.isSourceOnly); XCTAssertFalse(alone.isDivided)
        let among = try DocumentTextIndex(text: Self.prose(sections: 100) + "\n" + allowed + "\n" + Self.prose(sections: 100), markdown: true)
        XCTAssertFalse(among.isSourceOnly); XCTAssertTrue(among.isDivided)
        XCTAssertEqual(among.parts.compactMap(\.piece).map(\.cost).max(), LongDocument.maximumPieceCost - 8)
        // Everything in one item of a list, likewise: 1,000 blocks at most.
        let nested = "- Outer\n" + (0..<LongDocument.maximumPieceCost / 4 + 1).map { "  - inner \($0)\n" }.joined()
        XCTAssertTrue(try DocumentTextIndex(text: nested, markdown: true).isSourceOnly)
    }

    /// The rich renderer lays its page out itself, so neither the pieces nor what one may cost apply to it.
    func testADocumentForTheRichRendererIsNeitherDividedNorHeldToWhatAPieceMayCost() throws {
        let table = "| A | B | C | D |\n|---|---|---|---|\n" + (0..<LongDocument.maximumPieceCost / 4 + 1).map { "| a\($0) | b | c | d |\n" }.joined()
        let diagram = "```mermaid\ngraph TD; A-->B;\n```\n\n"
        XCTAssertTrue(try DocumentTextIndex(text: table, markdown: true).isSourceOnly, "the table alone is still refused")
        let rich = try DocumentTextIndex(text: diagram + table, markdown: true)
        XCTAssertTrue(rich.requiresEnhancedRendering)
        XCTAssertFalse(rich.isSourceOnly); XCTAssertFalse(rich.isDivided)
        XCTAssertNotNil(rich.renderableParts)
        XCTAssertEqual(try rich.matches("a777", inSource: false).targets.count, 1)
        let long = try DocumentTextIndex(text: diagram + Self.prose(sections: 400), markdown: true)
        XCTAssertTrue(long.requiresEnhancedRendering); XCTAssertFalse(long.isDivided)
    }

    func testTableCellsCountForAQuarterOfABlock() throws {
        // 990 paragraphs are laid out at once and 1,010 in pieces; so are 3,900 cells and 4,100.
        func paragraphs(_ count: Int) -> String { (0..<count).map { "Paragraph \($0).\n\n" }.joined() }
        XCTAssertFalse(try DocumentTextIndex(text: paragraphs(990), markdown: true).isDivided)
        XCTAssertTrue(try DocumentTextIndex(text: paragraphs(1_010), markdown: true).isDivided)
        func tables(_ count: Int) -> String {
            (0..<count).map { "Table \($0)\n\n| A | B |\n|---|---|\n" + (0..<49).map { "| a\($0) | b |\n" }.joined() + "\n" }.joined()
        }
        // Each is a paragraph and a hundred cells: 104.
        XCTAssertFalse(try DocumentTextIndex(text: tables(38), markdown: true).isDivided)
        let divided = try DocumentTextIndex(text: tables(39), markdown: true)
        XCTAssertTrue(divided.isDivided)
        XCTAssertEqual(divided.parts.compactMap(\.piece).map(\.cost).reduce(0, +), 39 * 104)
        XCTAssertEqual(divided.parts.compactMap(\.piece).map(\.blocks).reduce(0, +), 39 * 101)
    }

    func testImagesStillDivideTheTextAndThePiecesSayWhichStretchTheyAreFrom() throws {
        let text = Self.prose(sections: 80) + "\n![one](one.png)\n\n" + Self.prose(sections: 80)
        let divided = try DocumentTextIndex(text: text, markdown: true)
        let image = try XCTUnwrap(divided.parts.firstIndex { if case .image = $0.content { return true }; return false })
        XCTAssertNil(divided.parts[image].piece)
        XCTAssertTrue(divided.parts[..<image].allSatisfy { $0.piece?.stretch == 0 })
        XCTAssertTrue(divided.parts[(image + 1)...].allSatisfy { $0.piece?.stretch == 1 })
        XCTAssertEqual(divided.parts[image + 1].piece?.charactersBefore, 0)
        var before = 0
        for part in divided.parts[..<image] {
            XCTAssertEqual(part.piece?.charactersBefore, before)
            before += part.piece?.characters ?? 0
        }
    }

    // MARK: - Layout

    private let layout = LongDocumentLayout(heights: [100, 200, 50, 300], gaps: [0, 10, 10, 20], width: 320)

    func testPiecesSitUnderOneAnotherWithTheirGaps() {
        XCTAssertEqual(layout.tops, [0, 110, 320, 390])
        XCTAssertEqual(layout.height, 690)
        XCTAssertEqual([-5, 0, 99, 105, 110, 319, 320, 389, 390, 5_000].map(layout.piece(at:)), [0, 0, 0, 0, 1, 1, 2, 2, 3, 3])
        XCTAssertEqual(layout.pieces(from: 0, to: 50), 0..<1)
        XCTAssertEqual(layout.pieces(from: 105, to: 108), 1..<2, "The space under a piece belongs to the next")
        XCTAssertEqual(layout.pieces(from: 90, to: 330), 0..<3)
        XCTAssertEqual(layout.pieces(from: -500, to: 5_000), 0..<4)
        XCTAssertEqual(LongDocumentLayout().pieces(from: 0, to: 100), 0..<0)
    }

    func testAPlaceIsAPieceAndHowFarThroughIt() throws {
        XCTAssertEqual(layout.place(at: 210), .init(piece: 1, fraction: 0.5))
        XCTAssertEqual(layout.y(of: .init(piece: 1, fraction: 0.5)), 210)
        XCTAssertEqual(layout.place(at: 105)?.fraction, 1)
        XCTAssertNil(layout.y(of: .init(piece: 9, fraction: 0)))
        // The same place in the same document set wider.
        let wider = LongDocumentLayout(heights: [80, 100, 40, 200], gaps: [0, 10, 10, 20], width: 640)
        XCTAssertEqual(wider.y(of: try XCTUnwrap(layout.place(at: 210))), 140)
    }

    func testPiecesNearTheScreenHaveViewsAndThoseALittleFurtherKeepThem() {
        let layout = LongDocumentLayout(heights: Array(repeating: 100, count: 100), gaps: Array(repeating: 0, count: 100), width: 320)
        XCTAssertEqual(layout.mounted(holding: 0..<0, visibleFrom: 1_000, to: 1_800, reach: 500, keep: 1_000), 5..<24)
        // Scrolled down a little: the pieces just above stay until they are further away.
        XCTAssertEqual(layout.mounted(holding: 5..<24, visibleFrom: 1_300, to: 2_100, reach: 500, keep: 1_000), 5..<27)
        XCTAssertEqual(layout.mounted(holding: 5..<27, visibleFrom: 2_000, to: 2_800, reach: 500, keep: 1_000), 10..<34)
        // Somewhere else altogether: nothing of the old place is kept.
        XCTAssertEqual(layout.mounted(holding: 5..<24, visibleFrom: 8_000, to: 8_800, reach: 500, keep: 1_000), 75..<94)
        // At rest the pieces further out are built, and a scroll in flight keeps them.
        let rested = layout.mounted(holding: 5..<24, visibleFrom: 1_000, to: 1_800, reach: 1_500, keep: 2_000)
        XCTAssertEqual(rested, 0..<34)
        XCTAssertEqual(layout.mounted(holding: rested, visibleFrom: 1_100, to: 1_900, reach: 500, keep: 2_000), 0..<34)
        XCTAssertEqual(layout.mounted(holding: rested, visibleFrom: 2_600, to: 3_400, reach: 500, keep: 2_000), 6..<40)
        XCTAssertEqual(layout.mounted(holding: 0..<0, visibleFrom: 1_000, to: 1_800, reach: 1_500, keep: 500), 0..<34, "Never less than what is within reach")
    }

    func testViewsComeOnePieceAtATimeThoseOnScreenFirstAndGoAtOnce() {
        let layout = LongDocumentLayout(heights: Array(repeating: 100, count: 100), gaps: Array(repeating: 0, count: 100), width: 320)
        let screen = 10..<14
        // What is on screen first, below before above; then the pieces around it in the same order.
        XCTAssertEqual(layout.step(from: 11..<12, towards: 5..<24, visible: screen), 11..<13)
        XCTAssertEqual(layout.step(from: 11..<14, towards: 5..<24, visible: screen), 10..<14)
        XCTAssertEqual(layout.step(from: 10..<14, towards: 5..<24, visible: screen), 10..<15)
        XCTAssertEqual(layout.step(from: 10..<24, towards: 5..<24, visible: screen), 9..<24)
        XCTAssertEqual(layout.step(from: 0..<40, towards: 5..<24, visible: screen), 5..<24)
        XCTAssertEqual(layout.step(from: 0..<20, towards: 5..<24, visible: screen), 5..<21, "Those no longer wanted go as the next comes")
        XCTAssertEqual(layout.step(from: 5..<24, towards: 5..<24, visible: screen), 5..<24)
        XCTAssertEqual(layout.step(from: 0..<3, towards: 75..<94, visible: 80..<84), 80..<81, "A jump starts with what the screen is on")
        XCTAssertEqual(layout.step(from: 0..<3, towards: 75..<94, visible: 80..<84, start: 82), 82..<83, "And with a piece there that has views already")
        XCTAssertEqual(layout.step(from: 82..<83, towards: 75..<94, visible: 80..<84), 82..<84)
        XCTAssertEqual(layout.step(from: 82..<84, towards: 75..<94, visible: 80..<84), 81..<84)
        XCTAssertEqual(layout.step(from: 0..<0, towards: 0..<9, visible: 0..<4), 0..<1)
        XCTAssertEqual(layout.step(from: 3..<5, towards: 5..<9, visible: 5..<7), 5..<6)
        XCTAssertEqual(layout.step(from: 9..<12, towards: 5..<9, visible: 6..<8), 8..<9)
        XCTAssertEqual(layout.step(from: 9..<12, towards: 5..<9, visible: 20..<24), 8..<9, "A screen outside what is wanted changes nothing")
        var held = 0..<0, steps = 0
        while held != 5..<24, steps < 40 { held = layout.step(from: held, towards: 5..<24, visible: screen); steps += 1 }
        XCTAssertEqual(steps, 19, "One piece a step")
    }

    func testAScrollInFlightIsGivenThePiecesItWillStopAmong() {
        let layout = LongDocumentLayout(heights: Array(repeating: 100, count: 100), gaps: Array(repeating: 0, count: 100), width: 320)
        // A screen of four pieces: the screenful it stops at and the two screens passed last.
        XCTAssertEqual(layout.landing(from: 1_000, at: 5_000, viewport: 400), 42..<55)
        XCTAssertEqual(layout.landing(from: 5_000, at: 1_000, viewport: 400), 10..<23)
        XCTAssertEqual(layout.landing(from: 1_000, at: 1_300, viewport: 400), 10..<18, "No further back than where it is")
        XCTAssertEqual(layout.landing(from: 1_300, at: 1_000, viewport: 400), 10..<18)

        let held = 5..<24, zone = 42..<55, stop = 50..<55
        func ahead(_ apart: Range<Int>, held: Range<Int> = held, zone: Range<Int> = zone, blind: Bool, batch: Int = 96, cost: Int = 32) -> Range<Int> {
            layout.ahead(of: held, apart: apart, zone: zone, stop: stop, blind: blind, batch: batch) { _ in cost }
        }
        // With text still on screen and an empty stretch before the zone, nothing is built yet.
        XCTAssertEqual(ahead(0..<0, blind: false), 0..<0)
        XCTAssertEqual(ahead(30..<34, blind: false), 30..<34, "Nor is what was built apart before let go")
        // Once nothing on screen has views: the screenful it stops at first, a batch at a time.
        XCTAssertEqual(ahead(0..<0, blind: true), 50..<53)
        XCTAssertEqual(ahead(50..<53, blind: true), 49..<55)
        XCTAssertEqual(ahead(49..<55, blind: true), 46..<55)
        XCTAssertEqual(ahead(42..<55, blind: true), 42..<55)
        XCTAssertEqual(ahead(0..<0, blind: true, cost: 2_000), 50..<51, "A costly piece comes alone")
        // Prose and then a table: the table waits for a batch of its own, where it is the first.
        func mixed(_ apart: Range<Int>) -> Range<Int> {
            layout.ahead(of: held, apart: apart, zone: zone, stop: stop, blind: true, batch: 96) { $0 == 51 ? 4_000 : 32 }
        }
        XCTAssertEqual(mixed(0..<0), 50..<51)
        XCTAssertEqual(mixed(50..<51), 50..<52, "By itself, however much it costs")
        XCTAssertEqual(mixed(50..<52), 50..<55)
        XCTAssertEqual(ahead(30..<34, blind: true), 50..<53, "Pieces built elsewhere go")
        XCTAssertEqual(ahead(53..<60, blind: true), 50..<60, "Pieces built there before stay")
        // A zone that reaches the pieces around the screen is never out of sight: at once, and
        // only the pieces not there already count.
        XCTAssertEqual(ahead(0..<0, held: 30..<52, blind: false), 50..<55)
        XCTAssertEqual(ahead(0..<0, held: 30..<42, blind: false), 50..<53)
        XCTAssertEqual(ahead(0..<0, held: 30..<56, blind: false), 0..<0, "Nothing when it is all there")
    }

    func testPiecesBuiltApartJoinThoseAroundTheScreenWhenItReachesThem() {
        let layout = LongDocumentLayout(heights: Array(repeating: 100, count: 100), gaps: Array(repeating: 0, count: 100), width: 320)
        let kept = 30..<70
        // Not there yet: both stay as they are.
        var result = layout.settled(5..<24, apart: 42..<55, visible: 30..<34, within: kept)
        XCTAssertEqual(result.held, 5..<24); XCTAssertEqual(result.apart, 42..<55)
        // The screen among the pieces built apart: it grows from those, and the ones left behind
        // stay while they are near enough.
        result = layout.settled(20..<36, apart: 42..<55, visible: 44..<48, within: kept)
        XCTAssertEqual(result.held, 42..<55); XCTAssertEqual(result.apart, 30..<36)
        result = layout.settled(5..<24, apart: 42..<55, visible: 44..<48, within: kept)
        XCTAssertEqual(result.held, 42..<55); XCTAssertEqual(result.apart, 0..<0)
        // The two meeting are one range.
        result = layout.settled(42..<55, apart: 30..<42, visible: 44..<48, within: kept)
        XCTAssertEqual(result.held, 30..<55); XCTAssertEqual(result.apart, 0..<0)
        result = layout.settled(40..<55, apart: 30..<44, visible: 44..<48, within: kept)
        XCTAssertEqual(result.held, 30..<55); XCTAssertEqual(result.apart, 0..<0)
        // A scroll caught on the way, with the screen among neither: the pieces apart are kept or not by distance alone.
        result = layout.settled(5..<24, apart: 80..<90, visible: 44..<48, within: kept)
        XCTAssertEqual(result.held, 5..<24); XCTAssertEqual(result.apart, 0..<0)
    }

    func testPiecesOutOfSightHaveViewsOnlyWhileTheBlocksOfThemAllAreFew() {
        let layout = LongDocumentLayout(heights: Array(repeating: 100, count: 100), gaps: Array(repeating: 0, count: 100), width: 320)
        let near = 5..<24, visible = 10..<18
        XCTAssertEqual(layout.limited(near, visible: visible, budget: 3_000) { _ in 20 }, near, "Ordinary pieces are nowhere near it")
        // Wide tables: those in view have their views, and no others.
        XCTAssertEqual(layout.limited(near, visible: visible, budget: 3_000) { _ in 1_500 }, visible)
        // What is left goes to the pieces below and above in turn, the one below first.
        XCTAssertEqual(layout.limited(near, visible: visible, budget: 8 * 100 + 300) { _ in 100 }, 9..<20)
        XCTAssertEqual(layout.limited(near, visible: visible, budget: 8 * 100 + 250) { $0 == 18 ? 400 : 100 }, 8..<18)
        XCTAssertEqual(layout.limited(near, visible: 22..<30, budget: 400) { _ in 100 }, 20..<24, "Never past the pieces near the screen")
        XCTAssertEqual(layout.limited(near, visible: 40..<44, budget: 400) { _ in 100 }, near)
        XCTAssertEqual(layout.limited(0..<0, visible: visible, budget: 400) { _ in 100 }, 0..<0)
    }

    func testWhatIsOnScreenStaysPutWhenAPieceAboveItTakesItsHeight() {
        // The reader is 30 points into the third piece when the first two, above, are measured.
        let measured = LongDocumentLayout(heights: [160, 120, 50, 300], gaps: [0, 10, 10, 20], width: 320)
        XCTAssertEqual(measured.top(keeping: 350, viewport: 200, from: layout), 330)
        // A piece below the screen changes nothing.
        let below = LongDocumentLayout(heights: [100, 200, 50, 900], gaps: [0, 10, 10, 20], width: 320)
        XCTAssertEqual(below.top(keeping: 130, viewport: 100, from: layout), 130)
        // The piece the screen begins in is the one that changed, and the next is in view: that one stays.
        let first = LongDocumentLayout(heights: [100, 260, 50, 300], gaps: [0, 10, 10, 20], width: 320)
        XCTAssertEqual(first.top(keeping: 250, viewport: 200, from: layout), 310)
        // Nothing in view is unchanged: as far below the top of the piece the screen began in.
        XCTAssertEqual(first.top(keeping: 150, viewport: 100, from: layout), 150)
        XCTAssertEqual(LongDocumentLayout(heights: [100, 20, 50, 300], gaps: [0, 10, 10, 20], width: 320).top(keeping: 250, viewport: 30, from: layout), 130)
        // At the top of the document, and against a different document, nothing moves.
        XCTAssertEqual(measured.top(keeping: 0, viewport: 200, from: layout), 0)
        XCTAssertEqual(measured.top(keeping: 350, viewport: 200, from: LongDocumentLayout()), 350)
    }

    func testTextOnScreenStaysPutWhileThePieceAboveItIsGivenItsViews() {
        // The piece the top of the screen is in is given its views, and is briefly a tenth of its
        // height, as every piece was when the renderer first laid its text out empty. The text
        // under it stays where it is while that piece shrinks and while it grows again; kept by
        // the empty piece above, the screen would end a piece higher.
        let pieces = LongDocumentLayout(heights: [1_000, 1_000, 1_000, 1_000], gaps: [0, 0, 0, 0], width: 320)
        let shrunk = LongDocumentLayout(heights: [1_000, 100, 1_000, 1_000], gaps: [0, 0, 0, 0], width: 320)
        let grown = LongDocumentLayout(heights: [1_000, 950, 1_000, 1_000], gaps: [0, 0, 0, 0], width: 320)
        let during = shrunk.top(keeping: 1_400, viewport: 800, from: pieces) { $0 == 2 }
        XCTAssertEqual(during, 500)
        XCTAssertEqual(grown.top(keeping: during, viewport: 800, from: shrunk) { $0 == 2 }, 1_350, "The piece under it is where it was, 600 below the top")
        XCTAssertEqual(grown.top(keeping: during, viewport: 800, from: shrunk), 500, "Not knowing which pieces have views, the first unchanged")
        XCTAssertEqual(shrunk.top(keeping: 1_400, viewport: 800, from: pieces) { _ in false }, 500, "As when none in view has them")
    }

    func testAnEstimateGrowsWithTheTextAndTheTypeAndShrinksWithTheColumn() {
        let phone = LongDocumentEstimate(width: 362, fontSize: 17)
        XCTAssertGreaterThan(phone.height(blocks: 16, characters: 3_000), phone.height(blocks: 16, characters: 1_500))
        XCTAssertGreaterThan(phone.height(blocks: 32, characters: 1_500), phone.height(blocks: 16, characters: 1_500))
        XCTAssertGreaterThan(LongDocumentEstimate(width: 362, fontSize: 28).height(blocks: 16, characters: 1_500), phone.height(blocks: 16, characters: 1_500))
        XCTAssertLessThan(LongDocumentEstimate(width: 720, fontSize: 17).height(blocks: 16, characters: 1_500), phone.height(blocks: 16, characters: 1_500))
        var corrected = phone; corrected.correction = 2
        XCTAssertEqual(corrected.height(blocks: 16, characters: 1_500), phone.height(blocks: 16, characters: 1_500) * 2, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(phone.height(blocks: 0, characters: 0), 1)
    }

    func testAPieceNotYetBuiltIsDrawnAsTheLinesItIsExpectedToHave() throws {
        let phone = LongDocumentEstimate(width: 362, fontSize: 17)
        let height = phone.height(blocks: 8, characters: 1_500)
        let lines = phone.lines(piece: 7, blocks: 8, characters: 1_500, height: height)
        // About 43 characters to a line: 35 lines of text and half a line more for each block.
        XCTAssertGreaterThan(lines.count, 30); XCTAssertLessThan(lines.count, 48)
        XCTAssertEqual(lines, phone.lines(piece: 7, blocks: 8, characters: 1_500, height: height), "The same each time it is passed")
        XCTAssertNotEqual(lines, phone.lines(piece: 8, blocks: 8, characters: 1_500, height: height), "And not the same as its neighbour")
        for (index, line) in lines.enumerated() {
            XCTAssertGreaterThanOrEqual(line.minY, 0); XCTAssertLessThanOrEqual(line.maxY, height + 0.5, "Within the piece")
            XCTAssertGreaterThan(line.width, 362 * 0.15); XCTAssertLessThanOrEqual(line.width, 362)
            if index > 0 { XCTAssertGreaterThanOrEqual(line.minY, lines[index - 1].maxY, "One under another") }
        }
        // Most of the piece is covered, from its top to near its foot.
        XCTAssertEqual(try XCTUnwrap(lines.first).minY, 0, accuracy: 17)
        XCTAssertGreaterThan(try XCTUnwrap(lines.last).maxY, height * 0.85)
        // Eight blocks end eight short lines, and the rest are ragged, not all one width.
        XCTAssertGreaterThanOrEqual(lines.filter { $0.width < 362 * 0.86 }.count, 4)
        XCTAssertGreaterThan(Set(lines.map(\.width)).count, 8)
        // A piece measured shorter than was expected has no line below its foot, and nothing has none.
        XCTAssertTrue(phone.lines(piece: 7, blocks: 8, characters: 1_500, height: 200).allSatisfy { $0.maxY <= 200.5 })
        XCTAssertLessThan(phone.lines(piece: 7, blocks: 8, characters: 1_500, height: 200).count, 12)
        XCTAssertEqual(phone.lines(piece: 7, blocks: 8, characters: 1_500, height: 0), [])
        XCTAssertEqual(phone.lines(piece: 7, blocks: 0, characters: 0, height: 40).count, 1, "A block is at least a line")
        // A piece far taller than its text was expected to be, as one of wide characters or of short
        // lines of code is, has lines to its foot and no stretch of it bare.
        for times in [2, 3, 6] as [CGFloat] {
            let tall = phone.lines(piece: 7, blocks: 8, characters: 1_500, height: height * times)
            XCTAssertGreaterThan(try XCTUnwrap(tall.last).maxY, height * times * 0.95, "\(times) times as tall")
            XCTAssertTrue(tall.allSatisfy { $0.maxY <= height * times + 0.5 })
            XCTAssertLessThan(zip(tall, tall.dropFirst()).map { $1.minY - $0.maxY }.max() ?? 0, 60, "\(times) times as tall")
        }
    }

    func testLongCodeListingsCutPiecesAtSoftLineBudgetWithoutChangingDocumentAdmission() throws {
        // A small document with a single huge 1,500-line code block stays undivided and is never
        // rejected as `blockTooLarge`.
        let hugeBlock = "```swift\n" + (0..<1_500).map { "let line_\($0) = \($0)" }.joined(separator: "\n") + "\n```\n"
        let small = try DocumentTextIndex(text: "# Title\n\n" + hugeBlock, markdown: true)
        XCTAssertFalse(small.isSourceOnly)
        XCTAssertFalse(small.isDivided)

        // An already-divided document of back-to-back 90-line listings cuts after each long listing
        // instead of packing 8 listings (720 lines) into a single piece.
        let body = (0..<90).map { "let v\($0) = \($0)" }.joined(separator: "\n")
        let listings = (0..<1_020).map { section in
            "```swift\n// \(section)\n\(body)\n```\n\n"
        }.joined()
        let divided = try DocumentTextIndex(text: listings, markdown: true)
        XCTAssertFalse(divided.isSourceOnly)
        XCTAssertTrue(divided.isDivided)
        let pieces = divided.parts.compactMap(\.piece)
        XCTAssertEqual(pieces.count, 1_020)
        XCTAssertTrue(pieces.allSatisfy { $0.codeBlocks == 1 && $0.codeLines == 91 && $0.proseLength == 0 })
        // Ahead batching charges long code listings by line weight so one listing fills a batch.
        let first = try XCTUnwrap(pieces.first)
        XCTAssertGreaterThanOrEqual(LongDocument.aheadWeight(cost: first.cost, codeLines: first.codeLines), LongDocument.aheadCost)

        // Height estimation uses unwrapped code lines rather than treating short code lines as prose.
        let phone = LongDocumentEstimate(width: 362, fontSize: 17)
        let proseStyleEstimate = phone.height(blocks: 1, characters: 1_800)
        let codeEstimate = phone.height(blocks: 1, characters: 1_800, codeBlocks: 1, codeLines: 100, proseCharacters: 0)
        XCTAssertGreaterThan(codeEstimate, proseStyleEstimate * 1.8)
    }

    func testLegacyPieceSnapshotsTranslateAcrossCodeLineCutUpgrade() throws {
        let body = (0..<85).map { "let line\($0) = \($0)" }.joined(separator: "\n")
        func half(_ prefix: String) -> String {
            (0..<180).map { i in
                "## \(prefix) \(i)\n\nIntro paragraph \(i).\n\n```swift\n// \(prefix)\(i)\n\(body)\n```\n\n"
            }.joined()
        }
        let text = half("First") + "![diagram](diagram.png)\n\n" + half("Second")
        let document = try DocumentPolicy.prepareMarkdown(text, preserveImages: true, preserveDocumentLinks: true)
        let legacyPlan = try LongDocument.plan(document, useCodeLineBudget: false)
        let newIndex = try DocumentTextIndex(text: text, markdown: true)
        XCTAssertTrue(newIndex.isDivided)
        XCTAssertGreaterThan(newIndex.parts.count, legacyPlan.cuts.count + 20, "Code-line cuts produce more pieces")

        // Build the legacy parts array using the pre-code-cut plan to compute exact legacy character offsets.
        var legacyRanges: [(isImage: Bool, stretch: Int, start: Int, count: Int)] = []
        var cuts = legacyPlan.cuts[...], stretch = 0, runStart = document.startIndex
        func recordStretch(_ range: Range<AttributedString.Index>) {
            guard !range.isEmpty else { return }
            var start = range.lowerBound, charsBefore = 0
            while let cut = cuts.first, cut.index < range.upperBound {
                cuts.removeFirst()
                guard cut.index > start else { continue }
                let len = String(document[start..<cut.index].characters).count
                legacyRanges.append((false, stretch, charsBefore, len))
                charsBefore += len; start = cut.index
            }
            let len = String(document[start..<range.upperBound].characters).count
            legacyRanges.append((false, stretch, charsBefore, len))
            stretch += 1
        }
        for run in document.runs where run.imageURL != nil {
            recordStretch(runStart..<run.range.lowerBound)
            legacyRanges.append((true, -1, 0, 0))
            runStart = run.range.upperBound
        }
        recordStretch(runStart..<document.endIndex)

        let imagePartID = try XCTUnwrap(newIndex.parts.first { if case .image = $0.content { return true }; return false }?.id)
        for (legacyOrdinal, entry) in legacyRanges.enumerated() {
            if entry.isImage {
                let mapped = try XCTUnwrap(LongDocument.legacyPlace(forLegacyPart: legacyOrdinal, fraction: 0.4, in: newIndex.parts))
                XCTAssertEqual(mapped.piece, imagePartID)
                XCTAssertEqual(mapped.fraction, 0.4, accuracy: 0.001)
            } else {
                for fraction in [0.0, 0.5, 0.9] {
                    let mapped = try XCTUnwrap(LongDocument.legacyPlace(forLegacyPart: legacyOrdinal, fraction: fraction, in: newIndex.parts))
                    let targetPiece = try XCTUnwrap(newIndex.parts[mapped.piece].piece)
                    XCTAssertEqual(targetPiece.stretch, entry.stretch)
                    let expectedChar = Double(entry.start) + Double(entry.count) * fraction
                    let actualChar = Double(targetPiece.charactersBefore) + Double(targetPiece.characters) * Double(mapped.fraction)
                    XCTAssertEqual(actualChar, expectedChar, accuracy: 2.0)
                }
            }
        }
        XCTAssertNil(LongDocument.legacyPlace(forLegacyPart: legacyRanges.count, fraction: 0, in: newIndex.parts))
    }

    func testLongParagraphProseDocumentDividesByProseLengthWithoutChangingStructuralRefusal() throws {
        // ~350 long paragraphs (~900 chars each = ~315 KiB): block cost (~1,400) stays well under
        // dividedAbove (4,000), yet prose length exceeds dividedAboveProseLength (250,000).
        let longParagraph = String(repeating: "Long analytical prose sentence covering rendering and CoreText line metrics. ", count: 12)
        let text = (0..<350).map { "Paragraph \($0): \(longParagraph)\n\n" }.joined()

        let whole = try DocumentTextIndex(text: text, markdown: true, dividedAbove: .max)
        XCTAssertFalse(whole.isDivided)
        XCTAssertFalse(whole.isSourceOnly)

        let divided = try DocumentTextIndex(text: text, markdown: true)
        XCTAssertTrue(divided.isDivided, "Long-paragraph prose exceeding dividedAboveProseLength must divide")
        XCTAssertFalse(divided.isSourceOnly)
        XCTAssertGreaterThan(divided.parts.count, 50)
        XCTAssertEqual(texts(divided).reduce(AttributedString(), +), texts(whole)[0])
        let pieces = divided.parts.compactMap(\.piece)
        XCTAssertTrue(pieces.allSatisfy { $0.isProseOnly })
        // Soft prose-length cuts keep pieces bounded rather than packing 8 multi-paragraph walls together.
        XCTAssertLessThan(pieces.map(\.proseLength).max() ?? 0, LongDocument.pieceProseLength * 2)

        // Smaller prose document below both thresholds stays undivided.
        let small = try DocumentTextIndex(text: (0..<80).map { "Paragraph \($0): \(longParagraph)\n\n" }.joined(), markdown: true)
        XCTAssertFalse(small.isDivided)

        // Pieces containing code blocks or tables report isProseOnly == false.
        let mixed = try DocumentTextIndex(
            text: Self.prose(sections: 90) + "\n```swift\nlet x = 1\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n" + Self.prose(sections: 90),
            markdown: true
        )
        XCTAssertTrue(mixed.isDivided)
        let mixedPieces = mixed.parts.compactMap(\.piece)
        XCTAssertTrue(mixedPieces.contains { !$0.isProseOnly })
        XCTAssertTrue(mixedPieces.contains { $0.isProseOnly })
    }

    func testLegacyPieceSnapshotsTranslateAcrossProseLengthCutUpgrade() throws {
        // Pure prose document (no code blocks) whose long paragraphs trigger soft pieceProseLength
        // cuts on top of block-count cuts, verifying legacy `"piece"` anchors still translate accurately.
        let para = String(repeating: "Detailed prose passage verifying legacy snapshot translation across finer cuts. ", count: 16)
        func half(_ prefix: String) -> String {
            (0..<110).map { i in
                "## \(prefix) \(i)\n\n" + (0..<5).map { j in "\(prefix) \(i).\(j) \(para)\n\n" }.joined()
            }.joined()
        }
        let text = half("PartA") + "![figure](fig.png)\n\n" + half("PartB")
        let document = try DocumentPolicy.prepareMarkdown(text, preserveImages: true, preserveDocumentLinks: true)
        let legacyPlan = try LongDocument.plan(document, useCodeLineBudget: false, useProseLengthBudget: false)
        let newIndex = try DocumentTextIndex(text: text, markdown: true)
        XCTAssertTrue(newIndex.isDivided)
        XCTAssertTrue(newIndex.parts.compactMap(\.piece).allSatisfy { $0.codeBlocks == 0 && $0.isProseOnly })
        XCTAssertGreaterThan(newIndex.parts.count, legacyPlan.cuts.count + 20, "Soft prose-length cuts produce more pieces")

        var legacyRanges: [(isImage: Bool, stretch: Int, start: Int, count: Int)] = []
        var cuts = legacyPlan.cuts[...], stretch = 0, runStart = document.startIndex
        func recordStretch(_ range: Range<AttributedString.Index>) {
            guard !range.isEmpty else { return }
            var start = range.lowerBound, charsBefore = 0
            while let cut = cuts.first, cut.index < range.upperBound {
                cuts.removeFirst()
                guard cut.index > start else { continue }
                let len = String(document[start..<cut.index].characters).count
                legacyRanges.append((false, stretch, charsBefore, len))
                charsBefore += len; start = cut.index
            }
            let len = String(document[start..<range.upperBound].characters).count
            legacyRanges.append((false, stretch, charsBefore, len))
            stretch += 1
        }
        for run in document.runs where run.imageURL != nil {
            recordStretch(runStart..<run.range.lowerBound)
            legacyRanges.append((true, -1, 0, 0))
            runStart = run.range.upperBound
        }
        recordStretch(runStart..<document.endIndex)

        let imagePartID = try XCTUnwrap(newIndex.parts.first { if case .image = $0.content { return true }; return false }?.id)
        for (legacyOrdinal, entry) in legacyRanges.enumerated() where legacyOrdinal % 5 == 0 || entry.isImage {
            if entry.isImage {
                let mapped = try XCTUnwrap(LongDocument.legacyPlace(forLegacyPart: legacyOrdinal, fraction: 0.3, in: newIndex.parts))
                XCTAssertEqual(mapped.piece, imagePartID)
                XCTAssertEqual(mapped.fraction, 0.3, accuracy: 0.001)
            } else {
                for fraction in [0.0, 0.5, 0.9] {
                    let mapped = try XCTUnwrap(LongDocument.legacyPlace(forLegacyPart: legacyOrdinal, fraction: fraction, in: newIndex.parts))
                    let targetPiece = try XCTUnwrap(newIndex.parts[mapped.piece].piece)
                    XCTAssertEqual(targetPiece.stretch, entry.stretch)
                    let expectedChar = Double(entry.start) + Double(entry.count) * fraction
                    let actualChar = Double(targetPiece.charactersBefore) + Double(targetPiece.characters) * Double(mapped.fraction)
                    XCTAssertEqual(actualChar, expectedChar, accuracy: 2.0)
                }
            }
        }
    }
}
