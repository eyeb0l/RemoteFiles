import XCTest
import CryptoKit
import NIOSSH
import os
@testable import RemoteFilesCore
#if os(iOS)
import UIKit
@testable import RemoteFilesUI
#endif

@MainActor
final class DownloadManagerTests: XCTestCase {
    private let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/safe")
    private func entry(_ name: String = "archive.zip", size: UInt64? = nil) -> RemoteEntry {
        .init(name: name, path: "/safe/" + name, kind: .file, size: size)
    }
    func testSelectionSavesOneOrderedListWithIndividualRejectionsAndExactRoots() async throws {
        let directory = temporaryURL()
        let manager = try DownloadManager(service: SharedChannelFixture(), directory: directory, fileLimit: 10)
        manager.setForeground(false)
        let list = directory.appendingPathComponent(DownloadManager.listName)
        func saved() throws -> SavedQueue<ManagedDownload> {
            try JSONDecoder().decode(SavedQueue<ManagedDownload>.self, from: Data(contentsOf: list))
        }
        let revision = try saved().revision
        var changes = 0
        manager.didChange = { changes += 1 }
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        let indexed = RemoteEntry(name: decomposed, path: "/\(decomposed)/docs/\(decomposed)", kind: .file,
                                  size: 10, canonicalRoot: "/\(decomposed)")
        let results = manager.enqueueSelection(profile: profile, entries: [
            entry(composed), entry("bad/name"), entry("huge", size: 11), indexed,
            .init(name: "link", path: "/safe/link", kind: .symlink)
        ])
        XCTAssertEqual(results.count, 5)
        let ids = try [results[0].get(), results[3].get()]
        XCTAssertThrowsError(try results[1].get()) { error in
            guard case OriginalFileExportError.invalidFilename = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try results[2].get()) { error in
            guard case OriginalFileExportError.tooLarge(10) = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try results[4].get()) { error in
            guard case OriginalFileExportError.notRegularFile = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(manager.enqueueSelection(profile: profile, entries: []).isEmpty)
        XCTAssertThrowsError(try manager.enqueueSelection(profile: profile, entries: [entry("..")])[0].get())
        let snapshot = try saved()
        XCTAssertEqual(snapshot.revision, revision + 1)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(snapshot.items.map(\.id), ids)
        XCTAssertEqual(snapshot.items.map(\.state), [.queued, .queued])
        let restored = try DownloadManager(directory: directory)
        XCTAssertEqual(restored.items.map(\.id), ids)
        XCTAssertEqual(restored.items.map(\.state), [.interrupted, .interrupted])
        XCTAssertEqual(restored.items.map { RemotePathKey($0.filename) }, [RemotePathKey(composed), RemotePathKey(decomposed)])
        XCTAssertEqual(restored.items.map { $0.canonicalRoot.map(RemotePathKey.init) },
                       [RemotePathKey("/safe"), RemotePathKey("/\(decomposed)")])
        XCTAssertEqual(restored.items.last.map { RemotePathKey($0.path) }, RemotePathKey(indexed.path))
    }

    func testSelectionUsesExactlyTheRemainingSlotsCountingHistory() async throws {
        let manager = try DownloadManager(service: SharedChannelFixture(), directory: temporaryURL())
        manager.setForeground(false)
        let count = DownloadManager.maximumItems - 1
        let first = manager.enqueueSelection(profile: profile, entries: (0..<count).map { entry("\($0).bin") })
        manager.cancel(try first[0].get())
        var changes = 0
        manager.didChange = { changes += 1 }
        let results = manager.enqueueSelection(profile: profile, entries: [entry(".."), entry("last"), entry("extra")])
        XCTAssertThrowsError(try results[0].get())
        XCTAssertEqual(try results[1].get(), manager.items.last?.id)
        XCTAssertThrowsError(try results[2].get()) { error in
            guard case DownloadManagerError.queueFull = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(manager.items.count, DownloadManager.maximumItems)
        XCTAssertEqual(manager.items.first?.state, .cancelled)
        XCTAssertEqual(manager.items.last?.filename, "last")
        XCTAssertEqual(changes, 1)
    }

    func testSelectionChargesEveryReservationAndRechecksDeviceSpaceOnRefill() async throws {
        let share = OfflineFolderDownload.overlapLimit(size: 1_000, fileLimit: .max)
        for device in [false, true] {
            let service = SharedChannelFixture(), directory = temporaryURL()
            let files = (0..<3).map { entry("\($0).bin", size: 1_000) }
            for file in files { await service.put(file.path, Data(repeating: 9, count: 1_000)) }
            let manager = try DownloadManager(service: service, directory: directory,
                                              totalLimit: device ? DownloadManager.maximumStoredBytes : 2 * share)
            var room = device ? 2 * share : 4 * share, reads = 0, changes = 0
            manager.availableDeviceBytes = { _ in reads += 1; return Int64(DownloadManager.reservedDeviceBytes + room) }
            manager.didChange = { changes += 1 }
            let ids = try manager.enqueueSelection(profile: profile, entries: files).map { try $0.get() }
            XCTAssertEqual(manager.activeIDs, Set(ids.prefix(2)))
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(changes, 1)
            let bytes = try Data(contentsOf: directory.appendingPathComponent(DownloadManager.listName))
            let saved = try JSONDecoder().decode(SavedQueue<ManagedDownload>.self, from: bytes)
            XCTAssertEqual(saved.items.map(\.state), [.downloading, .downloading, .queued])
            XCTAssertEqual(saved.items.map(\.id), ids)
            if device { room = 999 }
            try await waitUntil { manager.activeID == nil }
            XCTAssertGreaterThan(reads, 1)
            XCTAssertEqual(manager.items.map(\.state), [.completed, .completed, device ? .failed : .completed])
            if device { XCTAssertEqual(manager.items.last?.message, DownloadManagerError.deviceStorageFull.localizedDescription) }
        }
    }

    func testSelectionSavesRefusalsAndStartTogetherAndKeepsPendingBytesAcrossInterruption() async throws {
        let service = SharedChannelFixture(), directory = temporaryURL()
        await service.put("/safe/fits", Data([1, 2]))
        let manager = try DownloadManager(service: service, directory: directory, totalLimit: 4)
        manager.protectedDataAvailable = { false }
        var changes = 0, reads = 0
        manager.didChange = { changes += 1 }
        manager.availableDeviceBytes = { _ in reads += 1; return Int64(DownloadManager.reservedDeviceBytes + 2) }
        let files = [entry("quota", size: 5), entry("device", size: 3), entry("fits", size: 2)]
        let ids = try manager.enqueueSelection(profile: profile, entries: files).map { try $0.get() }
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(manager.items.map(\.state), [.failed, .failed, .downloading])
        XCTAssertEqual(manager.items[0].message, DownloadManagerError.storageFull.localizedDescription)
        XCTAssertEqual(manager.items[1].message, DownloadManagerError.deviceStorageFull.localizedDescription)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.last?.state, .pendingFinalization)
        manager.writeList = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        let next = try manager.enqueueSelection(profile: profile, entries: [entry("over", size: 3), entry("later", size: 1)])
            .map { try $0.get() }
        XCTAssertEqual(manager.items[3].message, DownloadManagerError.storageFull.localizedDescription)
        func fallback() throws -> SavedQueue<ManagedDownload> {
            let bytes = try Data(contentsOf: directory.appendingPathComponent(DownloadManager.unsavedListName))
            return try JSONDecoder().decode(SavedQueue<ManagedDownload>.self, from: bytes)
        }
        let admitted = try fallback()
        XCTAssertEqual(admitted.items.map(\.id), ids + next)
        XCTAssertEqual(admitted.items.map(\.state), [.failed, .failed, .pendingFinalization, .failed, .downloading])
        XCTAssertEqual(admitted.items[3].message, DownloadManagerError.storageFull.localizedDescription)
        let draining = manager.interruptNow(reason: "Stopped before suspension")
        let saved = try fallback()
        XCTAssertEqual(saved.revision, admitted.revision + 1)
        XCTAssertEqual(saved.items.map(\.id), ids + next)
        XCTAssertEqual(saved.items.map(\.state), [.failed, .failed, .pendingFinalization, .failed, .interrupted])
        await draining.value
        let restored = try DownloadManager(directory: directory, totalLimit: 4)
        XCTAssertEqual(restored.items.map(\.state), saved.items.map(\.state))
        XCTAssertEqual(restored.items.last?.message, "Stopped before suspension")
        restored.setForeground(true)
        XCTAssertEqual(try Data(contentsOf: restored.completedURL(ids[2])), Data([1, 2]))
        XCTAssertNil(restored.activeID)
    }

    func testSelectionRechecksCapacityAfterEvictingAPartial() async throws {
        let service = ResumableDownloadFixture(content: Data(repeating: 4, count: 10))
        await service.failNext(after: 6)
        let directory = temporaryURL()
        let manager = try DownloadManager(service: service, directory: directory, fileLimit: 10, totalLimit: 12)
        manager.availableDeviceBytes = { _ in Int64(DownloadManager.reservedDeviceBytes + 10) }
        let partial = try manager.enqueue(profile: profile, entry: entry("partial", size: 10))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.receivedBytes, 6)
        let folder = directory.appendingPathComponent(partial.uuidString)
        var reads = 0
        manager.availableDeviceBytes = { _ in
            reads += 1
            let available = FileManager.default.fileExists(atPath: folder.path) ? 4 : 10
            return Int64(DownloadManager.reservedDeviceBytes + available)
        }
        let results = manager.enqueueSelection(profile: profile, entries: [entry("refused", size: 6), entry("fits", size: 10)])
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(manager.items[1].message, DownloadManagerError.deviceStorageFull.localizedDescription)
        XCTAssertNil(manager.items[0].partialVersion)
        XCTAssertEqual(manager.activeID, try results[1].get())
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.last?.state, .completed)
    }

    func testSavedDownloadRowsKeepExactSpellingsAndEveryChangedField() async throws {
        let encoder = SavedQueueEncoder<ManagedDownload>()
        func item(_ name: String) -> ManagedDownload {
            var route = profile
            route.username = name
            return .init(id: UUID(), profile: route, path: "/\(name)/\(name)", canonicalRoot: "/\(name)", filename: name,
                         expectedBytes: 10, state: .queued, receivedBytes: 0, message: nil)
        }
        var revision: UInt64 = 0
        func check(_ items: [ManagedDownload], line: UInt = #line) throws {
            revision += 1
            let queue = SavedQueue(revision: revision, items: items)
            let bytes = try encoder.encodeDownloads(queue)
            let decoded = try JSONDecoder().decode(SavedQueue<ManagedDownload>.self, from: bytes)
            XCTAssertEqual(decoded.revision, revision, line: line)
            XCTAssertEqual(decoded.items.map(\.id), items.map(\.id), line: line)
            let canonical = JSONEncoder()
            canonical.outputFormatting = [.sortedKeys]
            XCTAssertEqual(try canonical.encode(decoded), try canonical.encode(queue), line: line)
        }
        let first = item("caf\u{e9}"), second = item("cafe\u{301}")
        var changed = first
        try check([first, second])
        try check([second, first])
        changed.state = .downloading
        try check([second, changed])
        changed.partialVersion = .init(size: 10, modifiedAt: Date(timeIntervalSince1970: 1_700_000_000))
        try check([second, changed])
        changed.receivedBytes = 4
        try check([second, changed])
        changed.state = .interrupted
        try check([second, changed])
        changed.message = first.filename
        try check([second, changed])
        changed.message = second.filename
        try check([second, changed])
        changed.partialVersion = nil
        try check([second, changed])
        changed.message = nil
        try check([changed])
        try check([])
    }

    func testPausePreservesBytesAcrossRelaunchAndResumeWaitsForForeground() async throws {
        let directory = temporaryURL()
        let content = Data("abcdef".utf8), service = ResumableDownloadFixture(content: content)
        await service.holdNext(after: 3)
        let manager = try DownloadManager(service: service, directory: directory)
        let active = try manager.enqueue(profile: profile, entry: entry())
        let queued = try manager.enqueue(profile: profile, entry: entry("queued.bin"))
        let next = try manager.enqueue(profile: profile, entry: entry("next.bin"))
        manager.pause(queued)
        try await waitUntil { manager.items.first?.receivedBytes == 3 }
        manager.pause(active)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.paused, .paused, .completed])
        XCTAssertTrue(manager.items[0].keepsPartialBytes)
        XCTAssertFalse(manager.items[0].isPending)
        await manager.interrupt(reason: "Disconnected")
        let restored = try DownloadManager(service: service, directory: directory)
        XCTAssertEqual(restored.items.map(\.state), [.paused, .paused, .completed])
        restored.setForeground(false)
        try restored.retry(active, profile: profile)
        try restored.retry(active, profile: profile) // A second tap keeps the bytes the first is to continue from.
        let cancelled = try restored.enqueue(profile: profile, entry: entry("cancel.bin"))
        restored.cancel(cancelled)
        try restored.removeFinished()
        XCTAssertEqual(restored.items.map(\.state), [.queued, .paused])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(next.uuidString).path))
        XCTAssertNil(restored.activeID)
        restored.setForeground(true)
        try await waitUntil { restored.activeID == nil }
        let starts = await service.starts
        XCTAssertEqual(starts, [0, 0, 3])
        XCTAssertEqual(try Data(contentsOf: restored.completedURL(active)), content)
        XCTAssertEqual(restored.items.last?.state, .paused)
        try restored.removeAll()
        XCTAssertTrue(restored.items.isEmpty)
    }

    func testClearFinishedPreservesUnfinishedAndUnprotectedDownloads() async throws {
        let directory = temporaryURL()
        let service = ResumableDownloadFixture(content: Data([1, 2, 3]))
        let manager = try DownloadManager(service: service, directory: directory)
        manager.protectedDataAvailable = { false }
        try manager.enqueue(profile: profile, entry: entry())
        try await waitUntil { manager.activeID == nil }
        await service.failNext(after: 1)
        try manager.enqueue(profile: profile, entry: entry("failed"))
        try await waitUntil { manager.activeID == nil }
        manager.setForeground(false)
        try manager.enqueue(profile: profile, entry: entry("interrupted"))
        await manager.interrupt(reason: "Disconnected")
        let cancelled = try manager.enqueue(profile: profile, entry: entry("cancelled"))
        manager.cancel(cancelled)
        try manager.removeFinished()
        XCTAssertEqual(manager.items.map(\.state), [.pendingFinalization, .failed, .interrupted])
        XCTAssertTrue(manager.items[1].keepsPartialBytes)
    }

    func testManagedBatchesFollowRoutesAndCloseOnlyTheFinishedHost() async throws {
        let directory = temporaryURL()
        let service = ResumableDownloadFixture(content: Data([1]))
        let manager = try DownloadManager(service: service, directory: directory)
        let other = ConnectionProfile(name: "B", host: "b.invalid", username: "b", identityID: UUID())
        try manager.enqueue(profile: profile, entry: entry("a"))
        try manager.enqueue(profile: profile, entry: .init(name: "b", path: "/safe/b", kind: .file, canonicalRoot: "/safe"))
        try manager.enqueue(profile: other, entry: entry("c"))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.completed, .completed, .completed])
        let events = await service.events
        XCTAssertEqual(events, ["file", "snapshot", "end", profile.id.uuidString, "file", "end", other.id.uuidString])
        let batches = await service.batches
        XCTAssertEqual(batches.count, 3)
        XCTAssertTrue(batches[0] === batches[1])
        XCTAssertFalse(batches[1] === batches[2])
    }

    /// Editing, removing or forgetting the host key of one connection stops only its downloads. Another
    /// connection's transfer keeps running, and its queued downloads start when the stopped one drains.
    func testInterruptingOneConnectionsDownloadsLeavesOthersRunning() async throws {
        let directory = temporaryURL()
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: UUID(), startingDirectory: "/safe")
        let service = HeldDownloadFixture(held: ["/safe/held.bin", "/safe/other-held.bin"])
        let manager = try DownloadManager(service: service, directory: directory)
        let running = try manager.enqueue(profile: other, entry: entry("other-held.bin"))
        let queued = try manager.enqueue(profile: profile, entry: entry("queued.bin"))
        let next = try manager.enqueue(profile: other, entry: entry("next.bin"))
        try await waitUntil { await service.waiting == ["/safe/other-held.bin"] }

        // A queued download of the connection is stopped; the other connection's transfer isn't touched.
        await manager.interrupt(reason: "Changed", where: { $0.profile.id == self.profile.id })
        XCTAssertEqual(manager.items.map(\.state), [.downloading, .interrupted, .queued])
        XCTAssertEqual(manager.items[1].message, "Changed")
        XCTAssertEqual(manager.activeID, running)
        var cancellations = await service.cancellations, closes = await service.sessionCloses
        XCTAssertEqual(cancellations, 0); XCTAssertEqual(closes, 0)
        // Nothing the selection leaves out is stopped, nor is a finished download.
        await manager.interrupt(reason: "Nothing", where: { _ in false })
        XCTAssertEqual(manager.items.map(\.state), [.downloading, .interrupted, .queued])

        // The active transfer is cancelled and its connection closed only when it is one of them, keeping
        // unlocked keys for the downloads left: only an explicit Disconnect locks them.
        try manager.retry(queued, profile: profile)
        await manager.interrupt(reason: "Removed", where: { $0.profile.id == other.id })
        XCTAssertEqual(manager.items.map(\.state)[0], .interrupted)
        XCTAssertEqual(manager.items[0].message, "Removed")
        XCTAssertEqual(manager.items[2].state, .interrupted, "A queued download of the same connection stops too")
        cancellations = await service.cancellations; closes = await service.sessionCloses
        XCTAssertEqual(cancellations, 1); XCTAssertGreaterThanOrEqual(closes, 1)
        // The queue isn't stopped: the remaining download of the other connection starts and finishes.
        try await waitUntil { manager.items.first { $0.id == queued }?.state == .completed }
        XCTAssertEqual(manager.items.first { $0.id == next }?.state, .interrupted)
        XCTAssertEqual(manager.items.first { $0.id == running }?.state, .interrupted)
        let disconnects = await service.disconnects
        XCTAssertEqual(disconnects, 0, "Stopping some downloads must not lock keys the others use")
    }

    func testIndexedDownloadRootSurvivesQueuedRelaunchFailureAndRetry() async throws {
        let directory = temporaryURL()
        let selected = RemoteEntry(name: "report.bin", path: "/safe/index/report.bin", kind: .file, canonicalRoot: "/safe/index")
        let manager = try DownloadManager(directory: directory)
        manager.setForeground(false)
        let id = try manager.enqueue(profile: profile, entry: selected, service: IndexedDownloadFixture())
        XCTAssertEqual(manager.items.first?.canonicalRoot, selected.canonicalRoot)
        let restored = try DownloadManager(directory: directory)
        XCTAssertEqual(restored.items.first?.state, .interrupted)
        XCTAssertEqual(restored.items.first?.canonicalRoot, selected.canonicalRoot)
        let unsupported = IndexedDownloadFixture(supportsSnapshots: false)
        try restored.retry(id, profile: profile, service: unsupported)
        try await waitUntil { restored.activeID == nil }
        XCTAssertEqual(restored.items.first?.state, .failed)
        XCTAssertEqual(restored.items.first?.canonicalRoot, selected.canonicalRoot)
        XCTAssertThrowsError(try restored.completedURL(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).path))
        let fallbacks = await unsupported.ordinaryRequests
        XCTAssertEqual(fallbacks, 0, "A service without snapshots must not fall back to an ordinary download")
        let supported = IndexedDownloadFixture()
        try restored.retry(id, profile: profile, service: supported)
        try await waitUntil { restored.activeID == nil }
        XCTAssertEqual(try Data(contentsOf: restored.completedURL(id)), Data("snapshot".utf8))
        let roots = await supported.snapshotRoots, ordinary = await supported.ordinaryRequests
        XCTAssertEqual(roots, ["/safe/index"]); XCTAssertEqual(ordinary, 0)
        let reopened = try DownloadManager(directory: directory)
        XCTAssertEqual(reopened.items.first?.canonicalRoot, selected.canonicalRoot)
        XCTAssertEqual(reopened.items.first?.state, .completed)
    }

    func testOlderDownloadManifestWithoutCanonicalRootRetainsOrdinaryBehavior() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1]))
        let manager = try DownloadManager(service: service, directory: directory)
        manager.setForeground(false)
        let id = try manager.enqueue(profile: profile, entry: entry())
        let manifest = directory.appendingPathComponent("downloads.json")
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(manager.items)) as? [[String: Any]])
        records[0].removeValue(forKey: "canonicalRoot")
        try JSONSerialization.data(withJSONObject: records).write(to: manifest)
        let restored = try DownloadManager(service: service, directory: directory)
        XCTAssertNil(restored.items.first?.canonicalRoot)
        try restored.retry(id, profile: profile)
        try await waitUntil { restored.activeID == nil }
        XCTAssertEqual(try Data(contentsOf: restored.completedURL(id)), Data([1]))
    }

    /// A name an earlier version let into the queue, with a separator beside a joiner, must not make
    /// the whole queue unavailable now that names are judged by their bytes. New ones are refused.
    func testAQueueHoldingANameAnEarlierVersionAcceptedStillOpens() async throws {
        let directory = temporaryURL()
        let manager = try DownloadManager(service: DownloadFixture(bytes: Data([1])), directory: directory)
        manager.setForeground(false)
        let id = try manager.enqueue(profile: profile, entry: entry())
        let manifest = directory.appendingPathComponent("downloads.json")
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(manager.items)) as? [[String: Any]])
        records[0]["filename"] = "docs/\u{200D}join.txt"
        try JSONSerialization.data(withJSONObject: records).write(to: manifest)
        let restored = try DownloadManager(directory: directory)
        XCTAssertEqual(restored.items.map(\.id), [id])
        XCTAssertThrowsError(try restored.enqueue(profile: profile, entry: .init(name: "docs/\u{200D}join.txt", path: "/safe/x", kind: .file)))
        records[0]["filename"] = "../escaped.txt"
        try JSONSerialization.data(withJSONObject: records).write(to: manifest)
        XCTAssertThrowsError(try DownloadManager(directory: directory), "What was always refused still is")
    }

    /// A user-chosen saved-index result outside the starting folder downloads, bounded by its
    /// index's own canonical root and never through an ordinary redirect-following download.
    func testIndexedDownloadsOutsideTheStartingFolderUseTheirIndexBoundary() async throws {
        let directory = temporaryURL()
        let service = IndexedDownloadFixture()
        let manager = try DownloadManager(service: service, directory: directory)
        let id = try manager.enqueue(profile: profile, entry: .init(name: "report.bin", path: "/outside/report.bin", kind: .file, canonicalRoot: "/outside"))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), Data("snapshot".utf8))
        let ordinary = await service.ordinaryRequests, roots = await service.snapshotRoots
        XCTAssertEqual(ordinary, 0); XCTAssertEqual(roots, ["/outside"])
    }

    /// An ordinary download outside the starting folder is bounded by the file's own folder.
    func testDownloadsOutsideTheStartingFolderUseTheFilesOwnFolder() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([7]))
        let manager = try DownloadManager(service: service, directory: directory)
        let id = try manager.enqueue(profile: profile, entry: .init(name: "notes.txt", path: "/elsewhere/project/notes.txt", kind: .file))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), Data([7]))
        let requests = await service.requests
        XCTAssertEqual(requests.map(\.root), ["/elsewhere/project"])
    }

    func testProtectionLockRacePreservesBytesReservesQuotaAndFinalizesWithoutNetwork() async throws {
        let directory = temporaryURL()
        let bytes = Data([0, 255, 13])
        let service = DownloadFixture(bytes: bytes)
        let manager = try DownloadManager(service: service, directory: directory, totalLimit: 3)
        var available = true
        manager.protectedDataAvailable = { available }
        manager.protectCompletedFile = { _ in
            available = false
            throw CocoaError(.fileWriteNoPermission)
        }
        let id = try manager.enqueue(profile: profile, entry: entry("one.bin", size: 3))
        try await waitUntil { manager.activeID == nil }
        let original = directory.appendingPathComponent(id.uuidString).appendingPathComponent("one.bin")
        XCTAssertEqual(manager.items.first?.state, .pendingFinalization)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertThrowsError(try manager.completedURL(id), "Unprotected output must not be exportable")
        try manager.retry(id, profile: profile)
        let second = try manager.enqueue(profile: profile, entry: entry("two.bin", size: 1))
        XCTAssertEqual(manager.items.first(where: { $0.id == second })?.state, .failed, "Pending bytes must reserve quota")
        await manager.interrupt(reason: "Disconnected")
        XCTAssertEqual(manager.items.first?.state, .pendingFinalization, "Disconnect must preserve fully received bytes")
        available = true
        manager.protectCompletedFile = { _ in }
        manager.finalizePendingDownloads()
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), bytes)
        let requests = await service.requests.count
        XCTAssertEqual(requests, 1, "Finalization must not download again")
    }

    func testPersistedPendingFinalizationSurvivesReopenAndFinishesOnForeground() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1, 2]))
        let manager = try DownloadManager(service: service, directory: directory)
        manager.protectedDataAvailable = { false }
        let id = try manager.enqueue(profile: profile, entry: entry())
        try await waitUntil { manager.activeID == nil }
        let reopened = try DownloadManager(service: service, directory: directory)
        XCTAssertEqual(reopened.items.first?.state, .pendingFinalization)
        XCTAssertThrowsError(try reopened.completedURL(id))
        var protectionCalls = 0
        reopened.protectCompletedFile = { _ in protectionCalls += 1 }
        reopened.setForeground(true)
        XCTAssertEqual(protectionCalls, 1)
        XCTAssertEqual(try Data(contentsOf: reopened.completedURL(id)), Data([1, 2]))
        let persisted = try DownloadManager(service: service, directory: directory)
        XCTAssertEqual(persisted.items.first?.state, .completed)
        let requests = await service.requests.count
        XCTAssertEqual(requests, 1)
    }

    func testLastFileIsSavedBeforeWaitingForTheChannelToClose() async throws {
        for locked in [false, true] {
            let directory = temporaryURL()
            let service = ResumableDownloadFixture(content: Data([1, 2]))
            await service.readOnEnd(directory.appendingPathComponent(DownloadManager.listName))
            let manager = try DownloadManager(service: service, directory: directory)
            manager.availableDeviceBytes = { _ in Int64(64) << 30 }
            manager.protectedDataAvailable = { !locked }
            let id = try manager.enqueue(profile: profile, entry: entry(size: 2))
            try await waitUntil { manager.activeID == nil }
            let bytes = await service.listAtEnd
            let saved = try JSONDecoder().decode(SavedQueue<ManagedDownload>.self, from: XCTUnwrap(bytes))
            let file = try XCTUnwrap(saved.items.first)
            XCTAssertEqual(file.id, id)
            XCTAssertEqual(file.state, locked ? .pendingFinalization : .completed)
            XCTAssertEqual(file.receivedBytes, 2)
            XCTAssertNil(file.partialVersion)
        }
    }

    func testLockedCompletionSurvivesRelaunchAndAnOlderFallbackCannotResurrectIt() async throws {
        let directory = temporaryURL()
        let manager = try DownloadManager(service: DownloadFixture(bytes: Data([1, 2])), directory: directory)
        manager.protectedDataAvailable = { false }
        let id = try manager.enqueue(profile: profile, entry: entry())
        manager.writeList = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        try await waitUntil { manager.activeID == nil }
        XCTAssertNotNil(manager.persistenceError)
        let fallback = directory.appendingPathComponent(DownloadManager.unsavedListName)
        let old = try Data(contentsOf: fallback)
        let restored = try DownloadManager(directory: directory)
        XCTAssertEqual(restored.items.first?.state, .pendingFinalization)
        XCTAssertThrowsError(try restored.completedURL(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fallback.path))
        restored.setForeground(true)
        XCTAssertEqual(try Data(contentsOf: restored.completedURL(id)), Data([1, 2]))
        try restored.remove(id)
        try old.write(to: fallback)
        XCTAssertTrue(try DownloadManager(directory: directory).items.isEmpty)
    }

    func testLockedPartialVersionSurvivesRelaunchAndForegroundRetriesFailedWrites() async throws {
        let directory = temporaryURL()
        let service = ResumableDownloadFixture(content: Data(0..<10))
        await service.failNext(after: 4)
        let manager = try DownloadManager(service: service, directory: directory)
        let id = try manager.enqueue(profile: profile, entry: entry(size: 10))
        manager.writeList = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        try await waitUntil { manager.activeID == nil }
        let restored = try DownloadManager(service: service, directory: directory)
        let version = await service.version
        XCTAssertEqual(restored.items.first?.partialVersion, version)
        XCTAssertEqual(restored.items.first?.receivedBytes, 4)
        let write = restored.writeList
        restored.writeList = manager.writeList
        try restored.retry(id, profile: profile)
        try await waitUntil { restored.activeID == nil }
        XCTAssertNotNil(restored.persistenceError)
        restored.writeList = write
        restored.setForeground(true)
        XCTAssertNil(restored.persistenceError)
        let starts = await service.starts
        XCTAssertEqual(starts, [0, 4])
        XCTAssertEqual(try DownloadManager(directory: directory).items.first?.state, .completed)
    }

    func testProtectionFailureWithAvailableDataFailsClosedAndCleansBytes() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1]))
        let manager = try DownloadManager(service: service, directory: directory)
        manager.protectedDataAvailable = { true }
        manager.protectCompletedFile = { _ in throw CocoaError(.fileWriteNoPermission) }
        let id = try manager.enqueue(profile: profile, entry: entry())
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertThrowsError(try manager.completedURL(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).path))
    }

    func testChangedPendingFileCannotFinalize() async throws {
        let directory = temporaryURL()
        let manager = try DownloadManager(service: DownloadFixture(bytes: Data([1])), directory: directory)
        manager.protectedDataAvailable = { false }
        let id = try manager.enqueue(profile: profile, entry: entry())
        try await waitUntil { manager.activeID == nil }
        let original = directory.appendingPathComponent(id.uuidString).appendingPathComponent("archive.zip")
        try Data([2, 3]).write(to: original)
        manager.protectedDataAvailable = { true }
        manager.finalizePendingDownloads()
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertThrowsError(try manager.completedURL(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }

    func testJobsUseInitiatingTransportAndFailureHandler() async throws {
        let directory = temporaryURL()
        let first = DownloadFixture(bytes: Data([1]), fails: true)
        let second = DownloadFixture(bytes: Data([2]))
        let manager = try DownloadManager(directory: directory)
        var failures: [String] = []
        let id = try manager.enqueue(profile: profile, entry: entry(), service: first,
                                     onFailure: { _, _ in failures.append("first") })
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(failures, ["first"])
        try manager.retry(id, profile: profile, service: second,
                          onFailure: { _, _ in failures.append("second") })
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), Data([2]))
        let firstRequests = await first.requests.count, secondRequests = await second.requests.count
        XCTAssertEqual(firstRequests, 1); XCTAssertEqual(secondRequests, 1)
        XCTAssertEqual(failures, ["first"])
    }
    func testOneBackgroundSceneDoesNotPauseAnotherForegroundScene() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1]), holdFirst: true)
        let manager = try DownloadManager(service: service, directory: directory)
        let first = UUID(), second = UUID()
        manager.setForeground(true, sceneID: first); manager.setForeground(true, sceneID: second)
        _ = try manager.enqueue(profile: profile, entry: entry("one.bin"))
        _ = try manager.enqueue(profile: profile, entry: entry("two.bin"))
        try await waitUntil { await service.requests.count == 1 }
        manager.setForeground(false, sceneID: first)
        XCTAssertTrue(manager.isForeground)
        await service.resume()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.completed, .completed])
        manager.removeScene(second)
        XCTAssertFalse(manager.isForeground)
        manager.removeScene(first)
        XCTAssertFalse(manager.isForeground)
    }
    func testRemovalFailureRetainsRecordAndStorageBudget() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1, 2, 3]))
        let manager = try DownloadManager(service: service, directory: directory, totalLimit: 3)
        let first = try manager.enqueue(profile: profile, entry: entry("one.bin", size: 3))
        try await waitUntil { manager.activeID == nil }
        manager.removeItem = { _ in throw CocoaError(.fileWriteNoPermission) }
        XCTAssertThrowsError(try manager.remove(first))
        XCTAssertEqual(manager.items.first?.state, .completed)
        let second = try manager.enqueue(profile: profile, entry: entry("two.bin", size: 3))
        XCTAssertEqual(manager.items.first(where: { $0.id == second })?.state, .failed)
        manager.removeItem = { try FileManager.default.removeItem(at: $0) }
        try manager.remove(first)
        XCTAssertFalse(manager.items.contains { $0.id == first })
    }
    func testAdjacentDownloadsShareOnlyTheSameForegroundRoute() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1]))
        let manager = try DownloadManager(service: service, directory: directory)
        for i in 0..<20 { _ = try manager.enqueue(profile: profile, entry: entry("\(i).txt", size: 1)) }
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "other", identityID: UUID())
        _ = try manager.enqueue(profile: other, entry: entry("last.txt", size: 1))
        try await waitUntil { manager.activeID == nil }
        let closes = await service.sessionCloses, disconnects = await service.disconnects
        XCTAssertEqual(closes, 2); XCTAssertEqual(disconnects, 0, "Closing a session must not lock its key")
        XCTAssertEqual(manager.items.filter { $0.state == .completed }.count, 21)
    }

    func testStorageRefusalDuringHandoffClosesTheSessionAndLetsLaterJobsRun() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([7]))
        let manager = try DownloadManager(service: service, directory: directory, totalLimit: 2)
        let first = try manager.enqueue(profile: profile, entry: entry("first.txt", size: 1))
        let oversized = try manager.enqueue(profile: profile, entry: entry("large.txt", size: 2))
        let last = try manager.enqueue(profile: profile, entry: entry("last.txt", size: 1))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(first)), Data([7]))
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(last)), Data([7]))
        XCTAssertEqual(manager.items.first { $0.id == oversized }?.state, .failed)
        let requests = await service.requests, closes = await service.sessionCloses
        XCTAssertEqual(requests.count, 2, "The refused file must not read any remote bytes")
        XCTAssertEqual(closes, 2, "A refused handoff ends the first job’s session")
    }

    func testSFTPForegroundClosePreservesUnlockedIdentityButDisconnectClearsIt() async throws {
        let directory = temporaryURL()
        let secrets = FixtureIdentitySecrets()
        let identities = IdentityStore(secretStore: secrets)
        let identity = try await identities.generate(name: "Download cache fixture")
        _ = try await identities.unlock(identity)
        let initialLoads = secrets.loadCount
        let service = SFTPRemoteFileService(identityStore: identities,
            trustStore: try HostTrustStore(fileURL: directory.appendingPathComponent("trust.json")),
            metadataStore: try MetadataStore(fileURL: directory.appendingPathComponent("library.json")))
        await service.closeSessionPreservingUnlockedIdentities()
        _ = try await identities.unlock(identity)
        XCTAssertEqual(secrets.loadCount, initialLoads)
        await service.disconnect()
        _ = try await identities.unlock(identity)
        XCTAssertGreaterThan(secrets.loadCount, initialLoads)
    }
    func testOriginalBytesPersistAndCanBeRemoved() async throws {
        let directory = temporaryURL()
        let bytes = Data([0, 255, 13, 10, 128])
        let service = DownloadFixture(bytes: bytes)
        let manager = try DownloadManager(service: service, directory: directory)
        // The limit a download is given is lowered to what the device has free, so the free space is
        // stated here and not left to whatever the machine running the test happens to have.
        manager.availableDeviceBytes = { _ in Int64(64) * 1024 * 1024 * 1024 }
        let id = try manager.enqueue(profile: profile, entry: entry())
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .completed)
        let url = try manager.completedURL(id)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let restored = try DownloadManager(service: service, directory: directory)
        XCTAssertEqual(try Data(contentsOf: restored.completedURL(id)), bytes)
        try restored.remove(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let requests = await service.requests
        XCTAssertEqual(requests.first?.root, "/safe", "A file's own folder bounds its download")
        XCTAssertEqual(requests.first?.limit, DownloadManager.maximumFileBytes)
    }
    func testRemoveAllKeepsOnlyDownloadsWhoseFilesCouldNotBeDeleted() async throws {
        let directory = temporaryURL()
        let manager = try DownloadManager(service: DownloadFixture(bytes: Data([1])), directory: directory)
        let retained = try manager.enqueue(profile: profile, entry: entry("retained.bin"))
        let removed = try manager.enqueue(profile: profile, entry: entry("removed.bin"))
        try await waitUntil { manager.activeID == nil }
        manager.removeItem = { url in
            if url.lastPathComponent == retained.uuidString { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        }
        XCTAssertThrowsError(try manager.removeAll())
        let reopened = try DownloadManager(directory: directory)
        XCTAssertEqual(reopened.items.map(\.id), [retained])
        XCTAssertEqual(try Data(contentsOf: reopened.completedURL(retained)), Data([1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(removed.uuidString).path))
        let later = try manager.enqueue(profile: profile, entry: entry("later.bin"))
        // The item reads completed before its worker closes the session; until then it is still
        // active, and removeAll() only cancels it.
        try await waitUntil { manager.activeID == nil && manager.items.first(where: { $0.id == later })?.state == .completed }
        manager.removeItem = { try FileManager.default.removeItem(at: $0) }
        try manager.removeAll()
        XCTAssertTrue(manager.items.isEmpty)
    }

    func testRemoveAllDrainsActiveTransferAndPreservesLaterEnqueues() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1]), holdFirst: true)
        let manager = try DownloadManager(service: service, directory: directory)
        let active = try manager.enqueue(profile: profile, entry: entry("active.bin"))
        _ = try manager.enqueue(profile: profile, entry: entry("queued.bin"))
        try await waitUntil { await service.requests.count == 1 }
        try manager.removeAll()
        XCTAssertEqual(manager.items.map(\.id), [active])
        XCTAssertEqual(manager.items.first?.state, .cancelled)
        let later = try manager.enqueue(profile: profile, entry: entry("later.bin"))
        await service.resume()
        try await waitUntil { manager.activeID == nil }
        let restored = try DownloadManager(directory: directory)
        XCTAssertEqual(restored.items.map(\.id), [later])
        XCTAssertEqual(restored.items.first?.state, .completed)
        let requests = await service.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(active.uuidString).path))
        try restored.removeAll()
        XCTAssertTrue(try DownloadManager(directory: directory).items.isEmpty)
    }

    func testCancellationDrainsBeforeNextJobAndDiscardsLateBytes() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1, 2]), holdFirst: true)
        let manager = try DownloadManager(service: service, directory: directory)
        let first = try manager.enqueue(profile: profile, entry: entry("first.bin"))
        _ = try manager.enqueue(profile: profile, entry: entry("second.bin"))
        try await waitUntil { await service.requests.count == 1 }
        manager.cancel(first)
        try await Task.sleep(for: .milliseconds(30))
        let count = await service.requests.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(manager.activeID, first)
        await service.resume()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.cancelled, .completed])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(first.uuidString).path))
        let maximum = await service.maximumConcurrent
        XCTAssertEqual(maximum, 1)
    }
    /// iOS may suspend the app the moment it gives back its background time, so by the time `interruptNow`
    /// returns the list, in memory and as saved, must already say what happened. Only the connection closing
    /// is left to wait for.
    func testAnInterruptionIsInTheSavedListBeforeItsConnectionHasClosed() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1]), holdFirst: true)
        let manager = try DownloadManager(service: service, directory: directory)
        _ = try manager.enqueue(profile: profile, entry: entry("held.bin"))
        _ = try manager.enqueue(profile: profile, entry: entry("queued.bin"))
        try await waitUntil { await service.requests.count == 1 }
        let draining = manager.interruptNow(reason: "Stopped by the test")
        // Nothing has been awaited since the call.
        XCTAssertEqual(manager.items.map(\.state), [.interrupted, .interrupted])
        let saved = String(decoding: try Data(contentsOf: directory.appendingPathComponent("downloads.json")), as: UTF8.self)
        XCTAssertEqual(saved.components(separatedBy: "Stopped by the test").count - 1, 2, "Both rows are saved as interrupted.")
        await service.resume()
        await draining.value
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.interrupted, .interrupted])
    }

    /// The download list can't be written while the device is locked. An interruption made then is in memory
    /// only, and is saved when the list next can be. If the app is ended first, the next launch finds the
    /// row as it was last saved, still downloading, and opens that as interrupted too: the row is the same
    /// but for its words, and Retry continues it.
    func testAnInterruptionThatCouldNotBeSavedIsStillAnInterruptedDownloadAtTheNextLaunch() async throws {
        let directory = temporaryURL(), copy = temporaryURL()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        let service = DownloadFixture(bytes: Data([1, 2, 3]), holdFirst: true)
        let manager = try DownloadManager(service: service, directory: directory)
        let id = try manager.enqueue(profile: profile, entry: entry("held.bin"))
        try await waitUntil { await service.requests.count == 1 }
        // As on a locked device: nothing can be written beside the list, so it can't be replaced.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let draining = manager.interruptNow(reason: "Stopped by the test")
        XCTAssertEqual(manager.items.map(\.state), [.interrupted])
        XCTAssertNotNil(manager.persistenceError, "The list could not be saved.")
        // The app is ended here: what the next launch has is the folder as it stands.
        try FileManager.default.copyItem(at: directory, to: copy)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: copy.path)
        let relaunched = try DownloadManager(service: service, directory: copy)
        XCTAssertEqual(relaunched.items.map(\.state), [.interrupted])
        XCTAssertEqual(relaunched.items.first?.message, "The app stopped before this download finished. Retry to continue.")
        try relaunched.retry(id, profile: profile)
        try await waitUntil { relaunched.activeID == nil }
        XCTAssertEqual(relaunched.items.map(\.state), [.completed])

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        await service.resume()
        await draining.value
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.interrupted])
        XCTAssertNil(manager.persistenceError, "Saved once the list could be written again.")
    }

    func testNewJobsKeepTheirContextsWhileInterruptedWorkerDrains() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1]), holdFirst: true)
        let manager = try DownloadManager(service: service, directory: directory)
        _ = try manager.enqueue(profile: profile, entry: entry("old.bin"))
        try await waitUntil { await service.requests.count == 1 }
        let interruption = Task { await manager.interrupt(reason: "Disconnected") }
        try await waitUntil { manager.items.first?.state == .interrupted }
        _ = try manager.enqueue(profile: profile, entry: entry("new-one.bin"))
        _ = try manager.enqueue(profile: profile, entry: entry("new-two.bin"))
        await service.resume()
        await interruption.value
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.interrupted, .completed, .completed])
        let requests = await service.requests.count
        XCTAssertEqual(requests, 3)
    }

    func testBackgroundFinishesActiveButDoesNotStartQueuedWork() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1]), holdFirst: true)
        let manager = try DownloadManager(service: service, directory: directory)
        _ = try manager.enqueue(profile: profile, entry: entry("one.bin"))
        _ = try manager.enqueue(profile: profile, entry: entry("two.bin"))
        try await waitUntil { await service.requests.count == 1 }
        manager.setForeground(false)
        await service.resume()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.completed, .queued])
        manager.setForeground(true)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.completed, .completed])
    }
    func testLimitsUnsafeNamesAndUnknownSizeGrowthFailClosed() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data(repeating: 1, count: 4), ignoreLimit: true)
        let manager = try DownloadManager(service: service, directory: directory, fileLimit: 3)
        XCTAssertThrowsError(try manager.enqueue(profile: profile, entry: entry("../secret")))
        XCTAssertThrowsError(try manager.enqueue(profile: profile, entry: entry(size: 4)))
        let id = try manager.enqueue(profile: profile, entry: entry())
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertThrowsError(try manager.completedURL(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).path))
    }
    func testTotalStorageBudgetAndRetryProfileBinding() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1, 2, 3]))
        let manager = try DownloadManager(service: service, directory: directory, fileLimit: 4, totalLimit: 4)
        let first = try manager.enqueue(profile: profile, entry: entry("one.bin", size: 3))
        let second = try manager.enqueue(profile: profile, entry: entry("two.bin", size: 3))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.completed, .failed])
        var changed = profile; changed.host = "different.invalid"
        XCTAssertThrowsError(try manager.retry(second, profile: changed))
        try manager.remove(first)
        try manager.retry(second, profile: profile)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .completed)
    }

    func testInterruptedDownloadKeepsItsBytesAcrossRelaunchAndRetryContinuesFromThem() async throws {
        let directory = temporaryURL()
        let content = Data((0..<10).map { UInt8($0 + 40) })
        let service = ResumableDownloadFixture(content: content)
        await service.failNext(after: 4)
        let manager = try DownloadManager(service: service, directory: directory)
        let id = try manager.enqueue(profile: profile, entry: entry(size: 10))
        try await waitUntil { manager.activeID == nil }
        let version = await service.version
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertEqual(manager.items.first?.keepsPartialBytes, true, "A dead network keeps the received bytes")
        XCTAssertEqual(manager.items.first?.receivedBytes, 4)
        XCTAssertEqual(manager.items.first?.partialVersion, version)

        let restored = try DownloadManager(service: service, directory: directory)
        XCTAssertEqual(restored.items.first?.keepsPartialBytes, true, "Kept bytes survive relaunch")
        XCTAssertEqual(restored.items.first?.receivedBytes, 4)
        try restored.retry(id, profile: profile)
        try await waitUntil { restored.activeID == nil }
        XCTAssertEqual(restored.items.first?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: restored.completedURL(id)), content)
        XCTAssertNil(restored.items.first?.partialVersion)
        let starts = await service.starts, resumes = await service.resumeVersions
        XCTAssertEqual(starts, [0, 4], "Retry continues from the kept bytes")
        XCTAssertEqual(resumes, [nil, version])
    }
    func testRetryStartsAgainWhenTheRemoteFileChanged() async throws {
        let directory = temporaryURL()
        let service = ResumableDownloadFixture(content: Data(repeating: 1, count: 10))
        await service.failNext(after: 4)
        let manager = try DownloadManager(service: service, directory: directory)
        let id = try manager.enqueue(profile: profile, entry: entry())
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.keepsPartialBytes, true)
        let changed = Data(repeating: 2, count: 12)
        await service.replace(content: changed, modifiedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try manager.retry(id, profile: profile)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), changed)
        let starts = await service.starts
        XCTAssertEqual(starts, [0, 0], "A changed file is downloaded from the beginning")
    }
    func testCancellationAndRefusalsDiscardKeptBytesButInterruptionKeepsThem() async throws {
        let directory = temporaryURL()
        let service = ResumableDownloadFixture(content: Data(repeating: 3, count: 10))
        await service.failNext(after: 4, with: RemoteFileError.permissionDenied)
        let manager = try DownloadManager(service: service, directory: directory)
        let refused = try manager.enqueue(profile: profile, entry: entry("refused.bin"))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertEqual(manager.items.first?.keepsPartialBytes, false, "Retrying a refusal would only repeat it")
        XCTAssertNil(manager.items.first?.partialVersion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(refused.uuidString).path))

        await service.failNext(after: 4)
        let kept = try manager.enqueue(profile: profile, entry: entry("kept.bin"))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.last?.keepsPartialBytes, true)
        manager.setForeground(false)
        try manager.retry(kept, profile: profile)
        XCTAssertEqual(manager.items.last?.state, .queued)
        await manager.interrupt(reason: "Disconnected")
        XCTAssertEqual(manager.items.last?.state, .interrupted)
        XCTAssertEqual(manager.items.last?.keepsPartialBytes, true, "An interrupted retry keeps its bytes")
        XCTAssertEqual(manager.items.last?.receivedBytes, 4)

        try manager.retry(kept, profile: profile)
        manager.cancel(kept)
        XCTAssertEqual(manager.items.last?.state, .cancelled)
        XCTAssertNil(manager.items.last?.partialVersion)
        XCTAssertEqual(manager.items.last?.receivedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(kept.uuidString).path),
                       "Cancelling gives up the kept bytes")
    }
    func testKeptBytesCountTowardStorageAndGiveWayToANewDownload() async throws {
        let directory = temporaryURL()
        let service = ResumableDownloadFixture(content: Data(repeating: 4, count: 10))
        await service.failNext(after: 6)
        let manager = try DownloadManager(service: service, directory: directory, fileLimit: 10, totalLimit: 12)
        let partial = try manager.enqueue(profile: profile, entry: entry("partial.bin", size: 10))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.receivedBytes, 6)
        let fresh = try manager.enqueue(profile: profile, entry: entry("fresh.bin", size: 10))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.last?.state, .completed, "Kept bytes must not block a new download")
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(fresh)).count, 10)
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertNil(manager.items.first?.partialVersion)
        XCTAssertEqual(manager.items.first?.receivedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(partial.uuidString).path))
        try manager.retry(partial, profile: profile)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .failed, "Without room, Retry still reports the storage limit")
        XCTAssertEqual(manager.items.first?.message, DownloadManagerError.storageFull.localizedDescription)
    }
    func testExpandedQuotasAdmitMultiGigabyteFiles() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data([1, 2, 3]))
        let manager = try DownloadManager(service: service, directory: directory)
        manager.availableDeviceBytes = { _ in Int64(64) * 1024 * 1024 * 1024 }
        let large = UInt64(3) * 1024 * 1024 * 1024
        XCTAssertThrowsError(try manager.enqueue(profile: profile, entry: entry("huge.bin", size: UInt64(DownloadManager.maximumFileBytes) + 1)))
        _ = try manager.enqueue(profile: profile, entry: entry("video.mov", size: large))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.completed])
        let limits = await service.requests.map(\.limit)
        XCTAssertEqual(limits, [DownloadManager.maximumFileBytes], "The transport may receive the whole per-file limit")
    }
    func testDownloadsLeaveReservedDeviceStorageFree() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data(repeating: 7, count: 10))
        let manager = try DownloadManager(service: service, directory: directory)
        var free = Int64(DownloadManager.reservedDeviceBytes + 5)
        manager.availableDeviceBytes = { _ in free }
        let id = try manager.enqueue(profile: profile, entry: entry("big.bin", size: 10))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertEqual(manager.items.first?.message, DownloadManagerError.deviceStorageFull.localizedDescription)
        let refused = await service.requests.count
        XCTAssertEqual(refused, 0, "A known-size file that cannot fit never opens a transfer")
        free = Int64(DownloadManager.reservedDeviceBytes + 10)
        try manager.retry(id, profile: profile)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .completed)
        let limits = await service.requests.map(\.limit)
        XCTAssertEqual(limits, [10])
    }
    func testUnknownSizeGrowthPastFreeDeviceStorageReportsDeviceStorage() async throws {
        let directory = temporaryURL()
        let service = DownloadFixture(bytes: Data(repeating: 7, count: 8), ignoreLimit: true)
        let manager = try DownloadManager(service: service, directory: directory)
        manager.availableDeviceBytes = { _ in Int64(DownloadManager.reservedDeviceBytes + 4) }
        let id = try manager.enqueue(profile: profile, entry: entry())
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertEqual(manager.items.first?.message, DownloadManagerError.deviceStorageFull.localizedDescription)
        let limits = await service.requests.map(\.limit)
        XCTAssertEqual(limits, [4])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).path))
    }
    func testKeptBytesNeedNoNewDeviceStorageWhenRetried() async throws {
        let directory = temporaryURL()
        let service = ResumableDownloadFixture(content: Data(repeating: 4, count: 10))
        await service.failNext(after: 6)
        let manager = try DownloadManager(service: service, directory: directory)
        var free = Int64(DownloadManager.reservedDeviceBytes + 10)
        manager.availableDeviceBytes = { _ in free }
        let id = try manager.enqueue(profile: profile, entry: entry("partial.bin", size: 10))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.receivedBytes, 6)
        free = Int64(DownloadManager.reservedDeviceBytes + 4)
        try manager.retry(id, profile: profile)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .completed, "Six kept bytes plus four free bytes hold the whole file")
        let starts = await service.starts
        XCTAssertEqual(starts, [0, 6])
    }

    func testPausingJustAsDownloadFinishesRecordsCompletionInsteadOfLeavingStalePause() async throws {
        let directory = temporaryURL()
        let service = FinishRaceDownloadFixture(content: Data("completed".utf8))
        let manager = try DownloadManager(service: service, directory: directory)
        let id = try manager.enqueue(profile: profile, entry: entry("race.bin", size: 9))
        try await waitUntil { await service.atReturn }
        manager.pause(id)
        await service.finishReturn()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertNil(manager.items.first?.partialVersion)
        XCTAssertEqual(try Data(contentsOf: try manager.completedURL(id)), Data("completed".utf8))
    }
}

