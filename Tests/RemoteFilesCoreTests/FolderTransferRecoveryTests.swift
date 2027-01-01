import Crypto
import Foundation
import NIOSSH
import XCTest
@testable import RemoteFilesCore
#if os(iOS)
@testable import RemoteFilesUI
#endif

/// A single synthetic upload destination. The preparation gate stays closed
/// after cancellation, like a Files provider inside a coordinated read.
private actor RecoveryUploadService: FolderTransferService {
    private var held: Bool
    private var waiter: CheckedContinuation<Void, Never>?
    private var marker: UUID?
    private(set) var writes: [String] = []
    var preparing: Bool { waiter != nil }
    init(hold: Bool = false) { held = hold }
    func prepare(_ job: FolderTransfer) async throws {
        if held { await withCheckedContinuation { waiter = $0 } }
        try Task.checkCancellation()
    }
    func releasePreparation() {
        held = false
        waiter?.resume()
        waiter = nil
    }
    func create(_ path: String) async throws {}
    func establish(_ path: String, id: UUID) async throws { marker = id }
    func confirm(_ path: String, id: UUID) async throws -> Bool { marker == id }
    func release(_ path: String, id: UUID) async throws {
        guard marker == id else { throw RemoteFileError.permissionDenied }
        marker = nil
    }
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult] {
        throw RemoteFileError.unsupportedFile
    }
    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        guard marker != nil, version.size == 1, try Data(contentsOf: url) == Data([7]) else { throw RemoteUploadError.sourceChanged }
        try await attempt.beforeCreation()
        try await attempt.beforePublication()
        writes.append(path)
        await progress(.init(receivedBytes: 1, totalBytes: 1, isComplete: true))
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: 1, modifiedAt: version.modifiedAt)
    }
    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        throw RemoteFileError.unsupportedFile
    }
    func details(_ path: String) async throws -> TransferSourceVersion { throw RemoteFileError.unsupportedFile }
    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             attempt: FolderDownloadAttempt?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func finish() async {}
}

@MainActor final class FolderTransferRecoveryTests: XCTestCase {
    private let profile = ConnectionProfile(name: "Archive", host: "archive.invalid", username: "reader",
                                            identityID: UUID(), startingDirectory: "/srv")
    private let capacity = UInt64(DownloadManager.maximumStoredBytes)

    private func job() throws -> FolderTransfer {
        let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        return FolderTransfer(profile: profile, name: "Notes", remotePath: "/srv/Notes", direction: .upload,
                              trusted: ServerHostKeys(destination: try HostKeyDetails(publicKey: key)))
    }
    private func manager(_ directory: URL, willDelete: @escaping @Sendable (FolderLocal) async throws -> Void = { _ in }) throws
        -> FolderTransferManager {
        let queue = try FolderTransferManager(directory: directory, willDelete: willDelete)
        queue.availableBytes = { _ in Int64.max }
        queue.setForeground(true, sceneID: UUID())
        return queue
    }
    /// Keep the saved list independent of the worker still exiting in the
    /// original library. No resume is allowed to depend on the original URL.
    private func reopenedSnapshot(_ directory: URL) throws -> FolderTransferManager {
        let copy = try temporaryFolder()
        try FileManager.default.copyItem(at: directory.appendingPathComponent("folders.json"),
                                         to: copy.appendingPathComponent("folders.json"))
        return try manager(copy)
    }
    private func start(_ job: FolderTransfer, on queue: FolderTransferManager, using service: RecoveryUploadService) throws {
        let source = try temporaryFolder()
        try Data([7]).write(to: source.appendingPathComponent("one"))
        try queue.start(job, source: source, service: service)
        addTeardownBlock { @MainActor in
            if let active = queue.activeID { queue.cancel(active) }
            await service.releasePreparation()
            try await waitUntil("recovery fixture worker to drain") { queue.activeID == nil }
        }
    }
    @discardableResult private func uploadOneByte(on queue: FolderTransferManager, using service: RecoveryUploadService,
                                                 succeeds: Bool = true) async throws -> FolderTransfer {
        let item = try job()
        try start(item, on: queue, using: service)
        try await waitUntil("one-byte upload to finish") { queue.activeID == nil }
        let result = try XCTUnwrap(queue.items.first { $0.id == item.id })
        XCTAssertEqual(result.state, succeeds ? .completed : .failed, result.message ?? "No message")
        XCTAssertEqual(result.completedFiles, succeeds ? 1 : 0)
        XCTAssertEqual(result.bytes, succeeds ? 1 : 0)
        XCTAssertEqual(result.reservation, succeeds ? 1 : 0)
        return result
    }
    private func remove(_ id: UUID, from queue: FolderTransferManager) async throws {
        try queue.remove(id)
        try await waitUntil("private files to be removed") {
            !queue.items.contains { $0.id == id && $0.state != .failed }
        }
        XCTAssertFalse(queue.items.contains { $0.id == id })
    }

