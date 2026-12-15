#if os(iOS)
import Foundation
import RemoteFilesCore

/// One in-memory index per library. Load when the first window opens, before SwiftUI
/// constructs a folder. The ordered pairs on disk are oldest change first.
@MainActor final class FolderSortStore {
    static let limit = 200
    private static let stores = SharedFileStores<FolderSortStore>()
    private static let legacyKey = "folderSortOrders-v1"
    static func shared(directory: URL, preferences: UserDefaults) -> FolderSortStore {
        stores.store(at: directory.appendingPathComponent("folder-sort-orders-v1.json")) {
            FolderSortStore(file: $0, preferences: preferences)
        }
    }

    private let file: URL
    private let preferences: UserDefaults
    private var migrating: UserDefaults?
    private var loaded = false
    private(set) var entries: [[String]] = []
    private var orders: [String: FolderSortOrder] = [:]
    private var writer: Task<Void, Never>?

    private init(file: URL, preferences: UserDefaults) {
        self.file = file
        self.preferences = preferences
        loadIfNeeded()
    }

    /// Retries reading an existing protected file if it was unreadable when first opened (for example
    /// while the device was locked). Never overwrites an existing file that could not be read.
    private func loadIfNeeded() {
        guard !loaded else { return }
        let legacy = preferences.array(forKey: Self.legacyKey)
        if FileManager.default.fileExists(atPath: file.path) {
            let data: Data
            do { data = try Data(contentsOf: file) } catch { return }
            loaded = true
            if let pairs = try? JSONDecoder().decode([[String]].self, from: data) {
                index(pairs)
            }
            if legacy != nil { preferences.removeObject(forKey: Self.legacyKey) }
        } else {
            loaded = true
            if let legacy {
                index(legacy as? [[String]] ?? [])
                migrating = preferences
                save()
            }
        }
    }

    func order(for key: String) -> FolderSortOrder {
        loadIfNeeded()
        return orders[key] ?? .name
    }
    func allEntries() -> [[String]] {
        loadIfNeeded()
        return entries
    }
    func set(_ order: FolderSortOrder, for key: String) {
        loadIfNeeded()
        guard loaded else { return }
        var pairs = entries.filter { $0[0] != key }
        if order != .name { pairs.append([key, order.rawValue]) }
        index(pairs)
        save()
    }
    func remove(connectionID: UUID) {
        loadIfNeeded()
        guard loaded else { return }
        let kept = entries.filter { !$0[0].hasPrefix(connectionID.uuidString + "|") }
        guard kept.count != entries.count else { return }
        index(kept)
        save()
    }
    private func index(_ pairs: [[String]]) {
        entries = Array(pairs.filter { $0.count == 2 }.suffix(Self.limit))
        orders.removeAll(keepingCapacity: true)
        for pair in entries { orders[pair[0]] = FolderSortOrder(rawValue: pair[1]) }
    }

    /// Keep this store alive until the last snapshot lands, even if every window closes.
    /// Changes during a write are coalesced into the next snapshot.
    private func save() {
        guard writer == nil else { return }
        writer = Task {
            while true {
                let snapshot = entries
                let saved = await Task.detached(priority: .utility) { [file] in
                    Self.write(snapshot, to: file)
                }.value
                if saved, let migrating {
                    migrating.removeObject(forKey: Self.legacyKey)
                    self.migrating = nil
                }
                if entries == snapshot { break }
            }
            writer = nil
        }
    }
    func flush() async { await writer?.value }

    private nonisolated static func write(_ entries: [[String]], to file: URL) -> Bool {
        guard !entries.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return !FileManager.default.fileExists(atPath: file.path)
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bytes = try JSONEncoder().encode(entries)
            try bytes.write(to: file, options: [.atomic, .completeFileProtection])
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            var url = file
            try url.setResourceValues(values)
            return true
        } catch { return false }
    }
}
#endif
