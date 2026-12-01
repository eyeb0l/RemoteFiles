//===----------------------------------------------------------------------===//
//
// Local addition to the vendored SwiftNIO SSH. See UPSTREAM.md.
//
//===----------------------------------------------------------------------===//

import Crypto
import Foundation
#if canImport(Darwin)
import CNIOSSHSntrup761
import Darwin
#endif

/// `mlkem768x25519-sha256`: ML-KEM-768 (FIPS 203) from CryptoKit. OpenSSH has preferred it since 10.0.
@available(macOS 26.0, iOS 26.0, watchOS 26.0, tvOS 26.0, macCatalyst 26.0, visionOS 26.0, *)
enum MLKEM768X25519KEM: HybridKEM {
    typealias Hasher = SHA256

    static var keyExchangeAlgorithmNames: [Substring] { ["mlkem768x25519-sha256"] }
    static var publicKeyLength: Int { 1184 }
    static var ciphertextLength: Int { 1088 }

    static func generateDecapsulationKey() -> (key: MLKEM768.PrivateKey, publicKey: [UInt8]) {
        // Generation fails only if the system random number generator does. The protocol's initialiser
        // cannot throw, and continuing without a post-quantum key would silently weaken the exchange.
        let key = try! MLKEM768.PrivateKey.generate()
        return (key, Array(key.publicKey.rawRepresentation))
    }

    static func encapsulate(to publicKey: [UInt8]) throws -> (sharedSecret: SymmetricKey, ciphertext: [UInt8]) {
        let result = try MLKEM768.PublicKey(rawRepresentation: publicKey).encapsulate()
        return (result.sharedSecret, Array(result.encapsulated))
    }

    static func decapsulate(_ ciphertext: [UInt8], with key: MLKEM768.PrivateKey) throws -> SymmetricKey {
        try key.decapsulate(ciphertext)
    }
}

#if canImport(Darwin)
/// `sntrup761x25519-sha512`, named `sntrup761x25519-sha512@openssh.com` before OpenSSH 9.9:
/// Streamlined NTRU Prime 761, which OpenSSH has offered since 8.5 and preferred from 9.0 to 9.9.
/// It rests on a different lattice problem from ML-KEM's, so it is the alternative if either weakens.
/// The implementation is OpenSSH's copy of SUPERCOP's, in the `CNIOSSHSntrup761` target.
enum SNTRUP761X25519KEM: HybridKEM {
    typealias Hasher = SHA512

    static var keyExchangeAlgorithmNames: [Substring] { ["sntrup761x25519-sha512", "sntrup761x25519-sha512@openssh.com"] }
    static var publicKeyLength: Int { Int(crypto_kem_sntrup761_PUBLICKEYBYTES) }
    static var ciphertextLength: Int { Int(crypto_kem_sntrup761_CIPHERTEXTBYTES) }
    private static var secretKeyLength: Int { Int(crypto_kem_sntrup761_SECRETKEYBYTES) }
    private static var sharedSecretLength: Int { Int(crypto_kem_sntrup761_BYTES) }

    /// The secret key is held in a `SymmetricKey`, whose storage is zeroed when released.
    static func generateDecapsulationKey() -> (key: SymmetricKey, publicKey: [UInt8]) {
        var publicKey = [UInt8](repeating: 0, count: publicKeyLength)
        var secretKey = [UInt8](repeating: 0, count: secretKeyLength)
        defer { wipe(&secretKey) }
        _ = nio_ssh_sntrup761_keypair(&publicKey, &secretKey)
        return (SymmetricKey(data: secretKey), publicKey)
    }

    static func encapsulate(to publicKey: [UInt8]) throws -> (sharedSecret: SymmetricKey, ciphertext: [UInt8]) {
        precondition(publicKey.count == publicKeyLength)
        var ciphertext = [UInt8](repeating: 0, count: ciphertextLength)
        var secret = [UInt8](repeating: 0, count: sharedSecretLength)
        defer { wipe(&secret) }
        _ = nio_ssh_sntrup761_enc(&ciphertext, &secret, publicKey)
        return (SymmetricKey(data: secret), ciphertext)
    }

    static func decapsulate(_ ciphertext: [UInt8], with key: SymmetricKey) throws -> SymmetricKey {
        precondition(ciphertext.count == ciphertextLength)
        var secret = [UInt8](repeating: 0, count: sharedSecretLength)
        defer { wipe(&secret) }
        key.withUnsafeBytes { secretKey in
            _ = nio_ssh_sntrup761_dec(&secret, ciphertext, secretKey.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        return SymmetricKey(data: secret)
    }

    private static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
    }
}
#endif
