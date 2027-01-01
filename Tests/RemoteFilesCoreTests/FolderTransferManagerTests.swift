@testable import Citadel
import Crypto
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import SQLite3
import XCTest
@testable import RemoteFilesCore

private let remoteFolder = "/srv/Bundle"
private let memberDate = Date(timeIntervalSince1970: 1_700_000_000)

private func listed(_ path: String, kind: RemoteEntry.Kind = .file, size: UInt64? = nil,
                    date: Date? = memberDate) -> RemoteEntry {
    RemoteEntry(name: RemotePath.name(of: path), path: remoteFolder + "/" + path, kind: kind,
                size: size, modifiedAt: date)
}

/// A service with real, independent local files. Paths in the script are relative to the
/// selected folder. A gate holds one specific call, even after cancellation, until released.
private actor FolderServer: FolderTransferService {
    enum Call: Hashable, Sendable {
        case prepare, list(String), delivered(String, Int), rejectedPage(String), details(String)
        case writesQueued(String)
        case create(String), establish(String), established(String), confirm(String), release(String), released(String)
        case get(String), partial(String), received(String), put(String), published(String), checking(String), finish
        case fallback(String), beforeName(String), wrote(String)

        var createsOrWrites: Bool {
            switch self {
            case .create, .establish, .put: return true
            default: return false
            }
        }
    }

    struct Read: Sendable {
        let path: String
        let destination: URL
        let size: UInt64?
        let date: Date?
        let limit: Int
        let resume: RemoteFileVersion?
    }

    struct Write: Sendable {
        let path: String
        let source: URL
        let id: UUID
        let version: TransferSourceVersion
        let resume: Bool
        let requiresExclusivePublication: Bool
    }

    private let locations: FolderLocal
    private var root = remoteFolder
    private let pages: [String: [[RemoteEntry]]]
    private let files: [String: Data]
    private let dates: [String: Date?]
    private var holds: Set<Call>
    private var waiting: [Call: XCTestExpectation] = [:]
    private var cancellation: [Call: XCTestExpectation] = [:]
    func observeCancellation(_ call: Call, using signal: XCTestExpectation) { cancellation[call] = signal }
    private var refusals: Set<Call>
    private var faults: [Call: Error] = [:]
    func failOnce(_ call: Call, with error: Error) { faults[call] = error }
    private var lostReplies = Set<String>()
    private var lateConflicts = Set<String>()
    enum Interruption: Equatable {
        case pipelinedWrite(refused: Bool, beforeDrain: Bool)
        case openDenied, deniedThenCancelled, writeDeniedThenCancelled, lostOpen, refusedFinal, refusedThenCancelled, fallback
        case closeDenied
    }
    private var interruptions: [String: Interruption] = [:]
    func interruptOnce(_ path: String, at phase: Interruption) { interruptions[path] = phase }
    func loseReply(for path: String) { lostReplies.insert(path) }
    func occupyBeforePublication(_ path: String) { lateConflicts.insert(path) }
    func setRemote(_ data: Data?, at path: String) { uploaded[path] = data }
    private var changedDuringRead: Set<String>
    private var directories: Set<String> = []
    private(set) var markers: [String: UUID] = [:]
    private(set) var calls: [Call] = []
    private(set) var sizeReplies = 0
    private var sizeOverrides: [String: Result<TransferSourceVersion, RemoteFileError>] = [:]
    func answerSize(_ path: String, with result: Result<TransferSourceVersion, RemoteFileError>) {
        sizeOverrides[path] = result
    }
    var sizeRequests: [String] {
        calls.compactMap {
            guard case .details(let name) = $0 else { return nil }
            return name
        }
    }
    private(set) var reads: [Read] = []
    private(set) var writes: [Write] = []
    private(set) var uploaded: [String: Data] = [:]

    init(_ locations: FolderLocal, pages: [String: [[RemoteEntry]]] = [:], files: [String: Data] = [:],
         dates: [String: Date?] = [:], holding: Set<Call> = [], refusing: Set<Call> = [], existingDirectories: Set<String> = [],
         changedDuringRead: Set<String> = []) {
        self.locations = locations
        self.pages = pages
        self.files = files
        self.dates = dates
        self.holds = holding
        self.refusals = refusing
        self.directories = existingDirectories
        self.changedDuringRead = changedDuringRead
    }

    func isWaiting(_ call: Call) -> Bool { waiting[call] != nil }
    func unblock(_ call: Call) { waiting.removeValue(forKey: call)?.fulfill() }
    func releaseAll() {
        holds.removeAll()
        for gate in waiting.values { gate.fulfill() }
        waiting.removeAll()
    }
    func allowRetry() { refusals.removeAll() }
    func hold(_ call: Call) { holds.insert(call) }

    func replaceDirectory(_ key: String) {
        // It still exists and is a directory. Only its original marker is gone.
        XCTAssertTrue(directories.contains(key))
        XCTAssertNotNil(markers.removeValue(forKey: key))
    }

    private func record(_ call: Call) async {
        calls.append(call)
        guard holds.remove(call) != nil else { return }
        let gate = XCTestExpectation(description: "Release \(call)")
        waiting[call] = gate
        let signal = cancellation[call]
        let result = await withTaskCancellationHandler {
            await XCTWaiter.fulfillment(of: [gate], timeout: 60)
        } onCancel: { signal?.fulfill() }
        waiting[call] = nil
        XCTAssertEqual(result, .completed, "Fixture never released \(call)")
    }

    private func check(_ call: Call) async throws {
        await record(call)
        try Task.checkCancellation()
        if let fault = faults.removeValue(forKey: call) { throw fault }
        if refusals.contains(call) { throw RemoteFileError.permissionDenied }
    }

    private func relative(_ path: String) throws -> String {
        if path.utf8.elementsEqual(root.utf8) { return "" }
        let prefix = root + "/"
        guard path.utf8.starts(with: prefix.utf8), OfflineFolderPin.validPath(path) else {
            XCTFail("Out-of-tree request: \(path)")
            throw RemoteFileError.invalidPath
        }
        return String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    }

    func prepare(_ job: FolderTransfer) async throws {
        XCTAssertTrue(job.remotePath.utf8.elementsEqual(("/srv/" + job.name).utf8))
        root = job.remotePath
        XCTAssertEqual(job.id.uuidString, locations.directory.lastPathComponent)
        XCTAssertNotNil(job.trusted)
        try await check(.prepare)
    }

    func list(_ path: String,
              receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        let key = try relative(path)
        try await check(.list(key))
        guard let listing = pages[key] else { throw RemoteFileError.notFound }
        for (index, page) in listing.enumerated() {
            try Task.checkCancellation()
            do { try await receive(page) }
            catch {
                // Hold the remaining READDIR replies and CLOSE even after cancellation.
                // The transport deadline can supersede the callback's outward error.
                guard holds.contains(.rejectedPage(key)) else { throw error }
                await record(.rejectedPage(key))
                throw RemoteFileError.timedOut
            }
            try await check(.delivered(key, index))
        }
    }

    func create(_ path: String) async throws {
        let key = try relative(path)
        try await check(.create(key))
        if !key.isEmpty { try requireParent(of: path) }
        guard directories.insert(key).inserted else { throw RemoteUploadError.destinationExists(key) }
    }

    func establish(_ path: String, id: UUID) async throws {
        let key = try relative(path)
        try await check(.establish(key))
        guard directories.contains(key), markers[key] == nil else { throw RemoteUploadError.destinationExists(key) }
        markers[key] = id
        try await check(.established(key))
    }

    func confirm(_ path: String, id: UUID) async throws -> Bool {
        let key = try relative(path)
        try await check(.confirm(key))
        return directories.contains(key) && markers[key] == id
    }

    func release(_ path: String, id: UUID) async throws {
        let key = try relative(path)
        try await check(.release(key))
        guard let marker = markers[key] else { return }
        guard marker == id else {
            XCTFail("Tried to remove another directory's marker")
            throw RemoteFileError.permissionDenied
        }
        markers[key] = nil
        // Cancellation here models a successful RMDIR whose reply was lost.
        try await check(.released(key))
    }

    func details(_ path: String) async throws -> TransferSourceVersion {
        let key = try relative(path)
        defer { sizeReplies += 1 }
        try await check(.details(key))
        if let override = sizeOverrides[key] { return try override.get() }
        guard let data = files[key] else { throw RemoteFileError.notFound }
        return TransferSourceVersion(size: UInt64(data.count), modifiedAt: reportedDate(key))
    }

    /// What the server reports beside the bytes, even if the listing left it out.
    private func reportedDate(_ key: String) -> Date? { dates[key] ?? memberDate }

    private func requireParent(of path: String) throws {
        let parent = try relative(RemotePath.parent(of: path))
        guard directories.contains(parent), markers[parent] != nil else {
            XCTFail("No confirmed parent for \(path)")
            throw RemoteFileError.notFound
        }
    }

    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             attempt: FolderDownloadAttempt?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let key = try relative(path)
        reads.append(Read(path: key, destination: url, size: size, date: date, limit: limit, resume: resume))
        try await check(.get(key))
        guard let data = files[key] else { throw RemoteFileError.notFound }
        guard url.deletingLastPathComponent().standardizedFileURL.path == locations.partials.standardizedFileURL.path,
              UUID(uuidString: url.lastPathComponent) != nil else {
            XCTFail("Download bypassed private partial storage")
            throw RemoteFileError.invalidPath
        }
        let count = UInt64(data.count)
        guard data.count <= limit else { throw RemoteFileError.tooLarge(limit) }
        guard size == nil || size == count, date == nil || date == reportedDate(key) else { throw RemoteFileError.invalidPath }
        if let resume { XCTAssertEqual(resume, RemoteFileVersion(size: count, modifiedAt: reportedDate(key))) }
        if FileManager.default.fileExists(atPath: url.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.referenceCount] as? NSNumber)?.intValue == 1 else { throw RemoteFileError.invalidPath }
            if resume != nil { XCTAssertTrue(data.starts(with: try Data(contentsOf: url))) }
        }
        if holds.contains(.partial(key)) {
            let prefix = Data(data.prefix(data.count / 2))
            try prefix.write(to: url, options: [.atomic, .protectedUnlessOpen])
            await progress(.init(receivedBytes: UInt64(prefix.count), totalBytes: count))
            await progress(.init(receivedBytes: .max, totalBytes: .max, isComplete: true))
            await progress(.init(receivedBytes: 0, totalBytes: count))
            try await check(.partial(key))
        }
        // Publication must upgrade the staging protection on iOS.
        try data.write(to: url, options: [.atomic, .protectedUnlessOpen])
        await progress(.init(receivedBytes: count, totalBytes: count, isComplete: true))
        try await check(.received(key))
        if changedDuringRead.remove(key) != nil { throw RemoteResourceError.changed }
        return listed(key, size: count, date: reportedDate(key))
    }

    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let key = try relative(path)
        writes.append(Write(path: key, source: url, id: id, version: version, resume: resume,
                            requiresExclusivePublication: attempt.requiresExclusivePublication))
        try await check(.put(key))
        try requireParent(of: path)
        guard url.standardizedFileURL.path == locations.payload.appendingPathComponent(key).standardizedFileURL.path,
              try LocalFileTransferSource.version(of: url) == version else { throw RemoteUploadError.sourceChanged }
        let data = try Data(contentsOf: url)
        guard uploaded[key] == nil else { throw RemoteUploadError.destinationExists(key) }
        try await attempt.beforeCreation()
        if let phase = interruptions.removeValue(forKey: key) {
            let refusal = SFTPMessage.Status(requestId: 1, errorCode: .permissionDenied, message: "denied", languageTag: "")
            attempt.requestingCreation()
            switch phase {
            case .openDenied, .deniedThenCancelled:
                try await attempt.creationFailed(refusal)
                if phase == .deniedThenCancelled { throw CancellationError() }
                throw RemoteUploadError.refused
            case .lostOpen:
                throw RemoteFileError.connectionEnded
            case .closeDenied:
                await progress(.init(receivedBytes: UInt64(data.count), totalBytes: version.size))
                try await check(.wrote(key))
                try await attempt.dataFailed(refusal)
                throw RemoteUploadError.refused
            case .writeDeniedThenCancelled:
                try await attempt.dataFailed(refusal)
                throw CancellationError()
            case .pipelinedWrite(let refused, let beforeDrain):
                try await interruptWrites(key, data: data, attempt: attempt, refused: refused, beforeDrain: beforeDrain)
                throw FolderTransferFailure.invalid
            case .refusedFinal, .refusedThenCancelled, .fallback:
                try await attempt.beforePublication()
                attempt.requestingPublication()
                try await attempt.publicationFailed(refusal)
                if phase == .refusedThenCancelled { throw CancellationError() }
                if phase == .fallback { try await check(.fallback(key)) }
                else { throw RemoteUploadError.refused }
            }
        }
        try await attempt.beforePublication()
        try Task.checkCancellation()
        if holds.contains(.beforeName(key)) { try await check(.beforeName(key)) }
        if lateConflicts.remove(key) != nil { throw RemoteUploadError.destinationExists(key) }
        attempt.requestingPublication()
        uploaded[key] = data
        if lostReplies.remove(key) != nil { throw RemoteFileError.connectionEnded }
        await progress(.init(receivedBytes: UInt64(data.count), totalBytes: version.size, isComplete: true))
        // A successful remote rename may be acknowledged after a stop request.
        await record(.published(key))
        return RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file,
                           size: UInt64(data.count), modifiedAt: version.modifiedAt)
    }

    private(set) var pendingWrite: (attempt: FolderUploadAttempt, firstClosed: LockedTestFlag)?

    /// The second status arrives before Pause closes the channel and fails
    /// the first request. Neither exit path ever awaits the second future.
    private func interruptWrites(_ key: String, data: Data, attempt: FolderUploadAttempt,
                                 refused: Bool, beforeDrain: Bool) async throws {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let first = loop.makePromise(of: Void.self), second = loop.makePromise(of: Void.self)
        let closed = LockedTestFlag(), answered = LockedTestFlag()
        let close: @Sendable () -> Void = {
            if closed.setOnce() { first.fail(SFTPError.connectionClosed) }
        }
        pendingWrite = (attempt, closed)
        defer {
            pendingWrite = nil
            close()
            if !answered.isSet { second.fail(SFTPError.connectionClosed) }
        }
        try await TransferIdleDeadline.run(idle: .seconds(15), clock: ContinuousClock(), close: close) { [self] activity in
            let writer = PipelinedWriter(sendWrite: { _, offset in (offset == 0 ? first : second).futureResult },
                                         offset: 0, total: UInt64(data.count), activity: activity,
                                         reportInterval: .zero, progress: { _ in })
            try await writer.send(attempt: attempt) { sink in
                try await sink(Data(data.prefix(1)))
                try await sink(Data(data.dropFirst()))
                _ = answered.setOnce()
                second.fail(SFTPMessage.Status(requestId: 2, errorCode: refused ? .permissionDenied : .connectionLost,
                                               message: "private server diagnostic", languageTag: ""))
                try await loop.submit { () }.get()
                XCTAssertEqual(attempt.receivedRefusal, refused)
                await self.record(.writesQueued(key))
                // The staged source checks cancellation after its last sink.
                // Otherwise finish() sees the first request's channel error.
                if beforeDrain { try Task.checkCancellation() }
            }
        }
        XCTFail("A failed WRITE cannot finish the transfer")
    }

    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult] {
        var results: [UUID: FolderPublicationResult] = [:]
        for member in members {
            let key = member.path
            try await check(.checking(key))
            let parent = RemotePath.components(of: key).dropLast().joined(separator: "/")
            guard let id = markers[parent], directories[Data(parent.utf8)] == id, directories[Data()] == markers[""]
            else { throw FolderTransferFailure.conflict }
            if let bytes = uploaded[key] {
                results[member.id] = try Data(contentsOf: locations.file(member)) == bytes ? .identical : .conflict
            } else { results[member.id] = .absent }
        }
        return results
    }

    func finish() async { await record(.finish) }
}

@MainActor
final class FolderTransferManagerTests: XCTestCase {
    private let profile = ConnectionProfile(name: "Folder", host: "folder.invalid", username: "café",
                                            identityID: UUID(), startingDirectory: "/srv")
    private let files = FileManager.default

