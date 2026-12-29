#if os(macOS)
import Crypto
import NIOCore
import NIOEmbedded
@testable import NIOSSH
import XCTest

final class RekeyWriteQueueTests: XCTestCase {
    func testPeerCloseDropsOnlyThatChannelsWritesBeforeOutboundNewKeys() throws {
        try assertPeerClose(exhaustWindow: false)
    }

    func testWindowAdjustAndPeerCloseInOneReadDropTheStagedWrite() throws {
        try assertPeerClose(exhaustWindow: true)
    }

    private func assertPeerClose(exhaustWindow: Bool) throws {
        let loop = EmbeddedEventLoop()
        let trust = HeldRekeyAuthentication()
        let allocator = ByteBufferAllocator()
        let accepted = AcceptedChannels()
        let client = NIOSSHHandler(
            role: .client(.init(userAuthDelegate: SimplePasswordDelegate(username: "fixture", password: "fixture"),
                                serverAuthDelegate: trust)),
            allocator: allocator, inboundChildChannelInitializer: nil
        )
        var serverConfig = SSHServerConfiguration(hostKeys: [.init(ed25519Key: Curve25519.Signing.PrivateKey())],
                                                  userAuthDelegate: AcceptFixtureAuthentication())
        serverConfig.maximumPacketSize = 32_768
        let server = NIOSSHHandler(
            role: .server(serverConfig),
            allocator: allocator, inboundChildChannelInitializer: { channel, _ in
                accepted.channels.append(channel)
                return channel.setOption(ChannelOptions.autoRead, value: false)
            }
        )
        let clientTransport = EmbeddedChannel(handler: client, loop: loop)
        let serverTransport = EmbeddedChannel(handler: server, loop: loop)
        defer {
            trust.complete()
            _ = try? clientTransport.finish(acceptAlreadyClosed: true)
            _ = try? serverTransport.finish(acceptAlreadyClosed: true)
        }
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: 22)
        try clientTransport.connect(to: address).wait()
        try serverTransport.connect(to: address).wait()

        func pump() throws {
            for _ in 0..<32 {
                loop.run()
                var forwarded = false
                if let bytes = try clientTransport.readOutbound(as: ByteBuffer.self) {
                    try serverTransport.writeInbound(bytes)
                    forwarded = true
                }
                if let bytes = try serverTransport.readOutbound(as: ByteBuffer.self) {
                    try clientTransport.writeInbound(bytes)
                    forwarded = true
                }
                if !forwarded { return }
            }
            XCTFail("Fixture did not quiesce")
        }

        let first = loop.makePromise(of: Channel.self)
        let second = loop.makePromise(of: Channel.self)
        client.createChannel(first, channelType: .session, nil)
        client.createChannel(second, channelType: .session, nil)
        var firstChannel: Result<Channel, Error>?
        var secondChannel: Result<Channel, Error>?
        first.futureResult.whenComplete { firstChannel = $0 }
        second.futureResult.whenComplete { secondChannel = $0 }
        try pump()
        let closing = try XCTUnwrap(firstChannel).get()
        let surviving = try XCTUnwrap(secondChannel).get()
        XCTAssertEqual(accepted.channels.count, 2)

        if exhaustWindow {
            let chunkSize = 4096
            let chunk = SSHChannelData(type: .channel, data: .byteBuffer(allocator.buffer(repeating: 0, count: chunkSize)))
            for _ in 0..<(serverConfig.maximumPacketSize / chunkSize) {
                let write = closing.writeAndFlush(chunk)
                try pump()
                try write.wait()
            }
            XCTAssertFalse(closing.isWritable, "The first child's send window must be exhausted")
        }

        try server._rekey()
        try pump()
        XCTAssertNotNil(trust.pending, "Hold the client's outbound NEWKEYS while the server switches first")

        let data = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: "fixture")))
        let firstWrite = closing.writeAndFlush(data)
        let survivingWrite = surviving.writeAndFlush(data)
        var droppedWrite: Result<Void, Error>?
        var keptWrite: Result<Void, Error>?
        firstWrite.whenComplete { droppedWrite = $0 }
        survivingWrite.whenComplete { keptWrite = $0 }
        XCTAssertNil(droppedWrite)
        XCTAssertNil(keptWrite)

        let peer = try XCTUnwrap(accepted.channels.first)
        if exhaustWindow {
            let recipient = try closing.getOption(SSHChildChannelOptions.localChannelIdentifier).wait()
            let sender = try peer.getOption(SSHChildChannelOptions.localChannelIdentifier).wait()
            server.writeFromChildChannel(.channelWindowAdjust(.init(recipientChannel: recipient, bytesToAdd: 64)),
                                         channelID: sender, nil)
        }
        var peerClosed = false
        peer.closeFuture.whenSuccess { peerClosed = true }
        peer.close(promise: nil)
        if exhaustWindow {
            // Both protected packets must reach the child before channelReadComplete can forward the staged data.
            var coalesced = allocator.buffer(capacity: 128)
            var packetCount = 0
            while var packet = try serverTransport.readOutbound(as: ByteBuffer.self) {
                coalesced.writeBuffer(&packet)
                packetCount += 1
            }
            XCTAssertEqual(packetCount, 2, "Expected a WINDOW_ADJUST and a CLOSE")
            try clientTransport.writeInbound(coalesced)
        }
        try pump()
        XCTAssertThrowsError(try XCTUnwrap(droppedWrite).get()) { error in
            XCTAssertEqual(error as? ChannelError, .eof)
        }
        XCTAssertNil(keptWrite)

        trust.complete()
        try pump()
        XCTAssertNoThrow(try XCTUnwrap(keptWrite).get())
        XCTAssertTrue(surviving.isActive)
        XCTAssertTrue(peerClosed, "The peer received the close acknowledgement")
    }
}

/// Fixture ownership stays on the single EmbeddedEventLoop.
private final class AcceptedChannels: @unchecked Sendable {
    var channels: [Channel] = []
}

private final class HeldRekeyAuthentication: NIOSSHClientServerAuthenticationDelegate {
    private var first = true
    private(set) var pending: EventLoopPromise<Void>?

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        if self.first {
            self.first = false
            validationCompletePromise.succeed(())
        } else {
            self.pending = validationCompletePromise
        }
    }

    func complete() {
        let promise = self.pending
        self.pending = nil
        promise?.succeed(())
    }
}

private struct AcceptFixtureAuthentication: NIOSSHServerUserAuthenticationDelegate {
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }

    func requestReceived(request: NIOSSHUserAuthenticationRequest, responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        responsePromise.succeed(.success)
    }
}
#endif
