import XCTest
import Foundation
import Crypto
import NIOCore
import NIOSSH
@testable import Citadel
@testable import RemoteFilesCore

/// The app checks a key file's container before it hands it to Citadel's parser (`IdentityStore`).
/// These go to the parser directly: it must refuse the same inputs itself, not read out of bounds or trap.
final class VendoredKeyParserTests: XCTestCase {
    func testAnEncryptedKeyThatNamesNoKeyDerivationIsRefused() {
        func string(_ bytes: [UInt8]) -> [UInt8] { withUnsafeBytes(of: UInt32(bytes.count).bigEndian, Array.init) + bytes }
        func string(_ text: String) -> [UInt8] { string(Array(text.utf8)) }
        var container = Array("openssh-key-v1".utf8) + [0]
        container += string("aes256-ctr") + string("none") + string([])
        container += [0, 0, 0, 1]
        container += string(string("ssh-ed25519") + string([UInt8](repeating: 7, count: 32)))
        container += string([UInt8](repeating: 0, count: 64))
        let label = "OPENSSH " + "PRIVATE " + "KEY"
        let file = "-----BEGIN \(label)-----\n" + Data(container).base64EncodedString() + "\n-----END \(label)-----\n"
        XCTAssertThrowsError(try Curve25519.Signing.PrivateKey(sshEd25519: file, decryptionKey: Data("passphrase".utf8)))
        XCTAssertThrowsError(try Curve25519.Signing.PrivateKey(sshEd25519: file))
    }

    func testAnEmptyPassphraseIsRefusedLikeAMissingOne() {
        XCTAssertThrowsError(try Curve25519.Signing.PrivateKey(sshEd25519: EncryptedKeyFixture.openSSH, decryptionKey: Data()))
        XCTAssertThrowsError(try Curve25519.Signing.PrivateKey(sshEd25519: EncryptedKeyFixture.openSSH))
        XCTAssertNoThrow(try Curve25519.Signing.PrivateKey(sshEd25519: EncryptedKeyFixture.openSSH,
                                                           decryptionKey: Data(EncryptedKeyFixture.passphrase.utf8)))
    }
}