private actor FinishRaceDownloadFixture: FakeFileService, ManagedRemoteFileDownloading {
    let content: Data
    private(set) var atReturn = false
    private var release: CheckedContinuation<Void, Never>?
    init(content: Data) { self.content = content }
    func finishReturn() { release?.resume(); release = nil }
    func downloadManagedFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                             batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let version = RemoteFileVersion(size: UInt64(content.count), modifiedAt: Date(timeIntervalSince1970: 1_700_000_000))
        await started(version, 0)
        try content.write(to: destination)
        atReturn = true
        await withCheckedContinuation { release = $0 }
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: UInt64(content.count))
    }
    func downloadManagedSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                                     batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                                     progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await downloadManagedFile(profile: profile, path: path, allowedRoot: canonicalRoot, destination: destination,
                                      limit: limit, batch: batch, resumeVersion: resumeVersion, started: started, progress: progress)
    }
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) {}
}

/// Downloads named in `held` wait until their task is cancelled, as a transfer drains when its worker is.
private actor HeldDownloadFixture: FakeFileService, RemoteFileSessionClosing {
    let held: Set<String>
    private(set) var waiting: [String] = []
    private(set) var cancellations = 0
    private(set) var disconnects = 0
    private(set) var sessionCloses = 0
    init(held: Set<String>) { self.held = held }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        if held.contains(path) {
            waiting.append(path)
            defer { waiting.removeAll { $0 == path } }
            do { while true { try await Task.sleep(for: .seconds(60)) } }
            catch { cancellations += 1; throw CancellationError() }
        }
        try Data("bytes".utf8).write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file)
    }
    func disconnect() { disconnects += 1 }
    func closeSessionPreservingUnlockedIdentities() { sessionCloses += 1 }
}