    func testStopSnapshotRequiresRemovalWhileCleanDrainAllowsASecondSelection() async throws {
        for cancel in [false, true] {
            let directory = temporaryURL(), queue = try manager(directory)
            let original = try job(), service = RecoveryUploadService(hold: true)
            try start(original, on: queue, using: service)
            try await waitUntil("blocked preparation") { await service.preparing }
            let stopping = Task {
                if cancel { queue.cancel(original.id) }
                else { await queue.interrupt(reason: "Closing this connection.") }
            }
            let state: FolderTransfer.State = cancel ? .cancelled : .interrupted
            try await waitUntil("the stopped row to be persisted") { queue.items.first?.state == state }
            XCTAssertEqual(queue.activeID, original.id)
            let stopped = try XCTUnwrap(queue.items.first)
            XCTAssertEqual(stopped.reservation, capacity)
            XCTAssertEqual(stopped.message, try XCTUnwrap(stopped.removalGuidance))
            let restored = try reopenedSnapshot(directory)
            XCTAssertEqual(restored.items, [stopped])
            XCTAssertNil(restored.activeID)
            XCTAssertFalse(stopped.canRetry)
            XCTAssertThrowsError(try restored.start(stopped, source: nil, service: service))
            #if os(iOS)
            XCTAssertTrue(stopped.recoveryLabel?.hasPrefix("Remove this transfer") == true)
            XCTAssertTrue(stopped.activityLabel.contains("Remove this transfer"))
            XCTAssertEqual(stopped.action(activeID: nil), .none)
            #endif
            await service.releasePreparation()
            await stopping.value
            try await waitUntil { queue.activeID == nil }
            let clean = try XCTUnwrap(queue.items.first)
            XCTAssertEqual(clean.state, state)
            XCTAssertEqual(clean.reservation, 0)
            XCTAssertNil(clean.removalGuidance)
            XCTAssertEqual(try reopenedSnapshot(directory).items, [clean])
            try await uploadOneByte(on: queue, using: service)
            let next = RecoveryUploadService()
            try await uploadOneByte(on: restored, using: next, succeeds: false)
            let blocked = await next.writes
            XCTAssertTrue(blocked.isEmpty)
            try await remove(stopped.id, from: restored)
            try await uploadOneByte(on: restored, using: next)
            let accepted = await next.writes
            XCTAssertEqual(accepted, ["/srv/Notes/one"])
        }
    }