    private func job(_ direction: FolderTransfer.Direction = .download) throws -> FolderTransfer {
        let key = try NIOSSHPublicKey(openSSHPublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl")
        return FolderTransfer(profile: profile, name: "Bundle", remotePath: remoteFolder, direction: direction,
                              trusted: ServerHostKeys(destination: try HostKeyDetails(publicKey: key)))
    }

    private func manager(_ directory: URL, willDelete: @escaping @Sendable (FolderLocal) async throws -> Void = { _ in }) throws
        -> FolderTransferManager {
        let manager = try FolderTransferManager(directory: directory, willDelete: willDelete)
        manager.availableBytes = { _ in Int64.max }
        manager.setForeground(true, sceneID: UUID())
        return manager
    }

    /// Used only for public admission checks, with the manager also in the background.
    /// All actual jobs in this suite use FolderServer via start(_:source:service:).
    private func unusedTransport() throws -> MultiHostFileService {
        let trust = try HostTrustStore(fileURL: temporaryURL())
        let metadata = try MetadataStore(fileURL: temporaryURL())
        let identities = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: nil)
        return MultiHostFileService {
            XCTFail("An invalid selection or changed route reached the transport factory")
            return SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadata)
        }
    }

    private func start(_ item: FolderTransfer, source: URL? = nil, in manager: FolderTransferManager,
                       service: FolderServer, review: FolderUploadReview? = nil) throws {
        try manager.start(item, source: source, service: service, review: review)
        // A thrown assertion must still unblock the fake and let the worker close its
        // journal before the earlier temporaryURL teardown removes its directory.
        addTeardownBlock { @MainActor in
            if let active = manager.activeID { manager.cancel(active) }
            await service.releaseAll()
            try await waitUntil("Folder worker still active during teardown", within: .seconds(15)) {
                manager.activeID == nil
            }
        }
    }

    private func waitFor(_ call: FolderServer.Call, on server: FolderServer, in manager: FolderTransferManager,
                         file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("Worker never reached \(call)", file: file, line: line) {
            if manager.activeID == nil { return true }
            return await server.isWaiting(call)
        }
        guard await server.isWaiting(call) else {
            XCTFail("Worker stopped before \(call): \(String(describing: manager.items.first?.message))", file: file, line: line)
            throw WaitTimedOut()
        }
    }

    private func drained(_ manager: FolderTransferManager, _ id: UUID,
                         file: StaticString = #filePath, line: UInt = #line) async throws -> FolderTransfer {
        try await waitUntil("Folder transfer did not drain", file: file, line: line) { manager.activeID == nil }
        let item = try XCTUnwrap(manager.items.first { $0.id == id }, file: file, line: line)
        XCTAssertNoThrow(try item.validate(), file: file, line: line)
        return item
    }

    private func remove(_ id: UUID, from manager: FolderTransferManager,
                        file: StaticString = #filePath, line: UInt = #line) async throws {
        try manager.remove(id)
        try await waitUntil("Private folder removal did not finish", file: file, line: line) {
            guard let row = manager.items.first(where: { $0.id == id }) else { return true }
            return row.state == .failed
        }
        XCTAssertFalse(manager.items.contains { $0.id == id }, file: file, line: line)
    }

    private func member(_ path: String, in locations: FolderLocal) throws -> FolderMember {
        // Only open the journal after the manager has relinquished its slot.
        let ledger = try FolderLedger(directory: locations.ledger, create: false)
        defer { try? ledger.close() }
        return try XCTUnwrap(ledger.member(path: path))
    }

    private func save(_ rows: [FolderTransfer], in directory: URL, revision: UInt64 = 1, beside: Bool = false) throws {
        let list = directory.appendingPathComponent(beside ? "folders.unsaved.json" : "folders.json")
        try JSONEncoder().encode(SavedQueue(revision: revision, items: rows)).write(to: list, options: [.atomic, .protected])
    }

    private func assertProtected(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let attributes = try files.attributesOfItem(atPath: url.path)
        #if os(iOS)
        let protection = attributes[.protectionKey] as? FileProtectionType
        if protection != nil || ProcessInfo.processInfo.environment["SIMULATOR_UDID"] == nil {
            XCTAssertEqual(protection, .complete, url.lastPathComponent, file: file, line: line)
        }
        #endif
        if attributes[.type] as? FileAttributeType == .typeDirectory {
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700, file: file, line: line)
        }
    }

    private func modificationTime(of url: URL) throws -> timespec {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_mtimespec
    }

    private func assertDated(_ url: URL, _ date: Date = memberDate, file: StaticString = #filePath, line: UInt = #line) throws {
        let time = try modificationTime(of: url)
        XCTAssertEqual(time.tv_sec, Int(date.timeIntervalSince1970), url.lastPathComponent, file: file, line: line)
        XCTAssertEqual(time.tv_nsec, 0, url.lastPathComponent, file: file, line: line)
    }

    // MARK: Modification dates

    func testADownloadedFileKeepsTheServersModificationDate() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, pages: ["": [[listed("sub", kind: .directory), listed("empty", size: 0)]],
                                                     "sub": [[listed("sub/old", size: 3)]]],
                                  files: ["empty": Data(), "sub/old": Data([1, 2, 3])])
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        let result = try await drained(queue, item.id)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        let root = try queue.completedURL(item.id)
        for (path, data) in [("empty", Data()), ("sub/old", Data([1, 2, 3]))] {
            let url = root.appendingPathComponent(path)
            try assertDated(url)
            XCTAssertEqual(try Data(contentsOf: url), data)
            XCTAssertEqual((try files.attributesOfItem(atPath: url.path)[.referenceCount] as? NSNumber)?.intValue, 1)
            try assertProtected(url)
        }
    }

    func testADateMissingFromTheListingComesFromTheRead() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, pages: ["": [[listed("a", size: 2, date: nil)]]], files: ["a": Data([1, 2])])
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        let result = try await drained(queue, item.id)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        let reads = await server.reads
        XCTAssertEqual(reads.count, 1)
        XCTAssertNil(reads.first?.date)
        try assertDated(queue.completedURL(item.id).appendingPathComponent("a"))
    }

    func testOnlyAnUnusableDateLeavesTheTimeTheFileWasSaved() async throws {
        let unusable: [String: Date?] = ["none": nil, "zero": Date(timeIntervalSince1970: 0),
                                         "ones": Date(timeIntervalSince1970: Double(UInt32.max))]
        let exact = ["first": Date(timeIntervalSince1970: 1), "after 2038": Date(timeIntervalSince1970: 2_200_000_000),
                     "last": Date(timeIntervalSince1970: Double(UInt32.max - 1))]
        let dates = unusable.merging(exact.mapValues { $0 }) { $1 }
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, pages: ["": [dates.map { listed($0.key, size: 1, date: $0.value) }]],
                                  files: dates.mapValues { _ in Data([7]) }, dates: dates)
        let queue = try manager(directory)
        let started = Int(Date().timeIntervalSince1970) - 1
        try start(item, in: queue, service: server)
        let result = try await drained(queue, item.id)
        let ended = Int(Date().timeIntervalSince1970) + 1
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        let root = try queue.completedURL(item.id)
        for name in unusable.keys {
            let time = try modificationTime(of: root.appendingPathComponent(name))
            XCTAssertTrue((started...ended).contains(time.tv_sec), "\(name): \(time.tv_sec)")
        }
        for (name, date) in exact { try assertDated(root.appendingPathComponent(name), date) }
    }

    func testAResumedDownloadGetsItsDateAndAZeroDateStillResumes() async throws {
        for date in [memberDate, Date(timeIntervalSince1970: 0)] {
            let directory = temporaryURL(), item = try job()
            let locations = FolderLocal(root: directory, job: item)
            let data = Data([1, 2, 3, 4])
            let server = FolderServer(locations, pages: ["": [[listed("a", size: 4, date: date)]]], files: ["a": data],
                                      dates: ["a": date], holding: [.partial("a")])
            let queue = try manager(directory)
            try start(item, in: queue, service: server)
            try await waitFor(.partial("a"), on: server, in: queue)
            queue.pause(item.id)
            await server.unblock(.partial("a"))
            let paused = try await drained(queue, item.id)
            XCTAssertEqual(paused.state, .paused)
            let started = Int(Date().timeIntervalSince1970) - 1
            try start(paused, in: queue, service: server)
            let result = try await drained(queue, item.id)
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            let reads = await server.reads
            XCTAssertEqual(reads.count, 2)
            XCTAssertEqual(reads.last?.resume, RemoteFileVersion(size: 4, modifiedAt: date))
            let final = try queue.completedURL(item.id).appendingPathComponent("a")
            XCTAssertEqual(try Data(contentsOf: final), data)
            if date == memberDate { try assertDated(final) }
            else { XCTAssertGreaterThanOrEqual(try modificationTime(of: final).tv_sec, started) }
        }
    }

    func testAFullPartialThatWasNeverLinkedIsPublishedWithItsDate() async throws {
        let directory = try temporaryFolder()
        let (checkpoint, locations) = try downloadCheckpoint(in: directory)
        var item = checkpoint
        item.completedFiles = 0
        item.bytes = 0
        try editLedger(locations, "UPDATE members SET state='started', bytes='0' WHERE path='file'")
        let file = try member("file", in: locations)
        try files.removeItem(at: locations.file(file))
        try assertDated(locations.partial(file))
        let server = FolderServer(locations, files: ["file": Data([1, 2, 3])])
        let (queue, result) = try await restart(item, in: directory, using: server)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        let reads = await server.reads
        XCTAssertEqual(reads.map(\.resume), [RemoteFileVersion(size: 3, modifiedAt: memberDate)])
        let final = try queue.completedURL(item.id).appendingPathComponent("file")
        XCTAssertEqual(try Data(contentsOf: final), Data([1, 2, 3]))
        try assertDated(final)
        XCTAssertFalse(files.fileExists(atPath: locations.partial(file).path))
    }

    #if os(macOS)
    func testAFileWhoseDateCannotBeSetHasNoFinalNameAndCanBeRetried() async throws {
        func chmod(_ arguments: String..., at url: URL) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/chmod")
            process.arguments = arguments + [url.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, pages: ["": [[listed("a", size: 2)]]], files: ["a": Data([1, 2])],
                                  holding: [.received("a")])
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        try await waitFor(.received("a"), on: server, in: queue)
        let reads = await server.reads
        let partial = try XCTUnwrap(reads.first?.destination)
        // This refuses the date, but not a hard link to the same file.
        try chmod("+a", "\(NSUserName()) deny writeattr", at: partial)
        await server.unblock(.received("a"))
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 0)
        XCTAssertThrowsError(try queue.completedURL(item.id))
        let file = try member("a", in: locations)
        XCTAssertEqual(file.state, .failed)
        XCTAssertFalse(files.fileExists(atPath: locations.file(file).path))
        XCTAssertEqual(try Data(contentsOf: partial), Data([1, 2]))

        try chmod("-N", at: partial)
        try start(failed, in: queue, service: server)
        let result = try await drained(queue, item.id)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        let final = try queue.completedURL(item.id).appendingPathComponent("a")
        XCTAssertEqual(try Data(contentsOf: final), Data([1, 2]))
        try assertDated(final)
    }
    #endif

    // MARK: Foreground ownership and stopping

    func testOnlyTheLastSceneInterruptsAndNeitherWindowCanReuseTheSlotUntilDrained() async throws {
        let directory = temporaryURL(), item = try job()
        let first = try FolderTransferManager.shared(directory: directory)
        let second = try FolderTransferManager.shared(directory: directory.appendingPathComponent("."))
        XCTAssertTrue(first === second)
        let server = FolderServer(FolderLocal(root: directory, job: item), pages: ["": []], holding: [.list(""), .finish])
        XCTAssertThrowsError(try first.start(item, source: nil, service: server))
        XCTAssertTrue(first.items.isEmpty)

        let a = UUID(), b = UUID()
        first.setForeground(true, sceneID: a)
        second.setForeground(true, sceneID: b)
        second.setForeground(true, sceneID: b)
        try start(item, in: first, service: server)
        try await waitFor(.list(""), on: server, in: first)
        first.removeScene(UUID())
        first.setForeground(false, sceneID: a)
        second.cancel(UUID())
        XCTAssertTrue(second.isForeground)
        XCTAssertEqual(second.items.first?.state, .running)
        XCTAssertThrowsError(try second.start(job(), source: nil, service: server))
        second.removeScene(b)
        XCTAssertFalse(first.isForeground)
        XCTAssertEqual(first.items.first?.state, .interrupted)
        XCTAssertEqual(first.activeID, item.id)
        XCTAssertThrowsError(try first.remove(item.id))
        first.setForeground(true, sceneID: a)
        await server.unblock(.list(""))
        try await waitFor(.finish, on: server, in: first)
        XCTAssertEqual(first.activeID, item.id)
        XCTAssertThrowsError(try first.start(XCTUnwrap(first.items.first), source: nil, service: server))
        XCTAssertThrowsError(try first.remove(item.id))
        await server.unblock(.finish)
        let interrupted = try await drained(first, item.id)
        XCTAssertEqual(interrupted.state, .interrupted)
        XCTAssertTrue(interrupted.canRetry)
        let calls = await server.calls
        XCTAssertEqual(calls, [.prepare, .list(""), .finish])
        XCTAssertEqual(try FolderTransferManager(directory: directory).items, [interrupted])
        try await remove(item.id, from: second)
        XCTAssertTrue(first.items.isEmpty)
        XCTAssertTrue(try FolderTransferManager(directory: directory).items.isEmpty)
    }

    func testDisconnectWaitsForTheServiceAndKeepsItsReasonThroughALaterStop() async throws {
        let directory = temporaryURL(), item = try job()
        let queue = try manager(directory)
        let server = FolderServer(FolderLocal(root: directory, job: item), holding: [.list(""), .finish])
        try start(item, in: queue, service: server)
        try await waitFor(.list(""), on: server, in: queue)
        var returned = false
        Task {
            await queue.interrupt(reason: "Connection edited")
            returned = true
        }
        try await waitUntil { queue.items.first?.state == .interrupted }
        queue.cancel(item.id)
        await server.unblock(.list(""))
        try await waitFor(.finish, on: server, in: queue)
        XCTAssertFalse(returned)
        XCTAssertEqual(queue.activeID, item.id)
        XCTAssertThrowsError(try queue.completedURL(item.id))
        await server.unblock(.finish)
        try await waitUntil("Disconnect never returned") { returned }
        XCTAssertNil(queue.activeID)
        let saved = try XCTUnwrap(FolderTransferManager(directory: directory).items.first)
        XCTAssertEqual(saved.state, .interrupted)
        XCTAssertEqual(saved.message, "Connection edited")
        XCTAssertTrue(saved.canRetry)
    }

    func testCancellingBeforeCaptureAndRejectingACaptureNeverCreateARemoteRoot() async throws {
        for cancel in [true, false] {
            let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
            let original = source.appendingPathComponent(cancel ? "a" : UploadRequest.reservedPrefix + "reserved")
            try Data([7, 9]).write(to: original)
            let locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, holding: cancel ? [.prepare] : [])
            let queue = try manager(directory)
            try start(item, source: source, in: queue, service: server)
            if cancel {
                try await waitFor(.prepare, on: server, in: queue)
                queue.cancel(item.id)
                XCTAssertEqual(queue.activeID, item.id)
                XCTAssertThrowsError(try queue.remove(item.id))
                await server.unblock(.prepare)
            }
            let stopped = try await drained(queue, item.id)
            XCTAssertEqual(stopped.state, cancel ? .cancelled : .failed)
            XCTAssertFalse(stopped.canRetry)
            XCTAssertNotNil(stopped.message)
            XCTAssertEqual(stopped.reservation, 0, "No capture remains to consume the library's entire quota")
            XCTAssertThrowsError(try queue.start(stopped, source: nil, service: server))
            XCTAssertFalse(files.fileExists(atPath: locations.payload.path))
            XCTAssertEqual(try Data(contentsOf: original), Data([7, 9]))
            XCTAssertEqual(queue.changes(on: profile.id, in: "/srv"), 0)
            let calls = await server.calls
            XCTAssertEqual(calls, [.prepare, .finish])
            let restored = try FolderTransferManager(directory: directory)
            XCTAssertEqual(restored.items, [stopped])
            try await remove(item.id, from: restored)
            XCTAssertEqual(try Data(contentsOf: original), Data([7, 9]))
        }
    }

    // MARK: Download discovery, progress and publication

    func testPauseBeforePublicationResumesOnlyTheRecordedPartialWithItsListedVersion() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let data = Data([0, 3, 1, 4, 0, 9])
        let server = FolderServer(locations, pages: ["": [[listed("a", size: 6)]]], files: ["a": data],
                                  holding: [.partial("a")])
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        try await waitFor(.partial("a"), on: server, in: queue)
        let before = await server.reads
        let original = try XCTUnwrap(before.first)
        XCTAssertNil(original.resume)
        XCTAssertEqual(original.size, 6)
        XCTAssertEqual(original.date, memberDate)
        XCTAssertEqual(try Data(contentsOf: original.destination), Data(data.prefix(3)))
        queue.pause(item.id)
        XCTAssertThrowsError(try queue.completedURL(item.id))
        XCTAssertThrowsError(try queue.remove(item.id))
        await server.unblock(.partial("a"))
        let paused = try await drained(queue, item.id)
        XCTAssertEqual(paused.state, .paused)
        XCTAssertTrue(paused.canRetry)
        XCTAssertEqual(paused.completedFiles, 0)
        XCTAssertEqual(paused.bytes, 0)
        let pending = try member("a", in: locations)
        XCTAssertEqual(locations.partial(pending), original.destination)
        XCTAssertEqual(try Data(contentsOf: original.destination), Data(data.prefix(3)))
        XCTAssertFalse(files.fileExists(atPath: locations.file(pending).path))

        let restored = try FolderTransferManager(directory: directory)
        XCTAssertNil(restored.activeID)
        XCTAssertEqual(restored.items, [paused])
        XCTAssertThrowsError(try restored.start(paused, source: nil, service: server))
        restored.availableBytes = { _ in Int64.max }
        restored.setForeground(true, sceneID: UUID())
        XCTAssertNil(restored.activeID)
        try start(paused, in: restored, service: server)
        let finished = try await drained(restored, item.id)
        XCTAssertEqual(finished.state, .completed, finished.message ?? "")
        XCTAssertEqual(finished.completedFiles, 1)
        XCTAssertEqual(finished.bytes, 6)
        let reads = await server.reads
        XCTAssertEqual(reads.count, 2)
        XCTAssertEqual(reads.last?.destination, original.destination)
        XCTAssertEqual(reads.last?.resume, RemoteFileVersion(size: 6, modifiedAt: memberDate))
        XCTAssertEqual(try member("a", in: locations).id, pending.id)
        XCTAssertEqual(try Data(contentsOf: restored.completedURL(item.id).appendingPathComponent("a")), data)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: locations.partials.path), [])
    }

    func testFirstCommitCountsTheOtherFilesValidProgressOnlyOnce() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, pages: ["": [[listed("large", size: 6), listed("small", size: 2)]]],
                                  files: ["large": Data([1, 2, 3, 4, 5, 6]), "small": Data([8, 9])],
                                  holding: [.partial("large"), .get("small")])
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        try await waitFor(.partial("large"), on: server, in: queue)
        try await waitFor(.get("small"), on: server, in: queue)
        await server.unblock(.get("small"))
        try await waitUntil("Waiting for the first committed file") {
            queue.items.first?.completedFiles == 1 || queue.activeID == nil
        }
        let live = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(live.state, .running)
        XCTAssertEqual(live.completedFiles, 1)
        XCTAssertEqual(live.totalBytes, 8)
        // The held file reported 3, then UInt64.max as a bogus completion, then 0.
        XCTAssertEqual(live.bytes, 5, "Two committed bytes plus three valid in-flight bytes")
        XCTAssertThrowsError(try queue.completedURL(item.id))
        await server.unblock(.partial("large"))
        let complete = try await drained(queue, item.id)
        XCTAssertEqual(complete.state, .completed, complete.message ?? "")
        XCTAssertEqual(complete.completedFiles, 2)
        XCTAssertEqual(complete.bytes, 8)
        XCTAssertEqual(complete.totalBytes, 8)
        let calls = await server.calls
        XCTAssertFalse(calls.contains(.details("large")))
        XCTAssertFalse(calls.contains(.details("small")))
    }

    func testAChangedFileAfterTheLastPacketDiscardsThePartialAndItsResumeVersion() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, pages: ["": [[listed("changed", size: 3)]]],
                                  files: ["changed": Data([4, 2, 1])], changedDuringRead: ["changed"])
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 0)
        let rejected = try member("changed", in: locations)
        XCTAssertEqual(rejected.state, .failed)
        XCTAssertEqual(rejected.problem, "This file changed on the server after the folder was listed. If Retry doesn’t work, start a new folder transfer to get the current version.")
        XCTAssertNil(rejected.versionSize)
        XCTAssertNil(rejected.versionDate)
        XCTAssertFalse(files.fileExists(atPath: locations.partial(rejected).path))
        XCTAssertFalse(files.fileExists(atPath: locations.file(rejected).path))
        let restored = try manager(directory)
        try start(failed, in: restored, service: server)
        let complete = try await drained(restored, item.id)
        XCTAssertEqual(complete.state, .completed, complete.message ?? "")
        let reads = await server.reads
        XCTAssertEqual(reads.count, 2)
        XCTAssertNil(reads.last?.resume)
        XCTAssertEqual(try Data(contentsOf: locations.file(rejected)), Data([4, 2, 1]))
    }

    func testInterruptedListingKeepsTheFirstCommitAndReconcilesItBeforeExport() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let early = listed(".first", size: 3), late = listed("sub/last", size: 2)
        let link = RemoteEntry(name: "alias", path: remoteFolder + "/alias", kind: .symlink, link: .target(early))
        let pages = [[early, link], [listed("sub", kind: .directory), listed("pipe", kind: .other)]]
        let queue = try manager(directory)
        let first = FolderServer(locations, pages: ["": pages], files: [".first": Data([1, 2, 3])],
                                 holding: [.delivered("", 0)])
        try start(item, in: queue, service: first)
        try await waitFor(.delivered("", 0), on: first, in: queue)
        try await waitUntil("First file must commit before the next page is returned") {
            queue.items.first?.completedFiles == 1 || queue.activeID == nil
        }
        let live = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(live.state, .running)
        XCTAssertFalse(live.discoveryComplete)
        XCTAssertEqual(live.files, 1)
        XCTAssertEqual(live.completedFiles, 1)
        XCTAssertEqual(live.bytes, 3)
        XCTAssertEqual(live.totalBytes, 3)
        XCTAssertThrowsError(try queue.completedURL(item.id))
        queue.cancel(item.id)
        await first.unblock(.delivered("", 0))
        let cancelled = try await drained(queue, item.id)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertTrue(cancelled.canRetry)
        XCTAssertFalse(cancelled.discoveryComplete)
        let committed = try member(".first", in: locations)
        XCTAssertEqual(committed.state, .complete)
        XCTAssertEqual(try member("", in: locations).state, .started)
        let firstCalls = await first.calls
        XCTAssertFalse(firstCalls.contains(.delivered("", 1)))

        let restored = try manager(directory)
        XCTAssertEqual(restored.items, [cancelled])
        let second = FolderServer(locations, pages: ["": pages, "sub": [[late, listed("sub/empty", kind: .directory)]],
                                                     "sub/empty": []], files: ["sub/last": Data([4, 5])])
        try start(cancelled, in: restored, service: second)
        let complete = try await drained(restored, item.id)
        XCTAssertEqual(complete.state, .completed, complete.message ?? "")
        XCTAssertTrue(complete.discoveryComplete)
        XCTAssertEqual(complete.skipped, 2, "A replayed link is counted once")
        XCTAssertEqual(complete.files, 2)
        XCTAssertEqual(complete.completedFiles, 2)
        XCTAssertEqual(complete.bytes, 5)
        XCTAssertEqual(complete.totalBytes, 5)
        XCTAssertEqual(complete.reservation, 5)
        XCTAssertFalse(complete.canRetry)
        let reads = await second.reads
        XCTAssertEqual(reads.map(\.path), ["sub/last"])
        XCTAssertEqual(try member(".first", in: locations).id, committed.id)
        let exported = try restored.completedURL(item.id)
        XCTAssertEqual(exported, locations.payload)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: exported.path).sorted(), [".first", "sub"])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: exported.appendingPathComponent("sub/empty").path), [])
        XCTAssertEqual(try Data(contentsOf: exported.appendingPathComponent(".first")), Data([1, 2, 3]))
        XCTAssertEqual(try Data(contentsOf: exported.appendingPathComponent("sub/last")), Data([4, 5]))
        for url in [locations.directory, locations.contents, locations.partials, exported,
                    exported.appendingPathComponent(".first"), exported.appendingPathComponent("sub"),
                    exported.appendingPathComponent("sub/empty"), exported.appendingPathComponent("sub/last")] {
            try assertProtected(url)
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: locations.partials.path), [])
        XCTAssertEqual(restored.changes(on: profile.id, in: "/srv"), 0)
        XCTAssertThrowsError(try restored.start(complete, source: nil, service: second))
        let reopened = try FolderTransferManager(directory: directory)
        XCTAssertEqual(try reopened.completedURL(item.id), exported)
        try await remove(item.id, from: reopened)
        XCTAssertFalse(files.fileExists(atPath: locations.directory.path))
        XCTAssertThrowsError(try reopened.completedURL(item.id))
    }

    func testAChangedOrMissingMemberOfAnInterruptedListingCannotSealTheFolder() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let original = listed("kept", size: 1)
        let server = FolderServer(locations, pages: ["": [[original]]], files: ["kept": Data([3])],
                                  holding: [.delivered("", 0)])
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        try await waitFor(.delivered("", 0), on: server, in: queue)
        try await waitUntil { queue.items.first?.completedFiles == 1 || queue.activeID == nil }
        queue.pause(item.id)
        await server.unblock(.delivered("", 0))
        let paused = try await drained(queue, item.id)
        XCTAssertEqual(paused.state, .paused)
        let kept = try member("kept", in: locations)
        let replays: [[RemoteEntry]] = [[], [listed("kept", size: 1, date: memberDate.addingTimeInterval(1))]]
        for replay in replays {
            let restored = try manager(directory)
            let retry = FolderServer(locations, pages: ["": [replay]])
            try start(XCTUnwrap(restored.items.first), in: restored, service: retry)
            let failed = try await drained(restored, item.id)
            XCTAssertEqual(failed.state, .failed)
            XCTAssertFalse(failed.discoveryComplete)
            XCTAssertThrowsError(try restored.completedURL(item.id))
            XCTAssertEqual(try member("kept", in: locations).id, kept.id)
            XCTAssertEqual(try Data(contentsOf: locations.file(kept)), Data([3]))
            let reads = await retry.reads
            XCTAssertTrue(reads.isEmpty)
        }
    }

    /// The transport drops whatever follows a rejected page, so a contradiction of one
    /// partial leaves its siblings unproven too.
    func testAChangedRelistingRevokesEveryPartialInThatFolder() async throws {
        let later = memberDate.addingTimeInterval(1), both: Set = ["a", "b"]
        try await checkRelisting([[listed("a", size: 7), listed("b", size: 6)]], revoking: both)
        try await checkRelisting([[listed("a", size: 6, date: later), listed("b", size: 6, date: later)]], revoking: both)
        try await checkRelisting([[listed("a", kind: .directory), listed("b", size: 6)]], revoking: both)
    }

    func testAPageDroppedBehindARejectedOneStillRevokesItsPartials() async throws {
        try await checkRelisting([[listed("a", size: 7)], [listed("b", size: 7)]], revoking: ["a", "b"])
    }

    func testAMissingFileRevokesEveryPartialInThatFolder() async throws {
        try await checkRelisting([[listed("a", size: 6)]], revoking: ["a", "b"])
    }

    /// A link is skipped rather than rejected, but it leaves the listing one file short.
    func testARelistedLinkRevokesEveryPartialInThatFolder() async throws {
        try await checkRelisting([[listed("a", kind: .symlink), listed("b", size: 6)]], revoking: ["a", "b"])
    }

    func testAnUnchangedRelistingKeepsEveryPartialResumable() async throws {
        try await checkRelisting([[listed("a", size: 6), listed("b", size: 6)]], revoking: [])
    }

    func testAChangedRelistingDiscardsThePartialWhenTheJournalCannotRecordIt() async throws {
        try await checkRelisting([[listed("a", size: 6, date: memberDate.addingTimeInterval(1)), listed("b", size: 6)]],
                                 revoking: ["a", "b"], busy: true)
        try await checkRelisting([[listed("a", size: 7)], [listed("b", size: 7)]], revoking: ["a", "b"], busy: true)
    }

    /// The denied GETs send no FSTAT, so only the second listing can contradict a saved partial.
    /// The server then restores the first size and date before the last Retry.
    private func checkRelisting(_ replay: [[RemoteEntry]], revoking stale: Set<String>, busy: Bool = false) async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let original = Data([1, 2, 3, 4, 5, 6]), rewritten = Data([9, 8, 7, 4, 5, 6])
        let paused = try await pausedPartials(["a", "b"], data: original, of: item, in: directory)

        let middle = FolderServer(locations, pages: ["": replay], holding: busy ? [.list(""), .get("a"), .get("b")] : [],
                                  refusing: [.get("a"), .get("b")])
        let second = try manager(directory)
        try start(paused, in: second, service: middle)
        var reader: OpaquePointer?
        defer { if let reader { sqlite3_close(reader) } }
        if busy {
            // Both refusals must be saved before the lock. The worker asks for the
            // listing after the first and reports at most every 100 ms.
            for (index, name) in ["a", "b"].enumerated() {
                try await waitFor(.get(name), on: middle, in: second)
                try await Task.sleep(for: .milliseconds(150))
                await middle.unblock(.get(name))
                try await waitUntil("the saved refusal of \(name)") { second.items.first?.failed == index + 1 }
            }
            try await waitFor(.list(""), on: middle, in: second)
            let database = locations.ledger.appendingPathComponent("members.sqlite")
            XCTAssertEqual(sqlite3_open_v2(database.path, &reader, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(reader, "PRAGMA query_only=ON; BEGIN; SELECT * FROM members", nil, nil, nil), SQLITE_OK)
            await middle.unblock(.list(""))
        }
        let failed = try await drained(second, item.id)
        if let held = reader {
            XCTAssertEqual(sqlite3_close(held), SQLITE_OK)
            reader = nil
        }
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 0)
        XCTAssertTrue(failed.canRetry)
        if !stale.isEmpty {
            let reason = busy ? FolderLedger.Failure.database(SQLITE_BUSY) : .conflict
            XCTAssertEqual(failed.message, reason.errorDescription)
        }
        for name in ["a", "b"] {
            let saved = try member(name, in: locations), revoked = stale.contains(name)
            XCTAssertEqual(saved.state, .failed)
            XCTAssertEqual(saved.problem, RemoteFileError.permissionDenied.localizedDescription)
            XCTAssertEqual(saved.versionSize, revoked && !busy ? nil : 6, name)
            XCTAssertEqual(saved.versionDate, revoked && !busy ? nil : memberDate, name)
            XCTAssertEqual(files.fileExists(atPath: locations.partial(saved).path), !revoked, name)
        }

        let last = try manager(directory)
        let server = FolderServer(locations, pages: ["": [[listed("a", size: 6), listed("b", size: 6)]]],
                                  files: ["a": stale.contains("a") ? rewritten : original,
                                          "b": stale.contains("b") ? rewritten : original])
        try start(failed, in: last, service: server)
        let complete = try await drained(last, item.id)
        XCTAssertEqual(complete.state, .completed, complete.message ?? "")
        let reads = await server.reads
        XCTAssertEqual(reads.map(\.path).sorted(), ["a", "b"])
        if !busy {
            for read in reads { XCTAssertEqual(read.resume == nil, stale.contains(read.path), read.path) }
        }
        let output = try last.completedURL(item.id)
        for name in ["a", "b"] {
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(name)), stale.contains(name) ? rewritten : original)
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: locations.partials.path), [])
    }

    /// A skipped link does not end the walk. The GET already under way must not publish its
    /// resumed bytes, or put the revoked version back when it fails.
    func testARelistedLinkAlsoRevokesTheGETAlreadyUsingThatPartial() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let original = Data([1, 2, 3, 4, 5, 6]), rewritten = Data([9, 8, 7, 4, 5, 6])
        let paused = try await pausedPartials(["first", "a"], data: original, of: item, in: directory)

        let middle = FolderServer(locations, pages: ["": [[listed("first", size: 6), listed("a", kind: .symlink)]]],
                                  files: ["first": original, "a": original],
                                  holding: [.get("a"), .list(""), .delivered("", 0)])
        let second = try manager(directory)
        try start(paused, in: second, service: middle)
        try await waitFor(.get("a"), on: middle, in: second)
        try await waitFor(.list(""), on: middle, in: second)
        let checked = locations.payload.appendingPathComponent("first")
        try await waitUntil("a published sibling") { files.fileExists(atPath: checked.path) }
        await middle.unblock(.list(""))
        try await waitFor(.delivered("", 0), on: middle, in: second)
        // Let the next failure past the 100 ms limit on progress reports.
        try await Task.sleep(for: .milliseconds(150))
        await middle.unblock(.get("a"))
        let published = locations.payload.appendingPathComponent("a")
        try await waitUntil("The GET must fail while the walk is still open") {
            second.items.first?.failed == 1 || second.activeID == nil || files.fileExists(atPath: published.path)
        }
        await middle.unblock(.delivered("", 0))
        let failed = try await drained(second, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 1)
        let revoked = try member("a", in: locations)
        XCTAssertEqual(revoked.state, .failed)
        XCTAssertEqual(revoked.problem, FolderTransferWorker.changedSource)
        XCTAssertNil(revoked.versionSize)
        XCTAssertNil(revoked.versionDate)
        XCTAssertFalse(files.fileExists(atPath: published.path))

        let last = try manager(directory)
        let server = FolderServer(locations, pages: ["": [[listed("first", size: 6), listed("a", size: 6)]]],
                                  files: ["a": rewritten])
        try start(failed, in: last, service: server)
        let complete = try await drained(last, item.id)
        XCTAssertEqual(complete.state, .completed, complete.message ?? "")
        let reads = await server.reads
        XCTAssertEqual(reads.map(\.path), ["a"])
        XCTAssertNil(reads.first?.resume)
        XCTAssertEqual(try Data(contentsOf: last.completedURL(item.id).appendingPathComponent("a")), rewritten)
    }

    /// Pause with half of every file saved and the root listing still unsealed.
    private func pausedPartials(_ names: [String], data: Data, of item: FolderTransfer,
                                in directory: URL) async throws -> FolderTransfer {
        let locations = FolderLocal(root: directory, job: item)
        let partials = names.map { FolderServer.Call.partial($0) }
        let server = FolderServer(locations, pages: ["": [names.map { listed($0, size: UInt64(data.count)) }]],
                                  files: Dictionary(uniqueKeysWithValues: names.map { ($0, data) }),
                                  holding: Set(partials + [.delivered("", 0)]))
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        for call in partials + [.delivered("", 0)] { try await waitFor(call, on: server, in: queue) }
        queue.pause(item.id)
        await server.releaseAll()
        let paused = try await drained(queue, item.id)
        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(try member("", in: locations).state, .started)
        for name in names {
            let saved = try member(name, in: locations)
            XCTAssertEqual(saved.versionSize, UInt64(data.count))
            XCTAssertEqual(try Data(contentsOf: locations.partial(saved)), data.prefix(data.count / 2))
        }
        return paused
    }

    func testPermissionFailureLeavesSuccessfulSiblingsCommittedAndRetriesOnlyTheFailure() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let pages = ["": [[listed("denied", size: 1), listed("ok", size: 3), listed("empty", size: 0)]]]
        let server = FolderServer(locations, pages: pages, files: ["ok": Data([7, 8, 9]), "empty": Data()],
                                  refusing: [.get("denied")])
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.failed, 1)
        XCTAssertEqual(failed.files, 3)
        XCTAssertEqual(failed.completedFiles, 2)
        XCTAssertEqual(failed.bytes, 3)
        XCTAssertEqual(failed.totalBytes, 4)
        XCTAssertNotNil(failed.message)
        XCTAssertTrue(failed.canRetry)
        XCTAssertThrowsError(try queue.completedURL(item.id))
        let denied = try member("denied", in: locations)
        XCTAssertEqual(denied.state, .failed)
        XCTAssertNotNil(denied.problem)
        XCTAssertEqual(try member("ok", in: locations).state, .complete)
        XCTAssertEqual(try member("empty", in: locations).state, .complete)

        let restored = try manager(directory)
        let retry = FolderServer(locations, files: ["denied": Data([6])])
        try start(failed, in: restored, service: retry)
        let complete = try await drained(restored, item.id)
        XCTAssertEqual(complete.state, .completed, complete.message ?? "")
        XCTAssertEqual(complete.failed, 0)
        XCTAssertNil(complete.message)
        XCTAssertEqual(complete.completedFiles, 3)
        XCTAssertEqual(complete.bytes, 4)
        let calls = await retry.calls
        XCTAssertEqual(calls, [.prepare, .get("denied"), .received("denied"), .finish])
        XCTAssertEqual(try member("denied", in: locations).id, denied.id)
        let root = try restored.completedURL(item.id)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("ok")), Data([7, 8, 9]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("empty")), Data())
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("denied")), Data([6]))
    }

    func testPublicationRequiresTheOpenedDirectoryAndEveryAncestorFromTheJournal() async throws {
        for swapRoot in [false, true] {
            let directory = temporaryURL(), item = try job()
            let locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, pages: ["": [[listed("sub", kind: .directory)]],
                                                         "sub": [[listed("sub/value", size: 2)]]],
                                      files: ["sub/value": Data([1, 2])], holding: [.received("sub/value")])
            let queue = try manager(directory)
            try start(item, in: queue, service: server)
            try await waitFor(.received("sub/value"), on: server, in: queue)
            let sub = locations.payload.appendingPathComponent("sub", isDirectory: true)
            let parked = directory.appendingPathComponent("original", isDirectory: true)
            let target = swapRoot ? locations.payload : sub
            try files.moveItem(at: target, to: parked)
            try files.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            if swapRoot {
                // The same immediate parent under a different root is not enough.
                try files.moveItem(at: parked.appendingPathComponent("sub"), to: sub)
            }
            let sentinel = sub.appendingPathComponent("other")
            try Data([8, 9]).write(to: sentinel)
            await server.unblock(.received("sub/value"))
            let result = try await drained(queue, item.id)
            XCTAssertEqual(result.state, .failed)
            XCTAssertEqual(result.completedFiles, 0)
            XCTAssertThrowsError(try queue.completedURL(item.id))
            XCTAssertEqual(try files.contentsOfDirectory(atPath: sub.path), ["other"])
            XCTAssertEqual(try Data(contentsOf: sentinel), Data([8, 9]))
            let file = try member("sub/value", in: locations)
            XCTAssertEqual(try Data(contentsOf: locations.partial(file)), Data([1, 2]))
        }
    }

    func testPrivateAliasIsKeptIfItsParentChangedAfterPublication() throws {
        let directory = try temporaryFolder()
        let (_, locations) = try downloadCheckpoint(in: directory)
        let file = try member("file", in: locations)
        let store = try FolderLedger(directory: locations.ledger, create: false)
        let proof = try locations.downloadParent(of: file, in: store)
        try store.close()
        let parked = directory.appendingPathComponent("old")
        try files.moveItem(at: locations.payload, to: parked)
        try files.createDirectory(at: locations.payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try files.moveItem(at: parked.appendingPathComponent("file"), to: locations.file(file))
        // Both names are still links to the expected file. The parent itself changed.
        XCTAssertThrowsError(try locations.releasePartial(file, parent: proof))
        XCTAssertEqual(try inode(of: locations.partial(file)), try inode(of: locations.file(file)))
        XCTAssertEqual(try Data(contentsOf: locations.partial(file)), Data([1, 2, 3]))
    }

    func testPublicationNeitherOverwritesALateWinnerNorFollowsASwappedParent() async throws {
        for swapParent in [false, true] {
            let directory = temporaryURL(), item = try job(), outside = try temporaryFolder()
            let locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, pages: ["": [[listed("sub", kind: .directory)]],
                                                         "sub": [[listed("sub/value", size: 2)]]],
                                      files: ["sub/value": Data([1, 2])], holding: [.received("sub/value")])
            let queue = try manager(directory)
            try start(item, in: queue, service: server)
            try await waitFor(.received("sub/value"), on: server, in: queue)
            let parent = locations.payload.appendingPathComponent("sub")
            let sentinel = (swapParent ? outside : parent).appendingPathComponent("sentinel")
            try Data([8, 9]).write(to: sentinel)
            if swapParent {
                try files.removeItem(at: parent)
                try files.createSymbolicLink(at: parent, withDestinationURL: outside)
            } else {
                try Data([4, 5]).write(to: parent.appendingPathComponent("value"))
            }
            await server.unblock(.received("sub/value"))
            let failed = try await drained(queue, item.id)
            XCTAssertEqual(failed.state, .failed)
            XCTAssertEqual(failed.completedFiles, 0)
            XCTAssertThrowsError(try queue.completedURL(item.id))
            XCTAssertEqual(try Data(contentsOf: sentinel), Data([8, 9]))
            if swapParent {
                XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), ["sentinel"])
            } else {
                XCTAssertEqual(try Data(contentsOf: parent.appendingPathComponent("value")), Data([4, 5]))
            }
            try await remove(item.id, from: queue)
            if swapParent { XCTAssertEqual(try Data(contentsOf: sentinel), Data([8, 9])) }
        }
    }

    // MARK: Upload capture, ownership and recovery

    func testAnExistingRemoteRootIsNeverAdoptedEvenWhenItHasTheRequestedName() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let child = source.appendingPathComponent("child")
        try files.createDirectory(at: child, withIntermediateDirectories: false)
        try Data([6]).write(to: child.appendingPathComponent("file"))
        let server = FolderServer(FolderLocal(root: directory, job: item), existingDirectories: ["", "child"])
        let queue = try manager(directory)
        try start(item, source: source, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 0)
        XCTAssertThrowsError(try queue.completedURL(item.id))
        let calls = await server.calls
        XCTAssertEqual(calls, [.prepare, .create(""), .finish])
        let writes = await server.writes
        XCTAssertTrue(writes.isEmpty)
        try await remove(item.id, from: queue)
        XCTAssertEqual(try Data(contentsOf: child.appendingPathComponent("file")), Data([6]))
    }

    func testOnlyAnEstablishedMarkerCanRecoverAnUnacknowledgedDirectoryCreation() async throws {
        for established in [false, true] {
            let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
            let locations = FolderLocal(root: directory, job: item)
            try Data([9]).write(to: source.appendingPathComponent("file"))
            let server = FolderServer(locations, holding: established ? [.established("")] : [],
                                      refusing: established ? [] : [.establish("")])
            let queue = try manager(directory)
            try start(item, source: source, in: queue, service: server)
            if established {
                try await waitFor(.established(""), on: server, in: queue)
                queue.pause(item.id)
                await server.unblock(.established(""))
            }
            let stopped = try await drained(queue, item.id)
            XCTAssertEqual(stopped.state, established ? .paused : .failed)
            XCTAssertTrue(stopped.canRetry)
            XCTAssertEqual(stopped.completedFiles, 0)
            let original = try member("", in: locations)
            let markers = await server.markers, firstWrites = await server.writes
            XCTAssertEqual(markers[""], established ? original.id : nil)
            XCTAssertTrue(firstWrites.isEmpty)

            await server.allowRetry()
            let restored = try manager(directory)
            try start(stopped, in: restored, service: server)
            let result = try await drained(restored, item.id)
            let calls = await server.calls, uploaded = await server.uploaded
            XCTAssertTrue(calls.contains(.confirm("")))
            XCTAssertEqual(calls.filter { $0 == .establish("") }.count, 1)
            if established {
                XCTAssertEqual(result.state, .completed, result.message ?? "")
                XCTAssertEqual(calls.filter { $0 == .create("") }.count, 1)
                XCTAssertEqual(uploaded, ["file": Data([9])])
            } else {
                XCTAssertEqual(result.state, .failed)
                XCTAssertFalse(calls.contains(.put("file")))
                XCTAssertTrue(uploaded.isEmpty)
            }
        }
    }

    func testFailedUploadDirectoryBlocksOnlyItsSubtreeAndRetryUsesThePrivateCapture() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        let expected = ["ready/.hidden": Data([1, 2]), "blocked/child/nested": Data([3]), "later": Data([4, 5, 6])]
        for folder in ["ready/empty", "blocked/child"] {
            try files.createDirectory(at: source.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for (name, data) in expected {
            let url = source.appendingPathComponent(name)
            try data.write(to: url)
            try files.setAttributes([.modificationDate: memberDate], ofItemAtPath: url.path)
        }
        let outside = temporaryURL()
        try Data([0xff]).write(to: outside)
        try files.createSymbolicLink(at: source.appendingPathComponent("link"), withDestinationURL: outside)
        let server = FolderServer(locations, holding: [.create("")], refusing: [.create("blocked"), .put("later")])
        let queue = try manager(directory)
        try start(item, source: source, in: queue, service: server)
        try await waitFor(.create(""), on: server, in: queue)
        let prepared = try XCTUnwrap(queue.items.first)
        XCTAssertTrue(prepared.prepared)
        XCTAssertEqual(prepared.totalBytes, 6)
        XCTAssertEqual(prepared.reservation, 6)
        XCTAssertEqual(prepared.skipped, 1)
        XCTAssertEqual(prepared.files, 3)
        XCTAssertTrue(prepared.discoveryComplete)
        try assertProtected(locations.payload)
        for name in expected.keys { try assertProtected(locations.payload.appendingPathComponent(name)) }
        XCTAssertFalse(files.fileExists(atPath: locations.payload.appendingPathComponent("link").path))
        try files.removeItem(at: source)
        await server.unblock(.create(""))
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertTrue(failed.canRetry)
        XCTAssertEqual(failed.completedFiles, 1)
        XCTAssertEqual(failed.failed, 2)
        XCTAssertEqual(failed.bytes, 2)
        XCTAssertGreaterThan(queue.changes(on: profile.id, in: "/srv"), 0)
        XCTAssertEqual(queue.changes(on: UUID(), in: "/srv"), 0)
        let calls = await server.calls, sent = await server.uploaded
        XCTAssertTrue(calls.contains(.create("ready/empty")))
        XCTAssertFalse(calls.contains(.create("blocked/child")))
        XCTAssertFalse(calls.contains(.put("blocked/child/nested")))
        XCTAssertEqual(sent, ["ready/.hidden": Data([1, 2])])
        let failedWrite = try member("later", in: locations)
        XCTAssertEqual(failedWrite.state, .failed)
        XCTAssertEqual(try member("blocked", in: locations).state, .failed)
        XCTAssertEqual(try member("ready", in: locations).state, .complete)

        let restored = try manager(directory)
        XCTAssertEqual(restored.items, [failed])
        await server.allowRetry()
        try start(failed, in: restored, service: server)
        let completed = try await drained(restored, item.id)
        XCTAssertEqual(completed.state, .completed, completed.message ?? "")
        XCTAssertEqual(completed.bytes, 6)
        XCTAssertEqual(completed.completedFiles, 3)
        XCTAssertEqual(completed.skipped, 1)
        XCTAssertEqual(completed.failed, 0)
        XCTAssertThrowsError(try restored.completedURL(item.id))
        let allCalls = await server.calls, writes = await server.writes, uploaded = await server.uploaded
        XCTAssertEqual(allCalls.filter { $0 == .create("") }.count, 1)
        XCTAssertEqual(allCalls.filter { $0 == .create("ready") }.count, 1)
        XCTAssertEqual(allCalls.filter { $0 == .create("blocked") }.count, 2)
        XCTAssertEqual(allCalls.filter { $0 == .put("ready/.hidden") }.count, 1)
        let retried = writes.filter { $0.path == "later" }
        XCTAssertEqual(retried.map(\.id), [failedWrite.id, failedWrite.id])
        XCTAssertEqual(retried.map(\.resume), [false, true])
        for write in retried {
            XCTAssertEqual(write.source, locations.file(failedWrite))
            XCTAssertEqual(write.version, TransferSourceVersion(size: 3, modifiedAt: memberDate))
        }
        XCTAssertEqual(uploaded, expected)
        let markers = await server.markers
        XCTAssertTrue(markers.isEmpty)
        try await remove(item.id, from: restored)
        XCTAssertFalse(files.fileExists(atPath: locations.directory.path))
        XCTAssertEqual(try Data(contentsOf: outside), Data([0xff]))
        let retained = await server.uploaded
        XCTAssertEqual(retained, expected)
    }

    func testAStagedFileSwappedForASymlinkNeverReachesTheUploadService() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let original = source.appendingPathComponent("private"), outside = temporaryURL()
        try Data([1, 2]).write(to: original)
        try Data([8, 9]).write(to: outside)
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, holding: [.create("")])
        let queue = try manager(directory)
        try start(item, source: source, in: queue, service: server)
        try await waitFor(.create(""), on: server, in: queue)
        let staged = locations.payload.appendingPathComponent("private")
        try files.removeItem(at: staged)
        try files.createSymbolicLink(at: staged, withDestinationURL: outside)
        await server.unblock(.create(""))
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 0)
        let writes = await server.writes
        XCTAssertTrue(writes.isEmpty)
        try await remove(item.id, from: queue)
        XCTAssertEqual(try Data(contentsOf: outside), Data([8, 9]))
        XCTAssertEqual(try Data(contentsOf: original), Data([1, 2]))
    }

    func testCancellationWhileAwaitingAnUploadAcknowledgementKeepsTheRemoteWinner() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        try Data([2, 5]).write(to: source.appendingPathComponent("won"))
        try Data([7]).write(to: source.appendingPathComponent("pending"))
        let server = FolderServer(locations, holding: [.published("won"), .finish], refusing: [.put("pending")])
        let queue = try manager(directory)
        try start(item, source: source, in: queue, service: server)
        try await waitFor(.published("won"), on: server, in: queue)
        queue.cancel(item.id)
        await server.unblock(.published("won"))
        try await waitFor(.finish, on: server, in: queue)
        XCTAssertEqual(queue.activeID, item.id)
        XCTAssertThrowsError(try queue.remove(item.id))
        await server.unblock(.finish)
        let cancelled = try await drained(queue, item.id)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertTrue(cancelled.canRetry)
        XCTAssertEqual(cancelled.completedFiles, 1)
        XCTAssertEqual(cancelled.bytes, 2)
        XCTAssertEqual(try member("won", in: locations).state, .complete)
        await server.allowRetry()
        let restored = try manager(directory)
        try start(cancelled, in: restored, service: server)
        let completed = try await drained(restored, item.id)
        XCTAssertEqual(completed.state, .completed, completed.message ?? "")
        let calls = await server.calls, uploaded = await server.uploaded
        XCTAssertEqual(calls.filter { $0 == .put("won") }.count, 1)
        XCTAssertEqual(uploaded, ["won": Data([2, 5]), "pending": Data([7])])
    }

    func testAnUnacknowledgedPublicationIsNeverReplayedByOrdinaryRetry() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        let payload = Data([7, 2, 5])
        try payload.write(to: source.appendingPathComponent("lost"))
        let server = FolderServer(locations)
        await server.loseReply(for: "lost")
        let queue = try manager(directory)
        try start(item, source: source, in: queue, service: server)
        let interrupted = try await drained(queue, item.id)
        XCTAssertEqual(interrupted.state, .failed)
        XCTAssertEqual(interrupted.awaitingConfirmation, 1)
        XCTAssertEqual(interrupted.completedFiles, 0)
        XCTAssertEqual(try member("lost", in: locations).state, .publishing)
        let restored = try manager(directory)
        try start(interrupted, in: restored, service: server)
        let refused = try await drained(restored, item.id)
        XCTAssertEqual(refused.state, .failed)
        XCTAssertEqual(refused.message, FolderTransferFailure.publication.localizedDescription)
        XCTAssertEqual(refused.awaitingConfirmation, 1)
        XCTAssertEqual(refused.acceptedMatches, 0)
        XCTAssertEqual(try member("lost", in: locations).state, .publishing)
        let uploaded = await server.uploaded, writes = await server.writes
        XCTAssertEqual(uploaded, ["lost": payload])
        XCTAssertEqual(writes.count, 1)
        let review = try await restored.reviewUpload(item.id)
        XCTAssertEqual(review.jobID, item.id)
        XCTAssertEqual(review.entries.map(\.path), ["lost"])
        XCTAssertEqual(review.entries.first?.temporaryPath, UploadRequest.partialName(for: try XCTUnwrap(writes.first?.id)))
        XCTAssertEqual(review.maximumReadBytes, 8)
        try start(refused, in: restored, service: server, review: review)
        let accepted = try await drained(restored, item.id)
        XCTAssertEqual(accepted.state, .completed, accepted.message ?? "")
        XCTAssertEqual(accepted.awaitingConfirmation, 0)
        XCTAssertEqual(accepted.acceptedMatches, 1)
        XCTAssertEqual(accepted.completedFiles, 1)
        XCTAssertEqual(accepted.bytes, 3)
        XCTAssertEqual(try member("lost", in: locations).state, .confirmed)
        XCTAssertEqual(try manager(directory).items.first, accepted)
        let finalWrites = await server.writes
        XCTAssertEqual(finalWrites.count, 1)
    }

    func testConflictWithEqualSizeAndStaleConfirmationCannotAuthoriseAReplacement() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        let queue = try manager(directory), server = FolderServer(locations)
        let nested = source.appendingPathComponent("nested", isDirectory: true)
        try files.createDirectory(at: nested, withIntermediateDirectories: false)
        let key = "nested/café"
        try Data([1, 3]).write(to: source.appendingPathComponent(key))
        await server.loseReply(for: key)
        try start(item, source: source, in: queue, service: server)
        let interrupted = try await drained(queue, item.id)
        let old = try await queue.reviewUpload(item.id)
        let review = try await queue.reviewUpload(item.id)
        XCTAssertNotEqual(old.id, review.id)
        XCTAssertThrowsError(try start(interrupted, in: queue, service: server, review: old))
        XCTAssertEqual(review.entries.first?.temporaryPath,
                       "nested/" + UploadRequest.partialName(for: try XCTUnwrap(review.entries.first?.id)))
        await server.setRemote(Data([9, 8]), at: key)
        try start(interrupted, in: queue, service: server, review: review)
        let refused = try await drained(queue, item.id)
        XCTAssertEqual(refused.state, .failed)
        XCTAssertEqual(refused.acceptedMatches, 0)
        XCTAssertEqual(refused.awaitingConfirmation, 1)
        // The filesystem may have returned either normalisation. The review
        // and ledger must preserve the spelling actually sent to the server.
        let sent = await server.writes
        let captured = try XCTUnwrap(review.entries.first?.path)
        XCTAssertEqual(captured, key)
        XCTAssertTrue(captured.utf8.elementsEqual(try XCTUnwrap(sent.first?.path).utf8))
        XCTAssertEqual(try member(captured, in: locations).state, .publishing)
        let other = captured.utf8.elementsEqual(key.utf8) ? key.decomposedStringWithCanonicalMapping : key
        XCTAssertFalse(captured.utf8.elementsEqual(other.utf8))
        let ledger = try FolderLedger(directory: locations.ledger, create: false)
        XCTAssertNil(try ledger.member(path: other))
        try ledger.close()
        XCTAssertThrowsError(try start(refused, in: queue, service: server, review: review))
        let remote = await server.uploaded
        XCTAssertEqual(remote[key], Data([9, 8]))
        // The person explicitly moved the conflict aside. The next review can
        // permit an exclusive retry, with no old handle or resume offset.
        await server.setRemote(nil, at: key)
        let next = try await queue.reviewUpload(item.id)
        try start(refused, in: queue, service: server, review: next)
        let finished = try await drained(queue, item.id)
        XCTAssertEqual(finished.state, .completed, finished.message ?? "")
        XCTAssertEqual(finished.acceptedMatches, 0)
        let writes = await server.writes, final = await server.uploaded
        XCTAssertEqual(writes.map(\.resume), [false, false])
        XCTAssertEqual(writes.map(\.requiresExclusivePublication), [false, true])
        XCTAssertEqual(final[key], Data([1, 3]))
    }

    func testReviewedProgressCountsOnlyCommittedBytesUntilACloseRefusalDrains() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        let queue = try manager(directory)
        let server = FolderServer(locations, refusing: [.put("held"), .put("peer")])
        for key in ["lost", "held", "peer"] { try Data([1, 2]).write(to: source.appendingPathComponent(key)) }
        await server.loseReply(for: "lost")
        try start(item, source: source, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.awaitingConfirmation, 1)
        await server.allowRetry()
        await server.hold(.put("peer"))
        await server.hold(.wrote("held"))
        await server.interruptOnce("held", at: .closeDenied)
        let review = try await queue.reviewUpload(item.id)
        try start(failed, in: queue, service: server, review: review)
        try await waitFor(.wrote("held"), on: server, in: queue)
        try await waitFor(.put("peer"), on: server, in: queue)
        await server.unblock(.put("peer"))
        try await waitUntil { queue.items.first?.completedFiles == 2 || queue.activeID == nil }
        let running = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(running.state, .running)
        XCTAssertEqual(running.acceptedMatches, 1)
        XCTAssertEqual(running.awaitingConfirmation, 0)
        XCTAssertEqual(running.bytes, 4)
        XCTAssertEqual(running.totalBytes, 6)
        await server.unblock(.wrote("held"))
        let stopped = try await drained(queue, item.id)
        XCTAssertEqual(stopped.state, .failed)
        XCTAssertEqual(stopped.completedFiles, 2)
        XCTAssertEqual(stopped.bytes, 4)
        XCTAssertEqual(stopped.failed, 0)
        XCTAssertEqual(stopped.awaitingConfirmation, 1)
        let reopened = try manager(directory)
        XCTAssertEqual(reopened.items.first, stopped)
        let remaining = try await reopened.reviewUpload(item.id)
        XCTAssertEqual(remaining.entries.map(\.path), ["held"])
        XCTAssertEqual(remaining.entries.map(\.canAcceptFinal), [false])
    }

    func testFailedCompletionCommitPreservesReviewAndTheStorageErrorIncludingOnPause() async throws {
        for pause in [true, false] {
            let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
            let locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, holding: [.published("saved")])
            try Data([1, 2]).write(to: source.appendingPathComponent("saved"))
            let queue = try manager(directory)
            try start(item, source: source, in: queue, service: server)
            try await waitFor(.published("saved"), on: server, in: queue)

            // A reader that outlives the drain blocks COMMIT but allows
            // rollback. The last durable row is still a publication intent.
            var reader: OpaquePointer?
            defer { if let reader { sqlite3_close(reader) } }
            let database = locations.ledger.appendingPathComponent("members.sqlite")
            XCTAssertEqual(sqlite3_open_v2(database.path, &reader, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
            let query = "PRAGMA query_only=ON; BEGIN; SELECT * FROM members"
            XCTAssertEqual(sqlite3_exec(reader, query, nil, nil, nil), SQLITE_OK)
            if pause { queue.pause(item.id) }
            await server.unblock(.published("saved"))
            let stopped = try await drained(queue, item.id)
            XCTAssertEqual(sqlite3_close(reader), SQLITE_OK)
            reader = nil

            XCTAssertEqual(stopped.state, pause ? .paused : .failed)
            XCTAssertEqual(stopped.message, FolderLedger.Failure.database(SQLITE_BUSY).errorDescription)
            XCTAssertEqual(stopped.completedFiles, 0)
            XCTAssertEqual(stopped.bytes, 0)
            XCTAssertEqual(stopped.awaitingConfirmation, 1)
            XCTAssertTrue(stopped.canRetry)
            XCTAssertTrue(stopped.discoveryComplete)
            XCTAssertEqual(try member("saved", in: locations).state, .publishing)
            let reopened = try manager(directory)
            XCTAssertEqual(reopened.items.first, stopped)
            let review = try await reopened.reviewUpload(item.id)
            XCTAssertEqual(review.entries.map(\.path), ["saved"])
            XCTAssertEqual(review.entries.map(\.canAcceptFinal), [true])
            XCTAssertEqual(review.entries.count, reopened.items.first?.awaitingConfirmation)
        }
    }

    func testReviewRollbackRetainsTheSaveErrorAfterAConflictAndDuringPause() async throws {
        for pause in [false, true] {
            let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
            let locations = FolderLocal(root: directory, job: item)
            let queue = try manager(directory), server = FolderServer(locations)
            try Data([1, 2]).write(to: source.appendingPathComponent("lost"))
            await server.loseReply(for: "lost")
            try start(item, source: source, in: queue, service: server)
            let stopped = try await drained(queue, item.id)
            let review = try await queue.reviewUpload(item.id)
            XCTAssertEqual(review.entries.map(\.path), ["lost"])
            await server.setRemote(Data([3, 4]), at: "lost")
            await server.hold(.checking("lost"))
            await server.hold(.finish)
            try start(stopped, in: queue, service: server, review: review)
            try await waitFor(.checking("lost"), on: server, in: queue)

            // The conflict is observed but its journal change cannot commit.
            // Release the reader before the final snapshot and close succeed.
            var reader: OpaquePointer?
            defer { if let reader { sqlite3_close(reader) } }
            let db = locations.ledger.appendingPathComponent("members.sqlite")
            XCTAssertEqual(sqlite3_open_v2(db.path, &reader, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
            let query = "PRAGMA query_only=ON; BEGIN; SELECT * FROM members"
            XCTAssertEqual(sqlite3_exec(reader, query, nil, nil, nil), SQLITE_OK)
            await server.unblock(.checking("lost"))
            try await waitFor(.finish, on: server, in: queue)
            XCTAssertEqual(sqlite3_close(reader), SQLITE_OK)
            reader = nil
            if pause { queue.pause(item.id) }
            await server.unblock(.finish)
            let result = try await drained(queue, item.id)
            XCTAssertEqual(result.state, pause ? .paused : .failed)
            XCTAssertEqual(result.message, FolderLedger.Failure.database(SQLITE_BUSY).errorDescription)
            XCTAssertEqual(result.failed, stopped.failed)
            XCTAssertEqual(result.completedFiles, 0)
            XCTAssertEqual(result.awaitingConfirmation, 1)
            XCTAssertEqual(try member("lost", in: locations).state, .publishing)
            let reopened = try manager(directory)
            XCTAssertEqual(reopened.items.first, result)
            let pending = try await reopened.reviewUpload(item.id)
            XCTAssertEqual(pending.entries.map(\.path), ["lost"])
        }
    }

    func testAConflictCannotMaskTheFailureToSaveItsCorrection() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        let queue = try manager(directory), server = FolderServer(locations, holding: [.beforeName("taken")])
        try Data([1]).write(to: source.appendingPathComponent("taken"))
        await server.occupyBeforePublication("taken")
        try start(item, source: source, in: queue, service: server)
        try await waitFor(.beforeName("taken"), on: server, in: queue)
        var reader: OpaquePointer?
        defer { if let reader { sqlite3_close(reader) } }
        let database = locations.ledger.appendingPathComponent("members.sqlite")
        XCTAssertEqual(sqlite3_open_v2(database.path, &reader, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        let query = "PRAGMA query_only=ON; BEGIN; SELECT * FROM members"
        XCTAssertEqual(sqlite3_exec(reader, query, nil, nil, nil), SQLITE_OK)
        await server.unblock(.beforeName("taken"))
        let stopped = try await drained(queue, item.id)
        XCTAssertEqual(stopped.state, .failed)
        XCTAssertEqual(stopped.message, FolderLedger.Failure.database(SQLITE_BUSY).errorDescription)
        XCTAssertEqual(sqlite3_close(reader), SQLITE_OK)
        reader = nil
        XCTAssertEqual(try member("taken", in: locations).state, .publishing)
        XCTAssertEqual(stopped.awaitingConfirmation, 1)
        let reopened = try manager(directory)
        let review = try await reopened.reviewUpload(item.id)
        XCTAssertEqual(review.entries.map(\.path), ["taken"])
        XCTAssertEqual(review.entries.map(\.canAcceptFinal), [true])
    }

    func testCancellationCannotEraseANegativeCreationReceipt() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        let queue = try manager(directory), server = FolderServer(locations)
        try Data([4]).write(to: source.appendingPathComponent("denied"))
        await server.interruptOnce("denied", at: .deniedThenCancelled)
        try start(item, source: source, in: queue, service: server)
        let stopped = try await drained(queue, item.id)
        XCTAssertEqual(stopped.failed, 1)
        XCTAssertEqual(stopped.awaitingConfirmation, 0)
        let refused = try member("denied", in: locations)
        XCTAssertEqual(refused.state, .failed)
        XCTAssertNotNil(refused.problem)
        let reopened = try manager(directory)
        XCTAssertEqual(reopened.items.first?.failed, 1)
    }

    func testPauseRetainsAnOutOfOrderWriteRefusalBehindAClosedRequest() async throws {
        try await checkInterruptedWrites(beforeDrain: false)
    }

    func testPauseRetainsAWriteRefusalWhenTheSourceStopsBeforeDrain() async throws {
        try await checkInterruptedWrites(beforeDrain: true)
    }

    private func checkInterruptedWrites(beforeDrain: Bool) async throws {
        for refused in [true, false] {
            let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
            let locations = FolderLocal(root: directory, job: item)
            let queued = FolderServer.Call.writesQueued("sent")
            let queue = try manager(directory), server = FolderServer(locations, holding: [queued])
            let cancelled = expectation(description: "Pause reached the source with both writes submitted")
            await server.observeCancellation(queued, using: cancelled)
            try Data([1, 2]).write(to: source.appendingPathComponent("sent"))
            await server.interruptOnce("sent", at: .pipelinedWrite(refused: refused, beforeDrain: beforeDrain))
            try start(item, source: source, in: queue, service: server)
            try await waitFor(queued, on: server, in: queue)
            queue.pause(item.id)
            await fulfillment(of: [cancelled], timeout: 5)
            await server.unblock(queued)
            let stopped = try await drained(queue, item.id)
            let restored = try manager(directory)
            let reopened = try XCTUnwrap(restored.items.first)
            for snapshot in [stopped, reopened] {
                XCTAssertEqual(snapshot.state, .paused)
                XCTAssertEqual(snapshot.failed, 0)
                XCTAssertEqual(snapshot.awaitingConfirmation, 1)
                XCTAssertEqual(snapshot.completedFiles, 0)
                XCTAssertEqual(snapshot.bytes, 0)
            }
            let saved = try member("sent", in: locations)
            XCTAssertEqual(saved.state, .writing)
            XCTAssertEqual(saved.problem != nil, refused)
            XCTAssertFalse(saved.problem?.contains("private server diagnostic") == true)
            let review = try await restored.reviewUpload(item.id)
            XCTAssertEqual(review.entries.map(\.canAcceptFinal), [false])
            XCTAssertEqual(review.maximumReadBytes, 3)
        }
    }

    func testWriteRefusalReachesTheJournalWhileTheFirstReplyIsStillHeld() async throws {
        for refused in [true, false] {
            let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
            let locations = FolderLocal(root: directory, job: item)
            let queue = try manager(directory), server = FolderServer(locations)
            try Data([1, 2]).write(to: source.appendingPathComponent("sent"))
            await server.interruptOnce("sent", at: .pipelinedWrite(refused: refused, beforeDrain: false))
            try start(item, source: source, in: queue, service: server)
            // No source gate or stop request. The sender can enter finish(),
            // but WRITE 1 cannot complete until the channel is closed.
            try await waitUntil("the second WRITE status", within: .seconds(10)) {
                if queue.activeID == nil { return true }
                return await server.calls.contains(.writesQueued("sent"))
            }
            let pending = await server.pendingWrite
            let held = try XCTUnwrap(pending)
            // Observe only a save already started by the reply callback.
            let save = held.attempt.writeRefusalSave
            XCTAssertEqual(save != nil, refused)
            try await save?.value
            XCTAssertEqual(held.attempt.outcome, .temporary)
            XCTAssertFalse(held.firstClosed.isSet)

            // One file, no pending journal activity. Reopen a copy without
            // disturbing the live connection or triggering graceful drain.
            let snapshot = temporaryURL()
            try files.copyItem(at: locations.ledger, to: snapshot)
            let store = try FolderLedger(directory: snapshot, create: false)
            let row = try XCTUnwrap(store.member(path: "sent"))
            let totals = try store.totals()
            try store.close()
            XCTAssertEqual(row.state, .writing)
            XCTAssertEqual(row.problem, refused ? RemoteUploadError.refused.localizedDescription : nil)
            XCTAssertEqual(totals.failed, 0)
            XCTAssertEqual(totals.publishing, 1)
            XCTAssertEqual(totals.completedFiles, 0)
            XCTAssertEqual(totals.completedBytes, 0)
            XCTAssertFalse(held.firstClosed.isSet)
            XCTAssertEqual(queue.activeID, item.id)
            queue.pause(item.id)
            let stopped = try await drained(queue, item.id)
            XCTAssertEqual(stopped.state, .paused)
            XCTAssertEqual(stopped.failed, totals.failed)
        }
    }

    func testWriterKeepsTheAwaitedStatusAndRecordsMultipleRefusalsOnlyOnce() async throws {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let events = LockedList<FolderMember.State>()
        let attempt = FolderUploadAttempt(requiresExclusivePublication: false, rejected: { phase in
            XCTAssertFalse(loop.inEventLoop)
            events.add(phase)
        }, checkpoint: { _ in })
        try await attempt.beforeCreation()
        attempt.requestingCreation()
        let denied = SFTPMessage.Status(requestId: 1, errorCode: .permissionDenied, message: "denied", languageTag: "")
        let later = SFTPMessage.Status(requestId: 2, errorCode: .failure, message: "failed", languageTag: "")
        let first = loop.makePromise(of: Void.self)
        let writer = PipelinedWriter(sendWrite: { _, offset in
            if offset == 0 { return first.futureResult }
            return loop.makeFailedFuture(SFTPError.errorStatus(later))
        }, offset: 0, total: 2, activity: .ignored, reportInterval: .zero, progress: { _ in })
        do {
            try await writer.send(attempt: attempt) { sink in
                defer { first.fail(denied) }
                try await sink(Data([1]))
                try await sink(Data([2]))
                // The later request's refusal must be saved first without
                // changing the status thrown in the writer's request order.
                try await loop.submit { () }.get()
                let save = try XCTUnwrap(attempt.writeRefusalSave)
                try await save.value
                XCTAssertEqual(events.values, [.writing])
            }
            XCTFail("Neither WRITE was accepted")
        } catch let status as SFTPMessage.Status {
            XCTAssertEqual(status.requestId, 1)
            XCTAssertEqual(status.errorCode, .permissionDenied)
        }
        XCTAssertEqual(events.values, [.writing])
        let save = try XCTUnwrap(attempt.endWriteObservations())
        try await save.value
        XCTAssertEqual(events.values, [.writing])
        XCTAssertTrue(attempt.receivedRefusal)
        XCTAssertEqual(attempt.outcome, .temporary)
    }

    func testWriterDoesNotWaitForAnUnansweredWriteAndCanRecordItsDenialDuringClose() async throws {
        try await checkLateWriteRefusal(afterClose: false)
    }

    func testWriterCannotStartAJournalUpdateAfterCleanupHasEnded() async throws {
        try await checkLateWriteRefusal(afterClose: true)
    }

    private func checkLateWriteRefusal(afterClose: Bool) async throws {
        let loop = MultiThreadedEventLoopGroup.singleton.next(), events = LockedList<FolderMember.State>()
        let attempt = FolderUploadAttempt(requiresExclusivePublication: false, rejected: { phase in
            XCTAssertFalse(loop.inEventLoop)
            events.add(phase)
        }, checkpoint: { _ in })
        try await attempt.beforeCreation()
        attempt.requestingCreation()
        let reply = loop.makePromise(of: Void.self)
        let writer = PipelinedWriter(sendWrite: { _, _ in reply.futureResult }, offset: 0, total: 1, activity: .ignored,
                                     reportInterval: .zero, progress: { _ in })
        let finished = LockedTestFlag()
        let send = Task {
            defer { _ = finished.setOnce() }
            try await writer.send(attempt: attempt) { sink in
                try await sink(Data([1]))
                throw CancellationError()
            }
        }
        do {
            try await waitUntil("the aborted source to return without a WRITE reply", within: .seconds(5)) { finished.isSet }
        } catch {
            reply.fail(SFTPError.connectionClosed)
            send.cancel()
            throw error
        }
        XCTAssertFalse(attempt.receivedRefusal)
        XCTAssertTrue(events.values.isEmpty)
        if afterClose { XCTAssertNil(attempt.endWriteObservations()) }
        let denied = SFTPMessage.Status(requestId: 1, errorCode: .permissionDenied, message: "denied", languageTag: "")
        reply.fail(SFTPError.errorStatus(denied))
        try await loop.submit { () }.get()
        XCTAssertEqual(attempt.receivedRefusal, !afterClose)
        do {
            try await send.value
            XCTFail("A source cancellation must propagate")
        } catch is CancellationError {}
        let save = attempt.endWriteObservations()
        XCTAssertEqual(save != nil, !afterClose)
        try await save?.value
        XCTAssertEqual(events.values, afterClose ? [] : [.writing])
    }

    func testPendingFallbackRetainsTheNegativeReceiptWithoutReportingAFailedFile() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        let queue = try manager(directory)
        let server = FolderServer(locations, holding: [.fallback("waiting"), .put("sibling")])
        for name in ["waiting", "sibling"] { try Data([1, 2, 3]).write(to: source.appendingPathComponent(name)) }
        await server.interruptOnce("waiting", at: .fallback)
        try start(item, source: source, in: queue, service: server)
        try await waitFor(.fallback("waiting"), on: server, in: queue)
        try await waitFor(.put("sibling"), on: server, in: queue)
        await server.unblock(.put("sibling"))
        try await waitUntil { queue.items.first?.completedFiles == 1 || queue.activeID == nil }
        XCTAssertEqual(queue.items.first?.completedFiles, 1)
        XCTAssertEqual(queue.items.first?.failed, 0)
        XCTAssertEqual(queue.items.first?.awaitingConfirmation, 0)
        // Both the remaining file and marker retirement are blocked.
        // Reopen a copy and leave the worker's journal alone.
        let snapshot = temporaryURL()
        try files.copyItem(at: locations.ledger, to: snapshot)
        let store = try FolderLedger(directory: snapshot, create: false)
        let waiting = try XCTUnwrap(store.member(path: "waiting"))
        try store.close()
        XCTAssertEqual(waiting.state, .writing)
        XCTAssertNotNil(waiting.problem)
        await server.unblock(.fallback("waiting"))
        let result = try await drained(queue, item.id)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.completedFiles, 2)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.awaitingConfirmation, 0)
    }

    func testARefusedRequestHeldBesideFinishedFilesNeitherStopsTheUploadNorCountsAsFailed() async throws {
        for (phase, call) in [(FolderServer.Interruption.fallback, FolderServer.Call.fallback("refused")),
                              (.pipelinedWrite(refused: true, beforeDrain: true), .writesQueued("refused"))] {
            let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
            let locations = FolderLocal(root: directory, job: item)
            let queue = try manager(directory)
            let server = FolderServer(locations, holding: [call, .put("first"), .put("second")])
            for name in ["refused", "first", "second"] { try Data([1, 2]).write(to: source.appendingPathComponent(name)) }
            await server.interruptOnce("refused", at: phase)
            try start(item, source: source, in: queue, service: server)
            for held in [call, .put("first"), .put("second")] { try await waitFor(held, on: server, in: queue) }
            // The refusal is saved, but not yet followed by another intent. The first completion is always reported.
            let refusal = try await saved("refused", in: locations)
            XCTAssertEqual(refusal.state, .writing)
            XCTAssertNotNil(refusal.problem)
            await server.unblock(.put("first"))
            try await waitUntil { queue.items.first?.completedFiles == 1 || queue.activeID == nil }
            let running = try XCTUnwrap(queue.items.first)
            XCTAssertEqual(queue.activeID, item.id, running.message ?? "")
            XCTAssertEqual(running.state, .running)
            XCTAssertEqual(running.completedFiles, 1)
            XCTAssertEqual(running.failed, 0)

            queue.pause(item.id)
            await server.releaseAll()
            let stopped = try await drained(queue, item.id)
            XCTAssertEqual(stopped.state, .paused, stopped.message ?? "")
            XCTAssertEqual([stopped.files, stopped.completedFiles, stopped.failed, stopped.awaitingConfirmation], [3, 1, 0, 1])
            XCTAssertEqual(try manager(directory).items, [stopped])
            XCTAssertEqual(try member("refused", in: locations).state, .writing)
        }
    }

    /// Reads a copy, and leaves the running worker's journal alone.
    private func saved(_ path: String, in locations: FolderLocal) async throws -> FolderMember {
        let snapshot = temporaryURL()
        try files.copyItem(at: locations.ledger, to: snapshot)
        let store = try FolderLedger(directory: snapshot, create: false)
        defer { try? store.close() }
        return try XCTUnwrap(store.member(path: path))
    }

    func testCorrelatedBadMessageIsADefiniteRefusalUnlikeAConnectionFailure() async throws {
        let events = LockedList<FolderMember.State>()
        let attempt = FolderUploadAttempt(requiresExclusivePublication: false,
                                          rejected: { events.add($0) }, checkpoint: { events.add($0) })
        let denied = SFTPMessage.Status(requestId: 7, errorCode: .badMessage, message: "invalid", languageTag: "")
        try await attempt.beforeCreation()
        attempt.requestingCreation()
        try await attempt.creationFailed(denied)
        XCTAssertEqual(attempt.outcome, .untouched)
        XCTAssertEqual(events.values, [.writing, .failed])
        let publish = FolderUploadAttempt(requiresExclusivePublication: false,
                                          rejected: { events.add($0) }, checkpoint: { events.add($0) })
        try await publish.beforeCreation()
        publish.requestingCreation()
        try await publish.beforePublication()
        publish.requestingPublication()
        try await publish.publicationFailed(SFTPError.errorStatus(denied))
        XCTAssertEqual(publish.outcome, .temporary)
        XCTAssertEqual(events.values, [.writing, .failed, .writing, .publishing, .writing])
        try await publish.beforePublication()
        publish.requestingPublication()
        try await publish.publicationFailed(SFTPError.connectionClosed)
        XCTAssertEqual(publish.outcome, .publication)
        XCTAssertFalse(publish.receivedRefusal)
        XCTAssertEqual(events.values.last, .publishing)
    }

    func testRefusedExclusiveCreationNeverAdmitsAnExistingFileForReview() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        let queue = try manager(directory), server = FolderServer(locations)
        try Data([4]).write(to: source.appendingPathComponent("denied"))
        try Data([5]).write(to: source.appendingPathComponent("sibling"))
        await server.interruptOnce("denied", at: .openDenied)
        try start(item, source: source, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 1)
        XCTAssertEqual(failed.failed, 1)
        XCTAssertEqual(failed.awaitingConfirmation, 0)
        XCTAssertEqual(try member("denied", in: locations).state, .failed)
        let reopened = try manager(directory)
        do {
            _ = try await reopened.reviewUpload(item.id)
            XCTFail("A refused exclusive creation has no private or published name to review")
        } catch FolderTransferFailure.invalid {}
        try start(failed, in: reopened, service: server)
        let finished = try await drained(reopened, item.id)
        XCTAssertEqual(finished.state, .completed)
        let calls = await server.calls
        XCTAssertEqual(calls.filter { $0 == .put("sibling") }.count, 1)
        XCTAssertEqual(calls.filter { $0 == .put("denied") }.count, 2)
    }

    func testUncertainPrivateOpenOrRefusedFinalCannotCreditAnIdenticalFileEvenIfTheServiceOffersIt() async throws {
        for phase: FolderServer.Interruption in [.lostOpen, .refusedFinal, .refusedThenCancelled, .writeDeniedThenCancelled] {
            let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
            let locations = FolderLocal(root: directory, job: item)
            let queue = try manager(directory), server = FolderServer(locations)
            let bytes = Data([5, 6, 7])
            try bytes.write(to: source.appendingPathComponent("sent"))
            await server.interruptOnce("sent", at: phase)
            try start(item, source: source, in: queue, service: server)
            let stopped = try await drained(queue, item.id)
            XCTAssertEqual(stopped.awaitingConfirmation, 1)
            XCTAssertEqual(stopped.completedFiles, 0)
            XCTAssertEqual(stopped.failed, 0)
            XCTAssertEqual(try member("sent", in: locations).state, .writing)
            let restored = try manager(directory)
            let review = try await restored.reviewUpload(item.id)
            XCTAssertEqual(review.maximumReadBytes, 4)
            XCTAssertEqual(review.entries.map(\.canAcceptFinal), [false])
            // Deliberately make the service return .identical. The worker
            // itself must enforce the narrower permission from the ledger.
            await server.setRemote(bytes, at: "sent")
            try start(stopped, in: restored, service: server, review: review)
            let refused = try await drained(restored, item.id)
            XCTAssertEqual(refused.state, .failed)
            XCTAssertEqual(refused.acceptedMatches, 0)
            XCTAssertEqual(refused.awaitingConfirmation, 1)
            XCTAssertEqual(try member("sent", in: locations).state, .writing)
            await server.setRemote(nil, at: "sent")
            let allowed = try await restored.reviewUpload(item.id)
            await server.interruptOnce("sent", at: .openDenied)
            try start(refused, in: restored, service: server, review: allowed)
            let denied = try await drained(restored, item.id)
            XCTAssertEqual(denied.awaitingConfirmation, 0)
            XCTAssertEqual(denied.state, .failed)
            let again = try manager(directory)
            try start(denied, in: again, service: server)
            let finished = try await drained(again, item.id)
            XCTAssertEqual(finished.state, .completed, finished.message ?? "")
            XCTAssertEqual(finished.acceptedMatches, 0)
            let writes = await server.writes
            XCTAssertEqual(writes.map(\.requiresExclusivePublication), [false, true, true])
        }
    }

    func testBackgroundAndCancellationInvalidateAReviewWithoutResolvingTheIntent() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        let queue = try FolderTransferManager(directory: directory)
        let scene = UUID()
        queue.setForeground(true, sceneID: scene)
        queue.availableBytes = { _ in Int64.max }
        let server = FolderServer(locations, holding: [.checking("empty")])
        try Data().write(to: source.appendingPathComponent("empty"))
        await server.loseReply(for: "empty")
        try start(item, source: source, in: queue, service: server)
        let stopped = try await drained(queue, item.id)
        let review = try await queue.reviewUpload(item.id)
        XCTAssertEqual(review.maximumReadBytes, 2)
        queue.removeScene(scene)
        queue.setForeground(true, sceneID: scene)
        XCTAssertThrowsError(try start(stopped, in: queue, service: server, review: review))
        let current = try await queue.reviewUpload(item.id)
        try start(stopped, in: queue, service: server, review: current)
        try await waitFor(.checking("empty"), on: server, in: queue)
        queue.cancel(item.id)
        await server.unblock(.checking("empty"))
        let cancelled = try await drained(queue, item.id)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.awaitingConfirmation, 1)
        XCTAssertEqual(try member("empty", in: locations).state, .publishing)
        XCTAssertThrowsError(try start(cancelled, in: queue, service: server, review: current))
        let writes = await server.writes
        XCTAssertEqual(writes.count, 1)
    }

    func testIdleReviewCannotOutliveDismissalStopCancellationOrLibraryInterruption() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let queue = try manager(directory), transport = try unusedTransport()
        let keys = try XCTUnwrap(item.trusted)
        queue.setForeground(true, sceneID: UUID())
        let server = FolderServer(FolderLocal(root: directory, job: item))
        try Data([3]).write(to: source.appendingPathComponent("lost"))
        await server.loseReply(for: "lost")
        try start(item, source: source, in: queue, service: server)
        let job = try await drained(queue, item.id)
        let before = await server.calls
        func assertRevoked(_ review: FolderUploadReview) {
            XCTAssertThrowsError(try queue.recover(review, profile: job.profile, trusted: keys, service: transport))
            XCTAssertNil(queue.activeID)
        }
        let dismissed = try await queue.reviewUpload(job.id)
        queue.discardUploadReview(job.id, reviewID: dismissed.id)
        assertRevoked(dismissed)
        let cancelled = try await queue.reviewUpload(job.id)
        queue.cancel(job.id)
        assertRevoked(cancelled)
        let paused = try await queue.reviewUpload(job.id)
        queue.pause(job.id)
        assertRevoked(paused)
        let interrupted = try await queue.reviewUpload(job.id)
        await queue.interrupt(reason: "Host changed")
        assertRevoked(interrupted)
        let delayed = try await queue.reviewUpload(job.id)
        let caller = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertThrowsError(try queue.recover(delayed, profile: job.profile, trusted: keys, service: transport)) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        try await caller.value
        assertRevoked(delayed)
        let after = await server.calls
        XCTAssertEqual(before, after)
        let newest = try await queue.reviewUpload(job.id)
        queue.discardUploadReview(job.id, reviewID: dismissed.id)
        queue.discardUploadReview(UUID())
        try start(job, in: queue, service: server, review: newest)
        let completed = try await drained(queue, job.id)
        XCTAssertEqual(completed.acceptedMatches, 1)
        XCTAssertEqual(completed.state, .completed)
    }

    func testRevokedInspectionKeepsTheJournalUntilTheMatchingDrainFinishes() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), queue = try manager(directory)
        let item = try job(.upload), paths = FolderLocal(root: directory, job: item)
        let server = FolderServer(paths)
        try Data([7]).write(to: source.appendingPathComponent("lost"))
        await server.loseReply(for: "lost")
        try start(item, source: source, in: queue, service: server)
        let stopped = try await drained(queue, item.id)
        XCTAssertEqual(stopped.awaitingConfirmation, 1)
        let opened = expectation(description: "Detached inspection opened the real journal")
        let cancelled = expectation(description: "Cancellation reached the matching reader")
        let release = XCTestExpectation(description: "Release the journal")
        let reading = Task {
            try await queue.reviewUpload(item.id) {
                await withTaskCancellationHandler {
                    opened.fulfill()
                    let result = await XCTWaiter.fulfillment(of: [release], timeout: 60)
                    XCTAssertEqual(result, .completed)
                } onCancel: { cancelled.fulfill() }
            }
        }
        await fulfillment(of: [opened], timeout: 10)
        queue.discardUploadReview(item.id)
        await queue.drainUploadInspection(for: [UUID()])
        XCTAssertThrowsError(try queue.remove(item.id))
        let drain = Task { await queue.drainUploadInspection(for: [item.id]) }
        await fulfillment(of: [cancelled], timeout: 10)
        XCTAssertThrowsError(try queue.remove(item.id))
        XCTAssertEqual(queue.items, [stopped])
        XCTAssertTrue(files.fileExists(atPath: paths.ledger.path))
        release.fulfill()
        await drain.value
        try queue.remove(item.id)
        do { _ = try await reading.value; XCTFail("The discarded inspection returned a review") }
        catch is CancellationError {}
        try await waitUntil("the protected folder and reservation to be removed") { queue.items.isEmpty }
        XCTAssertFalse(files.fileExists(atPath: paths.directory.path))
        XCTAssertTrue(try FolderTransferManager(directory: directory).items.isEmpty)
    }

    func testBatchRemovalKeepsBothProtectedStagesUntilTheirRetirementIsSaved() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), queue = try manager(directory)
        let first = try job(.upload), second = try job(.upload), ids: Set<UUID> = [first.id, second.id]
        let firstPaths = FolderLocal(root: directory, job: first), secondPaths = FolderLocal(root: directory, job: second)
        let one = FolderServer(firstPaths), two = FolderServer(secondPaths, holding: [.prepare])
        try Data([7]).write(to: source.appendingPathComponent("lost"))
        await one.loseReply(for: "lost")
        await two.loseReply(for: "lost")
        try start(first, source: source, in: queue, service: one)
        let stopped = try await drained(queue, first.id)
        XCTAssertEqual(stopped.awaitingConfirmation, 1)
        try start(second, source: source, in: queue, service: two)
        try await waitFor(.prepare, on: two, in: queue)
        XCTAssertThrowsError(try queue.remove(ids))
        XCTAssertEqual(queue.items.first { $0.id == first.id }, stopped, "A busy peer prevents partial retirement")
        await two.unblock(.prepare)
        let next = try await drained(queue, second.id)
        XCTAssertEqual(next.awaitingConfirmation, 1)

        let original = queue.items, write = queue.writeList
        let list = directory.appendingPathComponent("folders.json")
        let fallback = directory.appendingPathComponent("folders.unsaved.json")
        let originalBytes = try Data(contentsOf: list)
        XCTAssertFalse(files.fileExists(atPath: fallback.path))
        var attempts = 0
        queue.writeList = { _, _ in attempts += 1; throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertThrowsError(try queue.remove(ids))
        XCTAssertEqual(attempts, 1, "Rejecting removal must not depend on a compensating write")
        XCTAssertEqual(try Data(contentsOf: list), originalBytes)
        XCTAssertFalse(files.fileExists(atPath: fallback.path), "No speculative retirement may survive in a fallback")
        XCTAssertEqual(queue.items, original)
        let reopened = try manager(directory)
        XCTAssertEqual(reopened.items, original, "A fallback snapshot must not retire jobs whose removal was rejected")
        for (id, paths) in [(first.id, firstPaths), (second.id, secondPaths)] {
            let review = try await reopened.reviewUpload(id)
            XCTAssertEqual(review.entries.map(\.path), ["lost"])
            XCTAssertEqual(try Data(contentsOf: paths.payload.appendingPathComponent("lost")), Data([7]))
            reopened.discardUploadReview(id)
        }

        queue.writeList = write
        try queue.remove(ids)
        XCTAssertEqual(queue.items.count, 2)
        XCTAssertTrue(queue.items.allSatisfy { $0.isRetiring && !$0.canRetry })
        let retired = try FolderTransferManager(directory: directory)
        XCTAssertEqual(retired.items.count, 2)
        XCTAssertTrue(retired.items.allSatisfy { $0.isRetiring && !$0.canRetry })
        try await waitUntil("both protected stages to be removed") { queue.items.isEmpty }
        XCTAssertFalse(files.fileExists(atPath: firstPaths.directory.path))
        XCTAssertFalse(files.fileExists(atPath: secondPaths.directory.path))
        XCTAssertTrue(try FolderTransferManager(directory: directory).items.isEmpty)
    }

    func testRejectedRetirementPreservesTheOnlyExportableFallbackAcrossRelaunch() async throws {
        let directory = temporaryURL(), item = try job(), queue = try manager(directory)
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, pages: ["": [[listed("file", size: 2)]]], files: ["file": Data([0, 7])])
        let write = queue.writeList
        // Ordinary progress still needs the fallback. Make it the only snapshot
        // that records the completed download, then open it as a fresh launch.
        queue.writeList = { bytes, url in
            let saved = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: bytes)
            if saved.items.first?.state == .completed { throw CocoaError(.fileWriteOutOfSpace) }
            try write(bytes, url)
        }
        try start(item, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        let restored = try manager(directory)
        let payload = try restored.completedURL(item.id)
        let list = directory.appendingPathComponent("folders.json")
        let fallback = directory.appendingPathComponent("folders.unsaved.json")
        let primaryBytes = try Data(contentsOf: list), fallbackBytes = try Data(contentsOf: fallback)
        var attempts = 0
        restored.writeList = { _, _ in attempts += 1; throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertThrowsError(try restored.remove(item.id))
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(try Data(contentsOf: list), primaryBytes)
        XCTAssertEqual(try Data(contentsOf: fallback), fallbackBytes)
        XCTAssertEqual(try restored.completedURL(item.id), payload)
        let reopened = try manager(directory)
        XCTAssertEqual(try reopened.completedURL(item.id), payload)
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("file")), Data([0, 7]))

        try reopened.remove(item.id)
        try await waitUntil("the accepted retirement to finish") { reopened.items.isEmpty }
        XCTAssertFalse(files.fileExists(atPath: fallback.path))
        XCTAssertFalse(files.fileExists(atPath: locations.directory.path))
        XCTAssertTrue(try FolderTransferManager(directory: directory).items.isEmpty)
    }

    func testARefusedPublicationIsAnOrdinaryConflictEvenAfterTheIntentCommit() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        try Data([4]).write(to: source.appendingPathComponent("taken"))
        let server = FolderServer(locations)
        await server.occupyBeforePublication("taken")
        let queue = try manager(directory)
        try start(item, source: source, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.failed, 1)
        XCTAssertEqual(failed.awaitingConfirmation, 0)
        XCTAssertEqual(try member("taken", in: locations).state, .failed)
        let uploaded = await server.uploaded
        XCTAssertTrue(uploaded.isEmpty)
        try start(failed, in: queue, service: server)
        let recovered = try await drained(queue, item.id)
        XCTAssertEqual(recovered.state, .completed, recovered.message ?? "")
        XCTAssertEqual(recovered.acceptedMatches, 0)
    }

    func testReplacingRootOrNestedDirectoryDuringPauseRefusesEveryFurtherMutation() async throws {
        for replaced in ["", "confirmed"] {
            let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
            let locations = FolderLocal(root: directory, job: item)
            for name in ["confirmed", "to-retry"] {
                try files.createDirectory(at: source.appendingPathComponent(name), withIntermediateDirectories: false)
            }
            try Data([1]).write(to: source.appendingPathComponent("payload"))
            let server = FolderServer(locations, holding: [.put("payload")], refusing: [.create("to-retry")])
            let queue = try manager(directory)
            try start(item, source: source, in: queue, service: server)
            try await waitFor(.put("payload"), on: server, in: queue)
            queue.pause(item.id)
            await server.unblock(.put("payload"))
            let paused = try await drained(queue, item.id)
            XCTAssertEqual(paused.state, .paused)
            XCTAssertTrue(paused.canRetry)
            let markers = await server.markers
            XCTAssertEqual(markers[""], try member("", in: locations).id)
            XCTAssertEqual(markers["confirmed"], try member("confirmed", in: locations).id)
            XCTAssertEqual(try member("to-retry", in: locations).state, .failed)

            // The unrelated directory and file would both succeed if the worker resumed
            // mutations while still checking the previously confirmed directories.
            await server.replaceDirectory(replaced)
            await server.allowRetry()
            let before = await server.calls.count
            let restored = try manager(directory)
            try start(paused, in: restored, service: server)
            let failed = try await drained(restored, item.id)
            XCTAssertEqual(failed.state, .failed)
            XCTAssertEqual(failed.completedFiles, 0)
            let calls = await server.calls
            let retry = calls.dropFirst(before)
            XCTAssertTrue(retry.contains(.confirm(replaced)), "\(retry)")
            XCTAssertFalse(retry.contains(where: \.createsOrWrites), "\(retry)")
            XCTAssertFalse(retry.contains {
                if case .release = $0 { return true }
                return false
            })
            let uploaded = await server.uploaded
            XCTAssertTrue(uploaded.isEmpty)
        }
    }

    func testLostMarkerRemovalReplyRetriesFinalisationWithoutRewritingRemoteFiles() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item)
        try Data([9, 3]).write(to: source.appendingPathComponent("sent"))
        let server = FolderServer(locations, holding: [.released("")])
        let queue = try manager(directory)
        try start(item, source: source, in: queue, service: server)
        try await waitFor(.released(""), on: server, in: queue)
        let removed = await server.markers
        XCTAssertTrue(removed.isEmpty)
        let checkpoint = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self,
                                                  from: Data(contentsOf: directory.appendingPathComponent("folders.json")))
        XCTAssertEqual(checkpoint.items.first?.sealing, true, "The marker cannot be retired before a durable checkpoint")
        queue.cancel(item.id)
        XCTAssertEqual(queue.activeID, item.id)
        XCTAssertThrowsError(try queue.remove(item.id))
        await server.unblock(.released(""))
        let cancelled = try await drained(queue, item.id)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertTrue(cancelled.canRetry)
        XCTAssertTrue(cancelled.sealing)
        XCTAssertEqual(cancelled.completedFiles, 1)
        XCTAssertEqual(cancelled.bytes, 2)
        let before = await server.calls.count
        let restored = try manager(directory)
        try start(cancelled, in: restored, service: server)
        let completed = try await drained(restored, item.id)
        XCTAssertEqual(completed.state, .completed, completed.message ?? "")
        let calls = await server.calls, uploaded = await server.uploaded
        XCTAssertFalse(calls.dropFirst(before).contains(where: \.createsOrWrites))
        XCTAssertEqual(calls.filter { $0 == .put("sent") }.count, 1)
        XCTAssertEqual(uploaded, ["sent": Data([9, 3])])
    }

    func testUploadRefreshesOnlyTheDestinationAndItsByteExactSubtree() async throws {
        let directory = temporaryURL(), source = try temporaryFolder()
        let item = FolderTransfer(profile: profile, name: "café", remotePath: "/srv/café", direction: .upload,
                                  trusted: try job(.upload).trusted)
        try files.createDirectory(at: source.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try Data([8]).write(to: source.appendingPathComponent("sub/member"))
        let queue = try manager(directory)
        let server = FolderServer(FolderLocal(root: directory, job: item))
        try start(item, source: source, in: queue, service: server)
        let done = try await drained(queue, item.id)
        XCTAssertEqual(done.state, .completed, done.message ?? "")
        for path in ["/srv", "/srv/café", "/srv/café/sub"] {
            XCTAssertGreaterThan(queue.changes(on: profile.id, in: path), 0, path)
            XCTAssertEqual(queue.changes(on: UUID(), in: path), 0)
        }
        for path in ["/srv/other", "/srv/café-copy", "/srv/cafe\u{301}", "/srv/cafe\u{301}/sub"] {
            XCTAssertEqual(queue.changes(on: profile.id, in: path), 0, String(reflecting: path))
        }
    }

    // MARK: Hostile listings and bounded storage

    func testFatalPageStopsPeersBeforeTheirHeldOperationsReturn() async throws {
        let directory = temporaryURL(), item = try job(), queue = try manager(directory)
        let locations = FolderLocal(root: directory, job: item)
        let duplicate = listed("bad/duplicate", size: 1)
        let server = FolderServer(locations, pages: [
            "": [[listed("held", size: 1), listed("bad", kind: .directory), listed("peer", kind: .directory)]],
            "bad": [[duplicate, duplicate]], "peer": [[listed("peer/later", size: 1)]]
        ], files: ["held": Data([0]), "peer/later": Data([1])],
           holding: [.list("bad"), .list("peer"), .get("held")])
        let peer = expectation(description: "Cancel the other listing before its next page")
        let get = expectation(description: "Cancel the file without waiting for the blocked listing")
        await server.observeCancellation(.list("peer"), using: peer)
        await server.observeCancellation(.get("held"), using: get)
        try start(item, in: queue, service: server)
        for call in [FolderServer.Call.list("bad"), .list("peer"), .get("held")] {
            try await waitFor(call, on: server, in: queue)
        }
        await server.unblock(.list("bad"))
        await fulfillment(of: [peer, get], timeout: 5)
        XCTAssertEqual(queue.activeID, item.id, "Still draining")
        await server.releaseAll()
        let result = try await drained(queue, item.id)
        XCTAssertEqual(result.state, .failed)
        XCTAssertFalse(result.discoveryComplete)
        let reads = await server.reads
        XCTAssertEqual(reads.map(\.path), ["held"])
        XCTAssertThrowsError(try queue.completedURL(item.id))
    }

    func testFatalListingCancelsTheSchedulerDuringASizeProbe() async throws {
        try await checkFatalListing(holdRejection: false)
    }

    func testRejectedPageCancelsReadsAndSizeProbeBeforeTransportDrain() async throws {
        try await checkFatalListing(holdRejection: true)
    }

    private func checkFatalListing(holdRejection: Bool) async throws {
        let directory = temporaryURL(), item = try job(), queue = try manager(directory)
        let locations = FolderLocal(root: directory, job: item)
        let duplicate = listed("bad/duplicate", size: 1)
        let server = FolderServer(locations, pages: [
            "": [[listed("held", size: 1), listed("bad", kind: .directory)],
                 [listed("probe"), listed("later")]],
            "bad": [[duplicate, duplicate]]
        ], files: ["held": Data([0]), "probe": Data([1]), "later": Data([2])],
           holding: [.delivered("", 0), .list("bad"), .details("probe"), .get("held")])
        if holdRejection {
            await server.hold(.rejectedPage("bad"))
            await server.hold(.finish)
        }
        let probe = expectation(description: "Cancel the scheduler's own size probe")
        let read = expectation(description: "Cancel the sibling read without waiting for the probe")
        await server.observeCancellation(.details("probe"), using: probe)
        await server.observeCancellation(.get("held"), using: read)
        try start(item, in: queue, service: server)
        try await waitFor(.delivered("", 0), on: server, in: queue)
        try await waitFor(.get("held"), on: server, in: queue)
        await server.unblock(.delivered("", 0))
        try await waitFor(.details("probe"), on: server, in: queue)
        try await waitFor(.list("bad"), on: server, in: queue)
        await server.unblock(.list("bad"))
        if holdRejection { try await waitFor(.rejectedPage("bad"), on: server, in: queue) }
        await fulfillment(of: [probe, read], timeout: 5)
        XCTAssertEqual(queue.activeID, item.id, "Keep the slot through drain")
        await server.unblock(.details("probe"))
        await server.unblock(.get("held"))
        if holdRejection {
            try await waitUntil("The cancelled probe did not return") { await server.sizeReplies > 0 }
            let draining = await server.calls
            XCTAssertFalse(draining.contains(.finish))
            XCTAssertThrowsError(try queue.start(job(), source: nil, service: server))
            await server.unblock(.rejectedPage("bad"))
            try await waitFor(.finish, on: server, in: queue)
            XCTAssertEqual(queue.activeID, item.id)
            XCTAssertThrowsError(try queue.remove(item.id))
            await server.unblock(.finish)
        }
        let result = try await drained(queue, item.id)
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.message, FolderLedger.Failure.conflict.localizedDescription)
        XCTAssertFalse(result.discoveryComplete)
        XCTAssertEqual(result.completedFiles, 0)
        let checked = await server.sizeRequests, reads = await server.reads
        XCTAssertEqual(checked, ["probe"])
        XCTAssertEqual(reads.map(\.path), ["held"])
        XCTAssertEqual(try member("probe", in: locations).state, .pending)
        XCTAssertThrowsError(try queue.completedURL(item.id))
    }

    func testMalformedListingEntriesCannotBecomeLocalNamesOrNetworkRequests() async throws {
        let invalid = [
            RemoteEntry(name: "escape", path: "/srv/Bundle-other/escape", kind: .file),
            RemoteEntry(name: "leaf", path: remoteFolder + "/unlisted/leaf", kind: .file),
            RemoteEntry(name: "café", path: remoteFolder + "/cafe\u{301}", kind: .file),
            RemoteEntry(name: "../outside", path: remoteFolder + "/../outside", kind: .file),
            listed("..", kind: .directory), listed("bad\\name"), listed("bad\u{0}name"),
            listed("bad\u{85}name"), listed(String(repeating: "é", count: 128))
        ]
        for entry in invalid {
            let directory = temporaryURL(), item = try job()
            let locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, pages: ["": [[entry]]])
            let queue = try manager(directory)
            try start(item, in: queue, service: server)
            let failed = try await drained(queue, item.id)
            XCTAssertEqual(failed.state, .failed, String(reflecting: entry.name))
            XCTAssertFalse(failed.discoveryComplete)
            XCTAssertThrowsError(try queue.completedURL(item.id))
            let calls = await server.calls
            XCTAssertEqual(calls, [.prepare, .list(""), .finish])
            XCTAssertEqual(try files.contentsOfDirectory(atPath: locations.payload.path), [])
            XCTAssertEqual(try files.contentsOfDirectory(atPath: locations.contents.path), ["Bundle"])
        }
    }

    func testFileSizeAndDeviceReserveAreEnforcedBeforeOpeningKnownOversizedFiles() async throws {
        let reserve = Int64(DownloadManager.reservedDeviceBytes)
        let cases: [(size: UInt64, space: Int64)] = [
            (UInt64(DownloadManager.maximumFileBytes) + 1, .max), (.max, .max),
            (4, reserve + 3), (1, reserve), (0, reserve - 1), (1, -1), (1, .min)
        ]
        for example in cases {
            let directory = temporaryURL(), item = try job()
            let locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, pages: ["": [[listed("too-big", size: example.size)]]])
            let queue = try manager(directory)
            queue.availableBytes = { _ in example.space }
            try start(item, in: queue, service: server)
            let failed = try await drained(queue, item.id)
            XCTAssertEqual(failed.state, .failed, "\(example)")
            XCTAssertEqual(failed.completedFiles, 0)
            XCTAssertEqual(failed.bytes, 0)
            let reads = await server.reads
            XCTAssertTrue(reads.isEmpty, "\(example)")
            XCTAssertThrowsError(try queue.completedURL(item.id))
            XCTAssertEqual(try FolderTransferManager(directory: directory).items, [failed])
        }
    }

    /// Only file "a" can write before the next page is admitted. Count its bytes at
    /// either name, just once, including while publication holds both links.
    private func measureSpace(_ headroom: Int, in queue: FolderTransferManager, at locations: FolderLocal) -> LockedList<Int> {
        let reserve = Int64(DownloadManager.reservedDeviceBytes)
        let samples = LockedList<Int>()
        queue.availableBytes = { _ in
            let partials = (try? FileManager.default.contentsOfDirectory(at: locations.partials, includingPropertiesForKeys: nil)) ?? []
            let names = partials + [locations.payload.appendingPathComponent("a")]
            let written = names.compactMap { (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize }.max() ?? 0
            samples.add(written)
            return reserve + Int64(headroom - written)
        }
        return samples
    }

    func testLaterPageFitsBothDuringAndAfterALargeDownload() async throws {
        let a = Data(repeating: 41, count: 6 << 20), b = Data(repeating: 42, count: 1 << 20)
        for duringWrite in [true, false] {
            let directory = temporaryURL(), item = try job(), queue = try manager(directory)
            let locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, pages: ["": [[listed("a", size: UInt64(a.count))], [listed("b", size: UInt64(b.count))]]],
                                      files: ["a": a, "b": b], holding: [.delivered("", 0), .partial("a")])
            let samples = measureSpace(8 << 20, in: queue, at: locations)
            try start(item, in: queue, service: server)
            try await waitFor(.delivered("", 0), on: server, in: queue)
            try await waitFor(.partial("a"), on: server, in: queue)
            if duringWrite {
                await server.unblock(.delivered("", 0))
                try await waitUntil("Sample capacity with half the file on disk") { samples.values.contains(a.count / 2) }
                let reads = await server.reads
                XCTAssertEqual(reads.map(\.path), ["a"], "A large file still owns the whole transfer window")
                await server.unblock(.partial("a"))
            } else {
                await server.unblock(.partial("a"))
                try await waitUntil("Commit a before delivering b") { queue.items.first?.completedFiles == 1 }
                await server.unblock(.delivered("", 0))
            }
            let result = try await drained(queue, item.id)
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            XCTAssertTrue(samples.values.contains(a.count))
            XCTAssertEqual(result.reservation, UInt64(a.count + b.count))
            let root = try queue.completedURL(item.id)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a")), a)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("b")), b)
        }
    }

    func testMarginalSpaceChargesTheWholeCheckedPageAndStillAllowsAmpleOverlap() async throws {
        for headroom in [9, 8, 12] {
            let directory = temporaryURL(), item = try job(), queue = try manager(directory)
            let locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, pages: ["": [[listed("a", size: 6)], [listed("b", size: 1), listed("c")]]],
                                      files: ["a": Data(0..<6), "b": Data([6]), "c": Data([7, 8])],
                                      holding: [.delivered("", 0), .partial("a"), .get("b")])
            let samples = measureSpace(headroom, in: queue, at: locations)
            try start(item, in: queue, service: server)
            try await waitFor(.delivered("", 0), on: server, in: queue)
            try await waitFor(.partial("a"), on: server, in: queue)
            await server.unblock(.delivered("", 0))
            try await waitUntil("Check the second page with three bytes already written") { samples.values.contains(3) }
            if headroom == 12 {
                try await waitFor(.get("b"), on: server, in: queue)
            }
            await server.releaseAll()
            let result = try await drained(queue, item.id)
            let reads = await server.reads, probes = await server.sizeRequests
            XCTAssertEqual(probes, ["c"], "Do not re-probe when rechecking space")
            if headroom == 8 {
                XCTAssertEqual(result.state, .failed)
                XCTAssertEqual(result.message, FolderTransferFailure.space.localizedDescription)
                XCTAssertEqual(result.completedFiles, 1)
                XCTAssertEqual(reads.map(\.path), ["a"], "Neither file from an over-budget page may open")
                XCTAssertEqual(try member("b", in: locations).state, .pending)
                XCTAssertNil(try member("c", in: locations).size)
                XCTAssertThrowsError(try queue.completedURL(item.id))
            } else {
                XCTAssertEqual(result.state, .completed, result.message ?? "")
                XCTAssertEqual(result.bytes, 9)
                XCTAssertEqual(result.reservation, 9)
                XCTAssertEqual(reads.map(\.path).sorted(), ["a", "b", "c"])
            }
        }
    }

    func testInterruptDuringSpaceWaitKeepsTheFullRestartChargeForAPartial() async throws {
        try await checkStoppedSpaceWait(interrupt: true)
    }

    func testWriteENOSPCStopsTheWaitingPage() async throws {
        try await checkStoppedSpaceWait(interrupt: false)
    }

    private func checkStoppedSpaceWait(interrupt: Bool) async throws {
        let directory = temporaryURL(), item = try job(), queue = try manager(directory)
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, pages: ["": [[listed("a", size: 6)], [listed("b", size: 1)]]],
                                  files: ["a": Data(0..<6), "b": Data([6])], holding: [.delivered("", 0), .partial("a")])
        let samples = measureSpace(7, in: queue, at: locations)
        let cancelled = interrupt ? expectation(description: "Interrupt the active writer") : nil
        if let cancelled { await server.observeCancellation(.partial("a"), using: cancelled) }
        else { await server.failOnce(.partial("a"), with: POSIXError(.ENOSPC)) }
        try start(item, in: queue, service: server)
        try await waitFor(.delivered("", 0), on: server, in: queue)
        try await waitFor(.partial("a"), on: server, in: queue)
        await server.unblock(.delivered("", 0))
        try await waitUntil("Waiting for the marginal sample") { samples.values.contains(3) }
        if let cancelled {
            let stop = Task { await queue.interrupt(reason: "Disconnected") }
            await fulfillment(of: [cancelled], timeout: 5)
            XCTAssertEqual(queue.activeID, item.id)
            await server.unblock(.partial("a"))
            let saved = try await drained(queue, item.id)
            await stop.value
            XCTAssertEqual(saved.state, .interrupted)
            XCTAssertEqual(saved.message, "Disconnected")
            // The next attempt may have to truncate and rewrite the entire
            // file. Room for just the unseen suffix and b is insufficient.
            let retry = try manager(directory), reserve = Int64(DownloadManager.reservedDeviceBytes)
            retry.availableBytes = { _ in reserve + 4 }
            try start(saved, in: retry, service: server)
            let refused = try await drained(retry, item.id)
            XCTAssertEqual(refused.state, .failed)
            XCTAssertEqual(refused.message, FolderTransferFailure.space.localizedDescription)
        } else {
            await server.unblock(.partial("a"))
            let result = try await drained(queue, item.id)
            XCTAssertEqual(result.state, .failed)
            XCTAssertEqual(result.failed, 1)
            XCTAssertEqual(try member("a", in: locations).problem, POSIXError(.ENOSPC).localizedDescription)
        }
        let reads = await server.reads
        XCTAssertEqual(reads.map(\.path), ["a"])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(reads.first).destination), Data(0..<3))
        XCTAssertEqual(try member("b", in: locations).state, .pending)
        XCTAssertThrowsError(try queue.completedURL(item.id))
    }

    func testSpaceRecheckRetainsAnOpenRefusalAndItsRetryBytes() async throws {
        for headroom in [9, 8] {
            let directory = temporaryURL(), item = try job(), queue = try manager(directory)
            let locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, pages: ["": [[listed("a", size: 6), listed("retry", size: 2)], [listed("b", size: 1)]]],
                                      files: ["a": Data(0..<6), "retry": Data([6, 7]), "b": Data([8])],
                                      holding: [.delivered("", 0), .partial("a"), .get("retry")])
            let refusal = SFTPMessage.Status(requestId: 1, errorCode: .failure, message: "refused", languageTag: "")
            await server.failOnce(.get("retry"), with: try XCTUnwrap(SFTPRemoteFileService.ReadOpenRefusal(refusal)))
            let samples = measureSpace(headroom, in: queue, at: locations)
            try start(item, in: queue, service: server)
            for call in [FolderServer.Call.delivered("", 0), .partial("a"), .get("retry")] {
                try await waitFor(call, on: server, in: queue)
            }
            await server.unblock(.delivered("", 0))
            try await waitUntil("Sample before the refused OPEN returns") { samples.values.contains(3) }
            await server.releaseAll()
            let result = try await drained(queue, item.id)
            let reads = await server.reads
            if headroom == 9 {
                XCTAssertEqual(result.state, .completed, result.message ?? "")
                XCTAssertEqual(result.bytes, 9)
                XCTAssertEqual(reads.map(\.path).sorted(), ["a", "b", "retry", "retry"])
            } else {
                XCTAssertEqual(result.state, .failed)
                XCTAssertEqual(result.message, FolderTransferFailure.space.localizedDescription)
                XCTAssertEqual(result.completedFiles, 1)
                XCTAssertEqual(reads.map(\.path).sorted(), ["a", "retry"])
            }
        }
    }

    func testMissingSizeIsCheckedBeforeOpeningAndAnExactFitCanFinish() async throws {
        let reserve = Int64(DownloadManager.reservedDeviceBytes)
        for count in [4, 3] {
            let directory = temporaryURL(), item = try job()
            let locations = FolderLocal(root: directory, job: item)
            let bytes = Data(repeating: 42, count: count)
            let server = FolderServer(locations, pages: ["": [[listed("unknown", date: nil)]]], files: ["unknown": bytes])
            let queue = try manager(directory)
            queue.availableBytes = { _ in reserve + 3 }
            try start(item, in: queue, service: server)
            let final = try await drained(queue, item.id)
            let reads = await server.reads, calls = await server.calls
            XCTAssertEqual(calls.filter { $0 == .details("unknown") }.count, 1)
            if count > 3 {
                XCTAssertTrue(reads.isEmpty)
                XCTAssertEqual(final.state, .failed)
                XCTAssertEqual(final.completedFiles, 0)
                XCTAssertThrowsError(try queue.completedURL(item.id))
                XCTAssertFalse(files.fileExists(atPath: locations.payload.appendingPathComponent("unknown").path))
            } else {
                XCTAssertEqual(reads.map(\.limit), [3])
                XCTAssertEqual(reads.first?.size, 3)
                XCTAssertEqual(reads.first?.date, memberDate)
                XCTAssertEqual(final.state, .completed, final.message ?? "")
                XCTAssertEqual(final.bytes, 3)
                XCTAssertEqual(final.totalBytes, 3)
                XCTAssertEqual(final.reservation, 3)
                XCTAssertEqual(try Data(contentsOf: queue.completedURL(item.id).appendingPathComponent("unknown")), bytes)
            }
        }
    }

    func testSeveralMissingSizesShareTheCheckedBudgetAndKnownSizesNeedNoProbe() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let expected = ["a": Data([1, 2, 3]), "b": Data([4, 5]), "known": Data([9])]
        let server = FolderServer(locations, pages: ["": [[listed("a"), listed("known", size: 1), listed("b")]]],
                                  files: expected)
        let queue = try manager(directory)
        let reserve = Int64(DownloadManager.reservedDeviceBytes)
        queue.availableBytes = { _ in reserve + 6 }
        try start(item, in: queue, service: server)
        let complete = try await drained(queue, item.id)
        XCTAssertEqual(complete.state, .completed, complete.message ?? "")
        XCTAssertEqual(complete.completedFiles, 3)
        XCTAssertEqual(complete.bytes, 6)
        XCTAssertEqual(complete.totalBytes, 6)
        let calls = await server.calls, reads = await server.reads
        XCTAssertFalse(calls.contains(.details("known")))
        let root = try queue.completedURL(item.id)
        for (name, data) in expected {
            if name != "known" {
                XCTAssertLessThan(try XCTUnwrap(calls.firstIndex(of: .details(name))), try XCTUnwrap(calls.firstIndex(of: .get(name))))
            }
            let read = try XCTUnwrap(reads.first { $0.path == name })
            XCTAssertEqual(read.size, UInt64(data.count))
            XCTAssertEqual(read.limit, data.count)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), data)
        }
    }

    func testMissingSizesWaitForOneSuccessThenAtMost32RepliesInAnyOrder() async throws {
        let directory = temporaryURL(), item = try job(), queue = try manager(directory)
        let names = (0..<35).map { "unknown-\($0)" }
        var entries = names.map { listed($0, date: nil) }
        entries.insert(listed("known", size: 1), at: 3)
        var contents = ["known": Data([77])]
        for (index, name) in names.enumerated() { contents[name] = Data(repeating: UInt8(index), count: index) }
        let server = FolderServer(FolderLocal(root: directory, job: item), pages: ["": [entries]], files: contents,
                                  holding: Set(names.map { FolderServer.Call.details($0) }))
        try start(item, in: queue, service: server)
        try await waitFor(.details(names[0]), on: server, in: queue)
        let first = await server.sizeRequests
        XCTAssertEqual(first, [names[0]])
        await server.unblock(.details(names[0]))
        for name in names[1...32] { try await waitFor(.details(name), on: server, in: queue) }
        // Keep the first probe in this wave blocked until every later one has returned.
        for name in names[2...32].reversed() { await server.unblock(.details(name)) }
        try await waitUntil("31 out-of-order replies") { await server.sizeReplies >= 32 }
        let issued = await server.sizeRequests, reads = await server.reads
        XCTAssertEqual(issued.sorted(), names.prefix(33).sorted())
        XCTAssertTrue(reads.isEmpty)
        await server.unblock(.details(names[1]))
        for name in names.suffix(2) { try await waitFor(.details(name), on: server, in: queue) }
        let beforeLastReplies = await server.reads
        XCTAssertTrue(beforeLastReplies.isEmpty, "No GET before the whole page is charged")
        await server.releaseAll()
        let completed = try await drained(queue, item.id)
        XCTAssertEqual(completed.state, .completed, completed.message ?? "")
        let requests = await server.sizeRequests, finished = await server.reads
        XCTAssertEqual(requests.sorted(), names.sorted(), "Exactly one check per omitted size")
        XCTAssertEqual(finished.map(\.path).sorted(), contents.keys.sorted())
        let root = try queue.completedURL(item.id)
        for read in finished {
            let bytes = try XCTUnwrap(contents[read.path])
            XCTAssertEqual(read.size, UInt64(bytes.count))
            XCTAssertEqual(read.limit, bytes.count)
            XCTAssertEqual(read.date, memberDate)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(read.path)), bytes)
        }
    }

    func testFailedSizeChecksStayWithTheirRowsAndRequireAnotherSoloSuccess() async throws {
        let directory = temporaryURL(), item = try job(), queue = try manager(directory)
        let locations = FolderLocal(root: directory, job: item)
        let stale = memberDate.addingTimeInterval(-1)
        let wave = ["ok", "gone", "stale", "huge", "unsupported", "changed"] + (0..<26).map { "sibling-\($0)" }
        let names = ["refused", "solo"] + wave + ["again", "last", "end"]
        let entries = names.map { listed($0, date: $0 == "stale" ? stale : memberDate) }
        let contents = Dictionary(uniqueKeysWithValues: names.filter { $0 != "gone" }.map { ($0, Data([1])) })
        let server = FolderServer(locations, pages: ["": [entries]], files: contents,
                                  holding: [.details("solo"), .details("again")], refusing: [.details("refused")],
                                  changedDuringRead: ["changed"])
        await server.answerSize("huge", with: .success(.init(size: .max, modifiedAt: memberDate)))
        await server.answerSize("unsupported", with: .failure(.unsupportedFile))
        try start(item, in: queue, service: server)
        try await waitFor(.details("solo"), on: server, in: queue)
        let first = await server.sizeRequests
        XCTAssertEqual(first, ["refused", "solo"])
        await server.unblock(.details("solo"))
        try await waitFor(.details("again"), on: server, in: queue)
        let second = await server.sizeRequests
        XCTAssertEqual(second.sorted(), names.dropLast(2).sorted())
        await server.releaseAll()
        let result = try await drained(queue, item.id)
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.failed, 6)
        XCTAssertEqual(result.completedFiles, names.count - 6)
        let checked = await server.sizeRequests, reads = await server.reads
        XCTAssertEqual(checked.sorted(), names.sorted())
        let rejected = Set(["refused", "gone", "stale", "huge", "unsupported"])
        XCTAssertEqual(reads.map(\.path).sorted(), names.filter { !rejected.contains($0) }.sorted())
        for name in rejected {
            let saved = try member(name, in: locations)
            XCTAssertEqual(saved.state, .failed)
            XCTAssertNil(saved.size)
        }
        XCTAssertEqual(try member("stale", in: locations).modifiedAt, stale)
        let changed = try member("changed", in: locations)
        XCTAssertEqual(changed.state, .failed)
        XCTAssertNil(changed.versionSize)
        XCTAssertFalse(files.fileExists(atPath: locations.partial(changed).path))
        XCTAssertThrowsError(try queue.completedURL(item.id))
    }

    func testFatalSizeReplyCancelsTheOtherChecksAndEarlierFilesBeforeDrain() async throws {
        let directory = temporaryURL(), item = try job(), queue = try manager(directory)
        let locations = FolderLocal(root: directory, job: item)
        let names = ["solo", "peer", "fatal"] + (0..<30).map { "other-\($0)" } + ["later"]
        let contents = Dictionary(uniqueKeysWithValues: (names + ["held"]).map { ($0, Data([1])) })
        let server = FolderServer(locations, pages: ["": [[listed("held", size: 1)], names.map { listed($0) }]],
                                  files: contents, holding: [.delivered("", 0), .get("held"), .details("peer"), .details("fatal")])
        await server.answerSize("fatal", with: .failure(.timedOut))
        let peer = expectation(description: "Cancel the blocked size check")
        let file = expectation(description: "Cancel the earlier page's GET")
        await server.observeCancellation(.details("peer"), using: peer)
        await server.observeCancellation(.get("held"), using: file)
        try start(item, in: queue, service: server)
        try await waitFor(.delivered("", 0), on: server, in: queue)
        try await waitFor(.get("held"), on: server, in: queue)
        await server.unblock(.delivered("", 0))
        try await waitFor(.details("peer"), on: server, in: queue)
        try await waitFor(.details("fatal"), on: server, in: queue)
        await server.unblock(.details("fatal"))
        await fulfillment(of: [peer, file], timeout: 5)
        XCTAssertEqual(queue.activeID, item.id)
        await server.releaseAll()
        let result = try await drained(queue, item.id)
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.message, RemoteFileError.timedOut.localizedDescription)
        let checked = await server.sizeRequests, reads = await server.reads
        XCTAssertFalse(checked.contains("later"))
        XCTAssertEqual(reads.map(\.path), ["held"])
        XCTAssertEqual(try member("peer", in: locations).state, .pending)
        XCTAssertThrowsError(try queue.completedURL(item.id))
    }

    func testPausedSizeWaveDiscardsUncommittedVersionsAndRechecksOnRestart() async throws {
        let directory = temporaryURL(), item = try job(), queue = try manager(directory)
        let locations = FolderLocal(root: directory, job: item)
        let names = ["first", "second", "third"]
        let pages = ["": [names.map { listed($0, date: nil) }]]
        let server = FolderServer(locations, pages: pages, files: ["first": Data([1])],
                                  holding: [.details("second"), .details("third")])
        let cancelled = expectation(description: "Cancel both outstanding size probes")
        cancelled.expectedFulfillmentCount = 2
        for name in names.dropFirst() { await server.observeCancellation(.details(name), using: cancelled) }
        try start(item, in: queue, service: server)
        for name in names.dropFirst() { try await waitFor(.details(name), on: server, in: queue) }
        queue.pause(item.id)
        await fulfillment(of: [cancelled], timeout: 5)
        XCTAssertEqual(queue.activeID, item.id)
        await server.releaseAll()
        let paused = try await drained(queue, item.id)
        XCTAssertEqual(paused.state, .paused)
        XCTAssertNil(try member("first", in: locations).size)
        let reads = await server.reads
        XCTAssertTrue(reads.isEmpty)
        let restored = try manager(directory)
        let retry = FolderServer(locations, pages: pages, files: ["first": Data([3, 4]), "second": Data([5]), "third": Data()])
        try start(paused, in: restored, service: retry)
        let final = try await drained(restored, item.id)
        XCTAssertEqual(final.state, .completed, final.message ?? "")
        XCTAssertEqual(final.bytes, 3)
        let checked = await retry.sizeRequests
        XCTAssertEqual(checked.sorted(), names.sorted())
        XCTAssertEqual(try Data(contentsOf: restored.completedURL(item.id).appendingPathComponent("first")), Data([3, 4]))
    }

    func testRefusedSizeLookupCannotFallBackToAnUnboundedRead() async throws {
        let directory = temporaryURL(), item = try job()
        let server = FolderServer(FolderLocal(root: directory, job: item), pages: ["": [[listed("unknown")]]],
                                  files: ["unknown": Data([2])], refusing: [.details("unknown")])
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 0)
        XCTAssertThrowsError(try queue.completedURL(item.id))
        let calls = await server.calls
        XCTAssertTrue(calls.contains(.details("unknown")))
        XCTAssertFalse(calls.contains(.get("unknown")))
    }

    func testMissingSizeProbeCannotChangeTheListedModificationTime() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let changed = listed("changed", date: memberDate.addingTimeInterval(-1))
        let server = FolderServer(locations, pages: ["": [[changed, listed("safe", size: 1)]]],
                                  files: ["changed": Data([1, 2]), "safe": Data([3])])
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 1)
        XCTAssertEqual(failed.failed, 1)
        let calls = await server.calls
        XCTAssertTrue(calls.contains(.details("changed")))
        XCTAssertFalse(calls.contains(.get("changed")))
        XCTAssertEqual(try member("changed", in: locations).modifiedAt, changed.modifiedAt)
        XCTAssertEqual(try Data(contentsOf: locations.payload.appendingPathComponent("safe")), Data([3]))
    }

    func testLaterListingPageConsumesQuotaWhileAnEarlierSizeProbeIsSuspended() async throws {
        try await checkQuotaAfterListing(firstPage: ["first"], blocked: ["first"])
    }

    func testLaterListingPageConsumesQuotaWhileTwoSizeProbesAreSuspended() async throws {
        try await checkQuotaAfterListing(firstPage: ["solo", "left", "right"], blocked: ["left", "right"])
    }

    private func checkQuotaAfterListing(firstPage: [String], blocked: [String]) async throws {
        let directory = try temporaryFolder(), item = try job()
        var previous = try job()
        previous.state = .paused
        previous.prepared = true
        previous.files = 4
        previous.totalBytes = UInt64(DownloadManager.maximumStoredBytes) - 4
        previous.reservation = previous.totalBytes
        try save([previous], in: directory)
        let locations = FolderLocal(root: directory, job: item)
        let gates = Set(blocked.map { FolderServer.Call.details($0) })
        let server = FolderServer(locations, pages: ["": [firstPage.map { listed($0) }, [listed("later", size: 2)]]],
                                  files: ["first": Data([1, 2, 3]), "later": Data([4, 5]),
                                          "solo": Data([1]), "left": Data([2]), "right": Data([3])],
                                  holding: gates.union([.delivered("", 0), .delivered("", 1)]))
        let queue = try manager(directory)
        try start(item, in: queue, service: server)
        try await waitFor(.delivered("", 0), on: server, in: queue)
        for gate in gates { try await waitFor(gate, on: server, in: queue) }
        await server.unblock(.delivered("", 0))
        try await waitFor(.delivered("", 1), on: server, in: queue)
        for gate in gates { await server.unblock(gate) }
        await server.unblock(.delivered("", 1))
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 0)
        XCTAssertEqual(failed.bytes, 0)
        XCTAssertLessThanOrEqual(failed.reservation, 4)
        let reads = await server.reads
        XCTAssertTrue(reads.isEmpty, "The checked 3 bytes no longer fit beside the newly listed 2")
        XCTAssertTrue(try files.contentsOfDirectory(atPath: locations.partials.path).isEmpty)
        XCTAssertEqual(try FolderTransferManager(directory: directory).items.first { $0.id == previous.id }, previous)
    }

    func testOtherJobsReservationsLimitBothDirectionsEvenWithAmpleDeviceSpace() async throws {
        for direction in [FolderTransfer.Direction.download, .upload] {
            let directory = try temporaryFolder(), item = try job(direction)
            var other = try job()
            other.prepared = true
            other.state = .paused
            other.files = 4
            other.totalBytes = UInt64(DownloadManager.maximumStoredBytes) - 2
            other.reservation = other.totalBytes
            try save([other], in: directory)
            let source = try temporaryFolder()
            try Data([1, 2, 3]).write(to: source.appendingPathComponent("a"))
            let locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, pages: ["": [[listed("a", size: 3)]]], files: ["a": Data([1, 2, 3])])
            let queue = try manager(directory)
            try start(item, source: direction == .upload ? source : nil, in: queue, service: server)
            let failed = try await drained(queue, item.id)
            XCTAssertEqual(failed.state, .failed)
            XCTAssertEqual(failed.completedFiles, 0)
            XCTAssertLessThanOrEqual(failed.reservation, 2)
            let calls = await server.calls
            XCTAssertFalse(calls.contains(.get("a")))
            XCTAssertFalse(calls.contains(.create("")))
            let restored = try FolderTransferManager(directory: directory)
            XCTAssertEqual(restored.items.first { $0.id == other.id }, other)
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("a")), Data([1, 2, 3]))
        }
    }

    // MARK: Saved rows, trust and write failures

    func testRelaunchUsesTheNewerSidecarAndNeverRecreatesAMissingJournal() async throws {
        let directory = try temporaryFolder()
        var prepared = try job(), capturing = try job(.upload)
        prepared.state = .running
        prepared.prepared = true
        prepared.files = 2
        prepared.totalBytes = 7
        prepared.reservation = 7
        capturing.reservation = 20
        try save([], in: directory, revision: 4)
        try save([prepared, capturing], in: directory, revision: 5, beside: true)
        let restored = try FolderTransferManager(directory: directory)
        XCTAssertNil(restored.activeID)
        XCTAssertFalse(restored.isForeground)
        XCTAssertEqual(restored.items.map(\.state), [.interrupted, .interrupted])
        XCTAssertEqual(restored.items.map(\.canRetry), [true, false])
        XCTAssertEqual(restored.items.map(\.reservation), [7, 20])
        let locations = FolderLocal(root: directory, job: prepared)
        try locations.create()
        let marker = locations.contents.appendingPathComponent("keep")
        try Data([9]).write(to: marker)
        let server = FolderServer(locations)
        restored.setForeground(true, sceneID: UUID())
        XCTAssertNil(restored.activeID)
        XCTAssertThrowsError(try restored.start(XCTUnwrap(restored.items.last), source: nil, service: server))
        XCTAssertThrowsError(try restored.start(prepared, source: nil, service: server), "A stale row cannot replace the restored summary")
        try start(XCTUnwrap(restored.items.first), in: restored, service: server)
        let failed = try await drained(restored, prepared.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertFalse(files.fileExists(atPath: locations.ledger.path))
        XCTAssertEqual(try Data(contentsOf: marker), Data([9]))
        let calls = await server.calls
        XCTAssertFalse(calls.contains(.list("")))
        XCTAssertThrowsError(try restored.completedURL(prepared.id))
    }

    func testRestoreRejectsInvalidPathsCountsTrustAndAggregateReservations() throws {
        let directory = try temporaryFolder()
        let valid = try job()
        var untrusted = FolderTransfer(profile: profile, name: "Bundle", remotePath: remoteFolder, direction: .download)
        untrusted.state = .interrupted
        var incomplete = valid, excessive = valid, tooManyFiles = valid, first = valid, second = try job()
        incomplete.prepared = true
        incomplete.state = .completed
        incomplete.files = 1
        incomplete.discoveryComplete = true
        excessive.bytes = 2
        excessive.totalBytes = 1
        excessive.reservation = 2
        tooManyFiles.files = 100_000
        tooManyFiles.skipped = 1
        first.reservation = UInt64(DownloadManager.maximumStoredBytes)
        second.reservation = 1
        let escaped = FolderTransfer(profile: profile, name: "Bundle", remotePath: "/srv/../Bundle",
                                     direction: .download, trusted: valid.trusted)
        let wrongName = FolderTransfer(profile: profile, name: "café", remotePath: "/srv/cafe\u{301}",
                                       direction: .download, trusted: valid.trusted)
        for rows in [[untrusted], [escaped], [wrongName], [incomplete], [excessive], [tooManyFiles], [valid, valid], [first, second]] {
            try save(rows, in: directory)
            XCTAssertThrowsError(try FolderTransferManager(directory: directory))
        }
        try save([valid], in: directory, revision: .max)
        XCTAssertThrowsError(try FolderTransferManager(directory: directory))
    }

    func testRetainedJobLimitRejectsAdmissionUntilOneRowIsRemoved() async throws {
        let directory = try temporaryFolder(), next = try job()
        let rows = try (0..<100).map { _ in try job() }
        try save(rows + [next], in: directory)
        XCTAssertThrowsError(try FolderTransferManager(directory: directory))
        try save(rows, in: directory)
        let queue = try manager(directory)
        let server = FolderServer(FolderLocal(root: directory, job: next), pages: ["": []])
        XCTAssertThrowsError(try queue.start(next, source: nil, service: server))
        XCTAssertEqual(queue.items.count, 100)
        XCTAssertNil(queue.activeID)
        try await remove(XCTUnwrap(rows.first).id, from: queue)
        XCTAssertEqual(try FolderTransferManager(directory: directory).items.count, 99)
        try start(next, in: queue, service: server)
        let complete = try await drained(queue, next.id)
        XCTAssertEqual(complete.state, .completed, complete.message ?? "")
        XCTAssertEqual(queue.items.count, 100)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: queue.completedURL(next.id).path), [])
    }

    func testRetryRejectsChangedIdentityRouteAndHostKeysBeforeCreatingAService() throws {
        let directory = try temporaryFolder()
        var direct = try job()
        direct.state = .paused
        direct.prepared = true
        let keys = try XCTUnwrap(direct.trusted)
        let other = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        let changed = ServerHostKeys(destination: other)
        var route = profile
        route.jumpHost = JumpHost(host: "jump.invalid", username: "café", identityID: UUID())
        let via = ServerHostKeys(destination: keys.destination, jumpHost: other)
        let routed = FolderTransfer(profile: route, name: direct.name, remotePath: remoteFolder, direction: .upload,
                                    state: .interrupted, prepared: true, trusted: via)
        try save([direct, routed], in: directory)
        let queue = try FolderTransferManager(directory: directory)
        let service = try unusedTransport()
        var renamed = profile, rekeyed = profile, changedHop = route
        renamed.username = "cafe\u{301}"
        rekeyed.identityID = UUID()
        changedHop.jumpHost?.username = "cafe\u{301}"
        XCTAssertEqual(renamed, profile, "Swift considers these different SSH account byte strings equivalent")
        XCTAssertTrue(direct.matches(profile, trusted: keys))
        XCTAssertTrue(routed.matches(route, trusted: via))
        let replacedHop = ServerHostKeys(destination: keys.destination, jumpHost: keys.destination)
        for (id, candidate, trusted) in [(direct.id, renamed, keys), (direct.id, rekeyed, keys), (direct.id, profile, changed),
                                         (routed.id, changedHop, via), (routed.id, route, replacedHop), (routed.id, profile, keys)] {
            XCTAssertThrowsError(try queue.retry(id, profile: candidate, trusted: trusted, service: service)) { error in
                guard case FolderTransferFailure.changed = error else { return XCTFail("Wrong rejection: \(error)") }
            }
        }
        XCTAssertEqual(queue.items, [direct, routed])
        XCTAssertNil(queue.activeID)
    }

    func testPublicAdmissionRefusesAliasesAndOutOfRootSelectionsBeforeCreatingAService() throws {
        let queue = try FolderTransferManager(directory: temporaryURL()), service = try unusedTransport()
        let keys = try XCTUnwrap(job().trusted)
        let entries = [
            RemoteEntry(name: "Bundle", path: remoteFolder, kind: .file),
            RemoteEntry(name: "Bundle", path: remoteFolder, kind: .directory, link: .broken),
            RemoteEntry(name: "Bundle", path: remoteFolder, kind: .directory, exportFilename: "alias"),
            RemoteEntry(name: "Bundle", path: remoteFolder, kind: .directory, navigationRoot: "/srv"),
            RemoteEntry(name: "Bundle", path: remoteFolder, kind: .directory, canonicalRoot: "/srv/Other")
        ]
        for entry in entries {
            XCTAssertThrowsError(try queue.download(profile: profile, entry: entry, trusted: keys, service: service)) { error in
                guard case FolderTransferFailure.invalid = error else { return XCTFail("Wrong rejection: \(error)") }
            }
        }
        XCTAssertTrue(queue.items.isEmpty)
        XCTAssertNil(queue.activeID)
    }

    func testAdmissionWriteFailureCannotLaunchAWorkerOrLeaveAnActiveSlot() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations)
        let queue = try manager(directory)
        queue.writeList = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertThrowsError(try queue.start(item, source: nil, service: server))
        XCTAssertNotNil(queue.persistenceError)
        XCTAssertNil(queue.activeID)
        XCTAssertFalse(files.fileExists(atPath: locations.directory.path))
        let calls = await server.calls
        XCTAssertTrue(calls.isEmpty)
        let restored = try FolderTransferManager(directory: directory)
        XCTAssertNil(restored.activeID)
        XCTAssertFalse(restored.items.contains { $0.canRetry })
    }

    func testFailureSavingPreparedCaptureStopsBeforeTheFirstRemoteMutation() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let original = source.appendingPathComponent("picked")
        try Data([4, 2]).write(to: original)
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations)
        let queue = try manager(directory)
        let write = queue.writeList
        var rejected = false
        queue.writeList = { data, url in
            let saved = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: data)
            if saved.items.first?.state == .running, saved.items.first?.prepared == true {
                rejected = true
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try write(data, url)
        }
        try start(item, source: source, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertTrue(rejected)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNotNil(failed.message)
        let calls = await server.calls
        XCTAssertFalse(calls.contains(where: \.createsOrWrites))
        XCTAssertEqual(try Data(contentsOf: original), Data([4, 2]))
        XCTAssertEqual(try FolderTransferManager(directory: directory).items, [failed])
    }

    private func downloadWithRejectedFinalSave(in queue: FolderTransferManager, directory: URL,
                                               allowingFallback: Bool) async throws -> FolderTransfer {
        let item = try job(), locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, pages: ["": [[listed("file", size: 2)]]], files: ["file": Data([0, 7])])
        let fallback = directory.appendingPathComponent("folders.unsaved.json")
        let marker = fallback.appendingPathComponent("occupied")
        let write = queue.writeList
        defer { queue.writeList = write }
        queue.writeList = { bytes, url in
            let saved = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: bytes)
            guard saved.items.contains(where: { $0.id == item.id && $0.state == .completed }) else {
                try write(bytes, url)
                return
            }
            if !allowingFallback {
                // A non-empty directory rejects the atomic replacement without
                // relying on device permissions or actual disk exhaustion.
                try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: false)
                try Data([3]).write(to: marker)
            }
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try start(item, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNotNil(failed.message)
        XCTAssertNotNil(queue.persistenceError)
        XCTAssertThrowsError(try queue.completedURL(item.id))
        if !allowingFallback {
            XCTAssertEqual(try Data(contentsOf: marker), Data([3]))
            try files.removeItem(at: fallback)
        }
        return failed
    }

    func testKeepingDownloadsAcrossUploadRetirementPromotesOnlyStoredCompletions() async throws {
        for stored in [true, false] {
            let directory = temporaryURL(), queue = try manager(directory), source = try temporaryFolder()
            let upload = try job(.upload), paths = FolderLocal(root: directory, job: upload)
            let server = FolderServer(paths)
            try Data([1]).write(to: source.appendingPathComponent("lost"))
            await server.loseReply(for: "lost")
            try start(upload, source: source, in: queue, service: server)
            let held = try await drained(queue, upload.id)
            XCTAssertEqual(held.awaitingConfirmation, 1)
            let download = try await downloadWithRejectedFinalSave(in: queue, directory: directory, allowingFallback: stored)
            XCTAssertEqual(download.profile, held.profile)
            func checkKeptDownload(_ manager: FolderTransferManager) throws {
                let row = try XCTUnwrap(manager.items.first { $0.id == download.id })
                if stored {
                    XCTAssertEqual(row.state, .completed)
                    let url = try manager.completedURL(download.id)
                    XCTAssertEqual(try Data(contentsOf: url.appendingPathComponent("file")), Data([0, 7]))
                } else {
                    XCTAssertNotEqual(row.state, .completed)
                    XCTAssertThrowsError(try manager.completedURL(download.id))
                }
            }
            try checkKeptDownload(FolderTransferManager(directory: directory))
            // Delete Connection and Keep Downloads selects only the upload.
            // Use the original manager, still displaying the failed primary save.
            try queue.remove([upload.id])
            XCTAssertNil(queue.persistenceError)
            XCTAssertTrue(queue.items.contains { $0.id == upload.id && $0.isRetiring })
            try checkKeptDownload(queue)
            try checkKeptDownload(FolderTransferManager(directory: directory))
            try await waitUntil("upload cleanup to save the remaining row") { queue.items.map(\.id) == [download.id] }
            XCTAssertFalse(files.fileExists(atPath: paths.directory.path))
            try checkKeptDownload(queue)
            try checkKeptDownload(FolderTransferManager(directory: directory))
        }
    }

    func testRejectedRetryKeepsTheCompletedFallbackForAnotherSaveOrUploadRetirement() async throws {
        for retireUpload in [false, true] {
            let directory = temporaryURL(), queue = try manager(directory)
            var uploadID: UUID?
            if retireUpload {
                let upload = try job(.upload), source = try temporaryFolder()
                let server = FolderServer(FolderLocal(root: directory, job: upload))
                try Data([1]).write(to: source.appendingPathComponent("lost"))
                await server.loseReply(for: "lost")
                try start(upload, source: source, in: queue, service: server)
                let stopped = try await drained(queue, upload.id)
                XCTAssertEqual(stopped.awaitingConfirmation, 1)
                uploadID = stopped.id
            }
            let download = try await downloadWithRejectedFinalSave(in: queue, directory: directory, allowingFallback: true)
            XCTAssertTrue(download.canRetry)
            let server = FolderServer(FolderLocal(root: directory, job: download))
            let fallback = directory.appendingPathComponent("folders.unsaved.json")
            let original = try Data(contentsOf: fallback)
            let write = queue.writeList
            var attempted: [FolderTransfer.State] = []
            queue.writeList = { bytes, _ in
                let saved = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: bytes)
                attempted += saved.items.filter { $0.id == download.id }.map(\.state)
                throw CocoaError(.fileWriteOutOfSpace)
            }
            XCTAssertThrowsError(try queue.start(download, source: nil, service: server)) { error in
                guard case FolderTransferFailure.save = error else { return XCTFail("Wrong rejection: \(error)") }
            }
            queue.writeList = write
            XCTAssertEqual(attempted, [.completed])
            XCTAssertNil(queue.activeID)
            XCTAssertNotNil(queue.persistenceError)
            XCTAssertEqual(queue.items.first { $0.id == download.id }, download)
            XCTAssertThrowsError(try queue.completedURL(download.id))
            XCTAssertEqual(try Data(contentsOf: fallback), original)
            func exportedBytes(_ manager: FolderTransferManager) throws -> Data {
                try Data(contentsOf: manager.completedURL(download.id).appendingPathComponent("file"))
            }
            XCTAssertEqual(try exportedBytes(FolderTransferManager(directory: directory)), Data([0, 7]))

            if let uploadID {
                try queue.remove([uploadID])
                XCTAssertEqual(try exportedBytes(queue), Data([0, 7]))
                try await waitUntil("the kept download to survive upload cleanup") { queue.items.map(\.id) == [download.id] }
            } else {
                try start(download, in: queue, service: server)
            }
            XCTAssertNil(queue.activeID)
            XCTAssertNil(queue.persistenceError)
            XCTAssertFalse(files.fileExists(atPath: fallback.path))
            XCTAssertEqual(try exportedBytes(queue), Data([0, 7]))
            XCTAssertEqual(try exportedBytes(FolderTransferManager(directory: directory)), Data([0, 7]))
            let calls = await server.calls
            XCTAssertTrue(calls.isEmpty, "Both Retry attempts should only retry the primary save")
        }
    }

    func testLaterCheckpointsCarryTheFallbackResultUntilExplicitRemoval() async throws {
        for anotherSave in [false, true] {
            let directory = temporaryURL(), queue = try manager(directory)
            let download = try await downloadWithRejectedFinalSave(in: queue, directory: directory, allowingFallback: true)
            let paths = FolderLocal(root: directory, job: download)
            if anotherSave {
                let refused = try job(), write = queue.writeList
                queue.writeList = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
                XCTAssertThrowsError(try queue.start(refused, source: nil, service: FolderServer(FolderLocal(root: directory, job: refused))))
                queue.writeList = write
                XCTAssertNotNil(queue.persistenceError)
                XCTAssertThrowsError(try queue.completedURL(download.id))
                XCTAssertEqual(try FolderTransferManager(directory: directory).completedURL(download.id), paths.payload)

                let next = try job(), server = FolderServer(FolderLocal(root: directory, job: next), pages: ["": []])
                try start(next, in: queue, service: server)
                XCTAssertNil(queue.persistenceError)
                XCTAssertEqual(try queue.completedURL(download.id), paths.payload)
                _ = try await drained(queue, next.id)
            }
            try queue.remove(download.id)
            XCTAssertTrue(queue.items.contains { $0.id == download.id && $0.isRetiring })
            XCTAssertThrowsError(try queue.completedURL(download.id))
            try await waitUntil("explicit removal of the saved result") { !queue.items.contains { $0.id == download.id } }
            XCTAssertFalse(files.fileExists(atPath: paths.directory.path))
            XCTAssertFalse(try FolderTransferManager(directory: directory).items.contains { $0.id == download.id })
        }
    }

    func testFinalSaveFailureBlocksExportUntilTheNewerDurableCopyIsReopened() async throws {
        let directory = temporaryURL(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations, pages: ["": [[listed("file", size: 2)]]],
                                  files: ["file": Data([0, 7])], holding: [.finish])
        let queue = try manager(directory)
        let write = queue.writeList
        queue.writeList = { data, url in
            let saved = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: data)
            if saved.items.first?.state == .completed { throw CocoaError(.fileWriteOutOfSpace) }
            try write(data, url)
        }
        try start(item, in: queue, service: server)
        try await waitFor(.finish, on: server, in: queue)
        XCTAssertEqual(queue.activeID, item.id)
        XCTAssertThrowsError(try queue.completedURL(item.id))
        await server.unblock(.finish)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNotNil(queue.persistenceError)
        XCTAssertThrowsError(try queue.completedURL(item.id))
        let restored = try FolderTransferManager(directory: directory)
        XCTAssertEqual(restored.items.first?.state, .completed)
        let payload = try restored.completedURL(item.id)
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("file")), Data([0, 7]))

        // The saved success flag alone cannot authorise exporting a replacement link.
        let outside = try temporaryFolder()
        try files.moveItem(at: payload, to: locations.contents.appendingPathComponent("original"))
        try files.createSymbolicLink(at: payload, withDestinationURL: outside)
        XCTAssertThrowsError(try restored.completedURL(item.id))
    }
}

