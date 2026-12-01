//===----------------------------------------------------------------------===//
//
// Local addition to the vendored SwiftNIO SSH. See UPSTREAM.md.
//
//===----------------------------------------------------------------------===//

import Crypto
import Foundation
import NIOCore
import NIOFoundationCompat

/// Marks key exchanges that resist a quantum computer, for `SSHClientConfiguration.requirePostQuantumKeyExchange()`.
protocol PostQuantumKeyExchange {}

/// A post-quantum key encapsulation mechanism paired with X25519 in an SSH hybrid key exchange.
protocol HybridKEM {
    /// The exchange's hash: of the two secrets, of the exchange hash's inputs and in key derivation.
    associatedtype Hasher: HashFunction
    associatedtype DecapsulationKey

    static var keyExchangeAlgorithmNames: [Substring] { get }
    static var publicKeyLength: Int { get }
    static var ciphertextLength: Int { get }

    static func generateDecapsulationKey() -> (key: DecapsulationKey, publicKey: [UInt8])
    /// `publicKey` has `publicKeyLength` bytes.
    static func encapsulate(to publicKey: [UInt8]) throws -> (sharedSecret: SymmetricKey, ciphertext: [UInt8])
    /// `ciphertext` has `ciphertextLength` bytes.
    static func decapsulate(_ ciphertext: [UInt8], with key: DecapsulationKey) throws -> SymmetricKey
}

/// The hybrid key exchanges OpenSSH offers, `mlkem768x25519-sha256` (draft-ietf-sshm-mlkem-hybrid-kex)
/// and `sntrup761x25519-sha512` (draft-josefsson-ntruprime-ssh). Both have the same shape:
///
/// The client sends `C_INIT`, a post-quantum public key followed by an X25519 public key (32 bytes).
/// The server encapsulates to the first and agrees on the second, and replies with `S_REPLY`, the
/// ciphertext followed by its own X25519 public key. Both derive `K = HASH(K_PQ || K_CL)`, where
/// `K_PQ` is the KEM's shared secret and `K_CL` the raw X25519 shared secret. An attacker has to
/// break both the KEM and X25519 to recover `K`.
///
/// Unlike the elliptic-curve exchanges, `K` enters the exchange hash and every key derivation as an
/// SSH `string`, not an `mpint`: no leading zero bytes are stripped and no sign byte is added.
struct HybridKeyExchange<KEM: HybridKEM>: NIOSSHKeyExchangeAlgorithmProtocol {
    static var x25519PublicKeyLength: Int { 32 }
    static var clientInitLength: Int { KEM.publicKeyLength + x25519PublicKeyLength }
    static var serverReplyLength: Int { KEM.ciphertextLength + x25519PublicKeyLength }

    static var keyExchangeInitMessageId: UInt8 { 30 }
    static var keyExchangeReplyMessageId: UInt8 { 31 }
    static var keyExchangeAlgorithmNames: [Substring] { KEM.keyExchangeAlgorithmNames }

    private let ourRole: SSHConnectionRole
    private let previousSessionIdentifier: ByteBuffer?
    private let ourX25519Key = Curve25519.KeyAgreement.PrivateKey()
    /// Only the client generates a KEM key; the server encapsulates to the client's.
    private let ourKEMKey: (key: KEM.DecapsulationKey, publicKey: [UInt8])?

    init(ourRole: SSHConnectionRole, previousSessionIdentifier: ByteBuffer?) {
        self.ourRole = ourRole
        self.previousSessionIdentifier = previousSessionIdentifier
        self.ourKEMKey = ourRole.isClient ? KEM.generateDecapsulationKey() : nil
    }

    private var name: Substring { KEM.keyExchangeAlgorithmNames[0] }

    func initiateKeyExchangeClientSide(allocator: ByteBufferAllocator) -> ByteBuffer {
        precondition(self.ourRole.isClient, "Only clients may initiate the client side key exchange!")
        var buffer = allocator.buffer(capacity: Self.clientInitLength)
        buffer.writeBytes(self.ourKEMKey!.publicKey)
        buffer.writeContiguousBytes(self.ourX25519Key.publicKey.rawRepresentation)
        return buffer
    }

