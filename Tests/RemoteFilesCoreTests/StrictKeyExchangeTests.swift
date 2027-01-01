#if os(macOS)
import Crypto
import NIOCore
import NIOEmbedded
@testable import NIOSSH
import XCTest

final class KeyboardInteractiveWireTests: XCTestCase {
    func testWireRoundTrips() throws {
        func check(_ message: SSHMessage, id: UInt8) throws -> ByteBuffer {
            var buffer = ByteBuffer()
            buffer.writeSSHMessage(message)
            let original = buffer
            XCTAssertEqual(buffer.getInteger(at: 0, as: UInt8.self), id)
            XCTAssertEqual(try buffer.readSSHMessage(), message)
            XCTAssertEqual(buffer.readableBytes, 0)
            return original
        }
        let request = try check(.userAuthRequest(.init(username: "reader", service: "ssh-connection", method: .keyboardInteractive)), id: 50)
        XCTAssertTrue(request.readableBytesView.suffix(28).elementsEqual(Array("keyboard-interactive".utf8) + Array(repeating: 0, count: 8)))
        let password = SSHMessage.userAuthRequest(.init(username: "reader", service: "ssh-connection", method: .password("fixture-secret")))
        XCTAssertFalse(String(describing: password).contains("fixture-secret"))
        let prompts: [NIOSSHKeyboardChallenge.Prompt] = [.init("Account?", echo: true), .init("Code?", echo: false)]
        for count in 0...2 {
            let challenge = NIOSSHKeyboardChallenge(name: "Sign in", instruction: "Continue", language: "en", prompts: Array(prompts.prefix(count)))
            _ = try check(.userAuthInfoRequest(challenge), id: 60)
            let responses = SSHMessage.userAuthInfoResponse(.init(values: Array(["reader", "example-code"].prefix(count))))
            _ = try check(responses, id: 61)
            XCTAssertFalse(String(describing: responses).contains("example-code"))
        }
    }

    func testRejectMalformedOrUnboundedFields() throws {
        func reject(_ original: ByteBuffer) {
            var buffer = original
            XCTAssertThrowsError(try buffer.readSSHMessage()) { error in
                XCTAssertEqual((error as? NIOSSHError)?.type, .invalidPacketFormat)
            }
            XCTAssertEqual(buffer.readerIndex, original.readerIndex)
        }
        var count = ByteBuffer()
        count.writeInteger(UInt8(61))
        count.writeInteger(UInt32.max)
        reject(count)
        let huge = String(repeating: "a", count: 2049)
        for challenge in [NIOSSHKeyboardChallenge(name: huge, instruction: "", prompts: []),
                          .init(name: "", instruction: "", prompts: Array(repeating: .init("?", echo: true), count: 9)),
                          .init(name: "", instruction: "", prompts: [.init(huge, echo: false)])] {
            var buffer = ByteBuffer()
            buffer.writeSSHMessage(.userAuthInfoRequest(challenge))
            reject(buffer)
        }
        var oversizedResponse = ByteBuffer()
        oversizedResponse.writeSSHMessage(.userAuthInfoResponse(.init(values: [huge])))
        reject(oversizedResponse)
        var truncated = ByteBuffer()
        truncated.writeSSHMessage(.userAuthInfoRequest(.init(name: "", instruction: "", prompts: [.init("?", echo: false)])))
        truncated.moveWriterIndex(to: truncated.writerIndex - 1)
        reject(truncated)
        var invalid = ByteBuffer()
        invalid.writeSSHMessage(.userAuthInfoResponse(.init(values: ["x"])))
        invalid.setInteger(UInt8.max, at: invalid.writerIndex - 1)
        reject(invalid)
    }
}

final class StrictKeyExchangeTests: XCTestCase {
    func testMarkersMustMatchByFamilyAndRole() {
        let client = SSHKeyExchangeStateMachine.strictClientMarkers
        let server = SSHKeyExchangeStateMachine.strictServerMarkers
        let negotiate = SSHKeyExchangeStateMachine.negotiatesStrictKeyExchange

        XCTAssertTrue(negotiate([client[0]], [server[0]]))
        XCTAssertTrue(negotiate([client[1]], [server[1]]))
        XCTAssertTrue(negotiate(client, [server[1]]))
        XCTAssertTrue(negotiate([client[0]], server))
        XCTAssertFalse(negotiate([client[0]], [server[1]]))
        XCTAssertFalse(negotiate([client[1]], [server[0]]))
        XCTAssertFalse(negotiate(client, client))
        XCTAssertFalse(negotiate(client, []))
    }

