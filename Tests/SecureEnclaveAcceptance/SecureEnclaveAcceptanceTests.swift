import XCTest
import Foundation
import Crypto
import NIOSSH
import Security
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
        try requireSecureEnclave()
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
        XCTAssertTrue(listing.entries.contains { $0.name == "report.md" })
        let log = try String(contentsOfFile: fixture.directory + "/sshd.log", encoding: .utf8)
        XCTAssertTrue(log.split(whereSeparator: \.isNewline).contains {
            $0.contains("Accepted publickey for \(fixture.username) ") && $0.hasSuffix("ECDSA \(identity.fingerprint)")
        }, "sshd must have accepted this key")

        await assertExportRefused(identity, from: identities)

        // A new store, as after relaunching, opens the same key from its handle.
        let relaunched = IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: enclave)
        try assertValidSignature(try await relaunched.unlock(identity))

        try await relaunched.delete(identity, referencedBy: [])
        await assertMissingSecret(identity, from: IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: enclave))
    }

    #if os(iOS)
    /// Runs on an unlocked physical device without a server or a confirmation prompt.
    func testKeychainHandleReopensOnDeviceAndRefusesExport() async throws {
        try requireSecureEnclave()
        let service = "app.remotefiles.secure-enclave-acceptance.\(UUID().uuidString)"
        let secrets = KeychainIdentitySecretStore(service: service)
        let identities = IdentityStore(secretStore: secrets, biometricStore: nil)
        let identity = try await identities.generateSecureEnclaveKey(name: "Hardware acceptance", requiringUserPresence: false)
        addTeardownBlock { try secrets.delete(reference: identity.keychainReference) }
        XCTAssertEqual(identity.algorithm, "ecdsa-sha2-nistp256")
        XCTAssertEqual(identity.secureEnclave, SecureEnclaveIdentity(requiresUserPresence: false))
        await identities.clearSession()

        let reopened = IdentityStore(secretStore: KeychainIdentitySecretStore(service: service), biometricStore: nil)
        try assertValidSignature(try await reopened.unlock(identity))
        await assertExportRefused(identity, from: reopened)
        try await reopened.delete(identity, referencedBy: [])
        let afterDeletion = IdentityStore(secretStore: KeychainIdentitySecretStore(service: service), biometricStore: nil)
        await assertMissingSecret(identity, from: afterDeletion)
    }
    #endif

    /// A person observes when the prompt appears and counts prompts. XCTest verifies the signatures.
    func testConfirmedKeySignsAndCanBeReused() async throws {
        guard ProcessInfo.processInfo.environment["SECURE_ENCLAVE_USER_PRESENCE"] == "1" else {
            return XCTFail("Set SECURE_ENCLAVE_USER_PRESENCE=1 and be ready to confirm, or filter this test out")
        }
        try requireSecureEnclave()
        let identities = IdentityStore(secretStore: AcceptanceSecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await identities.generateSecureEnclaveKey(name: "Confirmed", requiringUserPresence: true)
        print("CONFIRM NOW")
        let key = try await identities.unlock(identity, reason: "Confirm the RemoteFiles Secure Enclave acceptance test.")
        try assertValidSignature(key)
        try assertValidSignature(try await identities.unlock(identity))
        try await identities.delete(identity, referencedBy: [])
    }

    private func requireSecureEnclave() throws {
        _ = try XCTUnwrap(enclave.isAvailable ? enclave : nil, "This device has no Secure Enclave")
    }

    private func assertValidSignature(_ key: IdentityPrivateKey) throws {
        guard case .secureEnclaveP256(let enclaveKey) = key else { return XCTFail("Expected a Secure Enclave key") }
        let challenge = Data(UUID().uuidString.utf8)
        XCTAssertTrue(enclaveKey.publicKey.isValidSignature(try enclaveKey.signature(for: challenge), for: challenge))
    }

    private func assertExportRefused(_ identity: IdentityMetadata, from identities: IdentityStore) async {
        do { _ = try await identities.exportOpenSSH(identity); XCTFail("A Secure Enclave key must not export") }
        catch { XCTAssertEqual(error as? IdentityError, .notExportable) }
    }

    private func assertMissingSecret(_ identity: IdentityMetadata, from identities: IdentityStore) async {
        do { _ = try await identities.unlock(identity); XCTFail("The deleted handle must not reopen") }
        catch { XCTAssertEqual(error as? IdentityError, .missingSecret) }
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
