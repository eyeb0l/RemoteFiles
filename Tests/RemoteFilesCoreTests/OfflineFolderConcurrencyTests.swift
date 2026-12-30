import Foundation
import XCTest
@testable import RemoteFilesCore

/// A transport that shares one channel between a folder's files, as `SFTPRemoteFileService` does. Like the real
/// one it refuses more bytes than the limit; it records how many files overlapped, what each was given, and how
/// much a save had staged on disk whenever a file started.
private actor BatchFolderFixture: FakeFileService, SnapshotBatchDownloading, BackgroundFolderListing, BackgroundChannelSharing {
    struct Start: Sendable { let path: String; let limit: Int; let overlapped: Bool; let alongside: Int; let staged: Int }
    var tree: [String: [RemoteEntry]] = [:]
    var contents: [String: Data] = [:]
    var delays: [String: Duration] = [:]
    var failures: [String: Error] = [:]
    var hold = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var gatedPaths: Set<String> = []
    private var gatedTransfers: [String: CheckedContinuation<Void, Never>] = [:]
    private var startObservers: [(paths: Set<String>, expectation: XCTestExpectation)] = []
    private var completionObservers: [(paths: Set<String>, expectation: XCTestExpectation)] = []
    private(set) var starts: [Start] = []
    private(set) var completions: [String] = []
    private(set) var plainDownloads = 0
    private(set) var batchesEnded = 0
    private var active = 0, pooled = 0
    private(set) var mostActive = 0, mostPooled = 0
    // Listings: how long each takes, how many times each fails before it answers, and which one each waits to see
    // started before it answers (or gives up after a minute, longer than a listing's own deadline).
    private var listingDelays: [String: Duration] = [:], listingFailures: [String: (error: Error, times: Int)] = [:]
    private var listingHolds: [String: String] = [:]
    private(set) var listings: [String] = []
    /// Whether a session is open for listings that must not open one. Lists made that way, by path.
    var sessionOpen = true
    private(set) var backgroundListings: [String] = []
    private(set) var mostListings = 0
    private(set) var heldListingReleased: [String: Bool] = [:]
    private var listingActive = 0
    var activeListings: Int { listingActive }
    // Connections that drop, one after another: each once `at` is being listed, taking every listing then under way
    // with it. `others` fail their own way instead. The first waits until all of `dropsWith` are under way.
    private var drops: [(at: String, others: [String: Error])] = [], dropsWith = Set<String>(), connection = 0
    private var ended: [Int: [String: Error]] = [:], againHolds: [String: String] = [:], again = 0
    private(set) var mostAgain = 0, mostBig = 0
    /// Listings the drop leaves waiting, each until its own deadline or until it is cancelled.
    private var stuck: [String: Duration] = [:]
    private(set) var stuckCancelled = 0
    private var big = Set<String>(), bigActive = 0
    /// Background listings share browsing's channel once `from` is being listed, until the connection drops.
    private var sharesFrom: String?, sharedOver = 0
    /// The most listings under way at once when any of these started.
    private var watched = Set<String>()
    private(set) var mostWatched = 0

    /// Folders of files, each `size` bytes unless `sizes` says otherwise, listed with `hints` where given. The folders
    /// themselves have the size most servers give a small one.
    func make(root: String, folders: Int, files: Int, size: Int = 64, sizes: [String: Int] = [:], hints: [String: UInt64?] = [:]) {
        var top: [RemoteEntry] = []
        for folder in 0..<folders {
            let directory = root + "/folder \(folder)"
            top.append(.init(name: "folder \(folder)", path: directory, kind: .directory, size: 4_096))
            var entries: [RemoteEntry] = []
            for file in 0..<files {
                let path = directory + "/file-\(file).txt"
                let bytes = Data(repeating: UInt8(truncatingIfNeeded: folder * 31 + file), count: sizes[path] ?? size)
                contents[path] = bytes
                let hint = hints[path] ?? UInt64(bytes.count)
                entries.append(.init(name: "file-\(file).txt", path: path, kind: .file, size: hint))
            }
            tree[directory] = entries
        }
        tree[root] = top
    }
    func configure(delays: [String: Duration] = [:], failures: [String: Error] = [:], hold: Bool = false) {
        self.delays = delays; self.failures = failures; self.hold = hold
    }
    func configureListings(delays: [String: Duration] = [:], failures: [String: (error: Error, times: Int)] = [:], holds: [String: String] = [:]) {
        listingDelays = delays; listingFailures = failures; listingHolds = holds
    }
    /// `againHolds`: a folder listed a second time answers only once another is being listed a second time too.
    func configureDrops(_ drops: [(at: String, others: [String: Error])], with paths: Set<String> = [], againHolds: [String: String] = [:], stuck: [String: Duration] = [:]) {
        self.drops = drops; dropsWith = paths; self.againHolds = againHolds; self.stuck = stuck
    }
    func shareChannel(from path: String, watching paths: some Sequence<String>) { sharesFrom = path; watched = Set(paths) }
    func backgroundSharesBrowsing(profile: ConnectionProfile) -> Bool { connection == sharedOver && sharesFrom.map(listings.contains) == true }
    /// The size the server reports for each folder itself.
    func setFolderSizes(root: String, _ size: (Int) -> UInt64?) {
        tree[root] = tree[root]?.enumerated().map { .init(name: $1.name, path: $1.path, kind: $1.kind, size: size($0)) }
        big = Set((tree[root] ?? []).filter { $0.size.map { $0 == 0 || $0 >= OfflineFolderDownload.bigFolderBytes } ?? true }.map(\.path))
    }
    func setContents(_ path: String, _ data: Data) { contents[path] = data }
    func setEntries(_ path: String, _ entries: [RemoteEntry]) { tree[path] = entries }
    func waitingCount() -> Int { waiters.count }
    /// Hold selected transfers until the test releases them, independent of executor speed. Unlike a delay,
    /// this guarantees that every expected transfer has started before any of them can finish.
    func gate(_ paths: [String]) { gatedPaths.formUnion(paths) }
    func expectStarts(_ paths: [String], fulfilling expectation: XCTestExpectation) {
        startObservers.append((Set(paths), expectation)); fulfilObservers()
    }
    func expectCompletions(_ paths: [String], fulfilling expectation: XCTestExpectation) {
        completionObservers.append((Set(paths), expectation)); fulfilObservers()
    }
    private func fulfilObservers() {
        let started = Set(starts.map(\.path)), completed = Set(completions)
        startObservers.removeAll { observer in
            guard observer.paths.isSubset(of: started) else { return false }
            observer.expectation.fulfill(); return true
        }
        completionObservers.removeAll { observer in
            guard observer.paths.isSubset(of: completed) else { return false }
            observer.expectation.fulfill(); return true
        }
    }
    func release(_ path: String) {
        gatedPaths.remove(path)
        gatedTransfers.removeValue(forKey: path)?.resume()
    }
    func release() {
        hold = false; gatedPaths.removeAll()
        let pending = waiters + Array(gatedTransfers.values)
        waiters = []; gatedTransfers = [:]
        pending.forEach { $0.resume() }
    }

    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        if drops.first?.at == path {
            let end = ContinuousClock.now + .seconds(60)
            while !dropsWith.isSubset(of: listings), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(1)) }
        }
        listings.append(path)
        listingActive += 1; mostListings = max(mostListings, listingActive)
        if watched.contains(path) { mostWatched = max(mostWatched, listingActive) }
        let isAgain = listings.count { $0 == path } > 1, isBig = big.contains(path), connection = connection
        if isAgain { again += 1; mostAgain = max(mostAgain, again) }
        if isBig { bigActive += 1; mostBig = max(mostBig, bigActive) }
        defer { listingActive -= 1; if isAgain { again -= 1 }; if isBig { bigActive -= 1 } }
        if drops.first?.at == path { ended[self.connection] = drops.removeFirst().others; self.connection += 1 }
        if let other = listingHolds[path] {
            let end = ContinuousClock.now + .seconds(60)
            while !listings.contains(other), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
            heldListingReleased[path] = listings.contains(other)
        }
        if isAgain, let other = againHolds[path] {
            let end = ContinuousClock.now + .seconds(60)
            while listings.count(where: { $0 == other }) < 2, self.connection == connection, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
            heldListingReleased[path] = listings.count { $0 == other } > 1
        }
        if ended[connection] != nil, let deadline = stuck.removeValue(forKey: path) {
            do { try await Task.sleep(for: deadline) } catch { stuckCancelled += 1; throw error }
            throw RemoteFileError.timedOut
        }
        if let others = ended[connection] { throw others[path] ?? RemoteFileError.connectionEnded }
        if let delay = listingDelays[path] { try? await Task.sleep(for: delay) }
        if let failure = listingFailures[path], failure.times > 0 {
            listingFailures[path] = (failure.error, failure.times - 1)
            throw failure.error
        }
        guard let entries = tree[path] else { throw RemoteFileError.notFound }
        return .init(path: path, entries: entries)
    }
    func listDirectoryInBackground(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot? {
        guard sessionOpen else { return nil }
        backgroundListings.append(path)
        return try await listDirectory(profile: profile, path: path)
    }
    func setSessionOpen(_ open: Bool) { sessionOpen = open }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        throw RemoteFileError.unsupportedFile
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        plainDownloads += 1
        return try await transfer(path: path, destination: destination, limit: limit, overlapped: false, progress: progress)
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                              batch: SnapshotTransferBatch, overlapped: Bool, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await transfer(path: path, destination: destination, limit: limit, overlapped: overlapped, progress: progress)
    }
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) { batchesEnded += 1 }
    func disconnect() { release() }

    private func transfer(path: String, destination: URL, limit: Int, overlapped: Bool,
                          progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        // The save's staging folder sits three levels above the exporter's file.
        let staging = destination.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        starts.append(.init(path: path, limit: limit, overlapped: overlapped, alongside: active, staged: Self.bytes(below: staging)))
        active += 1; mostActive = max(mostActive, active)
        if overlapped { pooled += limit; mostPooled = max(mostPooled, pooled) }
        fulfilObservers()
        defer {
            active -= 1; if overlapped { pooled -= limit }
            completions.append(path); fulfilObservers()
        }
        if hold { await withCheckedContinuation { waiters.append($0) } } // Ignores cancellation, as a stuck transport would.
        if gatedPaths.contains(path) { await withCheckedContinuation { gatedTransfers[path] = $0 } }
        if let delay = delays[path] { try? await Task.sleep(for: delay) }
        if let failure = failures[path] { throw failure }
        guard let bytes = contents[path] else { throw RemoteFileError.notFound }
        guard bytes.count <= limit else { throw RemoteFileError.tooLarge(limit) }
        try bytes.write(to: destination)
        await progress(.init(receivedBytes: UInt64(bytes.count), isComplete: true))
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: UInt64(bytes.count),
                     modifiedAt: tree[RemotePath.parent(of: path)]?.first(where: { $0.path == path })?.modifiedAt)
    }
    private static func bytes(below url: URL) -> Int {
        guard let items = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total = 0
        for case let item as URL in items {
            let values = try? item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += values?.fileSize ?? 0 }
        }
        return total
    }
}

