import Crypto
import Darwin
import Foundation
import NIOSSH
import XCTest
@testable import RemoteFilesCore

/// End-to-end folder jobs against the disposable server from scripts/test-openssh.sh.
/// Only fixture setup, fault injection and independent verification use the host filesystem.
@MainActor
final class FolderTransferIntegrationTests: XCTestCase {
    private let scene = UUID()

    func testBothDirectionsPreserveExactNamesContentsAndEmptyFoldersAndSkipLinksAndPipes() async throws {
        try await roundTrip(on: server())
    }

    #if os(macOS)
    func testBothDirectionsOnAOneChannelServer() async throws {
        let (port, log) = try await startLimitedSSHD(sessions: 1)
        try await roundTrip(on: server(port: port))
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("no more sessions"),
                      "The server must actually have refused a second channel")
    }

    func testRestoredMissingSizesShareTheOnlySlotWithDownloadsAcrossPages() async throws {
        let (port, log) = try await startLimitedSSHD(sessions: 1)
        let server = try await server(port: port), store = try temporaryFolder()
        let remote = server.root.appendingPathComponent("reports", isDirectory: true)
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: false)
        let members = (0..<132).map { FolderMember(path: "report-\($0)", kind: .file) }
        for (index, member) in members.enumerated() {
            try Data(repeating: UInt8(index), count: index).write(to: remote.appendingPathComponent(member.path))
        }
        let expected = try Tree(remote)
        // Model a stop after a complete listing without SIZE. A second page
        // needs the metadata slot back after the first 128 rows are staged.
        let job = FolderTransfer(profile: server.profile, name: "reports", remotePath: remote.path, direction: .download,
                                 state: .paused, files: members.count, discoveryComplete: true, prepared: true, trusted: server.keys)
        let local = FolderLocal(root: store, job: job)
        try local.create()
        let ledger = try FolderLedger(directory: local.ledger, create: true)
        var root = FolderMember(path: "", kind: .directory)
        try ledger.apply(inserting: [root])
        root.versionSize = try local.stageDirectory(root)
        root.state = .started
        try ledger.apply(replacing: [root])
        try local.publishDirectory(root, parent: local.downloadParent(of: root, in: ledger))
        try ledger.discover(members, in: root, pass: UUID(), finishing: true)
        try ledger.close()
        try JSONEncoder().encode(SavedQueue(revision: 1, items: [job]))
            .write(to: store.appendingPathComponent("folders.json"), options: [.atomic, .protected])

        // A regular file becomes an alias while stopped. Reject the early
        // REALPATH, drain its STAT and continue on the same private login.
        let changed = members[7], alias = remote.appendingPathComponent(changed.path)
        let bytes = try Data(contentsOf: alias)
        let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: alias.path)[.modificationDate] as? Date)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: remote.appendingPathComponent(members[6].path))
        let manager = try foregroundManager(reopening: store)
        let transport = FolderSFTPService(job, server.service)
        try manager.start(job, source: nil, service: transport)
        let first = try await drained(manager, job.id, expecting: .failed)
        XCTAssertEqual(first.completedFiles, members.count - 1)
        XCTAssertEqual(first.failed, 1)
        XCTAssertThrowsError(try manager.completedURL(job.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.file(changed).path))
        let saved = try FolderLedger(directory: local.ledger, create: false)
        let rejected = try XCTUnwrap(saved.member(path: changed.path))
        try saved.close()
        XCTAssertEqual(rejected.state, .failed)
        XCTAssertNil(rejected.size, "The alias must fail the size check before GET")
        let metrics = await transport.host.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertGreaterThanOrEqual(metrics.foregroundLoans, 2)
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("no more sessions"))

        try FileManager.default.removeItem(at: alias)
        try bytes.write(to: alias)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: alias.path)
        try server.retry(job.id, using: manager)
        let row = try await drained(manager, job.id, expecting: .completed)
        try expected.check(manager.completedURL(job.id), row: row)
    }
    #endif

    private func roundTrip(on server: Server) async throws {
        let source = try temporaryFolder(), name = "Project 東京"
        let files = FileManager.default
        try files.createDirectory(at: source.appendingPathComponent(".hidden/deep/empty"), withIntermediateDirectories: true)
        try files.createDirectory(at: source.appendingPathComponent("other"), withIntermediateDirectories: false)
        try Data().write(to: source.appendingPathComponent(".zero"))
        try Data([0, 255, 42]).write(to: source.appendingPathComponent("other/same.bin"))
        try SFTPUploadIntegrationTests.pattern(256 * 1024 + 37).write(to: source.appendingPathComponent(".hidden/deep/same.bin"))
        try Data("日本語".utf8).write(to: source.appendingPathComponent("other/\u{301}Cafe\u{301} 🦊 #1 %2F [*]?.txt"))
        for index in 0..<35 {
            try Data("member \(index)".utf8).write(to: source.appendingPathComponent("item \(index)"))
        }
        for (index, path) in [".zero", ".hidden/deep/same.bin", "other/same.bin", "item 0", "item 34"].enumerated() {
            let date = Date(timeIntervalSince1970: 1_000_000_000 + Double(index) * 86_401)
            try files.setAttributes([.modificationDate: date], ofItemAtPath: source.appendingPathComponent(path).path)
        }
        let expected = try Tree(source)
        let outside = server.root.appendingPathComponent("outside")
        try Data([24]).write(to: outside)
        try addSkippedItems(to: source, outside: outside)
        let store = temporaryURL(), manager = try foregroundManager(reopening: store)
        let upload = try server.upload(source, as: name, using: manager)
        let sent = try await drained(manager, upload, expecting: .completed)
        let remote = server.root.appendingPathComponent(name)
        try expected.check(remote, row: sent, skipped: 5)
        // The server's files, never the copy they came from, are what a finished upload leaves.
        let local = FolderLocal(root: store, job: sent)
        try await waitUntil("the finished upload's copy to go", within: .seconds(20)) { !files.fileExists(atPath: local.contents.path) }
        XCTAssertTrue(files.fileExists(atPath: local.ledger.path))
        try expected.check(remote, row: sent, skipped: 5)
        XCTAssertEqual(sent.trusted, server.keys)
        XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: server.root.path)), [name, "outside"])

        // Add fresh links on the server. None of the source links should have survived the upload.
        try addSkippedItems(to: remote, outside: outside)
        let download = try await server.download(name, using: manager)
        let received = try await drained(manager, download, expecting: .completed)
        let exported = try manager.completedURL(download)
        XCTAssertEqual(Data(exported.lastPathComponent.utf8), Data(name.utf8))
        try expected.check(exported, row: received, skipped: 5)
        XCTAssertEqual(received.trusted, server.keys)
        XCTAssertEqual(try Data(contentsOf: outside), Data([24]))
    }

    private func addSkippedItems(to directory: URL, outside: URL) throws {
        let files = FileManager.default
        for (name, destination) in [("alias", "other/same.bin"), ("cycle", "."), ("other/dangling", "absent"),
                                    (".hidden/escape", outside.path)] {
            try files.createSymbolicLink(atPath: directory.path + "/" + name, withDestinationPath: destination)
        }
        guard mkfifo(directory.path + "/pipe", 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func testChangingLiveTrustDuringTheHandshakeCannotRetargetTheSavedPin() async throws {
        let proxy = try await relay()
        let server = try await server(port: proxy.port)
        let stores = server.stores, endpoint = stores.fixture.endpoint
        let other = try String(contentsOfFile: stores.fixture.directory + "/jump-host.pub", encoding: .utf8)
        let pin = ServerHostKeys(destination: try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: other)))
        XCTAssertNotEqual(pin, server.keys)
        try await stores.trust.reset(endpoint: endpoint)
        try await stores.trust.trustUnknown(endpoint: endpoint, key: pin.destination)

        let manager = try foregroundManager(), source = try temporaryFolder()
        try Data([7]).write(to: source.appendingPathComponent("private"))
        proxy.stallReplies()
        defer { proxy.resumeReplies() }
        let id = try manager.upload(source: source, name: "pinned", profile: server.profile,
                                    directory: server.root.path, trusted: pin, service: server.service)
        // prepare() has accepted the saved profile and pin. Nothing from the real
        // server, even its banner, has reached the SSH client yet.
        try await waitForHeldUpload("the pinned handshake", manager, id, proxy)
        try await stores.trust.reset(endpoint: endpoint)
        try await stores.trustFixtureHost()
        proxy.resumeReplies()
        let refused = try await drained(manager, id, expecting: .failed)
        let reason = HostTrustError.changed(endpoint: endpoint, previous: pin.destination, current: server.keys.destination)
        XCTAssertEqual(refused.message, reason.localizedDescription)
        XCTAssertEqual(refused.trusted, pin)
        XCTAssertTrue(refused.canRetry)
        XCTAssertThrowsError(try server.retry(id, using: manager))
        let listing = try await server.service.listDirectory(profile: server.profile, path: server.root.path)
        XCTAssertTrue(listing.entries.isEmpty, "Normal browsing now trusts this host, but the original job must not write here")
    }

    func testBackgroundingAnUploadLeavesCompetingBrowseAliveAndRetryUsesThePrivateCopy() async throws {
        let proxy = try await relay()
        let server = try await server(port: proxy.port)
        let store = temporaryURL(), manager = try foregroundManager(reopening: store)
        let source = try temporaryFolder()
        try Data("captured before connecting".utf8).write(to: source.appendingPathComponent("file"))
        let expected = try Tree(source)
        proxy.stallReplies()
        defer { proxy.resumeReplies() }
        let id = try server.upload(source, as: "saved", using: manager)
        try await waitForHeldUpload("the captured upload to be waiting for OpenSSH", manager, id, proxy)
        try FileManager.default.removeItem(at: source)

        // Both sessions have the same profile and endpoint. Keep the two handshakes
        // pending together so cancellation cannot win a race against a fast listing.
        let browser = server.service.host(server.profile)
        let finishedListing = LockedTestFlag()
        let listing = Task {
            defer { _ = finishedListing.setOnce() }
            return try await server.service.listDirectory(profile: server.profile, path: server.root.path)
        }
        defer { listing.cancel() }
        var waiters = 0
        try await waitForHeldUpload("the competing browse to start connecting", manager, id, proxy) {
            waiters = await browser.connectionWaiterCount
            return waiters == 1 || finishedListing.isSet
        }
        // A failed listing can finish without ever registering a waiter. Surface
        // its actual error below instead of waiting for a state it has passed.
        XCTAssertEqual(waiters, 1, "The browse must be waiting on its own connection before backgrounding")
        XCTAssertFalse(finishedListing.isSet, "The competing browse ended while the relay was holding replies")
        manager.removeScene(scene)
        proxy.resumeReplies()
        try await waitUntil("the competing browse to finish. \(Self.details(manager, id, proxy))") { finishedListing.isSet }
        let snapshot = try await listing.value
        XCTAssertTrue(snapshot.entries.isEmpty)
        let stopped = try await drained(manager, id, expecting: .interrupted)
        let capture = Self.details(manager, id)
        XCTAssertTrue(stopped.canRetry, capture)
        XCTAssertTrue(stopped.discoveryComplete, capture)
        XCTAssertEqual(stopped.files, expected.hashes.count, capture)
        XCTAssertEqual(stopped.totalBytes, expected.bytes, capture)
        XCTAssertEqual(stopped.completedFiles, 0, capture)

        let restored = try foregroundManager(reopening: store)
        XCTAssertNil(restored.activeID)
        XCTAssertEqual(restored.items, [stopped])
        // A stale caller still has the original profile. The worker must also
        // check the saved connection, even with the same ID, user and host key.
        let saved = await server.stores.metadata.snapshot()
        var edited = saved, changedProfile = server.profile
        changedProfile.startingDirectory = server.root.path
        edited.connections = [changedProfile]
        try await server.stores.metadata.save(edited)
        try server.retry(id, using: restored)
        let refused = try await drained(restored, id, expecting: .failed)
        XCTAssertEqual(refused.message, FolderTransferFailure.changed.localizedDescription)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.root.path), [])
        try await server.stores.metadata.save(saved)
        try server.retry(id, using: restored)
        let finished = try await drained(restored, id, expecting: .completed)
        try expected.check(server.root.appendingPathComponent("saved"), row: finished)
        let refreshed = try await server.service.listDirectoryInBackground(profile: server.profile, path: server.root.path)
        XCTAssertEqual(refreshed?.entries.map(\.name), ["saved"], "The original browsing session must still be open")
    }

    func testRetryKeepsCompletedDownloadsAndRejectsAChangedUnreadableSibling() async throws {
        let server = try await server(), files = FileManager.default
        let root = server.root.appendingPathComponent("reports")
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        let good = root.appendingPathComponent("good"), blocked = root.appendingPathComponent("blocked")
        try Data([1, 2, 3]).write(to: good)
        try Data([4, 5]).write(to: blocked)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try files.setAttributes([.modificationDate: date.addingTimeInterval(-60)], ofItemAtPath: good.path)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: blocked.path)
        let original = try Tree(root)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        let store = temporaryURL(), manager = try foregroundManager(reopening: store)
        let id = try await server.download("reports", using: manager)
        let first = try await drained(manager, id, expecting: .failed)
        XCTAssertTrue(first.discoveryComplete)
        XCTAssertEqual(first.completedFiles, 1)
        XCTAssertEqual(first.failed, 1)
        XCTAssertEqual(first.bytes, 3)
        XCTAssertThrowsError(try manager.completedURL(id))

        // Neither relisting nor fetching the successful file again could reproduce this snapshot.
        try files.removeItem(at: good)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: blocked.path)
        try Data([9, 9]).write(to: blocked)
        try files.setAttributes([.modificationDate: date.addingTimeInterval(60)], ofItemAtPath: blocked.path)
        let restored = try foregroundManager(reopening: store)
        try server.retry(id, using: restored)
        let changed = try await drained(restored, id, expecting: .failed)
        XCTAssertEqual(changed.completedFiles, 1)
        XCTAssertEqual(changed.failed, 1)
        XCTAssertThrowsError(try restored.completedURL(id))

        try Data([4, 5]).write(to: blocked)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: blocked.path)
        try server.retry(id, using: restored)
        let finished = try await drained(restored, id, expecting: .completed)
        try original.check(restored.completedURL(id), row: finished)
    }

    func testOnlyAnOpenedFileTimesTheRouteForARestoredDownload() async throws {
        let server = try await server(), root = server.root.appendingPathComponent("reports")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for name in ["good", "blocked"] { try Data([1, 2, 3]).write(to: root.appendingPathComponent(name)) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.appendingPathComponent("blocked").path)
        let job = FolderTransfer(profile: server.profile, name: "reports", remotePath: root.path, direction: .download,
                                 trusted: server.keys)
        let transport = FolderSFTPService(job, server.service), local = try temporaryFolder()
        addTeardownBlock { await transport.finish() }
        try await transport.prepare(job)
        for name in ["missing", "blocked", "good"] {
            do {
                _ = try await transport.get(root.path + "/" + name, into: local.appendingPathComponent(name), size: 3, date: nil,
                                            limit: 3, resume: nil, progress: { _ in })
                XCTAssertEqual(name, "good")
            } catch {
                XCTAssertNotEqual(name, "good", "\(error)")
                XCTAssertNil(transport.folderTiming.sample, "\(name) was never opened")
            }
        }
        let sample = try XCTUnwrap(transport.folderTiming.sample)
        XCTAssertGreaterThan(min(sample.lookup, sample.followUp), .zero)
    }

    func testExistingUploadRootIsNeverMergedOrOverwrittenEvenOnRetry() async throws {
        let server = try await server(), manager = try foregroundManager()
        let source = try temporaryFolder(), root = server.root.appendingPathComponent("taken")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data([1]).write(to: root.appendingPathComponent("same"))
        try Data([2]).write(to: source.appendingPathComponent("same"))
        try Data([3]).write(to: source.appendingPathComponent("new"))
        let existing = try Tree(server.root)
        let id = try server.upload(source, as: "taken", using: manager)
        for attempt in 1...2 {
            if attempt == 2 { try server.retry(id, using: manager) }
            let failed = try await drained(manager, id, expecting: .failed)
            XCTAssertTrue(failed.canRetry, Self.details(manager, id))
            XCTAssertEqual(failed.files, 2, Self.details(manager, id))
            XCTAssertEqual(failed.completedFiles, 0)
            XCTAssertEqual(try Tree(server.root), existing)
        }
    }

    func testUnsafeMemberNamesCannotBePublished() async throws {
        let server = try await server(), manager = try foregroundManager()
        let source = try temporaryFolder(), files = FileManager.default
        let reserved = UploadRequest.partialName(for: UUID()) + ".folder"
        try files.createDirectory(at: source.appendingPathComponent(reserved), withIntermediateDirectories: false)
        let upload = try server.upload(source, as: "unsafe", using: manager)
        let rejected = try await drained(manager, upload, expecting: .failed)
        XCTAssertEqual(rejected.message, RemoteUploadError.invalidName.localizedDescription)
        XCTAssertFalse(rejected.canRetry)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: server.root.path), [])

        let remote = server.root.appendingPathComponent("bad")
        try files.createDirectory(at: remote, withIntermediateDirectories: false)
        try Data([9]).write(to: remote.appendingPathComponent("one\\two"))
        let download = try await server.download("bad", using: manager)
        let failed = try await drained(manager, download, expecting: .failed)
        XCTAssertEqual(failed.completedFiles, 0)
        XCTAssertThrowsError(try manager.completedURL(download))
    }

    func testInterruptedCleanupProtectsANonemptyMarkerAndNeverReplaysUploads() async throws {
        let proxy = try await relay()
        let server = try await server(port: proxy.port), files = FileManager.default
        let source = try temporaryFolder(), root = server.root.appendingPathComponent("sealed")
        try Data([1]).write(to: source.appendingPathComponent("published"))
        let store = temporaryURL(), manager = try foregroundManager(reopening: store)
        let write = manager.writeList
        // Hold the reply to the marker check. The durable checkpoint comes after
        // publication and before RMDIR, regardless of the speed of the upload.
        manager.writeList = { bytes, url in
            try write(bytes, url)
            let row = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: bytes).items.first
            if row?.state == .running, row?.sealing == true { proxy.stallReplies() }
        }
        defer { proxy.resumeReplies() }
        let id = try server.upload(source, as: "sealed", using: manager)
        try await waitForHeldUpload("the marker check after publication", manager, id, proxy, sealing: true)
        let names = try files.contentsOfDirectory(atPath: root.path)
        let marker = try XCTUnwrap(names.first { $0.hasPrefix(UploadRequest.reservedPrefix) && $0.hasSuffix(".part.folder") })
        let occupant = root.appendingPathComponent(marker).appendingPathComponent("foreign")
        let published = root.appendingPathComponent("published")
        XCTAssertEqual(try Data(contentsOf: published), Data([1]))
        manager.removeScene(scene)
        proxy.resumeReplies()
        let stopped = try await drained(manager, id, expecting: .interrupted)
        XCTAssertTrue(stopped.canRetry)
        XCTAssertEqual(stopped.completedFiles, 1)

        // Another writer modified the published file and put data inside the marker.
        try Data([2]).write(to: occupant, options: .withoutOverwriting)
        try Data([3]).write(to: published)
        let restored = try foregroundManager(reopening: store)
        try server.retry(id, using: restored)
        let blocked = try await drained(restored, id, expecting: .failed)
        XCTAssertEqual(blocked.completedFiles, 1)
        XCTAssertEqual(try Data(contentsOf: occupant), Data([2]))
        XCTAssertEqual(try Data(contentsOf: published), Data([3]))
        try files.removeItem(at: occupant)
        try server.retry(id, using: restored)
        _ = try await drained(restored, id, expecting: .completed)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path), ["published"])
        XCTAssertEqual(try Data(contentsOf: published), Data([3]))
    }

    // MARK: - Fixture

    @MainActor
    private struct Server {
        let stores: OpenSSHStores
        let service: MultiHostFileService
        let profile: ConnectionProfile
        let keys: ServerHostKeys
        let root: URL

        func upload(_ source: URL, as name: String, using manager: FolderTransferManager) throws -> UUID {
            try manager.upload(source: source, name: name, profile: profile, directory: root.path, trusted: keys, service: service)
        }

        func download(_ name: String, using manager: FolderTransferManager) async throws -> UUID {
            let listing = try await service.listDirectory(profile: profile, path: root.path)
            let entry = try XCTUnwrap(listing.entries.first { $0.name.utf8.elementsEqual(name.utf8) })
            return try manager.download(profile: profile, entry: entry, trusted: keys, service: service)
        }

        func retry(_ id: UUID, using manager: FolderTransferManager) throws {
            try manager.retry(id, profile: profile, trusted: keys, service: service)
        }
    }

    private func server(port: Int? = nil) async throws -> Server {
        let fixture = try OpenSSHFixture(port: port), stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Folder transfer")
        try fixture.authorize(identity.publicKey)
        let profile = try await stores.profile(identity: identity)
        try await stores.trustFixtureHost()
        let trusted = await stores.trust.trustedKeys(for: profile)
        let service = MultiHostFileService { stores.service() }
        let root = URL(fileURLWithPath: fixture.files).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock {
            await service.disconnect()
            try FileManager.default.removeItem(at: root)
        }
        return Server(stores: stores, service: service, profile: profile, keys: try XCTUnwrap(trusted), root: root)
    }

    private func relay() async throws -> ReplyStallingProxy {
        let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
        addTeardownBlock { await proxy.stop() }
        return proxy
    }

    private func foregroundManager(reopening directory: URL? = nil) throws -> FolderTransferManager {
        let manager: FolderTransferManager
        if let directory { manager = try FolderTransferManager(directory: directory) }
        else { manager = try .shared(directory: temporaryURL()) }
        let scene = self.scene
        manager.setForeground(true, sceneID: scene)
        addTeardownBlock { @MainActor in
            manager.removeScene(scene)
            if let id = manager.activeID {
                try await waitUntil("folder worker to drain during teardown. \(Self.details(manager, id))") {
                    manager.activeID == nil
                }
            }
        }
        return manager
    }

    private static func details(_ manager: FolderTransferManager, _ id: UUID, _ proxy: ReplyStallingProxy? = nil) -> String {
        var text = "job=\(id) active=\(manager.activeID?.uuidString ?? "none")"
        if let error = manager.persistenceError { text += " persistenceError=\(error)" }
        if let proxy { text += " connected=\(proxy.hasConnectedClient) heldReplyBytes=\(proxy.heldReplyBytes)" }
        guard let row = manager.items.first(where: { $0.id == id }) else { return text + " missing row" }
        return text + " state=\(row.state.rawValue) prepared=\(row.prepared) sealing=\(row.sealing)" +
            " files=\(row.completedFiles)/\(row.files) failed=\(row.failed) bytes=\(row.bytes)/\(row.totalBytes)" +
            " message=\(row.message ?? "none")"
    }

    /// A failed capture can drain before the first SSH connection. Check the exact
    /// job after any suspension so a terminal row can never satisfy a relay gate.
    private func waitForHeldUpload(_ checkpoint: String, _ manager: FolderTransferManager, _ id: UUID,
                                   _ proxy: ReplyStallingProxy, sealing: Bool = false,
                                   file: StaticString = #filePath, line: UInt = #line,
                                   ready: @MainActor () async -> Bool = { true }) async throws {
        try await waitUntil("\(checkpoint). \(Self.details(manager, id, proxy))", file: file, line: line) {
            let gateOpen = await ready()
            let row = try XCTUnwrap(manager.items.first {
                $0.id == id && manager.activeID == id && manager.persistenceError == nil &&
                    ($0.state == .preparing || $0.state == .running)
            }, "Upload stopped before \(checkpoint). \(Self.details(manager, id, proxy))", file: file, line: line)
            return gateOpen && row.state == .running && row.prepared && row.sealing == sealing && proxy.heldReplyBytes > 0
        }
    }

    private func drained(_ manager: FolderTransferManager, _ id: UUID, expecting state: FolderTransfer.State,
                         file: StaticString = #filePath, line: UInt = #line) async throws -> FolderTransfer {
        try await waitUntil("folder transfer to drain. \(Self.details(manager, id))", file: file, line: line) {
            manager.activeID == nil
        }
        let details = Self.details(manager, id)
        let row = try XCTUnwrap(manager.items.first { $0.id == id }, details, file: file, line: line)
        XCTAssertNil(manager.persistenceError, details, file: file, line: line)
        XCTAssertEqual(row.state, state, details, file: file, line: line)
        XCTAssertNoThrow(try row.validate(), details, file: file, line: line)
        return row
    }

    /// Byte keys distinguish canonically equivalent Unicode spellings. Include every directory,
    /// even empty ones, and reject unexpected links, special files and leftover publication aliases.
    private struct Tree: Equatable {
        var directories: Set<Data> = []
        var hashes: [Data: SHA256.Digest] = [:]
        /// SFTP v3 carries whole seconds.
        var dates: [Data: Int] = [:]
        var bytes: UInt64 = 0

        init(_ root: URL) throws { try visit(root, relative: "") }

        private mutating func visit(_ url: URL, relative: String) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw Self.systemError() }
            let key = Data(relative.utf8)
            if info.st_mode & S_IFMT == S_IFDIR {
                directories.insert(key)
                // Read the spelling stored by the filesystem, before URL conversions.
                guard let directory = opendir(url.path) else { throw Self.systemError() }
                defer { closedir(directory) }
                while true {
                    errno = 0
                    guard let entry = readdir(directory) else {
                        if errno != 0 { throw Self.systemError() }
                        break
                    }
                    let length = Int(entry.pointee.d_namlen)
                    let decoded = withUnsafeBytes(of: entry.pointee.d_name) {
                        String(validating: $0.prefix(length), as: UTF8.self)
                    }
                    let name = try XCTUnwrap(decoded, "Invalid UTF-8 name in \(relative)")
                    if name == "." || name == ".." { continue }
                    try visit(url.appendingPathComponent(name), relative: relative.isEmpty ? name : relative + "/" + name)
                }
            } else if info.st_mode & S_IFMT == S_IFREG {
                XCTAssertEqual(info.st_nlink, 1, relative)
                let data = try Data(contentsOf: url)
                hashes[key] = SHA256.hash(data: data)
                dates[key] = info.st_mtimespec.tv_sec
                bytes += UInt64(data.count)
            } else {
                XCTFail("Unexpected entry at \(relative)")
                throw CocoaError(.fileReadCorruptFile)
            }
        }

        private static func systemError() -> POSIXError {
            POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        func check(_ destination: URL, row: FolderTransfer, skipped: Int = 0,
                   file: StaticString = #filePath, line: UInt = #line) throws {
            let copied = try Tree(destination)
            XCTAssertEqual(copied.directories, directories, file: file, line: line)
            XCTAssertEqual(copied.bytes, bytes, file: file, line: line)
            XCTAssertEqual(copied.hashes.count, hashes.count, file: file, line: line)
            for (path, digest) in hashes {
                XCTAssertEqual(copied.hashes[path], digest, String(decoding: path, as: UTF8.self), file: file, line: line)
                XCTAssertEqual(copied.dates[path], dates[path], "Date of " + String(decoding: path, as: UTF8.self), file: file, line: line)
            }
            XCTAssertTrue(row.discoveryComplete, file: file, line: line)
            XCTAssertEqual(row.files, hashes.count, file: file, line: line)
            XCTAssertEqual(row.completedFiles, hashes.count, file: file, line: line)
            XCTAssertEqual(row.skipped, skipped, file: file, line: line)
            XCTAssertEqual(row.failed, 0, file: file, line: line)
            XCTAssertEqual(row.bytes, bytes, file: file, line: line)
            XCTAssertEqual(row.totalBytes, bytes, file: file, line: line)
        }
    }
}
