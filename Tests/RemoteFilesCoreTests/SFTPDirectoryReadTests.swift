import XCTest
import Foundation
import Crypto
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import Citadel
import Logging
@testable import RemoteFilesCore

/// Pipelined READDIR against an in-process SSH server whose SFTP subsystem is a scripted fake.
/// The fake can hold requests to measure how many are in flight, answer them out of order,
/// rewind or fail after EOF, and fail or misanswer a chosen READDIR.
final class SFTPDirectoryReadTests: XCTestCase {
    private let thousand = (0..<1000).map { "entry-\($0).txt" }

    func testPipelinedListingIsCompleteAndOrderedAndBounded() async throws {
        let recorder = try await list(FakeDirectory(entries: thousand, batch: 7, holdMilliseconds: 20), concurrentReads: 8) { names in
            XCTAssertEqual(names, self.thousand)
        }
        XCTAssertEqual(recorder.maxHeld, 8, "The first window fills the bound and never exceeds it")
        XCTAssertLessThanOrEqual(recorder.readdirs, 143 + 8, "143 batches, one EOF, and at most seven surplus reads")
        XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, 1)
        XCTAssertEqual(recorder.requests.last, "close")
    }

    func testSmallFolderNeedsOneReadRoundTripAndClosesBehindSurplusReads() async throws {
        let recorder = try await list(FakeDirectory(entries: [".", "..", "a"], holdMilliseconds: 20), concurrentReads: 8) { names in
            XCTAssertEqual(names, [".", "..", "a"])
        }
        // The window is topped up only once half of it has been answered, so nothing follows the first.
        XCTAssertEqual(recorder.requests, ["opendir"] + Array(repeating: "readdir", count: 8) + ["close"])
        XCTAssertEqual(recorder.rounds, 2, "One round answers the window; CLOSE takes the next")
    }

    func testSequentialReadingKeepsOneRequestInFlight() async throws {
        let recorder = try await list(FakeDirectory(entries: thousand, batch: 100, holdMilliseconds: 5), concurrentReads: 1) { names in
            XCTAssertEqual(names, self.thousand)
        }
        XCTAssertEqual(recorder.maxHeld, 1)
        XCTAssertEqual(recorder.readdirs, 11, "Ten batches and one EOF, as upstream")
        XCTAssertEqual(recorder.requests, ["opendir"] + Array(repeating: "readdir", count: 11) + ["close"])
    }

    func testServerAnsweringEachRequestInTurnListsSmallAndEmptyFolders() async throws {
        for entries in [[], [".", "..", "a"], thousand] {
            let recorder = try await list(FakeDirectory(entries: entries), concurrentReads: 8) { names in
                XCTAssertEqual(names, entries)
            }
            XCTAssertEqual(recorder.requests.last, "close")
            XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, 1)
        }
    }

    func testOutOfOrderServerLosesAndRepeatsNothing() async throws {
        // Held requests are answered last-first, so later READDIRs take earlier batches and some
        // names arrive after an earlier request's EOF unless the batch count divides evenly by the window.
        for batch in [7, 11, 13] {
            try await list(FakeDirectory(entries: thousand, batch: batch, holdMilliseconds: 20, reverseHeld: true), concurrentReads: 8) { names in
                XCTAssertEqual(names.count, 1000)
                XCTAssertEqual(Set(names), Set(self.thousand))
            }
        }
    }

    func testRewindingOrRejectingReadsAfterEOFDoesNotRepeatOrFail() async throws {
        for entries in [[".", "..", "a"], thousand] {
            try await list(FakeDirectory(entries: entries, batch: 100, rewindAfterEOF: true), concurrentReads: 8) { names in
                XCTAssertEqual(names, entries)
            }
            try await list(FakeDirectory(entries: entries, batch: 100, statusAfterEOF: 4), concurrentReads: 8) { names in
                XCTAssertEqual(names, entries)
            }
        }
    }

    func testReadErrorFailsListingAfterDrainingAndClosing() async throws {
        let recorder = try await list(FakeDirectory(entries: thousand, batch: 50, holdMilliseconds: 10, failingReaddir: 4, failureCode: 3),
                                      concurrentReads: 8) { _ in XCTFail("A failed READDIR must fail the listing") } failure: { error in
            XCTAssertEqual((error as? SFTPMessage.Status)?.errorCode, .permissionDenied)
        }
        XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, 1)
        XCTAssertEqual(recorder.requests.last, "close", "Every READDIR is answered before CLOSE is sent")
        XCTAssertLessThan(recorder.readdirs, 20, "No new READDIR is issued after the failure")
    }

    func testUnexpectedReadResponseFailsListingAndCloses() async throws {
        let recorder = try await list(FakeDirectory(entries: thousand, batch: 100, invalidReaddir: 2), concurrentReads: 8) { _ in
            XCTFail("A HANDLE answer to READDIR must fail the listing")
        } failure: { error in
            guard case SFTPError.invalidResponse = error else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertEqual(recorder.requests.last, "close")
    }

    /// A server with nothing left to list answers EOF. One that answers each READDIR with no names
    /// instead moved no limit and had its window refilled, so the listing never ended.
    func testReadRepliesWithoutNamesFailTheListingInsteadOfKeepingItRunning() async throws {
        let recorder = try await list(FakeDirectory(entries: ["a", "b", "c"], batch: 1, emptyReaddirFrom: 2), concurrentReads: 8) { _ in
            XCTFail("A NAME answer with no names must fail the listing")
        } failure: { error in
            guard case SFTPError.invalidResponse = error else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertEqual(recorder.requests.last, "close")
        XCTAssertLessThan(recorder.readdirs, 20, "No new READDIR is issued after the empty answer")
    }

    /// A server may send lines before its identification string (RFC 4253, section 4.2). Only that
    /// string goes into the key-exchange hash; with the lines included, the host's signature never verifies.
    func testLinesBeforeTheServersVersionStringDoNotBreakKeyExchange() async throws {
        let notice = "This host is monitored.\r\nSecond line, without a carriage return\n"
        let recorder = try await list(FakeDirectory(entries: ["a", "b"], linesBeforeVersion: notice), concurrentReads: 8) { names in
            XCTAssertEqual(names, ["a", "b"])
        }
        XCTAssertEqual(recorder.requests.last, "close")
    }

    func testCloseFailureFailsListing() async throws {
        try await list(FakeDirectory(entries: ["a"], closeStatus: 4), concurrentReads: 8) { _ in
            XCTFail("A failed CLOSE must fail the listing so the caller retires the channel")
        } failure: { error in
            XCTAssertEqual((error as? SFTPMessage.Status)?.errorCode, .failure)
        }
    }

    func testDeferredCloseReturnsAtOnceAndHandsOverAFailure() async throws {
        for (status, succeeds) in [(UInt32(0), true), (UInt32(4), false)] {
            let server = try await FakeSFTPServer.start(FakeDirectory(entries: ["a"], closeStatus: status))
            let client = try await server.connect()
            let sftp = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
            let closes = LockedList<EventLoopFuture<Void>>(), batches = LockedList<[String]>()
            let returned = try await sftp.listDirectory(atPath: "/fake", resolvingPath: false, concurrentReads: 8, onBatch: { batches.add($0.map(\.filename)) },
                                                        deferringClose: { closes.add($0) })
            XCTAssertTrue(returned.isEmpty, "Batches went to the caller, not into a second copy")
            XCTAssertEqual(batches.values.flatMap { $0 }, ["a"])
            let close = try XCTUnwrap(closes.values.first)
            XCTAssertEqual(closes.values.count, 1)
            do {
                try await close.get()
                XCTAssertTrue(succeeds)
            } catch {
                XCTAssertFalse(succeeds, "A failed CLOSE must reach the caller so it retires the channel")
            }
            XCTAssertEqual(server.recorder.requests.filter { $0 == "close" }.count, 1)
            try await client.close()
            try await server.stop()
        }
    }

    func testBatchesHoldEveryNameOnceEvenFromAServerThatRewinds() async throws {
        for directory in [FakeDirectory(entries: thousand, batch: 7, holdMilliseconds: 10),
                          FakeDirectory(entries: thousand, batch: 50, holdMilliseconds: 10, reverseHeld: true),
                          FakeDirectory(entries: thousand, batch: 50, rewindAfterEOF: true)] {
            let server = try await FakeSFTPServer.start(directory)
            let client = try await server.connect()
            let sftp = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
            let batches = LockedList<[String]>()
            _ = try await sftp.listDirectory(atPath: "/fake", resolvingPath: false, concurrentReads: 8, onBatch: { batches.add($0.map(\.filename)) })
            let names = batches.values.flatMap { $0 }
            XCTAssertEqual(names.count, 1_000)
            XCTAssertEqual(Set(names), Set(thousand))
            try await client.close()
            try await server.stop()
        }
    }

    func testAFailingBatchHandlerStopsTheListingAndStillCloses() async throws {
        struct Refused: Error {}
        let server = try await FakeSFTPServer.start(FakeDirectory(entries: thousand, batch: 10, holdMilliseconds: 5))
        let client = try await server.connect()
        let sftp = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
        do {
            _ = try await sftp.listDirectory(atPath: "/fake", resolvingPath: false, concurrentReads: 8, onBatch: { _ in throw Refused() })
            XCTFail("The handler's failure must end the listing")
        } catch is Refused {}
        XCTAssertEqual(server.recorder.requests.last, "close")
        XCTAssertLessThan(server.recorder.readdirs, 30, "No more were asked for")
        try await client.close()
        try await server.stop()
    }

    func testCancellationStopsReadingAndCloses() async throws {
        let server = try await FakeSFTPServer.start(FakeDirectory(entries: thousand, batch: 10, holdMilliseconds: 500))
        let client = try await server.connect()
        let sftp = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
        let task = Task { try await sftp.listDirectory(atPath: "/fake", resolvingPath: false, concurrentReads: 8) }
        // Cancel while the first window is held, before any batch has been answered.
        while server.recorder.readdirs < 8 { try await Task.sleep(nanoseconds: 5_000_000) }
        task.cancel()
        do { _ = try await task.value; XCTFail("A cancelled listing must not succeed") }
        catch { XCTAssertTrue(error is CancellationError, "Expected cancellation, got \(error)") }
        XCTAssertEqual(server.recorder.requests.last, "close")
        XCTAssertEqual(server.recorder.readdirs, 8, "Only the first window was issued")
        try await client.close()
        try await server.stop()
    }

    /// After login nothing waited on Citadel's handshake promise, so a transport error went nowhere:
    /// the connection stayed open, its requests never finished, and every later read was kept.
    func testAPacketThatFailsToDecryptAfterLoginClosesTheConnection() async throws {
        let server = try await FakeSFTPServer.start(FakeDirectory(entries: thousand, batch: 10, holdMilliseconds: 120_000))
        addTeardownBlock { try? await server.stop() }
        let client = try await server.connect()
        addTeardownBlock { try? await client.close() }
        let sftp = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
        let listing = Task { try await sftp.listDirectory(atPath: "/fake", resolvingPath: false, concurrentReads: 4) }
        addTeardownBlock { listing.cancel() }
        let outcome = Task { () -> Error? in
            do { _ = try await listing.value; return nil } catch { return error }
        }
        // The requests are held by the server, so only the connection closing can end them.
        while server.recorder.readdirs < 4 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(client.isConnected)
        server.corruptWire()
        let deadline = ContinuousClock.now + .seconds(30)
        while client.isConnected, ContinuousClock.now < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        guard !client.isConnected else {
            return XCTFail("The connection stayed open after a packet that cannot be authenticated")
        }
        let failure = await outcome.value
        XCTAssertNotNil(failure, "The request waiting on the connection fails rather than hanging")
    }

    func testChannelsTheServerOpensAreRefusedAndTheConnectionStaysUsable() async throws {
        let server = try await FakeSFTPServer.start(FakeDirectory(entries: ["a"]))
        addTeardownBlock { try? await server.stop() }
        let client = try await server.connect()
        addTeardownBlock { try? await client.close() }
        let sftp = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: 1)
        for type in [SSHChannelType.session,
                     .directTCPIP(.init(targetHost: "127.0.0.1", targetPort: 1, originatorAddress: address)),
                     .forwardedTCPIP(.init(listeningHost: "127.0.0.1", listeningPort: 1, originatorAddress: address))] {
            do {
                _ = try await server.openChannel(type)
                XCTFail("The client accepted a channel the server opened: \(type)")
            } catch let error as NIOSSHError {
                XCTAssertEqual(error.type, .channelSetupRejected, "\(type)")
            }
        }
        let names = try await sftp.listDirectory(atPath: "/fake", resolvingPath: false).flatMap(\.components).map(\.filename)
        XCTAssertEqual(names, ["a"])
    }

    func testEntryLimitDrainsOutstandingReadsAndCloses() async throws {
        let recorder = try await list(
            FakeDirectory(entries: thousand, batch: 3, holdMilliseconds: 10),
            concurrentReads: 8,
            maximumEntries: 5
        ) { _ in
            XCTFail("An oversized listing must not be returned")
        } failure: { error in
            guard case SFTPError.directoryListingEntryLimitExceeded(5) = error else {
                return XCTFail("Unexpected \(error)")
            }
        }
        XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, 1)
        XCTAssertEqual(recorder.requests.last, "close")
        XCTAssertLessThanOrEqual(recorder.readdirs, 9, "The client must stop refilling after the limit is crossed")
    }

    func testMetadataLimitDrainsOutstandingReadsAndCloses() async throws {
        let oversized = String(repeating: "x", count: 4_096)
        let recorder = try await list(
            FakeDirectory(entries: ["a", oversized], batch: 1, holdMilliseconds: 10),
            concurrentReads: 4,
            maximumMetadataBytes: 1_024
        ) { _ in
            XCTFail("An oversized listing must not be returned")
        } failure: { error in
            guard case SFTPError.directoryListingMetadataLimitExceeded(1_024) = error else {
                return XCTFail("Unexpected \(error)")
            }
        }
        XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, 1)
        XCTAssertEqual(recorder.requests.last, "close")
    }

    /// The server chooses every name and the path that goes in front of each, so both are bounded
    /// before anything is kept.
    func testAListingRefusesAnOverlongNameAndMoreNameBytesThanItMayKeep() throws {
        func component(_ name: String) -> SFTPPathComponent { .init(filename: name, longname: "", attributes: .none) }
        let longest = String(repeating: "n", count: 4_096)
        let entries = CollectedEntries(nameLimit: 4_096, retainedLimit: 1_024 * 1_024)
        XCTAssertEqual(try entries.add([component("."), component(".."), component(longest)], in: "/srv").map(\.path), ["/srv/" + longest])
        XCTAssertThrowsError(try entries.add([component(longest + "n")], in: "/srv")) { error in
            guard case RemoteFileError.listingTooLarge = error else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertEqual(entries.entries.count, 1, "The refused name is not kept")

        // Each entry keeps its name twice, once inside its path, and the folder's path once.
        let folder = "/" + String(repeating: "d", count: 99)
        let exact = CollectedEntries(nameLimit: 4_096, retainedLimit: 3 * (2 * 10 + 101))
        let names = ["aaaaaaaaaa", "bbbbbbbbbb", "cccccccccc"]
        XCTAssertEqual(try exact.add(names.map(component), in: folder).count, 3)
        XCTAssertEqual(exact.entries.reduce(0) { $0 + $1.nameBytes }, 3 * (2 * 10 + 101))
        XCTAssertThrowsError(try exact.add([component("d")], in: folder)) { error in
            guard case RemoteFileError.listingTooLarge = error else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertEqual(SFTPRemoteFileService.directoryNameLimit, 4_096)
        XCTAssertLessThan(SFTPRemoteFileService.walkMetadataLimit, SFTPRemoteFileService.directoryMetadataLimit)
    }

    func testRejectsZeroAndOversizedSFTPPacketLengths() async throws {
        for length in [UInt32(0), UInt32(1_048_577)] {
            let server = try await FakeSFTPServer.start(FakeDirectory(entries: [], invalidInitialPacketLength: length))
            let client = try await server.connect()
            let started = Date()
            let watchdog = Task {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                try? await client.close()
            }
            do {
                _ = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
                XCTFail("Packet length \(length) must be rejected")
            } catch {
                // The decoder error closes the subsystem channel, which fails initialization.
            }
            watchdog.cancel()
            XCTAssertLessThan(Date().timeIntervalSince(started), 1, "The length prefix must be rejected immediately")
            try? await client.close()
            try await server.stop()
        }
    }

    func testOpenFileAttributesUseHandleBasedFstat() async throws {
        let server = try await FakeSFTPServer.start(FakeDirectory(entries: [], fileSize: 42))
        addTeardownBlock { try? await server.stop() }
        let client = try await server.connect()
        addTeardownBlock { try? await client.close() }
        let sftp = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
        let file = try await sftp.openFile(filePath: "/fake/file", flags: .read)
        addTeardownBlock {
            if file.isActive { try? await file.close() }
        }
        let attributes = try await file.sendReadAttributes().get()
        XCTAssertEqual(attributes.size, 42)
        try await file.close()
        XCTAssertEqual(server.recorder.requests, ["open", "fstat", "close"])
    }

    @discardableResult
    private func list(_ directory: FakeDirectory, concurrentReads: Int,
                      maximumEntries: Int = 10_000,
                      maximumMetadataBytes: Int = 16 * 1024 * 1024,
                      success: ([String]) -> Void,
                      failure: ((Error) -> Void)? = nil) async throws -> FakeRecorder {
        let server = try await FakeSFTPServer.start(directory)
        let client = try await server.connect()
        let sftp = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
        do {
            let groups = try await sftp.listDirectory(
                atPath: "/fake",
                resolvingPath: false,
                concurrentReads: concurrentReads,
                maximumEntries: maximumEntries,
                maximumMetadataBytes: maximumMetadataBytes
            )
            success(groups.flatMap(\.components).map(\.filename))
            if failure != nil { XCTFail("Listing unexpectedly succeeded") }
        } catch {
            guard let failure else { throw error }
            failure(error)
        }
        try await client.close()
        try await server.stop()
        return server.recorder
    }
}

private struct FakeDirectory: Sendable {
    var entries: [String]
    var batch = 100
    /// Zero answers each READDIR on arrival; otherwise requests are held this long, then answered together.
    var holdMilliseconds: Int64 = 0
    var reverseHeld = false
    var rewindAfterEOF = false
    var statusAfterEOF: UInt32?
    var failingReaddir: Int?
    var failureCode: UInt32 = 4
    var invalidReaddir: Int?
    /// From this READDIR on, each is answered with a NAME that carries no names.
    var emptyReaddirFrom: Int?
    /// Sent before the server's identification string, as a TCP wrapper or an appliance may.
    var linesBeforeVersion = ""
    var closeStatus: UInt32 = 0
    var invalidInitialPacketLength: UInt32?
    var fileSize: UInt64 = 0
}

private final class FakeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [String] = []
    private var _maxHeld = 0
    private var _rounds = 0
    var requests: [String] { lock.lock(); defer { lock.unlock() }; return _requests }
    /// Most READDIRs held together, i.e. in flight from the client at once.
    var maxHeld: Int { lock.lock(); defer { lock.unlock() }; return _maxHeld }
    /// Times held requests were answered: each is one client round trip.
    var rounds: Int { lock.lock(); defer { lock.unlock() }; return _rounds }
    var readdirs: Int { requests.filter { $0 == "readdir" }.count }
    func record(_ request: String) { lock.lock(); _requests.append(request); lock.unlock() }
    func held(_ count: Int) { lock.lock(); _maxHeld = max(_maxHeld, count); lock.unlock() }
    func answeredRound() { lock.lock(); _rounds += 1; lock.unlock() }
}

