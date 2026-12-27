#if os(iOS)
import XCTest
import SwiftUI
import UIKit
@testable import RemoteFilesCore
@testable import RemoteFilesUI

/// Tab moves keyboard focus between focus groups, and only reaches a group with a row that can take
/// focus. On iPad it once stopped at the folder's search field: the library's rows couldn't take
/// focus, and the folder's rows were in the search field's group.
@MainActor final class WorkspaceFocusTests: XCTestCase {
    func testSheetSelectionsRevealOnlyTheOverlaidWorkspaceColumns() {
        let frames = WorkspaceColumnFrames()
        frames.library = CGRect(x: 0, y: 0, width: 300, height: 600)
        frames.folder = CGRect(x: 300, y: 0, width: 300, height: 600)
        frames.reader = CGRect(x: 600, y: 0, width: 400, height: 600)
        XCTAssertNil(frames.selectionVisibility(file: true, current: .all))
        frames.reader.origin.x = 200
        XCTAssertEqual(frames.selectionVisibility(file: true, current: .all), .detailOnly)
        XCTAssertEqual(frames.selectionVisibility(file: false, current: .all), .doubleColumn)
        XCTAssertEqual(frames.selectionVisibility(file: false, current: .detailOnly), .doubleColumn)
    }

    func testLibraryRowsInTheWorkspaceCanTakeKeyboardFocus() async throws {
        let id = UUID()
        let library = List {
            Section("Connections") {
                ForEach(["Studio", "Archive", "Build"], id: \.self) { name in
                    WorkspaceLink(route: .folder(id, "/" + name)) { Text(name) }
                }
            }
        }
        .listStyle(.sidebar)
        .environment(\.workspaceNavigation, { _ in })
        let window = try TestWindow.show(library)
        defer { window.close() }
        try await waitUntil("the library's rows") { window.views(UICollectionView.self).first.map { $0.visibleCells.count == 3 } ?? false }
        let cells = try XCTUnwrap(window.views(UICollectionView.self).first).visibleCells
        XCTAssertTrue(cells.allSatisfy(\.canBecomeFocused), "Each library row can take keyboard focus")
    }

    func testFolderRowsHaveAFocusGroupOfTheirOwnBesideTheSearchField() async throws {
        let model = try AppModel(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                 fileService: SmallFolderService())
        let profile = ConnectionProfile(name: "Focus", host: "fixture.invalid", username: "focus", identityID: UUID(), startingDirectory: "/focus")
        let window = try TestWindow.show(NavigationStack { FolderView(model: model, profile: profile, requestedPath: "/focus") })
        defer { window.close() }
        var list: UICollectionView?
        try await waitUntil("the folder's rows and their focus group") {
            list = window.views(UICollectionView.self).first { !$0.visibleCells.isEmpty }
            return list?.focusGroupIdentifier == "dev.iris.RemoteFiles.folder-rows"
        }
        let rows = try XCTUnwrap(list)
        let field = try XCTUnwrap(window.views(UISearchTextField.self).first, "The folder has a search field")
        XCTAssertNotEqual(field.focusGroupIdentifier, rows.focusGroupIdentifier, "The rows are not the search field's results group")
        XCTAssertTrue(rows.visibleCells.allSatisfy(\.canBecomeFocused), "Each folder row can take keyboard focus")
    }
}

private actor SmallFolderService: FakeFileService {
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        .init(path: path, entries: (1...20).map { RemoteEntry(name: "Note \($0).md", path: path + "/Note \($0).md", kind: .file, size: 1) })
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        .init(name: RemotePath.name(of: path), path: path, kind: .directory)
    }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { Data() }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        throw RemoteFileError.unavailable("Not used")
    }
}
#endif
