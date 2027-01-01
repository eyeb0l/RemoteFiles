#if os(iOS)
import XCTest
import UIKit
import SwiftUI
@testable import RemoteFilesCore
@testable import RemoteFilesUI

/// Path lookups always see A. The opened handle can have different metadata.
private struct SnapshotReadFixture: FakeFileService {
    let file: RemoteEntry
    let opened: RemoteFileVersion?
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.invalidPath }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { file }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.invalidPath }
    func readSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int) async throws -> Data {
        Data("other".utf8)
    }
    func readVersionedSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int)
        async throws -> (data: Data, version: RemoteFileVersion?) {
        guard canonicalRoot == "/docs" else { throw RemoteDocumentLinkError.outsideConnection }
        return (Data("other".utf8), opened)
    }
}

@MainActor final class DocumentEditorTests: XCTestCase {
    func testComparisonRequiresTheVersionOfTheOpenedFileButALogMayGrow() async throws {
        let profile = ConnectionProfile(name: "Demo", host: "demo.invalid", username: "demo", identityID: UUID(), startingDirectory: "/")
        let file = RemoteEntry(name: "app.log", path: "/docs/app.log", kind: .file, size: 5, modifiedAt: Date(timeIntervalSince1970: 120))
        for version in [RemoteFileVersion(size: 5, modifiedAt: Date(timeIntervalSince1970: 121)), nil] {
            let service = CoalescingFileService(base: SnapshotReadFixture(file: file, opened: version))
            do {
                _ = try await EditorLines.comparison(service: service, profile: profile, entry: file, draft: "draft")
                XCTFail("Replacement must not be offered for an unverified comparison")
            } catch RemoteFileError.operationFailed {
                XCTAssertFalse(SFTPRemoteFileService.isTransportFailure(RemoteFileError.operationFailed("changed")))
            }
            // A log is written to while it is read. The bytes checked are still the bytes shown.
            let log = try await LogWindow.read(service: service, profile: profile, entry: file)
            XCTAssertEqual(log.tail(200).text, "other")
        }
        let expected = try XCTUnwrap(RemoteFileVersion(size: file.size, modifiedAt: file.modifiedAt))
        let service = CoalescingFileService(base: SnapshotReadFixture(file: file, opened: expected))
        let comparison = try await EditorLines.comparison(service: service, profile: profile, entry: file, draft: "draft")
        XCTAssertEqual(comparison.version, expected)
        XCTAssertEqual(comparison.text, "other")
        XCTAssertEqual(comparison.format.data(for: comparison.text), comparison.bytes)
        XCTAssertEqual(comparison.lines, ["− 1  other", "+ 1  draft"])
    }

    func testLastLinesAreOfferedOnlyForALogThatCanBeChecked() {
        func log(_ size: UInt64?, name: String = "app.log") -> RemoteEntry { .init(name: name, path: "/docs/" + name, kind: .file, size: size) }
        XCTAssertTrue(LogWindow.canRead(log(UInt64(LogWindow.limit))))
        XCTAssertTrue(LogWindow.canRead(log(nil)))
        XCTAssertFalse(LogWindow.canRead(log(UInt64(LogWindow.limit) + 1)), "It would only be refused after the tap")
        XCTAssertFalse(LogWindow.canRead(log(5, name: "notes.md")))
    }

