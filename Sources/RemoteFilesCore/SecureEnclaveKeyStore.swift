import Foundation
import Security
import LocalAuthentication
import Crypto
import NIOSSH

/// Creates and opens P-256 signing keys held in the Secure Enclave. Injectable for tests, since the
/// Simulator and the CI machines have no Secure Enclave. The app uses `CryptoKitSecureEnclaveKeyStore`.
public protocol SecureEnclaveKeyStore: Sendable {
    var isAvailable: Bool { get }
    /// Creates a key. The handle is an opaque, encrypted reference that only this device's Secure Enclave
    /// can use; the private key itself never leaves it. Never prompts.
    func generate(requiringUserPresence: Bool) throws -> (handle: Data, publicKey: NIOSSHPublicKey)
    /// A key ready to sign. When the key requires user presence, asks for Face ID, Touch ID or the device
    /// passcode with `reason` first, so that signing, which happens on a network thread, never prompts.
    /// Cancelling the task dismisses the prompt and throws `CancellationError`.
    func signingKey(handle: Data, requiringUserPresence: Bool, reason: String) async throws -> IdentityPrivateKey
}

public struct CryptoKitSecureEnclaveKeyStore: SecureEnclaveKeyStore {
    /// A `kSecAttrAccessible` value, kept as a `String` because `CFString` isn't `Sendable`.
    private let accessibility: String

    /// `accessibility` is the key's data protection class. The app keeps the default, as for its other keys:
    /// usable only while the device is unlocked, and never migrated to another device.
    public init(accessibility: CFString = kSecAttrAccessibleWhenUnlockedThisDeviceOnly) {
        self.accessibility = accessibility as String
    }

    public var isAvailable: Bool { SecureEnclave.isAvailable }

    private func accessControl(requiringUserPresence: Bool) throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        let flags: SecAccessControlCreateFlags = requiringUserPresence ? [.privateKeyUsage, .userPresence] : [.privateKeyUsage]
        guard let access = SecAccessControlCreateWithFlags(nil, accessibility as CFString, flags, &error) else {
            throw IdentityError.secureEnclaveUnavailable
        }
        return access
    }

    public func generate(requiringUserPresence: Bool) throws -> (handle: Data, publicKey: NIOSSHPublicKey) {
        guard isAvailable else { throw IdentityError.secureEnclaveUnavailable }
        // User presence needs a passcode to fall back on; without one the key could never be used.
        if requiringUserPresence, !LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) {
            throw IdentityError.hardwareKeyNeedsPasscode
        }
        let key: SecureEnclave.P256.Signing.PrivateKey
        do { key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: accessControl(requiringUserPresence: requiringUserPresence)) }
        catch { throw IdentityError.secureEnclaveUnavailable }
        return (key.dataRepresentation, NIOSSHPrivateKey(secureEnclaveP256Key: key).publicKey)
    }

    public func signingKey(handle: Data, requiringUserPresence: Bool, reason: String) async throws -> IdentityPrivateKey {
        try Task.checkCancellation()
        guard isAvailable else { throw IdentityError.hardwareKeyUnavailable }
        var context: LAContext?
        if requiringUserPresence {
            let evaluated = LAContext()
            do {
                // Cancelling the task does not stop the prompt; invalidating its context does.
                _ = try await withTaskCancellationHandler {
                    try await evaluated.evaluateAccessControl(try accessControl(requiringUserPresence: true),
                                                              operation: .useKeySign, localizedReason: reason)
                } onCancel: { evaluated.invalidate() }
            } catch let error as LAError {
                try Task.checkCancellation()
                throw error.code == .passcodeNotSet ? IdentityError.hardwareKeyNeedsPasscode : IdentityError.hardwareKeyDeclined
            }
            try Task.checkCancellation()
            context = evaluated
        }
        do {
            // With an evaluated context, signing uses it instead of asking again.
            return .secureEnclaveP256(try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: handle, authenticationContext: context))
        } catch {
            // A handle from another device, or from before this one was erased, can't be opened.
            throw IdentityError.hardwareKeyUnavailable
        }
    }
}