private actor DownloadFixture: FakeFileService, RemoteFileSessionClosing {
    struct Request { let root: String; let limit: Int }
    let bytes: Data
    let holdFirst: Bool
    let ignoreLimit: Bool
    let fails: Bool
    var continuation: CheckedContinuation<Void, Never>?
    private(set) var requests: [Request] = []
    private(set) var disconnects = 0
    private(set) var sessionCloses = 0
    private(set) var maximumConcurrent = 0
    private var concurrent = 0
    init(bytes: Data, holdFirst: Bool = false, ignoreLimit: Bool = false, fails: Bool = false) {
        self.bytes = bytes; self.holdFirst = holdFirst; self.ignoreLimit = ignoreLimit; self.fails = fails
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        requests.append(.init(root: allowedRoot, limit: limit)); concurrent += 1
        maximumConcurrent = max(maximumConcurrent, concurrent)
        defer { concurrent -= 1 }
        if holdFirst, requests.count == 1 { await withCheckedContinuation { continuation = $0 } }
        if fails { throw IdentityError.missingPassphrase }
        if !ignoreLimit, bytes.count > limit { throw RemoteFileError.tooLarge(limit) }
        try bytes.write(to: destination)
        return .init(name: "original.bin", path: path, kind: .file)
    }
    func resume() { continuation?.resume(); continuation = nil }
    func disconnect() { disconnects += 1 }
    func closeSessionPreservingUnlockedIdentities() { sessionCloses += 1 }
}

