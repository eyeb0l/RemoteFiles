import XCTest
import Crypto
import Foundation
import NIOCore
import NIOSSH

/// The post-quantum hybrid key exchanges as the vendored NIOSSH implements them. `mlkem768x25519-sha256`
/// is also checked against an independent server written here from draft-ietf-sshm-mlkem-hybrid-kex; the
/// encoding it checks is shared with `sntrup761x25519-sha512`, whose KEM only the vendored C implements.
/// `SFTPIntegrationTests` checks both against OpenSSH. The package's macOS floor is older than CryptoKit's
/// ML-KEM; the lanes that run these tests use macOS 26 or later and iOS 27.
@available(macOS 26.0, iOS 26.0, *)
final class HybridKeyExchangeTests: XCTestCase {
    private static let sizes = ExpectedKeySizes(ivSize: 12, encryptionKeySize: 32, macKeySize: 0)
    private static let prefix = ByteBuffer(string: "V_C || V_S || I_C || I_S, written by the state machine")

    private struct Hybrid {
        let name: Substring
        let publicKeyLength: Int
        let ciphertextLength: Int
        let hashLength: Int
    }

    private static let hybrids = [
        Hybrid(name: "mlkem768x25519-sha256", publicKeyLength: 1184, ciphertextLength: 1088, hashLength: 32),
        Hybrid(name: "sntrup761x25519-sha512", publicKeyLength: 1158, ciphertextLength: 1039, hashLength: 64),
    ]

    func testHybridsAreTheFirstKeyExchangesOffered() throws {
        let offered = Self.clientConfiguration().keyExchangeAlgorithms
        XCTAssertEqual(offered.prefix(2).map { $0.keyExchangeAlgorithmNames }, [
            ["mlkem768x25519-sha256"],
            ["sntrup761x25519-sha512", "sntrup761x25519-sha512@openssh.com"],
        ])
        for algorithm in offered.prefix(2) {
            XCTAssertEqual(algorithm.keyExchangeInitMessageId, 30)
            XCTAssertEqual(algorithm.keyExchangeReplyMessageId, 31)
        }
    }

    func testClientAndServerAgreeOnSessionAndMirroredKeys() throws {
        for hybrid in Self.hybrids {
            let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
            var client = try Self.type(hybrid).init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: nil)
            var server = try Self.type(hybrid).init(ourRole: .server(Self.serverConfiguration(hostKey)), previousSessionIdentifier: nil)

            let clientInit = client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator())
            XCTAssertEqual(clientInit.readableBytes, hybrid.publicKeyLength + 32, "\(hybrid.name)")
            var serverBytes = Self.prefix
            let (serverResult, reply) = try server.completeKeyExchangeServerSide(
                clientKeyExchangeMessage: clientInit, serverHostKey: hostKey, initialExchangeBytes: &serverBytes,
                allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)
            XCTAssertEqual(reply.publicKey.readableBytes, hybrid.ciphertextLength + 32, "\(hybrid.name)")
            var clientBytes = Self.prefix
            let clientResult = try client.receiveServerKeyExchangePayload(
                serverKeyExchangeMessage: reply, initialExchangeBytes: &clientBytes,
                allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)

