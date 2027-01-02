import Darwin
import Foundation
import os

/// Root probes, or a retried download's first file, time the route. A fresh
/// job may start wide on a distant one, and a retry always starts at the
/// ordinary width. Both then follow the delay of their own small READs or
/// WRITEs: wider while they come straight back and narrower once they queue.
/// Neither grows past the files that would all start well within the idle limit.
struct FolderFileWindow {
    static let ordinary = 32
    // At most 128 active publication intents and one file fewer than a
    // completion batch fit the journal's recovery limit of 160. No upload may
    // be wider than this.
    static let maximum = 128
    static let distantFiles = 100
    private static let capacitySteps = [192, 256, 384, 512]
    private(set) var files = FolderFileWindow.ordinary
    private(set) var bytes: UInt64 = 1 << 20
    private(set) var configured = false
    private var latency: Duration?
    private var smallLimit: UInt64 = .max
    private var ordinaryOnly = 0
    private var widened = false
    private var uploading = false
    /// The width an upload first grew from. A full window of it met no refusal.
    private var proven: Int?
    private var queueing: Queueing?
    private var refillsHeld = false
    private var unchecked = 0
    private let capacity: @Sendable () -> Int
    private let clock: @Sendable () -> ContinuousClock.Instant
    let activity: Activity
    private(set) var expanded = false
    var adaptive: Bool { queueing != nil }

    /// The attempt before may have failed because its window was too wide for the server.
    private let restoring: Bool

    init(fixed: (files: Int, bytes: Int)? = nil, restoring: Bool = false, grows: Bool = true, activity: Activity = .shared,
         clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, capacity: (@Sendable () -> Int)? = nil) {
        self.clock = clock
        self.restoring = restoring
        self.activity = activity
        self.capacity = capacity ?? { FolderFileWindow.localCapacity() }
        if let fixed {
            precondition((1...Self.maximum).contains(fixed.files) && (1...(4 << 20)).contains(fixed.bytes))
            files = fixed.files
            bytes = UInt64(fixed.bytes)
            configured = true
        } else if grows {
            queueing = Queueing()
        }
    }

    /// `first` is a file already in flight, admitted before these limits applied.
    mutating func configure(_ sample: FolderTransferTiming.Sample?, direction: FolderTransfer.Direction,
                            first: (size: UInt64, resume: Bool)? = nil) {
        guard !configured else { return }
        configured = true
        uploading = direction == .upload
        defer { if latency == nil { queueing = nil } }
        guard let sample, adaptive else { return }
        let shortest = min(sample.lookup, sample.followUp)
        let spread = max(sample.lookup, sample.followUp) - shortest
        // Require delay on both the short lookup and its dependent operation.
        // An isolated slow listing or lookup cannot qualify.
        let steady = shortest >= .milliseconds(30) && spread <= min(.milliseconds(40), shortest / 4)
        // The first page or marker also carries the server's work on the folder.
        // A window that times its own files can start narrow and earn the rest.
        // Under 10 ms, half a round trip of queue is too small to tell from jitter.
        let earns = shortest >= .milliseconds(10)
        guard shortest <= .seconds(1), steady || earns else { return }
        latency = shortest
        queueing?.base = shortest
        if uploading { queueing?.slowPublication = nil }
        if steady, !restoring { files = shortest >= .milliseconds(100) ? Self.distantFiles : 64 }
        // Extra slots require a whole cohort of small, fresh files. At most
        // 800 KiB GET or 100 KiB PUT, with no increase to the ordinary 1 MiB.
        smallLimit = direction == .upload ? 1024 : 8192
        // `finish` will take it off this count.
        if let first, first.resume || first.size > smallLimit { ordinaryOnly = 1 }
    }

    mutating func discovered(files: Int) { queueing?.listed = files }

    mutating func admit(size: UInt64, resume: Bool, active: Int, reserved: UInt64) -> Bool {
        guard peakDuringDrain == nil else { return false }
        queueing?.active = active
        if adaptive, files > Self.distantFiles, !activity.alone { files = Self.distantFiles }
        // Empty files have no READ to time, so they never reach a decision.
        if adaptive, files > Self.distantFiles, unchecked >= 128 { limitToCapacity() }
        // Only a file that can end a measurement of the route is held back by it.
        let limit = size > 0 && size <= smallLimit && !resume ? limit : files
        guard active < (refillsHeld && adaptive ? min(limit, Self.ordinary) : limit),
              active == 0 || (size <= bytes && reserved <= bytes - size) else { return false }
        // The checked-size reader may issue a one-byte EOF probe alongside
        // each READ. Keep those reservations through CLOSE, even on backoff.
        if expanded, active > 0, reserved + size + UInt64(active + 1) > bytes { return false }
        let restricted = latency != nil && (resume || size > smallLimit)
        if active >= Self.ordinary, latency != nil {
            guard ordinaryOnly == 0, !restricted else { return false }
            widened = true
        }
        if restricted { ordinaryOnly += 1 }
        queueing?.active = active + 1
        unchecked += 1
        return true
    }

    /// The earned width, or less while the bare round trip is measured again.
    private var limit: Int { min(files, queueing?.narrow ?? files) }

    private mutating func limitToCapacity() {
        unchecked = 0
        files = min(files, max(Self.distantFiles, capacity()), uploading ? Self.maximum : .max)
    }

    private enum Report {
        /// `active` is nil for a READ that says nothing about the window.
        case opened(ContinuousClock.Instant, active: Int?, wait: Duration)
        case received(ContinuousClock.Instant)
    }
    private var reports: [UUID: Report] = [:]
    private var starts: [UUID: ContinuousClock.Instant] = [:]
    private var awaitingPayload = 0
    private var mostOpen = 0
    private var peakDuringDrain: Int?
    var draining: Bool { peakDuringDrain != nil }

    /// Call once the file is admitted. The delay of a READ leaves out the time its OPEN took.
    mutating func started(_ id: UUID, at instant: ContinuousClock.Instant? = nil) {
        if adaptive { starts[id] = instant ?? clock() }
    }

    mutating func observe(_ progress: DownloadProgress, id: UUID, size: UInt64, at instant: ContinuousClock.Instant? = nil) {
        let now = instant ?? clock()
        switch reports[id] {
        case nil:
            guard progress.receivedBytes == 0, !progress.isComplete, progress.totalBytes == size else {
                reports[id] = .received(now)
                return
            }
            // A larger file's own bytes delay every READ beside it, and a
            // window still draining to a new width tells us about the old one.
            var active = queueing?.active
            if size > smallLimit || ordinaryOnly > 0 || active ?? 0 > limit { active = nil }
            reports[id] = .opened(now, active: active, wait: starts[id]?.duration(to: now) ?? .zero)
            awaitingPayload += 1
            mostOpen = max(mostOpen, awaitingPayload)
            if let peak = peakDuringDrain { peakDuringDrain = max(peak, awaitingPayload) }
        case .opened(let start, let active, let wait)?:
            guard progress.receivedBytes > 0 || progress.isComplete else { return }
            reports[id] = .received(now)
            awaitingPayload -= 1
            guard let latency, size <= smallLimit, progress.receivedBytes > 0, !progress.isComplete else { return }
            // The initial report precedes the READ or WRITE, so this is one
            // round trip and any wait behind other requests.
            let delay = start.duration(to: now)
            if adaptive {
                guard let active, progress.receivedBytes == size else { return }
                if queueing?.add(delay, active: active, opened: start, wait: wait) == true { decide(at: now) }
            } else if uploading, peakDuringDrain != nil {
                // The window that was too wide says nothing about the next one.
            } else if delay > latency + min(.milliseconds(40), latency / 4) || delay < latency / 2 {
                // No outstanding file loses its slot or its reserved bytes.
                backOff()
            }
        case .received(let start)?:
            // A larger file was still sending after its first report.
            if uploading, size <= smallLimit, progress.isComplete { queueing?.published(after: start.duration(to: now)) }
        }
    }

    private mutating func decide(at now: ContinuousClock.Instant) {
        guard let late = queueing?.late else { return }
        // An unanswered READ has already waited this long. One stuck file
        // cannot move the median, but a silent server can.
        let unanswered = reports.values.compactMap { report -> Duration? in
            guard case .opened(let start, .some, _) = report, start.duration(to: now) > late else { return nil }
            return start.duration(to: now)
        }
        let before = files
        files = queueing?.decide(files: files, unanswered: unanswered, at: now) ?? files
        if uploading, files > before, proven == nil { proven = before }
        guard files > Self.distantFiles else { return }
        if (queueing?.listed ?? 0) >= 512, activity.alone { limitToCapacity() } else { files = Self.distantFiles }
        if files > Self.distantFiles, !uploading { expanded = true }
    }

    mutating func finish(_ id: UUID, size: UInt64, resume: Bool) {
        starts.removeValue(forKey: id)
        if case .opened? = reports.removeValue(forKey: id) { awaitingPayload -= 1 }
        if latency != nil && (resume || size > smallLimit) { ordinaryOnly -= 1 }
        if let active = queueing?.active { queueing?.active = max(0, active - 1) }
    }

    /// One bad file says nothing lasting about the connection. If the server
    /// is in trouble, the delay of the other files shows it. An upload retries
    /// a refused OPEN only once, so there fewer files should meet the refusal.
    mutating func fileFailed(lasting: Bool) {
        if lasting || uploading || !adaptive { backOff() }
    }

    /// Keep refills to the ordinary window while a file whose check failed
    /// still waits for its other replies. The earned width is kept for later.
    mutating func holdRefills(_ failing: Bool) {
        if failing { fileFailed(lasting: false) }
        refillsHeld = failing
    }

    fileprivate mutating func stopExpanding() {
        guard adaptive else { return }
        queueing = nil
        files = min(files, Self.distantFiles)
    }

    mutating func backOff() {
        stopExpanding()
        guard latency != nil else { return }
        files = min(files, Self.ordinary)
        ordinaryOnly = 0
        latency = nil
    }

    /// Called only for the transport's typed refusal of an OPEN. Even a
    /// zero-byte progress callback means that the file already opened.
    mutating func deferOpen(_ id: UUID, retried: Bool) -> Bool {
        guard files > 1, reports[id] == nil else { return false }
        // Every upload is given the ordinary window. If it has not been wider
        // since the last drain, or this file already waited for the others,
        // the refusal is not about too many open files.
        if uploading, retried || !widened { return false }
        stopExpanding()
        if retried {
            files = 1
            widened = false
            return false
        }
        if peakDuringDrain == nil { peakDuringDrain = awaitingPayload }
        return true
    }

    mutating func drained() {
        if uploading {
            // Go back to what the upload would have been without growing. If
            // even that was too much, the ordinary window is still proven.
            // Otherwise count the most files open together at any time: larger
            // files may leave only one or two open around this refusal.
            files = min(files, proven ?? min(Self.ordinary, max(1, mostOpen)))
            if proven != nil { proven = Self.ordinary }
        } else {
            // A server that accepted an ordinary window need not pay for a
            // serial retry of the whole tree after rejecting the extra handles.
            // Count only peers known to be open together around this refusal.
            files = widened ? min(Self.ordinary, max(1, peakDuringDrain ?? 0)) : 1
            latency = nil
        }
        widened = false
        peakDuringDrain = nil
    }
}

