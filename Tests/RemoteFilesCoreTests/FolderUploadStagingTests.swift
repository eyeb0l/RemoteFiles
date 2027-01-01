import Darwin
import XCTest
@testable import RemoteFilesCore

final class FolderUploadStagingTests: XCTestCase {
    private struct Fixture: Sendable {
        let root: URL
        let picked: URL
        let store: URL
        var payload: URL { store.appendingPathComponent("payload", isDirectory: true) }

        init(_ root: URL) throws {
            XCTAssertFalse(Thread.isMainThread)
            self.root = root
            picked = root.appendingPathComponent("picked", isDirectory: true)
            store = root.appendingPathComponent("store", isDirectory: true)
            try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: false)
            try FileManager.default.createTransferDirectory(at: store)
        }

        @discardableResult
        func capture(source: URL? = nil, destination: URL? = nil, limit: UInt64 = 1 << 20, reserve: UInt64 = 1 << 30,
                     totalLimit: UInt64 = UInt64(DownloadManager.maximumStoredBytes),
                     emit: ([FolderUploadStaging.Entry]) throws -> Void = { _ in }) throws -> Int {
            try FolderUploadStaging.capture(source: source ?? picked, destination: destination ?? payload,
                                            byteLimit: limit, reserve: reserve, totalLimit: totalLimit, emit: emit)
        }

