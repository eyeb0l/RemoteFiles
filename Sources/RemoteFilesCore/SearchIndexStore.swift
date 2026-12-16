import Foundation
import Crypto
import Compression
import Darwin

public struct SearchIndexDocument: Sendable {
    public let entry: RemoteEntry
    public let segments: [SearchTextSegment]
    /// Whether extraction stopped at a text or page limit; nil for indexes saved before this was recorded.
    public let isTruncated: Bool?
    public init(entry: RemoteEntry, segments: [SearchTextSegment], isTruncated: Bool? = nil) {
        self.entry = entry; self.segments = segments; self.isTruncated = isTruncated
    }
}

/// A deliberately saved point-in-time copy, never a claim that remote files are unchanged.
public struct SearchIndexSnapshot: Sendable {
    public let createdAt: Date
    public let documents: [SearchIndexDocument]
    public let includeHidden: Bool
    public let extraction: SearchExtractionOptions
    public let isPartial: Bool
    /// Absent for complete builds and for snapshots predating coverage details.
    public let partialSummary: PartialSummary?

    public struct PartialSummary: Codable, Equatable, Sendable {
        public let stop: RemoteFolderSearch.Stop?
        public let skippedFiles, unreadableFiles, truncatedFiles, unreadableFolders, skippedDeepFolders: Int

        init?(_ update: RemoteFolderSearch.Update) {
            guard update.stop != nil || update.skippedFiles > 0 || update.unreadableFiles > 0 ||
                  update.truncatedFiles > 0 || update.unreadableFolders > 0 || update.skippedDeepFolders > 0 else { return nil }
            stop = update.stop
            skippedFiles = update.skippedFiles
            unreadableFiles = update.unreadableFiles
            truncatedFiles = update.truncatedFiles
            unreadableFolders = update.unreadableFolders
            skippedDeepFolders = update.skippedDeepFolders
        }
    }

    public init(createdAt: Date = Date(), documents: [SearchIndexDocument], includeHidden: Bool,
                extraction: SearchExtractionOptions, isPartial: Bool, partialSummary: PartialSummary? = nil) {
        self.createdAt = createdAt; self.documents = documents; self.includeHidden = includeHidden
        self.extraction = extraction; self.isPartial = isPartial; self.partialSummary = partialSummary
    }

    /// How old an index set to update automatically must be before opening its folder updates it.
    public static let automaticUpdateInterval: TimeInterval = 15 * 60

    /// Whether an automatic update is due. A creation date in the future means the device clock
    /// moved backwards, so the age is unknown and the index is treated as due.
    public func isDueForAutomaticUpdate(at now: Date = Date(), interval: TimeInterval = automaticUpdateInterval) -> Bool {
        Self.isDueForAutomaticUpdate(createdAt: createdAt, at: now, interval: interval)
    }
    static func isDueForAutomaticUpdate(createdAt: Date, at now: Date, interval: TimeInterval) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        return age < 0 || age >= interval
    }
}

public enum SearchIndexError: LocalizedError, Sendable {
    case invalidSnapshot, tooLarge, damaged, invalidDirectory, superseded, notSaved
    public var errorDescription: String? {
        switch self {
        case .invalidSnapshot: return "The search index contains invalid file details. Rebuild it from the folder."
        case .tooLarge: return "The search index exceeds its storage limit. Build an index from a smaller folder."
        case .damaged: return "The saved search index cannot be read. Remove it and build it again."
        case .invalidDirectory: return "Search index storage is unavailable."
        case .superseded: return "A newer build or deletion replaced this search index operation."
        case .notSaved: return "Build the index before turning on automatic updates."
        }
    }
}

