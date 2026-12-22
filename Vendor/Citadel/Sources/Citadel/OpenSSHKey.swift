import CCryptoBoringSSL
import BigInt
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

extension Insecure.RSA.PrivateKey: ByteBufferConvertible {
    static func read(consuming buffer: inout ByteBuffer) throws -> Self {
        guard
            let nBytesLength = buffer.readInteger(as: UInt32.self),
            let nBytes = buffer.readBytes(length: Int(nBytesLength)),
            let eBytesLength = buffer.readInteger(as: UInt32.self),
            let eBytes = buffer.readBytes(length: Int(eBytesLength)),
            // RemoteFiles: slices, which copy nothing out of the private section.
            let d = buffer.readSSHBuffer(),
            buffer.readSSHBuffer() != nil, // iqmp
            buffer.readSSHBuffer() != nil, // p
            buffer.readSSHBuffer() != nil // q
        else {
            throw InvalidOpenSSHKey.invalidLayout
        }
        
        let privateExponent = d.withUnsafeReadableBytes {
            CCryptoBoringSSL_BN_bin2bn($0.bindMemory(to: UInt8.self).baseAddress, $0.count, nil)!
        }
        let publicExponent = CCryptoBoringSSL_BN_bin2bn(eBytes, eBytes.count, nil)!
        let modulus = CCryptoBoringSSL_BN_bin2bn(nBytes, nBytes.count, nil)!

        return self.init(privateExponent: privateExponent, publicExponent: publicExponent, modulus: modulus)
    }
    
    func write(to buffer: inout ByteBuffer) -> Int {
        0
    }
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
        publicKeyBuffer.writeSSHString("ssh-ed25519")
        publicKeyBuffer.writeCompositeSSHString { buffer in
            publicKey.write(to: &buffer)
        }
        buffer.writeSSHString(&publicKeyBuffer)
        
        var privateKeyBuffer = allocator.buffer(capacity: Int(UInt8.max) + comment.utf8.count)
        defer { privateKeyBuffer.wipeStorage() }
        
        // checksum
        let checksum = UInt32.random(in: .min ... .max)
        privateKeyBuffer.writeInteger(checksum)
        privateKeyBuffer.writeInteger(checksum)
        
        privateKeyBuffer.writeSSHString("ssh-ed25519")
        write(to: &privateKeyBuffer)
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
        // RemoteFiles: OpenSSH 10.6's name. The 10.4/10.5 "@openssh.com" name is a different,
        // unsupported key type and is deliberately not an alias.
        case mldsa44Ed25519 = "ssh-mldsa44-ed25519"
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
            // RemoteFiles: 1 to 32 rounds, where upstream took 0 to 31. OpenSSH 10.6p2 writes 32 by
            // default; zero is an error to bcrypt_pbkdf and is refused here instead.
            guard
                let salt = options.readSSHBuffer(),
                let rounds: UInt32 = options.readInteger(),
                (1...32).contains(rounds)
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
