#if os(iOS)
import XCTest
import SwiftUI
import UIKit
import RemoteFilesCore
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

    private func textViews(_ root: UIView) -> [UITextInteractionView] {
        var out: [UITextInteractionView] = []
        func visit(_ view: UIView) {
            if let view = view as? UITextInteractionView { out.append(view) }
            view.subviews.forEach(visit)
        }
        visit(root); return out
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
        textViews(window).reduce(0) { $0 + $1.bounds.height } / scroll.bounds.height
    }

    /// How much of the four screens from the top of the screen down has views, in screens.
    private func screensWithViewsAhead(_ window: UIWindow, _ scroll: UIScrollView) -> CGFloat {
        let top = scroll.contentOffset.y + scroll.adjustedContentInset.top, end = top + scroll.bounds.height * 4
        return textViews(window).reduce(0) { sum, view in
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

    /// The widest band of the middle of the screen that none of `frames`, in the window's coordinates, covers.
    private func widestBareBand(_ window: UIWindow, _ frames: [CGRect]) -> CGFloat {
        var y: CGFloat = 200, widest: CGFloat = 0
        let bottom = window.bounds.height - 200
        for frame in frames.filter({ $0.height > 0 }).sorted(by: { $0.minY < $1.minY }) where frame.maxY > y {
            if frame.minY > y { widest = max(widest, min(frame.minY, bottom) - y) }
            y = frame.maxY
            if y >= bottom { break }
        }
        return y < bottom ? max(widest, bottom - y) : widest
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

    private func open(_ text: String, _ state: LongDocumentFixtureState) async throws -> (window: UIWindow, scroll: UIScrollView, shown: Duration) {
        await state.navigation.prepare(text: text, markdown: true)
        XCTAssertEqual(state.navigation.index?.isDivided, true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        addTeardownBlock { @MainActor in window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        let started = ContinuousClock.now
        window.rootViewController = UIHostingController(rootView: LongDocumentFixture(text: text, state: state))
        window.makeKeyAndVisible()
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
        let text = try XCTUnwrap(textViews(window).first {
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
            var covered: [ClosedRange<CGFloat>] = []
            for text in views(window) {
                let frame = text.convert(text.bounds, to: window)
                guard frame.maxY > 0, frame.minY < window.bounds.height, frame.height > 0 else { continue }
                now[ObjectIdentifier(text)] = frame
                covered.append(frame.minY...frame.maxY)
            }
            // The widest band of the middle of the screen with no text over it.
            var y: CGFloat = 200
            let bottom = window.bounds.height - 200
            for range in covered.sorted(by: { $0.lowerBound < $1.lowerBound }) where range.upperBound > y {
                if range.lowerBound > y { widestGap = max(widestGap, min(range.lowerBound, bottom) - y) }
                y = range.upperBound
                if y >= bottom { break }
            }
            if y < bottom { widestGap = max(widestGap, bottom - y) }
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
        XCTAssertTrue(textViews(window).contains { $0.convert($0.bounds, to: window).maxY > window.bounds.height / 2 })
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
        let sampler = Sampler(window: window) { [unowned self] in self.textViews($0) }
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

    func testAPlaceReadBeforeIsShownWhenTheDocumentOpens() async throws {
        // Through the reader's history on disk, as leaving a document and opening it again goes.
        let text = Self.source(bytes: 600_000)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("positions.json"), id = UUID()
        let first = LongDocumentFixtureState()
        await first.position.prepare(text: text, store: ReadingPositionStore(fileURL: file), connectionID: id, path: "/long.md")
        let (firstWindow, firstScroll, _) = try await open(text, first)
        try await settle(firstScroll)
        firstScroll.contentOffset.y = (firstScroll.contentSize.height * 2 / 3).rounded()
        try await settle(firstScroll, for: .milliseconds(1_500))
        let saved = try await place(first, firstScroll)
        XCTAssertGreaterThan(saved.piece, 100)
        await first.position.flush()
        firstWindow.isHidden = true; firstWindow.rootViewController = nil

        let state = LongDocumentFixtureState()
        await state.position.prepare(text: text, store: ReadingPositionStore(fileURL: file), connectionID: id, path: "/long.md")
        XCTAssertEqual(state.position.overflowGeometry.snapshot?.kind, LongDocumentPlace.kind, "The place was kept on disk")
        let (window, scroll, _) = try await open(text, state)
        try await settle(scroll, for: .milliseconds(1_500))
        let shown = try await place(state, scroll)
        XCTAssertEqual(shown.piece, saved.piece)
        XCTAssertEqual(shown.fraction, saved.fraction, accuracy: 0.03)
        XCTAssertTrue(textViews(window).contains {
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
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("positions.json"), id = UUID()
        let first = LongDocumentFixtureState()
        await first.position.prepare(text: text, store: ReadingPositionStore(fileURL: file), connectionID: id, path: "/long.md")
        let (firstWindow, firstScroll, _) = try await open(text, first)
        try await settle(firstScroll)
        firstScroll.contentOffset.y = (firstScroll.contentSize.height * 2 / 3).rounded()
        try await settle(firstScroll, for: .milliseconds(1_500))
        let saved = try await place(first, firstScroll)
        await first.position.flush()
        firstWindow.isHidden = true; firstWindow.rootViewController = nil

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
        func texts() -> [CGRect] { textViews(window).map { $0.convert($0.bounds, to: window) } }
        func lines() -> [CGRect] { marks(window) }
        XCTAssertEqual(lines().count, 0, "None with the document still and its text there")

        // With the document still, a move to where no text is built draws nothing: the text is a moment away.
        scroll.contentOffset.y += scroll.bounds.height * 30
        XCTAssertGreaterThan(widestBareBand(window, texts()), 300, "The move did not leave the text behind, and shows nothing")
        XCTAssertEqual(lines().count, 0)
        try await waitUntil(4, { self.widestBareBand(window, texts()) < 60 }, "The text was never built")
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
        func texts() -> [CGRect] { textViews(window).map { $0.convert($0.bounds, to: window) } }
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
        try await waitUntil(2, { self.widestBareBand(window, texts()) < 60 }, "A finger that stopped was given no text")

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
        try await waitUntil(2, { self.widestBareBand(window, texts()) < 60 }, "A finger dragging slowly was given no text")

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
        try await waitUntil(2, { self.widestBareBand(window, texts()) < 60 }, "A paused scrubber was given no text")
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
        weak var selected = try XCTUnwrap(textViews(window).first)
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
        let views = textViews(window)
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
        func allScrolls(_ root: UIView) -> [UIScrollView] {
            (root is UIScrollView ? [root as! UIScrollView] : []) + root.subviews.flatMap(allScrolls)
        }
        let codeScroll = try XCTUnwrap(allScrolls(window).first { $0 !== scroll && $0.contentSize.width > $0.bounds.width + 200 },
                                       "The chunked listing kept the full width of its widest offscreen line")
        XCTAssertGreaterThan(codeScroll.contentSize.width, 900)

        // 2. Selection & copy across chunk 0 -> all-blank chunk 1 -> chunk 2 preserves the exact
        //    newlines, reconciles the active selection itself as offscreen chunks mount, keeps
        //    offset math consistent with copied text, and reconstructs a single Swift code block.
        let codeOverlay = try XCTUnwrap(textViews(codeScroll).first)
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
        let trailingScroll = try XCTUnwrap(allScrolls(window).first { candidate in
            candidate !== scroll && textViews(candidate).first.map {
                let m = $0.model
                return m.attributedText(in: TextRange(start: m.startPosition, end: m.endPosition)).string.contains("trailing_blank_probe")
            } == true
        }, "Found the trailing-blank probe code listing")
        let trailingModel = try XCTUnwrap(textViews(trailingScroll).first?.model)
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

        // 5. Keeper and prehighlighter do not form a retain cycle when wired together.
        weak var weakKeeper: LongDocumentKeeper?
        weak var weakPrehighlighter: LongDocumentPrehighlighter?
        do {
            let keeper = LongDocumentKeeper()
            let prehighlighter = LongDocumentPrehighlighter()
            let parts = state.navigation.index?.parts ?? []
            let pieces = parts.map(LongDocumentStack.Piece.init)
            keeper.onLandingPredicted = { [weak prehighlighter] indices in
                prehighlighter?.prehighlight(indices: indices, in: parts, pieces: pieces)
            }
            weakKeeper = keeper
            weakPrehighlighter = prehighlighter
        }
        XCTAssertNil(weakKeeper, "LongDocumentKeeper must deallocate without a retain cycle")
        XCTAssertNil(weakPrehighlighter, "LongDocumentPrehighlighter must deallocate cleanly")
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
}
#endif