private final class FakeSFTPServer: @unchecked Sendable {
    let recorder: FakeRecorder
    private let listener: Channel

    private let wire: FakeWire

    private init(listener: Channel, recorder: FakeRecorder, wire: FakeWire) {
        self.listener = listener; self.recorder = recorder; self.wire = wire
    }

    static func start(_ directory: FakeDirectory, hostKey: NIOSSHPrivateKey = .init(ed25519Key: Curve25519.Signing.PrivateKey()),
                      authentication: NIOSSHServerUserAuthenticationDelegate = AcceptAnyPassword(),
                      classicalOnly: Bool = false) async throws -> FakeSFTPServer {
        let recorder = FakeRecorder(), wire = FakeWire()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    // Nearest the socket, so what it writes bypasses the SSH handler's encryption.
                    try channel.pipeline.syncOperations.addHandler(wire.corruptor())
                    if !directory.linesBeforeVersion.isEmpty {
                        try channel.pipeline.syncOperations.addHandler(LinesBeforeVersion(directory.linesBeforeVersion))
                    }
                    var config = SSHServerConfiguration(hostKeys: [hostKey], userAuthDelegate: authentication)
                    if classicalOnly {
                        config.keyExchangeAlgorithms.removeAll { !$0.keyExchangeAlgorithmNames.contains("curve25519-sha256") }
                    }
                    try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(
                        role: .server(config),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: { child, _ in
                            child.eventLoop.makeCompletedFuture {
                                try child.pipeline.syncOperations.addHandler(FakeSFTPHandler(directory: directory, recorder: recorder))
                            }
                        }))
                }
            }.bind(host: "127.0.0.1", port: 0).get()
        return FakeSFTPServer(listener: listener, recorder: recorder, wire: wire)
    }

    /// Sends every connected client a packet whose length is plausible and whose tag cannot verify.
    func corruptWire() { wire.corrupt() }

    /// Opens a channel towards the connected client, as only a server that misbehaves would.
    func openChannel(_ type: SSHChannelType) async throws -> Channel { try await wire.openChannel(type) }

    var port: Int { listener.localAddress?.port ?? 0 }

    /// The fake's socket closing at the end of a test is expected, not worth an error line.
    static var quietLogger: Logger {
        var logger = Logger(label: "RemoteFilesTests.FakeSFTP")
        logger.logLevel = .critical
        return logger
    }

    func connect() async throws -> SSHClient {
        try await SSHClient.connect(to: SSHClientSettings(
            host: "127.0.0.1", port: port,
            authenticationMethod: { .passwordBased(username: "fake", password: "fake") },
            hostKeyValidator: .acceptAnything()))
    }

    func stop() async throws { try await listener.close() }
}

