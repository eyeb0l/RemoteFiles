import CCryptoBoringSSL
import Foundation
import NIO
import Crypto
import CCitadelBcrypt
import NIOSSH

// Noteable links:
// https://dnaeon.github.io/openssh-private-key-binary-format/

internal protocol ByteBufferConvertible {
    static func read(consuming buffer: inout ByteBuffer) throws -> Self
    func write(to buffer: inout ByteBuffer) -> Int
}

protocol OpenSSHPrivateKey: ByteBufferConvertible {
    static var privateKeyPrefix: String { get }
    static var publicKeyPrefix: String { get }
    static var keyType: OpenSSH.KeyType { get }
    
    associatedtype PublicKey: ByteBufferConvertible
}


extension Curve25519.Signing.PrivateKey: ByteBufferConvertible {
    static func read(consuming buffer: inout ByteBuffer) throws -> Self {
        guard let publicKey = buffer.readSSHBuffer() else {
            throw InvalidOpenSSHKey.missingPublicKeyBuffer
        }
        
        guard var privateKey = buffer.readSSHBuffer() else {
            throw InvalidOpenSSHKey.missingPrivateKeyBuffer
        }
        
        guard
            let seed = privateKey.readSlice(length: 32),
            let publicKeyBytes = privateKey.readSlice(length: privateKey.readableBytes)
        else {
            throw InvalidOpenSSHKey.missingPublicKeyInPrivateKey
        }
        
        guard publicKeyBytes == publicKey else {
            throw InvalidOpenSSHKey.invalidPublicKeyInPrivateKey
        }
        
        // RemoteFiles: read in place, so the seed is not copied out of the private section.
        return try seed.withUnsafeReadableBytes { try Self.init(rawRepresentation: $0) }
    }
    
    @discardableResult
    func write(to buffer: inout ByteBuffer) -> Int {
        let n = buffer.writeSSHString(publicKey.rawRepresentation)
        return n + buffer.writeCompositeSSHString { buffer in
            let n = buffer.writeData(self.rawRepresentation)
            return n + buffer.writeData(self.publicKey.rawRepresentation)
        }
    }
    
    /// Creates a new OpenSSH formatted private key
    public func makeSSHRepresentation(comment: String = "") -> String {
        String(decoding: makeSSHRepresentationData(comment: comment), as: UTF8.self)
    }

    /// RemoteFiles: the same file as bytes that are wiped when released. A `String` can't be.
    public func makeSSHRepresentationData(comment: String = "") -> Data {
        OpenSSH.unencryptedFile(algorithm: "ssh-ed25519", comment: comment) { buffer in
            buffer.writeSSHString(publicKey.rawRepresentation)
        } writePrivate: { buffer in
            write(to: &buffer)
        }
    }
}

private extension OpenSSH {
    static func unencryptedFile(algorithm: String, comment: String = "",
                                writePublic: (inout ByteBuffer) -> Void,
                                writePrivate: (inout ByteBuffer) -> Void) -> Data {
        let allocator = ByteBufferAllocator()
        
        // Room for everything from the start: growing would free the smaller allocation unwiped.
        var buffer = allocator.buffer(capacity: Int(UInt16.max) + comment.utf8.count)
        defer { buffer.wipeStorage() }
        
        buffer.writeString("openssh-key-v1")
        buffer.writeInteger(0x00 as UInt8)
        
        buffer.writeSSHString("none") // cipher
        buffer.writeSSHString("none") // kdf
        buffer.writeSSHString([UInt8]()) // kdf options
        
        buffer.writeInteger(1 as UInt32)
        
        var publicKeyBuffer = allocator.buffer(capacity: Int(UInt8.max))
        publicKeyBuffer.writeSSHString(algorithm)
        writePublic(&publicKeyBuffer)
        buffer.writeSSHString(&publicKeyBuffer)
        
        var privateKeyBuffer = allocator.buffer(capacity: 8192 + comment.utf8.count)
        defer { privateKeyBuffer.wipeStorage() }
        
        // checksum
        let checksum = UInt32.random(in: .min ... .max)
        privateKeyBuffer.writeInteger(checksum)
        privateKeyBuffer.writeInteger(checksum)
        
        privateKeyBuffer.writeSSHString(algorithm)
        writePrivate(&privateKeyBuffer)
        privateKeyBuffer.writeSSHString(comment) // comment
        let neededBytes = UInt8(OpenSSH.Cipher.none.blockSize - (privateKeyBuffer.writerIndex % OpenSSH.Cipher.none.blockSize))
        if neededBytes > 0 {
            for i in 1...neededBytes {
                privateKeyBuffer.writeInteger(i)
            }
        }
        buffer.writeSSHString(&privateKeyBuffer)
        
        let begin = "-----BEGIN OPENSSH PRIVATE KEY-----\n".utf8
        let end = "\n-----END OPENSSH PRIVATE KEY-----\n".utf8
        let bodyEnd = begin.count + (buffer.readableBytes + 2) / 3 * 4
        return SecretMemory.data(count: bodyEnd + end.count) { file in
            file.copyBytes(from: begin)
            buffer.withUnsafeReadableBytes { container in
                // Also writes a NUL after the base64, which `end` replaces.
                _ = CCryptoBoringSSL_EVP_EncodeBlock(
                    file.baseAddress!.assumingMemoryBound(to: UInt8.self) + begin.count,
                    container.bindMemory(to: UInt8.self).baseAddress!,
                    container.count
                )
            }
            UnsafeMutableRawBufferPointer(rebasing: file[bodyEnd...]).copyBytes(from: end)
        }
    }
}

