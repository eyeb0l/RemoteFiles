import CCryptoBoringSSL
import Foundation
import Crypto
import _CryptoExtras
import BigInt
import NIO
import NIOSSH

/// RSA client authentication with SHA-2 only. Public material retains the ssh-rsa wire format.
public struct RSASHA2PrivateKey: NIOSSHPrivateKeyProtocol, Sendable {
    public static let keyPrefix = "ssh-rsa"
    let key: _RSA.Signing.PrivateKey
    let sha256: Bool

    public init(sshOpenSSH text: String, decryptionKey: Data? = nil) throws {
        self = try OpenSSH.PrivateKey<Self>(string: text, decryptionKey: decryptionKey).privateKey
    }

    /// From a decoded key file, so that the caller need not hold its text in a `String`.
    public init(openSSHContainer container: Data, decryptionKey: Data? = nil) throws {
        self = try OpenSSH.PrivateKey<Self>(container: container, decryptionKey: decryptionKey).privateKey
    }

    public init(derRepresentation: Data) throws {
        key = try _RSA.Signing.PrivateKey(derRepresentation: derRepresentation)
        guard (2048...8192).contains(key.keySizeInBits) else { throw InvalidOpenSSHKey.invalidLayout }
        sha256 = false
    }

    init(key: _RSA.Signing.PrivateKey, sha256: Bool = false) { self.key = key; self.sha256 = sha256 }
    /// RemoteFiles: wiped when released. Swift Crypto returns an ordinary copy.
    public var derRepresentation: Data {
        var der = key.derRepresentation
        return SecretMemory.data(moving: &der)
    }
    public var usingSHA256: Self { Self(key: key, sha256: true) }
    public var publicKey: NIOSSHPublicKeyProtocol { RSASHA2PublicKey(key: key.publicKey, sha256: sha256) }