/// Puts its lines in front of the first bytes the SSH handler writes, which are its identification string.
private final class LinesBeforeVersion: ChannelOutboundHandler {
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private var lines: String?

    init(_ lines: String) { self.lines = lines }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        guard let lines else { return context.write(data, promise: promise) }
        self.lines = nil
        var bytes = context.channel.allocator.buffer(string: lines)
        var rest = unwrapOutboundIn(data)
        bytes.writeBuffer(&rest)
        context.write(wrapOutboundOut(bytes), promise: promise)
    }
}

private final class FakeWire: @unchecked Sendable {
    private let lock = NSLock()
    private var corruptors: [WireCorruptor] = []
    func corruptor() -> WireCorruptor {
        let corruptor = WireCorruptor()
        lock.lock(); corruptors.append(corruptor); lock.unlock()
        return corruptor
    }
    func corrupt() {
        lock.lock(); let all = corruptors; lock.unlock()
        all.forEach { $0.corrupt() }
    }
    func openChannel(_ type: SSHChannelType) async throws -> Channel {
        let corruptor = lock.withLock { corruptors.last }
        return try await XCTUnwrap(corruptor).openChannel(type)
    }
}

private final class WireCorruptor: ChannelOutboundHandler, @unchecked Sendable {
    typealias OutboundIn = ByteBuffer
    private var context: ChannelHandlerContext?
    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }
    func corrupt() {
        guard let context else { return }
        context.eventLoop.execute {
            guard self.context != nil else { return }
            // AES-GCM leaves the length readable: 32 bytes of ciphertext, then a 16-byte tag.
            var bytes = context.channel.allocator.buffer(capacity: 52)
            bytes.writeInteger(UInt32(32))
            bytes.writeRepeatingByte(0xA5, count: 48)
            context.writeAndFlush(NIOAny(bytes), promise: nil)
        }
    }
    func openChannel(_ type: SSHChannelType) async throws -> Channel {
        let context = try XCTUnwrap(context)
        let opened = context.eventLoop.makePromise(of: Channel.self)
        context.eventLoop.execute {
            do {
                try context.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                    .createChannel(opened, channelType: type) { child, _ in child.eventLoop.makeSucceededVoidFuture() }
            } catch { opened.fail(error) }
        }
        return try await opened.futureResult.get()
    }
}