extension FolderFileWindow {
    /// How long small READs or WRITEs wait beyond one bare round trip. Files in flight
    /// divided by round trip is throughput, so one measurement of the wait
    /// gives the width that would leave only the wait we allow.
    private struct Queueing {
        var listed = 0
        var active = 0
        /// The round trip with nothing queued.
        var base = Duration.zero
        private var since: ContinuousClock.Instant?
        private var delays: [Duration] = []
        /// From each of those files' admission to its READ or WRITE.
        private var waits: [Duration] = []
        private var used = 0
        private var doubling = true
        private var unseen = 0
        private var unclear = 0
        private var patience = 2
        private var last = (median: Duration.zero, width: 0)
        /// How far above the fastest reply the route's own variation puts an ordinary one.
        private var spread = Duration.zero
        /// Nil until an upload has published a file. It may not widen before.
        var slowPublication: Bool? = false
        /// Fewer files than the width, for one decision that measures the route.
        private(set) var narrow: Int?

        /// Other people browsing the same server wait behind our queue too.
        /// Add at most half a round trip to each of theirs, and at most 40 ms,
        /// beyond what the route itself varies.
        private var allowance: Duration { min(.milliseconds(40), base / 2) }
        var late: Duration { base + spread + allowance }
        /// The most variation to believe. A longer wait is an overload.
        private let mostSpread = Duration.milliseconds(80)

        /// True once there are enough replies for a decision.
        mutating func add(_ delay: Duration, active: Int, opened: ContinuousClock.Instant, wait: Duration) -> Bool {
            if let since, opened < since { return false }
            delays.append(delay)
            waits.append(wait)
            used += active
            return delays.count >= max(16, self.active / 2)
        }

        /// Files uploaded together also publish together, after their WRITEs, so
        /// no WRITE waits behind a slow HARDLINK. That costs no throughput, but
        /// everything after a file's last WRITE shares one 60 s idle limit.
        mutating func published(after wait: Duration) {
            slowPublication = slowPublication == true || wait > .seconds(10)
        }

        mutating func decide(files: Int, unanswered: [Duration], at now: ContinuousClock.Instant) -> Int {
            let width = used / delays.count
            waits.sort()
            let wait = waits[waits.count / 2]
            waits.removeAll(keepingCapacity: true)
            delays += unanswered
            delays.sort()
            let fastest = delays[0], middle = delays[delays.count / 2]
            delays.removeAll(keepingCapacity: true)
            used = 0
            // The floor only keeps an instant reply out of the division below.
            base = max(.milliseconds(1), narrow == nil ? min(base, fastest) : fastest)
            // A file looks up its path, opens and checks before its READ, and an
            // upload does no more before its WRITE. Wait those three round trips
            // for files admitted at the new width.
            since = now + base * 3
            guard narrow == nil else {
                narrow = nil
                // Above its starting width the window may already fit the route.
                doubling = files <= FolderFileWindow.distantFiles
                // Our own queue halves with the files in flight, and an uneven
                // route does not. Something else may have kept them the same.
                if width * 4 <= last.width * 3 { spread = min(mostSpread, max(.zero, middle * 2 - last.median - base)) }
                return files
            }
            if slowPublication == true {
                slowPublication = false
                doubling = false
                return max(FolderFileWindow.ordinary, files / 2)
            }
            let median = max(base, middle)
            last = (median, width)
            spread = min(spread, median - base)
            let clear = median <= base + spread + allowance / 2
            unseen = fastest > base + allowance / 2 ? unseen + 1 : 0
            unclear = clear || median > base + mostSpread + allowance ? 0 : unclear + 1
            if unseen == 8 || unclear == patience {
                // The route is longer or uneven, or our own queue never empties.
                // Half the width empties an allowed queue, so what is left is
                // the route. That holds below the ordinary width too. The next
                // decision restores the width. Eight decisions take many round
                // trips, so it costs little. The first comes sooner, as most
                // folders on an uneven route would be done by then.
                unseen = 0
                unclear = 0
                patience = 8
                narrow = files / 2
                return files
            }
            guard median <= late else {
                doubling = false
                return max(FolderFileWindow.ordinary, files / 2, Int(Double(min(files, width)) * (late / median)))
            }
            // Growth needs evidence from the width itself.
            guard slowPublication != nil, width * 4 >= files * 3 else { return files }
            defer { doubling = clear }
            let wider = clear && doubling ? files * 2 : Int((Double(files) * (late / median)).rounded(.up))
            // A server slow only to open files answers each READ at once. Its
            // queue of OPENs grows with the width, and no byte arrives meanwhile.
            guard wait > .zero else { return wider }
            return min(wider, max(files, Int(min(10_000, Double(width) * (.seconds(20) / wait)))))
        }
    }

    /// A manager serialises its own jobs. A second library in the same process
    /// must also prevent new speculative OPENs until the first job has drained.
    final class Activity: Sendable {
        static let shared = Activity()
        private let count = OSAllocatedUnfairLock(initialState: 0)
        func enter() { count.withLock { $0 += 1 } }
        func leave() { count.withLock { $0 -= 1 } }
        var alone: Bool { count.withLock { $0 == 1 } }
    }

    private static func localCapacity() -> Int {
        let process = ProcessInfo.processInfo
        guard !process.isLowPowerModeEnabled, process.thermalState == .nominal else { return 0 }
        return spareFiles()
    }

    static func spareFiles() -> Int {
        var limits = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limits) == 0 else { return 0 }
        func kernel(_ name: String) -> Int? {
            var value: Int32 = 0
            var length = MemoryLayout.size(ofValue: value)
            guard sysctlbyname(name, &value, &length, nil, 0) == 0,
                  length == MemoryLayout<Int32>.size, value > 0 else { return nil }
            return Int(value)
        }
        let perProcess = kernel("kern.maxfilesperproc")
        let raised = openFileLimit(limits, processLimit: perProcess) { wanted in
            var wanted = wanted
            return setrlimit(RLIMIT_NOFILE, &wanted) == 0
        }
        var limit = min(raised, sysconf(Int32(_SC_OPEN_MAX)))
        #if os(macOS)
        guard let processLimit = perProcess, let systemLimit = kernel("kern.maxfiles"),
              let systemUsed = kernel("kern.num_files") else { return 0 }
        limit = min(limit, processLimit, systemLimit - systemUsed)
        let mobileHeadroom: Int? = nil
        #else
        let mobileHeadroom: Int? = Int(clamping: os_proc_available_memory())
        #endif
        return capacity(limit: limit, mobileHeadroom: mobileHeadroom) { descriptor in
            fcntl(descriptor, F_GETFD) == -1 && errno == EBADF
        }
    }

    /// An app can start with a soft limit of 256, too few for a wide window.
    /// Stop at 1024, as select() cannot take a descriptor beyond that.
    static func openFileLimit(_ limits: rlimit, processLimit: Int?, raise: (rlimit) -> Bool) -> Int {
        var wanted = limits
        wanted.rlim_cur = min(1024, limits.rlim_max, rlim_t(processLimit ?? 0))
        guard wanted.rlim_cur > limits.rlim_cur, raise(wanted) else { return Int(clamping: limits.rlim_cur) }
        return Int(wanted.rlim_cur)
    }

    static func capacity(limit: Int, mobileHeadroom: Int?, unused: (Int32) -> Bool) -> Int {
        // A partial uses one descriptor, from verified OPEN through EOF.
        // Count only positively free slots in a bounded prefix. Charge the
        // whole cohort again, even peers already holding a descriptor.
        // Allow another folder's 100, download queue's 48, transfer queue's
        // 16 and 28 more for listing, journal and app activity.
        let reserve = 192
        guard limit >= 192 + reserve else { return 0 }
        if let mobileHeadroom, mobileHeadroom < 128 << 20 { return 0 }
        let ceiling = mobileHeadroom == nil ? 512 : 256
        var free = 0
        for fd in 0..<min(limit, 2 * ceiling + reserve) where unused(Int32(fd)) {
            free += 1
            if free == ceiling + reserve { return ceiling }
        }
        return capacitySteps.last { $0 <= ceiling && free >= $0 + reserve } ?? 0
    }
}

