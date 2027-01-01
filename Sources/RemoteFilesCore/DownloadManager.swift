import Foundation
import Observation

/// Opt-in transport cleanup for a completed foreground job, or a window's connection changed, reset or
/// edited. Explicit disconnect and background lifecycle still clear unlocked identities.
public protocol RemoteFileSessionClosing: Sendable {
    func closeSessionPreservingUnlockedIdentities() async
}

public enum ManagedDownloadState: String, Codable, Sendable {
    case queued, downloading, paused, pendingFinalization, completed, cancelled, interrupted, failed
}

public struct ManagedDownload: Identifiable, Codable, Sendable {
    public let id: UUID
    public let profile: ConnectionProfile
    public let path: String
    /// A saved index's original canonical boundary, retained across retries and relaunches.
    /// Missing in older manifests means an ordinary folder-selected download.
    public let canonicalRoot: String?
    public let filename: String
    public let expectedBytes: UInt64?
    public var state: ManagedDownloadState
    public var receivedBytes: UInt64
    public var message: String?
    /// The remote file's size and modification time when the kept partial bytes were
    /// received. Nil means no partial bytes are kept and Retry starts at byte zero.
    /// Missing in older manifests.
    public var partialVersion: RemoteFileVersion?
    /// Fully received files retain their storage reservation while protection is pending.
    public var retainsDownloadedBytes: Bool { state == .completed || state == .pendingFinalization }
    public var isPending: Bool { state == .queued || state == .downloading }
    /// A paused, interrupted or failed transfer whose received bytes are kept so Retry can continue.
    public var keepsPartialBytes: Bool {
        partialVersion != nil && receivedBytes > 0 && (state == .paused || state == .interrupted || state == .failed)
    }
    public var progress: DownloadProgress {
        .init(receivedBytes: receivedBytes, totalBytes: expectedBytes, isComplete: state == .completed)
    }
}

extension SavedQueueEncoder where Item == ManagedDownload {
    func encodeDownloads(_ queue: SavedQueue<ManagedDownload>) throws -> Data {
        // A manager never reuses a UUID or replaces its profile, paths, name or listed size.
        // Compare every mutable field, including the exact spelling of a new message.
        try encode(queue) { old, new in
            old.state == new.state && old.receivedBytes == new.receivedBytes && old.partialVersion == new.partialVersion
                && old.message.map(RemotePathKey.init) == new.message.map(RemotePathKey.init)
        }
    }
}

public enum DownloadManagerError: LocalizedError {
    case queueFull, storageFull, deviceStorageFull, unavailable
    public var errorDescription: String? {
        switch self {
        case .queueFull: return "The download list is full. Remove an item before adding another."
        case .storageFull: return "Downloads use at most \(DownloadManager.maximumStoredBytes / (1024 * 1024 * 1024)) GiB. Remove a completed download to make room."
        case .deviceStorageFull: return "This device doesn't have enough free storage for this download. Downloads keep 1 GiB free. Free up storage, then Retry."
        case .unavailable: return "This download is not available. Download it again."
        }
    }
}

/// Files whose bytes have all arrived wait here while another is checked, protected and saved, so that several
/// arriving together leave the main actor free between them. An interruption counts them as received.
@MainActor final class FinishingTurns {
    private var finishing: UUID?
    private var turns: [(id: UUID, begin: CheckedContinuation<Void, Never>)] = []
    /// Those waiting, until their turn has begun.
    private(set) var received: Set<UUID> = []
    func turnToFinish(_ id: UUID) async {
        guard finishing != nil else { finishing = id; return }
        received.insert(id)
        await withCheckedContinuation { turns.append((id, $0)) }
        received.remove(id)
    }
    /// Every file calls this as it ends. One that failed before its turn has none to give away.
    func nextTurn(after id: UUID) {
        guard finishing == id else { return }
        let next = turns.isEmpty ? nil : turns.removeFirst()
        finishing = next?.id
        next?.begin.resume()
    }
}

/// Only a burst of successful, single-read files on this lane can earn a wider refill.
/// Empty files can show round-trip delay but cannot establish a payload rate.
struct SmallDownloadPacing {
    static let initialFiles = 16, initialBytes = 192 * 1024
    enum Window: Equatable {
        case empty, upTo64Bytes, tiny, small
        init?(_ size: UInt64?) {
            guard let size, size <= 12 * 1024 else { return nil }
            switch size {
            case 0: self = .empty
            case 1...64: self = .upTo64Bytes
            case 65...1024: self = .tiny
            default: self = .small
            }
        }
        // For the shortest files protocol overhead dominates payload. Spend the extra
        // handles only on long round trips and never lend this evidence to larger files.
        var minimumLatency: Duration { self == .upTo64Bytes ? .milliseconds(100) : .milliseconds(30) }
        var maximumFiles: Int { self == .small ? 48 : 32 }
        var maximumBytes: UInt64 {
            switch self {
            case .empty: return 0
            case .upTo64Bytes: return 2 * 1024
            case .tiny: return 32 * 1024
            case .small: return 384 * 1024
            }
        }
        /// Minimum observed payload and the time allowed to deliver a whole window at that rate.
        var rateCheck: (minimumBytes: UInt64, windowTime: Duration)? {
            switch self {
            case .empty: return nil
            case .upTo64Bytes: return (512, .milliseconds(8))
            case .tiny: return (8 * 1024, .milliseconds(8))
            case .small: return (64 * 1024, .milliseconds(40))
            }
        }
        func tooSlow(delivered: UInt64, span: Duration, shortest: Duration) -> Bool {
            if span > shortest / 4 || (self != .small && span > .milliseconds(8)) { return true }
            guard let check = rateCheck, delivered >= check.minimumBytes, span > .zero else { return false }
            return Double(delivered) * (check.windowTime / span) < Double(maximumBytes)
        }
    }

    private struct Sample {
        let bytes: UInt64
        let sent, arrival: ContinuousClock.Instant
        let latency: Duration
        func agrees(with reference: Duration, in window: Window) -> Bool {
            latency >= window.minimumLatency && latency <= reference + reference / 4 && reference <= latency + latency / 4
        }
    }
    private enum Read {
        case checkpoint(ContinuousClock.Instant), started(ContinuousClock.Instant, UInt64), arrived(Sample), stale, inconsistent
        var waitingSince: ContinuousClock.Instant? {
            switch self {
            case .checkpoint(let start), .started(let start, _): return start
            default: return nil
            }
        }
        var blocksWidening: Bool {
            if case .inconsistent = self { return true }
            return false
        }
    }
    private var reads: [UUID: Read] = [:]
    private var burst: [Sample] = []
    private var arrivals: [Sample] = []
    private var unchecked: (first: Int, sent: ContinuousClock.Instant, arrival: ContinuousClock.Instant)?
    private var sampling: Window?
    private var credit: (until: ContinuousClock.Instant, latency: Duration)?

    /// Inspect the limits without deciding whether a new file may start.
    func grantedWindow(at now: ContinuousClock.Instant) -> Window? {
        guard let credit, now <= credit.until else { return nil }
        return sampling
    }

