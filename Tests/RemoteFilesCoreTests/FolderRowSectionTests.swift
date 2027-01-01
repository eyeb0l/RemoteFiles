#if os(iOS)
import XCTest
import SwiftUI
import UIKit
@testable import RemoteFilesCore
@testable import RemoteFilesUI

final class FolderRowSectionTests: XCTestCase {
    func testSectionsCoverEveryRowInOrderWithBoundedSizeAndCount() {
        for count in [0, 1, 31, 32, 33, 1_000, 1_024, 1_025, 4_096, 4_097, 10_000, 100_000, 250_000] {
            let sections = (0..<FolderRowSections.count(for: count)).map { FolderRowSections.rows(in: $0, of: count) }
            XCTAssertEqual(sections.flatMap { Array($0) }, Array(0..<count), "\(count) rows")
            XCTAssertFalse(sections.contains { $0.isEmpty }, "\(count) rows")
            let size = FolderRowSections.size(for: count)
            XCTAssertGreaterThanOrEqual(size * size, count)
            XCTAssertTrue(size == 32 || (size / 2) * (size / 2) < count, "\(count) rows use the smallest size that covers them")
        }
        XCTAssertEqual(FolderRowSections.size(for: 1_000), 32)
        XCTAssertEqual(FolderRowSections.size(for: 10_000), 128)
        XCTAssertEqual(FolderRowSections.count(for: 250_000), 489, "The listing limit stays within a few hundred sections")
    }

    /// Each revision replaces every section. A refresh that adds a row below the viewport must still
    /// leave the visible row where it was.
    @MainActor func testRefreshThatReplacesTheSectionsKeepsTheVisibleRow() async throws {
        let service = GrowingFolderService(count: 1_000)
        let model = try AppModel(directory: temporaryURL(), fileService: service)
        let profile = ConnectionProfile(name: "Rows", host: "fixture.invalid", username: "rows", identityID: UUID(), startingDirectory: "/rows")
        let window = try TestWindow.show(NavigationStack {
            FolderView(model: model, profile: profile, requestedPath: "/rows")
        })
        defer { window.close() }

        func total(_ list: UICollectionView) -> Int { (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) } }
        /// The first row whose top is in view, by its position among all rows, and its distance from the
        /// top. Only rows below the viewport change here, so the same position is the same row.
        func top(_ list: UICollectionView) -> (row: Int, y: CGFloat)? {
            let visibleTop = list.contentOffset.y + list.adjustedContentInset.top
            guard let path = list.indexPathsForVisibleItems.sorted().first(where: {
                (list.layoutAttributesForItem(at: $0)?.frame.minY ?? -.infinity) >= visibleTop
            }), let frame = list.layoutAttributesForItem(at: path)?.frame else { return nil }
            let before = (0..<path.section).reduce(0) { $0 + list.numberOfItems(inSection: $1) }
            return (before + path.item, frame.minY - list.contentOffset.y)
        }
        /// Waits for the layout to stop moving the top row.
        func settledTop(_ list: UICollectionView) async throws -> (row: Int, y: CGFloat) {
            var last = top(list), stableSince = ContinuousClock.now
            let deadline = ContinuousClock.now + .seconds(60)
            while ContinuousClock.now - stableSince < .milliseconds(500) {
                guard ContinuousClock.now < deadline else {
                    XCTFail("The folder's layout never settled")
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(20))
                let now = top(list)
                if now?.row != last?.row || now?.y != last?.y { last = now; stableSince = ContinuousClock.now }
            }
            return try XCTUnwrap(last)
        }

        var list: UICollectionView?
        try await waitUntil("rows") { list = window.views(UICollectionView.self).first; return list.map { total($0) == 1_000 && !$0.visibleCells.isEmpty } ?? false }
        let rows = try XCTUnwrap(list)
        XCTAssertGreaterThan(rows.numberOfSections, 1, "A thousand rows are split into sections")
        rows.setContentOffset(CGPoint(x: 0, y: (rows.contentSize.height - rows.bounds.height) / 2), animated: false)
        let before = try await settledTop(rows)
        XCTAssertGreaterThan(before.row, 100, "The list is scrolled well past its first section")

