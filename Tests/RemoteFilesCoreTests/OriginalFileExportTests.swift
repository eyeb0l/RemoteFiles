import Foundation
import XCTest
@testable import RemoteFilesCore

final class OriginalFileExportTests: XCTestCase {
    private let profile = ConnectionProfile(name: "Export fixture", host: "fixture.invalid", username: "reader", identityID: UUID())
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("original-export-tests-" + UUID().uuidString, isDirectory: true)
    }
    private func entry(_ name: String = "Notes — 東京.txt", kind: RemoteEntry.Kind = .file,
                       size: UInt64? = nil) -> RemoteEntry {
        .init(name: name, path: "/fixture/" + name, kind: kind, size: size)
    }
    private func waitUntil(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for export state", file: file, line: line)
    }
    private func prepareAfterDrain(_ exporter: RemoteOriginalExporter, entry: RemoteEntry) async throws -> PreparedOriginalFile {
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            do { return try await exporter.prepare(profile: profile, entry: entry, allowedRoot: ".") }
            catch OriginalFileExportError.alreadyPreparing {
                guard ContinuousClock.now < deadline else { throw OriginalFileExportError.alreadyPreparing }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }
    private func children(_ directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }

    /// Chosen files export within their own folder, which the transport resolves first. Every
    /// folder the demo lists must therefore resolve as a folder, or demo exports fail.
    func testEveryDemoFolderResolvesAsAFolder() async throws {
        let demo = DemoRemoteFileService(delayNanoseconds: 0)
        let profile = ConnectionProfile(name: "Demo", host: "demo.invalid", username: "demo", identityID: UUID(), startingDirectory: "/Projects")
        var queue = ["/Projects"], seen = Set<String>(), checked = 0
        while let folder = queue.popLast() {
            guard seen.insert(folder).inserted else { continue }
            let resolved = try await demo.resolveEntry(profile: profile, path: folder)
            XCTAssertEqual(resolved.kind, .directory, folder); XCTAssertEqual(resolved.path, folder)
            checked += 1
            let listing = try await demo.listDirectory(profile: profile, path: folder)
            // Links resolve elsewhere; only real child folders are walked.
            queue += listing.entries.filter { $0.kind == .directory }.map(\.path)
        }
        XCTAssertGreaterThanOrEqual(checked, 6)
    }

    func testDemoThousandFilesReportSavesOriginalAndKeepsOffline() async throws {
        let demo = DemoRemoteFileService(delayNanoseconds: 0)
        let profile = ConnectionProfile(name: "Demo", host: "demo.invalid", username: "demo", identityID: UUID(), startingDirectory: "/Projects")
        let listing = try await demo.listDirectory(profile: profile, path: "/Projects/Thousand files")
        let report = try XCTUnwrap(listing.entries.first)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let exporter = RemoteOriginalExporter(service: demo, directory: directory.appendingPathComponent("exports"))
        let prepared = try await exporter.prepare(profile: profile, entry: report.selectedForTransfer, allowedRoot: report.selectionRoot)
        XCTAssertEqual(prepared.filename, report.name)
        await exporter.release(prepared.id)
        let store = try OfflineFileStore(directory: directory.appendingPathComponent("offline"))
        let pin = try await store.pin(profile: profile, entry: report.selectedForTransfer, allowedRoot: report.selectionRoot, service: demo)
        XCTAssertEqual(pin.path, report.path)
    }

    func testExactTextAndBinaryBytesUseOriginalNameAndExtension() async throws {
        let cases: [(String, Data)] = [
            ("Notes — 東京.txt", Data(" \tCafé 東京 ✨\r\nsecond line  \r\n\t".utf8)),
            ("Archive.zip", Data([0, 255, 13, 10, 0, 128, 1, 254]))
        ]
        for (name, bytes) in cases {
            let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
            let service = OriginalExportTransportMock(bytes: bytes, canonicalName: "different-name.bin")
            let exporter = RemoteOriginalExporter(service: service, directory: dir)
            let selected = entry(name, kind: .symlink)
            let result = try await exporter.prepare(profile: profile, entry: selected, allowedRoot: ".")
            XCTAssertEqual(result.filename, name)
            XCTAssertEqual(result.url.lastPathComponent, name)
            XCTAssertEqual(try Data(contentsOf: result.url), bytes, "Export must not decode text or downsample media")
            let requests = await service.requests
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(requests.first?.path, selected.path)
            XCTAssertEqual(requests.first?.root, ".", "The transport must canonicalize the configured root")
            XCTAssertEqual(requests.first?.limit, RemoteOriginalExporter.maximumFileBytes)
            await exporter.release(result.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: result.url.path))
            XCTAssertTrue(children(dir).isEmpty)
        }
    }

    func testCanonicalReaderEntryRetainsTappedAliasFilenameForExport() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data("original alias bytes\r\n".utf8)
        let exporter = RemoteOriginalExporter(service: OriginalExportTransportMock(bytes: bytes), directory: dir)
        let canonical = RemoteEntry(name: "canonical.txt", path: "/fixture/canonical.txt", kind: .file,
                                    exportFilename: "Selected — 東京.txt")
        let result = try await exporter.prepare(profile: profile, entry: canonical, allowedRoot: "/fixture")
        XCTAssertEqual(result.filename, "Selected — 東京.txt")
        XCTAssertEqual(result.url.lastPathComponent, "Selected — 東京.txt")
        XCTAssertEqual(try Data(contentsOf: result.url), bytes)
        await exporter.release(result.id)
    }

    func testEmptyFileWithoutSizeMetadataIsExported() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = OriginalExportTransportMock(bytes: Data())
        let exporter = RemoteOriginalExporter(service: service, directory: dir, fileLimit: 8)
        let result = try await exporter.prepare(profile: profile, entry: entry("Empty.bin"), allowedRoot: "/fixture")
        XCTAssertEqual(try Data(contentsOf: result.url), Data())
        await exporter.release(result.id)
        XCTAssertTrue(children(dir).isEmpty)
    }

    func testOversizedAdvertisedMetadataStartsNoDownload() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = OriginalExportTransportMock(bytes: Data([1]))
        let exporter = RemoteOriginalExporter(service: service, directory: dir, fileLimit: 8)
        do {
            _ = try await exporter.prepare(profile: profile, entry: entry(size: 9), allowedRoot: "/fixture")
            XCTFail("Oversized metadata must reject export")
        } catch OriginalFileExportError.tooLarge(let limit) { XCTAssertEqual(limit, 8) }
        let requests = await service.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testReceiveGrowthFailureAndOversizedFinalResultAreCleaned() async throws {
        for enforceLimit in [true, false] {
            let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
            let service = OriginalExportTransportMock(bytes: Data(repeating: 0x41, count: 9), enforceLimit: enforceLimit)
            let exporter = RemoteOriginalExporter(service: service, directory: dir, fileLimit: 8)
            do {
                _ = try await exporter.prepare(profile: profile, entry: entry(size: 1), allowedRoot: "/fixture")
                XCTFail("A file that grows past the bound must reject export")
            } catch OriginalFileExportError.tooLarge(let limit) { XCTAssertEqual(limit, 8) }
            let requests = await service.requests
            XCTAssertEqual(requests.first?.limit, 8)
            XCTAssertTrue(children(dir).isEmpty, "Partial and complete oversized results must be removed")
        }
    }

    func testNonRegularEntriesAndEscapingSymlinkCannotBeExported() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = OriginalExportTransportMock(bytes: Data([1]), resultKind: .directory)
        let exporter = RemoteOriginalExporter(service: service, directory: dir)
        for kind in [RemoteEntry.Kind.directory, .other] {
            do { _ = try await exporter.prepare(profile: profile, entry: entry(kind: kind), allowedRoot: "/fixture"); XCTFail() }
            catch OriginalFileExportError.notRegularFile { }
        }
        var requests = await service.requests
        XCTAssertTrue(requests.isEmpty)
        do { _ = try await exporter.prepare(profile: profile, entry: entry(kind: .symlink), allowedRoot: "/fixture"); XCTFail() }
        catch OriginalFileExportError.notRegularFile { }
        XCTAssertTrue(children(dir).isEmpty)
        requests = await service.requests
        XCTAssertEqual(requests.count, 1)

        let rejected = OriginalExportTransportMock(bytes: Data([1]), failure: RemoteFileError.unsupportedFile)
        let nonRegularExporter = RemoteOriginalExporter(service: rejected, directory: dir)
        do { _ = try await nonRegularExporter.prepare(profile: profile, entry: entry(kind: .symlink), allowedRoot: "/fixture"); XCTFail() }
        catch OriginalFileExportError.notRegularFile { }
        XCTAssertTrue(children(dir).isEmpty)

        let escaping = OriginalExportTransportMock(bytes: Data([1]), failure: RemoteResourceError.outsideDocument)
        let confinedExporter = RemoteOriginalExporter(service: escaping, directory: dir)
        do { _ = try await confinedExporter.prepare(profile: profile, entry: entry(kind: .symlink), allowedRoot: "/fixture"); XCTFail() }
        catch OriginalFileExportError.outsideRoot { }
        XCTAssertTrue(children(dir).isEmpty)
    }

    /// A file prepared for Save Original and never handed over, such as after a crash, was
    /// removed only by the next export. It is also removed at launch.
    func testAbandonedExportsOfAPreviousProcessAreRemovedAndThisProcessesAreKept() throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let abandoned = ["export-" + UUID().uuidString, "export-" + UUID().uuidString + "-" + UUID().uuidString]
        let kept = [RemoteOriginalExporter.processPrefix + UUID().uuidString, "unrelated", "export-not-an-identifier"]
        for name in abandoned + kept {
            try fm.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
            try Data("original".utf8).write(to: dir.appendingPathComponent(name).appendingPathComponent("file.bin"))
        }
        RemoteOriginalExporter.removeAbandonedExports(in: dir)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: dir.path)), Set(kept))
        RemoteOriginalExporter.removeAbandonedExports(in: dir.appendingPathComponent("missing"))
    }

    func testUnsafeLocalFilenamesDoNotStartTransfers() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = OriginalExportTransportMock(bytes: Data([1]))
        let exporter = RemoteOriginalExporter(service: service, directory: dir)
        for name in ["", ".", "..", "../secret", "folder/file", "folder\\file", "A\0B", "A\nB", "invoice\u{202E}fdp.html"] {
            do { _ = try await exporter.prepare(profile: profile, entry: entry(name), allowedRoot: "/fixture"); XCTFail(name) }
            catch OriginalFileExportError.invalidFilename { }
        }
        let requests = await service.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testCancellationRejectsLatePublicationAndPreventsOverlappingTransfers() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = OriginalExportTransportMock(bytes: Data("original".utf8), holdFirstTransfer: true)
        let exporter = RemoteOriginalExporter(service: service, directory: dir)
        let selected = entry()
        let work = Task { try await exporter.prepare(profile: profile, entry: selected, allowedRoot: "/fixture") }
        try await waitUntil { await service.requests.count == 1 }
        work.cancel()
        do { _ = try await work.value; XCTFail("Cancellation must leave promptly, even when transport ignores it") }
        catch is CancellationError { }
        XCTAssertTrue(children(dir).isEmpty)
        do { _ = try await exporter.prepare(profile: profile, entry: selected, allowedRoot: "/fixture"); XCTFail("Cancelled work still draining must prevent another download") }
        catch OriginalFileExportError.alreadyPreparing { }
        await service.resume()
        let next = try await prepareAfterDrain(exporter, entry: entry("Next.txt"))
        let maximumConcurrent = await service.maximumConcurrent
        XCTAssertEqual(maximumConcurrent, 1)
        XCTAssertEqual(children(dir).count, 1, "The stale transfer must leave no temporary result")
        XCTAssertEqual(try Data(contentsOf: next.url), Data("original".utf8))
        await exporter.release(next.id)
        XCTAssertTrue(children(dir).isEmpty)
    }

    func testDisconnectCancellationAndReleaseOnlyDeleteTheOwnedOutput() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = OriginalExportTransportMock(bytes: Data([1]))
        let exporter = RemoteOriginalExporter(service: service, directory: dir)
        let first = try await exporter.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture")
        await exporter.cancelAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        let next = try await exporter.prepare(profile: profile, entry: entry("Next.txt"), allowedRoot: "/fixture")
        await exporter.release(first.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: next.url.path), "A stale dismissal must not remove a later export")
        await exporter.cancelAll()
        XCTAssertTrue(children(dir).isEmpty)
    }

    func testCancelAndDrainWaitsForTheActiveTransportBeforeReuse() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = OriginalExportTransportMock(bytes: Data([1]), holdFirstTransfer: true)
        let exporter = RemoteOriginalExporter(service: service, directory: dir)
        let selected = entry()
        let work = Task { try await exporter.prepare(profile: profile, entry: selected, allowedRoot: "/fixture") }
        try await waitUntil { await service.requests.count == 1 }
        let drainage = Task { await exporter.cancelAndDrain() }
        do { _ = try await work.value; XCTFail() } catch is CancellationError { }
        do { _ = try await exporter.prepare(profile: profile, entry: selected, allowedRoot: "/fixture"); XCTFail() }
        catch OriginalFileExportError.alreadyPreparing { }
        await service.resume(); await drainage.value
        XCTAssertTrue(children(dir).isEmpty)
        let result = try await exporter.prepare(profile: profile, entry: selected, allowedRoot: "/fixture")
        await exporter.release(result.id)
        let maximumConcurrent = await service.maximumConcurrent
        XCTAssertEqual(maximumConcurrent, 1)
    }

    func testExpiryAndAbandonedCleanupBoundTemporaryLifetime() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let abandoned = dir.appendingPathComponent("export-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try Data([1]).write(to: abandoned.appendingPathComponent("old.bin"))
        let unrelated = dir.appendingPathComponent("unrelated.txt")
        try Data([2]).write(to: unrelated)
        let service = OriginalExportTransportMock(bytes: Data([3]))
        let exporter = RemoteOriginalExporter(service: service, directory: dir, retentionSeconds: 0.05)
        let result = try await exporter.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture")
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        try await waitUntil { !FileManager.default.fileExists(atPath: result.url.path) }
        let next = try await exporter.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture")
        await exporter.release(next.id)
        XCTAssertEqual(children(dir).map(\.lastPathComponent), [unrelated.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([2]))
    }

    /// Each window has an exporter, and each makes a new one after a return from the background. They share
    /// one directory, so the first export of one must leave alone what another is writing or has ready.
    func testAnotherExportersFirstUseKeepsThisProcesssFilesAndClearsEarlierOnes() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let earlierProcess = dir.appendingPathComponent("export-" + UUID().uuidString + "-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: earlierProcess, withIntermediateDirectories: true)
        try Data([1]).write(to: earlierProcess.appendingPathComponent("old.bin"))

        let readyService = OriginalExportTransportMock(bytes: Data([3, 4]))
        let ready = RemoteOriginalExporter(service: readyService, directory: dir)
        let prepared = try await ready.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture")
        XCTAssertFalse(FileManager.default.fileExists(atPath: earlierProcess.path))

        let heldService = OriginalExportTransportMock(bytes: Data([5, 6, 7]), holdFirstTransfer: true)
        let writing = RemoteOriginalExporter(service: heldService, directory: dir)
        let inFlight = Task { try await writing.prepare(profile: self.profile, entry: self.entry(), allowedRoot: "/fixture") }
        try await waitUntil { await heldService.requests.count == 1 }
        let inFlightFolders = Set(children(dir).map(\.lastPathComponent))
        XCTAssertEqual(inFlightFolders.count, 2)

        let newcomer = RemoteOriginalExporter(service: OriginalExportTransportMock(bytes: Data([8])), directory: dir)
        let third = try await newcomer.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture")
        XCTAssertEqual(try Data(contentsOf: prepared.url), Data([3, 4]), "A file handed to Files in another window is still there")
        XCTAssertTrue(inFlightFolders.isSubset(of: Set(children(dir).map(\.lastPathComponent))), "A transfer under way keeps its folder")

        await heldService.resume()
        let finished = try await inFlight.value
        XCTAssertEqual(try Data(contentsOf: finished.url), Data([5, 6, 7]))
        await ready.release(prepared.id); await writing.release(finished.id); await newcomer.release(third.id)
        XCTAssertTrue(children(dir).isEmpty)
    }

    func testOnlyOtherProcessesExportFoldersCountAsAbandoned() {
        let id = UUID().uuidString
        XCTAssertTrue(RemoteOriginalExporter.isAbandoned("export-" + id), "From a version that named them by one identifier")
        XCTAssertTrue(RemoteOriginalExporter.isAbandoned("export-" + UUID().uuidString + "-" + id))
        XCTAssertFalse(RemoteOriginalExporter.isAbandoned(RemoteOriginalExporter.processPrefix + id))
        for name in ["unrelated.txt", "export-", "export-notes", "export-" + id + "-", "export-" + id + "-" + id + "x", "Export-" + id] {
            XCTAssertFalse(RemoteOriginalExporter.isAbandoned(name), name)
        }
    }

    func testTimeoutCancelsPromptlyAndCleansLateResult() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = OriginalExportTransportMock(bytes: Data([1]), holdFirstTransfer: true)
        let exporter = RemoteOriginalExporter(service: service, directory: dir, timeoutSeconds: 0.05)
        do { _ = try await exporter.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture"); XCTFail() }
        catch OriginalFileExportError.timedOut { }
        XCTAssertTrue(children(dir).isEmpty)
        await service.resume()
        let result = try await prepareAfterDrain(exporter, entry: entry())
        await exporter.release(result.id)
        XCTAssertTrue(children(dir).isEmpty)
    }

    /// A folder save's file may take longer than the timeout in all while bytes keep arriving.
    func testIdleTimeoutLetsASlowButSteadyTransferFinish() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = SteppedTransportMock(steps: 15, interval: .milliseconds(200), stallAfter: nil)
        let exporter = RemoteOriginalExporter(service: service, directory: dir, timeoutSeconds: 2, idleTimeout: true)
        let started = ContinuousClock.now
        let result = try await exporter.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture")
        XCTAssertGreaterThan(started.duration(to: .now), .seconds(2), "Longer in all than the idle timeout")
        XCTAssertEqual(try Data(contentsOf: result.url).count, 15)
        await exporter.release(result.id)
    }

    /// The SFTP transport ends an ordinary download after three minutes in all, whatever this exporter allows, so
    /// one timed by idleness has to be asked for as a managed download. One with a fixed limit is not.
    func testIdleTimeoutAsksTheTransportForADownloadWithoutAFixedLimit() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let indexed = RemoteEntry(name: "a.txt", path: "/fixture/a.txt", kind: .file, canonicalRoot: "/fixture")
        for (idle, entry, expected) in [(true, entry(), "managed"), (true, indexed, "managed snapshot"),
                                        (false, entry(), "ordinary"), (false, indexed, "ordinary snapshot")] {
            let service = ManagedTransportMock()
            let exporter = RemoteOriginalExporter(service: service, directory: dir, idleTimeout: idle)
            let result = try await exporter.prepare(profile: profile, entry: entry, allowedRoot: "/fixture")
            let calls = await service.calls
            XCTAssertEqual(calls, [expected])
            await exporter.release(result.id)
        }
        // Its idle deadline can end the transfer just before this one does, and must read the same.
        let stalled = RemoteOriginalExporter(service: ManagedTransportMock(failure: .timedOut), directory: dir, idleTimeout: true)
        do { _ = try await stalled.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture"); XCTFail("A stalled transfer finished") }
        catch OriginalFileExportError.timedOut { }
        XCTAssertTrue(children(dir).isEmpty)
    }

    /// Bytes stop arriving: the transfer ends one idle interval after the last, even if the transport never does.
    func testIdleTimeoutEndsAStalledTransfer() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = SteppedTransportMock(steps: 15, interval: .milliseconds(200), stallAfter: 3)
        let exporter = RemoteOriginalExporter(service: service, directory: dir, timeoutSeconds: 2, idleTimeout: true)
        do { _ = try await exporter.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture"); XCTFail("A stalled transfer finished") }
        catch OriginalFileExportError.timedOut { }
        let lastProgress = await service.lastProgress
        let stalled = try XCTUnwrap(lastProgress)
        XCTAssertGreaterThanOrEqual(stalled.duration(to: .now), .seconds(2), "Not before a whole idle interval without bytes")
        XCTAssertTrue(children(dir).isEmpty)
        await service.resume()
    }

    /// Waiting for a borrowed channel to come back isn't stalling: the idle interval starts once the wait ends.
    func testIdleTimeoutLeavesOutAWaitForAChannel() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = SteppedTransportMock(steps: 5, interval: .milliseconds(200), stallAfter: nil, queued: .seconds(3))
        let exporter = RemoteOriginalExporter(service: service, directory: dir, timeoutSeconds: 2, idleTimeout: true)
        let result = try await exporter.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture")
        XCTAssertEqual(try Data(contentsOf: result.url).count, 5)
        await exporter.release(result.id)
    }

    /// The wait doesn't suspend the deadline for good: a transfer that stalls after it still ends.
    func testIdleTimeoutEndsATransferThatStallsAfterWaitingForAChannel() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let service = SteppedTransportMock(steps: 5, interval: .milliseconds(200), stallAfter: 0, queued: .seconds(3))
        let exporter = RemoteOriginalExporter(service: service, directory: dir, timeoutSeconds: 2, idleTimeout: true)
        do { _ = try await exporter.prepare(profile: profile, entry: entry(), allowedRoot: "/fixture"); XCTFail("A stalled transfer finished") }
        catch OriginalFileExportError.timedOut { }
        let queueEnded = await service.queueEnded
        let resumed = try XCTUnwrap(queueEnded)
        XCTAssertGreaterThanOrEqual(resumed.duration(to: .now), .seconds(2), "Not before a whole idle interval after the wait")
        XCTAssertTrue(children(dir).isEmpty)
        await service.resume()
    }
}

