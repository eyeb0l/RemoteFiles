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

    // Only one worker can finish between successful admissions. A failed
    // primary save blocks export here even if the fallback recorded success.
    @ObservationIgnored private var fallbackResult: (saved: FolderTransfer, displayed: FolderTransfer)?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var engine: FolderTransferWorker?
    @ObservationIgnored private var inspecting: (job: UUID, nonce: UUID, task: Task<FolderUploadReview, Error>)?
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

    /// Tests can hold or refuse the flush and each deletion, including those a launch starts.
    private let flushList: @Sendable (SavedQueueFiles<FolderTransfer>) throws -> Void
    private let willDelete: @Sendable (FolderLocal) async throws -> Void

    init(directory: URL, flushList: @escaping @Sendable (SavedQueueFiles<FolderTransfer>) throws -> Void = { try $0.flush() },
         willDelete: @escaping @Sendable (FolderLocal) async throws -> Void = { _ in }) throws {
        self.flushList = flushList
        self.willDelete = willDelete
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
            guard job.heldBytes <= remaining else { throw FolderTransferFailure.invalid }
            remaining -= job.heldBytes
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
        releaseCopies()
    }

    public func setForeground(_ foreground: Bool, sceneID: UUID) {
        guard foreground else { return removeScene(sceneID) }
        scenes.insert(sceneID)
        finishLocalWork()
    }

    /// The list and the copies can't be reached while the device is locked. This saves and deletes what had to
    /// wait: when the app comes to the front, and when iOS says they can be reached, which can be the later of the two.
    public func finishLocalWork() {
        if persistenceError != nil { try? persist() }
        releaseCopies()
    }

    public func removeScene(_ sceneID: UUID) {
        guard scenes.remove(sceneID) != nil, scenes.isEmpty else { return }
        if let reviewedJob { discardUploadReview(reviewedJob) }
        takeReader(of: Set(readings.keys))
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
        try await reviewUpload(id, didOpen: nil)
    }

    /// Tests can hold the actual journal open across revocation and removal.
    func reviewUpload(_ id: UUID, didOpen: (@Sendable () async -> Void)?) async throws -> FolderUploadReview {
        try Task.checkCancellation()
        guard isForeground else { throw FolderTransferFailure.unavailable }
        guard worker == nil, inspecting == nil else { throw FolderTransferFailure.busy }
        guard let job = items.first(where: { $0.id == id }), job.canRetry, !job.sealing,
              job.direction == .upload, job.discoveryComplete else { throw FolderTransferFailure.invalid }
        let paths = FolderLocal(root: directory, job: job)
        let nonce = UUID()
        reviewedJob = id
        reviewID = nonce
        var delivered = false
        defer {
            if inspecting?.nonce == nonce { inspecting = nil }
            if !delivered { discardUploadReview(id, reviewID: nonce) }
        }
        takeReader(of: [id])
        let inspection = Task.detached(priority: .userInitiated) { [closingReader] in
            await closingReader?.value
            try Task.checkCancellation()
            try paths.validateContainer()
            let store = try FolderLedger(directory: paths.ledger, restoring: job)
            if let didOpen { await didOpen() }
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
        inspecting = (id, nonce, inspection)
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

    /// Revoking consent doesn't close a detached reader's journal. Connection
    /// removal must wait for the reader, even if its window already went away.
    public func drainUploadInspection(for jobs: Set<UUID>) async {
        guard let pending = inspecting, jobs.contains(pending.job) else { return }
        discardUploadReview(pending.job, reviewID: pending.nonce)
        pending.task.cancel()
        _ = await pending.task.result
        // Either waiter can resume first. Never clear a newer inspection.
        if inspecting?.nonce == pending.nonce { inspecting = nil }
    }

    /// Up to 100 rows of a group, or only the counts. Keeps a stopped job's ledger open until `closeResults`,
    /// other work on that job or the last window leaving the foreground.
    public func results(_ id: UUID, in group: FolderTransferResult.Group? = nil, after: Int64 = 0) async throws -> FolderTransferResults {
        var page = try await readResults(id, in: group, after: after, limit: FolderTransferResults.pageLength)
        while page.rows.count < FolderTransferResults.pageLength, let next = page.next {
            var more = try await readResults(id, in: group, after: next, limit: FolderTransferResults.pageLength - page.rows.count)
            // The groups mean something else once the transfer starts or stops.
            guard more.isLive == page.isLive else { return try await results(id, in: group, after: after) }
            more.rows.insert(contentsOf: page.rows, at: 0)
            page = more
        }
        return page
    }

    private func readResults(_ id: UUID, in group: FolderTransferResult.Group?, after: Int64, limit: Int) async throws
        -> FolderTransferResults {
        while true {
            try Task.checkCancellation()
            guard isForeground else { throw FolderTransferFailure.unavailable }
            guard let job = items.first(where: { $0.id == id }), job.hasResults else { throw FolderTransferFailure.invalid }
            if activeID == id {
                if let page = try await engine?.results(in: group, after: after, limit: limit) { return page }
                // It's still connecting, or has closed its ledger and is about to finish.
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            if let inspecting, inspecting.job == id {
                _ = await inspecting.task.result
                if self.inspecting?.nonce == inspecting.nonce { self.inspecting = nil }
                continue
            }
            let reader = openReader(for: job)
            do {
                let opened = try await reader.opening.value
                let page = try await opened.results(in: group, after: after, limit: limit)
                if readings[id]?.nonce == reader.nonce { correct(id, from: opened) }
                return page
            } catch {
                // Whatever took the reader comes first. Then read from what it left.
                guard readings[id]?.nonce == reader.nonce else { continue }
                takeReader(of: [id])
                throw error
            }
        }
    }

    public func closeResults(_ id: UUID) { takeReader(of: [id]) }

    /// The row decides what comes next, so it can't say less than the results beside it.
    private func correct(_ id: UUID, from reader: FolderResultsReader) {
        // Its state and message can have changed since the reader opened. Only the counts come from there.
        guard fallbackResult == nil, let index = items.firstIndex(where: { $0.id == id }), items[index].canRetry,
              let corrected = reader.corrected(items[index]), corrected != items[index] else { return }
        items[index] = corrected
    }

    private typealias Reading = (nonce: UUID, opening: Task<FolderResultsReader, Error>)
    /// One for each job whose results are open. Two windows can show different jobs.
    @ObservationIgnored private var readings: [UUID: Reading] = [:]
    /// A ledger has one owner at a time, so everything that opens or deletes one waits for this first.
    @ObservationIgnored private var closingReader: Task<Void, Never>?
    /// Tests can hold a reader that has the ledger open but isn't ready yet.
    @ObservationIgnored var didOpenResults: (@Sendable () async -> Void)?
    var openResults: [UUID: UUID] { readings.mapValues(\.nonce) }

    private func openReader(for job: FolderTransfer) -> Reading {
        if let reading = readings[job.id] { return reading }
        let paths = FolderLocal(root: directory, job: job)
        let opening = Task.detached(priority: .userInitiated) { [closingReader, didOpenResults] in
            await closingReader?.value
            try Task.checkCancellation()
            let reader = try FolderResultsReader(job, in: paths)
            if let didOpenResults { await didOpenResults() }
            return reader
        }
        let opened: Reading = (UUID(), opening)
        readings[job.id] = opened
        return opened
    }

    /// Nobody can read through it again. `closingReader` says when it has let go of the ledger.
    private func takeReader(of jobs: Set<UUID>) {
        let taken = jobs.compactMap { readings.removeValue(forKey: $0)?.opening }
        guard !taken.isEmpty else { return }
        for opening in taken { opening.cancel() }
        closingReader = Task.detached(priority: .userInitiated) { [closingReader] in
            await closingReader?.value
            for opening in taken {
                if let reader = try? await opening.value { await reader.close() }
            }
        }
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
            // Only the primary save failed. Never replace the completed
            // fallback with a running row or repeat the transfer.
            if let fallbackResult, fallbackResult.saved.state == .completed, fallbackResult.displayed == job {
                try commitPrimary(items)
                releaseCopies()
                return
            }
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
            $0 - $1.heldBytes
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
        self.engine = engine
        takeReader(of: [job.id])
        worker = Task.detached(priority: .userInitiated) { [self, closingReader] in
            await closingReader?.value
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
        var backedUp = false
        do {
            let result = try writeSnapshot()
            if let error = result.error {
                backedUp = result.stored
                throw FolderTransferFailure.save(error)
            }
        } catch {
            items[index].state = .failed
            items[index].message = error.localizedDescription
            if backedUp { fallbackResult = (final, items[index]) }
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
        engine = nil
        activeID = nil
        releaseCopies()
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
        try remove([id])
    }

    /// Retire the whole selection in one snapshot before deleting any files.
    /// A busy job or failed save must not split a connection's local copies.
    public func remove(_ ids: Set<UUID>) throws {
        if let activeID, ids.contains(activeID) { throw FolderTransferFailure.busy }
        if let inspecting, ids.contains(inspecting.job) { throw FolderTransferFailure.busy }
        let indices = items.indices.filter { ids.contains(items[$0].id) && !removing.contains(items[$0].id) }
        guard !indices.isEmpty else { return }
        var retiring = items
        for index in indices {
            discardUploadReview(items[index].id)
            retiring[index].state = .cancelled
            retiring[index].prepared = false
            retiring[index].sealing = false
            retiring[index].retiring = true
            retiring[index].message = "Removal didn’t finish. Remove this transfer again."
        }
        try commitPrimary(retiring)
        let pending = indices.map { index in
            let job = items[index]
            removing.insert(job.id)
            items[index].message = nil
            return (job.id, FolderLocal(root: directory, job: job))
        }
        takeReader(of: ids)
        deleteInTurn { [self, closingReader] in
            await closingReader?.value
            for (id, paths) in pending {
                do {
                    try await willDelete(paths)
                    try paths.remove()
                    await finishRemoval(id, error: nil)
                } catch { await finishRemoval(id, error: error.localizedDescription) }
            }
        }
    }

    /// One local deletion at a time, so that Remove never walks a tree a release is still deleting.
    @ObservationIgnored private var deletion: Task<Void, Never>?
    private func deleteInTurn(_ work: @escaping @Sendable () async -> Void) {
        let previous = deletion
        deletion = Task.detached(priority: .utility) {
            await previous?.value
            await work()
        }
    }

    @ObservationIgnored private var releasing: UUID?
    /// Copies that couldn't be deleted since the last `releaseCopies`, so that a pass tries each once.
    @ObservationIgnored private var refusedReleases: Set<UUID> = []

    /// Delete the staged copies of finished uploads. The saved rows are the only record of the
    /// decision, so a launch finishes whatever a termination left and nothing asks the server.
    private func releaseCopies() {
        refusedReleases = []
        releaseNext()
    }

    /// Each release starts the next, so that Remove waits for one copy and not for all of them.
    private func releaseNext() {
        // A fallback or a failed save leaves unknown which rows would survive a relaunch.
        guard releasing == nil, worker == nil, fallbackResult == nil, persistenceError == nil,
              let job = items.first(where: {
                  $0.releasesCopy && $0.holdsLocalCopy && !removing.contains($0.id) && !refusedReleases.contains($0.id)
              }) else { return }
        releasing = job.id
        let paths = FolderLocal(root: directory, job: job)
        deleteInTurn { [self] in
            do {
                // A power failure must not keep the deletion and lose the completed row. Retry needs the copy.
                try flushList(files)
                try await willDelete(paths)
                try paths.releaseCopy()
                await finishRelease(job.id, succeeded: true)
            } catch { await finishRelease(job.id, succeeded: false) }
        }
    }

    private func finishRelease(_ id: UUID, succeeded: Bool) {
        releasing = nil
        defer { releaseNext() }
        // Nothing changed on disk after a failure. The next foreground, transfer or launch tries again.
        if !succeeded { refusedReleases.insert(id) }
        // Remove may have retired the row in the meantime. Its own deletion comes next.
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].releasesCopy else { return }
        items[index].message = succeeded ? nil : FolderTransfer.releaseFailure
        guard succeeded else { return }
        items[index].releasedCopy = true
        try? persist()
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
        // That save can have promoted a finished upload from the fallback. A refused copy waits for its next pass.
        releaseNext()
    }

    private func nextSnapshot(_ rows: [FolderTransfer]) throws -> SavedQueue<FolderTransfer> {
        guard revision < UInt64.max else { throw FolderTransferFailure.invalid }
        var snapshot = SavedQueue(revision: revision + 1, items: rows)
        // A removal or a retry of unfinished work supersedes the displayed
        // failure. Otherwise keep the durable result through later saves.
        if let fallbackResult, let index = rows.firstIndex(of: fallbackResult.displayed) {
            snapshot.items[index] = fallbackResult.saved
        }
        for item in snapshot.items { try item.validate() }
        return snapshot
    }

    private func encode(_ snapshot: SavedQueue<FolderTransfer>) throws -> Data {
        let bytes = try JSONEncoder().encode(snapshot)
        guard bytes.count <= files.limit else { throw FolderTransferFailure.invalid }
        return bytes
    }

    /// A rejected removal or retry of a completed save must leave the
    /// previous fallback intact. There may be no room for a compensating write.
    private func commitPrimary(_ rows: [FolderTransfer]) throws {
        let snapshot = try nextSnapshot(rows)
        do { try writeList(try encode(snapshot), files.list) }
        catch {
            persistenceError = error.localizedDescription
            throw FolderTransferFailure.save(error.localizedDescription)
        }
        // The primary now outranks any previous fallback, even if it can't be removed.
        try? FileManager.default.removeItem(at: files.unsaved)
        revision = snapshot.revision
        persistenceError = nil
        fallbackResult = nil
        items = snapshot.items
    }

    private func writeSnapshot() throws -> (error: String?, stored: Bool) {
        let snapshot = try nextSnapshot(items)
        revision = snapshot.revision
        let result = files.writeSnapshot(snapshot, encode: { try encode($0) }, using: writeList)
        persistenceError = result.error
        if let fallbackResult, result.stored {
            if result.error == nil {
                items = snapshot.items
                self.fallbackResult = nil
            } else if !snapshot.items.contains(fallbackResult.saved) {
                self.fallbackResult = nil
            }
        }
        return result
    }

    private func persist() throws {
        if let error = try writeSnapshot().error { throw FolderTransferFailure.save(error) }
    }
}