    func testLogsChooseLinesOnlyAfterCheckingTheWholeSnapshot() throws {
        let lines = (1...400).map(String.init).joined(separator: "\r\n") + "\r\n"
        let window = try LogWindow(Data(lines.utf8))
        XCTAssertTrue(window.tail(200).text.hasPrefix("201\r\n"))
        XCTAssertTrue(window.tail(200).earlier)
        XCTAssertEqual(window.tail(400).text, lines)
        let fragment = String(repeating: "A", count: 64) + "\n" + SyntheticKey.end("RSA") + "\n"
        XCTAssertThrowsError(try LogWindow(Data((fragment + lines).utf8)))
        let rotated = String(repeating: "\n", count: 300) + String(repeating: "A", count: 64) + "\n"
        XCTAssertThrowsError(try LogWindow(Data((rotated + lines).utf8)))
        let partialLine = "aQ=\r\n" + String(repeating: "A", count: 64) + "\n"
        XCTAssertThrowsError(try LogWindow(Data((partialLine + lines).utf8)))
        for indentation in [" \t ", String(repeating: " ", count: 300), "\u{00a0}"] {
            let continuation = "aQ=\r\n" + indentation + String(repeating: "A", count: 64) + "\n"
            XCTAssertThrowsError(try LogWindow(Data((continuation + lines).utf8)))
        }
        for group in ["AQID", "AQIDBAUGBwgJ"] {
            let wrapped = String(repeating: "  \(group)\n", count: 8)
            XCTAssertThrowsError(try LogWindow(Data((wrapped + lines).utf8)))
        }
        let ordinary = "start\r\n\t  worker 3: sent 64 bytes\n  job complete\n"
        XCTAssertEqual(try LogWindow(Data(ordinary.utf8)).tail(200).text, ordinary)
        XCTAssertThrowsError(try LogWindow(Data((SyntheticKey.begin("RSA") + "\n" + fragment).utf8)))
        // Rotation cut the file inside the opening line, and the closing one isn't written yet.
        XCTAssertThrowsError(try LogWindow(Data(("PRIVATE KEY-----\nQUJD REVG\n" + lines).utf8)))
        XCTAssertThrowsError(try LogWindow(Data(#"{"body":"-----BEGIN PRIVATE KEY-----\nQUJD"}"#.utf8)))
        let mentions = "sshd: loaded private key /etc/ssh/host\n---- restart ----\nno secret key configured\n"
        XCTAssertEqual(try LogWindow(Data(mentions.utf8)).tail(200).text, mentions)
        XCTAssertThrowsError(try LogWindow(Data(repeating: 65, count: LogWindow.limit + 1)))
    }

    func testEditorNavigationComparisonAndDisplaySafety() throws {
        XCTAssertEqual(EditorLines.starts(in: "🦊\r\none\n"), [0, 4, 8])
        let (_, view, _) = try editor("one\ntwo\nthree")
        view.configure(numbers: true, wrap: false)
        view.go(to: 3)
        XCTAssertEqual(view.selectedRange.location, 8)
        XCTAssertEqual(EditorLines.changes(server: "a\nold\nz", draft: "a\nnew\nz"), ["− 2  old", "+ 2  new"])
        let large = EditorLines.changes(server: "start", draft: String(repeating: "changed\n", count: 1_001))
        XCTAssertEqual(large.count, 501)
        XCTAssertEqual(large.last, "Showing only the first 500 changed lines.")
        let secret = SyntheticKey.begin("RSA") + "\n" + String(repeating: "A", count: 96) + "\n" + SyntheticKey.end("RSA")
        XCTAssertThrowsError(try EditorLines.safeText(Data(SyntheticKey.pem().utf8), filename: "draft.txt"))
        XCTAssertThrowsError(try EditorLines.safeText(Data(("a\n" + secret).utf8), filename: "draft.txt"))
        // A key only just begun, too short for the reader to recognise.
        XCTAssertThrowsError(try EditorLines.safeText(Data(("a\n" + SyntheticKey.begin("RSA").lowercased() + "\nAAAA").utf8), filename: "draft.txt"))
        let guide = "# Keys\n\n| File | Use |\n|------|-----|\n| id_rsa | your private key |\n\n----\n\nNever share a secret key.\n"
        XCTAssertEqual(try EditorLines.safeText(Data(guide.utf8), filename: "guide.md"), guide)
    }
    private var windows: [UIWindow] = []
    /// A text view holds its delegate weakly, as the editor's representable holds its coordinator.
    private var coordinators: [EditorTextArea.Coordinator] = []
    override func tearDown() async throws {
        for window in windows { window.isHidden = true }
        windows = []; coordinators = []
    }

    /// An editor's text view on screen, with the delegate the editor gives it.
    private func editor(_ text: String, filename: String = "notes.txt", saved: String? = nil, opening: EditorOpeningPosition? = nil) throws
        -> (session: DocumentEditorSession, view: EditorTextView, coordinator: EditorTextArea.Coordinator) {
        let session = DocumentEditorSession(filename: filename, text: text, saved: saved)
        session.opening = opening
        let view = EditorTextView(session: session)
        let coordinator = EditorTextArea.Coordinator(session: session)
        view.delegate = coordinator
        coordinator.attach(view)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view.addSubview(view)
        view.frame = controller.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        windows.append(window); coordinators.append(coordinator)
        return (session, view, coordinator)
    }

    func testColdGoSeesStorageEditsBeforeTheFirstIndexOrDelegateNotification() async throws {
        let (session, view, _) = try editor(String(repeating: "a line\n", count: 1_000))
        view.textStorage.replaceCharacters(in: NSRange(location: 1, length: 1), with: "\n")
        XCTAssertEqual(session.generation, 0)
        view.go(to: 2)
        try await waitUntil { view.selectedRange.location == 2 }
        XCTAssertEqual(view.starts, EditorLines.starts(in: view.textStorage.string))
    }

    func testGutterKeepsItsIndexWhileTypingAndGoUsesTheLatestLineBreaks() async throws {
        let original = "🦊\r\nfirst\n" + String(repeating: "another line\n", count: 10_000)
        let (_, view, _) = try editor(original)
        view.go(to: 3)
        XCTAssertEqual(view.selectedRange.location, 0, "A cold large-file jump must yield to the main actor")
        try await waitUntil { view.selectedRange.location == 10 }
        view.configure(numbers: true, wrap: true)
        view.layoutIfNeeded()
        let before = view.starts, read = view.indexedCharacters
        view.textStorage.replaceCharacters(in: NSRange(location: 3, length: 0), with: "x")
        view.layoutIfNeeded()
        XCTAssertEqual(view.starts, before)
        XCTAssertTrue(view.subviews.compactMap { $0 as? UILabel }.contains { !$0.isHidden && $0.text == "1" })
        let split = EditorLines.starts(in: view.textStorage.string)
        try await waitUntil { view.starts == split }
        XCTAssertLessThanOrEqual(view.indexedCharacters - read, 3)
        view.textStorage.replaceCharacters(in: NSRange(location: 3, length: 1), with: "")
        view.go(to: 2)
        try await waitUntil { view.selectedRange.location == 4 }
        XCTAssertEqual(view.starts, before)
        view.textStorage.replaceCharacters(in: NSRange(location: 4, length: view.textStorage.length - 4), with: "a")
        view.layoutIfNeeded()
        try await waitUntil { view.starts == [0, 4] }
    }

    func testTheTextViewUsesTextKit2AndTheReadersSourceFont() throws {
        let (_, view, _) = try editor("let value = 1\n", filename: "a.swift")
        XCTAssertNotNil(view.textLayoutManager, "TextKit 1 lays out a whole document; the editor depends on TextKit 2's viewport")
        let font = try XCTUnwrap(view.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace))
        XCTAssertTrue(view.isFindInteractionEnabled)
        XCTAssertEqual(view.smartQuotesType, .no)
        XCTAssertEqual(view.smartDashesType, .no)
    }

    func testProseGetsTheKeyboardsHelpAndEverythingElseIsTakenAsTyped() throws {
        XCTAssertEqual(EditorTextKind(filename: "README.md"), .prose)
        XCTAssertEqual(EditorTextKind(filename: "Notes.TXT"), .prose)
        for name in ["nginx.conf", ".env", "Makefile", "data.json", "index.html", "a.swift", "notes"] {
            XCTAssertEqual(EditorTextKind(filename: name), .code, name)
        }
        let (_, prose, _) = try editor("text", filename: "a.md")
        XCTAssertEqual(prose.autocapitalizationType, .sentences)
        XCTAssertNotEqual(prose.autocorrectionType, .no)
        let (_, code, _) = try editor("text", filename: "config.yaml")
        XCTAssertEqual(code.autocapitalizationType, .none)
        XCTAssertEqual(code.autocorrectionType, .no)
        XCTAssertEqual(code.spellCheckingType, .no)
    }

    func testDisappearanceKeepsTheLatestTypingUnlessSavedOrDiscarded() throws {
        let (session, view, coordinator) = try editor("one")
        view.selectedRange = NSRange(location: 3, length: 0)
        view.insertText(" two")
        let sent = session.textForSaving()
        view.insertText(" three")
        EditorTextArea.dismantleUIView(view, coordinator: coordinator)
        XCTAssertTrue(session.needsDraft)
        XCTAssertEqual(session.text, "one two three")
        session.markSaved(sent)
        XCTAssertTrue(session.needsDraft, "A late save did not include the last typing")
        session.markSaved(session.text)
        XCTAssertFalse(session.needsDraft)
        let recovered = DocumentEditorSession(filename: "notes.txt", text: "recovered", saved: "original")
        XCTAssertTrue(recovered.needsDraft)
        recovered.discarded = true
        XCTAssertFalse(recovered.needsDraft)
    }

    func testConflictFollowUpWaitsUntilTheAlertActionReturns() async {
        var events = ["conflict"]
        await withCheckedContinuation { done in
            DocumentEditorView.afterConflict(in: nil) {
                events.append("present")
                done.resume()
            }
            events.append("returned")
        }
        XCTAssertEqual(events, ["conflict", "returned", "present"])
    }

    func testNewFileOnlyOpensAnEditorForAVerifiedEmptyVersionWithoutAnOlderDraft() throws {
        let version = try XCTUnwrap(RemoteFileVersion(size: 0, modifiedAt: .now))
        let outcome = NewFilePrompt.Outcome.created(path: "/srv/new.txt", version: version, hasDraft: false, revision: 2)
        XCTAssertEqual(try outcome.result.get().path, "/srv/new.txt")
        XCTAssertEqual(outcome.document?.version, version)
        XCTAssertEqual(outcome.document?.text, "")
        XCTAssertEqual(outcome.document?.focusOnOpen, true)
        XCTAssertNil(NewFilePrompt.Outcome.created(path: "/a", version: nil, hasDraft: false, revision: 2).document)
        XCTAssertNil(NewFilePrompt.Outcome.created(path: "/a", version: version, hasDraft: true, revision: 2).document)
        XCTAssertNil(NewFilePrompt.Outcome.created(path: "/a", version: .init(size: 1, modifiedAt: .now), hasDraft: false, revision: 2).document)
    }

    func testGutterTracksHorizontalScrollingAndCursorUsesComposedColumns() async throws {
        let (session, view, _) = try editor("first\n🦊e\u{301}" + String(repeating: "x", count: 600))
        view.configure(numbers: true, wrap: false)
        view.go(to: 2)
        view.selectedRange = NSRange(location: 10, length: 0)
        view.updateCursor()
        let format = TextFileFormat(data: Data("\u{FEFF}a\r\n".utf8))
        XCTAssertEqual(session.cursor.subtitle(format: format), "Line 2 : Col 3 · CRLF · BOM")
        view.setContentOffset(CGPoint(x: 100, y: 0), animated: false)
        view.layoutIfNeeded()
        XCTAssertGreaterThan(view.contentSize.width, view.bounds.width)
        XCTAssertLessThan(view.contentSize.width, 20_000)
        XCTAssertGreaterThan(view.bounds.minX, 0)
        XCTAssertEqual(view.gutter.frame.minX, view.bounds.minX)
        XCTAssertEqual(view.gutter.backgroundColor, .systemBackground)
        let number = try XCTUnwrap(view.subviews.compactMap { $0 as? UILabel }.first { !$0.isHidden })
        XCTAssertTrue(view.gutter.frame.contains(number.frame))
        // Jumping to the end of the unwrapped line must bring the caret into the viewport.
        let endLocation = view.textStorage.length
        view.selectedRange = NSRange(location: endLocation, length: 0)
        view.scrollRangeToVisible(view.selectedRange)
        view.layoutIfNeeded()
        let lineEnd = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: endLocation))
        let endCaret = view.caretRect(for: lineEnd)
        XCTAssertLessThanOrEqual(endCaret.maxX, view.bounds.maxX + 0.5)
        XCTAssertGreaterThanOrEqual(endCaret.minX, view.gutter.frame.maxX - 0.5)
        // Jumping back to column 0 must clear the pinned gutter rather than landing underneath it.
        view.go(to: 2)
        view.layoutIfNeeded()
        let lineStart = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: view.selectedRange.location))
        XCTAssertGreaterThanOrEqual(view.caretRect(for: lineStart).minX, view.gutter.frame.maxX - 0.5)
        let width = view.gutter.bounds.width
        view.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        try await waitUntil { view.layoutIfNeeded(); return view.gutter.bounds.width > width }
        view.configure(numbers: false, wrap: true)
        XCTAssertTrue(view.gutter.isHidden)
    }

    func testOfflineSearchMatchesTheExportedNameAsWellAsPathAndConnection() {
        let pin = OfflinePin(id: UUID(), connectionID: UUID(), connectionName: "Studio", routeKey: "", path: "/srv/real",
                             filename: "Alias.md", previewFilename: nil, byteCount: 1, savedAt: .now, blobID: UUID(), digest: "")
        for query in ["alias", "srv", "studio"] { XCTAssertTrue(OfflineFilesView.matches(pin, query: query)) }
        XCTAssertFalse(OfflineFilesView.matches(pin, query: "missing"))
    }

    func testNewFolderExplainsDuplicatesAndInvalidNamesBeforeSubmission() {
        let listing = FolderListing(.init(path: "/", entries: [.init(name: "café", path: "/café", kind: .directory)]))
        XCTAssertEqual(NewFolderPrompt.problem("café", in: listing), "That name is already in use.")
        XCTAssertNotNil(NewFolderPrompt.problem("bad/name", in: listing))
        XCTAssertNil(NewFolderPrompt.problem("cafe\u{301}", in: listing), "Server names are byte exact")
        XCTAssertNil(NewFolderPrompt.problem("new", in: listing))
    }

    func testUnsavedChangesAreTrackedThroughEditsUndoneAndSaved() throws {
        let (session, view, _) = try editor("one\n")
        XCTAssertFalse(session.isDirty)
        view.selectedRange = NSRange(location: 4, length: 0)
        view.insertText("two")
        XCTAssertTrue(session.isDirty, "typing must mark the document edited")
        XCTAssertEqual(session.text, "one\ntwo")
        // Back to what was opened: nothing to save.
        for _ in 0..<3 { view.deleteBackward() }
        XCTAssertFalse(session.isDirty)
        // Same length, different text.
        view.selectedRange = NSRange(location: 0, length: 1)
        view.insertText("O")
        XCTAssertTrue(session.isDirty)
        // What was saved becomes the new baseline; typing after it is unsaved again.
        session.markSaved(session.text)
        XCTAssertFalse(session.isDirty)
        view.insertText("!")
        XCTAssertTrue(session.isDirty)
    }

    /// Whether there is anything to save is worked out from the stretch edits have touched, not from the
    /// whole text. It has to agree with comparing the whole text, whatever the edits and wherever they fall.
    func testUnsavedChangesAgreeWithComparingTheWholeTextAfterAnyEdits() throws {
        var state: UInt64 = 0x9E3779B97F4A7C15
        func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(max(1, bound)))
        }
        var saved = "alpha\nbeta\ngamma\ndelta\n"
        let (session, view, _) = try editor(saved)
        for step in 0..<600 {
            let length = (view.text as NSString).length
            switch next(10) {
            case 0...3:
                view.selectedRange = NSRange(location: next(length + 1), length: 0)
                view.insertText(["a", "é", "\n", "xy", "東"][next(5)])
            case 4...6 where length > 0:
                let start = next(length)
                view.selectedRange = NSRange(location: start, length: min(1 + next(3), length - start))
                view.insertText("")
            case 7 where length > 0:
                // Typing over a selection, which keeps the length as often as not.
                view.selectedRange = NSRange(location: next(length), length: 1)
                view.insertText(["a", "b", "\n"][next(3)])
            case 8:
                // Back to the saved text in one edit, as Undo and Replace All can do.
                view.selectedRange = NSRange(location: 0, length: length)
                view.insertText(saved)
            default:
                saved = view.text
                session.markSaved(saved)
            }
            if session.isDirty != !sameBytes(view.text, saved) {
                return XCTFail("step \(step): \(view.text.debugDescription) against \(saved.debugDescription)")
            }
        }
    }

    func testTextTypedWhileASaveWasSentStillCountsAsUnsaved() throws {
        let (session, view, _) = try editor("saved text\n")
        view.selectedRange = NSRange(location: 0, length: 0)
        view.insertText("first ")
        let sent = session.text
        // More is typed, at the other end, before the server answers.
        view.selectedRange = NSRange(location: (view.text as NSString).length, length: 0)
        view.insertText("later")
        session.markSaved(sent)
        XCTAssertTrue(session.isDirty, "what was typed during the save is not on the server")
        for _ in 0..<5 { view.deleteBackward() }
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(DocumentEditorSession.agreement(of: "abcXdef", with: "abcYYdef").start, 3)
        XCTAssertEqual(DocumentEditorSession.agreement(of: "abcXdef", with: "abcYYdef").end, 3)
        XCTAssertEqual(DocumentEditorSession.agreement(of: "aaa", with: "aa").start, 2)
        XCTAssertEqual(DocumentEditorSession.agreement(of: "aaa", with: "aa").end, 0, "what the start has claimed is not counted again from the end")
    }

    func testRecoveredChangesOpenAsUnsaved() throws {
        let (session, view, _) = try editor("typed earlier\n", saved: "on the server\n")
        XCTAssertTrue(session.isDirty)
        XCTAssertEqual(view.text, "typed earlier\n")
        session.markSaved("typed earlier\n")
        XCTAssertFalse(session.isDirty)
    }

    func testReturnKeepsTheLinesIndentation() throws {
        typealias Coordinator = EditorTextArea.Coordinator
        XCTAssertEqual(Coordinator.indentation(before: 9, in: "    value" as NSString), "    ")
        XCTAssertEqual(Coordinator.indentation(before: 2, in: "    value" as NSString), "  ")
        XCTAssertEqual(Coordinator.indentation(before: 8, in: "a\n\t\tdeep" as NSString), "\t\t")
        XCTAssertEqual(Coordinator.indentation(before: 3, in: "abc" as NSString), "")
        XCTAssertEqual(Coordinator.indentation(before: 0, in: "" as NSString), "")
        XCTAssertEqual(Coordinator.indentation(before: 99, in: "short" as NSString), "")

        let (session, view, coordinator) = try editor("  - item")
        view.selectedRange = NSRange(location: 8, length: 0)
        // The keyboard asks before a Return goes in; the editor puts in the line and its indentation itself.
        XCTAssertFalse(coordinator.textView(view, shouldChangeTextIn: view.selectedRange, replacementText: "\n"))
        XCTAssertEqual(session.text, "  - item\n  ")
        XCTAssertTrue(coordinator.textView(view, shouldChangeTextIn: view.selectedRange, replacementText: "x"))
    }

    func testTheEditorOpensWhereTheReaderWas() async throws {
        let lines = (1...4_000).map { "line \($0) of a long file" }
        let text = lines.joined(separator: "\n")
        let character = (lines[..<2_500].joined(separator: "\n") as NSString).length + 1 // The start of line 2,501.
        let (_, view, _) = try editor(text, opening: .init(character: character, viewportY: 120))
        try await waitUntil { !view.isOpeningAtReadersPlace }
        let position = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: character))
        XCTAssertEqual(view.caretRect(for: position).minY - view.contentOffset.y, 120, accuracy: 2, "the line sits where it did in the reader")
        XCTAssertFalse(view.isFirstResponder, "opening somewhere brings up no keyboard")
        XCTAssertEqual(view.selectedRange.location, 0)
        // With nowhere to go it stays at the top.
        let (_, top, _) = try editor(text)
        XCTAssertFalse(top.isOpeningAtReadersPlace)
        XCTAssertLessThanOrEqual(top.contentOffset.y, 0)
    }

    func testColoursFollowTypingAndOnlyWhatChangedIsTouched() async throws {
        let source = "import Foundation\n// a comment\nlet value = \"text\"\n"
        let (_, view, coordinator) = try editor(source, filename: "a.swift")
        let highlighter = try XCTUnwrap(coordinator.highlighter)
        try await waitUntil { highlighter.applications == 1 }
        func colour(at location: Int) -> UIColor? { view.textStorage.attribute(.foregroundColor, at: location, effectiveRange: nil) as? UIColor }
        let keyword = try XCTUnwrap(colour(at: 0)), comment = try XCTUnwrap(colour(at: 20))
        XCTAssertNotEqual(keyword, UIColor.label)
        XCTAssertNotEqual(comment.cgColor, keyword.cgColor)

        // Asked again for the same text, nothing differs, so nothing is laid on.
        highlighter.schedule(after: .zero)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(highlighter.applications, 1)

        // Typing a new line of code colours it after the pause, and leaves the rest as it was.
        view.selectedRange = NSRange(location: (source as NSString).length, length: 0)
        view.insertText("let other = 2\n")
        try await waitUntil { highlighter.applications == 2 }
        XCTAssertEqual(colour(at: (source as NSString).length)?.cgColor, colour(at: 31)?.cgColor, "both are the keyword let")
        XCTAssertEqual(colour(at: 0)?.cgColor, keyword.cgColor)
        XCTAssertEqual(view.text, source + "let other = 2\n", "colouring never changes the text")
    }

    func testPlainTextAndOversizedFilesAreNotColoured() async throws {
        let (_, plain, plainCoordinator) = try editor("just words\n", filename: "notes.txt")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(plainCoordinator.highlighter?.applications, 0)
        XCTAssertEqual(plain.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .label)
        let large = String(repeating: "let value = 1\n", count: SourceHighlighting.byteLimit / 14 + 1)
        let (_, _, largeCoordinator) = try editor(large, filename: "a.swift")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(largeCoordinator.highlighter?.applications, 0)
    }

    /// Typing into the largest file the app opens stays well inside a frame per key: the work per
    /// keystroke must not grow with the document, so it is typed in turn with a file an eighth the size.
    func testTypingInALargeDocumentIsNotSlowedByItsSize() throws {
        let line = "The quick brown fox jumps over the lazy dog, again and again.\n"
        let large = String(repeating: line, count: DocumentPolicy.previewByteLimit / line.utf8.count)
        XCTAssertGreaterThan(large.utf8.count, DocumentPolicy.previewByteLimit - line.utf8.count)
        // Opened three times, so that one reading by the clock isn't left to how busy the runner was then.
        var opening = Timings()
        var result: (session: DocumentEditorSession, view: EditorTextView, coordinator: EditorTextArea.Coordinator)!
        for _ in 0..<3 { result = try opening.measure { try editor(large, filename: "big.txt") } }
        let small = try editor(String(repeating: line, count: DocumentPolicy.previewByteLimit / 8 / line.utf8.count), filename: "small.txt")
        let files = [small, try XCTUnwrap(result)]
        // Letters and line breaks are timed apart, so that the many letters can't hide a slow line break.
        let keys = [(name: "a letter", text: "x"), (name: "a line break", text: "\n")]
        var typing = keys.map { _ in [Timings(), Timings()] }
        let compared = files.map(\.session.charactersCompared)
        for file in files { file.view.selectedRange = NSRange(location: file.view.textStorage.length / 2, length: 0) }
        for index in 0..<200 {
            let key = index % 10 == 9 ? 1 : 0
            for (which, file) in files.enumerated() {
                typing[key][which].measure {
                    file.view.insertText(keys[key].text)
                    file.view.layoutIfNeeded()
                }
            }
        }
        for (file, before) in zip(files, compared) {
            XCTAssertTrue(file.session.isDirty)
            XCTAssertEqual(file.session.charactersCompared, before, "every keystroke changed the length, which says the text differs without reading it")
        }
        print("EDITOR-BENCH open 2 MiB: \(opening)")
        opening.assertWithin(.seconds(2), "opening \(large.utf8.count) bytes")
        for (key, timings) in zip(keys, typing) {
            print("EDITOR-BENCH \(key.name) in 256 KiB: \(timings[0]); in 2 MiB: \(timings[1])")
            timings[1].assertWithin(.milliseconds(16), "typing \(key.name) in a \(large.utf8.count)-byte document")
            XCTAssertLessThan(timings[1].medianOnCPU, timings[0].medianOnCPU * 2 + .microseconds(500),
                              "typing \(key.name) took \(timings[1].medianOnCPU) in 2 MiB against \(timings[0].medianOnCPU) in 256 KiB")
        }
    }

    /// A long file of 64-character lines in an editor, with what one keystroke at a time costs it.
    @MainActor private final class LongFile {
        let session: DocumentEditorSession, view: EditorTextView, length: Int
        /// Characters compared with the saved text per keystroke, and how long each keystroke took.
        private(set) var compared: [Int] = [], timings = Timings()
        init(session: DocumentEditorSession, view: EditorTextView, length: Int) { (self.session, self.view, self.length) = (session, view, length) }
        func replace(_ location: Int, with character: String) {
            view.selectedRange = NSRange(location: location, length: 1)
            view.insertText(character)
        }
        /// How many characters `work` read to compare the text with the saved one.
        func comparing(_ work: () -> Void) -> Int {
            let before = session.charactersCompared
            work()
            return session.charactersCompared - before
        }
        func timed(_ location: Int, with character: String) {
            compared.append(timings.measure { comparing { replace(location, with: character) } })
        }
    }

    private func longFile(lines: Int) throws -> LongFile {
        let text = String(repeating: String(repeating: "x", count: 63) + "\n", count: lines)
        let (session, view, _) = try editor(text, filename: "large.txt")
        return LongFile(session: session, view: view, length: (text as NSString).length)
    }

    /// Edits at both ends of a long file leave everything between them to be compared. The comparison
    /// stops at the first difference and starts there the next time, and a save that lands looks only at
    /// what was typed while it was on its way.
    ///
    /// Both are held to the characters they read, which must be the same in 2 MiB as in 256 KiB: a count
    /// of work that no runner's load can change. Time is measured too, as `Timings` explains, with the
    /// median of 40 keystrokes on the CPU taken in turn with the smaller file's. The slowest of 40
    /// keystrokes by the clock failed in CI with nothing wrong, and passed a full read of the file on every
    /// keystroke on a Mac.
    func testEditsFarApartAndASaveLandingAreNotSlowedByTheDocumentsSize() throws {
        let small = try longFile(lines: 4 * 1_024), large = try longFile(lines: 32 * 1_024)
        for file in [small, large] {
            file.replace(0, with: "A"); file.replace(file.length - 2, with: "Z")
            XCTAssertTrue(file.session.isDirty)
            // Putting the start back leaves the end to be found, which reads the file once.
            let found = file.comparing { file.replace(0, with: "x") }
            XCTAssertTrue(file.session.isDirty, "the end still differs")
            XCTAssertLessThanOrEqual(found, file.length, "no character is read twice to find the difference at the end")
        }
        for round in 0..<40 {
            for file in [small, large] {
                file.timed(file.length - 2, with: round % 2 == 0 ? "Y" : "Z")
                XCTAssertTrue(file.session.isDirty)
            }
        }
        for file in [small, large] {
            file.replace(file.length - 2, with: "x")
            XCTAssertFalse(file.session.isDirty, "every character is the saved one again")
        }
        // From the difference it found to the end of the file is two characters; a line is plenty.
        XCTAssertEqual(large.compared, small.compared, "what a keystroke compares must not grow with the file")
        XCTAssertLessThanOrEqual(large.compared.max() ?? .max, 64, "a keystroke compared \(large.compared.max() ?? 0) characters")
        let typical = (small: small.timings.medianOnCPU, large: large.timings.medianOnCPU)
        print("EDITOR-BENCH far-apart type over: 256 KiB \(small.timings); 2 MiB \(large.timings)")
        large.timings.assertWithin(.milliseconds(8), "typing over the end with an edit at the start behind it")
        XCTAssertLessThan(typical.large, typical.small * 2 + .microseconds(500),
                          "a keystroke took \(typical.large) in 2 MiB against \(typical.small) in 256 KiB")

        // A save lands with nothing typed meanwhile, and then with something.
        var landed: [[Int]] = []
        for file in [small, large] {
            let session = file.session, end = file.length - 2
            file.replace(end, with: "Q")
            var sent = session.textForSaving()
            let quiet = file.comparing { session.markSaved(sent) }
            XCTAssertFalse(session.isDirty)
            file.replace(1_000, with: "R")
            sent = session.textForSaving()
            file.replace(end, with: "S")
            let busy = file.comparing { session.markSaved(sent) }
            XCTAssertTrue(session.isDirty, "what was typed while the save was sent is not on the server")
            file.replace(end, with: "Q")
            XCTAssertFalse(session.isDirty, "and with it put back, the text is what was sent")
            XCTAssertEqual(session.text, sent.text)
            XCTAssertEqual(quiet, 0, "nothing was typed while the save was on its way, so nothing is read")
            XCTAssertLessThanOrEqual(busy, 64, "a save landing read \(busy) characters")
            landed.append([quiet, busy])
        }
        print("EDITOR-BENCH save lands, characters compared: 256 KiB \(landed[0]), 2 MiB \(landed[1])")
        XCTAssertEqual(landed[1], landed[0], "what a save landing reads must not grow with the file")
    }

    func testEditsThatKeepTheLengthAreNotSlowedByTheDocumentsSize() throws {
        let line = "The quick brown fox jumps over the lazy dog, again and again.\n"
        let large = String(repeating: line, count: DocumentPolicy.previewByteLimit / line.utf8.count)
        let (session, view, _) = try editor(large, filename: "big.txt")
        let end = (large as NSString).length
        view.selectedRange = NSRange(location: end, length: 0)
        let rounds = 100
        var undone = Timings(), over = Timings()
        // Back to exactly the saved text, which nothing an edit touched is left to differ from.
        var compared = session.charactersCompared
        for _ in 0..<rounds {
            undone.measure {
                view.insertText("x")
                view.deleteBackward()
            }
        }
        XCTAssertFalse(session.isDirty, "typed and deleted again, the text is the saved one")
        XCTAssertEqual(session.charactersCompared, compared, "typing a character and deleting it compares nothing")
        compared = session.charactersCompared
        view.selectedRange = NSRange(location: end - 2, length: 1)
        for index in 0..<rounds {
            over.measure {
                view.insertText(index % 2 == 0 ? "y" : "z")
                view.selectedRange = NSRange(location: end - 2, length: 1)
            }
        }
        XCTAssertTrue(session.isDirty)
        compared = session.charactersCompared - compared
        XCTAssertLessThanOrEqual(compared, rounds * 64, "typing over the end \(rounds) times compared \(compared) characters")
        print("EDITOR-BENCH same length in 2 MiB: type and delete \(undone); type over \(over)")
        undone.assertWithin(.milliseconds(16), "typing a character and deleting it")
        over.assertWithin(.milliseconds(16), "typing over a character")
    }

    /// Return asks for the line's indentation, which is read from the text where it is: back to the line's
    /// start and forward over its spaces, never more of the document.
    func testReturnInALargeDocumentIsNotSlowedByItsSize() throws {
        let line = "    indented: a line of configuration, as long as most are\n"
        // The same Returns, on the same line, taken in turn in 256 KiB and in 2 MiB.
        let files = try [8, 1].map { try editor(String(repeating: line, count: DocumentPolicy.previewByteLimit / $0 / line.utf8.count), filename: "big.yaml") }
        let lineLength = (line as NSString).length, start = lineLength * 4_000 + lineLength - 1
        var location = start
        var typing = [Timings(), Timings()], read: [[Int]] = [[], []]
        for _ in 0..<100 {
            let range = NSRange(location: location, length: 0)
            for (which, (_, view, coordinator)) in files.enumerated() {
                let before = coordinator.charactersReadForIndentation
                let typedByTheEditor = typing[which].measure {
                    view.selectedRange = range
                    return !coordinator.textView(view, shouldChangeTextIn: range, replacementText: "\n")
                }
                XCTAssertTrue(typedByTheEditor, "the editor types the line break itself")
                read[which].append(coordinator.charactersReadForIndentation - before)
            }
            location += 5
        }
        for (_, view, _) in files {
            XCTAssertEqual((view.textStorage.string as NSString).substring(with: NSRange(location: start, length: 5)), "\n    ")
        }
        print("EDITOR-BENCH Return in 256 KiB: \(typing[0]); in 2 MiB: \(typing[1]); "
              + "characters read for the indentation, first \(read[1][0]), most \(read[1].max() ?? 0)")
        // The first Return reads its whole line back to the break before it; the rest read back over the
        // four spaces just typed. A line and its indentation is the most any can read, however long the file.
        XCTAssertEqual(read[1], read[0], "what Return reads must not grow with the file")
        XCTAssertLessThanOrEqual(read[1].max() ?? .max, lineLength + 5, "Return read \(read[1].max() ?? 0) characters to find a line's indentation")
        XCTAssertEqual(Set(read[1].dropFirst()), [9], "back over the four spaces just typed and the break, then forward over the spaces")
        typing[1].assertWithin(.milliseconds(16), "Return")
        XCTAssertLessThan(typing[1].medianOnCPU, typing[0].medianOnCPU * 2 + .microseconds(500),
                          "Return took \(typing[1].medianOnCPU) in 2 MiB against \(typing[0].medianOnCPU) in 256 KiB")
    }

    /// The colours of a file near the most that is coloured, after a character typed at its very start:
    /// every run then begins one place later, and what is laid on must still be only what differs.
    ///
    /// A pass reads the colours of the whole text, a stretch of one colour at a time, so it is held to one
    /// read for each stretch and to recolouring only the first line, the same in 7.5 KB as in 60 KB. Its
    /// time is that of the 10 passes after a character typed at the start, each deleted again after, as
    /// `Timings` explains: a single pass by the clock took up to 12 ms against 16 in CI with nothing wrong.
    func testRecolouringALargeFileAfterTypingAtItsStartFitsAFrame() async throws {
        func swiftFile(bytes: Int) -> (source: String, lines: Int) {
            var source = "", lines = 0
            while source.utf8.count < bytes { source += "let value\(lines) = \"text\" // note \(lines)\n"; lines += 1 }
            return (source, lines)
        }
        var recoloured: [[Int]] = [], timings: [Timings] = []
        for bytes in [7_500, 60_000] {
            let (source, lines) = swiftFile(bytes: bytes)
            let (_, view, coordinator) = try editor(source, filename: "a.swift")
            let highlighter = try XCTUnwrap(coordinator.highlighter)
            try await waitUntil { highlighter.applications == 1 }
            let first = highlighter.lastPass
            XCTAssertNotEqual(view.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, UIColor.label, "the file is coloured")
            var rounds = (recoloured: [Int](), compared: [Int](), timings: Timings())
            for round in 0..<20 {
                let before = (passes: highlighter.passes, applications: highlighter.applications,
                              recoloured: highlighter.charactersRecoloured, compared: highlighter.stretchesCompared)
                if round % 2 == 0 {
                    view.selectedRange = NSRange(location: 0, length: 0)
                    view.insertText("x")
                } else {
                    view.selectedRange = NSRange(location: 1, length: 0)
                    view.deleteBackward()
                }
                // Coloured now rather than after the pause for typing, which only waits.
                highlighter.schedule(after: .zero)
                try await waitUntil { highlighter.passes > before.passes }
                // Without its pass, what the highlighter last measured belongs to another one.
                guard highlighter.passes > before.passes else { return }
                XCTAssertEqual(highlighter.passes, before.passes + 1)
                XCTAssertEqual(highlighter.applications, before.applications + 1, "the first word's colour changes each time")
                rounds.recoloured.append(highlighter.charactersRecoloured - before.recoloured)
                rounds.compared.append(highlighter.stretchesCompared - before.compared)
                // The pass after a deletion only puts the file back, and isn't timed: a wait in the pass after
                // typing must not be hidden behind one that doesn't wait.
                if round % 2 == 0 { rounds.timings.record(highlighter.lastPass) }
            }
            XCTAssertEqual(view.textStorage.string, source, "typed and deleted as many times")
            print("EDITOR-BENCH recolour \(source.utf8.count) bytes, \(lines) lines: first \(first.byTheClock) by the clock; "
                  + "after typing at the start \(rounds.timings); characters recoloured \(Set(rounds.recoloured).sorted()), "
                  + "stretches compared \(Set(rounds.compared).sorted())")
            // A stretch is a token, not a character: each line is six, and the first word may make one more.
            XCTAssertLessThanOrEqual(rounds.compared.max() ?? .max, lines * 6 + 1, "a pass compared \(rounds.compared.max() ?? 0) stretches in \(lines) lines")
            recoloured.append(rounds.recoloured); timings.append(rounds.timings)
        }
        XCTAssertEqual(recoloured[1], recoloured[0], "what typing at the start recolours must not grow with the file")
        XCTAssertLessThanOrEqual(recoloured[1].max() ?? .max, 16, "typing at the start recoloured \(recoloured[1].max() ?? 0) characters")
        timings[1].assertWithin(.milliseconds(16), "laying colours on after one keystroke")
    }

    func testTheKeyRowTypesWhatItShowsAndFollowsTheKindOfText() throws {
        func keys(in bar: UIView) -> [UIButton] {
            bar.subviews.flatMap { ($0 as? UIButton).map { [$0] } ?? keys(in: $0) }
        }
        let (session, view, _) = try editor("", filename: "nginx.conf")
        view.installAccessoryBar()
        let bar = try XCTUnwrap(view.inputAccessoryView as? EditorAccessoryBar)
        let code = keys(in: bar)
        XCTAssertEqual(code.compactMap { $0.configuration?.title }, EditorAccessoryBar.codeKeys)
        XCTAssertEqual(code.filter { $0.configuration?.title == nil }.compactMap(\.accessibilityLabel), ["Tab", "Undo", "Redo", "Hide Keyboard"])
        // Laid out at an iPhone's width, every key is a full touch target, the narrow punctuation included.
        bar.frame = CGRect(x: 0, y: 0, width: 393, height: 56)
        bar.layoutIfNeeded()
        for key in code {
            let name = key.configuration?.title ?? key.accessibilityLabel ?? "?"
            XCTAssertGreaterThanOrEqual(key.bounds.width, 44, "\(name) is \(key.bounds.width) points wide")
            XCTAssertGreaterThanOrEqual(key.bounds.height, 44, "\(name) is \(key.bounds.height) points tall")
        }
        // On an iPad the row stands in for the system's shortcut bar and is not shown beside it.
        XCTAssertTrue(view.inputAssistantItem.leadingBarButtonGroups.isEmpty)
        XCTAssertTrue(view.inputAssistantItem.trailingBarButtonGroups.isEmpty)
        let undo = try XCTUnwrap(code.first { $0.accessibilityLabel == "Undo" })
        XCTAssertFalse(undo.isEnabled, "nothing to undo yet")
        try XCTUnwrap(code.first { $0.configuration?.title == "{" }).sendActions(for: .primaryActionTriggered)
        try XCTUnwrap(code.first { $0.accessibilityLabel == "Tab" }).sendActions(for: .primaryActionTriggered)
        try XCTUnwrap(code.first { $0.configuration?.title == "#" }).sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(view.text, "{\t#")
        XCTAssertTrue(session.isDirty, "a key on the row is typing like any other")
        XCTAssertTrue(undo.isEnabled)

        let (_, prose, _) = try editor("", filename: "notes.md")
        prose.installAccessoryBar()
        let proseBar = try XCTUnwrap(prose.inputAccessoryView as? EditorAccessoryBar)
        XCTAssertEqual(keys(in: proseBar).compactMap { $0.configuration?.title }, EditorAccessoryBar.proseKeys)
    }

    func testEditIsOfferedOnlyForTextReadWithAVersionFromItsOwnFolder() {
        let version = RemoteFileVersion(size: 10, modifiedAt: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertNil(ReaderView.editObstacle(refusal: nil, fromSavedSearch: false, stale: false, version: version))
        // A saved search reads without a version, so a save from there could not tell that the file had changed.
        XCTAssertNotNil(ReaderView.editObstacle(refusal: nil, fromSavedSearch: true, stale: false, version: version))
        XCTAssertNotNil(ReaderView.editObstacle(refusal: nil, fromSavedSearch: false, stale: false, version: nil))
        XCTAssertEqual(ReaderView.editObstacle(refusal: nil, fromSavedSearch: false, stale: true, version: version),
                       "This copy was loaded earlier, and the server can’t be reached. Refresh to edit.")
    }

}