    func testInterruptedCleanupFailurePreservesRemovalAdviceAndBudget() async throws {
        let directory = try temporaryFolder()
        // Supply the same result the worker returns when its owned directory
        // cannot be cleaned. Exercise the stop override used by finish(_:).
        var failed = try job()
        failed.state = .interrupted
        failed.reservation = capacity
        failed.message = "Remove this transfer to release its private storage, then choose the folder again."
        let advice = failed.message
        failed.recordStop(.cancelled, reason: nil)
        XCTAssertEqual(failed.message, advice)
        XCTAssertFalse(failed.canRetry)
        // A previous version could also have saved the stopped row with no advice.
        var old = failed
        old.message = nil
        try JSONEncoder().encode(SavedQueue(revision: 1, items: [old]))
            .write(to: directory.appendingPathComponent("folders.json"), options: [.atomic, .protected])
        let restored = try manager(directory)
        XCTAssertEqual(restored.items, [failed])
        let locations = FolderLocal(root: directory, job: failed)
        try locations.create()
        let server = RecoveryUploadService()
        try await uploadOneByte(on: restored, using: server, succeeds: false)
        try await remove(failed.id, from: restored)
        XCTAssertFalse(FileManager.default.fileExists(atPath: locations.directory.path))
        try await uploadOneByte(on: restored, using: server)
    }

    func testRetiringAnAcknowledgedUploadKeepsCountsThroughRelaunchAndFailedRemoval() async throws {
        let directory = temporaryURL(), server = RecoveryUploadService(), release = LockedTestFlag()
        // Only Remove may delete here. Refuse the release that follows the upload.
        let queue = try manager(directory) { _ in if release.setOnce() { throw CocoaError(.fileWriteNoPermission) } }
        let uploaded = try await uploadOneByte(on: queue, using: server)
        try await waitUntil("the refused release") { queue.items.first?.message == FolderTransfer.releaseFailure }
        let files = FileManager.default, held = temporaryURL()
        let owned = FolderLocal(root: directory, job: uploaded).directory
        // A regular file at the UUID path makes FolderLocal refuse deletion.
        // Keep the synthetic payload aside to put back for a successful retry.
        try files.moveItem(at: owned, to: held)
        let unexpected = directory.appendingPathComponent(uploaded.id.uuidString)
        try Data([9]).write(to: unexpected)
        try queue.remove(uploaded.id)
        // Observe the row before yielding the main actor to finishRemoval.
        let retiring = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(retiring.state, .cancelled)
        let reopened = try reopenedSnapshot(directory)
        let interrupted = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual(interrupted.state, .failed)
        XCTAssertThrowsError(try reopened.start(interrupted, source: nil, service: server))
        try await waitUntil("refused local deletion") { queue.items.first?.state == .failed }
        let refused = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(try reopenedSnapshot(directory).items, [refused])
        XCTAssertEqual(try Data(contentsOf: unexpected), Data([9]))
        XCTAssertThrowsError(try queue.start(refused, source: nil, service: server))
        for row in [retiring, interrupted, refused] {
            XCTAssertTrue(row.isRetiring)
            XCTAssertFalse(row.canRetry)
            XCTAssertEqual(row.completedFiles, 1)
            XCTAssertEqual(row.bytes, 1)
            XCTAssertEqual(row.reservation, 1)
            XCTAssertEqual(row.removalGuidance != nil, row.state == .failed)
            #if os(iOS)
            XCTAssertEqual(row.removingLocalFiles, row.state == .cancelled)
            XCTAssertEqual(row.fileFraction, 1)
            XCTAssertTrue(row.progressLabel.contains("1 of 1 file"))
            XCTAssertTrue(row.activityLabel.contains("1 of 1 file"))
            XCTAssertFalse(row.activityLabel.contains("No files were uploaded"))
            XCTAssertFalse(row.activityLabel.contains("Choose the folder again"))
            XCTAssertEqual(row.recoveryLabel, row.removalGuidance)
            XCTAssertEqual(row.action(activeID: nil), .none)
            #endif
        }
        try files.removeItem(at: unexpected)
        try files.moveItem(at: held, to: owned)
        try await remove(uploaded.id, from: queue)
        let writes = await server.writes
        XCTAssertEqual(writes, ["/srv/Notes/one"])
    }
}
