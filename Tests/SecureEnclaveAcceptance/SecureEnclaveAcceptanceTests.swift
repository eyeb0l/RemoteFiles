import XCTest
import Foundation
import Crypto
import NIOSSH
@testable import RemoteFilesCore

/// Opt-in: the real Secure Enclave, signing in to the isolated OpenSSH fixture. CI machines and the Simulator
/// have no Secure Enclave, so this is kept outside the default target; see README.md. Missing configuration fails.
final class SecureEnclaveAcceptanceTests: XCTestCase {
    private var enclave: CryptoKitSecureEnclaveKeyStore {
        // A locked Mac refuses keys of the default "when unlocked" class; an unattended run may choose
        // "after first unlock". The app always uses the default.
        ProcessInfo.processInfo.environment["SECURE_ENCLAVE_ACCESSIBILITY"] == "afterFirstUnlock"
            ? CryptoKitSecureEnclaveKeyStore(accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
            : CryptoKitSecureEnclaveKeyStore()
    }

    func testSecureEnclaveKeySignsInToOpenSSHAndNeverLeavesTheDevice() async throws {
        XCTAssertTrue(enclave.isAvailable, "This machine has no Secure Enclave")
        let fixture = try FixtureServer()
        let folder = URL(fileURLWithPath: fixture.directory).appendingPathComponent("secure-enclave-" + UUID().uuidString)
        let secrets = AcceptanceSecrets()
        let identities = IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: enclave)
        let identity = try await identities.generateSecureEnclaveKey(name: "Secure Enclave", requiringUserPresence: false)
        print("SECURE ENCLAVE KEY \(identity.fingerprint)")
        try fixture.authorize(identity.publicKey)

        let metadata = try MetadataStore(fileURL: folder.appendingPathComponent("metadata.json"))
        let trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
        let hostKey = try String(contentsOfFile: fixture.directory + "/host.pub", encoding: .utf8)
        try await trust.trustUnknown(endpoint: HostEndpoint(host: "127.0.0.1", port: fixture.port),
                                     key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: hostKey)))
        let profile = ConnectionProfile(name: "Secure Enclave", host: "127.0.0.1", port: fixture.port, username: fixture.username,
                                        identityID: identity.id, startingDirectory: fixture.directory + "/files")
        var saved = AppMetadata(); saved.identities = [identity]; saved.connections = [profile]
        try await metadata.save(saved)

        let service = SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadata, timeoutSeconds: 60)
        addTeardownBlock { await service.disconnect() }
        let listing = try await service.listDirectory(profile: profile, path: fixture.directory + "/files")
        XCTAssertFalse(listing.entries.isEmpty)
        let log = try String(contentsOfFile: fixture.directory + "/sshd.log", encoding: .utf8)
        XCTAssertTrue(log.contains("Accepted publickey for \(fixture.username)") && log.contains("ECDSA \(identity.fingerprint)"),
                      "sshd must have accepted this key")

        do { _ = try await identities.exportOpenSSH(identity); XCTFail("A Secure Enclave key must not export") }
        catch { XCTAssertEqual(error as? IdentityError, .notExportable) }

        // A new store, as after relaunching, opens the same key from its handle.
        let relaunched = IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: enclave)
        let key = try await relaunched.unlock(identity)
        guard case .secureEnclaveP256(let enclaveKey) = key else { return XCTFail("Expected a Secure Enclave key, got \(key)") }
        let message = Data("RemoteFiles".utf8)
        XCTAssertTrue(enclaveKey.publicKey.isValidSignature(try enclaveKey.signature(for: message), for: message))

        try await relaunched.delete(identity, referencedBy: [])
        do { _ = try await IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: enclave).unlock(identity); XCTFail("Deleted") }
        catch { XCTAssertEqual(error as? IdentityError, .missingSecret) }
    }

    /// Needs a person: confirm with Touch ID, Face ID or the password when asked, once.
    func testUserPresenceIsAskedBeforeSigningAndOnlyOnce() async throws {
        guard ProcessInfo.processInfo.environment["SECURE_ENCLAVE_USER_PRESENCE"] == "1" else {
            return XCTFail("Set SECURE_ENCLAVE_USER_PRESENCE=1 and be ready to confirm, or filter this test out")
        }
        let identities = IdentityStore(secretStore: AcceptanceSecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await identities.generateSecureEnclaveKey(name: "Confirmed", requiringUserPresence: true)
        print("CONFIRM NOW")
        let key = try await identities.unlock(identity, reason: "Confirm the RemoteFiles Secure Enclave acceptance test.")
        guard case .secureEnclaveP256(let enclaveKey) = key else { return XCTFail("Expected a Secure Enclave key") }
        let started = ContinuousClock.now
        let message = Data("RemoteFiles".utf8)
        let signature = try enclaveKey.signature(for: message)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1), "Signing must use the confirmed context, not ask again")
        XCTAssertTrue(enclaveKey.publicKey.isValidSignature(signature, for: message))
        _ = try await identities.unlock(identity)
        try await identities.delete(identity, referencedBy: [])
    }
}

private struct FixtureServer {
    let directory: String, port: Int, username: String
    init() throws {
        let env = ProcessInfo.processInfo.environment
        directory = try XCTUnwrap(env["REMOTEFILES_SFTP_FIXTURE"], "Run under scripts/test-openssh.sh")
        port = try XCTUnwrap(Int(env["REMOTEFILES_SFTP_PORT"] ?? ""))
        username = try XCTUnwrap(env["REMOTEFILES_SFTP_USER"])
    }
    func authorize(_ publicKey: String) throws {
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: directory + "/authorized_keys"))
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data((publicKey + "\n").utf8))
    }
}

private final class AcceptanceSecrets: IdentitySecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func save(_ data: Data, reference: String) throws { lock.lock(); defer { lock.unlock() }; values[reference] = data }
    func load(reference: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let data = values[reference] else { throw IdentityError.missingSecret }
        return data
    }
    func delete(reference: String) throws { lock.lock(); defer { lock.unlock() }; values.removeValue(forKey: reference) }
}