    public func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        if sha256 {
            return RSASHA256Signature(rawRepresentation: try key.signature(for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation)
        }
        return RSASHA512Signature(rawRepresentation: try key.signature(for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation)
    }
}

public struct RSASHA2PublicKey: NIOSSHPublicKeyProtocol {
    public static let publicKeyPrefix = "ssh-rsa"
    let key: _RSA.Signing.PublicKey
    let sha256: Bool
    public var authenticationAlgorithm: String { sha256 ? "rsa-sha2-256" : "rsa-sha2-512" }
    public var rawRepresentation: Data { var buffer = ByteBuffer(); _ = write(to: &buffer); return Data(buffer.readableBytesView) }
    public func write(to buffer: inout ByteBuffer) -> Int {
        // Extracting primitives cannot fail for a previously validated RSA key.
        guard let parts = try? key.getKeyPrimitives() else { return 0 }
        return buffer.writePositiveMPInt(parts.publicExponent) + buffer.writePositiveMPInt(parts.modulus)
    }
    public static func read(from buffer: inout ByteBuffer) throws -> Self {
        let e = try buffer.readIdentityMPInt(maximum: 5)
        let n = try buffer.readIdentityMPInt(maximum: 1025)
        let key = try _RSA.Signing.PublicKey(n: n, e: e)
        guard (2048...8192).contains(key.keySizeInBits) else { throw InvalidOpenSSHKey.invalidLayout }
        return Self(key: key, sha256: false)
    }
    public func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool {
        if let signature = signature as? RSASHA256Signature {
            return key.isValidSignature(.init(rawRepresentation: signature.rawRepresentation), for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5)
        }
        if let signature = signature as? RSASHA512Signature {
            return key.isValidSignature(.init(rawRepresentation: signature.rawRepresentation), for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5)
        }
        return false
    }
}

public struct RSASHA256Signature: NIOSSHSignatureProtocol {
    public static let signaturePrefix = "rsa-sha2-256"
    public let rawRepresentation: Data
    public func write(to buffer: inout ByteBuffer) -> Int { buffer.writeSSHString(rawRepresentation) }
    public static func read(from buffer: inout ByteBuffer) throws -> Self {
        guard let bytes = buffer.readSSHBuffer(), bytes.readableBytes <= 1024 else { throw InvalidOpenSSHKey.invalidLayout }
        return Self(rawRepresentation: Data(bytes.readableBytesView))
    }
}
public struct RSASHA512Signature: NIOSSHSignatureProtocol {
    public static let signaturePrefix = "rsa-sha2-512"
    public let rawRepresentation: Data
    public func write(to buffer: inout ByteBuffer) -> Int { buffer.writeSSHString(rawRepresentation) }
    public static func read(from buffer: inout ByteBuffer) throws -> Self {
        guard let bytes = buffer.readSSHBuffer(), bytes.readableBytes <= 1024 else { throw InvalidOpenSSHKey.invalidLayout }
        return Self(rawRepresentation: Data(bytes.readableBytesView))
    }
}

extension RSASHA2PublicKey: ByteBufferConvertible {
    static func read(consuming buffer: inout ByteBuffer) throws -> Self { try read(from: &buffer) }
}
extension RSASHA2PrivateKey: OpenSSHPrivateKey {
    typealias PublicKey = RSASHA2PublicKey
    static var publicKeyPrefix: String { "ssh-rsa" }
    static var privateKeyPrefix: String { "ssh-rsa" }
    static var keyType: OpenSSH.KeyType { .sshRSA }
    static func read(consuming buffer: inout ByteBuffer) throws -> Self {
        let n = try buffer.readIdentityMPInt(maximum: 1025)
        let e = try buffer.readIdentityMPInt(maximum: 5)
        let d = try buffer.readIdentityMPInt(maximum: 1025)
        let iqmp = try buffer.readIdentityMPInt(maximum: 1025)
        let p = try buffer.readIdentityMPInt(maximum: 1025)
        let q = try buffer.readIdentityMPInt(maximum: 1025)
        let bn = BigUInt(Data(n)), be = BigUInt(Data(e))
        guard factorsAreConsistent(n: n, p: p, q: q, iqmp: iqmp), be >= 3, be % 2 == 1,
              (2048...8192).contains(bn.bitWidth) else { throw InvalidOpenSSHKey.invalidLayout }
        return Self(key: try _RSA.Signing.PrivateKey(n: n, e: e, d: d, p: p, q: q))
    }
    func write(to buffer: inout ByteBuffer) -> Int { 0 } // Import-only; DER is used for protected biometric copies.
}

/// Whether p and q are distinct, both above 1, p·q = n and q·iqmp mod p = 1. The secrets are held in
/// BoringSSL numbers, whose memory is wiped when freed. A `BigUInt`'s is not.
private func factorsAreConsistent(n: ByteBufferView, p: ByteBufferView, q: ByteBufferView, iqmp: ByteBufferView) -> Bool {
    func number(_ bytes: ByteBufferView) -> UnsafeMutablePointer<BIGNUM>? {
        bytes.withUnsafeBytes { CCryptoBoringSSL_BN_bin2bn($0.bindMemory(to: UInt8.self).baseAddress, $0.count, nil) }
    }
    let n = number(n), p = number(p), q = number(q), iqmp = number(iqmp)
    let result = CCryptoBoringSSL_BN_new(), context = CCryptoBoringSSL_BN_CTX_new()
    defer {
        for value in [n, p, q, iqmp, result] { CCryptoBoringSSL_BN_clear_free(value) }
        CCryptoBoringSSL_BN_CTX_free(context)
    }
    guard let n, let p, let q, let iqmp, let result, let context, let one = CCryptoBoringSSL_BN_value_one() else { return false }
    return CCryptoBoringSSL_BN_cmp(p, one) > 0 && CCryptoBoringSSL_BN_cmp(q, one) > 0 && CCryptoBoringSSL_BN_cmp(p, q) != 0
        && CCryptoBoringSSL_BN_mul(result, p, q, context) == 1 && CCryptoBoringSSL_BN_cmp(result, n) == 0
        && CCryptoBoringSSL_BN_mod_mul(result, q, iqmp, p, context) == 1 && CCryptoBoringSSL_BN_is_one(result) == 1
}

private extension ByteBuffer {
    /// The number's bytes without a leading zero, still in this buffer's storage rather than copied.
    mutating func readIdentityMPInt(maximum: Int) throws -> ByteBufferView {
        guard let size = readInteger(as: UInt32.self), size > 0, size <= maximum,
              let bytes = readSlice(length: Int(size))?.readableBytesView, let first = bytes.first,
              first < 0x80, first != 0 || (bytes.count > 1 && bytes[bytes.startIndex + 1] >= 0x80) else {
            throw InvalidOpenSSHKey.invalidLayout
        }
        return first == 0 ? bytes.dropFirst() : bytes
    }
}

// OpenSSH stores the curve name and public point before the private scalar. Verify both public
// copies against the derived key, and reject negative, oversized or non-canonical scalars.
private func readECDSA(_ buffer: inout ByteBuffer, curve: String, size: Int) throws -> (Data, Data) {
    guard buffer.readSSHString() == curve, let point = buffer.readSSHBuffer() else { throw InvalidOpenSSHKey.invalidLayout }
    let digits = try buffer.readIdentityMPInt(maximum: size + 1)
    guard digits.count <= size else { throw InvalidOpenSSHKey.invalidLayout }
    // Padded to the curve's size in memory that is wiped when the caller is done with it.
    let scalar = SecretMemory.data(count: size) {
        UnsafeMutableRawBufferPointer(rebasing: $0[(size - digits.count)...]).copyBytes(from: digits)
    }
    return (Data(point.readableBytesView), scalar)
}

extension P256.Signing.PublicKey: ByteBufferConvertible {
    static func read(consuming buffer: inout ByteBuffer) throws -> Self {
        guard buffer.readSSHString() == "nistp256", let point = buffer.readSSHBuffer() else { throw InvalidOpenSSHKey.invalidLayout }
        return try Self(x963Representation: Data(point.readableBytesView))
    }
    func write(to buffer: inout ByteBuffer) -> Int { buffer.writeSSHString("nistp256".utf8) + buffer.writeSSHString(x963Representation) }
}
extension P256.Signing.PrivateKey: OpenSSHPrivateKey {
    typealias PublicKey = P256.Signing.PublicKey
    static var publicKeyPrefix: String { "ecdsa-sha2-nistp256" }
    static var privateKeyPrefix: String { publicKeyPrefix }
    static var keyType: OpenSSH.KeyType { .ecdsaP256 }
    static func read(consuming buffer: inout ByteBuffer) throws -> Self {
        let (point, scalar) = try readECDSA(&buffer, curve: "nistp256", size: 32)
        let key = try Self(rawRepresentation: scalar)
        guard key.publicKey.x963Representation == point else { throw InvalidOpenSSHKey.invalidLayout }; return key
    }
    func write(to buffer: inout ByteBuffer) -> Int { 0 }
    public init(sshOpenSSH text: String, decryptionKey: Data? = nil) throws { self = try OpenSSH.PrivateKey<Self>(string: text, decryptionKey: decryptionKey).privateKey }
    public init(openSSHContainer container: Data, decryptionKey: Data? = nil) throws { self = try OpenSSH.PrivateKey<Self>(container: container, decryptionKey: decryptionKey).privateKey }
}
extension P384.Signing.PublicKey: ByteBufferConvertible {
    static func read(consuming buffer: inout ByteBuffer) throws -> Self {
        guard buffer.readSSHString() == "nistp384", let point = buffer.readSSHBuffer() else { throw InvalidOpenSSHKey.invalidLayout }
        return try Self(x963Representation: Data(point.readableBytesView))
    }
    func write(to buffer: inout ByteBuffer) -> Int { buffer.writeSSHString("nistp384".utf8) + buffer.writeSSHString(x963Representation) }
}
extension P384.Signing.PrivateKey: OpenSSHPrivateKey {
    typealias PublicKey = P384.Signing.PublicKey
    static var publicKeyPrefix: String { "ecdsa-sha2-nistp384" }
    static var privateKeyPrefix: String { publicKeyPrefix }
    static var keyType: OpenSSH.KeyType { .ecdsaP384 }
    static func read(consuming buffer: inout ByteBuffer) throws -> Self {
        let (point, scalar) = try readECDSA(&buffer, curve: "nistp384", size: 48)
        let key = try Self(rawRepresentation: scalar)
        guard key.publicKey.x963Representation == point else { throw InvalidOpenSSHKey.invalidLayout }; return key
    }
    func write(to buffer: inout ByteBuffer) -> Int { 0 }
    public init(sshOpenSSH text: String, decryptionKey: Data? = nil) throws { self = try OpenSSH.PrivateKey<Self>(string: text, decryptionKey: decryptionKey).privateKey }
    public init(openSSHContainer container: Data, decryptionKey: Data? = nil) throws { self = try OpenSSH.PrivateKey<Self>(container: container, decryptionKey: decryptionKey).privateKey }
}
extension P521.Signing.PublicKey: ByteBufferConvertible {
    static func read(consuming buffer: inout ByteBuffer) throws -> Self {
        guard buffer.readSSHString() == "nistp521", let point = buffer.readSSHBuffer() else { throw InvalidOpenSSHKey.invalidLayout }
        return try Self(x963Representation: Data(point.readableBytesView))
    }
    func write(to buffer: inout ByteBuffer) -> Int { buffer.writeSSHString("nistp521".utf8) + buffer.writeSSHString(x963Representation) }
}
extension P521.Signing.PrivateKey: OpenSSHPrivateKey {
    typealias PublicKey = P521.Signing.PublicKey
    static var publicKeyPrefix: String { "ecdsa-sha2-nistp521" }
    static var privateKeyPrefix: String { publicKeyPrefix }
    static var keyType: OpenSSH.KeyType { .ecdsaP521 }
    static func read(consuming buffer: inout ByteBuffer) throws -> Self {
        let (point, scalar) = try readECDSA(&buffer, curve: "nistp521", size: 66)
        let key = try Self(rawRepresentation: scalar)
        guard key.publicKey.x963Representation == point else { throw InvalidOpenSSHKey.invalidLayout }; return key
    }
    func write(to buffer: inout ByteBuffer) -> Int { 0 }
    public init(sshOpenSSH text: String, decryptionKey: Data? = nil) throws { self = try OpenSSH.PrivateKey<Self>(string: text, decryptionKey: decryptionKey).privateKey }
    public init(openSSHContainer container: Data, decryptionKey: Data? = nil) throws { self = try OpenSSH.PrivateKey<Self>(container: container, decryptionKey: decryptionKey).privateKey }
}

// MARK: - ssh-mldsa44-ed25519

/// The composite signature scheme of draft-ietf-sshm-composite-sigs-01 section 4, as OpenSSH 10.6
/// implements it (`ssh-mldsa-eddsa.c`). Both component signatures cover the same message
/// representative, and a signature is valid only if both verify.
enum MLDSA44Ed25519 {
    static let algorithmName = "ssh-mldsa44-ed25519"
    static let prefix = Array("CompositeAlgorithmSignatures2025".utf8)
    /// Part of the message representative, and also the ML-DSA context string.
    static let label = Array("COMPSIG-MLDSA44-Ed25519-SHA512".utf8)
    static let ed25519KeyByteCount = 32
    static let ed25519SignatureByteCount = 64
    static let publicKeyByteCount = MLDSA44.publicKeyByteCount + ed25519KeyByteCount
    static let seedsByteCount = MLDSA44.seedByteCount + ed25519KeyByteCount
    static let signatureByteCount = MLDSA44.signatureByteCount + ed25519SignatureByteCount

