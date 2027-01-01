import Foundation

/// Lists folders ahead of need. Returns nil when no session is open for this profile; it must never
/// open one: work nobody asked for must not connect, prompt for a key or replace a session.
public protocol BackgroundFolderListing: Sendable {
    func listDirectoryInBackground(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot?
    func listDirectoryInBackground(profile: ConnectionProfile, path: String, resolvesLinks: Bool) async throws -> DirectorySnapshot?
}

public extension BackgroundFolderListing {
    func listDirectoryInBackground(profile: ConnectionProfile, path: String, resolvesLinks: Bool) async throws -> DirectorySnapshot? {
        try await listDirectoryInBackground(profile: profile, path: path)
    }
}

/// Lists a folder and also hands over what has arrived so far, so that a person can start on a large or
/// distant folder before all of it is here. Each `partial` holds every entry so far, in the server's
/// order, with symbolic links not yet resolved.
public protocol ProgressiveFolderListing: Sendable {
    func listDirectory(profile: ConnectionProfile, path: String,
                       partial: @escaping @Sendable (DirectorySnapshot) -> Void) async throws -> DirectorySnapshot
}

/// Shares a request until its last waiter leaves or the session closes.
public actor CoalescingFileService: RemoteFileService, ProgressiveFolderListing, RemoteFileSessionClosing, HostSessionClosing,
    KeyExchangeReporting {
    private struct Key: Hashable {
        let profile: ConnectionProfile; let path: RemotePathKey; let limit: Int
        init(profile: ConnectionProfile, path: String, limit: Int) { self.profile = profile; self.path = RemotePathKey(path); self.limit = limit }
    }
    private struct VersionedKey: Hashable { let read: Key; let allowedRoot: String?; let since: RemoteFileVersion? }
    /// The wrapped service, for background work that must neither join nor cancel others' requests.
    public nonisolated let base: any RemoteFileService
    /// Cancellation must remove a waiter synchronously. A refresh submitted immediately
    /// after cancel() must never join the abandoned task while its transport drains.
    private final class Flights<K: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
        private struct Flight {
            let id: UUID
            let task: Task<Void, Never>
            var waiters: [UUID: CheckedContinuation<Value, Error>]
        }
        private let lock = NSLock()
        private var active: [K: Flight] = [:]
        var waiterCount: Int { lock.withLock { active.values.reduce(0) { $0 + $1.waiters.count } } }
        func contains(_ waiter: UUID, for key: K) -> Bool { lock.withLock { active[key]?.waiters[waiter] != nil } }

        func join(_ key: K, waiter: UUID, continuation: CheckedContinuation<Value, Error>,
                  start: (UUID) -> Task<Void, Never>) {
            lock.withLock {
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                if active[key] != nil {
                    active[key]!.waiters[waiter] = continuation
                } else {
                    let id = UUID()
                    active[key] = Flight(id: id, task: start(id), waiters: [waiter: continuation])
                }
            }
        }
        func finish(_ key: K, id: UUID, result: Result<Value, Error>) {
            let completed = lock.withLock { active[key]?.id == id ? active.removeValue(forKey: key) : nil }
            guard let completed else { return }
            for waiter in completed.waiters.values { waiter.resume(with: result) }
        }
        func cancel(_ key: K, waiter: UUID) {
            let (continuation, task) = lock.withLock {
                let continuation = active[key]?.waiters.removeValue(forKey: waiter)
                let task = active[key]?.waiters.isEmpty == true ? active.removeValue(forKey: key)?.task : nil
                return (continuation, task)
            }
            task?.cancel()
            continuation?.resume(throwing: CancellationError())
        }
        func cancel(where matches: (K) -> Bool) {
            let cancelled = lock.withLock { active.keys.filter(matches).compactMap { active.removeValue(forKey: $0) } }
            for flight in cancelled {
                flight.task.cancel()
                for waiter in flight.waiters.values { waiter.resume(throwing: CancellationError()) }
            }
        }
    }
    private let lists = Flights<Key, DirectorySnapshot>()
    private let reads = Flights<Key, Data>()
    private let versionedReads = Flights<VersionedKey, RemoteFileRead>()
    /// Lets controlled transport tests wait for both callers to join before cancelling one.
    var readWaiterCount: Int { reads.waiterCount }
    public init(base: any RemoteFileService) { self.base = base }