/// Each job has a single owner for its journal, independent of the UI and the
/// SSH event loop. File tasks and discovery share only a bounded wake-up signal.
/// The database, not an in-memory queue, absorbs wide or fast listings.
actor FolderTransferWorker {
    typealias Update = @Sendable (FolderTransfer, Bool) async throws -> Void
    /// Finished files share a commit. Until then the journal still counts them as unresolved.
    static let completionBatch = 32
    private var job: FolderTransfer
    private let locations: FolderLocal
    private let service: any FolderTransferService
    private let budget: UInt64
    private let available: @Sendable (URL) -> Int64?
    private let update: Update
    private let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var ledger: FolderLedger?
    private var database: FolderLedger {
        get throws {
            guard let ledger else { throw FolderLedger.Failure.closed }
            return ledger
        }
    }
    private var firstFailure: String?
    private var schedule: Task<Void, Never>?
    private var fatal: Error? {
        didSet {
            // The scheduler itself may be suspended in an attributes request.
            // Waking its event stream alone cannot cancel that request.
            if oldValue == nil, fatal != nil { schedule?.cancel() }
        }
    }
    private var discoveryStarted = false
    private var discoveryFinished = false
    private var walks = FolderWalkWindow()
    private var openingWalks = Set<UUID>()
    private let walkEvents = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var foldersWaiting = true
    /// Folders to ask for once more when every handle has closed.
    private var refusedFolders: [FolderMember] = []
    private var filesListed = 0
    private var filesTaken = 0
    private var lastUpdate: ContinuousClock.Instant?
    private var stagedSkips = 0
    private var skippedByPass: [UUID: Int] = [:]
    private var active: [UUID: UInt64] = [:]
    private var inFlight: UInt64 = 0
    private var credit: UInt64 = 0
    private var dirty: [FolderMember] = []
    private var downloads: [UUID: FolderDownloadAttempt] = [:]
    private let restored: Bool
    /// Files saved by earlier attempts do not count towards a large folder.
    private var finishedBefore = 0
    private var unrecordedDownloadChanges = Set<UUID>()
    private var intents: [(FolderMember, CheckedContinuation<Void, Error>)] = []
    private var intentTimer: Task<Void, Never>?
    private var uploadPhases: [UUID: FolderMember.State] = [:]
    /// The negative receipt is durable, but a permitted fallback is still
    /// part of the same attempt, or a refused OPEN may be tried again.
    /// Count it on failure or restart, never while the file can still finish
    /// normally.
    private var retryingPublication: Set<UUID> = []
    private var refused: [File] = []
    private var sizeCheckWidth = 1
    private var measuredDownloadWidth: Int?
    private var openings: OpeningCohort?
    /// Only refusals have been timed so far, and they may be much quicker than an OPEN.
    private var widthFromRefusals = false
    private var began = false
    private var admission: FolderFileWindow
    // A simulated server can drive the real scheduler without wall-clock
    // sleeps. Capture inputs before the manager detaches the worker.
    struct Sampling: Sendable {
        enum Drain: Sendable { case directories, refused(Int) }
        let clock: @Sendable () -> ContinuousClock.Instant
        let capacity: @Sendable () -> Int
        let draining: @Sendable (Drain) -> Void
    }
    @TaskLocal static var sampling: Sampling?
    private let draining: (@Sendable (Sampling.Drain) -> Void)?
    #if REMOTEFILES_SFTP_BENCHMARK
    @TaskLocal static var window: (files: Int, bytes: Int)?
    @TaskLocal static var omitListedSizes: Bool = false
    private let omittingListedSizes = FolderTransferWorker.omitListedSizes
    var stats: (width: Int, credit: Int, commits: Int, changes: Int, peak: Int) = (32, 1 << 20, 0, 0, 0)
    #endif
    private let fileLimit = UInt64(DownloadManager.maximumFileBytes)
    private let reserve: UInt64 = 1 << 30

    init(job: FolderTransfer, locations: FolderLocal, service: any FolderTransferService, budget: UInt64,
         available: @escaping @Sendable (URL) -> Int64?, update: @escaping Update) {
        self.job = job
        restored = job.prepared
        self.locations = locations
        self.service = service
        self.budget = budget
        self.available = available
        self.update = update
        let sampling = service is FolderSFTPService ? nil : Self.sampling
        draining = sampling?.draining
        if let sampling {
            admission = FolderFileWindow(restoring: job.prepared, grows: job.timedOut != true, activity: .init(),
                                         clock: sampling.clock, capacity: sampling.capacity)
        } else {
            admission = FolderFileWindow(restoring: job.prepared, grows: job.timedOut != true)
        }
        #if REMOTEFILES_SFTP_BENCHMARK
        if let window = Self.window {
            admission = FolderFileWindow(fixed: window)
            stats.width = window.files
            stats.credit = window.bytes
        }
        #endif
    }

    struct Outcome: Sendable {
        let job: FolderTransfer
        let journalFailed: Bool
    }

    func run(source: URL?, review: FolderUploadReview? = nil) async -> Outcome {
        var journalFailed = false
        admission.activity.enter()
        defer { admission.activity.leave() }
        do {
            try Task.checkCancellation()
            try await service.prepare(job)
            try Task.checkCancellation()
            let resuming = job.prepared
            try prepare(source: source)
            try snapshot()
            job.prepared = true
            job.state = .running
            job.message = nil
            if job.direction == .upload { job.reservation = job.totalBytes }
            if review != nil { job.requiresExclusivePublication = true }
            // Save permission to resume before the first network-side change.
            try await update(job, true)
            try Task.checkCancellation()
            if !job.sealing {
                if job.direction == .upload {
                    if resuming {
                        try await markers(removing: false)
                        if let review { try await reconcile(review) }
                        guard job.awaitingConfirmation == 0 else { throw FolderTransferFailure.publication }
                    }
                    try await uploadDirectories()
                    discoveryFinished = true
                }
                finishedBefore = job.completedFiles
                admission.discovered(files: job.files - finishedBefore)
                filesListed = job.files - finishedBefore
                do { try await transfer() }
                catch RemoteFileError.timedOut {
                    job.timedOut = true
                    throw RemoteFileError.timedOut
                }
                try snapshot()
                if job.direction == .upload, job.discoveryComplete, job.files == job.completedFiles, job.failed == 0 {
                    job.sealing = true
                    try await update(job, true)
                }
            }
            if job.sealing {
                guard job.discoveryComplete, job.completedFiles == job.files, job.failed == 0
                else { throw FolderTransferFailure.invalid }
                try await markers(removing: true)
            }
        } catch { fatal = fatal ?? error }
        // These awaits and the final commit also run when a parent cancelled us.
        // No completion is visible until every file, listing and channel returned.
        await service.finish()
        events.continuation.finish()
        do {
            if ledger != nil {
                try flush()
                try snapshot()
                #if REMOTEFILES_SFTP_BENCHMARK
                stats.commits = try database.commits
                stats.changes = try database.changes
                #endif
                try database.close()
                ledger = nil
            }
            if let fatal { throw fatal }
            let finished = job.discoveryComplete && job.completedFiles == job.files && job.failed == 0 &&
                (job.direction == .download || job.sealing)
            guard finished else {
                try Task.checkCancellation()
                throw FolderTransferFailure.incomplete
            }
            job.state = .completed
            job.message = nil
            job.reservation = job.totalBytes
        } catch {
            journalFailed = ledger != nil || error is FolderLedger.Failure
            // An explicit rollback leaves the ledger's committed totals
            // intact. A completion still in memory must not be credited.
            // An unusable connection rejects totals, leaving the previous
            // snapshot intact for the next full restore.
            if job.prepared, ledger != nil { try? snapshot() }
            try? ledger?.close()
            ledger = nil
            job.state = error is CancellationError ? .interrupted : .failed
            // A failed journal correction can change what is safe to retry.
            // Never hide it behind an earlier, otherwise recoverable file error.
            let diagnostic = Self.diagnostic(error.localizedDescription, limit: 1536)
            job.message = journalFailed ? diagnostic : firstFailure ?? diagnostic
            if !job.prepared {
                job.files = 0
                job.completedFiles = 0
                job.skipped = 0
                job.failed = 0
                job.bytes = 0
                job.totalBytes = 0
                job.discoveryComplete = false
                // The only possible side effects are in the job's new private directory.
                // A failed cleanup retains its storage reservation until removal.
                if !ownsDirectory || (try? locations.remove()) != nil {
                    job.reservation = 0
                } else {
                    job.message = "Remove this transfer to release its private storage, then choose the folder again."
                }
            }
        }
        if !unrecordedDownloadChanges.isEmpty {
            // The ledger, unlink, independent marker and final save all failed.
            // Keep the files and their reservation, but never authorise reuse
            // of a job whose durable start row still vouches for rejected bytes.
            job.prepared = false
            job.retiring = false
            job.message = (job.message.map { $0 + "\n" } ?? "") + "Remove this transfer and choose the folder again."
        }
        return Outcome(job: job, journalFailed: journalFailed)
    }

    private var ownsDirectory = false
    private func prepare(source: URL?) throws {
        if job.prepared {
            try locations.validateContainer()
            // Keep the candidate out of the final flush/snapshot path until it has proved it
            // belongs to this saved job. A failure must retain the last good storage reservation.
            let store = try FolderLedger(directory: locations.ledger, restoring: job)
            let totals = try store.totals()
            guard totals.listedBytes <= budget else { throw FolderTransferFailure.space }
            guard totals.completedFiles >= job.completedFiles, totals.completedBytes <= job.reservation
            else { throw FolderTransferFailure.invalid }
            if job.direction == .upload {
                guard job.discoveryComplete, totals.files == job.files, totals.listedBytes == job.totalBytes,
                      job.reservation == job.totalBytes, !job.sealing || totals.completedDirectories == totals.directories
                else { throw FolderTransferFailure.invalid }
                // Staging publishes the job name relative to Contents. Even
                // that directory alone can exceed the absolute path limit.
                do {
                    let payload = try FolderUploadPath(locations.payload).openDirectory()
                    close(payload)
                } catch is RemoteUploadError { throw FolderTransferFailure.invalid }
                stagedSkips = job.skipped
            } else {
                // Discovery and committed files may lead a saved summary. Progress bytes also
                // include in-flight work and cannot be used as a committed lower bound.
                guard totals.files >= job.files, totals.listedBytes >= job.totalBytes, totals.skipped >= job.skipped,
                      !job.discoveryComplete || (totals.completedDirectories == totals.directories &&
                          totals.files == job.files && totals.skipped == job.skipped)
                else { throw FolderTransferFailure.invalid }
                try cleanConfirmedPartials(in: store)
            }
            ledger = store
            return
        }
        try locations.create()
        ownsDirectory = true
        let store = try FolderLedger(directory: locations.ledger, create: true)
        ledger = store
        let root = FolderMember(path: "", kind: .directory)
        try store.apply(inserting: [root])
        if let source {
            var capture = FolderUploadCapture.Builder()
            capture.append(root)
            stagedSkips = try FolderUploadStaging.capture(source: source, destination: locations.payload,
                                                          byteLimit: fileLimit, reserve: reserve, totalLimit: budget) { entries in
                let members = entries.map { item in
                    FolderMember(path: item.path, kind: item.isDirectory ? .directory : .file, size: item.size,
                                 modifiedAt: item.modifiedAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) })
                }
                try store.apply(inserting: members)
                for member in members { capture.append(member) }
            }
            job.uploadCapture = try capture.finish(for: job, bytes: store.totals().listedBytes, skipped: stagedSkips)
        }
    }

    // Directory identities are immutable after the first successful publication.
    // Keep at most a page of paths and never cache an open or verified descriptor.
    private var parents: [Data: FolderLocal.DownloadParent] = [:]
    private func parent(of member: FolderMember, in store: FolderLedger) throws -> FolderLocal.DownloadParent {
        guard !member.path.isEmpty else { return try locations.downloadParent(of: member, in: store) }
        let bytes = member.path.utf8
        let key = Data(bytes[..<(bytes.lastIndex(of: 0x2f) ?? bytes.startIndex)])
        if let proof = parents[key] { return proof }
        let proof = try locations.downloadParent(of: member, in: store)
        if parents.count >= 128 { parents.removeAll(keepingCapacity: true) }
        parents[key] = proof
        return proof
    }

    /// A termination between journal commit and unlink can leave an extra private
    /// name. Revisit only the UUIDs we own, in bounded pages, before resuming.
    private func cleanConfirmedPartials(in store: FolderLedger) throws {
        // The file scheduler can run before the next listing. Verify the parents first,
        // including sealed ones, and finish interrupted directory renames in parent order.
        var after: Int64 = 0
        while true {
            try Task.checkCancellation()
            let page = try store.page(kind: .directory, after: after, limit: 128, omitCompleted: false)
            guard let last = page.last else { break }
            after = last.sequence
            for row in page where row.member.versionSize != nil {
                try locations.publishDirectory(row.member, parent: parent(of: row.member, in: store))
            }
        }
        after = 0
        while true {
            try Task.checkCancellation()
            let page = try store.page(kind: .file, after: after, limit: 256, omitCompleted: false)
            guard let last = page.last else { break }
            after = last.sequence
            // linkat may have won before its completion transaction was durable.
            // Recover that exact pair before calculating space for new writes.
            // A single-link partial still needs room for a complete restart.
            var recovered: [FolderMember] = []
            var committed = try store.totals().completedBytes
            for row in page where row.member.state == .started || row.member.state == .failed {
                var member = row.member
                if let size = member.size, size <= fileLimit {
                    try locations.finishChangedPartial(member)
                }
                guard member.state == .started else { continue }
                let proof = try parent(of: member, in: store)
                guard let bytes = try locations.published(member, publish: false, parent: proof) else { continue }
                guard let size = member.size, size == bytes, size <= fileLimit,
                      member.versionSize == size, member.versionDate == member.modifiedAt,
                      committed <= job.reservation, size <= job.reservation - committed
                else { throw FolderTransferFailure.invalid }
                committed += size
                member.state = .complete
                member.bytes = size
                member.problem = nil
                recovered.append(member)
            }
            if !recovered.isEmpty { try store.apply(replacing: recovered) }
            for row in page where row.member.state == .complete {
                try locations.releasePartial(row.member, parent: parent(of: row.member, in: store))
            }
            for member in recovered { try locations.releasePartial(member, parent: parent(of: member, in: store)) }
        }
    }

    private func snapshot() throws {
        let totals = try database.totals()
        guard totals.listedBytes <= budget else { throw FolderTransferFailure.space }
        guard totals.failed >= retryingPublication.count else { throw FolderTransferFailure.invalid }
        var summary = try job.counting(totals, stagedSkips: stagedSkips)
        summary.failed -= retryingPublication.count
        job = summary
    }

    private func report(force: Bool = false) async throws {
        let now = ContinuousClock.now
        if !force, let lastUpdate, lastUpdate.duration(to: now) < .milliseconds(100) { return }
        lastUpdate = now
        try snapshot()
        var current = job
        // Normal sending only starts after any earlier review has cleared.
        // The live row must not invite recovery for a write still in progress.
        // The initial, reconciliation and terminal updates use the full snapshot.
        if current.direction == .upload { current.unacknowledged = nil }
        if current.acceptedMatches == 0 {
            let buffered = dirty.reduce(UInt64(0)) { $0 + ($1.state == .complete ? $1.bytes : 0) }
            current.bytes = min(current.totalBytes, current.bytes + inFlight + buffered)
        }
        // Once a match has been credited the UI labels this number as complete.
        // In that case retain only the bytes already committed in the journal.
        try await update(current, false)
    }

    /// Nil before the ledger opens and after it closes.
    func results(in group: FolderTransferResult.Group?, after: Int64, limit: Int) throws -> FolderTransferResults? {
        // A finished file stays in flight until its commit.
        let live = FolderLiveFiles(inFlight: Set(active.keys).union(dirty.map(\.id)), retrying: retryingPublication)
        return try ledger?.results(in: group, after: after, limit: limit, stagedSkips: stagedSkips, live: live)
    }

    /// Retry keeps to the listed size and date, so it only works if those are still the same.
    static let changedSource = "This file changed on the server after the folder was listed. If Retry doesn’t work, start a new folder transfer to get the current version."

    private func note(_ error: Error, for member: FolderMember) -> String {
        let reason: String
        switch error {
        case RemoteResourceError.changed where job.direction == .download:
            reason = Self.changedSource
        case RemoteUploadError.destinationExists, RemoteUploadError.destinationIsFolder:
            reason = "This name is already in use. The existing item was left untouched. Resolve the conflict on the server, then retry."
        default: reason = Self.diagnostic(error.localizedDescription, limit: 1024)
        }
        if firstFailure == nil && !(error is CancellationError) {
            let name = member.path.isEmpty ? job.name : Self.diagnostic(member.path, limit: 512)
            firstFailure = name + " — " + reason
        }
        return reason
    }

    // Character-count limits alone do not bound a string of combining marks.
    private static func diagnostic(_ text: String, limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        let bytes = text.utf8
        var end = bytes.index(bytes.startIndex, offsetBy: limit - 3)
        while bytes[end] & 0xc0 == 0x80 { bytes.formIndex(before: &end) }
        return String(decoding: bytes[..<end], as: UTF8.self) + "…"
    }

    private static func stopsJob(_ error: Error) -> Bool {
        if error is CancellationError || error is HostTrustError || error is ConnectionIdentityUnlockRequired ||
            error is FolderLedger.Failure || SFTPRemoteFileService.endsConnection(error) { return true }
        if let remote = error as? RemoteFileError {
            switch remote {
            case .connectionEnded, .timedOut, .authenticationFailed, .securityFailure, .unavailable: return true
            default: break
            }
        }
        if let local = error as? FolderTransferFailure, case .space = local { return true }
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteOutOfSpace { return true }
        if let code = error as? POSIXError, [.ENOSPC, .EDQUOT].contains(code.code) { return true }
        return false
    }

    private func absolute(_ member: FolderMember) -> String {
        member.path.isEmpty ? job.remotePath : RemotePath.appending(member.path, to: job.remotePath)
    }

    private var directoryWindow = FolderUploadDirectoryWindow()
}

