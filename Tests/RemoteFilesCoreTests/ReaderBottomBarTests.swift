#if os(iOS)
import XCTest
import SwiftUI
import UIKit
import WebKit
@testable import RemoteFilesUI
@testable import RemoteFilesCore

@MainActor @Observable private final class BottomBarProbe {
    /// Stands for any reader state that isn't the reading mode, such as `loading` or `loadedAt`.
    var revision = 0
    var rendered = -1
    var source = false
}

/// Reports each SwiftUI update pass that has reached UIKit.
private struct RevisionMarker: UIViewRepresentable {
    let revision: Int
    let probe: BottomBarProbe
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ view: UIView, context: Context) {
        let revision = revision
        Task { @MainActor in probe.rendered = revision }
    }
}

private extension EnvironmentValues {
    @Entry var readerRevision = 0
}

/// Like the reader, the mode is view state, other state re-evaluates the body that owns the bar,
/// and the bar's actions capture that view, so each evaluation makes a bar SwiftUI sees as new.
/// The changing environment value updates the control however the bar is composed.
private struct BottomBarFixture: View {
    let probe: BottomBarProbe
    @State private var source = false
    @State private var finds = 0
    var body: some View {
        NavigationStack {
            Text("Revision \(probe.revision)")
                .background { RevisionMarker(revision: probe.revision, probe: probe) }
                .toolbar {
                    ReaderBottomBar(findTitle: "Find in Document", find: { finds += 1 }, headings: { finds += 1 }, source: $source)
                }
                .environment(\.readerRevision, probe.revision)
        }
        .onChange(of: source) { _, value in probe.source = value }
    }
}

@MainActor final class ReaderBottomBarTests: XCTestCase {
    private func modes(in window: UIWindow) -> UISegmentedControl? {
        window.views(UISegmentedControl.self).first { $0.numberOfSegments == 2 && $0.window === window }
    }

    /// UIKit changes a segmented control's selection when the touch ends, and sends its action only
    /// after the next Core Animation commit. A reader update in between must not put the old mode
    /// back; see "Source-mode tap" in docs/CI_HISTORY.md.
    func testReaderUpdateBeforeThePendingActionKeepsTheChosenReadingMode() async throws {
        let probe = BottomBarProbe()
        let window = try TestWindow.show(BottomBarFixture(probe: probe))
        defer { window.close() }
        try await waitUntil("the reading-mode control") { modes(in: window)?.selectedSegmentIndex == 0 && probe.rendered == 0 }
        let control = try XCTUnwrap(modes(in: window))
        XCTAssertEqual(control.titleForSegment(at: 1), "Source")

        for round in 1...3 {
            let chosen = round % 2, before = probe.revision
            control.selectedSegmentIndex = chosen
            probe.revision += 1
            try await waitUntil("the reader update to reach UIKit") { probe.rendered == before + 1 }
            // The bar's own hosting view may update a turn after the content's.
            try await Task.sleep(for: .milliseconds(100))
            control.sendActions(for: .valueChanged)
            try await waitUntil("reading mode \(chosen) in round \(round), control at \(control.selectedSegmentIndex)") {
                probe.source == (chosen == 1) && control.selectedSegmentIndex == chosen
            }
        }
    }