    /// M' = Prefix || Label || len(ctx) || ctx || SHA-512(M). SSH always uses the empty context;
    /// the parameter exists so the scheme can be checked against RFC 10073's vectors.
    static func messageRepresentative<Message: DataProtocol>(for message: Message, context: [UInt8] = []) throws -> [UInt8] {
        guard context.count <= 255 else { throw MLDSA44.Failure.invalidContext }
        return prefix + label + [UInt8(context.count)] + context + Array(SHA512.hash(data: message))
    }
}

/// Import-only: an OpenSSH `ssh-mldsa44-ed25519` user identity. The private half is the two
/// 32-byte seeds OpenSSH stores; nothing here writes them out again.
public struct MLDSA44Ed25519PrivateKey: NIOSSHPrivateKeyProtocol, Sendable {
    public static let keyPrefix = MLDSA44Ed25519.algorithmName
    let mldsa: MLDSA44.PrivateKey
    let ed25519: Curve25519.Signing.PrivateKey
    let compositePublicKey: MLDSA44Ed25519PublicKey

    /// With the initialiser after it, the only way in from outside this module, and SPI so that a plain `import Citadel` cannot use it:
    /// RemoteFiles reads such a key only through `IdentityStore`, which refuses it in the app.
    @_spi(CompositeIdentity) public init(sshOpenSSH text: String, decryptionKey: Data? = nil) throws {
        try self.init(OpenSSH.PrivateKey<Self>(string: text, decryptionKey: decryptionKey))
    }