/// First waits `queued` for a channel, as a folder save's file does while browsing has back the slot it lent.
/// Then reports one more byte every `interval`, optionally stalling (ignoring cancellation) after `stallAfter` bytes.
/// Also used by OfflineFileTests.
actor SteppedTransportMock: RemoteFileService {
    private let steps: Int, interval: Duration, stallAfter: Int?, queued: Duration?
    private var held: CheckedContinuation<Void, Never>?
    private(set) var lastProgress: ContinuousClock.Instant?
    private(set) var queueEnded: ContinuousClock.Instant?
    init(steps: Int, interval: Duration, stallAfter: Int?, queued: Duration? = nil) {
        self.steps = steps; self.interval = interval; self.stallAfter = stallAfter; self.queued = queued
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        try await downloadFile(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination, limit: limit, progress: { _ in })
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                      progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        if let queued {
            TransferQueueing.observer?(true)
            try? await Task.sleep(for: queued)
            queueEnded = .now
            TransferQueueing.observer?(false)
        }
        for step in 1...steps {
            if step - 1 == stallAfter { await withCheckedContinuation { held = $0 } }
            try? await Task.sleep(for: interval)
            lastProgress = .now
            await progress(.init(receivedBytes: UInt64(step), totalBytes: UInt64(steps)))
        }
        try Data(repeating: 7, count: steps).write(to: destination)
        return .init(name: "stepped.bin", path: path, kind: .file, size: UInt64(steps))
    }
    func resume() { let continuation = held; held = nil; continuation?.resume() }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func disconnect() {}
}