/// Optional clock for a service modelling queueing without wall-clock sleeps.
protocol FolderUploadDirectoryClock: Sendable {
    func directoryNow() async -> ContinuousClock.Instant
}

/// A controlled service can hold peer replies until the worker has actually
/// observed the first refusal, independently of task scheduling.
protocol FolderMarkerDrainObserver: Sendable {
    func drainingMarkerReleases() async
}

/// Budget three FIFO requests per slot within ten seconds of the normal
/// fifteen-second deadline. A size check sends all three together. Directory
/// confirmation uses two, but retirement or conflict diagnosis can use three.
/// Include setup and queueing in the observation. A whole warm cohort can
/// subsequently show that the first call paid a one-off connection cost.
func serialProbeLimit(elapsed: Duration, requests: Int) -> Int {
    [64, 32, 16, 8, 4, 2].first { elapsed <= .seconds(10) * requests / (3 * $0) } ?? 1
}

struct FolderUploadDirectoryWindow {
    private(set) var creations = 8
    private(set) var markers = 16
    private var candidate = 0
    private var trialLimit = Duration.zero
    private var restoredLimit = 0

    init(_ sample: FolderTransferTiming.Sample? = nil) {
        guard let sample else { return }
        let shortest = min(sample.lookup, sample.followUp)
        let longest = max(sample.lookup, sample.followUp)
        let ceiling = serialProbeLimit(elapsed: longest, requests: 1)
        creations = min(creations, ceiling)
        markers = min(markers, ceiling)
        guard shortest >= .milliseconds(8), shortest <= .seconds(1),
              longest - shortest <= min(.milliseconds(40), shortest / 4) else { return }
        candidate = min(ceiling, shortest >= .milliseconds(30) ? 64 : 32)
        // Four dependent replies per sibling. Require the *whole* initial
        // cohort to finish within one and a half times an isolated chain.
        trialLimit = shortest * 6
    }

    // A restored root may never be established on this connection. Carry
    // its confirmation budget into sibling recovery and eventual retirement,
    // without granting the wider fresh-creation or removal trials.
    mutating func confirmed(_ count: Int, requests: Int? = nil, in elapsed: Duration) {
        let limit = min(16, serialProbeLimit(elapsed: elapsed, requests: requests ?? 2 * count))
        // The first sample can be a lone root. After that, a short tail
        // cannot stand in for a full warm cohort and earn a larger window.
        if restoredLimit > 0 {
            guard count == restoredLimit, limit > restoredLimit else { return }
        }
        restoredLimit = limit
        creations = min(8, limit)
        markers = limit
    }

    /// The sample that narrowed a restored window can include the login. Join
    /// one full cohort of recoveries or creations on the warm connection.
    func needsWarmSample(ready: Int) -> Bool { (1..<16).contains(restoredLimit) && ready >= restoredLimit }

    func needsTrial(ready: Int) -> Bool { (candidate > creations && ready >= 4) || needsWarmSample(ready: ready) }

    /// Each creation takes two management calls of two requests. A failure
    /// leaves the cohort short, so it cannot earn a larger window.
    mutating func created(_ count: Int, in elapsed: Duration) {
        guard restoredLimit > 0 else { return }
        confirmed(count, requests: 4 * count, in: elapsed)
    }

    mutating func finishTrial(elapsed: Duration) {
        defer { candidate = 0 }
        guard candidate > creations, elapsed > .zero, elapsed <= trialLimit else { return }
        creations = candidate
        markers = max(markers, candidate)
    }

    func retirementWidth(after elapsed: Duration? = nil) -> Int {
        // Scale the four-reply creation budget to the three replies per release.
        guard let elapsed, elapsed > .zero, elapsed <= trialLimit * 3 / 4 else { return min(16, markers) }
        return markers
    }

    mutating func backOff() {
        candidate = 0
        creations = min(creations, 8)
        markers = min(markers, 16)
    }
}

/// Folders a download lists at once: eight, and up to 32 while the server
/// keeps up and no file is waiting. Their READDIRs and type lookups in
/// flight never exceed the 64 that eight walks always had. Each walk opens with
/// three smaller requests, so 32 that open together briefly have 96.
///
/// More folders also find files sooner, and together they can use up a server's
/// handles. This also counts the handles of files, to recover from that.
struct FolderWalkWindow {
    static let ordinary = 8
    static let maximum = 32
    private static let requests = ordinary * SFTPRemoteFileService.walkReadWindow
    private static let extraReads = requests / maximum
    /// The requests each walk may have in flight.
    private var walks: [UUID: Int] = [:]
    private var earned = 0
    /// Late replies since the last prompt one.
    private var late = 0
    private var base: Duration?
    private var draining = false
    /// Folders have opened that whole waves of eight would have held back.
    private var widened = false
    /// Folders and files known to have a handle, and the most that had one at once.
    private var open = Set<UUID>()
    private var mostOpen = 0
    /// Refused a handle. Nothing opens until every handle has closed.
    private var refused = Set<UUID>()
    /// Asked for again since then, with no answer yet.
    private var retried = Set<UUID>()
    private var tried = 0
    private var helped = false
    /// The most handles to use, once keeping to it has let a refused one open.
    private var limit: Int?

    var count: Int { walks.count }
    /// Handles beyond the eight that always stood beside the file window.
    var extra: Int { max(0, count - Self.ordinary) }
    var recovering: Bool { !refused.isEmpty }
    /// A handle can close shortly before its folder or file finishes here, so
    /// `tried` may be a little too high. Half of it leaves room for every retry.
    private var handles: Int? { retried.isEmpty ? limit : max(2, tried / 2) }
    /// Eight, or fewer if a file would have no handle beside them.
    private var folders: Int { min(Self.ordinary, max(1, (handles ?? .max) - 1)) }

    /// The most files that may be open, with room for folders while any are left to list.
    func files(listing: Bool) -> Int {
        if recovering { return 0 }
        guard let handles else { return .max }
        return max(1, listing ? handles - folders : handles)
    }

    /// How many more may open, given the handles that no file needs, and the
    /// requests each of them may have in flight.
    func free(idle: Int, limit: Int) -> (walks: Int, reads: Int) {
        let most = min(limit, handles != nil ? folders : Self.ordinary + min(earned, max(0, idle)))
        let reads = most > Self.ordinary ? Self.extraReads : SFTPRemoteFileService.walkReadWindow
        let free = min(most - count, (Self.requests - walks.values.reduce(0, +)) / reads)
        return (draining || recovering ? 0 : max(0, free), reads)
    }

    mutating func start(_ ids: [UUID], reads: Int) {
        if !walks.isEmpty || ids.count > Self.ordinary { widened = true }
        for id in ids { walks[id] = reads }
    }

    /// The first answer from a folder or a file shows that it has a handle.
    mutating func opened(_ id: UUID) {
        open.insert(id)
        mostOpen = max(mostOpen, open.count)
        if retried.contains(id) { helped = true }
        settle(id)
    }

    /// `files` counts those still active beside this folder or file.
    mutating func finish(_ id: UUID, files: Int) {
        walks[id] = nil
        open.remove(id)
        settle(id)
        guard walks.isEmpty else { return }
        draining = false
        guard recovering, files == 0 else { return }
        retried.formUnion(refused)
        refused.removeAll()
        // A refusal within the limit means that the server allows fewer now.
        tried = limit.map { $0 - max(1, $0 / 8) } ?? mostOpen
    }

    /// If every retry was refused too, with handles to spare, then the handles
    /// were not why. Go on as before.
    private mutating func settle(_ id: UUID) {
        guard retried.remove(id) != nil, retried.isEmpty else { return }
        if helped { limit = tried }
        helped = false
    }

    /// A failed listing retires its channel once the others there finish. Wait
    /// for them, so that only one such channel is open beside its replacement.
    mutating func failed() { draining = true }

    /// Whether to ask once more for a folder or file that was refused a handle.
    /// Extra walks, or the files they found, may have used up the server's.
    /// Many files can also leave none for a whole wave of eight folders. Then
    /// only the folders need this, as `FolderFileWindow` retries files itself.
    mutating func refuse(_ id: UUID) -> Bool {
        guard widened || walks[id] != nil, !retried.contains(id) else { return false }
        refused.insert(id)
        return true
    }

    /// Each walk's first request waits behind whatever the server still has to
    /// answer. As with files, allow that queue half a round trip, or 40 ms.
    /// A server that falls behind delays nearly every reply, but uneven Wi-Fi
    /// only some, so it takes eight late ones in a row to give up half of the
    /// extra walks.
    mutating func answered(_ delays: [Duration], trip: Duration) {
        for delay in delays {
            let shortest = min(base ?? trip, delay)
            base = shortest
            if delay > shortest + min(.milliseconds(40), shortest / 2) {
                late += 1
                if late == Self.ordinary { (earned, late) = (earned / 2, 0) }
            } else {
                late = 0
                // A walk or two at a time says nothing about eight.
                if count > Self.ordinary / 2 { earned = min(Self.maximum - Self.ordinary, earned + 1) }
            }
        }
    }
}

