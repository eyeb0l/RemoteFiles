import XCTest
import Crypto
import Foundation
import NIOCore
import NIOSSH

/// `mlkem768x25519-sha256` as the vendored NIOSSH implements it, checked against an independent
/// server written here from draft-ietf-sshm-mlkem-hybrid-kex. `SFTPIntegrationTests` checks the
/// same exchange against OpenSSH. The package's macOS floor is older than CryptoKit's ML-KEM; the lanes
/// that run these tests use macOS 26 or later and iOS 27.
@available(macOS 26.0, iOS 26.0, *)
final class HybridKeyExchangeTests: XCTestCase {
    private static let sizes = ExpectedKeySizes(ivSize: 12, encryptionKeySize: 32, macKeySize: 0)
    private static let prefix = ByteBuffer(string: "V_C || V_S || I_C || I_S, written by the state machine")

    func testHybridIsTheFirstKeyExchangeOffered() throws {
        let first = try XCTUnwrap(Self.clientConfiguration().keyExchangeAlgorithms.first)
        XCTAssertEqual(first.keyExchangeAlgorithmNames, ["mlkem768x25519-sha256"])
        XCTAssertEqual(first.keyExchangeInitMessageId, 30)
        XCTAssertEqual(first.keyExchangeReplyMessageId, 31)
    }

