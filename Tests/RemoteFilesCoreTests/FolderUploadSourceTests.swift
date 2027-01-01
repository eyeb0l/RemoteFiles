import Darwin
import XCTest
@testable import RemoteFilesCore

final class FolderUploadSourceTests: XCTestCase {
    private struct Staged: Sendable {
        let url: URL
        let version: TransferSourceVersion
        let source: FolderUploadSource

        static let seconds = 1_650_123_456

        init(in root: URL, bytes: Data) throws {
            let folder = root.appendingPathComponent("staged", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let url = folder.appendingPathComponent("file", isDirectory: false)
            try bytes.write(to: url, options: .withoutOverwriting)
            try Self.setTime(url)
            let version = TransferSourceVersion(size: UInt64(bytes.count), modifiedAt: Date(timeIntervalSince1970: Double(Self.seconds)))
            self.url = url
            self.version = version
            source = try FolderUploadSource(url: url, version: version)
        }

        static func setTime(_ url: URL, nanos: Int = 123_456_789) throws {
            let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: seconds, tv_nsec: nanos)]
            guard utimensat(AT_FDCWD, url.path, times, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        func replaceParent(withLink: Bool) throws {
            let files = FileManager.default
            let parent = url.deletingLastPathComponent()
            let moved = parent.deletingLastPathComponent().appendingPathComponent("moved", isDirectory: true)
            try files.moveItem(at: parent, to: moved)
            if withLink {
                // Even the *original inode* must not be reached through an alias.
                try files.createSymbolicLink(at: parent, withDestinationURL: moved)
            } else {
                try files.createDirectory(at: parent, withIntermediateDirectories: false)
                try files.copyItem(at: moved.appendingPathComponent("file"), to: url)
                try Self.setTime(url)
            }
        }
    }

    private actor Received {
        var chunks = [Data]()
        func append(_ data: Data) { chunks.append(data) }
    }

