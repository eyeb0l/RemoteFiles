import XCTest
import Foundation
import os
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

    private func openWalk(_ directory: FakeDirectory) async throws -> (SFTPClient, FakeRecorder) {
        let server = try await FakeSFTPServer.start(directory)
        addTeardownBlock { try? await server.stop() }
        let client = try await server.connect()
        addTeardownBlock { try? await client.close() }
        return (try await client.openSFTP(logger: FakeSFTPServer.quietLogger), server.recorder)
    }

    func testLateNamesKeepDistinctUTF8SpellingsButSuppressExactRewinds() async throws {
        let names = ["\u{e9}", "e\u{301}", "\u{fffd}", "\u{feff}b"]
        // The second request gets EOF. All other names and two exact rewinds arrive after it.
        let directory = FakeDirectory(entries: names + Array(names.prefix(2)), batch: 1, failingReaddir: 1, failureCode: 1)
        for streaming in [false, true] {
            let (sftp, recorder) = try await openWalk(directory)
            let delivered = LockedList<String>()
            let receive: @Sendable ([SFTPPathComponent]) async throws -> Void = { delivered.add($0[0].filename) }
            let groups = try await sftp.listDirectory(atPath: "/fake", resolvingPath: false, concurrentReads: 8,
                                                      onBatch: streaming ? receive : nil)
            let listed = streaming ? delivered.values : groups.flatMap { $0.components.map(\.filename) }
            XCTAssertEqual(listed.map { Data($0.utf8) }, names.map { Data($0.utf8) })
            XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, 1)
        }
    }

    func testMalformedFilenameCannotMasqueradeAsARewindOfAValidReplacementCharacter() async throws {
        for late in [false, true] {
            for streaming in [false, true] {
                let directory = FakeDirectory(entries: ["valid", "bad"], batch: 1,
                    rawFilenames: [0: [0xef, 0xbf, 0xbd], 1: [0xff]], failingReaddir: late ? 1 : nil, failureCode: 1)
                let (sftp, recorder) = try await openWalk(directory)
                let delivered = LockedList<String>()
                let receive: @Sendable ([SFTPPathComponent]) async throws -> Void = { delivered.add($0[0].filename) }
                do {
                    _ = try await sftp.listDirectory(atPath: "/fake", resolvingPath: false, concurrentReads: 8,
                                                     onBatch: streaming ? receive : nil)
                    XCTFail("A non-UTF-8 name must fail the listing")
                } catch SFTPError.invalidPayload(type: .name) {}
                XCTAssertEqual(delivered.values, streaming ? ["\u{fffd}"] : [])
                XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, 1)
                // A framed but unrepresentable name must not break other requests on this channel.
                do { _ = try await sftp.sendAttributes(at: "/fake/peer").get(); XCTFail("The fake refuses STAT") }
                catch let status as SFTPMessage.Status { XCTAssertEqual(status.errorCode, .failure) }
                XCTAssertEqual(recorder.requests.last, "stat")
            }
        }
    }

    func testAnOpaqueLinkTargetFailsTextDecodingButStillTakesItsName() async throws {
        let path = "/fake/report.bin"
        let state = OSAllocatedUnfairLock(initialState: LinkUpload(link: path))
        let (sftp, _) = try await openWalk(FakeDirectory(entries: [], upload: state))
        do {
            _ = try await sftp.sendReadSymbolicLink(atPath: path).get()
            XCTFail("A READLINK target that cannot be represented must not be repaired")
        } catch SFTPError.invalidPayload(type: .name) {}
        let kind = try await SFTPRemoteFileService.occupant(of: path, sftp: sftp)
        XCTAssertEqual(kind, .symlink)
    }

    func testUploadPreservesADanglingLinkWithAnOpaqueTargetEvenWhenRenameWouldReplaceIt() async throws {
        let local = temporaryURL(), bytes = Data("new report".utf8)
        try bytes.write(to: local)
        let partialName = UploadRequest.partialName(for: UUID()), partial = "/fake/" + partialName
        let destination = "/fake/report.bin", saved = Data("saved partial".utf8)
        for links in [false, true] {
            for (conflict, late) in [(UploadConflictPolicy.fail, false), (.fail, true), (.keepBoth, false)] {
                let initial = LinkUpload(link: late ? nil : destination, files: [partial: saved])
                let state = OSAllocatedUnfairLock(initialState: initial)
                let (service, profile, _) = try await transferWalk(FakeDirectory(entries: [], upload: state))
                await service.host(profile).setPublishesWithHardLinks(links)
                let offsets = LockedList<UInt64>()
                do {
                    let entry = try await service.uploadFile(profile: profile,
                        request: .init(directory: "/fake", name: "report.bin", conflict: conflict, partialName: partialName, limit: 1024),
                        source: LocalFileTransferSource(url: local), started: { _, offset in
                            offsets.add(offset)
                            if late { state.withLock { $0.link = destination } }
                        }, progress: { _ in })
                    XCTAssertEqual(conflict, .keepBoth)
                    XCTAssertEqual(entry.name, "report 2.bin")
                } catch RemoteUploadError.destinationExists("report.bin") {
                    XCTAssertEqual(conflict, .fail)
                }
                let result = state.withLock { $0 }
                XCTAssertEqual(result.link, destination)
                let sent = late || conflict == .keepBoth
                let expected = conflict == .fail ? [partial: late ? bytes : saved] : ["/fake/report 2.bin": bytes]
                XCTAssertEqual(result.files, expected)
                XCTAssertEqual(offsets.values, sent ? [0] : [])
                XCTAssertEqual(result.readlinks, 0)
                XCTAssertEqual(result.refusedHardLinks.first, links && sent ? destination : nil)
            }
        }
    }

    func testUploadNeverContinuesThroughAnOpaqueLinkBeforeOrDuringResume() async throws {
        let local = temporaryURL(), bytes = Data("prefix and the rest".utf8), prefix = Data(bytes.prefix(6))
        try bytes.write(to: local)
        let source = LocalFileTransferSource(url: local), version = try await source.describe()
        XCTAssertTrue(version.allowsResume)
        let name = UploadRequest.partialName(for: UUID()), partial = "/fake/" + name
        for (swap, omitType) in [(false, false), (true, false), (false, true), (true, true)] {
            var initial = LinkUpload(link: swap ? nil : partial, files: [LinkUpload.target: prefix], omitLinkType: omitType)
            if swap { initial.files[partial] = prefix; initial.replaceOnOpen = partial }
            let state = OSAllocatedUnfairLock(initialState: initial)
            let (service, profile, _) = try await transferWalk(FakeDirectory(entries: [], upload: state))
            await service.host(profile).setPublishesWithHardLinks(false)
            let offsets = LockedList<UInt64>()
            do {
                let entry = try await service.uploadFile(profile: profile,
                    request: .init(directory: "/fake", name: "report.bin", conflict: .fail, partialName: name,
                                   resumeVersion: version, limit: 1024),
                    source: source, started: { offsets.add($1) }, progress: { _ in })
                XCTAssertFalse(omitType)
                XCTAssertEqual(entry.path, "/fake/report.bin")
            } catch RemoteUploadError.refused { XCTAssertTrue(omitType) }
            let result = state.withLock { $0 }
            XCTAssertEqual(offsets.values, omitType ? [] : [0])
            XCTAssertEqual(result.openedTarget, swap)
            XCTAssertEqual(result.link, omitType ? partial : nil)
            var expected = [LinkUpload.target: prefix]
            if !omitType { expected["/fake/report.bin"] = bytes }
            XCTAssertEqual(result.files, expected)
            XCTAssertEqual(result.readlinks, 0)
        }
    }

    func testCancellationBetweenRefillsStopsCallbacksAndDrainsBeforeThrowing() async throws {
        // Cancel before the half-window refill, both on the last name and with another queued.
        for count in [2, 3] {
            let names = Array(thousand.prefix(count))
            let (sftp, recorder) = try await openWalk(FakeDirectory(entries: names, batch: 1))
            let seen = LockedList<String>()
            let listing = Task {
                try await sftp.listDirectory(atPath: "/fake", resolvingPath: false, concurrentReads: 8,
                                             onBatch: { batch in
                    seen.add(batch[0].filename)
                    if seen.values.count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                })
            }
            do { _ = try await listing.value; XCTFail("Cancellation must outlive the final NAME") }
            catch is CancellationError {}
            XCTAssertEqual(seen.values, Array(names.prefix(2)))
            XCTAssertEqual(recorder.requests, ["opendir"] + Array(repeating: "readdir", count: 8) + ["close"])
        }
    }

    func testStatusThrownByBatchHandlerIsNotASurplusReadRejection() async throws {
        for late in [false, true] {
            let directory = FakeDirectory(entries: ["file"], failingReaddir: late ? 0 : nil, failureCode: 1)
            let (sftp, recorder) = try await openWalk(directory)
            do {
                _ = try await sftp.listDirectory(atPath: "/fake", resolvingPath: false, concurrentReads: 8, onBatch: { _ in
                    _ = try await sftp.sendAttributes(at: "/fake/file").get()
                })
                XCTFail("A failed STAT in a batch handler must fail the listing, even after EOF")
            } catch let error as SFTPMessage.Status { XCTAssertEqual(error.errorCode, .failure) }
            XCTAssertEqual(recorder.requests.filter { $0 == "close" || $0 == "stat" },
                           late ? ["close", "stat"] : ["stat", "close"])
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

    private func transferWalk(_ directory: FakeDirectory, timeout: UInt64 = 15) async throws
        -> (MultiHostFileService, ConnectionProfile, FakeRecorder) {
        let server = try await FakeSFTPServer.start(directory)
        addTeardownBlock { try? await server.stop() }
        let root = try temporaryFolder()
        let identities = IdentityStore(secretStore: FixtureIdentitySecrets())
        let metadata = try MetadataStore(fileURL: root.appendingPathComponent("metadata.json"))
        let trust = try HostTrustStore(fileURL: root.appendingPathComponent("trust.json"))
        let key = try await identities.generate(name: "Walk")
        let profile = ConnectionProfile(name: "Walk", host: "127.0.0.1", port: server.port, username: "fake",
                                        identityID: key.id, startingDirectory: "/fake")
        var value = AppMetadata()
        value.identities = [key]; value.connections = [profile]
        try await metadata.save(value)
        try await trust.trustUnknown(endpoint: .destination(of: profile), key: HostKeyDetails(publicKey: server.hostKey))
        let service = MultiHostFileService {
            SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadata, timeoutSeconds: timeout)
        }
        addTeardownBlock { await service.disconnect() }
        return (service, profile, server.recorder)
    }

    func testInvalidDownloadTargetCannotLeaveAnUnclaimedRootLookup() async throws {
        let path = "/fake/file"
        let (service, profile, recorder) = try await transferWalk(FakeDirectory(entries: [], emptyFile: path))
        let host = service.host(profile), batch = SnapshotTransferBatch()
        let destination = temporaryURL()
        do {
            _ = try await host.downloadOverlappedFile(profile: profile, path: "/unused/\0", root: "/unused",
                canonical: true, destination: destination, limit: 1, batch: batch, started: { _, _ in }, progress: { _ in })
            XCTFail("The invalid target must fail locally")
        } catch RemoteFileError.invalidPath {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        _ = try await host.downloadOverlappedFile(profile: profile, path: path, root: "/fake",
            canonical: true, destination: destination, limit: 1, batch: batch, started: { _, _ in }, progress: { _ in })
        await host.endSnapshotBatch(batch)
        XCTAssertEqual(try Data(contentsOf: destination), Data())
        XCTAssertEqual(recorder.requests, ["realpath /fake", "realpath " + path, "open",
                                           "realpath /fake", "realpath " + path, "fstat", "read", "close"])
    }

    func testFolderGETRetainsItsSlotWhileARejectedLookupStillHasAnUnansweredSibling() async throws {
        for phase in FakeDirectory.RejectedLookup.allCases {
            for cancel in [false, true] {
                let reply = ListingGate(), path = "/fake/file"
                let directory = FakeDirectory(entries: [], emptyFile: path, rejectedLookup: (phase, reply))
                let (service, profile, recorder) = try await transferWalk(directory)
                let host = service.host(profile)
                await host.setTransferTimings(idle: .seconds(30), closeGrace: .milliseconds(500))
                let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
                let blocked = temporaryURL(), peer = temporaryURL(), returned = LockedTestFlag()
                let progress = LockedList<DownloadProgress>()
                let first = Task {
                    defer { _ = returned.setOnce() }
                    return try await host.downloadFolderMember(profile: profile, path: path, canonicalRoot: "/fake",
                        destination: blocked, limit: 0, expectedSize: 0, expectedDate: nil, resumeVersion: nil,
                        batch: batch, progress: { progress.add($0) })
                }
                addTeardownBlock { first.cancel(); await reply.open() }
                try await waitUntil("the unanswered sibling") {
                    (recorder.requests.contains("held") && batch.downloadCheckFailed.isSet) || returned.isSet
                }
                XCTAssertTrue(recorder.requests.contains("held"))
                XCTAssertTrue(batch.downloadCheckFailed.isSet)

                // A complete GET on the very same channel is a barrier after the denial. The
                // rejected operation must still own its slot and, after OPEN, its file handle.
                _ = try await host.downloadFolderMember(profile: profile, path: path, canonicalRoot: "/fake",
                    destination: peer, limit: 0, expectedSize: 0, expectedDate: nil, resumeVersion: nil,
                    batch: batch, progress: { _ in })
                XCTAssertEqual(try Data(contentsOf: peer), Data())
                XCTAssertEqual(batch.peakFiles, 2)
                XCTAssertFalse(returned.isSet)
                XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, 1)
                if cancel { first.cancel() } else { await reply.open() }
                try await waitUntil("late reply or channel retirement", within: .seconds(4)) { returned.isSet }
                do { _ = try await first.value; XCTFail("The rejected lookup must fail") }
                catch is CancellationError where cancel {}
                catch RemoteFileError.permissionDenied where !cancel {}
                await reply.open()
                await host.endSnapshotBatch(batch)
                if !cancel {
                    XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, phase == .beforeOpen ? 1 : 2)
                }
                XCTAssertTrue(progress.values.isEmpty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: blocked.path))
                let metrics = await host.metrics()
                XCTAssertEqual(metrics.fileOperations, 1)
                XCTAssertEqual(metrics.sftpChannels, 1)
            }
        }
    }

    @MainActor
    func testFolderGETStopsWideRefillsBeforeRejectedMetadataDrains() async throws {
        for phase in FakeDirectory.RejectedLookup.allCases {
            let reply = ListingGate()
            let script = FakeDirectory(entries: [], emptyFile: "/fake/blocked", rejectedLookup: (phase, reply))
            let (service, profile, recorder) = try await transferWalk(script)
            let keys = await service.trustedHostKeys(for: profile)
            let job = FolderTransfer(profile: profile, name: "fake", remotePath: "/fake", direction: .download,
                                     trusted: try XCTUnwrap(keys))
            let peers = ReadPeers()
            let transport = CheckedFolderService(live: FolderSFTPService(job, service), peers: peers)
            let queue = try FolderTransferManager(directory: temporaryURL())
            queue.availableBytes = { _ in Int64.max }
            queue.setForeground(true, sceneID: UUID())
            try queue.start(job, source: nil, service: transport)
            addTeardownBlock { @MainActor in
                queue.cancel(job.id)
                await peers.begin.open()
                await peers.first.open()
                await peers.middle.open()
                await peers.last.open()
                await reply.open()
                try await waitUntil { queue.activeID == nil }
            }
            try await waitUntil("one hundred files admitted") { peers.started.value == 99 || queue.activeID == nil }
            await peers.begin.open()
            try await waitUntil("the denial before any peer completes") {
                (recorder.requests.contains("held") && transport.live.downloadCheckFailed) || queue.activeID == nil
            }
            await peers.first.open()
            try await waitUntil("the scheduler to see the denial") {
                peers.backedOff.isSet || peers.started.value > 99 || queue.activeID == nil
            }
            XCTAssertTrue(peers.backedOff.isSet)
            // Keep 30 peers and the failed file charged. Exactly one more fits.
            // The last 28 files must each wait for the previous file to finish.
            await peers.middle.open()
            try await waitUntil("all 28 refills") { peers.completed.value == 97 || queue.activeID == nil }
            XCTAssertEqual(peers.completedAtRefill.values, Array(69..<97))
            await peers.last.open()
            try await waitUntil("all successful peers") { peers.completed.value == 127 || queue.activeID == nil }
            XCTAssertEqual(queue.activeID, job.id)
            XCTAssertFalse(peers.returned.isSet)
            await reply.open()
            try await waitUntil("the held metadata and channel to drain") { queue.activeID == nil }
            let result = try XCTUnwrap(queue.items.first)
            XCTAssertEqual(result.failed, 1)
            XCTAssertEqual(result.completedFiles, 127)
            XCTAssertEqual(result.bytes, 127)
            XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, phase == .afterOpen ? 1 : 0)
        }
    }

    func testFailedPUTKeepsItsSlotAndReceiptsUntilItsLastReply() async throws {
        for phase in FakeDirectory.RejectedPUT.allCases {
            let reply = ListingGate(), partial = UploadRequest.partialName(for: UUID())
            let directory = FakeDirectory(entries: [], closeStatus: phase == .close ? 3 : 0,
                                          emptyFile: "/fake/" + partial, rejectedPUT: (phase, reply))
            let (service, profile, recorder) = try await transferWalk(directory)
            let host = service.host(profile)
            let batch = SnapshotTransferBatch(overlappingTransfers: phase != .ordinary, waitForChannelClose: true)
            let date = Date(timeIntervalSince1970: 1_700_000_000), local = temporaryURL()
            let data = Data(repeating: 65, count: phase == .lateWrite ? SFTPRemoteFileService.uploadChunkBytes + 1 : 0)
            try data.write(to: local)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: local.path)
            let version = TransferSourceVersion(size: UInt64(data.count), modifiedAt: date)
            let source = try FolderUploadSource(url: local, version: version)
            let intents = LockedList<FolderMember.State>(), refusals = LockedList<FolderMember.State>()
            let attempt = FolderUploadAttempt(requiresExclusivePublication: false,
                rejected: { refusals.add($0) }, checkpoint: { intents.add($0) })
            let returned = LockedTestFlag(), completed = LockedTestFlag()
            let put = Task {
                defer { _ = returned.setOnce() }
                return try await host.uploadFile(profile: profile,
                    request: .init(directory: "/fake", name: "file", conflict: .fail, partialName: partial, limit: version.size),
                    source: source, batch: batch,
                    folderUpload: phase == .ordinary ? nil : FolderUploadPublication(attempt: attempt, source: source),
                    started: { _, _ in }, progress: { if $0.isComplete { _ = completed.setOnce() } })
            }
            addTeardownBlock { put.cancel(); await reply.open() }
            try await waitUntil("the held PUT reply for \(phase)", within: .seconds(5)) {
                let requests = recorder.requests
                return returned.isSet || (requests.contains("held") && (phase != .lateWrite || requests.contains("close")))
            }
            XCTAssertTrue(recorder.requests.contains("held"), "\(phase)")
            if phase == .close {
                // FSETSTAT is still silent. The CLOSE refusal must already reach the journal.
                try await waitUntil("the CLOSE receipt before FSETSTAT", within: .seconds(4)) { !refusals.values.isEmpty }
            }
            // A complete peer operation on the same channel is a barrier after the earlier
            // failure (and, for the late WRITE, after a successful cleanup CLOSE).
            do {
                _ = try await host.downloadFolderMember(profile: profile, path: "/peer/file", canonicalRoot: "/peer",
                    destination: temporaryURL(), limit: 1, expectedSize: nil, expectedDate: nil, resumeVersion: nil,
                    batch: batch, progress: { _ in })
                XCTFail("The peer should receive its own denial")
            } catch RemoteFileError.permissionDenied {}
            XCTAssertFalse(returned.isSet, "\(phase) released the file while a request was outstanding")
            XCTAssertEqual(refusals.values, phase == .close ? [.writing] : [])
            await reply.open()
            try await waitUntil("the PUT to drain", within: .seconds(4)) { returned.isSet }
            do { _ = try await put.value; XCTFail("A failed check must not complete the upload") }
            catch RemoteUploadError.destinationExists(let name) where phase == .occupied { XCTAssertEqual(name, "file") }
            catch RemoteFileError.connectionEnded where phase == .lateWrite {}
            catch RemoteFileError.permissionDenied where phase != .occupied && phase != .lateWrite {}
            await host.endSnapshotBatch(batch)
            let failedBeforeOpen = phase == .ordinary || phase == .directory || phase == .occupied
            XCTAssertEqual(intents.values, failedBeforeOpen ? [] : phase == .afterLink ? [.writing, .publishing] : [.writing])
            XCTAssertEqual(refusals.values, phase == .close || phase == .lateWrite ? [.writing] : [])
            XCTAssertEqual(attempt.outcome, failedBeforeOpen ? .untouched : phase == .afterLink ? .publication : .temporary)
            XCTAssertFalse(completed.isSet)
            XCTAssertEqual(recorder.requests.filter { $0 == "open" }.count, failedBeforeOpen ? 0 : 1)
            XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, failedBeforeOpen ? 0 : 1)
            XCTAssertEqual(recorder.requests.filter { $0 == "write" }.count, phase == .lateWrite ? 2 : 0)
            XCTAssertEqual(recorder.requests.filter { $0 == "link" }.count, phase == .afterLink ? 1 : 0)
            XCTAssertFalse(recorder.requests.contains("unexpected mutation"))
            let metrics = await host.metrics()
            XCTAssertEqual(metrics.fileOperations, 0)
            XCTAssertEqual(metrics.sftpChannels, 1)
        }
    }

    @MainActor
    func testPauseDuringPUTDrainCountsOnlyAConflictDecidedBeforeCancellation() async throws {
        for decided in [true, false] {
            let part = ListingGate(), final = ListingGate()
            let script = FakeDirectory(entries: [], rejectedPUT: (.occupied, part), occupiedReply: final)
            let (service, profile, recorder) = try await transferWalk(script)
            let keys = await service.trustedHostKeys(for: profile)
            let job = FolderTransfer(profile: profile, name: "fake", remotePath: "/fake", direction: .upload,
                                     trusted: try XCTUnwrap(keys))
            let transport = CheckedFolderService(live: FolderSFTPService(job, service))
            let root = temporaryURL(), source = try temporaryFolder()
            try Data([1]).write(to: source.appendingPathComponent("file"))
            let queue = try FolderTransferManager(directory: root)
            queue.availableBytes = { _ in Int64.max }
            queue.setForeground(true, sceneID: UUID())
            try queue.start(job, source: source, service: transport)
            addTeardownBlock { @MainActor in
                queue.cancel(job.id)
                await final.open()
                await part.open()
                try await waitUntil("the stopped PUT to release its ledger") { queue.activeID == nil }
            }
            try await waitUntil("both LSTAT requests") {
                queue.activeID == nil || (recorder.requests.contains("held") && recorder.requests.contains("held final"))
            }
            let attempt = try XCTUnwrap(transport.attempts.values.first)
            if decided {
                await final.open()
                // Synchronise with the client's choice of error, not the server's write.
                try await waitUntil("the final name conflict before Pause") {
                    attempt.failureBeforeStop != nil || queue.activeID == nil
                }
                XCTAssertEqual(attempt.failureBeforeStop as? RemoteUploadError, .destinationExists("file"))
            }
            XCTAssertEqual(queue.activeID, job.id)
            queue.pause(job.id)
            try await waitUntil("Pause to reach the PUT") { transport.cancelled.isSet }
            if !decided { await final.open() }
            try await waitUntil("the final reply on the live channel") { recorder.requests.contains("answered final") }
            XCTAssertEqual(queue.activeID, job.id)
            await part.open()
            try await waitUntil("the private lookup and journal to drain") { queue.activeID == nil }

            let restored = try FolderTransferManager(directory: root)
            for row in [try XCTUnwrap(queue.items.first), try XCTUnwrap(restored.items.first)] {
                XCTAssertEqual(row.state, .paused)
                XCTAssertEqual(row.failed, decided ? 1 : 0)
                XCTAssertEqual(row.awaitingConfirmation, 0)
                XCTAssertEqual(row.completedFiles, 0)
                XCTAssertEqual(row.bytes, 0)
            }
            let ledger = try FolderLedger(directory: FolderLocal(root: root, job: job).ledger, create: false)
            defer { try? ledger.close() }
            let member = try XCTUnwrap(ledger.member(path: "file"))
            XCTAssertEqual(member.state, decided ? .failed : .started)
            XCTAssertEqual(member.problem != nil, decided)
            XCTAssertEqual(attempt.failureBeforeStop != nil, decided)
            XCTAssertEqual(attempt.outcome, .untouched)
            XCTAssertFalse(attempt.receivedRefusal)
            XCTAssertEqual(recorder.requests.filter { $0.hasPrefix("lstat ") }.count, 2)
            XCTAssertFalse(recorder.requests.contains("open"))
        }
    }

    func testTransferWalkStreamsBoundedPagesWithExactNamesAndUnresolvedLinks() async throws {
        let names = [".hidden", "folder", "alias", "\u{e9}", "e\u{301}"] + Array(thousand.prefix(260))
        let (service, profile, recorder) = try await transferWalk(FakeDirectory(
            entries: [".", ".."] + names, batch: 258, fileSize: 42,
            modes: [".hidden": 0o100600, "folder": 0o040755, "alias": 0o120777, "\u{e9}": 0o010600], defaultMode: 0o100600))
        let pages = LockedList<[RemoteEntry]>()
        try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { page in
            pages.add(page)
            if pages.values.count == 1 {
                try await waitUntil("the initial window before the worker accepts the first page") { recorder.readdirs == 8 }
                XCTAssertFalse(recorder.requests.contains("close"))
            }
        }
        XCTAssertEqual(pages.values.map(\.count), [128, 128, 9])
        let entries = pages.values.flatMap { $0 }
        XCTAssertEqual(entries.map { Data($0.path.utf8) }, names.map { Data(("/fake/" + $0).utf8) })
        XCTAssertEqual(entries.prefix(4).map(\.kind), [.file, .directory, .symlink, .other])
        XCTAssertEqual(entries.first?.size, 42)
        XCTAssertEqual(recorder.requests, ["realpath /fake", "opendir"] + Array(repeating: "readdir", count: 8) + ["close"])
        let metrics = await service.host(profile).metrics()
        XCTAssertEqual(metrics.directoryOperations, 1)
    }

    func testTransferWalkLooksUpOnlyUncertainKindsAndCanDescendIntoTheResult() async throws {
        let names = ["sub", "empty", "unknown-size", "link", "pipe", "sized", "ambiguous",
                     "known", "known-link", "known-pipe", "device", "socket"]
        let directory = FakeDirectory(entries: [".", ".."] + names, fileSize: 42,
            modes: ["sized": 0o644, "ambiguous": 0o150600, "known": 0o100600, "known-link": 0o120777,
                    "known-pipe": 0o010600, "device": 0o060600, "socket": 0o140600],
            lstatModes: ["/fake/sub": 0o040755, "/fake/empty": 0o040755, "/fake/unknown-size": 0o100444,
                         "/fake/link": 0o120777, "/fake/pipe": 0o010600, "/fake/sized": 0o100600, "/fake/ambiguous": 0o100644],
            children: ["/fake/sub": ["member"], "/fake/empty": []])
        let (service, profile, recorder) = try await transferWalk(directory)
        let pages = LockedList<[RemoteEntry]>()
        try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") {
            pages.add($0)
        }
        let entries = try XCTUnwrap(pages.values.first)
        XCTAssertEqual(entries.map(\.name), names)
        XCTAssertEqual(entries.map(\.kind), [.directory, .directory, .file, .symlink, .other, .file, .file,
                                             .file, .symlink, .other, .other, .other])
        XCTAssertTrue(entries.allSatisfy { $0.link == nil })
        XCTAssertNil(entries.first { $0.name == "unknown-size" }?.size, "Leave unknown lengths to the checked file lookup")
        XCTAssertEqual(entries.first { $0.name == "sized" }?.size, 42, "A type lookup must not replace the listed version")
        XCTAssertEqual(recorder.requests.filter { $0.hasPrefix("lstat ") }, names.prefix(7).map { "lstat /fake/" + $0 })
        XCTAssertFalse(recorder.requests.contains("stat"))
        let children = LockedList<String>()
        for entry in entries where entry.kind == .directory {
            try await service.enumerateForTransfer(profile: profile, path: entry.path, canonicalRoot: "/fake") { page in
                for child in page { children.add(child.path) }
            }
        }
        XCTAssertEqual(children.values, ["/fake/sub/member"])
        XCTAssertTrue(recorder.requests.contains("close /fake/empty"))
        let metrics = await service.host(profile).metrics()
        XCTAssertEqual(metrics.directoryOperations, 3)
        XCTAssertEqual(metrics.sftpChannels, 1)
    }

    func testTransferWalkRefusesInconclusiveOrDeniedTypesAndDrainsTheCurrentWindow() async throws {
        let window = SFTPRemoteFileService.walkReadWindow
        let names = ["empty"] + Array(thousand.prefix(2 * window))
        for (index, mode, denied) in [(0, nil, false), (window, 0o644, false), (0, 0o150000, false), (0, nil, true)] as [(Int, UInt32?, Bool)] {
            var modes = Dictionary(uniqueKeysWithValues: names.map { ("/fake/" + $0, UInt32(0o100600)) })
            let problem = "/fake/" + names[index]
            modes[problem] = mode
            let directory = FakeDirectory(entries: names, lstatModes: modes, deniedLstat: denied ? problem : nil,
                                          children: ["/fake/empty": []])
            let (service, profile, recorder) = try await transferWalk(directory)
            do {
                try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { _ in
                    XCTFail("A page containing an unidentified entry cannot be committed")
                }
                XCTFail("The directory must not be sealed")
            } catch RemoteFileError.permissionDenied { XCTAssertTrue(denied) }
            catch RemoteFileError.operationFailed { XCTAssertFalse(denied) }
            XCTAssertEqual(recorder.requests.filter { $0.hasPrefix("lstat ") }, names.prefix(index + window).map { "lstat /fake/" + $0 })
            XCTAssertEqual(recorder.requests.last, "close")
            let metrics = await service.host(profile).metrics()
            XCTAssertEqual(metrics.directoryOperations, 0)
        }
    }

    func testCancelledTypeLookupDrainsItsOwnWindowWhenTheNextWalkOpens() async throws {
        let window = SFTPRemoteFileService.walkReadWindow
        let peerNames = Array(thousand.prefix(9))
        let directory = FakeDirectory(entries: Array(thousand.prefix(window * 2)), holdTypesUntilChildOpens: true,
                                      children: ["/fake/peer": peerNames])
        let (service, profile, recorder) = try await transferWalk(directory, timeout: 5)
        let cancelled = Task {
            try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { _ in
                XCTFail("No page can be delivered after cancellation")
            }
        }
        addTeardownBlock { cancelled.cancel() }
        try await waitUntil("the server to hold the first group of type lookups") {
            recorder.requests.filter { $0.hasPrefix("lstat ") }.count == window
        }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("A cancelled pass must fail") } catch is CancellationError {}
        // Only this OPENDIR answers the first walk's LSTATs. The cancelled caller cannot wait for
        // those replies, and the drain must not close the channel while this handle still needs it.
        let received = LockedList<String>()
        try await service.enumerateForTransfer(profile: profile, path: "/fake/peer", canonicalRoot: "/fake") { page in
            for entry in page { received.add(entry.name) }
        }
        try await waitUntil("the first handle to drain", within: .seconds(5)) { recorder.requests.contains("close") }
        XCTAssertEqual(recorder.requests.filter { $0.hasPrefix("lstat ") }.count, window)
        XCTAssertEqual(received.values, peerNames)
        let metrics = await service.host(profile).metrics()
        XCTAssertEqual(metrics.sftpChannels, 1)
        XCTAssertEqual(metrics.directoryOperations, 1)
    }

    func testTransferWalkRefusesNoncanonicalAndOutsidePathsBeforeConnecting() async throws {
        let (service, profile, recorder) = try await transferWalk(FakeDirectory(entries: []))
        for (root, path) in [("/fake", "relative"), ("/fake", "/fake/../out"), ("/fake", "/fake//child"),
                             ("/fake/", "/fake/child"), ("/fake", "/fake2"), ("/\u{e9}", "/e\u{301}/child")] {
            do {
                try await service.enumerateForTransfer(profile: profile, path: path, canonicalRoot: root) { _ in XCTFail() }
                XCTFail("Accepted an invalid path or root")
            } catch RemoteFileError.invalidPath {} catch RemoteDocumentLinkError.outsideConnection {}
        }
        let metrics = await service.host(profile).metrics()
        XCTAssertEqual(metrics.connections, 0)
        XCTAssertEqual(recorder.requests, [])
    }

    func testTransferWalkChecksBothCanonicalPathsEvenForAnEmptyDirectory() async throws {
        let root = "/\u{e9}", path = root + "/child"
        let redirectsByCase: [([String], [String: String])] = [
            (["x"], [root: "/e\u{301}"]), (["x"], [path: root + "/other"]), ([], [path: "/outside"])
        ]
        for (entries, redirects) in redirectsByCase {
            let (service, profile, recorder) = try await transferWalk(FakeDirectory(entries: entries, redirects: redirects))
            do {
                try await service.enumerateForTransfer(profile: profile, path: path, canonicalRoot: root) { _ in
                    XCTFail("Redirected entries reached the journal")
                }
                XCTFail("A redirected directory cannot be sealed")
            } catch RemoteDocumentLinkError.outsideConnection {}
            XCTAssertEqual(recorder.requests, ["realpath " + root, "realpath " + path, "opendir"] + Array(repeating: "readdir", count: 8) + ["close"])
        }
    }

    func testTransferWalkBoundsNamesAndAccountsForTheWholePathAcrossPages() async throws {
        for name in ["a/\u{301}b", "bad\0name", String(repeating: "x", count: SFTPRemoteFileService.directoryNameLimit + 1)] {
            let (service, profile, recorder) = try await transferWalk(FakeDirectory(entries: [name]))
            do {
                try await service.enumerateForTransfer(profile: profile, path: "/", canonicalRoot: "/") { _ in XCTFail() }
                XCTFail("An invalid name reached the worker")
            } catch RemoteFileError.invalidPath { XCTAssertTrue(name.utf8.count < 20) }
            catch RemoteFileError.listingTooLarge { XCTAssertTrue(name.utf8.count > SFTPRemoteFileService.directoryNameLimit) }
            XCTAssertEqual(recorder.requests.last, "close")
        }
        // The wire names are small. Repeating the directory prefix in each entry hits the path budget.
        let path = String(repeating: "/" + String(repeating: "x", count: 254), count: 16)
        let names = (0..<4200).map { "file-\(10000 + $0)" }
        let (service, profile, recorder) = try await transferWalk(FakeDirectory(entries: names, batch: 100, defaultMode: 0o100600))
        let delivered = LockedCount()
        do {
            try await service.enumerateForTransfer(profile: profile, path: path, canonicalRoot: "/") { page in
                delivered.add(page.count)
            }
            XCTFail("The path budget must not reset between pages")
        } catch RemoteFileError.listingTooLarge {}
        let limit = SFTPRemoteFileService.walkMetadataLimit / (path.utf8.count + 1 + 2 * names[0].utf8.count)
        XCTAssertEqual(delivered.value, limit / 100 * 100)
        XCTAssertEqual(recorder.requests.last, "close")
    }

    func testUploadRecoveryVerifiesTheLastPublicationInAWideDirectory() async throws {
        // Each unrelated ten-byte name would cost 360 bytes with this prefix. Even before
        // the last page the sum exceeds 16 MiB, while the decoded wire metadata fits.
        let parent = "/fake/" + String(repeating: "a", count: 163)
        let name = String(repeating: "b", count: 169)
        let root = parent + "/" + name
        let rootID = UUID(), marker = UploadRequest.partialName(for: rootID) + ".folder"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let member = FolderMember(path: "9999999999", kind: .file, size: 0, modifiedAt: date,
                                  state: .publishing, versionSize: 0, versionDate: date)
        let siblings = (0..<49_999).map { String(1_000_000_000 + $0) }
        XCTAssertGreaterThan(siblings.count * (root.utf8.count + 1 + 20), SFTPRemoteFileService.walkMetadataLimit)
        let directory = FakeDirectory(entries: [marker] + siblings + [member.path], batch: 250,
            modes: [name: 0o040755, marker: 0o040700], defaultMode: 0o100600,
            lstatModes: [root + "/" + marker: 0o040700],
            children: [parent: [name], root + "/" + marker: []],
            emptyFile: root + "/" + member.path, missingLstat: root + "/" + UploadRequest.partialName(for: member.id))
        let (service, profile, recorder) = try await transferWalk(directory)
        let keys = await service.trustedHostKeys(for: profile)
        var job = FolderTransfer(profile: profile, name: name, remotePath: root, direction: .upload,
                                 state: .interrupted, files: 50_000, completedFiles: 49_999,
                                 discoveryComplete: true, prepared: true, trusted: try XCTUnwrap(keys))
        job.unacknowledged = 1
        let locations = FolderLocal(root: try temporaryFolder(), job: job)
        try locations.create()
        try FileManager.default.createDirectory(at: locations.payload, withIntermediateDirectories: false)
        let local = locations.file(member)
        try Data().write(to: local, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: local.path)
        let folder = FolderSFTPService(job, service)
        addTeardownBlock { await folder.finish() }
        try await folder.prepare(job)
        let result = try await folder.reconcile([member], in: locations, directories: [Data(): rootID])
        XCTAssertEqual(result, [member.id: .identical])
        XCTAssertEqual(recorder.requests.filter { $0 == "opendir" }.count, 2, "Observe before and after readback")
        XCTAssertEqual(recorder.requests.filter { $0 == "close " + root + "/" + marker }.count, 2)
        XCTAssertEqual(recorder.requests.filter { $0 == "fstat" }.count, 2)
        XCTAssertTrue(recorder.requests.contains("read"), "Even an empty file needs an EOF probe")
    }

    func testUploadRecoverySelectsByteExactNamesEvenAfterAnEarlierEOF() async throws {
        let composed = "\u{e9}", decomposed = "e\u{301}"
        let directory = FakeDirectory(entries: [composed, "ignored", decomposed], batch: 1,
                                      failingReaddir: 1, failureCode: 1, defaultMode: 0o100600)
        let (service, profile, recorder) = try await transferWalk(directory)
        let wanted = Set([composed, decomposed].map { Data($0.utf8) })
        let found = try await service.host(profile).selectForUploadRecovery(
            profile: profile, path: "/fake", canonicalRoot: "/fake", names: wanted)
        XCTAssertEqual(Set(found.keys), wanted)
        for (key, entry) in found { XCTAssertEqual(Data(entry.name.utf8), key) }
        XCTAssertEqual(recorder.requests.last, "close")
    }

    func testUploadRecoveryDoesNotAcceptAnEarlyMatchBeforeValidatingTheRestAndClose() async throws {
        enum Failure: CaseIterable { case duplicate, invalid, oversized, unknownType, malformedAfterEOF, read, close }
        for failure in Failure.allCases {
            var directory = FakeDirectory(entries: ["wanted", "other"], batch: 1, defaultMode: 0o100600)
            switch failure {
            case .duplicate: directory.entries[1] = "wanted"
            case .invalid: directory.entries[1] = "bad/name"
            case .oversized: directory.entries[1] = String(repeating: "x", count: SFTPRemoteFileService.directoryNameLimit + 1)
            case .unknownType:
                directory.modes["other"] = 0o644
                directory.deniedLstat = "/fake/other"
            case .malformedAfterEOF:
                directory.failingReaddir = 1
                directory.failureCode = 1
                directory.rawFilenames[1] = [0xff]
            case .read:
                directory.failingReaddir = 1
                directory.failureCode = 3
            case .close: directory.closeStatus = 3
            }
            let (service, profile, recorder) = try await transferWalk(directory)
            let host = service.host(profile)
            do {
                _ = try await host.selectForUploadRecovery(profile: profile, path: "/fake", canonicalRoot: "/fake",
                                                            names: [Data("wanted".utf8)])
                XCTFail("The first match cannot authorise recovery after \(failure)")
            } catch FolderTransferFailure.conflict { XCTAssertEqual(failure, .duplicate) }
            catch RemoteFileError.invalidPath { XCTAssertEqual(failure, .invalid) }
            catch RemoteFileError.listingTooLarge { XCTAssertEqual(failure, .oversized) }
            catch RemoteFileError.operationFailed { XCTAssertEqual(failure, .malformedAfterEOF) }
            catch RemoteFileError.permissionDenied { XCTAssertTrue([.unknownType, .read, .close].contains(failure)) }
            if failure == .unknownType { XCTAssertTrue(recorder.requests.contains("lstat /fake/other")) }
            XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, 1)
            let metrics = await host.metrics()
            XCTAssertEqual(metrics.directoryOperations, 0)
        }
    }

    func testUploadRecoveryChargesEarlierMatchesAndTheWholeCurrentPageTogether() async throws {
        // Exaggerate the prefix to exercise the limit without a large wire listing. Each
        // page fits by itself. The first page must stay charged while validating the second.
        let path = String(repeating: "/" + String(repeating: "p", count: 255), count: 255)
        let first = Array(thousand.prefix(128))
        let other = String(repeating: "z", count: 1_024)
        let next = (0..<128).map { other + String($0) }
        let directory = FakeDirectory(entries: first + next, batch: 128, defaultMode: 0o100600)
        let (service, profile, recorder) = try await transferWalk(directory)
        let host = service.host(profile)
        let last = Data(next[127].utf8)
        let found = try await host.selectForUploadRecovery(profile: profile, path: path, canonicalRoot: "/", names: [last])
        XCTAssertEqual(found[last]?.path, path + "/" + next[127], "Unselected paths were released after the first page")
        do {
            _ = try await host.selectForUploadRecovery(profile: profile, path: path, canonicalRoot: "/",
                                                        names: Set(first.map { Data($0.utf8) }))
            XCTFail("The second page and retained matches exceed the path budget")
        } catch RemoteFileError.listingTooLarge {}
        XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, 2)
    }

    func testUploadRecoveryRejectsSelectionsOutsideTheCohortBeforeOpening() async throws {
        let (service, profile, recorder) = try await transferWalk(FakeDirectory(entries: []))
        let tooMany = Set(thousand.prefix(322).map { Data($0.utf8) })
        let tooLong = Data(repeating: 0x61, count: SFTPRemoteFileService.directoryNameLimit + 1)
        for names in [tooMany, Set([tooLong])] {
            do {
                _ = try await service.host(profile).selectForUploadRecovery(
                    profile: profile, path: "/fake", canonicalRoot: "/fake", names: names)
                XCTFail("Selection outside the bounded review plan")
            } catch FolderTransferFailure.invalid {}
        }
        XCTAssertTrue(recorder.requests.isEmpty)
    }

    func testUploadRecoveryCancellationWhileCloseIsOutstandingDoesNotReturnMatches() async throws {
        let directory = FakeDirectory(entries: ["wanted"], defaultMode: 0o100600, stallClose: true)
        let (service, profile, recorder) = try await transferWalk(directory, timeout: 5)
        let host = service.host(profile)
        let scan = Task {
            try await host.selectForUploadRecovery(profile: profile, path: "/fake", canonicalRoot: "/fake",
                                                   names: [Data("wanted".utf8)])
        }
        addTeardownBlock { scan.cancel() }
        try await waitUntil("the scan to await CLOSE") { recorder.requests.last == "close" }
        scan.cancel()
        do { _ = try await scan.value; XCTFail("Cancelled selection succeeded") } catch is CancellationError {}
        let metrics = await host.metrics()
        XCTAssertEqual(metrics.directoryOperations, 0)
    }

    func testTransferWalkDoesNotSealOrReplayAfterWorkerReadOrCloseFailure() async throws {
        enum Failure { case worker, read, close, stalled }
        for failure in [Failure.worker, .read, .close, .stalled] {
            let directory = FakeDirectory(entries: ["one"], failingReaddir: failure == .read ? 1 : nil, failureCode: 3,
                                          closeStatus: failure == .close ? 3 : 0, defaultMode: 0o100600, stallClose: failure == .stalled)
            let (service, profile, recorder) = try await transferWalk(directory, timeout: failure == .stalled ? 2 : 15)
            let seen = LockedCount()
            do {
                try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { _ in
                    seen.increment()
                    // A consumer error must reach the caller unchanged, even if it resembles a wire error.
                    if failure == .worker { throw SFTPError.invalidResponse }
                }
                XCTFail("The worker cannot seal a failed pass")
            } catch SFTPError.invalidResponse { XCTAssertEqual(failure, .worker) }
            catch RemoteFileError.permissionDenied { XCTAssertTrue(failure == .read || failure == .close) }
            catch RemoteFileError.timedOut { XCTAssertEqual(failure, .stalled) }
            XCTAssertEqual(seen.value, 1)
            XCTAssertEqual(recorder.requests, ["realpath /fake", "opendir"] + Array(repeating: "readdir", count: 8) + ["close"])
            let metrics = await service.host(profile).metrics()
            XCTAssertEqual(metrics.directoryOperations, 0)
        }
    }

    func testTransferWalkRejectsDeniedTypeLookupInANameAfterEOF() async throws {
        let directory = FakeDirectory(entries: ["first", "late"], batch: 1, failingReaddir: 1, failureCode: 1,
                                      modes: ["first": 0o100600], deniedLstat: "/fake/late")
        let (service, profile, recorder) = try await transferWalk(directory)
        let seen = LockedList<String>()
        do {
            try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { page in
                for entry in page { seen.add(entry.name) }
            }
            XCTFail("A failed lookup on the late batch must prevent sealing")
        } catch RemoteFileError.permissionDenied {}
        XCTAssertEqual(seen.values, ["first"])
        XCTAssertEqual(Array(recorder.requests.suffix(2)), ["close", "lstat /fake/late"])
        let metrics = await service.host(profile).metrics()
        XCTAssertEqual(metrics.directoryOperations, 0)
    }

    func testTransferWalkHonoursCancellationFromItsLastPageWithoutARefill() async throws {
        let (service, profile, recorder) = try await transferWalk(FakeDirectory(entries: ["one"], defaultMode: 0o100600))
        let listing = Task {
            try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { try await listing.value; XCTFail("The last page cancelled the pass") } catch is CancellationError {}
        XCTAssertEqual(recorder.requests, ["realpath /fake", "opendir"] + Array(repeating: "readdir", count: 8) + ["close"])
        let metrics = await service.host(profile).metrics()
        XCTAssertEqual(metrics.directoryOperations, 0)
    }

    func testTransferWalkRenewsIdleDeadlineForEachPageOfOneNameReplyAndKeepsPeerAlive() async throws {
        let peerNames = Array(thousand.prefix(9))
        let directory = FakeDirectory(entries: Array(thousand.prefix(384)), batch: 384, defaultMode: 0o100600,
                                      children: ["/fake/peer": peerNames])
        let (service, profile, recorder) = try await transferWalk(directory, timeout: 2)
        let pages = LockedCount(), peerStarted = LockedTestFlag(), releasePeer = ListingGate()
        let received = LockedList<String>()
        let peer = Task {
            try await waitUntil("the third page of a single NAME reply") { pages.value == 3 }
            try await service.enumerateForTransfer(profile: profile, path: "/fake/peer", canonicalRoot: "/fake") { page in
                if peerStarted.setOnce() { await releasePeer.wait() }
                for entry in page { received.add(entry.name) }
            }
        }
        addTeardownBlock { peer.cancel(); await releasePeer.open() }
        // Three 800 ms writes exceed the two-second deadline together. The peer has the same channel
        // when that first deadline passes, and still needs to refill its eight reads to fetch the ninth name.
        try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { page in
            XCTAssertEqual(page.count, 128)
            if pages.add(1) == 3 {
                try await waitUntil("the peer to hold its first batch") { peerStarted.isSet }
            }
            try await Task.sleep(for: .milliseconds(800))
        }
        await releasePeer.open()
        try await peer.value
        XCTAssertEqual(pages.value, 3)
        XCTAssertEqual(recorder.readdirs, 8)
        XCTAssertEqual(received.values, peerNames)
        XCTAssertEqual(recorder.requests.filter { $0 == "readdir /fake/peer" }.count, 16)
        let metrics = await service.host(profile).metrics()
        XCTAssertEqual(metrics.sftpChannels, 1)
        XCTAssertEqual(metrics.directoryOperations, 2)
    }

    func testTransferWalkLastAcceptedPageRestartsTheWaitForClose() async throws {
        let directory = FakeDirectory(entries: ["one"], holdMilliseconds: 1200, defaultMode: 0o100600)
        let (service, profile, recorder) = try await transferWalk(directory, timeout: 2)
        // Each network round takes 1.2 s. A 1.2 s final write followed by the CLOSE round exceeds
        // two seconds from NAME, but each wait is individually within its idle budget.
        try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { page in
            XCTAssertEqual(page.map(\.name), ["one"])
            try await Task.sleep(for: .milliseconds(1200))
        }
        XCTAssertEqual(recorder.requests, ["realpath /fake", "opendir"] + Array(repeating: "readdir", count: 8) + ["close"])
    }

    func testTransferWalkStillTimesOutAStalledConsumer() async throws {
        let (service, profile, _) = try await transferWalk(FakeDirectory(entries: ["one"], defaultMode: 0o100600), timeout: 2)
        let events = LockedList<String>()
        do {
            try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { _ in
                events.add("entered")
                defer { events.add("left") }
                try await Task.sleep(for: .seconds(30))
            }
            XCTFail("An unanswered callback is not progress")
        } catch RemoteFileError.timedOut {}
        XCTAssertEqual(events.values, ["entered", "left"])
        let metrics = await service.host(profile).metrics()
        XCTAssertEqual(metrics.directoryOperations, 0)
    }

    func testCancelledTransferWalkFinishesTheActiveCallbackAndDrainsWithoutAnotherPage() async throws {
        let (service, profile, recorder) = try await transferWalk(FakeDirectory(entries: thousand, batch: 1, defaultMode: 0o100600))
        let gate = ListingGate(), cancelled = LockedTestFlag(), events = LockedList<String>()
        let listing = Task {
            defer { events.add("returned") }
            try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { page in
                events.add(page[0].name)
                await withTaskCancellationHandler {
                    await gate.wait()
                } onCancel: { _ = cancelled.setOnce() }
                events.add("accepted")
            }
        }
        addTeardownBlock { listing.cancel(); await gate.open() }
        try await waitUntil("the worker to start writing the first page") { !events.values.isEmpty }
        listing.cancel()
        try await waitUntil("cancellation in the worker") { cancelled.isSet }
        XCTAssertEqual(events.values, [thousand[0]])
        await gate.open()
        do { try await listing.value; XCTFail("The worker was cancelled") } catch is CancellationError {}
        try await waitUntil("the cancelled directory handle to close") { recorder.requests.last == "close" }
        XCTAssertEqual(events.values, [thousand[0], "accepted", "returned"])
        XCTAssertEqual(recorder.requests, ["realpath /fake", "opendir"] + Array(repeating: "readdir", count: 8) + ["close"])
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

/// One synthetic link with the raw target byte 0xff, which cannot be a local APFS filename.
/// STAT and OPEN follow the link. RENAME replaces an occupied name. The target handle stays
/// distinct from the path so a write to an already open target cannot go unnoticed.
private struct LinkUpload: Sendable {
    static let target = "target-handle"
    var link: String?
    var files: [String: Data] = [:]
    var omitLinkType = false
    var replaceOnOpen: String?
    var openedTarget = false
    var readlinks = 0
    var refusedHardLinks: [String] = []

    mutating func reply(to type: UInt8, id: UInt32, payload: ByteBuffer) -> ByteBuffer {
        var packet = payload
        func response(_ code: UInt8, _ write: (inout ByteBuffer) -> Void) -> ByteBuffer {
            var bytes = ByteBuffer()
            bytes.writeInteger(code); bytes.writeInteger(id); write(&bytes)
            return bytes
        }
        func status(_ code: UInt32) -> ByteBuffer {
            response(101) { $0.writeInteger(code); $0.writeFakeString(""); $0.writeFakeString("") }
        }
        guard let path = packet.readFakeString() else { return status(5) }
        switch type {
        case 7, 17: // LSTAT, STAT
            let isLink = type == 7 && path == link
            let data = files[path == link ? Self.target : path]
            guard path == "/fake" || isLink || data != nil else { return status(2) }
            return response(105) {
                $0.writeInteger(UInt32(isLink && omitLinkType ? 1 : 5))
                $0.writeInteger(UInt64(isLink ? 1 : data?.count ?? 0))
                if isLink && omitLinkType { return }
                $0.writeInteger(UInt32(path == "/fake" ? 0o040700 : isLink ? 0o120777 : 0o100600))
            }
        case 19: // READLINK
            readlinks += 1
            guard path == link else { return status(4) }
            return response(104) {
                $0.writeInteger(UInt32(1)); $0.writeInteger(UInt32(1)); $0.writeInteger(UInt8(0xff))
                $0.writeFakeString(""); $0.writeInteger(UInt32(0))
            }
        case 3: // OPEN
            guard let flags: UInt32 = packet.readInteger() else { return status(5) }
            if path == replaceOnOpen { replaceOnOpen = nil; files[path] = nil; link = path }
            if flags & 0x20 != 0 {
                guard path != link, files[path] == nil else { return status(4) }
                files[path] = Data()
            }
            let handle = path == link ? Self.target : path
            guard files[handle] != nil else { return status(2) }
            if handle == Self.target { openedTarget = true }
            return response(102) { $0.writeFakeString(handle) }
        case 5, 6: // READ, WRITE
            guard let offset: UInt64 = packet.readInteger(), let count: UInt32 = packet.readInteger(),
                  let data = files[path], offset <= data.count else { return status(5) }
            if type == 5 {
                let bytes = data.dropFirst(Int(offset)).prefix(Int(count))
                return response(103) { $0.writeInteger(UInt32(bytes.count)); $0.writeBytes(bytes) }
            }
            guard offset == data.count, let bytes = packet.readBytes(length: Int(count)) else { return status(5) }
            files[path]?.append(contentsOf: bytes)
            return status(0)
        case 4, 10: return status(0) // CLOSE, FSETSTAT
        case 13: // REMOVE
            if path == link { link = nil } else { files[path] = nil }
            return status(0)
        case 18: // RENAME
            guard let destination = packet.readFakeString(), let data = files.removeValue(forKey: path) else { return status(2) }
            if destination == link { link = nil }
            files[destination] = data
            return status(0)
        case 200 where path == "hardlink@openssh.com":
            guard packet.readFakeString() != nil, let destination = packet.readFakeString() else { return status(5) }
            refusedHardLinks.append(destination)
            return status(8)
        default: return status(8)
        }
    }
}

private struct ReadPeers: Sendable {
    let begin = ListingGate(), first = ListingGate(), middle = ListingGate(), last = ListingGate()
    let started = LockedCount(), completed = LockedCount(), completedAtRefill = LockedList<Int>()
    let backedOff = LockedTestFlag(), returned = LockedTestFlag()
}

/// Real PUT or rejected GET against the scripted server. Control unrelated peers
/// locally so their completion order does not depend on network or disk timing.
private struct CheckedFolderService: FolderTransferService, FolderTransferTimingReporting {
    let live: FolderSFTPService
    var peers: ReadPeers?
    var folderTiming: FolderTransferTiming { live.folderTiming }
    var downloadCheckFailed: Bool {
        guard live.downloadCheckFailed else { return false }
        _ = peers?.backedOff.setOnce()
        return true
    }
    let attempts = LockedList<FolderUploadAttempt>()
    let cancelled = LockedTestFlag()

    func prepare(_ job: FolderTransfer) async throws {
        try await live.prepare(job)
        await live.host.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(15))
    }
    func finish() async { await live.finish() }
    func create(_ path: String) async throws {}
    func establish(_ path: String, id: UUID) async throws {}
    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        attempts.add(attempt)
        // Leave a peer on the channel so Pause cannot retire it before the late
        // conflict arrives. The private lookup must hold the worker's slot.
        let peer = UUID(), batches = LockedList<SnapshotTransferBatch>()
        defer { for batch in batches.values { batch.leave(peer) } }
        return try await TransferChannelAdmission.$observer.withValue({ batch in
            batch.share(peer)
            batches.add(batch)
        }) {
            try await withTaskCancellationHandler {
                try await live.put(path, from: url, id: id, version: version, resume: resume,
                                   attempt: attempt, progress: progress)
            } onCancel: { _ = cancelled.setOnce() }
        }
    }
    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        guard peers != nil else { throw FolderTransferFailure.invalid }
        folderTiming.record(lookup: .milliseconds(150), followUp: .milliseconds(150))
        let names = ["blocked"] + (1...127).map { "peer-\($0)" }
        try await receive(names.map { RemoteEntry(name: $0, path: path + "/" + $0, kind: .file, size: 1) })
    }
    func confirm(_ path: String, id: UUID) async throws -> Bool { throw FolderTransferFailure.invalid }
    func release(_ path: String, id: UUID) async throws { throw FolderTransferFailure.invalid }
    func details(_ path: String) async throws -> TransferSourceVersion { throw FolderTransferFailure.invalid }
    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        guard let peers else { throw FolderTransferFailure.invalid }
        if path == "/fake/blocked" {
            await peers.begin.wait()
            defer { _ = peers.returned.setOnce() }
            return try await live.get(path, into: url, size: size, date: date, limit: limit, resume: resume, progress: progress)
        }
        switch peers.started.add(1) {
        case 1: await peers.first.wait()
        case 2...69: await peers.middle.wait()
        case 70...99: await peers.last.wait()
        default: peers.completedAtRefill.add(peers.completed.value)
        }
        try Task.checkCancellation()
        try Data([1]).write(to: url, options: .protectedUnlessOpen)
        peers.completed.increment()
        return RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file, size: 1, modifiedAt: date)
    }
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult] { throw FolderTransferFailure.invalid }
}