extension ByteBuffer {
    mutating func decryptAES(
        cipher: OpaquePointer,
        key: UnsafeRawBufferPointer,
        iv: UnsafeRawBufferPointer
    ) throws {
        guard self.readableBytes % 16 == 0 else {
            throw InvalidOpenSSHKey.invalidPadding
        }
        
        let context = CCryptoBoringSSL_EVP_CIPHER_CTX_new()
        defer { CCryptoBoringSSL_EVP_CIPHER_CTX_free(context) }
        
        guard CCryptoBoringSSL_EVP_CipherInit(
            context,
            cipher,
            key.bindMemory(to: UInt8.self).baseAddress,
            iv.bindMemory(to: UInt8.self).baseAddress,
            0
        ) == 1 else {
            throw OpenSSH.KeyError.cryptoError
        }
        
        // RemoteFiles: in place, which CTR mode allows, so no plaintext block is left on the stack.
        try self.withUnsafeMutableReadableBytes { buffer in
            let bytes = buffer.bindMemory(to: UInt8.self).baseAddress
            guard buffer.isEmpty || CCryptoBoringSSL_EVP_Cipher(context, bytes, bytes, buffer.count) == 1 else {
                throw CitadelError.cryptographicError
            }
        }
    }
}

enum OpenSSH {
    enum KeyError: Error {
        case missingDecryptionKey, cryptoError
    }
    
    enum Cipher: String {
        case none
        case aes128ctr = "aes128-ctr"
        case aes256ctr = "aes256-ctr"
        
        var keyLength: Int {
            switch self {
            case .none:
                return 0
            case .aes128ctr:
                return 16
            case .aes256ctr:
                return 32
            }
        }
        
        var ivLength: Int {
            switch self {
            case .none:
                return 0
            case .aes128ctr, .aes256ctr:
                return 16
            }
        }
        
        var blockSize: Int {
            switch self {
            case .none:
                return 8
            case .aes128ctr, .aes256ctr:
                return 16
            }
        }
        
        func decryptBuffer(
            _ buffer: inout ByteBuffer,
            key: UnsafeRawBufferPointer,
            iv: UnsafeRawBufferPointer
        ) throws {
            switch self {
            case .none:
                ()
            case .aes128ctr:
                try buffer.decryptAES(cipher: CCryptoBoringSSL_EVP_aes_128_ctr(), key: key, iv: iv)
            case .aes256ctr:
                try buffer.decryptAES(cipher: CCryptoBoringSSL_EVP_aes_256_ctr(), key: key, iv: iv)
            }
        }
    }
    
    enum KDF {
        enum KDFType: String {
            case none, bcrypt
        }
        
        case none
        case bcrypt(salt: ByteBuffer, iterations: UInt32)
        