/// Work on the main thread, timed two ways.
///
/// The thread's own time on a CPU grows only with the work it does. A busy runner that keeps it waiting
/// for a CPU adds nothing to that, but neither does a wait on a lock, I/O or another thread. The clock
/// counts both. A starved runner holds the thread off for whole scheduler slices now and then, so it
/// slows some samples; a blocking call holds up every one. So the median on the CPU stands for the work,
/// and the fastest by the clock for the waits that are part of it.
private struct Timings: CustomStringConvertible {
    private(set) var onCPU: [Duration] = [], byTheClock: [Duration] = []
    mutating func measure<T>(_ work: () throws -> T) rethrows -> T {
        let clock = ContinuousClock.now, cpu = threadCPUTime()
        defer { record((threadCPUTime() - cpu, clock.duration(to: .now))) }
        return try work()
    }
    mutating func record(_ sample: (onCPU: Duration, byTheClock: Duration)) {
        onCPU.append(sample.onCPU); byTheClock.append(sample.byTheClock)
    }
    var medianOnCPU: Duration { median(onCPU) }
    var fastest: Duration { byTheClock.min() ?? .zero }
    var description: String {
        "median on the CPU \(medianOnCPU); by the clock median \(median(byTheClock)), fastest \(fastest), slowest \(byTheClock.max() ?? .zero)"
    }
    /// Fails when the work takes `limit` on the CPU, or when every sample takes it by the clock.
    func assertWithin(_ limit: Duration, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(onCPU.isEmpty, "nothing was timed", file: file, line: line)
        XCTAssertLessThan(medianOnCPU, limit, "\(what) took \(medianOnCPU) on the CPU, the median of \(onCPU.count): it does more work",
                          file: file, line: line)
        XCTAssertLessThan(fastest, limit, "\(what) took at least \(fastest) by the clock in all \(byTheClock.count) samples, against "
                          + "\(medianOnCPU) on the CPU: it waits for something every time, or the runner starved every sample", file: file, line: line)
    }
}
private func median(_ durations: [Duration]) -> Duration { durations.isEmpty ? .zero : durations.sorted()[durations.count / 2] }

