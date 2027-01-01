import Darwin
import Foundation
import Observation
import os

public enum ManagedTransferState: String, Codable, Sendable {
    case queued, transferring, paused, completed, cancelled, interrupted, failed
}

/// One file on its way to a server: from this device (an upload) or from another server (a copy).
public struct ManagedTransfer: Identifiable, Codable, Equatable, Sendable {
    public enum Source: Codable, Hashable, Sendable {
        /// A copy of the chosen file, held in the transfer's private folder until it has been sent.
        case local
        /// A file on a server, bounded by the canonical folder it was chosen from.
        case remote(profile: ConnectionProfile, path: String, canonicalRoot: String)
    }
    public let id: UUID
    public let destination: ConnectionProfile
    /// The destination folder's canonical path.
    public let directory: String
    /// The name asked for; once completed, the name the file took.
    public var filename: String
    public let source: Source
    public internal(set) var expectedBytes: UInt64?
    public var conflict: UploadConflictPolicy
    public var state: ManagedTransferState
    /// Bytes the server has confirmed writing.
    public var sentBytes: UInt64
    /// Missing for local uploads, empty copies and copies with an unknown prefix and no known relay.
    public internal(set) var copyRoute: CopyRoute?
    public var message: String?
    /// The source's size and modification time when the server's partial copy was written. Nil means
    /// no partial copy is kept there and Retry starts at byte zero.
    public var partialVersion: TransferSourceVersion?
    /// A failed preflight can invalidate the saved bytes without resolving an interrupted Replace.
    var pendingRestoration: Bool?
    var mayHaveBackup: Bool { pendingRestoration ?? (partialVersion != nil && conflict == .replace) }
    /// A non-resumable retry needs a fresh private file. The row, staging and
    /// any backup of the original name remain tied to the stable transfer id.
    var partialID: UUID?
    var partialName: String { UploadRequest.partialName(for: partialID ?? id) }
    /// Cleanup uses the earlier row snapshot. Its file may still be present
    /// when this row is retried, even after a successful cancellation.
    mutating func abandonPartial() {
        if mayHaveBackup { pendingRestoration = true }
        copyRoute = nil
        partialID = UUID()
        partialVersion = nil
        sentBytes = 0
    }
    /// Failed because the name is taken: the bytes are already on the server, waiting for a decision.
    public var nameTaken: Bool

    public var isCopy: Bool { if case .remote = source { return true }; return false }
    public var sourceProfile: ConnectionProfile? { if case .remote(let profile, _, _) = source { return profile }; return nil }
    /// Every connection this transfer uses.
    public var profiles: [ConnectionProfile] { [destination] + (sourceProfile.map { [$0] } ?? []) }
    public var isPending: Bool { state == .queued || state == .transferring }
    /// A paused, interrupted or failed transfer whose sent bytes are kept on the server so Retry can continue.
    public var keepsPartialBytes: Bool {
        partialVersion?.allowsResume == true && sentBytes > 0 && (state == .paused || state == .interrupted || state == .failed)
    }
    public var progress: DownloadProgress {
        .init(receivedBytes: sentBytes, totalBytes: expectedBytes, isComplete: state == .completed)
    }
}

public enum TransferManagerError: LocalizedError {
    case queueFull, deviceStorageFull, unavailable, notRegularFile
    public var errorDescription: String? {
        switch self {
        case .queueFull: return "The transfer list is full. Remove finished transfers before adding more."
        case .deviceStorageFull: return "This device doesn't have enough free storage to prepare this upload. Free up storage, then try again."
        case .unavailable: return "This transfer is no longer available. Start it again."
        case .notRegularFile: return "Only regular files can be transferred."
        }
    }
}

/// Verification applies only to a saved job, never to an OPEN still being drained.
/// No partial larger than this is read or removed by saved-job cleanup.
struct SavedUploadCheck: Sendable {
    static let limit: UInt64 = 8 * 1024 * 1024
    enum Source: Sendable {
        case local(StagedUploadLease)
        case remote(ConnectionProfile, path: String, root: String)
    }
    let source: Source
    let version: TransferSourceVersion
    let confirmed: UInt64
    /// A just-failed writer must also prove what it closed and could have written.
    var active: UploadHandleState?
}

/// Keep the exact staged inode available to queued cleanup even when Remove
/// synchronously releases the row and its whole staging directory. No descriptor
/// stays open while waiting. A crash leaves an unclaimed UUID for the launch sweep.
final class StagedUploadLease: Sendable {
    let url: URL
    private let device: dev_t
    private let inode: ino_t
    private let held = OSAllocatedUnfairLock(initialState: true)

    init?(file: URL, in directory: URL) {
        var metadata = stat()
        guard lstat(file.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        device = metadata.st_dev
        inode = metadata.st_ino
        let lease = directory.appendingPathComponent(UUID().uuidString)
        guard Darwin.link(file.path, lease.path) == 0 else { return nil }
        url = lease
    }

    private func owns(_ metadata: stat) -> Bool {
        metadata.st_mode & S_IFMT == S_IFREG && metadata.st_dev == device && metadata.st_ino == inode
    }

    deinit { release() }

    func release() {
        guard held.withLock({ value in
            defer { value = false }
            return value
        }) else { return }
        var current = stat()
        if lstat(url.path, &current) == 0, owns(current) { _ = Darwin.unlink(url.path) }
    }

    func prefix(_ count: Int, expecting version: TransferSourceVersion) throws -> Data {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw RemoteUploadError.sourceUnavailable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        func check() throws {
            var info = stat()
            guard fstat(descriptor, &info) == 0, owns(info),
                  UInt64(exactly: info.st_size) == version.size,
                  Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)) == version.modifiedAt else {
                throw RemoteUploadError.sourceChanged
            }
        }
        try check()
        var bytes = Data()
        while bytes.count < count {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: min(count - bytes.count, 64 * 1024)), !chunk.isEmpty else {
                throw RemoteUploadError.sourceChanged
            }
            bytes.append(chunk)
        }
        try check()
        return bytes
    }
}

