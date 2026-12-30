import Foundation
import Crypto
import ImageIO

public struct RemoteDocumentLocation: Hashable, Sendable {
    public let profile: ConnectionProfile
    public let path: String
    public let canonicalRoot: String?
    /// Automatic Markdown resources are confined to the document's directory tree.
    public var resourceRoot: String { RemotePath.parent(of: path) }
    public init(profile: ConnectionProfile, path: String, canonicalRoot: String? = nil) {
        self.profile = profile; self.path = path; self.canonicalRoot = canonicalRoot
    }
}

public enum RemoteResourcePath {
    public static func resolve(_ reference: String, relativeTo document: RemoteDocumentLocation) throws -> String {
        let decoded = try decodedPath(reference, in: document)
        var relative = decoded
        if RemotePath.isAbsolute(decoded) {
            guard contains(decoded, in: document.resourceRoot) else { throw RemoteResourceError.outsideDocument }
            let root = document.resourceRoot
            relative = String(Substring(decoded.utf8.dropFirst(root.utf8.elementsEqual("/".utf8) ? 1 : root.utf8.count + 1)))
        }
        let parts = try normalizedParts(relative, startingAt: [])
        guard !parts.isEmpty else { throw RemoteResourceError.outsideDocument }
        return RemotePath.appending(parts.joined(separator: "/"), to: document.resourceRoot)
    }

    /// Metadata lookup only, after an explicit Open file action. The returned path
    /// does not grant permission to download outside the document's directory tree.
    public static func pathForExistenceCheck(_ reference: String, relativeTo document: RemoteDocumentLocation) throws -> String {
        let decoded = try decodedPath(reference, in: document)
        let base = RemotePath.isAbsolute(decoded) ? [] : RemotePath.components(of: document.resourceRoot).map(String.init)
        let parts = try normalizedParts(decoded, startingAt: base)
        guard !parts.isEmpty else { throw RemoteResourceError.outsideDocument }
        return "/" + parts.joined(separator: "/")
    }

    private static func decodedPath(_ reference: String, in document: RemoteDocumentLocation) throws -> String {
        guard let components = URLComponents(string: reference), components.scheme == nil,
              components.host == nil, components.query == nil, components.fragment == nil,
              !RemotePath.startsWithDoubledSeparator(reference), reference.utf8.first != 0x5C,
              let decoded = components.percentEncodedPath.removingPercentEncoding,
              !decoded.isEmpty, !RemotePath.startsWithDoubledSeparator(decoded), !RemotePath.hasBackslash(decoded),
              !RemotePath.hasControlCharacter(decoded),
              RemotePath.isAbsolute(document.path) else { throw RemoteResourceError.outsideDocument }
        return decoded
    }

    private static func normalizedParts(_ path: String, startingAt base: [String]) throws -> [String] {
        var parts = base
        // By bytes, so no ".." hides beside a combining mark and goes to the server unresolved.
        for part in RemotePath.components(of: path) {
            if RemotePath.isCurrentName(part) { continue }
            if RemotePath.isParentName(part) {
                guard !parts.isEmpty else { throw RemoteResourceError.outsideDocument }
                parts.removeLast()
            } else { parts.append(String(part)) }
        }
        return parts
    }
    public static func contains(_ path: String, in root: String) -> Bool {
        // SFTP paths are UTF-8 byte names; String equality folds Unicode normalization.
        let pathBytes = Array(path.utf8), rootBytes = Array(root.utf8)
        return pathBytes == rootBytes || pathBytes.starts(with: root == "/" ? rootBytes : rootBytes + [47])
    }
}

public enum RemoteResourceError: LocalizedError, Sendable {
    case outsideDocument, notImage, imageTooLarge, insecureCache
    case missingFile(String), changed
    public var errorDescription: String? {
        switch self {
        case .outsideDocument: return "This image link points outside the document’s folder. Open its folder directly to access it."
        case .notImage: return "This file is not a supported image, or its image data is damaged."
        case .imageTooLarge: return "This image has too many pixels to preview. Save the original to open it in another app."
        case .insecureCache: return "The protected image cache is unavailable."
        case .missingFile(let path): return "File not found at:\n\(path)\n\nIt may have been moved or deleted."
        case .changed: return "The file changed on the server while it was being downloaded. Try again to get the current version."
        }
    }
}

/// Resource resolution has no Markdown or image-decoder dependency.
public protocol RemoteResourceResolving: Sendable {
    func localFile(for reference: String, in document: RemoteDocumentLocation) async throws -> URL
    func localFileForOpening(for reference: String, in document: RemoteDocumentLocation) async throws -> URL
    func invalidate(_ reference: String, in document: RemoteDocumentLocation) async
}
public extension RemoteResourceResolving {
    func localFileForOpening(for reference: String, in document: RemoteDocumentLocation) async throws -> URL {
        try await localFile(for: reference, in: document)
    }
    func invalidate(_ reference: String, in document: RemoteDocumentLocation) async {}
}