extension FolderTransferWorker {
    /// Only the names shown in this review are eligible. A changed journal,
    /// missing marker or partial set of results leaves the uncertainty intact.
    private func reconcile(_ review: FolderUploadReview) async throws {
        try Task.checkCancellation()
        let pending = try database.unresolvedPublications()
        guard !pending.isEmpty, review.jobID == job.id, pending.count == review.entries.count,
              zip(review.entries, pending).allSatisfy({ $0.matches($1) })
        else { throw FolderTransferFailure.changed }
        var directories: [Data: UUID] = [:]
        func remember(_ relative: String) throws {
            let key = Data(relative.utf8)
            if directories[key] != nil { return }
            guard let parent = try database.member(path: relative), parent.kind == .directory,
                  parent.state == .complete else { throw FolderTransferFailure.invalid }
            directories[key] = parent.id
        }
        try remember("")
        for member in pending {
            try Task.checkCancellation()
            var parent = ""
            for name in RemotePath.components(of: member.path).dropLast() {
                parent += (parent.isEmpty ? "" : "/") + name
                try remember(parent)
            }
            try validateUpload(member)
        }
        let results = try await service.reconcile(pending, in: locations, directories: directories)
        try Task.checkCancellation()
        guard results.count == pending.count else { throw FolderTransferFailure.invalid }
        var changes: [FolderMember] = []
        for var member in pending {
            try validateUpload(member)
            guard let result = results[member.id], let size = member.size else { throw FolderTransferFailure.invalid }
            member.problem = nil
            switch result {
            case .identical:
                guard member.state == .publishing else { throw FolderTransferFailure.conflict }
                member.state = .confirmed
                member.bytes = size
            case .absent:
                // A part might have been linked to a moved object. Never
                // reopen it for writing. Use a new exclusive create.
                member.state = .pending
                member.versionSize = nil
                member.versionDate = nil
            case .conflict:
                member.problem = note(RemoteUploadError.destinationExists(member.path), for: member)
            }
            changes.append(member)
        }
        try Task.checkCancellation()
        try database.apply(replacing: changes)
        try snapshot()
        try await update(job, true)
        try Task.checkCancellation()
    }

    private func validateUpload(_ member: FolderMember) throws {
        guard let size = member.size, size <= fileLimit else { throw RemoteUploadError.sourceChanged }
        // Use the same descriptor-relative size and timestamp checks on both
        // sides of the service's review, before committing its result.
        _ = try FolderSFTPService.LocalStamp(member, in: locations)
    }

    private func metadataNow() async -> ContinuousClock.Instant {
        await (service as? any FolderUploadDirectoryClock)?.directoryNow() ?? .now
    }

    /// Confirm every previously created directory, including nested ones,
    /// before allowing a retry to write anything. Once files are all durable,
    /// a checkpoint prevents a lost response to RMDIR from replaying a PUT.
    private func markers(removing: Bool) async throws {
        // Two overlapping REALPATH/LSTAT pairs can time out even when a
        // single three-request retirement fits. Qualify one real marker.
        var width = removing ? directoryWindow.retirementWidth() : 1
        // A fast MKDIR says nothing about a serial RMDIR queue. Only the
        // original cohort can earn a wider window. Keep refilling at ordinary
        // width while it runs so a slow marker need not stall later pages.
        let reporter = removing && directoryWindow.markers > width
            ? service as? any FolderMarkerRetirementReporting : nil
        var started = removing && reporter == nil ? nil : await metadataNow()
        try await withThrowingTaskGroup(of: Bool.self) { group in
            var toSample = started == nil ? 0 : width, sampled = 0
            var cursor: Int64 = 0, active = 0
            do {
                while true {
                    try Task.checkCancellation()
                    var rows = try database.page(kind: .directory, after: cursor, limit: 128, omitCompleted: false)
                    guard let last = rows.last else { break }
                    // Prefer an ordinary child for the sample. A held root
                    // can then overlap later pages, but still fences writes.
                    if !removing, cursor == 0,
                       let child = rows.firstIndex(where: { $0.member.state == .complete && !$0.member.path.isEmpty }) {
                        rows.swapAt(0, child)
                    }
                    cursor = last.sequence
                    for row in rows where row.member.state == .complete {
                        while active >= width {
                            let counted = try await group.next() == true
                            active -= 1
                            guard counted else { continue }
                            sampled += 1
                            guard sampled == width, let start = started else { continue }
                            let end = await metadataNow()
                            let elapsed = start.duration(to: end)
                            started = nil
                            if removing {
                                width = directoryWindow.retirementWidth(after: elapsed)
                                continue
                            }
                            directoryWindow.confirmed(sampled, in: elapsed)
                            width = directoryWindow.markers
                            if width < 16 {
                                started = end
                                toSample = width
                                sampled = 0
                            }
                        }
                        try Task.checkCancellation()
                        let sample = toSample > 0
                        if sample { toSample -= 1 }
                        let path = absolute(row.member), id = row.member.id
                        group.addTask { [service] in
                            try Task.checkCancellation()
                            if sample, let reporter { return try await reporter.retireMarkerIfPresent(path, id: id) }
                            if removing { try await service.release(path, id: id) }
                            else if try await !service.confirm(path, id: id) { throw FolderTransferFailure.conflict }
                            return sample
                        }
                        active += 1
                    }
                }
                try await group.waitForAll()
                if !removing, let started, toSample < width {
                    // Even a lone completed root can precede many ambiguous siblings.
                    let end = await metadataNow()
                    directoryWindow.confirmed(width - toSample, in: started.duration(to: end))
                }
            } catch {
                guard removing else { throw error }
                // Throwing out of the group would cancel the other releases.
                // Stop admitting work but let each submitted RMDIR settle.
                await (service as? any FolderMarkerDrainObserver)?.drainingMarkerReleases()
                while await group.nextResult() != nil {}
                throw error
            }
        }
    }

    // A previous MKDIR and marker creation might have succeeded immediately
    // before termination. Resolve the whole ready cohort before any of its
    // writes. A missing marker permits only the normal exclusive MKDIR.
    private func recoverDirectories(_ members: [FolderMember]) async throws -> Set<UUID> {
        let retry = members.filter { $0.state != .pending }
        guard !retry.isEmpty else { return [] }
        let root = retry.first?.path.isEmpty == true
        var started = root || directoryWindow.needsWarmSample(ready: retry.count) ? await metadataNow() : nil
        var confirmed: [FolderMember] = []
        try await withThrowingTaskGroup(of: FolderMember?.self) { group in
            var next = retry.makeIterator()
            var active = 0, sampled = 0, replies = 0
            func admit(_ member: FolderMember) {
                let path = absolute(member)
                group.addTask { [service] in
                    try Task.checkCancellation()
                    do {
                        guard try await service.confirm(path, id: member.id) else { return nil }
                    } catch RemoteFileError.notFound { return nil }
                    var result = member
                    result.state = .complete
                    result.problem = nil
                    return result
                }
                active += 1
            }
            func refill() {
                while !Task.isCancelled, active < directoryWindow.markers, let member = next.next() { admit(member) }
            }
            refill()
            do {
                while let result = try await group.next() {
                    active -= 1
                    if let result { confirmed.append(result) }
                    if let start = started {
                        // A missing folder may only have answered its REALPATH.
                        sampled += 1
                        replies += result == nil ? 1 : 2
                        guard active == 0 else { continue }
                        started = nil
                        // An ambiguous root had no completed marker to sample
                        // in preflight. A missing one is timed by its creation.
                        if !root || !confirmed.isEmpty {
                            let end = await metadataNow()
                            directoryWindow.confirmed(sampled, requests: replies, in: start.duration(to: end))
                        }
                    }
                    refill()
                }
            } catch {
                group.cancelAll()
                // Keep positive ownership proofs even if a peer failed.
                while let result = await group.nextResult() {
                    if case .success(let member?) = result { confirmed.append(member) }
                }
                try database.apply(replacing: confirmed)
                throw error
            }
        }
        try database.apply(replacing: confirmed)
        return Set(confirmed.map(\.id))
    }

    // Upload staging emits parents before children. A page can include a whole
    // subtree, so complete each depth before issuing its children's MKDIRs.
    private func uploadDirectories() async throws {
        var cursor: Int64 = 0
        while true {
            try Task.checkCancellation()
            let page = try database.page(kind: .directory, after: cursor, limit: 128)
            guard let last = page.last else { return }
            cursor = last.sequence
            let byDepth = Dictionary(grouping: page.map(\.member)) { RemotePath.components(of: $0.path).count }
            for depth in byDepth.keys.sorted() {
                let candidates = try (byDepth[depth] ?? []).filter(confirmedParent)
                let recovered = try await recoverDirectories(candidates)
                var ready = [FolderMember]()
                for var member in candidates where !recovered.contains(member.id) {
                    member.state = .started
                    member.problem = nil
                    ready.append(member)
                }
                try Task.checkCancellation()
                try database.apply(replacing: ready)
                try await withThrowingTaskGroup(of: FolderMember.self) { group in
                    var next = ready.makeIterator()
                    var changed: [FolderMember] = []
                    var active = 0
                    var trialStart = directoryWindow.needsTrial(ready: ready.count) ? await metadataNow() : nil
                    func refill() {
                        while !Task.isCancelled, active < directoryWindow.creations, let member = next.next() {
                            group.addTask { [self] in try await createRemoteDirectory(member) }
                            active += 1
                        }
                    }
                    refill()
                    do {
                        while let result = try await group.next() {
                            active -= 1
                            changed.append(result)
                            if result.state != .complete { directoryWindow.backOff() }
                            if let start = trialStart {
                                // Don't let fast replacements hide a slow first peer.
                                guard active == 0 else { continue }
                                trialStart = nil
                                let end = await metadataNow()
                                let elapsed = start.duration(to: end)
                                directoryWindow.finishTrial(elapsed: elapsed)
                                directoryWindow.created(changed.filter { $0.state == .complete }.count, in: elapsed)
                            }
                            if changed.count >= 16 { try database.apply(replacing: changed); changed.removeAll(keepingCapacity: true) }
                            refill()
                        }
                        try database.apply(replacing: changed)
                    } catch {
                        group.cancelAll()
                        // Even on cancellation retain every acknowledged creation.
                        while let result = await group.nextResult() {
                            if case .success(let value) = result { changed.append(value) }
                        }
                        try database.apply(replacing: changed)
                        throw error
                    }
                }
                try await report()
            }
        }
    }

    private func confirmedParent(_ member: FolderMember) throws -> Bool {
        if member.path.isEmpty { return true }
        let parent = RemotePath.components(of: member.path).dropLast().joined(separator: "/")
        guard let saved = try database.member(path: parent), saved.kind == .directory else { throw FolderTransferFailure.invalid }
        return saved.state == .complete
    }

    private func createRemoteDirectory(_ member: FolderMember) async throws -> FolderMember {
        try Task.checkCancellation()
        var result = member
        do {
            let path = absolute(member)
            try await service.create(path)
            try Task.checkCancellation()
            try await service.establish(path, id: member.id)
            if member.path.isEmpty {
                directoryWindow = FolderUploadDirectoryWindow((service as? any FolderTransferTimingReporting)?.folderTiming.sample)
            }
            result.state = .complete
        } catch {
            if Self.stopsJob(error) { throw error }
            result.state = .failed
            result.problem = note(error, for: member)
        }
        return result
    }

