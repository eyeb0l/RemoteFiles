import XCTest
import Foundation
import Crypto
import NIOSSH
@testable import Citadel
@testable import RemoteFilesCore

/// Encrypted OpenSSH keys are accepted with 1 to 128 bcrypt rounds, which takes in OpenSSH's own default,
/// and with no other count. The app's container check and Citadel's parser each enforce it.
final class BcryptRoundLimitTests: XCTestCase {
    /// The fixture has one round. With another count written into its header the derived key is wrong, so an
    /// accepted count fails to decrypt and a refused one never reaches the derivation: the two are told apart
    /// without a key for every count, on every platform.
    func testBothLayersRejectOutOfRangeCountsBeforeDerivingAnything() throws {
        let passphrase = EncryptedKeyFixture.passphrase
        XCTAssertEqual(try EncryptedContainer.header(of: EncryptedKeyFixture.openSSH).rounds, 1)
        XCTAssertNoThrow(try OpenSSHIdentityParser.parse(EncryptedKeyFixture.openSSH, passphrase: passphrase))

        let started = ContinuousClock.now
        for rounds: UInt32 in [0, 129, 256, 1 << 16, 1 << 31, .max] {
            let text = try EncryptedContainer.settingRounds(rounds, in: EncryptedKeyFixture.openSSH)
            XCTAssertEqual(try EncryptedContainer.header(of: text).rounds, rounds)
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(text, passphrase: passphrase), "\(rounds) rounds") { error in
                guard case IdentityError.unsupportedFormat(let message) = error else { return XCTFail("\(rounds) rounds: \(error)") }
                XCTAssertTrue(message.contains("1 to 128 bcrypt rounds"), message)
            }
            // A missing passphrase does not hide the refusal behind a prompt that could never succeed.
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(text, passphrase: nil)) { error in
                guard case IdentityError.unsupportedFormat = error else { return XCTFail("\(rounds) rounds without a passphrase: \(error)") }
            }
            XCTAssertThrowsError(try Curve25519.Signing.PrivateKey(sshEd25519: text, decryptionKey: Data(passphrase.utf8)), "\(rounds) rounds") { error in
                XCTAssertTrue(String(describing: error).contains("invalidOrUnsupportedBCryptConfig"), "\(rounds) rounds: \(error)")
            }
        }
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(500), "A refused count must not be worked through first")

        for rounds: UInt32 in [2, 31, 32, 64, 100, 128] {
            let text = try EncryptedContainer.settingRounds(rounds, in: EncryptedKeyFixture.openSSH)
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(text, passphrase: passphrase), "\(rounds) rounds") { error in
                XCTAssertEqual(error as? IdentityError, .decryptionFailed, "\(rounds) rounds is a supported count, so the key is derived and found wrong")
            }
            XCTAssertThrowsError(try Curve25519.Signing.PrivateKey(sshEd25519: text, decryptionKey: Data(passphrase.utf8))) { error in
                XCTAssertFalse(String(describing: error).contains("invalidOrUnsupportedBCryptConfig"), "\(rounds) rounds: \(error)")
            }
        }
    }

    /// Other limits on the options are as they were: a salt is required and nothing may follow the count.
    func testTheOtherKeyDerivationChecksAreUnchanged() throws {
        let passphrase = EncryptedKeyFixture.passphrase
        for (change, name) in [(EncryptedContainer.Change.emptySalt, "an empty salt"), (.trailingOptionByte, "a byte after the count")] {
            let text = try EncryptedContainer.changing(change, in: EncryptedKeyFixture.openSSH)
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(text, passphrase: passphrase), name) { error in
                guard case IdentityError.unsupportedFormat = error else { return XCTFail("\(name): \(error)") }
            }
            XCTAssertThrowsError(try Curve25519.Signing.PrivateKey(sshEd25519: text, decryptionKey: Data(passphrase.utf8))) {
                XCTAssertTrue(String(describing: $0).contains("invalidOrUnsupportedBCryptConfig"), name)
            }
        }
        let cbc = try EncryptedContainer.changing(.cipher("aes256-cbc"), in: EncryptedKeyFixture.openSSH)
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(cbc, passphrase: passphrase)) { error in
            guard case IdentityError.unsupportedFormat = error else { return XCTFail("AES-CBC: \(error)") }
        }
    }

    /// An import, a wrong passphrase and a cancelled unlock each leave no unlocked key behind.
    func testFailedAndCancelledUnlocksLeaveNothingUnlocked() async throws {
        let store = EncryptedKeyFixture.makeStore()
        let identity = try await EncryptedKeyFixture.importKey(into: store)
        let afterImport = try await EncryptedKeyFixture.isUnlocked(identity, in: store)
        XCTAssertFalse(afterImport, "An import is not an unlock")

        do { _ = try await store.unlock(identity, passphrase: "not-the-passphrase"); XCTFail("A wrong passphrase must not unlock") }
        catch { XCTAssertEqual(error as? IdentityError, .decryptionFailed) }
        let afterFailure = try await EncryptedKeyFixture.isUnlocked(identity, in: store)
        XCTAssertFalse(afterFailure, "A failed unlock caches nothing")

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.unlock(identity, passphrase: EncryptedKeyFixture.passphrase)
        }
        do { _ = try await cancelled.value; XCTFail("A cancelled unlock must not return a key") } catch is CancellationError {}
        let afterCancelling = try await EncryptedKeyFixture.isUnlocked(identity, in: store)
        XCTAssertFalse(afterCancelling, "A cancelled unlock caches nothing")
    }

    #if os(macOS)
    /// Real files from `ssh-keygen` at the edges of the range, in both supported cipher modes.
    func testSupportedRoundsImportUnlockAndExportUnchangedInBothCipherModes() async throws {
        let passphrase = "fixture-only-passphrase"
        for cipher in ["aes256-ctr", "aes128-ctr"] {
            for rounds: UInt32 in [1, 31, 32, 64, 100, 128] {
                let key = try GeneratedKey(passphrase: passphrase, options: ["-a", String(rounds), "-Z", cipher])
                let header = try EncryptedContainer.header(of: key.text)
                XCTAssertEqual(header.cipher, cipher); XCTAssertEqual(header.kdf, "bcrypt"); XCTAssertEqual(header.rounds, rounds)
                let secrets = FixtureIdentitySecrets()
                let store = IdentityStore(secretStore: secrets)
                for (wrong, expected) in [(String?.none, IdentityError.missingPassphrase), ("not-the-passphrase", .decryptionFailed)] {
                    do { _ = try await store.importKey(name: "Refused", openSSH: key.text, passphrase: wrong); XCTFail("\(cipher) \(rounds)") }
                    catch { XCTAssertEqual(error as? IdentityError, expected, "\(cipher) \(rounds)") }
                }
                let identity = try await store.importKey(name: "\(cipher) \(rounds)", openSSH: key.text, passphrase: passphrase)
                XCTAssertTrue(identity.requiresPassphrase)
                XCTAssertEqual(identity.publicKey, key.publicKey, "\(cipher) \(rounds)")
                XCTAssertEqual(identity.fingerprint, key.fingerprint, "\(cipher) \(rounds)")
                let exported = try await store.exportOpenSSH(identity)
                XCTAssertTrue(exported == Data(key.text.utf8), "\(cipher) \(rounds): export is the encrypted original, byte for byte")
                do { _ = try await store.unlock(identity); XCTFail("Importing or exporting must not leave the key unlocked") }
                catch { XCTAssertEqual(error as? IdentityError, .missingPassphrase) }
                let unlocked = try await store.unlock(identity, passphrase: passphrase)
                XCTAssertEqual(String(openSSHPublicKey: unlocked.nioPrivateKey.publicKey), key.publicKey)
                // Citadel's own parser agrees with the app's.
                XCTAssertNoThrow(try Curve25519.Signing.PrivateKey(sshEd25519: key.text, decryptionKey: Data(passphrase.utf8)))
            }
            let over = try GeneratedKey(passphrase: passphrase, options: ["-a", "129", "-Z", cipher])
            XCTAssertEqual(try EncryptedContainer.header(of: over.text).rounds, 129)
            let store = IdentityStore(secretStore: FixtureIdentitySecrets())
            do { _ = try await store.importKey(name: "129", openSSH: over.text, passphrase: passphrase); XCTFail("129 rounds must be refused") }
            catch { guard case IdentityError.unsupportedFormat = error else { return XCTFail("129 rounds: \(error)") } }
            XCTAssertThrowsError(try Curve25519.Signing.PrivateKey(sshEd25519: over.text, decryptionKey: Data(passphrase.utf8)))
        }
    }

    /// What `ssh-keygen` writes when no round count is given, for every kind of key the app imports. OpenSSH
    /// 10.6 writes 32 rounds; whatever count the release in use writes must import.
    func testEncryptedKeysWrittenWithTheReleasesDefaultRoundsImport() async throws {
        let passphrase = "fixture-only-passphrase"
        var defaults = Set<UInt32>()
        for (type, bits) in [("ed25519", String?.none), ("rsa", "2048"), ("ecdsa", "256"), ("ecdsa", "384"), ("ecdsa", "521")] {
            let key = try GeneratedKey(type: type, passphrase: passphrase, options: bits.map { ["-b", $0] } ?? [])
            let header = try EncryptedContainer.header(of: key.text)
            XCTAssertEqual(header.cipher, "aes256-ctr"); XCTAssertEqual(header.kdf, "bcrypt")
            let rounds = try XCTUnwrap(header.rounds)
            defaults.insert(rounds)
            let store = IdentityStore(secretStore: FixtureIdentitySecrets())
            let identity = try await store.importKey(name: type, openSSH: key.text, passphrase: passphrase)
            XCTAssertEqual(identity.publicKey, key.publicKey, type)
            XCTAssertEqual(identity.fingerprint, key.fingerprint, type)
            _ = try await store.unlock(identity, passphrase: passphrase)
        }
        XCTAssertEqual(defaults.count, 1)
    }
    #endif
}

