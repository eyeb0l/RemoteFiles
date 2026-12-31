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
                           gapRenewal: Bool = false,
                           capacity: @escaping @Sendable () -> Int = { 512 }) -> FolderFileWindow {
        let activity = FolderFileWindow.Activity()
        activity.enter()
        var result = FolderFileWindow(restoring: restoring, activity: activity, capacity: capacity)
        if gapRenewal { result.enableGapRenewal() }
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

    func testSilentFirstPayloadVetoesFastClosuresAndExpandedRefills() {
        let start = ContinuousClock.now
        let ids = (0..<100).map { _ in UUID() }
        var silent = candidate()
        for (i, id) in ids.enumerated() {
            XCTAssertTrue(silent.admit(size: 1024, resume: false, active: i, reserved: UInt64(i) * 1024, at: start))
            silent.observe(.init(totalBytes: 1024), id: id, size: 1024, at: start)
        }
        for i in 0..<64 {
            silent.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: ids[i], size: 1024,
                           at: start + .milliseconds(150) + .microseconds(100 * i))
        }
        for i in 0..<64 {
            let close = start + .milliseconds(300) + .microseconds(100 * i)
            silent.observe(.init(receivedBytes: 1024, totalBytes: 1024, isComplete: true), id: ids[i], size: 1024, at: close)
            silent.finish(ids[i], size: 1024, resume: false, completed: true, at: close)
        }
        XCTAssertEqual(silent.files, 32, "Thirty-six overdue peers are still awaiting their first payload")
        XCTAssertFalse(silent.admit(size: 1024, resume: false, active: 36, reserved: 36 * 1024, at: start + .milliseconds(310)))

        var expanded = candidate()
        burst(&expanded, at: start)
        XCTAssertEqual(expanded.files, 192)
        let opened = start + .milliseconds(500)
        expanded.observe(.init(totalBytes: 1024), id: UUID(), size: 1024, at: opened)
        XCTAssertTrue(expanded.admit(size: 1024, resume: false, active: 100, reserved: 100 * 1024, at: opened + .milliseconds(225)))
        XCTAssertFalse(expanded.admit(size: 1024, resume: false, active: 101, reserved: 101 * 1024,
                                      at: opened + .milliseconds(225) + .nanoseconds(1)))
        XCTAssertEqual(expanded.files, 32)
    }

    func testAllOverlappingPayloadsCountRegardlessOfCloseOrder() {
        let start = ContinuousClock.now
        for slowTail in [false, true] {
            for reverse in [false, true] {
                var window = candidate()
                let ids = (0..<100).map { _ in UUID() }
                let starts = ids.indices.map { i in
                    let offset = slowTail && i >= 64 ? 10_000 + (i - 64) * 2500 : i * 100
                    return start + .microseconds(offset)
                }
                for i in ids.indices {
                    XCTAssertTrue(window.admit(size: 1024, resume: false, active: i, reserved: UInt64(i) * 1024, at: starts[i]))
                    window.observe(.init(totalBytes: 1024), id: ids[i], size: 1024, at: starts[i])
                }
                for i in ids.indices {
                    window.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: ids[i], size: 1024,
                                   at: starts[i] + .milliseconds(150))
                }
                let order = reverse ? Array(ids.reversed()) : ids
                for (i, id) in order.enumerated() {
                    let close = start + .milliseconds(300) + .microseconds(i * 100)
                    window.observe(.init(receivedBytes: 1024, totalBytes: 1024, isComplete: true), id: id, size: 1024, at: close)
                    window.finish(id, size: 1024, resume: false, completed: true, at: close)
                    if i == 63 { XCTAssertEqual(window.files, 100, "Other observed payloads have not yet published") }
                }
                XCTAssertEqual(window.files, slowTail ? 100 : 192, "The same payloads must decide both CLOSE orders")
            }
        }
    }

    func testRenewalVetoesRefillsAtTheLastPayloadWithoutWaitingForClose() {
        let start = ContinuousClock.now
        for slow in [false, true] {
            for reverse in [false, true] {
                var window = candidate()
                burst(&window, at: start)
                XCTAssertEqual(window.files, 192)
                let ids = (0..<192).map { _ in UUID() }
                // The first 96 alone would fail in both cases. Only one
                // complete group delivers 191 KiB in 143.25 ms (1.30 MiB/s).
                let offsets = ids.indices.map { i in
                    Duration.microseconds(slow || i < 96 ? i * 750 : 72_000 + (i - 96) * 100)
                }
                let wave = start + .milliseconds(500)
                for i in ids.indices {
                    let opened = wave + offsets[i]
                    XCTAssertTrue(window.admit(size: 1024, resume: false, active: i, reserved: UInt64(i) * 1024, at: opened))
                    window.observe(.init(totalBytes: 1024), id: ids[i], size: 1024, at: opened)
                }
                for i in ids.indices {
                    window.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: ids[i], size: 1024,
                                   at: wave + .milliseconds(150) + offsets[i])
                    if i == 95 { XCTAssertEqual(window.files, 192, "The other half may still recover the rate") }
                }
                XCTAssertEqual(window.files, slow ? 100 : 192)

                let order = reverse ? Array(ids.reversed()) : ids
                let firstClose = wave + .milliseconds(300) + (reverse ? offsets[191] : .zero)
                var active = ids.count
                var refills = 0
                for (i, id) in order.enumerated() {
                    let close = firstClose + offsets[i]
                    window.observe(.init(receivedBytes: 1024, totalBytes: 1024, isComplete: true), id: id, size: 1024, at: close)
                    window.finish(id, size: 1024, resume: false, completed: true, at: close)
                    active -= 1
                    guard i < 191 else { break }
                    if window.admit(size: 1024, resume: false, active: active, reserved: UInt64(active) * 1024, at: close) {
                        active += 1
                        refills += 1
                    }
                    if i == 190 { XCTAssertEqual(window.files, slow ? 100 : 192, "One CLOSE is still outstanding") }
                }
                XCTAssertEqual(refills, slow ? 99 : 191, "Only ordinary slots can refill after the measured slowdown")
                XCTAssertEqual(window.files, slow ? 100 : 256)
            }
        }
    }

    func testDisjointReplyCannotHideTheNinetySixthOverlappingPayload() {
        let start = ContinuousClock.now
        for reordered in [false, true] {
            var window = candidate()
            burst(&window, at: start)
            let ids = (0..<97).map { _ in UUID() }
            let opened = DownloadProgress(totalBytes: 1024)
            let payload = DownloadProgress(receivedBytes: 1024, totalBytes: 1024)
            for i in 0..<95 {
                window.observe(opened, id: ids[i], size: 1024, at: start + .milliseconds(500) + .microseconds(i * 100))
            }
            window.observe(opened, id: ids[95], size: 1024, at: start + .milliseconds(640))
            for i in 0..<95 {
                window.observe(payload, id: ids[i], size: 1024, at: start + .milliseconds(650) + .microseconds(i * 100))
            }
            window.observe(opened, id: ids[96], size: 1024, at: start + .milliseconds(660))
            if reordered { window.observe(payload, id: ids[96], size: 1024, at: start + .milliseconds(785)) }
            XCTAssertEqual(window.files, 192)
            window.observe(payload, id: ids[95], size: 1024, at: start + .milliseconds(790))
            XCTAssertEqual(window.files, 100, "The first 96 READs overlapped and delivered 95 KiB in 140 ms")
            if !reordered { window.observe(payload, id: ids[96], size: 1024, at: start + .milliseconds(810)) }
            XCTAssertEqual(window.files, 100)
        }
    }

    func testHeldFastPublicationsCannotHideOrUndoALaterSlowdown() {
        let start = ContinuousClock.now
        for spacing in [100, 500, 750] {
            var window = candidate()
            for i in 0..<3 { burst(&window, at: start + .milliseconds(500 * i)) }
            XCTAssertEqual(window.files, 384)
            let wave = start + .milliseconds(1500)
            let groups = (0..<2).map { _ in (0..<192).map { _ in UUID() } }
            for (group, ids) in groups.enumerated() {
                let first = wave + .milliseconds(group * 180)
                let step = Duration.microseconds(group == 0 ? 100 : spacing)
                for i in ids.indices {
                    let active = group * 192 + i
                    let opened = first + step * i
                    XCTAssertTrue(window.admit(size: 1024, resume: false, active: active, reserved: UInt64(active) * 1024, at: opened))
                    window.observe(.init(totalBytes: 1024), id: ids[i], size: 1024, at: opened)
                }
                for i in ids.indices {
                    window.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: ids[i], size: 1024,
                                   at: first + .milliseconds(150) + step * i)
                }
            }
            let ceiling = spacing == 100 ? 384 : (spacing == 500 ? 256 : 100)
            XCTAssertEqual(window.files, ceiling, "Both groups are still awaiting CLOSE")
            for (group, ids) in groups.enumerated() {
                let close = wave + .milliseconds(500 + group * 130)
                for id in ids {
                    window.observe(.init(receivedBytes: 1024, totalBytes: 1024, isComplete: true), id: id, size: 1024, at: close)
                    window.finish(id, size: 1024, resume: false, completed: true, at: close)
                }
                XCTAssertEqual(window.files, spacing == 100 ? 512 : ceiling)
            }
            XCTAssertFalse(window.admit(size: 1024, resume: false, active: 100, reserved: 100 * 1024,
                                        at: wave + .milliseconds(1701)), "The second group opened before the previous award")
        }
    }

    func testEarlierOpenKeepsItsDeadlineAndCanVetoTheNextBurst() {
        var window = candidate()
        let start = ContinuousClock.now
        func report(_ ids: [UUID], _ sample: DownloadProgress, at milliseconds: Int) {
            for (i, id) in ids.enumerated() {
                let time = start + .milliseconds(milliseconds) + .microseconds(i * 100)
                window.observe(sample, id: id, size: 1024, at: time)
                if sample.isComplete { window.finish(id, size: 1024, resume: false, completed: true, at: time) }
            }
        }
        let first = (0..<64).map { _ in UUID() }, pending = (0..<36).map { _ in UUID() }
        let next = (0..<96).map { _ in UUID() }
        let opened = DownloadProgress(totalBytes: 1024)
        let payload = DownloadProgress(receivedBytes: 1024, totalBytes: 1024)
        let closed = DownloadProgress(receivedBytes: 1024, totalBytes: 1024, isComplete: true)
        report(first, opened, at: 0)
        report(first, payload, at: 150)
        report(pending, opened, at: 250)
        report(first, closed, at: 300)
        XCTAssertEqual(window.files, 192)
        var silent = window
        XCTAssertFalse(silent.admit(size: 1024, resume: false, active: 36, reserved: 36 * 1024, at: start + .milliseconds(438)))
        XCTAssertEqual(silent.files, 32, "Expansion cannot extend the original 187.5 ms first-payload deadline")

        // Each READ takes 150 ms. The 96 new ones arrive in 9.5 ms but
        // the 132 actually overlapping deliveries take 109.5 ms.
        report(next, opened, at: 350)
        report(pending, payload, at: 400)
        report(next, payload, at: 500)
        report(pending, closed, at: 550)
        report(next, closed, at: 650)
        XCTAssertEqual(window.files, 100, "An earlier OPEN can veto a renewal even though it cannot earn one")
    }

    // The second grant is exactly at `grant`. The unmodified eight-turn
    // expiry is 1,200 ms later. The 128-member service bound is 952.5 ms.
    private func earned256(at grant: ContinuousClock.Instant, enabled: Bool = true,
                           capacity: @escaping @Sendable () -> Int = { 512 }) -> FolderFileWindow {
        var window = candidate(gapRenewal: enabled, capacity: capacity)
        burst(&window, at: grant - .microseconds(819_200))
        burst(&window, at: grant - .microseconds(319_200))
        XCTAssertEqual(window.files, 256)
        return window
    }

    private var split128: [Int] { (0..<128).map { $0 < 64 ? $0 * 100 : 125_000 + ($0 - 64) * 100 } }

    @discardableResult
    private func pairedReads(_ window: inout FolderFileWindow, at base: ContinuousClock.Instant,
                             starts: [Int], replies: [Int]? = nil, active: Int = 0) -> [UUID] {
        let ids = starts.map { _ in UUID() }
        let arrivals = replies ?? starts.map { $0 + 150_000 }
        XCTAssertEqual(starts.count, arrivals.count)
        XCTAssertLessThan(starts.max() ?? .max, arrivals.min() ?? .min)
        for i in starts.indices {
            let now = base + .microseconds(starts[i])
            XCTAssertTrue(window.admit(size: 1024, resume: false, active: active + i,
                                       reserved: UInt64(active + i) * 1024, at: now))
            window.observe(.init(totalBytes: 1024), id: ids[i], size: 1024, at: now)
        }
        for i in arrivals.indices.sorted(by: { arrivals[$0] < arrivals[$1] }) {
            window.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: ids[i], size: 1024,
                           at: base + .microseconds(arrivals[i]))
        }
        return ids
    }

    private func publish(_ ids: [UUID], in window: inout FolderFileWindow, at now: ContinuousClock.Instant) {
        for id in ids {
            window.observe(.init(receivedBytes: 1024, totalBytes: 1024, isComplete: true), id: id, size: 1024, at: now)
            window.finish(id, size: 1024, resume: false, completed: true, at: now)
        }
    }

    func testMatchedPausesRetainOnlyAnEarned256AfterEveryPublication() {
        let grant = ContinuousClock.now
        let starts = (0..<192).map { $0 < 100 ? $0 * 100 : 135_000 + ($0 - 100) * 100 }
        for enabled in [false, true] {
            for reverse in [false, true] {
                var window = earned256(at: grant, enabled: enabled)
                let replies = starts.indices.map { starts[reverse ? $0 ^ 1 : $0] + 150_000 }
                let ids = pairedReads(&window, at: grant + .milliseconds(400), starts: starts, replies: replies)
                XCTAssertEqual(window.files, enabled ? 256 : 100)
                let order = reverse ? Array(ids.reversed()) : ids
                publish(Array(order.dropLast()), in: &window, at: grant + .milliseconds(850))
                var held = window
                XCTAssertFalse(held.admit(size: 1024, resume: false, active: 100, reserved: 100 * 1024,
                                          at: grant + .milliseconds(1201)), "No grant before the last CLOSE")
                publish(Array(order.suffix(1)), in: &window, at: grant + .milliseconds(900))
                XCTAssertEqual(window.admit(size: 1024, resume: false, active: 100, reserved: 100 * 1024,
                                            at: grant + .milliseconds(1201)), enabled)
                XCTAssertEqual(window.files, enabled ? 256 : 100, "A corrected rate cannot earn 384")
                XCTAssertEqual(window.bytes, 1 << 20)
            }
        }
        var lower = candidate(gapRenewal: true)
        burst(&lower, at: grant)
        pairedReads(&lower, at: grant + .milliseconds(500), starts: starts)
        XCTAssertEqual(lower.files, 100, "The same group at 192 still vetoes the next refill")
    }

    func testAThreePartIssuePatternCanRenewTwiceButCannotReopenAnExpiredWindow() {
        let grant = ContinuousClock.now
        var window = earned256(at: grant)
        // Three early starts followed by 16 more, then 133 almost
        // simultaneous starts. All 152 replies are needed for the proof.
        let starts = (0..<152).map { i -> Int in
            if i < 3 { return i * 7 }
            if i < 19 { return 53_300 + (i - 3) * 230 }
            return 136_000 + (i - 19) * 4
        }
        let replies = starts.indices.map { i -> Int in
            if i < 3 { return 150_000 + 2_000 * i }
            if i < 19 { return 200_000 + (i - 3) * 500 }
            return 286_000 + (i - 19) * 45
        }
        for i in 0..<2 {
            let base = grant + .milliseconds(850 * i)
            let ids = pairedReads(&window, at: base + .milliseconds(350), starts: starts, replies: replies)
            publish(ids, in: &window, at: base + .milliseconds(850))
            XCTAssertEqual(window.files, 256)
        }
        XCTAssertFalse(window.admit(size: 1024, resume: false, active: 100, reserved: 100 * 1024,
                                    at: grant + .milliseconds(2901)))
        XCTAssertEqual(window.files, 100)
        burst(&window, at: grant + .seconds(4))
        XCTAssertEqual(window.files, 100)
    }

    func testAnEarlierOpenCannotHelpAnOtherwiseIdenticalGapGroupRenew() {
        let grant = ContinuousClock.now
        var window = candidate(gapRenewal: true)
        burst(&window, at: grant - .milliseconds(850))
        let earlier = pairedReads(&window, at: grant - .milliseconds(350), starts: (0..<192).map { $0 * 100 })
        publish(Array(earlier.dropLast()), in: &window, at: grant - .milliseconds(5))
        let ids = split128.map { _ in UUID() }
        for i in ids.indices {
            let opened = grant + .microseconds(split128[i] - 1)
            if i == 1 {
                publish(Array(earlier.suffix(1)), in: &window, at: grant)
                XCTAssertEqual(window.files, 256)
            }
            let active = max(1, i)
            XCTAssertTrue(window.admit(size: 1024, resume: false, active: active, reserved: UInt64(active) * 1024,
                                       at: opened))
            window.observe(.init(totalBytes: 1024), id: ids[i], size: 1024, at: opened)
        }
        for i in ids.indices {
            window.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: ids[i], size: 1024,
                           at: grant + .microseconds(149_999 + split128[i]))
        }
        XCTAssertEqual(window.files, 100, "The first OPEN belongs to the preceding award")
    }

    func testPausesCannotSubsidiseAnIndependentlySlowPrefixTailOrSingleton() {
        let grant = ContinuousClock.now
        let uniform = (0..<192).map { $0 * 750 }
        let prefix = (0..<192).map { $0 < 100 ? $0 * 750 : 135_000 + ($0 - 100) * 100 }
        let tail = (0..<192).map { $0 < 92 ? $0 * 100 : 70_000 + ($0 - 92) * 750 }
        let singleton = (0..<127).map { $0 * 100 } + [145_000]
        // An interior 13.7 ms pause cannot unlock a rebate for a lone
        // response after another 118.8 ms with no issues.
        let sparseTail = (0..<127).map { i -> Int in i < 64 ? i * 100 : 20_000 + (i - 64) * 100 } + [145_000]
        let sparseHead = sparseTail.reversed().map { 145_000 - $0 }
        let fragments = (0..<128).map { ($0 / 32) * 35_000 + ($0 % 32) * 100 }
        for starts in [uniform, prefix, tail, singleton, sparseTail, sparseHead, fragments] {
            for reverse in [false, true] {
                var window = earned256(at: grant)
                let ids = pairedReads(&window, at: grant + .milliseconds(400), starts: starts)
                XCTAssertEqual(window.files, 100, "The last payload must withdraw slots before any CLOSE")
                XCTAssertFalse(window.admit(size: 1024, resume: false, active: ids.count,
                                            reserved: UInt64(ids.count) * 1024, at: grant + .milliseconds(700)))
                publish(reverse ? Array(ids.reversed()) : ids, in: &window, at: grant + .milliseconds(900))
                XCTAssertEqual(window.files, 100)
            }
        }
    }

    func testResponsePauseAndQueueGrowthCannotBeWrittenOffAsIssuance() {
        let grant = ContinuousClock.now
        var responseOnly = earned256(at: grant)
        let dense = (0..<128).map { $0 * 350 }
        let pause = dense.indices.map { $0 < 64 ? 120_000 + $0 * 100 : 210_000 + ($0 - 64) * 100 }
        pairedReads(&responseOnly, at: grant + .milliseconds(400), starts: dense, replies: pause)
        XCTAssertEqual(responseOnly.files, 100)
        for delay in [12_500, 12_501, 75_001] {
            var window = earned256(at: grant)
            var arrivals = split128.map { $0 + 150_000 }
            arrivals[5] += delay
            pairedReads(&window, at: grant + .milliseconds(400), starts: split128, replies: arrivals)
            XCTAssertEqual(window.files, delay == 12_500 ? 256 : (delay == 12_501 ? 100 : 32))
        }
        // The independent review's 224→226 ms change must never make
        // the remaining slow 255 peers a source of positive evidence.
        for delay in [224_000, 226_000] {
            var window = earned256(at: grant)
            let starts = (0..<256).map { $0 * 580 }
            var arrivals = starts.map { $0 + 150_000 }
            arrivals[0] = delay
            arrivals[255] += 50_000
            let ids = pairedReads(&window, at: grant + .milliseconds(400), starts: starts, replies: arrivals)
            XCTAssertEqual(window.files, delay == 224_000 ? 100 : 32)
            publish(ids, in: &window, at: grant + .milliseconds(900))
            XCTAssertFalse(window.trackingTinyReads)
        }
    }

    func testFastReadsBehindASlowMetadataOrPublicationGateCannotRenew() {
        let grant = ContinuousClock.now
        var gated = earned256(at: grant)
        for i in 0..<4 { burst(&gated, at: grant + .milliseconds(450 + 390 * i), count: 43) }
        XCTAssertEqual(gated.files, 100)
        var late = earned256(at: grant)
        pairedReads(&late, at: grant + .milliseconds(560), starts: split128)
        XCTAssertEqual(late.files, 100, "One more RTT cannot fit even if the remaining CLOSEs are prompt")
        for extra in [0, 1] {
            var window = earned256(at: grant)
            let ids = pairedReads(&window, at: grant + .milliseconds(400), starts: split128)
            XCTAssertEqual(window.files, 256)
            publish(ids, in: &window, at: grant + .microseconds(952_500 + extra))
            XCTAssertEqual(window.files, extra == 0 ? 256 : 100)
        }
    }

    func testFasterPublicationsCannotSubstituteForTheRetainedGroupOrMaskASlowOne() {
        let grant = ContinuousClock.now
        for slow in [false, true] {
            var window = earned256(at: grant)
            let first = pairedReads(&window, at: grant + .milliseconds(325), starts: split128)
            let other = (0..<128).map { $0 * (slow ? 750 : 100) }
            let second = pairedReads(&window, at: grant + .milliseconds(610), starts: other, active: 128)
            XCTAssertEqual(window.files, slow ? 100 : 256)
            publish(Array(first.dropLast()), in: &window, at: grant + .milliseconds(880))
            publish(second, in: &window, at: grant + .milliseconds(930))
            var held = window
            XCTAssertFalse(held.admit(size: 1024, resume: false, active: 100, reserved: 100 * 1024,
                                      at: grant + .milliseconds(953)), "The other group must not extend the proof")
            publish(Array(first.suffix(1)), in: &window, at: grant + .milliseconds(945))
            XCTAssertEqual(window.files, slow ? 100 : 256)
        }
    }

    func testProvisionalGapCannotOverruleChangedCapacityCompetitorFailureOrMixedListing() {
        let grant = ContinuousClock.now
        let available = OSAllocatedUnfairLock(initialState: 512)
        var window = earned256(at: grant) { available.withLock { $0 } }
        let ids = pairedReads(&window, at: grant + .milliseconds(400), starts: split128)
        XCTAssertEqual(window.files, 256)
        var mixed = window, peer = window, failed = window, refused = window
        mixed.discovered([FolderMember(path: "later", kind: .file, size: 512)], files: 10_001)
        XCTAssertEqual(mixed.files, 100)
        peer.activity.enter()
        XCTAssertFalse(peer.admit(size: 1024, resume: false, active: 128, reserved: 128 * 1024,
                                  at: grant + .milliseconds(700)))
        peer.activity.leave()
        XCTAssertEqual(peer.files, 100)
        failed.finish(ids[0], size: 1024, resume: false, completed: false, at: grant + .milliseconds(700))
        XCTAssertEqual(failed.files, 100)
        XCTAssertTrue(refused.deferRead(UUID(), retried: false))
        XCTAssertFalse(refused.admit(size: 1024, resume: false, active: 0, reserved: 0, at: grant + .milliseconds(700)))
        available.withLock { $0 = 192 }
        XCTAssertTrue(window.admit(size: 1024, resume: false, active: 128, reserved: 128 * 1024,
                                   at: grant + .milliseconds(700)))
        XCTAssertEqual(window.files, 192)
        available.withLock { $0 = 512 }
        publish(ids, in: &window, at: grant + .milliseconds(900))
        XCTAssertEqual(window.files, 192, "Renewal must not repromote even when capacity recovers")
    }

    private func start(_ server: WindowServer, direction: FolderTransfer.Direction = .download,
                       source: URL? = nil, directory: URL? = nil) throws -> (FolderTransferManager, FolderTransfer) {
        let key = try NIOSSHPublicKey(openSSHPublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl")
        let profile = ConnectionProfile(name: "Folder", host: "folder.invalid", username: "user",
                                        identityID: UUID(), startingDirectory: "/srv")
        let job = FolderTransfer(profile: profile, name: "Bundle", remotePath: "/srv/Bundle", direction: direction,
                                 trusted: ServerHostKeys(destination: try HostKeyDetails(publicKey: key)))
        let manager = try FolderTransferManager(directory: directory ?? temporaryURL())
        manager.availableBytes = { _ in Int64.max }
        manager.setForeground(true, sceneID: UUID())
        try FolderTransferWorker.$sampling.withValue(server.timeline?.sampling) {
            try manager.start(job, source: source, service: server)
        }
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

    private func verifyBundle(_ job: FolderTransfer, in directory: URL, child: Bool) throws {
        let reopened = try FolderTransferManager(directory: directory)
        let saved = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual(saved.id, job.id)
        XCTAssertEqual(saved.state, .completed, saved.message ?? "")
        XCTAssertTrue(saved.discoveryComplete)
        XCTAssertEqual(saved.failed, 0)
        XCTAssertEqual(saved.files, 512)
        XCTAssertEqual(saved.completedFiles, saved.files)
        XCTAssertEqual(saved.bytes, 512 * 1024)
        XCTAssertEqual(saved.totalBytes, saved.bytes)
        let root = try reopened.completedURL(job.id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 512 + (child ? 1 : 0))
        if child {
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("child").path).isEmpty)
        }
        for i in 0..<512 {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("file-\(i)")), WindowServer.payload(i, count: 1024))
        }
    }

    private func reopenStopped(_ job: FolderTransfer, in directory: URL, child: Bool,
                               state: FolderTransfer.State = .cancelled) async throws {
        let reopened = try FolderTransferManager(directory: directory)
        let saved = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual(saved.state, state)
        XCTAssertEqual(saved.completedFiles, 100)
        XCTAssertEqual(saved.bytes, 100 * 1024)
        XCTAssertThrowsError(try reopened.completedURL(job.id))
        let resume = WindowServer(count: 512, bytes: 1024, handles: 192, child: child)
        await resume.releaseAll()
        reopened.availableBytes = { _ in Int64.max }
        reopened.setForeground(true, sceneID: UUID())
        try reopened.start(saved, source: nil, service: resume)
        try await waitUntil { reopened.activeID == nil }
        let attempts = await resume.attempts
        XCTAssertEqual(Set(attempts.keys), Set(100..<512), "Never reopen committed files")
        XCTAssertTrue(attempts.values.allSatisfy { $0 == 1 })
        try verifyBundle(job, in: directory, child: child)
    }

    func testExpandedRefusalsDrainBeforeRetryAndSurviveCancellation() async throws {
        for (handles, cancel) in [(191, false), (190, false), (190, true)] {
            let timeline = WindowTimeline()
            let server = WindowServer(count: 512, bytes: 1024, handles: handles, timeline: timeline)
            let directory = temporaryURL()
            let (manager, job) = try start(server, directory: directory)
            try await waitUntil("initial automatic cohort") { await server.held == 100 }
            await server.releaseHeld()
            try await waitUntil("worker accepted all refusals from the expanded wave") {
                let held = await server.held
                return held == handles && timeline.deferred == 192 - handles
            }
            let peak = await server.peak, before = await server.attempts
            XCTAssertEqual(peak, handles)
            XCTAssertEqual(before.count, 100 + 192)
            XCTAssertTrue(before.values.allSatisfy { $0 == 1 })
            if cancel {
                manager.cancel(job.id)
                XCTAssertEqual(manager.activeID, job.id, "Cancellation must still join all held reads")
                try await waitUntil("held reads received cancellation") { timeline.cancelled }
            } else {
                await server.releaseHeld(handles - 1)
                try await waitUntil("one original READ still held") { await server.open == 1 }
                let during = await server.attempts
                XCTAssertEqual(during, before, "Neither retries nor fresh work may jump the drain")
            }
            await server.releaseAll()
            try await waitUntil { manager.activeID == nil }
            let attempts = await server.attempts, early = await server.overlappedRetry, failures = await server.refusals
            XCTAssertFalse(early)
            XCTAssertEqual(failures, 192 - handles)
            if cancel {
                XCTAssertEqual(attempts, before)
                try await reopenStopped(job, in: directory, child: false)
            } else {
                XCTAssertEqual(attempts.count, 512)
                XCTAssertEqual(attempts.values.filter { $0 == 2 }.count, 192 - handles)
                XCTAssertTrue(attempts.values.allSatisfy { (1...2).contains($0) })
                try verifyBundle(job, in: directory, child: false)
            }
        }
    }

    func testLateChildOpenUsesSharedHandleBudgetAndCancellationJoinsTheDrain() async throws {
        for cancel in [false, true] {
            let timeline = WindowTimeline()
            let server = WindowServer(count: 512, bytes: 1024, handles: 192, timeline: timeline, child: true)
            let directory = temporaryURL()
            let (manager, job) = try start(server, directory: directory)
            try await waitUntil("root CLOSE reply held") {
                let held = await server.held, closing = await server.rootClosing
                return closing && held == 100
            }
            await server.releaseHeld()
            try await waitUntil("extra slots available during root enumeration") { await server.held == 192 }
            await server.releaseRoot()
            try await waitUntil("child OPENDIR waiting for file handles") { timeline.waitingForWalk }
            let premature = await server.childOpens
            XCTAssertTrue(premature.isEmpty)
            if cancel {
                manager.cancel(job.id)
                XCTAssertEqual(manager.activeID, job.id)
                try await waitUntil("directory drain cancelled with held reads") { timeline.cancelled }
            } else {
                await server.releaseHeld(92)
                try await waitUntil("child OPENDIR under the original file cap") { await server.childOpens == [100] }
                await server.releaseOne()
                try await waitUntil("ordinary work continues during the OPENDIR") {
                    let held = await server.held, attempts = await server.attempts
                    return held == 100 && attempts.count == 293
                }
                await server.releaseChild()
                try await waitUntil("empty walk settled, wider work may resume") { await server.held == 192 }
            }
            await server.releaseAll()
            try await waitUntil { manager.activeID == nil }
            let children = await server.childOpens, failures = await server.refusals, attempts = await server.attempts
            XCTAssertEqual(failures, 0)
            XCTAssertEqual(children, cancel ? [] : [100])
            XCTAssertTrue(attempts.values.allSatisfy { $0 == 1 })
            if cancel {
                XCTAssertEqual(attempts.count, 292)
                try await reopenStopped(job, in: directory, child: true)
            } else {
                try verifyBundle(job, in: directory, child: true)
            }
        }
    }

    func testPartiallyDeliveredRootFailureRetiresExpansionWithoutRepeatingTheListing() async throws {
        let timeline = WindowTimeline()
        let server = WindowServer(count: 512, bytes: 1024, handles: 192, timeline: timeline, failListing: true)
        let (manager, _) = try start(server)
        try await waitUntil("first wave under a failed listing") { await server.held == 100 }
        await server.releaseHeld()
        try await waitUntil("the next ordinary wave continues") { await server.held >= 100 }
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let opens = await server.rootOpens, peak = await server.peak
        XCTAssertEqual(opens, 1)
        XCTAssertEqual(peak, 100)
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertEqual(manager.items.first?.completedFiles, 512)
        XCTAssertEqual(manager.items.first?.failed, 1)
        XCTAssertEqual(manager.items.first?.discoveryComplete, false)
    }

    func testExpandedSizeChangeAndDescriptorExhaustionNeverPublishTheAffectedFile() async throws {
        for fault in [WindowServer.Fault.changedSize, .descriptors] {
            let timeline = WindowTimeline()
            let server = WindowServer(count: 512, bytes: 1024, handles: 192, timeline: timeline)
            let directory = temporaryURL()
            let (manager, job) = try start(server, directory: directory)
            try await waitUntil { await server.held == 100 }
            await server.releaseHeld()
            try await waitUntil { await server.held == 192 }
            await server.releaseFault(fault)
            try await waitUntil("one failed GET returned") { await server.open == 191 }
            if fault == .descriptors {
                try await waitUntil("EMFILE cancelled the other GETs") { timeline.cancelled }
            }
            await server.releaseAll()
            try await waitUntil { manager.activeID == nil }
            let failedIndex = await server.failedIndex, attempts = await server.attempts
            let index = try XCTUnwrap(failedIndex)
            let target = FolderLocal(root: directory, job: job).payload.appendingPathComponent("file-\(index)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertEqual(manager.items.first?.state, .failed)
            XCTAssertEqual(attempts[index], 1)
            if fault == .descriptors {
                XCTAssertEqual(attempts.count, 292)
                try await reopenStopped(job, in: directory, child: false, state: .failed)
            } else {
                XCTAssertEqual(manager.items.first?.failed, 1)
                XCTAssertEqual(manager.items.first?.completedFiles, 511)
            }
        }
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

/// The server advances one READ round trip when it releases a held wave.
/// A small positive tick also gives each payload a distinct arrival time.
private final class WindowTimeline: Sendable {
    private let instant = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    private let drains = OSAllocatedUnfairLock(initialState: (walk: false, refused: 0, cancelled: false))
    var waitingForWalk: Bool { drains.withLock { $0.walk } }
    var deferred: Int { drains.withLock { $0.refused } }
    var cancelled: Bool { drains.withLock { $0.cancelled } }
    func cancel() { drains.withLock { $0.cancelled = true } }
    func advance() { instant.withLock { $0 += .milliseconds(150) } }
    var sampling: FolderTransferWorker.Sampling {
        .init(clock: { [instant] in
            instant.withLock { now in
                now += .microseconds(10)
                return now
            }
        }, capacity: { 192 }, draining: { [drains] event in
            drains.withLock { state in
                switch event {
                case .directories: state.walk = true
                case .refused(let count): state.refused = count
                }
            }
        })
    }
}

/// Hold each accepted file until the test releases it. The worker owns real
/// local files, reservations, journal commits and progress on both paths.
private actor WindowServer: FolderTransferService, FolderTransferTimingReporting {
    enum Fault: Sendable { case changedSize, descriptors }
    private var nextFault: Fault?
    private(set) var failedIndex: Int?
    nonisolated let folderTiming = FolderTransferTiming()
    nonisolated let timeline: WindowTimeline?
    private let count: Int
    private let bytes: Int
    private let handles: Int
    private let errors: Bool
    private let child: Bool
    private let failListing: Bool
    private var holding = true
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var rootClose, childOpen: CheckedContinuation<Void, Never>?
    private var active = Set<Int>(), draining = Set<Int>()
    private(set) var peak = 0
    private(set) var rootOpens = 0
    private(set) var childOpens: [Int] = []
    var rootClosing: Bool { rootClose != nil }
    var open: Int { active.count }
    private(set) var attempts: [Int: Int] = [:]
    private(set) var refusals = 0
    private(set) var overlappedRetry = false
    private(set) var marker: UUID?
    private(set) var published: Set<UUID> = []
    var held: Int { waiting.count }

    init(count: Int, bytes: Int, handles: Int = 100, errors: Bool = false,
         timeline: WindowTimeline? = nil, child: Bool = false, failListing: Bool = false) {
        self.count = count
        self.bytes = bytes
        self.handles = handles
        self.errors = errors
        self.timeline = timeline
        self.child = child
        self.failListing = failListing
    }

    private func hold() async throws {
        if holding { await withCheckedContinuation { waiting.append($0) } }
        try Task.checkCancellation()
    }
    func releaseOne() { waiting.removeLast().resume() }
    func releaseFault(_ fault: Fault) {
        nextFault = fault
        timeline?.advance()
        releaseOne()
    }
    func releaseHeld(_ count: Int? = nil) {
        timeline?.advance()
        for _ in 0..<(count ?? waiting.count) { releaseOne() }
    }
    func releaseRoot() { rootClose?.resume(); rootClose = nil }
    func releaseChild() { childOpen?.resume(); childOpen = nil }
    func releaseAll() {
        holding = false
        releaseHeld()
        releaseRoot()
        releaseChild()
    }
    func prepare(_ job: FolderTransfer) async throws { XCTAssertEqual(job.remotePath, "/srv/Bundle") }
    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        if child && path == "/srv/Bundle/child" {
            childOpens.append(open)
            guard open < handles else { throw RemoteFileError.operationFailed("Shared handle limit") }
            if holding { await withCheckedContinuation { childOpen = $0 } }
            try Task.checkCancellation()
            return
        }
        XCTAssertEqual(path, "/srv/Bundle")
        rootOpens += 1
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
        if failListing { throw RemoteFileError.permissionDenied }
        if child {
            try await receive([RemoteEntry(name: "child", path: path + "/child", kind: .directory)])
            // The server has freed this handle. Delay the CLOSE reply so the
            // next directory can race a full wave of already accepted GETs.
            if holding { await withCheckedContinuation { rootClose = $0 } }
            try Task.checkCancellation()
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
        XCTAssertNil(rootClose)
        XCTAssertNil(childOpen)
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
        if attempts[index] != 1 && !draining.isEmpty { overlappedRetry = true }
        if open + (childOpen == nil ? 0 : 1) >= handles || (errors && index == 0) {
            if refusals == 0 { draining = active }
            refusals += 1
            throw try refusal()
        }
        if errors && index == 2 { throw RemoteFileError.permissionDenied }
        XCTAssertTrue(active.insert(index).inserted)
        peak = max(peak, open)
        defer {
            active.remove(index)
            draining.remove(index)
        }
        await progress(.init(totalBytes: size))
        if errors && index == 1 { throw try refusal() }
        try await withTaskCancellationHandler {
            try await hold()
        } onCancel: { [timeline] in timeline?.cancel() }
        let fault = nextFault
        if let fault {
            nextFault = nil
            failedIndex = index
            if fault == .descriptors { throw POSIXError(.EMFILE) }
        }
        try Self.payload(index, count: bytes).write(to: url, options: .protectedUnlessOpen)
        if bytes > 0 { await progress(.init(receivedBytes: UInt64(bytes), totalBytes: size)) }
        await progress(.init(receivedBytes: UInt64(bytes), totalBytes: size, isComplete: true))
        let finalSize = fault == .changedSize ? UInt64(bytes + 1) : size
        return RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file, size: finalSize, modifiedAt: date)
    }

    static func payload(_ index: Int, count: Int) -> Data {
        var result = Data(repeating: UInt8(truncatingIfNeeded: index), count: count)
        if index > 255, count > 1 { result[1] ^= UInt8(truncatingIfNeeded: index >> 8) }
        return result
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
