#if os(iOS)
import BackgroundTasks
import RemoteFilesCore
import UIKit

/// What the coordinator asks of either transfer queue. Small files running side by side
/// count as one transfer, identified by the first, until the last one finishes.
@MainActor protocol BackgroundTransferQueue: AnyObject {
    var isForeground: Bool { get }
    var activeID: UUID? { get }
    /// The transfer `id` if it is running now, for the system's progress display.
    func runningTransfer(_ id: UUID) -> BackgroundTransferProgress?
    func transferSucceeded(_ id: UUID) -> Bool
    /// Marks what is pending interrupted, tells the transfer under way to stop and saves the list, all
    /// before it returns; the task returned is the connection closing and the worker draining.
    @discardableResult func interruptNow(reason: String) -> Task<Void, Never>
    /// Words for this queue's status lines: "download", "downloading" and "Downloads".
    var wording: (one: String, doing: String, all: String) { get }
}

struct BackgroundTransferProgress {
    let title: String
    let detail: String
    let completed: UInt64
    let total: UInt64
    /// What is still to be moved, where the file's size is known.
    let remaining: UInt64?
}

extension DownloadManager: BackgroundTransferQueue {
    func runningTransfer(_ id: UUID) -> BackgroundTransferProgress? {
        let group = group(startedBy: id).filter { $0.state == .downloading || $0.retainsDownloadedBytes }
        let running = group.filter { $0.state == .downloading }
        guard !running.isEmpty else { return nil }
        let received = group.reduce(UInt64(0)) { $0 + $1.receivedBytes }
        // Only a file alone can be of unknown size.
        let expected = group.contains { $0.expectedBytes == nil } ? nil : group.reduce(UInt64(0)) { $0 + ($1.expectedBytes ?? 0) }
        return .init(title: running.count == 1 ? "Downloading file" : "Downloading \(running.count) files",
                     detail: DownloadProgress(receivedBytes: received, totalBytes: expected).sizeLabel(), completed: received,
                     total: expected ?? UInt64(DownloadManager.maximumFileBytes),
                     remaining: expected.map { $0 > received ? $0 - received : 0 })
    }
    /// A download whose bytes have all arrived has done what its task was for. On a locked device the file
    /// can't yet be secured, and the row waits for the unlock to say completed, but iOS is not told that the
    /// transfer failed. Of files side by side, one that was paused or cancelled doesn't make the others a failure.
    func transferSucceeded(_ id: UUID) -> Bool {
        let kept = group(startedBy: id).filter { $0.state != .paused && $0.state != .cancelled }
        return !kept.isEmpty && kept.allSatisfy(\.retainsDownloadedBytes)
    }
    var wording: (one: String, doing: String, all: String) { ("download", "downloading", "Downloads") }
}

extension TransferManager: BackgroundTransferQueue {
    func runningTransfer(_ id: UUID) -> BackgroundTransferProgress? {
        let members = group(startedBy: id).filter { $0.state == .transferring || $0.state == .completed }
        let running = members.filter { $0.state == .transferring }
        guard let first = running.first else { return nil }
        let title: String
        if first.isCopy { title = running.count == 1 ? "Copying file" : "Copying \(running.count) files" }
        else { title = running.count == 1 ? "Uploading file" : "Uploading \(running.count) files" }
        // Include finished files so the rate doesn't start over as peers take their final names.
        let sent = members.reduce(UInt64(0)) { $0 + $1.sentBytes }
        let total = members.contains { $0.expectedBytes == nil } ? nil : members.reduce(UInt64(0)) { $0 + ($1.expectedBytes ?? 0) }
        return .init(title: title, detail: DownloadProgress(receivedBytes: sent, totalBytes: total).transferLabel(),
                     completed: sent, total: total ?? max(sent, 1), remaining: total.map { $0 > sent ? $0 - sent : 0 })
    }
    func transferSucceeded(_ id: UUID) -> Bool {
        let kept = group(startedBy: id).filter { $0.state != .paused && $0.state != .cancelled }
        return !kept.isEmpty && kept.allSatisfy { $0.state == .completed }
    }
    var wording: (one: String, doing: String, all: String) { ("transfer", "transferring", "Transfers") }
}

