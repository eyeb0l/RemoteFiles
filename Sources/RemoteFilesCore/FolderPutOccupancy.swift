#if REMOTEFILES_SFTP_BENCHMARK
import Foundation

/// Optional experiment owned by the folder worker. A and B collect the same
/// phase observations. Only a qualifying B changes admission or WRITE depth.
struct FolderPutOccupancy: Sendable {
    enum Arm: String, Sendable { case control = "A", staged = "B" }
    struct Probe: Sendable {
        let arm: Arm
        let collect: @Sendable ([String: Double]) -> Void
    }

    static let total = 160, front = 80, probes = 32, requests = 500
    static let minimumFiles = 512, qualifyingCompletions = 32
    static let capacityInterval = 128
    private let probe: Probe
    private var tiny = true, captured = 0
    private var baseline: Duration?
    private(set) var staged = false
    private var stopped = false, checks = 0, nextCheck = 0
    private var refusal = false, missingLinks = false, pressure = false
    private var admissions = 0, above100 = 0, completed = 0
    private var acknowledgements = 0, timingBackoffs = 0, maximumACK = Duration.zero
    private var firstAdmission: ContinuousClock.Instant?, firstExtra: Duration?
    private var debt = 0, peakDebt = 0, peakReview = 0, peakCharged = 0
    private var peakBytes: UInt64 = 0, peakLive: UInt64 = 0
    private var debtBlocks = 0, frontBlocks = 0, probeBlocks = 0, requestBlocks = 0

    init(_ probe: Probe) { self.probe = probe }

    /// Observe the complete coordinated capture, not a prefix of a ready page.
    mutating func capture(_ members: [FolderMember]) {
        tiny = tiny && members.allSatisfy {
            $0.kind == .file && $0.state == .pending && (1...1024).contains($0.size ?? 0)
        }
        captured += members.count
    }

    mutating func configure(files: Int, skipped: Int, width: Int, latency: Duration?,
                            alone: Bool, capacity: () -> Int) {
        baseline = latency
        guard probe.arm == .staged, tiny, captured == files, files >= Self.minimumFiles, skipped == 0,
              width == FolderFileWindow.distantFiles, let latency, latency >= .milliseconds(100) else { return }
        checkCapacity(alone: alone, capacity: capacity)
        staged = !stopped
    }

    private mutating func checkCapacity(alone: Bool, capacity: () -> Int) {
        checks += 1
        nextCheck = admissions + Self.capacityInterval
        if !alone || capacity() < Self.total { pressure = true; stopped = true }
    }

    /// A veto is sticky. Keep accounting for every live file through drain.
    /// Do not enlarge the initial 100 until real publications have succeeded.
    mutating func limit(width: Int, size: UInt64, resume: Bool, alone: Bool, capacity: () -> Int) -> Int {
        guard staged else { return width }
        if !alone || resume || !(1...1024).contains(size) { pressure = true; stopped = true }
        if !stopped, admissions >= nextCheck { checkCapacity(alone: alone, capacity: capacity) }
        // Count the first binding limit per attempted refill. Notifications
        // can coalesce, so these are neither file counts nor elapsed time.
        if !waiting.isEmpty || reserved + Phase.preflight.cost > Self.requests { requestBlocks += 1; return 0 }
        if phases.count + debt >= Self.total { debtBlocks += 1; return 0 }
        if frontCount >= Self.front { frontBlocks += 1; return 0 }
        if count[Phase.preflight.rawValue] >= Self.probes { probeBlocks += 1; return 0 }
        if stopped { return min(width, FolderFileWindow.ordinary) }
        guard width == FolderFileWindow.distantFiles, completed >= Self.qualifyingCompletions else { return width }
        return Self.total
    }

    mutating func refused() { refusal = true; stopped = true }
    mutating func acknowledged(_ elapsed: Duration) {
        acknowledgements += 1
        maximumACK = max(maximumACK, elapsed)
    }
    mutating func backedOff() { timingBackoffs += 1 }
    mutating func committed(_ pending: Int) { peakReview = max(peakReview, pending) }
    mutating func flushed() { debt = 0 }
    mutating func live(_ bytes: UInt64) { peakLive = max(peakLive, bytes) }

    enum Point: Sendable { case closing(hasLinks: Bool), checked }
    struct Observer: Sendable {
        let singleWrite: Bool
        let reached: @Sendable (Point, TransferActivity) async throws -> Void
    }

    private enum Phase: Int, CaseIterable, Sendable {
        case preflight, data, closing, tail
        var cost: Int {
            switch self {
            case .preflight: return 4
            case .data: return 2 // One OPEN or WRITE plus room for a cleanup CLOSE.
            case .closing: return 5
            case .tail: return 3
            }
        }
    }

    /// Only this transition can need more credit. A live handle retains
    /// its two credits while waiting, outside the publication gate.
    struct Waiter: Sendable {
        let id: UUID
        let since: ContinuousClock.Instant
        fileprivate let turn = FirstOutcome<Void>()
        var resolved: Bool { turn.isResolved }

