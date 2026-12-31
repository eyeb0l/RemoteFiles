#if os(macOS) && REMOTEFILES_SFTP_BENCHMARK
import Foundation
import XCTest
@testable import RemoteFilesCore

/// No server or UI. Real managers, queue files, local upload staging and download destinations.
/// Run this suite serially. REMOTEFILES_AVALANCHE_QUEUE=1 selects the full series instead of a smoke run.
final class QueuePersistenceBenchmarkTests: XCTestCase {
    func testSavedTransferIdentityComesFromAdmissionEvenForEqualLengths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = ConnectionProfile(name: "From", host: "from.invalid", username: "fixture", identityID: UUID())
        let target = ConnectionProfile(name: "To", host: "to.invalid", username: "fixture", identityID: UUID())
        let a = TransferAdmission(id: UUID(), name: "a", source: .local)
        let b = TransferAdmission(id: UUID(), name: "b",
                                  source: .remote(profile: source, path: "/café/b", canonicalRoot: "/café"))
        for file in [a, b] { try Data([1, 2, 3]).write(to: root.appendingPathComponent(file.name)) }
        func row(_ file: TransferAdmission, from origin: ManagedTransfer.Source? = nil,
                 destination: ConnectionProfile? = nil, directory: String = "/out") -> ManagedTransfer {
            ManagedTransfer(id: file.id, destination: destination ?? target, directory: directory,
                            filename: file.name, source: origin ?? file.source, expectedBytes: 3,
                            conflict: .fail, state: .completed, sentBytes: 3, message: nil, partialVersion: nil, nameTaken: false)
        }
        func verify(_ rows: [ManagedTransfer], _ admissions: [TransferAdmission]? = nil) throws {
            try TransferAdmission.verify(rows, against: admissions ?? [a, b], source: root, destination: target, directory: "/out")
        }
        try verify([row(a), row(b)])
        XCTAssertThrowsError(try verify([row(a)]))
        XCTAssertThrowsError(try verify([row(a), row(a)]))
        XCTAssertThrowsError(try verify([row(a), row(a)], [a, a]))
        var renamed = row(a)
        renamed.filename = b.name
        XCTAssertThrowsError(try verify([renamed, row(b)]))
        for wrong in [row(b, from: .local), row(b, destination: source), row(b, directory: "/other"),
                      row(b, from: .remote(profile: target, path: "/café/b", canonicalRoot: "/café")),
                      row(b, from: .remote(profile: source, path: "/cafe\u{301}/b", canonicalRoot: "/café")),
                      row(b, from: .remote(profile: source, path: "/café/b", canonicalRoot: "/cafe\u{301}"))] {
            XCTAssertThrowsError(try verify([row(a), wrong]))
        }
    }

    @MainActor func testCaptureAccounting() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = TransferManager.files(in: root)
        let empty = SavedQueue<ManagedTransfer>(revision: 1, items: [])
        let refused: (Data, URL) throws -> Void = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        QueuePersistenceMetrics.start()
        defer { QueuePersistenceMetrics.stop() }
        XCTAssertNil(files.write(empty, using: { bytes, url in
            XCTAssertEqual(QueuePersistenceMetrics.snapshot().transfers.inFlight, 1)
            try bytes.write(to: url, options: .atomic)
        }))
        let primary = try Data(contentsOf: files.list)
        let next = SavedQueue<ManagedTransfer>(revision: 2, items: [])
        let encoded = { (queue: SavedQueue<ManagedTransfer>) in try JSONEncoder().encode(queue) }
        let saved = files.writeSnapshot(next, encode: encoded, using: refused)
        XCTAssertNotNil(saved.error)
        XCTAssertTrue(saved.stored)
        let fallback = try Data(contentsOf: files.unsaved)
        XCTAssertEqual(try files.open().revision, 2)
        let missing = TransferManager.files(in: root.appendingPathComponent("absent"))
        let lost = missing.writeSnapshot(next, encode: encoded, using: refused)
        XCTAssertEqual(lost.error, saved.error, "The primary error remains visible in both cases")
        XCTAssertFalse(lost.stored)
        XCTAssertEqual(try missing.open().revision, 0)
        let failed = files.writeSnapshot(empty, encode: { _ in throw CocoaError(.fileWriteUnknown) }, using: refused)
        XCTAssertNotNil(failed.error)
        XCTAssertFalse(failed.stored)
        XCTAssertEqual(try files.open().revision, 2)
        let captured = QueuePersistenceMetrics.stop()
        let totals = captured.transfers
        XCTAssertEqual(captured.downloads.saves, 0)
        XCTAssertEqual([totals.saves, totals.writes, totals.inFlight], [4, 2, 0])
        XCTAssertEqual([totals.encodingFailures, totals.writeFailures, totals.fallbackWrites, totals.fallbackFailures], [1, 2, 1, 1])
        XCTAssertEqual(totals.bytes, primary.count + fallback.count)
        XCTAssertEqual(totals.maxBytes, max(primary.count, fallback.count))
        XCTAssertGreaterThanOrEqual(totals.totalNS, totals.encodingNS)
        QueuePersistenceMetrics.start()
        XCTAssertNil(files.write(empty, using: { bytes, url in
            XCTAssertEqual(QueuePersistenceMetrics.stop().transfers.inFlight, 1)
            QueuePersistenceMetrics.start()
            try bytes.write(to: url, options: .atomic)
        }))
        XCTAssertEqual(QueuePersistenceMetrics.stop().transfers.saves, 0, "A late save belongs to its original capture")
    }

    private enum Kind: String, CaseIterable { case download, upload, copy }
    private struct Sample: Encodable {
        let kind: String, files: Int, bytesPerFile: UInt64, run: Int
        let enqueueNS: UInt64, drainNS: UInt64, callbacks: Int, capacityChecks: Int, capacityNS: UInt64
        let atEnqueue: QueuePersistenceMetrics.Totals, throughDrain: QueuePersistenceMetrics.Totals
    }

    @MainActor func testQueueOnly() async throws {
        let env = ProcessInfo.processInfo.environment
        let full = env["REMOTEFILES_AVALANCHE_QUEUE"] == "1"
        let runs = full ? Int(env["REMOTEFILES_BENCHMARK_RUNS"] ?? "1") : 1
        guard let runs, runs > 0 else { return XCTFail("Expected a positive run count") }
        for run in 1...runs {
            for count in full ? [1, 10, 100, 500] : [3] {
                for kind in Kind.allCases where kind != .download || count <= DownloadManager.maximumItems {
                    try await measure(kind, count: count, run: run)
                }
            }
        }
    }

    @MainActor private func measure(_ kind: Kind, count: Int, run: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ImmediateQueueTransport()
        let downloadDir = root.appendingPathComponent("downloads"), transferDir = root.appendingPathComponent("transfers")
        let downloads = try DownloadManager(service: service, directory: downloadDir)
        let transfers = try TransferManager(directory: transferDir)
        let source = ConnectionProfile(name: "Source", host: "source.invalid", username: "fixture", identityID: UUID())
        let target = ConnectionProfile(name: "Target", host: "target.invalid", username: "fixture", identityID: UUID())
        let entries = (0..<count).map { RemoteEntry(name: "\($0).bin", path: "/in/\($0).bin", kind: .file, size: service.size) }
        let incoming = transferDir.appendingPathComponent(TransferManager.incomingFolderName)
        if kind == .upload {
            try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
            for entry in entries { try service.payload.write(to: incoming.appendingPathComponent(entry.name)) }
        }
        var capacityChecks = 0, capacityNS: UInt64 = 0, callbacks = 0, idle: UInt64?
        let capacity = downloads.availableDeviceBytes
        downloads.availableDeviceBytes = { url in
            let before = DispatchTime.now().uptimeNanoseconds
            defer { capacityNS += DispatchTime.now().uptimeNanoseconds - before; capacityChecks += 1 }
            return capacity(url)
        }
        downloads.didChange = { [weak downloads] in
            callbacks += 1
            if let downloads, downloads.items.count == count, downloads.activeID == nil, !downloads.hasPendingDownloads {
                idle = DispatchTime.now().uptimeNanoseconds
            }
        }
        transfers.didChange = { [weak transfers] in
            callbacks += 1
            if let transfers, transfers.items.count == count, transfers.activeID == nil, !transfers.hasPendingTransfers {
                idle = DispatchTime.now().uptimeNanoseconds
            }
        }
        QueuePersistenceMetrics.start()
        defer { QueuePersistenceMetrics.stop() }
        let start = DispatchTime.now().uptimeNanoseconds
        switch kind {
        case .download:
            _ = try downloads.admitForBenchmark(entries, profile: source)
        case .upload:
            for entry in entries {
                try await transfers.enqueueUpload(consuming: incoming.appendingPathComponent(entry.name), named: entry.name,
                                                  to: target, directory: "/out", service: service)
            }
        case .copy:
            var failure: Error?
            transfers.savingOnce {
                for entry in entries {
                    do { try transfers.enqueueCopy(of: entry.selectedForTransfer, from: source, to: target, directory: "/out", service: service) }
                    catch { failure = error; break }
                }
            }
            if let failure { throw failure }
        }
        let enqueueNS = DispatchTime.now().uptimeNanoseconds - start
        let admitted = QueuePersistenceMetrics.snapshot()
        // Capture the timestamp in didChange itself so polling time is never added to the sample.
        let deadline = ContinuousClock.now + .seconds(90)
        while idle == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        let drainNS = try XCTUnwrap(idle, "Queue did not drain") - start
        let finished = QueuePersistenceMetrics.stop()
        let totals = kind == .download ? finished.downloads : finished.transfers
        guard totals.inFlight == 0, totals.saves > 0, totals.saves == totals.writes, totals.writeFailures == 0,
              downloads.persistenceError == nil, transfers.persistenceError == nil else { return XCTFail("Incomplete persistence sample") }
        // Reopen and verify outside both timings and counters.
        if kind == .download {
            let reopened = try DownloadManager(directory: downloadDir)
            guard reopened.items.map(\.id) == downloads.items.map(\.id),
                  reopened.items.map(\.filename) == entries.map(\.name) else { return XCTFail("Downloads changed on reopen") }
            for item in reopened.items {
                guard try Data(contentsOf: reopened.completedURL(item.id)) == service.payload else { return XCTFail("Bad download") }
            }
        } else {
            let reopened = try TransferManager(directory: transferDir)
            guard reopened.items == transfers.items, reopened.items.map(\.filename) == entries.map(\.name),
                  reopened.items.allSatisfy({ $0.state == .completed && $0.sentBytes == service.size }) else {
                return XCTFail("Transfer missing, failed or changed on reopen")
            }
        }
        let sample = Sample(kind: kind.rawValue, files: count, bytesPerFile: service.size, run: run,
                            enqueueNS: enqueueNS, drainNS: drainNS, callbacks: callbacks,
                            capacityChecks: capacityChecks, capacityNS: capacityNS,
                            atEnqueue: kind == .download ? admitted.downloads : admitted.transfers, throughDrain: totals)
        // Avoid buffered stdout splitting a sample around XCTest's stderr summary in a combined log.
        var line = Data("QUEUEBENCHJSON ".utf8)
        line.append(try JSONEncoder().encode(sample))
        line.append(UInt8(ascii: "\n"))
        try FileHandle.standardOutput.write(contentsOf: line)
    }
}

