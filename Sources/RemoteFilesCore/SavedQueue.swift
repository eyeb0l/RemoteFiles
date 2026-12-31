import Foundation

/// What is saved of a transfer queue: its items, and a count that rises with every save.
struct SavedQueue<Item: Codable & Sendable>: Codable, Sendable {
    var revision: UInt64
    var items: [Item]
}

/// Encodes a queue as `JSONEncoder` would, keeping each item's bytes for the next save. A queue is saved at every
/// change and most change one item, so encoding all of a long list each time took nearly all of a save.
/// Not safe to use from two threads at once: a queue uses its own only where it writes its list.
final class SavedQueueEncoder<Item: Codable & Sendable & Equatable & Identifiable>: @unchecked Sendable {
    private var encoded: [Item.ID: (item: Item, bytes: Data)] = [:]

    func encode(_ queue: SavedQueue<Item>) throws -> Data {
        let encoder = JSONEncoder()
        var current: [Item.ID: (item: Item, bytes: Data)] = [:]
        current.reserveCapacity(queue.items.count)
        var list = Data("{\"revision\":\(queue.revision),\"items\":[".utf8)
        for (index, item) in queue.items.enumerated() {
            let bytes: Data
            if let kept = encoded[item.id], kept.item == item { bytes = kept.bytes } else { bytes = try encoder.encode(item) }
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

    /// Returns what went wrong, or nil once the list is saved.
    func write(_ queue: SavedQueue<Item>, encode: (SavedQueue<Item>) throws -> Data = { try JSONEncoder().encode($0) },
               using writeList: (Data, URL) throws -> Void) -> String? {
        writeSnapshot(queue, encode: encode, using: writeList).error
    }

    /// A protected fallback still needs a later primary save, but already survives a relaunch.
    func writeSnapshot(_ queue: SavedQueue<Item>, encode: (SavedQueue<Item>) throws -> Data,
                       using writeList: (Data, URL) throws -> Void) -> (error: String?, stored: Bool) {
        let bytes: Data
        do { bytes = try encode(queue) } catch { return (error.localizedDescription, false) }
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
                return (primaryError, true)
            } catch {
                return (primaryError, false)
            }
        }
    }
}
