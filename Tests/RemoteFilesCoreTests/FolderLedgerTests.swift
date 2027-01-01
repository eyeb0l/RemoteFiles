import SQLite3
import XCTest
@testable import RemoteFilesCore

final class FolderLedgerTests: XCTestCase {
    private let files = FileManager.default
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID())", isDirectory: true)
    private var database: URL { directory.appendingPathComponent("members.sqlite") }

    override func tearDown() { try? files.removeItem(at: directory) }

    func testJournalProtectionFailurePreservesItsOriginWithoutThePrivatePath() throws {
        let problem = CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: database.path])
        XCTAssertThrowsError(try FolderLedger.requireProtection { throw problem }) { error in
            guard case FolderLedger.Failure.protection = error else { return XCTFail("Lost the ledger error") }
            XCTAssertFalse(error.localizedDescription.contains(self.database.path))
        }
        var applied = false
        try FolderLedger.requireProtection { applied = true }
        XCTAssertTrue(applied)
    }

    func testCreationIsExclusiveAndOpeningNeverCreatesOrReplacesData() throws {
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: false))
        XCTAssertFalse(files.fileExists(atPath: directory.path))
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        let original = Data("unrelated".utf8)
        try original.write(to: database)
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: true))
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: false))
        XCTAssertEqual(try Data(contentsOf: database), original)
        try files.removeItem(at: database)
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: false))
        XCTAssertFalse(files.fileExists(atPath: database.path))
    }

    func testPrivateDirectoryAndDatabaseHaveNoPersistentSidecars() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        try ledger.apply(inserting: [.init(path: "private", kind: .file)])
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: true))
        try ledger.close()
        XCTAssertEqual(try files.contentsOfDirectory(atPath: directory.path), [database.lastPathComponent])
        for (url, mode) in [(directory, 0o700), (database, 0o600)] {
            let attributes = try files.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, mode)
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            #if os(iOS)
            let protection = attributes[.protectionKey] as? FileProtectionType
            if ProcessInfo.processInfo.environment["SIMULATOR_UDID"] != nil {
                // A simulator may omit the data-protection attribute.
                XCTAssertTrue(protection.map { $0 == .complete } ?? true)
            } else {
                XCTAssertEqual(protection, .complete)
            }
            #endif
        }
        let reopened = try FolderLedger(directory: directory, create: false)
        XCTAssertNotNil(try reopened.member(path: "private"))
    }

    func testReopenRefusesLinksAndUnexpectedSidecarsWithoutRemovingThem() throws {
        try FolderLedger(directory: directory, create: true).close()
        let journal = directory.appendingPathComponent("members.sqlite-journal")
        try files.createSymbolicLink(at: journal, withDestinationURL: database)
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: false))
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: journal.path), database.path)
        try files.removeItem(at: journal)
        let wal = directory.appendingPathComponent("members.sqlite-wal")
        try Data("foreign".utf8).write(to: wal)
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: false))
        XCTAssertEqual(try Data(contentsOf: wal), Data("foreign".utf8))
        try files.removeItem(at: wal)
        let link = directory.appendingPathExtension("link")
        try files.createSymbolicLink(at: link, withDestinationURL: directory)
        defer { try? files.removeItem(at: link) }
        XCTAssertThrowsError(try FolderLedger(directory: link, create: false))
        try FolderLedger(directory: directory, create: false).close()
    }

    func testCheckpointsAndTotalsSurviveReopenAndCountersStartAtZero() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        var root = FolderMember(path: "", kind: .directory)
        try ledger.apply()
        XCTAssertEqual(ledger.commits, 0)
        try ledger.apply(inserting: [root])
        let time = Date(timeIntervalSinceReferenceDate: 123_456.125)
        var file = FolderMember(path: "it's a file", kind: .file, size: 12, modifiedAt: time, state: .started,
                                bytes: 3, problem: "partial\0message", versionSize: 13, versionDate: time.addingTimeInterval(1))
        let empty = FolderMember(path: "empty", kind: .directory, state: .failed)
        let unknown = FolderMember(path: ".hidden", kind: .file, state: .failed)
        root.state = .complete
        try ledger.apply(inserting: [file, empty, unknown], replacing: [root])
        let first = try ledger.totals()
        XCTAssertEqual(first, .init(files: 2, directories: 2, completedFiles: 0, completedDirectories: 1,
                                    failed: 2, completedBytes: 0, listedBytes: 12))
        XCTAssertEqual(ledger.commits, 2)
        XCTAssertEqual(ledger.changes, 5)
        try ledger.close()
        try ledger.close()
        XCTAssertThrowsError(try ledger.apply())
        XCTAssertThrowsError(try ledger.totals())
        XCTAssertThrowsError(try ledger.member(path: ""))
        XCTAssertThrowsError(try ledger.page(kind: .file, after: 0, limit: 1))

        let next = try FolderLedger(directory: directory, create: false)
        XCTAssertEqual(next.commits, 0)
        XCTAssertEqual(next.changes, 0)
        XCTAssertEqual(try next.totals(), first)
        let saved = try XCTUnwrap(next.member(path: file.path))
        XCTAssertEqual(saved.id, file.id)
        XCTAssertEqual(saved.state, .started)
        XCTAssertEqual(saved.bytes, 3)
        XCTAssertEqual(saved.size, file.size)
        XCTAssertEqual(saved.problem, file.problem)
        XCTAssertEqual(saved.modifiedAt, file.modifiedAt)
        XCTAssertEqual(saved.versionDate, file.versionDate)
        XCTAssertEqual(saved.versionSize, file.versionSize)
        XCTAssertNil(try next.member(path: unknown.path)?.size)
        XCTAssertNil(try next.member(path: unknown.path)?.versionDate)
        XCTAssertNil(try next.member(path: unknown.path)?.problem)
        file.state = .complete
        file.bytes = 13
        file.problem = nil
        try next.apply(replacing: [file])
        XCTAssertNil(try next.member(path: file.path)?.problem)
        XCTAssertEqual(try next.totals(), .init(files: 2, directories: 2, completedFiles: 1, completedDirectories: 1,
                                               failed: 2, completedBytes: 13, listedBytes: 12))
        XCTAssertEqual(next.commits, 1)
        XCTAssertEqual(next.changes, 1)
    }

    func testATemporaryUploadWithAReasonIsUnconfirmedAndNotAlsoFailed() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        var file = FolderMember(path: "sent", kind: .file, size: 2, state: .writing, problem: "Refused", versionSize: 2)
        try ledger.apply(inserting: [file])
        XCTAssertEqual(try ledger.totals().failed, 0)
        XCTAssertEqual(try ledger.totals().publishing, 1)
        file.state = .failed
        try ledger.apply(replacing: [file])
        XCTAssertEqual(try ledger.totals().failed, 1)
        XCTAssertEqual(try ledger.totals().publishing, 0)
    }

    /// Every row of a group, checking the limits that each query and page keeps.
    private func results(_ group: FolderTransferResult.Group, in ledger: FolderLedger,
                         live: FolderLiveFiles? = nil) throws -> [FolderTransferResult] {
        var rows: [FolderTransferResult] = [], cursor: Int64? = 0
        while let after = cursor {
            let page = try ledger.results(in: group, after: after, stagedSkips: 0, live: live)
            XCTAssertLessThanOrEqual(page.rows.count, 100)
            if let next = page.next {
                guard next > after else { XCTFail("The cursor did not move"); break }
                XCTAssertLessThanOrEqual(next - after, 2000)
            }
            rows += page.rows
            cursor = page.next
        }
        return rows
    }

    func testEachFileAndUnfinishedFolderIsInOneGroupWhoseCountMatchesItsRows() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        func file(_ path: String, _ state: FolderMember.State, _ problem: String? = nil) -> FolderMember {
            let done = state == .complete || state == .confirmed
            return FolderMember(path: path, kind: .file, size: 2, state: state, bytes: done ? 2 : 0, problem: problem, versionSize: 2)
        }
        let members = [FolderMember(path: "", kind: .directory, state: .complete, bytes: 3),
                       file("done", .complete), file("refused", .failed, "No"), file("waiting", .pending),
                       file("begun", .started), file("part", .writing, "Refused"), file("lost", .publishing), file("matched", .confirmed),
                       FolderMember(path: "blocked", kind: .directory, state: .failed, problem: "Denied"),
                       FolderMember(path: "blocked/sub", kind: .directory), FolderMember(path: "ready", kind: .directory, state: .complete)]
        try ledger.apply(inserting: members)
        func check(_ expected: [FolderTransferResult.Group: [String]], live: FolderLiveFiles?) throws {
            for group in FolderTransferResult.Group.allCases where group != .skipped {
                let rows = try results(group, in: ledger, live: live)
                XCTAssertEqual(rows.map(\.path), expected[group] ?? [], "\(group)")
                let page = try ledger.results(in: group, after: 0, stagedSkips: 4, live: live)
                XCTAssertEqual(page.counts[group], rows.count, "\(group)")
                XCTAssertEqual(page.counts.skipped, 7)
                XCTAssertEqual(page.isLive, live != nil)
            }
        }
        try check([.failed: ["refused", "blocked"], .unconfirmed: ["part", "lost"],
                   .notFinished: ["waiting", "begun", "blocked/sub"], .completed: ["done", "matched"]], live: nil)
        let live = FolderLiveFiles(inFlight: [members[5].id], retrying: [members[2].id])
        try check([.failed: ["blocked"], .notFinished: ["refused", "waiting", "begun", "part", "lost", "blocked/sub"],
                   .completed: ["done", "matched"]], live: live)
        XCTAssertEqual(try results(.notFinished, in: ledger, live: live).filter(\.inFlight).map(\.path), ["part"])
        let unconfirmed = try results(.unconfirmed, in: ledger)
        XCTAssertEqual(unconfirmed.map(\.reason), ["Refused", nil])
        XCTAssertEqual(unconfirmed.map(\.id), [members[5].id, members[6].id])
        XCTAssertEqual(ledger.commits, 1)
        // Only the counts, or a group without rows.
        XCTAssertTrue(try ledger.results(in: nil, after: 0, stagedSkips: 0).rows.isEmpty)
        XCTAssertNil(try ledger.results(in: .skipped, after: 0, stagedSkips: 0).next)
        try ledger.close()
        XCTAssertThrowsError(try ledger.results(in: nil, after: 0, stagedSkips: 0))
    }

    func testRareFailuresInALargeFolderAreFoundInOrderByShortQueries() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        // More than a page in a row at the middle, and one past each end of a query's range.
        let failures = [1, 2000, 2001] + Array(25_000..<25_150) + [49_999, 50_000]
        let failed = Set(failures)
        for start in stride(from: 1, through: 50_000, by: 10_000) {
            try ledger.apply(inserting: (start..<start + 10_000).map {
                FolderMember(path: "file-\($0)", kind: .file, size: 1, state: failed.contains($0) ? .failed : .complete,
                             bytes: failed.contains($0) ? 0 : 1)
            })
        }
        XCTAssertEqual(try results(.failed, in: ledger).map(\.path), failures.map { "file-\($0)" })
        XCTAssertEqual(try results(.completed, in: ledger).count, 50_000 - failures.count)
        XCTAssertTrue(try results(.unconfirmed, in: ledger).isEmpty)
    }

    func testResultsKeepExactNamesAndListFilesBelowARefusedFolderInBothSchemas() throws {
        for version in [1, 2] {
            if version == 1 { try FolderLedgerFixture.createVersionOne(in: directory) }
            let ledger = try FolderLedger(directory: directory, create: version == 2)
            let names = ["Caf\u{E9}", "Cafe\u{301}", "blocked/inside"]
            try ledger.apply(inserting: [.init(path: "", kind: .directory, state: .complete)] +
                names.prefix(2).map { .init(path: $0, kind: .file, size: 1, state: .failed) } +
                [.init(path: "blocked", kind: .directory, state: .failed), .init(path: names[2], kind: .file, size: 1)])
            let failed = try results(.failed, in: ledger)
            XCTAssertEqual(failed.map { Data($0.path.utf8) }, [names[0], names[1], "blocked"].map { Data($0.utf8) })
            XCTAssertEqual(failed.map(\.isFolder), [false, false, true])
            XCTAssertEqual(try results(.notFinished, in: ledger).map(\.path), [names[2]])
            try ledger.close()
            try files.removeItem(at: directory)
        }
    }

    func testPagingUsesStableInsertionOrderWithIndependentKindAndCompletionFilters() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let entries = (0..<513).map { index in
            FolderMember(path: "item-\(513 - index)", kind: index.isMultiple(of: 3) ? .directory : .file,
                         state: index.isMultiple(of: 5) ? .complete : .pending)
        }
        try ledger.apply(inserting: Array(entries.prefix(256)))
        try ledger.apply(inserting: Array(entries.dropFirst(256)))
        var finished = entries[1]
        finished.state = .complete
        try ledger.apply(replacing: [finished])
        XCTAssertTrue(try ledger.page(kind: .file, after: 0, limit: 0).isEmpty)
        XCTAssertThrowsError(try ledger.page(kind: .file, after: 0, limit: -1))
        for kind in [FolderMember.Kind.file, .directory] {
            for omitCompleted in [true, false] {
                var cursor: Int64 = 0
                var ids = [UUID]()
                while true {
                    let page = try ledger.page(kind: kind, after: cursor, limit: 17, omitCompleted: omitCompleted)
                    guard let last = page.last else { break }
                    XCTAssertLessThanOrEqual(page.count, 17)
                    for row in page {
                        XCTAssertGreaterThan(row.sequence, cursor)
                        XCTAssertEqual(entries[Int(row.sequence) - 1].id, row.member.id)
                        ids.append(row.member.id)
                        cursor = row.sequence
                    }
                    guard cursor == last.sequence, ids.count <= entries.count else { return XCTFail("The cursor repeated a row.") }
                }
                let expected = entries.filter {
                    $0.kind == kind && (!omitCompleted || ($0.state != .complete && $0.id != finished.id))
                }
                XCTAssertEqual(ids, expected.map(\.id))
            }
        }
    }

    func testPathLookupAndReplacementKeepExactUTF8AcrossReopen() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let entries = ["caf\u{e9}", "cafe\u{301}", "A", "a", "d/\u{301}x"].map { FolderMember(path: $0, kind: .file) }
        try ledger.apply(inserting: entries)
        let alias = FolderMember(id: entries[0].id, path: entries[1].path, kind: .file, state: .complete)
        XCTAssertThrowsError(try ledger.apply(replacing: [alias]))
        try ledger.close()
        let next = try FolderLedger(directory: directory, create: false)
        for entry in entries {
            let read = try XCTUnwrap(next.member(path: entry.path))
            XCTAssertEqual(read.id, entry.id)
            XCTAssertEqual(Array(read.path.utf8), Array(entry.path.utf8))
            XCTAssertEqual(read.state, .pending)
        }
        XCTAssertNil(try next.member(path: "missing"))
    }

    func testInvalidPathsAndDatesAreRejectedAtTheBoundary() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let component = String(repeating: "a", count: 255)
        let longest = String(repeating: component + "/", count: 15) + String(component.dropLast()) + "/z"
        XCTAssertEqual(longest.utf8.count, 4096)
        let deepest = Array(repeating: "d", count: 64).joined(separator: "/")
        try ledger.apply(inserting: [.init(path: "", kind: .directory), .init(path: longest, kind: .file),
                                     .init(path: deepest, kind: .directory), .init(path: deepest + "/f", kind: .file)])
        for bad in ["", ".", "..", "/leading", "trailing/", "a//b", "a/../b", "a/./b", "a\u{600}/../b",
                    "a\\b", "a\0b", "a\nb", "a\u{7f}b", "a\u{85}b", "a\u{202e}b",
                    String(repeating: "é", count: 128), deepest + "/d/f", longest + "z"] {
            XCTAssertThrowsError(try ledger.apply(inserting: [.init(path: bad, kind: .file)]), bad.debugDescription)
            if !bad.isEmpty { XCTAssertThrowsError(try ledger.member(path: bad)) }
        }
        XCTAssertThrowsError(try ledger.apply(inserting: [.init(path: deepest + "/d", kind: .directory)]))
        XCTAssertThrowsError(try ledger.apply(inserting: [.init(path: "bad", kind: .file, modifiedAt: Date(timeIntervalSince1970: .nan))]))
        XCTAssertEqual(ledger.changes, 4)
        XCTAssertEqual(ledger.commits, 1)
    }

    func testConflictsRollBackTheWholeDirectorySealIncludingEarlierUpdates() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        var root = FolderMember(path: "", kind: .directory)
        let existing = FolderMember(path: "existing", kind: .file, size: 10)
        try ledger.apply(inserting: [root, existing])
        let before = try ledger.totals()
        root.state = .complete
        let child = FolderMember(path: "new", kind: .file, size: 12)
        for duplicate in [FolderMember(path: child.path, kind: .directory),
                          FolderMember(id: child.id, path: "alias", kind: .file), existing] {
            XCTAssertThrowsError(try ledger.apply(inserting: [child, duplicate], replacing: [root]))
        }
        for replacement in [FolderMember(path: existing.path, kind: .file),
                            FolderMember(id: existing.id, path: "changed", kind: .file),
                            FolderMember(id: existing.id, path: existing.path, kind: .directory), root] {
            XCTAssertThrowsError(try ledger.apply(replacing: [root, replacement]))
        }
        XCTAssertThrowsError(try ledger.apply(inserting: [child], replacing: [child]))
        XCTAssertEqual(try ledger.totals(), before)
        XCTAssertEqual(try ledger.member(path: "")?.state, .pending)
        XCTAssertNil(try ledger.member(path: child.path))
        XCTAssertEqual(ledger.commits, 1)
        XCTAssertEqual(ledger.changes, 2)
        try ledger.apply(inserting: [child], replacing: [root])
        XCTAssertEqual(try ledger.page(kind: .file, after: 2, limit: 1).first?.sequence, 3)
    }

    func testBusyCommitRollsBackWithoutCreditingAnUncommittedBatch() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let file = FolderMember(path: "item", kind: .file, size: 8)
        // Hold a read lock through the write. A DELETE-mode writer can begin, then its COMMIT fails.
        try withDatabase("BEGIN; SELECT * FROM members") {
            XCTAssertThrowsError(try ledger.apply(inserting: [file])) { error in
                guard case FolderLedger.Failure.database(let code) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(code, SQLITE_BUSY)
            }
        }
        XCTAssertEqual(ledger.commits, 0)
        XCTAssertEqual(ledger.changes, 0)
        XCTAssertEqual(try ledger.totals().files, 0)
        XCTAssertNil(try ledger.member(path: file.path))
        try FolderLedger(directory: directory, create: false).close()
        try ledger.apply(inserting: [file])
        XCTAssertEqual(try ledger.totals().listedBytes, 8)
        try ledger.close()
        let reopened = try FolderLedger(directory: directory, create: false)
        XCTAssertEqual(try reopened.member(path: file.path)?.id, file.id)
    }

    func testLimitsAndUnsignedTotalsCannotWrapOrPartiallyCommit() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let root = FolderMember(path: "", kind: .directory)
        try ledger.apply(inserting: [root])
        let file = FolderMember(path: "one", kind: .file, size: .max, state: .complete, bytes: .max, versionSize: .max)
        XCTAssertThrowsError(try ledger.apply(inserting: Array(repeating: file, count: 100_001))) { error in
            guard case FolderLedger.Failure.limit = error else { return XCTFail("\(error)") }
        }
        try ledger.apply(inserting: [file])
        XCTAssertThrowsError(try ledger.apply(inserting: [.init(path: "two", kind: .file, size: 1)]))
        XCTAssertThrowsError(try ledger.apply(inserting: [.init(path: "two", kind: .file, state: .complete, bytes: 1)]))
        try ledger.close()
        let next = try FolderLedger(directory: directory, create: false)
        XCTAssertEqual(try next.totals().files, 1)
        XCTAssertEqual(try next.totals().listedBytes, .max)
        XCTAssertEqual(try next.totals().completedBytes, .max)
        XCTAssertEqual(try next.member(path: file.path)?.versionSize, UInt64.max)
        XCTAssertNil(try next.member(path: "two"))
    }

    func testReopenRejectsDamagedRowsAndIncompatibleSchemaEvenWhenComplete() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        try ledger.apply(inserting: [.init(path: "item", kind: .file, state: .complete)])
        try ledger.close()
        for damage in ["path='../escape'", "path=CAST(x'ff' AS TEXT)", "state='unknown'", "bytes='-1'", "kind='link'"] {
            try withDatabase("UPDATE members SET \(damage)")
            XCTAssertThrowsError(try FolderLedger(directory: directory, create: false), damage)
            try withDatabase("UPDATE members SET path='item', state='complete', bytes='0', kind='file'")
        }
        try FolderLedger(directory: directory, create: false).close()
        try withDatabase("PRAGMA user_version=99")
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: false))
        try withDatabase("PRAGMA user_version=2; DROP INDEX remaining")
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: false))
    }

    func testRebuiltIdentityChecksRejectDuplicatePathsAndIDsBeforeReturningTheLedger() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let first = FolderMember(path: "one", kind: .file, state: .complete)
        let second = FolderMember(path: "two", kind: .file, state: .complete)
        try ledger.apply(inserting: [first, second])
        try ledger.close()
        // The durable rows can be damaged independently of the connection-local search keys.
        try withDatabase("UPDATE members SET path='one' WHERE sequence=2")
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: false))
        try withDatabase("UPDATE members SET path='two', id='\(first.id.uuidString)' WHERE sequence=2")
        XCTAssertThrowsError(try FolderLedger(directory: directory, create: false))
        try withDatabase("UPDATE members SET id='\(second.id.uuidString)' WHERE sequence=2")
        let repaired = try FolderLedger(directory: directory, create: false)
        XCTAssertEqual(try repaired.member(path: second.path)?.id, second.id)
        XCTAssertThrowsError(try repaired.apply(inserting: [.init(id: second.id, path: "new", kind: .file)]))
        XCTAssertThrowsError(try repaired.apply(inserting: [.init(path: "one", kind: .directory)]))
        XCTAssertEqual(repaired.changes, 0)
    }

    func testEmptyLedgerNeedsAnIntactMembershipRecordAndSchema() throws {
        try FolderLedger(directory: directory, create: true).close()
        try FolderLedger(directory: directory, create: false).close()
        for damage in ["UPDATE membership SET members=1",
                       "UPDATE membership SET members=0, digest=zeroblob(32)",
                       "DELETE FROM membership", "DROP TABLE membership"] {
            try withDatabase(damage)
            XCTAssertThrowsError(try FolderLedger(directory: directory, create: false), damage) { error in
                guard case FolderLedger.Failure.invalidLedger = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testDiscoveryBindsNewIdentitiesAcrossReopenAndReplayWithoutAnUploadCapture() throws {
        let root = FolderMember(path: "", kind: .directory, state: .started, versionSize: 1)
        let first = FolderMember(path: "one", kind: .file, size: 7)
        let second = FolderMember(path: "two", kind: .directory)
        let ledger = try FolderLedger(directory: directory, create: true)
        try ledger.apply(inserting: [root])
        try ledger.discover([first], in: root, pass: UUID())
        try ledger.close()
        let retry = try FolderLedger(directory: directory, create: false)
        let replay = FolderMember(path: first.path, kind: first.kind, size: first.size)
        XCTAssertEqual(try retry.discover([second, replay], in: root, pass: UUID(), finishing: true), 1)
        try retry.close()
        let saved = try FolderLedger(directory: directory, create: false)
        try saved.validateForRestore(direction: .download)
        XCTAssertEqual(try saved.member(path: "one")?.id, first.id)
        XCTAssertEqual(try saved.member(path: "two")?.id, second.id)
        try saved.close()
        // These changes each preserve contiguous sequence numbers, uniqueness and valid seals.
        for damage in ["UPDATE members SET path='new' WHERE sequence=3",
                       "UPDATE members SET path='two', id='\(UUID().uuidString)' WHERE sequence=3",
                       "DELETE FROM members WHERE sequence=3"] {
            try withDatabase(damage)
            XCTAssertThrowsError(try FolderLedger(directory: directory, create: false), damage) { error in
                guard case FolderLedger.Failure.invalidLedger = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testAnUnexpectedWriterCannotMakeTheOwnersSearchKeysAuthoritative() throws {
        let first = try FolderLedger(directory: directory, create: true)
        let root = FolderMember(path: "", kind: .directory, state: .started)
        try first.apply(inserting: [root])
        let other = try FolderLedger(directory: directory, create: false)
        let child = FolderMember(path: "from-other", kind: .file)
        try other.discover([child], in: root, pass: UUID())
        try other.close()
        // A stale owner must refuse even an unrelated append or an attempted empty seal.
        XCTAssertThrowsError(try first.apply(inserting: [.init(path: "new", kind: .file)]))
        XCTAssertThrowsError(try first.discover([], in: root, pass: UUID(), finishing: true))
        XCTAssertEqual(first.commits, 1)
        try first.close()
        let reloaded = try FolderLedger(directory: directory, create: false)
        XCTAssertEqual(try reloaded.member(path: child.path)?.id, child.id)
        XCTAssertNil(try reloaded.member(path: "new"))
        XCTAssertEqual(try reloaded.member(path: "")?.state, .started)
    }

    func testIdentityIndexBudgetFitsTheFullMemberLimitOnRecovery() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        // Generate a real proof in bounded pages, including the implicit sequence assigned by
        // each preceding transaction. Never construct a 100,001-element Swift array.
        try ledger.apply(inserting: [.init(path: "", kind: .directory)])
        for start in stride(from: 2, through: 100_001, by: 1024) {
            let page = (start..<min(start + 1024, 100_002)).map { number in
                FolderMember(path: "file-\(number)", kind: .file)
            }
            try ledger.apply(inserting: page)
        }
        try ledger.close()
        let reopened = try FolderLedger(directory: directory, create: false)
        XCTAssertEqual(try reopened.totals().files, 100_000)
        XCTAssertEqual(try reopened.totals().directories, 1)
        var last = try XCTUnwrap(reopened.member(path: "file-100001"))
        last.state = .complete
        try reopened.apply(replacing: [last])
        XCTAssertEqual(try reopened.member(path: last.path)?.state, .complete)
        XCTAssertThrowsError(try reopened.apply(inserting: [.init(path: "extra", kind: .file)]))
    }

    func testVersionOneJobCanResumeWithItsOriginalDurableIndexes() throws {
        try FolderLedgerFixture.createVersionOne(in: directory)
        try withDatabase("INSERT INTO members(id,path,kind,state,bytes) VALUES ('\(UUID().uuidString)','','directory','started','0')")
        let ledger = try FolderLedger(directory: directory, create: false)
        let root = try XCTUnwrap(ledger.member(path: ""))
        try ledger.discover([.init(path: "first", kind: .file)], in: root, pass: UUID(), finishing: true)
        try ledger.close()
        let restored = try FolderLedger(directory: directory, create: false)
        XCTAssertEqual(try restored.member(path: "")?.state, .complete)
        XCTAssertEqual(try restored.totals().files, 1)
        XCTAssertThrowsError(try restored.apply(inserting: [.init(path: "first", kind: .file)]))
    }

    func testDiscoveryReplayUsesFirstListingWhileKeepingTransferredDataAndNestedSeals() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        var root = FolderMember(path: "", kind: .directory, state: .started)
        try ledger.apply(inserting: [root])
        let time = Date(timeIntervalSinceReferenceDate: 123.25)
        var partial = FolderMember(path: "partial", kind: .file, size: 10, modifiedAt: time)
        var done = FolderMember(path: "done", kind: .file)
        var nested = FolderMember(path: "nested", kind: .directory, size: 4096, modifiedAt: time)
        let firstPass = UUID()
        root.bytes = 7
        XCTAssertEqual(try ledger.discover([partial, done], in: root, pass: firstPass), 2)
        XCTAssertEqual(try ledger.page(kind: .file, after: 0, limit: 2).map(\.member.id), [partial.id, done.id])
        XCTAssertEqual(try ledger.discover([nested], in: root, pass: firstPass), 1)
        XCTAssertEqual(try ledger.member(path: "")?.bytes, 0)
        XCTAssertEqual(try ledger.totals().skipped, 0)
        partial.state = .failed
        partial.bytes = 5
        partial.size = 11
        partial.modifiedAt = time.addingTimeInterval(1)
        partial.versionSize = 11
        partial.versionDate = partial.modifiedAt
        partial.problem = "interrupted"
        done.state = .complete
        done.bytes = 6
        nested.state = .started
        try ledger.apply(replacing: [partial, done, nested])
        nested.bytes = 2
        try ledger.discover([.init(path: "nested/child", kind: .file)], in: nested, pass: UUID(), finishing: true)
        try ledger.close()

        let retry = try FolderLedger(directory: directory, create: false)
        let secondPass = UUID()
        let changed = FolderMember(path: partial.path, kind: .file, size: partial.size, modifiedAt: partial.modifiedAt)
        XCTAssertThrowsError(try retry.discover([changed], in: root, pass: secondPass))
        let retimed = FolderMember(path: partial.path, kind: .file, size: 10, modifiedAt: time.addingTimeInterval(0.125))
        XCTAssertThrowsError(try retry.discover([retimed], in: root, pass: secondPass))
        let alias = FolderMember(id: done.id, path: partial.path, kind: .file, size: 10, modifiedAt: time)
        XCTAssertThrowsError(try retry.discover([alias], in: root, pass: secondPass))
        let original = FolderMember(path: partial.path, kind: .file, size: 10, modifiedAt: time)
        XCTAssertEqual(try retry.discover([original, .init(path: done.path, kind: .file)], in: root, pass: secondPass), 0)
        let new = FolderMember(path: "new", kind: .file, size: 3)
        let directoryAgain = FolderMember(path: "nested", kind: .directory, size: 8192)
        XCTAssertEqual(try retry.discover([directoryAgain, new], in: root, pass: secondPass, finishing: true), 1)
        XCTAssertEqual(try retry.totals().skipped, 9)
        try retry.close()

        let saved = try FolderLedger(directory: directory, create: false)
        let checkpoint = try XCTUnwrap(saved.member(path: partial.path))
        XCTAssertEqual(checkpoint.id, partial.id)
        XCTAssertEqual(checkpoint.state, .failed)
        XCTAssertEqual(checkpoint.bytes, 5)
        XCTAssertEqual(checkpoint.problem, partial.problem)
        XCTAssertEqual(checkpoint.versionSize, partial.versionSize)
        XCTAssertEqual(checkpoint.versionDate, partial.versionDate)
        XCTAssertEqual(checkpoint.size, partial.size)
        XCTAssertEqual(checkpoint.modifiedAt, partial.modifiedAt)
        XCTAssertEqual(try saved.member(path: done.path)?.id, done.id)
        XCTAssertEqual(try saved.member(path: done.path)?.state, .complete)
        XCTAssertEqual(try saved.member(path: nested.path)?.id, nested.id)
        XCTAssertEqual(try saved.member(path: nested.path)?.size, 4096)
        XCTAssertEqual(try saved.member(path: nested.path)?.bytes, 2)
        XCTAssertEqual(try saved.member(path: "")?.bytes, 7)
        XCTAssertEqual(try saved.totals(), .init(files: 4, directories: 2, completedFiles: 1, completedDirectories: 2,
                                                 failed: 1, completedBytes: 6, listedBytes: 14, skipped: 9))
    }

    func testResumablePartialsAreTheUnfinishedFilesWithASavedVersionAtAnyDepth() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let root = FolderMember(path: "", kind: .directory, state: .started)
        try ledger.apply(inserting: [root])
        var nested = FolderMember(path: "nested", kind: .directory)
        let states: [(String, FolderMember.State, UInt64?)] = [
            ("started", .started, 4), ("failed", .failed, 4), ("complete", .complete, 4), ("unread", .failed, nil),
        ]
        func files(in folder: String) -> [FolderMember] {
            states.map { FolderMember(path: folder + $0.0, kind: .file, size: 4) }
        }
        let top = files(in: ""), deep = files(in: "nested/")
        try ledger.discover(top + [nested], in: root, pass: UUID())
        nested.state = .started
        try ledger.apply(replacing: [nested])
        try ledger.discover(deep, in: nested, pass: UUID())
        try ledger.apply(replacing: (top + deep).enumerated().map { index, member in
            var member = member
            (_, member.state, member.versionSize) = states[index % states.count]
            return member
        })
        XCTAssertEqual(try ledger.resumablePartials(under: root).map(\.path), ["started", "failed", "nested/started", "nested/failed"])
        XCTAssertEqual(try ledger.resumablePartials(under: nested).map(\.path), ["nested/started", "nested/failed"])
    }

    func testMissingChildRollsBackFinalPageAndItsReplayMarks() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let root = FolderMember(path: "", kind: .directory, state: .started)
        try ledger.apply(inserting: [root])
        let original = [FolderMember(path: "a", kind: .file), FolderMember(path: "b", kind: .directory)]
        try ledger.discover(original, in: root, pass: UUID())
        try ledger.close()
        let retry = try FolderLedger(directory: directory, create: false)
        let low = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
        let high = try XCTUnwrap(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"))
        XCTAssertThrowsError(try retry.discover([], in: root, pass: low, finishing: true))
        XCTAssertThrowsError(try retry.discover([], in: root, pass: high, finishing: true))
        let pass = UUID(), new = FolderMember(path: "c", kind: .file)
        let a = FolderMember(path: "a", kind: .file), b = FolderMember(path: "b", kind: .directory)
        XCTAssertThrowsError(try retry.discover([a, new], in: root, pass: pass, finishing: true))
        XCTAssertThrowsError(try retry.discover([b], in: root, pass: pass, finishing: true))
        XCTAssertNil(try retry.member(path: new.path))
        XCTAssertEqual(try retry.member(path: "")?.state, .started)
        XCTAssertEqual(retry.changes, 0)
        XCTAssertEqual(retry.commits, 0)
        XCTAssertEqual(try retry.discover([b, a, new], in: root, pass: pass, finishing: true), 1)
        XCTAssertEqual(retry.changes, 4)
        XCTAssertEqual(retry.commits, 1)
        XCTAssertEqual(try retry.member(path: a.path)?.id, original[0].id)
    }

    func testDuplicateWithinOrAcrossPagesAndChangedFileMetadataFailClosed() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let root = FolderMember(path: "", kind: .directory, state: .started)
        try ledger.apply(inserting: [root])
        let file = FolderMember(path: "x", kind: .file, size: 4)
        let same = FolderMember(path: file.path, kind: .file, size: 4)
        let pass = UUID()
        XCTAssertThrowsError(try ledger.discover([file, same], in: root, pass: pass))
        XCTAssertThrowsError(try ledger.discover([file, .init(id: file.id, path: "y", kind: .file)], in: root, pass: pass))
        XCTAssertEqual(try ledger.totals().files, 0)
        try ledger.discover([file], in: root, pass: pass)
        try ledger.close()
        let reopened = try FolderLedger(directory: directory, create: false)
        XCTAssertThrowsError(try reopened.discover([same], in: root, pass: pass))
        for bad in [FolderMember(path: file.path, kind: .file), .init(path: file.path, kind: .file, size: 5),
                    .init(path: file.path, kind: .file, size: 4, modifiedAt: Date()),
                    .init(path: file.path, kind: .directory)] {
            XCTAssertThrowsError(try reopened.discover([bad], in: root, pass: UUID()))
        }
        let retry = UUID()
        try reopened.discover([same], in: root, pass: retry)
        XCTAssertThrowsError(try reopened.discover([file], in: root, pass: retry, finishing: true))
        XCTAssertEqual(try reopened.discover([], in: root, pass: retry, finishing: true), 0)
        XCTAssertEqual(try reopened.member(path: file.path)?.id, file.id)
    }

    func testDiscoveryRejectsInvalidParentsAliasesAndNonListingEntries() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let parent = FolderMember(path: "caf\u{e9}", kind: .directory, state: .started)
        let alias = "cafe\u{301}"
        let file = FolderMember(path: "file", kind: .file, state: .started)
        let pending = FolderMember(path: "pending", kind: .directory)
        let other = FolderMember(path: parent.path + "/ordinary", kind: .file)
        try ledger.apply(inserting: [parent, file, pending, other])
        let pass = UUID()
        for badParent in [file, pending, FolderMember(path: "missing", kind: .directory, state: .started),
                          .init(path: parent.path, kind: .directory, state: .started),
                          .init(id: parent.id, path: alias, kind: .directory, state: .started),
                          .init(id: pending.id, path: pending.path, kind: .directory, state: .started)] {
            XCTAssertThrowsError(try ledger.discover([], in: badParent, pass: pass, finishing: true))
        }
        for bad in ["", parent.path, "child", "other/x", alias + "/child", parent.path + "/../x",
                    parent.path + "/a/x", parent.path + "/.", parent.path + "/", parent.path + "/a\\b", other.path] {
            XCTAssertThrowsError(try ledger.discover([.init(path: bad, kind: .file)], in: parent, pass: pass))
        }
        let child = parent.path + "/child"
        for bad in [FolderMember(path: child, kind: .file, state: .complete), .init(path: child, kind: .file, bytes: 1),
                    .init(path: child, kind: .file, versionSize: 2), .init(path: child, kind: .file, problem: "foreign")] {
            XCTAssertThrowsError(try ledger.discover([bad], in: parent, pass: pass))
        }
        let names = ["\u{301}x", "e\u{301}", "\u{e9}"].map { FolderMember(path: parent.path + "/" + $0, kind: .file) }
        XCTAssertEqual(try ledger.discover(names, in: parent, pass: pass, finishing: true), 3)
        for name in names { XCTAssertEqual(try ledger.member(path: name.path)?.id, name.id) }
    }

    func testLatePagesAndOrdinaryUpdatesCannotBypassOrUndoDiscoverySeal() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let root = FolderMember(path: "", kind: .directory, state: .started)
        try ledger.apply(inserting: [root])
        let pass = UUID()
        try ledger.discover([.init(path: "child", kind: .file)], in: root, pass: pass)
        var changed = root
        changed.state = .complete
        XCTAssertThrowsError(try ledger.apply(replacing: [changed]))
        changed.state = .failed
        try ledger.apply(replacing: [changed])
        XCTAssertThrowsError(try ledger.discover([], in: root, pass: pass, finishing: true))
        try ledger.apply(replacing: [root])
        try ledger.discover([.init(path: "child", kind: .file)], in: root, pass: UUID(), finishing: true)
        XCTAssertThrowsError(try ledger.discover([.init(path: "late", kind: .file)], in: root, pass: pass))
        XCTAssertThrowsError(try ledger.discover([], in: root, pass: UUID(), finishing: true))
        XCTAssertThrowsError(try ledger.apply(replacing: [root]))
        XCTAssertEqual(try ledger.member(path: "")?.state, .complete)
        XCTAssertNil(try ledger.member(path: "late"))
    }

    func testEmptyDiscoveryAndSkippedCountsRespectTheWholeJobLimit() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        var root = FolderMember(path: "", kind: .directory, state: .started)
        try ledger.apply(inserting: [root])
        let pass = UUID()
        root.bytes = .max
        XCTAssertEqual(try ledger.discover([], in: root, pass: pass), 0)
        XCTAssertEqual(ledger.commits, 1)
        XCTAssertThrowsError(try ledger.discover([], in: root, pass: pass, finishing: true))
        root.bytes = 100_000
        XCTAssertThrowsError(try ledger.discover([.init(path: "extra", kind: .file)], in: root, pass: pass, finishing: true))
        XCTAssertNil(try ledger.member(path: "extra"))
        XCTAssertEqual(try ledger.discover([], in: root, pass: pass, finishing: true), 0)
        XCTAssertEqual(try ledger.totals().skipped, 100_000)
        XCTAssertThrowsError(try ledger.apply(inserting: [.init(path: "extra", kind: .file)]))
    }

    func testBlockedCommitCannotPublishChildrenOrSealTheirParent() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let parent = FolderMember(path: "", kind: .directory, state: .started)
        let file = FolderMember(path: "file", kind: .file)
        let pass = UUID()
        try ledger.apply(inserting: [parent])
        try withDatabase("BEGIN; SELECT * FROM members") {
            XCTAssertThrowsError(try ledger.discover([file], in: parent, pass: pass, finishing: true))
        }
        XCTAssertEqual(try ledger.member(path: parent.path)?.state, .started)
        XCTAssertNil(try ledger.member(path: file.path))
        XCTAssertEqual(ledger.commits, 1)
        XCTAssertEqual(ledger.changes, 1)
        try FolderLedger(directory: directory, create: false).close()
        XCTAssertEqual(try ledger.discover([file], in: parent, pass: pass, finishing: true), 1)
        try ledger.close()
        let reopened = try FolderLedger(directory: directory, create: false)
        XCTAssertEqual(try reopened.member(path: file.path)?.id, file.id)
        XCTAssertEqual(try reopened.member(path: parent.path)?.state, .complete)
    }

    func testFullJobCanReplayExistingMembersButCannotAdmitAnotherPath() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let root = FolderMember(path: "", kind: .directory, state: .started)
        let folder = FolderMember(path: "folder", kind: .directory, state: .started)
        try ledger.apply(inserting: [root, folder])
        var finished = folder
        finished.bytes = 99_998
        try ledger.discover([], in: finished, pass: UUID(), finishing: true)
        let file = FolderMember(path: "file", kind: .file)
        try ledger.discover([file], in: root, pass: UUID())
        let retry = UUID()
        let again = FolderMember(path: file.path, kind: .file)
        XCTAssertThrowsError(try ledger.discover([again, .init(path: "extra", kind: .file)], in: root, pass: retry))
        XCTAssertEqual(try ledger.discover([again], in: root, pass: retry, finishing: true), 0)
        XCTAssertEqual(try ledger.member(path: file.path)?.id, file.id)
        XCTAssertNil(try ledger.member(path: "extra"))
        XCTAssertEqual(try ledger.totals().skipped, 99_998)
    }

    func testReopenChecksDiscoveryParentAndSealEvenForCompletedMembers() throws {
        let ledger = try FolderLedger(directory: directory, create: true)
        let root = FolderMember(path: "", kind: .directory, state: .started)
        let sibling = FolderMember(path: "sibling", kind: .directory, state: .started)
        let pass = UUID()
        try ledger.apply(inserting: [root, sibling])
        try ledger.discover([.init(path: "file", kind: .file)], in: root, pass: pass, finishing: true)
        try ledger.close()
        for damage in ["discoveredIn=2", "seenPass='\(UUID().uuidString)'", "firstSize='-1'"] {
            try withDatabase("UPDATE members SET \(damage) WHERE path='file'")
            XCTAssertThrowsError(try FolderLedger(directory: directory, create: false))
            try withDatabase("UPDATE members SET discoveredIn=1, seenPass='\(pass.uuidString)', firstSize=NULL WHERE path='file'")
        }
        try FolderLedger(directory: directory, create: false).close()
    }

    func testDownloadRestoreRequiresKnownListingMetadataButAllowsProbeResultsInBothSchemas() throws {
        for version in [1, 2] {
            if version == 1 { try FolderLedgerFixture.createVersionOne(in: directory) }
            let ledger = try FolderLedger(directory: directory, create: version == 2)
            let root = FolderMember(path: "", kind: .directory, state: .started, versionSize: 1)
            let time = Date(timeIntervalSinceReferenceDate: 123.25)
            var file = FolderMember(path: "file", kind: .file, size: 3, modifiedAt: time)
            var probed = FolderMember(path: "probed", kind: .file)
            let listing: [FolderMember] = [file, probed, .init(path: "sized", kind: .file, size: 3),
                                           .init(path: "dated", kind: .file, modifiedAt: time)]
            try ledger.apply(inserting: [root])
            try ledger.discover(listing, in: root, pass: UUID())
            // The root is still being listed, but this file will be skipped on retry.
            file.state = .complete
            file.bytes = 3
            file.versionSize = file.size
            file.versionDate = file.modifiedAt
            probed.state = .started
            probed.size = 4
            probed.modifiedAt = time
            probed.versionSize = probed.size
            probed.versionDate = probed.modifiedAt
            try ledger.apply(replacing: [file, probed])
            try ledger.close()

            // Use pending rows for NULLs so the completed-byte check cannot mask a missing size.
            for (path, damage, repair) in [
                ("file", "firstSize='2'", "firstSize=size"),
                ("file", "firstModified=123.5", "firstModified=modified"),
                ("sized", "size=NULL", "size=firstSize"),
                ("dated", "modified=NULL", "modified=firstModified")
            ] {
                try withDatabase("UPDATE members SET \(damage) WHERE path='\(path)'")
                let saved = try FolderLedger(directory: directory, create: false)
                XCTAssertThrowsError(try saved.validateForRestore(direction: .download), "v\(version) \(damage)") { error in
                    guard case FolderLedger.Failure.invalidLedger = error else { return XCTFail("\(error)") }
                }
                try saved.close()
                try withDatabase("UPDATE members SET \(repair) WHERE path='\(path)'")
            }

            let retry = try FolderLedger(directory: directory, create: false)
            try retry.validateForRestore(direction: .download)
            XCTAssertEqual(try retry.discover(listing, in: root, pass: UUID(), finishing: true), 0)
            XCTAssertEqual(try retry.member(path: probed.path)?.size, 4)
            XCTAssertEqual(try retry.member(path: probed.path)?.modifiedAt, time)
            try retry.close()
            try files.removeItem(at: directory)
        }
    }

    private func withDatabase(_ sql: String, body: () throws -> Void = {}) throws {
        try FolderLedgerFixture.execute(sql, on: database, body: body)
    }
}