    func testIdentificationAndPreambleDoNotCountAsPackets() throws {
        var parser = SSHPacketParser(allocator: .init())
        var writer = SSHPacketSerializer()
        var bytes = ByteBuffer(string: "Fixture greeting\r\n")
        try writer.serialize(message: .version(Constants.version), to: &bytes)
        try writer.serialize(message: Self.kexInit, to: &bytes)
        try parser.append(bytes: &bytes)

        XCTAssertEqual(try parser.nextPacket(), .version(Constants.version))
        XCTAssertEqual(try parser.nextPacket(), Self.kexInit)
        XCTAssertNoThrow(try parser.validateStrictKeyExchangeStart())
    }

    func testStrictStartRequiresKEXINITAsTheFirstBinaryPacket() throws {
        var parser = SSHPacketParser(allocator: .init())
        var writer = SSHPacketSerializer()
        var bytes = ByteBufferAllocator().buffer(capacity: 4096)
        try writer.serialize(message: .version(Constants.version), to: &bytes)
        try writer.serialize(message: Self.debug, to: &bytes)
        try writer.serialize(message: Self.kexInit, to: &bytes)
        try parser.append(bytes: &bytes)

        XCTAssertEqual(try parser.nextPacket(), .version(Constants.version))
        XCTAssertEqual(try parser.nextPacket(), Self.debug)
        XCTAssertEqual(try parser.nextPacket(), Self.kexInit)
        XCTAssertThrowsError(try parser.validateStrictKeyExchangeStart())
    }

    func testStrictInitialValidationRefusesNonKEXAndCounterWrap() {
        XCTAssertThrowsError(try Self.debug.validateStrictInitialKeyExchange(sequenceNumber: 1))
        XCTAssertNoThrow(try SSHMessage.newKeys.validateStrictInitialKeyExchange(sequenceNumber: .max - 1))
        XCTAssertThrowsError(try SSHMessage.newKeys.validateStrictInitialKeyExchange(sequenceNumber: .max))
    }

    func testInitialMarkerFamilyControlsUnexpectedPacketHandling() throws {
        let serverMarkers = SSHKeyExchangeStateMachine.strictServerMarkers
        for marker: Substring? in [serverMarkers[0], serverMarkers[1], nil] {
            let loop = EmbeddedEventLoop()
            var connection = Self.clientConnection()
            var frame = ByteBuffer()
            try connection.processOutboundMessage(.version(Constants.version), buffer: &frame, allocator: .init(), loop: loop)

            var peer = SSHPacketSerializer()
            var input = ByteBuffer()
            try peer.serialize(message: .version("SSH-2.0-Fixture"), to: &input)
            var offer = try XCTUnwrap(Self.keyExchangeOffer)
            offer.keyExchangeAlgorithms += marker.map { [$0] } ?? []
            try peer.serialize(message: .keyExchange(offer), to: &input)
            try peer.serialize(message: Self.debug, to: &input)
            try connection.bufferInboundData(&input)

            guard case .emitMessage(let localOffer)? = try connection.processInboundMessage(allocator: .init(), loop: loop) else {
                return XCTFail("Expected the client's initial offer")
            }
            for message in localOffer {
                try connection.processOutboundMessage(message, buffer: &frame, allocator: .init(), loop: loop)
            }
            guard case .emitMessage? = try connection.processInboundMessage(allocator: .init(), loop: loop) else {
                return XCTFail("Expected a negotiated key exchange")
            }
            if marker == nil {
                guard case .noMessage? = try connection.processInboundMessage(allocator: .init(), loop: loop) else {
                    return XCTFail("Expected legacy DEBUG handling")
                }
            } else {
                XCTAssertThrowsError(try connection.processInboundMessage(allocator: .init(), loop: loop))
                XCTAssertTrue(connection.terminateIfStrictInitialKeyExchange())
                XCTAssertTrue(connection.disconnected)
            }
        }
    }

