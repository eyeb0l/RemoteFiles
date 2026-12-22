import Foundation
import Crypto
import Citadel
import NIOSSH

/// Unlocked, foreground-only signing material. The encrypted imported original remains in Keychain.
public enum IdentityPrivateKey: Sendable {
    case ed25519(Curve25519.Signing.PrivateKey)
    case rsa(RSASHA2PrivateKey)
    case p256(P256.Signing.PrivateKey)
    case p384(P384.Signing.PrivateKey)
    case p521(P521.Signing.PrivateKey)
    /// Held in the Secure Enclave, which signs; the private key never leaves it.
    case secureEnclaveP256(SecureEnclave.P256.Signing.PrivateKey)
    /// OpenSSH 10.6 `ssh-mldsa44-ed25519`. Import-only and not offered in the app: see `CompositeIdentityPolicy`.
    case mldsa44Ed25519(MLDSA44Ed25519PrivateKey)

    public var nioPrivateKey: NIOSSHPrivateKey {
        switch self {
        case .ed25519(let key): return .init(ed25519Key: key)
        case .rsa(let key): return .init(custom: key)
        case .p256(let key): return .init(p256Key: key)
        case .p384(let key): return .init(p384Key: key)
        case .p521(let key): return .init(p521Key: key)
        case .secureEnclaveP256(let key): return .init(secureEnclaveP256Key: key)
        // A custom NIOSSH key, used directly. It is never registered with `NIOSSHAlgorithms`: that list
        // also feeds the host-key algorithms the client proposes, which a user identity must not change.
        case .mldsa44Ed25519(let key): return .init(custom: key)
        }
    }

    /// Whether `rawRepresentation` can stand in for this key in a second protected store, as a Face ID
    /// copy does. A composite identity is unlocked only from its imported original.
    var hasStorableRepresentation: Bool {
        if case .mldsa44Ed25519 = self { return false }
        return true
    }

    /// This representation belongs only in a protected secret store, never in metadata or logs. For a
    /// Secure Enclave key it is the device-bound handle, which `init(algorithm:bytes:)` does not accept.
    /// A composite identity has none and gives no bytes: check `hasStorableRepresentation` first.
    public var rawRepresentation: Data {
        switch self {
        case .ed25519(let key): return key.rawRepresentation
        case .rsa(let key): return key.derRepresentation
        case .p256(let key): return key.rawRepresentation
        case .p384(let key): return key.rawRepresentation
        case .p521(let key): return key.rawRepresentation
        case .secureEnclaveP256(let key): return key.dataRepresentation
        case .mldsa44Ed25519: return Data()
        }
    }

    init(algorithm: String, bytes: Data) throws {
        switch algorithm {
        case "ssh-ed25519": self = .ed25519(try .init(rawRepresentation: bytes))
        case "ssh-rsa": self = .rsa(try .init(derRepresentation: bytes))
        case "ecdsa-sha2-nistp256": self = .p256(try .init(rawRepresentation: bytes))
        case "ecdsa-sha2-nistp384": self = .p384(try .init(rawRepresentation: bytes))
        case "ecdsa-sha2-nistp521": self = .p521(try .init(rawRepresentation: bytes))
        default: throw IdentityError.malformedKey
        }
    }

    func authentication(username: String) -> SSHAuthenticationMethod {
        switch self {
        case .ed25519(let key): return .ed25519(username: username, privateKey: key)
        case .rsa(let key): return .rsaSHA2(username: username, privateKey: key)
        case .p256(let key): return .p256(username: username, privateKey: key)
        case .p384(let key): return .p384(username: username, privateKey: key)
        case .p521(let key): return .p521(username: username, privateKey: key)
        // One offer of this exact key under its own algorithm name. A refusal ends authentication:
        // neither component, another key nor a password is offered in its place.
        case .secureEnclaveP256, .mldsa44Ed25519: return .privateKey(username: username, privateKey: nioPrivateKey)
        }
    }
}

public extension IdentityMetadata {
    /// Created in this device's Secure Enclave: it can't be exported, and works only here.
    var isHardwareBacked: Bool { secureEnclave != nil }

    /// Unlocking needs the user: a passphrase, or Face ID or the passcode for a Secure Enclave key that
    /// requires it. Such keys lock with the session and aren't unlocked again without asking.
    var needsInteractiveUnlock: Bool { requiresPassphrase || secureEnclave?.requiresUserPresence == true }

    /// Where the private key is kept, for lists.
    var protectionSummary: String {
        if isHardwareBacked { return "Secure Enclave" }
        return requiresPassphrase ? "Passphrase protected" : "Device Keychain"
    }

    /// Whether an unlocked copy can be kept behind Face ID or Touch ID.
    var supportsBiometricUnlock: Bool {
        requiresPassphrase && !isHardwareBacked && algorithm != CompositeIdentityPolicy.algorithm
    }

    /// Whether the app can add this public key to a server account itself. It cannot for a composite key.
    var supportsPublicKeyInstallation: Bool { algorithm != CompositeIdentityPolicy.algorithm }

    /// OpenSSH's own default file name for this kind of key.
    var exportFilename: String {
        switch algorithm {
        case "ssh-ed25519": return "id_ed25519"
        case "ssh-rsa": return "id_rsa"
        case CompositeIdentityPolicy.algorithm: return "id_mldsa44_ed25519"
        default: return "id_ecdsa"
        }
    }

    var algorithmName: String {
        switch algorithm {
        case "ssh-ed25519": return "Ed25519"
        case "ssh-rsa": return "RSA"
        case "ecdsa-sha2-nistp256": return "ECDSA P-256"
        case "ecdsa-sha2-nistp384": return "ECDSA P-384"
        case "ecdsa-sha2-nistp521": return "ECDSA P-521"
        case CompositeIdentityPolicy.algorithm: return "ML-DSA-44 + Ed25519"
        default: return algorithm
        }
    }
}

/// The hybrid post-quantum `ssh-mldsa44-ed25519` user identity of OpenSSH 10.6
/// (draft-ietf-sshm-composite-sigs-01). A prototype pending security review: the code is built and
/// linked, but no identity store the app creates accepts such a key. See `docs/KEY_SUPPORT.md`.
enum CompositeIdentityPolicy {
    static let algorithm = "ssh-mldsa44-ed25519"
    /// OpenSSH 10.4 and 10.5 wrote an experimental key under this name. It is a different key type to
    /// a server and is never read as, or relabelled to, the current one.
    static let supersededAlgorithm = "ssh-mldsa44-ed25519@openssh.com"
    static let supersededMessage = "This ML-DSA-44 + Ed25519 key was made by OpenSSH 10.4 or 10.5, whose experimental "
        + "format OpenSSH 10.6 replaced. Generate a new key with OpenSSH 10.6 or later (ssh-keygen -t mldsa44-ed25519) "
        + "and authorise its public key instead."
    static let disabledMessage = "ML-DSA-44 + Ed25519 keys are not supported in this version. "
        + "Use an Ed25519, RSA or ECDSA key, or generate a dedicated app identity."
}