private final class AcceptAnyPassword: NIOSSHServerUserAuthenticationDelegate {
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }
    func requestReceived(request: NIOSSHUserAuthenticationRequest, responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        responsePromise.succeed(.success)
    }
}

/// Minimal SFTP v3 server for one directory, driven entirely on its channel's event loop.
private final class FakeSFTPHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private enum Held { case readdir(UInt32, Int), close(UInt32) }

    private let directory: FakeDirectory
    private let recorder: FakeRecorder
    private var buffer = ByteBuffer()
    private var cursor = 0
    private var exhausted = false
    private var closed = false
    private var readdirCount = 0
    private var held: [Held] = []

    init(directory: FakeDirectory, recorder: FakeRecorder) {
        self.directory = directory
        self.recorder = recorder
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let request = event as? SSHChannelRequestEvent.SubsystemRequest, request.wantReply {
            context.channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard message.type == .channel, case .byteBuffer(var bytes) = message.data else { return }
        buffer.writeBuffer(&bytes)
        while let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self),
              buffer.readableBytes >= 4 + Int(length) {
            buffer.moveReaderIndex(forwardBy: 4)
            var packet = buffer.readSlice(length: Int(length))!
            handle(&packet, context: context)
        }
    }

    private func handle(_ packet: inout ByteBuffer, context: ChannelHandlerContext) {
        guard let type: UInt8 = packet.readInteger() else { return }
        if type == 1 { // INIT -> VERSION 3
            if let length = directory.invalidInitialPacketLength {
                return sendRawLength(length, context: context)
            }
            return send(context) { $0.writeInteger(UInt8(2)); $0.writeInteger(UInt32(3)) }
        }
        guard let id: UInt32 = packet.readInteger() else { return }
        switch type {
        case 3: // OPEN
            recorder.record("open")
            send(context) { $0.writeInteger(UInt8(102)); $0.writeInteger(id); $0.writeFakeString("file") }
        case 8: // FSTAT
            recorder.record("fstat")
            send(context) {
                $0.writeInteger(UInt8(105)); $0.writeInteger(id)
                $0.writeInteger(UInt32(1)); $0.writeInteger(directory.fileSize)
            }
        case 16: // REALPATH
            send(context) {
                $0.writeInteger(UInt8(104)); $0.writeInteger(id); $0.writeInteger(UInt32(1))
                $0.writeFakeString("/"); $0.writeFakeString("/"); $0.writeInteger(UInt32(0))
            }
        case 17: // STAT
            recorder.record("stat")
            guard packet.readInteger(as: UInt32.self) == 1, packet.readString(length: 1) == "/" else {
                return status(id, code: 4, context: context)
            }
            send(context) {
                $0.writeInteger(UInt8(105)); $0.writeInteger(id)
                $0.writeInteger(UInt32(4)); $0.writeInteger(UInt32(0o040755)) // ATTR_PERMISSIONS, directory
            }
        case 11: // OPENDIR
            // A second listing on a reused channel gets a fresh directory handle.
            cursor = 0
            exhausted = false
            closed = false
            readdirCount = 0
            recorder.record("opendir")
            send(context) { $0.writeInteger(UInt8(102)); $0.writeInteger(id); $0.writeFakeString("dir") }
        case 12: // READDIR
            recorder.record("readdir")
            readdirCount += 1
            hold(.readdir(id, readdirCount - 1), context: context)
        case 4: // CLOSE
            recorder.record("close")
            hold(.close(id), context: context)
        default:
            status(id, code: 8, context: context)
        }
    }

    private func hold(_ request: Held, context: ChannelHandlerContext) {
        guard directory.holdMilliseconds > 0 else { return answer(request, context: context) }
        held.append(request)
        if case .readdir = request { recorder.held(held.filter { if case .readdir = $0 { true } else { false } }.count) }
        guard held.count == 1 else { return }
        context.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(directory.holdMilliseconds)) {
            let batch = self.directory.reverseHeld ? self.held.reversed() : self.held
            self.held = []
            self.recorder.answeredRound()
            for request in batch { self.answer(request, context: context) }
        }
    }

    private func answer(_ request: Held, context: ChannelHandlerContext) {
        switch request {
        case .close(let id):
            closed = true
            status(id, code: directory.closeStatus, context: context)
        case .readdir(let id, let index):
            if closed || index == directory.failingReaddir {
                return status(id, code: closed ? 4 : directory.failureCode, context: context)
            }
            if index == directory.invalidReaddir {
                return send(context) { $0.writeInteger(UInt8(102)); $0.writeInteger(id); $0.writeFakeString("dir") }
            }
            if let empty = directory.emptyReaddirFrom, index >= empty {
                return send(context) { $0.writeInteger(UInt8(104)); $0.writeInteger(id); $0.writeInteger(UInt32(0)) }
            }
            if cursor >= directory.entries.count {
                if exhausted, directory.rewindAfterEOF {
                    cursor = 0
                } else {
                    let code = exhausted ? (directory.statusAfterEOF ?? 1) : 1
                    exhausted = true
                    return status(id, code: code, context: context)
                }
            }
            let names = directory.entries[cursor..<min(cursor + directory.batch, directory.entries.count)]
            cursor += names.count
            send(context) { buffer in
                buffer.writeInteger(UInt8(104)); buffer.writeInteger(id); buffer.writeInteger(UInt32(names.count))
                for name in names {
                    buffer.writeFakeString(name); buffer.writeFakeString(name); buffer.writeInteger(UInt32(0))
                }
            }
        }
    }

    private func status(_ id: UInt32, code: UInt32, context: ChannelHandlerContext) {
        send(context) {
            $0.writeInteger(UInt8(101)); $0.writeInteger(id); $0.writeInteger(code)
            $0.writeFakeString(""); $0.writeFakeString("")
        }
    }

    private func send(_ context: ChannelHandlerContext, _ body: (inout ByteBuffer) -> Void) {
        var payload = context.channel.allocator.buffer(capacity: 64)
        body(&payload)
        var packet = context.channel.allocator.buffer(capacity: payload.readableBytes + 4)
        packet.writeInteger(UInt32(payload.readableBytes))
        packet.writeBuffer(&payload)
        context.writeAndFlush(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(packet))), promise: nil)
    }

    private func sendRawLength(_ length: UInt32, context: ChannelHandlerContext) {
        var packet = context.channel.allocator.buffer(capacity: 4)
        packet.writeInteger(length)
        context.writeAndFlush(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(packet))), promise: nil)
    }
}