private actor IndexedDownloadFixture: FakeFileService {
    let supportsSnapshots: Bool
    private(set) var ordinaryRequests = 0
    private(set) var snapshotRoots: [String] = []
    init(supportsSnapshots: Bool = true) { self.supportsSnapshots = supportsSnapshots }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        ordinaryRequests += 1
        try Data("ordinary".utf8).write(to: destination)
        return .init(name: "report.bin", path: path, kind: .file)
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        snapshotRoots.append(canonicalRoot)
        guard supportsSnapshots else { throw RemoteFileError.unsupportedFile }
        try Data("snapshot".utf8).write(to: destination)
        return .init(name: "report.bin", path: path, kind: .file)
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        .init(name: "safe", path: "/safe", kind: .directory)
    }
    func disconnect() {}
}

/// Continues a destination only when it holds a prefix of the same version, as the SFTP transport does.
private actor ResumableDownloadFixture: FakeFileService, ManagedRemoteFileDownloading, RemoteFileSessionClosing, HostSessionClosing {
    private(set) var batches: [SnapshotTransferBatch] = []
    private(set) var events: [String] = []
    private var hold: Int?
    func holdNext(after bytes: Int) { hold = bytes }
    private var listToRead: URL?
    private(set) var listAtEnd: Data?
    func readOnEnd(_ list: URL) { listToRead = list }
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) {
        if let listToRead { listAtEnd = try? Data(contentsOf: listToRead) }
        events.append("end")
    }
    func closeSession(of connectionID: UUID) { events.append(connectionID.uuidString) }
    private var content: Data
    private var modifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
    private var failure: (bytes: Int, error: Error)?
    private(set) var starts: [UInt64] = []
    private(set) var resumeVersions: [RemoteFileVersion?] = []
    var version: RemoteFileVersion { RemoteFileVersion(size: UInt64(content.count), modifiedAt: modifiedAt)! }
    init(content: Data) { self.content = content }
    func failNext(after bytes: Int, with error: Error = RemoteFileError.timedOut) { failure = (bytes, error) }
    func replace(content: Data, modifiedAt: Date) { self.content = content; self.modifiedAt = modifiedAt }
    func downloadManagedFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                             batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        if let batch { batches.append(batch) }
        events.append("file")
        return try await download(path: path, destination: destination, limit: limit, resumeVersion: resumeVersion, started: started, progress: progress)
    }
    func downloadManagedSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                                     batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                                     progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        if let batch { batches.append(batch) }
        events.append("snapshot")
        return try await download(path: path, destination: destination, limit: limit, resumeVersion: resumeVersion, started: started, progress: progress)
    }
    private func download(path: String, destination: URL, limit: Int, resumeVersion: RemoteFileVersion?,
                          started: ManagedDownloadStartHandler, progress: DownloadProgressHandler) async throws -> RemoteEntry {
        resumeVersions.append(resumeVersion)
        guard content.count <= limit else { throw RemoteFileError.tooLarge(limit) }
        var start = 0
        if resumeVersion == version, let local = try? Data(contentsOf: destination),
           local.count <= content.count, content.prefix(local.count) == local { start = local.count }
        if start == 0 { try Data().write(to: destination) }
        starts.append(UInt64(start))
        await started(version, UInt64(start))
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.seekToEnd()
        if let hold {
            self.hold = nil
            try handle.write(contentsOf: content.prefix(hold))
            await progress(.init(receivedBytes: UInt64(hold), totalBytes: UInt64(content.count)))
            try await Task.sleep(for: .seconds(30))
        }
        let end = failure.map { min(content.count, start + $0.bytes) } ?? content.count
        try handle.write(contentsOf: content.subdata(in: start..<end))
        if let failure { self.failure = nil; throw failure.error }
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: UInt64(content.count))
    }
    func closeSessionPreservingUnlockedIdentities() {}
    func disconnect() {}
}