/// The unencrypted header of an `openssh-key-v1` file: cipher, key derivation and its options.
enum EncryptedContainer {
    struct Malformed: Error {}
    enum Change { case rounds(UInt32), emptySalt, trailingOptionByte, cipher(String) }

    static func header(of text: String) throws -> (cipher: String, kdf: String, rounds: UInt32?) {
        var bytes = try body(of: text)[...]
        guard bytes.starts(with: Array("openssh-key-v1".utf8) + [0]) else { throw Malformed() }
        bytes = bytes.dropFirst(15)
        let cipher = try field(&bytes), kdf = try field(&bytes)
        var options = try field(&bytes)[...]
        guard !options.isEmpty else { return (String(decoding: cipher, as: UTF8.self), String(decoding: kdf, as: UTF8.self), nil) }
        _ = try field(&options)
        guard options.count >= 4 else { throw Malformed() }
        let rounds = options.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return (String(decoding: cipher, as: UTF8.self), String(decoding: kdf, as: UTF8.self), rounds)
    }

    static func settingRounds(_ rounds: UInt32, in text: String) throws -> String { try changing(.rounds(rounds), in: text) }

    /// The same file with one part of its header replaced. The encrypted section is left as it was.
    static func changing(_ change: Change, in text: String) throws -> String {
        var bytes = try body(of: text)[...]
        bytes = bytes.dropFirst(15)
        var cipher = try field(&bytes)
        let kdf = try field(&bytes)
        var options = try field(&bytes)[...]
        var salt = try field(&options)
        guard options.count == 4 else { throw Malformed() }
        var count = Array(options), tail = [UInt8]()
        switch change {
        case .rounds(let rounds): count = withUnsafeBytes(of: rounds.bigEndian, Array.init)
        case .emptySalt: salt = []
        case .trailingOptionByte: tail = [0]
        case .cipher(let name): cipher = Array(name.utf8)
        }
        let rebuilt = Array("openssh-key-v1".utf8) + [0] + string(cipher) + string(kdf) + string(string(salt) + count + tail) + Array(bytes)
        let label = "OPENSSH " + "PRIVATE " + "KEY"
        return "-----BEGIN \(label)-----\n" + Data(rebuilt).base64EncodedString() + "\n-----END \(label)-----\n"
    }

