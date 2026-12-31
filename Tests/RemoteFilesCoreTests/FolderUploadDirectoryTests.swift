import Foundation
import NIOSSH
import XCTest
@testable import RemoteFilesCore

@MainActor
final class FolderUploadDirectoryTests: XCTestCase {
    private typealias Call = UploadDirectoryServer.Call

    private func start(_ paths: [String], on server: UploadDirectoryServer) throws
        -> (FolderTransferManager, FolderTransfer, FolderLocal) {
        let source = try temporaryFolder(), directory = temporaryURL()
        for path in paths {
            try FileManager.default.createDirectory(at: source.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let key = try NIOSSHPublicKey(openSSHPublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl")
        let profile = ConnectionProfile(name: "Folder", host: "folder.invalid", username: "user",
                                        identityID: UUID(), startingDirectory: "/srv")
        let job = FolderTransfer(profile: profile, name: "Bundle", remotePath: "/srv/Bundle", direction: .upload,
                                 trusted: ServerHostKeys(destination: try HostKeyDetails(publicKey: key)))
        let manager = try FolderTransferManager(directory: directory)
        manager.setForeground(true, sceneID: UUID())
        try manager.start(job, source: source, service: server)
        addTeardownBlock { @MainActor in
            if let active = manager.activeID { manager.cancel(active) }
            await server.unblock()
            try await waitUntil { manager.activeID == nil }
        }
        return (manager, job, FolderLocal(root: directory, job: job))
    }

    private func drained(_ manager: FolderTransferManager) async throws -> FolderTransfer {
        try await waitUntil { manager.activeID == nil }
        let result = try XCTUnwrap(manager.items.first)
        try result.validate()
        return result
    }

    func testOnlyConsistentRootDelaysWidenCreationAndCancellationKeepsEveryAcknowledgement() async throws {
        for (lookup, followUp, width) in [(2, 2, 8), (40, 55, 8), (10, 11, 32), (40, 42, 64)] {
            let paths = (0..<(width + 3)).map { "sibling-\($0)" }
            let server = UploadDirectoryServer(delay: (lookup, followUp), holding: Set(paths.map(Call.established)))
            let (manager, job, locations) = try start(paths, on: server)
            try await waitUntil("the expected \(width) marker acknowledgements") { await server.held >= width }
            let held = await server.held
            XCTAssertEqual(held, width)
            manager.cancel(job.id)
            XCTAssertEqual(manager.activeID, job.id)
            XCTAssertThrowsError(try manager.remove(job.id))
            await server.unblock()
            let stopped = try await drained(manager)
            XCTAssertEqual(stopped.state, .cancelled)
            let markers = await server.markers
            XCTAssertEqual(markers.count, width + 1, "Only the root and the issued cohort")
            let store = try FolderLedger(directory: locations.ledger, create: false)
            defer { try? store.close() }
            XCTAssertEqual(try store.totals().completedDirectories, markers.count)
            for (path, id) in markers {
                let member = try XCTUnwrap(store.member(path: path))
                XCTAssertEqual(member.id, id)
                XCTAssertEqual(member.state, .complete)
            }
        }
    }

    func testAmbiguousSiblingsAreCheckedTogetherBeforeAnyExclusiveRetry() async throws {
        let marked = (0..<9).map { "marked-\($0)" }
        let missing = (0..<9).map { "absent-\($0)" }
        let paths = marked + missing
        let server = UploadDirectoryServer(refusing: Set(marked.map(Call.established) + missing.map(Call.create)))
        let (manager, _, _) = try start(paths + ["marked-0/child", "absent-0/child"], on: server)
        let failed = try await drained(manager)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.failed, paths.count)
        let original = await server.markers
        XCTAssertEqual(Set(original.keys), Set(marked + [""]))

        await server.restart(holding: Set(paths.map(Call.confirm)))
        try manager.start(failed, source: nil, service: server)
        try await waitUntil("the ordinary retry window") { await server.held >= 16 }
        let held = await server.held
        XCTAssertEqual(held, 16)
        await server.unblock(except: .confirm("marked-0"))
        try await waitUntil("all independent probes, including later siblings") {
            await server.calls.count == paths.count + 1
        }
        let before = await server.calls
        XCTAssertEqual(Set(before), Set((paths + [""]).map(Call.confirm)))
        await server.unblock()
        let done = try await drained(manager)
        XCTAssertEqual(done.state, .completed, done.message ?? "")
        let calls = await server.calls, remaining = await server.markers
        let new = missing + ["marked-0/child", "absent-0/child"]
        XCTAssertEqual(calls.filter(\.isCreation).count, new.count)
        XCTAssertTrue(new.allSatisfy { calls.contains(.create($0)) })
        XCTAssertTrue(remaining.isEmpty)
    }

    func testRetryProbeErrorPreservesConfirmedMarkersAndDoesNotCreateMissingPeers() async throws {
        let marked = (0..<17).map { "marked-\($0)" }
        let paths = marked + ["absent", "denied"]
        let server = UploadDirectoryServer(refusing: Set(marked.map(Call.established) + [.create("absent"), .create("denied")]))
        let (manager, _, locations) = try start(paths, on: server)
        let failed = try await drained(manager)
        XCTAssertEqual(failed.failed, paths.count)
        await server.restart(holding: [.confirm("denied")], refusing: [.confirm("denied")])
        try manager.start(failed, source: nil, service: server)
        try await waitUntil("the root and every sibling have been checked") {
            await server.calls.count >= paths.count + 1
        }
        await server.unblock()
        let stopped = try await drained(manager)
        XCTAssertEqual(stopped.state, .failed)
        let calls = await server.calls
        XCTAssertEqual(Set(calls), Set((paths + [""]).map(Call.confirm)))
        let store = try FolderLedger(directory: locations.ledger, create: false)
        defer { try? store.close() }
        for path in marked { XCTAssertEqual(try store.member(path: path)?.state, .complete) }
        for path in ["absent", "denied"] { XCTAssertEqual(try store.member(path: path)?.state, .failed) }
    }

    func testSlowCompletedMarkerDoesNotBlockOtherPagesButStillFencesEveryMutation() async throws {
        let paths = (0..<130).map { "complete-\($0)" }
        let server = UploadDirectoryServer(refusing: [.create("retry")])
        let (manager, _, _) = try start(paths + ["retry"], on: server)
        let failed = try await drained(manager)
        XCTAssertEqual(failed.failed, 1)
        await server.restart(holding: [.confirm("")])
        try manager.start(failed, source: nil, service: server)
        try await waitUntil("later pages can finish while the first marker is pending") {
            await server.calls.count == paths.count + 1
        }
        await server.replaceRoot()
        await server.unblock()
        let result = try await drained(manager)
        XCTAssertEqual(result.state, .failed)
        let calls = await server.calls
        XCTAssertEqual(calls.count, paths.count + 1)
        XCTAssertEqual(Set(calls), Set((paths + [""]).map(Call.confirm)))
    }

    func testRetirementRefillsAcrossPagesAndRetriesOnlyAfterTheSealingCheckpoint() async throws {
        let paths = (0..<130).map { "empty-\($0)" }
        let releases = Set((paths + [""]).map(Call.release))
        let server = UploadDirectoryServer(delay: (40, 42), holding: releases, refusing: [.release("")])
        let (manager, _, locations) = try start(paths, on: server)
        try await waitUntil("bounded parallel marker retirement") { await server.held >= 64 }
        let held = await server.held
        XCTAssertEqual(held, 64)
        let queue = locations.directory.deletingLastPathComponent().appendingPathComponent("folders.json")
        let saved = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: Data(contentsOf: queue))
        XCTAssertEqual(saved.items.first?.sealing, true)
        await server.unblock(except: .release(""))
        try await waitUntil("the held root does not block later pages") { await server.markers.count == 1 }
        await server.unblock()
        let failed = try await drained(manager)
        XCTAssertTrue(failed.sealing)
        XCTAssertEqual(failed.state, .failed)
        let left = await server.markers
        XCTAssertEqual(Set(left.keys), [""])

        await server.restart()
        try manager.start(failed, source: nil, service: server)
        let done = try await drained(manager)
        XCTAssertEqual(done.state, .completed, done.message ?? "")
        let calls = await server.calls, remaining = await server.markers
        XCTAssertEqual(Set(calls), releases)
        XCTAssertEqual(calls.count, releases.count)
        XCTAssertTrue(remaining.isEmpty)
    }
}

/// Real capture, journal and foreground owner. Hold selected replies on a
/// directory-only server so ordering assertions do not depend on a timer.
private actor UploadDirectoryServer: FolderTransferService, FolderTransferTimingReporting {
    enum Call: Hashable, Sendable {
        case create(String), established(String), confirm(String), release(String)
        var isCreation: Bool {
            if case .create = self { return true }
            return false
        }
    }

    nonisolated let folderTiming = FolderTransferTiming()
    private let delay: (Int, Int)?
    private var holding: Set<Call>
    private var refusing: Set<Call>
    private var waiting: [Call: CheckedContinuation<Void, Never>] = [:]
    private var directories: Set<String> = []
    private(set) var calls: [Call] = []
    private(set) var markers: [String: UUID] = [:]
    var held: Int { waiting.count }

    init(delay: (Int, Int)? = nil, holding: Set<Call> = [], refusing: Set<Call> = []) {
        self.delay = delay
        self.holding = holding
        self.refusing = refusing
    }

    func restart(holding: Set<Call> = [], refusing: Set<Call> = []) {
        XCTAssertTrue(waiting.isEmpty)
        self.holding = holding
        self.refusing = refusing
        calls.removeAll()
    }

    func replaceRoot() { XCTAssertNotNil(markers.removeValue(forKey: "")) }

    func unblock(except kept: Call? = nil) {
        holding = holding.filter { $0 == kept }
        for call in Array(waiting.keys) where call != kept { waiting.removeValue(forKey: call)?.resume() }
    }

    private func reach(_ call: Call) async throws {
        calls.append(call)
        if holding.remove(call) != nil { await withCheckedContinuation { waiting[call] = $0 } }
        if refusing.remove(call) != nil { throw RemoteFileError.permissionDenied }
    }

    private func relative(_ path: String) throws -> String {
        if path == "/srv/Bundle" { return "" }
        let prefix = "/srv/Bundle/"
        guard path.utf8.starts(with: prefix.utf8) else { throw RemoteFileError.invalidPath }
        return String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    }

    func prepare(_ job: FolderTransfer) async throws { XCTAssertEqual(job.remotePath, "/srv/Bundle") }

    func create(_ path: String) async throws {
        let key = try relative(path)
        try await reach(.create(key))
        try Task.checkCancellation()
        if !key.isEmpty {
            let parent = try relative(RemotePath.parent(of: path))
            XCTAssertNotNil(markers[parent], "A child cannot precede its parent marker")
        }
        guard directories.insert(key).inserted else { throw RemoteUploadError.destinationExists(key) }
    }

    func establish(_ path: String, id: UUID) async throws {
        let key = try relative(path)
        XCTAssertTrue(directories.contains(key))
        XCTAssertNil(markers[key])
        markers[key] = id
        if key.isEmpty, let delay {
            folderTiming.record(lookup: .milliseconds(delay.0), followUp: .milliseconds(delay.1))
        }
        // Acknowledgements can arrive while cancellation is draining.
        try await reach(.established(key))
    }

    func confirm(_ path: String, id: UUID) async throws -> Bool {
        let key = try relative(path)
        try await reach(.confirm(key))
        guard directories.contains(key) else { throw RemoteFileError.notFound }
        return markers[key] == id
    }

    func release(_ path: String, id: UUID) async throws {
        let key = try relative(path)
        try await reach(.release(key))
        try Task.checkCancellation()
        guard let marker = markers[key] else { return }
        XCTAssertEqual(marker, id)
        markers[key] = nil
    }

    func finish() async { XCTAssertTrue(waiting.isEmpty) }

    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        throw FolderTransferFailure.invalid
    }
    func details(_ path: String) async throws -> TransferSourceVersion { throw FolderTransferFailure.invalid }
    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry { throw FolderTransferFailure.invalid }
    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        throw FolderTransferFailure.invalid
    }
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult] {
        throw FolderTransferFailure.invalid
    }
}