private extension ByteBuffer {
    mutating func writeFakeString(_ value: String) {
        writeInteger(UInt32(value.utf8.count))
        writeString(value)
    }
}

/// Exercises the real client, host validator, SSH authentication state machines
/// and SFTP subsystem without a system account, PAM, or an external SSH server.
private final class SignInServer: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
    enum Mode { case password, keyOnly, interactive, consecutive, approval, keyThenCode, passwordThenCode, acceptNone, rejectedKey }
    let mode: Mode
    let events = LockedList<String>()
    let rejectPassword = LockedTestFlag()
    let (approval, releaseApproval) = AsyncStream<Void>.makeStream()
    init(_ mode: Mode) { self.mode = mode }
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods {
        switch mode {
        case .password, .passwordThenCode, .acceptNone: return .password
        case .keyOnly, .keyThenCode: return .publicKey
        case .interactive, .consecutive, .approval: return .keyboardInteractive
        case .rejectedKey: return [.publicKey, .keyboardInteractive]
        }
    }
    func requestReceived(request: NIOSSHUserAuthenticationRequest, responsePromise promise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        guard request.username == "reader" else { return promise.succeed(.failure) }
        switch request.request {
        case .none:
            events.add("discover")
            promise.succeed(mode == .acceptNone ? .success : .failure)
        case .password(let input):
            events.add("password")
            guard input.password == "fixture-password", !rejectPassword.isSet else { return promise.succeed(.failure) }
            promise.succeed(mode == .passwordThenCode ? .partialSuccess(remainingMethods: .keyboardInteractive) : .success)
        case .publicKey:
            events.add("key")
            promise.succeed(mode == .keyThenCode ? .partialSuccess(remainingMethods: .keyboardInteractive) : .failure)
        case .keyboardInteractive:
            events.add("interactive")
            if mode == .approval {
                return promise.succeed(.challenge(.init(name: "Push", instruction: "Open the app.\r\nApprove.\rWait.\nDone.\u{202e}\u{7}", prompts: [])))
            }
            promise.succeed(.challenge(.init(name: "Notice", instruction: "Welcome", prompts: [])))
        case .responses(let values):
            if values.isEmpty {
                events.add("banner")
                if mode == .approval {
                    promise.completeWithTask { [approval] in
                        for await _ in approval { return .success }
                        return .failure
                    }
                    return
                }
                if mode == .consecutive, events.values.filter({ $0 == "banner" }).count == 1 {
                    return promise.succeed(.challenge(.init(name: "Next", instruction: "Get your code", prompts: [])))
                }
                promise.succeed(.challenge(.init(name: "PAM\u{202e}", instruction: "Verify",
                    prompts: [.init("Login", echo: true), .init("Code\u{2066}", echo: false)])))
            } else if values == ["reader", "fixture-code"] {
                events.add("code")
                promise.succeed(.challenge(.init(name: "Confirm", instruction: "Final step", prompts: [.init("PIN", echo: false)])))
            } else {
                events.add("final")
                promise.succeed(values == ["fixture-pin"] ? .success : .failure)
            }
        default: promise.succeed(.failure)
        }
    }
}

final class SessionAuthenticationTests: XCTestCase {
    private struct Fixture {
        let server: SignInServer
        let network: ChangingNetwork?
        let service: SFTPRemoteFileService
        let profile: ConnectionProfile
        let prompts: LockedList<SSHSignInPrompt>
        let dismissed: LockedList<UUID>
        let credentials: SSHSessionCredentials
        let metadataURL: URL

        func list() async throws {
            let result = try await service.listDirectory(profile: profile, path: "/")
            XCTAssertEqual(result.entries.map(\.name), ["file.txt"])
        }
    }