/// The same fixture without the batch protocol, as an older adapter would be.
private struct PlainFolderService: FakeFileService {
    let base: BatchFolderFixture
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { try await base.listDirectory(profile: profile, path: path) }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        throw RemoteFileError.unsupportedFile
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await base.downloadSnapshotFile(profile: profile, path: path, canonicalRoot: canonicalRoot, destination: destination,
                                            limit: limit, progress: progress)
    }
    func disconnect() async { await base.disconnect() }
}

final class OfflineFolderConcurrencyTests: XCTestCase {
    private let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/root")
    private let root = "/root/Docs"

    private func setup(fileLimit: Int = 128 * 1_024 * 1_024, storageLimit: Int = 512 * 1_024 * 1_024,
                       countLimit: Int = 100) throws -> (OfflineFileStore, BatchFolderFixture) {
        let service = BatchFolderFixture()
        let store = try OfflineFileStore(directory: temporaryURL(), fileLimit: fileLimit, storageLimit: storageLimit, countLimit: countLimit)
        addTeardownBlock { await service.release(); await store.cancelAndDrain() }
        return (store, service)
    }
    /// The walk's order: folders breadth first, members by their bytes.
    private func walkOrder(folders: Int, files: Int) -> [String] {
        (0..<folders).flatMap { folder in
            (0..<files).map { "\(root)/folder \(folder)/file-\($0).txt" }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        }
    }
    private func savedBytes(_ store: OfflineFileStore, _ folder: OfflineFolderPin) async throws -> [String: Data] {
        var result: [String: Data] = [:]
        for id in folder.fileIDs {
            let lease = try await store.lease(id)
            result[lease.pin.path] = try Data(contentsOf: lease.url)
        }
        return result
    }

    private enum BarrierError: Error { case missingStarts([String]), missingCompletion(String) }

    private func startSaving(_ store: OfflineFileStore, service: BatchFolderFixture) -> Task<OfflineFolderPin, Error> {
        let saving = Task { try await store.pinFolder(profile: self.profile, path: self.root, service: service) }
        // A failed barrier must also release the transport that deliberately ignores cancellation.
        addTeardownBlock { saving.cancel(); await service.release(); _ = await saving.result }
        return saving
    }

    private func waitForStarts(_ paths: [String], service: BatchFolderFixture) async throws {
        let started = expectation(description: "Transfers started: \(paths)")
        await service.expectStarts(paths, fulfilling: started)
        await fulfillment(of: [started], timeout: 10)
        let starts = await service.starts
        guard Set(paths).isSubset(of: Set(starts.map(\.path))) else { throw BarrierError.missingStarts(paths) }
    }

    private func complete(_ path: String, service: BatchFolderFixture) async throws {
        let completed = expectation(description: "Transfer completed: \(path)")
        await service.expectCompletions([path], fulfilling: completed)
        await service.release(path)
        await fulfillment(of: [completed], timeout: 10)
        let completions = await service.completions
        guard completions.contains(path) else { throw BarrierError.missingCompletion(path) }
    }

