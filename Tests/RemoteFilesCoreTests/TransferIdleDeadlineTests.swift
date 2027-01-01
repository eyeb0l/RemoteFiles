import XCTest
import Citadel
import NIOCore
import NIOPosix
@testable import RemoteFilesCore

final class TransferIdleDeadlineTests: XCTestCase {

    func testSharedDownloadTimeoutVetoesRefillBeforeStoppingWithTheFirstReplyOutstanding() async throws {
        enum Stop: CaseIterable { case expire, renewThenExpire, cancel }
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        for stop in Stop.allCases {
            let clock = ManualTransferClock(), batch = SnapshotTransferBatch(), file = UUID(), peer = UUID()
            let root = loop.makePromise(of: String.self), released = LockedTestFlag()
            func release() {
                if released.setOnce() { root.succeed("/root") }
            }
            let paths = SFTPRemoteFileService.DownloadPathRequests(
                root: root.futureResult, target: loop.makeSucceededFuture("/root/file"), failure: batch.downloadCheckFailed)
            let waiting = LockedTestFlag(), returned = LockedTestFlag(), vetoAtStop = LockedList<Bool>()
            batch.share(file)
            batch.share(peer)
            let task = Task<Void, Error> {
                defer { batch.leave(file); _ = returned.setOnce() }
                try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock,
                    timeoutFailure: batch.downloadCheckFailed, close: {
                        let veto = batch.downloadCheckFailed.isSet
                        XCTAssertTrue(batch.stop(file), "A peer still needs the channel")
                        vetoAtStop.add(veto)
                    }) { activity in
                        batch.share(file, received: activity.receivedBytes)
                        _ = waiting.setOnce()
                        _ = try await paths.resolved()
                        try Task.checkCancellation()
                    }
            }
            defer { task.cancel(); release(); batch.leave(peer) }
            try await waitUntil(within: .seconds(3)) { waiting.isSet && clock.pendingSleeps == 1 }
            clock.advance(by: .seconds(50))
            batch.received(stop == .renewThenExpire ? 1 : 0)
            XCTAssertFalse(batch.downloadCheckFailed.isSet)
            if stop == .cancel {
                task.cancel()
                // Draining past the original deadline must not turn cancellation into expiry.
                clock.advance(by: .seconds(10))
            } else {
                clock.advance(by: .seconds(10))
                if stop == .renewThenExpire {
                    try await waitUntil(within: .seconds(3)) { clock.pendingSleeps == 1 || !vetoAtStop.values.isEmpty }
                    XCTAssertTrue(vetoAtStop.values.isEmpty)
                    XCTAssertFalse(batch.downloadCheckFailed.isSet)
                    clock.advance(by: .seconds(50))
                }
            }
            try await waitUntil(within: .seconds(3)) { !vetoAtStop.values.isEmpty || returned.isSet }
            XCTAssertEqual(vetoAtStop.values, [stop != .cancel], "Neither REALPATH has failed")
            XCTAssertFalse(returned.isSet, "The outstanding first reply must still own its slot")
            release()
            do { try await task.value; XCTFail("Late success must not publish a file") }
            catch is CancellationError where stop == .cancel {}
            catch RemoteFileError.timedOut where stop != .cancel {}
            XCTAssertEqual(batch.downloadCheckFailed.isSet, stop != .cancel)
            XCTAssertEqual(clock.pendingSleeps, 0)
        }
    }

    func testDownloadMetadataRetainsTheDeadlineAndFirstFailureUntilEveryReplySettles() async throws {
        enum Fault: CaseIterable, Sendable { case beforeOpen, openedRoot, openedTarget, openedAttributes, moved }
        enum Stop: CaseIterable { case reply, cancel, expire }
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        for fault in Fault.allCases {
            for stop in Stop.allCases {
                let clock = ManualTransferClock(), closed = LockedCount(), failed = LockedFlag(), left = LockedTestFlag()
                let held = loop.makePromise(of: Void.self), released = LockedTestFlag()
                func release() {
                    if released.setOnce() { held.fail(TestFailure.channelClosed) }
                }
                let denied: EventLoopFuture<String> = loop.makeFailedFuture(RemoteFileError.permissionDenied)
                let rootDenied = fault == .beforeOpen || fault == .openedRoot
                let target: EventLoopFuture<String>
                switch fault {
                case .beforeOpen, .openedRoot: target = held.futureResult.map { "/root/file" }
                case .openedTarget: target = denied
                case .openedAttributes: target = loop.makeSucceededFuture("/root/file")
                case .moved: target = loop.makeSucceededFuture("/root/other")
                }
                let paths = SFTPRemoteFileService.DownloadPathRequests(
                    root: rootDenied ? denied : loop.makeSucceededFuture("/root"), target: target, failure: failed)
                let attributes: EventLoopFuture<SFTPFileAttributes>
                switch fault {
                case .beforeOpen, .openedRoot: attributes = loop.makeSucceededFuture(.none)
                case .openedTarget, .moved: attributes = held.futureResult.map { .none }
                case .openedAttributes: attributes = loop.makeFailedFuture(RemoteFileError.permissionDenied)
                }
                let task = Task<Void, Error> {
                    try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock, close: { closed.increment() }) { _ in
                        defer { _ = left.setOnce() }
                        if fault == .beforeOpen {
                            _ = try await paths.resolved()
                        } else {
                            do { _ = try await paths.checkedAttributes(attributes, root: "/root", path: "/root/file") }
                            catch {
                                // When both names are stable but FSTAT fails, the outstanding
                                // reply is the cleanup CLOSE on the already-open handle.
                                if fault == .openedAttributes { _ = try? await held.futureResult.get() }
                                throw error
                            }
                        }
                    }
                }
                defer { task.cancel(); release() }
                try await waitUntil(within: .seconds(3)) { (failed.isSet && clock.pendingSleeps > 0) || left.isSet }
                XCTAssertTrue(failed.isSet)
                XCTAssertFalse(left.isSet, "\(fault) released a file slot with an unanswered sibling")
                switch stop {
                case .reply: break
                case .cancel: task.cancel()
                case .expire: clock.advance(by: .seconds(60))
                }
                if stop != .reply {
                    try await waitUntil(within: .seconds(3)) { closed.value > 0 || left.isSet }
                    XCTAssertEqual(closed.value, 1)
                    XCTAssertFalse(left.isSet, "Requesting channel shutdown does not settle a pending response")
                }
                release()
                do { try await task.value; XCTFail("The failed checks must not publish a file") }
                catch is CancellationError where stop == .cancel {}
                catch RemoteFileError.timedOut where stop == .expire {}
                catch RemoteResourceError.outsideDocument where stop == .reply && fault == .moved {}
                catch RemoteFileError.permissionDenied where stop == .reply && fault != .moved {}
                XCTAssertTrue(left.isSet)
                XCTAssertEqual(closed.value, stop == .reply ? 0 : 1)
                XCTAssertEqual(clock.pendingSleeps, 0)
            }
        }
    }

    func testPositiveProgressAllowsTransferBeyondOriginalTotalBudget() async throws {
        let clock = ManualTransferClock(), transfer = ControlledTransfer(), closed = LockedCount()
        let task = Task {
            try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock, close: { closed.increment() }) {
                try await transfer.run($0)
            }
        }
        try await waitUntil { await transfer.isWaiting && clock.pendingSleeps > 0 }
        // Five real byte receipts over 250 virtual seconds pass the 180-second total a preview
        // gets. No wall-clock waiting and no periodic UI event can keep this timer alive.
        for _ in 0..<5 {
            clock.advance(by: .seconds(50))
            await transfer.receive(1)
            await Task.yield()
            XCTAssertEqual(closed.value, 0)
        }
        await transfer.finish(.success(5))
        let value = try await task.value
        XCTAssertEqual(value, 5)
        XCTAssertEqual(closed.value, 0)
        XCTAssertEqual(clock.pendingSleeps, 0)
    }

    func testQueueingExemptsOnlyTheWaitAndCannotReviveAnExpiredOpen() async throws {
        for late in [false, true] {
            let clock = ManualTransferClock(), transfer = ControlledTransfer(), closed = LockedCount()
            let admission = TransferAdmission(clock: clock)
            let task = Task {
                try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock, admission: admission,
                                                   close: { closed.increment() }) {
                    try await transfer.run($0)
                }
            }
            try await waitUntil { await transfer.isWaiting && clock.pendingSleeps > 0 }
            clock.advance(by: .seconds(late ? 60 : 59))
            admission.beginWaiting()
            if !late {
                clock.advance(by: .seconds(150))
                try await waitUntil { clock.pendingSleeps > 0 || closed.value > 0 }
                XCTAssertEqual(closed.value, 0)
                admission.endWaiting()
                clock.advance(by: .seconds(59))
                XCTAssertEqual(closed.value, 0)
                clock.advance(by: .seconds(1))
            }
            try await waitUntil { closed.value == 1 }
            await transfer.finish(.success(0))
            do { _ = try await task.value; XCTFail("A silent OPEN must time out") }
            catch RemoteFileError.timedOut {}
            XCTAssertEqual(clock.pendingSleeps, 0)
        }
    }

    func testIdleDeadlineClosesAndWaitsForOperationToDrain() async throws {
        let clock = ManualTransferClock(), transfer = ControlledTransfer(), closed = LockedCount(), returned = LockedCount()
        let task = Task {
            defer { returned.increment() }
            return try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock, close: { closed.increment() }) {
                try await transfer.run($0)
            }
        }
        try await waitUntil { await transfer.isWaiting && clock.pendingSleeps > 0 }
        clock.advance(by: .seconds(60))
        try await waitUntil { closed.value == 1 }
        XCTAssertEqual(returned.value, 0, "The caller must retain its transfer slot while cancelled work drains")
        await transfer.finish(.failure(TestFailure.channelClosed))
        do { _ = try await task.value; XCTFail("Idle transfer must time out") }
        catch { guard case RemoteFileError.timedOut = error else { return XCTFail("Expected idle timeout, got \(error)") } }
        XCTAssertEqual(closed.value, 1)
        XCTAssertEqual(clock.pendingSleeps, 0)
    }

    func testRejectedUploadKeepsItsSlotAndDeadlineUntilItsOwnProbesSettle() async throws {
        enum End: CaseIterable { case replies, cancel, timeout }
        for end in End.allCases {
            let clock = ManualTransferClock(), socket = SocketControl(), closed = LockedCount()
            let file = TransferReplies(socket: socket, grace: .seconds(60))
            let peer = TransferReplies(socket: socket, grace: .seconds(60))
            // REALPATH was denied. STAT and both no-follow probes are still pending.
            for _ in 0..<4 { file.request(started: true) }
            file.request(started: false)
            var remaining = 3
            let returned = LockedTestFlag()
            let task = Task<Void, Error> {
                defer { _ = returned.setOnce() }
                try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock, close: {
                    closed.increment()
                    file.stop()
                }) { _ in
                    try await file.settling { () -> Void in throw RemoteFileError.permissionDenied }
                }
            }
            defer {
                task.cancel()
                for _ in 0..<remaining { file.request(started: false) }
            }
            try await waitUntil(within: .seconds(3)) { returned.isSet || (file.isDraining && clock.pendingSleeps == 1) }
            XCTAssertTrue(file.isDraining)
            let value = try await peer.settling {
                peer.request(started: true)
                peer.request(started: false)
                return 42
            }
            XCTAssertEqual(value, 42)
            for _ in 0..<2 { file.request(started: false); remaining -= 1 }
            XCTAssertTrue(file.isDraining)
            switch end {
            case .replies: break
            case .cancel: task.cancel()
            case .timeout: clock.advance(by: .seconds(60))
            }
            if end != .replies {
                try await waitUntil(within: .seconds(3)) { closed.value == 1 }
                // Asking for a close must not itself release a file slot.
                XCTAssertTrue(file.isDraining)
            }
            XCTAssertFalse(returned.isSet)
            file.request(started: false)
            remaining -= 1
            do { try await task.value; XCTFail("A denied upload cannot complete") }
            catch is CancellationError where end == .cancel {}
            catch RemoteFileError.timedOut where end == .timeout {}
            catch RemoteFileError.permissionDenied where end == .replies {}
            XCTAssertFalse(file.isDraining)
            XCTAssertEqual(closed.value, end == .replies ? 0 : 1)
            XCTAssertEqual(clock.pendingSleeps, 0)
        }
    }

    func testEmptyReadsAndLateBytesCannotExtendAnExpiredDeadline() async throws {
        let clock = ManualTransferClock(), transfer = ControlledTransfer(), closed = LockedCount()
        let task = Task {
            try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock, close: { closed.increment() }) {
                try await transfer.run($0)
            }
        }
        try await waitUntil { await transfer.isWaiting && clock.pendingSleeps > 0 }
        clock.advance(by: .seconds(50))
        await transfer.receive(0)
        await transfer.receive(-1)
        clock.advance(by: .seconds(10))
        await transfer.receive(1024)
        try await waitUntil { closed.value == 1 }
        await transfer.finish(.success(1024))
        do { _ = try await task.value; XCTFail("Empty reads and late data cannot revive the transfer") }
        catch { guard case RemoteFileError.timedOut = error else { return XCTFail("Expected idle timeout, got \(error)") } }
    }

    func testProgressMovesIdleDeadlineButSubsequentStallStillTimesOut() async throws {
        let clock = ManualTransferClock(), transfer = ControlledTransfer(), closed = LockedCount()
        let task = Task {
            try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock, close: { closed.increment() }) {
                try await transfer.run($0)
            }
        }
        try await waitUntil { await transfer.isWaiting && clock.pendingSleeps > 0 }
        clock.advance(by: .seconds(50)); await transfer.receive(1)
        clock.advance(by: .seconds(50))
        XCTAssertEqual(closed.value, 0)
        clock.advance(by: .seconds(10))
        try await waitUntil { closed.value == 1 }
        await transfer.finish(.failure(TestFailure.channelClosed))
        do { _ = try await task.value; XCTFail("A stalled transfer must expire after its last byte") }
        catch { guard case RemoteFileError.timedOut = error else { return XCTFail("Expected idle timeout, got \(error)") } }
    }

    func testLaterLinksCannotOvertakeARenameAndCanShareAgainWhenItLeaves() async throws {
        for withdraw in [false, true] {
            let gate = UploadPublicationGate(), entered = LockedList<Int>()
            let initial = ListingGate(), rename = ListingGate(), links = ListingGate()
            func enter(_ id: Int, until release: ListingGate) -> Task<Void, Error> {
                Task {
                    try await gate.perform(exclusive: id == 1) { _ in
                        entered.add(id)
                        await release.wait()
                    }
                }
            }
            var jobs = [enter(0, until: initial)]
            do {
                try await waitUntil { entered.values == [0] }
                for id in 1...3 {
                    jobs.append(enter(id, until: id == 1 ? rename : links))
                    try await waitUntil(within: .seconds(3)) { await gate.waiterCount == id }
                }
                XCTAssertEqual(entered.values, [0])
                if withdraw {
                    // Removing the head waiter lets both links join the
                    // still active link, even though it hasn't left yet.
                    jobs[1].cancel()
                    do { try await jobs[1].value; XCTFail("The cancelled rename entered") }
                    catch is CancellationError {}
                } else {
                    await initial.open()
                    try await waitUntil(within: .seconds(3)) { entered.values == [0, 1] }
                    await rename.open()
                }
                try await waitUntil(within: .seconds(3)) { entered.values.count == (withdraw ? 3 : 4) }
                XCTAssertEqual(Set(entered.values.suffix(2)), [2, 3])
                await initial.open(); await links.open()
                for id in jobs.indices where id != 1 || !withdraw { try await jobs[id].value }
            } catch {
                for job in jobs { job.cancel() }
                await initial.open(); await rename.open(); await links.open()
                for job in jobs { _ = await job.result }
                throw error
            }
        }
    }

    func testPublicationWaitPreservesOnlyTheRemainingBudgetAndCannotReviveAnExpiredFile() async throws {
        for late in [false, true] {
            let clock = ManualTransferClock(), transfer = ControlledTransfer(), closed = LockedCount()
            let admission = TransferAdmission(clock: clock)
            let gate = UploadPublicationGate(), hold = ListingGate(), begin = ListingGate()
            let occupied = LockedTestFlag(), ready = LockedTestFlag()
            let owner = Task {
                try await gate.perform(exclusive: true) { _ in
                    _ = occupied.setOnce()
                    await hold.wait()
                }
            }
            let task = Task {
                try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock, admission: admission, close: { closed.increment() }) { activity in
                    _ = ready.setOnce()
                    await begin.wait()
                    return try await gate.perform(exclusive: false, activity: activity) { waited in
                        XCTAssertTrue(waited)
                        return try await transfer.run(activity)
                    }
                }
            }
            do {
                try await waitUntil { occupied.isSet && ready.isSet && clock.pendingSleeps > 0 }
                // An empty file can queue twice without a WRITE in between.
                admission.beginWaiting()
                clock.advance(by: .seconds(30))
                admission.endWaiting()
                // Leave the timer asleep for the late case. The queue must
                // reject an expired interval before the timer gets CPU time.
                clock.advance(by: .seconds(late ? 60 : 50), wake: !late)
                await begin.open()
                if late {
                    try await waitUntil(within: .seconds(3)) { closed.value == 1 }
                    let queued = await gate.waiterCount
                    XCTAssertEqual(queued, 0)
                } else {
                    try await waitUntil { await gate.waiterCount == 1 }
                    clock.advance(by: .seconds(300))
                    await hold.open()
                    try await waitUntil { await transfer.isWaiting && clock.pendingSleeps > 0 }
                    clock.advance(by: .seconds(9))
                    XCTAssertEqual(closed.value, 0)
                    clock.advance(by: .seconds(1))
                    try await waitUntil(within: .seconds(3)) { closed.value == 1 }
                    await transfer.finish(.success(0))
                }
                do { _ = try await task.value; XCTFail("A publisher cannot borrow a fresh budget") }
                catch RemoteFileError.timedOut {}
                XCTAssertEqual(clock.pendingSleeps, 0)
                await hold.open()
                try await owner.value
            } catch {
                task.cancel()
                await begin.open(); await hold.open()
                await transfer.finish(.failure(TestFailure.channelClosed))
                _ = await task.result; _ = await owner.result
                throw error
            }
        }
    }

    func testRepeatedSourceQueueWaitsPreserveOnlyTheUnusedWriterBudget() async throws {
        let clock = ManualTransferClock(), transfer = ControlledTransfer(), closed = LockedCount()
        let events = LockedList<Bool>()
        let task = Task {
            try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock, close: { closed.increment() }) { activity in
                let observe = TransferQueueing.$observer.withValue({ events.add($0) }) { activity.queueObserver }
                for spent in [50, 4] {
                    clock.advance(by: .seconds(spent))
                    observe(true)
                    clock.advance(by: .seconds(300))
                    observe(false)
                }
                return try await transfer.run(activity)
            }
        }
        do {
            try await waitUntil { await transfer.isWaiting && clock.pendingSleeps > 0 }
            XCTAssertEqual(events.values, [true, false, true, false])
            clock.advance(by: .seconds(5))
            XCTAssertEqual(closed.value, 0)
            clock.advance(by: .seconds(1))
            try await waitUntil(within: .seconds(3)) { closed.value == 1 }
            await transfer.finish(.success(0))
            do { _ = try await task.value; XCTFail("Queueing replenished the writer's idle budget") }
            catch RemoteFileError.timedOut {}
            XCTAssertEqual(clock.pendingSleeps, 0)
        } catch {
            task.cancel()
            await transfer.finish(.failure(TestFailure.channelClosed))
            _ = await task.result
            throw error
        }
    }

    func testCancellationClosesImmediatelyAndDrainsBeforeReturning() async throws {
        let clock = ManualTransferClock(), transfer = ControlledTransfer(), closed = LockedCount(), returned = LockedCount()
        let task = Task {
            defer { returned.increment() }
            return try await TransferIdleDeadline.run(idle: .seconds(60), clock: clock, close: { closed.increment() }) {
                try await transfer.run($0)
            }
        }
        try await waitUntil { await transfer.isWaiting && clock.pendingSleeps > 0 }
        task.cancel()
        try await waitUntil { closed.value == 1 }
        XCTAssertEqual(returned.value, 0)
        await transfer.finish(.success(1))
        do { _ = try await task.value; XCTFail("Cancellation must not publish late success") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(clock.pendingSleeps, 0)
    }
}

