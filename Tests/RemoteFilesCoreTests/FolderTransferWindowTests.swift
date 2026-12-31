import Foundation
import NIOSSH
import os
import XCTest
@testable import Citadel
@testable import RemoteFilesCore

@MainActor
final class FolderTransferWindowTests: XCTestCase {
    private func window(_ first: Int, _ second: Int, direction: FolderTransfer.Direction = .download) -> FolderFileWindow {
        var result = FolderFileWindow()
        result.configure(.init(lookup: .milliseconds(first), followUp: .milliseconds(second)), direction: direction)
        return result
    }

    func testOnlyConsistentlyDelayedRootRepliesCanWidenTheFirstBatch() {
        let timing = FolderTransferTiming()
        var missing = FolderFileWindow()
        missing.configure(timing.sample, direction: .download)
        XCTAssertEqual(missing.files, 32)
        timing.record(lookup: .milliseconds(2), followUp: .milliseconds(3))
        timing.record(lookup: .milliseconds(150), followUp: .milliseconds(170))
        XCTAssertEqual(timing.sample?.lookup, .milliseconds(2), "Later listing pages include consumer work")
        for direction in [FolderTransfer.Direction.download, .upload] {
            for pair in [(2, 3), (2, 150), (150, 5), (29, 30), (40, 51), (150, 195), (2000, 2001)] {
                XCTAssertEqual(window(pair.0, pair.1, direction: direction).files, 32)
            }
            XCTAssertEqual(window(40, 43, direction: direction).files, 64)
            XCTAssertEqual(window(150, 180, direction: direction).files, 100)
        }
    }

    func testWiderSlotsRequireFreshSmallPeersAndNeverIncreaseByteCredit() {
        let cases: [(FolderTransfer.Direction, UInt64)] = [(.download, 8192), (.upload, 1024)]
        for (direction, size) in cases {
            var wide = window(150, 153, direction: direction)
            let budget = wide.bytes
            XCTAssertEqual(budget, 1 << 20)
            for index in 0..<100 {
                XCTAssertTrue(wide.admit(size: size, resume: false, active: index, reserved: UInt64(index) * size))
            }
            XCTAssertFalse(wide.admit(size: 0, resume: false, active: 100, reserved: 100 * size))
            XCTAssertFalse(wide.admit(size: size + 1, resume: false, active: 32, reserved: 32 * size))
            XCTAssertFalse(wide.admit(size: size, resume: true, active: 32, reserved: 32 * size))
            XCTAssertFalse(wide.admit(size: size, resume: false, active: 32, reserved: budget - size + 1))
            var mixed = window(150, 153, direction: direction)
            XCTAssertTrue(mixed.admit(size: size + 1, resume: false, active: 0, reserved: 0))
            XCTAssertFalse(mixed.admit(size: size, resume: false, active: 32, reserved: 32 * size + 1))
            mixed.finish(UUID(), size: size + 1, resume: false)
            XCTAssertTrue(mixed.admit(size: size, resume: false, active: 32, reserved: 32 * size))
        }
        var medium = window(40, 43)
        XCTAssertTrue(medium.admit(size: 4096, resume: false, active: 63, reserved: 63 * 4096))
        XCTAssertFalse(medium.admit(size: 4097, resume: false, active: 63, reserved: 63 * 4096))
        XCTAssertFalse(medium.admit(size: 0, resume: false, active: 64, reserved: 64 * 4096))
        var fixed = FolderFileWindow(fixed: (128, 1024))
        fixed.configure(.init(lookup: .milliseconds(150), followUp: .milliseconds(150)), direction: .download)
        XCTAssertTrue(fixed.admit(size: 1, resume: false, active: 127, reserved: 1023))
        XCTAssertFalse(fixed.admit(size: 0, resume: false, active: 128, reserved: 1024))
        XCTAssertFalse(fixed.admit(size: 2, resume: false, active: 1, reserved: 1023))
        XCTAssertTrue(fixed.admit(size: 4096, resume: false, active: 0, reserved: 0))
        XCTAssertFalse(fixed.admit(size: 0, resume: false, active: 1, reserved: 4096))
    }

