import XCTest
@testable import RemoteFilesCore

final class RemoteFileManagementTests: XCTestCase {
    private let profile = ConnectionProfile(id: UUID(), name: "Demo", host: "demo.invalid", username: "demo", identityID: UUID(), startingDirectory: "/Projects")
    private let service = DemoRemoteFileService(delayNanoseconds: 0)

    override func setUp() async throws { await DemoUploads.shared.reset() }
    override func tearDown() async throws { await DemoUploads.shared.reset() }

    private func names(_ path: String) async throws -> Set<String> {
        Set(try await service.listDirectory(profile: profile, path: path).entries.map(\.name))
    }

    func testSaveCopyAndSecondServerChangeNeverOverwriteAnotherVersion() async throws {
        let path = "/Projects/copy.txt"
        let created = try await service.saveFile(profile: profile, path: path, contents: Data("draft".utf8), expecting: .absent, limit: 256)
        let reviewed = try XCTUnwrap(created.version)
        let file = RemoteEntry(name: "copy.txt", path: path, kind: .file)
        let compared = try await service.readVerifiedSnapshot(profile: profile, entry: file, limit: 256)
        XCTAssertEqual(compared.data, Data("draft".utf8))
        XCTAssertEqual(compared.version, reviewed)
        _ = try await service.saveFile(profile: profile, path: path, contents: Data("updated".utf8), expecting: .version(reviewed), limit: 256)
        for check in [RemoteSaveExpectation.absent, .version(reviewed)] {
            do {
                _ = try await service.saveFile(profile: profile, path: path, contents: Data(), expecting: check, limit: 256)
                XCTFail("Expected a conflict")
            } catch RemoteSaveError.changed {}
        }
        let actual = try await service.readFile(profile: profile, path: path, limit: 256)
        XCTAssertEqual(actual, Data("updated".utf8))
    }

    func testCreateFolderIsExclusiveAndStartsEmpty() async throws {
        try await service.createFolder(profile: profile, directory: "/Projects", name: "New")
        let items = try await names("/Projects/New")
        XCTAssertTrue(items.isEmpty)
        for invalid in ["New", ".", "..", "bad/path", ""] {
            do {
                try await service.createFolder(profile: profile, directory: "/Projects", name: invalid)
                XCTFail("Unexpected creation")
            } catch {}
        }
    }

    func testOnlyAbsolutePathsOfWholeNamesCanBeManaged() {
        XCTAssertEqual(ManagedPath("/srv/www/index.html")?.directory, "/srv/www")
        XCTAssertEqual(ManagedPath("/srv/www/index.html")?.name, "index.html")
        XCTAssertEqual(ManagedPath("/top")?.directory, "/")
        for path in ["", "/", "relative/file", "/srv/../etc/passwd", "/srv/./file", "/srv//file", "/srv/file/", "/srv/nul\0byte", "."] {
            XCTAssertNil(ManagedPath(path), path.debugDescription)
        }
    }

    func testMovesThatCanNeverHappenAreRefusedBeforeAnythingIsAsked() {
        XCTAssertNil(RemoteMove(source: "/a/b", directory: "/c", name: "b").refusal)
        XCTAssertEqual(RemoteMove(source: "/a/b", directory: "/a/b", name: "b").refusal, .intoItself)
        XCTAssertEqual(RemoteMove(source: "/a/b", directory: "/a/b/c/d", name: "x").refusal, .intoItself)
        // A sibling whose name merely starts the same is somewhere else.
        XCTAssertNil(RemoteMove(source: "/a/b", directory: "/a/bc", name: "b").refusal)
        for name in ["", ".", "..", "a/b", "nul\0"] {
            XCTAssertEqual(RemoteMove(source: "/a/b", directory: "/c", name: name).refusal, .invalidName, name.debugDescription)
        }
        XCTAssertEqual(RemoteMove(source: "relative", directory: "/c", name: "x").refusal, .sourceMissing)
        XCTAssertEqual(RemoteMove(source: "/", directory: "/c", name: "x").refusal, .sourceMissing)
        XCTAssertTrue(RemoteMove(source: "/a/b", directory: "/a", name: "b").isUnchanged)
        XCTAssertFalse(RemoteMove(source: "/a/b", directory: "/a", name: "B").isUnchanged)
        XCTAssertEqual(RemoteMove(source: "/a/b", directory: "/", name: "c").destination, "/c")
    }