        try XCTUnwrap(rows.refreshControl).sendActions(for: .valueChanged)
        // Find the list again, so a list rebuilt by the refresh is measured rather than waited on.
        try await waitUntil("refreshed rows") { list = window.views(UICollectionView.self).first; return list.map { total($0) == 1_001 } ?? false }
        let after = try await settledTop(try XCTUnwrap(list))
        XCTAssertEqual(after.row, before.row, "The same row stays at the top")
        XCTAssertEqual(after.y, before.y, accuracy: 1, "at the same height")
    }

    /// A rename that finishes while a filter is still being applied takes over from it. The rows it shows
    /// are the filter's, and clearing the search must bring the rest of the folder back.
    @MainActor func testARenameThatOvertakesAFilterStillLetsTheSearchBeCleared() async throws {
        let service = RenamedFolderService()
        let model = try AppModel(directory: temporaryURL(), fileService: service)
        let profile = ConnectionProfile(name: "Rows", host: "fixture.invalid", username: "rows", identityID: UUID(), startingDirectory: "/rows")
        let window = try TestWindow.show(NavigationStack {
            FolderView(model: model, profile: profile, requestedPath: "/rows")
        })
        defer { window.close() }
        func shows(_ count: Int) -> Bool {
            window.views(UICollectionView.self).contains { list in
                (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) } == count
            }
        }
        try await waitUntil("the whole folder") { shows(601) && !window.views(UISearchBar.self).isEmpty }
        let bar = try XCTUnwrap(window.views(UISearchBar.self).first)
        func enter(_ query: String) {
            bar.text = query
            bar.delegate?.searchBar?(bar, textDidChange: query)
        }
        enter("File 000")
        // A folder this long waits 70 ms for typing to pause; the rename lands within that.
        try await Task.sleep(for: .milliseconds(20))
        await service.rename()
        model.files.noteMoved(profile.id, from: "/rows", [(from: "/rows/old.txt", to: "/rows/new.txt")])
        model.itemsChanged(on: profile.id, in: ["/rows"], gone: ["/rows/old.txt"])
        try await waitUntil("the filtered rows") { shows(10) }
        // The check that follows a rename finds the same rows, so nothing else puts the list right.
        await service.answerCheck()
        try await Task.sleep(for: .milliseconds(200))
        enter("")
        try await waitUntil("the whole folder again", within: .seconds(20)) { shows(601) }
    }
}

private actor RenamedFolderService: FakeFileService {
    private var last = "old.txt"
    private var holdsCheck = false
    /// The listing that follows waits, as a server's would, until the rename is on screen.
    func rename() { last = "new.txt"; holdsCheck = true }
    func answerCheck() { holdsCheck = false }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        while holdsCheck { try await Task.sleep(for: .milliseconds(5)) }
        let names = (0..<600).map { String(format: "File %04d.txt", $0) } + [last]
        return .init(path: path, entries: names.map { RemoteEntry(name: $0, path: path + "/" + $0, kind: .file, size: 1) })
    }
}

/// Lists a folder of `count` files, and one more, sorted last, each time after the first.
private actor GrowingFolderService: FakeFileService {
    private let count: Int
    private var listings = 0
    init(count: Int) { self.count = count }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        listings += 1
        let names = (0..<count).map { String(format: "File %04d.txt", $0) } + (listings > 1 ? ["Zulu.txt"] : [])
        return .init(path: path, entries: names.map { RemoteEntry(name: $0, path: path + "/" + $0, kind: .file, size: 1) })
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        .init(name: RemotePath.name(of: path), path: path, kind: .directory)
    }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { Data() }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        throw RemoteFileError.unavailable("Not used")
    }
}

