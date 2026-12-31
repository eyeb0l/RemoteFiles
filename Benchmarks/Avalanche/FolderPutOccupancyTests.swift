#if os(macOS) && REMOTEFILES_SFTP_BENCHMARK
import Foundation
import XCTest
@testable import RemoteFilesCore

/// Deterministic state transitions. No SSH fixture, machine capacity or sleeps.
final class FolderPutOccupancyTests: XCTestCase {
    private typealias Lab = FolderPutOccupancy

    private func request(_ mode: String = "folderput", counted: Bool = true, width: Int? = nil,
                         credit: Int? = nil) -> TransferBenchmarks.Request {
        .init(mode: mode, count: 10000, warm: false, browse: false, idleBrowser: false, observe: counted,
              width: width, credit: credit, omitListedSizes: nil)
    }

    func testOnlyExplicitAutomaticCountedFolderUploadsCanOptIn() throws {
        XCTAssertNil(try request().putOccupancyArm(nil))
        XCTAssertEqual(try request().putOccupancyArm("A"), .control)
        XCTAssertEqual(try request().putOccupancyArm("B"), .staged)
        for bad in ["", "1", "control", "b"] { XCTAssertThrowsError(try request().putOccupancyArm(bad)) }
        for bad in [request("folderget"), request("upload"), request(counted: false), request(width: 100),
                    request(credit: 1 << 20)] {
            XCTAssertThrowsError(try bad.putOccupancyArm("A"))
            XCTAssertThrowsError(try bad.putOccupancyArm("B"))
        }
    }

    private func configured(_ arm: Lab.Arm = .staged, count: Int = 512, last: FolderMember? = nil,
                            skipped: Int = 0, lookup: Int = 150, followUp: Int = 153,
                            capacity: Int = 512, rival: Bool = false) -> FolderFileWindow {
        let activity = FolderFileWindow.Activity()
        activity.enter()
        if rival { activity.enter() }
        var window = FolderFileWindow(activity: activity, capacity: { capacity })
        window.put = Lab(.init(arm: arm, collect: { _ in }))
        let file = FolderMember(path: "a", kind: .file, size: 1024)
        window.put?.capture(Array(repeating: file, count: count - 1))
        window.put?.capture([last ?? file])
        window.configure(.init(lookup: .milliseconds(lookup), followUp: .milliseconds(followUp)), direction: .upload)
        window.configurePut(files: count, skipped: skipped)
        return window
    }

    func testLastPageMixedOrResumedMemberVetoesExpansionAsDoRootAndResourceChecks() throws {
        for window in [configured(.control), configured(count: 511), configured(skipped: 1),
                       configured(last: .init(path: "b", kind: .file, size: 0)),
                       configured(last: .init(path: "b", kind: .file, size: 1025)),
                       configured(last: .init(path: "b", kind: .file, size: 1024, state: .started)),
                       configured(last: .init(path: "b", kind: .directory)),
                       configured(lookup: 99, followUp: 100), configured(followUp: 195),
                       configured(rival: true), configured(capacity: 0)] {
            XCTAssertFalse(try XCTUnwrap(window.put).staged)
        }
        XCTAssertTrue(try XCTUnwrap(configured().put).staged)
        var control = configured(.control)
        for i in 0..<100 {
            XCTAssertTrue(control.admit(size: 1024, resume: false, active: i, reserved: UInt64(i) * 1024))
            control.put?.admit(UUID(), bytes: UInt64(i + 1) * 1024)
        }
        XCTAssertFalse(control.admit(size: 1024, resume: false, active: 100, reserved: 102400))
        XCTAssertEqual(control.put?.metrics["putPeakPreflight"], 100)
    }

    private func width(_ lab: inout Lab, capacity: Int = 512, alone: Bool = true) -> Int {
        lab.limit(width: 100, size: 1024, resume: false, alone: alone, capacity: { capacity })
    }

    private func open(_ lab: inout Lab, active: Int) -> UUID {
        XCTAssertGreaterThan(width(&lab), active)
        let id = UUID()
        lab.admit(id, bytes: UInt64(active + 1) * 1024)
        lab.writing(id)
        return id
    }

