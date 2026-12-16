import SwiftUI
import XCTest
@testable import RemoteFilesUI

final class BoundedSourceTests: XCTestCase {
    func testLongLinesTallDocumentsAndLargeInputsUseBoundedLayout() {
        XCTAssertFalse(SourceLayout.needsBoundedLayout("{\n  \"value\": 1\n}\n"))
        XCTAssertFalse(SourceLayout.needsBoundedLayout(String(repeating: "a", count: 512)))
        XCTAssertTrue(SourceLayout.needsBoundedLayout(String(repeating: "a", count: 513)))
        XCTAssertTrue(SourceLayout.needsBoundedLayout("{\"prompt\":\"" + String(repeating: "safe sample ", count: 320) + "\"}"))
        XCTAssertTrue(SourceLayout.needsBoundedLayout(String(repeating: "a\n", count: 513)))
        XCTAssertTrue(SourceLayout.needsBoundedLayout(String(repeating: "🌍", count: 17_000)))
        XCTAssertFalse(SourceLayout.needsBoundedLayout(String(repeating: "a\r\n", count: 100)))
    }
}

#if os(iOS)
import UIKit
import WebKit
import RemoteFilesCore

@MainActor final class BoundedSourceDisplayTests: XCTestCase {
    func testSourceSamplesContinuousScrollingAndAlwaysCapturesOnSettle() {
        let view = SourceTextView(usingTextLayoutManager: true)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 300)
        view.contentInsetAdjustmentBehavior = .never
        view.contentInset.top = 48
        view.text = String(repeating: "a line\n", count: 200)
        view.layoutIfNeeded()
        XCTAssertEqual(view.clampedY(-120), -48)
        let coordinator = BoundedSourceTextView.Coordinator()
        var captures = 0
        view.onPosition = { _, _ in captures += 1 }
        view.pendingOffset = .zero
        view.pendingReveal = NSRange(location: 2, length: 1)
        coordinator.scrollViewDidEndDecelerating(view)
        view.pendingOffset = nil
        coordinator.scrollViewDidEndDecelerating(view)
        XCTAssertEqual(captures, 0, "Neither restoration nor a pending Find reveal should overwrite the saved location")
        view.pendingReveal = nil
        let start = ContinuousClock.now
        for _ in 0..<60 { coordinator.sampleScroll(view, now: start) }
        XCTAssertEqual(captures, 1)
        coordinator.sampleScroll(view, now: start + .milliseconds(201))
        XCTAssertEqual(captures, 2)
        coordinator.scrollViewDidEndDragging(view, willDecelerate: true)
        XCTAssertEqual(captures, 2)
        coordinator.scrollViewDidEndDecelerating(view)
        coordinator.scrollViewDidEndDragging(view, willDecelerate: false)
        XCTAssertEqual(captures, 4)
    }

    func testSmallJSONWrapsByDefaultAndCanScrollHorizontally() async throws {
        // Below every bounded-layout threshold: this reproduces ordinary JSON
        // lines extending past an iPhone viewport, rather than the huge-file path.
        let source = "{\n  \"description\": \"" + String(repeating: "sample東京🌍", count: 20) + "\",\n  \"ready\": true\n}\n"
        XCTAssertFalse(SourceLayout.needsBoundedLayout(source))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: DocumentContentView(text: source, markdown: false, source: true, filename: "package.json"))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func scroll(_ view: UIView) -> UIScrollView? {
            if let value = view as? UIScrollView { return value }
            return view.subviews.lazy.compactMap { scroll($0) }.first
        }
        try await Task.sleep(for: .seconds(1))
        let wrapped = try XCTUnwrap(scroll(window))
        XCTAssertLessThanOrEqual(wrapped.contentSize.width, wrapped.bounds.width + 1)
        let wrappedHeight = wrapped.contentSize.height
        host.rootView = DocumentContentView(text: source, markdown: false, source: true, filename: "package.json", wrapLines: false)
        try await Task.sleep(for: .seconds(1))
        let unwrapped = try XCTUnwrap(scroll(window))
        XCTAssertGreaterThan(unwrapped.contentSize.width, unwrapped.bounds.width + 100)
        XCTAssertLessThan(unwrapped.contentSize.height, wrappedHeight)
        unwrapped.setContentOffset(CGPoint(x: 200, y: 0), animated: false)
        XCTAssertGreaterThan(unwrapped.contentOffset.x, 100)
    }

    func testVoiceOverIsSentToTheFirstLineOnlyWhileTheReaderIsAtTheTop() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let view = SourceTextView(usingTextLayoutManager: true)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        view.text = (1...200).map { "line \($0)" }.joined(separator: "\n")
        window.addSubview(view); window.isHidden = false
        view.layoutIfNeeded()
        let top = CGPoint(x: 0, y: -view.adjustedContentInset.top)
        view.contentOffset = top
        XCTAssertTrue(view.readerIsAtTheTop)
        view.contentOffset = CGPoint(x: 0, y: 600)
        XCTAssertFalse(view.readerIsAtTheTop, "The reader has scrolled")
        XCTAssertNil(view.voiceOverStart)
        view.contentOffset = top
        view.anchor = .init(kind: "source", character: 500, viewportY: 40)
        XCTAssertFalse(view.readerIsAtTheTop, "A saved anchor is about to be restored")
        view.anchor = nil
        view.pendingOffset = CGPoint(x: 0, y: 600)
        XCTAssertFalse(view.readerIsAtTheTop, "A saved offset is about to be restored")
    }

    func testVoiceOverLandingPartwayIsSentBackOnlyAfterHolding() {
        let start = ContinuousClock.now
        var watch = VoiceOverLandingWatch(arrivedAt: start)
        XCTAssertEqual(watch.next(line: 2, now: start + .milliseconds(250)), .wait)
        XCTAssertEqual(watch.next(line: 2, now: start + .seconds(1)), .wait, "VoiceOver may still be on its way back")
        XCTAssertEqual(watch.next(line: 2, now: start + .milliseconds(1500)), .correct)
        XCTAssertEqual(watch.next(line: nil, now: start + .seconds(2)), .wait, "The correction takes time to arrive")
        XCTAssertEqual(watch.next(line: 0, now: start + .seconds(3)), .stop)
    }

    func testVoiceOverLandingLeavesAReaderWhoReachedTheStartOrMovedOn() {
        let start = ContinuousClock.now
        var reached = VoiceOverLandingWatch(arrivedAt: start)
        XCTAssertEqual(reached.next(line: 2, now: start), .wait)
        XCTAssertEqual(reached.next(line: 0, now: start + .milliseconds(900)), .stop, "VoiceOver returned by itself")
        var moved = VoiceOverLandingWatch(arrivedAt: start)
        XCTAssertEqual(moved.next(line: 2, now: start), .wait)
        XCTAssertEqual(moved.next(line: 3, now: start + .milliseconds(500)), .stop, "A swipe to the next line is the reader's choice")
        var movedThroughAGap = VoiceOverLandingWatch(arrivedAt: start)
        XCTAssertEqual(movedThroughAGap.next(line: 2, now: start), .wait)
        XCTAssertEqual(movedThroughAGap.next(line: nil, now: start + .milliseconds(250)), .wait)
        XCTAssertEqual(movedThroughAGap.next(line: 3, now: start + .milliseconds(500)), .stop, "A poll between lines hides no swipe")
        var movedAfterCorrection = VoiceOverLandingWatch(arrivedAt: start)
        XCTAssertEqual(movedAfterCorrection.next(line: 2, now: start), .wait)
        XCTAssertEqual(movedAfterCorrection.next(line: 2, now: start + VoiceOverLandingWatch.hold), .correct)
        XCTAssertEqual(movedAfterCorrection.next(line: 3, now: start + .seconds(2)), .stop, "A swipe before the correction arrives stays")
    }

    func testVoiceOverLandingHoldRestartsAfterAGapAndBetweenCorrections() {
        let start = ContinuousClock.now
        let hold = VoiceOverLandingWatch.hold
        var gap = VoiceOverLandingWatch(arrivedAt: start)
        XCTAssertEqual(gap.next(line: 2, now: start), .wait)
        XCTAssertEqual(gap.next(line: nil, now: start + .milliseconds(250)), .wait)
        XCTAssertEqual(gap.next(line: 2, now: start + hold), .wait, "Focus left the line, so it has not held")
        XCTAssertEqual(gap.next(line: 2, now: start + hold + hold), .correct)
        var again = VoiceOverLandingWatch(arrivedAt: start)
        XCTAssertEqual(again.next(line: 2, now: start), .wait)
        XCTAssertEqual(again.next(line: 2, now: start + hold), .correct)
        XCTAssertEqual(again.next(line: 2, now: start + hold + .milliseconds(250)), .wait, "VoiceOver needs time to act on it")
        XCTAssertEqual(again.next(line: 2, now: start + hold + hold), .correct)
    }

    func testVoiceOverLandingWatchEndsWithItsWindowAndCorrectionLimit() {
        let start = ContinuousClock.now
        var quiet = VoiceOverLandingWatch(arrivedAt: start)
        XCTAssertEqual(quiet.next(line: nil, now: start + VoiceOverLandingWatch.window - .milliseconds(1)), .wait)
        XCTAssertEqual(quiet.next(line: nil, now: start + VoiceOverLandingWatch.window), .stop)
        var late = VoiceOverLandingWatch(arrivedAt: start)
        XCTAssertEqual(late.next(line: 2, now: start + VoiceOverLandingWatch.window), .stop, "A landing this late follows a choice by the reader")
        var crossing = VoiceOverLandingWatch(arrivedAt: start)
        XCTAssertEqual(crossing.next(line: 2, now: start + VoiceOverLandingWatch.window - .milliseconds(250)), .wait)
        XCTAssertEqual(crossing.next(line: 2, now: start + VoiceOverLandingWatch.window + VoiceOverLandingWatch.hold), .stop, "No correction after the window")
        var restarted = VoiceOverLandingWatch(arrivedAt: start - .seconds(5))
        XCTAssertEqual(restarted.next(line: 2, now: start), .wait)
        XCTAssertEqual(restarted.next(line: 2, now: start + VoiceOverLandingWatch.hold), .stop, "Colours restarting the watch do not extend it")
        var stuck = VoiceOverLandingWatch(arrivedAt: start)
        var now = start
        var corrections = 0
        for _ in 0..<20 {
            now += .milliseconds(250)
            switch stuck.next(line: 2, now: now) {
            case .correct: corrections += 1
            case .stop: XCTAssertEqual(corrections, VoiceOverLandingWatch.maximumCorrections); return
            case .wait: continue
            }
        }
        XCTFail("The watch never gave up")
    }

    func testLongJSONActuallyDrawsAndKeepsExactSelectableText() async throws {
        let source = "{\n  \"prompt\": \"" + String(repeating: "safe sample 東京 🌍 e\u{301} ", count: 180) + "\",\r\n  \"ready\": true\n}\n"
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: DocumentContentView(text: source, markdown: false, source: true, filename: "long.json"))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func find(_ view: UIView) -> SourceTextView? {
            if let text = view as? SourceTextView { return text }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while find(window) == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let view = try XCTUnwrap(find(window))
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(view.isEditable)
        XCTAssertTrue(view.isSelectable)
        XCTAssertEqual(Data(view.text.utf8), Data(source.utf8))
        XCTAssertLessThanOrEqual(view.textContainer.size.width, window.bounds.width)
        XCTAssertGreaterThan(view.contentSize.height, view.bounds.height)
        view.selectedRange = NSRange(location: 0, length: source.utf16.count)
        view.copy(nil)
        XCTAssertEqual(Data(try XCTUnwrap(UIPasteboard.general.string).utf8), Data(source.utf8))
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in view.drawHierarchy(in: view.bounds, afterScreenUpdates: true) }
        let pixels = try XCTUnwrap(image.cgImage)
        let width = pixels.width, height = min(pixels.height, 600)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(UIColor.white.cgColor); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(pixels, in: CGRect(x: 0, y: height - pixels.height, width: width, height: pixels.height))
        let ink = stride(from: 0, to: bytes.count, by: 4).filter { min(bytes[$0], bytes[$0+1], bytes[$0+2]) < 180 }.count
        XCTAssertGreaterThan(ink, 100, "Accessibility text alone does not prove that the blank-view regression is fixed")
    }
    func testSVGContentViewLoadsDOMAndVisiblePixelsWithinItsDeadline() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let source = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 100 100\"><rect width=\"100\" height=\"100\" fill=\"#5a28dc\"/></svg>"
        window.rootViewController = UIHostingController(rootView: SVGContentView(text: source, filename: "fixture.svg"))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func web(_ root: UIView) -> WKWebView? {
            if let view = root as? WKWebView { return view }
            return root.subviews.lazy.compactMap { web($0) }.first
        }
        let deadline = ContinuousClock.now + .seconds(15)
        var renderer: WKWebView?
        repeat {
            renderer = web(window)
            if let renderer, renderer.url != nil, !renderer.isLoading { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        let view = try XCTUnwrap(renderer, "The production SVG preview must retain its renderer")
        XCTAssertTrue(view.window === window)
        XCTAssertFalse(view.allowsLinkPreview)
        XCTAssertNotNil(view.url)
        XCTAssertFalse(view.isLoading, "The production renderer must finish within its existing fifteen-second deadline")
        let count = try await view.evaluateJavaScript("document.querySelectorAll('svg rect').length") as? Int
        XCTAssertEqual(count, 1)
        let color = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('rect')).fill") as? String
        XCTAssertEqual(color, "rgb(90, 40, 220)")
        // Check the composed production view, including its loading/error state,
        // rather than a WebKit-only snapshot that can ignore a hidden container.
        var purple = 0
        repeat {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let pixels = try XCTUnwrap(image.cgImage)
            var bytes = [UInt8](repeating: 0, count: pixels.width * pixels.height * 4)
            let context = try XCTUnwrap(CGContext(data: &bytes, width: pixels.width, height: pixels.height, bitsPerComponent: 8,
                bytesPerRow: pixels.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(pixels, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
            purple = stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0+2] > 160 && bytes[$0] < 140 && bytes[$0+1] < 110 }.count
            if purple > 100 { break }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        XCTAssertGreaterThan(purple, 100,
            "The production preview must show SVG pixels within fifteen seconds, not a loading or timeout view; attached=\(view.window === window), loading=\(view.isLoading), progress=\(view.estimatedProgress), size=\(view.bounds.size)")
        XCTAssertFalse(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
    }

    func testSVGRecoversOncePerPreparedDocument() async throws {
        let rules = try await SVGResourceBlocker.rules()
        let view = WKWebView(frame: .zero, configuration: StaticSVGWebView.configuration(rules: rules))
        var failures = 0
        let coordinator = StaticSVGWebView.Coordinator(onFinish: {}, onFailure: { _ in failures += 1 })
        coordinator.load("<svg/>", in: view)
        coordinator.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(failures, 0)
        coordinator.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(failures, 1)
        coordinator.load("<svg><rect/></svg>", in: view)
        coordinator.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(failures, 1)
        view.stopLoading()
    }

    func testStaticSVGRendererDisablesContentJavaScriptAndUsesNoPersistentData() async throws {
        let rules = try await SVGResourceBlocker.rules()
        let renderer = StaticSVGWebView(svg: "<svg/>", rules: rules, filename: "safe.svg", onFinish: {}, onFailure: { _ in })
        let html = StaticSVGWebView.html("<svg/>")
        XCTAssertTrue(html.contains("script-src 'none'"))
        XCTAssertTrue(html.contains("connect-src 'none'"))
        XCTAssertTrue(html.contains("img-src 'none'"))
        let controller = UIHostingController(rootView: renderer)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func web(_ view: UIView) -> WKWebView? {
            if let value = view as? WKWebView { return value }
            return view.subviews.lazy.compactMap { web($0) }.first
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while web(controller.view) == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let view = try XCTUnwrap(web(controller.view))
        XCTAssertFalse(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
    }

    func testRendererDefensesBlockActiveMarkupAndResourceRequests() async throws {
        let started = ContinuousClock.now
        let rules = try await SVGResourceBlocker.rules()
        let compiled = ContinuousClock.now
        // This is normally the test host's first WebKit navigation. On a freshly
        // booted, loaded CI simulator the GPU and WebContent processes took over
        // eight seconds to launch, so start WebKit with an inert document under a
        // cold-start bound first (docs/CI.md). The attack document then loads in a
        // responsive renderer within the production fifteen-second SVG deadline.
        let warmUp = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 320), configuration: StaticSVGWebView.configuration(rules: rules))
        let warmUpProbe = SVGAttackProbe()
        warmUp.navigationDelegate = warmUpProbe
        warmUp.loadHTMLString(StaticSVGWebView.html("<svg xmlns=\"http://www.w3.org/2000/svg\"/>"), baseURL: nil)
        let warmUpDeadline = ContinuousClock.now + .seconds(60)
        while !warmUpProbe.finished && ContinuousClock.now < warmUpDeadline { try await Task.sleep(for: .milliseconds(20)) }
        let warmed = ContinuousClock.now
        XCTAssertTrue(warmUpProbe.finished, "WebKit must start before its renderer defenses can be checked (\(warmed - compiled))")
        let config = StaticSVGWebView.configuration(rules: rules)
        let probe = SVGAttackProbe()
        config.setURLSchemeHandler(probe, forURLScheme: "fixture")
        config.userContentController.add(probe, name: "securityProbe")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 320), configuration: config)
        view.navigationDelegate = probe
        // Deliberately bypass the XML allowlist to check the renderer's independent
        // defenses. All URLs are owned inert custom-scheme probes, never a real server.
        let attack = """
        <svg xmlns="http://www.w3.org/2000/svg" onload="window.webkit.messageHandlers.securityProbe.postMessage('event')">
        <script>window.webkit.messageHandlers.securityProbe.postMessage('script')</script>
        <image href="fixture://blocked/image"/>
        <style>@import url('fixture://blocked/style'); @font-face{font-family:remote;src:url('fixture://blocked/font')}</style>
        <foreignObject><iframe src="fixture://blocked/frame"></iframe></foreignObject></svg>
        """
        view.loadHTMLString(StaticSVGWebView.html(attack), baseURL: nil)
        let loading = ContinuousClock.now
        let deadline = loading + .seconds(15)
        while !probe.finished && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let timing = "rules=\(compiled - started) webkit_start=\(warmed - compiled) document=\(ContinuousClock.now - loading)"
        print("RENDERER DEFENSES TIMING \(timing)")
        XCTAssertTrue(probe.finished, "The local document must finish loading to make the negative checks meaningful (\(timing))")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(probe.scripts, 0)
        XCTAssertEqual(probe.resources, 0)
        view.stopLoading(); view.navigationDelegate = nil
        warmUp.stopLoading(); warmUp.navigationDelegate = nil
        config.userContentController.removeScriptMessageHandler(forName: "securityProbe")
    }
}

