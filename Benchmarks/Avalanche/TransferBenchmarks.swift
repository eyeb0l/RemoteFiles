#if os(macOS) && REMOTEFILES_SFTP_BENCHMARK
import Citadel
import Foundation
import NIOSSH
import XCTest
@testable import RemoteFilesCore

/// One measured operation per process, launched by scripts/benchmark_avalanche.py.
/// The fixture, generated key and exact server host key all belong to this invocation.
final class TransferBenchmarks: XCTestCase {
    struct Request: Decodable {
        let mode: String
        let count: Int
        let warm: Bool
        let browse: Bool
        let idleBrowser: Bool
        let observe: Bool
        let width: Int?
        let credit: Int?
    }

    private final class Secrets: IdentitySecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: Data] = [:]
        func save(_ data: Data, reference: String) { lock.withLock { storage[reference] = data } }
        func load(reference: String) throws -> Data {
            guard let value = lock.withLock({ storage[reference] }) else { throw IdentityError.missingSecret }
            return value
        }
        func delete(reference: String) { lock.withLock { storage[reference] = nil } }
    }

    struct Setup {
        let request: Request
        let source: URL
        let output: URL
        let work: URL
        let profile: ConnectionProfile
        let destination: ConnectionProfile
        let service: MultiHostFileService
        let browser: MultiHostFileService
        let competitor: MultiHostFileService

        init() async throws {
            let env = ProcessInfo.processInfo.environment
            guard env["REMOTEFILES_AVALANCHE"] == "1",
                  let root = env["REMOTEFILES_SFTP_FIXTURE"], root.hasPrefix("/private/tmp/remotefiles-openssh."),
                  let user = env["REMOTEFILES_SFTP_USER"], let port = Int(env["REMOTEFILES_SFTP_PORT"] ?? "") else {
                throw XCTSkip("Use scripts/benchmark_avalanche.py with the isolated OpenSSH launcher.")
            }
            let base = URL(fileURLWithPath: root, isDirectory: true)
            let tree = base.appendingPathComponent("files/avalanche")
            source = tree.appendingPathComponent("source")
            output = tree.appendingPathComponent("output")
            work = base.appendingPathComponent("client")
            request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: base.appendingPathComponent("request.json")))
            let identity = IdentityStore(secretStore: Secrets())
            let key = try await identity.importKey(name: "Avalanche", openSSH: String(contentsOf: base.appendingPathComponent("plain"), encoding: .utf8))
            let metadata = try MetadataStore(fileURL: work.appendingPathComponent("metadata.json"))
            let trust = try HostTrustStore(fileURL: work.appendingPathComponent("trust.json"))
            let hostKey = try String(contentsOf: base.appendingPathComponent("host.pub"), encoding: .utf8)
            let endpoint = HostEndpoint(host: "127.0.0.1", port: port)
            try await trust.trustUnknown(endpoint: endpoint, key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: hostKey)))
            profile = ConnectionProfile(name: "Fixture", host: "127.0.0.1", port: port, username: user, identityID: key.id,
                                        startingDirectory: tree.path)
            var second = profile
            if request.mode == "cross" { second.id = UUID(); second.name = "Other connection" }
            destination = second
            var saved = AppMetadata()
            saved.connections = second.id == profile.id ? [profile] : [profile, second]
            saved.identities = [key]
            try await metadata.save(saved)
            func transport() -> MultiHostFileService {
                MultiHostFileService {
                    SFTPRemoteFileService(identityStore: identity, trustStore: trust, metadataStore: metadata)
                }
            }
            browser = transport()
            competitor = transport()
            service = transport()
        }

        var empty: String { source.deletingLastPathComponent().appendingPathComponent("empty").path }
        var browsePath: String { source.deletingLastPathComponent().appendingPathComponent("browse").path }
        var queue: URL { work.appendingPathComponent("queue") }

        func entries() async throws -> [RemoteEntry] {
            let listing = try await browser.listDirectory(profile: profile, path: source.path)
            try require(listing.path.utf8.elementsEqual(source.path.utf8) && listing.entries.count == request.count
                        && listing.entries.allSatisfy { $0.kind == .file }, "Unexpected selection")
            return listing.entries.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
        }

        func warmConnections() async throws {
            if request.warm {
                _ = try await service.listDirectory(profile: profile, path: empty)
                if destination.id != profile.id { _ = try await service.listDirectory(profile: destination, path: empty) }
                if ["download", "copy", "cross"].contains(request.mode) {
                    _ = try await browser.listDirectory(profile: profile, path: empty)
                }
            }
            if request.browse || request.idleBrowser {
                _ = try await competitor.listDirectory(profile: profile, path: browsePath)
            }
        }
    }

    @MainActor func testOperation() async throws {
        let setup = try await Setup()
        addTeardownBlock { await setup.competitor.disconnect(); await setup.browser.disconnect(); await setup.service.disconnect() }
        SFTPRequestMetrics.start()
        try await setup.warmConnections()
        let request = setup.request
        let selection = request.mode == "selection" ? try await setup.entries() : nil
        try await drainListings()
        _ = SFTPRequestMetrics.stop()
        let sourceTransport = setup.service.host(setup.profile)
        let original = await sourceTransport.metrics()
        let probe = MainActorProbe()
        // The parent takes the initial proxy snapshot after any warm-up, outside the interval.
        FileHandle.standardOutput.write(Data("AVALANCHE READY\n".utf8))
        try require(readLine() == "GO", "The benchmark runner did not start this sample")
        let captureStart = ContinuousClock.now
        if request.observe { SFTPRequestMetrics.start(); QueuePersistenceMetrics.start() }
        let initial = ProcessSample()
        let time = Timeline()
        probe.start()
        let stop = BrowseStop()
        let browsing = request.browse ? concurrentBrowsing(setup, stop: stop) : nil
        defer { browsing?.cancel() }
        let check: () throws -> Void
        switch request.mode {
        case "selection", "download":
            check = try await download(setup, time, selection: selection)
        case "upload", "copy", "cross":
            check = try await send(setup, time)
        case "walk":
            settings = ["width": request.width ?? OfflineFolderDownload.concurrentFiles, "credit": OfflineFolderDownload.overlapPool]
            check = try await walk(setup, time)
        case "pipeget", "pipeput":
            settings = ["width": request.width ?? 16, "credit": request.credit ?? (1 << 20)]
            check = try await pipeline(setup, time)
        default:
            throw Failure("Unknown operation")
        }
        time.mark("wallMS")
        let probeResults = probe.stop()
        let final = ProcessSample()
        // Finish an in-flight listing. Cancelling abandons pending READDIR replies on
        // the separate browsing channel and would invalidate the request accounting.
        stop.finish()
        let browseSamples = try await browsing?.value
        if request.observe { try await drainListings() }
        let requests = request.observe ? SFTPRequestMetrics.stop() : nil
        let captureMS = (ContinuousClock.now - captureStart) / .milliseconds(1)
        let persistence = request.observe ? QueuePersistenceMetrics.stop() : nil
        try require((requests?.outstanding ?? 0) == 0 && (persistence?.downloads.inFlight ?? 0) == 0
                    && (persistence?.transfers.inFlight ?? 0) == 0, "SFTP or persisted queue did not drain")
        FileHandle.standardOutput.write(Data("AVALANCHE SETTLED\n".utf8))
        try require(readLine() == "CHECK", "The relay did not capture the sample")
        let transport = await sourceTransport.metrics()
        let verify = ContinuousClock.now
        try check()
        var times = time.snapshot()
        times["stateCheckMS"] = (ContinuousClock.now - verify) / .milliseconds(1)
        if request.observe { times["requestCaptureMS"] = captureMS }
        times["sourceConnections"] = Double(transport.connections - original.connections)
        times["sourceChannels"] = Double(transport.sftpChannels - original.sftpChannels)
        if transport.lastBatchPeakFiles > 0 {
            times["lastBatchPeakFiles"] = Double(transport.lastBatchPeakFiles)
            times["lastBatchPeakReadBytes"] = Double(transport.lastBatchPeakBytes)
        }
        if transport.connections > original.connections {
            times["lastSourceConnectMS"] = transport.lastConnectionSeconds * 1_000
        }
        let result = AvalancheResult(settings: settings, times: times,
            resources: final.changes(since: initial).merging(probeResults) { a, _ in a },
            requests: requests, persistence: persistence, browseMS: browseSamples?.finished ?? [],
            trailingBrowseMS: browseSamples?.trailing)
        try JSONEncoder().encode(result).write(to: setup.work.appendingPathComponent("result.json"), options: .atomic)
    }

    @MainActor private var settings: [String: Int] = [:]

    // Foreground directory reads deliberately defer CLOSE. Allow those replies to
    // settle on the live browser channel on each side of the measured interval.
    private func drainListings() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let snapshot = SFTPRequestMetrics.snapshot()
            func successes(_ name: String) -> Int {
                guard let op = snapshot.operations[name] else { return 0 }
                return op.count - op.failed
            }
            try require((snapshot.operations["CLOSE"]?.failed ?? 0) == 0, "SFTP handle close failed")
            if snapshot.outstanding == 0 && successes("OPEN") + successes("OPENDIR") == successes("CLOSE") { return }
            try require(.now < deadline, "Timed out waiting for deferred SFTP replies")
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private final class BrowseStop: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        var stopped: Bool { lock.withLock { finished } }
        func finish() { lock.withLock { finished = true } }
    }

    private struct BrowseResults {
        var finished: [Double] = []
        var trailing: Double?
    }
    private func concurrentBrowsing(_ setup: Setup, stop: BrowseStop) -> Task<BrowseResults, Error> {
        Task {
            var samples = BrowseResults()
            while !Task.isCancelled && !stop.stopped {
                let started = ContinuousClock.now
                do {
                    let folder = try await setup.competitor.listDirectory(profile: setup.profile, path: setup.browsePath)
                    try require(folder.entries.count == 100, "Incomplete competing listing")
                    let elapsed = (ContinuousClock.now - started) / .milliseconds(1)
                    if stop.stopped || Task.isCancelled { samples.trailing = elapsed; break }
                    samples.finished.append(elapsed)
                    try await Task.sleep(for: .milliseconds(20))
                } catch is CancellationError where Task.isCancelled { break }
                catch { throw Failure("Concurrent browse failed after \(samples.finished.count) completed listings: \(error)") }
            }
            return samples
        }
    }

    @MainActor private func download(_ setup: Setup, _ time: Timeline, selection: [RemoteEntry]?) async throws -> () throws -> Void {
        let entries: [RemoteEntry]
        if let selection { entries = selection } else { entries = try await setup.entries() }
        time.mark("discoveredMS")
        let manager = try DownloadManager(service: setup.service, directory: setup.queue)
        let oldWidth = DownloadManager.filesAtOnce, oldCredit = DownloadManager.bytesAtOnce
        defer { DownloadManager.filesAtOnce = oldWidth; DownloadManager.bytesAtOnce = oldCredit }
        if let width = setup.request.width { DownloadManager.filesAtOnce = width }
        if let credit = setup.request.credit { DownloadManager.bytesAtOnce = credit }
        if setup.request.width != nil { manager.useFixedWindow() }
        settings = ["width": DownloadManager.filesAtOnce, "credit": DownloadManager.bytesAtOnce,
                    "adaptive": manager.adaptiveForBenchmark ? 1 : 0]
        var first = false
        manager.didChange = { [weak manager] in
            guard let manager else { return }
            time.published(active: manager.activeIDs.count)
            if !first, manager.items.contains(where: { $0.state == .completed }) { first = true; time.completed() }
        }
        time.mark("preparedMS")
        let ids = try manager.admitForBenchmark(entries, profile: setup.profile)
        time.mark("enqueuedMS")
        while manager.hasPendingDownloads { try await Task.sleep(for: .milliseconds(1)) }
        time.completed()
        while manager.activeID != nil { try await Task.sleep(for: .milliseconds(1)) }
        return {
            try require(manager.persistenceError == nil && manager.items.count == entries.count && manager.items.allSatisfy { $0.state == .completed },
                        manager.items.first { $0.state != .completed }?.message ?? "Incomplete download queue")
            let saved = try JSONDecoder().decode(SavedQueue<ManagedDownload>.self, from: Data(contentsOf: setup.queue.appendingPathComponent("downloads.json")))
            try require(saved.items.map(\.id) == ids && saved.items.allSatisfy { $0.state == .completed }, "Missing saved downloads")
            for (item, entry) in zip(saved.items, entries) {
                let file = try manager.completedURL(item.id)
                let source = entry.selectedForTransfer
                try require(item.path.utf8.elementsEqual(source.path.utf8) && item.filename.utf8.elementsEqual(entry.name.utf8)
                    && item.canonicalRoot.map(RemotePathKey.init) == source.canonicalRoot.map(RemotePathKey.init)
                    && item.profile == setup.profile && item.expectedBytes == entry.size && item.receivedBytes == entry.size
                    && item.message == nil && item.partialVersion == nil, "Wrong persisted download")
                let length = try LocalFileTransferSource.version(of: file).size
                try require(length == item.receivedBytes, "Unrecoverable download")
            }
        }
    }

    @MainActor private func send(_ setup: Setup, _ time: Timeline) async throws -> () throws -> Void {
        let manager = try TransferManager(directory: setup.queue)
        settings = TransferManager.settingsForBenchmark
        manager.didChange = { [weak manager] in
            guard let manager else { return }
            time.published(active: manager.activeRowsForBenchmark)
        }
        if setup.request.mode == "upload" {
            let incoming = setup.queue.appendingPathComponent(TransferManager.incomingFolderName)
            let files = try await Task.detached {
                let fm = FileManager.default
                let urls = try fm.contentsOfDirectory(at: setup.source, includingPropertiesForKeys: nil)
                time.mark("discoveredMS")
                try fm.createDirectory(at: incoming, withIntermediateDirectories: false)
                return try urls.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }.map { url in
                    let target = incoming.appendingPathComponent(url.lastPathComponent)
                    try fm.copyItem(at: url, to: target)
                    return target
                }
            }.value
            time.mark("preparedMS")
            for file in files {
                _ = try await manager.enqueueUpload(consuming: file, named: file.lastPathComponent, to: setup.destination,
                    directory: setup.output.path, service: setup.service, onCompletion: { _ in time.completed() })
            }
        } else {
            let entries = try await setup.entries()
            time.mark("discoveredMS")
            var failure: Error?
            time.mark("preparedMS")
            manager.savingOnce {
                do {
                    for entry in entries {
                        try manager.enqueueCopy(of: entry.selectedForTransfer, from: setup.profile, to: setup.destination,
                            directory: setup.output.path, service: setup.service, onCompletion: { _ in time.completed() })
                    }
                } catch { failure = error }
            }
            if let failure { throw failure }
        }
        time.mark("enqueuedMS")
        while manager.activeID != nil || manager.hasPendingTransfers { try await Task.sleep(for: .milliseconds(1)) }
        return {
            try require(manager.items.count == setup.request.count && manager.persistenceError == nil && manager.items.allSatisfy { $0.state == .completed },
                        manager.items.first { $0.state != .completed }?.message ?? "Incomplete transfer queue")
            let saved = try TransferManager.files(in: setup.queue).open()
            try require(saved.items == manager.items, "Saved transfer queue diverged")
            for item in saved.items {
                let length = try LocalFileTransferSource.version(of: setup.source.appendingPathComponent(item.filename)).size
                try require(item.sentBytes == length && item.expectedBytes == length && item.partialVersion == nil
                    && item.message == nil && item.destination == setup.destination, "Wrong persisted transfer")
            }
            let allowed = [TransferManager.listName, TransferManager.incomingFolderName]
            let names = try FileManager.default.contentsOfDirectory(atPath: setup.queue.path)
            try require(names.allSatisfy(allowed.contains), "Unexpected staged transfer or fallback file")
            if names.contains(TransferManager.incomingFolderName) {
                let path = setup.queue.appendingPathComponent(TransferManager.incomingFolderName).path
                let remaining = try FileManager.default.contentsOfDirectory(atPath: path)
                try require(remaining.isEmpty, "Leftover upload staging files")
            }
        }
    }

    // The existing folder worker can be measured outside the library's 100-file cap.
    // Its traversal, byte, depth, directory and duration limits remain in force.
    private func walk(_ setup: Setup, _ time: Timeline) async throws -> () throws -> Void {
        let previous = OfflineFolderDownload.concurrentFiles
        if let width = setup.request.width { OfflineFolderDownload.concurrentFiles = width }
        defer { OfflineFolderDownload.concurrentFiles = previous }
        let worker = OfflineFolderDownload(directory: setup.queue, profile: setup.profile, path: setup.source.path,
            includeHidden: true, service: setup.service, oldFiles: [], fileLimit: OfflineFileStore.maximumFileBytes,
            byteLimit: OfflineFileStore.maximumStoredBytes, countLimit: setup.request.count, limits: .init()) { progress in
                if progress.files > 0 { time.completed() }
            }
        let prepared: PreparedOfflineFolder
        do { prepared = try await worker.prepare() } catch { await worker.cancelAndDrain(); throw error }
        return {
            try require(prepared.files.count == setup.request.count && prepared.skippedLinks == 0 &&
                        prepared.skippedNames == 0 && prepared.skippedOtherEntries == 0, "The walk skipped entries")
            let output = setup.work.appendingPathComponent("walk.json")
            let paths = prepared.files.map { [$0.path, $0.blobID.uuidString] }
            try JSONEncoder().encode(["paths": paths, "directories": [prepared.directories]]).write(to: output)
        }
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(message) }
}
#endif