    private static func body(of text: String) throws -> [UInt8] {
        let lines = text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }
        guard let data = Data(base64Encoded: lines.joined()) else { throw Malformed() }
        return Array(data)
    }

    private static func field(_ bytes: inout ArraySlice<UInt8>) throws -> [UInt8] {
        guard bytes.count >= 4 else { throw Malformed() }
        let length = Int(bytes.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        bytes = bytes.dropFirst(4)
        guard bytes.count >= length else { throw Malformed() }
        defer { bytes = bytes.dropFirst(length) }
        return Array(bytes.prefix(length))
    }

    private static func string(_ bytes: [UInt8]) -> [UInt8] { withUnsafeBytes(of: UInt32(bytes.count).bigEndian, Array.init) + bytes }
}

#if os(macOS)
/// A key made by `ssh-keygen` in a private temporary folder that is removed once the file has been read.
struct GeneratedKey {
    let text: String
    let publicKey: String
    let fingerprint: String

    init(type: String = "ed25519", passphrase: String, options: [String] = []) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bcrypt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = folder.appendingPathComponent("key")
        _ = try Self.keygen(["-q", "-t", type, "-N", passphrase, "-C", "", "-f", key.path] + options)
        text = try String(contentsOf: key, encoding: .utf8)
        publicKey = try String(contentsOf: key.appendingPathExtension("pub"), encoding: .utf8).split(separator: " ").prefix(2)
            .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        fingerprint = String(try Self.keygen(["-l", "-E", "sha256", "-f", key.appendingPathExtension("pub").path]).split(separator: " ")[1])
    }

    static func keygen(_ arguments: [String]) throws -> String {
        try run("/usr/bin/ssh-keygen", arguments)
    }

    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output; process.standardError = FileHandle.nullDevice; process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw EncryptedContainer.Malformed() }
        return String(decoding: data, as: UTF8.self)
    }
}
#endif