    /// The source, HTML and rich Markdown readers run under the bar to the bottom edge. Their own
    /// UIKit safe area leaves out SwiftUI's bottom bar, so without the full inset the end of a
    /// document stayed behind the bar however far it was scrolled.
    func testDocumentEndsScrollClearOfTheBottomBar() async throws {
        let lines = (1...200).map { "Line \($0)" }
        let documents: [(name: String, text: String, scrollView: (UIView) -> UIScrollView?)] = [
            ("source.txt", lines.joined(separator: "\n"), { $0 as? SourceTextView }),
            ("page.html", "<!doctype html><p>" + lines.joined(separator: "<br>") + "</p>", { ($0 as? WKWebView)?.scrollView }),
            ("rich.md", "Inline math: $x^2$.\n\n" + lines.joined(separator: "\n\n"), { ($0 as? WKWebView)?.scrollView }),
        ]
        for document in documents {
            let model = try AppModel(directory: temporaryURL(), fileService: FixedFileService(text: document.text))
            let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "fixture", identityID: UUID(), startingDirectory: "/")
            model.metadata.connections = [profile]
            let entry = RemoteEntry(name: document.name, path: "/" + document.name, kind: .file)
            let probe = BottomEdgeProbe()
            let window = try TestWindow.show(NavigationStack {
                ZStack {
                    // Fills only what the bar and home indicator leave uncovered.
                    Color.clear.onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { probe.uncoveredMaxY = $0 }
                    ReaderView(model: model, profile: profile, entry: entry)
                }
            })
            defer { window.close() }
            func scroll() -> UIScrollView? {
                window.subtree.lazy.compactMap(document.scrollView).first { $0.window === window }
            }
            try await waitUntil("the \(document.name) reader") { scroll() != nil && probe.uncoveredMaxY > 0 }
            let view = try XCTUnwrap(scroll())
            // Where the content ends when scrolled as far as it goes.
            func contentEnd() -> CGFloat { view.convert(view.bounds, to: nil).maxY - view.adjustedContentInset.bottom }
            try await waitUntil("the end of \(document.name) above the bar") { abs(contentEnd() - probe.uncoveredMaxY) < 1 }
            // The reader still runs under the bar, which covers more than its UIKit safe area.
            let reader = view.superview as? WKWebView ?? view
            XCTAssertEqual(view.convert(view.bounds, to: nil).maxY, window.bounds.maxY, accuracy: 1, document.name)
            XCTAssertGreaterThan(window.bounds.maxY - probe.uncoveredMaxY, reader.safeAreaInsets.bottom + 20, document.name)
        }
    }

    func testAModeChangedElsewhereStillMovesTheControl() async throws {
        let state = ModeState()
        let window = try TestWindow.show(NavigationStack {
            ExternalModeFixture(state: state)
        })
        defer { window.close() }
        try await waitUntil("the reading-mode control") { modes(in: window)?.selectedSegmentIndex == 0 }
        // The keyboard shortcut, Find in an HTML document and a heading link all set the mode.
        state.source = true
        try await waitUntil("Source selected by the model") { modes(in: window)?.selectedSegmentIndex == 1 }
        state.source = false
        try await waitUntil("Rendered selected by the model") { modes(in: window)?.selectedSegmentIndex == 0 }
    }
}

@MainActor @Observable private final class BottomEdgeProbe { var uncoveredMaxY: CGFloat = 0 }
private struct FixedFileService: FakeFileService {
    let text: String
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { Data(text.utf8) }
}

@MainActor @Observable private final class ModeState { var source = false }
private struct ExternalModeFixture: View {
    @Bindable var state: ModeState
    var body: some View {
        Text("Document")
            .toolbar { ReaderBottomBar(findTitle: "Find in Document", find: {}, headings: nil, source: $state.source) }
    }
}
#endif

#if os(iOS)
@MainActor final class ReaderAndFileInfoHostedTests: XCTestCase {
    private let profile = ConnectionProfile(name: "sensitive-label", host: "203.0.113.5", username: "private-account",
                                            authMethod: .password, startingDirectory: "/sensitive-path")
    private let service = DemoRemoteFileService(delayNanoseconds: 0)

    private func makeModel(using replacement: (any RemoteFileService)? = nil) throws -> AppModel {
        let model = try AppModel(directory: temporaryURL(), fileService: replacement ?? service)
        model.metadata.connections = [profile]
        model.markConnected(profile.id)
        // As in PlaybackTests, request SwiftUI's automation tree only for this hosted test.
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
            ?? dlopen((ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] ?? "") + "/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let get = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
        let set = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled")), to: (@convention(c) (Int32) -> Void).self)
        let before = get()
        set(1)
        addTeardownBlock { set(before) }
        return model
    }

    private func elements(in window: UIWindow) -> [NSObject] {
        var visited = Set<ObjectIdentifier>()
        func walk(_ object: NSObject, _ depth: Int) -> [NSObject] {
            guard depth < 50, visited.insert(ObjectIdentifier(object)).inserted else { return [] }
            var children = (object.accessibilityElements ?? []).compactMap { $0 as? NSObject }
            let count = object.accessibilityElementCount()
            if children.isEmpty, count > 0, count < 500 {
                children = (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject }
            }
            if let view = object as? UIView { children += view.subviews }
            return [object] + children.flatMap { walk($0, depth + 1) }
        }
        return walk(window, 0)
    }

