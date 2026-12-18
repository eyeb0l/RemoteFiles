#if os(iOS)
import XCTest
import SwiftUI
import UIKit
import PDFKit
import RemoteFilesCore
@testable import RemoteFilesUI

@MainActor @Observable private final class PDFFixtureState {
    var document: PDFDocument
    var restoration: SavedReadingPosition.Anchor?
    var page = 0
    var width: CGFloat?
    var opened: [URL] = []
    let position: DocumentReadingPosition
    init(document: PDFDocument, restoration: SavedReadingPosition.Anchor?, position: DocumentReadingPosition) {
        self.document = document; self.restoration = restoration; self.position = position
    }
}

private struct PDFFixture: View {
    @Bindable var state: PDFFixtureState
    var body: some View {
        PDFDocumentView(document: state.document, restoration: state.restoration,
                        readingPosition: state.position, onPageChange: { state.page = $0 })
            .frame(width: state.width)
            .environment(\.openURL, OpenURLAction { state.opened.append($0); return .handled })
    }
}

/// Holds a search open so replacement and late callbacks do not depend on PDFKit timing.
private final class SuspendedFindDocument: PDFDocument {
    private var running = false
    private(set) var cancellations = 0
    override var isFinding: Bool { running }
    override func beginFindString(_ string: String, withOptions options: NSString.CompareOptions) {
        running = true
    }
    override func cancelFindString() {
        cancellations += 1
        running = false
    }
}