/// Small files downloaded side by side. The tests above run on transports that take one file at a time, and so pin
/// the queue as it is for those, and for large, unknown-size and resumed files.
@MainActor
final class OverlappedDownloadTests: XCTestCase {
    private let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/safe")
    private func name(_ index: Int) -> String { "file-\(index).bin" }
    private func path(_ index: Int) -> String { "/safe/" + name(index) }
    private func queue(_ count: Int, bytes: Int = 1_000, limit: Int = DownloadManager.maximumStoredBytes)
        async throws -> (SharedChannelFixture, DownloadManager, URL) {
        let service = SharedChannelFixture(), directory = temporaryURL()
        for index in 0..<count { await service.put(path(index), Data(repeating: UInt8(truncatingIfNeeded: index + 1), count: bytes)) }
        let manager = try DownloadManager(service: service, directory: directory, totalLimit: limit)
        manager.availableDeviceBytes = { _ in Int64(64) << 30 }
        return (service, manager, directory)
    }
    @discardableResult private func add(_ index: Int, size: UInt64? = 1_000, to manager: DownloadManager, profile other: ConnectionProfile? = nil,
                                        onFailure: ((Error, ConnectionProfile) -> Void)? = nil) throws -> UUID {
        try manager.enqueue(profile: other ?? profile, entry: .init(name: name(index), path: path(index), kind: .file, size: size), onFailure: onFailure)
    }
    private func state(_ id: UUID, _ manager: DownloadManager) -> ManagedDownloadState? { manager.items.first { $0.id == id }?.state }
    private func checkBytes(_ ids: [UUID], _ manager: DownloadManager, bytes: Int = 1_000) throws {
        for (index, id) in ids.enumerated() {
            XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), Data(repeating: UInt8(truncatingIfNeeded: index + 1), count: bytes), name(index))
        }
    }
    private func idle(_ manager: DownloadManager) async throws {
        try await waitUntil { manager.activeID == nil }
        XCTAssertTrue(manager.activeIDs.isEmpty)
    }

    func testSmallFilesShareOneChannelSixteenAtATimeAndKeepTheirOrder() async throws {
        let (service, manager, directory) = try await queue(40)
        await service.holdAll()
        let ids = try (0..<40).map { try add($0, to: manager) }
        try await waitUntil { await service.active.count == 16 }
        XCTAssertEqual(manager.activeIDs, Set(ids.prefix(16)), "The first sixteen in the list")
        XCTAssertEqual(manager.activeID, ids[0])
        XCTAssertEqual(manager.items.map(\.state), Array(repeating: .downloading, count: 16) + Array(repeating: .queued, count: 24))
        // One finishing makes room for the next in the list, and the lane is still the one the first file began.
        await service.release(path(0))
        try await waitUntil { await service.active.contains(self.path(16)) }
        XCTAssertEqual(manager.activeID, ids[0]); XCTAssertFalse(manager.isActive(ids[0])); XCTAssertTrue(manager.isActive(ids[16]))
        await service.releaseAll()
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.id), ids); XCTAssertTrue(manager.items.allSatisfy { $0.state == .completed })
        try checkBytes(ids, manager)
        let most = await service.mostActive, batches = await service.batches, closes = await service.closes, order = await service.starts.map(\.path)
        XCTAssertEqual(most, 16); XCTAssertEqual(batches, 1); XCTAssertEqual(closes, 1)
        XCTAssertEqual(order.prefix(16).sorted(), (0..<16).map(path).sorted())
        XCTAssertEqual(try DownloadManager(directory: directory).items.map(\.state), manager.items.map(\.state))
    }

    /// Large files, files of unknown size and files continuing from kept bytes run alone, and nothing overtakes them.
    func testLargeUnknownAndResumedFilesRunAloneInTheirPlace() async throws {
        let (service, manager, _) = try await queue(8)
        let large = DownloadManager.bytesAtOnce + 1
        await service.put(path(2), Data(repeating: 3, count: large))
        await service.fail(path(5), after: 400, with: RemoteFileError.connectionEnded)
        let partial = try add(5, to: manager)
        try await idle(manager)
        XCTAssertEqual(manager.items.first?.receivedBytes, 400)
        manager.setForeground(false)
        try manager.retry(partial, profile: profile)
        for index in [0, 1] { try add(index, to: manager) }
        try add(2, size: UInt64(large), to: manager)
        for index in [3, 4] { try add(index, to: manager) }
        try add(6, size: nil, to: manager); try add(7, to: manager)
        await service.forgetStarts()
        manager.setForeground(true)
        try await idle(manager)
        XCTAssertTrue(manager.items.allSatisfy { $0.state == .completed }, "\(manager.items.map(\.state))")
        let starts = await service.starts
        XCTAssertEqual(starts.first?.path, path(5)); XCTAssertEqual(starts.first?.offset, 400, "Continued from its kept bytes")
        for start in starts where [path(5), path(2), path(6)].contains(start.path) {
            XCTAssertFalse(start.overlapped, start.path); XCTAssertEqual(start.alongside, 0, start.path)
            XCTAssertEqual(start.limit, DownloadManager.maximumFileBytes, "Alone, a file has the whole per-file limit")
        }
        let after = Dictionary(uniqueKeysWithValues: starts.enumerated().map { ($1.path, $0) })
        XCTAssertTrue(after[path(1)]! < after[path(2)]! && after[path(2)]! < after[path(3)]! && after[path(4)]! < after[path(6)]! && after[path(6)]! < after[path(7)]!)
        XCTAssertEqual(starts.filter(\.overlapped).count, 5)
        let batches = await service.batches
        XCTAssertEqual(batches, 2, "The queue after the failed one ran on a single channel")
    }

    /// Pause, resume, cancel, retry and remove each act on the file they name.
    func testStoppingOneFileLeavesTheOthersRunning() async throws {
        let (service, manager, directory) = try await queue(6)
        await service.holdAll(after: 300)
        let ids = try (0..<5).map { try add($0, to: manager) }
        try await waitUntil { ids.allSatisfy { id in manager.items.first { $0.id == id }?.receivedBytes == 300 } }
        manager.pause(ids[1]); manager.cancel(ids[2]); try manager.remove(ids[3])
        XCTAssertEqual(ids.map { state($0, manager) }, [.downloading, .paused, .cancelled, .cancelled, .downloading])
        try await waitUntil { manager.activeIDs == [ids[0], ids[4]] }
        let cancelled = await service.cancelled
        XCTAssertEqual(Set(cancelled), [path(1), path(2), path(3)])
        XCTAssertTrue(manager.items[1].keepsPartialBytes); XCTAssertEqual(manager.items[1].receivedBytes, 300)
        for id in ids[2...3] { XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).path)) }
        XCTAssertEqual(manager.items[0].receivedBytes, 300); XCTAssertEqual(manager.items[4].receivedBytes, 300)
        // Drained, they can be resumed, retried and removed while the others are still under way.
        try manager.remove(ids[3])
        XCTAssertEqual(manager.items.map(\.id), [ids[0], ids[1], ids[2], ids[4]])
        try manager.retry(ids[1], profile: profile); try manager.retry(ids[2], profile: profile)
        XCTAssertEqual(state(ids[1], manager), .queued); XCTAssertEqual(state(ids[2], manager), .queued)
        XCTAssertEqual(manager.activeIDs, [ids[0], ids[4]], "They wait for the connection the others are on to be released")
        await service.releaseAll()
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.state), Array(repeating: .completed, count: 4))
        for (id, index) in [(ids[0], 0), (ids[1], 1), (ids[2], 2), (ids[4], 4)] {
            XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), Data(repeating: UInt8(index + 1), count: 1_000))
        }
        let resumed = await service.starts.last { $0.path == self.path(1) }
        XCTAssertEqual(resumed?.offset, 300, "Resume continued the kept bytes")
    }

    /// Once one is stopped the others only finish: nothing joins them while it is still letting go.
    func testNothingJoinsWhileAStoppedFileIsLettingGo() async throws {
        let (service, manager, _) = try await queue(18)
        await service.holdAll(); await service.holdCancelled(true)
        let ids = try (0..<18).map { try add($0, to: manager) }
        try await waitUntil { await service.active.count == 16 }
        manager.cancel(ids[0])
        await service.release(path(1))
        try await waitUntil { !manager.isActive(ids[1]) }
        XCTAssertEqual(state(ids[1], manager), .completed); XCTAssertTrue(manager.isActive(ids[0]))
        XCTAssertEqual(ids[16...].map { state($0, manager) }, [.queued, .queued])
        await service.holdCancelled(false); await service.releaseAll()
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.state), [.cancelled] + Array(repeating: .completed, count: 17))
        let batches = await service.batches
        XCTAssertEqual(batches, 2)
    }

    func testDeletingEverythingStopsEveryActiveFile() async throws {
        let (service, manager, directory) = try await queue(20)
        await service.holdAll()
        for index in 0..<20 { try add(index, to: manager) }
        try await waitUntil { await service.active.count == 16 }
        try manager.removeAll()
        try await idle(manager)
        XCTAssertTrue(manager.items.isEmpty)
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(left, [DownloadManager.listName])
        let started = await service.starts.count
        XCTAssertEqual(started, 16, "Removing the active ones started none of the queued ones")
    }

    /// Files side by side ask the link for no more than one of 1 MiB does alone, whatever their number.
    func testFilesSideBySideAskForNoMoreThanOneLargerFileWould() async throws {
        let most = DownloadManager.bytesAtOnce, sizes = [most / 2, most / 2, 1, most, most / 4, most / 4, most / 4, most / 4 + 1, 10]
        let (service, manager, _) = try await queue(sizes.count)
        for (index, size) in sizes.enumerated() { await service.put(path(index), Data(repeating: 9, count: size)) }
        await service.holdAll()
        let ids = try sizes.enumerated().map { try add($0, size: UInt64($1), to: manager) }
        // Which are active at first, then after the oldest of them finishes, and so on. They start in the list's order:
        // the last, though tiny, never overtakes the one before it that waits for room.
        for active in [[0, 1], [1, 2], [2], [3], [4, 5, 6], [5, 6, 7, 8]] {
            try await waitUntil { await service.active == Set(active.map(self.path)) }
            XCTAssertEqual(manager.activeIDs, Set(active.map { ids[$0] }))
            await service.release(path(active[0]))
        }
        await service.releaseAll()
        try await idle(manager)
        XCTAssertTrue(manager.items.allSatisfy { $0.state == .completed })
        let starts = await service.starts, batches = await service.batches
        XCTAssertTrue(starts.allSatisfy(\.overlapped)); XCTAssertEqual(batches, 1)
    }

    /// Every active file's worst case counts, against the budget and against the device's free space.
    func testStorageLimitsCountEveryActiveFile() async throws {
        let share = OfflineFolderDownload.overlapLimit(size: 1_000, fileLimit: .max)
        for device in [false, true] {
            let (service, manager, _) = try await queue(5, limit: device ? DownloadManager.maximumStoredBytes : 2 * share + share / 2)
            if device { manager.availableDeviceBytes = { _ in Int64(DownloadManager.reservedDeviceBytes + 2 * share + share / 2) } }
            await service.holdAll()
            let ids = try (0..<5).map { try add($0, to: manager) }
            try await waitUntil { await service.active.count == 2 }
            XCTAssertEqual(manager.activeIDs, Set(ids.prefix(2)), "A third could take the files past the limit")
            XCTAssertEqual(state(ids[2], manager), .queued, "It waits; it isn't refused")
            await service.releaseAll()
            try await idle(manager)
            XCTAssertTrue(manager.items.allSatisfy { $0.state == .completed }, "\(manager.items.map(\.message))")
            let most = await service.mostActive
            XCTAssertEqual(most, 2)
            try checkBytes(ids, manager)
        }
        // What doesn't fit even alone is refused as before, once those before it are stored.
        let (_, manager, _) = try await queue(3, limit: 2_500)
        for index in 0..<3 { try add(index, to: manager) }
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.state), [.completed, .completed, .failed])
        XCTAssertEqual(manager.items[2].message, DownloadManagerError.storageFull.localizedDescription)
    }

    /// A file that grew since it was listed can't take more than its share beside others. It runs again, alone.
    func testAFileThatOutgrewItsShareRunsAloneAndIsWhole() async throws {
        let (service, manager, _) = try await queue(4)
        let grown = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        await service.put(path(1), grown)
        var failures = 0
        let ids = try (0..<4).map { try add($0, to: manager, onFailure: { _, _ in failures += 1 }) }
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.state), Array(repeating: .completed, count: 4)); XCTAssertEqual(failures, 0)
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(ids[1])), grown)
        let tries = await service.starts.filter { $0.path == self.path(1) }
        XCTAssertEqual(tries.map(\.overlapped), [true, false]); XCTAssertEqual(tries.last?.alongside, 0)
    }

    /// One file at a time, a dropped connection failed the file under way and the next connected again. Side by side,
    /// the first unfinished one in the list fails; the others go back to the queue and finish on the new connection.
    func testADroppedConnectionFailsOneFileAndTheOthersFinishOnTheNext() async throws {
        for error in [RemoteFileError.connectionEnded, .timedOut] {
            let (service, manager, _) = try await queue(8)
            await service.holdAll(after: 0)
            var failures: [String] = []
            let ids = try (0..<8).map { try add($0, to: manager, onFailure: { failure, _ in failures.append("\(failure)") }) }
            try await waitUntil { await service.active.count == 8 }
            await service.release(path(0)); await service.release(path(1))
            try await waitUntil { self.state(ids[0], manager) == .completed && self.state(ids[1], manager) == .completed }
            await service.drop(with: error); await service.stopHolding()
            try await idle(manager)
            XCTAssertEqual(manager.items.map(\.id), ids)
            let failed = manager.items.filter { $0.state == .failed }
            XCTAssertEqual(failed.map(\.id), [ids[2]], "Always the first unfinished, whichever noticed first"); XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(failed.first?.message, error.localizedDescription)
            XCTAssertEqual(manager.items.filter { $0.state == .completed }.count, 7)
            let batches = await service.batches, again = await service.starts.filter { $0.path == self.path(0) }.count
            XCTAssertEqual(batches, 2); XCTAssertEqual(again, 1, "A finished file stays finished")
            try manager.retry(try XCTUnwrap(failed.first?.id), profile: profile)
            try await idle(manager)
            try checkBytes(ids, manager)
        }
    }

    /// A file someone paused already stands for that connection, so a drop after it fails no other.
    func testADropAfterOneWasStoppedFailsNoOther() async throws {
        let (service, manager, _) = try await queue(5)
        await service.holdAll(after: 200)
        let ids = try (0..<5).map { try add($0, to: manager) }
        try await waitUntil { ids.allSatisfy { id in manager.items.first { $0.id == id }?.receivedBytes == 200 } }
        manager.pause(ids[0])
        try await waitUntil { !manager.isActive(ids[0]) }
        await service.drop(); await service.stopHolding()
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.state), [.paused] + Array(repeating: .completed, count: 4))
        XCTAssertTrue(manager.items[0].keepsPartialBytes)
        let resumed = await service.starts.suffix(4)
        XCTAssertEqual(resumed.map(\.offset), [200, 200, 200, 200], "Their kept bytes were continued")
    }

    /// A file can be stopped and retried while its neighbours are still letting go of the connection they lost. The
    /// retry is a new attempt: the old loss neither fails it nor costs it its kept bytes.
    func testARetryWhileADroppedConnectionDrainsIsNotTheOneThatFails() async throws {
        for error in [RemoteFileError.connectionEnded as Error, CancellationError()] {
            let (service, manager, _) = try await queue(3)
            await service.holdAll(after: 200)
            let ids = try (0..<3).map { try add($0, to: manager) }
            try await waitUntil { ids.allSatisfy { id in manager.items.first { $0.id == id }?.receivedBytes == 200 } }
            await service.drop(path(0), with: error)
            try await waitUntil { self.state(ids[0], manager) == .queued && !manager.isActive(ids[0]) }
            XCTAssertEqual(manager.activeIDs, [ids[1], ids[2]])
            var failures = 0
            manager.pause(ids[0])
            try manager.retry(ids[0], profile: profile, onFailure: { _, _ in failures += 1 })
            await service.drop(with: error); await service.stopHolding()
            try await idle(manager)
            XCTAssertEqual(ids.map { state($0, manager) }, [.completed, error is CancellationError ? .cancelled : .failed, .completed])
            XCTAssertEqual(failures, 0)
            let again = await service.starts.last { $0.path == self.path(0) }
            XCTAssertEqual(again?.offset, 200, "Its kept bytes were continued")
        }
    }

    /// The same moment, for a file paused, cancelled, removed or interrupted and left so: it stays as it was put.
    func testAFileStoppedWhileADroppedConnectionDrainsStaysAsItWasPut() async throws {
        for action in ["pause", "cancel", "remove", "interrupt"] {
            let (service, manager, _) = try await queue(3)
            await service.holdAll(after: 200)
            let ids = try (0..<3).map { try add($0, to: manager) }
            try await waitUntil { ids.allSatisfy { id in manager.items.first { $0.id == id }?.receivedBytes == 200 } }
            await service.drop(path(0))
            try await waitUntil { self.state(ids[0], manager) == .queued && !manager.isActive(ids[0]) }
            var expected: [ManagedDownloadState?] = [.paused, .failed, .completed]
            switch action {
            case "pause": manager.pause(ids[0])
            case "cancel": manager.cancel(ids[0]); expected[0] = .cancelled
            case "remove": try manager.remove(ids[0]); expected[0] = nil
            default:
                let draining = manager.interruptNow(reason: "Stopped"); expected = [.completed, .interrupted, .interrupted]
                try manager.retry(ids[0], profile: profile)
                await service.stopHolding(); await draining.value
            }
            if action != "interrupt" { await service.drop(); await service.stopHolding() }
            try await idle(manager)
            XCTAssertEqual(ids.map { state($0, manager) }, expected, action)
        }
    }

    /// A server that keeps dropping ends one file for good each time, so the queue comes to an end.
    func testAConnectionThatKeepsDroppingEndsTheQueue() async throws {
        let (service, manager, _) = try await queue(6)
        await service.dropEveryConnection()
        for index in 0..<6 { try add(index, to: manager) }
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.state), Array(repeating: .failed, count: 6))
    }

    /// Host key, sign-in and unlock errors come before any file opens. Each file reports its own, as before, and none
    /// is tried again behind the person's back.
    func testSecurityErrorsFailEveryFileOnceAndReachTheWindow() async throws {
        for error in [IdentityError.missingPassphrase as Error, RemoteFileError.authenticationFailed, RemoteFileError.securityFailure("changed")] {
            let (service, manager, _) = try await queue(5)
            await service.refuseConnections(error)
            var failures = 0
            for index in 0..<5 { try add(index, to: manager, onFailure: { _, _ in failures += 1 }) }
            try await idle(manager)
            XCTAssertEqual(manager.items.map(\.state), Array(repeating: .failed, count: 5)); XCTAssertEqual(failures, 5)
            XCTAssertEqual(Set(manager.items.map(\.message)), [error.localizedDescription])
            let tries = await service.starts.count
            XCTAssertEqual(tries, 5)
        }
    }

    func testOneFilesFailureLeavesItsNeighboursAndReleasesTheSessionBehindThem() async throws {
        let (service, manager, _) = try await queue(20)
        await service.fail(path(3), after: 0, with: RemoteFileError.permissionDenied)
        let ids = try (0..<20).map { try add($0, to: manager) }
        try await idle(manager)
        XCTAssertEqual(manager.items.enumerated().filter { $1.state != .completed }.map(\.offset), [3])
        XCTAssertEqual(manager.items[3].message, RemoteFileError.permissionDenied.localizedDescription)
        XCTAssertNil(manager.items[3].partialVersion)
        XCTAssertEqual(manager.items.map(\.id), ids)
        let batches = await service.batches, closes = await service.closes
        XCTAssertEqual(batches, 2, "As with one file at a time, a failure ends the connection's reuse"); XCTAssertEqual(closes, 2)
    }

    /// Files under way finish in the background; nothing new starts until the app is back.
    func testBackgroundFinishesEveryActiveFileAndStartsNone() async throws {
        let (service, manager, _) = try await queue(20)
        await service.holdAll()
        let ids = try (0..<20).map { try add($0, to: manager) }
        try await waitUntil { await service.active.count == 16 }
        manager.setForeground(false)
        await service.release(path(0))
        try await waitUntil { self.state(ids[0], manager) == .completed }
        XCTAssertEqual(manager.activeID, ids[0], "Background time is kept for those still running")
        XCTAssertEqual(manager.group(startedBy: ids[0]).map(\.id), Array(ids.prefix(16)))
        await service.stopHolding(); await service.releaseAll()
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.state), Array(repeating: .completed, count: 16) + Array(repeating: .queued, count: 4))
        XCTAssertEqual(manager.group(startedBy: ids[0]).count, 16, "Known once it has ended, to say how it went")
        manager.setForeground(true)
        try await idle(manager)
        try checkBytes(ids, manager)
    }

    /// When background time runs out, or the app is quit, the saved list already says what happened to every file.
    func testAnInterruptionOrQuitPartwayReopensWithEveryFileInItsPlace() async throws {
        let (service, manager, directory) = try await queue(20)
        await service.holdAll(after: 250)
        let ids = try (0..<20).map { try add($0, to: manager) }
        try await waitUntil { await service.active.count == 16 }
        await service.release(path(0))
        try await waitUntil { ids[1...16].allSatisfy { id in manager.items.first { $0.id == id }?.receivedBytes == 250 } }
        // Quit here: what the next launch has is the folder as it stands.
        let quit = temporaryURL()
        try FileManager.default.copyItem(at: directory, to: quit)
        let relaunched = try DownloadManager(service: service, directory: quit)
        XCTAssertEqual(relaunched.items.map(\.id), ids)
        XCTAssertEqual(relaunched.items.map(\.state), [.completed] + Array(repeating: .interrupted, count: 19))
        XCTAssertEqual(relaunched.items.map(\.receivedBytes), [1_000] + Array(repeating: 250, count: 16) + [0, 0, 0])
        XCTAssertTrue(relaunched.items[1...16].allSatisfy(\.keepsPartialBytes))

        let draining = manager.interruptNow(reason: "Stopped by the test")
        // Nothing has been awaited since the call.
        let saved = try DownloadManager(directory: try { let copy = temporaryURL(); try FileManager.default.copyItem(at: directory, to: copy); return copy }())
        XCTAssertEqual(saved.items.map(\.state), [.completed] + Array(repeating: .interrupted, count: 19))
        XCTAssertEqual(saved.items.filter { $0.message == "Stopped by the test" }.count, 19)
        await draining.value
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.state), [.completed] + Array(repeating: .interrupted, count: 19))
        await service.stopHolding()
        for queue in [manager, relaunched] {
            for id in ids.dropFirst() { try queue.retry(id, profile: profile) }
            try await idle(queue)
            try checkBytes(ids, queue)
        }
    }

    func testFilesReceivedWhileLockedAllWaitForTheUnlock() async throws {
        let (_, manager, directory) = try await queue(6)
        var unlocked = false
        manager.protectedDataAvailable = { unlocked }
        let write = manager.writeList
        let ids = try (0..<6).map { try add($0, to: manager) }
        manager.writeList = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.state), Array(repeating: .pendingFinalization, count: 6))
        let copy = temporaryURL()
        try FileManager.default.copyItem(at: directory, to: copy)
        let relaunched = try DownloadManager(directory: copy)
        XCTAssertEqual(relaunched.items.map(\.state), Array(repeating: .pendingFinalization, count: 6), "The second list has all of them")
        unlocked = true; manager.writeList = write
        manager.setForeground(true)
        XCTAssertNil(manager.persistenceError)
        try checkBytes(ids, manager)
        XCTAssertEqual(try DownloadManager(directory: directory).items.map(\.state), Array(repeating: .completed, count: 6))
    }

    /// Removing a connection stops its files, all of them, and the next connection's then run.
    func testRemovingAConnectionStopsItsFilesAndLeavesAnothers() async throws {
        let (service, manager, _) = try await queue(8)
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: UUID(), startingDirectory: "/safe")
        await service.holdAll(after: 100)
        let mine = try (0..<4).map { try add($0, to: manager) }
        let others = try (4..<8).map { try add($0, to: manager, profile: other) }
        try await waitUntil { await service.active.count == 4 }
        XCTAssertEqual(manager.activeIDs, Set(mine), "Another connection's files never share the channel")
        await service.stopHolding()
        await manager.interrupt(reason: "Removed", where: { $0.profile.id == self.profile.id })
        XCTAssertEqual(mine.map { state($0, manager) }, Array(repeating: .interrupted, count: 4))
        try await idle(manager)
        XCTAssertEqual(others.map { state($0, manager) }, Array(repeating: .completed, count: 4))
        let disconnects = await service.disconnects
        XCTAssertEqual(disconnects, 0)
    }

    /// Files that arrive together are each protected and saved on the main actor. What else waits for it goes between them.
    func testFilesArrivingTogetherLeaveTheMainActorFreeBetweenThem() async throws {
        let (service, manager, _) = try await queue(32)
        await service.holdAll()
        let ids = try (0..<32).map { try add($0, to: manager) }
        try await waitUntil { await service.active.count == 16 }
        let protect = manager.protectCompletedFile
        var finished = 0, others: [Int] = [], queued: [Int] = []
        manager.protectCompletedFile = { url in
            try protect(url)
            finished += 1
            queued.append(manager.items.filter { $0.state == .queued }.count)
            if finished == 1 { Thread.sleep(forTimeInterval: 0.2) } // The others all arrive meanwhile.
            let count = finished
            Task { @MainActor in others.append(count); XCTAssertEqual(finished, count, "Before the next file") }
        }
        await service.releaseAll()
        try await idle(manager)
        XCTAssertEqual(others.prefix(16), Array(1...16)[...], "Something else had its turn after each file")
        // The first found nobody waiting. After it, only the last of those waiting starts more, all at once.
        XCTAssertEqual(queued.prefix(16), ([16] + Array(repeating: 15, count: 15))[...])
        try checkBytes(ids, manager)
    }

    /// A file refused while others finish never had a turn, so it must not end the turn of the one finishing.
    func testARefusedFileTakesNoTurnFromThoseFinishing() async throws {
        for count in [1, 4, 8] {
            let arrivals = 16 - count
            // The refusals arrive with the first file to finish, the middle one, or the last that leaves two waiting.
            for (turn, refused) in [(1, 0..<count), (arrivals / 2, arrivals / 2..<arrivals / 2 + count), (arrivals - 2, arrivals..<16)] {
                let label = "\(count) refused at turn \(turn)"
                let (service, manager, directory) = try await queue(16)
                await service.holdAll()
                let ids = try (0..<16).map { try add($0, to: manager) }
                try await waitUntil { await service.writing == 16 }
                let protect = manager.protectCompletedFile, paths = Set(refused.map(path))
                var finished = 0, others: [Int] = []
                manager.protectCompletedFile = { url in
                    try protect(url)
                    finished += 1
                    if finished == turn {
                        let gone = DispatchSemaphore(value: 0)
                        Task.detached {
                            for path in paths { await service.drop(path, with: RemoteFileError.permissionDenied) }
                            while await !service.active.isDisjoint(with: paths) { try? await Task.sleep(for: .milliseconds(1)) }
                            gone.signal()
                        }
                        XCTAssertEqual(gone.wait(timeout: .now() + 10), .success, label)
                    }
                    if finished == 1 || finished == turn { Thread.sleep(forTimeInterval: 0.1) } // The others all arrive meanwhile.
                    let count = finished
                    Task { @MainActor in others.append(finished - count) }
                }
                for index in ids.indices where !refused.contains(index) { await service.release(path(index)) }
                try await idle(manager)
                try await waitUntil { others.count == arrivals }
                XCTAssertEqual(others, Array(repeating: 0, count: arrivals), "Files finished before something else had its turn: \(label)")
                XCTAssertNil(manager.persistenceError, label)
                for queue in [manager, try DownloadManager(directory: directory)] {
                    XCTAssertEqual(queue.items.map(\.id), ids, label)
                    XCTAssertEqual(queue.items.map(\.state), ids.indices.map { refused.contains($0) ? .failed : .completed }, label)
                    for (index, id) in ids.enumerated() {
                        if refused.contains(index) { XCTAssertThrowsError(try queue.completedURL(id), label) }
                        else { XCTAssertEqual(try Data(contentsOf: queue.completedURL(id)), Data(repeating: UInt8(index + 1), count: 1_000), label) }
                    }
                }
            }
        }
    }

    /// A file that has arrived and waits its turn is not lost to an interruption, a removed connection or a quit.
    func testAnInterruptionKeepsFilesThatHaveArrivedAndWaitTheirTurn() async throws {
        for removed in [false, true] {
            let (service, manager, directory) = try await queue(16)
            await service.holdAll()
            let ids = try (0..<16).map { try add($0, to: manager) }
            try await waitUntil { await service.active.count == 16 }
            let protect = manager.protectCompletedFile, write = manager.writeList
            var finished = 0, stopping = false, quit: URL?
            manager.writeList = { bytes, url in
                try write(bytes, url)
                // The folder as it stands after the interruption's own save, the first since it began.
                guard stopping, quit == nil else { return }
                let copy = self.temporaryURL(); quit = copy
                try FileManager.default.copyItem(at: directory, to: copy)
            }
            manager.protectCompletedFile = { [profile] url in
                try protect(url)
                finished += 1
                if finished == 1 { Thread.sleep(forTimeInterval: 0.2) } // The others all arrive meanwhile.
                guard finished == 3 else { return }
                // Runs after the third file, before it gives up its turn. `FinishingTurns` keeps the next one received
                // from then until its turn begins, as the test below checks.
                Task { @MainActor in
                    stopping = true
                    if removed { await manager.interrupt(reason: "Stopped", where: { $0.profile == profile }) }
                    else { await manager.interruptNow(reason: "Stopped").value }
                }
            }
            await service.releaseAll()
            try await waitUntil { quit != nil }
            try await idle(manager)
            let relaunched = try DownloadManager(directory: XCTUnwrap(quit)), states = relaunched.items.map(\.state)
            XCTAssertEqual(states.filter { $0 == .completed }.count, 3, "\(states)")
            XCTAssertEqual(states.filter { $0 == .pendingFinalization }.count, 13, "Saved as received before the call returned: \(states)")
            relaunched.setForeground(true)
            for queue in [manager, relaunched] {
                XCTAssertEqual(queue.items.map(\.state), Array(repeating: .completed, count: 16))
                try checkBytes(ids, queue)
            }
        }
    }

    /// An interruption keeps the files counted as received. One in line counts until its turn begins, not only until it is given.
    func testAFileInLineCountsAsReceivedUntilItsTurnBegins() async throws {
        let line = FinishingTurns(), files = (0..<5).map { _ in UUID() }
        var began: [UUID] = []
        func ask(_ id: UUID) -> Task<Void, Never> { Task { await line.turnToFinish(id); began.append(id) } }
        await line.turnToFinish(files[0])
        XCTAssertEqual(line.received, [], "Nobody is ahead of the first")
        let second = ask(files[1])
        try await waitUntil { line.received == [files[1]] }
        let third = ask(files[2])
        try await waitUntil { line.received == [files[1], files[2]] }
        // One still in line and one that never joined it have no turn to give away.
        line.nextTurn(after: files[2]); line.nextTurn(after: files[3])
        // Nothing else runs between these two lines, so the second file has been given its turn and has not begun.
        line.nextTurn(after: files[0])
        XCTAssertEqual(line.received, [files[1], files[2]])
        await second.value
        XCTAssertEqual(line.received, [files[2]]); XCTAssertEqual(began, [files[1]])
        // The second has the turn now, so another waits behind the third, and the first can't give it away again.
        line.nextTurn(after: files[0])
        let fourth = ask(files[3])
        try await waitUntil { line.received == [files[2], files[3]] }
        line.nextTurn(after: files[1])
        XCTAssertEqual(line.received, [files[2], files[3]])
        await third.value
        XCTAssertEqual(line.received, [files[3]])
        line.nextTurn(after: files[2])
        await fourth.value
        XCTAssertEqual(began, [files[1], files[2], files[3]]); XCTAssertEqual(line.received, [])
        // Nobody is left in line, so the next to arrive goes straight through.
        line.nextTurn(after: files[3])
        _ = ask(files[4])
        try await waitUntil { began.last == files[4] }
        XCTAssertEqual(line.received, [])
    }

    /// Killed with no warning while files wait their turn, the app reopens with none of them taken for finished, nor the
    /// one being protected. Each still has its bytes, and Retry continues from them.
    func testAKillWhileArrivedFilesWaitTheirTurnCostsNoMoreThanARetry() async throws {
        for protecting in [true, false] {
            let (service, manager, directory) = try await queue(16)
            await service.holdAll()
            let ids = try (0..<16).map { try add($0, to: manager) }
            try await waitUntil { await service.active.count == 16 }
            let protect = manager.protectCompletedFile, killed = temporaryURL()
            var finished = 0
            manager.protectCompletedFile = { url in
                finished += 1
                if finished == 1 { Thread.sleep(forTimeInterval: 0.2) } // The others all arrive meanwhile.
                if finished == 2, protecting { try FileManager.default.copyItem(at: directory, to: killed) }
                try protect(url)
                if finished == 2, !protecting { Task { @MainActor in try FileManager.default.copyItem(at: directory, to: killed) } }
            }
            await service.releaseAll()
            try await idle(manager)
            try checkBytes(ids, manager)
            let relaunched = try DownloadManager(service: service, directory: killed)
            XCTAssertEqual(relaunched.items.map(\.id), ids)
            let recorded = relaunched.items.filter { $0.state == .completed }, waiting = relaunched.items.filter { $0.state == .interrupted }
            XCTAssertEqual(recorded.count, protecting ? 1 : 2); XCTAssertEqual(waiting.count, protecting ? 15 : 14)
            for item in waiting { XCTAssertTrue(item.keepsPartialBytes); XCTAssertEqual(item.receivedBytes, 1_000); XCTAssertThrowsError(try relaunched.completedURL(item.id)) }
            await service.forgetStarts()
            for item in waiting { try relaunched.retry(item.id, profile: profile) }
            try await idle(relaunched)
            try checkBytes(ids, relaunched)
            let offsets = await service.starts.map(\.offset)
            XCTAssertEqual(offsets, Array(repeating: 1_000, count: waiting.count), "None was downloaded again")
        }
    }

    /// Where an interruption lands among files that finish or open together.
    private enum Moment: CaseIterable { case opening, arriving, waiting, protecting, saving }

    /// The device locks and the app is stopped at each of these moments, some files done, some arriving together, some
    /// partway and some queued. On the return, in the app or after a kill, each is whole or needs only a Retry.
    func testALockAtAnyMomentAmongFilesFinishingTogetherLosesNone() async throws {
        for moment in Moment.allCases {
            // Locked already, nothing is protected; what can still differ is how much has been saved.
            for lockedBefore in [false, true] where !lockedBefore || moment == .arriving || moment == .saving {
                let label = "\(moment), locked \(lockedBefore ? "before the files finish" : "as it lands")"
                let (service, manager, directory) = try await queue(24)
                var unlocked = true, stopped = false, killed: URL?, protections = 0, saves: Int?
                let write = manager.writeList, protect = manager.protectCompletedFile
                func stop() {
                    guard !stopped else { return }
                    stopped = true; unlocked = false
                    manager.setForeground(false)
                    _ = manager.interruptNow(reason: "Stopped by the test")
                    // A kill here leaves the folder as it stands.
                    let copy = temporaryURL()
                    do { try FileManager.default.copyItem(at: directory, to: copy); killed = copy } catch { XCTFail("\(label): \(error)") }
                }
                manager.protectedDataAvailable = { unlocked }
                manager.writeList = { bytes, url in
                    if let count = saves {
                        saves = count + 1
                        if count == 0 { Thread.sleep(forTimeInterval: 0.05) } // The others arrive meanwhile.
                        if moment == .saving, count == 3 { unlocked = false; Task { @MainActor in stop() } }
                    }
                    guard unlocked else { throw CocoaError(.fileWriteNoPermission) }
                    try write(bytes, url)
                }
                manager.protectCompletedFile = { url in
                    protections += 1
                    if protections == 3, moment == .protecting { unlocked = false; Task { @MainActor in stop() } }
                    guard unlocked else { throw CocoaError(.fileWriteNoPermission) }
                    try protect(url)
                    if protections == 3, moment == .waiting { Task { @MainActor in stop() } }
                }
                if moment == .opening {
                    // All sixteen starts reach a busy main actor, and the interruption with them, ahead of the save they share.
                    await service.beforeStarted { count in
                        if count == 1 { Task { @MainActor in Thread.sleep(forTimeInterval: 0.1) } }
                        if count == 12 { Task { @MainActor in stop() } }
                    }
                }
                await service.holdAll(after: 300)
                let ids = try (0..<24).map { try add($0, to: manager) }
                if moment != .opening {
                    try await waitUntil { manager.items.prefix(16).allSatisfy { $0.receivedBytes == 300 } }
                    // Ten finish together. Six are still receiving when the device locks, and eight wait in the queue.
                    if lockedBefore { unlocked = false }
                    saves = 0
                    if moment == .arriving {
                        manager.didChange = {
                            guard manager.items.contains(where: { $0.receivedBytes == 1_000 }) else { return }
                            manager.didChange = nil
                            Task { @MainActor in stop() }
                        }
                    }
                    for index in 0..<10 { await service.release(path(index)) }
                }
                try await waitUntil { stopped }
                try await idle(manager)
                await service.stopHolding(); await service.beforeStarted { _ in }
                unlocked = true
                manager.setForeground(true)
                let relaunched = try DownloadManager(service: service, directory: XCTUnwrap(killed, label))
                relaunched.setForeground(true)
                for (queue, name) in [(manager, "returned"), (relaunched, "relaunched")] {
                    let where_ = "\(label), \(name)"
                    try await idle(queue)
                    XCTAssertEqual(queue.items.map(\.id), ids, "None lost or doubled: \(where_)")
                    XCTAssertNil(queue.persistenceError, where_)
                    XCTAssertTrue(queue.items.allSatisfy { $0.state == .completed || $0.state == .interrupted }, "\(where_): \(queue.items.map(\.state))")
                    for (index, item) in queue.items.enumerated() where item.state == .completed {
                        XCTAssertEqual(try Data(contentsOf: queue.completedURL(item.id)), Data(repeating: UInt8(index + 1), count: 1_000), where_)
                    }
                    let interrupted = queue.items.filter { $0.state == .interrupted }
                    XCTAssertGreaterThanOrEqual(interrupted.count, moment == .opening ? 24 : 14, "Those partway and queued: \(where_)")
                    for item in interrupted { try queue.retry(item.id, profile: profile) }
                    try await idle(queue)
                    XCTAssertTrue(queue.items.allSatisfy { $0.state == .completed }, "After Retry: \(where_): \(queue.items.map(\.state))")
                    try checkBytes(ids, queue)
                }
                XCTAssertEqual(try DownloadManager(directory: directory).items.map(\.state), Array(repeating: .completed, count: 24), label)
            }
        }
    }

    /// Files opened together share a save, and none writes a byte before a saved list says which version it holds.
    func testFilesOpenedTogetherShareASaveMadeBeforeTheirBytes() async throws {
        let (service, manager, directory) = try await queue(16)
        let list = directory.appendingPathComponent(DownloadManager.listName), unrecorded = OSAllocatedUnfairLock(initialState: [String]())
        await service.onceStarted { path in
            struct Saved: Decodable { struct Item: Decodable { let path: String; let partialVersion: RemoteFileVersion? }; let items: [Item] }
            let saved = try? JSONDecoder().decode(Saved.self, from: Data(contentsOf: list))
            if saved?.items.first(where: { $0.path == path })?.partialVersion == nil { unrecorded.withLock { $0.append(path) } }
        }
        let write = manager.writeList
        var saves = 0, counting = false
        manager.writeList = { bytes, url in
            if counting { saves += 1; if saves == 1 { Thread.sleep(forTimeInterval: 0.2) } } // The others all open meanwhile.
            try write(bytes, url)
        }
        await service.holdAll()
        let ids = try (0..<16).map { try add($0, to: manager) }
        counting = true
        try await waitUntil { await service.writing == 16 }
        XCTAssertEqual(unrecorded.withLock { $0 }, []); XCTAssertLessThanOrEqual(saves, 3)
        await service.releaseAll()
        try await idle(manager)
        try checkBytes(ids, manager)
    }

    /// Three files fill the 192 KiB window. Only the first finishes, so a fourth takes its place.
    /// Save that pair together, then save the fourth file's version separately before any of its bytes.
    func testACompletionAndItsRefillShareOneSaveBeforeTheNextVersion() async throws {
        for refuseFirstWrite in [false, true] {
            let size = 64 * 1024
            let (service, manager, directory) = try await queue(4, bytes: size)
            await service.holdAll()
            let entries = (0..<4).map { RemoteEntry(name: name($0), path: path($0), kind: .file, size: UInt64(size)) }
            let ids = try manager.enqueueSelection(profile: profile, entries: entries).map { try $0.get() }
            try await waitUntil { await service.writing == 3 }
            XCTAssertEqual(manager.items.map(\.state), [.downloading, .downloading, .downloading, .queued])
            func saved(_ name: String) throws -> SavedQueue<ManagedDownload> {
                let bytes = try Data(contentsOf: directory.appendingPathComponent(name))
                return try JSONDecoder().decode(SavedQueue<ManagedDownload>.self, from: bytes)
            }
            let write = manager.writeList
            var writes = 0, fallback: SavedQueue<ManagedDownload>?, published: SavedQueue<ManagedDownload>?
            manager.writeList = { bytes, url in
                writes += 1
                if refuseFirstWrite, writes == 1 { throw CocoaError(.fileWriteNoPermission) }
                if refuseFirstWrite, writes == 2 { fallback = try saved(DownloadManager.unsavedListName) }
                try write(bytes, url)
            }
            manager.didChange = { [weak manager] in
                if published == nil, manager?.items.first?.state == .completed {
                    published = try? saved(DownloadManager.listName)
                }
            }
            await service.release(path(0))
            try await waitUntil { await service.writing == 4 }
            manager.didChange = nil
            manager.writeList = write
            XCTAssertEqual(writes, refuseFirstWrite ? 3 : 2)
            let refill = try XCTUnwrap(published)
            XCTAssertEqual(refill.items.map(\.id), ids)
            XCTAssertEqual(refill.items.map(\.state), [.completed, .downloading, .downloading, .downloading])
            XCTAssertEqual(refill.items.first?.receivedBytes, UInt64(size))
            XCTAssertNil(refill.items.first?.partialVersion)
            XCTAssertNil(refill.items.last?.partialVersion)
            if refuseFirstWrite {
                let copy = try XCTUnwrap(fallback)
                XCTAssertEqual(copy.items.map(\.id), ids)
                XCTAssertEqual(copy.items.map(\.state), refill.items.map(\.state))
                XCTAssertEqual(copy.items.map(\.partialVersion), refill.items.map(\.partialVersion))
                XCTAssertEqual(copy.items.map(\.receivedBytes), refill.items.map(\.receivedBytes))
                XCTAssertEqual(copy.revision + 1, refill.revision)
            }
            let opened = try saved(DownloadManager.listName)
            XCTAssertEqual(opened.revision, refill.revision + 1)
            XCTAssertNotNil(opened.items.last?.partialVersion)
            XCTAssertNil(manager.persistenceError)
            await service.releaseAll()
            try await idle(manager)
            try checkBytes(ids, manager, bytes: size)
        }
    }

    /// The whole list is written at each save, so files side by side must not cost more saves than one after another.
    func testSavesPerFileDoNotGrowWithFilesSideBySide() async throws {
        var saves: [Int: Int] = [:]
        for width in [1, 16] {
            DownloadManager.filesAtOnce = width
            defer { DownloadManager.filesAtOnce = 16 }
            let (_, manager, _) = try await queue(50)
            let write = manager.writeList
            var count = 0
            manager.writeList = { count += 1; try write($0, $1) }
            for index in 0..<50 { try add(index, to: manager) }
            try await idle(manager)
            XCTAssertTrue(manager.items.allSatisfy { $0.state == .completed })
            saves[width] = count
        }
        print("OVERLAP SAVES 50 files | one at a time \(saves[1]!) | sixteen at once \(saves[16]!)")
        XCTAssertLessThanOrEqual(try XCTUnwrap(saves[16]), try XCTUnwrap(saves[1]))
        // Queued, started, its version recorded, finished; and one as the queue goes idle.
        XCTAssertLessThanOrEqual(try XCTUnwrap(saves[16]), 4 * 50 + 1)
    }

    /// Files on one channel are answered in turn, so bytes for any of them show that the server is there for all.
    func testBytesForOneFileKeepItsNeighboursFromTimingOut() async throws {
        let batch = SnapshotTransferBatch(), waiting = UUID(), busy = UUID()
        batch.share(busy)
        let feeding = Task { while !Task.isCancelled { batch.received(1); try await Task.sleep(for: .milliseconds(20)) } }
        defer { feeding.cancel() }
        try await TransferIdleDeadline.run(idle: .milliseconds(400), clock: ContinuousClock(), close: { }) { activity in
            batch.share(waiting, received: activity.receivedBytes)
            try await Task.sleep(for: .milliseconds(1_200))
        }
        XCTAssertTrue(batch.stop(waiting), "The other still needs the channel")
        XCTAssertFalse(batch.stop(busy), "Nobody does now")
        batch.leave(waiting); batch.leave(busy)
    }

    /// Times the queue on real hardware against a real server, one file at a time and sixteen at once taking turns,
    /// each from a cold connection as the app starts. Both are this code: one at a time isn't the queue as it was
    /// before files ran side by side. Needs `REMOTEFILES_PERFORMANCE_BENCHMARK=1`, the server's details as
    /// `PerformanceBenchmarkTests.testTransport` takes them, and in `REMOTEFILES_BENCHMARK_ROOT` folders of files
    /// named `<index>-<SHA-256>.bin`. Every file is checked by its name. `REMOTEFILES_BENCHMARK_ONLY` lists cases as
    /// `folder:files`. Without the first of these it runs once on a few tiny files of the OpenSSH fixture, so CI keeps
    /// it working. See docs/PERFORMANCE.md.
    func testSideBySideDownloadsBenchmark() async throws {
        var environment = ProcessInfo.processInfo.environment
        if environment["REMOTEFILES_PERFORMANCE_BENCHMARK"] != "1" {
            let fixture = try OpenSSHFixture(), root = URL(fileURLWithPath: fixture.files + "/side-by-side-" + UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root.appendingPathComponent("tiny"), withIntermediateDirectories: true)
            for index in 0..<4 {
                let data = Data(repeating: UInt8(index), count: 1_000 + index)
                let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                try data.write(to: root.appendingPathComponent("tiny/\(index)-\(hash).bin"))
            }
            environment.merge([
                "REMOTEFILES_PERFORMANCE_BENCHMARK": "1", "REMOTEFILES_BENCHMARK_RUNS": "1", "REMOTEFILES_BENCHMARK_ONLY": "tiny:4",
                "REMOTEFILES_BENCHMARK_ROOT": root.path, "REMOTEFILES_SFTP_HOST": "127.0.0.1",
                "REMOTEFILES_BENCHMARK_PRIVATE_KEY": try String(contentsOfFile: fixture.directory + "/plain", encoding: .utf8),
                "REMOTEFILES_BENCHMARK_HOST_KEY": try String(contentsOfFile: fixture.directory + "/host.pub", encoding: .utf8),
            ]) { $1 }
        }
        guard environment["REMOTEFILES_PERFORMANCE_BENCHMARK"] == "1", let handedKey = environment["REMOTEFILES_BENCHMARK_PRIVATE_KEY"],
              let port = Int(environment["REMOTEFILES_SFTP_PORT"] ?? ""), let host = environment["REMOTEFILES_SFTP_HOST"],
              let user = environment["REMOTEFILES_SFTP_USER"], let hostKey = environment["REMOTEFILES_BENCHMARK_HOST_KEY"],
              let root = environment["REMOTEFILES_BENCHMARK_ROOT"], let only = environment["REMOTEFILES_BENCHMARK_ONLY"] else {
            throw XCTSkip("Measuring needs a server's details")
        }
        let folder = try temporaryFolder(), runs = Int(environment["REMOTEFILES_BENCHMARK_RUNS"] ?? "") ?? 5
        let identity = IdentityStore(secretStore: FixtureIdentitySecrets())
        let metadata = try MetadataStore(fileURL: folder.appendingPathComponent("metadata.json"))
        let trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
        let key = try await identity.importKey(name: "Benchmark", openSSH: handedKey)
        let profile = ConnectionProfile(name: "Benchmark", host: host, port: port, username: user, identityID: key.id, startingDirectory: root)
        var value = AppMetadata(); value.identities = [key]; value.connections = [profile]
        try await metadata.save(value)
        try await trust.trustUnknown(endpoint: HostEndpoint(host: host, port: port),
                                     key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: hostKey)))
        func service() -> SFTPRemoteFileService {
            SFTPRemoteFileService(identityStore: identity, trustStore: trust, metadataStore: metadata, timeoutSeconds: 120)
        }
        let recorder = BenchmarkRecorder(label: environment["REMOTEFILES_BENCHMARK_LABEL"] ?? "unlabelled"), lister = service()
        for name in only.split(separator: ",") {
            let parts = name.split(separator: ":"), count = Int(parts.last ?? "") ?? 0
            let listed = try await lister.listDirectory(profile: profile, path: root + "/" + parts[0]).entries.filter { $0.kind == .file }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.prefix(count)
            XCTAssertEqual(listed.count, count, "\(name)")
            for run in 0..<runs {
                for width in run.isMultiple(of: 2) ? [1, 16] : [16, 1] {
                    DownloadManager.filesAtOnce = width
                    defer { DownloadManager.filesAtOnce = 16 }
                    let local = temporaryURL(), transport = service()
                    let manager = try DownloadManager(service: transport, directory: local)
                    let started = ContinuousClock.now
                    let ids = try listed.map { try manager.enqueue(profile: profile, entry: $0) }
                    while manager.hasPendingDownloads { try await Task.sleep(for: .milliseconds(2)) }
                    recorder.add("downloads.\(name).\(width == 1 ? "one" : "sixteen")", value: started.elapsedMilliseconds)
                    try await waitUntil { manager.activeID == nil }
                    for (id, entry) in zip(ids, listed) {
                        let hash = SHA256.hash(data: try Data(contentsOf: manager.completedURL(id))).map { String(format: "%02x", $0) }.joined()
                        XCTAssertTrue(entry.name.hasSuffix("-\(hash).bin"), entry.name)
                    }
                    await transport.disconnect()
                    try FileManager.default.removeItem(at: local)
                }
            }
        }
        await lister.disconnect()
        recorder.flush()
    }

