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
    /// A listed folder whose own path has a character outside ASCII, so that no path below it can be ruled out
    /// by its bytes. Foundation is asked about the folder once instead. A word without a slash that the folder
    /// lacks can only be in a row's name: a match can't reach across the slash between them.
    private struct ParentFolder {
        let prefix: String
        /// The words the folder lacks, as bytes for `FolderFilter.cannotContain`.
        let absent: [[UInt8]]
        init?(_ path: String, terms: [(word: String, needle: [UInt8]?)]) {
            guard path.utf8.contains(where: { $0 >= 0x80 }) else { return nil }
            let prefix = RemotePath.childPrefix(of: path)
            self.prefix = prefix
            absent = terms.compactMap { word, needle in
                word.utf8.contains(0x2F) || prefix.localizedStandardContains(word) ? nil : needle
            }
            if absent.isEmpty { return nil }
        }
        func isParent(of entry: RemoteEntry) -> Bool {
            let path = entry.path.utf8, name = entry.name.utf8
            return path.count == prefix.utf8.count + name.count && path.starts(with: prefix.utf8)
                && path.dropFirst(prefix.utf8.count).elementsEqual(name)
        }
    }
    func matches(_ query: String, hidden: Bool) throws -> [Hit] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let terms = words.map { word -> (word: String, needle: [UInt8]?) in
            let ascii = word.utf8.allSatisfy { (32...126).contains($0) }
            return (word, ascii ? Array(word.lowercased().utf8) : nil)
        }
        var seen = Set<Hit.ID>(), hits: [Hit] = [], approximate: [Hit] = []
        let short = words.count == 1 && (3...40).contains(query.utf8.count) ? Array(query.lowercased()) : []
        func fuzzy(_ name: String) -> Bool {
            guard !short.isEmpty, approximate.count < 20 else { return false }
            var i = 0
            for c in name.lowercased() where c == short[i] {
                i += 1
                if i == short.count { return true }
            }
            return false
        }
        func lacks(_ text: String, _ needle: [UInt8]) -> Bool { FolderFilter.cannotContain(needle, in: text, caseSensitive: false) }
        // Every word gets its cheap test before any word is put to Foundation, so a common word typed first
        // costs nothing on the rows a later word rules out.
        func add(_ server: UUID, _ entry: RemoteEntry, pin: OfflinePin? = nil, folder: ParentFolder? = nil) {
            guard entry.kind == .file || entry.kind == .directory else { return }
            let exact = !terms.contains { _, needle in needle.map { lacks(entry.path, $0) } ?? false }
                && !(folder.map { $0.isParent(of: entry) && $0.absent.contains { lacks(entry.name, $0) } } ?? false)
                && terms.allSatisfy { word, _ in entry.path.localizedStandardContains(word) }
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
            let parent = ParentFolder(folder.path, terms: terms)
            for row in folder.rows {
                try Task.checkCancellation()
                add(id, row.entry, folder: parent)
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
    @State private var selectedIndex = 0
    @State private var keyboardSelection = false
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
    static func defaultServer(active: UUID?, connections: [ConnectionProfile]) -> UUID? {
        if let active, connections.contains(where: { $0.id == active }) { return active }
        return connections.count == 1 ? connections.first?.id : nil
    }
    private func submit() {
        if absolute { resolve() }
        else if completed != request { submitted = request }
        else if hits.indices.contains(selectedIndex) { open(hits[selectedIndex]) }
    }
    private func move(_ delta: Int) {
        guard completed == request, !absolute, !hits.isEmpty else { return }
        keyboardSelection = true
        selectedIndex = min(max(0, selectedIndex + delta), hits.count - 1)
    }
    var body: some View {
        VStack(spacing: 0) {
            TextField("File name or absolute path", text: $query)
                .textInputAutocapitalization(.never).autocorrectionDisabled().focused($focus)
                .submitLabel(.go).onSubmit(submit)
                .textFieldStyle(.roundedBorder).padding(.horizontal).padding(.vertical, 8)
            ScrollViewReader { scroll in
                List {
                    if absolute {
                        Picker("Server", selection: $server) {
                            Text("Choose a server").tag(UUID?.none)
                            ForEach(model.metadata.connections) { profile in Text(profile.name).tag(Optional(profile.id)) }
                        }
                        Button("Open Path") { resolve() }.disabled(!allowsPath || resolving)
                        if resolving { ProgressView("Opening…") }
                        if let error { Text(error).foregroundStyle(.secondary) }
                    } else if !hits.isEmpty {
                        let stale = completed != request
                        ForEach(Array(hits.enumerated()), id: \.element.id) { index, hit in
                            let selected = !stale && keyboardSelection && selectedIndex == index
                            Button { open(hit) } label: {
                                VStack(alignment: .leading) {
                                    Text(RemotePath.displayName(hit.entry.name))
                                    Text((hit.pin?.connectionName ?? model.profile(hit.server)?.name ?? "Server")
                                        + " · " + RemotePath.parent(of: hit.entry.path)).font(.caption).foregroundStyle(.secondary)
                                    if let pin = hit.pin { Text("Offline · \(pin.savedAt.formatted())").font(.caption) }
                                }
                            }.buttonStyle(.plain)
                            .disabled(stale)
                            .opacity(stale ? 0.55 : 1)
                            .id(hit.id)
                            .listRowBackground(selected ? Color.accentColor.opacity(0.18) : nil)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("quick-open-result")
                        }
                    } else if completed == request { Text("No local matches").foregroundStyle(.secondary) }
                    else { ProgressView("Searching…") }
                }
                .onChange(of: selectedIndex) {
                    if keyboardSelection, hits.indices.contains(selectedIndex) { scroll.scrollTo(hits[selectedIndex].id) }
                }
            }
        }
        .background {
            let canMove = completed == request && !absolute && !hits.isEmpty
            PresentationKeyHost(keys: [
                .init("Cancel", UIKeyCommand.inputEscape) { model.sheet = nil },
                .init("Previous Result", UIKeyCommand.inputUpArrow, available: canMove) { move(-1) },
                .init("Next Result", UIKeyCommand.inputDownArrow, available: canMove) { move(1) }
            ], enabled: {
                guard case .quickOpen = model.sheet else { return false }
                return PlainKeyCommands.shared.editingField?.markedTextRange == nil
            }).frame(width: 0, height: 0)
        }
        .navigationTitle("Quick Open").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.sheet = nil } }
            ToolbarItem { Menu("Options", systemImage: "ellipsis") { Toggle("Show Hidden Files", isOn: $hidden) } }
        }
        .onAppear {
            server = Self.defaultServer(active: model.routes.last?.connectionID, connections: model.metadata.connections)
            focus = true
        }
        .onDisappear { pathTask?.cancel() }
        .onChange(of: request) { old, new in
            if old.hidden != new.hidden || old.revision != new.revision || !new.foreground || absolute { hits = [] }
            selectedIndex = 0; keyboardSelection = false
            pathTask?.cancel()
            if new != submitted { submitted = nil }
        }
        .onChange(of: server) { pathTask?.cancel() }
        .task(id: request) {
            error = nil; completed = nil
            guard !absolute, model.isForeground else { return }
            let work = request
            if !work.query.path.isEmpty {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            guard !Task.isCancelled, work == request else { return }
            let source = model.quickOpenSources()
            let worker = Task.detached { try source.matches(work.query.path, hidden: work.hidden) }
            let result = await withTaskCancellationHandler { try? await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, work == request, let result else { return }
            selectedIndex = 0; keyboardSelection = false; hits = result; completed = work
            if submitted == work, let first = result.first { submitted = nil; open(first) }
            else { submitted = nil }
        }
    }
    private func open(_ hit: QuickOpenSources.Hit) {
        guard case .quickOpen = model.sheet, completed == request, model.isForeground else { return }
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
