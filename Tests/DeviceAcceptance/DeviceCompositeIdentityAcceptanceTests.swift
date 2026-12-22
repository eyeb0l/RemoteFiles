import XCTest
import Foundation
import Crypto
import NIOSSH
@testable import RemoteFilesCore

/// Opt-in physical-device acceptance of the disabled `ssh-mldsa44-ed25519` prototype: the device imports keys
/// the Mac's own OpenSSH (10.6 or later) generated, signs with them and reads over SFTP from it, over its own network.
/// The server accepts composite keys alone. The lab checks its log afterwards, which these tests cannot see:
/// `scripts/device-lab.py test --suite composite`. Kept outside the default target, like the channel suite.
final class DeviceCompositeIdentityAcceptanceTests: XCTestCase {
    private func value(_ name: String) throws -> String {
        try XCTUnwrap(ProcessInfo.processInfo.environment["DEVICE_" + name], "Run scripts/device-lab.py test --suite composite")
    }

    /// The app's own store refuses the key; the opted-in one signs in with it and reads exact bytes.
    func testACompositeIdentitySignsInAndReadsOnTheDevice() async throws {
        let text = try value("COMPOSITE_KEY")
        do {
            _ = try await IdentityStore(secretStore: MemorySecrets()).importKey(name: "Device composite", openSSH: text)
            XCTFail("A store made the way the app makes it must refuse the key")
        } catch { XCTAssertEqual(error as? IdentityError, .unsupportedFormat(CompositeIdentityPolicy.disabledMessage)) }

        let identities = IdentityStore(secretStore: MemorySecrets(), experimentalCompositeIdentities: true)
        let identity = try await identities.importKey(name: "Device composite", openSSH: text)
        XCTAssertEqual(identity.fingerprint, try value("COMPOSITE_FINGERPRINT"), "ssh-keygen's own fingerprint")
        let (service, profile) = try await connection(identities, identity, port: value("COMPOSITE_PORT"))
        let begun = ContinuousClock.now
        try await assertReads(service, profile)
        let took = begun.duration(to: .now)
        print("DEVICE_COMPOSITE signed in and read needle.txt and big.bin in \(took)")
    }

    /// The key this release encrypted with its default 32 bcrypt rounds unlocks on the device and signs in.
    func testAnEncryptedCompositeIdentityUnlocksAndSignsInOnTheDevice() async throws {
        let text = try value("COMPOSITE_ENCRYPTED_KEY"), passphrase = try value("COMPOSITE_PASSPHRASE")
        let identities = IdentityStore(secretStore: MemorySecrets(), experimentalCompositeIdentities: true)
        do { _ = try await identities.importKey(name: "Encrypted", openSSH: text, passphrase: "not-the-passphrase"); XCTFail("Wrong passphrase") }
        catch { XCTAssertEqual(error as? IdentityError, .decryptionFailed) }
        let identity = try await identities.importKey(name: "Encrypted", openSSH: text, passphrase: passphrase)
        XCTAssertEqual(identity.fingerprint, try value("COMPOSITE_ENCRYPTED_FINGERPRINT"))
        XCTAssertTrue(identity.requiresPassphrase)
        await identities.clearSession()
        let (service, profile) = try await connection(identities, identity, port: value("COMPOSITE_PORT"))
        do {
            _ = try await service.readFile(profile: profile, path: try value("ROOT") + "/needle.txt", limit: 4096)
            XCTFail("A locked identity must be asked for")
        } catch let error as ConnectionIdentityUnlockRequired { XCTAssertEqual(error.identity.id, identity.id) }
        let begun = ContinuousClock.now
        _ = try await identities.unlock(identity, passphrase: passphrase)
        let took = begun.duration(to: .now)
        try await assertReads(service, profile)
        print("DEVICE_COMPOSITE_ENCRYPTED unlocked in \(took), then signed in and read needle.txt and big.bin")
    }

    /// The lab's ordinary server does not list the key: the login fails, with nothing else offered.
    func testAServerThatDoesNotListTheKeyRefusesItOnTheDevice() async throws {
        let identities = IdentityStore(secretStore: MemorySecrets(), experimentalCompositeIdentities: true)
        let identity = try await identities.importKey(name: "Device composite", openSSH: value("COMPOSITE_KEY"))
        let (service, profile) = try await connection(identities, identity, port: value("PORT"))
        do {
            _ = try await service.readFile(profile: profile, path: try value("ROOT") + "/needle.txt", limit: 4096)
            XCTFail("The server does not list this key")
        } catch RemoteFileError.authenticationFailed {}
        let connections = await service.metrics().connections
        XCTAssertEqual(connections, 0)
    }

    private func assertReads(_ service: SFTPRemoteFileService, _ profile: ConnectionProfile) async throws {
        let root = try value("ROOT")
        let small = try await service.readFile(profile: profile, path: root + "/needle.txt", limit: 4096)
        XCTAssertEqual(small, Data("network needle\n".utf8))
        let large = try await service.readFile(profile: profile, path: root + "/big.bin", limit: 16 << 20)
        let digest = SHA256.hash(data: large).map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(try value("MANIFEST").split(separator: "\n").contains("\(digest)  ./big.bin"), "big.bin differs from the server's")
        let exchange = await service.keyExchange(of: profile.id), connections = await service.metrics().connections
        XCTAssertEqual(exchange, ConnectionKeyExchange(destination: "mlkem768x25519-sha256"))
        XCTAssertEqual(connections, 1)
    }

    private func connection(_ identities: IdentityStore, _ identity: IdentityMetadata, port text: String) async throws
        -> (SFTPRemoteFileService, ConnectionProfile) {
        let host = try value("HOST"), port = try XCTUnwrap(Int(text))
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("device-composite-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let metadata = try MetadataStore(fileURL: state.appendingPathComponent("metadata.json"))
        let trust = try HostTrustStore(fileURL: state.appendingPathComponent("trust.json"))
        try await trust.trustUnknown(endpoint: .init(host: host, port: port),
                                     key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: value("HOST_KEY"))))
        let profile = ConnectionProfile(name: "Device composite", host: host, port: port, username: try value("USER"),
                                        identityID: identity.id, startingDirectory: try value("ROOT"))
        var saved = AppMetadata(); saved.identities = [identity]; saved.connections = [profile]
        try await metadata.save(saved)
        let service = SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadata, timeoutSeconds: 20)
        addTeardownBlock {
            await service.disconnect()
            try? FileManager.default.removeItem(at: state)
        }
        return (service, profile)
    }
}

private final class MemorySecrets: IdentitySecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func save(_ data: Data, reference: String) throws { lock.withLock { values[reference] = data } }
    func load(reference: String) throws -> Data {
        try lock.withLock { guard let data = values[reference] else { throw IdentityError.missingSecret }; return data }
    }
    func delete(reference: String) throws { lock.withLock { _ = values.removeValue(forKey: reference) } }
}
