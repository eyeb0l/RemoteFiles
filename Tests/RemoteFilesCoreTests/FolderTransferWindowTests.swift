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
        XCTAssertTrue(medium.admit(size: 8192, resume: false, active: 63, reserved: 63 * 8192))
        XCTAssertFalse(medium.admit(size: 8193, resume: false, active: 63, reserved: 63 * 8192))
        XCTAssertFalse(medium.admit(size: 0, resume: false, active: 64, reserved: 64 * 8192))
        var fixed = FolderFileWindow(fixed: (128, 1024))
        fixed.configure(.init(lookup: .milliseconds(150), followUp: .milliseconds(150)), direction: .download)
        XCTAssertTrue(fixed.admit(size: 1, resume: false, active: 127, reserved: 1023))
        XCTAssertFalse(fixed.admit(size: 0, resume: false, active: 128, reserved: 1024))
        XCTAssertFalse(fixed.admit(size: 2, resume: false, active: 1, reserved: 1023))
        XCTAssertTrue(fixed.admit(size: 4096, resume: false, active: 0, reserved: 0))
        XCTAssertFalse(fixed.admit(size: 0, resume: false, active: 1, reserved: 4096))
    }

    func testSlowWriteAcknowledgementStopsWiderRefillsWithoutWaitingForClose() {
        // After a refusal a new upload returns to the width it grew from, and no longer follows its own delay.
        let start = ContinuousClock.now
        var wide = candidate(direction: .upload)
        for i in 0..<2 { burst(&wide, at: start + .seconds(i)) }
        XCTAssertEqual(wide.files, 128)
        XCTAssertTrue(wide.deferOpen(UUID(), retried: false))
        wide.drained()
        XCTAssertEqual(wide.files, 100)
        XCTAssertFalse(wide.adaptive)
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
        wide.configure(.init(lookup: .milliseconds(150), followUp: .milliseconds(150)), direction: .upload)
        XCTAssertEqual(wide.files, 32, "A later page cannot erase an observed stall")
        let empty = UUID()
        fast.observe(.init(totalBytes: 0), id: empty, size: 0, at: start)
        fast.observe(.init(totalBytes: 0, isComplete: true), id: empty, size: 0, at: start + .seconds(2))
        XCTAssertEqual(fast.files, 100, "An empty file provides no payload timing")
    }

    func testTheFileThatTimedTheRouteHoldsWiderSlotsUntilItReturns() {
        for (size, resume, holds) in [(UInt64(1024), true, true), (8193, false, true), (1024, false, false)] {
            var window = FolderFileWindow()
            let first = UUID()
            XCTAssertTrue(window.admit(size: size, resume: resume, active: 0, reserved: 0))
            window.configure(.init(lookup: .milliseconds(150), followUp: .milliseconds(155)), direction: .download,
                             first: (size, resume))
            XCTAssertEqual(window.files, 100)
            XCTAssertEqual(window.admit(size: 1024, resume: false, active: 32, reserved: 0), !holds)
            window.finish(first, size: size, resume: resume)
            XCTAssertTrue(window.admit(size: 1024, resume: false, active: 32, reserved: 0))
            // Later files are counted as before.
            XCTAssertTrue(window.admit(size: 1024, resume: true, active: 31, reserved: 0))
            XCTAssertFalse(window.admit(size: 1024, resume: false, active: 32, reserved: 0))
        }
        // A first file that failed for good has already narrowed the job.
        var failed = FolderFileWindow()
        failed.fileFailed(lasting: true)
        failed.configure(.init(lookup: .milliseconds(150), followUp: .milliseconds(155)), direction: .download)
        XCTAssertEqual(failed.files, 32)
    }

    func testRefusalUsesOnlyProvenConcurrentHandlesAndNeverDefersASecondAttempt() {
        for handles in [0, 4, 32, 54] {
            var wide = window(150, 153)
            XCTAssertTrue(wide.admit(size: 0, resume: false, active: 32, reserved: 0))
            let refused = UUID()
            XCTAssertTrue(wide.deferOpen(refused, retried: false))
            let opened = (0..<handles).map { _ in UUID() }
            for id in opened {
                wide.observe(.init(totalBytes: 0), id: id, size: 0, at: .now)
                XCTAssertFalse(wide.deferOpen(id, retried: false), "Even an empty read opened a handle")
            }
            for id in opened { wide.finish(id, size: 0, resume: false) }
            wide.drained()
            XCTAssertEqual(wide.files, min(32, max(1, handles)))
            XCTAssertFalse(wide.deferOpen(refused, retried: true))
            XCTAssertEqual(wide.files, 1)
        }
    }

    private func candidate(total: Int = 10_000, restoring: Bool = false,
                           direction: FolderTransfer.Direction = .download, trip: Int = 150,
                           capacity: @escaping @Sendable () -> Int = { 512 }) -> FolderFileWindow {
        let activity = FolderFileWindow.Activity()
        activity.enter()
        var result = FolderFileWindow(restoring: restoring, activity: activity, capacity: capacity)
        result.discovered(files: total)
        result.configure(.init(lookup: .milliseconds(trip), followUp: .milliseconds(trip + 3)), direction: direction)
        return result
    }

    /// Every file is admitted before the first READ and waits `delay` for it.
    private func burst(_ window: inout FolderFileWindow, at start: ContinuousClock.Instant,
                       count: Int? = nil, bytes: UInt64 = 1024, delay: Duration = .milliseconds(150)) {
        let ids = (0..<(count ?? window.files)).map { _ in UUID() }
        for i in ids.indices {
            XCTAssertTrue(window.admit(size: bytes, resume: false, active: i, reserved: UInt64(i) * bytes))
        }
        for id in ids { window.observe(.init(totalBytes: bytes), id: id, size: bytes, at: start) }
        for id in ids {
            window.observe(.init(receivedBytes: bytes, totalBytes: bytes), id: id, size: bytes, at: start + delay)
        }
        for id in ids {
            window.observe(.init(receivedBytes: bytes, totalBytes: bytes, isComplete: true), id: id, size: bytes, at: start + delay * 2)
            window.finish(id, size: bytes, resume: false)
        }
    }

    func testPromptReadsDoubleAFullWindowAndChargeEveryEOF() {
        var window = candidate()
        var now = ContinuousClock.now
        for expected in [200, 400, 512, 512] {
            burst(&window, at: now)
            XCTAssertEqual(window.files, expected)
            XCTAssertEqual(window.bytes, 1 << 20)
            now += .seconds(1)
        }
        XCTAssertTrue(window.admit(size: 1024, resume: false, active: 511, reserved: 511 * 1024))
        XCTAssertFalse(window.admit(size: 1, resume: false, active: 512, reserved: 512 * 1024))
        let budget = window.bytes
        XCTAssertTrue(window.admit(size: 1024, resume: false, active: 511, reserved: budget - 1024 - 512))
        XCTAssertFalse(window.admit(size: 1024, resume: false, active: 511, reserved: budget - 1024 - 511))
        XCTAssertFalse(window.admit(size: 8193, resume: false, active: 100, reserved: 100 * 1024))
        XCTAssertFalse(window.admit(size: 1024, resume: true, active: 100, reserved: 100 * 1024))
        XCTAssertEqual(window.files, 512, "A larger file waits for its turn without undoing the width")
    }

    func testOnlyAFullWindowOfALargeFolderGrows() {
        let now = ContinuousClock.now
        for (direction, grown) in [(FolderTransfer.Direction.download, 400), (.upload, 128)] {
            for (shape, expected) in [(candidate(total: 511, direction: direction), 100),
                                      (candidate(total: 512, direction: direction), grown)] {
                var window = shape
                // No upload widens in its first burst, before a file is published.
                for i in 0..<2 { burst(&window, at: now + .seconds(i)) }
                XCTAssertEqual(window.files, expected)
            }
        }
        var fixed = FolderFileWindow(fixed: (128, 1 << 20))
        burst(&fixed, at: now)
        XCTAssertEqual(fixed.files, 128)
        for count in [1, 70] {
            var part = candidate()
            for i in 0..<70 { burst(&part, at: now + .seconds(i), count: count) }
            XCTAssertEqual(part.files, 100, "\(count) files cannot show what 100 would do")
        }
        var tooLarge = candidate()
        for i in 0..<20 { burst(&tooLarge, at: now + .seconds(i), count: 16, bytes: 65_536, delay: .seconds(1)) }
        XCTAssertEqual(tooLarge.files, 100)
    }

    func testAQueueCutsTheWindowToTheWidthThatFits() {
        let now = ContinuousClock.now
        // Allowed 40 ms over 150: 190 / 240 of the files would wait 40 ms.
        var queued = candidate()
        burst(&queued, at: now, delay: .milliseconds(240))
        XCTAssertEqual(queued.files, 79)
        // One decision never takes more than half, or goes below 32.
        for expected in [39, 32, 32] {
            burst(&queued, at: now + .seconds(100 - expected), delay: .seconds(3))
            XCTAssertEqual(queued.files, expected)
        }
        // The first decision after a cut that finds no queue grows gently.
        burst(&queued, at: now + .seconds(200))
        XCTAssertEqual(queued.files, 41)
        burst(&queued, at: now + .seconds(201))
        XCTAssertEqual(queued.files, 82)
        for i in 0..<20 { burst(&queued, at: now + .seconds(300 + i), delay: .zero) }
        XCTAssertEqual(queued.files, 512, "An instant reply is not a division by zero")
    }

    func testASilentServerCutsTheWindowButAFewSilentReadsDoNot() {
        let now = ContinuousClock.now
        for silent in [20, 60] {
            var window = candidate(total: 511)
            for i in 0..<100 {
                XCTAssertTrue(window.admit(size: 1024, resume: false, active: i, reserved: UInt64(i) * 1024))
            }
            for _ in 0..<silent { window.observe(.init(totalBytes: 1024), id: UUID(), size: 1024, at: now) }
            for round in 0..<3 {
                let ids = (silent..<100).map { _ in UUID() }, opened = now + .seconds(round)
                for id in ids { window.observe(.init(totalBytes: 1024), id: id, size: 1024, at: opened) }
                for id in ids {
                    window.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: id, size: 1024, at: opened + .milliseconds(150))
                }
            }
            XCTAssertEqual(window.files, silent == 20 ? 100 : 50)
        }
    }

    func testAnotherFolderJobReturnsTheWindowToAHundred() {
        let now = ContinuousClock.now
        for (direction, first, earned) in [(FolderTransfer.Direction.download, 200, 200), (.upload, 100, 128)] {
            var window = candidate(direction: direction)
            burst(&window, at: now - .seconds(1))
            XCTAssertEqual(window.files, first, "An upload has to publish a file before it widens")
            if first < earned { burst(&window, at: now) }
            XCTAssertEqual(window.files, earned)
            window.activity.enter()
            XCTAssertFalse(window.admit(size: 1024, resume: false, active: 100, reserved: 100 * 1024))
            XCTAssertEqual(window.files, 100)
            burst(&window, at: now + .seconds(1))
            XCTAssertEqual(window.files, 100)
            window.activity.leave()
            burst(&window, at: now + .seconds(2))
            XCTAssertEqual(window.files, earned, "The width is earned again once this job is alone")
        }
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
        for i in 0..<4 { burst(&phone, at: start + .seconds(i)) }
        XCTAssertEqual(phone.files, 256, "A fast link cannot override the device ceiling")
    }

    func testTheOpenFileLimitRisesOnlyAsFarAsItMay() {
        func check(_ soft: rlim_t, hard: rlim_t = .max, process: Int? = 10_240, works: Bool = true,
                   asks: rlim_t?, gives: Int, line: UInt = #line) {
            var asked: rlim_t?
            let limit = FolderFileWindow.openFileLimit(rlimit(rlim_cur: soft, rlim_max: hard), processLimit: process) {
                XCTAssertEqual($0.rlim_max, hard, line: line)
                asked = $0.rlim_cur
                return works
            }
            XCTAssertEqual(asked, asks, line: line)
            XCTAssertEqual(limit, gives, line: line)
        }
        check(256, asks: 1024, gives: 1024)
        check(256, hard: 512, asks: 512, gives: 512)
        check(256, process: 700, asks: 700, gives: 700)
        check(256, works: false, asks: 1024, gives: 256)
        check(256, process: nil, asks: nil, gives: 256)
        check(256, hard: 256, asks: nil, gives: 256)
        check(1024, asks: nil, gives: 1024)
        check(4096, asks: nil, gives: 4096)
    }

    func testARaisedLimitLeavesRoomForAFullWindowAndTheRestOfTheApp() {
        func slots(used: Int, memory: Int? = nil) -> Int {
            FolderFileWindow.capacity(limit: 1024, mobileHeadroom: memory) { Int($0) >= used }
        }
        XCTAssertEqual(slots(used: 320), 512)
        XCTAssertEqual(slots(used: 321), 384)
        XCTAssertEqual(slots(used: 256, memory: 128 << 20), 256)
        XCTAssertEqual(slots(used: 257, memory: 128 << 20), 192)
    }

    #if os(macOS)
    /// The soft limit after a download grew as far as this process lets it.
    private func limitAfterGrowing(from soft: rlim_t) -> (files: Int, limit: rlim_t) {
        var original = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &original), 0)
        defer { XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &original), 0) }
        var limits = original
        limits.rlim_cur = soft
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &limits), 0)
        let activity = FolderFileWindow.Activity()
        activity.enter()
        var window = FolderFileWindow(activity: activity, capacity: { FolderFileWindow.spareFiles() })
        window.discovered(files: 10_000)
        window.configure(.init(lookup: .milliseconds(150), followUp: .milliseconds(153)), direction: .download)
        XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &limits), 0)
        XCTAssertEqual(limits.rlim_cur, soft, "A window that has not grown leaves the limit alone")
        let start = ContinuousClock.now
        for i in 0..<4 { burst(&window, at: start + .seconds(i)) }
        XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &limits), 0)
        XCTAssertEqual(limits.rlim_max, original.rlim_max)
        return (window.files, limits.rlim_cur)
    }

    func testGrowthRaisesTheOpenFileLimitAnAppStartsWith() {
        let grown = limitAfterGrowing(from: 256)
        XCTAssertEqual(grown.limit, 1024)
        XCTAssertGreaterThan(grown.files, 100)
    }

    func testGrowthNeverLowersTheOpenFileLimit() {
        let grown = limitAfterGrowing(from: 2048)
        XCTAssertEqual(grown.limit, 2048)
        XCTAssertGreaterThan(grown.files, 100)
    }
    #endif

    func testOneUnexpectedRefusalFreezesWideAdmissionAndRequiresNewOverlapDuringDrain() {
        var window = candidate()
        let start = ContinuousClock.now
        burst(&window, at: start)
        XCTAssertEqual(window.files, 200)
        let refused = UUID()
        XCTAssertTrue(window.deferOpen(refused, retried: false))
        let accepted = (0..<7).map { _ in UUID() }
        for id in accepted { window.observe(.init(totalBytes: 1024), id: id, size: 1024, at: start + .milliseconds(500)) }
        for id in accepted {
            XCTAssertFalse(window.admit(size: 1024, resume: false, active: 1, reserved: 1024))
            window.finish(id, size: 1024, resume: false)
        }
        window.drained()
        XCTAssertEqual(window.files, 7, "Do not reuse the larger overlap from the previous successful wave")
        XCTAssertFalse(window.deferOpen(refused, retried: true))
        XCTAssertEqual(window.files, 1)
    }

    func testASlowFirstListingOnlyDecidesWhereTheWindowStarts() {
        // A server takes its time over the first page of a large folder, or
        // over the first marker of an upload.
        for (trip, page) in [(12, 40), (20, 45), (40, 65), (150, 250)] {
            for direction in [FolderTransfer.Direction.download, .upload] {
                let activity = FolderFileWindow.Activity()
                activity.enter()
                var window = FolderFileWindow(activity: activity, capacity: { 512 })
                window.discovered(files: 10_000)
                window.configure(.init(lookup: .milliseconds(trip), followUp: .milliseconds(page)), direction: direction)
                XCTAssertEqual(window.files, 32)
                XCTAssertTrue(window.adaptive)
                let upload = direction == .upload
                _ = RollingServer(upload: upload, trip: { _ in Double(trip) / 1000 }).run(&window, files: 10_000)
                XCTAssertGreaterThanOrEqual(window.files, upload ? 128 : trip == 12 ? 200 : 300, "\(trip) ms")
            }
        }
        for near in [(2, 150), (150, 5), (9, 10)] {
            XCTAssertFalse(window(near.0, near.1).adaptive, "\(near) is not a distant server")
        }
    }

    func testARetryEarnsEverySlotPastTheOrdinaryWindow() {
        for direction in [FolderTransfer.Direction.download, .upload] {
            let upload = direction == .upload
            for trip in [40, 150] {
                var window = candidate(restoring: true, direction: direction, trip: trip)
                XCTAssertEqual(window.files, 32)
                let run = RollingServer(upload: upload, trip: { _ in Double(trip) / 1000 }).run(&window, files: 10_000)
                XCTAssertEqual(run.widths.first?.files, 64, "\(direction), \(trip) ms")
                XCTAssertGreaterThanOrEqual(window.files, upload ? 128 : 300, "\(direction), \(trip) ms")
                // It costs less than one more wave of thirty-two files each time the width doubles.
                var fresh = candidate(direction: direction, trip: trip)
                let usual = RollingServer(upload: upload, trip: { _ in Double(trip) / 1000 }).run(&fresh, files: 10_000)
                XCTAssertLessThan(run.seconds, usual.seconds + 4 * 8 * Double(trip) / 1000, "\(direction), \(trip) ms")
            }
        }
    }

    func testARetryStaysNarrowOnAServerThatTakesOneRequestAtATime() {
        // A hundred files at once may have timed out the attempt before it.
        for direction in [FolderTransfer.Direction.download, .upload] {
            let upload = direction == .upload, trips = upload ? 8.0 : 5
            for request in [0.085, 0.17] {
                let wait = Duration.milliseconds(Int(request * 1000))
                var window = FolderFileWindow(restoring: true, activity: .init(), capacity: { 512 })
                window.discovered(files: 1000)
                window.configure(.init(lookup: wait, followUp: wait), direction: direction)
                let run = RollingServer(upload: upload, trip: { _ in 0.001 }, rate: { _ in 1 / (request * trips) })
                    .run(&window, files: 1000)
                XCTAssertEqual(window.files, 32, "\(direction), \(request) s")
                XCTAssertTrue(run.widths.isEmpty, "\(direction), \(request) s")
                XCTAssertEqual(run.finished, 1000)
                XCTAssertLessThan(run.publications.map(\.seconds).max() ?? 0, 40, "\(direction), \(request) s")
            }
        }
    }

    func testAServerSlowOnlyToOpenFilesIsNotGivenMoreThanItCanStartInTime() {
        // Each READ comes straight back, but no byte of a file arrives until every OPEN before it is done.
        for restoring in [false, true] {
            for direction in [FolderTransfer.Direction.download, .upload] {
                for (trip, opening) in [(40, 0.13), (40, 0.25), (40, 0.48), (150, 0.13), (150, 0.48)] {
                    let label = "\(restoring ? "retried " : "")\(direction), \(trip) ms, \(opening) s"
                    var window = candidate(restoring: restoring, direction: direction, trip: trip)
                    var server = RollingServer(upload: direction == .upload, trip: { _ in Double(trip) / 1000 })
                    server.opening = opening
                    let run = server.run(&window, files: 2000)
                    XCTAssertEqual(run.finished, 2000, label)
                    XCTAssertLessThan(run.starts.map(\.seconds).max() ?? 0, 55, label)
                    XCTAssertLessThan(run.seconds, 2000 * opening * 1.3, "The server is still kept busy. " + label)
                }
            }
        }
    }

    func testEightKibibyteFilesFillTheByteBudgetAtFortyMilliseconds() {
        var window = candidate(trip: 40)
        let run = RollingServer(trip: { _ in 0.04 }, rate: { _ in 20_000 }, size: { _ in 8192 }).run(&window, files: 5_000)
        XCTAssertEqual(run.finished, 5_000)
        // Each file also reserves the byte of its EOF probe.
        XCTAssertEqual(run.widths.map(\.busiest).max(), (1 << 20) / 8193)
        // Five round trips each, 32 at a time, would take 31 s.
        XCTAssertLessThan(run.seconds, 12)
    }

    func testLateRepliesDoNotNarrowTheRestOfALargeDownload() {
        for late in [100, 1] {
            var window = candidate(total: 10_000)
            // One reply 60 ms late, or one in a hundred 200 ms late.
            let run = RollingServer(extra: { late == 1 ? ($0 == 30 ? 0.06 : 0) : ($0 % late == 30 ? 0.2 : 0) })
                .run(&window, files: 10_000)
            XCTAssertEqual(window.files, 512)
            XCTAssertLessThan(run.seconds, 25, "A hundred files at a time would need 75 s")
        }
    }

    func testJitterDoesNotStopGrowth() {
        var window = candidate(total: 10_000)
        let run = RollingServer(extra: { Double($0 * 7919 % 20) / 1000 }).run(&window, files: 10_000)
        XCTAssertEqual(window.files, 512)
        XCTAssertLessThan(run.seconds, 25)
    }

    private func middle(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }

    func testAnUnevenRouteIsNotTakenForAQueue() {
        for (trip, jitter) in [(20, 5), (40, 5), (40, 10), (150, 30)] {
            let seconds = (UInt64(0)..<9).map { seed in
                var window = candidate(total: 20_000, trip: trip)
                return RollingServer(trip: { _ in Double(trip) / 1000 }, jitter: { _ in Double(jitter) / 1000 }, seed: seed)
                    .run(&window, files: 20_000).seconds
            }
            // Thirty-two files at a time, five round trips each.
            let narrow = 20_000.0 / 32 * 5 * Double(trip) / 1000
            XCTAssertLessThan(middle(seconds), narrow / 3, "\(trip) ms, give or take \(jitter)")
        }
    }

    func testAnUploadOnAnUnevenRouteKeepsItsWidth() {
        for marker in [153, 450] {
            let seconds = (UInt64(0)..<9).map { seed in
                let activity = FolderFileWindow.Activity()
                activity.enter()
                var window = FolderFileWindow(activity: activity, capacity: { 512 })
                window.discovered(files: 5000)
                window.configure(.init(lookup: .milliseconds(150), followUp: .milliseconds(marker)), direction: .upload)
                return RollingServer(upload: true, jitter: { _ in 0.03 }, seed: seed).run(&window, files: 5000).seconds
            }
            // Thirty-two at a time, eight round trips each, would take 188 s.
            XCTAssertLessThan(middle(seconds), 95, "\(marker) ms marker")
        }
    }

    func testAnUnevenRouteStillShowsItsQueue() {
        for (trip, jitter, rate) in [(40, 10, 300.0), (40, 10, 100), (150, 30, 300), (150, 30, 60)] {
            let limit = 1.5 * min(0.04, Double(trip) / 2000)
            // Thirty-two files already queue this long on the slowest of these.
            let floor = max(0, 32 / rate - 5 * Double(trip) / 1000) / 5
            let settled = 5000 / rate
            let runs = (UInt64(0)..<9).map { seed in
                var window = candidate(total: 10_000, trip: trip)
                return RollingServer(trip: { _ in Double(trip) / 1000 }, rate: { _ in rate },
                                     jitter: { $0 < settled ? Double(jitter) / 1000 : 0 }, seed: seed).run(&window, files: 10_000)
            }
            for (from, to) in [(10, settled), (settled + 10, .infinity)] {
                let waits = runs.map { run in middle(run.waits.filter { from < $0.at && $0.at < to }.map(\.seconds)) }
                XCTAssertLessThan(middle(waits), limit + floor, "\(trip) ms, \(rate) files/s, from \(from) s")
            }
            XCTAssertLessThan(middle(runs.map(\.seconds)), 10_000 / rate * 1.25, "\(trip) ms, \(rate) files/s")
        }
    }

    func testMeasuringAnUnevenRouteDoesNotDoubleAWindowThatFits() {
        // Three hundred files a second and five round trips need 225 files.
        let waits = (UInt64(0)..<15).map { seed in
            var window = candidate(total: 10_000)
            let run = RollingServer(rate: { _ in 300 }, jitter: { _ in 0.03 }, seed: seed).run(&window, files: 10_000)
            let settled = run.waits.filter { $0.at > 5 }.map(\.seconds).sorted()
            return settled[settled.count * 95 / 100]
        }
        XCTAssertLessThan(middle(waits), 0.1)
    }

    func testACalmRouteTakesBackTheVariationAllowedForIt() {
        for calm in [false, true] {
            var window = candidate(), now = ContinuousClock.now
            func wave(_ count: Int? = nil, usual: Int) {
                let ids = (0..<(count ?? window.files)).map { _ in UUID() }
                for i in ids.indices { XCTAssertTrue(window.admit(size: 1024, resume: false, active: i, reserved: 0)) }
                for id in ids { window.observe(.init(totalBytes: 1024), id: id, size: 1024, at: now) }
                for (i, id) in ids.enumerated() {
                    // One reply in ten shows the bare round trip.
                    window.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: id, size: 1024,
                                   at: now + .milliseconds(i % 10 == 0 ? 150 : usual))
                }
                for id in ids { window.finish(id, size: 1024, resume: false) }
                now += .seconds(10)
            }
            wave(usual: 220)
            wave(usual: 220)
            wave(window.files / 2, usual: 220)
            if calm { wave(window.files / 2, usual: 150) }
            let before = window.files
            wave(usual: 220)
            if calm { XCTAssertLessThan(window.files, before, "Now it is a queue") }
            else { XCTAssertGreaterThan(window.files, before, "The route itself varies this much") }
        }
    }

    func testReadsSentBeforeTheWindowHalvedDoNotMeasureTheRoute() {
        let now = ContinuousClock.now
        var window = candidate(trip: 40)
        burst(&window, at: now, delay: .seconds(3))
        for i in 1...2 { burst(&window, at: now + .seconds(10 * i), delay: .milliseconds(55)) }
        // Twenty files are still in flight from the full width of 32.
        for i in 0..<20 { XCTAssertTrue(window.admit(size: 0, resume: false, active: i, reserved: 0)) }
        for wave in 0..<4 {
            let ids = (0..<20).map { _ in UUID() }, opened = now + .seconds(100 + wave)
            for id in ids { window.observe(.init(totalBytes: 1024), id: id, size: 1024, at: opened) }
            for id in ids {
                window.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: id, size: 1024, at: opened + .milliseconds(40))
            }
        }
        XCTAssertFalse(window.admit(size: 1024, resume: false, active: 20, reserved: 0), "Still waiting for sixteen or fewer")
    }

    func testAMeasurementNeverHoldsBackFilesThatCannotEndIt() {
        let now = ContinuousClock.now
        for (direction, size) in [(FolderTransfer.Direction.download, UInt64(0)), (.download, 9216), (.upload, 0), (.upload, 1025)] {
            var window = candidate(direction: direction, trip: 40)
            burst(&window, at: now, delay: .seconds(3))
            XCTAssertEqual(window.files, 32)
            for i in 1...2 { burst(&window, at: now + .seconds(10 * i), delay: .milliseconds(55)) }
            XCTAssertFalse(window.admit(size: 1024, resume: false, active: 20, reserved: 0), "Half of 32 measures the route")
            XCTAssertTrue(window.admit(size: size, resume: false, active: 20, reserved: 0), "\(size) bytes")
        }
    }

    func testAQueueTheWidthCannotHalveIsNotTheRoute() {
        // The byte budget holds 8 KiB files to 127, whatever the width.
        var window = candidate(total: 20_000)
        let run = RollingServer(rate: { _ in 700 }, size: { $0 < 6000 ? 1024 : 8192 }).run(&window, files: 16_000)
        let waits = run.waits.filter { $0.at > run.seconds / 2 }.map(\.seconds).sorted()
        XCTAssertLessThan(waits[waits.count * 95 / 100], 0.06)
    }

    func testOneSilentReadDoesNotHoldTheOthersBack() {
        var window = candidate(total: 5000)
        let run = RollingServer(extra: { $0 == 40 ? nil : 0 }).run(&window, files: 5000)
        XCTAssertEqual(run.finished, 4999)
        XCTAssertEqual(window.files, 512)
        XCTAssertGreaterThanOrEqual(run.widths.map(\.files).min() ?? 0, 100)
    }

    func testAnOverloadIsCutOnceAndItsQueueStaysBounded() {
        // The server slows from 5,000 to 300 files a second. Five round
        // trips of 150 ms then keep 225 files busy with nothing waiting.
        var window = candidate(total: 20_000)
        let run = RollingServer(rate: { $0 < 5 ? 5000 : 300 }).run(&window, files: 20_000)
        let after = run.widths.filter { (5..<10).contains($0.at) }.map(\.files)
        XCTAssertEqual(after.count, 1, "One cut for one overload")
        XCTAssertTrue((225...300).contains(after.first ?? 0), "\(after)")
        XCTAssertLessThan(run.seconds, 85)
        let settled = run.waits.filter { $0.at > 15 }.map(\.seconds)
        XCTAssertLessThan(settled.reduce(0, +) / Double(settled.count), 0.04, "Other people wait behind this queue too")
        XCTAssertLessThanOrEqual(window.files, 300, "Its own queue never becomes the base round trip")
    }

    func testAWidthIsNotRaisedUntilItHasBeenUsed() {
        // Every larger file empties the window to 32 before it can start.
        var window = candidate(total: 10_000)
        let run = RollingServer(size: { $0 % 300 == 299 ? 9216 : 1024 }).run(&window, files: 10_000)
        XCTAssertFalse(run.widths.isEmpty)
        var width = 100
        for step in run.widths {
            if step.files > width { XCTAssertGreaterThanOrEqual(step.busiest * 4, width * 3, "\(width) to \(step.files)") }
            width = step.files
        }
    }

    func testASlowServerIsNotGivenALongerQueueEveryFewSeconds() {
        // Thirty-two files already wait for each other here, so nothing
        // narrower than that shows the round trip.
        for (trip, rate, limit) in [(40, 50.0, 0.12), (40, 100, 0.05), (150, 20, 0.2), (150, 40, 0.05), (300, 15, 0.15)] {
            var window = candidate(total: 5000, trip: trip)
            let run = RollingServer(trip: { _ in Double(trip) / 1000 }, rate: { _ in rate },
                                    extra: { Double($0 * 7919 % 5) / 1000 }).run(&window, files: 5000)
            let settled = run.widths.filter { $0.at > 20 }.map(\.files)
            XCTAssertLessThanOrEqual(settled.max() ?? window.files, 48, "\(trip) ms, \(rate) files/s")
            let waits = run.waits.filter { $0.at > 20 }.map(\.seconds).sorted()
            XCTAssertLessThan(waits[waits.count * 95 / 100], limit, "\(trip) ms, \(rate) files/s")
        }
    }

    func testARunOfEmptyFilesStillNoticesLostCapacity() {
        let available = OSAllocatedUnfairLock(initialState: 512)
        var window = candidate(total: 25_000) { available.withLock { $0 } }
        _ = RollingServer(size: { $0 < 5000 ? 1024 : 0 }).run(&window, files: 5000)
        XCTAssertEqual(window.files, 512)
        available.withLock { $0 = 0 }
        _ = RollingServer(size: { _ in 0 }).run(&window, files: 2000)
        XCTAssertEqual(window.files, 100, "An empty file has no READ to time")
    }

    func testALongerRouteIsMeasuredAgain() {
        for trip in [0.13, 0.16, 0.25] {
            var window = candidate(total: 20_000, trip: 100)
            let run = RollingServer(trip: { $0 < 5 ? 0.1 : trip }).run(&window, files: 20_000)
            XCTAssertEqual(window.files, 512, "\(trip)")
            XCTAssertLessThan(run.seconds, 60, "\(trip)")
        }
    }

    func testLosingCapacityCutsTheWindowAtTheNextDecision() {
        for slots in [0, 192] {
            let available = OSAllocatedUnfairLock(initialState: 512)
            var window = candidate(total: 10_000) { available.withLock { $0 } }
            let run = RollingServer(rate: { now in
                if now > 6 { available.withLock { $0 = slots } }
                return 5000
            }).run(&window, files: 10_000)
            XCTAssertEqual(run.widths.last { $0.at < 6 }?.files, 512)
            XCTAssertEqual(run.widths.filter { $0.at > 8 }.map(\.files).max() ?? window.files, max(100, slots))
            XCTAssertEqual(window.files, max(100, slots))
        }
    }

    func testLargeFilesAheadOfSmallOnesAreNotAStall() {
        // Sixteen 64 KiB files fill the link for a second.
        var window = candidate(total: 400)
        let run = RollingServer(rate: { _ in 200 }, size: { $0 < 16 ? 65_536 : 1024 }).run(&window, files: 400)
        XCTAssertEqual(run.finished, 400)
        XCTAssertTrue(run.widths.isEmpty, "The window should never move")
        XCTAssertEqual(window.files, 100)
    }

    func testASmallFolderReturnsToItsStartingWidth() {
        var window = candidate(total: 511)
        let run = RollingServer(extra: { $0 < 100 ? 0.5 : 0 }).run(&window, files: 511)
        XCTAssertLessThan(run.widths.map(\.files).min() ?? 100, 100)
        XCTAssertEqual(window.files, 100)
    }

    func testLateAcknowledgementsDoNotNarrowTheRestOfALargeUpload() {
        for late in [100, 1] {
            var window = candidate(direction: .upload)
            // One reply 60 ms late, or one in a hundred 200 ms late.
            let run = RollingServer(upload: true, extra: { late == 1 ? ($0 == 30 ? 0.06 : 0) : ($0 % late == 30 ? 0.2 : 0) })
                .run(&window, files: 10_000)
            XCTAssertEqual(window.files, 128)
            XCTAssertLessThan(run.seconds, 105, "Thirty-two files at a time would need 375 s")
        }
    }

    func testUploadsNeverPassTheJournalsRecoveryLimit() {
        // The files in flight and those awaiting the next completion commit.
        XCTAssertLessThanOrEqual(FolderFileWindow.maximum + FolderTransferWorker.completionBatch - 1,
                                 FolderSFTPService.maximumReviewMembers)
        for trip in [20, 40, 100, 150, 300] {
            var window = candidate(direction: .upload, trip: trip)
            let run = RollingServer(upload: true, trip: { _ in Double(trip) / 1000 }).run(&window, files: 5000)
            XCTAssertEqual(window.files, 128, "\(trip) ms")
            XCTAssertEqual(run.widths.map(\.files).max(), 128, "\(trip) ms")
            XCTAssertLessThanOrEqual(run.widths.map(\.busiest).max() ?? 0, 128, "\(trip) ms")
        }
        var unavailable = candidate(direction: .upload) { 0 }
        _ = RollingServer(upload: true).run(&unavailable, files: 5000)
        XCTAssertEqual(unavailable.files, 100)
    }

    func testSlowPublicationDoesNotNarrowAnUpload() {
        // Files that start together publish together, so the HARDLINKs hold up
        // each other and no WRITE. A narrower window would only be slower.
        for server in [RollingServer(upload: true, publication: 0.02), RollingServer(upload: true, publicationDelay: 0.5)] {
            var window = candidate(direction: .upload), narrow = FolderFileWindow(fixed: (32, 1 << 20))
            let run = server.run(&window, files: 5000)
            XCTAssertEqual(window.files, 128)
            XCTAssertLessThan(run.seconds, server.run(&narrow, files: 5000).seconds * 0.7)
        }
    }

    func testVerySlowPublicationStaysClearOfTheIdleLimit() {
        // At 128 files, half a second for each HARDLINK would take 64 s.
        for (first, publication) in [(153, 0.5), (700, 0.5), (700, 0.25), (153, 0.1)] {
            let activity = FolderFileWindow.Activity()
            activity.enter()
            var window = FolderFileWindow(activity: activity, capacity: { 512 })
            window.discovered(files: 2000)
            window.configure(.init(lookup: .milliseconds(150), followUp: .milliseconds(first)), direction: .upload)
            let run = RollingServer(upload: true, publication: publication).run(&window, files: 2000)
            let slowest = run.publications.filter { $0.at > 120 }.map(\.seconds).max() ?? 0
            XCTAssertLessThan(slowest, 35, "\(first) ms, \(publication) s")
            XCTAssertLessThan(run.publications.map(\.seconds).max() ?? 0, 55, "\(first) ms, \(publication) s")
            XCTAssertLessThan(run.seconds, 2000 * publication * 1.35, "The server is still kept busy")
        }
        // A larger file is slow because of its bytes.
        let now = ContinuousClock.now, large = UUID(), size: UInt64 = 1 << 20
        var window = candidate(direction: .upload)
        burst(&window, at: now)
        window.observe(.init(totalBytes: size), id: large, size: size, at: now)
        window.observe(.init(receivedBytes: 65_536, totalBytes: size), id: large, size: size, at: now + .seconds(1))
        window.observe(.init(receivedBytes: size, totalBytes: size, isComplete: true), id: large, size: size, at: now + .seconds(20))
        burst(&window, at: now + .seconds(21))
        XCTAssertEqual(window.files, 128)
    }

    func testAnUploadMeasuresALongerRouteAgain() {
        for trip in [0.13, 0.16, 0.25] {
            var window = candidate(direction: .upload, trip: 100)
            let run = RollingServer(upload: true, trip: { $0 < 5 ? 0.1 : trip }).run(&window, files: 10_000)
            XCTAssertEqual(window.files, 128, "\(trip)")
            XCTAssertLessThan(run.seconds, 10_000 * 8 * trip / 128 * 1.25, "\(trip)")
        }
    }

    func testAnUploadThatFitsAtItsFirstWidthNeverFailsForGrowing() {
        for (trip, first) in [(20, 32), (40, 64), (150, 100)] {
            for handles in [64, 100, 110] where handles >= first {
                var window = candidate(total: 5000, direction: .upload, trip: trip)
                var server = RollingServer(upload: true, trip: { _ in Double(trip) / 1000 })
                server.handles = handles
                let run = server.run(&window, files: 5000)
                XCTAssertGreaterThan(run.refused, 0, "\(trip) ms, \(handles) handles")
                XCTAssertEqual(run.failed, 0, "\(trip) ms, \(handles) handles")
                XCTAssertEqual(run.finished, 5000, "\(trip) ms, \(handles) handles")
                XCTAssertEqual(window.files, first, "\(trip) ms, \(handles) handles")
                XCTAssertLessThan(run.seconds, 5000.0 / Double(first) * 8 * Double(trip) / 1000 * 1.05, "\(trip) ms, \(handles) handles")
            }
        }
        // Even the first width may be too much for a server. It may also
        // refuse one name for good, which says nothing about its handles.
        for handles in [16, 64] {
            for denied: Set in [[], [10]] {
                var window = candidate(total: 5000, direction: .upload)
                var server = RollingServer(upload: true)
                server.handles = handles
                server.denied = denied
                let run = server.run(&window, files: 5000)
                XCTAssertEqual(run.refused, 100 - handles + denied.count)
                XCTAssertEqual(run.failed, denied.count)
                XCTAssertEqual(window.files, min(32, handles))
            }
        }
    }

    func testARefusalWhileFewFilesAreOpenLeavesTheOrdinaryWindow() {
        // The byte budget holds two or five of the larger files.
        for (large, size) in [(100..<200, UInt64(400 << 10)), (61..<400, 200 << 10)] {
            for lasting in [true, false] {
                let label = "\(size) bytes, \(lasting ? "always" : "once")"
                var server = RollingServer(upload: true, size: { large.contains($0) ? size : 1024 })
                var ordinary = FolderFileWindow(fixed: (32, 1 << 20))
                let usual = server.run(&ordinary, files: 2000)
                if lasting { server.denied = [150] } else { server.deniedOnce = [150] }
                var window = candidate(total: 2000, direction: .upload)
                let run = server.run(&window, files: 2000)
                XCTAssertEqual(run.retried, 1, label)
                XCTAssertEqual(run.failed, lasting ? 1 : 0, label)
                XCTAssertEqual(window.files, 32, label)
                XCTAssertLessThan(run.seconds, usual.seconds * 1.05, label)
            }
        }
    }

    func testAnUploadRefusedForAnotherReasonIsTriedTwiceAndLeavesTheOrdinaryWindow() {
        for denied: Set in [[10], [2000], [2000, 2050, 3000]] {
            var window = candidate(total: 5000, direction: .upload)
            var server = RollingServer(upload: true)
            server.denied = denied
            let run = server.run(&window, files: 5000)
            XCTAssertLessThanOrEqual(run.refused, 2 * denied.count)
            XCTAssertGreaterThanOrEqual(run.retried, 1)
            XCTAssertEqual(run.failed, denied.count)
            XCTAssertEqual(run.finished, 5000 - denied.count)
            XCTAssertEqual(window.files, 32)
        }
        // Thirty-two files are never too many, so the refusal is final.
        var narrow = candidate(total: 500, direction: .upload, trip: 5)
        var server = RollingServer(upload: true, trip: { _ in 0.005 })
        server.denied = [10]
        let run = server.run(&narrow, files: 500)
        XCTAssertEqual(run.refused, 1)
        XCTAssertEqual(run.failed, 1)
        XCTAssertEqual(narrow.files, 32)
    }

    func testTheDelayOfATooWideUploadDoesNotNarrowTheNextWindow() {
        let now = ContinuousClock.now, late = DownloadProgress(receivedBytes: 1024, totalBytes: 1024)
        var window = candidate(direction: .upload)
        for i in 0..<2 { burst(&window, at: now + .seconds(i)) }
        XCTAssertEqual(window.files, 128)
        for expected in [100, 32] {
            let id = UUID()
            window.observe(.init(totalBytes: 1024), id: id, size: 1024, at: now + .seconds(3))
            if expected == 100 { XCTAssertTrue(window.deferOpen(UUID(), retried: false)) }
            window.observe(late, id: id, size: 1024, at: now + .seconds(4))
            window.finish(id, size: 1024, resume: false)
            if expected == 100 { window.drained() }
            XCTAssertEqual(window.files, expected, "From here on, one late reply counts as it did before")
        }
    }

    func testAFailedFileLeavesTheWindowAlone() {
        var window = candidate()
        burst(&window, at: .now)
        let earned = window.files
        XCTAssertGreaterThan(earned, 100)
        let failed = UUID()
        window.observe(.init(totalBytes: 1024), id: failed, size: 1024, at: .now + .seconds(2))
        window.finish(failed, size: 1024, resume: false)
        window.fileFailed(lasting: false)
        XCTAssertEqual(window.files, earned)
        window.holdRefills(true)
        XCTAssertFalse(window.admit(size: 1024, resume: false, active: 32, reserved: 32 * 1024))
        XCTAssertTrue(window.admit(size: 1024, resume: false, active: 31, reserved: 31 * 1024))
        window.holdRefills(false)
        XCTAssertTrue(window.admit(size: 1024, resume: false, active: earned - 1, reserved: 0))
        window.fileFailed(lasting: true)
        XCTAssertEqual(window.files, 32)
        XCTAssertFalse(window.adaptive)
        var upload = candidate(direction: .upload)
        upload.fileFailed(lasting: false)
        XCTAssertEqual(upload.files, 32, "Uploads keep the narrow window")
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
        try run(job, source: source, on: server, using: manager)
        return (manager, job)
    }

    private func run(_ job: FolderTransfer, source: URL? = nil, on server: WindowServer, using manager: FolderTransferManager,
                     review: FolderUploadReview? = nil) throws {
        try FolderTransferWorker.$sampling.withValue(server.timeline?.sampling) {
            try manager.start(job, source: source, service: server, review: review)
        }
        addTeardownBlock { @MainActor in
            if let active = manager.activeID { manager.cancel(active) }
            await server.releaseAll()
            try await waitUntil { manager.activeID == nil }
        }
    }

    private func savedDownload(files: Int, listed: Bool) throws -> (FolderTransfer, FolderLocal, FolderLedger, root: FolderMember) {
        let key = try NIOSSHPublicKey(openSSHPublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl")
        let profile = ConnectionProfile(name: "Folder", host: "folder.invalid", username: "user",
                                        identityID: UUID(), startingDirectory: "/srv")
        let job = FolderTransfer(profile: profile, name: "Bundle", remotePath: "/srv/Bundle", direction: .download,
                                 state: .paused, files: files, discoveryComplete: listed, prepared: true,
                                 trusted: ServerHostKeys(destination: try HostKeyDetails(publicKey: key)))
        let local = FolderLocal(root: try temporaryFolder(), job: job)
        try local.create()
        let ledger = try FolderLedger(directory: local.ledger, create: true)
        var root = FolderMember(path: "", kind: .directory)
        try ledger.apply(inserting: [root])
        root.versionSize = try local.stageDirectory(root)
        root.state = .started
        try ledger.apply(replacing: [root])
        try local.publishDirectory(root, parent: local.downloadParent(of: root, in: ledger))
        return (job, local, ledger, root)
    }

    // Stop after sealing the root. A previous attempt may have charged the
    // whole file page already, but the new worker has no root RTT sample.
    private func restoredSizes(_ queue: SizeProbeQueue, count: Int = 33, budget: UInt64 = 33,
                               children: Int = 0, readWidth: Int? = nil, timed: Bool = false,
                               drive: (@MainActor (WindowServer) async throws -> Void)? = nil) async throws
        -> (FolderTransfer, SizeProbeQueue, FolderLocal) {
        let (saved, local, ledger, root) = try savedDownload(files: count, listed: children == 0)
        var job = saved
        let members = (0..<count).map { FolderMember(path: "file-\($0)", kind: .file) }
        let folders = (0..<children).map { FolderMember(path: "child-\($0)", kind: .directory) }
        try ledger.discover(members + folders, in: root, pass: UUID(), finishing: true)
        if queue.charged {
            var started = members
            for index in started.indices {
                started[index].state = .started
                started[index].size = 1
                started[index].versionSize = 1
            }
            try ledger.apply(replacing: started)
            job.totalBytes = UInt64(count)
            job.reservation = job.totalBytes
        }
        try ledger.close()

        let server = WindowServer(count: count, bytes: 1, sizeQueue: queue, timesRequests: timed)
        if readWidth == nil, drive == nil { await server.releaseAll() }
        let worker = FolderTransferWorker(job: job, locations: local, service: server, budget: budget,
                                          available: { _ in .max }) { row, durable in
            if durable { await server.recordReservation(row.reservation) }
        }
        let task = Task { await worker.run(source: nil) }
        if readWidth != nil || drive != nil {
            do {
                if let readWidth {
                    try await waitUntil("checked OPENs before the first payload") {
                        await server.held >= readWidth
                    }
                }
                try await drive?(server)
            } catch {
                task.cancel()
                await server.releaseAll()
                _ = await task.value
                throw error
            }
            await server.releaseAll()
        }
        let outcome = await task.value
        XCTAssertFalse(outcome.journalFailed)
        let calls = await server.attempts, opens = await server.rootOpens
        XCTAssertEqual(opens, 0)
        XCTAssertEqual(calls.count, outcome.job.completedFiles + queue.denied)
        XCTAssertTrue(calls.values.allSatisfy { $0 == 1 })
        if let readWidth {
            let peak = await server.peak
            XCTAssertEqual(peak, readWidth)
        }
        let measured = await server.sizeQueue
        return (outcome.job, try XCTUnwrap(measured), local)
    }

    func testRestoredSizeChecksShareTheForegroundDeadlineWithFourUnfinishedWalks() async throws {
        let (result, queue, local) = try await restoredSizes(.init(milliseconds: 200, serial: true), children: 4)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertTrue(result.discoveryComplete)
        XCTAssertEqual(result.completedFiles, 33)
        XCTAssertEqual(result.reservation, 33)
        XCTAssertEqual(queue.paths.count, 33)
        XCTAssertEqual(queue.walks.sorted(), (0..<4).map { "/srv/Bundle/child-\($0)" })
        XCTAssertLessThan(queue.slowestWalk, .seconds(15))
        let ledger = try FolderLedger(directory: local.ledger, create: false)
        defer { try? ledger.close() }
        XCTAssertEqual(try ledger.totals().completedDirectories, 5)
        XCTAssertEqual(try ledger.totals().completedFiles, 33)
    }

    func testSerialSizeChecksAndAlreadyChargedRetryReachTheFirstByteBeforeIdleExpiry() async throws {
        for charged in [false, true] {
            let (result, queue, _) = try await restoredSizes(.init(milliseconds: 600, serial: true, charged: charged),
                                                            readWidth: 4)
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            XCTAssertEqual(result.completedFiles, 33)
            XCTAssertEqual(result.bytes, 33)
            XCTAssertEqual(queue.paths.count, charged ? 0 : 33)
            XCTAssertLessThan(queue.slowestOpen, .seconds(60))
        }
    }

    func testAlreadyChargedRetryStillFillsTheOrdinaryReadWindowAt150ms() async throws {
        let (result, queue, _) = try await restoredSizes(.init(milliseconds: 150, serial: false, charged: true),
                                                        readWidth: 32)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.completedFiles, 33)
        XCTAssertTrue(queue.paths.isEmpty)
    }

    func testColdLoginDoesNotKeepARestoredReadWindowNarrow() async throws {
        for (cost, serial, width) in [(150, false, 32), (600, true, 4)] {
            let (result, queue, _) = try await restoredSizes(.init(milliseconds: cost, serial: serial, setup: 1800, charged: true),
                                                            readWidth: width)
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            XCTAssertEqual(result.completedFiles, 33)
            XCTAssertLessThan(queue.slowestOpen, .seconds(60))
        }
    }

    func testWarmReadsNeverOverlapWhenTwoWouldExpireInSeries() async throws {
        let (result, queue, _) = try await restoredSizes(.init(milliseconds: 5100, serial: true, setup: 1800, charged: true),
                                                        readWidth: 1)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.completedFiles, 33)
        XCTAssertLessThan(queue.slowestOpen, .seconds(60))
    }

    func testLeadingRefusalsNeitherSerialiseARetryNorHoldBackDiscovery() async throws {
        let (result, queue, _) = try await restoredSizes(.init(milliseconds: 150, serial: false, charged: true, denied: 64),
                                                        count: 66, budget: 66, children: 1) { server in
            try await waitUntil("the qualifying OPEN") { await server.held == 1 }
            await server.releaseHeld()
            try await waitUntil("overlapping OPENs after one refusal") { await server.held >= 8 }
            // Every one of these replies is still held, so most of the
            // refusals are yet to come when the saved folder is listed.
            try await waitUntil("the unvisited folder") { await server.sizeQueue?.walks.count == 1 }
        }
        XCTAssertEqual(result.state, .failed)
        XCTAssertTrue(result.discoveryComplete)
        XCTAssertEqual(result.failed, 64)
        XCTAssertEqual(result.completedFiles, 2)
        XCTAssertEqual(queue.walks, ["/srv/Bundle/child-0"])
    }

    func testLeadingRefusalsStillRespectTheSerialReadBudget() async throws {
        let (result, queue, _) = try await restoredSizes(.init(milliseconds: 600, serial: true, charged: true, denied: 20),
                                                        count: 40, budget: 40) { server in
            try await waitUntil("every file in turn") {
                await server.releaseHeld()
                return await server.attempts.count == 40
            }
            let peak = await server.peak
            XCTAssertLessThanOrEqual(peak, 4)
        }
        XCTAssertEqual(result.failed, 20)
        XCTAssertEqual(result.completedFiles, 20)
        XCTAssertLessThan(queue.slowestOpen, .seconds(60))
    }

    /// A refusal can come back at once from a server that takes seconds to open a file.
    func testAQuickRefusalDoesNotStandInForTimingASlowOpen() async throws {
        for denied in [1, 7] {
            let (result, queue, _) = try await restoredSizes(.init(milliseconds: 5, serial: true, charged: true, denied: denied,
                                                                   recall: 2000), count: 60, budget: 60) { server in
                try await waitUntil("every file in turn") {
                    await server.releaseHeld()
                    return await server.attempts.count == 60
                }
            }
            XCTAssertEqual(result.failed, denied, result.message ?? "")
            XCTAssertEqual(result.completedFiles, 60 - denied)
            XCTAssertLessThan(queue.slowestOpen, .seconds(60))
        }
    }

    /// No other handle was open, so this is not the server running out of them.
    func testAGenericRefusalOfTheOnlyOpenFileLeavesTheRetryWide() async throws {
        let (result, _, _) = try await restoredSizes(.init(milliseconds: 150, serial: false, charged: true, denied: 1, generic: true),
                                                    count: 100, budget: 100) { server in
            try await waitUntil("the qualifying OPEN") { await server.held == 1 }
            await server.releaseHeld()
            try await waitUntil("the ordinary window") {
                if await server.held < 32 { await server.releaseHeld() }
                return await server.peak >= 32
            }
        }
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.completedFiles, 99)
    }

    /// A download with dates, stopped with `done` files saved and the next `started` interrupted.
    private struct Stop {
        var left = 1400, done = 0, started = 128, listed = true, capacity = 192, widest = 192
    }

    func testARestoredDownloadEarnsItsWindowFromItsFirstFile() async throws {
        for stop in [Stop(), Stop(listed: false), Stop(started: 0), Stop(capacity: 0, widest: 100),
                     Stop(left: 511, done: 400, started: 32, widest: 100),
                     Stop(left: 511, done: 400, started: 32, listed: false, widest: 100)] {
            try await checkRestoredDownload(stop)
        }
    }

    private func checkRestoredDownload(_ stop: Stop) async throws {
        let count = stop.done + stop.left, bytes = 1024, date = Date(timeIntervalSince1970: 1_700_000_000)
        let (saved, local, ledger, root) = try savedDownload(files: count, listed: stop.listed)
        var job = saved
        var members = (0..<count).map { FolderMember(path: "file-\($0)", kind: .file, size: UInt64(bytes), modifiedAt: date) }
        try ledger.discover(members, in: root, pass: UUID(), finishing: stop.listed)
        for index in 0..<(stop.done + stop.started) {
            members[index].state = .started
            members[index].versionSize = UInt64(bytes)
            members[index].versionDate = date
        }
        try ledger.apply(replacing: Array(members.prefix(stop.done + stop.started)))
        for index in 0..<stop.done {
            members[index].state = .complete
            members[index].bytes = UInt64(bytes)
            try WindowServer.payload(index, count: bytes).write(to: local.file(members[index]))
        }
        try ledger.apply(replacing: Array(members.prefix(stop.done)))
        try ledger.close()
        job.completedFiles = stop.done
        job.bytes = UInt64(stop.done * bytes)
        job.totalBytes = UInt64(count * bytes)
        job.reservation = job.totalBytes

        // At 150 ms the first GET measures exactly thirty-two files.
        let timeline = WindowTimeline(capacity: stop.capacity)
        let server = WindowServer(count: count, bytes: bytes, handles: 192, timeline: timeline,
                                  sizeQueue: .init(milliseconds: 150, serial: false, charged: true), date: date)
        await server.holdFirstOpen()
        let worker = FolderTransferWorker.$sampling.withValue(timeline.sampling) {
            FolderTransferWorker(job: job, locations: local, service: server, budget: job.totalBytes,
                                 available: { _ in .max }) { row, durable in
                if durable { await server.recordReservation(row.reservation) }
            }
        }
        let task = Task { await worker.run(source: nil) }
        do {
            try await waitUntil("the first OPEN") { await server.firstOpenHeld }
            try await Task.sleep(for: .milliseconds(20))
            let alone = await server.attempts.count
            XCTAssertEqual(alone, 1, "\(stop)")
            await server.releaseFirstOpen()
            try await releaseWaves(server, "every file in turn. \(stop)") {
                let peak = await server.peak, started = await server.attempts.count, open = await server.open
                // Files that a Retry may resume stay within the ordinary window.
                if started <= stop.started { XCTAssertLessThanOrEqual(peak, 32, "\(stop)") }
                return started == stop.left && open == 0
            }
        } catch {
            task.cancel()
            await server.releaseAll()
            let message = await task.value.job.message
            XCTFail("\(stop): \(message ?? "")")
            throw error
        }
        let outcome = await task.value, peak = await server.peak, attempts = await server.attempts, resumed = await server.resumed
        XCTAssertEqual(outcome.job.state, .completed, outcome.job.message ?? "")
        XCTAssertEqual(outcome.job.completedFiles, count)
        XCTAssertEqual(peak, stop.widest, "\(stop)")
        XCTAssertEqual(attempts.count, stop.left)
        XCTAssertTrue(attempts.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(resumed, stop.started)
        let listings = await server.rootOpens
        XCTAssertEqual(listings, stop.listed ? 0 : 1)
    }

    /// The first file's own replies now decide the width, so check the slow servers with them too.
    func testATimedFirstFileStillRespectsTheSerialReadBudget() async throws {
        for (cost, setup, width) in [(100, 0, 32), (600, 0, 4), (600, 1800, 4), (5100, 1800, 1)] {
            let (result, queue, _) = try await restoredSizes(.init(milliseconds: cost, serial: true, setup: setup, charged: true),
                                                            readWidth: width, timed: true)
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            XCTAssertEqual(result.completedFiles, 33)
            XCTAssertLessThan(queue.slowestOpen, .seconds(60))
        }
    }

    /// The first GET just earns thirty-two files, and its two halves look like a steady route.
    func testASlowOpenThatEarnsTheOrdinaryWindowStartsNoWider() async throws {
        let (result, queue, _) = try await restoredSizes(.init(milliseconds: 89, serial: true, charged: true, recall: 89),
                                                        count: 129, budget: 129, timed: true) { server in
            try await waitUntil("the ordinary window") { await server.held >= 32 }
            // A wider start would fill within this time.
            try await Task.sleep(for: .milliseconds(50))
            let held = await server.held
            XCTAssertEqual(held, 32)
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.completedFiles, 129)
        XCTAssertLessThan(queue.slowestOpen, .seconds(60))
    }

    func testARefusedFirstFileLeavesARestoredDownloadAtTheOrdinaryWindow() async throws {
        let (result, _, _) = try await restoredSizes(.init(milliseconds: 150, serial: false, charged: true, denied: 1),
                                                    count: 200, budget: 200, timed: true) { server in
            try await waitUntil("every file in turn") {
                await server.releaseHeld()
                return await server.attempts.count == 200
            }
            let peak = await server.peak
            XCTAssertLessThanOrEqual(peak, 32)
        }
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.completedFiles, 199)
    }

    func testRestoredMissingSizesFitTheSerialDeadlineBeforeChargingThePage() async throws {
        for cost in [200, 600] {
            let (result, queue, local) = try await restoredSizes(.init(milliseconds: cost, serial: true))
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            XCTAssertEqual(result.completedFiles, 33)
            XCTAssertEqual(result.bytes, 33)
            XCTAssertEqual(result.reservation, 33)
            XCTAssertEqual(queue.paths.sorted(), (0..<33).map { "/srv/Bundle/file-\($0)" }.sorted())
            XCTAssertEqual(queue.waves.first, 1)
            XCTAssertGreaterThan(queue.waves.max() ?? 0, 1)
            XCTAssertLessThanOrEqual(queue.slowest, .seconds(10))
            guard result.state == .completed else { continue }
            for index in 0..<33 {
                XCTAssertEqual(try Data(contentsOf: local.payload.appendingPathComponent("file-\(index)")), Data([UInt8(index)]))
            }
        }
    }

    func testParallelSizeChecksKeepThirtyTwoSlotsAfterColdSetup() async throws {
        for setup in [0, 1800] {
            let (result, queue, _) = try await restoredSizes(.init(milliseconds: 150, serial: false, setup: setup),
                                                            count: 67, budget: 67)
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            XCTAssertEqual(queue.waves.first, 1)
            XCTAssertEqual(queue.waves.max(), 32)
            XCTAssertEqual(queue.paths.count, 67)
            if setup == 0 { XCTAssertEqual(queue.waves, [1, 32, 32, 2]) }
        }
    }

    func testSizeAdmissionCannotExtendOneDeadlineOrSpendBeyondThePageBudget() async throws {
        for timeout in [true, false] {
            let cost = timeout ? 5100 : 200
            let (result, queue, local) = try await restoredSizes(.init(milliseconds: cost, serial: true), budget: 32)
            XCTAssertEqual(result.state, .failed)
            XCTAssertEqual(result.completedFiles, 0)
            XCTAssertEqual(queue.paths.count, timeout ? 1 : 33)
            XCTAssertEqual(result.message, timeout ? RemoteFileError.timedOut.localizedDescription
                                                   : FolderTransferFailure.space.localizedDescription)
            let ledger = try FolderLedger(directory: local.ledger, create: false)
            defer { try? ledger.close() }
            XCTAssertEqual(try ledger.totals().listedBytes, 0)
            XCTAssertNil(try XCTUnwrap(ledger.member(path: "file-0")).size)
        }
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
            try await waitUntil("last root page held") {
                let held = await server.held, paused = await server.rootPaused
                return paused && held == 100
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

    func testPartiallyDeliveredRootFailureKeepsTheWindowWithoutRepeatingTheListing() async throws {
        let timeline = WindowTimeline()
        let server = WindowServer(count: 512, bytes: 1024, handles: 192, timeline: timeline, listingFailure: .permissionDenied)
        let (manager, _) = try start(server)
        try await waitUntil("first wave under a failed listing") { await server.held == 100 }
        await server.releaseHeld()
        try await waitUntil("the next wave uses the earned width") { await server.held == 192 }
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let opens = await server.rootOpens, peak = await server.peak
        XCTAssertEqual(opens, 1)
        XCTAssertEqual(peak, 192)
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
            if fault == .descriptors {
                try await waitUntil("one failed GET returned") { await server.open == 191 }
                try await waitUntil("EMFILE cancelled the other GETs") { timeline.cancelled }
            } else {
                // One bad file leaves the width alone, so another takes its place.
                try await waitUntil("the next file in place of the failed one") {
                    let held = await server.held, attempts = await server.attempts
                    return held == 192 && attempts.count == 293
                }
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

    func testAFailedCheckHoldsWideRefillsOnlyUntilItsFileSettles() async throws {
        let timeline = WindowTimeline()
        let server = WindowServer(count: 512, bytes: 1024, handles: 192, timeline: timeline)
        let (manager, _) = try start(server)
        try await waitUntil("first wave") { await server.held == 100 }
        await server.releaseFault(.failedCheck)
        try await waitUntil("a failed check with a reply outstanding") { server.downloadCheckFailed }
        await server.releaseHeld()
        try await waitUntil("ordinary refills beside the failed file") { await server.held == 31 }
        let during = await server.attempts
        XCTAssertEqual(during.count, 100 + 31)
        await server.releaseCheck()
        try await waitUntil("the earned window once that file has settled") { await server.held == 192 }
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.failed, 1)
        XCTAssertEqual(manager.items.first?.completedFiles, 511)
    }

    func testAnUnreadableSubfolderDoesNotStopGrowth() async throws {
        let timeline = WindowTimeline()
        let server = WindowServer(count: 512, bytes: 1024, handles: 192, timeline: timeline, child: true, denyChild: true)
        let (manager, _) = try start(server)
        try await waitUntil("last root page held") {
            let held = await server.held, paused = await server.rootPaused
            return paused && held == 100
        }
        await server.releaseRoot()
        try await waitUntil("the denied OPENDIR") { await server.childOpens == [100] }
        await server.releaseHeld()
        try await waitUntil("wider work after the denial") { await server.held == 192 }
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let refusals = await server.refusals
        XCTAssertEqual(refusals, 0)
        XCTAssertEqual(manager.items.first?.failed, 1)
        XCTAssertEqual(manager.items.first?.completedFiles, 512)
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

    private func uploadSource(_ count: Int) throws -> URL {
        let source = try temporaryFolder()
        for index in 0..<count {
            try WindowServer.payload(index, count: 1024).write(to: source.appendingPathComponent("file-\(index)"))
        }
        return source
    }

    /// Pause an upload with `done` files published and its next hundred waiting to send their OPEN, or for the
    /// reply to their WRITE. Only the second leaves files in doubt.
    private func pausedUpload(_ count: Int, done: Int = 0, inDoubt: Bool = false, directory: URL? = nil)
        async throws -> (FolderTransferManager, FolderTransfer, WindowServer.Folder) {
        let server = WindowServer(count: count, bytes: 1024)
        if !inDoubt { await server.holdOpens() }
        let (manager, _) = try start(server, direction: .upload, source: uploadSource(count), directory: directory)
        try await waitUntil("the starting width") { await server.held == 100 }
        if done > 0 {
            await server.releaseHeld(done)
            try await waitUntil("the files after them") {
                let held = await server.held, published = await server.published.count
                return held == 100 && published == done
            }
        }
        manager.pause(try XCTUnwrap(manager.activeID))
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let job = try XCTUnwrap(manager.items.first), folder = await server.folder
        XCTAssertEqual(job.state, .paused)
        XCTAssertEqual(job.completedFiles, done)
        XCTAssertEqual(job.awaitingConfirmation, inDoubt ? 100 : 0)
        return (manager, job, folder)
    }

    /// Take a retried upload past the ordinary window to the first width above sixty-four files.
    private func climb(_ server: WindowServer, _ timeline: WindowTimeline) async throws {
        for (width, late) in [(32, false), (32, true), (32, false), (64, true), (64, false)] {
            try await waitUntil("\(width) uploads") { await server.held >= width }
            // Files opened within three round trips of a decision do not count.
            if late { for _ in 0..<3 { timeline.advance() } }
            await server.releaseHeld()
        }
    }

    /// Release the held files each time no more join them, until `done`.
    private func releaseWaves(_ server: WindowServer, _ what: String, until done: () async throws -> Bool) async throws {
        var last = 0, still = 0
        try await waitUntil(what) {
            if try await done() { return true }
            let held = await server.held
            still = held > 0 && held == last ? still + 1 : 0
            last = held
            if still == 2 {
                await server.releaseHeld()
                last = 0
            }
            return false
        }
    }

    /// Publish a hundred files, then hold the first hundred that can widen the window.
    private func readyToWiden(_ server: WindowServer, _ timeline: WindowTimeline) async throws {
        try await waitUntil("the starting width") { await server.held == 100 }
        await server.releaseHeld()
        try await waitUntil("the files after the first publications") { await server.held >= 100 }
        // Files opened within three round trips of a decision do not count.
        for _ in 0..<3 { timeline.advance() }
        await server.releaseHeld()
        try await waitUntil("a hundred uploads") { await server.held >= 100 }
    }

    func testALargeUploadStopsAtTheJournalsRecoveryLimit() async throws {
        for restored in [false, true] {
            try await checkWidestUpload(restored: restored)
        }
    }

    private func checkWidestUpload(restored: Bool) async throws {
        let timeline = WindowTimeline(), count = 640, directory = temporaryURL()
        let server: WindowServer, manager: FolderTransferManager, job: FolderTransfer
        if restored {
            let folder: WindowServer.Folder
            (manager, job, folder) = try await pausedUpload(count, directory: directory)
            server = WindowServer(count: count, bytes: 1024, handles: FolderFileWindow.maximum, timeline: timeline, holding: folder)
            try run(job, on: server, using: manager)
            try await climb(server, timeline)
        } else {
            server = WindowServer(count: count, bytes: 1024, handles: FolderFileWindow.maximum, timeline: timeline)
            (manager, job) = try start(server, direction: .upload, source: uploadSource(count), directory: directory)
            try await readyToWiden(server, timeline)
            await server.releaseHeld()
        }
        try await waitUntil("the widest upload") { await server.held >= FolderFileWindow.maximum }
        await server.releaseHeld()
        try await waitUntil("the widest upload again") { await server.held >= FolderFileWindow.maximum }
        // The first completion commits alone, so a multiple of the batch
        // leaves one file fewer than a batch waiting for its commit.
        let batch = FolderTransferWorker.completionBatch, before = await server.published.count
        let extra = (batch - before % batch) % batch
        await server.releaseHeld(extra)
        try await waitUntil("the refill") {
            let held = await server.held, published = await server.published.count
            return held == FolderFileWindow.maximum && published == before + extra
        }
        // What a crash would leave now.
        let snapshot = temporaryURL()
        try FileManager.default.copyItem(at: FolderLocal(root: directory, job: job).ledger, to: snapshot)
        let ledger = try FolderLedger(directory: snapshot, create: false)
        XCTAssertEqual(try ledger.unresolvedPublications().count, FolderFileWindow.maximum + batch - 1)
        try ledger.close()
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let most = await server.mostHeld, attempts = await server.attempts
        XCTAssertEqual(most, FolderFileWindow.maximum)
        XCTAssertEqual(manager.items.first?.state, .completed, manager.items.first?.message ?? "")
        XCTAssertEqual(manager.items.first?.completedFiles, count)
        XCTAssertEqual(attempts.count, count)
        XCTAssertTrue(attempts.values.allSatisfy { $0 == 1 })
        // The whole first page had started, and none of it holds the rest back.
        let resumed = await server.resumed
        XCTAssertEqual(resumed, restored ? 128 : 0)
    }

    /// Some servers open the first files at once and later ones slowly, which no window can foresee.
    func testEveryRetryAfterATimeoutKeepsTheOrdinaryWindow() async throws {
        let directory = temporaryURL(), first = WindowServer(count: 900, bytes: 1024, timeline: WindowTimeline())
        let (manager, _) = try start(first, directory: directory)
        // Each attempt but the last ends in its fault.
        for (attempt, fault, width) in [(0, WindowServer.Fault.connectionEnded, 100), (1, .timedOut, 64),
                                        (2, .connectionEnded, 32), (3, nil, 32)] {
            var server = first
            if attempt > 0 {
                server = WindowServer(count: 900, bytes: 1024, handles: 512, timeline: WindowTimeline())
                try run(XCTUnwrap(manager.items.first), on: server, using: manager)
            }
            if let fault {
                // By the second hundred files, a window that may widen has done so.
                try await releaseWaves(server, "the width before the fault in attempt \(attempt)") {
                    let held = await server.held, most = await server.mostHeld, sent = await server.attempts.count
                    return held > 0 && most >= width && sent >= (attempt == 0 ? 100 : 180)
                }
                await server.releaseFault(fault)
                try await waitUntil("the other files stopped") { server.timeline?.cancelled == true }
                await server.releaseAll()
            } else {
                try await releaseWaves(server, "every file in turn") { manager.activeID == nil }
            }
            try await waitUntil { manager.activeID == nil }
            let job = try XCTUnwrap(manager.items.first), most = await server.mostHeld
            if attempt != 1 { XCTAssertEqual(most, width, "attempt \(attempt)") }
            XCTAssertEqual(job.state, fault == nil ? .completed : .failed, job.message ?? "")
            XCTAssertEqual(job.timedOut, attempt == 0 ? nil : true, "attempt \(attempt)")
            let saved = try JSONDecoder().decode(FolderTransfer.self, from: JSONEncoder().encode(job))
            XCTAssertEqual(saved.timedOut, job.timedOut)
        }
        XCTAssertEqual(manager.items.first?.completedFiles, 900)
    }

    func testAListingThatTimesOutKeepsTheRetryNarrowToo() async throws {
        let server = WindowServer(count: 40, bytes: 1024, listingFailure: .timedOut)
        let (manager, _) = try start(server)
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertEqual(manager.items.first?.timedOut, true)
    }

    func testARestoredUploadWithoutATimedMarkerKeepsTheOrdinaryWindow() async throws {
        let (manager, job, folder) = try await pausedUpload(200)
        let server = WindowServer(count: 200, bytes: 1024, timeline: WindowTimeline(), holding: folder, timesRequests: false)
        try run(job, on: server, using: manager)
        try await waitUntil("every file in turn") {
            if await server.held >= min(32, 200 - server.published.count) { await server.releaseHeld() }
            return manager.activeID == nil
        }
        let most = await server.mostHeld
        XCTAssertEqual(most, 32)
        XCTAssertEqual(manager.items.first?.state, .completed, manager.items.first?.message ?? "")
    }

    func testARestoredUploadNeedsFiveHundredFilesLeftToPassAHundred() async throws {
        let (manager, job, folder) = try await pausedUpload(611, done: 100)
        let timeline = WindowTimeline()
        let server = WindowServer(count: 611, bytes: 1024, handles: FolderFileWindow.maximum, timeline: timeline, holding: folder)
        try run(job, on: server, using: manager)
        try await climb(server, timeline)
        try await releaseWaves(server, "every file in turn") { manager.activeID == nil }
        let most = await server.mostHeld, attempts = await server.attempts
        XCTAssertEqual(most, 100)
        XCTAssertEqual(attempts.count, 511)
        XCTAssertTrue(attempts.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(manager.items.first?.state, .completed, manager.items.first?.message ?? "")
        XCTAssertEqual(manager.items.first?.completedFiles, 611)
    }

    func testARecoveredUploadWidensOnlyAfterItsResultsAreSaved() async throws {
        let (manager, job, folder) = try await pausedUpload(300, inDoubt: true)
        let server = WindowServer(count: 300, bytes: 1024, timeline: WindowTimeline(), holding: folder)
        // A plain retry still sends nothing.
        try run(job, on: server, using: manager)
        try await waitUntil { manager.activeID == nil }
        let refused = await server.attempts
        XCTAssertTrue(refused.isEmpty)
        let review = try await manager.reviewUpload(job.id)
        XCTAssertEqual(review.entries.count, 100)
        try run(XCTUnwrap(manager.items.first), on: server, using: manager, review: review)
        try await waitUntil("the starting width") { await server.held == 32 }
        XCTAssertEqual(manager.items.first?.awaitingConfirmation, 0)
        let reviewed = await server.reconciled
        XCTAssertEqual(reviewed, 100)
        try await releaseWaves(server, "every file in turn") { manager.activeID == nil }
        let attempts = await server.attempts, most = await server.mostHeld
        XCTAssertGreaterThanOrEqual(most, 64)
        XCTAssertEqual(attempts.count, 300)
        XCTAssertTrue(attempts.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(manager.items.first?.state, .completed, manager.items.first?.message ?? "")
    }

    func testUploadsRefusedByAFullServerWaitForTheOthersAndAreTriedOnceMore() async throws {
        for (count, handles, restored) in [(128, 64, false), (640, 110, false), (400, 64, true), (640, 110, true)] {
            let timeline = WindowTimeline()
            let server: WindowServer, manager: FolderTransferManager
            if restored {
                let (paused, job, folder) = try await pausedUpload(count)
                manager = paused
                server = WindowServer(count: count, bytes: 1024, handles: handles, timeline: timeline, holding: folder)
                try run(job, on: server, using: manager)
            } else {
                server = WindowServer(count: count, bytes: 1024, handles: handles, timeline: timeline)
                manager = try start(server, direction: .upload, source: uploadSource(count)).0
            }
            if restored {
                try await climb(server, timeline)
            } else if handles > 100 {
                try await readyToWiden(server, timeline)
                await server.releaseHeld()
            }
            try await waitUntil("every refused file set aside, and one upload still held") {
                let held = await server.held, open = await server.open, refused = await server.refusals
                guard refused > 0, timeline.deferred == refused else { return false }
                if held > 1 { await server.releaseHeld(held - 1) }
                return held == 1 && open == 1
            }
            // The saved refusals are not failures while the files can still finish.
            XCTAssertEqual(manager.items.first?.failed, 0)
            try await checkNothingFailed(in: manager)
            let during = await server.attempts
            XCTAssertTrue(during.values.allSatisfy { $0 == 1 }, "No retry before the last upload is done")
            await server.releaseAll()
            try await waitUntil { manager.activeID == nil }
            let result = try XCTUnwrap(manager.items.first)
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            XCTAssertEqual(result.failed, 0)
            XCTAssertEqual(result.completedFiles, count)
            let attempts = await server.attempts, refused = await server.refusals
            let early = await server.overlappedRetry, published = await server.published
            XCTAssertFalse(early)
            XCTAssertEqual(attempts.count, count)
            XCTAssertTrue(attempts.values.allSatisfy { (1...2).contains($0) })
            XCTAssertEqual(attempts.values.filter { $0 == 2 }.count, refused)
            XCTAssertEqual(published.count, count)
        }
    }

    /// A refused file waiting for its second try is listed with the other unfinished ones.
    private func checkNothingFailed(in manager: FolderTransferManager) async throws {
        let job = try XCTUnwrap(manager.items.first)
        let failed = try await manager.results(job.id, in: .failed)
        XCTAssertTrue(failed.isLive)
        XCTAssertTrue(failed.rows.isEmpty)
        XCTAssertEqual(failed.counts.failed, 0)
        var rows = 0, cursor: Int64? = 0
        while let after = cursor {
            let page = try await manager.results(job.id, in: .notFinished, after: after)
            rows += page.rows.count
            cursor = page.next
            XCTAssertEqual(page.counts.notFinished + page.counts.completed, job.files)
            if cursor == nil { XCTAssertEqual(rows, page.counts.notFinished) }
        }
    }

    func testARefusedUploadIsNotCountedAsFailedBeforeItIsSetAside() async throws {
        let server = WindowServer(count: 100, bytes: 1024, handles: 64)
        await server.holdRefusals()
        let (manager, _) = try start(server, direction: .upload, source: uploadSource(100))
        try await waitUntil("every refusal saved, and none returned") {
            let held = await server.held, refused = await server.refusalsHeld
            return held == 64 && refused == 36
        }
        // The first completion is always reported.
        await server.releaseHeld(1)
        try await waitUntil { manager.items.first?.completedFiles == 1 }
        XCTAssertEqual(manager.items.first?.failed, 0)
        try await checkNothingFailed(in: manager)
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .completed, manager.items.first?.message ?? "")
        XCTAssertEqual(manager.items.first?.completedFiles, 100)
    }

    func testOnlyAGenericOpenRefusalOfAnUploadIsTriedAgainAndOnlyOnce() async throws {
        // A generic refusal can also be a full disk or a policy.
        let server = WindowServer(count: 100, bytes: 1024, refusing: [5: .failure, 6: .permissionDenied, 7: .noSuchFile])
        await server.releaseAll()
        let (manager, _) = try start(server, direction: .upload, source: uploadSource(100))
        try await waitUntil { manager.activeID == nil }
        let result = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.failed, 3)
        XCTAssertEqual(result.awaitingConfirmation, 0)
        XCTAssertEqual(result.completedFiles, 97)
        let attempts = await server.attempts, marker = await server.marker
        XCTAssertEqual(attempts.filter { $0.value != 1 }, [5: 2])
        XCTAssertNotNil(marker)

        // Thirty-two uploads are never too many, so nothing is tried again.
        let ordinary = WindowServer(count: 100, bytes: 1024, refusing: [5: .failure])
        ordinary.folderTiming.record(lookup: .milliseconds(2), followUp: .milliseconds(2))
        await ordinary.releaseAll()
        let (second, _) = try start(ordinary, direction: .upload, source: uploadSource(100))
        try await waitUntil { second.activeID == nil }
        XCTAssertEqual(second.items.first?.failed, 1)
        let once = await ordinary.attempts
        XCTAssertTrue(once.values.allSatisfy { $0 == 1 })
    }

    func testARefusedUploadThatLeftItsNameBehindIsNotWrittenAgain() async throws {
        let server = WindowServer(count: 100, bytes: 1024, handles: 64, leavesNames: true)
        let (manager, _) = try start(server, direction: .upload, source: uploadSource(100))
        try await waitUntil { await server.refusals == 36 }
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let result = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.failed, 36)
        XCTAssertEqual(result.awaitingConfirmation, 0)
        XCTAssertEqual(result.completedFiles, 64)
        let attempts = await server.attempts, opens = await server.refusals, published = await server.published
        XCTAssertEqual(attempts.values.filter { $0 == 2 }.count, 36)
        XCTAssertEqual(opens, 36, "A name that is taken gets no second OPEN")
        XCTAssertEqual(published.count, 64)
    }

    func testStoppingWhileRefusedUploadsWaitSavesThemAsFailed() async throws {
        let timeline = WindowTimeline(), directory = temporaryURL()
        let server = WindowServer(count: 100, bytes: 1024, handles: 64, timeline: timeline)
        let (manager, job) = try start(server, direction: .upload, source: uploadSource(100), directory: directory)
        try await waitUntil { timeline.deferred == 36 }
        await server.releaseHeld(63)
        try await waitUntil { await server.published.count == 63 }
        manager.pause(job.id)
        await server.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let attempts = await server.attempts
        XCTAssertTrue(attempts.values.allSatisfy { $0 == 1 })
        let reopened = try FolderTransferManager(directory: directory)
        for saved in [manager.items.first, reopened.items.first] {
            XCTAssertEqual(saved?.state, .paused)
            XCTAssertEqual(saved?.completedFiles, 63)
            XCTAssertEqual(saved?.failed, 36)
            XCTAssertEqual(saved?.awaitingConfirmation, 1)
        }

        // Stop once the first sixteen retries are under way.
        let narrow = WindowServer(count: 100, bytes: 1024, handles: 16)
        let (second, other) = try start(narrow, direction: .upload, source: uploadSource(100))
        try await waitUntil("sixteen held and the rest refused") {
            let held = await narrow.held, refused = await narrow.refusals
            return held == 16 && refused == 84
        }
        await narrow.releaseHeld()
        try await waitUntil("sixteen retries") {
            let held = await narrow.held, published = await narrow.published.count
            return held == 16 && published == 16
        }
        second.pause(other.id)
        await narrow.releaseAll()
        try await waitUntil { second.activeID == nil }
        XCTAssertEqual(second.items.first?.completedFiles, 16)
        XCTAssertEqual(second.items.first?.failed, 68)
        XCTAssertEqual(second.items.first?.awaitingConfirmation, 16)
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

    private func list(_ server: WalkServer, pausing: Bool = false, timedOut: Bool? = nil,
                      retrying saved: FolderTransfer? = nil, in root: URL? = nil,
                      _ drive: @MainActor () async throws -> Void) async throws -> FolderTransfer {
        let key = try NIOSSHPublicKey(openSSHPublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl")
        let profile = ConnectionProfile(name: "Folder", host: "folder.invalid", username: "user",
                                        identityID: UUID(), startingDirectory: "/srv")
        var job = try saved ?? FolderTransfer(profile: profile, name: "Bundle", remotePath: "/srv/Bundle", direction: .download,
                                              trusted: ServerHostKeys(destination: HostKeyDetails(publicKey: key)))
        job.timedOut = timedOut
        let worker = FolderTransferWorker(job: job, locations: FolderLocal(root: try root ?? temporaryFolder(), job: job),
                                          service: server, budget: .max, available: { _ in .max }) { _, _ in }
        let task = Task { await worker.run(source: nil) }
        do { try await drive() } catch {
            task.cancel()
            await server.releaseAll()
            _ = await task.value
            throw error
        }
        if pausing { task.cancel() }
        await server.releaseAll()
        let outcome = await task.value
        XCTAssertFalse(outcome.journalFailed)
        return outcome.job
    }

    func testOneSlowFolderDoesNotHoldBackTheOthers() async throws {
        let server = WalkServer(folders: 24, holding: ["/srv/Bundle/folder-0"]) { _ in .milliseconds(150) }
        let result = try await list(server) {
            try await waitUntil("every other folder", within: .seconds(10)) { await server.listed.count == 25 }
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        let listed = await server.listed
        XCTAssertEqual(Set(listed).count, listed.count, "No folder is listed twice")
    }

    func testAFolderIsListedBeforeItsParentHasClosed() async throws {
        let server = WalkServer(folders: 1, holdingClose: true) { _ in .milliseconds(150) }
        let result = try await list(server) {
            try await waitUntil("the child", within: .seconds(10)) { await server.listed.count == 2 }
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertTrue(result.discoveryComplete)
    }

    func testPromptDistantFoldersAreListedThirtyTwoAtATime() async throws {
        try await expectWalks(32, trip: 150)
        try await expectWalks(8, trip: 2)
    }

    func testAServerThatOmitsTypesGetsEightWalks() async throws {
        try await expectWalks(8, trip: 150, omitsTypes: true)
    }

    func testEveryRetryAfterATimeoutListsEightFoldersAtATime() async throws {
        try await expectWalks(8, trip: 150, timedOut: true)
    }

    func testFilesFromAnEarlierAttemptDoNotHoldBackExtraWalks() async throws {
        for unfinished in [0, 20] { try await expectExtraWalks(unfinished: unfinished) }
    }

    private func expectExtraWalks(unfinished: Int) async throws {
        let root = try temporaryFolder()
        let first = WalkServer(folders: 300, files: 200, holdingWalks: true, holdingFiles: true, holdingClose: true) { _ in .milliseconds(150) }
        let paused = try await list(first, pausing: true, in: root) {
            try await waitUntil("every other file") {
                let left = await first.unopened, reading = await first.reading, listed = await first.listed.count
                await first.releaseFiles(max(0, left + reading - unfinished))
                return listed > 1 && left == 0 && reading == unfinished
            }
            // Give the files that arrived time to be saved. The rest are fetched again.
            try await Task.sleep(for: .milliseconds(500))
        }
        XCTAssertGreaterThan(paused.completedFiles, 100)
        XCTAssertLessThanOrEqual(paused.completedFiles, 200 - unfinished)
        let server = WalkServer(folders: 300, files: 200, holdingWalks: true) { _ in .milliseconds(150) }
        let result = try await list(server, retrying: paused, in: root) {
            try await waitUntil("every folder") {
                await server.releaseWalks(upTo: 32)
                return await server.finished.count == 301
            }
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.completedFiles, 200)
        let peak = await server.peakWalks
        // The first file that a retry fetches can hold it to 16.
        XCTAssertGreaterThan(peak, 8, "\(paused.completedFiles) files finished earlier")
    }

    private func expectWalks(_ walks: Int, trip: Int, omitsTypes: Bool = false, timedOut: Bool? = nil) async throws {
        let server = WalkServer(folders: 300, holdingWalks: true) { _ in .milliseconds(trip) }
        server.folderTiming.omitsTypes = omitsTypes
        let result = try await list(server, timedOut: timedOut) {
            try await waitUntil("every folder") {
                // Folders that finish a few at a time let more open beside the rest.
                await server.releaseWalks(upTo: 32)
                return await server.listed.count == 301
            }
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        let peak = await server.peakWalks, reads = await server.reads
        XCTAssertEqual(peak, walks)
        XCTAssertEqual(reads.contains(2), walks > 8)
    }


    func testExtraWalksUseOnlyTheHandlesThatFilesLeaveIdle() async throws {
        let server = WalkServer(folders: 300, files: 400, holdingWalks: true, holdingFiles: true) { _ in .milliseconds(150) }
        let result = try await list(server) {
            try await waitUntil("a full file window") { await server.reading == 100 }
            try await waitUntil("a hundred folders beside it") {
                await server.releaseWalks()
                return await server.listed.count > 100
            }
            let beside = await server.peakWalks
            XCTAssertEqual(beside, 8)
            try await waitUntil("every folder and file") {
                await server.releaseWalks()
                await server.releaseFiles()
                return await server.listed.count == 301
            }
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.completedFiles, 400)
        let handles = await server.peakHandles
        XCTAssertLessThanOrEqual(handles, 108, "A hundred files and eight folders, as ever")
    }

    func testAWaveFinishesFirstWhileFilesWaitOrTheServerIsNear() async throws {
        for (trip, each) in [(150, 120), (2, 0)] {
            let server = WalkServer(folders: 40, each: each, holding: ["/srv/Bundle/folder-0"],
                                    holdingFiles: true) { _ in .milliseconds(trip) }
            let result = try await list(server) {
                // The root may be one of the first eight, and earns one more.
                try await waitUntil("the others of the first eight") { await server.finished.count >= 7 }
                try await Task.sleep(for: .milliseconds(200))
                let listed = await server.listed.count
                XCTAssertLessThanOrEqual(listed, 10, "\(trip) ms")
            }
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            XCTAssertEqual(result.completedFiles, 40 * each)
        }
    }

    func testFilesTakeFreedHandlesBeforeExtraWalksDo() async throws {
        let server = WalkServer(folders: 80, each: 10, holdingWalks: true, holdingFiles: true) { _ in .milliseconds(150) }
        let result = try await list(server) {
            for round in 0..<10 {
                try await waitUntil("a full window with more files listed, round \(round)", within: .seconds(10)) {
                    let unopened = await server.unopened, walks = await server.walks, reading = await server.reading
                    // Before the window first fills, an extra walk may hold a handle.
                    if unopened < 24 || round == 0 && reading < 100 { await server.releaseWalks() }
                    return reading == 100 && unopened >= 24 && walks > 0
                }
                await server.releaseFiles(24)
            }
            try await waitUntil("every folder") {
                await server.releaseWalks()
                await server.releaseFiles()
                return await server.listed.count == 81
            }
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.completedFiles, 800)
    }

    func testAServerWithTwentyHandlesStillGivesACompleteFolder() async throws {
        let server = WalkServer(folders: 100, handles: 20, holdingWalks: true) { _ in .milliseconds(150) }
        let result = try await list(server) {
            try await waitUntil("a refused folder") {
                await server.releaseWalks(4)
                return await !server.refused.isEmpty
            }
            try await waitUntil("every folder", within: .seconds(20)) {
                await server.releaseWalks()
                return await server.finished.count == 101
            }
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.failed, 0)
        let finished = await server.finished, refused = await server.refused, after = await server.peakWalks
        XCTAssertEqual(Set(finished).count, finished.count, "No folder is listed twice")
        XCTAssertEqual(Set(refused).count, refused.count, "A refused folder is asked for once more")
        let askedAgain = await server.askedAgain
        XCTAssertTrue(askedAgain)
        XCTAssertLessThanOrEqual(after, 8)
    }

    /// Three hundred small folders on a server with 36 handles, which eight
    /// walks never use up. Each case starts with about 28 walks open.
    private func listSmallFolders(each: Int, _ drive: @MainActor (WalkServer) async throws -> Void) async throws {
        let server = WalkServer(folders: 300, each: each, handles: 36, holdingWalks: true,
                                holdingFiles: true) { _ in .milliseconds(150) }
        let result = try await list(server) {
            try await waitUntil("many walks") {
                await server.releaseFiles()
                let walks = await server.walks, refused = await server.refused
                if walks >= 28 || !refused.isEmpty { return true }
                await server.releaseWalks(2)
                return false
            }
            try await drive(server)
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.completedFiles, 300 * each)
        let finished = await server.finished, refused = await server.refused
        XCTAssertEqual(finished.count, 301)
        XCTAssertEqual(Set(finished).count, 301, "No folder is listed twice")
        XCTAssertFalse(refused.isEmpty)
        XCTAssertEqual(Set(refused).count, refused.count, "A refused folder or file is asked for once more")
    }

    func testNoFolderFailsWhileFilesHoldThirtySixHandles() async throws {
        try await listSmallFolders(each: 3) { server in
            try await waitUntil("files in place of every walk") {
                await server.releaseWalks()
                let walks = await server.walks, refused = await server.refused
                return walks == 0 && !refused.isEmpty
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    func testTheFileWindowRecoversOnAServerWithThirtySixHandles() async throws {
        try await listSmallFolders(each: 2) { server in
            try await waitUntil("a refused file") {
                await server.releaseWalks(10)
                return await !server.refused.isEmpty
            }
            try await waitUntil("many files at once after every handle has closed", within: .seconds(5)) {
                await server.releaseWalks()
                await server.releaseFiles()
                let askedAgain = await server.askedAgain, reading = await server.peakReading
                return askedAgain && reading >= 12
            }
        }
    }

    /// While files wait, folders open only in whole waves of eight.
    func testNoFolderFailsBesideManyFilesOnAServerWithSixtyHandles() async throws {
        let server = WalkServer(folders: 300, files: 600, handles: 60, holdingWalks: true, holdingFiles: true,
                                holdingClose: true) { _ in .milliseconds(150) }
        let result = try await list(server) {
            try await waitUntil("a handle for every file but the root's") {
                let reading = await server.reading, refused = await server.refused
                return reading == 59 && refused.count == 41
            }
            // The root closes, and leaves one handle for the first eight folders.
            await server.releaseWalks()
            try await waitUntil("the refused folders") {
                await server.refused.filter { $0.contains("/folder-") }.count == 7
            }
            await server.releaseWalks()
            try await Task.sleep(for: .milliseconds(200))
            let listed = await server.listed.count
            XCTAssertEqual(listed, 9, "Nothing opens before the files have closed")
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.completedFiles, 600)
        let finished = await server.finished, refused = await server.refused
        XCTAssertEqual(finished.count, 301)
        XCTAssertEqual(Set(finished).count, 301, "No folder is listed twice")
        XCTAssertEqual(Set(refused).count, refused.count, "A refused folder or file is asked for once more")
    }

    func testARefusedFolderWaitsForTheFilesThatHoldTheHandles() async throws {
        // Forty files leave room for eight folders, but not for many more.
        let server = WalkServer(folders: 100, files: 40, handles: 52, holdingWalks: true,
                                holdingFiles: true) { _ in .milliseconds(150) }
        let result = try await list(server) {
            try await waitUntil("a refused folder") {
                await server.releaseWalks(4)
                return await !server.refused.isEmpty
            }
            try await waitUntil("the other walks") {
                await server.releaseWalks()
                return await server.walks == 0
            }
            try await Task.sleep(for: .milliseconds(200))
            let walks = await server.walks, finished = await server.finished.count
            XCTAssertEqual(walks, 0)
            XCTAssertLessThan(finished, 101, "Nothing opens before the files have closed")
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.completedFiles, 40)
        let refused = await server.refused
        XCTAssertEqual(Set(refused).count, refused.count)
    }

    /// Some servers give the same answer for a folder that can never be opened.
    func testFoldersThatNeverOpenDoNotHoldBackTheOthers() async throws {
        let broken = Set((0..<400).filter { $0 % 20 == 10 }.map { "/srv/Bundle/folder-\($0)" })
        let server = WalkServer(folders: 400, broken: broken, holdingWalks: true) { _ in .milliseconds(150) }
        let result = try await list(server) {
            try await waitUntil("most folders") {
                await server.releaseWalks()
                return await server.finished.count > 300
            }
            await server.forgetPeaks()
            try await waitUntil("every folder") {
                await server.releaseWalks()
                return await server.finished.count == 381
            }
        }
        XCTAssertEqual(result.failed, 20)
        let peak = await server.peakWalks
        XCTAssertGreaterThan(peak, 16, "The handles never ran out")
    }

    func testPausingWhileARefusedFolderWaitsCountsNoFailure() async throws {
        let server = WalkServer(folders: 100, handles: 20, holdingWalks: true) { _ in .milliseconds(150) }
        let result = try await list(server, pausing: true) {
            try await waitUntil("a refused folder") {
                let refused = await server.refused.count, walks = await server.walks
                if refused == 0 { await server.releaseWalks(4) }
                return refused > 0 && walks > 0
            }
        }
        XCTAssertEqual(result.state, .interrupted)
        XCTAssertEqual(result.failed, 0)
        XCTAssertFalse(result.discoveryComplete)
    }

    func testPausingBeforeTheWorkerHearsOfARefusalCountsNoFailure() async throws {
        let server = WalkServer(folders: 300, each: 3, handles: 36, holdingWalks: true, holdingFiles: true,
                                holdingRefusals: true) { _ in .milliseconds(150) }
        let result = try await list(server, pausing: true) {
            try await waitUntil("more than eight walks") {
                await server.releaseFiles()
                // Held refusals keep their walks, so twenty may never be open.
                let walks = await server.walks, refused = await server.refused
                if walks >= 20 || !refused.isEmpty { return true }
                await server.releaseWalks(2)
                return false
            }
            try await waitUntil("refused files") {
                await server.releaseWalks()
                return await server.refused.contains { $0.split(separator: "/").count == 4 }
            }
        }
        XCTAssertEqual(result.state, .interrupted)
        XCTAssertEqual(result.failed, 0)
    }

    /// A failed listing retires its channel, and the others there keep it open.
    func testNoFolderOpensBesideTheLastOnesOfAFailedListingsChannel() async throws {
        let server = WalkServer(folders: 200, holding: ["/srv/Bundle/folder-5"],
                                denied: ["/srv/Bundle/folder-0"]) { _ in .milliseconds(150) }
        let result = try await list(server) {
            try await waitUntil("one folder left") {
                let denials = await server.denials, walks = await server.walks
                return denials == 1 && walks == 1
            }
            try await Task.sleep(for: .milliseconds(200))
            let walks = await server.walks, listed = await server.listed.count
            XCTAssertEqual(walks, 1)
            XCTAssertLessThan(listed, 100)
        }
        XCTAssertEqual(result.failed, 1)
        let listed = await server.listed
        XCTAssertEqual(listed.count, 201)
        XCTAssertEqual(Set(listed).count, 201, "A denied folder is not asked for again")
    }

    func testAServerThatFallsBehindGetsEightWalksAgain() async throws {
        let server = WalkServer(folders: 400, holdingWalks: true) { $0 < 150 ? .milliseconds(40) : .milliseconds(90) }
        let result = try await list(server) {
            try await waitUntil("the slower replies") {
                await server.releaseWalks(upTo: 32)
                return await server.listed.count > 300
            }
            let before = await server.peakWalks
            XCTAssertEqual(before, 32)
            try await waitUntil("the last wide walk") {
                await server.releaseWalks()
                return await server.walks <= 8
            }
            await server.forgetPeaks()
            try await waitUntil("every folder") {
                await server.releaseWalks()
                return await server.listed.count == 401
            }
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        let after = await server.peakWalks
        XCTAssertLessThanOrEqual(after, 8)
    }

    /// Wi-Fi can hold up a few replies at a time while the server keeps up.
    func testUnevenRepliesKeepExtraWalks() async throws {
        let server = WalkServer(folders: 400, holdingWalks: true) { $0 > 150 && $0 % 4 != 0 ? .milliseconds(150) : .milliseconds(40) }
        let result = try await list(server) {
            try await waitUntil("the uneven replies") {
                await server.releaseWalks(upTo: 32)
                return await server.listed.count > 230
            }
            await server.forgetPeaks()
            try await waitUntil("every folder") {
                await server.releaseWalks(upTo: 32)
                return await server.listed.count == 401
            }
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        let after = await server.peakWalks
        XCTAssertEqual(after, 32)
    }

    func testARefusedFolderIsAskedForOnceMoreWithoutExtraWalks() async throws {
        // Without a known round trip there are only ever eight walks.
        let server = WalkServer(folders: 24, handles: 4, holdingWalks: true)
        let result = try await list(server) {
            try await waitUntil("half of the first eight") { await server.refused.count == 4 }
            try await waitUntil("every folder") {
                await server.releaseWalks()
                return await server.finished.count == 25
            }
        }
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        XCTAssertEqual(result.failed, 0)
        let refused = await server.refused, listed = await server.listed
        XCTAssertEqual(refused.count, 4, "The job keeps to the four handles that it has had")
        XCTAssertEqual(Set(refused).count, refused.count)
        XCTAssertEqual(listed.count, 25 + refused.count, "Only a refused folder is asked for again")
    }



    func testPromptRepliesEarnExtraWalksAndLateOnesLoseThem() {
        func most(_ window: FolderWalkWindow, idle: Int = 100, limit: Int = 32) -> Int {
            window.count + window.free(idle: idle, limit: limit).walks
        }
        var window = FolderWalkWindow()
        func reply(_ delay: Int, _ count: Int = 1, beside walks: Int = 5) {
            let ids = (0..<walks).map { _ in UUID() }
            window.start(ids, reads: 2)
            window.answered(Array(repeating: .milliseconds(delay), count: count), trip: .milliseconds(40))
            for id in ids { window.finish(id, files: 0) }
        }
        reply(40, 50, beside: 4)
        XCTAssertEqual(most(window), 8, "A few at a time say nothing about eight")
        reply(60, 3)
        XCTAssertEqual(most(window), 11)
        reply(45, 50)
        XCTAssertEqual(most(window), 32)
        XCTAssertEqual(most(window, idle: 5), 13, "Files come first")
        XCTAssertEqual(most(window, idle: -3), 8)
        XCTAssertEqual(most(window, limit: 2), 2, "A slow server may be allowed less")
        reply(61, 7)
        reply(45)
        reply(61, 7)
        XCTAssertEqual(most(window), 32, "A prompt reply between late ones means jitter, not a queue")
        reply(61)
        XCTAssertEqual(most(window), 20)
        reply(61, 8)
        XCTAssertEqual(most(window), 14)
        reply(61, 24)
        XCTAssertEqual(most(window), 8)
        // A longer route's allowance stops at 40 ms.
        var distant = FolderWalkWindow()
        distant.start((0..<5).map { _ in UUID() }, reads: 2)
        distant.answered([.milliseconds(340), .milliseconds(340)], trip: .milliseconds(300))
        XCTAssertEqual(most(distant), 10)
        distant.answered(Array(repeating: .milliseconds(341), count: 8), trip: .milliseconds(300))
        XCTAssertEqual(most(distant), 9)
    }

    /// Opens this many folders, is refused one more, and closes them all.
    private func refuse(_ refused: UUID, beside count: Int, in window: inout FolderWalkWindow) {
        let ids = (0..<count).map { _ in UUID() }
        window.start(ids, reads: 2)
        for id in ids { window.opened(id) }
        window.start([refused], reads: 2)
        XCTAssertTrue(window.refuse(refused))
        for id in ids + [refused] {
            XCTAssertEqual(window.files(listing: true), 0)
            XCTAssertEqual(window.free(idle: 100, limit: 32).walks, 0)
            window.finish(id, files: 1)
        }
        XCTAssertTrue(window.recovering, "A file is still open")
        window.finish(UUID(), files: 0)
        XCTAssertFalse(window.recovering)
    }

    func testARefusalKeepsAJobWithinTheHandlesItHasHad() {
        // (had, then files and folders together while it asks again, then afterwards)
        for (count, again, after) in [(20, (2, 8), (12, 8)), (3, (1, 1), (1, 2)), (1, (1, 1), (1, 1))] {
            let refused = UUID()
            var window = FolderWalkWindow()
            XCTAssertEqual(window.files(listing: true), .max)
            refuse(refused, beside: count, in: &window)
            XCTAssertEqual(window.files(listing: true), again.0)
            XCTAssertEqual(window.free(idle: 100, limit: 32).walks, again.1)
            window.start([refused], reads: 8)
            window.opened(refused)
            window.finish(refused, files: 0)
            XCTAssertEqual(window.files(listing: true), after.0)
            XCTAssertEqual(window.free(idle: 100, limit: 32).walks, after.1)
            XCTAssertEqual(window.files(listing: false), count, "No folder needs one any more")
        }
    }

    func testWholeWavesOfEightLeaveRefusedFilesToTheFileWindow() {
        for beside in [0, 1] {
            var window = FolderWalkWindow()
            let wave = (0..<8).map { _ in UUID() }
            window.start(wave, reads: 8)
            // The last of the first wave overlaps the next folder.
            for id in wave.dropLast(beside) { window.finish(id, files: 0) }
            let folder = UUID()
            window.start([folder], reads: 8)
            XCTAssertEqual(window.refuse(UUID()), beside == 1, "A file")
            XCTAssertEqual(window.recovering, beside == 1)
            XCTAssertTrue(window.refuse(folder))
            XCTAssertTrue(window.recovering)
        }
    }

    func testARefusalSetsALimitOnlyIfAskingAgainHelps() {
        var window = FolderWalkWindow()
        func again(_ id: UUID, opens: Bool) {
            window.start([id], reads: 8)
            if opens { window.opened(id) } else { XCTAssertFalse(window.refuse(id)) }
            window.finish(id, files: 0)
        }
        let broken = UUID(), refused = UUID()
        refuse(broken, beside: 20, in: &window)
        again(broken, opens: false)
        XCTAssertEqual(window.files(listing: true), .max, "That folder was at fault")
        refuse(refused, beside: 16, in: &window)
        again(refused, opens: true)
        XCTAssertEqual(window.files(listing: false), 20)
        refuse(broken, beside: 16, in: &window)
        again(broken, opens: false)
        XCTAssertEqual(window.files(listing: false), 20)
        refuse(refused, beside: 16, in: &window)
        again(refused, opens: true)
        XCTAssertEqual(window.files(listing: false), 18, "The server allows fewer than it did")
    }

    func testNoWalkOpensUntilTheOthersOfAFailedOneHaveFinished() {
        var window = FolderWalkWindow()
        let ids = (0..<3).map { _ in UUID() }
        window.start(ids, reads: 8)
        XCTAssertEqual(window.free(idle: 0, limit: 8).walks, 5)
        window.failed()
        for id in ids {
            XCTAssertEqual(window.free(idle: 0, limit: 8).walks, 0)
            window.finish(id, files: 0)
        }
        XCTAssertEqual(window.free(idle: 0, limit: 8).walks, 8)
    }

    func testWalksReserveAtMostSixtyFourReadsBetweenThem() {
        var window = FolderWalkWindow(), open: [(id: UUID, reads: Int)] = [], widest = 0
        for round in 0..<600 {
            // Files come and go, and so do the extra walks.
            let next = window.free(idle: round / 50 % 2 == 0 ? 24 : 0, limit: 32)
            for _ in 0..<next.walks {
                let id = UUID()
                window.start([id], reads: next.reads)
                open.append((id, next.reads))
            }
            widest = max(widest, open.count)
            XCTAssertLessThanOrEqual(open.reduce(0) { $0 + $1.reads }, 64)
            window.answered([.milliseconds(40)], trip: .milliseconds(40))
            for _ in 0..<min(open.count, 1 + round % 7) {
                window.finish(open.remove(at: round % open.count).id, files: 0)
            }
        }
        XCTAssertEqual(widest, 32)
    }
}

/// Each finished file admits the next. Every download takes five round trips
/// through one FIFO server and its READ is the fourth. A hard-link upload that
/// waited for a peer takes eight: lookup, OPEN, WRITE, CLOSE, recheck, HARDLINK,
/// check, REMOVE. Others skip the recheck. The model keeps the longer. No sleeps.
private struct RollingServer {
    var upload = false
    var trip: (Double) -> Double = { _ in 0.15 }
    /// Files a second. A file costs the same in each of its round trips.
    var rate: (Double) -> Double = { _ in 5000 }
    /// Seconds added to one file's READ. Nil never answers it.
    var extra: (Int) -> Double? = { _ in 0 }
    var size: (Int) -> UInt64 = { _ in 1024 }
    /// Seconds either way, in each direction. A stream still arrives in order.
    var jitter: (Double) -> Double = { _ in 0 }
    var seed: UInt64 = 0
    /// Seconds a HARDLINK holds up every later request on the channel.
    var publication = 0.0
    /// Seconds an OPEN holds up every later request on the channel.
    var opening = 0.0
    /// Seconds a HARDLINK takes on a server that answers others meanwhile.
    var publicationDelay = 0.0
    /// Files an upload may have open at once. The server refuses the next OPEN.
    var handles = Int.max
    /// Files whose OPEN it refuses for some other reason, every time.
    var denied = Set<Int>()
    /// Files whose first OPEN it refuses and whose second it accepts.
    var deniedOnce = Set<Int>()

    struct Run {
        var seconds = 0.0
        var finished = 0
        var refused = 0, retried = 0, failed = 0
        /// Each new width, with the most files active under the last one.
        var widths: [(at: Double, files: Int, busiest: Int)] = []
        /// What a request from someone else would have waited.
        var waits: [(at: Double, seconds: Double)] = []
        /// From each file's WRITE reply to its last one.
        var publications: [(at: Double, seconds: Double)] = []
        /// From each file's admission to its first payload reply.
        var starts: [(at: Double, seconds: Double)] = []
    }

    func run(_ window: inout FolderFileWindow, files: Int) -> Run {
        let start = ContinuousClock.now
        let ids = (0..<files).map { _ in UUID() }
        let trips = upload ? 8 : 5, payload = upload ? 2 : 3
        var written = [Double](repeating: 0, count: files), admitted = written
        var result = Run(), replies: [(at: Double, file: Int, trip: Int)] = []
        var next = 0, active = 0, reserved: UInt64 = 0, busiest = 0, idle = 0.0, now = 0.0, width = window.files
        var reached = 0.0, returned = 0.0
        var open = 0, rejected = Set<Int>(), aside: [Int] = [], again = Set<Int>(), retries = ArraySlice<Int>()
        /// Bytes sent within the same two milliseconds share a delay.
        func vary(_ seed: UInt64) -> Double {
            var bits = (UInt64(now * 500) &+ seed &+ self.seed << 40) &* 0x9e37_79b9_7f4a_7c15
            bits = (bits ^ (bits >> 30)) &* 0xbf58_476d_1ce4_e5b9
            return jitter(now) * (Double((bits ^ (bits >> 27)) % 2001) / 1000 - 1)
        }
        func instant() -> ContinuousClock.Instant { start + .microseconds(Int64(now * 1_000_000)) }
        func send(_ file: Int, _ leg: Int) {
            let arrival = max(reached, now + trip(now) / 2 + vary(1))
            reached = arrival
            if upload, leg == 1 {
                let refuses = denied.contains(file) || (deniedOnce.contains(file) && !again.contains(file))
                if open < handles, !refuses { open += 1 } else { rejected.insert(file) }
            } else if upload, leg == 3 { open -= 1 }
            result.waits.append((now, max(0, idle - arrival)))
            let publishing = upload && leg == 5
            // A READ or WRITE carries the file, so a larger one holds the link.
            idle = max(idle, arrival) + (leg == payload ? Double(size(file)) / 1024 : 1) / rate(now) / Double(trips)
                + (publishing ? publication : leg == 1 ? opening : 0)
            guard let extra = leg == payload ? extra(file) : publishing ? publicationDelay : 0 else { return }
            returned = max(returned, idle + trip(now) / 2 + vary(1 << 32))
            let reply = (at: returned + extra, file: file, trip: leg)
            replies.insert(reply, at: (replies.lastIndex { $0.at <= reply.at } ?? -1) + 1)
        }
        func refill() {
            if active == 0, !aside.isEmpty {
                retries = aside[...]
                aside.removeAll()
                window.drained()
            }
            while aside.isEmpty, let file = retries.first ?? (next < files ? next : nil),
                  window.admit(size: size(file), resume: false, active: active, reserved: reserved) {
                if retries.popFirst() == nil { next += 1 }
                active += 1
                reserved += size(file)
                admitted[file] = now
                window.started(ids[file], at: instant())
                send(file, 0)
            }
            busiest = max(busiest, active)
        }
        refill()
        while !replies.isEmpty {
            let reply = replies.removeFirst(), id = ids[reply.file], bytes = size(reply.file)
            now = reply.at
            if reply.trip == 1, rejected.remove(reply.file) != nil {
                result.refused += 1
                if active > 1 || !aside.isEmpty, window.deferOpen(id, retried: again.contains(reply.file)) {
                    result.retried += 1
                    again.insert(reply.file)
                    aside.append(reply.file)
                } else {
                    result.failed += 1
                    window.fileFailed(lasting: false)
                }
                window.finish(id, size: bytes, resume: false)
                active -= 1
                reserved -= bytes
                refill()
                continue
            }
            switch reply.trip {
            case payload - 1: window.observe(.init(totalBytes: bytes), id: id, size: bytes, at: instant())
            case payload:
                written[reply.file] = now
                result.starts.append((now, now - admitted[reply.file]))
                window.observe(.init(receivedBytes: bytes, totalBytes: bytes), id: id, size: bytes, at: instant())
            case trips - 1:
                window.observe(.init(receivedBytes: bytes, totalBytes: bytes, isComplete: true), id: id, size: bytes, at: instant())
                window.finish(id, size: bytes, resume: false)
                active -= 1
                reserved -= bytes
                result.finished += 1
                result.publications.append((now, now - written[reply.file]))
                refill()
            default: break
            }
            if reply.trip < trips - 1 { send(reply.file, reply.trip + 1) }
            if window.files != width {
                width = window.files
                result.widths.append((now, width, busiest))
                busiest = active
            }
        }
        result.seconds = now
        return result
    }
}

/// All requests between two scheduler observations are submitted together.
/// A join advances virtual time to the last reply. The three requests for a
/// name share one RTT in parallel, or three FIFO service slots in series.
private struct SizeProbeQueue: Sendable {
    let milliseconds: Int
    let serial: Bool
    let charged: Bool
    /// Leading files whose OPEN the account may not perform.
    let denied: Int
    /// They fail with the status OpenSSH also sends when it has no handle left.
    let generic: Bool
    /// Extra time a server takes to open a file it does serve.
    let recall: Int
    var setup = 0
    private(set) var paths: [String] = []
    private(set) var walks: [String] = []
    private(set) var waves: [Int] = []
    private(set) var slowest = Duration.zero
    private(set) var slowestWalk = Duration.zero
    private(set) var slowestOpen = Duration.zero
    private var now = ContinuousClock.now
    private var outstanding = 0

    init(milliseconds: Int, serial: Bool, setup: Int = 0, charged: Bool = false, denied: Int = 0,
         generic: Bool = false, recall: Int = 0) {
        self.milliseconds = milliseconds
        self.serial = serial
        self.setup = setup
        self.charged = charged
        self.denied = denied
        self.generic = generic
        self.recall = recall
    }

    /// The two REALPATHs of a file go together, and its OPEN after them.
    var route: (lookup: Duration, followUp: Duration) {
        (.milliseconds(milliseconds * (serial ? 2 : 1)), .milliseconds(milliseconds + recall))
    }

    mutating func startWalk(_ path: String) {
        walks.append(path)
        // Each empty walk has two REALPATHs, OPENDIR, eight READDIRs
        // and CLOSE. No page arrives to renew the operation deadline.
        slowestWalk = .milliseconds(12 * walks.count * milliseconds)
    }

    mutating func finishOverlappingWalks() {
        // The first solo check led the opens. Its first refill is queued
        // ahead of READDIR, so the last CLOSE also waits for these replies.
        slowestWalk += .milliseconds(3 * waves.prefix(2).reduce(0, +) * milliseconds)
    }

    mutating func opened(_ count: Int) throws {
        // Two REALPATHs, OPEN, two REALPATHs and FSTAT before READ. On
        // a parallel channel those six requests take three rounds.
        try reply(to: count, after: .milliseconds(milliseconds * (serial ? 6 : 3) + recall))
    }

    mutating func refused(_ count: Int) throws {
        // The two REALPATHs, then the OPEN itself.
        try reply(to: count, after: .milliseconds(milliseconds * (serial ? 3 : 2)))
    }

    private mutating func reply(to count: Int, after elapsed: Duration) throws {
        // Only the first request of a job can pay for its login.
        now += elapsed + .milliseconds(setup)
        setup = 0
        slowestOpen = max(slowestOpen, elapsed * (serial ? count : 1))
        guard slowestOpen < .seconds(60) else { throw RemoteFileError.timedOut }
    }

    private var elapsed: Duration {
        .milliseconds(milliseconds * (serial ? 3 * outstanding : 1))
    }

    mutating func request(_ path: String) throws {
        paths.append(path)
        outstanding += 1
        slowest = max(slowest, elapsed)
        guard elapsed < .seconds(15) else { throw RemoteFileError.timedOut }
        // The original worker also awaits the very first probe alone.
        if paths.count == 1 { _ = joined() }
    }

    mutating func joined() -> ContinuousClock.Instant {
        if outstanding > 0 {
            waves.append(outstanding)
            now += elapsed + .milliseconds(setup)
            setup = 0
            outstanding = 0
        }
        return now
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
    private let capacity: Int
    init(capacity: Int = 192) { self.capacity = capacity }
    func cancel() { drains.withLock { $0.cancelled = true } }
    func advance() { instant.withLock { $0 += .milliseconds(150) } }
    var sampling: FolderTransferWorker.Sampling {
        .init(clock: { [instant] in
            instant.withLock { now in
                now += .microseconds(10)
                return now
            }
        }, capacity: { [capacity] in capacity }, draining: { [drains] event in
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
private actor WindowServer: FolderTransferService, FolderTransferTimingReporting, FolderUploadDirectoryClock {
    enum Fault: Sendable { case changedSize, descriptors, failedCheck, timedOut, connectionEnded }
    private var nextFault: Fault?
    private(set) var failedIndex: Int?
    nonisolated let folderTiming = FolderTransferTiming()
    nonisolated let timeline: WindowTimeline?
    private let count: Int
    private let bytes: Int
    private let handles: Int
    private let errors: Bool
    private let child: Bool
    private let listingFailure: RemoteFileError?
    private var holding = true
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var rootPage, childOpen: CheckedContinuation<Void, Never>?
    private var active = Set<Int>(), draining = Set<Int>()
    private(set) var peak = 0
    private(set) var rootOpens = 0
    private(set) var childOpens: [Int] = []
    var rootPaused: Bool { rootPage != nil }
    var open: Int { active.count }
    private(set) var attempts: [Int: Int] = [:]
    private(set) var refusals = 0
    private(set) var overlappedRetry = false
    private(set) var marker: UUID?
    private(set) var published: Set<UUID> = []
    /// What an earlier connection left on the server.
    typealias Folder = (marker: UUID?, published: Set<UUID>)
    var folder: Folder { (marker, published) }
    private let restored: Bool
    private let timesRequests: Bool
    private(set) var resumed = 0
    private(set) var reconciled = 0
    private var holdingOpens = false
    private let date: Date?
    private var holdingFirstOpen = false
    private var firstOpen: CheckedContinuation<Void, Never>?
    var firstOpenHeld: Bool { firstOpen != nil }
    private(set) var sizeQueue: SizeProbeQueue?
    private var pendingWalks: [CheckedContinuation<Void, Never>] = []
    private var reservation: UInt64 = 0
    var held: Int { waiting.count }
    private(set) var mostHeld = 0
    private let checkFailed = OSAllocatedUnfairLock(initialState: false)
    nonisolated var downloadCheckFailed: Bool { checkFailed.withLock { $0 } }
    private var checkDrain: CheckedContinuation<Void, Never>?
    private let denyChild: Bool
    private let refusing: [Int: SFTPStatusCode]
    /// Some servers create the file before they find that they cannot keep it open.
    private let leavesNames: Bool
    private var leftNames = Set<UUID>()
    /// A saved refusal waits here before its upload returns.
    private var holdingRefusals = false
    private var heldRefusals: [CheckedContinuation<Void, Never>] = []
    var refusalsHeld: Int { heldRefusals.count }

    init(count: Int, bytes: Int, handles: Int = 100, errors: Bool = false, timeline: WindowTimeline? = nil,
         child: Bool = false, denyChild: Bool = false, listingFailure: RemoteFileError? = nil, sizeQueue: SizeProbeQueue? = nil,
         refusing: [Int: SFTPStatusCode] = [:], leavesNames: Bool = false, holding folder: Folder? = nil,
         timesRequests: Bool = true, date: Date? = nil) {
        self.count = count
        self.bytes = bytes
        self.handles = handles
        self.errors = errors
        self.timeline = timeline
        self.child = child
        self.denyChild = denyChild
        self.listingFailure = listingFailure
        self.sizeQueue = sizeQueue
        self.refusing = refusing
        self.leavesNames = leavesNames
        self.timesRequests = timesRequests
        self.date = date
        restored = folder != nil
        marker = folder?.marker
        published = folder?.published ?? []
    }

    private func hold() async throws {
        if holding {
            await withCheckedContinuation {
                waiting.append($0)
                mostHeld = max(mostHeld, held)
            }
        }
        try Task.checkCancellation()
    }
    func releaseOne() { waiting.removeLast().resume() }
    func releaseFault(_ fault: Fault) {
        nextFault = fault
        // The failed check comes from a request before its READ.
        if fault != .failedCheck { timeline?.advance() }
        releaseOne()
    }
    func releaseCheck() { checkDrain?.resume(); checkDrain = nil }
    func releaseHeld(_ count: Int? = nil) {
        timeline?.advance()
        for _ in 0..<(count ?? waiting.count) { releaseOne() }
    }
    func releaseRoot() { rootPage?.resume(); rootPage = nil }
    func releaseChild() { childOpen?.resume(); childOpen = nil }
    func releaseAll() {
        holding = false
        releaseHeld()
        releaseRoot()
        releaseChild()
        releaseCheck()
        releaseFirstOpen()
        releaseRefusals()
    }
    /// Hold each upload before it asks to create its file, not at its WRITE.
    func holdOpens() { holdingOpens = true }
    func holdFirstOpen() { holdingFirstOpen = true }
    func releaseFirstOpen() { firstOpen?.resume(); firstOpen = nil; holdingFirstOpen = false }
    func holdRefusals() { holdingRefusals = true }
    func releaseRefusals() {
        holdingRefusals = false
        for refusal in heldRefusals { refusal.resume() }
        heldRefusals.removeAll()
    }
    func prepare(_ job: FolderTransfer) async throws { XCTAssertEqual(job.remotePath, "/srv/Bundle") }
    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        if sizeQueue != nil, path.hasPrefix("/srv/Bundle/child-") {
            sizeQueue?.startWalk(path)
            if let queue = sizeQueue, !queue.charged, queue.waves.count < 2 {
                await withCheckedContinuation { pendingWalks.append($0) }
            }
            if let queue = sizeQueue, queue.slowestWalk >= .seconds(15) { throw RemoteFileError.timedOut }
            return
        }
        if child && path == "/srv/Bundle/child" {
            childOpens.append(open)
            guard open < handles else { throw RemoteFileError.operationFailed("Shared handle limit") }
            if denyChild { throw RemoteFileError.permissionDenied }
            if holding { await withCheckedContinuation { childOpen = $0 } }
            try Task.checkCancellation()
            return
        }
        XCTAssertEqual(path, "/srv/Bundle")
        rootOpens += 1
        folderTiming.record(lookup: .milliseconds(150), followUp: .milliseconds(170))
        let entries = (0..<count).map { index in
            RemoteEntry(name: "file-\(index)", path: path + "/file-\(index)", kind: .file, size: UInt64(bytes), modifiedAt: date)
        }
        // Expose all candidates at once for the refusal test. For unrestricted
        // GETs exercise the 98 + 2 split of an OpenSSH listing with dot entries.
        if handles < count {
            try await receive(entries)
        } else {
            try await receive(Array(entries.prefix(98)))
            if count > 98 { try await receive(Array(entries.dropFirst(98))) }
        }
        if let listingFailure { throw listingFailure }
        if child {
            // Delay the last page so that the next directory can race a full
            // wave of already accepted GETs.
            if holding { await withCheckedContinuation { rootPage = $0 } }
            try Task.checkCancellation()
            try await receive([RemoteEntry(name: "child", path: path + "/child", kind: .directory)])
        }
    }
    func create(_ path: String) async throws { XCTAssertEqual(path, "/srv/Bundle") }
    func establish(_ path: String, id: UUID) async throws {
        XCTAssertEqual(path, "/srv/Bundle")
        XCTAssertNil(marker)
        marker = id
        folderTiming.record(lookup: .milliseconds(150), followUp: .milliseconds(155))
    }
    func confirm(_ path: String, id: UUID) async throws -> Bool {
        guard path == "/srv/Bundle", marker == id else { return false }
        if timesRequests { folderTiming.record(lookup: .milliseconds(150), followUp: .milliseconds(155)) }
        return true
    }
    func release(_ path: String, id: UUID) async throws {
        XCTAssertEqual(path, "/srv/Bundle")
        XCTAssertEqual(marker, id)
        XCTAssertEqual(published.count, count)
        marker = nil
    }
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult] {
        guard restored else {
            XCTFail("A fresh folder job must not attempt publication recovery")
            throw FolderTransferFailure.invalid
        }
        XCTAssertTrue(attempts.isEmpty, "Nothing is sent before the review")
        reconciled += members.count
        return Dictionary(uniqueKeysWithValues: members.map { ($0.id, .absent) })
    }
    func directoryNow() -> ContinuousClock.Instant {
        let now = sizeQueue?.joined() ?? .now
        if !pendingWalks.isEmpty, sizeQueue?.waves.count == 2 {
            sizeQueue?.finishOverlappingWalks()
            for walk in pendingWalks { walk.resume() }
            pendingWalks.removeAll()
        }
        return now
    }
    func recordReservation(_ bytes: UInt64) { reservation = bytes }
    func details(_ path: String) async throws -> TransferSourceVersion {
        guard sizeQueue != nil else { throw FolderTransferFailure.invalid }
        try sizeQueue?.request(path)
        return TransferSourceVersion(size: UInt64(bytes), modifiedAt: nil)
    }
    func finish() async {
        XCTAssertEqual(open, 0)
        XCTAssertTrue(waiting.isEmpty)
        XCTAssertTrue(pendingWalks.isEmpty)
        XCTAssertNil(rootPage)
        XCTAssertNil(childOpen)
    }

    private func begin(_ path: String) throws -> Int {
        if let sizeQueue {
            XCTAssertEqual(sizeQueue.paths.count, sizeQueue.charged ? 0 : count, "No GET before all size replies")
            XCTAssertEqual(reservation, UInt64(count * bytes), "No GET before the durable page charge")
        }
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
             attempt: FolderDownloadAttempt?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let index = try begin(path)
        XCTAssertTrue(resume == nil || self.date != nil)
        if resume != nil { resumed += 1 }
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
        if let queue = sizeQueue, index < queue.denied {
            try sizeQueue?.refused(open)
            try await hold()
            if queue.generic { throw try refusal() }
            throw RemoteFileError.permissionDenied
        }
        if holdingFirstOpen, attempts.count == 1 { await withCheckedContinuation { firstOpen = $0 } }
        try sizeQueue?.opened(open)
        if timesRequests {
            let route = sizeQueue?.route ?? (.milliseconds(150), .milliseconds(155))
            folderTiming.record(lookup: route.lookup, followUp: route.followUp)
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
            if fault == .timedOut { throw RemoteFileError.timedOut }
            if fault == .connectionEnded { throw RemoteFileError.connectionEnded }
            if fault == .failedCheck {
                checkFailed.withLock { $0 = true }
                if holding { await withCheckedContinuation { checkDrain = $0 } }
                checkFailed.withLock { $0 = false }
                throw RemoteResourceError.changed
            }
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
        XCTAssertTrue(restored || !resume)
        if resume { resumed += 1 }
        XCTAssertEqual(try Data(contentsOf: url), Self.payload(index, count: bytes))
        XCTAssertEqual(version.size, UInt64(bytes))
        if errors && index < 2 {
            // Neither file sends an OPEN, so neither has an intent.
            if index == 1 { await progress(.init(totalBytes: version.size)) }
            try await hold()
            if index == 1 { await progress(.init(receivedBytes: version.size / 2, totalBytes: version.size)) }
            throw RemoteUploadError.refused
        }
        if attempts[index] != 1 && !draining.isEmpty { overlappedRetry = true }
        if holdingOpens { try await hold() }
        guard !leftNames.contains(id) else { throw RemoteUploadError.destinationExists(UploadRequest.partialName(for: id)) }
        try await attempt.beforeCreation()
        attempt.requestingCreation()
        if open >= handles || refusing[index] != nil {
            if refusals == 0 { draining = active }
            refusals += 1
            if leavesNames { leftNames.insert(id) }
            let code = refusing[index] ?? .failure
            try await attempt.creationFailed(SFTPMessage.Status(requestId: 1, errorCode: code, message: "refused", languageTag: ""))
            if holdingRefusals { await withCheckedContinuation { heldRefusals.append($0) } }
            if code == .failure { throw RemoteUploadError.refused }
            throw code == .noSuchFile ? RemoteFileError.notFound : RemoteFileError.permissionDenied
        }
        XCTAssertTrue(active.insert(index).inserted)
        peak = max(peak, open)
        defer {
            active.remove(index)
            draining.remove(index)
        }
        await progress(.init(totalBytes: version.size))
        // The WRITE is held.
        if !holdingOpens { try await hold() }
        await progress(.init(receivedBytes: version.size, totalBytes: version.size))
        try await attempt.beforePublication()
        attempt.requestingPublication()
        XCTAssertNotNil(marker)
        XCTAssertTrue(published.insert(id).inserted)
        await progress(.init(receivedBytes: version.size, totalBytes: version.size, isComplete: true))
        return RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file,
                           size: version.size, modifiedAt: version.modifiedAt)
    }
}

/// One folder of small folders. Each listing can wait for the test, and
/// `trip` gives the delay its first request saw.
private actor WalkServer: FolderTransferService, FolderTransferTimingReporting {
    nonisolated let folderTiming = FolderTransferTiming()
    private let folders: Int
    private let files: Int
    private let each: Int
    private let handles: Int
    private let denied: Set<String>
    private let broken: Set<String>
    private let trip: (@Sendable (_ listing: Int) -> Duration)?
    private var holding: Set<String>
    private var holdingWalks: Bool
    private var holdingFiles: Bool
    private var holdingClose: Bool
    private var holdingRefusals: Bool
    private var waitingWalks: [CheckedContinuation<Void, Never>] = []
    private var waitingFiles: [CheckedContinuation<Void, Never>] = []
    private var waitingRefusals: [CheckedContinuation<Void, Never>] = []
    private(set) var listed: [String] = []
    private(set) var finished: [String] = []
    private(set) var refused: [String] = []
    private(set) var denials = 0
    private(set) var reads = Set<Int>()
    /// Files listed and not yet asked for.
    private(set) var unopened = 0
    private(set) var walks = 0
    private(set) var reading = 0
    private(set) var peakWalks = 0
    private(set) var peakReading = 0
    private(set) var peakHandles = 0
    /// A refused path has been asked for again, so the worker has seen every handle close.
    /// The peaks start again then. `walks` can reach zero with other listings still on their way.
    private(set) var askedAgain = false

    init(folders: Int, files: Int = 0, each: Int = 0, handles: Int = .max, holding: Set<String> = [],
         denied: Set<String> = [], broken: Set<String> = [], holdingWalks: Bool = false, holdingFiles: Bool = false,
         holdingClose: Bool = false, holdingRefusals: Bool = false, trip: (@Sendable (_ listing: Int) -> Duration)? = nil) {
        self.folders = folders
        self.files = files
        self.each = each
        self.handles = handles
        self.denied = denied
        self.broken = broken
        self.holding = holding
        self.holdingWalks = holdingWalks
        self.holdingFiles = holdingFiles
        self.holdingClose = holdingClose
        self.holdingRefusals = holdingRefusals
        self.trip = trip
    }

    func releaseWalks(_ count: Int = .max) {
        for walk in waitingWalks.prefix(count) { walk.resume() }
        waitingWalks.removeFirst(min(count, waitingWalks.count))
    }
    /// Only a few at a time until `width` were open together, as some may still be on their way.
    func releaseWalks(upTo width: Int) { releaseWalks(peakWalks < width ? 2 : .max) }
    func releaseFiles(_ count: Int = .max) {
        for file in waitingFiles.prefix(count) { file.resume() }
        waitingFiles.removeFirst(min(count, waitingFiles.count))
    }
    func releaseAll() {
        holding.removeAll()
        holdingWalks = false
        holdingFiles = false
        holdingClose = false
        holdingRefusals = false
        for refusal in waitingRefusals { refusal.resume() }
        waitingRefusals.removeAll()
        releaseWalks()
        releaseFiles()
    }
    func forgetPeaks() {
        peakWalks = walks
        peakReading = reading
        peakHandles = walks + reading
    }
    private func opened() {
        peakWalks = max(peakWalks, walks)
        peakReading = max(peakReading, reading)
        peakHandles = max(peakHandles, walks + reading)
    }
    private func asked(_ path: String) {
        guard !askedAgain, refused.contains(path) else { return }
        askedAgain = true
        forgetPeaks()
    }
    private func refuse(_ path: String) async throws -> Never {
        let status = SFTPMessage.Status(requestId: 1, errorCode: .failure, message: "", languageTag: "")
        // Once the job is being paused, the transport gives only the cancellation.
        guard let refusal = SFTPRemoteFileService.ReadOpenRefusal(status) else { throw CancellationError() }
        refused.append(path)
        if holdingRefusals { await withCheckedContinuation { waitingRefusals.append($0) } }
        throw refusal
    }

    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        try await list(path, reads: 8, receive: receive)
    }
    func list(_ path: String, reads: Int, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        self.reads.insert(reads)
        asked(path)
        listed.append(path)
        let refusing = broken.contains(path) || walks + reading >= handles
        if !refusing {
            walks += 1
            opened()
        }
        defer { if !refusing { walks -= 1 } }
        if let trip {
            let delay = trip(listed.count)
            folderTiming.record(lookup: delay, followUp: delay)
        }
        if denied.contains(path) {
            denials += 1
            throw RemoteFileError.permissionDenied
        }
        if refusing { try await refuse(path) }
        guard path == "/srv/Bundle" else {
            // A first page of "." and "..", for jobs that count their handles.
            if handles < .max || !broken.isEmpty { try await receive([]) }
            if holdingWalks || holding.contains(path) {
                await withCheckedContinuation { waitingWalks.append($0) }
            }
            try Task.checkCancellation()
            if each > 0 {
                unopened += each
                try await receive((0..<each).map { RemoteEntry(name: "\($0)", path: path + "/\($0)", kind: .file, size: 1) })
            }
            finished.append(path)
            return
        }
        unopened += files
        try await receive((0..<files).map { RemoteEntry(name: "file-\($0)", path: path + "/file-\($0)", kind: .file, size: 1) }
            + (0..<folders).map { RemoteEntry(name: "folder-\($0)", path: path + "/folder-\($0)", kind: .directory) })
        if holdingClose { await withCheckedContinuation { waitingWalks.append($0) } }
        try Task.checkCancellation()
        finished.append(path)
    }
    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             attempt: FolderDownloadAttempt?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        asked(path)
        guard walks + reading < handles else { try await refuse(path) }
        reading += 1
        unopened -= 1
        opened()
        defer { reading -= 1 }
        // A retry has no root listing to time before its first file.
        if let trip, folderTiming.sample == nil {
            let delay = trip(listed.count)
            folderTiming.record(lookup: delay, followUp: delay)
        }
        await progress(DownloadProgress(receivedBytes: 0, totalBytes: 1, isComplete: false))
        if holdingFiles { await withCheckedContinuation { waitingFiles.append($0) } }
        try Task.checkCancellation()
        try Data([1]).write(to: url, options: .protectedUnlessOpen)
        return RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file, size: 1, modifiedAt: date)
    }
    func prepare(_ job: FolderTransfer) async throws {}
    func finish() async { XCTAssertEqual(walks + reading, 0) }
    func create(_ path: String) async throws { throw FolderTransferFailure.invalid }
    func establish(_ path: String, id: UUID) async throws { throw FolderTransferFailure.invalid }
    func confirm(_ path: String, id: UUID) async throws -> Bool { throw FolderTransferFailure.invalid }
    func release(_ path: String, id: UUID) async throws { throw FolderTransferFailure.invalid }
    func details(_ path: String) async throws -> TransferSourceVersion { throw FolderTransferFailure.invalid }
    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry { throw FolderTransferFailure.invalid }
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult] { throw FolderTransferFailure.invalid }
}