    func testDemoDeletesFilesAndFoldersAndReportsProgress() async throws {
        let before = try await names("/Projects")
        XCTAssertTrue(before.isSuperset(of: ["Example.swift", "Thousand files", "Empty"]))
        let progress = LockedList<RemoteDeleteProgress>()
        let outcome = try await service.deleteItems(profile: profile, items: [.init(path: "/Projects/Example.swift", kind: .file),
                                                                                .init(path: "/Projects/Thousand files", kind: .directory)]) { progress.add($0) }
        XCTAssertTrue(outcome.isComplete)
        XCTAssertEqual(outcome.removed, 1_002)
        XCTAssertEqual(progress.values.last?.removed, 1_002)
        XCTAssertEqual(progress.values.map(\.removed), progress.values.map(\.removed).sorted())
        let after = try await names("/Projects")
        XCTAssertEqual(after, before.subtracting(["Example.swift", "Thousand files"]))
        do { _ = try await service.listDirectory(profile: profile, path: "/Projects/Thousand files"); XCTFail("a deleted folder should not list") }
        catch {}
        do { _ = try await service.readFile(profile: profile, path: "/Projects/Example.swift", limit: 1_024); XCTFail("a deleted file should not read") }
        catch {}
        do { _ = try await service.deleteItems(profile: profile, items: [.init(path: "/Projects/../etc", kind: .file)]) { _ in }; XCTFail("an invalid path should be refused") }
        catch RemoteFileError.invalidPath {}
    }

    func testDemoRenamesAndMovesWithEachAnswerToATakenName() async throws {
        // A rename in place.
        var results = try await service.moveItems(profile: profile, moves: [.init(source: "/Projects/Example.swift", directory: "/Projects", name: "Renamed.swift")])
        XCTAssertEqual(results, [.moved(path: "/Projects/Renamed.swift")])
        let renamed = try await service.readFile(profile: profile, path: "/Projects/Renamed.swift", limit: 4_096)
        XCTAssertTrue(String(decoding: renamed, as: UTF8.self).contains("import Foundation"))
        let listed = try await names("/Projects")
        XCTAssertTrue(listed.contains("Renamed.swift") && !listed.contains("Example.swift"))

        // A taken name is reported, then numbered or replaced as answered.
        results = try await service.moveItems(profile: profile, moves: [.init(source: "/Projects/Renamed.swift", directory: "/Projects", name: "Icon.svg")])
        XCTAssertEqual(results, [.nameTaken(.file)])
        results = try await service.moveItems(profile: profile, moves: [.init(source: "/Projects/Renamed.swift", directory: "/Projects", name: "Icon.svg", conflict: .keepBoth)])
        guard case .moved(let numbered) = results[0] else { return XCTFail("\(results)") }
        XCTAssertNotEqual(numbered, "/Projects/Icon.svg")
        XCTAssertTrue(RemotePath.name(of: numbered).hasPrefix("Icon"))
        results = try await service.moveItems(profile: profile, moves: [.init(source: numbered, directory: "/Projects", name: "Icon.svg", conflict: .replace)])
        XCTAssertEqual(results, [.moved(path: "/Projects/Icon.svg")])
        let replaced = try await service.readFile(profile: profile, path: "/Projects/Icon.svg", limit: 4_096)
        XCTAssertEqual(replaced, renamed)

        // A folder never replaces anything, and nothing replaces a folder.
        results = try await service.moveItems(profile: profile, moves: [
            .init(source: "/Projects/Empty", directory: "/Projects", name: "Icon.svg", conflict: .replace),
            .init(source: "/Projects/Icon.svg", directory: "/Projects", name: "Empty", conflict: .replace),
            .init(source: "/Projects/Empty", directory: "/Projects/Empty", name: "Empty"),
            .init(source: "/Projects/Missing.txt", directory: "/Projects/Empty", name: "Missing.txt"),
        ])
        XCTAssertEqual(results, [.failed(.cannotReplace("Icon.svg")), .failed(.destinationIsFolder("Empty")), .failed(.intoItself), .failed(.sourceMissing)])
    }