// MARK: Private storage recovery

extension FolderTransferManagerTests {
    /// Only mutate a closed fixture. An ordinary SQLite connection exercises the real on-disk
    /// schema, including constraints, without making the app's ledger API accept invalid rows.
    private func editLedger(_ locations: FolderLocal, _ sql: String) throws {
        let url = locations.ledger.appendingPathComponent("members.sqlite")
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        XCTAssertEqual(result, SQLITE_OK)
        let db = try XCTUnwrap(handle)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        XCTAssertEqual(sqlite3_changes(db), 1, sql)
    }

    func testLedgerBoundsDiagnosticBytesOnWriteAndRefusesOversizedStoredText() throws {
        let locations = FolderLocal(root: try temporaryFolder(), job: try job())
        try locations.create()
        let store = try FolderLedger(directory: locations.ledger, create: true)
        let combining = "a" + String(repeating: "\u{301}", count: 3000)
        let exact = "a\0" + String(repeating: "b", count: 4094)
        try store.apply(inserting: [.init(path: "shortened", kind: .file, state: .failed, problem: combining),
                                     .init(path: "exact", kind: .file, state: .failed, problem: exact)])
        try store.close()
        let shortened = try XCTUnwrap(member("shortened", in: locations).problem)
        XCTAssertTrue(shortened.utf8.elementsEqual(combining.utf8.prefix(4095)))
        XCTAssertEqual(try member("exact", in: locations).problem, exact)
        try editLedger(locations, "UPDATE members SET problem=CAST(zeroblob(4097) AS TEXT) WHERE path='exact'")
        XCTAssertThrowsError(try FolderLedger(directory: locations.ledger, create: false))
    }

