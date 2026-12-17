import XCTest
import Foundation
@testable import RemoteFilesCore

/// A biometric store whose loads can be held, so an unlock is in progress while keys are cleared.
private final class GatedBiometrics: BiometricKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var held: [CheckedContinuation<Void, Never>] = []
    private var pausing = false
    private var prompts = 0
    private var failWithCancellation = false
    private var checkTaskCancellation = false
    var promptCount: Int { lock.withLock { prompts } }
    func pause(failWithCancellation: Bool = false, checkTaskCancellation: Bool = false) {
        lock.withLock {
            pausing = true
            self.failWithCancellation = failWithCancellation
            self.checkTaskCancellation = checkTaskCancellation
        }
    }
    func resume() {
        lock.lock(); pausing = false; let waiting = held; held = []; lock.unlock()
        waiting.forEach { $0.resume() }
    }
    var heldLoads: Int { lock.lock(); defer { lock.unlock() }; return held.count }
    func save(_ data: Data, reference: String) throws { lock.lock(); storage[reference] = data; lock.unlock() }
    func load(reference: String, reason: String) async throws -> Data {
        // An in-flight Keychain read may already have its bytes when the identity is deleted.
        guard let data = lock.withLock({ prompts += 1; return storage[reference] }) else { throw IdentityError.biometricsUnavailable }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if pausing { held.append(continuation); lock.unlock() } else { lock.unlock(); continuation.resume() }
        }
        let (shouldFail, shouldCheck) = lock.withLock { (failWithCancellation, checkTaskCancellation) }
        if shouldCheck { try Task.checkCancellation() }
        if shouldFail { throw CancellationError() }
        return data
    }
    func contains(reference: String) -> Bool { lock.lock(); defer { lock.unlock() }; return storage[reference] != nil }
    func delete(reference: String) throws { lock.lock(); storage.removeValue(forKey: reference); lock.unlock() }
}

