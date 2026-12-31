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

/// Time a transfer spends queued for a channel it may not use yet, such as a folder save's file waiting while
/// browsing has back the slot it lent, is not idle: the transport's own idle deadline starts once the wait is
/// over. A caller timing the transfer itself, as `RemoteOriginalExporter` does, binds `observer` to leave the
/// wait out too. The transport calls it with `true` as the wait begins and `false` as it ends.
enum TransferQueueing {
    @TaskLocal static var observer: (@Sendable (_ waiting: Bool) -> Void)?
}

struct TransferActivity: Sendable {
    let receivedBytes: @Sendable (Int) -> Void
    /// Returns a release action for an actual wait behind another publisher.
    var pauseForPublication: (@Sendable () throws -> (@Sendable () -> Void))? = nil
    static let ignored = TransferActivity(receivedBytes: { _ in })
}

enum TransferIdleDeadline {
    /// Structured children keep the caller occupied until the channel operation drains.
    /// Only positive byte receipts reset the deadline; status/progress UI updates do not.
    static func run<C: Clock, T: Sendable>(idle: Duration, clock: C,
        close: @escaping @Sendable () -> Void,
        operation: @escaping @Sendable (TransferActivity) async throws -> T) async throws -> T where C.Duration == Duration {
        precondition(idle > .zero)
        let state = IdleState(clock: clock, interval: idle)
        let activity = TransferActivity(receivedBytes: { state.received($0) },
                                        pauseForPublication: { try state.pauseForPublication() })
        let closeAfterTimeout: @Sendable () -> Void = {
            if state.claimExpirationClose() { close() }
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
                            case .publication(let turn):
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
    private var deadline: C.Instant
    private var publication: FirstOutcome<Void>?
    private var finished = false
    private var expired = false
    private var expirationCloseClaimed = false

    init(clock: C, interval: Duration) {
        self.clock = clock; self.interval = interval
        deadline = clock.now.advanced(by: interval)
    }
    enum Wait {
        case deadline(C.Instant)
        case publication(FirstOutcome<Void>)
    }
    var nextWait: Wait? {
        lock.lock(); defer { lock.unlock() }
        guard !finished, !expired else { return nil }
        if let publication { return .publication(publication) }
        return .deadline(deadline)
    }
    /// Preserve the unused part of this file's interval. A queue can't revive
    /// an expired file, and joining it repeatedly never earns idle credit.
    func pauseForPublication() throws -> @Sendable () -> Void {
        let turn = FirstOutcome<Void>()
        let remaining = try lock.withLock {
            let now = clock.now
            guard !finished, !expired, now < deadline else { throw RemoteFileError.timedOut }
            publication = turn
            return now.duration(to: deadline)
        }
        return {
            self.lock.withLock {
                self.deadline = self.clock.now.advanced(by: remaining)
                self.publication = nil
            }
            turn.resolve(.success(()))
        }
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
        guard !finished, !expired, now < deadline else { return }
        deadline = now.advanced(by: interval)
    }
    func expireIfIdle() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !finished, !expired, publication == nil, clock.now >= deadline else { return false }
        expired = true
        return true
    }
    func finish() {
        lock.lock(); defer { lock.unlock() }
        // Preserve an elapsed deadline even if the worker wins the scheduling race.
        if !finished, clock.now >= deadline { expired = true }
        finished = true
    }
    func claimExpirationClose() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard expired, !expirationCloseClaimed else { return false }
        expirationCloseClaimed = true
        return true
    }
}