    public func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        do { return try await browseDirectory(profile: profile, path: path, partial: nil) }
        catch let failure as FolderListingFailure { throw failure.underlying }
    }
    public func listDirectory(profile: ConnectionProfile, path: String,
                              partial: @escaping @Sendable (DirectorySnapshot) -> Void) async throws -> DirectorySnapshot {
        do { return try await browseDirectory(profile: profile, path: path, partial: partial) }
        catch let failure as FolderListingFailure { throw failure.underlying }
    }
    /// Share the stage as well as the result, even if the first waiter only wants a plain listing.
    /// Whoever joins a listing already under way gets only its result.
    public func browseDirectory(profile: ConnectionProfile, path: String,
                                partial: (@Sendable (DirectorySnapshot) -> Void)?) async throws -> DirectorySnapshot {
        let key = Key(profile: profile, path: path, limit: 0), waiter = UUID()
        return try await waiting(lists, key: key, waiter: waiter) { [base, lists] in
            let report = partial.map { receive in { @Sendable (snapshot: DirectorySnapshot) in
                if lists.contains(waiter, for: key) { receive(snapshot) }
            } }
            return try await base.browseDirectory(profile: profile, path: path, partial: report)
        }
    }
    public func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data {
        try await waiting(reads, key: Key(profile: profile, path: path, limit: limit)) { [base] in
            try await base.readFile(profile: profile, path: path, limit: limit)
        }
    }
    public func readFileIfChanged(profile: ConnectionProfile, path: String, allowedRoot: String?, limit: Int, since: RemoteFileVersion?) async throws -> RemoteFileRead {
        let key = VersionedKey(read: Key(profile: profile, path: path, limit: limit), allowedRoot: allowedRoot, since: since)
        return try await waiting(versionedReads, key: key) { [base] in
            try await base.readFileIfChanged(profile: profile, path: path, allowedRoot: allowedRoot, limit: limit, since: since)
        }
    }
    private func waiting<K, V>(_ flights: Flights<K, V>, key: K, waiter: UUID = UUID(),
                               operation: @escaping @Sendable () async throws -> V) async throws -> V {
        let value: V = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                flights.join(key, waiter: waiter, continuation: continuation) { id in
                    Task {
                        let result: Result<V, Error>
                        do {
                            try Task.checkCancellation()
                            result = .success(try await operation())
                        } catch { result = .failure(error) }
                        flights.finish(key, id: id, result: result)
                    }
                }
            }
        } onCancel: { flights.cancel(key, waiter: waiter) }
        try Task.checkCancellation()
        return value
    }
    public func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        try Task.checkCancellation()
        return try await base.resolveEntry(profile: profile, path: path)
    }
    public func readDocumentFile(profile: ConnectionProfile, path: String, allowedRoot: String, limit: Int) async throws -> Data {
        try Task.checkCancellation()
        let bytes = try await base.readDocumentFile(profile: profile, path: path, allowedRoot: allowedRoot, limit: limit)
        try Task.checkCancellation()
        return bytes
    }
    public func readVersionedSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int) async throws -> (data: Data, version: RemoteFileVersion?) {
        try Task.checkCancellation()
        let result = try await base.readVersionedSearchFile(profile: profile, path: path, canonicalRoot: canonicalRoot, limit: limit)
        try Task.checkCancellation()
        return result
    }
    public func readSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int) async throws -> Data {
        try Task.checkCancellation()
        // Search cancellation must never cancel a foreground preview of the same file.
        let bytes = try await base.readSearchFile(profile: profile, path: path, canonicalRoot: canonicalRoot, limit: limit)
        try Task.checkCancellation()
        return bytes
    }
    public func resolveDocumentLink(profile: ConnectionProfile, documentPath: String, reference: String) async throws -> RemoteEntry {
        try Task.checkCancellation()
        let entry = try await base.resolveDocumentLink(profile: profile, documentPath: documentPath, reference: reference)
        try Task.checkCancellation()
        return entry
    }
    public func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        try await base.downloadFile(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination, limit: limit)
    }
    public func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL,
                             limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await base.downloadFile(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination, limit: limit, progress: progress)
    }
    public func disconnect() async {
        cancelCoalesced()
        await base.disconnect()
    }
    /// As `disconnect()`, but a base that can close its transport without locking keys does. A base that
    /// can't, such as Demo's, has no keys to lock.
    public func closeSessionPreservingUnlockedIdentities() async {
        cancelCoalesced()
        if let closer = base as? any RemoteFileSessionClosing { await closer.closeSessionPreservingUnlockedIdentities() }
        else { await base.disconnect() }
    }
    public func keyExchange(of connectionID: UUID) async -> ConnectionKeyExchange? {
        await (base as? any KeyExchangeReporting)?.keyExchange(of: connectionID)
    }

    /// Closes one server's connection where the base keeps one for each, and everything otherwise.
    public func closeSession(of connectionID: UUID) async {
        guard let closer = base as? any HostSessionClosing else { await closeSessionPreservingUnlockedIdentities(); return }
        cancelCoalesced(connectionID)
        await closer.closeSession(of: connectionID)
    }
    private func cancelCoalesced(_ id: UUID? = nil) {
        lists.cancel { id == nil || $0.profile.id == id }
        reads.cancel { id == nil || $0.profile.id == id }
        versionedReads.cancel { id == nil || $0.read.profile.id == id }
    }
    // Snapshot downloads, like original exports, never join foreground coalesced reads.
    public func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                                     limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await base.downloadSnapshotFile(profile: profile, path: path, canonicalRoot: canonicalRoot,
                                            destination: destination, limit: limit, progress: progress)
    }
}
