import XCTest
import Foundation
import Crypto
import NIOSSH
import NIOCore
import NIOPosix
import Citadel
@testable import RemoteFilesCore

/// Real OpenSSH checks are opt-in; the isolated launcher supplies temporary paths.
/// A skip without that fixture must never be reported as an authentication pass.
final class SFTPIntegrationTests: XCTestCase {
    #if os(macOS)
    func testBrowsingConnectionStagesBeforeSignInAndAfterFolderRefusal() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Not authorised yet")
        let profile = try await stores.profile(identity: identity)
        let service = CoalescingFileService(base: MultiHostFileService { stores.service() })
        addTeardownBlock { await service.disconnect() }
        func failure(_ profile: ConnectionProfile, _ path: String) async throws -> FolderListingFailure {
            do {
                _ = try await service.browseDirectory(profile: profile, path: path) { _ in XCTFail("No partial rows") }
                XCTFail("Expected the request to fail")
                throw RemoteFileError.connectionEnded
            } catch let failure as FolderListingFailure { return failure }
        }

        let reservation = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        var refused = profile
        refused.port = try XCTUnwrap(reservation.localAddress?.port)
        try await reservation.close()
        let connecting = try await failure(refused, fixture.files)
        XCTAssertEqual(connecting.stage, .connecting)
        XCTAssertTrue(SFTPRemoteFileService.isTransportFailure(connecting.underlying))
        XCTAssertFalse(connecting.diagnostics.contains("KEX:"))

        let trust = try await failure(profile, fixture.files)
        XCTAssertEqual(trust.stage, .hostKeyVerification)
        guard case HostTrustError.unknown = trust.underlying else { return XCTFail("Lost the trust prompt") }
        try await stores.trustFixtureHost()
        let authentication = try await failure(profile, fixture.files)
        XCTAssertEqual(authentication.stage, .authenticating)
        guard case RemoteFileError.authenticationFailed = authentication.underlying else { return XCTFail("Expected rejected identity") }
        XCTAssertTrue(authentication.diagnostics.contains("KEX: "))
        XCTAssertFalse(authentication.canOpenHome)

