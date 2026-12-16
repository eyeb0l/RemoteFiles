#if os(iOS)
import SwiftUI
import RemoteFilesCore

enum EditorLines {
    static func starts(in text: String) -> [Int] {
        var result = [0], previousCR = false
        for (i, c) in text.utf16.enumerated() {
            if c == 10 && previousCR { result[result.count - 1] = i + 1 }
            else if c == 10 || c == 13 { result.append(i + 1) }
            previousCR = c == 13
        }
        return result
    }

    /// Trim identical edges first. Avoid quadratic diff work on unrelated large files.
    static func changes(server: String, draft: String) -> [String] {
        let old = server.components(separatedBy: "\n"), new = draft.components(separatedBy: "\n")
        var first = 0, end = 0
        while first < min(old.count, new.count), old[first].utf8.elementsEqual(new[first].utf8) { first += 1 }
        while first + end < min(old.count, new.count),
              old[old.count - end - 1].utf8.elementsEqual(new[new.count - end - 1].utf8) { end += 1 }
        let a = old.dropFirst(first).dropLast(end), b = new.dropFirst(first).dropLast(end)
        let removed: Set<Int>, added: Set<Int>
        if a.count + b.count <= 1_000 {
            let diff = b.map(RemotePathKey.init).difference(from: a.map(RemotePathKey.init))
            removed = Set(diff.removals.compactMap { if case .remove(let i, _, _) = $0 { first + i } else { nil } })
            added = Set(diff.insertions.compactMap { if case .insert(let i, _, _) = $0 { first + i } else { nil } })
        } else {
            removed = Set(a.indices.prefix(501)); added = Set(b.indices.prefix(501))
        }
        var changes = [String]()
        for i in first..<(max(old.count, new.count) - end) {
            if removed.contains(i) { changes.append("− \(i + 1)  " + old[i]) }
            if added.contains(i) { changes.append("+ \(i + 1)  " + new[i]) }
            if changes.count > 500 {
                changes.removeSubrange(500...)
                changes.append("Showing only the first 500 changed lines.")
                break
            }
        }
        return changes
    }

    struct Comparison: Sendable {
        let lines: [String]
        let bytes: Data
        let text: String
        let format: TextFileFormat
        let version: RemoteFileVersion
    }

    static func comparison(service: any RemoteFileService, profile: ConnectionProfile, entry: RemoteEntry,
                           draft: String) async throws -> Comparison {
        let (bytes, version) = try await service.readVerifiedSnapshot(profile: profile, entry: entry, limit: DocumentPolicy.previewByteLimit)
        let server = try safeText(bytes, filename: entry.name)
        let local = try safeText(Data(draft.utf8), filename: entry.name)
        return Comparison(lines: changes(server: server, draft: local), bytes: bytes, text: server,
                          format: TextFileFormat(data: bytes), version: version)
    }

    static func safeText(_ bytes: Data, filename: String) throws -> String {
        let text = try DocumentEditing.text(of: DocumentPolicy.decode(bytes, filename: filename), format: .init(data: bytes)).get()
        // Drafts can hold an unfinished key shorter than the reader's minimum
        // complete body. Don't send even these partial blocks to the diff.
        if text.contains("----"), text.range(of: "PRIVATE KEY", options: .caseInsensitive) != nil ||
            text.range(of: "SECRET KEY", options: .caseInsensitive) != nil {
            throw DocumentEditing.Refusal.hiddenKeys
        }
        return text
    }
}

struct EditorReview: View {
    let model: AppModel, profile: ConnectionProfile, entry: RemoteEntry, draft: String
    var canLoad: Bool = true
    let load: (EditorLines.Comparison) -> Void
    let replace: (RemoteFileVersion) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var comparison: EditorLines.Comparison?
    @State private var confirmingLoad = false
    private struct Read: Equatable {
        let foreground: Bool, revision: Int, generation: Int
    }
    private var read: Read {
        Read(foreground: model.isForeground, revision: model.sessionRevision, generation: model.listingGeneration(profile.id))
    }
    @State private var failure: String?
    var body: some View {
        NavigationStack {
            List {
                if let failure { Text(failure) }
                else if let comparison {
                    let lines = comparison.lines
                    Section("− Server   + Draft") {
                        if lines.isEmpty { Text("Both copies have the same text.") }
                        ForEach(lines.indices, id: \.self) { i in
                            Text(verbatim: lines[i]).font(.system(.footnote, design: .monospaced))
                        }
                    }
                    Button("Load Server Copy") { confirmingLoad = true }
                        .disabled(!canLoad || !model.canEditFiles)
                        .confirmationDialog("Discard this draft and load the compared server copy?", isPresented: $confirmingLoad,
                                            titleVisibility: .visible) {
                            Button("Discard Draft and Load", role: .destructive) { load(comparison) }
                            Button("Cancel", role: .cancel) {}
                        }
                    Button("Replace Server Copy", role: .destructive) { replace(comparison.version) }
                        .disabled(!canLoad || !model.canEditFiles)
                } else { ProgressView("Reading current server copy…") }
            }
            .navigationTitle("Compare Changes").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Keep Editing") { dismiss() } } }
            .task(id: read) {
                comparison = nil; confirmingLoad = false; failure = nil
                let request = read
                guard request.foreground else { return }
                guard model.profile(profile.id) == profile else {
                    failure = "This connection changed. Close the editor and reopen the file."
                    return
                }
                do {
                    let result = try await EditorLines.comparison(service: model.searchService, profile: profile,
                                                                  entry: entry, draft: draft)
                    guard !Task.isCancelled, request == read else { return }
                    guard model.profile(profile.id) == profile else {
                        failure = "This connection changed. Close the editor and reopen the file."
                        return
                    }
                    comparison = result
                } catch {
                    guard !Task.isCancelled else { return }
                    failure = (error as? DocumentEditing.Refusal)?.explanation ?? error.localizedDescription
                    if model.isSecurityError(error) { dismiss(); model.handle(error, profile: profile) }
                }
            }
        }
    }
}

struct EditorPreview: View {
    let text: String, filename: String
    @State private var safe: String?
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Group {
                if let safe { DocumentContentView(text: safe, markdown: true, source: false, filename: filename) }
                else if failed { Text("This draft can’t be previewed safely.") }
                else { ProgressView() }
            }
            .navigationTitle("Markdown Preview").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task {
                safe = await Task.detached { try? EditorLines.safeText(Data(text.utf8), filename: filename) }.value
                failed = safe == nil
            }
        }
    }
}
#endif