    private func tail(_ lab: inout Lab, active: Int) -> UUID {
        let id = open(&lab, active: active)
        XCTAssertNil(lab.closing(id, hasLinks: true))
        lab.checked(id)
        return id
    }

    private func qualified() throws -> Lab {
        var lab = try XCTUnwrap(configured().put)
        for _ in 0..<Lab.qualifyingCompletions {
            XCTAssertEqual(width(&lab), 100)
            let id = tail(&lab, active: 0)
            lab.finish(id, completed: true, dirty: 0)
        }
        XCTAssertEqual(width(&lab), 160)
        return lab
    }

    func testQualifiedCohortRetainsOrdinaryByteLimitAndOriginalACKDeadline() throws {
        var window = configured()
        window.put = try qualified()
        XCTAssertTrue(window.admit(size: 1024, resume: false, active: 159, reserved: 159 * 1024))
        XCTAssertFalse(window.admit(size: 1024, resume: false, active: 160, reserved: 160 * 1024))
        XCTAssertFalse(window.admit(size: 1024, resume: false, active: 101, reserved: (1 << 20) - 1023))
        let id = UUID(), start = ContinuousClock.now
        window.observe(.init(totalBytes: 1024), id: id, size: 1024, at: start)
        window.observe(.init(receivedBytes: 1024, totalBytes: 1024), id: id, size: 1024, at: start + .milliseconds(188))
        XCTAssertEqual(window.files, 32, "The 150 ms PUT keeps its original 37.5 ms tolerance")
        XCTAssertFalse(window.admit(size: 1024, resume: false, active: 32, reserved: 32768))
        XCTAssertTrue(window.admit(size: 1024, resume: false, active: 31, reserved: 31744))
        XCTAssertEqual(window.put?.metrics["putTimingBackoffs"], 1)
    }

    func testVetoAndPeriodicPressureAreStickyButChargedWorkCanFinish() throws {
        var lab = try qualified()
        let id = open(&lab, active: 0)
        XCTAssertNil(lab.closing(id, hasLinks: false))
        XCTAssertEqual(width(&lab), 32)
        lab.checked(id)
        lab.finish(id, completed: true, dirty: 0)
        XCTAssertEqual(width(&lab), 32)
        XCTAssertEqual(lab.reserved, 0)
        lab = try qualified()
        XCTAssertEqual(width(&lab, alone: false), 32)
        XCTAssertEqual(width(&lab), 32)
        lab = try qualified()
        for _ in Lab.qualifyingCompletions..<Lab.capacityInterval {
            let id = tail(&lab, active: 0)
            lab.finish(id, completed: true, dirty: 0)
        }
        XCTAssertEqual(width(&lab, capacity: 0), 32)
        XCTAssertEqual(width(&lab), 32)
        XCTAssertEqual(lab.metrics["putCapacityChecks"], 2)
    }

    func testPreflightAndChargedCompletionsBoundRefillUntilTheExistingFlush() throws {
        var lab = try qualified()
        let probes = (0..<32).map { _ in UUID() }
        for (i, id) in probes.enumerated() {
            XCTAssertGreaterThan(width(&lab), i)
            lab.admit(id, bytes: UInt64(i + 1) * 1024)
        }
        XCTAssertEqual(width(&lab), 0)
        lab.writing(probes[0])
        XCTAssertGreaterThan(width(&lab), 32)
        lab = try qualified()
        let ids = (0..<160).map { tail(&lab, active: $0) }
        XCTAssertEqual(lab.reserved, 480)
        for i in 0..<31 {
            lab.finish(ids[i], completed: true, dirty: i + 1)
            XCTAssertEqual(width(&lab), 0, "Success without the durable receipt cannot fund a new slot")
        }
        lab.flushed()
        lab.finish(ids[31], completed: true, dirty: 0)
        XCTAssertEqual(width(&lab), 160)
        XCTAssertEqual(lab.metrics["putPeakCharged"], 160)
        XCTAssertEqual(lab.metrics["putPeakProgressDebt"], 31)
        // 128 tails and 29 fresh probes fill the 500-request budget first.
        for i in 0..<29 {
            XCTAssertGreaterThan(width(&lab), 128 + i)
            lab.admit(UUID(), bytes: UInt64(129 + i) * 1024)
        }
        XCTAssertEqual(lab.reserved, 500)
        XCTAssertEqual(width(&lab), 0)
    }

