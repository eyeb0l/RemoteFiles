import Foundation
import Observation

/// One foreground job across all windows of a library. Only the summaries live here.
/// The detached worker owns traversal, the member journal and every payload file.
@MainActor @Observable
public final class FolderTransferManager {
    private static var sharedManagers: [String: FolderTransferManager] = [:]
    public static func shared(directory: URL) throws -> FolderTransferManager {
        let key = LocalStoreKey.path(of: directory)
        if let manager = sharedManagers[key] { return manager }
        let manager = try FolderTransferManager(directory: directory)
        sharedManagers[key] = manager
        return manager
    }

    private static let maximumItems = 100
    #if REMOTEFILES_SFTP_BENCHMARK
    @ObservationIgnored var benchmarkUpdate: ((FolderTransfer) -> Void)?
    @ObservationIgnored var benchmarkStats: (width: Int, credit: Int, commits: Int, changes: Int, peak: Int) = (0, 0, 0, 0, 0)
    private func record(_ engine: FolderTransferWorker) async { benchmarkStats = await engine.stats }
    #endif
    private let directory: URL
    private let files: SavedQueueFiles<FolderTransfer>
    private var revision: UInt64
    private var scenes: Set<UUID> = []
    public var isForeground: Bool { !scenes.isEmpty }
    public private(set) var items: [FolderTransfer]
    public private(set) var activeID: UUID?
    public private(set) var persistenceError: String?

    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var inspecting: UUID?
    @ObservationIgnored private var reviewID: UUID?
    @ObservationIgnored private var reviewedJob: UUID?
    @ObservationIgnored private var stop: (FolderTransfer.State, String?)?
    @ObservationIgnored var writeList: (Data, URL) throws -> Void = { bytes, url in
        try bytes.write(to: url, options: [.atomic, .protected])
    }
    @ObservationIgnored var availableBytes: @Sendable (URL) -> Int64? = { url in
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }
    private struct Change {
        let profile: UUID
        let path: String
        let parent: String
        let sequence: Int
    }
    private var recentChanges: [Change] = []
    private var revisionFloor = 0
    public func changes(on connection: UUID, in directory: String) -> Int {
        recentChanges.last(where: {
            $0.profile == connection && ($0.parent.utf8.elementsEqual(directory.utf8) ||
                RemoteResourcePath.contains(directory, in: $0.path))
        })?.sequence ?? revisionFloor
    }

    init(directory: URL) throws {
        try FileManager.default.createTransferDirectory(at: directory)
        try FolderLocal.requireDirectory(directory)
        self.directory = directory
        let files = SavedQueueFiles<FolderTransfer>(
            list: directory.appendingPathComponent("folders.json"),
            unsaved: directory.appendingPathComponent("folders.unsaved.json"),
            limit: 4 * 1024 * 1024, tooLarge: FolderTransferFailure.invalid)
        self.files = files
        let saved = try files.open()
        guard saved.items.count <= Self.maximumItems, Set(saved.items.map(\.id)).count == saved.items.count,
              saved.revision < UInt64.max else { throw FolderTransferFailure.invalid }
        var restored = saved.items
        var remaining = UInt64(DownloadManager.maximumStoredBytes)
        for index in restored.indices {
            var job = restored[index]
            try job.validate()
            guard job.reservation <= remaining else { throw FolderTransferFailure.invalid }
            remaining -= job.reservation
            // Older removals cleared prepared without clearing acknowledged
            // progress. An unfinished capture cannot have sent a file.
            if job.retiring == nil, !job.prepared, job.state == .cancelled || job.state == .failed,
               job.completedFiles > 0 || job.bytes > 0 {
                job.retiring = true
            }
            if job.isRetiring {
                // No deletion task survives launch. The only safe action is
                // to retry local removal, never the remote transfer.
                if job.state == .cancelled { job.recordStop(.failed, reason: nil) }
            } else if job.state == .preparing || job.state == .running {
                job.recordStop(.interrupted, reason: job.prepared ? FolderTransferFailure.interrupted.localizedDescription
                    : "Preparation didn’t finish. Remove this transfer and choose the folder again.")
            } else if let guidance = job.removalGuidance {
                // Includes a cancelled or interrupted capture saved by a
                // previous app version before its worker could drain.
                job.message = guidance
            }
            restored[index] = job
        }
        items = restored
        revision = saved.revision
        // No implicit reconnect or retry. In particular, never reconstruct a
        // security-scoped Files selection from a saved path.
    }