/// A connection change closes the connection but not the session: keys other connections use stay unlocked.
final class IdentitySelectiveClearTests: XCTestCase {
    func testSharedIdentityStoreIsScopedToItsLibraryAndHeldWeakly() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        weak var observed: IdentityStore?
        do {
            let store = IdentityStore.shared(directory: directory)
            observed = store
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            XCTAssertTrue(store === IdentityStore.shared(directory: directory.appendingPathComponent(".")))
            XCTAssertFalse(store === IdentityStore.shared(directory: directory.appendingPathComponent("Other")))
        }
        XCTAssertNil(observed)
    }

    func testConcurrentBiometricUnlocksShareOnePrompt() async throws {
        let biometrics = GatedBiometrics()
        let store = EncryptedKeyFixture.makeStore(biometrics: biometrics)
        let key = try await EncryptedKeyFixture.importKey(into: store)
        try await EncryptedKeyFixture.unlock(key, in: store)
        try await store.enableBiometricUnlock(key)
        await store.clearSession()
        biometrics.pause()
        defer { biometrics.resume() }
        let windows = (0..<8).map { _ in Task { try await store.unlockWithBiometrics(key, reason: "Test") } }
        for _ in 0..<400 where biometrics.heldLoads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(biometrics.heldLoads, 1)
        biometrics.resume()
        for window in windows { _ = try await window.value }
        XCTAssertEqual(biometrics.promptCount, 1)
    }

    func testDeletingAnIdentityInvalidatesAnUnlockAlreadyInFlight() async throws {
        let biometrics = GatedBiometrics()
        let store = EncryptedKeyFixture.makeStore(biometrics: biometrics)
        let key = try await EncryptedKeyFixture.importKey(into: store)
        try await EncryptedKeyFixture.unlock(key, in: store)
        try await store.enableBiometricUnlock(key)
        await store.clearSession()
        biometrics.pause()
        defer { biometrics.resume() }
        let unlock = Task { try await store.unlockWithBiometrics(key, reason: "Test") }
        for _ in 0..<400 where biometrics.heldLoads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(biometrics.heldLoads, 1)
        try await store.delete(key, referencedBy: [])
        biometrics.resume()
        do { _ = try await unlock.value; XCTFail("Deleted identity unlocked") }
        catch IdentityError.sessionEnded {}
        do { _ = try await store.unlock(key); XCTFail("Deleted identity cached") }
        catch IdentityError.missingSecret {}
    }

    func testClearingKeepingSomeKeysLocksOnlyTheOthers() async throws {
        let store = EncryptedKeyFixture.makeStore()
        let kept = try await EncryptedKeyFixture.importKey(into: store, name: "Kept")
        let dropped = try await EncryptedKeyFixture.importKey(into: store, name: "Dropped")
        let alsoDropped = try await EncryptedKeyFixture.importKey(into: store, name: "Also dropped")
        for identity in [kept, dropped, alsoDropped] { try await EncryptedKeyFixture.unlock(identity, in: store) }
        await store.clearSession(keeping: [kept.id])
        let keptUnlocked = try await EncryptedKeyFixture.isUnlocked(kept, in: store)
        let droppedUnlocked = try await EncryptedKeyFixture.isUnlocked(dropped, in: store)
        let alsoDroppedUnlocked = try await EncryptedKeyFixture.isUnlocked(alsoDropped, in: store)
        XCTAssertTrue(keptUnlocked)
        XCTAssertFalse(droppedUnlocked)
        XCTAssertFalse(alsoDroppedUnlocked)
        // A locked key unlocks again as usual, and keeping nothing is the same as clearing the session.
        try await EncryptedKeyFixture.unlock(dropped, in: store)
        await store.clearSession(keeping: [])
        let keptAfterwards = try await EncryptedKeyFixture.isUnlocked(kept, in: store)
        let droppedAfterwards = try await EncryptedKeyFixture.isUnlocked(dropped, in: store)
        XCTAssertFalse(keptAfterwards); XCTAssertFalse(droppedAfterwards)
    }

    func testLockingAnIdentityDuringUnlockDoesNotTouchUnrelatedKeys() async throws {
        let biometrics = GatedBiometrics()
        let store = EncryptedKeyFixture.makeStore(biometrics: biometrics)
        let other = try await EncryptedKeyFixture.importKey(into: store, name: "Active")
        let target = try await EncryptedKeyFixture.importKey(into: store, name: "Cancelled")
        for key in [other, target] { try await EncryptedKeyFixture.unlock(key, in: store) }
        try await store.enableBiometricUnlock(target)
        await store.lockIdentity(target.id)
        biometrics.pause()
        let pending = Task { try await store.unlockWithBiometrics(target, reason: "Test") }
        for _ in 0..<400 where biometrics.heldLoads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(biometrics.heldLoads, 1)
        await store.lockIdentity(target.id)
        biometrics.resume()
        do { _ = try await pending.value; XCTFail("A cancelled unlock must not cache its result") }
        catch IdentityError.sessionEnded {}
        let active = try await EncryptedKeyFixture.isUnlocked(other, in: store)
        let cancelled = try await EncryptedKeyFixture.isUnlocked(target, in: store)
        XCTAssertTrue(active); XCTAssertFalse(cancelled)
    }

    func testAnIdentityIDNoKeyHasIsIgnored() async throws {
        let store = EncryptedKeyFixture.makeStore()
        let identity = try await EncryptedKeyFixture.importKey(into: store)
        try await EncryptedKeyFixture.unlock(identity, in: store)
        await store.clearSession(keeping: [identity.id, UUID()])
        let unlocked = try await EncryptedKeyFixture.isUnlocked(identity, in: store)
        XCTAssertTrue(unlocked)
    }

    /// An unlock under way when its key is cleared caches nothing, as after `clearSession()`; one for a key
    /// that is kept completes; one begun afterwards is not affected by the earlier clear.
    func testUnlockInProgressWhenItsKeyIsClearedCachesNothingAndOthersComplete() async throws {
        let biometrics = GatedBiometrics()
        let store = EncryptedKeyFixture.makeStore(biometrics: biometrics)
        let kept = try await EncryptedKeyFixture.importKey(into: store, name: "Kept")
        let evicted = try await EncryptedKeyFixture.importKey(into: store, name: "Evicted")
        for identity in [kept, evicted] {
            try await EncryptedKeyFixture.unlock(identity, in: store)
            try await store.enableBiometricUnlock(identity)
        }
        await store.clearSession()
        biometrics.pause()
        let keptUnlock = Task { try await store.unlockWithBiometrics(kept, reason: "Test") }
        let evictedUnlock = Task { try await store.unlockWithBiometrics(evicted, reason: "Test") }
        for _ in 0..<400 where biometrics.heldLoads < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(biometrics.heldLoads, 2, "Both unlocks are in progress")
        await store.clearSession(keeping: [kept.id])
        biometrics.resume()
        _ = try await keptUnlock.value
        do { _ = try await evictedUnlock.value; XCTFail("An unlock of a cleared key must not complete") }
        catch IdentityError.sessionEnded { }
        let keptUnlocked = try await EncryptedKeyFixture.isUnlocked(kept, in: store)
        let evictedUnlocked = try await EncryptedKeyFixture.isUnlocked(evicted, in: store)
        XCTAssertTrue(keptUnlocked, "The unlock of a kept key was not cancelled")
        XCTAssertFalse(evictedUnlocked, "The cleared key's unlock cached nothing")
        // Unlocking the cleared key afterwards works, so the clear didn't poison the identity.
        _ = try await store.unlockWithBiometrics(evicted, reason: "Test")
        let unlockedAgain = try await EncryptedKeyFixture.isUnlocked(evicted, in: store)
        XCTAssertTrue(unlockedAgain)
    }

    func testClearingBeforeAnUnlockDoesNotStopIt() async throws {
        let store = EncryptedKeyFixture.makeStore()
        let identity = try await EncryptedKeyFixture.importKey(into: store)
        await store.clearSession(keeping: [])
        try await EncryptedKeyFixture.unlock(identity, in: store)
        let unlocked = try await EncryptedKeyFixture.isUnlocked(identity, in: store)
        XCTAssertTrue(unlocked, "A clear before the unlock does not stop a later one")
    }

    func testCancellingFirstBiometricWaiterLeavesSharedPromptRunningForSecondWaiter() async throws {
        let biometrics = GatedBiometrics()
        let store = EncryptedKeyFixture.makeStore(biometrics: biometrics)
        let key = try await EncryptedKeyFixture.importKey(into: store)
        try await EncryptedKeyFixture.unlock(key, in: store)
        try await store.enableBiometricUnlock(key)
        await store.clearSession()
        biometrics.pause(checkTaskCancellation: true)
        defer { biometrics.resume() }
        let first = Task { try await store.unlockWithBiometrics(key, reason: "Window 1") }
        for _ in 0..<400 where biometrics.heldLoads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let second = Task { try await store.unlockWithBiometrics(key, reason: "Window 2") }
        // Let second attach as a waiter on the shared prompt before first cancels.
        try await Task.sleep(for: .milliseconds(25))
        first.cancel()
        // Cancelled waiter returns immediately without waiting for Face ID to finish.
        do { _ = try await first.value; XCTFail("Cancelled waiter must not succeed") }
        catch is CancellationError {}
        biometrics.resume()
        _ = try await second.value
        XCTAssertEqual(biometrics.promptCount, 1)
        let unlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
        XCTAssertTrue(unlocked)
    }

    func testSharedBiometricPromptCancellationMapsToBiometricsDeclinedForUncancelledWaiters() async throws {
        let biometrics = GatedBiometrics()
        let store = EncryptedKeyFixture.makeStore(biometrics: biometrics)
        let key = try await EncryptedKeyFixture.importKey(into: store)
        try await EncryptedKeyFixture.unlock(key, in: store)
        try await store.enableBiometricUnlock(key)
        await store.clearSession()
        biometrics.pause(failWithCancellation: true)
        defer { biometrics.resume() }
        let waiter = Task { try await store.unlockWithBiometrics(key, reason: "Window 1") }
        for _ in 0..<400 where biometrics.heldLoads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        biometrics.resume()
        do { _ = try await waiter.value; XCTFail("Cancelled prompt must not unlock") }
        catch IdentityError.biometricsDeclined {}
    }
}