@MainActor final class AppModelFileManagementTests: XCTestCase {
    private var directory: URL!
    private let profile = ConnectionProfile(id: UUID(), name: "Demo", host: "demo.invalid", username: "demo", identityID: UUID(), startingDirectory: "/Projects")

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("file-management-\(UUID().uuidString)", isDirectory: true)
        await DemoUploads.shared.reset()
    }
    override func tearDown() async throws {
        await DemoUploads.shared.reset()
        try? FileManager.default.removeItem(at: directory)
    }

    private func model() throws -> (AppModel, DemoRemoteFileService) {
        let service = DemoRemoteFileService(delayNanoseconds: 0)
        return (try AppModel(directory: directory, fileService: service), service)
    }
    private func listing(_ path: String, _ service: DemoRemoteFileService) async throws -> FolderListing {
        FolderListing(try await service.listDirectory(profile: profile, path: path))
    }

    func testDeletingForgetsWhatWasRememberedClosesItsReaderAndHasTheFolderListedAgain() async throws {
        let (model, service) = try model()
        let projects = try await listing("/Projects", service)
        model.cache(projects, id: profile.id, requestedPath: "/Projects")
        model.cache(try await listing("/Projects/Thousand files", service), id: profile.id, requestedPath: "/Projects/Thousand files")
        model.cache(try await listing("/Projects/Reports", service), id: profile.id, requestedPath: "/Projects/Reports")
        let file = try XCTUnwrap(projects.rows.first { $0.entry.name == "Example.swift" }?.entry)
        let folder = try XCTUnwrap(projects.rows.first { $0.entry.name == "Thousand files" }?.entry)
        model.cache(Data("bytes".utf8), id: profile.id, path: file.path)
        model.routes = [.folder(profile.id, "/Projects"), .file(profile.id, file)]
        let changes = model.folderChangeCount(profile.id, path: "/Projects")

        model.deleteItems([file, folder], in: "/Projects", profile: profile)
        XCTAssertEqual(model.files.deletion?.paths, [RemotePathKey(file.path), RemotePathKey(folder.path)])
        XCTAssertEqual(model.files.deletion?.count, 2)
        // At once: nothing under what is going is shown or opened again.
        XCTAssertNil(model.cachedListing(profile.id, path: "/Projects/Thousand files"))
        XCTAssertNil(model.cachedDocument(profile.id, path: file.path))
        XCTAssertEqual(model.routes, [.folder(profile.id, "/Projects")])
        // A second deletion waits for the first.
        model.deleteItems([file], in: "/Projects", profile: profile)
        XCTAssertEqual(model.files.deletion?.count, 2)

        try await waitUntil { model.files.deletion == nil }
        XCTAssertEqual(model.files.notice, "Deleted 1,002 items")
        XCTAssertNil(model.files.failure)
        XCTAssertEqual(model.folderChangeCount(profile.id, path: "/Projects"), changes + 1)
        XCTAssertFalse(model.isListingFresh(profile.id, path: "/Projects"))
        XCTAssertNotNil(model.cachedListing(profile.id, path: "/Projects/Reports"), "a sibling folder is untouched")
        let names = Set(try await service.listDirectory(profile: profile, path: "/Projects").entries.map(\.name))
        XCTAssertFalse(names.contains("Example.swift") || names.contains("Thousand files"))
    }

    func testMovingTakesFavouritesAndRecentsAlongAndListsBothFoldersAgain() async throws {
        let (model, service) = try model()
        await model.load()
        model.metadata.connections = [profile]
        await model.favourite(profile: profile, path: "/Projects/Reports")
        let projects = try await listing("/Projects", service)
        let reports = try XCTUnwrap(projects.rows.first { $0.entry.name == "Reports" }?.entry)
        let reportRows = try await listing("/Projects/Reports", service)
        let inside = try XCTUnwrap(reportRows.rows.first { $0.entry.kind == .file }?.entry)
        await model.recordRecent(profile: profile, entry: inside)
        model.cache(try await listing("/Projects/Reports", service), id: profile.id, requestedPath: "/Projects/Reports")

        let outcome = await model.moveItems([reports], from: "/Projects", to: "/Projects/Empty", profile: profile)
        XCTAssertNil(outcome.stopped)
        XCTAssertEqual(outcome.moved.map(\.to), ["/Projects/Empty/Reports"])
        XCTAssertTrue(outcome.taken.isEmpty && outcome.failures.isEmpty)
        XCTAssertEqual(model.metadata.favourites.filter { $0.connectionID == profile.id }.map(\.path), ["/Projects/Empty/Reports"])
        XCTAssertEqual(model.metadata.recents.first?.path, "/Projects/Empty/Reports/" + inside.name)
        XCTAssertEqual(model.metadata.recents.first?.name, inside.name)
        XCTAssertNil(model.cachedListing(profile.id, path: "/Projects/Reports"))
        XCTAssertEqual(model.folderChangeCount(profile.id, path: "/Projects"), 1)
        XCTAssertEqual(model.folderChangeCount(profile.id, path: "/Projects/Empty"), 1)

        // A rename in place keeps a favourite pointing at the folder, under its new name.
        let moved = RemoteEntry(name: "Reports", path: "/Projects/Empty/Reports", kind: .directory)
        let renamed = await model.moveItems([moved], from: "/Projects/Empty", to: "/Projects/Empty", profile: profile, named: "Archive")
        XCTAssertEqual(renamed.moved.map(\.to), ["/Projects/Empty/Archive"])
        XCTAssertEqual(model.metadata.favourites.filter { $0.connectionID == profile.id }.map(\.name), ["Archive"])
    }

    func testATakenNameIsHandedBackUntouchedAndRefusalsAreExplained() async throws {
        let (model, service) = try model()
        let projects = try await listing("/Projects", service)
        let file = try XCTUnwrap(projects.rows.first { $0.entry.name == "Example.swift" }?.entry)
        let folder = try XCTUnwrap(projects.rows.first { $0.entry.name == "Empty" }?.entry)
        let taken = await model.moveItems([file], from: "/Projects", to: "/Projects", profile: profile, named: "Icon.svg")
        XCTAssertEqual(taken.taken, [file])
        XCTAssertTrue(taken.moved.isEmpty)
        XCTAssertEqual(model.folderChangeCount(profile.id, path: "/Projects"), 0, "nothing changed, so nothing is listed again")

        let refused = await model.moveItems([folder], from: "/Projects", to: "/Projects/Empty", profile: profile)
        XCTAssertEqual(refused.failures.map(\.error), [.intoItself])
        let said = try XCTUnwrap(AppModel.moveFailure(refused.failures, renaming: false))
        XCTAssertEqual(said.title, "Couldn’t move “Empty”")
        XCTAssertEqual(said.message, "A folder can’t be moved into itself.")
        XCTAssertNil(AppModel.moveFailure([], renaming: false))
    }

    func testFreshEditorsUseTheSavedLineNumberAndWrappingPreferences() async throws {
        let (model, _) = try model()
        let file = RemoteEntry(name: "Example.swift", path: "/Projects/Example.swift", kind: .file)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        func editor(in view: UIView) -> EditorTextView? {
            if let text = view as? EditorTextView { return text }
            for child in view.subviews { if let text = editor(in: child) { return text } }
            return nil
        }
        for configured in [false, true] {
            if configured {
                defaults.set(true, forKey: "editorLineNumbers")
                defaults.set(false, forKey: "editorWrapLines")
            }
            let window = UIWindow(windowScene: scene)
            defer { window.isHidden = true; window.rootViewController = nil }
            let document = EditorDocument(text: "first line", format: TextFileFormat(), version: nil)
            let content = DocumentEditorView(model: model, profile: profile, entry: file, document: document,
                                             fullScreen: .constant(false)) { _, _ in }.defaultAppStorage(defaults)
            window.rootViewController = UIHostingController(rootView: content)
            window.isHidden = false
            window.layoutIfNeeded()
            try await waitUntil { editor(in: window) != nil }
            let text = try XCTUnwrap(editor(in: window))
            XCTAssertEqual(text.gutter.isHidden, !configured)
            XCTAssertEqual(text.alwaysBounceHorizontal, configured)
        }
    }

    func testLoadingAComparedCopyKeepsItsExactEncodingAndChecksItsVersionOnTheNextSave() async throws {
        let (model, service) = try model()
        let file = RemoteEntry(name: "Conflict.txt", path: "/Projects/Conflict.txt", kind: .file)
        let bytes = Data("\u{feff}first\r\nsecond\r\n".utf8)
        let saved = try await model.saveFile(profile: profile, path: file.path, contents: bytes, expecting: .absent)
        let copy = try await EditorLines.comparison(service: service, profile: profile, entry: file, draft: "local")
        XCTAssertEqual(copy.bytes, bytes)
        XCTAssertEqual(copy.text, "first\nsecond\n")
        XCTAssertEqual(copy.format.data(for: copy.text), bytes)
        XCTAssertEqual(copy.version, saved.version)
        let changed = Data("server changed again".utf8)
        _ = try await model.saveFile(profile: profile, path: file.path, contents: changed, expecting: .anything)
        do {
            _ = try await model.saveFile(profile: profile, path: file.path, contents: copy.format.data(for: copy.text + "edit"),
                                         expecting: .version(copy.version))
            XCTFail("Loading the compared version must not authorise a later overwrite")
        } catch RemoteSaveError.changed {}
        let current = try await service.readFile(profile: profile, path: file.path, limit: 100)
        XCTAssertEqual(current, changed)
    }

    func testSavingAnEditHasItsFolderListedAgain() async throws {
        let (model, service) = try model()
        let saved = try await model.saveFile(profile: profile, path: "/Projects/Example.swift", contents: Data("// new\n".utf8), expecting: .anything)
        XCTAssertEqual(saved.version?.size, 7)
        XCTAssertEqual(model.folderChangeCount(profile.id, path: "/Projects"), 1)
        let read = try await service.readFile(profile: profile, path: "/Projects/Example.swift", limit: 100)
        XCTAssertEqual(read, Data("// new\n".utf8))
        // In the background nothing is sent: the connection is about to close.
        model.isForeground = false
        do { _ = try await model.saveFile(profile: profile, path: "/Projects/Example.swift", contents: Data(), expecting: .anything); XCTFail("should not save") }
        catch {}
    }

    func testTheFolderARecentFileWasShownBesideStaysWhenTheFileGoes() async throws {
        let (model, service) = try model()
        let projects = try await listing("/Projects", service)
        let file = try XCTUnwrap(projects.rows.first { $0.entry.name == "Example.swift" }?.entry)
        // A recent file opens with no route for its folder, which an iPad shows beside it all the same.
        model.routes = [.file(profile.id, file)]
        XCTAssertEqual(model.workspaceFolder, .folder(profile.id, "/Projects"))
        model.deleteItems([file], in: "/Projects", profile: profile)
        XCTAssertEqual(model.routes, [.folder(profile.id, "/Projects")])
        XCTAssertEqual(model.workspaceFolder, .folder(profile.id, "/Projects"))
        try await waitUntil { model.files.deletion == nil }
    }

    func testUnsavedEditsFollowAMoveAndGoWithADeletion() async throws {
        let (model, service) = try model()
        await model.load()
        let drafts = try XCTUnwrap(model.editorDrafts)
        let projects = try await listing("/Projects", service)
        let file = try XCTUnwrap(projects.rows.first { $0.entry.name == "Example.swift" }?.entry)
        let reports = try XCTUnwrap(projects.rows.first { $0.entry.name == "Reports" }?.entry)
        let reportRows = try await listing("/Projects/Reports", service)
        let inside = try XCTUnwrap(reportRows.rows.first { $0.entry.kind == .file }?.entry)
        try await drafts.keep(EditorDraft(connectionID: profile.id, path: file.path, text: "typed", baseVersion: nil))
        try await drafts.keep(EditorDraft(connectionID: profile.id, path: inside.path, text: "typed inside", baseVersion: nil))
        try await drafts.keep(EditorDraft(connectionID: UUID(), path: file.path, text: "another server's", baseVersion: nil))

        _ = await model.moveItems([reports], from: "/Projects", to: "/Projects/Empty", profile: profile)
        await model.draftWork?.value
        let followed = await drafts.draft(connectionID: profile.id, path: "/Projects/Empty/Reports/" + inside.name)
        XCTAssertEqual(followed?.text, "typed inside", "a draft inside a moved folder moves with it")
        let left = await drafts.draft(connectionID: profile.id, path: inside.path)
        XCTAssertNil(left)

        model.deleteItems([file], in: "/Projects", profile: profile)
        try await waitUntil { model.files.deletion == nil }
        await model.draftWork?.value
        let gone = await drafts.draft(connectionID: profile.id, path: file.path)
        XCTAssertNil(gone, "a file later made at this path is not offered another's text")
        let count = await drafts.count
        XCTAssertEqual(count, 2, "the moved draft, and the other server's")
    }

    /// A move of many items that the connection cut short still moved the ones the server had answered
    /// for: those are counted, and what was remembered of them follows them.
    func testAMoveThatStopsPartWayAccountsForWhatHadMoved() async throws {
        let service = ScriptedManager()
        let model = try AppModel(directory: directory, fileService: service)
        await model.load()
        let drafts = try XCTUnwrap(model.editorDrafts)
        let entries = ["a.txt", "b.txt", "c.txt"].map { RemoteEntry(name: $0, path: "/from/" + $0, kind: .file) }
        for entry in entries { try await drafts.keep(EditorDraft(connectionID: profile.id, path: entry.path, text: entry.name, baseVersion: nil)) }
        await service.stop(after: [.moved(path: "/to/a.txt"), nil, nil])

        let outcome = await model.moveItems(entries, from: "/from", to: "/to", profile: profile)
        XCTAssertNotNil(outcome.stopped)
        XCTAssertEqual(outcome.moved.map(\.to), ["/to/a.txt"])
        XCTAssertEqual(model.folderChangeCount(profile.id, path: "/from"), 1, "both folders are listed again")
        XCTAssertEqual(model.folderChangeCount(profile.id, path: "/to"), 1)
        await model.draftWork?.value
        let followed = await drafts.draft(connectionID: profile.id, path: "/to/a.txt"), left = await drafts.draft(connectionID: profile.id, path: "/from/a.txt")
        XCTAssertEqual(followed?.text, "a.txt")
        XCTAssertNil(left)
        let unanswered = await drafts.draft(connectionID: profile.id, path: "/from/b.txt")
        XCTAssertEqual(unanswered?.text, "b.txt", "what was not answered for is left as it was")
    }

    /// New Folder stays disabled until it hears back, so it must hear back even when the connection goes first.
    func testNewFolderAlwaysHearsBackWhenTheSessionEnds() async throws {
        let service = ScriptedManager()
        let model = try AppModel(directory: directory, fileService: service)
        await model.load()
        model.metadata.connections = [profile]
        var answers: [String?] = []
        for result: Result<Void, any Error> in [.failure(RemoteFileError.connectionEnded), .success(())] {
            model.createFolder(profile: profile, directory: "/srv", name: "New") { answers.append($0) }
            try await waitUntil { await service.isCreating }
            model.sessionRevision += 1
            let answered = answers.count
            await service.finishCreating(result)
            try await waitUntil { answers.count == answered + 1 }
        }
        XCTAssertEqual(answers, ["The connection closed before the folder was confirmed. Check whether it was made.", nil])
        XCTAssertEqual(model.folderChangeCount(profile.id, path: "/srv"), 1, "The one that was made is shown")
    }

    /// A deletion that could not remove everything still removed some of it, and what was kept for a file
    /// that went must not be offered to another later made in its place.
    func testADeletionThatLeavesSomethingForgetsOnlyWhatWent() async throws {
        let service = ScriptedManager()
        let model = try AppModel(directory: directory, fileService: service)
        await model.load()
        let drafts = try XCTUnwrap(model.editorDrafts)
        let gone = RemoteEntry(name: "gone.txt", path: "/srv/gone.txt", kind: .file), kept = RemoteEntry(name: "kept", path: "/srv/kept", kind: .directory)
        try await drafts.keep(EditorDraft(connectionID: profile.id, path: gone.path, text: "gone", baseVersion: nil))
        try await drafts.keep(EditorDraft(connectionID: profile.id, path: "/srv/kept/inner/notes.md", text: "kept", baseVersion: nil))
        await service.delete(giving: RemoteDeleteOutcome(removed: 3, failed: 1, failures: [.init(path: "/srv/kept/inner/locked", reason: .permissionDenied)]))

        model.deleteItems([gone, kept], in: "/srv", profile: profile)
        try await waitUntil { model.files.deletion == nil }
        await model.draftWork?.value
        XCTAssertNotNil(model.files.failure)
        let removed = await drafts.draft(connectionID: profile.id, path: gone.path)
        XCTAssertNil(removed)
        let inside = await drafts.draft(connectionID: profile.id, path: "/srv/kept/inner/notes.md")
        XCTAssertEqual(inside?.text, "kept", "a folder something was refused in is still there, and so is what was typed under it")

        // With more refused than are listed, which items went is not known, and nothing is forgotten.
        let many = RemoteDeleteOutcome(removed: 1, failed: RemoteDeleteOutcome.keptFailures + 1,
                                       failures: (0..<RemoteDeleteOutcome.keptFailures).map { .init(path: "/srv/kept/\($0)", reason: .other) })
        XCTAssertEqual(AppModel.removedWhole(["/srv/gone.txt", "/srv/kept"], many), [])
        XCTAssertEqual(AppModel.removedWhole(["/srv/a", "/srv/b"], RemoteDeleteOutcome(removed: 1, failed: 1, failures: [.init(path: "/srv/b", reason: .changed)])), ["/srv/a"])
    }

    /// Two of the connection's threads can report out of order. A deletion that stops is described from
    /// the last count the relay has, which an older one arriving late must not take back.
    func testAnOlderCountArrivingLateDoesNotTakeBackANewerOne() {
        let relay = DeleteProgressRelay { _ in }
        relay.send(RemoteDeleteProgress(removed: 1, failed: 1))
        relay.send(RemoteDeleteProgress(removed: 0, failed: 1))
        relay.send(RemoteDeleteProgress(removed: 1, failed: 0))
        XCTAssertEqual(relay.finish(), RemoteDeleteProgress(removed: 1, failed: 1))
    }

    func testDisconnectingStopsADeletionWithoutCallingItAFailure() async throws {
        let service = DemoRemoteFileService(delayNanoseconds: 300_000_000)
        let model = try AppModel(directory: directory, fileService: service)
        let folder = RemoteEntry(name: "Thousand files", path: "/Projects/Thousand files", kind: .directory)
        model.deleteItems([folder], in: "/Projects", profile: profile)
        XCTAssertNotNil(model.files.deletion)
        await model.disconnectAndGoHome()
        try await waitUntil { model.files.deletion == nil }
        XCTAssertNil(model.files.failure, "closing the connection on purpose is not a failure to report")
        XCTAssertEqual(model.files.notice?.hasPrefix("Deleting stopped"), true)
    }

    /// The few seconds a notice is shown for are over long before anyone is back from a locked device, and
    /// a tree deleted in part with nothing said was what a hand trial on an iPad found.
    func testADeletionStoppedByLeavingTheAppSaysSoInAMessageThatStays() async throws {
        let service = DemoRemoteFileService(delayNanoseconds: 300_000_000)
        let model = try AppModel(directory: directory, fileService: service)
        let folder = RemoteEntry(name: "Thousand files", path: "/Projects/Thousand files", kind: .directory)
        model.deleteItems([folder], in: "/Projects", profile: profile)
        XCTAssertNotNil(model.files.deletion)
        await model.files.settle(within: .milliseconds(50))
        XCTAssertNil(model.files.deletion)
        XCTAssertEqual(model.files.failure?.title, "Deleting stopped")
        XCTAssertEqual(model.files.failure?.message, "The app left the foreground before this finished. No deletion was confirmed. Check the folder for what is left.")
        XCTAssertNil(model.files.notice, "a notice would have gone by the time the app was back")

        // One stopped by a Cancel afterwards is still only a notice: what was left before is not remembered.
        model.files.failure = nil
        model.deleteItems([folder], in: "/Projects", profile: profile)
        model.files.cancelDeletion()
        try await waitUntil { model.files.deletion == nil }
        XCTAssertNil(model.files.failure)
        XCTAssertEqual(model.files.notice, "Deleting stopped")
    }

    /// The sheet a move was asked from is closed as the app leaves, so what it would have said is said by the window.
    func testAMoveStoppedByLeavingTheAppIsSaidByTheWindow() async throws {
        let service = DemoRemoteFileService(delayNanoseconds: 300_000_000)
        let model = try AppModel(directory: directory, fileService: service)
        let reports = RemoteEntry(name: "Reports", path: "/Projects/Reports", kind: .directory)
        let moving = Task { await model.moveItems([reports], from: "/Projects", to: "/Projects/Empty", profile: profile) }
        try await Task.sleep(for: .milliseconds(50))
        await model.files.settle(within: .milliseconds(50))
        let outcome = await moving.value
        XCTAssertTrue(outcome.said)
        XCTAssertEqual(outcome.moved.count, 0)
        XCTAssertEqual(model.files.failure?.title, "Moving stopped")
        XCTAssertEqual(model.files.failure?.message, "The app left the foreground before this finished. No move was confirmed. Check both folders.")
    }

    /// Windows share one queue and each has its own folders, so a change made from one must reach a
    /// folder another is showing.
    func testAChangeMadeInOneWindowHasTheFolderListedAgainInAnother() async throws {
        let (window, service) = try model()
        let beside = try AppModel(directory: directory, fileService: service)
        await window.load(); await beside.load()
        XCTAssertNotNil(window.transfers)
        XCTAssertTrue(window.transfers === beside.transfers)
        let projects = try await listing("/Projects", service)
        let file = try XCTUnwrap(projects.rows.first { $0.entry.name == "Example.swift" }?.entry)

        let outcome = await window.moveItems([file], from: "/Projects", to: "/Projects/Empty", profile: profile)
        XCTAssertEqual(outcome.moved.count, 1)
        XCTAssertEqual(beside.folderChangeCount(profile.id, path: "/Projects"), 1)
        XCTAssertEqual(beside.folderChangeCount(profile.id, path: "/Projects/Empty"), 1)
        XCTAssertEqual(window.folderChangeCount(profile.id, path: "/Projects"), 1, "counted once, not once for each way of counting")
        XCTAssertEqual(beside.folderChangeCount(profile.id, path: "/Projects/Reports"), 0)
    }

    func testAMoveSaysWhatMovedAsWellAsWhatDidNot() {
        let locked = RemoteEntry(name: "locked.txt", path: "/a/locked.txt", kind: .file), late = RemoteEntry(name: "late.txt", path: "/a/late.txt", kind: .file)
        let one = AppModel.moveFailure([(locked, .permissionDenied)], renaming: false, moved: 2)
        XCTAssertEqual(one?.title, "Couldn’t move “locked.txt”")
        XCTAssertEqual(one?.message.hasPrefix("2 items were moved. "), true)
        let both = AppModel.moveFailure([(locked, .permissionDenied)], renaming: false, moved: 1, taken: [late])
        XCTAssertEqual(both?.title, "2 items weren’t moved")
        XCTAssertEqual(both?.message.hasPrefix("One item was moved. "), true)
        XCTAssertEqual(both?.message.hasSuffix("“late.txt” is already there now."), true)
        let taken = AppModel.moveFailure([], renaming: false, taken: [late])
        XCTAssertEqual(taken?.title, "Couldn’t move “late.txt”")
        XCTAssertEqual(taken?.message, "“late.txt” is already there now.")
    }

    func testNamesThatDifferOnlyInHowAnAccentIsWrittenAreToldApart() {
        let composed = "/docs/caf\u{E9}.txt", decomposed = "/docs/cafe\u{301}.txt"
        XCTAssertEqual(composed, decomposed, "Swift compares them as one string, which a server does not")
        let listing = FolderListing(DirectorySnapshot(path: "/docs", entries: [
            RemoteEntry(name: RemotePath.name(of: composed), path: composed, kind: .file, size: 1),
            RemoteEntry(name: RemotePath.name(of: decomposed), path: decomposed, kind: .file, size: 2),
            RemoteEntry(name: "other.txt", path: "/docs/other.txt", kind: .file, permissions: 0o640),
        ]))
        let without = listing.removing([RemotePathKey(composed)])
        XCTAssertEqual(without.rows.count, 2)
        XCTAssertTrue(without.rows.contains { $0.id.utf8.elementsEqual(decomposed.utf8) }, "the other spelling is still listed")
        XCTAssertFalse(without.rows.contains { $0.id.utf8.elementsEqual(composed.utf8) })

        // A rename shows under its new name, where that name sorts, before the folder is listed again.
        let renamed = listing.renaming("/docs/other.txt", to: "/docs/a first.txt")
        XCTAssertEqual(renamed.rows.count, 3)
        XCTAssertEqual(renamed.rows.first?.entry.name, "a first.txt")
        XCTAssertEqual(renamed.rows.first?.entry.permissions, 0o640)
        XCTAssertFalse(renamed.rows.contains { $0.entry.name == "other.txt" })
        XCTAssertEqual(listing.renaming("/docs/missing", to: "/docs/x").rows.count, 3)
    }

    func testWhatADeletionLeftBehindIsExplained() {
        let outcome = RemoteDeleteOutcome(removed: 40, failed: 3, failures: [
            .init(path: "/srv/site/locked.txt", reason: .permissionDenied),
            .init(path: "/srv/site/assets", reason: .notEmpty),
            .init(path: "/srv/site", reason: .notEmpty),
        ])
        let failure = AppModel.deleteFailure(outcome, name: "site")
        XCTAssertEqual(failure.title, "Some items weren’t deleted")
        XCTAssertEqual(failure.message, "40 items were deleted. This account isn’t allowed to delete “locked.txt”.")
        let changed = AppModel.deleteFailure(.init(removed: 0, failed: 1, failures: [.init(path: "/srv/notes", reason: .changed)]), name: "notes")
        XCTAssertEqual(changed.message, "“notes” is no longer what this folder showed, so it was left alone. Refresh and look again.")
        let nothing = AppModel.deleteFailure(.init(removed: 0, failed: 1, failures: [.init(path: "/srv/site", reason: .moved)]), name: "site")
        XCTAssertEqual(nothing.title, "Couldn’t delete “site”")
        XCTAssertEqual(nothing.message, "“site” now leads somewhere else, so nothing in it was touched.")
        XCTAssertEqual(AppModel.deletedNotice(name: "a.txt", removed: 1), "Deleted “a.txt”")
        XCTAssertEqual(AppModel.deletedNotice(name: "site", removed: 4_902), "Deleted “site” · 4,902 items")
        XCTAssertEqual(AppModel.deletedNotice(name: nil, removed: 3), "Deleted 3 items")
    }

    func testDeleteIsAskedInWordsThatSayWhatGoes() {
        let folder = "/srv/site"
        for (name, kind, warning) in [
            ("a.txt", RemoteEntry.Kind.file, "This file will be deleted."),
            ("assets", .directory, "This folder and everything in it will be deleted."),
            ("current", .symlink, "Only this symbolic link will be deleted. Its target stays.")
        ] {
            let entry = RemoteEntry(name: name, path: folder + "/" + name, kind: kind)
            let request = DeleteRequest(entries: [entry], profile: profile, folder: folder)
            XCTAssertEqual(request.title, "Delete “\(name)”?")
            XCTAssertEqual(request.confirm, "Delete")
            XCTAssertEqual(request.message, "On “Demo”\n/srv/site/\(name)\n\n\(warning) This can’t be undone.")
        }
    }

    func testDeleteCountsOnlyRealFoldersAndExplainsLinksInAMixedSelection() {
        let file = RemoteEntry(name: "a.txt", path: "/srv/a.txt", kind: .file)
        let site = RemoteEntry(name: "site", path: "/srv/site", kind: .directory)
        let other = RemoteEntry(name: "other", path: "/srv/other", kind: .directory)
        let link = RemoteEntry(name: "current", path: "/srv/current", kind: .symlink, link: .target(site))
        let several = DeleteRequest(entries: [file, site, other, link], profile: profile, folder: "/srv")
        XCTAssertEqual(several.title, "Delete 4 Items?")
        XCTAssertEqual(several.confirm, "Delete 4 Items")
        XCTAssertEqual(several.message, "On “Demo”\n/srv\n\n4 items will be deleted, including 2 folders and everything in them. Symbolic links aren’t followed. This can’t be undone.")
        let one = DeleteRequest(entries: [file, site], profile: profile, folder: "/srv")
        XCTAssertTrue(one.message.contains("including 1 folder and everything in it."))
        XCTAssertFalse(one.message.contains("link"))
        let none = DeleteRequest(entries: [file, link], profile: profile, folder: "/srv")
        XCTAssertFalse(none.message.contains("folder"))
        XCTAssertTrue(none.message.contains("Symbolic links aren’t followed."))
    }

    func testDeleteSanitisesServerFolderAndNameOnlyForDisplay() {
        var server = profile
        server.name = "Test\u{202E}Server"
        let entry = RemoteEntry(name: "a\u{202E}.txt", path: "/s\u{2066}rv/a\u{202E}.txt", kind: .file)
        let request = DeleteRequest(entries: [entry], profile: server, folder: "/s\u{2066}rv")
        XCTAssertEqual(request.title, "Delete “a�.txt”?")
        XCTAssertTrue(request.message.hasPrefix("On “Test�Server”\n/s�rv/a�.txt\n"))
        XCTAssertEqual(request.entries.first?.path, entry.path)
    }

    func testDeleteKeepsControlsOnOneLineAndLongExtensionsIntact() {
        var server = profile
        server.name = "Demo\nServer"
        let folder = "/srv/one\u{2028}two"
        let file = RemoteEntry(name: "a\t\r\nb.txt", path: folder + "/a\t\r\nb.txt", kind: .file)
        let short = DeleteRequest(entries: [file], profile: server, folder: folder)
        XCTAssertEqual(short.title, "Delete “a���b.txt”?")
        XCTAssertTrue(short.message.hasPrefix("On “Demo�Server”\n/srv/one�two/a���b.txt\n\n"))
        for suffix in [".mobileprovision", ".xcarchive.tar.gz"] {
            let name = "plan\u{7F}" + String(repeating: "x", count: 180) + suffix
            let entry = RemoteEntry(name: name, path: folder + "/" + name, kind: .file)
            let request = DeleteRequest(entries: [entry], profile: server, folder: folder)
            XCTAssertLessThanOrEqual(request.title.count, 36)
            XCTAssertTrue(request.title.hasPrefix("Delete “plan�") && request.title.hasSuffix("…\(suffix)”?"))
            XCTAssertTrue(request.message.contains("/srv/one�two/plan�") && request.message.contains("…\(suffix)\n"))
            XCTAssertEqual(request.entries.first?.path, entry.path)
            let several = DeleteRequest(entries: [entry, file], profile: server, folder: folder)
            XCTAssertTrue(several.message.hasPrefix("On “Demo�Server”\n/srv/one�two\n\n"))
        }
    }

    func testDeleteSheetCoversKeyboardCommandsUntilDismissed() async throws {
        // Focused values are read within the presentation, not from the presenter behind it.
        struct Probe: View {
            @FocusedValue(\.keyboardCommandsCovered) var covered
            let record: (Bool) -> Void
            var body: some View {
                Color.clear.onChange(of: covered, initial: true) { _, value in record(value == true) }
            }
        }
        struct Host: View {
            @State var request: DeleteRequest?
            let ready: (Binding<DeleteRequest?>) -> Void
            let record: (Bool) -> Void

            var body: some View {
                ZStack {
                    if let request { DeleteConfirmation.Question(target: request, confirm: {}, cancel: {}) }
                    Probe(record: record)
                }
                .onAppear { ready($request) }
            }
        }
        var binding: Binding<DeleteRequest?>?, covered: Bool?
        let window = try TestWindow.show(Host(ready: { binding = $0 }, record: { covered = $0 }).dynamicTypeSize(.accessibility5))
        defer { window.close() }
        try await waitUntil("the uncovered folder") { binding != nil && covered == false }
        let file = RemoteEntry(name: "a.txt", path: "/srv/a.txt", kind: .file)
        binding?.wrappedValue = DeleteRequest(entries: [file], profile: profile, folder: "/srv")
        try await waitUntil("keyboard commands to be covered") { covered == true }
        binding?.wrappedValue = nil
        try await waitUntil("keyboard commands to return") { covered == false }
    }

    func testDeleteBoundsLongNamesAndPathsWithoutLosingTheServerStemOrExtension() {
        let folder = "/srv/" + String(repeating: "deep/", count: 80) + "reports"
        let name = "report-" + String(repeating: "x", count: 241) + ".tar.gz"
        XCTAssertEqual(name.utf8.count, 255)
        let file = RemoteEntry(name: name, path: folder + "/" + name, kind: .file)
        let request = DeleteRequest(entries: [file], profile: profile, folder: folder)
        XCTAssertLessThanOrEqual(request.title.count, 36)
        XCTAssertTrue(request.title.hasPrefix("Delete “report-") && request.title.contains("…") && request.title.hasSuffix(".tar.gz”?"))
        XCTAssertTrue(request.message.hasPrefix("On “Demo”\n/srv/"))
        XCTAssertTrue(request.message.contains("reports/report-") && request.message.contains(".tar.gz\n"))
        XCTAssertLessThanOrEqual(request.message.split(separator: "\n").dropFirst().first?.count ?? .max, 52)
        XCTAssertEqual(request.entries.first?.path, file.path)
        let link = RemoteEntry(name: "link", path: folder + "/link", kind: .symlink)
        let several = DeleteRequest(entries: [file, link], profile: profile, folder: folder)
        XCTAssertTrue(several.message.hasPrefix("On “Demo”\n/srv/") && several.message.contains("…") && several.message.contains("/reports\n"))
        XCTAssertLessThanOrEqual(several.message.split(separator: "\n").dropFirst().first?.count ?? .max, 52)
    }

    func testDeleteButtonsStayOnScreenAtTheLargestTextSize() async throws {
        let folder = "/srv/" + String(repeating: "deep/", count: 80) + "reports"
        let name = String(repeating: "W", count: 251) + ".txt"
        let entry = RemoteEntry(name: name, path: folder + "/" + name, kind: .file)
        let subfolder = RemoteEntry(name: "archive", path: folder + "/archive", kind: .directory)
        let link = RemoteEntry(name: "current", path: folder + "/current", kind: .symlink)
        struct MeasureButtons: ButtonStyle {
            let record: (ButtonRole?, CGRect) -> Void
            func makeBody(configuration: Configuration) -> some View {
                configuration.label.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    record(configuration.role, $0)
                }
            }
        }
        for entries in [[entry], [entry, subfolder, link]] {
            let request = DeleteRequest(entries: entries, profile: profile, folder: folder)
            var cancel: CGRect?, delete: CGRect?
            // Apply the probe inside the presentation boundary, where the buttons are drawn.
            let question = DeleteConfirmation.Question(target: request, confirm: {}, cancel: {})
                .buttonStyle(MeasureButtons { role, frame in
                    if role == .cancel { cancel = frame }
                    if role == .destructive { delete = frame }
                })
                .dynamicTypeSize(.accessibility5)
            let window = try TestWindow.show(question, width: 375, height: 500)
            defer { window.close() }
            try await waitUntil("both answers at the largest text size") { cancel != nil && delete != nil }
            let scroll = try XCTUnwrap(window.views(UIScrollView.self).first)
            XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
            for frame in [try XCTUnwrap(cancel), try XCTUnwrap(delete)] {
                XCTAssertGreaterThanOrEqual(frame.height, 44)
                XCTAssertTrue(window.bounds.contains(frame), "\(frame) outside \(window.bounds) for \(entries.count) items")
                XCTAssertGreaterThanOrEqual(frame.minY, scroll.convert(scroll.bounds, to: window).maxY)
            }
            XCTAssertFalse(try XCTUnwrap(cancel).intersects(XCTUnwrap(delete)))
        }
    }

    func testDeleteChecksEveryOriginalPathAndKindInTheCurrentListing() {
        let file = RemoteEntry(name: "café", path: "/srv/café", kind: .file)
        let hidden = RemoteEntry(name: ".hidden", path: "/srv/.hidden", kind: .directory)
        let replacement = RemoteEntry(name: file.name, path: file.path, kind: .directory)
        let differentBytes = RemoteEntry(name: "cafe\u{301}", path: "/srv/cafe\u{301}", kind: .file)
        let link = RemoteEntry(name: hidden.name, path: hidden.path, kind: .symlink, link: .target(hidden))
        func listing(_ entries: [RemoteEntry], folder: String = "/srv") -> FolderListing {
            FolderListing(DirectorySnapshot(path: folder, entries: entries))
        }
        let single = DeleteRequest(entries: [file], profile: profile, folder: "/srv")
        XCTAssertTrue(single.matches(listing([file]), on: profile))
        XCTAssertTrue(single.matches(listing([hidden, file]), on: profile))
        XCTAssertFalse(single.matches(listing([hidden]), on: profile))
        XCTAssertFalse(single.matches(listing([replacement]), on: profile))
        XCTAssertFalse(single.matches(listing([differentBytes]), on: profile))
        XCTAssertFalse(single.matches(listing([file], folder: "/elsewhere"), on: profile))
        var otherServer = profile
        otherServer.id = UUID()
        XCTAssertFalse(single.matches(listing([file]), on: otherServer))
        let both = DeleteRequest(entries: [file, hidden], profile: profile, folder: "/srv")
        XCTAssertTrue(both.matches(listing([hidden, file]), on: profile))
        XCTAssertFalse(both.matches(listing([file]), on: profile))
        XCTAssertFalse(both.matches(listing([file, link]), on: profile))
        XCTAssertFalse(both.matches(listing([differentBytes, hidden]), on: profile))
    }

    func testAListingCanLeaveOutRowsBeingDeletedAndAMoveOpensOnTheWayToItsFolder() async throws {
        let (_, service) = try model()
        let projects = try await listing("/Projects", service)
        let without = projects.removing([RemotePathKey("/Projects/Example.swift"), RemotePathKey("/Projects/Empty")])
        XCTAssertEqual(without.rows.count, projects.rows.count - 2)
        XCTAssertEqual(without.rows.map(\.id), projects.rows.map(\.id).filter { !["/Projects/Example.swift", "/Projects/Empty"].contains($0) })
        XCTAssertEqual(without.defaultRows.count, projects.defaultRows.count - 2)
        XCTAssertEqual(projects.removing([]).rows.count, projects.rows.count)
        XCTAssertEqual(MoveDestinationPicker.ancestors(of: "/srv/www/site").map(\.path), ["/srv", "/srv/www", "/srv/www/site"])
        XCTAssertEqual(MoveDestinationPicker.ancestors(of: "/").map(\.path), [])
    }
}

