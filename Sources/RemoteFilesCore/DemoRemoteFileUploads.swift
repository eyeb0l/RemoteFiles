import Foundation

/// What has been done to Demo's sample server: kept in memory for this run of the app, so an upload, a
/// copy, an edit, a move or a deletion tried in Demo shows in its folder, and nothing is written anywhere.
actor DemoUploads {
    static let shared = DemoUploads()
    /// Bytes kept for one uploaded file. A larger one is listed with its size and opens as too large.
    static let keptBytes = 8 * 1024 * 1024
    private var files: [RemotePathKey: (entry: RemoteEntry, bytes: Data?)] = [:]
    /// Modes of sample and uploaded entries. Keep these separate so chmod never replaces file bytes.
    private var modes: [RemotePathKey: UInt32] = [:]
    func setMode(_ mode: UInt32, at path: String) { modes[RemotePathKey(path)] = mode }
    private func withMode(_ entry: RemoteEntry) -> RemoteEntry {
        var entry = entry
        entry.permissions = modes[RemotePathKey(entry.path)] ?? entry.permissions
            ?? (entry.kind == .directory ? 0o755 : entry.kind == .symlink ? 0o777 : 0o644)
        return entry
    }
    /// Names taken away, by deleting them or moving them elsewhere.
    private var removed: Set<RemotePathKey> = []
    /// Folders given a new place or name, and the sample folder each still shows.
    private var folders: [RemotePathKey: String] = [:]

    /// Puts the sample server back as it started. For tests, which share this one server.
    func reset() { files = [:]; removed = []; folders = [:]; modes = [:] }

    func store(_ entry: RemoteEntry, bytes: Data?) {
        let key = RemotePathKey(entry.path)
        files[key] = (entry, bytes); removed.remove(key)
    }
    func snapshot(at path: String) -> (entry: RemoteEntry, bytes: Data?)? { files[RemotePathKey(path)] }
    func entry(at path: String) -> RemoteEntry? { files[RemotePathKey(path)]?.entry }
    /// Nil when nothing was uploaded there; `.some(nil)` when it was, and was too large to keep.
    func bytes(at path: String) -> Data?? { files[RemotePathKey(path)].map(\.bytes) }
    /// The sample folder with what was uploaded into it, an upload taking the place of a sample of its name,
    /// and without what was deleted or moved out of it.
    func merged(into snapshot: DirectorySnapshot) -> DirectorySnapshot {
        let here: (String) -> Bool = { RemotePath.parent(of: $0).utf8.elementsEqual(snapshot.path.utf8) }
        let added = files.values.map(\.entry).filter { here($0.path) }
            + folders.keys.filter { here($0.path) }.map { RemoteEntry(name: RemotePath.name(of: $0.path), path: $0.path, kind: .directory) }
        guard !added.isEmpty || !removed.isEmpty else {
            return DirectorySnapshot(path: snapshot.path, entries: snapshot.entries.map(withMode))
        }
        let replaced = Set(added.map { RemotePathKey($0.path) }).union(removed)
        return DirectorySnapshot(path: snapshot.path, entries: (snapshot.entries.filter { !replaced.contains(RemotePathKey($0.path)) } + added).map(withMode))
    }

    /// Whether this path, or a folder it is in, was deleted or moved away.
    func isRemoved(_ path: String) -> Bool {
        var path = path
        while true {
            let key = RemotePathKey(path)
            if folders[key] != nil || files[key] != nil { return false }
            if removed.contains(key) { return true }
            guard path != "/" else { return false }
            path = RemotePath.parent(of: path)
        }
    }
    /// The sample path whose contents `path` shows: itself, unless it is or lies in a folder that was moved.
    func sample(for path: String) -> String {
        var folder = path, below: [Substring] = []
        while folder != "/" {
            if let original = folders[RemotePathKey(folder)] { return below.reversed().reduce(original) { RemotePath.appending(String($1), to: $0) } }
            below.append(Substring(RemotePath.name(of: folder)))
            folder = RemotePath.parent(of: folder)
        }
        return path
    }
    func createFile(_ entry: RemoteEntry, bytes: Data) throws {
        let key = RemotePathKey(entry.path)
        guard folders[key] == nil, files[key] == nil else { throw RemoteSaveError.changed(nil) }
        store(entry, bytes: bytes)
    }
    func createFolder(_ path: String) throws {
        let key = RemotePathKey(path)
        guard folders[key] == nil, files[key] == nil else { throw RemoteMoveError.refused }
        folders[key] = "/Projects/Empty"
        removed.remove(key)
    }

    func remove(_ path: String) {
        let prefix = RemotePath.childPrefix(of: path).utf8
        let inside: (RemotePathKey) -> Bool = { $0.path.utf8.elementsEqual(path.utf8) || $0.path.utf8.starts(with: prefix) }
        for key in modes.keys where inside(key) { modes[key] = nil }
        for key in files.keys where inside(key) { files[key] = nil }
        for key in folders.keys where inside(key) { folders[key] = nil }
        removed = removed.filter { !inside($0) }
        removed.insert(RemotePathKey(path))
    }
    /// Gives a folder a new path. What was uploaded, deleted or moved inside it goes with it.
    func moveFolder(_ source: String, to destination: String) {
        let original = sample(for: source)
        let prefix = RemotePath.childPrefix(of: source), target = RemotePath.childPrefix(of: destination)
        let rebased: (String) -> String? = { $0.utf8.starts(with: prefix.utf8) ? target + String($0.utf8.dropFirst(prefix.utf8.count))! : nil }
        let kept = files.compactMap { key, value in rebased(key.path).map { (key, $0, value) } }
        let gone = removed.compactMap { key in rebased(key.path).map { (key, $0) } }
        let nested = folders.compactMap { key, value in rebased(key.path).map { (key, $0, value) } }
        let permissions = modes.compactMap { key, value in
            (key == RemotePathKey(source) ? destination : rebased(key.path)).map { ($0, value) }
        }
        remove(source)
        for (path, mode) in permissions { setMode(mode, at: path) }
        for (_, path, value) in kept {
            let entry = RemoteEntry(name: value.entry.name, path: path, kind: value.entry.kind, size: value.entry.size, modifiedAt: value.entry.modifiedAt, permissions: value.entry.permissions)
            files[RemotePathKey(path)] = (entry, value.bytes)
        }
        for (_, path) in gone { removed.insert(RemotePathKey(path)) }
        for (_, path, value) in nested { folders[RemotePathKey(path)] = value }
        folders[RemotePathKey(destination)] = original
        removed.remove(RemotePathKey(destination))
    }
}