    private func expect(_ expected: RemoteUploadError, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? RemoteUploadError, expected, file: file, line: line)
        }
    }

    func testEmptyAndMultiChunkSourcesSendExactlyThePinnedBytes() async throws {
        var payload = Data(repeating: 42, count: 2 * LocalFileTransferSource.chunkBytes + 3)
        payload[0] = 1
        payload[LocalFileTransferSource.chunkBytes] = 2
        payload[payload.count - 1] = 3
        for bytes in [Data(), payload] {
            let file = try Staged(in: temporaryFolder(), bytes: bytes)
            let version = try await file.source.describe()
            XCTAssertEqual(version, file.version)
            let received = Received()
            try await file.source.send(from: 0, expecting: version) { await received.append($0) }
            let chunks = await received.chunks
            XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty && $0.count <= LocalFileTransferSource.chunkBytes })
            XCTAssertEqual(chunks.reduce(into: Data()) { $0.append($1) }, bytes)
            try file.source.validate()
            XCTAssertEqual(try Data(contentsOf: file.url), bytes)
        }
    }

    func testCapturedMemberBeyondTheAbsolutePathLimitSurvivesEveryReopen() async throws {
        let root = try temporaryFolder(), files = FileManager.default
        let picked = root.appendingPathComponent("In", isDirectory: true)
        let store = root.appendingPathComponent(String(repeating: "p", count: 180), isDirectory: true)
        try files.createTransferDirectory(at: store)
        let profile = ConnectionProfile(name: "Test", host: "example.invalid", username: "test", identityID: UUID())
        let job = FolderTransfer(profile: profile, name: "Out", remotePath: "/Out", direction: .upload)
        let locations = FolderLocal(root: store, job: job)
        try locations.create()

        // Eight 106-byte directories and a 64-byte leaf take 920 relative bytes.
        // Leave room for the longer temporary directory in a simulator container.
        let limit = Int(PATH_MAX)
        let width = min(106, (limit - picked.path.utf8.count - 64 - 8 - 32) / 8)
        guard width > 0 else { return XCTFail("No room for the picked tree") }
        let folders = (0..<8).map { String($0) + String(repeating: "D", count: width - 1) }
        let stem = "\u{301}MiXeD %2F Cafe\u{301}-"
        let leaf = stem + String(repeating: "x", count: 64 - stem.utf8.count)
        let relative = (folders + [leaf]).joined(separator: "/")
        let input = picked.appendingPathComponent(relative, isDirectory: false)
        XCTAssertLessThan(input.path.utf8.count, limit)
        XCTAssertLessThan(RemotePath.appending(relative, to: job.remotePath).utf8.count, limit)
        try files.createDirectory(at: input.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data(repeating: 42, count: LocalFileTransferSource.chunkBytes) + Data([7])
        try bytes.write(to: input, options: .withoutOverwriting)
        try Data().write(to: picked.appendingPathComponent("sibling"))
        let entries = try await Task.detached {
            var entries: [FolderUploadStaging.Entry] = []
            let skipped = try FolderUploadStaging.capture(source: picked, destination: locations.payload,
                                                          byteLimit: UInt64(bytes.count), reserve: 1 << 30) {
                entries.append(contentsOf: $0)
            }
            XCTAssertEqual(skipped, 0)
            return entries
        }.value
        // Give ordinary recursive teardown a short path even if a later assertion fails.
        defer { XCTAssertEqual(rename(locations.payload.path, root.appendingPathComponent("Out").path), 0) }
        XCTAssertEqual(entries.count, folders.count + 2)
        XCTAssertTrue(entries.contains { $0.path == "sibling" && $0.size == 0 })
        let captured = try XCTUnwrap(entries.first { $0.path.utf8.elementsEqual(relative.utf8) })
        let date = try XCTUnwrap(captured.modifiedAt)
        let version = TransferSourceVersion(size: try XCTUnwrap(captured.size),
                                            modifiedAt: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)))
        let member = FolderMember(path: captured.path, kind: .file, size: version.size, modifiedAt: version.modifiedAt)
        let url = locations.file(member)
        XCTAssertGreaterThanOrEqual(url.path.utf8.count, limit)
        try files.removeItem(at: picked)
        try locations.validateSource(member)
        let source = try FolderUploadSource(url: url, version: version)
        let described = try await source.describe()
        XCTAssertEqual(described, version)
        let received = Received()
        try await source.send(from: 0, expecting: version) { await received.append($0) }
        let chunks = await received.chunks
        XCTAssertEqual(chunks.reduce(into: Data()) { $0.append($1) }, bytes)
        try source.validate()
        let stamp = try FolderSFTPService.LocalStamp(member, in: locations)
        XCTAssertEqual(try FolderSFTPService.LocalStamp(member, in: locations), stamp)

        // The descriptor still names the right inode. Reopening the live path
        // must reject a redirected ancestor even when it leads to that inode.
        let payload = open(locations.payload.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard payload >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(payload) }
        let parent = folders.joined(separator: "/")
        let moved = folders.dropLast().joined(separator: "/") + "/moved"
        await expect(.sourceChanged) {
            try await source.send(from: 0, expecting: version) { chunk in
                if chunk.last == 7 {
                    XCTAssertEqual(renameat(payload, parent, payload, moved), 0)
                    XCTAssertEqual(symlinkat("moved", payload, parent), 0)
                }
            }
        }
        XCTAssertThrowsError(try source.validate()) { XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged) }
        XCTAssertThrowsError(try FolderSFTPService.LocalStamp(member, in: locations))
        XCTAssertEqual(unlinkat(payload, parent, 0), 0)
        XCTAssertEqual(renameat(payload, moved, payload, parent), 0)
        XCTAssertEqual(linkat(payload, relative, payload, "alias", 0), 0)
        XCTAssertThrowsError(try FolderUploadSource(url: url, version: version)) {
            XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged)
        }
        XCTAssertThrowsError(try FolderSFTPService.LocalStamp(member, in: locations))
    }

    func testEmptyMemberAtTheRelativeByteLimitCrossesSeveralAbsolutePathLimits() throws {
        let root = try temporaryFolder()
        let empty = try Staged(in: root, bytes: Data())
        // The prepended mark shares a Swift Character with the following slash.
        let folder = String(repeating: "a", count: 252) + "\u{600}"
        let leaf = String(repeating: "b", count: 16)
        let relative = String(repeating: folder + "/", count: 16) + leaf
        XCTAssertEqual(relative.utf8.count, 4096)
        let url = root.appendingPathComponent(relative, isDirectory: false)
        XCTAssertTrue(url.path.utf8.elementsEqual((root.path + "/" + relative).utf8))

        // Build and remove the fixture relative to open directories too. No
        // absolute filesystem operation can create or clean up the deepest name.
        func check(in parent: Int32, depth: Int) throws {
            if depth == 16 {
                guard renameat(AT_FDCWD, empty.url.path, parent, leaf) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                defer { XCTAssertEqual(unlinkat(parent, leaf, 0), 0) }
                let source = try FolderUploadSource(url: url, version: empty.version)
                try source.validate()
                return
            }
            guard mkdirat(parent, folder, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { XCTAssertEqual(unlinkat(parent, folder, AT_REMOVEDIR), 0) }
            let child = openat(parent, folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard child >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(child) }
            try check(in: child, depth: depth + 1)
        }
        let parent = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(parent) }
        try check(in: parent, depth: 0)
    }

    func testMismatchedJournalAndSendVersionsFailBeforeBytes() async throws {
        let file = try Staged(in: temporaryFolder(), bytes: Data([1, 2, 3]))
        let date = try XCTUnwrap(file.version.modifiedAt)
        for version in [TransferSourceVersion(size: 2, modifiedAt: date),
                        TransferSourceVersion(size: 4, modifiedAt: date),
                        TransferSourceVersion(size: 3, modifiedAt: nil),
                        TransferSourceVersion(size: 3, modifiedAt: date.addingTimeInterval(1))] {
            XCTAssertThrowsError(try FolderUploadSource(url: file.url, version: version)) {
                XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged)
            }
            await expect(.sourceChanged) {
                try await file.source.send(from: 0, expecting: version) { _ in XCTFail("Unexpected delivery") }
            }
        }
    }

    func testNoOverlapProbeOrNonzeroResumeEvenWithMatchingVersion() async throws {
        let file = try Staged(in: temporaryFolder(), bytes: Data([1, 2, 3]))
        await expect(.refused) { _ = try await file.source.read(at: 0, count: 3) }
        for offset in [1, file.version.size, UInt64.max] {
            await expect(.refused) {
                try await file.source.send(from: offset, expecting: file.version) { _ in XCTFail("Resumed a part") }
            }
        }
    }

    func testMissingSourceStaysUnavailableAtEveryOpen() async throws {
        let file = try Staged(in: temporaryFolder(), bytes: Data([42]))
        try FileManager.default.removeItem(at: file.url)
        XCTAssertThrowsError(try FolderUploadSource(url: file.url, version: file.version)) {
            XCTAssertEqual($0 as? RemoteUploadError, .sourceUnavailable)
        }
        XCTAssertThrowsError(try file.source.validate()) { XCTAssertEqual($0 as? RemoteUploadError, .sourceUnavailable) }
        await expect(.sourceUnavailable) { _ = try await file.source.describe() }
        await expect(.sourceUnavailable) {
            try await file.source.send(from: 0, expecting: file.version) { _ in XCTFail("Read a missing file") }
        }
    }

    #if os(macOS)
    /// The file may be intact, so this is not evidence about it.
    func testTooManyOpenFilesIsReportedAsSuchAtEveryOpen() throws {
        let root = try temporaryFolder(), file = try Staged(in: root, bytes: Data([42])), folder = try FolderUploadPath(root)
        var original = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &original), 0)
        var limits = original
        limits.rlim_cur = 3
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &limits), 0)
        let errors = [{ _ = try FolderUploadSource(url: file.url, version: file.version) },
                      { try file.source.validate() }, { close(try folder.openDirectory()) }].map { open in
            Result { try open() }
        }
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &original), 0)
        for result in errors {
            XCTAssertThrowsError(try result.get()) { XCTAssertEqual(($0 as? POSIXError)?.code, .EMFILE) }
        }
        XCTAssertNoThrow(try file.source.validate())
    }
    #endif

    func testInitialOpenRejectsLeafLinksHardLinksDirectoriesAndRemoteURLs() throws {
        let root = try temporaryFolder()
        let file = try Staged(in: root, bytes: Data())
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file.url)
        XCTAssertThrowsError(try FolderUploadSource(url: link, version: file.version)) {
            XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged)
        }
        XCTAssertThrowsError(try FolderUploadSource(url: root, version: file.version)) {
            XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged)
        }
        var components = try XCTUnwrap(URLComponents(url: file.url, resolvingAgainstBaseURL: false))
        components.host = "example.invalid"
        let remote = try XCTUnwrap(components.url)
        XCTAssertThrowsError(try FolderUploadSource(url: remote, version: file.version)) {
            XCTAssertEqual($0 as? RemoteUploadError, .sourceUnavailable)
        }
        let other = root.appendingPathComponent("other")
        try FileManager.default.linkItem(at: file.url, to: other)
        for url in [file.url, other] {
            XCTAssertThrowsError(try FolderUploadSource(url: url, version: file.version)) {
                XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged)
            }
        }
        XCTAssertThrowsError(try file.source.validate()) { XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged) }
    }

    #if os(macOS)
    func testSystemTemporaryAliasesStillOpenThePrivateFile() async throws {
        for prefix in ["/tmp", "/var/tmp"] {
            let root = URL(fileURLWithPath: "/private" + prefix, isDirectory: true).appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let file = try Staged(in: root, bytes: Data([7]))
            let alias = URL(fileURLWithPath: String(file.url.path.dropFirst("/private".count)), isDirectory: false)
            XCTAssertTrue(alias.path.hasPrefix(prefix + "/"))
            let source = try FolderUploadSource(url: alias, version: file.version)
            try await source.send(from: 0, expecting: file.version) { XCTAssertEqual($0, Data([7])) }
            try source.validate()
        }
    }
    #endif

    func testReplacementWithMatchingSizeAndTimeIsRejectedBeforeAnyDelivery() async throws {
        let file = try Staged(in: temporaryFolder(), bytes: Data([1]))
        try file.replaceParent(withLink: false)
        XCTAssertEqual(try LocalFileTransferSource.version(of: file.url), file.version)
        await expect(.sourceChanged) { _ = try await file.source.describe() }
        await expect(.sourceChanged) {
            try await file.source.send(from: 0, expecting: file.version) { _ in XCTFail("Read replacement bytes") }
        }
    }

    func testPathIsReopenedAfterStreamingEvenIfTheDescriptorStillMatches() async throws {
        for link in [false, true] {
            let file = try Staged(in: temporaryFolder(), bytes: Data([1]))
            await expect(.sourceChanged) {
                try await file.source.send(from: 0, expecting: file.version) { _ in
                    try file.replaceParent(withLink: link)
                }
            }
            if link {
                XCTAssertThrowsError(try FolderUploadSource(url: file.url, version: file.version)) {
                    XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged)
                }
            }
        }
    }

    func testPublicationRechecksThePathAfterSendAndWhenEmptySendWasOmitted() async throws {
        for data in [Data(), Data([1])] {
            let file = try Staged(in: temporaryFolder(), bytes: data)
            _ = try await file.source.describe()
            if !data.isEmpty {
                try await file.source.send(from: 0, expecting: file.version) { _ in }
            }
            try file.source.validate()
            try file.replaceParent(withLink: false)
            XCTAssertThrowsError(try file.source.validate()) { XCTAssertEqual($0 as? RemoteUploadError, .sourceChanged) }
        }
    }

    func testLastSinkCannotHideGrowthTruncationOrASameSizeRewrite() async throws {
        enum Mutation: CaseIterable, Equatable, Sendable { case grow, truncate, changeNanos, restoreTime, link }
        for change in Mutation.allCases {
            let file = try Staged(in: temporaryFolder(), bytes: Data([1]))
            await expect(.sourceChanged) {
                try await file.source.send(from: 0, expecting: file.version) { _ in
                    let writer = try FileHandle(forWritingTo: file.url)
                    defer { try? writer.close() }
                    switch change {
                    case .grow:
                        try writer.seek(toOffset: 1)
                        try writer.write(contentsOf: Data([2]))
                    case .truncate:
                        try writer.truncate(atOffset: 0)
                    case .changeNanos:
                        try Staged.setTime(file.url, nanos: 987_654_321)
                    case .restoreTime:
                        try writer.write(contentsOf: Data([2]))
                        try Staged.setTime(file.url)
                    case .link:
                        let other = file.url.deletingLastPathComponent().appendingPathComponent("alias")
                        try FileManager.default.linkItem(at: file.url, to: other)
                    }
                }
            }
            if change == .restoreTime || change == .changeNanos {
                XCTAssertEqual(try LocalFileTransferSource.version(of: file.url), file.version)
            }
        }
    }

    func testEarlyEOFBeforeTheLastChunkStopsDelivery() async throws {
        let payload = Data(repeating: 1, count: LocalFileTransferSource.chunkBytes + 1)
        let file = try Staged(in: temporaryFolder(), bytes: payload)
        let received = Received()
        await expect(.sourceChanged) {
            try await file.source.send(from: 0, expecting: file.version) { chunk in
                await received.append(chunk)
                let writer = try FileHandle(forWritingTo: file.url)
                defer { try? writer.close() }
                try writer.truncate(atOffset: 0)
            }
        }
        let chunks = await received.chunks
        XCTAssertEqual(chunks.count, 1)
    }

    func testCancellationInLastSinkStillAbortsTheAttempt() async throws {
        let file = try Staged(in: temporaryFolder(), bytes: Data([7]))
        let attempt = Task {
            try await file.source.send(from: 0, expecting: file.version) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            try await attempt.value
            XCTFail("Missed cancellation in final sink")
        } catch is CancellationError {}
        try file.source.validate()
    }

    private final class Failure: Error, Sendable {}

    func testReaderAndSinkErrorsKeepIdentityAndAlwaysReleaseTheCheckedDescriptor() async throws {
        enum Outcome: CaseIterable, Equatable, Sendable { case success, readError, probeError, sinkError, earlyEOF, growth, overRead }
        for outcome in Outcome.allCases {
            let file = try Staged(in: temporaryFolder(), bytes: Data([1, 2, 3]))
            let failure = Failure()
            let received = Received()
            // Retain the handle so deinit cannot conceal missing close calls.
            var borrowed: FileHandle?
            var descriptor: Int32 = -1
            var opened = stat()
            var reads = 0
            do {
                try await file.source.stream(read: { handle, count in
                    if let borrowed {
                        XCTAssertTrue(handle === borrowed)
                    } else {
                        borrowed = handle
                        descriptor = handle.fileDescriptor
                        XCTAssertEqual(fstat(descriptor, &opened), 0)
                        XCTAssertEqual(fcntl(descriptor, F_GETFL) & O_ACCMODE, O_RDONLY)
                        XCTAssertNotEqual(fcntl(descriptor, F_GETFD) & FD_CLOEXEC, 0)
                    }
                    reads += 1
                    if outcome == .readError && reads == 2 { throw failure }
                    if outcome == .earlyEOF && reads == 2 { return nil }
                    if outcome == .overRead { return Data(count: count + 1) }
                    // Positive short reads are valid. Return one byte until
                    // the real EOF, then exercise the separate growth probe.
                    let data = try handle.read(upToCount: min(count, 1))
                    if data?.isEmpty != false {
                        if outcome == .probeError { throw failure }
                        if outcome == .growth { return Data([4]) }
                    }
                    return data
                }, to: { data in
                    if outcome == .sinkError {
                        // A cleanup or revalidation error must not win over the sink.
                        try FileManager.default.removeItem(at: file.url)
                        throw failure
                    }
                    await received.append(data)
                })
                XCTAssertEqual(outcome, .success)
                let chunks = await received.chunks
                XCTAssertEqual(chunks, [Data([1]), Data([2]), Data([3])])
                XCTAssertEqual(reads, 4)
            } catch {
                switch outcome {
                case .success: XCTFail("Unexpected failure: \(error)")
                case .readError, .probeError, .sinkError: XCTAssertTrue((error as? Failure) === failure)
                case .earlyEOF, .growth, .overRead: XCTAssertEqual(error as? RemoteUploadError, .sourceChanged)
                }
            }
            let handle = try XCTUnwrap(borrowed)
            withExtendedLifetime(handle) {
                var after = stat()
                if fstat(descriptor, &after) == 0 {
                    // The process can concurrently reuse the descriptor number.
                    XCTAssertFalse(after.st_dev == opened.st_dev && after.st_ino == opened.st_ino, "Leaked on \(outcome)")
                } else {
                    let code = errno
                    XCTAssertEqual(code, EBADF)
                }
            }
        }
    }
}
