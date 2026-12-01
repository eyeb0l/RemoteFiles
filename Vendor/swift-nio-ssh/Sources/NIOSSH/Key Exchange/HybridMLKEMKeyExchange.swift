//===----------------------------------------------------------------------===//
//
// Local addition to the vendored SwiftNIO SSH. See UPSTREAM.md.
//
//===----------------------------------------------------------------------===//

import Crypto
import Foundation
import NIOCore
import NIOFoundationCompat

/// `mlkem768x25519-sha256`: the post-quantum hybrid key exchange OpenSSH has preferred by default
/// since 10.0, as specified in draft-ietf-sshm-mlkem-hybrid-kex.
///
/// The client sends `C_INIT`, an ML-KEM-768 encapsulation key (1,184 bytes) followed by an X25519
/// public key (32 bytes). The server encapsulates to the first and agrees on the second, and replies
/// with `S_REPLY`, the ML-KEM ciphertext (1,088 bytes) followed by its own X25519 public key. Both
/// derive `K = SHA-256(K_PQ || K_CL)`, where `K_PQ` is the ML-KEM shared secret and `K_CL` the raw
/// X25519 shared secret. An attacker has to break both ML-KEM-768 and X25519 to recover `K`.
///
/// Unlike the elliptic-curve exchanges, `K` enters the exchange hash and every key derivation as an
/// SSH `string`, not an `mpint`: no leading zero bytes are stripped and no sign byte is added.
@available(macOS 26.0, iOS 26.0, watchOS 26.0, tvOS 26.0, macCatalyst 26.0, visionOS 26.0, *)
struct HybridMLKEMKeyExchange: NIOSSHKeyExchangeAlgorithmProtocol {
    static let mlkemPublicKeyLength = 1184
    static let mlkemCiphertextLength = 1088
    static let x25519PublicKeyLength = 32

    static var keyExchangeInitMessageId: UInt8 { 30 }
    static var keyExchangeReplyMessageId: UInt8 { 31 }
    static var keyExchangeAlgorithmNames: [Substring] { ["mlkem768x25519-sha256"] }

    private let ourRole: SSHConnectionRole
    private let previousSessionIdentifier: ByteBuffer?
    private let ourX25519Key = Curve25519.KeyAgreement.PrivateKey()
    /// Only the client generates an ML-KEM key; the server encapsulates to the client's.
    private let ourMLKEMKey: MLKEM768.PrivateKey?

    init(ourRole: SSHConnectionRole, previousSessionIdentifier: ByteBuffer?) {
        self.ourRole = ourRole
        self.previousSessionIdentifier = previousSessionIdentifier
        // Generation fails only if the system random number generator does. The protocol's initialiser
        // cannot throw, and continuing without a post-quantum key would silently weaken the exchange.
        self.ourMLKEMKey = ourRole.isClient ? try! MLKEM768.PrivateKey.generate() : nil
    }

    func initiateKeyExchangeClientSide(allocator: ByteBufferAllocator) -> ByteBuffer {
        precondition(self.ourRole.isClient, "Only clients may initiate the client side key exchange!")
        var buffer = allocator.buffer(capacity: Self.mlkemPublicKeyLength + Self.x25519PublicKeyLength)
        buffer.writeContiguousBytes(self.ourMLKEMKey!.publicKey.rawRepresentation)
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
        guard message.readableBytes == Self.mlkemPublicKeyLength + Self.x25519PublicKeyLength else {
            throw NIOSSHError.invalidSSHMessage(reason: "mlkem768x25519-sha256 client key exchange has the wrong length")
        }
        let view = message.readableBytesView
        let encapsulationKey = try MLKEM768.PublicKey(rawRepresentation: Data(view.prefix(Self.mlkemPublicKeyLength)))
        let theirX25519Key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(view.suffix(Self.x25519PublicKeyLength)))

        let encapsulation = try encapsulationKey.encapsulate()
        let classical = try self.ourX25519Key.generatedSharedSecret(with: theirX25519Key)
        let sharedSecret = Self.combine(postQuantum: encapsulation.sharedSecret, classical: classical)

        var reply = allocator.buffer(capacity: Self.mlkemCiphertextLength + Self.x25519PublicKeyLength)
        reply.writeContiguousBytes(encapsulation.encapsulated)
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
        guard reply.readableBytes == Self.mlkemCiphertextLength + Self.x25519PublicKeyLength else {
            throw NIOSSHError.invalidSSHMessage(reason: "mlkem768x25519-sha256 server key exchange reply has the wrong length")
        }
        let view = reply.readableBytesView
        let theirX25519Key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(view.suffix(Self.x25519PublicKeyLength)))

        // ML-KEM decapsulation rejects implicitly: a tampered ciphertext yields an unrelated secret, so
        // the exchange fails at the host-key signature or the first packet rather than here.
        let postQuantum = try self.ourMLKEMKey!.decapsulate(Data(view.prefix(Self.mlkemCiphertextLength)))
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

@available(macOS 26.0, iOS 26.0, watchOS 26.0, tvOS 26.0, macCatalyst 26.0, visionOS 26.0, *)
extension HybridMLKEMKeyExchange {
    struct Result {
        var sessionID: ByteBuffer
        var exchangeHash: SHA256.Digest
        var keys: NIOSSHSessionKeys
    }

    /// `K = SHA-256(K_PQ || K_CL)`, kept in a `SymmetricKey` rather than a `ByteBuffer`.
    static func combine(postQuantum: SymmetricKey, classical: SharedSecret) -> SymmetricKey {
        var hasher = SHA256()
        postQuantum.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        classical.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        return SymmetricKey(data: hasher.finalize())
    }

    /// Feeds `K` to a hash as an SSH `string`: a four-byte big-endian length, then the bytes.
    static func update(_ hasher: inout SHA256, withEncoded sharedSecret: SymmetricKey) {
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

        var hasher = SHA256()
        hasher.update(data: initialExchangeBytes.readableBytesView)
        Self.update(&hasher, withEncoded: sharedSecret)
        let exchangeHash = hasher.finalize()

        let sessionID: ByteBuffer
        if let previousSessionIdentifier = self.previousSessionIdentifier {
            sessionID = previousSessionIdentifier
        } else {
            var hashBytes = allocator.buffer(capacity: SHA256.Digest.byteCount)
            hashBytes.writeContiguousBytes(exchangeHash)
            sessionID = hashBytes
        }
        let keys = Self.deriveKeys(sharedSecret: sharedSecret, exchangeHash: exchangeHash, sessionID: sessionID,
                                   role: self.ourRole, expectedKeySizes: expectedKeySizes)
        return Result(sessionID: sessionID, exchangeHash: exchangeHash, keys: keys)
    }

    /// RFC 4253, section 7.2: each key is `HASH(K || H || letter || session_id)`, truncated. `K` is
    /// encoded as above. AES-GCM needs at most 32 bytes, one SHA-256 output, so no extension is needed.
    static func deriveKeys(sharedSecret: SymmetricKey, exchangeHash: SHA256.Digest, sessionID: ByteBuffer,
                           role: SSHConnectionRole, expectedKeySizes: ExpectedKeySizes) -> NIOSSHSessionKeys
    {
        var base = SHA256()
        Self.update(&base, withEncoded: sharedSecret)
        exchangeHash.withUnsafeBytes { base.update(bufferPointer: $0) }

        func derive(_ letter: Character, _ length: Int) -> SHA256.Digest {
            precondition(length <= SHA256.Digest.byteCount, "Key longer than one SHA-256 output")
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
