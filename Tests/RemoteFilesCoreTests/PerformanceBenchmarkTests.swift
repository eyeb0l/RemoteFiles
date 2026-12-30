import XCTest
import Foundation
import NIOSSH
@testable import RemoteFilesCore
@testable import RemoteFilesUI
#if os(iOS)
import SwiftUI
import UIKit
#endif

/// The same numbered MiB blocks on disk and on read-back, without retaining two 64 MiB
/// buffers in the process whose heap the benchmark measures.
private struct BenchmarkPayload {
    let megabytes: Int
    private let template = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 11) })
    var count: Int { megabytes * template.count }

    private func number(_ bytes: inout Data, _ index: Int) {
        bytes[0] = UInt8(truncatingIfNeeded: index)
        bytes[1] = UInt8(truncatingIfNeeded: index >> 8)
    }

    func write(to url: URL) throws {
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var block = template
        for index in 0..<megabytes {
            number(&block, index)
            try handle.write(contentsOf: block)
        }
    }

    func matches(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var expected = template
        for index in 0..<megabytes {
            number(&expected, index)
            let matches = try autoreleasepool { try handle.read(upToCount: expected.count) == expected }
            guard matches else { return false }
        }
        return try handle.read(upToCount: 1) == nil
    }
}

/// Measurements for `scripts/benchmark_performance.py`, which supplies a generated tree, a delaying
/// proxy and an optimized build. Each scenario prints one `BENCHJSON` line of raw samples; the script
/// keeps them and compares runs. Nothing here asserts a timing, so shared machines can't fail it.
/// Without `REMOTEFILES_PERFORMANCE_BENCHMARK=1` each method runs once at its smallest size, so CI keeps
/// the harness working in moments. See docs/PERFORMANCE.md.
final class PerformanceBenchmarkTests: XCTestCase {
    /// Reads a TCP stream to its end and returns its length: the link's speed with nothing above TCP.
    private static func readAll(host: String, port: Int, receiveBuffer: Int32? = nil) throws -> Int {
        var hints = addrinfo(); hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &found) == 0, let info = found else { throw POSIXError(.EHOSTUNREACH) }
        defer { freeaddrinfo(info) }
        // A sender that serves one connection at a time, such as a loop of `nc -l`, refuses briefly between them.
        var socket: Int32 = -1
        for attempt in 0..<100 {
            socket = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard socket >= 0 else { throw POSIXError(.EIO) }
            if var size = receiveBuffer {
                guard setsockopt(socket, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size)) == 0 else { close(socket); throw POSIXError(.EINVAL) }
            }
            if connect(socket, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 { break }
            let failure = errno
            close(socket); socket = -1
            guard failure == ECONNREFUSED, attempt < 99 else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .ECONNREFUSED) }
            usleep(10_000)
        }
        defer { close(socket) }
        var buffer = [UInt8](repeating: 0, count: 1 << 16), total = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { read(socket, $0.baseAddress, $0.count) }
            if count == 0 { return total }
            if count < 0 {
                // A reset sender must fail the sample, not record a short one as complete.
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            total += count
        }
    }

    /// Writes `count` bytes to a TCP sink and waits for it to close, which it does once it has read them all:
    /// the link's speed in the other direction, with nothing above TCP.
    private static func writeAll(host: String, port: Int, count: Int) throws -> Int {
        var hints = addrinfo(); hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &found) == 0, let info = found else { throw POSIXError(.EHOSTUNREACH) }
        defer { freeaddrinfo(info) }
        let socket = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        guard socket >= 0 else { throw POSIXError(.EIO) }
        defer { close(socket) }
        guard connect(socket, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED) }
        var buffer = [UInt8](repeating: 0, count: 1 << 16), sent = 0
        for index in buffer.indices { buffer[index] = UInt8(truncatingIfNeeded: (index &* 2_654_435_761) >> 11) }
        while sent < count {
            let wrote = buffer.withUnsafeBytes { write(socket, $0.baseAddress, min($0.count, count - sent)) }
            if wrote < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            sent += wrote
        }
        // Written is not delivered: the sink closes only after it has read to this end of the stream.
        shutdown(socket, SHUT_WR)
        while true {
            let read = buffer.withUnsafeMutableBytes { Darwin.read(socket, $0.baseAddress, $0.count) }
            if read == 0 { return sent }
            if read < 0, errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    private var environment: [String: String] { ProcessInfo.processInfo.environment }
    private var measuring: Bool { environment["REMOTEFILES_PERFORMANCE_BENCHMARK"] == "1" }
    private var runs: Int { measuring ? Int(environment["REMOTEFILES_BENCHMARK_RUNS"] ?? "") ?? 5 : 1 }
    /// A comma-separated list of scenario prefixes; everything runs without one.
    private func selected(_ scenario: String) -> Bool {
        guard let filter = environment["REMOTEFILES_BENCHMARK_ONLY"], !filter.isEmpty else { return true }
        return filter.split(separator: ",").contains { scenario.hasPrefix($0) }
    }

    // MARK: - Work that needs no network

    func testLocalWork() async throws {
        let recorder = BenchmarkRecorder(label: environment["REMOTEFILES_BENCHMARK_LABEL"] ?? "unlabelled")
        let sizes = (environment["REMOTEFILES_BENCHMARK_SIZES"] ?? (measuring ? "100,1000,10000,100000" : "100")).split(separator: ",").compactMap { Int($0) }
        for size in sizes {
            let entries = BenchmarkData.entries(count: size)
            let snapshot = DirectorySnapshot(path: "/bench", entries: entries)
            let repeats = size >= 100_000 ? min(runs, 3) : runs
            if selected("prepare") {
                try recorder.time("prepare.\(size)", runs: repeats) { blackHole(FolderListing(snapshot).rows.count) }
                try recorder.retainedBytes("prepare.retained.\(size)") { FolderListing(snapshot) }
            }
            if selected("sortname") {
                try recorder.time("sortname.\(size)", runs: repeats) {
                    blackHole(FolderListing.sortedByName(entries).count)
                }
            }
            if selected("rows") {
                try recorder.time("rows.\(size)", runs: repeats) { blackHole(entries.map(FolderRow.init).count) }
            }
            let listing = FolderListing(snapshot)
            let scenarios: [(String, String, FolderSortOrder, SearchQueryOptions)] = [
                ("filter.hit", "report", .name, .init()),
                ("filter.miss", "zzzqq", .name, .init()),
                ("filter.unicode", "東京", .name, .init()),
                ("filter.word", "report", .name, .init(wholeWord: true)),
                ("filter.extension", "", .name, .init(fileExtension: "md")),
                ("sort.modified", "", .modified, .init()),
                ("sort.size", "", .size, .init()),
                ("sort.kind", "", .kind, .init()),
            ]
            for (name, query, order, options) in scenarios where selected(name) {
                try recorder.time("\(name).\(size)", runs: repeats) {
                    blackHole(listing.visible(query: query, showHidden: true, order: order, options: options).count)
                }
            }
            if selected("subtitle") {
                try recorder.time("subtitle.\(size)", runs: repeats) {
                    var total = 0
                    for row in listing.rows { total &+= row.subtitle.utf8.count }
                    blackHole(total)
                }
            }
            if selected("append") {
                try recorder.time("append.\(size)", runs: repeats) {
                    var total = 0
                    for entry in entries { total &+= RemotePath.appending(entry.name, to: "/srv/projects/remote").utf8.count }
                    blackHole(total)
                }
            }
        }
        recorder.flush()
    }

    #if os(iOS)
    /// The last lines of a log, from its bytes to the text shown, as `LogViewer` makes them off the main thread.
    /// Following a log does this every ten seconds.
    func testLogOpening() throws {
        let recorder = BenchmarkRecorder(label: environment["REMOTEFILES_BENCHMARK_LABEL"] ?? "unlabelled")
        let mebibyte = 1_024 * 1_024
        for size in measuring ? [65_536, mebibyte, 4 * mebibyte, 8 * mebibyte] : [65_536] {
            for (name, isRefused, data) in Self.logs(bytes: size) where selected("log.\(name)") {
                XCTAssertLessThanOrEqual(data.count, LogWindow.limit)
                for _ in 0..<runs {
                    let cpu = BenchmarkMemory.processCPU(), started = ContinuousClock.now
                    let window = try? LogWindow(data)
                    let checked = started.elapsedMilliseconds
                    let tail = window?.tail(200)
                    let total = started.elapsedMilliseconds
                    recorder.add("log.\(name).\(size / 1_024)KiB.check", value: checked)
                    recorder.add("log.\(name).\(size / 1_024)KiB.tail", value: total - checked)
                    recorder.add("log.\(name).\(size / 1_024)KiB.cpu", value: BenchmarkMemory.processCPU() - cpu)
                    XCTAssertEqual(window == nil, isRefused, name)
                    XCTAssertEqual(tail?.text.isEmpty, isRefused ? nil : false, name)
                }
            }
        }
        recorder.flush()
    }

    /// Logs of about `bytes` bytes: ordinary ones, ones that mention keys, ones whose every line looks enough like a
    /// key's marker to be searched, and one refused for its last line.
    static func logs(bytes: Int) -> [(name: String, isRefused: Bool, data: Data)] {
        func lines(_ line: (Int) -> String) -> String {
            var text = "", index = 0
            text.reserveCapacity(bytes)
            while true {
                let next = line(index)
                guard text.utf8.count + next.utf8.count <= bytes - 64 else { return text }
                text += next; index += 1
            }
        }
        let ascii = lines { "2026-12-29T10:\($0 / 60 % 60):\($0 % 60)Z INFO worker-\($0 % 16) served /srv/files/report-\($0).md in \($0 % 900) ms\n" }
        return [
            ("ascii", false, ascii),
            ("unicode", false, lines { "2026-12-29 INFO 作業者-\($0 % 16) が東京/Übersicht-\($0).md を処理しました – déjà vu ✓\n" }),
            ("oneline", false, lines { #"{"n":\#($0),"level":"info","path":"/srv/files/report-\#($0).md","ms":\#($0 % 900)},"# }),
            ("mentions", false, lines { "2026-12-29 sshd[\($0)]: loaded private key /etc/ssh/ssh_host_\($0)_key\n" }),
            ("lookalikes", false, lines { "2026-12-29 ---- no privat\u{65}\u{301} key for session \($0)\n" }),
            ("lookalikesOneline", false, lines { "2026-12-29 ---- no privat\u{65}\u{301} key for session \($0); " }),
            ("refused", true, ascii + SyntheticKey.begin("RSA") + "\n"),
        ].map { ($0.0, $0.1, Data($0.2.utf8)) }
    }
    #endif

    /// The Downloads queue saving `q<size>-0.bin` and on, `size` MiB each, over one new connection.
    @MainActor private func measureQueue(size: Int, files: Int, root: String, profile: ConnectionProfile,
                                         transport: SFTPRemoteFileService, directory: URL, recorder: BenchmarkRecorder) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = try DownloadManager(directory: directory)
        let started = ContinuousClock.now
        let ids = try (0..<files).map { index in
            try manager.enqueue(profile: profile, entry: RemoteEntry(name: "q\(size)-\(index).bin", path: root + "/q\(size)-\(index).bin", kind: .file),
                                service: transport)
        }
        var first: Double?
        try await waitUntil("The queue did not finish", within: .seconds(240), every: .milliseconds(4)) {
            if first == nil, manager.items.first(where: { $0.id == ids[0] })?.state == .completed { first = started.elapsedMilliseconds }
            return manager.activeID == nil
        }
        let total = started.elapsedMilliseconds
        for id in ids { XCTAssertEqual(manager.items.first { $0.id == id }?.state, .completed) }
        let metrics = await transport.metrics()
        XCTAssertEqual(metrics.connections, 1)
        // The first file pays for the connection and the server's TCP opening up, so it's kept apart.
        recorder.add("queue.\(size)MiB.first", value: try XCTUnwrap(first))
        recorder.add("queue.\(size)MiB.laterEach", value: (total - (first ?? 0)) / Double(files - 1))
        recorder.add("queue.\(size)MiB.lastPeakWindow", value: Double(metrics.lastTransferPeakWindow), unit: "reads")
    }

    // MARK: - The real transport against OpenSSH

    func testTransport() async throws {
        // A physical device can't reach the fixture's files, so it is handed the keys it needs instead.
        let dir = environment["REMOTEFILES_SFTP_FIXTURE"], handedKey = environment["REMOTEFILES_BENCHMARK_PRIVATE_KEY"]
        guard dir != nil || handedKey != nil, let port = Int(environment["REMOTEFILES_SFTP_PORT"] ?? ""),
              handedKey != nil || environment["REMOTEFILES_SFTP_USER"] != nil else {
            throw XCTSkip("Needs the OpenSSH fixture")
        }
        let user = environment["REMOTEFILES_SFTP_USER"] ?? NSUserName()
        let root = try environment["REMOTEFILES_BENCHMARK_ROOT"] ?? Self.makeSmokeTree(in: dir ?? "")
        let recorder = BenchmarkRecorder(label: environment["REMOTEFILES_BENCHMARK_LABEL"] ?? "unlabelled")
        let host = environment["REMOTEFILES_SFTP_HOST"] ?? "127.0.0.1"
        let folder = try temporaryFolder()
        let identity = IdentityStore(secretStore: FixtureIdentitySecrets())
        let metadata = try MetadataStore(fileURL: folder.appendingPathComponent("metadata.json"))
        let trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
        let key: IdentityMetadata
        if let handedKey {
            key = try await identity.importKey(name: "Benchmark", openSSH: handedKey)
        } else {
            key = try await identity.generate(name: "Benchmark")
            let keys = try FileHandle(forWritingTo: URL(fileURLWithPath: (dir ?? "") + "/authorized_keys"))
            try keys.seekToEnd(); try keys.write(contentsOf: Data((key.publicKey + "\n").utf8)); try keys.close()
        }
        let profile = ConnectionProfile(name: "Benchmark", host: host, port: port, username: user,
                                        identityID: key.id, startingDirectory: root)
        var value = AppMetadata(); value.identities = [key]; value.connections = [profile]
        try await metadata.save(value)
        let hostKey = try environment["REMOTEFILES_BENCHMARK_HOST_KEY"] ?? String(contentsOfFile: (dir ?? "") + "/host.pub", encoding: .utf8)
        try await trust.trustUnknown(endpoint: HostEndpoint(host: host, port: port),
                                     key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: hostKey)))
        func service() -> SFTPRemoteFileService {
            SFTPRemoteFileService(identityStore: identity, trustStore: trust, metadataStore: metadata, timeoutSeconds: 120)
        }

        if selected("connect") {
            try await recorder.timeAsync("connect.list", runs: runs) {
                let cold = service()
                _ = try await cold.listDirectory(profile: profile, path: root + "/d10")
                let measured = await cold.metrics().lastConnectionSeconds
                recorder.add("connect.only", value: measured * 1000)
                await cold.disconnect()
            }
        }
        let warm = service()
        addTeardownBlock { await warm.disconnect() }
        _ = try await warm.listDirectory(profile: profile, path: root + "/d10")

        for size in measuring ? [10, 100, 1_000, 9_900] : [10] where selected("list.\(size)") || selected("open.\(size)") {
            let path = "\(root)/d\(size)"
            try await recorder.timeAsync("list.\(size)", runs: runs) {
                blackHole(try await warm.listDirectory(profile: profile, path: path).entries.count)
            }
            // Work done here, not at the server or on the wire.
            let cpu = BenchmarkMemory.processCPU()
            blackHole(try await warm.listDirectory(profile: profile, path: path).entries.count)
            recorder.add("list.\(size).clientCPU", value: BenchmarkMemory.processCPU() - cpu)
            if size >= 1_000 {
                try await recorder.peakFootprint("list.\(size).peakMB") {
                    blackHole(try await warm.listDirectory(profile: profile, path: path).entries.count)
                }
            }
            // What a person waits for when they tap a folder: the transport, then rows ready to show.
            try await recorder.timeAsync("open.\(size)", runs: runs) {
                let snapshot = try await warm.listDirectory(profile: profile, path: path)
                let listing = await Task.detached(priority: .userInitiated) { FolderListing(snapshot) }.value
                blackHole(listing.visible(query: "", showHidden: false, order: .name).count)
            }
            try await recorder.timeAsync("first.\(size)", runs: runs) {
                try await self.measureFirstRows("first.\(size)", path: path, profile: profile, service: warm, recorder: recorder)
            }
        }
        if measuring, selected("prefetch") {
            // What opening a folder does ahead of time for the next tap.
            let folders = try await warm.listDirectory(profile: profile, path: root + "/tree").entries.filter { $0.kind == .directory }.prefix(3)
            let deeper = try await warm.listDirectory(profile: profile, path: folders.first?.path ?? root).entries.filter { $0.kind == .directory }.prefix(3)
            let paths = (folders + deeper).map(\.path)
            try await recorder.timeAsync("prefetch.6", runs: runs) {
                for path in paths { blackHole(try await warm.listDirectoryInBackground(profile: profile, path: path)?.entries.count ?? 0) }
            }
        }
        if measuring, selected("list.links") {
            try await recorder.timeAsync("list.links", runs: runs) {
                blackHole(try await warm.listDirectory(profile: profile, path: root + "/links").entries.count)
            }
            try await recorder.timeAsync("first.links", runs: runs) {
                try await self.measureFirstRows("first.links", path: root + "/links", profile: profile, service: warm, recorder: recorder)
            }
        }
        // The script makes this folder with `--huge` only.
        if measuring, selected("list.100000"),
           try await warm.listDirectory(profile: profile, path: root).entries.contains(where: { $0.name == "d100000" }) {
            if environment["REMOTEFILES_BENCHMARK_ONLY"] == "list.100000" {
                // Alone in a fresh process, the kernel's own peak covers this listing and nothing larger.
                let before = BenchmarkMemory.footprint()
                blackHole(try await warm.listDirectory(profile: profile, path: root + "/d100000").entries.count)
                recorder.add("list.100000.lifetimePeakMB", value: Double(BenchmarkMemory.lifetimePeakFootprint() - before) / 1_048_576, unit: "MB")
                recorder.add("list.100000.afterMB", value: Double(BenchmarkMemory.footprint() - before) / 1_048_576, unit: "MB")
            }
            try await recorder.timeAsync("list.100000", runs: min(runs, 3)) {
                let count = try await warm.listDirectory(profile: profile, path: root + "/d100000").entries.count
                recorder.add("list.100000.entries", value: Double(count), unit: "entries")
            }
            try await recorder.peakFootprint("list.100000.peakMB") {
                blackHole(try await warm.listDirectory(profile: profile, path: root + "/d100000").entries.count)
            }
        }
        if selected("search") {
            for (name, query) in [("search.few", "needle"), ("search.none", "zzzqq")] {
                try await recorder.timeAsync("\(name).total", runs: runs) {
                    var first: Double?, matches = 0
                    let started = ContinuousClock.now
                    for try await update in RemoteFolderSearch.names(matching: query, below: root + "/tree", profile: profile,
                                                                     service: warm, includeHidden: false) {
                        if first == nil, !update.matches.isEmpty { first = started.elapsedMilliseconds }
                        matches += update.matches.count
                        if update.isFinished { recorder.add("\(name).folders", value: Double(update.foldersSearched), unit: "folders") }
                    }
                    if let first { recorder.add("\(name).first", value: first) }
                    recorder.add("\(name).matches", value: Double(matches), unit: "matches")
                }
            }
            if measuring {
                // How long a folder tap waits while a search is walking fairly large folders.
                let walk = Task { [profile] in
                    for try await update in RemoteFolderSearch.names(matching: "zzzqq", below: root + "/wide", profile: profile,
                                                                     service: warm, includeHidden: false) {
                        if update.isFinished { recorder.add("search.wide.folders", value: Double(update.foldersSearched), unit: "folders") }
                    }
                }
                let walkStarted = ContinuousClock.now
                try await Task.sleep(for: .milliseconds(200))
                for _ in 0..<max(runs, 5) {
                    try await recorder.timeAsync("search.contended.list.10", runs: 1) {
                        blackHole(try await warm.listDirectory(profile: profile, path: root + "/d10").entries.count)
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                _ = await walk.result
                recorder.add("search.wide.total", value: walkStarted.elapsedMilliseconds)
            }
        }
        // Asked for by name: it needs a server that runs the helper, and folders the script's tree doesn't have.
        if measuring, environment["REMOTEFILES_BENCHMARK_ONLY"]?.contains("assisted") == true {
            try await measureAssistedSearch(root: root, profile: profile, service: warm, recorder: recorder)
        }
        // By name: the window policies take turns, in a rotating order, so link drift can't favour any.
        // Each records the largest window it reached, since growth that never happens compares nothing.
        if measuring, environment["REMOTEFILES_BENCHMARK_ONLY"]?.contains("windowpairs") == true {
            let temp = folder.appendingPathComponent("pairs.bin"), file = root + "/big-64m.bin"
            let bytes = 64.0 * 1024 * 1024
            let low = SFTPRemoteFileService.transferReadWindow, high = SFTPRemoteFileService.transferReadWindowLimit
            let arms = [("fixed\(low)", low, low), ("growing", low, high), ("fixed\(high)", high, high)]
            for pair in 0..<runs {
                for index in 0..<arms.count {
                    let (name, floor, limit) = arms[(index + pair) % arms.count]
                    await warm.setTransferWindow(floor: floor, limit: limit)
                    let started = ContinuousClock.now
                    _ = try await warm.downloadManagedFile(profile: profile, path: file, allowedRoot: root, destination: temp, limit: 1 << 30) { _ in }
                    let elapsed = started.elapsedMilliseconds
                    let metrics = await warm.metrics()
                    recorder.add("windowpairs.\(name).ms", value: elapsed)
                    recorder.add("windowpairs.\(name).MiBps", value: bytes / (1024 * 1024) / (elapsed / 1000), unit: "MiB/s")
                    recorder.add("windowpairs.\(name).peakWindow", value: Double(metrics.lastTransferPeakWindow), unit: "reads")
                    recorder.add("windowpairs.\(name).meanInFlight", value: metrics.lastTransferMeanInFlight, unit: "reads")
                    recorder.add("windowpairs.pair\(pair).\(name)", value: elapsed)
                }
            }
            await warm.setTransferWindow(floor: low, limit: high)
        }
        // By name: browsing during a download under each read-window policy, rotating in one process. Use with --mbit,
        // or a fast link finishes the file before the taps begin.
        if measuring, environment["REMOTEFILES_BENCHMARK_ONLY"]?.contains("windowtaps") == true {
            let temp = folder.appendingPathComponent("windowtaps.bin"), file = root + "/big-64m.bin"
            let low = SFTPRemoteFileService.transferReadWindow, high = SFTPRemoteFileService.transferReadWindowLimit
            let arms = [("fixed\(low)", low, low), ("growing", low, high), ("fixed\(high)", high, high), ("growing\(high * 2)", low, high * 2)]
            for pass in 0..<runs {
                for index in arms.indices {
                    let (name, floor, limit) = arms[(index + pass) % arms.count]
                    await warm.setTransferWindow(floor: floor, limit: limit)
                    let started = ContinuousClock.now
                    let transfer = Task { [profile] in
                        try await warm.downloadManagedFile(profile: profile, path: file, allowedRoot: root, destination: temp, limit: 1 << 30) { _ in }
                    }
                    try await Task.sleep(for: .milliseconds(500))
                    for _ in 0..<5 {
                        try await recorder.timeAsync("windowtaps.\(name).tap", runs: 1) {
                            blackHole(try await warm.listDirectory(profile: profile, path: root + "/d10").entries.count)
                        }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    _ = try await transfer.value
                    let elapsed = started.elapsedMilliseconds, metrics = await warm.metrics()
                    recorder.add("windowtaps.\(name).MiBps", value: 64 / (elapsed / 1000), unit: "MiB/s")
                    recorder.add("windowtaps.\(name).peakWindow", value: Double(metrics.lastTransferPeakWindow), unit: "reads")
                }
            }
            await warm.setTransferWindow(floor: low, limit: high)
        }
        // By name: queued downloads one after another. It needs files the script's tree doesn't have.
        if measuring, environment["REMOTEFILES_BENCHMARK_ONLY"]?.contains("queue") == true {
            for _ in 0..<runs {
                for (size, files) in [(8, 5), (16, 5), (32, 3)] {
                    let transport = SFTPRemoteFileService(identityStore: identity, trustStore: trust, metadataStore: metadata, timeoutSeconds: 60)
                    try await measureQueue(size: size, files: files, root: root, profile: profile, transport: transport,
                                           directory: folder.appendingPathComponent(UUID().uuidString), recorder: recorder)
                    await transport.disconnect()
                }
            }
        }
        // By name: live content searches over SFTP against a saved index of the same tree, whose listings all come
        // before its reads, so its reads overlap across folders. `tree` holds empty files; `texts` holds text, about
        // one file in six from its third level down holding "kestrel". Each search records its first match, total,
        // what it examined and the most it had in flight; then come folder taps during a search, and how soon a
        // cancelled one ends and browsing goes on. `REMOTEFILES_BENCHMARK_PIPELINE_ROOTS` narrows the trees.
        if measuring, environment["REMOTEFILES_BENCHMARK_ONLY"]?.contains("pipeline") == true {
            let walk = SearchQueryOptions(fileExtension: " ")
            let roots = (environment["REMOTEFILES_BENCHMARK_PIPELINE_ROOTS"] ?? "tree,texts").split(separator: ",").map(String.init)
            let searches = roots.flatMap { tree in (tree == "texts" ? ["kestrel", "zzzqq"] : ["zzzqq"]).map { (tree, $0) } }
            func contents(_ tree: String, _ query: String) async throws {
                let key = "pipeline.\(tree == "tree" ? "contents" : tree + "." + query)"
                let started = ContinuousClock.now
                var last = RemoteFolderSearch.Update(), first: Double?, matches = 0
                try await recorder.peakFootprint(key + ".heapMB") {
                    for try await update in RemoteFolderSearch.contents(matching: query, below: root + "/" + tree, profile: profile, service: warm,
                                                                        includeHidden: false, options: walk) {
                        if first == nil, !update.contentMatches.isEmpty { first = started.elapsedMilliseconds }
                        matches += update.contentMatches.count; last = update
                    }
                }
                recorder.add(key + ".total", value: started.elapsedMilliseconds)
                if let first { recorder.add(key + ".first", value: first) }
                for (name, value, unit) in [("matches", matches, "matches"), ("folders", last.foldersSearched, "folders"),
                                            ("files", last.filesSearched, "files"), ("readKB", last.bytesRead / 1024, "KB")] {
                    recorder.add(key + "." + name, value: Double(value), unit: unit)
                }
            }
            for _ in 0..<runs {
                for (tree, query) in searches { try await contents(tree, query) }
                for tree in roots {
                    try await recorder.timeAsync("pipeline.\(tree == "tree" ? "" : tree + ".")index.total", runs: 1) {
                        var last = RemoteFolderSearch.Update()
                        let snapshot = try await RemoteFolderSearch.buildIndex(below: root + "/" + tree, profile: profile, service: warm, includeHidden: false,
                                                                               extraction: .init()) { last = $0 }
                        recorder.add("pipeline.\(tree == "tree" ? "" : tree + ".")index.documents", value: Double(snapshot.documents.count), unit: "documents")
                        recorder.add("pipeline.\(tree == "tree" ? "" : tree + ".")index.files", value: Double(last.filesSearched), unit: "files")
                    }
                }
            }
            // Unless `REMOTEFILES_BENCHMARK_PIPELINE_EXTRAS=0`.
            for (tree, query) in searches where environment["REMOTEFILES_BENCHMARK_PIPELINE_EXTRAS"] != "0" {
                let key = "pipeline.\(tree == "tree" ? "contents" : tree + "." + query)"
                let searching = Task { [profile] in
                    for try await _ in RemoteFolderSearch.contents(matching: query, below: root + "/" + tree, profile: profile, service: warm,
                                                                   includeHidden: false, options: walk) {}
                }
                try await Task.sleep(for: .milliseconds(300))
                for _ in 0..<5 {
                    try await recorder.timeAsync(key + ".tap", runs: 1) {
                        blackHole(try await warm.listDirectory(profile: profile, path: root + "/d10").entries.count)
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                searching.cancel(); _ = await searching.result
                // Cancelling part way: how soon the stream ends, and how soon a folder opens afterwards.
                for _ in 0..<3 {
                    let running = Task { [profile] in
                        for try await _ in RemoteFolderSearch.contents(matching: query, below: root + "/" + tree, profile: profile, service: warm,
                                                                       includeHidden: false, options: walk) {}
                    }
                    try await Task.sleep(for: .milliseconds(500))
                    let cancelled = ContinuousClock.now
                    running.cancel(); _ = await running.result
                    recorder.add(key + ".cancel", value: cancelled.elapsedMilliseconds)
                    try await recorder.timeAsync(key + ".tapAfterCancel", runs: 1) {
                        blackHole(try await warm.listDirectory(profile: profile, path: root + "/d10").entries.count)
                    }
                }
            }
        }
        // By name: the same link without SSH or SFTP. `REMOTEFILES_BENCHMARK_RAW_PORTS` lists ports on the server's
        // host that send the 64 MiB file over plain TCP; `REMOTEFILES_BENCHMARK_SFTP_PORTS` lists other ports of this
        // server, such as one without the proxy. `REMOTEFILES_BENCHMARK_RAW_SINK_PORTS` lists ports that read a
        // stream to its end and then close, for the other direction, and adds an upload of the same size beside
        // each download. Every arm takes its turn in a rotating order.
        if measuring, environment["REMOTEFILES_BENCHMARK_ONLY"]?.contains("linkbaseline") == true {
            func ports(_ key: String) -> [Int] { (environment[key] ?? "").split(separator: ",").compactMap { Int($0) } }
            var arms: [(String, () async throws -> Int)] = []
            // Each entry is a port on the server's host, or HOST:PORT for another sender, such as a second machine.
            // The two-stream arm reads its second stream from the next port, so a sender that serves one connection at a time works.
            for entry in (environment["REMOTEFILES_BENCHMARK_RAW_PORTS"] ?? "").split(separator: ",") {
                let parts = entry.split(separator: ":")
                guard let raw = parts.last.flatMap({ Int($0) }) else { continue }
                let sender = parts.count == 2 ? String(parts[0]) : host
                let name = "tcp" + (parts.count == 2 ? "-\(sender)-" : "") + "\(raw)"
                arms.append((name, { try await Task.detached { try Self.readAll(host: sender, port: raw) }.value }))
                // A receive buffer that limited one stream would let a larger one, or two streams, go faster.
                arms.append((name + ".rcvbuf8m", { try await Task.detached { try Self.readAll(host: sender, port: raw, receiveBuffer: 8 << 20) }.value }))
                arms.append((name + ".two", {
                    async let first = Task.detached { try Self.readAll(host: sender, port: raw) }.value
                    async let second = Task.detached { try Self.readAll(host: sender, port: raw + 1) }.value
                    return try await first + second
                }))
            }
            let sinks = (environment["REMOTEFILES_BENCHMARK_RAW_SINK_PORTS"] ?? "").split(separator: ",")
            for entry in sinks {
                let parts = entry.split(separator: ":")
                guard let raw = parts.last.flatMap({ Int($0) }) else { continue }
                let receiver = parts.count == 2 ? String(parts[0]) : host
                arms.append(("tcpup" + (parts.count == 2 ? "-\(receiver)-" : "") + "\(raw)",
                             { try await Task.detached { try Self.writeAll(host: receiver, port: raw, count: 64 << 20) }.value }))
            }
            let temp = folder.appendingPathComponent("baseline.bin"), file = root + "/big-64m.bin"
            let outgoing = folder.appendingPathComponent("baseline-up.bin")
            if !sinks.isEmpty { try Data((0..<(64 << 20)).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 11) }).write(to: outgoing) }
            for other in [port] + ports("REMOTEFILES_BENCHMARK_SFTP_PORTS") {
                // The main port reuses the warmed profile: a new profile would open a new connection inside the first sample.
                let endpointProfile = other == port ? profile : ConnectionProfile(name: "Benchmark \(other)", host: host, port: other, username: user,
                                                                                  identityID: key.id, startingDirectory: root)
                let client = other == port ? warm : service()
                if other != port {
                    try await trust.trustUnknown(endpoint: HostEndpoint(host: host, port: other),
                                                 key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: hostKey)))
                    value.connections.append(endpointProfile); try await metadata.save(value)
                    _ = try await client.listDirectory(profile: endpointProfile, path: root + "/d10")
                    addTeardownBlock { await client.disconnect() }
                }
                arms.append(("sftp\(other)", {
                    let entry = try await client.downloadManagedFile(profile: endpointProfile, path: file, allowedRoot: root, destination: temp, limit: 1 << 30) { _ in }
                    return Int(entry.size ?? 0)
                }))
                if !sinks.isEmpty {
                    arms.append(("sftpup\(other)", {
                        let entry = try await client.uploadFile(profile: endpointProfile,
                            request: .init(directory: root + "/uploads", name: "baseline-" + UUID().uuidString + ".bin", conflict: .fail,
                                           partialName: UploadRequest.partialName(for: UUID()), limit: 1 << 30),
                            source: LocalFileTransferSource(url: outgoing), started: { _, _ in }, progress: { _ in })
                        return Int(entry.size ?? 0)
                    }))
                }
            }
            for pass in 0..<runs {
                for index in 0..<arms.count {
                    let (name, arm) = arms[(index + pass) % arms.count]
                    let started = ContinuousClock.now
                    let bytes = try await arm()
                    let elapsed = started.elapsedMilliseconds
                    recorder.add("linkbaseline.\(name).MiBps", value: Double(bytes) / (1024 * 1024) / (elapsed / 1000), unit: "MiB/s")
                    recorder.add("linkbaseline.pass\(pass).\(name)", value: elapsed)
                }
            }
        }
        // Also by name, for the same reason as above.
        if measuring, environment["REMOTEFILES_BENCHMARK_ONLY"]?.contains("bulk") == true {
            try await measureBulkWork(root: root, profile: profile, service: warm, recorder: recorder)
        }
        // By name as well: several trees, latencies and arms make it the longest scenario. Once, small, otherwise.
        if measuring ? environment["REMOTEFILES_BENCHMARK_ONLY"]?.contains("offline") == true : selected("offline") {
            try await measureOfflineFolders(root: root, profile: profile, service: warm, folder: folder, recorder: recorder)
        }
        if selected("read") {
            let readFiles = measuring ? [("read.50B", "report.md"), ("read.173KB", "large-report.md"), ("read.2MB", "big-2m.bin")] : [("read.50B", "report.md")]
            for (name, file) in readFiles {
                let path = root + "/" + file
                try await recorder.timeAsync(name, runs: runs) {
                    blackHole(try await warm.readFile(profile: profile, path: path, limit: 4 * 1024 * 1024).count)
                }
                try await recorder.timeAsync(name + ".confined", runs: runs) {
                    blackHole(try await warm.readDocumentFile(profile: profile, path: path, allowedRoot: root, limit: 4 * 1024 * 1024).count)
                }
            }
        }
        if measuring, selected("contended") {
            // How long browsing waits while a transfer shares its connection.
            let temp = folder.appendingPathComponent("background.bin")
            let file = root + "/big-64m.bin"
            let transfer = Task { [profile] in
                try await warm.downloadManagedFile(profile: profile, path: file, allowedRoot: root, destination: temp, limit: 1 << 30) { _ in }
            }
            try await Task.sleep(for: .milliseconds(500))
            try await recorder.timeAsync("contended.list.10", runs: runs) {
                blackHole(try await warm.listDirectory(profile: profile, path: root + "/d10").entries.count)
            }
            transfer.cancel()
            _ = await transfer.result
            _ = try await warm.listDirectory(profile: profile, path: root + "/d10")
        }
        if measuring, selected("download") {
            let temp = folder.appendingPathComponent("download.bin")
            let file = root + "/big-64m.bin"
            let bytes = 64.0 * 1024 * 1024
            try await recorder.timeAsync("download.64MiB.quiet", runs: runs) {
                _ = try await warm.downloadManagedFile(profile: profile, path: file, allowedRoot: root, destination: temp, limit: 1 << 30) { _ in }
            }
            recorder.deriveThroughput(from: "download.64MiB.quiet", bytes: bytes)
            // As DownloadManager does: every report reaches the main actor.
            let progress = await MainActorCounter()
            try await recorder.timeAsync("download.64MiB.mainactor", runs: runs) {
                _ = try await warm.downloadManagedFile(profile: profile, path: file, allowedRoot: root, destination: temp, limit: 1 << 30) { _ in
                    await progress.add()
                }
            }
            recorder.deriveThroughput(from: "download.64MiB.mainactor", bytes: bytes)
            recorder.add("download.64MiB.progressUpdates", value: Double(await progress.count) / Double(max(1, runs)), unit: "updates")
            try await recorder.peakFootprint("download.64MiB.peakMB") {
                _ = try await warm.downloadManagedFile(profile: profile, path: file, allowedRoot: root, destination: temp, limit: 1 << 30) { _ in }
            }
        }
        if selected("upload") || selected("copy") {
            // Written to the server and read back over SFTP, so the same lines run on a phone, which can't see
            // the fixture's files. As the app's queue sends them: one connection of its own, one channel.
            let destination = root + "/uploads"
            let megabytes = measuring ? 64 : 1
            let payload = BenchmarkPayload(megabytes: megabytes)
            let local = folder.appendingPathComponent("upload-source.bin"), tiny = folder.appendingPathComponent("upload-small.txt")
            try payload.write(to: local)
            try Data(repeating: 0x41, count: 50).write(to: tiny)
            let writer = service(), reader = service()
            addTeardownBlock { await writer.disconnect(); await reader.disconnect() }
            let writes = SnapshotTransferBatch(), reads = SnapshotTransferBatch()
            @Sendable func send(_ source: any TransferSource) async throws -> RemoteEntry {
                try await writer.uploadFile(profile: profile,
                    request: .init(directory: destination, name: "bench-" + UUID().uuidString + ".bin", conflict: .fail,
                                   partialName: UploadRequest.partialName(for: UUID()), limit: 1 << 30),
                    source: source, batch: writes, started: { _, _ in }, progress: { _ in })
            }
            // The first file opens the connection and its channel; the timings below are a queue's later files.
            let first = try await send(LocalFileTransferSource(url: local))
            let returned = folder.appendingPathComponent("upload-returned.bin")
            _ = try await warm.downloadManagedFile(profile: profile, path: first.path, allowedRoot: destination, destination: returned, limit: 1 << 30) { _ in }
            XCTAssertTrue(try payload.matches(returned), "What was uploaded is what the server holds")
            if selected("upload") {
                try await recorder.timeAsync("upload.50B.queued", runs: runs) { _ = try await send(LocalFileTransferSource(url: tiny)) }
                try await recorder.timeAsync("upload.\(megabytes)MiB.queued", runs: runs) { _ = try await send(LocalFileTransferSource(url: local)) }
                recorder.deriveThroughput(from: "upload.\(megabytes)MiB.queued", bytes: Double(payload.count))
                try await recorder.peakFootprint("upload.\(megabytes)MiB.peakMB") { _ = try await send(LocalFileTransferSource(url: local)) }
            }
            if selected("copy") {
                // From one connection to another, through this device.
                var remote = RemoteFileTransferSource(service: reader, profile: profile, path: first.path, canonicalRoot: destination)
                remote.batch = reads
                let source = remote
                let copied = try await send(source)
                XCTAssertEqual(copied.size, UInt64(payload.count))
                try await recorder.timeAsync("copy.\(megabytes)MiB.queued", runs: runs) { _ = try await send(source) }
                recorder.deriveThroughput(from: "copy.\(megabytes)MiB.queued", bytes: Double(payload.count))
                try await recorder.peakFootprint("copy.\(megabytes)MiB.peakMB") { _ = try await send(source) }
                _ = try await warm.downloadManagedFile(profile: profile, path: copied.path, allowedRoot: destination, destination: returned, limit: 1 << 30) { _ in }
                XCTAssertTrue(try payload.matches(returned), "What was copied is what the source held")
            }
            await writer.endSnapshotBatch(writes); await reader.endSnapshotBatch(reads)
        }
        recorder.flush()
    }

    func testTransferPayloadChecksEachBlockAndTheExactLength() throws {
        let file = temporaryURL()
        let payload = BenchmarkPayload(megabytes: 2)
        try payload.write(to: file)
        XCTAssertTrue(try payload.matches(file))
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        XCTAssertFalse(try payload.matches(file))
        try handle.truncate(atOffset: UInt64(payload.count - 1))
        XCTAssertFalse(try payload.matches(file))
        try handle.seekToEnd()
        let last = UInt8(truncatingIfNeeded: ((1_048_576 - 1) &* 2_654_435_761) >> 11)
        try handle.write(contentsOf: Data([last]))
        XCTAssertTrue(try payload.matches(file))
        try handle.seek(toOffset: 1_048_576)
        try handle.write(contentsOf: Data([0])) // Repeat the first block instead of the second.
        XCTAssertFalse(try payload.matches(file))
    }

    /// When the first rows are ready to show: through the same gate the folder screen uses, or, for a
    /// folder that never needs it, once the whole listing is prepared.
    private func measureFirstRows(_ scenario: String, path: String, profile: ConnectionProfile, service: SFTPRemoteFileService,
                                  recorder: BenchmarkRecorder) async throws {
        let gate = PartialListingGate()
        let started = ContinuousClock.now
        let shown = LockedList<Double>()
        let snapshot = try await service.listDirectory(profile: profile, path: path) { snapshot in
            guard shown.values.isEmpty, gate.shouldShow(count: snapshot.entries.count) else { return }
            blackHole(FolderListing(snapshot).visible(query: "", showHidden: false, order: .name).count)
            shown.add(started.elapsedMilliseconds)
        }
        let listing = await Task.detached(priority: .userInitiated) { FolderListing(snapshot) }.value
        blackHole(listing.visible(query: "", showHidden: false, order: .name).count)
        recorder.add(scenario + ".rows", value: shown.values.first ?? started.elapsedMilliseconds)
    }

    /// Building a saved index of a whole folder tree, with how long a folder tap takes meanwhile.
    /// `REMOTEFILES_BENCHMARK_BULK_ROOT` is the tree, of folders of small text files.
    private func measureBulkWork(root: String, profile: ConnectionProfile, service: SFTPRemoteFileService,
                                 recorder: BenchmarkRecorder) async throws {
        let tree = root + "/" + (environment["REMOTEFILES_BENCHMARK_BULK_ROOT"] ?? "docs")
        try await recorder.timeAsync("bulk.index", runs: runs) {
            var last = RemoteFolderSearch.Update()
            let snapshot = try await RemoteFolderSearch.buildIndex(below: tree, profile: profile, service: service, includeHidden: false,
                                                                   extraction: .init()) { last = $0 }
            recorder.add("bulk.index.documents", value: Double(snapshot.documents.count), unit: "documents")
            recorder.add("bulk.index.folders", value: Double(last.foldersSearched), unit: "folders")
        }
        // A tap while an index is being built.
        let building = Task { [profile] in
            try await RemoteFolderSearch.buildIndex(below: tree, profile: profile, service: service, includeHidden: false, extraction: .init())
        }
        try await Task.sleep(for: .milliseconds(300))
        for _ in 0..<max(runs, 5) {
            try await recorder.timeAsync("bulk.index.tap", runs: 1) {
                blackHole(try await service.listDirectory(profile: profile, path: root + "/d10").entries.count)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        building.cancel()
        _ = await building.result
    }

    /// Saving folders offline, from the script's `offline` trees. Each sample records the whole save, when
    /// its first file was done, channels opened and the heap's peak; then come folder taps during a save, and
    /// how soon a cancelled or interrupted save gives its slot back. `REMOTEFILES_BENCHMARK_OFFLINE_TREES`
    /// narrows the trees, and `REMOTEFILES_BENCHMARK_OFFLINE_ARMS` names transfer policies that take turns
    /// in a rotating order (`OfflineBenchmarkArm`). Without the script's trees it saves the smoke tree once.
    private func measureOfflineFolders(root: String, profile: ConnectionProfile, service: SFTPRemoteFileService, folder: URL,
                                       recorder: BenchmarkRecorder) async throws {
        let trees = measuring ? (environment["REMOTEFILES_BENCHMARK_OFFLINE_TREES"] ?? "small50,tiny400,mixed").split(separator: ",").map(String.init) : ["smoke"]
        let arms = (environment["REMOTEFILES_BENCHMARK_OFFLINE_ARMS"] ?? "current").split(separator: ",").map(String.init)
        for name in trees {
            let tree = name == "smoke" ? root + "/tree" : root + "/offline/" + name
            // `REMOTEFILES_BENCHMARK_OFFLINE_SAVES=0` keeps only the extras below.
            for pass in 0..<(environment["REMOTEFILES_BENCHMARK_OFFLINE_SAVES"] == "0" ? 0 : runs) {
                for index in arms.indices {
                    let arm = arms[(index + pass) % arms.count]
                    try OfflineBenchmarkArm.apply(arm)
                    let key = "offline.\(name).\(arm)"
                    let channels = await service.metrics().sftpChannels
                    let counter = OfflineProgressCounter()
                    var saved = (files: 0, bytes: 0)
                    try await recorder.peakFootprint(key + ".heapMB") {
                        let started = ContinuousClock.now
                        saved = try await Self.saveOffline(tree: tree, profile: profile, service: service, folder: folder, counter: counter)
                        let elapsed = started.elapsedMilliseconds
                        recorder.add(key + ".total", value: elapsed)
                        recorder.add(key + ".MiBps", value: Double(saved.bytes) / 1_048_576 / (elapsed / 1000), unit: "MiB/s")
                        recorder.add(key + ".pass\(pass)", value: elapsed)
                    }
                    if let first = counter.firstFile { recorder.add(key + ".first", value: first) }
                    recorder.add(key + ".files", value: Double(saved.files), unit: "files")
                    recorder.add(key + ".progressUpdates", value: Double(counter.updates), unit: "updates")
                    let metrics = await service.metrics()
                    recorder.add(key + ".channels", value: Double(metrics.sftpChannels - channels), unit: "channels")
                    recorder.add(key + ".peakFiles", value: Double(metrics.lastBatchPeakFiles), unit: "files")
                    recorder.add(key + ".peakInFlightMiB", value: Double(metrics.lastBatchPeakBytes) / 1_048_576, unit: "MiB")
                }
            }
            // Taps, cancellation and interruption, unless `REMOTEFILES_BENCHMARK_OFFLINE_EXTRAS=0`.
            guard measuring, environment["REMOTEFILES_BENCHMARK_OFFLINE_EXTRAS"] != "0" else { continue }
            for arm in arms {
                try OfflineBenchmarkArm.apply(arm)
                let key = "offline.\(name).\(arm)"
                // Folder taps while a save runs, on the connection it shares.
                let background = Task { [profile] in
                    try await Self.saveOffline(tree: tree, profile: profile, service: service, folder: folder, counter: OfflineProgressCounter())
                }
                try await Task.sleep(for: .milliseconds(200))
                for _ in 0..<max(runs, 5) {
                    try await recorder.timeAsync(key + ".tap", runs: 1) {
                        blackHole(try await service.listDirectory(profile: profile, path: root + "/d10").entries.count)
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                _ = await background.result
                // A cancelled save, once its first file is done: until it returns, and until its slot is free.
                for (outcome, stop) in [("cancel", false), ("interrupt", true)] {
                    for _ in 0..<runs {
                        let counter = OfflineProgressCounter()
                        let store = try OfflineFileStore(directory: folder.appendingPathComponent("offline-" + UUID().uuidString))
                        let id = UUID()
                        let saving = Task { [profile] in try await Self.saveOffline(tree: tree, profile: profile, service: service, store: store,
                                                                                    operationID: id, counter: counter) }
                        while counter.firstFile == nil, !counter.finished { try await Task.sleep(for: .milliseconds(2)) }
                        let started = ContinuousClock.now, connections = await service.metrics().connections
                        if stop { await service.closeSessionPreservingUnlockedIdentities() } else { saving.cancel() }
                        let result = await saving.result
                        recorder.add("\(key).\(outcome).returned", value: started.elapsedMilliseconds)
                        await store.waitForCancelledTransfer(id)
                        recorder.add("\(key).\(outcome).drained", value: started.elapsedMilliseconds)
                        if case .success = result { recorder.add("\(key).\(outcome).finishedFirst", value: 1, unit: "saves") }
                        // The next save may connect again: whether it had to says what the stop closed.
                        _ = try await service.listDirectory(profile: profile, path: root + "/d10")
                        recorder.add("\(key).\(outcome).reconnected", value: Double(await service.metrics().connections - connections), unit: "connections")
                    }
                }
            }
        }
        try OfflineBenchmarkArm.apply("current")
    }

    /// Saves one folder. The library holds at most 100 files, so a larger tree goes through `OfflineFolderDownload`
    /// directly with the store's other limits: the same transfers, without the final move into the library.
    private static func saveOffline(tree: String, profile: ConnectionProfile, service: SFTPRemoteFileService, folder: URL? = nil,
                                    store given: OfflineFileStore? = nil, operationID: UUID = UUID(),
                                    counter: OfflineProgressCounter) async throws -> (files: Int, bytes: Int) {
        defer { counter.finish() }
        let canonical = try await service.listDirectory(profile: profile, path: tree).path
        if tree.hasSuffix("/tiny400"), given == nil, let folder {
            let worker = OfflineFolderDownload(directory: folder.appendingPathComponent("direct-" + UUID().uuidString), profile: profile,
                path: canonical, includeHidden: false, service: service, oldFiles: [], fileLimit: OfflineFileStore.maximumFileBytes,
                byteLimit: OfflineFileStore.maximumStoredBytes, countLimit: 1_000, limits: .init()) { counter.record($0) }
            do {
                let prepared = try await worker.prepare()
                await worker.cleanup()
                return (prepared.files.count, prepared.files.reduce(0) { $0 + $1.byteCount })
            } catch {
                await worker.cancelAndDrain(); throw error
            }
        }
        let store = try given ?? OfflineFileStore(directory: folder!.appendingPathComponent("offline-" + UUID().uuidString))
        let pin = try await store.pinFolder(profile: profile, path: canonical, service: service, operationID: operationID) { counter.record($0) }
        let bytes = await store.snapshot().filter { pin.fileIDs.contains($0.id) }.reduce(0) { $0 + $1.byteCount }
        try await store.removeFolder(pin.id)
        return (pin.fileIDs.count, bytes)
    }

    /// The Linux helper against the SFTP walk, over the same folders. Only a server that runs the helper
    /// measures it: `.helperRuns` says how many searches it answered, so a silent fallback is visible.
    /// A file-extension option of only spaces filters nothing, but differs from the default, so the app walks.
    private func measureAssistedSearch(root: String, profile: ConnectionProfile, service: SFTPRemoteFileService,
                                       recorder: BenchmarkRecorder) async throws {
        let walk = SearchQueryOptions(fileExtension: " ")
        let cases: [(name: String, folder: String, query: String, content: Bool)] = [
            ("tree", "tree", "needle", false), ("big", "big", "needle-report", false), ("big.many", "big", "needle", false),
            ("docs.rare", "docs", "needle", true), ("docs.common", "docs", "the", true)
        ]
        for item in cases {
            for (how, options) in [("helper", SearchQueryOptions()), ("walk", walk)] where environment["REMOTEFILES_BENCHMARK_ASSISTED_MODE"] ?? how == how {
                let name = "assisted.\(item.name).\(how)"
                let before = await service.metrics().serverSearchOperations
                try await recorder.timeAsync(name + ".total", runs: runs) {
                    #if os(macOS)
                    Self.runColdCommand(environment["REMOTEFILES_BENCHMARK_COLD_COMMAND"])
                    #endif
                    var first: Double?, matches = 0, folders = 0
                    let started = ContinuousClock.now
                    let updates = item.content
                        ? RemoteFolderSearch.contents(matching: item.query, below: root + "/" + item.folder, profile: profile, service: service,
                                                      includeHidden: false, options: options)
                        : RemoteFolderSearch.names(matching: item.query, below: root + "/" + item.folder, profile: profile, service: service,
                                                   includeHidden: false, options: options)
                    for try await update in updates {
                        let found = update.matches.count + update.contentMatches.count
                        if first == nil, found > 0 { first = started.elapsedMilliseconds }
                        matches += found
                        folders = max(folders, update.foldersSearched)
                    }
                    if let first { recorder.add(name + ".first", value: first) }
                    recorder.add(name + ".matches", value: Double(matches), unit: "matches")
                    recorder.add(name + ".folders", value: Double(folders), unit: "folders")
                }
                let helped = await service.metrics().serverSearchOperations - before
                recorder.add(name + ".helperRuns", value: Double(helped), unit: "runs")
            }
        }
    }

    #if os(macOS)
    /// Lets a run empty the server's caches before each sample. Benchmarks only, from its own environment.
    private static func runColdCommand(_ command: String?) {
        guard let command else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        try? process.run()
        process.waitUntilExit()
    }
    #endif

    /// Without the script's tree, the few files the methods need when running once.
    private static func makeSmokeTree(in fixture: String) throws -> String {
        let root = URL(fileURLWithPath: fixture).appendingPathComponent("files/benchmark-smoke")
        let manager = FileManager.default
        try manager.createDirectory(at: root.appendingPathComponent("d10"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appendingPathComponent("tree/below"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appendingPathComponent("uploads"), withIntermediateDirectories: true)
        for index in 0..<10 { manager.createFile(atPath: root.appendingPathComponent("d10/entry-\(index).txt").path, contents: nil) }
        manager.createFile(atPath: root.appendingPathComponent("tree/below/needle.txt").path, contents: nil)
        manager.createFile(atPath: root.appendingPathComponent("report.md").path, contents: Data("# Report\n".utf8))
        // Foundation's own resolving strips /private, which isn't this folder's canonical path.
        guard let canonical = realpath(root.path, nil) else { throw RemoteFileError.invalidPath }
        defer { free(canonical) }
        return String(cString: canonical)
    }

    // MARK: - The folder screen, hosted

    #if os(iOS)
    @MainActor func testFolderScreen() async throws {
        let recorder = BenchmarkRecorder(label: environment["REMOTEFILES_BENCHMARK_LABEL"] ?? "unlabelled")
        let sizes = (environment["REMOTEFILES_BENCHMARK_SCREEN_SIZES"] ?? (measuring ? "100,1000,10000,50000" : "100")).split(separator: ",").compactMap { Int($0) }
        for size in sizes {
            let service = BenchmarkFolderService(entries: BenchmarkData.entries(count: size))
            for _ in 0..<runs {
                let model = try AppModel(directory: temporaryURL(), fileService: service)
                let profile = ConnectionProfile(name: "Bench", host: "fixture.invalid", username: "bench", identityID: UUID(), startingDirectory: "/bench")
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let previous = scene.windows.first { $0.isKeyWindow }
                let window = UIWindow(windowScene: scene)
                let before = BenchmarkMemory.footprint()
                let started = ContinuousClock.now
                window.rootViewController = UIHostingController(rootView: NavigationStack {
                    FolderView(model: model, profile: profile, requestedPath: "/bench")
                })
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
                let frames = FrameSampler()
                frames.start()
                defer { frames.stop() }
                func list() -> UICollectionView? {
                    func find(_ view: UIView) -> UICollectionView? {
                        (view as? UICollectionView) ?? view.subviews.lazy.compactMap(find).first
                    }
                    return find(window)
                }
                let deadline = ContinuousClock.now + .seconds(120)
                while (list()?.visibleCells.isEmpty ?? true), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
                guard let collection = list(), !collection.visibleCells.isEmpty else { XCTFail("No rows appeared"); return }
                recorder.add("screen.firstRows.\(size)", value: started.elapsedMilliseconds)
                recorder.add("screen.displayMaxFPS", value: Double(UIScreen.main.maximumFramesPerSecond), unit: "fps")
                recorder.add("screen.firstRows.stall.\(size)", value: frames.longestGapMilliseconds)
                // Let loading settle, then scroll at a steady speed, a screen or so at a time.
                try await Task.sleep(for: .milliseconds(measuring ? 500 : 50))
                recorder.add("screen.memoryMB.\(size)", value: Double(BenchmarkMemory.footprint() - before) / 1_048_576, unit: "MB")
                // A fraction such as 0.7 scrolls from deep in the folder, where SwiftUI's per-cell work is largest.
                if let fraction = Double(environment["REMOTEFILES_BENCHMARK_SCROLL_START"] ?? "") {
                    collection.setContentOffset(CGPoint(x: 0, y: (collection.contentSize.height - collection.bounds.height) * fraction), animated: false)
                    try await Task.sleep(for: .milliseconds(measuring ? 1500 : 50))
                }
                frames.reset()
                let scrollEnd = ContinuousClock.now + (measuring ? .seconds(3) : .milliseconds(100))
                while ContinuousClock.now < scrollEnd {
                    let maxOffset = max(0, collection.contentSize.height - collection.bounds.height)
                    let next = collection.contentOffset.y + 32
                    collection.setContentOffset(CGPoint(x: 0, y: next > maxOffset ? 0 : next), animated: false)
                    try await Task.sleep(for: .milliseconds(8))
                }
                recorder.add("screen.scroll.hitches.\(size)", value: Double(frames.hitches), unit: "frames")
                recorder.add("screen.scroll.longestFrame.\(size)", value: frames.longestGapMilliseconds)
                recorder.add("screen.scroll.p95Frame.\(size)", value: frames.percentile(0.95))
                recorder.add("screen.scroll.medianFrame.\(size)", value: frames.percentile(0.5))
                recorder.add("screen.scroll.p99Frame.\(size)", value: frames.percentile(0.99))
                recorder.add("screen.scroll.missedShare.\(size)", value: frames.missedShare * 100, unit: "%")
            }
        }
        recorder.flush()
    }

    /// Filtering a folder on screen: narrowing it, clearing the filter, and a filter most rows match.
    /// The query goes through the search bar's delegate, as typing does.
    @MainActor func testFolderScreenFiltering() async throws {
        let recorder = BenchmarkRecorder(label: environment["REMOTEFILES_BENCHMARK_LABEL"] ?? "unlabelled")
        let sizes = (environment["REMOTEFILES_BENCHMARK_SCREEN_SIZES"] ?? (measuring ? "10000,100000" : "100")).split(separator: ",").compactMap { Int($0) }
        for size in sizes {
            let entries = BenchmarkData.entries(count: size)
            let service = BenchmarkFolderService(entries: entries)
            // The rows each query must show, by the folder's own filter; an empty result is one row
            // explaining it. A filter that never applies fails here rather than recording a time.
            let listing = FolderListing(DirectorySnapshot(path: "/bench", entries: entries))
            func expectedRows(_ query: String) -> Int {
                max(1, listing.visible(query: query, showHidden: false, order: .name).count)
            }
            for _ in 0..<runs {
                let model = try AppModel(directory: temporaryURL(), fileService: service)
                let profile = ConnectionProfile(name: "Bench", host: "fixture.invalid", username: "bench", identityID: UUID(), startingDirectory: "/bench")
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let previous = scene.windows.first { $0.isKeyWindow }
                let window = UIWindow(windowScene: scene)
                window.rootViewController = UIHostingController(rootView: NavigationStack {
                    FolderView(model: model, profile: profile, requestedPath: "/bench")
                })
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
                func find<T: UIView>(_ view: UIView, _ type: T.Type) -> T? {
                    (view as? T) ?? view.subviews.lazy.compactMap { find($0, type) }.first
                }
                func total(_ c: UICollectionView) -> Int { (0..<c.numberOfSections).reduce(0) { $0 + c.numberOfItems(inSection: $1) } }
                let deadline = ContinuousClock.now + .seconds(120)
                while (find(window, UICollectionView.self)?.visibleCells.isEmpty ?? true), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
                let collection = try XCTUnwrap(find(window, UICollectionView.self))
                let bar = try XCTUnwrap(find(window, UISearchBar.self))
                while total(collection) != expectedRows(""), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
                XCTAssertEqual(total(collection), expectedRows(""), "The whole folder is listed before filtering")
                try await Task.sleep(for: .milliseconds(measuring ? 800 : 50))
                let frames = FrameSampler(); frames.start(); defer { frames.stop() }
                for (name, query) in [("narrow", ".md"), ("clear", ""), ("wide", "1"), ("clear2", "")] {
                    let expected = expectedRows(query)
                    frames.reset()
                    let started = ContinuousClock.now
                    bar.text = query
                    bar.delegate?.searchBar?(bar, textDidChange: query)
                    // Hosted runners are slow; this bound only ends a run whose filter never applies.
                    let limit = ContinuousClock.now + .seconds(60)
                    while total(collection) != expected, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(2)) }
                    guard total(collection) == expected else {
                        XCTFail("\(name): the list shows \(total(collection)) rows, not the \(expected) its filter gives")
                        return
                    }
                    recorder.add("filter.\(name).\(size)", value: started.elapsedMilliseconds)
                    try await Task.sleep(for: .milliseconds(measuring ? 400 : 20))
                    recorder.add("filter.\(name).longestFrame.\(size)", value: frames.longestGapMilliseconds)
                    recorder.add("filter.\(name).rows.\(size)", value: Double(total(collection)), unit: "rows")
                }
            }
        }
        recorder.flush()
    }

    /// The folder screen while a large folder is still arriving: rows appear, then grow to the whole folder.
    @MainActor func testFolderScreenArriving() async throws {
        let recorder = BenchmarkRecorder(label: environment["REMOTEFILES_BENCHMARK_LABEL"] ?? "unlabelled")
        let sizes = (environment["REMOTEFILES_BENCHMARK_SCREEN_SIZES"] ?? (measuring ? "10000,50000" : "1000")).split(separator: ",").compactMap { Int($0) }
        for size in sizes {
            let service = BenchmarkArrivingFolderService(entries: BenchmarkData.entries(count: size))
            for _ in 0..<runs {
                let model = try AppModel(directory: temporaryURL(), fileService: service)
                let profile = ConnectionProfile(name: "Bench", host: "fixture.invalid", username: "bench", identityID: UUID(), startingDirectory: "/bench")
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let previous = scene.windows.first { $0.isKeyWindow }
                let window = UIWindow(windowScene: scene)
                let started = ContinuousClock.now
                window.rootViewController = UIHostingController(rootView: NavigationStack {
                    FolderView(model: model, profile: profile, requestedPath: "/bench")
                })
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
                let frames = FrameSampler()
                frames.start()
                defer { frames.stop() }
                func list() -> UICollectionView? {
                    func find(_ view: UIView) -> UICollectionView? {
                        (view as? UICollectionView) ?? view.subviews.lazy.compactMap(find).first
                    }
                    return find(window)
                }
                let deadline = ContinuousClock.now + .seconds(120)
                while (list()?.visibleCells.isEmpty ?? true), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
                recorder.add("arriving.firstRows.\(size)", value: started.elapsedMilliseconds)
                while model.cachedListing(profile.id, path: "/bench") == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
                recorder.add("arriving.complete.\(size)", value: started.elapsedMilliseconds)
                try await Task.sleep(for: .milliseconds(measuring ? 200 : 10))
                recorder.add("arriving.longestFrame.\(size)", value: frames.longestGapMilliseconds)
                recorder.add("arriving.hitches.\(size)", value: Double(frames.hitches), unit: "frames")
            }
        }
        recorder.flush()
    }

    /// A batch of uploads landing in a folder on screen, still and while it is scrolled: when the first and the
    /// last of them show, how often the rows are replaced, and what that costs the main thread. By default a
    /// stand-in server takes as long to list a folder and take a file as one 40 ms away did. With
    /// `REMOTEFILES_BENCHMARK_ARRIVALS_PORT`, a route to the OpenSSH fixture, the app's own connections are used.
    @MainActor func testFolderScreenWhileFilesArrive() async throws {
        let recorder = BenchmarkRecorder(label: environment["REMOTEFILES_BENCHMARK_LABEL"] ?? "unlabelled")
        let sizes = (environment["REMOTEFILES_BENCHMARK_SCREEN_SIZES"] ?? (measuring ? "100,2000,10000" : "100")).split(separator: ",").compactMap { Int($0) }
        let uploads = Int(environment["REMOTEFILES_BENCHMARK_ARRIVALS"] ?? "") ?? (measuring ? 20 : 3)
        let port = environment["REMOTEFILES_BENCHMARK_ARRIVALS_PORT"].flatMap { Int($0) }
        let drops = environment["REMOTEFILES_BENCHMARK_ARRIVALS_DROP"] == "1"
        let modes = (environment["REMOTEFILES_BENCHMARK_ARRIVALS_MODES"] ?? "still,scrolling").split(separator: ",").map(String.init)
        for size in sizes {
            for (mode, _) in modes.flatMap({ mode in (0..<runs).map { (mode, $0) } }) {
                let name = "\(mode).\(size)", folder: String, model: AppModel, profile: ConnectionProfile
                if let port {
                    let fixture = try OpenSSHFixture(port: port), stores = try OpenSSHStores(fixture: fixture)
                    let key = try await stores.identity.generate(name: "Arrivals")
                    try fixture.authorize(key.publicKey)
                    let created = fixture.files + "/arrivals-" + UUID().uuidString
                    try FileManager.default.createDirectory(atPath: created, withIntermediateDirectories: false)
                    for index in 0..<size { FileManager.default.createFile(atPath: created + "/IMG_\(10_000 + index) holiday.jpg", contents: nil) }
                    folder = try XCTUnwrap(realpath(created, nil).map { path in defer { free(path) }; return String(cString: path) })
                    profile = ConnectionProfile(name: "Bench", host: "127.0.0.1", port: port, username: fixture.username,
                                                identityID: key.id, startingDirectory: folder)
                    model = try AppModel(directory: temporaryURL(), identities: stores.identity)
                    await model.load()
                    model.metadata.identities = [key]
                    let publicKey = try String(contentsOfFile: fixture.directory + "/host.pub", encoding: .utf8)
                    try await model.trust.trustUnknown(endpoint: HostEndpoint(host: "127.0.0.1", port: port),
                                                       key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: publicKey)))
                } else {
                    folder = "/bench"
                    profile = ConnectionProfile(name: "Bench", host: "fixture.invalid", username: "bench", identityID: UUID(), startingDirectory: folder)
                    model = try AppModel(directory: temporaryURL(), fileService: BenchmarkReceivingFolderService(size: size, paced: measuring))
                    await model.load()
                }
                model.metadata.connections = [profile]
                try await model.saveAndLoad()
                model.routes = [.folder(profile.id, folder)]
                let window = try TestWindow.show(NavigationStack { FolderView(model: model, profile: profile, requestedPath: folder) })
                defer { window.close() }
                func list() -> UICollectionView? { window.views(UICollectionView.self).first }
                func rows() -> Int { list().map { list in (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) } } ?? 0 }
                try await waitUntil("\(size) rows, has \(rows())") { rows() == size }
                try await Task.sleep(for: .milliseconds(measuring ? 1_500 : 50))
                let staged = temporaryURL()
                try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
                let files = (0..<uploads).map { staged.appendingPathComponent("UP_\($0).txt") }
                for file in files { try Data(repeating: 65, count: 20_000).write(to: file) }
                let queue = try XCTUnwrap(model.transfers)
                func landed() -> Int { queue.items.filter { $0.state == .completed }.count }
                let bytes = Self.received(), frames = FrameSampler(), turns = MainThreadMeter()
                frames.start(); turns.start()
                defer { frames.stop(); turns.stop() }
                let started = ContinuousClock.now
                await model.enqueueUploads(files, to: profile, directory: folder)
                var first: Double?, last = started, count = 0, shown = size, replacements = 0, dropped = false
                let limit = ContinuousClock.now + .seconds(240)
                // Everything has landed, or failed with the connection, and the list has caught up.
                while queue.items.contains(where: \.isPending) || shown != size + landed() {
                    guard ContinuousClock.now < limit else { XCTFail("\(name): \(landed()) landed and \(shown - size) show"); break }
                    if mode == "scrolling", let list = list() {
                        let end = max(0, list.contentSize.height - list.bounds.height), next = list.contentOffset.y + 32
                        list.setContentOffset(CGPoint(x: 0, y: next > end ? 0 : next), animated: false)
                    }
                    try await Task.sleep(for: .milliseconds(8))
                    if landed() != count { count = landed(); last = .now }
                    let now = rows()
                    if now != shown { replacements += 1; shown = now; if first == nil { first = started.elapsedMilliseconds } }
                    if drops, !dropped, count == uploads / 4 {
                        dropped = true // The relay closes every connection once when it sees this file.
                        FileManager.default.createFile(atPath: try OpenSSHFixture().directory + "/drop", contents: nil)
                    }
                }
                let late = last.elapsedMilliseconds, whole = started.elapsedMilliseconds
                // The last replacement is laid out and drawn after the list first counts its rows.
                try await Task.sleep(for: .milliseconds(measuring ? 400 : 20))
                turns.stop(); frames.stop()
                if !drops { XCTAssertEqual(landed(), uploads, name) }
                recorder.add("arrivals.firstVisible.\(name)", value: first ?? whole)
                recorder.add("arrivals.lastVisible.\(name)", value: late)
                recorder.add("arrivals.batch.\(name)", value: whole - late)
                recorder.add("arrivals.replacements.\(name)", value: Double(replacements), unit: "times")
                recorder.add("arrivals.landed.\(name)", value: Double(landed()), unit: "files")
                recorder.add("arrivals.mainCPU.\(name)", value: turns.cpuMilliseconds)
                recorder.add("arrivals.mainBusy.\(name)", value: turns.busyMilliseconds)
                recorder.add("arrivals.longestTurn.\(name)", value: turns.longestMilliseconds)
                recorder.add("arrivals.longestFrame.\(name)", value: frames.longestGapMilliseconds)
                recorder.add("arrivals.missedShare.\(name)", value: frames.missedShare * 100, unit: "%")
                XCTAssertEqual(rows(), size + landed(), "\(name): the folder ends with what landed")
                if let bytes, let after = Self.received() { recorder.add("arrivals.receivedKiB.\(name)", value: Double(after - bytes) / 1_024, unit: "KiB") }
                if port != nil { await model.disconnect(); try? FileManager.default.removeItem(atPath: folder) }
            }
        }
        recorder.flush()
    }
    /// Bytes the relay in front of the fixture has passed towards the app, when it counts them.
    private static func received() -> Int? {
        ProcessInfo.processInfo.environment["REMOTEFILES_BENCHMARK_ARRIVALS_TOTALS"].flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
            .flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) }?.filter { $0.key.hasSuffix("-down") }.values.reduce(0, +)
    }
    #endif
}