        func names(in directory: URL? = nil) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: (directory ?? store).path).sorted()
        }
    }

    private func withFixture(_ body: @escaping @Sendable (Fixture) throws -> Void) async throws {
        let root = try temporaryFolder()
        try await Task.detached {
            try body(Fixture(root))
        }.value
    }

    func testCapturesPrivateIndependentFilesExactNamesHiddenAndEmptyDirectories() async throws {
        try await withFixture { tree in
            let manager = FileManager.default
            let folder = tree.picked.appendingPathComponent(".folder", isDirectory: true)
            let empty = folder.appendingPathComponent("empty", isDirectory: true)
            try manager.createDirectory(at: empty, withIntermediateDirectories: true)
            let name = "\u{301}Cafe\u{301} 👨‍👩‍👧.bin"
            let source = folder.appendingPathComponent(name)
            let data = Data((0..<(LocalFileTransferSource.chunkBytes * 2 + 17)).map { UInt8(truncatingIfNeeded: $0) })
            try data.write(to: source)
            try Data().write(to: tree.picked.appendingPathComponent(".empty"))
            let time = Date(timeIntervalSince1970: 1_650_123_456.5)
            for url in [source, folder, empty, tree.picked] {
                try manager.setAttributes([.posixPermissions: 0o755, .modificationDate: time], ofItemAtPath: url.path)
            }

            var entries = [FolderUploadStaging.Entry]()
            let skipped = try tree.capture(limit: UInt64(data.count)) { batch in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertFalse(manager.fileExists(atPath: tree.payload.path))
                entries.append(contentsOf: batch)
            }
            XCTAssertEqual(skipped, 0)
            let expected = [".folder", ".folder/empty", ".folder/" + name, ".empty"]
            XCTAssertEqual(entries.count, expected.count)
            XCTAssertEqual(Set(entries.map { Data($0.path.utf8) }), Set(expected.map { Data($0.utf8) }))
            let entry = try XCTUnwrap(entries.first { $0.path.utf8.elementsEqual((".folder/" + name).utf8) })
            XCTAssertEqual(entry.size, UInt64(data.count))
            XCTAssertEqual(entry.modifiedAt, time)
            XCTAssertFalse(entry.isDirectory)
            XCTAssertEqual(entries.first { $0.path == ".empty" }?.size, 0)
            XCTAssertEqual(entries.filter(\.isDirectory).count, 2)
            XCTAssertTrue(entries.filter(\.isDirectory).allSatisfy { $0.size == nil && $0.modifiedAt == time })
            XCTAssertEqual(try tree.names(), ["payload"])
            XCTAssertEqual(try tree.names(in: tree.payload.appendingPathComponent(".folder/empty")), [])
            XCTAssertEqual(try tree.payload.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            let stagedFile = tree.payload.appendingPathComponent(entry.path)
            for url in [tree.payload, tree.payload.appendingPathComponent(".folder"),
                        tree.payload.appendingPathComponent(".folder/empty"), stagedFile] {
                let attributes = try manager.attributesOfItem(atPath: url.path)
                XCTAssertEqual(attributes[.modificationDate] as? Date, time)
                XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, url == stagedFile ? 0o600 : 0o700)
                #if os(iOS)
                // Only iOS sets the Data Protection class. A simulator may omit the attribute.
                let protection = attributes[.protectionKey] as? FileProtectionType
                if protection != nil || ProcessInfo.processInfo.environment["SIMULATOR_UDID"] == nil {
                    XCTAssertEqual(protection, .complete)
                }
                #endif
            }
            XCTAssertEqual(try Data(contentsOf: source), data)
            try Data([99]).write(to: source)
            XCTAssertEqual(try Data(contentsOf: stagedFile), data)
        }
    }

    func testEmptyRootIsPublishedWithoutEmittingARootRow() async throws {
        try await withFixture { tree in
            let skipped = try tree.capture(limit: 0, totalLimit: 0) { _ in XCTFail("An empty root has no members") }
            XCTAssertEqual(skipped, 0)
            XCTAssertEqual(try tree.names(), ["payload"])
            XCTAssertEqual(try tree.names(in: tree.payload), [])
            XCTAssertEqual(try tree.names(in: tree.picked), [])
            let manager = FileManager.default
            let source = try manager.attributesOfItem(atPath: tree.picked.path)
            let staged = try manager.attributesOfItem(atPath: tree.payload.path)
            XCTAssertEqual(staged[.type] as? FileAttributeType, .typeDirectory)
            XCTAssertEqual(staged[.modificationDate] as? Date, source[.modificationDate] as? Date)
            XCTAssertEqual((staged[.posixPermissions] as? NSNumber)?.intValue, 0o700)
            XCTAssertEqual(try tree.payload.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        }
    }

    #if os(macOS)
    func testRepeatedEmptyRootsKeepExactTimestampsAndBackupExclusion() async throws {
        try await withFixture { tree in
            let manager = FileManager.default
            // The extra status change after setting the backup flag on APFS is intermittent.
            // Use fresh inodes for every capture and exercise both sides of their birth time.
            for i in 0..<128 {
                let source = tree.picked.appendingPathComponent("empty-\(i)", isDirectory: true)
                let payload = tree.store.appendingPathComponent("snapshot-\(i)", isDirectory: true)
                try manager.createDirectory(at: source, withIntermediateDirectories: false)
                if !i.isMultiple(of: 3) {
                    let seconds = i.isMultiple(of: 2) ? 1_650_123_456 : 2_000_123_456
                    let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
                                 timespec(tv_sec: seconds, tv_nsec: 123_456_789)]
                    XCTAssertEqual(utimensat(AT_FDCWD, source.path, times, AT_SYMLINK_NOFOLLOW), 0)
                }
                var before = stat(), after = stat(), staged = stat()
                XCTAssertEqual(lstat(source.path, &before), 0)
                let skipped = try tree.capture(source: source, destination: payload, limit: 0, totalLimit: 0) { _ in
                    XCTFail("Empty root emitted a member")
                }
                XCTAssertEqual(skipped, 0)
                XCTAssertEqual(lstat(source.path, &after), 0)
                XCTAssertEqual(after.st_ino, before.st_ino)
                XCTAssertEqual(after.st_ctimespec.tv_sec, before.st_ctimespec.tv_sec)
                XCTAssertEqual(after.st_ctimespec.tv_nsec, before.st_ctimespec.tv_nsec)
                XCTAssertEqual(lstat(payload.path, &staged), 0)
                XCTAssertEqual(staged.st_mode, mode_t(S_IFDIR) | 0o700)
                XCTAssertEqual(staged.st_mtimespec.tv_sec, before.st_mtimespec.tv_sec)
                XCTAssertEqual(staged.st_mtimespec.tv_nsec, before.st_mtimespec.tv_nsec)
                XCTAssertEqual(try tree.names(in: payload), [])
                XCTAssertEqual(try payload.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            }
            XCTAssertEqual(try tree.names().count, 128)
        }
    }
    #endif

    func testEmptySubfolderGainingAChildDuringEmissionInvalidatesTheSnapshot() async throws {
        try await withFixture { tree in
            let empty = tree.picked.appendingPathComponent("empty", isDirectory: true)
            let late = empty.appendingPathComponent("late")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
            XCTAssertThrowsError(try tree.capture { batch in
                XCTAssertEqual(batch.map(\.path), ["empty"])
                try Data([7]).write(to: late)
            }) { XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged) }
            XCTAssertEqual(try tree.names(), [])
            XCTAssertEqual(try Data(contentsOf: late), Data([7]))
        }
    }

    func testSmallCapturesStayPrivateAndExcludedBeforeAndAfterPublication() async throws {
        try await withFixture { tree in
            let manager = FileManager.default
            let data = Data("captured before connecting".utf8)
            let file = tree.picked.appendingPathComponent("file")
            try data.write(to: file)
            try manager.createSymbolicLink(at: tree.picked.appendingPathComponent("link"), withDestinationURL: file)
            for index in 0..<32 {
                if index == 16 {
                    try manager.createDirectory(at: tree.picked.appendingPathComponent(".hidden/empty"),
                                                withIntermediateDirectories: true)
                }
                var rows = [String]()
                let skipped = try tree.capture { batch in
                    rows += batch.map(\.path)
                    let names = try tree.names()
                    XCTAssertEqual(names.count, 1)
                    let scratch = tree.store.appendingPathComponent(try XCTUnwrap(names.first), isDirectory: true)
                    XCTAssertFalse(manager.fileExists(atPath: tree.payload.path))
                    XCTAssertEqual(try scratch.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
                    let attributes = try manager.attributesOfItem(atPath: scratch.path)
                    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
                }
                XCTAssertEqual(skipped, 1)
                XCTAssertEqual(rows.sorted(), index < 16 ? ["file"] : [".hidden", ".hidden/empty", "file"])
                XCTAssertEqual(try tree.names(), ["payload"])
                XCTAssertEqual(try tree.payload.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
                XCTAssertEqual(try Data(contentsOf: tree.payload.appendingPathComponent("file")), data)
                try manager.removeItem(at: tree.payload)
            }
        }
    }

    func testStagedRootStatusChangeIsRejectedEvenWhenPermissionsAreRestored() async throws {
        try await withFixture { tree in
            try Data([1]).write(to: tree.picked.appendingPathComponent("leaf"))
            var changed = false
            XCTAssertThrowsError(try tree.capture { _ in
                let scratch = try XCTUnwrap(tree.names().first)
                let root = tree.store.appendingPathComponent(scratch).appendingPathComponent("payload")
                let manager = FileManager.default
                try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
                try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
                changed = true
            }) { error in
                guard case FolderUploadStaging.Failure.conflict = error else { return XCTFail("Unexpected error \(error)") }
            }
            XCTAssertTrue(changed)
            XCTAssertEqual(try tree.names(), [])
        }
    }

    func testZeroTotalBudgetAllowsDirectoriesEmptyFilesAndSkippedLinks() async throws {
        try await withFixture { tree in
            let manager = FileManager.default
            let empty = tree.picked.appendingPathComponent("empty")
            try manager.createDirectory(at: empty, withIntermediateDirectories: false)
            try Data().write(to: tree.picked.appendingPathComponent("zero"))
            let outside = tree.root.appendingPathComponent("outside")
            try Data([1]).write(to: outside)
            try manager.createSymbolicLink(at: tree.picked.appendingPathComponent("link"), withDestinationURL: outside)
            var paths = [String]()
            let skipped = try tree.capture(limit: 0, totalLimit: 0) { paths += $0.map(\.path) }
            XCTAssertEqual(skipped, 1)
            XCTAssertEqual(paths.sorted(), ["empty", "zero"])
            XCTAssertEqual(try tree.names(in: tree.payload), ["empty", "zero"])
        }
    }

    func testTotalLimitIsSharedAcrossFoldersAndPagesAndRollsBackOnTheFirstExcessByte() async throws {
        try await withFixture { tree in
            let nested = tree.picked.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            for index in 0..<129 {
                let directory = index.isMultiple(of: 2) ? tree.picked : nested
                try Data([1]).write(to: directory.appendingPathComponent("f\(index)"))
            }

            var pages = [Int]()
            XCTAssertThrowsError(try tree.capture(limit: 1, totalLimit: 128) { pages.append($0.count) }) { error in
                guard case FolderUploadStaging.Failure.storageLimit = error else { return XCTFail("Unexpected error \(error)") }
            }
            XCTAssertEqual(pages, [128])
            XCTAssertEqual(try tree.names(), [])

            var bytes: UInt64 = 0
            let skipped = try tree.capture(limit: 1, totalLimit: 129) { batch in
                for entry in batch { bytes += entry.size ?? 0 }
            }
            XCTAssertEqual(skipped, 0)
            XCTAssertEqual(bytes, 129)
            XCTAssertEqual(try tree.names(in: tree.payload).count, 66)
            XCTAssertEqual(try tree.names(in: tree.payload.appendingPathComponent("nested")).count, 64)
        }
    }

    func testWideFolderBatchesAreBoundedAndParentFirstAndLimitAppliesPerFile() async throws {
        try await withFixture { tree in
            let folder = tree.picked.appendingPathComponent("wide")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for index in 0..<260 { try Data([3]).write(to: folder.appendingPathComponent("f\(index)")) }
            var pages = [Int]()
            var files = Set<String>()
            var seenFolder = false
            let skipped = try tree.capture(limit: 1) { batch in
                pages.append(batch.count)
                for member in batch {
                    if member.isDirectory {
                        XCTAssertFalse(seenFolder)
                        XCTAssertEqual(member.path, "wide")
                        seenFolder = true
                    } else {
                        XCTAssertTrue(seenFolder)
                        XCTAssertEqual(member.size, 1)
                        XCTAssertTrue(files.insert(member.path).inserted)
                    }
                }
            }
            XCTAssertEqual(pages, [128, 128, 5])
            XCTAssertEqual(skipped, 0)
            XCTAssertEqual(files, Set((0..<260).map { "wide/f\($0)" }))
        }
    }

    func testSkipsLinksIncludingBrokenAndCyclicOnesAndDoesNotOpenFIFOs() async throws {
        try await withFixture { tree in
            let manager = FileManager.default
            let outside = tree.root.appendingPathComponent("outside")
            try Data([9]).write(to: outside)
            try Data([2]).write(to: tree.picked.appendingPathComponent("inside"))
            for (name, target) in [("leaf", outside), ("cycle", tree.picked),
                                   ("missing", tree.root.appendingPathComponent("missing"))] {
                try manager.createSymbolicLink(at: tree.picked.appendingPathComponent(name), withDestinationURL: target)
            }
            XCTAssertEqual(mkfifo(tree.picked.appendingPathComponent("pipe").path, 0o600), 0)
            let skipped = try tree.capture { XCTAssertEqual($0.map(\.path), ["inside"]) }
            XCTAssertEqual(skipped, 4)
            XCTAssertEqual(try tree.names(in: tree.payload), ["inside"])
            XCTAssertEqual(try Data(contentsOf: outside), Data([9]))
            XCTAssertEqual(try tree.names(in: tree.picked), ["cycle", "inside", "leaf", "missing", "pipe"])
        }
    }

    func testRejectsFileRootSymlinkRootAncestorAndDestinationAncestor() async throws {
        try await withFixture { tree in
            let manager = FileManager.default
            let inside = tree.picked.appendingPathComponent("file")
            try Data([7]).write(to: inside)
            let alias = tree.root.appendingPathComponent("alias")
            try manager.createSymbolicLink(at: alias, withDestinationURL: tree.root)
            let pickedAlias = tree.root.appendingPathComponent("picked-link")
            try manager.createSymbolicLink(at: pickedAlias, withDestinationURL: tree.picked)
            for source in [inside, pickedAlias, alias.appendingPathComponent("picked")] {
                XCTAssertThrowsError(try tree.capture(source: source) { _ in XCTFail("Unexpected source access") })
            }
            XCTAssertThrowsError(try tree.capture(destination: alias.appendingPathComponent("store/payload")))
            XCTAssertThrowsError(try tree.capture(destination: tree.picked.appendingPathComponent("payload")))
            XCTAssertEqual(try tree.names(in: tree.picked), ["file"])
            XCTAssertEqual(try tree.names(), [])
        }
    }

    func testInvalidNamesCannotEnterTheStageOrJournal() async throws {
        try await withFixture { tree in
            for name in ["bad\\name", "bad\nname", "a\u{7f}", "a\u{202e}b", ".rf-upload-do-not-send",
                         ".RF-UPLOAD-X", ".rf-upload-\u{301}x"] {
                let item = tree.picked.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
                XCTAssertThrowsError(try tree.capture { _ in XCTFail("Invalid item emitted") }) {
                    XCTAssertEqual($0 as? RemoteUploadError, .invalidName)
                }
                XCTAssertEqual(try tree.names(), [])
                try FileManager.default.removeItem(at: item)
            }
        }
    }

    func testScanBoundsCountBytesAndExactCaseAndUnicodeSpellings() throws {
        var scan = FolderUploadStaging.Scan()
        for name in [".", "..", "", "a/b", "a\u{0}b", "a\u{85}b", String(repeating: "é", count: 128)] {
            XCTAssertThrowsError(try scan.visit(name, in: "")) { XCTAssertEqual($0 as? RemoteUploadError, .invalidName) }
        }
        for name in ["A", "a", "é", "e\u{301}", "\u{fffd}", String(repeating: "x", count: 255)] {
            let path = try scan.visit(name, in: "parent")
            XCTAssertTrue(path.utf8.elementsEqual(("parent/" + name).utf8))
        }
        let parent = String(repeating: String(repeating: "x", count: 255) + "/", count: 15)
            + String(repeating: "x", count: 254)
        XCTAssertEqual(try scan.visit("n", in: parent).utf8.count, 4096)
        XCTAssertThrowsError(try scan.visit("nn", in: parent)) { error in
            guard case FolderUploadStaging.Failure.pathTooLong = error else { return XCTFail("Unexpected error \(error)") }
        }
        var full = FolderUploadStaging.Scan()
        for _ in 0..<100_000 { _ = try full.visit("x", in: "") }
        XCTAssertThrowsError(try full.visit("x", in: "")) { error in
            guard case FolderUploadStaging.Failure.tooManyEntries = error else { return XCTFail("Unexpected error \(error)") }
        }
    }

    func testAllows64FoldersAndALeafButRefusesAnotherDirectory() async throws {
        try await withFixture { tree in
            var directory = tree.picked
            for _ in 0..<64 { directory.appendPathComponent("d", isDirectory: true) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: directory.appendingPathComponent("file"))
            var count = 0
            try tree.capture(limit: 0) { count += $0.count }
            XCTAssertEqual(count, 65)
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("deep"), withIntermediateDirectories: false)
            XCTAssertThrowsError(try tree.capture(destination: tree.store.appendingPathComponent("next"))) { error in
                guard case FolderUploadStaging.Failure.tooDeep = error else { return XCTFail("Unexpected error \(error)") }
            }
            XCTAssertEqual(try tree.names(), ["payload"])
        }
    }

    func testRejectsOversizedFileAndOverflowingSpaceRequirementBeforeEmission() async throws {
        try await withFixture { tree in
            let source = tree.picked.appendingPathComponent("file")
            try Data([1, 2]).write(to: source)
            XCTAssertThrowsError(try tree.capture(limit: 1) { _ in XCTFail("Oversize file emitted") }) {
                XCTAssertEqual($0 as? RemoteUploadError, .tooLarge(1))
            }
            XCTAssertThrowsError(try tree.capture(reserve: .max) { _ in XCTFail("No space") }) { error in
                guard case TransferManagerError.deviceStorageFull = error else { return XCTFail("Unexpected error \(error)") }
            }
            XCTAssertEqual(try tree.names(), [])
            XCTAssertEqual(try Data(contentsOf: source), Data([1, 2]))
        }
    }

    func testLateDestinationWinnerAndPreexistingDirectoryAreNeverMergedOrDeleted() async throws {
        try await withFixture { tree in
            try Data([1]).write(to: tree.picked.appendingPathComponent("mine"))
            let winner = tree.payload.appendingPathComponent("theirs")
            var calls = 0
            XCTAssertThrowsError(try tree.capture { _ in
                calls += 1
                try FileManager.default.createDirectory(at: tree.payload, withIntermediateDirectories: false)
                try Data([2]).write(to: winner)
            })
            XCTAssertEqual(calls, 1)
            XCTAssertThrowsError(try tree.capture { _ in XCTFail("Occupied destination") })
            XCTAssertEqual(try tree.names(), ["payload"])
            XCTAssertEqual(try tree.names(in: tree.payload), ["theirs"])
            XCTAssertEqual(try Data(contentsOf: winner), Data([2]))
        }
    }

    func testLateDanglingDestinationLinkIsNotFollowedOrRemoved() async throws {
        try await withFixture { tree in
            let manager = FileManager.default
            let outside = tree.root.appendingPathComponent("missing")
            try Data().write(to: tree.picked.appendingPathComponent("file"))
            XCTAssertThrowsError(try tree.capture { _ in
                try manager.createSymbolicLink(at: tree.payload, withDestinationURL: outside)
            })
            XCTAssertThrowsError(try tree.capture { _ in XCTFail("Dangling link is occupied") })
            XCTAssertEqual(try tree.names(), ["payload"])
            XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: tree.payload.path), outside.path)
            XCTAssertFalse(manager.fileExists(atPath: outside.path))
        }
    }

    func testDestinationVolumeDecidesCaseAndNormalisationCollisionsWithoutOverwriting() async throws {
        try await withFixture { tree in
            let parent = open(tree.store.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard parent >= 0 else { return XCTFail("Opening fixture directory failed: \(errno)") }
            defer { close(parent) }
            for (pair, first, second) in [("case", "lower", "LOWER"), ("normalisation", "cafe\u{301}", "café"),
                                          ("distinct", "original", "another")] {
                let original = tree.store.appendingPathComponent(first)
                let requested = tree.store.appendingPathComponent(second)
                try Data([7]).write(to: original)
                let foundation = FileManager.default.fileExists(atPath: requested.path)
                let name = requested.lastPathComponent
                let existing = try tree.names().map { Data($0.utf8) }
                var sentinel = stat(), candidate = stat()
                guard fstatat(parent, original.lastPathComponent, &sentinel, AT_SYMLINK_NOFOLLOW) == 0 else {
                    return XCTFail("\(pair) sentinel lookup failed: \(errno)")
                }

                // A negative full-path lookup need not mean an exclusive directory rename
                // can claim this spelling. Probe independently before calling capture.
                let lookup = fstatat(parent, name, &candidate, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno
                let exclusive: Int32?
                if lookup == 0 {
                    XCTAssertEqual(candidate.st_dev, sentinel.st_dev, pair)
                    XCTAssertEqual(candidate.st_ino, sentinel.st_ino, pair)
                    exclusive = nil
                } else {
                    guard lookup == ENOENT else { return XCTFail("\(pair) lookup failed: \(lookup)") }
                    let probe = ".rename-probe"
                    guard mkdirat(parent, probe, 0o700) == 0 else { return XCTFail("\(pair) mkdirat failed: \(errno)") }
                    let result = renameatx_np(parent, probe, parent, name, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
                    let cleanup = result == 0 ? name : probe
                    guard unlinkat(parent, cleanup, AT_REMOVEDIR) == 0 else {
                        return XCTFail("\(pair) probe removal failed: \(errno)")
                    }
                    guard result == 0 || result == EEXIST else { return XCTFail("\(pair) rename failed: \(result)") }
                    exclusive = result
                }
                let rename = exclusive.map { String($0) } ?? "not attempted"
                let detail = "\(pair) UTF-8 \(Array(first.utf8)) → \(Array(second.utf8)), URL name \(Array(name.utf8)), "
                    + "fileExists=\(foundation), fstatat=\(lookup), RENAME_EXCL=\(rename)"
                print("Folder staging volume probe: \(detail)")
                let occupied = lookup == 0 || exclusive == EEXIST
                if pair == "distinct" { XCTAssertFalse(occupied, detail) }
                if occupied {
                    XCTAssertThrowsError(try tree.capture(destination: requested), detail) { error in
                        guard case FolderUploadStaging.Failure.conflict = error else {
                            return XCTFail("\(detail), expected conflict, got \(error)")
                        }
                    }
                    XCTAssertEqual(try tree.names().map { Data($0.utf8) }, existing, detail)
                } else {
                    do {
                        let skipped = try tree.capture(destination: requested) { _ in XCTFail("Unexpected row: \(detail)") }
                        XCTAssertEqual(skipped, 0, detail)
                        XCTAssertEqual(try tree.names(in: requested), [], detail)
                        XCTAssertEqual(try tree.names().count, existing.count + 1, detail)
                    } catch {
                        XCTFail("\(detail), exclusive probe succeeded but empty capture failed: \(error)")
                    }
                }
                var after = stat()
                XCTAssertEqual(fstatat(parent, original.lastPathComponent, &after, AT_SYMLINK_NOFOLLOW), 0, detail)
                XCTAssertEqual(after.st_dev, sentinel.st_dev, detail)
                XCTAssertEqual(after.st_ino, sentinel.st_ino, detail)
                XCTAssertEqual(try Data(contentsOf: original), Data([7]), detail)
            }
        }
    }

    func testThrowingFirstPageRollsBackAnUnfinishedSubtreeAndStopsEmission() async throws {
        enum Refused: Error { case journal }
        try await withFixture { tree in
            let nested = tree.picked.appendingPathComponent("folder")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            for index in 0..<260 { try Data().write(to: nested.appendingPathComponent("f\(index)")) }
            var calls = 0
            XCTAssertThrowsError(try tree.capture { batch in
                calls += 1
                XCTAssertEqual(batch.count, 128)
                throw Refused.journal
            }) { XCTAssertTrue($0 is Refused) }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(try tree.names(), [])
            XCTAssertEqual(try tree.names(in: nested).count, 260)
        }
    }

    func testCancellationFromFinalEmitAndBeforeStartingLeavesNoPayload() async throws {
        try await withFixture { tree in
            let source = tree.picked.appendingPathComponent("original")
            try Data([4]).write(to: source)
            var calls = 0
            XCTAssertThrowsError(try tree.capture { _ in
                calls += 1
                withUnsafeCurrentTask { $0?.cancel() }
            }) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertEqual(calls, 1)
            XCTAssertThrowsError(try tree.capture { _ in XCTFail("Already cancelled") }) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertEqual(try tree.names(), [])
            XCTAssertEqual(try Data(contentsOf: source), Data([4]))
        }
    }

    func testDetectsSameSizeEditWithRestoredMTimeAfterCopy() async throws {
        try await withFixture { tree in
            let manager = FileManager.default
            let file = tree.picked.appendingPathComponent("document")
            let time = Date(timeIntervalSince1970: 1_600_000_000)
            try Data([1, 2]).write(to: file)
            try manager.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
            XCTAssertThrowsError(try tree.capture { _ in
                let handle = try FileHandle(forWritingTo: file)
                try handle.write(contentsOf: Data([3, 4]))
                try handle.close()
                try manager.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
            }) { XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged) }
            XCTAssertEqual(try tree.names(), [])
            XCTAssertEqual(try Data(contentsOf: file), Data([3, 4]))
        }
    }

    func testSourceDirectoryReplacedByALinkWhileCapturingFailsClosed() async throws {
        try await withFixture { tree in
            let manager = FileManager.default
            let selected = tree.picked.appendingPathComponent("branch")
            let moved = tree.root.appendingPathComponent("moved")
            let outside = tree.root.appendingPathComponent("outside")
            try manager.createDirectory(at: selected, withIntermediateDirectories: false)
            try manager.createDirectory(at: outside, withIntermediateDirectories: false)
            try Data([9]).write(to: outside.appendingPathComponent("private"))
            for index in 0..<130 { try Data([3]).write(to: selected.appendingPathComponent("f\(index)")) }
            var replaced = false
            XCTAssertThrowsError(try tree.capture { batch in
                XCTAssertFalse(batch.contains { $0.path.contains("private") })
                if !replaced {
                    try manager.moveItem(at: selected, to: moved)
                    try manager.createSymbolicLink(at: selected, withDestinationURL: outside)
                    replaced = true
                }
            })
            XCTAssertTrue(replaced)
            XCTAssertEqual(try tree.names(), [])
            XCTAssertEqual(try tree.names(in: moved).count, 130)
            XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("private")), Data([9]))
        }
    }

    func testRollbackDoesNotDeleteAReplacementOrFollowItOutsideTheScratchDirectory() async throws {
        try await withFixture { tree in
            let manager = FileManager.default
            let outside = tree.root.appendingPathComponent("outside")
            let original = tree.root.appendingPathComponent("original")
            try Data([9]).write(to: outside)
            try Data([1]).write(to: tree.picked.appendingPathComponent("leaf"))
            var replacement: URL?
            XCTAssertThrowsError(try tree.capture { _ in
                let scratch = try XCTUnwrap(tree.names().first)
                let leaf = tree.store.appendingPathComponent(scratch).appendingPathComponent("payload/leaf")
                try manager.moveItem(at: leaf, to: original)
                try manager.createSymbolicLink(at: leaf, withDestinationURL: outside)
                replacement = leaf
            })
            let leaf = try XCTUnwrap(replacement)
            XCTAssertFalse(manager.fileExists(atPath: tree.payload.path))
            XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: leaf.path), outside.path)
            XCTAssertEqual(try Data(contentsOf: outside), Data([9]))
            XCTAssertEqual(try Data(contentsOf: original), Data([1]))
        }
    }
}