    func testAMovedDemoFolderKeepsWhatItHolds() async throws {
        let inside = try await names("/Projects/Reports")
        XCTAssertFalse(inside.isEmpty)
        let results = try await service.moveItems(profile: profile, moves: [.init(source: "/Projects/Reports", directory: "/Projects/Empty", name: "Archive")])
        XCTAssertEqual(results, [.moved(path: "/Projects/Empty/Archive")])
        let moved = try await service.listDirectory(profile: profile, path: "/Projects/Empty/Archive")
        XCTAssertEqual(Set(moved.entries.map(\.name)), inside)
        XCTAssertTrue(moved.entries.allSatisfy { $0.path.hasPrefix("/Projects/Empty/Archive/") })
        let top = try await names("/Projects")
        XCTAssertFalse(top.contains("Reports"))
        let holder = try await names("/Projects/Empty")
        XCTAssertEqual(holder, ["Archive"])
        // A file inside it opens at its new path.
        if let file = moved.entries.first(where: { $0.kind == .file && ($0.size ?? 0) > 0 }) {
            let bytes = try await service.readFile(profile: profile, path: file.path, limit: DemoUploads.keptBytes)
            XCTAssertFalse(bytes.isEmpty)
        }
    }

    /// A server that opens only so many folders at once refuses the rest. Each must still be emptied once
    /// the others have finished, however few handles there are and however long the first ones are held.
    func testFoldersRefusedForWantOfHandlesAreAllEmptiedInTheEnd() {
        for handles in [1, 2, 4, 10, 200] {
            for folders in [2, 5, 300, 1_000] {
                var backOff = FolderBackOff(width: SFTPRemoteFileService.deleteFolderWidth)
                var waiting = Array(0..<folders), refused: [Int] = [], refusals = [Int](repeating: 0, count: folders)
                var startedAt = [Int](repeating: 0, count: folders)
                var open: [Int] = [], turnedAway: [Int] = [], running = 0, emptied = 0, failed = 0, attempts = 0, widest = 0
                func launch() {
                    while running < backOff.width, let next = waiting.popLast() ?? (backOff.mayRetry || running == 0 ? refused.popLast() : nil) {
                        startedAt[next] = backOff.width; running += 1; attempts += 1
                        if open.count < handles { open.append(next) } else { turnedAway.append(next) }
                        widest = max(widest, open.count)
                    }
                }
                launch()
                // The folders that were opened are held as long as they can be: every refusal is heard first.
                while running > 0 {
                    if !turnedAway.isEmpty {
                        let folder = turnedAway.removeFirst()
                        running -= 1
                        if backOff.retry(startedAtWidth: startedAt[folder], running: running, refusals: &refusals[folder],
                                         limit: SFTPRemoteFileService.deletePasses) { refused.append(folder) } else { failed += 1 }
                    } else {
                        open.removeFirst(); running -= 1; emptied += 1; backOff.progressed()
                    }
                    launch()
                }
                XCTAssertEqual(failed, 0, "\(handles) handles, \(folders) folders")
                XCTAssertEqual(emptied, folders, "\(handles) handles, \(folders) folders")
                XCTAssertEqual(widest, min(handles, folders, SFTPRemoteFileService.deleteFolderWidth), "\(handles) handles, \(folders) folders")
                // Narrowing takes a few wasted asks, and then each folder is asked for about once.
                XCTAssertLessThanOrEqual(attempts, folders * 2 + 1_100, "\(handles) handles, \(folders) folders")
            }
        }
        // A folder the server will not open even with nothing else open is given up, and not asked for ever.
        var backOff = FolderBackOff(width: 1), refusals = 0, asked = 0
        while backOff.retry(startedAtWidth: 1, running: 0, refusals: &refusals, limit: SFTPRemoteFileService.deletePasses) { asked += 1 }
        XCTAssertEqual(asked, SFTPRemoteFileService.deletePasses)
    }

