import XCTest
import NIOSSH
@testable import RemoteFilesCore

/// Deleting, moving and saving against the isolated OpenSSH fixture
/// (`scripts/test-openssh.sh swift test --filter SFTPFileManagementIntegrationTests`).
final class SFTPFileManagementIntegrationTests: XCTestCase {
    private let files = FileManager.default

    func testExclusiveFolderAndCopyCreationRespectNamesAndParent() async throws {
        let server = try await connected(name: "Create")
        let parent = server.folder + "/New"
        try await server.service.createFolder(profile: server.profile, directory: server.folder, name: "New")
        do {
            try await server.service.createFolder(profile: server.profile, directory: server.folder, name: "New")
            XCTFail("Reused an occupied folder")
        } catch RemoteFileError.operationFailed(let message) {
            XCTAssertTrue(message.contains("already exists"))
        }
        let copy = parent + "/copy.txt", original = Data("initial".utf8)
        _ = try await server.service.saveFile(profile: server.profile, path: copy, contents: original, expecting: .absent, limit: 128)
        do {
            _ = try await server.service.saveFile(profile: server.profile, path: copy, contents: Data(), expecting: .absent, limit: 128)
            XCTFail("Replaced an occupied name")
        } catch RemoteSaveError.changed {}
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy)), original)
        let alias = server.folder + "/alias"
        try files.createSymbolicLink(atPath: alias, withDestinationPath: parent)
        do {
            try await server.service.createFolder(profile: server.profile, directory: alias, name: "outside")
            XCTFail("Followed a redirected parent")
        } catch RemoteMoveError.locationMoved {}
        XCTAssertFalse(files.fileExists(atPath: parent + "/outside"))
    }

    // MARK: Deleting

    func testDeletingAFolderRemovesEverythingInItAndNothingOutsideIt() async throws {
        let server = try await connected(name: "Delete tree")
        let outside = server.folder + "/outside"
        try files.createDirectory(atPath: outside + "/kept folder", withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: URL(fileURLWithPath: outside + "/kept.txt"))
        try Data("keep".utf8).write(to: URL(fileURLWithPath: outside + "/kept folder/inside.txt"))
        let tree = server.folder + "/tree"
        var made = 1
        for folder in ["", "/a", "/a/b", "/a/b/c", "/empty", "/Résumé ✨"] {
            try files.createDirectory(atPath: tree + folder, withIntermediateDirectories: true)
            if !folder.isEmpty { made += 1 }
            for index in 0..<7 where folder != "/empty" {
                try Data("x".utf8).write(to: URL(fileURLWithPath: tree + folder + "/file \(index).txt"))
                made += 1
            }
        }
        try Data().write(to: URL(fileURLWithPath: tree + "/.hidden")); made += 1
        // Links are removed as links, wherever they lead.
        try files.createSymbolicLink(atPath: tree + "/a/to file", withDestinationPath: outside + "/kept.txt"); made += 1
        try files.createSymbolicLink(atPath: tree + "/a/b/to folder", withDestinationPath: outside + "/kept folder"); made += 1
        try files.createSymbolicLink(atPath: tree + "/broken", withDestinationPath: tree + "/nowhere"); made += 1
        try Data("sibling".utf8).write(to: URL(fileURLWithPath: server.folder + "/sibling.txt"))

        let reports = Reports()
        let outcome = try await server.service.deleteItems(profile: server.profile, items: [.init(path: tree, kind: .directory)]) { reports.record($0) }

        XCTAssertEqual(outcome, RemoteDeleteOutcome(removed: made))
        XCTAssertFalse(files.fileExists(atPath: tree))
        XCTAssertEqual(try String(contentsOfFile: outside + "/kept.txt", encoding: .utf8), "keep")
        XCTAssertEqual(try String(contentsOfFile: outside + "/kept folder/inside.txt", encoding: .utf8), "keep")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder).sorted(), ["outside", "sibling.txt"])
        XCTAssertEqual(reports.values.last, RemoteDeleteProgress(removed: made))
        XCTAssertEqual(reports.values.map(\.removed), reports.values.map(\.removed).sorted(), "Progress only grows")
    }

    func testALargeFolderAndADeepOneAreRemovedWhole() async throws {
        let server = try await connected(name: "Delete large")
        let wide = server.folder + "/wide", deep = server.folder + "/deep"
        try files.createDirectory(atPath: wide, withIntermediateDirectories: false)
        for index in 0..<4_000 { files.createFile(atPath: wide + "/item-\(index).dat", contents: nil) }
        var made = 4_001
        // More folders than are emptied at once, and deeper than a few levels.
        for branch in 0..<150 {
            let folder = deep + "/branch-\(branch)/one/two/three"
            try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
            files.createFile(atPath: folder + "/leaf.txt", contents: nil)
            files.createFile(atPath: deep + "/branch-\(branch)/top.txt", contents: nil)
            made += 6
        }
        made += 1
        let started = ContinuousClock.now
        let outcome = try await server.service.deleteItems(profile: server.profile, items: [wide, deep].map { .init(path: $0, kind: .directory) }) { _ in }
        print("DELETE large removed=\(outcome.removed) seconds=\(started.duration(to: .now))")
        XCTAssertEqual(outcome, RemoteDeleteOutcome(removed: made))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder), [])
        // The connection is as usable afterwards as before.
        let listing = try await server.service.listDirectory(profile: server.profile, path: server.folder)
        XCTAssertEqual(listing.entries.count, 0)
    }

    #if os(macOS)
    /// OpenSSH's SFTP process started with room for one, three and nine open folders beyond its own
    /// three descriptors. A wide deletion asks for far more at once and is refused most of them; every
    /// folder is still emptied, and nothing is reported as failed.
    func testAServerThatRunsOutOfHandlesStillHasEveryFolderEmptied() async throws {
        let program = "/usr/libexec/sftp-server"
        guard files.isExecutableFile(atPath: program) else { throw XCTSkip("No sftp-server to start with a limit") }
        let fixture = try ManagementFixture()
        for handles in [1, 3, 9] {
            let wrapper = fixture.directory + "/handles-\(handles)-\(UUID().uuidString).sh"
            try Data("#!/bin/sh\nulimit -n \(3 + handles)\nexec \(program)\n".utf8).write(to: URL(fileURLWithPath: wrapper))
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper)
            addTeardownBlock { try? FileManager.default.removeItem(atPath: wrapper) }
            let (port, _) = try await startLimitedSSHD(sessions: 10, options: ["Subsystem=sftp \(wrapper)"])
            let server = try await connected(name: "Handles \(handles)", port: port)
            let tree = server.folder + "/tree"
            var made = 1
            for branch in 0..<150 {
                let inner = tree + "/branch-\(branch)/inner"
                try files.createDirectory(atPath: inner, withIntermediateDirectories: true)
                for name in ["/branch-\(branch)/a.txt", "/branch-\(branch)/b.txt", "/branch-\(branch)/inner/c.txt"] {
                    files.createFile(atPath: tree + name, contents: nil)
                }
                made += 5
            }
            let started = ContinuousClock.now
            let outcome = try await server.service.deleteItems(profile: server.profile, items: [.init(path: tree, kind: .directory)]) { _ in }
            print("DELETE handles=\(handles) folders=301 files=450 seconds=\(ContinuousClock.now - started)")
            XCTAssertEqual(outcome, RemoteDeleteOutcome(removed: made), "With \(handles) folder handles")
            XCTAssertFalse(files.fileExists(atPath: tree), "With \(handles) folder handles")
            // The connection is still good for the next thing asked of it.
            let listed = try await server.service.listDirectory(profile: server.profile, path: server.folder)
            XCTAssertTrue(listed.entries.isEmpty)
            await server.service.disconnect()
        }
    }
    #endif

    func testChosenFilesLinksAndFoldersGoTogetherAndALinkToAFolderLeavesTheFolder() async throws {
        let server = try await connected(name: "Delete selection")
        try files.createDirectory(atPath: server.folder + "/real/sub", withIntermediateDirectories: true)
        try Data("in".utf8).write(to: URL(fileURLWithPath: server.folder + "/real/sub/in.txt"))
        try files.createSymbolicLink(atPath: server.folder + "/link", withDestinationPath: server.folder + "/real")
        try Data("a".utf8).write(to: URL(fileURLWithPath: server.folder + "/a.txt"))
        try Data("b".utf8).write(to: URL(fileURLWithPath: server.folder + "/b.txt"))
        let outcome = try await server.service.deleteItems(profile: server.profile,
            items: [.init(path: server.folder + "/link", kind: .symlink), .init(path: server.folder + "/a.txt", kind: .file),
                    .init(path: server.folder + "/gone.txt", kind: .file), .init(path: server.folder + "/a.txt", kind: .file)]) { _ in }
        XCTAssertEqual(outcome, RemoteDeleteOutcome(removed: 2), "The link and the file; a name already gone is not a failure")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder).sorted(), ["b.txt", "real"])
        XCTAssertEqual(try String(contentsOfFile: server.folder + "/real/sub/in.txt", encoding: .utf8), "in")

        // Something chosen together with the folder that holds it is removed once, with the folder.
        let nested = try await server.service.deleteItems(profile: server.profile,
            items: [.init(path: server.folder + "/real/sub/in.txt", kind: .file), .init(path: server.folder + "/real", kind: .directory),
                    .init(path: server.folder + "/real/sub", kind: .directory)]) { _ in }
        XCTAssertEqual(nested, RemoteDeleteOutcome(removed: 3))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder), ["b.txt"])
    }

    func testWhatTheServerRefusesIsReportedAndTheRestStillGoes() async throws {
        let server = try await connected(name: "Delete refused")
        let tree = server.folder + "/tree", locked = tree + "/locked"
        try files.createDirectory(atPath: locked, withIntermediateDirectories: true)
        try files.createDirectory(atPath: tree + "/open", withIntermediateDirectories: true)
        try Data("stays".utf8).write(to: URL(fileURLWithPath: locked + "/stays.txt"))
        try Data("goes".utf8).write(to: URL(fileURLWithPath: tree + "/open/goes.txt"))
        try Data("goes".utf8).write(to: URL(fileURLWithPath: tree + "/goes.txt"))
        // Nothing can be unlinked from a folder that may not be written.
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }

        let outcome = try await server.service.deleteItems(profile: server.profile, items: [.init(path: tree, kind: .directory)]) { _ in }
        XCTAssertEqual(outcome.removed, 3, "The open folder, its file and the file beside it")
        XCTAssertEqual(outcome.failed, 1, "Only what was refused is counted, not each folder left holding it")
        XCTAssertEqual(outcome.failures, [RemoteDeleteFailure(path: locked + "/stays.txt", reason: .permissionDenied)])
        XCTAssertFalse(outcome.isComplete)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: tree), ["locked"])
        XCTAssertEqual(try String(contentsOfFile: locked + "/stays.txt", encoding: .utf8), "stays")
    }

    func testNothingIsDeletedThroughAFolderThatIsNowALink() async throws {
        let server = try await connected(name: "Delete moved")
        let real = server.folder + "/real"
        try files.createDirectory(atPath: real + "/inner", withIntermediateDirectories: true)
        try Data("safe".utf8).write(to: URL(fileURLWithPath: real + "/safe.txt"))
        try Data("safe".utf8).write(to: URL(fileURLWithPath: real + "/inner/safe.txt"))
        try files.createSymbolicLink(atPath: server.folder + "/alias", withDestinationPath: real)
        // Each path names something real, but through a folder that does not resolve to itself.
        let outcome = try await server.service.deleteItems(profile: server.profile,
            items: [.init(path: server.folder + "/alias/safe.txt", kind: .file), .init(path: server.folder + "/alias/inner", kind: .directory)]) { _ in }
        XCTAssertEqual(outcome.removed, 0)
        XCTAssertEqual(outcome.failures.map(\.reason), [.moved, .moved])
        XCTAssertEqual(try String(contentsOfFile: real + "/safe.txt", encoding: .utf8), "safe")
        XCTAssertEqual(try String(contentsOfFile: real + "/inner/safe.txt", encoding: .utf8), "safe")

        for invalid in ["relative/path", "/", server.folder + "/a/../b", server.folder + "/trailing/", server.folder + "//doubled"] {
            do {
                _ = try await server.service.deleteItems(profile: server.profile, items: [.init(path: invalid, kind: .file)]) { _ in }
                XCTFail("\(invalid) must be refused")
            } catch RemoteFileError.invalidPath {}
        }
    }

    func testANameThatHoldsSomethingElseThanWasChosenIsLeftAlone() async throws {
        let server = try await connected(name: "Delete changed")
        // Chosen as a file; by the time the deletion runs the name holds a folder with things in it.
        let swapped = server.folder + "/notes"
        try files.createDirectory(atPath: swapped + "/inner", withIntermediateDirectories: true)
        try Data("precious".utf8).write(to: URL(fileURLWithPath: swapped + "/inner/kept.txt"))
        // Chosen as a folder; the name now holds a file. And a link where a folder was chosen.
        try Data("a file now".utf8).write(to: URL(fileURLWithPath: server.folder + "/was-folder"))
        try files.createSymbolicLink(atPath: server.folder + "/was-folder-too", withDestinationPath: swapped)
        try Data("goes".utf8).write(to: URL(fileURLWithPath: server.folder + "/plain.txt"))
        let outcome = try await server.service.deleteItems(profile: server.profile, items: [
            .init(path: swapped, kind: .file), .init(path: server.folder + "/was-folder", kind: .directory),
            .init(path: server.folder + "/was-folder-too", kind: .directory), .init(path: server.folder + "/plain.txt", kind: .file),
        ]) { _ in }
        XCTAssertEqual(outcome.removed, 1, "Only the name that still holds what was chosen")
        XCTAssertEqual(outcome.failed, 3)
        XCTAssertEqual(Set(outcome.failures.map(\.path)), [swapped, server.folder + "/was-folder", server.folder + "/was-folder-too"])
        XCTAssertEqual(Set(outcome.failures.map(\.reason)), [.changed])
        XCTAssertEqual(try String(contentsOfFile: swapped + "/inner/kept.txt", encoding: .utf8), "precious")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder).sorted(), ["notes", "was-folder", "was-folder-too"])
    }

    func testACancelledDeletionStopsAndLeavesTheConnectionUsable() async throws {
        let server = try await connected(name: "Delete cancelled")
        let tree = server.folder + "/tree"
        for branch in 0..<200 {
            try files.createDirectory(atPath: tree + "/b\(branch)/x/y", withIntermediateDirectories: true)
            for index in 0..<10 { files.createFile(atPath: tree + "/b\(branch)/x/y/f\(index)", contents: nil) }
        }
        let service = server.service, profile = server.profile
        let first = Reports()
        let task = Task { try await service.deleteItems(profile: profile, items: [.init(path: tree, kind: .directory)]) { first.record($0) } }
        while first.values.isEmpty, !task.isCancelled { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        do {
            let outcome = try await task.value
            // A deletion this small can finish before the cancellation is seen.
            XCTAssertFalse(files.fileExists(atPath: tree), "\(outcome)")
        } catch is CancellationError {}
        let listing = try await service.listDirectory(profile: profile, path: server.folder)
        XCTAssertLessThanOrEqual(listing.entries.count, 1)
        // What is left goes when asked again.
        let rest = try await service.deleteItems(profile: profile, items: [.init(path: tree, kind: .directory)]) { _ in }
        XCTAssertTrue(rest.isComplete)
        XCTAssertFalse(files.fileExists(atPath: tree))
    }

    // MARK: Moving and renaming

    func testRenamingAndMovingKeepContentsAndMoveAFolderWhole() async throws {
        let server = try await connected(name: "Move basics")
        let folder = server.folder
        try files.createDirectory(atPath: folder + "/project/src", withIntermediateDirectories: true)
        try files.createDirectory(atPath: folder + "/archive", withIntermediateDirectories: false)
        try Data("main".utf8).write(to: URL(fileURLWithPath: folder + "/project/src/main.swift"))
        try Data("notes".utf8).write(to: URL(fileURLWithPath: folder + "/notes.txt"))
        try files.createSymbolicLink(atPath: folder + "/shortcut", withDestinationPath: folder + "/notes.txt")

        let results = try await server.service.moveItems(profile: server.profile, moves: [
            RemoteMove(source: folder + "/notes.txt", directory: folder, name: "Notes ✨.md"),
            RemoteMove(source: folder + "/project", directory: folder + "/archive", name: "project"),
            RemoteMove(source: folder + "/shortcut", directory: folder + "/archive", name: "shortcut"),
            RemoteMove(source: folder + "/archive", directory: folder, name: "archive"),
            RemoteMove(source: folder + "/missing.txt", directory: folder + "/archive", name: "missing.txt"),
        ])
        XCTAssertEqual(results, [.moved(path: folder + "/Notes ✨.md"), .moved(path: folder + "/archive/project"),
                                 .moved(path: folder + "/archive/shortcut"), .moved(path: folder + "/archive"), .failed(.sourceMissing)])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder).sorted(), ["Notes ✨.md", "archive"])
        XCTAssertEqual(try String(contentsOfFile: folder + "/archive/project/src/main.swift", encoding: .utf8), "main")
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: folder + "/archive/shortcut"), folder + "/notes.txt",
                       "A link moves as a link; what it names is not followed or changed")
    }

    func testATakenNameIsLeftAloneUntilAnAnswerSaysOtherwise() async throws {
        for atomic in [true, false] {
            let server = try await connected(name: "Move conflicts \(atomic)")
            await server.service.setReplacesWithPosixRename(atomic)
            let folder = server.folder
            try files.createDirectory(atPath: folder + "/into/report.txt-folder", withIntermediateDirectories: true)
            try files.createDirectory(atPath: folder + "/dir", withIntermediateDirectories: false)
            try Data("new".utf8).write(to: URL(fileURLWithPath: folder + "/report.txt"))
            try Data("old".utf8).write(to: URL(fileURLWithPath: folder + "/into/report.txt"))
            try Data("f".utf8).write(to: URL(fileURLWithPath: folder + "/into/dir"))
            func move(_ name: String, as newName: String? = nil, _ conflict: UploadConflictPolicy) async throws -> RemoteMoveResult {
                try await server.service.moveItems(profile: server.profile, moves: [
                    RemoteMove(source: folder + "/" + name, directory: folder + "/into", name: newName ?? name, conflict: conflict)])[0]
            }
            let asked = try await move("report.txt", .fail)
            XCTAssertEqual(asked, .nameTaken(.file))
            XCTAssertEqual(try String(contentsOfFile: folder + "/into/report.txt", encoding: .utf8), "old", "Nothing is replaced unasked")
            XCTAssertEqual(try String(contentsOfFile: folder + "/report.txt", encoding: .utf8), "new")

            // A folder neither replaces anything nor is replaced.
            let folderOverFile = try await move("dir", .replace)
            XCTAssertEqual(folderOverFile, .failed(.cannotReplace("dir")))
            let fileOverFolder = try await move("report.txt", as: "report.txt-folder", .replace)
            XCTAssertEqual(fileOverFolder, .failed(.destinationIsFolder("report.txt-folder")))
            XCTAssertTrue(files.fileExists(atPath: folder + "/dir"))

            try Data("second".utf8).write(to: URL(fileURLWithPath: folder + "/second.txt"))
            let both = try await move("second.txt", as: "report.txt", .keepBoth)
            XCTAssertEqual(both, .moved(path: folder + "/into/report 2.txt"))
            XCTAssertEqual(try String(contentsOfFile: folder + "/into/report 2.txt", encoding: .utf8), "second")

            let replaced = try await move("report.txt", .replace)
            XCTAssertEqual(replaced, .moved(path: folder + "/into/report.txt"))
            XCTAssertEqual(try String(contentsOfFile: folder + "/into/report.txt", encoding: .utf8), "new")
            XCTAssertEqual(try files.contentsOfDirectory(atPath: folder + "/into").sorted(),
                           ["dir", "report 2.txt", "report.txt", "report.txt-folder"], "Nothing hidden is left behind")
            XCTAssertEqual(try files.contentsOfDirectory(atPath: folder).sorted(), ["dir", "into"])
        }
    }

    func testImpossibleMovesAreRefusedBeforeTheServerIsAsked() async throws {
        let server = try await connected(name: "Move refusals")
        let folder = server.folder
        try files.createDirectory(atPath: folder + "/outer/inner", withIntermediateDirectories: true)
        try files.createDirectory(atPath: folder + "/real", withIntermediateDirectories: false)
        try files.createSymbolicLink(atPath: folder + "/alias", withDestinationPath: folder + "/real")
        try Data("x".utf8).write(to: URL(fileURLWithPath: folder + "/x.txt"))
        let results = try await server.service.moveItems(profile: server.profile, moves: [
            RemoteMove(source: folder + "/outer", directory: folder + "/outer/inner", name: "outer"),
            RemoteMove(source: folder + "/outer", directory: folder + "/outer", name: "outer"),
            RemoteMove(source: folder + "/x.txt", directory: folder, name: "a/b"),
            RemoteMove(source: folder + "/x.txt", directory: folder, name: ".."),
            RemoteMove(source: folder + "/x.txt", directory: folder, name: "x.txt"),
            RemoteMove(source: folder + "/x.txt", directory: folder + "/alias", name: "x.txt"),
            RemoteMove(source: folder + "/x.txt", directory: folder + "/nowhere", name: "x.txt"),
            RemoteMove(source: folder + "/alias/../x.txt", directory: folder + "/real", name: "x.txt"),
        ])
        XCTAssertEqual(results, [.failed(.intoItself), .failed(.intoItself), .failed(.invalidName), .failed(.invalidName),
                                 .moved(path: folder + "/x.txt"), .failed(.locationMoved), .failed(.locationMoved), .failed(.sourceMissing)])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder).sorted(), ["alias", "outer", "real", "x.txt"])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder + "/real"), [])
    }

    func testANameTakenOrLeftByAnotherMoveInTheSameBatchIsLookedAtAgain() async throws {
        let server = try await connected(name: "Move batch")
        let folder = server.folder
        for name in ["a", "b", "to", "dir"] { try files.createDirectory(atPath: folder + "/" + name, withIntermediateDirectories: false) }
        try Data("file".utf8).write(to: URL(fileURLWithPath: folder + "/a/item"))
        try files.createDirectory(atPath: folder + "/b/item", withIntermediateDirectories: false)
        try Data("first".utf8).write(to: URL(fileURLWithPath: folder + "/dir/one"))
        try Data("second".utf8).write(to: URL(fileURLWithPath: folder + "/dir/two"))
        let results = try await server.service.moveItems(profile: server.profile, moves: [
            // A file takes a free name; a folder told to replace whatever is there must not replace it.
            RemoteMove(source: folder + "/a/item", directory: folder + "/to", name: "item"),
            RemoteMove(source: folder + "/b/item", directory: folder + "/to", name: "item", conflict: .replace),
            // A name another move leaves is free for the one after it.
            RemoteMove(source: folder + "/dir/two", directory: folder + "/dir", name: "three"),
            RemoteMove(source: folder + "/dir/one", directory: folder + "/dir", name: "two"),
        ])
        XCTAssertEqual(results, [.moved(path: folder + "/to/item"), .failed(.cannotReplace("item")),
                                 .moved(path: folder + "/dir/three"), .moved(path: folder + "/dir/two")])
        XCTAssertEqual(try String(contentsOfFile: folder + "/to/item", encoding: .utf8), "file", "The file is not replaced by a folder")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(files.fileExists(atPath: folder + "/b/item", isDirectory: &isDirectory) && isDirectory.boolValue)
        XCTAssertEqual(try String(contentsOfFile: folder + "/dir/two", encoding: .utf8), "first")
        XCTAssertEqual(try String(contentsOfFile: folder + "/dir/three", encoding: .utf8), "second")
    }

    func testManyItemsMoveTogetherAndTwoThatWantOneNameDoNotCollide() async throws {
        let server = try await connected(name: "Move many")
        let folder = server.folder
        try files.createDirectory(atPath: folder + "/from/other", withIntermediateDirectories: true)
        try files.createDirectory(atPath: folder + "/to", withIntermediateDirectories: false)
        var moves: [RemoteMove] = []
        for index in 0..<600 {
            files.createFile(atPath: folder + "/from/item-\(index).txt", contents: Data("\(index)".utf8))
            moves.append(RemoteMove(source: folder + "/from/item-\(index).txt", directory: folder + "/to", name: "item-\(index).txt"))
        }
        files.createFile(atPath: folder + "/from/other/item-0.txt", contents: Data("other".utf8))
        moves.append(RemoteMove(source: folder + "/from/other/item-0.txt", directory: folder + "/to", name: "item-0.txt"))
        let started = ContinuousClock.now
        let results = try await server.service.moveItems(profile: server.profile, moves: moves)
        print("MOVE many count=\(moves.count) seconds=\(started.duration(to: .now))")
        XCTAssertEqual(results.count, 601)
        XCTAssertEqual(results.dropLast().filter { if case .moved = $0 { return true } else { return false } }.count, 600)
        XCTAssertEqual(results.last, .nameTaken(.file))
        XCTAssertEqual(try String(contentsOfFile: folder + "/to/item-0.txt", encoding: .utf8), "0")
        XCTAssertEqual(try String(contentsOfFile: folder + "/from/other/item-0.txt", encoding: .utf8), "other")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder + "/to").count, 600)
    }

    /// Older copies at the destination are replaced a folder's worth at a time, each by the item sent to
    /// its own name, and copies kept beside them each get a name of their own.
    func testManyTakenNamesAreSettledTogetherEachByItsOwnItem() async throws {
        let server = try await connected(name: "Move settle many")
        let folder = server.folder
        for name in ["from", "to", "beside"] { try files.createDirectory(atPath: folder + "/" + name, withIntermediateDirectories: false) }
        var moves: [RemoteMove] = []
        for index in 0..<300 {
            let name = "item-\(index).txt", taken = index % 3 != 0
            files.createFile(atPath: folder + "/from/" + name, contents: Data("new \(index)".utf8))
            if taken { files.createFile(atPath: folder + "/to/" + name, contents: Data("old \(index)".utf8)) }
            moves.append(RemoteMove(source: folder + "/from/" + name, directory: folder + "/to", name: name, conflict: taken ? .replace : .fail))
        }
        // One of the names is a folder's, which is never replaced.
        try files.removeItem(atPath: folder + "/to/item-299.txt")
        try files.createDirectory(atPath: folder + "/to/item-299.txt", withIntermediateDirectories: false)
        let started = ContinuousClock.now
        let results = try await server.service.moveItems(profile: server.profile, moves: moves)
        print("MOVE replacing taken=199 of 300 seconds=\(started.duration(to: .now))")
        XCTAssertEqual(results.last, .failed(.destinationIsFolder("item-299.txt")))
        XCTAssertEqual(Array(results.dropLast()), (0..<299).map { .moved(path: folder + "/to/item-\($0).txt") })
        for index in 0..<299 {
            XCTAssertEqual(try String(contentsOfFile: folder + "/to/item-\(index).txt", encoding: .utf8), "new \(index)")
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder + "/to").count, 300, "nothing hidden is left behind")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder + "/from"), ["item-299.txt"])

        // Kept beside what is there: every item arrives under a name of its own, and nothing is replaced.
        var beside: [RemoteMove] = []
        for index in 0..<120 {
            let name = "item-\(index).txt"
            files.createFile(atPath: folder + "/beside/" + name, contents: Data("beside \(index)".utf8))
            beside.append(RemoteMove(source: folder + "/beside/" + name, directory: folder + "/to", name: name, conflict: .keepBoth))
        }
        let kept = try await server.service.moveItems(profile: server.profile, moves: beside)
        var arrived = Set<String>()
        for (index, result) in kept.enumerated() {
            guard case .moved(let path) = result else { XCTFail("\(index): \(result)"); continue }
            XCTAssertNotEqual(path, folder + "/to/item-\(index).txt")
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "beside \(index)")
            XCTAssertEqual(try String(contentsOfFile: folder + "/to/item-\(index).txt", encoding: .utf8), "new \(index)")
            arrived.insert(path)
        }
        XCTAssertEqual(arrived.count, 120)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder + "/to").count, 420)
    }

    // MARK: Saving

    /// A folder and a file from inside it, both to names that are taken: asked in that order, the file
    /// leaves first and the folder after it, each under a numbered name.
    func testAFolderAndSomethingInsideItAreMovedInTheOrderAsked() async throws {
        let server = try await connected(name: "Move dependent")
        let folder = server.folder
        try files.createDirectory(atPath: folder + "/src/tree", withIntermediateDirectories: true)
        try files.createDirectory(atPath: folder + "/dst/tree", withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: URL(fileURLWithPath: folder + "/src/tree/notes.txt"))
        try Data("stays".utf8).write(to: URL(fileURLWithPath: folder + "/src/tree/other.txt"))
        try Data("older".utf8).write(to: URL(fileURLWithPath: folder + "/dst/notes.txt"))
        let results = try await server.service.moveItems(profile: server.profile, moves: [
            RemoteMove(source: folder + "/src/tree/notes.txt", directory: folder + "/dst", name: "notes.txt", conflict: .keepBoth),
            RemoteMove(source: folder + "/src/tree", directory: folder + "/dst", name: "tree", conflict: .keepBoth)])
        XCTAssertEqual(results, [.moved(path: folder + "/dst/notes 2.txt"), .moved(path: folder + "/dst/tree 2")])
        XCTAssertEqual(try String(contentsOfFile: folder + "/dst/notes 2.txt", encoding: .utf8), "inside")
        XCTAssertEqual(try String(contentsOfFile: folder + "/dst/notes.txt", encoding: .utf8), "older")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder + "/dst/tree 2"), ["other.txt"])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder + "/src"), [])
    }

    /// A file only its owner can read is saved through a hidden copy that was confirmed private before a
    /// byte of the text went into it, and comes out with the mode it had.
    func testAPrivateFileIsReplacedInOneStepAndStaysPrivate() async throws {
        let server = try await connected(name: "Save private")
        let path = server.folder + "/secrets.env"
        try Data("TOKEN=old\n".utf8).write(to: URL(fileURLWithPath: path))
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let before = try await version(of: path, on: server)
        let saved = try await server.service.saveFile(profile: server.profile, path: path, contents: Data("TOKEN=new\n".utf8),
                                                      expecting: .version(before), limit: 1024)
        XCTAssertTrue(saved.replacedAtomically)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "TOKEN=new\n")
        XCTAssertEqual(try files.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder), ["secrets.env"])
    }

    func testSavingReplacesTheFileInOneStepAndKeepsItsModeAndLeavesNothingBehind() async throws {
        for atomic in [true, false] {
            let server = try await connected(name: "Save basics \(atomic)")
            await server.service.setReplacesWithPosixRename(atomic)
            let path = server.folder + "/config.yaml"
            try Data("old: true\n".utf8).write(to: URL(fileURLWithPath: path))
            try files.setAttributes([.posixPermissions: 0o640], ofItemAtPath: path)
            let before = try await version(of: path, on: server)
            let inode = try files.attributesOfItem(atPath: path)[.systemFileNumber] as? Int

            let contents = SFTPUploadIntegrationTests.pattern(1_500_000)
            let saved = try await server.service.saveFile(profile: server.profile, path: path, contents: contents,
                                                          expecting: .version(before), limit: 2 * 1024 * 1024)
            XCTAssertEqual(saved.replacedAtomically, atomic, "Without posix-rename the old file is moved aside first, which is not one step")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), contents)
            XCTAssertEqual(try files.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o640)
            XCTAssertNotEqual(try files.attributesOfItem(atPath: path)[.systemFileNumber] as? Int, inode, "A new file took the name")
            XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder), ["config.yaml"], "No hidden copy is left")
            let after = try await version(of: path, on: server)
            XCTAssertEqual(saved.version, after, "The version returned is what a later read finds")

            // Shorter, and empty: nothing of the old bytes remains.
            let short = try await server.service.saveFile(profile: server.profile, path: path, contents: Data("x".utf8),
                                                          expecting: .version(after), limit: 1024)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("x".utf8))
            _ = try await server.service.saveFile(profile: server.profile, path: path, contents: Data(),
                                                  expecting: short.version.map(RemoteSaveExpectation.version) ?? .anything, limit: 1024)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data())
            XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder), ["config.yaml"])
        }
    }

    func testAFileChangedOrRemovedOnTheServerIsNotOverwrittenUnlessAsked() async throws {
        let server = try await connected(name: "Save conflict")
        let path = server.folder + "/notes.md"
        try Data("as opened".utf8).write(to: URL(fileURLWithPath: path))
        let opened = try await version(of: path, on: server)
        try Data("changed by someone else".utf8).write(to: URL(fileURLWithPath: path))
        let current = try await version(of: path, on: server)

        do {
            _ = try await server.service.saveFile(profile: server.profile, path: path, contents: Data("mine".utf8),
                                                  expecting: .version(opened), limit: 1024)
            XCTFail("A changed file must not be overwritten")
        } catch RemoteSaveError.changed(let found) { XCTAssertEqual(found, current) }
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "changed by someone else")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder), ["notes.md"], "Nothing was written before the refusal")

        let forced = try await server.service.saveFile(profile: server.profile, path: path, contents: Data("mine".utf8),
                                                       expecting: .anything, limit: 1024)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "mine")
        XCTAssertNotNil(forced.version)

        try files.removeItem(atPath: path)
        do {
            _ = try await server.service.saveFile(profile: server.profile, path: path, contents: Data("again".utf8),
                                                  expecting: .version(try XCTUnwrap(forced.version)), limit: 1024)
            XCTFail("A removed file is not quietly created again")
        } catch RemoteSaveError.missing {}
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder), [])
        let again = try await server.service.saveFile(profile: server.profile, path: path, contents: Data("again".utf8), expecting: .anything, limit: 1024)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "again")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder), ["notes.md"])
        // What its mode was is no longer there to ask, so a file put back is this account's alone.
        XCTAssertEqual(try files.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
        let found = try await version(of: path, on: server)
        XCTAssertEqual(again.version, found)
    }

    func testAModeWithSetUserIDIsKeptWhenTheFileIsReplaced() async throws {
        let server = try await connected(name: "Save setuid")
        let path = server.folder + "/shared.txt"
        try Data("old".utf8).write(to: URL(fileURLWithPath: path))
        // Giving a file an owner, even its own, clears this bit, so the mode has to be set after it.
        try files.setAttributes([.posixPermissions: 0o4644], ofItemAtPath: path)
        guard try files.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o4644 else {
            throw XCTSkip("This file system does not keep a set-user-ID bit on a file.")
        }
        let before = try await version(of: path, on: server)
        let inode = try files.attributesOfItem(atPath: path)[.systemFileNumber] as? Int
        let saved = try await server.service.saveFile(profile: server.profile, path: path, contents: Data("new contents".utf8),
                                                      expecting: .version(before), limit: 1024)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "new contents")
        XCTAssertEqual(try files.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o4644, "The whole mode is kept, not only who may read and write")
        XCTAssertTrue(saved.replacedAtomically, "The copy could be given the whole mode, so it took the name in one step")
        XCTAssertNotEqual(try files.attributesOfItem(atPath: path)[.systemFileNumber] as? Int, inode)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.folder), ["shared.txt"])
    }

    func testOnlyARegularWritableFileInItsOwnFolderIsSaved() async throws {
        let server = try await connected(name: "Save refusals")
        let folder = server.folder
        try files.createDirectory(atPath: folder + "/real/dir", withIntermediateDirectories: true)
        try Data("target".utf8).write(to: URL(fileURLWithPath: folder + "/real/target.txt"))
        try files.createSymbolicLink(atPath: folder + "/real/link.txt", withDestinationPath: folder + "/real/target.txt")
        try files.createSymbolicLink(atPath: folder + "/alias", withDestinationPath: folder + "/real")
        try Data("locked".utf8).write(to: URL(fileURLWithPath: folder + "/real/locked.txt"))
        try files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: folder + "/real/locked.txt")
        func save(_ path: String, limit: Int = 1024) async -> Error? {
            do { _ = try await server.service.saveFile(profile: server.profile, path: path, contents: Data("new".utf8), expecting: .anything, limit: limit); return nil }
            catch { return error }
        }
        let link = await save(folder + "/real/link.txt"), directory = await save(folder + "/real/dir")
        XCTAssertEqual(link as? RemoteSaveError, .notRegularFile, "A link is never written through or replaced")
        XCTAssertEqual(directory as? RemoteSaveError, .notRegularFile)
        let aliased = await save(folder + "/alias/target.txt"), locked = await save(folder + "/real/locked.txt")
        XCTAssertEqual(aliased as? RemoteSaveError, .locationMoved)
        XCTAssertEqual(locked as? RemoteSaveError, .readOnly)
        let large = await save(folder + "/real/target.txt", limit: 2)
        XCTAssertEqual(large as? RemoteSaveError, .tooLarge(2))
        let relative = await save("real/target.txt")
        guard case .invalidPath? = relative as? RemoteFileError else { return XCTFail("\(String(describing: relative))") }
        XCTAssertEqual(try String(contentsOfFile: folder + "/real/target.txt", encoding: .utf8), "target")
        XCTAssertEqual(try String(contentsOfFile: folder + "/real/locked.txt", encoding: .utf8), "locked")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder + "/real").sorted(), ["dir", "link.txt", "locked.txt", "target.txt"])
    }

    func testAFileInAFolderThatTakesNoNewFileIsRewrittenWhereItIs() async throws {
        let server = try await connected(name: "Save in place")
        let folder = server.folder + "/fixed", path = folder + "/hosts"
        try files.createDirectory(atPath: folder, withIntermediateDirectories: false)
        try Data("a much longer original line\nand another\n".utf8).write(to: URL(fileURLWithPath: path))
        try files.linkItem(atPath: path, toPath: server.folder + "/second name")
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        let before = try await version(of: path, on: server)
        let inode = try files.attributesOfItem(atPath: path)[.systemFileNumber] as? Int

        let saved = try await server.service.saveFile(profile: server.profile, path: path, contents: Data("short\n".utf8),
                                                      expecting: .version(before), limit: 1024)
        XCTAssertFalse(saved.replacedAtomically)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "short\n", "Cut to the new length")
        XCTAssertEqual(try files.attributesOfItem(atPath: path)[.systemFileNumber] as? Int, inode, "The same file, rewritten")
        XCTAssertEqual(try String(contentsOfFile: server.folder + "/second name", encoding: .utf8), "short\n")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder), ["hosts"])
        let after = try await version(of: path, on: server)
        XCTAssertEqual(saved.version, after)

        // The same check applies: a copy changed since is not written over.
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        try Data("changed elsewhere, at another length".utf8).write(to: URL(fileURLWithPath: path))
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        do {
            _ = try await server.service.saveFile(profile: server.profile, path: path, contents: Data("mine".utf8), expecting: .version(after), limit: 1024)
            XCTFail("A changed file must not be overwritten")
        } catch RemoteSaveError.changed {}
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "changed elsewhere, at another length")
    }

    // MARK: Fixture

    private struct Connected {
        let service: SFTPRemoteFileService
        let profile: ConnectionProfile
        /// An empty folder of this test's own, by its canonical path.
        let folder: String
    }

    private func version(of path: String, on server: Connected) async throws -> RemoteFileVersion {
        let read = try await server.service.readFileIfChanged(profile: server.profile, path: path, allowedRoot: nil, limit: 4 * 1024 * 1024, since: nil)
        guard case .contents(_, let version) = read else { throw XCTSkip("unreadable") }
        return try XCTUnwrap(version)
    }

    private func connected(name: String, port: Int? = nil) async throws -> Connected {
        var fixture = try ManagementFixture()
        if let port { fixture.port = port }
        let stores = try ManagementStores(fixture: fixture)
        let key = try await stores.identity.generate(name: name)
        try fixture.authorize(key.publicKey)
        try await stores.trustFixtureHost()
        let profile = try await stores.profile(identity: key)
        let service = SFTPRemoteFileService(identityStore: stores.identity, trustStore: stores.trust, metadataStore: stores.metadata, timeoutSeconds: 60)
        addTeardownBlock { await service.disconnect() }
        let folder = fixture.files + "/manage-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: folder) }
        return Connected(service: service, profile: profile, folder: folder)
    }
}

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var reported: [RemoteDeleteProgress] = []
    var values: [RemoteDeleteProgress] { lock.withLock { reported } }
    func record(_ progress: RemoteDeleteProgress) { lock.withLock { reported.append(progress) } }
}