/// Each request describes one foreground-initiated SSH transfer. iOS owns its visible progress and cancel
/// UI and may expire it; it never relaunches SSH silently.
///
/// iOS shows a continued processing task for as long as it runs and for some seconds after, on an iPad as a
/// banner over a folder's title and buttons. So a transfer that will be over in a moment asks for none and
/// holds the short time iOS gives any app leaving the screen. A larger one, or one of unknown size, asks as
/// it starts, because iOS refuses a request made once the screen has begun to lock. A short transfer that
/// turns out slow asks then. One caught by a lock before iOS has handed it a task has only the short time,
/// and is interrupted when that runs out (docs/TRANSFERS.md).
@MainActor @Observable
final class BackgroundDownloadCoordinator {
    private static var coordinators: [ObjectIdentifier: BackgroundDownloadCoordinator] = [:]
    static func shared(for queue: any BackgroundTransferQueue) -> BackgroundDownloadCoordinator {
        let key = ObjectIdentifier(queue)
        if let value = coordinators[key] { return value }
        let value = BackgroundDownloadCoordinator(wording: queue.wording); coordinators[key] = value; return value
    }
    /// What the queue's screen says of the background. It speaks of the transfer under way, and goes back to
    /// `idle` as that ends, unless iOS ended it, which stays said until the next transfer starts.
    private(set) var status: String
    private var idle: String { "\(wording.all) continue while the app is open." }
    private let wording: (one: String, doing: String, all: String)
    private var requestIdentifier: String?
    private var transferID: UUID?
    private var backgroundTask: BGContinuedProcessingTask?
    private weak var queue: (any BackgroundTransferQueue)?
    private var shortTime: UIBackgroundTaskIdentifier?
    // A row can run again under the same UUID, and iOS can recycle the short-time identifier.
    private var shortTimeGeneration: UInt64 = 0
    private var slowWatch: Task<Void, Never>?
    var canContinue: Bool { backgroundTask != nil || shortTime != nil }
    /// Only a granted continued processing task survives when no real window remains open in the
    /// foreground (for example entering Demo in the last window, where short time would never expire).
    /// When the app itself is already backgrounded, short background time still expires normally.
    func canContinueWithoutWindow(inBackground: Bool = UIApplication.shared.applicationState == .background) -> Bool {
        backgroundTask != nil || (canContinue && inBackground)
    }