@MainActor final class PDFReadingPositionTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    /// Letter-sized pages, each labelled so a failure screenshot identifies the page.
    private func writePDF(pages: Int, label: String = "Page", to url: URL) throws {
        let bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = UIGraphicsPDFRenderer(bounds: bounds).pdfData { context in
            for index in 0..<pages {
                context.beginPage()
                ("\(label) \(index + 1)" as NSString).draw(at: CGPoint(x: 72, y: 72),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 48)])
            }
        }
        try data.write(to: url)
    }
    private func views(_ root: UIView) -> [UIView] { [root] + root.subviews.flatMap(views) }
    private func pdfView(_ window: UIWindow) -> RestoringPDFView? { views(window).compactMap { $0 as? RestoringPDFView }.first }
    private func waitUntil(_ condition: () -> Bool, _ message: @autoclosure () -> String = "",
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for PDF state. " + message(), file: file, line: line)
    }
    private func host(_ state: PDFFixtureState) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: PDFFixture(state: state))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        return window
    }

    func testPDFLoadingParsesOffMainRejectsInvalidFilesAndDiscardsCancelledResults() async throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("report.pdf")
        try writePDF(pages: 2, to: file)
        let document = try await PDFLoader.load(file) { url in
            XCTAssertFalse(Thread.isMainThread)
            return PDFDocument(url: url)
        }
        XCTAssertEqual(document?.pageCount, 2)
        let damaged = directory.appendingPathComponent("damaged.pdf")
        try Data("not a PDF".utf8).write(to: damaged)
        let invalid = try await PDFLoader.load(damaged)
        XCTAssertNil(invalid)
        let empty = try await PDFLoader.load(file) { _ in PDFDocument() }
        XCTAssertNil(empty)

        let parsing = expectation(description: "PDF opened")
        let resume = DispatchSemaphore(value: 0)
        let request = Task {
            _ = try await PDFLoader.load(file) { url in
                let parsed = PDFDocument(url: url)
                parsing.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
                return parsed
            }
        }
        await fulfillment(of: [parsing], timeout: 5)
        request.cancel()
        resume.signal()
        do { try await request.value; XCTFail("A cancelled document cannot reach the reader") }
        catch is CancellationError {}
    }

    func testLockedDocumentDefersRestorationAndClearsEveryPasswordAttempt() async throws {
        let directory = try temporaryDirectory()
        let original = directory.appendingPathComponent("original.pdf")
        let protected = directory.appendingPathComponent("protected.pdf")
        try writePDF(pages: 7, to: original)
        let source = try XCTUnwrap(PDFDocument(url: original))
        XCTAssertTrue(source.write(to: protected, withOptions: [.ownerPasswordOption: "fixture-owner", .userPasswordOption: "fixture-reader"]))
        let loaded = try await PDFLoader.load(protected)
        let document = try XCTUnwrap(loaded)
        XCTAssertTrue(document.isLocked)
        let navigation = PDFNavigationState(), position = DocumentReadingPosition()
        position.pdfAnchor = .init(kind: "pdf-page", ordinal: 4)
        navigation.load(document, openingPage: 3, position: position)
        var actions = ReaderCommandActions(context: "locked")
        navigation.configure(&actions)
        XCTAssertNil(actions.find)
        XCTAssertNil(navigation.restoration)
        var input = "incorrect"
        XCTAssertFalse(navigation.unlock(password: &input))
        XCTAssertTrue(input.isEmpty)
        XCTAssertFalse(navigation.ready)
        XCTAssertEqual(position.pdfAnchor?.ordinal, 4)
        input = "fixture-reader"
        XCTAssertTrue(navigation.unlock(password: &input))
        XCTAssertTrue(input.isEmpty)
        XCTAssertTrue(navigation.ready)
        XCTAssertEqual(navigation.restoration?.ordinal, 2)
        XCTAssertEqual(position.pdfAnchor?.ordinal, 2)
        position.pdfAnchor = .init(kind: "pdf-page", ordinal: 5)
        navigation.load(document, openingPage: 3, position: position)
        XCTAssertEqual(navigation.restoration?.ordinal, 5, "The opening page is consumed only once")
    }

    func testLockedReaderClearsSecureFieldWhenSceneOrConnectionBackgrounds() async throws {
        let directory = try temporaryDirectory()
        let original = directory.appendingPathComponent("original.pdf")
        let protected = directory.appendingPathComponent("protected.pdf")
        try writePDF(pages: 2, to: original)
        let source = try XCTUnwrap(PDFDocument(url: original))
        XCTAssertTrue(source.write(to: protected, withOptions: [.ownerPasswordOption: "fixture-owner", .userPasswordOption: "fixture-reader"]))
        let navigation = PDFNavigationState()
        navigation.load(try XCTUnwrap(PDFDocument(url: protected)), position: nil)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }, window = UIWindow(windowScene: scene)
        func reader(_ phase: ScenePhase, foreground: Bool) -> some View {
            PDFReaderView(navigation: navigation, filename: "protected.pdf", readingPosition: nil,
                          foreground: foreground, confirmExternalLink: { _ in XCTFail("Locked document sent a link") })
                .environment(\.scenePhase, phase)
        }
        let host = UIHostingController(rootView: reader(.active, foreground: true))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func field() -> UITextField? { views(window).compactMap { $0 as? UITextField }.first { $0.isSecureTextEntry } }
        try await waitUntil({ field() != nil })
        let secure = try XCTUnwrap(field())
        XCTAssertNil(pdfView(window))
        for phase in [ScenePhase.background, .active] {
            secure.insertText("fixture")
            XCTAssertTrue(secure.hasText)
            host.rootView = reader(phase, foreground: phase == .background)
            try await waitUntil({ !secure.hasText })
            XCTAssertTrue(field() === secure)
            XCTAssertTrue(navigation.locked)
        }
    }

    func testPDFFindCommandsHighlightWrapClearAndCancel() async throws {
        let url = try temporaryDirectory().appendingPathComponent("find.pdf")
        try writePDF(pages: 8, label: "Café", to: url)
        let document = try XCTUnwrap(PDFDocument(url: url))
        let state = PDFFixtureState(document: document, restoration: nil, position: DocumentReadingPosition())
        let window = try host(state)
        try await waitUntil({ self.pdfView(window)?.isRestored == true })
        let view = try XCTUnwrap(pdfView(window)), navigation = PDFNavigationState()
        navigation.load(document, position: state.position)
        navigation.attach(view)
        var actions = ReaderCommandActions(context: "pdf")
        navigation.configure(&actions)
        XCTAssertNil(actions.headings)
        try XCTUnwrap(actions.find)()
        navigation.query = "absent"
        navigation.query = "CAFE"
        try await waitUntil({ !navigation.searching })
        XCTAssertEqual(navigation.status, "1 of 8")
        XCTAssertEqual(view.highlightedSelections?.count, 1)
        navigation.configure(&actions)
        try XCTUnwrap(actions.findPrevious)()
        XCTAssertEqual(navigation.selected, 7)
        XCTAssertTrue(view.currentSelection?.pages.first === document.page(at: 7))
        try XCTUnwrap(actions.findNext)()
        XCTAssertEqual(navigation.selected, 0)
        navigation.query = ""
        XCTAssertTrue(view.highlightedSelections?.isEmpty ?? true)
        XCTAssertNil(view.currentSelection)
        navigation.query = "absent"
        try await waitUntil({ !navigation.searching })
        XCTAssertEqual(navigation.status, "No results")
        navigation.query = "Café"
        try XCTUnwrap(actions.closeFind)()
        XCTAssertFalse(navigation.searching)
        XCTAssertFalse(navigation.isFinding)
        XCTAssertTrue(navigation.matches.isEmpty)
        XCTAssertNil(document.delegate)
    }

    func testReplacingAnActivePDFSearchIgnoresLateMatchesAndCompletion() async throws {
        let document = SuspendedFindDocument()
        document.insert(PDFPage(), at: 0)
        let navigation = PDFNavigationState()
        navigation.load(document, position: nil)
        navigation.startFind()
        navigation.query = "first"
        try await waitUntil({ document.isFinding })
        let previous = try XCTUnwrap(document.delegate)
        navigation.query = "second"
        XCTAssertEqual(document.cancellations, 1)
        XCTAssertNil(document.delegate)
        try await waitUntil({ document.isFinding })
        let current = try XCTUnwrap(document.delegate)
        previous.didMatchString?(PDFSelection(document: document))
        previous.documentDidEndDocumentFind?(Notification(name: .PDFDocumentDidEndFind, object: document))
        current.didMatchString?(PDFSelection(document: document))
        try await waitUntil({ !navigation.matches.isEmpty })
        XCTAssertEqual(navigation.matches.count, 1)
        XCTAssertTrue(navigation.searching)
        navigation.clear()
        XCTAssertEqual(document.cancellations, 2)
        XCTAssertNil(document.delegate)
        XCTAssertTrue(navigation.matches.isEmpty)
    }

    func testPDFSearchCapsResultsAndDetachesWhenReplaced() async throws {
        let url = try temporaryDirectory().appendingPathComponent("dense.pdf")
        try writePDF(pages: 90, label: "x x x x x x x", to: url)
        let document = try XCTUnwrap(PDFDocument(url: url)), navigation = PDFNavigationState()
        navigation.load(document, position: nil)
        navigation.startFind()
        navigation.query = "x"
        try await waitUntil({ !navigation.searching })
        XCTAssertEqual(navigation.status, "1 of 500+")
        XCTAssertEqual(navigation.matches.count, 500)
        XCTAssertNil(document.delegate)
        navigation.query = "x x"
        navigation.load(try XCTUnwrap(PDFDocument(url: url)), position: nil)
        XCTAssertFalse(navigation.searching)
        XCTAssertNil(document.delegate)
        XCTAssertTrue(navigation.matches.isEmpty)
    }

    func testOutlinePageJumpsAndExternalLinkConfirmation() async throws {
        let url = try temporaryDirectory().appendingPathComponent("outline.pdf")
        try writePDF(pages: 12, to: url)
        let document = try XCTUnwrap(PDFDocument(url: url)), navigation = PDFNavigationState()
        let root = PDFOutline(), chapter = PDFOutline(), section = PDFOutline()
        chapter.label = "Chapter"
        chapter.destination = PDFDestination(page: try XCTUnwrap(document.page(at: 2)), at: CGPoint(x: 0, y: 792))
        section.label = "Section"
        section.action = PDFActionGoTo(destination: PDFDestination(page: try XCTUnwrap(document.page(at: 6)), at: CGPoint(x: 0, y: 792)))
        chapter.insertChild(section, at: 0)
        root.insertChild(chapter, at: 0)
        root.insertChild(PDFOutline(), at: 1)
        document.outlineRoot = root
        let position = DocumentReadingPosition()
        navigation.load(document, position: position)
        XCTAssertEqual(navigation.outline.map(\.title), ["Chapter", "Section"])
        XCTAssertEqual(navigation.outline.map(\.level), [0, 1])
        XCTAssertEqual(navigation.outline.map(\.pageNumber), [3, 7])
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }, window = UIWindow(windowScene: scene)
        var confirmed: [URL] = [], opened: [URL] = []
        window.rootViewController = UIHostingController(rootView: PDFReaderView(navigation: navigation, filename: "outline.pdf",
            readingPosition: position, foreground: true, confirmExternalLink: { confirmed.append($0) })
            .environment(\.openURL, OpenURLAction { opened.append($0); return .handled }))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await waitUntil({ self.pdfView(window)?.isRestored == true })
        let view = try XCTUnwrap(pdfView(window))
        let http = try XCTUnwrap(URL(string: "http://example.com/")), https = try XCTUnwrap(URL(string: "https://example.com/"))
        for link in [http, https, URL(fileURLWithPath: "/private")] {
            view.delegate?.pdfViewWillClick?(onLink: view, with: link)
        }
        XCTAssertEqual(confirmed, [http])
        XCTAssertEqual(opened, [https])
        for invalid in ["", "0", "-1", "13", "abc"] { XCTAssertNil(PDFPageBadge.pageIndex(invalid, count: 12)) }
        XCTAssertEqual(PDFPageBadge.pageIndex("12", count: 12), 11)
        navigation.jump(to: try XCTUnwrap(PDFPageBadge.pageIndex("4", count: 12)))
        try await waitUntil({ view.currentPage === document.page(at: 3) })
        XCTAssertEqual(navigation.page, 3)
        XCTAssertEqual(position.pdfAnchor?.ordinal, 3)
        var commands = ReaderCommandActions(context: "pdf")
        navigation.configure(&commands)
        try XCTUnwrap(commands.headings)()
        XCTAssertTrue(navigation.outlinePresented)
        navigation.jump(to: try XCTUnwrap(navigation.outline.last))
        XCTAssertFalse(navigation.outlinePresented)
        try await waitUntil({ view.currentPage === document.page(at: 6) && position.pdfAnchor?.ordinal == 6 })
        XCTAssertEqual(navigation.page, 6)
    }

    func testSavedPageRestoresAfterLayoutAndLaterScrollIsPersisted() async throws {
        let directory = try temporaryDirectory()
        let pdfURL = directory.appendingPathComponent("report.pdf"), store = directory.appendingPathComponent("positions.json")
        try writePDF(pages: 6, to: pdfURL)
        let id = UUID(), saved = SavedReadingPosition.Anchor(kind: "pdf-page", ordinal: 3, fraction: 0.5)

        let first = DocumentReadingPosition()
        let prepared = await first.preparePDF(fileURL: pdfURL, store: ReadingPositionStore(fileURL: store), connectionID: id, path: "/report.pdf")
        XCTAssertTrue(prepared)
        XCTAssertNil(first.pdfAnchor, "A PDF without history opens at the top")
        let state = PDFFixtureState(document: try XCTUnwrap(PDFDocument(url: pdfURL)), restoration: saved, position: first)
        first.pdfAnchor = saved
        let window = try host(state)
        try await waitUntil({ self.pdfView(window)?.isRestored == true })
        let view = try XCTUnwrap(pdfView(window))
        let restored = try XCTUnwrap(view.readingAnchor())
        XCTAssertEqual(restored.ordinal, 3, "\(restored)")
        XCTAssertEqual(restored.fraction, 0.5, accuracy: 0.05, "\(restored)")
        // The indicator shows the page PDFKit calls current, and PDFKit has two answers here. Going
        // to a destination makes its page current: page 4. Within 200 ms, with no scroll, PDFKit
        // changes that to page 5, which fills more of the screen: the restored position leaves only
        // the lower half of page 4 at the top. This line can run on either side of that change, so
        // the indicator is held to PDFKit's answer and to having left the first layout's page 1
        // (docs/CI_HISTORY.md, 18 December 2026).
        let current = try XCTUnwrap(view.currentPage.map { state.document.index(for: $0) })
        XCTAssertEqual(state.page, current, "The page indicator follows PDFKit's current page after restoration")
        XCTAssertTrue(state.page == 3 || state.page == 4, "The page indicator left the first layout's page for the restored one: \(state.page)")

        // A user scroll back to page 2 is captured when the reader flushes.
        view.restore(.init(kind: "pdf-page", ordinal: 1, fraction: 0.25))
        try await waitUntil({ view.readingAnchor()?.ordinal == 1 }, "\(String(describing: view.readingAnchor()))")
        await first.flush()
        XCTAssertEqual(first.pdfAnchor?.ordinal, 1)
        XCTAssertEqual(first.pdfAnchor?.fraction ?? -1, 0.25, accuracy: 0.05)

        let recreated = DocumentReadingPosition()
        await recreated.preparePDF(fileURL: pdfURL, store: ReadingPositionStore(fileURL: store), connectionID: id, path: "/report.pdf")
        XCTAssertEqual(recreated.pdfAnchor?.ordinal, 1, "History restores from disk for identical bytes")
        XCTAssertNil(recreated.htmlAnchor)
        XCTAssertNil(recreated.overflowGeometry.snapshot, "PDF anchors never reach the Markdown restorer")

        try writePDF(pages: 6, label: "Revised page", to: pdfURL)
        await recreated.preparePDF(fileURL: pdfURL, store: ReadingPositionStore(fileURL: store), connectionID: id, path: "/report.pdf")
        XCTAssertNil(recreated.pdfAnchor, "Changed PDF bytes start at the top")
    }

    func testWidthChangesKeepTheReadingPositionInsteadOfTheOldOffset() async throws {
        let directory = try temporaryDirectory()
        let pdfURL = directory.appendingPathComponent("report.pdf")
        // Enough pages that the narrower layout can still scroll page 4 to the top.
        try writePDF(pages: 20, to: pdfURL)
        let position = DocumentReadingPosition(), saved = SavedReadingPosition.Anchor(kind: "pdf-page", ordinal: 3, fraction: 0.5)
        let state = PDFFixtureState(document: try XCTUnwrap(PDFDocument(url: pdfURL)), restoration: saved, position: position)
        let window = try host(state)
        try await waitUntil({ self.pdfView(window)?.isRestored == true })
        let view = try XCTUnwrap(pdfView(window))
        // Narrower, as in rotation or a smaller iPad window, then back to full width.
        for width in [window.bounds.width * 0.55, nil] {
            state.width = width
            try await waitUntil({ abs(view.bounds.width - (width ?? window.bounds.width)) < 1 && !view.isAdjustingLayout },
                                "width=\(view.bounds.width)")
            let anchor = try XCTUnwrap(view.readingAnchor())
            XCTAssertEqual(anchor.ordinal, 3, "\(String(describing: width)): \(anchor)")
            XCTAssertEqual(anchor.fraction, 0.5, accuracy: 0.05, "\(String(describing: width)): \(anchor)")
        }
        await position.flush()
        XCTAssertEqual(position.pdfAnchor?.ordinal, 3, "Transitional layouts are never saved")
        XCTAssertEqual(position.pdfAnchor?.fraction ?? -1, 0.5, accuracy: 0.05)
    }

    func testInitialLayoutDoesNotReplaceSavedPositionBeforeRestoration() async throws {
        let directory = try temporaryDirectory()
        let pdfURL = directory.appendingPathComponent("report.pdf")
        try writePDF(pages: 4, to: pdfURL)
        let position = DocumentReadingPosition(), saved = SavedReadingPosition.Anchor(kind: "pdf-page", ordinal: 2)
        position.pdfAnchor = saved
        let state = PDFFixtureState(document: try XCTUnwrap(PDFDocument(url: pdfURL)), restoration: saved, position: position)
        let window = try host(state)
        // Capturing before the asynchronous restoration must not record page 1.
        position.capturePDFPosition?()
        XCTAssertEqual(position.pdfAnchor, saved)
        try await waitUntil({ self.pdfView(window)?.isRestored == true })
        position.capturePDFPosition?()
        XCTAssertEqual(position.pdfAnchor?.ordinal, 2)

        // Replacing the document restarts restoration for the new document.
        try writePDF(pages: 3, label: "Other", to: pdfURL)
        state.restoration = nil
        state.document = try XCTUnwrap(PDFDocument(url: pdfURL))
        try await waitUntil({ self.pdfView(window).map { $0.isRestored && $0.document === state.document } == true })
        XCTAssertEqual(pdfView(window)?.readingAnchor()?.ordinal, 0)
    }

    /// PDFKit hands a tapped link to its delegate and opens the URL itself only when there is none.
    /// A touch cannot be synthesised here, so this drives the delegate PDFKit would call.
    func testLinkTapsOpenOnlyWebAddresses() async throws {
        let directory = try temporaryDirectory()
        let pdfURL = directory.appendingPathComponent("links.pdf")
        try writePDF(pages: 1, to: pdfURL)
        let state = PDFFixtureState(document: try XCTUnwrap(PDFDocument(url: pdfURL)), restoration: nil,
                                    position: DocumentReadingPosition())
        let window = try host(state)
        try await waitUntil({ self.pdfView(window)?.isRestored == true })
        let view = try XCTUnwrap(pdfView(window))
        let delegate = try XCTUnwrap(view.delegate, "Without a delegate PDFKit opens a link of any scheme")
        XCTAssertTrue(delegate.responds(to: #selector(PDFViewDelegate.pdfViewWillClick(onLink:with:))))

        for link in ["shortcuts://run-shortcut?name=Example", "tel:+15555550100", "mailto:someone@example.com",
                     "itms-services://?action=download-manifest&url=https://example.com/app.plist",
                     "file:///private/var/mobile", "javascript:alert(1)", "https://user:secret@example.com/",
                     "https:///no-host", "notes.txt"] {
            delegate.pdfViewWillClick?(onLink: view, with: try XCTUnwrap(URL(string: link), link))
        }
        XCTAssertEqual(state.opened, [], "Only web addresses may leave the reader")

        let allowed = try ["https://example.com/page?q=1#part", "HTTP://example.com/"].map { try XCTUnwrap(URL(string: $0)) }
        for url in allowed { delegate.pdfViewWillClick?(onLink: view, with: url) }
        XCTAssertEqual(state.opened, allowed)
    }

    func testSearchPageWinsOnceAndMissingPagesFallBack() {
        let saved = SavedReadingPosition.Anchor(kind: "pdf-page", ordinal: 4, fraction: 0.3)
        XCTAssertEqual(RemoteMediaView.pdfRestoration(openingPage: 2, saved: saved, pageCount: 6),
                       .init(kind: "pdf-page", ordinal: 1))
        XCTAssertEqual(RemoteMediaView.pdfRestoration(openingPage: nil, saved: saved, pageCount: 6), saved)
        XCTAssertEqual(RemoteMediaView.pdfRestoration(openingPage: 9, saved: saved, pageCount: 6), saved,
                       "A stale result page beyond the current document falls back to history")
        XCTAssertNil(RemoteMediaView.pdfRestoration(openingPage: nil, saved: saved, pageCount: 4),
                     "Saved pages beyond a shorter document open at the top")
        XCTAssertNil(RemoteMediaView.pdfRestoration(openingPage: nil, saved: .init(kind: "prose", ordinal: 1), pageCount: 6))
    }

    func testDemoPDFReadingDoesNotCreatePersistentHistory() async throws {
        let directory = try temporaryDirectory()
        let pdfURL = directory.appendingPathComponent("sample.pdf")
        try writePDF(pages: 2, to: pdfURL)
        let model = try AppModel(directory: directory)
        await model.setDemo(true)
        let profile = try XCTUnwrap(model.metadata.connections.first)
        let position = DocumentReadingPosition()
        let prepared = await model.preparePDFReadingPosition(position, fileURL: pdfURL, profile: profile, path: "/Projects/sample.pdf")
        XCTAssertTrue(prepared)
        position.pdfAnchor = .init(kind: "pdf-page", ordinal: 1)
        await position.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("reading-positions-v1.json").path))
    }
}
#endif