    private func restart(_ item: FolderTransfer, in directory: URL, using server: FolderServer) async throws
        -> (FolderTransferManager, FolderTransfer) {
        try save([item], in: directory)
        let queue = try manager(directory)
        try start(XCTUnwrap(queue.items.first), in: queue, service: server)
        let result = try await drained(queue, item.id)
        return (queue, result)
    }

    @discardableResult
    private func expectRejectedRestore(_ item: FolderTransfer, in directory: URL,
                                       file: StaticString = #filePath, line: UInt = #line) async throws -> FolderTransferManager {
        let server = FolderServer(FolderLocal(root: directory, job: item), pages: ["": []])
        let (queue, result) = try await restart(item, in: directory, using: server)
        var expected = item
        expected.state = .failed
        expected.message = result.message
        XCTAssertNotNil(result.message, file: file, line: line)
        XCTAssertEqual(result, expected, "A rejected ledger replaced the saved summary", file: file, line: line)
        XCTAssertEqual(try FolderTransferManager(directory: directory).items.first, result, file: file, line: line)
        XCTAssertThrowsError(try queue.completedURL(item.id), file: file, line: line)
        let calls = await server.calls
        XCTAssertEqual(calls, [.prepare, .finish], file: file, line: line)
        return queue
    }

    /// Save a real interrupted download just before UUID cleanup. The final and partial are
    /// independent names of the same file, so a damaged fixture can remove either one.
    private func downloadCheckpoint(in directory: URL, fileState: FolderMember.State? = .complete,
                                    sealed: Bool = true) throws -> (FolderTransfer, FolderLocal) {
        var item = try job()
        item.prepared = true
        item.state = .interrupted
        item.discoveryComplete = sealed
        let locations = FolderLocal(root: directory, job: item)
        try locations.create()
        try files.createDirectory(at: locations.payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try files.protect(locations.payload)
        let attributes = try files.attributesOfItem(atPath: locations.payload.path)
        let inode = try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber)
        let root = FolderMember(path: "", kind: .directory, state: .started, versionSize: inode.uint64Value)
        let store = try FolderLedger(directory: locations.ledger, create: true)
        try store.apply(inserting: [root])
        var file = FolderMember(path: "file", kind: .file, size: 3, modifiedAt: memberDate)
        try store.discover(fileState == nil ? [] : [file], in: root, pass: UUID(), finishing: sealed)
        if let fileState {
            item.files = 1
            item.totalBytes = 3
            item.reservation = 3
            if fileState == .complete {
                try Data([1, 2, 3]).write(to: locations.partial(file), options: [.protected])
                let proof = try locations.downloadParent(of: file, in: store)
                XCTAssertEqual(try locations.published(file, publish: true, date: file.modifiedAt, parent: proof), 3)
                try assertDated(locations.file(file))
                file.state = .complete
                file.bytes = 3
                file.versionSize = file.size
                file.versionDate = file.modifiedAt
                try store.apply(replacing: [file])
                item.completedFiles = 1
                item.bytes = 3
            }
        }
        try store.close()
        return (item, locations)
    }