// MARK: - Inputs

enum BenchmarkData {
    private struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
    private static let words = ["report", "summary", "IMG", "notes", "backup", "index", "Final", "draft", "main", "config", "data", "résumé",
                                "東京", "café", "Übersicht", "log", "test", "archive", "photo", "invoice"]
    private static let suffixes = ["md", "txt", "JPG", "png", "swift", "py", "json", "log", "pdf", "mp4", "tar.gz", "html", "svg", "pem", "csv"]

    /// The same mixed folder each time: about a tenth folders, 2% links, 3% hidden, 15% with non-ASCII
    /// names, in the order a server's directory stream might give them.
    static func entries(count: Int, parent: String = "/bench") -> [RemoteEntry] {
        var generator = Generator(state: 0x5EED)
        return (0..<count).map { index in
            let word = words[Int(generator.next() % UInt64(words.count))]
            let roll = generator.next() % 100
            let hidden = generator.next() % 100 < 3 ? "." : ""
            let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(generator.next() % 94_000_000))
            if roll < 10 {
                let name = "\(hidden)\(word) folder \(index)"
                return RemoteEntry(name: name, path: parent + "/" + name, kind: .directory, modifiedAt: date)
            }
            let suffix = suffixes[Int(generator.next() % UInt64(suffixes.count))]
            let name = "\(hidden)\(word)-\(index).\(suffix)"
            if roll < 12 {
                let target = RemoteEntry(name: name, path: "/target/" + name, kind: .file, size: 1024, modifiedAt: date)
                return RemoteEntry(name: name, path: parent + "/" + name, kind: .symlink, modifiedAt: date, link: .target(target))
            }
            let size = UInt64(1) << (generator.next() % 34)
            return RemoteEntry(name: name, path: parent + "/" + name, kind: .file, size: size + generator.next() % size, modifiedAt: date)
        }
    }
}

