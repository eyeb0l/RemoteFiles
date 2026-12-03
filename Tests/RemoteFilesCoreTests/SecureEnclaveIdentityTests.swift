import XCTest
import Foundation
import Crypto
import NIOSSH
@testable import RemoteFilesCore

/// Secure Enclave identities in `IdentityStore`, with a software stand-in for the Secure Enclave: the
/// Simulator and CI machines have none. The real one is covered by the opt-in suite in
/// Tests/SecureEnclaveAcceptance, which also signs in to OpenSSH with it.
final class SecureEnclaveIdentityTests: XCTestCase {
    func testGeneratedKeyKeepsOnlyItsHandleAndDescribesItself() async throws {
        let enclave = SoftwareSecureEnclave(), secrets = FixtureIdentitySecrets()
        let store = IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: enclave)
        XCTAssertTrue(store.canGenerateSecureEnclaveKeys)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)

        XCTAssertEqual(identity.algorithm, "ecdsa-sha2-nistp256")
        XCTAssertEqual(identity.algorithmName, "ECDSA P-256")
        XCTAssertEqual(identity.secureEnclave, SecureEnclaveIdentity(requiresUserPresence: true))
        XCTAssertTrue(identity.isHardwareBacked)
        XCTAssertFalse(identity.requiresPassphrase)
        XCTAssertTrue(identity.needsInteractiveUnlock)
        XCTAssertEqual(identity.protectionSummary, "Secure Enclave")
        XCTAssertTrue(identity.publicKey.hasPrefix("ecdsa-sha2-nistp256 "))
        XCTAssertEqual(try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: identity.publicKey)).fingerprint, identity.fingerprint)

        let stored = try JSONSerialization.jsonObject(with: secrets.load(reference: identity.keychainReference)) as? [String: Any]
        XCTAssertEqual(stored?["format"] as? String, "secureEnclaveP256")
        XCTAssertEqual((stored?["bytes"] as? String).flatMap { Data(base64Encoded: $0) }, enclave.handles.first,
                       "Keychain keeps the device-bound handle and nothing else")
        XCTAssertEqual(enclave.prompts, 0, "Creating the key never asks")

        let quiet = try await store.generateSecureEnclaveKey(name: "Quiet", requiringUserPresence: false)
        XCTAssertFalse(quiet.needsInteractiveUnlock)
        XCTAssertEqual(quiet.secureEnclave, SecureEnclaveIdentity(requiresUserPresence: false))
    }

    func testMetadataRoundTripsAndOlderMetadataHasNoSecureEnclave() throws {
        let identity = IdentityMetadata(name: "Enclave", algorithm: "ecdsa-sha2-nistp256", publicKey: "ecdsa-sha2-nistp256 AAAA",
                                        fingerprint: "SHA256:x", requiresPassphrase: false, keychainReference: "ref",
                                        secureEnclave: SecureEnclaveIdentity(requiresUserPresence: true))
        XCTAssertEqual(try JSONDecoder().decode(IdentityMetadata.self, from: JSONEncoder().encode(identity)), identity)

        let older = #"{"id":"\#(UUID().uuidString)","name":"Old","algorithm":"ssh-ed25519","publicKey":"ssh-ed25519 AAAA","fingerprint":"SHA256:y","requiresPassphrase":false,"keychainReference":"old"}"#
        let decoded = try JSONDecoder().decode(IdentityMetadata.self, from: Data(older.utf8))
        XCTAssertNil(decoded.secureEnclave)
        XCTAssertFalse(decoded.isHardwareBacked)
        XCTAssertEqual(decoded.protectionSummary, "Device Keychain")
    }

    func testUserPresenceIsAskedOncePerSession() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)

        let first = try await store.unlock(identity)
        _ = try await store.unlock(identity)
        XCTAssertEqual(enclave.prompts, 1, "The confirmed key stays unlocked for the session")
        XCTAssertEqual(enclave.reasons, ["Use the SSH key “Enclave” to connect."])
        XCTAssertEqual(String(openSSHPublicKey: first.nioPrivateKey.publicKey), identity.publicKey)

        await store.clearSession()
        _ = try await store.unlock(identity, reason: "Reconnect.")
        XCTAssertEqual(enclave.prompts, 2, "Backgrounding or disconnecting locks it again")
        XCTAssertEqual(enclave.reasons.last, "Reconnect.")
    }

    func testKeyWithoutUserPresenceNeverAsks() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Quiet", requiringUserPresence: false)
        _ = try await store.unlock(identity)
        await store.clearSession()
        _ = try await store.unlock(identity)
        XCTAssertEqual(enclave.prompts, 0)
        XCTAssertEqual(enclave.opened, 2)
    }

    func testDeclinedConfirmationUnlocksNothing() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)
        enclave.answer = .declined
        await assertThrows(IdentityError.hardwareKeyDeclined) { _ = try await store.unlock(identity) }
        enclave.answer = .passcodeNotSet
        await assertThrows(IdentityError.hardwareKeyNeedsPasscode) { _ = try await store.unlock(identity) }
        enclave.answer = .confirmed
        _ = try await store.unlock(identity)
        XCTAssertEqual(enclave.prompts, 3, "Nothing was cached by the refused attempts")
    }

    func testConcurrentUnlocksShareADeclinedConfirmationUntilExplicitRetry() async throws {
        let enclave = SoftwareSecureEnclave()
        let loaded = expectation(description: "Both unlocks loaded the handle")
        loaded.expectedFulfillmentCount = 2
        // Only the two pending unlocks need to be observed. The explicit retry uses the same store.
        loaded.assertForOverFulfill = false
        let store = IdentityStore(secretStore: FixtureIdentitySecrets { loaded.fulfill() }, biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)
        enclave.answer = .waitToDecline
        let asking = Task { try await store.unlock(identity) }
        try await enclave.waitForPrompt()
        let waiting = Task { try await store.unlock(identity) }
        await fulfillment(of: [loaded], timeout: 60)

        enclave.answer = .confirmed
        enclave.release()
        await assertThrows(IdentityError.hardwareKeyDeclined) { _ = try await asking.value }
        await assertThrows(IdentityError.hardwareKeyDeclined) { _ = try await waiting.value }
        XCTAssertEqual(enclave.prompts, 1, "Dismissal ends every unlock sharing that prompt")
        XCTAssertEqual(enclave.opened, 0)

        _ = try await store.unlock(identity)
        XCTAssertEqual(enclave.prompts, 2, "An explicit retry gets a fresh confirmation")
    }

    /// Disconnecting or backgrounding while Face ID is showing must not leave the key unlocked once it is confirmed.
    func testSessionEndingDuringConfirmationCachesNothing() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)
        enclave.answer = .wait
        let unlocking = Task { try await store.unlock(identity) }
        try await enclave.waitForPrompt()
        await store.clearSession()
        enclave.release()
        await assertThrows(IdentityError.sessionEnded) { _ = try await unlocking.value }
        enclave.answer = .confirmed
        _ = try await store.unlock(identity)
        XCTAssertEqual(enclave.prompts, 2, "The interrupted confirmation was not reused")
    }

    /// Several servers reconnecting together with one key, as after returning to the foreground, ask once.
    func testConcurrentUnlocksShareOneConfirmation() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)
        enclave.answer = .wait
        let first = Task { try await store.unlock(identity) }
        try await enclave.waitForPrompt()
        let second = Task { try await store.unlock(identity) }
        try await Task.sleep(for: .milliseconds(50))
        enclave.release()
        let keys = try await [first.value, second.value]
        XCTAssertEqual(keys.map { String(openSSHPublicKey: $0.nioPrivateKey.publicKey) }, [identity.publicKey, identity.publicKey])
        XCTAssertEqual(enclave.prompts, 1)
    }

    /// A confirmation begun before the session ended never unlocks the key in the next one, even for an unlock
    /// that starts while it is still showing.
    func testConfirmationFromAnEndedSessionIsNotShared() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)
        enclave.answer = .wait
        let before = Task { try await store.unlock(identity) }
        try await enclave.waitForPrompt()
        await store.clearSession()
        let after = Task { try await store.unlock(identity) }
        try await enclave.waitForPrompt(count: 2)
        enclave.release()
        await assertThrows(IdentityError.sessionEnded) { _ = try await before.value }
        _ = try await after.value
        XCTAssertEqual(enclave.prompts, 2, "The unlock in the new session asked for itself")
    }

    /// Ending the session while two unlocks share a confirmation ends both, without asking again.
    func testSessionEndingWhileUnlocksShareAConfirmationAsksNoMore() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)
        enclave.answer = .wait
        let asking = Task { try await store.unlock(identity) }
        try await enclave.waitForPrompt()
        let waiting = Task { try await store.unlock(identity) }
        try await Task.sleep(for: .milliseconds(50))
        await store.clearSession()
        enclave.release()
        await assertThrows(IdentityError.sessionEnded) { _ = try await asking.value }
        await assertThrows(IdentityError.sessionEnded) { _ = try await waiting.value }
        XCTAssertEqual(enclave.prompts, 1)
    }

    /// Locking one key while it is being confirmed, as when its last connection is removed, ends that confirmation.
    func testSelectiveClearEndsThatKeysConfirmation() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)
        enclave.answer = .wait
        let unlocking = Task { try await store.unlock(identity) }
        try await enclave.waitForPrompt()
        await store.clearSession(keeping: [])
        enclave.release()
        await assertThrows(IdentityError.sessionEnded) { _ = try await unlocking.value }
        enclave.answer = .confirmed
        _ = try await store.unlock(identity)
        XCTAssertEqual(enclave.prompts, 2)
    }

    /// Cancelling the connection that asked dismisses its prompt; one that was waiting then asks itself.
    func testCancellingTheAskingUnlockLetsAWaitingOneAsk() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)
        enclave.answer = .wait
        let asking = Task { try await store.unlock(identity) }
        try await enclave.waitForPrompt()
        let waiting = Task { try await store.unlock(identity) }
        try await Task.sleep(for: .milliseconds(50))
        enclave.answer = .confirmed
        asking.cancel()
        enclave.release()
        do { _ = try await asking.value; XCTFail("The cancelled unlock must not succeed") } catch is CancellationError {}
        _ = try await waiting.value
        XCTAssertEqual(enclave.prompts, 2)
    }

    /// With the asking unlock cancelled, the unlocks that were waiting share one replacement prompt between them.
    func testWaitersShareOneReplacementWhenTheAskingUnlockIsCancelled() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: true)
        enclave.answer = .wait
        let asking = Task { try await store.unlock(identity) }
        try await enclave.waitForPrompt()
        let waiters = [Task { try await store.unlock(identity) }, Task { try await store.unlock(identity) }]
        try await Task.sleep(for: .milliseconds(50))
        asking.cancel()
        enclave.release()
        do { _ = try await asking.value; XCTFail("The cancelled unlock must not succeed") } catch is CancellationError {}
        try await enclave.waitForPrompt()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(enclave.prompts, 2, "One replacement, not one per waiter")
        enclave.release()
        for waiter in waiters { _ = try await waiter.value }
        XCTAssertEqual(enclave.prompts, 2)
    }

    func testKeyCannotBeExportedOrGivenABiometricCopy() async throws {
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: SoftwareSecureEnclave())
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: false)
        await assertThrows(IdentityError.notExportable) { _ = try await store.exportOpenSSH(identity) }
        _ = try await store.unlock(identity)
        await assertThrows(IdentityError.missingPassphrase) { try await store.enableBiometricUnlock(identity) }
    }

    func testWithoutASecureEnclaveNothingIsCreatedAndOldKeysExplainWhy() async throws {
        let secrets = FixtureIdentitySecrets(), enclave = SoftwareSecureEnclave()
        let identity = try await IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: enclave)
            .generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: false)

        enclave.isAvailable = false
        let unavailable = IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: enclave)
        XCTAssertFalse(unavailable.canGenerateSecureEnclaveKeys)
        await assertThrows(IdentityError.secureEnclaveUnavailable) {
            _ = try await unavailable.generateSecureEnclaveKey(name: "No", requiringUserPresence: false)
        }
        await assertThrows(IdentityError.hardwareKeyUnavailable) { _ = try await unavailable.unlock(identity) }

        let none = IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: nil)
        XCTAssertFalse(none.canGenerateSecureEnclaveKeys)
        await assertThrows(IdentityError.hardwareKeyUnavailable) { _ = try await none.unlock(identity) }
    }

    /// A handle that opens a different key, or none, is never used.
    func testHandleThatOpensAnotherKeyIsRefused() async throws {
        let enclave = SoftwareSecureEnclave()
        let store = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: enclave)
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: false)
        enclave.replaceKeys()
        await assertThrows(IdentityError.malformedKey) { _ = try await store.unlock(identity) }
        enclave.forgetKeys()
        await assertThrows(IdentityError.hardwareKeyUnavailable) { _ = try await store.unlock(identity) }
    }

    func testDeletingRemovesTheHandle() async throws {
        let secrets = FixtureIdentitySecrets()
        let store = IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: SoftwareSecureEnclave())
        let identity = try await store.generateSecureEnclaveKey(name: "Enclave", requiringUserPresence: false)
        _ = try await store.unlock(identity)
        try await store.delete(identity, referencedBy: [])
        XCTAssertThrowsError(try secrets.load(reference: identity.keychainReference))
        await assertThrows(IdentityError.missingSecret) { _ = try await store.unlock(identity) }
    }

    private func assertThrows(_ expected: IdentityError, file: StaticString = #filePath, line: UInt = #line,
                              _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("Expected \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? IdentityError, expected, file: file, line: line) }
    }
}