    /// The same from a decoded key file, as for the other key types.
    @_spi(CompositeIdentity) public init(openSSHContainer container: Data, decryptionKey: Data? = nil) throws {
        try self.init(OpenSSH.PrivateKey<Self>(container: container, decryptionKey: decryptionKey))
    }

    private init(_ parsed: OpenSSH.PrivateKey<Self>) throws {
        // The container's outer public key must be the one both seeds derive.
        guard parsed.publicKey == parsed.privateKey.compositePublicKey else { throw InvalidOpenSSHKey.invalidPublicKeyInPrivateKey }
        self = parsed.privateKey
    }

    /// `seeds` is the ML-DSA-44 seed followed by the Ed25519 seed. Both public keys are derived here.
    init(seeds: UnsafeRawBufferPointer) throws {
        guard seeds.count == MLDSA44Ed25519.seedsByteCount else { throw InvalidOpenSSHKey.invalidLayout }
        mldsa = try MLDSA44.PrivateKey(seed: UnsafeRawBufferPointer(rebasing: seeds[..<MLDSA44.seedByteCount]))
        ed25519 = try Curve25519.Signing.PrivateKey(
            rawRepresentation: UnsafeRawBufferPointer(rebasing: seeds[MLDSA44.seedByteCount...]))
        compositePublicKey = MLDSA44Ed25519PublicKey(mldsa: mldsa.publicKey, ed25519: ed25519.publicKey.rawRepresentation)
    }