/// Keeps the optimizer from removing the work being timed.
@inline(never) func blackHole(_ value: Int) { BenchmarkSink.value &+= value }
enum BenchmarkSink { nonisolated(unsafe) static var value = 0 }

enum BenchmarkMemory {
    static func heapInUse() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return stats.size_in_use
    }
    /// User and system CPU this process has used, in milliseconds.
    static func processCPU() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func milliseconds(_ time: timeval) -> Double { Double(time.tv_sec) * 1000 + Double(time.tv_usec) / 1000 }
        return milliseconds(usage.ru_utime) + milliseconds(usage.ru_stime)
    }
    /// What the system counts against the app.
    static func footprint() -> Int { Int(taskInfo()?.phys_footprint ?? 0) }
    /// The most the system has ever counted against this process. The kernel keeps it, so nothing is
    /// missed between samples, but it never goes down: only the first large thing a process does can use it.
    static func lifetimePeakFootprint() -> Int { Int(taskInfo()?.ledger_phys_footprint_peak ?? 0) }
    private static func taskInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info : nil
    }
}

extension ContinuousClock.Instant {
    var elapsedMilliseconds: Double {
        let elapsed = ContinuousClock.now - self
        return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
    }
}

final class BenchmarkRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let label: String
    private var samples: [String: (unit: String, values: [Double])] = [:]
    private var order: [String] = []
    init(label: String) { self.label = label }

    func add(_ scenario: String, value: Double, unit: String = "ms") {
        lock.lock(); defer { lock.unlock() }
        if samples[scenario] == nil { order.append(scenario); samples[scenario] = (unit, []) }
        samples[scenario]?.values.append(value)
    }
    func time(_ scenario: String, runs: Int, _ body: () throws -> Void) throws {
        for _ in 0..<runs {
            let started = ContinuousClock.now
            try body()
            add(scenario, value: started.elapsedMilliseconds)
        }
    }
    func timeAsync(_ scenario: String, runs: Int, _ body: () async throws -> Void) async throws {
        for _ in 0..<runs {
            let started = ContinuousClock.now
            try await body()
            add(scenario, value: started.elapsedMilliseconds)
        }
    }
    /// The most heap memory in use while `body` ran, above where it started, sampled every 5 ms. The
    /// footprint isn't used here because it hardly moves once earlier work has grown the allocator.
    func peakFootprint(_ scenario: String, _ body: () async throws -> Void) async throws {
        let start = BenchmarkMemory.heapInUse()
        let sampler = Task.detached(priority: .high) { () -> Int in
            var peak = start
            while !Task.isCancelled {
                peak = max(peak, BenchmarkMemory.heapInUse())
                try? await Task.sleep(for: .milliseconds(5))
            }
            return peak
        }
        do {
            try await body()
        } catch {
            sampler.cancel()
            _ = await sampler.value
            throw error
        }
        sampler.cancel()
        add(scenario, value: Double(await sampler.value - start) / 1_048_576, unit: "MB")
    }
    /// Heap bytes the result keeps alive, repeated because the allocator's numbers move a little.
    func retainedBytes<T>(_ scenario: String, runs: Int = 3, _ make: () -> T) throws {
        for _ in 0..<runs {
            let before = BenchmarkMemory.heapInUse()
            let value = make()
            let after = BenchmarkMemory.heapInUse()
            withExtendedLifetime(value) {}
            add(scenario, value: Double(after - before), unit: "bytes")
        }
    }
    func deriveThroughput(from scenario: String, bytes: Double) {
        lock.lock()
        let values = samples[scenario]?.values ?? []
        lock.unlock()
        for milliseconds in values { add(scenario + ".throughput", value: bytes / 1_048_576 / (milliseconds / 1000), unit: "MiB/s") }
    }
    func flush() {
        lock.lock(); defer { lock.unlock() }
        let output = ProcessInfo.processInfo.environment["REMOTEFILES_BENCHMARK_OUTPUT"]
        var lines = ""
        for scenario in order {
            guard let sample = samples[scenario] else { continue }
            let object: [String: Any] = ["label": label, "scenario": scenario, "unit": sample.unit, "samples": sample.values]
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  let line = String(data: data, encoding: .utf8) else { continue }
            print("BENCHJSON " + line)
            lines += line + "\n"
        }
        if let output, let handle = FileHandle(forWritingAtPath: output) ?? {
            FileManager.default.createFile(atPath: output, contents: nil)
            return FileHandle(forWritingAtPath: output)
        }() {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(lines.utf8))
            try? handle.close()
        }
    }
}