    /// One folder the server never opens, for a reason that has nothing to do with handles, is refused
    /// again and again while the rest of a large deletion goes on. It narrows the deletion only for a
    /// while: the folders after it are still emptied many at a time.
    func testAFolderRefusedForAnotherReasonDoesNotSlowTheRestForGood() {
        let full = SFTPRemoteFileService.deleteFolderWidth, folders = 2_000, stubborn = 0
        var backOff = FolderBackOff(width: full), refusals = 0, startedAt = [Int](repeating: 0, count: folders)
        var waiting = Array((1..<folders).reversed()) + [stubborn], refused: [Int] = [], running: [Int] = []
        var emptied = 0, givenUp = false, rounds = 0, widthSum = 0
        func launch() {
            while running.count < backOff.width, let next = waiting.popLast() ?? (backOff.mayRetry || running.isEmpty ? refused.popLast() : nil) {
                startedAt[next] = backOff.width; running.append(next)
            }
        }
        launch()
        while !running.isEmpty {
            // One round trip: everything in hand is answered, in the order it was asked.
            rounds += 1; widthSum += running.count
            let answered = running; running = []
            for (place, folder) in answered.enumerated() {
                let others = answered.count - place - 1 + running.count
                if folder == stubborn {
                    if backOff.retry(startedAtWidth: startedAt[folder], running: others, refusals: &refusals,
                                     limit: SFTPRemoteFileService.deletePasses) { refused.append(folder) } else { givenUp = true }
                } else {
                    emptied += 1; backOff.progressed()
                }
            }
            launch()
        }
        XCTAssertEqual(emptied, folders - 1)
        XCTAssertTrue(givenUp, "the folder the server will not open is reported in the end, not asked for ever")
        // With nothing refused this takes 2,000 / 128, about 16 round trips. Narrowing at every refusal took hundreds.
        XCTAssertLessThan(rounds, 24, "average width \(widthSum / max(rounds, 1))")
        XCTAssertEqual(backOff.width, full, "a folder refused on its own does not narrow the deletion")
    }

    /// The folder the server never opens is refused while nothing else waits to be started and one large
    /// folder beside it is still being read. It is not asked for again and again in the meantime, and the
    /// folders found in the large one are emptied at the full width.
    func testAFolderRefusedWhileOnlyASlowOneRunsIsNotAskedForAgainUntilThatOneIsDone() {
        let full = SFTPRemoteFileService.deleteFolderWidth, stubborn = -1, slow = -2, children = 2_000
        var backOff = FolderBackOff(width: full), refusals = 0, startedAt: [Int: Int] = [:]
        var waiting = [slow, stubborn], refused: [Int] = [], running: [Int] = []
        var slowRounds = 8, emptied = 0, givenUp = false, asked = 0, rounds = 0, widthWhenFound = 0
        func launch() {
            while running.count < backOff.width, let next = waiting.popLast() ?? (backOff.mayRetry || running.isEmpty ? refused.popLast() : nil) {
                startedAt[next] = backOff.width; running.append(next)
                if next == stubborn { asked += 1 }
            }
        }
        launch()
        while !running.isEmpty {
            // One round trip. The scheduler hears one answer at a time and starts what it can after each,
            // as the deletion does.
            rounds += 1
            let answered = running
            for folder in answered {
                if folder == slow, slowRounds > 1 { slowRounds -= 1; continue } // Still being read.
                running.removeAll { $0 == folder }
                if folder == stubborn {
                    if backOff.retry(startedAtWidth: startedAt[folder] ?? 0, running: running.count, refusals: &refusals,
                                     limit: SFTPRemoteFileService.deletePasses) { refused.append(folder) } else { givenUp = true }
                } else {
                    if folder == slow { waiting.append(contentsOf: 0..<children); widthWhenFound = backOff.width } else { emptied += 1 }
                    backOff.progressed()
                }
                launch()
            }
        }
        XCTAssertEqual(emptied, children)
        XCTAssertTrue(givenUp)
        XCTAssertEqual(widthWhenFound, full, "refused on its own, it has not narrowed what the large folder's contents are emptied at")
        XCTAssertEqual(backOff.width, full)
        XCTAssertLessThan(rounds, 8 + children / full + 12)
        // Once while the slow one ran, then again only as others were dealt with or nothing else was open.
        XCTAssertLessThan(asked, children / full + SFTPRemoteFileService.deletePasses + 4)
    }