/// Software keys behind the Secure Enclave interface. The handle stands in for the device-bound blob.
final class SoftwareSecureEnclave: SecureEnclaveKeyStore, @unchecked Sendable {
    enum Answer { case confirmed, declined, passcodeNotSet, wait, waitToDecline }

    private let lock = NSLock()
    private var keys: [Data: P256.Signing.PrivateKey] = [:]
    private var _isAvailable = true, _answer = Answer.confirmed
    private var _prompts = 0, _opened = 0, _reasons: [String] = [], _handles: [Data] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    struct NoPrompt: Error {}

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var isAvailable: Bool { get { locked { _isAvailable } } set { locked { _isAvailable = newValue } } }
    var answer: Answer { get { locked { _answer } } set { locked { _answer = newValue } } }
    var prompts: Int { locked { _prompts } }
    var opened: Int { locked { _opened } }
    var reasons: [String] { locked { _reasons } }
    var handles: [Data] { locked { _handles } }

    func generate(requiringUserPresence: Bool) throws -> (handle: Data, publicKey: NIOSSHPublicKey) {
        guard isAvailable else { throw IdentityError.secureEnclaveUnavailable }
        let key = P256.Signing.PrivateKey()
        let handle = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        locked { keys[handle] = key; _handles.append(handle) }
        return (handle, NIOSSHPrivateKey(p256Key: key).publicKey)
    }