/// When an offline save first reported a finished file, and how many reports it made.
private final class OfflineProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let started = ContinuousClock.now
    private var first: Double?, count = 0, done = false
    var firstFile: Double? { lock.lock(); defer { lock.unlock() }; return first }
    var updates: Int { lock.lock(); defer { lock.unlock() }; return count }
    var finished: Bool { lock.lock(); defer { lock.unlock() }; return done }
    func record(_ progress: OfflineFolderProgress) {
        lock.lock(); defer { lock.unlock() }
        count += 1
        if first == nil, progress.files > 0 { first = started.elapsedMilliseconds }
    }
    func finish() { lock.lock(); done = true; lock.unlock() }
}

/// Offline transfer policies a benchmark can switch between in one process: `current` as shipped,
/// `ahead` followed by how many folders are listed ahead, or `shared` followed by how many files share the channel at once.
enum OfflineBenchmarkArm {
    static func apply(_ name: String) throws {
        if name == "current" {
            OfflineFolderDownload.concurrentFiles = 16; OfflineFolderDownload.listingsAhead = 4
            return
        }
        // Folders listed ahead of the walk, with files as shipped.
        if name.hasPrefix("ahead"), let count = Int(name.dropFirst(5)), count >= 0 {
            OfflineFolderDownload.concurrentFiles = 16; OfflineFolderDownload.listingsAhead = count
            return
        }
        if name.hasPrefix("shared"), let count = Int(name.dropFirst(6)), count > 0 {
            OfflineFolderDownload.concurrentFiles = count
            return
        }
        throw XCTSkip("No offline arm called \(name)")
    }
}

