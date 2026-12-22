import XCTest
import Foundation
import Crypto
import Citadel
@testable import RemoteFilesCore

/// Encrypted OpenSSH keys are accepted with 1 to 32 bcrypt rounds, which takes in OpenSSH's own default,
/// and with no other count. The app's container check and Citadel's parser each enforce it.
final class BcryptRoundLimitTests: XCTestCase {
    /// The fixture has one round. With another count written into its header the derived key is wrong, so an
    /// accepted count fails to decrypt and a refused one never reaches the derivation: the two are told apart
    /// without a key for every count, on every platform.
    func testBothLayersRefuseEveryCountOutsideOneToThirtyTwoBeforeDerivingAnything() throws {
        let passphrase = EncryptedKeyFixture.passphrase
        XCTAssertEqual(try EncryptedContainer.header(of: EncryptedKeyFixture.openSSH).rounds, 1)
        XCTAssertNoThrow(try OpenSSHIdentityParser.parse(EncryptedKeyFixture.openSSH, passphrase: passphrase))

        let started = ContinuousClock.now
        for rounds: UInt32 in [0, 33, 34, 64, 1 << 16, 1 << 31, .max] {
            let text = try EncryptedContainer.settingRounds(rounds, in: EncryptedKeyFixture.openSSH)
            XCTAssertEqual(try EncryptedContainer.header(of: text).rounds, rounds)
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(text, passphrase: passphrase), "\(rounds) rounds") { error in
                guard case IdentityError.unsupportedFormat(let message) = error else { return XCTFail("\(rounds) rounds: \(error)") }
                XCTAssertTrue(message.contains("1 to 32 bcrypt rounds"), message)
            }
            // A missing passphrase does not hide the refusal behind a prompt that could never succeed.
            XCTAssertThrowsError(try OpenSSHIdentityParser.parse(text, passphrase: nil)) { error in
                guard case IdentityError.unsupportedFormat = error else { return XCTFail("\(rounds) rounds without a passphrase: \(error)") }
            }
            XCTAssertThrowsError(try Curve25519.Signing.PrivateKey(sshEd25519: text, decryptionKey: Data(passphrase.utf8)), "\(rounds) rounds") { error in
                XCTAssertTrue(String(describing: error).contains("invalidOrUnsupportedBCryptConfig"), "\(rounds) rounds: \(error)")
            }
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "A refused count must not be worked through first")

        for rounds: UInt32 in [2, 31, 32] {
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
        }
        let cbc = try EncryptedContainer.changing(.cipher("aes256-cbc"), in: EncryptedKeyFixture.openSSH)
        XCTAssertThrowsError(try OpenSSHIdentityParser.parse(cbc, passphrase: passphrase)) { error in
            guard case IdentityError.unsupportedFormat = error else { return XCTFail("AES-CBC: \(error)") }
        }
    }

    #if os(macOS)
    /// Real files from `ssh-keygen` at the edges of the range, in both supported cipher modes.
    func testKeysAtOneThirtyOneAndThirtyTwoRoundsImportUnlockAndExportUnchangedInBothCipherModes() async throws {
        let passphrase = "fixture-only-passphrase"
        for cipher in ["aes256-ctr", "aes128-ctr"] {
            for rounds: UInt32 in [1, 31, 32] {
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
            let over = try GeneratedKey(passphrase: passphrase, options: ["-a", "33", "-Z", cipher])
            XCTAssertEqual(try EncryptedContainer.header(of: over.text).rounds, 33)
            let store = IdentityStore(secretStore: FixtureIdentitySecrets())
            do { _ = try await store.importKey(name: "33", openSSH: over.text, passphrase: passphrase); XCTFail("33 rounds must be refused") }
            catch { guard case IdentityError.unsupportedFormat = error else { return XCTFail("33 rounds: \(error)") } }
            XCTAssertThrowsError(try Curve25519.Signing.PrivateKey(sshEd25519: over.text, decryptionKey: Data(passphrase.utf8)))
        }
    }

    /// What `ssh-keygen` writes when no round count is given, for every kind of key the app imports. OpenSSH
    /// 10.6 writes 32 rounds; the count the release in use writes is recorded, and must import whatever it is.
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
        print("[bcrypt-evidence] \(OpenSSHTools.keygen) wrote default encrypted keys with \(defaults.sorted()) bcrypt rounds; all imported")
        XCTAssertEqual(defaults.count, 1)
        if OpenSSHTools.suite == "10.6p2" { XCTAssertEqual(defaults, [32], "OpenSSH 10.6p2's default") }
    }

    /// A wrong passphrase, a cancelled unlock, a deleted identity and a cleared session each leave no unlocked
    /// key behind for a 32-round key. Clearing the session is what the last window entering the background does.
    func testFailedCancelledClearedAndDeletedUnlocksLeaveNothingUnlockedAtThirtyTwoRounds() async throws {
        let passphrase = "fixture-only-passphrase"
        let key = try GeneratedKey(passphrase: passphrase, options: ["-a", "32"])
        let secrets = FixtureIdentitySecrets()
        let store = IdentityStore(secretStore: secrets)
        let identity = try await store.importKey(name: "Thirty-two", openSSH: key.text, passphrase: passphrase)
        func assertLocked(_ why: String, file: StaticString = #filePath, line: UInt = #line) async {
            do { _ = try await store.unlock(identity); XCTFail(why, file: file, line: line) }
            catch { XCTAssertEqual(error as? IdentityError, .missingPassphrase, why, file: file, line: line) }
        }
        await assertLocked("An import is not an unlock")

        do { _ = try await store.unlock(identity, passphrase: "not-the-passphrase"); XCTFail("A wrong passphrase must not unlock") }
        catch { XCTAssertEqual(error as? IdentityError, .decryptionFailed) }
        await assertLocked("A failed unlock caches nothing")

        // The derivation runs off the caller's executor; a caller cancelled meanwhile gets no key and none is kept.
        let cancelled = Task { try await store.unlock(identity, passphrase: passphrase) }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("A cancelled unlock must not return a key") } catch is CancellationError {}
        await assertLocked("A cancelled unlock caches nothing")

        let clock = ContinuousClock()
        let started = clock.now
        _ = try await store.unlock(identity, passphrase: passphrase)
        print("[bcrypt-evidence] unlocking a 32-round AES-256-CTR key took \(clock.now - started)")
        _ = try await store.unlock(identity) // Unlocked for the session, as with any other count.
        await store.clearSession()
        await assertLocked("Clearing the session locks the key")

        _ = try await store.unlock(identity, passphrase: passphrase)
        let exported = try await store.exportOpenSSH(identity)
        XCTAssertTrue(exported == Data(key.text.utf8))
        try await store.delete(identity, referencedBy: [])
        do { _ = try await store.unlock(identity); XCTFail("A deleted identity has no key") }
        catch { XCTAssertEqual(error as? IdentityError, .missingSecret) }
        do { _ = try await store.unlock(identity, passphrase: passphrase); XCTFail("A deleted identity has no key") }
        catch { XCTAssertEqual(error as? IdentityError, .missingSecret) }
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
private struct GeneratedKey {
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

    private static func keygen(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: OpenSSHTools.keygen)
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
