import Darwin
import Foundation
#if REMOTEFILES_SFTP_BENCHMARK
import os
#endif

/// What is saved of a transfer queue: its items, and a count that rises with every save.
struct SavedQueue<Item: Codable & Sendable>: Codable, Sendable {
    var revision: UInt64
    var items: [Item]
}

/// Encodes a queue as `JSONEncoder` would, keeping each item's bytes for the next save. A queue is saved at every
/// change and most change one item, so encoding all of a long list each time took nearly all of a save.
/// Not safe to use from two threads at once: a queue uses its own only where it writes its list.
final class SavedQueueEncoder<Item: Codable & Sendable & Identifiable>: @unchecked Sendable {
    private var encoded: [Item.ID: (item: Item, bytes: Data)] = [:]

    func encode(_ queue: SavedQueue<Item>) throws -> Data where Item: Equatable {
        try encode(queue, unchanged: ==)
    }

    /// Compare only successive snapshots of the same ID.
    func encode(_ queue: SavedQueue<Item>, unchanged: (Item, Item) -> Bool) throws -> Data {
        let encoder = JSONEncoder()
        var current: [Item.ID: (item: Item, bytes: Data)] = [:]
        current.reserveCapacity(queue.items.count)
        var list = Data("{\"revision\":\(queue.revision),\"items\":[".utf8)
        for (index, item) in queue.items.enumerated() {
            let bytes: Data
            if let kept = encoded[item.id], unchanged(kept.item, item) { bytes = kept.bytes } else { bytes = try encoder.encode(item) }
            current[item.id] = (item, bytes)
            if index > 0 { list.append(UInt8(ascii: ",")) }
            list.append(bytes)
        }
        list.append(contentsOf: "]}".utf8)
        encoded = current // Only what is still in the queue.
        return list
    }
}

/// Where a queue is saved: its list, and the copy written beside it when the list couldn't be saved.
/// Whichever was saved later is the one to open, and each says which that is by its count: their dates
/// can't, since a copy may outlive the save that should have removed it and a clock may be set back.
struct SavedQueueFiles<Item: Codable & Sendable>: Sendable {
    let list: URL, unsaved: URL
    let limit: Int
    /// Thrown for a list longer than `limit` bytes.
    let tooLarge: any Error

    /// A copy that is there and can't be read, as on a locked device, leaves unknown which file is the later,
    /// so this throws and nothing is opened: opening the older would sweep the files only the newer knows of,
    /// and then be saved over it.
    func open() throws -> SavedQueue<Item> {
        let saved = try read(list)
        let beside: SavedQueue<Item>?
        do { beside = try read(unsaved) }
        // Written whole or not at all, so one that doesn't parse is nothing this wrote, and says nothing.
        catch is DecodingError { beside = nil }
        guard let saved else { return beside ?? .init(revision: 0, items: []) }
        if let beside, beside.revision > saved.revision { return beside }
        return saved
    }

    /// Nil only if there is no such file: one that is there and can't be looked at or read throws, so that
    /// it is never taken for absent. A bare list, saved before saves were counted, is older than any counted one.
    func read(_ url: URL) throws -> SavedQueue<Item>? {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        guard let size = attributes[.size] as? NSNumber, size.uint64Value <= limit else { throw tooLarge }
        let bytes = try Data(contentsOf: url)
        guard bytes.count <= limit else { throw tooLarge }
        if let saved = try? JSONDecoder().decode(SavedQueue<Item>.self, from: bytes) { return saved }
        return .init(revision: 0, items: try JSONDecoder().decode([Item].self, from: bytes))
    }