    func testClientAndServerAgreeOnSessionAndMirroredKeys() throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        var client = try Self.hybrid().init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: nil)
        var server = try Self.hybrid().init(ourRole: .server(Self.serverConfiguration(hostKey)), previousSessionIdentifier: nil)

        let clientInit = client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator())
        XCTAssertEqual(clientInit.readableBytes, 1184 + 32)
        var serverBytes = Self.prefix
        let (serverResult, reply) = try server.completeKeyExchangeServerSide(
            clientKeyExchangeMessage: clientInit, serverHostKey: hostKey, initialExchangeBytes: &serverBytes,
            allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)
        XCTAssertEqual(reply.publicKey.readableBytes, 1088 + 32)
        var clientBytes = Self.prefix
        let clientResult = try client.receiveServerKeyExchangePayload(
            serverKeyExchangeMessage: reply, initialExchangeBytes: &clientBytes,
            allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)

        XCTAssertEqual(clientResult.sessionID, serverResult.sessionID)
        XCTAssertEqual(clientResult.sessionID.readableBytes, 32)
        XCTAssertEqual(clientResult.keys.outboundEncryptionKey, serverResult.keys.inboundEncryptionKey)
        XCTAssertEqual(clientResult.keys.inboundEncryptionKey, serverResult.keys.outboundEncryptionKey)
        XCTAssertEqual(clientResult.keys.initialOutboundIV, serverResult.keys.initialInboundIV)
        XCTAssertEqual(clientResult.keys.initialInboundIV, serverResult.keys.initialOutboundIV)
        XCTAssertNotEqual(clientResult.keys.outboundEncryptionKey, clientResult.keys.inboundEncryptionKey)
        XCTAssertEqual(clientResult.keys.initialOutboundIV.count, 12)
    }

    /// `K` is a 32-byte hash written as an SSH `string`. Written as an `mpint` instead, it would differ
    /// only when its first byte is zero (stripped) or has the top bit set (a zero byte added), so the
    /// independent server tries encapsulations until it reaches each case.
    func testSharedSecretIsEncodedAsAStringInTheExchangeHashAndKeys() throws {
        try assertIndependentServerAgrees(where: { $0 >= 0x80 })
        try assertIndependentServerAgrees(where: { $0 == 0 })
    }

    func testRekeyingKeepsTheFirstSessionIdentifier() throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let previous = ByteBuffer(bytes: Array(repeating: 7, count: 32))
        var client = try Self.hybrid().init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: previous)
        var server = try Self.hybrid().init(ourRole: .server(Self.serverConfiguration(hostKey)), previousSessionIdentifier: previous)
        var serverBytes = Self.prefix, clientBytes = Self.prefix
        let (serverResult, reply) = try server.completeKeyExchangeServerSide(
            clientKeyExchangeMessage: client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator()),
            serverHostKey: hostKey, initialExchangeBytes: &serverBytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)
        let clientResult = try client.receiveServerKeyExchangePayload(
            serverKeyExchangeMessage: reply, initialExchangeBytes: &clientBytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)
        XCTAssertEqual(clientResult.sessionID, previous)
        XCTAssertEqual(serverResult.sessionID, previous)
        XCTAssertEqual(clientResult.keys.outboundEncryptionKey, serverResult.keys.inboundEncryptionKey)
    }

    /// ML-KEM decapsulation never fails on a ciphertext of the right length; it yields an unrelated secret.
    /// The host's signature over the exchange hash is what then fails.
    func testTamperedCiphertextFailsTheHostSignature() throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        var client = try Self.hybrid().init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: nil)
        var server = try Self.hybrid().init(ourRole: .server(Self.serverConfiguration(hostKey)), previousSessionIdentifier: nil)
        var serverBytes = Self.prefix, clientBytes = Self.prefix
        var (_, reply) = try server.completeKeyExchangeServerSide(
            clientKeyExchangeMessage: client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator()),
            serverHostKey: hostKey, initialExchangeBytes: &serverBytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)
        var bytes = Array(reply.publicKey.readableBytesView)
        bytes[100] ^= 0x01
        reply.publicKey = ByteBuffer(bytes: bytes)
        XCTAssertThrowsError(try client.receiveServerKeyExchangePayload(
            serverKeyExchangeMessage: reply, initialExchangeBytes: &clientBytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes)) {
            XCTAssertEqual(($0 as? NIOSSHError)?.type, .invalidExchangeHashSignature)
        }
    }

    func testRepliesOfTheWrongLengthAreRejected() throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        for length in [0, 1088, 1088 + 31, 1088 + 33, 1184 + 32] {
            var client = try Self.hybrid().init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: nil)
            _ = client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator())
            let reply = try Self.reply(hostKey: hostKey, body: Array(repeating: 1, count: length), exchangeHash: SHA256.hash(data: [0]))
            var bytes = Self.prefix
            XCTAssertThrowsError(try client.receiveServerKeyExchangePayload(
                serverKeyExchangeMessage: reply, initialExchangeBytes: &bytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes),
                                 "\(length) bytes") {
                XCTAssertEqual(($0 as? NIOSSHError)?.type, .invalidSSHMessage)
            }
        }
    }

    func testClientMessagesOfTheWrongLengthAreRejected() throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        for length in [0, 32, 1184, 1184 + 31, 1184 + 33] {
            var server = try Self.hybrid().init(ourRole: .server(Self.serverConfiguration(hostKey)), previousSessionIdentifier: nil)
            var bytes = Self.prefix
            XCTAssertThrowsError(try server.completeKeyExchangeServerSide(
                clientKeyExchangeMessage: ByteBuffer(bytes: Array(repeating: 1, count: length)), serverHostKey: hostKey,
                initialExchangeBytes: &bytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes), "\(length) bytes") {
                XCTAssertEqual(($0 as? NIOSSHError)?.type, .invalidSSHMessage)
            }
        }
    }

    /// An X25519 point of small order makes the classical secret all zeros. OpenSSH refuses it, and so must we,
    /// even though the ML-KEM half would still be secret.
    func testAllZeroX25519SecretIsRejected() throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        var client = try Self.hybrid().init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: nil)
        let clientInit = Array(client.initiateKeyExchangeClientSide(allocator: ByteBufferAllocator()).readableBytesView)
        let encapsulation = try MLKEM768.PublicKey(rawRepresentation: clientInit.prefix(1184)).encapsulate()
        let reply = try Self.reply(hostKey: hostKey, body: Array(encapsulation.encapsulated) + Array(repeating: 0, count: 32),
                                   exchangeHash: SHA256.hash(data: [0]))
        var bytes = Self.prefix
        XCTAssertThrowsError(try client.receiveServerKeyExchangePayload(
            serverKeyExchangeMessage: reply, initialExchangeBytes: &bytes, allocator: ByteBufferAllocator(), expectedKeySizes: Self.sizes))
    }

    // MARK: - Independent server

    private func assertIndependentServerAgrees(where firstByteOfK: (UInt8) -> Bool,
                                               file: StaticString = #filePath, line: UInt = #line) throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        var client = try Self.hybrid().init(ourRole: .client(Self.clientConfiguration()), previousSessionIdentifier: nil)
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

        let reply = try Self.reply(hostKey: hostKey, body: serverReply, exchangeHash: exchangeHash)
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

    private static func reply(hostKey: NIOSSHPrivateKey, body: [UInt8], exchangeHash: SHA256.Digest) throws -> NIOSSHKeyExchangeServerReply {
        NIOSSHKeyExchangeServerReply(hostKey: hostKey.publicKey, publicKey: ByteBuffer(bytes: body),
                                     signature: try hostKey.sign(digest: exchangeHash))
    }

    // MARK: - Configuration

    private static func hybrid() throws -> NIOSSHKeyExchangeAlgorithmProtocol.Type {
        try XCTUnwrap(clientConfiguration().keyExchangeAlgorithms.first { $0.keyExchangeAlgorithmNames == ["mlkem768x25519-sha256"] })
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
