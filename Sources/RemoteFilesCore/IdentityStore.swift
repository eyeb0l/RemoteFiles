import Foundation
import Security
import LocalAuthentication
import Crypto
@_spi(CompositeIdentity) import Citadel
import NIOSSH

/// Safe to persist with connection metadata. This value never contains private material.
public struct IdentityMetadata: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public let algorithm: String
    public let publicKey: String
    public let fingerprint: String
    public let requiresPassphrase: Bool
    public let keychainReference: String
    /// Set for a key created in the Secure Enclave. Absent from metadata saved before such keys existed.
    public let secureEnclave: SecureEnclaveIdentity?

    public init(id: UUID = UUID(), name: String, algorithm: String = "ssh-ed25519", publicKey: String,
                fingerprint: String, requiresPassphrase: Bool, keychainReference: String,
                secureEnclave: SecureEnclaveIdentity? = nil) {
        self.id = id; self.name = name; self.algorithm = algorithm; self.publicKey = publicKey
        self.fingerprint = fingerprint; self.requiresPassphrase = requiresPassphrase
        self.keychainReference = keychainReference; self.secureEnclave = secureEnclave
    }
}

/// How a Secure Enclave key may be used. Fixed when the key is created.
public struct SecureEnclaveIdentity: Codable, Hashable, Sendable {
    /// Face ID, Touch ID or the device passcode is asked for before the key is used in each foreground session.
    public let requiresUserPresence: Bool
    public init(requiresUserPresence: Bool) { self.requiresUserPresence = requiresUserPresence }
}

public enum IdentityError: LocalizedError, Equatable, Sendable {
    case publicKeyOnly, malformedKey, unsupportedFormat(String), missingPassphrase, decryptionFailed
    case missingSecret, keychain(Int32), identityInUse, sessionEnded
    case biometricsUnavailable, biometricsDeclined
    case secureEnclaveUnavailable, hardwareKeyUnavailable, hardwareKeyDeclined, hardwareKeyNeedsPasscode, notExportable

    public var errorDescription: String? {
        switch self {
        case .publicKeyOnly: return "This is a public key. Import its OpenSSH private-key file instead."
        case .malformedKey: return "This private key is malformed or damaged. Choose a complete OpenSSH Ed25519, RSA or ECDSA private key."
        case .unsupportedFormat(let reason): return "This key format is not supported in the preview. \(reason)"
        case .missingPassphrase: return "Enter the passphrase for this encrypted private key."
        case .decryptionFailed: return "The private key could not be unlocked. Check its passphrase; a damaged encrypted key can cause the same error."
        case .missingSecret: return "This identity's private key is no longer available on this device. Import it again or choose another identity."
        case .keychain(let status): return "The device could not access the private key in Keychain (\(status)). Unlock the device and try again."
        case .identityInUse: return "A saved connection still uses this identity. Choose another identity for that connection before deleting it."
        case .sessionEnded: return "The connection session ended. Unlock the identity again to reconnect."
        case .biometricsUnavailable: return "Face ID unlock is no longer available for this key, for example because Face ID changed. Enter its passphrase; you can turn Face ID unlock on again."
        case .biometricsDeclined: return "Face ID didn't unlock the key. Enter its passphrase instead."
        case .secureEnclaveUnavailable: return "This device's Secure Enclave couldn't create a key. Generate an Ed25519 key instead."
        case .hardwareKeyUnavailable: return "This key's Secure Enclave isn't available, for example because the key was created on another device or before this one was erased. Generate a new key and add its public key to the server."
        case .hardwareKeyDeclined: return "The key wasn't used because Face ID or the passcode wasn't confirmed. Connect again to try again."
        case .hardwareKeyNeedsPasscode: return "Asking for Face ID or the passcode before using this key needs a device passcode. Set one in Settings, then try again."
        case .notExportable: return "This key was created in the Secure Enclave and can't leave this device. To connect from another device, generate a key there and add its public key to the server."
        }
    }
}

/// Injectable only for deterministic tests. The app always uses KeychainIdentitySecretStore.
public protocol IdentitySecretStore: Sendable {
    func save(_ data: Data, reference: String) throws
    func load(reference: String) throws -> Data
    func delete(reference: String) throws
}

public struct KeychainIdentitySecretStore: IdentitySecretStore {
    private let service: String
    public init(service: String = "app.remotefiles.ssh-identities") { self.service = service }

    private func query(reference: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: reference,
         kSecAttrSynchronizable as String: false]
    }

    public func save(_ data: Data, reference: String) throws {
        var attributes = query(reference: reference)
        attributes[kSecValueData as String] = data
        // No migration to another device, iCloud sync, or access while the device is locked.
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw IdentityError.keychain(status) }
    }

    public func load(reference: String) throws -> Data {
        try Task.checkCancellation()
        var attributes = query(reference: reference)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        guard status != errSecItemNotFound else { throw IdentityError.missingSecret }
        guard status == errSecSuccess, let data = result as? Data else { throw IdentityError.keychain(status) }
        return data
    }

    public func delete(reference: String) throws {
        let status = SecItemDelete(query(reference: reference) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw IdentityError.keychain(status) }
    }
}

