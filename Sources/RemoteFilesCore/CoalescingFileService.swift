import Foundation

/// Lists folders ahead of need. Returns nil when no session is open for this profile; it must never
/// open one: work nobody asked for must not connect, prompt for a key or replace a session.
public protocol BackgroundFolderListing: Sendable {
    func listDirectoryInBackground(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot?
}

/// Lists a folder and also hands over what has arrived so far, so that a person can start on a large or
/// distant folder before all of it is here. Each `partial` holds every entry so far, in the server's
/// order, with symbolic links not yet resolved.
public protocol ProgressiveFolderListing: Sendable {
    func listDirectory(profile: ConnectionProfile, path: String,
                       partial: @escaping @Sendable (DirectorySnapshot) -> Void) async throws -> DirectorySnapshot
}

/// Shares an in-flight request for the same resource. Cancellation retires the shared request;
/// all its waiters observe cancellation, and the next explicit request starts fresh work.
public actor CoalescingFileService: RemoteFileService, ProgressiveFolderListing, RemoteFileSessionClosing, HostSessionClosing,
    KeyExchangeReporting {
    private struct Key: Hashable {
        let profile: ConnectionProfile; let path: RemotePathKey; let limit: Int
        init(profile: ConnectionProfile, path: String, limit: Int) { self.profile = profile; self.path = RemotePathKey(path); self.limit = limit }
    }
    private struct VersionedKey: Hashable { let read: Key; let allowedRoot: String?; let since: RemoteFileVersion? }
    /// The wrapped service, for background work that must neither join nor cancel others' requests.
    public nonisolated let base: any RemoteFileService
    private var lists: [Key: (UUID, Task<DirectorySnapshot, Error>)] = [:]
    private var reads: [Key: (UUID, Task<Data, Error>)] = [:]
    private var versionedReads: [VersionedKey: (UUID, Task<RemoteFileRead, Error>)] = [:]
    public init(base: any RemoteFileService) { self.base = base }
    public func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        try Task.checkCancellation()
        let key = Key(profile: profile, path: path, limit: 0)
        if let (_, task) = lists[key], !task.isCancelled { return try await waiting(task) }
        let id = UUID()
        let task = Task { try await base.listDirectory(profile: profile, path: path) }
        lists[key] = (id, task)
        defer { if lists[key]?.0 == id { lists[key] = nil } }
        return try await waiting(task)
    }
    /// Whoever joins a listing already under way gets only its result.
    public func listDirectory(profile: ConnectionProfile, path: String,
                              partial: @escaping @Sendable (DirectorySnapshot) -> Void) async throws -> DirectorySnapshot {
        try Task.checkCancellation()
        let key = Key(profile: profile, path: path, limit: 0)
        if let (_, task) = lists[key], !task.isCancelled { return try await waiting(task) }
        guard let progressive = base as? any ProgressiveFolderListing else { return try await listDirectory(profile: profile, path: path) }
        let id = UUID()
        let task = Task { try await progressive.listDirectory(profile: profile, path: path, partial: partial) }
        lists[key] = (id, task)
        defer { if lists[key]?.0 == id { lists[key] = nil } }
        return try await waiting(task)
    }
    public func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data {
        try Task.checkCancellation()
        let key = Key(profile: profile, path: path, limit: limit)
        if let (_, task) = reads[key], !task.isCancelled { return try await waiting(task) }
        let id = UUID()
        let task = Task { try await base.readFile(profile: profile, path: path, limit: limit) }
        reads[key] = (id, task)
        defer { if reads[key]?.0 == id { reads[key] = nil } }
        return try await waiting(task)
    }
    public func readFileIfChanged(profile: ConnectionProfile, path: String, allowedRoot: String?, limit: Int, since: RemoteFileVersion?) async throws -> RemoteFileRead {
        try Task.checkCancellation()
        let key = VersionedKey(read: Key(profile: profile, path: path, limit: limit), allowedRoot: allowedRoot, since: since)
        if let (_, task) = versionedReads[key], !task.isCancelled { return try await waiting(task) }
        let id = UUID()
        let task = Task { try await base.readFileIfChanged(profile: profile, path: path, allowedRoot: allowedRoot, limit: limit, since: since) }
        versionedReads[key] = (id, task)
        defer { if versionedReads[key]?.0 == id { versionedReads[key] = nil } }
        return try await waiting(task)
    }
    private func waiting<T: Sendable>(_ task: Task<T, Error>) async throws -> T {
        try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            // A transport can finish successfully while its cancellation is draining.
            // Disconnect retires the shared task even when its callers remain alive.
            guard !task.isCancelled else { throw CancellationError() }
            return result
        } onCancel: { task.cancel() }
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
        for (key, value) in lists where key.profile.id == connectionID { value.1.cancel(); lists[key] = nil }
        for (key, value) in reads where key.profile.id == connectionID { value.1.cancel(); reads[key] = nil }
        for (key, value) in versionedReads where key.read.profile.id == connectionID { value.1.cancel(); versionedReads[key] = nil }
        await closer.closeSession(of: connectionID)
    }
    private func cancelCoalesced() {
        lists.values.forEach { $0.1.cancel() }; reads.values.forEach { $0.1.cancel() }
        versionedReads.values.forEach { $0.1.cancel() }
        lists.removeAll(); reads.removeAll(); versionedReads.removeAll()
    }
    // Snapshot downloads, like original exports, never join foreground coalesced reads.
    public func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                                     limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await base.downloadSnapshotFile(profile: profile, path: path, canonicalRoot: canonicalRoot,
                                            destination: destination, limit: limit, progress: progress)
    }
}
