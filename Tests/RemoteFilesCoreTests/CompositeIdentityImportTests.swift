import XCTest
import Foundation
import Crypto
import NIOCore
import NIOPosix
@_spi(CompositeIdentity) import Citadel
@testable import NIOSSH
@testable import RemoteFilesCore

/// The gated importer for `ssh-mldsa44-ed25519` identities, on key files assembled here from RFC 10073's
/// published test seeds. No OpenSSH binary is needed, so these run on every platform; files written by
/// the real `ssh-keygen` are covered by `CompositeIdentityOpenSSHTests`.
final class CompositeIdentityImportTests: XCTestCase {
    private let fixture = CompositeIdentityFixture()

    // MARK: The gate

    func testEveryStoreTheAppCreatesRefusesCompositeKeysAndSavesNothing() async throws {
        let secrets = CompositeFixtureSecrets()
        for store in [IdentityStore(secretStore: secrets), IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: nil)] {
            do {
                _ = try await store.importKey(name: "Composite", openSSH: fixture.text())
                XCTFail("Composite identities are disabled unless a test opts in")
            } catch { XCTAssertEqual(error as? IdentityError, .unsupportedFormat(CompositeIdentityPolicy.disabledMessage)) }
        }
        XCTAssertTrue(secrets.isEmpty, "A refused import stores nothing")
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(fixture.text(), passphrase: nil)) {
            XCTAssertEqual($0 as? IdentityError, .unsupportedFormat(CompositeIdentityPolicy.disabledMessage))
        }
        // The shared store the app uses is one of these.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("composite-gate-\(UUID().uuidString)")
        do {
            _ = try await IdentityStore.shared(directory: directory).importKey(name: "Composite", openSSH: fixture.text())
            XCTFail("The app's shared store must refuse")
        } catch { XCTAssertEqual(error as? IdentityError, .unsupportedFormat(CompositeIdentityPolicy.disabledMessage)) }
    }

    func testAStoreWithoutTheGateCannotUnlockACompositeIdentitySavedByOneWithIt() async throws {
        let secrets = CompositeFixtureSecrets()
        let identity = try await IdentityStore(secretStore: secrets, experimentalCompositeIdentities: true)
            .importKey(name: "Composite", openSSH: fixture.text())
        for store in [IdentityStore(secretStore: secrets), IdentityStore(secretStore: secrets, experimentalCompositeIdentities: false)] {
            do { _ = try await store.unlock(identity); XCTFail("The gate applies to unlocking as well as importing") }
            catch { XCTAssertEqual(error as? IdentityError, .unsupportedFormat(CompositeIdentityPolicy.disabledMessage)) }
        }
    }

    func testGenerationStaysEd25519WithTheGateOn() async throws {
        let store = IdentityStore(secretStore: CompositeFixtureSecrets(), experimentalCompositeIdentities: true)
        let generated = try await store.generate(name: "Generated")
        XCTAssertEqual(generated.algorithm, "ssh-ed25519")
        XCTAssertFalse(store.canGenerateSecureEnclaveKeys)
    }

    // MARK: Import

    func testImportDerivesBothPublicKeysAndRecordsCanonicalSecretFreeMetadata() async throws {
        let secrets = CompositeFixtureSecrets()
        let store = IdentityStore(secretStore: secrets, experimentalCompositeIdentities: true)
        let text = fixture.text(comment: "disposable@fixture")
        let identity = try await store.importKey(name: "Composite", openSSH: text)
        XCTAssertEqual(identity.algorithm, "ssh-mldsa44-ed25519")
        XCTAssertEqual(identity.algorithmName, "ML-DSA-44 + Ed25519")
        XCTAssertFalse(identity.requiresPassphrase)
        XCTAssertNil(identity.secureEnclave)
        // The canonical key is the name and one 1,344-byte string; the fingerprint hashes all 1,371 bytes.
        XCTAssertEqual(fixture.publicBlob.count, 1371)
        XCTAssertEqual(identity.publicKey, "ssh-mldsa44-ed25519 " + fixture.publicBlob.base64EncodedString())
        XCTAssertEqual(identity.fingerprint, "SHA256:" + Data(SHA256.hash(data: fixture.publicBlob)).base64EncodedString().replacingOccurrences(of: "=", with: ""))
        // Metadata holds neither seed in any encoding.
        let document = try XCTUnwrap(String(data: JSONEncoder().encode(identity), encoding: .utf8))
        for seed in [fixture.seeds.prefix(32), fixture.seeds.suffix(32), fixture.seeds] {
            XCTAssertFalse(document.contains(Data(seed).base64EncodedString()))
            XCTAssertFalse(document.contains(Data(seed).map { String(format: "%02x", $0) }.joined()))
        }
        // The secret store keeps the imported original, byte for byte, and nothing derived from it.
        let stored = try JSONSerialization.jsonObject(with: secrets.load(reference: identity.keychainReference)) as? [String: Any]
        XCTAssertEqual(stored?["format"] as? String, "importedOpenSSH")
        XCTAssertTrue((stored?["bytes"] as? String) == Data(text.utf8).base64EncodedString())
        XCTAssertEqual(secrets.count, 1)
        let exported = try await store.exportOpenSSH(identity)
        XCTAssertTrue(exported == Data(text.utf8), "Export is the original file")
        XCTAssertEqual(identity.exportFilename, "id_mldsa44_ed25519")
    }

    func testUnlockedKeySignsAsTheImportedKeyAndLocksWithTheSession() async throws {
        let store = IdentityStore(secretStore: CompositeFixtureSecrets(), experimentalCompositeIdentities: true)
        let identity = try await store.importKey(name: "Composite", openSSH: fixture.text())
        let key = try await store.unlock(identity)
        guard case .mldsa44Ed25519 = key else { return XCTFail("The composite key is used as itself, not as a component") }
        XCTAssertEqual(String(openSSHPublicKey: key.nioPrivateKey.publicKey), identity.publicKey)
        let payload = UserAuthSignablePayload(sessionIdentifier: ByteBuffer(repeating: 7, count: 32), userName: "fixture",
                                              serviceName: "ssh-connection", publicKey: key.nioPrivateKey.publicKey)
        let signature = try key.nioPrivateKey.sign(payload)
        XCTAssertTrue(key.nioPrivateKey.publicKey.isValidSignature(signature, for: payload))
        var wire = ByteBuffer(); wire.writeSSHSignature(signature)
        XCTAssertEqual(wire.readableBytes, 4 + 19 + 4 + 2484)
        // The vector's own public key verifies it too: the imported key is the file's key.
        let published = try MLDSA44Ed25519PublicKey(rawRepresentation: RFC10073Vectors.composite.publicKey)
        let composite = try MLDSA44Ed25519Signature(sshWireRepresentation: Data(wire.readableBytesView))
        XCTAssertTrue(published.isValidSignature(composite, for: Data(payload.bytes.readableBytesView)))
        // Deleting, like clearing the session, drops the unlocked key.
        try await store.delete(identity, referencedBy: [])
        do { _ = try await store.unlock(identity); XCTFail("Deleted") } catch { XCTAssertEqual(error as? IdentityError, .missingSecret) }
    }

    // MARK: What is refused

    func testTheOpenSSH104And105KeyTypeIsRefusedWithARegenerationHintWhateverTheGate() async throws {
        let old = fixture.text(algorithm: "ssh-mldsa44-ed25519@openssh.com")
        for allowing in [false, true] {
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(old, passphrase: nil, allowingComposite: allowing)) { error in
                XCTAssertEqual(error as? IdentityError, .unsupportedFormat(CompositeIdentityPolicy.supersededMessage))
                XCTAssertTrue(error.localizedDescription.contains("ssh-keygen -t mldsa44-ed25519"))
            }
        }
        // A file that names the old type outside and the new one inside is not relabelled either.
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(fixture.text(privateAlgorithm: "ssh-mldsa44-ed25519@openssh.com"),
                                                             passphrase: nil, allowingComposite: true)) {
            XCTAssertEqual($0 as? IdentityError, .malformedKey)
        }
        XCTAssertThrowsError(try MLDSA44Ed25519PrivateKey(sshOpenSSH: old))
    }

    func testMismatchedAndMisshapenKeysAreMalformedAndLeaveNothingBehind() async throws {
        let seeds = fixture.seeds, publicKey = fixture.publicKey
        var alteredMLDSA = publicKey; alteredMLDSA[100] ^= 0x01
        var alteredEd25519 = publicKey; alteredEd25519[1343] ^= 0x01
        var otherSeeds = seeds; otherSeeds[0] ^= 0x01
        let swappedSeeds = Data(seeds.suffix(32) + seeds.prefix(32))
        let swappedPublic = Data(publicKey.suffix(32) + publicKey.prefix(1312))
        let field = CompositeIdentityFixture.field
        let cases: [(String, String)] = [
            ("outer ML-DSA public key altered", fixture.text(outerPublicKey: alteredMLDSA)),
            ("outer Ed25519 public key altered", fixture.text(outerPublicKey: alteredEd25519)),
            ("repeated ML-DSA public key altered", fixture.text(innerPublicKey: alteredMLDSA)),
            ("repeated Ed25519 public key altered", fixture.text(innerPublicKey: alteredEd25519)),
            ("both public copies altered alike", fixture.text(outerPublicKey: alteredEd25519, innerPublicKey: alteredEd25519)),
            ("public components swapped", fixture.text(outerPublicKey: swappedPublic, innerPublicKey: swappedPublic)),
            ("seeds for another key", fixture.text(seeds: otherSeeds)),
            ("seeds swapped", fixture.text(seeds: swappedSeeds)),
            ("63 seed bytes", fixture.text(seeds: seeds.dropLast())),
            ("65 seed bytes", fixture.text(seeds: seeds + [0])),
            ("one seed", fixture.text(seeds: seeds.prefix(32))),
            ("seeds as two strings", fixture.text(rawSeedFields: field(seeds.prefix(32)) + field(seeds.suffix(32)))),
            ("public key one byte short", fixture.text(outerPublicKey: publicKey.dropLast(), innerPublicKey: publicKey.dropLast())),
            ("public key one byte long", fixture.text(outerPublicKey: publicKey + [0], innerPublicKey: publicKey + [0])),
            ("public key as two strings", fixture.text(rawOuterPublicFields: field(publicKey.prefix(1312)) + field(publicKey.suffix(32)))),
            ("data after the public key", fixture.text(extraPublicBytes: Data([0]))),
            ("another key type inside", fixture.text(privateAlgorithm: "ssh-ed25519")),
            ("check integers differ", fixture.text(checks: (1, 2))),
            ("no comment", fixture.text(omitComment: true)),
            ("damaged padding", fixture.text(badPadding: true)),
            ("a second block of padding", fixture.text(extraPadding: 8)),
            ("data after the private section", fixture.text(trailingContainerBytes: Data([0, 0, 0, 0]))),
        ]
        let secrets = CompositeFixtureSecrets()
        let store = IdentityStore(secretStore: secrets, experimentalCompositeIdentities: true)
        for (name, text) in cases {
            do {
                _ = try await store.importKey(name: name, openSSH: text)
                XCTFail("Imported a key with \(name)")
            } catch {
                XCTAssertEqual(error as? IdentityError, .malformedKey, name)
                XCTAssertFalse(error.localizedDescription.contains(seeds.base64EncodedString()), name)
            }
            // Citadel's parser refuses the same file on its own.
            XCTAssertThrowsError(try MLDSA44Ed25519PrivateKey(sshOpenSSH: text), name)
        }
        XCTAssertTrue(secrets.isEmpty, "No failed import reaches the secret store")
        do {
            _ = try await store.importKey(name: "Two keys", openSSH: fixture.text(keyCount: 2))
            XCTFail("Only single-key files are supported")
        } catch { guard case IdentityError.unsupportedFormat = error else { return XCTFail("\(error)") } }
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(fixture.publicLine, passphrase: nil, allowingComposite: true)) {
            XCTAssertEqual($0 as? IdentityError, .publicKeyOnly)
        }
    }

    func testEveryPaddingLengthIsCheckedForACompositeKey() throws {
        for count in 0..<8 {
            let comment = String(repeating: "x", count: count)
            XCTAssertNoThrow(try OpenSSHIdentityParser.parse(fixture.text(comment: comment), passphrase: nil, allowingComposite: true))
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(fixture.text(comment: comment, badPadding: true), passphrase: nil, allowingComposite: true))
        }
    }

    // MARK: Paths that are deferred stay closed

    func testNoFaceIDCopyCanBeMadeOrReadForACompositeIdentity() async throws {
        let biometrics = RecordingBiometricStore()
        let store = IdentityStore(secretStore: CompositeFixtureSecrets(), biometricStore: biometrics, experimentalCompositeIdentities: true)
        let imported = try await store.importKey(name: "Composite", openSSH: fixture.text())
        // Even metadata claiming a passphrase, as an encrypted import has, gets no copy.
        let encrypted = IdentityMetadata(id: imported.id, name: imported.name, algorithm: imported.algorithm, publicKey: imported.publicKey,
                                         fingerprint: imported.fingerprint, requiresPassphrase: true, keychainReference: imported.keychainReference)
        XCTAssertFalse(imported.supportsBiometricUnlock); XCTAssertFalse(encrypted.supportsBiometricUnlock)
        let key = try await store.unlock(imported)
        XCTAssertFalse(key.hasStorableRepresentation)
        XCTAssertTrue(key.rawRepresentation.isEmpty, "No seed leaves the key")
        for identity in [imported, encrypted] {
            do { try await store.enableBiometricUnlock(identity); XCTFail("No Face ID copy of a composite key") }
            catch IdentityError.unsupportedFormat { } catch IdentityError.missingPassphrase { XCTAssertFalse(identity.requiresPassphrase) }
        }
        XCTAssertEqual(biometrics.saves, 0)
        XCTAssertThrowsError(try IdentityPrivateKey(algorithm: "ssh-mldsa44-ed25519", bytes: fixture.seeds)) {
            XCTAssertEqual($0 as? IdentityError, .malformedKey)
        }
        // A copy planted for it is never used, and is deleted.
        await store.clearSession()
        let planted = try JSONSerialization.data(withJSONObject: ["version": 1, "format": "biometricSigningKey", "bytes": fixture.seeds.base64EncodedString()])
        biometrics.plant(planted, reference: encrypted.keychainReference)
        do { _ = try await store.unlockWithBiometrics(encrypted, reason: "test"); XCTFail("A planted copy must not unlock") }
        catch { XCTAssertEqual(error as? IdentityError, .biometricsUnavailable) }
        XCTAssertFalse(biometrics.contains(reference: encrypted.keychainReference))
    }

    func testPublicKeyInstallationRefusesACompositeIdentityBeforeAnyConnection() async throws {
        let store = IdentityStore(secretStore: CompositeFixtureSecrets(), experimentalCompositeIdentities: true)
        let identity = try await store.importKey(name: "Composite", openSSH: fixture.text())
        XCTAssertThrowsError(try PublicKeyInstallationRequest(host: "127.0.0.1", port: 22, username: "fixture", identity: identity)) { error in
            guard case PublicKeyInstallationError.invalidPublicKey = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: What is offered

    /// The key is offered once, under its own name. A refusal ends authentication: no component key,
    /// other identity or password follows.
    func testAuthenticationOffersTheCompositeKeyOnceAndThenNothing() async throws {
        let store = IdentityStore(secretStore: CompositeFixtureSecrets(), experimentalCompositeIdentities: true)
        let identity = try await store.importKey(name: "Composite", openSSH: fixture.text())
        let method = try await store.unlock(identity).authentication(username: "fixture")
        let loop = MultiThreadedEventLoopGroup.singleton.any()
        let first = loop.makePromise(of: NIOSSHUserAuthenticationOffer?.self)
        method.nextAuthenticationType(availableMethods: .all, nextChallengePromise: first)
        let offered = try await first.futureResult.get()
        let offer = try XCTUnwrap(offered)
        XCTAssertEqual(offer.username, "fixture")
        guard case .privateKey(let key) = offer.offer else { return XCTFail("A public-key offer") }
        XCTAssertEqual(String(openSSHPublicKey: key.publicKey), identity.publicKey)
        XCTAssertEqual(String(decoding: key.publicKey.authenticationAlgorithm, as: UTF8.self), "ssh-mldsa44-ed25519")
        XCTAssertEqual(String(decoding: key.publicKey.keyPrefix, as: UTF8.self), "ssh-mldsa44-ed25519")
        for _ in 0..<2 {
            let next = loop.makePromise(of: NIOSSHUserAuthenticationOffer?.self)
            method.nextAuthenticationType(availableMethods: .all, nextChallengePromise: next)
            do { _ = try await next.futureResult.get(); XCTFail("Nothing follows the one offer") }
            catch { XCTAssertEqual(error as? SSHClientError, .allAuthenticationOptionsFailed) }
        }
        XCTAssertFalse(method.hasOfferedPassword)
        // A server that takes no public keys gets no offer at all.
        let passwordOnly = try await store.unlock(identity).authentication(username: "fixture")
        let refused = loop.makePromise(of: NIOSSHUserAuthenticationOffer?.self)
        passwordOnly.nextAuthenticationType(availableMethods: .password, nextChallengePromise: refused)
        do { _ = try await refused.futureResult.get(); XCTFail("No offer without public-key authentication") }
        catch { XCTAssertEqual(error as? SSHClientError, .unsupportedPrivateKeyAuthentication) }
        XCTAssertFalse(passwordOnly.hasOfferedPassword)
    }

    /// Importing, unlocking and signing never registers the key type: registration would add it to the
    /// host-key algorithms every later connection proposes.
    /// The SSH stack signs on its event loop, so the signature's cost is time nothing else on that connection
    /// runs. Measured rather than assumed; ML-DSA signing retries internally, so the worst case is reported too.
    func testSigningCostIsSmallEnoughToRunOnTheEventLoop() async throws {
        let store = IdentityStore(secretStore: CompositeFixtureSecrets(), experimentalCompositeIdentities: true)
        let key = try await store.unlock(try await store.importKey(name: "Composite", openSSH: fixture.text()))
        let ordinary = try await store.unlock(try await store.generate(name: "Ed25519"))
        func measure(_ key: IdentityPrivateKey) throws -> (median: Duration, worst: Duration) {
            let payload = UserAuthSignablePayload(sessionIdentifier: ByteBuffer(repeating: 7, count: 64), userName: "fixture",
                                                  serviceName: "ssh-connection", publicKey: key.nioPrivateKey.publicKey)
            let clock = ContinuousClock()
            let times = try (0..<200).map { _ in try clock.measure { _ = try key.nioPrivateKey.sign(payload) } }.sorted()
            return (times[times.count / 2], times[times.count - 1])
        }
        let composite = try measure(key), ed25519 = try measure(ordinary)
        print("[composite-evidence] signing: composite median \(composite.median) worst \(composite.worst) of 200; "
            + "Ed25519 median \(ed25519.median) worst \(ed25519.worst)")
        XCTAssertLessThan(composite.median, .milliseconds(20))
        XCTAssertLessThan(composite.worst, .milliseconds(250))
    }

    func testUsingACompositeIdentityRegistersNothingWithTheSSHStack() async throws {
        let hostKeys = SSHKeyExchangeStateMachine.supportedServerHostKeyAlgorithms
        let store = IdentityStore(secretStore: CompositeFixtureSecrets(), experimentalCompositeIdentities: true)
        let identity = try await store.importKey(name: "Composite", openSSH: fixture.text())
        let key = try await store.unlock(identity)
        _ = key.authentication(username: "fixture")
        let payload = UserAuthSignablePayload(sessionIdentifier: ByteBuffer(repeating: 1, count: 32), userName: "fixture",
                                              serviceName: "ssh-connection", publicKey: key.nioPrivateKey.publicKey)
        _ = try key.nioPrivateKey.sign(payload)
        XCTAssertEqual(SSHKeyExchangeStateMachine.supportedServerHostKeyAlgorithms, hostKeys)
        XCTAssertEqual(SSHKeyExchangeStateMachine.supportedServerHostKeyAlgorithms, SSHKeyExchangeStateMachine.bundledServerHostKeyAlgorithms)
        XCTAssertTrue(NIOSSHPublicKey.customPublicKeyAlgorithms.isEmpty)
        XCTAssertTrue(NIOSSHPublicKey.customSignatures.isEmpty)
        // So the stack cannot read such a key or signature from a peer, as a host key would need.
        XCTAssertThrowsError(try NIOSSHPublicKey(openSSHPublicKey: identity.publicKey))
    }
}

/// An unencrypted `openssh-key-v1` file for an `ssh-mldsa44-ed25519` key, laid out as OpenSSH 10.6
/// writes it, from RFC 10073's published composite test seeds. Every part can be replaced to build a
/// file a parser must refuse. Markers are assembled so secret scanners do not flag this source.
struct CompositeIdentityFixture {
    let seeds = RFC10073Vectors.composite.seed
    let publicKey = RFC10073Vectors.composite.publicKey
    static let algorithm = "ssh-mldsa44-ed25519"
    var publicBlob: Data { Self.field(Data(Self.algorithm.utf8)) + Self.field(publicKey) }
    var publicLine: String { Self.algorithm + " " + publicBlob.base64EncodedString() }

    func text(algorithm: String = CompositeIdentityFixture.algorithm, privateAlgorithm: String? = nil,
              outerPublicKey: Data? = nil, innerPublicKey: Data? = nil, seeds: Data? = nil,
              rawOuterPublicFields: Data? = nil, rawSeedFields: Data? = nil, extraPublicBytes: Data = Data(),
              comment: String = "", checks: (UInt32, UInt32) = (0x2A2A_2A2A, 0x2A2A_2A2A), omitComment: Bool = false,
              badPadding: Bool = false, extraPadding: Int = 0, keyCount: Int = 1,
              trailingContainerBytes: Data = Data()) -> String {
        let field = Self.field
        let outer = field(Data(algorithm.utf8)) + (rawOuterPublicFields ?? field(outerPublicKey ?? publicKey)) + extraPublicBytes
        var secret = Self.integer(checks.0) + Self.integer(checks.1) + field(Data((privateAlgorithm ?? algorithm).utf8))
        secret += field(innerPublicKey ?? publicKey) + (rawSeedFields ?? field(seeds ?? self.seeds))
        if !omitComment { secret += field(Data(comment.utf8)) }
        let padding = (8 - secret.count % 8) % 8 + extraPadding
        if padding > 0 { secret += Data((1...padding).map { UInt8($0) }) }
        if badPadding {
            if padding == 0 { secret += Data([1, 2, 3, 4, 5, 6, 7, 9]) } else { secret[secret.count - 1] ^= 0x40 }
        }
        let data = Data("openssh-key-v1\0".utf8) + field(Data("none".utf8)) + field(Data("none".utf8)) + field(Data())
            + Self.integer(UInt32(keyCount)) + field(outer) + field(secret) + trailingContainerBytes
        let label = "OPENSSH " + "PRIVATE " + "KEY"
        let body = data.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n" + body + "\n-----END \(label)-----\n"
    }

    static func integer(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    static func field(_ data: Data) -> Data { integer(UInt32(data.count)) + data }
}

final class CompositeFixtureSecrets: IdentitySecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    var count: Int { lock.lock(); defer { lock.unlock() }; return values.count }
    var isEmpty: Bool { count == 0 }
    func save(_ data: Data, reference: String) throws { lock.lock(); defer { lock.unlock() }; values[reference] = data }
    func load(reference: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let data = values[reference] else { throw IdentityError.missingSecret }
        return data
    }
    func delete(reference: String) throws { lock.lock(); defer { lock.unlock() }; values.removeValue(forKey: reference) }
}

private final class RecordingBiometricStore: BiometricKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var saved = 0
    var saves: Int { lock.lock(); defer { lock.unlock() }; return saved }
    func plant(_ data: Data, reference: String) { lock.lock(); storage[reference] = data; lock.unlock() }
    func save(_ data: Data, reference: String) throws { lock.lock(); storage[reference] = data; saved += 1; lock.unlock() }
    func load(reference: String, reason: String) async throws -> Data {
        guard let data = lock.withLock({ storage[reference] }) else { throw IdentityError.biometricsUnavailable }
        return data
    }
    func contains(reference: String) -> Bool { lock.lock(); defer { lock.unlock() }; return storage[reference] != nil }
    func delete(reference: String) throws { lock.lock(); storage.removeValue(forKey: reference); lock.unlock() }
}