    func testWrongGuessConsumesOnlyOneCompleteMethodPacketBeforeDecoding() throws {
        var parser = try Self.initialParser()
        parser.strictKeyExchange = true
        parser.discardNextKeyExchangeGuess = true
        var guess = Self.packetWithType(34)
        var prefix = try XCTUnwrap(guess.readSlice(length: 5))
        try parser.append(bytes: &prefix)
        XCTAssertNil(try parser.nextPacket())
        XCTAssertTrue(parser.discardNextKeyExchangeGuess)
        try parser.append(bytes: &guess)
        XCTAssertNil(try parser.nextPacket())
        XCTAssertFalse(parser.discardNextKeyExchangeGuess)
        var extra = Self.packetWithType(34)
        try parser.append(bytes: &extra)
        XCTAssertThrowsError(try parser.nextPacket())
    }

    func testWrongGuessCannotConsumeNewKeys() throws {
        var parser = try Self.initialParser()
        parser.strictKeyExchange = true
        parser.discardNextKeyExchangeGuess = true
        var newKeys = Self.packetWithType(21)
        try parser.append(bytes: &newKeys)
        XCTAssertThrowsError(try parser.nextPacket())
    }

    func testServerAdvertisesStrictMarkersOnlyForTheInitialExchange() {
        let loop = EmbeddedEventLoop()
        let role = SSHConnectionRole.server(.init(hostKeys: [.init(ed25519Key: Curve25519.Signing.PrivateKey())],
                                                 userAuthDelegate: FixtureServerAuthentication()))
        let initial = SSHKeyExchangeStateMachine(allocator: .init(), loop: loop, role: role,
                                                remoteVersion: Constants.version, keyExchangeAlgorithms: role.keyExchangeAlgorithms,
                                                transportProtectionSchemes: role.transportProtectionSchemes,
                                                previousSessionIdentifier: nil)
        let rekey = SSHKeyExchangeStateMachine(allocator: .init(), loop: loop, role: role,
                                              remoteVersion: Constants.version, keyExchangeAlgorithms: role.keyExchangeAlgorithms,
                                              transportProtectionSchemes: role.transportProtectionSchemes,
                                              previousSessionIdentifier: ByteBuffer(string: "session identifier"))

        XCTAssertEqual(initial.createKeyExchangeMessage().keyExchangeAlgorithms,
                       rekey.createKeyExchangeMessage().keyExchangeAlgorithms + SSHKeyExchangeStateMachine.strictServerMarkers)
        XCTAssertTrue(rekey.createKeyExchangeMessage().keyExchangeAlgorithms.allSatisfy { !$0.hasPrefix("kex-strict-") })
    }

    func testUnrecognizedPacketUsesTheNewReceiveSequence() throws {
        var parser = try Self.initialParser()
        parser.strictKeyExchange = true
        var newKeys = Self.packetWithType(21)
        try parser.append(bytes: &newKeys)
        XCTAssertEqual(try parser.nextPacket(), .newKeys)

        let protection = try SequenceRecordingAESGCM(fixtureKey: 1)
        parser.addEncryption(protection)
        var bytes = ByteBufferAllocator().buffer(capacity: 64)
        try protection.encryptPacket(.init(message: Self.debug), to: &bytes, sequenceNumber: 0)
        protection.substituteUnrecognizedType = true
        try parser.append(bytes: &bytes)
        XCTAssertEqual(try parser.nextPacket(), .unrecognizedPacket(sequenceNumber: 0))
    }