#if os(iOS)
    /// What is asked of iOS for these files: short time taken and given back.
    private func watched(_ manager: DownloadManager) -> (BackgroundDownloadCoordinator, () -> [String], () -> Void) {
        let coordinator = BackgroundDownloadCoordinator()
        var log: [String] = [], expired: (@MainActor () -> Void)?
        coordinator.beginShortTime = { _, ran in MainActor.assumeIsolated { log.append("taken"); expired = ran; return .init(rawValue: 41) } }
        coordinator.endShortTime = { _ in MainActor.assumeIsolated { log.append("given back") } }
        coordinator.askedForTask = { _ in MainActor.assumeIsolated { log.append("asked for a task") } }
        coordinator.pause = { _ in try await Task.sleep(for: .seconds(3_600)) }
        manager.didChange = { [weak manager] in manager.map { coordinator.update($0) } }
        return (coordinator, { log }, { expired?() })
    }

    /// Files side by side have one background time between them, held until the last has finished.
    func testBackgroundTimeLastsUntilTheLastFileAndSpeaksOfThemAll() async throws {
        let (service, manager, _) = try await queue(6)
        await service.holdAll(after: 400)
        let (coordinator, log, _) = watched(manager)
        let ids = try (0..<6).map { try add($0, to: manager) }
        try await waitUntil { ids.allSatisfy { id in manager.items.first { $0.id == id }?.receivedBytes == 400 } }
        let running = try XCTUnwrap(manager.runningTransfer(ids[0]))
        XCTAssertEqual(running.title, "Downloading 6 files")
        XCTAssertEqual([running.completed, running.total, running.remaining ?? 0], [2_400, 6_000, 3_600])
        XCTAssertEqual(running.detail, DownloadProgress(receivedBytes: 2_400, totalBytes: 6_000).sizeLabel())
        manager.setForeground(false)
        await service.release(path(0))
        try await waitUntil { self.state(ids[0], manager) == .completed }
        XCTAssertEqual(manager.runningTransfer(ids[0])?.title, "Downloading 5 files")
        XCTAssertEqual(manager.runningTransfer(ids[0])?.completed, 3_000)
        manager.cancel(ids[1])
        XCTAssertEqual(manager.runningTransfer(ids[0])?.total, 5_000, "A cancelled file is no longer part of it")
        XCTAssertEqual(log(), ["taken"]); XCTAssertTrue(coordinator.canContinue)
        await service.releaseAll()
        try await idle(manager)
        XCTAssertEqual(log(), ["taken", "given back"], "Taken once for them all, and given back after the last")
        XCTAssertEqual(manager.items.map(\.state), [.completed, .cancelled] + Array(repeating: .completed, count: 4))
        XCTAssertTrue(manager.transferSucceeded(ids[0]), "Cancelling one file doesn't make the rest a failure")
    }

    func testOneFailureAmongFilesSideBySideIsNotReportedAsSuccess() async throws {
        let (service, manager, _) = try await queue(3)
        await service.fail(path(2), after: 0, with: RemoteFileError.permissionDenied)
        let ids = try (0..<3).map { try add($0, to: manager) }
        try await idle(manager)
        XCTAssertEqual(manager.items.map(\.state), [.completed, .completed, .failed])
        XCTAssertFalse(manager.transferSucceeded(ids[0]))
    }

    /// iOS may suspend the app as soon as the time is given back, so by then the saved list must have every file right.
    func testWhenBackgroundTimeRunsOutEveryFileIsSavedAsInterruptedFirst() async throws {
        let (service, manager, directory) = try await queue(5)
        await service.holdAll(after: 400)
        let (coordinator, log, expire) = watched(manager)
        let ids = try (0..<5).map { try add($0, to: manager) }
        try await waitUntil { ids.allSatisfy { id in manager.items.first { $0.id == id }?.receivedBytes == 400 } }
        manager.setForeground(false)
        var saved: [ManagedDownloadState]?
        coordinator.endShortTime = { _ in MainActor.assumeIsolated {
            let copy = self.temporaryURL()
            try? FileManager.default.copyItem(at: directory, to: copy)
            saved = saved ?? (try? DownloadManager(directory: copy).items.map(\.state))
        } }
        expire()
        XCTAssertEqual(saved, Array(repeating: .interrupted, count: 5))
        XCTAssertEqual(log(), ["taken"]); XCTAssertFalse(coordinator.canContinue)
        try await idle(manager)
        await service.stopHolding()
        manager.setForeground(true)
        for id in ids { try manager.retry(id, profile: profile) }
        try await idle(manager)
        try checkBytes(ids, manager)
    }