/// Keychain items readable only after the currently enrolled Face ID or Touch ID. Injectable for tests.
public protocol BiometricKeyStore: Sendable {
    /// Replaces any existing item. Never prompts.
    func save(_ data: Data, reference: String) throws
    /// Asks for Face ID or Touch ID with `reason`, then reads the item. Cancelling the task dismisses
    /// the prompt and throws `CancellationError` without reading.
    func load(reference: String, reason: String) async throws -> Data
    /// Whether an item exists, without prompting.
    func contains(reference: String) -> Bool
    func delete(reference: String) throws
}

/// Unlocked keys for Face ID unlock: this device only, never synchronised, readable only while a
/// passcode is set and only after biometrics enrolled when the item was saved. Changing Face ID
/// enrolment makes the item unreadable; the passphrase then unlocks the original as before.
public struct KeychainBiometricKeyStore: BiometricKeyStore {
    private let service: String
    public init(service: String = "app.remotefiles.ssh-identities.biometric") { self.service = service }

    private func query(reference: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: reference,
         kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: true]
    }

    public func save(_ data: Data, reference: String) throws {
        try delete(reference: reference)
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                           .biometryCurrentSet, &error) else {
            throw IdentityError.biometricsUnavailable
        }
        var attributes = query(reference: reference)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessControl as String] = access
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw IdentityError.keychain(status) }
    }

    public func load(reference: String, reason: String) async throws -> Data {
        // Authenticate first so cancellation and lockout are reported before Keychain is touched.
        let context = LAContext()
        context.localizedFallbackTitle = "Enter Passphrase"
        do {
            // Cancelling the task does not stop the prompt; invalidating its context does.
            _ = try await withTaskCancellationHandler {
                try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
            } onCancel: { context.invalidate() }
        } catch let error as LAError {
            try Task.checkCancellation()
            switch error.code {
            case .biometryNotAvailable, .biometryNotEnrolled: throw IdentityError.biometricsUnavailable
            default: throw IdentityError.biometricsDeclined
            }
        }
        var attributes = query(reference: reference)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        attributes[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw IdentityError.biometricsUnavailable }
            return data
        case errSecUserCanceled: throw IdentityError.biometricsDeclined
        // A missing item, or one invalidated by a Face ID enrolment change.
        case errSecItemNotFound, errSecAuthFailed: throw IdentityError.biometricsUnavailable
        default: throw IdentityError.keychain(status)
        }
    }

    public func contains(reference: String) -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        var attributes = query(reference: reference)
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        attributes[kSecUseAuthenticationContext as String] = context
        let status = SecItemCopyMatching(attributes as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    public func delete(reference: String) throws {
        let status = SecItemDelete(query(reference: reference) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw IdentityError.keychain(status) }
    }
}