    private func discover() async {
        defer {
            discoveryFinished = true
            events.continuation.yield()
        }
        // The first fatal error cancels the job, and with it every other walk.
        await withDiscardingTaskGroup { group in
            var signals = walkEvents.stream.makeAsyncIterator()
            var cursor: Int64 = 0
            do {
                while true {
                    try Task.checkCancellation()
                    if let fatal { throw fatal }
                    let (limit, reads) = freeWalks()
                    var ready: [FolderMember] = []
                    if limit > 0, !refusedFolders.isEmpty {
                        ready = Array(refusedFolders.prefix(limit))
                        refusedFolders.removeFirst(ready.count)
                    } else if limit > 0, foldersWaiting {
                        let page = try database.page(kind: .directory, after: cursor, limit: limit)
                        if let last = page.last {
                            cursor = last.sequence
                            ready = try prepareFolders(page.map(\.member))
                            if ready.isEmpty { continue }
                        } else { foldersWaiting = false }
                    }
                    if ready.isEmpty {
                        // Rows are only ever added after the cursor, and only
                        // by a walk that is still running.
                        if !foldersWaiting, refusedFolders.isEmpty, walks.count == 0 { return }
                        if await signals.next() == nil { throw CancellationError() }
                        continue
                    }
                    walks.start(ready.map(\.id), reads: reads)
                    // A server may share one handle limit across both channels.
                    // Protect the next OPENDIRs with the original window until
                    // every walk returns a page or finishes.
                    if admission.adaptive || admission.expanded {
                        openingWalks.formUnion(ready.map(\.id))
                        while active.count + walks.extra > FolderFileWindow.distantFiles {
                            draining?(.directories)
                            if await signals.next() == nil { throw CancellationError() }
                            try Task.checkCancellation()
                            if let fatal { throw fatal }
                        }
                    }
                    for member in ready {
                        group.addTask { [self] in await listDirectory(member, reads: reads) }
                    }
                }
            } catch {
                admission.stopExpanding()
                fatal = fatal ?? error
                group.cancelAll()
            }
        }
    }

    private func prepareFolders(_ members: [FolderMember]) throws -> [FolderMember] {
        func recordFailure(_ error: Error, for member: FolderMember) throws {
            if Self.stopsJob(error) { throw error }
            var failed = member
            failed.state = .failed
            failed.problem = note(error, for: member)
            try database.apply(replacing: [failed])
        }
        var staged: [FolderMember] = []
        for var member in members {
            do {
                member.versionSize = try locations.stageDirectory(member)
                member.state = .started
                member.problem = nil
                staged.append(member)
            } catch { try recordFailure(error, for: member) }
        }
        // One durable batch for all of these identities. Any interrupted prefix of the
        // following renames is now recoverable, even before the first listing callback.
        try database.apply(replacing: staged)
        var ready: [FolderMember] = []
        for member in staged {
            try Task.checkCancellation()
            do {
                try locations.publishDirectory(member, parent: parent(of: member, in: database))
                ready.append(member)
            } catch { try recordFailure(error, for: member) }
        }
        return ready
    }

    private var walkTiming: FolderTransferTiming? { (service as? any FolderTransferTimingReporting)?.folderTiming }
    private var walkTrip: Duration? { walkTiming?.sample.map { min($0.lookup, $0.followUp) } }

    /// Files come first. Extra walks take only handles that no listed file
    /// needs, so a job never holds more than its file window and the usual eight.
    private func freeWalks() -> (walks: Int, reads: Int) {
        let waiting = filesListed - filesTaken
        let distant = admission.adaptive && (walkTrip ?? .zero) >= .milliseconds(10)
        // List whole waves while files wait, so that they refill in between.
        // Nearby, commits take longest and whole waves need the fewest.
        if walks.count > 0, !distant || waiting > 0 { return (0, 0) }
        // An extra walk is too narrow to look up the type of every name.
        let most = distant && walkTiming?.omitsTypes != true ? FolderWalkWindow.maximum : FolderWalkWindow.ordinary
        // Even an empty walk needs two REALPATHs, OPENDIR, eight
        // READDIRs and CLOSE, or four three-request check slots.
        let slots = measuredDownloadWidth.map { max(1, $0 / 4) } ?? .max
        return walks.free(idle: admission.files - active.count - waiting, limit: min(slots, most))
    }

    /// Both files and folders may be waiting for this handle.
    private func closed(_ id: UUID) {
        walks.finish(id, files: active.count)
        walkEvents.continuation.yield()
        events.continuation.yield()
    }

    private func walkOpened(_ id: UUID) {
        if openingWalks.remove(id) != nil, openingWalks.isEmpty { events.continuation.yield() }
    }

    private func listDirectory(_ member: FolderMember, reads: Int) async {
        let pass = UUID()
        defer {
            skippedByPass.removeValue(forKey: pass)
            walkOpened(member.id)
            if let walkTiming, let walkTrip { walks.answered(walkTiming.takeLookups(), trip: walkTrip) }
            closed(member.id)
        }
        do {
            try Task.checkCancellation()
            try await service.list(absolute(member), reads: reads) { [self] entries in
                try await accept(entries, in: member, pass: pass)
            }
            try Task.checkCancellation()
            var complete = member
            complete.bytes = UInt64(skippedByPass[pass] ?? 0)
            try database.discover([], in: complete, pass: pass, finishing: true)
            try await report()
        } catch {
            walks.failed()
            if Self.stopsJob(error) {
                admission.stopExpanding()
                // Wake admission before the group waits for unfinished walks
                // to unwind. Preserve the original failure across cancellation.
                fatal = fatal ?? error
                distrustPartials(in: member, after: error)
                return
            }
            let refusal = error as? SFTPRemoteFileService.ReadOpenRefusal
            if refusal != nil, walks.refuse(member.id) {
                refusedFolders.append(member)
                return
            }
            var failed = member
            failed.state = .failed
            failed.problem = note(refusal?.reported ?? error, for: member)
            do { try database.apply(replacing: [failed]) } catch { fatal = fatal ?? error }
        }
    }

    private func accept(_ entries: [RemoteEntry], in parent: FolderMember, pass: UUID) async throws {
        do {
            // Only a restored job can hold a version older than this listing. Even a
            // page delivered after Pause or another failure is evidence against it.
            if restored, try !database.changedPartials(in: entries, of: parent).isEmpty {
                // Ask before writing. A journal that cannot record this may not answer again.
                try revoke(database.resumablePartials(under: parent))
            }
            try recordPage(entries, in: parent, pass: pass)
            try await report()
        } catch {
            // READDIR and CLOSE may still have to drain, and their deadline
            // can mask the rejection. Stop the scheduler on this actor turn.
            if Self.stopsJob(error) { fatal = fatal ?? error }
            distrustPartials(in: parent, after: error)
            throw error
        }
    }

    /// The transport drops the replies behind a rejected page, and any of them could
    /// have contradicted another partial. Fetch every unfinished file below it again.
    private func distrustPartials(in parent: FolderMember, after error: Error) {
        guard job.direction == .download, case .conflict? = error as? FolderLedger.Failure else { return }
        do { try revoke(database.resumablePartials(under: parent)) } catch { fatal = fatal ?? error }
    }

    /// The server can restore the listed size and date before the next Retry.
    /// Record the change first, since the rejected page itself leaves no trace.
    private func revoke(_ members: [FolderMember]) {
        invalidateDownloads(members.filter { member in
            if let index = dirty.firstIndex(where: { $0.id == member.id }) {
                // Checked and published bytes are only waiting for their commit.
                if dirty[index].state == .complete { return false }
                dirty[index].versionSize = nil
                dirty[index].versionDate = nil
            }
            downloads[member.id]?.reject()
            return true
        })
    }

    private func recordPage(_ entries: [RemoteEntry], in parent: FolderMember, pass: UUID) throws {
        try Task.checkCancellation()
        if let fatal { throw fatal }
        let prefix = RemotePath.childPrefix(of: absolute(parent))
        let relative = parent.path.isEmpty ? "" : parent.path + "/"
        var children: [FolderMember] = []
        children.reserveCapacity(entries.count)
        for entry in entries {
            guard RemotePath.isSingleName(entry.name), entry.path.utf8.elementsEqual((prefix + entry.name).utf8)
            else { throw FolderLedger.Failure.invalidMember }
            guard (entry.kind == .file || entry.kind == .directory) && entry.link == nil else {
                skippedByPass[pass, default: 0] += 1
                guard skippedByPass[pass, default: 0] <= 100_000 else { throw FolderLedger.Failure.limit }
                continue
            }
            children.append(FolderMember(path: relative + entry.name, kind: entry.kind == .file ? .file : .directory,
                                         size: entry.kind == .file ? entry.size : nil, modifiedAt: entry.modifiedAt))
            #if REMOTEFILES_SFTP_BENCHMARK
            // Model a server omitting SIZE after decoding a real READDIR.
            // Leave names, types, timestamps, STAT and all reads untouched.
            if omittingListedSizes { children[children.count - 1].size = nil }
            #endif
        }
        try database.discover(children, in: parent, pass: pass)
        let totals = try database.totals()
        guard totals.listedBytes <= budget else { throw FolderTransferFailure.space }
        admission.discovered(files: totals.files - finishedBefore)
        filesListed = totals.files - finishedBefore
        if children.contains(where: { $0.kind == .directory }) { foldersWaiting = true }
        walks.opened(parent.id)
        walkOpened(parent.id)
        walkEvents.continuation.yield()
        events.continuation.yield()
    }
}

extension FolderTransferWorker {
    private struct File: Sendable {
        var member: FolderMember
        let limit: UInt64
        let resume: Bool
        /// May need more than one READ before its new bytes. An upload always starts its file again.
        let continues: Bool
        var retriedOpen = false
        var credit: UInt64 { member.size ?? limit }
    }

    /// GETs issued before any of them answers. Every counted reply falls inside
    /// one interval, so even a FIFO server cannot appear faster than it is.
    private struct OpeningCohort {
        let start: ContinuousClock.Instant
        var waiting = Set<UUID>()
        var opened = 0
        var refused = 0
        var answered = false
    }

    /// Give the scheduler, its probes, walks and files one cancellation scope.
    /// Join it even on failure or user cancellation, before touching the journal
    /// or closing the service. Cancellation never discards a publication receipt.
    private func transfer() async throws {
        try Task.checkCancellation()
        let task = Task { await scheduleFiles() }
        schedule = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
        schedule = nil
        // Files that a stopped job did not try again stay refused.
        retryingPublication.removeAll()
        try flush()
        if let fatal { throw fatal }
    }