        func withKeyAndIV<T>(
            cipher: Cipher,
            basedOnDecryptionKey decryptionKey: Data?,
            perform: (_ key: UnsafeRawBufferPointer, _ iv: UnsafeRawBufferPointer) throws -> T
        ) throws -> T {
            switch self {
            case .none:
                // RemoteFiles: a cipher needs a key, and no derivation gives none. Handing AES the
                // empty arrays made BoringSSL read its key and IV from past their ends.
                guard cipher.keyLength == 0 else { throw KeyError.missingDecryptionKey }
                return try perform(UnsafeRawBufferPointer(start: nil, count: 0), UnsafeRawBufferPointer(start: nil, count: 0))
            case .bcrypt(var salt, let iterations):
                // RemoteFiles: empty data has no base address, which is force-unwrapped below.
                guard let decryptionKey = decryptionKey, !decryptionKey.isEmpty else {
                    throw KeyError.missingDecryptionKey
                }
                
                guard _SHA512.didInit else {
                    fatalError("Internal library error")
                }
                
                return try decryptionKey.withUnsafeBytes { decryptionKey in
                    let salt = salt.readBytes(length: salt.readableBytes)!
                    // RemoteFiles: the key and IV exist only here, and are wiped when this returns or throws.
                    let derived = try SecretMemory.data(count: cipher.keyLength + cipher.ivLength) { key in
                        guard citadel_bcrypt_pbkdf(
                            decryptionKey.bindMemory(to: UInt8.self).baseAddress!,
                            decryptionKey.count,
                            salt,
                            salt.count,
                            key.bindMemory(to: UInt8.self).baseAddress,
                            key.count,
                            iterations
                        ) == 0 else {
                            throw KeyError.cryptoError
                        }
                    }
                    
                    return try derived.withUnsafeBytes { derived in
                        try perform(UnsafeRawBufferPointer(rebasing: derived[..<cipher.keyLength]),
                                    UnsafeRawBufferPointer(rebasing: derived[cipher.keyLength...]))
                    }
                }
            }
        }
    }
    
    enum KeyType: String {
        case sshRSA = "ssh-rsa"
        case sshED25519 = "ssh-ed25519"
        case ecdsaP256 = "ecdsa-sha2-nistp256"
        case ecdsaP384 = "ecdsa-sha2-nistp384"
        case ecdsaP521 = "ecdsa-sha2-nistp521"
    }
    
    struct PrivateKey<SSHKey: OpenSSHPrivateKey> {
        let cipher: Cipher
        let kdf: KDF
        let numberOfKeys: Int
        let publicKey: SSHKey.PublicKey
        let privateKey: SSHKey
        
        var keyType: KeyType {
            SSHKey.keyType
        }
    }
}

extension OpenSSH.PrivateKey {
    init(string key: String, decryptionKey: Data? = nil) throws {
        // RemoteFiles: the text of an unencrypted key is itself secret, and a String can't be wiped. It is
        // read where it is, and white space is skipped here so that callers need no tidied copy.
        let text = SecretMemory.trimmed(key)
        let begin = "-----BEGIN OPENSSH PRIVATE KEY-----", end = "-----END OPENSSH PRIVATE KEY-----"
        
        guard text.hasPrefix(begin), text.hasSuffix(end) else {
            throw InvalidOpenSSHKey.invalidOpenSSHBoundary
        }
        
        guard let data = SecretMemory.data(base64Encoded: text.dropFirst(begin.count).dropLast(end.count)) else {
            throw InvalidOpenSSHKey.invalidBase64Payload
        }
        try self.init(container: data, decryptionKey: decryptionKey)
    }