            XCTAssertEqual(clientResult.sessionID, serverResult.sessionID, "\(hybrid.name)")
            XCTAssertEqual(clientResult.sessionID.readableBytes, hybrid.hashLength, "\(hybrid.name)")
            XCTAssertEqual(clientResult.keys.outboundEncryptionKey, serverResult.keys.inboundEncryptionKey, "\(hybrid.name)")
            XCTAssertEqual(clientResult.keys.inboundEncryptionKey, serverResult.keys.outboundEncryptionKey, "\(hybrid.name)")
            XCTAssertEqual(clientResult.keys.initialOutboundIV, serverResult.keys.initialInboundIV, "\(hybrid.name)")
            XCTAssertEqual(clientResult.keys.initialInboundIV, serverResult.keys.initialOutboundIV, "\(hybrid.name)")
            XCTAssertNotEqual(clientResult.keys.outboundEncryptionKey, clientResult.keys.inboundEncryptionKey, "\(hybrid.name)")
            XCTAssertEqual(clientResult.keys.initialOutboundIV.count, 12, "\(hybrid.name)")
        }
    }

    /// Two clients never send the same key, and two encapsulations to one key never share a ciphertext.
    func testKeysAndCiphertextsAreFresh() throws {
        for hybrid in Self.hybrids {
            let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
            let client = try Self.type(hybrid).init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: nil)
            let other = try Self.type(hybrid).init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: nil)
            let clientInit = client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator())
            XCTAssertNotEqual(clientInit, other.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator()), "\(hybrid.name)")
            var replies: [ByteBuffer] = []
            for _ in 0..<2 {
                var server = try Self.type(hybrid).init(ourRole: .server(Self.serverConfiguration(hostKey)), previousSessionIdentifier: nil)
                var bytes = Self.prefix
                replies.append(try server.completeKeyExchangeServerSide(
                    clientKeyExchangeMessage: clientInit, serverHostKey: hostKey, initialExchangeBytes: &bytes,
                    allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes).1.publicKey)
            }
            XCTAssertNotEqual(replies[0].getSlice(at: 0, length: hybrid.ciphertextLength),
                              replies[1].getSlice(at: 0, length: hybrid.ciphertextLength), "\(hybrid.name)")
        }
    }

    /// `K` is a hash written as an SSH `string`. Written as an `mpint` instead, it would differ only when its
    /// first byte is zero (stripped) or has the top bit set (a zero byte added), so the independent server
    /// tries encapsulations until it reaches each case.
    func testSharedSecretIsEncodedAsAStringInTheExchangeHashAndKeys() throws {
        try assertIndependentServerAgrees(where: { $0 >= 0x80 })
        try assertIndependentServerAgrees(where: { $0 == 0 })
    }

    func testRekeyingKeepsTheFirstSessionIdentifier() throws {
        for hybrid in Self.hybrids {
            let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
            let previous = ByteBuffer(bytes: Array(repeating: 7, count: hybrid.hashLength))
            var client = try Self.type(hybrid).init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: previous)
            var server = try Self.type(hybrid).init(ourRole: .server(Self.serverConfiguration(hostKey)), previousSessionIdentifier: previous)
            var serverBytes = Self.prefix, clientBytes = Self.prefix
            let (serverResult, reply) = try server.completeKeyExchangeServerSide(
                clientKeyExchangeMessage: client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator()),
                serverHostKey: hostKey, initialExchangeBytes: &serverBytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)
            let clientResult = try client.receiveServerKeyExchangePayload(
                serverKeyExchangeMessage: reply, initialExchangeBytes: &clientBytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)
            XCTAssertEqual(clientResult.sessionID, previous, "\(hybrid.name)")
            XCTAssertEqual(serverResult.sessionID, previous, "\(hybrid.name)")
            XCTAssertEqual(clientResult.keys.outboundEncryptionKey, serverResult.keys.inboundEncryptionKey, "\(hybrid.name)")
        }
    }

    /// Neither KEM's decapsulation fails on a ciphertext of the right length; each yields an unrelated secret.
    /// The host's signature over the exchange hash is what then fails. Bytes are flipped at both ends.
    func testTamperedCiphertextFailsTheHostSignature() throws {
        for hybrid in Self.hybrids {
            for position in [0, 100, hybrid.ciphertextLength - 1] {
                var reply = try Self.genuineReply(hybrid)
                var bytes = Array(reply.reply.publicKey.readableBytesView)
                bytes[position] ^= 0x01
                reply.reply.publicKey = ByteBuffer(bytes: bytes)
                var exchangeBytes = Self.prefix
                XCTAssertThrowsError(try reply.client.receiveServerKeyExchangePayload(
                    serverKeyExchangeMessage: reply.reply, initialExchangeBytes: &exchangeBytes,
                    allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes), "\(hybrid.name) at \(position)") {
                    XCTAssertEqual(($0 as? NIOSSHError)?.type, .invalidExchangeHashSignature)
                }
            }
        }
    }

    func testRepliesOfTheWrongLengthAreRejected() throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        for hybrid in Self.hybrids {
            let right = hybrid.ciphertextLength + 32
            for length in [0, hybrid.ciphertextLength, right - 1, right + 1, hybrid.publicKeyLength + 32] {
                var client = try Self.type(hybrid).init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: nil)
                _ = client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator())
                let reply = NIOSSHKeyExchangeServerReply(hostKey: hostKey.publicKey, publicKey: ByteBuffer(bytes: Array(repeating: 1, count: length)),
                                                         signature: try hostKey.sign(digest: SHA256.hash(data: [0])))
                var bytes = Self.prefix
                XCTAssertThrowsError(try client.receiveServerKeyExchangePayload(
                    serverKeyExchangeMessage: reply, initialExchangeBytes: &bytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes),
                                     "\(hybrid.name), \(length) bytes") {
                    XCTAssertEqual(($0 as? NIOSSHError)?.type, .invalidSSHMessage)
                }
            }
        }
    }

    func testClientMessagesOfTheWrongLengthAreRejected() throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        for hybrid in Self.hybrids {
            let right = hybrid.publicKeyLength + 32
            for length in [0, 32, hybrid.publicKeyLength, right - 1, right + 1] {
                var server = try Self.type(hybrid).init(ourRole: .server(Self.serverConfiguration(hostKey)), previousSessionIdentifier: nil)
                var bytes = Self.prefix
                XCTAssertThrowsError(try server.completeKeyExchangeServerSide(
                    clientKeyExchangeMessage: ByteBuffer(bytes: Array(repeating: 1, count: length)), serverHostKey: hostKey,
                    initialExchangeBytes: &bytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes), "\(hybrid.name), \(length) bytes") {
                    XCTAssertEqual(($0 as? NIOSSHError)?.type, .invalidSSHMessage)
                }
            }
        }
    }

    /// An X25519 point of small order makes the classical secret all zeros. OpenSSH refuses it, and so must we,
    /// even though the post-quantum half would still be secret.
    func testAllZeroX25519SecretIsRejected() throws {
        for hybrid in Self.hybrids {
            var reply = try Self.genuineReply(hybrid)
            var bytes = Array(reply.reply.publicKey.readableBytesView)
            bytes.replaceSubrange((bytes.count - 32)..., with: repeatElement(0, count: 32))
            reply.reply.publicKey = ByteBuffer(bytes: bytes)
            var exchangeBytes = Self.prefix
            XCTAssertThrowsError(try reply.client.receiveServerKeyExchangePayload(
                serverKeyExchangeMessage: reply.reply, initialExchangeBytes: &exchangeBytes,
                allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes), "\(hybrid.name)") {
                XCTAssertNotEqual(($0 as? NIOSSHError)?.type, .invalidExchangeHashSignature, "Refused before the signature")
            }
        }
    }

    // MARK: - Independent server

    private func assertIndependentServerAgrees(where firstByteOfK: (UInt8) -> Bool,
                                               file: StaticString = #filePath, line: UInt = #line) throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        var client = try Self.type(Self.hybrids[0]).init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: nil)
        let clientInit = Array(client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator()).readableBytesView)
        let encapsulationKey = try MLKEM768.PublicKey(rawRepresentation: clientInit.prefix(1184))
        let clientX25519 = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientInit.suffix(32))

        var serverReply: [UInt8] = [], k: [UInt8] = []
        for _ in 0..<10_000 {
            let encapsulation = try encapsulationKey.encapsulate()
            let serverX25519 = Curve25519.KeyAgreement.PrivateKey()
            let classical = try serverX25519.sharedSecretFromKeyAgreement(with: clientX25519)
            var combined = encapsulation.sharedSecret.withUnsafeBytes { Array($0) }
            combined += classical.withUnsafeBytes { Array($0) }
            k = Array(SHA256.hash(data: combined))
            serverReply = Array(encapsulation.encapsulated) + Array(serverX25519.publicKey.rawRepresentation)
            if firstByteOfK(k[0]) { break }
        }
        XCTAssertTrue(firstByteOfK(k[0]), "No encapsulation reached the case", file: file, line: line)

        let hostKeyBlob = try XCTUnwrap(Data(base64Encoded: String(String(openSSHPublicKey: hostKey.publicKey).split(separator: " ")[1])))
        var hashed = Array(Self.prefix.readableBytesView)
        hashed += Self.sshString(Array(hostKeyBlob)) + Self.sshString(clientInit) + Self.sshString(serverReply) + Self.sshString(k)
        let exchangeHash = SHA256.hash(data: hashed)

        let reply = NIOSSHKeyExchangeServerReply(hostKey: hostKey.publicKey, publicKey: ByteBuffer(bytes: serverReply),
                                                 signature: try hostKey.sign(digest: exchangeHash))
        var bytes = Self.prefix
        let result = try client.receiveServerKeyExchangePayload(
            serverKeyExchangeMessage: reply, initialExchangeBytes: &bytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)

        XCTAssertEqual(Array(result.sessionID.readableBytesView), Array(exchangeHash), file: file, line: line)
        func derived(_ letter: Character, _ length: Int) -> [UInt8] {
            Array(SHA256.hash(data: Self.sshString(k) + Array(exchangeHash) + [letter.asciiValue!] + Array(exchangeHash)).prefix(length))
        }
        XCTAssertEqual(result.keys.initialOutboundIV, derived("A", 12), file: file, line: line)
        XCTAssertEqual(result.keys.initialInboundIV, derived("B", 12), file: file, line: line)
        XCTAssertEqual(result.keys.outboundEncryptionKey, SymmetricKey(data: derived("C", 32)), file: file, line: line)
        XCTAssertEqual(result.keys.inboundEncryptionKey, SymmetricKey(data: derived("D", 32)), file: file, line: line)
    }

    private static func sshString(_ bytes: [UInt8]) -> [UInt8] {
        withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { Array($0) } + bytes
    }

    /// A client and the reply its server sent, before the client has read it.
    private static func genuineReply(_ hybrid: Hybrid) throws -> (client: NIOSSHKeyExchangeAlgorithmProtocol, reply: NIOSSHKeyExchangeServerReply) {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let client = try type(hybrid).init(ourRole: .client(clientConfiguration()), previousSessionIdentifier: nil)
        var server = try type(hybrid).init(ourRole: .server(serverConfiguration(hostKey)), previousSessionIdentifier: nil)
        var bytes = prefix
        let (_, reply) = try server.completeKeyExchangeServerSide(
            clientKeyExchangeMessage: client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator()),
            serverHostKey: hostKey, initialExchangeBytes: &bytes, allocator: ByteBufferAllocator(), expectedKeySizes: sizes)
        return (client, reply)
    }

    // MARK: - Configuration

    private static func type(_ hybrid: Hybrid) throws -> NIOSSHKeyExchangeAlgorithmProtocol.Type {
        try XCTUnwrap(clientConfiguration().keyExchangeAlgorithms.first { $0.keyExchangeAlgorithmNames.contains(hybrid.name) })
    }

    private static func clientConfiguration() -> SSHClientConfiguration {
        SSHClientConfiguration(userAuthDelegate: NoUserAuthentication(), serverAuthDelegate: AnyHostKey())
    }

    private static func serverConfiguration(_ hostKey: NIOSSHPrivateKey) -> SSHServerConfiguration {
        SSHServerConfiguration(hostKeys: [hostKey], userAuthDelegate: RefuseEveryone())
    }
}

private final class NoUserAuthentication: NIOSSHClientUserAuthenticationDelegate {
    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        nextChallengePromise.succeed(nil)
    }
}

private final class AnyHostKey: NIOSSHClientServerAuthenticationDelegate {
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        validationCompletePromise.succeed(())
    }
}

private final class RefuseEveryone: NIOSSHServerUserAuthenticationDelegate {
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .publicKey }
    func requestReceived(request: NIOSSHUserAuthenticationRequest, responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        responsePromise.succeed(.failure)
    }
}