    public var publicKey: NIOSSHPublicKeyProtocol { compositePublicKey }

    public func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        try signature(for: data, context: [])
    }

    func signature<D: DataProtocol>(for data: D, context: [UInt8]) throws -> MLDSA44Ed25519Signature {
        let representative = try MLDSA44Ed25519.messageRepresentative(for: data, context: context)
        var signature = try representative.withUnsafeBytes { message in
            try MLDSA44Ed25519.label.withUnsafeBytes { label in try mldsa.signature(for: message, context: label) }
        }
        signature.append(try ed25519.signature(for: representative))
        return try MLDSA44Ed25519Signature(rawRepresentation: signature)
    }
}

public struct MLDSA44Ed25519PublicKey: NIOSSHPublicKeyProtocol, Sendable, Hashable {
    public static let publicKeyPrefix = MLDSA44Ed25519.algorithmName
    let mldsa: MLDSA44.PublicKey
    let ed25519: Data

    init(mldsa: MLDSA44.PublicKey, ed25519: Data) { self.mldsa = mldsa; self.ed25519 = ed25519 }

    /// The 1,344-byte composite key: the ML-DSA-44 public key, then the Ed25519 public key.
    public init(rawRepresentation: Data) throws {
        guard rawRepresentation.count == MLDSA44Ed25519.publicKeyByteCount else { throw InvalidOpenSSHKey.invalidLayout }
        let split = rawRepresentation.startIndex + MLDSA44.publicKeyByteCount
        mldsa = try MLDSA44.PublicKey(rawRepresentation: rawRepresentation[..<split])
        ed25519 = Data(rawRepresentation[split...])
        _ = try Curve25519.Signing.PublicKey(rawRepresentation: ed25519)
    }

    /// The whole SSH public-key blob, as base64 in a `.pub` file: the name, one string, and nothing after.
    public init(sshWireRepresentation: Data) throws {
        var buffer = ByteBuffer(data: sshWireRepresentation)
        guard buffer.readSSHString() == Self.publicKeyPrefix else { throw InvalidOpenSSHKey.invalidPublicKeyPrefix }
        self = try Self.read(from: &buffer)
        guard buffer.readableBytes == 0 else { throw InvalidOpenSSHKey.invalidLayout }
    }

    public var rawRepresentation: Data { mldsa.rawRepresentation + ed25519 }
    public func write(to buffer: inout ByteBuffer) -> Int { buffer.writeSSHString(rawRepresentation) }
    public static func read(from buffer: inout ByteBuffer) throws -> Self {
        guard let bytes = buffer.readSSHBuffer(), bytes.readableBytes == MLDSA44Ed25519.publicKeyByteCount else {
            throw InvalidOpenSSHKey.invalidLayout
        }
        return try Self(rawRepresentation: Data(bytes.readableBytesView))
    }

