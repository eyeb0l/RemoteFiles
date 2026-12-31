#if os(macOS) && REMOTEFILES_SFTP_BENCHMARK
import Foundation
@testable import RemoteFilesCore

extension TransferBenchmarks {
    /// Construction uses the same host and key checks as the product. For the
    /// warm control only, authenticate the pinned job connection before timing.
    struct FolderCase {
        let job: FolderTransfer
        let transport: FolderSFTPService

        init?(_ setup: Setup) async throws {
            let mode = setup.request.mode
            guard mode == "folderget" || mode == "folderput" else { return nil }
            guard let trusted = await setup.service.trustedHostKeys(for: setup.profile) else { throw Failure("Missing host pins") }
            job = FolderTransfer(profile: setup.profile, name: "source",
                                 remotePath: mode == "folderput" ? setup.output.appendingPathComponent("source").path : setup.source.path,
                                 direction: mode == "folderput" ? .upload : .download, trusted: trusted)
            transport = FolderSFTPService(job, host: setup.service.host(setup.profile))
            if setup.request.warm { try await transport.prepare(job) }
        }
    }

    @MainActor func folder(_ setup: Setup, _ task: FolderCase, _ time: Timeline) async throws -> () throws -> Void {
        let manager = try FolderTransferManager(directory: setup.queue)
        manager.setForeground(true, sceneID: UUID())
        let job = task.job
        let writer = manager.writeList
        var saves = 0, encoded = 0
        manager.writeList = { data, url in
            try writer(data, url)
            saves += 1
            encoded += data.count
        }
        var discovered = false, prepared = false, completions = 0
        manager.benchmarkUpdate = { update in
            time.published(active: 1)
            if update.prepared && !prepared { time.mark("preparedMS"); prepared = true }
            if update.discoveryComplete && !discovered { time.mark("discoveredMS"); discovered = true }
            if update.completedFiles > completions { completions = update.completedFiles; time.completed() }
        }
        let override = setup.request.width.map { ($0, setup.request.credit ?? 1 << 20) }
        let omitSizes = setup.request.omitListedSizes == true
        try FolderTransferWorker.$window.withValue(override) {
            try FolderTransferWorker.$omitListedSizes.withValue(omitSizes) {
                try manager.start(job, source: job.direction == .upload ? setup.source : nil, service: task.transport)
            }
        }
        time.mark("enqueuedMS")
        while manager.activeID != nil { try await Task.sleep(for: .milliseconds(1)) }
        guard let final = manager.items.first, final.state == .completed else {
            throw Failure(manager.items.first?.message ?? manager.persistenceError ?? "Folder did not complete")
        }
        settings = ["width": manager.benchmarkStats.width, "credit": manager.benchmarkStats.credit,
                    "journalCommits": manager.benchmarkStats.commits, "journalChanges": manager.benchmarkStats.changes,
                    "peakFiles": manager.benchmarkStats.peak, "parentSaves": saves, "parentBytes": encoded]
        if omitSizes { settings["labOmitListedSizes"] = 1 }
        return {
            try require(saves > 0 && manager.persistenceError == nil && completions == setup.request.count &&
                        final.files == setup.request.count && final.completedFiles == final.files &&
                        final.discoveryComplete && final.bytes == final.totalBytes && final.failed == 0 &&
                        final.skipped == 0 && final.id == job.id && final.remotePath.utf8.elementsEqual(job.remotePath.utf8),
                        "Invalid folder completion")
            let restored = try FolderTransferManager(directory: setup.queue)
            try require(restored.items == [final] && restored.activeID == nil, "Invalid folder restoration")
            let paths = FolderLocal(root: setup.queue, job: job)
            if job.direction == .download {
                try require(try restored.completedURL(job.id) == paths.payload, "Unexpected export location")
            }
            let ledger = try FolderLedger(directory: paths.ledger, create: false)
            defer { try? ledger.close() }
            let totals = try ledger.totals()
            try require(totals.files == setup.request.count && totals.completedFiles == totals.files &&
                        totals.directories == totals.completedDirectories && totals.failed == 0 && totals.skipped == 0 &&
                        totals.completedBytes == final.bytes && totals.listedBytes == final.bytes, "Incomplete saved membership")
            for kind in [FolderMember.Kind.file, .directory] {
                var cursor: Int64 = 0
                while true {
                    let rows = try ledger.page(kind: kind, after: cursor, limit: 128, omitCompleted: false)
                    guard let last = rows.last else { break }
                    cursor = last.sequence
                    for row in rows {
                        let member = row.member
                        try require(member.state == .complete && member.problem == nil, "Unfinished member")
                        let file = setup.source.appendingPathComponent(member.path, isDirectory: kind == .directory)
                        if kind == .directory { try FolderLocal.requireDirectory(file) }
                        else {
                            let actual = try LocalFileTransferSource.version(of: file)
                            try require(member.bytes == actual.size && member.size == actual.size, "Saved wrong member size")
                        }
                    }
                }
            }
        }
    }
}
#endif