@MainActor private final class MainActorCounter {
    private(set) var count = 0
    func add() { count += 1 }
}

#if os(iOS)
private actor BenchmarkFolderService: FakeFileService {
    private let entries: [RemoteEntry]
    init(entries: [RemoteEntry]) { self.entries = entries }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { .init(path: path, entries: entries) }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        .init(name: RemotePath.name(of: path), path: path, kind: .directory)
    }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { Data() }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        throw RemoteFileError.unavailable("Not used")
    }
}

/// Delivers a folder a hundred entries at a time, as OpenSSH does, at a pace that takes a second or two.
private actor BenchmarkArrivingFolderService: FakeFileService, ProgressiveFolderListing {
    private let entries: [RemoteEntry]
    init(entries: [RemoteEntry]) { self.entries = entries }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { .init(path: path, entries: entries) }
    func listDirectory(profile: ConnectionProfile, path: String,
                       partial: @escaping @Sendable (DirectorySnapshot) -> Void) async throws -> DirectorySnapshot {
        var delivered = 0
        while delivered < entries.count {
            delivered = min(entries.count, delivered + max(800, entries.count / 40))
            partial(.init(path: path, entries: Array(entries[..<delivered])))
            try await Task.sleep(for: .milliseconds(40))
        }
        return .init(path: path, entries: entries)
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        .init(name: RemotePath.name(of: path), path: path, kind: .directory)
    }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { Data() }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        throw RemoteFileError.unavailable("Not used")
    }
}