    func testPreparedUploadRejectsTrailingDeletionChangedSizeAndLostCommitWithoutRemoteWrites() async throws {
        let changes: [String?] = ["DELETE FROM members WHERE path='file'", "UPDATE members SET size='2' WHERE path='file'", nil]
        for damage in changes {
            let directory = try temporaryFolder()
            var item = try job(.upload)
            item.prepared = true
            item.state = .interrupted
            item.discoveryComplete = true
            item.files = 1
            item.totalBytes = 3
            item.reservation = 3
            let locations = FolderLocal(root: directory, job: item)
            try locations.create()
            try files.createDirectory(at: locations.payload, withIntermediateDirectories: false)
            let file = FolderMember(path: "file", kind: .file, size: 3, modifiedAt: memberDate)
            try Data([7, 8, 9]).write(to: locations.file(file), options: [.protected])
            let store = try FolderLedger(directory: locations.ledger, create: true)
            let root = FolderMember(path: "", kind: .directory)
            try store.apply(inserting: [root, file])
            var capture = FolderUploadCapture.Builder()
            capture.append(root)
            capture.append(file)
            item.uploadCapture = capture.finish(for: item, bytes: item.totalBytes, skipped: item.skipped)
            try store.close()
            if let damage { try editLedger(locations, damage) }
            else {
                item.completedFiles = 1
                item.bytes = 3
            }
            try await expectRejectedRestore(item, in: directory)
            XCTAssertEqual(try Data(contentsOf: locations.file(file)), Data([7, 8, 9]))
        }
    }

