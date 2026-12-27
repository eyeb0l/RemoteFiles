#if os(iOS)
import SwiftUI
import RemoteFilesCore

/// Never decode an arbitrary suffix. It may start inside a key. Each refresh
/// reads a single bounded original, checks it, then discards the bytes.
struct LogWindow: Sendable {
    static let limit = 8 * 1_024 * 1_024
    static func supports(_ name: String) -> Bool { ["log", "jsonl", "ndjson"].contains((name as NSString).pathExtension.lowercased()) }
    private let text: String
    init(_ data: Data) throws {
        guard data.count <= Self.limit else { throw RemoteFileError.tooLarge(Self.limit) }
        guard case .text(let text, _, 0) = DocumentPolicy.decode(data, filename: "output.log", maxBytes: Self.limit) else {
            throw RemoteFileError.unavailable("This snapshot is empty, contains private keys or isn’t readable UTF-8.")
        }
        // A rotated file can itself start in the middle of a key. Refuse
        // orphaned delimiters, private sections and leading encoded fragments.
        // Indentation, line wrapping and blank lines survive rotation. Check all
        // leading encoded lines within the snapshot, even after a long indent.
        var run = 0, wrapped = 0, padding = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                if CharacterSet.newlines.contains(scalar) {
                    if run >= 4 { wrapped += run }
                    run = 0; padding = false
                } else if run > 0 { padding = true }
                continue
            }
            let byte = scalar.value
            guard !padding, (65...90).contains(byte) || (97...122).contains(byte) ||
                (48...57).contains(byte) || byte == 43 || byte == 47 || byte == 61 else { break }
            run += 1
            if wrapped + run >= 32 { break }
        }
        guard wrapped + run < 32, !PrivateKeyRedaction.hasKeyMarker(text), !["Private-Lines:", "Private-MAC:"].contains(where: {
            text.range(of: $0, options: .caseInsensitive) != nil
        }) else { throw RemoteFileError.unavailable("The log may contain key material. Preview is unavailable.") }
        self.text = text
    }
    func tail(_ count: Int) -> (text: String, earlier: Bool) {
        var start = text.endIndex, lines = 0
        if text.last?.isNewline == true { start = text.index(before: start) }
        while start > text.startIndex {
            let previous = text.index(before: start)
            if text[previous].isNewline {
                lines += 1
                if lines >= count { break }
            }
            start = previous
        }
        return (String(text[start...]), start > text.startIndex)
    }

    /// Whether the last lines can be offered at all: every byte has to be checked, so a larger log can't be opened.
    static func canRead(_ entry: RemoteEntry) -> Bool {
        supports(entry.name) && entry.navigationRoot == nil && (entry.size ?? 0) <= UInt64(limit)
    }

    /// A log may be written to while it is read, so unlike a comparison this doesn't ask for one unchanging
    /// version: only the bytes checked are ever shown.
    static func read(service: any RemoteFileService, profile: ConnectionProfile, entry: RemoteEntry) async throws -> Self {
        guard supports(entry.name), entry.navigationRoot == nil else { throw RemoteFileError.unsupportedFile }
        let opened = try await service.readVersionedSearchFile(profile: profile, path: entry.path, canonicalRoot: entry.selectionRoot, limit: limit)
        try Task.checkCancellation()
        return try Self(opened.data)
    }
}

struct LogViewer: View {
    let model: AppModel, profile: ConnectionProfile, entry: RemoteEntry
    @Environment(\.dismiss) private var dismiss
    @State private var window: LogWindow?
    @State private var count = 200
    @State private var refresh = 0
    @State private var loads = 0
    @State private var failure: String?
    @State private var follow = false
    @State private var output = ""
    @State private var earlier = false
    var body: some View {
        NavigationStack {
            VStack {
                if let failure { Text(failure).padding() }
                else if window == nil { ProgressView("Checking log…") }
                else {
                    if earlier { Button("Load Earlier Lines") { count += 200; follow = false } }
                    DocumentContentView(text: output, markdown: false, source: true, filename: entry.name)
                        .id(count)
                }
            }
            .navigationTitle("Log · Read Only").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem { Button("Refresh", systemImage: "arrow.clockwise") { refresh += 1 } }
                ToolbarItem { Toggle("Follow", isOn: $follow).disabled(window == nil) }
            }
            .task(id: "\(refresh)-\(model.isForeground)-\(model.sessionRevision)") {
                // While following, the lines on screen stay until newer ones have been checked.
                if !follow || !model.isForeground { window = nil; output = ""; count = 200 }
                failure = nil
                guard model.isForeground else { follow = false; return }
                let generation = model.listingGeneration(profile.id)
                do {
                    let value = try await LogWindow.read(service: model.searchService, profile: profile, entry: entry)
                    guard !Task.isCancelled, generation == model.listingGeneration(profile.id) else { return }
                    window = value; loads += 1
                } catch {
                    guard !Task.isCancelled else { return }
                    follow = false; failure = error.localizedDescription
                    if model.isSecurityError(error) { dismiss(); model.handle(error, profile: profile) }
                }
            }
            .task(id: "\(window != nil)-\(loads)-\(count)-\(follow)") {
                guard let window else { return }
                let lines = count
                let tail = await Task.detached { window.tail(lines) }.value
                guard !Task.isCancelled else { return }
                output = tail.text; earlier = tail.earlier
                if follow {
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    if model.isForeground { refresh += 1 }
                }
            }
        }
    }
}
#endif