private func pem(_ der: Data, label: String = "PRIVATE KEY") -> String {
    "-----BEGIN \(label)-----\n" + der.base64EncodedString() + "\n-----END \(label)-----\n"
}

final class PEMImportTests: XCTestCase {
    func testConversionGuidanceAndUnsupportedAlgorithms() throws {
        let command = "ssh-keygen -p -o -f <key>"
        for (text, hint) in [("-----BEGIN ENCRYPTED PRIVATE KEY-----", command),
                             ("-----BEGIN RSA PRIVATE KEY-----\r\nProc-Type: 4,ENCRYPTED\r\n", command),
                             ("-----BEGIN EC PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED", command),
                             ("PuTTY-User-Key-File-3: ssh-ed25519", "puttygen key.ppk -O private-openssh -o key")] {
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(text, passphrase: "unused")) { error in
                guard case IdentityError.unsupportedFormat(let reason) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(reason.contains(hint))
            }
        }
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(pem(Data([0]), label: "DSA PRIVATE KEY"), passphrase: nil))
    }

    func testNamedCurvesAndMismatchedParameters() throws {
        let key = P256.Signing.PrivateKey()
        let scalar = key.rawRepresentation
        let p256 = Data([6, 8, 0x2a, 0x86, 0x48, 0xce, 0x3d, 3, 1, 7])
        let p384 = Data([6, 5, 0x2b, 0x81, 4, 0, 0x22])
        let k256 = Data([6, 5, 0x2b, 0x81, 4, 0, 0x0a])
        func field(_ tag: UInt8, _ body: Data) -> Data { Data([tag, UInt8(body.count)]) + body }
        func pkcs8(outer: Data, inner: Data) -> String {
            let algorithm = field(0x30, Data([6, 7, 0x2a, 0x86, 0x48, 0xce, 0x3d, 2, 1]) + outer)
            let sec1 = field(0x30, Data([2, 1, 1]) + field(4, scalar) + field(0xa0, inner))
            return pem(field(0x30, Data([2, 1, 0]) + algorithm + field(4, sec1)))
        }
        let valid = try OpenSSHIdentityParser.parse(pkcs8(outer: p256, inner: p256), passphrase: nil)
        XCTAssertTrue(valid.key.rawRepresentation == scalar)
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(pkcs8(outer: p384, inner: p256), passphrase: nil))
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(pkcs8(outer: k256, inner: k256), passphrase: nil))
    }

    func testPKCS8RejectsWrongOIDParametersLengthsAndTrailingData() throws {
        let seed = Curve25519.Signing.PrivateKey().rawRepresentation
        let der = ed25519PKCS8(seed)
        let parsed = try OpenSSHIdentityParser.parse(pem(der), passphrase: nil)
        XCTAssertTrue(parsed.key.rawRepresentation == seed)
        var wrongOID = der, wrongVersion = der, extraField = der
        wrongOID[11] = 0x6e // X25519 has the same seed length, but is not a signing key.
        wrongVersion[4] = 1
        extraField[1] += 2
        extraField.append(contentsOf: [5, 0])
        var parameters = extraField
        parameters.removeLast(2)
        parameters[6] += 2
        parameters.insert(contentsOf: [5, 0], at: 12)
        for invalid in [Data(), Data(der.dropLast()), der + [0], extraField, parameters, wrongOID, wrongVersion,
                        Data([0x30, 0x80]) + der.dropFirst(2) + [0, 0], Data([0x30, 0x81]) + der.dropFirst()] {
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(pem(invalid), passphrase: nil))
        }
        for label in ["RSA PRIVATE KEY", "EC PRIVATE KEY"] {
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(pem(der, label: label), passphrase: nil))
        }
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(pem(der) + pem(der), passphrase: nil))
    }

    #if os(macOS)
    func testPEMFormatsMatchTheirOriginalPublicKeys() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        for fixture in try PEMFixture.all(in: folder) {
            do {
                let parsed = try OpenSSHIdentityParser.parse(fixture.text, passphrase: nil)
                XCTAssertEqual(String(openSSHPublicKey: parsed.key.nioPrivateKey.publicKey), fixture.publicKey, fixture.name)
            } catch {
                XCTFail("\(fixture.name): \(error)")
            }
        }
    }

    func testWeakRSAAndCorruptCRTOrECPointAreRefused() throws {
        for bits in ["1024", "2048"] {
            let rsa = try GeneratedKey(type: "rsa", passphrase: "", options: ["-m", "PEM", "-b", bits])
            var der = try decodedPEM(rsa.text)
            if bits == "2048" { der[der.count - 1] ^= 1 }
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(pem(der, label: "RSA PRIVATE KEY"), passphrase: nil))
        }
        let ec = try GeneratedKey(type: "ecdsa", passphrase: "", options: ["-m", "PEM", "-b", "256"])
        var der = try decodedPEM(ec.text)
        der[der.count - 1] ^= 1
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(pem(der, label: "EC PRIVATE KEY"), passphrase: nil))
        let encrypted = try GeneratedKey(type: "rsa", passphrase: "protected", options: ["-m", "PEM", "-b", "2048"])
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(encrypted.text, passphrase: "protected")) {
            XCTAssertTrue($0.localizedDescription.contains("ssh-keygen -p -o -f <key>"))
        }
    }
    #endif
}