    func testPreparedUploadBindsEmptyDirectoriesAndAcceptsAGenuinelyEmptyRoot() async throws {
        for hasChild in [false, true] {
            let directory = try temporaryFolder(), source = try temporaryFolder(), item = try job(.upload)
            if hasChild {
                try files.createDirectory(at: source.appendingPathComponent("empty-A"), withIntermediateDirectories: false)
            }
            let queue = try manager(directory), locations = FolderLocal(root: directory, job: item)
            let server = FolderServer(locations, holding: [.create("")])
            try start(item, source: source, in: queue, service: server)
            try await waitFor(.create(""), on: server, in: queue)
            queue.pause(item.id)
            await server.unblock(.create(""))
            let saved = try await drained(queue, item.id)
            XCTAssertEqual(saved.state, .paused)
            XCTAssertTrue(saved.prepared)
            XCTAssertEqual(saved.files, 0)
            XCTAssertEqual(saved.totalBytes, 0)
            XCTAssertEqual(saved.uploadCapture?.members, hasChild ? 2 : 1)
            XCTAssertEqual(try manager(directory).items.first, saved)
            try FolderLedger(directory: locations.ledger, restoring: saved).close()
            if hasChild {
                try editLedger(locations, "DELETE FROM members WHERE path='empty-A'")
                try await expectRejectedRestore(saved, in: directory)
                XCTAssertEqual(try files.contentsOfDirectory(atPath: locations.payload.path), ["empty-A"])
            } else {
                let retry = FolderServer(locations)
                let (_, result) = try await restart(saved, in: directory, using: retry)
                XCTAssertEqual(result.state, .completed, result.message ?? "")
                XCTAssertEqual(result.uploadCapture, saved.uploadCapture)
                let calls = await retry.calls
                XCTAssertEqual(calls.filter(\.createsOrWrites), [.create(""), .establish("")])
            }
        }
    }

    func testTableOnlyPathOrUUIDDamageIsRejectedBeforePublicationWithEitherSchema() async throws {
        for version in [1, 2] {
            for changePath in [true, false] {
                let directory = try temporaryFolder()
                var item = try job(.upload)
                item.prepared = true
                item.state = .interrupted
                item.discoveryComplete = true
                let locations = FolderLocal(root: directory, job: item)
                try locations.create()
                let root = FolderMember(path: "", kind: .directory)
                let id = try XCTUnwrap(UUID(uuidString: "864DCE2C-6429-4D50-AC32-4D550D12844A"))
                let child = FolderMember(id: id, path: "empty-A", kind: .directory)
                try files.createDirectory(at: locations.payload.appendingPathComponent(child.path),
                                          withIntermediateDirectories: true)
                if version == 1 { try FolderLedgerFixture.createVersionOne(in: locations.ledger) }
                let ledger = try FolderLedger(directory: locations.ledger, create: version == 2)
                try ledger.apply(inserting: [root, child])
                var capture = FolderUploadCapture.Builder()
                capture.append(root)
                capture.append(child)
                item.uploadCapture = capture.finish(for: item, bytes: 0, skipped: 0)
                try ledger.close()
                try FolderLedger(directory: locations.ledger, restoring: item).close()

                // Only the table record has adjacent UUID, path and kind fields. A SQL UPDATE
                // would also repair the v1 indexes and would miss the table-only failure.
                let database = locations.ledger.appendingPathComponent("members.sqlite")
                var contents = try Data(contentsOf: database)
                let fields = Data((id.uuidString + child.path + child.kind.rawValue).utf8)
                let row = try XCTUnwrap(contents.range(of: fields))
                let offset = row.lowerBound + id.uuidString.utf8.count + (changePath ? child.path.utf8.count : 0) - 1
                XCTAssertEqual(contents[offset], 0x41)
                contents[offset] ^= 0x02 // A to C leaves either name or canonical UUID valid.
                let file = try FileHandle(forWritingTo: database)
                try file.seek(toOffset: UInt64(offset))
                try file.write(contentsOf: Data([contents[offset]]))
                try file.close()
                // Check the ledger alone first so that the parent's independent proof cannot
                // mask a regression in either the durable indexes or their replacement.
                XCTAssertThrowsError(try FolderLedger(directory: locations.ledger, create: false)) { error in
                    guard case FolderLedger.Failure.invalidLedger = error else { return XCTFail("\(error)") }
                }
                try await expectRejectedRestore(item, in: directory)
                XCTAssertEqual(try files.contentsOfDirectory(atPath: locations.payload.path), [child.path])
                XCTAssertEqual(try Data(contentsOf: database), contents)
            }
        }
    }

    func testReviewAndRetryRequireTheWholePreparedTreeEvenOutsideTheUnresolvedFiles() async throws {
        let directory = try temporaryFolder(), source = try temporaryFolder(), item = try job(.upload)
        try files.createDirectory(at: source.appendingPathComponent("empty-A"), withIntermediateDirectories: false)
        try Data([1, 2, 3]).write(to: source.appendingPathComponent("lost"))
        let queue = try manager(directory), locations = FolderLocal(root: directory, job: item)
        let server = FolderServer(locations)
        await server.loseReply(for: "lost")
        try start(item, source: source, in: queue, service: server)
        let saved = try await drained(queue, item.id)
        XCTAssertEqual(saved.awaitingConfirmation, 1)
        XCTAssertEqual(saved.uploadCapture?.members, 3)
        let review = try await queue.reviewUpload(item.id)
        XCTAssertEqual(review.entries.map(\.path), ["lost"])

        @MainActor func reject(_ candidate: FolderTransfer) async throws {
            try save([candidate], in: directory)
            let restored = try manager(directory)
            do {
                _ = try await restored.reviewUpload(candidate.id)
                XCTFail("A reduced or unverified capture authorised a review")
            } catch FolderLedger.Failure.invalidLedger {}
            try await expectRejectedRestore(candidate, in: directory)
            XCTAssertTrue(files.fileExists(atPath: locations.payload.appendingPathComponent("empty-A").path))
            XCTAssertEqual(try Data(contentsOf: locations.payload.appendingPathComponent("lost")), Data([1, 2, 3]))
        }

        var missing = saved
        missing.uploadCapture = nil
        try await reject(missing)
        var wrongBudget = saved
        wrongBudget.reservation += 1
        try await reject(wrongBudget)
        // A normal UPDATE maintains the v1 indexes and leaves all counts, bytes, publications and
        // staged names untouched. The immutable parent evidence must still reject this change.
        try editLedger(locations, "UPDATE members SET modified=modified+1 WHERE path='empty-A'")
        try await reject(saved)
    }

    func testUploadCaptureBindsRawBytesOrderOptionalFieldsAndIdentityButIgnoresProgress() throws {
        let item = try job(.upload)
        let root = FolderMember(path: "", kind: .directory)
        let file = FolderMember(path: "caf\u{e9}", kind: .file, size: 0, modifiedAt: memberDate)
        func proof(_ members: [FolderMember], bytes: UInt64 = 0, skipped: Int = 0) -> FolderUploadCapture {
            var capture = FolderUploadCapture.Builder()
            for member in members { capture.append(member) }
            return capture.finish(for: item, bytes: bytes, skipped: skipped)
        }
        let saved = proof([root, file])
        XCTAssertNotEqual(saved, proof([file, root]))
        XCTAssertNotEqual(saved, proof([root, file], bytes: 1))
        XCTAssertNotEqual(saved, proof([root, file], skipped: 1))
        for other in [
            FolderMember(id: file.id, path: "cafe\u{301}", kind: .file, size: 0, modifiedAt: memberDate),
            FolderMember(path: file.path, kind: .file, size: 0, modifiedAt: memberDate),
            FolderMember(id: file.id, path: file.path, kind: .directory, size: 0, modifiedAt: memberDate),
            FolderMember(id: file.id, path: file.path, kind: .file, modifiedAt: memberDate),
            FolderMember(id: file.id, path: file.path, kind: .file, size: 0),
            FolderMember(id: file.id, path: file.path, kind: .file, size: 0, modifiedAt: memberDate.addingTimeInterval(0.25))
        ] {
            XCTAssertNotEqual(saved, proof([root, other]))
        }
        var published = file
        published.state = .confirmed
        published.versionSize = file.size
        published.versionDate = file.modifiedAt
        XCTAssertEqual(saved, proof([root, published]))
    }