/// Explicitly saved, protected local search snapshots. Refresh replaces the whole snapshot,
/// so files removed remotely cannot survive a successful rebuild or update. A cancelled build never saves.
public actor SearchIndexStore {
    static let maximumDocuments = 500
    static let maximumTextBytes = 16 * 1_024 * 1_024
    static let maximumEncodedBytes = 32 * 1_024 * 1_024
    static let maximumIndexes = 8
    static let maximumDiskBytes = 128 * 1_024 * 1_024
    private let directory: URL
    private struct Build { let generation: UUID; let connectionID: UUID; let automatic: Bool; let startedAt: Date }
    private var builds: [String: Build] = [:]
    private var observers: [UUID: (key: String, continuation: AsyncStream<Void>.Continuation)] = [:]

    /// Register before the first load, so a concurrent save or removal cannot
    /// fall between that load and observation. Only the latest state matters.
    public func changes(profile: ConnectionProfile, root: String) throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        guard Self.validPath(root) else { throw SearchIndexError.invalidSnapshot }
        let key = try Self.key(profile: profile, root: root), id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = (key, continuation)
        continuation.onTermination = { [weak self] _ in Task { await self?.stopObserving(id) } }
        continuation.yield(())
        return stream
    }
    private func stopObserving(_ id: UUID) { observers.removeValue(forKey: id) }
    private func changed(_ key: String) {
        for observer in observers.values where observer.key == key { observer.continuation.yield(()) }
    }

    /// How long a manual build's reservation holds automatic updates off if it was never ended.
    /// A build ends its reservation by saving, failing or being cancelled; this covers one that couldn't.
    static let manualBuildAllowance: TimeInterval = 10 * 60
    private struct Stamp: Codable, Equatable {
        let size: Int
        let modified: Date
        let inode: UInt64
    }
    private struct Metadata: Codable, Equatable {
        let connectionID: UUID
        let createdAt: Date
        let stamp: Stamp
    }
    private var manifestURL: URL { directory.appendingPathComponent("index-headers-v1.json") }
    // One validated snapshot is bounded by maximumTextBytes. A replacement from another
    // store changes its inode even when size and modification time happen to coincide.
    private var cached: (key: String, stamp: Stamp, snapshot: SearchIndexSnapshot)?
    /// Counts of expensive work, without retaining paths or document data.
    private(set) var payloadReads = 0
    private(set) var legacyRedactionPasses = 0

    public func clearMemoryCache() { cached = nil }
    private func invalidate(_ key: String) {
        if cached?.key == key { clearMemoryCache() }
    }
    private static let magic = Data("RFIDX1\n".utf8)
    // Bump whenever the rules for private-key screening change.
    static let currentRedactedVersion = 1
    /// Temporary files this old were left by a process that ended part-way through a save.
    static let abandonedWriteAge: TimeInterval = 10 * 60
    /// Index keys set to update automatically, with their connection so removal can find them.
    /// Kept apart from the snapshots, so a save never changes the setting and changing the
    /// setting never rewrites saved text.
    private var automaticKeys: [String: UUID]?
    private static let automaticFileName = "automatic-updates-v1.json"

    public init(directory: URL) { self.directory = directory.standardizedFileURL }

    /// App windows use the same actor for a directory, including equivalent URL spellings.
    public static func shared(directory: URL) async -> SearchIndexStore {
        await SearchIndexStores.shared.store(directory)
    }

    /// Reserve the next replacement before traversing remote files. All windows sharing this
    /// actor observe the reservation; a newer build or deletion invalidates the older token.
    /// An automatic update never replaces a build someone asked for, in this window or another:
    /// it is refused as superseded, and runs when the folder is next opened if it is still due.
    public func beginBuild(profile: ConnectionProfile, root: String, automatic: Bool = false, now: Date = Date()) throws -> UUID {
        try Task.checkCancellation()
        guard Self.validPath(root) else { throw SearchIndexError.invalidSnapshot }
        let key = try Self.key(profile: profile, root: root), generation = UUID()
        if automatic, let current = builds[key], !current.automatic {
            let age = now.timeIntervalSince(current.startedAt)
            if age >= 0, age < Self.manualBuildAllowance { throw SearchIndexError.superseded }
        }
        builds[key] = Build(generation: generation, connectionID: profile.id, automatic: automatic, startedAt: now)
        return generation
    }

    /// Gives up a reservation whose build failed or was cancelled, so it no longer holds automatic
    /// updates off. A reservation already replaced, or used by a save, is left alone.
    public func endBuild(profile: ConnectionProfile, root: String, generation: UUID) {
        guard let key = try? Self.key(profile: profile, root: root), builds[key]?.generation == generation else { return }
        builds.removeValue(forKey: key)
    }

    public func save(_ snapshot: SearchIndexSnapshot, profile: ConnectionProfile, root: String,
                     generation: UUID? = nil) throws {
        try Task.checkCancellation()
        let key = try Self.key(profile: profile, root: root)
        if let generation, builds[key]?.generation != generation { throw SearchIndexError.superseded }
        let snapshot = try Self.withoutPrivateKeys(snapshot) ?? snapshot
        try Self.validate(snapshot, root: root)
        let envelope = Envelope(version: 1, key: key, connectionID: profile.id, root: root,
                                createdAt: snapshot.createdAt, includeHidden: snapshot.includeHidden,
                                extraction: snapshot.extraction, isPartial: snapshot.isPartial,
                                partialSummary: snapshot.partialSummary, redactedVersion: Self.currentRedactedVersion,
                                documents: snapshot.documents.map(Record.init))
        let json = try JSONEncoder().encode(envelope)
        guard json.count <= Self.maximumEncodedBytes else { throw SearchIndexError.tooLarge }
        try Task.checkCancellation()
        let compressed = try (json as NSData).compressed(using: .lzfse) as Data
        var bytes = Self.magic + compressed
        bytes.append(contentsOf: SHA256.hash(data: compressed))
        guard bytes.count <= Self.maximumEncodedBytes else { throw SearchIndexError.tooLarge }
        try Task.checkCancellation()
        try prepareDirectory()
        removeAbandonedWrites()
        let destination = directory.appendingPathComponent(key + ".json")
        let temporary = directory.appendingPathComponent(Self.pendingPrefix + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        // The rename below is what replaces the index, so the temporary file needn't be written atomically too.
        #if os(iOS)
        try bytes.write(to: temporary, options: .completeFileProtection)
        #else
        try bytes.write(to: temporary)
        #endif
        try OfflineFileStore.protectFile(temporary)
        try Task.checkCancellation()
        // Evict oldest writes, using the hash as a stable tie-breaker. Never evict the copy being
        // replaced before its atomic rename succeeds.
        var files = try storedFiles().filter { $0.url != destination }
        var total = files.reduce(bytes.count) { $0 + $1.size }
        while files.count >= Self.maximumIndexes || total > Self.maximumDiskBytes {
            let oldest = files.removeFirst()
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: oldest.url)
            total -= oldest.size
            let evicted = oldest.url.deletingPathExtension().lastPathComponent
            forget(evicted)
            changed(evicted)
            try forgetAutomatic { $0.key == evicted }
        }
        try Task.checkCancellation()
        guard Darwin.rename(temporary.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        builds.removeValue(forKey: key)
        invalidate(key)
        if let stamp = try? Self.stamp(of: destination) {
            remember(Metadata(connectionID: profile.id, createdAt: snapshot.createdAt, stamp: stamp), key: key)
        }
        changed(key)
    }

    private static let pendingPrefix = ".pending-"
    /// A process that ended between writing a temporary file and renaming it left extracted text that
    /// nothing counts, evicts or removes with its connection. Younger ones may be another store's save.
    private func removeAbandonedWrites(now: Date = Date()) {
        guard let children = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for child in children where child.lastPathComponent.hasPrefix(Self.pendingPrefix) {
            let modified = (try? FileManager.default.attributesOfItem(atPath: child.path))?[.modificationDate] as? Date
            if let modified, abs(now.timeIntervalSince(modified)) < Self.abandonedWriteAge { continue }
            try? FileManager.default.removeItem(at: child)
        }
    }

    private static func stamp(of file: URL) throws -> Stamp {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular, let size = attributes[.size] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else { throw SearchIndexError.damaged }
        return Stamp(size: size.intValue, modified: modified, inode: inode.uint64Value)
    }

    /// A disposable accelerator. A failed write after an atomic replacement cannot undo that
    /// replacement. Missing, damaged or stale entries are rebuilt from the payload on demand.
    private func manifest() -> [String: Metadata] {
        guard let stamp = try? Self.stamp(of: manifestURL), stamp.size <= 65_536,
              let bytes = try? Data(contentsOf: manifestURL),
              let entries = try? JSONDecoder().decode([String: Metadata].self, from: bytes),
              entries.count <= Self.maximumIndexes,
              entries.keys.allSatisfy({ $0.utf8.count == 64 && $0.allSatisfy(\.isHexDigit) }) else { return [:] }
        return entries
    }

    private func writeManifest(_ entries: [String: Metadata]) throws {
        var file = manifestURL
        if entries.isEmpty {
            try FileManager.default.removeItem(at: file)
            return
        }
        let bytes = try JSONEncoder().encode(entries)
        #if os(iOS)
        try bytes.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: file, options: .atomic)
        #endif
        try OfflineFileStore.protectFile(file)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }

    private func remember(_ metadata: Metadata, key: String) {
        var entries = manifest()
        if entries.count >= Self.maximumIndexes, entries[key] == nil {
            entries = entries.filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.key + ".json").path) }
        }
        entries[key] = metadata
        try? writeManifest(entries)
    }

    private func forget(_ key: String) {
        invalidate(key)
        var entries = manifest()
        if entries.removeValue(forKey: key) != nil { try? writeManifest(entries) }
    }

    private func metadata(for file: URL, key: String, known: Metadata?, root: String? = nil) throws -> Metadata {
        let stamp = try Self.stamp(of: file)
        if let known, known.stamp == stamp { return known }
        let header = try readHeader(file)
        guard header.version == 1, header.key == key, root.map({ header.root.utf8.elementsEqual($0.utf8) }) ?? true else {
            throw SearchIndexError.damaged
        }
        return Metadata(connectionID: header.connectionID, createdAt: header.createdAt, stamp: stamp)
    }

    /// Whether the index for this folder is set to update automatically and is old enough to. Reads
    /// only when it was made, and only the first time: opening a folder mustn't decode megabytes of
    /// saved text to learn that nothing is due.
    public func isDueForAutomaticUpdate(profile: ConnectionProfile, root: String, now: Date = Date(),
                                        interval: TimeInterval = SearchIndexSnapshot.automaticUpdateInterval) throws -> Bool {
        guard try updatesAutomatically(profile: profile, root: root) else { return false }
        let key = try Self.key(profile: profile, root: root)
        let file = directory.appendingPathComponent(key + ".json")
        let known = manifest()[key]
        let header = try metadata(for: file, key: key, known: known, root: root)
        guard header.connectionID == profile.id else { throw SearchIndexError.damaged }
        if header != known { remember(header, key: key) }
        return SearchIndexSnapshot.isDueForAutomaticUpdate(createdAt: header.createdAt, at: now, interval: interval)
    }

    public func load(profile: ConnectionProfile, root: String) throws -> SearchIndexSnapshot? {
        try Task.checkCancellation()
        guard Self.validPath(root) else { throw SearchIndexError.invalidSnapshot }
        guard try existingDirectory() else { return nil }
        let key = try Self.key(profile: profile, root: root)
        let file = directory.appendingPathComponent(key + ".json")
        guard FileManager.default.fileExists(atPath: file.path) else { invalidate(key); return nil }
        let stamp = try Self.stamp(of: file)
        if let cached, cached.key == key, cached.stamp == stamp {
            // Complete protection still applies while a snapshot is in memory.
            try FileHandle(forReadingFrom: file).close()
            return cached.snapshot
        }
        invalidate(key)
        let (envelope, compressed) = try read(file)
        guard envelope.version == 1, envelope.key == key, envelope.connectionID == profile.id,
              envelope.root.utf8.elementsEqual(root.utf8) else { throw SearchIndexError.damaged }
        let snapshot = Self.withoutNamesNowHidden(envelope.snapshot, root: root)
        do { try Self.validate(snapshot, root: root) }
        catch is CancellationError { throw CancellationError() }
        catch { throw SearchIndexError.damaged }
        try Task.checkCancellation()
        let header = Metadata(connectionID: profile.id, createdAt: snapshot.createdAt, stamp: stamp)
        if manifest()[key] != header { remember(header, key: key) }
        let cleaned: SearchIndexSnapshot?
        if compressed, envelope.redactedVersion == Self.currentRedactedVersion {
            cleaned = nil
        } else {
            legacyRedactionPasses += 1
            cleaned = try Self.withoutPrivateKeys(snapshot)
        }
        guard let cleaned else {
            cached = (key, stamp, snapshot)
            return snapshot
        }
        // An index saved before keys were hidden holds them on disk, and an update would keep that
        // text for as long as the key's file didn't change, so it's rewritten as soon as it's read.
        // A build under way keeps its reservation, which a save would otherwise clear.
        let reservation = builds[key]
        defer { builds[key] = reservation }
        do { try save(cleaned, profile: profile, root: root) }
        catch is CancellationError { throw CancellationError() }
        catch SearchIndexError.tooLarge {
            try remove(profile: profile, root: root)
            return nil
        } catch {} // It's rewritten at the next opening. What's returned is already clean.
        return cleaned
    }

    /// An index of visible files saved when hidden went by a name's first Character can hold a name
    /// whose first byte is a full stop, such as one starting ".\u{301}". It is hidden now, and takes
    /// no part in the index: the rest still loads, and the next update leaves the file out.
    private static func withoutNamesNowHidden(_ snapshot: SearchIndexSnapshot, root: String) -> SearchIndexSnapshot {
        guard !snapshot.includeHidden else { return snapshot }
        let visible = snapshot.documents.filter { document in
            !RemoteResourcePath.contains(document.entry.path, in: root)
                || !RemotePath.components(of: document.entry.path, under: root).contains(where: RemotePath.isHidden)
        }
        guard visible.count != snapshot.documents.count else { return snapshot }
        return SearchIndexSnapshot(createdAt: snapshot.createdAt, documents: visible, includeHidden: false,
                                   extraction: snapshot.extraction, isPartial: snapshot.isPartial, partialSummary: snapshot.partialSummary)
    }

    /// The same snapshot with any private keys hidden, or nil when it holds none.
    private static func withoutPrivateKeys(_ snapshot: SearchIndexSnapshot) throws -> SearchIndexSnapshot? {
        var changed = false
        let documents = try snapshot.documents.map { document -> SearchIndexDocument in
            var segments: [SearchTextSegment] = [], hid = false
            for segment in document.segments {
                try Task.checkCancellation()
                let result = PrivateKeyRedaction.redact(segment.text)
                hid = hid || result.hiddenKeys > 0
                if !result.isOnlyKeys { segments.append(.init(text: result.text, page: segment.page)) }
            }
            guard hid else { return document }
            changed = true
            return SearchIndexDocument(entry: document.entry, segments: segments, isTruncated: document.isTruncated)
        }
        guard changed else { return nil }
        return SearchIndexSnapshot(createdAt: snapshot.createdAt, documents: documents, includeHidden: snapshot.includeHidden,
                                   extraction: snapshot.extraction, isPartial: snapshot.isPartial, partialSummary: snapshot.partialSummary)
    }

    public func remove(profile: ConnectionProfile, root: String) throws {
        try Task.checkCancellation()
        guard Self.validPath(root) else { throw SearchIndexError.invalidSnapshot }
        let key = try Self.key(profile: profile, root: root)
        builds.removeValue(forKey: key)
        invalidate(key)
        guard try existingDirectory() else { changed(key); return }
        let file = directory.appendingPathComponent(key + ".json")
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        forget(key)
        changed(key)
        try forgetAutomatic { $0.key == key }
    }

    /// Whether the saved index for this connection and folder is set to update automatically.
    /// False when no index is saved, including after it was evicted.
    public func updatesAutomatically(profile: ConnectionProfile, root: String) throws -> Bool {
        try Task.checkCancellation()
        guard Self.validPath(root) else { throw SearchIndexError.invalidSnapshot }
        guard try existingDirectory() else { return false }
        let key = try Self.key(profile: profile, root: root)
        guard try automatic()[key] == profile.id else { return false }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent(key + ".json").path)
    }

    /// Turning the setting on requires a saved index; deleting or evicting the index turns it off.
    public func setUpdatesAutomatically(_ enabled: Bool, profile: ConnectionProfile, root: String) throws {
        try Task.checkCancellation()
        guard Self.validPath(root) else { throw SearchIndexError.invalidSnapshot }
        let key = try Self.key(profile: profile, root: root)
        guard enabled else {
            if try existingDirectory() { try forgetAutomatic { $0.key == key } }
            return
        }
        guard try existingDirectory(),
              FileManager.default.fileExists(atPath: directory.appendingPathComponent(key + ".json").path) else {
            throw SearchIndexError.notSaved
        }
        var keys = try automatic()
        guard keys[key] != profile.id else { return }
        keys[key] = profile.id
        try writeAutomatic(keys)
    }

    public func remove(connectionID: UUID) throws {
        try Task.checkCancellation()
        builds = builds.filter { $0.value.connectionID != connectionID }
        clearMemoryCache()
        guard try existingDirectory() else { return }
        removeAbandonedWrites()
        let existing = manifest()
        var entries = existing
        defer { if entries != existing { try? writeManifest(entries) } }
        for file in try storedFiles() {
            try Task.checkCancellation()
            let key = file.url.deletingPathExtension().lastPathComponent
            // A corrupt file cannot be associated safely; remove it as unusable cached data.
            let header: Metadata?
            do { header = try metadata(for: file.url, key: key, known: existing[key]) }
            catch is CancellationError { throw CancellationError() }
            catch { header = nil }
            if let header, header.connectionID != connectionID {
                entries[key] = header
            } else {
                try FileManager.default.removeItem(at: file.url)
                entries.removeValue(forKey: key)
                changed(key)
            }
        }
        entries = entries.filter { $0.value.connectionID != connectionID }
        try forgetAutomatic { $0.value == connectionID }
    }

    private struct Record: Codable {
        let name: String, path: String
        let size: UInt64?
        let modifiedAt: Date?
        let segments: [SearchTextSegment]
        // Optional so indexes saved before it was recorded still load.
        let isTruncated: Bool?
        init(_ value: SearchIndexDocument) {
            name = value.entry.name; path = value.entry.path; size = value.entry.size
            modifiedAt = value.entry.modifiedAt; segments = value.segments; isTruncated = value.isTruncated
        }
        var document: SearchIndexDocument {
            .init(entry: .init(name: name, path: path, kind: .file, size: size, modifiedAt: modifiedAt), segments: segments,
                  isTruncated: isTruncated)
        }
    }
    private struct Envelope: Codable {
        let version: Int
        let key: String
        let connectionID: UUID
        let root: String
        let createdAt: Date
        let includeHidden: Bool
        let extraction: SearchExtractionOptions
        let isPartial: Bool
        let partialSummary: SearchIndexSnapshot.PartialSummary?
        let redactedVersion: Int?
        let documents: [Record]
        var snapshot: SearchIndexSnapshot {
            .init(createdAt: createdAt, documents: documents.map(\.document), includeHidden: includeHidden,
                  extraction: extraction, isPartial: isPartial, partialSummary: partialSummary)
        }
    }

    /// What says whose index a file is and when it was made, without its documents.
    private struct Header: Decodable {
        let version: Int
        let key: String
        let connectionID: UUID
        let root: String
        let createdAt: Date
    }

    private static func key(profile: ConnectionProfile, root: String) throws -> String {
        struct Identity: Encodable { let profile: ConnectionProfile; let root: String }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(Identity(profile: profile, root: root)))
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func validPath(_ path: String) -> Bool { OfflineFolderPin.validPath(path) }

    private static func validate(_ snapshot: SearchIndexSnapshot, root: String) throws {
        guard validPath(root), snapshot.createdAt.timeIntervalSinceReferenceDate.isFinite else {
            throw SearchIndexError.invalidSnapshot
        }
        guard snapshot.documents.count <= maximumDocuments else { throw SearchIndexError.tooLarge }
        var used = 0, paths = Set<Data>()
        for document in snapshot.documents {
            try Task.checkCancellation()
            let entry = document.entry
            guard entry.kind == .file, entry.link == nil, validPath(entry.path),
                  !entry.path.utf8.elementsEqual(root.utf8), RemoteResourcePath.contains(entry.path, in: root),
                  entry.name.utf8.elementsEqual(RemotePath.name(of: entry.path).utf8),
                  paths.insert(Data(entry.path.utf8)).inserted else { throw SearchIndexError.invalidSnapshot }
            guard snapshot.includeHidden || !RemotePath.components(of: entry.path, under: root).contains(where: RemotePath.isHidden) else {
                throw SearchIndexError.invalidSnapshot
            }
            guard document.segments.count <= 100 else { throw SearchIndexError.tooLarge }
            for segment in document.segments {
                guard segment.page.map({ (1...100).contains($0) }) ?? true else { throw SearchIndexError.invalidSnapshot }
                let count = segment.text.utf8.count
                guard count <= maximumTextBytes - used else { throw SearchIndexError.tooLarge }
                used += count
            }
        }
    }

    private func existingDirectory() throws -> Bool {
        guard FileManager.default.fileExists(atPath: directory.path) else { return false }
        guard try FileManager.default.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw SearchIndexError.invalidDirectory
        }
        return true
    }
    private func prepareDirectory() throws {
        if try existingDirectory() { /* Validate before changing protection. */ }
        try OfflineFileStore.protectDirectory(directory)
    }
    private struct StoredFile { let url: URL; let size: Int; let modified: Date }
    private func storedFiles() throws -> [StoredFile] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && $0.deletingPathExtension().lastPathComponent.count == 64 }
            .map { url in
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      let size = attributes[.size] as? NSNumber else { throw SearchIndexError.damaged }
                return StoredFile(url: url, size: size.intValue, modified: attributes[.modificationDate] as? Date ?? .distantPast)
            }.sorted {
                $0.modified == $1.modified ? $0.url.lastPathComponent < $1.url.lastPathComponent : $0.modified < $1.modified
            }
    }
    /// An unreadable settings file turns automatic updates off rather than failing index use.
    private func automatic() throws -> [String: UUID] {
        if let automaticKeys { return automaticKeys }
        let file = directory.appendingPathComponent(Self.automaticFileName)
        var keys: [String: UUID] = [:]
        if let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
           attributes[.type] as? FileAttributeType == .typeRegular,
           let size = attributes[.size] as? NSNumber, size.intValue <= 65_536,
           let bytes = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode([String: UUID].self, from: bytes) {
            keys = decoded.filter { $0.key.count == 64 && $0.key.allSatisfy(\.isHexDigit) }
        }
        automaticKeys = keys
        return keys
    }
    private func forgetAutomatic(where shouldRemove: (Dictionary<String, UUID>.Element) -> Bool) throws {
        let keys = try automatic()
        let kept = keys.filter { !shouldRemove($0) }
        if kept.count != keys.count { try writeAutomatic(kept) }
    }
    private func writeAutomatic(_ keys: [String: UUID]) throws {
        try prepareDirectory()
        let file = directory.appendingPathComponent(Self.automaticFileName)
        if keys.isEmpty {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        } else {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(keys)
            #if os(iOS)
            try bytes.write(to: file, options: [.atomic, .completeFileProtection])
            #else
            try bytes.write(to: file, options: .atomic)
            #endif
            try OfflineFileStore.protectFile(file)
        }
        automaticKeys = keys
    }
    private func read(_ file: URL) throws -> (Envelope, Bool) {
        let (bytes, compressed) = try readBytes(file)
        do { return (try JSONDecoder().decode(Envelope.self, from: bytes), compressed) }
        catch { throw SearchIndexError.damaged }
    }
    private func readHeader(_ file: URL) throws -> Header {
        let (bytes, _) = try readBytes(file)
        do { return try JSONDecoder().decode(Header.self, from: bytes) }
        catch { throw SearchIndexError.damaged }
    }
    private func readBytes(_ file: URL) throws -> (json: Data, compressed: Bool) {
        payloadReads += 1
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.uint64Value <= UInt64(Self.maximumEncodedBytes) else {
            throw SearchIndexError.damaged
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var bytes = Data()
        while let chunk = try handle.read(upToCount: min(65_536, Self.maximumEncodedBytes - bytes.count + 1)), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= Self.maximumEncodedBytes - bytes.count else { throw SearchIndexError.damaged }
            bytes.append(chunk)
        }
        guard bytes.starts(with: Self.magic) else { return (bytes, false) } // Original uncompressed JSON.
        // Compression can consume trailing garbage (even a second complete stream) while
        // reporting success. Check the exact compressed payload before trusting its contents.
        let payload = bytes.dropFirst(Self.magic.count).dropLast(SHA256.byteCount)
        guard !payload.isEmpty, SHA256.hash(data: payload).elementsEqual(bytes.suffix(SHA256.byteCount)) else {
            throw SearchIndexError.damaged
        }
        return (try Self.decompress(payload), true)
    }

    /// Decode in fixed chunks. The declared file size bounds input only. Never allocate
    /// output based on the stream's claims. Allow one sentinel byte to detect overflow.
    private static func decompress(_ data: Data) throws -> Data {
        return try data.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 65_536) { chunk in
                let input = source.bindMemory(to: UInt8.self).baseAddress!
                var stream = compression_stream(dst_ptr: chunk.baseAddress!, dst_size: chunk.count,
                                                src_ptr: input, src_size: source.count, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK else {
                    throw SearchIndexError.damaged
                }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = input
                stream.src_size = source.count
                var output = Data()
                while true {
                    try Task.checkCancellation()
                    stream.dst_ptr = chunk.baseAddress!
                    let capacity = min(chunk.count, maximumEncodedBytes - output.count + 1)
                    stream.dst_size = capacity
                    let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    let count = capacity - stream.dst_size
                    guard count <= maximumEncodedBytes - output.count else { throw SearchIndexError.damaged }
                    output.append(chunk.baseAddress!, count: count)
                    if status == COMPRESSION_STATUS_END, stream.src_size == 0 { return output }
                    guard status == COMPRESSION_STATUS_OK, count > 0 else { throw SearchIndexError.damaged }
                }
            }
        }
    }
    public static func clearAllMemoryCaches() async {
        await SearchIndexStores.shared.clearAllMemoryCaches()
    }
}

private actor SearchIndexStores {
    static let shared = SearchIndexStores()
    var stores: [String: SearchIndexStore] = [:]
    func store(_ directory: URL) -> SearchIndexStore {
        let key = LocalStoreKey.path(of: directory)
        if let store = stores[key] { return store }
        let store = SearchIndexStore(directory: URL(fileURLWithPath: key, isDirectory: true))
        stores[key] = store
        return store
    }
    func clearAllMemoryCaches() async {
        for store in stores.values { await store.clearMemoryCache() }
    }
}