    func signingKey(handle: Data, requiringUserPresence: Bool, reason: String) async throws -> IdentityPrivateKey {
        guard isAvailable else { throw IdentityError.hardwareKeyUnavailable }
        if requiringUserPresence {
            let answer = locked { _prompts += 1; _reasons.append(reason); return _answer }
            switch answer {
            case .confirmed: break
            case .declined: throw IdentityError.hardwareKeyDeclined
            case .passcodeNotSet: throw IdentityError.hardwareKeyNeedsPasscode
            case .wait, .waitToDecline:
                await withCheckedContinuation { continuation in locked { waiting.append(continuation) } }
                try Task.checkCancellation() // As a cancelled prompt is dismissed unanswered.
                if case .waitToDecline = answer { throw IdentityError.hardwareKeyDeclined }
            }
        }
        let key: P256.Signing.PrivateKey? = locked { _opened += 1; return keys[handle] }
        guard let key else { throw IdentityError.hardwareKeyUnavailable }
        return .p256(key)
    }

    /// Returns once `count` confirmations are waiting for `release()`.
    func waitForPrompt(count: Int = 1) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while locked({ waiting.count < count }) {
            guard ContinuousClock.now < deadline else { throw NoPrompt() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Answers every waiting confirmation.
    func release() { locked { () -> [CheckedContinuation<Void, Never>] in defer { waiting = [] }; return waiting }.forEach { $0.resume() } }
    func replaceKeys() { locked { for handle in keys.keys { keys[handle] = P256.Signing.PrivateKey() } } }
    func forgetKeys() { locked { keys.removeAll() } }
}
