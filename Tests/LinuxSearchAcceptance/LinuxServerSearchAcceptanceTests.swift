import XCTest
import Foundation
import NIOSSH
import Citadel
@testable import RemoteFilesCore

final class LinuxServerSearchAcceptanceTests: XCTestCase {
    private func connection(restricted: Bool = false) async throws -> (SFTPRemoteFileService, ConnectionProfile, String) {
        try await Self.sharedConnection(for: self, restricted: restricted)
    }

    static func sharedConnection(for test: XCTestCase, restricted: Bool = false) async throws -> (SFTPRemoteFileService, ConnectionProfile, String) {
        let env = ProcessInfo.processInfo.environment
        let local = try XCTUnwrap(env["LINUX_SEARCH_LOCAL"])
        let root = try XCTUnwrap(env["LINUX_SEARCH_ROOT"])
        let port = try XCTUnwrap(Int(env["LINUX_SEARCH_PORT"] ?? ""))
        let user = try XCTUnwrap(env["LINUX_SEARCH_USER"])
        let directory = URL(fileURLWithPath: local).appendingPathComponent(UUID().uuidString)
        let identities = IdentityStore(secretStore: LinuxSearchSecrets())
        let identity = try await identities.importKey(name: "Linux fixture", openSSH: String(contentsOfFile: local + (restricted ? "/restricted" : "/client"), encoding: .utf8))
        let metadata = try MetadataStore(fileURL: directory.appendingPathComponent("metadata.json"))
        let trust = try HostTrustStore(fileURL: directory.appendingPathComponent("trust.json"))
        let key = try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: String(contentsOfFile: local + "/host.pub", encoding: .utf8)))
        try await trust.trustUnknown(endpoint: .init(host: "127.0.0.1", port: port), key: key)
        let profile = ConnectionProfile(name: "Linux fixture", host: "127.0.0.1", port: port, username: user,
                                        identityID: identity.id, startingDirectory: root)
        var saved = AppMetadata(); saved.identities = [identity]; saved.connections = [profile]
        try await metadata.save(saved)
        let service = SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadata, timeoutSeconds: 15)
        test.addTeardownBlock { await service.disconnect() }
        return (service, profile, root)
    }

    func testProductionAdapterUsesLinuxServerForNamesAndContents() async throws {
        let (service, profile, root) = try await connection()
        var names: [String] = []
        for try await update in RemoteFolderSearch.names(matching: "needle", below: root, profile: profile, service: service, includeHidden: false) {
            names += update.matches.map(\.name)
        }
        XCTAssertEqual(Set(names), ["needle-2.txt", "needle-10.txt", "needle-link.txt"])
        var found: [RemoteFolderSearch.ContentMatch] = []
        for try await update in RemoteFolderSearch.contents(matching: "[x].*", below: root, profile: profile, service: service, includeHidden: false) {
            found += update.contentMatches
        }
        XCTAssertEqual(found.map(\.entry.name), ["needle-2.txt"])
        XCTAssertEqual(found.first?.line, 2)
        XCTAssertEqual(found.first?.snippet, "Needle café [x].*")
        var hidden: [String] = []
        for try await update in RemoteFolderSearch.names(matching: "needle", below: root, profile: profile, service: service, includeHidden: true) {
            hidden += update.matches.map(\.name)
        }
        XCTAssertEqual(hidden.count, 4)
        let metrics = await service.metrics()
        print("LINUX_SUPPORTED attempts=\(metrics.serverSearchAttempts) completed=\(metrics.serverSearchOperations) sftpReads=\(metrics.fileOperations) connections=\(metrics.connections)")
        XCTAssertEqual(metrics.serverSearchAttempts, 3)
        XCTAssertEqual(metrics.serverSearchOperations, 3, "Silent SFTP fallback is not an end-to-end pass")
        XCTAssertEqual(metrics.fileOperations, 0)
        XCTAssertEqual(metrics.connections, 1)
        let listing = try await service.listDirectory(profile: profile, path: root + "/sub")
        XCTAssertTrue(listing.entries.contains { $0.name == "source.md" })
    }

    func testLinuxServerReportsResultsBeforeItFinishes() async throws {
        let (service, profile, root) = try await connection()
        var early = 0, matches: [String] = [], finished = 0
        for try await update in RemoteFolderSearch.contents(matching: "needle", below: root + "/large", profile: profile, service: service, includeHidden: false, contentLimits: .init(maxFiles: 200)) {
            if update.isFinished { finished += 1 } else if !update.contentMatches.isEmpty { early += 1 }
            matches += update.contentMatches.map(\.entry.path)
        }
        let metrics = await service.metrics()
        print("LINUX_STREAMING early=\(early) matches=\(matches.count) completed=\(metrics.serverSearchOperations) sftpReads=\(metrics.fileOperations)")
        XCTAssertGreaterThan(early, 0, "The first results must not wait for the last")
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(matches.count, 200)
        XCTAssertEqual(Set(matches).count, 200, "No match reported twice")
        XCTAssertEqual(metrics.serverSearchOperations, 1)
        XCTAssertEqual(metrics.fileOperations, 0)
    }

    func testStoppingAtTheMatchLimitEndsTheSearchAndLeavesBrowsingUsable() async throws {
        let (service, profile, root) = try await connection()
        var matches = 0, stop: RemoteFolderSearch.Stop?
        for try await update in RemoteFolderSearch.contents(matching: "needle", below: root + "/large", profile: profile, service: service, includeHidden: false, limits: .init(maxMatches: 3)) {
            matches += update.contentMatches.count
            if update.isFinished { stop = update.stop }
        }
        XCTAssertEqual(matches, 3)
        XCTAssertEqual(stop, .matchLimit)
        let listing = try await service.listDirectory(profile: profile, path: root + "/sub")
        XCTAssertTrue(listing.entries.contains { $0.name == "source.md" })
        var again: [String] = []
        for try await update in RemoteFolderSearch.names(matching: "source", below: root + "/sub", profile: profile, service: service, includeHidden: false) { again += update.matches.map(\.name) }
        XCTAssertEqual(again, ["source.md"])
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.serverSearchOperations, 2)
        XCTAssertEqual(metrics.fileOperations, 0)
        XCTAssertEqual(metrics.connections, 1)
    }

    /// One folder the account can't open says nothing about what the server can run.
    func testAnUnreadableFolderDoesNotTurnTheHelperOffForOthers() async throws {
        let (service, profile, root) = try await connection()
        do {
            for try await _ in RemoteFolderSearch.names(matching: "needle", below: root + "/unreadable", profile: profile, service: service, includeHidden: false) { }
            XCTFail("A folder that can't be opened can't be searched")
        } catch RemoteFileError.permissionDenied { }
        var names: [String] = []
        for try await update in RemoteFolderSearch.names(matching: "source", below: root + "/sub", profile: profile, service: service, includeHidden: false) { names += update.matches.map(\.name) }
        XCTAssertEqual(names, ["source.md"])
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.serverSearchAttempts, 2)
        XCTAssertEqual(metrics.serverSearchOperations, 1, "The second search uses the helper")
        XCTAssertEqual(metrics.connections, 1)
    }

    func testSFTPOnlyLinuxAccountFallsBackAndKeepsBrowsingConnected() async throws {
        let (service, profile, root) = try await connection(restricted: true)
        for _ in 0..<2 {
            var contents: [String] = []
            for try await update in RemoteFolderSearch.contents(matching: "needle", below: root + "/sub", profile: profile, service: service, includeHidden: false) {
                contents += update.contentMatches.map(\.entry.name)
            }
            XCTAssertEqual(contents, ["source.md"])
        }
        let metrics = await service.metrics()
        print("LINUX_FALLBACK attempts=\(metrics.serverSearchAttempts) completed=\(metrics.serverSearchOperations) sftpReads=\(metrics.fileOperations) connections=\(metrics.connections)")
        XCTAssertEqual(metrics.serverSearchAttempts, 1)
        XCTAssertEqual(metrics.serverSearchOperations, 0)
        XCTAssertEqual(metrics.fileOperations, 2)
        XCTAssertEqual(metrics.connections, 1)
        _ = try await service.listDirectory(profile: profile, path: root)
    }

    func testLinuxServerRespectsLimitsAndNeverReadsEscapeLinks() async throws {
        let (service, profile, root) = try await connection()
        var limited: RemoteFolderSearch.Update?, limitedMatches = 0
        for try await update in RemoteFolderSearch.contents(matching: "needle", below: root + "/large", profile: profile, service: service, includeHidden: false, contentLimits: .init(maxFiles: 1)) {
            limited = update; limitedMatches += update.contentMatches.count
        }
        XCTAssertEqual(limited?.stop, .fileLimit)
        XCTAssertEqual(limited?.filesSearched, 1)
        XCTAssertEqual(limitedMatches, 1)
        var escapeMatches = 0
        for try await update in RemoteFolderSearch.contents(matching: "outside secret", below: root, profile: profile, service: service, includeHidden: false, limits: .init(maxDepth: 0)) { escapeMatches += update.contentMatches.count }
        XCTAssertEqual(escapeMatches, 0)
        var timed: RemoteFolderSearch.Update?
        for try await update in RemoteFolderSearch.names(matching: "needle", below: root, profile: profile, service: service, includeHidden: false, limits: .init(timeLimit: .nanoseconds(1))) { timed = update }
        XCTAssertEqual(timed?.stop, .timeLimit)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.serverSearchOperations, 3, "All limits must be enforced by the real helper")
        XCTAssertEqual(metrics.fileOperations, 0)
    }

    func testLinuxHelperRejectsDifferentKernelIdentitiesBeforeReadingData() async throws {
        let env = ProcessInfo.processInfo.environment
        let local = try XCTUnwrap(env["LINUX_SEARCH_LOCAL"])
        let root = try XCTUnwrap(env["LINUX_SEARCH_ROOT"])
        let port = try XCTUnwrap(Int(env["LINUX_SEARCH_PORT"] ?? ""))
        let user = try XCTUnwrap(env["LINUX_SEARCH_USER"])
        let identities = IdentityStore(secretStore: LinuxSearchSecrets())
        let identity = try await identities.importKey(name: "Linux identity rejection", openSSH: String(contentsOfFile: local + "/client", encoding: .utf8))
        let key = try await identities.unlock(identity)
        let trust = try HostTrustStore(fileURL: URL(fileURLWithPath: local).appendingPathComponent(UUID().uuidString + ".json"))
        let hostKey = try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: String(contentsOfFile: local + "/host.pub", encoding: .utf8)))
        let endpoint = HostEndpoint(host: "127.0.0.1", port: port)
        try await trust.trustUnknown(endpoint: endpoint, key: hostKey)
        let client = try await SSHClient.connect(to: SSHClientSettings(host: endpoint.host, port: port,
            authenticationMethod: { key.authentication(username: user) },
            hostKeyValidator: .custom(TrustValidator(store: trust, endpoint: endpoint))))
        addTeardownBlock { try? await client.close() }
        let probe = "import os,json,sys; fd=os.open(sys.argv[1],os.O_RDONLY|os.O_DIRECTORY); print(json.dumps(dict(info=open('/proc/self/fdinfo/'+str(fd)).read(),namespace=os.readlink('/proc/self/ns/mnt'))))"
        let output = try await SFTPRemoteFileService.executeSearchCommand(client: client,
            command: "python3 -I -S -B -c " + ServerFolderSearch.quote(probe) + " " + ServerFolderSearch.quote(root), timeout: 5)
        let fields = try JSONDecoder().decode([String: String].self, from: Data(output.readableBytesView))
        let valid = try ServerFolderSearch.RootIdentity(fdinfo: XCTUnwrap(fields["info"]), namespace: XCTUnwrap(fields["namespace"]))
        let cases = [
            (root, valid.inode + 1, valid.mountID, valid.namespace),
            (root, valid.inode, valid.mountID + 1, valid.namespace),
            (root, valid.inode, valid.mountID, "mnt:[0]"),
            (root + "/sub", valid.inode, valid.mountID, valid.namespace)
        ]
        for (path, inode, mountID, namespace) in cases {
            let mismatched = try ServerFolderSearch.RootIdentity(fdinfo: "ino: \(inode)\nmnt_id: \(mountID)", namespace: namespace)
            let helper = try ServerFolderSearch.helper(query: "needle", root: path, includeHidden: true,
                limits: .init(), content: .init(), identity: mismatched)
            let response = try await SFTPRemoteFileService.executeSearchCommand(client: client, command: helper.command, input: helper.input, timeout: 5)
            let value = try JSONDecoder().decode(ServerFolderSearch.Response.self, from: Data(response.readableBytesView))
            XCTAssertEqual(value.error, "unsupported")
            XCTAssertEqual(value.folders, 0)
            XCTAssertEqual(value.files, 0)
            XCTAssertEqual(value.bytes, 0)
            XCTAssertTrue(value.candidates.isEmpty)
        }
    }

    func testCancellingLinuxSearchKeepsTheConnectionUsable() async throws {
        let (service, profile, root) = try await connection()
        _ = try await service.listDirectory(profile: profile, path: root)
        let task = Task {
            for try await _ in RemoteFolderSearch.contents(matching: "needle", below: root + "/large", profile: profile, service: service, includeHidden: false) { }
            try Task.checkCancellation()
        }
        while await service.metrics().serverSearchAttempts == 0 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(150))
        let start = ContinuousClock.now
        task.cancel()
        do { try await task.value; XCTFail("Search must be cancelled") } catch is CancellationError { }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        _ = try await service.listDirectory(profile: profile, path: root + "/sub")
        var names: [String] = []
        for try await update in RemoteFolderSearch.names(matching: "source", below: root + "/sub", profile: profile, service: service, includeHidden: false) { names += update.matches.map(\.name) }
        XCTAssertEqual(names, ["source.md"])
        let metrics = await service.metrics()
        XCTAssertGreaterThanOrEqual(metrics.serverSearchOperations, 1)
        XCTAssertEqual(metrics.connections, 1)
    }
}