private func ed25519PKCS8(_ seed: Data) -> Data {
    Data([0x30, 0x2e, 2, 1, 0, 0x30, 5, 6, 3, 0x2b, 0x65, 0x70, 4, 34, 4, 32]) + seed
}

private func p521SEC1(_ scalar: Data) -> String {
    let fields = Data([2, 1, 1, 4, UInt8(scalar.count)]) + scalar + Data([0xa0, 7, 6, 5, 0x2b, 0x81, 4, 0, 0x23])
    return pem(Data([0x30, UInt8(fields.count)]) + fields, label: "EC PRIVATE KEY")
}

private func decodedPEM(_ text: String) throws -> Data {
    try XCTUnwrap(Data(base64Encoded: text.split(whereSeparator: \.isNewline).dropFirst().dropLast().joined()))
}

extension SecretWipingTests {
    private final class PEMWipes: @unchecked Sendable {
        private let lock = NSLock()
        private var buffers: [Data] = []
        func record(_ before: [UInt8], _ after: [UInt8]) {
            XCTAssertTrue(after.count == before.count && after.allSatisfy { $0 == 0 })
            lock.withLock { buffers.append(Data(before)) }
        }
        func contains(_ data: Data) -> Bool { lock.withLock { buffers.contains { $0.range(of: data) != nil } } }
    }

