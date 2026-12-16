import XCTest
import Crypto
@testable import RemoteFilesCore

final class EditorDraftStoreTests: XCTestCase {
    private var directory: URL!
    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)", isDirectory: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    func testWindowsUseOneDraftStoreAcrossDirectoryCreationAndMoves() async throws {
        let first = EditorDraftStore.shared(directory: directory)
        let id = UUID()
        try await first.keep(.init(connectionID: id, path: "/old", text: "keep this", baseVersion: nil))
        let second = EditorDraftStore.shared(directory: directory.appendingPathComponent("."))
        XCTAssertTrue(first === second)
        XCTAssertFalse(first === EditorDraftStore.shared(directory: directory.appendingPathComponent("Demo")))
        await second.follow(connectionID: id, gone: [], moved: [("/old", "/new")])
        let old = await first.draft(connectionID: id, path: "/old")
        let moved = await first.draft(connectionID: id, path: "/new")
        XCTAssertNil(old)
        XCTAssertEqual(moved?.text, "keep this")
    }

    func testADraftIsKeptForItsFileAndGoesWhenRemoved() async throws {
        let store = EditorDraftStore(directory: directory), id = UUID()
        let version = RemoteFileVersion(size: 12, modifiedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let draft = EditorDraft(connectionID: id, path: "/srv/notes.md", text: "unsaved 東京\n", baseVersion: version)
        try await store.keep(draft)
        let found = await store.draft(connectionID: id, path: "/srv/notes.md")
        XCTAssertEqual(found?.text, draft.text)
        XCTAssertEqual(found?.baseVersion, version)
        // Another file, another connection, and a name that only normalises to the same one find nothing.
        let other = await store.draft(connectionID: id, path: "/srv/other.md")
        XCTAssertNil(other)
        let elsewhere = await store.draft(connectionID: UUID(), path: "/srv/notes.md")
        XCTAssertNil(elsewhere)
        try await store.keep(EditorDraft(connectionID: id, path: "/srv/e\u{301}.md", text: "decomposed", baseVersion: nil))
        let composed = await store.draft(connectionID: id, path: "/srv/\u{e9}.md")
        XCTAssertNil(composed)

        try await store.keep(EditorDraft(connectionID: id, path: "/srv/notes.md", text: "newer", baseVersion: nil))
        let newer = await store.draft(connectionID: id, path: "/srv/notes.md")
        XCTAssertEqual(newer?.text, "newer")
        await store.remove(connectionID: id, path: "/srv/notes.md")
        let gone = await store.draft(connectionID: id, path: "/srv/notes.md")
        XCTAssertNil(gone)
    }

    func testLateDraftFromAnotherWindowCannotBeOfferedOnAChangedRoute() async throws {
        let store = EditorDraftStore(directory: directory)
        var profile = ConnectionProfile(name: "Server", host: "old.invalid", username: "reader", identityID: UUID(), startingDirectory: "/srv")
        let draft = EditorDraft(connectionID: profile.id, path: "/notes", text: "old edits", baseVersion: nil,
                                routeKey: EditorDraft.routeKey(profile))
        try await store.keep(draft)
        profile.name = "Renamed"
        profile.startingDirectory = "/other"
        profile.identityID = UUID()
        let same = await store.draft(for: profile, path: draft.path)
        XCTAssertEqual(same, draft, "Display name, starting folder and key changes keep drafts for the same server and account.")
        profile.host = "new.invalid"
        let moved = await store.draft(for: profile, path: draft.path)
        XCTAssertNil(moved)
    }

    func testAConnectionsDraftsGoWithItAndOthersStay() async throws {
        let store = EditorDraftStore(directory: directory), first = UUID(), second = UUID()
        try await store.keep(EditorDraft(connectionID: first, path: "/a", text: "1", baseVersion: nil))
        try await store.keep(EditorDraft(connectionID: first, path: "/b", text: "2", baseVersion: nil))
        try await store.keep(EditorDraft(connectionID: second, path: "/a", text: "3", baseVersion: nil))
        await store.removeAll(connectionID: first)
        let count = await store.count
        XCTAssertEqual(count, 1)
        let kept = await store.draft(connectionID: second, path: "/a")
        XCTAssertEqual(kept?.text, "3")
    }

    func testOnlyTheNewestDraftsAreKept() async throws {
        let store = EditorDraftStore(directory: directory), id = UUID()
        for index in 0..<(EditorDraftStore.limit + 3) {
            try await store.keep(EditorDraft(connectionID: id, path: "/file-\(index)", text: "\(index)", baseVersion: nil))
        }
        let count = await store.count
        XCTAssertEqual(count, EditorDraftStore.limit)
        let newest = await store.draft(connectionID: id, path: "/file-\(EditorDraftStore.limit + 2)")
        XCTAssertEqual(newest?.text, "\(EditorDraftStore.limit + 2)")
    }

    func testDraftsAreProtectedFilesOutsideBackups() async throws {
        let store = EditorDraftStore(directory: directory), id = UUID()
        try await store.keep(EditorDraft(connectionID: id, path: "/secret.env", text: "TOKEN=1", baseVersion: nil))
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        XCTAssertTrue(file.lastPathComponent.hasPrefix(id.uuidString + "-"))
        // The remote path is not readable from the file's name.
        XCTAssertFalse(file.lastPathComponent.contains("secret"))
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    /// A move that replaces a file leaves nothing of the replaced file's unsaved text for the one that took
    /// its name, and names passed along a chain each keep their own.
    func testADraftForWhatAMoveReplacedGoesAndAChainOfMovesKeepsEachDraftWithItsFile() async throws {
        let store = EditorDraftStore(directory: directory), id = UUID()
        func text(_ path: String) async -> String? { await store.draft(connectionID: id, path: path)?.text }
        try await store.keep(EditorDraft(connectionID: id, path: "/dest/notes.txt", text: "the replaced file's", baseVersion: nil))
        await store.follow(connectionID: id, gone: [], moved: [(from: "/src/notes.txt", to: "/dest/notes.txt")])
        let replaced = await text("/dest/notes.txt")
        XCTAssertNil(replaced, "the file now at this path is another, and is not offered this text")

        try await store.keep(EditorDraft(connectionID: id, path: "/src/notes.txt", text: "the moved file's", baseVersion: nil))
        try await store.keep(EditorDraft(connectionID: id, path: "/dest/notes.txt", text: "the replaced file's", baseVersion: nil))
        await store.follow(connectionID: id, gone: [], moved: [(from: "/src/notes.txt", to: "/dest/notes.txt")])
        let arrived = await text("/dest/notes.txt"), left = await text("/src/notes.txt")
        XCTAssertEqual(arrived, "the moved file's")
        XCTAssertNil(left)

        for name in ["a", "b"] { try await store.keep(EditorDraft(connectionID: id, path: "/chain/" + name, text: name, baseVersion: nil)) }
        await store.follow(connectionID: id, gone: [], moved: [(from: "/chain/a", to: "/chain/b"), (from: "/chain/b", to: "/chain/c")])
        let a = await text("/chain/a"), b = await text("/chain/b"), c = await text("/chain/c")
        XCTAssertNil(a)
        XCTAssertEqual(b, "a", "what was typed into a is under the name a now has")
        XCTAssertEqual(c, "b")
        let count = await store.count
        XCTAssertEqual(count, 3)
    }

    func testADraftThatCannotBeWrittenUnderItsNewPathStaysUnderItsOldOne() async throws {
        let store = EditorDraftStore(directory: directory), id = UUID()
        try await store.keep(EditorDraft(connectionID: id, path: "/a/notes.txt", text: "unsaved", baseVersion: nil))
        // A folder stands where the moved draft's file would be written, so that write fails.
        let digest = SHA256.hash(data: Data("/b/notes.txt".utf8)).map { String(format: "%02x", $0) }.joined()
        let inTheWay = directory.appendingPathComponent("\(id.uuidString)-\(digest).json")
        try FileManager.default.createDirectory(at: inTheWay.appendingPathComponent("kept"), withIntermediateDirectories: true)

        await store.follow(connectionID: id, gone: [], moved: [("/a/notes.txt", "/b/notes.txt")])
        var old = await store.draft(connectionID: id, path: "/a/notes.txt")
        XCTAssertEqual(old?.text, "unsaved", "the text is still on the device, under the path it was typed at")
        var new = await store.draft(connectionID: id, path: "/b/notes.txt")
        XCTAssertNil(new)

        // Once the write can succeed, the draft goes with its file and leaves nothing behind.
        try FileManager.default.removeItem(at: inTheWay)
        await store.follow(connectionID: id, gone: [], moved: [("/a/notes.txt", "/b/notes.txt")])
        old = await store.draft(connectionID: id, path: "/a/notes.txt")
        XCTAssertNil(old)
        new = await store.draft(connectionID: id, path: "/b/notes.txt")
        XCTAssertEqual(new?.text, "unsaved")
        let count = await store.count
        XCTAssertEqual(count, 1)
    }

    /// In a chain, one draft's new file is another's old one. If the one leaving it cannot be written
    /// where it is going, the one arriving is not written over it.
    func testInAChainADraftIsNotWrittenOverOneThatCouldNotMoveOn() async throws {
        let store = EditorDraftStore(directory: directory), id = UUID()
        func text(_ path: String) async -> String? { await store.draft(connectionID: id, path: path)?.text }
        for name in ["a", "b"] { try await store.keep(EditorDraft(connectionID: id, path: "/chain/" + name, text: name, baseVersion: nil)) }
        let digest = SHA256.hash(data: Data("/chain/c".utf8)).map { String(format: "%02x", $0) }.joined()
        let inTheWay = directory.appendingPathComponent("\(id.uuidString)-\(digest).json")
        try FileManager.default.createDirectory(at: inTheWay.appendingPathComponent("kept"), withIntermediateDirectories: true)
        let chain = [(from: "/chain/a", to: "/chain/b"), (from: "/chain/b", to: "/chain/c")]

        await store.follow(connectionID: id, gone: [], moved: chain)
        var a = await text("/chain/a"), b = await text("/chain/b")
        XCTAssertEqual(a, "a")
        XCTAssertEqual(b, "b", "b's text could not go on to c, so a's was not written over it")

        try FileManager.default.removeItem(at: inTheWay)
        await store.follow(connectionID: id, gone: [], moved: chain)
        a = await text("/chain/a"); b = await text("/chain/b")
        let c = await text("/chain/c")
        XCTAssertNil(a)
        XCTAssertEqual(b, "a")
        XCTAssertEqual(c, "b")

        // Two files that change places keep each its own text.
        await store.follow(connectionID: id, gone: [], moved: [(from: "/chain/b", to: "/chain/c"), (from: "/chain/c", to: "/chain/b")])
        let swappedB = await text("/chain/b"), swappedC = await text("/chain/c")
        XCTAssertEqual(swappedB, "b")
        XCTAssertEqual(swappedC, "a")
    }

    /// Two files change places and the first draft to be written cannot be: neither is written over the
    /// other, and both stay under the paths they were typed at.
    func testInASwapADraftThatCannotBeWrittenLeavesBothWhereTheyWere() async throws {
        let store = EditorDraftStore(directory: directory), id = UUID()
        func text(_ path: String) async -> String? { await store.draft(connectionID: id, path: path)?.text }
        for name in ["a", "b"] { try await store.keep(EditorDraft(connectionID: id, path: "/swap/" + name, text: name, baseVersion: nil)) }
        // Nothing in the drafts' folder can be replaced, so every write fails; reading still works.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let swap = [(from: "/swap/a", to: "/swap/b"), (from: "/swap/b", to: "/swap/a")]
        await store.follow(connectionID: id, gone: [], moved: swap)
        var a = await text("/swap/a"), b = await text("/swap/b")
        XCTAssertEqual(a, "a")
        XCTAssertEqual(b, "b")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        await store.follow(connectionID: id, gone: [], moved: swap)
        a = await text("/swap/a"); b = await text("/swap/b")
        XCTAssertEqual(a, "b")
        XCTAssertEqual(b, "a")
        let count = await store.count
        XCTAssertEqual(count, 2)
    }

    func testDraftsFollowWhatMovedAndGoWithWhatWasDeleted() async throws {
        let store = EditorDraftStore(directory: directory), id = UUID(), other = UUID()
        for path in ["/srv/site/index.html", "/srv/site/css/main.css", "/srv/notes.md", "/srv/site-old/index.html", "/srv/keep.txt"] {
            try await store.keep(EditorDraft(connectionID: id, path: path, text: path, baseVersion: nil))
        }
        try await store.keep(EditorDraft(connectionID: other, path: "/srv/notes.md", text: "another server's", baseVersion: nil))

        // A folder moved, a file renamed, and a file deleted.
        await store.follow(connectionID: id, gone: ["/srv/keep.txt"],
                           moved: [(from: "/srv/site", to: "/var/www/site"), (from: "/srv/notes.md", to: "/srv/notes 2.md")])
        func text(_ path: String, _ connection: UUID? = nil) async -> String? { await store.draft(connectionID: connection ?? id, path: path)?.text }
        let index = await text("/var/www/site/index.html"), css = await text("/var/www/site/css/main.css")
        XCTAssertEqual(index, "/srv/site/index.html", "a draft inside a moved folder is kept under where it went")
        XCTAssertEqual(css, "/srv/site/css/main.css")
        let renamed = await text("/srv/notes 2.md"), oldName = await text("/srv/notes.md"), oldIndex = await text("/srv/site/index.html")
        XCTAssertEqual(renamed, "/srv/notes.md")
        XCTAssertNil(oldName)
        XCTAssertNil(oldIndex)
        let deleted = await text("/srv/keep.txt")
        XCTAssertNil(deleted, "a file later made at a deleted path is not offered this text")
        // A folder whose name merely starts the same, and another connection's draft, are left alone.
        let sibling = await text("/srv/site-old/index.html"), elsewhere = await text("/srv/notes.md", other)
        XCTAssertEqual(sibling, "/srv/site-old/index.html")
        XCTAssertEqual(elsewhere, "another server's")

        // Deleting a folder takes the drafts under it.
        await store.follow(connectionID: id, gone: ["/var/www"])
        let under = await text("/var/www/site/index.html")
        XCTAssertNil(under)
        let count = await store.count
        XCTAssertEqual(count, 3)
    }

    func testAPathAndTheFoldersAboveIt() {
        XCTAssertEqual(Array(RemotePath.selfAndAncestors(of: "/srv/www/site")), ["/srv/www/site", "/srv/www", "/srv", "/"])
        XCTAssertEqual(Array(RemotePath.selfAndAncestors(of: "/top")), ["/top", "/"])
        XCTAssertEqual(Array(RemotePath.selfAndAncestors(of: "/")), ["/"])
    }
}