    func testSlowPayloadOrWriteAcknowledgementStopsWiderRefillsWithoutWaitingForClose() {
        let start = ContinuousClock.now
        for direction in [FolderTransfer.Direction.download, .upload] {
            var wide = window(150, 160, direction: direction)
            let id = UUID()
            wide.observe(.init(totalBytes: 1024), id: id, size: 1024, at: start)
            var fast = wide
            let arrival = DownloadProgress(receivedBytes: 1024, totalBytes: 1024)
            fast.observe(arrival, id: id, size: 1024, at: start + .milliseconds(155))
            XCTAssertEqual(fast.files, 100)
            wide.observe(arrival, id: id, size: 1024, at: start + .milliseconds(210))
            XCTAssertEqual(wide.files, 32)
            XCTAssertFalse(wide.admit(size: 1, resume: false, active: 90, reserved: 90 * 1024))
            XCTAssertTrue(wide.admit(size: 1, resume: false, active: 31, reserved: 31 * 1024))
            wide.configure(.init(lookup: .milliseconds(150), followUp: .milliseconds(150)), direction: direction)
            XCTAssertEqual(wide.files, 32, "A later page cannot erase an observed stall")
            let empty = UUID()
            fast.observe(.init(totalBytes: 0), id: empty, size: 0, at: start)
            fast.observe(.init(totalBytes: 0, isComplete: true), id: empty, size: 0, at: start + .seconds(2))
            XCTAssertEqual(fast.files, 100, "An empty file provides no payload timing")
        }
    }

    func testRefusalUsesOnlyProvenConcurrentHandlesAndNeverDefersASecondAttempt() {
        for handles in [0, 4, 32, 54] {
            var wide = window(150, 153)
            XCTAssertTrue(wide.admit(size: 0, resume: false, active: 32, reserved: 0))
            let refused = UUID()
            XCTAssertTrue(wide.deferRead(refused, retried: false))
            let opened = (0..<handles).map { _ in UUID() }
            for id in opened {
                wide.observe(.init(totalBytes: 0), id: id, size: 0, at: .now)
                XCTAssertFalse(wide.deferRead(id, retried: false), "Even an empty read opened a handle")
            }
            for id in opened { wide.finish(id, size: 0, resume: false) }
            wide.drained()
            XCTAssertEqual(wide.files, min(32, max(1, handles)))
            XCTAssertFalse(wide.deferRead(refused, retried: true))
            XCTAssertEqual(wide.files, 1)
        }
    }

    private func candidate(total: Int = 10_000, listed: UInt64? = 1024, restoring: Bool = false,
                           direction: FolderTransfer.Direction = .download,
                           capacity: @escaping @Sendable () -> Int = { 512 }) -> FolderFileWindow {
        let activity = FolderFileWindow.Activity()
        activity.enter()
        var result = FolderFileWindow(restoring: restoring, activity: activity, capacity: capacity)
        result.discovered([FolderMember(path: "first", kind: .file, size: listed)], files: total)
        result.configure(.init(lookup: .milliseconds(150), followUp: .milliseconds(153)), direction: direction)
        return result
    }

    /// Every file sees a 150 ms READ, even on the slow link. Final replies
    /// arrive in reverse order. No sleeps or dependence on host FD limits.
    private func burst(_ window: inout FolderFileWindow, at start: ContinuousClock.Instant,
                       count: Int? = nil, bytes: UInt64 = 1024, spacing: Duration = .microseconds(100)) {
        let ids = (0..<(count ?? window.files)).map { _ in UUID() }
        for i in ids.indices {
            let opened = start + spacing * i
            XCTAssertTrue(window.admit(size: bytes, resume: false, active: i, reserved: UInt64(i) * bytes, at: opened))
            window.observe(.init(totalBytes: bytes), id: ids[i], size: bytes, at: opened)
        }
        for i in ids.indices {
            window.observe(.init(receivedBytes: bytes, totalBytes: bytes), id: ids[i], size: bytes,
                           at: start + .milliseconds(150) + spacing * i)
        }
        let committed = start + .milliseconds(300) + spacing * ids.count
        for id in ids.reversed() {
            window.observe(.init(receivedBytes: bytes, totalBytes: bytes, isComplete: true), id: id, size: bytes, at: committed)
            window.finish(id, size: bytes, resume: false, completed: true, at: committed)
        }
    }