/// A persistent queue of uploads and copies. One file or a bounded group of independent small files
/// runs at a time. The group keeps its slots until the transport and any cleanup have drained.
@MainActor @Observable
public final class TransferManager {
    private static var sharedManagers: [String: TransferManager] = [:]
    public static func shared(directory: URL) throws -> TransferManager {
        let key = LocalStoreKey.path(of: directory)
        if let manager = sharedManagers[key] { return manager }
        let manager = try TransferManager(directory: directory)
        sharedManagers[key] = manager
        return manager
    }
    /// An upload is first copied into the app, so it is bounded as a download is.
    public static let maximumUploadBytes = UInt64(DownloadManager.maximumFileBytes)
    /// A copy between servers passes through memory a few mebibytes at a time and is never stored here.
    nonisolated public static let maximumCopyBytes: UInt64 = 64 * 1024 * 1024 * 1024
    public static let maximumItems = 500
    /// Where files dragged in are copied before they are queued, inside the queue's folder. Emptied at launch.
    public static let incomingFolderName = "Incoming"
    public private(set) var items: [ManagedTransfer] = []
    // Toolbar visibility follows transitions. Only the progress ring needs to observe items.
    public private(set) var hasTransfers = false
    public private(set) var hasPendingTransfers = false
    public private(set) var problemTransferIDs = Set<UUID>()
    public private(set) var persistenceError: String?
    /// The first file identifies the group's background time even if it finishes before its peers.
    public private(set) var activeID: UUID?
    public private(set) var activeIDs = Set<UUID>()
    public func isActive(_ id: UUID) -> Bool { activeIDs.contains(id) }
    public func telemetry(for id: UUID) -> TransferTelemetry? { group?.attempts[id]?.telemetry }
    /// The background coordinator can see the previous result even after a removal or eviction.
    public func group(startedBy id: UUID) -> [ManagedTransfer] {
        if activeID == id { return items.filter { isActive($0.id) } }
        if lastGroup?.leader == id { return lastGroup?.items ?? [] }
        return items.filter { $0.id == id }
    }
    /// How many transfers have arrived in each folder since launch, and how many other changes a window
    /// has made to it. Every window shares this queue, so one showing a folder can list it again whichever
    /// window the transfer was started in or the change was made from. They are counted apart because a
    /// change makes a listing already under way wrong, and an arrival only leaves it one file short.
    private var arrivals: [String: Int] = [:]
    public func arrivals(on connection: UUID, in directory: String) -> Int { arrivals[connection.uuidString + "|" + directory, default: 0] }
    private var changes: [String: Int] = [:]
    public func changes(on connection: UUID, in directory: String) -> Int { changes[connection.uuidString + "|" + directory, default: 0] }
    /// A window renamed, moved or deleted something in `directory`, or saved an edit there.
    public func noteChange(on connection: UUID, in directory: String) { changes[connection.uuidString + "|" + directory, default: 0] += 1 }
    public var didChange: (() -> Void)?
    /// App windows coordinate locking across the library when a shared queue stops.
    @ObservationIgnored package var hasForegroundWindow: () -> Bool = { false }
    private let directory: URL
    private struct JobContext {
        let service: any RemoteFileUploading
        let onFailure: ((Error, ConnectionProfile) -> Void)?
        let onCompletion: ((ManagedTransfer) -> Void)?
        // Retries, including those without a recorded partial, always run by themselves.
        var fresh = false
        var retryingCopy: CopyOpenRefused.Source?
    }
    /// The complete group must fit both bounds. Empty files still take a handle and a slot.
    /// A single unknown or oversized source runs alone under its normal hard limit.
    static var filesAtOnce = 16
    static var bytesAtOnce: UInt64 = 320 * 1024
    nonisolated static let smallFileBytes: UInt64 = 64 * 1024

    @MainActor private final class Attempt {
        let handle = UploadHandleState()
        var telemetry: TransferTelemetry?
        var route: CopyRoute?
        var task: Task<Void, Never>?
        var returned = false
        var opened = false
        var removeWhenFinished = false
        var cleanupEpoch: UInt64?
        init(epoch: UInt64) { cleanupEpoch = epoch }
    }

    /// A channel belongs to one host and one direction. A copy on the same connection uses
    /// just the writer, even when it has to stream instead of using copy-data.
    private struct Channels {
        let write: SnapshotTransferBatch
        let read: SnapshotTransferBatch?
        init(_ item: ManagedTransfer, overlapping: Bool) {
            write = SnapshotTransferBatch(overlappingTransfers: overlapping, waitForChannelClose: true)
            read = item.isCopy && item.sourceProfile != item.destination
                ? SnapshotTransferBatch(overlappingTransfers: overlapping, waitForChannelClose: true) : nil
        }
    }

    @MainActor private final class Group {
        let leader: ManagedTransfer
        let service: any RemoteFileUploading
        let overlapping: Bool
        let channels: Channels?
        var attempts: [UUID: Attempt] = [:]
        var names = Set<String>()
        var reserved: UInt64 = 0
        var accepting: Bool
        var closing: Task<Void, Never>?

        init(_ item: ManagedTransfer, service: any RemoteFileUploading, overlapping: Bool, reusing channels: Channels?) {
            leader = item
            self.service = service
            self.overlapping = overlapping
            accepting = overlapping
            self.channels = channels ?? (service is any BatchedTransferring ? Channels(item, overlapping: overlapping) : nil)
        }