private struct FakeDirectory: Sendable {
    var entries: [String]
    var batch = 100
    /// A one-entry NAME with these literal wire bytes at the given cursor, bypassing String encoding.
    var rawFilenames: [Int: [UInt8]] = [:]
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
    var redirects: [String: String] = [:]
    var modes: [String: UInt32] = [:]
    var defaultMode: UInt32?
    var lstatModes: [String: UInt32] = [:]
    var deniedLstat: String?
    var holdTypesUntilChildOpens = false
    /// Independent handles answering one regular file per READDIR, alongside the scripted root.
    var children: [String: [String]] = [:]
    var stallClose = false
    var upload: OSAllocatedUnfairLock<LinkUpload>?
    /// For checked publication readback, return matching LSTAT/FSTAT and an immediate EOF.
    var emptyFile: String?
    var missingLstat: String?
    /// Reject the first GET's root before OPEN, or its target after OPEN. Hold the last
    /// submitted sibling until the test lets it fail with a different status.
    enum RejectedLookup: CaseIterable, Sendable { case beforeOpen, afterOpen }
    var rejectedLookup: (phase: RejectedLookup, reply: ListingGate)?
    enum RejectedPUT: CaseIterable, Sendable { case ordinary, directory, occupied, lateWrite, close, beforeLink, afterLink }
    var rejectedPUT: (phase: RejectedPUT, reply: ListingGate)?
    var occupiedReply: ListingGate?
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
    let hostKey: NIOSSHPublicKey
    private let listener: Channel