/// A preview may use fresh protected bytes during an ordinary network failure, but that
/// does not verify the connection. Callers must keep the failure visible.
public struct RemoteResourcePreview: Sendable {
    public let file: URL
    public let connectionFailure: RemoteFileError?
}

/// A media file that can be read while it is still being downloaded. There is one download, into one protected
/// file, made in the order its player asks for: bytes a reader is waiting for come first, then those after
/// them, then whatever was passed over. No byte is fetched twice, and the file is the one the cache then keeps.
/// The open descriptor keeps the bytes readable once that file has been moved, replaced or evicted.
public final class ArrivingMedia: @unchecked Sendable {
    public let size: Int
    private struct Reader { let offset: Int; let arrival: CheckedContinuation<Void, Error> }
    private let file: FileHandle
    private let lock = NSLock()
    private var unrequested: RangeSet<Int>
    private var arrived = RangeSet<Int>()
    private var position = 0
    private var requested = 0
    private var readers: [UUID: Reader] = [:]
    private var failure: Error?
    private var finished = false

    init(file: URL, size: Int) throws {
        self.file = try FileHandle(forUpdating: file)
        self.size = size
        unrequested = RangeSet(0..<max(0, size))
    }
    /// Whether every byte is here and the file was still the same one at the end.
    public var isComplete: Bool { lock.withLock { finished } }
    /// The download ended without the whole file. What had arrived can still be read.
    public var hasFailed: Bool { lock.withLock { failure != nil } }
    /// Requests made of the server so far.
    var requestCount: Int { lock.withLock { requested } }
    var readerCount: Int { lock.withLock { readers.count } }

    /// The bytes from `offset`, `count` at most, as soon as any are here. Throws what ended the download if
    /// it ended without them.
    public func read(at offset: Int, upTo count: Int) async throws -> Data {
        guard offset >= 0, offset < size, count > 0 else { return Data() }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (arrival: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if Task.isCancelled { arrival.resume(throwing: CancellationError()) }
                    else if arrived.contains(offset) { arrival.resume() }
                    else if let failure { arrival.resume(throwing: failure) }
                    else { readers[id] = Reader(offset: offset, arrival: arrival) }
                }
            }
        } onCancel: { lock.withLock { readers.removeValue(forKey: id) }?.arrival.resume(throwing: CancellationError()) }
        let end = lock.withLock { arrived.ranges.first { $0.contains(offset) }?.upperBound ?? offset }
        var bytes = Data(count: min(count, end - offset))
        let read = bytes.withUnsafeMutableBytes { pread(file.fileDescriptor, $0.baseAddress, $0.count, off_t(offset)) }
        guard read > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(read < 0 ? errno : EIO)) }
        return bytes.prefix(read)
    }

    /// What to ask the server for next, or nil once everything has been asked for. Of several readers, the one
    /// with least already asked for ahead of it goes first, so a jump is answered before reading ahead goes on.
    func nextRequest(upTo amount: Int) -> Range<Int>? {
        lock.withLock {
            func first(from offset: Int) -> Range<Int>? {
                unrequested.ranges.first { $0.upperBound > offset }.map { max($0.lowerBound, offset)..<$0.upperBound }
            }
            let wanted = readers.values
                .compactMap { reader in first(from: reader.offset).map { (range: $0, ahead: $0.lowerBound - reader.offset) } }
                .min { $0.ahead < $1.ahead }
            guard let range = wanted?.range ?? first(from: position) ?? unrequested.ranges.first else { return nil }
            let next = range.lowerBound..<min(range.upperBound, range.lowerBound + max(1, amount))
            unrequested.remove(contentsOf: next)
            position = next.upperBound; requested += 1
            return next
        }
    }

    /// Keeps a reply to `request`. What a short one left out is asked for again.
    func store(_ bytes: Data, for request: Range<Int>) throws {
        guard !bytes.isEmpty else { throw RemoteResourceError.changed } // The file now ends before the size it opened with.
        guard bytes.count <= request.count else { throw RemoteFileError.tooLarge(size) }
        try bytes.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let count = pwrite(file.fileDescriptor, buffer.baseAddress! + written, buffer.count - written, off_t(request.lowerBound + written))
                guard count > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(count < 0 ? errno : EIO)) }
                written += count
            }
        }
        let end = request.lowerBound + bytes.count
        let ready = lock.withLock {
            arrived.insert(contentsOf: request.lowerBound..<end)
            if end < request.upperBound { unrequested.insert(contentsOf: end..<request.upperBound); position = end }
            let ready = readers.filter { arrived.contains($0.value.offset) }
            for id in ready.keys { readers[id] = nil }
            return ready.values.map(\.arrival)
        }
        for arrival in ready { arrival.resume() }
    }

    /// Ends the download: whoever still waits is told `error`, or that it was cancelled.
    func finish(_ error: Error?) {
        let waiting = lock.withLock {
            if let error { failure = error } else { finished = true }
            defer { readers.removeAll() }
            return readers.values.map(\.arrival)
        }
        for arrival in waiting { arrival.resume(throwing: error ?? CancellationError()) }
    }
}