@MainActor final class HTMLDisplayTests: XCTestCase {
    /// A hang guard, not the production deadline: `HTMLContentView` keeps its own 15-second
    /// rendering allowance, which the UI lane's HTML journey exercises. These checks concern
    /// what a finished document may do, so they wait for the same 60-second cold-start bound as
    /// the SVG renderer defenses. On a loaded hosted runner a WebContent launch has taken 13
    /// seconds, and a second one started 12.6 seconds into the defenses test (docs/CI.md). A
    /// navigation failure ends the wait and names its reason.
    private func wait(_ name: String, failure: () -> String?, _ ready: () -> Bool) async throws {
        let started = ContinuousClock.now
        let deadline = started + .seconds(60)
        while !ready(), failure() == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        let elapsed = ContinuousClock.now - started
        print("HTML DISPLAY TIMING \(name) document=\(elapsed)")
        XCTAssertTrue(ready(), "HTML renderer must finish loading (\(elapsed), \(failure() ?? "no navigation failure"))")
    }
    func testStyledHTMLRendersDOMAndVisiblePixels() async throws {
        let rules = try await SVGResourceBlocker.rules()
        let source = "<!doctype html><html><head><style>h1{color:rgb(90,40,220)}</style></head><body><h1>café 東京</h1><table><tr><td>Rendered cell</td></tr></table></body></html>"
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 400), configuration: StaticHTMLWebView.configuration(rules: rules))
        let probe = SVGAttackProbe(); view.navigationDelegate = probe
        // A pixel assertion needs an onscreen renderer. An unattached web view
        // may suspend its GPU process between navigation and the snapshot.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController(); controller.view = view
        window.rootViewController = controller
        window.makeKeyAndVisible()
        view.layoutIfNeeded()
        defer {
            view.stopLoading(); view.navigationDelegate = nil
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        }
        XCTAssertTrue(view.window === window)
        view.loadHTMLString(StaticHTMLWebView.html(source), baseURL: nil)
        try await wait("styled", failure: { probe.failure }) { probe.finished }
        let body = try await view.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertTrue(body?.contains("café 東京") == true)
        XCTAssertTrue(body?.contains("Rendered cell") == true)
        let color = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('h1')).color") as? String
        XCTAssertEqual(color, "rgb(90, 40, 220)")
        XCTAssertTrue(view.window === window, "Keep the renderer visible until the snapshot finishes")
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        let snapshot = try await view.takeSnapshot(configuration: configuration)
        let pixels = try XCTUnwrap(snapshot.cgImage)
        var bytes = [UInt8](repeating: 0, count: pixels.width * pixels.height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: pixels.width, height: pixels.height, bitsPerComponent: 8,
            bytesPerRow: pixels.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(pixels, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
        let purple = stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0+2] > 160 && bytes[$0] < 140 && bytes[$0+1] < 110 }.count
        XCTAssertGreaterThan(purple, 100, "Actual styled pixels must be drawn, not only exposed to accessibility")
        XCTAssertFalse(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
    }
    func testHTMLCannotRunDocumentScriptsOrLoadResources() async throws {
        let rules = try await SVGResourceBlocker.rules()
        let config = StaticHTMLWebView.configuration(rules: rules)
        let probe = SVGAttackProbe()
        config.setURLSchemeHandler(probe, forURLScheme: "fixture")
        config.userContentController.add(probe, name: "securityProbe")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 320), configuration: config)
        view.navigationDelegate = probe
        let source = """
        <html><head><base href="fixture://blocked/"><link rel="stylesheet" href="fixture://blocked/style">
        <style>@import url('fixture://blocked/import');body{background-image:url('fixture://blocked/background')}</style></head>
        <body onload="window.webkit.messageHandlers.securityProbe.postMessage('event')">
        <h1>Static HTML remains visible</h1>
        <script>window.webkit.messageHandlers.securityProbe.postMessage('script')</script>
        <script src="fixture://blocked/script"></script><img src="fixture://blocked/image">
        <iframe src="fixture://blocked/frame"></iframe><object data="fixture://blocked/object"></object>
        <form action="fixture://blocked/form"><input autofocus onfocus="window.webkit.messageHandlers.securityProbe.postMessage('focus')"></form>
        </body></html>
        """
        view.loadHTMLString(StaticHTMLWebView.html(source), baseURL: nil)
        try await wait("defenses", failure: { probe.failure }) { probe.finished }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(probe.scripts, 0)
        XCTAssertEqual(probe.resources, 0)
        let content = try await view.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertTrue(content?.contains("Static HTML remains visible") == true)
        view.stopLoading(); view.navigationDelegate = nil
        config.userContentController.removeScriptMessageHandler(forName: "securityProbe")
    }
    func testIsolatedHTMLLinkHandlerForwardsOnlyRelativeDocumentReferences() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }, window = UIWindow(windowScene: scene)
        var links: [URL] = []
        let text = """
        <script>document.title='ran'</script><script src="fixture://blocked/script"></script>
        <a href="javascript:document.title='ran'">Script</a>
        <a href="file:///private/test">File</a><a href="//example.com">Network</a>
        <a href="%2Fetc/passwd">Absolute</a><a href="#here">Here</a>
        <a href="../notes%20file.md#part"><strong>Open</strong></a><p id="here">Destination</p>
        """
        window.rootViewController = UIHostingController(rootView: DocumentContentView(text: text, markdown: false,
            source: false, filename: "index.html", openDocumentLink: { links.append($0) }))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func web(_ root: UIView) -> WKWebView? {
            if let view = root as? WKWebView { return view }
            return root.subviews.lazy.compactMap { web($0) }.first
        }
        try await wait("link handler ready", failure: { nil }) {
            (web(window)?.navigationDelegate as? StaticHTMLWebView.Coordinator)?.finishedLoading == true
        }
        let view = try XCTUnwrap(web(window))
        XCTAssertFalse(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        let privateHandler = try await view.evaluateJavaScript("typeof window.webkit?.messageHandlers?.htmlLink", in: nil, contentWorld: .page)
        XCTAssertEqual(privateHandler as? String, "undefined")
        _ = try await view.evaluateJavaScript("""
            for (const a of document.querySelectorAll('a')) (a.firstElementChild || a).click();
            true
            """, in: nil, contentWorld: .defaultClient)
        try await wait("relative link", failure: { nil }) { !links.isEmpty }
        XCTAssertEqual(links.map(\.absoluteString), ["../notes%20file.md#part"])
        XCTAssertNotEqual(view.title, "ran")
        XCTAssertEqual(view.url?.scheme, "about")
    }

    func testScriptOnlyEntryExplainsEmptyPreview() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let rules = try await SVGResourceBlocker.rules()
        var finished = false, needsScripts = false
        let source = "<!doctype html><html><body><div id='root'></div><script type='module' src='/src/main.tsx'></script></body></html>"
        window.rootViewController = UIHostingController(rootView: StaticHTMLWebView(text: source, filename: "index.html", rules: rules,
            readingPosition: DocumentReadingPosition(), onFinish: { needsScripts = $0; finished = true },
            onFailure: { XCTFail($0) }, openExternalLink: { _ in XCTFail("No automatic browser navigation") }))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await wait("script-only entry", failure: { nil }) { finished }
        XCTAssertTrue(needsScripts, "An app entry file must not be presented as a successfully rendered blank page")
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        let web = try XCTUnwrap(views(window).compactMap { $0 as? WKWebView }.first)
        let coordinator = try XCTUnwrap(web.navigationDelegate as? StaticHTMLWebView.Coordinator)
        XCTAssertFalse(coordinator.finishedLoading, "A script-only shell must bypass native geometry and position tracking")
    }
    /// A page chooses its links' text. A link whose text shows a different address from where it
    /// leads, or that is plain http, is handed over for confirmation; the rest open as before.
    func testLinksWhoseTextNamesAnotherSiteAreConfirmedAndOthersOpen() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let rules = try await SVGResourceBlocker.rules()
        var finished = false, opened: [URL] = [], confirmed: [URL] = []
        let source = """
        <!doctype html><html><body>
        <p><a id="honest" href="https://example.com/docs">Docs</a> <a id="same" href="https://example.com/">example.com</a></p>
        <p><a id="spoof" href="https://evil.example/">https://bank.example</a> <a id="plain" href="http://example.com/old">Old site</a></p>
        <p>\(String(repeating: "<a href=\"https://many.example/\">more</a> ", count: 40))<a id="buried" href="https://many.example/">https://bank.example</a></p>
        <p><a id="spaced" href="https://evil.example/spaced">\(String(repeating: " ", count: 400))https://bank.example</a>
        <a id="hidden" href="https://evil.example/hidden"><span hidden>evil.example/</span>https://bank.example</a></p>
        <svg width="200" height="30"><a href="https://evil.example/drawn"><text y="20">https://bank.example</text></a></svg>
        </body></html>
        """
        window.rootViewController = UIHostingController(rootView: StaticHTMLWebView(text: source, filename: "links.html", rules: rules,
            readingPosition: DocumentReadingPosition(), onFinish: { _ in finished = true }, onFailure: { XCTFail($0) },
            openExternalLink: { opened.append($0) }, confirmExternalLink: { confirmed.append($0) }))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await wait("link confirmation", failure: { nil }) { finished }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        let view = try XCTUnwrap(views(window).compactMap { $0 as? WKWebView }.first)
        for id in ["honest", "same", "spoof", "plain", "buried", "spaced", "hidden"] {
            _ = try await view.evaluateJavaScript("document.getElementById('\(id)').click(); true", in: nil, contentWorld: .defaultClient)
        }
        try await wait("link callbacks", failure: { nil }) { opened.count + confirmed.count == 7 }
        XCTAssertEqual(Set(opened.map(\.absoluteString)), ["https://example.com/docs", "https://example.com/"])
        XCTAssertEqual(Set(confirmed.map(\.absoluteString)),
                       ["https://evil.example/", "http://example.com/old", "https://many.example/",
                        "https://evil.example/spaced", "https://evil.example/hidden"],
                       "Too many links to one address is no answer, and a link is judged by its text as laid out")
        XCTAssertEqual(view.url?.absoluteString, "about:blank", "No link is followed inside the preview")
        // A link drawn inside an inline SVG has its text read too.
        let drawn = try XCTUnwrap(URL(string: "https://evil.example/drawn"))
        let drawnText = await ExternalLinkText.visibleTexts(for: drawn, in: view)
        XCTAssertEqual(drawnText, ["https://bank.example"])
        XCTAssertTrue(ExternalLinkPolicy.needsConfirmation(drawn, visibleText: drawnText?.first))
        XCTAssertTrue(ExternalLinkConfirmation.message(for: try XCTUnwrap(confirmed.first { $0.host == "evil.example" })).contains("evil.example"))
    }

    /// iOS lays a page out at its `device-width` viewport. Text size must not widen that layout
    /// (as `WKWebView.pageZoom` did, by its own factor), so headings and text wrap within the view.
    func testLargeTextSizeReflowsWithinTheViewWidth() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let rules = try await SVGResourceBlocker.rules()
        var finished = false, failure: String?
        let source = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>body{font:18px -apple-system,sans-serif;padding:24px}</style></head><body>
        <h1>HTML preview heading that must wrap at accessibility text sizes</h1>
        <p id="line" style="font-size:20px;line-height:30px;margin:0">One line</p>
        <p>A styled document with <strong>bold text</strong> and Unicode: café 東京 🌍, long enough to wrap.</p>
        </body></html>
        """
        func renderer(_ scale: Double) -> StaticHTMLWebView {
            StaticHTMLWebView(text: source, filename: "Preview.html", rules: rules, readingPosition: DocumentReadingPosition(),
                fontScale: scale, onFinish: { _ in finished = true }, onFailure: { failure = $0 },
                openExternalLink: { _ in XCTFail("No automatic browser navigation") })
        }
        let host = UIHostingController(rootView: renderer(1.83))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await wait("large text size", failure: { failure }) { finished }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        let view = try XCTUnwrap(views(host.view).compactMap { $0 as? WKWebView }.first)
        XCTAssertEqual(view.pageZoom, 1, accuracy: 0.001)
        XCTAssertFalse(view.allowsLinkPreview, "A long press must not offer a preview that loads a link's destination")
        func number(_ script: String) async throws -> Double {
            let value = try await view.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
            return try XCTUnwrap(value as? NSNumber).doubleValue
        }
        /// The 30-pixel line in native points, and the widest layout in native points.
        func geometry() async throws -> (line: Double, width: Double) {
            let cssScale = view.bounds.width / CGFloat(try await number("visualViewport.width"))
            let line = try await number("document.getElementById('line').getBoundingClientRect().height")
            let width = try await number("document.documentElement.scrollWidth")
            return (line * cssScale, max(width * cssScale, view.scrollView.contentSize.width))
        }
        /// Waits for the settled layout: the first commit can precede the viewport's width.
        func settled(line points: Double) async throws -> (line: Double, width: Double) {
            let deadline = ContinuousClock.now + .seconds(30)
            var current = try await geometry()
            while abs(current.line - points) > 1 || current.width > view.bounds.width + 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                current = try await geometry()
            }
            XCTAssertEqual(current.line, points, accuracy: 1, "Text must follow the text-size scale")
            return current
        }
        let large = try await settled(line: 30 * 1.83)
        XCTAssertLessThanOrEqual(large.width, view.bounds.width + 1,
            "Content laid out \(large.width) points wide in a \(view.bounds.width)-point view")

        host.rootView = renderer(1.3)
        let changed = try await settled(line: 30 * 1.3)
        XCTAssertLessThanOrEqual(changed.width, view.bounds.width + 1, "A live text-size change must also reflow")
    }
}

@MainActor private final class SVGAttackProbe: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKURLSchemeHandler {
    var finished = false, scripts = 0, resources = 0
    /// Why the main navigation ended without finishing, so a failed load is not reported as a slow one.
    var failure: String?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failure = "navigation failed: \(error)" }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failure = "provisional navigation failed: \(error)"
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failure = "the WebContent process ended" }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { scripts += 1 }
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        resources += 1
        urlSchemeTask.didFailWithError(NSError(domain: "OwnedSVGResourceProbe", code: 1))
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
#endif