    func testUnimplementedWaitsForLocalNewKeysWhenThePeerSwitchesFirst() throws {
        let loop = EmbeddedEventLoop()
        let allocator = ByteBufferAllocator()
        let hostAuthentication = HeldFixtureHostAuthentication()
        var clientConfig = SSHClientConfiguration(userAuthDelegate: SimplePasswordDelegate(username: "fixture", password: "fixture"),
                                                  serverAuthDelegate: hostAuthentication)
        clientConfig.transportProtectionSchemes = [UnrecognizedFixtureAESGCM.self]
        var client = SSHConnectionStateMachine(role: .client(clientConfig))
        let serverConfig = SSHServerConfiguration(hostKeys: [.init(ed25519Key: Curve25519.Signing.PrivateKey())],
                                                  userAuthDelegate: FixtureServerAuthentication())
        var server = SSHConnectionStateMachine(role: .server(serverConfig))

        func send(_ messages: SSHMultiMessage, from connection: inout SSHConnectionStateMachine) throws -> ByteBuffer {
            var bytes = allocator.buffer(capacity: 4096)
            for message in messages {
                try connection.processOutboundMessage(message, buffer: &bytes, allocator: allocator, loop: loop)
            }
            return bytes
        }
        func feed(_ bytes: ByteBuffer, to connection: inout SSHConnectionStateMachine) throws
            -> SSHConnectionStateMachine.StateMachineInboundProcessResult?
        {
            var bytes = bytes
            try connection.bufferInboundData(&bytes)
            return try connection.processInboundMessage(allocator: allocator, loop: loop)
        }

        let clientVersion = try send(SSHMultiMessage(.version(Constants.version)), from: &client)
        let serverVersion = try send(SSHMultiMessage(.version(Constants.version)), from: &server)
        guard case .emitMessage(let clientOffer)? = try feed(serverVersion, to: &client),
              case .emitMessage(let serverOffer)? = try feed(clientVersion, to: &server) else {
            return XCTFail("Expected both initial proposals")
        }
        let clientProposal = try send(clientOffer, from: &client)
        let serverProposal = try send(serverOffer, from: &server)
        guard case .noMessage? = try feed(clientProposal, to: &server),
              case .emitMessage(let methodInit)? = try feed(serverProposal, to: &client) else {
            return XCTFail("Expected the client method packet")
        }
        let clientMethod = try send(methodInit, from: &client)
        guard case .emitMessage(let replyAndNewKeys)? = try feed(clientMethod, to: &server) else {
            return XCTFail("Expected the server reply and NEWKEYS")
        }
        let serverReply = try send(replyAndNewKeys, from: &server)
        guard case .possibleFutureMessage? = try feed(serverReply, to: &client),
              case .noMessage? = try client.processInboundMessage(allocator: allocator, loop: loop) else {
            return XCTFail("Expected the peer direction to switch before local NEWKEYS")
        }
        let unknown = try send(SSHMultiMessage(Self.debug), from: &server)
        guard case .noMessage? = try feed(unknown, to: &client) else {
            hostAuthentication.promise?.succeed(())
            return XCTFail("The reply must wait until the local direction switches")
        }
        try XCTUnwrap(hostAuthentication.promise).succeed(())
        let clientNewKeys = try send(SSHMultiMessage(.newKeys), from: &client)
        guard case .noMessage? = try feed(clientNewKeys, to: &server) else {
            return XCTFail("Expected local NEWKEYS before the reply")
        }
        XCTAssertThrowsError(try server.processInboundMessage(allocator: allocator, loop: loop)) { error in
            XCTAssertEqual((error as? NIOSSHError)?.type, .remotePeerDoesNotSupportMessage)
            XCTAssertEqual(String(describing: error), "NIOSSHError.remotePeerDoesNotSupportMessage: Sequence Number: 0")
        }
    }

    func testPacketHeadersGrowAFullOutputBuffer() throws {
        var writer = SSHPacketSerializer()
        var bytes = ByteBufferAllocator().buffer(capacity: 16)
        try writer.serialize(message: .version(Constants.version), to: &bytes)
        bytes.writeRepeatingByte(0, count: bytes.capacity - bytes.writerIndex)
        let cleartextOffset = bytes.writerIndex
        try writer.serialize(message: .newKeys, to: &bytes)
        XCTAssertGreaterThan(bytes.writerIndex, cleartextOffset + 5)

        writer.addEncryption(try SequenceRecordingAESGCM(fixtureKey: 1))
        bytes.writeRepeatingByte(0, count: bytes.capacity - bytes.writerIndex)
        let encryptedOffset = bytes.writerIndex
        try writer.serialize(message: Self.debug, to: &bytes)
        XCTAssertGreaterThan(bytes.writerIndex, encryptedOffset + 5)
    }