    func testFastOverlappingTinyReadsEarnOneStepPerFreshCohortAndChargeEveryEOF() {
        var window = candidate()
        var now = ContinuousClock.now
        for expected in [192, 256, 384, 512, 512] {
            burst(&window, at: now)
            XCTAssertEqual(window.files, expected)
            XCTAssertEqual(window.bytes, 1 << 20)
            now += .milliseconds(500)
        }
        XCTAssertTrue(window.admit(size: 1024, resume: false, active: 511, reserved: 511 * 1024, at: now))
        XCTAssertFalse(window.admit(size: 1, resume: false, active: 512, reserved: 512 * 1024, at: now))
        let budget = window.bytes
        XCTAssertTrue(window.admit(size: 1024, resume: false, active: 511, reserved: budget - 1024 - 512, at: now))
        XCTAssertFalse(window.admit(size: 1024, resume: false, active: 511, reserved: budget - 1024 - 511, at: now))
        XCTAssertFalse(window.admit(size: 8192, resume: false, active: 100, reserved: 100 * 1024, at: now))
        XCTAssertEqual(window.files, 100)
        XCTAssertTrue(window.admit(size: 8192, resume: false, active: 99, reserved: 99 * 1024, at: now))
    }

    func testListingTimingOrMetadataAloneCannotFundWiderDownloads() {
        let now = ContinuousClock.now
        for shape in [candidate(total: 511), candidate(listed: nil), candidate(listed: 0), candidate(listed: 1025),
                      candidate(restoring: true), candidate(direction: .upload)] {
            var window = shape
            burst(&window, at: now)
            XCTAssertEqual(window.files, 100)
        }
        var tinyPayloads = candidate(listed: 64)
        burst(&tinyPayloads, at: now, bytes: 64)
        XCTAssertEqual(tinyPayloads.files, 100)
        var fixed = FolderFileWindow(fixed: (128, 1 << 20))
        burst(&fixed, at: now)
        XCTAssertEqual(fixed.files, 128)
        var serial = candidate()
        for i in 0..<70 { burst(&serial, at: now + .milliseconds(400 * i), count: 1) }
        XCTAssertEqual(serial.files, 100)
        var bunched = candidate()
        burst(&bunched, at: now, spacing: .zero)
        XCTAssertEqual(bunched.files, 100, "One callback timestamp cannot prove a usable rate")
    }

    func testWiderDownloadsNeedSustainedUsefulRateAndCurrentCapacity() {
        let now = ContinuousClock.now
        var slow = candidate()
        burst(&slow, at: now, count: 64, spacing: .milliseconds(1))
        XCTAssertEqual(slow.files, 100, "Individually fast READs do not imply a fast link")
        var shaped = candidate()
        for n in 0..<3 {
            let count = max(64, shaped.files / 2)
            burst(&shaped, at: now + .milliseconds(500 * n), count: count, spacing: .microseconds(550))
        }
        XCTAssertEqual(shaped.files, 256)
        let later = now + .seconds(3)
        XCTAssertFalse(shaped.admit(size: 1024, resume: false, active: 100, reserved: 100 * 1024, at: later))
        XCTAssertEqual(shaped.files, 100, "Stale credit cannot reopen a burst")

        let available = OSAllocatedUnfairLock(initialState: 512)
        var loaded = candidate { available.withLock { $0 } }
        burst(&loaded, at: now)
        available.withLock { $0 = 0 }
        for i in 0..<128 {
            XCTAssertTrue(loaded.admit(size: 1024, resume: false, active: i, reserved: UInt64(i) * 1024,
                                       at: now + .milliseconds(500)))
        }
        XCTAssertFalse(loaded.admit(size: 1024, resume: false, active: 128, reserved: 128 * 1024,
                                    at: now + .milliseconds(500)))
        XCTAssertEqual(loaded.files, 100)
    }