public actor IdentityStore {
    private static let stores = SharedFileStores<IdentityStore>()
    public static func shared(directory: URL) -> IdentityStore {
        stores.store(at: directory) { _ in IdentityStore() }
    }

    private struct StoredSecret: Codable {
        enum Format: String, Codable { case generatedEd25519, importedOpenSSH, biometricSigningKey, secureEnclaveP256 }
        let version: Int
        let format: Format
        /// Wiped when released, as `encoded()` is: for a key without a passphrase this is the private key.
        let bytes: Data

        init(version: Int, format: Format, bytes: Data) {
            self.version = version; self.format = format; self.bytes = bytes
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            version = try values.decode(Int.self, forKey: .version)
            format = try values.decode(Format.self, forKey: .format)
            var decoded = try values.decode(Data.self, forKey: .bytes)
            bytes = SecretMemory.data(moving: &decoded)
        }

        func encoded() throws -> Data {
            var json = try JSONEncoder().encode(self)
            return SecretMemory.data(moving: &json)
        }
    }

    private let secretStore: any IdentitySecretStore
    /// Nil where biometric Keychain items are unavailable, such as the macOS test host.
    private let biometricStore: (any BiometricKeyStore)?
    /// Nil where there is no Secure Enclave to use.
    private let secureEnclave: (any SecureEnclaveKeyStore)?
    /// Whether this store imports and unlocks `ssh-mldsa44-ed25519` identities. False for every store
    /// the app creates; only the internal initialiser below can set it.
    private let compositeIdentities: Bool
    private var unlocked: [UUID: IdentityPrivateKey] = [:]
    private var sessionGeneration: UInt64 = 0
    /// Counts the times a selective clear locked or discarded one identity. An unlock that began before
    /// that caches nothing, as one that began before `clearSession()` doesn't, while unlocks of other
    /// identities carry on.
    private var identityGenerations: [UUID: UInt64] = [:]
    /// Unlocks that have begun and not finished, per identity, so a selective clear knows to end them.
    private var unlocking: [UUID: Int] = [:]
    private struct SharedBiometricPrompt {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Result<Data, Error>, Never>]
    }
    /// Windows displaying the unlock sheet together share one Keychain prompt and its outcome.
    private var biometricPrompts: [UUID: SharedBiometricPrompt] = [:]
    /// The Secure Enclave confirmation in progress for each key, so that connections unlocking it together,
    /// such as several servers reconnecting in the foreground, ask once. Only unlocks in the same session
    /// share one; clearing the session cancels it.
    private var confirming: [UUID: (task: Task<IdentityPrivateKey, Error>, generation: UInt64, identityGeneration: UInt64)] = [:]

    public init(secretStore: any IdentitySecretStore = KeychainIdentitySecretStore(),
                biometricStore: (any BiometricKeyStore)? = IdentityStore.defaultBiometricStore,
                secureEnclave: (any SecureEnclaveKeyStore)? = CryptoKitSecureEnclaveKeyStore()) {
        self.secretStore = secretStore
        self.biometricStore = biometricStore
        self.secureEnclave = secureEnclave
        self.compositeIdentities = false
    }

    /// The internal opt-in for the composite-identity prototype. Not public, so nothing outside this
    /// module's own tests (`@testable import`) can reach it, and an app build has no caller.
    init(secretStore: any IdentitySecretStore, biometricStore: (any BiometricKeyStore)? = nil,
         secureEnclave: (any SecureEnclaveKeyStore)? = nil, experimentalCompositeIdentities: Bool) {
        self.secretStore = secretStore
        self.biometricStore = biometricStore
        self.secureEnclave = secureEnclave
        self.compositeIdentities = experimentalCompositeIdentities
    }

    /// Whether `generateSecureEnclaveKey` can work here. False in the Simulator.
    public nonisolated var canGenerateSecureEnclaveKeys: Bool { secureEnclave?.isAvailable ?? false }

    public static var defaultBiometricStore: (any BiometricKeyStore)? {
        #if os(iOS)
        KeychainBiometricKeyStore()
        #else
        nil
        #endif
    }

    public func generate(name: String) throws -> IdentityMetadata {
        let key = Curve25519.Signing.PrivateKey()
        let metadata = try makeMetadata(name: name, key: .ed25519(key), requiresPassphrase: false)
        let secret = StoredSecret(version: 1, format: .generatedEd25519, bytes: key.rawRepresentation)
        try secretStore.save(secret.encoded(), reference: metadata.keychainReference)
        return metadata
    }

    /// Creates a P-256 key in the Secure Enclave. Keychain keeps only its device-bound handle; the key can't be
    /// exported. With `requiringUserPresence`, Face ID, Touch ID or the passcode is asked for before each use.
    public func generateSecureEnclaveKey(name: String, requiringUserPresence: Bool) throws -> IdentityMetadata {
        guard let secureEnclave, secureEnclave.isAvailable else { throw IdentityError.secureEnclaveUnavailable }
        let created = try secureEnclave.generate(requiringUserPresence: requiringUserPresence)
        let details = try HostKeyDetails(publicKey: created.publicKey)
        guard details.algorithm == "ecdsa-sha2-nistp256" else { throw IdentityError.secureEnclaveUnavailable }
        let id = UUID()
        let metadata = IdentityMetadata(id: id, name: name, algorithm: details.algorithm, publicKey: details.publicKey,
                                        fingerprint: details.fingerprint, requiresPassphrase: false, keychainReference: id.uuidString,
                                        secureEnclave: SecureEnclaveIdentity(requiresUserPresence: requiringUserPresence))
        let secret = StoredSecret(version: 1, format: .secureEnclaveP256, bytes: created.handle)
        try secretStore.save(secret.encoded(), reference: metadata.keychainReference)
        return metadata
    }

    /// Validates before saving. In particular, encrypted imports retain their encrypted original bytes.
    public func importKey(name: String, openSSH: String, passphrase: String? = nil) async throws -> IdentityMetadata {
        let generation = sessionGeneration, composite = compositeIdentities
        let parsed = try await Task.detached(priority: .userInitiated) {
            try OpenSSHIdentityParser.parse(openSSH, passphrase: passphrase, allowingComposite: composite)
        }.value
        try Task.checkCancellation()
        guard generation == sessionGeneration else { throw IdentityError.sessionEnded }
        let metadata = try makeMetadata(name: name, key: parsed.key, requiresPassphrase: parsed.encrypted)
        let secret = StoredSecret(version: 1, format: .importedOpenSSH, bytes: SecretMemory.data(copying: openSSH.utf8))
        try secretStore.save(secret.encoded(), reference: metadata.keychainReference)
        // Import validation must not create a long-lived unlocked session.
        return metadata
    }

    /// A Secure Enclave key that requires user presence asks for Face ID, Touch ID or the passcode here, with
    /// `reason`, or a default naming the key.
    public func unlock(_ metadata: IdentityMetadata, passphrase: String? = nil, reason: String? = nil) async throws -> IdentityPrivateKey {
        if let key = unlocked[metadata.id] { return key }
        let data = try secretStore.load(reference: metadata.keychainReference)
        guard let secret = try? JSONDecoder().decode(StoredSecret.self, from: data), secret.version == 1 else {
            throw IdentityError.malformedKey
        }
        let generation = sessionGeneration, identityGeneration = identityGenerations[metadata.id, default: 0]
        let composite = compositeIdentities
        unlocking[metadata.id, default: 0] += 1
        defer { finishedUnlocking(metadata.id) }
        let key: IdentityPrivateKey
        if secret.format == .secureEnclaveP256 {
            guard let secureEnclave, let options = metadata.secureEnclave else { throw IdentityError.hardwareKeyUnavailable }
            // A user decline ends every unlock sharing the prompt. Cancelling the asking task still
            // lets another unlock ask on its own behalf.
            var shared: IdentityPrivateKey?
            while shared == nil, let pending = confirming[metadata.id],
                  pending.generation == generation, pending.identityGeneration == identityGeneration {
                let result = await pending.task.result
                try Task.checkCancellation()
                // A session cleared meanwhile cancelled that confirmation; this unlock can't succeed, so don't ask again.
                guard generation == sessionGeneration, identityGeneration == identityGenerations[metadata.id, default: 0] else {
                    throw IdentityError.sessionEnded
                }
                if case .failure(IdentityError.hardwareKeyDeclined) = result { throw IdentityError.hardwareKeyDeclined }
                shared = try? result.get()
                // Join a replacement another waiter has started, or ask if there is none yet.
                if shared == nil, confirming[metadata.id]?.task == pending.task { break }
            }
            if let shared {
                key = shared
            } else {
                let handle = secret.bytes, reason = reason ?? "Use the SSH key “\(metadata.name)” to connect."
                let confirmation = Task {
                    try await secureEnclave.signingKey(handle: handle, requiringUserPresence: options.requiresUserPresence, reason: reason)
                }
                confirming[metadata.id] = (confirmation, generation, identityGeneration)
                defer { if confirming[metadata.id]?.task == confirmation { confirming.removeValue(forKey: metadata.id) } }
                do {
                    // Only the unlock that asked dismisses the prompt when cancelled; those waiting on it don't.
                    key = try await withTaskCancellationHandler { try await confirmation.value } onCancel: { confirmation.cancel() }
                } catch {
                    // Clearing the session cancels the prompt; report that as for any other unlock it ends.
                    guard generation == sessionGeneration, identityGeneration == identityGenerations[metadata.id, default: 0] else {
                        throw IdentityError.sessionEnded
                    }
                    throw error
                }
            }
        } else {
            key = try await Task.detached(priority: .userInitiated) {
                switch secret.format {
                case .generatedEd25519:
                    return IdentityPrivateKey.ed25519(try Curve25519.Signing.PrivateKey(rawRepresentation: secret.bytes))
                case .importedOpenSSH:
                    return try OpenSSHIdentityParser.parse(stored: secret.bytes, passphrase: passphrase, allowingComposite: composite).key
                case .biometricSigningKey, .secureEnclaveP256:
                    throw IdentityError.malformedKey // Never stored as the primary secret, or handled above.
                }
            }.value
        }
        try Task.checkCancellation()
        guard generation == sessionGeneration, identityGeneration == identityGenerations[metadata.id, default: 0] else {
            throw IdentityError.sessionEnded
        }
        guard String(openSSHPublicKey: key.nioPrivateKey.publicKey) == metadata.publicKey else {
            throw IdentityError.malformedKey
        }
        unlocked[metadata.id] = key
        return key
    }

    public func delete(_ metadata: IdentityMetadata, referencedBy connectionIdentityIDs: Set<UUID>) throws {
        guard !connectionIdentityIDs.contains(metadata.id) else { throw IdentityError.identityInUse }
        // The unlocked copy goes first: a failure must not leave it behind after its identity is gone.
        try biometricStore?.delete(reference: metadata.keychainReference)
        try secretStore.delete(reference: metadata.keychainReference)
        lockIdentity(metadata.id)
    }

    /// Explicit export only. Callers must obtain user confirmation and device authentication.
    /// Encrypted imports leave Keychain in their original encrypted form, never the cached signing
    /// key or biometric copy. Generated keys use the interoperable, unencrypted OpenSSH format.
    public func exportOpenSSH(_ metadata: IdentityMetadata) throws -> Data {
        try Task.checkCancellation()
        let data = try secretStore.load(reference: metadata.keychainReference)
        guard let secret = try? JSONDecoder().decode(StoredSecret.self, from: data), secret.version == 1 else {
            throw IdentityError.malformedKey
        }
        let exported: Data
        switch secret.format {
        case .generatedEd25519:
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret.bytes)
            guard !metadata.requiresPassphrase, metadata.algorithm == "ssh-ed25519",
                  String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: key).publicKey) == metadata.publicKey else {
                throw IdentityError.malformedKey
            }
            exported = key.makeSSHRepresentationData()
        case .importedOpenSSH:
            try OpenSSHIdentityParser.validateExport(secret.bytes, metadata: metadata)
            exported = secret.bytes
        case .biometricSigningKey:
            throw IdentityError.malformedKey
        case .secureEnclaveP256:
            throw IdentityError.notExportable
        }
        try Task.checkCancellation()
        return exported
    }

    /// Whether this identity can be unlocked with Face ID or Touch ID. Never prompts.
    public func hasBiometricUnlock(_ metadata: IdentityMetadata) -> Bool {
        biometricStore?.contains(reference: metadata.keychainReference) ?? false
    }

    /// Keeps this encrypted identity's unlocked key behind the currently enrolled biometrics. It must
    /// already be unlocked with its passphrase in this session; the passphrase itself is never stored.
    public func enableBiometricUnlock(_ metadata: IdentityMetadata) throws {
        guard metadata.requiresPassphrase, !metadata.isHardwareBacked, let key = unlocked[metadata.id] else { throw IdentityError.missingPassphrase }
        // No stored form of a composite key's seeds exists apart from its imported original.
        guard metadata.supportsBiometricUnlock, key.hasStorableRepresentation else {
            throw IdentityError.unsupportedFormat("\(metadata.algorithmName) keys can't be unlocked with Face ID.")
        }
        guard let biometricStore else { throw IdentityError.biometricsUnavailable }
        let secret = StoredSecret(version: 1, format: .biometricSigningKey, bytes: key.rawRepresentation)
        try biometricStore.save(secret.encoded(), reference: metadata.keychainReference)
    }

    public func disableBiometricUnlock(_ metadata: IdentityMetadata) throws {
        try biometricStore?.delete(reference: metadata.keychainReference)
    }

    /// Unlocks with Face ID or Touch ID for this foreground session. Throws `biometricsUnavailable`
    /// when there is no usable copy, and `biometricsDeclined` when authentication is cancelled or fails;
    /// either way the passphrase still unlocks the original.
    public func unlockWithBiometrics(_ metadata: IdentityMetadata, reason: String) async throws -> IdentityPrivateKey {
        if let key = unlocked[metadata.id] { return key }
        guard let biometricStore else { throw IdentityError.biometricsUnavailable }
        let generation = sessionGeneration, identityGeneration = identityGenerations[metadata.id, default: 0]
        unlocking[metadata.id, default: 0] += 1
        defer { finishedUnlocking(metadata.id) }
        let waiterID = UUID()
        let identityID = metadata.id
        let reference = metadata.keychainReference
        let result: Result<Data, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .failure(CancellationError()))
                    return
                }
                registerBiometricWaiter(
                    identityID: identityID,
                    biometricStore: biometricStore,
                    reference: reference,
                    reason: reason,
                    waiterID: waiterID,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { await self.cancelBiometricWaiter(identityID: identityID, waiterID: waiterID) }
        }
        try Task.checkCancellation()
        guard generation == sessionGeneration, identityGeneration == identityGenerations[metadata.id, default: 0] else {
            throw IdentityError.sessionEnded
        }
        let data: Data
        do {
            data = try result.get()
        } catch is CancellationError {
            throw IdentityError.biometricsDeclined
        }
        guard let secret = try? JSONDecoder().decode(StoredSecret.self, from: data), secret.version == 1,
              (secret.format == .biometricSigningKey || secret.format == .generatedEd25519 && metadata.algorithm == "ssh-ed25519"),
              let key = try? IdentityPrivateKey(algorithm: metadata.algorithm, bytes: secret.bytes),
              String(openSSHPublicKey: key.nioPrivateKey.publicKey) == metadata.publicKey else {
            // A copy that does not match this identity is never used.
            try? biometricStore.delete(reference: metadata.keychainReference)
            throw IdentityError.biometricsUnavailable
        }
        unlocked[metadata.id] = key
        return key
    }

    /// Call on disconnect and backgrounding. Passphrases themselves are never retained by this store.
    public func clearSession() {
        sessionGeneration &+= 1
        unlocked.removeAll(keepingCapacity: false)
        for pending in confirming.values { pending.task.cancel() }
        confirming.removeAll()
        let activePrompts = Array(biometricPrompts.values)
        biometricPrompts.removeAll()
        for prompt in activePrompts {
            prompt.task.cancel()
            for continuation in prompt.waiters.values {
                continuation.resume(returning: .failure(IdentityError.sessionEnded))
            }
        }
    }

    /// Locks every unlocked key except those in `retained`, and ends any unlock of one of them that is still
    /// in progress, so it caches nothing and throws `sessionEnded` as it would after `clearSession()`. Unlocks
    /// of retained keys are untouched. For when connections change but the session goes on: the keys still
    /// in use stay unlocked, and one no saved connection or jump host uses any more does not.
    public func clearSession(keeping retained: Set<UUID>) {
        for id in Set(unlocked.keys).union(unlocking.keys) where !retained.contains(id) {
            lockIdentity(id)
        }
    }

    /// Cancelling one unlock must not end the foreground session for other keys.
    public func lockIdentity(_ id: UUID) {
        identityGenerations[id, default: 0] &+= 1
        unlocked.removeValue(forKey: id)
        confirming.removeValue(forKey: id)?.task.cancel()
        if let prompt = biometricPrompts.removeValue(forKey: id) {
            prompt.task.cancel()
            for continuation in prompt.waiters.values {
                continuation.resume(returning: .failure(IdentityError.sessionEnded))
            }
        }
    }

    private func registerBiometricWaiter(identityID: UUID, biometricStore: any BiometricKeyStore, reference: String,
                                         reason: String, waiterID: UUID,
                                         continuation: CheckedContinuation<Result<Data, Error>, Never>) {
        if var existing = biometricPrompts[identityID] {
            existing.waiters[waiterID] = continuation
            biometricPrompts[identityID] = existing
            return
        }
        let promptID = UUID()
        let task = Task {
            let outcome: Result<Data, Error>
            do { outcome = .success(try await biometricStore.load(reference: reference, reason: reason)) }
            catch { outcome = .failure(error) }
            self.finishBiometricPrompt(identityID: identityID, promptID: promptID, outcome: outcome)
        }
        biometricPrompts[identityID] = SharedBiometricPrompt(id: promptID, task: task, waiters: [waiterID: continuation])
    }

    private func finishBiometricPrompt(identityID: UUID, promptID: UUID, outcome: Result<Data, Error>) {
        guard let prompt = biometricPrompts[identityID], prompt.id == promptID else { return }
        biometricPrompts.removeValue(forKey: identityID)
        for continuation in prompt.waiters.values {
            continuation.resume(returning: outcome)
        }
    }

    private func cancelBiometricWaiter(identityID: UUID, waiterID: UUID) {
        guard var prompt = biometricPrompts[identityID],
              let continuation = prompt.waiters.removeValue(forKey: waiterID) else { return }
        if prompt.waiters.isEmpty {
            biometricPrompts.removeValue(forKey: identityID)
            prompt.task.cancel()
        } else {
            biometricPrompts[identityID] = prompt
        }
        continuation.resume(returning: .failure(CancellationError()))
    }

    private func finishedUnlocking(_ id: UUID) {
        if let count = unlocking[id], count > 1 { unlocking[id] = count - 1 } else { unlocking.removeValue(forKey: id) }
    }

    private func makeMetadata(name: String, key: IdentityPrivateKey, requiresPassphrase: Bool) throws -> IdentityMetadata {
        let details = try HostKeyDetails(publicKey: key.nioPrivateKey.publicKey)
        let id = UUID()
        return IdentityMetadata(id: id, name: name, algorithm: details.algorithm, publicKey: details.publicKey,
                                fingerprint: details.fingerprint, requiresPassphrase: requiresPassphrase,
                                keychainReference: id.uuidString)
    }
}