/// A folder on screen while files are uploaded into it. The server answers each check only when a test says
/// so, always with what the folder held when the check began, as the slowest honest server would.
@MainActor final class FolderArrivalTests: XCTestCase {
    private let profile = ConnectionProfile(name: "Camera", host: "camera.invalid", username: "camera", identityID: UUID(), startingDirectory: "/in")
    private struct Screen { let service: ArrivalService, model: AppModel, window: TestWindow, commands: () -> FolderCommandActions? }

    private struct CommandsProbe: View {
        @FocusedValue(\.folderCommands) var commands
        let record: (FolderCommandActions?) -> Void
        var body: some View { Color.clear.onChange(of: commands, initial: true) { _, value in record(value) } }
    }
    private final class Commands { var value: FolderCommandActions? }

    private func open(_ names: [String] = ["a.txt", "b.txt", "c.txt"], assistive: Bool = false,
                      prepare: (AppModel) -> Void = { _ in }) async throws -> Screen {
        let service = ArrivalService(names), commands = Commands(), profile = profile
        let model = try AppModel(directory: temporaryURL(), fileService: service)
        await model.load()
        model.metadata.connections = [profile]
        try await model.saveAndLoad()
        model.routes = [.folder(profile.id, "/in")]
        prepare(model)
        let window = try TestWindow.show(NavigationStack {
            FolderView(model: model, profile: profile, requestedPath: "/in")
        }.environment(\.assumesAssistiveFocus, assistive).background { CommandsProbe { commands.value = $0 } })
        let screen = Screen(service: service, model: model, window: window) { commands.value }
        try await waitUntil("the folder") { self.shown(screen) == names.count && commands.value != nil }
        XCTAssertEqual(service.count.checks, 0)
        return screen
    }
    /// How many rows the list on screen has.
    private func shown(_ screen: Screen) -> Int? {
        screen.window.views(UICollectionView.self).first.map { list in
            (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) }
        }
    }
    private func names(_ screen: Screen) -> [String] {
        screen.model.cachedListing(profile.id, path: "/in")?.rows.map(\.entry.name) ?? []
    }
    private func wait(for names: [String], on screen: Screen, _ what: String, line: UInt = #line) async throws {
        try await waitUntil("\(what): \(self.names(screen))", within: .seconds(20), line: line) {
            self.names(screen) == names && self.shown(screen) == names.count
        }
    }
    /// Sends a file through the app's own queue and waits for the folder to have been told of it.
    private func upload(_ name: String, on screen: Screen, to directory: String = "/in") async throws {
        let before = screen.model.folderChangeCount(profile.id, path: directory)
        let file = try temporaryFolder().appendingPathComponent(name)
        try Data(name.utf8).write(to: file)
        await screen.model.enqueueUploads([file], to: profile, directory: directory)
        try await waitUntil("\(name) to land") { screen.model.folderChangeCount(self.profile.id, path: directory) == before + 1 }
    }
    private func waitForCheck(_ number: Int, on screen: Screen, line: UInt = #line) async throws {
        try await waitUntil("check \(number), had \(screen.service.count)", within: .seconds(20), line: line) {
            screen.service.count.checks == number && screen.service.canAnswerEveryCheck
        }
    }
    /// Long enough for anything already on its way to the screen, or to the server, to have got there.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    /// Chooses a bar button, or an item of a bar button's menu, by its title.
    private func press(_ title: String, on screen: Screen) async throws {
        func menuAction(_ element: UIMenuElement) -> UIAction? {
            if let action = element as? UIAction { return action.title == title ? action : nil }
            guard let later = element as? UIDeferredMenuElement else {
                return (element as? UIMenu)?.children.lazy.compactMap(menuAction).first
            }
            // SwiftUI makes a menu's items only as it opens, which a test can't have it do.
            typealias Provider = @convention(block) (@escaping @convention(block) ([UIMenuElement]) -> Void) -> Void
            guard let block = later.value(forKeyPath: "elementProvider._providerBlock") else { return nil }
            var made: [UIMenuElement] = []
            unsafeBitCast(block as AnyObject, to: Provider.self)({ made = $0 })
            return made.lazy.compactMap(menuAction).first
        }
        func controllers(_ root: UIViewController) -> [UIViewController] { [root] + root.children.flatMap(controllers) }
        var seen = ""
        try await waitUntil("a button titled \(title) among \(seen)", within: .seconds(20)) {
            guard let root = screen.window.rootViewController else { return false }
            let items = controllers(root).flatMap { controller in
                (controller.toolbarItems ?? []) + [controller.navigationItem.leadingItemGroups, controller.navigationItem.trailingItemGroups,
                    controller.navigationItem.pinnedTrailingGroup.map { [$0] } ?? []].flatMap { $0 }.flatMap(\.barButtonItems)
            }
            seen = items.map { "\($0.title ?? "-")/\($0.accessibilityLabel ?? "-")/\($0.isEnabled)/\($0.menu?.children.map(\.title) ?? [])" }.joined(separator: ", ")
            for item in items {
                if let action = item.menu.flatMap(menuAction) { action.performWithSender(nil, target: nil); return true }
                guard item.title == title || item.accessibilityLabel == title, item.isEnabled else { continue }
                if let action = item.primaryAction { action.performWithSender(nil, target: nil); return true }
                if let action = item.action { return UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil) }
            }
            return false
        }
    }
    /// Answers an alert as tapping its button does.
    private func answer(_ alert: UIAlertController, _ title: String) throws {
        let action = try XCTUnwrap(alert.actions.first { $0.title == title }, "\(alert.actions.map(\.title))")
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = try XCTUnwrap(action.value(forKey: "handler"))
        alert.dismiss(animated: false)
        unsafeBitCast(handler as AnyObject, to: Handler.self)(action)
    }

    func testFilesThatLandFasterThanTheFolderListsShowAsTheyCome() async throws {
        let screen = try await open(), service = screen.service
        defer { screen.window.close() }
        try await upload("d.txt", on: screen)
        try await waitForCheck(1, on: screen)
        for name in ["e.txt", "f.txt", "g.txt"] { try await upload(name, on: screen); try await settle() }
        XCTAssertEqual(service.count, .init(checks: 1), "What lands during a check neither cancels it nor starts another")
        service.answer()
        try await wait(for: ["a.txt", "b.txt", "c.txt", "d.txt"], on: screen, "the first arrival, with three more unseen")
        try await waitForCheck(2, on: screen)
        try await upload("h.txt", on: screen)
        service.answer()
        try await wait(for: ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "f.txt", "g.txt"], on: screen, "all three at once")
        try await waitForCheck(3, on: screen)
        service.answer()
        try await wait(for: ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "f.txt", "g.txt", "h.txt"], on: screen, "the last")
        try await settle()
        XCTAssertEqual(service.count, .init(checks: 3), "One check follows the last arrival, and then no more")
        XCTAssertEqual(service.mostAtOnce, 1)
        try await upload("elsewhere.txt", on: screen, to: "/out")
        try await settle()
        XCTAssertEqual(service.count.checks, 3, "A file landing in another folder is nothing to this one")
        try await upload("i.txt", on: screen)
        try await waitForCheck(4, on: screen)
        service.answer()
        try await waitUntil("a later batch") { self.shown(screen) == 9 }
    }

    /// Small files over a fast link: the main thread replacing rows for each would hold up the rest.
    func testFilesThatLandTogetherShowTogether() async throws {
        let screen = try await open(), service = screen.service
        defer { screen.window.close() }
        service.answersAtOnce = true
        let folder = try temporaryFolder()
        let files = (0..<40).map { folder.appendingPathComponent(String(format: "x%02d.txt", $0)) }
        for file in files { try Data("x".utf8).write(to: file) }
        await screen.model.enqueueUploads(files, to: profile, directory: "/in")
        try await waitUntil("all of them, has \(shown(screen) ?? 0)") { self.shown(screen) == 43 }
        XCTAssertLessThan(service.count.checks, 20); XCTAssertEqual(service.count.cancelled, 0)
    }

    /// Rows replaced under VoiceOver's focus make it land and speak again, so a batch replaces them once.
    func testUnderAssistiveTechnologyTheRowsAreReplacedOnlyAfterTheLastArrival() async throws {
        let screen = try await open(assistive: true), service = screen.service
        defer { screen.window.close() }
        for (index, name) in ["d.txt", "e.txt", "f.txt"].enumerated() {
            try await upload(name, on: screen)
            try await waitForCheck(index + 1, on: screen)
            XCTAssertEqual(service.count.cancelled, index)
        }
        service.answer(); service.answer()
        try await settle()
        XCTAssertEqual(names(screen), ["a.txt", "b.txt", "c.txt"]); XCTAssertEqual(shown(screen), 3)
        service.answer()
        try await wait(for: ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "f.txt"], on: screen, "all three at once")
        try await settle()
        XCTAssertEqual(service.count, .init(checks: 3, cancelled: 2))
    }

    func testACheckThatFailsSaysNothingAndLeavesTheNextToShowEverything() async throws {
        let screen = try await open(), service = screen.service
        defer { screen.window.close() }
        try await upload("d.txt", on: screen)
        try await waitForCheck(1, on: screen)
        try await upload("e.txt", on: screen)
        service.answer(throwing: RemoteFileError.connectionEnded)
        try await waitForCheck(2, on: screen)
        XCTAssertEqual(names(screen), ["a.txt", "b.txt", "c.txt"])
        service.answer(throwing: RemoteFileError.connectionEnded)
        try await settle()
        XCTAssertEqual(service.count.checks, 2, "A failure isn't tried again by itself")
        XCTAssertNil(screen.model.errorMessage); XCTAssertNil(screen.model.sheet)
        try await upload("f.txt", on: screen)
        try await waitForCheck(3, on: screen)
        service.answer()
        try await wait(for: ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "f.txt"], on: screen, "everything")
    }

    /// The check under way was asked before the row went, so its answer still has it.
    func testAMovedOrRenamedRowShowsAtOnceAndAnOlderCheckNeverBringsItBack() async throws {
        let screen = try await open(), service = screen.service, model = screen.model
        defer { screen.window.close() }
        try await upload("d.txt", on: screen)
        try await waitForCheck(1, on: screen)
        let b = RemoteEntry(name: "b.txt", path: "/in/b.txt", kind: .file)
        _ = await model.moveItems([b], from: "/in", to: "/out", profile: profile)
        try await wait(for: ["a.txt", "c.txt"], on: screen, "the move, before any check has been answered")
        try await waitForCheck(2, on: screen)
        XCTAssertEqual(service.count, .init(checks: 2, cancelled: 1), "It doesn't wait for the older check")
        service.answer()
        try await settle()
        XCTAssertEqual(names(screen), ["a.txt", "c.txt"]); XCTAssertEqual(shown(screen), 2)

        let c = RemoteEntry(name: "c.txt", path: "/in/c.txt", kind: .file)
        _ = await model.moveItems([c], from: "/in", to: "/in", profile: profile, named: "z.txt")
        try await wait(for: ["a.txt", "z.txt"], on: screen, "the new name")
        try await waitForCheck(3, on: screen)
        service.answer()
        try await settle()
        XCTAssertEqual(names(screen), ["a.txt", "z.txt"]); XCTAssertEqual(shown(screen), 2)
        service.answer()
        try await wait(for: ["a.txt", "d.txt", "z.txt"], on: screen, "the check begun after both, with the arrival")
        try await settle()
        XCTAssertEqual(service.count, .init(checks: 3, cancelled: 2))
        XCTAssertEqual(service.mostAtOnce, 1)
    }

    /// The change and an older check's answer reach the main actor in one turn, before SwiftUI can cancel anything.
    func testACheckAnsweredInTheSameMomentAsAMoveIsNotShown() async throws {
        let screen = try await open(), service = screen.service, model = screen.model
        defer { screen.window.close() }
        try await upload("d.txt", on: screen)
        try await waitForCheck(1, on: screen)
        service.remove("b.txt")
        service.answer()
        model.files.noteMoved(profile.id, from: "/in", [(from: "/in/b.txt", to: "/out/b.txt")])
        model.itemsChanged(on: profile.id, in: ["/in"], gone: ["/in/b.txt"])
        try await wait(for: ["a.txt", "c.txt"], on: screen, "the move")
        try await waitForCheck(2, on: screen)
        try await settle()
        XCTAssertEqual(names(screen), ["a.txt", "c.txt"])
        service.answer()
        try await wait(for: ["a.txt", "c.txt", "d.txt"], on: screen, "the arrival")
    }

    func testARowBeingDeletedStaysAwayFromArrivalsChecksBeforeAndAfterItHasGone() async throws {
        let screen = try await open(), service = screen.service, model = screen.model
        defer { screen.window.close() }
        service.holdsDeletions = true
        model.deleteItems([RemoteEntry(name: "b.txt", path: "/in/b.txt", kind: .file)], in: "/in", profile: profile)
        try await upload("d.txt", on: screen)
        try await waitForCheck(1, on: screen)
        service.answer()
        try await wait(for: ["a.txt", "c.txt", "d.txt"], on: screen, "the arrival without the row being deleted")
        try await upload("e.txt", on: screen)
        try await waitForCheck(2, on: screen)
        service.holdsDeletions = false
        try await waitUntil("the deletion to end") { model.files.deletion == nil }
        try await waitForCheck(3, on: screen)
        service.answer() // Asked before the row went, and answered when nothing is being deleted any more.
        try await settle()
        XCTAssertEqual(names(screen), ["a.txt", "c.txt", "d.txt"])
        service.answer()
        try await wait(for: ["a.txt", "c.txt", "d.txt", "e.txt"], on: screen, "the check begun after the deletion")
    }

    /// Another window's change to the same folder is counted by the queue both share.
    func testAChangeCountedByTheSharedQueueCancelsACheckAndAnArrivalDoesNot() async throws {
        let screen = try await open(), service = screen.service
        defer { screen.window.close() }
        try await upload("d.txt", on: screen)
        try await waitForCheck(1, on: screen)
        try XCTUnwrap(screen.model.transfers).noteChange(on: profile.id, in: "/in")
        try await waitForCheck(2, on: screen)
        XCTAssertEqual(service.count, .init(checks: 2, cancelled: 1))
        service.answer(); service.answer()
        try await wait(for: ["a.txt", "b.txt", "c.txt", "d.txt"], on: screen, "both")
    }

    func testRefreshingLeavingDisconnectingAndTheBackgroundStillCancelACheckAtOnce() async throws {
        let ways: [(String, Int, (Screen) async throws -> Void)] = [
            ("refresh", 4, { try XCTUnwrap($0.commands()?.refresh)() }),
            ("a new session", 4, { $0.model.sessionRevision += 1 }),
            ("the background", 3, { $0.model.isForeground = false }),
            ("leaving", 3, { $0.window.rootViewController = UIViewController() }),
            ("another folder", 3, { screen in
                let model = screen.model, profile = self.profile
                screen.window.rootViewController = UIHostingController(rootView: NavigationStack {
                    FolderView(model: model, profile: profile, requestedPath: "/out")
                })
            }),
            ("disconnecting", 3, { await $0.model.disconnect(self.profile) }),
        ]
        for (way, rows, act) in ways {
            let screen = try await open(), service = screen.service
            defer { screen.window.close() }
            try await upload("d.txt", on: screen)
            try await waitForCheck(1, on: screen)
            try await act(screen)
            try await waitUntil("\(way) to cancel the check", within: .seconds(20)) { service.count.cancelled == 1 }
            service.answer()
            if rows == 4 { try await waitUntil("\(way) to list the folder", within: .seconds(20)) { self.shown(screen) == 4 } }
            try await settle()
            XCTAssertEqual(service.count, .init(checks: 1, cancelled: 1), way)
            if rows == 3 { XCTAssertFalse(names(screen).contains("d.txt"), way) }
        }
    }

    /// Marks a row, asks to delete it and leaves the question open while a file lands: rows replaced under
    /// the question would have the answer refused.
    func testAFileThatLandsWaitsForAQuestionAboutTheMarkedRows() async throws {
        let screen = try await open(), service = screen.service, model = screen.model
        defer { screen.window.close() }
        try await press("Select", on: screen)
        try await press("Select All", on: screen)
        try await press("Delete", on: screen)
        func question() -> UIAlertController? { screen.window.rootViewController?.presentedViewController as? UIAlertController }
        try await waitUntil("the question") { question() != nil }
        try await upload("d.txt", on: screen)
        try await settle()
        XCTAssertEqual(service.count.checks, 0); XCTAssertEqual(shown(screen), 3)
        try answer(XCTUnwrap(question()), "Delete 3 Items")
        try await waitUntil("the deletion") { model.files.deletion == nil && self.shown(screen) == 1 }
        XCTAssertNil(model.files.failure)
    }

    func testAnArrivalLeavesTheSortFilterKeyboardSelectionAndScrollPositionAlone() async throws {
        let many = (0..<300).map { String(format: "keep %03d.txt", $0) }
        let screen = try await open(many + ["other.txt"]) { $0.setFolderSortOrder(.size, id: self.profile.id, path: "/in") }
        let service = screen.service
        defer { screen.window.close() }
        try await waitUntil("a search bar") { !screen.window.views(UISearchBar.self).isEmpty }
        let bar = try XCTUnwrap(screen.window.views(UISearchBar.self).first)
        bar.text = "keep"; bar.delegate?.searchBar?(bar, textDidChange: "keep")
        try await waitUntil("the filter") { self.shown(screen) == 300 }
        for _ in 0..<150 { try XCTUnwrap(screen.commands()?.moveSelection)(1); await Task.yield() }
        func list() throws -> UICollectionView { try XCTUnwrap(screen.window.views(UICollectionView.self).first) }
        try await waitUntil("a selected row") { screen.commands()?.openSelection != nil }
        try await settle()
        let offset = try list().contentOffset.y
        XCTAssertGreaterThan(offset, 1_000, "The list has followed the selection down")
        // The fake gives later names smaller sizes, so by size these sort below everything in view.
        for index in 0..<3 {
            try await upload("keep late \(index).txt", on: screen)
            try await waitForCheck(index + 1, on: screen)
            service.answer()
            try await waitUntil("arrival \(index)") { self.shown(screen) == 301 + index }
            XCTAssertEqual(try list().contentOffset.y, offset, accuracy: 1)
        }
        try await settle()
        XCTAssertEqual(try list().contentOffset.y, offset, accuracy: 1)
        XCTAssertEqual(bar.text, "keep")
        try XCTUnwrap(screen.commands()?.openSelection)()
        XCTAssertEqual(screen.model.routes.last, .file(profile.id, service.entry("keep 149.txt")))
    }
}