    public func setForeground(_ foreground: Bool, sceneID: UUID) {
        if foreground { scenes.insert(sceneID) }
        else { removeScene(sceneID) }
    }

    public func removeScene(_ sceneID: UUID) {
        guard scenes.remove(sceneID) != nil, scenes.isEmpty else { return }
        if let reviewedJob { discardUploadReview(reviewedJob) }
        if let id = activeID {
            requestStop(id, state: .interrupted, reason: FolderTransferFailure.interrupted.localizedDescription)
        }
    }

    @discardableResult
    public func download(profile: ConnectionProfile, entry: RemoteEntry, trusted: ServerHostKeys,
                         service: MultiHostFileService) throws -> UUID {
        guard entry.kind == .directory, entry.link == nil, entry.exportFilename == nil,
              entry.navigationRoot == nil, entry.canonicalRoot.map({ RemoteResourcePath.contains(entry.path, in: $0) }) ?? true
        else { throw FolderTransferFailure.invalid }
        let job = FolderTransfer(profile: profile, name: entry.name, remotePath: entry.path, direction: .download, trusted: trusted)
        try start(job, source: nil, service: FolderSFTPService(job, service))
        return job.id
    }

    @discardableResult
    public func upload(source: URL, name: String, profile: ConnectionProfile, directory: String,
                       trusted: ServerHostKeys, service: MultiHostFileService) throws -> UUID {
        guard source.isFileURL, OfflineFolderPin.validPath(directory) else { throw FolderTransferFailure.invalid }
        let path = try ManagedPath.newFolder(in: directory, name: name)
        let job = FolderTransfer(profile: profile, name: name, remotePath: path, direction: .upload, trusted: trusted)
        try start(job, source: source, service: FolderSFTPService(job, service))
        return job.id
    }

    public func retry(_ id: UUID, profile: ConnectionProfile, trusted: ServerHostKeys, service: MultiHostFileService) throws {
        guard let job = items.first(where: { $0.id == id }), job.canRetry else { throw FolderTransferFailure.invalid }
        guard job.matches(profile, trusted: trusted) else { throw FolderTransferFailure.changed }
        try start(job, source: nil, service: FolderSFTPService(job, service))
    }

    /// Only inspect local evidence. Nothing is read from the server until the
    /// exact entries have been shown and the caller explicitly chooses recover.
    public func reviewUpload(_ id: UUID) async throws -> FolderUploadReview {
        try Task.checkCancellation()
        guard isForeground else { throw FolderTransferFailure.unavailable }
        guard worker == nil, inspecting == nil else { throw FolderTransferFailure.busy }
        guard let job = items.first(where: { $0.id == id }), job.canRetry, !job.sealing,
              job.direction == .upload, job.discoveryComplete else { throw FolderTransferFailure.invalid }
        let paths = FolderLocal(root: directory, job: job)
        let nonce = UUID()
        inspecting = id
        reviewedJob = id
        reviewID = nonce
        var delivered = false
        defer {
            inspecting = nil
            if !delivered { discardUploadReview(id, reviewID: nonce) }
        }
        let inspection = Task.detached(priority: .userInitiated) {
            try paths.validateContainer()
            let store = try FolderLedger(directory: paths.ledger, restoring: job)
            try Task.checkCancellation()
            let totals = try store.totals()
            guard totals.files == job.files, totals.listedBytes == job.totalBytes,
                  job.reservation == job.totalBytes, totals.completedFiles >= job.completedFiles,
                  totals.publishing > 0 else { throw FolderTransferFailure.invalid }
            let entries = try store.unresolvedPublications().map { member in
                try Task.checkCancellation()
                guard let size = member.size else { throw FolderTransferFailure.invalid }
                let entry = FolderUploadReview.Entry(id: member.id, path: member.path, size: size,
                                                    modifiedAt: member.modifiedAt, canAcceptFinal: member.state == .publishing)
                guard entry.matches(member) else { throw FolderTransferFailure.invalid }
                return entry
            }
            try store.close()
            return FolderUploadReview(id: nonce, jobID: id, entries: entries)
        }
        let review = try await withTaskCancellationHandler {
            try await inspection.value
        } onCancel: { inspection.cancel() }
        try Task.checkCancellation()
        guard isForeground, reviewID == nonce, items.contains(job) else { throw FolderTransferFailure.changed }
        delivered = true
        return review
    }

