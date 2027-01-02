import XCTest
import Foundation
import os
import Crypto
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import Citadel
import Logging
import SQLite3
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

    func testFolderPUTRecordsCleanupCloseRefusalOnceEvenAfterADeniedWrite() async throws {
        for denyWrite in [false, true] {
            let state = OSAllocatedUnfairLock(initialState: LinkUpload(link: nil, denyWrite: denyWrite, closeStatus: 3))
            let (service, profile, _) = try await transferWalk(FakeDirectory(entries: [], upload: state))
            let host = service.host(profile), batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let local = temporaryURL(), date = Date(timeIntervalSince1970: 1_700_000_000)
            try Data([1]).write(to: local)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: local.path)
            let partial = UploadRequest.partialName(for: UUID())
            let source = try FolderUploadSource(url: local, version: .init(size: 1, modifiedAt: date))
            let intents = LockedList<FolderMember.State>(), refusals = LockedList<FolderMember.State>()
            let attempt = FolderUploadAttempt(requiresExclusivePublication: false,
                rejected: { refusals.add($0) }, checkpoint: { intents.add($0) })
            do {
                _ = try await host.uploadFile(profile: profile,
                    request: .init(directory: "/fake", name: "file", conflict: .fail, partialName: partial, limit: 1),
                    source: source, batch: batch, folderUpload: FolderUploadPublication(attempt: attempt, source: source),
                    started: { _, _ in }, progress: { sample in
                        XCTAssertFalse(sample.isComplete)
                        // Cancel the sender after the last ACK, before the normal CLOSE bundle.
                        if sample.receivedBytes == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                    })
                XCTFail("A failed cleanup must not publish")
            } catch is CancellationError { XCTAssertFalse(denyWrite) }
            catch RemoteFileError.permissionDenied { XCTAssertTrue(denyWrite) }
            await host.endSnapshotBatch(batch)
            XCTAssertEqual(intents.values, [.writing])
            XCTAssertEqual(refusals.values, [.writing])
            XCTAssertEqual(attempt.failureBeforeStop as? RemoteUploadError, .refused)
            XCTAssertEqual(attempt.outcome, .temporary)
            let result = state.withLock { $0 }
            XCTAssertEqual(result.closes, 1)
            XCTAssertEqual(result.files, ["/fake/" + partial: denyWrite ? Data() : Data([1])])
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

    @MainActor func testManagedRetryPreservesAnUnidentifiedPartialThroughCleanupBeforeAndAfterOpen() async throws {
        let bytes = Data("prefix and the rest".utf8), prefix = Data(bytes.prefix(6))
        let name = "report.bin"
        for swap in [false, true] {
            let state = OSAllocatedUnfairLock(initialState: LinkUpload(link: nil))
            let (service, profile, _) = try await transferWalk(FakeDirectory(entries: [], upload: state))
            let local = temporaryURL(), directory = temporaryURL()
            try bytes.write(to: local)
            let seed = OverlappingUploadFixture(failures: [name: RemoteFileError.connectionEnded])
            await seed.releaseAll()
            let first = try TransferManager(directory: directory)
            let id = try await first.enqueueUpload(consuming: local, named: name, to: profile, directory: "/fake", service: seed)
            try await waitUntil { first.activeID == nil }
            XCTAssertEqual(first.items[0].state, .failed)
            XCTAssertTrue(first.items[0].partialVersion?.allowsResume == true)
            XCTAssertEqual(first.items[0].sentBytes, 1)
            let partial = "/fake/" + UploadRequest.partialName(for: id)
            state.withLock {
                $0 = LinkUpload(link: swap ? nil : partial, files: [LinkUpload.target: prefix], omitLinkType: true)
                if swap { $0.files[partial] = prefix; $0.replaceOnOpen = partial }
            }
            let manager = try TransferManager(directory: directory)
            var failures = [RemoteUploadError]()
            try manager.retry(id, profiles: [profile], service: service, onFailure: { error, _ in
                if let refusal = error as? RemoteUploadError { failures.append(refusal) }
            }, onCompletion: { _ in XCTFail("An unidentified partial was published") })
            try await waitUntil { manager.activeID == nil }
            XCTAssertEqual(manager.items[0].state, .failed)
            XCTAssertNil(manager.items[0].partialVersion)
            XCTAssertEqual(manager.items[0].sentBytes, 0)
            XCTAssertEqual(manager.arrivals(on: profile.id, in: "/fake"), 0)
            XCTAssertEqual(failures, [.refused])
            let result = state.withLock { $0 }
            XCTAssertEqual(result.link, partial)
            XCTAssertEqual(result.openedTarget, swap)
            XCTAssertEqual(result.files, [LinkUpload.target: prefix])
            XCTAssertEqual(result.readlinks, 0)
            XCTAssertEqual(result.removals, [])
            XCTAssertEqual(result.partialLooks, swap ? 2 : 1, "A failed preflight must not schedule cleanup")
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

    func testSavedCleanupAcceptsOnlyStableHandleAndNameEvidenceAcrossTheRead() async throws {
        let directory = try temporaryFolder(), file = directory.appendingPathComponent("source")
        let modified = Date(timeIntervalSince1970: 1_790_000_000)
        try Data("test".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        let lease = try XCTUnwrap(StagedUploadLease(file: file, in: directory))
        let check = SavedUploadCheck(source: .local(lease), version: .init(size: 4, modifiedAt: modified), confirmed: 1)
        let profile = ConnectionProfile(name: "Cleanup", host: "localhost", username: "test", identityID: UUID())
        let path = "/fake/" + UploadRequest.partialName(for: UUID())
        for change in CleanupChange.allCases {
            let server = try await FakeSFTPServer.start(FakeDirectory(entries: [], cleanupChange: change))
            addTeardownBlock { try? await server.stop() }
            let client = try await server.connect()
            addTeardownBlock { try? await client.close() }
            let sftp = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
            let initial = try await sftp.sendLinkAttributes(at: path).get()
            do {
                try await SFTPRemoteFileService.removeVerifiedPartial(initial, path: path, directory: "/fake", profile: profile,
                                                                      check: check, reader: nil, sftp: sftp)
                XCTAssertEqual(change, .atimeOnly)
            } catch let failure as RemoteUploadError {
                XCTAssertNotEqual(change, .atimeOnly)
                XCTAssertEqual(failure, change == .groupAtClose ? .sourceChanged : .refused)
            }
            let events = server.recorder.requests
            XCTAssertEqual(events.filter { $0 == "remove" }.count, change == .atimeOnly ? 1 : 0, "\(change)")
            if change == .missingOwner || change == .groupAtOpen {
                XCTAssertFalse(events.contains("read"))
            } else {
                XCTAssertTrue(events.contains("read"))
                XCTAssertEqual(events.filter { $0 == "lstat" }.count, change == .groupAtClose ? 1 : 2)
            }
        }
    }

    func testActiveCleanupRequiresAClosedWriterAndBoundsTheWholePartialBySubmittedBytes() async throws {
        let server = try await FakeSFTPServer.start(FakeDirectory(entries: [], cleanupChange: .atimeOnly))
        addTeardownBlock { try? await server.stop() }
        let client = try await server.connect()
        addTeardownBlock { try? await client.close() }
        let sftp = try await client.openSFTP(logger: FakeSFTPServer.quietLogger)
        let profile = ConnectionProfile(name: "Cleanup", host: "localhost", username: "test", identityID: UUID())
        let modified = Date(timeIntervalSince1970: 1_790_000_000)
        let version = TransferSourceVersion(size: 8, modifiedAt: modified)
        // The scripted server reports a regular 4-byte file, with contents "test".
        // A reply can lag a write, but the file can never contain unissued bytes.
        let cases: [(start: UInt64, confirmed: UInt64, submitted: UInt64?, source: String, remove: Bool)] = [
            (0, 1, 4, "testmore", true), (2, 2, 6, "testmore", true),
            (0, 0, 0, "testmore", false), (0, 1, 3, "testmore", false),
            (0, 5, 6, "testmore", false), (5, 1, 6, "testmore", false),
            (0, 0, 9, "testmore", false), (0, 1, nil, "testmore", false),
            (0, 4, 4, "Testmore", false)
        ]
        for item in cases {
            let directory = try temporaryFolder(), stage = directory.appendingPathComponent("source")
            try Data(item.source.utf8).write(to: stage)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: stage.path)
            let lease = try XCTUnwrap(StagedUploadLease(file: stage, in: directory))
            let path = "/fake/" + UploadRequest.partialName(for: UUID())
            let active = UploadHandleState()
            if let submitted = item.submitted {
                let file = try await sftp.openFile(filePath: path, flags: .write)
                await active.closeAfterFailure(file, version: version, start: item.start, submitted: submitted)
                XCTAssertEqual(active.closed?.submitted, submitted)
            }
            let check = SavedUploadCheck(source: .local(lease), version: version, confirmed: item.confirmed, active: active)
            let initial = try await sftp.sendLinkAttributes(at: path).get()
            let before = server.recorder.requests.count
            do {
                try await SFTPRemoteFileService.removeVerifiedPartial(initial, path: path, directory: "/fake", profile: profile,
                                                                      check: check, reader: nil, sftp: sftp)
                XCTAssertTrue(item.remove)
            } catch RemoteUploadError.refused { XCTAssertFalse(item.remove) }
            let events = server.recorder.requests.dropFirst(before)
            XCTAssertEqual(events.contains("remove"), item.remove, "\(item)")
            if !item.remove && item.source == "testmore" { XCTAssertFalse(events.contains("read"), "\(item)") }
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

    func testFolderGETExpiryVetoesWideRefillsBeforeSuccessfulLookupDrains() async throws {
        for cancel in [false, true] {
            let peerGate = ListingGate(), lookupGate = ListingGate()
            let held = LockedTestFlag(), returned = LockedTestFlag()
            let script = FakeDirectory(entries: [], emptyFile: "/fake/peer", heldRealPath: ("/fake/slow", lookupGate))
            let (service, profile, recorder) = try await transferWalk(script)
            let host = service.host(profile)
            let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let live = temporaryURL(), blocked = temporaryURL()
            // An unrelated user keeps the channel alive past the slow file's
            // deadline. Its progress must neither renew that deadline nor
            // close the channel underneath the slow file.
            let peer = Task {
                try await host.downloadFolderMember(profile: profile, path: "/fake/peer", canonicalRoot: "/fake",
                    destination: live, limit: 0, expectedSize: 0, expectedDate: nil, resumeVersion: nil,
                    batch: batch, progress: { progress in
                        if !progress.isComplete {
                            _ = held.setOnce()
                            await peerGate.wait()
                        }
                    })
            }
            addTeardownBlock { peer.cancel(); await peerGate.open(); await lookupGate.open() }
            try await waitUntil("a peer to hold the live channel") { held.isSet }
            await host.setTransferTimings(idle: cancel ? .seconds(30) : .milliseconds(500), closeGrace: .seconds(8))
            let slow = Task {
                defer { _ = returned.setOnce() }
                return try await host.downloadFolderMember(profile: profile, path: "/fake/slow", canonicalRoot: "/fake",
                    destination: blocked, limit: 0, expectedSize: 0, expectedDate: nil, resumeVersion: nil,
                    batch: batch, progress: { _ in XCTFail("The delayed file should never reach OPEN") })
            }
            addTeardownBlock { slow.cancel(); await lookupGate.open() }
            try await waitUntil("the outstanding lookup") { recorder.requests.contains("held realpath") }
            if cancel {
                slow.cancel()
            } else {
                try await waitUntil("a timeout veto before the successful reply", within: .seconds(4)) {
                    batch.downloadCheckFailed.isSet || returned.isSet
                }
            }
            XCTAssertEqual(batch.peakFiles, 2)
            XCTAssertFalse(returned.isSet)
            XCTAssertEqual(batch.downloadCheckFailed.isSet, !cancel)
            await lookupGate.open()
            do { _ = try await slow.value; XCTFail("The delayed GET should stop") }
            catch RemoteFileError.timedOut where !cancel {}
            catch is CancellationError where cancel {}
            XCTAssertTrue(recorder.requests.contains("answered realpath"))
            XCTAssertEqual(batch.downloadCheckFailed.isSet, !cancel)
            XCTAssertFalse(batch.drainsFailedCheck)
            XCTAssertFalse(FileManager.default.fileExists(atPath: blocked.path))
            await peerGate.open()
            _ = try await peer.value
            await host.endSnapshotBatch(batch)
            XCTAssertEqual(try Data(contentsOf: live), Data())
            XCTAssertEqual(recorder.requests.filter { $0 == "open" }.count, 1)
        }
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
                let listed: UInt64 = phase == .changedSize ? 1 : 0
                let first = Task {
                    defer { _ = returned.setOnce() }
                    return try await host.downloadFolderMember(profile: profile, path: path, canonicalRoot: "/fake",
                        destination: blocked, limit: Int(listed), expectedSize: listed, expectedDate: nil, resumeVersion: nil,
                        batch: batch, progress: { progress.add($0) })
                }
                addTeardownBlock { first.cancel(); await reply.open() }
                try await waitUntil("the unanswered sibling") {
                    (recorder.requests.contains("held") && batch.downloadCheckFailed.isSet) || returned.isSet
                }
                XCTAssertTrue(recorder.requests.contains("held"))
                XCTAssertTrue(batch.downloadCheckFailed.isSet)
                XCTAssertTrue(batch.drainsFailedCheck)

                // A complete GET on the very same channel is a barrier after the denial.
                // The rejected operation keeps its slot even if CLOSE is already on the wire.
                _ = try await host.downloadFolderMember(profile: profile, path: path, canonicalRoot: "/fake",
                    destination: peer, limit: 0, expectedSize: 0, expectedDate: nil, resumeVersion: nil,
                    batch: batch, progress: { _ in })
                XCTAssertEqual(try Data(contentsOf: peer), Data())
                XCTAssertEqual(batch.peakFiles, 2)
                XCTAssertFalse(returned.isSet)
                XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, phase.closeSent ? 2 : 1)
                if cancel { first.cancel() } else { await reply.open() }
                try await waitUntil("late reply or channel retirement", within: .seconds(4)) { returned.isSet }
                XCTAssertFalse(batch.drainsFailedCheck, "A settled file no longer holds back the folder")
                do { _ = try await first.value; XCTFail("The rejected lookup must fail") }
                catch is CancellationError where cancel {}
                catch RemoteResourceError.changed where !cancel && phase == .changedSize {}
                catch RemoteFileError.permissionDenied where !cancel && phase != .changedSize {}
                await reply.open()
                await host.endSnapshotBatch(batch)
                if !cancel {
                    XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, phase == .beforeOpen ? 1 : 2)
                }
                // Only a rejection after EOF can have reached the initial progress callback
                // and the private staging file. Neither a byte nor completion was reported.
                XCTAssertEqual(progress.values, phase == .finalClose ? [.init(totalBytes: 0)] : [])
                XCTAssertEqual(FileManager.default.fileExists(atPath: blocked.path), phase == .finalClose)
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
            let peers = ReadPeers(blockedSize: phase == .finalClose ? 0 : 1)
            let transport = CheckedFolderService(live: FolderSFTPService(job, service), peers: peers)
            let root = temporaryURL()
            let queue = try FolderTransferManager(directory: root)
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
            XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, phase.closeSent ? 1 : 0)
            await reply.open()
            try await waitUntil("the held metadata and channel to drain") { queue.activeID == nil }
            let result = try XCTUnwrap(queue.items.first)
            XCTAssertEqual(result.failed, 1)
            XCTAssertEqual(result.completedFiles, 127)
            XCTAssertEqual(result.bytes, 127)
            XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, phase == .beforeOpen ? 0 : 1)
            let ledger = try FolderLedger(directory: FolderLocal(root: root, job: job).ledger, create: false)
            defer { try? ledger.close() }
            let blocked = try XCTUnwrap(ledger.member(path: "blocked"))
            XCTAssertEqual(blocked.state, .failed)
            XCTAssertEqual(blocked.problem, phase == .changedSize ? FolderTransferWorker.changedSource
                                                                  : RemoteFileError.permissionDenied.localizedDescription)
        }
    }

    @MainActor
    func testFolderGETPauseDuringGrowthCloseInvalidatesOnlyTheChangedPartial() async throws {
        try await checkFolderGETRestart(.pause)
    }

    @MainActor
    func testFolderGETExpiryDuringGrowthCloseInvalidatesTheChangedPartial() async throws {
        try await checkFolderGETRestart(.expire)
    }

    @MainActor
    func testFolderGETGrowthWithoutInterruptionStillReportsTheChange() async throws {
        try await checkFolderGETRestart(.reject)
    }

    @MainActor
    func testFolderGETFailedCloseCannotHideAChangedFinalDate() async throws {
        try await checkFolderGETRestart(.finalDate)
    }

    @MainActor
    func testFolderGETRejectedPartialCannotResumeAfterJournalRollback() async throws {
        try await checkFolderGETRestart(.busy)
    }

    @MainActor
    func testFolderGETRetryCannotRearmRejectedBytesAfterFailedUnlinkAndOpen() async throws {
        try await checkFolderGETRestart(.blockedUnlink)
    }

    @MainActor
    func testFolderGETRejectedPartialSurvivesNeitherRollbackNorBlockedCleanup() async throws {
        try await checkFolderGETRestart(.bothBlocked)
    }

    @MainActor
    func testFolderGETRejectedPartialCannotRetryWithoutAnyDurableCorrection() async throws {
        try await checkFolderGETRestart(.storageUnavailable)
    }

    @MainActor
    func testFolderGETDeniedPathStillRejectsAChangedHandle() async throws {
        try await checkInterruptedResume(.changedDate)
        try await checkInterruptedResume(.changedSizeBeforePathReply)
    }

    @MainActor
    func testFolderGETDeniedPathKeepsAnAgreeingHandleResumable() async throws {
        try await checkInterruptedResume(.matchingAttributes)
    }

    @MainActor
    func testFolderGETShortMismatchSurvivesTheNextReadFailure() async throws {
        try await checkInterruptedResume(.changedOverlap)
    }

    @MainActor
    func testFolderGETShortAgreementSurvivesTheNextReadFailure() async throws {
        try await checkInterruptedResume(.matchingOverlap)
    }

    @MainActor
    func testFolderGETEmptyAndOverlongOverlapRepliesCannotAdmitThePrefix() async throws {
        try await checkInterruptedResume(.emptyOverlap)
        try await checkInterruptedResume(.overlongOverlap)
    }

    @MainActor
    func testFolderGETFailedTruncateRevokesAMismatchingPrefix() async throws {
        try await checkInterruptedResume(.blockedTruncate)
    }

    @MainActor
    func testFolderGETOverlongPayloadBeyondTheListedEndRevokesThePartial() async throws {
        try await checkInterruptedResume(.overlongPayload)
    }

    func testManagedGETChecksEachReadableOverlapSliceWithoutChangingTheFile() async throws {
        let partial = temporaryURL(), bytes = Data("abcdef".utf8)
        try bytes.write(to: partial)
        for changed in [false, true] {
            let reads = LockedList<UInt64>()
            let start = try await SFTPRemoteFileService.resumableOffset(destination: partial, size: 6, limit: 6) { offset, amount in
                reads.add(offset)
                XCTAssertEqual(offset + UInt64(amount), 6)
                // The readable region starts past the packet header. The second
                // short reply can disprove the prefix before the third READ.
                var buffer: ByteBuffer
                switch offset {
                case 0: buffer = ByteBuffer(string: "#a")
                case 1: buffer = ByteBuffer(string: changed ? "#bX" : "#bc")
                case 3: buffer = ByteBuffer(string: "#def")
                default: throw RemoteFileError.invalidPath
                }
                buffer.moveReaderIndex(forwardBy: 1)
                return buffer
            }
            XCTAssertEqual(start, changed ? 0 : 6)
            XCTAssertEqual(reads.values, changed ? [0, 1] : [0, 1, 3])
            XCTAssertEqual(try Data(contentsOf: partial), bytes)
        }
    }

    @MainActor
    private func folderGETManager(_ root: URL, job: FolderTransfer, script: FolderGETScript) throws -> FolderTransferManager {
        let queue = try FolderTransferManager(directory: root)
        queue.availableBytes = { _ in Int64.max }
        queue.setForeground(true, sceneID: UUID())
        addTeardownBlock { @MainActor in
            queue.cancel(job.id)
            await script.probe.open()
            await script.close.open()
            try await waitUntil { queue.activeID == nil }
        }
        return queue
    }

    @MainActor
    private func checkInterruptedResume(_ fault: FolderGETScript.ResumeFault) async throws {
        let script = FolderGETScript(changeDate: false, resumeFault: fault)
        let (service, profile, recorder) = try await transferWalk(FakeDirectory(entries: ["file"], download: script))
        let keys = await service.trustedHostKeys(for: profile)
        let job = FolderTransfer(profile: profile, name: "fake", remotePath: "/fake", direction: .download,
                                 trusted: try XCTUnwrap(keys))
        let root = temporaryURL(), files = FileManager.default
        let locations = FolderLocal(root: root, job: job)
        func member(_ item: FolderTransfer) throws -> FolderMember {
            let ledger = try FolderLedger(directory: locations.ledger, restoring: item)
            let file = try XCTUnwrap(ledger.member(path: "file"))
            try ledger.close()
            return file
        }

        // Pause a valid A+B after EOF and the final FSTAT but before CLOSE returns.
        let first = try folderGETManager(root, job: job, script: script)
        try first.start(job, source: nil, service: FolderSFTPService(job, service))
        try await waitUntil { recorder.requests.contains("close file") || first.activeID == nil }
        XCTAssertEqual(first.activeID, job.id)
        first.pause(job.id)
        await script.close.open()
        try await waitUntil { first.activeID == nil }
        let paused = try XCTUnwrap(first.items.first)
        XCTAssertEqual(paused.state, .paused)
        let initial = try member(paused), size = UInt64(script.original.count)
        XCTAssertEqual(initial.versionSize, size)
        XCTAssertEqual(initial.versionDate, script.date)
        let partial = locations.partial(initial)
        XCTAssertEqual(try Data(contentsOf: partial), script.original)
        if fault == .overlongPayload {
            // Leave one payload byte to request, in addition to the EOF probe.
            let handle = try FileHandle(forWritingTo: partial)
            try handle.truncate(atOffset: size - 1)
            try handle.close()
        }

        _ = script.resuming.setOnce()
        let middle = try folderGETManager(root, job: job, script: script)
        try middle.retry(job.id, profile: profile, trusted: try XCTUnwrap(keys), service: service)
        if fault == .changedSizeBeforePathReply {
            try await waitUntil { recorder.requests.contains("sent changed size") || middle.activeID == nil }
            XCTAssertTrue(recorder.requests.contains("held"))
            await script.probe.open()
        }
        if fault == .blockedTruncate {
            // The immutable flag stops the unlink, but not a truncate through a descriptor
            // that is already open. Replace that with a read-only one, once it has been read.
            try await waitUntil { recorder.requests.contains("held overlap") || middle.activeID == nil }
            XCTAssertTrue(recorder.requests.contains("held overlap"))
            try files.setAttributes([.immutable: true], ofItemAtPath: partial.path)
            defer { try? files.setAttributes([.immutable: false], ofItemAtPath: partial.path) }
            try makeOpenDescriptorReadOnly(partial)
            await script.probe.open()
            try await waitUntil { middle.activeID == nil }
        } else {
            try await waitUntil { middle.activeID == nil }
        }
        let failed = try XCTUnwrap(middle.items.first)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.completedFiles, 0)
        XCTAssertThrowsError(try middle.completedURL(job.id))
        let interrupted = try member(failed)
        let block = UInt64(FolderGETScript.block)
        switch fault {
        case .changedDate, .matchingAttributes, .changedSizeBeforePathReply:
            XCTAssertTrue(recorder.requests.contains("post-open rejection"))
            XCTAssertTrue(recorder.requests.contains("resume fstat"))
            XCTAssertEqual(script.resumeOffsets.values, [])
            let originalError: RemoteFileError = fault == .changedSizeBeforePathReply ? .notFound : .permissionDenied
            XCTAssertEqual(interrupted.problem, originalError.localizedDescription)
        case .matchingOverlap:
            XCTAssertEqual(script.resumeOffsets.values, [block, block + block / 2])
            XCTAssertEqual(interrupted.problem, RemoteFileError.permissionDenied.localizedDescription)
        case .changedOverlap, .emptyOverlap, .overlongOverlap:
            XCTAssertEqual(script.resumeOffsets.values.first, block)
            XCTAssertEqual(interrupted.problem, RemoteFileError.permissionDenied.localizedDescription)
            XCTAssertEqual(try Data(contentsOf: partial), Data(), "Truncate before attempting another READ")
        case .blockedTruncate:
            XCTAssertEqual(script.resumeOffsets.values, [block])
            XCTAssertEqual(try Data(contentsOf: partial), script.original)
        case .overlongPayload:
            XCTAssertTrue(script.resumeOffsets.values.contains(size - 1))
            XCTAssertEqual(interrupted.problem, RemoteFileError.tooLarge(Int(size)).localizedDescription)
        }
        if fault.agrees {
            XCTAssertEqual(interrupted.versionSize, size)
            XCTAssertEqual(interrupted.versionDate, script.date)
            XCTAssertEqual(try Data(contentsOf: partial), script.original)
        } else if fault.rejectsPath || fault == .blockedTruncate || fault == .overlongPayload {
            XCTAssertNil(interrupted.versionSize)
            XCTAssertNil(interrupted.versionDate)
            if fault != .blockedTruncate { XCTAssertFalse(files.fileExists(atPath: partial.path)) }
        }

        // A' + B has the original size, date and last 64 KiB. Reopen the saved
        // job so neither a transient flag nor a new overlap can mask stale A.
        _ = script.retry.setOnce()
        let last = try folderGETManager(root, job: job, script: script)
        try last.retry(job.id, profile: profile, trusted: try XCTUnwrap(keys), service: service)
        try await waitUntil { last.activeID == nil }
        XCTAssertEqual(last.items.first?.state, .completed, last.items.first?.message ?? "")
        let output = try last.completedURL(job.id).appendingPathComponent("file")
        XCTAssertEqual(script.fileOffsets.values.min(), fault.agrees ? block : 0)
        XCTAssertEqual(try Data(contentsOf: output), fault.agrees ? script.original : script.rewritten)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: locations.partials.path), [])
    }

    private func makeOpenDescriptorReadOnly(_ url: URL) throws {
        let reader = open(url.path, O_RDONLY | O_CLOEXEC)
        guard reader >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(reader) }
        var expected = stat()
        XCTAssertEqual(fstat(reader, &expected), 0)
        let writers = (0..<getdtablesize()).filter { fd in
            var info = stat()
            return fd != reader && fstat(fd, &info) == 0 && info.st_dev == expected.st_dev && info.st_ino == expected.st_ino
        }
        XCTAssertEqual(writers.count, 1)
        for fd in writers { XCTAssertEqual(dup2(reader, fd), fd) }
    }

    private enum GETStop { case pause, expire, reject, finalDate, busy, blockedUnlink, bothBlocked, storageUnavailable }

    @MainActor
    private func checkFolderGETRestart(_ stop: GETStop) async throws {
        let script = FolderGETScript(changeDate: stop == .finalDate)
        let names = stop == .pause ? ["file", "peer"] : ["file"]
        let blockedUnlink = stop == .blockedUnlink || stop == .bothBlocked
        let busy = stop == .busy || stop == .bothBlocked || stop == .storageUnavailable
        let (service, profile, recorder) = try await transferWalk(FakeDirectory(entries: names, download: script))
        let keys = await service.trustedHostKeys(for: profile)
        let job = FolderTransfer(profile: profile, name: "fake", remotePath: "/fake", direction: .download,
                                 trusted: try XCTUnwrap(keys))
        let root = temporaryURL(), files = FileManager.default
        let locations = FolderLocal(root: root, job: job)
        @MainActor func manager() throws -> FolderTransferManager {
            try folderGETManager(root, job: job, script: script)
        }
        let queue = try manager()
        let live = FolderSFTPService(job, service)
        if stop == .expire { await live.host.setTransferTimings(idle: .seconds(3), closeGrace: .seconds(1)) }
        try queue.start(job, source: nil, service: live)
        // READs can be answered out of order. Do not report the extra byte until both
        // blocks of every file are on disk and the unchanged peer is awaiting CLOSE.
        try await waitUntil("the complete private files before the EOF probe") {
            if queue.activeID == nil { return true }
            guard recorder.requests.contains("probe file"),
                  stop != .pause || recorder.requests.contains("close peer"),
                  let urls = try? files.contentsOfDirectory(at: locations.partials, includingPropertiesForKeys: nil),
                  urls.count == names.count else { return false }
            return try urls.allSatisfy { try Data(contentsOf: $0) == script.original }
        }
        XCTAssertEqual(queue.activeID, job.id)
        let partials = try files.contentsOfDirectory(at: locations.partials, includingPropertiesForKeys: nil)
        let partial = try XCTUnwrap(partials.first)
        let displaced = root.appendingPathComponent("held")
        if blockedUnlink {
            // A directory cannot be unlinked as a file. Restore the stale single-link
            // bytes before Retry, then interrupt that attempt before it opens them.
            try files.moveItem(at: partial, to: displaced)
            try files.createDirectory(at: partial, withIntermediateDirectories: false)
        }
        var reader: OpaquePointer?
        defer { if let reader { sqlite3_close(reader) } }
        if busy {
            let database = locations.ledger.appendingPathComponent("members.sqlite")
            XCTAssertEqual(sqlite3_open_v2(database.path, &reader, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(reader, "PRAGMA query_only=ON; BEGIN; SELECT * FROM members", nil, nil, nil), SQLITE_OK)
        }
        // The job root no longer passes the private-directory check. Neither
        // deletion nor a fallback marker can now be trusted, even on a retry.
        if stop == .storageUnavailable {
            try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locations.directory.path)
        }
        defer {
            if stop == .storageUnavailable {
                try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locations.directory.path)
            }
        }
        await script.probe.open()
        try await waitUntil("cleanup after the checked GET") {
            recorder.requests.contains("close file") || queue.activeID == nil
        }
        if !busy && !blockedUnlink { XCTAssertTrue(recorder.requests.contains("close file")) }
        if stop == .pause {
            XCTAssertEqual(queue.activeID, job.id)
            queue.pause(job.id)
        }
        if stop != .expire { await script.close.open() }
        try await waitUntil("the folder GET to drain") { queue.activeID == nil }
        if let held = reader {
            XCTAssertEqual(sqlite3_close(held), SQLITE_OK)
            reader = nil
        }
        let stopped = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(stopped.state, stop == .pause ? .paused : .failed, stopped.message ?? "")
        XCTAssertEqual(stopped.completedFiles, 0)
        XCTAssertThrowsError(try queue.completedURL(job.id))
        if stop == .storageUnavailable {
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locations.directory.path)
            XCTAssertFalse(stopped.canRetry)
            XCTAssertGreaterThanOrEqual(stopped.reservation, UInt64(script.original.count))
            let restored = try manager()
            XCTAssertEqual(restored.items, [stopped])
            XCTAssertThrowsError(try restored.retry(job.id, profile: profile, trusted: try XCTUnwrap(keys), service: service))
            XCTAssertEqual(try Data(contentsOf: partial), script.original)
            try restored.remove(job.id)
            try await waitUntil { restored.items.isEmpty }
            XCTAssertFalse(files.fileExists(atPath: locations.directory.path))
            return
        }
        XCTAssertTrue(stopped.canRetry)
        let store = try FolderLedger(directory: locations.ledger, restoring: stopped)
        let file = try XCTUnwrap(store.member(path: "file"))
        XCTAssertFalse(files.fileExists(atPath: locations.file(file).path))
        if busy {
            XCTAssertEqual(stopped.message, FolderLedger.Failure.database(SQLITE_BUSY).errorDescription)
            XCTAssertEqual(file.versionSize, UInt64(script.original.count), "The correction rolled back")
        } else {
            XCTAssertNil(file.versionSize)
            XCTAssertNil(file.versionDate)
        }
        switch stop {
        case .pause:
            let peer = try XCTUnwrap(store.member(path: "peer"))
            XCTAssertEqual(peer.versionSize, UInt64(script.original.count))
            XCTAssertEqual(peer.versionDate, script.date)
            XCTAssertEqual(try Data(contentsOf: locations.partial(peer)), script.original)
        case .expire: XCTAssertEqual(file.problem, RemoteFileError.timedOut.localizedDescription)
        case .reject: XCTAssertEqual(file.problem, FolderTransferWorker.changedSource)
        case .finalDate: XCTAssertEqual(file.problem, RemoteFileError.permissionDenied.localizedDescription)
        default: break
        }
        try store.close()
        if blockedUnlink {
            XCTAssertEqual(partial.lastPathComponent, file.id.uuidString)
            try files.removeItem(at: partial)
            try files.moveItem(at: displaced, to: partial)
            _ = script.denyNextOpen.setOnce()
            let interrupted = try manager()
            try interrupted.retry(job.id, profile: profile, trusted: try XCTUnwrap(keys), service: service)
            try await waitUntil { interrupted.activeID == nil }
            XCTAssertEqual(interrupted.items.first?.state, .failed)
            XCTAssertTrue(recorder.requests.contains("denied file"))
        }
        XCTAssertFalse(files.fileExists(atPath: locations.partial(file).path))
        _ = script.retry.setOnce()
        let restored = try manager()
        try restored.retry(job.id, profile: profile, trusted: try XCTUnwrap(keys), service: service)
        try await waitUntil("reopening the folder and publishing the checked bytes") { restored.activeID == nil }
        XCTAssertEqual(restored.items.first?.state, .completed, restored.items.first?.message ?? "")
        let output = try restored.completedURL(job.id)
        // The wire order within one READ window is unspecified. Only a full restart
        // requests byte zero. A resumed complete partial reads just its last 64 KiB.
        XCTAssertEqual(script.fileOffsets.values.min(), 0)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("file")), script.rewritten)
        if stop == .pause {
            XCTAssertEqual(script.peerOffsets.values.min(), UInt64(FolderGETScript.block))
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("peer")), script.original)
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: locations.partials.path), [])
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
            catch RemoteUploadError.destinationExists(let name) where phase == .occupied {
                XCTAssertEqual(name, "file")
            }
            catch RemoteFileError.connectionEnded where phase == .lateWrite {}
            // A refused look at the final name is not evidence that it is free.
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
    private func startHeldPUT(_ script: FakeDirectory, files: [String: Data], expire: Bool = false) async throws
        -> (FolderTransferManager, FolderTransfer, URL, CheckedFolderService, FakeRecorder) {
        let (service, profile, recorder) = try await transferWalk(script)
        let keys = await service.trustedHostKeys(for: profile)
        let job = FolderTransfer(profile: profile, name: "fake", remotePath: "/fake", direction: .upload,
                                 trusted: try XCTUnwrap(keys))
        let transport = CheckedFolderService(live: FolderSFTPService(job, service), expirePUT: expire)
        let root = temporaryURL(), source = try temporaryFolder()
        for (name, data) in files {
            let url = source.appendingPathComponent(name)
            try data.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                                  ofItemAtPath: url.path)
        }
        let queue = try FolderTransferManager(directory: root)
        queue.availableBytes = { _ in Int64.max }
        queue.setForeground(true, sceneID: UUID())
        try queue.start(job, source: source, service: transport)
        addTeardownBlock { @MainActor in
            queue.cancel(job.id)
            await script.occupiedReply?.open()
            await script.rejectedPUT?.reply.open()
            try await waitUntil("the stopped PUT to release its ledger") { queue.activeID == nil }
        }
        return (queue, job, root, transport, recorder)
    }

    @MainActor
    func testPauseDuringPUTDrainCountsOnlyAConflictDecidedBeforeCancellation() async throws {
        for decided in [true, false] {
            let part = ListingGate(), final = ListingGate()
            let script = FakeDirectory(entries: [], rejectedPUT: (.occupied, part), occupiedReply: final)
            let (queue, job, root, transport, recorder) = try await startHeldPUT(script, files: ["file": Data([1])])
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

    @MainActor
    func testPausedFolderPUTCountsOnlyDefiniteCleanupCloseOrWriteRefusalsAfterReopen() async throws {
        enum Reply: CaseIterable { case refused, accepted, unanswered, bothRefused }
        for reply in Reply.allCases {
            let write = ListingGate()
            let refused = reply == .refused || reply == .bothRefused
            let script = FakeDirectory(entries: [], closeStatus: refused ? 3 : 0, stallClose: reply == .unanswered,
                                       rejectedPUT: (.lateWrite, write), pausedWriteStatus: reply == .bothRefused ? 3 : 0)
            let (queue, job, root, transport, recorder) = try await startHeldPUT(script, files: ["file": Data([1])])
            try await waitUntil("the outstanding WRITE") { recorder.requests.contains("held") || queue.activeID == nil }
            XCTAssertTrue(recorder.requests.contains("held"))
            let attempt = try XCTUnwrap(transport.attempts.values.first)
            XCTAssertEqual(attempt.outcome, .temporary)
            XCTAssertFalse(attempt.receivedRefusal)
            XCTAssertFalse(recorder.requests.contains("close"))
            queue.pause(job.id)
            try await waitUntil("Pause to reach the sender") { transport.cancelled.isSet || queue.activeID == nil }
            XCTAssertTrue(transport.cancelled.isSet)
            await write.open()
            if reply == .unanswered {
                try await waitUntil("the unanswered cleanup CLOSE") { recorder.requests.contains("close") || queue.activeID == nil }
                XCTAssertEqual(queue.activeID, job.id)
                await transport.live.host.closeSessionPreservingUnlockedIdentities()
            }
            try await waitUntil("cleanup CLOSE and the PUT journal to drain") { queue.activeID == nil }
            XCTAssertEqual(recorder.requests.filter { $0 == "write" || $0 == "close" }, ["write", "close"])
            XCTAssertFalse(recorder.requests.contains("fstat"), "Normal CLOSE must not have started")
            XCTAssertFalse(recorder.requests.contains("link"))
            XCTAssertFalse(recorder.requests.contains("unexpected mutation"))
            XCTAssertEqual(attempt.receivedRefusal, refused)
            XCTAssertEqual(attempt.outcome, .temporary)
            let restored = try FolderTransferManager(directory: root)
            let row = try XCTUnwrap(queue.items.first)
            XCTAssertEqual(restored.items.first, row)
            XCTAssertEqual(row.state, .paused)
            XCTAssertTrue(row.canRetry)
            XCTAssertEqual(row.failed, 0, "An unconfirmed file isn't also a failed one")
            XCTAssertEqual(row.awaitingConfirmation, 1)
            XCTAssertEqual(row.completedFiles, 0)
            XCTAssertEqual(row.bytes, 0)
            let ledger = try FolderLedger(directory: FolderLocal(root: root, job: job).ledger, create: false)
            let member = try XCTUnwrap(ledger.member(path: "file"))
            XCTAssertEqual(member.state, .writing)
            XCTAssertEqual(member.problem, refused ? RemoteUploadError.refused.localizedDescription : nil)
            XCTAssertEqual(try ledger.totals().failed, row.failed)
            try ledger.close()
            restored.setForeground(true, sceneID: UUID())
            let review = try await restored.reviewUpload(job.id)
            XCTAssertEqual(review.entries.map(\.path), ["file"])
            XCTAssertEqual(review.entries.map(\.canAcceptFinal), [false])
            XCTAssertEqual(review.maximumReadBytes, 2)
        }
    }

    @MainActor
    func testPauseDuringTheLastLookAtTheFinalNameNeverRequestsIt() async throws {
        for paused in [true, false] {
            let held = ListingGate()
            // The name proves free, so only Pause can stop the HARDLINK.
            let script = FakeDirectory(entries: [], rejectedPUT: (.finalName, held), finalNameStatus: 2)
            let (queue, job, root, transport, recorder) = try await startHeldPUT(script, files: ["file": Data()])
            try await waitUntil("the last look at the final name") {
                recorder.requests.contains("held") || queue.activeID == nil
            }
            XCTAssertTrue(recorder.requests.contains("held"))
            let attempt = try XCTUnwrap(transport.attempts.values.first)
            XCTAssertEqual(attempt.outcome, .temporary)
            if paused {
                queue.pause(job.id)
                try await waitUntil("Pause to reach the PUT") { transport.cancelled.isSet || queue.activeID == nil }
                XCTAssertTrue(transport.cancelled.isSet)
            }
            await held.open()
            try await waitUntil("the PUT and its journal to drain") { queue.activeID == nil }
            XCTAssertEqual(recorder.requests.filter { $0 == "link" }.count, paused ? 0 : 1)
            XCTAssertFalse(recorder.requests.contains("unexpected mutation"))
            XCTAssertEqual(attempt.outcome, paused ? .temporary : .publication)
            XCTAssertFalse(attempt.receivedRefusal)
            let row = try XCTUnwrap(queue.items.first)
            XCTAssertEqual(row.state, paused ? .paused : .failed)
            XCTAssertEqual(row.awaitingConfirmation, 1)
            XCTAssertEqual(row.completedFiles, 0)
            let ledger = try FolderLedger(directory: FolderLocal(root: root, job: job).ledger, create: false)
            defer { try? ledger.close() }
            XCTAssertEqual(try XCTUnwrap(ledger.member(path: "file")).state, paused ? .writing : .publishing)
        }
    }

    @MainActor
    func testFolderPUTTimeoutKeepsCloseRefusalWhileTimestampIsUnanswered() async throws {
        for decided in [true, false] { try await checkPUTTimeout(.close, decided: decided) }
    }

    @MainActor
    func testFolderPUTTimeoutKeepsNameConflictAndStopsAdmissionDuringPrivateLookup() async throws {
        for decided in [true, false] { try await checkPUTTimeout(.occupied, decided: decided) }
    }

    @MainActor
    private func checkPUTTimeout(_ phase: FakeDirectory.RejectedPUT, decided: Bool) async throws {
        let held = ListingGate(), closing = phase == .close
        let script = FakeDirectory(entries: [], closeStatus: closing && decided ? 3 : 0, stallClose: closing && !decided,
                                   rejectedPUT: (phase, held), occupiedReply: !closing && !decided ? held : nil)
        // Two files that cannot share the byte window. The first timeout must
        // stop the second PUT even when the first file has a nonfatal conflict.
        let large = Data(repeating: 1, count: 1 << 20)
        let files = closing ? ["file": Data()] : ["file": large, "other": large]
        let (queue, job, root, transport, recorder) = try await startHeldPUT(script, files: files, expire: true)
        try await waitUntil("the unanswered timestamp or private lookup") {
            recorder.requests.contains("held") || queue.activeID == nil
        }
        XCTAssertTrue(recorder.requests.contains("held"))
        let attempt = try XCTUnwrap(transport.attempts.values.first)
        if decided {
            try await waitUntil("a definite PUT failure ahead of expiry") {
                attempt.failureBeforeStop != nil || queue.activeID == nil
            }
            XCTAssertNotNil(attempt.failureBeforeStop)
        }
        try await waitUntil("the real transfer deadline and journal drain", within: .seconds(15)) { queue.activeID == nil }
        await held.open()
        XCTAssertTrue(transport.putTimedOut.isSet)
        XCTAssertEqual(transport.attempts.values.count, 1)
        XCTAssertEqual(attempt.failureBeforeStop != nil, decided)
        XCTAssertEqual(attempt.receivedRefusal, closing && decided)
        XCTAssertEqual(attempt.outcome, closing ? .temporary : .untouched)
        XCTAssertEqual(recorder.requests.filter { $0 == "open" }.count, closing ? 1 : 0)
        XCTAssertEqual(recorder.requests.filter { $0 == "close" }.count, closing ? 1 : 0)
        XCTAssertFalse(recorder.requests.contains("link"))
        XCTAssertFalse(recorder.requests.contains("unexpected mutation"))

        let restored = try FolderTransferManager(directory: root)
        let row = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(restored.items.first, row)
        XCTAssertEqual(row.state, .failed)
        XCTAssertTrue(row.canRetry)
        XCTAssertEqual(row.failed, closing ? 0 : 1)
        XCTAssertEqual(row.awaitingConfirmation, closing ? 1 : 0)
        XCTAssertEqual(row.completedFiles, 0)
        XCTAssertEqual(row.bytes, 0)
        let ledger = try FolderLedger(directory: FolderLocal(root: root, job: job).ledger, create: false)
        let members = try ledger.page(kind: .file, after: 0, limit: 2).map(\.member)
        XCTAssertEqual(members.count, files.count)
        let member = try XCTUnwrap(members.first)
        XCTAssertEqual(member.state, closing ? .writing : .failed)
        if decided {
            XCTAssertEqual(attempt.failureBeforeStop as? RemoteUploadError,
                           closing ? .refused : .destinationExists(member.path))
        }
        if !closing {
            XCTAssertEqual(members.last?.state, .started)
            XCTAssertNil(members.last?.problem)
        }
        let conflict = "This name is already in use. The existing item was left untouched. Resolve the conflict on the server, then retry."
        let reason = decided ? (closing ? RemoteUploadError.refused.localizedDescription : conflict)
                             : RemoteFileError.timedOut.localizedDescription
        XCTAssertEqual(member.problem, reason)
        XCTAssertEqual(row.message, member.path + " — " + reason)
        XCTAssertEqual(try ledger.totals().failed, closing ? 0 : 1)
        try ledger.close()
        if closing {
            restored.setForeground(true, sceneID: UUID())
            let review = try await restored.reviewUpload(job.id)
            XCTAssertEqual(review.entries.map(\.canAcceptFinal), [false])
            XCTAssertEqual(review.maximumReadBytes, 1)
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

    func testAFolderDownloadReadsWithinItsAllowanceAndTimesEachFolderOnce() async throws {
        let (folder, recorder) = try await folderDownload(FakeDirectory(
            entries: thousand, holdMilliseconds: 20, defaultMode: 0o100600, children: ["/fake/sub": ["member"]]))
        try await folder.list("/fake/sub", reads: 2) { _ in }
        XCTAssertNil(folder.folderTiming.sample, "Only the root gives a restored job its first window")
        XCTAssertEqual(folder.folderTiming.takeLookups().count, 1)
        for reads in [2, 8] {
            let received = LockedList<String>()
            try await folder.list("/fake", reads: reads) { page in
                for entry in page { received.add(entry.name) }
            }
            XCTAssertEqual(received.values, thousand)
            XCTAssertEqual(recorder.maxHeld, reads)
            XCTAssertNotNil(folder.folderTiming.sample)
            XCTAssertEqual(folder.folderTiming.takeLookups().count, 1, "Once for a folder, not for each page")
        }
        XCTAssertFalse(folder.folderTiming.omitsTypes)
    }

    /// The last of them waits for longer than the limit, but the server never falls silent for that long.
    func testManyFoldersListedTogetherOutlastTheLimitOnAServerThatAnswersInTurn() async throws {
        let paths = (0..<32).map { "/fake/\($0)" }
        let (folder, _) = try await folderDownload(FakeDirectory(
            entries: [], turnMilliseconds: 50, defaultMode: 0o100600,
            children: Dictionary(uniqueKeysWithValues: paths.map { ($0, ["member"]) })), timeout: 4)
        let received = LockedList<String>()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for path in paths {
                group.addTask { try await folder.list(path, reads: 2) { page in for entry in page { received.add(entry.path) } } }
            }
            // A size check waits behind them on the same channel. This server answers it with a refusal.
            try await Task.sleep(for: .milliseconds(100))
            do {
                _ = try await folder.details("/fake/0/member")
                XCTFail("The server refuses every STAT")
            } catch RemoteFileError.timedOut { XCTFail("The size check must outlast the limit too") } catch {}
            try await group.waitForAll()
        }
        XCTAssertEqual(Set(received.values), Set(paths.map { $0 + "/member" }))
    }

    private func folderDownload(_ directory: FakeDirectory, timeout: UInt64 = 15) async throws -> (FolderSFTPService, FakeRecorder) {
        let (service, profile, recorder) = try await transferWalk(directory, timeout: timeout)
        let keys = await service.trustedHostKeys(for: profile)
        let job = FolderTransfer(profile: profile, name: "fake", remotePath: "/fake", direction: .download, trusted: keys)
        let folder = FolderSFTPService(job, service)
        addTeardownBlock { await folder.finish() }
        try await folder.prepare(job)
        return (folder, recorder)
    }

    func testAFolderDownloadTellsARefusedListingFromOneThatFailedPartWay() async throws {
        let generic: UInt32 = 4, denied: UInt32 = 3
        for (opening, reading, refused) in [(generic, nil, true), (nil, (0, generic), true), (nil, (1, generic), false),
                                            (denied, nil, false), (nil, (0, denied), false)] as [(UInt32?, (Int, UInt32)?, Bool)] {
            var directory = FakeDirectory(entries: ["one", "two"], batch: 1, defaultMode: 0o100600)
            directory.openingStatus = opening
            directory.failingReaddir = reading?.0
            directory.failureCode = reading?.1 ?? generic
            let (folder, _) = try await folderDownload(directory)
            do {
                try await folder.list("/fake") { _ in }
                XCTFail("The listing must fail")
            } catch {
                XCTAssertEqual(error is SFTPRemoteFileService.ReadOpenRefusal, refused, "\(error)")
            }
        }
        // Nothing else that lists a folder knows how many handles are open.
        let (service, profile, _) = try await transferWalk(FakeDirectory(entries: [], openingStatus: generic))
        do {
            try await service.enumerateForTransfer(profile: profile, path: "/fake", canonicalRoot: "/fake") { _ in }
            XCTFail("The listing must fail")
        } catch RemoteFileError.operationFailed {}
    }

    func testAFolderDownloadHearsOnceThatAnEmptyFolderHasOpened() async throws {
        let (folder, _) = try await folderDownload(FakeDirectory(
            entries: [".", "..", "one", "two"], batch: 2, defaultMode: 0o100600,
            children: ["/fake/empty": [".", ".."], "/fake/bare": []]))
        for (path, counts) in [("/fake/empty", [0]), ("/fake/bare", [0]), ("/fake", [0, 2])] {
            let pages = LockedList<Int>()
            try await folder.list(path) { pages.add($0.count) }
            XCTAssertEqual(pages.values, counts, path)
        }
    }

    /// Some servers leave out "." and "..", so an empty folder has no first page.
    func testAFolderDownloadHearsOfABareFolderWhileItsHandleIsOpen() async throws {
        let (folder, recorder) = try await folderDownload(FakeDirectory(entries: [], stallClose: true))
        let pages = LockedList<Int>()
        let listing = Task { try await folder.list("/fake") { pages.add($0.count) } }
        addTeardownBlock { listing.cancel() }
        try await waitUntil("CLOSE, which is never answered") { recorder.requests.last == "close" }
        try await waitUntil("the folder", within: .seconds(5)) { !pages.values.isEmpty }
        listing.cancel()
        do { try await listing.value; XCTFail("Nothing may seal a folder before its CLOSE") } catch is CancellationError {}
        XCTAssertEqual(pages.values, [0])
    }

    func testAFolderDownloadLooksUpTypesWithinTheReadsOfItsListing() async throws {
        let names = Array(thousand.prefix(20))
        let (folder, recorder) = try await folderDownload(FakeDirectory(entries: names, deniedLstat: "/fake/" + names[0]))
        do {
            try await folder.list("/fake", reads: 2) { _ in XCTFail("The first name has no type") }
            XCTFail("The directory must not be sealed")
        } catch RemoteFileError.permissionDenied {}
        XCTAssertEqual(recorder.requests.filter { $0.hasPrefix("lstat ") }.count, 2)
        XCTAssertTrue(folder.folderTiming.omitsTypes)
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
    var readlinks = 0, partialLooks = 0
    var removals = [String]()
    var refusedHardLinks: [String] = []
    var denyWrite = false
    var closeStatus: UInt32 = 0
    var closes = 0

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
            if type == 7, UploadRequest.isPartialName(RemotePath.name(of: path)) { partialLooks += 1 }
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
            if denyWrite { return status(3) }
            guard offset == data.count, let bytes = packet.readBytes(length: Int(count)) else { return status(5) }
            files[path]?.append(contentsOf: bytes)
            return status(0)
        case 4: // CLOSE
            closes += 1
            return status(closeStatus)
        case 10: return status(0) // FSETSTAT
        case 13: // REMOVE
            removals.append(path)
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

private struct FolderGETScript: Sendable {
    enum ResumeFault: Sendable {
        case changedDate, changedSizeBeforePathReply, matchingAttributes
        case changedOverlap, matchingOverlap, emptyOverlap, overlongOverlap, blockedTruncate, overlongPayload
        var agrees: Bool { self == .matchingAttributes || self == .matchingOverlap }
        var rejectsPath: Bool { self == .changedDate || self == .changedSizeBeforePathReply || self == .matchingAttributes }
    }

    static let block = 64 * 1024
    let original = Data(repeating: 65, count: FolderGETScript.block) + Data(repeating: 66, count: FolderGETScript.block)
    let rewritten = Data(repeating: 67, count: FolderGETScript.block) + Data(repeating: 66, count: FolderGETScript.block)
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let changeDate: Bool
    var resumeFault: ResumeFault?
    let resuming = LockedTestFlag(), resumeOffsets = LockedList<UInt64>()
    var fault: ResumeFault? { resuming.isSet && !retry.isSet ? resumeFault : nil }
    let probe = ListingGate(), close = ListingGate()
    let retry = LockedTestFlag(), denyNextOpen = LockedTestFlag()
    let fileOffsets = LockedList<UInt64>(), peerOffsets = LockedList<UInt64>()

    func attributes(_ buffer: inout ByteBuffer, changed: Bool = false, larger: Bool = false) {
        buffer.writeInteger(UInt32(13)) // size, permissions and dates
        buffer.writeInteger(UInt64(original.count) + (larger ? 1 : 0))
        buffer.writeInteger(UInt32(0o100600))
        buffer.writeInteger(UInt32(date.timeIntervalSince1970))
        buffer.writeInteger(UInt32(date.timeIntervalSince1970) + (changed ? 1 : 0))
    }
}

private struct ReadPeers: Sendable {
    let blockedSize: UInt64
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
    var expirePUT = false
    let putTimedOut = LockedTestFlag()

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
        if expirePUT {
            await live.host.setTransferTimings(idle: .seconds(2), closeGrace: .seconds(2))
        }
        // Keep the channel open during Pause for real late replies. For expiry
        // the file is the sole user, so retirement fails any unanswered requests.
        let peer = UUID(), batches = LockedList<SnapshotTransferBatch>()
        defer { for batch in batches.values { batch.leave(peer) } }
        return try await TransferChannelAdmission.$observer.withValue({ batch in
            guard !expirePUT else { return }
            batch.share(peer)
            batches.add(batch)
        }) {
            try await withTaskCancellationHandler {
                do {
                    return try await live.put(path, from: url, id: id, version: version, resume: resume,
                                              attempt: attempt, progress: progress)
                } catch RemoteFileError.timedOut {
                    _ = putTimedOut.setOnce()
                    throw RemoteFileError.timedOut
                }
            } onCancel: { _ = cancelled.setOnce() }
        }
    }
    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        guard let peers else { throw FolderTransferFailure.invalid }
        folderTiming.record(lookup: .milliseconds(150), followUp: .milliseconds(150))
        let names = ["blocked"] + (1...127).map { "peer-\($0)" }
        try await receive(names.map {
            RemoteEntry(name: $0, path: path + "/" + $0, kind: .file, size: $0 == "blocked" ? peers.blockedSize : 1)
        })
    }
    func confirm(_ path: String, id: UUID) async throws -> Bool { throw FolderTransferFailure.invalid }
    func release(_ path: String, id: UUID) async throws { throw FolderTransferFailure.invalid }
    func details(_ path: String) async throws -> TransferSourceVersion { throw FolderTransferFailure.invalid }
    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             attempt: FolderDownloadAttempt?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        guard let peers else { throw FolderTransferFailure.invalid }
        if path == "/fake/blocked" {
            await peers.begin.wait()
            defer { _ = peers.returned.setOnce() }
            return try await live.get(path, into: url, size: size, date: date, limit: limit, resume: resume,
                                      attempt: attempt, progress: progress)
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

private enum CleanupChange: CaseIterable, Sendable {
    case atimeOnly, missingOwner, groupAtOpen, groupAtClose, ownerAtFinalLookup, lostOwner, modeAtFinalLookup
}

private struct FakeDirectory: Sendable {
    var entries: [String]
    var batch = 100
    /// A one-entry NAME with these literal wire bytes at the given cursor, bypassing String encoding.
    var rawFilenames: [Int: [UInt8]] = [:]
    /// Zero answers each READDIR on arrival; otherwise requests are held this long, then answered together.
    var holdMilliseconds: Int64 = 0
    /// The time each request takes, one after another. Zero answers on arrival.
    var turnMilliseconds: Int64 = 0
    var reverseHeld = false
    var rewindAfterEOF = false
    var statusAfterEOF: UInt32?
    var openingStatus: UInt32?
    var failingReaddir: Int?
    var failureCode: UInt32 = 4
    var invalidReaddir: Int?
    /// From this READDIR on, each is answered with a NAME that carries no names.
    var emptyReaddirFrom: Int?
    /// Sent before the server's identification string, as a TCP wrapper or an appliance may.
    var linesBeforeVersion = ""
    var closeStatus: UInt32 = 0
    var invalidInitialPacketLength: UInt32?
    var cleanupChange: CleanupChange?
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
    var download: FolderGETScript?
    /// For checked publication readback, return matching LSTAT/FSTAT and an immediate EOF.
    var emptyFile: String?
    var missingLstat: String?
    /// Reject one ordered check on the first GET. Hold its remaining request
    /// until the test lets that request fail with a different status.
    enum RejectedLookup: CaseIterable, Sendable {
        case beforeOpen, afterOpen, attributes, changedSize, finalClose
        var closeSent: Bool { self == .attributes || self == .changedSize || self == .finalClose }
    }
    var rejectedLookup: (phase: RejectedLookup, reply: ListingGate)?
    enum RejectedPUT: CaseIterable, Sendable { case ordinary, directory, occupied, lateWrite, close, finalName, beforeLink, afterLink }
    var rejectedPUT: (phase: RejectedPUT, reply: ListingGate)?
    var pausedWriteStatus: UInt32?
    /// Answers the last look at the final name before HARDLINK.
    var finalNameStatus: UInt32 = 3
    var occupiedReply: ListingGate?
    var heldRealPath: (path: String, gate: ListingGate)?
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

    static func start(_ directory: FakeDirectory, hostKey: NIOSSHPrivateKey = .init(ed25519Key: Curve25519.Signing.PrivateKey()),
                      authentication: NIOSSHServerUserAuthenticationDelegate = AcceptFakeClient(),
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
    private var cleanupRead = false
    private var exhausted = false
    private var closed = false
    private var readdirCount = 0
    private var held: [Held] = []
    private var turns: [ByteBuffer] = []
    private var children: [String: ArraySlice<String>] = [:]
    private var heldTypes: [UInt32] = []
    private var lookups = 0
    private var rejectOpenedPath = false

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
            if directory.turnMilliseconds > 0 {
                turns.append(packet)
                if turns.count == 1 { takeTurn(context: context) }
            } else { handle(&packet, context: context) }
        }
    }

    private func takeTurn(context: ChannelHandlerContext) {
        context.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(directory.turnMilliseconds)) {
            var packet = self.turns[0]
            self.handle(&packet, context: context)
            self.turns.removeFirst()
            if !self.turns.isEmpty { self.takeTurn(context: context) }
        }
    }

    private func handle(_ packet: inout ByteBuffer, context: ChannelHandlerContext) {
        guard let type: UInt8 = packet.readInteger() else { return }
        if let change = directory.cleanupChange, type != 1 {
            return cleanup(change, type: type, packet: &packet, context: context)
        }
        if type == 1 { // INIT -> VERSION 3
            if let length = directory.invalidInitialPacketLength {
                return sendRawLength(length, context: context)
            }
            return send(context) { $0.writeInteger(UInt8(2)); $0.writeInteger(UInt32(3)) }
        }
        guard let id: UInt32 = packet.readInteger() else { return }
        if let script = directory.download, type == 3 || type == 4 || type == 5 || type == 8 {
            var body = packet
            if let path = body.readFakeString(), path == "/fake/file" || path == "/fake/peer" {
                return folderGET(script, name: RemotePath.name(of: path), type: type, id: id, body: &body, context: context)
            }
        }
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
            if let fault = directory.rejectedPUT, let code = directory.pausedWriteStatus {
                return holdReply(id, until: fault.reply, code: code, context: context)
            }
            if let fault = directory.rejectedPUT, recorder.requests.filter({ $0 == "write" }).count == 2 {
                return holdMetadata(id, until: fault.reply, context: context)
            }
            // The primary error isn't a definite refusal. Only the second WRITE is denied.
            status(id, code: 7, context: context)
        case 7: // LSTAT
            guard let path = packet.readFakeString() else { return status(id, code: 5, context: context) }
            recorder.record("lstat " + path)
            if let fault = directory.rejectedPUT {
                let final = path == "/fake/file" || path == "/fake/other"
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
                if fault.phase == .finalName, !recorder.requests.contains("link") {
                    return holdReply(id, until: fault.reply, code: directory.finalNameStatus, context: context)
                }
                if (fault.phase == .beforeLink && lookups == 2) || (fault.phase == .afterLink && lookups == 3) {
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
            if let fault = directory.rejectedLookup, lookups == 4 {
                if fault.phase == .attributes { return status(id, code: 3, context: context) }
                if fault.phase == .afterOpen || (fault.phase == .finalClose && recorder.requests.contains("read")) {
                    return holdMetadata(id, until: fault.reply, context: context)
                }
            }
            if directory.emptyFile != nil || directory.rejectedPUT != nil { return emptyFileAttributes(id, context: context) }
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
            guard packet.readFakeString() == "/" else {
                return status(id, code: 4, context: context)
            }
            send(context) {
                $0.writeInteger(UInt8(105)); $0.writeInteger(id)
                $0.writeInteger(UInt32(4)); $0.writeInteger(UInt32(0o040755)) // ATTR_PERMISSIONS, directory
            }
        case 16: // REALPATH
            guard let requested = packet.readFakeString() else { return status(id, code: 5, context: context) }
            recorder.record("realpath " + requested)
            if rejectOpenedPath, requested == "/fake/file", let script = directory.download {
                rejectOpenedPath = false
                recorder.record("post-open rejection")
                if script.fault == .changedSizeBeforePathReply {
                    return holdMetadata(id, until: script.probe, context: context)
                }
                return status(id, code: 3, context: context)
            }
            if let fault = directory.rejectedPUT {
                if requested.hasPrefix("/peer") { return status(id, code: 3, context: context) }
                lookups += 1
                switch (fault.phase, lookups) {
                case (.ordinary, 1), (.directory, 1), (.beforeLink, 2), (.afterLink, 3):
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
            if let held = directory.heldRealPath, requested == held.path {
                let loop = context.eventLoop
                let bound = NIOLoopBoundBox((self, context), eventLoop: loop)
                recorder.record("held realpath")
                Task {
                    await held.gate.wait()
                    loop.execute {
                        let (handler, context) = bound.value
                        guard context.channel.isActive else { return }
                        handler.answerRealPath(id, path: path, context: context)
                        handler.recorder.record("answered realpath")
                    }
                }
            } else { answerRealPath(id, path: path, context: context) }
        case 11: // OPENDIR
            if let code = directory.openingStatus { return status(id, code: code, context: context) }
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
            if let fault = directory.rejectedLookup, lookups == 4 {
                switch fault.phase {
                case .attributes, .changedSize: return holdMetadata(id, until: fault.reply, context: context)
                case .finalClose: return status(id, code: 3, context: context)
                default: break
                }
            }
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

    private func answerRealPath(_ id: UInt32, path: String, context: ChannelHandlerContext) {
        send(context) {
            $0.writeInteger(UInt8(104)); $0.writeInteger(id); $0.writeInteger(UInt32(1))
            $0.writeFakeString(path); $0.writeFakeString(path); $0.writeInteger(UInt32(0))
        }
    }

    private func holdMetadata(_ id: UInt32, until gate: ListingGate, occupied: Bool = false, context: ChannelHandlerContext) {
        holdReply(id, until: gate, code: 2, occupied: occupied, context: context)
    }

    private func holdReply(_ id: UInt32, until gate: ListingGate, code: UInt32, occupied: Bool = false,
                           context: ChannelHandlerContext) {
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
                } else { handler.status(id, code: code, context: context) }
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
                    if let script = directory.download {
                        script.attributes(&buffer)
                    } else if let mode = directory.modes[name] ?? directory.defaultMode {
                        buffer.writeInteger(UInt32(5)); buffer.writeInteger(directory.fileSize); buffer.writeInteger(mode)
                    } else { buffer.writeInteger(UInt32(0)) }
                }
            }
        }
    }

    private func folderGET(_ script: FolderGETScript, name: String, type: UInt8, id: UInt32,
                           body: inout ByteBuffer, context: ChannelHandlerContext) {
        let retry = script.retry.isSet
        func data(_ bytes: Data) {
            send(context) {
                $0.writeInteger(UInt8(103)); $0.writeInteger(id)
                $0.writeInteger(UInt32(bytes.count)); $0.writeBytes(bytes)
            }
        }
        switch type {
        case 3: // OPEN, with a path-specific handle so two files can overlap.
            rejectOpenedPath = script.fault?.rejectsPath == true
            if !retry, script.denyNextOpen.isSet {
                recorder.record("denied " + name)
                return status(id, code: 3, context: context)
            }
            send(context) { $0.writeInteger(UInt8(102)); $0.writeInteger(id); $0.writeFakeString("/fake/" + name) }
        case 8:
            if let fault = script.fault, fault.rejectsPath {
                recorder.record("resume fstat")
                send(context) {
                    $0.writeInteger(UInt8(105)); $0.writeInteger(id)
                    script.attributes(&$0, changed: fault == .changedDate, larger: fault == .changedSizeBeforePathReply)
                }
                if fault == .changedSizeBeforePathReply { recorder.record("sent changed size") }
                return
            }
            let changed = !retry && script.changeDate && recorder.requests.contains("probe " + name)
            send(context) { $0.writeInteger(UInt8(105)); $0.writeInteger(id); script.attributes(&$0, changed: changed) }
        case 5:
            guard let offset: UInt64 = body.readInteger(), let length: UInt32 = body.readInteger(),
                  offset <= script.original.count else { return status(id, code: 5, context: context) }
            if let fault = script.fault {
                script.resumeOffsets.add(offset)
                if fault == .overlongPayload {
                    if offset == script.original.count - 1 { return data(Data([66, 33])) }
                } else {
                    let half = FolderGETScript.block / 2
                    switch script.resumeOffsets.values.count {
                    case 1:
                        var bytes = Data(repeating: 66, count: half)
                        if fault == .changedOverlap || fault == .blockedTruncate { bytes[half - 1] = 68 }
                        if fault == .blockedTruncate {
                            let loop = context.eventLoop
                            let bound = NIOLoopBoundBox((self, context, bytes), eventLoop: loop)
                            recorder.record("held overlap")
                            Task {
                                await script.probe.wait()
                                loop.execute {
                                    let (handler, context, bytes) = bound.value
                                    guard context.channel.isActive else { return }
                                    handler.send(context) {
                                        $0.writeInteger(UInt8(103)); $0.writeInteger(id)
                                        $0.writeInteger(UInt32(bytes.count)); $0.writeBytes(bytes)
                                    }
                                }
                            }
                            return
                        }
                        return data(bytes)
                    case 2 where fault == .emptyOverlap: return status(id, code: 1, context: context)
                    case 2 where fault == .overlongOverlap: return data(Data(repeating: 66, count: half + 1))
                    default: return status(id, code: 3, context: context)
                    }
                }
            }
            if retry { (name == "file" ? script.fileOffsets : script.peerOffsets).add(offset) }
            if offset < script.original.count {
                let bytes = retry && name == "file" && script.resumeFault?.agrees != true ? script.rewritten : script.original
                return data(bytes.dropFirst(Int(offset)).prefix(min(Int(length), 32 * 1024)))
            }
            recorder.record("probe " + name)
            if retry || name == "peer" || script.resumeFault != nil { return status(id, code: 1, context: context) }
            let loop = context.eventLoop
            let bound = NIOLoopBoundBox((self, context), eventLoop: loop)
            Task {
                await script.probe.wait()
                loop.execute {
                    let (handler, context) = bound.value
                    guard context.channel.isActive else { return }
                    if script.changeDate { return handler.status(id, code: 1, context: context) }
                    handler.send(context) { $0.writeInteger(UInt8(103)); $0.writeInteger(id); $0.writeFakeString("!") }
                }
            }
        case 4:
            recorder.record("close " + name)
            if retry { return status(id, code: 0, context: context) }
            let loop = context.eventLoop
            let bound = NIOLoopBoundBox((self, context), eventLoop: loop)
            Task {
                await script.close.wait()
                loop.execute {
                    let (handler, context) = bound.value
                    if context.channel.isActive { handler.status(id, code: script.changeDate ? 3 : 0, context: context) }
                }
            }
        default: status(id, code: 8, context: context)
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

    /// The first READ substitutes the directory entry. The open handle still
    /// reports the original bytes, size and mtime, even for a new owner.
    private func cleanup(_ change: CleanupChange, type: UInt8, packet: inout ByteBuffer, context: ChannelHandlerContext) {
        guard let id: UInt32 = packet.readInteger() else { return }
        switch type {
        case 16: // REALPATH
            guard let length: UInt32 = packet.readInteger(), let name = packet.readString(length: Int(length)) else { return }
            send(context) {
                $0.writeInteger(UInt8(104)); $0.writeInteger(id); $0.writeInteger(UInt32(1))
                $0.writeFakeString(name); $0.writeFakeString(name); $0.writeInteger(UInt32(0))
            }
        case 3: // OPEN
            send(context) { $0.writeInteger(UInt8(102)); $0.writeInteger(id); $0.writeFakeString("file") }
        case 7, 8: // LSTAT and FSTAT
            recorder.record(type == 7 ? "lstat" : "fstat")
            let finalLookup = type == 7 && cleanupRead
            let hasOwner = change != .missingOwner && !(finalLookup && change == .lostOwner)
            let replaced = finalLookup && change == .ownerAtFinalLookup
            let changedGroup = type == 8 && (change == .groupAtOpen || (cleanupRead && change == .groupAtClose))
            let mode: UInt32 = finalLookup && change == .modeAtFinalLookup ? 0o100644 : 0o100600
            let access: UInt32 = cleanupRead ? 1_790_000_001 : 1_790_000_000
            send(context) {
                $0.writeInteger(UInt8(105)); $0.writeInteger(id)
                $0.writeInteger(UInt32(hasOwner ? 15 : 13)); $0.writeInteger(UInt64(4))
                if hasOwner { $0.writeInteger(UInt32(replaced ? 502 : 501)); $0.writeInteger(UInt32(changedGroup ? 21 : 20)) }
                $0.writeInteger(mode); $0.writeInteger(access); $0.writeInteger(UInt32(1_790_000_000))
            }
        case 5: // READ
            cleanupRead = true
            recorder.record("read")
            send(context) { $0.writeInteger(UInt8(103)); $0.writeInteger(id); $0.writeFakeString("test") }
        case 4: status(id, code: 0, context: context) // CLOSE
        case 13: // REMOVE
            recorder.record("remove")
            status(id, code: 0, context: context)
        default: status(id, code: 8, context: context)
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

extension FolderTransferUITests {
    private func folderLogin(_ mode: SignInServer.Mode, method: ConnectionAuthMethod) async throws
        -> (AppModel, ConnectionProfile, SignInServer) {
        let server = SignInServer(mode)
        let listener = try await FakeSFTPServer.start(.init(entries: ["file.txt"]), authentication: server)
        addTeardownBlock { try await listener.stop() }
        let model = try AppModel(directory: temporaryURL())
        addTeardownBlock { await model.disconnect() }
        await model.load()
        let profile = ConnectionProfile(name: "Files", host: "127.0.0.1", port: listener.port, username: "reader",
                                        authMethod: method, startingDirectory: "/")
        let saved = await model.saveConnection(profile)
        XCTAssertTrue(saved)
        try await model.trust.trustUnknown(endpoint: .destination(of: profile), key: .init(publicKey: listener.hostKey))
        model.markConnected(profile.id)
        return (model, profile, server)
    }

    func testPrivateFolderLoginReusesBrowserPasswordOnceAndStopsOnRejection() async throws {
        let (model, profile, server) = try await folderLogin(.password, method: .password)
        let browsing = Task { try await model.service.listDirectory(profile: profile, path: "/") }
        try await waitUntil { model.signIn.request?.isPassword == true }
        model.signIn.finish(try XCTUnwrap(model.signIn.request).id, answers: ["fixture-password"])
        _ = try await browsing.value

        XCTAssertTrue(server.rejectPassword.setOnce())
        let entry = RemoteEntry(name: "Notes", path: "/Notes", kind: .directory)
        await model.startFolderTransfer(.download(entry), to: model.folderTransferTarget(profile))
        let queue = try XCTUnwrap(model.folderTransfers)
        try await waitUntil { queue.activeID == nil || model.signIn.request != nil }
        XCTAssertNil(model.signIn.request)
        XCTAssertEqual(queue.items.first?.state, .failed)
        XCTAssertEqual(server.events.values, ["discover", "password", "discover", "password"])
    }

    func testFolderChallengeQueuesBehindBrowserAndClearsOnBackground() async throws {
        let (model, profile, server) = try await folderLogin(.interactive, method: .keyboardInteractive)
        let browsing = Task { try await model.service.listDirectory(profile: profile, path: "/") }
        let signIn = model.signIn
        try await waitUntil { signIn.request?.fields.isEmpty == true }
        let browser = try XCTUnwrap(signIn.request)
        let entry = RemoteEntry(name: "Notes", path: "/Notes", kind: .directory)
        await model.startFolderTransfer(.download(entry), to: model.folderTransferTarget(profile))
        let queue = try XCTUnwrap(model.folderTransfers)
        try await waitUntil { signIn.queuedCount == 1 || queue.activeID == nil }
        XCTAssertEqual(signIn.queuedCount, 1)
        XCTAssertEqual(signIn.request?.id, browser.id)
        signIn.noticeAppeared(browser.id)
        try await waitUntil { signIn.request?.fields.count == 2 }
        signIn.finish(try XCTUnwrap(signIn.request).id, answers: ["reader", "fixture-code"])
        try await waitUntil { signIn.request?.fields.count == 1 }
        signIn.finish(try XCTUnwrap(signIn.request).id, answers: ["fixture-pin"])
        _ = try await browsing.value

        try await waitUntil { signIn.request != nil || queue.activeID == nil }
        let folder = try XCTUnwrap(signIn.request)
        XCTAssertNotEqual(folder.login, browser.login)
        XCTAssertTrue(folder.fields.isEmpty)
        signIn.noticeAppeared(folder.id)
        try await waitUntil { signIn.request?.fields.count == 2 }
        let challenge = try XCTUnwrap(signIn.request)
        await model.background()
        try await waitUntil { queue.activeID == nil }
        XCTAssertNil(signIn.request)
        XCTAssertEqual(signIn.queuedCount, 0)
        signIn.finish(challenge.id, answers: ["reader", "fixture-code"])
        XCTAssertEqual(server.events.values.filter { $0 == "code" }.count, 1)
    }
}

extension ConnectionEditorTests {
    private func inlineTest(_ mode: SignInServer.Mode, method: ConnectionAuthMethod) async throws -> (AppModel, ConnectionTest) {
        let model = try AppModel(directory: temporaryURL())
        model.sheet = .connection(nil)
        let hostKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let listener = try await FakeSFTPServer.start(.init(entries: ["file.txt"], redirects: [".": "/"]), hostKey: hostKey,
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