    /// RemoteFiles: `container` is a key file without its armour, which the caller wipes.
    init(container: Data, decryptionKey: Data? = nil) throws {
        var buffer = ByteBuffer(data: container)
        // Every way out of this initialiser, thrown errors included. Slices read from it share its storage.
        defer { buffer.wipeStorage() }
        
        guard
            buffer.readString(length: "openssh-key-v1".utf8.count) == "openssh-key-v1",
            buffer.readInteger(as: UInt8.self) == 0x00
        else {
            throw InvalidOpenSSHKey.invalidOpenSSHPrefix
        }
            
        let cipher = try OpenSSH.Cipher(consuming: &buffer)
        self.cipher = cipher
        let kdf = try OpenSSH.KDF(consuming: &buffer)
        self.kdf = kdf
        
        guard
            let numberOfKeys = buffer.readInteger(as: UInt32.self),
            numberOfKeys == 1 // # of keys always one
        else {
            throw InvalidOpenSSHKey.unsupportedFeature(.multipleKeys)
        }
        
        self.numberOfKeys = Int(numberOfKeys)
        
        guard var publicKeyBuffer = buffer.readSSHBuffer() else {
            throw InvalidOpenSSHKey.missingPublicKeyBuffer
        }
        
        let publicKeyType = try OpenSSH.KeyType(consuming: &publicKeyBuffer)
        guard publicKeyType.rawValue == SSHKey.publicKeyPrefix else {
            throw InvalidOpenSSHKey.invalidPublicKeyPrefix
        }

        self.publicKey = try SSHKey.PublicKey.read(consuming: &publicKeyBuffer)
        guard publicKeyBuffer.readableBytes == 0 else { throw InvalidOpenSSHKey.invalidLayout }
        
        guard var privateKeyBuffer = buffer.readSSHBuffer() else {
            throw InvalidOpenSSHKey.missingPrivateKeyBuffer
        }
        // RemoteFiles: the private section is the container's last field.
        guard buffer.readableBytes == 0 else { throw InvalidOpenSSHKey.invalidLayout }
        
        // RemoteFiles: decrypting gives this slice storage of its own, which then holds the plaintext.
        defer { privateKeyBuffer.wipeStorage() }
        try kdf.withKeyAndIV(
            cipher: cipher,
            basedOnDecryptionKey: decryptionKey
        ) { key, iv -> Void in
            try cipher.decryptBuffer(&privateKeyBuffer, key: key, iv: iv)
        }
        
        guard
            let check0 = privateKeyBuffer.readInteger(as: UInt32.self),
            let check1 = privateKeyBuffer.readInteger(as: UInt32.self),
            check0 == check1
        else {
            throw InvalidOpenSSHKey.invalidCheck
        }

        let privateKeyType = try OpenSSH.KeyType(consuming: &privateKeyBuffer)
        guard
            privateKeyType.rawValue == SSHKey.privateKeyPrefix,
            privateKeyType == publicKeyType
        else {
            throw InvalidOpenSSHKey.invalidPublicKeyInPrivateKey
        }
        
        self.privateKey = try SSHKey.read(consuming: &privateKeyBuffer)
        
        // RemoteFiles: checked but not kept, as nothing uses it and a String copy could not be wiped.
        guard privateKeyBuffer.readSSHBuffer() != nil else {
            throw InvalidOpenSSHKey.missingComment
        }
        
        let paddingLength = privateKeyBuffer.readableBytes
        
        guard
            paddingLength <= cipher.blockSize,
            let padding = privateKeyBuffer.readBytes(length: paddingLength)
        else {
            throw InvalidOpenSSHKey.invalidPadding
        }
        
        if paddingLength == 0 {
            return
        }
        
        for i in 1...paddingLength {
            guard padding[i - 1] == UInt8(i) else {
                throw InvalidOpenSSHKey.invalidPadding
            }
        }
    }
}

extension OpenSSH.Cipher {
    init(consuming buffer: inout ByteBuffer) throws {
        guard
            let cipherName = buffer.readSSHString(),
            let cipher = Self(rawValue: cipherName)
        else {
            throw InvalidOpenSSHKey.unsupportedFeature(.unsupportedCipher)
        }
        self = cipher
    }
}

extension OpenSSH.KDF {
    init(consuming buffer: inout ByteBuffer) throws {
        guard
            let kdfName = buffer.readSSHString(),
            let kdf = KDFType(rawValue: kdfName),
            var options = buffer.readSSHBuffer()
        else {
            throw InvalidOpenSSHKey.unsupportedFeature(.unsupportedKDF)
        }
        
        switch kdf {
        case .none:
            guard options.readableBytes == 0 else {
                throw InvalidOpenSSHKey.unexpectedKDFNoneOptions
            }
            
            self = .none
        case .bcrypt:
            // Bound work before bcrypt_pbkdf, including for callers outside IdentityStore.
            guard
                let salt = options.readSSHBuffer(),
                let rounds: UInt32 = options.readInteger(),
                !salt.readableBytesView.isEmpty, options.readableBytes == 0,
                (1...128).contains(rounds)
            else {
                throw InvalidOpenSSHKey.invalidOrUnsupportedBCryptConfig
            }
            
            self = .bcrypt(salt: salt, iterations: rounds)
        }
    }
}