    func testOnlyAFileEveryoneCanReadIsCopiedBeforeTheCopyIsKnownToBePrivate() {
        for mode: UInt32 in [0o644, 0o664, 0o755, 0o100644, 0o444] { XCTAssertTrue(SFTPRemoteFileService.readableByEveryone(mode), String(mode, radix: 8)) }
        // Somebody is kept out of each of these, so the copy's mode is confirmed before its first byte.
        for mode: UInt32 in [0o600, 0o620, 0o640, 0o660, 0o604, 0o400, 0o700, 0o100640] {
            XCTAssertFalse(SFTPRemoteFileService.readableByEveryone(mode), String(mode, radix: 8))
        }
        XCTAssertFalse(SFTPRemoteFileService.readableByEveryone(nil), "a mode the server did not report is not assumed to be open")
    }

    /// Progress is shown no more than ten times a second. A deletion that stops is described from what
    /// was last shown, so the counts are shown once more as it ends.
    func testADeletionThatStopsHasShownEverythingItRemoved() {
        let seen = LockedList<RemoteDeleteProgress>()
        let tally = DeleteTally { seen.add($0) }
        tally.fail("/refused", .other)
        for _ in 0..<5 { tally.removedOne() }
        XCTAssertEqual(seen.values.last, RemoteDeleteProgress(removed: 0, failed: 1), "shown at once, and nothing since")
        tally.report()
        XCTAssertEqual(seen.values.last, RemoteDeleteProgress(removed: 5, failed: 1))
    }

    /// What decides, once a server has refused to confirm the hidden copy's mode, whether a byte may go
    /// into it. A file that had gone is then not put back at all (`RemoteSaveError.notPrivate`).
    func testACopyTheServerWouldNotConfirmIsOnlyWrittenIfNobodyElseCanReadIt() {
        for mode: UInt32 in [0o600, 0o400, 0o700, 0o100600] { XCTAssertFalse(SFTPRemoteFileService.copyIsOpen(mode), String(mode, radix: 8)) }
        for mode: UInt32 in [0o644, 0o640, 0o604, 0o660, 0o620, 0o602, 0o100644] { XCTAssertTrue(SFTPRemoteFileService.copyIsOpen(mode), String(mode, radix: 8)) }
        XCTAssertTrue(SFTPRemoteFileService.copyIsOpen(nil), "a mode the server did not report is not assumed to be private")
    }

    func testAnswersThatArrivedAreKeptWhenAMoveBesideThemIsCutOff() async {
        struct Dropped: Error {}
        let kept = Kept()
        do {
            try await SFTPRemoteFileService.gather(Array(0..<12), work: { index in
                // The fourth is cut off early; some answer before it and some only after.
                if index == 3 { try await Task.sleep(for: .milliseconds(20)); throw Dropped() }
                if index > 7 { try await Task.sleep(for: .milliseconds(80)) }
                return .moved(path: "/to/\(index)")
            }, record: { kept.record($0, $1) })
            XCTFail("the failure is still reported")
        } catch { XCTAssertTrue(error is Dropped) }
        XCTAssertEqual(kept.values.keys.sorted(), [0, 1, 2, 4, 5, 6, 7, 8, 9, 10, 11], "every move the server answered is known")
        XCTAssertEqual(kept.values[9], .moved(path: "/to/9"))
    }

    func testMovesThatCannotTouchOneAnotherAreSettledTogetherAndOthersInOrder() {
        func move(_ source: String, _ name: String, _ conflict: UploadConflictPolicy = .replace) -> RemoteMove {
            RemoteMove(source: source, directory: "/to", name: name, conflict: conflict)
        }
        XCTAssertTrue(SFTPRemoteFileService.settlesTogether([0, 1], of: [move("/from/a", "a"), move("/from/b", "b")]))
        XCTAssertFalse(SFTPRemoteFileService.settlesTogether([0, 1], of: [move("/from/a", "a"), move("/from/b", "a")]), "two for one name")
        XCTAssertFalse(SFTPRemoteFileService.settlesTogether([0, 1], of: [move("/from/a", "a"), move("/from/b", "b", .keepBoth)]),
                       "a numbered name could be the one another replaces")
        XCTAssertFalse(SFTPRemoteFileService.settlesTogether([0, 1], of: [move("/to/b", "c"), move("/from/a", "b")]),
                       "a name one move leaves is not replaced before it has left")
        // Told apart by their bytes, as the server tells them.
        XCTAssertTrue(SFTPRemoteFileService.settlesTogether([0, 1], of: [move("/from/a", "caf\u{E9}"), move("/from/b", "cafe\u{301}")]))
        // A folder and something inside it: if the folder went first, the path the other starts from would go with it.
        XCTAssertFalse(SFTPRemoteFileService.settlesTogether([0, 1], of: [move("/from/tree/notes.txt", "notes.txt", .keepBoth),
                                                                           move("/from/tree", "tree", .keepBoth)]))
        XCTAssertFalse(SFTPRemoteFileService.settlesTogether([0, 1], of: [
            move("/from/a", "a"), RemoteMove(source: "/from/b", directory: "/from/a/inside", name: "b", conflict: .replace)]),
                       "nor is anything sent into a folder that is itself on its way")
        XCTAssertTrue(SFTPRemoteFileService.settlesTogether([0, 1], of: [move("/from/tree/a", "a"), move("/from/tree/b", "b")]),
                      "siblings share a folder and nothing else")
    }