/// Given a file as soon as its server, path, kind and size have been checked, and before any of its bytes arrive.
public typealias MediaArrivalHandler = @Sendable (ArrivingMedia) async -> Void

/// A transport that can download a file in the order it is being played.
protocol ArrivingMediaDownloading: Sendable {
    /// Makes every check `attestedDownloadFile` does (or, with `canonicalPaths`, `attestedDownloadSnapshotFile`)
    /// before `opened`, and fails if the file changes before its last byte. Returns nil, having read nothing,
    /// if the server doesn't say how large the file is.
    func downloadArrivingMedia(profile: ConnectionProfile, path: String, allowedRoot: String, canonicalPaths: Bool, destination: URL, limit: Int,
                               opened: @escaping MediaArrivalHandler, progress: @escaping DownloadProgressHandler) async throws -> AttestedDownload?
}
extension SFTPRemoteFileService: ArrivingMediaDownloading {}

/// Counts the clearings of each cache folder in this process. Holding the lock while a file is
/// moved into the cache, or while the folder is emptied, puts every transfer wholly before a
/// clearing, which then removes its file, or wholly after, where it sees the new count.
private final class CacheClearings: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func count(for directory: URL) -> Int { holding(directory) { $0 } }
    func holding<T>(_ directory: URL, _ body: (Int) throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body(counts[LocalStoreKey.path(of: directory), default: 0])
    }
    func clear(_ directory: URL, _ body: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        counts[LocalStoreKey.path(of: directory), default: 0] += 1
        body()
    }
}