    /// Force the saved list to storage before deleting something only it says is finished with.
    /// The copy beside it comes first: a save that removes it has already replaced the list.
    func flush() throws {
        func sync(_ url: URL) throws {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        var beside = false
        do { try sync(unsaved); beside = true } catch let error as POSIXError where error.code == .ENOENT {}
        // The first save of all may have reached only the copy.
        do { try sync(list) } catch let error as POSIXError where error.code == .ENOENT && beside {}
        try sync(list.deletingLastPathComponent())
    }

    /// Returns what went wrong, or nil once the list is saved.
    func write(_ queue: SavedQueue<Item>, encode: (SavedQueue<Item>) throws -> Data = { try JSONEncoder().encode($0) },
               using writeList: (Data, URL) throws -> Void) -> String? {
        writeSnapshot(queue, encode: encode, using: writeList).error
    }

    /// A protected fallback still needs a later primary save, but already survives a relaunch.
    func writeSnapshot(_ queue: SavedQueue<Item>, encode: (SavedQueue<Item>) throws -> Data,
                       using writeList: (Data, URL) throws -> Void) -> (error: String?, stored: Bool) {
        #if REMOTEFILES_SFTP_BENCHMARK
        var sample = QueuePersistenceMetrics.begin(Item.self, rows: queue.items.count)
        defer { sample?.finish() }
        #endif
        let bytes: Data
        do { bytes = try encode(queue) } catch { return (error.localizedDescription, false) }
        #if REMOTEFILES_SFTP_BENCHMARK
        sample?.encoded(bytes.count)
        #endif
        do {
            try writeList(bytes, list)
            try? FileManager.default.removeItem(at: unsaved)
            return (nil, true)
        } catch {
            // The list can't be rewritten while the device is locked, and a transfer can finish then. This file may be
            // created while locked and is as closed once written. The next launch opens it if its count is the higher;
            // the next save removes it, and if that removal fails its count is by then the lower.
            // If this write fails too, as on a full disk, the change is in memory only until a save succeeds.
            let primaryError = error.localizedDescription
            do {
                try bytes.write(to: unsaved, options: [.atomic, .protectedUnlessOpen])
                #if REMOTEFILES_SFTP_BENCHMARK
                sample?.fallback = true
                #endif
                return (primaryError, true)
            } catch {
                #if REMOTEFILES_SFTP_BENCHMARK
                sample?.fallback = false
                #endif
                return (primaryError, false)
            }
        }
    }
}

#if REMOTEFILES_SFTP_BENCHMARK
/// Process-wide. Measure one scenario at a time, from just before enqueue until the queue drains.
/// A write is a successful logical replacement of a manifest, including a successful fallback.
/// Times cover this function's work, excluding a caller's wait for its turn on the serial writer.
enum QueuePersistenceMetrics {
    struct Totals: Codable, Sendable {
        var saves = 0, rows = 0, writes = 0, bytes = 0, maxBytes = 0
        var encodingFailures = 0, writeFailures = 0, fallbackWrites = 0, fallbackFailures = 0, inFlight = 0
        var encodingNS: UInt64 = 0, totalNS: UInt64 = 0, maxSaveNS: UInt64 = 0
    }
    struct Snapshot: Codable, Sendable {
        var downloads = Totals(), transfers = Totals()
    }
    private struct Window: Sendable {
        var generation: UInt64 = 0
        var current: Snapshot?
    }
    private static let window = OSAllocatedUnfairLock(initialState: Window())

    static func start() {
        window.withLock { $0.generation &+= 1; $0.current = Snapshot() }
    }
    static func snapshot() -> Snapshot { window.withLock { $0.current ?? Snapshot() } }
    @discardableResult static func stop() -> Snapshot {
        window.withLock { state in
            defer { state.current = nil }
            return state.current ?? Snapshot()
        }
    }

    fileprivate static func begin(_ type: Any.Type, rows: Int) -> Save? {
        let download = type == ManagedDownload.self
        guard download || type == ManagedTransfer.self else { return nil }
        return window.withLock { state in
            guard state.current != nil else { return nil }
            if download { state.current?.downloads.inFlight += 1 } else { state.current?.transfers.inFlight += 1 }
            return Save(generation: state.generation, download: download, rows: rows)
        }
    }

    fileprivate struct Save: Sendable {
        let generation: UInt64, download: Bool, rows: Int
        let start = DispatchTime.now().uptimeNanoseconds
        var encodingEnd: UInt64?, bytes = 0, fallback: Bool?

        mutating func encoded(_ count: Int) {
            encodingEnd = DispatchTime.now().uptimeNanoseconds
            bytes = count
        }
        func finish() {
            let end = DispatchTime.now().uptimeNanoseconds
            window.withLock { state in
                // A late completion must never contribute to the next scenario.
                guard state.generation == generation, let current = state.current else { return }
                var totals = download ? current.downloads : current.transfers
                totals.inFlight -= 1
                totals.saves += 1
                totals.rows += rows
                totals.encodingNS += (encodingEnd ?? end) - start
                totals.totalNS += end - start
                totals.maxSaveNS = max(totals.maxSaveNS, end - start)
                if encodingEnd == nil { totals.encodingFailures += 1 }
                if let fallback {
                    totals.writeFailures += 1
                    if fallback { totals.fallbackWrites += 1 } else { totals.fallbackFailures += 1 }
                }
                if encodingEnd != nil && fallback != false {
                    totals.writes += 1
                    totals.bytes += bytes
                    totals.maxBytes = max(totals.maxBytes, bytes)
                }
                if download { state.current?.downloads = totals } else { state.current?.transfers = totals }
            }
        }
    }
}
#endif