/// Reads a private-key file chosen for import.
public enum PrivateKeyFile {
    /// The text of a regular file up to 256 KiB. The bytes read are wiped; the text is a String, which can't be.
    public static func readText(_ url: URL) throws -> String {
        let limit = 256 * 1024
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) <= limit else { throw IdentityError.malformedKey }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // Room for one extra byte enforces the bound even if the file grows after the size check.
        var length = 0
        let bytes = try SecretMemory.data(count: limit + 1) { buffer in
            while length < buffer.count {
                let count = Darwin.read(handle.fileDescriptor, buffer.baseAddress! + length, buffer.count - length)
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                if count == 0 { break }
                length += count
            }
        }
        guard length <= limit, let text = String(data: bytes.prefix(length), encoding: .utf8) else { throw IdentityError.malformedKey }
        return text
    }
}

/// Reads only the bounded OpenSSH container header to give useful errors and constrain the
/// supported matrix. Citadel performs all private-key parsing, KDF work, and decryption.
enum OpenSSHIdentityParser {
    struct Parsed { let key: IdentityPrivateKey; let encrypted: Bool }

    /// Checks the public envelope without decrypting an imported original for export.
    static func validateExport(_ bytes: Data, metadata: IdentityMetadata) throws {
        let data = try container(stored: bytes)
        var reader = SSHContainerReader(data: data)
        guard try reader.take(15) == Data("openssh-key-v1\0".utf8) else { throw IdentityError.malformedKey }
        let cipher = try reader.string(), kdf = try reader.string(), options = try reader.field()
        guard ["none", "aes128-ctr", "aes256-ctr"].contains(cipher),
              (cipher != "none") == metadata.requiresPassphrase,
              cipher == "none" ? (kdf == "none" && options.isEmpty) : kdf == "bcrypt",
              try reader.integer() == 1 else { throw IdentityError.malformedKey }
        let publicBytes = try reader.field()
        let fields = metadata.publicKey.split(separator: " ")
        guard fields.count == 2, fields[0] == Substring(metadata.algorithm),
              Data(base64Encoded: String(fields[1])) == publicBytes,
              try reader.skipField() > 0, reader.remaining == 0 else { throw IdentityError.malformedKey }
    }