    private static func clientConnection() -> SSHConnectionStateMachine {
        .init(role: .client(.init(userAuthDelegate: SimplePasswordDelegate(username: "fixture", password: "fixture"),
                                 serverAuthDelegate: FixtureHostAuthentication())))
    }

    private static func initialParser() throws -> SSHPacketParser {
        var parser = SSHPacketParser(allocator: .init())
        var writer = SSHPacketSerializer()
        var bytes = ByteBuffer()
        try writer.serialize(message: .version(Constants.version), to: &bytes)
        try writer.serialize(message: Self.kexInit, to: &bytes)
        try parser.append(bytes: &bytes)
        _ = try parser.nextPacket()
        _ = try parser.nextPacket()
        return parser
    }

    private static func packetWithType(_ type: UInt8) -> ByteBuffer {
        var buffer = ByteBuffer()
        buffer.writeInteger(UInt32(12))
        buffer.writeInteger(UInt8(10))
        buffer.writeInteger(type)
        buffer.writeRepeatingByte(0, count: 10)
        return buffer
    }

    private static var keyExchangeOffer: SSHMessage.KeyExchangeMessage? {
        if case .keyExchange(let offer) = Self.kexInit { return offer }
        return nil
    }

    func testStrictResetsPacketSequencesAtInitialAndLaterNewKeys() throws {
        try assertSequences(strict: true, first: [0, 1, 2], next: [0])
    }

    func testLegacyKeepsPacketSequencesAtInitialAndLaterNewKeys() throws {
        try assertSequences(strict: false, first: [2, 3, 4], next: [5])
    }

    private func assertSequences(strict: Bool, first: [UInt32], next: [UInt32]) throws {
        var parser = SSHPacketParser(allocator: .init())
        var writer = SSHPacketSerializer()
        var bytes = ByteBufferAllocator().buffer(capacity: 4096)
        try writer.serialize(message: .version(Constants.version), to: &bytes)
        try writer.serialize(message: Self.kexInit, to: &bytes)
        writer.strictKeyExchange = strict
        try writer.serialize(message: .newKeys, to: &bytes)

        let firstProtection = try SequenceRecordingAESGCM(fixtureKey: 1)
        writer.addEncryption(firstProtection)
        try writer.serialize(message: Self.debug, to: &bytes)
        try writer.serialize(message: Self.kexInit, to: &bytes)
        try writer.serialize(message: .newKeys, to: &bytes)

        let nextProtection = try SequenceRecordingAESGCM(fixtureKey: 2)
        writer.addEncryption(nextProtection)
        try writer.serialize(message: Self.debug, to: &bytes)

        // All the packets arrive in one read, so the receiver must change protection and sequence
        // before consuming the next buffered packet. The sender has already changed both twice.
        try parser.append(bytes: &bytes)
        XCTAssertEqual(try parser.nextPacket(), .version(Constants.version))
        XCTAssertEqual(try parser.nextPacket(), Self.kexInit)
        parser.strictKeyExchange = strict
        XCTAssertEqual(try parser.nextPacket(), .newKeys)
        parser.addEncryption(firstProtection)
        XCTAssertEqual(try parser.nextPacket(), Self.debug)
        XCTAssertEqual(try parser.nextPacket(), Self.kexInit)
        XCTAssertEqual(try parser.nextPacket(), .newKeys)
        parser.addEncryption(nextProtection)
        XCTAssertEqual(try parser.nextPacket(), Self.debug)
        XCTAssertNil(try parser.nextPacket())

        XCTAssertEqual(firstProtection.sent, first)
        XCTAssertEqual(firstProtection.received, first)
        XCTAssertEqual(nextProtection.sent, next)
        XCTAssertEqual(nextProtection.received, next)
    }