/// Disk bytes only: 256 MiB LRU, 24-hour retention, 5-minute freshness, 128 MiB per file.
/// After the freshness window, a copy whose remote size and modification time still match is
/// revalidated with one metadata request instead of being transferred again.
/// At most two streaming transfers; others wait in arrival order. A flight owns multiple cancellable consumers; the last
/// consumer leaving cancels that flight. The transport owns its SFTP operation channel.
public actor RemoteResourceResolver: RemoteResourceResolving {
    /// All resolver instances in this process share the cache. Prefixing active
    /// partials prevents one window's first-use sweep from deleting another
    /// window's in-flight transfer while still identifying prior-process debris.
    static let partialProcessPrefix = UUID().uuidString + "-"
    /// Shared by every resolver for the same reason: a clearing in one window has to be seen by
    /// a transfer in another.
    private static let clearings = CacheClearings()
    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<URL, Error>]
        var observers: [UUID: DownloadProgressHandler]
        /// Readers that can begin before the end, and what they are given once it has been opened.
        var arrivals: [UUID: MediaArrivalHandler] = [:]
        var media: ArrivingMedia?
    }
    private let service: any RemoteFileService
    /// The same transport, when it can say which host keys its bytes came through. See `storedFile`.
    private let attesting: (any HostKeyAttesting)?
    private let arriving: (any ArrivingMediaDownloading)?
    private let directory: URL
    private let diskLimit: Int
    private let fileLimit: Int
    private let freshness: TimeInterval
    private var flights: [String: Flight] = [:]
    // A refresh separates new consumers from an older transfer without cancelling it.
    private var generations: [String: UUID] = [:]
    private var transfers = 0
    private var cleanedAbandonedPartials = false
    // Fetches waiting for a transfer slot, oldest first. A released slot passes straight to the next one.
    private var slotWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    public init(service: any RemoteFileService, directory: URL, diskLimit: Int = 256 * 1024 * 1024,
                fileLimit: Int = 128 * 1024 * 1024, freshness: TimeInterval = 300) {
        self.service = service; self.directory = directory; self.diskLimit = diskLimit
        self.fileLimit = fileLimit; self.freshness = freshness
        // The app's connections reach the transport through a coalescing wrapper.
        attesting = (service as? any HostKeyAttesting) ?? ((service as? CoalescingFileService)?.base as? any HostKeyAttesting)
        arriving = (service as? any ArrivingMediaDownloading) ?? ((service as? CoalescingFileService)?.base as? any ArrivingMediaDownloading)
    }
    /// Whether kept copies are bound to the host keys they came through. Only a transport with no
    /// trusted keys, as in Demo and tests, leaves them unbound.
    var bindsCopiesToHostKeys: Bool { attesting != nil }
    public func localFile(for reference: String, in document: RemoteDocumentLocation) async throws -> URL {
        try await localFile(for: reference, in: document, progress: { _ in })
    }
    public func localFile(for reference: String, in document: RemoteDocumentLocation, progress: @escaping DownloadProgressHandler) async throws -> URL {
        try await localFile(for: reference, in: document, preview: nil, progress: progress)
    }
    private func localFile(for reference: String, in document: RemoteDocumentLocation, preview: RemoteEntry?,
                           arriving arrival: MediaArrivalHandler? = nil,
                           progress: @escaping DownloadProgressHandler) async throws -> URL {
        try Task.checkCancellation()
        let path = try RemoteResourcePath.resolve(reference, relativeTo: document)
        // A document's image reference can't pull a file that may hold a private key into this
        // cache on disk, even one that happens to be an image. Certificate previews read their
        // bytes without it, and `mayKeep` covers the files that can only be told by their content.
        guard !DocumentPolicy.kind(filename: RemotePath.name(of: path)).isCertificateFile else { throw RemoteResourceError.notImage }
        let key = try cacheKey(path: path, document: document)
        // Asked for each reader: a reader for whom another key is trusted neither finds this
        // reader's copy nor shares its transfer, which may return one.
        let binding = await lookupBinding(for: document.profile)
        try Task.checkCancellation()
        // A live preview check outranks the freshness window. Use the same trusted binding
        // for this comparison and the fetch, even if trust changes while resolving the key.
        if let preview, let binding {
            try prepareCacheDirectory()
            let target = storedFile(key: key, binding: binding)
            if let mode = try Self.fileMode(at: target), mode & S_IFMT == S_IFREG,
               Self.storedVersion(at: target) != RemoteFileVersion(size: preview.size, modifiedAt: preview.modifiedAt) {
                _ = invalidateResources([reference], in: document)
            }
        }
        let generation = generations[key]
        let flightKey = key + ":" + (binding ?? "untrusted") + ":" + (generation?.uuidString ?? "initial")
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                if flights[flightKey] != nil {
                    flights[flightKey]!.waiters[waiter] = continuation
                    flights[flightKey]!.observers[waiter] = progress
                    flights[flightKey]!.arrivals[waiter] = arrival
                    if let arrival, let media = flights[flightKey]!.media { Task { await arrival(media) } }
                    return
                }
                let id = UUID()
                let task = Task {
                    let result: Result<URL, Error>
                    do { result = .success(try await self.fetch(key: key, binding: binding, flightKey: flightKey, generation: generation, id: id, path: path, document: document,
                                                                              arriving: arrival != nil)) }
                    catch { result = .failure(error) }
                    self.finish(key: flightKey, id: id, result: result)
                }
                flights[flightKey] = Flight(id: id, task: task, waiters: [waiter: continuation], observers: [waiter: progress],
                                            arrivals: arrival.map { [waiter: $0] } ?? [:])
            }
        } onCancel: { Task { await self.cancel(key: flightKey, waiter: waiter) } }
    }
    public func localFileForOpening(for reference: String, in document: RemoteDocumentLocation) async throws -> URL {
        try Task.checkCancellation()
        let path = try RemoteResourcePath.pathForExistenceCheck(reference, relativeTo: document)
        do {
            _ = try await service.resolveEntry(profile: document.profile, path: path)
        } catch RemoteFileError.notFound {
            throw RemoteResourceError.missingFile(path)
        }
        try Task.checkCancellation()
        // Existence is checked even for stale absolute links. Bytes still use the
        // original boundary and canonical server check; this is not a bypass.
        return try await localFile(for: reference, in: document)
    }
    /// Standalone media checks the live path before exposing cached bytes. Only explicit
    /// connectivity failures permit a fresh-cache fallback; trust, identity, authentication,
    /// permissions and unknown failures propagate. A prior security failure disables fallback
    /// until the caller observes a successful live check.
    ///
    /// With `arriving`, a file that has to be downloaded is offered for playing as soon as it is open. The call
    /// still returns only once the whole file is here, or throws whatever ended it.
    public func localFileForPreview(for reference: String, in document: RemoteDocumentLocation,
                                    allowCachedFallback: Bool = true,
                                    arriving: MediaArrivalHandler? = nil,
                                    progress: @escaping DownloadProgressHandler = { _ in }) async throws -> RemoteResourcePreview {
        try Task.checkCancellation()
        let path = try RemoteResourcePath.resolve(reference, relativeTo: document)
        let current: RemoteEntry
        do {
            current = try await service.resolveEntry(profile: document.profile, path: path)
        } catch RemoteFileError.notFound {
            throw RemoteResourceError.missingFile(path)
        } catch {
            try Task.checkCancellation()
            if allowCachedFallback, document.canonicalRoot == nil,
               let failure = SFTPRemoteFileService.transportFailure(error),
               let file = try await freshCachedFile(for: reference, in: document) {
                let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.uint64Value ?? 0
                await progress(.init(receivedBytes: size, totalBytes: size, isComplete: true))
                try Task.checkCancellation()
                return RemoteResourcePreview(file: file, connectionFailure: failure)
            }
            throw error
        }
        try Task.checkCancellation()
        guard current.kind == .file else { throw RemoteFileError.unsupportedFile }
        // A changed symlink must go through the transport's canonical boundary check,
        // even if the previously downloaded bytes are still fresh.
        if !RemoteResourcePath.contains(current.path, in: document.resourceRoot) {
            _ = invalidateResources([reference], in: document)
        }
        let file = try await localFile(for: reference, in: document, preview: current, arriving: arriving, progress: progress)
        return RemoteResourcePreview(file: file, connectionFailure: nil)
    }

    /// With no connection, so only the trust store says which copy may be used.
    private func freshCachedFile(for reference: String, in document: RemoteDocumentLocation) async throws -> URL? {
        let path = try RemoteResourcePath.resolve(reference, relativeTo: document)
        let key = try cacheKey(path: path, document: document)
        guard let binding = await lookupBinding(for: document.profile) else { return nil }
        try prepareCacheDirectory()
        let file = storedFile(key: key, binding: binding)
        guard let attributes = try validateCachedFile(at: file),
              let modified = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < freshness,
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size <= fileLimit, size <= diskLimit else { return nil }
        // A fallback is an access, not a revalidation: never extend its freshness.
        try? FileManager.default.setAttributes([.creationDate: Date()], ofItemAtPath: file.path)
        return file
    }

    /// Keys on what determines the bytes: the account that read them and the remote location.
    /// Renaming a connection or editing its starting folder keeps its cached resources, while a
    /// different endpoint, account, identity or jump route never shares them. JSON keeps fields unambiguous.
    /// The file a copy is kept in is named for this key and for the host keys it came through: see `storedFile`.
    private func cacheKey(path: String, document: RemoteDocumentLocation) throws -> String {
        let profile = document.profile
        let endpoint = HostEndpoint(host: profile.host, port: profile.port)
        var fields = [endpoint.host, String(endpoint.port), profile.username, profile.identityID.uuidString,
                      document.resourceRoot, path]
        if let root = document.canonicalRoot { fields += ["canonical-search-root", root] }
        // A private hostname can identify different filesystems through different bastions.
        // Keep direct keys unchanged, but never reuse their bytes for a tunneled route.
        if let hop = profile.jumpHost {
            let jump = HostEndpoint(host: hop.host, port: hop.port)
            fields += ["jump-host", jump.host, String(jump.port), hop.username, hop.identityID.uuidString]
        }
        return SHA256.hash(data: try JSONEncoder().encode(fields)).hex
    }
    /// Stands for the host keys of a transport that cannot name them. Only such a transport, which
    /// has no trust store, writes or reads it, so its copies never meet one that can.
    private static let unattested = "unattested"
    /// Names the host keys bytes came through. The same server keeps the same name whatever the
    /// connection is called, and a different key, at either end of a route, never shares it.
    private static func binding(for keys: ServerHostKeys) -> String {
        let fields = [keys.destination.publicKey, keys.jumpHost?.publicKey ?? ""]
        return SHA256.hash(data: (try? JSONEncoder().encode(fields)) ?? Data()).hex
    }
    /// The copy a reader may be given is the one that came through the keys trusted for it now, or
    /// none while a key is not trusted. Asked of the trust store each time, never kept: trust can be
    /// reset and another key accepted while a transfer is under way, in this window or another.
    private func lookupBinding(for profile: ConnectionProfile) async -> String? {
        guard let attesting else { return Self.unattested }
        return await attesting.trustedHostKeys(for: profile).map(Self.binding(for:))
    }
    /// A copy is kept under the keys its own connection verified, not those trusted when it
    /// arrives: a window still connected after another reset trust gets the old server's bytes, and
    /// they must not become the copy of the key accepted since. Names from before host keys were
    /// part of them (`<key>.resource`) are never looked up, and go with age or a refresh.
    private func storedFile(key: String, binding: String) -> URL {
        directory.appendingPathComponent(key + "." + binding).appendingPathExtension("resource")
    }
    public func invalidate(_ reference: String, in document: RemoteDocumentLocation) {
        _ = invalidateResources([reference], in: document)
    }
    /// Invalidates only the supplied document references. Supply all references in the
    /// refreshed document, including resources not yet displayed in this process.
    /// Shared resources refresh for future readers, while existing transfers finish
    /// for their consumers and cannot publish stale bytes over a newer generation.
    /// Returned URLs identify decoded-image cache entries to invalidate as well.
    @discardableResult
    public func invalidateResources(_ references: [String], in document: RemoteDocumentLocation) -> [URL] {
        var invalidated = Set<String>()
        for reference in references {
            guard let path = try? RemoteResourcePath.resolve(reference, relativeTo: document),
                  let key = try? cacheKey(path: path, document: document),
                  invalidated.insert(key).inserted else { continue }
            // Generation metadata is needed only while an older flight can publish.
            // Idle resources use their stable on-disk key across resolver launches.
            generations[key] = flights.keys.contains { $0.hasPrefix(key + ":") } ? UUID() : nil
        }
        guard !invalidated.isEmpty else { return [] }
        // The copies kept under every host key, since one from a key not trusted now could be
        // trusted again. A transfer's file kept aside, `<key>-<id>.resource`, stays with its readers.
        var files: [URL] = []
        for child in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where child.pathExtension == "resource" {
            let name = child.lastPathComponent
            guard let dot = name.firstIndex(of: "."), invalidated.contains(String(name[..<dot])) else { continue }
            try? FileManager.default.removeItem(at: child)
            files.append(child)
        }
        return files
    }
    /// Removes everything kept, and this resolver's own transfers. Each window has its own
    /// resolver over the same folder, so a transfer another window is part-way through is left
    /// to finish: its file is told from a previous process's debris by this process's prefix.
    /// That transfer's readers get its file, but under a name no later reader looks up.
    public func clearCache() {
        cancelAll()
        let fm = FileManager.default, directory = directory
        Self.clearings.clear(directory) {
            for child in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            where !(child.pathExtension == "partial" && child.lastPathComponent.hasPrefix(Self.partialProcessPrefix)) {
                try? fm.removeItem(at: child)
            }
        }
        cleanedAbandonedPartials = false
    }
    /// Applies the age and size limits now. They are otherwise applied only when something new
    /// is fetched, so files from a server no longer visited would stay as long as nothing was.
    public func trimCache() { trim(reserving: 0) }
    private func cancel(key: String, waiter: UUID) {
        guard let continuation = flights[key]?.waiters.removeValue(forKey: waiter) else { return }
        flights[key]?.observers.removeValue(forKey: waiter)
        flights[key]?.arrivals.removeValue(forKey: waiter)
        continuation.resume(throwing: CancellationError())
        if flights[key]?.waiters.isEmpty == true {
            flights.removeValue(forKey: key)?.task.cancel()
            removeGenerationIfIdle(for: key)
        }
    }
    private func finish(key: String, id: UUID, result: Result<URL, Error>) {
        guard flights[key]?.id == id, let flight = flights.removeValue(forKey: key) else { return }
        for waiter in flight.waiters.values { waiter.resume(with: result) }
        removeGenerationIfIdle(for: key)
    }
    private func removeGenerationIfIdle(for flightKey: String) {
        guard let key = flightKey.split(separator: ":").first.map(String.init),
              !flights.keys.contains(where: { $0.hasPrefix(key + ":") }) else { return }
        generations.removeValue(forKey: key)
    }
    public func cancelAll() {
        let old = flights; flights.removeAll(); generations.removeAll()
        for flight in old.values {
            flight.task.cancel()
            for waiter in flight.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
    }
    private func report(_ progress: DownloadProgress, key: String, id: UUID) async {
        guard let flight = flights[key], flight.id == id else { return }
        for (waiter, observer) in flight.observers {
            guard flights[key]?.id == id, flights[key]?.observers[waiter] != nil else { continue }
            await observer(progress)
        }
    }
    private func opened(_ media: ArrivingMedia, key: String, id: UUID) async {
        guard flights[key]?.id == id else { return }
        flights[key]?.media = media
        for (waiter, arrival) in flights[key]?.arrivals ?? [:] where flights[key]?.arrivals[waiter] != nil { await arrival(media) }
    }
    private func fetch(key: String, binding: String?, flightKey: String, generation: UUID?, id: UUID, path: String,
                       document: RemoteDocumentLocation, arriving inPlayingOrder: Bool) async throws -> URL {
        let fm = FileManager.default
        let clearing = Self.clearings.count(for: directory)
        try prepareCacheDirectory()
        // With no key trusted there is nothing this reader may be given. The transfer below then
        // fails to connect, or has a key accepted while connecting, which it names.
        let target = binding.map { storedFile(key: key, binding: $0) }
        var targetAttributes = try target.flatMap { try validateCachedFile(at: $0) }
        // An older version could have kept a file that this check now refuses.
        if let target, targetAttributes != nil, !Self.mayKeep(target, path: path) {
            try? fm.removeItem(at: target)
            targetAttributes = nil
        }
        // Saved results recheck their canonical boundary on every opening, even when an
        // ordinary preview or a previous search opening has already cached these bytes.
        if document.canonicalRoot == nil, let target, let attrs = targetAttributes,
           let modified = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < freshness {
            try? fm.setAttributes([.creationDate: Date()], ofItemAtPath: target.path)
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            await report(.init(receivedBytes: size, totalBytes: size, isComplete: true), key: flightKey, id: id)
            try Task.checkCancellation()
            if generations[key] == generation, fm.fileExists(atPath: target.path) { return target }
        } else if document.canonicalRoot == nil, let target, targetAttributes != nil, let cached = Self.storedVersion(at: target),
                  let current = try? await service.resolveEntry(profile: document.profile, path: path),
                  current.kind == .file, RemoteResourcePath.contains(current.path, in: document.resourceRoot),
                  RemoteFileVersion(size: current.size, modifiedAt: current.modifiedAt) == cached {
            // A canonical path outside the non-canonical root simply downloads, which rechecks the boundary.
            try Task.checkCancellation()
            if generations[key] == generation, fm.fileExists(atPath: target.path) {
                try? fm.setAttributes([.modificationDate: Date(), .creationDate: Date()], ofItemAtPath: target.path)
                let size = (try? fm.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.uint64Value ?? 0
                await report(.init(receivedBytes: size, totalBytes: size, isComplete: true), key: flightKey, id: id)
                try Task.checkCancellation()
                return target
            }
        }
        try await acquireTransferSlot()
        defer { releaseTransferSlot() }
        try Task.checkCancellation()
        let temp = directory.appendingPathComponent(Self.partialProcessPrefix + UUID().uuidString + ".partial")
        defer { try? fm.removeItem(at: temp) }
        guard fm.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw RemoteResourceError.insecureCache
        }
        try protectCacheFile(temp)
        let downloaded: RemoteEntry
        // Named by the keys this transfer's own connection verified, or nil if it could not say.
        let arrivedThrough: String?
        let progress: DownloadProgressHandler = { update in await self.report(update, key: flightKey, id: id) }
        do {
            if inPlayingOrder, let arriving, let attested = try await arriving.downloadArrivingMedia(
                profile: document.profile, path: path, allowedRoot: document.canonicalRoot ?? document.resourceRoot,
                canonicalPaths: document.canonicalRoot != nil, destination: temp, limit: fileLimit,
                opened: { media in await self.opened(media, key: flightKey, id: id) }, progress: progress) {
                downloaded = attested.entry
                arrivedThrough = attested.hostKeys.map(Self.binding(for:))
            } else if let attesting {
                let attested: AttestedDownload
                if let root = document.canonicalRoot {
                    attested = try await attesting.attestedDownloadSnapshotFile(profile: document.profile, path: path, canonicalRoot: root,
                                                                                destination: temp, limit: fileLimit, progress: progress)
                } else {
                    attested = try await attesting.attestedDownloadFile(profile: document.profile, path: path, allowedRoot: document.resourceRoot,
                                                                        destination: temp, limit: fileLimit, progress: progress)
                }
                downloaded = attested.entry
                arrivedThrough = attested.hostKeys.map(Self.binding(for:))
            } else {
                if let root = document.canonicalRoot {
                    downloaded = try await service.downloadSnapshotFile(profile: document.profile, path: path, canonicalRoot: root,
                                                                        destination: temp, limit: fileLimit, progress: progress)
                } else {
                    downloaded = try await service.downloadFile(profile: document.profile, path: path, allowedRoot: document.resourceRoot,
                                                                destination: temp, limit: fileLimit, progress: progress)
                }
                arrivedThrough = Self.unattested
            }
        } catch RemoteFileError.notFound {
            throw RemoteResourceError.missingFile(path)
        }
        try Task.checkCancellation()
        let size = (try fm.attributesOfItem(atPath: temp.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= diskLimit else { throw RemoteFileError.tooLarge(diskLimit) }
        // The partial file goes with this function's exit, so nothing reaches the cache.
        guard Self.mayKeep(temp, path: path) else { throw RemoteResourceError.notImage }
        // An invalidated transfer still belongs to its original consumers. Keep its
        // result at a separate URL so it cannot replace the current cached resource.
        let aside = directory.appendingPathComponent(key + "-" + id.uuidString).appendingPathExtension("resource")
        // The same goes for a transfer begun before the cache was cleared, in any window, which
        // a clearing is to remove, and for one whose connection could not name its keys.
        // It is decided before anything is removed, or this would take the copy kept since.
        let isCurrent = generations[key] == generation
        let published = arrivedThrough.map { storedFile(key: key, binding: $0) }
        var destination = Self.clearings.holding(directory) { count in
            let destination = isCurrent && count == clearing ? published ?? aside : aside
            try? fm.removeItem(at: destination)
            return destination
        }
        trim(reserving: size)
        if let version = RemoteFileVersion(size: downloaded.size, modifiedAt: downloaded.modifiedAt) {
            Self.storeVersion(version, at: temp)
        }
        // And again at the move, for a clearing since the lines above.
        try Self.clearings.holding(directory) { count in
            if count != clearing { destination = aside }
            try fm.moveItem(at: temp, to: destination)
        }
        do {
            try protectCacheFile(destination)
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
        return destination
    }

    /// The cache may outlive the process, so its containment and protection are
    /// checked before every hit or transfer. Partial files can only belong to a
    /// previous resolver lifetime when the first operation starts.
    private func prepareCacheDirectory() throws {
        let fm = FileManager.default
        if let mode = try Self.fileMode(at: directory) {
            guard mode & S_IFMT == S_IFDIR else {
                throw RemoteResourceError.insecureCache
            }
        } else {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        guard let directoryMode = try Self.fileMode(at: directory), directoryMode & S_IFMT == S_IFDIR else {
            throw RemoteResourceError.insecureCache
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try fm.protect(directory)
        try directory.excludeFromBackup()

        let protected = try fm.attributesOfItem(atPath: directory.path)
        guard ((protected[.posixPermissions] as? NSNumber)?.intValue ?? -1) & 0o777 == 0o700,
              try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw RemoteResourceError.insecureCache
        }
        try Self.requireProtection(protected)

        if !cleanedAbandonedPartials {
            for child in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                where child.pathExtension == "partial"
                    && !child.lastPathComponent.hasPrefix(Self.partialProcessPrefix) {
                do {
                    try fm.removeItem(at: child)
                } catch let error as NSError
                    where (error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError)
                        || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)) {
                    // Another resolver may have enumerated and removed the same
                    // stale prior-process entry concurrently.
                }
            }
            cleanedAbandonedPartials = true
        }
    }

    /// A Markdown image can point at any file, such as an `id_rsa` beside the document, and this
    /// cache is on disk. Anything not named as media must really be an image in a format the
    /// app displays, like an `.ico`.
    private static func mayKeep(_ file: URL, path: String) -> Bool {
        switch DocumentPolicy.kind(filename: RemotePath.name(of: path)) {
        case .image, .pdf, .video, .audio: return true
        default:
            guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return false }
            return RemoteImageFormat.isAllowed(source)
        }
    }
    /// Returns secure attributes for a reusable regular file. Non-regular cache
    /// entries are discarded without following them and treated as a miss.
    private func validateCachedFile(at url: URL) throws -> [FileAttributeKey: Any]? {
        let fm = FileManager.default
        guard let mode = try Self.fileMode(at: url) else { return nil }
        guard mode & S_IFMT == S_IFREG else {
            try fm.removeItem(at: url)
            return nil
        }
        try protectCacheFile(url)
        return try fm.attributesOfItem(atPath: url.path)
    }

    private func protectCacheFile(_ url: URL) throws {
        let fm = FileManager.default
        guard let initialMode = try Self.fileMode(at: url), initialMode & S_IFMT == S_IFREG else {
            throw RemoteResourceError.insecureCache
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try fm.protect(url)
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard let finalMode = try Self.fileMode(at: url), finalMode & S_IFMT == S_IFREG,
              attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1) & 0o777 == 0o600 else {
            throw RemoteResourceError.insecureCache
        }
        try Self.requireProtection(attributes)
    }

    /// The Simulator may not report a class. A device that doesn't has not protected the file.
    private static func requireProtection(_ attributes: [FileAttributeKey: Any]) throws {
        #if os(iOS)
        let protection = attributes[.protectionKey] as? FileProtectionType
        #if targetEnvironment(simulator)
        if protection == nil { return }
        #endif
        guard protection == .complete else { throw RemoteResourceError.insecureCache }
        #endif
    }

    /// `FileManager` metadata may follow links on some filesystems. `lstat`
    /// keeps cache validation anchored to the directory entry itself.
    private static func fileMode(at url: URL) throws -> mode_t? {
        var metadata = stat()
        let result: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return lstat(path, &metadata)
        }
        if result == 0 { return metadata.st_mode }
        if errno == ENOENT { return nil }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    private func acquireTransferSlot() async throws {
        try Task.checkCancellation()
        if transfers < 2 { transfers += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                slotWaiters.append((id: id, continuation: continuation))
            }
        } onCancel: { Task { await self.cancelTransferWait(id) } }
    }
    /// A cancelled waiter leaves the queue without taking a slot. If a slot reached it first,
    /// the caller's cancellation check releases that slot to the next waiter.
    private func cancelTransferWait(_ id: UUID) {
        guard let index = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        slotWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
    private func releaseTransferSlot() {
        if slotWaiters.isEmpty { transfers -= 1 } else { slotWaiters.removeFirst().continuation.resume() }
    }
    private static let versionAttribute = "dev.iris.RemoteFiles.remote-version"

    /// The remote version travels with the cached file as an extended attribute, so a rename keeps it.
    private static func storeVersion(_ version: RemoteFileVersion, at url: URL) {
        let value = Array("\(version.size) \(version.modifiedAt.timeIntervalSince1970)".utf8)
        _ = url.withUnsafeFileSystemRepresentation { path in
            setxattr(path, versionAttribute, value, value.count, 0, 0)
        }
    }

    private static func storedVersion(at url: URL) -> RemoteFileVersion? {
        var buffer = [UInt8](repeating: 0, count: 64)
        let length = url.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, versionAttribute, &buffer, buffer.count, 0, 0)
        }
        guard length > 0 else { return nil }
        let fields = String(decoding: buffer.prefix(length), as: UTF8.self).split(separator: " ")
        guard fields.count == 2, let size = UInt64(fields[0]), let seconds = Double(fields[1]) else { return nil }
        return RemoteFileVersion(size: size, modifiedAt: Date(timeIntervalSince1970: seconds))
    }

    private func trim(reserving size: Int) {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var entries: [(URL, Int, Date)] = []
        for url in urls {
            guard let a = try? fm.attributesOfItem(atPath: url.path), let modified = a[.modificationDate] as? Date else { continue }
            // Don't unlink a currently streaming file; abandoned partials are cleaned next launch/use.
            if Date().timeIntervalSince(modified) > 86400 { try? fm.removeItem(at: url); continue }
            if url.pathExtension == "resource" { entries.append((url, (a[.size] as? NSNumber)?.intValue ?? 0, a[.creationDate] as? Date ?? modified)) }
        }
        var total = entries.reduce(size) { $0 + $1.1 }
        for entry in entries.sorted(by: { $0.2 < $1.2 }) where total > diskLimit {
            try? fm.removeItem(at: entry.0); total -= entry.1
        }
    }
}
