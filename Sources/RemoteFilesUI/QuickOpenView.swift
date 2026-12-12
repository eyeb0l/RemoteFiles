#if os(iOS)
import SwiftUI
import RemoteFilesCore

/// A value snapshot of names only. No connection or file service reaches the matcher.
struct QuickOpenSources: Sendable {
    let locations: [(UUID, RemoteEntry)]
    let folders: [(UUID, FolderListing)]
    let pins: [OfflinePin]
    struct Hit: Identifiable, Sendable {
        struct ID: Hashable { let server: UUID, path: RemotePathKey, pin: UUID? }
        let server: UUID, entry: RemoteEntry, pin: OfflinePin?
        var id: ID { ID(server: server, path: RemotePathKey(entry.path), pin: pin?.id) }
    }
    func matches(_ query: String, hidden: Bool) throws -> [Hit] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let terms = words.map { word -> (String, [UInt8]?) in
            let ascii = word.utf8.allSatisfy { (32...126).contains($0) }
            return (word, ascii ? Array(word.lowercased().utf8) : nil)
        }
        var seen = Set<Hit.ID>(), hits: [Hit] = [], approximate: [Hit] = []
        let short = words.count == 1 && (3...40).contains(query.utf8.count) ? Array(query.lowercased()) : []
        let shortBytes = short.isEmpty ? nil : terms.first?.1
        func fuzzy(_ name: String) -> Bool {
            guard !short.isEmpty, approximate.count < 20 else { return false }
            // Typical filenames are ASCII. Avoid allocating a lowercase string
            // and walking grapheme clusters for each row of a large listing.
            if let shortBytes {
                var offset = 0, ascii = true
                for byte in name.utf8 {
                    guard byte < 128 else { ascii = false; break }
                    if offset < shortBytes.count,
                       ((65...90).contains(byte) ? byte + 32 : byte) == shortBytes[offset] {
                        offset += 1
                    }
                }
                if ascii { return offset == shortBytes.count }
            }
            var i = 0
            for c in name.lowercased() where c == short[i] {
                i += 1
                if i == short.count { return true }
            }
            return false
        }
        func add(_ server: UUID, _ entry: RemoteEntry, pin: OfflinePin? = nil) {
            guard entry.kind == .file || entry.kind == .directory else { return }
            let exact = terms.allSatisfy { word, needle in
                if let needle, FolderFilter.cannotContain(needle, in: entry.path, caseSensitive: false) { return false }
                return entry.path.localizedStandardContains(word)
            }
            guard exact || fuzzy(entry.name),
                  hidden || !RemotePath.components(of: entry.path).contains(where: RemotePath.isHidden) else { return }
            let hit = Hit(server: server, entry: entry, pin: pin)
            guard seen.insert(hit.id).inserted else { return }
            if exact { hits.append(hit) } else { approximate.append(hit) }
        }
        for (id, entry) in locations {
            try Task.checkCancellation()
            add(id, entry)
            if hits.count == 100 { return hits }
        }
        for pin in pins {
            try Task.checkCancellation()
            add(pin.connectionID, .init(name: pin.filename, path: pin.path, kind: .file), pin: pin)
            if hits.count == 100 { return hits }
        }
        for (id, folder) in folders {
            for row in folder.rows {
                try Task.checkCancellation()
                add(id, row.entry)
                if hits.count >= 100 { break }
            }
            if hits.count >= 100 { break }
        }
        return hits + approximate.prefix(max(0, 100 - hits.count))
    }
}