    /// Keep at most one page of prepared work ahead of a rolling file window.
    /// The group discards child tasks as they finish. A task group retaining an
    /// unread result for every file would itself grow with the entire tree.
    private func scheduleFiles() async {
        await withDiscardingTaskGroup { group in
            var qualifyRead = false
            var signals = events.stream.makeAsyncIterator()
            var cursor: Int64 = 0
            var ready = ArraySlice<File>()
            let timing = service as? any FolderTransferTimingReporting
            var first: File?
            do {
                while true {
                    try Task.checkCancellation()
                    if let fatal { throw fatal }
                    if !refused.isEmpty {
                        if active.isEmpty, !walks.recovering {
                            ready = ArraySlice(refused + ready)
                            refused.removeAll()
                            if admission.draining { admission.drained() }
                        }
                    } else if ready.isEmpty {
                        let page = try database.page(kind: .file, after: cursor, limit: 128)
                        if cursor == 0, restored, job.direction == .download, timing?.folderTiming.sample == nil {
                            // A retry can inherit all the checked sizes but
                            // none of the observations that earned its width.
                            qualifyRead = page.contains { $0.member.size != nil }
                        }
                        if let last = page.last {
                            cursor = last.sequence
                            ready = try await stage(page, signals: &signals)[...]
                            filesTaken += page.count - ready.count
                            // A space recheck can consume the last wake-up
                            // from a group that now has a refused OPEN to retry.
                            if ready.isEmpty || !refused.isEmpty { continue }
                        } else if discoveryFinished && active.isEmpty {
                            break
                        }
                    }
                    // Staging can suspend for metadata or a durable reservation.
                    // Discovery may have failed during either operation.
                    try Task.checkCancellation()
                    if let fatal { throw fatal }
                    let qualifying = qualifyRead && measuredDownloadWidth == nil
                    if job.direction == .download, !discoveryStarted,
                       !qualifying || (ready.isEmpty && active.isEmpty) {
                        // No files exist yet on a fresh walk. On restore, let
                        // the first saved page establish a foreground budget
                        // before unvisited siblings can fill that same FIFO.
                        discoveryStarted = true
                        group.addTask { [self] in await discover() }
                    }
                    // A retried download's first GET also times the route.
                    if !ready.isEmpty, !qualifying, !admission.configured {
                        admission.configure(timing?.folderTiming.sample, direction: job.direction,
                                            first: active.isEmpty ? nil : first.map { ($0.credit, $0.continues) })
                        #if REMOTEFILES_SFTP_BENCHMARK
                        stats.width = admission.files
                        #endif
                    }
                    // A failed check may still be draining its other replies. Stop wide
                    // refills now, keeping that file in the active set until it returns.
                    if job.direction == .download { admission.holdRefills(timing?.downloadCheckFailed == true) }
                    // Allow the normal file policy on fast service. A slow
                    // observation bounds simultaneous six-request OPENs to
                    // about 20 s of work before their 60 s byte-idle limit. A retry
                    // starts no wider than thirty-two, and its own files time the rest.
                    let width = measuredDownloadWidth ?? (qualifying ? 1 : .max)
                    let handles = active.count + walks.extra
                    if refused.isEmpty, openingWalks.isEmpty || handles < FolderFileWindow.distantFiles,
                       walks.extra == 0 || handles < admission.files,
                       active.count < walks.files(listing: !discoveryFinished),
                       width > FolderFileWindow.ordinary || (restored && width == FolderFileWindow.ordinary) || active.count < width,
                       let next = ready.first,
                       admission.admit(size: next.credit, resume: next.continues, active: active.count, reserved: credit) {
                        ready.removeFirst()
                        filesTaken += 1
                        active[next.member.id] = 0
                        admission.started(next.member.id)
                        if qualifying { first = next }
                        #if REMOTEFILES_SFTP_BENCHMARK
                        stats.width = max(stats.width, admission.files)
                        stats.peak = max(stats.peak, active.count)
                        #endif
                        credit += next.credit
                        if width < FolderFileWindow.ordinary {
                            // Time everything issued before the first answer. The
                            // job's first GET can pay for the login, so keep
                            // measuring until the ordinary window is earned.
                            if openings == nil { openings = OpeningCohort(start: await metadataNow()) }
                            if openings?.answered == false { openings?.waiting.insert(next.member.id) }
                        }
                        group.addTask { [self] in await send(next) }
                        continue
                    }
                    // A listing page, completed file, or terminal failure wakes
                    // this loop. The signal carries no data and can coalesce.
                    if await signals.next() == nil { throw CancellationError() }
                }
            } catch {
                fatal = fatal ?? error
                group.cancelAll()
            }
        }
    }

    private typealias SizeCheck = Result<TransferSourceVersion, Error>

    /// No more than 32 independent names from the current journal page. Each
    /// needs two REALPATHs and a STAT. Finish the wave before refilling, so a
    /// slow reply cannot build a backlog of out-of-order results or requests.
    private func checkSizes(_ rows: ArraySlice<FolderLedger.Row>) async throws -> [Int: SizeCheck] {
        var width = sizeCheckWidth
        if discoveryStarted, !discoveryFinished, let limit = measuredDownloadWidth, limit <= 32 {
            // A walk can queue behind a refill at OPEN, READDIR and CLOSE.
            // Spend at most an eighth of its ten-second budget per refill,
            // retaining a single check when the channel is especially slow.
            width = min(width, max(1, limit / 8))
        }
        let missing = rows.indices.lazy.filter { rows[$0].member.size == nil }.prefix(width)
        guard missing.count > 1 else { return [:] }
        return try await withThrowingTaskGroup(of: (Int, SizeCheck).self) { group in
            for index in missing {
                try Task.checkCancellation()
                let path = absolute(rows[index].member)
                group.addTask { [service] in
                    try Task.checkCancellation()
                    do { return (index, .success(try await service.details(path))) }
                    catch {
                        if Self.stopsJob(error) { throw error }
                        return (index, .failure(error))
                    }
                }
            }
            var results: [Int: SizeCheck] = [:]
            do {
                while let (index, result) = try await group.next() {
                    results[index] = result
                }
            } catch {
                // Cancel the walk and any active files before joining a
                // sibling probe that may itself need time to drain.
                fatal = fatal ?? error
                throw error
            }
            return results
        }
    }

    private func downloadSpace() throws -> UInt64? {
        guard job.direction == .download, let capacity = available(locations.directory) else { return nil }
        let value = UInt64(clamping: capacity)
        guard value >= reserve else { throw FolderTransferFailure.space }
        var free = value - reserve
        // An OPEN refused during a drain has left active but still needs
        // its full write allowance when the scheduler retries it.
        for file in refused {
            guard file.credit <= free else { throw FolderTransferFailure.space }
            free -= file.credit
        }
        return free
    }

    private func checkedTotal(adding additional: UInt64) throws -> UInt64 {
        let listed = try database.totals().listedBytes
        guard listed <= budget, additional <= budget - listed else { throw FolderTransferFailure.space }
        return listed + additional
    }

    private func stage(_ page: [FolderLedger.Row], signals: inout AsyncStream<Void>.Iterator) async throws -> [File] {
        var staged: [File] = []
        let downloading = job.direction == .download
        _ = try checkedTotal(adding: 0)
        let space = try downloadSpace()
        let activeAtSample = credit
        var free = space ?? budget
        var additional: UInt64 = 0
        var confirmed: [Data: Bool] = [:]
        var changed: [FolderMember] = []
        var checks: [Int: SizeCheck] = [:]
        for index in page.indices {
            var member = page[index].member
            try Task.checkCancellation()
            if let fatal { throw fatal }
            if !downloading {
                guard !member.state.needsReview else { throw FolderTransferFailure.publication }
                let parent = RemotePath.components(of: member.path).dropLast().joined(separator: "/")
                let key = Data(parent.utf8)
                if confirmed[key] == nil { confirmed[key] = try confirmedParent(member) }
                if confirmed[key] != true { continue }
            } else if member.size == nil {
                // Some listings omit SIZE. Obtain a checked version only for
                // those names, before issuing any GET or charging this page.
                // A guessed per-page allowance cannot cover later pages safely.
                do {
                    // Start alone, including after a failed wave. Measure
                    // joined replies so a slow FIFO server cannot accumulate
                    // 32 three-request checks behind a single success.
                    if checks.isEmpty {
                        let start = await metadataNow()
                        try Task.checkCancellation()
                        if sizeCheckWidth > 1 { checks = try await checkSizes(page[index...]) }
                        if checks.isEmpty {
                            checks[index] = .success(try await service.details(absolute(member)))
                        }
                        let end = await metadataNow()
                        let limit = serialProbeLimit(elapsed: start.duration(to: end), requests: 3 * checks.count)
                        measuredDownloadWidth = limit
                        sizeCheckWidth = min(32, limit)
                        try Task.checkCancellation()
                    }
                    guard let result = checks.removeValue(forKey: index) else { throw FolderLedger.Failure.invalidLedger }
                    let details = try result.get()
                    try Task.checkCancellation()
                    guard member.modifiedAt == nil || member.modifiedAt == details.modifiedAt
                    else { throw RemoteResourceError.changed }
                    guard details.size <= fileLimit else { throw RemoteUploadError.tooLarge(fileLimit) }
                    member.size = details.size
                    member.modifiedAt = details.modifiedAt
                    additional += details.size
                } catch {
                    if Self.stopsJob(error) { throw error }
                    sizeCheckWidth = 1
                    member.state = .failed
                    member.problem = note(error, for: member)
                    changed.append(member)
                    continue
                }
            }
            if let size = member.size, size > fileLimit {
                member.state = .failed
                member.problem = note(RemoteUploadError.tooLarge(fileLimit), for: member)
                changed.append(member)
                continue
            }
            guard let limit = member.size else { throw FolderTransferFailure.invalid }
            if downloading {
                guard limit <= free else { throw FolderTransferFailure.space }
                free -= limit
            }
            let resume = member.state != .pending && member.versionSize == member.size &&
                member.versionDate == member.modifiedAt && member.modifiedAt != nil
            member.state = .started
            member.problem = nil
            member.versionSize = member.size
            member.versionDate = member.modifiedAt
            changed.append(member)
            staged.append(File(member: member, limit: limit, resume: resume, continues: resume && downloading))
        }
        try Task.checkCancellation()
        if let fatal { throw fatal }
        var total = try checkedTotal(adding: additional)
        if let space, free < activeAtSample {
            // The volume may already reflect some of the active writes.
            // Keep their full window credit and the checked page, then
            // measure once without concurrent writers or progress estimates.
            let pageBytes = space - free
            while !active.isEmpty {
                if await signals.next() == nil { throw CancellationError() }
                try Task.checkCancellation()
                if let fatal { throw fatal }
                // Discovery can spend the remaining quota during the drain.
                total = try checkedTotal(adding: additional)
            }
            guard let remaining = try downloadSpace(), pageBytes <= remaining else { throw FolderTransferFailure.space }
        }
        if downloading && total > job.reservation {
            job.reservation = min(budget, max(total, job.reservation + 64 * 1024 * 1024))
            try snapshot()
            try await update(job, true)
            try Task.checkCancellation()
            // More listing pages may have arrived during the main-actor save.
            _ = try checkedTotal(adding: additional)
        }
        try database.apply(replacing: changed)
        return staged
    }

    /// Either an exclusive OPEN or a later publication can lose its reply.
    /// Each request waits for its own durable intent. The timer guarantees
    /// progress for a partial group, including the very last file.
    private func checkpoint(_ member: FolderMember, phase: FolderMember.State) async throws {
        try Task.checkCancellation()
        if let fatal { throw fatal }
        let previous = uploadPhases[member.id]
        guard active[member.id] != nil, member.state == .started,
              (phase == .writing && previous == nil) || (phase == .publishing && previous == .writing)
        else { throw FolderTransferFailure.invalid }
        var intent = member
        intent.state = phase
        try await withCheckedThrowingContinuation { continuation in
            intents.append((intent, continuation))
            if intents.count >= min(32, active.count) {
                commitIntents()
            } else if intentTimer == nil {
                intentTimer = Task {
                    do { try await Task.sleep(for: .milliseconds(2)) } catch { return }
                    if !Task.isCancelled { commitIntents() }
                }
            }
        }
    }

    /// Persist a definite refusal before performing any follow-up network
    /// operations. A denied link may still be followed by a successful rename,
    /// so defer the user-facing diagnostic until the attempt actually ends.
    private func recordRefusal(_ member: FolderMember, phase: FolderMember.State) throws {
        let current = uploadPhases[member.id]
        guard active[member.id] != nil, (current == .writing && (phase == .failed || phase == .writing)) ||
            (current == .publishing && phase == .writing) else { throw FolderTransferFailure.invalid }
        var refused = member
        refused.state = phase
        refused.problem = RemoteUploadError.refused.localizedDescription
        do {
            try database.apply(replacing: [refused])
            // A file still being written counts as unconfirmed, and never as failed.
            if phase == .failed { retryingPublication.insert(member.id) }
            uploadPhases[member.id] = phase
        } catch {
            fatal = fatal ?? error
            throw error
        }
    }