    mutating func claimRefill(at now: ContinuousClock.Instant) -> Window? {
        guard let credit, let sampling = grantedWindow(at: now) else { return nil }
        // A silent peer can already be outside the same tolerance as a late reply.
        // Empty files report only after both the EOF probe and CLOSE.
        let longest = credit.latency + credit.latency / 4
        let cutoff = now - (sampling == .empty ? longest * 2 : longest)
        if reads.values.contains(where: { ($0.waitingSince ?? now) < cutoff }) {
            reset()
            return nil
        }
        // The evidence can still change while an inconsistent peer drains.
        // Settle it only if this admission is otherwise possible.
        guard !reads.values.contains(where: \.blocksWidening), checkDelivery(in: sampling) else { return nil }
        return sampling
    }
    private mutating func sample(_ window: Window) {
        if let sampling, sampling != window { reset() }
        sampling = window
    }
    private mutating func reset(inconsistent id: UUID? = nil) {
        if let id, reads[id]?.blocksWidening == true { return }
        sampling = nil; credit = nil
        burst.removeAll(keepingCapacity: true)
        arrivals.removeAll(keepingCapacity: true)
        unchecked = nil
        // Replies and CLOSEs for older reads can still arrive. They must neither restore the old
        // evidence nor discard a new burst. Don't forget silent peers when discarding their timings.
        reads = reads.mapValues { $0.blocksWidening || $0.waitingSince != nil ? .inconsistent : .stale }
        if let id { reads[id] = .inconsistent }
    }
    mutating func opened(_ id: UUID, version: RemoteFileVersion?, offset: UInt64, listed: UInt64?, at now: ContinuousClock.Instant) {
        // A peer can finish during the version checkpoint, before this file reports any progress.
        // Without an mtime even a known, changed FSTAT size produces a nil version.
        guard offset == 0, let version, version.size == listed, let window = Window(listed) else { reset(inconsistent: id); return }
        sample(window)
        // A stalled checkpoint also withholds extra slots. Its duration must not count as READ latency.
        reads[id] = .checkpoint(now)
    }
    mutating func observe(_ progress: DownloadProgress, id: UUID, listed: UInt64?, at now: ContinuousClock.Instant) {
        guard let listed, let window = Window(listed), progress.totalBytes == listed,
              progress.receivedBytes == listed || (progress.receivedBytes == 0 && !progress.isComplete) else {
            reset(inconsistent: id)
            return
        }
        if progress.isComplete, listed > 0 { return }
        switch reads[id] {
        case .stale?, .inconsistent?: break
        case nil, .checkpoint?:
            guard progress.receivedBytes == 0, !progress.isComplete else { reset(inconsistent: id); return }
            sample(window)
            reads[id] = .started(now, listed)
        case .started(let start, let expected)? where expected == listed && progress.receivedBytes == listed && (listed > 0 || progress.isComplete):
            // Empty files have no positive progress. Their final report follows two dependent
            // requests, the EOF probe and CLOSE. Keep that evidence exclusive to empty files.
            let elapsed = start.duration(to: now)
            let sample = Sample(bytes: listed, sent: start, arrival: now, latency: listed == 0 ? elapsed / 2 : elapsed)
            if let credit, now <= credit.until, !sample.agrees(with: credit.latency, in: window) {
                reset(inconsistent: id)
                return
            }
            reads[id] = .arrived(sample)
            recordArrival(sample, in: window)
        default: reset(inconsistent: id)
        }
    }
    /// Grouping starts only helps a lane whose round trips could earn a wider window. Without an accepted
    /// sample, including after a reset, this file cannot count towards one either.
    func couldEarnWidening(_ id: UUID, in window: Window) -> Bool {
        guard case .arrived(let sample)? = reads[id] else { return false }
        return sample.latency >= window.minimumLatency
    }
    /// Arrival evidence can only veto a refill. Retain it across CLOSEs so the fastest
    /// sixteen finishes cannot hide a slower tail. Timestamps precede the main-actor hop.
    private mutating func recordArrival(_ sample: Sample, in window: Window) {
        // A short local READ cannot qualify. The latency checks on live and pending
        // grants still see it in reads, without maintaining a rate history on the LAN.
        guard sample.latency >= window.minimumLatency else { return }
        // A full window of callbacks can overtake a READ that still overlaps the
        // preceding window. Retire only checked replies that cannot belong to the
        // incoming, pending or still unanswered READs. Never widen on a partial history.
        let width = window.maximumFiles
        if arrivals.count == 2 * width {
            var earliest = min(sample.sent, unchecked?.sent ?? sample.sent)
            for case let .started(sent, _) in reads.values { earliest = min(earliest, sent) }
            let checked = min(width, unchecked?.first ?? width)
            let discard = arrivals.prefix(checked).prefix { $0.arrival <= earliest }.count
            guard discard > 0 else { reset(); return }
            arrivals.removeFirst(discard)
            unchecked?.first -= discard
        }
        let index = arrivals.lastIndex { $0.arrival <= sample.arrival }.map { $0 + 1 } ?? 0
        arrivals.insert(sample, at: index)
        // A delayed callback can fill a gap before the next grant or admission.
        // Check the affected endpoints together once the decision is needed.
        if let unchecked {
            self.unchecked = (min(unchecked.first, index), min(unchecked.sent, sample.sent),
                              max(unchecked.arrival, sample.arrival))
        } else { unchecked = (index, sample.sent, sample.arrival) }
    }

    /// Only the first sixteen READs in flight together get their whole
    /// interval to qualify. Earlier disjoint replies may still await CLOSE.
    private var initialDelivery: Range<Int> {
        for first in arrivals.indices {
            let end = first + Self.initialFiles - 1
            guard end < arrivals.endIndex else { break }
            let anchor = arrivals[first].arrival
            if arrivals[first...end].allSatisfy({ $0.sent < anchor }) { return first..<end }
        }
        return 0..<0
    }

    private mutating func checkDelivery(in window: Window) -> Bool {
        guard let unchecked else { return true }
        self.unchecked = nil
        // Trimming a full history must not give a later group a new allowance.
        let initial = arrivals.count <= window.maximumFiles ? initialDelivery : 0..<0
        for end in unchecked.first..<arrivals.endIndex where arrivals[end].sent < unchecked.arrival {
            // An older READ may have been overtaken and still reach into the prefix.
            if initial.contains(end),
               initial.lowerBound == 0 || arrivals[initial.lowerBound - 1].arrival <= arrivals[end].sent { continue }
            if slowDelivery(through: end, in: window) { reset(); return false }
        }
        return true
    }

    private func slowDelivery(through end: Int, in window: Window) -> Bool {
        let last = arrivals[end]
        var latestStart = last.sent, shortest = last.latency, bytes: UInt64 = 0, count = 0
        func include(_ read: Sample) {
            latestStart = max(latestStart, read.sent)
            shortest = min(shortest, read.latency)
            bytes += read.bytes
            count += 1
        }
        var slow = false
        for index in (0...end).reversed() {
            let first = arrivals[index]
            guard last.sent < first.arrival else { break }
            if latestStart >= first.arrival {
                // A younger READ overtook the last one. The previous group cannot
                // grow. Rebuild with only the READs in flight at this earlier reply.
                if slow { return true }
                latestStart = first.sent; shortest = first.latency; bytes = 0; count = 0
                for peer in arrivals[index...end].dropFirst() where peer.sent < first.arrival { include(peer) }
            }
            include(first)
            let delivered = bytes - first.bytes // The first arrival only starts the clock.
            let full = count >= Self.initialFiles
            let measured = window.rateCheck.map { delivered >= $0.minimumBytes } ?? false
            let span = first.arrival.duration(to: last.arrival)
            slow = (full || measured) && window.tooSlow(delivered: delivered, span: span, shortest: shortest)
            // Prefer a full sample over a few uneven gaps. Check every full suffix
            // so an earlier cluster of fast replies cannot conceal a slowing tail.
            if full && slow { return true }
        }
        return slow
    }

    /// A failed cohort cannot spend credit. Drop fully drained groups without
    /// judging callbacks that can still change before the next admission.
    private mutating func retireDrainedDelivery() {
        let count = arrivals.count
        var end = count
        var earliest: ContinuousClock.Instant?
        while end > 0 {
            // Walk back to a gap in the READs, irrespective of CLOSE order.
            var first = end - 1
            let finish = arrivals[first].arrival
            var start = arrivals[first].sent
            while first > 0, arrivals[first - 1].arrival > start {
                first -= 1
                start = min(start, arrivals[first].sent)
            }
            let pending = reads.values.contains { read in
                switch read {
                case .started(let sent, _): return sent < finish
                case .arrived(let sample): return sample.sent < finish && sample.arrival > start
                default: return false
                }
            }
            if pending { earliest = start }
            else { arrivals.removeSubrange(first..<end) }
            end = first
        }
        guard arrivals.count < count else { return }
        if let earliest, let last = arrivals.last { unchecked = (0, earliest, last.arrival) }
        else { unchecked = nil }
    }