    func testLargeLocalVerificationDoesNotDrainDownloadsAndCorruptionRetriesAlone() async throws {
        let (store, original) = try setup()
        let paths = [root + "/a", root + "/b", root + "/c"]
        let big = Data(repeating: 42, count: OfflineFolderDownload.overlappedFileBytes + 1)
        let entries = paths.map { path in
            RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file,
                        size: path == paths[1] ? UInt64(big.count) : 1, modifiedAt: path == paths[1] ? Date(timeIntervalSince1970: 1000) : nil)
        }
        func configure(_ fixture: BatchFolderFixture) async {
            await fixture.setEntries(root, entries)
            for path in paths { await fixture.setContents(path, path == paths[1] ? big : Data([1])) }
        }
        await configure(original)
        _ = try await store.pinFolder(profile: profile, path: root, service: original)
        let update = BatchFolderFixture()
        await configure(update)
        await update.gate([paths[0]])
        let task = Task { try await store.pinFolder(profile: profile, path: root, incremental: true, service: update) }
        addTeardownBlock { task.cancel(); await update.release(); _ = await task.result }
        try await waitForStarts([paths[0], paths[2]], service: update)
        await update.release()
        let folder = try await task.value
        let starts = await update.starts
        XCTAssertEqual(Set(starts.map(\.path)), [paths[0], paths[2]])
        let lease = try await store.lease(folder.fileIDs[1])
        XCTAssertEqual(try Data(contentsOf: lease.url), big)
        try Data(repeating: 0, count: big.count).write(to: lease.url)
        let repair = BatchFolderFixture()
        await configure(repair)
        let repaired = try await store.pinFolder(profile: profile, path: root, incremental: true, service: repair)
        let downloads = await repair.starts.filter { $0.path == paths[1] }
        XCTAssertEqual(downloads.count, 1)
        XCTAssertEqual(downloads.first?.alongside, 0)
        XCTAssertEqual(downloads.first?.overlapped, false)
        let bytes = try await savedBytes(store, repaired)
        XCTAssertEqual(bytes[paths[1]], big)
    }

    func testOverlappingFilesCommitInWalkOrderWithinTheWindow() async throws {
        let (store, service) = try setup()
        await service.make(root: root, folders: 3, files: 10)
        let walk = walkOrder(folders: 3, files: 10), window = 16
        await service.gate(walk)
        let saving = startSaving(store, service: service)
        try await waitForStarts(Array(walk.prefix(window)), service: service)
        let initiallyCompleted = await service.completions
        XCTAssertTrue(initiallyCompleted.isEmpty, "The whole window overlaps before any transfer finishes")
        // Acknowledge each completion before releasing the next, so later files really do finish first.
        // Keep subsequent files gated too, so a replacement cannot exceed the active-transfer bound unseen.
        let completionOrder = Array(walk.prefix(window).reversed()) + Array(walk.dropFirst(window).reversed())
        for (offset, path) in walk.prefix(window).reversed().enumerated() {
            try await complete(path, service: service)
            if window + offset < walk.count {
                // A replacement starts only after the scheduler receives the completed file's outcome.
                // Earlier files are still gated, so the walk-order assertion exercises buffered results.
                try await waitForStarts([walk[window + offset]], service: service)
            }
        }
        try await waitForStarts(walk, service: service)
        for path in walk.dropFirst(window).reversed() { try await complete(path, service: service) }
        let folder = try await saving.value
        let completed = await service.completions
        XCTAssertEqual(completed, completionOrder)
        let pins = await store.snapshot()
        let order = folder.fileIDs.compactMap { id in pins.first { $0.id == id }?.path }
        XCTAssertEqual(order, walk, "Committed in the walk's order despite reversed transfer completions")
        let expected = await service.contents
        let saved = try await savedBytes(store, folder)
        XCTAssertEqual(saved, expected)
        let most = await service.mostActive, ended = await service.batchesEnded, plain = await service.plainDownloads
        XCTAssertEqual(most, window, "Small files fill the 16-file window and never exceed it")
        XCTAssertEqual(ended, 1, "One batch, ended once")
        XCTAssertEqual(plain, 0)
        let starts = await service.starts
        XCTAssertTrue(starts.allSatisfy { $0.overlapped && $0.limit == 128 * 1_024 }, "Each is given its size in reads and one more")
    }

    func testOverlappingFilesShareAPoolNoLargerThanOneGrowingTransfer() async throws {
        let (store, service) = try setup()
        await service.make(root: root, folders: 2, files: 6, size: 900_000)
        let walk = walkOrder(folders: 2, files: 6)
        await service.gate(walk)
        let saving = startSaving(store, service: service)
        var completionOrder: [String] = []
        for offset in stride(from: 0, to: walk.count, by: 4) {
            let group = Array(walk[offset..<min(offset + 4, walk.count)])
            try await waitForStarts(group, service: service)
            for path in group.reversed() { try await complete(path, service: service) }
            completionOrder.append(contentsOf: group.reversed())
        }
        let folder = try await saving.value
        XCTAssertEqual(folder.fileIDs.count, 12)
        let most = await service.mostActive, pooled = await service.mostPooled
        XCTAssertEqual(most, 4, "Four shares of 960 KiB fit in 4 MiB, a fifth doesn't")
        XCTAssertEqual(pooled, 4 * 960 * 1_024, "The four shares were reserved together")
        XCTAssertLessThanOrEqual(pooled, OfflineFolderDownload.overlapPool)
        let completed = await service.completions
        XCTAssertEqual(completed, completionOrder)
    }

    func testFilesTooLargeToOverlapOrOfUnknownSizeRunAloneWithTheirWholeLimit() async throws {
        let (store, service) = try setup()
        let large = root + "/folder 0/file-2.txt", unknown = root + "/folder 0/file-5.txt", edge = root + "/folder 0/file-7.txt"
        await service.make(root: root, folders: 1, files: 9,
                           sizes: [large: OfflineFolderDownload.overlappedFileBytes + 1, edge: OfflineFolderDownload.overlappedFileBytes],
                           hints: [unknown: nil as UInt64?])
        _ = try await store.pinFolder(profile: profile, path: root, service: service)
        let starts = await service.starts
        XCTAssertEqual(starts.count, 9)
        for start in starts {
            if start.path == large || start.path == unknown {
                XCTAssertFalse(start.overlapped, start.path); XCTAssertEqual(start.alongside, 0, "Nothing runs beside \(start.path)")
                XCTAssertEqual(start.limit, 128 * 1_024 * 1_024, "The limit a sequential save gives")
            } else {
                let size = start.path == edge ? OfflineFolderDownload.overlappedFileBytes : 64
                XCTAssertTrue(start.overlapped, start.path)
                XCTAssertEqual(start.limit, OfflineFolderDownload.overlapLimit(size: UInt64(size), fileLimit: 128 * 1_024 * 1_024))
            }
        }
        // Nothing started while a large file ran: the file after each began alone too.
        for (index, start) in starts.enumerated() where start.path == large || start.path == unknown {
            XCTAssertEqual(starts[index + 1].alongside, 0)
        }
    }

    func testAnAdapterWithoutBatchesSavesOneFileAtATimeAsBefore() async throws {
        let (store, fixture) = try setup()
        await fixture.make(root: root, folders: 2, files: 6)
        let folder = try await store.pinFolder(profile: profile, path: root, service: PlainFolderService(base: fixture))
        XCTAssertEqual(folder.fileIDs.count, 12)
        let most = await fixture.mostActive, plain = await fixture.plainDownloads, starts = await fixture.starts
        XCTAssertEqual(most, 1); XCTAssertEqual(plain, 12)
        XCTAssertTrue(starts.allSatisfy { !$0.overlapped && $0.limit == 128 * 1_024 * 1_024 })
    }

    func testTheFirstFailureInWalkOrderWinsOnceEarlierFilesFinish() async throws {
        let order = walkOrder(folders: 2, files: 5)
        // A slow failure early, a fast one later, and an invalid entry in a folder listed while they run.
        for mode in 0..<3 {
            let (store, service) = try setup()
            await service.make(root: root, folders: 2, files: 5)
            var failures: [String: Error] = [order[6]: RemoteFileError.notFound]
            if mode != 2 { failures[order[1]] = RemoteFileError.permissionDenied }
            await service.configure(delays: [order[1]: .milliseconds(150)], failures: failures)
            if mode == 1 {
                await service.setEntries(root + "/folder 1", [.init(name: "../escape", path: "/root/escape", kind: .file)])
            }
            do {
                _ = try await store.pinFolder(profile: profile, path: root, service: service)
                XCTFail("Mode \(mode) must fail")
            } catch RemoteFileError.permissionDenied {
                XCTAssertNotEqual(mode, 2, "Reported only when it is the first failure")
            } catch RemoteFileError.notFound {
                XCTAssertEqual(mode, 2, "File 6 fails first only once file 1 succeeds")
            }
            await store.cancelAndDrain()
            let saved = await store.librarySnapshot()
            XCTAssertTrue(saved.files.isEmpty); XCTAssertTrue(saved.folders.isEmpty)
        }
    }

    func testByteAndCountLimitsGiveTheOutcomeOfOneFileAtATime() async throws {
        // fileLimit sets the overlap share here, so small limits still overlap.
        struct Case { let size: Int; let files: Int; let storage: Int; let count: Int; let expected: String }
        let cases = [
            Case(size: 100, files: 12, storage: 1_000, count: 100, expected: "storageFull"), // Full exactly after ten.
            Case(size: 150, files: 8, storage: 1_000, count: 100, expected: "storageFull"),  // The seventh doesn't fit.
            Case(size: 100, files: 10, storage: 1_000, count: 100, expected: "saved"),       // Fits exactly.
            Case(size: 100, files: 8, storage: 10_000, count: 7, expected: "tooManyFiles"),
            Case(size: 250, files: 4, storage: 10_000, count: 100, expected: "tooLarge"),   // Over the per-file limit.
        ]
        for item in cases {
            let (store, service) = try setup(fileLimit: 200, storageLimit: item.storage, countLimit: item.count)
            await service.make(root: root, folders: 1, files: item.files, size: item.size)
            // These cases also assert overlap. Hold the first two until both have started instead of relying
            // on an incidental suspension in the progress callback to keep the first alive.
            let overlapping = item.files > 2 && item.expected != "tooLarge"
            let firstTwo = Array(walkOrder(folders: 1, files: item.files).prefix(2))
            if overlapping { await service.gate(firstTwo) }
            let saving = startSaving(store, service: service)
            if overlapping {
                try await waitForStarts(firstTwo, service: service)
                await service.release()
            }
            do {
                let folder = try await saving.value
                XCTAssertEqual(item.expected, "saved"); XCTAssertEqual(folder.fileIDs.count, item.files)
            } catch OfflineFileError.storageFull {
                XCTAssertEqual(item.expected, "storageFull", "\(item)")
            } catch OfflineFileError.tooManyFiles {
                XCTAssertEqual(item.expected, "tooManyFiles", "\(item)")
            } catch OfflineFileError.tooLarge(let limit) {
                XCTAssertEqual(item.expected, "tooLarge", "\(item)"); XCTAssertEqual(limit, 200)
            }
            let starts = await service.starts, most = await service.mostActive
            XCTAssertTrue(starts.allSatisfy { $0.staged <= item.storage }, "Staging never holds more than the limit: \(item)")
            if overlapping { XCTAssertGreaterThan(most, 1, "These overlap: \(item)") }
            await store.cancelAndDrain()
            if item.expected != "saved" {
                let saved = await store.librarySnapshot()
                XCTAssertTrue(saved.files.isEmpty)
            }
        }
    }

    func testAFileThatGrewPastItsShareIsSavedAgainAloneAndWhatFollowsIsRedone() async throws {
        let (store, service) = try setup()
        await service.make(root: root, folders: 1, files: 8)
        let order = walkOrder(folders: 1, files: 8), grown = order[2]
        let grownBytes = Data(repeating: 7, count: 3 * 1_024 * 1_024)
        await service.setContents(grown, grownBytes) // Still listed at 64 bytes.
        await service.configure(delays: [grown: .milliseconds(80)])
        let folder = try await store.pinFolder(profile: profile, path: root, service: service)
        let expected = await service.contents
        let saved = try await savedBytes(store, folder)
        XCTAssertEqual(saved, expected)
        let pins = await store.snapshot()
        XCTAssertEqual(folder.fileIDs.compactMap { id in pins.first { $0.id == id }?.path }, order)
        let attempts = await service.starts.filter { $0.path == grown }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first?.limit, 128 * 1_024, "Its listed size in reads, and one more")
        XCTAssertEqual(attempts.last?.limit, 128 * 1_024 * 1_024); XCTAssertEqual(attempts.last?.overlapped, false)
        XCTAssertEqual(attempts.last?.alongside, 0)
        let starts = await service.starts
        XCTAssertTrue(starts.allSatisfy { $0.staged <= 512 * 1_024 * 1_024 })
    }

    func testCancellationKeepsTheSlotUntilEveryOverlappingTransferStops() async throws {
        let (store, service) = try setup()
        let count = OfflineFolderDownload.concurrentFiles + 4
        await service.make(root: root, folders: 1, files: count)
        await service.configure(hold: true)
        let id = UUID()
        let saving = Task { try await store.pinFolder(profile: self.profile, path: self.root, service: service, operationID: id) }
        try await waitUntil { await service.waitingCount() == OfflineFolderDownload.concurrentFiles }
        saving.cancel()
        do { _ = try await saving.value; XCTFail("Cancellation must return promptly") } catch is CancellationError { }
        do { _ = try await store.pinFolder(profile: profile, path: root, service: service); XCTFail("Late transfers own the slot") }
        catch OfflineFileError.busy { }
        await service.release()
        await store.waitForCancelledTransfer(id)
        let saved = await store.librarySnapshot()
        XCTAssertTrue(saved.files.isEmpty); XCTAssertTrue(saved.folders.isEmpty)
        let starts = await service.starts
        XCTAssertEqual(starts.count, OfflineFolderDownload.concurrentFiles, "Nothing new starts once cancelled")
        let folder = try await store.pinFolder(profile: profile, path: root, service: service)
        XCTAssertEqual(folder.fileIDs.count, count)
    }

    func testProgressShowsTheFirstFileAndTheFinishedFolderAndAtMostTenOthersASecond() async throws {
        let (store, service) = try setup()
        await service.make(root: root, folders: 4, files: 20)
        let reports = LockedList<OfflineFolderProgress>(), started = ContinuousClock.now
        _ = try await store.pinFolder(profile: profile, path: root, service: service) { reports.add($0) }
        let values = reports.values, elapsed = started.duration(to: .now)
        XCTAssertTrue(values.contains { $0.files == 1 }, "The first finished file always shows")
        XCTAssertEqual(values.last?.files, 80, "So does the finished folder")
        XCTAssertEqual(values.last?.folders, 5)
        XCTAssertLessThan(values.count, 80, "Not one report per file, as before")
        // A forced report resets the interval, and a trailing one already due can follow it, so at most two an
        // interval, besides the first listing and the two forced ones. Before, it was three a file.
        let intervals = Int((elapsed / OfflineFolderDownload.reportInterval).rounded(.up))
        XCTAssertLessThanOrEqual(values.count, 3 + 2 * intervals, "At most ten others a second, give or take one")
    }

    func testTheFolderDeadlineEndsOverlappingTransfersAndPublishesNothing() async throws {
        let (store, service) = try setup()
        await service.make(root: root, folders: 1, files: 10)
        await service.configure(hold: true)
        let saving = Task { try await store.pinFolder(profile: self.profile, path: self.root, service: service, limits: .init(seconds: 1)) }
        do { _ = try await saving.value; XCTFail("The whole save has a deadline") }
        catch OfflineFileError.folderLimit { }
        await service.release(); await store.cancelAndDrain()
        let saved = await store.librarySnapshot()
        XCTAssertTrue(saved.files.isEmpty); XCTAssertTrue(saved.folders.isEmpty)
    }

    // MARK: Listing ahead

    private func savedPaths(_ store: OfflineFileStore, _ folder: OfflineFolderPin) async -> [String] {
        let pins = await store.snapshot()
        return folder.fileIDs.compactMap { id in pins.first { $0.id == id }?.path }
    }
    /// Runs `body` with the walk listing `ahead` folders ahead, as shipped afterwards.
    private func listing<T>(ahead: Int, _ body: () async throws -> T) async rethrows -> T {
        let shipped = OfflineFolderDownload.listingsAhead
        OfflineFolderDownload.listingsAhead = ahead
        defer { OfflineFolderDownload.listingsAhead = shipped }
        return try await body()
    }

    func testFoldersAreListedAheadWhileFilesRunAndTakenUpInWalkOrder() async throws {
        var outcomes: [(paths: [String], bytes: [String: Data])] = []
        for ahead in [0, 4] {
            let (store, service) = try setup()
            await service.make(root: root, folders: 6, files: 3)
            // Later folders answer first. Listing ahead, folder 0 answers only once folder 1 is being listed too.
            let delays = Dictionary(uniqueKeysWithValues: (0..<6).map { (root + "/folder \($0)", Duration.milliseconds(30 - 5 * $0)) })
            await service.configureListings(delays: delays, holds: ahead > 0 ? [root + "/folder 0": root + "/folder 1"] : [:])
            let folder = try await listing(ahead: ahead) { try await store.pinFolder(profile: profile, path: root, service: service) }
            outcomes.append((await savedPaths(store, folder), try await savedBytes(store, folder)))
            XCTAssertEqual(folder.directories.count, 7)
            let listings = await service.listings, most = await service.mostListings
            XCTAssertEqual(listings.count, 7, "Each folder once")
            if ahead > 0 {
                let released = await service.heldListingReleased[root + "/folder 0"]
                XCTAssertEqual(released, true, "The next folder was being listed before this one was taken up")
                XCTAssertGreaterThan(most, 1)
                XCTAssertLessThanOrEqual(most, ahead, "No more than that many at once")
            } else {
                XCTAssertEqual(most, 1, "One at a time, as before")
            }
        }
        XCTAssertEqual(outcomes[1].paths, outcomes[0].paths, "Committed in the same order")
        XCTAssertEqual(outcomes[1].paths, walkOrder(folders: 6, files: 3))
        XCTAssertEqual(outcomes[1].bytes, outcomes[0].bytes)
    }

    /// A listing that failed ahead of its turn isn't reported: the folder is listed again when the walk reaches
    /// it, alone, and that answer is the one that counts, as when listing one folder at a time.
    func testAListingThatFailedAheadIsListedAgainAtItsTurn() async throws {
        let failing = root + "/folder 2"
        // Once only: the second listing, at its turn, succeeds.
        do {
            let (store, service) = try setup()
            await service.make(root: root, folders: 4, files: 2)
            await service.configureListings(failures: [failing: (RemoteFileError.connectionEnded, 1)])
            let folder = try await listing(ahead: 4) { try await store.pinFolder(profile: profile, path: root, service: service) }
            XCTAssertEqual(folder.fileIDs.count, 8)
            let listings = await service.listings
            XCTAssertEqual(listings.filter { $0 == failing }.count, 2, "Listed ahead, then again at its turn")
        }
        // Always, with an earlier file failing slowly: as one at a time, the file's failure comes first in walk
        // order and is the one reported; and with only the listing failing, it is reported after the files before it.
        for fileFails in [true, false] {
            var errors: [String] = []
            for ahead in [0, 4] {
                let (store, service) = try setup()
                await service.make(root: root, folders: 4, files: 2)
                let file = root + "/folder 1/file-1.txt"
                await service.configure(delays: [file: .milliseconds(100)], failures: fileFails ? [file: RemoteFileError.permissionDenied] : [:])
                await service.configureListings(failures: [failing: (RemoteFileError.notFound, .max)])
                do {
                    _ = try await listing(ahead: ahead) { try await store.pinFolder(profile: profile, path: root, service: service) }
                    XCTFail("The save must fail")
                } catch {
                    errors.append(String(describing: error))
                }
                let starts = await service.starts, listings = await service.listings
                XCTAssertFalse(starts.contains { $0.path.hasPrefix(failing + "/") || $0.path.hasPrefix(root + "/folder 3/") },
                               "Nothing after the folder that couldn't be listed starts")
                if ahead > 0 {
                    // A connection that dropped fails the files in flight: that is reported without listing again.
                    XCTAssertEqual(listings.filter { $0 == failing }.count, fileFails ? 1 : 2,
                                   fileFails ? "Not listed again: an earlier file's failure comes first" : "Listed again once the files before it were done")
                }
                await store.cancelAndDrain()
                let saved = await store.librarySnapshot()
                XCTAssertTrue(saved.files.isEmpty); XCTAssertTrue(saved.folders.isEmpty)
            }
            XCTAssertEqual(errors[1], errors[0], "The error a save one folder at a time reports")
            XCTAssertEqual(errors[0], String(describing: fileFails ? RemoteFileError.permissionDenied : RemoteFileError.notFound))
        }
    }

    /// Only folders the walk has queued are listed ahead, so its limits bound the listings too, and it fails
    /// where and how it did.
    func testListingAheadKeepsTheWalksLimits() async throws {
        let cases: [(String, OfflineFolderLimits, maxListed: Int)] = [
            ("directories", .init(directories: 3), 3),
            ("depth", .init(depth: 1), 9),
            ("entries", .init(entries: 9), 9),
        ]
        for (name, limits, maxListed) in cases {
            var errors: [String] = []
            for ahead in [0, 4] {
                let (store, service) = try setup()
                await service.make(root: root, folders: 4, files: 2)
                // A level below each folder, for the depth limit.
                for folder in 0..<4 {
                    let path = root + "/folder \(folder)"
                    var entries = await service.tree[path] ?? []
                    entries.append(.init(name: "inner", path: path + "/inner", kind: .directory))
                    await service.setEntries(path, entries)
                    await service.setEntries(path + "/inner", [])
                }
                do {
                    _ = try await listing(ahead: ahead) { try await store.pinFolder(profile: profile, path: root, service: service, limits: limits) }
                    XCTFail("\(name) must fail")
                } catch {
                    errors.append(String(describing: error))
                }
                let listings = await service.listings
                XCTAssertLessThanOrEqual(Set(listings).count, maxListed, "\(name): listed only what the walk queued")
                await store.cancelAndDrain()
            }
            XCTAssertEqual(errors[1], errors[0], name)
        }
    }

    /// Listings made ahead never open a session: without one, each folder is listed at its turn, as before.
    func testListingsAheadNeverOpenASession() async throws {
        let (store, service) = try setup()
        await service.make(root: root, folders: 4, files: 3)
        await service.setSessionOpen(false)
        let folder = try await listing(ahead: 4) { try await store.pinFolder(profile: profile, path: root, service: service) }
        let saved = await savedPaths(store, folder)
        XCTAssertEqual(saved, walkOrder(folders: 4, files: 3))
        let listings = await service.listings, background = await service.backgroundListings
        XCTAssertTrue(background.isEmpty)
        XCTAssertEqual(listings.count, 5, "Each folder once, at its turn")
    }

    func testACancelledSaveListsNothingMoreOnceItReturns() async throws {
        let (store, service) = try setup()
        await service.make(root: root, folders: 8, files: 2)
        await service.configure(hold: true)
        await service.configureListings(delays: Dictionary(uniqueKeysWithValues: (0..<8).map { (root + "/folder \($0)", Duration.milliseconds(50)) }))
        let id = UUID()
        let saving = Task { try await self.listing(ahead: 4) { try await store.pinFolder(profile: self.profile, path: self.root, service: service, operationID: id) } }
        try await waitUntil { await service.waitingCount() > 0 }
        saving.cancel()
        do { _ = try await saving.value; XCTFail("Cancelled") } catch is CancellationError { }
        let listed = await service.listings.count
        await service.release()
        await store.waitForCancelledTransfer(id)
        try await Task.sleep(for: .milliseconds(200))
        let after = await service.listings.count
        XCTAssertEqual(after, listed, "No listing starts after the save has returned")
        let saved = await store.librarySnapshot()
        XCTAssertTrue(saved.files.isEmpty); XCTAssertTrue(saved.folders.isEmpty)
    }

    // MARK: Checking for updates

    /// What a check of `root` finds, or the error it ends with. It downloads nothing.
    private func check(_ service: any RemoteFileService, limits: OfflineFolderLimits = .init()) async -> Result<PreparedOfflineFolder, Error> {
        let worker = OfflineFolderDownload(directory: temporaryURL(), profile: profile, path: root, includeHidden: false, service: service,
                                           oldFiles: [], fileLimit: 1 << 20, byteLimit: 1 << 30, countLimit: 1_000, limits: limits, progress: { _ in })
        let task = Task { try await worker.prepare(planning: true) }
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        await worker.cancelAndDrain()
        return result
    }

    func testACheckListsFurtherAheadThanASaveOnceItsFoldersAnswerQuicklyAndFindsTheSame() async throws {
        let folders = 100
        var found: [PreparedOfflineFolder] = []
        for ahead in [false, true] {
            let service = BatchFolderFixture()
            await service.make(root: root, folders: folders, files: 2)
            for folder in [3, 70] {
                let path = root + "/folder \(folder)", entries = await service.tree[path] ?? []
                await service.setEntries(path, entries + [
                    .init(name: "inner", path: path + "/inner", kind: .directory), .init(name: ".hidden", path: path + "/.hidden", kind: .file),
                    .init(name: "link", path: path + "/link", kind: .symlink), .init(name: "socket", path: path + "/socket", kind: .other)])
                await service.setEntries(path + "/inner", [.init(name: "deep.txt", path: path + "/inner/deep.txt", kind: .file, size: 1)])
            }
            // The walk's order, by name. Each folder answers only once one well after it is being listed too: the first
            // ones no further than a save would list, and from then on fifteen after it.
            let order = (0..<folders).map { "folder \($0)" }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.map { root + "/" + $0 }
            if ahead { await service.configureListings(holds: [order[0]: order[3], order[40]: order[55]]) }
            found.append(try await check(ahead ? service : PlainFolderService(base: service)).get())
            let listings = await service.listings, most = await service.mostListings, starts = await service.starts
            XCTAssertEqual(listings.count, folders + 3, "Each folder once")
            XCTAssertTrue(starts.isEmpty, "A check downloads nothing")
            if ahead {
                let released = await service.heldListingReleased
                XCTAssertEqual(released, [order[0]: true, order[40]: true], "Four at first, and sixteen at once by then")
                XCTAssertLessThanOrEqual(most, OfflineFolderDownload.checkListingsAhead)
            } else {
                XCTAssertEqual(most, 1)
            }
        }
        XCTAssertEqual(found[1].planned, found[0].planned, "The same files in the same order")
        XCTAssertEqual(found[1].planned.count, folders * 2 + 2)
        XCTAssertEqual(found[1].directories, found[0].directories)
        XCTAssertEqual(found.map(\.skippedLinks), [2, 2]); XCTAssertEqual(found.map(\.skippedOtherEntries), [2, 2])
    }

    /// Until a folder has answered, a check asks for no more than a save does, so a slow server gets no more at once.
    func testACheckStartsNoFurtherAheadThanASaveAndCancelledListsNothingMore() async throws {
        let (store, service) = try setup()
        await service.make(root: root, folders: 60, files: 1)
        let folder = try await store.pinFolder(profile: profile, path: root, service: service)
        // The last folder is too far off to be listed, so every other waits until the test lists it.
        let update = BatchFolderFixture(), last = root + "/folder 59"
        await update.make(root: root, folders: 60, files: 1)
        await update.configureListings(holds: Dictionary(uniqueKeysWithValues: (0..<59).map { (root + "/folder \($0)", last) }))
        let checking = Task { try await store.estimateUpdate(profile: self.profile, folder: folder, service: update) }
        let atFirst = 1 + OfflineFolderDownload.listingsAhead
        try await waitUntil { await update.listings.count >= atFirst }
        try await Task.sleep(for: .milliseconds(50))
        let started = await update.listings.count
        XCTAssertEqual(started, atFirst, "The chosen folder, and as many as a save lists ahead")
        checking.cancel()
        do { _ = try await checking.value; XCTFail("Cancelled") } catch is CancellationError { }
        _ = try await update.listDirectory(profile: profile, path: last)
        await store.cancelAndDrain()
        try await waitUntil { await update.activeListings == 0 }
        let after = await update.listings.count
        XCTAssertEqual(after, started + 1, "Whatever answers later")
    }

    /// Whatever goes wrong, a check reports what listing one folder at a time would, after at most one retry.
    func testACheckReportsTheErrorOfListingOneFolderAtATime() async throws {
        let bad = root + "/folder 50", later = root + "/folder 60"
        enum Trouble: CaseIterable { case fails, failsOnce, laterFailsToo, outside, moved, depth, directories, entries }
        for trouble in Trouble.allCases {
            var outcomes: [String] = []
            for ahead in [false, true] {
                let service = BatchFolderFixture()
                await service.make(root: root, folders: 80, files: 2)
                var limits = OfflineFolderLimits()
                switch trouble {
                case .fails: await service.configureListings(failures: [bad: (RemoteFileError.permissionDenied, .max)])
                case .failsOnce: await service.configureListings(failures: [bad: (RemoteFileError.connectionEnded, ahead ? 1 : 0)])
                case .laterFailsToo: // Sooner, too.
                    await service.configureListings(delays: [bad: .milliseconds(20)],
                                                    failures: [bad: (RemoteFileError.permissionDenied, .max), later: (RemoteFileError.notFound, .max)])
                case .outside: await service.setEntries(bad, [.init(name: "../escape", path: "/root/escape", kind: .file)])
                case .moved: await service.setEntries(bad, [.init(name: "file", path: later + "/file", kind: .file)])
                case .depth:
                    limits = .init(depth: 1)
                    await service.setEntries(bad, [.init(name: "inner", path: bad + "/inner", kind: .directory)])
                case .directories: limits = .init(directories: 80)
                case .entries: limits = .init(entries: 200)
                }
                switch await check(ahead ? service : PlainFolderService(base: service), limits: limits) {
                case .success(let plan): outcomes.append("\(plan.planned.count) files")
                case .failure(let error): outcomes.append(String(describing: error))
                }
                let listings = await service.listings
                XCTAssertLessThanOrEqual(Dictionary(grouping: listings, by: { $0 }).values.map(\.count).max() ?? 0, ahead ? 2 : 1, "\(trouble)")
            }
            XCTAssertEqual(outcomes[1], outcomes[0], "\(trouble)")
            XCTAssertEqual(outcomes[0] == "160 files", trouble == .failsOnce, "\(trouble): \(outcomes[0])")
        }
    }

    /// The walk's order of the folders `make` gives: by name.
    private func walkOrder(_ folders: Int) -> [String] {
        (0..<folders).map { "folder \($0)" }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.map { root + "/" + $0 }
    }

    /// A folder that is large by the server's own account, or that it gives no real size, may be huge. No more of those
    /// are listed at once than a save lists, however far ahead the check has got, and nothing it finds changes.
    private func checkFolders(ofSize size: UInt64?, limited: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let order = walkOrder(100), service = BatchFolderFixture(), plain = BatchFolderFixture()
        await service.make(root: root, folders: 100, files: 1); await plain.make(root: root, folders: 100, files: 1)
        await service.setFolderSizes(root: root) { _ in size }
        await service.configureListings(delays: Dictionary(uniqueKeysWithValues: order.map { ($0, Duration.milliseconds(1)) }),
                                        holds: [order[40]: order[limited ? 43 : 55]])
        let plan = try await check(service).get(), expected = try await check(PlainFolderService(base: plain)).get()
        let most = await service.mostListings, listed = await service.listings, released = await service.heldListingReleased
        XCTAssertEqual(released, [order[40]: true], file: file, line: line)
        if limited { XCTAssertEqual(most, OfflineFolderDownload.listingsAhead, file: file, line: line) }
        XCTAssertEqual(listed.count, 101, file: file, line: line)
        XCTAssertEqual(plan.planned, expected.planned, file: file, line: line)
        XCTAssertEqual(plan.directories, expected.directories, file: file, line: line)
    }
    func testACheckListsFewFoldersAtOnceWhereTheServerGivesNoSize() async throws { try await checkFolders(ofSize: nil, limited: true) }
    func testACheckListsFewFoldersAtOnceWhereTheServerGivesZero() async throws { try await checkFolders(ofSize: 0, limited: true) }
    func testACheckListsFarAheadThroughFoldersOfASmallSize() async throws {
        for size in [1, 4_096, OfflineFolderDownload.bigFolderBytes - 1] { try await checkFolders(ofSize: size, limited: false) }
    }
    func testACheckListsFewFoldersAtOnceFromTheBigFolderSizeUp() async throws {
        for size in [OfflineFolderDownload.bigFolderBytes, 1 << 30] { try await checkFolders(ofSize: size, limited: true) }
    }

    func testAWideCheckStillListsFewBigFoldersAtOnceAfterManySmallOnes() async throws {
        let order = walkOrder(100), service = BatchFolderFixture()
        await service.make(root: root, folders: 100, files: 1)
        await service.setFolderSizes(root: root) { order[60...].contains(self.root + "/folder \($0)") ? 1 << 20 : 4_096 }
        await service.configureListings(delays: Dictionary(uniqueKeysWithValues: order.map { ($0, Duration.milliseconds(1)) }), holds: [order[50]: order[63]])
        let plan = try await check(service).get(), most = await service.mostBig, released = await service.heldListingReleased
        XCTAssertEqual(plan.planned.count, 100); XCTAssertEqual(released, [order[50]: true])
        XCTAssertEqual(most, OfflineFolderDownload.listingsAhead)
    }

    /// Every listing sent ahead on browsing's own channel is one that a tap waits behind.
    func testACheckListsNoFurtherAheadThanASaveWhileItSharesBrowsingsChannel() async throws {
        let order = walkOrder(100), service = BatchFolderFixture()
        await service.make(root: root, folders: 100, files: 1)
        await service.configureListings(delays: Dictionary(uniqueKeysWithValues: order.map { ($0, Duration.milliseconds(5)) }), holds: [order[40]: order[43]])
        await service.shareChannel(from: root, watching: order)
        let plan = try await check(service).get(), most = await service.mostWatched, released = await service.heldListingReleased
        XCTAssertEqual(plan.planned.count, 100); XCTAssertEqual(released, [order[40]: true], "Still four at once")
        XCTAssertEqual(most, OfflineFolderDownload.listingsAhead)
    }

    /// Browsing takes the only channel back part way, once the check already lists far ahead.
    func testAWideCheckGoesBackToFourAheadOnceItSharesBrowsingsChannel() async throws {
        let order = walkOrder(100), service = BatchFolderFixture()
        await service.make(root: root, folders: 100, files: 1)
        await service.configureListings(delays: Dictionary(uniqueKeysWithValues: order.map { ($0, Duration.milliseconds(5)) }), holds: [order[20]: order[35]])
        await service.shareChannel(from: order[40], watching: order[75...])
        let plan = try await check(service).get(), most = await service.mostWatched, released = await service.heldListingReleased
        XCTAssertEqual(plan.planned.count, 100); XCTAssertEqual(released, [order[20]: true], "Sixteen at once by then")
        XCTAssertEqual(most, OfflineFolderDownload.listingsAhead)
    }

    func testACheckAsksAgainAfterItsConnectionDrops() async throws {
        let order = walkOrder(100), service = BatchFolderFixture()
        await service.make(root: root, folders: 100, files: 1)
        await service.configureListings(delays: Dictionary(uniqueKeysWithValues: order.map { ($0, Duration.milliseconds(1)) }), holds: [order[70]: order[85]])
        await service.shareChannel(from: root, watching: order[..<30])
        await service.configureDrops([(order[30], [:])])
        let plan = try await check(service).get(), most = await service.mostWatched, released = await service.heldListingReleased
        XCTAssertEqual(plan.planned.count, 100); XCTAssertEqual(most, OfflineFolderDownload.listingsAhead)
        XCTAssertEqual(released, [order[70]: true], "Sixteen at once over a connection that allows more")
    }

    /// Sixteen listings under way when the connection drops.
    private func dropping(_ others: [Int: Error] = [:], secondDrop: Bool = false, againHolds: [Int: Int] = [:], stuck: [Int: Duration] = [:]) async -> (BatchFolderFixture, [String]) {
        let order = walkOrder(100), service = BatchFolderFixture()
        await service.make(root: root, folders: 100, files: 1)
        // Each takes a moment when made again, so that any made side by side overlap.
        await service.configureListings(delays: Dictionary(uniqueKeysWithValues: order[30...45].map { ($0, Duration.milliseconds(5)) }),
                                        holds: Dictionary(uniqueKeysWithValues: (30..<45).map { (order[$0], order[45]) }))
        // The second drop comes with a listing made again, once the first has taken that folder's first listing.
        await service.configureDrops([(order[45], Dictionary(uniqueKeysWithValues: others.map { (order[$0], $1) }))] + (secondDrop ? [(order[33], [:])] : []), with: Set(order[30..<45]),
                                     againHolds: Dictionary(uniqueKeysWithValues: againHolds.map { (order[$0], order[$1]) }),
                                     stuck: Dictionary(uniqueKeysWithValues: stuck.map { (order[$0], $1) }))
        return (service, order)
    }

    /// Side by side, but from as few as at the start, since the server may come back slower than it was.
    func testACheckListsWhatItsConnectionTookAgainFromFourAtOnceAndOnceEach() async throws {
        let (service, order) = await dropping(againHolds: [31: 99])
        let plain = BatchFolderFixture(); await plain.make(root: root, folders: 100, files: 1)
        let expected = try await check(PlainFolderService(base: plain)).get()
        let checking = Task { await self.check(service) }
        func again() async -> Set<String> { Set(Dictionary(grouping: await service.listings, by: { $0 }).filter { $1.count > 1 }.keys) }
        // The first is made again alone, to open the connection. The next one answers only once the test lets it.
        try await waitUntil { await again().contains(order[34]) }
        try await Task.sleep(for: .milliseconds(50))
        let atFirst = await again()
        XCTAssertEqual(atFirst, Set(order[30...34]), "Four at once, not the sixteen it had reached")
        for _ in 0..<2 { _ = try await service.listDirectory(profile: profile, path: order[99]) }
        let plan = try await checking.value.get()
        XCTAssertEqual(plan.planned, expected.planned); XCTAssertEqual(plan.directories, expected.directories)
        let counts = Dictionary(grouping: await service.listings, by: { $0 }).mapValues(\.count).filter { $0.key != order[99] }
        XCTAssertEqual(Set(counts.filter { $0.value > 1 }.keys), Set(order[30...45]), "Only what was lost")
        XCTAssertEqual(counts.values.max(), 2)
    }

    /// A listing that failed another way may do so again beside others, so each is made again alone, as in a save.
    func testACheckListsAgainAloneUnlessOnlyTheConnectionFailed() async throws {
        for (position, error) in [(30, RemoteFileError.timedOut), (38, .timedOut), (45, .securityFailure("changed")), (38, .permissionDenied)] {
            let (service, order) = await dropping([position: error])
            let plan = try await check(service).get(), most = await service.mostAgain
            XCTAssertEqual(plan.planned.count, 100); XCTAssertEqual(most, 1, "\(error) at \(position)")
            let counts = Dictionary(grouping: await service.listings, by: { $0 }).mapValues(\.count)
            XCTAssertEqual(Set(counts.filter { $0.value > 1 }.keys), Set(order[30...45])); XCTAssertEqual(counts.values.max(), 2)
        }
    }

    func testACheckEndsIfItsConnectionDropsAgainWhileItListsWhatWasLost() async throws {
        let (service, order) = await dropping(secondDrop: true, againHolds: [31: 99, 32: 99])
        guard case .failure(let error) = await check(service), case RemoteFileError.connectionEnded = error else { return XCTFail("Ended") }
        let counts = Dictionary(grouping: await service.listings, by: { $0 }).mapValues(\.count)
        XCTAssertEqual(counts.values.max(), 2, "One retry each"); XCTAssertEqual(counts[order[31]], 2)
    }

    func testACheckCancelledWhileItListsWhatWasLostListsNothingMore() async throws {
        let (service, order) = await dropping(againHolds: [31: 99])
        let worker = OfflineFolderDownload(directory: temporaryURL(), profile: profile, path: root, includeHidden: false, service: service,
                                           oldFiles: [], fileLimit: 1 << 20, byteLimit: 1 << 30, countLimit: 1_000, limits: .init(), progress: { _ in })
        let checking = Task { try await worker.prepare(planning: true) }
        try await waitUntil { await service.listings.count { $0 == order[34] } == 2 }
        checking.cancel()
        try await Task.sleep(for: .milliseconds(20))
        let before = await service.listings.count
        _ = try await service.listDirectory(profile: profile, path: order[99]) // Lets the held one answer.
        _ = try await service.listDirectory(profile: profile, path: order[99])
        do { _ = try await checking.value; XCTFail("Cancelled") } catch is CancellationError { }
        await worker.cancelAndDrain()
        try await waitUntil { await service.activeListings == 0 }
        let after = await service.listings.count
        XCTAssertEqual(after, before + 2)
    }

    /// A listing the drop doesn't end holds the check up until its own deadline and no longer. That is a timeout, so
    /// the rest are made again alone.
    func testACheckWaitsForAListingTheDropDidNotEndOnlyUntilItsOwnDeadline() async throws {
        let (service, order) = await dropping(stuck: [38: .milliseconds(100)])
        let plan = try await check(service).get(), most = await service.mostAgain, cancelled = await service.stuckCancelled
        XCTAssertEqual(plan.planned.count, 100); XCTAssertEqual(most, 1); XCTAssertEqual(cancelled, 0, "It timed out by itself")
        let counts = Dictionary(grouping: await service.listings, by: { $0 }).mapValues(\.count)
        XCTAssertEqual(Set(counts.filter { $0.value > 1 }.keys), Set(order[30...45])); XCTAssertEqual(counts.values.max(), 2)
    }

    func testCancellingACheckThatWaitsForAListingTheDropDidNotEndReturnsAtOnce() async throws {
        let (service, order) = await dropping(stuck: [38: .seconds(3_600)])
        let checking = Task { await self.check(service) }
        // Everything else has ended, and nothing is made again until that one has.
        try await waitUntil { let active = await service.activeListings, listed = await service.listings.count; return listed > 46 && active == 1 }
        try await Task.sleep(for: .milliseconds(20))
        let before = await service.listings
        XCTAssertEqual(before.count { $0 == order[30] }, 1)
        checking.cancel()
        _ = await checking.value
        let after = await service.listings.count, cancelled = await service.stuckCancelled
        XCTAssertEqual(cancelled, 1, "Not after its hour"); XCTAssertEqual(after, before.count)
    }
}