struct QuickOpenView: View {
    let model: AppModel
    @State private var query = ""
    @State private var server: UUID?
    @State private var hidden = false
    @State private var hits: [QuickOpenSources.Hit] = []
    @State private var completed: Request?
    @State private var submitted: Request?
    @State private var resolving = false
    @State private var pathTask: Task<Void, Never>?
    @State private var error: String?
    @FocusState private var focus: Bool
    struct Request: Equatable {
        let query: RemotePathKey, hidden: Bool, revision: Int, foreground: Bool
    }
    private var request: Request { .init(query: RemotePathKey(query), hidden: hidden, revision: model.sessionRevision, foreground: model.isForeground) }
    private var absolute: Bool { RemotePath.isAbsolute(query) }
    private var allowsPath: Bool {
        server != nil && (hidden || !RemotePath.components(of: query).contains(where: RemotePath.isHidden))
    }
    var body: some View {
        List {
            TextField("File name or absolute path", text: $query)
                .textInputAutocapitalization(.never).autocorrectionDisabled().focused($focus)
                .submitLabel(.go).onSubmit {
                    if absolute { resolve() }
                    else if completed == request {
                        if let first = hits.first { open(first) }
                    } else { submitted = request }
                }
            if absolute {
                Picker("Server", selection: $server) {
                    Text("Choose a server").tag(UUID?.none)
                    ForEach(model.metadata.connections) { profile in Text(profile.name).tag(Optional(profile.id)) }
                }
                Button("Open Path") { resolve() }.disabled(!allowsPath || resolving)
                if resolving { ProgressView("Opening…") }
                if let error { Text(error).foregroundStyle(.secondary) }
            } else if completed == request {
                if hits.isEmpty { Text("No local matches").foregroundStyle(.secondary) }
                ForEach(hits) { hit in
                    Button { open(hit) } label: {
                        VStack(alignment: .leading) {
                            Text(RemotePath.displayName(hit.entry.name))
                            Text((hit.pin?.connectionName ?? model.profile(hit.server)?.name ?? "Server")
                                + " · " + RemotePath.parent(of: hit.entry.path)).font(.caption).foregroundStyle(.secondary)
                            if let pin = hit.pin { Text("Offline · \(pin.savedAt.formatted())").font(.caption) }
                        }
                    }.buttonStyle(.plain)
                    .accessibilityIdentifier("quick-open-result")
                }
            } else { ProgressView("Searching…") }
        }
        .navigationTitle("Quick Open").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.sheet = nil } }
            ToolbarItem { Menu("Options", systemImage: "ellipsis") { Toggle("Show Hidden Files", isOn: $hidden) } }
        }
        .onAppear { focus = true }
        .onDisappear { pathTask?.cancel() }
        .onChange(of: request) { _, new in
            pathTask?.cancel()
            if new != submitted { submitted = nil }
        }
        .onChange(of: server) { pathTask?.cancel() }
        .task(id: request) {
            hits = []; error = nil; completed = nil
            guard !absolute, model.isForeground else { return }
            let source = model.quickOpenSources(), work = request
            let worker = Task.detached { try source.matches(work.query.path, hidden: work.hidden) }
            let result = await withTaskCancellationHandler { try? await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, work == request, let result else { return }
            hits = result; completed = work
            if submitted == work, let first = result.first { submitted = nil; open(first) }
            else { submitted = nil }
        }
    }
    private func open(_ hit: QuickOpenSources.Hit) {
        guard completed == request, model.isForeground else { return }
        if let pin = hit.pin {
            model.openOfflineCopy(pin)
        } else if model.profile(hit.server) != nil {
            model.sheet = nil
            model.quickOpen(hit.entry.kind == .directory ? .folder(hit.server, hit.entry.path) : .file(hit.server, hit.entry))
        }
    }
    private func resolve() {
        guard !resolving, model.isForeground, allowsPath, let server, let profile = model.profile(server) else { return }
        let work = request
        resolving = true
        pathTask = Task {
            defer { resolving = false }
            do {
                let entry = try await model.service.resolveEntry(profile: profile, path: work.query.path)
                guard !Task.isCancelled, case .quickOpen = model.sheet, work == request, self.server == server, model.profile(server) == profile else { return }
                guard entry.kind == .directory || entry.kind == .file else { throw RemoteFileError.unsupportedFile }
                model.sheet = nil
                model.quickOpen(entry.kind == .directory ? .folder(server, entry.path) : .file(server, entry))
            } catch {
                guard !Task.isCancelled, case .quickOpen = model.sheet, work == request, self.server == server else { return }
                self.error = error.localizedDescription
                model.handle(error, profile: profile)
            }
        }
    }
}
#endif