    private func fixture(_ mode: SignInServer.Mode, method: ConnectionAuthMethod = .password,
                         trusted: Bool = true, requirePQ: Bool = false, reconnect: Bool = false,
                         answer: SSHSessionCredentials.Prompt? = nil) async throws -> Fixture {
        let directory = temporaryURL()
        let metadataURL = directory.appendingPathComponent("metadata.json")
        let store = try MetadataStore(fileURL: metadataURL)
        let identities = IdentityStore(secretStore: FixtureIdentitySecrets())
        let trust = try HostTrustStore(fileURL: directory.appendingPathComponent("trust.json"))
        let hostKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let server = SignInServer(mode)
        let listener = try await FakeSFTPServer.start(.init(entries: ["file.txt"]), hostKey: hostKey,
                                                       authentication: server, classicalOnly: requirePQ)
        addTeardownBlock { try await listener.stop() }
        let network = reconnect ? try await ChangingNetwork.start(target: listener.port) : nil
        if let network { addTeardownBlock { await network.stop() } }
        var library = AppMetadata()
        if method == .sshKey { library.identities = [try await identities.generate(name: "Test Key")] }
        let profile = ConnectionProfile(name: "Files", host: "127.0.0.1", port: network?.port ?? listener.port, username: "reader",
                                        identityID: library.identities.first?.id, authMethod: method, requiresPostQuantumKeyExchange: requirePQ)
        library.connections = [profile]
        try await store.save(library)
        if trusted {
            try await trust.trustUnknown(endpoint: .destination(of: profile), key: .init(publicKey: hostKey.publicKey))
        }
        let prompts = LockedList<SSHSignInPrompt>()
        let dismissed = LockedList<UUID>()
        let credentials = SSHSessionCredentials(dismissNotice: { dismissed.add($0) }, prompt: { request in
            prompts.add(request)
            if request.fields.isEmpty { return [] }
            if let answer { return try await answer(request) }
            if request.isPassword { return ["fixture-password"] }
            return request.fields.count == 2 ? ["reader", "fixture-code"] : ["fixture-pin"]
        })
        let service = SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: store,
                                            timeoutSeconds: reconnect ? 1 : 15, credentials: credentials)
        addTeardownBlock { await service.disconnect() }
        return Fixture(server: server, network: network, service: service, profile: profile, prompts: prompts,
                       dismissed: dismissed, credentials: credentials, metadataURL: metadataURL)
    }

    func testDroppedReadCanWaitForReplacementSignInPastItsDeadline() async throws {
        try await checkReplacementSignIn(silent: false)
    }

    func testSilentReadCanWaitForReplacementSignInPastItsDeadline() async throws {
        try await checkReplacementSignIn(silent: true)
    }

    func testReplacementSignInRejectionAndCancellationKeepTheirStage() async throws {
        for silent in [false, true] {
            for cancel in [false, true] {
                let codes = LockedCount()
                let f = try await fixture(.interactive, method: .keyboardInteractive, reconnect: true) { request in
                    guard request.fields.count == 2 else { return ["fixture-pin"] }
                    if codes.add(1) == 1 { return ["reader", "fixture-code"] }
                    if cancel { throw CancellationError() }
                    return ["reader", "rejected-code"]
                }
                let network = try await interruptConnection(f, silent: silent)
                do {
                    _ = try await f.service.browseDirectory(profile: f.profile, path: "/", partial: nil)
                    XCTFail("A second factor is required")
                } catch let failure as FolderListingFailure {
                    XCTAssertEqual(failure.stage, .authenticating, "silent=\(silent), cancel=\(cancel)")
                    XCTAssertFalse(failure.diagnostics.contains("rejected-code"))
                    if cancel {
                        XCTAssertTrue(failure.underlying is CancellationError)
                    } else {
                        guard case RemoteFileError.authenticationFailed = failure.underlying else { return XCTFail("Lost rejection") }
                    }
                }
                XCTAssertEqual(codes.value, 2)
                XCTAssertEqual(network.accepted, 2)
            }
        }
    }

    private func checkReplacementSignIn(silent: Bool) async throws {
        let times = LockedList<ContinuousClock.Instant>()
        let codes = LockedCount()
        let f = try await fixture(.interactive, method: .keyboardInteractive, reconnect: true) { request in
            guard request.fields.count == 2 else { return ["fixture-pin"] }
            if codes.add(1) == 2 {
                // Simulate typing a second factor for longer than the one-second read budget.
                times.add(.now)
                try await Task.sleep(for: .milliseconds(1400))
                times.add(.now)
            }
            return ["reader", "fixture-code"]
        }
        let network = try await interruptConnection(f, silent: silent)
        let started = ContinuousClock.now
        do { try await f.list() } catch {
            let inputs = times.values.map { started.duration(to: $0) }
            XCTFail("Read failed after \(started.duration(to: .now)), input start/end \(inputs), connections \(network.accepted), events \(f.server.events.values), error \(error)")
            return
        }
        XCTAssertEqual(times.values.count, 2)
        if let start = times.values.first, let end = times.values.last {
            XCTAssertGreaterThan(start.duration(to: end), .seconds(1))
        }
        XCTAssertEqual(codes.value, 2)
        XCTAssertEqual(network.accepted, 2)
        XCTAssertEqual(f.server.events.values.filter { $0 == "final" }.count, 2)
    }

    private func interruptConnection(_ f: Fixture, silent: Bool) async throws -> ChangingNetwork {
        let network = try XCTUnwrap(f.network)
        // REALPATH and STAT both finish before resolveEntry returns. A listing leaves a deferred
        // CLOSE reply that can arrive during the next read and break connection-wide silence.
        let root = try await f.service.resolveEntry(profile: f.profile, path: "/")
        XCTAssertEqual(root.kind, .directory)
        XCTAssertEqual(network.accepted, 1)
        if silent {
            await f.service.setSilenceLimits(beforeProbe: .milliseconds(50), afterProbe: .milliseconds(50))
            network.forgetConnections()
        } else {
            network.endForgottenConnections()
        }
        return network
    }

    func testPasswordReuseDisconnectAndFailureInvalidation() async throws {
        let f = try await fixture(.password)
        try await f.list()
        try await f.list()
        XCTAssertEqual(f.server.events.values, ["discover", "password"])
        await f.service.closeSessionPreservingUnlockedIdentities()
        try await f.list()
        XCTAssertEqual(f.prompts.values.count, 1)
        await f.service.disconnect()
        try await f.list()
        XCTAssertEqual(f.prompts.values.count, 2)
        await f.service.closeSessionPreservingUnlockedIdentities()
        XCTAssertTrue(f.server.rejectPassword.setOnce())
        do { try await f.list(); XCTFail("Rejected cached password") } catch RemoteFileError.authenticationFailed {}
        XCTAssertEqual(f.server.events.values.filter { $0 == "password" }.count, 4)
        XCTAssertEqual(f.prompts.values.count, 2)
        do { try await f.list(); XCTFail("Rejected new password") } catch RemoteFileError.authenticationFailed {}
        XCTAssertEqual(f.prompts.values.count, 3)
        XCTAssertEqual(f.server.events.values.filter { $0 == "password" }.count, 5)
        XCTAssertFalse(try String(contentsOf: f.metadataURL, encoding: .utf8).contains("fixture-password"))
    }

    func testWrongPasswordAndUnavailableMethods() async throws {
        let wrong = try await fixture(.password) { _ in ["incorrect"] }
        do { try await wrong.list(); XCTFail() } catch RemoteFileError.authenticationFailed {}
        XCTAssertEqual(wrong.server.events.values, ["discover", "password"])
        XCTAssertEqual(wrong.prompts.values.count, 1)
        for mode in [SignInServer.Mode.keyOnly, .acceptNone] {
            let disabled = try await fixture(mode)
            do { try await disabled.list(); XCTFail() }
            catch RemoteFileError.securityFailure(let message) {
                if mode == .keyOnly { XCTAssertTrue(message.contains("does not offer password")) }
            }
            XCTAssertTrue(disabled.prompts.values.isEmpty)
            XCTAssertEqual(disabled.server.events.values, ["discover"])
        }
    }

    func testRejectedKeyDoesNotOfferAnotherFactorAndInteractiveNeverDowngrades() async throws {
        let key = try await fixture(.rejectedKey, method: .sshKey)
        do { try await key.list(); XCTFail() } catch RemoteFileError.authenticationFailed {}
        XCTAssertEqual(key.server.events.values, ["key"])
        XCTAssertTrue(key.prompts.values.isEmpty)
        let interactive = try await fixture(.password, method: .keyboardInteractive)
        do { try await interactive.list(); XCTFail() }
        catch RemoteFileError.securityFailure(let message) { XCTAssertTrue(message.contains("does not offer keyboard-interactive")) }
        XCTAssertEqual(interactive.server.events.values, ["discover"])
        XCTAssertTrue(interactive.prompts.values.isEmpty)
    }

    func testInteractiveFallbackAndSecondFactors() async throws {
        for (mode, method, prefix) in [(SignInServer.Mode.interactive, ConnectionAuthMethod.keyboardInteractive, ["discover"]),
                                     (.interactive, .password, ["discover"]), (.keyThenCode, .sshKey, ["key"]),
                                     (.passwordThenCode, .password, ["discover", "password"])] {
            let f = try await fixture(mode, method: method)
            try await f.list()
            XCTAssertEqual(f.server.events.values, prefix + ["interactive", "banner", "code", "final"])
            let notices = f.prompts.values.filter { $0.fields.isEmpty }
            XCTAssertEqual(notices.map(\.instruction), ["Welcome"])
            let rounds = f.prompts.values.filter { !$0.isPassword && !$0.fields.isEmpty }
            XCTAssertEqual(rounds.count, 2)
            let first = try XCTUnwrap(rounds.first)
            XCTAssertEqual(first.name, "PAM�")
            XCTAssertEqual(first.instruction, "Verify")
            XCTAssertEqual(first.fields.map(\.echo), [true, false])
            XCTAssertEqual(first.fields.map(\.label), ["Login", "Code�"])
            XCTAssertEqual(first.endpoint, .destination(of: f.profile))
            XCTAssertFalse(try String(contentsOf: f.metadataURL, encoding: .utf8).contains("fixture-code"))
            await f.service.closeSessionPreservingUnlockedIdentities()
            try await f.list()
            XCTAssertEqual(f.prompts.values.filter { !$0.isPassword && !$0.fields.isEmpty }.count, 4, "Every code must be requested again")
            XCTAssertEqual(f.prompts.values.filter(\.isPassword).count, mode == .passwordThenCode ? 1 : 0)
        }
    }

    func testConsecutiveNoticesArriveSeparatelyBeforeQuestions() async throws {
        let f = try await fixture(.consecutive, method: .keyboardInteractive)
        try await f.list()
        XCTAssertEqual(f.server.events.values, ["discover", "interactive", "banner", "banner", "code", "final"])
        XCTAssertEqual(f.prompts.values.map(\.instruction), ["Welcome", "Get your code", "Verify", "Final step"])
        XCTAssertEqual(f.prompts.values.map { $0.fields.count }, [0, 0, 2, 1])
    }

    func testTerminalNoticeWaitsForApprovalAndCanBeCancelled() async throws {
        for cancel in [false, true] {
            let f = try await fixture(.approval, method: .keyboardInteractive)
            defer { f.server.releaseApproval.finish() }
            let operation = Task { try await f.list() }
            // The server has received the zero-response packet but cannot yet sign us in.
            try await waitUntil { f.server.events.values.contains("banner") }
            let notice = try XCTUnwrap(f.prompts.values.first)
            XCTAssertTrue(notice.fields.isEmpty)
            XCTAssertEqual(notice.name, "Push")
            XCTAssertEqual(notice.instruction, "Open the app.\nApprove.\nWait.\nDone.��")
            XCTAssertTrue(f.dismissed.values.isEmpty)
            if cancel {
                f.credentials.cancelNotice(notice)
                do { try await operation.value; XCTFail("Approval was cancelled") } catch is CancellationError {}
            } else {
                f.server.releaseApproval.yield()
                try await operation.value
                XCTAssertEqual(f.dismissed.values, [notice.id])
                f.credentials.cancelNotice(notice) // A stale Cancel cannot close the authenticated session.
                try await f.list()
            }
            XCTAssertEqual(f.server.events.values, ["discover", "interactive", "banner"])
            XCTAssertEqual(f.prompts.values.count, 1)
        }
    }

    func testCodeRejectionAndCancellationDoNotRetry() async throws {
        let wrong = try await fixture(.interactive, method: .keyboardInteractive) { _ in ["reader", "wrong"] }
        do { try await wrong.list(); XCTFail() } catch RemoteFileError.authenticationFailed {}
        XCTAssertEqual(wrong.server.events.values, ["discover", "interactive", "banner", "final"])
        XCTAssertEqual(wrong.prompts.values.map { $0.fields.count }, [0, 2])
        let dismissed = try await fixture(.interactive, method: .keyboardInteractive) { _ in throw CancellationError() }
        do { try await dismissed.list(); XCTFail() } catch is CancellationError {}
        XCTAssertEqual(dismissed.server.events.values, ["discover", "interactive", "banner"])
        let cancelled = LockedTestFlag()
        let f = try await fixture(.interactive, method: .keyboardInteractive) { _ in
            defer { _ = cancelled.setOnce() }
            try await Task.sleep(for: .seconds(60))
            return []
        }
        let operation = Task { try await f.list() }
        try await waitUntil { f.prompts.values.last?.fields.count == 2 }
        operation.cancel()
        do { try await operation.value; XCTFail() } catch is CancellationError {}
        try await waitUntil { cancelled.isSet }
        XCTAssertEqual(f.server.events.values, ["discover", "interactive", "banner"])
    }

    func testBrowsingDistinguishesSignInRejectionAndCancellationFromListingFailure() async throws {
        for method in [ConnectionAuthMethod.password, .keyboardInteractive] {
            let mode: SignInServer.Mode = method == .password ? .password : .interactive
            for cancel in [false, true] {
                let f = try await fixture(mode, method: method) { request in
                    if cancel { throw CancellationError() }
                    return Array(repeating: "rejected-secret", count: request.fields.count)
                }
                do {
                    _ = try await f.service.browseDirectory(profile: f.profile, path: "/private", partial: nil)
                    XCTFail("Expected sign-in to stop")
                } catch let failure as FolderListingFailure {
                    XCTAssertEqual(failure.stage, .authenticating)
                    XCTAssertFalse(failure.canOpenHome)
                    XCTAssertFalse(failure.diagnostics.contains("rejected-secret"))
                    XCTAssertFalse(failure.diagnostics.contains("Verify"))
                    if cancel {
                        XCTAssertTrue(failure.underlying is CancellationError)
                        XCTAssertTrue(failure.diagnostics.contains("Sign-in cancelled"))
                    } else if case RemoteFileError.authenticationFailed = failure.underlying {
                        XCTAssertTrue(failure.diagnostics.contains("SSH authentication failed"))
                    } else { XCTFail("Lost the rejection") }
                }
            }
            let signedIn = try await fixture(mode, method: method)
            do {
                _ = try await signedIn.service.browseDirectory(profile: signedIn.profile, path: "~/../private", partial: nil)
                XCTFail("Expected invalid home-relative path")
            } catch let failure as FolderListingFailure {
                XCTAssertEqual(failure.stage, .listingDirectory)
                XCTAssertTrue(failure.canOpenHome)
                guard case RemoteFileError.invalidPath = failure.underlying else { return XCTFail("Lost the path error") }
            }
        }
    }

    func testTrustAndRequiredHybridExchangePrecedeAnyCredentials() async throws {
        for method in [ConnectionAuthMethod.password, .keyboardInteractive] {
            let mode: SignInServer.Mode = method == .password ? .password : .interactive
            let unknown = try await fixture(mode, method: method, trusted: false)
            do { try await unknown.list(); XCTFail() } catch HostTrustError.unknown {}
            XCTAssertTrue(unknown.server.events.values.isEmpty)
            XCTAssertTrue(unknown.prompts.values.isEmpty)
            let classical = try await fixture(mode, method: method, requirePQ: true)
            do { try await classical.list(); XCTFail() }
            catch RemoteFileError.securityFailure(let message) { XCTAssertTrue(message.contains("post-quantum")) }
            XCTAssertTrue(classical.server.events.values.isEmpty)
            XCTAssertTrue(classical.prompts.values.isEmpty)
        }
    }
}