    func testMissingCloseOrFailedPublicationCannotCompleteACohort() {
        let now = ContinuousClock.now
        for confirmed in [false, true] {
            var window = candidate()
            let id = UUID()
            window.observe(.init(totalBytes: 1024), id: id, size: 1024, at: now)
            window.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: id, size: 1024, at: now + .milliseconds(150))
            if confirmed {
                window.observe(.init(receivedBytes: 1024, totalBytes: 1024, isComplete: true),
                               id: id, size: 1024, at: now + .milliseconds(300))
            }
            window.finish(id, size: 1024, resume: false, completed: !confirmed, at: now + .milliseconds(310))
            burst(&window, at: now + .milliseconds(500))
            XCTAssertEqual(window.files, 100)
        }
    }

    func testNewListingPeerJobOrFailedValidationRetiresTheWholeExpansion() {
        let now = ContinuousClock.now
        var earned = candidate()
        burst(&earned, at: now)
        XCTAssertEqual(earned.files, 192)
        let sizes: [UInt64?] = [0, nil, 1025, 8192]
        for size in sizes {
            var mixed = earned
            mixed.discovered([FolderMember(path: "second", kind: .file, size: size)], files: 10_001)
            XCTAssertEqual(mixed.files, 100)
            burst(&mixed, at: now + .milliseconds(500))
            XCTAssertEqual(mixed.files, 100, "Later eligible members cannot erase a mixed listing")
        }
        var resumed = earned
        XCTAssertFalse(resumed.admit(size: 1024, resume: true, active: 100, reserved: 100 * 1024, at: now + .milliseconds(500)))
        XCTAssertEqual(resumed.files, 100)
        for invalid in [DownloadProgress(receivedBytes: 512, totalBytes: 1024),
                        DownloadProgress(receivedBytes: 1024, totalBytes: 1025)] {
            var changed = earned
            let id = UUID()
            changed.observe(.init(totalBytes: 1024), id: id, size: 1024, at: now + .milliseconds(500))
            changed.observe(invalid, id: id, size: 1024, at: now + .milliseconds(650))
            XCTAssertEqual(changed.files, 100)
        }
        var stalled = earned
        let id = UUID()
        stalled.observe(.init(totalBytes: 1024), id: id, size: 1024, at: now + .milliseconds(500))
        stalled.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: id, size: 1024, at: now + .milliseconds(800))
        XCTAssertEqual(stalled.files, 32)
        earned.activity.enter()
        XCTAssertFalse(earned.admit(size: 1024, resume: false, active: 100, reserved: 100 * 1024, at: now + .milliseconds(500)))
        earned.activity.leave()
        XCTAssertEqual(earned.files, 100)
    }

    func testMobileHeadroomProcessLimitsAndOtherDescriptorsBoundTheWindow() {
        func slots(_ limit: Int, used: Int, memory: Int? = nil) -> Int {
            FolderFileWindow.capacity(limit: limit, mobileHeadroom: memory) { Int($0) >= used }
        }
        let mobile = 128 << 20
        XCTAssertEqual(slots(256, used: 3, memory: mobile), 0)
        XCTAssertEqual(slots(512, used: 129, memory: mobile), 0)
        XCTAssertEqual(slots(512, used: 128, memory: mobile), 192)
        XCTAssertEqual(slots(512, used: 64, memory: mobile), 256)
        XCTAssertEqual(slots(10_240, used: 3, memory: mobile), 256)
        XCTAssertEqual(slots(10_240, used: 3, memory: mobile - 1), 0)
        XCTAssertEqual(slots(704, used: 1), 384)
        XCTAssertEqual(slots(707, used: 3), 512)
        var inspected = 0
        XCTAssertEqual(FolderFileWindow.capacity(limit: .max, mobileHeadroom: nil) { fd in
            inspected += 1
            return fd % 4 == 0
        }, 0)
        XCTAssertEqual(inspected, 2 * 512 + 192, "Sparse tables never require a scan up to the soft limit")
        let ceiling = slots(512, used: 64, memory: mobile)
        var phone = candidate { ceiling }
        let start = ContinuousClock.now
        for i in 0..<4 { burst(&phone, at: start + .milliseconds(500 * i)) }
        XCTAssertEqual(phone.files, 256, "A fast link cannot override the device ceiling")
    }

    func testOneUnexpectedRefusalFreezesWideAdmissionAndRequiresNewOverlapDuringDrain() {
        var window = candidate()
        let start = ContinuousClock.now
        burst(&window, at: start)
        XCTAssertEqual(window.files, 192)
        let refused = UUID()
        XCTAssertTrue(window.deferRead(refused, retried: false))
        let accepted = (0..<7).map { _ in UUID() }
        for id in accepted { window.observe(.init(totalBytes: 1024), id: id, size: 1024, at: start + .milliseconds(500)) }
        for id in accepted {
            XCTAssertFalse(window.admit(size: 1024, resume: false, active: 1, reserved: 1024, at: start + .milliseconds(600)))
            window.finish(id, size: 1024, resume: false)
        }
        window.drained()
        XCTAssertEqual(window.files, 7, "Do not reuse the larger overlap from the previous successful wave")
        XCTAssertFalse(window.deferRead(refused, retried: true))
        XCTAssertEqual(window.files, 1)
    }

    private func start(_ server: WindowServer, direction: FolderTransfer.Direction = .download,
                       source: URL? = nil) throws -> (FolderTransferManager, FolderTransfer) {
        let key = try NIOSSHPublicKey(openSSHPublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl")
        let profile = ConnectionProfile(name: "Folder", host: "folder.invalid", username: "user",
                                        identityID: UUID(), startingDirectory: "/srv")
        let job = FolderTransfer(profile: profile, name: "Bundle", remotePath: "/srv/Bundle", direction: direction,
                                 trusted: ServerHostKeys(destination: try HostKeyDetails(publicKey: key)))
        let manager = try FolderTransferManager(directory: temporaryURL())
        manager.availableBytes = { _ in Int64.max }
        manager.setForeground(true, sceneID: UUID())
        try manager.start(job, source: source, service: server)
        addTeardownBlock { @MainActor in
            if let active = manager.activeID { manager.cancel(active) }
            await server.releaseAll()
            try await waitUntil { manager.activeID == nil }
        }
        return (manager, job)
    }

    func testFirstHundredDownloadsSpanTwoListingPagesAndPublishProgressOnce() async throws {
        let server = WindowServer(count: 100, bytes: 8192)
        let (manager, job) = try start(server)
        try await waitUntil("all hundred open without waiting for a CLOSE") { await server.held == 100 }
        XCTAssertEqual(manager.activeID, job.id)
        XCTAssertEqual(manager.items.first?.completedFiles, 0)
        await server.releaseOne()
        try await waitUntil { manager.items.first?.completedFiles == 1 }
        XCTAssertEqual(manager.items.first?.bytes, 8192)
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let result = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.completedFiles, 100)
        XCTAssertEqual(result.bytes, 819_200)
        let root = try manager.completedURL(job.id)
        for index in 0..<100 {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("file-\(index)")),
                           Data(repeating: UInt8(index), count: 8192))
        }
    }

    func testNarrowServerDrainsThenRetriesOnlyTheRefusedReads() async throws {
        let server = WindowServer(count: 100, bytes: 1024, handles: 16)
        let (manager, _) = try start(server)
        try await waitUntil("original sixteen held and all extra OPENs rejected") {
            let held = await server.held, refused = await server.refusals
            return held == 16 && refused == 84
        }
        await server.releaseHeld()
        try await waitUntil("the drained queue reuses all sixteen proven slots") { await server.held == 16 }
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let result = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.completedFiles, 100)
        let attempts = await server.attempts, earlyRetry = await server.overlappedRetry
        XCTAssertFalse(earlyRetry)
        XCTAssertEqual(attempts.values.filter { $0 == 1 }.count, 16)
        XCTAssertEqual(attempts.values.filter { $0 == 2 }.count, 84)
    }

    func testSingleRefusedReadStillWaitsForAllNinetyNinePeers() async throws {
        let server = WindowServer(count: 100, bytes: 1024, handles: 99)
        let (manager, _) = try start(server)
        try await waitUntil("exactly one OPEN refused") {
            let held = await server.held, refused = await server.refusals
            return held == 99 && refused == 1
        }
        await server.releaseOne()
        try await waitUntil { manager.items.first?.completedFiles == 1 }
        let attemptsWhileHeld = await server.attempts
        XCTAssertEqual(attemptsWhileHeld.values.reduce(0, +), 100)
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let attempts = await server.attempts, earlyRetry = await server.overlappedRetry
        XCTAssertFalse(earlyRetry)
        XCTAssertEqual(attempts.values.filter { $0 == 2 }.count, 1)
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertEqual(manager.items.first?.completedFiles, 100)
    }

    func testCancellationDrainsTheSelectedWindowWithoutAdmittingTheNextFile() async throws {
        for (delay, slots) in [(2, 32), (40, 64), (150, 100)] {
            let server = WindowServer(count: 128, bytes: 1024)
            server.folderTiming.record(lookup: .milliseconds(delay), followUp: .milliseconds(delay))
            let (manager, job) = try start(server)
            try await waitUntil("expected \(slots) outstanding reads") { await server.held == slots }
            manager.cancel(job.id)
            XCTAssertEqual(manager.activeID, job.id, "The journal still has active writers")
            await server.releaseAll()
            try await waitUntil { manager.activeID == nil }
            let attempts = await server.attempts
            XCTAssertEqual(attempts.count, slots)
            XCTAssertEqual(manager.items.first?.state, .cancelled)
            XCTAssertEqual(manager.items.first?.completedFiles, 0)
            XCTAssertThrowsError(try manager.completedURL(job.id))
        }
    }

    func testOnlyAReadOpenRefusalBeforeAnyProgressCanBeRetried() async throws {
        let server = WindowServer(count: 4, bytes: 0, errors: true)
        await server.releaseAll()
        let (manager, _) = try start(server)
        try await waitUntil { manager.activeID == nil }
        let attempts = await server.attempts
        XCTAssertEqual(attempts, [0: 2, 1: 1, 2: 1, 3: 1], "Persistent OPEN, post-open error, denial, success")
        XCTAssertEqual(manager.items.first?.failed, 3)
        XCTAssertEqual(manager.items.first?.completedFiles, 1)
    }

    func testWidenedUploadsKeepMarkerAndPublicationBarriersAndNeverReplayAmbiguousFailures() async throws {
        for errors in [false, true] {
            let server = WindowServer(count: 100, bytes: 1024, errors: errors)
            let source = try temporaryFolder()
            for index in 0..<100 {
                try Data(repeating: UInt8(index), count: 1024).write(to: source.appendingPathComponent("file-\(index)"))
            }
            let (manager, _) = try start(server, direction: .upload, source: source)
            try await waitUntil("first hundred uploads under one marker") { await server.held == 100 }
            let established = await server.marker
            XCTAssertNotNil(established)
            await server.releaseAll()
            try await waitUntil { manager.activeID == nil }
            let result = try XCTUnwrap(manager.items.first)
            let successful = errors ? 98 : 100
            XCTAssertEqual(result.state, errors ? .failed : .completed)
            XCTAssertEqual(result.failed, 100 - successful)
            XCTAssertEqual(result.awaitingConfirmation, 0)
            XCTAssertEqual(result.completedFiles, successful)
            XCTAssertEqual(result.bytes, UInt64(successful * 1024))
            let attempts = await server.attempts, published = await server.published, remaining = await server.marker
            XCTAssertEqual(attempts.count, 100)
            XCTAssertTrue(attempts.values.allSatisfy { $0 == 1 })
            XCTAssertEqual(published.count, successful)
            XCTAssertEqual(remaining, errors ? established : nil)
        }
    }
}