    func testRecoveryRefusesUnlinkedChildrenAndUnsealedEmptyDirectoriesBeforeCleanup() async throws {
        let directory = try temporaryFolder()
        let (item, locations) = try downloadCheckpoint(in: directory, sealed: false)
        let file = try member("file", in: locations)
        try editLedger(locations, """
            UPDATE members SET discoveredIn=NULL, seenPass=NULL, firstSize=NULL, firstModified=NULL WHERE path='file'
            """)
        try await expectRejectedRestore(item, in: directory)
        XCTAssertEqual(try Data(contentsOf: locations.partial(file)), Data([1, 2, 3]))

        let other = try temporaryFolder()
        let (empty, storage) = try downloadCheckpoint(in: other, fileState: nil)
        try editLedger(storage, "UPDATE members SET sealedPass=NULL WHERE path=''")
        try await expectRejectedRestore(empty, in: other)
    }

    func testAlreadyLinkedDownloadCanRecoverWithoutAllocatingItsPayloadTwice() async throws {
        let reserve = Int64(DownloadManager.reservedDeviceBytes)
        for published in [true, false] {
            let directory = try temporaryFolder()
            let (checkpoint, locations) = try downloadCheckpoint(in: directory)
            var item = checkpoint
            item.completedFiles = 0
            item.bytes = 0
            try editLedger(locations, "UPDATE members SET state='started', bytes='0' WHERE path='file'")
            let file = try member("file", in: locations)
            let partial = locations.partial(file), final = locations.file(file)
            let held = try inode(of: partial)
            if !published { try files.removeItem(at: final) }
            try save([item], in: directory)
            let queue = try manager(directory), server = FolderServer(locations)
            queue.availableBytes = { _ in reserve + 2 }
            try start(XCTUnwrap(queue.items.first), in: queue, service: server)
            let result = try await drained(queue, item.id)
            let calls = await server.calls
            XCTAssertEqual(calls, [.prepare, .finish])
            XCTAssertEqual(result.totalBytes, 3)
            if published {
                XCTAssertEqual(result.state, .completed, result.message ?? "")
                XCTAssertEqual(result.completedFiles, 1)
                XCTAssertEqual(result.bytes, 3)
                XCTAssertEqual(try member("file", in: locations).state, .complete)
                XCTAssertEqual(try inode(of: final), held)
                try assertDated(final)
                XCTAssertEqual(try Data(contentsOf: final), Data([1, 2, 3]))
                XCTAssertFalse(files.fileExists(atPath: partial.path))
                let attributes = try files.attributesOfItem(atPath: final.path)
                XCTAssertEqual((attributes[.referenceCount] as? NSNumber)?.intValue, 1)
                XCTAssertEqual(try queue.completedURL(item.id), locations.payload)
            } else {
                XCTAssertEqual(result.state, .failed)
                XCTAssertEqual(result.message, FolderTransferFailure.space.localizedDescription)
                XCTAssertEqual(result.completedFiles, 0)
                XCTAssertEqual(result.bytes, 0)
                XCTAssertEqual(try inode(of: partial), held)
                XCTAssertFalse(files.fileExists(atPath: final.path))
                XCTAssertThrowsError(try queue.completedURL(item.id))
            }
        }
    }

    func testDownloadRecoveryRequiresKnownMembershipAndCommittedCountsButAllowsNewerLedgerAndLiveProgress() async throws {
        for damage in ["count", "size", "committed", "identity"] {
            let directory = try temporaryFolder()
            let (saved, locations) = try downloadCheckpoint(in: directory, sealed: false)
            var item = saved
            switch damage {
            case "count": item.files = 2
            case "size": item.totalBytes = 4
            case "committed": try editLedger(locations, "UPDATE members SET state='started', bytes='0' WHERE path='file'")
            default: try editLedger(locations, "UPDATE members SET versionSize=NULL WHERE path=''")
            }
            try await expectRejectedRestore(item, in: directory)
            XCTAssertTrue(files.fileExists(atPath: locations.partial(try member("file", in: locations)).path))
        }

        let directory = try temporaryFolder()
        let (checkpoint, storage) = try downloadCheckpoint(in: directory)
        var behind = checkpoint
        behind.files = 0
        behind.completedFiles = 0
        behind.bytes = 0
        behind.totalBytes = 0
        behind.discoveryComplete = false
        let server = FolderServer(storage)
        let (_, advanced) = try await restart(behind, in: directory, using: server)
        XCTAssertEqual(advanced.state, .completed)
        XCTAssertEqual(advanced.completedFiles, 1)
        XCTAssertEqual(advanced.bytes, 3)
        let calls = await server.calls
        XCTAssertEqual(calls, [.prepare, .finish])

        let other = try temporaryFolder()
        let (pending, paths) = try downloadCheckpoint(in: other, fileState: .pending)
        var live = pending
        live.bytes = 2
        let transport = FolderServer(paths, files: ["file": Data([1, 2, 3])])
        let (_, finished) = try await restart(live, in: other, using: transport)
        XCTAssertEqual(finished.state, .completed)
        XCTAssertEqual(finished.completedFiles, 1)
        XCTAssertEqual(finished.bytes, 3)
    }

    func testInvalidCommittedByteCountLeavesOtherJobsAndRemovalUsable() async throws {
        let directory = try temporaryFolder()
        let (item, locations) = try downloadCheckpoint(in: directory)
        try editLedger(locations, "UPDATE members SET bytes='4' WHERE path='file'")
        let queue = try await expectRejectedRestore(item, in: directory)
        XCTAssertTrue(files.fileExists(atPath: locations.partial(try member("file", in: locations)).path))
        let next = try job()
        let server = FolderServer(FolderLocal(root: directory, job: next), pages: ["": []])
        try start(next, in: queue, service: server)
        let finished = try await drained(queue, next.id)
        XCTAssertEqual(finished.state, .completed)
        XCTAssertNil(queue.persistenceError)
        try await remove(item.id, from: queue)
        XCTAssertEqual(try FolderTransferManager(directory: directory).items, [finished])
    }

    func testRestoreChecksPerFileBytesEvenWhenTheTotalsBalance() throws {
        let locations = FolderLocal(root: try temporaryFolder(), job: try job(.upload))
        try locations.create()
        let store = try FolderLedger(directory: locations.ledger, create: true)
        try store.apply(inserting: [.init(path: "", kind: .directory, state: .complete),
                                     .init(path: "under", kind: .file, size: 1, state: .complete, bytes: 0),
                                     .init(path: "over", kind: .file, size: 1, state: .complete, bytes: 2)])
        try store.close()
        let candidate = try FolderLedger(directory: locations.ledger, create: false)
        XCTAssertEqual(try candidate.totals().listedBytes, try candidate.totals().completedBytes)
        XCTAssertThrowsError(try candidate.validateForRestore(direction: .upload))
    }

    private enum DirectoryStop: CaseIterable { case created, committed, renamed }

    private func inode(of url: URL) throws -> UInt64 {
        let attributes = try files.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value
    }

    private func interruptedDirectory(in directory: URL, nested: Bool, after stop: DirectoryStop) throws
        -> (FolderTransfer, FolderLocal, FolderMember, UInt64) {
        var item = try job()
        item.prepared = true
        item.state = .interrupted
        let locations = FolderLocal(root: directory, job: item)
        try locations.create()
        let store = try FolderLedger(directory: locations.ledger, create: true)
        var target = FolderMember(path: "", kind: .directory)
        try store.apply(inserting: [target])
        if nested {
            var root = target
            root.versionSize = try locations.stageDirectory(root)
            root.state = .started
            try store.apply(replacing: [root])
            try locations.publishDirectory(root, parent: locations.downloadParent(of: root, in: store))
            target = FolderMember(path: "child", kind: .directory)
            try store.discover([target], in: root, pass: UUID(), finishing: true)
        }
        let privateURL = locations.partial(target)
        let identity: UInt64
        if stop == .created {
            // Simulate a kill immediately after mkdir, even before an explicit protection call.
            try files.createDirectory(at: privateURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            identity = try inode(of: privateURL)
        } else {
            identity = try locations.stageDirectory(target)
            try assertProtected(privateURL)
            target.state = .started
            target.versionSize = identity
            try store.apply(replacing: [target])
            if stop == .renamed {
                try locations.publishDirectory(target, parent: locations.downloadParent(of: target, in: store))
            }
        }
        try store.close()
        return (item, locations, target, identity)
    }

    func testRootAndNestedDirectoryRecoveryBeforeIdentityAfterCommitAndAfterRename() async throws {
        for nested in [false, true] {
            for stop in DirectoryStop.allCases {
                let directory = try temporaryFolder()
                let (item, locations, target, identity) = try interruptedDirectory(in: directory, nested: nested, after: stop)
                let final = nested ? locations.file(target) : locations.payload
                XCTAssertEqual(files.fileExists(atPath: final.path), stop == .renamed)
                let server = FolderServer(locations, pages: [target.path: []])
                let (queue, result) = try await restart(item, in: directory, using: server)
                XCTAssertEqual(result.state, .completed, "\(nested), \(stop), \(result.message ?? "")")
                XCTAssertNoThrow(try queue.completedURL(item.id))
                XCTAssertEqual(try inode(of: final), identity)
                XCTAssertEqual(try member(target.path, in: locations).versionSize, identity)
                XCTAssertEqual(try member(target.path, in: locations).state, .complete)
                XCTAssertTrue(try files.contentsOfDirectory(atPath: locations.partials.path).isEmpty)
                try assertProtected(final)
                let calls = await server.calls
                XCTAssertEqual(calls, [.prepare, .list(target.path), .finish])
            }
        }
    }

    func testBusyIdentityCommitLeavesOnlyAPrivateDirectoryAndRetryPublishesThatInode() async throws {
        let directory = try temporaryFolder(), item = try job()
        let locations = FolderLocal(root: directory, job: item)
        let queue = try manager(directory)
        let server = FolderServer(locations, pages: ["": []])
        let write = queue.writeList
        var reader: OpaquePointer?
        defer { sqlite3_close(reader) }
        // The first prepared save is after root insertion and before discovery. Hold a DELETE
        // journal reader until the subsequent identity COMMIT returns SQLITE_BUSY and rolls back.
        queue.writeList = { data, url in
            try write(data, url)
            guard reader == nil, let saved = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: data).items.first,
                  saved.prepared, saved.state == .running else { return }
            let database = locations.ledger.appendingPathComponent("members.sqlite")
            // On macOS a read-only descriptor can make the writer's BEGIN IMMEDIATE fail
            // with SQLITE_IOERR_LOCK (EBADF). Restrict the reader at the SQL level instead.
            XCTAssertEqual(sqlite3_open_v2(database.path, &reader, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
            let read = "PRAGMA query_only=ON; BEGIN; SELECT * FROM members"
            XCTAssertEqual(sqlite3_exec(reader, read, nil, nil, nil), SQLITE_OK)
        }
        try start(item, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNil(queue.persistenceError, "A queue write error would replace the worker's failure")
        XCTAssertEqual(failed.message, FolderLedger.Failure.database(SQLITE_BUSY).errorDescription,
                       "The held reader should prevent the directory identity commit")
        let heldReader = try XCTUnwrap(reader)
        XCTAssertEqual(sqlite3_txn_state(heldReader, "main"), SQLITE_TXN_READ)
        XCTAssertEqual(sqlite3_close(heldReader), SQLITE_OK)
        reader = nil
        queue.writeList = write
        let root = try member("", in: locations)
        XCTAssertNil(root.versionSize)
        XCTAssertEqual(root.state, .pending)
        XCTAssertFalse(files.fileExists(atPath: locations.payload.path))
        let privateID = try inode(of: locations.partial(root))
        let calls = await server.calls
        XCTAssertEqual(calls, [.prepare, .finish])
        try start(failed, in: queue, service: server)
        let result = try await drained(queue, item.id)
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try inode(of: queue.completedURL(item.id)), privateID)
        XCTAssertFalse(files.fileExists(atPath: locations.partial(root).path))
    }

    func testDirectoryRecoveryNeverAdoptsAForeignWinnerOrTheRightInodeUnderAnAlias() async throws {
        for alias in [false, true] {
            let directory = try temporaryFolder()
            let (item, locations, target, identity) = try interruptedDirectory(
                in: directory, nested: true, after: alias ? .renamed : .committed)
            let final = locations.file(target)
            let winner = alias ? locations.payload.appendingPathComponent("CHILD") : final
            if alias {
                let away = locations.payload.appendingPathComponent("moved")
                try files.moveItem(at: final, to: away)
                try files.moveItem(at: away, to: winner)
            } else {
                try files.createDirectory(at: winner, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let before = try inode(of: winner)
            XCTAssertEqual(before == identity, alias)
            try await expectRejectedRestore(item, in: directory)
            XCTAssertEqual(try inode(of: winner), before)
            XCTAssertTrue(try files.contentsOfDirectory(atPath: winner.path).isEmpty)
            if !alias { XCTAssertEqual(try inode(of: locations.partial(target)), identity) }
        }
    }

    func testOnlyAnEmptyPrivateUUIDDirectoryCanRecoverBeforeItsFirstCheckpoint() async throws {
        for damage in ["nonempty", "permissive", "link", "store"] {
            let directory = try temporaryFolder(), outside = try temporaryFolder()
            let (item, locations, root, _) = try interruptedDirectory(in: directory, nested: false, after: .created)
            let scratch = locations.partial(root)
            let sentinel = scratch.appendingPathComponent("keep")
            switch damage {
            case "nonempty": try Data([4]).write(to: sentinel)
            case "permissive": try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path)
            case "link":
                try files.removeItem(at: scratch)
                try files.createSymbolicLink(at: scratch, withDestinationURL: outside)
            default: try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locations.partials.path)
            }
            let server = FolderServer(locations, pages: ["": []])
            let (_, result) = try await restart(item, in: directory, using: server)
            XCTAssertEqual(result.state, .failed, damage)
            XCTAssertFalse(files.fileExists(atPath: locations.payload.path))
            XCTAssertTrue(files.fileExists(atPath: scratch.path))
            if damage == "nonempty" { XCTAssertEqual(try Data(contentsOf: sentinel), Data([4])) }
            XCTAssertTrue(try files.contentsOfDirectory(atPath: outside.path).isEmpty)
            let calls = await server.calls
            XCTAssertEqual(calls, [.prepare, .finish])
        }
    }

    func testCompletedDownloadRetainsPrivateEvidenceIfItsFinalNameCannotBeProved() async throws {
        enum Damage: CaseIterable { case missing, replaced, symlink, truncated, alteredCase, extraLink }
        for damage in Damage.allCases {
            let directory = try temporaryFolder()
            let (item, locations) = try downloadCheckpoint(in: directory)
            let file = try member("file", in: locations)
            let final = locations.file(file), scratch = locations.partial(file)
            let other = directory.appendingPathComponent("other")
            switch damage {
            case .missing:
                try files.removeItem(at: final)
            case .replaced:
                // Both inodes still have two links and the same size. Only identity differs.
                try files.moveItem(at: final, to: other)
                try Data([8, 8, 8]).write(to: final)
                try files.linkItem(at: final, to: directory.appendingPathComponent("unrelated"))
            case .symlink:
                try files.removeItem(at: final)
                try files.createSymbolicLink(at: final, withDestinationURL: scratch)
            case .truncated:
                let handle = try FileHandle(forWritingTo: final)
                try handle.truncate(atOffset: 1)
                try handle.close()
            case .alteredCase:
                try files.moveItem(at: final, to: other)
                try files.moveItem(at: other, to: locations.payload.appendingPathComponent("FILE"))
            case .extraLink:
                try files.linkItem(at: final, to: other)
            }
            let identity = try inode(of: scratch)
            let data = try Data(contentsOf: scratch)
            let store = try FolderLedger(directory: locations.ledger, create: false)
            let proof = try locations.downloadParent(of: file, in: store)
            try store.close()
            XCTAssertThrowsError(try locations.releasePartial(file, parent: proof), "\(damage)")
            try await expectRejectedRestore(item, in: directory)
            XCTAssertEqual(try inode(of: scratch), identity, "\(damage)")
            XCTAssertEqual(try Data(contentsOf: scratch), data, "\(damage)")
            if damage == .replaced { XCTAssertEqual(try Data(contentsOf: final), Data([8, 8, 8])) }
        }
    }

    func testRecoveryChecksTheFinalFileEvenAfterTheLastPrivateNameIsGone() async throws {
        for missing in [false, true] {
            let directory = try temporaryFolder()
            let (item, locations) = try downloadCheckpoint(in: directory)
            let file = try member("file", in: locations)
            try files.removeItem(at: locations.partial(file))
            let final = locations.file(file)
            if missing { try files.removeItem(at: final) }
            else { try Data([9]).write(to: final) }
            try await expectRejectedRestore(item, in: directory)
            XCTAssertEqual(files.fileExists(atPath: final.path), !missing)
        }
    }

    func testRecoveryAcceptsBothSidesOfAValidCompletedFileCleanup() async throws {
        for alreadyClean in [false, true] {
            let directory = try temporaryFolder()
            let (item, locations) = try downloadCheckpoint(in: directory)
            let file = try member("file", in: locations)
            let final = locations.file(file), scratch = locations.partial(file)
            let identity = try inode(of: final)
            if alreadyClean { try files.removeItem(at: scratch) }
            let server = FolderServer(locations)
            let (queue, result) = try await restart(item, in: directory, using: server)
            XCTAssertEqual(result.state, .completed)
            let root = try queue.completedURL(item.id)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("file")), Data([1, 2, 3]))
            XCTAssertEqual(try inode(of: final), identity)
            try assertDated(final)
            let attributes = try files.attributesOfItem(atPath: final.path)
            XCTAssertEqual((attributes[.referenceCount] as? NSNumber)?.intValue, 1)
            XCTAssertFalse(files.fileExists(atPath: scratch.path))
            let calls = await server.calls
            XCTAssertEqual(calls, [.prepare, .finish])
        }
    }
}

// MARK: Releasing the copy of a finished upload