    private static let begin = "-----BEGIN OPENSSH PRIVATE KEY-----", end = "-----END OPENSSH PRIVATE KEY-----"

    /// Decodes a stored key file. For an unencrypted key it is secret, so it is read as bytes: a String can't
    /// be wiped. Only a file with other than ASCII white space around or within it still takes one.
    private static func container(stored bytes: Data) throws -> Data {
        guard bytes.count <= 256 * 1024 else { throw IdentityError.malformedKey }
        let decoded: Data?
        if bytes.allSatisfy({ $0 < 0x80 }) {
            let text = bytes.drop(while: SecretMemory.isWhitespace)
            let length = (text.lastIndex { !SecretMemory.isWhitespace($0) } ?? text.startIndex - 1) + 1 - text.startIndex
            decoded = container(text.prefix(length))
        } else {
            guard let input = String(data: bytes, encoding: .utf8) else { throw IdentityError.malformedKey }
            decoded = container(SecretMemory.trimmed(input))
        }
        guard let decoded else { throw IdentityError.malformedKey }
        return decoded
    }

    private static func container(_ text: Data) -> Data? {
        guard text.starts(with: begin.utf8), text.suffix(end.utf8.count).elementsEqual(end.utf8) else { return nil }
        return SecretMemory.data(base64Encoded: text.dropFirst(begin.utf8.count).dropLast(end.utf8.count))
    }

