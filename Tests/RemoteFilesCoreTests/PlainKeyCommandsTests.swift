#if os(iOS)
import XCTest
import UIKit
import SwiftUI
import RemoteFilesCore
@testable import RemoteFilesUI

@MainActor final class PlainKeyCommandsTests: XCTestCase {
    // A hosted focus wait returned after 14 seconds with the required state. These tests
    // assert responder ownership, not a five-second performance target. See docs/CI_HISTORY.md.
    private let focusTimeout: TimeInterval = 30

    func testRetainedBackCommandsCanRepeatAtDepthOne() throws {
        let model = try AppModel(directory: temporaryURL())
        model.routes = [.folder(UUID(), "/")]
        let back = try XCTUnwrap(AppNavigation.stackBack(model))
        back(); back()
        XCTAssertTrue(model.routes.isEmpty)
        XCTAssertNil(AppNavigation.stackBack(model))

        var path = NavigationPath()
        path.append("one")
        let binding = Binding(get: { path }, set: { path = $0 })
        let offline = try XCTUnwrap(OfflineFilesView.back(binding))
        offline(); offline()
        XCTAssertTrue(path.isEmpty)
        XCTAssertNil(OfflineFilesView.back(binding))
    }

    func testArrowsMoveSelectionAndStopAtEitherEnd() {
        let rows = ["a", "b", "c"].map { FolderRow(.init(name: $0, path: $0, kind: .file)) }
        var cursor = FolderCursor()
        func move(_ delta: Int) -> String? {
            cursor.move(delta, count: rows.count) { rows[$0].pathKey }
            return cursor.key?.path
        }
        XCTAssertEqual(move(1), "a", "Down starts at the top")
        XCTAssertEqual(move(-1), "a", "Up stops at the top")
        XCTAssertEqual(move(1), "b")
        XCTAssertEqual(move(-1), "a")
        cursor = FolderCursor()
        XCTAssertEqual(move(-1), "c", "Up starts at the bottom")
        XCTAssertEqual(move(1), "c", "Down stops at the bottom")
        cursor.reconcile(Array(rows.prefix(2)))
        XCTAssertNil(cursor.key)
        XCTAssertEqual(move(1), "a", "A filtered-out selection starts again")
        cursor.move(1, count: 0) { _ in XCTFail("An empty list has no key"); return RemotePathKey("") }
        XCTAssertNil(cursor.key)
    }

    func testEscapeClosesFindFirstAndThenLeavesFullScreen() {
        var did: [String] = []
        var reader = ReaderCommandActions(context: "reader", closeFind: { did.append("find") },
                                          toggleFullScreen: { did.append("full screen") })
        reader.isFullScreen = true
        reader.escape?()
        reader.closeFind = nil
        reader.escape?()
        XCTAssertEqual(did, ["find", "full screen"])
        reader.isFullScreen = false
        XCTAssertNil(reader.escape, "with the bars showing and Find closed, Escape is left to the system")
        XCTAssertNotEqual(reader, ReaderCommandActions(context: "reader", toggleFullScreen: {}, isFullScreen: true),
                          "the menu's Enter and Exit Full Screen follow the reader")
    }