/// A server that answers a move or a deletion as it was told to.
private actor ScriptedManager: FakeFileService, RemoteFileManaging, RemoteFolderCreating {
    private var creating: CheckedContinuation<Void, any Error>?
    var isCreating: Bool { creating != nil }
    func createFolder(profile: ConnectionProfile, directory: String, name: String) async throws {
        try await withCheckedThrowingContinuation { creating = $0 }
    }
    func finishCreating(_ result: Result<Void, any Error>) { creating?.resume(with: result); creating = nil }
    private var answered: [RemoteMoveResult?] = [], outcome = RemoteDeleteOutcome()
    func stop(after answered: [RemoteMoveResult?]) { self.answered = answered }
    func delete(giving outcome: RemoteDeleteOutcome) { self.outcome = outcome }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { .init(path: path, entries: []) }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { Data() }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { .init(name: RemotePath.name(of: path), path: path, kind: .file) }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        throw RemoteFileError.connectionEnded
    }
    func deleteItems(profile: ConnectionProfile, items: [RemoteDeleteItem], progress: @escaping RemoteDeleteProgressHandler) async throws -> RemoteDeleteOutcome { outcome }
    func moveItems(profile: ConnectionProfile, moves: [RemoteMove]) async throws -> [RemoteMoveResult] {
        throw RemoteMoveInterruption(results: answered, underlying: RemoteFileError.connectionEnded)
    }
}
#endif