    private static func container(_ text: Substring) -> Data? {
        guard text.hasPrefix(begin), text.hasSuffix(end) else { return nil }
        return SecretMemory.data(base64Encoded: text.dropFirst(begin.count).dropLast(end.count))
    }

    /// Reads a key file this app has stored. It passed `parse(_:)` when it was imported.
    static func parse(stored bytes: Data, passphrase: String?, allowingComposite: Bool = false) throws -> Parsed {
        try parse(container: container(stored: bytes), passphrase: passphrase, allowingComposite: allowingComposite)
    }

    static func parse(_ input: String, passphrase: String?, allowingComposite: Bool = false) throws -> Parsed {
        guard input.utf8.count <= 256 * 1024 else { throw IdentityError.malformedKey }
        // The text of an unencrypted key is secret, and is read where it is, since a String can't be wiped.
        let text = SecretMemory.trimmed(input)
        if text.hasPrefix("ssh-") || text.hasPrefix("ecdsa-") || text.hasPrefix("sk-") ||
            text.hasPrefix("-----BEGIN PUBLIC KEY-----") || text.hasPrefix("---- BEGIN SSH2 PUBLIC KEY ----") {
            throw IdentityError.publicKeyOnly
        }
        guard text.hasPrefix(begin) else {
            if text.hasPrefix("-----BEGIN") { throw IdentityError.unsupportedFormat("Use an OpenSSH Ed25519, RSA or ECDSA private key.") }
            throw IdentityError.malformedKey
        }
        guard let data = container(text) else { throw IdentityError.malformedKey }
        return try parse(container: data, passphrase: passphrase, allowingComposite: allowingComposite)
    }