extension OpenSSH.KeyType {
    init(consuming buffer: inout ByteBuffer) throws {
        guard
            let keyName = buffer.readSSHString(),
            let keyType = Self(rawValue: keyName)
        else {
            throw InvalidOpenSSHKey.unsupportedFeature(.unsupportedPublicKeyType)
        }
        self = keyType
    }
}

/// RemoteFiles: convert one unencrypted PEM key into the same wiped OpenSSH file used for export.
/// BoringSSL's CBS cursors borrow the decoded DER for the duration of withUnsafeBytes. In particular
/// the seed, scalar and RSA components never go through ordinary arrays or strings.
public enum PEMPrivateKeyFormat: String, CaseIterable, Sendable {
    case pkcs8 = "PRIVATE KEY"
    case pkcs1 = "RSA PRIVATE KEY"
    case sec1 = "EC PRIVATE KEY"

    public func openSSHRepresentation(der: Data) throws -> Data {
        // A two-prime 8192-bit RSA key is under 5 KiB. Bound the work of validating its components.
        guard !der.isEmpty, der.count <= 8192 else { throw InvalidOpenSSHKey.invalidLayout }
        return try der.withUnsafeBytes { bytes in
            var input = CBS(data: bytes.bindMemory(to: UInt8.self).baseAddress, len: bytes.count)
            switch self {
            case .pkcs1: return try Self.rsa(input)
            case .sec1: return try Self.ec(input, outerCurve: nil)
            case .pkcs8:
                var info = try input.only(CBS_ASN1_SEQUENCE)
                try info.version(0)
                var algorithm = try info.read(CBS_ASN1_SEQUENCE)
                let oid = try algorithm.read(CBS_ASN1_OBJECT).bytes
                var key = try info.only(CBS_ASN1_OCTETSTRING)
                if oid.elementsEqual([0x2b, 0x65, 0x70]) { // id-Ed25519 (RFC 8410), absent parameters
                    guard algorithm.len == 0 else { throw InvalidOpenSSHKey.invalidLayout }
                    let seed = try key.only(CBS_ASN1_OCTETSTRING)
                    return try Curve25519.Signing.PrivateKey(rawRepresentation: seed.bytes).makeSSHRepresentationData()
                }
                if oid.elementsEqual([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 1, 1]) { // rsaEncryption
                    if algorithm.len != 0 {
                        guard try algorithm.only(CBS_ASN1_NULL).len == 0 else { throw InvalidOpenSSHKey.invalidLayout }
                    }
                    return try Self.rsa(key)
                }
                if oid.elementsEqual([0x2a, 0x86, 0x48, 0xce, 0x3d, 2, 1]) { // id-ecPublicKey
                    return try Self.ec(key, outerCurve: algorithm.curveID())
                }
                throw InvalidOpenSSHKey.invalidLayout
            }
        }
    }

    private static func rsa(_ input: CBS) throws -> Data {
        var der = input
        var fields = try der.only(CBS_ASN1_SEQUENCE)
        try fields.version(0)
        let n = try fields.read(CBS_ASN1_INTEGER), e = try fields.read(CBS_ASN1_INTEGER)
        let d = try fields.read(CBS_ASN1_INTEGER), p = try fields.read(CBS_ASN1_INTEGER), q = try fields.read(CBS_ASN1_INTEGER)
        let dp = try fields.read(CBS_ASN1_INTEGER), dq = try fields.read(CBS_ASN1_INTEGER)
        let coefficient = try fields.only(CBS_ASN1_INTEGER)
        // RSA_private_key_from_bytes checks DER integers and all CRT components, including dp and dq
        // which OpenSSH does not store. Check the actual modulus bit count, not its rounded byte size.
        guard e.len <= 5, [n, d, p, q, dp, dq, coefficient].allSatisfy({ $0.len <= 1025 }),
              let rsa = CCryptoBoringSSL_RSA_private_key_from_bytes(input.data, input.len) else {
            throw InvalidOpenSSHKey.invalidLayout
        }
        defer { CCryptoBoringSSL_RSA_free(rsa) }
        guard (2048...8192).contains(CCryptoBoringSSL_RSA_bits(rsa)) else { throw InvalidOpenSSHKey.invalidLayout }
        // Positive DER INTEGER contents already use SSH's canonical signed mpint encoding.
        return OpenSSH.unencryptedFile(algorithm: "ssh-rsa") { buffer in
            buffer.writeSSHString(e.bytes)
            buffer.writeSSHString(n.bytes)
        } writePrivate: { buffer in
            for field in [n, e, d, coefficient, p, q] { buffer.writeSSHString(field.bytes) }
        }
    }