    func testDemoLeavesANameThatHoldsSomethingElseThanWasChosen() async throws {
        // Agreed to as a file, the name holds a folder: nothing in it goes.
        let outcome = try await service.deleteItems(profile: profile, items: [.init(path: "/Projects/Thousand files", kind: .file),
                                                                              .init(path: "/Projects/Example.swift", kind: .directory)]) { _ in }
        XCTAssertEqual(outcome.removed, 0)
        XCTAssertEqual(outcome.failures, [.init(path: "/Projects/Thousand files", reason: .changed), .init(path: "/Projects/Example.swift", reason: .changed)])
        let after = try await names("/Projects")
        XCTAssertTrue(after.isSuperset(of: ["Thousand files", "Example.swift"]))
    }

    func testDemoQuickOpenResolvesThePastedPathOrReportsItMissing() async throws {
        for path in ["/Projects/Example.swift", "/Projects/Reports/2026/Roadmap notes.md", "/Projects/Notes — 東京.txt"] {
            let resolved = try await service.resolveEntry(profile: profile, path: path)
            XCTAssertEqual(resolved.path, path)
            XCTAssertEqual(resolved.kind, .file)
        }
        let alias = try await service.resolveEntry(profile: profile, path: "/Projects/Latest report")
        XCTAssertEqual(alias.path, "/Projects/Weekly review.md")
        for path in ["/Projects/nothing.txt", "/Projects/absent/Example.swift", "/Projects/Old notes"] {
            do {
                _ = try await service.resolveEntry(profile: profile, path: path)
                XCTFail("An unknown path should not open a different sample")
            } catch RemoteFileError.notFound {}
        }
    }

    func testDemoReadsGiveTheVersionASaveIsCheckedAgainst() async throws {
        let path = "/Projects/Example.swift"
        guard case .contents(let bytes, let opened?) = try await service.readFileIfChanged(profile: profile, path: path, allowedRoot: nil, limit: 4_096, since: nil) else {
            return XCTFail("Demo reads carry a version, so its editor is checked as a server's is")
        }
        XCTAssertEqual(opened.size, UInt64(bytes.count))
        // Someone else saves first.
        _ = try await service.saveFile(profile: profile, path: path, contents: Data("// theirs, longer\n".utf8), expecting: .anything, limit: 4_096)
        do {
            _ = try await service.saveFile(profile: profile, path: path, contents: Data("// mine\n".utf8), expecting: .version(opened), limit: 4_096)
            XCTFail("a file changed since it was read is not saved over unasked")
        } catch RemoteSaveError.changed(let found) { XCTAssertEqual(found?.size, 18) }
        let kept = try await service.readFile(profile: profile, path: path, limit: 4_096)
        XCTAssertEqual(kept, Data("// theirs, longer\n".utf8))
        guard case .contents(_, let current?) = try await service.readFileIfChanged(profile: profile, path: path, allowedRoot: nil, limit: 4_096, since: nil) else { return XCTFail() }
        _ = try await service.saveFile(profile: profile, path: path, contents: Data("// mine\n".utf8), expecting: .version(current), limit: 4_096)
    }