    private let wire: FakeWire

    private init(listener: Channel, recorder: FakeRecorder, wire: FakeWire, hostKey: NIOSSHPublicKey) {
        self.listener = listener; self.recorder = recorder; self.wire = wire; self.hostKey = hostKey
    }

    static func start(_ directory: FakeDirectory) async throws -> FakeSFTPServer {
        let hostKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let recorder = FakeRecorder(), wire = FakeWire()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    // Nearest the socket, so what it writes bypasses the SSH handler's encryption.
                    try channel.pipeline.syncOperations.addHandler(wire.corruptor())
                    if !directory.linesBeforeVersion.isEmpty {
                        try channel.pipeline.syncOperations.addHandler(LinesBeforeVersion(directory.linesBeforeVersion))
                    }
                    try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(
                        role: .server(.init(hostKeys: [hostKey], userAuthDelegate: AcceptFakeClient())),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: { child, _ in
                            child.eventLoop.makeCompletedFuture {
                                try child.pipeline.syncOperations.addHandler(FakeSFTPHandler(directory: directory, recorder: recorder))
                            }
                        }))
                }
            }.bind(host: "127.0.0.1", port: 0).get()
        return FakeSFTPServer(listener: listener, recorder: recorder, wire: wire, hostKey: hostKey.publicKey)
    }

    /// Sends every connected client a packet whose length is plausible and whose tag cannot verify.
    func corruptWire() { wire.corrupt() }

    /// Opens a channel towards the connected client, as only a server that misbehaves would.
    func openChannel(_ type: SSHChannelType) async throws -> Channel { try await wire.openChannel(type) }

    var port: Int { listener.localAddress?.port ?? 0 }

    /// The fake's socket closing at the end of a test is expected, not worth an error line.
    static var quietLogger: Logging.Logger {
        var logger = Logging.Logger(label: "RemoteFilesTests.FakeSFTP")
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

private final class AcceptFakeClient: NIOSSHServerUserAuthenticationDelegate {
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { [.password, .publicKey] }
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
    private var children: [String: ArraySlice<String>] = [:]
    private var heldTypes: [UInt32] = []
    private var lookups = 0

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
        if type != 16, let upload = directory.upload { // REALPATH uses the ordinary fixture.
            let payload = packet
            var response = upload.withLock { $0.reply(to: type, id: id, payload: payload) }
            return send(context) { $0.writeBuffer(&response) }
        }
        switch type {
        case 3: // OPEN
            if let path = directory.emptyFile, packet.readFakeString() != path {
                return status(id, code: 2, context: context)
            }
            recorder.record("open")
            send(context) { $0.writeInteger(UInt8(102)); $0.writeInteger(id); $0.writeFakeString("file") }
        case 5 where directory.emptyFile != nil: // READ
            recorder.record("read")
            status(id, code: 1, context: context)
        case 6 where directory.rejectedPUT != nil: // WRITE
            recorder.record("write")
            if let fault = directory.rejectedPUT, recorder.requests.filter({ $0 == "write" }).count == 2 {
                return holdMetadata(id, until: fault.reply, context: context)
            }
            // The primary error isn't a definite refusal. Only the second WRITE is denied.
            status(id, code: 7, context: context)
        case 7: // LSTAT
            guard let path = packet.readFakeString() else { return status(id, code: 5, context: context) }
            recorder.record("lstat " + path)
            if let fault = directory.rejectedPUT {
                let final = path == "/fake/file"
                if !closed {
                    if fault.phase == .occupied {
                        if final, let gate = directory.occupiedReply {
                            return holdMetadata(id, until: gate, occupied: true, context: context)
                        }
                        if final { return emptyFileAttributes(id, context: context) }
                        return holdMetadata(id, until: fault.reply, context: context)
                    }
                    return status(id, code: 2, context: context)
                }
                if !final { return emptyFileAttributes(id, context: context) }
                if (fault.phase == .beforeLink && lookups == 3) || (fault.phase == .afterLink && lookups == 4) {
                    return holdMetadata(id, until: fault.reply, context: context)
                }
                return status(id, code: 2, context: context)
            }
            if path == directory.missingLstat { return status(id, code: 2, context: context) }
            if path == directory.emptyFile { return emptyFileAttributes(id, context: context) }
            if directory.holdTypesUntilChildOpens { heldTypes.append(id); return }
            if directory.deniedLstat == path { return status(id, code: 3, context: context) }
            send(context) {
                $0.writeInteger(UInt8(105)); $0.writeInteger(id)
                let mode = directory.lstatModes[path]
                $0.writeInteger(UInt32(mode == nil ? 1 : 5)); $0.writeInteger(UInt64(999))
                if let mode { $0.writeInteger(mode) }
            }
        case 8: // FSTAT
            recorder.record("fstat")
            if let fault = directory.rejectedLookup, fault.phase == .afterOpen, lookups == 4 {
                return holdMetadata(id, until: fault.reply, context: context)
            }
            if directory.emptyFile != nil { return emptyFileAttributes(id, context: context) }
            send(context) {
                $0.writeInteger(UInt8(105)); $0.writeInteger(id)
                $0.writeInteger(UInt32(1)); $0.writeInteger(directory.fileSize)
            }
        case 10 where directory.rejectedPUT != nil: // FSETSTAT
            if let fault = directory.rejectedPUT, fault.phase == .close {
                return holdMetadata(id, until: fault.reply, context: context)
            }
            status(id, code: 0, context: context)
        case 17: // STAT
            recorder.record("stat")
            if let fault = directory.rejectedPUT {
                guard packet.readFakeString() == "/fake" else { return status(id, code: 2, context: context) }
                if fault.phase == .ordinary || fault.phase == .directory {
                    return holdMetadata(id, until: fault.reply, context: context)
                }
                return send(context) {
                    $0.writeInteger(UInt8(105)); $0.writeInteger(id)
                    $0.writeInteger(UInt32(4)); $0.writeInteger(UInt32(0o040755))
                }
            }
            status(id, code: 4, context: context)
        case 16: // REALPATH
            guard let requested = packet.readFakeString() else { return status(id, code: 5, context: context) }
            recorder.record("realpath " + requested)
            if let fault = directory.rejectedPUT {
                if requested.hasPrefix("/peer") { return status(id, code: 3, context: context) }
                lookups += 1
                switch (fault.phase, lookups) {
                case (.ordinary, 1), (.directory, 1), (.beforeLink, 3), (.afterLink, 4):
                    return status(id, code: 3, context: context)
                default: break
                }
            }
            if let fault = directory.rejectedLookup {
                lookups += 1
                switch (fault.phase, lookups) {
                case (.beforeOpen, 1), (.afterOpen, 4): return status(id, code: 3, context: context)
                case (.beforeOpen, 2): return holdMetadata(id, until: fault.reply, context: context)
                default: break
                }
            }
            let path = directory.redirects[requested] ?? requested
            send(context) {
                $0.writeInteger(UInt8(104)); $0.writeInteger(id); $0.writeInteger(UInt32(1))
                $0.writeFakeString(path); $0.writeFakeString(path); $0.writeInteger(UInt32(0))
            }
        case 11: // OPENDIR
            if let path = packet.readFakeString(), let entries = directory.children[path] {
                recorder.record("opendir " + path)
                for request in heldTypes {
                    send(context) {
                        $0.writeInteger(UInt8(105)); $0.writeInteger(request)
                        $0.writeInteger(UInt32(4)); $0.writeInteger(UInt32(0o100600))
                    }
                }
                heldTypes.removeAll()
                children[path] = entries[...]
                return send(context) { $0.writeInteger(UInt8(102)); $0.writeInteger(id); $0.writeFakeString(path) }
            }
            recorder.record("opendir")
            if closed { cursor = 0; exhausted = false; closed = false; readdirCount = 0 }
            send(context) { $0.writeInteger(UInt8(102)); $0.writeInteger(id); $0.writeFakeString("dir") }
        case 12: // READDIR
            if let path = packet.readFakeString(), let remaining = children[path] {
                recorder.record("readdir " + path)
                guard let name = remaining.first else { return status(id, code: 1, context: context) }
                children[path] = remaining.dropFirst()
                return send(context) {
                    $0.writeInteger(UInt8(104)); $0.writeInteger(id); $0.writeInteger(UInt32(1))
                    $0.writeFakeString(name); $0.writeFakeString(name)
                    $0.writeInteger(UInt32(4)); $0.writeInteger(directory.modes[name] ?? 0o100600)
                }
            }
            recorder.record("readdir")
            readdirCount += 1
            hold(.readdir(id, readdirCount - 1), context: context)
        case 4: // CLOSE
            if let path = packet.readFakeString(), children.removeValue(forKey: path) != nil {
                recorder.record("close " + path)
                return status(id, code: 0, context: context)
            }
            recorder.record("close")
            if directory.stallClose { return }
            hold(.close(id), context: context)
        case 200 where directory.rejectedPUT != nil && packet.readFakeString() == "hardlink@openssh.com":
            recorder.record("link")
            status(id, code: 0, context: context)
        default:
            if directory.rejectedPUT != nil, type == 13 || type == 18 { recorder.record("unexpected mutation") }
            status(id, code: 8, context: context)
        }
    }

    private func holdMetadata(_ id: UInt32, until gate: ListingGate, occupied: Bool = false, context: ChannelHandlerContext) {
        let loop = context.eventLoop
        let bound = NIOLoopBoundBox((self, context), eventLoop: loop)
        recorder.record(occupied ? "held final" : "held")
        Task {
            await gate.wait()
            loop.execute {
                let (handler, context) = bound.value
                guard context.channel.isActive else { return }
                if occupied {
                    handler.emptyFileAttributes(id, context: context)
                    handler.recorder.record("answered final")
                } else { handler.status(id, code: 2, context: context) }
            }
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
            if let filename = directory.rawFilenames[cursor] {
                cursor += 1
                return send(context) {
                    $0.writeInteger(UInt8(104)); $0.writeInteger(id); $0.writeInteger(UInt32(1))
                    $0.writeInteger(UInt32(filename.count)); $0.writeBytes(filename); $0.writeFakeString("file")
                    $0.writeInteger(UInt32(4)); $0.writeInteger(UInt32(0o100644))
                }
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
                    buffer.writeFakeString(name); buffer.writeFakeString(name)
                    if let mode = directory.modes[name] ?? directory.defaultMode {
                        buffer.writeInteger(UInt32(5)); buffer.writeInteger(directory.fileSize); buffer.writeInteger(mode)
                    } else { buffer.writeInteger(UInt32(0)) }
                }
            }
        }
    }

    private func emptyFileAttributes(_ id: UInt32, context: ChannelHandlerContext) {
        send(context) {
            $0.writeInteger(UInt8(105)); $0.writeInteger(id)
            $0.writeInteger(UInt32(13)) // size, permissions, access and modification times
            $0.writeInteger(UInt64(0)); $0.writeInteger(UInt32(0o100600))
            $0.writeInteger(UInt32(1_700_000_000)); $0.writeInteger(UInt32(1_700_000_000))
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
    mutating func readFakeString() -> String? {
        guard let length: UInt32 = readInteger() else { return nil }
        return readString(length: Int(length))
    }

    mutating func writeFakeString(_ value: String) {
        writeInteger(UInt32(value.utf8.count))
        writeString(value)
    }
}