    mutating func completed(_ id: UUID, bytes: UInt64) {
        switch reads.removeValue(forKey: id) {
        case .stale?, .inconsistent?: return
        case .arrived(let sample)? where sample.bytes == bytes: burst.append(sample)
        default: reset(); return
        }
        guard burst.count == Self.initialFiles else { return }
        defer {
            burst.removeAll(keepingCapacity: true)
            if credit == nil, unchecked != nil { retireDrainedDelivery() }
        }
        credit = nil
        // A burst can offer credit, but only an actual refill can spend it.
        // An unrelated CLOSE may be processed between two out-of-order
        // payload callbacks. Leave their rate check to claimRefill.
        guard let sampling, let first = burst.min(by: { $0.arrival < $1.arrival }),
              let last = burst.map(\.arrival).max(), let shortest = burst.map(\.latency).min(),
              shortest >= sampling.minimumLatency, burst.allSatisfy({ $0.latency <= shortest + shortest / 4 }) else { return }
        let span = first.arrival.duration(to: last)
        let delivered = burst.reduce(UInt64(0)) { $0 + $1.bytes } - first.bytes
        guard span > .zero, delivered >= (sampling.rateCheck?.minimumBytes ?? 0),
              !sampling.tooSlow(delivered: delivered, span: span, shortest: shortest) else { return }
        // A peer can report a conflicting READ before these files finish closing.
        // Treat it just as we would if its READ arrived immediately after this grant.
        let conflicts = reads.compactMap { id, read -> UUID? in
            guard case .arrived(let sample) = read, !sample.agrees(with: shortest, in: sampling) else { return nil }
            return id
        }
        if !conflicts.isEmpty {
            reset()
            for id in conflicts { reads[id] = .inconsistent }
            return
        }
        // Allow for the acknowledged close and local finalisation. A stall or idle lane must prove itself again.
        credit = (last + min(.seconds(1), shortest * 2 + .milliseconds(50)), shortest)
    }
}

/// A bounded, persistent queue of original bytes. One lane runs at a time: a single file, or several small ones side
/// by side on one connection. Cancellation keeps a file's place occupied until the transport actually drains.
@MainActor @Observable
public final class DownloadManager {
    private static var sharedManagers: [String: DownloadManager] = [:]
    public static func shared(directory: URL) throws -> DownloadManager {
        let key = LocalStoreKey.path(of: directory)
        if let manager = sharedManagers[key] { return manager }
        let manager = try DownloadManager(directory: directory)
        sharedManagers[key] = manager
        return manager
    }
    /// A transfer streams to disk and continues after an interruption, so neither memory nor one sitting
    /// bounds a file. These bound what the app will hold; `reservedDeviceBytes` guards the device itself.
    nonisolated public static let maximumFileBytes = 16 * 1024 * 1024 * 1024
    nonisolated public static let maximumStoredBytes = 64 * 1024 * 1024 * 1024
    /// Device storage a download never consumes, so a large transfer cannot fill the volume.
    public static let reservedDeviceBytes = 1024 * 1024 * 1024
    public static let maximumItems = 100
    public private(set) var items: [ManagedDownload] = []
    public private(set) var hasPendingDownloads = false
    public private(set) var persistenceError: String?
    /// The file the lane under way began with, until the whole lane has drained. Background time follows this, so
    /// it lasts until the last of several files side by side has finished. For one file's row, see `isActive`.
    public private(set) var activeID: UUID?
    /// Every file being transferred, or still draining after it was stopped.
    public private(set) var activeIDs: Set<UUID> = []
    public func isActive(_ id: UUID) -> Bool { activeIDs.contains(id) }
    /// Starting limits, also the fixed limits on slow links where larger windows hold up browsing
    /// (docs/PERFORMANCE.md). Tests and measurements can pin a different window or disable adaptation.
    static var filesAtOnce = SmallDownloadPacing.initialFiles
    static var bytesAtOnce = SmallDownloadPacing.initialBytes
    @ObservationIgnored var adaptsSmallDownloads = true
    @ObservationIgnored var pacingClock: @Sendable () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored private var keepInitialWindowUntilIdle = false
    private var canAdapt: Bool {
        adaptsSmallDownloads && !keepInitialWindowUntilIdle && Self.filesAtOnce == SmallDownloadPacing.initialFiles
            && Self.bytesAtOnce == SmallDownloadPacing.initialBytes
    }
    public var didChange: (() -> Void)?
    /// App windows coordinate locking across the library when a shared queue stops.
    @ObservationIgnored package var hasForegroundWindow: () -> Bool = { false }
    private let service: (any RemoteFileService)?
    private let directory: URL
    private let fileLimit: Int
    private let totalLimit: Int
    /// One connection's turn: a file alone, or small files side by side. It takes more only while every file it has
    /// had completed, and otherwise drains and closes its session, so a failure is never carried to the next file.
    @MainActor private final class Lane {
        let leader: ManagedDownload
        let service: any RemoteFileService
        let batch: SnapshotTransferBatch?
        let overlapped: Bool
        var members: [UUID] = []
        /// Each file until its run has returned, and what it may still write to storage, until it has stopped writing.
        var runs: [UUID: Task<Void, Never>] = [:]
        var reserved: [UUID: Int] = [:]
        var pacing = SmallDownloadPacing()
        /// A final progress report follows CLOSE, but the worker still owns its reservation.
        /// Only a validated return can join FinishingTurns or contribute a completed sample.
        /// Files on short round trips are left out, so their refills never wait for the group.
        var acknowledgedCloses: [UUID: SmallDownloadPacing.Window] = [:]
        var refillAfterYield: UUID?
        var takesMore = true
        /// OPENs can race. Any of the participants in a wider window could be the one refused by the server.
        var widened: Set<UUID> = []
        /// Files handed back for fewer simultaneous OPENs or a solo retry with more room.
        /// A dropped connection has its own failure accounting in `lost`.
        var deferredRetries: Set<UUID> = []
        /// Which files opened, so the connection was up; and whether one of them has ended for good without
        /// completing. `lost` has those that went back to the queue as the connection dropped, and why (`settleLoss`).
        var opened: Set<UUID> = []
        var endedOne = false
        var lost: [UUID: Error] = [:]
        let finishing = FinishingTurns()
        init(leader: ManagedDownload, service: any RemoteFileService, batch: SnapshotTransferBatch?, overlapped: Bool) {
            self.leader = leader; self.service = service; self.batch = batch; self.overlapped = overlapped
        }
        func serves(_ item: ManagedDownload, by other: (any RemoteFileService)?) -> Bool {
            batch?.downloadCheckFailed.isSet != true &&
                item.profile == leader.profile && OfflinePin.routeKey(item.profile) == OfflinePin.routeKey(leader.profile)
                && other.map { $0 as AnyObject === service as AnyObject } == true
        }
    }
    private var lane: Lane? {
        didSet {
            if let oldValue, oldValue !== lane {
                lastGroup = (oldValue.leader.id, groupMembers(of: oldValue))
            }
        }
    }
    private var lastGroup: (leader: UUID, members: Set<UUID>)?
    // iOS can ask how a group ended as soon as the last running row stops, even before
    // the lane drains. Only clean, still-queued deferrals belong to the next group.
    private func groupMembers(of lane: Lane) -> Set<UUID> {
        var members = Set(lane.members)
        if !lane.deferredRetries.isEmpty {
            for item in items where lane.deferredRetries.contains(item.id) && item.state == .queued && !cleanupBlockedIDs.contains(item.id) {
                members.remove(item.id)
            }
        }
        return members
    }
    /// The files that ran in the lane `id` began, in the list's order: those under way now, and those before them.
    /// Known until the lane after it ends.
    public func group(startedBy id: UUID) -> [ManagedDownload] {
        let members: Set<UUID>
        if let lane, lane.leader.id == id { members = groupMembers(of: lane) }
        else if let lastGroup, lastGroup.leader == id { members = lastGroup.members }
        else { members = [id] }
        return items.filter { members.contains($0.id) }
    }
    /// Files that outgrew their share or whose tight slot failed before growth could be ruled out.
    private var soloRetryIDs: Set<UUID> = []
    private struct JobContext {
        let service: any RemoteFileService
        let onFailure: ((Error, ConnectionProfile) -> Void)?
    }
    private var contexts: [UUID: JobContext] = [:]
    private var sceneStates: [UUID: Bool] = [:]
    private static let defaultSceneID = UUID()
    public var isForeground: Bool { sceneStates.isEmpty ? !hadScenes : sceneStates.values.contains(true) }
    private var hadScenes = false
    private var cleanupBlockedIDs: Set<UUID> = []
    /// Injectable failure seam for filesystem regression tests.
    var removeItem: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    /// Free bytes on the downloads volume, or nil when the system cannot say.
    /// Injectable so fixtures can simulate a nearly full device.
    var availableDeviceBytes: (URL) -> Int64? = { url in
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }
    /// The app supplies the protected-data state; deterministic fixtures can inject lock races.
    public var protectedDataAvailable: () -> Bool = { true }
    var protectCompletedFile: (URL) throws -> Void = { url in
        try FileManager.default.protect(url)
    }
    private var removeWhenFinished: Set<UUID> = []
    private var startsSave: Task<Void, Never>?
    private var stopped = false