        try fixture.authorize(identity.publicKey)
        let locked = fixture.files + "/denied-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        defer { try? FileManager.default.removeItem(atPath: locked) }
        let denied = try await failure(profile, locked)
        XCTAssertEqual(denied.stage, .listingDirectory)
        XCTAssertEqual(denied.localizedDescription, "Signed in to OpenSSH fixture. Could not list \(locked): Permission denied.")
        XCTAssertTrue(denied.canOpenHome)
        let missing = try await failure(profile, locked + "-missing")
        XCTAssertEqual(missing.stage, .listingDirectory)
        XCTAssertTrue(missing.localizedDescription.hasSuffix("Folder not found."))
        let exchange = await service.keyExchange(of: profile.id)
        XCTAssertTrue(missing.diagnostics.contains("KEX: " + (try XCTUnwrap(exchange)).destination))
        do {
            _ = try await service.listDirectory(profile: profile, path: locked)
            XCTFail("Plain callers must still get the original typed cause")
        } catch RemoteFileError.permissionDenied {}
    }

    func testBrowsingConnectionStagesWhenSFTPChannelIsRefused() async throws {
        let server = try await limitedServer(sessions: 0)
        do {
            _ = try await server.service.browseDirectory(profile: server.profile, path: server.fixture.files, partial: nil)
            XCTFail("MaxSessions 0 must refuse the subsystem")
        } catch let failure as FolderListingFailure {
            XCTAssertEqual(failure.stage, .openingSFTP)
            XCTAssertTrue(failure.localizedDescription.hasPrefix("Signed in to \(server.profile.name). Could not open SFTP:"))
            XCTAssertTrue(failure.diagnostics.contains("KEX: "))
        }
    }

    func testBrowsingTimeoutAfterSignInStillReportsListingAndNegotiatedKEX() async throws {
        let (fixture, proxy, service, profile) = try await connectingThroughProxy(name: "Listing timeout", timeoutSeconds: 5)
        proxy.resumeReplies()
        _ = try await service.listDirectory(profile: profile, path: fixture.files)
        // Hold the listing itself, without a speculative second connection racing its deadline.
        await service.setSilenceLimits(beforeProbe: .seconds(60), afterProbe: .seconds(60))
        proxy.stallReplies()
        do {
            _ = try await service.browseDirectory(profile: profile, path: fixture.files + "/docs", partial: nil)
            XCTFail("The server replies are held")
        } catch let failure as FolderListingFailure {
            guard case RemoteFileError.timedOut = failure.underlying else { return XCTFail("Expected a listing timeout") }
            XCTAssertGreaterThan(proxy.heldReplyBytes, 0)
            XCTAssertEqual(failure.stage, .listingDirectory)
            XCTAssertTrue(failure.localizedDescription.hasPrefix("Signed in to OpenSSH fixture. Could not list "))
            XCTAssertTrue(failure.diagnostics.contains("KEX: "))
        }
    }

    func testBrowsingConnectionStagesThroughJumpHost() async throws {
        let (fixture, stores, profile) = try await jumpFixture()
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        let hop = try await stores.trustJumpHost(of: profile)
        do {
            _ = try await service.browseDirectory(profile: profile, path: fixture.files, partial: nil)
            XCTFail("Destination trust is still required")
        } catch let failure as FolderListingFailure {
            XCTAssertEqual(failure.stage, .hostKeyVerification)
            XCTAssertFalse(failure.canOpenHome)
            XCTAssertTrue(failure.diagnostics.contains("Jump host: " + hop.displayName))
            XCTAssertTrue(failure.diagnostics.contains("\nJump KEX: "))
            XCTAssertTrue(failure.diagnostics.contains("\nKEX: "))
        }
    }

    func testBrowsingExpandsOnlyRemoteHomeAndKeepsDocumentLinksConfined() async throws {
        let fixture = try OpenSSHFixture()
        let server = try await limitedServer(sessions: 2, options: ["ForceCommand=/usr/libexec/sftp-server -d " + fixture.files])
        let service = server.service
        var profile = server.profile
        profile.startingDirectory = "~/docs"
        for path in ["", "~", "~/"] {
            let home = try await service.browseDirectory(profile: profile, path: path, partial: nil)
            XCTAssertEqual(home.path, fixture.files)
            XCTAssertTrue(home.entries.contains { $0.name == "report.md" })
        }
        let docs = try await service.listDirectory(profile: profile, path: profile.startingDirectory)
        XCTAssertEqual(docs.path, fixture.files + "/docs")
        let source = docs.path + "/source.md"
        let linked = try await service.resolveDocumentLink(profile: profile, documentPath: source, reference: "source.md")
        XCTAssertEqual(linked.navigationRoot, docs.path)
        do {
            _ = try await service.resolveDocumentLink(profile: profile, documentPath: source, reference: "../report.md")
            XCTFail("The home-relative starting folder must still bound document links")
        } catch RemoteDocumentLinkError.outsideConnection {}
        for path in ["~other", "~other/docs", "~//docs", "~/./docs", "~/../files", "~/docs/..",
                     "~/a\u{600}/../docs", "~/docs\0extra", "~/line\nbreak", "~/tab\tname", "~/\u{7F}",
                     "~/\u{80}name", "~/name\u{85}", "~/\u{9F}/docs"] {
            do {
                _ = try await service.listDirectory(profile: profile, path: path)
                XCTFail("Rejected home path was accepted: \(path)")
            } catch RemoteFileError.invalidPath {}
        }
    }

    func testBrowsingRejectsControlsInTheHomeReturnedByOpenSSH() async throws {
        let fixture = try OpenSSHFixture()
        for control in ["\t", "\u{85}"] {
            // Keep sshd_config free of control characters. REALPATH "." follows the
            // alias and returns the actual working directory with the offending scalar.
            let alias = fixture.directory + "/" + UUID().uuidString
            let home = alias + control + "home"
            try FileManager.default.createDirectory(atPath: home + "/docs", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: home)
            let server = try await limitedServer(sessions: 2, options: ["ForceCommand=/usr/libexec/sftp-server -d " + alias])
            let actual = try await server.service.listDirectory(profile: server.profile, path: ".")
            XCTAssertEqual(actual.path, home)
            for path in ["~", "~/", "~/docs"] {
                do {
                    _ = try await server.service.browseDirectory(profile: server.profile, path: path) { _ in
                        XCTFail("Invalid home must not publish partial rows")
                    }
                    XCTFail("Accepted a control character in the server's home")
                } catch let failure as FolderListingFailure {
                    XCTAssertEqual(failure.stage, .listingDirectory)
                    guard case RemoteFileError.invalidPath = failure.underlying else { return XCTFail("Expected invalidPath") }
                }
            }
        }
    }

    func testSameServerCopyStreamsWhenOpenSSHOmitsCopyData() async throws {
        let server = try await limitedServer(sessions: 2, options: ["ForceCommand=/usr/libexec/sftp-server -P copy-data"])
        let root = server.fixture.files, path = root + "/report.md"
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        var source = RemoteFileTransferSource(service: server.service, profile: server.profile, path: path, canonicalRoot: root)
        source.sameConnection = true
        let copy = try await server.service.uploadFile(profile: server.profile,
            request: .init(directory: root, name: UUID().uuidString, conflict: .fail,
                           partialName: UploadRequest.partialName(for: UUID()), limit: UInt64(bytes.count)),
            source: source, started: { _, _ in }, progress: { _ in })
        defer { try? FileManager.default.removeItem(atPath: copy.path) }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy.path)), bytes)
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.serverSideCopies, 0)
        XCTAssertEqual(metrics.bytesSent, bytes.count)
        XCTAssertEqual(metrics.bytesReceived, bytes.count)
    }

    func testFailedBatchOpenCanBeReplacedOnTheSameSession() async throws {
        let fixture = try OpenSSHFixture()
        let script = fixture.directory + "/fail-first-open"
        let marker = fixture.directory + "/first-open"
        try "#!/bin/sh\nif mkdir '\(marker)' 2>/dev/null; then exit 1; fi\nexec /usr/libexec/sftp-server\n"
            .write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let server = try await limitedServer(sessions: 3, options: ["ForceCommand=" + script])
        let batch = SnapshotTransferBatch(), root = fixture.files
        let target = URL(fileURLWithPath: fixture.directory + "/batch-download")
        func download() async throws {
            _ = try await server.service.downloadSnapshotFile(profile: server.profile, path: root + "/report.md",
                canonicalRoot: root, destination: target, limit: 1024, batch: batch, overlapped: false, progress: { _ in })
        }
        do { try await download(); XCTFail("The first SFTP subsystem exited") } catch {
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
        }
        try await download()
        await server.service.endSnapshotBatch(batch)
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: URL(fileURLWithPath: root + "/report.md")))
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.sftpChannels, 2)
    }

    func testOfflineWalkSkipsLinkLookupsInRootAndPrefetchedFolders() async throws {
        let fixture = try OpenSSHFixture()
        let log = fixture.directory + "/walk-requests"
        let server = try await limitedServer(sessions: 4, options: ["ForceCommand=/usr/libexec/sftp-server -e -l DEBUG3 2>>" + log])
        let tree = try Self.offlineTree(in: fixture, folders: 1, files: 1)
        for folder in [tree, tree + "/folder 0"] {
            try FileManager.default.createSymbolicLink(atPath: folder + "/ignored-link", withDestinationPath: fixture.files + "/report.md")
        }
        let store = try OfflineFileStore(directory: URL(fileURLWithPath: fixture.directory + "/walk-save"))
        let folder = try await store.pinFolder(profile: server.profile, path: tree, service: server.service)
        XCTAssertEqual(folder.skippedLinks, 2)
        let requests = try String(contentsOfFile: log, encoding: .utf8)
        XCTAssertTrue(requests.contains("realpath"))
        XCTAssertFalse(requests.contains("ignored-link"), "Neither link should be named in a metadata request")
        _ = try await server.service.listDirectory(profile: server.profile, path: tree)
        XCTAssertTrue(try String(contentsOfFile: log, encoding: .utf8).contains("ignored-link"), "Browsing does resolve the same link")
    }

    func testTwoChannelServerReclaimsTheWalkForAnOfflineSave() async throws {
        let server = try await limitedServer(sessions: 2)
        let (service, profile, fixture) = (server.service, server.profile, server.fixture)
        let tree = try Self.offlineTree(in: fixture, folders: 3, files: 6)
        let root = try await service.listDirectory(profile: profile, path: tree).path
        _ = try await service.listDirectoryForWalk(profile: profile, path: root)
        let local = URL(fileURLWithPath: server.directory + "/two-channel-offline")
        let store = try OfflineFileStore(directory: local)
        addTeardownBlock { await store.cancelAndDrain() }
        let folder = try await store.pinFolder(profile: profile, path: root, service: service)
        XCTAssertEqual(folder.fileIDs.count, 18)
        for id in folder.fileIDs {
            let lease = try await store.lease(id)
            XCTAssertEqual(try Data(contentsOf: lease.url), try Data(contentsOf: URL(fileURLWithPath: lease.pin.path)))
        }
        _ = try await service.listDirectory(profile: profile, path: root)
        _ = try await service.listDirectoryForWalk(profile: profile, path: root)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1, "Reclaim capacity on the authenticated connection")
        XCTAssertEqual(metrics.foregroundLoans, 0, "Two channels hold browsing and a transfer without lending")
        XCTAssertTrue(try server.log().contains("no more sessions"), "The fixture must actually exercise channel refusal")
    }

    /// A server allowing one session channel: a search tried first leaves its helper channel closing, then
    /// browsing, a walk, an offline save with browsing between its files, and a download all work on one
    /// connection, with no transfer ever sharing browsing's channel.
    func testOneChannelServerLendsBrowsingToTransfersOnOneConnection() async throws {
        let server = try await limitedServer(sessions: 1)
        let (service, profile, fixture) = (server.service, server.profile, server.fixture)
        let tree = try Self.offlineTree(in: fixture, folders: 4, files: 24)
        // First, before browsing opens its channel: the helper's own channel must be closed before the SFTP search.
        var found: [String] = []
        for try await update in RemoteFolderSearch.names(matching: "file-23", below: tree, profile: profile, service: service, includeHidden: false) {
            found += update.matches.map(\.name)
        }
        XCTAssertEqual(found.count, 4)
        let root = try await service.listDirectory(profile: profile, path: tree).path
        _ = try await service.listDirectoryForWalk(profile: profile, path: root)
        let store = try OfflineFileStore(directory: URL(fileURLWithPath: server.directory + "/one-channel-offline"))
        addTeardownBlock { await store.cancelAndDrain() }
        let saving = Task { try await store.pinFolder(profile: profile, path: root, service: service) }
        // Browsing while the save holds the only channel waits for the files under way, then succeeds, and the
        // save borrows the channel again for the rest.
        try await Self.waitForLoan(service)
        let listing = try await service.listDirectory(profile: profile, path: root + "/folder 3")
        XCTAssertEqual(listing.entries.count, 24)
        let folder = try await saving.value
        let loans = await service.metrics().foregroundLoans
        XCTAssertGreaterThanOrEqual(loans, 2, "The save gave the channel back for browsing, then borrowed it again")
        XCTAssertEqual(folder.fileIDs.count, 96)
        for id in folder.fileIDs {
            let lease = try await store.lease(id)
            XCTAssertEqual(try Data(contentsOf: lease.url), try Data(contentsOf: URL(fileURLWithPath: lease.pin.path)))
        }
        // A single download while browsing holds the channel borrows it too.
        _ = try await service.listDirectory(profile: profile, path: root)
        let destination = URL(fileURLWithPath: server.directory + "/one-channel-download")
        let file = root + "/folder 1/file-4.txt"
        _ = try await service.downloadSnapshotFile(profile: profile, path: file, canonicalRoot: root,
                                                   destination: destination, limit: 100_000, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: URL(fileURLWithPath: file)))
        let lentForDownload = await service.metrics().foregroundLoans
        XCTAssertEqual(lentForDownload, loans + 1)
        // A failed preview retires browsing's channel; a download straight after must wait for it to close.
        do { _ = try await service.readFile(profile: profile, path: file, limit: 10); XCTFail("Oversized previews must fail") }
        catch RemoteFileError.tooLarge { }
        let again = URL(fileURLWithPath: server.directory + "/one-channel-download-again")
        _ = try await service.downloadSnapshotFile(profile: profile, path: file, canonicalRoot: root,
                                                   destination: again, limit: 100_000, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: again), try Data(contentsOf: URL(fileURLWithPath: file)))
        _ = try await service.listDirectory(profile: profile, path: root)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1, "Lend the slot on the authenticated connection")
        XCTAssertTrue(try server.log().contains("no more sessions"), "The fixture must actually exercise channel refusal")
    }

    /// A check for updates lists no further ahead where a tap would wait behind it, so it asks which channel it uses.
    func testBackgroundListingIsKnownToShareBrowsingsChannelOnceRefusedItsOwn() async throws {
        let server = try await limitedServer(sessions: 1)
        let (service, profile, path) = (server.service, server.profile, server.fixture.files)
        var shares = await service.backgroundSharesBrowsing(profile: profile)
        XCTAssertFalse(shares)
        let connections = await service.metrics().connections
        XCTAssertEqual(connections, 0, "Asking opens nothing")
        _ = try await service.listDirectory(profile: profile, path: path)
        shares = await service.backgroundSharesBrowsing(profile: profile)
        XCTAssertFalse(shares, "Nothing has been refused yet")
        _ = try await service.listDirectoryInBackground(profile: profile, path: path, resolvesLinks: false)
        shares = await service.backgroundSharesBrowsing(profile: profile)
        XCTAssertTrue(shares)
        XCTAssertTrue(try server.log().contains("no more sessions"), "The fixture must actually exercise channel refusal")
        var other = profile; other.username += "-other"
        shares = await service.backgroundSharesBrowsing(profile: other)
        XCTAssertFalse(shares, "Only for the connection that is open")
    }

    func testBackgroundListingIsKnownToShareBrowsingsChannelOnceATapTakesItsOwnBack() async throws {
        let server = try await limitedServer(sessions: 1)
        let (service, profile, path) = (server.service, server.profile, server.fixture.files)
        _ = try await service.listDirectoryForWalk(profile: profile, path: path)
        _ = try await service.listDirectoryInBackground(profile: profile, path: path, resolvesLinks: false)
        var shares = await service.backgroundSharesBrowsing(profile: profile)
        XCTAssertFalse(shares, "Alone on the connection, it has a channel of its own")
        _ = try await service.listDirectory(profile: profile, path: path)
        shares = await service.backgroundSharesBrowsing(profile: profile)
        XCTAssertTrue(shares)
        let connections = await service.metrics().connections
        XCTAssertEqual(connections, 1)
    }

    func testSharingBrowsingsChannelIsNeverCarriedToAnotherServerOrConnection() async throws {
        let (port, _) = try await startLimitedSSHD(sessions: 1)
        let limited = try OpenSSHFixture(port: port), ordinary = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: limited)
        let key = try await stores.identity.generate(name: "Sharing")
        try limited.authorize(key.publicKey)
        try await stores.trustFixtureHost(); try await stores.trustFixtureHost(port: ordinary.port)
        let one = ConnectionProfile(name: "One channel", host: "127.0.0.1", port: port, username: limited.username, identityID: key.id, startingDirectory: limited.files)
        let many = ConnectionProfile(name: "Many", host: "127.0.0.1", port: ordinary.port, username: limited.username, identityID: key.id, startingDirectory: limited.files)
        var library = AppMetadata()
        library.identities = [key]; library.connections = [one, many]
        try await stores.metadata.save(library)
        let made = LockedCount()
        let pool = MultiHostFileService { made.increment(); return stores.service() }
        addTeardownBlock { await pool.disconnect() }
        func shares(_ profile: ConnectionProfile) async -> Bool { await pool.backgroundSharesBrowsing(profile: profile) }
        func listBoth(_ profile: ConnectionProfile) async throws {
            _ = try await pool.listDirectory(profile: profile, path: limited.files)
            let listed = try await pool.listDirectoryInBackground(profile: profile, path: limited.files)
            XCTAssertNotNil(listed)
        }
        var sharing = await shares(one)
        XCTAssertFalse(sharing); XCTAssertEqual(made.value, 0, "Asking about a server never used creates nothing for it")
        try await listBoth(one); try await listBoth(many)
        sharing = await shares(one); XCTAssertTrue(sharing)
        sharing = await shares(many); XCTAssertFalse(sharing, "Each server answers for itself")
        // The same connection, now to a server that allows more.
        var moved = one; moved.port = many.port
        library.connections = [moved, many]
        try await stores.metadata.save(library)
        sharing = await shares(moved); XCTAssertFalse(sharing)
        try await listBoth(moved)
        sharing = await shares(moved); XCTAssertFalse(sharing, "A new connection starts afresh")
        sharing = await shares(one); XCTAssertFalse(sharing, "The old one is gone")
        await pool.closeSession(of: moved.id)
        sharing = await shares(moved); XCTAssertFalse(sharing)
        XCTAssertEqual(made.value, 2)
    }

    /// Where browsing has lent its only channel, the queue's files each start at the usual window.
    func testABorrowedChannelKeepsNoReadWindow() async throws {
        let server = try await limitedServer(sessions: 1)
        let bytes = Data(repeating: 7, count: 8 << 20), path = server.fixture.files + "/borrowed.bin"
        try bytes.write(to: URL(fileURLWithPath: path))
        _ = try await server.service.listDirectory(profile: server.profile, path: server.fixture.files)
        let queue = SnapshotTransferBatch(), destination = URL(fileURLWithPath: server.directory + "/borrowed-copy")
        _ = try await server.service.downloadManagedFile(profile: server.profile, path: path, allowedRoot: server.fixture.files,
                                                         destination: destination, limit: 1 << 30, batch: queue, resumeVersion: nil,
                                                         started: { _, _ in }, progress: { _ in })
        let loans = await server.service.metrics().foregroundLoans
        XCTAssertEqual(loans, 1)
        XCTAssertNil(queue.settledWindow)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        await server.service.endSnapshotBatch(queue)
    }

    /// Cancelling a save that borrowed browsing's only channel publishes nothing, returns the slot, and
    /// leaves the connection browsing.
    func testOneChannelServerCancelledSaveReturnsTheChannel() async throws {
        let server = try await limitedServer(sessions: 1)
        let (service, profile, fixture) = (server.service, server.profile, server.fixture)
        let tree = try Self.offlineTree(in: fixture, folders: 4, files: 24)
        let root = try await service.listDirectory(profile: profile, path: tree).path
        let store = try OfflineFileStore(directory: URL(fileURLWithPath: server.directory + "/one-channel-cancelled"))
        addTeardownBlock { await store.cancelAndDrain() }
        let saving = Task { try await store.pinFolder(profile: profile, path: root, service: service) }
        try await Self.waitForLoan(service)
        saving.cancel()
        do { _ = try await saving.value; XCTFail("The cancelled save completed") } catch is CancellationError { }
        await store.cancelAndDrain()
        let pins = await store.snapshot()
        XCTAssertTrue(pins.isEmpty, "A cancelled save publishes no partial copy")
        let listing = try await service.listDirectory(profile: profile, path: root + "/folder 2")
        XCTAssertEqual(listing.entries.count, 24)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
    }

    private func oneChannelServerWithSlowExit(afterExit: String = "sleep 1") async throws -> LimitedServer {
        let slowExit = try temporaryFolder().appendingPathComponent("sftp")
        try "#!/bin/sh\n/usr/libexec/sftp-server\nexec </dev/null >/dev/null 2>&1\n\(afterExit)\n".write(to: slowExit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slowExit.path)
        return try await limitedServer(sessions: 1, options: ["ForceCommand=" + slowExit.path])
    }

    /// OpenSSH frees a session's slot when its process exits, which can be after the client has seen the channel
    /// close. A download refused while a failed preview's browsing channel is closing must ask again even when
    /// that close has arrived before the refusal is handled, as it did once on a loaded CI runner
    /// (docs/CI_HISTORY.md, 17 November 2026). Each session here outlives its SFTP server by a second, and sshd
    /// holds the close until then, so the download is always refused; the refusal then waits for that close
    /// before the connection decides how to make room.
    func testOneChannelDownloadRefusedAfterBrowsingClosedAsksAgain() async throws {
        let server = try await oneChannelServerWithSlowExit()
        let (service, profile, fixture) = (server.service, server.profile, server.fixture)
        let tree = try Self.offlineTree(in: fixture, folders: 1, files: 4)
        let root = try await service.listDirectory(profile: profile, path: tree).path
        let file = root + "/folder 0/file-3.txt"
        do { _ = try await service.readFile(profile: profile, path: file, limit: 10); XCTFail("Oversized previews must fail") }
        catch RemoteFileError.tooLarge { }
        let refusedAfterClose = LockedCount()
        let destination = URL(fileURLWithPath: server.directory + "/one-channel-after-close")
        try await TransferChannelRefusal.$observer.withValue({ browsing in
            if await browsing.closed(within: .seconds(60)) { refusedAfterClose.increment() }
        }) {
            _ = try await service.downloadSnapshotFile(profile: profile, path: file, canonicalRoot: root,
                                                       destination: destination, limit: 100_000, progress: { _ in })
        }
        XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: URL(fileURLWithPath: file)))
        XCTAssertEqual(refusedAfterClose.value, 1, "The download must be refused once, while browsing's channel is closing")
        let listing = try await service.listDirectory(profile: profile, path: root + "/folder 0")
        XCTAssertEqual(listing.entries.count, 4)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertTrue(try server.log().contains("no more sessions"), "The fixture must actually exercise channel refusal")
    }

    /// A search whose helper can't run falls back to SFTP while the helper's channel is closing. The refusal of
    /// browsing's channel must be asked again even when that close arrives before the refusal is handled. sshd
    /// holds the close until the observer has seen the refusal.
    func testOneChannelSearchRefusedAfterItsHelperClosedAsksAgain() async throws {
        let (server, leave) = try await oneChannelServerHoldingSessions()
        let (service, profile) = (server.service, server.profile)
        let tree = try Self.offlineTree(in: server.fixture, folders: 4, files: 24)
        let refusedAfterClose = LockedCount()
        let found = try await BrowsingChannelRefusal.$observer.withValue({ helpers in
            _ = FileManager.default.createFile(atPath: leave.path, contents: nil)
            if await helpers.closed(within: .seconds(60)) { refusedAfterClose.increment() }
        }) {
            try await RemoteFolderSearch.names(matching: "file-23", below: tree, profile: profile, service: service, includeHidden: false)
                .reduce(into: [String]()) { $0 += $1.matches.map(\.name) }
        }
        XCTAssertEqual(found.count, 4)
        XCTAssertEqual(refusedAfterClose.value, 1, "Browsing must be refused once, while the helper's channel is closing")
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertTrue(try server.log().contains("no more sessions"), "The fixture must actually exercise channel refusal")
    }

    /// The same refusal, but a download takes the slot as the helper gives it up. Its SFTP server doesn't start
    /// until `start` exists, so the server stays full: browsing must report the refusal soon, not keep asking.
    func testOneChannelSearchStillReportsARefusalWhenTheServerStaysFull() async throws {
        let folder = try temporaryFolder()
        let held = folder.appendingPathComponent("held"), start = folder.appendingPathComponent("start")
        let (server, leave) = try await oneChannelServerHoldingSessions(
            later: "touch '\(held.path)'; wait_for '\(start.path)'")
        addTeardownBlock { _ = FileManager.default.createFile(atPath: start.path, contents: nil) }
        let (service, profile, root) = (server.service, server.profile, server.fixture.files)
        let destination = folder.appendingPathComponent("copy"), helperClosed = LockedTestFlag()
        let download = Task {
            try await waitUntil("The helper's channel never closed") { helperClosed.isSet }
            _ = try await service.downloadSnapshotFile(profile: profile, path: root + "/report.md", canonicalRoot: root,
                                                       destination: destination, limit: 1024, progress: { _ in })
        }
        defer { download.cancel() }
        let refused = LockedList<ContinuousClock.Instant>(), opened = LockedCount()
        try await BrowsingChannelRefusal.$observer.withValue({ helpers in
            _ = FileManager.default.createFile(atPath: leave.path, contents: nil)
            guard await helpers.closed(within: .seconds(60)) else { return }
            _ = helperClosed.setOnce()
            try? await waitUntil("The download never took the slot") { FileManager.default.fileExists(atPath: held.path) }
            opened.add(await service.metrics().sftpChannels)
            refused.add(.now)
        }) {
            do {
                for try await _ in RemoteFolderSearch.names(matching: "report", below: root, profile: profile, service: service, includeHidden: false) { }
                XCTFail("The server has no room for the search")
            } catch RemoteFileError.unavailable(let message) {
                XCTAssertTrue(message.contains("refused an SSH channel"), message)
            }
        }
        XCTAssertEqual(refused.values.count, 1)
        // Asking stops a second after the helper's channel closed; the rest is for a loaded host.
        XCTAssertLessThan(try XCTUnwrap(refused.values.first).duration(to: .now), .seconds(10))
        var metrics = await service.metrics()
        XCTAssertLessThanOrEqual(metrics.sftpChannels - opened.value, 1, "Browsing makes at most one more attempt")
        _ = FileManager.default.createFile(atPath: start.path, contents: nil)
        try await download.value
        XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: URL(fileURLWithPath: root + "/report.md")))
        metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
    }

    /// A one-channel server whose sessions stay after their SFTP server has exited, until the file `leave` exists.
    /// Sessions started after that run `later` first. Each wait ends after a minute or so, in case the test never
    /// makes its file.
    private func oneChannelServerHoldingSessions(later: String = ":") async throws -> (server: LimitedServer, leave: URL) {
        let folder = try temporaryFolder()
        let script = folder.appendingPathComponent("sftp"), leave = folder.appendingPathComponent("leave")
        try """
            #!/bin/sh
            wait_for() { for _ in $(seq 1200); do [ -e "$1" ] && return; sleep 0.05; done; }
            if [ -e '\(leave.path)' ]; then \(later); fi
            /usr/libexec/sftp-server
            exec </dev/null >/dev/null 2>&1
            wait_for '\(leave.path)'

            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let server = try await limitedServer(sessions: 1, options: ["ForceCommand=" + script.path])
        addTeardownBlock { _ = FileManager.default.createFile(atPath: leave.path, contents: nil) }
        return (server, leave)
    }

    private static func waitForLoan(_ service: SFTPRemoteFileService) async throws {
        // Often, because the tests act while a short transfer still has the channel.
        try await waitUntil("No transfer borrowed browsing's channel", every: .milliseconds(1)) { await service.metrics().foregroundLoans > 0 }
    }

    func testOpenSSHChaCha20Poly1305TransfersAcrossRekeys() async throws {
        let cipher = "chacha20-poly1305@openssh.com"
        let server = try await limitedServer(sessions: 10, options: [
            "Ciphers=" + cipher, "LogLevel=DEBUG3", "RekeyLimit=32K", "KexAlgorithms=mlkem768x25519-sha256",
            // No overlap with the client's MAC list. OpenSSH AEAD has its own authentication.
            "MACs=hmac-sha2-512"
        ])
        let (service, profile) = (server.service, server.profile)
        let root = server.fixture.files
        let name = UUID().uuidString + ".bin"
        let local = URL(fileURLWithPath: server.directory).appendingPathComponent(name)
        var bytes = Data()
        for _ in 0..<2048 { bytes.append(contentsOf: UInt8.min...UInt8.max) }
        bytes.append(42)
        try bytes.write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        let before = try await service.listDirectory(profile: profile, path: root)
        XCTAssertFalse(before.entries.contains { $0.name == name })
        let initial = try server.log().components(separatedBy: "SSH2_MSG_NEWKEYS received").count - 1
        XCTAssertGreaterThanOrEqual(initial, 1)

        let entry = try await service.uploadFile(profile: profile,
            request: .init(directory: root, name: name, conflict: .fail,
                           partialName: UploadRequest.partialName(for: UUID()), limit: UInt64(bytes.count)),
            source: LocalFileTransferSource(url: local), started: { _, _ in }, progress: { _ in })
        defer { try? FileManager.default.removeItem(atPath: entry.path) }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
        let download = try await service.readFile(profile: profile, path: entry.path, limit: bytes.count)
        XCTAssertEqual(download, bytes)
        let after = try await service.listDirectory(profile: profile, path: root)
        XCTAssertTrue(after.entries.contains { $0.name == name })
        let log = try server.log()
        XCTAssertTrue(log.contains("will use strict KEX ordering"))
        XCTAssertTrue(log.contains("server->client cipher: " + cipher))
        XCTAssertTrue(log.contains("client->server cipher: " + cipher))
        XCTAssertGreaterThan(log.components(separatedBy: "SSH2_MSG_NEWKEYS received").count - 1, initial)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
    }

    func testDropbearCipherOfferWithCurve25519AgreesOnChaCha20() async throws {
        try await assertKeyExchange("curve25519-sha256", options: [
            "KexAlgorithms=curve25519-sha256", "Ciphers=chacha20-poly1305@openssh.com,aes128-ctr,aes256-ctr"
        ])
    }

    func testOpenSSHChaCha20WithSHA384AndSHA512KeyExchange() async throws {
        // SHA-384 needs a partial second digest. SHA-512 fills the key in one.
        for algorithm in ["ecdh-sha2-nistp384", "sntrup761x25519-sha512"] {
            try await assertKeyExchange(algorithm, options: [
                "KexAlgorithms=" + algorithm, "Ciphers=chacha20-poly1305@openssh.com"
            ])
        }
    }

    func testServerWithOnlyCTRCiphersReportsNoCommonAlgorithms() async throws {
        try await assertNoCommonAlgorithms(options: ["Ciphers=aes128-ctr,aes256-ctr"], serverLog: "no matching cipher found")
    }

    /// A key-exchange mismatch fails negotiation with the same error while AES-GCM is on offer, so the message
    /// must not tell the administrator to enable a cipher the server already has.
    func testServerWithoutCommonKeyExchangeReportsNoCommonAlgorithms() async throws {
        try await assertNoCommonAlgorithms(
            options: ["KexAlgorithms=diffie-hellman-group14-sha256"], serverLog: "no matching key exchange method found")
    }

    /// The app offers the post-quantum hybrid first, so it is what OpenSSH (which has supported it since 9.9)
    /// agrees on. Keys derived differently from OpenSSH's would fail the host signature or the first packet.
    func testOpenSSHAgreesOnThePostQuantumHybridKeyExchange() async throws {
        try await assertKeyExchange("mlkem768x25519-sha256", options: [])
    }

    func testStrictOpenSSHRekeysDuringAPostQuantumFileRead() async throws {
        let server = try await limitedServer(sessions: 10, options: ["LogLevel=DEBUG3", "RekeyLimit=32K"])
        var profile = server.profile
        profile.requiresPostQuantumKeyExchange = true
        _ = try await server.service.listDirectory(profile: profile, path: server.fixture.files)

        let path = server.fixture.files + "/large-report.md"
        let bytes = try await server.service.readFile(profile: profile, path: path, limit: 262_144)
        XCTAssertEqual(bytes, try Data(contentsOf: URL(fileURLWithPath: path)))
        _ = try await server.service.listDirectory(profile: profile, path: server.fixture.files + "/empty")

        let log = try server.log()
        XCTAssertTrue(log.contains("will use strict KEX ordering"))
        XCTAssertGreaterThanOrEqual(log.components(separatedBy: "SSH2_MSG_NEWKEYS received").count - 1, 2)
        XCTAssertTrue(log.contains("dequeue packet: 94"), "OpenSSH sent queued SSH_MSG_CHANNEL_DATA with refreshed keys")
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        let reported = await server.service.keyExchange(of: profile.id)
        XCTAssertEqual(reported, ConnectionKeyExchange(destination: "mlkem768x25519-sha256"))
    }

    /// OpenSSH 9.9 to 10.x without ML-KEM enabled still has Streamlined NTRU Prime, which the app prefers
    /// to a classical exchange.
    func testServerWithoutMLKEMAgreesOnStreamlinedNTRUPrime() async throws {
        try await assertKeyExchange("sntrup761x25519-sha512", options: ["KexAlgorithms=curve25519-sha256,sntrup761x25519-sha512"])
    }

    /// OpenSSH 8.5 to 9.8 knows Streamlined NTRU Prime only by its vendor name.
    func testOlderOpenSSHAgreesOnStreamlinedNTRUPrimeByItsVendorName() async throws {
        try await assertKeyExchange("sntrup761x25519-sha512@openssh.com",
                                    options: ["KexAlgorithms=curve25519-sha256,sntrup761x25519-sha512@openssh.com"])
    }

    /// A server without either hybrid, such as OpenSSH before 8.5, still connects with a classical exchange.
    func testServerWithoutAPostQuantumHybridFallsBackToCurve25519() async throws {
        try await assertKeyExchange("curve25519-sha256", options: ["KexAlgorithms=curve25519-sha256"])
    }

    private func assertKeyExchange(_ algorithm: String, options: [String]) async throws {
        let server = try await limitedServer(sessions: 10, options: options + ["LogLevel=DEBUG1"])
        let listing = try await server.service.listDirectory(profile: server.profile, path: server.fixture.files)
        XCTAssertFalse(listing.entries.isEmpty)
        // sshd ends its lines with CR LF, which Swift reads as one character.
        let agreed = try server.log().split(whereSeparator: \.isNewline).compactMap { line in
            line.range(of: "kex: algorithm: ").flatMap { line[$0.upperBound...].split(separator: " ").first.map(String.init) }
        }
        XCTAssertEqual(agreed, [algorithm])
        // What the app reports is what the server logged.
        let reported = await server.service.keyExchange(of: server.profile.id)
        XCTAssertEqual(reported, ConnectionKeyExchange(destination: algorithm))
        XCTAssertEqual(reported?.isPostQuantum, KeyExchangeAlgorithm.isPostQuantum(algorithm))
        let other = await server.service.keyExchange(of: UUID())
        XCTAssertNil(other, "Only the open connection's key exchange is reported")
        await server.service.disconnect()
        let disconnected = await server.service.keyExchange(of: server.profile.id)
        XCTAssertNil(disconnected)
    }

    /// With the requirement, a server offering only classical key exchanges is refused, and the message says why.
    func testRequiredPostQuantumKeyExchangeRefusesAClassicalOnlyServer() async throws {
        let server = try await limitedServer(sessions: 10, options: ["KexAlgorithms=curve25519-sha256,ecdh-sha2-nistp256"])
        var profile = server.profile; profile.requiresPostQuantumKeyExchange = true
        do {
            _ = try await server.service.listDirectory(profile: profile, path: server.fixture.files)
            XCTFail("A classical-only server must be refused")
        } catch RemoteFileError.securityFailure(let message) {
            XCTAssertEqual(message, SFTPRemoteFileService.noPostQuantumKeyExchange(jumpHost: false))
        }
        try await waitForLog(server, containing: "no matching key exchange method found")
        XCTAssertFalse(try server.log().contains("Accepted publickey"), "Nothing is signed for a server that was refused")
        // Without the requirement the same server is reached, classically.
        _ = try await server.service.listDirectory(profile: server.profile, path: server.fixture.files)
        let reported = await server.service.keyExchange(of: server.profile.id)
        XCTAssertEqual(reported?.isPostQuantum, false)
    }

    /// With the requirement, either hybrid will do, under any name OpenSSH has given it.
    func testRequiredPostQuantumKeyExchangeConnectsWithEitherHybrid() async throws {
        for (options, expected) in [([String](), "mlkem768x25519-sha256"),
                                    (["KexAlgorithms=curve25519-sha256,sntrup761x25519-sha512@openssh.com"], "sntrup761x25519-sha512@openssh.com")] {
            let server = try await limitedServer(sessions: 10, options: options)
            var profile = server.profile; profile.requiresPostQuantumKeyExchange = true
            _ = try await server.service.listDirectory(profile: profile, path: server.fixture.files)
            let reported = await server.service.keyExchange(of: profile.id)
            XCTAssertEqual(reported, ConnectionKeyExchange(destination: expected))
        }
    }

    /// The requirement explains only a key-exchange mismatch; a missing cipher still gets the general message.
    func testRequirementLeavesOtherMismatchesWithTheGeneralMessage() async throws {
        let server = try await limitedServer(sessions: 10, options: ["Ciphers=aes128-ctr"])
        var profile = server.profile; profile.requiresPostQuantumKeyExchange = true
        do {
            _ = try await server.service.listDirectory(profile: profile, path: server.fixture.files)
            XCTFail("A CTR-only server must not connect")
        } catch RemoteFileError.securityFailure(let message) {
            XCTAssertEqual(message, SFTPRemoteFileService.noCommonAlgorithms(jumpHost: false))
        }
    }

    /// Installing a key sends the account password, so with the requirement it is never sent over a classical exchange.
    func testKeyInstallationWithTheRequirementNeverReachesAClassicalOnlyServer() async throws {
        let server = try await limitedServer(sessions: 10, options: ["KexAlgorithms=curve25519-sha256"])
        let identity = try await IdentityStore(secretStore: FixtureIdentitySecrets()).generate(name: "Install")
        var request = try PublicKeyInstallationRequest(host: server.profile.host, port: server.profile.port,
                                                       username: server.profile.username, identity: identity)
        request.requiresPostQuantumKeyExchange = true
        let trust = try HostTrustStore(fileURL: URL(fileURLWithPath: server.directory).appendingPathComponent("install-trust-\(UUID().uuidString).json"))
        do {
            _ = try await SSHPublicKeyInstaller(trust: trust, timeoutSeconds: 60).install(request, password: "never-sent")
            XCTFail("A classical-only server must be refused")
        } catch PublicKeyInstallationError.noPostQuantumKeyExchange {}
        try await waitForLog(server, containing: "no matching key exchange method found")
    }

    private func waitForLog(_ server: LimitedServer, containing text: String) async throws {
        try await waitUntil("The server must log \"\(text)\": \((try? server.log()) ?? "no log")") { try server.log().contains(text) }
    }

    private func assertNoCommonAlgorithms(options: [String], serverLog: String) async throws {
        let server = try await limitedServer(sessions: 10, options: options)
        do {
            _ = try await server.service.listDirectory(profile: server.profile, path: server.fixture.files)
            XCTFail("A server with no algorithms in common must not connect")
        } catch RemoteFileError.securityFailure(let message) {
            XCTAssertEqual(message, SFTPRemoteFileService.noCommonAlgorithms(jumpHost: false))
        }
        // The client fails as soon as it reads the server's offer, which can be before sshd has read the
        // client's and logged its refusal, so wait for the line rather than reading the log once.
        try await waitForLog(server, containing: serverLog)
    }

    func testFolderFilesQueueOutsideIdleWhileDiscoveryOwnsTheOnlySlot() async throws {
        for cancelAll in [false, true] {
            let server = try await limitedServer(sessions: 1)
            let (root, files) = try smallFiles(230, size: 8, in: server.fixture)
            let folder = try await preparedFolder(server, root: root)
            await server.service.setTransferTimings(idle: .seconds(1), closeGrace: .milliseconds(300))
            let gate = ListingGate(), pages = LockedCount()
            let walk = Task {
                try await folder.list(root) { _ in
                    let page = pages.add(1)
                    if page == 1 { await gate.wait() }
                    // Healthy discovery makes progress more often than once
                    // per second, but owns the slot for longer than a second.
                    if page <= 3 { try await Task.sleep(for: .milliseconds(400)) }
                }
            }
            addTeardownBlock { walk.cancel(); await gate.open() }
            try await waitUntil("first page") { pages.value == 1 }
            let firstTarget = temporaryURL(), secondTarget = temporaryURL()
            let first = Task {
                _ = try await folder.get(root + "/0.bin", into: firstTarget, size: 8, date: nil, limit: 8,
                                         resume: nil, progress: { _ in })
            }
            defer { first.cancel() }
            try await waitUntil("first borrower behind a live walk") { await server.service.queuedFolderFiles == 1 }
            let second = Task {
                _ = try await folder.get(root + "/1.bin", into: secondTarget, size: 8, date: nil, limit: 8,
                                         resume: nil, progress: { _ in })
            }
            defer { second.cancel() }
            try await waitUntil("a second ticket joining the same queue") { await server.service.queuedFolderFiles == 2 }
            first.cancel()
            do { try await first.value; XCTFail("A cancelled ticket cannot claim the slot") } catch is CancellationError {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: firstTarget.path))
            if cancelAll {
                second.cancel()
                do { try await second.value; XCTFail("The last queued file must withdraw") } catch is CancellationError {}
                XCTAssertFalse(FileManager.default.fileExists(atPath: secondTarget.path))
            }
            await gate.open()
            try await walk.value
            XCTAssertGreaterThanOrEqual(pages.value, 3)
            if !cancelAll {
                try await second.value
                XCTAssertEqual(try Data(contentsOf: secondTarget), files[1])
            }
            try await folder.list(root) { _ in }
            await folder.finish()
            let metrics = await server.service.metrics()
            XCTAssertEqual(metrics.connections, 1)
            XCTAssertEqual(metrics.foregroundLoans, cancelAll ? 0 : 1)
            XCTAssertTrue(try server.log().contains("no more sessions"))
        }
    }

    func testFolderReservationWaitsForRetiredMetadataOnTheOnlySlot() async throws {
        let server = try await oneChannelServerWithSlowExit()
        let root = server.fixture.files, file = root + "/report.md"
        let folder = try await preparedFolder(server, root: root)
        try await folder.list(root) { _ in }
        let target = temporaryURL()
        do { _ = try await folder.details(root + "/" + UUID().uuidString); XCTFail("The probe must fail") }
        catch RemoteFileError.notFound {}
        _ = try await folder.get(file, into: target, size: nil, date: nil, limit: 1024, resume: nil, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: URL(fileURLWithPath: file)))
        try await folder.list(root + "/empty") { _ in }
        await folder.finish()
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.foregroundLoans, 1)
        XCTAssertTrue(try server.log().contains("no more sessions"))
    }

    func testFolderLoanWaitsForARetiredWalkToReleaseTheOnlySlot() async throws {
        let server = try await oneChannelServerWithSlowExit()
        let root = server.fixture.files, file = root + "/report.md"
        let folder = try await preparedFolder(server, root: root)
        let offered = LockedTestFlag(), gate = ListingGate()
        let walk = Task {
            try await folder.list(root) { _ in
                _ = offered.setOnce()
                await gate.wait()
            }
        }
        addTeardownBlock { walk.cancel(); await gate.open() }
        try await waitUntil("the walk owns the directory handle") { offered.isSet }
        // The first file must consume a real early refusal. Its normal loan
        // then waits on the walk even after the failed probe evicts the cache.
        try await waitForLog(server, containing: "no more sessions")
        let users = await server.service.foregroundChannelUserCount
        XCTAssertEqual(users, 1)
        do { _ = try await folder.details(root + "/" + UUID().uuidString); XCTFail("The probe must fail") }
        catch RemoteFileError.notFound {}
        let cached = await server.service.foregroundChannelUserCount
        XCTAssertEqual(cached, 0)
        let target = temporaryURL()
        let sibling = Task {
            _ = try await folder.get(file, into: target, size: nil, date: nil, limit: 1024, resume: nil, progress: { _ in })
        }
        defer { sibling.cancel() }
        try await waitUntil("the sibling is queued behind the retired walk") { await server.service.queuedFolderFiles == 1 }
        let queued = await server.service.metrics()
        XCTAssertEqual(queued.foregroundLoans, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        await gate.open()
        try await walk.value
        try await sibling.value
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: URL(fileURLWithPath: file)))
        try await folder.list(root + "/empty") { _ in }
        await folder.finish()
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.foregroundLoans, 1)
        XCTAssertEqual(metrics.fileOperations, 1)
    }

    func testFailedChildCreationLeavesTheOnlySlotForAnEmptySiblingUpload() async throws {
        let server = try await oneChannelServerWithSlowExit()
        let root = server.fixture.files + "/" + UUID().uuidString
        let folder = try await preparedFolder(server, root: root, direction: .upload)
        try await folder.create(root)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await folder.establish(root, id: folder.job.id)
        let taken = URL(fileURLWithPath: root + "/taken"), source = temporaryURL()
        try Data([1]).write(to: taken)
        try Data().write(to: source)
        let version = try LocalFileTransferSource.version(of: source)
        do { try await folder.create(taken.path); XCTFail("MKDIR must not replace a file") }
        catch RemoteFileError.operationFailed {}
        let attempt = FolderUploadAttempt(requiresExclusivePublication: false) { _ in }
        _ = try await folder.put(root + "/empty", from: source, id: UUID(), version: version,
                                 resume: false, attempt: attempt, progress: { _ in })
        XCTAssertEqual(attempt.outcome, .publication)
        try await folder.release(root, id: folder.job.id)
        await folder.finish()
        XCTAssertEqual(try Data(contentsOf: taken), Data([1]))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: root + "/empty")), Data())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root).sorted(), ["empty", "taken"])
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.foregroundLoans, 1)
        XCTAssertTrue(try server.log().contains("no more sessions"))
    }

    /// A fresh folder starts with a listing. On resume a saved ledger row can
    /// reach GET first. In either order an idle batch must yield to the next walk.
    func testFolderBatchReturnsTheSlotForTheNextDirectoryInEitherOrder() async throws {
        for (listingFirst, slots) in [(true, 1), (false, 1), (false, 2)] {
            let server = try await limitedServer(sessions: slots)
            let root = server.fixture.files, file = root + "/report.md"
            let expected = try Data(contentsOf: URL(fileURLWithPath: file))
            let folder = try await preparedFolder(server, root: root)
            if listingFirst { try await folder.list(root) { _ in } }
            let before = await server.service.metrics()
            XCTAssertEqual(before.foregroundLoans, 0, "Only an admitted file may borrow the directory slot")
            for index in 0..<2 {
                let target = temporaryURL()
                _ = try await folder.get(file, into: target, size: UInt64(expected.count), date: nil,
                                         limit: 1024, resume: nil, progress: { _ in })
                XCTAssertEqual(try Data(contentsOf: target), expected)
                if index == 0 { try await folder.list(root + "/empty") { _ in } }
            }
            await folder.finish()
            let after = await server.service.metrics()
            XCTAssertEqual(after.connections, 1)
            XCTAssertEqual(after.foregroundLoans, slots == 1 ? 2 : 1, "A first-file reservation must not imply a one-slot limit")
            XCTAssertEqual(try server.log().contains("no more sessions"), slots == 1)
        }
    }

    // Keep stdout open, consume INIT without returning VERSION, exit on socket EOF.
    private static let holdVersion = "while IFS= read -r line; do :; done; exit 0"
    private static let slowSubsystemExit = "/usr/libexec/sftp-server; exec </dev/null >/dev/null 2>&1; sleep 1; exit 0"

    func testColdFolderStartsBothChannelsBeforeDirectoryVersionAndDrainsOnCancellation() async throws {
        let (server, starts) = try await folderChannelServer(first: Self.holdVersion, second: Self.holdVersion)
        let root = server.fixture.files
        let folder = try await preparedFolder(server, root: root)
        let listing = Task {
            try await folder.list(root) { _ in XCTFail("No page is valid before VERSION") }
        }
        defer { listing.cancel() }
        try await waitUntil("Both SSH subsystems while the directory still owes VERSION") {
            (try? Self.subsystems(starts)) == 2
        }
        listing.cancel()
        let drained = LockedTestFlag()
        let finish = Task {
            defer { _ = drained.setOnce() }
            do { try await listing.value; XCTFail("A cancelled listing cannot succeed") } catch is CancellationError {}
            await folder.finish()
        }
        defer { finish.cancel() }
        try await waitUntil("Cancellation must release both pending opens", within: .seconds(4)) { drained.isSet }
        try await finish.value
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.sftpChannels, 2)
        XCTAssertEqual(metrics.foregroundLoans, 0)
        XCTAssertEqual(metrics.fileOperations, 0)
        let exchange = await server.service.keyExchange(of: server.profile.id)
        XCTAssertNil(exchange)
    }

    func testFolderOpensTheFileChannelBeforeAcceptingTheFirstListingPage() async throws {
        let (server, starts) = try await folderChannelServer()
        let root = server.fixture.files, file = root + "/report.md"
        let folder = try await preparedFolder(server, root: root)
        let received = LockedTestFlag()
        try await folder.list(root) { _ in
            guard received.setOnce() else { return }
            // No member can be admitted until this page has been journalled.
            try await waitUntil("a second OpenSSH subsystem during listing") { try Self.subsystems(starts) == 2 }
        }
        XCTAssertTrue(received.isSet)
        let target = temporaryURL()
        _ = try await folder.get(file, into: target, size: nil, date: nil, limit: 1024, resume: nil, progress: { _ in })
        await folder.finish()
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: URL(fileURLWithPath: file)))
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.sftpChannels, 2)
        XCTAssertEqual(try Self.subsystems(starts), 2, "The file must reuse the early open")
    }

    func testFolderCreationOpensTheSecondChannelWithoutPublishingAnUpload() async throws {
        let (server, starts) = try await folderChannelServer()
        let root = server.fixture.files + "/" + UUID().uuidString
        let folder = try await preparedFolder(server, root: root, direction: .upload)
        try await folder.create(root)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await waitUntil("a second OpenSSH subsystem before any upload") { try Self.subsystems(starts) == 2 }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root), [])
        try await folder.establish(root, id: folder.job.id)
        let source = temporaryURL(), bytes = Data("staged file".utf8)
        try bytes.write(to: source)
        let attempt = FolderUploadAttempt(requiresExclusivePublication: false) { _ in }
        let entry = try await folder.put(root + "/file", from: source, id: UUID(),
                                         version: LocalFileTransferSource.version(of: source), resume: false,
                                         attempt: attempt, progress: { _ in })
        XCTAssertEqual(attempt.outcome, .publication)
        try await folder.release(root, id: folder.job.id)
        await folder.finish()
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root), ["file"])
        XCTAssertEqual(try Self.subsystems(starts), 2)
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.bytesSent, bytes.count)
    }

    func testRequiredMetadataCanClaimTheUnusedFolderChannelDuringAWalk() async throws {
        enum Reply: CaseIterable { case ready, retiring, silent, cancelled }
        for reply in Reply.allCases {
            let second: String
            switch reply {
            case .ready: second = "exec /usr/libexec/sftp-server"
            case .retiring: second = Self.slowSubsystemExit
            case .silent, .cancelled: second = Self.holdVersion
            }
            let (server, starts) = try await folderChannelServer(second: second)
            let root = server.fixture.files, file = root + "/report.md"
            let folder = try await preparedFolder(server, root: root)
            // A cold walk may launch both scripts together. Only the spare
            // should withhold VERSION, so prime the directory channel first.
            _ = try await server.service.listDirectory(profile: server.profile, path: root + "/empty")
            await server.service.setTransferTimings(idle: .seconds(2), closeGrace: reply == .retiring ? .seconds(5) : .milliseconds(500))
            let offered = LockedTestFlag(), gate = ListingGate()
            let walk = Task {
                try await folder.list(root) { _ in
                    _ = offered.setOnce()
                    await gate.wait()
                }
            }
            addTeardownBlock { walk.cancel(); await gate.open() }
            try await waitUntil("both slots and a live directory handle") {
                try offered.isSet && Self.subsystems(starts) == 2
            }
            do { _ = try await folder.details(root + "/" + UUID().uuidString); XCTFail("The missing probe must retire its channel") }
            catch RemoteFileError.notFound {}
            if reply == .retiring {
                // The second miss adopts and immediately retires the spare.
                // That slot can return without releasing the first walk.
                do { _ = try await folder.details(root + "/" + UUID().uuidString); XCTFail("The spare must retire") }
                catch RemoteFileError.notFound {}
            }
            let done = LockedTestFlag()
            let probe = Task {
                defer { _ = done.setOnce() }
                return try await folder.details(file)
            }
            defer { probe.cancel() }
            if reply == .cancelled {
                try await waitUntil("required metadata claimed the silent open", within: .seconds(3)) {
                    await server.service.openingForegroundChannel
                }
                probe.cancel()
            }
            try await waitUntil("metadata must finish before the old walk", within: .seconds(4)) { done.isSet }
            let started = reply == .retiring ? 3 : 2
            XCTAssertEqual(try Self.subsystems(starts), started)
            switch reply {
            case .ready, .retiring:
                let expected = try Data(contentsOf: URL(fileURLWithPath: file))
                let version = try await probe.value
                XCTAssertEqual(version.size, UInt64(expected.count))
                await gate.open()
                try await walk.value
                let target = temporaryURL()
                _ = try await folder.get(file, into: target, size: version.size, date: version.modifiedAt, limit: 1024,
                                         resume: nil, progress: { _ in })
                XCTAssertEqual(try Data(contentsOf: target), expected)
                XCTAssertEqual(try Self.subsystems(starts), started + 1)
            case .silent, .cancelled:
                do { _ = try await probe.value; XCTFail("No metadata can arrive without VERSION") }
                catch is CancellationError where reply == .cancelled {}
                catch RemoteFileError.connectionEnded where reply == .silent {}
                try await waitUntil("the unresponsive open drains even after cancellation", within: .seconds(4)) {
                    await !server.service.openingForegroundChannel
                }
                walk.cancel()
                await gate.open()
                _ = try? await walk.value
            }
            await folder.finish()
            let metrics = await server.service.metrics()
            XCTAssertEqual(metrics.connections, 1)
            let exchange = await server.service.keyExchange(of: server.profile.id)
            XCTAssertNil(exchange)
        }
    }

    func testRequiredMetadataWaitsForTheRetiredWalkButBoundsAnUnansweredClose() async throws {
        for silentClose in [false, true] {
            let release = temporaryURL(), closing = temporaryURL()
            let server: LimitedServer
            if silentClose {
                // Keep the SSH slot occupied after the directory handle is
                // closed and sftp-server exits, until the probe has failed.
                try Data().write(to: release)
                server = try await oneChannelServerWithSlowExit(afterExit: """
                : > '\(closing.path)'
                while test -f '\(release.path)'; do sleep 0.1; done
                """)
            } else {
                server = try await limitedServer(sessions: 1)
            }
            defer { try? FileManager.default.removeItem(at: release) }
            let root = server.fixture.files, file = root + "/report.md"
            let folder = try await preparedFolder(server, root: root)
            await server.service.setTransferTimings(idle: .seconds(60), closeGrace: .milliseconds(500))
            let offered = LockedTestFlag(), gate = ListingGate()
            let walk = Task {
                try await folder.list(root) { _ in
                    _ = offered.setOnce()
                    await gate.wait()
                }
            }
            addTeardownBlock { walk.cancel(); await gate.open() }
            try await waitUntil("a live directory handle") { offered.isSet }
            try await waitForLog(server, containing: "no more sessions")
            do { _ = try await folder.details(root + "/" + UUID().uuidString); XCTFail("The probe must retire the walk") }
            catch RemoteFileError.notFound {}
            if !silentClose {
                let cancelled = Task { try await folder.details(file) }
                defer { cancelled.cancel() }
                try await waitUntil("the first probe is queued on the retired channel") { await server.service.retiredDirectoryWaiters == 1 }
                cancelled.cancel()
                do { _ = try await cancelled.value; XCTFail("The cancelled probe must withdraw") }
                catch is CancellationError {}
                let waiting = await server.service.retiredDirectoryWaiters
                XCTAssertEqual(waiting, 0)
            }
            let done = LockedTestFlag()
            let probe = Task {
                defer { _ = done.setOnce() }
                return try await folder.details(file)
            }
            defer { probe.cancel() }
            try await waitUntil("the replacement probe is queued") { await server.service.retiredDirectoryWaiters == 1 }
            if !silentClose {
                try await Task.sleep(for: .milliseconds(1500))
                XCTAssertFalse(done.isSet, "An active walk cannot spend the subsequent CLOSE grace")
            }
            await gate.open()
            try await walk.value
            if silentClose {
                try await waitUntil("the subsystem exited but SSH still holds CLOSE") { FileManager.default.fileExists(atPath: closing.path) }
                try await waitUntil("refused replacement opens are bounded", within: .seconds(5)) { done.isSet }
                do { _ = try await probe.value; XCTFail("An unanswered CLOSE cannot yield its slot") }
                catch RemoteFileError.unavailable {}
            } else {
                let version = try await probe.value
                let target = temporaryURL()
                _ = try await folder.get(file, into: target, size: version.size, date: version.modifiedAt, limit: 1024,
                                         resume: nil, progress: { _ in })
                XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: URL(fileURLWithPath: file)))
            }
            await folder.finish()
            let metrics = await server.service.metrics()
            XCTAssertEqual(metrics.connections, 1)
            XCTAssertEqual(metrics.fileOperations, silentClose ? 0 : 1)
        }
    }

    func testRequiredMetadataCanReclaimAClaimedFolderChannelDuringAWalk() async throws {
        enum Handoff: CaseIterable { case idle, active, grantedBeforeRetirement }
        for handoff in Handoff.allCases {
            let (server, starts) = try await folderChannelServer(second: handoff == .grantedBeforeRetirement
                                                                ? Self.slowSubsystemExit : "exec /usr/libexec/sftp-server")
            let (root, files) = try smallFiles(2, size: 32, in: server.fixture)
            let folder = try await preparedFolder(server, root: root)
            // Make the slow-exit script the file channel, even with early INIT.
            _ = try await server.service.listDirectory(profile: server.profile, path: root)
            let offered = LockedTestFlag(), walkGate = ListingGate()
            let walk = Task {
                try await folder.list(root) { _ in
                    _ = offered.setOnce()
                    await walkGate.wait()
                }
            }
            addTeardownBlock { walk.cancel(); await walkGate.open() }
            try await waitUntil("a live walk and a spare slot") { try offered.isSet && Self.subsystems(starts) == 2 }
            let before = temporaryURL(), after = temporaryURL(), valid = root + "/1.bin"
            let running = LockedTestFlag(), fileGate = ListingGate()
            let first = Task {
                _ = try await folder.get(root + "/0.bin", into: before, size: 32, date: nil, limit: 32, resume: nil) { _ in
                    if handoff == .active, running.setOnce() { await fileGate.wait() }
                }
            }
            addTeardownBlock { first.cancel(); await fileGate.open() }
            if handoff == .active { try await waitUntil("first file open") { running.isSet } }
            else { try await first.value }
            let original = await server.service.metrics()
            XCTAssertEqual(original.foregroundLoans, 0)
            let channels = await server.service.activeTransferChannelCount
            XCTAssertEqual(channels, 1)

            let granted = LockedTestFlag(), probeGate = ListingGate(), done = LockedTestFlag()
            func probe() -> Task<TransferSourceVersion, Error> {
                Task {
                    defer { _ = done.setOnce() }
                    return try await folder.details(valid)
                }
            }
            let early = handoff == .grantedBeforeRetirement ? ForegroundAdmission.$observer.withValue({ acquired in
                if !acquired, granted.setOnce() { await probeGate.wait() }
            }) { probe() } : nil
            addTeardownBlock { early?.cancel(); await probeGate.open() }
            if early != nil { try await waitUntil("metadata grant before retirement") { granted.isSet } }
            do { _ = try await folder.details(root + "/missing"); XCTFail("The missing probe must retire its channel") }
            catch RemoteFileError.notFound {}
            if handoff == .active {
                let cancelled = Task { try await folder.details(valid) }
                defer { cancelled.cancel() }
                try await waitUntil("the probe waits for the active file") { await server.service.foregroundLoanWaiterCount == 1 }
                cancelled.cancel()
                do { _ = try await cancelled.value; XCTFail("The cancelled probe cannot claim the slot") }
                catch is CancellationError {}
                try await waitUntil("the cancelled probe withdraws") { await server.service.foregroundLoanWaiterCount == 0 }
            }
            let required = early ?? probe()
            defer { required.cancel() }
            await probeGate.open()
            if handoff == .active {
                try await waitUntil("a later probe requests the same slot") { await server.service.foregroundLoanWaiterCount == 1 }
                await fileGate.open()
                try await first.value
            }
            XCTAssertEqual(try Data(contentsOf: before), files[0])
            try await waitUntil("metadata must finish before the old walk", within: .seconds(10)) { done.isSet }
            let version = try await required.value
            XCTAssertEqual(version.size, 32)
            XCTAssertEqual(try Self.subsystems(starts), 3)
            await walkGate.open()
            try await walk.value
            _ = try await folder.get(valid, into: after, size: version.size, date: version.modifiedAt, limit: 32,
                                     resume: nil, progress: { _ in })
            await folder.finish()
            XCTAssertEqual(try Data(contentsOf: after), files[1])
            let metrics = await server.service.metrics()
            XCTAssertEqual(metrics.connections, 1)
            XCTAssertEqual(metrics.fileOperations, 2)
            XCTAssertEqual(metrics.bytesReceived, 64)
        }
    }

    func testFailedEarlyFolderOpenLeavesTheFirstFileItsOwnAttempt() async throws {
        let (server, starts) = try await folderChannelServer(second: "exit 1")
        let root = server.fixture.files, file = root + "/report.md"
        let folder = try await preparedFolder(server, root: root)
        // Give the failing script to the file subsystem regardless of process scheduling.
        _ = try await server.service.listDirectory(profile: server.profile, path: root + "/empty")
        try await folder.list(root) { _ in }
        try await waitUntil("the second subsystem must exit before VERSION") { try Self.subsystems(starts) == 2 }
        let target = temporaryURL()
        _ = try await folder.get(file, into: target, size: nil, date: nil, limit: 1024, resume: nil, progress: { _ in })
        await folder.finish()
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: URL(fileURLWithPath: file)))
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(try Self.subsystems(starts), 3)
    }

    func testFolderEndsThePrivateLoginOnAnUnansweredSSHChannelOpen() async throws {
        let (port, log) = try await startLimitedSSHD(sessions: 2, options: ["LogLevel=DEBUG3"])
        let proxy = try await ReplyStallingProxy.start(target: port)
        addTeardownBlock { await proxy.stop() }
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Late channel confirmation", port: proxy.port)
        let server = LimitedServer(service: service, profile: profile, fixture: fixture, directory: fixture.directory, logURL: log)
        let root = fixture.files
        let folder = try await preparedFolder(server, root: root)
        _ = try await service.listDirectory(profile: profile, path: root)
        // Count SSH_MSG_CHANNEL_OPEN_CONFIRMATION, including an SSH slot
        // that the client never got far enough to start a subsystem on.
        func confirmations() throws -> Int {
            try server.log().components(separatedBy: "send packet: type 91").count - 1
        }
        XCTAssertEqual(try confirmations(), 1)
        proxy.stallReplies()
        let walk = Task {
            try await folder.list(root) { _ in XCTFail("No page can pass the relay") }
        }
        defer { walk.cancel(); proxy.resumeReplies() }
        try await waitUntil("the second SSH channel was accepted but its reply is held", within: .seconds(5)) {
            try proxy.heldReplyBytes > 0 && confirmations() == 2
        }
        // Exercise Citadel's real 15 s setup timer, inside the fixture's
        // 60 s walk budget. A parent socket close releases both SSH slots.
        try await waitUntil("the private connection closes before any file or job teardown", within: .seconds(25)) {
            !proxy.hasConnectedClient
        }
        proxy.resumeReplies()
        do { try await walk.value; XCTFail("The failed connection cannot seal the walk") }
        catch RemoteFileError.connectionEnded {}
        catch RemoteFileError.timedOut {}
        let target = temporaryURL()
        do {
            _ = try await folder.get(root + "/report.md", into: target, size: nil, date: nil, limit: 1024,
                                     resume: nil, progress: { _ in XCTFail("The timed-out job cannot issue file requests") })
            XCTFail("A late member cannot log in again or borrow the remaining slot")
        } catch RemoteFileError.timedOut {}
        await folder.finish()
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.foregroundLoans, 0)
        XCTAssertEqual(try confirmations(), 2)
        XCTAssertFalse(try server.log().contains("no more sessions"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testFolderDrainsAnUnansweredEarlyChannelOnWalkCancellationOrFileIdle() async throws {
        for admit in [false, true] {
            let (server, starts) = try await folderChannelServer(second: Self.holdVersion)
            let root = server.fixture.files
            let folder = try await preparedFolder(server, root: root)
            // Only the file subsystem should withhold its VERSION in these cases.
            _ = try await server.service.listDirectory(profile: server.profile, path: root + "/empty")
            await server.service.setTransferTimings(idle: .seconds(1), closeGrace: .milliseconds(100))
            let offered = LockedTestFlag()
            let walk = Task {
                try await folder.list(root) { _ in
                    _ = offered.setOnce()
                    if !admit { try await Task.sleep(for: .seconds(30)) }
                }
            }
            defer { walk.cancel() }
            try await waitUntil("a listing page and an unanswered second subsystem") {
                try offered.isSet && Self.subsystems(starts) == 2
            }
            if !admit { walk.cancel() }
            do {
                try await walk.value
                XCTAssertTrue(admit, "A cancelled page cannot seal discovery")
            } catch is CancellationError where !admit {}
            let target = temporaryURL(), done = LockedTestFlag()
            let job = Task {
                defer { _ = done.setOnce() }
                if admit {
                    do {
                        _ = try await folder.get(root + "/report.md", into: target, size: nil, date: nil, limit: 1024,
                                                 resume: nil, progress: { _ in XCTFail("No bytes can arrive before VERSION") })
                        XCTFail("An unanswered channel must time out")
                    } catch RemoteFileError.timedOut {}
                }
                await folder.finish()
            }
            defer { job.cancel() }
            try await waitUntil("Closing the private socket must release the opener", within: .seconds(4)) { done.isSet }
            try await job.value
            let exchange = await server.service.keyExchange(of: server.profile.id)
            XCTAssertNil(exchange)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertEqual(try Self.subsystems(starts), 2)
        }
    }

    /// Count actual sshd subsystem starts, independently of client counters.
    private func folderChannelServer(first: String = "exec /usr/libexec/sftp-server",
                                     second: String = "exec /usr/libexec/sftp-server") async throws -> (LimitedServer, String) {
        let script = try OpenSSHFixture().directory + "/folder-channel-" + UUID().uuidString
        let starts = script + ".starts"
        try """
        #!/bin/sh
        echo $$ >> '\(starts)'
        if mkdir '\(script).first' 2>/dev/null; then \(first); fi
        if mkdir '\(script).second' 2>/dev/null; then \(second); fi
        exec /usr/libexec/sftp-server
        """.write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        return (try await limitedServer(sessions: 2, options: ["ForceCommand=" + script]), starts)
    }

    private static func subsystems(_ log: String) throws -> Int {
        try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").count
    }

    private func preparedFolder(_ server: LimitedServer, root: String,
                                direction: FolderTransfer.Direction = .download) async throws -> FolderSFTPService {
        let host = server.service
        let job = FolderTransfer(profile: server.profile, name: RemotePath.name(of: root), remotePath: root,
                                 direction: direction, trusted: await host.trustedHostKeys(for: server.profile))
        let folder = FolderSFTPService(job, MultiHostFileService { host })
        try await folder.prepare(job)
        return folder
    }

    private struct LimitedServer {
        let service: SFTPRemoteFileService
        let profile: ConnectionProfile
        let fixture: OpenSSHFixture
        let directory: String
        let logURL: URL
        func log() throws -> String { try String(contentsOf: logURL, encoding: .utf8) }
    }

    /// A second, disposable daemon from the usual fixture's keys and configuration, allowing `sessions` channels.
    private func limitedServer(sessions: Int, options: [String] = []) async throws -> LimitedServer {
        let (port, logURL) = try await startLimitedSSHD(sessions: sessions, options: options)
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Limited fixture \(sessions)", port: port)
        return LimitedServer(service: service, profile: profile, fixture: fixture, directory: fixture.directory, logURL: logURL)
    }
    #endif

    func testCancellingOneTransferWalkLetsItsPeerFinishOnTheSharedChannel() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Concurrent transfer walks")
        let (folder, files) = try smallFiles(820, size: 8, in: fixture)
        let root = try await service.listDirectory(profile: profile, path: folder).path
        let before = await service.metrics()
        let gate = ListingGate(), pages = LockedList<[RemoteEntry]>()
        // Both handles initially have eight READDIRs. The survivor must refill after cancellation,
        // so replies that were already buffered are insufficient for this test to pass.
        let survivor = Task {
            try await service.enumerateForTransfer(profile: profile, path: root, canonicalRoot: root) { entries in
                pages.add(entries)
                await gate.wait()
            }
        }
        addTeardownBlock { survivor.cancel(); await gate.open() }
        try await waitUntil("the first directory page") { !pages.values.isEmpty }
        let started = LockedTestFlag()
        let cancelled = Task {
            try await service.enumerateForTransfer(profile: profile, path: root, canonicalRoot: root) { _ in
                _ = started.setOnce()
                try await Task.sleep(for: .seconds(30))
            }
        }
        addTeardownBlock { cancelled.cancel() }
        try await waitUntil("two simultaneous walkers") { started.isSet }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("A cancelled walk must not succeed") } catch is CancellationError {}
        await gate.open()
        try await survivor.value
        let entries = pages.values.flatMap { $0 }
        XCTAssertEqual(entries.count, files.count)
        XCTAssertEqual(Set(entries.map(\.name)), Set(files.indices.map { "\($0).bin" }))
        let after = await service.metrics()
        XCTAssertEqual(after.connections, before.connections)
        XCTAssertEqual(after.sftpChannels, before.sftpChannels + 1)
        XCTAssertEqual(after.directoryOperations, before.directoryOperations + 1)
    }

    func testOfflineFolderSnapshotStaysConfinedAndReadableAfterDisconnect() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Offline folder")
        let tree = fixture.files + "/offline-tree-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: tree + "/Nested", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: tree + "/Empty", withIntermediateDirectories: true)
        try Data("root bytes".utf8).write(to: URL(fileURLWithPath: tree + "/root.txt"))
        try Data("nested bytes".utf8).write(to: URL(fileURLWithPath: tree + "/Nested/child.txt"))
        try FileManager.default.createSymbolicLink(atPath: tree + "/link", withDestinationPath: fixture.files + "/original.txt")
        let canonical = try await service.listDirectory(profile: profile, path: tree).path
        let local = temporaryURL()
        let store = try OfflineFileStore(directory: local)
        let folder = try await store.pinFolder(profile: profile, path: canonical, service: service)
        XCTAssertEqual(folder.fileIDs.count, 2); XCTAssertEqual(folder.directories.count, 3); XCTAssertEqual(folder.skippedLinks, 1)
        let files = await store.snapshot(), member = try XCTUnwrap(files.first { $0.path.hasSuffix("child.txt") })
        let destination = local.appendingPathComponent("redirect-must-not-download")
        do {
            _ = try await service.downloadSnapshotFile(profile: profile, path: canonical + "/link", canonicalRoot: canonical,
                destination: destination, limit: 100, progress: { _ in })
            XCTFail("An alias must not be followed by snapshot downloads")
        } catch RemoteDocumentLinkError.outsideConnection { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try FileManager.default.moveItem(atPath: tree, toPath: tree + "-original")
        try FileManager.default.createSymbolicLink(atPath: tree, withDestinationPath: tree + "-original")
        do {
            _ = try await service.downloadSnapshotFile(profile: profile, path: canonical + "/root.txt", canonicalRoot: canonical,
                destination: destination, limit: 100, progress: { _ in })
            XCTFail("A redirected snapshot root must fail before reading")
        } catch RemoteDocumentLinkError.outsideConnection { }
        await service.disconnect()
        let lease = try await store.lease(member.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("nested bytes".utf8))
    }

    /// A folder's files share one channel, several at a time, and arrive exactly as the server holds them.
    func testOfflineFolderFilesShareOneChannelAndKeepTheServersBytes() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Offline batch")
        let tree = try Self.offlineTree(in: fixture, folders: 3, files: 8)
        // One file too large to overlap, one exactly at the share, and an empty one.
        try Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7) }).write(to: URL(fileURLWithPath: tree + "/folder 0/large.bin"))
        try Data(repeating: 9, count: OfflineFolderDownload.overlappedFileBytes).write(to: URL(fileURLWithPath: tree + "/folder 1/edge.bin"))
        try Data().write(to: URL(fileURLWithPath: tree + "/folder 2/empty.txt"))
        let canonical = try await service.listDirectory(profile: profile, path: tree).path
        // Folders listed ahead of the walk use the session's walk channel, which prefetch has normally opened by now.
        _ = try await service.listDirectoryInBackground(profile: profile, path: canonical)
        let store = try OfflineFileStore(directory: temporaryURL())
        for round in 0..<2 {
            let before = await service.metrics()
            let folder = try await store.pinFolder(profile: profile, path: canonical, service: service)
            let after = await service.metrics()
            XCTAssertEqual(folder.fileIDs.count, 27)
            XCTAssertEqual(after.sftpChannels - before.sftpChannels, 1, "Round \(round): one channel for every file")
            XCTAssertEqual(after.connections, before.connections)
            // Folder 0's eight small files start together; its large file then runs alone.
            XCTAssertGreaterThanOrEqual(after.lastBatchPeakFiles, 8)
            XCTAssertLessThanOrEqual(after.lastBatchPeakFiles, OfflineFolderDownload.concurrentFiles)
            XCTAssertLessThanOrEqual(after.lastBatchPeakBytes, SFTPRemoteFileService.transferReadWindowLimit * 64 * 1024,
                                     "No more in flight than one growing transfer")
            for id in folder.fileIDs {
                let lease = try await store.lease(id)
                let original = try Data(contentsOf: URL(fileURLWithPath: tree + lease.pin.path.dropFirst(canonical.count)))
                XCTAssertEqual(try Data(contentsOf: lease.url), original, lease.pin.path)
            }
        }
    }

    /// A file or folder that becomes a link while the save runs fails it, on the shared channel as on a file's own,
    /// and whether the folder was replaced before it was listed or after it was listed ahead of the walk.
    func testOfflineFolderFailsClosedWhenMembersAreReplacedByLinksDuringTheSave() async throws {
        let (fixture, base, profile) = try await connectedToOpenSSH(name: "Offline replaced")
        // Outside the saved folder, with the same names, so that a file's own checks are what refuse it.
        let decoy = try Self.offlineTree(in: fixture, folders: 1, files: 6) + "/folder 0"
        for replaced in ["file", "folder before listing", "folder after listing"] {
            let tree = try Self.offlineTree(in: fixture, folders: 3, files: 6)
            let canonical = try await base.listDirectory(profile: profile, path: tree).path
            let hook = OfflineSaveHook()
            @Sendable func replace(_ target: String, with destination: String) {
                try? FileManager.default.moveItem(atPath: target, toPath: target + "-moved")
                try? FileManager.default.createSymbolicLink(atPath: target, withDestinationPath: destination)
            }
            switch replaced {
            case "file":
                // After its folder was listed, before it starts. Files start in the walk's order, so file-3 hasn't
                // when file-0 does.
                hook.onStart = { _, path in
                    if path.hasSuffix("/folder 1/file-0.txt") { replace(tree + "/folder 1/file-3.txt", with: fixture.files + "/report.md") }
                }
            case "folder before listing":
                // Once the folder holding it is listed, before any listing of it, ahead or not: its listing refuses it.
                hook.onListed = { path in if path == canonical { replace(tree + "/folder 2", with: fixture.files) } }
            default:
                // Once listed, perhaps ahead of the walk, before its files start: each file's own checks refuse it.
                hook.onListed = { path in if path == canonical + "/folder 2" { replace(tree + "/folder 2", with: decoy) } }
            }
            let store = try OfflineFileStore(directory: temporaryURL())
            let before = await base.metrics()
            do {
                _ = try await store.pinFolder(profile: profile, path: canonical, service: HookedOfflineService(base: base, hook: hook))
                XCTFail("A redirected member must not be saved")
            } catch let error as RemoteDocumentLinkError {
                XCTAssertEqual(error, .outsideConnection)
            }
            await store.cancelAndDrain()
            let saved = await store.librarySnapshot()
            XCTAssertTrue(saved.files.isEmpty); XCTAssertTrue(saved.folders.isEmpty)
            _ = try await base.listDirectory(profile: profile, path: fixture.files)
            let after = await base.metrics()
            XCTAssertEqual(after.connections, before.connections, "A refused file closes only its handle")
        }
    }

    /// The connection dropping mid-save fails it without publishing anything, and the next save connects again.
    /// Cancelling one closes only its own channel: browsing carries on over the same connection.
    func testInterruptedOrCancelledOfflineFolderSavesPublishNothingAndTheNextSucceeds() async throws {
        let (fixture, base, profile) = try await connectedToOpenSSH(name: "Offline interrupted")
        let tree = try Self.offlineTree(in: fixture, folders: 2, files: 10)
        let canonical = try await base.listDirectory(profile: profile, path: tree).path
        let store = try OfflineFileStore(directory: temporaryURL())
        for interrupts in [true, false] {
            let hook = OfflineSaveHook(), saving = SavingTask()
            // Its first report comes after the checks and before any read: that file, at least, is mid-transfer.
            hook.onFirstProgress = { call in
                guard call == 3 else { return }
                if interrupts { await base.closeSessionPreservingUnlockedIdentities() } else { saving.cancel() }
            }
            let before = await base.metrics(), id = UUID()
            let task = Task { try await store.pinFolder(profile: profile, path: canonical, service: HookedOfflineService(base: base, hook: hook), operationID: id) }
            saving.set(task)
            do {
                _ = try await task.value
                XCTFail("The save must not complete")
            } catch RemoteFileError.connectionEnded {
                XCTAssertTrue(interrupts)
            } catch is CancellationError {
                XCTAssertFalse(interrupts)
            }
            await store.waitForCancelledTransfer(id)
            let saved = await store.librarySnapshot()
            XCTAssertTrue(saved.files.isEmpty); XCTAssertTrue(saved.folders.isEmpty)
            _ = try await base.listDirectory(profile: profile, path: fixture.files)
            let after = await base.metrics()
            XCTAssertEqual(after.connections - before.connections, interrupts ? 1 : 0, "Cancelling leaves the connection alone")
            let folder = try await store.pinFolder(profile: profile, path: canonical, service: base)
            XCTAssertEqual(folder.fileIDs.count, 20)
            try await store.removeFolder(folder.id)
        }
    }

    /// Folders of small files with distinct bytes, under the fixture's files.
    private static func offlineTree(in fixture: OpenSSHFixture, folders: Int, files: Int) throws -> String {
        let tree = fixture.files + "/offline-batch-" + UUID().uuidString
        for folder in 0..<folders {
            try FileManager.default.createDirectory(atPath: tree + "/folder \(folder)", withIntermediateDirectories: true)
            for file in 0..<files {
                let bytes = Data((0..<(97 * (file + 1) + folder)).map { UInt8(truncatingIfNeeded: $0 &+ file &* 13 &+ folder) })
                try bytes.write(to: URL(fileURLWithPath: tree + "/folder \(folder)/file-\(file).txt"))
            }
        }
        return tree
    }

    func testBoundedSearchExecClosesOnOutputOverflowCancellationAndDeadlineWithoutClosingSFTP() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Exec lifecycle")
        try fixture.authorize(identity.publicKey)
        try await stores.trustFixtureHost()
        let key = try await stores.identity.unlock(identity)
        let client = try await SSHClient.connect(to: SSHClientSettings(host: "127.0.0.1", port: fixture.port,
            authenticationMethod: { key.authentication(username: fixture.username) },
            hostKeyValidator: .custom(TrustValidator(store: stores.trust, endpoint: fixture.endpoint))))
        addTeardownBlock { try? await client.close() }
        let sftp = try await client.openSFTP()
        let link = try await sftp.sendReadSymbolicLink(atPath: fixture.files + "/report-link.md").get()
        XCTAssertEqual(link, "report.md", "READLINK must return the raw target")
        // Commands that must finish get the production allowance: the search time limit plus one
        // second and the service's 15-second timeout, as `serverSearch` computes it. The cancellation
        // and deadline checks below bound their own commands. On a hosted runner under heavy load,
        // authentication took 2.5 seconds, printf took 1.5 seconds and the Python helper missed a
        // 5-second allowance (docs/CI.md).
        let allowance = UInt64(RemoteFolderSearch.Limits().timeLimit.components.seconds) + 1 + 15
        for command in ["printf '%02000d' 0", "printf '%02000d' 0 >&2"] {
            do {
                _ = try await SFTPRemoteFileService.executeSearchCommand(client: client, command: command,
                                                                        timeout: allowance, maxResponseSize: 64)
                XCTFail("Both output streams must be bounded")
            } catch CitadelError.commandOutputTooLarge { }
            _ = try await sftp.getRealPath(atPath: fixture.files)
        }
        let opened = expectation(description: "Search channel opened")
        let task = Task {
            try await SFTPRemoteFileService.executeSearchCommand(client: client, command: "sleep 5",
                timeout: 5, maxResponseSize: 64, onChannel: { _ in opened.fulfill() })
        }
        await fulfillment(of: [opened], timeout: TimeInterval(allowance))
        let cancelled = ContinuousClock.now
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must surface") }
        catch is CancellationError { }
        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(2), "Do not await remote close acknowledgement")
        _ = try await sftp.getRealPath(atPath: fixture.files)
        let started = ContinuousClock.now
        do {
            _ = try await SFTPRemoteFileService.executeSearchCommand(client: client, command: "sleep 5",
                                                                    timeout: 1, maxResponseSize: 64)
            XCTFail("Deadline must surface")
        } catch RemoteFileError.timedOut { }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3), "The deadline must not wait for the process to exit")
        _ = try await sftp.getRealPath(atPath: fixture.files)
        // Exercise the remote helper with a genuinely held directory as well. The production
        // adapter obtains its descriptor from SFTP procfs; this portable fixture inherits one.
        let root = fixture.files + "/docs"
        let helper = try ServerFolderSearch.helper(query: "Linked source", root: root, includeHidden: false,
                                                   limits: .init(), content: .init(), rootHandle: "/dev/fd/9")
        let output = try await SFTPRemoteFileService.executeSearchCommand(client: client,
            command: "exec 9<" + ServerFolderSearch.quote(root) + "; " + helper.command, input: helper.input, timeout: allowance)
        let found = try ServerFolderSearch.decode(Data(output.readableBytesView), query: "Linked source", root: root,
                                                  includeHidden: false, limits: .init(), content: .init())
        XCTAssertEqual(found.contentMatches.map(\.entry.name), ["source.md"])
        try await sftp.close()
    }

    func testServerSearchFallsBackOncePerSessionWithoutNamespaceHandleAccess() async throws {
        let fixture = try OpenSSHFixture()
        for restricted in [false, true] {
            let stores = try OpenSSHStores(fixture: fixture)
            let identity = try await stores.identity.generate(name: "Search fixture")
            try fixture.authorize((restricted ? "command=\"internal-sftp\" " : "") + identity.publicKey)
            let profile = try await stores.profile(identity: identity)
            try await stores.trustFixtureHost()
            let service = stores.service()
            addTeardownBlock { await service.disconnect() }
            var names: [String] = []
            for try await update in RemoteFolderSearch.names(matching: "report", below: fixture.files, profile: profile,
                                                             service: service, includeHidden: false) {
                names += update.matches.map(\.name)
            }
            XCTAssertEqual(Set(names), ["report.md", "report-link.md", "large-report.md"])
            var contents: [String] = []
            for try await update in RemoteFolderSearch.contents(matching: "Linked source", below: fixture.files + "/docs",
                                                                profile: profile, service: service, includeHidden: false) {
                contents += update.contentMatches.map(\.entry.name)
            }
            XCTAssertEqual(contents, ["source.md"], "The link outside the search root must never be read")
            let metrics = await service.metrics()
            // This fixture runs on macOS, where procfs cannot bind the two channel namespaces.
            // Command access alone must never enable server search.
            XCTAssertEqual(metrics.serverSearchAttempts, 1)
            XCTAssertEqual(metrics.serverSearchOperations, 0)
            XCTAssertEqual(metrics.fileOperations, 1, "Unverified namespaces must read through SFTP")
            XCTAssertEqual(metrics.connections, 1, "Exec rejection must leave browsing connected")
        }
    }

    private func jumpFixture() async throws -> (OpenSSHFixture, OpenSSHStores, ConnectionProfile) {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        guard let port = Int(ProcessInfo.processInfo.environment["REMOTEFILES_SFTP_JUMP_PORT"] ?? "") else {
            throw XCTSkip("Run the updated isolated OpenSSH fixture with its jump server.")
        }
        let destination = try await stores.identity.importKey(name: "Destination", openSSH: String(contentsOfFile: fixture.directory + "/plain", encoding: .utf8))
        let jump = try await stores.identity.importKey(name: "Bastion", openSSH: String(contentsOfFile: fixture.directory + "/jump-key", encoding: .utf8))
        var profile = try await stores.profile(identity: destination)
        profile.jumpHost = JumpHost(host: "127.0.0.1", port: port, username: fixture.username, identityID: jump.id)
        var value = await stores.metadata.snapshot(); value.identities.append(jump); value.connections = [profile]
        try await stores.metadata.save(value)
        return (fixture, stores, profile)
    }

    func testJumpHostVerifiesBothHostsAndUsesIndependentKeysThenReusesAndReconnects() async throws {
        let (fixture, stores, profile) = try await jumpFixture()
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        let hop = try XCTUnwrap(profile.jumpHost)
        let jumpEndpoint = HostEndpoint(host: hop.host, port: hop.port)
        let hopBefore = try String(contentsOfFile: fixture.directory + "/jump-sshd.log", encoding: .utf8)
        let targetBefore = try String(contentsOfFile: fixture.directory + "/sshd.log", encoding: .utf8)
        // Unknown bastion fails before either server receives a key offer.
        do { _ = try await service.listDirectory(profile: profile, path: fixture.files); XCTFail("Require jump trust") }
        catch HostTrustError.unknown(let endpoint, _) { XCTAssertEqual(endpoint, jumpEndpoint) }
        let before = try String(contentsOfFile: fixture.directory + "/jump-sshd.log", encoding: .utf8)
        XCTAssertFalse(String(before.dropFirst(hopBefore.count)).contains("Accepted publickey")); XCTAssertFalse(String(before.dropFirst(hopBefore.count)).contains("Failed publickey"))
        try await stores.trustJumpHost(of: profile)
        do { _ = try await service.listDirectory(profile: profile, path: fixture.files); XCTFail("Require destination trust") }
        catch HostTrustError.unknown(let endpoint, _) { XCTAssertEqual(endpoint, .destination(of: profile)) }
        // The same address reached directly is another server as far as trust goes.
        try await stores.trustFixtureHost()
        do { _ = try await service.listDirectory(profile: profile, path: fixture.files); XCTFail("Trust for the address reached directly is not trust for this route") }
        catch HostTrustError.unknown(let endpoint, _) { XCTAssertEqual(endpoint.via, jumpEndpoint) }
        let destinationLog = try String(contentsOfFile: fixture.directory + "/sshd.log", encoding: .utf8)
        XCTAssertFalse(String(destinationLog.dropFirst(targetBefore.count)).contains("Accepted publickey"), "Destination trust precedes its authentication")
        try await stores.trustFixtureHost(through: jumpEndpoint)
        let bytes = try await service.readFile(profile: profile, path: fixture.files + "/report.md", limit: 4096)
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains("Fixture report"))
        _ = try await service.listDirectory(profile: profile, path: fixture.files + "/empty")
        let reused = await service.metrics(); XCTAssertEqual(reused.connections, 1); XCTAssertEqual(reused.sftpChannels, 1)
        await service.disconnect()
        _ = try await service.readFile(profile: profile, path: fixture.files + "/report.md", limit: 4096)
        let reconnected = await service.metrics(); XCTAssertEqual(reconnected.connections, 2)
        let hopLog = try String(contentsOfFile: fixture.directory + "/jump-sshd.log", encoding: .utf8)
        XCTAssertTrue(hopLog.contains("Accepted publickey"))
        XCTAssertFalse(String(hopLog.dropFirst(hopBefore.count)).contains("Failed publickey"), "Destination key must never be offered to the bastion")
    }

    /// Both hops' key exchanges are reported, and the requirement applies to both.
    func testJumpHostReportsBothKeyExchangesAndHonoursTheRequirement() async throws {
        let (fixture, stores, profile) = try await jumpFixture()
        try await stores.trustFixtureHost(through: stores.trustJumpHost(of: profile))
        var required = profile; required.requiresPostQuantumKeyExchange = true
        for value in [profile, required] {
            let service = stores.service()
            addTeardownBlock { await service.disconnect() }
            _ = try await service.listDirectory(profile: value, path: fixture.files)
            let reported = await service.keyExchange(of: value.id)
            XCTAssertEqual(reported, ConnectionKeyExchange(destination: "mlkem768x25519-sha256", jumpHost: "mlkem768x25519-sha256"))
            XCTAssertEqual(reported?.isPostQuantum, true)
        }
    }

    func testJumpHostChangedDestinationKeyBlocksDestinationAuthentication() async throws {
        let (fixture, stores, profile) = try await jumpFixture()
        try await stores.trustJumpHost(of: profile)
        let wrongKey = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        try await stores.trust.trustUnknown(endpoint: .destination(of: profile), key: wrongKey)
        let service = stores.service(); addTeardownBlock { await service.disconnect() }
        let before = try String(contentsOfFile: fixture.directory + "/sshd.log", encoding: .utf8)
        do { _ = try await service.listDirectory(profile: profile, path: fixture.files); XCTFail("Changed destination must block") }
        catch HostTrustError.changed(let endpoint, _, _) { XCTAssertEqual(endpoint, .destination(of: profile)) }
        let after = try String(contentsOfFile: fixture.directory + "/sshd.log", encoding: .utf8)
        let added = String(after.dropFirst(before.count))
        XCTAssertFalse(added.contains("Accepted publickey")); XCTAssertFalse(added.contains("Failed publickey"))
    }

    func testJumpHostForwardingRejectionExplainsTheFailureAndAllowsRetry() async throws {
        let (fixture, stores, base) = try await jumpFixture()
        try await stores.trustFixtureHost(through: stores.trustJumpHost(of: base))
        let service = stores.service(); addTeardownBlock { await service.disconnect() }
        var denied = base; denied.host = "127.0.0.2" // The bastion permits only 127.0.0.1.
        do { _ = try await service.listDirectory(profile: denied, path: fixture.files); XCTFail("Forwarding must be refused") }
        catch RemoteFileError.unavailable(let message) { XCTAssertTrue(message.contains("TCP forwarding")) }
        let bytes = try await service.readFile(profile: base, path: fixture.files + "/report.md", limit: 4096)
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains("Fixture report"))
    }

    func testJumpHostCancellationAndDeadlineCloseTheSilentDestinationTunnel() async throws {
        let (_, stores, base) = try await jumpFixture()
        try await stores.trustJumpHost(of: base)
        for cancel in [true, false] {
            let accepted = expectation(description: "Forwarded destination connected")
            let closed = expectation(description: "Forwarded destination closed")
            let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .childChannelInitializer { channel in
                    channel.closeFuture.whenComplete { _ in closed.fulfill() }
                    accepted.fulfill()
                    return channel.eventLoop.makeSucceededVoidFuture()
                }.bind(host: "127.0.0.1", port: 0).get()
            addTeardownBlock { try? await listener.close() }
            var profile = base; profile.port = try XCTUnwrap(listener.localAddress?.port)
            let service = stores.service(timeoutSeconds: cancel ? 10 : 3)
            addTeardownBlock { await service.disconnect() }
            let operation = Task { try await service.listDirectory(profile: profile, path: "/") }
            await fulfillment(of: [accepted], timeout: 5)
            if cancel { operation.cancel() }
            do { _ = try await operation.value; XCTFail("Silent destination cannot authenticate") }
            catch is CancellationError { XCTAssertTrue(cancel) }
            catch RemoteFileError.timedOut { XCTAssertFalse(cancel) }
            await fulfillment(of: [closed], timeout: 5)
            await service.disconnect()
        }
    }

    func testCitadelJumpChannelCloseFinishesHandshakeWithoutClosingParent() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Jump handshake lifecycle")
        try fixture.authorize(identity.publicKey)
        try await stores.trustFixtureHost()
        let key = try await stores.identity.unlock(identity)
        let client = try await SSHClient.connect(to: SSHClientSettings(host: "127.0.0.1", port: fixture.port,
            authenticationMethod: { key.authentication(username: fixture.username) },
            hostKeyValidator: .custom(TrustValidator(store: stores.trust, endpoint: fixture.endpoint))))
        addTeardownBlock { try? await client.close() }
        let sftp = try await client.openSFTP()
        addTeardownBlock { try? await sftp.close() }

        // Exercise Citadel directly: the application's detached deadline wrapper can
        // return promptly even when Citadel still retains its unfinished handshake.
        for closeImmediately in [true, false] {
            let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeSucceededVoidFuture()
                }.bind(host: "127.0.0.1", port: 0).get()
            addTeardownBlock { try? await listener.close() }
            let exposed = expectation(description: "Destination channel exposed")
            exposed.assertForOverFulfill = true
            var destination = SSHClientSettings(host: "127.0.0.1", port: try XCTUnwrap(listener.localAddress?.port),
                authenticationMethod: { key.authentication(username: fixture.username) },
                hostKeyValidator: .trustedKeys([]))
            destination.onChannelCreated = { channel in
                XCTAssertTrue(channel.eventLoop.inEventLoop)
                if closeImmediately {
                    channel.close(promise: nil)
                } else {
                    channel.eventLoop.scheduleTask(in: .milliseconds(50)) { channel.close(promise: nil) }
                }
                exposed.fulfill()
            }
            let started = ContinuousClock.now
            do {
                let nested = try await client.jump(to: destination)
                try await nested.close()
                XCTFail("A closed silent destination cannot authenticate")
            } catch { }
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(2),
                              "Closing a retained handshake must not wait for Citadel's login timer")
            await fulfillment(of: [exposed], timeout: 1)
            let path = try await sftp.getRealPath(atPath: fixture.files)
            XCTAssertFalse(path.isEmpty, "The parent SSH connection must remain usable")
        }
    }

    func testJumpHostLockedIdentityReportsTheJumpKeyBeforeOpeningSockets() async throws {
        let (fixture, stores, original) = try await jumpFixture()
        let encrypted = try await stores.identity.importKey(name: "Locked bastion", openSSH: String(contentsOfFile: fixture.directory + "/encrypted", encoding: .utf8), passphrase: "fixture-passphrase")
        await stores.identity.clearSession()
        var metadata = await stores.metadata.snapshot(); metadata.identities.append(encrypted); try await stores.metadata.save(metadata)
        var profile = original; profile.jumpHost?.identityID = encrypted.id
        let service = stores.service(); addTeardownBlock { await service.disconnect() }
        do { _ = try await service.listDirectory(profile: profile, path: fixture.files); XCTFail("Require the jump key") }
        catch let error as ConnectionIdentityUnlockRequired { XCTAssertEqual(error.identity.id, encrypted.id) }
        let measured = await service.metrics(); XCTAssertEqual(measured.connections, 0)
    }

    #if os(macOS)
    func testPEMImportsExportAndAuthenticateWithOpenSSH() async throws {
        let fixture = try OpenSSHFixture()
        let folder = URL(fileURLWithPath: fixture.directory).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("export")
        for key in try PEMFixture.all(in: folder) {
            let stores = try OpenSSHStores(fixture: fixture)
            let identity = try await stores.identity.importKey(name: key.name, openSSH: key.text)
            XCTAssertFalse(identity.requiresPassphrase)
            XCTAssertEqual(identity.publicKey, key.publicKey, key.name)
            let exported = try await stores.identity.exportOpenSSH(identity)
            XCTAssertTrue(exported.starts(with: "-----BEGIN OPENSSH PRIVATE KEY-----".utf8))
            try exported.write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let publicKey = try GeneratedKey.keygen(["-y", "-f", file.path]).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(publicKey, key.publicKey, key.name)
            let fingerprint = try GeneratedKey.keygen(["-lf", file.path, "-E", "sha256"]).split(separator: " ")
            XCTAssertEqual(try XCTUnwrap(fingerprint.dropFirst().first).description, identity.fingerprint, key.name)

            try fixture.authorize(key.publicKey)
            let profile = try await stores.profile(identity: identity)
            try await stores.trustFixtureHost()
            let service = stores.service()
            addTeardownBlock { await service.disconnect() }
            do {
                let bytes = try await service.readFile(profile: profile, path: fixture.files + "/report.md", limit: 4096)
                XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains("Fixture report"), key.name)
            } catch {
                XCTFail("\(key.name): \(error)")
            }
            await service.disconnect()
        }
    }
    #endif

    func testRSAAndECDSAAuthenticateAndReadUsingOpenSSH() async throws {
        let fixture = try OpenSSHFixture()
        for spec in ["rsa-2048", "ecdsa-256", "ecdsa-384", "ecdsa-521"] {
            for protection in ["plain", "encrypted"] {
                let stores = try OpenSSHStores(fixture: fixture)
                let text = try String(contentsOfFile: fixture.directory + "/" + spec + "-" + protection, encoding: .utf8)
                let passphrase = protection == "encrypted" ? "fixture-passphrase" : nil
                let identity = try await stores.identity.importKey(name: spec, openSSH: text, passphrase: passphrase)
                _ = try await stores.identity.unlock(identity, passphrase: passphrase)
                let profile = try await stores.profile(identity: identity)
                try await stores.trustFixtureHost()
                let service = stores.service()
                addTeardownBlock { await service.disconnect() }
                let bytes = try await service.readFile(profile: profile, path: fixture.files + "/report.md", limit: 4096)
                XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains("Fixture report"), spec + " " + protection)
                await service.disconnect()
            }
        }
    }

    func testPasswordInstallerRetainsHostVerificationAndRejectsDisabledPasswordWithoutWrites() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: "Public-only installer fixture")
        let request = try PublicKeyInstallationRequest(host: "127.0.0.1", port: fixture.port, username: fixture.username, identity: key)
        let file = URL(fileURLWithPath: fixture.directory + "/authorized_keys"), before = try Data(contentsOf: URL(fileURLWithPath: fixture.directory + "/authorized_keys"))
        // The product's own 30-second bound: under CI load the fixture handshake alone has taken
        // nearly five seconds, and an expired deadline is reported as an uncertain installation.
        let installer = SSHPublicKeyInstaller(trust: stores.trust)
        do { _ = try await installer.install(request, password: "not-a-real-password"); XCTFail("Unknown host must block before password login") }
        catch HostTrustError.unknown { }
        try await stores.trustFixtureHost()
        do { _ = try await installer.install(request, password: "not-a-real-password"); XCTFail("Fixture password login is disabled") }
        catch PublicKeyInstallationError.passwordUnavailable { }
        XCTAssertEqual(try Data(contentsOf: file), before, "No authorized key is added during this transport check")
        let changed = try HostTrustStore(fileURL: URL(fileURLWithPath: fixture.directory + "/installer-changed-\(UUID().uuidString).json"))
        let wrongHost = try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: key.publicKey))
        try await changed.trustUnknown(endpoint: fixture.endpoint, key: wrongHost)
        let changedInstaller = SSHPublicKeyInstaller(trust: changed)
        do { _ = try await changedInstaller.install(request, password: "not-a-real-password"); XCTFail("Changed host must block") }
        catch HostTrustError.changed { }
        XCTAssertEqual(try Data(contentsOf: file), before)
        await installer.cancelAll(); await changedInstaller.cancelAll()
    }
    func testGeneratedEd25519AndReadOnlyJourney() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Ephemeral integration key")
        let listing = try await service.listDirectory(profile: profile, path: fixture.files)
        XCTAssertEqual(listing.path, fixture.files)
        XCTAssertTrue(listing.entries.contains { $0.name == "Unicode café.txt" })
        XCTAssertTrue(listing.entries.contains { $0.name == ".hidden" })
        XCTAssertTrue(listing.entries.contains { $0.name == "empty" && $0.kind == .directory })
        let report = try await service.readFile(profile: profile, path: fixture.files + "/report.md", limit: 2_097_152)
        XCTAssertTrue(String(decoding: report, as: UTF8.self).contains("independent OpenSSH"))
        let largeReport = try await service.readFile(profile: profile, path: fixture.files + "/large-report.md", limit: 2_097_152)
        XCTAssertGreaterThan(largeReport.count, 100 * 1024)
        XCTAssertLessThan(largeReport.count, 200 * 1024)
        let link = try await service.resolveEntry(profile: profile, path: fixture.files + "/report-link.md")
        XCTAssertEqual(link.kind, .file)
        XCTAssertEqual(link.path, fixture.files + "/report.md")
        let empty = try await service.listDirectory(profile: profile, path: fixture.files + "/empty")
        XCTAssertTrue(empty.entries.isEmpty)
        let thousand = try await service.listDirectory(profile: profile, path: fixture.files + "/thousand")
        XCTAssertEqual(thousand.entries.count, 1000)
        do {
            _ = try await service.readFile(profile: profile, path: fixture.files + "/oversized.txt", limit: 2_097_152)
            XCTFail("Oversized document must be rejected")
        } catch RemoteFileError.tooLarge { }
        do {
            _ = try await service.readFile(profile: profile, path: fixture.files + "/removed.txt", limit: 1024)
            XCTFail("Missing remote file must fail")
        } catch { XCTAssertFalse(error is CancellationError) }
        let emptyFile = try await service.readFile(profile: profile, path: fixture.files + "/empty.txt", limit: 0)
        XCTAssertTrue(emptyFile.isEmpty)
        let exact = try await service.readFile(profile: profile, path: fixture.files + "/report.md", limit: report.count)
        XCTAssertEqual(exact, report)
        do {
            _ = try await service.readFile(profile: profile, path: fixture.files + "/permission-denied.txt", limit: 1024)
            XCTFail("Unreadable remote file must fail")
        } catch { XCTAssertFalse(error is CancellationError) }
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1, "Browsing must reuse one authenticated SSH connection")
        await service.disconnect()
        _ = try await service.listDirectory(profile: profile, path: fixture.files)
        let reconnected = await service.metrics()
        XCTAssertEqual(reconnected.connections, 2)
        await service.disconnect()
    }

    func testContentSearchReadsSourceOverSFTPAndNeverFollowsEscapeLinks() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Content search")
        var matches: [RemoteFolderSearch.ContentMatch] = []
        var final: RemoteFolderSearch.Update?
        for try await update in RemoteFolderSearch.contents(matching: "INDEPENDENT openssh", below: fixture.files,
            profile: profile, service: service, includeHidden: false, limits: .init(maxDepth: 0),
            contentLimits: .init(maxFileBytes: 1024)) {
            matches += update.contentMatches
            if update.isFinished { final = update }
        }
        XCTAssertEqual(matches.map(\.entry.path), [fixture.files + "/report.md"], "A linked alias is not read or duplicated")
        XCTAssertEqual(matches.first?.line, 3)
        XCTAssertTrue(matches.first?.snippet.contains("independent OpenSSH") == true)
        let completed = try XCTUnwrap(final)
        XCTAssertNil(completed.stop); XCTAssertGreaterThan(completed.skippedFiles, 0)
        XCTAssertEqual(completed.unreadableFiles, 1, "The fixture's denied file remains unreadable")
        XCTAssertGreaterThan(completed.skippedDeepFolders, 0)
    }

    func testFolderMemberRejectsUnsafeRecoveryPathsBeforeConnecting() async throws {
        let service = SFTPRemoteFileService(identityStore: IdentityStore(secretStore: FixtureIdentitySecrets()),
            trustStore: try HostTrustStore(fileURL: temporaryURL()), metadataStore: try MetadataStore(fileURL: temporaryURL()))
        let profile = ConnectionProfile(name: "Unused", host: "127.0.0.1", username: "unused", identityID: UUID())
        let partial = temporaryURL(), batch = SnapshotTransferBatch()
        for (root, path) in [(".", "/root/a"), ("/root/", "/root/a"), ("/root", "/root/../a"),
                             ("/root", "/root//a"), ("/root", "/root/a\0b"), ("/root", "/root/a\\b"),
                             ("/root", "/root"), ("/root", "/rooted/a"), ("/café", "/cafe\u{301}/a")] {
            do {
                _ = try await service.downloadFolderMember(profile: profile, path: path, canonicalRoot: root,
                    destination: partial, limit: 100, expectedSize: nil, expectedDate: nil, resumeVersion: nil,
                    batch: batch, progress: { _ in XCTFail("No transfer should start") })
                XCTFail("Accepted an invalid member \(path) under \(root)")
            } catch RemoteFileError.invalidPath { }
            catch RemoteDocumentLinkError.outsideConnection { }
        }
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    }

    func testFolderMemberChecksTheHandleBeforeTouchingAJournalledPartial() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Folder member checks")
        let root = fixture.files, partial = temporaryURL(), batch = SnapshotTransferBatch()
        let live = try await service.resolveEntry(profile: profile, path: root + "/report.md")
        let size = try XCTUnwrap(live.size), date = try XCTUnwrap(live.modifiedAt)
        let kept = Data("prior attempt".utf8)
        try kept.write(to: partial)
        let mismatches: [(UInt64, Date, RemoteFileVersion?)] = [
            (size + 1, date, nil), (size, date.addingTimeInterval(1), nil),
            (size, date, RemoteFileVersion(size: size, modifiedAt: date.addingTimeInterval(-1)))
        ]
        for (length, modified, resume) in mismatches {
            do {
                _ = try await service.downloadFolderMember(profile: profile, path: live.path, canonicalRoot: root,
                    destination: partial, limit: 4096, expectedSize: length, expectedDate: modified, resumeVersion: resume,
                    batch: batch, progress: { _ in XCTFail("The initial version disagreed") })
                XCTFail("A member's identity changed")
            } catch RemoteResourceError.changed { }
            XCTAssertEqual(try Data(contentsOf: partial), kept)
        }
        for (directory, name) in [(root, "report-link.md"), (fixture.directory + "/root-alias", "report.md")] {
            do {
                _ = try await service.downloadFolderMember(profile: profile, path: directory + "/" + name, canonicalRoot: directory,
                    destination: partial, limit: 4096, expectedSize: size, expectedDate: date, resumeVersion: nil,
                    batch: batch, progress: { _ in XCTFail("The saved path was redirected") })
                XCTFail("A redirect to the very same version must still fail")
            } catch RemoteDocumentLinkError.outsideConnection { }
            XCTAssertEqual(try Data(contentsOf: partial), kept)
        }
        do {
            _ = try await service.downloadFolderMember(profile: profile, path: live.path, canonicalRoot: root,
                destination: partial, limit: Int(size) - 1, expectedSize: nil, expectedDate: nil, resumeVersion: nil,
                batch: batch, progress: { _ in XCTFail("The handle exceeded its allowance") })
            XCTFail("An unlisted size must still respect the byte limit")
        } catch RemoteFileError.tooLarge { }
        XCTAssertEqual(try Data(contentsOf: partial), kept)
        await service.endSnapshotBatch(batch)
    }

    func testFolderMemberContinuesOnlyMatchingBytesWithAJournalledDate() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Folder member continuation")
        let root = fixture.files, partial = temporaryURL(), batch = SnapshotTransferBatch()
        let live = try await service.resolveEntry(profile: profile, path: root + "/large-report.md")
        let version = try XCTUnwrap(RemoteFileVersion(size: live.size, modifiedAt: live.modifiedAt))
        let bytes = try Data(contentsOf: URL(fileURLWithPath: live.path))
        let prefix = Data(bytes.prefix(90_000))
        var stale = prefix
        stale[stale.count - 1] ^= 1
        for (kept, date, offset) in [(prefix, live.modifiedAt, prefix.count), (bytes, live.modifiedAt, bytes.count),
                                     (stale, live.modifiedAt, 0), (prefix, nil, 0), (bytes + Data([0]), live.modifiedAt, 0)] {
            try kept.write(to: partial)
            let before = await service.metrics(), reports = ProgressRecorder()
            let entry = try await service.downloadFolderMember(profile: profile, path: live.path, canonicalRoot: root,
                destination: partial, limit: bytes.count, expectedSize: live.size, expectedDate: date, resumeVersion: version,
                batch: batch, progress: { await reports.record($0) })
            let after = await service.metrics(), updates = await reports.values
            XCTAssertEqual(entry, live)
            XCTAssertEqual(updates.first, DownloadProgress(receivedBytes: UInt64(offset), totalBytes: live.size))
            XCTAssertEqual(updates.last, DownloadProgress(receivedBytes: version.size, totalBytes: live.size, isComplete: true))
            XCTAssertFalse(updates.dropLast().contains(where: \.isComplete))
            XCTAssertEqual(after.bytesReceived - before.bytesReceived, bytes.count - offset)
            XCTAssertEqual(try Data(contentsOf: partial), bytes)
        }
        await service.endSnapshotBatch(batch)
    }

    func testFolderMemberRejectsEarlyEOFAndChangesBeforeAndAfterTheLastRead() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Changing folder members")
        let (root, _) = try smallFiles(3, size: 8192, in: fixture)
        let batch = SnapshotTransferBatch()
        for (index, change) in ["truncate", "grow", "change date"].enumerated() {
            let live = try await service.resolveEntry(profile: profile, path: root + "/\(index).bin")
            let date = try XCTUnwrap(live.modifiedAt), partial = temporaryURL()
            let changed = LockedTestFlag(), reports = LockedList<DownloadProgress>()
            do {
                _ = try await service.downloadFolderMember(profile: profile, path: live.path, canonicalRoot: root,
                    destination: partial, limit: 16_384, expectedSize: live.size, expectedDate: date,
                    resumeVersion: nil, batch: batch) { update in
                    reports.add(update)
                    // The start callback precedes READ. The first data callback on this small
                    // file follows all its bytes, so only the final FSTAT can catch the date.
                    guard !update.isComplete, update.receivedBytes == (change == "change date" ? 8192 : 0),
                          changed.setOnce() else { return }
                    do {
                        if change == "change date" {
                            try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(-60)], ofItemAtPath: live.path)
                        } else {
                            let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: live.path))
                            defer { try? writer.close() }
                            try writer.truncate(atOffset: change == "grow" ? 8193 : 0)
                        }
                    } catch { XCTFail("Could not change the source: \(error)") }
                }
                XCTFail("Accepted a change to the open file: \(change)")
            } catch RemoteResourceError.changed { }
            XCTAssertTrue(changed.isSet)
            XCTAssertFalse(reports.values.contains(where: \.isComplete))
            XCTAssertLessThanOrEqual(try Data(contentsOf: partial).count, 8192)
        }
        await service.endSnapshotBatch(batch)
    }

    func testFolderMemberRefusesLinkedStagingFiles() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Linked partial")
        let batch = SnapshotTransferBatch(), target = temporaryURL(), original = Data("keep me".utf8)
        try original.write(to: target)
        for symbolic in [true, false] {
            let partial = temporaryURL()
            if symbolic { try FileManager.default.createSymbolicLink(at: partial, withDestinationURL: target) }
            else { try FileManager.default.linkItem(at: target, to: partial) }
            do {
                _ = try await service.downloadFolderMember(profile: profile, path: fixture.files + "/report.md",
                    canonicalRoot: fixture.files, destination: partial, limit: 4096, expectedSize: nil, expectedDate: nil,
                    resumeVersion: nil, batch: batch, progress: { _ in XCTFail("A link cannot be a partial") })
                XCTFail("The linked staging file was accepted")
            } catch is POSIXError where symbolic { }
            catch DownloadManagerError.unavailable where !symbolic { }
            XCTAssertEqual(try Data(contentsOf: target), original)
        }
        await service.endSnapshotBatch(batch)
    }

    #if os(macOS)
    func testFolderMembersShareOneLimitedChannelIncludingEmptyFiles() async throws {
        let server = try await limitedServer(sessions: 1)
        let root = server.fixture.files, batch = SnapshotTransferBatch(), firstURL = temporaryURL(), emptyURL = temporaryURL()
        let reached = LockedTestFlag(), (hold, release) = AsyncStream<Void>.makeStream()
        let first = Task {
            try await server.service.downloadFolderMember(profile: server.profile, path: root + "/report.md",
                canonicalRoot: root, destination: firstURL, limit: 4096, expectedSize: nil, expectedDate: nil,
                resumeVersion: nil, batch: batch) { _ in
                if reached.setOnce() { for await _ in hold { } }
            }
        }
        defer { release.finish(); first.cancel() }
        try await waitUntil { reached.isSet }
        let progress = LockedList<DownloadProgress>()
        let empty = try await server.service.downloadFolderMember(profile: server.profile, path: root + "/empty.txt",
            canonicalRoot: root, destination: emptyURL, limit: 0, expectedSize: 0, expectedDate: nil,
            resumeVersion: nil, batch: batch, progress: { progress.add($0) })
        release.finish()
        _ = try await first.value
        await server.service.endSnapshotBatch(batch)
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.sftpChannels, 1)
        XCTAssertEqual(metrics.lastBatchPeakFiles, 2)
        XCTAssertEqual(try Data(contentsOf: firstURL), try Data(contentsOf: URL(fileURLWithPath: root + "/report.md")))
        XCTAssertEqual(empty.size, 0)
        XCTAssertEqual(try Data(contentsOf: emptyURL), Data())
        XCTAssertEqual(progress.values, [.init(totalBytes: 0), .init(totalBytes: 0, isComplete: true)])
    }

    func testFolderMemberRequiresAnAcknowledgedCloseBeforeCompletion() async throws {
        let server = try await limitedServer(sessions: 1, options: ["ForceCommand=/usr/libexec/sftp-server -P close"])
        let batch = SnapshotTransferBatch(), partial = temporaryURL(), reports = LockedList<DownloadProgress>()
        let path = server.fixture.files + "/report.md"
        do {
            _ = try await server.service.downloadFolderMember(profile: server.profile, path: path,
                canonicalRoot: server.fixture.files, destination: partial, limit: 4096, expectedSize: nil, expectedDate: nil,
                resumeVersion: nil, batch: batch, progress: { reports.add($0) })
            XCTFail("The server refused CLOSE")
        } catch RemoteFileError.permissionDenied { }
        await server.service.endSnapshotBatch(batch)
        XCTAssertEqual(try Data(contentsOf: partial), try Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertFalse(reports.values.contains(where: \.isComplete))
    }
    #endif

    func testManagedDownloadStreamsWithProgressAndPreservesRootAndByteBounds() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Managed transfer fixture")
        let managed: any ManagedRemoteFileDownloading = service
        let target = temporaryURL()
        let progress = ProgressRecorder()
        await service.setProgressInterval(.zero)
        let entry = try await managed.downloadManagedFile(profile: profile, path: fixture.files + "/oversized.txt",
            allowedRoot: fixture.files, destination: target, limit: 3 * 1024 * 1024,
            progress: { await progress.record($0) })
        XCTAssertEqual(entry.kind, .file)
        XCTAssertEqual(try Data(contentsOf: target).count, 3 * 1024 * 1024)
        let updates = await progress.values
        XCTAssertGreaterThan(updates.filter { $0.receivedBytes > 0 && !$0.isComplete }.count, 1)
        XCTAssertEqual(updates.last?.receivedBytes, 3 * 1024 * 1024)
        XCTAssertEqual(updates.last?.isComplete, true)
        do {
            _ = try await managed.downloadManagedFile(profile: profile, path: fixture.files + "/report.md",
                allowedRoot: fixture.files + "/empty", destination: target, limit: 4096, progress: { _ in })
            XCTFail("Managed transfers must retain canonical root containment")
        } catch RemoteResourceError.outsideDocument { }
        do {
            _ = try await managed.downloadManagedFile(profile: profile, path: fixture.files + "/report.md",
                allowedRoot: fixture.files, destination: target, limit: 3, progress: { _ in })
            XCTFail("Managed transfers must retain byte limits")
        } catch RemoteFileError.tooLarge { }
    }

    func testOverlappedEmptyFileProbesBeforeCompletingWithoutAWriteAllowance() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Empty overlap")
        let source = URL(fileURLWithPath: fixture.files + "/" + UUID().uuidString)
        try Data().write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let partial = temporaryURL(), batch = SnapshotTransferBatch()
        func fetch(_ progress: @escaping DownloadProgressHandler) async throws {
            _ = try await service.downloadOverlappedFile(profile: profile, path: source.path, root: fixture.files,
                canonical: true, destination: partial, limit: 0, batch: batch, started: { _, _ in }, progress: progress)
        }
        let empty = LockedList<DownloadProgress>()
        try await fetch { empty.add($0) }
        XCTAssertEqual(empty.values, [.init(totalBytes: 0), .init(totalBytes: 0, isComplete: true)])
        XCTAssertEqual(try Data(contentsOf: partial), Data())

        let reports = LockedList<DownloadProgress>()
        do {
            try await fetch { update in
                reports.add(update)
                guard !update.isComplete else { return }
                do {
                    // FSTAT saw zero. Grow the same open object before the only READ.
                    let writer = try FileHandle(forWritingTo: source)
                    defer { try? writer.close() }
                    try writer.write(contentsOf: Data([1]))
                } catch { XCTFail("Could not grow the server fixture: \(error)") }
            }
            XCTFail("Even a single new byte must trigger the queue's solo retry")
        } catch RemoteFileError.tooLarge(let limit) { XCTAssertEqual(limit, 0) }
        await service.endSnapshotBatch(batch)
        XCTAssertEqual(reports.values, [.init(totalBytes: 0)])
        XCTAssertEqual(try Data(contentsOf: partial), Data())
        XCTAssertEqual(try Data(contentsOf: source), Data([1]))
    }

    func testResourceStreamUsesSessionAndKeepsToItsRootAndByteCap() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Resource test")
        let temp = temporaryURL()
        _ = try await service.listDirectory(profile: profile, path: fixture.files)
        let result = try await service.downloadFile(profile: profile, path: fixture.files + "/report-link.md", allowedRoot: fixture.files, destination: temp, limit: 1024)
        XCTAssertEqual(result.path, fixture.files + "/report.md")
        XCTAssertTrue(String(decoding: try Data(contentsOf: temp), as: UTF8.self).contains("independent OpenSSH"))
        do {
            _ = try await service.downloadFile(profile: profile, path: fixture.files + "/report.md", allowedRoot: fixture.files + "/empty", destination: temp, limit: 1024)
            XCTFail("Canonical path outside resource root must be rejected")
        } catch RemoteResourceError.outsideDocument { }
        do {
            _ = try await service.downloadFile(profile: profile, path: fixture.files + "/report.md", allowedRoot: fixture.files, destination: temp, limit: 3)
            XCTFail("Resource byte cap must be enforced")
        } catch RemoteFileError.tooLarge { }
        let progress = ProgressRecorder()
        await service.setProgressInterval(.zero)
        _ = try await service.downloadFile(profile: profile, path: fixture.files + "/oversized.txt", allowedRoot: fixture.files,
            destination: temp, limit: 3 * 1024 * 1024, progress: { await progress.record($0) })
        let updates = await progress.values
        XCTAssertEqual(updates.first, .init(totalBytes: 3 * 1024 * 1024))
        XCTAssertGreaterThan(updates.filter { $0.receivedBytes > 0 && !$0.isComplete }.count, 1)
        XCTAssertEqual(updates.last, .init(receivedBytes: 3 * 1024 * 1024, totalBytes: 3 * 1024 * 1024, isComplete: true))
        for pair in zip(updates, updates.dropFirst()) { XCTAssertLessThanOrEqual(pair.0.receivedBytes, pair.1.receivedBytes) }
        XCTAssertEqual(try Data(contentsOf: temp).count, 3 * 1024 * 1024)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
    }
    func testOpenFileDistinguishesMissingReferencesFromExistingOutsideFiles() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: "Image existence test")
        try fixture.authorize(key.publicKey)
        let profile = try await stores.profile(identity: key)
        try await stores.trustFixtureHost()
        let service = stores.service()
        let directory = temporaryURL()
        addTeardownBlock { await service.disconnect() }
        let resolver = RemoteResourceResolver(service: service, directory: directory)
        let document = RemoteDocumentLocation(profile: profile, path: fixture.files + "/docs/source.md")
        for missing in [fixture.directory + "/old/missing.png", fixture.files + "/docs/missing.png"] {
            do {
                _ = try await resolver.localFileForOpening(for: missing, in: document)
                XCTFail("Real SFTP NO_SUCH_FILE must identify the missing linked path")
            } catch RemoteResourceError.missingFile(let path) {
                XCTAssertEqual(path, missing)
            }
        }
        do {
            _ = try await resolver.localFile(for: "missing.png", in: document)
            XCTFail("Missing automatic resources must use the same file-not-found error")
        } catch RemoteResourceError.missingFile(let path) {
            XCTAssertEqual(path, document.resourceRoot + "/missing.png")
        }
        do {
            _ = try await resolver.localFileForOpening(for: fixture.files + "/report.md", in: document)
            XCTFail("An existing file outside the document tree still cannot be downloaded")
        } catch RemoteResourceError.outsideDocument { }
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.bytesReceived, 0)
        XCTAssertEqual(metrics.connections, 1)
    }

    func testRelativeDocumentsUseCanonicalConnectionRootAndRejectEscapes() async throws {
        let (fixture, service, connection) = try await connectedToOpenSSH(name: "Document links")
        var profile = connection
        let source = fixture.files + "/docs/source.md"
        let parent = try await service.resolveDocumentLink(profile: profile, documentPath: source, reference: "../report.md")
        XCTAssertEqual(parent.path, fixture.files + "/report.md")
        let unicode = try await service.resolveDocumentLink(profile: profile, documentPath: source, reference: "../Unicode%20caf%C3%A9.txt")
        XCTAssertEqual(unicode.name, "Unicode café.txt")
        let symlink = try await service.resolveDocumentLink(profile: profile, documentPath: source, reference: "../report-link.md")
        XCTAssertEqual(symlink.path, parent.path)
        XCTAssertEqual(symlink.exportFilename, "report-link.md")
        for reference in ["../../outside.md", "escape.md"] {
            do {
                _ = try await service.resolveDocumentLink(profile: profile, documentPath: source, reference: reference)
                XCTFail("Escaping document link must not navigate: \(reference)")
            } catch RemoteDocumentLinkError.outsideConnection { }
        }
        for reference in ["../binary.bin", "../empty"] {
            do {
                _ = try await service.resolveDocumentLink(profile: profile, documentPath: source, reference: reference)
                XCTFail("Unsupported/directory targets must not navigate")
            } catch RemoteDocumentLinkError.unsupportedFile { }
        }
        do {
            _ = try await service.resolveDocumentLink(profile: profile, documentPath: source, reference: "missing.md")
            XCTFail("Missing document must return a recoverable error")
        } catch { XCTAssertFalse(error is CancellationError) }
        profile.startingDirectory = fixture.directory + "/root-alias"
        let alias = try await service.resolveDocumentLink(profile: profile, documentPath: fixture.directory + "/root-alias/docs/source.md", reference: "../report.md")
        XCTAssertEqual(alias.path, parent.path, "Configured root symlinks are canonicalized before confinement")
    }

    /// `count` files of `size` bytes in a folder of their own, each unlike the others.
    private func smallFiles(_ count: Int, size: Int, in fixture: OpenSSHFixture) throws -> (root: String, files: [Data]) {
        let root = URL(fileURLWithPath: fixture.files + "/side-by-side-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let files = (0..<count).map { file in Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8 &+ file &* 7) }) }
        for (index, data) in files.enumerated() { try data.write(to: root.appendingPathComponent("\(index).bin")) }
        return (root.path, files)
    }

    #if os(macOS)
    @MainActor
    func testTwentyAdjacentManagedDownloadsShareOneConnectionAndCloseItWhenIdle() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Managed queue")

        let fm = FileManager.default
        let tree = fixture.files + "/managed-queue-" + UUID().uuidString
        let local = temporaryURL()
        try fm.createDirectory(atPath: tree, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: tree) }
        let manager = try DownloadManager(service: service, directory: local)
        var jobs = [(UUID, Data)]()
        for i in 0..<20 {
            let data = Data(repeating: UInt8(i), count: 8192 + i)
            let entry = RemoteEntry(name: "\(i).bin", path: tree + "/\(i).bin", kind: .file)
            try data.write(to: URL(fileURLWithPath: entry.path))
            jobs.append((try manager.enqueue(profile: profile, entry: entry), data))
        }
        try await waitUntil { manager.activeID == nil }
        for (id, data) in jobs { XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), data) }
        let queued = await service.metrics()
        XCTAssertEqual(queued.connections, 1)
        XCTAssertEqual(queued.sftpChannels, 1, "All twenty files shared one SFTP channel")
        _ = try await service.listDirectory(profile: profile, path: tree)
        let later = await service.metrics()
        XCTAssertEqual(later.connections, 2, "A new request after the queue drains must start a fresh connection")
    }
    @MainActor private func enqueue(_ files: [Data], in root: String, profile: ConnectionProfile, canonical: String? = nil, to manager: DownloadManager) throws -> [UUID] {
        try files.enumerated().map { index, data in
            try manager.enqueue(profile: profile, entry: .init(name: "\(index).bin", path: root + "/\(index).bin", kind: .file, size: UInt64(data.count), canonicalRoot: canonical))
        }
    }

    @MainActor func testSmallQueuedDownloadsRunSideBySideOnOneChannel() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Side by side")
        let (folder, files) = try smallFiles(40, size: 8_000, in: fixture)
        let root = try await service.resolveEntry(profile: profile, path: folder).path
        let before = await service.metrics()
        let manager = try DownloadManager(service: service, directory: temporaryURL())
        // As chosen in a folder, then from a saved index, whose paths must stay exactly canonical.
        for canonical in [nil, root] as [String?] {
            let ids = try enqueue(files, in: root, profile: profile, canonical: canonical, to: manager)
            try await waitUntil { manager.activeID == nil }
            for (id, data) in zip(ids, files) { XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), data) }
            let after = await service.metrics()
            XCTAssertEqual(after.lastBatchPeakFiles, 16)
        }
        // Three of 60 KB are as many as fit. Each also asks once past its end, which brings nothing.
        let (larger, contents) = try smallFiles(12, size: 60_000, in: fixture)
        let ids = try enqueue(contents, in: larger, profile: profile, to: manager)
        try await waitUntil { manager.activeID == nil }
        for (id, data) in zip(ids, contents) { XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), data) }
        let after = await service.metrics()
        XCTAssertEqual(after.lastBatchPeakFiles, 3)
        XCTAssertLessThanOrEqual(after.lastBatchPeakBytes, DownloadManager.bytesAtOnce + 3 * 64 * 1024)
        XCTAssertEqual(after.sftpChannels, before.sftpChannels + 3, "One channel for each queue")
        // One redirected inside the index's root is refused, and only that one.
        try FileManager.default.removeItem(atPath: root + "/3.bin")
        try FileManager.default.createSymbolicLink(atPath: root + "/3.bin", withDestinationPath: root + "/4.bin")
        let redirected = try enqueue(Array(files.prefix(8)), in: root, profile: profile, canonical: root, to: manager)
        try await waitUntil { manager.activeID == nil }
        let states = redirected.map { id in manager.items.first { $0.id == id }?.state }
        XCTAssertEqual(states.enumerated().filter { $1 != .completed }.map(\.offset), [3])
        XCTAssertEqual(states[3], .failed)
    }

    /// Closing the channel, as cancelling a folder save does, would end every file on it.
    func testCancellingOneSideBySideDownloadKeepsTheChannelForTheOthers() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Cancel beside others")
        let (root, files) = try smallFiles(4, size: 1_000_000, in: fixture)
        let batch = SnapshotTransferBatch(), local = try temporaryFolder(), before = await service.metrics()
        @Sendable func start(_ index: Int, progress: @escaping DownloadProgressHandler = { _ in }) -> Task<RemoteEntry, Error> {
            Task { try await service.downloadOverlappedFile(profile: profile, path: root + "/\(index).bin", root: root, canonical: false,
                destination: local.appendingPathComponent("\(index)"), limit: 2_000_000, batch: batch, started: { _, _ in }, progress: progress) }
        }
        // Each waits at its first bytes, so all are under way when one is cancelled.
        let gate = LockedTestFlag(), arrived = LockedCount()
        let running = (0..<4).map { index in start(index) { update in
            guard update.receivedBytes > 0, !update.isComplete else { return }
            arrived.increment()
            while !gate.isSet, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        } }
        try await waitUntil { arrived.value >= 4 }
        running[1].cancel()
        do { _ = try await running[1].value; XCTFail("A cancelled download must not finish") } catch is CancellationError { }
        _ = gate.setOnce()
        for index in [0, 2, 3] {
            _ = try await running[index].value
            XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent("\(index)")), files[index])
        }
        // The channel is still good for another.
        _ = try await start(1).value
        XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent("1")), files[1])
        await service.endSnapshotBatch(batch)
        let after = await service.metrics()
        XCTAssertEqual(after.sftpChannels, before.sftpChannels + 1); XCTAssertEqual(after.connections, 1)
    }

    /// An offline folder's save is all or nothing, so there cancelling one file still closes the channel under them all.
    func testCancellingOneFileOfAFolderSaveStillClosesItsChannel() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Cancel a folder")
        let (folder, _) = try smallFiles(4, size: 1_000_000, in: fixture)
        let root = try await service.resolveEntry(profile: profile, path: folder).path
        let batch = SnapshotTransferBatch(), local = try temporaryFolder(), before = await service.metrics()
        let gate = LockedTestFlag(), arrived = LockedCount()
        let running = (0..<4).map { index in
            Task { try await service.downloadSnapshotFile(profile: profile, path: root + "/\(index).bin", canonicalRoot: root,
                destination: local.appendingPathComponent("\(index)"), limit: 2_000_000, batch: batch, overlapped: true) { update in
                    guard update.receivedBytes > 0, !update.isComplete else { return }
                    arrived.increment()
                    while !gate.isSet, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                } }
        }
        try await waitUntil { arrived.value >= 4 }
        running[1].cancel()
        do { _ = try await running[1].value; XCTFail("A cancelled file must not finish") } catch is CancellationError { }
        _ = gate.setOnce()
        for index in [0, 2, 3] {
            do { _ = try await running[index].value; XCTFail("Its channel was closed") } catch { }
        }
        let after = await service.metrics()
        XCTAssertEqual(after.sftpChannels, before.sftpChannels + 1); XCTAssertEqual(after.connections, before.connections)
        await service.endSnapshotBatch(batch)
    }

    /// On a connection that has gone silent the others can't be saved, so a cancelled file still drains promptly.
    @MainActor func testStoppingAFileOnASilentConnectionDrainsAndTheOthersConnectAgain() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Silent beside others")
        await service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(1))
        let (root, files) = try smallFiles(6, size: 20_000, in: fixture)
        let manager = try DownloadManager(service: service, directory: temporaryURL())
        proxy.stallReplies()
        let ids = try enqueue(files, in: root, profile: profile, to: manager)
        try await proxy.waitForHeldReplies()
        let guardTask = watchdog(proxy), started = ContinuousClock.now
        manager.cancel(ids[2])
        try await waitUntil("The cancelled file must drain without the network", within: .seconds(15)) { !manager.isActive(ids[2]) }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(8))
        guardTask.cancel()
        proxy.resumeReplies()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items[2].state, .cancelled)
        for index in [0, 1, 3, 4, 5] where manager.items[index].state != .completed {
            XCTAssertEqual(manager.items[index].state, .failed); try manager.retry(ids[index], profile: profile)
        }
        try await waitUntil { manager.activeID == nil }
        for index in [0, 1, 3, 4, 5] { XCTAssertEqual(try Data(contentsOf: manager.completedURL(ids[index])), files[index]) }
    }

    @MainActor func testAConnectionDroppedUnderSideBySideDownloadsFailsOneAndTheRestFinish() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Dropped beside others")
        let (root, files) = try smallFiles(60, size: 60_000, in: fixture)
        let manager = try DownloadManager(service: service, directory: temporaryURL())
        let ids = try enqueue(files, in: root, profile: profile, to: manager)
        try await waitUntil(every: .milliseconds(1)) { manager.items.contains { $0.state == .completed } }
        proxy.stallReplies(); try await proxy.waitForHeldReplies()
        XCTAssertGreaterThan(manager.activeIDs.count, 1, "The drop must come while files are side by side")
        proxy.dropConnections(); proxy.resumeReplies()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.id), ids)
        let failed = manager.items.filter { $0.state != .completed }
        XCTAssertEqual(failed.count, 1, "\(manager.items.map(\.state)) \(failed.map(\.message))")
        for item in failed { XCTAssertEqual(item.state, .failed); try manager.retry(item.id, profile: profile) }
        try await waitUntil { manager.activeID == nil }
        for (id, data) in zip(ids, files) { XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), data) }
    }

    /// On a server allowing one channel the files share the slot browsing lends, and browsing has its turn.
    @MainActor func testSideBySideDownloadsOnAOneChannelServerLeaveRoomForBrowsing() async throws {
        let server = try await limitedServer(sessions: 1)
        let (service, profile) = (server.service, server.profile)
        let (root, files) = try smallFiles(48, size: 8_000, in: server.fixture)
        _ = try await service.listDirectory(profile: profile, path: root)
        let manager = try DownloadManager(service: service, directory: temporaryURL())
        let ids = try enqueue(files, in: root, profile: profile, to: manager)
        try await Self.waitForLoan(service)
        let listing = try await service.listDirectory(profile: profile, path: root)
        XCTAssertEqual(listing.entries.count, 48)
        try await waitUntil { manager.activeID == nil }
        for (id, data) in zip(ids, files) { XCTAssertEqual(try Data(contentsOf: manager.completedURL(id)), data) }
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1); XCTAssertGreaterThanOrEqual(metrics.foregroundLoans, 1)
        XCTAssertTrue(try server.log().contains("no more sessions"), "The fixture must actually refuse a second channel")
    }

    /// A queued file starts at the read window the one before it settled at, on the same connection only.
    /// Other transfers neither start there nor change it.
    func testAQueuedDownloadStartsAtTheWindowTheLastOneSettledAt() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Queued window")
        let root = try await service.resolveEntry(profile: profile, path: fixture.files).path
        let path = root + "/window-" + UUID().uuidString, bytes = Data(repeating: 3, count: 8 << 20)
        let destination = temporaryURL()
        defer { try? FileManager.default.removeItem(atPath: path) }
        try bytes.write(to: URL(fileURLWithPath: path))
        func managed(_ batch: SnapshotTransferBatch?) async throws -> Int {
            _ = try await service.downloadManagedFile(profile: profile, path: path, allowedRoot: root, destination: destination, limit: 1 << 30,
                                                      batch: batch, resumeVersion: nil, started: { _, _ in }, progress: { _ in })
            XCTAssertEqual(try Data(contentsOf: destination), bytes)
            return await service.metrics().lastTransferStartWindow
        }
        let queue = SnapshotTransferBatch(), floor = SFTPRemoteFileService.transferReadWindow
        let first = try await managed(queue)
        XCTAssertEqual(first, floor)
        let settled = try XCTUnwrap(queue.settledWindow, "128 reads are enough to judge the connection")
        XCTAssertTrue((floor...SFTPRemoteFileService.transferReadWindowLimit).contains(settled), "\(settled)")
        // A loopback connection settles near the floor, so stand in for a distant one.
        queue.settledWindow = 40
        let second = try await managed(queue)
        XCTAssertEqual(second, 40)
        // Save Original has no queue behind it, and an offline folder's files aren't the queue's.
        let alone = try await managed(nil)
        XCTAssertEqual(alone, floor)
        let folder = SnapshotTransferBatch()
        _ = try await service.downloadSnapshotFile(profile: profile, path: path, canonicalRoot: root, destination: destination, limit: 1 << 30,
                                                   batch: folder, overlapped: false, progress: { _ in })
        XCTAssertNil(folder.settledWindow)
        // A new connection may have another route: it starts again.
        queue.settledWindow = 40
        await service.closeSessionPreservingUnlockedIdentities()
        let reconnected = try await managed(queue)
        XCTAssertEqual(reconnected, floor)
        await service.endSnapshotBatch(folder)
        await service.endSnapshotBatch(queue)
    }

    @MainActor
    func testIndexedManagedDownloadsRejectFileAndRootRedirectsWithinConnection() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Indexed managed redirects")
        let tree = fixture.files + "/managed-index-" + UUID().uuidString
        let local = temporaryURL()
        let fm = FileManager.default
        defer { try? fm.removeItem(atPath: tree) }
        for folder in ["index", "replacement"] {
            try fm.createDirectory(atPath: tree + "/" + folder, withIntermediateDirectories: true)
            try Data(folder.utf8).write(to: URL(fileURLWithPath: tree + "/" + folder + "/report.bin"))
        }
        try Data("other".utf8).write(to: URL(fileURLWithPath: tree + "/index/other.bin"))
        let root = try await service.resolveEntry(profile: profile, path: tree + "/index").path
        let selected = RemoteEntry(name: "report.bin", path: root + "/report.bin", kind: .file, canonicalRoot: root)
        let manager = try DownloadManager(service: service, directory: local.appendingPathComponent("downloads"))
        var boundaryFailures = 0
        func fetch() async throws -> ManagedDownload {
            let id = try manager.enqueue(profile: profile, entry: selected, onFailure: { error, _ in
                XCTAssertEqual(error as? RemoteDocumentLinkError, .outsideConnection)
                boundaryFailures += 1
            })
            try await waitUntil("Download must finish or fail without leaving a worker") { manager.activeID == nil }
            return try XCTUnwrap(manager.items.first { $0.id == id })
        }
        let original = try await fetch()
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(original.id)), Data("index".utf8))

        // The replacement file is still inside the exact index root and broader
        // connection root; only preserving the saved canonical path rejects it.
        try fm.removeItem(atPath: tree + "/index/report.bin")
        try fm.createSymbolicLink(atPath: tree + "/index/report.bin", withDestinationPath: tree + "/index/other.bin")
        let fileRedirect = try await fetch()
        XCTAssertEqual(fileRedirect.state, .failed)
        XCTAssertThrowsError(try manager.completedURL(fileRedirect.id))
        XCTAssertFalse(fm.fileExists(atPath: local.appendingPathComponent("downloads/" + fileRedirect.id.uuidString).path))

        // The whole index can also be redirected elsewhere inside the connection.
        try fm.moveItem(atPath: tree + "/index", toPath: tree + "/original-index")
        try fm.createSymbolicLink(atPath: tree + "/index", withDestinationPath: tree + "/replacement")
        let rootRedirect = try await fetch()
        XCTAssertEqual(rootRedirect.state, .failed)
        XCTAssertThrowsError(try manager.completedURL(rootRedirect.id))
        XCTAssertFalse(fm.fileExists(atPath: local.appendingPathComponent("downloads/" + rootRedirect.id.uuidString).path))
        XCTAssertEqual(boundaryFailures, 2)

        // Ordinary folder selections may follow this in-connection alias. This
        // control demonstrates why a saved index must use the stronger contract.
        let ordinary = local.appendingPathComponent("ordinary-control.bin")
        _ = try await service.downloadManagedFile(profile: profile, path: selected.path,
            allowedRoot: profile.startingDirectory, destination: ordinary, limit: 1024, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: ordinary), Data("replacement".utf8))
    }

    /// A saved-index result outside the starting folder downloads within its index's
    /// canonical root; a result outside that index root is still rejected.
    @MainActor func testIndexedManagedDownloadsOutsideTheStartingFolderKeepTheirIndexBoundary() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Indexed managed boundaries")
        try fixture.authorize(identity.publicKey)
        var profile = try await stores.profile(identity: identity)
        try await stores.trustFixtureHost()
        let managed = stores.service(), fallback = CoalescingFileService(base: stores.service())
        addTeardownBlock { await managed.disconnect(); await fallback.disconnect() }
        let tree = fixture.files + "/managed-boundaries-" + UUID().uuidString, alias = tree + "-alias"
        let local = temporaryURL()
        let fm = FileManager.default
        defer {
            for path in [alias, tree] { try? fm.removeItem(atPath: path) }
        }
        for folder in ["projects", "private"] {
            try fm.createDirectory(atPath: tree + "/" + folder, withIntermediateDirectories: true)
            try Data(folder.utf8).write(to: URL(fileURLWithPath: tree + "/" + folder + "/report.bin"))
        }
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: tree + "/private/report.bin")
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: tree + "/projects")
        profile.startingDirectory = alias
        let root = try await managed.resolveEntry(profile: profile, path: tree).path
        let services: [any RemoteFileService] = [managed, fallback]
        for (offset, service) in services.enumerated() {
            let manager = try DownloadManager(service: service, directory: local.appendingPathComponent(String(offset)))
            func run(_ entry: RemoteEntry) async throws -> UUID {
                let id = try manager.enqueue(profile: profile, entry: entry)
                try await waitUntil { manager.activeID == nil }
                return id
            }
            // Outside the configured starting folder, from an ancestor index and from an index
            // of that folder itself.
            for canonicalRoot in [root, root + "/private"] {
                let outside = RemoteEntry(name: "report.bin", path: root + "/private/report.bin", kind: .file, canonicalRoot: canonicalRoot)
                let id = try await run(outside)
                let url = try manager.completedURL(id)
                XCTAssertEqual(try Data(contentsOf: url), Data("private".utf8))
                XCTAssertEqual(try fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, modified)
            }
            // The index root still bounds its results.
            let escaped = RemoteEntry(name: "report.bin", path: root + "/projects/report.bin", kind: .file, canonicalRoot: root + "/private")
            let id = try await run(escaped)
            XCTAssertEqual(manager.items.first { $0.id == id }?.state, .failed)
            XCTAssertThrowsError(try manager.completedURL(id))
        }
    }

    /// Save Original and Keep Offline use the chosen result's own boundary: a saved-index
    /// result outside the starting folder exports within its index root, and only there.
    func testIndexedExportsOutsideTheStartingFolderKeepTheirIndexBoundary() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Indexed export boundaries")
        try fixture.authorize(identity.publicKey)
        var profile = try await stores.profile(identity: identity)
        try await stores.trustFixtureHost()
        let service = CoalescingFileService(base: stores.service())
        addTeardownBlock { await service.disconnect() }
        let tree = fixture.files + "/export-index-" + UUID().uuidString, alias = tree + "-alias"
        let local = temporaryURL()
        let fm = FileManager.default
        defer {
            for path in [alias, tree] { try? fm.removeItem(atPath: path) }
        }
        for folder in ["projects", "private"] {
            try fm.createDirectory(atPath: tree + "/" + folder, withIntermediateDirectories: true)
            try Data(folder.utf8).write(to: URL(fileURLWithPath: tree + "/" + folder + "/report.txt"))
        }
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: tree + "/private/report.txt")
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: tree + "/projects")
        profile.startingDirectory = alias
        let root = try await service.resolveEntry(profile: profile, path: tree).path
        let outsideRoot = root + "/private"
        let snapshot = try await RemoteFolderSearch.buildIndex(below: outsideRoot, profile: profile,
            service: service, includeHidden: false)
        let listed = try XCTUnwrap(snapshot.documents.first?.entry)
        let saved = RemoteEntry(name: listed.name, path: listed.path, kind: .file, canonicalRoot: outsideRoot)
        XCTAssertEqual(saved.selectionRoot, outsideRoot)
        let exporter = RemoteOriginalExporter(service: service, directory: local.appendingPathComponent("exports"))
        for entry in [listed, saved] {
            let result = try await exporter.prepare(profile: profile, entry: entry, allowedRoot: entry.selectionRoot)
            XCTAssertEqual(try Data(contentsOf: result.url), Data("private".utf8))
            XCTAssertEqual(try fm.attributesOfItem(atPath: result.url.path)[.modificationDate] as? Date, modified)
            await exporter.release(result.id)
        }
        let offline = try OfflineFileStore(directory: local.appendingPathComponent("offline"))
        let pin = try await offline.pin(profile: profile, entry: saved, allowedRoot: saved.selectionRoot, service: service)
        XCTAssertEqual(pin.path, saved.path)

        // A result claiming a path outside its index root is still rejected.
        let escaped = RemoteEntry(name: "report.txt", path: root + "/projects/report.txt", kind: .file, canonicalRoot: outsideRoot)
        do {
            let result = try await exporter.prepare(profile: profile, entry: escaped, allowedRoot: escaped.selectionRoot)
            await exporter.release(result.id)
            XCTFail("An index root must still bound its results")
        } catch OriginalFileExportError.outsideRoot { }
    }

    /// Files and folders chosen outside the starting folder can be downloaded and kept offline;
    /// each stays bounded by the chosen item, so symbolic links leading out of it are rejected.
    @MainActor func testExplicitTransfersOutsideTheStartingFolderStayWithinTheChosenItem() async throws {
        let (fixture, service, connection) = try await connectedToOpenSSH(name: "Outside starting folder")
        var profile = connection
        let fm = FileManager.default
        let start = fixture.files + "/start-" + UUID().uuidString, outside = fixture.files + "/outside-" + UUID().uuidString
        let local = temporaryURL()
        defer { for path in [start, outside] { try? fm.removeItem(atPath: path) } }
        try fm.createDirectory(atPath: start, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: outside + "/nested", withIntermediateDirectories: true)
        try Data("outside bytes".utf8).write(to: URL(fileURLWithPath: outside + "/notes.txt"))
        try Data("nested bytes".utf8).write(to: URL(fileURLWithPath: outside + "/nested/child.txt"))
        // Inside the chosen folder, but leading out of it.
        try fm.createSymbolicLink(atPath: outside + "/escape.txt", withDestinationPath: fixture.files + "/original.txt")
        profile.startingDirectory = start
        let folder = try await service.listDirectory(profile: profile, path: outside)
        let notes = try XCTUnwrap(folder.entries.first { $0.name == "notes.txt" })

        let manager = try DownloadManager(service: service, directory: local.appendingPathComponent("downloads"))
        func download(_ entry: RemoteEntry) async throws -> UUID {
            let id = try manager.enqueue(profile: profile, entry: entry)
            try await waitUntil { manager.activeID == nil }
            return id
        }
        let downloaded = try await download(notes.selectedForTransfer)
        XCTAssertEqual(try Data(contentsOf: manager.completedURL(downloaded)), Data("outside bytes".utf8))
        let escape = RemoteEntry(name: "escape.txt", path: folder.path + "/escape.txt", kind: .file)
        let refused = try await download(escape.selectedForTransfer)
        XCTAssertEqual(manager.items.first { $0.id == refused }?.state, .failed, "A link out of the chosen file's folder must not download")

        let store = try OfflineFileStore(directory: local.appendingPathComponent("offline"))
        let pin = try await store.pin(profile: profile, entry: notes.selectedForTransfer, allowedRoot: notes.selectionRoot, service: service)
        let lease = try await store.lease(pin.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("outside bytes".utf8))
        let rejectedOperationID = UUID()
        do {
            _ = try await store.pin(profile: profile, entry: escape.selectedForTransfer, allowedRoot: escape.selectionRoot,
                                    service: service, operationID: rejectedOperationID)
            XCTFail("Keep Offline must reject a link out of the chosen file's folder")
        } catch { XCTAssertTrue(Self.isBoundaryRejection(error), "\(error)") }
        // Rejection returns before its drain releases the store's transfer slot.
        await store.waitForCancelledTransfer(rejectedOperationID)
        let saved = try await store.pinFolder(profile: profile, path: folder.path, service: service)
        XCTAssertEqual(saved.fileIDs.count, 2, "The folder's two regular files are saved")
        XCTAssertEqual(saved.skippedLinks, 1, "The escaping link is skipped, not followed")

        // The chosen file's folder is replaced by a link to another folder holding a file of
        // the same name. The boundary must not move with the redirect.
        let moved = fixture.files + "/moved-" + UUID().uuidString
        defer { try? fm.removeItem(atPath: moved); try? fm.removeItem(atPath: outside + "-original") }
        try fm.createDirectory(atPath: moved, withIntermediateDirectories: true)
        try Data("redirected bytes".utf8).write(to: URL(fileURLWithPath: moved + "/notes.txt"))
        try fm.moveItem(atPath: outside, toPath: outside + "-original")
        try fm.createSymbolicLink(atPath: outside, withDestinationPath: moved)
        let redirected = try await download(notes.selectedForTransfer)
        XCTAssertEqual(manager.items.first { $0.id == redirected }?.state, .failed, "A download must not follow a redirected folder")
        XCTAssertThrowsError(try manager.completedURL(redirected))
        do {
            _ = try await store.pin(profile: profile, entry: notes.selectedForTransfer, allowedRoot: notes.selectionRoot, service: service)
            XCTFail("Keep Offline must not follow a redirected folder")
        } catch { XCTAssertTrue(Self.isBoundaryRejection(error), "\(error)") }
        let exporter = RemoteOriginalExporter(service: service, directory: local.appendingPathComponent("exports"))
        do {
            let result = try await exporter.prepare(profile: profile, entry: notes.selectedForTransfer, allowedRoot: notes.selectionRoot)
            await exporter.release(result.id)
            XCTFail("Save Original must not follow a redirected folder")
        } catch { XCTAssertTrue(Self.isBoundaryRejection(error), "\(error)") }
    }
    /// A refused selection fails for a boundary reason: the exact canonical check reports the
    /// security error `outsideConnection`, the exporter's own check `outsideRoot`.
    private static func isBoundaryRejection(_ error: Error) -> Bool {
        if case RemoteDocumentLinkError.outsideConnection = error { return true }
        if case OriginalFileExportError.outsideRoot = error { return true }
        return false
    }


    func testSavedSearchResultsRejectRootRedirectsForTextMediaAndExports() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Indexed result boundary")
        try fixture.authorize(identity.publicKey)
        let profile = try await stores.profile(identity: identity)
        try await stores.trustFixtureHost()
        let service = CoalescingFileService(base: stores.service())
        addTeardownBlock { await service.disconnect() }
        let root = fixture.files + "/indexed-results", original = root + "-original"
        let outside = fixture.files + "/replacement-results"
        let local = temporaryURL()
        let fm = FileManager.default
        try fm.createDirectory(atPath: root, withIntermediateDirectories: false)
        try fm.createDirectory(atPath: outside, withIntermediateDirectories: false)
        defer {
            for path in [root, original, outside] { try? fm.removeItem(atPath: path) }
        }
        let demo = DemoRemoteFileService(delayNanoseconds: 0)
        let originals = ["report.txt": Data("SEARCHABLE INVOICE in the indexed folder".utf8),
                         "report.pdf": try await demo.readFile(profile: profile, path: "/Projects/Search samples/Text sample.pdf", limit: DocumentPolicy.previewByteLimit),
                         "image.png": try await demo.readFile(profile: profile, path: "/Projects/Search samples/Image sample.png", limit: DocumentPolicy.previewByteLimit)]
        for (name, bytes) in originals {
            try bytes.write(to: URL(fileURLWithPath: root + "/" + name))
            try Data("outside the indexed folder".utf8).write(to: URL(fileURLWithPath: outside + "/" + name))
        }
        // Vision compiles its accurate text-recognition model for the Neural Engine on first use.
        // With a cold compile cache that took 30–50 seconds on an Apple silicon Mac, using the
        // index's whole 30-second budget before any file was saved; virtual CI Macs fall back to
        // the fast model at once. Compile it before the timed build, which keeps its own budget.
        _ = try await SearchDocumentExtractor.extract(try XCTUnwrap(originals["image.png"]), filename: "image.png",
            options: .init(includePDF: true, includeOCR: true), deadline: .now + .seconds(120))
        let snapshot = try await RemoteFolderSearch.buildIndex(below: root, profile: profile, service: service,
            includeHidden: false, extraction: .init(includePDF: true, includeOCR: true))
        XCTAssertEqual(Set(snapshot.documents.map(\.entry.name)), Set(originals.keys))
        let entries = snapshot.documents.map {
            RemoteEntry(name: $0.entry.name, path: $0.entry.path, kind: .file, canonicalRoot: root)
        }
        let text = try XCTUnwrap(entries.first { $0.name == "report.txt" })
        guard case .contents(let bytes, _) = try await service.readFileIfChanged(profile: profile, entry: text, limit: 1024, since: nil) else {
            return XCTFail("Opening a saved result must read its current bytes")
        }
        XCTAssertEqual(bytes, originals[text.name])
        let resolver = RemoteResourceResolver(service: service, directory: local.appendingPathComponent("resources"))
        for entry in entries where entry.name != text.name {
            let url = try await resolver.localFile(for: entry.name,
                in: .init(profile: profile, path: entry.path, canonicalRoot: root))
            XCTAssertEqual(try Data(contentsOf: url), originals[entry.name])
        }
        try fm.moveItem(atPath: root, toPath: original)
        try fm.createSymbolicLink(atPath: root, withDestinationPath: outside)
        // Reproduce the old reader path: alias confinement accepts the redirected root.
        guard case .contents(let redirected, _) = try await service.readFileIfChanged(profile: profile,
            path: text.path, allowedRoot: root, limit: 1024, since: nil) else { return XCTFail() }
        XCTAssertEqual(redirected, Data("outside the indexed folder".utf8))
        do {
            _ = try await service.readFileIfChanged(profile: profile, entry: text, limit: 1024, since: nil)
            XCTFail("Saved text must reject a root replaced after indexing")
        } catch RemoteDocumentLinkError.outsideConnection { }
        for entry in entries where entry.name != text.name {
            // An ordinary preview may now cache outside bytes under the same spelling.
            let ordinary = try await resolver.localFile(for: entry.name, in: .init(profile: profile, path: entry.path))
            XCTAssertEqual(try Data(contentsOf: ordinary), Data("outside the indexed folder".utf8))
            do {
                _ = try await resolver.localFile(for: entry.name,
                    in: .init(profile: profile, path: entry.path, canonicalRoot: root))
                XCTFail("Saved media must recheck its boundary, including with warm caches")
            } catch RemoteDocumentLinkError.outsideConnection { }
        }
        // Save Original and Keep Offline share this exporter; neither may widen the boundary.
        let exporter = RemoteOriginalExporter(service: service, directory: local.appendingPathComponent("exports"))
        do {
            _ = try await exporter.prepare(profile: profile, entry: text, allowedRoot: profile.startingDirectory)
            XCTFail("Exporting a saved result must preserve the indexed root")
        } catch RemoteDocumentLinkError.outsideConnection { }
    }

    func testContentSearchRejectsAnEntireRootRedirectedAfterListing() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Search boundary")
        let root = fixture.files + "/search-root"
        let original = root + "-original"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: original)
        }
        try Data("needle in the selected folder".utf8).write(to: URL(fileURLWithPath: root + "/source.md"))
        let listing = try await service.listDirectory(profile: profile, path: root)
        XCTAssertEqual(listing.path, root)
        let before = try await service.readSearchFile(profile: profile, path: root + "/source.md", canonicalRoot: root, limit: 1024)
        XCTAssertEqual(String(decoding: before, as: UTF8.self), "needle in the selected folder")
        let source = try XCTUnwrap(listing.entries.first { $0.name == "source.md" })
        let verified = try await service.readVerifiedSnapshot(profile: profile, entry: source, limit: 1024)
        XCTAssertEqual(verified.data, before)
        XCTAssertEqual(verified.version, RemoteFileVersion(size: source.size, modifiedAt: source.modifiedAt))
        let alias = root + "/alias.md"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: source.path)
        do {
            _ = try await service.readVersionedSearchFile(profile: profile, path: alias, canonicalRoot: root, limit: 1024)
            XCTFail("A verified read must reject a changed target even inside its root")
        } catch RemoteDocumentLinkError.outsideConnection { }
        try FileManager.default.moveItem(atPath: root, toPath: original)
        try FileManager.default.createSymbolicLink(atPath: root, withDestinationPath: fixture.files + "/docs")
        do {
            _ = try await service.readSearchFile(profile: profile, path: root + "/source.md", canonicalRoot: root, limit: 1024)
            XCTFail("A selected search root must not move with a newly installed alias")
        } catch RemoteDocumentLinkError.outsideConnection { }
    }

    func testConfinedRefreshRejectsChangedSymlinkAndReconnectReadsChangedServerBytes() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Changed document")
        let filename = fixture.files + "/docs/refresh-target.md"
        let before = Data("first version\r\n".utf8)
        try before.write(to: URL(fileURLWithPath: filename))
        defer { try? FileManager.default.removeItem(atPath: filename) }
        let target = try await service.resolveDocumentLink(profile: profile,
            documentPath: fixture.files + "/docs/source.md", reference: "refresh-target.md")
        let root = try XCTUnwrap(target.navigationRoot)
        let first = try await service.readDocumentFile(profile: profile, path: target.path, allowedRoot: root, limit: 1024)
        XCTAssertEqual(first, before)
        await service.disconnect()
        let after = Data("updated on server\r\n東京  \r\n".utf8)
        try after.write(to: URL(fileURLWithPath: filename))
        let refreshed = try await service.readDocumentFile(profile: profile, path: target.path, allowedRoot: root, limit: 1024)
        XCTAssertEqual(refreshed, after, "A new session must read changed server bytes")
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 2, "Explicit teardown must require a new SSH connection")
        try FileManager.default.removeItem(atPath: filename)
        try FileManager.default.createSymbolicLink(atPath: filename, withDestinationPath: fixture.directory + "/outside.md")
        do {
            _ = try await service.readDocumentFile(profile: profile, path: target.path, allowedRoot: root, limit: 1024)
            XCTFail("Refresh must recheck canonical confinement after the linked target changes")
        } catch RemoteDocumentLinkError.outsideConnection { }
    }
    #endif

    func testOriginalStreamingPreservesBytesAndRejectsCanonicalEscape() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Original streaming")
        let target = temporaryURL()
        let expected = Data("é 東京\r\n\ttrailing spaces  \r\n".utf8)
        _ = try await service.downloadFile(profile: profile, path: fixture.files + "/original.txt", allowedRoot: profile.startingDirectory, destination: target, limit: expected.count)
        XCTAssertEqual(try Data(contentsOf: target), expected)
        _ = try await service.downloadFile(profile: profile, path: fixture.files + "/empty.txt", allowedRoot: profile.startingDirectory, destination: target, limit: 1)
        XCTAssertEqual(try Data(contentsOf: target).count, 0)
        do {
            _ = try await service.downloadFile(profile: profile, path: fixture.files + "/outside-export.txt", allowedRoot: profile.startingDirectory, destination: target, limit: 4096)
            XCTFail("Original export must reject symlink escape before download")
        } catch RemoteResourceError.outsideDocument { }
    }

    func testOfflinePinUsesCanonicalRootAndReadsSavedBytesAfterDisconnect() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Offline original")
        let store = try OfflineFileStore(directory: temporaryURL())
        let original = RemoteEntry(name: "original.txt", path: fixture.files + "/original.txt", kind: .file)
        let pin = try await store.pin(profile: profile, entry: original, allowedRoot: original.selectionRoot, service: service)
        await service.disconnect()
        let lease = try await store.lease(pin.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("é 東京\r\n\ttrailing spaces  \r\n".utf8))
        do {
            let escaping = RemoteEntry(name: "outside-export.txt", path: fixture.files + "/outside-export.txt", kind: .file)
            _ = try await store.pin(profile: profile, entry: escaping, allowedRoot: escaping.selectionRoot, service: service)
            XCTFail("Pinning must reject a symlink leading out of the chosen file's folder")
        } catch OriginalFileExportError.outsideRoot { }
        await store.cancelAndDrain()
        let saved = await store.snapshot()
        XCTAssertEqual(saved.map(\.id), [pin.id])
    }

    func testOrdinaryUnencryptedAndEncryptedOpenSSHAuthentication() async throws {
        let fixture = try OpenSSHFixture()
        for (filename, passphrase) in [("plain", Optional<String>.none), ("encrypted", Optional("fixture-passphrase"))] {
            let stores = try OpenSSHStores(fixture: fixture)
            let source = try String(contentsOfFile: fixture.directory + "/" + filename, encoding: .utf8)
            let identity = try await stores.identity.importKey(name: filename, openSSH: source, passphrase: passphrase)
            let profile = try await stores.profile(identity: identity)
            try await stores.trustFixtureHost()
            _ = try await stores.identity.unlock(identity, passphrase: passphrase)
            let service = stores.service()
            let result = try await service.readFile(profile: profile, path: fixture.files + "/report.md", limit: 1024)
            XCTAssertFalse(result.isEmpty)
            await service.disconnect()
            if passphrase != nil {
                do {
                    _ = try await stores.identity.unlock(identity)
                    XCTFail("Disconnect must release the unlocked encrypted key")
                } catch IdentityError.missingPassphrase { }
            }
        }
    }

    func testFreshMediaCacheRejectsHostAndAuthenticationFailures() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Cached media")
        let authorizedKeys = URL(fileURLWithPath: fixture.directory + "/authorized_keys")
        let originalKeys = try Data(contentsOf: authorizedKeys)
        defer { try? originalKeys.write(to: authorizedKeys) }
        try fixture.authorize(identity.publicKey)
        let profile = try await stores.profile(identity: identity)
        try await stores.trustFixtureHost()
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        let resolver = RemoteResourceResolver(service: service, directory: temporaryURL())
        // Resource resolution is independent of decoding, so these needn't be real video. They are
        // named as media because the cache refuses to keep anything else that isn't an image.
        let clip = URL(fileURLWithPath: fixture.files + "/clip.mp4")
        try Data("small fixture".utf8).write(to: clip)
        defer { try? FileManager.default.removeItem(at: clip) }
        let location = RemoteDocumentLocation(profile: profile, path: fixture.files + "/report.md")
        let first = try await resolver.localFileForPreview(for: "clip.mp4", in: location)
        await service.disconnect()

        try await stores.trust.reset(endpoint: fixture.endpoint)
        do {
            _ = try await resolver.localFileForPreview(for: "clip.mp4", in: location)
            XCTFail("Fresh bytes must not bypass unknown-host verification")
        } catch HostTrustError.unknown { }
        let wrong = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        try await stores.trust.trustUnknown(endpoint: fixture.endpoint, key: wrong)
        do {
            _ = try await resolver.localFileForPreview(for: "clip.mp4", in: location)
            XCTFail("Fresh bytes must not bypass changed-host verification")
        } catch HostTrustError.changed { }

        try await stores.trust.reset(endpoint: fixture.endpoint)
        try await stores.trustFixtureHost()
        try originalKeys.write(to: authorizedKeys)
        do {
            _ = try await resolver.localFileForPreview(for: "clip.mp4", in: location)
            XCTFail("Fresh bytes must not hide SSH authentication rejection")
        } catch RemoteFileError.authenticationFailed { }
        try fixture.authorize(identity.publicKey)
        let recovered = try await resolver.localFileForPreview(for: "clip.mp4", in: location)
        XCTAssertEqual(recovered.file, first.file)
        XCTAssertNil(recovered.connectionFailure)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.fileOperations, 1, "Verification must preserve usable cached bytes")
    }

    /// Over a real connection: a window still connected after trust is reset keeps what it reads
    /// under the key its connection verified, so another window trusting a different key at that
    /// address is not given it, and gets it again only once that key is trusted again.
    func testPreviewsKeepTheKeyTheirConnectionVerifiedAfterATrustReset() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Preview host keys")
        try fixture.authorize(identity.publicKey)
        let profile = try await stores.profile(identity: identity)
        try await stores.trustFixtureHost()
        let connected = stores.service(), other = stores.service()
        addTeardownBlock { await connected.disconnect(); await other.disconnect() }
        let directory = temporaryURL()
        let clip = URL(fileURLWithPath: fixture.files + "/host-key-clip.mp4")
        try Data("fixture server bytes".utf8).write(to: clip)
        defer { try? FileManager.default.removeItem(at: clip) }
        let location = RemoteDocumentLocation(profile: profile, path: fixture.files + "/report.md")
        let connectedWindow = RemoteResourceResolver(service: connected, directory: directory)
        let otherWindow = RemoteResourceResolver(service: other, directory: directory)
        _ = try await connected.resolveEntry(profile: profile, path: fixture.files)

        try await stores.trust.reset(endpoint: fixture.endpoint)
        let read = try await connectedWindow.localFile(for: "host-key-clip.mp4", in: location)
        XCTAssertEqual(try Data(contentsOf: read), Data("fixture server bytes".utf8), "The open connection still reads")
        let wrong = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        try await stores.trust.trustUnknown(endpoint: fixture.endpoint, key: wrong)
        do {
            _ = try await otherWindow.localFile(for: "host-key-clip.mp4", in: location)
            XCTFail("Bytes from the fixture's key must not be served while another key is trusted")
        } catch HostTrustError.changed { }

        try await stores.trust.reset(endpoint: fixture.endpoint)
        try await stores.trustFixtureHost()
        let served = try await otherWindow.localFile(for: "host-key-clip.mp4", in: location)
        XCTAssertEqual(served, read, "Its own key is trusted again")
        let metrics = await other.metrics()
        XCTAssertEqual(metrics.fileOperations, 0, "Served from the copy the connected window kept")
    }

    func testUnknownAndChangedHostFailBeforeAuthentication() async throws {
        let fixture = try OpenSSHFixture()
        let stores = try OpenSSHStores(fixture: fixture)
        // This identity is deliberately not authorized. If user authentication runs,
        // it fails differently; the fixture log provides an independent assertion.
        let identity = try await stores.identity.generate(name: "Not authorized")
        let profile = try await stores.profile(identity: identity)
        let service = stores.service()
        let logBefore = try String(contentsOfFile: fixture.directory + "/sshd.log", encoding: .utf8)
        var presented: HostKeyDetails?
        do {
            _ = try await service.listDirectory(profile: profile, path: fixture.files)
            XCTFail("Unknown host must be rejected")
        } catch HostTrustError.unknown(let endpoint, let key) {
            XCTAssertEqual(endpoint.port, fixture.port)
            presented = key
        }
        XCTAssertNotNil(presented)
        let different = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        try await stores.trust.trustUnknown(endpoint: fixture.endpoint, key: different)
        do {
            _ = try await service.listDirectory(profile: profile, path: fixture.files)
            XCTFail("Changed host must be rejected")
        } catch HostTrustError.changed(_, let previous, let current) {
            XCTAssertEqual(previous, different)
            XCTAssertEqual(current, presented)
        }
        await service.disconnect()
        let logAfter = try String(contentsOfFile: fixture.directory + "/sshd.log", encoding: .utf8)
        let appended = String(logAfter.dropFirst(logBefore.count))
        XCTAssertFalse(appended.contains("Failed publickey"), "Host-key rejection must precede user authentication")
        XCTAssertFalse(appended.contains("Accepted publickey"), "Host-key rejection must precede user authentication")
    }

    func testCancellationAndDeadlineCloseSilentHandshakeSocket() async throws {
        let fixture = try OpenSSHFixture()
        let stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Silent handshake")
        let baseProfile = try await stores.profile(identity: identity)
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeSucceededVoidFuture()
            }.bind(host: "127.0.0.1", port: 0).get()
        defer { listener.close(promise: nil) }
        var profile = baseProfile
        profile.port = try XCTUnwrap(listener.localAddress?.port)
        let service = stores.service(timeoutSeconds: 1)
        let task = Task { try await service.listDirectory(profile: profile, path: fixture.files) }
        try await Task.sleep(nanoseconds: 150_000_000)
        let cancelledAt = Date()
        task.cancel()
        // Start a new request before the cancelled handshake has drained. It must
        // get a fresh socket, not inherit the cancelled pending connection task.
        let timedAt = Date()
        let refresh = Task { try await service.listDirectory(profile: profile, path: fixture.files) }
        do { _ = try await task.value; XCTFail("Cancelled handshake must not succeed") }
        catch { XCTAssertTrue(error is CancellationError, "Expected cancellation, got \(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 2)
        do {
            _ = try await refresh.value
            XCTFail("Silent handshake must time out")
        } catch RemoteFileError.timedOut { }
        XCTAssertLessThan(Date().timeIntervalSince(timedAt), 2.5)
        await service.disconnect()
    }

    /// CI saw the 1,000-entry listing exceed its deadline while the fixture server answered slowly; the
    /// client kept eight READDIRs outstanding. A server that stops answering mid-session must fail as
    /// `timedOut` within the listing's deadline, not hang or surface a transport error.
    func testStalledServerRepliesFailTheListingAsTimedOut() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Stalled replies")
        await service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(1))
        let before = await service.metrics()
        XCTAssertTrue(proxy.hasConnectedClient)
        proxy.stallReplies()
        let started = ContinuousClock.now
        do {
            _ = try await service.listDirectory(profile: profile, path: fixture.files + "/thousand")
            XCTFail("A listing whose replies never arrive must not succeed")
        } catch RemoteFileError.timedOut {
        }
        let elapsed = ContinuousClock.now - started
        XCTAssertGreaterThanOrEqual(elapsed, .seconds(9), "Only the deadline ends a listing that is still waiting")
        XCTAssertLessThan(elapsed, .seconds(20), "The deadline must end the listing rather than wait for the server")
        XCTAssertGreaterThan(proxy.heldReplyBytes, 0, "The server answered the listing, but its replies were held")
        try await waitUntil("The shared channel never answered CLOSE, so its socket must close locally", within: .seconds(4)) { !proxy.hasConnectedClient }
        proxy.resumeReplies()
        let retry = try await service.listDirectory(profile: profile, path: fixture.files + "/docs")
        XCTAssertTrue(retry.entries.contains { $0.name == "source.md" })
        let after = await service.metrics()
        XCTAssertEqual(after.connections, before.connections + 1, "Retry must replace the dead SSH session")
    }

    /// A deadline asks the shared SFTP channel to close, but the timed-out work holds it until the
    /// server confirms. The next operation reused that half-closed channel and failed at once with
    /// NIO's "Output closed"; it must open a fresh channel on the same connection instead.
    func testDeadlineRetiresTheSharedChannelBeforeTheNextOperation() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Deadline retirement")
        let before = await service.metrics()
        // One reply arrives first: a connection that has sent nothing at all is replaced, not reused
        // (`SilentConnectionSFTPIntegrationTests`).
        proxy.stallReplies(afterNext: true)
        do {
            _ = try await service.listDirectory(profile: profile, path: fixture.files + "/thousand")
            XCTFail("A listing whose replies never arrive must not succeed")
        } catch RemoteFileError.timedOut {
        }
        // The server answers again before the client has seen it confirm the abandoned channel's close.
        proxy.resumeReplies()
        let listing = try await service.listDirectory(profile: profile, path: fixture.files + "/docs")
        XCTAssertTrue(listing.entries.contains { $0.name == "source.md" })
        let after = await service.metrics()
        XCTAssertEqual(after.connections, before.connections, "Only the channel is replaced, not the SSH connection")
        XCTAssertEqual(after.sftpChannels, before.sftpChannels + 1)
    }

    /// A cancelled caller returns before the deadline; the deadline must still retire the channel.
    func testAbandonedOperationsDeadlineRetiresTheSharedChannel() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Abandoned deadline")
        await service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(15))
        let before = await service.metrics()
        proxy.stallReplies()
        let abandoned = Task { try await service.listDirectory(profile: profile, path: fixture.files + "/empty") }
        try await proxy.waitForHeldReplies()
        abandoned.cancel()
        do { _ = try await abandoned.value; XCTFail("A cancelled listing must not succeed") }
        catch { XCTAssertTrue(error is CancellationError, "Expected cancellation, got \(error)") }
        // Past the abandoned listing's 10-second deadline, with margin for a loaded runner.
        try await Task.sleep(for: .seconds(12))
        proxy.resumeReplies()
        let listing = try await service.listDirectory(profile: profile, path: fixture.files + "/docs")
        XCTAssertTrue(listing.entries.contains { $0.name == "source.md" })
        let after = await service.metrics()
        XCTAssertEqual(after.connections, before.connections, "Only the channel is replaced, not the SSH connection")
        XCTAssertEqual(after.sftpChannels, before.sftpChannels + 1)
    }

    /// A server process ending mid-listing surfaced NIO's raw "Already closed". It must read as an
    /// ended connection, at once rather than at the deadline, and a refresh must reconnect.
    func testDroppedConnectionReportsTheEndedSessionAndReconnects() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Dropped connection")
        let before = await service.metrics()
        proxy.stallReplies(afterNext: true) // Unanswered, it would be asked again on a new connection.
        let listing = Task { try await service.listDirectory(profile: profile, path: fixture.files + "/thousand") }
        try await proxy.waitForHeldReplies()
        let dropped = ContinuousClock.now
        proxy.dropConnections()
        do {
            _ = try await listing.value
            XCTFail("A listing whose connection ended must not succeed")
        } catch RemoteFileError.connectionEnded { }
        XCTAssertLessThan(ContinuousClock.now - dropped, .seconds(5), "A closed connection must not wait for the deadline")
        proxy.resumeReplies()
        let refreshed = try await service.listDirectory(profile: profile, path: fixture.files + "/docs")
        XCTAssertTrue(refreshed.entries.contains { $0.name == "source.md" })
        let after = await service.metrics()
        XCTAssertEqual(after.connections, before.connections + 1, "The refresh opens a new SSH connection")
    }

    /// A file large enough that a transfer is still reading when the proxy starts holding replies.
    private func stallFixtureFile(_ fixture: OpenSSHFixture) throws -> String {
        let path = fixture.files + "/stall-" + UUID().uuidString + ".bin"
        try Data((0..<8_388_608).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) }).write(to: URL(fileURLWithPath: path))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }

    /// Holds the server's replies once the first file bytes arrive, as when a phone loses its
    /// network mid-transfer: the socket stays open, but nothing more is answered.
    private func stallAfterFirstBytes(_ proxy: ReplyStallingProxy) -> DownloadProgressHandler {
        let stalled = LockedTestFlag()
        return { update in
            if update.receivedBytes > 0, stalled.setOnce() { proxy.stallReplies() }
        }
    }

    /// A regression would otherwise wait for TCP to give up. Dropping the proxy's sockets after
    /// `limit` turns that into a fast failure of the elapsed-time assertion instead of a hang.
    private func watchdog(_ proxy: ReplyStallingProxy, after limit: Duration = .seconds(20)) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(for: limit) } catch { return }
            proxy.dropConnections()
        }
    }

    /// On a physical iPhone in Airplane Mode a managed download showed no failure until the
    /// network returned, despite its idle limit: the expired transfer waited for the server to
    /// confirm its SFTP channel's close. It must fail at the limit plus the close grace period.
    func testStalledManagedDownloadFailsAtItsIdleLimitWithoutWaitingForTheNetwork() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Stalled managed download")
        await service.setTransferTimings(idle: .seconds(2), closeGrace: .seconds(1))
        let source = try stallFixtureFile(fixture)
        let destination = temporaryURL()
        let before = await service.metrics()
        let guardTask = watchdog(proxy)
        let started = ContinuousClock.now
        do {
            _ = try await service.downloadManagedFile(profile: profile, path: source, allowedRoot: fixture.files,
                destination: destination, limit: 16_777_216, progress: stallAfterFirstBytes(proxy))
            XCTFail("A transfer whose replies stop must not succeed")
        } catch RemoteFileError.timedOut {
        } catch {
            XCTFail("Expected the idle limit to report a timeout, got \(error)")
        }
        guardTask.cancel()
        let elapsed = ContinuousClock.now - started
        XCTAssertGreaterThan(proxy.heldReplyBytes, 0, "The server kept answering, but its replies were held")
        XCTAssertLessThan(elapsed, .seconds(10), "The idle limit plus the close grace must end the transfer, not the network")
        proxy.resumeReplies()
        let listing = try await service.listDirectory(profile: profile, path: fixture.files)
        XCTAssertFalse(listing.entries.isEmpty)
        let after = await service.metrics()
        XCTAssertEqual(after.connections, before.connections + 1, "The closed socket is replaced by a new connection")
    }

    /// A folder save stalled by a dead network took three minutes to fail: each file had a fixed 180-second
    /// deadline. A file now fails at the same idle limit as a managed download, and nothing is published.
    func testStalledFolderSaveFailsAtTheIdleLimit() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Stalled folder save")
        await service.setTransferTimings(idle: .seconds(2), closeGrace: .seconds(1))
        let source = try stallFixtureFile(fixture)
        let folder = URL(fileURLWithPath: source).deletingPathExtension().path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        try FileManager.default.moveItem(atPath: source, toPath: folder + "/large.bin")
        addTeardownBlock { try? FileManager.default.removeItem(atPath: folder) }
        let store = try OfflineFileStore(directory: temporaryURL())
        addTeardownBlock { await store.cancelAndDrain() }
        let stalled = LockedTestFlag()
        let guardTask = watchdog(proxy)
        let started = ContinuousClock.now
        do {
            // Once the folder is listed, before its file's transfer: on loopback the file would finish first.
            _ = try await store.pinFolder(profile: profile, path: folder, service: service, progress: { update in
                if update.folders > 0, stalled.setOnce() { proxy.stallReplies() }
            })
            XCTFail("A save whose replies stop must not succeed")
        } catch {
            XCTAssertTrue("\(error)".contains("timedOut"), "Expected the idle limit to report a timeout, got \(error)")
        }
        guardTask.cancel()
        let elapsed = ContinuousClock.now - started
        XCTAssertTrue(stalled.isSet, "The replies were held during the save")
        XCTAssertLessThan(elapsed, .seconds(10), "The idle limit plus the close grace must end the save, not 180 seconds")
        await store.cancelAndDrain()
        let pins = await store.snapshot()
        XCTAssertTrue(pins.isEmpty, "A failed save publishes no partial copy")
        proxy.resumeReplies()
        let listing = try await service.listDirectory(profile: profile, path: folder)
        XCTAssertEqual(listing.entries.map(\.name), ["large.bin"])
    }

    /// Retried managed downloads restarted from byte zero after a dead network on the iPhone.
    /// The kept bytes are continued only while the server's file keeps its size and modification
    /// time and the kept bytes still end with the server's bytes; otherwise the transfer restarts.
    func testInterruptedManagedDownloadContinuesOnlyWhileTheRemoteFileIsUnchanged() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Resumed managed download")
        await service.setTransferTimings(idle: .seconds(2), closeGrace: .seconds(1))
        let source = try stallFixtureFile(fixture)
        let original = try Data(contentsOf: URL(fileURLWithPath: source))
        let destination = temporaryURL()
        let starts = ResumeStartRecorder()
        let record: ManagedDownloadStartHandler = { await starts.record(version: $0, offset: $1) }
        func download(resuming version: RemoteFileVersion?, progress: @escaping DownloadProgressHandler = { _ in }) async throws {
            _ = try await service.downloadManagedFile(profile: profile, path: source, allowedRoot: fixture.files, destination: destination,
                limit: 16_777_216, resumeVersion: version, started: record, progress: progress)
        }

        let guardTask = watchdog(proxy)
        do {
            try await download(resuming: nil, progress: stallAfterFirstBytes(proxy))
            XCTFail("A transfer whose replies stop must not succeed")
        } catch RemoteFileError.timedOut {}
        guardTask.cancel()
        proxy.resumeReplies()
        // The transfers below must succeed: give them production's idle and close allowances.
        await service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(5))
        let kept = try Data(contentsOf: destination)
        XCTAssertGreaterThan(kept.count, 0)
        XCTAssertLessThan(kept.count, original.count)
        XCTAssertEqual(kept, original.prefix(kept.count), "Kept bytes are a prefix of the server's file")
        let recorded = await starts.values
        let first = try XCTUnwrap(recorded.first)
        let version = try XCTUnwrap(first.version)
        XCTAssertEqual(first.offset, 0)
        XCTAssertEqual(version.size, UInt64(original.count))

        let before = await service.metrics()
        try await download(resuming: version)
        let after = await service.metrics()
        var last = await starts.values.last
        XCTAssertEqual(last?.offset, UInt64(kept.count), "An unchanged file continues from the kept bytes")
        XCTAssertEqual(last?.version, version)
        XCTAssertEqual(try Data(contentsOf: destination), original)
        // The overlap check's read is separate; streamed file bytes are only the missing ones.
        XCTAssertEqual(after.bytesReceived - before.bytesReceived, original.count - kept.count)

        // Kept bytes that no longer end with the server's bytes are not trusted.
        var altered = kept; altered[altered.count - 1] ^= 0xFF
        try altered.write(to: destination)
        try await download(resuming: version)
        last = await starts.values.last
        XCTAssertEqual(last?.offset, 0)
        XCTAssertEqual(try Data(contentsOf: destination), original)

        // A different modification time means a different file, even at the same size.
        try kept.write(to: destination)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: source)
        try await download(resuming: version)
        last = await starts.values.last
        XCTAssertEqual(last?.offset, 0)
        XCTAssertNotEqual(last?.version, version)
        XCTAssertEqual(try Data(contentsOf: destination), original)

        // Kept bytes longer than the server's file are never continued.
        try (original + Data([1])).write(to: destination)
        let current = try XCTUnwrap(last?.version)
        try await download(resuming: current)
        last = await starts.values.last
        XCTAssertEqual(last?.offset, 0)
        XCTAssertEqual(try Data(contentsOf: destination), original)
    }

    /// Cancelling an offline update in Airplane Mode took about three minutes to take effect.
    /// A cancelled dedicated transfer must return once the close grace period has passed.
    func testCancellingAStalledTransferReturnsAfterTheCloseGrace() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Cancelled stalled transfer")
        await service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(1))
        let source = try stallFixtureFile(fixture)
        let root = try await service.listDirectory(profile: profile, path: fixture.files).path
        let destination = temporaryURL()
        let transfer = Task {
            try await service.downloadSnapshotFile(profile: profile, path: root + "/" + RemotePath.name(of: source),
                canonicalRoot: root, destination: destination, limit: 16_777_216, progress: stallAfterFirstBytes(proxy))
        }
        try await proxy.waitForHeldReplies()
        let guardTask = watchdog(proxy)
        let cancelled = ContinuousClock.now
        transfer.cancel()
        do {
            _ = try await transfer.value
            XCTFail("A cancelled transfer must not succeed")
        } catch {
            XCTAssertTrue(error is CancellationError, "Expected cancellation, got \(error)")
        }
        guardTask.cancel()
        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(6),
                          "Cancellation must not wait for the server to confirm the channel's close")
        proxy.resumeReplies()
        let listing = try await service.listDirectory(profile: profile, path: fixture.files)
        XCTAssertFalse(listing.entries.isEmpty, "Browsing reconnects after the socket was closed")
    }

    /// The socket is closed only when the polite close cannot drain: a cancelled transfer whose
    /// server still answers keeps the SSH connection for the next operation.
    func testCancellingAnAnsweredTransferKeepsTheConnection() async throws {
        let (fixture, _, service, profile) = try await connectedThroughProxy(name: "Cancelled answered transfer")
        await service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(2))
        let source = try stallFixtureFile(fixture)
        let destination = temporaryURL()
        let before = await service.metrics()
        let started = LockedFlag()
        let transfer = Task {
            try await service.downloadManagedFile(profile: profile, path: source, allowedRoot: fixture.files,
                destination: destination, limit: 16_777_216, progress: { update in
                    if update.receivedBytes > 0 { started.set() }
                })
        }
        while !started.isSet { try await Task.sleep(for: .milliseconds(5)) }
        transfer.cancel()
        _ = try? await transfer.value
        // Past the grace period: a needless hard close would have happened by now.
        try await Task.sleep(for: .seconds(3))
        _ = try await service.listDirectory(profile: profile, path: fixture.files)
        let after = await service.metrics()
        XCTAssertEqual(after.connections, before.connections, "An answered close must not replace the connection")
    }

    /// Reads and listings return before CLOSE is answered. The channel must still end up reused, with
    /// no handle left open, however many of them overlap.
    func testAnswersWithoutWaitingForCloseStillCloseEveryHandleAndKeepTheChannel() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Deferred close")
        let expected = try Data(contentsOf: URL(fileURLWithPath: fixture.files + "/large-report.md"))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<40 {
                group.addTask {
                    let bytes = try await service.readFile(profile: profile, path: fixture.files + "/large-report.md", limit: 1 << 20)
                    XCTAssertEqual(bytes, expected)
                }
                group.addTask {
                    let listed = try await service.listDirectory(profile: profile, path: fixture.files + "/thousand")
                    XCTAssertEqual(listed.entries.count, 1_000)
                }
            }
            try await group.waitForAll()
        }
        for _ in 0..<300 { _ = try await service.readFile(profile: profile, path: fixture.files + "/report.md", limit: 4_096) }
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.sftpChannels, 1, "No close failed, so the first channel stayed in use")
    }

    func testSilentSharedChannelAndDeferredCloseForceSocketTeardownAfterGrace() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        addTeardownBlock { try? await group.shutdownGracefully() }
        let loop = group.next()
        for deferred in [false, true] {
            let reply = loop.makePromise(of: Void.self)
            let channel = LockedCount(), socket = LockedCount()
            let grace = Duration.milliseconds(100)
            let started = ContinuousClock.now
            let closeSocket: @Sendable () -> Void = {
                XCTAssertEqual(channel.value, 1)
                socket.increment()
                reply.fail(ChannelError.ioOnClosedChannel)
            }
            // A missing fallback must fail the test rather than leave it waiting for TCP.
            let watchdog = loop.scheduleTask(in: .seconds(3)) { reply.fail(ChannelError.ioOnClosedChannel) }
            defer { watchdog.cancel() }
            if deferred {
                let ok = await DeferredCloses.succeeded([reply.futureResult], within: .zero, grace: grace,
                                                        closeSession: closeSocket) { channel.increment() }
                XCTAssertFalse(ok)
            } else {
                do {
                    try await SFTPRemoteFileService.sharedDeadline(seconds: 0, grace: grace,
                        closeChannel: { channel.increment(); return true }, closeSession: closeSocket) {
                        try await reply.futureResult.get()
                    }
                    XCTFail("Expected the shared request to time out")
                } catch RemoteFileError.timedOut {}
                XCTAssertEqual(channel.value, 1, "The open channel is retired before Retry")
                _ = try? await reply.futureResult.get()
            }
            XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, grace)
            XCTAssertEqual(socket.value, 1, "An unanswered channel close must retire the SSH session")
        }
    }

    /// A channel stays reusable only if every deferred close succeeded, within a deadline.
    func testDeferredClosesSucceedOnlyIfAllOfThemDidInTime() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        addTeardownBlock { try? await group.shutdownGracefully() }
        let loop = group.next()
        struct Refused: Error {}
        let unexpected: @Sendable () -> Void = { XCTFail("Nothing was left unanswered") }
        let empty = DeferredCloses()
        let none = await DeferredCloses.succeeded(empty.take(), within: .seconds(60), grace: .seconds(1), closeSession: unexpected, onTimeout: unexpected)
        XCTAssertTrue(none)
        let closes = DeferredCloses()
        closes.add(loop.makeSucceededFuture(()))
        closes.add(loop.makeFailedFuture(Refused()))
        let mixed = closes.take()
        XCTAssertEqual(mixed.count, 2)
        XCTAssertTrue(closes.take().isEmpty, "Taken once")
        let failed = await DeferredCloses.succeeded(mixed, within: .seconds(60), grace: .seconds(1), closeSession: unexpected, onTimeout: unexpected)
        XCTAssertFalse(failed)
        let succeeded = await DeferredCloses.succeeded([loop.makeSucceededFuture(()), loop.makeSucceededFuture(())], within: .seconds(60), grace: .seconds(1), closeSession: unexpected, onTimeout: unexpected)
        XCTAssertTrue(succeeded)

        // A close the server never answers: closing the channel is what ends the wait.
        let unanswered = loop.makePromise(of: Void.self)
        let closed = LockedCount()
        let timedOut = await DeferredCloses.succeeded([unanswered.futureResult], within: .milliseconds(50), grace: .milliseconds(50), closeSession: unexpected) {
            closed.increment()
            unanswered.fail(Refused())
        }
        XCTAssertFalse(timedOut)
        XCTAssertEqual(closed.value, 1)

        // An answer after the channel was closed doesn't make it reusable again.
        let late = loop.makePromise(of: Void.self)
        let lateClosed = LockedCount()
        let lateResult = await DeferredCloses.succeeded([late.futureResult], within: .milliseconds(50), grace: .milliseconds(50), closeSession: unexpected) {
            lateClosed.increment()
            late.succeed(())
        }
        XCTAssertFalse(lateResult)
        XCTAssertEqual(lateClosed.value, 1)
    }

    /// A very large folder may outlast one deadline, but only while replies keep coming.
    func testDeadlineWaitsWhileAnOperationIsStillReceivingAndNotAfter() async throws {
        let progress = DeadlineExtension(), started = ContinuousClock.now
        let kept = try await SFTPRemoteFileService.detachedDeadline(seconds: 1, extending: progress, onTimeout: { XCTFail("Replies kept coming") }) { () -> Int in
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(200))
                progress.record()
            }
            return 7
        }
        XCTAssertEqual(kept, 7)
        XCTAssertGreaterThan(started.duration(to: .now), .seconds(2), "Well past one deadline")

        let stalled = DeadlineExtension(), fired = LockedCount()
        do {
            _ = try await SFTPRemoteFileService.detachedDeadline(seconds: 1, extending: stalled, onTimeout: { fired.increment() }) { () -> Int in
                stalled.record()
                try await Task.sleep(for: .seconds(60))
                return 0
            }
            XCTFail("Replies stopped, so the deadline must fire")
        } catch RemoteFileError.timedOut {}
        XCTAssertEqual(fired.value, 1)
    }

    func testListingHandsOverPartialRowsAndCompletes() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Partial rows")
        let partials = LockedList<DirectorySnapshot>()
        let final = try await service.listDirectory(profile: profile, path: fixture.files + "/thousand") { partials.add($0) }
        let seen = partials.values
        XCTAssertGreaterThan(seen.count, 1, "OpenSSH answers about 100 names at a time")
        XCTAssertEqual(zip(seen, seen.dropFirst()).filter { $0.0.entries.count >= $0.1.entries.count }.count, 0, "Each holds more than the last")
        XCTAssertTrue(seen.allSatisfy { $0.path == final.path }, "Already canonical")
        XCTAssertEqual(seen.last?.entries.map(\.path), final.entries.map(\.path), "The last has everything, in the same order")
        XCTAssertEqual(Set(final.entries.map(\.name)).count, 1_000)
        XCTAssertFalse(final.entries.contains { $0.name == "." || $0.name == ".." })

        // Links arrive unresolved, then resolved in the result.
        let linked = LockedList<DirectorySnapshot>()
        let result = try await service.listDirectory(profile: profile, path: fixture.files) { linked.add($0) }
        let link = "report-link.md"
        XCTAssertNil(linked.values.last?.entries.first { $0.name == link }?.link)
        XCTAssertEqual(result.entries.first { $0.name == link }?.linkTarget?.path, fixture.files + "/report.md")

        // A failure is the same failure with or without anyone listening.
        do {
            _ = try await service.listDirectory(profile: profile, path: fixture.files + "/does-not-exist") { _ in XCTFail("No rows to hand over") }
            XCTFail("A missing folder must fail")
        } catch RemoteFileError.notFound {}
        _ = try await service.listDirectory(profile: profile, path: fixture.files)
    }

    func testAWalkKeepsToItsOwnChannelAndLeavesLinksUnresolvedUntilAsked() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Walk channel")
        _ = try await service.listDirectory(profile: profile, path: fixture.files)
        let walked = try await service.listDirectoryForWalk(profile: profile, path: fixture.files)
        let unresolved = try XCTUnwrap(walked.entries.first { $0.name == "report-link.md" })
        XCTAssertEqual(unresolved.kind, .symlink)
        XCTAssertNil(unresolved.link)
        let resolved = try await service.resolvingLinks(in: [unresolved], profile: profile)
        XCTAssertEqual(resolved.first?.linkTarget?.path, fixture.files + "/report.md")
        _ = try await service.listDirectoryForWalk(profile: profile, path: fixture.files + "/docs")
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.sftpChannels, 2, "One for browsing and one for walks, each reused")
    }

    /// A folder search finds names through symbolic links' rows as before, describing where each leads.
    func testSubfolderSearchDescribesMatchingLinks() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Search links")
        var found: [RemoteEntry] = []
        for try await update in RemoteFolderSearch.names(matching: "report-link", below: fixture.files, profile: profile, service: service, includeHidden: false) {
            found += update.matches
        }
        XCTAssertEqual(found.map(\.name), ["report-link.md"])
        XCTAssertEqual(found.first?.linkTarget?.path, fixture.files + "/report.md")
    }

    /// Unlike TreeService's fail-once error, every outcome here comes from the real adapter and
    /// OpenSSH. Hold replies before OPENDIR completes, stagger three peers behind the first listing,
    /// then release replies as that first deadline closes their shared channel. The peers still
    /// have time left on their own deadlines, so they must exercise connection-ended recovery.
    func testSubfolderSearchRecoversListingsInterruptedByAPeersDeadline() async throws {
        let (fixture, proxy, service, profile) = try await connectedThroughProxy(name: "Search timeout cascade")
        let files = FileManager.default, root = fixture.files + "/search-timeout-" + UUID().uuidString
        let folders = ["a-stalled", "b-peer", "c-peer", "d-peer", "z-later/deep"]
        for folder in folders {
            try files.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
            XCTAssertTrue(files.createFile(atPath: root + "/" + folder + "/needle.txt", contents: Data()))
        }
        XCTAssertTrue(files.createFile(atPath: root + "/needle-top.txt", contents: Data()))
        defer { proxy.resumeReplies(); try? files.removeItem(atPath: root) }
        let before = await service.metrics()
        let observed = StaggeredSearchListings(service: service, proxy: proxy, root: root)
        var found: [String] = [], final: RemoteFolderSearch.Update?
        for try await update in RemoteFolderSearch.names(matching: "needle", below: root, profile: profile, service: observed,
                                                         includeHidden: false, limits: .init(concurrentListings: 4, concurrentListingLimit: 4)) {
            found += update.matches.map { String($0.path.dropFirst(root.count + 1)) }
            if update.isFinished { final = update }
        }
        XCTAssertEqual(found, ["needle-top.txt", "b-peer/needle.txt", "c-peer/needle.txt", "d-peer/needle.txt", "z-later/deep/needle.txt"],
                       "Keep earlier matches, recover every interrupted peer, and continue to queued descendants in order")
        let result = try XCTUnwrap(final)
        XCTAssertEqual(result.foldersSearched, 6, "Root, three recovered peers, z-later and deep")
        XCTAssertEqual(result.unreadableFolders, 1, "Only the listing whose own deadline fired is skipped")
        XCTAssertNil(result.stop)
        let attempts = await observed.attempts, failures = await observed.failures, peak = await observed.peak
        XCTAssertEqual(peak, 4, "All four search listings overlap")
        XCTAssertEqual(attempts[root + "/a-stalled"], 1)
        XCTAssertEqual(failures[root + "/a-stalled"], ["timedOut"])
        for peer in ["b-peer", "c-peer", "d-peer"] {
            XCTAssertEqual(attempts[root + "/" + peer], 2, "Each interrupted peer is retried exactly once")
            XCTAssertEqual(failures[root + "/" + peer], ["connectionEnded"], "Exercise real mapped transport failures, not injected errors")
        }
        let after = await service.metrics()
        XCTAssertEqual(after.connections, before.connections, "Recovery keeps the authenticated SSH connection")
        XCTAssertGreaterThan(after.sftpChannels, before.sftpChannels, "Recovery replaces the retired SFTP channel")
        let refreshed = try await service.listDirectory(profile: profile, path: root + "/b-peer")
        XCTAssertEqual(refreshed.entries.map(\.name), ["needle.txt"], "Foreground browsing works after recovery")
    }

    func testCancellingOneRequestLeavesTheConnectionToTheOthers() async throws {
        for cancelled in [0, 1] {
            let (fixture, proxy, service, profile) = try await connectingThroughProxy(name: "Shared attempt \(cancelled)")
            var requests: [Task<DirectorySnapshot, Error>] = []
            for index in 0..<2 {
                requests.append(Task { try await service.listDirectory(profile: profile, path: fixture.files) })
                try await waitForConnectionWaiters(index + 1, service: service)
            }
            try await proxy.waitForHeldReplies()
            requests[cancelled].cancel()
            // The server still hasn't answered, so this returns only if cancelling doesn't wait for it.
            do { _ = try await requests[cancelled].value; XCTFail("A cancelled request must not succeed") }
            catch { XCTAssertTrue(error is CancellationError, "Expected cancellation, got \(error)") }
            try await waitForConnectionWaiters(1, service: service)
            XCTAssertTrue(proxy.hasConnectedClient, "The other request still needs the connection")
            proxy.resumeReplies()
            let listing = try await requests[1 - cancelled].value
            XCTAssertFalse(listing.entries.isEmpty)
            _ = try await service.listDirectory(profile: profile, path: fixture.files)
            let metrics = await service.metrics()
            XCTAssertEqual(metrics.connections, 1, "One connection serves both requests and the next one")
        }
    }

    func testCancellingEveryRequestClosesTheConnectionBeingOpened() async throws {
        let (fixture, proxy, service, profile) = try await connectingThroughProxy(name: "Abandoned attempt")
        var requests: [Task<DirectorySnapshot, Error>] = []
        for index in 0..<2 {
            requests.append(Task { try await service.listDirectory(profile: profile, path: fixture.files) })
            try await waitForConnectionWaiters(index + 1, service: service)
        }
        try await proxy.waitForHeldReplies()
        requests.forEach { $0.cancel() }
        for request in requests {
            do { _ = try await request.value; XCTFail("A cancelled request must not succeed") }
            catch { XCTAssertTrue(error is CancellationError, "Expected cancellation, got \(error)") }
        }
        try await waitUntil("Nobody is waiting, so the socket must close", within: .seconds(10)) { !proxy.hasConnectedClient }
        proxy.resumeReplies()
        _ = try await service.listDirectory(profile: profile, path: fixture.files)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1, "The next request opens its own connection")
    }

    func testDisconnectEndsAConnectionAttemptForEveryRequest() async throws {
        let (fixture, _, service, profile) = try await connectingThroughProxy(name: "Disconnected attempt")
        var requests: [Task<DirectorySnapshot, Error>] = []
        for index in 0..<2 {
            requests.append(Task { try await service.listDirectory(profile: profile, path: fixture.files) })
            try await waitForConnectionWaiters(index + 1, service: service)
        }
        await service.disconnect()
        for request in requests {
            do { _ = try await request.value; XCTFail("Disconnect must end the attempt") }
            catch { XCTAssertTrue(error is CancellationError, "Expected cancellation, got \(error)") }
        }
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 0)
    }

    private func waitForConnectionWaiters(_ count: Int, service: SFTPRemoteFileService) async throws {
        try await waitUntil("\(count) callers waiting for a connection") { await service.connectionWaiterCount == count }
    }

    /// A service already connected through a `ReplyStallingProxy`, with a deadline long enough for a
    /// loaded runner's handshake; only the stalled operations should reach it.
    private func connectedThroughProxy(name: String) async throws
        -> (OpenSSHFixture, ReplyStallingProxy, SFTPRemoteFileService, ConnectionProfile) {
        let (fixture, proxy, service, profile) = try await connectingThroughProxy(name: name, timeoutSeconds: 10)
        proxy.resumeReplies()
        _ = try await service.listDirectory(profile: profile, path: fixture.files)
        return (fixture, proxy, service, profile)
    }

    /// Not connected yet: the server's replies are held, so a connection attempt lasts until they are resumed.
    private func connectingThroughProxy(name: String, timeoutSeconds: UInt64 = 60) async throws
        -> (OpenSSHFixture, ReplyStallingProxy, SFTPRemoteFileService, ConnectionProfile) {
        let fixture = try OpenSSHFixture()
        let stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: name)
        try fixture.authorize(key.publicKey)
        let proxy = try await ReplyStallingProxy.start(target: fixture.port)
        addTeardownBlock { await proxy.stop() }
        var profile = try await stores.profile(identity: key)
        profile.port = proxy.port
        try await stores.trustFixtureHost(port: proxy.port)
        proxy.stallReplies()
        let service = stores.service(timeoutSeconds: timeoutSeconds)
        addTeardownBlock { await service.disconnect() }
        return (fixture, proxy, service, profile)
    }

    #if os(macOS)
    func testSharedChannelReleasesHandlesRevalidatesAndRetiresAfterFailures() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Shared channel")
        // Each listing must close its directory handle: a reused channel would otherwise hold them all.
        for _ in 0..<50 { _ = try await service.listDirectory(profile: profile, path: fixture.files + "/empty") }
        XCTAssertEqual(try Self.openDescriptors(on: fixture.files + "/empty"), 0)
        let large = try await service.readFile(profile: profile, path: fixture.files + "/large-report.md", limit: 2_097_152)
        XCTAssertEqual(large, try Data(contentsOf: URL(fileURLWithPath: fixture.files + "/large-report.md")))
        _ = try await service.resolveEntry(profile: profile, path: fixture.files + "/report-link.md")
        var metrics = await service.metrics()
        XCTAssertEqual(metrics.sftpChannels, 1, "Successful short operations must share one SFTP channel")

        let filename = fixture.files + "/versioned.md"
        try Data("first".utf8).write(to: URL(fileURLWithPath: filename))
        defer { try? FileManager.default.removeItem(atPath: filename) }
        guard case .contents(let first, let version?) = try await service.readFileIfChanged(
            profile: profile, path: filename, allowedRoot: nil, limit: 1024, since: nil) else { return XCTFail("First read must transfer a version") }
        XCTAssertEqual(first, Data("first".utf8))
        let before = await service.metrics().bytesReceived
        guard case .unchanged = try await service.readFileIfChanged(
            profile: profile, path: filename, allowedRoot: fixture.files, limit: 1024, since: version) else { return XCTFail("Unchanged file must not transfer") }
        let after = await service.metrics().bytesReceived
        XCTAssertEqual(after, before)
        try Data("second".utf8).write(to: URL(fileURLWithPath: filename))
        try FileManager.default.setAttributes([.modificationDate: version.modifiedAt.addingTimeInterval(5)], ofItemAtPath: filename)
        guard case .contents(let second, _) = try await service.readFileIfChanged(
            profile: profile, path: filename, allowedRoot: nil, limit: 1024, since: version) else { return XCTFail("Changed file must transfer") }
        XCTAssertEqual(second, Data("second".utf8))

        do {
            _ = try await service.readFile(profile: profile, path: fixture.files + "/removed.txt", limit: 1024)
            XCTFail("Missing remote file must fail")
        } catch RemoteFileError.notFound { }
        let cancelled = Task { try await service.readFile(profile: profile, path: fixture.files + "/large-report.md", limit: 2_097_152) }
        cancelled.cancel()
        _ = try? await cancelled.value
        let listing = try await service.listDirectory(profile: profile, path: fixture.files)
        XCTAssertTrue(listing.entries.contains { $0.name == "report.md" })
        metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertLessThanOrEqual(metrics.sftpChannels, 3, "A failed or cancelled operation retires only its channel")
        XCTAssertGreaterThanOrEqual(metrics.sftpChannels, 2)
    }

    func testSubfolderSearchWalksTheTreeOnOneConnectionAndSkipsLockedHiddenAndLinkedFolders() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Subfolder search")
        let files = FileManager.default, root = fixture.files + "/search-" + UUID().uuidString
        for folder in ["a/b/c", "a/Needle folder", ".cache", "locked"] {
            try files.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
        }
        for file in ["needle-top.md", "a/other.txt", "a/b/c/needle-deep.txt", ".cache/needle-hidden.txt", "locked/needle-locked.txt"] {
            XCTAssertTrue(files.createFile(atPath: root + "/" + file, contents: Data()))
        }
        try files.createSymbolicLink(atPath: root + "/needle-link", withDestinationPath: "a")
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: root + "/locked")
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root + "/locked")
            try? files.removeItem(atPath: root)
        }
        let canonical = try await service.listDirectory(profile: profile, path: root).path

        var found: [String] = [], final: RemoteFolderSearch.Update?
        for try await update in RemoteFolderSearch.names(matching: "NEEDLE", below: root, profile: profile,
                                                         service: service, includeHidden: false) {
            found += update.matches.map { String($0.path.dropFirst(canonical.count + 1)) }
            if update.isFinished { final = update }
        }
        XCTAssertEqual(Set(found), ["needle-top.md", "needle-link", "a/Needle folder", "a/b/c/needle-deep.txt"])
        XCTAssertEqual(found.count, 4, "The link to a is matched but not followed, so nothing is found twice")
        XCTAssertEqual(final?.foldersSearched, 5, "The folder, a, a/b, a/Needle folder and a/b/c")
        XCTAssertEqual(final?.unreadableFolders, 1, "The locked folder is counted and skipped")
        XCTAssertNil(final?.stop)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
    }

    func testBackgroundListingNeverConnectsAndNeverReplacesAnotherSession() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Background listing")
        let folder = fixture.files + "/thousand"
        let idle = try await service.listDirectoryInBackground(profile: profile, path: folder)
        XCTAssertNil(idle, "Without a session there's nothing to list over, and none may be opened")
        var connections = await service.metrics().connections
        XCTAssertEqual(connections, 0)
        let shown = try await service.listDirectory(profile: profile, path: fixture.files)
        let background = try await service.listDirectoryInBackground(profile: profile, path: folder)
        XCTAssertEqual(background?.entries.count, 1000)
        let other = ConnectionProfile(name: "Other", host: profile.host, port: profile.port, username: profile.username + "-other",
                                      identityID: profile.identityID, startingDirectory: "/")
        let elsewhere = try await service.listDirectoryInBackground(profile: other, path: folder)
        XCTAssertNil(elsewhere, "Connecting elsewhere would close the session on screen")
        connections = await service.metrics().connections
        XCTAssertEqual(connections, 1, "The open session survives both")
        // Stopping at any moment, including while its channel opens, leaves the session alone.
        for delay in [0, 1, 5, 20, 60] {
            let stopped = Task { try await service.listDirectoryInBackground(profile: profile, path: folder) }
            try await Task.sleep(for: .milliseconds(delay))
            stopped.cancel()
            _ = try? await stopped.value
            let again = try await service.listDirectory(profile: profile, path: fixture.files)
            XCTAssertEqual(again.entries.map(\.name), shown.entries.map(\.name))
        }
        connections = await service.metrics().connections
        XCTAssertEqual(connections, 1, "Foreground browsing keeps its session through every cancellation")
    }

    func testPipelinedListingIsCompleteInServerOrderAndAlwaysClosesItsHandle() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Pipelined listing")
        let folder = fixture.files + "/thousand"
        // OpenSSH answers at most 100 names per READDIR, so this listing pipelines eleven reads.
        let expected = try Self.directoryOrder(folder)
        XCTAssertEqual(expected.count, 1000)
        for _ in 0..<5 {
            let listing = try await service.listDirectory(profile: profile, path: fixture.directory + "/root-alias/thousand")
            XCTAssertEqual(listing.path, folder, "Entries are reported under the canonical path")
            XCTAssertEqual(listing.entries.map(\.name), expected, "Every name once, in the server's readdir order")
            XCTAssertEqual(listing.entries.first?.path, folder + "/" + expected[0])
        }
        XCTAssertEqual(try Self.openDescriptors(on: folder), 0)

        let locked = fixture.files + "/locked"
        try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        defer { try? FileManager.default.removeItem(atPath: locked) }
        do {
            _ = try await service.listDirectory(profile: profile, path: locked)
            XCTFail("An unreadable folder must fail after its path resolves")
        } catch RemoteFileError.permissionDenied { }
        do {
            _ = try await service.listDirectory(profile: profile, path: fixture.files + "/missing-folder")
            XCTFail("A missing folder must fail")
        } catch RemoteFileError.notFound { }
        do {
            _ = try await service.listDirectory(profile: profile, path: fixture.files + "/report.md")
            XCTFail("A file cannot be listed")
        } catch { XCTAssertFalse(error is CancellationError) }
        let empty = try await service.listDirectory(profile: profile, path: fixture.files + "/empty")
        XCTAssertTrue(empty.entries.isEmpty)
        let again = try await service.listDirectory(profile: profile, path: folder)
        XCTAssertEqual(again.entries.map(\.name), expected)
        XCTAssertEqual(try Self.openDescriptors(on: folder), 0)
        XCTAssertEqual(try Self.openDescriptors(on: fixture.files + "/empty"), 0)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
    }

    /// Names in local `readdir` order, the order OpenSSH's sftp-server reads the same folder in.
    private static func directoryOrder(_ path: String) throws -> [String] {
        guard let directory = opendir(path) else { throw POSIXError(.ENOENT) }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    /// Descriptors any process holds on `path`; only the fixture's sftp-server opens this folder.
    private static func openDescriptors(on path: String) throws -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-Fn", path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("n") }.count
    }
    #endif

    #if os(macOS)
    func testListingResolvesLinkTargetsMarksBrokenLinksAndBoundsTheWork() async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Link resolution")
        let fm = FileManager.default
        let folder = fixture.files + "/links-" + UUID().uuidString
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(atPath: folder) }
        try fm.createSymbolicLink(atPath: folder + "/report", withDestinationPath: "../report.md")
        try fm.createSymbolicLink(atPath: folder + "/docs", withDestinationPath: fixture.files + "/docs")
        try fm.createSymbolicLink(atPath: folder + "/missing", withDestinationPath: "nowhere.md")
        try fm.createSymbolicLink(atPath: folder + "/loop-a", withDestinationPath: "loop-b")
        try fm.createSymbolicLink(atPath: folder + "/loop-b", withDestinationPath: "loop-a")
        let listing = try await service.listDirectory(profile: profile, path: folder)
        func entry(_ name: String) throws -> RemoteEntry { try XCTUnwrap(listing.entries.first { $0.name == name }, name) }

        let report = try entry("report")
        XCTAssertEqual(report.kind, .symlink)
        XCTAssertEqual(report.effectiveKind, .file)
        XCTAssertEqual(report.linkTarget?.path, fixture.files + "/report.md")
        let reportSize = try fm.attributesOfItem(atPath: fixture.files + "/report.md")[.size] as? NSNumber
        XCTAssertEqual(report.linkTarget?.size, reportSize?.uint64Value)
        XCTAssertEqual(report.followingLink()?.exportFilename, "report", "Export keeps the link's own name")
        let docs = try entry("docs")
        XCTAssertEqual(docs.effectiveKind, .directory)
        XCTAssertEqual(docs.followingLink()?.path, fixture.files + "/docs")
        for broken in ["missing", "loop-a", "loop-b"] {
            XCTAssertEqual(try entry(broken).link, .broken, broken)
        }

        // Resolution is bounded: later links stay unresolved and still resolve when tapped.
        let many = folder + "/many"
        try fm.createDirectory(atPath: many, withIntermediateDirectories: false)
        for index in 0..<300 { try fm.createSymbolicLink(atPath: many + "/link-\(index)", withDestinationPath: "../../report.md") }
        let crowded = try await service.listDirectory(profile: profile, path: many)
        XCTAssertEqual(crowded.entries.count, 300)
        XCTAssertEqual(crowded.entries.filter { $0.linkTarget != nil }.count, SFTPRemoteFileService.linkResolutionLimit)
        let unresolved = try XCTUnwrap(crowded.entries.first { $0.link == nil })
        let tapped = try await service.resolveEntry(profile: profile, path: unresolved.path)
        XCTAssertEqual(tapped.path, fixture.files + "/report.md")
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
    }
    #endif

    func testCancelBeforeConnectDoesNotAuthenticate() async throws {
        let fixture = try OpenSSHFixture()
        let stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Cancelled")
        let profile = try await stores.profile(identity: identity)
        let service = stores.service()
        let task = Task { try await service.listDirectory(profile: profile, path: fixture.files) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled work must not succeed") }
        catch is CancellationError { }
        await service.disconnect()
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 0)
    }
}

/// Hooks into a folder save's file transfers: when each starts, numbered in start order, and at its first report.
private final class OfflineSaveHook: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    /// Set before the save starts.
    var onStart: (@Sendable (Int, String) async -> Void)?
    /// After a folder's listing has come back, before the save sees it.
    var onListed: (@Sendable (String) async -> Void)?
    var onFirstProgress: (@Sendable (Int) async -> Void)?
    func next() -> Int { lock.lock(); defer { lock.unlock() }; calls += 1; return calls }
}

private final class SavingTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<OfflineFolderPin, Error>?
    private var cancelled = false
    func set(_ value: Task<OfflineFolderPin, Error>) {
        lock.lock(); task = value; let cancel = cancelled; lock.unlock()
        if cancel { value.cancel() }
    }
    func cancel() { lock.lock(); cancelled = true; let value = task; lock.unlock(); value?.cancel() }
}

private struct HookedOfflineService: RemoteFileService, SnapshotBatchDownloading, BackgroundFolderListing {
    let base: SFTPRemoteFileService
    let hook: OfflineSaveHook
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        let listing = try await base.listDirectory(profile: profile, path: path)
        await hook.onListed?(path)
        return listing
    }
    func listDirectoryInBackground(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot? {
        let listing = try await base.listDirectoryInBackground(profile: profile, path: path)
        if listing != nil { await hook.onListed?(path) }
        return listing
    }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data {
        try await base.readFile(profile: profile, path: path, limit: limit)
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { try await base.resolveEntry(profile: profile, path: path) }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        try await base.downloadFile(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination, limit: limit)
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        XCTFail("A batch save uses its batch"); throw RemoteFileError.unsupportedFile
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                              batch: SnapshotTransferBatch, overlapped: Bool, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let call = hook.next(), hook = hook, reported = LockedTestFlag()
        await hook.onStart?(call, path)
        return try await base.downloadSnapshotFile(profile: profile, path: path, canonicalRoot: canonicalRoot, destination: destination,
                                                   limit: limit, batch: batch, overlapped: overlapped) { update in
            if reported.setOnce() { await hook.onFirstProgress?(call) }
            await progress(update)
        }
    }
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) async { await base.endSnapshotBatch(batch) }
    func disconnect() async { await base.disconnect() }
}

#if os(macOS)
extension XCTestCase {
    /// Starts a disposable sshd on the loopback fixture with this test's channel limit and options.
    func startLimitedSSHD(sessions: Int, options: [String] = []) async throws -> (port: Int, logURL: URL) {
        let original = try OpenSSHFixture()
        let reservation = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(reservation.localAddress?.port)
        try await reservation.close()
        let name = "limited-\(sessions)-\(port)"
        let logURL = URL(fileURLWithPath: original.directory + "/\(name)-sshd.log")
        _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        server.arguments = ["-D", "-e", "-f", original.directory + "/sshd_config", "-p", String(port),
                            "-o", "MaxSessions=\(sessions)", "-o", "PidFile=" + original.directory + "/\(name).pid"]
            + options.flatMap { ["-o", $0] }
        server.environment = ProcessInfo.processInfo.environment.merging(["TZ": ""]) { _, new in new }
        server.standardOutput = log; server.standardError = log
        try server.run()
        addTeardownBlock {
            // Not `waitUntilExit()`: called here, on the main thread, it sometimes polls forever after sshd
            // has exited and `isRunning` is already false (docs/CI_HISTORY.md, 14 November 2026).
            if server.isRunning { server.terminate() }
            let deadline = ContinuousClock.now + .seconds(60)
            while server.isRunning, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            if server.isRunning {
                kill(server.processIdentifier, SIGKILL)
                XCTFail("The limited fixture \(name) did not exit within 60 seconds of SIGTERM")
            }
            try? log.close()
            if let evidence = ProcessInfo.processInfo.environment["REMOTEFILES_SSHD_LOG"] {
                let retained = URL(fileURLWithPath: evidence).deletingPathExtension().appendingPathExtension("\(name).log")
                try? Data(contentsOf: logURL).write(to: retained, options: .atomic)
            }
        }
        let deadline = ContinuousClock.now + .seconds(60)
        while true {
            guard server.isRunning else {
                XCTFail("Limited fixture failed: \((try? String(contentsOf: logURL, encoding: .utf8)) ?? "no log")")
                throw RemoteFileError.connectionEnded
            }
            do {
                let probe = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .connectTimeout(.seconds(1)).connect(host: "127.0.0.1", port: port).get()
                try await probe.close()
                break
            } catch {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        return (port, logURL)
    }
}
#endif

/// Schedules real listings; it never manufactures a snapshot or transport failure. Only the first
/// wave is staggered. Releasing the relay after the first timeout lets retries use a fresh channel.
private actor StaggeredSearchListings: RemoteFileService {
    let service: SFTPRemoteFileService
    let proxy: ReplyStallingProxy
    let root: String
    private(set) var attempts: [String: Int] = [:]
    private(set) var failures: [String: [String]] = [:]
    private(set) var peak = 0
    private var running = 0

    init(service: SFTPRemoteFileService, proxy: ReplyStallingProxy, root: String) {
        self.service = service; self.proxy = proxy; self.root = root
    }

    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        attempts[path, default: 0] += 1
        if attempts[path] == 1, ["b-peer", "c-peer", "d-peer"].contains(RemotePath.name(of: path)) {
            try await proxy.waitForHeldReplies()
            // Leave a generous gap between the first deadline and its peers' deadlines, including
            // the time needed to drain the close and open a replacement channel on a loaded runner.
            try await Task.sleep(for: .seconds(2))
        }
        running += 1; peak = max(peak, running)
        defer { running -= 1 }
        do {
            let snapshot = try await service.listDirectoryForWalk(profile: profile, path: path)
            if path == root { proxy.stallReplies() }
            return snapshot
        } catch {
            switch error {
            case RemoteFileError.timedOut: failures[path, default: []].append("timedOut")
            case RemoteFileError.connectionEnded: failures[path, default: []].append("connectionEnded")
            default: failures[path, default: []].append(String(describing: error))
            }
            if path == root + "/a-stalled" { proxy.resumeReplies() }
            throw error
        }
    }

    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data {
        try await service.readFile(profile: profile, path: path, limit: limit)
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        try await service.resolveEntry(profile: profile, path: path)
    }
    func disconnect() async { await service.disconnect() }
}

/// Loopback relay in front of the OpenSSH fixture. After `stallReplies()` it keeps forwarding the
/// client's requests but holds every byte the server sends back, as a server that has stopped
/// answering would, while the TCP connection itself stays open. `resumeReplies()` delivers the held
/// bytes in order, as the same server answering again, and `dropConnections()` closes the relayed
/// connections, as the server process ending would.
final class ReplyStallingProxy: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: Channel?
    private var stalled = false, stallsAfterNext = false
    private var held = 0
    private var connections: [Channel] = []
    private var replies: [Relay] = []
    var port: Int { lock.withLock { listener?.localAddress?.port ?? 0 } }
    var heldReplyBytes: Int { lock.withLock { held } }
    var hasConnectedClient: Bool { lock.withLock { connections.contains(where: \.isActive) } }

    static func start(target: Int) async throws -> ReplyStallingProxy {
        let proxy = ReplyStallingProxy()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelInitializer { $0.pipeline.addHandler(Connector(target: target, proxy: proxy)) }
            .bind(host: "127.0.0.1", port: 0).get()
        proxy.lock.withLock { proxy.listener = listener }
        return proxy
    }

    func stallReplies(afterNext: Bool = false) { lock.withLock { stalled = !afterNext; stallsAfterNext = afterNext } }
    func resumeReplies() {
        let relays = lock.withLock { stalled = false; return replies }
        relays.forEach { $0.release() }
    }
    func dropConnections() {
        let dropped = lock.withLock {
            defer { connections = []; replies = [] }
            return connections
        }
        dropped.forEach { $0.close(promise: nil) }
    }
    func stop() async {
        dropConnections()
        try? await lock.withLock { listener }?.close()
    }

    /// Waits until the server has answered requests sent after `stallReplies()`.
    func waitForHeldReplies() async throws {
        try await waitUntil("The server answered nothing") { heldReplyBytes > 0 }
    }

    private func hold(_ bytes: Int) -> Bool {
        lock.withLock {
            defer { if stallsAfterNext { stalled = true; stallsAfterNext = false } }
            if stalled { held += bytes }
            return stalled
        }
    }

    private func track(_ connection: Channel, replies relay: Relay) {
        lock.withLock { connections.append(connection); replies.append(relay) }
    }

    /// Connects to the server once the client's socket is active, then relays both ways. The client
    /// is not read until then, and the server's banner can only arrive at an active client socket.
    private final class Connector: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let target: Int
        private let proxy: ReplyStallingProxy
        init(target: Int, proxy: ReplyStallingProxy) { self.target = target; self.proxy = proxy }
        func channelActive(context: ChannelHandlerContext) {
            let inbound = context.channel, proxy = proxy
            let replies = Relay(partner: inbound) { proxy.hold($0) }
            proxy.track(inbound, replies: replies)
            ClientBootstrap(group: inbound.eventLoop)
                .channelInitializer { $0.pipeline.addHandler(replies) }
                .connect(host: "127.0.0.1", port: target)
                .flatMap { outbound in
                    inbound.pipeline.addHandler(Relay(partner: outbound) { _ in false }).flatMap {
                        inbound.setOption(ChannelOptions.autoRead, value: true)
                    }
                }
                .whenFailure { _ in inbound.close(promise: nil) }
            context.fireChannelActive()
        }
    }

    /// Forwards to `partner`, or queues while `holds` says so. Both channels share one event loop,
    /// which alone touches the queue, so released bytes always precede later ones.
    private final class Relay: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let partner: Channel
        private let holds: @Sendable (Int) -> Bool
        private var queued: [ByteBuffer] = []
        init(partner: Channel, holds: @escaping @Sendable (Int) -> Bool) { self.partner = partner; self.holds = holds }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let buffer = unwrapInboundIn(data)
            if holds(buffer.readableBytes) || !queued.isEmpty { queued.append(buffer) } else { partner.writeAndFlush(buffer, promise: nil) }
        }
        func release() {
            partner.eventLoop.execute { [self] in
                queued.forEach { partner.write($0, promise: nil) }
                queued = []
                partner.flush()
            }
        }
        func channelInactive(context: ChannelHandlerContext) {
            partner.close(promise: nil)
            context.fireChannelInactive()
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
    }
}

/// Connections that go silent while new ones work, as when a phone leaves Wi-Fi or a firewall forgets a connection,
/// and the slow, busy and stalled ones that must not be taken for them. Waits are shorter than the app's.
final class SilentConnectionSFTPIntegrationTests: XCTestCase {
    private struct Browsing {
        let fixture: OpenSSHFixture, stores: OpenSSHStores, network: ChangingNetwork, service: SFTPRemoteFileService
        let profile: ConnectionProfile, root: String
        func list(_ folder: String = "/docs") async throws -> DirectorySnapshot { try await service.listDirectory(profile: profile, path: root + folder) }
        func connections() async -> Int { await service.metrics().connections }
    }

    /// A service that has listed a folder through a `ChangingNetwork`.
    private func browsing(port: Int? = nil, timeoutSeconds: UInt64 = 60, jumpHost: Bool = false,
                          silence: (Duration, Duration) = (.milliseconds(200), .milliseconds(400))) async throws -> Browsing {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let network = try await ChangingNetwork.start(target: port ?? fixture.port)
        addTeardownBlock { await network.stop() }
        let key = try await stores.identity.generate(name: "Silent connection")
        try fixture.authorize(key.publicKey)
        var profile = try await stores.profile(identity: key)
        profile.port = network.port
        if jumpHost {
            guard let port = Int(ProcessInfo.processInfo.environment["REMOTEFILES_SFTP_JUMP_PORT"] ?? "") else {
                throw XCTSkip("Run the updated isolated OpenSSH fixture with its jump server.")
            }
            let jump = try await stores.identity.importKey(name: "Bastion", openSSH: String(contentsOfFile: fixture.directory + "/jump-key", encoding: .utf8))
            profile.jumpHost = JumpHost(host: "127.0.0.1", port: port, username: fixture.username, identityID: jump.id)
            var value = await stores.metadata.snapshot()
            value.identities.append(jump); value.connections = [profile]
            try await stores.metadata.save(value)
            try await stores.trustFixtureHost(port: network.port, through: stores.trustJumpHost(of: profile))
        } else {
            try await stores.trustFixtureHost(port: network.port)
        }
        let service = stores.service(timeoutSeconds: timeoutSeconds)
        addTeardownBlock { await service.disconnect() }
        await service.setSilenceLimits(beforeProbe: silence.0, afterProbe: silence.1)
        let root = try await service.listDirectory(profile: profile, path: fixture.files).path
        let connected = await service.metrics().connections
        XCTAssertEqual(connected, 1)
        return Browsing(fixture: fixture, stores: stores, network: network, service: service, profile: profile, root: root)
    }

    private func assertFails(_ expected: String, _ work: () async throws -> Void, line: UInt = #line, matches: (Error) -> Bool) async {
        do { try await work(); XCTFail("Expected \(expected)", line: line) }
        catch { XCTAssertTrue(matches(error), "Expected \(expected), got \(error)", line: line) }
    }
    private static func isTimeout(_ error: Error) -> Bool { if case RemoteFileError.timedOut = error { true } else { false } }

    func testReadsOnASilentConnectionShareOneNewConnection() async throws {
        let it = try await browsing()
        it.network.forgetConnections()
        async let docs = it.list()
        async let thousand = it.list("/thousand")
        async let report = it.service.readFile(profile: it.profile, path: it.root + "/report.md", limit: 100_000)
        async let entry = it.service.resolveEntry(profile: it.profile, path: it.root + "/report.md")
        let (listed, large, bytes, resolved) = try await (docs, thousand, report, entry)
        XCTAssertTrue(listed.entries.contains { $0.name == "source.md" })
        XCTAssertEqual(large.entries.count, 1_000)
        XCTAssertEqual(bytes, try Data(contentsOf: URL(fileURLWithPath: it.root + "/report.md")))
        XCTAssertEqual(resolved.name, "report.md")
        _ = try await it.list()
        let connections = await it.connections()
        XCTAssertEqual(connections, 2)
        XCTAssertEqual(it.network.accepted, 2, "Four reads waiting on one dead connection must share one login")
    }

    func testAReadBehindAJumpHostIsAnsweredByANewConnection() async throws {
        let it = try await browsing(jumpHost: true)
        it.network.forgetConnections()
        let listed = try await it.list()
        XCTAssertTrue(listed.entries.contains { $0.name == "source.md" })
        let connections = await it.connections()
        XCTAssertEqual(connections, 2)
    }

    /// Some firewalls, and a server that has restarted, end a forgotten connection when it is next used.
    func testAReadIsAskedAgainOnceWhenItsConnectionEndsUnanswered() async throws {
        let it = try await browsing()
        it.network.endForgottenConnections()
        _ = try await it.list()
        var connections = await it.connections()
        XCTAssertEqual(connections, 2)
        // Nothing answers any more: the read fails after one more try, not a run of them.
        it.network.endForgottenConnections(andNewOnes: true)
        await assertFails("a connection failure", { _ = try await it.list() }) { SFTPRemoteFileService.isTransportFailure($0) }
        connections = await it.connections()
        XCTAssertEqual(connections, 2)
        XCTAssertLessThanOrEqual(it.network.accepted, 3)
    }

    /// With the network gone altogether a read still fails at its deadline, and a run of logins never starts.
    func testADeadNetworkFailsAtTheDeadlineAfterOneMoreAttempt() async throws {
        let it = try await browsing(timeoutSeconds: 4)
        await it.service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(30))
        it.network.forgetConnections(andNewOnes: true)
        let started = ContinuousClock.now
        let reads = (0..<3).map { _ in Task { try await it.list() } }
        for read in reads { await assertFails("the deadline", { _ = try await read.value }, matches: Self.isTimeout) }
        XCTAssertLessThan(started.duration(to: .now), .seconds(8), "The second attempt must not extend the deadline")
        XCTAssertEqual(it.network.accepted, 2)
        // The network is back. The dead connection's close is still unanswered, for 30 seconds.
        it.network.restore()
        let retried = ContinuousClock.now
        _ = try await it.list()
        XCTAssertLessThan(retried.duration(to: .now), .seconds(20), "The next request must not wait for the dead connection to close")
        XCTAssertEqual(it.network.accepted, 3)
    }

    /// The replacement signs in and goes silent too. Both attempts share the read's one deadline, and the next connects at once.
    func testASecondSilentConnectionFailsAtTheFirstDeadline() async throws {
        let it = try await browsing(timeoutSeconds: 8, silence: (.milliseconds(200), .seconds(2)))
        await it.service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(30))
        it.network.setDelay(oneWay: .milliseconds(50))
        it.network.forgetConnections()
        let started = ContinuousClock.now
        let read = Task { try await it.list() }
        // Signed in; the reply that opens its SFTP channel is still on its way.
        while await it.connections() < 2, !read.isCancelled, started.duration(to: .now) < .seconds(8) { try await Task.sleep(for: .milliseconds(2)) }
        it.network.forgetConnections()
        await assertFails("the deadline", { _ = try await read.value }, matches: Self.isTimeout)
        XCTAssertGreaterThan(started.duration(to: .now), .seconds(7.5))
        XCTAssertLessThan(started.duration(to: .now), .seconds(10), "The repeat must not have a deadline of its own")
        XCTAssertEqual(it.network.accepted, 2)
        let next = ContinuousClock.now
        _ = try await it.list()
        XCTAssertLessThan(next.duration(to: .now), .seconds(6))
        let connections = await it.connections()
        XCTAssertEqual(connections, 3)
        XCTAssertEqual(it.network.accepted, 3)
    }

    /// The old connection ends unanswered near the deadline, and the new one can't be ready in time. The read fails on time and
    /// says why, and the connection being opened serves the next.
    func testALateEndLeavesTheNewConnectionToTheNextRead() async throws {
        let it = try await browsing(timeoutSeconds: 8, silence: (.seconds(60), .seconds(60)))
        it.network.forgetConnections()
        it.network.setDelay(oneWay: .milliseconds(400))
        let started = ContinuousClock.now
        let read = Task { try await it.list() }
        try await Task.sleep(for: .seconds(6))
        it.network.closeForgottenConnections()
        await assertFails("the ended connection", { _ = try await read.value }) { if case RemoteFileError.connectionEnded = $0 { true } else { false } }
        XCTAssertGreaterThan(started.duration(to: .now), .seconds(7.5), "It has until its deadline to reconnect")
        XCTAssertLessThan(started.duration(to: .now), .seconds(10), "Reconnecting must not extend the deadline")
        _ = try await it.list()
        let connections = await it.connections()
        XCTAssertEqual(connections, 2)
        XCTAssertEqual(it.network.accepted, 2, "The next read uses the connection already being opened")
    }

    /// Replies that keep coming extend the deadline on the new connection as on the first.
    func testALongListingOnTheNewConnectionMayPassTheDeadline() async throws {
        let it = try await browsing(timeoutSeconds: 4)
        it.network.forgetConnections()
        it.network.setRate(bytesPerSecond: 20_000)
        let started = ContinuousClock.now
        let listed = try await it.list("/thousand")
        XCTAssertEqual(listed.entries.count, 1_000)
        XCTAssertGreaterThan(started.duration(to: .now), .seconds(4.5), "The listing must have outlasted its deadline")
        let connections = await it.connections()
        XCTAssertEqual(connections, 2)
    }

    /// Bytes arrived after the tap, so the connection isn't called dead: the read fails at its deadline, as before.
    /// The next one hears nothing from the start, and is answered by a new connection.
    func testALossPartWayThroughAReplyFailsThatReadOnly() async throws {
        let it = try await browsing(timeoutSeconds: 4)
        await it.service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(30))
        it.network.forgetConnections(afterNextReply: true)
        await assertFails("the deadline", { _ = try await it.list("/thousand") }, matches: Self.isTimeout)
        XCTAssertEqual(it.network.accepted, 1, "A reply that began must not open another connection")
        let listed = try await it.list("/thousand")
        XCTAssertEqual(listed.entries.count, 1_000)
        let connections = await it.connections()
        XCTAssertEqual(connections, 2)
        XCTAssertEqual(it.network.accepted, 2)
    }

    /// A live server that says nothing for a while, not even to the sign of life: one that ignores requests it doesn't
    /// know, with a slow disk. It costs a second login; the read succeeds, and a download on the old connection finishes there.
    func testAServerTakenForDeadLosesNoWork() async throws {
        let it = try await browsing()
        await it.service.setTransferTimings(idle: .seconds(60), closeGrace: .milliseconds(500))
        let path = it.root + "/silent-" + UUID().uuidString, copy = temporaryURL()
        let bytes = Data((0..<(6 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        try bytes.write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        it.network.setRate(bytesPerSecond: 2 << 20)
        let moving = LockedTestFlag(), ended = LockedTestFlag(), starts = ResumeStartRecorder()
        let download = Task {
            defer { _ = ended.setOnce() }
            return try await it.service.downloadManagedFile(profile: it.profile, path: path, allowedRoot: it.root, destination: copy, limit: 1 << 30, batch: nil,
                                                            resumeVersion: nil, started: { version, offset in await starts.record(version: version, offset: offset) }) {
                if $0.receivedBytes > 1 << 20 { _ = moving.setOnce() }
            }
        }
        try await waitUntil("The download never got going") { moving.isSet }
        it.network.holdReplies()
        try await Task.sleep(for: .milliseconds(100)) // Let what had already arrived be read.
        let listed = try await it.list()
        XCTAssertTrue(listed.entries.contains { $0.name == "source.md" })
        let connections = await it.connections()
        XCTAssertEqual(connections, 2)
        // Longer than the old connection's checks for remaining work are apart.
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(ended.isSet, "Giving up the connection for browsing must not end the download")
        it.network.releaseReplies()
        _ = try await download.value
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        let offsets = await starts.values.map(\.offset)
        XCTAssertEqual(offsets, [0], "The download finished on the connection it began on")
        XCTAssertEqual(it.network.accepted, 2)
        try await waitUntil("The old connection was never closed") { it.network.openConnections == 1 }
    }

    /// Three seconds a round trip, against waits meant for a fast link: the old connection answers first.
    func testASlowLinkKeepsItsConnection() async throws {
        let it = try await browsing()
        it.network.setDelay(oneWay: .milliseconds(1_500))
        let listed = try await it.list()
        XCTAssertTrue(listed.entries.contains { $0.name == "source.md" })
        let connections = await it.connections()
        XCTAssertEqual(connections, 1)
    }

    /// A download, and then an upload, queue seconds of bytes on a slow link ahead of a listing.
    func testATransferFillingASlowLinkKeepsItsConnection() async throws {
        let it = try await browsing()
        let folder = it.root + "/silent-" + UUID().uuidString, copy = temporaryURL()
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let bytes = Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try bytes.write(to: URL(fileURLWithPath: folder + "/large.bin"))
        it.network.setRate(bytesPerSecond: 1 << 20)
        let moving = LockedTestFlag()
        let download = Task {
            try await it.service.downloadManagedFile(profile: it.profile, path: folder + "/large.bin", allowedRoot: it.root, destination: copy,
                                                     limit: 1 << 30, batch: nil, resumeVersion: nil, started: { _, _ in }) { if $0.receivedBytes > 0 { _ = moving.setOnce() } }
        }
        try await waitUntil("The download never started") { moving.isSet }
        _ = try await it.list()
        _ = try await download.value
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        let sending = LockedTestFlag()
        let upload = Task {
            try await it.service.uploadFile(profile: it.profile, request: UploadRequest(directory: folder, name: "sent.bin", conflict: .fail,
                                                partialName: UploadRequest.partialName(for: UUID()), limit: 1 << 30),
                                            source: LocalFileTransferSource(url: copy), started: { _, _ in }) { if $0.receivedBytes > 0 { _ = sending.setOnce() } }
        }
        try await waitUntil("The upload never started") { sending.isSet }
        _ = try await it.list()
        _ = try await upload.value
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/sent.bin")), bytes)
        let connections = await it.connections()
        XCTAssertEqual(connections, 1)
    }

    #if os(macOS)
    /// The SFTP process stops, as it does while a disk spins up; sshd itself still answers.
    func testAStalledDiskKeepsItsConnection() async throws {
        let pids = try OpenSSHFixture().directory + "/sftp-pids-" + UUID().uuidString
        let server = try await startLimitedSSHD(sessions: 10, options: ["ForceCommand=echo $$ >> \(pids); exec /usr/libexec/sftp-server"])
        let it = try await browsing(port: server.port, silence: (.milliseconds(200), .seconds(2)))
        let pid = try XCTUnwrap(String(contentsOfFile: pids, encoding: .utf8).split(separator: "\n").last.flatMap { pid_t($0) })
        XCTAssertEqual(kill(pid, SIGSTOP), 0)
        let wake = Task { try? await Task.sleep(for: .seconds(4)); kill(pid, SIGCONT) }
        let started = ContinuousClock.now
        _ = try await it.list()
        await wake.value
        XCTAssertGreaterThan(started.duration(to: .now), .seconds(3), "The server must have been stalled")
        let connections = await it.connections()
        XCTAssertEqual(connections, 1)
        XCTAssertEqual(it.network.accepted, 1, "The server answered for itself, so no second login")
    }

    /// Browsing waits for a transfer that has its only channel, which isn't silence. When the link does die, it reconnects.
    func testAOneChannelServerKeepsItsConnectionWhileATransferHasTheChannel() async throws {
        let server = try await startLimitedSSHD(sessions: 1)
        let it = try await browsing(port: server.port)
        let path = it.root + "/one-channel-" + UUID().uuidString, copy = temporaryURL()
        try Data(repeating: 9, count: 2 << 20).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        it.network.setRate(bytesPerSecond: 1 << 20)
        let moving = LockedTestFlag()
        let download = Task {
            try await it.service.downloadManagedFile(profile: it.profile, path: path, allowedRoot: it.root, destination: copy, limit: 1 << 30,
                                                     batch: nil, resumeVersion: nil, started: { _, _ in }) { if $0.receivedBytes > 0 { _ = moving.setOnce() } }
        }
        try await waitUntil("The download never started") { moving.isSet }
        _ = try await it.list()
        _ = try await download.value
        var metrics = await it.service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.foregroundLoans, 1)
        it.network.setRate(bytesPerSecond: nil)
        it.network.forgetConnections()
        _ = try await it.list()
        metrics = await it.service.metrics()
        XCTAssertEqual(metrics.connections, 2)
    }
    #endif

    /// The server carries each change out and its reply is lost. Asking again could undo or repeat work.
    func testChangesAreNeverAskedAgain() async throws {
        let it = try await browsing(timeoutSeconds: 3)
        await it.service.setTransferTimings(idle: .seconds(3), closeGrace: .seconds(1))
        let folder = it.root + "/silent-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try Data("moved".utf8).write(to: URL(fileURLWithPath: folder + "/moved"))
        let changes: [(String, () async throws -> Void)] = [
            ("create", { try await it.service.createFolder(profile: it.profile, directory: folder, name: "made") }),
            ("move", {
                let results = try await it.service.moveItems(profile: it.profile, moves: [RemoteMove(source: folder + "/moved", directory: folder, name: "renamed")])
                guard results.allSatisfy({ if case .moved = $0 { true } else { false } }) else { throw RemoteFileError.timedOut }
            }),
            ("save", {
                _ = try await it.service.saveFile(profile: it.profile, path: folder + "/saved", contents: Data("saved".utf8), expecting: .absent, limit: 100)
            }),
            ("upload", {
                _ = try await it.service.uploadFile(profile: it.profile, request: UploadRequest(directory: folder, name: "sent", conflict: .fail,
                                                        partialName: UploadRequest.partialName(for: UUID()), limit: 1_000),
                                                    source: LocalFileTransferSource(url: URL(fileURLWithPath: folder + "/renamed")), started: { _, _ in }, progress: { _ in })
            })
        ]
        for (name, change) in changes {
            _ = try await it.list()
            let accepted = it.network.accepted, connections = await it.connections()
            it.network.forgetConnections(repliesOnly: true)
            do { try await change(); XCTFail("\(name) can't have succeeded") } catch { }
            XCTAssertEqual(it.network.accepted, accepted, "\(name) must not open another connection")
            let after = await it.connections()
            XCTAssertEqual(after, connections, name)
        }
    }

    /// The old connection is given up for browsing, but a transfer on it keeps its own deadline and partial copy.
    func testATransferKeepsItsIdleRuleWhenBrowsingMovesToANewConnection() async throws {
        let it = try await browsing()
        await it.service.setTransferTimings(idle: .seconds(5), closeGrace: .seconds(1))
        let path = it.root + "/silent-" + UUID().uuidString, copy = temporaryURL()
        let bytes = Data((0..<(6 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        try bytes.write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        it.network.setRate(bytesPerSecond: 2 << 20)
        let ended = LockedTestFlag(), starts = ResumeStartRecorder(), moving = LockedTestFlag()
        let download = { (resume: RemoteFileVersion?) in
            try await it.service.downloadManagedFile(profile: it.profile, path: path, allowedRoot: it.root, destination: copy, limit: 1 << 30,
                                                     batch: nil, resumeVersion: resume, started: { version, offset in await starts.record(version: version, offset: offset) }) {
                if $0.receivedBytes > 1 << 20 { _ = moving.setOnce() }
            }
        }
        let first = Task { defer { _ = ended.setOnce() }; return try await download(nil) }
        try await waitUntil("The download never got going") { moving.isSet }
        let cut = ContinuousClock.now
        it.network.forgetConnections()
        it.network.setRate(bytesPerSecond: nil)
        try await Task.sleep(for: .milliseconds(100)) // Let what had already arrived be read.
        _ = try await it.list()
        XCTAssertFalse(ended.isSet, "Browsing reconnected; the transfer's own deadline hasn't passed")
        await assertFails("the idle deadline", { _ = try await first.value }, matches: Self.isTimeout)
        XCTAssertGreaterThan(cut.duration(to: .now), .seconds(4.5))
        let begun = await starts.values
        _ = try await download(begun.first?.version)
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        let offsets = await starts.values.map(\.offset)
        XCTAssertGreaterThan(offsets.last ?? 0, 0, "The retry must continue from the partial copy")
        let connections = await it.connections()
        XCTAssertEqual(connections, 2, "The retry uses the connection browsing opened")
    }

    /// Trust is checked in full on the second connection. Its failure waits for a request that can show it.
    func testANewConnectionChecksTheHostKeyAgain() async throws {
        let it = try await browsing(timeoutSeconds: 3)
        let endpoint = HostEndpoint.destination(of: it.profile)
        try await it.stores.trust.reset(endpoint: endpoint)
        it.network.forgetConnections()
        await assertFails("the deadline", { _ = try await it.list() }, matches: Self.isTimeout)
        await assertFails("an unknown host", { _ = try await it.list() }) { if case HostTrustError.unknown(endpoint, _) = $0 { true } else { false } }
        let connections = await it.connections()
        XCTAssertEqual(connections, 1)
    }

    /// Disconnect, and going to the background, while a silent read waits, before and after its second attempt begins.
    func testDisconnectingEndsASilentReadAndOpensNothing() async throws {
        for attempts in [1, 2] {
            let it = try await browsing(silence: attempts == 1 ? (.milliseconds(400), .milliseconds(400)) : (.milliseconds(50), .milliseconds(50)))
            it.network.forgetConnections(andNewOnes: true)
            let read = Task { try await it.list() }
            if attempts == 1 { try await Task.sleep(for: .milliseconds(100)) }
            try await waitUntil("No second attempt") { it.network.accepted == attempts }
            await it.service.disconnect()
            await assertFails("the read to end", { _ = try await read.value }) { !Self.isTimeout($0) }
            try await Task.sleep(for: .seconds(1))
            XCTAssertEqual(it.network.accepted, attempts, "Disconnecting must not be answered with a new connection")
            try await waitUntil("A connection outlived Disconnect") { it.network.openConnections == 0 }
        }
    }
}

/// Loopback relay for a network that changes under open connections. It can forget them, silently or by ending each
/// when it is next used, while new ones work, and can slow or delay everything.
final class ChangingNetwork: @unchecked Sendable {
    private enum Fate { case carried, lost, ended }
    private struct State {
        var listener: Channel?, connections: [Channel] = [], accepted = 0
        var forgottenBefore = 0, forgetsNew = false, endsForgotten = false, repliesOnly = false, forgetsAfterReply = false
        var heldBefore = 0, relays: [Relay] = []
        var delay = TimeAmount.zero, rate: Int?
    }
    private let lock = NSLock()
    private var state = State()
    var port: Int { lock.withLock { state.listener?.localAddress?.port ?? 0 } }
    /// Connections clients have opened so far.
    var accepted: Int { lock.withLock { state.accepted } }
    var openConnections: Int { lock.withLock { state.connections.count(where: \.isActive) } }

    static func start(target: Int) async throws -> ChangingNetwork {
        let network = ChangingNetwork()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelInitializer { client in
                let number = network.lock.withLock { network.state.accepted += 1; network.state.connections.append(client); return network.state.accepted }
                return ClientBootstrap(group: client.eventLoop)
                    .channelInitializer { $0.pipeline.addHandler(Relay(network, number, isReply: true, to: client)) }
                    .connect(host: "127.0.0.1", port: target)
                    .flatMap { server in client.pipeline.addHandler(Relay(network, number, isReply: false, to: server)) }
                    .map { client.eventLoop.execute { client.setOption(ChannelOptions.autoRead, value: true).whenComplete { _ in } } }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        network.lock.withLock { network.state.listener = listener }
        return network
    }

    func forgetConnections(andNewOnes: Bool = false, repliesOnly: Bool = false) { forget(new: andNewOnes, ending: false, repliesOnly: repliesOnly) }
    /// Ends the connections already forgotten, as a server or router that gives up on them.
    func closeForgottenConnections() { lock.withLock { state.connections.prefix(max(0, state.forgottenBefore - 1)) }.forEach { $0.close(promise: nil) } }
    /// Lets one more reply through first, so that an answer begins and never ends.
    func forgetConnections(afterNextReply: Bool) { lock.withLock { state.forgetsAfterReply = afterNextReply } }
    /// Keeps back what servers send on the connections open now, losing nothing, until `releaseReplies`.
    func holdReplies() { lock.withLock { state.heldBefore = state.accepted + 1 } }
    func releaseReplies() {
        let relays = lock.withLock { state.heldBefore = 0; return state.relays }
        relays.forEach { $0.release() }
    }
    func endForgottenConnections(andNewOnes: Bool = false) { forget(new: andNewOnes, ending: true, repliesOnly: false) }
    private func forget(new: Bool, ending: Bool, repliesOnly: Bool) {
        lock.withLock { state.forgottenBefore = state.accepted + 1; state.forgetsNew = new; state.endsForgotten = ending; state.repliesOnly = repliesOnly }
    }
    /// New connections work again. Forgotten ones stay forgotten, those opened meanwhile included.
    func restore() { lock.withLock { state.forgottenBefore = state.accepted + 1; state.forgetsNew = false } }
    func setDelay(oneWay: TimeAmount) { lock.withLock { state.delay = oneWay } }
    /// Bytes a second each way; what doesn't fit queues here, as in a router's buffer.
    func setRate(bytesPerSecond: Int?) { lock.withLock { state.rate = bytesPerSecond } }
    func stop() async {
        let (listener, connections) = lock.withLock { (state.listener, state.connections) }
        connections.forEach { $0.close(promise: nil) }
        try? await listener?.close()
    }

    private func fate(_ number: Int, isReply: Bool) -> Fate {
        lock.withLock {
            if state.forgetsAfterReply, isReply { state.forgetsAfterReply = false; state.forgottenBefore = state.accepted + 1; return .carried }
            guard number < state.forgottenBefore || state.forgetsNew, isReply || !state.repliesOnly else { return .carried }
            return state.endsForgotten ? .ended : .lost
        }
    }

    private final class Relay: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let network: ChangingNetwork, number: Int, isReply: Bool, partner: Channel
        private var busyUntil = NIODeadline.now()
        private var held: [ByteBuffer] = [] // On the event loop, which both sides of a connection share.
        init(_ network: ChangingNetwork, _ number: Int, isReply: Bool, to partner: Channel) {
            self.network = network; self.number = number; self.isReply = isReply; self.partner = partner
            network.lock.withLock { network.state.relays.append(self) }
        }
        private func deliver(_ buffer: ByteBuffer) {
            if isReply, !held.isEmpty || network.lock.withLock({ number < network.state.heldBefore }) { held.append(buffer); return }
            partner.writeAndFlush(buffer, promise: nil)
        }
        func release() {
            partner.eventLoop.execute {
                self.held.forEach { self.partner.write($0, promise: nil) }
                self.held = []
                self.partner.flush()
            }
        }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let buffer = unwrapInboundIn(data)
            switch network.fate(number, isReply: isReply) {
            case .lost: return
            case .ended: context.close(promise: nil); return
            case .carried: break
            }
            let (delay, rate) = network.lock.withLock { (network.state.delay, network.state.rate) }
            busyUntil = max(busyUntil, .now())
            if let rate { busyUntil = busyUntil + .nanoseconds(Int64(buffer.readableBytes) * 1_000_000_000 / Int64(rate)) }
            guard rate != nil || delay > .zero else { deliver(buffer); return }
            context.eventLoop.scheduleTask(deadline: busyUntil + delay) {
                // Bytes still on their way when the network changes are lost with it.
                if case .carried = self.network.fate(self.number, isReply: self.isReply) { self.deliver(buffer) }
            }
        }
        func channelInactive(context: ChannelHandlerContext) { partner.close(promise: nil); context.fireChannelInactive() }
        func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
    }
}

final class BoundedPreviewReaderTests: XCTestCase {
    func testCancelledChildSkipsAnUnsentProbeButJoinsIssuedReads() async throws {
        enum Stop: Sendable { case denied, paused, eof }
        let cases: [(Stop, Bool)] = [(.denied, false), (.paused, false), (.eof, false), (.denied, true), (.eof, true)]
        for (stop, lateData) in cases {
            let probe: UInt64 = lateData ? 2 : 1
            let delayed = ListingGate(), issued = ListingGate(), release = ListingGate()
            let first = LockedFlag(), joining = LockedFlag(), returned = LockedFlag()
            let failure = LockedFlag(), sentProbe = LockedFlag(), settled = LockedFlag()
            let reader = Task {
                defer { returned.set() }
                return try await BoundedPreviewReader.stream(initialSize: probe, limit: Int(probe), chunkSize: 1, window: 3,
                                                             failure: failure, beforeRead: { offset in
                    guard offset == probe else { return }
                    // Hold just the probe before its first chance to issue a READ.
                    await withTaskCancellationHandler {
                        await delayed.open()
                        await release.wait()
                    } onCancel: { joining.set() }
                }, readChunk: { offset, _ in
                    if offset == probe { sentProbe.set(); return ByteBuffer() }
                    if offset == 1 {
                        await issued.open()
                        await release.wait()
                        settled.set()
                        return ByteBuffer(repeating: 1, count: 1)
                    }
                    await delayed.wait()
                    if lateData { await issued.wait() }
                    first.set()
                    switch stop {
                    case .denied: throw RemoteFileError.permissionDenied
                    case .paused: await release.wait(); throw CancellationError()
                    case .eof: return ByteBuffer()
                    }
                }) { _ in XCTFail("No bytes follow the first rejection or EOF") }
            }
            addTeardownBlock { reader.cancel(); await delayed.open(); await issued.open(); await release.open() }
            if stop == .paused {
                try await waitUntil("the first READ to start") { first.isSet || returned.isSet }
                reader.cancel()
            }
            try await waitUntil("cancellation before the probe is issued") { joining.isSet || returned.isSet }
            XCTAssertTrue(first.isSet)
            XCTAssertTrue(joining.isSet)
            XCTAssertFalse(returned.isSet)
            XCTAssertEqual(failure.isSet, stop == .denied)
            await release.open()
            do {
                let result = try await reader.value
                XCTAssertEqual(stop, .eof)
                XCTAssertEqual(result.bytes, 0)
                XCTAssertEqual(result.requests, lateData ? 2 : 1)
            } catch RemoteFileError.permissionDenied where stop == .denied {}
            catch is CancellationError where stop == .paused {}
            XCTAssertFalse(sentProbe.isSet)
            XCTAssertEqual(settled.isSet, lateData)
            XCTAssertEqual(failure.isSet, stop == .denied)
        }
    }

    func testOnlyRejectedReadsVetoRefillsWhileTheOtherReplyDrains() async throws {
        enum First: CaseIterable, Sendable { case denied, changedProbe, oversized, writeFailed, eof, cancelled }
        for first in First.allCases {
            let started = ListingGate(), release = ListingGate()
            let failure = LockedFlag(), joining = LockedFlag(), returned = LockedFlag()
            let reader = Task {
                defer { returned.set() }
                return try await BoundedPreviewReader.stream(initialSize: 1, limit: 1, window: 2, failure: failure,
                                                             readChunk: { offset, amount in
                    // Both the byte and EOF probe are outstanding. Hold one reply
                    // even after cancellation, as a real SFTP request can be.
                    if offset == (first == .changedProbe ? 0 : 1) {
                        return try await withTaskCancellationHandler {
                            await started.open()
                            await release.wait()
                            throw RemoteFileError.notFound
                        } onCancel: { joining.set() }
                    }
                    await started.wait()
                    switch first {
                    case .denied: throw RemoteFileError.permissionDenied
                    case .changedProbe: throw RemoteResourceError.changed
                    case .oversized: return ByteBuffer(repeating: 1, count: Int(amount) + 1)
                    case .writeFailed: return ByteBuffer(repeating: 1, count: 1)
                    case .eof: return ByteBuffer()
                    case .cancelled: throw CancellationError()
                    }
                }) { _ in
                    XCTAssertEqual(first, .writeFailed)
                    throw CocoaError(.fileWriteOutOfSpace)
                }
            }
            addTeardownBlock { reader.cancel(); await release.open() }
            // Cancellation of the sibling independently proves the group made
            // its decision. Only now can we distinguish a late or spurious veto.
            try await waitUntil("the reader to cancel its other request") { joining.isSet || returned.isSet }
            XCTAssertTrue(joining.isSet)
            XCTAssertFalse(returned.isSet)
            let rejected = first != .eof && first != .cancelled
            XCTAssertEqual(failure.isSet, rejected)
            await release.open()
            do {
                let result = try await reader.value
                XCTAssertEqual(first, .eof)
                XCTAssertEqual(result.bytes, 0)
                XCTAssertEqual(result.requests, 2)
            } catch RemoteFileError.permissionDenied where first == .denied {}
            catch RemoteResourceError.changed where first == .changedProbe {}
            catch RemoteFileError.tooLarge(1) where first == .oversized {}
            catch let error as CocoaError where first == .writeFailed { XCTAssertEqual(error.code, .fileWriteOutOfSpace) }
            catch is CancellationError where first == .cancelled {}
            XCTAssertEqual(failure.isSet, rejected)
        }
    }

    func testGrowthBeyondInitialStatIsRejectedWhileReceiving() async throws {
        // The two reads start together, in either order, so the file answers each by its offset.
        let file = PipelinedPreviewFile(Array("123456789".utf8))
        do {
            _ = try await BoundedPreviewReader.read(initialSize: 4, limit: 8) { offset, amount in
                await file.read(offset: offset, length: amount)
            }
            XCTFail("A file that grows beyond its stat size must be rejected")
        } catch RemoteFileError.tooLarge(let limit) { XCTAssertEqual(limit, 8) }
        let requested = await file.requests.sorted { $0.0 < $1.0 }.map { [Int($0.0), Int($0.1)] }
        XCTAssertEqual(requested, [[0, 4], [4, 5]], "The expected size, and a probe up to one byte past the limit")
    }

    func testKnownSizeFinishesWithoutASecondRoundOfReads() async throws {
        for size in [0, 50, 64 * 1024, 64 * 1024 + 1, 300_000] {
            let bytes = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) }
            let file = PipelinedPreviewFile(bytes)
            let result = try await BoundedPreviewReader.read(initialSize: UInt64(size), limit: 2_097_152, window: 32) { offset, amount in
                await file.read(offset: offset, length: amount)
            }
            XCTAssertEqual(Array(result.0), bytes)
            let requests = await file.requests
            XCTAssertEqual(requests.count, size / (64 * 1024) + (size % (64 * 1024) == 0 ? 0 : 1) + 1, "Chunks to the end, and one probe at \(size)")
            XCTAssertEqual(requests.map(\.0).max(), UInt64(size), "Requests start in any order; the furthest is the probe")
        }
    }

    func testAWrongSizeHintStillReadsTheWholeFile() async throws {
        let bytes = (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 17) }
        for hint in [0, 100, 64 * 1024, 299_999, 300_001, 2_000_000] {
            let file = PipelinedPreviewFile(bytes)
            let result = try await BoundedPreviewReader.read(initialSize: UInt64(hint), limit: 2_097_152, window: 8) { offset, amount in
                await file.read(offset: offset, length: amount)
            }
            XCTAssertEqual(Array(result.0), bytes, "Hint \(hint)")
        }
    }

    func testPacingUsesTheConfirmedServerReadCap() {
        for cap in [32 * 1024, 16 * 1024] {
            var pacing = TransferPacing(window: 16, limit: 64, chunkSize: 64 * 1024)
            let start = ContinuousClock.now
            pacing.received(bytes: cap, latency: .milliseconds(16), at: start)
            pacing.updateChunkSize(cap)
            for i in 1...16 {
                pacing.received(bytes: cap, latency: .milliseconds(16), at: start + .milliseconds(i))
            }
            XCTAssertEqual(pacing.window, 24)
        }
    }

    func testWriterReportsConfirmationsDuringDrainAndFlushesThrottledProgress() async throws {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let first = loop.makePromise(of: Void.self), last = loop.makePromise(of: Void.self)
        let reports = ProgressRecorder()
        let reported = expectation(description: "First write reported before the last acknowledgement")
        let writer = PipelinedWriter(sendWrite: { _, offset in (offset == 0 ? first : last).futureResult },
            offset: 0, total: 2, activity: .ignored, reportInterval: .seconds(60)) { progress in
                await reports.record(progress)
                if progress.receivedBytes == 1 { reported.fulfill() }
            }
        try await writer.write(Data([1]))
        try await writer.write(Data([2]))
        let draining = Task { try await writer.finish() }
        first.succeed(())
        await fulfillment(of: [reported], timeout: 5)
        last.succeed(())
        try await draining.value
        let values = await reports.values
        XCTAssertEqual(values.map(\.receivedBytes), [1, 2])
    }

    func testTransferWindowGrowsWithTheConnectionAndStopsAtItsCapacity() {
        let chunk = 64 * 1024, clock = ContinuousClock()
        var now = clock.now
        // A distant connection that delivers whatever is asked for each round trip.
        var pacing = TransferPacing(window: 16, limit: 64, chunkSize: chunk)
        for _ in 0..<8 {
            for _ in 0..<pacing.window { pacing.received(bytes: chunk, latency: .milliseconds(150), at: now) }
            now += .milliseconds(150)
        }
        XCTAssertEqual(pacing.window, 64, "Grows to its limit while more keeps being delivered")
        // The same latency, but the link carries 20 chunks per round trip however many are queued.
        pacing = TransferPacing(window: 16, limit: 64, chunkSize: chunk)
        for _ in 0..<200 {
            pacing.received(bytes: chunk, latency: .milliseconds(150), at: now)
            now += .milliseconds(150) / 20
        }
        XCTAssertEqual(pacing.window, 30, "Settles at half as much again as the link carries")
        // A local connection delivers plenty, but a round trip's worth is small.
        pacing = TransferPacing(window: 16, limit: 64, chunkSize: chunk)
        for _ in 0..<200 {
            pacing.received(bytes: chunk, latency: .microseconds(200), at: now)
            now += .microseconds(100)
        }
        XCTAssertEqual(pacing.window, 16, "Stays where it started")
        // Without a limit above the window, nothing changes.
        pacing = TransferPacing(window: 8, limit: 8, chunkSize: chunk)
        for _ in 0..<50 {
            pacing.received(bytes: chunk, latency: .milliseconds(150), at: now)
            now += .milliseconds(1)
        }
        XCTAssertEqual(pacing.window, 8)
    }

    func testAWindowStartedAboveItsFloorShrinksToTheFloorOnALinkThatCarriesLittle() {
        let chunk = 64 * 1024
        var now = ContinuousClock.now
        // The link carries 4 chunks per round trip however many are queued, as one that has slowed since would.
        var pacing = TransferPacing(window: 64, limit: 64, chunkSize: chunk, floor: 16)
        XCTAssertFalse(pacing.isJudged)
        for _ in 0..<12 {
            pacing.received(bytes: chunk, latency: .milliseconds(150), at: now)
            now += .milliseconds(150) / 4
        }
        XCTAssertEqual(pacing.window, 16, "Judged after one round trip of replies, and never below the floor")
        XCTAssertTrue(pacing.isJudged)
        // Where the link still delivers what it did, the window grows on from where it started.
        pacing = TransferPacing(window: 48, limit: 64, chunkSize: chunk, floor: 16)
        for _ in 0..<4 {
            for _ in 0..<pacing.window { pacing.received(bytes: chunk, latency: .milliseconds(150), at: now) }
            now += .milliseconds(150)
        }
        XCTAssertEqual(pacing.window, 64)
    }

    func testStreamReportsASettledWindowOnlyWhenTheWindowHeldItBackAndWasJudged() async throws {
        let chunk = 1024
        func settled(chunks: Int, window: Int, limit: Int?) async throws -> Int? {
            let file = PipelinedPreviewFile(Array(repeating: 5, count: chunks * chunk))
            return try await BoundedPreviewReader.stream(initialSize: UInt64(chunks * chunk), limit: chunks * chunk, chunkSize: chunk, window: window,
                                                         windowLimit: limit, readChunk: { offset, amount in
                await file.read(offset: offset, length: amount)
            }, consume: { _ in }).settledWindow
        }
        // No timing is asserted: only that a long file's window was judged while ranges were still going out.
        let long = try await settled(chunks: 400, window: 4, limit: 64)
        XCTAssertTrue((4...64).contains(try XCTUnwrap(long)))
        // A file that fits in the window it starts with was sent whole before any reply could judge the connection.
        let small = try await settled(chunks: 3, window: 16, limit: 64)
        XCTAssertNil(small)
        // Nor does a window that can't change say anything.
        let fixed = try await settled(chunks: 400, window: 16, limit: nil)
        XCTAssertNil(fixed)
    }

    func testExactLimitRequiresEOFProbeAndHandlesShortReads() async throws {
        let chunks = ControlledPreviewChunks(["12", "345678", ""])
        let result = try await BoundedPreviewReader.read(initialSize: nil, limit: 8) { _, amount in
            await chunks.next(maximum: amount)
        }
        XCTAssertEqual(String(decoding: result.0, as: UTF8.self), "12345678")
        XCTAssertEqual(result.1, 3)
        let requested = await chunks.requests
        XCTAssertEqual(requested, [9, 7, 1])
    }

    func testPipelinedReadKeepsRequestsInFlightAndDeliversBytesInOrder() async throws {
        let bytes = (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let file = PipelinedPreviewFile(bytes)
        let result = try await BoundedPreviewReader.read(initialSize: nil, limit: 2_097_152) { offset, amount in
            await file.read(offset: offset, length: amount)
        }
        XCTAssertEqual(Array(result.0), bytes)
        let peak = await file.peak
        XCTAssertGreaterThan(peak, 1, "Reads must not wait for one round trip per chunk")
        XCTAssertLessThanOrEqual(peak, 8)
    }

    func testStreamReportsItsWindowAndReadsInFlightForEachReply() async throws {
        let bytes = (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 17) }
        let file = PipelinedPreviewFile(bytes)
        var observations: [(window: Int, inFlight: Int)] = []
        let result = try await BoundedPreviewReader.stream(initialSize: UInt64(bytes.count), limit: 2_097_152, chunkSize: 16 * 1024, window: 4,
                                                           observe: { observations.append(($0, $1)) }, readChunk: { offset, amount in
            await file.read(offset: offset, length: amount)
        }) { _ in }
        XCTAssertEqual(observations.count, result.requests, "One report per reply")
        XCTAssertTrue(observations.allSatisfy { $0.window == 4 && (1...4).contains($0.inFlight) })
        XCTAssertEqual(observations.first?.inFlight, 4, "The first reply finds the whole window in flight")
    }

    func testServerReadCapFillsGapsAndShrinksLaterRequests() async throws {
        let bytes = (0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        let file = PipelinedPreviewFile(bytes, maximumRead: 10_000)
        let result = try await BoundedPreviewReader.read(initialSize: UInt64(bytes.count), limit: 2_097_152) { offset, amount in
            await file.read(offset: offset, length: amount)
        }
        XCTAssertEqual(Array(result.0), bytes)
        let lengths = await file.requests.map(\.1)
        XCTAssertGreaterThanOrEqual(lengths.filter { $0 == 10_000 }.count, 4, "Gaps must split at the server's observed read size")
        XCTAssertLessThan(lengths.count, 60, "Capped reads must not discard and repeat in-flight ranges")
    }

    func testSmallServerReadCapStaysWithinTheReadWindow() async throws {
        let bytes = (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 13) }
        for window in [8, 16] {
            let file = PipelinedPreviewFile(bytes, maximumRead: 4 * 1024)
            var received: [UInt8] = []
            _ = try await BoundedPreviewReader.stream(initialSize: nil, limit: 2_097_152, window: window, readChunk: { offset, amount in
                await file.read(offset: offset, length: amount)
            }) { received.append(contentsOf: $0.readableBytesView) }
            XCTAssertEqual(received, bytes)
            let peak = await file.peak
            XCTAssertLessThanOrEqual(peak, window, "Gap pieces must wait for free slots in the read window")
        }
    }

    func testStreamFromAnOffsetRequestsOnlyLaterBytesAndKeepsTheLimitAbsolute() async throws {
        let bytes = (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        let file = PipelinedPreviewFile(bytes)
        var received: [UInt8] = []
        let result = try await BoundedPreviewReader.stream(initialSize: 300_000, limit: 300_000, startOffset: 120_000, readChunk: { offset, amount in
            await file.read(offset: offset, length: amount)
        }) { received.append(contentsOf: $0.readableBytesView) }
        XCTAssertEqual(received, Array(bytes[120_000...]))
        XCTAssertEqual(result.bytes, 300_000, "The byte count is a file position")
        let requests = await file.requests
        XCTAssertTrue(requests.allSatisfy { $0.0 >= 120_000 && $0.0 + UInt64($0.1) <= 300_001 })

        let growing = PipelinedPreviewFile(Array(repeating: 1, count: 400_000))
        do {
            _ = try await BoundedPreviewReader.stream(initialSize: nil, limit: 300_000, startOffset: 250_000, readChunk: { offset, amount in
                await growing.read(offset: offset, length: amount)
            }) { _ in }
            XCTFail("Bytes past the limit must be rejected when continuing")
        } catch RemoteFileError.tooLarge(let limit) { XCTAssertEqual(limit, 300_000) }
    }

    func testPipelinedReadNeverRequestsPastProbeAndRejectsGrowth() async throws {
        let file = PipelinedPreviewFile(Array(repeating: 1, count: 500_000))
        do {
            _ = try await BoundedPreviewReader.read(initialSize: 100, limit: 300_000) { offset, amount in
                await file.read(offset: offset, length: amount)
            }
            XCTFail("A file beyond its limit must be rejected")
        } catch RemoteFileError.tooLarge(let limit) { XCTAssertEqual(limit, 300_000) }
        let requests = await file.requests
        XCTAssertTrue(requests.allSatisfy { $0.0 + UInt64($0.1) <= 300_001 })

        let exact = PipelinedPreviewFile(Array(repeating: 2, count: 300_000))
        let result = try await BoundedPreviewReader.read(initialSize: nil, limit: 300_000) { offset, amount in
            await exact.read(offset: offset, length: amount)
        }
        XCTAssertEqual(result.0.count, 300_000)
    }

    /// Replies wait for the ones before them. A reply larger than its request is refused when it arrives,
    /// so a server can't have many of them held while it keeps the first one back.
    func testAReplyLargerThanItsRequestIsRefusedWithoutWaitingForEarlierReplies() async throws {
        let started = ContinuousClock.now
        do {
            _ = try await BoundedPreviewReader.read(initialSize: nil, limit: 4 * 1024 * 1024, window: 8) { offset, amount in
                // The first read is never answered; every other one gets sixteen times what it asked for.
                if offset == 0 { try await Task.sleep(for: .seconds(120)) }
                return ByteBuffer(repeating: 7, count: Int(amount) * 16)
            }
            XCTFail("More bytes than were requested must be refused")
        } catch RemoteFileError.tooLarge(let limit) { XCTAssertEqual(limit, 4 * 1024 * 1024) }
        XCTAssertLessThan(started.duration(to: .now), .seconds(60), "Refused on arrival, not once the first read was answered")
    }

    func testConnectionFailuresAreReportedTheSameToEveryCaller() async throws {
        let profile = ConnectionProfile(name: "Direct", host: "example.invalid", username: "reader", identityID: UUID())
        for raw in [SSHClientError.allAuthenticationOptionsFailed, SSHClientError.unsupportedPrivateKeyAuthentication] as [Error] {
            guard case RemoteFileError.authenticationFailed = SFTPRemoteFileService.connectionFailure(raw, profile: profile) else {
                return XCTFail("\(raw) must be reported as a failed authentication")
            }
        }
        XCTAssertTrue(SFTPRemoteFileService.connectionFailure(CancellationError(), profile: profile) is CancellationError)
        if case HostTrustError.invalidKey = SFTPRemoteFileService.connectionFailure(HostTrustError.invalidKey, profile: profile) { }
        else { XCTFail("A host-key failure keeps its own meaning") }

        // Several requests of one connection that fails: the ones that joined it get what the first gets.
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let identity = try await stores.identity.generate(name: "Not authorized")
        let joined = try await stores.profile(identity: identity)
        try await stores.trustFixtureHost()
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        let failures = await withTaskGroup(of: Error?.self) { group -> [Error?] in
            for index in 0..<4 {
                group.addTask {
                    do {
                        if index.isMultiple(of: 2) { _ = try await service.listDirectory(profile: joined, path: fixture.files) }
                        else { _ = try await service.readFile(profile: joined, path: fixture.files + "/report.md", limit: 1024) }
                        return nil
                    } catch { return error }
                }
            }
            var found: [Error?] = []
            for await failure in group { found.append(failure) }
            return found
        }
        XCTAssertEqual(failures.count, 4)
        for failure in failures {
            guard case RemoteFileError.authenticationFailed? = failure else {
                XCTFail("Every caller must be told authentication failed, not \(String(describing: failure))"); continue
            }
        }
    }

    func testDetachedDeadlineReturnsOnCancellationWhileOperationDrains() async throws {
        let gate = ListingGate(), finished = expectation(description: "The operation still finishes and can release its channel")
        let started = expectation(description: "The operation started")
        let task = Task {
            try await SFTPRemoteFileService.detachedDeadline(seconds: 10, onTimeout: {}) {
                started.fulfill()
                // Mirrors a transport request that ignores task cancellation.
                await gate.wait()
                finished.fulfill()
                return 1
            }
        }
        await fulfillment(of: [started], timeout: 10)
        task.cancel()
        // The operation is still held here: the caller returned without it.
        do { _ = try await task.value; XCTFail("Cancelled caller must not receive the result") } catch is CancellationError { }
        await gate.open()
        await fulfillment(of: [finished], timeout: 10)

        // The deadline outlives a cancelled caller, so an unanswered request still releases its channel.
        let unanswered = ListingGate(), asked = expectation(description: "The request was sent")
        let released = expectation(description: "onTimeout still runs for work that ignores cancellation")
        let abandoned = Task {
            try await SFTPRemoteFileService.detachedDeadline(seconds: 1, onTimeout: { released.fulfill() }) {
                asked.fulfill()
                await unanswered.wait()
                return 1
            }
        }
        await fulfillment(of: [asked], timeout: 10)
        abandoned.cancel()
        do { _ = try await abandoned.value; XCTFail("Cancelled caller must not receive the result") } catch is CancellationError { }
        await fulfillment(of: [released], timeout: 10)
        await unanswered.open()
    }

    /// Another operation may already be queued when the deadline fires. Whatever `onTimeout` marks
    /// must be in place before the timeout is reported, and a failure caused by its close must not
    /// replace the timeout.
    func testDetachedDeadlineRunsOnTimeoutBeforeReportingTheTimeout() async throws {
        let marked = NSLock(), closed = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var isMarked = false
        do {
            _ = try await SFTPRemoteFileService.detachedDeadline(seconds: 1, onTimeout: {
                // A slow handler widens the window in which an early report would be observed.
                Thread.sleep(forTimeInterval: 0.2)
                marked.withLock { isMarked = true }
                closed.signal()
                // Lets the closed request fail before the deadline reports.
                Thread.sleep(forTimeInterval: 0.2)
            }) { () async throws -> Int in
                // Mirrors a request that fails once its channel closes, ignoring task cancellation.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().async { closed.wait(); continuation.resume() }
                }
                throw ChannelError.outputClosed
            }
            XCTFail("Deadline must fire")
        } catch RemoteFileError.timedOut { }
        XCTAssertTrue(marked.withLock { isMarked }, "onTimeout must finish before the caller sees the timeout")
    }
}

/// Serves bytes by offset and records concurrent requests, like a pipelined SFTP server.
private actor PipelinedPreviewFile {
    private let bytes: [UInt8]
    private let maximumRead: Int
    private var inFlight = 0
    private(set) var peak = 0
    private(set) var requests: [(UInt64, UInt32)] = []
    init(_ bytes: [UInt8], maximumRead: Int = .max) { self.bytes = bytes; self.maximumRead = maximumRead }
    func read(offset: UInt64, length: UInt32) async -> ByteBuffer {
        requests.append((offset, length))
        inFlight += 1; peak = max(peak, inFlight)
        try? await Task.sleep(for: .milliseconds(2))
        inFlight -= 1
        let start = min(Int(offset), bytes.count)
        let end = min(start + min(Int(length), maximumRead), bytes.count)
        return ByteBuffer(bytes: bytes[start..<end])
    }
}

private actor ControlledPreviewChunks {
    private var chunks: [String]
    private(set) var requests: [UInt32] = []
    init(_ chunks: [String]) { self.chunks = chunks }
    func next(maximum: UInt32) -> ByteBuffer {
        requests.append(maximum)
        return ByteBuffer(string: chunks.isEmpty ? "" : chunks.removeFirst())
    }
}

final class LinkResolutionSchedulingTests: XCTestCase {
    private func links(_ count: Int) -> [RemoteEntry] {
        (0..<count).map { RemoteEntry(name: "link-\($0)", path: "/p/link-\($0)", kind: .symlink) }
    }

    func testCancelledListingStopsSchedulingLookups() async throws {
        let lookups = LockedCount(), gate = ListingGate()
        let task = Task {
            try await SFTPRemoteFileService.resolvingLinks(in: links(300)) { link in
                lookups.increment()
                // Like Citadel's requests, a sent lookup ignores task cancellation. Each one waits until the
                // listing has been cancelled, so the first wave is still out then however slow the machine.
                await gate.wait()
                return .target(RemoteEntry(name: "t", path: "/t/" + link.name, kind: .file))
            }
        }
        let window = SFTPRemoteFileService.linkResolutionWindow
        try await waitUntil { lookups.value >= window }
        task.cancel()
        // Every lookup sent then answers; one started after the cancellation would be counted too.
        await gate.open()
        do { _ = try await task.value; XCTFail("A cancelled listing must not return") } catch is CancellationError { }
        let started = lookups.value
        XCTAssertEqual(started, window, "Only the first wave was sent before cancellation, and none after it")
    }

    func testTimeBudgetLeavesLaterLinksUnresolvedWithoutFailingTheListing() async throws {
        let lookups = LockedCount()
        // The budget ends while the first wave is still out, so nothing can follow it.
        let entries = try await SFTPRemoteFileService.resolvingLinks(in: links(300), budget: .milliseconds(100)) { link in
            lookups.increment()
            try? await Task.sleep(for: .milliseconds(200))
            return .target(RemoteEntry(name: "t", path: "/t/" + link.name, kind: .file))
        }
        let started = lookups.value
        let resolved = entries.filter { $0.link != nil }.count
        XCTAssertEqual(resolved, started, "Every lookup that was sent still completes")
        XCTAssertEqual(started, SFTPRemoteFileService.linkResolutionWindow, "No new lookups start after the budget")
        XCTAssertEqual(entries.count, 300)
    }
}

private actor ResumeStartRecorder {
    struct Start { let version: RemoteFileVersion?; let offset: UInt64 }
    private(set) var values: [Start] = []
    func record(version: RemoteFileVersion?, offset: UInt64) { values.append(.init(version: version, offset: offset)) }
}

/// Videos shown while they download, over a real connection. Nothing here decodes one: any bytes will do.
final class ArrivingMediaIntegrationTests: XCTestCase {
    private struct Rig {
        let fixture: OpenSSHFixture, stores: OpenSSHStores, service: SFTPRemoteFileService, profile: ConnectionProfile
        let resolver: RemoteResourceResolver, cache: URL, clip: URL, bytes: Data
        var location: RemoteDocumentLocation { .init(profile: profile, path: clip.path) }
        var cached: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []).filter { $0.hasSuffix(".resource") } }
    }
    private func rig(size: Int = 6_000_000, port: Int? = nil, fileLimit: Int = 128 * 1024 * 1024) async throws -> Rig {
        let fixture = try OpenSSHFixture(port: port), stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: "Arriving media")
        try fixture.authorize(key.publicKey)
        try await stores.trustFixtureHost()
        let profile = try await stores.profile(identity: key), service = stores.service(), cache = temporaryURL()
        // Its own folder, whose path is what the server calls it.
        let folder = URL(fileURLWithPath: fixture.files + "/arriving-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { await service.disconnect(); try? FileManager.default.removeItem(at: folder) }
        var bytes = Data(count: size)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        let clip = folder.appendingPathComponent("clip.mp4")
        try bytes.write(to: clip)
        return Rig(fixture: fixture, stores: stores, service: service, profile: profile,
                   resolver: RemoteResourceResolver(service: CoalescingFileService(base: service), directory: cache, fileLimit: fileLimit),
                   cache: cache, clip: clip, bytes: bytes)
    }

    func testTheEndArrivesFirstWhenAskedForAndTheWholeFileIsFetchedOnceAndKept() async throws {
        let rig = try await rig()
        let size = rig.bytes.count, asked = LockedList<Int>(), index = LockedList<Data>(), missing = LockedCount()
        let preview = try await rig.resolver.localFileForPreview(for: "clip.mp4", in: rig.location, arriving: { media in
            asked.add(media.requestCount)
            // Held here, the download has begun nothing: these bytes are the first it is asked for after the start.
            Task {
                index.add((try? await media.read(at: size - 1_000, upTo: 1_000)) ?? Data())
                if !media.isComplete { missing.increment() }
            }
            try? await waitUntil { media.readerCount == 1 }
        })
        XCTAssertEqual(asked.values, [0], "Offered once, before any of its bytes were asked for")
        try await waitUntil { !index.values.isEmpty }
        XCTAssertEqual(index.values, [rig.bytes.suffix(1_000)])
        XCTAssertEqual(missing.value, 1, "The end was there before the rest")
        XCTAssertEqual(try Data(contentsOf: preview.file), rig.bytes)
        let metrics = await rig.service.metrics()
        XCTAssertEqual(metrics.bytesReceived, size, "Out of order, but every byte once")
        // The copy is the one any later opening uses.
        let again = try await rig.resolver.localFileForPreview(for: "clip.mp4", in: rig.location, arriving: { _ in XCTFail("A cached file has nothing to wait for") })
        XCTAssertEqual(again.file, preview.file)
        let after = await rig.service.metrics()
        XCTAssertEqual(after.fileOperations, metrics.fileOperations)
        XCTAssertEqual(rig.cached.count, 1)
    }

    func testNothingIsOfferedBeforeTheServerThePathAndTheSizeAreChecked() async throws {
        let rig = try await rig(size: 200_000, fileLimit: 100_000), offered = LockedCount()
        let arrival: MediaArrivalHandler = { _ in offered.increment() }
        do {
            _ = try await rig.resolver.localFileForPreview(for: "clip.mp4", in: rig.location, arriving: arrival)
            XCTFail("Over the limit")
        } catch RemoteFileError.tooLarge(let limit) { XCTAssertEqual(limit, 100_000) }
        // A name in the folder that leads outside it.
        let outside = rig.clip.deletingLastPathComponent().appendingPathComponent("outside.mp4")
        try FileManager.default.createSymbolicLink(atPath: outside.path, withDestinationPath: rig.fixture.directory + "/outside.md")
        do {
            _ = try await rig.resolver.localFileForPreview(for: "outside.mp4", in: rig.location, arriving: arrival)
            XCTFail("Outside the folder")
        } catch RemoteResourceError.outsideDocument { }
        // A saved result whose root is no longer the server's own name for it.
        let alias = RemoteDocumentLocation(profile: rig.profile, path: rig.clip.path, canonicalRoot: rig.fixture.directory + "/root-alias")
        do {
            _ = try await rig.resolver.localFileForPreview(for: "clip.mp4", in: alias, arriving: arrival)
            XCTFail("Not the canonical root")
        } catch RemoteDocumentLinkError.outsideConnection { }
        await rig.service.disconnect()
        try await rig.stores.trust.reset(endpoint: rig.fixture.endpoint)
        do {
            _ = try await rig.resolver.localFileForPreview(for: "clip.mp4", in: rig.location, arriving: arrival)
            XCTFail("The host key isn't trusted")
        } catch HostTrustError.unknown { }
        XCTAssertEqual(offered.value, 0)
        XCTAssertEqual(rig.cached, [])
    }

    func testAFileThatChangesUnderItsPlayerEndsTheDownloadAndIsNotKept() async throws {
        let rig = try await rig()
        let changed = LockedTestFlag()
        do {
            _ = try await rig.resolver.localFileForPreview(for: "clip.mp4", in: rig.location, arriving: { _ in
                // The same length and the same file, so only its modification time tells.
                guard changed.setOnce(), let handle = try? FileHandle(forWritingTo: rig.clip) else { return }
                try? handle.write(contentsOf: Data(count: 100)); try? handle.close()
                try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: rig.clip.path)
            })
            XCTFail("Part of one version and part of another")
        } catch RemoteResourceError.changed { }
        XCTAssertEqual(rig.cached, [])
        // Replaced by name instead, the open file is still whole.
        let old = try Data(contentsOf: rig.clip), replaced = LockedTestFlag()
        let preview = try await rig.resolver.localFileForPreview(for: "clip.mp4", in: rig.location, arriving: { _ in
            guard replaced.setOnce() else { return }
            try? Data("another file".utf8).write(to: rig.clip, options: .atomic)
        })
        XCTAssertEqual(try Data(contentsOf: preview.file), old)
    }

    func testLeavingEndsTheDownloadForItsPlayerToo() async throws {
        let rig = try await rig(size: 60_000_000)
        let offered = LockedList<ArrivingMedia>()
        let load = Task { try await rig.resolver.localFileForPreview(for: "clip.mp4", in: rig.location, arriving: { offered.add($0) }) }
        try await waitUntil { !offered.values.isEmpty }
        load.cancel()
        do { _ = try await load.value; XCTFail("A cancelled opening must not return") } catch is CancellationError { }
        let media = try XCTUnwrap(offered.values.first)
        try await waitUntil { media.hasFailed || media.isComplete }
        XCTAssertTrue(media.hasFailed)
        XCTAssertEqual(rig.cached, [])
        // The connection is still good for browsing.
        let folder = try await rig.service.listDirectory(profile: rig.profile, path: rig.clip.deletingLastPathComponent().path)
        XCTAssertEqual(folder.entries.count, 1)
    }

    func testBrowsingAnswersWhileAVideoArrives() async throws {
        let rig = try await rig(size: 60_000_000)
        let listed = LockedCount(), whileArriving = LockedCount()
        let folder = rig.clip.deletingLastPathComponent().path
        _ = try await rig.service.listDirectory(profile: rig.profile, path: folder)
        _ = try await rig.resolver.localFileForPreview(for: "clip.mp4", in: rig.location, arriving: { media in
            Task {
                for _ in 0..<3 {
                    guard (try? await rig.service.listDirectory(profile: rig.profile, path: folder)) != nil else { return }
                    listed.increment()
                    if !media.isComplete { whileArriving.increment() }
                }
            }
        })
        try await waitUntil { listed.value == 3 }
        XCTAssertGreaterThan(whileArriving.value, 0)
    }

    #if os(macOS)
    func testAServerWithOneChannelStillShowsAVideoWhileItArrivesAndBrowsesAfterwards() async throws {
        let limited = try await startLimitedSSHD(sessions: 1)
        let fixture = try OpenSSHFixture()
        let key = try String(contentsOfFile: fixture.directory + "/host.pub", encoding: .utf8)
        let stores = try OpenSSHStores(fixture: OpenSSHFixture(port: limited.port))
        let identity = try await stores.identity.generate(name: "One channel")
        try fixture.authorize(identity.publicKey)
        try await stores.trust.trustUnknown(endpoint: HostEndpoint(host: "127.0.0.1", port: limited.port),
                                            key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: key)))
        let profile = try await stores.profile(identity: identity), service = stores.service()
        let folder = URL(fileURLWithPath: fixture.files + "/arriving-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { await service.disconnect(); try? FileManager.default.removeItem(at: folder) }
        let bytes = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }), clip = folder.appendingPathComponent("clip.mp4")
        try bytes.write(to: clip)
        _ = try await service.listDirectory(profile: profile, path: folder.path)
        let resolver = RemoteResourceResolver(service: service, directory: temporaryURL()), offered = LockedCount()
        let preview = try await resolver.localFileForPreview(for: "clip.mp4", in: .init(profile: profile, path: clip.path),
                                                             arriving: { _ in offered.increment() })
        XCTAssertEqual(offered.value, 1)
        XCTAssertEqual(try Data(contentsOf: preview.file), bytes)
        let listing = try await service.listDirectory(profile: profile, path: folder.path)
        XCTAssertEqual(listing.entries.map(\.name), ["clip.mp4"])
    }
    #endif
}
