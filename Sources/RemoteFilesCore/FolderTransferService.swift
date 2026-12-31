import Citadel
import Foundation
import os

/// One job owns its connection. Closing it to abort a blocked read can never
/// interrupt browsing, editing or a different queue's in-flight publication.
protocol FolderTransferService: Sendable {
    func prepare(_ job: FolderTransfer) async throws
    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws
    func create(_ path: String) async throws
    func establish(_ path: String, id: UUID) async throws
    func confirm(_ path: String, id: UUID) async throws -> Bool
    func release(_ path: String, id: UUID) async throws
    func details(_ path: String) async throws -> TransferSourceVersion
    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult]
    func finish() async
}

/// Only a transfer that observed the existing root requests can opt into a
/// larger file window. A restored job may have no directory work left.
protocol FolderTransferTimingReporting: Sendable {
    var folderTiming: FolderTransferTiming { get }
}

struct FolderTransferTiming: Sendable {
    struct Sample: Sendable {
        let lookup: Duration
        let followUp: Duration
    }

    private let first = OSAllocatedUnfairLock<Sample?>(initialState: nil)
    var sample: Sample? { first.withLock { $0 } }

    func record(lookup: Duration, followUp: Duration) {
        first.withLock { value in
            if value == nil { value = Sample(lookup: lookup, followUp: followUp) }
        }
    }
}

struct FolderSFTPService: FolderTransferService, FolderTransferTimingReporting {
    let job: FolderTransfer
    let host: SFTPRemoteFileService
    let folderTiming = FolderTransferTiming()
    private let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)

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
        try await host.enumerateForTransfer(profile: job.profile, path: path, canonicalRoot: job.remotePath,
                                            rootTiming: path.utf8.elementsEqual(job.remotePath.utf8) ? folderTiming : nil,
                                            receive: receive)
    }

    func create(_ path: String) async throws {
        try await host.createFolder(profile: job.profile, directory: RemotePath.parent(of: path), name: RemotePath.name(of: path))
    }

    func details(_ path: String) async throws -> TransferSourceVersion {
        try await host.transferVersion(profile: job.profile, path: path, canonicalRoot: job.remotePath)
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
        try await check(path, id: id, removing: false)
    }

    func release(_ path: String, id: UUID) async throws {
        _ = try await check(path, id: id, removing: true)
    }

    private func check(_ path: String, id: UUID, removing: Bool) async throws -> Bool {
        let name = try marker(path, id: id)
        return try await host.manage(profile: job.profile) { sftp in
            let current = try await sftp.sendRealPath(atPath: path).get()
            guard current.utf8.elementsEqual(path.utf8) else { throw RemoteMoveError.locationMoved }
            let attributes: SFTPFileAttributes
            do { attributes = try await sftp.sendLinkAttributes(at: name).get() }
            catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile { return false }
            guard let permissions = attributes.permissions, permissions & 0o170000 == 0o040000
            else { throw FolderTransferFailure.conflict }
            if removing {
                // RMDIR can remove only this exact empty marker. Never remove a
                // file, a link or a nonempty folder to make cleanup succeed.
                try Task.checkCancellation()
                try await sftp.sendRemoveDirectory(at: name).get()
            }
            return true
        }
    }

    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await host.downloadFolderMember(profile: job.profile, path: path, canonicalRoot: job.remotePath,
                                            destination: url, limit: limit, expectedSize: size, expectedDate: date,
                                            resumeVersion: resume, batch: batch, progress: progress)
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