#if os(iOS)
import UIKit
@testable import RemoteFilesUI

extension ConnectionEditorTests {
    private func inlineTest(_ mode: SignInServer.Mode, method: ConnectionAuthMethod) async throws -> (AppModel, ConnectionTest) {
        let model = try AppModel(directory: temporaryURL())
        model.sheet = .connection(nil)
        let hostKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let listener = try await FakeSFTPServer.start(.init(entries: ["file.txt"]), hostKey: hostKey,
                                                       authentication: SignInServer(mode))
        addTeardownBlock { try await listener.stop() }
        let profile = ConnectionProfile(name: "Unsaved", host: "127.0.0.1", port: listener.port, username: "reader",
                                        authMethod: method, startingDirectory: "~")
        try await model.trust.trustUnknown(endpoint: .destination(of: profile), key: .init(publicKey: hostKey.publicKey))
        let test = ConnectionTest(profile: profile, model: model)
        addTeardownBlock { await test.cancel() }
        test.start()
        return (model, test)
    }

    private func nextPrompt(_ test: ConnectionTest, fields: Int) async throws -> SSHSignInPrompt {
        try await waitUntil("inline sign-in prompt") { !test.running || test.signIn.request?.fields.count == fields }
        let prompt = try XCTUnwrap(test.signIn.request, test.failure?.message ?? "Missing prompt")
        XCTAssertEqual(prompt.profile, test.profile)
        return prompt
    }