    func testBase64WipesTheEntireOutputAllocationForEveryTailLength() throws {
        let der = ed25519PKCS8(Curve25519.Signing.PrivateKey().rawRepresentation)
        XCTAssertEqual(der.count, 48) // The last quartet holds three bytes of the seed.
        for length in [46, 47, 48] {
            let input = der.prefix(length), encoded = input.base64EncodedData()
            let wipes = PEMWipes()
            SecretMemory.observer = { wipes.record($0, $1) }
            defer { SecretMemory.observer = nil }
            var decoded = SecretMemory.data(base64Encoded: encoded)
            XCTAssertTrue(decoded == input)
            XCTAssertFalse(wipes.contains(input))
            decoded = nil
            // BoringSSL needs room for all three bytes even with padding. Wipe the entire allocation.
            XCTAssertTrue(wipes.contains(input + Data(repeating: 0, count: 48 - length)))
        }
    }

    private struct NoSaveStore: IdentitySecretStore {
        func save(_ data: Data, reference: String) throws { XCTFail("A failed import must not save a key") }
        func load(reference: String) throws -> Data { throw IdentityError.missingSecret }
        func delete(reference: String) throws { XCTFail("Import must not delete a key") }
    }

    func testMalformedPEMFinalQuartetWipesThePartiallyDecodedSeed() async throws {
        let der = ed25519PKCS8(Curve25519.Signing.PrivateKey().rawRepresentation)
        let damaged = der.base64EncodedString().dropLast() + "!"
        let text = "-----BEGIN PRIVATE KEY-----\n\(damaged)\n-----END PRIVATE KEY-----\n"
        let store = IdentityStore(secretStore: NoSaveStore())
        let wipes = PEMWipes()
        SecretMemory.observer = { wipes.record($0, $1) }
        defer { SecretMemory.observer = nil }
        do {
            _ = try await store.importKey(name: "Damaged", openSSH: text)
            XCTFail("A bad final quartet must be refused")
        } catch IdentityError.unsupportedFormat {}
        XCTAssertTrue(wipes.contains(Data(damaged.utf8)))
        XCTAssertTrue(wipes.contains(der.dropLast(3) + Data(repeating: 0, count: 3)))
    }