    // XCTest types Escape as text. Exercise UIKit's installed command and the real app delegate
    // in each SwiftUI presentation, including the states in which Escape must pass through.
    func testEscapeCancelsQuickOpenAndLeavesEditorFullScreenOnlyWhenInFront() throws {
        let model = try AppModel(directory: temporaryURL())
        let root = UIViewController(), window = try TestWindow.show(root)
        defer { window.close() }
        let delegate = RemoteFilesAppDelegate()
        PlainKeyCommands.shared.attach(root)
        func escape(in sheet: UIViewController) throws -> UIKeyCommand {
            let key = try XCTUnwrap(sheet.keyCommands?.first { $0.input == UIKeyCommand.inputEscape })
            XCTAssertEqual(key.action, #selector(RemoteFilesAppDelegate.closeReaderFind(_:)))
            XCTAssertTrue(key.wantsPriorityOverSystemBehavior)
            return key
        }
        model.sheet = .quickOpen
        let quick = UIHostingController(rootView: NavigationStack { QuickOpenView(model: model) })
        present(quick, from: root)
        let cancel = try escape(in: quick)
        XCTAssertTrue(delegate.responds(to: cancel.action))
        delegate.closeReaderFind(cancel)
        XCTAssertNil(model.sheet)
        dismiss(quick)

        let profile = ConnectionProfile(name: "Demo", host: "demo.invalid", username: "demo", identityID: UUID())
        let entry = RemoteEntry(name: "test.txt", path: "/test.txt", kind: .file)
        let file = AppModel.FullScreenFile(connectionID: profile.id, path: entry.path)
        model.fullScreenFile = file
        let editor = UIHostingController(rootView: DocumentEditorView(model: model, profile: profile, entry: entry,
            document: .init(text: "test", format: .init(), version: nil), fullScreen: model.fullScreen(file)) { _, _ in })
        present(editor, from: root)
        let exit = try escape(in: editor)
        XCTAssertTrue(delegate.responds(to: exit.action))
        let cover = UIViewController()
        present(cover, from: editor)
        XCTAssertFalse(delegate.responds(to: exit.action))
        XCTAssertEqual(model.fullScreenFile, file)
        dismiss(cover)
        delegate.closeReaderFind(exit)
        XCTAssertNil(model.fullScreenFile)
        XCTAssertNotNil(editor.view.window)
        dismiss(editor)
    }

    func testPresentationKeysFollowTheFrontmostSheetAndYieldToFindAndAlerts() throws {
        let root = UIViewController(), sheet = UIViewController(), window = try TestWindow.show(root)
        defer { window.close() }
        let keys = PlainKeyCommands(), host = PresentationKeyHost.Controller()
        keys.attach(root)
        var enabled = true, escapeAllowed = true, ran = ""
        host.enabled = { enabled }
        host.update([.init("Exit Full Screen", UIKeyCommand.inputEscape, when: { escapeAllowed }) { ran = "escape" },
                     .init("Go to Line…", "l", .command) { ran = "line" }])
        sheet.addChild(host); sheet.view.addSubview(host.view); host.didMove(toParent: sheet)
        present(sheet, from: root)
        keys.register(host)
        XCTAssertTrue(keys.frontmostPresentation === host)
        let escape = try XCTUnwrap(sheet.keyCommands?.first { $0.input == UIKeyCommand.inputEscape })
        let line = try XCTUnwrap(sheet.keyCommands?.first { $0.input == "l" && $0.modifierFlags == .command })
        XCTAssertTrue(escape.wantsPriorityOverSystemBehavior)
        let action = try XCTUnwrap(escape.action)
        XCTAssertTrue(keys.canPerform(action))
        keys.frontmostCloseFind?()
        XCTAssertEqual(ran, "escape")
        // A per-key predicate (such as active IME marked text) declines Escape without blocking other shortcuts.
        escapeAllowed = false
        XCTAssertFalse(keys.canPerform(action))
        XCTAssertTrue(keys.frontmostPresentation === host)
        host.performKey(line)
        XCTAssertEqual(ran, "line")
        escapeAllowed = true
        enabled = false
        XCTAssertFalse(keys.canPerform(action))
        XCTAssertNil(keys.frontmostPresentation)
        enabled = true
        let alert = UIViewController()
        present(alert, from: sheet)
        XCTAssertNil(keys.frontmostPresentation)
        dismiss(alert)
        XCTAssertTrue(keys.frontmostPresentation === host)
        host.detach()
        XCTAssertNil(keys.frontmostPresentation)
        XCTAssertFalse(sheet.keyCommands?.contains(escape) == true)
        dismiss(sheet)
    }

    func testCommandsAreInstalledOnceWithPriority() {
        let keys = PlainKeyCommands(), root = UIViewController()
        keys.attach(root)
        keys.attach(root)
        let commands = root.keyCommands ?? []
        XCTAssertEqual(commands.compactMap(\.input).sorted(),
                       ["\t", "\t", "\r", UIKeyCommand.inputDownArrow, UIKeyCommand.inputEscape, UIKeyCommand.inputUpArrow].sorted())
        XCTAssertEqual(commands.filter { $0.input == "\t" }.map(\.modifierFlags), [[], .shift])
        XCTAssertTrue(commands.allSatisfy { $0.modifierFlags.isEmpty || $0.input == "\t" })
        // The iPad focus engine and text fields would otherwise take these keys first.
        XCTAssertTrue(commands.allSatisfy(\.wantsPriorityOverSystemBehavior))
        XCTAssertEqual(Set(commands.map(\.title)), ["", "Select Next", "Select Previous", "Open Selection", "Close Find"])
    }

    func testKeysActOnlyForAvailableActionsInTheFrontmostContent() {
        let keys = PlainKeyCommands(), root = UIViewController()
        XCTAssertFalse(keys.canPerform(next), "Nothing acts before a window attaches")
        keys.attach(root)
        XCTAssertFalse(keys.canPerform(next), "No folder is published yet")
        XCTAssertFalse(keys.canPerform(escape))

        keys.folder = folder(move: true, open: false)
        XCTAssertTrue(keys.canPerform(next))
        XCTAssertTrue(keys.canPerform(previous))
        XCTAssertFalse(keys.canPerform(open), "Return waits for a selection")
        XCTAssertFalse(keys.canPerform(escape), "Escape waits for an open Find")
        keys.folder = folder(move: true, open: true); keys.closeFind = {}
        XCTAssertTrue(keys.canPerform(open))
        XCTAssertTrue(keys.canPerform(escape))
        XCTAssertFalse(keys.canPerform(#selector(RemoteFilesAppDelegate.noticeTab(_:))))

        // With nothing presented, Escape closes the root's reader's Find, never Offline Files'.
        var closed = ""
        keys.closeFind = { closed = "root" }
        keys.setOfflineReader(UUID(), ReaderCommandActions(context: "offline", closeFind: { closed = "offline" }), in: UUID())
        keys.frontmostCloseFind?()
        XCTAssertEqual(closed, "root")
        keys.closeFind = nil
        XCTAssertNil(keys.frontmostCloseFind)
        XCTAssertFalse(keys.canPerform(escape))

    }

    func testFocusMovedWithTabKeepsArrowsAndReturnButNotRestoredFocus() {
        let keys = PlainKeyCommands(), root = UIViewController()
        keys.attach(root)
        keys.folder = folder(move: true, open: true); keys.closeFind = {}

        // Focus the system restores after an alert, or an arrow that reached the focus engine while
        // the folder loaded, leaves the arrows with the folder.
        keys.focusMoved(to: true)
        XCTAssertTrue(keys.canPerform(next) && keys.canPerform(open))

        // Focus moved with Tab, or then with the arrows, keeps them until it leaves; Escape still closes Find.
        keys.tabPressed()
        keys.focusMoved(to: true)
        XCTAssertFalse(keys.canPerform(next) || keys.canPerform(previous) || keys.canPerform(open))
        XCTAssertTrue(keys.canPerform(escape))
        keys.focusMoved(to: true)
        XCTAssertFalse(keys.canPerform(next))
        keys.focusMoved(to: false)
        XCTAssertTrue(keys.canPerform(next) && keys.canPerform(open))
    }

    func testTextFieldsBeingEditedKeepArrowsAndReturnAndSearchFieldsKeepEscape() {
        let keys = PlainKeyCommands(), root = UIViewController()
        keys.attach(root)
        keys.folder = folder(move: true, open: true); keys.closeFind = {}
        func edit(_ field: UITextField, _ name: Notification.Name) { NotificationCenter.default.post(name: name, object: field) }

        let find = UITextField()
        edit(find, UITextField.textDidBeginEditingNotification)
        XCTAssertFalse(keys.canPerform(next) || keys.canPerform(previous) || keys.canPerform(open), "The Find field keeps the arrows and Return")
        XCTAssertTrue(keys.canPerform(escape), "Escape closes Find from its own field")
        edit(find, UITextField.textDidEndEditingNotification)
        XCTAssertTrue(keys.canPerform(next) && keys.canPerform(open))

        let search = UISearchTextField()
        edit(search, UITextField.textDidBeginEditingNotification)
        XCTAssertFalse(keys.canPerform(escape) || keys.canPerform(next) || keys.canPerform(open), "The folder's search field keeps its keys")
        edit(find, UITextField.textDidEndEditingNotification)
        XCTAssertFalse(keys.canPerform(escape), "Another field ending doesn't end this one")
        edit(search, UITextField.textDidEndEditingNotification)
        XCTAssertTrue(keys.canPerform(escape) && keys.canPerform(next))
    }

    /// Nothing published inside the Offline Files sheet reaches the scene's commands, so its keys
    /// are key commands on the sheet, installed while it shows and declined while unavailable.
    func testOfflineFilesSheetTakesItsKeysWhileItShows() throws {
        let keys = PlainKeyCommands(), root = UIViewController(), sheet = UIViewController()
        let window = try TestWindow.show(root)
        defer { window.close() }
        keys.attach(root)
        present(sheet, from: root)
        XCTAssertTrue(root.presentedViewController === sheet)
        let scope = UUID()
        keys.attachOfflineFiles(sheet, in: scope)
        let titles = { Set(sheet.keyCommands?.map(\.title) ?? []) }
        XCTAssertEqual(titles(), ["Close Find", "Back", "Find", "Find Next", "Find Previous", "Show Source", "Headings…"], "The sheet's keys are installed as soon as it shows")
        XCTAssertTrue(sheet.keyCommands?.allSatisfy(\.wantsPriorityOverSystemBehavior) == true)
        XCTAssertFalse(keys.canPerform(find) || keys.canPerform(escape) || keys.canPerform(back), "Nothing to act on, so every key declines")

        var ran = ""
        keys.setOfflineBack({ ran = "back" }, in: scope)
        XCTAssertTrue(keys.canPerform(back))
        keys.frontmostOfflineBack?(); XCTAssertEqual(ran, "back")

        // The system Find items act on the sheet's reader while it is in front, else the scene's.
        let sceneReader = SystemFindRouter.shared.reader
        defer { SystemFindRouter.shared.reader = sceneReader }
        SystemFindRouter.shared.reader = ReaderCommandActions(context: "scene", find: { ran = "scene" })
        XCTAssertNil(keys.frontmostReader, "The sheet in front with no reader hides the scene's")

        let reader = UUID()
        var actions = ReaderCommandActions(context: "offline|a", find: { ran = "find" }, toggleSource: { ran = "source" })
        keys.setOfflineReader(reader, actions, in: scope)
        XCTAssertEqual(sheet.keyCommands?.count, 7, "Handing over keeps each key installed once")
        XCTAssertTrue(keys.canPerform(find) && keys.canPerform(toggleSource))
        XCTAssertFalse(keys.canPerform(findNext) || keys.canPerform(escape), "Keys for actions the reader lacks decline; Escape waits for Find")
        keys.frontmostOfflineReader?.find?(); XCTAssertEqual(ran, "find")
        keys.frontmostReader?.find?(); XCTAssertEqual(ran, "find")

        actions.findNext = {}; actions.closeFind = { ran = "close" }; actions.showsSource = true
        keys.setOfflineReader(reader, actions, in: scope)
        XCTAssertTrue(titles().contains("Show Rendered") && !titles().contains("Show Source"), "The source key's title follows the reader")
        XCTAssertTrue(keys.canPerform(escape) && keys.canPerform(findNext))
        keys.frontmostCloseFind?(); XCTAssertEqual(ran, "close")

        // Something presented over the sheet keeps the keys.
        let headings = UIViewController()
        present(headings, from: sheet)
        XCTAssertTrue(sheet.presentedViewController === headings)
        XCTAssertFalse(keys.canPerform(find) || keys.canPerform(escape) || keys.canPerform(back))
        XCTAssertNil(keys.frontmostOfflineReader)
        XCTAssertNil(keys.frontmostReader, "A covering sheet must not restore the scene's Find actions")
        dismiss(headings)
        XCTAssertNil(sheet.presentedViewController)
        XCTAssertTrue(keys.canPerform(find) && keys.canPerform(back))

        // A reader pushed over another keeps its commands when the first hands over nil after it.
        let second = UUID()
        keys.setOfflineReader(second, ReaderCommandActions(context: "offline|b", find: { ran = "second" }), in: scope)
        keys.setOfflineReader(reader, nil, in: scope)
        keys.frontmostOfflineReader?.find?(); XCTAssertEqual(ran, "second")

        // A reader leaving the screen leaves the keys declining; the sheet closing removes them.
        keys.setOfflineReader(second, nil, in: scope)
        XCTAssertFalse(keys.canPerform(find))
        XCTAssertEqual(sheet.keyCommands?.count, 7)
        keys.removeOfflineFiles(scope)
        XCTAssertEqual(sheet.keyCommands ?? [], [])
        keys.frontmostReader?.find?(); XCTAssertEqual(ran, "scene", "With the sheet gone, the Find items act on the scene's reader")
        dismiss(sheet)
        XCTAssertNil(root.presentedViewController)
    }
    func testOfflineCommandsFollowTheirWindowAndInstallAfterActionsArrive() throws {
        let keys = PlainKeyCommands()
        let first = UIViewController(), second = UIViewController()
        let windows = try [first, second].map { try TestWindow.show($0) }
        defer { windows.reversed().forEach { $0.close() } }
        let firstSheet = UIViewController(), secondSheet = UIViewController()
        present(firstSheet, from: first)
        present(secondSheet, from: second)
        let firstScope = UUID(), secondScope = UUID(), reader = UUID()
        var ran = ""
        // SwiftUI can publish actions before the presentation appears, with another root active.
        keys.attach(second)
        keys.setOfflineReader(reader, ReaderCommandActions(context: "first", find: { ran = "first find" },
                                                          closeFind: { ran = "first close" }), in: firstScope)
        keys.attachOfflineFiles(firstSheet, in: firstScope)
        XCTAssertEqual(firstSheet.keyCommands?.count, 7)
        XCTAssertFalse(keys.offlineFilesShows, "Another window's offline sheet does not cover this one")
        XCTAssertFalse(keys.canPerform(find) || keys.canPerform(escape))
        keys.attach(first)
        XCTAssertTrue(keys.canPerform(find) && keys.canPerform(escape))
        keys.frontmostCloseFind?(); XCTAssertEqual(ran, "first close")

        keys.setOfflineReader(reader, ReaderCommandActions(context: "second", find: { ran = "second find" }), in: secondScope)
        keys.attachOfflineFiles(secondSheet, in: secondScope)
        keys.attach(second)
        keys.frontmostReader?.find?(); XCTAssertEqual(ran, "second find")
        XCTAssertFalse(keys.canPerform(escape), "The other window's open Find cannot consume Escape here")
        keys.attach(first)
        keys.frontmostReader?.find?(); XCTAssertEqual(ran, "first find")
        XCTAssertTrue(keys.canPerform(escape))
        keys.removeOfflineFiles(secondScope)
        XCTAssertTrue(keys.canPerform(find) && keys.canPerform(escape), "Closing another sheet preserves this one's actions")
        XCTAssertEqual(firstSheet.keyCommands?.count, 7)
        keys.removeOfflineFiles(firstScope)
    }

    func testFindRelinquishesFocusWhenCoveredAndCanBeFocusedAgain() throws {
        let navigation = ReaderNavigationState()
        navigation.startFind()
        navigation.query = "paragraph"
        let host = UIHostingController(rootView: ReaderFindBar(navigation: navigation, inSource: false, isCovered: false))
        let window = try TestWindow.show(host)
        defer { window.close() }
        func awaitFocus(_ expected: Bool, covered: Bool = false, phase: String) {
            let started = ProcessInfo.processInfo.systemUptime
            func record(_ point: String) {
                let field = host.view.views(UITextField.self).first
                print("Find focus \(phase) \(point): elapsed=\(ProcessInfo.processInfo.systemUptime - started), "
                      + "field=\(field != nil), attached=\(field?.window != nil), "
                      + "firstResponder=\(String(describing: field?.isFirstResponder)), "
                      + "keyWindow=\(window.isKeyWindow), request=\(navigation.findFocusRequest), "
                      + "cancelEnabled=\(String(describing: host.view.views(FindCancelResponder.KeyView.self).first?.canBecomeFirstResponder))")
            }
            XCTContext.runActivity(named: phase) { _ in
                record("start")
                let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    host.view.views(UITextField.self).first?.isFirstResponder == expected
                        && host.view.views(FindCancelResponder.KeyView.self).first?.canBecomeFirstResponder == !covered
                }, object: nil)
                changed.expectationDescription = "\(phase): Find field first responder == \(expected), covered == \(covered)"
                wait(for: [changed], timeout: focusTimeout)
                record("end")
            }
        }
        awaitFocus(true, phase: "Initial Find focus")
        host.rootView = ReaderFindBar(navigation: navigation, inSource: false, isCovered: true)
        awaitFocus(false, covered: true, phase: "Headings relinquishes Find focus")
        XCTAssertTrue(navigation.isFinding, "Covering Find keeps the bar and query for its return")
        XCTAssertEqual(navigation.query, "paragraph")
        host.rootView = ReaderFindBar(navigation: navigation, inSource: false, isCovered: false)
        // Uncovering starts dismissal; the reader requests focus only when it completes.
        awaitFocus(false, phase: "Uncovered Find waits for an editing request")
        navigation.startFind()
        awaitFocus(true, phase: "Explicit Find request restores editing focus")
        XCTAssertEqual(try XCTUnwrap(host.view.views(UITextField.self).first).text, "paragraph")
    }

    func testFindRestoresANativeEscapeResponderAfterHeadings() throws {
        let navigation = ReaderNavigationState()
        navigation.startFind()
        navigation.query = "paragraph"
        let host = UIHostingController(rootView: ReaderFindBar(navigation: navigation, inSource: false, isCovered: false))
        let window = try TestWindow.show(host)
        defer { window.close() }
        host.loadViewIfNeeded()
        let attached = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            host.view.views(FindCancelResponder.KeyView.self).first?.window != nil && host.view.views(UITextField.self).first?.isFirstResponder == true
        }, object: nil)
        attached.expectationDescription = "Find is attached and its initial editing focus has arrived"
        wait(for: [attached], timeout: focusTimeout)
        host.rootView = ReaderFindBar(navigation: navigation, inSource: false, isCovered: true)
        // Assigning rootView only schedules a SwiftUI update. Wait for that update and the
        // initial text-field focus to settle before starting the presentation lifecycle.
        let covered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            host.view.views(FindCancelResponder.KeyView.self).first?.canBecomeFirstResponder == false
                && host.view.views(UITextField.self).first?.isFirstResponder == false
        }, object: nil)
        covered.expectationDescription = "Covered Find has relinquished editing and cancel focus"
        wait(for: [covered], timeout: focusTimeout)
        let headings = UIViewController()
        present(headings, from: host)
        dismiss(headings)
        host.rootView = ReaderFindBar(navigation: navigation, inSource: false, isCovered: false)
        let uncovered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            host.view.views(FindCancelResponder.KeyView.self).first?.canBecomeFirstResponder == true
                && host.view.views(UITextField.self).first?.isFirstResponder == false
        }, object: nil)
        uncovered.expectationDescription = "Uncovered Find has applied its enabled state before restoration"
        wait(for: [uncovered], timeout: focusTimeout)
        navigation.restoreFindKeyboard()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            host.view.views(FindCancelResponder.KeyView.self).first?.isFirstResponder == true
        }, object: nil)
        restored.expectationDescription = "Headings dismissal restores Find's native Escape responder"
        wait(for: [restored], timeout: focusTimeout)
        XCTAssertEqual(navigation.query, "paragraph")
        let key = try XCTUnwrap(host.view.views(FindCancelResponder.KeyView.self).first?.keyCommands?.first)
        XCTAssertEqual(key.input, UIKeyCommand.inputEscape)
        let action = try XCTUnwrap(key.action)
        XCTAssertTrue(UIApplication.shared.sendAction(action, to: nil, from: key, for: nil))
        XCTAssertFalse(navigation.isFinding, "Escape reaches Find through the restored responder chain")
        XCTAssertTrue(window.rootViewController === host, "Cancelling Find preserves the reader")
    }

    private func present(_ controller: UIViewController, from presenter: UIViewController) {
        // presentedViewController is set before UIKit attaches the view to a window. Production
        // registers in viewDidAppear, so exercise the same completed presentation lifecycle.
        let completed = expectation(description: "Presentation completed")
        presenter.present(controller, animated: false) { completed.fulfill() }
        wait(for: [completed], timeout: 5)
        XCTAssertNotNil(controller.viewIfLoaded?.window, "Commands register after the sheet is in its window")
    }

    private func dismiss(_ controller: UIViewController) {
        let completed = expectation(description: "Dismissal completed")
        controller.dismiss(animated: false) { completed.fulfill() }
        wait(for: [completed], timeout: 5)
    }

    func testAppDelegateDeclinesTabSoItStillMovesFocus() {
        XCTAssertFalse(RemoteFilesAppDelegate().responds(to: #selector(RemoteFilesAppDelegate.noticeTab(_:))))
        XCTAssertTrue(RemoteFilesAppDelegate().responds(to: #selector(UIResponder.find(_:))))
    }

    private let escape = #selector(RemoteFilesAppDelegate.closeReaderFind(_:))
    private let next = #selector(RemoteFilesAppDelegate.selectNextFolderRow(_:))
    private let previous = #selector(RemoteFilesAppDelegate.selectPreviousFolderRow(_:))
    private let open = #selector(RemoteFilesAppDelegate.openSelectedFolderRow(_:))
    private let find = #selector(RemoteFilesAppDelegate.findInOfflineReader(_:))
    private let findNext = #selector(RemoteFilesAppDelegate.findNextInOfflineReader(_:))
    private let toggleSource = #selector(RemoteFilesAppDelegate.toggleOfflineReaderSource(_:))
    private let back = #selector(RemoteFilesAppDelegate.goBackInOfflineFiles(_:))
    private func folder(move: Bool, open: Bool) -> FolderCommandActions {
        FolderCommandActions(context: "test", refresh: {}, search: {}, toggleHidden: {}, showsHidden: false,
                             moveSelection: move ? { _ in } : nil, openSelection: open ? {} : nil)
    }
}

@MainActor final class KeyboardFileManagementTests: XCTestCase {
    private struct Probe: View {
        @FocusedValue(\.folderCommands) var folder
        @FocusedValue(\.keyboardCommandsCovered) var covered
        let keys: PlainKeyCommands
        var body: some View {
            Color.clear.onChange(of: keys.frontmostFolder(folder, covered: covered), initial: true) { _, value in
                keys.folder = value
            }
        }
    }
    private let keys = PlainKeyCommands()
    private let profile = ConnectionProfile(name: "Files", host: "files.invalid", username: "files", identityID: UUID())

    private func show(_ path: String, service: any RemoteFileService = DemoRemoteFileService(delayNanoseconds: 0)) async throws
        -> (AppModel, TestWindow) {
        let model = try AppModel(directory: temporaryURL(), fileService: service)
        model.metadata.connections = [profile]
        try await model.saveAndLoad()
        model.routes = [.folder(profile.id, path)]
        let profile = profile
        let window = try TestWindow.show(NavigationStack {
            FolderView(model: model, profile: profile, requestedPath: path)
        }.background { Probe(keys: keys) })
        do {
            keys.attach(try XCTUnwrap(window.rootViewController))
            try await waitUntil("the current folder's commands") { self.keys.canPerformFileCommand(.copyPath) }
            return (model, window)
        } catch {
            window.close()
            throw error
        }
    }

    private func presentedAlert(in window: UIWindow) async throws -> UIAlertController {
        try await waitUntil("the question to finish presenting") {
            guard let alert = window.rootViewController?.presentedViewController as? UIAlertController else { return false }
            return alert.viewIfLoaded?.window != nil && !alert.isBeingPresented && alert.transitionCoordinator == nil
        }
        return try XCTUnwrap(window.rootViewController?.presentedViewController as? UIAlertController)
    }
    private func dismiss(_ alert: UIAlertController) async {
        await withCheckedContinuation { continuation in
            alert.dismiss(animated: false) { continuation.resume() }
        }
    }

    func testEveryCommandYieldsToCoveredContentOfflineFilesEditingAndTabFocus() async throws {
        struct Host: View {
            let folder: FolderCommandActions, keys: PlainKeyCommands
            let covered: Bool
            var body: some View {
                ZStack {
                    Color.clear.focusedSceneValue(\.folderCommands, folder)
                    if covered { Color.clear.coversKeyboardCommands() }
                    Probe(keys: keys)
                }
            }
        }
        let commands = FolderFileCommand.allCases
        var ran: [FolderFileCommand] = []
        let folder = FolderCommandActions(context: "folder", refresh: {}, search: {}, toggleHidden: {}, showsHidden: false,
                                          fileCommands: Set(commands), performFileCommand: { ran.append($0) })
        let root = UIHostingController(rootView: Host(folder: folder, keys: keys, covered: false))
        let window = try TestWindow.show(root)
        defer { window.close() }
        keys.attach(root)
        func check(_ enabled: Bool, line: UInt = #line) {
            ran.removeAll()
            for command in commands {
                XCTAssertEqual(keys.canPerformFileCommand(command), enabled, "\(command)", line: line)
                keys.performFileCommand(command)
            }
            XCTAssertEqual(ran, enabled ? commands : [], line: line)
        }
        try await waitUntil("the published commands") { self.keys.folder != nil }
        check(true)
        root.rootView = Host(folder: folder, keys: keys, covered: true)
        try await waitUntil("the cover to suppress the commands") { self.keys.folder == nil }
        check(false)
        root.rootView = Host(folder: folder, keys: keys, covered: false)
        try await waitUntil("the cover to leave") { self.keys.folder != nil }
        check(true)
        for field in [UITextField(), UISearchTextField(), UITextView()] as [UIView] {
            let textView = field is UITextView
            NotificationCenter.default.post(name: textView ? UITextView.textDidBeginEditingNotification : UITextField.textDidBeginEditingNotification, object: field)
            check(false)
            NotificationCenter.default.post(name: textView ? UITextView.textDidEndEditingNotification : UITextField.textDidEndEditingNotification, object: field)
            check(true)
        }
        keys.tabPressed(); keys.focusMoved(to: true)
        check(false)
        keys.focusMoved(to: false)
        let scope = UUID()
        keys.attachOfflineFiles(root, in: scope)
        check(false)
        keys.removeOfflineFiles(scope)
        check(true)
    }

    func testSystemSelectAllAndEscapeRespectTheSearchResponder() throws {
        let root = UIViewController(), window = try TestWindow.show(root)
        defer { window.close() }
        let keys = PlainKeyCommands.shared, delegate = RemoteFilesAppDelegate()
        keys.attach(root)
        let previous = keys.folder, close = keys.closeFind
        defer { keys.folder = previous; keys.closeFind = close }
        var selected = false
        keys.closeFind = nil
        keys.folder = FolderCommandActions(context: "folder", refresh: {}, search: {}, toggleHidden: {}, showsHidden: false,
                                           cancelSelection: { selected = false }, fileCommands: [.selectAll],
                                           performFileCommand: { selected = $0 == .selectAll })
        let action = #selector(UIResponder.selectAll(_:))
        XCTAssertTrue(delegate.responds(to: action))
        delegate.selectAll(nil)
        XCTAssertTrue(selected)
        delegate.closeReaderFind(nil)
        XCTAssertFalse(selected)
        let search = UISearchTextField()
        root.view.addSubview(search)
        XCTAssertTrue(search.becomeFirstResponder())
        XCTAssertFalse(delegate.responds(to: action))
        delegate.selectAll(nil)
        XCTAssertFalse(selected)
        XCTAssertNil(keys.frontmostCloseFind)
        search.resignFirstResponder()
        keys.folder?.fileCommands = []
        XCTAssertFalse(delegate.responds(to: action))
    }

    func testDeleteUsesTheCurrentCursorAndLeavesConfirmationInCharge() async throws {
        let (model, window) = try await show("/Projects/Reports")
        defer { window.close() }
        let move = try XCTUnwrap(keys.folder?.moveSelection)
        move(1)
        try await waitUntil("a focused directory") { self.keys.canPerformFileCommand(.rename) }
        XCTAssertFalse(keys.canPerformFileCommand(.download))
        move(1)
        try await waitUntil("a focused file") { self.keys.canPerformFileCommand(.download) }
        let retained = try XCTUnwrap(keys.folder?.performFileCommand)
        move(1)
        retained(.delete)
        retained(.transfers)
        let alert = try await presentedAlert(in: window)
        XCTAssertTrue(alert.message?.contains("/Projects/Reports/Linked notes.md") == true)
        XCTAssertEqual(alert.actions.map(\.style), [.destructive, .cancel])
        XCTAssertNotEqual(alert.preferredAction?.style, .destructive)
        XCTAssertFalse(keys.canPerform(try XCTUnwrap(keys.open.action)))
        XCTAssertFalse(keys.canPerform(try XCTUnwrap(keys.escape.action)))
        XCTAssertFalse(RemoteFilesAppDelegate().responds(to: #selector(RemoteFilesAppDelegate.noticeTab(_:))))
        for command in FolderFileCommand.allCases { XCTAssertFalse(keys.canPerformFileCommand(command)) }
        await dismiss(alert)
        XCTAssertNil(model.files.deletion)
        XCTAssertNil(model.sheet)
    }

    func testSelectAllReplacesHiddenMarksAndOnlyQueuesMatchingFiles() async throws {
        let (model, window) = try await show("/Projects")
        defer { window.close() }
        keys.performFileCommand(.selectAll)
        try await waitUntil("multiple marks") { self.keys.canPerformFileCommand(.delete) && !self.keys.canPerformFileCommand(.copyPath) }
        let bar = try XCTUnwrap(window.views(UISearchBar.self).first)
        func filter(_ text: String) {
            bar.text = text
            bar.delegate?.searchBar?(bar, textDidChange: text)
        }
        filter(".config")
        try await waitUntil("the hidden file to be excluded") { !self.keys.canPerformFileCommand(.selectAll) && self.keys.canPerformFileCommand(.delete) }
        keys.folder?.toggleHidden()
        try await waitUntil("the hidden file to become visible") { self.keys.canPerformFileCommand(.selectAll) }
        keys.performFileCommand(.selectAll)
        try await waitUntil("only the visible file to remain marked and downloadable") {
            self.keys.canPerformFileCommand(.rename) && self.keys.canPerformFileCommand(.download)
        }
        keys.performFileCommand(.download)
        try await waitUntil("the marked file to be queued") { model.downloads?.items.count == 1 }
        XCTAssertEqual(model.downloads?.items.map(\.path), ["/Projects/.config"])
        try await waitUntil("selection mode to end") { self.keys.folder?.cancelSelection == nil }
    }

    func testFolderOnlyMarksDisableDownloadAndSurviveARetainedCommand() async throws {
        let (model, window) = try await show("/Projects/Reports")
        defer { window.close() }
        keys.performFileCommand(.selectAll)
        try await waitUntil("the original mixed selection to allow Download") { self.keys.canPerformFileCommand(.download) }
        let retained = try XCTUnwrap(keys.folder?.performFileCommand)

        let bar = try XCTUnwrap(window.views(UISearchBar.self).first)
        bar.text = "2026"
        bar.delegate?.searchBar?(bar, textDidChange: "2026")
        try await waitUntil("only the 2026 directory visible, with the marked files hidden") {
            self.keys.canPerformFileCommand(.selectAll) && self.keys.canPerformFileCommand(.download)
                && window.views(UICollectionView.self).contains { list in
                    list.focusGroupIdentifier == "dev.iris.RemoteFiles.folder-rows"
                        && (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) } == 1
                }
        }
        keys.performFileCommand(.selectAll)
        try await waitUntil("only the directory marked") { self.keys.canPerformFileCommand(.rename) }
        XCTAssertFalse(keys.canPerformFileCommand(.download))
        keys.performFileCommand(.download)
        retained(.download)

        // Select All clears the cursor. Rename can only get this name from the surviving mark.
        keys.performFileCommand(.rename)
        let alert = try await presentedAlert(in: window)
        XCTAssertEqual(alert.title, "Rename")
        XCTAssertEqual(alert.textFields?.first?.text, "2026")
        XCTAssertTrue(try XCTUnwrap(model.downloads).items.isEmpty)
        await dismiss(alert)
    }

    func testDownloadSkipsDirectoriesAndKeepsTheCanonicalFolderForEachFile() async throws {
        let (model, window) = try await show("/Projects/Reports")
        defer { window.close() }
        keys.performFileCommand(.selectAll)
        try await waitUntil("the marked rows") { self.keys.canPerformFileCommand(.download) }
        keys.performFileCommand(.download)
        try await waitUntil("the eligible files") { model.downloads?.items.count == 3 }
        let items = try XCTUnwrap(model.downloads?.items)
        XCTAssertEqual(Set(items.map(\.filename)), ["Heading notes.md", "Linked notes.md", "Weekly review.md"])
        XCTAssertTrue(items.allSatisfy { $0.canonicalRoot == "/Projects/Reports" })
    }

    func testNewFolderOpensAnEmptyPromptAndBlocksOtherCommands() async throws {
        let (model, window) = try await show("/Projects/Reports")
        defer { window.close() }
        keys.performFileCommand(.newFolder)
        let alert = try await presentedAlert(in: window)
        XCTAssertEqual(alert.title, "New Folder")
        XCTAssertEqual(alert.textFields?.first?.text, "")
        XCTAssertEqual(alert.actions.map(\.style), [.default, .cancel])
        XCTAssertFalse(try XCTUnwrap(alert.actions.first).isEnabled)
        for action in FolderFileCommand.allCases { XCTAssertFalse(keys.canPerformFileCommand(action)) }
        await dismiss(alert)
        XCTAssertNil(model.sheet)
    }

    func testRenameStartsWithTheFocusedNameAndBlocksOtherCommands() async throws {
        let (model, window) = try await show("/Projects/Reports")
        defer { window.close() }
        try XCTUnwrap(keys.folder?.moveSelection)(1)
        try await waitUntil("a row to rename") { self.keys.canPerformFileCommand(.rename) }
        keys.performFileCommand(.rename)
        let alert = try await presentedAlert(in: window)
        XCTAssertEqual(alert.title, "Rename")
        XCTAssertEqual(alert.textFields?.first?.text, "2026")
        XCTAssertEqual(alert.actions.map(\.style), [.default, .cancel])
        XCTAssertFalse(try XCTUnwrap(alert.actions.first).isEnabled)
        for action in FolderFileCommand.allCases { XCTAssertFalse(keys.canPerformFileCommand(action)) }
        await dismiss(alert)
        XCTAssertNil(model.sheet)
    }

    func testSelectionDeleteAsksAboutEveryMarkedRowBeforeDoingAnyWork() async throws {
        let (model, window) = try await show("/Projects/Reports")
        defer { window.close() }
        keys.performFileCommand(.selectAll)
        try await waitUntil("the marked rows") { self.keys.canPerformFileCommand(.delete) }
        XCTAssertFalse(keys.canPerformFileCommand(.rename))
        keys.performFileCommand(.delete)
        let alert = try await presentedAlert(in: window)
        XCTAssertEqual(alert.title, "Delete 4 Items?")
        XCTAssertEqual(alert.actions.map(\.style), [.destructive, .cancel])
        await dismiss(alert)
        XCTAssertNil(model.files.deletion)
    }

    func testEmptyFolderAllowsCreationAndTransfersButDisconnectedCommandsAreInert() async throws {
        let (model, window) = try await show("/Projects/Empty")
        defer { window.close() }
        XCTAssertEqual(keys.folder?.fileCommands, [.newFolder, .upload, .copyPath, .transfers])
        let retained = try XCTUnwrap(keys.folder?.performFileCommand)
        model.connectionStates[profile.id] = "Disconnected"
        retained(.transfers)
        XCTAssertNil(model.sheet)
        try await waitUntil("the disconnected folder") { self.keys.folder?.fileCommands.isEmpty == true }
        model.markConnected(profile.id)
        try await waitUntil("the reconnected folder") { self.keys.canPerformFileCommand(.transfers) }
        keys.performFileCommand(.transfers)
        guard case .transfers = model.sheet else { return XCTFail("Expected the Transfers sheet") }
    }

    func testConflictLeavesCancelTabAndConfirmationWithTheDialog() async throws {
        struct Host: View {
            @State var prompt: TransferConflictPrompt?
            var body: some View {
                Color.clear.transferConflictDialog($prompt).onAppear {
                    prompt = .init(names: ["report.txt"], total: 2, resolve: { _ in XCTFail("No choice was made") }, cancel: {})
                }
            }
        }
        let root = UIHostingController(rootView: Host())
        let window = try TestWindow.show(root)
        defer { window.close() }
        keys.attach(root)
        keys.folder = FolderCommandActions(context: "folder", refresh: {}, search: {}, toggleHidden: {}, showsHidden: false,
                                           moveSelection: { _ in }, openSelection: {}, cancelSelection: {},
                                           fileCommands: Set(FolderFileCommand.allCases), performFileCommand: { _ in XCTFail() })
        let alert = try await presentedAlert(in: window)
        XCTAssertEqual(alert.actions.map(\.style), [.destructive, .default, .default, .cancel])
        XCTAssertNotEqual(alert.preferredAction?.style, .destructive)
        for key in [keys.open, keys.escape, keys.next, keys.previous] + keys.tabs {
            XCTAssertFalse(keys.canPerform(try XCTUnwrap(key.action)))
        }
        for command in FolderFileCommand.allCases {
            XCTAssertFalse(keys.canPerformFileCommand(command))
            keys.performFileCommand(command)
        }
        await dismiss(alert)
    }

    func testReadOnlyServiceCannotOfferWrites() async throws {
        struct ReadOnly: FakeFileService {
            func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
                .init(path: "/canonical", entries: [.init(name: "a", path: "/canonical/a", kind: .file)])
            }
            func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
                throw RemoteFileError.unsupportedFile
            }
        }
        let (_, window) = try await show(".", service: ReadOnly())
        defer { window.close() }
        keys.folder?.moveSelection?(1)
        try await waitUntil("the read-only file") { self.keys.canPerformFileCommand(.download) }
        XCTAssertEqual(keys.folder?.fileCommands, [.copyPath, .download])
    }
}
#endif