private enum TestFailure: Error { case waitTimedOut, channelClosed }

private actor ControlledTransfer {
    private var activity: TransferActivity?
    private var continuation: CheckedContinuation<Int, Error>?
    var isWaiting: Bool { continuation != nil }
    func run(_ activity: TransferActivity) async throws -> Int {
        self.activity = activity
        // Deliberately ignore task cancellation until the simulated channel drains.
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func receive(_ bytes: Int) { activity?.receivedBytes(bytes) }
    func finish(_ result: Result<Int, Error>) { continuation?.resume(with: result); continuation = nil }
}

/// A monotonic clock whose sleeps are driven entirely by the test. Timer cancellation
/// removes its continuation, so structured task-group teardown cannot leak a sleeper.
private final class ManualTransferClock: Clock, @unchecked Sendable {
    typealias Duration = Swift.Duration
    typealias Instant = ContinuousClock.Instant
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    private var sleepers: [UUID: (Instant, CheckedContinuation<Void, Error>)] = [:]
    private var cancelled: Set<UUID> = []
    var now: Instant { lock.lock(); defer { lock.unlock() }; return instant }
    var minimumResolution: Duration { .nanoseconds(1) }
    var pendingSleeps: Int { lock.lock(); defer { lock.unlock() }; return sleepers.count }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in install(id, deadline: deadline, continuation: continuation) }
        } onCancel: { self.cancel(id) }
    }
    private func install(_ id: UUID, deadline: Instant, continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if cancelled.remove(id) != nil { lock.unlock(); continuation.resume(throwing: CancellationError()) }
        else if instant >= deadline { lock.unlock(); continuation.resume() }
        else { sleepers[id] = (deadline, continuation); lock.unlock() }
    }
    private func cancel(_ id: UUID) {
        lock.lock()
        let continuation = sleepers.removeValue(forKey: id)?.1
        if continuation == nil { cancelled.insert(id) }
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }
    func advance(by duration: Duration, wake: Bool = true) {
        lock.lock()
        instant = instant.advanced(by: duration)
        guard wake else { lock.unlock(); return }
        let ready = sleepers.filter { $0.value.0 <= instant }
        for id in ready.keys { sleepers.removeValue(forKey: id) }
        lock.unlock()
        for value in ready.values { value.1.resume() }
    }
}