/// The callback sequence of a single non-empty chunk. Uploads stop at the queue boundary, without reading
/// their source or publishing anything remotely. Downloads need a real file for the manager's final checks.
private final class ImmediateQueueTransport: RemoteFileService, RemoteFileSessionClosing, OverlappedRemoteFileDownloading, BatchedTransferring {
    let payload = Data(repeating: 0x5a, count: 8_192)
    var size: UInt64 { UInt64(payload.count) }
    private let modified = Date(timeIntervalSince1970: 1_700_000_000)

    func downloadOverlappedFile(profile: ConnectionProfile, path: String, root: String, canonical: Bool, destination: URL, limit: Int,
                                batch: SnapshotTransferBatch, started: @escaping ManagedDownloadStartHandler,
                                progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        guard canonical, limit >= payload.count else { throw RemoteFileError.unsupportedFile }
        await started(RemoteFileVersion(size: size, modifiedAt: modified), 0)
        await progress(.init(totalBytes: size))
        try payload.write(to: destination)
        await progress(.init(receivedBytes: size, totalBytes: size))
        await progress(.init(receivedBytes: size, totalBytes: size, isComplete: true))
        return RemoteEntry(name: destination.lastPathComponent, path: path, kind: .file, size: size)
    }
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource, batch: SnapshotTransferBatch?,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        await started(.init(size: size, modifiedAt: modified), 0)
        await progress(.init(totalBytes: size))
        await progress(.init(receivedBytes: size, totalBytes: size))
        await progress(.init(receivedBytes: size, totalBytes: size, isComplete: true))
        return RemoteEntry(name: request.name, path: request.directory + "/" + request.name, kind: .file, size: size)
    }
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) async {}
    func closeSessionPreservingUnlockedIdentities() async {}
    func disconnect() async {}

    // Fail the benchmark if it stops exercising the expected batch paths.
    func downloadManagedSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                                     batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                                     progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func downloadManagedFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                             batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws { throw RemoteFileError.unsupportedFile }
    func transferVersion(profile: ConnectionProfile, path: String, canonicalRoot: String) async throws -> TransferSourceVersion { throw RemoteFileError.unsupportedFile }
    func readFileRange(profile: ConnectionProfile, path: String, canonicalRoot: String, offset: UInt64, count: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64, expecting version: TransferSourceVersion,
                    consume: @escaping @Sendable (Data) async throws -> Void) async throws { throw RemoteFileError.unsupportedFile }
    func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64, expecting version: TransferSourceVersion,
                    batch: SnapshotTransferBatch?, consume: @escaping @Sendable (Data) async throws -> Void) async throws { throw RemoteFileError.unsupportedFile }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
}
#endif