    func testInlinePasswordAndSecondFactorListWithoutSavingOrSharingCredentials() async throws {
        let (model, test) = try await inlineTest(.passwordThenCode, method: .password)
        let password = try await nextPrompt(test, fields: 1)
        XCTAssertTrue(password.isPassword)
        XCTAssertNil(model.signIn.request)
        test.signIn.finish(password.id, answers: ["fixture-password"])
        let notice = try await nextPrompt(test, fields: 0)
        test.signIn.noticeAppeared(notice.id)
        let code = try await nextPrompt(test, fields: 2)
        XCTAssertEqual(code.fields.map(\.echo), [true, false])
        test.signIn.finish(code.id, answers: ["reader", "fixture-code"])
        let pin = try await nextPrompt(test, fields: 1)
        XCTAssertFalse(pin.isPassword)
        test.signIn.finish(pin.id, answers: ["fixture-pin"])
        await test.operation?.value
        XCTAssertEqual(test.success?.count, 1)
        XCTAssertEqual(test.success?.path, "/")
        XCTAssertNil(test.signIn.request)
        XCTAssertFalse(test.signIn.foreground)
        XCTAssertTrue(test.signIn.credentials !== model.signIn.credentials)
        let saved = await model.metadataStore.snapshot()
        XCTAssertTrue(saved.connections.isEmpty)
        XCTAssertEqual(model.sheet?.id, "connection")
    }

    func testInlineRejectedPasswordAndCodeKeepCopiedDiagnosticsRedacted() async throws {
        let clipboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: clipboard.name) }
        for method in [ConnectionAuthMethod.password, .keyboardInteractive] {
            let (model, test) = try await inlineTest(method == .password ? .password : .interactive, method: method)
            if method == .keyboardInteractive {
                let notice = try await nextPrompt(test, fields: 0)
                test.signIn.noticeAppeared(notice.id)
            }
            let prompt = try await nextPrompt(test, fields: method == .password ? 1 : 2)
            test.signIn.finish(prompt.id, answers: Array(repeating: "private-response", count: prompt.fields.count))
            await test.operation?.value
            let failure = try XCTUnwrap(test.failure)
            failure.copyDiagnostics(to: clipboard)
            let copied = try XCTUnwrap(clipboard.string)
            XCTAssertTrue(copied.contains("SSH authentication failed"))
            for secret in ["private-response", "Verify", "PAM", "Welcome", "reader", test.profile.host] {
                XCTAssertFalse(copied.contains(secret))
            }
            XCTAssertNil(test.signIn.request)
            XCTAssertNil(model.signIn.request)
            XCTAssertFalse(test.running)
        }
    }

    func testInlineCancellationReleasesThePendingPromptAndIgnoresLateSubmission() async throws {
        let (model, test) = try await inlineTest(.interactive, method: .keyboardInteractive)
        let notice = try await nextPrompt(test, fields: 0)
        test.signIn.noticeAppeared(notice.id)
        let question = try await nextPrompt(test, fields: 2)
        let operation = test.operation
        test.cancel()
        XCTAssertNil(test.signIn.request)
        test.signIn.finish(question.id, answers: ["reader", "fixture-code"])
        await test.operation?.value
        await operation?.value
        XCTAssertFalse(test.running)
        XCTAssertNil(test.success)
        XCTAssertNil(test.failure)
        XCTAssertEqual(model.sheet?.id, "connection")
        XCTAssertTrue(model.metadata.connections.isEmpty)
    }
}
#endif
