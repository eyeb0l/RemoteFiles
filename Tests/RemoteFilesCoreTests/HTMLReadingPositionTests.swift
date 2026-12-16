#if os(iOS)
import XCTest
import SwiftUI
import UIKit
import WebKit
import RemoteFilesCore
@testable import RemoteFilesUI

@MainActor final class HTMLReadingPositionTests: XCTestCase {
    private var prose: String {
        "<p id='passage' style='margin:0;font-size:20px;line-height:1.5'>" +
        (0..<500).map { "Passage \($0): café 東京 🌍 e\u{301} remains readable after the viewport changes. " }.joined() + "</p>"
    }

    func testRefreshingHTMLAndSVGReusesTheProtectedWebView() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func web(_ root: UIView) -> WKWebView? {
            if let view = root as? WKWebView { return view }
            return root.subviews.lazy.compactMap { web($0) }.first
        }
        func refresh<Content: View>(_ content: (Int) -> Content, counting selector: String) async throws {
            let host = UIHostingController(rootView: content(1))
            window.rootViewController = host
            window.makeKeyAndVisible()
            func shows(_ count: Int) async throws -> Bool {
                guard let view = web(window), !view.isLoading else { return false }
                return try await number("document.querySelectorAll('\(selector)').length", in: view) == Double(count)
            }
            try await waitUntil(timeout: .seconds(60)) { try await shows(1) }
            let original = try XCTUnwrap(web(window))
            host.rootView = content(2)
            try await waitUntil { try await shows(2) }
            XCTAssertTrue(original === web(window))
            XCTAssertFalse(original.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        }
        let position = DocumentReadingPosition()
        try await refresh({ count in
            HTMLContentView(text: String(repeating: "<p>Updated</p>", count: count), filename: "page.html", readingPosition: position)
        }, counting: "p")
        try await refresh({ count in
            let shapes = String(repeating: "<rect width='10' height='10'/>", count: count)
            return SVGContentView(text: "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 10 10'>\(shapes)</svg>", filename: "image.svg")
        }, counting: "rect")
    }