/// Runs against a fixture daemon whose `MaxSessions` is `LINUX_SEARCH_MAX_SESSIONS`. The helper needs a private SFTP
/// channel and an exec channel beside browsing's: with room for them it must still be used, including straight after
/// a cancelled search whose channels the server has not yet freed; without, the SFTP search must give the same results.
final class LinuxServerChannelLimitAcceptanceTests: XCTestCase {
    func testHelperSearchUnderTheServersChannelLimit() async throws {
        let sessions = try XCTUnwrap(Int(ProcessInfo.processInfo.environment["LINUX_SEARCH_MAX_SESSIONS"] ?? ""))
        let (service, profile, root) = try await LinuxServerSearchAcceptanceTests.sharedConnection(for: self)
        // Browsing, and a background listing that opens the walk's channel where the server allows one.
        _ = try await service.listDirectory(profile: profile, path: root)
        _ = try await service.listDirectoryInBackground(profile: profile, path: root + "/sub")
        func contents(_ query: String, below folder: String) async throws -> [String] {
            var found: [String] = []
            for try await update in RemoteFolderSearch.contents(matching: query, below: folder, profile: profile, service: service, includeHidden: false) {
                found += update.contentMatches.map(\.entry.name)
            }
            return found
        }
        let first = try await contents("[x].*", below: root)
        XCTAssertEqual(first, ["needle-2.txt"])
        // Cancel a search mid-way, then search at once: its channels may not have been freed yet.
        let cancelled = Task {
            for try await _ in RemoteFolderSearch.contents(matching: "needle", below: root + "/large", profile: profile, service: service, includeHidden: false) { }
        }
        while await service.metrics().serverSearchAttempts < 2 && sessions >= 3 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(150))
        cancelled.cancel()
        _ = await cancelled.result
        let after = try await contents("needle", below: root + "/sub")
        XCTAssertEqual(after, ["source.md"])
        let listing = try await service.listDirectory(profile: profile, path: root + "/sub")
        XCTAssertTrue(listing.entries.contains { $0.name == "source.md" })
        let metrics = await service.metrics()
        print("LINUX_CHANNELS sessions=\(sessions) attempts=\(metrics.serverSearchAttempts) completed=\(metrics.serverSearchOperations) sftpReads=\(metrics.fileOperations) channels=\(metrics.sftpChannels) connections=\(metrics.connections)")
        XCTAssertEqual(metrics.connections, 1, "A channel limit must not cost the authenticated connection")
        if sessions >= 3 {
            XCTAssertEqual(metrics.serverSearchAttempts, 3)
            XCTAssertEqual(metrics.serverSearchOperations, 2, "The searches before and after the cancelled one use the helper")
            XCTAssertEqual(metrics.fileOperations, 0)
        } else {
            XCTAssertEqual(metrics.serverSearchAttempts, 1, "Browsing alone leaves no room: remembered for the connection")
            XCTAssertEqual(metrics.serverSearchOperations, 0)
            XCTAssertGreaterThan(metrics.fileOperations, 0)
        }
    }
}

private final class LinuxSearchSecrets: IdentitySecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func save(_ data: Data, reference: String) throws { lock.lock(); defer { lock.unlock() }; values[reference] = data }
    func load(reference: String) throws -> Data { lock.lock(); defer { lock.unlock() }; guard let data = values[reference] else { throw IdentityError.missingSecret }; return data }
    func delete(reference: String) throws { lock.lock(); defer { lock.unlock() }; values.removeValue(forKey: reference) }
}
