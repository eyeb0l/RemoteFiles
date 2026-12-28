#if os(iOS)
import XCTest
import SwiftUI
import UIKit
@testable import RemoteFilesCore
@testable import RemoteFilesUI
@testable import Textual

@MainActor @Observable private final class LongDocumentFixtureState {
    var typeSize = DynamicTypeSize.large
    var width: CGFloat?
    let position = DocumentReadingPosition()
    let navigation = ReaderNavigationState()
}

private struct LongDocumentFixture: View {
    let text: String
    @Bindable var state: LongDocumentFixtureState
    var body: some View {
        NavigationStack {
            DocumentContentView(text: text, markdown: true, source: false, filename: "long.md",
                                readingPosition: state.position, navigation: state.navigation)
                .textual.structuredTextStyle(.reader)
                .environment(\.dynamicTypeSize, state.typeSize)
                .frame(width: state.width)
        }
    }
}

/// The widest band of the middle of the screen that none of `frames`, in the window's coordinates, covers.
@MainActor private func widestBareBand(_ window: UIWindow, _ frames: [CGRect]) -> CGFloat {
    var y: CGFloat = 200, widest: CGFloat = 0
    let bottom = window.bounds.height - 200
    for frame in frames.filter({ $0.height > 0 }).sorted(by: { $0.minY < $1.minY }) where frame.maxY > y {
        if frame.minY > y { widest = max(widest, min(frame.minY, bottom) - y) }
        y = frame.maxY
        if y >= bottom { break }
    }
    return y < bottom ? max(widest, bottom - y) : widest
}

private func isListingOrTable(_ run: AttributedString.Runs.Run) -> Bool {
    run.presentationIntent?.components.contains {
        switch $0.kind {
        case .codeBlock, .table, .tableHeaderRow, .tableRow, .tableCell: true
        default: false
        }
    } ?? false
}

/// A part's UTF-16 length without its listings and tables. Counted here, not with the app's
/// `selectableLength`, because it is what that is checked against.
private func proseUnits(_ part: MarkdownPart) -> Int {
    guard case .text(let text) = part.content else { return 0 }
    return text.runs.filter { !isListingOrTable($0) }.reduce(0) { $0 + text[$1.range].utf16.count }
}

private extension ProsePieceView {
    func show(_ layout: ProseLayout, traits: ProseTraits, openURL: OpenURLAction = .init { _ in .handled }) {
        apply(layout: layout, traits: traits, openURL: openURL, selectionGroup: nil,
              revealID: nil, revealCoordinator: nil, geometryCache: nil, onSelectionChanged: nil)
    }
}

private extension UIAccessibilityCustomRotor {
    func link(_ direction: UIAccessibilityCustomRotor.Direction, from element: UIAccessibilityElement) -> UIAccessibilityCustomRotorItemResult? {
        let predicate = UIAccessibilityCustomRotorSearchPredicate()
        predicate.searchDirection = direction
        predicate.currentItem = UIAccessibilityCustomRotorItemResult(targetElement: element, targetRange: nil)
        return itemSearchBlock(predicate)
    }
}