/// `SecretMemory` must behave as the ordinary `Data` it replaced.
final class SecretMemoryTests: XCTestCase {
    func testBase64DecodesExactlyAsFoundationDoes() {
        XCTAssertEqual(SecretMemory.data(base64Encoded: " QUJD\r\n\tREVG\u{2028}R0g=\u{a0}\n"), Data("ABCDEFGH".utf8), "White space is skipped")
        XCTAssertEqual(SecretMemory.data(base64Encoded: Data(" QUJD\r\n\tREVG\u{b}\u{c}R0g=\n".utf8)), Data("ABCDEFGH".utf8), "In bytes too")
        var texts = ["", "=", "====", "QQ", "QQ=", "QQ==", "QQ===", "QUJD=", "QUJD====", "QQ=Q", "QUJD=QUJD", "QUJDQQ==QUJD", "QUJD!UJD", "QUJDQUJDé"]
        // Each length of good base64, then the same damaged at every position.
        for count in 0..<20 {
            let text = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 73 &+ 5) }).base64EncodedString()
            texts.append(text)
            for index in text.indices {
                for damage in ["=", "!", "A", ""] { texts.append(text.replacingCharacters(in: index...index, with: damage)) }
                texts.append(String(text[..<index]))
            }
            for surplus in 1...6 { texts.append(text + String(repeating: "=", count: surplus)) }
        }
        for text in texts {
            XCTAssertEqual(SecretMemory.data(base64Encoded: text), Data(base64Encoded: text), "\(text.debugDescription)")
            XCTAssertEqual(SecretMemory.data(base64Encoded: Data(text.utf8)), Data(base64Encoded: text), "\(text.debugDescription) as bytes")
        }
    }

    /// Unlocking reads stored bytes and importing reads text; both must take and refuse the same files.
    func testAStoredKeyFileReadsAsItsTextDoes() throws {
        let label = "OPENSSH " + "PRIVATE " + "KEY", begin = "-----BEGIN \(label)-----", end = "-----END \(label)-----"
        let key = Curve25519.Signing.PrivateKey(), text = key.makeSSHRepresentation()
        let body = text.split(separator: "\n").dropFirst().dropLast().joined()
        let spread = body.map { "\($0)\n" }.joined(), tooLong = text + String(repeating: " ", count: 256 * 1024)
        let good: [String] = [
            text, " \r\n\u{b}\u{c}\t\(text)\r\n ", text.replacingOccurrences(of: "\n", with: "\r\n"), "\(begin)\(body)\(end)",
            "\(begin) \t\(spread)\(end)", "\u{2028}\u{a0}\(text)\u{85}", "\(begin)\u{a0}\(body)\u{2028}\(end)",
        ]
        let bad: [String] = [
            "", " \n", "é", begin, end, "\(begin)\(end)", "\(begin)\(end.dropFirst(5))", "\(begin)\(body)", "\(body)\(end)",
            "\(text).", ".\(text)", "\(begin)\(body.dropLast(5))\(end)", "\(begin)é\(body)\(end)", "\(begin)\0\(body)\(end)",
            "\u{1c}\(text)", tooLong,
        ]
        for file in good + bad {
            func parse(_ read: () throws -> OpenSSHIdentityParser.Parsed) -> Data? { (try? read()).map { Data(Array($0.key.rawRepresentation)) } }
            let fromText = parse { try OpenSSHIdentityParser.parse(file, passphrase: nil) }
            let fromBytes = parse { try OpenSSHIdentityParser.parse(stored: Data(file.utf8), passphrase: nil) }
            XCTAssertTrue(fromText == fromBytes, String(file.debugDescription.prefix(80)))
            XCTAssertTrue(fromText == (good.contains(file) ? key.rawRepresentation : nil), String(file.debugDescription.prefix(80)))
        }
        // A Data need not start at index zero.
        let slice = (Data(repeating: 65, count: 40) + Data(text.utf8)).dropFirst(40)
        XCTAssertNoThrow(try OpenSSHIdentityParser.parse(stored: slice, passphrase: nil))
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(stored: Data([0xff, 0xfe]), passphrase: nil)) { XCTAssertEqual($0 as? IdentityError, .malformedKey) }
    }

    func testTrimmingMatchesFoundation() {
        for text in ["", " ", "\r\n", "a", " a b\n", "\u{2028}\u{a0}a\u{85}", "\u{feff}a", "a\r\n\r\n", "\u{200b}é \n"] {
            XCTAssertEqual(String(SecretMemory.trimmed(text)), text.trimmingCharacters(in: .whitespacesAndNewlines), text.debugDescription)
        }
    }

    func testAKeyFileIsReadWholeAndOnlyWithinItsLimit() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("key-file-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        for text in ["", "short", String(repeating: "é", count: 128 * 1024)] {
            try Data(text.utf8).write(to: file)
            XCTAssertTrue(try PrivateKeyFile.readText(file) == text)
        }
        for bytes in [Data(repeating: 65, count: 256 * 1024 + 1), Data([0xff, 0xfe])] {
            try bytes.write(to: file)
            XCTAssertThrowsError(try PrivateKeyFile.readText(file)) { XCTAssertEqual($0 as? IdentityError, .malformedKey) }
        }
        XCTAssertThrowsError(try PrivateKeyFile.readText(FileManager.default.temporaryDirectory))
    }
}