extension DemoRemoteFileService: RemoteFileUploading, RemoteFileStreaming {
    public func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                           started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        guard UploadRequest.isValidName(request.name) else { throw RemoteUploadError.invalidName }
        let version = try await source.describe()
        guard version.size <= request.limit else { throw RemoteUploadError.tooLarge(request.limit) }
        let folder = try await listDirectory(profile: profile, path: request.directory)
        guard folder.path == request.directory else { throw RemoteUploadError.destinationMoved }
        let taken = Dictionary(folder.entries.map { ($0.name, $0.effectiveKind) }, uniquingKeysWith: { first, _ in first })
        var name = request.name
        switch request.conflict {
        case .fail: if taken[name] != nil { throw RemoteUploadError.destinationExists(name) }
        case .keepBoth:
            guard let free = UploadRequest.numberedNames(for: name).first(where: { taken[$0] == nil }) else { throw RemoteUploadError.noFreeName(name) }
            name = free
        case .replace: if taken[name] == .directory { throw RemoteUploadError.destinationIsFolder(name) }
        }
        await started(version, 0)
        await progress(.init(totalBytes: version.size))
        let received = DemoReceivedBytes()
        let pause = min(delayNanoseconds, 60_000_000)
        try await source.send(from: 0, expecting: version) { chunk in
            try Task.checkCancellation()
            if pause > 0 { try await Task.sleep(nanoseconds: pause) }
            await progress(.init(receivedBytes: received.append(chunk), totalBytes: version.size))
        }
        try Task.checkCancellation()
        guard received.count == version.size else { throw RemoteUploadError.sourceChanged }
        let entry = RemoteEntry(name: name, path: RemotePath.appending(name, to: request.directory), kind: .file,
                                size: version.size, modifiedAt: version.modifiedAt ?? .now)
        await DemoUploads.shared.store(entry, bytes: received.kept)
        await progress(.init(receivedBytes: version.size, totalBytes: version.size, isComplete: true))
        return entry
    }

    /// Demo writes nothing until an upload is whole, so there is never a partial copy to remove.
    public func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {}

    private func sampleBytes(profile: ConnectionProfile, path: String, canonicalRoot: String) async throws -> Data {
        guard RemoteResourcePath.contains(path, in: canonicalRoot),
              !(path.hasSuffix("/Latest report") || path.hasSuffix("/Current reports")) else { throw RemoteDocumentLinkError.outsideConnection }
        return try await readFile(profile: profile, path: path, limit: DemoUploads.keptBytes)
    }
    public func transferVersion(profile: ConnectionProfile, path: String, canonicalRoot: String) async throws -> TransferSourceVersion {
        let bytes = try await sampleBytes(profile: profile, path: path, canonicalRoot: canonicalRoot)
        return TransferSourceVersion(size: UInt64(bytes.count), modifiedAt: Date(timeIntervalSince1970: 1_790_035_200))
    }
    public func readFileRange(profile: ConnectionProfile, path: String, canonicalRoot: String, offset: UInt64, count: Int) async throws -> Data {
        let bytes = try await sampleBytes(profile: profile, path: path, canonicalRoot: canonicalRoot)
        guard offset + UInt64(count) <= UInt64(bytes.count) else { throw RemoteUploadError.sourceChanged }
        return bytes.subdata(in: Int(offset)..<Int(offset) + count)
    }
    public func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                           expecting version: TransferSourceVersion,
                           consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        let bytes = try await sampleBytes(profile: profile, path: path, canonicalRoot: canonicalRoot)
        guard UInt64(bytes.count) == version.size, offset <= version.size else { throw RemoteUploadError.sourceChanged }
        let chunk = max(1, (bytes.count + 3) / 4)
        for start in stride(from: Int(offset), to: bytes.count, by: chunk) {
            try Task.checkCancellation()
            try await consume(bytes.subdata(in: start..<min(bytes.count, start + chunk)))
        }
    }
}

private final class DemoReceivedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data? = Data()
    private var total: UInt64 = 0
    var count: UInt64 { lock.withLock { total } }
    var kept: Data? { lock.withLock { bytes } }
    /// Returns the bytes received so far.
    func append(_ chunk: Data) -> UInt64 {
        lock.withLock {
            total += UInt64(chunk.count)
            if total > UInt64(DemoUploads.keptBytes) { bytes = nil } else { bytes?.append(chunk) }
            return total
        }
    }
}