/// A long rendered document has views only for the pieces near the screen, and what is on screen
/// stays where it is while the pieces around it take their heights. See "Long documents" in
/// docs/READER.md.
@MainActor final class LongDocumentViewTests: XCTestCase {
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            var value = state
            value ^= value >> 33; value = value &* 0xff51afd7ed558ccd; value ^= value >> 33
            return value
        }
    }

    /// Prose under headings: about 4,500 blocks to the megabyte, as a long report or a book has.
    private static func source(bytes: Int, images: Bool = false) -> String {
        var generator = Seeded(state: UInt64(bytes))
        let words = "the remote folder keeps its files where the server put them and a careful reader checks each line before saving what was typed over a slow link".split(separator: " ")
        var out = "# Long document\n\n", section = 0
        while out.utf8.count < bytes {
            if Int.random(in: 0..<100, using: &generator) < 8 {
                section += 1
                out += "\n## Section \(section) " + (0..<3).map { _ in String(words.randomElement(using: &generator)!) }.joined(separator: " ") + "\n\n"
                if images, section % 40 == 0 { out += "![Figure \(section)](figure\(section).png)\n\n" }
            } else {
                out += (0..<Int.random(in: 8...28, using: &generator)).map { _ in String(words.randomElement(using: &generator)!) }.joined(separator: " ") + ".\n"
                if Int.random(in: 0..<10, using: &generator) < 3 { out += "\n" }
            }
        }
        return out
    }

    private static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return Int(info.phys_footprint) >> 20
    }

    private func documentScroll(_ view: UIView) -> UIScrollView? {
        if let value = view as? UIScrollView, value.contentSize.height > 2_000 { return value }
        return view.subviews.lazy.compactMap { self.documentScroll($0) }.first
    }

    private func waitUntil(_ seconds: Double = 8, _ condition: () -> Bool, _ message: @autoclosure () -> String = "Timed out",
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(message(), file: file, line: line)
    }

    /// How many screens high the pieces with views are between them.
    private func screensWithViews(_ window: UIWindow, _ scroll: UIScrollView) -> CGFloat {
        window.views(UITextInteractionView.self).reduce(0) { $0 + $1.bounds.height } / scroll.bounds.height
    }

    /// How much of the four screens from the top of the screen down has views, in screens.
    private func screensWithViewsAhead(_ window: UIWindow, _ scroll: UIScrollView) -> CGFloat {
        let top = scroll.contentOffset.y + scroll.adjustedContentInset.top, end = top + scroll.bounds.height * 4
        return window.views(UITextInteractionView.self).reduce(0) { sum, view in
            let frame = view.convert(view.bounds, to: scroll)
            return sum + max(0, min(frame.maxY, end) - max(frame.minY, top))
        } / scroll.bounds.height
    }

    /// The layers drawn where the text of a piece without views will be.
    private func sketches(_ root: CALayer) -> [CALayer] {
        (root.name == LongDocumentSketch.name ? [root] : []) + (root.sublayers ?? []).flatMap(sketches)
    }

    /// Where lines are drawn: what each layer's path covers, which can be less than the layer.
    private func marks(_ window: UIWindow) -> [CGRect] {
        sketches(window.layer).compactMap { layer in
            (layer as? CAShapeLayer)?.path.map { window.layer.convert($0.boundingBoxOfPath, from: layer) }
        }
    }

    private func keeper(_ root: UIView) -> LongDocumentKeeper? {
        if let probe = root as? LongDocumentBridge.Probe { return probe.keeper }
        return root.subviews.lazy.compactMap { self.keeper($0) }.first
    }

    /// Waits until the document has stopped changing height: its pieces near the screen are laid out.
    private func settle(_ scroll: UIScrollView, for quiet: Duration = .milliseconds(700)) async throws {
        var height = scroll.contentSize.height, offset = scroll.contentOffset.y, since = ContinuousClock.now
        let deadline = since + .seconds(10)
        while ContinuousClock.now - since < quiet, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
            if scroll.contentSize.height != height || scroll.contentOffset.y != offset {
                height = scroll.contentSize.height; offset = scroll.contentOffset.y; since = .now
            }
        }
    }

    private func open(_ text: String, _ state: LongDocumentFixtureState) async throws -> (window: TestWindow, scroll: UIScrollView, shown: Duration) {
        await state.navigation.prepare(text: text, markdown: true)
        XCTAssertEqual(state.navigation.index?.isDivided, true)
        let started = ContinuousClock.now
        let window = try TestWindow.show(LongDocumentFixture(text: text, state: state))
        addTeardownBlock { @MainActor in window.close() }
        try await waitUntil(30, { self.documentScroll(window) != nil }, "The document was never shown")
        let shown = ContinuousClock.now - started
        return (window, try XCTUnwrap(documentScroll(window)), shown)
    }

    /// The place the reader keeps for the top of the screen, once a scroll has made it record one.
    private func place(_ state: LongDocumentFixtureState, _ scroll: UIScrollView) async throws -> LongDocumentLayout.Place {
        scroll.contentOffset.y += 1
        try await Task.sleep(for: .milliseconds(150))
        let snapshot = try XCTUnwrap(state.position.overflowGeometry.snapshot)
        XCTAssertEqual(snapshot.kind, LongDocumentPlace.kind)
        // Recorded with it, so the place is the reader's own and not one a test put there.
        XCTAssertEqual(state.position.rendered.y, scroll.contentOffset.y + scroll.adjustedContentInset.top, accuracy: 1)
        let parts = try XCTUnwrap(state.navigation.index?.renderableParts)
        return try XCTUnwrap(LongDocumentPlace.saved(snapshot, in: parts))
    }

    /// How many characters into its piece the text at the top of the screen is.
    private func characterAtTop(_ window: UIWindow, _ scroll: UIScrollView) throws -> Int {
        let top = scroll.convert(CGPoint(x: scroll.bounds.midX, y: scroll.contentOffset.y + scroll.adjustedContentInset.top + 4), to: window)
        let text = try XCTUnwrap(window.views(UITextInteractionView.self).first {
            let frame = $0.convert($0.bounds, to: window)
            return frame.minY <= top.y && frame.maxY > top.y
        }, "The top of the screen is between two pieces")
        let position = try XCTUnwrap(text.closestPosition(to: text.convert(top, from: window)))
        return text.offset(from: text.beginningOfDocument, to: position)
    }

    private func reveal(_ heading: DocumentHeading, _ state: LongDocumentFixtureState, _ scroll: UIScrollView) async throws {
        state.navigation.show(heading)
        try await waitUntil(8, { state.navigation.pendingRevealID == nil }, "The heading was never shown")
        try await settle(scroll)
    }

    /// What each frame showed. Text that keeps its height may only move as far as the test scrolled.
    @MainActor private final class Sampler: NSObject {
        let window: UIWindow, views: (UIView) -> [UIView]
        /// How far the test has scrolled, in points down the document.
        var scrolled: CGFloat = 0
        private var last: [ObjectIdentifier: CGRect] = [:], lastScrolled: CGFloat = 0
        private(set) var frames = 0, displaced = 0, worst: CGFloat = 0, widestGap: CGFloat = 0
        private var link: CADisplayLink?
        init(window: UIWindow, views: @escaping (UIView) -> [UIView]) { self.window = window; self.views = views }
        func start() { let value = CADisplayLink(target: self, selector: #selector(tick)); value.add(to: .main, forMode: .common); link = value }
        func stop() { link?.invalidate(); link = nil }
        @objc private func tick() {
            var now: [ObjectIdentifier: CGRect] = [:]
            for text in views(window) {
                let frame = text.convert(text.bounds, to: window)
                guard frame.maxY > 0, frame.minY < window.bounds.height, frame.height > 0 else { continue }
                now[ObjectIdentifier(text)] = frame
            }
            widestGap = max(widestGap, widestBareBand(window, Array(now.values)))
            let expected = lastScrolled - scrolled
            for (key, frame) in now {
                guard let before = last[key], abs(before.height - frame.height) < 0.5 else { continue }
                let off = abs(frame.minY - before.minY - expected)
                if off > 1 { displaced += 1; worst = max(worst, off) }
            }
            last = now; lastScrolled = scrolled; frames += 1
        }
    }

    private func scroll(_ view: UIScrollView, by total: CGFloat, step: CGFloat = 30, sampler: Sampler) async throws {
        for _ in 0..<Int(abs(total) / step) {
            let move = total < 0 ? -step : step
            view.contentOffset.y += move
            sampler.scrolled += move
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    func testTheLargestDocumentIsShownAtOnceWithViewsOnlyForThePiecesNearItsTop() async throws {
        // As large as the reader renders: laid out at once, this took ten seconds and four gigabytes.
        let text = Self.source(bytes: 2_090_000)
        let state = LongDocumentFixtureState()
        let before = Self.footprint()
        let (window, scroll, shown) = try await open(text, state)
        XCTAssertLessThan(shown, .seconds(5))
        try await settle(scroll)
        // The screen and what is built below it at rest, of some 2,400 screens.
        XCTAssertLessThanOrEqual(screensWithViews(window, scroll), LongDocument.restScreens + 3)
        XCTAssertLessThan(Self.footprint() - before, 200, "MiB")
        XCTAssertGreaterThan(scroll.contentSize.height, 500_000, "Pieces not yet shown have the height they are expected to need")
    }

    func testReadingToTheEndKeepsViewsOnlyForThePiecesNearTheScreen() async throws {
        let text = Self.source(bytes: 700_000, images: true)
        let state = LongDocumentFixtureState()
        let (window, scroll, _) = try await open(text, state)
        let pieces = try XCTUnwrap(state.navigation.index?.parts.count)
        XCTAssertGreaterThan(pieces, 250)
        try await settle(scroll)
        let before = Self.footprint()
        var most: CGFloat = 0, steps = 0
        while scroll.contentOffset.y < scroll.contentSize.height - scroll.bounds.height - 2, steps < 4_000 {
            scroll.contentOffset.y = min(scroll.contentOffset.y + 600, scroll.contentSize.height - scroll.bounds.height)
            try await Task.sleep(for: .milliseconds(8))
            steps += 1; most = max(most, screensWithViews(window, scroll))
        }
        try await settle(scroll)
        XCTAssertLessThan(steps, 4_000)
        // The screen, and what is kept either side of it for a flick back.
        XCTAssertLessThanOrEqual(most, LongDocument.keptScreens * 2 + 3)
        XCTAssertLessThan(Self.footprint() - before, 150, "MiB")
        // The end of the document is its last piece, shown.
        let last = try await place(state, scroll)
        XCTAssertGreaterThanOrEqual(last.piece, pieces - 3)
        XCTAssertTrue(window.views(UITextInteractionView.self).contains { $0.convert($0.bounds, to: window).maxY > window.bounds.height / 2 })
    }

    func testAHeadingInAPieceWithoutViewsIsShownAndScrollingUpFromItMovesNothingOnScreen() async throws {
        let text = Self.source(bytes: 900_000)
        let state = LongDocumentFixtureState()
        let (window, scroll, _) = try await open(text, state)
        try await settle(scroll)
        let headings = try XCTUnwrap(state.navigation.index?.headings)
        let heading = headings[headings.count / 2]
        let piece = try XCTUnwrap(heading.target.partID)
        try await reveal(heading, state, scroll)
        let shown = try await place(state, scroll)
        XCTAssertLessThanOrEqual(abs(shown.piece - piece), 1, "The screen is on the piece the heading is in, and stays there as those around it are given their views")

        // Every piece above is yet to be measured, and each takes its real height as it comes near.
        let sampler = Sampler(window: window) { $0.views(UITextInteractionView.self) }
        sampler.start()
        try await self.scroll(scroll, by: -9_000, sampler: sampler)
        try await settle(scroll)
        XCTAssertGreaterThan(sampler.frames, 60)
        XCTAssertEqual(sampler.displaced, 0, "Text on screen moved by up to \(sampler.worst) points more than the scroll")
        XCTAssertLessThan(sampler.widestGap, 120, "The middle of the screen was without text")
        let above = try await place(state, scroll)
        XCTAssertLessThan(above.piece, shown.piece)

        // And back over pieces whose heights are known.
        try await self.scroll(scroll, by: 9_000, sampler: sampler)
        try await self.scroll(scroll, by: -9_000, sampler: sampler)
        try await settle(scroll)
        sampler.stop()
        XCTAssertEqual(sampler.displaced, 0, "Text on screen moved by up to \(sampler.worst) points more than the scroll")
        XCTAssertLessThan(sampler.widestGap, 120, "The middle of the screen was without text")
    }

    /// Reads two thirds of the way down, leaves the document and returns the place its history now holds.
    private func placeLeftTwoThirdsDown(_ text: String, savedIn file: URL, id: UUID) async throws -> LongDocumentLayout.Place {
        let state = LongDocumentFixtureState()
        await state.position.prepare(text: text, store: ReadingPositionStore(fileURL: file), connectionID: id, path: "/long.md")
        let (window, scroll, _) = try await open(text, state)
        try await settle(scroll)
        scroll.contentOffset.y = (scroll.contentSize.height * 2 / 3).rounded()
        try await settle(scroll, for: .milliseconds(1_500))
        let left = try await place(state, scroll)
        await state.position.flush()
        window.close()
        return left
    }

    func testAPlaceReadBeforeIsShownWhenTheDocumentOpens() async throws {
        // Through the reader's history on disk, as leaving a document and opening it again goes.
        let text = Self.source(bytes: 600_000)
        let file = temporaryURL().appendingPathComponent("positions.json"), id = UUID()
        let saved = try await placeLeftTwoThirdsDown(text, savedIn: file, id: id)
        XCTAssertGreaterThan(saved.piece, 100)

        let state = LongDocumentFixtureState()
        await state.position.prepare(text: text, store: ReadingPositionStore(fileURL: file), connectionID: id, path: "/long.md")
        XCTAssertEqual(state.position.overflowGeometry.snapshot?.kind, LongDocumentPlace.kind, "The place was kept on disk")
        let (window, scroll, _) = try await open(text, state)
        try await settle(scroll, for: .milliseconds(1_500))
        let shown = try await place(state, scroll)
        XCTAssertEqual(shown.piece, saved.piece)
        XCTAssertEqual(shown.fraction, saved.fraction, accuracy: 0.03)
        XCTAssertTrue(window.views(UITextInteractionView.self).contains {
            let frame = $0.convert($0.bounds, to: window)
            return frame.minY < window.bounds.height / 2 && frame.maxY > window.bounds.height / 2
        }, "The piece has its views")
    }

    func testAPlaceKeptWhenTheDocumentWasLaidOutAtOnceIsFoundAmongItsPieces() throws {
        let index = try DocumentTextIndex(text: Self.source(bytes: 300_000, images: true), markdown: true)
        let parts = index.parts
        let second = try XCTUnwrap(parts.filter { $0.piece?.stretch == 1 }.dropFirst(3).first)
        let piece = try XCTUnwrap(second.piece)
        XCTAssertGreaterThan(piece.charactersBefore, 0); XCTAssertGreaterThan(piece.characters, 400)
        let old = OverflowGeometryCache.Snapshot(kind: "prose", ordinal: 1, character: piece.charactersBefore + piece.characters / 4,
                                                 fraction: 0.3, viewportY: 120)
        let place = try XCTUnwrap(LongDocumentPlace.saved(old, in: parts))
        XCTAssertEqual(place.piece, second.id)
        XCTAssertEqual(place.fraction, 0.25, accuracy: 0.01)
        XCTAssertEqual(LongDocumentPlace.saved(.init(kind: "prose", ordinal: 0, character: 0, fraction: 0, viewportY: 0), in: parts)?.piece, 0)
        XCTAssertNil(LongDocumentPlace.saved(.init(kind: "prose", ordinal: 99, character: 0, fraction: 0, viewportY: 0), in: parts))
        XCTAssertNil(LongDocumentPlace.saved(.init(kind: "region", ordinal: 0, character: 0, fraction: 0, viewportY: 0), in: parts))
        XCTAssertNil(LongDocumentPlace.saved(.init(kind: LongDocumentPlace.kind, ordinal: parts.count, character: 0, fraction: 0, viewportY: 0), in: parts))
        XCTAssertNil(LongDocumentPlace.saved(nil, in: parts))
        let round = LongDocumentLayout.Place(piece: second.id, fraction: 0.75)
        let roundRestored = try XCTUnwrap(LongDocumentPlace.saved(LongDocumentPlace.snapshot(round, in: parts), in: parts))
        XCTAssertEqual(roundRestored.piece, round.piece)
        XCTAssertEqual(roundRestored.fraction, round.fraction, accuracy: 0.0001)
        // The top of the screen can be in an image, which is a part with no text of its own.
        let image = try XCTUnwrap(parts.first { if case .image = $0.content { return true } else { return false } })
        XCTAssertNil(image.piece)
        let onImage = LongDocumentLayout.Place(piece: image.id, fraction: 0.5)
        XCTAssertEqual(LongDocumentPlace.saved(LongDocumentPlace.snapshot(onImage, in: parts), in: parts), onImage)
    }

    /// A place being restored is held for a second or more while the pieces around it take their
    /// heights. A heading or Find result asked for meanwhile is where the reader means to be.
    func testAHeadingAskedForWhileAPlaceIsBeingRestoredIsWhereTheScreenStays() async throws {
        let text = Self.source(bytes: 600_000)
        let file = temporaryURL().appendingPathComponent("positions.json"), id = UUID()
        let saved = try await placeLeftTwoThirdsDown(text, savedIn: file, id: id)

        let state = LongDocumentFixtureState()
        await state.position.prepare(text: text, store: ReadingPositionStore(fileURL: file), connectionID: id, path: "/long.md")
        let (window, scroll, _) = try await open(text, state)
        try await Task.sleep(for: .milliseconds(200))
        let headings = try XCTUnwrap(state.navigation.index?.headings)
        let heading = headings[headings.count / 6]
        let piece = try XCTUnwrap(heading.target.partID)
        XCTAssertGreaterThan(saved.piece - piece, 50, "The heading is far from the place being restored")
        state.navigation.show(heading)
        try await waitUntil(8, { state.navigation.pendingRevealID == nil }, "The heading was never shown")
        // Left alone. A place still held is where the pieces go on being built: around the heading
        // there would be the one it is in and blank paper, until the reader touched the screen.
        try await waitUntil(2, { self.screensWithViewsAhead(window, scroll) >= 3 }, "The pieces after the heading were not built")
        try await settle(scroll, for: .milliseconds(1_500))
        let shown = try await place(state, scroll)
        XCTAssertLessThanOrEqual(abs(shown.piece - piece), 1, "The screen was drawn back towards the place it opened at")
    }

    /// A scroll that ends with no finger on it, as one to the top or from a keyboard does, can end a
    /// moment after a piece was given its views. The pause between pieces at rest then has to be
    /// waited out, not taken as there being nothing to do: nothing else asks again while the
    /// document is still.
    func testTextFurtherOutIsBuiltWhereverAScrollWithNoFingerEnds() async throws {
        let text = Self.source(bytes: 600_000)
        let state = LongDocumentFixtureState()
        let (window, scroll, _) = try await open(text, state)
        try await settle(scroll)
        let screen = scroll.bounds.height
        var short: [Int] = []
        for run in 0..<16 {
            // Distances that end at different points of a piece and of a frame.
            let distance = ((CGFloat(8 + run % 5 * 3) + CGFloat(run) * 0.37) * screen).rounded()
            scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentOffset.y + distance), animated: true)
            var offset = scroll.contentOffset.y, since = ContinuousClock.now
            while ContinuousClock.now - since < .milliseconds(150) {
                try await Task.sleep(for: .milliseconds(10))
                if scroll.contentOffset.y != offset { offset = scroll.contentOffset.y; since = .now }
            }
            // Left alone from here: three of the four screens ahead is more than a scroll leaves built.
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline, screensWithViewsAhead(window, scroll) < 3 { try await Task.sleep(for: .milliseconds(20)) }
            if screensWithViewsAhead(window, scroll) < 3 { short.append(run) }
        }
        XCTAssertEqual(short, [], "After these scrolls the text further out was not built")
    }

    /// A flick carries the screen past more text than can be built on the way. Where the text
    /// isn't, lines are drawn where it will be, and they go as the text comes. The test moves the
    /// screen as a flick does, in one step, and says itself that a scroll is under way: only a
    /// finger makes one that the reader is told of.
    func testAScrollTooFastForItsTextShowsLinesWhereTheTextWillBe() async throws {
        let text = Self.source(bytes: 600_000)
        let state = LongDocumentFixtureState()
        let (window, scroll, _) = try await open(text, state)
        try await settle(scroll)
        let keeper = try XCTUnwrap(keeper(window))
        func texts() -> [CGRect] { window.views(UITextInteractionView.self).map { $0.convert($0.bounds, to: window) } }
        func lines() -> [CGRect] { marks(window) }
        XCTAssertEqual(lines().count, 0, "None with the document still and its text there")

        // With the document still, a move to where no text is built draws nothing: the text is a moment away.
        scroll.contentOffset.y += scroll.bounds.height * 30
        XCTAssertGreaterThan(widestBareBand(window, texts()), 300, "The move did not leave the text behind, and shows nothing")
        XCTAssertEqual(lines().count, 0)
        try await waitUntil(4, { widestBareBand(window, texts()) < 60 }, "The text was never built")
        XCTAssertEqual(lines().count, 0)

        // On the way somewhere, the same move has lines over all of the screen but the space between two pieces.
        keeper.isMoving = true
        for distance in [30, -12, 25] as [CGFloat] {
            scroll.contentOffset.y += scroll.bounds.height * distance
            XCTAssertGreaterThan(widestBareBand(window, texts()), 300, "The move did not leave the text behind, and shows nothing")
            XCTAssertLessThan(widestBareBand(window, texts() + lines()), 60, "Part of the screen had neither text nor lines")
            // Those for the stretch just left are gone, not kept: a screen either side is all there is.
            XCTAssertLessThan(lines().reduce(0) { $0 + $1.height }, scroll.bounds.height * 4.5)
            XCTAssertTrue(lines().allSatisfy { $0.height <= LongDocumentSketch.span + 0.5 })
        }
        // Where it stops, a line drawn stays until its text is there, and then goes.
        keeper.isMoving = false
        XCTAssertLessThan(widestBareBand(window, texts() + lines()), 60)
        var bare: CGFloat = 0
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline, widestBareBand(window, texts()) >= 60 || !lines().isEmpty {
            // As it would be drawn. A layout that changes the heights above the screen moves the
            // scroll position to match as UIKit lays the frame out, and this can be asked between
            // the two, when the lines are placed for a position not yet taken: seen in three runs
            // of twelve, 474 points bare with the lines some thousands of points off.
            window.layoutIfNeeded()
            bare = max(bare, widestBareBand(window, texts() + lines()))
            try await Task.sleep(for: .milliseconds(8))
        }
        XCTAssertLessThan(bare, 60, "The lines went before the text came")
        XCTAssertLessThan(widestBareBand(window, texts()), 60, "The text was never built")
        XCTAssertEqual(lines().count, 0, "Lines were left with the text built")
    }

    /// A hand flicking as fast as it can comes down on the lines and is gone again in a tenth of a
    /// second: text built for it was there for a moment and gone, 106 times in 184 flicks on the
    /// phone. The test has no finger, so it says one is down and how fast it moves.
    func testAFingerComeDownOnLinesGetsNoTextWhileItMayFlickOn() async throws {
        let text = Self.source(bytes: 600_000)
        let state = LongDocumentFixtureState()
        let (window, scroll, _) = try await open(text, state)
        try await settle(scroll)
        let keeper = try XCTUnwrap(keeper(window))
        func texts() -> [CGRect] { window.views(UITextInteractionView.self).map { $0.convert($0.bounds, to: window) } }
        func lines() -> [CGRect] { marks(window) }

        // Among text that is built, a finger is nothing to wait for.
        keeper.fingerIsDown = true; keeper.fingerSpeedForTests = 6_000
        keeper.fingerCame()
        XCTAssertFalse(keeper.fingerMayFlickOn)

        // Carried past everything built and moving as a flick does: lines, and no text.
        keeper.isMoving = true
        scroll.contentOffset.y += scroll.bounds.height * 30
        keeper.fingerCame()
        XCTAssertTrue(keeper.fingerMayFlickOn)
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(10))
            scroll.contentOffset.y += 2
            XCTAssertGreaterThan(widestBareBand(window, texts()), 300, "Text was built under a finger flicking on")
            XCTAssertLessThan(widestBareBand(window, texts() + lines()), 60, "Part of the screen had neither text nor lines")
        }
        XCTAssertTrue(keeper.fingerMayFlickOn)
        // The finger stops dead without leaving. The gesture still gives the speed of its last
        // move; with nothing moved it has stopped, and the text is built.
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(keeper.fingerMayFlickOn)
        try await waitUntil(2, { widestBareBand(window, texts()) < 60 }, "A finger that stopped was given no text")

        // A finger that comes down and drags slowly has waited long enough after a moment.
        keeper.fingerSpeedForTests = 500
        scroll.contentOffset.y -= scroll.bounds.height * 12
        keeper.fingerCame()
        XCTAssertTrue(keeper.fingerMayFlickOn)
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(10))
            scroll.contentOffset.y += 2
        }
        XCTAssertFalse(keeper.fingerMayFlickOn)
        try await waitUntil(2, { widestBareBand(window, texts()) < 60 }, "A finger dragging slowly was given no text")

        // Fast scrollbar-thumb scrubbing moves contentOffset rapidly with zero pan velocity.
        keeper.fingerSpeedForTests = nil
        scroll.contentOffset.y += scroll.bounds.height * 25
        keeper.fingerCame()
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(10))
            scroll.contentOffset.y += 100
            XCTAssertTrue(keeper.fingerMayFlickOn, "Fast offset scrubbing holds off text builds like a fast flick")
        }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(keeper.fingerMayFlickOn, "Pausing the scrubber immediately allows text to build")
        try await waitUntil(2, { widestBareBand(window, texts()) < 60 }, "A paused scrubber was given no text")
        keeper.fingerIsDown = false; keeper.isMoving = false; keeper.fingerSpeedForTests = nil
    }

    func testThePlaceIsKeptWhenTheTextChangesSizeOrTheColumnItsWidth() async throws {
        let text = Self.source(bytes: 600_000)
        let state = LongDocumentFixtureState()
        let (window, scroll, _) = try await open(text, state)
        try await settle(scroll)
        let headings = try XCTUnwrap(state.navigation.index?.headings)
        try await reveal(headings[headings.count / 2], state, scroll)
        scroll.contentOffset.y += 300
        try await settle(scroll)
        let before = try await place(state, scroll)
        let character = try characterAtTop(window, scroll)

        state.typeSize = .accessibility1
        try await settle(scroll, for: .milliseconds(1_500))
        let larger = try await place(state, scroll)
        XCTAssertEqual(larger.piece, before.piece)
        XCTAssertEqual(larger.fraction, before.fraction, accuracy: 0.05)
        // A proportion of the piece, not a character of it: within a few lines of where it was
        // (18 and 30 characters when measured, under a line).
        let largerCharacter = try characterAtTop(window, scroll)
        XCTAssertLessThan(abs(largerCharacter - character), 200)

        state.width = 300
        try await settle(scroll, for: .milliseconds(1_500))
        let narrower = try await place(state, scroll)
        XCTAssertEqual(narrower.piece, before.piece)
        XCTAssertEqual(narrower.fraction, before.fraction, accuracy: 0.08)
        let narrowerCharacter = try characterAtTop(window, scroll)
        XCTAssertLessThan(abs(narrowerCharacter - character), 200)
    }

    func testAPieceWithASelectionKeepsItsViewsFarFromTheScreen() async throws {
        let text = Self.source(bytes: 600_000)
        let state = LongDocumentFixtureState()
        let (window, scroll, _) = try await open(text, state)
        try await settle(scroll)
        weak var selected = try XCTUnwrap(window.views(UITextInteractionView.self).first)
        let model = try XCTUnwrap(selected?.model)
        model.selectedRange = TextRange(start: model.startPosition, end: model.endPosition)
        try await Task.sleep(for: .milliseconds(200))

        scroll.contentOffset.y = scroll.contentSize.height * 0.6
        try await settle(scroll)
        XCTAssertNotNil(selected?.window, "The selection is still there to come back to")
        XCTAssertNotNil(model.selectedRange)
        XCTAssertLessThanOrEqual(screensWithViews(window, scroll), LongDocument.restScreens * 2 + 6, "The piece selected, and those near the screen")

        model.selectedRange = nil
        try await waitUntil(5, { selected?.window == nil }, "A piece far from the screen kept its views with nothing selected")
    }

    /// Each piece is a text of its own to the renderer. To the reader they are one document, where
    /// selecting somewhere else, or tapping the text, puts the selection there was away.
    func testASelectionOrATapInOnePieceEndsTheSelectionInAnother() async throws {
        let text = Self.source(bytes: 600_000)
        let state = LongDocumentFixtureState()
        let (window, scroll, _) = try await open(text, state)
        try await settle(scroll)
        let views = window.views(UITextInteractionView.self)
        let first = try XCTUnwrap(views.first?.model), last = try XCTUnwrap(views.last?.model)
        XCTAssertFalse(first === last)
        first.selectedRange = TextRange(start: first.startPosition, end: first.endPosition)
        last.selectedRange = TextRange(start: last.startPosition, end: last.endPosition)
        XCTAssertNil(first.selectedRange, "Two pieces had a selection at once")
        XCTAssertNotNil(last.selectedRange)
        // A tap on text in another piece, as `UITextInteractionView` handles one.
        first.dismissSelection()
        XCTAssertNil(last.selectedRange, "A tap in one piece left the selection in another")
    }

    /// A long document of 60–140 line Swift listings virtualizes each tall listing into line chunks
    /// inside its Overflow container while keeping exact newline copy across chunk boundaries,
    /// full horizontal scroll width for an offscreen widest line, Find reveal into an offscreen
    /// chunk, and bounded memory across jumps.
    func testLongCodeListingsKeepExactCopyWidestWidthFindRevealAndBoundedMemory() async throws {
        StructuredText.clearCodeHighlightCache()
        var lines: [String] = []
        for i in 0..<110 {
            if i == 23 || (24..<50).contains(i) {
                // Covers both a blank boundary line (23) and a full 24+ line all-blank middle chunk.
                lines.append("")
            } else if i == 105 {
                lines.append("let widest_offscreen_marker = \"" + String(repeating: "x", count: 160) + "\"")
            } else if i == 98 {
                lines.append("let deep_find_target_alpha = 98")
            } else {
                lines.append("let line_\(i) = step(\(i))")
            }
        }
        let listingBody = lines.joined(separator: "\n")
        // Also verify a listing with 1 nonblank line followed by 97 trailing blank lines (which
        // creates trailing all-blank chunks) copies with the exact trailing newline count.
        let trailingBlankListing = "let trailing_blank_probe = 1" + String(repeating: "\n", count: 97)
        // Build a divided document (~1,100 blocks) with our probe listings first followed by varied listings.
        var doc = "# Code Reference\n\n## Probe\n\n```swift\n\(listingBody)\n```\n\n## Trailing Blanks\n\n```swift\n\(trailingBlankListing)\n```\n\n"
        doc += Self.codeListingsSource(blocks: 1_100, language: "swift", withProse: true, lineRange: 60...110)

        let state = LongDocumentFixtureState()
        let memBefore = Self.footprint()
        let (window, scroll, shown) = try await open(doc, state)
        XCTAssertLessThan(shown, .seconds(6))
        try await settle(scroll)

        // 1. Widest line at line 105 (in an offscreen chunk) still gives the horizontal scroll view
        //    its full horizontal scroll width.
        let codeScroll = try XCTUnwrap(window.views(UIScrollView.self).first { $0 !== scroll && $0.contentSize.width > $0.bounds.width + 200 },
                                       "The chunked listing kept the full width of its widest offscreen line")
        XCTAssertGreaterThan(codeScroll.contentSize.width, 900)

        // 2. Selection & copy across chunk 0 -> all-blank chunk 1 -> chunk 2 preserves the exact
        //    newlines, reconciles the active selection itself as offscreen chunks mount, keeps
        //    offset math consistent with copied text, and reconstructs a single Swift code block.
        let codeOverlay = try XCTUnwrap(codeScroll.views(UITextInteractionView.self).first)
        let model = codeOverlay.model
        let initialEnd = model.endPosition
        // Selecting triggers retainAllChunks so every chunk in the code block mounts while the
        // existing selectedRange reconciles without dropping.
        model.selectedRange = TextRange(start: model.startPosition, end: initialEnd)
        try await waitUntil(4, {
            let full = model.attributedText(in: TextRange(start: model.startPosition, end: model.endPosition))
            return full.string.contains("widest_offscreen_marker")
        }, "Active selection mounts all chunks of the listing")
        XCTAssertNotNil(model.selectedRange, "Active selection must survive offscreen chunk mounting")
        let fullRange = TextRange(start: model.startPosition, end: model.endPosition)
        let selected = model.attributedText(in: fullRange)
        XCTAssertEqual(model.offset(from: fullRange.start, to: fullRange.end), listingBody.utf16.count,
                       "Selection offsets must stay consistent with joined chunk newlines")
        let formatter = Formatter(selected)
        XCTAssertEqual(formatter.plainText(), listingBody, "Copy across chunk boundaries must preserve exact newlines and all-blank chunks")
        XCTAssertTrue(formatter.html().hasPrefix("<pre><code class=\"language-swift\">"))
        XCTAssertEqual(formatter.html().components(separatedBy: "<pre>").count - 1, 1, "All chunks merge into one code block")
        model.selectedRange = nil

        // 3. Find reveals a match at line 98 inside an initially offscreen chunk.
        state.navigation.isFinding = true
        state.navigation.query = "deep_find_target_alpha"
        await state.navigation.search(inSource: false)
        XCTAssertEqual(state.navigation.matches.count, 1)
        try await waitUntil(6, { state.navigation.pendingRevealID == nil }, "Find revealed the match inside an offscreen code chunk")
        XCTAssertGreaterThan(scroll.contentOffset.y, 1_000, "Find scrolled down to line 98 inside the chunked listing")

        // 3b. Reveal the 1-nonblank + 97-trailing-blank-lines listing and verify exact copy & offset count.
        state.navigation.query = "trailing_blank_probe"
        await state.navigation.search(inSource: false)
        XCTAssertEqual(state.navigation.matches.count, 1)
        try await waitUntil(6, { state.navigation.pendingRevealID == nil }, "Find revealed the trailing-blank listing")
        let trailingScroll = try XCTUnwrap(window.views(UIScrollView.self).first { candidate in
            candidate !== scroll && candidate.views(UITextInteractionView.self).first.map {
                let m = $0.model
                return m.attributedText(in: TextRange(start: m.startPosition, end: m.endPosition)).string.contains("trailing_blank_probe")
            } == true
        }, "Found the trailing-blank probe code listing")
        let trailingModel = try XCTUnwrap(trailingScroll.views(UITextInteractionView.self).first?.model)
        trailingModel.selectedRange = TextRange(start: trailingModel.startPosition, end: trailingModel.endPosition)
        try await waitUntil(4, {
            trailingModel.offset(from: trailingModel.startPosition, to: trailingModel.endPosition) == trailingBlankListing.utf16.count
        }, "All trailing-blank chunks mount with exact newline count")
        let trailingFull = TextRange(start: trailingModel.startPosition, end: trailingModel.endPosition)
        XCTAssertEqual(Formatter(trailingModel.attributedText(in: trailingFull)).plainText(), trailingBlankListing)
        trailingModel.selectedRange = nil
        state.navigation.isFinding = false; state.navigation.query = ""

        // 4. Jumping across the document keeps memory bounded (no runaway ARGB backing-store bloat).
        for frac in [0.25, 0.55, 0.80] as [CGFloat] {
            scroll.contentOffset.y = (scroll.contentSize.height * frac).rounded()
            try await Task.sleep(for: .milliseconds(700))
        }
        XCTAssertLessThan(Self.footprint() - memBefore, 180, "MiB added across long Swift code listings")
    }

    /// Native CoreText `ProseText` matches SwiftUI `StructuredText` copy output (plain text + HTML),
    /// link hit-testing, lazy `UITextInteraction` installation, VoiceOver accessibility elements,
    /// Find reveal across tiled strips, Dynamic Type reflow, and fallback for non-prose blocks.
    func testProseTextCopySelectionLinksAccessibilityFindAndDynamicTypeParity() async throws {
        StructuredText.clearProseLayoutCache()
        let richMarkdown = """
        # Native Prose Parity

        A paragraph with **bold**, *italic*, `inlineCode()`, ~~struck~~, and a [Guide Link](https://example.com/guide) plus unicode 日本語 🚀 and مرحبا.

        ## Lists and Quotations

        - First bullet with *emphasis*
        - Second bullet with `code`

        99. Ninety-ninth item
        100. Hundredth item verifying three-digit marker alignment

        > Quoted passage with **strong** styling and a [Quote Link](https://example.com/quote).

        ---

        """ + (0..<24).map { idx in
            "Filler paragraph \(idx) pushes the document past the vertical tiling threshold so multiple strips mount around the viewport."
        }.joined(separator: "\n\n") + "\n\nFinal target paragraph containing unique_prose_find_needle_42 for reveal testing.\n"

        // 1. Mount under `.reader` style (routes prose-only document to ProseText).
        let state = LongDocumentFixtureState()
        let (window, scroll) = try await openUndivided(richMarkdown, state)
        try await waitUntil(4, {
            window.subtree.contains { $0 is ProsePieceView } &&
            window.views(UITextInteractionView.self).contains { $0.model.hasText }
        }, "ProsePieceView and its UITextInteractionView must mount for prose-only Markdown")

        let proseView = try XCTUnwrap(window.views(ProsePieceView.self).first)
        let proseOverlay = try XCTUnwrap(window.views(UITextInteractionView.self).first { $0.model.hasText })
        let fullProseRange = TextRange(start: proseOverlay.model.startPosition, end: proseOverlay.model.endPosition)
        let proseAttributed = proseOverlay.model.attributedText(in: fullProseRange)
        let proseFormatter = Formatter(proseAttributed)
        let prosePlain = proseFormatter.plainText()
        let proseHTML = proseFormatter.html()

        // 2. Compare against SwiftUI fallback StructuredText (no proseStyle) for exact copy parity.
        let prepared = try DocumentPolicy.prepareMarkdown(richMarkdown).document
        let fallbackWindow = try TestWindow.show(ScrollView {
            StructuredText(prepared)
                .padding(20)
                .frame(maxWidth: 760, alignment: .leading)
        }
        .textual.textSelection(.enabled))
        defer { fallbackWindow.close() }
        try await waitUntil(4, {
            fallbackWindow.views(UITextInteractionView.self).contains { $0.model.hasText }
        }, "Fallback StructuredText must mount for copy parity comparison")
        XCTAssertFalse(fallbackWindow.subtree.contains { $0 is ProsePieceView }, "Default style without proseStyle must stay on fallback")
        let fallbackOverlay = try XCTUnwrap(fallbackWindow.views(UITextInteractionView.self).first { $0.model.hasText })
        let fullFallbackRange = TextRange(start: fallbackOverlay.model.startPosition, end: fallbackOverlay.model.endPosition)
        let fallbackFormatter = Formatter(fallbackOverlay.model.attributedText(in: fullFallbackRange))
        let expectedPlain = fallbackFormatter.plainText()
        let canonicalHTML = Formatter(prepared).html().replacingOccurrences(of: "\n<hr />\n", with: "\n")
        XCTAssertEqual(prosePlain, expectedPlain, "ProseText plain-text copy must match StructuredText byte-for-byte")
        XCTAssertEqual(proseHTML, canonicalHTML, "ProseText HTML copy must match canonical Formatter(prepared).html() byte-for-byte")
        fallbackWindow.close()

        // 3. Verify link hit-testing and lazy UITextInteraction installation on hitTest.
        var guideLinkPoint: CGPoint?
        for y in stride(from: CGFloat(4), to: min(proseOverlay.bounds.height, 420), by: 4) {
            for x in stride(from: CGFloat(4), to: proseOverlay.bounds.width, by: 8) {
                let p = CGPoint(x: x, y: y)
                if proseOverlay.model.url(for: p)?.absoluteString == "https://example.com/guide" {
                    guideLinkPoint = p
                    break
                }
            }
            if guideLinkPoint != nil { break }
        }
        let linkPoint = try XCTUnwrap(guideLinkPoint, "Guide link must be hit-testable in ProseText")
        XCTAssertTrue(proseOverlay.gestureRecognizers?.isEmpty ?? true, "UITextInteraction should stay deferred until touch/selection")
        _ = proseOverlay.hitTest(linkPoint, with: nil)
        XCTAssertFalse(proseOverlay.gestureRecognizers?.isEmpty ?? true, "hitTest must install UITextInteraction synchronously before touch delivery")

        // 4. Verify VoiceOver accessibility elements (headings, ordered markers, merged links, rotor, hidden overlay).
        XCTAssertFalse(proseOverlay.isAccessibilityElement)
        XCTAssertTrue(proseOverlay.accessibilityElementsHidden)
        let axElements = try XCTUnwrap(proseView.accessibilityElements as? [UIAccessibilityElement])
        XCTAssertTrue(axElements.contains { $0.accessibilityLabel == "Native Prose Parity" && $0.accessibilityTraits.contains([.header, .staticText]) })
        XCTAssertTrue(axElements.contains { $0.accessibilityLabel == "Lists and Quotations" && $0.accessibilityTraits.contains([.header, .staticText]) })
        XCTAssertTrue(axElements.contains { $0.accessibilityLabel == "99." }, "Ordered list markers must stay readable to VoiceOver")
        XCTAssertTrue(axElements.contains { $0.accessibilityLabel == "100." }, "Three-digit ordered list markers must stay readable to VoiceOver")
        XCTAssertTrue(axElements.contains { element in
            (element.accessibilityCustomActions ?? []).contains { $0.name == "Open Guide Link" }
        })
        let rotors = try XCTUnwrap(proseView.accessibilityCustomRotors)
        let linkRotor = try XCTUnwrap(rotors.first { $0.systemRotorType == .link })
        let nextPredicate = UIAccessibilityCustomRotorSearchPredicate()
        nextPredicate.searchDirection = .next
        let firstRotorHit = try XCTUnwrap(linkRotor.itemSearchBlock(nextPredicate))
        let firstRotorElem = try XCTUnwrap(firstRotorHit.targetElement as? UIAccessibilityElement)
        XCTAssertEqual(firstRotorElem.accessibilityLabel, "Guide Link")
        XCTAssertTrue(axElements.contains { $0 === firstRotorElem }, "Rotor targets must be in-tree accessibility elements")
        // Starting from an ordinary paragraph between the two links must advance forward to Quote Link (not jump back to Guide Link).
        let midParagraph = try XCTUnwrap(axElements.first { $0.accessibilityLabel == "Lists and Quotations" })
        nextPredicate.currentItem = UIAccessibilityCustomRotorItemResult(targetElement: midParagraph, targetRange: nil)
        let nextFromParagraph = try XCTUnwrap(linkRotor.itemSearchBlock(nextPredicate))
        let nextFromParagraphElem = try XCTUnwrap(nextFromParagraph.targetElement as? UIAccessibilityElement)
        XCTAssertEqual(nextFromParagraphElem.accessibilityLabel, "Quote Link")
        XCTAssertTrue(axElements.contains { $0 === nextFromParagraphElem })
        let prevFromParagraph = try XCTUnwrap(linkRotor.link(.previous, from: midParagraph))
        XCTAssertEqual((prevFromParagraph.targetElement as? UIAccessibilityElement)?.accessibilityLabel, "Guide Link")

        // 5. Verify Find reveal scrolls into a tall tiled ProsePieceView to the distant needle,
        //    and closing Find disarms/removes the reveal probe.
        XCTAssertGreaterThan(proseView.bounds.height, 960, "Fixture must exceed strip height to exercise vertical tiling")
        state.navigation.isFinding = true
        state.navigation.query = "unique_prose_find_needle_42"
        await state.navigation.search(inSource: false)
        XCTAssertEqual(state.navigation.matches.count, 1, "Find must match unique needle")
        try await waitUntil(4, { state.navigation.pendingRevealID == nil && scroll.contentOffset.y > 400 }, "Find reveal must scroll to distant needle inside ProsePieceView")
        state.navigation.isFinding = false
        state.navigation.query = ""
        try await waitUntil(4, { !proseView.subtree.contains { $0 is NavigationRevealBridge.Probe } }, "Clearing Find must disarm and remove reveal probe")

        // 6. Verify Dynamic Type reflow updates laid-out height and retains link hit-testing.
        let heightAtLarge = proseView.bounds.height
        state.typeSize = .accessibility2
        try await waitUntil(4, { proseView.bounds.height > heightAtLarge * 1.25 }, "Dynamic Type increase must reflow ProsePieceView taller")
        var linkFoundAfterReflow = false
        for y in stride(from: CGFloat(4), to: min(proseOverlay.bounds.height, 700), by: 6) {
            for x in stride(from: CGFloat(4), to: proseOverlay.bounds.width, by: 10) {
                if proseOverlay.model.url(for: CGPoint(x: x, y: y))?.absoluteString == "https://example.com/guide" {
                    linkFoundAfterReflow = true
                    break
                }
            }
            if linkFoundAfterReflow { break }
        }
        XCTAssertTrue(linkFoundAfterReflow, "Link hit-testing must stay accurate after Dynamic Type reflow")

        StructuredText.clearProseLayoutCache()
    }

    private static let mixedMarkdown = """
    # Mixed

    First paragraph with a [first link](https://example.com/first), and enough words after it to need a second line on a phone.

    ```swift
    let ignored = "outside the document's selection"
    ```

    A [second link](https://example.com/second) in a paragraph below the listing, with **bold** text and enough words to need a second line.

    - One item
    - Another item

    | A | B |
    | - | - |
    | one | two |

    1. A step with a listing of its own

       ```sh
       make
       ```

    > A quotation, long enough that it too is wrapped onto a second line in a column as narrow as this.

    Last paragraph.
    """

    /// Shows a document with the reader's style, with or without the native prose renderer, and returns its outer text.
    private func show(_ markdown: String, native: Bool, size: DynamicTypeSize = .large) async throws -> (window: TestWindow, text: UITextInteractionView) {
        let prepared = try DocumentPolicy.prepareMarkdown(markdown).document
        let window = try TestWindow.show(ScrollView {
            StructuredText(prepared)
                .transformEnvironment(\.proseStyle) { if !native { $0 = nil } }
                .textual.structuredTextStyle(.reader)
                .textual.textSelection(.enabled)
                .frame(width: 350, alignment: .leading)
        }
        .environment(\.dynamicTypeSize, size))
        addTeardownBlock { @MainActor in window.close() }
        let outer = { window.views(UITextInteractionView.self).first { $0.model.hasText && !self.isInsideHorizontalScroll($0, window) } }
        try await waitUntil(8, { outer() != nil }, "The document's text must mount")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(window.subtree.contains { $0 is ProsePieceView }, native)
        return (window, try XCTUnwrap(outer()))
    }

    /// A code block or table is drawn by SwiftUI and the prose around it natively, but the document is still one text to
    /// select, copy and tap links in.
    func testProseAroundListingsAndTablesIsDrawnNativelyAsOneText() async throws {
        let (window, text) = try await show(Self.mixedMarkdown, native: true)
        let (_, reference) = try await show(Self.mixedMarkdown, native: false)
        XCTAssertEqual(window.views(ProsePieceView.self).count, 3, "The prose above the listing, below it, and below the table and the step")
        XCTAssertEqual(window.views(UITextInteractionView.self).filter { !isInsideHorizontalScroll($0, window) }.count, 1)

        func whole(_ model: TextSelectionModel) -> TextRange { TextRange(start: model.startPosition, end: model.endPosition) }
        let copy = Formatter(text.model.attributedText(in: whole(text.model)))
        let expected = Formatter(reference.model.attributedText(in: whole(reference.model)))
        XCTAssertEqual(copy.plainText(), expected.plainText())
        // SwiftUI's text doesn't say which of its words are bold, so its copy is without the tags.
        XCTAssertEqual(copy.html().replacingOccurrences(of: "<strong>bold</strong>", with: "bold"), expected.html())

        // Each paragraph's rectangles, which the selection, the reading position and taps all go by.
        let string = text.model.text(in: whole(text.model)) as NSString
        let model = text.model
        for words in ["first link", "second link", "Another item", "A step with a listing", "Last paragraph"] {
            let range = string.range(of: words)
            // From the second character: the place before a paragraph's first is the end of the one above.
            let start = try XCTUnwrap(model.position(from: model.startPosition, offset: range.location + 1))
            let end = try XCTUnwrap(model.position(from: model.startPosition, offset: NSMaxRange(range)))
            let rect = model.firstRect(for: TextRange(start: start, end: end))
            let middle = CGPoint(x: rect.midX, y: rect.midY)
            let hit = try XCTUnwrap(model.closestPosition(to: middle))
            XCTAssertTrue(NSLocationInRange(model.offset(from: model.startPosition, to: hit), range), words)
            XCTAssertEqual(model.url(for: middle)?.lastPathComponent, words.hasSuffix("link") ? words.components(separatedBy: " ").first : nil)
        }

        // A sideways scroll starts on the listing, not on the text over it.
        let listing = try XCTUnwrap(window.views(UIScrollView.self).first { $0 !== window.views(UIScrollView.self).first })
        XCTAssertFalse(text.point(inside: text.convert(CGPoint(x: listing.bounds.midX, y: listing.bounds.midY), from: listing), with: nil))
    }

    /// Text SwiftUI draws, such as a step with a listing in it, is spaced as the text drawn natively around it.
    func testTextIsSpacedAlikeByBothRenderers() async throws {
        let paragraph = String(repeating: "words that fill a line ", count: 7) + "end.\n\n"
        for size in [DynamicTypeSize.large, .accessibility5] {
            for (name, markdown) in [("paragraphs", String(repeating: paragraph, count: 5)), ("steps", (1...5).map { "\($0). " + paragraph }.joined()),
                                     ("quotations", String(repeating: "> " + paragraph, count: 5)), ("mixed", Self.mixedMarkdown)] {
                let native = try await show(markdown, native: true, size: size).text.bounds.height
                let swiftUI = try await show(markdown, native: false, size: size).text.bounds.height
                // Each block's height is rounded, to a whole point natively and to a pixel by SwiftUI.
                XCTAssertEqual(native, swiftUI, accuracy: 6, "\(name) at \(size)")
            }
        }
    }

    func testProseWithoutTextSelectionKeepsTheSwiftUIRenderer() async throws {
        let prose = try DocumentPolicy.prepareMarkdown("Prose with a [link](https://example.com).").document
        let window = try TestWindow.show(VStack {
            StructuredText(prose).textual.structuredTextStyle(.reader)
            StructuredText(prose).textual.structuredTextStyle(.reader).textual.textSelection(.enabled)
        })
        defer { window.close() }
        try await waitUntil(4, { !window.views(ProsePieceView.self).isEmpty }, "The selectable copy must use the prose view")
        XCTAssertEqual(window.views(ProsePieceView.self).count, 1, "The prose view has no link handling without selection")
    }

    /// Voice Control and Switch Control can tap a link's activation point, so it must be on the text.
    func testALinksActivationPointIsOnItsText() async throws {
        let markdown = """
        [Go](https://example.com/short)

        [A link long enough to need a second line for its last word](https://example.com/wrapped)

        Some words before [a link that starts part-way along a line and wraps](https://example.com/inline) and after.
        """
        for size in [DynamicTypeSize.large, .accessibility5] {
            let state = LongDocumentFixtureState()
            state.typeSize = size
            let (window, _) = try await openUndivided(markdown, state)
            try await waitUntil(4, { window.views(UITextInteractionView.self).contains { $0.model.hasText } })
            let prose = try XCTUnwrap(window.views(ProsePieceView.self).first)
            let overlay = try XCTUnwrap(window.views(UITextInteractionView.self).first { $0.model.hasText })
            let elements = try XCTUnwrap(prose.accessibilityElements as? [UIAccessibilityElement])
            // UIKit leaves these conversions undone while no assistive technology runs, so undo the same one.
            let origin = UIAccessibility.convertToScreenCoordinates(overlay.bounds, in: overlay).origin
            let opened = elements.filter { $0.accessibilityTraits.contains(.link) }.map { link in
                let point = link.accessibilityActivationPoint
                return overlay.model.url(for: CGPoint(x: point.x - origin.x, y: point.y - origin.y))?.lastPathComponent
            }
            XCTAssertEqual(opened, ["short", "wrapped", "inline"], "At \(size)")
            window.close()
        }
    }

    /// Covers the adversarial review invariants: RTL & Indic selection/copy/Find highlight geometry,
    /// layout position parity vs SwiftUI ReaderMarkdownStyle, VoiceOver link activation & merged
    /// styled links, cache normalization/width guards, and UTF-16 `"prose"` upgrade migration.
    func testProseTextBidiLayoutParityVoiceOverAndUpgradeMigration() async throws {
        StructuredText.clearProseLayoutCache()
        let traits = ProseTraits(dynamicTypeSize: .large, colorScheme: .light, layoutDirection: .leftToRight, displayScale: 3)
        let style = ReaderMarkdownStyle.proseMetrics

        // 1. Width guard rejects non-finite / negative / oversized widths without trapping.
        XCTAssertNil(ProseLayoutEngine.normalizedWidth(.infinity, displayScale: 3))
        XCTAssertNil(ProseLayoutEngine.normalizedWidth(-.infinity, displayScale: 3))
        XCTAssertNil(ProseLayoutEngine.normalizedWidth(.nan, displayScale: 3))
        XCTAssertNil(ProseLayoutEngine.normalizedWidth(0, displayScale: 3))
        XCTAssertNil(ProseLayoutEngine.normalizedWidth(1_000_000, displayScale: 3))

        // 2. Pure RTL (`אבג`), mixed bidi (`abc אבג def`), Indic (`किं`), decomposed (`e\u{0301}`),
        //    and ZWJ emoji (`👨‍👩‍👧‍👦`) keep logical order, exact copy, and full-width RTL highlights.
        let rtlDoc = try DocumentPolicy.prepareMarkdown("אבג").document
        let rtlLayout = ProseLayoutEngine.layout(rtlDoc, width: 320, style: style, traits: traits)
        let rtlCollection = ProseLayoutCollection(proseLayout: rtlLayout)
        let rtlModel = TextSelectionModel(layoutCollection: rtlCollection)
        let rtlAll = TextRange(start: rtlModel.startPosition, end: rtlModel.endPosition)
        XCTAssertEqual(rtlModel.text(in: rtlAll), "אבג", "Pure RTL full-range selection must copy exact Hebrew text")
        if let p1 = rtlModel.position(from: rtlModel.startPosition, offset: 1),
           let p2 = rtlModel.position(from: rtlModel.startPosition, offset: 2) {
            XCTAssertEqual(rtlModel.text(in: TextRange(start: p1, end: p2)), "ב", "Partial RTL selection must copy middle character")
        } else {
            XCTFail("Expected valid RTL interior positions")
        }

        var mixedDoc = try DocumentPolicy.prepareMarkdown("abc אבג def").document
        if let rtlRange = mixedDoc.range(of: "אבג") {
            mixedDoc[rtlRange].backgroundColor = .yellow
            mixedDoc[rtlRange][TextualNavigationTarget.self] = UUID()
        }
        let mixedLayout = ProseLayoutEngine.layout(mixedDoc, width: 320, style: style, traits: traits)
        let rtlHighlight = try XCTUnwrap(mixedLayout.blocks.first?.highlightRects.first)
        XCTAssertGreaterThan(rtlHighlight.rect.width, 12, "Find highlight for RTL word inside LTR text must span the full RTL run, not 1pt")

        let indicDoc = try DocumentPolicy.prepareMarkdown("किं fi 👨‍👩‍👧‍👦").document
        let indicLayout = ProseLayoutEngine.layout(indicDoc, width: 320, style: style, traits: traits)
        let indicCollection = ProseLayoutCollection(proseLayout: indicLayout)
        let indicSlices = indicCollection.layouts[0].lines.flatMap(\.runs).flatMap(\.slices)
        var expectedLower = 0
        for slice in indicSlices {
            XCTAssertEqual(slice.characterRange.lowerBound, expectedLower, "Slices must partition logical UTF-16 offsets without overlap or gaps")
            XCTAssertGreaterThan(slice.characterRange.upperBound, slice.characterRange.lowerBound)
            expectedLower = slice.characterRange.upperBound
        }
        XCTAssertEqual(expectedLower, indicCollection.layouts[0].attributedString.length)

        // Cross-run grapheme cluster: bold `e` + plain combining acute stays ONE atomic slice (0..<2).
        let splitAccent = try DocumentPolicy.prepareMarkdown("**e**\u{0301}").document
        let splitAccentLayout = ProseLayoutEngine.layout(splitAccent, width: 320, style: style, traits: traits)
        let splitAccentSlices = ProseLayoutCollection(proseLayout: splitAccentLayout).layouts[0].lines.flatMap(\.runs).flatMap(\.slices)
        XCTAssertEqual(splitAccentSlices.count, 1, "A composed grapheme spanning two styled CTRuns must not split into two slices")
        XCTAssertEqual(splitAccentSlices.first?.characterRange, 0..<2)

        // 3. Cache key distinguishes canonically equal composed `é` vs decomposed `e\u{0301}`.
        let composed = try DocumentPolicy.prepareMarkdown("\u{00E9}").document
        let decomposed = try DocumentPolicy.prepareMarkdown("e\u{0301}").document
        let composedLayout = ProseLayoutCache.shared.layout(for: composed, width: 320, style: style, traits: traits)
        let decomposedLayout = ProseLayoutCache.shared.layout(for: decomposed, width: 320, style: style, traits: traits)
        XCTAssertFalse(composedLayout === decomposedLayout)
        XCTAssertEqual(composedLayout.blocks[0].attributedString.length, 1)
        XCTAssertEqual(decomposedLayout.blocks[0].attributedString.length, 2)

        // 4. Layout geometry parity against SwiftUI ReaderMarkdownStyle (H1, H2, wrapped para, lists, blockquote).
        let parityMarkdown = """
        # Heading One

        Opening paragraph introducing the section with enough words to wrap cleanly across at least two lines on a phone column width.

        ## Heading Two

        - Bullet item one
        - Bullet item two

        1. Ordered item one
        2. Ordered item two

        > Quoted paragraph inside a quotation block.

        Closing paragraph after the quotation.
        """
        let preparedParity = try DocumentPolicy.prepareMarkdown(parityMarkdown).document
        let nativeWindow = try TestWindow.show(ScrollView {
            StructuredText(preparedParity)
                .textual.structuredTextStyle(.reader)
                .textual.textSelection(.enabled)
                .frame(width: 350, alignment: .leading)
        }
        .environment(\.dynamicTypeSize, .large))
        defer { nativeWindow.close() }
        try await waitUntil(4, {
            nativeWindow.subtree.contains { $0 is ProsePieceView } &&
            nativeWindow.views(UITextInteractionView.self).contains { $0.model.hasText }
        }, "Native ProseText parity window must mount")
        let nativeView = try XCTUnwrap(nativeWindow.views(ProsePieceView.self).first)
        let nativeBlocks = try XCTUnwrap(nativeView.layout?.blocks)

        let swiftUIWindow = try TestWindow.show(ScrollView {
            StructuredText(preparedParity)
                .environment(\.proseStyle, nil)
                .textual.structuredTextStyle(.reader)
                .textual.textSelection(.enabled)
                .frame(width: 350, alignment: .leading)
        }
        .environment(\.dynamicTypeSize, .large))
        defer { swiftUIWindow.close() }
        try await waitUntil(4, {
            swiftUIWindow.views(UITextInteractionView.self).contains { $0.model.hasText }
        }, "SwiftUI ReaderMarkdownStyle fallback window must mount")
        XCTAssertFalse(swiftUIWindow.subtree.contains { $0 is ProsePieceView })
        let swiftUIOverlay = try XCTUnwrap(swiftUIWindow.views(UITextInteractionView.self).first { $0.model.hasText })
        let swiftUIRects: [(text: String, minY: CGFloat, maxY: CGFloat)] = (0..<nativeBlocks.count).compactMap { idx in
            let text = nativeBlocks[idx].attributedString.string
            // Find matching block origin in SwiftUI overlay via character offset.
            let full = swiftUIOverlay.model.attributedText(in: TextRange(start: swiftUIOverlay.model.startPosition, end: swiftUIOverlay.model.endPosition)).string as NSString
            let range = full.range(of: text)
            guard range.location != NSNotFound,
                  let startPos = swiftUIOverlay.model.position(from: swiftUIOverlay.model.startPosition, offset: range.location),
                  let endPos = swiftUIOverlay.model.position(from: swiftUIOverlay.model.startPosition, offset: NSMaxRange(range)) else { return nil }
            let rects = swiftUIOverlay.model.selectionRects(for: TextRange(start: startPos, end: endPos)).map(\.rect)
            let union = rects.reduce(CGRect.null, CGRectUnion)
            return union.isNull ? nil : (text, union.minY, union.maxY)
        }
        XCTAssertEqual(swiftUIRects.count, nativeBlocks.count, "All parity blocks must resolve in SwiftUI fallback")
        // Verify inter-block gaps (H1->para, para->H2, H2->list, list->ordered, ordered->quote, quote->closing)
        // match SwiftUI ReaderMarkdownStyle within 3pt (catching bodySize heading spacing and list top spacing!).
        for i in 1..<nativeBlocks.count {
            let nativeGap = nativeBlocks[i].frame.minY - nativeBlocks[i - 1].frame.maxY
            let swiftUIGap = swiftUIRects[i].minY - swiftUIRects[i - 1].maxY
            XCTAssertEqual(nativeGap, swiftUIGap, accuracy: 3.5, "Gap before block \(i) (\(nativeBlocks[i].attributedString.string.prefix(20))) must match SwiftUI")
        }
        swiftUIWindow.close()
        nativeWindow.close()

        // 5. VoiceOver merged styled link, link-only activation, and live openURL.
        let linkOnlyDoc = try DocumentPolicy.prepareMarkdown(
            "[**Bold** Link](https://example.com/boldlink)\n\nInline [**Merged** *Link*](https://example.com/merged) text."
        ).document
        let linkLayout = ProseLayoutEngine.layout(linkOnlyDoc, width: 320, style: style, traits: traits)
        let pieceView = ProsePieceView(frame: CGRect(x: 0, y: 0, width: 320, height: linkLayout.size.height))
        var openedURLs: [URL] = []
        pieceView.show(linkLayout, traits: traits, openURL: OpenURLAction { url in openedURLs.append(url); return .handled })
        // VoiceOver: merged bold+plain link produces ONE custom action, link-only + inline link elements are in-tree and activate live openURL.
        let linkAX = try XCTUnwrap(pieceView.accessibilityElements as? [UIAccessibilityElement])
        XCTAssertEqual(linkAX.count, 3)
        XCTAssertTrue(linkAX[0].accessibilityTraits.contains(.link))
        XCTAssertEqual(linkAX[1].accessibilityCustomActions?.count, 1, "Contiguous styled runs of one URL must merge into one action")
        XCTAssertEqual(linkAX[1].accessibilityCustomActions?.first?.name, "Open Merged Link")
        XCTAssertEqual(linkAX[2].accessibilityLabel, "Merged Link")
        XCTAssertTrue(linkAX[2].accessibilityTraits.contains(.link))
        // Replace openURL and verify cached accessibility elements route to the NEW closure.
        var secondOpened: [URL] = []
        pieceView.show(linkLayout, traits: traits, openURL: OpenURLAction { url in secondOpened.append(url); return .handled })
        XCTAssertTrue(linkAX[0].accessibilityActivate())
        XCTAssertTrue(linkAX[2].accessibilityActivate())
        XCTAssertTrue(openedURLs.isEmpty)
        XCTAssertEqual(secondOpened.map(\.absoluteString), ["https://example.com/boldlink", "https://example.com/merged"])

        // 5b. Links rotor with two links on one line must advance cleanly across a layout/cache refresh.
        let sameLineLinksDoc = try DocumentPolicy.prepareMarkdown(
            "Visit [First](https://example.com/1) and [Second](https://example.com/2) today."
        ).document
        let sameLineLayout1 = ProseLayoutEngine.layout(sameLineLinksDoc, width: 320, style: style, traits: traits)
        let sameLineView = ProsePieceView(frame: CGRect(x: 0, y: 0, width: 320, height: sameLineLayout1.size.height))
        sameLineView.show(sameLineLayout1, traits: traits)
        let axBeforeRefresh = try XCTUnwrap(sameLineView.accessibilityElements as? [UIAccessibilityElement])
        let staleFirst = try XCTUnwrap(axBeforeRefresh.first { $0.accessibilityLabel == "First" })
        let staleSecond = try XCTUnwrap(axBeforeRefresh.first { $0.accessibilityLabel == "Second" })
        XCTAssertEqual(staleFirst.accessibilityFrameInContainerSpace.midY, staleSecond.accessibilityFrameInContainerSpace.midY, accuracy: 2,
                       "Both links must lie on the same line to exercise same-Y rotor resolution")
        // Trigger a layout refresh that rebuilds cached accessibilityElements with new object identities.
        let sameLineLayout2 = ProseLayoutEngine.layout(sameLineLinksDoc, width: 360, style: style, traits: traits)
        sameLineView.frame = CGRect(x: 0, y: 0, width: 360, height: sameLineLayout2.size.height)
        sameLineView.show(sameLineLayout2, traits: traits)
        let refreshedRotor = try XCTUnwrap(sameLineView.accessibilityCustomRotors?.first { $0.systemRotorType == .link })
        let refreshedAX = try XCTUnwrap(sameLineView.accessibilityElements as? [UIAccessibilityElement])
        let rotorToSecond = try XCTUnwrap(refreshedRotor.link(.next, from: staleFirst))
        XCTAssertEqual((rotorToSecond.targetElement as? UIAccessibilityElement)?.accessibilityLabel, "Second",
                       "Links rotor .next from stale pre-refresh First must advance to Second without repeating First")
        XCTAssertTrue(refreshedAX.contains { $0 === (rotorToSecond.targetElement as AnyObject) })

        XCTAssertNil(refreshedRotor.link(.next, from: staleSecond),
                     "Links rotor .next from stale pre-refresh Second must not move backwards to First or repeat Second")

        let rotorBackToFirst = try XCTUnwrap(refreshedRotor.link(.previous, from: staleSecond))
        XCTAssertEqual((rotorBackToFirst.targetElement as? UIAccessibilityElement)?.accessibilityLabel, "First",
                       "Links rotor .previous from stale pre-refresh Second must resolve to First")

        // 5c. Two ordered lists restarting at "1." in one piece must keep distinct marker keys across a refresh.
        let twoListsDoc = try DocumentPolicy.prepareMarkdown(
            "1. First list item with [Early](https://example.com/early)\n\nInterlude paragraph.\n\n1. Second list item with [Late](https://example.com/late)"
        ).document
        let twoListsLayout1 = ProseLayoutEngine.layout(twoListsDoc, width: 320, style: style, traits: traits)
        let twoListsView = ProsePieceView(frame: CGRect(x: 0, y: 0, width: 320, height: twoListsLayout1.size.height))
        twoListsView.show(twoListsLayout1, traits: traits)
        let twoListsAXBefore = try XCTUnwrap(twoListsView.accessibilityElements as? [UIAccessibilityElement])
        let firstMarkers = twoListsAXBefore.filter { $0.accessibilityLabel == "1." }
        XCTAssertEqual(firstMarkers.count, 2, "Expected two distinct '1.' ordered list markers in the piece")
        let staleSecondListMarker = firstMarkers[1]

        let twoListsLayout2 = ProseLayoutEngine.layout(twoListsDoc, width: 360, style: style, traits: traits)
        twoListsView.frame = CGRect(x: 0, y: 0, width: 360, height: twoListsLayout2.size.height)
        twoListsView.show(twoListsLayout2, traits: traits)
        let twoListsRotor = try XCTUnwrap(twoListsView.accessibilityCustomRotors?.first { $0.systemRotorType == .link })
        let rotorToLate = try XCTUnwrap(twoListsRotor.link(.next, from: staleSecondListMarker))
        XCTAssertEqual((rotorToLate.targetElement as? UIAccessibilityElement)?.accessibilityLabel, "Late",
                       "Links rotor .next from stale second list's '1.' marker must advance to Late, not jump backwards to Early")

        // 6. Upgrading undivided UTF-16 `"prose"` anchors (emoji-heavy and mixed with code) into divided parts.
        let emojiPara = String(repeating: "🚀🎉🧪 Emoji heavy prose paragraph testing UTF-16 vs grapheme offsets. ", count: 14)
        let emojiDoc = (0..<350).map { "Section \($0): \(emojiPara)\n\n" }.joined()
        let emojiIndex = try DocumentTextIndex(text: emojiDoc, markdown: true)
        XCTAssertTrue(emojiIndex.isDivided)
        let targetPart = emojiIndex.parts[emojiIndex.parts.count / 2]
        let utf16BeforeTarget = emojiIndex.parts[..<targetPart.id].reduce(0) { $0 + proseUnits($1) }
        let migratedProse = try XCTUnwrap(
            LongDocumentPlace.saved(
                .init(kind: "prose", ordinal: 0, character: utf16BeforeTarget + 20, fraction: 0, viewportY: 0),
                in: emojiIndex.parts
            )
        )
        XCTAssertEqual(migratedProse.piece, targetPart.id, "Emoji-heavy undivided prose snapshot must migrate using UTF-16 offsets")

        let overflowDoc = (0..<120).map { i in
            "## Block \(i)\n\n" + String(repeating: "Prose filler text between listings. ", count: 60) + "\n\n```swift\n" + String(repeating: "let n_\(i) = \(i)\n", count: 25) + "```\n\n"
        }.joined()
        let overflowIndex = try DocumentTextIndex(text: overflowDoc, markdown: true)
        XCTAssertTrue(overflowIndex.isDivided)
        // Mixed prose+code `"prose"` migration excludes code block UTF-16 length (matching outer selection model).
        let mixedTargetPart = overflowIndex.parts[overflowIndex.parts.count / 2]
        let proseOnlyUTF16Before = overflowIndex.parts[..<mixedTargetPart.id].reduce(0) { $0 + proseUnits($1) }
        let migratedMixedProse = try XCTUnwrap(
            LongDocumentPlace.saved(.init(kind: "prose", ordinal: 0, character: proseOnlyUTF16Before + 10, fraction: 0, viewportY: 0), in: overflowIndex.parts)
        )
        XCTAssertEqual(migratedMixedProse.piece, mixedTargetPart.id, "Mixed Markdown prose migration must skip code-block UTF-16 units")

        // Mixed piece with a LEADING 55-line short-line code listing followed by ~3,100 UTF-16 units
        // of prose: height-weighted migration must land the real rendered viewport near the measured
        // prose position rather than inside the top of the short-line listing.
        let shortLineListing = String(repeating: "x = 1\n", count: 55)
        let leadingCodeDoc = (0..<200).map { i in
            let proseBlocks = (0..<5).map { p in
                "Target prose S\(i)P\(p): " + String(repeating: "ordinary wrapped paragraph words for mixed layout ", count: 12)
            }.joined(separator: "\n\n")
            return "```swift\n\(shortLineListing)```\n\n\(proseBlocks)\n\n"
        }.joined()
        let leadingCodeIndex = try DocumentTextIndex(text: leadingCodeDoc, markdown: true)
        XCTAssertTrue(leadingCodeIndex.isDivided)
        let leadingCodePart = try XCTUnwrap(leadingCodeIndex.parts.first { part in
            guard part.id > leadingCodeIndex.parts.count / 4,
                  case .text(let attr) = part.content else { return false }
            let firstIsCode = attr.runs.first?.presentationIntent?.components.contains {
                if case .codeBlock = $0.kind { return true }
                return false
            } ?? false
            return firstIsCode && proseUnits(part) >= 2_400
        })
        let proseBeforeLeadingPart = leadingCodeIndex.parts[..<leadingCodePart.id].reduce(0) { $0 + proseUnits($1) }
        // One unit into the first paragraph after the listing: the offset at the boundary itself is
        // the end of the previous part's text, where the undivided reader resolves it.
        let leadingSnapshot = OverflowGeometryCache.Snapshot(
            kind: "prose", ordinal: 0, character: proseBeforeLeadingPart + 1, fraction: 0, viewportY: 0
        )
        let migratedAfterLeadingCode = try XCTUnwrap(LongDocumentPlace.saved(leadingSnapshot, in: leadingCodeIndex.parts))
        XCTAssertEqual(migratedAfterLeadingCode.piece, leadingCodePart.id)
        XCTAssertGreaterThan(migratedAfterLeadingCode.fraction, 0.25,
                             "Height-weighted migration past a 55-line short-line code listing must not collapse to a tiny UTF-16 fraction")

        // Verify the real hosted LongDocumentView lands near the actual measured rendered prose.
        let expectedMarker: String
        if case .text(let attr) = leadingCodePart.content,
           let firstProseRun = attr.runs.first(where: { !isListingOrTable($0) }) {
            expectedMarker = String(String(attr[firstProseRun.range].characters).prefix(18))
        } else {
            XCTFail("Expected prose run after leading code block"); return
        }
        let mixedHostState = LongDocumentFixtureState()
        mixedHostState.position.overflowGeometry.snapshot = leadingSnapshot
        let (mixedWindow, mixedScroll, _) = try await open(leadingCodeDoc, mixedHostState)
        try await settle(mixedScroll)
        let mixedKeeper = try XCTUnwrap(keeper(mixedWindow))
        let targetTextView = try XCTUnwrap(mixedWindow.views(UITextInteractionView.self).first { view in
            // Outer prose UITextInteractionView (not inside a code-block Overflow horizontal scroll view)
            var ancestor = view.superview
            while let a = ancestor, a !== mixedScroll {
                if a is UIScrollView { return false }
                ancestor = a.superview
            }
            let text = view.model.text(in: TextRange(start: view.model.startPosition, end: view.model.endPosition))
            return text.contains(expectedMarker)
        }, "Restored piece's prose text view must mount")
        let firstProseCaret = targetTextView.model.caretRect(for: targetTextView.model.startPosition)
        let measuredProseTopY = targetTextView.convert(firstProseCaret, to: mixedScroll).minY
        let pieceTopY = try XCTUnwrap(mixedKeeper.layout.y(of: .init(piece: leadingCodePart.id, fraction: 0)))
        let landedY = mixedScroll.contentOffset.y + mixedScroll.adjustedContentInset.top
        XCTAssertGreaterThan(measuredProseTopY - pieceTopY, 600,
                             "The 55-line short-line code listing must push rendered prose >600 pt below the top of the piece")
        XCTAssertGreaterThan(landedY, pieceTopY + 500,
                             "Restored viewport must land past the leading 55-line listing (landed=\(landedY), pieceTop=\(pieceTopY), proseTop=\(measuredProseTopY))")
        XCTAssertLessThan(abs(landedY - measuredProseTopY), 350,
                          "Restored viewport must land near the measured rendered prose position (landed=\(landedY), proseTop=\(measuredProseTopY))")

        // 7. Strikethrough rendering: CTLineDraw ignores NSStrikethroughStyle, so ProsePieceView.draw
        // must paint visible strikethrough ink across single-line, wrapped, and link-colored runs.
        let plainGapDoc = try DocumentPolicy.prepareMarkdown("a\u{00A0}\u{00A0}\u{00A0}\u{00A0}\u{00A0}b").document
        let strikeGapDoc = try DocumentPolicy.prepareMarkdown(
            "~~a\u{00A0}\u{00A0}\u{00A0}\u{00A0}\u{00A0}b~~ and ~~wrapped deleted words that span onto a second line with a [deleted link](https://example.com/del)~~"
        ).document
        let plainGapLayout = ProseLayoutEngine.layout(plainGapDoc, width: 220, style: style, traits: traits)
        let strikeGapLayout = ProseLayoutEngine.layout(strikeGapDoc, width: 220, style: style, traits: traits)
        XCTAssertTrue(plainGapLayout.blocks[0].strikeSegments.isEmpty)
        XCTAssertGreaterThanOrEqual(strikeGapLayout.blocks[0].strikeSegments.count, 3,
                                    "Expected strike segments for single-line gap, wrapped lines, and link run")

        func inkPixelCount(layout: ProseLayout, sampleRect: CGRect) -> Int {
            let width = max(1, Int(ceil(layout.size.width)))
            let height = max(1, Int(ceil(layout.size.height)))
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let space = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return 0 }
            // Flip to UIKit top-left coordinates so ProsePieceView.draw paints identically to draw(_:).
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            let rect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
            ProsePieceView.draw(layout: layout, traits: traits, in: ctx, dirtyRect: rect, yOffset: 0)
            let x0 = max(0, min(width - 1, Int(floor(sampleRect.minX))))
            let x1 = max(x0, min(width, Int(ceil(sampleRect.maxX))))
            let y0 = max(0, min(height - 1, Int(floor(sampleRect.minY))))
            let y1 = max(y0, min(height, Int(ceil(sampleRect.maxY))))
            var count = 0
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let alpha = pixels[(y * width + x) * 4 + 3]
                    if alpha > 0 { count += 1 }
                }
            }
            return count
        }

        // Sample strictly inside the whitespace gap between "a" and "b" (where glyphs have 0 ink).
        let firstStrike = try XCTUnwrap(strikeGapLayout.blocks[0].strikeSegments.first)
        let midGapSample = CGRect(
            x: firstStrike.rect.minX + firstStrike.rect.width * 0.35,
            y: firstStrike.rect.minY - 2,
            width: max(4, firstStrike.rect.width * 0.3),
            height: firstStrike.rect.height + 4
        )
        XCTAssertEqual(inkPixelCount(layout: plainGapLayout, sampleRect: midGapSample), 0,
                       "Plain spaces between 'a' and 'b' should have no ink")
        XCTAssertGreaterThan(inkPixelCount(layout: strikeGapLayout, sampleRect: midGapSample), 0,
                             "Strikethrough must paint visible pixels across the struck run")
        StructuredText.clearProseLayoutCache()
    }

    /// An undivided `"prose"` place is a UTF-16 offset into the outer selection model, so the
    /// migration into divided pieces must count what that model holds: no code blocks, tables or
    /// thematic breaks, and one attachment character for a `math` listing.
    func testUndividedProseMigrationCountsTheSelectionModelsUnits() async throws {
        let markdown = """
        # Units

        First paragraph with an emoji 🚀 and **bold** text.

        ---

        ```math
        x^2 + y^2 = z^2
        ```

        Middle paragraph.

        ```swift
        let ignored = "outside the outer selection model"
        ```

        | A | B |
        | - | - |
        | one | two |

        * * *

        - Item one
        - Item two

        Last paragraph.
        """
        let state = LongDocumentFixtureState()
        let (window, _) = try await openUndivided(markdown, state)
        try await waitUntil(8, { window.views(UITextInteractionView.self).contains { $0.model.hasText && !self.isInsideHorizontalScroll($0, window) } },
                            "The outer prose selection model must mount")
        let outer = try XCTUnwrap(window.views(UITextInteractionView.self).first { $0.model.hasText && !isInsideHorizontalScroll($0, window) })
        let modelLength = outer.model.offset(from: outer.model.startPosition, to: outer.model.endPosition)
        guard case .text(let prepared) = try XCTUnwrap(state.navigation.index?.parts.first).content else {
            return XCTFail("Expected one text part")
        }
        XCTAssertEqual(LongDocumentPlace.selectableLength(prepared), modelLength,
                       "Migration must count the same UTF-16 units the undivided reader saved")
    }

    /// A place at the very end of a part's text, such as a caret after the last word before a
    /// listing that now has a part of its own, stays in that part instead of skipping the listing.
    func testUndividedProsePlaceAtAPartsEndStaysBeforeAListing() throws {
        let listing = "```swift\n" + (0..<80).map { "let line\($0) = \($0)" }.joined(separator: "\n") + "\n```"
        let prose = (0..<90).map { i in
            "Paragraph \(i): " + String(repeating: "steady prose words before and after the listing ", count: 60)
        }.joined(separator: "\n\n")
        let index = try DocumentTextIndex(text: "\(prose)\n\n\(listing)\n\n\(prose)", markdown: true)
        XCTAssertTrue(index.isDivided)
        var before = 0, boundary: (part: Int, end: Int)?
        for (previous, part) in zip(index.parts, index.parts.dropFirst()) {
            guard case .text(let previousText) = previous.content, case .text(let text) = part.content else { break }
            before += LongDocumentPlace.selectableLength(previousText)
            if LongDocumentPlace.selectableLength(text) == 0 { boundary = (previous.id, before); break }
        }
        let place = try XCTUnwrap(boundary, "The listing must have a part of its own")
        let restored = try XCTUnwrap(LongDocumentPlace.saved(
            .init(kind: "prose", ordinal: 0, character: place.end, fraction: 0, viewportY: 0), in: index.parts))
        XCTAssertEqual(restored.piece, place.part)
        XCTAssertEqual(restored.fraction, 1)
    }

    private func isInsideHorizontalScroll(_ view: UIView, _ window: UIWindow) -> Bool {
        var ancestor = view.superview, scrolls = 0
        while let current = ancestor, current !== window {
            if current is UIScrollView { scrolls += 1 }
            ancestor = current.superview
        }
        return scrolls > 1
    }

    private func openUndivided(_ text: String, _ state: LongDocumentFixtureState) async throws -> (window: TestWindow, scroll: UIScrollView) {
        await state.navigation.prepare(text: text, markdown: true)
        XCTAssertEqual(state.navigation.index?.isDivided, false)
        let window = try TestWindow.show(LongDocumentFixture(text: text, state: state))
        addTeardownBlock { @MainActor in window.close() }
        try await waitUntil(10, { window.subtree.contains { $0 is UIScrollView } }, "The undivided document scroll view must mount")
        return (window, try XCTUnwrap(window.views(UIScrollView.self).first))
    }

    private static func codeListingsSource(blocks targetBlocks: Int, language: String?, withProse: Bool, lineRange: ClosedRange<Int> = 60...140) -> String {
        var generator = Seeded(state: 0xC0DE_1234)
        let linesPool = [
            "let count = items.count",
            "guard let value = cache[key] else { return nil }",
            "for index in 0..<limit {",
            "    total += step(index, scale: 2)",
            "    // keep the frame inside budget",
            "    if total > threshold { break }",
            "}",
            "let message = \"piece \\(index) ready\"",
            "return Result(width: width, height: total)",
            "private func step(_ n: Int, scale: Int) -> Int {",
            "    let base = (n &* 31) ^ scale",
            "    return base & 0xFF",
            "}",
        ]
        let fence = language.map { "```\($0)" } ?? "```"
        var out = "# Code Listings\n\n"
        var blocks = 1
        var section = 0
        while blocks < targetBlocks {
            section += 1
            if withProse {
                out += "## Listing \(section)\n\n"
                out += "Short note introducing listing \(section) before the fenced block.\n\n"
                blocks += 2
            }
            let lineCount = Int.random(in: lineRange, using: &generator)
            out += "\(fence)\n"
            for i in 0..<lineCount {
                let line = linesPool[(i + section) % linesPool.count]
                out += i == 0 ? "\(line) // s\(section)\n" : "\(line)\n"
            }
            out += "```\n\n"
            blocks += 1
        }
        return out
    }

    func testAListMarkerStaysOnTheFirstLineOfAnItemWithSeveralBlocks() async throws {
        /// How far below the top of the list its first marker's ink begins.
        func markerTop(_ markdown: String) async throws -> CGFloat {
            let window = try TestWindow.show(
                StructuredText(try DocumentPolicy.prepareMarkdown(markdown).document).textual.structuredTextStyle(.reader)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(.white).environment(\.colorScheme, .light).ignoresSafeArea(), width: 320, height: 400)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(500))
            // The marker's column alone, a byte of grey for each pixel.
            let column = CGRect(x: 0, y: 0, width: 30, height: 400), scale = 3
            let image = UIGraphicsImageRenderer(bounds: column).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let width = 30 * scale, height = 400 * scale
            var grey = [UInt8](repeating: 255, count: width * height)
            let context = try XCTUnwrap(CGContext(data: &grey, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(try XCTUnwrap(image.cgImage), in: CGRect(x: 0, y: 0, width: width, height: height))
            return CGFloat(try XCTUnwrap(grey.firstIndex { $0 < 128 }, "No marker was drawn") / width) / CGFloat(scale)
        }
        for marker in ["1.", "- "] {
            let alone = try await markerTop("\(marker) A step")
            for (name, rest) in [
                ("a wrapped line", " that is long enough to go on to a second line in this column"),
                ("a code block", "\n\n   ```\n   make\n   ```"),
                ("a second paragraph", "\n\n   More about it"),
                ("a nested list", "\n   - Nested\n   - Nested again"),
            ] {
                let top = try await markerTop("\(marker) A step\(rest)")
                XCTAssertEqual(top, alone, accuracy: 1, "\(marker) with \(name)")
            }
        }
    }
}
#endif