/// Records which kind of download it was asked for.
private actor ManagedTransportMock: RemoteFileService, ResumableManagedDownloading {
    private(set) var calls: [String] = []
    private let failure: RemoteFileError?
    init(failure: RemoteFileError? = nil) { self.failure = failure }
    private func save(_ call: String, _ path: String, to destination: URL) throws -> RemoteEntry {
        calls.append(call)
        if let failure { throw failure }
        try Data([1]).write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: 1)
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        try save("ordinary", path, to: destination)
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                              progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try save("ordinary snapshot", path, to: destination)
    }
    func downloadManagedFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try save("managed", path, to: destination)
    }
    func downloadManagedFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                             resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try save("managed", path, to: destination)
    }
    func downloadManagedSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                                     resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                                     progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try save("managed snapshot", path, to: destination)
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { .init(name: RemotePath.name(of: path), path: path, kind: .directory) }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func disconnect() {}
}

/// Deliberately ignores cancellation when held, to model a late transfer completion.
/// The production service enforces the byte bound while streaming; the second growth
/// mode also proves the exporter's final disk-size validation if a service violates it.
private actor OriginalExportTransportMock: RemoteFileService {
    struct Request: Sendable { let path: String; let root: String; let limit: Int }
    private let bytes: Data
    private let canonicalName: String
    private let resultKind: RemoteEntry.Kind
    private let failure: Error?
    private let enforceLimit: Bool
    private let holdFirstTransfer: Bool
    private var held: CheckedContinuation<Void, Never>?
    private var concurrent = 0
    private(set) var maximumConcurrent = 0
    private(set) var requests: [Request] = []
    init(bytes: Data, canonicalName: String = "canonical.bin", resultKind: RemoteEntry.Kind = .file,
         failure: Error? = nil, enforceLimit: Bool = true, holdFirstTransfer: Bool = false) {
        self.bytes = bytes; self.canonicalName = canonicalName; self.resultKind = resultKind
        self.failure = failure; self.enforceLimit = enforceLimit; self.holdFirstTransfer = holdFirstTransfer
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        requests.append(.init(path: path, root: allowedRoot, limit: limit))
        concurrent += 1; maximumConcurrent = max(maximumConcurrent, concurrent)
        defer { concurrent -= 1 }
        try Data(bytes.prefix(1)).write(to: destination)
        if holdFirstTransfer && requests.count == 1 {
            await withCheckedContinuation { held = $0 }
            // A stale transport recreating a removed output must still be cleaned.
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        if let failure { throw failure }
        if enforceLimit && bytes.count > limit {
            try Data(bytes.prefix(limit)).write(to: destination)
            throw RemoteFileError.tooLarge(limit)
        }
        try bytes.write(to: destination)
        return .init(name: canonicalName, path: "/fixture/" + canonicalName, kind: resultKind)
    }
    func resume() { let continuation = held; held = nil; continuation?.resume() }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func disconnect() {}
}