    mutating func completeKeyExchangeServerSide(clientKeyExchangeMessage message: ByteBuffer,
                                                serverHostKey: NIOSSHPrivateKey,
                                                initialExchangeBytes: inout ByteBuffer,
                                                allocator: ByteBufferAllocator,
                                                expectedKeySizes: ExpectedKeySizes) throws -> (KeyExchangeResult, NIOSSHKeyExchangeServerReply)
    {
        precondition(self.ourRole.isServer, "Only servers may receive a client key exchange packet!")
        guard message.readableBytes == Self.clientInitLength else {
            throw NIOSSHError.invalidSSHMessage(reason: "\(self.name) client key exchange has the wrong length")
        }
        let view = message.readableBytesView
        let theirX25519Key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(view.suffix(Self.x25519PublicKeyLength)))

        let encapsulation = try KEM.encapsulate(to: Array(view.prefix(KEM.publicKeyLength)))
        let classical = try self.ourX25519Key.generatedSharedSecret(with: theirX25519Key)
        let sharedSecret = Self.combine(postQuantum: encapsulation.sharedSecret, classical: classical)

        var reply = allocator.buffer(capacity: Self.serverReplyLength)
        reply.writeBytes(encapsulation.ciphertext)
        reply.writeContiguousBytes(self.ourX25519Key.publicKey.rawRepresentation)

        let result = self.finalize(clientInit: message, serverReply: reply, sharedSecret: sharedSecret,
                                   serverHostKey: serverHostKey.publicKey, initialExchangeBytes: &initialExchangeBytes,
                                   allocator: allocator, expectedKeySizes: expectedKeySizes)
        let signature = try serverHostKey.sign(digest: result.exchangeHash)
        let response = NIOSSHKeyExchangeServerReply(hostKey: serverHostKey.publicKey, publicKey: reply, signature: signature)
        return (KeyExchangeResult(sessionID: result.sessionID, keys: result.keys), response)
    }

    mutating func receiveServerKeyExchangePayload(serverKeyExchangeMessage: NIOSSHKeyExchangeServerReply,
                                                  initialExchangeBytes: inout ByteBuffer,
                                                  allocator: ByteBufferAllocator,
                                                  expectedKeySizes: ExpectedKeySizes) throws -> KeyExchangeResult
    {
        precondition(self.ourRole.isClient, "Only clients may receive a server key exchange packet!")
        let reply = serverKeyExchangeMessage.publicKey
        guard reply.readableBytes == Self.serverReplyLength else {
            throw NIOSSHError.invalidSSHMessage(reason: "\(self.name) server key exchange reply has the wrong length")
        }
        let view = reply.readableBytesView
        let theirX25519Key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(view.suffix(Self.x25519PublicKeyLength)))

        // Both KEMs reject implicitly: a tampered ciphertext yields an unrelated secret, so the
        // exchange fails at the host-key signature or the first packet rather than here.
        let postQuantum = try KEM.decapsulate(Array(view.prefix(KEM.ciphertextLength)), with: self.ourKEMKey!.key)
        let classical = try self.ourX25519Key.generatedSharedSecret(with: theirX25519Key)
        let sharedSecret = Self.combine(postQuantum: postQuantum, classical: classical)

        let clientInit = self.initiateKeyExchangeClientSide(allocator: allocator)
        let result = self.finalize(clientInit: clientInit, serverReply: reply, sharedSecret: sharedSecret,
                                   serverHostKey: serverKeyExchangeMessage.hostKey, initialExchangeBytes: &initialExchangeBytes,
                                   allocator: allocator, expectedKeySizes: expectedKeySizes)
        guard serverKeyExchangeMessage.hostKey.isValidSignature(serverKeyExchangeMessage.signature, for: result.exchangeHash) else {
            throw NIOSSHError.invalidExchangeHashSignature
        }
        return KeyExchangeResult(sessionID: result.sessionID, keys: result.keys)
    }
}

extension HybridKeyExchange: PostQuantumKeyExchange {}

extension HybridKeyExchange {
    struct Result {
        var sessionID: ByteBuffer
        var exchangeHash: KEM.Hasher.Digest
        var keys: NIOSSHSessionKeys
    }

    /// `K = HASH(K_PQ || K_CL)`, kept in a `SymmetricKey` rather than a `ByteBuffer`.
    static func combine(postQuantum: SymmetricKey, classical: SharedSecret) -> SymmetricKey {
        var hasher = KEM.Hasher()
        postQuantum.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        classical.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        return SymmetricKey(data: hasher.finalize())
    }