/// Each wipe is observed while its memory is still allocated: what it held before, and that it is zero after.
/// Freed memory is never read. These show that the known buffers are wiped, not that no other copy exists.
final class SecretWipingTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(SecretMemory.isObservable, "Release builds have no hook for observing a wipe.")
    }

    private final class Wipes: @unchecked Sendable {
        private let lock = NSLock()
        private var regions: [[UInt8]] = []
        private var allZeroed = true
        func add(_ before: [UInt8], _ after: [UInt8]) {
            lock.withLock { regions.append(before); allZeroed = allZeroed && after.count == before.count && after.allSatisfy { $0 == 0 } }
        }
        func included(_ secret: Data) -> Bool {
            lock.withLock { allZeroed && regions.contains { Data($0).range(of: secret) != nil } }
        }
    }

    private func observing(_ body: () throws -> Void) rethrows -> Wipes {
        let wipes = Wipes()
        SecretMemory.observer = { wipes.add($0, $1) }
        defer { SecretMemory.observer = nil }
        try body()
        return wipes
    }

    private func observing(_ body: () async throws -> Void) async rethrows -> Wipes {
        let wipes = Wipes()
        SecretMemory.observer = { wipes.add($0, $1) }
        defer { SecretMemory.observer = nil }
        try await body()
        return wipes
    }

    func testASecretOfAnyLengthIsWipedWhenItsLastReferenceGoes() {
        for count in 1...64 {
            let secret = Data((0..<count).map { UInt8($0 + 100) })
            var held: Data?, slice: Data?
            let whileHeld = observing {
                held = SecretMemory.data(copying: secret)
                XCTAssertEqual(held, secret)
                slice = held?.dropFirst()
                held = nil
            }
            // A one-byte secret's empty slice holds nothing.
            if count > 1 { XCTAssertFalse(whileHeld.included(secret), "\(count) bytes still in use") }
            XCTAssertEqual(slice, secret.dropFirst())
            if count > 1 { XCTAssertTrue(observing { slice = nil }.included(secret), "\(count) bytes") }

            var source = secret
            let moved = observing { XCTAssertEqual(SecretMemory.data(moving: &source), secret) }
            XCTAssertTrue(moved.included(secret))
            XCTAssertTrue(source.isEmpty)
        }
    }

    func testDecryptedKeysDerivedKeysAndPassphrasesAreWipedOnSuccessAndFailure() throws {
        for key in try WipedKeyFixture.all(includingComposite: true) {
            let passphrase = "short", wrong = "a longer passphrase, and the wrong one"
            let right = try key.encrypted(with: passphrase)
            var publicKey: String?
            let success = try observing {
                let parsed = try OpenSSHIdentityParser.parse(right.text, passphrase: passphrase, allowingComposite: true)
                publicKey = String(openSSHPublicKey: parsed.key.nioPrivateKey.publicKey)
            }
            XCTAssertEqual(publicKey, key.publicKey)
            XCTAssertTrue(success.included(Data(passphrase.utf8)), "\(key.name): passphrase")
            XCTAssertTrue(success.included(right.derived), "\(key.name): derived key and IV")
            XCTAssertTrue(success.included(right.section), "\(key.name): decrypted section")

            // With the wrong key AES still produces a section: noise here, but wiped by the same route.
            let noise = try right.decrypted(with: wrong)
            let failure = try observing {
                XCTAssertThrowsError(try OpenSSHIdentityParser.parse(right.text, passphrase: wrong, allowingComposite: true)) { XCTAssertEqual($0 as? IdentityError, .decryptionFailed) }
            }
            XCTAssertTrue(failure.included(Data(wrong.utf8)), "\(key.name): wrong passphrase")
            XCTAssertTrue(failure.included(noise.derived), "\(key.name): key derived from it")
            XCTAssertTrue(failure.included(noise.section), "\(key.name): what that decrypted")

            // The right passphrase, but a section whose last padding byte is wrong: found after the key is read.
            let damaged = try key.encrypted(with: passphrase, damaged: true)
            let malformed = try observing {
                XCTAssertThrowsError(try OpenSSHIdentityParser.parse(damaged.text, passphrase: passphrase, allowingComposite: true)) { XCTAssertEqual($0 as? IdentityError, .decryptionFailed) }
            }
            XCTAssertTrue(malformed.included(damaged.section), "\(key.name): damaged section")
            XCTAssertTrue(malformed.included(damaged.derived), "\(key.name): its derived key")
            XCTAssertTrue(malformed.included(Data(passphrase.utf8)), "\(key.name): its passphrase")
        }
    }

    func testUnencryptedKeyFilesAreWipedOnSuccessAndFailure() throws {
        for key in try WipedKeyFixture.all(includingComposite: true) {
            let success = try observing { _ = try OpenSSHIdentityParser.parse(key.text, passphrase: nil, allowingComposite: true) }
            XCTAssertTrue(success.included(key.container), "\(key.name): decoded file")
            let stored = try observing { _ = try OpenSSHIdentityParser.parse(stored: Data(key.text.utf8), passphrase: nil, allowingComposite: true) }
            XCTAssertTrue(stored.included(key.container), "\(key.name): decoded from storage")

            var damaged = key.container
            damaged[damaged.count - 1] ^= 1
            let failure = try observing {
                XCTAssertThrowsError(try OpenSSHIdentityParser.parse(WipedKeyFixture.file(damaged), passphrase: nil, allowingComposite: true)) { XCTAssertEqual($0 as? IdentityError, .malformedKey) }
            }
            XCTAssertTrue(failure.included(damaged), "\(key.name): damaged file")
        }
    }

    func testACancelledImportStillWipesAndSavesNothing() async throws {
        let key = try XCTUnwrap(WipedKeyFixture.all().first)
        let encrypted = try key.encrypted(with: "passphrase")
        let store = EncryptedKeyFixture.makeStore()
        let wipes = await observing {
            let task = Task { try await store.importKey(name: "Cancelled", openSSH: encrypted.text, passphrase: "passphrase") }
            task.cancel()
            do { _ = try await task.value; XCTFail("A cancelled import saves nothing") }
            catch { XCTAssertTrue(error is CancellationError) }
        }
        XCTAssertTrue(wipes.included(encrypted.section))
        XCTAssertTrue(wipes.included(encrypted.derived))
        XCTAssertTrue(wipes.included(Data("passphrase".utf8)))
    }

    /// CryptoKit's `rawRepresentation` shares the key's memory, so wiping it would zero a key still in use.
    func testWipingACopyLeavesTheKeyItCameFromUsable() async throws {
        for key in try WipedKeyFixture.all() {
            let parsed = try OpenSSHIdentityParser.parse(key.text, passphrase: nil).key
            let before = Data(Array(parsed.rawRepresentation))
            XCTAssertFalse(before.allSatisfy { $0 == 0 })
            let encrypted = try key.encrypted(with: "passphrase")
            let store = EncryptedKeyFixture.makeStore(biometrics: MemoryBiometrics())
            let identity = try await store.importKey(name: key.name, openSSH: encrypted.text, passphrase: "passphrase")
            let unlocked = try await store.unlock(identity, passphrase: "passphrase")
            try await store.enableBiometricUnlock(identity)
            _ = try await store.exportOpenSSH(identity)
            XCTAssertTrue(Data(Array(unlocked.rawRepresentation)) == before, "\(key.name): still the same key")
            await store.clearSession()
            let copy = try await store.unlockWithBiometrics(identity, reason: "Test")
            XCTAssertTrue(Data(Array(copy.rawRepresentation)) == before, "\(key.name): the stored copy is the key")
        }
    }

    func testGeneratedAndExportedKeysAreWiped() async throws {
        let store = EncryptedKeyFixture.makeStore()
        let key = Curve25519.Signing.PrivateKey()
        XCTAssertEqual(try Curve25519.Signing.PrivateKey(sshEd25519: key.makeSSHRepresentation(comment: "a comment")).rawRepresentation, key.rawRepresentation)

        let identity = try await store.generate(name: "Generated")
        var seed = Data()
        let unlocking = try await observing {
            guard case .ed25519(let unlocked) = try await store.unlock(identity) else { return XCTFail("Expected Ed25519") }
            seed = unlocked.rawRepresentation
        }
        XCTAssertTrue(unlocking.included(seed), "The stored seed read for unlocking")

        var file = Data()
        let exporting = try await observing {
            var exported: Data? = try await store.exportOpenSSH(identity)
            file = Data(Array(try XCTUnwrap(exported)))
            exported = nil
        }
        XCTAssertTrue(exporting.included(seed), "The container the file is made from")
        XCTAssertTrue(exporting.included(file), "The exported file, once released")
    }
}

