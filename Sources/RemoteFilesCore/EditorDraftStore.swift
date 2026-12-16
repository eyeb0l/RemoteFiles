import Foundation
import Crypto

/// Text typed into the editor and not yet saved to its server.
public struct EditorDraft: Codable, Equatable, Sendable {
    public var connectionID: UUID
    public var path: String
    public var text: String
    /// The server's copy the edits were made to, which a later save must still find there.
    public var baseVersion: RemoteFileVersion?
    public var keptAt: Date
    /// Earlier drafts had only a connection ID. A late write from another window can outlive a route change.
    public var routeKey: String?
    public init(connectionID: UUID, path: String, text: String, baseVersion: RemoteFileVersion?, keptAt: Date = .now,
                routeKey: String? = nil) {
        self.routeKey = routeKey
        self.connectionID = connectionID; self.path = path; self.text = text; self.baseVersion = baseVersion; self.keptAt = keptAt
    }

    /// Server and account identity for an absolute path. Display names, starting folders and SSH keys
    /// do not change which server file a path names; hosts, ports, accounts and bastions do.
    public static func routeKey(_ profile: ConnectionProfile) -> String {
        var parts = [profile.id.uuidString, profile.host.lowercased(), String(profile.port), profile.username]
        if let hop = profile.jumpHost {
            parts += ["jump", hop.host.lowercased(), String(hop.port), hop.username]
        }
        let data = (try? JSONEncoder().encode(parts)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Keeps unsaved edits on this device, so that the app being ended in the background doesn't lose them.
/// One protected file for each document; a draft goes when its edits are saved or discarded, when its
/// connection is removed, and at the latest when it is a month old.
public actor EditorDraftStore {
    private static let stores = SharedFileStores<EditorDraftStore>()
    public static func shared(directory: URL) -> EditorDraftStore {
        stores.store(at: directory) { EditorDraftStore(directory: $0) }
    }

    public static let limit = 24
    public static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    private let directory: URL
    private var pruned = false

    public init(directory: URL) { self.directory = directory }

    /// Named for its connection, so one connection's drafts can be found without reading any.
    private func file(_ connectionID: UUID, _ path: String) -> URL {
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(connectionID.uuidString)-\(digest).json")
    }

    public func keep(_ draft: EditorDraft) throws { prune(keeping: try write(draft)) }

    private func write(_ draft: EditorDraft) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = file(draft.connectionID, draft.path)
        let bytes = try JSONEncoder().encode(draft)
        #if os(iOS)
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        // iOS Data Protection is not supported by the macOS test host's filesystem.
        try bytes.write(to: url, options: .atomic)
        #endif
        // What was typed is not copied off the device with its backups.
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }

    public func draft(connectionID: UUID, path: String) -> EditorDraft? {
        if !pruned { prune(keeping: nil) }
        let url = file(connectionID, path)
        guard let data = try? Data(contentsOf: url), let draft = try? JSONDecoder().decode(EditorDraft.self, from: data),
              draft.connectionID == connectionID, draft.path.utf8.elementsEqual(path.utf8) else { return nil }
        return draft
    }

    public func draft(for profile: ConnectionProfile, path: String) -> EditorDraft? {
        guard let draft = draft(connectionID: profile.id, path: path),
              draft.routeKey == nil || draft.routeKey == EditorDraft.routeKey(profile) else { return nil }
        return draft
    }

    public func remove(connectionID: UUID, path: String) {
        try? FileManager.default.removeItem(at: file(connectionID, path))
    }

    /// Follows what a deletion or a move did on the server. A draft for something that has gone, or for
    /// anything under a folder that has, goes too: its path may later name another file, which must not
    /// be offered this one's text. The same holds for what a move was put in place of. A draft for
    /// something that moved is kept under where it went.
    public func follow(connectionID: UUID, gone: [String], moved: [(from: String, to: String)] = []) {
        guard !(gone.isEmpty && moved.isEmpty) else { return }
        let mine = files().filter { $0.lastPathComponent.hasPrefix(connectionID.uuidString + "-") }
        guard !mine.isEmpty else { return }
        let goneKeys = Set(gone.map(RemotePathKey.init)), replaced = Set(moved.map { RemotePathKey($0.to) })
        var destinations: [RemotePathKey: String] = [:]
        for move in moved { destinations[RemotePathKey(move.from)] = move.to }
        // Every draft is read before any is written, so that one moved to a path another was kept under
        // is never read back as that other's.
        var leaving: [URL] = [], arriving: [(from: URL, draft: EditorDraft)] = []
        for url in mine {
            guard let data = try? Data(contentsOf: url), var draft = try? JSONDecoder().decode(EditorDraft.self, from: data),
                  draft.connectionID == connectionID else { continue }
            for place in RemotePath.selfAndAncestors(of: draft.path) {
                let key = RemotePathKey(place)
                if goneKeys.contains(key) { leaving.append(url); break }
                if let destination = destinations[key] {
                    // What follows the moved item's own path is kept: a draft inside a moved folder moves with it.
                    draft.path = destination + String(decoding: draft.path.utf8.dropFirst(place.utf8.count), as: UTF8.self)
                    arriving.append((url, draft))
                    break
                }
                // Not moved away itself, and something else now has its name.
                if replaced.contains(key) { leaving.append(url); break }
            }
        }
        // Written under its new path before it leaves the old one. If that fails the draft stays where it
        // was: text that can still be found under a stale path is better than text that is gone.
        // Told apart by name: the folder's own listing and a path built here can spell one file two ways.
        //
        // In a chain of moves one draft's new file is another's old one. The one that is leaving that file
        // is written first, and if it could not be, nothing is written over it: both stay where they were.
        var written = Set<String>(), state = [Bool?](repeating: nil, count: arriving.count), visiting = Set<Int>()
        var holder: [String: Int] = [:]
        for (index, arrival) in arriving.enumerated() { holder[arrival.from.lastPathComponent] = index }
        func settle(_ index: Int) -> Bool {
            if let known = state[index] { return known }
            let target = file(connectionID, arriving[index].draft.path).lastPathComponent
            var clear = true
            // A ring of moves has no first: its drafts are all in hand, and the one that closes the ring
            // is written without waiting for the one it started from. Each is written once.
            if let other = holder[target], other != index, !visiting.contains(other) {
                visiting.insert(index)
                clear = settle(other)
                visiting.remove(index)
            }
            var moved = false
            if clear, let url = try? write(arriving[index].draft) {
                written.insert(url.lastPathComponent)
                leaving.append(arriving[index].from)
                moved = true
            }
            state[index] = moved
            return moved
        }
        for index in arriving.indices { _ = settle(index) }
        for url in leaving where !written.contains(url.lastPathComponent) { try? FileManager.default.removeItem(at: url) }
    }

    public func removeAll(connectionID: UUID) {
        for url in files() where url.lastPathComponent.hasPrefix(connectionID.uuidString + "-") { try? FileManager.default.removeItem(at: url) }
    }

    public func removeAll() {
        for url in files() { try? FileManager.default.removeItem(at: url) }
    }

    public var count: Int { files().count }

    private func files() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "json" }
    }

    /// Drops drafts past their age, then the oldest beyond the limit; never the one just kept.
    private func prune(keeping kept: URL?, now: Date = .now) {
        pruned = true
        var dated = files().map { url -> (url: URL, date: Date) in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
        }
        for item in dated where now.timeIntervalSince(item.date) > Self.maximumAge && item.url.lastPathComponent != kept?.lastPathComponent {
            try? FileManager.default.removeItem(at: item.url)
        }
        dated.removeAll { now.timeIntervalSince($0.date) > Self.maximumAge && $0.url.lastPathComponent != kept?.lastPathComponent }
        guard dated.count > Self.limit else { return }
        for item in dated.sorted(by: { $0.date < $1.date }).prefix(dated.count - Self.limit) where item.url.lastPathComponent != kept?.lastPathComponent {
            try? FileManager.default.removeItem(at: item.url)
        }
    }
}