    public func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool {
        guard let signature = signature as? MLDSA44Ed25519Signature else { return false }
        return isValidSignature(signature, for: data, context: [])
    }

    /// Both halves must verify over the same message representative.
    func isValidSignature<D: DataProtocol>(_ signature: MLDSA44Ed25519Signature, for data: D, context: [UInt8]) -> Bool {
        let bytes = signature.rawRepresentation
        guard bytes.count == MLDSA44Ed25519.signatureByteCount,
              let representative = try? MLDSA44Ed25519.messageRepresentative(for: data, context: context),
              let ed25519Key = try? Curve25519.Signing.PublicKey(rawRepresentation: ed25519) else { return false }
        let split = bytes.startIndex + MLDSA44.signatureByteCount
        let mldsaValid = bytes[..<split].withUnsafeBytes { mldsaSignature in
            representative.withUnsafeBytes { message in
                MLDSA44Ed25519.label.withUnsafeBytes { label in
                    mldsa.isValidSignature(mldsaSignature, for: message, context: label)
                }
            }
        }
        let ed25519Valid = ed25519Key.isValidSignature(bytes[split...], for: representative)
        return mldsaValid && ed25519Valid
    }
}

public struct MLDSA44Ed25519Signature: NIOSSHSignatureProtocol, Sendable {
    public static let signaturePrefix = MLDSA44Ed25519.algorithmName
    /// 2,484 bytes: the ML-DSA-44 signature, then the Ed25519 signature.
    public let rawRepresentation: Data

    public init(rawRepresentation: Data) throws {
        guard rawRepresentation.count == MLDSA44Ed25519.signatureByteCount else { throw InvalidOpenSSHKey.invalidLayout }
        self.rawRepresentation = rawRepresentation
    }

    /// The whole SSH signature blob: the name, one string, and nothing after.
    public init(sshWireRepresentation: Data) throws {
        var buffer = ByteBuffer(data: sshWireRepresentation)
        guard buffer.readSSHString() == Self.signaturePrefix else { throw InvalidOpenSSHKey.invalidLayout }
        self = try Self.read(from: &buffer)
        guard buffer.readableBytes == 0 else { throw InvalidOpenSSHKey.invalidLayout }
    }

    public func write(to buffer: inout ByteBuffer) -> Int { buffer.writeSSHString(rawRepresentation) }
    public static func read(from buffer: inout ByteBuffer) throws -> Self {
        guard let bytes = buffer.readSSHBuffer(), bytes.readableBytes == MLDSA44Ed25519.signatureByteCount else {
            throw InvalidOpenSSHKey.invalidLayout
        }
        return try Self(rawRepresentation: Data(bytes.readableBytesView))
    }
}

extension MLDSA44Ed25519PublicKey: ByteBufferConvertible {
    static func read(consuming buffer: inout ByteBuffer) throws -> Self { try read(from: &buffer) }
}
extension MLDSA44Ed25519PrivateKey: OpenSSHPrivateKey {
    typealias PublicKey = MLDSA44Ed25519PublicKey
    static var publicKeyPrefix: String { MLDSA44Ed25519.algorithmName }
    static var privateKeyPrefix: String { MLDSA44Ed25519.algorithmName }
    static var keyType: OpenSSH.KeyType { .mldsa44Ed25519 }
    /// The private record repeats the public key, then holds one string with both seeds.
    static func read(consuming buffer: inout ByteBuffer) throws -> Self {
        let repeated = try MLDSA44Ed25519PublicKey.read(from: &buffer)
        guard let seeds = buffer.readSSHBuffer(), seeds.readableBytes == MLDSA44Ed25519.seedsByteCount else {
            throw InvalidOpenSSHKey.invalidLayout
        }
        let key = try seeds.withUnsafeReadableBytes { try Self(seeds: $0) }
        guard key.compositePublicKey == repeated else { throw InvalidOpenSSHKey.invalidPublicKeyInPrivateKey }
        return key
    }
    func write(to buffer: inout ByteBuffer) -> Int { 0 } // Import-only.
}