    private func element(_ label: String, in window: UIWindow) async throws -> NSObject {
        var found: NSObject?
        try await waitUntil("Missing \(label) among \(elements(in: window).compactMap(\.accessibilityLabel))", within: .seconds(15)) {
            found = self.elements(in: window).first { $0.accessibilityLabel == label && !$0.accessibilityTraits.contains(.notEnabled) }
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    private func press(_ label: String, in window: UIWindow) async throws {
        let control = try await element(label, in: window)
        XCTAssertTrue(control.accessibilityActivate(), label)
    }

    // Keep focus observation on a sibling. Rebuilding the view that publishes
    // the scene value from its own updates creates a SwiftUI focus feedback loop.
    private struct CommandObserver: View {
        let observe: (ReaderCommandActions?) -> Void
        @FocusedValue(\.readerCommands) private var actions
        var body: some View {
            Color.clear.onChange(of: actions, initial: true) { _, value in observe(value) }
        }
    }

    func testManualUTF8FallbackDisablesToolbarAndKeyboardEditing() async throws {
        let model = try makeModel()
        for suffix in ["service", "custom"] {
            let path = "/Projects/" + UUID().uuidString + "." + suffix
            _ = try await service.saveFile(profile: profile, path: path, contents: Data("hello".utf8), expecting: .absent, limit: 5)
            let entry = try await service.resolveEntry(profile: profile, path: path)
            model.routes = [.file(profile.id, entry)]
            var commands: ReaderCommandActions?
            let window = try TestWindow.show(NavigationStack {
                ReaderView(model: model, profile: profile, entry: entry)
            }.background { CommandObserver { commands = $0 } })
            defer { window.close() }
            if suffix == "custom" { try await press("Open as Text", in: window) }
            try await waitUntil("Reader text for \(suffix)") {
                window.views(SourceTextView.self).contains { $0.text == "hello" }
            }
            try await waitUntil("Reader commands for \(suffix)", within: .seconds(15)) {
                commands?.find != nil && commands?.context.contains(path) == true
            }
            if suffix == "custom" {
                _ = try await element("Open as Text is read-only. Editing requires a supported text file.", in: window)
            } else {
                _ = try await element("Edit", in: window)
            }
            XCTAssertEqual(commands?.edit != nil, suffix == "service")
            XCTAssertEqual(elements(in: window).contains { $0.accessibilityLabel == "Edit" }, suffix == "service")
            _ = try await service.deleteItems(profile: profile, items: [.init(path: path, kind: .file)]) { _ in }
        }
    }

    func testOpenAsTextThenChooseLegacyEncoding() async throws {
        let model = try makeModel()
        let path = "/Projects/" + UUID().uuidString + ".custom"
        _ = try await service.saveFile(profile: profile, path: path, contents: Data([99, 97, 102, 233]), expecting: .absent, limit: 4)
        let entry = try await service.resolveEntry(profile: profile, path: path)
        let window = try TestWindow.show(NavigationStack { ReaderView(model: model, profile: profile, entry: entry) })
        defer { window.close() }
        try await press("Open as Text", in: window)
        try await press("Open with Encoding…", in: window)
        try await press("Windows-1252", in: window)
        try await waitUntil("decoded text", within: .seconds(15)) {
            window.views(SourceTextView.self).contains { $0.text == "café" }
        }
        _ = try await element("Windows-1252 · Read-only. Editing requires UTF-8.", in: window)
        XCTAssertFalse(elements(in: window).contains { $0.accessibilityLabel == "Edit" })
        XCTAssertNil(model.cachedDocument(profile.id, path: path))
        _ = try await service.deleteItems(profile: profile, items: [.init(path: path, kind: .file)]) { _ in }
    }

    func testGetInfoChmodOnlyChangesModeOnSave() async throws {
        XCTAssertEqual(FileInfoView.modeDescription(0o644), "rw-r--r-- (0644)")
        XCTAssertEqual(FileInfoView.modeDescription(0o7754), "rwsr-sr-T (7754)")
        let model = try makeModel()
        let path = "/Projects/" + UUID().uuidString + ".txt"
        _ = try await service.saveFile(profile: profile, path: path, contents: Data(), expecting: .absent, limit: 1)
        let entry = try await service.resolveEntry(profile: profile, path: path)
        let window = try TestWindow.show(FileInfoView(model: model, profile: profile, entry: entry))
        defer { window.close() }
        try await press("Change Permissions (chmod)", in: window)
        try await press("Owner Execute", in: window)
        _ = try await element("rwxr--r-- (0744)", in: window)
        let before = try await service.resolveEntry(profile: profile, path: path)
        XCTAssertEqual(before.permissions, 0o644)
        try await press("Save", in: window)
        try await waitUntil("saved permissions", within: .seconds(15)) {
            try await self.service.resolveEntry(profile: self.profile, path: path).permissions == 0o744
        }
        _ = try await service.deleteItems(profile: profile, items: [.init(path: path, kind: .file)]) { _ in }
    }

    private struct MismatchedModeService: FakeFileService, RemotePermissionChanging {
        let entry = RemoteEntry(name: "test", path: "/test", kind: .file, permissions: 0o4644)
        func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { entry }
        func setPermissions(profile: ConnectionProfile, entry: RemoteEntry, permissions: UInt32) async throws {
            throw PermissionVerificationError(expected: permissions, actual: permissions & 0o777)
        }
        func deleteItems(profile: ConnectionProfile, items: [RemoteDeleteItem],
                         progress: @escaping RemoteDeleteProgressHandler) async throws -> RemoteDeleteOutcome {
            throw RemoteFileError.unsupportedFile
        }
        func moveItems(profile: ConnectionProfile, moves: [RemoteMove]) async throws -> [RemoteMoveResult] {
            throw RemoteFileError.unsupportedFile
        }
    }

    func testGetInfoShowsTheReportedModeWhenSpecialBitsWereDropped() async throws {
        let manager = MismatchedModeService()
        let model = try makeModel(using: manager)
        let window = try TestWindow.show(FileInfoView(model: model, profile: profile, entry: manager.entry))
        defer { window.close() }
        try await press("Change Permissions (chmod)", in: window)
        try await press("Owner Execute", in: window)
        try await press("Save", in: window)
        let error = PermissionVerificationError(expected: 0o4744, actual: 0o744)
        _ = try await element(error.localizedDescription, in: window)
        _ = try await element("rwxr--r-- (0744)", in: window)
        XCTAssertFalse(elements(in: window).contains { $0.accessibilityLabel == "Save" })
    }

    func testSettingsHelpAndRedactedExpiringDiagnostics() async throws {
        let model = try makeModel()
        model.handle(RemoteFileError.operationFailed("secret password, PIN, key and /private/path"), profile: profile)
        let window = try TestWindow.show(NavigationStack { SettingsView(model: model) })
        defer { window.close() }
        try await press("Help & Diagnostics", in: window)
        _ = try await element("Copy Diagnostics", in: window)
        let help = HelpAndDiagnosticsView(model: model, version: "1.2 (3)")
        let clipboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: clipboard.name) }
        help.copyDiagnostics(to: clipboard)
        let report = try XCTUnwrap(clipboard.string)
        XCTAssertTrue(report.contains("RemoteFiles 1.2 (3)"))
        XCTAssertTrue(report.contains("iOS "))
        XCTAssertTrue(report.contains("Connections: 1"))
        XCTAssertTrue(report.contains("Password: 1"))
        XCTAssertTrue(report.contains("Last error: File operation"))
        for secret in [profile.name, profile.host, profile.username, profile.startingDirectory, "secret", "PIN", "/private/path"] {
            XCTAssertFalse(report.contains(secret))
        }
        XCTAssertEqual(SourceClipboard.lifetime, 600)
        help.copyDiagnostics(to: clipboard, now: Date().addingTimeInterval(-605))
        XCTAssertFalse(clipboard.hasStrings)
    }
}
#endif