enum FolderLedgerFixture {
    static func createVersionOne(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let database = directory.appendingPathComponent("members.sqlite")
        try Data().write(to: database, options: [.withoutOverwriting, .protected])
        // Original schema from the streaming ledger, independent of the current schema generator.
        try execute("""
            PRAGMA user_version=1;
            CREATE TABLE members (
                sequence INTEGER PRIMARY KEY CHECK(sequence BETWEEN 1 AND 100001),
                id TEXT NOT NULL UNIQUE, path TEXT COLLATE BINARY NOT NULL UNIQUE,
                kind TEXT NOT NULL, state TEXT NOT NULL,
                size TEXT, modified REAL, bytes TEXT NOT NULL, problem TEXT, versionSize TEXT, versionDate REAL,
                discoveredIn INTEGER REFERENCES members(sequence), seenPass TEXT, firstSize TEXT, firstModified REAL,
                sealedPass TEXT,
                CHECK ((discoveredIn IS NULL AND seenPass IS NULL AND firstSize IS NULL AND firstModified IS NULL)
                    OR (discoveredIn IS NOT NULL AND discoveredIn < sequence AND seenPass IS NOT NULL)),
                CHECK (sealedPass IS NULL OR (kind='directory' AND state='complete'))
            ) STRICT;
            CREATE INDEX byKind ON members(kind, sequence);
            CREATE INDEX remaining ON members(kind, sequence) WHERE state <> 'complete';
            CREATE INDEX byParentPass ON members(discoveredIn, seenPass) WHERE discoveredIn IS NOT NULL;
            """, on: database)
    }

    static func execute(_ sql: String, on database: URL, body: () throws -> Void = {}) throws {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(result, SQLITE_OK)
        let db = try XCTUnwrap(connection)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        try body()
    }
}