    /// Losing a window can revoke an inspection while its detached read is
    /// still in progress. A late dismissal cannot revoke another window's review.
    public func discardUploadReview(_ jobID: UUID, reviewID: UUID? = nil) {
        guard reviewedJob == jobID, reviewID == nil || reviewID == self.reviewID else { return }
        self.reviewID = nil
        reviewedJob = nil
    }

    public func recover(_ review: FolderUploadReview, profile: ConnectionProfile, trusted: ServerHostKeys,
                        service: MultiHostFileService) throws {
        guard reviewID == review.id, reviewedJob == review.jobID, let job = items.first(where: { $0.id == review.jobID }),
              job.canRetry, job.direction == .upload, !job.sealing else { throw FolderTransferFailure.invalid }
        defer { discardUploadReview(job.id, reviewID: review.id) }
        try Task.checkCancellation()
        guard job.matches(profile, trusted: trusted) else { throw FolderTransferFailure.changed }
        try start(job, source: nil, service: FolderSFTPService(job, service), review: review)
    }

    func start(_ job: FolderTransfer, source: URL?, service: any FolderTransferService,
               review: FolderUploadReview? = nil) throws {
        guard isForeground else { throw FolderTransferFailure.unavailable }
        guard worker == nil, inspecting == nil else { throw FolderTransferFailure.busy }
        if let review {
            try Task.checkCancellation()
            guard reviewID == review.id, reviewedJob == job.id, review.jobID == job.id, job.direction == .upload,
                  !job.sealing, job.canRetry else { throw FolderTransferFailure.invalid }
        }
        reviewID = nil
        reviewedJob = nil
        try job.validate()
        var next = job
        if let index = items.firstIndex(where: { $0.id == job.id }) {
            guard source == nil, items[index] == job, job.canRetry else { throw FolderTransferFailure.invalid }
            next.state = .running
            next.message = nil
            items[index] = next
        } else {
            guard items.count < Self.maximumItems else { throw FolderTransferFailure.full }
            guard !job.prepared, job.state == .preparing, (source != nil) == (job.direction == .upload)
            else { throw FolderTransferFailure.invalid }
            items.insert(next, at: 0)
        }
        let budget = items.lazy.filter { $0.id != job.id }.reduce(UInt64(DownloadManager.maximumStoredBytes)) {
            $0 - $1.reservation
        }
        // A terminated process might leave any part of a capture. Reserve the
        // possible allocation until the worker commits the exact staged size.
        if source != nil {
            next.reservation = budget
            items[0] = next
        }
        do { try persist() }
        catch {
            if let index = items.firstIndex(where: { $0.id == job.id }) {
                items[index] = job
                items[index].state = .failed
                items[index].message = error.localizedDescription
            }
            throw error
        }
        activeID = job.id
        stop = nil
        let paths = FolderLocal(root: directory, job: next)
        let engine = FolderTransferWorker(job: next, locations: paths, service: service, budget: budget,
                                          available: availableBytes) { [self] update, save in
            try await receive(update, save: save)
        }
        worker = Task.detached(priority: .userInitiated) { [self] in
            let result = await engine.run(source: source, review: review)
            #if REMOTEFILES_SFTP_BENCHMARK
            await record(engine)
            #endif
            await finish(result)
        }
    }

    private func receive(_ update: FolderTransfer, save: Bool) throws {
        guard activeID == update.id, stop == nil, let index = items.firstIndex(where: { $0.id == update.id })
        else { throw CancellationError() }
        items[index] = update
        #if REMOTEFILES_SFTP_BENCHMARK
        benchmarkUpdate?(update)
        #endif
        if save { try persist() }
    }

