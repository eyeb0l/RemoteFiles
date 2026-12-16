import Foundation
import Crypto
import Darwin

public struct OfflinePin: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let connectionID: UUID
    public let connectionName: String
    public let routeKey: String
    public let path: String
    public let filename: String
    public let previewFilename: String?
    public var documentFilename: String { previewFilename ?? filename }
    public let byteCount: Int
    public let savedAt: Date
    let blobID: UUID
    let digest: String
    var remoteModifiedAt: Date? = nil

    public func matches(_ profile: ConnectionProfile, path: String) -> Bool {
        matches(profile, routeKey: Self.routeKey(profile), path: path)
    }

    public func matches(_ profile: ConnectionProfile, routeKey: String, path: String) -> Bool {
        connectionID == profile.id && self.routeKey == routeKey && self.path.utf8.elementsEqual(path.utf8)
    }

    /// Display names and setup tips do not change a route. Accounts, keys, roots and bastions do.
    public static func routeKey(_ profile: ConnectionProfile) -> String {
        var parts = [profile.id.uuidString, profile.host.lowercased(), String(profile.port), profile.username,
                     profile.identityID.uuidString, profile.startingDirectory]
        if let hop = profile.jumpHost {
            parts += ["jump", hop.host.lowercased(), String(hop.port), hop.username, hop.identityID.uuidString]
        }
        // An array encoding preserves field boundaries, including arbitrary Unicode filenames.
        let data = (try? JSONEncoder().encode(parts)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public enum OfflineFileError: LocalizedError, Sendable {
    case busy, storageFull, tooManyFiles, metadataTooLarge, missing, damaged, invalidLibrary, tooManyReaders, tooLarge(Int), timedOut
    case folderLimit(String), folderMember
    public var errorDescription: String? {
        switch self {
        case .busy: return "An offline file is already being saved or cancelled. Wait for it to finish."
        case .storageFull: return "Offline storage is full. Remove a saved copy before adding or updating a file."
        case .tooManyFiles: return "The offline file limit has been reached. Remove a saved copy first."
        case .metadataTooLarge: return "The offline library’s file details exceed its storage limit. The previous copies have been kept."
        case .missing: return "This offline copy is missing. Save it again while connected."
        case .damaged: return "This offline copy could not be verified. Update it while connected."
        case .invalidLibrary: return "The offline library could not be read. Its existing files have been kept."
        case .tooManyReaders: return "Close another offline preview before opening this file."
        case .tooLarge(let limit): return "Offline copies are limited to \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)) per file."
        case .timedOut: return "Saving this offline copy timed out. Try again while connected."
        case .folderLimit(let detail): return "This folder exceeds the offline \(detail) limit. The previous copy has been kept."
        case .folderMember: return "This file belongs to a saved folder. Update or remove the folder instead."
        }
    }
}

/// A private local lease keeps a preview/share valid when its pin is refreshed or removed.
/// The URL never names a remote resource. The owner must retain this value while reading it.
public final class OfflineFileLease: @unchecked Sendable {
    public let url: URL
    /// The metadata of these exact bytes, even if the pin is refreshed after this lease opens.
    public let pin: OfflinePin
    /// The SHA-256 of these bytes in lowercase hexadecimal, which the store checked them against
    /// before handing them over.
    public var verifiedDigest: String { pin.digest }
    private let directory: URL
    fileprivate init(url: URL, directory: URL, pin: OfflinePin) { self.url = url; self.directory = directory; self.pin = pin }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

private final class WeakOfflineLease {
    weak var value: OfflineFileLease?
    init(_ value: OfflineFileLease) { self.value = value }
}

/// One actor owns a directory. The app uses `shared` so separate windows cannot overwrite pins.
public actor OfflineFileStore {
    /// How long saving or updating a copy may go without receiving bytes before it fails. Tests change it.
    nonisolated(unsafe) static var fileIdleSeconds: TimeInterval = 60
    public static let maximumFileBytes = 128 * 1_024 * 1_024
    public static let maximumStoredBytes = 512 * 1_024 * 1_024
    public static let maximumFiles = 100
    public static let maximumFolders = 32
    private static let maximumIndexBytes = 2 * 1_024 * 1_024
    private struct Manifest: Codable { var version = 1; var pins: [OfflinePin] = []; var folders: [OfflineFolderPin]? }
    private let directory: URL
    private let fileLimit: Int
    private let storageLimit: Int
    private let countLimit: Int
    private var pins: [OfflinePin]
    private var folders: [OfflineFolderPin] = []
    private var operation: UUID?
    private var cancelled = false
    private var exporter: RemoteOriginalExporter?
    private var draining: Task<Void, Never>?
    private var leases: [WeakOfflineLease] = []
    private var refreshingID: UUID?
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var folderWorker: OfflineFolderDownload?

    public init(directory: URL, fileLimit: Int = maximumFileBytes, storageLimit: Int = maximumStoredBytes,
                countLimit: Int = maximumFiles) throws {
        self.directory = directory
        self.fileLimit = min(max(1, fileLimit), Self.maximumFileBytes)
        self.storageLimit = min(max(1, storageLimit), Self.maximumStoredBytes)
        self.countLimit = min(max(1, countLimit), Self.maximumFiles)
        try Self.protectDirectory(directory)
        let index = directory.appendingPathComponent("index-v1.json")
        if FileManager.default.fileExists(atPath: index.path) {
            let attrs = try FileManager.default.attributesOfItem(atPath: index.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.size] as? NSNumber)?.intValue ?? Int.max <= Self.maximumIndexBytes else { throw OfflineFileError.invalidLibrary }
            let value: Manifest
            do { value = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: index)) }
            catch { throw OfflineFileError.invalidLibrary }
            guard value.version == 1, value.pins.count <= self.countLimit,
                  Set(value.pins.map(\.id)).count == value.pins.count,
                  Set(value.pins.map(\.blobID)).count == value.pins.count else { throw OfflineFileError.invalidLibrary }
            var total = 0
            for pin in value.pins {
                // Names are judged here as the version that saved them judged them. See `lease`.
                guard RemotePath.wasAcceptedAsFilename(pin.filename), pin.previewFilename.map(RemotePath.wasAcceptedAsFilename) ?? true,
                      RemotePath.isAbsolute(pin.path),
                      pin.byteCount >= 0, pin.byteCount <= self.fileLimit, pin.byteCount <= self.storageLimit - total,
                      pin.digest.count == 64, pin.digest.allSatisfy({ $0.isHexDigit }),
                      pin.routeKey.count == 64, pin.routeKey.allSatisfy({ $0.isHexDigit }) else { throw OfflineFileError.invalidLibrary }
                total += pin.byteCount
            }
            pins = value.pins
            folders = value.folders ?? []
        } else { pins = [] }
        try Self.validateFolders(folders, pins: pins)
        // The manifest is the commit point. Clean only recognized, store-owned abandoned output.
        let retained = Set(pins.map { $0.blobID.uuidString })
        for child in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let name = child.lastPathComponent
            let abandonedIndex = name.hasPrefix(".index-") && name.hasSuffix(".json") &&
                UUID(uuidString: String(name.dropFirst(7).dropLast(5))) != nil
            if (UUID(uuidString: name) != nil && !retained.contains(name)) || name == ".transfers" || name == ".leases" || name == ".folder-staging" || abandonedIndex {
                try FileManager.default.removeItem(at: child)
            }
        }
    }

    public static func shared(directory: URL) async throws -> OfflineFileStore {
        try await OfflineStores.shared.store(directory)
    }

    public func snapshot() -> [OfflinePin] { pins.sorted { $0.savedAt > $1.savedAt } }
    public func folderSnapshot() -> [OfflineFolderPin] { folders.sorted { $0.savedAt > $1.savedAt } }

    /// Resolve only against committed library metadata, without a connection or filesystem URL.
    /// Folder members stay in their own snapshot; standalone copies use the same saved route.
    public func resolveDocumentLink(from source: OfflinePin, reference: String) throws -> OfflinePin {
        try Task.checkCancellation()
        guard let current = pins.first(where: { $0.id == source.id }), current.blobID == source.blobID else {
            throw OfflineDocumentLinkError.sourceChanged
        }
        let folder = folders.first { $0.fileIDs.contains(source.id) }
        let target: String
        do {
            target = try RemoteDocumentLinkPath.resolve(reference, relativeTo: current.path,
                                                       connectionRoot: folder?.path ?? "/")
        } catch RemoteDocumentLinkError.outsideConnection where folder != nil {
            throw OfflineDocumentLinkError.outsideFolder
        }
        let members = Set(folder?.fileIDs ?? [])
        let allMembers = Set(folders.flatMap(\.fileIDs))
        guard let pin = pins.first(where: {
            $0.connectionID == current.connectionID && $0.routeKey == current.routeKey &&
            $0.path.utf8.elementsEqual(target.utf8) &&
            (folder != nil ? members.contains($0.id) : !allMembers.contains($0.id))
        }) else { throw OfflineDocumentLinkError.notSaved }
        return pin
    }

    /// Every window observes commits. Buffer just one invalidation; consumers fetch the latest
    /// snapshot, so a slow/background window neither builds a queue nor replays stale metadata.
    public func changes() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        continuation.yield(())
        return stream
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    private func publishChange() { for observer in observers.values { observer.yield(()) } }

    /// Decode only a bounded prefix, on the store actor rather than the UI actor.
    public func textPreview(_ lease: OfflineFileLease) throws -> DocumentPreview {
        let file = try FileHandle(forReadingFrom: lease.url)
        defer { try? file.close() }
        try Task.checkCancellation()
        let data = try file.read(upToCount: DocumentPolicy.previewByteLimit + 1) ?? Data()
        return DocumentPolicy.decode(data, filename: lease.pin.documentFilename)
    }

    public func pin(profile: ConnectionProfile, entry: RemoteEntry, allowedRoot: String,
                    service: any RemoteFileService, operationID: UUID = UUID(),
                    progress: @escaping DownloadProgressHandler = { _ in }) async throws -> OfflinePin {
        try Task.checkCancellation()
        guard operation == nil else { throw OfflineFileError.busy }
        guard RemotePath.isAbsolute(entry.path) else { throw RemoteFileError.invalidPath }
        if let size = entry.size, size > UInt64(fileLimit) { throw OfflineFileError.tooLarge(fileLimit) }
        let members = Set(folders.flatMap(\.fileIDs))
        let previous = pins.first { !members.contains($0.id) && $0.matches(profile, path: entry.path) }
        guard previous != nil || pins.count < countLimit else { throw OfflineFileError.tooManyFiles }
        let used = pins.filter { $0.id != previous?.id }.reduce(0) { $0 + $1.byteCount }
        let available = storageLimit - used
        guard available > 0 else { throw OfflineFileError.storageFull }
        let transferID = operationID
        let transferRoot = directory.appendingPathComponent(".transfers")
        try Self.protectDirectory(transferRoot)
        let temporary = transferRoot.appendingPathComponent(transferID.uuidString)
        // A save or update fails after `fileIdleSeconds` without bytes, as a managed download and a saved
        // folder's file do, rather than only after three minutes in all; a slow file that keeps arriving finishes.
        let worker = RemoteOriginalExporter(service: service, directory: temporary, fileLimit: min(fileLimit, available),
                                            timeoutSeconds: Self.fileIdleSeconds, idleTimeout: true)
        operation = transferID; exporter = worker; cancelled = false; refreshingID = previous?.id
        var unpublished: URL?
        do {
            let prepared = try await withTaskCancellationHandler {
                try await worker.prepare(profile: profile, entry: entry, allowedRoot: allowedRoot, progress: progress)
            } onCancel: { Task { await worker.cancelAll() } }
            try Task.checkCancellation()
            guard operation == transferID, !cancelled else { throw CancellationError() }
            let blobID = UUID(), package = directory.appendingPathComponent(blobID.uuidString)
            try Self.protectDirectory(package)
            unpublished = package
            let file = package.appendingPathComponent("original")
            try FileManager.default.moveItem(at: prepared.url, to: file)
            try Self.protectFile(file)
            let (count, digest) = try Self.fingerprint(file, limit: min(fileLimit, available))
            try Task.checkCancellation()
            guard operation == transferID, !cancelled else { throw CancellationError() }
            let pin = OfflinePin(id: previous?.id ?? UUID(), connectionID: profile.id, connectionName: profile.name,
                routeKey: OfflinePin.routeKey(profile), path: entry.path, filename: prepared.filename,
                previewFilename: Self.validFilename(prepared.sourceFilename) ? prepared.sourceFilename : prepared.filename,
                byteCount: count, savedAt: Date(), blobID: blobID, digest: digest)
            var candidate = pins.filter { $0.id != pin.id }; candidate.append(pin)
            try save(candidate)
            pins = candidate; unpublished = nil
            publishChange()
            if let previous { try? FileManager.default.removeItem(at: directory.appendingPathComponent(previous.blobID.uuidString)) }
            await worker.release(prepared.id)
            finish(transferID)
            return pin
        } catch {
            if let unpublished { try? FileManager.default.removeItem(at: unpublished) }
            await worker.cancelAll()
            // Cancellation returns promptly; the slot stays occupied until even an uncooperative
            // transport has stopped. It cannot publish into a later transfer's directory.
            let task = Task { await worker.cancelAndDrain(); self.finish(transferID) }
            if operation == transferID { draining = task }
            if case OriginalFileExportError.tooLarge = error {
                if available < fileLimit { throw OfflineFileError.storageFull }
                throw OfflineFileError.tooLarge(fileLimit)
            }
            if case OriginalFileExportError.timedOut = error { throw OfflineFileError.timedOut }
            throw error
        }
    }

    public func cancelAll() async {
        cancelled = true
        await exporter?.cancelAll(); await folderWorker?.cancel()
    }
    /// Only the caller that installed a drain may join it. A rejected/busy request must never
    /// wait for an unrelated window's uncooperative transport to finish cancelling.
    public func waitForCancelledTransfer(_ operationID: UUID) async {
        guard operation == operationID else { return }
        let pending = draining
        await pending?.value
    }
    public func cancelAndDrain() async {
        let current = exporter, token = operation, previousDrain = draining
        let folder = folderWorker
        cancelled = true
        await current?.cancelAll()
        await current?.cancelAndDrain()
        await folder?.cancelAndDrain()
        await previousDrain?.value
        if let token { finish(token) }
    }

    public func remove(_ id: UUID) throws {
        guard !folders.contains(where: { $0.fileIDs.contains(id) }) else { throw OfflineFileError.folderMember }
        guard let pin = pins.first(where: { $0.id == id }) else { return }
        let candidate = pins.filter { $0.id != id }
        try save(candidate); pins = candidate
        publishChange()
        if refreshingID == id {
            cancelled = true
            if let worker = exporter { Task { await worker.cancelAll() } }
        }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(pin.blobID.uuidString))
    }

    public func removeAll() async throws {
        try save([], folders: [])
        let retired = pins
        pins = []
        folders = []
        publishChange()
        var firstError: Error?
        for pin in retired {
            do { try FileManager.default.removeItem(at: directory.appendingPathComponent(pin.blobID.uuidString)) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            catch { firstError = firstError ?? error }
        }
        // A save from another window must not publish its old selection after the clear.
        cancelled = true
        let fileWorker = exporter, snapshotWorker = folderWorker
        await fileWorker?.cancelAll()
        await snapshotWorker?.cancel()
        if let firstError { throw firstError }
    }

    public func lease(_ id: UUID) throws -> OfflineFileLease {
        leases.removeAll { $0.value == nil }
        guard leases.count < 4 else { throw OfflineFileError.tooManyReaders }
        guard let pin = pins.first(where: { $0.id == id }) else { throw OfflineFileError.missing }
        // A copy saved under a name holding a separator, which an earlier version let through, could
        // never be opened: its name isn't one file's. It stays that one copy's failure.
        guard Self.validFilename(pin.filename) else { throw OfflineFileError.damaged }
        let package = directory.appendingPathComponent(pin.blobID.uuidString)
        guard (try? FileManager.default.attributesOfItem(atPath: package.path)[.type]) as? FileAttributeType == .typeDirectory else {
            throw OfflineFileError.missing
        }
        let source = package.appendingPathComponent("original")
        let (count, digest) = try Self.fingerprint(source, limit: fileLimit)
        guard count == pin.byteCount, digest == pin.digest else { throw OfflineFileError.damaged }
        let base = directory.appendingPathComponent(".leases")
        try Self.protectDirectory(base)
        let folder = base.appendingPathComponent(UUID().uuidString)
        try Self.protectDirectory(folder)
        do {
            let file = folder.appendingPathComponent(pin.filename)
            do { try FileManager.default.linkItem(at: source, to: file) }
            catch { try FileManager.default.copyItem(at: source, to: file) }
            try Self.protectFile(file)
            let lease = OfflineFileLease(url: file, directory: folder, pin: pin)
            leases.append(WeakOfflineLease(lease))
            return lease
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
    }

    private func finish(_ id: UUID) {
        guard operation == id else { return }
        operation = nil; exporter = nil; folderWorker = nil; cancelled = false; draining = nil; refreshingID = nil
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(".transfers").appendingPathComponent(id.uuidString))
    }
    private func save(_ pins: [OfflinePin], folders: [OfflineFolderPin]? = nil) throws {
        let data = try JSONEncoder().encode(Manifest(pins: pins, folders: folders ?? self.folders))
        guard data.count <= Self.maximumIndexBytes else { throw OfflineFileError.metadataTooLarge }
        let index = directory.appendingPathComponent("index-v1.json")
        let temporary = directory.appendingPathComponent(".index-" + UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: temporary) }
        #if os(iOS)
        try data.write(to: temporary, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: temporary, options: .atomic)
        #endif
        try Self.protectFile(temporary)
        guard Darwin.rename(temporary.path, index.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
    static func validFilename(_ value: String) -> Bool {
        // By bytes: this names a local file, and a slash beside a combining mark still separates folders.
        // A direction control would save the file under a name that reads as another type.
        !value.isEmpty && !RemotePath.isDotName(value) && !RemotePath.hasSeparator(value) &&
        !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 || RemotePath.isDirectionControl($0) }
    }
    static func protectDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw OfflineFileError.invalidLibrary
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var directory = url; try directory.setResourceValues(values)
    }
    static func protectFile(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
    }
    static func fingerprint(_ url: URL, limit: Int, isCancelled: () -> Bool = { Task.isCancelled }) throws -> (Int, String) {
        if isCancelled() { throw CancellationError() }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw OfflineFileError.damaged }
        guard let size = attributes[.size] as? NSNumber, size.uint64Value <= UInt64(limit) else { throw OfflineFileError.damaged }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256(), count = 0
        while let data = try file.read(upToCount: 64 * 1_024), !data.isEmpty {
            if isCancelled() { throw CancellationError() }
            guard data.count <= limit - count else { throw OfflineFileError.damaged }
            count += data.count; hash.update(data: data)
        }
        return (count, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

private actor OfflineStores {
    static let shared = OfflineStores()
    var stores: [String: OfflineFileStore] = [:]
    func store(_ directory: URL) throws -> OfflineFileStore {
        // URL directory hints, resource values and Foundation's /private spelling can change
        // when the store creates its directory. See `LocalStoreKey`.
        let key = LocalStoreKey.path(of: directory)
        if let store = stores[key] { return store }
        let store = try OfflineFileStore(directory: URL(fileURLWithPath: key, isDirectory: true))
        stores[key] = store
        return store
    }
}

extension OfflineFileStore {
    public func librarySnapshot() -> OfflineLibrarySnapshot {
        OfflineLibrarySnapshot(files: snapshot(), folders: folderSnapshot())
    }

    /// List only. Saving always walks again, so this estimate cannot authorise a stale path.
    public func estimateUpdate(profile: ConnectionProfile, folder: OfflineFolderPin, service: any RemoteFileService) async throws -> OfflineUpdateEstimate {
        try Task.checkCancellation()
        guard operation == nil else { throw OfflineFileError.busy }
        guard folder.matches(profile, path: folder.path), folders.contains(folder) else { throw RemoteFileError.invalidPath }
        let ids = Set(folder.fileIDs), token = UUID()
        // The estimate never writes files. Give it its own unused staging path
        // so a shared cancellation drain can never clean the live library.
        let staging = directory.appendingPathComponent(".folder-staging").appendingPathComponent(token.uuidString)
        let worker = OfflineFolderDownload(directory: staging, profile: profile, path: folder.path,
            includeHidden: folder.includeHidden, service: (service as? CoalescingFileService)?.base ?? service,
            oldFiles: pins.filter { ids.contains($0.id) },
            fileLimit: fileLimit, byteLimit: storageLimit, countLimit: countLimit,
            limits: .init(), progress: { _ in })
        operation = token; folderWorker = worker; cancelled = false; refreshingID = folder.id
        do {
            let estimate = try await worker.estimate()
            try Task.checkCancellation()
            guard operation == token, !cancelled, folders.contains(folder) else { throw CancellationError() }
            finish(token)
            return estimate
        } catch {
            await worker.cancel()
            let drain = Task { await worker.cancelAndDrain(); self.finish(token) }
            if operation == token { draining = drain }
            throw error
        }
    }

    public func pinFolder(profile: ConnectionProfile, path: String, includeHidden: Bool = false,
                          incremental: Bool = false,
                          service: any RemoteFileService, operationID: UUID = UUID(),
                          limits: OfflineFolderLimits = .init(),
                          progress: @escaping OfflineFolderProgressHandler = { _ in }) async throws -> OfflineFolderPin {
        try Task.checkCancellation()
        guard operation == nil else { throw OfflineFileError.busy }
        guard OfflineFolderPin.validPath(path) else { throw RemoteFileError.invalidPath }
        let previous = folders.first { $0.matches(profile, path: path) }
        guard previous != nil || folders.count < Self.maximumFolders else { throw OfflineFileError.folderLimit("32 saved folders") }
        let replaced = Set(previous?.fileIDs ?? [])
        let remaining = pins.filter { !replaced.contains($0.id) }
        let used = remaining.reduce(0) { $0 + $1.byteCount }
        let stagingRoot = directory.appendingPathComponent(".folder-staging")
        try Self.protectDirectory(stagingRoot)
        let staging = stagingRoot.appendingPathComponent(operationID.uuidString)
        let worker = OfflineFolderDownload(directory: staging, profile: profile, path: path, includeHidden: includeHidden,
            service: (service as? CoalescingFileService)?.base ?? service, oldFiles: pins.filter { replaced.contains($0.id) },
            reuseFrom: incremental ? directory : nil, fileLimit: fileLimit, byteLimit: storageLimit - used, countLimit: countLimit - remaining.count,
            limits: limits, progress: progress)
        operation = operationID; folderWorker = worker; cancelled = false; refreshingID = previous?.id
        var moved: [URL] = []
        do {
            let prepared = try await worker.prepare()
            try Task.checkCancellation()
            guard operation == operationID, !cancelled else { throw CancellationError() }
            let retained = Set(pins.filter { replaced.contains($0.id) }.map(\.blobID))
            let live = Set(prepared.files.map(\.blobID))
            for pin in prepared.files {
                if retained.contains(pin.blobID) {
                    guard incremental, pins.contains(pin),
                          FileManager.default.fileExists(atPath: directory.appendingPathComponent(pin.blobID.uuidString)
                            .appendingPathComponent("original").path) else { throw OfflineFileError.damaged }
                    continue
                }
                let destination = directory.appendingPathComponent(pin.blobID.uuidString)
                try FileManager.default.moveItem(at: staging.appendingPathComponent(pin.blobID.uuidString), to: destination)
                moved.append(destination)
            }
            let name = RemotePath.name(of: path)
            let folder = OfflineFolderPin(id: previous?.id ?? UUID(), connectionID: profile.id, connectionName: profile.name,
                routeKey: OfflinePin.routeKey(profile), path: path, name: name.isEmpty ? "Root" : name, savedAt: Date(),
                includeHidden: includeHidden, directories: prepared.directories, fileIDs: prepared.files.map(\.id),
                skippedLinks: prepared.skippedLinks, skippedOtherEntries: prepared.skippedOtherEntries,
                skippedNames: prepared.skippedNames)
            // Re-read current metadata: another window may have removed a different pin while
            // this operation was suspended. Never resurrect it from the planning snapshot.
            let candidate = pins.filter { !replaced.contains($0.id) } + prepared.files
            let newFolders = folders.filter { $0.id != folder.id } + [folder]
            try Self.validateFolders(newFolders, pins: candidate)
            try Task.checkCancellation()
            try save(candidate, folders: newFolders)
            let retired = pins.filter { replaced.contains($0.id) }
            pins = candidate; folders = newFolders; moved = []
            publishChange()
            for pin in retired where !live.contains(pin.blobID) { try? FileManager.default.removeItem(at: directory.appendingPathComponent(pin.blobID.uuidString)) }
            await worker.cleanup()
            finish(operationID)
            return folder
        } catch {
            for url in moved { try? FileManager.default.removeItem(at: url) }
            await worker.cancel()
            let drain = Task { await worker.cancelAndDrain(); self.finish(operationID) }
            if operation == operationID { draining = drain }
            throw error
        }
    }

    public func removeFolder(_ id: UUID) async throws {
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        let members = Set(folder.fileIDs), retired = pins.filter { members.contains($0.id) }
        let candidate = pins.filter { !members.contains($0.id) }, newFolders = folders.filter { $0.id != id }
        try save(candidate, folders: newFolders)
        pins = candidate; folders = newFolders
        publishChange()
        if refreshingID == id { cancelled = true; await folderWorker?.cancel() }
        for pin in retired { try? FileManager.default.removeItem(at: directory.appendingPathComponent(pin.blobID.uuidString)) }
    }

    private static func validateFolders(_ folders: [OfflineFolderPin], pins: [OfflinePin]) throws {
        guard folders.count <= maximumFolders, Set(folders.map(\.id)).count == folders.count else { throw OfflineFileError.invalidLibrary }
        let files = Dictionary(uniqueKeysWithValues: pins.map { ($0.id, $0) })
        var owned = Set<UUID>(), routes = Set<Data>()
        for folder in folders {
            let dirs = Set(folder.directories.map { Data($0.utf8) })
            // Paths are judged as the version that saved them judged them; none of them names a local file.
            guard RemotePath.wasAcceptedAsPath(folder.path), !folder.name.isEmpty,
                  folder.routeKey.count == 64, folder.routeKey.allSatisfy({ $0.isHexDigit }),
                  folder.directories.count <= 256, dirs.count == folder.directories.count, dirs.contains(Data(folder.path.utf8)),
                  folder.skippedLinks >= 0, folder.skippedLinks <= 10_000,
                  folder.skippedOtherEntries >= 0, folder.skippedOtherEntries <= 10_000,
                  folder.skippedNames >= 0, folder.skippedNames <= 10_000,
                  routes.insert(Data((folder.routeKey + folder.path).utf8)).inserted else { throw OfflineFileError.invalidLibrary }
            for path in folder.directories {
                guard RemotePath.wasAcceptedAsPath(path), RemoteResourcePath.contains(path, in: folder.path),
                      path.utf8.elementsEqual(folder.path.utf8) || dirs.contains(Data(RemotePath.parent(of: path).utf8)) else {
                    throw OfflineFileError.invalidLibrary
                }
            }
            var paths = Set<Data>()
            for id in folder.fileIDs {
                guard owned.insert(id).inserted, let pin = files[id],
                      pin.connectionID == folder.connectionID, pin.routeKey == folder.routeKey,
                      RemoteResourcePath.contains(pin.path, in: folder.path),
                      dirs.contains(Data(RemotePath.parent(of: pin.path).utf8)),
                      paths.insert(Data(pin.path.utf8)).inserted else { throw OfflineFileError.invalidLibrary }
            }
        }
    }
}