/// A server's folders, whose background listings wait for `answer`.
private final class ArrivalService: FakeFileService, BackgroundFolderListing, RemoteFileUploading, RemoteFileManaging, @unchecked Sendable {
    struct Count: Equatable { var checks = 0, cancelled = 0 }
    private struct Check { let id: Int; let answer: CheckedContinuation<DirectorySnapshot, Error>; let snapshot: DirectorySnapshot }
    private let lock = NSLock()
    private var held: [String], order: [String], waiting: [Check] = [], running: Set<Int> = []
    private var counted = Count(), ready = 0, most = 0, deletionsWait = false, answersNow = false
    init(_ names: [String]) { held = names; order = names }
    var count: Count { lock.withLock { counted } }
    /// A check is counted a moment before it can be answered. An answer in between would be lost.
    var canAnswerEveryCheck: Bool { lock.withLock { ready == counted.checks } }
    /// Checks under way together, leaving out any that had been cancelled.
    var mostAtOnce: Int { lock.withLock { most } }
    var holdsDeletions: Bool {
        get { lock.withLock { deletionsWait } }
        set { lock.withLock { deletionsWait = newValue } }
    }
    var answersAtOnce: Bool {
        get { lock.withLock { answersNow } }
        set { lock.withLock { answersNow = newValue } }
    }
    func remove(_ name: String) { lock.withLock { held.removeAll { $0 == name } } }
    private func add(_ name: String) { lock.withLock { held.append(name); order.append(name) } }
    func entry(_ name: String) -> RemoteEntry {
        lock.withLock { .init(name: name, path: "/in/" + name, kind: .file, size: UInt64(10_000 - (order.firstIndex(of: name) ?? 0))) }
    }
    private func snapshot(_ path: String) -> DirectorySnapshot {
        .init(path: path, entries: path == "/in" ? lock.withLock { held }.map(entry) : [])
    }
    /// Answers the check that has waited longest, cancelled or not.
    func answer(throwing error: Error? = nil) {
        let check = lock.withLock { () -> Check? in
            guard !waiting.isEmpty else { return nil }
            running.remove(waiting[0].id)
            return waiting.removeFirst()
        }
        guard let check else { XCTFail("No check is waiting for an answer"); return }
        if let error { check.answer.resume(throwing: error) } else { check.answer.resume(returning: check.snapshot) }
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { snapshot(path) }
    func listDirectoryInBackground(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot? {
        guard path == "/in" else { return snapshot(path) }
        let before = snapshot(path)
        if answersAtOnce { lock.withLock { counted.checks += 1; ready += 1 }; return before }
        let id = lock.withLock { counted.checks += 1; running.insert(counted.checks); most = max(most, running.count); return counted.checks }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { waiting.append(.init(id: id, answer: continuation, snapshot: before)); ready += 1 }
            }
        } onCancel: { lock.withLock { if running.remove(id) != nil { counted.cancelled += 1 } } }
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        .init(name: RemotePath.name(of: path), path: path, kind: .directory)
    }
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let version = try await source.describe()
        await started(version, 0)
        try await source.send(from: 0, expecting: version) { _ in }
        if request.directory == "/in" { add(request.name) }
        return .init(name: request.name, path: request.directory + "/" + request.name, kind: .file, size: version.size)
    }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {}
    func deleteItems(profile: ConnectionProfile, items: [RemoteDeleteItem], progress: @escaping RemoteDeleteProgressHandler) async throws -> RemoteDeleteOutcome {
        while holdsDeletions { try await Task.sleep(for: .milliseconds(5)) }
        for item in items { remove(RemotePath.name(of: item.path)) }
        return .init(removed: items.count)
    }
    func moveItems(profile: ConnectionProfile, moves: [RemoteMove]) async throws -> [RemoteMoveResult] {
        moves.map { move in
            remove(RemotePath.name(of: move.source))
            if move.directory == "/in" { add(move.name) }
            return .moved(path: move.directory + "/" + move.name)
        }
    }
}
#endif
