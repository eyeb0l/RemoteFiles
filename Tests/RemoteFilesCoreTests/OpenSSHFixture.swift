import Foundation
import NIOSSH
import XCTest
@testable import RemoteFilesCore

/// The disposable OpenSSH server that `scripts/test-openssh.sh` starts. Skips the test when there isn't one.
struct OpenSSHFixture {
    let directory: String
    let port: Int
    let username: String
    var files: String { directory + "/files" }
    var endpoint: HostEndpoint { HostEndpoint(host: "127.0.0.1", port: port) }
    init(port overridePort: Int? = nil) throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["REMOTEFILES_SFTP_FIXTURE"],
              let port = Int(env["REMOTEFILES_SFTP_PORT"] ?? ""),
              let username = env["REMOTEFILES_SFTP_USER"] else {
            throw XCTSkip("Run scripts/test-openssh.sh to create an isolated real OpenSSH fixture.")
        }
        self.directory = directory; self.port = overridePort ?? port; self.username = username
    }
    func authorize(_ publicKey: String) throws {
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: directory + "/authorized_keys"))
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data((publicKey + "\n").utf8))
    }
}

/// One client's own identities, saved connections and trusted hosts, kept inside the fixture's folder.
struct OpenSSHStores {
    let fixture: OpenSSHFixture
    let identity: IdentityStore
    let metadata: MetadataStore
    let trust: HostTrustStore
    init(fixture: OpenSSHFixture) throws {
        self.fixture = fixture
        let folder = URL(fileURLWithPath: fixture.directory).appendingPathComponent(UUID().uuidString)
        identity = IdentityStore(secretStore: FixtureIdentitySecrets())
        metadata = try MetadataStore(fileURL: folder.appendingPathComponent("metadata.json"))
        trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
    }
    func profile(identity: IdentityMetadata) async throws -> ConnectionProfile {
        let profile = ConnectionProfile(name: "OpenSSH fixture", host: "127.0.0.1", port: fixture.port,
                                        username: fixture.username, identityID: identity.id,
                                        startingDirectory: fixture.files)
        var value = AppMetadata()
        value.identities = [identity]; value.connections = [profile]
        try await metadata.save(value)
        return profile
    }
    /// Trusts the fixture's host key, at its own port or at a relay in front of it, reached
    /// directly or through the given jump host.
    func trustFixtureHost(port: Int? = nil, through jumpHost: HostEndpoint? = nil) async throws {
        let publicKey = try String(contentsOfFile: fixture.directory + "/host.pub", encoding: .utf8)
        let details = try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: publicKey))
        try await trust.trustUnknown(endpoint: HostEndpoint(host: "127.0.0.1", port: port ?? fixture.port, via: jumpHost), key: details)
    }
    /// Trusts the fixture's jump server for this connection, and returns its address.
    @discardableResult
    func trustJumpHost(of profile: ConnectionProfile) async throws -> HostEndpoint {
        let hop = try XCTUnwrap(profile.jumpHost), endpoint = HostEndpoint(host: hop.host, port: hop.port)
        let publicKey = try String(contentsOfFile: fixture.directory + "/jump-host.pub", encoding: .utf8)
        try await trust.trustUnknown(endpoint: endpoint, key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: publicKey)))
        return endpoint
    }
    /// Functional checks use the benchmark's 60-second budget rather than the 15-second interactive
    /// deadline. The fixture is macOS sshd, which resolves the owner and group of every listed entry
    /// through opendirectoryd; while a fresh CI simulator finishes booting, a passing run measured
    /// 15.9 s for the 1,000-entry folder although file reads stayed in milliseconds. Deadline
    /// behaviour keeps its own explicit short-timeout tests.
    ///
    /// Tests disconnect in an async teardown block. A disconnect started from `defer` closes the socket
    /// while a timed-out operation is still draining, and on iOS XCTest then reported that operation's
    /// `NIOSSHError.tcpShutdown` as the test's error instead of the `timedOut` it threw.
    func service(timeoutSeconds: UInt64 = 60) -> SFTPRemoteFileService {
        SFTPRemoteFileService(identityStore: identity, trustStore: trust, metadataStore: metadata,
                              timeoutSeconds: timeoutSeconds)
    }
}

extension XCTestCase {
    /// A service signed in to the fixture with a new key, for tests that need nothing else from the stores.
    func connectedToOpenSSH(name: String, port: Int? = nil) async throws
        -> (fixture: OpenSSHFixture, service: SFTPRemoteFileService, profile: ConnectionProfile) {
        let fixture = try OpenSSHFixture(port: port), stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: name)
        try fixture.authorize(key.publicKey)
        try await stores.trustFixtureHost()
        let profile = try await stores.profile(identity: key), service = stores.service()
        addTeardownBlock { await service.disconnect() }
        return (fixture, service, profile)
    }
}