    public init(service: (any RemoteFileService)? = nil, directory: URL,
                fileLimit: Int = maximumFileBytes, totalLimit: Int = maximumStoredBytes) throws {
        self.service = service; self.directory = directory
        files = .init(list: directory.appendingPathComponent(Self.listName), unsaved: directory.appendingPathComponent(Self.unsavedListName),
                      limit: 2 * 1024 * 1024, tooLarge: DownloadManagerError.queueFull)
        self.fileLimit = min(max(1, fileLimit), Self.maximumFileBytes)
        self.totalLimit = min(max(1, totalLimit), Self.maximumStoredBytes)
        try FileManager.default.createTransferDirectory(at: directory)
        // Choose before reconciling any files. If a copy is locked, opening the older one
        // could sweep a finished file or the only resumable bytes from the newer list.
        let saved = try files.open()
        revision = saved.revision; items = saved.items
        guard items.count <= Self.maximumItems, Set(items.map(\.id)).count == items.count,
              // Names are judged as the version that saved them judged them, so one it let through
              // can't make the whole queue unavailable. New downloads are judged by `isSafeLocalFilename`.
              items.allSatisfy({ RemotePath.wasAcceptedAsFilename($0.filename) && $0.receivedBytes <= UInt64(self.fileLimit) }) else { throw DownloadManagerError.unavailable }
        for index in items.indices {
            if items[index].state == .downloading || items[index].state == .queued {
                items[index].state = .interrupted
                items[index].message = "The app stopped before this download finished. Retry to continue."
            }
            if !items[index].retainsDownloadedBytes {
                // The manifest's progress can lag the file, so the file's length is the measure.
                items[index].receivedBytes = partialLength(items[index]) ?? 0
                if !items[index].keepsPartialBytes {
                    items[index].partialVersion = nil; items[index].receivedBytes = 0
                    try removeDirectory(jobDirectory(items[index].id))
                }
            } else {
                let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL(items[index]).path)
                let size = (attributes?[.size] as? NSNumber)?.uint64Value
                if attributes?[.type] as? FileAttributeType != .typeRegular || size != items[index].receivedBytes {
                    items[index].state = .failed; items[index].message = "The saved file is missing or changed. Retry to download it again."
                    try removeDirectory(jobDirectory(items[index].id))
                }
            }
        }
        let retainedBytes = items.filter { $0.retainsDownloadedBytes }.reduce(UInt64(0)) { $0 + $1.receivedBytes }
        guard retainedBytes <= UInt64(self.totalLimit) else { throw DownloadManagerError.storageFull }
        // Partial bytes are only a head start; never let them exceed the storage budget.
        if retainedBytes + partialBytes(excluding: nil) > UInt64(self.totalLimit) {
            for index in items.indices where items[index].keepsPartialBytes {
                try discardPartialBytes(at: index)
            }
        }
        let retained = Set(items.filter { $0.retainsDownloadedBytes || $0.keepsPartialBytes }.map { $0.id.uuidString })
        for child in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            if UUID(uuidString: child.lastPathComponent) != nil, !retained.contains(child.lastPathComponent) {
                try removeDirectory(child)
            }
        }
        persist()
    }

    @discardableResult public func enqueue(profile: ConnectionProfile, entry: RemoteEntry,
                        service: (any RemoteFileService)? = nil,
                        onFailure: ((Error, ConnectionProfile) -> Void)? = nil) throws -> UUID {
        let id = try append(profile: profile, entry: entry, service: service, onFailure: onFailure)
        if !startNext() { publish() }
        return id
    }

    /// Admit a selection in order. Each regular file keeps its own canonical boundary and result.
    /// Save every accepted row and the initial running set together, before any worker can start.
    public func enqueueSelection(profile: ConnectionProfile, entries: [RemoteEntry],
                                 service: (any RemoteFileService)? = nil,
                                 onFailure: ((Error, ConnectionProfile) -> Void)? = nil) -> [Result<UUID, Error>] {
        let before = items.count
        let results = entries.map { entry in
            Result<UUID, Error> {
                guard entry.kind == .file else { throw OriginalFileExportError.notRegularFile }
                return try append(profile: profile, entry: entry.selectedForTransfer, service: service, onFailure: onFailure)
            }
        }
        if items.count > before, !startNext() { publish() }
        return results
    }

    private func append(profile: ConnectionProfile, entry: RemoteEntry, service: (any RemoteFileService)?,
                        onFailure: ((Error, ConnectionProfile) -> Void)?) throws -> UUID {
        guard entry.kind == .file || entry.kind == .symlink else { throw OriginalFileExportError.notRegularFile }
        let filename = entry.exportFilename ?? entry.name
        guard RemotePath.isSafeLocalFilename(filename) else { throw OriginalFileExportError.invalidFilename }
        guard items.count < Self.maximumItems else { throw DownloadManagerError.queueFull }
        if let bytes = entry.size, bytes > UInt64(fileLimit) { throw OriginalFileExportError.tooLarge(fileLimit) }
        guard let transport = service ?? self.service else { throw DownloadManagerError.unavailable }
        let id = UUID()
        items.append(.init(id: id, profile: profile, path: entry.path, canonicalRoot: entry.canonicalRoot,
                           filename: filename, expectedBytes: entry.size,
                           state: .queued, receivedBytes: 0, message: nil))
        contexts[id] = .init(service: transport, onFailure: onFailure)
        stopped = false
        return id
    }

    /// Queues a paused, interrupted, failed or cancelled download again. One already queued is left alone: its
    /// kept bytes would otherwise be thrown away.
    public func retry(_ id: UUID, profile: ConnectionProfile, service: (any RemoteFileService)? = nil,
                      onFailure: ((Error, ConnectionProfile) -> Void)? = nil) throws {
        guard let index = index(id), !isActive(id), !items[index].retainsDownloadedBytes, !items[index].isPending else { return }
        guard items[index].profile == profile, OfflinePin.routeKey(items[index].profile) == OfflinePin.routeKey(profile)
        else { throw DownloadManagerError.unavailable }
        guard let transport = service ?? self.service else { throw DownloadManagerError.unavailable }
        // Kept bytes stay for the transport to verify against the server before continuing.
        if items[index].keepsPartialBytes, let length = partialLength(items[index]) {
            items[index].receivedBytes = length
        } else {
            try removeDirectory(jobDirectory(id))
            items[index].partialVersion = nil; items[index].receivedBytes = 0
        }
        cleanupBlockedIDs.remove(id)
        contexts[id] = .init(service: transport, onFailure: onFailure)
        // The connection it was on may still be draining behind it. What that lost is no longer this file's.
        lane?.lost.removeValue(forKey: id)
        items[index].state = .queued; items[index].message = nil
        stopped = false
        if !startNext() { publish() }
    }

    public func pause(_ id: UUID) {
        guard let index = index(id), items[index].isPending else { return }
        items[index].state = .paused; items[index].message = nil
        if isTransferring(id) { stop([id]) } else { contexts.removeValue(forKey: id) }
        publish(); startNext()
    }

    public func cancel(_ id: UUID) {
        if markCancelled(id) { publish() }
    }
    private func markCancelled(_ id: UUID) -> Bool {
        guard let index = index(id), items[index].state == .queued || items[index].state == .downloading else { return false }
        items[index].state = .cancelled; items[index].message = nil
        if isTransferring(id) { stop([id]) } else {
            contexts.removeValue(forKey: id)
            // Cancelling a retry gives up its kept bytes, as cancelling a transfer does.
            if items[index].partialVersion != nil {
                do { try discardPartialBytes(at: index) } catch { cleanupBlockedIDs.insert(id) }
            }
        }
        return true
    }

    public func remove(_ id: UUID) throws {
        if isActive(id) {
            if let index = index(id), items[index].state == .paused { removeWhenFinished.insert(id) }
            cancel(id); return
        }
        try removeRecord(id)
        publish(); startNext()
    }

    public func removeFinished() throws {
        defer { publish(); startNext() }
        var firstError: Error?
        for item in items where item.state == .completed || item.state == .cancelled {
            if isActive(item.id) { removeWhenFinished.insert(item.id); continue }
            do { try removeRecord(item.id) } catch { firstError = firstError ?? error }
        }
        if let firstError { throw firstError }
    }

    public func removeAll() throws {
        for id in activeIDs {
            removeWhenFinished.insert(id)
            _ = markCancelled(id)
        }
        // Retire queued jobs together so removing one cannot start the next.
        defer { publish(); startNext() }
        var firstError: Error?
        for item in items where !isActive(item.id) {
            do { try removeRecord(item.id) }
            catch {
                _ = markCancelled(item.id)
                if !item.retainsDownloadedBytes && !item.keepsPartialBytes { cleanupBlockedIDs.insert(item.id) }
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    private func removeRecord(_ id: UUID) throws {
        try removeDirectory(jobDirectory(id))
        cleanupBlockedIDs.remove(id); contexts.removeValue(forKey: id); soloRetryIDs.remove(id)
        items.removeAll { $0.id == id }
    }

    public func completedURL(_ id: UUID) throws -> URL {
        guard let item = items.first(where: { $0.id == id }), item.state == .completed,
              FileManager.default.fileExists(atPath: fileURL(item).path) else { throw DownloadManagerError.unavailable }
        return fileURL(item)
    }

    /// Queued work starts only while foregrounded, where trust and unlock prompts can be shown.
    public func setForeground(_ value: Bool, sceneID: UUID? = nil) {
        hadScenes = true
        sceneStates[sceneID ?? Self.defaultSceneID] = value
        if isForeground { finalizePendingDownloads(); saveIfUnsaved(); startNext() }
    }
    public func removeScene(_ id: UUID) {
        sceneStates.removeValue(forKey: id)
    }

    /// Whether `id` is still being written, rather than waiting for its connection to close behind it.
    private func isTransferring(_ id: UUID) -> Bool { lane?.reserved[id] != nil }
    /// Tells these files' transfers to stop. The lane takes no more, and each keeps its place until it has drained.
    private func stop(_ ids: Set<UUID>) {
        guard let lane else { return }
        for id in ids { lane.runs[id]?.cancel() }
        // One of them stands for the lane's failure, should the connection turn out to have gone.
        lane.takesMore = false; lane.endedOne = true
    }

    /// Marks every pending download interrupted and waits for the worker to drain. No automatic reconnect.
    public func interrupt(reason: String) async { await interruptNow(reason: reason).value }

    /// The part of an interruption that can't wait, done before this returns: every queued or active
    /// download is marked interrupted, those under way are told to stop, and the list is saved. What is
    /// left, closing the connection and letting them drain, is the task returned. iOS suspends an app
    /// as soon as it gives back its background time, so a caller about to do that must have the list right
    /// first.
    @discardableResult public func interruptNow(reason: String) -> Task<Void, Never> {
        stopped = true
        for index in items.indices where items[index].state == .queued || items[index].state == .downloading {
            markInterrupted(at: index, reason: reason)
        }
        let active = lane
        stop(activeIDs); publish()
        let runs = active.map { Array($0.runs.values) } ?? []
        // Retire only the contexts present at interruption, before yielding. New work
        // admitted by another foreground window while the old worker drains owns new contexts.
        contexts.removeAll()
        return Task {
            if let active {
                if hasForegroundWindow(), let closer = active.service as? any RemoteFileSessionClosing {
                    await closer.closeSessionPreservingUnlockedIdentities()
                } else { await active.service.disconnect() }
            }
            for run in runs { await run.value }
        }
    }

    /// Interrupts only the queued and active downloads `matching` selects, as when the connection they use
    /// was edited, removed or had its host key forgotten. Others keep their place, and the queue isn't
    /// stopped: active transfers are cancelled, and their connection closed, only if they are among them, and
    /// the next queued download starts once they drain. `matching` judges connections, so it selects all of the
    /// files side by side on one or none.
    public func interrupt(reason: String, where matching: (ManagedDownload) -> Bool) async {
        var selected = Set<UUID>()
        for index in items.indices where (items[index].state == .queued || items[index].state == .downloading) && matching(items[index]) {
            markInterrupted(at: index, reason: reason)
            selected.insert(items[index].id)
        }
        guard !selected.isEmpty else { return }
        let stopping = activeIDs.intersection(selected), active = stopping.isEmpty ? nil : lane
        let runs = stopping.compactMap { active?.runs[$0] }
        // As in `interrupt(reason:)`, retire only these contexts, before yielding.
        for id in selected { contexts.removeValue(forKey: id) }
        if !stopping.isEmpty { stop(stopping) }
        publish()
        // Its connection is closed so the transfer drains, but keys stay unlocked: the queued downloads left,
        // and browsing in the window that started it, still use them. Only an explicit Disconnect locks them.
        if let active {
            if let closer = active.service as? any HostSessionClosing {
                await closer.closeSession(of: active.leader.profile.id)
            } else if let closer = active.service as? any RemoteFileSessionClosing { await closer.closeSessionPreservingUnlockedIdentities() }
            else { await active.service.disconnect() }
        }
        for run in runs { await run.value }
    }

    /// A file that has all its bytes and only waits its turn to be secured keeps them, and is secured as after an unlock.
    private func markInterrupted(at index: Int, reason: String) {
        if lane?.finishing.received.contains(items[index].id) == true {
            items[index].partialVersion = nil; items[index].state = .pendingFinalization
        } else {
            items[index].state = .interrupted; items[index].message = reason
        }
    }

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }
    private func jobDirectory(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func fileURL(_ item: ManagedDownload) -> URL { jobDirectory(item.id).appendingPathComponent(item.filename) }
    /// The length of a job's kept partial file, or nil if it is missing, not a regular file or too large.
    private func partialLength(_ item: ManagedDownload) -> UInt64? {
        guard item.partialVersion != nil,
              let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL(item).path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.uint64Value, size <= UInt64(fileLimit) else { return nil }
        return size
    }
    /// Kept partial bytes, including those of a retried job still waiting in the queue.
    private func holdsPartialBytes(_ item: ManagedDownload) -> Bool {
        item.keepsPartialBytes || (item.state == .queued && item.partialVersion != nil && item.receivedBytes > 0)
    }
    private func partialBytes(excluding id: UUID?) -> UInt64 {
        items.filter { $0.id != id && holdsPartialBytes($0) }.reduce(UInt64(0)) { $0 + $1.receivedBytes }
    }
    private func discardPartialBytes(at index: Int) throws {
        items[index].partialVersion = nil; items[index].receivedBytes = 0
        try removeDirectory(jobDirectory(items[index].id))
    }
    /// What a small file may be given beside others, or nil if it runs alone: a large file, one of unknown size, one
    /// continuing from kept bytes, one that needs a solo retry, or any on a transport that takes one at a time.
    private func share(of item: ManagedDownload) -> Int? {
        guard let size = item.expectedBytes, size <= UInt64(Self.bytesAtOnce), item.partialVersion == nil,
              !soloRetryIDs.contains(item.id), contexts[item.id]?.service is any OverlappedRemoteFileDownloading else { return nil }
        // Extra slots must not multiply the ordinary allowance for growth. Probe past the listed size
        // as usual. If the file has grown, retry it alone.
        if canAdapt, let lane, lane.reserved.count >= Self.filesAtOnce, SmallDownloadPacing.Window(size) != nil {
            return min(fileLimit, Int(size))
        }
        return OfflineFolderDownload.overlapLimit(size: size, fileLimit: fileLimit)
    }
    /// Only widen a refill if the whole active set is small and this lane recently delivered a fast burst.
    /// A smaller window only blocks new admissions. Either way the most the active files and this one may
    /// still write must fit in the storage budget and on the device. A file that doesn't fit waits, and runs alone if
    /// need be, where kept bytes can give way to it.
    private func fits(_ item: ManagedDownload, share: Int, in lane: Lane?, deviceBudget: inout Int?) -> Bool {
        let active = lane.map { lane in items.filter { lane.reserved[$0.id] != nil } } ?? []
        let asked = active.reduce(item.expectedBytes ?? 0) { $0 + ($1.expectedBytes ?? 0) }
        let widening = active.count >= Self.filesAtOnce || asked > UInt64(Self.bytesAtOnce)
        if widening {
            guard canAdapt, let window = lane?.pacing.grantedWindow(at: pacingClock()),
                  active.count < window.maximumFiles, asked <= window.maximumBytes,
                  SmallDownloadPacing.Window(item.expectedBytes) == window,
                  active.allSatisfy({ SmallDownloadPacing.Window($0.expectedBytes) == window }) else { return false }
        }
        let reserved = lane?.reserved.values.reduce(0, +) ?? 0
        let stored = items.filter { $0.retainsDownloadedBytes }.reduce(UInt64(0)) { $0 + $1.receivedBytes } + partialBytes(excluding: nil)
        guard stored + UInt64(reserved + share) <= UInt64(totalLimit), deviceRoom(&deviceBudget) >= reserved + share else { return false }
        // Only a candidate that can actually start may settle delayed payload evidence.
        return !widening || lane?.pacing.claimRefill(at: pacingClock()) != nil
    }
    /// A fill never yields, and charges each active file's entire reservation, including any bytes it may
    /// already have written. Only reuse a known reading, and never across a fill or a partial's removal.
    private func deviceRoom(_ budget: inout Int?) -> Int {
        if let budget { return budget }
        guard let free = availableDeviceBytes(directory) else { return totalLimit }
        // A widened empty file may have a zero payload allowance. It still
        // needs a name and metadata, so zero spare bytes must not also stand
        // for a device which is already below the reserve.
        let room = max(0, Int(clamping: free)) - Self.reservedDeviceBytes
        budget = room
        return room
    }
    /// Starts whatever may start now, in the queue's order, and saves the list once. Returns false if nothing changed.
    /// A lane's batch is handed directly to the next only after matching its transport, profile and route.
    @discardableResult private func startNext(after drained: Lane? = nil) -> Bool {
        guard fill(after: drained) else { return false }
        publish()
        return true
    }
    /// The caller saves the new running set synchronously, before any of its workers can run.
    private func fill(after drained: Lane?, finishing: UUID? = nil) -> Bool {
        var changed = false, deviceBudget: Int?
        while isForeground, !stopped, cleanupBlockedIDs.isEmpty, let item = items.first(where: { $0.state == .queued }) {
            if let lane, lane !== drained {
                guard lane.overlapped, lane.takesMore, lane.serves(item, by: contexts[item.id]?.service),
                      let share = share(of: item), fits(item, share: share, in: lane, deviceBudget: &deviceBudget) else { break }
                // Don't send one file ahead of its group while the other closed workers are
                // returning to this actor. Never wait for an outstanding READ or CLOSE.
                // Sixteen files of at most 12 KiB fit the ordinary listed-byte budget.
                if !changed, let finishing, canAdapt, !lane.reserved.isEmpty, lane.reserved.count < Self.filesAtOnce,
                   let window = lane.acknowledgedCloses[finishing], SmallDownloadPacing.Window(item.expectedBytes) == window,
                   lane.reserved.keys.allSatisfy({ lane.acknowledgedCloses[$0] == window }) {
                    lane.refillAfterYield = finishing
                    break
                }
                begin(item, limit: share, deviceCapped: false, in: lane)
            } else if let share = share(of: item), fits(item, share: share, in: nil, deviceBudget: &deviceBudget),
                      let service = contexts[item.id]?.service {
                let next = Lane(leader: item, service: service, batch: drained?.batch ?? SnapshotTransferBatch(), overlapped: true)
                lane = next; activeID = item.id
                begin(item, limit: share, deviceCapped: false, in: next)
            } else {
                guard startAlone(item, after: drained, deviceBudget: &deviceBudget) else { break }
                changed = true
                // After a refusal we can try the next file in this same save, except during handoff:
                // the old session must close before another route is considered.
                if drained != nil || lane != nil { break }
                continue
            }
            changed = true
        }
        return changed
    }
    private func startAlone(_ item: ManagedDownload, after drained: Lane?, deviceBudget: inout Int?) -> Bool {
        guard let index = index(item.id) else { return false }
        let retained = items.filter { $0.retainsDownloadedBytes }.reduce(UInt64(0)) { $0 + $1.receivedBytes }
        func available() -> Int {
            let used = retained + partialBytes(excluding: item.id)
            return max(0, totalLimit - Int(min(UInt64(totalLimit), used)))
        }
        // Other jobs' partial bytes give way before this job is refused for storage.
        let needed = item.expectedBytes ?? UInt64(fileLimit)
        for other in items.indices where items[other].id != item.id && holdsPartialBytes(items[other]) {
            guard UInt64(min(fileLimit, available())) < needed else { break }
            do { try discardPartialBytes(at: other) } catch { cleanupBlockedIDs.insert(items[other].id); return true }
            deviceBudget = nil
        }
        let storageLimit = min(fileLimit, available())
        // Bytes this job already keeps on disk are reused or truncated, never added to.
        let kept = Int(clamping: partialLength(item) ?? 0)
        let deviceLimit = kept + min(fileLimit, max(0, deviceRoom(&deviceBudget)))
        let limit = min(storageLimit, deviceLimit)
        guard limit > 0, item.expectedBytes.map({ $0 <= UInt64(limit) }) ?? true else {
            let budgetExceeded = storageLimit <= 0 || item.expectedBytes.map({ $0 > UInt64(storageLimit) }) ?? false
            let error: DownloadManagerError = budgetExceeded ? .storageFull : .deviceStorageFull
            items[index].state = .failed; items[index].message = error.localizedDescription
            contexts.removeValue(forKey: item.id)
            return true
        }
        guard let service = contexts[item.id]?.service else { return false }
        let managed = service as? any ManagedRemoteFileDownloading
        // A job without a resumable transport, or whose kept bytes vanished, starts from zero.
        if item.partialVersion != nil, managed == nil || partialLength(item) == nil {
            do { try discardPartialBytes(at: index) } catch { cleanupBlockedIDs.insert(item.id); return true }
        }
        let next = Lane(leader: item, service: service, batch: managed.map { _ in drained?.batch ?? SnapshotTransferBatch() }, overlapped: false)
        lane = next; activeID = item.id
        begin(items[index], limit: limit, deviceCapped: deviceLimit < storageLimit, in: next)
        return true
    }
    /// Gives `item` its place in `lane`. The caller saves the list.
    private func begin(_ item: ManagedDownload, limit: Int, deviceCapped: Bool, in lane: Lane) {
        guard let index = index(item.id) else { return }
        items[index].state = .downloading
        activeIDs.insert(item.id)
        lane.members.append(item.id); lane.reserved[item.id] = limit
        if canAdapt, lane.reserved.count > Self.filesAtOnce {
            if lane.reserved.count == Self.filesAtOnce + 1 { lane.widened = Set(lane.reserved.keys) }
            else { lane.widened.insert(item.id) }
        }
        let onFailure = contexts[item.id]?.onFailure
        lane.runs[item.id] = Task { [weak self] in
            await self?.transfer(item, limit: limit, deviceCapped: deviceCapped, onFailure: onFailure, in: lane)
            // Whatever else is waiting for the main actor goes first, and files that arrived meanwhile join the line.
            await Task.yield()
            if lane.refillAfterYield == item.id {
                lane.refillAfterYield = nil
                // A validated waiter will refill on its own turn. Otherwise recheck everything
                // now, even if every remaining worker is still inside the transport.
                if let self, self.lane === lane, lane.finishing.received.isEmpty, self.fill(after: nil) {
                    self.saveCompletion(refilled: true)
                }
            }
            lane.finishing.nextTurn(after: item.id)
        }
    }
    /// One file from its first request to its final state, with nothing left on disk that its state doesn't keep.
    private func transfer(_ item: ManagedDownload, limit: Int, deviceCapped: Bool, onFailure: ((Error, ConnectionProfile) -> Void)?, in lane: Lane) async {
        let service = lane.service
        do {
            try Task.checkCancellation()
            try FileManager.default.createTransferDirectory(at: jobDirectory(item.id))
            let target = fileURL(item)
            let clock = lane.overlapped && canAdapt ? pacingClock : nil
            let progress: DownloadProgressHandler = { [weak self, weak lane] progress in
                // Timestamp data before waiting on the main actor, which may be busy saving other files.
                let arrival = clock?()
                guard let lane else { return }
                await self?.updateProgress(progress, id: item.id, at: arrival, in: lane)
            }
            let started: ManagedDownloadStartHandler = { [weak self, weak lane] version, offset in
                guard let lane else { return }
                await self?.recordStart(version: version, offset: offset, id: item.id, in: lane)
            }
            let remote: RemoteEntry
            if lane.overlapped, let batch = lane.batch, let sharing = service as? any OverlappedRemoteFileDownloading {
                remote = try await sharing.downloadOverlappedFile(profile: item.profile, path: item.path,
                    root: item.canonicalRoot ?? RemotePath.parent(of: item.path), canonical: item.canonicalRoot != nil,
                    destination: target, limit: limit, batch: batch, started: started, progress: progress)
            } else if let managed = service as? any ManagedRemoteFileDownloading {
                if let root = item.canonicalRoot {
                    remote = try await managed.downloadManagedSnapshotFile(profile: item.profile, path: item.path,
                        canonicalRoot: root, destination: target, limit: limit, batch: lane.batch, resumeVersion: item.partialVersion,
                        started: started, progress: progress)
                } else {
                    remote = try await managed.downloadManagedFile(profile: item.profile, path: item.path,
                        allowedRoot: RemotePath.parent(of: item.path), destination: target, limit: limit, batch: lane.batch,
                        resumeVersion: item.partialVersion, started: started, progress: progress)
                }
            } else if let root = item.canonicalRoot {
                // A saved-index result stays within the index's exact canonical root,
                // wherever that index was built.
                remote = try await service.downloadSnapshotFile(profile: item.profile, path: item.path,
                    canonicalRoot: root, destination: target, limit: limit, progress: progress)
            } else {
                remote = try await service.downloadFile(profile: item.profile, path: item.path,
                    allowedRoot: RemotePath.parent(of: item.path), destination: target, limit: limit, progress: progress)
            }
            guard remote.kind == .file else { throw OriginalFileExportError.notRegularFile }
            let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber, size.uint64Value <= UInt64(limit) else {
                throw OriginalFileExportError.tooLarge(limit)
            }
            if let index = index(item.id), items[index].state == .downloading || items[index].state == .paused {
                items[index].receivedBytes = size.uint64Value
                await lane.finishing.turnToFinish(item.id)
            }
            if let index = index(item.id),
               items[index].state == .downloading || items[index].state == .paused || items[index].state == .pendingFinalization {
                items[index].partialVersion = nil
                items[index].state = .pendingFinalization
                try finalizeDownload(item.id)
                // A locked file keeps its own checkpoint. A protected one is saved by finish
                // below, in this same turn, together with any files that take the freed space.
                if items[index].state == .pendingFinalization { persist() }
            } else {
                try Task.checkCancellation()
            }
        } catch {
            // A failed READ can strand a positive EOF probe behind it, and CLOSE can
            // mask an earlier size rejection. Only a refused OPEN rules out both.
            let refusal = error as? SFTPRemoteFileService.ReadOpenRefusal
            if lane.widened.contains(item.id), limit < fileLimit, item.expectedBytes == UInt64(limit),
               refusal == nil || lane.opened.contains(item.id) {
                soloRetryIDs.insert(item.id)
            }
            // Describe a moved or redirected selection in terms of the chosen file. The original
            // error still reaches onFailure, which escalates connection security failures.
            let reported = refusal?.reported ?? error
            let shown: Error = switch reported {
            case RemoteDocumentLinkError.outsideConnection, RemoteResourceError.outsideDocument: OriginalFileExportError.outsideRoot
            // An unknown-size file outgrew the device's free storage, not the per-file limit.
            case RemoteFileError.tooLarge where deviceCapped, OriginalFileExportError.tooLarge where deviceCapped:
                DownloadManagerError.deviceStorageFull
            default: reported
            }
            if let index = index(item.id),
               items[index].state == .downloading || items[index].state == .pendingFinalization {
                if goesBack(item.id, after: error, in: lane) {
                    items[index].state = .queued
                } else {
                    items[index].state = error is CancellationError ? .cancelled : .failed
                    items[index].message = error is CancellationError ? nil : shown.localizedDescription
                    if !(error is CancellationError) { onFailure?(reported, item.profile) }
                }
            }
            // A pause keeps the partial for the transport to verify on Resume.
            if let index = index(item.id), items[index].state != .paused,
               !Self.allowsResume(after: error) || items[index].state == .cancelled {
                items[index].partialVersion = nil
            }
        }
        if let index = index(item.id), !items[index].retainsDownloadedBytes {
            items[index].receivedBytes = partialLength(items[index]) ?? 0
        }
        if let current = items.first(where: { $0.id == item.id }), !current.retainsDownloadedBytes, !holdsPartialBytes(current) {
            if let index = index(item.id) { items[index].partialVersion = nil; items[index].receivedBytes = 0 }
            do { try removeDirectory(jobDirectory(item.id)) }
            catch {
                cleanupBlockedIDs.insert(item.id)
                if let index = index(item.id) {
                    items[index].message = "Partial download could not be removed. Remove this item before continuing. " + error.localizedDescription
                }
            }
        }
        if finish(item, in: lane) { await close(item, in: lane) }
    }
    /// A wider OPEN refused before it obtained a handle, a file that outgrew its share, or a shared connection loss.
    private func goesBack(_ id: UUID, after error: Error, in lane: Lane) -> Bool {
        guard lane.overlapped else { return false }
        switch error {
        case is SFTPRemoteFileService.ReadOpenRefusal:
            guard !Task.isCancelled, lane.widened.contains(id), !lane.opened.contains(id),
                  let index = index(id), items[index].state == .downloading,
                  items[index].partialVersion == nil, items[index].receivedBytes == 0 else { return false }
            // Drain every peer and close the batch before retrying via the original job contexts.
            // The retry cannot itself widen, even if more fast files finish in the meantime.
            lane.deferredRetries.insert(id)
            lane.takesMore = false
            keepInitialWindowUntilIdle = true
            return true
        case RemoteFileError.tooLarge, OriginalFileExportError.tooLarge:
            lane.deferredRetries.insert(id)
            soloRetryIDs.insert(id)
            return true
        // A request dropped with the connection a neighbour lost; nobody stopped this file.
        case is CancellationError: guard !Task.isCancelled else { return false }
        default: guard !lane.opened.isEmpty, SFTPRemoteFileService.endsConnection(error) else { return false }
        }
        lane.lost[id] = error
        return true
    }
    /// Once every file of a dropped connection has stopped, the first of them in the list fails, as the file under way
    /// did when one ran at a time, and the rest connect again. If another had already ended without completing, none
    /// need fail. Either way each connection ends a file for good, so a server that keeps dropping can't hold the queue.
    private func settleLoss(of lane: Lane) {
        let waiting = items.indices.filter { items[$0].state == .queued && lane.lost[items[$0].id] != nil }
        guard !lane.endedOne, let index = waiting.first else { return }
        lane.endedOne = true
        let errors = waiting.compactMap { lane.lost[items[$0].id] }, item = items[index]
        if let error = errors.first(where: { !($0 is CancellationError) }) {
            items[index].state = .failed; items[index].message = error.localizedDescription
            contexts[item.id]?.onFailure?(error, item.profile)
        } else {
            items[index].state = .cancelled
            do { try discardPartialBytes(at: index) } catch { cleanupBlockedIDs.insert(item.id) }
        }
        contexts.removeValue(forKey: item.id)
    }
    /// Save each completion before yielding, handing off or waiting for a close that could outlive
    /// our background time. Return true when the last worker must close the lane.
    private func finish(_ item: ManagedDownload, in lane: Lane) -> Bool {
        lane.reserved.removeValue(forKey: item.id)
        let finished = items.first { $0.id == item.id }
        let state = finished?.state
        if state != .completed {
            lane.takesMore = false
            if state != .queued { lane.endedOne = true }
        } else if lane.overlapped, canAdapt, let finished {
            lane.pacing.completed(item.id, bytes: finished.receivedBytes)
        }
        // While others wait their turn to finish, the last of them fills every place at once: one look at the free
        // storage and one save, rather than one of each per file.
        let next = state == .completed && !removeWhenFinished.contains(item.id)
            && lane.finishing.received.isEmpty && fill(after: nil, finishing: item.id)
        lane.acknowledgedCloses.removeValue(forKey: item.id)
        if state == .completed { saveCompletion(refilled: next) }
        if !lane.reserved.isEmpty {
            lane.runs.removeValue(forKey: item.id)
            leave(item.id)
            // A completed file is in the saved list already.
            if state != .completed || removeWhenFinished.contains(item.id) { removeIfAsked(item.id); publish() }
            else if !next { updateStatus(); didChange?() }
            return false
        }
        settleLoss(of: lane)
        // Hand the lane directly to the adjacent job. A refused storage check must
        // still close this session before the queue advances to a different host.
        if lane.takesMore, isForeground, !stopped, removeWhenFinished.isEmpty,
           let next = items.first(where: { $0.state == .queued }), lane.serves(next, by: contexts[next.id]?.service),
           lane.service is any RemoteFileSessionClosing {
            startNext(after: lane)
            if self.lane !== lane {
                leave(item.id)
                return false
            }
        }
        lane.takesMore = false
        updateStatus()
        return true
    }
    private func saveCompletion(refilled: Bool) {
        persist()
        // Keep the refill's second chance to save a completion before yielding,
        // even when the next worker will start on a later turn.
        if persistenceError != nil, refilled || lane?.refillAfterYield != nil { persist() }
        if refilled { updateStatus(); didChange?() }
    }
    private func close(_ item: ManagedDownload, in lane: Lane) async {
        let service = lane.service
        if let batch = lane.batch { await (service as? any ManagedRemoteFileDownloading)?.endSnapshotBatch(batch) }
        // Only the finished route is ours to close on a multi-host transport.
        if isForeground, !stopped, let closer = service as? any HostSessionClosing {
            await closer.closeSession(of: item.profile.id)
        } else if (isForeground && !stopped) || hasForegroundWindow(), let closer = service as? any RemoteFileSessionClosing {
            await closer.closeSessionPreservingUnlockedIdentities()
        } else { await service.disconnect() }
        leave(item.id)
        removeIfAsked(item.id)
        activeID = nil; self.lane = nil; publish(); startNext()
    }
    /// A file sent back to the queue keeps the transport it is to go on with.
    private func leave(_ id: UUID) {
        activeIDs.remove(id)
        if items.first(where: { $0.id == id })?.state != .queued { contexts.removeValue(forKey: id) }
    }
    private func removeIfAsked(_ id: UUID) {
        guard removeWhenFinished.remove(id) != nil else { return }
        do { try removeRecord(id) }
        catch {
            if let index = index(id) {
                let retained = items[index]
                if !retained.retainsDownloadedBytes && !retained.keepsPartialBytes { cleanupBlockedIDs.insert(id) }
                items[index].message = "Could not remove this download. " + error.localizedDescription
            }
        }
    }
    /// Called on foreground/unlock. Completed network bytes stay private and count
    /// against quota until complete protection can be applied; no network retry occurs.
    public func finalizePendingDownloads() {
        let pending = items.filter { $0.state == .pendingFinalization }.map(\.id)
        guard !pending.isEmpty else { return }
        for id in pending {
            do { try finalizeDownload(id) }
            catch {
                guard let index = index(id) else { continue }
                items[index].state = .failed; items[index].message = error.localizedDescription
                do { try removeDirectory(jobDirectory(id)) }
                catch {
                    cleanupBlockedIDs.insert(id)
                    items[index].message = "Download cleanup failed. Remove this item before continuing. " + error.localizedDescription
                }
            }
        }
        publish()
    }

    public func saveIfUnsaved() {
        if persistenceError != nil { publish() }
    }

    private func finalizeDownload(_ id: UUID) throws {
        guard let index = index(id), items[index].state == .pendingFinalization else { return }
        let waiting = "Download received. Unlock this device to finish securing the file."
        guard protectedDataAvailable() else { items[index].message = waiting; return }
        do {
            let url = fileURL(items[index])
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber,
                  size.uint64Value == items[index].receivedBytes,
                  size.uint64Value <= UInt64(fileLimit) else { throw DownloadManagerError.unavailable }
            try protectCompletedFile(url)
            items[index].state = .completed; items[index].message = nil
        } catch {
            // The lock can race with the protection update. Other failures still fail
            // closed, so a corrupt/missing/unprotectable file is never exported.
            guard !protectedDataAvailable() else { throw error }
            items[index].message = waiting
        }
    }

    /// Persist which remote version the destination now holds before any of its bytes arrive,
    /// so bytes kept after an interruption are never attributed to a different version.
    /// Files opened together share one save, which each waits for.
    private func recordStart(version: RemoteFileVersion?, offset: UInt64, id: UUID, in lane: Lane) async {
        // A retry reuses the row ID, never the old lane's callbacks.
        guard self.lane === lane, lane.reserved[id] != nil, let index = index(id), isActive(id),
              items[index].state == .downloading || items[index].state == .paused else { return }
        lane.opened.insert(id)
        if lane.overlapped, canAdapt {
            lane.pacing.opened(id, version: version, offset: offset, listed: items[index].expectedBytes, at: pacingClock())
        }
        items[index].partialVersion = version; items[index].receivedBytes = offset
        let save = startsSave ?? Task { startsSave = nil; publish() }
        startsSave = save
        await save.value
    }
    static func allowsResume(after error: Error) -> Bool {
        switch error {
        case is OriginalFileExportError, is DownloadManagerError, is RemoteDocumentLinkError, is RemoteResourceError: return false
        case RemoteFileError.tooLarge, RemoteFileError.notFound, RemoteFileError.permissionDenied,
             RemoteFileError.invalidPath, RemoteFileError.unsupportedFile: return false
        default: return true
        }
    }
    private func updateProgress(_ progress: DownloadProgress, id: UUID, at arrival: ContinuousClock.Instant?, in lane: Lane) {
        guard self.lane === lane, lane.reserved[id] != nil, let index = index(id), items[index].state == .downloading else { return }
        let listed = items[index].expectedBytes
        let beforeRead = arrival != nil && !progress.isComplete && progress.receivedBytes == 0
            && progress.totalBytes == listed && SmallDownloadPacing.Window(listed) != nil
        if let arrival, !beforeRead {
            lane.pacing.observe(progress, id: id, listed: listed, at: arrival)
            // Match the opened version and the preceding payload report. Reaching the
            // listed size alone still leaves the EOF probe and CLOSE outstanding.
            if progress.isComplete, progress.totalBytes == listed, progress.receivedBytes == listed,
               items[index].partialVersion?.size == listed, items[index].receivedBytes == listed,
               let window = SmallDownloadPacing.Window(listed), lane.pacing.couldEarnWidening(id, in: window) {
                lane.acknowledgedCloses[id] = window
            }
        }
        items[index].receivedBytes = progress.receivedBytes
        // Keep progress out of disk writes: persist at state transitions only.
        didChange?()
        // The transport has to wait for this callback before it can even issue the READ.
        if beforeRead { lane.pacing.observe(progress, id: id, listed: listed, at: pacingClock()) }
    }
    private func updateStatus() {
        let pending = items.contains { $0.state == .queued || $0.state == .downloading }
        if !pending { keepInitialWindowUntilIdle = false }
        if pending != hasPendingDownloads { hasPendingDownloads = pending }
    }
    private func publish() { updateStatus(); persist(); didChange?() }
    static let listName = "downloads.json", unsavedListName = "downloads-unsaved.json"
    private let files: SavedQueueFiles<ManagedDownload>
    private let encoder = SavedQueueEncoder<ManagedDownload>()
    private var revision: UInt64 = 0
    /// Writes the saved list. Replaced in tests to stand for a locked device, which refuses it.
    var writeList: (Data, URL) throws -> Void = { bytes, url in
        try bytes.write(to: url, options: [.atomic, .protected])
    }
    private func persist() {
        guard revision < UInt64.max else { persistenceError = DownloadManagerError.unavailable.localizedDescription; return }
        revision += 1
        persistenceError = files.write(.init(revision: revision, items: items), encode: encoder.encodeDownloads, using: writeList)
    }
    private func removeDirectory(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try removeItem(url)
    }
    public nonisolated static func acceptsSelection(_ entry: RemoteEntry) -> Bool {
        entry.kind == .file && RemotePath.isSafeLocalFilename(entry.exportFilename ?? entry.name)
            && (entry.size ?? 0) <= UInt64(maximumFileBytes)
    }
}
