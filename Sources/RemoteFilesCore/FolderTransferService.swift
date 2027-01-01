import Citadel
import Foundation
import NIOCore
import os

/// Several outstanding READs can contradict the same version. Checkpoint the
/// first rejection on the worker, even when the request that saw it is draining
/// after a different error. The enclosing GET joins all of those requests.
struct FolderDownloadAttempt: Sendable {
    private let changed = OSAllocatedUnfairLock(initialState: false)
    private let invalidate: @Sendable () async -> Void

    init(_ invalidate: @escaping @Sendable () async -> Void) {
        self.invalidate = invalidate
    }

    var invalidated: Bool { changed.withLock { $0 } }

    /// Stops this GET from publishing or saving its version again. The worker
    /// uses it alone for a change that it found and is recording itself.
    @discardableResult
    func reject() -> Bool {
        changed.withLock { seen in
            defer { seen = true }
            return !seen
        }
    }

    func sourceChanged() async {
        if reject() { await invalidate() }
    }
}

/// One job owns its connection. Closing it to abort a blocked read can never
/// interrupt browsing, editing or a different queue's in-flight publication.
protocol FolderTransferService: Sendable {
    func prepare(_ job: FolderTransfer) async throws
    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws
    /// `reads` is the most requests this listing may have in flight.
    func list(_ path: String, reads: Int, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws
    func create(_ path: String) async throws
    func establish(_ path: String, id: UUID) async throws
    func confirm(_ path: String, id: UUID) async throws -> Bool
    func release(_ path: String, id: UUID) async throws
    func details(_ path: String) async throws -> TransferSourceVersion
    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             attempt: FolderDownloadAttempt?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult]
    func finish() async
}

extension FolderTransferService {
    func list(_ path: String, reads: Int, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        try await list(path, receive: receive)
    }
}

/// Only a transfer that observed the existing root requests can opt into a
/// larger file window. A restored upload observes the first marker it confirms,
/// and a restored download the first file it opens.
protocol FolderTransferTimingReporting: Sendable {
    var folderTiming: FolderTransferTiming { get }
    /// True while a file whose check failed still waits for other replies.
    var downloadCheckFailed: Bool { get }
}

extension FolderTransferTimingReporting {
    var downloadCheckFailed: Bool { false }
}

/// An absent marker is a successful cleanup, but supplies no RMDIR timing.
protocol FolderMarkerRetirementReporting: FolderTransferService {
    func retireMarkerIfPresent(_ path: String, id: UUID) async throws -> Bool
}

extension FolderMarkerRetirementReporting {
    func release(_ path: String, id: UUID) async throws {
        _ = try await retireMarkerIfPresent(path, id: id)
    }
}

struct FolderTransferTiming: Sendable {
    struct Sample: Sendable {
        let lookup: Duration
        let followUp: Duration
    }

    /// Replies to any of the job's listings. They share one channel, so a server that
    /// answers in turn can keep some waiting behind the others for a long time.
    let listings = DeadlineExtension()
    private let state = OSAllocatedUnfairLock(initialState: (first: Sample?.none, lookups: [Duration](), omitsTypes: false))
    var sample: Sample? { state.withLock { $0.first } }

    /// The delay of any later folder's first request. It says nothing about
    /// the root, so a restored job still has no sample.
    func record(lookup: Duration) { state.withLock { $0.lookups.append(lookup) } }

    func record(lookup: Duration, followUp: Duration) {
        state.withLock { value in
            if value.first == nil { value.first = Sample(lookup: lookup, followUp: followUp) }
            value.lookups.append(lookup)
        }
    }

    func takeLookups() -> [Duration] {
        state.withLock { value in
            defer { value.lookups.removeAll(keepingCapacity: true) }
            return value.lookups
        }
    }

    /// The server's listings leave out file types, so each name costs a lookup.
    var omitsTypes: Bool {
        get { state.withLock { $0.omitsTypes } }
        nonmutating set { state.withLock { $0.omitsTypes = newValue } }
    }
}

/// A shared management deadline can return before the underlying request.
/// Fence the one RMDIR so a detached caller can neither submit it late nor
/// leave the folder's owner while its reply is still pending.
struct FolderMarkerRemoval: Sendable {
    private enum State: Sendable {
        case ready, submitted(EventLoopFuture<Void>), finished
    }

    private let state = OSAllocatedUnfairLock(initialState: State.ready)

    func submit(_ send: @Sendable () -> EventLoopFuture<Void>) async throws {
        let reply = try state.withLock { value in
            guard case .ready = value else { throw CancellationError() }
            try Task.checkCancellation()
            let reply = send()
            value = .submitted(reply)
            return reply
        }
        defer { state.withLock { $0 = .finished } }
        try await reply.get()
    }

    static func withDrain(close: @Sendable () async -> Void,
                          operation: (Self) async throws -> Void) async throws {
        let removal = Self()
        do { try await operation(removal) }
        catch {
            let pending = removal.state.withLock { value -> EventLoopFuture<Void>? in
                defer { value = .finished }
                if case .submitted(let reply) = value { return reply }
                return nil
            }
            if let pending {
                // Only detachment during RMDIR needs a forced close. A normal
                // refusal has already settled and must not interrupt peers.
                // Closing the private socket fails unanswered Citadel futures
                // locally, without waiting for the remote operation deadline.
                await close()
                _ = try? await pending.get()
            }
            throw error
        }
    }
}

