import Foundation

/// Called once a managed transfer has opened the remote file, before any bytes are written:
/// the remote file's version (nil when the server reports no size or modification time) and
/// the byte offset the transfer continues from (zero for a fresh transfer).
typealias ManagedDownloadStartHandler = @Sendable (_ version: RemoteFileVersion?, _ offset: UInt64) async -> Void

/// Managed downloads may run for longer than a preview's total time budget, while still
/// closing their dedicated SSH channel if the server stops supplying bytes.
///
/// They can continue a partial local file. A transfer continues from the destination's current
/// length only while the remote file still has `resumeVersion`'s size and modification time and the
/// bytes just before that offset still match; otherwise the destination is truncated and the
/// transfer starts at byte zero.
///
/// Adjacent downloads given the same `batch` may share one channel while keeping their own idle
/// deadlines, version checks and canonical snapshot boundaries.
protocol ManagedRemoteFileDownloading: Sendable {
    func downloadManagedFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                             batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
    /// Saved index roots and paths must remain exact canonical names.
    func downloadManagedSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                                     batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                                     progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) async
}

/// A transport that can run several of the download queue's small files at once, on their batch's one channel.
///
/// Cancelling one leaves the others running: it stops asking, waits for its own replies and closes its own handle.
/// Each still has its own path and version checks. The idle deadline is the channel's: bytes arriving for any of
/// them count for all, since a server answers in turn and one file's first byte can wait behind the others'.
protocol OverlappedRemoteFileDownloading: ManagedRemoteFileDownloading {
    /// `canonical` is for saved index results, whose root and path must remain exact canonical names.
    func downloadOverlappedFile(profile: ConnectionProfile, path: String, root: String, canonical: Bool, destination: URL, limit: Int,
                                batch: SnapshotTransferBatch, started: @escaping ManagedDownloadStartHandler,
                                progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
}

extension ManagedRemoteFileDownloading {
    /// One file on a channel of its own.
    func downloadManagedFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                             resumeVersion: RemoteFileVersion? = nil, started: @escaping ManagedDownloadStartHandler = { _, _ in },
                             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await downloadManagedFile(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination, limit: limit,
                                      batch: nil, resumeVersion: resumeVersion, started: started, progress: progress)
    }
}

/// Time queued for a channel the file may not yet use is outside its idle budget.
/// A caller with its own timer, such as a copy's writer or `RemoteOriginalExporter`,
/// binds `observer` to exclude it too. Each local wait reports `true` on entry and
/// `false` on exit, including cancellation.
enum TransferQueueing {
    @TaskLocal static var observer: (@Sendable (_ waiting: Bool) -> Void)?
}

struct TransferActivity: Sendable {
    let receivedBytes: @Sendable (Int) -> Void
    /// False if the interval had already elapsed on entry to the queue.
    var setQueued: (@Sendable (_ waiting: Bool) -> Bool)? = nil
    static let ignored = TransferActivity(receivedBytes: { _ in })

    /// A copy's writer may already have an open handle when its reader
    /// queues. Report only this file's local waits to both deadlines.
    var queueObserver: @Sendable (Bool) -> Void {
        let enclosing = TransferQueueing.observer
        return { waiting in
            _ = setQueued?(waiting)
            enclosing?(waiting)
        }
    }
}

/// A shared channel open can have to queue once for already-admitted
/// directory users. Every file joining that open gets its own full interval
/// from release. An already silent open cannot be revived by joining a queue.
final class TransferAdmission<C: Clock>: @unchecked Sendable where C.Duration == Duration {
    private let lock = NSLock()
    private let clock: C
    private var queued: C.Instant?
    private var released: C.Instant?

    init(clock: C) { self.clock = clock }
    func beginWaiting() { lock.withLock { queued = clock.now } }
    func endWaiting() { lock.withLock { released = clock.now } }

    fileprivate func deadline(_ original: C.Instant, now: C.Instant, idle: Duration) -> C.Instant {
        lock.withLock {
            guard let queued, queued < original else { return original }
            // While queued, sleep at most one interval at a time. Releasing
            // the slot never moves the next deadline earlier than that sleep.
            return max(original, (released ?? now).advanced(by: idle))
        }
    }
}