    /// A transfer with less than this left holds the short time and asks for no task as it starts. This and the
    /// next two are choices, not measurements.
    static let shortBytes: UInt64 = 8 * 1024 * 1024
    /// How near its end a short transfer must be, at the rate it has kept, to go on without a task.
    static let nearlyDone: TimeInterval = 10
    /// How long a short transfer runs before it is looked at, and between looks.
    static let grace: Duration = .seconds(2)
    /// Time as the looks see it. Replaced in tests.
    @ObservationIgnored var pause: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @ObservationIgnored var now: @MainActor () -> ContinuousClock.Instant = { .now }
    /// The short time iOS gives an app to finish work as it leaves the screen. Replaced in tests.
    @ObservationIgnored var beginShortTime: (_ name: String, _ expired: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier = { name, expired in
        UIApplication.shared.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { expired() } }
    }
    @ObservationIgnored var endShortTime: (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
    /// Told of each continued processing task asked for. Set in tests.
    @ObservationIgnored var askedForTask: ((UUID) -> Void)?

    init(wording: (one: String, doing: String, all: String) = ("download", "downloading", "Downloads")) {
        self.wording = wording
        status = "\(wording.all) continue while the app is open."
        assert(status == idle)
    }

    func update(_ queue: any BackgroundTransferQueue) {
        self.queue = queue
        // A paused row gives up its background time immediately, even while the worker drains.
        if transferID != queue.activeID || transferID.map({ queue.runningTransfer($0) == nil }) == true {
            finish(success: transferID.map(queue.transferSucceeded) ?? false)
            guard queue.isForeground, let id = queue.activeID, let running = queue.runningTransfer(id) else { return }
            transferID = id
            // Even an immediate request is asynchronous. Cover a lock before its launch handler runs.
            shortTimeGeneration &+= 1
            let generation = shortTimeGeneration
            let held = beginShortTime("RemoteFiles " + wording.one) { [weak self] in
                guard self?.shortTimeGeneration == generation else { return }
                self?.shortTimeExpired(for: id)
            }
            if held != .invalid {
                shortTime = held
                status = "This \(wording.one) has a short time to finish in the background."
            }
            if shortTime != nil, let remaining = running.remaining, remaining < Self.shortBytes { watchShortTransfer(id, running) }
            else { requestTask(for: id, title: running.title) }
        }
        reportProgress()
    }

    /// For a transfer expected to be over in a moment: no task, so nothing for iOS to show. If it is still
    /// running after `grace` and not nearly done, it is slow, and asks for a task then.
    private func watchShortTransfer(_ id: UUID, _ running: BackgroundTransferProgress) {
        let pause = pause
        slowWatch = Task { [weak self, clock = now] in
            // The rate is the one kept since the last look, so a transfer that has stopped moving is slow.
            var looked = clock(), done = running.completed
            while true {
                do { try await pause(Self.grace) } catch { return }
                guard let self, !Task.isCancelled, self.transferID == id, self.requestIdentifier == nil else { return }
                guard let queue = self.queue, let now = queue.runningTransfer(id) else { continue }
                let seconds = max((clock() - looked) / .seconds(1), 0.001)
                let rate = Double(now.completed > done ? now.completed - done : 0) / seconds
                looked = clock(); done = now.completed
                // A request made while the app is away would be refused.
                guard queue.isForeground else { continue }
                if let left = now.remaining, rate > 0, Double(left) / rate < Self.nearlyDone { continue }
                self.requestTask(for: id, title: now.title)
                return
            }
        }
    }
    private func releaseShortTime() {
        slowWatch?.cancel(); slowWatch = nil
        if let held = shortTime { shortTime = nil; endShortTime(held) }
    }
    /// iOS is about to suspend the app with the transfer unfinished and no task to carry it, and may do so as
    /// soon as the short time is given back: the list is put right and saved first.
    private func shortTimeExpired(for id: UUID) {
        guard transferID == id, shortTime != nil else { return }
        guard backgroundTask == nil else { releaseShortTime(); return }
        queue?.interruptNow(reason: "iOS stopped this background transfer. Retry to continue.")
        finish(success: false)
        status = "iOS stopped the background transfer. Retry the interrupted \(wording.one) when ready."
    }

    private func requestTask(for id: UUID, title: String) {
        askedForTask?(id)
        // One permitted prefix covers every queue; see BGTaskSchedulerPermittedIdentifiers.
        let identifier = "dev.iris.RemoteFiles.download." + UUID().uuidString
        requestIdentifier = identifier
        let unavailable = "Background processing is unavailable. Keep the app open to finish \(wording.doing)."
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            guard let continued = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
            Task { @MainActor in
                guard let self, self.queue?.isForeground == true, self.requestIdentifier == identifier, self.queue?.activeID == id else {
                    continued.setTaskCompleted(success: false); return
                }
                self.backgroundTask = continued
                self.releaseShortTime()
                continued.expirationHandler = { [weak self] in
                    Task { @MainActor in await self?.expire(identifier: identifier) }
                }
                self.status = "This transfer can continue in the background. iOS may stop it if resources are needed."
                self.reportProgress()
            }
        }
        guard registered else { status = unavailable; return }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: "Preparing SSH transfer")
        request.strategy = .fail
        Task { [weak self] in
            do { try await BGTaskScheduler.shared.submitTaskRequest(request) }
            catch {
                guard self?.requestIdentifier == identifier else { return }
                self?.status = unavailable
            }
        }
    }

    private func reportProgress() {
        guard let task = backgroundTask, let queue, let id = transferID, let running = queue.runningTransfer(id) else { return }
        task.progress.totalUnitCount = Int64(clamping: running.total)
        task.progress.completedUnitCount = Int64(clamping: running.completed)
        task.updateTitle(running.title, subtitle: running.detail)
    }
    private func expire(identifier: String) async {
        guard requestIdentifier == identifier, let task = backgroundTask else { return }
        // Draining publishes queue changes and can start another transfer. Its finish must not
        // complete this task early, nor may this expiration finish the new transfer.
        backgroundTask = nil; requestIdentifier = nil
        await interruptForExpiration { task.setTaskCompleted(success: false) }
    }

    func interruptForExpiration(grace: Duration = .seconds(1), complete: () -> Void) async {
        let draining = queue?.interruptNow(reason: "iOS stopped this background transfer. Retry to continue.")
        finish(success: false)
        status = "iOS stopped the background transfer. Retry the interrupted \(wording.one) when ready."
        defer { complete() }
        guard let draining else { return }
        // A socket can stall. A task group would wait for its cancelled child to finish awaiting
        // the worker too, so let the worker finish independently if the grace period runs out.
        let (done, signal) = AsyncStream<Void>.makeStream()
        Task { await draining.value; signal.finish() }
        let timeout = Task { try? await Task.sleep(for: grace); signal.finish() }
        for await _ in done {}
        timeout.cancel()
    }
    func finish(success: Bool) {
        releaseShortTime()
        if let identifier = requestIdentifier { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        if success, let task = backgroundTask { task.progress.completedUnitCount = task.progress.totalUnitCount }
        backgroundTask?.setTaskCompleted(success: success)
        if transferID != nil { status = idle }
        backgroundTask = nil; requestIdentifier = nil; transferID = nil
    }
}
#endif