    func testTextAnchorKeepsUnicodePassageAfterWidthAndFontChanges() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        try await load(prose, in: fixture.view)
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 1700), animated: false)
        try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - 1700) < 2 }
        let captured = try await HTMLReadingAnchor.capture(in: fixture.view)
        let anchor = try XCTUnwrap(captured)
        XCTAssertEqual(anchor.kind, "html-text")
        XCTAssertGreaterThan(anchor.character, 0)
        let before = try await characterY(anchor.character, in: fixture.view)
        XCTAssertEqual(before, anchor.viewportY, accuracy: 3)

        let originalHeight = fixture.view.scrollView.contentSize.height
        fixture.view.frame.size.width = 240
        _ = try await evaluate("document.getElementById('passage').style.fontSize='27px'", in: fixture.view)
        try await waitUntil {
            let width = try await self.number("window.innerWidth", in: fixture.view)
            return abs(width - 240) < 2 && fixture.view.scrollView.contentSize.height > originalHeight * 1.4
        }
        let restored = try await HTMLReadingAnchor.restore(anchor, in: fixture.view)
        XCTAssertTrue(restored)
        try await waitUntil {
            abs(try await self.characterY(anchor.character, in: fixture.view) - anchor.viewportY) < 3
        }
        XCTAssertGreaterThan(abs(fixture.view.scrollView.contentOffset.y - 1700), 100,
                             "The character must follow reflow instead of restoring the old pixels")
    }

    func testTextAnchorRestoresAfterPageZoomChangesCSSPixelScale() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        try await load(prose, in: fixture.view)
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 1700), animated: false)
        try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - 1700) < 2 }
        let captured = try await HTMLReadingAnchor.capture(in: fixture.view)
        let anchor = try XCTUnwrap(captured)
        XCTAssertEqual(anchor.kind, "html-text")
        fixture.view.pageZoom = 1.6
        try await waitUntil {
            try await self.number("window.visualViewport.width", in: fixture.view) < 300
        }
        let restored = try await HTMLReadingAnchor.restore(anchor, in: fixture.view)
        XCTAssertTrue(restored)
        try await waitUntil {
            abs(try await self.characterY(anchor.character, in: fixture.view) - anchor.viewportY) < 3
        }
    }

    /// Text size is the wrapper's root CSS zoom. Its DOM rectangles are zoomed, so an anchor
    /// captured at one size must still return its passage to the same viewport offset at another.
    func testTextAnchorRestoresAfterRootZoomTextSizeChanges() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        try await load(prose, in: fixture.view)
        for (from, to) in [(1.0, 1.83), (1.83, 1.0)] {
            let scroll = fixture.view.scrollView
            scroll.setContentOffset(CGPoint(x: 0, y: from == 1 ? 1700 : 3400), animated: false)
            try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - scroll.contentOffset.y) < 2 }
            let captured = try await HTMLReadingAnchor.capture(in: fixture.view)
            let anchor = try XCTUnwrap(captured)
            XCTAssertEqual(anchor.kind, "html-text")
            let height = scroll.contentSize.height
            StaticHTMLWebView.applyTextScale(to, in: fixture.view)
            try await waitUntil { to > from ? scroll.contentSize.height > height * 1.5 : scroll.contentSize.height < height / 1.5 }
            XCTAssertLessThanOrEqual(scroll.contentSize.width, fixture.view.bounds.width + 1, "Text size must reflow, not widen")
            let restored = try await HTMLReadingAnchor.restore(anchor, in: fixture.view)
            XCTAssertTrue(restored)
            try await waitUntil {
                abs(try await self.characterY(anchor.character, in: fixture.view) - anchor.viewportY) < 3
            }
        }
    }

    /// On an iPad the recommended content mode is desktop, where WebKit kept text at its unzoomed size
    /// under root `zoom`: text size moved only the margins. The configuration check fails on an iPhone too.
    func testTextSizeEnlargesRenderedTextInMobileContentMode() async throws {
        let rules = try await SVGResourceBlocker.rules()
        XCTAssertEqual(StaticHTMLWebView.configuration(rules: rules).defaultWebpagePreferences.preferredContentMode, .mobile)
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        try await load(prose, in: fixture.view)
        func linePitch() async throws -> Double {
            let css = try await number("""
            (() => { const node=document.getElementById('passage').firstChild; const range=document.createRange();
            range.setStart(node, 0); range.setEnd(node, node.length); const lines=range.getClientRects();
            return lines[2].top - lines[1].top; })()
            """, in: fixture.view)
            let visualWidth = try await number("visualViewport.width", in: fixture.view)
            return css * Double(fixture.view.bounds.width) / visualWidth
        }
        let before = try await linePitch()
        StaticHTMLWebView.applyTextScale(1.83, in: fixture.view)
        try await waitUntil { try await linePitch() > before * 1.5 }
        let after = try await linePitch()
        XCTAssertEqual(after / before, 1.83, accuracy: 0.05, "Text size must scale the rendered text")
    }

    func testVisualBlockAnchorKeepsItsProportionalPositionAfterResize() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        try await load("""
        <svg id='picture' xmlns='http://www.w3.org/2000/svg' style='display:block;width:100%;height:3000px' viewBox='0 0 100 3000'>
        <rect width='100' height='3000' fill='#8050b0'/></svg>
        """, in: fixture.view)
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 1100), animated: false)
        try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - 1100) < 2 }
        let captured = try await HTMLReadingAnchor.capture(in: fixture.view)
        let anchor = try XCTUnwrap(captured)
        XCTAssertEqual(anchor.kind, "html-block")
        XCTAssertGreaterThan(anchor.fraction, 0)
        XCTAssertLessThan(anchor.fraction, 1)

        _ = try await evaluate("document.getElementById('picture').style.height='4500px'", in: fixture.view)
        try await waitUntil { fixture.view.scrollView.contentSize.height > 4400 }
        let restored = try await HTMLReadingAnchor.restore(anchor, in: fixture.view)
        XCTAssertTrue(restored)
        try await waitUntil {
            let point = try await self.number("""
            (() => { const rect=document.getElementById('picture').getBoundingClientRect();
            return rect.top + rect.height * \(anchor.fraction); })()
            """, in: fixture.view)
            return abs(point - anchor.viewportY) < 3
        }
        XCTAssertGreaterThan(fixture.view.scrollView.contentOffset.y, 1500)
    }

    func testMissingTextAnchorDoesNotInventAnotherPassage() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        try await load(prose, in: fixture.view)
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 700), animated: false)
        try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - 700) < 2 }
        let invalid = SavedReadingPosition.Anchor(kind: "html-text", ordinal: 19_999, character: 20)
        let restored = try await HTMLReadingAnchor.restore(invalid, in: fixture.view)
        XCTAssertFalse(restored)
        XCTAssertEqual(fixture.view.scrollView.contentOffset.y, 700, accuracy: 2)
    }

    func testHiddenTextAnchorFallsBackWithoutMovingTheViewport() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        try await load(prose, in: fixture.view)
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 700), animated: false)
        try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - 700) < 2 }
        let captured = try await HTMLReadingAnchor.capture(in: fixture.view)
        let anchor = try XCTUnwrap(captured)
        XCTAssertEqual(anchor.kind, "html-text")
        _ = try await evaluate("document.getElementById('passage').style.visibility='hidden'", in: fixture.view)
        let restored = try await HTMLReadingAnchor.restore(anchor, in: fixture.view)
        XCTAssertFalse(restored)
        XCTAssertEqual(fixture.view.scrollView.contentOffset.y, 700, accuracy: 2)
    }

    func testDOMBeyondTraversalBudgetKeepsCoordinateFallback() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        // Hidden nodes still count toward the budget and preserve later node identities.
        // The visible passage lies beyond the entire bounded traversal.
        let source = String(repeating: "<span hidden></span>", count: 20_010) + prose
        try await load(source, in: fixture.view)
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 700), animated: false)
        try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - 700) < 2 }
        let captured = try await HTMLReadingAnchor.capture(in: fixture.view)
        XCTAssertNil(captured)
        XCTAssertEqual(fixture.view.scrollView.contentOffset.y, 700, accuracy: 2)
    }

    func testNativeGeometryDeadlineCompletesOnceAndSupersededWaitCannotFinish() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        let coordinator = WebReadingCoordinator(readingPosition: DocumentReadingPosition())
        coordinator.attach(fixture.view)
        defer { coordinator.detach() }
        var completions = 0
        coordinator.afterNativeGeometry(of: fixture.view, documentHeight: 1_000_000, deadline: .milliseconds(5)) {
            XCTFail("Replaced load must not complete")
        }
        coordinator.beginLoading("replacement")
        coordinator.afterNativeGeometry(of: fixture.view, documentHeight: 1_000_000, deadline: .milliseconds(10)) {
            completions += 1
        }
        try await waitUntil { completions > 0 }
        XCTAssertEqual(completions, 1)
    }

    func testResizeSubmitsPendingAnchorCaptureBeforeChangingTheViewport() async throws {
        let fixture = try await host()
        defer { fixture.close() }
        let position = DocumentReadingPosition()
        var widths: [CGFloat] = []
        let coordinator = WebReadingCoordinator(readingPosition: position, captureAnchor: { view in
            widths.append(view.bounds.width)
            return nil
        })
        coordinator.attach(fixture.view)
        defer { coordinator.detach() }
        coordinator.finishedLoading = true
        position.rendered.y = 600
        let original = fixture.view.bounds.width
        fixture.view.frame.size.width = 240
        XCTAssertEqual(widths, [original])
    }

    func testHTMLTerminationReloadsOncePreservingThePassage() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        let position = DocumentReadingPosition()
        position.rendered.y = 700
        var failures = 0, loads = 0
        let coordinator = StaticHTMLWebView.Coordinator(readingPosition: position, onFinish: { _ in loads += 1 },
            onFailure: { _ in failures += 1 }, openExternalLink: { _ in })
        coordinator.attach(fixture.view)
        defer { coordinator.detach() }
        fixture.view.navigationDelegate = coordinator
        fixture.view.scrollView.delegate = coordinator
        coordinator.beginLoading(prose)
        coordinator.navigation = fixture.view.loadHTMLString(StaticHTMLWebView.html(prose), baseURL: nil)
        try await waitUntil(timeout: .seconds(30)) { loads == 1 && position.htmlAnchor != nil }
        XCTAssertEqual(fixture.view.scrollView.contentOffset.y, 700, accuracy: 2)
        coordinator.webViewWebContentProcessDidTerminate(fixture.view)
        try await waitUntil { loads == 2 && abs(fixture.view.scrollView.contentOffset.y - 700) < 3 }
        XCTAssertEqual(failures, 0)
        coordinator.webViewWebContentProcessDidTerminate(fixture.view)
        XCTAssertEqual(failures, 1)
        coordinator.beginLoading("replacement")
        XCTAssertFalse(coordinator.recovered)
    }

    func testLegacyCoordinateHistoryRestoresThroughHTMLCoordinator() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        let position = DocumentReadingPosition()
        position.rendered = CGPoint(x: 0, y: 700)
        let coordinator = StaticHTMLWebView.Coordinator(readingPosition: position,
            onFinish: { XCTAssertFalse($0) }, onFailure: { XCTFail($0) },
            openExternalLink: { _ in XCTFail("Loading must not open external links") })
        coordinator.attach(fixture.view)
        fixture.view.navigationDelegate = coordinator
        fixture.view.scrollView.delegate = coordinator
        coordinator.beginLoading(prose)
        coordinator.navigation = fixture.view.loadHTMLString(StaticHTMLWebView.html(prose), baseURL: nil)
        try await waitUntil(timeout: .seconds(30)) { coordinator.finishedLoading }
        try await waitUntil { abs(fixture.view.scrollView.contentOffset.y - 700) < 3 }
        XCTAssertEqual(position.source, .zero)
        StaticHTMLWebView.dismantleUIView(fixture.view, coordinator: coordinator)
    }

    /// The reader runs the preview under the home indicator, so the page's end sits one
    /// bottom inset beyond the plain content-minus-bounds offset.
    func testBottomSafeAreaBecomesAnInsetThatRestorationCanReach() async throws {
        let fixture = try await host(bottomSafeArea: 50)
        addTeardownBlock { @MainActor in fixture.close() }
        let inset = fixture.view.safeAreaInsets.bottom
        XCTAssertGreaterThanOrEqual(inset, 50)
        XCTAssertEqual(fixture.view.scrollView.contentInset.bottom, inset)
        XCTAssertEqual(fixture.view.scrollView.verticalScrollIndicatorInsets.bottom, inset)
        let position = DocumentReadingPosition()
        position.rendered = CGPoint(x: 0, y: 1_000_000)
        let coordinator = coordinate(fixture.view, position: position)
        try await waitUntil(timeout: .seconds(30)) { coordinator.finishedLoading }
        let scroll = fixture.view.scrollView
        try await waitUntil {
            abs(scroll.contentOffset.y - (scroll.contentSize.height - scroll.bounds.height + inset)) < 1
        }
        StaticHTMLWebView.dismantleUIView(fixture.view, coordinator: coordinator)
    }

    func testCoordinatorRestoresPersistedPassageAtNewWidthAndAfterLiveResize() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("positions.json"), connectionID = UUID()
        let first = DocumentReadingPosition()
        await first.prepare(text: prose, store: ReadingPositionStore(fileURL: file), connectionID: connectionID, path: "/report.html")
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        let coordinator = coordinate(fixture.view, position: first)
        try await waitUntil(timeout: .seconds(30)) { coordinator.finishedLoading && first.htmlAnchor != nil }
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 1700), animated: false)
        try await waitUntil { abs(first.rendered.y - 1700) < 2 && first.htmlAnchor?.kind == "html-text" }
        await first.flush()
        let anchor = try XCTUnwrap(first.htmlAnchor)
        coordinator.detach()
        fixture.close()

        let next = DocumentReadingPosition()
        await next.prepare(text: prose, store: ReadingPositionStore(fileURL: file), connectionID: connectionID, path: "/report.html")
        XCTAssertEqual(next.htmlAnchor, anchor)
        let replacement = try await host(width: 240)
        addTeardownBlock { @MainActor in replacement.close() }
        let replacementCoordinator = coordinate(replacement.view, position: next)
        defer { replacementCoordinator.detach() }
        try await waitUntil {
            guard replacementCoordinator.finishedLoading else { return false }
            return abs(try await self.characterY(anchor.character, in: replacement.view) - anchor.viewportY) < 3
        }
        XCTAssertGreaterThan(abs(replacement.view.scrollView.contentOffset.y - 1700), 100)
        try await waitUntil { abs(next.rendered.y - replacement.view.scrollView.contentOffset.y) < 2 && next.htmlAnchor != nil }
        let liveAnchor = try XCTUnwrap(next.htmlAnchor)

        // Exercise the production bounds callback, rather than calling restore directly.
        replacement.view.frame.size.width = 320
        replacement.view.layoutIfNeeded()
        try await waitUntil {
            let width = try await self.number("window.innerWidth", in: replacement.view)
            let y = try await self.characterY(liveAnchor.character, in: replacement.view)
            return abs(width - 320) < 2 && abs(y - liveAnchor.viewportY) < 3
        }
    }

    func testNonTouchScrollInterruptsPendingRestoration() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        let position = DocumentReadingPosition()
        let coordinator = coordinate(fixture.view, position: position)
        defer { coordinator.detach() }
        try await waitUntil(timeout: .seconds(30)) { coordinator.finishedLoading && position.htmlAnchor != nil }
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 700), animated: false)
        try await waitUntil { abs(position.rendered.y - 700) < 2 }
        coordinator.restorePosition()
        XCTAssertFalse(fixture.view.scrollView.isDragging)
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 1300), animated: false)
        try await waitUntil { abs(position.rendered.y - 1300) < 2 }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(fixture.view.scrollView.contentOffset.y, 1300, accuracy: 2)
        XCTAssertEqual(position.rendered.y, 1300, accuracy: 2)
    }

    func testReadinessWaitsForWebKitFirstCommitSoAnImmediateScrollIsKept() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        let position = DocumentReadingPosition()
        var geometryAtReadiness: CGSize?
        let coordinator = coordinate(fixture.view, position: position) {
            XCTAssertFalse($0)
            geometryAtReadiness = fixture.view.scrollView.contentSize
        }
        defer { coordinator.detach() }
        try await waitUntil(timeout: .seconds(30)) { coordinator.finishedLoading }
        XCTAssertGreaterThan(try XCTUnwrap(geometryAtReadiness).height, fixture.view.bounds.height)
        // WebKit's first post-load layer-tree commit resets the native offset to the
        // top. It must already have been applied, rather than undo and record this scroll.
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 700), animated: false)
        try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - 700) < 2 }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(fixture.view.scrollView.contentOffset.y, 700, accuracy: 2)
        XCTAssertEqual(position.rendered.y, 700, accuracy: 2)
    }

    func testReflowLeavesScrollingToAppAnchorsInsteadOfWebKitScrollAnchoring() async throws {
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        try await load(prose, in: fixture.view)
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 1700), animated: false)
        try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - 1700) < 2 }
        var webKitScrolls: [CGFloat] = []
        let observation = fixture.view.scrollView.observe(\.contentOffset, options: [.old, .new]) { _, change in
            guard let old = change.oldValue, let new = change.newValue, abs(old.y - new.y) >= 0.5 else { return }
            MainActor.assumeIsolated { webKitScrolls.append(new.y) }
        }
        defer { observation.invalidate() }
        let originalHeight = fixture.view.scrollView.contentSize.height
        fixture.view.frame.size.width = 240
        _ = try await evaluate("document.getElementById('passage').style.fontSize='27px'", in: fixture.view)
        try await waitUntil {
            let width = try await self.number("window.innerWidth", in: fixture.view)
            return abs(width - 240) < 2 && fixture.view.scrollView.contentSize.height > originalHeight * 1.4
        }
        try await Task.sleep(for: .milliseconds(500))
        // A WebKit-requested anchoring scroll can land after, and undo, a native restoration.
        XCTAssertEqual(webKitScrolls, [], "Reflow must not request a native scroll")
    }

    func testFailedInspectionFlushesNewCoordinatesInsteadOfStaleAnchor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("positions.json"), connectionID = UUID()
        let position = DocumentReadingPosition()
        await position.prepare(text: prose, store: ReadingPositionStore(fileURL: file), connectionID: connectionID, path: "/report.html")
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        try await load(prose, in: fixture.view)
        let coordinator = StaticHTMLWebView.Coordinator(readingPosition: position,
            onFinish: { _ in }, onFailure: { XCTFail($0) }, openExternalLink: { _ in })
        coordinator.attach(fixture.view)
        coordinator.finishedLoading = true
        fixture.view.scrollView.delegate = coordinator
        defer { coordinator.detach() }
        await position.flush()
        XCTAssertNotNil(position.htmlAnchor)
        // Fail the actual app-world DOM inspection without enabling document scripts
        // or replacing the native scrolling/persistence path with a test double.
        _ = try await evaluate("document.createTreeWalker = () => { throw new Error('fixture inspection unavailable'); }; true", in: fixture.view)
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 1200), animated: false)
        await position.flush()
        let saved = await ReadingPositionStore(fileURL: file).restore(connectionID: connectionID,
            path: "/report.html", revision: SavedReadingPosition.revision(for: prose))
        XCTAssertEqual(try XCTUnwrap(saved).rendered.y, 1200, accuracy: 2)
        XCTAssertNil(saved?.renderedAnchor, "An old semantic anchor must not override newer coordinates")
    }

    func testDetachFlushesLastNonTouchHTMLScroll() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("positions.json"), connectionID = UUID()
        let store = ReadingPositionStore(fileURL: file)
        let position = DocumentReadingPosition()
        await position.prepare(text: prose, store: store, connectionID: connectionID, path: "/report.html")
        position.source = CGPoint(x: 0, y: 310)
        position.sourceAnchor = .init(kind: "source", character: 170, viewportY: 22)
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        let coordinator = coordinate(fixture.view, position: position)
        try await waitUntil(timeout: .seconds(30)) { coordinator.finishedLoading && position.htmlAnchor != nil }
        XCTAssertFalse(fixture.view.scrollView.isDragging)
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 850), animated: false)
        try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - 850) < 2 }
        coordinator.detach()
        let revision = SavedReadingPosition.revision(for: prose)
        try await waitUntil {
            let saved = await store.restore(connectionID: connectionID, path: "/report.html", revision: revision)
            return abs((saved?.rendered.y ?? 0) - 850) < 2 && saved?.renderedAnchor?.kind == "html-text"
        }
        let saved = await store.restore(connectionID: connectionID, path: "/report.html", revision: revision)
        XCTAssertEqual(saved?.source.y, 310)
        XCTAssertEqual(saved?.sourceAnchor, position.sourceAnchor)
    }

    func testKeptHTMLViewResumesTrackingAfterDiscardedPreparationAndReopensNewPosition() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("positions.json"), connectionID = UUID()
        let store = ReadingPositionStore(fileURL: file)
        let position = DocumentReadingPosition()
        await position.prepare(text: prose, store: store, connectionID: connectionID, path: "/report.html")
        position.source = CGPoint(x: 0, y: 310)
        position.sourceAnchor = .init(kind: "source", character: 170, viewportY: 22)
        let fixture = try await hostReader(position, text: prose)
        addTeardownBlock { @MainActor in fixture.close() }
        let coordinator = try XCTUnwrap(fixture.view.navigationDelegate as? StaticHTMLWebView.Coordinator)
        try await waitUntil(timeout: .seconds(30)) { coordinator.finishedLoading && position.htmlAnchor != nil }
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 850), animated: false)
        try await waitUntil { abs(try await self.number("window.scrollY", in: fixture.view) - 850) < 2 }
        await position.flush()
        let oldSession = try XCTUnwrap(position.htmlSessionID)
        let oldAnchor = try XCTUnwrap(position.htmlAnchor)

        // ReaderView prepares decoded bytes before publication. A generation change
        // discards them and prepares the still-visible preview again, without remounting it.
        await position.prepare(text: "<h1>Discarded replacement</h1>" + prose,
                               store: store, connectionID: connectionID, path: "/report.html")
        XCTAssertNil(position.htmlSessionID)
        XCTAssertNil(position.captureHTMLPosition)
        await position.prepare(text: prose, store: store, connectionID: connectionID,
                               path: "/report.html", discardingCurrent: true)
        try await waitUntil { position.captureHTMLPosition != nil }
        XCTAssertNotEqual(position.htmlSessionID, oldSession)
        XCTAssertTrue(fixture.view.navigationDelegate === coordinator, "The same renderer must survive the discarded read")
        XCTAssertTrue(coordinator.finishedLoading)
        XCTAssertEqual(fixture.view.scrollView.contentOffset.y, 850, accuracy: 2)

        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 1200), animated: false)
        try await waitUntil {
            abs(position.rendered.y - 1200) < 2 && position.htmlAnchor?.kind == "html-text" && position.htmlAnchor != oldAnchor
        }
        await position.flush()
        let reopened = DocumentReadingPosition()
        await reopened.prepare(text: prose, store: ReadingPositionStore(fileURL: file),
                               connectionID: connectionID, path: "/report.html")
        XCTAssertEqual(reopened.rendered.y, 1200, accuracy: 2)
        XCTAssertEqual(reopened.htmlAnchor, position.htmlAnchor)
        XCTAssertEqual(reopened.source.y, 310)
        XCTAssertEqual(reopened.sourceAnchor, position.sourceAnchor)
        fixture.close()
        let replacement = try await hostReader(reopened, text: prose)
        addTeardownBlock { @MainActor in replacement.close() }
        try await waitUntil { abs(replacement.view.scrollView.contentOffset.y - 1200) < 3 }
    }

    func testLateDOMReplyAndOldDetachCannotAffectReplacementSessions() async throws {
        let connectionID = UUID(), position = DocumentReadingPosition()
        await position.prepare(text: prose, store: nil, connectionID: connectionID, path: "/report.html")
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        let staleAnchor = SavedReadingPosition.Anchor(kind: "html-text", character: 100, viewportY: 8)
        let freshAnchor = SavedReadingPosition.Anchor(kind: "html-text", character: 500, viewportY: 12)
        var reply: CheckedContinuation<SavedReadingPosition.Anchor?, Never>?
        var heldFirstReply = false
        let coordinator = StaticHTMLWebView.Coordinator(readingPosition: position,
            onFinish: { _ in }, onFailure: { XCTFail($0) }, openExternalLink: { _ in },
            captureAnchor: { _ in
                if !heldFirstReply {
                    heldFirstReply = true
                    return await withCheckedContinuation { reply = $0 }
                }
                return freshAnchor
            })
        coordinator.attach(fixture.view)
        coordinator.beginLoading(prose)
        coordinator.finishedLoading = true
        defer { if coordinator.active { coordinator.detach() } }
        let oldSession = position.htmlSessionID
        // Keep a DOM response in flight without timing WebKit or cancelling this task.
        // Renewing the session must invalidate it even when the native offset is unchanged.
        let pendingCapture = Task { await coordinator.capturePosition() }
        defer { reply?.resume(returning: nil) }
        try await waitUntil { reply != nil }
        await position.prepare(text: "<h1>Replacement</h1>" + prose, store: nil,
                               connectionID: connectionID, path: "/report.html")
        coordinator.resumeTrackingIfNeeded()
        XCTAssertNil(position.htmlSessionID, "The old document cannot claim a changed revision")
        XCTAssertNil(position.captureHTMLPosition)
        await position.prepare(text: prose, store: nil, connectionID: connectionID,
                               path: "/report.html", discardingCurrent: true)
        coordinator.resumeTrackingIfNeeded()
        XCTAssertNotNil(position.htmlSessionID)
        XCTAssertNotEqual(position.htmlSessionID, oldSession)
        position.htmlAnchor = freshAnchor
        reply?.resume(returning: staleAnchor); reply = nil
        await pendingCapture.value
        XCTAssertFalse(pendingCapture.isCancelled)
        XCTAssertEqual(position.htmlAnchor, freshAnchor, "A pre-discard DOM reply must not enter the rebound session")

        let replacementFixture = try await host()
        addTeardownBlock { @MainActor in replacementFixture.close() }
        let replacement = StaticHTMLWebView.Coordinator(readingPosition: position,
            onFinish: { _ in }, onFailure: { XCTFail($0) }, openExternalLink: { _ in },
            captureAnchor: { _ in freshAnchor })
        // Teardown's asynchronous capture/cleanup runs after the new renderer attaches.
        let detached = coordinator.detach()
        replacement.attach(replacementFixture.view)
        replacement.beginLoading(prose)
        replacement.finishedLoading = true
        defer { replacement.detach() }
        let replacementSession = position.htmlSessionID
        await detached.value
        coordinator.resumeTrackingIfNeeded()
        await coordinator.capturePosition()
        XCTAssertEqual(position.htmlSessionID, replacementSession)
        XCTAssertNotNil(position.captureHTMLPosition, "Old detach must not clear the replacement's lifecycle callback")
        position.htmlAnchor = nil
        await position.flush()
        XCTAssertEqual(position.htmlAnchor, freshAnchor)
    }

    func testReusedCoordinatorCapturesTheChangedRevisionAfterPreparationResetsItsSession() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("positions.json"), connectionID = UUID()
        let store = ReadingPositionStore(fileURL: file)
        let position = DocumentReadingPosition()
        await position.prepare(text: prose, store: store, connectionID: connectionID, path: "/report.html")
        position.source = CGPoint(x: 0, y: 310)
        position.sourceAnchor = .init(kind: "source", character: 170, viewportY: 22)
        let fixture = try await host()
        addTeardownBlock { @MainActor in fixture.close() }
        let coordinator = coordinate(fixture.view, position: position)
        defer { coordinator.detach() }
        try await waitUntil(timeout: .seconds(30)) { coordinator.finishedLoading && position.htmlAnchor != nil }
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 850), animated: false)
        try await waitUntil { abs(position.rendered.y - 850) < 2 }
        await position.flush()

        let changed = "<h1>Updated report</h1>" + prose
        await position.prepare(text: changed, store: store, connectionID: connectionID, path: "/report.html")
        XCTAssertNil(position.htmlSessionID)
        XCTAssertNil(position.captureHTMLPosition)
        XCTAssertNil(position.htmlAnchor)
        XCTAssertNil(position.sourceAnchor)
        XCTAssertEqual(position.source, .zero)
        XCTAssertEqual(position.rendered, .zero)

        // SwiftUI can reuse the same native viewport/coordinator for a new source.
        coordinator.beginLoading(changed)
        XCTAssertNotNil(position.htmlSessionID)
        XCTAssertNotNil(position.captureHTMLPosition)
        coordinator.navigation = fixture.view.loadHTMLString(StaticHTMLWebView.html(changed), baseURL: nil)
        try await waitUntil(timeout: .seconds(30)) { coordinator.finishedLoading && position.htmlAnchor != nil }
        fixture.view.scrollView.setContentOffset(CGPoint(x: 0, y: 650), animated: false)
        try await waitUntil { abs(position.rendered.y - 650) < 2 && position.htmlAnchor?.kind == "html-text" }
        await position.flush()
        let saved = await store.restore(connectionID: connectionID, path: "/report.html", revision: SavedReadingPosition.revision(for: changed))
        let old = await store.restore(connectionID: connectionID, path: "/report.html", revision: SavedReadingPosition.revision(for: prose))
        XCTAssertEqual(saved?.renderedAnchor, position.htmlAnchor)
        XCTAssertEqual(saved?.rendered.y, 650)
        XCTAssertEqual(saved?.source.y, 0)
        XCTAssertNil(saved?.sourceAnchor)
        XCTAssertNil(old)
    }

    func testHTMLHistoryRecreatesIndependentModesAndResetsChangedContent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("positions.json"), connectionID = UUID()
        let original = DocumentReadingPosition()
        await original.prepare(text: prose, store: ReadingPositionStore(fileURL: file), connectionID: connectionID, path: "/report.html")
        original.htmlAnchor = .init(kind: "html-text", ordinal: 1, character: 412, viewportY: 18)
        original.rendered = CGPoint(x: 0, y: 700)
        original.sourceAnchor = .init(kind: "source", character: 170, viewportY: 22)
        original.source = CGPoint(x: 0, y: 310)
        await original.flush()

        let recreated = DocumentReadingPosition()
        await recreated.prepare(text: prose, store: ReadingPositionStore(fileURL: file), connectionID: connectionID, path: "/report.html")
        XCTAssertEqual(recreated.htmlAnchor, original.htmlAnchor)
        XCTAssertEqual(recreated.sourceAnchor, original.sourceAnchor)
        XCTAssertEqual(recreated.rendered, original.rendered)
        XCTAssertEqual(recreated.source, original.source)
        XCTAssertNil(recreated.overflowGeometry.snapshot, "HTML anchors must not enter the Markdown renderer")
        await recreated.prepare(text: prose + "<p>New revision</p>", store: ReadingPositionStore(fileURL: file), connectionID: connectionID, path: "/report.html")
        XCTAssertNil(recreated.htmlAnchor)
        XCTAssertNil(recreated.sourceAnchor)
        XCTAssertEqual(recreated.rendered, .zero)
        XCTAssertEqual(recreated.source, .zero)
    }

    @MainActor private struct Fixture {
        let view: AnchoredHTMLWebView
        let window: UIWindow
        let previous: UIWindow?
        func close() {
            guard window.rootViewController != nil else { return }
            view.stopLoading()
            view.navigationDelegate = nil
            view.scrollView.delegate = nil
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
    }

    /// Mount the production representable so preparation must reach updateUIView itself.
    private func hostReader(_ position: DocumentReadingPosition, text: String) async throws -> Fixture {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let rules = try await SVGResourceBlocker.rules()
        let controller = UIHostingController(rootView: StaticHTMLWebView(text: text, filename: "report.html",
            rules: rules, readingPosition: position, onFinish: { XCTAssertFalse($0) },
            onFailure: { XCTFail($0) }, openExternalLink: { _ in XCTFail("Unexpected external link") })
            .frame(width: 360, height: 400))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        try await waitUntil { views(controller.view).contains { $0 is AnchoredHTMLWebView } }
        let view = try XCTUnwrap(views(controller.view).compactMap { $0 as? AnchoredHTMLWebView }.first)
        return Fixture(view: view, window: window, previous: previous)
    }

    private func host(width: CGFloat = 360, bottomSafeArea: CGFloat? = nil) async throws -> Fixture {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let rules = try await SVGResourceBlocker.rules()
        let view = AnchoredHTMLWebView(frame: CGRect(x: 0, y: 0, width: width, height: 400),
                             configuration: StaticHTMLWebView.configuration(rules: rules))
        view.scrollView.contentInsetAdjustmentBehavior = .never
        let controller = UIViewController()
        controller.view.addSubview(view)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        if let bottomSafeArea {
            // Overlap the bottom safe area, as the reader's preview does.
            controller.additionalSafeAreaInsets.bottom = bottomSafeArea
            view.frame.origin.y = window.bounds.height - view.frame.height
            controller.view.layoutIfNeeded()
        }
        view.layoutIfNeeded()
        return Fixture(view: view, window: window, previous: previous)
    }

    private func coordinate(_ view: AnchoredHTMLWebView, position: DocumentReadingPosition,
                            onFinish: @escaping (Bool) -> Void = { XCTAssertFalse($0) }) -> StaticHTMLWebView.Coordinator {
        let coordinator = StaticHTMLWebView.Coordinator(readingPosition: position,
            onFinish: onFinish, onFailure: { XCTFail($0) },
            openExternalLink: { _ in XCTFail("Loading must not open external links") })
        coordinator.attach(view)
        view.navigationDelegate = coordinator
        view.scrollView.delegate = coordinator
        coordinator.beginLoading(prose)
        coordinator.navigation = view.loadHTMLString(StaticHTMLWebView.html(prose), baseURL: nil)
        return coordinator
    }

    private func load(_ source: String, in view: WKWebView) async throws {
        let probe = HTMLAnchorNavigationProbe()
        view.navigationDelegate = probe
        view.loadHTMLString(StaticHTMLWebView.html(source), baseURL: nil)
        // Each test's first navigation in a fresh web view may wait for a WebKit content process
        // to launch, so it gets the 60-second cold-start bound docs/CI.md sets.
        try await waitUntil(timeout: .seconds(60)) { probe.finished || probe.failure != nil }
        if let error = probe.failure { throw error }
        view.navigationDelegate = nil
        try await waitUntil(timeout: .seconds(30)) { view.scrollView.contentSize.height > view.bounds.height }
        // Navigation and content size can arrive before WebKit presents its initial
        // scroll state. Finish that presentation before a test sets its starting offset.
        let presentation = WKSnapshotConfiguration()
        presentation.afterScreenUpdates = true
        _ = try await view.takeSnapshot(configuration: presentation)
    }

    private func characterY(_ character: Int, in view: WKWebView) async throws -> Double {
        try await number("""
        (() => { const node=document.getElementById('passage').firstChild;
        const range=document.createRange(); range.setStart(node, \(character));
        range.setEnd(node, Math.min(node.length, \(character + 1)));
        return range.getBoundingClientRect().top; })()
        """, in: view)
    }

    private func evaluate(_ script: String, in view: WKWebView) async throws -> Any? {
        try await view.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
    }

    private func number(_ script: String, in view: WKWebView) async throws -> Double {
        let result = try await evaluate(script, in: view)
        return try XCTUnwrap(result as? NSNumber).doubleValue
    }

    private func waitUntil(timeout: Duration = .seconds(15), file: StaticString = #filePath, line: UInt = #line, _ ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await ready() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for view in windows.flatMap(views).compactMap({ $0 as? WKWebView }) {
            let dom = try? await evaluate("JSON.stringify({ready:document.readyState,y:scrollY,width:innerWidth,height:innerHeight,body:document.body.getBoundingClientRect().toJSON(),text:document.body.innerText.length})", in: view)
            let anchor = try? await HTMLReadingAnchor.capture(in: view)
            print("HTML TIMEOUT native=\(view.bounds) content=\(view.scrollView.contentSize) offset=\(view.scrollView.contentOffset) loading=\(view.isLoading) hidden=\(view.window?.isHidden ?? true) dom=\(String(describing: dom)) anchor=\(String(describing: anchor))")
        }
        XCTFail("Timed out waiting for the attached HTML renderer", file: file, line: line)
        throw HTMLAnchorTestError.timeout
    }
}

private enum HTMLAnchorTestError: Error { case timeout }

@MainActor private final class HTMLAnchorNavigationProbe: NSObject, WKNavigationDelegate {
    var finished = false
    var failure: Error?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failure = error }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failure = error }
}
#endif