    private static let debug = SSHMessage.debug(.init(alwaysDisplay: false, message: "Fixture", language: ""))
    private static let kexInit = SSHMessage.keyExchange(.init(
        cookie: ByteBuffer(repeating: 0, count: 16),
        keyExchangeAlgorithms: ["curve25519-sha256"], serverHostKeyAlgorithms: ["ssh-ed25519"],
        encryptionAlgorithmsClientToServer: ["aes128-gcm@openssh.com"], encryptionAlgorithmsServerToClient: ["aes128-gcm@openssh.com"],
        macAlgorithmsClientToServer: ["hmac-sha2-256"], macAlgorithmsServerToClient: ["hmac-sha2-256"],
        compressionAlgorithmsClientToServer: ["none"], compressionAlgorithmsServerToClient: ["none"],
        languagesClientToServer: [], languagesServerToClient: [], firstKexPacketFollows: false
    ))
}

/// AES-GCM authenticates each packet without using its SSH sequence number. Record the actual
/// sequence parameter as well as authenticating the packet with the bundled protection.
private class SequenceRecordingAESGCM: NIOSSHTransportProtection {
    static let cipherName = AES128GCMOpenSSHTransportProtection.cipherName
    static let macNames = AES128GCMOpenSSHTransportProtection.macNames
    static let cipherBlockSize = AES128GCMOpenSSHTransportProtection.cipherBlockSize
    private let aes: AES128GCMOpenSSHTransportProtection
    private(set) var sent: [UInt32] = []
    private(set) var received: [UInt32] = []
    var substituteUnrecognizedType = false
    class var substitutesFixtureDebug: Bool { false }
    var macBytes: Int { self.aes.macBytes }

    convenience init(fixtureKey: UInt8) throws {
        let key = SymmetricKey(data: [UInt8](repeating: fixtureKey, count: 16))
        let iv = [UInt8](repeating: 0, count: 12)
        try self.init(initialKeys: .init(initialInboundIV: iv, initialOutboundIV: iv,
                                        inboundEncryptionKey: key, outboundEncryptionKey: key,
                                        inboundMACKey: key, outboundMACKey: key), mac: nil)
    }

    required init(initialKeys: NIOSSHSessionKeys, mac: String?) throws {
        self.aes = try AES128GCMOpenSSHTransportProtection(initialKeys: initialKeys, mac: mac)
    }

    static func keySizes(forMac mac: String?) throws -> ExpectedKeySizes {
        try AES128GCMOpenSSHTransportProtection.keySizes(forMac: mac)
    }

    func updateKeys(_ newKeys: NIOSSHSessionKeys) throws { try self.aes.updateKeys(newKeys) }
    func decryptFirstBlock(_ source: inout ByteBuffer) throws { try self.aes.decryptFirstBlock(&source) }

    func decryptAndVerifyRemainingPacket(_ source: inout ByteBuffer, sequenceNumber: UInt32) throws -> ByteBuffer {
        var packet = try self.aes.decryptAndVerifyRemainingPacket(&source, sequenceNumber: sequenceNumber)
        self.received.append(sequenceNumber)
        if self.substituteUnrecognizedType || (Self.substitutesFixtureDebug && packet.readableBytesView.first == SSHMessage.DebugMessage.id) {
            packet.setInteger(UInt8(69), at: packet.readerIndex)
        }
        return packet
    }

    func encryptPacket(_ packet: NIOSSHEncryptablePayload, to outboundBuffer: inout ByteBuffer, sequenceNumber: UInt32) throws {
        try self.aes.encryptPacket(packet, to: &outboundBuffer, sequenceNumber: sequenceNumber)
        self.sent.append(sequenceNumber)
    }
}

private struct FixtureHostAuthentication: NIOSSHClientServerAuthenticationDelegate {
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        validationCompletePromise.succeed(())
    }
}

private struct FixtureServerAuthentication: NIOSSHServerUserAuthenticationDelegate {
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .publicKey }

    func requestReceived(request: NIOSSHUserAuthenticationRequest, responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        responsePromise.succeed(.failure)
    }
}

private final class HeldFixtureHostAuthentication: NIOSSHClientServerAuthenticationDelegate {
    var promise: EventLoopPromise<Void>?

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        self.promise = validationCompletePromise
    }
}

private final class UnrecognizedFixtureAESGCM: SequenceRecordingAESGCM {
    override class var substitutesFixtureDebug: Bool { true }
}
#endif