    /// `data` is the decoded key file, in memory that is wiped when it is released.
    private static func parse(container data: Data, passphrase: String?, allowingComposite: Bool) throws -> Parsed {
        var reader = SSHContainerReader(data: data)
        guard try reader.take(15) == Data("openssh-key-v1\0".utf8) else { throw IdentityError.malformedKey }
        let cipher = try reader.string()
        let kdf = try reader.string()
        let options = try reader.field()
        guard ["none", "aes128-ctr", "aes256-ctr"].contains(cipher) else {
            throw IdentityError.unsupportedFormat("Supported encryption is AES-128-CTR or AES-256-CTR with 1 to 32 bcrypt rounds.")
        }
        let encrypted = cipher != "none"
        if encrypted {
            guard kdf == "bcrypt" else { throw IdentityError.unsupportedFormat("Only the bcrypt key derivation format is supported.") }
            var kdfReader = SSHContainerReader(data: options)
            let salt = try kdfReader.field()
            let rounds = try kdfReader.integer()
            // The same range as Citadel's parser. OpenSSH 10.6p2 encrypts with 32 rounds by default.
            guard !salt.isEmpty, kdfReader.remaining == 0, (1...32).contains(rounds) else {
                throw IdentityError.unsupportedFormat("Encrypted keys are supported with 1 to 32 bcrypt rounds. Re-encrypt a copy with ssh-keygen -p -a 32 -f <key>, or generate a dedicated app identity instead.")
            }
        } else {
            guard kdf == "none", options.isEmpty else { throw IdentityError.malformedKey }
        }
        guard try reader.integer() == 1 else { throw IdentityError.unsupportedFormat("Only single-key files are supported.") }
        let publicBytes = try reader.field()
        var publicReader = SSHContainerReader(data: publicBytes)
        let algorithm = try publicReader.string()
        if algorithm == CompositeIdentityPolicy.supersededAlgorithm {
            throw IdentityError.unsupportedFormat(CompositeIdentityPolicy.supersededMessage)
        }
        if algorithm == CompositeIdentityPolicy.algorithm {
            guard allowingComposite else { throw IdentityError.unsupportedFormat(CompositeIdentityPolicy.disabledMessage) }
            // One string holding the ML-DSA-44 public key and then the Ed25519 public key, 1,312 + 32 bytes.
            guard try publicReader.field().count == 1344, publicReader.remaining == 0 else { throw IdentityError.malformedKey }
        } else if !["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"].contains(algorithm) {
            throw IdentityError.unsupportedFormat("Supported identities are Ed25519, RSA (2048–8192 bits) and ECDSA (P-256, P-384 or P-521).")
        }
        let privateByteCount = try reader.skipField()
        guard privateByteCount > 0, reader.remaining == 0, privateByteCount % (encrypted ? 16 : 8) == 0 else {
            throw IdentityError.malformedKey
        }
        if encrypted && (passphrase == nil || passphrase?.isEmpty == true) { throw IdentityError.missingPassphrase }
        let key: IdentityPrivateKey
        let decryptionKey = encrypted ? passphrase.map { SecretMemory.data(copying: $0.utf8) } : nil
        do {
            switch algorithm {
            case "ssh-ed25519": key = .ed25519(try .init(openSSHContainer: data, decryptionKey: decryptionKey))
            case "ssh-rsa": key = .rsa(try .init(openSSHContainer: data, decryptionKey: decryptionKey))
            case "ecdsa-sha2-nistp256": key = .p256(try .init(openSSHContainer: data, decryptionKey: decryptionKey))
            case "ecdsa-sha2-nistp384": key = .p384(try .init(openSSHContainer: data, decryptionKey: decryptionKey))
            case "ecdsa-sha2-nistp521": key = .p521(try .init(openSSHContainer: data, decryptionKey: decryptionKey))
            case CompositeIdentityPolicy.algorithm where allowingComposite:
                key = .mldsa44Ed25519(try .init(openSSHContainer: data, decryptionKey: decryptionKey))
            default: throw IdentityError.malformedKey
            }
        } catch {
            throw encrypted ? IdentityError.decryptionFailed : IdentityError.malformedKey
        }
        guard String(openSSHPublicKey: key.nioPrivateKey.publicKey) == algorithm + " " + publicBytes.base64EncodedString() else { throw IdentityError.malformedKey }
        return Parsed(key: key, encrypted: encrypted)
    }
}

private struct SSHContainerReader {
    let data: Data
    private var offset = 0
    init(data: Data) { self.data = data }
    var remaining: Int { data.count - offset }
    mutating func take(_ length: Int) throws -> Data {
        guard length >= 0, length <= remaining else { throw IdentityError.malformedKey }
        defer { offset += length }
        let start = data.startIndex + offset
        return data.subdata(in: start..<(start + length))
    }
    mutating func integer() throws -> UInt32 {
        try take(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
    mutating func field() throws -> Data { try take(Int(integer())) }
    /// Passes over a field without copying it, and returns its length.
    mutating func skipField() throws -> Int {
        let length = try Int(integer())
        guard length <= remaining else { throw IdentityError.malformedKey }
        offset += length
        return length
    }
    mutating func string() throws -> String {
        guard let value = String(data: try field(), encoding: .utf8) else { throw IdentityError.malformedKey }
        return value
    }
}