private final class MemoryBiometrics: BiometricKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func save(_ data: Data, reference: String) throws { lock.withLock { values[reference] = data } }
    func load(reference: String, reason: String) async throws -> Data {
        guard let data = lock.withLock({ values[reference] }) else { throw IdentityError.biometricsUnavailable }
        return data
    }
    func contains(reference: String) -> Bool { lock.withLock { values[reference] != nil } }
    func delete(reference: String) throws { lock.withLock { values[reference] = nil } }
}

/// Disposable keys of every imported type, made in memory, with the parts a parser holds while it reads them.
private struct WipedKeyFixture {
    let name: String
    let publicKey: String
    let container: Data
    var text: String { Self.file(container) }

    /// The composite key is left out by default because an ordinary store refuses it.
    static func all(includingComposite: Bool = false) throws -> [Self] {
        let ed25519 = Curve25519.Signing.PrivateKey()
        return [Self(name: "Ed25519", publicKey: String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: ed25519).publicKey), text: ed25519.makeSSHRepresentation())]
            + (try ImportedIdentityUIFixture.make()).map { Self(name: $0.name, publicKey: $0.publicKey, text: $0.privateText) }
            + ECDSAIdentityFixture.all().map { Self(name: $0.algorithm, publicKey: $0.publicKey, text: $0.text()) }
            + (includingComposite ? [Self(name: "Composite", publicKey: CompositeIdentityFixture().publicLine, text: CompositeIdentityFixture().text())] : [])
    }

    init(name: String, publicKey: String, text: String) {
        self.name = name; self.publicKey = publicKey
        container = Data(base64Encoded: text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined())!
    }

    static func file(_ container: Data) -> String {
        let label = "OPENSSH " + "PRIVATE " + "KEY"
        return "-----BEGIN \(label)-----\n" + container.base64EncodedString() + "\n-----END \(label)-----\n"
    }

    struct Encrypted {
        let text: String
        /// The private section as decrypted, and the AES key followed by the IV.
        let section: Data, derived: Data
        fileprivate let ciphertext: Data

        func decrypted(with passphrase: String) throws -> (section: Data, derived: Data) {
            try WipedKeyFixture.crypt(ciphertext, passphrase: passphrase)
        }
    }

    /// This key as `ssh-keygen` would encrypt it, with one bcrypt round.
    func encrypted(with passphrase: String, damaged: Bool = false) throws -> Encrypted {
        var offset = 15
        func field() -> Data {
            let start = offset + 4, count = container[offset..<start].reduce(0) { $0 << 8 | Int($1) }
            offset = start + count
            return container.subdata(in: start..<offset)
        }
        _ = field(); _ = field(); _ = field(); offset += 4
        let publicBytes = field()
        var section = field()
        // Unencrypted sections are padded to 8 bytes with 1, 2, 3…, and AES needs 16.
        while section.count % 16 != 0 { section.append(section.last! + 1) }
        if damaged { section[section.count - 1] ^= 1 }
        let result = try Self.crypt(section, passphrase: passphrase)
        func string(_ bytes: Data) -> Data { withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { Data($0) } + bytes }
        let one = Data([0, 0, 0, 1])
        var file = Data("openssh-key-v1\0".utf8)
        file += string(Data("aes256-ctr".utf8)) + string(Data("bcrypt".utf8)) + string(string(Self.salt) + one)
        file += one + string(publicBytes) + string(result.section)
        return Encrypted(text: Self.file(file), section: section, derived: result.derived, ciphertext: result.section)
    }

    private static let salt = Data(repeating: 9, count: 16)

    /// CTR mode encrypts and decrypts alike.
    private static func crypt(_ bytes: Data, passphrase: String) throws -> (section: Data, derived: Data) {
        var buffer = ByteBuffer(bytes: bytes)
        let derived = try OpenSSH.KDF.bcrypt(salt: ByteBuffer(bytes: salt), iterations: 1)
            .withKeyAndIV(cipher: .aes256ctr, basedOnDecryptionKey: Data(passphrase.utf8)) { key, iv in
                try OpenSSH.Cipher.aes256ctr.decryptBuffer(&buffer, key: key, iv: iv)
                return Data(key) + Data(iv)
            }
        return (Data(buffer.readableBytesView), derived)
    }
}