    /// Feeds `K` to a hash as an SSH `string`: a four-byte big-endian length, then the bytes.
    static func update(_ hasher: inout KEM.Hasher, withEncoded sharedSecret: SymmetricKey) {
        sharedSecret.withUnsafeBytes { bytes in
            let length = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: length) { hasher.update(bufferPointer: $0) }
            hasher.update(bufferPointer: bytes)
        }
    }

    /// The exchange hash is `HASH(V_C || V_S || I_C || I_S || K_S || C_INIT || S_REPLY || K)`. The
    /// state machine has already written the first four; `C_INIT` and `S_REPLY` are SSH strings.
    private func finalize(clientInit: ByteBuffer, serverReply: ByteBuffer, sharedSecret: SymmetricKey,
                          serverHostKey: NIOSSHPublicKey, initialExchangeBytes: inout ByteBuffer,
                          allocator: ByteBufferAllocator, expectedKeySizes: ExpectedKeySizes) -> Result
    {
        initialExchangeBytes.writeCompositeSSHString { $0.writeSSHHostKey(serverHostKey) }
        var clientInit = clientInit, serverReply = serverReply
        initialExchangeBytes.writeSSHString(&clientInit)
        initialExchangeBytes.writeSSHString(&serverReply)

        var hasher = KEM.Hasher()
        hasher.update(data: initialExchangeBytes.readableBytesView)
        Self.update(&hasher, withEncoded: sharedSecret)
        let exchangeHash = hasher.finalize()

        let sessionID: ByteBuffer
        if let previousSessionIdentifier = self.previousSessionIdentifier {
            sessionID = previousSessionIdentifier
        } else {
            var hashBytes = allocator.buffer(capacity: KEM.Hasher.Digest.byteCount)
            hashBytes.writeContiguousBytes(exchangeHash)
            sessionID = hashBytes
        }
        let keys = Self.deriveKeys(sharedSecret: sharedSecret, exchangeHash: exchangeHash, sessionID: sessionID,
                                   role: self.ourRole, expectedKeySizes: expectedKeySizes)
        return Result(sessionID: sessionID, exchangeHash: exchangeHash, keys: keys)
    }

    /// RFC 4253, section 7.2: each key is `HASH(K || H || letter || session_id)`, truncated. `K` is
    /// encoded as above. AES-GCM needs at most 32 bytes, within one output of either hash, so no
    /// extension is needed.
    static func deriveKeys(sharedSecret: SymmetricKey, exchangeHash: KEM.Hasher.Digest, sessionID: ByteBuffer,
                           role: SSHConnectionRole, expectedKeySizes: ExpectedKeySizes) -> NIOSSHSessionKeys
    {
        var base = KEM.Hasher()
        Self.update(&base, withEncoded: sharedSecret)
        exchangeHash.withUnsafeBytes { base.update(bufferPointer: $0) }

        func derive(_ letter: Character, _ length: Int) -> KEM.Hasher.Digest {
            precondition(length <= KEM.Hasher.Digest.byteCount, "Key longer than one hash output")
            var hasher = base
            hasher.update(data: [letter.asciiValue!])
            hasher.update(data: sessionID.readableBytesView)
            return hasher.finalize()
        }
        func iv(_ letter: Character) -> [UInt8] { Array(derive(letter, expectedKeySizes.ivSize).prefix(expectedKeySizes.ivSize)) }
        func key(_ letter: Character, _ length: Int) -> SymmetricKey {
            derive(letter, length).withUnsafeBytes { SymmetricKey(data: UnsafeRawBufferPointer(rebasing: $0.prefix(length))) }
        }

        let clientToServer = (iv: iv("A"), encryption: key("C", expectedKeySizes.encryptionKeySize), mac: key("E", expectedKeySizes.macKeySize))
        let serverToClient = (iv: iv("B"), encryption: key("D", expectedKeySizes.encryptionKeySize), mac: key("F", expectedKeySizes.macKeySize))
        let (inbound, outbound) = role.isClient ? (serverToClient, clientToServer) : (clientToServer, serverToClient)
        return NIOSSHSessionKeys(initialInboundIV: inbound.iv, initialOutboundIV: outbound.iv,
                                 inboundEncryptionKey: inbound.encryption, outboundEncryptionKey: outbound.encryption,
                                 inboundMACKey: inbound.mac, outboundMACKey: outbound.mac)
    }
}