    private static func ec(_ input: CBS, outerCurve: Int32?) throws -> Data {
        var der = input
        var fields = try der.only(CBS_ASN1_SEQUENCE)
        try fields.version(1)
        let scalar = try fields.read(CBS_ASN1_OCTETSTRING)
        let explicit = CBS_ASN1_CONTEXT_SPECIFIC | CBS_ASN1_CONSTRUCTED
        var curve = outerCurve
        if CCryptoBoringSSL_CBS_peek_asn1_tag(&fields, explicit) == 1 {
            var parameters = try fields.read(explicit)
            let inner = try parameters.curveID()
            if let curve, curve != inner { throw InvalidOpenSSHKey.invalidLayout }
            curve = inner
        }
        guard let curve else { throw InvalidOpenSSHKey.invalidLayout }
        // LibreSSL may omit leading zero octets, commonly the first byte of a P-521 scalar.
        // Restore the curve width for CryptoKit without truncating an oversized input.
        func paddedScalar(_ width: Int) throws -> Data {
            guard scalar.len <= width, scalar.bytes.contains(where: { $0 != 0 }) else { throw InvalidOpenSSHKey.invalidLayout }
            return SecretMemory.data(count: width) {
                UnsafeMutableRawBufferPointer(rebasing: $0[(width - scalar.len)...]).copyBytes(from: scalar.bytes)
            }
        }
        let name: String, point: Data
        switch curve {
        case NID_X9_62_prime256v1:
            name = "nistp256"
            point = try P256.Signing.PrivateKey(rawRepresentation: paddedScalar(32)).publicKey.x963Representation
        case NID_secp384r1:
            name = "nistp384"
            point = try P384.Signing.PrivateKey(rawRepresentation: paddedScalar(48)).publicKey.x963Representation
        case NID_secp521r1:
            name = "nistp521"
            point = try P521.Signing.PrivateKey(rawRepresentation: paddedScalar(66)).publicKey.x963Representation
        default:
            throw InvalidOpenSSHKey.invalidLayout
        }
        if fields.len != 0 {
            var supplied = try fields.only(explicit | 1)
            let bits = try supplied.only(CBS_ASN1_BITSTRING).bytes
            guard bits.first == 0, bits.dropFirst().elementsEqual(point) else { throw InvalidOpenSSHKey.invalidLayout }
        }
        return OpenSSH.unencryptedFile(algorithm: "ecdsa-sha2-" + name) { buffer in
            buffer.writeSSHString(name)
            buffer.writeSSHString(point)
        } writePrivate: { buffer in
            buffer.writeSSHString(name)
            buffer.writeSSHString(point)
            buffer.writePositiveMPInt(scalar.bytes)
        }
    }
}

private extension CBS {
    var bytes: UnsafeBufferPointer<UInt8> { UnsafeBufferPointer(start: data, count: len) }

    mutating func read(_ tag: UInt32) throws -> CBS {
        var value = CBS()
        guard CCryptoBoringSSL_CBS_get_asn1(&self, &value, tag) == 1 else { throw InvalidOpenSSHKey.invalidLayout }
        return value
    }

    mutating func only(_ tag: UInt32) throws -> CBS {
        let value = try read(tag)
        guard len == 0 else { throw InvalidOpenSSHKey.invalidLayout }
        return value
    }

    /// Some ssh-keygen versions emit explicit parameters. BoringSSL matches those against its
    /// built-in groups instead of constructing a curve from untrusted input.
    mutating func curveID() throws -> Int32 {
        guard let group = CCryptoBoringSSL_EC_KEY_parse_parameters(&self) else { throw InvalidOpenSSHKey.invalidLayout }
        defer { CCryptoBoringSSL_EC_GROUP_free(group) }
        guard len == 0 else { throw InvalidOpenSSHKey.invalidLayout }
        return CCryptoBoringSSL_EC_GROUP_get_curve_name(group)
    }

    mutating func version(_ expected: UInt64) throws {
        var value: UInt64 = 0
        guard CCryptoBoringSSL_CBS_get_asn1_uint64(&self, &value) == 1, value == expected else {
            throw InvalidOpenSSHKey.invalidLayout
        }
    }
}