    func testCancelledPEMImportWipesTheSeedAndConvertedFileWithoutSaving() async throws {
        let der = ed25519PKCS8(Curve25519.Signing.PrivateKey().rawRepresentation)
        let store = IdentityStore(secretStore: NoSaveStore())
        let wipes = PEMWipes()
        SecretMemory.observer = { wipes.record($0, $1) }
        defer { SecretMemory.observer = nil }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.importKey(name: "Cancelled", openSSH: pem(der))
        }
        do { _ = try await task.value; XCTFail("A cancelled import must not succeed") }
        catch is CancellationError {}
        XCTAssertTrue(wipes.contains(der.base64EncodedData()))
        XCTAssertTrue(wipes.contains(der))
        XCTAssertTrue(wipes.contains(Data("-----BEGIN OPENSSH PRIVATE KEY-----".utf8)))
    }

    func testP521WithOmittedLeadingZeroMatchesFullWidthAndWipesThePaddedScalar() throws {
        let short = Data([1]) + P521.Signing.PrivateKey().rawRepresentation.suffix(64)
        let padded = Data([0]) + short
        let wipes = PEMWipes()
        SecretMemory.observer = { wipes.record($0, $1) }
        defer { SecretMemory.observer = nil }
        let parsed = try PEMPrivateKeyFormat.sec1.openSSHRepresentation(der: decodedPEM(p521SEC1(short)))
        XCTAssertTrue(wipes.contains(padded))
        let fullWidth = try OpenSSHIdentityParser.parse(p521SEC1(padded), passphrase: nil)
        let restored = try OpenSSHIdentityParser.parse(stored: parsed, passphrase: nil)
        XCTAssertTrue(restored.key.rawRepresentation == padded)
        XCTAssertEqual(String(openSSHPublicKey: restored.key.nioPrivateKey.publicKey),
                       String(openSSHPublicKey: fullWidth.key.nioPrivateKey.publicKey))
        for invalid in [Data(), Data([0]), Data([0]) + padded] {
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(p521SEC1(invalid), passphrase: nil))
        }
    }

    func testWipesPEMBodyDERAndConvertedOpenSSHOnRelease() throws {
        let der = ed25519PKCS8(Curve25519.Signing.PrivateKey().rawRepresentation)
        var files = [pem(der)]
        #if os(macOS)
        for type in ["rsa", "ecdsa"] {
            files.append(try GeneratedKey(type: type, passphrase: "", options: ["-m", "PEM", "-b", type == "rsa" ? "2048" : "256"]).text)
        }
        #endif
        for file in files {
            let original = try decodedPEM(file)
            let wipes = PEMWipes()
            SecretMemory.observer = { wipes.record($0, $1) }
            defer { SecretMemory.observer = nil }
            let label = file.split(whereSeparator: \.isNewline)[0].dropFirst(11).dropLast(5)
            var converted: Data?
            do { converted = try OpenSSHIdentityParser.parse(file, passphrase: nil).convertedOpenSSH }
            catch { XCTFail("\(label): \(error)"); continue }
            let copy = try Data(Array(XCTUnwrap(converted)))
            let container = try decodedPEM(String(decoding: copy, as: UTF8.self))
            converted = nil
            XCTAssertTrue(wipes.contains(original.base64EncodedData()))
            XCTAssertTrue(wipes.contains(original))
            XCTAssertTrue(wipes.contains(container))
            XCTAssertTrue(wipes.contains(copy))
            let damaged = original + [0]
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(pem(damaged, label: String(label)), passphrase: nil))
            XCTAssertTrue(wipes.contains(damaged))
        }
    }
}

#if os(macOS)
/// Keep the expected public keys separate from the importer. System LibreSSL lacks Ed25519, so on
/// hosts without OpenSSL 1.1.1+ use a fresh CryptoKit seed in the same RFC 8410 wrapper.
struct PEMFixture {
    let name: String
    let text: String
    let publicKey: String

    static func all(in folder: URL) throws -> [Self] {
        let key = folder.appendingPathComponent("source")
        var fixtures = [Self]()
        for (type, bits) in [("rsa", "2048"), ("ecdsa", "256"), ("ecdsa", "384"), ("ecdsa", "521")] {
            let generated = try GeneratedKey(type: type, passphrase: "", options: ["-m", "PEM", "-b", bits])
            fixtures.append(Self(name: "\(type)-\(bits)", text: generated.text, publicKey: generated.publicKey))
            try Data(generated.text.utf8).write(to: key)
            let pkcs8 = try GeneratedKey.run("/usr/bin/openssl", ["pkcs8", "-topk8", "-nocrypt", "-in", key.path])
            fixtures.append(Self(name: "PKCS8-\(type)-\(bits)", text: pkcs8, publicKey: generated.publicKey))
        }
        let ed: String, signing: Curve25519.Signing.PrivateKey
        if try GeneratedKey.run("/usr/bin/env", ["openssl", "version"]).hasPrefix("OpenSSL") {
            ed = try GeneratedKey.run("/usr/bin/env", ["openssl", "genpkey", "-algorithm", "ED25519"])
            signing = try Curve25519.Signing.PrivateKey(rawRepresentation: decodedPEM(ed).suffix(32))
        } else {
            signing = Curve25519.Signing.PrivateKey()
            ed = pem(ed25519PKCS8(signing.rawRepresentation))
        }
        fixtures.append(Self(name: "PKCS8-ed25519", text: ed, publicKey: String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: signing).publicKey)))
        return fixtures
    }
}
#endif