private struct ManagementFixture {
    let directory: String
    var port: Int
    let username: String
    var files: String { directory + "/files" }
    init() throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["REMOTEFILES_SFTP_FIXTURE"],
              let port = Int(env["REMOTEFILES_SFTP_PORT"] ?? ""),
              let username = env["REMOTEFILES_SFTP_USER"] else {
            throw XCTSkip("Run scripts/test-openssh.sh to create an isolated real OpenSSH fixture.")
        }
        self.directory = directory; self.port = port; self.username = username
    }
    func authorize(_ publicKey: String) throws {
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: directory + "/authorized_keys"))
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data((publicKey + "\n").utf8))
    }
}

private struct ManagementStores {
    let fixture: ManagementFixture
    let identity: IdentityStore
    let metadata: MetadataStore
    let trust: HostTrustStore
    init(fixture: ManagementFixture) throws {
        self.fixture = fixture
        let folder = URL(fileURLWithPath: fixture.directory).appendingPathComponent(UUID().uuidString)
        identity = IdentityStore(secretStore: ManagementSecrets())
        metadata = try MetadataStore(fileURL: folder.appendingPathComponent("metadata.json"))
        trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
    }
    func profile(identity: IdentityMetadata) async throws -> ConnectionProfile {
        let profile = ConnectionProfile(name: "OpenSSH fixture", host: "127.0.0.1", port: fixture.port,
                                        username: fixture.username, identityID: identity.id, startingDirectory: fixture.files)
        var value = AppMetadata()
        value.identities = [identity]; value.connections = [profile]
        try await metadata.save(value)
        return profile
    }
    func trustFixtureHost() async throws {
        let publicKey = try String(contentsOfFile: fixture.directory + "/host.pub", encoding: .utf8)
        let details = try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: publicKey))
        try await trust.trustUnknown(endpoint: HostEndpoint(host: "127.0.0.1", port: fixture.port), key: details)
    }
}

private final class ManagementSecrets: IdentitySecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [String: Data] = [:]
    func save(_ value: Data, reference: String) throws { lock.withLock { data[reference] = value } }
    func load(reference: String) throws -> Data {
        try lock.withLock {
            guard let value = data[reference] else { throw IdentityError.missingSecret }
            return value
        }
    }
    func delete(reference: String) throws { lock.withLock { _ = data.removeValue(forKey: reference) } }
}