/// Hold each accepted file until the test releases it. The worker owns real
/// local files, reservations, journal commits and progress on both paths.
private actor WindowServer: FolderTransferService, FolderTransferTimingReporting {
    nonisolated let folderTiming = FolderTransferTiming()
    private let count: Int
    private let bytes: Int
    private let handles: Int
    private let errors: Bool
    private var holding = true
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var open = 0, originals = 0
    private(set) var attempts: [Int: Int] = [:]
    private(set) var refusals = 0
    private(set) var overlappedRetry = false
    private(set) var marker: UUID?
    private(set) var published: Set<UUID> = []
    var held: Int { waiting.count }

    init(count: Int, bytes: Int, handles: Int = 100, errors: Bool = false) {
        self.count = count
        self.bytes = bytes
        self.handles = handles
        self.errors = errors
    }

    private func hold() async throws {
        if holding { await withCheckedContinuation { waiting.append($0) } }
        try Task.checkCancellation()
    }
    func releaseOne() { waiting.removeLast().resume() }
    func releaseHeld() {
        while let next = waiting.popLast() { next.resume() }
    }
    func releaseAll() {
        holding = false
        releaseHeld()
    }
    func prepare(_ job: FolderTransfer) async throws { XCTAssertEqual(job.remotePath, "/srv/Bundle") }
    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        XCTAssertEqual(path, "/srv/Bundle")
        folderTiming.record(lookup: .milliseconds(150), followUp: .milliseconds(170))
        let entries = (0..<count).map { index in
            RemoteEntry(name: "file-\(index)", path: path + "/file-\(index)", kind: .file, size: UInt64(bytes))
        }
        // Expose all candidates at once for the refusal test. For unrestricted
        // GETs exercise the 98 + 2 split of an OpenSSH listing with dot entries.
        if handles < count {
            try await receive(entries)
        } else {
            try await receive(Array(entries.prefix(98)))
            if count > 98 { try await receive(Array(entries.dropFirst(98))) }
        }
    }
    func create(_ path: String) async throws { XCTAssertEqual(path, "/srv/Bundle") }
    func establish(_ path: String, id: UUID) async throws {
        XCTAssertEqual(path, "/srv/Bundle")
        XCTAssertNil(marker)
        marker = id
        folderTiming.record(lookup: .milliseconds(150), followUp: .milliseconds(155))
    }
    func confirm(_ path: String, id: UUID) async throws -> Bool { path == "/srv/Bundle" && marker == id }
    func release(_ path: String, id: UUID) async throws {
        XCTAssertEqual(path, "/srv/Bundle")
        XCTAssertEqual(marker, id)
        XCTAssertEqual(published.count, count)
        marker = nil
    }
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult] {
        XCTFail("A fresh folder job must not attempt publication recovery")
        throw FolderTransferFailure.invalid
    }
    func details(_ path: String) async throws -> TransferSourceVersion { throw FolderTransferFailure.invalid }
    func finish() async {
        XCTAssertEqual(open, 0)
        XCTAssertTrue(waiting.isEmpty)
    }

    private func begin(_ path: String) throws -> Int {
        let index = try XCTUnwrap(Int(RemotePath.name(of: path).dropFirst(5)))
        XCTAssertEqual(path, "/srv/Bundle/file-\(index)")
        attempts[index, default: 0] += 1
        return index
    }
    private func refusal() throws -> SFTPRemoteFileService.ReadOpenRefusal {
        let status = SFTPMessage.Status(requestId: 1, errorCode: .failure, message: "refused", languageTag: "")
        return try XCTUnwrap(SFTPRemoteFileService.ReadOpenRefusal(status))
    }

    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let index = try begin(path)
        XCTAssertNil(resume)
        XCTAssertEqual(limit, bytes)
        XCTAssertEqual(size, UInt64(bytes))
        let original = attempts[index] == 1
        if !original && originals > 0 { overlappedRetry = true }
        if open >= handles || (errors && index == 0) {
            refusals += 1
            throw try refusal()
        }
        if errors && index == 2 { throw RemoteFileError.permissionDenied }
        open += 1
        if original { originals += 1 }
        defer {
            open -= 1
            if original { originals -= 1 }
        }
        await progress(.init(totalBytes: size))
        if errors && index == 1 { throw try refusal() }
        try await hold()
        try Data(repeating: UInt8(index), count: bytes).write(to: url, options: .protectedUnlessOpen)
        if bytes > 0 { await progress(.init(receivedBytes: UInt64(bytes), totalBytes: size)) }
        await progress(.init(receivedBytes: UInt64(bytes), totalBytes: size, isComplete: true))
        return RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file, size: size, modifiedAt: date)
    }

    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let index = try begin(path)
        XCTAssertNotNil(marker)
        XCTAssertFalse(resume)
        XCTAssertEqual(try Data(contentsOf: url), Data(repeating: UInt8(index), count: bytes))
        XCTAssertEqual(version.size, UInt64(bytes))
        try await hold()
        if errors && index == 0 { throw RemoteUploadError.refused }
        await progress(.init(totalBytes: version.size))
        if errors && index == 1 {
            await progress(.init(receivedBytes: version.size / 2, totalBytes: version.size))
            throw RemoteUploadError.refused
        }
        await progress(.init(receivedBytes: version.size, totalBytes: version.size))
        try await attempt.beforeCreation()
        try await attempt.beforePublication()
        try Task.checkCancellation()
        XCTAssertNotNil(marker)
        XCTAssertTrue(published.insert(id).inserted)
        await progress(.init(receivedBytes: version.size, totalBytes: version.size, isComplete: true))
        return RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file,
                           size: version.size, modifiedAt: version.modifiedAt)
    }
}