#endif
}

/// Files on one shared channel, as the SFTP transport has them: cancelling one leaves the others, a drop ends all.
private actor SharedChannelFixture: FakeFileService, OverlappedRemoteFileDownloading, RemoteFileSessionClosing {
    struct Start: Sendable { let path: String; let limit: Int; let overlapped: Bool; let alongside: Int; let offset: Int }
    private var files: [String: Data] = [:]
    private(set) var starts: [Start] = []
    private(set) var active: Set<String> = []
    private(set) var mostActive = 0, closes = 0, disconnects = 0
    private(set) var cancelled: [String] = []
    private var seen: [ObjectIdentifier: SnapshotTransferBatch] = [:]
    var batches: Int { seen.count }
    private var holding: Int?
    private var released: Set<String> = []
    private var dropped: Set<String> = []
    private var dropError: Error = RemoteFileError.connectionEnded
    private var failures: [String: (bytes: Int, error: Error)] = [:]
    private var refusal: Error?
    private var dropsAll = false, holdsCancelled = false
    private let modified = Date(timeIntervalSince1970: 1_700_000_000)

    /// Told of each file once its start has been recorded, before any of its bytes are written.
    private var whenStarted: (@Sendable (String) -> Void)?
    private(set) var writing = 0
    func onceStarted(_ action: @escaping @Sendable (String) -> Void) { whenStarted = action }
    /// Told how many files have been opened, as each is about to say so.
    private var whenOpened: (@Sendable (Int) -> Void)?
    private var opened = 0
    func beforeStarted(_ action: @escaping @Sendable (Int) -> Void) { whenOpened = action }

    func put(_ path: String, _ data: Data) { files[path] = data }
    func holdAll(after bytes: Int = 0) { holding = bytes }
    func stopHolding() { holding = nil }
    func holdCancelled(_ value: Bool) { holdsCancelled = value }
    func release(_ path: String) { released.insert(path) }
    func releaseAll() { holding = nil; released.formUnion(active) }
    func fail(_ path: String, after bytes: Int, with error: Error) { failures[path] = (bytes, error) }
    func refuseConnections(_ error: Error) { refusal = error }
    func dropEveryConnection() { dropsAll = true; holding = 0 }
    func drop(_ path: String? = nil, with error: Error = RemoteFileError.connectionEnded) { dropError = error; dropped.formUnion(path.map { [$0] } ?? active) }
    func forgetStarts() { starts = [] }
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) {}
    func closeSessionPreservingUnlockedIdentities() { closes += 1 }
    func disconnect() { disconnects += 1 }

    func downloadOverlappedFile(profile: ConnectionProfile, path: String, root: String, canonical: Bool, destination: URL, limit: Int,
                                batch: SnapshotTransferBatch, started: @escaping ManagedDownloadStartHandler,
                                progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await download(path, to: destination, limit: limit, batch: batch, overlapped: true, resume: nil, started: started, progress: progress)
    }
    func downloadManagedFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                             batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await download(path, to: destination, limit: limit, batch: batch, overlapped: false, resume: resumeVersion, started: started, progress: progress)
    }
    func downloadManagedSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                                     batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                                     progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await download(path, to: destination, limit: limit, batch: batch, overlapped: false, resume: resumeVersion, started: started, progress: progress)
    }
    private func download(_ path: String, to destination: URL, limit: Int, batch: SnapshotTransferBatch?, overlapped: Bool, resume: RemoteFileVersion?,
                          started: ManagedDownloadStartHandler, progress: DownloadProgressHandler) async throws -> RemoteEntry {
        if let batch { seen[ObjectIdentifier(batch)] = batch }
        guard let data = files[path], let version = RemoteFileVersion(size: UInt64(data.count), modifiedAt: modified) else { throw RemoteFileError.notFound }
        var offset = 0
        if resume == version, let local = try? Data(contentsOf: destination), data.prefix(local.count) == local { offset = local.count }
        starts.append(.init(path: path, limit: limit, overlapped: overlapped, alongside: active.count, offset: offset))
        if let refusal { throw refusal }
        active.insert(path); mostActive = max(mostActive, active.count)
        defer { active.remove(path); released.remove(path); dropped.remove(path) }
        guard data.count <= limit else { throw RemoteFileError.tooLarge(limit) }
        if offset == 0 { try Data().write(to: destination) }
        opened += 1; whenOpened?(opened)
        await started(version, UInt64(offset))
        whenStarted?(path); writing += 1
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let failure = failures.removeValue(forKey: path)
        if let stop = failure?.bytes ?? holding, stop > offset {
            try handle.write(contentsOf: data.subdata(in: offset..<min(stop, data.count)))
            offset = min(stop, data.count)
            await progress(.init(receivedBytes: UInt64(offset), totalBytes: UInt64(data.count)))
        }
        if let failure { throw failure.error }
        var waits = 0
        while holding != nil, !released.contains(path), !dropped.contains(path) {
            waits += 1
            if dropsAll, waits > 10 { dropped.formUnion(active) }
            do { try await Task.sleep(for: .milliseconds(2)) } catch {
                cancelled.append(path)
                while holdsCancelled { await Task.detached { try? await Task.sleep(for: .milliseconds(2)) }.value }
                throw CancellationError()
            }
        }
        if dropped.contains(path) { throw dropError }
        try handle.write(contentsOf: data.suffix(from: offset))
        await progress(.init(receivedBytes: UInt64(data.count), totalBytes: UInt64(data.count), isComplete: true))
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: UInt64(data.count))
    }
}