    func testDemoSavesAnEditAndChecksWhatWasExpected() async throws {
        let path = "/Projects/Example.swift"
        let edited = Data("// edited\n".utf8)
        let saved = try await service.saveFile(profile: profile, path: path, contents: edited, expecting: .anything, limit: 1_024)
        XCTAssertTrue(saved.replacedAtomically)
        XCTAssertEqual(saved.version?.size, UInt64(edited.count))
        let read = try await service.readFile(profile: profile, path: path, limit: 1_024)
        XCTAssertEqual(read, edited)
        let listed = try await service.listDirectory(profile: profile, path: "/Projects").entries.first { $0.name == "Example.swift" }
        XCTAssertEqual(listed?.size, UInt64(edited.count))

        do { _ = try await service.saveFile(profile: profile, path: path, contents: Data(count: 2_000), expecting: .anything, limit: 1_024); XCTFail("too large") }
        catch RemoteSaveError.tooLarge(1_024) {}
        do { _ = try await service.saveFile(profile: profile, path: "/Projects/Empty", contents: edited, expecting: .anything, limit: 1_024); XCTFail("a folder") }
        catch RemoteSaveError.notRegularFile {}
        // A file that has gone is only put back when that was agreed to.
        _ = try await service.deleteItems(profile: profile, items: [.init(path: path, kind: .file)]) { _ in }
        let version = try XCTUnwrap(saved.version)
        do { _ = try await service.saveFile(profile: profile, path: path, contents: edited, expecting: .version(version), limit: 1_024); XCTFail("missing") }
        catch RemoteSaveError.missing {}
        _ = try await service.saveFile(profile: profile, path: path, contents: edited, expecting: .anything, limit: 1_024)
        let back = try await names("/Projects")
        XCTAssertTrue(back.contains("Example.swift"))
    }
}

private final class Kept: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [Int: RemoteMoveResult] = [:]
    var values: [Int: RemoteMoveResult] { lock.withLock { held } }
    func record(_ index: Int, _ result: RemoteMoveResult) { lock.withLock { held[index] = result } }
}

extension RemoteFileManagementTests {
    func testChmodVerifiesAllBitsAndNeverRepeatsAnAcceptedWrite() async throws {
        let entry = RemoteEntry(name: "file", path: "/file", kind: .file, permissions: 0o4644)
        for actual: UInt32? in [0o4755, 0o755, 0o4644, nil] {
            var writes: [UInt32] = [], reads = 0
            do {
                try await SFTPRemoteFileService.changePermissions(of: entry, to: 0o755) { mode in
                    writes.append(mode)
                } lstat: {
                    reads += 1
                    if reads == 1 { return entry }
                    guard let actual else { throw RemoteFileError.permissionDenied }
                    return RemoteEntry(name: entry.name, path: entry.path, kind: .file, permissions: actual)
                }
                XCTAssertEqual(actual, 0o4755)
            } catch let error as PermissionVerificationError {
                XCTAssertNotEqual(actual, 0o4755)
                XCTAssertEqual(error, PermissionVerificationError(expected: 0o4755, actual: actual))
                XCTAssertTrue(error.localizedDescription.contains("Refresh"))
            }
            XCTAssertEqual(writes, [0o4755])
            XCTAssertEqual(reads, 2)
        }
    }

    func testDemoChmodPreservesContentsRefusesLinksAndStaleModes() async throws {
        let listing = try await service.listDirectory(profile: profile, path: "/Projects")
        let entry = try XCTUnwrap(listing.entries.first { $0.name == "Example.swift" })
        XCTAssertEqual(entry.permissions, 0o644)
        let original = try await service.readFile(profile: profile, path: entry.path, limit: 8192)
        try await service.setPermissions(profile: profile, entry: entry, permissions: 0o107600)
        let updated = try await service.resolveEntry(profile: profile, path: entry.path)
        XCTAssertEqual(updated.permissions, 0o600)
        let bytes = try await service.readFile(profile: profile, path: entry.path, limit: 8192)
        XCTAssertEqual(original, bytes)
        do { try await service.setPermissions(profile: profile, entry: entry, permissions: 0o777); XCTFail("Stale mode") }
        catch RemoteFileError.operationFailed {}
        let link = try XCTUnwrap(listing.entries.first { $0.kind == .symlink })
        do { try await service.setPermissions(profile: profile, entry: link, permissions: 0o777); XCTFail("Changed link") }
        catch RemoteFileError.invalidPath {}
    }
}