        func serves(_ item: ManagedTransfer, context: JobContext) -> Bool {
            guard (context.service as AnyObject) === (service as AnyObject),
                  item.profiles == leader.profiles else { return false }
            // String equality alone treats canonically equivalent usernames and paths as equal.
            return zip(item.profiles, leader.profiles).allSatisfy { left, right in
                OfflinePin.routeKey(left) == OfflinePin.routeKey(right)
            }
        }
    }
    @ObservationIgnored private var group: Group?
    @ObservationIgnored private var lastGroup: (leader: UUID, items: [ManagedTransfer])?
    @ObservationIgnored private var cleanupWorker: Task<Void, Never>?
    private var contexts: [UUID: JobContext] = [:]
    private var sceneStates: [UUID: Bool] = [:]
    private static let defaultSceneID = UUID()
    public var isForeground: Bool { sceneStates.isEmpty ? !hadScenes : sceneStates.values.contains(true) }
    private var hadScenes = false
    private var stopped = false
    /// How often a running transfer's progress is written to the saved list.
    var progressSaveInterval = Duration.seconds(2)
    private var lastProgressSave = ContinuousClock.now
    private var cleanupEpoch: UInt64 = 0
    /// Partial copies to remove from servers once the worker's slot is free. See `discardSavedPartial`.
    private var cleanups: [(item: ManagedTransfer, service: any RemoteFileUploading, epoch: UInt64, action: UploadCleanup)] = []
    private struct ActiveCleanup {
        let generation: UUID
        let item: ManagedTransfer
        let service: any RemoteFileUploading
        let task: Task<Void, Never>
        var closing: Task<Void, Never>?
    }
    private var activeCleanup: ActiveCleanup?
    /// Free bytes on the staging volume, or nil when the system cannot say. Injectable for fixtures.
    var availableDeviceBytes: @Sendable (URL) -> Int64? = { url in
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    public init(directory: URL) throws {
        self.directory = directory
        files = Self.files(in: directory)
        try FileManager.default.createTransferDirectory(at: directory)
        let saved = try files.open()
        revision = saved.revision; items = saved.items
        guard items.count <= Self.maximumItems, Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ UploadRequest.isValidName($0.filename) }) else { throw TransferManagerError.unavailable }
        for index in items.indices where items[index].isPending {
            items[index].state = .interrupted
            items[index].message = "The app stopped before this transfer finished. Retry to continue."
        }
        // What was being copied in for an upload when the app last stopped was never queued, so nothing owns it.
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.incomingFolderName, isDirectory: true))
        // A staged file is kept only while its upload can still be sent.
        let staged = Set(items.filter { $0.source == .local && $0.state != .completed }.map { $0.id.uuidString })
        for child in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            if UUID(uuidString: child.lastPathComponent) != nil, !staged.contains(child.lastPathComponent) {
                try? FileManager.default.removeItem(at: child)
            }
        }
        for index in items.indices where items[index].source == .local && items[index].state != .completed
            && !FileManager.default.fileExists(atPath: stagedURL(items[index]).path) {
            items[index].state = .failed; items[index].message = RemoteUploadError.sourceUnavailable.localizedDescription
            if items[index].mayHaveBackup { items[index].pendingRestoration = true }
            items[index].partialVersion = nil
        }
        updateStatus()
        persist()
    }

    // MARK: Adding work

    // FileManager.moveItem can itself copy across volumes. Only a rename is safe here.
    var renameUpload: (URL, URL) -> Bool = { renamex_np($0.path, $1.path, UInt32(RENAME_EXCL)) == 0 }
    /// An interruption during a copy must also stop that upload from entering the queue later.
    @ObservationIgnored private var staging: [UUID: ManagedTransfer] = [:]

    /// Queues `file` for `directory` on `profile`. The file is taken: it is moved into the transfer's private
    /// folder (or copied, when it is on another volume), so it must be a copy the app owns and never a
    /// person's original, which a move would take from where they keep it.
    @discardableResult public func enqueueUpload(consuming file: URL, named name: String, to profile: ConnectionProfile, directory: String,
                                                 conflict: UploadConflictPolicy = .fail, service: any RemoteFileUploading,
                                                 onFailure: ((Error, ConnectionProfile) -> Void)? = nil,
                                                 onCompletion: ((ManagedTransfer) -> Void)? = nil) async throws -> UUID {
        guard UploadRequest.isValidName(name) else { throw RemoteUploadError.invalidName }
        let version: TransferSourceVersion
        do { version = try LocalFileTransferSource.version(of: file) } catch { throw TransferManagerError.notRegularFile }
        guard version.size <= Self.maximumUploadBytes else { throw RemoteUploadError.tooLarge(Self.maximumUploadBytes) }
        try Task.checkCancellation()
        guard items.count < Self.maximumItems || evictableIndex != nil else { throw TransferManagerError.queueFull }
        let id = UUID()
        let item = ManagedTransfer(id: id, destination: profile, directory: directory, filename: name, source: .local,
                                   expectedBytes: version.size, conflict: conflict, state: .queued, sentBytes: 0, message: nil,
                                   partialVersion: nil, nameTaken: false)
        let folder = jobDirectory(id), staged = folder.appendingPathComponent(name)
        try FileManager.default.createTransferDirectory(at: folder)
        do {
            if !renameUpload(file, staged) {
                staging[id] = item
                defer { staging[id] = nil }
                let reserve = UInt64(DownloadManager.reservedDeviceBytes)
                try await Task.detached(priority: .userInitiated) { [availableDeviceBytes, volume = self.directory] in
                    if let free = availableDeviceBytes(volume), UInt64(max(0, free)) < version.size + reserve {
                        throw TransferManagerError.deviceStorageFull
                    }
                    try FileManager.default.copyItem(at: file, to: staged)
                }.value
                try Task.checkCancellation()
                guard staging[id] != nil else { throw CancellationError() }
            }
            // Recheck capacity after a copy. Evict a finished transfer only once staging succeeds.
            try makeRoom()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        items.append(item)
        contexts[id] = .init(service: service, onFailure: onFailure, onCompletion: onCompletion, fresh: true)
        stopped = false; publishAndStartNext()
        return id
    }

    /// Queues a copy of `entry` on `source` into `directory` on `profile`. The bytes pass through this
    /// device without being stored on it. `entry` keeps the canonical folder it was chosen from.
    @discardableResult public func enqueueCopy(of entry: RemoteEntry, from source: ConnectionProfile, to profile: ConnectionProfile,
                                               directory: String, conflict: UploadConflictPolicy = .fail,
                                               service: any RemoteFileUploading,
                                               onFailure: ((Error, ConnectionProfile) -> Void)? = nil,
                                               onCompletion: ((ManagedTransfer) -> Void)? = nil) throws -> UUID {
        guard entry.kind == .file || entry.kind == .symlink else { throw TransferManagerError.notRegularFile }
        guard service is any RemoteFileStreaming else { throw TransferManagerError.unavailable }
        let name = entry.exportFilename ?? entry.name
        guard UploadRequest.isValidName(name) else { throw RemoteUploadError.invalidName }
        if let size = entry.size, size > Self.maximumCopyBytes { throw RemoteUploadError.tooLarge(Self.maximumCopyBytes) }
        try makeRoom()
        let id = UUID()
        items.append(.init(id: id, destination: profile, directory: directory, filename: name,
                           source: .remote(profile: source, path: entry.path, canonicalRoot: entry.selectionRoot),
                           expectedBytes: entry.size, conflict: conflict, state: .queued, sentBytes: 0, message: nil,
                           partialVersion: nil, nameTaken: false))
        contexts[id] = .init(service: service, onFailure: onFailure, onCompletion: onCompletion,
                             fresh: entry.kind == .file && entry.exportFilename == nil && RemotePath.name(of: entry.path).utf8.elementsEqual(name.utf8))
        stopped = false; publishAndStartNext()
        return id
    }

    /// Finished transfers give way to new ones, oldest first; unfinished ones never do, and nor does one
    /// that still has the worker's slot, whose partial copy on the server the worker has yet to remove.
    private var evictableIndex: Int? {
        items.firstIndex { ($0.state == .completed || $0.state == .cancelled) && !isActive($0.id) }
    }
    private func makeRoom() throws {
        while items.count >= Self.maximumItems {
            guard let finished = evictableIndex else { throw TransferManagerError.queueFull }
            let id = items.remove(at: finished).id
            if isBatching { evicted.append(id) } else { removeLocalFiles(id) }
        }
    }

    /// Queues a paused, interrupted, failed or cancelled transfer again. `conflict` answers a taken name.
    /// `profiles` are the connections as they are saved now: a transfer made for a connection that has
    /// since changed must be started again, so it can't reach a different server, account or folder.
    public func retry(_ id: UUID, profiles: [ConnectionProfile], conflict: UploadConflictPolicy? = nil,
                      service: any RemoteFileUploading, onFailure: ((Error, ConnectionProfile) -> Void)? = nil,
                      onCompletion: ((ManagedTransfer) -> Void)? = nil) throws {
        guard let index = index(id), !isActive(id), items[index].state != .completed, items[index].state != .queued else { return }
        guard items[index].profiles.allSatisfy({ saved in
            profiles.contains { $0 == saved && OfflinePin.routeKey($0) == OfflinePin.routeKey(saved) }
        }) else { throw TransferManagerError.unavailable }
        if items[index].source == .local, !FileManager.default.fileExists(atPath: stagedURL(items[index]).path) {
            throw RemoteUploadError.sourceUnavailable
        }
        if items[index].isCopy, !(service is any RemoteFileStreaming) { throw TransferManagerError.unavailable }
        if items[index].partialVersion?.allowsResume == false ||
            (items[index].partialVersion == nil && items[index].sentBytes > 0) {
            // A missing stage on launch can leave saved progress without a
            // version. It is no more resumable than an undated source.
            items[index].abandonPartial()
        }
        if let conflict {
            if items[index].mayHaveBackup { items[index].pendingRestoration = true }
            items[index].conflict = conflict
        }
        contexts[id] = .init(service: service, onFailure: onFailure, onCompletion: onCompletion)
        items[index].state = .queued; items[index].message = nil; items[index].nameTaken = false
        stopped = false; publishAndStartNext()
    }

    // MARK: Stopping and removing

    public func pause(_ id: UUID) {
        guard let index = index(id), items[index].isPending else { return }
        items[index].state = .paused; items[index].message = nil
        if let attempt = group?.attempts[id], !attempt.returned {
            group?.accepting = false
            attempt.task?.cancel()
        } else { contexts.removeValue(forKey: id) }
        publishAndStartNext()
    }

    public func cancel(_ id: UUID) {
        guard let index = index(id), items[index].isPending else { return }
        items[index].state = .cancelled; items[index].message = nil
        if let attempt = group?.attempts[id], !attempt.returned {
            group?.accepting = false
            if !attempt.handle.stopDuringStart() { attempt.task?.cancel() }
        } else {
            // A retry waiting in the queue gives up the bytes it kept on the server, as a cancelled transfer does.
            let context = contexts.removeValue(forKey: id)
            if let service = context?.service { discardSavedPartial(items[index], service: service) }
            if items[index].partialVersion != nil { items[index].abandonPartial() }
        }
        publishAndStartNext()
    }

    /// Removes a transfer and its staged file. Its partial copy on the server is removed too when
    /// `service` can reach it; if it can't, a hidden `.rf-upload-….part` file stays there.
    public func remove(_ id: UUID, service: (any RemoteFileUploading)? = nil) {
        guard !isActive(id) else { removeActive(id, service: service); return }
        guard let index = index(id) else { return }
        if let service = service ?? contexts[id]?.service { discardSavedPartial(items[index], service: service) }
        removeRecord(id)
        publishAndStartNext()
    }

    /// Removes every transfer that has finished, successfully or by cancellation.
    public func removeFinished() {
        for item in items where item.state == .completed || item.state == .cancelled {
            // One cancelled a moment ago may still be stopping. It goes when it has, as `remove` has it go,
            // so that its partial copy on the server is removed too.
            if let attempt = group?.attempts[item.id] { attempt.removeWhenFinished = true } else { removeRecord(item.id) }
        }
        publish()
    }

    public func removeAll(service: (any RemoteFileUploading)? = nil) {
        staging.removeAll()
        group?.accepting = false
        savingOnce {
            // Retire queued jobs together so removing one cannot start the next.
            for item in items { remove(item.id, service: service) }
            publishAndStartNext()
        }
    }

    private func removeActive(_ id: UUID, service: (any RemoteFileUploading)?) {
        guard let group, let attempt = group.attempts[id], !attempt.removeWhenFinished, let index = index(id) else { return }
        group.accepting = false
        attempt.removeWhenFinished = true
        // A running worker may still receive OPEN. Once it has returned, a paused or
        // failed row can still own a partial while its peers or the connection drain.
        // Cancel below already removes a queued retry's partial.
        if attempt.returned, !items[index].isPending, let epoch = attempt.cleanupEpoch {
            discardSavedPartial(items[index], service: service ?? group.service, epoch: epoch)
        }
        cancel(id)
    }

    private func removeRecord(_ id: UUID) {
        removeLocalFiles(id)
        contexts.removeValue(forKey: id)
        items.removeAll { $0.id == id }
    }
    /// Returns whether there were any.
    @discardableResult private func removeLocalFiles(_ id: UUID) -> Bool {
        (try? FileManager.default.removeItem(at: jobDirectory(id))) != nil
    }

    /// Best effort: a server that can't be reached keeps its hidden partial file. The removal takes the
    /// worker's slot, after a transfer under way, so that it and the closing of its connection never run
    /// beside a transfer on the same connection.
    /// Only noted here. The caller starts the worker once it has finished changing the list, so that a
    /// removal of several transfers can't start one of them part-way through.
    private func discardSavedPartial(_ item: ManagedTransfer, service: any RemoteFileUploading, epoch: UInt64? = nil,
                                     active: UploadHandleState? = nil) {
        guard service is any ManagedUploadCleaning else { return }
        let action: UploadCleanup
        if let version = active?.closed?.version ?? item.partialVersion, var check = savedCheck(for: item, version: version) {
            check.active = active
            action = .verify(check)
        } else if item.mayHaveBackup { action = .restoreOnly }
        else { return }
        cleanups.append((item, service, epoch ?? cleanupEpoch, action))
    }

    private func savedCheck(for item: ManagedTransfer, version: TransferSourceVersion) -> SavedUploadCheck? {
        guard version.allowsResume, item.sentBytes <= min(version.size, SavedUploadCheck.limit) else { return nil }
        let source: SavedUploadCheck.Source
        switch item.source {
        case .local:
            guard let lease = StagedUploadLease(file: stagedURL(item), in: directory) else { return nil }
            source = .local(lease)
        case .remote(let profile, let path, let root):
            guard profile.id != item.destination.id ||
                (profile == item.destination && OfflinePin.routeKey(profile) == OfflinePin.routeKey(item.destination)) else { return nil }
            source = .remote(profile, path: path, root: root)
        }
        return SavedUploadCheck(source: source, version: version, confirmed: item.sentBytes)
    }
    /// Returns the transports the removals went through.
    private func runCleanups() async -> [any RemoteFileUploading] {
        var used: [any RemoteFileUploading] = []
        while isForeground, !cleanups.isEmpty {
            let next = cleanups.removeFirst()
            guard next.epoch == cleanupEpoch else { continue }
            if !used.contains(where: { ($0 as AnyObject) === (next.service as AnyObject) }) { used.append(next.service) }
            // The worker's own task may be cancelled, and the removal must still be asked for.
            let epoch = next.epoch, generation = UUID()
            let cleanup = Task<Void, Never> { [self] in
                guard !Task.isCancelled, self.isForeground, self.cleanupEpoch == epoch else { return }
                let item = next.item
                let restore = item.mayHaveBackup ? item.filename : nil
                if let managed = next.service as? any ManagedUploadCleaning {
                    try? await managed.cleanUpUpload(profile: item.destination, directory: item.directory,
                                                     partialName: item.partialName, backupID: item.id, restoring: restore,
                                                     action: next.action, onRestored: { [weak self] in
                        self?.didRestore(generation)
                    })
                } else if case .removePartial = next.action {
                    try? await next.service.removePartialUpload(profile: item.destination, directory: item.directory,
                                                               partialName: item.partialName, restoring: restore)
                }
            }
            activeCleanup = ActiveCleanup(generation: generation, item: next.item, service: next.service, task: cleanup)
            await cleanup.value
            // An interrupted channel can retain its operation past the cleanup
            // deadline. It must not keep the staged file alive as well.
            if case .verify(let check) = next.action, case .local(let lease) = check.source { lease.release() }
            if let closing = activeCleanup?.closing {
                await closing.value
                used.removeAll { ($0 as AnyObject) === (next.service as AnyObject) }
            }
            activeCleanup = nil
        }
        return used
    }

    /// No new attempt can start while this cleanup owns the slot. Remove may
    /// already have queued another cleanup of the same abandoned generation.
    private func didRestore(_ generation: UUID) {
        guard let activeCleanup, activeCleanup.generation == generation else { return }
        let id = activeCleanup.item.id
        cleanups.removeAll { next in
            guard next.item.id == id, case .restoreOnly = next.action else { return false }
            return true
        }
        for index in cleanups.indices where cleanups[index].item.id == id {
            cleanups[index].item.pendingRestoration = false
        }
        guard let index = index(id), items[index].mayHaveBackup else { return }
        items[index].pendingRestoration = items[index].partialVersion == nil ? nil : false
        publish()
    }

    /// A removal can be all that still uses a forgotten host. Its row may be
    /// gone, so neither looking through the list nor joining a transfer suffices.
    private func interruptCleanup(where matching: (ManagedTransfer) -> Bool) -> Task<Void, Never>? {
        guard let current = activeCleanup, matching(current.item) else { return nil }
        current.task.cancel()
        return closeAfterCleanup(current)
    }

    /// A scoped reset can select a finished group while another host is
    /// restoring a replacement through the same pool. Join that removal
    /// before closing the pool, cancelling only a matching removal.
    private func closeAfterCleanup(_ current: ActiveCleanup) -> Task<Void, Never> {
        if let closing = current.closing { return closing }
        let closing = Task {
            await current.task.value
            await Self.close(current.service, lockingKeys: false)
        }
        activeCleanup?.closing = closing
        if let group, group.closing == nil, (group.service as AnyObject) === (current.service as AnyObject) {
            group.closing = closing
        }
        return closing
    }

    private func canHandOff(_ group: Group) -> Bool {
        // Re-admitting the leader alone must first publish the old group's outcome.
        // The coordinator would otherwise see the same active ID in both runs.
        guard group.closing == nil, cleanups.isEmpty, isForeground, !stopped,
              let next = items.first(where: { $0.state == .queued }), next.id != group.leader.id,
              let context = contexts[next.id] else { return false }
        return group.serves(next, context: context) && group.overlapping == canOverlap(next, context: context)
    }

    /// Keep the group installed across every await. In particular, an arrival while a
    /// channel or connection is closing must never start on that connection.
    private func finish(_ group: Group) async {
        if let channels = group.channels, let batched = group.service as? any BatchedTransferring {
            // In particular, return the only SFTP slot before a foreground partial removal.
            if let read = channels.read {
                // The two directions belong to different hosts. Return both slots
                // together so an inter-server copy pays just one closing round trip.
                async let reader: Void = batched.endSnapshotBatch(read)
                await batched.endSnapshotBatch(channels.write)
                await reader
            } else { await batched.endSnapshotBatch(channels.write) }
        }
        await group.closing?.value
        await cleanUpAndClose(group)
        advance(after: group, reusing: nil, alreadySaved: true)
    }

    private func cleanUpAndClose(_ group: Group?) async {
        var used = await runCleanups()
        let cleanedOnGroupService = group.map { group in
            used.contains { ($0 as AnyObject) === (group.service as AnyObject) }
        } == true
        if let group, !cleanedOnGroupService { used.append(group.service) }
        for service in used {
            let same = group.map { ($0.service as AnyObject) === (service as AnyObject) } == true
            if same, let closing = group?.closing {
                await closing.value
                // A scoped interruption closed the pool for the stopped transfers. A
                // surviving removal on another route can have authenticated again since
                // that close began. Drain this use too before handing the pool back.
                if cleanedOnGroupService {
                    await Self.close(service, lockingKeys: (!isForeground || stopped) && !hasForegroundWindow())
                }
                continue
            }
            let more = isForeground && !stopped && items.first(where: { $0.state == .queued }).map { next in
                guard let context = contexts[next.id], (context.service as AnyObject) === (service as AnyObject) else { return false }
                // Don't let an old authenticated session cross a route change, even when the
                // two spellings of the account would compare equal as Swift strings.
                if same, let group { return group.serves(next, context: context) }
                return true
            } == true
            guard !more else { continue }
            let lock = (!isForeground || stopped) && !hasForegroundWindow()
            if same, let group {
                await closeOnce(group, lockingKeys: lock).value
            } else {
                await Self.close(service, lockingKeys: lock)
            }
        }
    }

    /// Interrupt and the last returning task can both need this close. They must await the
    /// same work before a newly queued transfer can acquire the service.
    private func closeOnce(_ group: Group, lockingKeys: Bool) -> Task<Void, Never> {
        if let closing = group.closing { return closing }
        let closing = Task { [service = group.service] in await Self.close(service, lockingKeys: lockingKeys) }
        group.closing = closing
        return closing
    }

    private func advance(after group: Group, reusing channels: Channels?, alreadySaved: Bool = false) {
        lastGroup = (group.leader.id, items.filter { isActive($0.id) })
        var changed = false
        for (id, attempt) in group.attempts where attempt.removeWhenFinished { removeRecord(id); changed = true }
        self.group = nil
        activeIDs.removeAll()
        activeID = nil
        if !startNext(reusing: channels) {
            if changed || !alreadySaved { publish() } else { didChange?() }
        }
    }

    /// Queued work starts only while foregrounded, where trust and unlock prompts can be shown.
    public func setForeground(_ value: Bool, sceneID: UUID? = nil) {
        hadScenes = true
        sceneStates[sceneID ?? Self.defaultSceneID] = value
        guard isForeground else { return }
        saveIfUnsaved()
        startNext()
    }
    /// The saved list is protected while the device is locked, so what a transfer did in the background then
    /// could only be recorded in memory. This writes it again: when the app comes to the front, and when
    /// iOS says protected files can be reached, which on a device with a passcode can be the later of the two.
    public func saveIfUnsaved() {
        if persistenceError != nil { publish() }
    }
    public func removeScene(_ id: UUID) { sceneStates.removeValue(forKey: id) }

    /// Marks every pending transfer interrupted and waits for the worker to drain. No automatic reconnect.
    public func interrupt(reason: String) async { await interruptNow(reason: reason).value }

    /// The part of an interruption that can't wait, done before this returns: see `DownloadManager.interruptNow`.
    @discardableResult public func interruptNow(reason: String) -> Task<Void, Never> {
        staging.removeAll()
        stopped = true
        cleanupEpoch &+= 1
        cleanups.removeAll()
        activeCleanup?.task.cancel()
        for index in items.indices where items[index].isPending {
            items[index].state = .interrupted; items[index].message = reason
        }
        group?.accepting = false
        let attempts = group.map { Array($0.attempts.values) } ?? []
        for attempt in attempts {
            attempt.cleanupEpoch = nil
            if !attempt.returned { attempt.task?.cancel() }
        }
        let cleanup = cleanupWorker
        let closing = group.map { closeOnce($0, lockingKeys: !hasForegroundWindow()) }
        // Retire exactly the contexts present at interruption, before a callback can enqueue more.
        contexts.removeAll()
        publish()
        return Task {
            await closing?.value
            for attempt in attempts { await attempt.task?.value }
            await cleanup?.value
        }
    }

    /// Interrupts only the queued and active transfers `matching` selects, as when a connection they use was
    /// edited, removed or had its host key forgotten. Others keep their place and the queue isn't stopped.
    public func interrupt(reason: String, where matching: (ManagedTransfer) -> Bool) async {
        staging = staging.filter { !matching($0.value) }
        cleanups.removeAll { matching($0.item) }
        let stoppingCleanup = interruptCleanup(where: matching)
        let selected = Set(items.filter(matching).map(\.id))
        var changed = false
        for index in items.indices where selected.contains(items[index].id) && items[index].isPending {
            items[index].state = .interrupted; items[index].message = reason
            contexts.removeValue(forKey: items[index].id)
            changed = true
        }
        var stopping = [Task<Void, Never>]()
        var closing: Task<Void, Never>?
        if let group, !selected.isDisjoint(with: activeIDs) {
            group.accepting = false
            for (id, attempt) in group.attempts where selected.contains(id) {
                // Also invalidate a Cancel or Remove that hasn't received its OPEN reply yet.
                attempt.cleanupEpoch = nil
                if !attempt.returned, let task = attempt.task { task.cancel(); stopping.append(task) }
            }
            // A predicate may select just one member. Do not close under a surviving peer.
            if activeIDs.isSubset(of: selected) {
                if let activeCleanup, (activeCleanup.service as AnyObject) === (group.service as AnyObject) {
                    closing = closeAfterCleanup(activeCleanup)
                } else {
                    closing = closeOnce(group, lockingKeys: false)
                }
                stopping = group.attempts.values.compactMap(\.task)
            }
        }
        if changed { publish() }
        await stoppingCleanup?.value
        await closing?.value
        for task in stopping { await task.value }
    }

    // MARK: Running

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }
    private func jobDirectory(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func stagedURL(_ item: ManagedTransfer) -> URL { jobDirectory(item.id).appendingPathComponent(item.filename) }

    /// Makes several changes to the queue and saves them once, before this returns. The changes can't wait for
    /// anything, so nothing else sees the queue between them and nothing starts until all are made.
    public func savingOnce(_ changes: () -> Void) {
        guard !isBatching else { changes(); return }
        isBatching = true
        changes()
        isBatching = false
        guard batchChanged else { return }
        batchChanged = false
        publishAndStartNext()
        // Only now that the saved list is without them. Killed before that save, the app reopens to every cancelled
        // upload that gave way, still with its file; killed after it, it sweeps the files left at the next launch.
        var freed = false
        for id in evicted where removeLocalFiles(id) { freed = true }
        evicted.removeAll()
        // The save may have been refused for want of the space those files took. Nothing has been sent yet.
        if freed, persistenceError != nil { publish() }
    }
    @ObservationIgnored private var isBatching = false
    /// Finished transfers that gave way to the ones being queued, whose files go once that is saved.
    @ObservationIgnored private var evicted: [UUID] = []
    @ObservationIgnored private var batchChanged = false

    /// Saves the change just made, together with the transfer it lets start if there is one.
    private func publishAndStartNext() {
        guard !isBatching else { batchChanged = true; return }
        if !startNext() { publish() }
    }

    private func canOverlap(_ item: ManagedTransfer, context: JobContext) -> Bool {
        guard Self.filesAtOnce > 1, context.fresh, item.conflict == .fail, item.partialVersion == nil,
              let bytes = item.expectedBytes, bytes <= min(Self.smallFileBytes, Self.bytesAtOnce),
              let transport = context.service as? any OverlappedRemoteFileUploading else { return false }
        guard case .remote(let source, let path, _) = item.source else { return true }
        if source.id != item.destination.id { return transport.supportsMultipleTransferHosts }
        return source == item.destination && OfflinePin.routeKey(source) == OfflinePin.routeKey(item.destination)
            && RemotePath.parent(of: path) != item.directory
    }

    /// Only a contiguous prefix can run together. Case/width folding is conservative scheduling
    /// only. The exact spelling and the conflict decision always reach the server unchanged.
    private func accepts(_ item: ManagedTransfer, context: JobContext, in group: Group) -> Bool {
        guard group.accepting, group.attempts.count < Self.filesAtOnce, canOverlap(item, context: context),
              let bytes = item.expectedBytes, group.reserved <= Self.bytesAtOnce - bytes,
              group.serves(item, context: context), group.leader.directory.utf8.elementsEqual(item.directory.utf8),
              !group.names.contains(Self.collisionKey(item.filename)) else { return false }
        if case .remote(_, _, let root) = item.source, case .remote(_, _, let first) = group.leader.source {
            return root.utf8.elementsEqual(first.utf8)
        }
        return true
    }

    private static func collisionKey(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// A picker queues files one by one. Let them join a compatible group until it fills
    /// or its first member returns. No later group starts until this one drains completely.
    @discardableResult private func startNext(reusing channels: Channels? = nil) -> Bool {
        guard isForeground, !isBatching, cleanupWorker == nil else { return false }
        if !cleanups.isEmpty {
            if group == nil {
                cleanupWorker = Task { [weak self] in
                    guard let self else { return }
                    await self.cleanUpAndClose(nil)
                    self.cleanupWorker = nil
                    self.startNext()
                }
            }
            return false
        }
        guard !stopped, group?.accepting != false else { return false }
        var changed = false
        for index in items.indices where items[index].state == .queued {
            let item = items[index]
            guard let context = contexts[item.id] else {
                items[index].state = .interrupted; items[index].message = "Retry to continue this transfer."
                changed = true
                continue
            }
            let current: Group
            if let group {
                guard accepts(item, context: context, in: group) else { group.accepting = false; break }
                current = group
            } else {
                current = Group(item, service: context.service, overlapping: canOverlap(item, context: context), reusing: channels)
                group = current
                activeID = item.id
            }
            let attempt = Attempt(epoch: cleanupEpoch)
            current.attempts[item.id] = attempt
            if current.overlapping {
                current.names.insert(Self.collisionKey(item.filename))
                current.reserved += item.expectedBytes ?? 0
            }
            items[index].state = .transferring
            activeIDs.insert(item.id)
            attempt.task = Task { [weak self] in
                guard let self else { return }
                await self.run(item, context: context, attempt: attempt, in: current)
            }
            changed = true
            if !current.overlapping || current.attempts.count >= Self.filesAtOnce {
                current.accepting = false
                break
            }
        }
        if changed { publish() }
        return changed
    }

    private func send(_ item: ManagedTransfer, attempt: Attempt, in group: Group) async throws -> RemoteEntry {
        try Task.checkCancellation()
        let service = group.service
        let source: any TransferSource
        switch item.source {
        case .local: source = LocalFileTransferSource(url: stagedURL(item))
        case .remote(let profile, let path, let canonicalRoot):
            guard let streaming = service as? any RemoteFileStreaming else { throw TransferManagerError.unavailable }
            var remote = RemoteFileTransferSource(service: streaming, profile: profile, path: path, canonicalRoot: canonicalRoot)
            remote.sameConnection = profile == item.destination
            remote.batch = group.channels?.read
            remote.reportRoute = { [weak self, weak attempt] route in
                guard let attempt else { return }
                await self?.recordRoute(route, id: item.id, attempt: attempt)
            }
            source = remote
        }
        var request = UploadRequest(directory: item.directory, name: item.filename, conflict: item.conflict,
                                    partialName: item.partialName, resumeVersion: item.partialVersion,
                                    limit: item.isCopy ? Self.maximumCopyBytes : Self.maximumUploadBytes)
        request.backupID = item.id
        request.managedHandle = attempt.handle
        request.confirmedPartialBytes = item.sentBytes
        if group.overlapping { request.overlapLimit = item.expectedBytes }
        else { request.retryingCopy = contexts[item.id]?.retryingCopy }
        let started: UploadStartHandler = { [weak self] version, offset in
            await self?.recordStart(version: version, offset: offset, id: item.id, attempt: attempt)
        }
        let progress: DownloadProgressHandler = { [weak self] progress in
            await self?.updateProgress(progress, id: item.id, attempt: attempt)
        }
        if let batched = service as? any BatchedTransferring, let channels = group.channels {
            return try await batched.uploadFile(profile: item.destination, request: request, source: source,
                                                batch: channels.write, started: started, progress: progress)
        }
        return try await service.uploadFile(profile: item.destination, request: request, source: source,
                                            started: started, progress: progress)
    }

    private func run(_ item: ManagedTransfer, context: JobContext, attempt: Attempt, in group: Group) async {
        var requeued = false, discardStage = false
        do {
            let entry = try await send(item, attempt: attempt, in: group)
            group.accepting = false
            // Publication already succeeded. A Pause racing it must not leave a stale paused row
            // that would collide with the published file on Resume.
            if let index = index(item.id), items[index].state == .transferring || items[index].state == .paused {
                items[index].state = .completed; items[index].message = nil
                items[index].sentBytes = entry.size ?? items[index].sentBytes
                items[index].partialVersion = nil; items[index].nameTaken = false
                items[index].pendingRestoration = nil
                // Keep the requested spelling if the server returns a canonically equivalent name.
                if entry.name != item.filename, UploadRequest.isValidName(entry.name) {
                    items[index].filename = entry.name
                }
                discardStage = !item.isCopy
                arrivals[item.destination.id.uuidString + "|" + item.directory, default: 0] += 1
                context.onCompletion?(items[index])
            } else { try Task.checkCancellation() }
        } catch {
            group.accepting = false
            if let grown = error as? TransferNeedsOwnSlot, group.overlapping, !attempt.opened, !Task.isCancelled,
               let index = index(item.id), items[index].state == .transferring {
                // The transport checked the current size before opening or modifying the partial.
                // Run alone once, with the real hard limit. Never replay a possibly issued write.
                contexts[item.id]?.fresh = false
                items[index].expectedBytes = grown.size
                items[index].state = .queued
                requeued = true
            } else if let refusal = error as? CopyOpenRefused, group.overlapping, group.attempts.count > 1,
                      !Task.isCancelled, let index = index(item.id),
                      !attempt.opened, items[index].state == .transferring,
                      items[index].sentBytes == 0, items[index].partialVersion == nil {
                // A refused OPEN owns no destination. Any reader has already
                // closed, so peers can release their slots independently.
                contexts[item.id]?.fresh = false
                contexts[item.id]?.retryingCopy = refusal.source
                items[index].state = .queued
                requeued = true
            } else if group.attempts.count > 1, error is CancellationError, !Task.isCancelled {
                // Losing a shared connection can cancel a peer's request. Nobody stopped
                // this file. Keep its confirmed bytes for Retry, without replaying a write.
                failed(item, error: RemoteFileError.connectionEnded, attempt: attempt, context: context)
            } else {
                failed(item, error: (error as? CopyOpenRefused)?.failure ?? error, attempt: attempt, context: context)
            }
        }
        if !requeued { contexts.removeValue(forKey: item.id) }
        attempt.returned = true
        let last = group.attempts.values.allSatisfy(\.returned)
        let handOff = last && canHandOff(group)
        // Commit the result before deleting the staged file or awaiting a peer's
        // cleanup. A synchronous handoff still saves it together with the next start.
        if handOff {
            advance(after: group, reusing: group.channels)
        } else {
            publish()
        }
        // Only a confirmed publication can release this private copy. It may
        // have occupied the last space needed for either saved list. Retry now,
        // before the next worker or a potentially slow close, if both failed.
        if discardStage, removeLocalFiles(item.id), !lastTransitionStored { publish() }
        if last && !handOff { await finish(group) }
    }

    private func failed(_ item: ManagedTransfer, error: Error, attempt: Attempt, context: JobContext) {
        let shown: Error = switch error {
        case RemoteDocumentLinkError.outsideConnection, RemoteResourceError.outsideDocument: OriginalFileExportError.outsideRoot
        default: error
        }
        if let index = index(item.id), items[index].state == .transferring {
            items[index].state = error is CancellationError ? .cancelled : .failed
            items[index].message = error is CancellationError ? nil : shown.localizedDescription
            if case RemoteUploadError.destinationExists = error { items[index].nameTaken = true }
            if !(error is CancellationError) { context.onFailure?(error, item.destination) }
        }
        // A cancelled OPEN may be acknowledged after the row was stopped. It still owns that
        // partial even though its start callback must not revive the row or publish new progress.
        if let index = index(item.id), attempt.opened || items[index].partialVersion != nil || items[index].mayHaveBackup,
           attempt.removeWhenFinished || items[index].state == .cancelled ||
           (items[index].state != .paused && !Self.allowsResume(after: error)) {
            // OPEN establishes which attempt to check. It does not keep an
            // unrelated replacement from taking that name once the file closes.
            if !attempt.opened, items[index].mayHaveBackup { items[index].pendingRestoration = true }
            if let epoch = attempt.cleanupEpoch {
                if attempt.opened, context.service is any ManagedUploadCleaning {
                    discardSavedPartial(items[index], service: context.service, epoch: epoch, active: attempt.handle)
                } else if attempt.opened {
                    cleanups.append((items[index], context.service, epoch, .removePartial))
                } else if attempt.removeWhenFinished || items[index].state == .cancelled {
                    discardSavedPartial(items[index], service: context.service, epoch: epoch)
                } else if items[index].mayHaveBackup {
                    cleanups.append((items[index], context.service, epoch, .restoreOnly))
                }
            }
            // A refused preflight on an occupied private name stays refused.
            // A stopped attempt or lost source instead abandons the old name.
            let refused = (error as? RemoteUploadError) == .refused && items[index].state != .cancelled
            if attempt.opened || (items[index].partialVersion != nil && !refused) {
                items[index].abandonPartial()
            } else {
                items[index].partialVersion = nil; items[index].sentBytes = 0
            }
        }
    }

    private static func close(_ service: any RemoteFileUploading, lockingKeys: Bool) async {
        if !lockingKeys, let closer = service as? any RemoteFileSessionClosing { await closer.closeSessionPreservingUnlockedIdentities() }
        else { await (service as? any RemoteFileService)?.disconnect() }
    }

    private func recordRoute(_ route: CopyRoute, id: UUID, attempt: Attempt) {
        guard group?.attempts[id] === attempt, !attempt.returned, let index = index(id) else { return }
        // A small cross-server copy can read the source before it opens the destination.
        attempt.route = route
        // A direct suffix proves nothing about a resumed prefix. Any relay, however, rules out
        // an entirely server-side copy, even when the original manifest had no route.
        if route == .relayedThroughDevice {
            let wasDirect = items[index].copyRoute == .directOnServer
            items[index].copyRoute = route
            // Retire the old direct claim before streaming, in case the app stops before the next progress save.
            if wasDirect { persist() }
        } else if items[index].sentBytes == 0, items[index].copyRoute == nil {
            items[index].copyRoute = route
        }
    }

    /// Persist which source version the server's partial copy holds before any of its bytes are sent,
    /// so bytes kept after an interruption are never attributed to a different version.
    private func recordStart(version: TransferSourceVersion, offset: UInt64, id: UUID, attempt: Attempt) {
        guard group?.attempts[id] === attempt, !attempt.returned, let index = index(id) else { return }
        attempt.opened = true
        guard items[index].state == .transferring || items[index].state == .paused || items[index].state == .interrupted else { return }
        // Kept even for a source that can't be continued from: it marks that the server holds a partial
        // copy, which a cancellation or removal then asks it to drop.
        if items[index].pendingRestoration == false { items[index].pendingRestoration = nil }
        // A restart discards the old route. A resumed or rename-only job retains any relayed prefix.
        if offset == 0 { items[index].copyRoute = attempt.route }
        attempt.telemetry = TransferTelemetry(.init(receivedBytes: offset, totalBytes: version.size))
        items[index].partialVersion = version
        items[index].sentBytes = offset
        // What is being sent is this version. A size read from a folder's list some time ago may not be its.
        items[index].expectedBytes = version.size
        publish()
    }
    static func allowsResume(after error: Error) -> Bool {
        switch error {
        case RemoteUploadError.destinationExists: return true // The bytes are there; only the name is undecided.
        case is RemoteUploadError, is TransferManagerError, is OriginalFileExportError, is RemoteDocumentLinkError, is RemoteResourceError: return false
        case RemoteFileError.tooLarge, RemoteFileError.notFound, RemoteFileError.permissionDenied,
             RemoteFileError.invalidPath, RemoteFileError.unsupportedFile: return false
        default: return true
        }
    }
    private func updateProgress(_ progress: DownloadProgress, id: UUID, attempt: Attempt) {
        guard group?.attempts[id] === attempt, !attempt.returned, let index = index(id), items[index].state == .transferring else { return }
        attempt.telemetry?.record(progress)
        items[index].sentBytes = progress.receivedBytes
        // The partial copy is on the server, so after the app is closed mid-transfer the saved count is all
        // the list has to show for it. It is saved every couple of seconds, not for every confirmation, and
        // can only be short of what the server holds, which is what Retry measures and continues from.
        if ContinuousClock.now - lastProgressSave >= progressSaveInterval {
            lastProgressSave = .now
            persist(progressOnly: true)
        }
        didChange?()
    }
    private func updateStatus() {
        let pending = items.contains(where: \.isPending)
        let problems = Set(items.lazy.filter { $0.state == .failed || $0.state == .interrupted }.map(\.id))
        let listed = !items.isEmpty
        if hasTransfers != listed { hasTransfers = listed }
        if hasPendingTransfers != pending { hasPendingTransfers = pending }
        if problemTransferIDs != problems { problemTransferIDs = problems }
    }
    private func publish() { updateStatus(); persist(); didChange?() }
    nonisolated static let listName = "transfers.json", unsavedListName = "transfers-unsaved.json"
    static func files(in directory: URL) -> SavedQueueFiles<ManagedTransfer> {
        .init(list: directory.appendingPathComponent(listName), unsaved: directory.appendingPathComponent(unsavedListName),
              limit: 8 * 1024 * 1024, tooLarge: TransferManagerError.queueFull)
    }
    private let files: SavedQueueFiles<ManagedTransfer>
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private var lastTransitionStored = true
    /// Used only on `writer`.
    private let encoder = SavedQueueEncoder<ManagedTransfer>()
    private let writer = DispatchQueue(label: "RemoteFiles.transfers.persistence", qos: .utility)
    /// Writes the saved list. Replaced in tests to stand for a locked device, which refuses it.
    var writeList: @Sendable (Data, URL) throws -> Void = { bytes, url in
        try bytes.write(to: url, options: [.atomic, .protected])
    }
    /// Submit snapshots in revision order. A synchronous transition (including interruptNow)
    /// is a barrier for earlier progress writes, including the fallback file and its removal.
    private func persist(progressOnly: Bool = false) {
        revision += 1
        let snapshot = SavedQueue(revision: revision, items: items)
        let save: @Sendable () -> (error: String?, stored: Bool) = { [files, encoder, writeList] in
            files.writeSnapshot(snapshot, encode: encoder.encode, using: writeList)
        }
        if progressOnly {
            writer.async { [weak self] in
                let error = save().error
                Task { @MainActor [weak self] in
                    guard let self, self.revision == snapshot.revision else { return }
                    self.persistenceError = error
                }
            }
        } else {
            let result = writer.sync(execute: save)
            lastTransitionStored = result.stored
            persistenceError = result.error
        }
    }
}