extension FolderTransferManagerTests {
    /// A finished upload saved by a build that kept its copy. Only the row claims `bytes`.
    private func finishedUpload(in directory: URL, bytes: UInt64 = 1) throws -> (FolderTransfer, FolderLocal) {
        var item = try job(.upload)
        item.prepared = true
        item.state = .completed
        item.discoveryComplete = true
        item.sealing = true
        item.files = 1
        item.completedFiles = 1
        item.totalBytes = bytes
        item.bytes = bytes
        item.reservation = bytes
        let locations = FolderLocal(root: directory, job: item)
        try locations.create()
        try files.createDirectory(at: locations.payload.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data([7]).write(to: locations.payload.appendingPathComponent("sub/file"))
        let store = try FolderLedger(directory: locations.ledger, create: true)
        try store.apply(inserting: [.init(path: "", kind: .directory), .init(path: "sub", kind: .directory),
                                    .init(path: "sub/file", kind: .file, size: 1, modifiedAt: memberDate)])
        try store.close()
        return (item, locations)
    }

    private func waitForRelease(_ locations: FolderLocal, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("the finished upload's copy to go", within: .seconds(20), file: file, line: line) {
            !files.fileExists(atPath: locations.contents.path) && !files.fileExists(atPath: locations.partials.path)
        }
    }

    private func released(_ id: UUID, in queue: FolderTransferManager,
                          file: StaticString = #filePath, line: UInt = #line) async throws -> FolderTransfer {
        try await waitUntil("the release to be recorded", within: .seconds(20), file: file, line: line) {
            queue.items.first { $0.id == id }?.holdsLocalCopy == false
        }
        return try XCTUnwrap(queue.items.first { $0.id == id }, file: file, line: line)
    }

    /// Finish its continuation to let deletions go on.
    private func heldDeletion() -> (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) {
        let gate = AsyncStream<Void>.makeStream()
        addTeardownBlock { gate.continuation.finish() }
        return gate
    }

    /// 64 levels, each with a file, whose deepest relative path is about 4,000 bytes. PATH_MAX is 1,024.
    private func plantDeepTree(in locations: FolderLocal) throws {
        func check(_ result: Int32) throws -> Int32 {
            guard result >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return result
        }
        var folder = try check(open(locations.payload.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        defer { close(folder) }
        for _ in 0..<64 {
            let name = String(repeating: "d", count: 60)
            _ = try check(mkdirat(folder, name, 0o700))
            let next = try check(openat(folder, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC))
            close(folder)
            folder = next
            close(try check(openat(folder, "leaf", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)))
        }
    }

    func testAConfirmedUploadLosesItsLocalCopyAndKeepsItsResult() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        try files.createDirectory(at: source.appendingPathComponent("sub/empty"), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: source.appendingPathComponent("sub/file"))
        try Data().write(to: source.appendingPathComponent("zero"))
        // Links were never in the copy, so skipping one is no reason to keep it.
        try files.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "zero")
        let locations = FolderLocal(root: directory, job: item), server = FolderServer(locations)
        let queue = try manager(directory)
        try start(item, source: source, in: queue, service: server)
        let completed = try await drained(queue, item.id)
        XCTAssertEqual(completed.state, .completed, completed.message ?? "")
        try await waitForRelease(locations)
        let receipt = try await released(item.id, in: queue)
        XCTAssertNoThrow(try receipt.validate())
        XCTAssertEqual(receipt.state, .completed)
        XCTAssertNil(receipt.message)
        XCTAssertEqual([receipt.files, receipt.completedFiles, receipt.skipped, receipt.failed], [2, 2, 1, 0])
        XCTAssertEqual([receipt.bytes, receipt.totalBytes, receipt.reservation], [3, 3, 3])
        XCTAssertEqual(try member("sub/file", in: locations).state, .complete)
        try FolderLedger(directory: locations.ledger, restoring: receipt).close()
        XCTAssertEqual(try FolderTransferManager(directory: directory).items, [receipt])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: source.path).sorted(), ["link", "sub", "zero"])
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("sub/file")), Data([1, 2, 3]))
        let uploaded = await server.uploaded
        XCTAssertEqual(uploaded, ["sub/file": Data([1, 2, 3]), "zero": Data()])
        try await remove(item.id, from: queue)
        XCTAssertFalse(files.fileExists(atPath: locations.directory.path))
    }

    func testAnotherUploadFitsOnceTheFirstCopyHasGoneAndWorkGoesOnMeanwhile() async throws {
        let directory = try temporaryFolder(), source = try temporaryFolder()
        let (finished, locations) = try finishedUpload(in: directory, bytes: UInt64(DownloadManager.maximumStoredBytes) - 2)
        try save([finished], in: directory)
        try Data([1, 2, 3]).write(to: source.appendingPathComponent("a"))
        let gate = heldDeletion(), queue = try manager(directory) { _ in for await _ in gate.stream {} }
        func upload(_ bytes: Int) async throws -> FolderTransfer {
            try Data(repeating: 1, count: bytes).write(to: source.appendingPathComponent("a"))
            let next = try job(.upload)
            try start(next, source: source, in: queue, service: FolderServer(FolderLocal(root: directory, job: next)))
            return try await drained(queue, next.id)
        }
        let refused = try await upload(3)
        XCTAssertEqual(refused.state, .failed, "The copy still takes up its space")
        XCTAssertFalse(refused.prepared)
        let small = try await upload(1)
        XCTAssertEqual(small.state, .completed, small.message ?? "")
        XCTAssertTrue(files.fileExists(atPath: locations.payload.path))
        gate.continuation.finish()
        try await waitForRelease(locations)
        _ = try await released(small.id, in: queue)
        let accepted = try await upload(3)
        XCTAssertEqual(accepted.state, .completed, accepted.message ?? "")
    }

    func testReceiptsDoNotCountTowardsTheStorageLimitWhenReopened() throws {
        let directory = try temporaryFolder()
        let rows = try (0..<2).map { _ in
            try finishedUpload(in: directory, bytes: UInt64(DownloadManager.maximumStoredBytes)).0
        }
        try save(rows, in: directory)
        XCTAssertThrowsError(try FolderTransferManager(directory: directory))
        let receipts = rows.map { row in
            var row = row
            row.releasedCopy = true
            return row
        }
        try save(receipts, in: directory)
        XCTAssertEqual(try FolderTransferManager(directory: directory).items, receipts)
    }

    func testReleaseAndRemoveDeleteACopyDeeperThanPATHMAX() throws {
        for removing in [false, true] {
            let locations = try finishedUpload(in: try temporaryFolder()).1
            try plantDeepTree(in: locations)
            XCTAssertNoThrow(try removing ? locations.remove() : locations.releaseCopy())
            XCTAssertFalse(files.fileExists(atPath: locations.contents.path))
            XCTAssertEqual(files.fileExists(atPath: locations.ledger.path), !removing)
        }
    }

    func testAWideFolderIsDeletedWhole() throws {
        let locations = try finishedUpload(in: try temporaryFolder()).1
        for folder in 0..<20 {
            let url = locations.payload.appendingPathComponent("folder-\(folder)")
            try files.createDirectory(at: url.appendingPathComponent("empty"), withIntermediateDirectories: true)
            for file in 0..<150 { XCTAssertTrue(files.createFile(atPath: url.path + "/file-\(file)", contents: nil)) }
        }
        try locations.releaseCopy()
        XCTAssertEqual(try files.contentsOfDirectory(atPath: locations.directory.path), ["Ledger"])
    }

    func testALaunchFinishesAReleaseInterruptedAtAnyPoint() async throws {
        enum Stop: CaseIterable { case saved, fallback, partlyDeleted, unrecorded }
        for stop in Stop.allCases {
            let directory = try temporaryFolder(), (item, locations) = try finishedUpload(in: directory)
            switch stop {
            case .saved: break
            case .fallback:
                var running = item
                running.state = .running
                try save([running], in: directory)
            case .partlyDeleted:
                try files.removeItem(at: locations.payload)
                try files.removeItem(at: locations.partials)
            case .unrecorded: try locations.releaseCopy()
            }
            try save([item], in: directory, revision: 2, beside: stop == .fallback)
            // No window, connection or service. This is all the launch has.
            let queue = try FolderTransferManager(directory: directory)
            let receipt = try await released(item.id, in: queue)
            try await waitForRelease(locations)
            var expected = item
            expected.releasedCopy = true
            XCTAssertEqual(receipt, expected, "\(stop)")
            XCTAssertNil(queue.activeID)
            XCTAssertNil(queue.persistenceError)
            XCTAssertTrue(files.fileExists(atPath: locations.ledger.path))
            let launched = LockedList<String>()
            let reopened = try FolderTransferManager(directory: directory, willDelete: { launched.add($0.directory.lastPathComponent) })
            XCTAssertEqual(reopened.items, [expected])
            reopened.setForeground(true, sceneID: UUID())
            XCTAssertEqual(launched.values, [], "A recorded release is never repeated")
        }
    }

    func testNothingIsDeletedBeforeTheCompletedRowIsSavedAndFlushed() async throws {
        let directory = try temporaryFolder(), source = try temporaryFolder(), item = try job(.upload)
        try Data([5]).write(to: source.appendingPathComponent("a"))
        let locations = FolderLocal(root: directory, job: item), events = LockedList<String>(), refuse = LockedTestFlag()
        let queue = try FolderTransferManager(directory: directory, flushList: { list in
            // Read what a power failure would leave, and not what the manager shows.
            let saved = try list.open().items.first
            events.add("flush \(saved?.state.rawValue ?? "nothing")")
            if refuse.setOnce() { throw CocoaError(.fileWriteUnknown) }
            try list.flush()
        }, willDelete: { _ in events.add("delete") })
        queue.availableBytes = { _ in Int64.max }
        queue.setForeground(true, sceneID: UUID())
        try start(item, source: source, in: queue, service: FolderServer(locations))
        let completed = try await drained(queue, item.id)
        XCTAssertEqual(completed.state, .completed, completed.message ?? "")
        try await waitUntil("the refused flush") { queue.items.first?.message != nil }
        let list = directory.appendingPathComponent("folders.json"), before = try Data(contentsOf: list)
        let kept = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(kept.state, .completed)
        XCTAssertEqual(kept.message, FolderTransfer.releaseFailure)
        XCTAssertTrue(kept.holdsLocalCopy)
        XCTAssertTrue(completed.hasSameResult(as: kept))
        XCTAssertEqual(events.values, ["flush completed"])
        XCTAssertEqual(try Data(contentsOf: locations.payload.appendingPathComponent("a")), Data([5]))
        XCTAssertEqual(try Data(contentsOf: list), before, "A refused release saves nothing, so it can't repeat itself")

        queue.setForeground(true, sceneID: UUID())
        let receipt = try await released(item.id, in: queue)
        XCTAssertNil(receipt.message)
        XCTAssertEqual(events.values, ["flush completed", "flush completed", "delete"])
        XCTAssertFalse(files.fileExists(atPath: locations.contents.path))
    }

    func testAnUnsavedCompletionKeepsItsCopyUntilItIsPromoted() async throws {
        enum Recovery: CaseIterable { case retry, relaunch, retryWithoutFallback }
        for recovery in Recovery.allCases {
            let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
            try Data([5]).write(to: source.appendingPathComponent("a"))
            let locations = FolderLocal(root: directory, job: item), server = FolderServer(locations)
            let deleted = LockedCount(), queue = try manager(directory) { _ in deleted.increment() }
            let write = queue.writeList, fallback = directory.appendingPathComponent("folders.unsaved.json")
            queue.writeList = { bytes, url in
                let saved = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: bytes)
                guard saved.items.first?.state == .completed else { return try write(bytes, url) }
                if recovery == .retryWithoutFallback {
                    try FileManager.default.createDirectory(at: fallback.appendingPathComponent("occupied"), withIntermediateDirectories: true)
                }
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try start(item, source: source, in: queue, service: server)
            let failed = try await drained(queue, item.id)
            XCTAssertEqual(failed.state, .failed)
            XCTAssertTrue(failed.canRetry)
            queue.setForeground(true, sceneID: UUID())
            XCTAssertEqual(try Data(contentsOf: locations.payload.appendingPathComponent("a")), Data([5]))
            XCTAssertTrue(files.fileExists(atPath: locations.ledger.path))
            XCTAssertEqual(deleted.value, 0)
            // Coming back saves the failed row where nothing recorded the completion. Otherwise it's still refused.
            XCTAssertEqual(queue.persistenceError == nil, recovery == .retryWithoutFallback)
            XCTAssertEqual(files.fileExists(atPath: fallback.path), recovery != .retryWithoutFallback)

            if recovery == .relaunch {
                let receipt = try await released(item.id, in: try manager(directory))
                XCTAssertEqual(receipt.state, .completed)
            } else {
                queue.writeList = write
                try start(failed, in: queue, service: server)
                let receipt = try await released(item.id, in: queue)
                XCTAssertEqual(receipt.state, .completed)
                XCTAssertEqual(deleted.value, 1)
            }
            XCTAssertFalse(files.fileExists(atPath: locations.contents.path))
            let calls = await server.calls
            XCTAssertEqual(calls.filter { $0 == .put("a") }.count, 1, "\(recovery)")
        }
    }

    func testOnlyAConfirmedUploadLosesItsCopy() async throws {
        let directory = try temporaryFolder()
        func row(_ edit: (inout FolderTransfer) -> Void) throws -> FolderTransfer {
            var item = try finishedUpload(in: directory).0
            item.sealing = false
            edit(&item)
            try item.validate()
            return item
        }
        var kept = try [FolderTransfer.State.paused, .cancelled, .interrupted, .failed].map { state in
            try row { $0.state = state; $0.sealing = true }
        }
        kept.append(try row { $0.state = .failed; $0.completedFiles = 0; $0.bytes = 0; $0.failed = 1 })
        kept.append(try row { $0.state = .interrupted; $0.completedFiles = 0; $0.bytes = 0; $0.unacknowledged = 1 })
        kept.append(try row { _ in }) // Completed without evidence that its markers were retired.
        var download = try job()
        (download.state, download.prepared, download.discoveryComplete) = (.completed, true, true)
        try FolderLocal(root: directory, job: download).create()
        kept.append(download)
        let finished = try finishedUpload(in: directory).0, deleted = LockedList<String>()
        try save(kept + [finished], in: directory)
        let queue = try manager(directory) { deleted.add($0.directory.lastPathComponent) }
        _ = try await released(finished.id, in: queue)
        XCTAssertEqual(deleted.values, [finished.id.uuidString])
        XCTAssertEqual(Array(queue.items.dropLast()), kept)
        for item in kept { XCTAssertNoThrow(try FolderLocal(root: directory, job: item).validateContainer()) }
    }

    func testARefusedMarkerRemovalKeepsTheCopyUntilRetryFinishes() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        try Data([5]).write(to: source.appendingPathComponent("a"))
        let locations = FolderLocal(root: directory, job: item), server = FolderServer(locations, refusing: [.release("")])
        let deleted = LockedCount(), queue = try manager(directory) { _ in deleted.increment() }
        try start(item, source: source, in: queue, service: server)
        let failed = try await drained(queue, item.id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertTrue(failed.sealing)
        queue.setForeground(true, sceneID: UUID())
        XCTAssertEqual(deleted.value, 0)
        XCTAssertEqual(try Data(contentsOf: locations.payload.appendingPathComponent("a")), Data([5]))
        await server.allowRetry()
        try start(failed, in: queue, service: server)
        _ = try await released(item.id, in: queue)
        try await waitForRelease(locations)
    }

    func testReleaseUnlinksPlantedLinksWithoutFollowingThem() async throws {
        let directory = try temporaryFolder(), outside = try temporaryFolder()
        let (item, locations) = try finishedUpload(in: directory)
        let file = outside.appendingPathComponent("file"), folder = outside.appendingPathComponent("folder")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: file)
        try Data([2]).write(to: folder.appendingPathComponent("inside"))
        for parent in [locations.payload, locations.payload.appendingPathComponent("sub"), locations.partials] {
            try files.createSymbolicLink(at: parent.appendingPathComponent("file-link"), withDestinationURL: file)
            try files.createSymbolicLink(at: parent.appendingPathComponent("folder-link"), withDestinationURL: folder)
            try files.linkItem(at: file, to: parent.appendingPathComponent("hard-link"))
        }
        try save([item], in: directory)
        _ = try await released(item.id, in: try manager(directory))
        try await waitForRelease(locations)
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("inside")), Data([2]))
        XCTAssertEqual(try files.attributesOfItem(atPath: file.path)[.referenceCount] as? Int, 1)
    }

    func testReleaseRefusesAReplacedFolderAndTriesAgainInTheForeground() async throws {
        enum Obstacle: CaseIterable { case jobLink, contentsLink, file }
        for obstacle in Obstacle.allCases {
            let directory = try temporaryFolder(), outside = try temporaryFolder()
            let (item, locations) = try finishedUpload(in: directory)
            for name in ["Contents", "Partials"] {
                try files.createDirectory(at: outside.appendingPathComponent(name), withIntermediateDirectories: false)
                try Data([3]).write(to: outside.appendingPathComponent(name + "/mine"))
            }
            let replaced = obstacle == .contentsLink ? locations.contents : locations.directory
            try files.removeItem(at: replaced)
            if obstacle == .file { try Data([4]).write(to: replaced) }
            else { try files.createSymbolicLink(at: replaced, withDestinationURL: outside) }
            try save([item], in: directory)
            let queue = try manager(directory)
            try await waitUntil("the refused release") { queue.items.first?.message == FolderTransfer.releaseFailure }
            XCTAssertEqual(queue.items.first?.state, .completed)
            XCTAssertEqual(queue.items.first?.holdsLocalCopy, true)
            for name in ["Contents/mine", "Partials/mine"] {
                XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent(name)), Data([3]), "\(obstacle)")
            }
            if obstacle == .file { XCTAssertEqual(try Data(contentsOf: replaced), Data([4])) }
            try files.removeItem(at: replaced)
            queue.setForeground(true, sceneID: UUID())
            let receipt = try await released(item.id, in: queue)
            XCTAssertNil(receipt.message)
        }
    }

    func testRemoveWaitsForARunningRelease() async throws {
        let directory = try temporaryFolder(), (item, locations) = try finishedUpload(in: directory)
        try save([item], in: directory)
        let gate = heldDeletion(), turns = LockedList<Bool>()
        let queue = try manager(directory) { paths in
            turns.add(FileManager.default.fileExists(atPath: paths.contents.path))
            for await _ in gate.stream {}
        }
        try await waitUntil("the release to start") { turns.values.count == 1 }
        try queue.remove(item.id)
        XCTAssertEqual(queue.items.first?.isRetiring, true)
        XCTAssertNoThrow(try queue.items.first?.validate())
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(turns.values, [true], "Remove must wait its turn")
        gate.continuation.finish()
        try await waitUntil("both deletions to finish") { queue.items.isEmpty }
        XCTAssertEqual(turns.values, [true, false], "Remove starts once the release has finished")
        XCTAssertFalse(files.fileExists(atPath: locations.directory.path))
        XCTAssertTrue(try FolderTransferManager(directory: directory).items.isEmpty)
    }

    func testReturningToTheAppSavesAReleaseThatCouldNotBeSaved() async throws {
        let directory = try temporaryFolder(), rows = try (0..<2).map { _ in try finishedUpload(in: directory) }
        try save(rows.map(\.0), in: directory)
        let queue = try manager(directory), write = queue.writeList
        let list = directory.appendingPathComponent("folders.json"), before = try Data(contentsOf: list)
        queue.writeList = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        try await waitUntil("the refused save") { queue.persistenceError != nil }
        try await waitForRelease(rows[0].1)
        queue.setForeground(true, sceneID: UUID())
        XCTAssertNotNil(queue.persistenceError, "Still refused")
        XCTAssertEqual(try Data(contentsOf: list), before)

        queue.writeList = write
        queue.setForeground(true, sceneID: UUID())
        XCTAssertNil(queue.persistenceError)
        for row in rows { _ = try await released(row.0.id, in: queue) }
        XCTAssertNil(queue.persistenceError)
        XCTAssertFalse(files.fileExists(atPath: rows[1].1.contents.path))
        XCTAssertEqual(try FolderTransferManager(directory: directory).items, queue.items)
    }

    func testACompletionPromotedByAnotherDeletionLosesItsCopyToo() async throws {
        for removing in [false, true] {
            let directory = try temporaryFolder(), source = try temporaryFolder(), next = try job(.upload)
            var (first, _) = try finishedUpload(in: directory)
            if removing { first.state = .interrupted }
            try save([first], in: directory)
            try Data([5]).write(to: source.appendingPathComponent("a"))
            let gate = heldDeletion(), held = first.id.uuidString
            let queue = try manager(directory) { if $0.directory.lastPathComponent == held { for await _ in gate.stream {} } }
            if removing { try queue.remove(first.id) }
            let write = queue.writeList
            queue.writeList = { bytes, url in
                let saved = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: bytes)
                if saved.items.contains(where: { $0.id == next.id && $0.state == .completed }) { throw CocoaError(.fileWriteOutOfSpace) }
                try write(bytes, url)
            }
            let locations = FolderLocal(root: directory, job: next)
            try start(next, source: source, in: queue, service: FolderServer(locations))
            let failed = try await drained(queue, next.id)
            XCTAssertEqual(failed.state, .failed)
            XCTAssertTrue(files.fileExists(atPath: locations.payload.path))
            queue.writeList = write
            // No window returns and nothing else starts. The first deletion's own save promotes the result.
            gate.continuation.finish()
            let receipt = try await released(next.id, in: queue)
            XCTAssertEqual(receipt.state, .completed)
            XCTAssertFalse(files.fileExists(atPath: locations.contents.path))
        }
    }

    func testRemoveWaitsForOneReleaseAndNotForEveryCopy() async throws {
        let directory = try temporaryFolder(), rows = try (0..<4).map { _ in try finishedUpload(in: directory).0 }
        var unwanted = rows[3]
        unwanted.state = .interrupted
        try save(Array(rows.dropLast()) + [unwanted], in: directory)
        let gate = heldDeletion(), turns = LockedList<String>()
        let queue = try manager(directory) { paths in
            turns.add(paths.directory.lastPathComponent)
            for await _ in gate.stream {}
        }
        try await waitUntil("the first release to start") { turns.values.count == 1 }
        try queue.remove(unwanted.id)
        gate.continuation.finish()
        for row in rows.dropLast() { _ = try await released(row.id, in: queue) }
        XCTAssertEqual(turns.values, [rows[0], unwanted, rows[1], rows[2]].map(\.id.uuidString))
        XCTAssertEqual(queue.items.map(\.id), rows.dropLast().map(\.id))
    }

    func testARefusedReleaseNeitherRepeatsItselfNorHoldsBackTheOthers() async throws {
        let directory = try temporaryFolder(), rows = try (0..<3).map { _ in try finishedUpload(in: directory).0 }
        try save(rows, in: directory)
        let turns = LockedList<String>(), refused = rows[0].id.uuidString, allow = LockedTestFlag()
        let queue = try manager(directory) { paths in
            turns.add(paths.directory.lastPathComponent)
            if paths.directory.lastPathComponent == refused, !allow.isSet { throw CocoaError(.fileWriteNoPermission) }
        }
        for row in rows.dropFirst() { _ = try await released(row.id, in: queue) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(turns.values, rows.map(\.id.uuidString))
        XCTAssertEqual(queue.items.first?.message, FolderTransfer.releaseFailure)
        try queue.remove(rows[2].id)
        try await waitUntil("the removal") { queue.items.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(turns.values, (rows + [rows[2]]).map(\.id.uuidString), "Removing another doesn’t repeat it either")
        _ = allow.setOnce()
        queue.setForeground(true, sceneID: UUID())
        _ = try await released(rows[0].id, in: queue)
        XCTAssertEqual(turns.values, (rows + [rows[2], rows[0]]).map(\.id.uuidString))
    }

    func testOnlyAFinishedOrRetiringUploadCanSayItsCopyHasGone() throws {
        var finished = try finishedUpload(in: try temporaryFolder()).0
        XCTAssertNil(finished.releasedCopy)
        finished.releasedCopy = true
        XCTAssertNoThrow(try finished.validate())
        XCTAssertEqual(try JSONDecoder().decode(FolderTransfer.self, from: JSONEncoder().encode(finished)), finished)
        var retiring = finished
        (retiring.state, retiring.prepared, retiring.sealing, retiring.retiring) = (.failed, false, false, true)
        XCTAssertNoThrow(try retiring.validate())
        XCTAssertEqual(retiring.heldBytes, 0)
        var failed = finished, unsealed = finished, download = try job()
        failed.state = .failed
        unsealed.sealing = false
        (download.state, download.prepared, download.discoveryComplete) = (.completed, true, true)
        XCTAssertNoThrow(try download.validate())
        download.releasedCopy = true
        for row in [failed, unsealed, download] { XCTAssertThrowsError(try row.validate()) }
        var other = finished
        other.releasedCopy = nil
        other.message = FolderTransfer.releaseFailure
        XCTAssertTrue(finished.hasSameResult(as: other))
        other.skipped = 1
        XCTAssertFalse(finished.hasSameResult(as: other))
        XCTAssertFalse(finished.hasSameResult(as: failed))
    }
}

// MARK: - Results

extension FolderTransferManagerTests {
    /// Every row of a group, whose number must match its count.
    private func rows(_ group: FolderTransferResult.Group, of id: UUID, in queue: FolderTransferManager,
                      file: StaticString = #filePath, line: UInt = #line) async throws -> [FolderTransferResult] {
        var rows: [FolderTransferResult] = [], cursor: Int64? = 0
        while let after = cursor {
            let page = try await queue.results(id, in: group, after: after)
            rows += page.rows
            cursor = page.next
            if cursor == nil { XCTAssertEqual(page.counts[group], rows.count, "\(group)", file: file, line: line) }
        }
        return rows
    }

    private func paths(of id: UUID, in queue: FolderTransferManager) async throws -> [FolderTransferResult.Group: [String]] {
        var result: [FolderTransferResult.Group: [String]] = [:]
        for group in FolderTransferResult.Group.allCases where group != .skipped {
            let found = try await rows(group, of: id, in: queue).map(\.path)
            if !found.isEmpty { result[group] = found.sorted() }
        }
        return result
    }

    /// An upload with a completed file, a refused one, a refused folder and a file whose publication has no reply.
    private func mixedUpload(in directory: URL) async throws -> (FolderTransferManager, FolderTransfer, FolderServer) {
        let source = try temporaryFolder(), item = try job(.upload)
        try files.createDirectory(at: source.appendingPathComponent("blocked"), withIntermediateDirectories: false)
        for name in ["blocked/inside", "denied", "done", "lost"] { try Data([1, 2]).write(to: source.appendingPathComponent(name)) }
        try files.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "done")
        let server = FolderServer(FolderLocal(root: directory, job: item), holding: [.put("lost")],
                                  refusing: [.create("blocked"), .put("denied")])
        await server.loseReply(for: "lost")
        let queue = try manager(directory)
        try start(item, source: source, in: queue, service: server)
        try await waitFor(.put("lost"), on: server, in: queue)
        try await waitUntil { await server.calls.contains(.published("done")) }
        try await waitUntil { queue.items.first?.failed == 2 && queue.items.first?.completedFiles == 1 }
        await server.unblock(.put("lost"))
        return (queue, try await drained(queue, item.id), server)
    }

    func testAStoppedUploadListsEachFileOnceAndOffersRetryFailedOnlyAfterReview() async throws {
        let directory = temporaryURL()
        let (queue, stopped, server) = try await mixedUpload(in: directory)
        XCTAssertEqual([stopped.completedFiles, stopped.failed, stopped.awaitingConfirmation, stopped.skipped], [1, 2, 1, 1])
        let listed = try await paths(of: stopped.id, in: queue)
        XCTAssertEqual(listed, [.failed: ["blocked", "denied"], .unconfirmed: ["lost"], .notFinished: ["blocked/inside"],
                                .completed: ["done"]])
        let counts = try await queue.results(stopped.id).counts
        XCTAssertEqual(counts, .init(failed: 2, unconfirmed: 1, skipped: 1, notFinished: 1, completed: 1))
        let failed = try await queue.results(stopped.id, in: .failed)
        XCTAssertFalse(failed.isLive)
        XCTAssertEqual(failed.rows.map(\.isFolder).filter { $0 }.count, 1)
        XCTAssertTrue(failed.rows.allSatisfy { $0.reason?.isEmpty == false && !$0.inFlight })

        // Nothing else can be sent while a file is unconfirmed.
        XCTAssertTrue(stopped.canRetry)
        XCTAssertFalse(stopped.canRetryFailed)
        let review = try await queue.reviewUpload(stopped.id)
        try start(stopped, in: queue, service: server, review: review)
        let reviewed = try await drained(queue, stopped.id)
        XCTAssertEqual([reviewed.completedFiles, reviewed.failed, reviewed.awaitingConfirmation], [2, 2, 0])
        XCTAssertTrue(reviewed.canRetryFailed)
        await server.allowRetry()
        let before = await server.calls.count
        try start(reviewed, in: queue, service: server)
        let finished = try await drained(queue, stopped.id)
        XCTAssertEqual(finished.state, .completed, finished.message ?? "")
        XCTAssertFalse(finished.canRetryFailed)
        let sent = await server.calls.dropFirst(before).filter(\.createsOrWrites)
        XCTAssertEqual(Set(sent), [.create("blocked"), .establish("blocked"), .put("blocked/inside"), .put("denied")])
        XCTAssertEqual(sent.count, 4)
        let completed = try await paths(of: stopped.id, in: queue)
        XCTAssertEqual(completed, [.completed: ["blocked/inside", "denied", "done", "lost"]])
    }

    func testARunningUploadListsEveryFileItCanStillFinishAsNotFinishedWithoutACommit() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        let locations = FolderLocal(root: directory, job: item), queue = try manager(directory)
        // Held before its first intent, while writing, after a refused hard link and while its final name is unanswered.
        let held: [FolderServer.Call] = [.put("started"), .wrote("writing"), .fallback("refused"), .published("naming")]
        let server = FolderServer(locations, holding: Set(held))
        for name in ["started", "writing", "refused", "naming", "done", "denied"] {
            try Data([1, 2]).write(to: source.appendingPathComponent(name))
        }
        await server.interruptOnce("writing", at: .closeDenied)
        await server.interruptOnce("refused", at: .fallback)
        await server.interruptOnce("denied", at: .openDenied)
        try start(item, source: source, in: queue, service: server)
        for call in held { try await waitFor(call, on: server, in: queue) }
        try await waitUntil { queue.items.first?.failed == 1 && queue.items.first?.completedFiles == 1 }
        // SQLite counts every committed change in the file's header.
        let database = locations.ledger.appendingPathComponent("members.sqlite")
        func changeCounter() throws -> Data { try Data(contentsOf: database).subdata(in: 24..<28) }
        let before = try changeCounter()
        for _ in 0..<20 {
            let listed = try await paths(of: item.id, in: queue)
            XCTAssertEqual(listed, [.failed: ["denied"], .notFinished: ["naming", "refused", "started", "writing"], .completed: ["done"]])
        }
        let moving = try await queue.results(item.id, in: .notFinished)
        XCTAssertTrue(moving.isLive)
        XCTAssertTrue(moving.rows.allSatisfy(\.inFlight))
        XCTAssertEqual(try changeCounter(), before)
        XCTAssertEqual(queue.openResults, [:], "A second connection could make a commit fail")
        XCTAssertEqual(queue.activeID, item.id)
        // Every other file finishes. Only the refused CLOSE leaves one to review.
        for call in held where call != .wrote("writing") { await server.unblock(call) }
        try await waitUntil { await server.calls.contains(.published("started")) }
        try await waitUntil { await server.calls.contains(.published("refused")) }
        await server.unblock(.wrote("writing"))
        let stopped = try await drained(queue, item.id)
        XCTAssertEqual([stopped.completedFiles, stopped.failed, stopped.awaitingConfirmation], [4, 1, 1])
        let listed = try await paths(of: item.id, in: queue)
        XCTAssertEqual(listed, [.failed: ["denied"], .unconfirmed: ["writing"], .completed: ["done", "naming", "refused", "started"]])
    }

    func testAJobReadWhileItRunsStillCompletes() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        for index in 0..<300 { try Data([1]).write(to: source.appendingPathComponent("file-\(index)")) }
        let queue = try manager(directory), server = FolderServer(FolderLocal(root: directory, job: item))
        try start(item, source: source, in: queue, service: server)
        try await waitUntil { queue.items.first?.hasResults == true }
        var reads = 0
        while queue.activeID != nil {
            let page = try await queue.results(item.id, in: .notFinished)
            // The chosen folder is listed too until it exists on the server.
            XCTAssertTrue((300...301).contains(page.counts.notFinished + page.counts.completed), "\(page.counts)")
            reads += 1
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertGreaterThan(reads, 0)
        let completed = try await drained(queue, item.id)
        XCTAssertEqual(completed.state, .completed, completed.message ?? "")
        XCTAssertEqual(completed.completedFiles, 300)
    }

    func testEveryOtherUseOfTheLedgerWaitsForAnOpenOrHalfOpenReader() async throws {
        enum Use: CaseIterable { case retry, review, recover, remove }
        for use in Use.allCases {
            for halfOpen in [true, false] {
                let directory = temporaryURL()
                let (queue, stopped, server) = try await mixedUpload(in: directory)
                let locations = FolderLocal(root: directory, job: stopped)
                let review = use == .recover ? try await queue.reviewUpload(stopped.id) : nil
                let opened = expectation(description: "The reader has the ledger open")
                let release = XCTestExpectation(description: "Let the reader go on")
                if halfOpen {
                    queue.didOpenResults = {
                        opened.fulfill()
                        let result = await XCTWaiter.fulfillment(of: [release], timeout: 30)
                        XCTAssertEqual(result, .completed)
                    }
                } else { opened.fulfill() }
                let reading = Task { try await queue.results(stopped.id, in: .failed) }
                await fulfillment(of: [opened], timeout: 10)
                if !halfOpen { _ = try await reading.value }
                XCTAssertNotNil(queue.openResults[stopped.id])
                queue.didOpenResults = nil
                let before = await server.calls.count
                var reviewing: Task<FolderUploadReview, Error>?
                switch use {
                case .retry: try start(stopped, in: queue, service: server)
                case .review: reviewing = Task { try await queue.reviewUpload(stopped.id) }
                case .recover: try start(stopped, in: queue, service: server, review: review)
                case .remove: try queue.remove(stopped.id)
                }
                try await waitUntil("the reader to be taken") { queue.openResults.isEmpty }
                if halfOpen {
                    try await Task.sleep(for: .milliseconds(100))
                    let calls = await server.calls.count
                    XCTAssertEqual(calls, before, "\(use) went ahead of the reader")
                    XCTAssertTrue(files.fileExists(atPath: locations.ledger.path), "\(use)")
                    release.fulfill()
                }
                switch use {
                case .retry, .recover:
                    let result = try await drained(queue, stopped.id)
                    // An ordinary Retry can't get past the unconfirmed file, and a busy ledger would say so instead.
                    XCTAssertEqual(result.awaitingConfirmation, use == .retry ? 1 : 0, result.message ?? "")
                    XCTAssertFalse(result.message?.contains("SQLite") == true, result.message ?? "")
                case .review:
                    let entries = try await XCTUnwrap(reviewing).value.entries
                    XCTAssertEqual(entries.map(\.path), ["lost"])
                case .remove:
                    try await waitUntil { queue.items.isEmpty }
                    XCTAssertFalse(files.fileExists(atPath: locations.directory.path))
                }
                // A page that was still on its way is read again from whatever came next.
                let late = await reading.result
                if use == .remove, halfOpen { XCTAssertThrowsError(try late.get()) } else { XCTAssertNoThrow(try late.get()) }
                queue.closeResults(stopped.id)
            }
        }
    }

    func testResultsStayOpenUntilTheirScreenOrTheLastWindowClosesAndOpenAgain() async throws {
        let directory = try temporaryFolder()
        let (first, _) = try downloadCheckpoint(in: directory)
        let (second, _) = try downloadCheckpoint(in: directory)
        try save([first, second], in: directory)
        let queue = try FolderTransferManager(directory: directory), window = UUID()
        queue.setForeground(true, sceneID: window)
        let done = try await rows(.completed, of: first.id, in: queue)
        XCTAssertEqual(done.map(\.path), ["file"])
        XCTAssertNotNil(queue.openResults[first.id])
        let nonce = queue.openResults[first.id]
        _ = try await queue.results(first.id)
        XCTAssertEqual(queue.openResults[first.id], nonce, "The ledger is validated once while its results stay open")
        _ = try await queue.results(second.id)
        XCTAssertNotNil(queue.openResults[second.id])
        queue.closeResults(first.id)
        XCTAssertEqual(Array(queue.openResults.keys), [second.id])
        queue.closeResults(second.id)
        XCTAssertEqual(queue.openResults, [:])
        _ = try await queue.results(first.id)
        queue.removeScene(window)
        XCTAssertEqual(queue.openResults, [:])
        do { _ = try await queue.results(first.id); XCTFail("No window is in the foreground") }
        catch FolderTransferFailure.unavailable {}
        queue.setForeground(true, sceneID: window)
        let again = try await rows(.completed, of: first.id, in: queue)
        XCTAssertEqual(again.map(\.id), done.map(\.id))
    }

    func testTwoWindowsReadTheResultsOfDifferentJobsAtOnce() async throws {
        let directory = try temporaryFolder()
        let (first, _) = try downloadCheckpoint(in: directory)
        let (second, _) = try downloadCheckpoint(in: directory)
        try save([first, second], in: directory)
        let queue = try manager(directory)
        let opened = expectation(description: "The first job's ledger is open")
        let release = XCTestExpectation(description: "The second job's results were read")
        queue.didOpenResults = {
            opened.fulfill()
            let result = await XCTWaiter.fulfillment(of: [release], timeout: 10)
            XCTAssertEqual(result, .completed, "One job's results waited for the other's")
        }
        let reading = Task { try await queue.results(first.id, in: .completed) }
        await fulfillment(of: [opened], timeout: 10)
        queue.didOpenResults = nil
        let nonce = try XCTUnwrap(queue.openResults[first.id])
        let other = try await queue.results(second.id, in: .completed)
        release.fulfill()
        let page = try await reading.value
        XCTAssertEqual([page, other].map { $0.rows.map(\.path) }, [["file"], ["file"]])
        XCTAssertEqual(queue.openResults[first.id], nonce, "The other window must not take this job's ledger")
        XCTAssertEqual(Set(queue.openResults.keys), [first.id, second.id])
    }

    func testReadingResultsCorrectsARowThatIsOlderThanItsLedger() async throws {
        let directory = temporaryURL()
        let (_, stopped, server) = try await mixedUpload(in: directory)
        // A live row leaves out unconfirmed files, and can be the last one saved before iOS ends the app.
        var stale = stopped
        stale.unacknowledged = nil
        stale.completedFiles = 0
        stale.bytes = 0
        try save([stale], in: directory, revision: 1_000)
        let reopened = try manager(directory)
        let before = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual(before.awaitingConfirmation, 0)
        XCTAssertTrue(before.canRetryFailed)
        let counts = try await reopened.results(stopped.id).counts
        let after = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual([after.awaitingConfirmation, after.failed, after.completedFiles], [counts.unconfirmed, counts.failed, counts.completed])
        XCTAssertFalse(after.canRetryFailed, "The unconfirmed file must be reviewed first")
        XCTAssertEqual(after, stopped)
        _ = try await reopened.results(stopped.id)
        XCTAssertEqual(reopened.items.first, after)
        // A retry that can't be saved changes the row while its reader stays open.
        reopened.writeList = { _, _ in throw POSIXError(.ENOSPC) }
        XCTAssertThrowsError(try start(stopped, in: reopened, service: server))
        let refused = try XCTUnwrap(reopened.items.first)
        XCTAssertNotEqual(refused.message, after.message)
        XCTAssertNotNil(reopened.openResults[stopped.id])
        _ = try await reopened.results(stopped.id)
        XCTAssertEqual(reopened.items.first, refused, "Only the counts come from the ledger")
        let review = try await reopened.reviewUpload(stopped.id)
        XCTAssertEqual(review.entries.map(\.path), ["lost"])
    }

    func testAnUploadWithoutItsCopyStillHasResults() async throws {
        let directory = temporaryURL(), source = try temporaryFolder(), item = try job(.upload)
        try Data([1]).write(to: source.appendingPathComponent("sent"))
        let locations = FolderLocal(root: directory, job: item), queue = try manager(directory)
        try start(item, source: source, in: queue, service: FolderServer(locations))
        _ = try await drained(queue, item.id)
        _ = try await released(item.id, in: queue)
        XCTAssertFalse(files.fileExists(atPath: locations.contents.path))
        let listed = try await paths(of: item.id, in: try manager(directory))
        XCTAssertEqual(listed, [.completed: ["sent"]])
    }

    func testADamagedMissingOrUnreadableLedgerIsAnErrorUntilItCanBeReadAgain() async throws {
        let directory = try temporaryFolder()
        let (item, locations) = try downloadCheckpoint(in: directory)
        try save([item], in: directory)
        let queue = try manager(directory)
        let database = locations.ledger.appendingPathComponent("members.sqlite"), original = try Data(contentsOf: database)
        func expectError(_ state: String) async {
            for group in [nil, FolderTransferResult.Group.failed] {
                do { _ = try await queue.results(item.id, in: group); XCTFail("No error for a \(state) ledger") }
                catch { XCTAssertFalse(error is CancellationError, state) }
            }
        }
        try original.prefix(4096).write(to: database)
        await expectError("damaged")
        try files.removeItem(at: database)
        await expectError("missing")
        try original.write(to: database)
        try editLedger(locations, "DELETE FROM members WHERE path='file'")
        await expectError("shortened")
        try original.write(to: database)
        let listed = try await paths(of: item.id, in: queue)
        XCTAssertEqual(listed, [.completed: ["file"]])
        var unprepared = item
        unprepared.prepared = false
        XCTAssertFalse(unprepared.hasResults)
    }
}