/// A folder that takes uploads. Listing it and sending a file take about as long as they did over OpenSSH
/// 40 ms away: 0.1 s to list 100 names, 0.3 s for 2,000, 1 s for 10,000, and 0.28 s a file.
private actor BenchmarkReceivingFolderService: FakeFileService, BackgroundFolderListing, RemoteFileUploading {
    private var entries: [RemoteEntry]
    private let paced: Bool
    init(size: Int, paced: Bool) {
        entries = (0..<size).map { .init(name: "IMG_\(10_000 + $0) holiday.jpg", path: "/bench/IMG_\(10_000 + $0) holiday.jpg", kind: .file, size: 0) }
        self.paced = paced
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { .init(path: path, entries: entries) }
    func listDirectoryInBackground(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot? {
        let found = DirectorySnapshot(path: path, entries: entries)
        if paced { try await Task.sleep(for: .milliseconds(90 + entries.count * 9 / 100)) }
        return found
    }
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let version = try await source.describe()
        await started(version, 0)
        if paced { try await Task.sleep(for: .milliseconds(280)) }
        try await source.send(from: 0, expecting: version) { _ in }
        let entry = RemoteEntry(name: request.name, path: request.directory + "/" + request.name, kind: .file, size: version.size)
        entries.append(entry)
        return entry
    }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {}
}

/// The main thread's processor time, and how long its run loop's turns took: the longest is the longest the
/// screen could not answer a touch.
@MainActor private final class MainThreadMeter {
    private var observer: CFRunLoopObserver?
    private var woke: ContinuousClock.Instant?
    private var startedCPU = 0.0
    private(set) var cpuMilliseconds = 0.0, busyMilliseconds = 0.0, longestMilliseconds = 0.0
    func start() {
        startedCPU = Self.cpu()
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, .max) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                if activity == .afterWaiting { self.woke = .now }
                else if let woke = self.woke {
                    let turn = woke.elapsedMilliseconds
                    self.busyMilliseconds += turn; self.longestMilliseconds = max(self.longestMilliseconds, turn); self.woke = nil
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
    func stop() {
        guard let observer else { return }
        CFRunLoopObserverInvalidate(observer); self.observer = nil
        cpuMilliseconds = Self.cpu() - startedCPU
    }
    private static func cpu() -> Double {
        var info = thread_basic_info(), count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(pthread_mach_thread_np(pthread_self()), thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds + info.system_time.seconds) * 1_000 + Double(info.user_time.microseconds + info.system_time.microseconds) / 1_000
    }
}

/// Records the gaps between display frames on the main run loop.
@MainActor private final class FrameSampler: NSObject {
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var gaps: [Double] = []
    func start() {
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        // An iPhone holds a display link to 60 Hz unless the app's Info.plist sets
        // CADisableMinimumFrameDurationOnPhone, which a benchmark build can add. See docs/PERFORMANCE.md.
        let requested = ProcessInfo.processInfo.environment["REMOTEFILES_BENCHMARK_FRAME_RATE"].flatMap { Float($0) }
        let fastest = min(requested ?? .infinity, Float(UIScreen.main.maximumFramesPerSecond))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: fastest / 2, maximum: fastest, preferred: fastest)
        link.add(to: .main, forMode: .common)
        self.link = link
    }
    func stop() { link?.invalidate(); link = nil }
    func reset() { gaps.removeAll(); last = 0 }
    @objc private func tick(_ link: CADisplayLink) {
        if last > 0 { gaps.append((link.timestamp - last) * 1000) }
        last = link.timestamp
    }
    var longestGapMilliseconds: Double { gaps.max() ?? 0 }
    /// Frames that took at least one refresh longer than most did. At 120 Hz a 16.7 ms frame is one of
    /// these but not a hitch below, which looks for twice the usual.
    var missedShare: Double {
        let typical = percentile(0.5)
        return gaps.isEmpty ? 0 : Double(gaps.filter { $0 > typical * 1.5 }.count) / Double(gaps.count)
    }
    /// Frames that took more than twice as long as most frames did.
    var hitches: Int {
        let typical = percentile(0.5)
        return gaps.filter { $0 > typical * 2 + 1 }.count
    }
    func percentile(_ value: Double) -> Double {
        guard !gaps.isEmpty else { return 0 }
        let sorted = gaps.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * value))]
    }
}
#endif