        func wait(activity: TransferActivity) async throws {
            guard activity.setQueued?(true) != false else { throw RemoteFileError.timedOut }
            defer { _ = activity.setQueued?(false) }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { turn.install($0) }
            } onCancel: { turn.resolve(.failure(CancellationError())) }
        }
    }

    private var phases: [UUID: (Phase, ContinuousClock.Instant)] = [:]
    private var count = [Int](repeating: 0, count: Phase.allCases.count)
    private var peak = [Int](repeating: 0, count: Phase.allCases.count)
    private var elapsed = [Duration](repeating: .zero, count: Phase.allCases.count)
    private var waiting: [Waiter] = []
    private var queued = 0, peakQueued = 0, waitTime = Duration.zero
    private var peakFront = 0, peakHandles = 0, peakReserved = 0
    private(set) var reserved = 0
    private var frontCount: Int { phases.count - count[Phase.tail.rawValue] }
    private var canClose: Bool { reserved + Phase.closing.cost - Phase.data.cost <= Self.requests }

    private mutating func move(_ id: UUID, from old: Phase?, to new: Phase?, at now: ContinuousClock.Instant) {
        let previous = phases.removeValue(forKey: id)
        precondition(previous?.0 == old)
        if let (phase, start) = previous {
            count[phase.rawValue] -= 1
            elapsed[phase.rawValue] += start.duration(to: now)
            reserved -= phase.cost
        }
        if let new {
            phases[id] = (new, now)
            count[new.rawValue] += 1
            peak[new.rawValue] = max(peak[new.rawValue], count[new.rawValue])
            reserved += new.cost
            peakReserved = max(peakReserved, reserved)
            peakFront = max(peakFront, frontCount)
            peakHandles = max(peakHandles, frontCount - count[Phase.preflight.rawValue])
        }
    }

    mutating func admit(_ id: UUID, bytes: UInt64, at now: ContinuousClock.Instant = .now) {
        if firstAdmission == nil { firstAdmission = now }
        if phases.count >= FolderFileWindow.distantFiles {
            above100 += 1
            if firstExtra == nil { firstExtra = firstAdmission?.duration(to: now) }
        }
        admissions += 1
        move(id, from: nil, to: .preflight, at: now)
        peakBytes = max(peakBytes, bytes)
        peakCharged = max(peakCharged, phases.count + debt)
    }

    mutating func writing(_ id: UUID, at now: ContinuousClock.Instant = .now) {
        move(id, from: .preflight, to: .data, at: now)
        grant(at: now)
    }

    mutating func closing(_ id: UUID, hasLinks: Bool, at now: ContinuousClock.Instant = .now) -> Waiter? {
        if !hasLinks { missingLinks = true; stopped = true }
        if staged && (!waiting.isEmpty || !canClose) {
            let waiter = Waiter(id: id, since: now)
            waiting.append(waiter)
            queued += 1
            peakQueued = max(peakQueued, waiting.count)
            return waiter
        }
        move(id, from: .data, to: .closing, at: now)
        return nil
    }

    mutating func withdraw(_ waiter: Waiter, at now: ContinuousClock.Instant = .now) {
        waiting.removeAll { $0.turn === waiter.turn }
        grant(at: now)
    }

    private mutating func grant(at now: ContinuousClock.Instant) {
        while canClose, let next = waiting.first {
            waiting.removeFirst()
            if next.turn.resolve(.success(())) {
                move(next.id, from: .data, to: .closing, at: now)
                waitTime += next.since.duration(to: now)
            }
        }
    }

    mutating func checked(_ id: UUID, at now: ContinuousClock.Instant = .now) {
        move(id, from: .closing, to: .tail, at: now)
        grant(at: now)
    }

    /// An uncommitted completion still occupies one recovery slot. This
    /// transfer of ownership is synchronous with the child's existing defer.
    mutating func finish(_ id: UUID, completed success: Bool, dirty: Int, at now: ContinuousClock.Instant = .now) {
        precondition(phases[id] != nil)
        if success { completed += 1 }
        move(id, from: phases[id]?.0, to: nil, at: now)
        debt = dirty
        peakDebt = max(peakDebt, dirty)
        grant(at: now)
    }

    var metrics: [String: Double] {
        var result: [String: Double] = [
            "putStaged": staged ? 1 : 0, "putAdmissions": Double(admissions), "putAbove100": Double(above100),
            "putFinished": Double(completed), "putCapacityChecks": Double(checks), "putPressure": pressure ? 1 : 0,
            "putMissingHardLinks": missingLinks ? 1 : 0, "putPeakProgressDebtBytes": Double(peakLive),
            "putChargedBlocks": Double(debtBlocks), "putFrontBlocks": Double(frontBlocks),
            "putPreflightBlocks": Double(probeBlocks), "putRequestBlocks": Double(requestBlocks),
            "putRefusal": refusal ? 1 : 0, "putTinyACKs": Double(acknowledgements),
            "putTimingBackoffs": Double(timingBackoffs), "putMaxACKMS": maximumACK / .milliseconds(1),
            "putPeakFront": Double(peakFront), "putPeakHandleReservations": Double(peakHandles),
            "putPeakPhaseWeight": Double(peakReserved), "putPeakCharged": Double(peakCharged),
            "putPeakBytes": Double(peakBytes), "putPeakReview": Double(peakReview), "putPeakProgressDebt": Double(peakDebt),
            "putCloseWaits": Double(queued), "putPeakCloseWaits": Double(peakQueued), "putCloseWaitMS": waitTime / .milliseconds(1),
            "putRemainingFiles": Double(phases.count), "putRemainingWaits": Double(waiting.count),
            "putRemainingRequests": Double(reserved), "putRemainingProgressDebt": Double(debt)
        ]
        if staged { result["putPeakRequestReservations"] = Double(peakReserved) }
        for (index, name) in ["Preflight", "Data", "Closing", "Tail"].enumerated() {
            result["putPeak" + name] = Double(peak[index])
            result["put" + name + "MS"] = elapsed[index] / .milliseconds(1)
        }
        if let baseline { result["putRootRTTMS"] = baseline / .milliseconds(1) }
        if let firstExtra { result["putFirstAbove100MS"] = firstExtra / .milliseconds(1) }
        return result
    }

    func report() { probe.collect(metrics) }
}
#endif