enum TransferIdleDeadline {
    /// Structured children keep the caller occupied until the channel operation drains.
    /// Only positive byte receipts reset the deadline; status/progress UI updates do not.
    /// Signal expiry before requesting a close. Cancellation alone also closes, without this signal.
    static func run<C: Clock, T: Sendable>(idle: Duration, clock: C, admission: TransferAdmission<C>? = nil,
        timeoutFailure: LockedFlag? = nil,
        close: @escaping @Sendable () -> Void,
        operation: @escaping @Sendable (TransferActivity) async throws -> T) async throws -> T where C.Duration == Duration {
        precondition(idle > .zero)
        let state = IdleState(clock: clock, interval: idle, admission: admission)
        let activity = TransferActivity(receivedBytes: { state.received($0) }, setQueued: { state.setQueued($0) })
        let closeAfterTimeout: @Sendable () -> Void = {
            guard state.claimExpirationClose() else { return }
            timeoutFailure?.set()
            close()
        }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let value = try await withThrowingTaskGroup(of: T?.self) { group in
                    group.addTask {
                        defer { state.finish() }
                        return try await operation(activity)
                    }
                    group.addTask {
                        while let wait = state.nextWait {
                            switch wait {
                            case .deadline(let deadline):
                                try await clock.sleep(until: deadline, tolerance: nil)
                            case .queued(let turn):
                                try await withCheckedThrowingContinuation { turn.install($0) }
                            }
                            try Task.checkCancellation()
                            if state.expireIfIdle() {
                                closeAfterTimeout()
                                throw RemoteFileError.timedOut
                            }
                        }
                        return nil
                    }
                    defer { group.cancelAll() }
                    while let result = try await group.next() {
                        if let value = result { return value }
                    }
                    throw CancellationError()
                }
                try Task.checkCancellation()
                if state.didExpire { closeAfterTimeout(); throw RemoteFileError.timedOut }
                return value
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if state.didExpire { closeAfterTimeout(); throw RemoteFileError.timedOut }
                throw error
            }
        } onCancel: { close() }
    }
}

private final class IdleState<C: Clock>: @unchecked Sendable where C.Duration == Duration {
    private let lock = NSLock()
    private let clock: C
    private let interval: Duration
    private var admission: TransferAdmission<C>?
    private var deadline: C.Instant
    private var queue: (turn: FirstOutcome<Void>, remaining: Duration)?
    private var finished = false
    private var expired = false
    private var expirationCloseClaimed = false

    init(clock: C, interval: Duration, admission: TransferAdmission<C>?) {
        self.clock = clock; self.interval = interval; self.admission = admission
        deadline = clock.now.advanced(by: interval)
    }
    private func effectiveDeadline(at now: C.Instant) -> C.Instant {
        admission?.deadline(deadline, now: now, idle: interval) ?? deadline
    }
    enum Wait {
        case deadline(C.Instant)
        case queued(FirstOutcome<Void>)
    }
    var nextWait: Wait? {
        lock.lock(); defer { lock.unlock() }
        guard !finished, !expired else { return nil }
        if let queue { return .queued(queue.turn) }
        return .deadline(effectiveDeadline(at: clock.now))
    }
    /// Preserve the unused part of this file's interval. A queue can't revive
    /// an expired file, and joining it repeatedly never earns idle credit.
    func setQueued(_ waiting: Bool) -> Bool {
        if waiting {
            return lock.withLock {
                let now = clock.now
                // An empty upload may have waited for shared channel admission
                // without ever receiving a WRITE that superseded its first budget.
                let due = effectiveDeadline(at: now)
                guard !finished, !expired, queue == nil, now < due else { return false }
                admission = nil
                queue = (FirstOutcome<Void>(), now.duration(to: due))
                return true
            }
        }
        let turn = lock.withLock { () -> FirstOutcome<Void>? in
            guard let queue else { return nil }
            deadline = clock.now.advanced(by: queue.remaining)
            self.queue = nil
            return queue.turn
        }
        turn?.resolve(.success(()))
        return true
    }
    var didExpire: Bool {
        lock.lock(); defer { lock.unlock() }
        return expired
    }
    func received(_ bytes: Int) {
        guard bytes > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        let now = clock.now
        // A late packet cannot revive a channel whose idle budget already elapsed,
        // including when the timer task has not yet been scheduled.
        guard !finished, !expired, queue == nil, now < effectiveDeadline(at: now) else { return }
        admission = nil // A byte receipt supersedes the initial channel budget.
        deadline = now.advanced(by: interval)
    }
    func expireIfIdle() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = clock.now
        guard !finished, !expired, queue == nil, now >= effectiveDeadline(at: now) else { return false }
        expired = true
        return true
    }
    func finish() {
        lock.lock(); defer { lock.unlock() }
        // Preserve an elapsed deadline even if the worker wins the scheduling race.
        let now = clock.now
        if !finished, now >= effectiveDeadline(at: now) { expired = true }
        finished = true
    }
    func claimExpirationClose() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard expired, !expirationCloseClaimed else { return false }
        expirationCloseClaimed = true
        return true
    }
}
