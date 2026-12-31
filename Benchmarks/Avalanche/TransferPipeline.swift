#if os(macOS) && REMOTEFILES_SFTP_BENCHMARK
import Foundation
@testable import RemoteFilesCore

/// Measure a bounded loop over the existing checked, shared SFTP channel. This
/// isolates request scheduling. It has no persistent queue or recovery mechanism
/// and must never be reported as a user-visible folder transfer.
extension TransferBenchmarks {
    private struct File: Sendable {
        let name: String
        let bytes: Int
    }

    func pipeline(_ setup: Setup, _ time: Timeline) async throws -> () throws -> Void {
        let sending = setup.request.mode == "pipeput"
        let width = setup.request.width ?? 16
        let limit = setup.request.credit ?? (1 << 20)
        let files: [File]
        if sending {
            files = try FileManager.default.contentsOfDirectory(at: setup.source, includingPropertiesForKeys: [.fileSizeKey]).map { url in
                let version = try LocalFileTransferSource.version(of: url)
                return File(name: url.lastPathComponent, bytes: Int(version.size))
            }
        } else {
            let listing = try await setup.service.listDirectory(profile: setup.profile, path: setup.source.path)
            try require(listing.path.utf8.elementsEqual(setup.source.path.utf8), "Wrong canonical source")
            files = try listing.entries.map { entry in
                guard entry.kind == .file, let size = entry.size, let count = Int(exactly: size) else {
                    throw Failure("Expected regular files with sizes")
                }
                return File(name: entry.name, bytes: count)
            }
        }
        try require(files.count == setup.request.count && files.allSatisfy { RemotePath.isSafeLocalFilename($0.name) },
                    "Unsafe or incomplete fixture")
        time.mark("discoveredMS")
        let batch = SnapshotTransferBatch()
        do {
            try await withThrowingTaskGroup(of: Int.self) { group in
                var next = 0, running = 0, outstanding = 0
                while next < files.count || running > 0 {
                    while next < files.count, running < width {
                        try Task.checkCancellation()
                        let file = files[next]
                        guard running == 0 || file.bytes <= limit - outstanding else { break }
                        next += 1
                        running += 1
                        outstanding += file.bytes
                        time.published(active: running)
                        group.addTask {
                            let source = setup.source.appendingPathComponent(file.name)
                            let result: RemoteEntry
                            if sending {
                                let request = UploadRequest(directory: setup.output.path, name: file.name, conflict: .fail,
                                    partialName: UploadRequest.partialName(for: UUID()), limit: UInt64(DownloadManager.maximumFileBytes))
                                result = try await setup.service.uploadFile(profile: setup.profile, request: request,
                                    source: LocalFileTransferSource(url: source), batch: batch, started: { _, _ in }, progress: { _ in })
                            } else {
                                let target = setup.output.appendingPathComponent(file.name)
                                try Data().write(to: target, options: .withoutOverwriting)
                                result = try await setup.service.downloadOverlappedFile(profile: setup.profile, path: source.path,
                                    root: setup.source.path, canonical: true, destination: target, limit: max(1, file.bytes),
                                    batch: batch, started: { _, _ in }, progress: { _ in })
                            }
                            try require(result.size == UInt64(file.bytes), "Changed source during pipeline probe")
                            time.completed()
                            return file.bytes
                        }
                    }
                    guard let bytes = try await group.next() else { throw Failure("Worker vanished") }
                    outstanding -= bytes
                    running -= 1
                }
            }
        } catch {
            await setup.service.endSnapshotBatch(batch)
            throw error
        }
        await setup.service.endSnapshotBatch(batch)
        await setup.service.closeSessionPreservingUnlockedIdentities()
        return {}
    }
}

/// Use the app's ordered selection API where available. Baseline builds use
/// the original single-file loop. The saved IDs and final results are verified
/// in both cases. Keep the same source in the two benchmark arms.
@MainActor private protocol SelectionAdmission {
    func enqueueSelection(profile: ConnectionProfile, entries: [RemoteEntry], service: (any RemoteFileService)?,
                          onFailure: ((Error, ConnectionProfile) -> Void)?) -> [Result<UUID, Error>]
}

extension DownloadManager: SelectionAdmission {
    func admitForBenchmark(_ files: [RemoteEntry], profile: ConnectionProfile) throws -> [UUID] {
        try (self as any SelectionAdmission).enqueueSelection(profile: profile, entries: files, service: nil, onFailure: nil).map { try $0.get() }
    }
}

private extension SelectionAdmission where Self: DownloadManager {
    func enqueueSelection(profile: ConnectionProfile, entries: [RemoteEntry], service: (any RemoteFileService)?,
                          onFailure: ((Error, ConnectionProfile) -> Void)?) -> [Result<UUID, Error>] {
        entries.map { entry in
            Result { try enqueue(profile: profile, entry: entry.selectedForTransfer, service: service, onFailure: onFailure) }
        }
    }
}

// On the baseline every window is fixed. An explicit --window also disables
// adaptive widening on builds whose queue provides it, even at its default width.
@MainActor private protocol AdaptiveDownloads: AnyObject { var adaptsSmallDownloads: Bool { get set } }
private extension AdaptiveDownloads {
    var adaptsSmallDownloads: Bool { get { false } set {} }
}
extension DownloadManager: AdaptiveDownloads {
    func useFixedWindow() { (self as any AdaptiveDownloads).adaptsSmallDownloads = false }
    var adaptiveForBenchmark: Bool { (self as any AdaptiveDownloads).adaptsSmallDownloads }
}

@MainActor private protocol TransferWindow: AnyObject {
    var activeIDs: Set<UUID> { get }
    static var filesAtOnce: Int { get }
    static var bytesAtOnce: UInt64 { get }
}
private extension TransferWindow where Self: TransferManager {
    var activeIDs: Set<UUID> { activeID.map { [$0] } ?? [] }
    static var filesAtOnce: Int { 1 }
    static var bytesAtOnce: UInt64 { 0 }
}
extension TransferManager: TransferWindow {
    var activeRowsForBenchmark: Int { (self as any TransferWindow).activeIDs.count }
    static var settingsForBenchmark: [String: Int] {
        let type: any TransferWindow.Type = self
        return ["width": type.filesAtOnce, "credit": Int(type.bytesAtOnce)]
    }
}
#endif