    private func commitIntents() {
        intentTimer?.cancel()
        intentTimer = nil
        let waiting = intents
        intents.removeAll(keepingCapacity: true)
        do {
            if let fatal { throw fatal }
            try database.apply(replacing: waiting.map { $0.0 })
            for (member, continuation) in waiting {
                retryingPublication.remove(member.id)
                uploadPhases[member.id] = member.state
                continuation.resume()
            }
        } catch {
            fatal = fatal ?? error
            for (_, continuation) in waiting { continuation.resume(throwing: error) }
        }
    }

    /// Revocation must survive a stopped task and an outstanding CLOSE. The
    /// database and the private name are independent ways to prevent reuse.
    private func invalidateDownloads(_ members: [FolderMember]) {
        guard !members.isEmpty else { return }
        let rejected = members.map { member in
            var rejected = member
            rejected.versionSize = nil
            rejected.versionDate = nil
            return rejected
        }
        var recorded = false
        do {
            try database.apply(replacing: rejected)
            recorded = true
        } catch {
            // Preserve a journal failure even when Pause has already won.
            fatal = error
        }
        for member in rejected {
            do { try locations.discardChangedPartial(member) }
            catch {
                fatal = fatal ?? error
                if !recorded {
                    do { try locations.markChangedPartial(member) }
                    catch { unrecordedDownloadChanges.insert(member.id) }
                }
            }
        }
    }

    private func send(_ file: File) async {
        var member = file.member
        let id = member.id
        let downloading = job.direction == .download
        var download: FolderDownloadAttempt?
        var attempt: FolderUploadAttempt?
        defer {
            uploadPhases.removeValue(forKey: id)
            downloads.removeValue(forKey: id)
            admission.finish(id, size: file.credit, resume: file.continues)
            inFlight -= active.removeValue(forKey: id) ?? 0
            credit -= file.credit
            closed(id)
        }
        do {
            try Task.checkCancellation()
            let path = absolute(member)
            let progress: DownloadProgressHandler = { [self] sample in
                await receive(sample, for: id, limit: file.limit)
            }
            if downloading {
                // Both names together can only be adopted during the validated
                // restart pass. Fresh work never inherits a later local link.
                let proof = try parent(of: member, in: database)
                guard try locations.published(member, publish: false, parent: proof) == nil
                else { throw FolderTransferFailure.conflict }
                let version = file.resume ? RemoteFileVersion(size: member.versionSize, modifiedAt: member.versionDate) : nil
                let receipt = FolderDownloadAttempt { [self] in await invalidateDownloads([file.member]) }
                download = receipt
                downloads[id] = receipt
                let entry = try await service.get(path, into: locations.partial(member), size: member.size,
                                                  date: member.modifiedAt, limit: Int(file.limit),
                                                  resume: version, attempt: receipt, progress: progress)
                guard entry.kind == .file, entry.path.utf8.elementsEqual(path.utf8),
                      member.size == nil || member.size == entry.size,
                      member.modifiedAt == nil || member.modifiedAt == entry.modifiedAt
                else {
                    await receipt.sourceChanged()
                    throw FolderTransferFailure.conflict
                }
                try Task.checkCancellation()
                guard !receipt.invalidated else { throw RemoteResourceError.changed }
                // The date read beside the bytes, which the listing may have left out.
                guard let size = try locations.published(member, publish: true, date: entry.modifiedAt, parent: proof)
                else { throw FolderTransferFailure.invalid }
                member.bytes = size
                if member.size == nil { member.size = member.bytes }
            } else {
                try locations.validateSource(member)
                let version = TransferSourceVersion(size: file.limit, modifiedAt: member.modifiedAt)
                let receipt = FolderUploadAttempt(
                    requiresExclusivePublication: job.requiresExclusivePublication == true,
                    rejected: { [self] phase in try await recordRefusal(file.member, phase: phase) },
                    checkpoint: { [self] phase in try await checkpoint(file.member, phase: phase) }
                )
                attempt = receipt
                let entry = try await service.put(path, from: locations.file(member), id: id, version: version,
                                                  resume: file.resume, attempt: receipt,
                                                  progress: progress)
                // The remote publication may have won a race with cancellation.
                guard uploadPhases[id] == .publishing, entry.kind == .file, entry.path.utf8.elementsEqual(path.utf8),
                      entry.size == version.size
                else { throw FolderTransferFailure.conflict }
                member.bytes = version.size
            }
            member.state = .complete
        } catch {
            retryingPublication.remove(id)
            if case RemoteFileError.timedOut = error { job.timedOut = true }
            // With no other handle open, a refusal says nothing about their limit.
            let alone = active.count == 1 && !discoveryStarted
            if downloading, !Self.stopsJob(error) {
                // A refused file never reports progress, but must not leave
                // the retry waiting for one that opens.
                await openingAnswered(id, opened: false, answered: Self.answeredLookups(error))
            }
            let openRefused: Bool
            if downloading {
                openRefused = error is SFTPRemoteFileService.ReadOpenRefusal && !alone
            } else {
                // The journal already holds the refusal, so a crash finds no
                // intent. The last file refused may have only refused peers.
                openRefused = attempt?.refusedOpen == true && uploadPhases[id] == .failed && !Self.stopsJob(error) &&
                    fatal == nil && (!alone || !refused.isEmpty)
            }
            if openRefused, active[id] == 0,
               downloading && walks.refuse(id) || !Task.isCancelled && admission.deferOpen(id, retried: file.retriedOpen) {
                // Only a refused OPEN can be retried here, after every issued
                // handle has drained. A second refusal is a normal file error.
                // An upload starts again from its absence checks and a new intent.
                // If the server left the refused file behind, that name is taken
                // and the retry fails without writing.
                var retry = file
                retry.retriedOpen = true
                refused.append(retry)
                if !downloading { retryingPublication.insert(id) }
                filesTaken -= 1
                draining?(.refused(refused.count))
                return
            }
            let exhausted = (error as? POSIXError).map { [.EMFILE, .ENFILE].contains($0.code) } ?? false
            admission.fileFailed(lasting: exhausted || error is SFTPRemoteFileService.ReadOpenRefusal || Self.stopsJob(error))
            var failure = (error as? SFTPRemoteFileService.ReadOpenRefusal)?.reported ?? error
            switch error {
            case is CancellationError, RemoteFileError.timedOut:
                if let decided = attempt?.failureBeforeStop {
                    // A later stop still ends admission, even when the member's
                    // own failure (such as a name conflict) would allow a refill.
                    fatal = fatal ?? error
                    failure = decided
                }
            default: break
            }
            let error = failure
            if let attempt, uploadPhases[id] != nil {
                switch attempt.outcome {
                case .publication:
                    // No acknowledgement, or a failed cleanup after a
                    // successful link. Neither name is safe to overwrite.
                    fatal = fatal ?? error
                    return
                case .temporary:
                    // Including an acknowledged refusal of the final name.
                    // Only an independently verified temporary prefix may
                    // now be reviewed. Never accept a later matching final.
                    member.state = .writing
                    if !(error is CancellationError) { member.problem = note(error, for: member) }
                    fatal = fatal ?? error
                    dirty.append(member)
                    do { try flush() } catch { fatal = error }
                    return
                case .untouched:
                    // A refused OPEN, or cancellation before the request.
                    // Clear the durable intent even if the caller cancelled.
                    if error is CancellationError {
                        member.state = .started
                        dirty.append(member)
                        fatal = fatal ?? error
                        return
                    }
                }
            }
            if case RemoteResourceError.changed = error { await download?.sourceChanged() }
            if download?.invalidated == true {
                // Never restore the superseded version in a later failure row.
                // Cancellation can leave the already corrected start row alone.
                member.versionDate = nil
                member.versionSize = nil
                if error is CancellationError, unrecordedDownloadChanges.contains(id) {
                    dirty.append(member)
                }
            }
            if admission.expanded, exhausted { fatal = fatal ?? error }
            if Self.stopsJob(error) { fatal = fatal ?? error }
            if error is CancellationError { return }
            member.state = .failed
            member.problem = note(error, for: member)
        }

        dirty.append(member)
        do {
            let first = !began && member.state == .complete
            if first { began = true }
            if first || dirty.count >= Self.completionBatch || member.state == .failed {
                try flush()
                // Do not count a file again as in-flight after its commit.
                inFlight -= active[id] ?? 0
                active[id] = 0
                try await report(force: first)
            }
        } catch { fatal = fatal ?? error }
    }

    private func receive(_ sample: DownloadProgress, for id: UUID, limit: UInt64) async {
        guard let previous = active[id] else { return }
        if previous == 0 { walks.opened(id) }
        if previous == 0 || sample.isComplete { admission.observe(sample, id: id, size: limit) }
        guard sample.receivedBytes <= limit, sample.receivedBytes >= previous else { return }
        active[id] = sample.receivedBytes
        inFlight += sample.receivedBytes - previous
        // The first progress report follows two REALPATHs, OPEN and
        // the three post-OPEN checks. No byte-idle deadline is renewed.
        await openingAnswered(id, opened: true)
        // A file in the last packet is still waiting for close and publication.
        if !sample.isComplete && sample.receivedBytes > 0 && sample.receivedBytes < limit {
            do { try await report() } catch { fatal = fatal ?? error }
        }
    }

    private func openingAnswered(_ id: UUID, opened: Bool, answered: Bool = true) async {
        guard openings?.waiting.remove(id) != nil else { return }
        if opened { openings?.opened += 1 } else if answered { openings?.refused += 1 }
        openings?.answered = true
        guard let cohort = openings, cohort.waiting.isEmpty else { return }
        openings = nil
        let end = await metadataNow()
        let elapsed = cohort.start.duration(to: end)
        if cohort.opened > 0 {
            // Charge the whole interval to the files that opened. Later
            // cohorts can only raise the first estimate made this way.
            let limit = serialProbeLimit(elapsed: elapsed, requests: 6 * cohort.opened)
            measuredDownloadWidth = widthFromRefusals ? limit : max(measuredDownloadWidth ?? 1, limit)
            widthFromRefusals = false
        } else {
            // Without a proven reply keep one GET and one walk at a time. Two
            // REALPATHs earn some overlap, but the next OPEN must still be timed.
            let limit = cohort.refused == 0 ? 1 : min(8, serialProbeLimit(elapsed: elapsed, requests: 2 * cohort.refused))
            if measuredDownloadWidth == nil { widthFromRefusals = true }
            measuredDownloadWidth = max(measuredDownloadWidth ?? 1, limit)
        }
        events.continuation.yield()
    }

    /// Failures that a GET can only report after both REALPATH replies. Others
    /// can precede the first request, or come from a login that never finished.
    private static func answeredLookups(_ error: Error) -> Bool {
        switch error {
        case is SFTPRemoteFileService.ReadOpenRefusal,
             RemoteFileError.notFound, RemoteFileError.permissionDenied, RemoteFileError.unsupportedFile,
             RemoteResourceError.changed, RemoteResourceError.outsideDocument,
             RemoteDocumentLinkError.outsideConnection: return true
        default: return false
        }
    }

    private func flush() throws {
        guard !dirty.isEmpty else { return }
        do { try database.apply(replacing: dirty) }
        catch {
            fatal = error
            throw error
        }
        let saved = dirty
        dirty.removeAll(keepingCapacity: true)
        if job.direction == .download {
            if !unrecordedDownloadChanges.isEmpty {
                for member in saved where member.versionSize == nil { unrecordedDownloadChanges.remove(member.id) }
            }
            for member in saved where member.state == .complete {
                try locations.releasePartial(member, parent: parent(of: member, in: database))
            }
        }
    }
}