    private func finish(_ result: FolderTransferWorker.Outcome) {
        var final = result.job
        guard final.id == activeID, let index = items.firstIndex(where: { $0.id == final.id }) else { return }
        if let stop, final.state != .completed {
            var reason = stop.1
            if final.prepared, result.journalFailed, let diagnostic = final.message {
                // Pause still wins. It must not hide a failed durable save.
                reason = reason.map { $0 + "\n" + diagnostic } ?? diagnostic
            }
            final.recordStop(stop.0, reason: final.prepared ? reason : "Preparation didn’t finish. Choose the folder again.")
        }
        items[index] = final
        do { try persist() }
        catch {
            items[index].state = .failed
            items[index].message = error.localizedDescription
        }
        #if REMOTEFILES_SFTP_BENCHMARK
        benchmarkUpdate?(items[index])
        #endif
        if final.direction == .upload, final.prepared {
            let sequence = (recentChanges.last?.sequence ?? revisionFloor) &+ 1
            if recentChanges.count == Self.maximumItems {
                // Conservatively invalidate snapshots older than the bounded history.
                revisionFloor = recentChanges.removeFirst().sequence
            }
            recentChanges.append(Change(profile: final.profile.id, path: final.remotePath,
                                        parent: RemotePath.parent(of: final.remotePath), sequence: sequence))
        }
        stop = nil
        worker = nil
        activeID = nil
    }

    public func pause(_ id: UUID) { requestStop(id, state: .paused, reason: nil) }
    public func cancel(_ id: UUID) { requestStop(id, state: .cancelled, reason: nil) }

    public func interrupt(reason: String) async {
        if let reviewedJob { discardUploadReview(reviewedJob) }
        guard let id = activeID, let worker else { return }
        requestStop(id, state: .interrupted, reason: reason)
        await worker.value
    }

    private func requestStop(_ id: UUID, state: FolderTransfer.State, reason: String?) {
        discardUploadReview(id)
        guard activeID == id, stop == nil, let index = items.firstIndex(where: { $0.id == id }) else { return }
        stop = (state, reason)
        worker?.cancel()
        items[index].recordStop(state, reason: reason)
        try? persist()
        // Keep the active slot occupied until the transport and journal have
        // returned. A publication acknowledged in the meantime still counts.
    }

    public func completedURL(_ id: UUID) throws -> URL {
        guard let job = items.first(where: { $0.id == id }), job.direction == .download,
              job.state == .completed, activeID != id else { throw FolderTransferFailure.incomplete }
        let paths = FolderLocal(root: directory, job: job)
        try paths.validateContainer()
        try FolderLocal.requireDirectory(paths.payload)
        return paths.payload
    }

    public func remove(_ id: UUID) throws {
        guard id != activeID, id != inspecting else { throw FolderTransferFailure.busy }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        discardUploadReview(id)
        let paths = FolderLocal(root: directory, job: items[index])
        guard !removing.contains(id) else { return }
        // Retire the row durably before deleting anything. On a crash or a
        // partially failed removal, it can be removed again but never resumed.
        let previous = items[index]
        items[index].state = .cancelled
        items[index].prepared = false
        items[index].sealing = false
        items[index].retiring = true
        items[index].message = "Removal didn’t finish. Remove this transfer again."
        do { try persist() }
        catch { items[index] = previous; throw error }
        removing.insert(id)
        items[index].message = nil
        Task.detached(priority: .utility) { [self] in
            do {
                try paths.remove()
                await finishRemoval(id, error: nil)
            } catch { await finishRemoval(id, error: error.localizedDescription) }
        }
    }

    @ObservationIgnored private var removing: Set<UUID> = []
    private func finishRemoval(_ id: UUID, error: String?) {
        removing.remove(id)
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if let error {
            items[index].state = .failed
            items[index].message = "Couldn’t remove local files. " + error
        } else { items.remove(at: index) }
        try? persist()
    }

    private func persist() throws {
        guard revision < UInt64.max else { throw FolderTransferFailure.invalid }
        for item in items { try item.validate() }
        revision += 1
        persistenceError = files.write(.init(revision: revision, items: items), encode: { [files] queue in
            let bytes = try JSONEncoder().encode(queue)
            guard bytes.count <= files.limit else { throw FolderTransferFailure.invalid }
            return bytes
        }, using: writeList)
        if let persistenceError { throw FolderTransferFailure.save(persistenceError) }
    }
}