    /// 80 checked tails, 47 pending data streams and 33 closing bundles.
    private func saturated() throws -> (Lab, [UUID]) {
        var lab = try qualified()
        var ids = (0..<80).map { tail(&lab, active: $0) }
        for i in 80..<160 { ids.append(open(&lab, active: i)) }
        for i in 80..<113 { XCTAssertNil(lab.closing(ids[i], hasLinks: true)) }
        XCTAssertEqual(lab.reserved, 499)
        XCTAssertEqual(lab.metrics["putPeakFront"], 80)
        XCTAssertEqual(lab.metrics["putPeakHandleReservations"], 80)
        return (lab, ids)
    }

    func testQueueGrantsWholeCloseBundlesInOrderAndKeepsRacedGrantsThroughReturn() async throws {
        let (initial, ids) = try saturated()
        var lab = initial
        let first = try XCTUnwrap(lab.closing(ids[113], hasLinks: true))
        let second = try XCTUnwrap(lab.closing(ids[114], hasLinks: true))
        lab.checked(ids[80])
        XCTAssertEqual(lab.reserved, 500)
        XCTAssertEqual(lab.metrics["putRemainingWaits"], 1)
        guard first.resolved, !second.resolved else { return XCTFail("Expected the first grant only") }
        try await first.wait(activity: .ignored)
        lab.checked(ids[81])
        XCTAssertEqual(lab.reserved, 498)
        XCTAssertEqual(lab.metrics["putRemainingWaits"], 1)
        lab.finish(ids[113], completed: false, dirty: 0)
        XCTAssertEqual(lab.reserved, 496)
        guard second.resolved else { return XCTFail("Expected the remaining grant") }
        try await second.wait(activity: .ignored)
        for i in ids.indices where i != 113 { lab.finish(ids[i], completed: false, dirty: 0) }
        XCTAssertEqual(lab.metrics["putPeakRequestReservations"], 500)
        XCTAssertEqual(lab.metrics["putRemainingWaits"], 0)
        XCTAssertEqual(lab.metrics["putRemainingFiles"], 0)
        XCTAssertEqual(lab.reserved, 0)
    }

    func testCancelledOrExpiredQueueNeverReleasesItsOpenHandleEarly() async throws {
        let (initial, ids) = try saturated()
        var lab = initial
        let waiting = try XCTUnwrap(lab.closing(ids[113], hasLinks: true))
        let queue = AsyncStream<Bool>.makeStream()
        let activity = TransferActivity(receivedBytes: { _ in }, setQueued: { queued in
            queue.continuation.yield(queued)
            return true
        })
        var signals = queue.stream.makeAsyncIterator()
        let child = Task { try await waiting.wait(activity: activity) }
        let entered = await signals.next()
        XCTAssertEqual(entered, true)
        child.cancel()
        do { try await child.value; XCTFail("Expected cancelled queue") } catch is CancellationError {}
        lab.withdraw(waiting)
        let left = await signals.next()
        XCTAssertEqual(left, false)
        XCTAssertEqual(lab.reserved, 499)
        let expired = try XCTUnwrap(lab.closing(ids[114], hasLinks: true))
        do {
            try await expired.wait(activity: .init(receivedBytes: { _ in }, setQueued: { _ in false }))
            XCTFail("An expired deadline must not be paused")
        } catch RemoteFileError.timedOut {}
        lab.withdraw(expired)
        XCTAssertEqual(lab.reserved, 499)
        lab.finish(ids[113], completed: false, dirty: 0)
        lab.finish(ids[114], completed: false, dirty: 0)
        XCTAssertEqual(lab.reserved, 495)
        XCTAssertEqual(lab.metrics["putRemainingWaits"], 0)
    }
}
#endif