struct FolderSFTPService: FolderMarkerRetirementReporting, FolderTransferTimingReporting {
    let job: FolderTransfer
    let host: SFTPRemoteFileService
    let folderTiming = FolderTransferTiming()
    private let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
    var downloadCheckFailed: Bool { batch.drainsFailedCheck }

    init(_ job: FolderTransfer, _ service: MultiHostFileService) {
        self.job = job
        host = service.newFolderHost()
    }

    #if REMOTEFILES_SFTP_BENCHMARK
    init(_ job: FolderTransfer, host: SFTPRemoteFileService) {
        self.job = job
        self.host = host
    }
    #endif

    func prepare(_ job: FolderTransfer) async throws {
        try await host.prepareForFolder(job)
    }

    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        try await list(path, reads: SFTPRemoteFileService.walkReadWindow, receive: receive)
    }

    func list(_ path: String, reads: Int, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        try await host.enumerateForTransfer(profile: job.profile, path: path, canonicalRoot: job.remotePath,
                                            reads: reads, timing: folderTiming, receive: receive)
    }

    func create(_ path: String) async throws {
        try await host.createFolder(profile: job.profile, directory: RemotePath.parent(of: path), name: RemotePath.name(of: path))
    }

    func details(_ path: String) async throws -> TransferSourceVersion {
        try await host.transferVersion(profile: job.profile, path: path, canonicalRoot: job.remotePath, listings: folderTiming.listings)
    }

    // SFTP v3 does not supply a persistent directory identifier. Keep an
    // exclusive, empty directory with a per-member unpredictable name until all
    // files are committed. It is under the same reserved prefix as upload parts.
    // Never adopt a replacement tree merely because REALPATH still matches.
    private func marker(_ path: String, id: UUID) throws -> String {
        guard OfflineFolderPin.validPath(path), RemoteResourcePath.contains(path, in: job.remotePath)
        else { throw FolderTransferFailure.invalid }
        return RemotePath.appending(UploadRequest.partialName(for: id) + ".folder", to: path)
    }

    func establish(_ path: String, id: UUID) async throws {
        let name = try marker(path, id: id)
        let root = path.utf8.elementsEqual(job.remotePath.utf8)
        try await host.manage(profile: job.profile) { [folderTiming] sftp in
            let start = root ? ContinuousClock.now : nil
            let current = try await sftp.sendRealPath(atPath: path).get()
            guard current.utf8.elementsEqual(path.utf8) else { throw RemoteMoveError.locationMoved }
            let checked = root ? ContinuousClock.now : nil
            try Task.checkCancellation()
            try await sftp.createDirectory(atPath: name)
            if let start, let checked {
                folderTiming.record(lookup: start.duration(to: checked), followUp: checked.duration(to: .now))
            }
        }
    }

    func confirm(_ path: String, id: UUID) async throws -> Bool {
        try await check(path, id: id, removal: nil)
    }

    func retireMarkerIfPresent(_ path: String, id: UUID) async throws -> Bool {
        var removed = false
        try await FolderMarkerRemoval.withDrain(close: { await host.closeSessionPreservingUnlockedIdentities() }) { removal in
            removed = try await check(path, id: id, removal: removal)
        }
        return removed
    }

    private func check(_ path: String, id: UUID, removal: FolderMarkerRemoval?) async throws -> Bool {
        let name = try marker(path, id: id)
        return try await host.manage(profile: job.profile) { [folderTiming] sftp in
            let start = ContinuousClock.now
            let current = try await sftp.sendRealPath(atPath: path).get()
            guard current.utf8.elementsEqual(path.utf8) else { throw RemoteMoveError.locationMoved }
            let checked = ContinuousClock.now
            let attributes: SFTPFileAttributes
            do { attributes = try await sftp.sendLinkAttributes(at: name).get() }
            catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile { return false }
            guard let permissions = attributes.permissions, permissions & 0o170000 == 0o040000
            else { throw FolderTransferFailure.conflict }
            // A retried upload confirms its first marker alone, and may create no folder.
            folderTiming.record(lookup: start.duration(to: checked), followUp: checked.duration(to: .now))
            if let removal {
                // RMDIR can remove only this exact empty marker. Never remove a
                // file, a link or a nonempty folder to make cleanup succeed.
                try await removal.submit { sftp.sendRemoveDirectory(at: name) }
            }
            return true
        }
    }

    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             attempt: FolderDownloadAttempt? = nil,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await host.downloadFolderMember(profile: job.profile, path: path, canonicalRoot: job.remotePath,
                                            destination: url, limit: limit, expectedSize: size, expectedDate: date,
                                            resumeVersion: resume, batch: batch, attempt: attempt,
                                            timing: folderTiming.sample == nil ? folderTiming : nil, progress: progress)
    }

    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let source = try FolderUploadSource(url: url, version: version)
        let publication = FolderUploadPublication(attempt: attempt, source: source)
        let request = UploadRequest(directory: RemotePath.parent(of: path), name: RemotePath.name(of: path),
                                    conflict: .fail, partialName: UploadRequest.partialName(for: id),
                                    resumeVersion: nil, limit: version.size)
        return try await host.uploadFile(profile: job.profile, request: request, source: source, batch: batch,
                                         folderUpload: publication, started: { _, _ in }, progress: progress)
    }

    func finish() async {
        await host.finishFolderTransfer(batch)
    }
}
