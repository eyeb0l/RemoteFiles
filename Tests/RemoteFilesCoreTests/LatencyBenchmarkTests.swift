import XCTest
import Foundation
import NIOSSH
@testable import RemoteFilesCore

/// Opt-in timings for `scripts/benchmark-latency.sh`, which runs them through a delaying proxy.
/// Each line reports the median and fastest of the configured runs in milliseconds.
final class LatencyBenchmarkTests: XCTestCase {
    func testRoundTripSensitiveOperations() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["REMOTEFILES_BENCHMARK"] == "1", let dir = env["REMOTEFILES_SFTP_FIXTURE"],
              let port = Int(env["REMOTEFILES_SFTP_PORT"] ?? ""), let user = env["REMOTEFILES_SFTP_USER"] else {
            throw XCTSkip("Benchmark is opt-in")
        }
        let label = env["REMOTEFILES_BENCHMARK_LABEL"] ?? "unlabelled"
        let runs = Int(env["REMOTEFILES_BENCHMARK_RUNS"] ?? "") ?? 5
        let folder = URL(fileURLWithPath: dir).appendingPathComponent(UUID().uuidString)
        let identity = IdentityStore(secretStore: BenchmarkSecrets())
        let metadata = try MetadataStore(fileURL: folder.appendingPathComponent("metadata.json"))
        let trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
        let key = try await identity.generate(name: "Benchmark")
        let keys = try FileHandle(forWritingTo: URL(fileURLWithPath: dir + "/authorized_keys"))
        try keys.seekToEnd(); try keys.write(contentsOf: Data((key.publicKey + "\n").utf8)); try keys.close()
        let files = dir + "/files"
        let profile = ConnectionProfile(name: "Benchmark", host: "127.0.0.1", port: port, username: user,
                                        identityID: key.id, startingDirectory: files)
        var value = AppMetadata(); value.identities = [key]; value.connections = [profile]
        try await metadata.save(value)
        let hostKey = try String(contentsOfFile: dir + "/host.pub", encoding: .utf8)
        try await trust.trustUnknown(endpoint: HostEndpoint(host: "127.0.0.1", port: port),
                                     key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: hostKey)))
        func service() -> SFTPRemoteFileService {
            SFTPRemoteFileService(identityStore: identity, trustStore: trust, metadataStore: metadata, timeoutSeconds: 60)
        }
        if env["REMOTEFILES_BENCHMARK_DOWNLOADS"] == "1" {
            let browser = service()
            addTeardownBlock { await browser.disconnect() }
            let tree = files + "/" + UUID().uuidString
            try FileManager.default.createDirectory(atPath: tree, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(atPath: tree) }
            for i in 0..<20 {
                try Data(repeating: UInt8(i), count: 8_192 + i).write(to: URL(fileURLWithPath: tree + "/\(i).bin"))
            }
            _ = try await browser.listDirectory(profile: profile, path: tree)
            for run in 0..<runs {
                for reuse in run.isMultiple(of: 2) ? [false, true] : [true, false] {
                    let first = service(), second = reuse ? first : service()
                    try await Self.measureDownloads(tree: tree, label: label, profile: profile, browser: browser,
                                                    first: first, second: second)
                }
            }
            return
        }
        var lines: [String] = []
        func measure(_ name: String, _ body: () async throws -> Void) async throws {
            var samples: [Double] = []
            for _ in 0..<runs {
                let start = ContinuousClock.now
                try await body()
                let elapsed = ContinuousClock.now - start
                samples.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000)
            }
            samples.sort()
            lines.append(String(format: "BENCH %@ | %@ | median %.0f ms | fastest %.0f ms", label, name, samples[samples.count / 2], samples[0]))
        }

        try await measure("connect + list folder (cold)") {
            let cold = service()
            _ = try await cold.listDirectory(profile: profile, path: files)
            await cold.disconnect()
        }
        let warm = service()
        addTeardownBlock { await warm.disconnect() }
        _ = try await warm.listDirectory(profile: profile, path: files)
        try await measure("list folder") { _ = try await warm.listDirectory(profile: profile, path: files) }
        try await measure("list 1,000 entries") { _ = try await warm.listDirectory(profile: profile, path: files + "/thousand") }
        try await measure("resolve symlink") { _ = try await warm.resolveEntry(profile: profile, path: files + "/report-link.md") }
        try await measure("resolve document link") {
            _ = try await warm.resolveDocumentLink(profile: profile, documentPath: files + "/large-report.md", reference: "report.md")
        }
        try await measure("read 50 B file") { _ = try await warm.readFile(profile: profile, path: files + "/report.md", limit: 2_097_152) }
        try await measure("read 173 KB report") { _ = try await warm.readFile(profile: profile, path: files + "/large-report.md", limit: 2_097_152) }
        guard case .contents(_, let version?) = try await warm.readFileIfChanged(
            profile: profile, path: files + "/large-report.md", allowedRoot: nil, limit: 2_097_152, since: nil) else { return XCTFail() }
        try await measure("reopen unchanged 173 KB report") {
            _ = try await warm.readFileIfChanged(profile: profile, path: files + "/large-report.md", allowedRoot: nil, limit: 2_097_152, since: version)
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try await measure("download 3 MiB file") {
            _ = try await warm.downloadFile(profile: profile, path: files + "/oversized.txt", allowedRoot: files, destination: temp, limit: 4 * 1024 * 1024)
        }
        // Uploads: each goes to a new name in a folder of this run's own, under its partial name first.
        let uploads = files + "/benchmark-uploads-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: uploads, withIntermediateDirectories: false)
        let sources = FileManager.default.temporaryDirectory.appendingPathComponent("benchmark-sources-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: uploads); try? FileManager.default.removeItem(at: sources) }
        let small = sources.appendingPathComponent("small"), large = sources.appendingPathComponent("large")
        try Data(repeating: 0x41, count: 50).write(to: small)
        try Data((0..<3 * 1024 * 1024).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: large)
        func upload(_ source: any TransferSource, over transport: any RemoteFileUploading) async throws {
            _ = try await transport.uploadFile(profile: profile,
                request: .init(directory: uploads, name: UUID().uuidString + ".bin", conflict: .fail,
                               partialName: UploadRequest.partialName(for: UUID()), limit: 64 * 1024 * 1024),
                source: source, started: { _, _ in }, progress: { _ in })
        }
        try await measure("upload 50 B file") { try await upload(LocalFileTransferSource(url: small), over: warm) }
        try await measure("upload 3 MiB file") { try await upload(LocalFileTransferSource(url: large), over: warm) }
        // As the transfer queue sends a batch: every file after the first finds the channel open.
        let batch = SnapshotTransferBatch()
        func queued(_ source: any TransferSource) async throws {
            _ = try await warm.uploadFile(profile: profile,
                request: .init(directory: uploads, name: UUID().uuidString + ".bin", conflict: .fail,
                               partialName: UploadRequest.partialName(for: UUID()), limit: 64 * 1024 * 1024),
                source: source, batch: batch, started: { _, _ in }, progress: { _ in })
        }
        try await queued(LocalFileTransferSource(url: small))
        try await measure("upload 50 B file, queued") { try await queued(LocalFileTransferSource(url: small)) }
        try await measure("upload 3 MiB file, queued") { try await queued(LocalFileTransferSource(url: large)) }
        await warm.endSnapshotBatch(batch)
        // A copy reads over one connection while it writes over another, as between two servers.
        let reader = service()
        addTeardownBlock { await reader.disconnect() }
        _ = try await reader.listDirectory(profile: profile, path: files)
        try await measure("copy 3 MiB file between connections") {
            try await upload(RemoteFileTransferSource(service: reader, profile: profile, path: files + "/oversized.txt", canonicalRoot: files), over: warm)
        }
        // As the queue copies a batch: one channel on each server, already open after the first file.
        let reads = SnapshotTransferBatch(), writes = SnapshotTransferBatch()
        func queuedCopy() async throws {
            var source = RemoteFileTransferSource(service: reader, profile: profile, path: files + "/oversized.txt", canonicalRoot: files)
            source.batch = reads
            _ = try await warm.uploadFile(profile: profile,
                request: .init(directory: uploads, name: UUID().uuidString + ".bin", conflict: .fail,
                               partialName: UploadRequest.partialName(for: UUID()), limit: 64 * 1024 * 1024),
                source: source, batch: writes, started: { _, _ in }, progress: { _ in })
        }
        try await queuedCopy()
        try await measure("copy 3 MiB file between connections, queued") { try await queuedCopy() }
        await reader.endSnapshotBatch(reads); await warm.endSnapshotBatch(writes)

        // Saving an edit, renaming, moving and deleting. What each run needs is made on the fixture's own
        // disk beforehand, outside the timing.
        let managed = files + "/benchmark-managed-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: managed, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: managed) }
        func prepared(_ name: String, setUp: () throws -> Void, _ body: () async throws -> Void) async throws {
            var samples: [Double] = []
            for _ in 0..<runs {
                try setUp()
                let start = ContinuousClock.now
                try await body()
                let elapsed = ContinuousClock.now - start
                samples.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000)
            }
            samples.sort()
            lines.append(String(format: "BENCH %@ | %@ | median %.0f ms | fastest %.0f ms", label, name, samples[samples.count / 2], samples[0]))
        }
        // The fixture's umask makes new files private. A file others can read is the common case and is
        // saved without waiting for its hidden copy's mode; a private one waits one round trip for it.
        for (name, size, mode) in [("save 2 KB edit", 2_000, 0o644), ("save 200 KB edit", 200_000, 0o644),
                                   ("save 2 MiB edit", 2 * 1024 * 1024, 0o644), ("save 2 KB edit to a file only its owner can read", 2_000, 0o600)] {
            let path = managed + "/edited-\(size)-\(mode).md"
            try Data(repeating: 0x61, count: size).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
            guard case .contents(_, var expected?) = try await warm.readFileIfChanged(
                profile: profile, path: path, allowedRoot: nil, limit: 4 * 1024 * 1024, since: nil) else { return XCTFail() }
            var round = UInt8(0)
            try await measure(name) {
                round &+= 1
                let saved = try await warm.saveFile(profile: profile, path: path, contents: Data(repeating: 0x62 &+ round % 20, count: size),
                                                    expecting: .version(expected), limit: 4 * 1024 * 1024)
                expected = try XCTUnwrap(saved.version)
            }
        }
        var renames = 0
        try Data("x".utf8).write(to: URL(fileURLWithPath: managed + "/renamed-0"))
        try await measure("rename a file") {
            let results = try await warm.moveItems(profile: profile, moves: [
                RemoteMove(source: managed + "/renamed-\(renames)", directory: managed, name: "renamed-\(renames + 1)")])
            XCTAssertEqual(results, [.moved(path: managed + "/renamed-\(renames + 1)")])
            renames += 1
        }
        var batchNumber = 0
        try await prepared("move 200 files to another folder", setUp: {
            batchNumber += 1
            try FileManager.default.createDirectory(atPath: managed + "/from-\(batchNumber)", withIntermediateDirectories: false)
            try FileManager.default.createDirectory(atPath: managed + "/to-\(batchNumber)", withIntermediateDirectories: false)
            for index in 0..<200 { FileManager.default.createFile(atPath: managed + "/from-\(batchNumber)/f\(index)", contents: nil) }
        }) {
            let moves = (0..<200).map { RemoteMove(source: managed + "/from-\(batchNumber)/f\($0)", directory: managed + "/to-\(batchNumber)", name: "f\($0)") }
            let results = try await warm.moveItems(profile: profile, moves: moves)
            XCTAssertEqual(results.count, 200)
        }
        try await prepared("move 200 files over older copies, replacing them", setUp: {
            batchNumber += 1
            for side in ["from", "to"] {
                try FileManager.default.createDirectory(atPath: managed + "/\(side)-\(batchNumber)", withIntermediateDirectories: false)
                for index in 0..<200 { FileManager.default.createFile(atPath: managed + "/\(side)-\(batchNumber)/f\(index)", contents: nil) }
            }
        }) {
            let moves = (0..<200).map {
                RemoteMove(source: managed + "/from-\(batchNumber)/f\($0)", directory: managed + "/to-\(batchNumber)", name: "f\($0)", conflict: .replace)
            }
            let results = try await warm.moveItems(profile: profile, moves: moves)
            XCTAssertEqual(results, (0..<200).map { .moved(path: managed + "/to-\(batchNumber)/f\($0)") })
        }
        func deleting(_ name: String, items: Int, make: @escaping (String) throws -> Void) async throws {
            let tree = managed + "/tree"
            try await prepared(name, setUp: { try make(tree) }) {
                let outcome = try await warm.deleteItems(profile: profile, items: [.init(path: tree, kind: .directory)]) { _ in }
                XCTAssertEqual(outcome, RemoteDeleteOutcome(removed: items))
            }
        }
        try await deleting("delete a folder of 2,000 files", items: 2_001) { tree in
            try FileManager.default.createDirectory(atPath: tree, withIntermediateDirectories: false)
            for index in 0..<2_000 { FileManager.default.createFile(atPath: tree + "/f\(index)", contents: nil) }
        }
        try await deleting("delete 200 folders of 10 files", items: 2_201) { tree in
            for folder in 0..<200 {
                try FileManager.default.createDirectory(atPath: tree + "/d\(folder)", withIntermediateDirectories: true)
                for index in 0..<10 { FileManager.default.createFile(atPath: tree + "/d\(folder)/f\(index)", contents: nil) }
            }
        }
        try await deleting("delete a tree 6 deep of 1,365 folders and 4,096 files", items: 5_461) { tree in
            // Four folders in each folder, five levels down, and four files in each of the 1,024 at the bottom.
            func fill(_ folder: String, depth: Int) throws {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
                for index in 0..<4 {
                    if depth == 5 { FileManager.default.createFile(atPath: folder + "/f\(index)", contents: nil) }
                    else { try fill(folder + "/d\(index)", depth: depth + 1) }
                }
            }
            try fill(tree, depth: 0)
        }
        print(lines.joined(separator: "\n"))
    }

    /// Alternating two transports forces each adjacent job to close its connection. Using
    /// one lets the queue reuse it. Both cases exercise the production manager and check
    /// every byte. The independent, warm listing measures transport time, excluding UI.
    @MainActor private static func measureDownloads(tree: String, label: String, profile: ConnectionProfile,
                                                    browser: SFTPRemoteFileService, first: SFTPRemoteFileService,
                                                    second: SFTPRemoteFileService) async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        let manager = try DownloadManager(directory: local)
        let start = ContinuousClock.now
        var ids = [UUID]()
        for i in 0..<20 {
            let entry = RemoteEntry(name: "\(i).bin", path: tree + "/\(i).bin", kind: .file)
            ids.append(try manager.enqueue(profile: profile, entry: entry, service: i.isMultiple(of: 2) ? first : second))
        }
        let browsing = Task {
            var samples: [Double] = []
            while manager.activeID != nil, !Task.isCancelled {
                let before = ContinuousClock.now
                let folder = try await browser.listDirectory(profile: profile, path: tree)
                samples.append((ContinuousClock.now - before) / .milliseconds(1))
                XCTAssertEqual(folder.entries.count, 20)
            }
            return samples.sorted()
        }
        defer { browsing.cancel() }
        while manager.activeID != nil, ContinuousClock.now - start < .seconds(240) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let elapsed = (ContinuousClock.now - start) / .milliseconds(1)
        guard manager.activeID == nil else {
            await manager.interrupt(reason: "Benchmark deadline")
            return XCTFail("The queue did not drain")
        }
        let samples = try await browsing.value
        for (i, id) in ids.enumerated() {
            XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), Data(repeating: UInt8(i), count: 8_192 + i))
        }
        var connections = await first.metrics().connections
        if second !== first { connections += await second.metrics().connections }
        XCTAssertEqual(connections, first === second ? 1 : 20)
        guard !samples.isEmpty else { return XCTFail("No concurrent listings") }
        let p95 = samples[Int(ceil(Double(samples.count) * 0.95)) - 1]
        print(String(format: "BENCH %@ | 20 downloads | %d connections | %.0f ms | %d listings | p95 %.1f ms",
                     label, connections, elapsed, samples.count, p95))
    }
}

private final class BenchmarkSecrets: IdentitySecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [String: Data] = [:]
    func save(_ value: Data, reference: String) throws { lock.lock(); defer { lock.unlock() }; data[reference] = value }
    func load(reference: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let value = data[reference] else { throw IdentityError.missingSecret }
        return value
    }
    func delete(reference: String) throws { lock.lock(); defer { lock.unlock() }; data.removeValue(forKey: reference) }
}
