import CCryptoBoringSSL
import Foundation

/// RemoteFiles: a thin adapter over the ML-DSA-44 (FIPS 204) that Swift Crypto's BoringSSL carries.
/// Swift Crypto's own API covers ML-DSA-65 and ML-DSA-87 only, so this calls the C interface in
/// `CCryptoBoringSSL_mldsa.h` directly, as the rest of Citadel calls BoringSSL. Nothing here
/// implements the algorithm: key expansion, randomised signing (with BoringSSL's own randomness)
/// and verification are the provider's. See `UPSTREAM.md` for its provenance and review status.
enum MLDSA44 {
    static let seedByteCount = Int(MLDSA_SEED_BYTES)
    static let publicKeyByteCount = Int(MLDSA44_PUBLIC_KEY_BYTES)
    static let signatureByteCount = Int(MLDSA44_SIGNATURE_BYTES)
    /// FIPS 204 limits a context string to 255 bytes.
    static let maximumContextByteCount = 255

    enum Failure: Error, Equatable {
        case invalidSeed, invalidPublicKey, invalidContext, providerFailure
    }

    /// An expanded private key. The only copy lives in one heap allocation that is wiped when the
    /// last reference goes; the provider says its layout must never leave the address space.
    final class PrivateKey: @unchecked Sendable {
        private let key: UnsafeMutablePointer<MLDSA44_private_key>
        let publicKey: PublicKey

        /// Expands the 32-byte FIPS 204 seed (ξ of ML-DSA.KeyGen_internal), the form OpenSSH stores.
        init(seed: UnsafeRawBufferPointer) throws {
            guard seed.count == MLDSA44.seedByteCount, let bytes = seed.baseAddress else { throw Failure.invalidSeed }
            let key = UnsafeMutablePointer<MLDSA44_private_key>.allocate(capacity: 1)
            key.initialize(to: MLDSA44_private_key())
            do {
                guard CCryptoBoringSSL_MLDSA44_private_key_from_seed(
                    key, bytes.assumingMemoryBound(to: UInt8.self), seed.count) == 1 else { throw Failure.invalidSeed }
                publicKey = try PublicKey(derivedFrom: key)
            } catch {
                Self.destroy(key)
                throw error
            }
            self.key = key
        }

        deinit { Self.destroy(key) }

        private static func destroy(_ key: UnsafeMutablePointer<MLDSA44_private_key>) {
            CCryptoBoringSSL_OPENSSL_cleanse(key, MemoryLayout<MLDSA44_private_key>.size)
            key.deinitialize(count: 1)
            key.deallocate()
        }

        /// A randomised ("hedged") pure ML-DSA-44 signature over `message` with `context`.
        func signature(for message: UnsafeRawBufferPointer, context: UnsafeRawBufferPointer) throws -> Data {
            guard context.count <= MLDSA44.maximumContextByteCount else { throw Failure.invalidContext }
            var signature = Data(count: MLDSA44.signatureByteCount)
            let signed = signature.withUnsafeMutableBytes { out in
                CCryptoBoringSSL_MLDSA44_sign(
                    out.bindMemory(to: UInt8.self).baseAddress, key,
                    message.bindMemory(to: UInt8.self).baseAddress, message.count,
                    context.bindMemory(to: UInt8.self).baseAddress, context.count)
            }
            guard signed == 1 else { throw Failure.providerFailure }
            return signature
        }
    }

    /// A public key in its FIPS 204 encoding (1,312 bytes), validated by the provider's parser.
    struct PublicKey: Sendable, Hashable {
        let rawRepresentation: Data

        init<Bytes: ContiguousBytes>(rawRepresentation bytes: Bytes) throws {
            let data = bytes.withUnsafeBytes { Data($0) }
            var parsed = MLDSA44_public_key()
            guard Self.parse(data, into: &parsed) else { throw Failure.invalidPublicKey }
            rawRepresentation = data
        }

        fileprivate init(derivedFrom key: UnsafePointer<MLDSA44_private_key>) throws {
            var parsed = MLDSA44_public_key()
            guard CCryptoBoringSSL_MLDSA44_public_from_private(&parsed, key) == 1 else { throw Failure.providerFailure }
            var encoded = Data(count: MLDSA44.publicKeyByteCount)
            let written: Int = encoded.withUnsafeMutableBytes { out in
                var writer = CBB()
                guard CCryptoBoringSSL_CBB_init_fixed(&writer, out.bindMemory(to: UInt8.self).baseAddress, out.count) == 1,
                      CCryptoBoringSSL_MLDSA44_marshal_public_key(&writer, &parsed) == 1 else { return -1 }
                return CCryptoBoringSSL_CBB_len(&writer)
            }
            guard written == MLDSA44.publicKeyByteCount else { throw Failure.providerFailure }
            rawRepresentation = encoded
        }

        /// True only for a well-formed 2,420-byte signature over exactly this message and context.
        func isValidSignature(_ signature: UnsafeRawBufferPointer, for message: UnsafeRawBufferPointer,
                              context: UnsafeRawBufferPointer) -> Bool {
            guard signature.count == MLDSA44.signatureByteCount, context.count <= MLDSA44.maximumContextByteCount else { return false }
            var parsed = MLDSA44_public_key()
            guard Self.parse(rawRepresentation, into: &parsed) else { return false }
            return CCryptoBoringSSL_MLDSA44_verify(
                &parsed, signature.bindMemory(to: UInt8.self).baseAddress, signature.count,
                message.bindMemory(to: UInt8.self).baseAddress, message.count,
                context.bindMemory(to: UInt8.self).baseAddress, context.count) == 1
        }

        /// The provider's parser checks the length and consumes every byte or fails.
        private static func parse(_ encoded: Data, into key: inout MLDSA44_public_key) -> Bool {
            guard encoded.count == MLDSA44.publicKeyByteCount else { return false }
            return encoded.withUnsafeBytes { bytes in
                var reader = CBS()
                CCryptoBoringSSL_CBS_init(&reader, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
                return CCryptoBoringSSL_MLDSA44_parse_public_key(&key, &reader) == 1 && CCryptoBoringSSL_CBS_len(&reader) == 0
            }
        }
    }
}
