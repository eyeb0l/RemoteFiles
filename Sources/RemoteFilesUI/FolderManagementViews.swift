#if os(iOS)
import SwiftUI
import RemoteFilesCore

/// A deletion's progress, with Cancel, and a line about what has just finished. It sits above whatever
/// is on screen, as an offline save's progress does, so that it shows wherever the app is taken meanwhile.
struct FileActivityBar: View {
    let files: FileActivity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// At the largest text sizes one line holds a word or two, so what is said gets room to be read.
    private var lines: Int { dynamicTypeSize.isAccessibilitySize ? 3 : 1 }
    var body: some View {
        Group {
            if let deletion = files.deletion {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(title(of: deletion))
                            .font(.footnote.weight(.medium)).lineLimit(lines).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button { files.cancelDeletion() } label: {
                            Text("Cancel").font(.footnote).frame(minHeight: 44).padding(.leading, 12).contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(deletion.cancelling)
                        .accessibilityLabel("Cancel deleting")
                    }
                    ThinProgress(fraction: nil)
                    Text(count)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(lines).monospacedDigit()
                        .accessibilityAddTraits(.updatesFrequently)
                }
                .padding(.horizontal, 16).padding(.bottom, 10)
                .glassEffect(.regular, in: .rect(cornerRadius: 20))
                .padding(.horizontal, 12).padding(.bottom, 4)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("delete-progress")
            } else if let notice = files.notice {
                Label(notice, systemImage: "checkmark.circle")
                    .font(.footnote).foregroundStyle(.secondary).lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: .capsule)
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                    .accessibilityIdentifier("file-notice")
            }
        }
        .animation(RemoteFilesStyle.statusSpring, value: files.deletion?.id)
        .animation(RemoteFilesStyle.statusSpring, value: files.notice)
    }
    private func title(of deletion: FileActivity.Deletion) -> String {
        if deletion.cancelling { return "Stopping…" }
        return deletion.name.map { "Deleting “\($0)”…" } ?? "Deleting \(deletion.count.formatted()) items…"
    }
    private var count: String {
        let removed = files.progress.removed, failed = files.progress.failed
        let done = removed == 1 ? "1 item deleted" : "\(removed.formatted()) items deleted"
        return failed == 0 ? done : "\(done) · \(failed.formatted()) couldn’t be"
    }
}

/// What a folder asks before it deletes: what goes, and that it can't be taken back.
struct DeleteRequest: Identifiable {
    let id = UUID()
    let entries: [RemoteEntry]
    let profile: ConnectionProfile
    let folder: String

    /// Check the original paths, including hidden rows. A link to a folder is still a link.
    func matches(_ listing: FolderListing, on server: ConnectionProfile) -> Bool {
        guard profile == server, RemotePathKey(folder) == RemotePathKey(listing.path), !entries.isEmpty else { return false }
        if entries.count == 1 {
            let path = RemotePathKey(entries[0].path)
            return listing.rows.first { $0.pathKey == path }?.entry.kind == entries[0].kind
        }
        // One pass over the listing, with space only for the selection.
        var remaining: [RemotePathKey: RemoteEntry.Kind] = [:]
        for entry in entries { remaining[RemotePathKey(entry.path)] = entry.kind }
        guard remaining.count == entries.count else { return false }
        for row in listing.rows {
            guard let kind = remaining.removeValue(forKey: row.pathKey) else { continue }
            guard row.entry.kind == kind else { return false }
            if remaining.isEmpty { return true }
        }
        return false
    }

    /// Bound the alert even at large text sizes. Keep both ends of the name separately from
    /// the folder so a deep path never costs the filename its stem or extension.
    private static let nameLimit = 26
    private static let pathLimit = 52
    private static func singleLine(_ value: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in RemotePath.displayName(value).unicodeScalars {
            let unsafe = scalar.properties.generalCategory == .control || CharacterSet.newlines.contains(scalar)
            result.append(unsafe ? "\u{FFFD}" : scalar)
        }
        return String(result)
    }
    private static func abbreviated(_ value: String, limit: Int) -> String {
        let text = singleLine(value)
        guard text.count > limit else { return text }
        // Reserve a leading character and the ellipsis, then keep the longest compound
        // extension that fits, even when it needs more than half of the available space.
        var tail = (limit - 1) / 2
        let ending = text.suffix(limit - 2)
        if let dot = ending.firstIndex(of: "."), !ending[dot...].contains("/") {
            tail = max(tail, ending[dot...].count)
        }
        return "\(text.prefix(limit - 1 - tail))…\(text.suffix(tail))"
    }
    var title: String {
        entries.count == 1 ? "Delete “\(Self.abbreviated(entries[0].name, limit: Self.nameLimit))”?" : "Delete \(entries.count.formatted()) Items?"
    }
    private var location: String {
        guard entries.count == 1 else { return Self.abbreviated(folder, limit: Self.pathLimit) }
        let entry = entries[0]
        let path = Self.singleLine(entry.path)
        if path.count <= Self.pathLimit { return path }
        let name = Self.abbreviated(entry.name, limit: Self.nameLimit)
        let prefix = RemotePath.childPrefix(of: folder)
        return Self.abbreviated(prefix, limit: Self.pathLimit - name.count) + name
    }
    var message: String {
        var scope: String
        if entries.count == 1 {
            switch entries[0].kind {
            case .directory: scope = "This folder and everything in it will be deleted."
            case .symlink: scope = "Only this symbolic link will be deleted. Its target stays."
            case .file, .other: scope = "This file will be deleted."
            }
        } else {
            let folders = entries.count { $0.kind == .directory }
            scope = "\(entries.count.formatted()) items will be deleted"
            if folders == 1 { scope += ", including 1 folder and everything in it" }
            if folders > 1 { scope += ", including \(folders.formatted()) folders and everything in them" }
            scope += "."
            if entries.contains(where: { $0.kind == .symlink }) { scope += " Symbolic links aren’t followed." }
        }
        return "On “\(Self.singleLine(profile.name))”\n\(location)\n\n\(scope) This can’t be undone."
    }
    var confirm: String { entries.count == 1 ? "Delete" : "Delete \(entries.count.formatted()) Items" }
}

extension View {
    func deleteConfirmation(_ request: Binding<DeleteRequest?>, delete: @escaping (DeleteRequest) -> Void) -> some View {
        modifier(DeleteConfirmation(request: request, delete: delete))
    }
    func renamePrompt(_ entry: Binding<RemoteEntry?>, taken: @escaping (String) -> Bool, rename: @escaping (RemoteEntry, String) -> Void) -> some View {
        modifier(RenamePrompt(entry: entry, taken: taken, rename: rename))
    }
}

/// The same question for a row, a menu or the selection bar.
struct DeleteConfirmation: ViewModifier {
    @Binding var request: DeleteRequest?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let delete: (DeleteRequest) -> Void
    /// Kept while the alert closes, when the binding is already nil.
    @State private var shown: DeleteRequest?
    @State private var confirmed: DeleteRequest?
    func body(content: Content) -> some View {
        let target = request ?? shown
        let large = dynamicTypeSize.isAccessibilitySize
        content
            .onChange(of: request?.id) { if let request { shown = request } }
            .alert(target?.title ?? "", isPresented: Binding(get: { !large && request != nil }, set: { if !$0 { request = nil } })) {
                Button(target?.confirm ?? "Delete", role: .destructive) {
                    if let target { delete(target) }
                }
                .accessibilityIdentifier("confirm-delete")
                Button("Cancel", role: .cancel) {}
            } message: { Text(target?.message ?? "") }
            // At the largest sizes even a short system alert scrolls Cancel out of view on
            // a small phone. Let only the question scroll, keeping both answers in reach.
            .sheet(item: Binding(get: { large ? request : nil }, set: { request = $0 }), onDismiss: {
                // A refusal can present its own alert once the sheet has left the screen.
                if let confirmed { self.confirmed = nil; delete(confirmed) }
            }) { target in
                Question(target: target, confirm: { confirmed = target; request = nil }, cancel: { request = nil })
            }
    }

    struct Question: View {
        let target: DeleteRequest
        let confirm: () -> Void
        let cancel: () -> Void

        var body: some View {
            VStack(spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(target.title).font(.headline).accessibilityAddTraits(.isHeader)
                        Text(target.message)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                Button(role: .destructive) { confirm() } label: {
                    Text("Delete").frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("confirm-delete")
                Button(role: .cancel) { cancel() } label: {
                    Text("Cancel").frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding()
            .coversKeyboardCommands()
        }
    }
}

/// Asks for a new name. The name is checked as it is typed, so Rename is
/// offered only for one the server could take and the folder doesn't already show.
struct RenamePrompt: ViewModifier {
    @Binding var entry: RemoteEntry?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let taken: (String) -> Bool
    let rename: (RemoteEntry, String) -> Void
    @State private var name = ""
    @State private var shown: RemoteEntry?
    @State private var confirmed: (RemoteEntry, String)?
    /// The entry whose name has had its stem selected, so that it is done once for each time it is asked.
    @State private var selectedFor: RemoteEntry?
    private static func problem(for name: String, current: RemoteEntry, taken: (String) -> Bool, at size: DynamicTypeSize) -> String? {
        guard name != current.name, !name.isEmpty else { return nil }
        if !UploadRequest.isValidName(name) { return reason(against: name) }
        if taken(name) { return message(for: name, taken: true, at: size) }
        return nil
    }
    static func message(for name: String, taken: Bool, at size: DynamicTypeSize) -> String {
        let shown = RemotePath.compactDisplayName(name, maxCharacters: size.isAccessibilitySize ? 16 : 24)
        return taken ? "“\(shown)” is already in this folder." : "Enter a new name for “\(shown)”."
    }
    /// Why the server could not take `name`, in the terms of the rule it breaks.
    static func reason(against name: String) -> String {
        if name == "." || name == ".." || name.utf8.contains(0x2F) { return "A name can’t contain “/”, and can’t be “.” or “..”." }
        if name.utf8.count > 255 { return "That name is too long: a name can be 255 bytes at most." }
        if name.hasPrefix(UploadRequest.reservedPrefix) { return "Names that start with “\(UploadRequest.reservedPrefix)” are kept for transfers still under way." }
        return "A name can’t contain line breaks or other control characters."
    }
    /// How much of a name a rename usually changes, in UTF-16 units: all of a folder's, and a file's
    /// without its extension. A name that is only an extension, such as ".env", is selected whole.
    static func stemLength(of entry: RemoteEntry) -> Int {
        let name = entry.name as NSString
        guard entry.kind != .directory else { return name.length }
        let stem = name.deletingPathExtension as NSString
        return stem.length > 0 && stem.length < name.length ? stem.length : name.length
    }
    private static func field(_ name: Binding<String>) -> some View {
        TextField("Name", text: name)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityIdentifier("rename-field")
    }
    private var problem: String? {
        (entry ?? shown).flatMap { Self.problem(for: name, current: $0, taken: taken, at: dynamicTypeSize) }
    }
    func body(content: Content) -> some View {
        let large = dynamicTypeSize.isAccessibilitySize
        content
            .onChange(of: entry) { _, new in
                guard let new else { return }
                shown = new; name = new.name; selectedFor = nil
            }
            // An alert's field takes no selection from SwiftUI, so it is given one as it starts editing.
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { note in
                guard let current = entry, selectedFor != current, let field = note.object as? UITextField,
                      !(field is UISearchTextField), field.text == current.name else { return }
                selectedFor = current
                field.accessibilityIdentifier = "rename-field"
                let length = Self.stemLength(of: current)
                // After the field has placed its own insertion point at the end.
                DispatchQueue.main.async {
                    guard field.text == current.name, let end = field.position(from: field.beginningOfDocument, offset: length) else { return }
                    field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: end)
                }
            }
            .alert("Rename", isPresented: Binding(get: { !large && entry != nil }, set: { if !$0 { entry = nil } })) {
                Self.field($name)
                Button("Rename") {
                    if let current = entry ?? shown { rename(current, name) }
                }
                .disabled(name.isEmpty || name == (entry ?? shown)?.name || problem != nil)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(problem ?? Self.message(for: (entry ?? shown)?.name ?? "", taken: false, at: dynamicTypeSize))
            }
            // On a small phone the keyboard can leave too little of the alert for even the field.
            // Keep the field and both actions above it and let the instructions or error scroll.
            .sheet(item: Binding(get: { large ? entry : nil }, set: { entry = $0 }), onDismiss: {
                if let confirmed { self.confirmed = nil; rename(confirmed.0, confirmed.1) }
            }) { target in
                Question(target: target, taken: taken, confirm: { confirmed = (target, $0); entry = nil },
                         cancel: { entry = nil })
                    .coversKeyboardCommands()
            }
    }

    struct Question: View {
        let target: RemoteEntry
        let taken: (String) -> Bool
        let confirm: (String) -> Void
        let cancel: () -> Void
        @State private var name: String
        @FocusState private var focused: Bool
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize

        init(target: RemoteEntry, taken: @escaping (String) -> Bool, confirm: @escaping (String) -> Void, cancel: @escaping () -> Void) {
            self.target = target; self.taken = taken; self.confirm = confirm; self.cancel = cancel
            _name = State(initialValue: target.name)
        }

        var body: some View {
            let error = RenamePrompt.problem(for: name, current: target, taken: taken, at: dynamicTypeSize)
            VStack(spacing: 8) {
                ScrollView {
                    Text(error ?? RenamePrompt.message(for: target.name, taken: false, at: dynamicTypeSize))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                RenamePrompt.field($name).textFieldStyle(.roundedBorder).focused($focused)
                    .onAppear { focused = true }
                Button { confirm(name) } label: {
                    Text("Rename").frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || name == target.name || error != nil)
                Button(role: .cancel, action: cancel) {
                    Text("Cancel").frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding()
        }
    }
}

// MARK: - Choosing where a move goes

/// Picks a folder on the same server to move items into. It opens on the folder the items are in, with the
/// folders above it behind it, so that a place nearby is a tap or two away in either direction.
struct MoveDestinationPicker: View {
    let model: AppModel
    let profile: ConnectionProfile
    /// The canonical path of the folder the items are in.
    let folder: String
    let entries: [RemoteEntry]
    /// Whether the folder the move was asked from shows hidden files, so that the same folders are offered.
    @State private var showHidden: Bool
    @State private var path: [RemotePathKey]
    @State private var working = false

    init(model: AppModel, profile: ConnectionProfile, folder: String, entries: [RemoteEntry], showHidden: Bool = false) {
        self.model = model; self.profile = profile; self.folder = folder; self.entries = entries; _showHidden = State(initialValue: showHidden)
        _path = State(initialValue: Self.ancestors(of: folder))
    }

    /// Every folder on the way down to `folder`, itself last.
    static func ancestors(of folder: String) -> [RemotePathKey] {
        RemotePath.selfAndAncestors(of: folder).dropLast().reversed().map(RemotePathKey.init)
    }

    private var title: String {
        entries.count == 1 ? "Move “\(RemotePath.compactDisplayName(entries[0].name))”" : "Move \(entries.count.formatted()) Items"
    }

    var body: some View {
        NavigationStack(path: $path) {
            MoveDestinationFolder(model: model, profile: profile, source: folder, entries: entries, requestedPath: "/", title: title, showHidden: $showHidden, working: $working)
                .navigationDestination(for: RemotePathKey.self) { place in
                    MoveDestinationFolder(model: model, profile: profile, source: folder, entries: entries, requestedPath: place.path, title: title, showHidden: $showHidden, working: $working)
                }
        }
        .interactiveDismissDisabled(working)
    }
}

private struct MoveDestinationFolder: View {
    let model: AppModel
    let profile: ConnectionProfile
    let source: String
    let entries: [RemoteEntry]
    let requestedPath: String
    let title: String
    @Binding var showHidden: Bool
    @Binding var working: Bool
    @State private var listing: FolderListing?
    @State private var destinations: DestinationFolders?
    private var folders: [FolderRow] { (showHidden ? destinations?.all : destinations?.visible) ?? [] }
    @State private var error: String?
    @State private var attempt = 0
    @State private var newFolder = false
    @State private var conflict: TransferConflictPrompt?
    @State private var failure: FileActivity.Failure?
    /// Whether the sheet closes once `failure` has been read: something did move, so what was chosen is
    /// no longer all where the sheet thinks it is.
    @State private var closesAfterFailure = false
    private var path: String { listing?.path ?? requestedPath }
    private var holdsItems: Bool {
        guard let listing else { return false }
        return listing.path.utf8.elementsEqual(source.utf8)
    }
    /// A folder can't go into itself, or into anything inside it.
    private func isBeingMoved(_ path: String) -> Bool {
        let candidate = RemotePath.childPrefix(of: path).utf8
        return entries.contains { $0.kind == .directory && candidate.starts(with: RemotePath.childPrefix(of: $0.path).utf8) }
    }
    private var note: String? {
        guard let listing else { return nil }
        if holdsItems { return entries.count == 1 ? "This is the folder it is in. Choose another." : "This is the folder they are in. Choose another." }
        if isBeingMoved(listing.path) { return "A folder can’t be moved into itself." }
        return nil
    }
    var body: some View {
        Group {
            if let listing {
                List {
                    if folders.isEmpty {
                        ContentUnavailableView("No folders here", systemImage: "folder",
                                               description: Text(note == nil ? "Move Here puts \(entries.count == 1 ? "it" : "them") in this folder."
                                                                 : "Go back to choose another folder."))
                            .listRowSeparator(.hidden)
                    }
                    ForEach(folders, id: \.pathKey) { row in
                        let target = row.entry.followingLink()?.path ?? row.entry.path
                        // A link to a folder says so, as it does in the folder itself: it leads somewhere else.
                        let linked = row.entry.kind == .symlink
                        // A row that can't be chosen says why: nothing is moved into itself.
                        let moving = isBeingMoved(target) || isBeingMoved(row.entry.path)
                        let reason = !moving ? nil : linked ? "Link to a folder being moved" : "Being moved"
                        NavigationLink(value: RemotePathKey(target)) {
                            LocationRow(name: row.entry.name, subtitle: reason ?? (linked ? "Link to folder" : "Folder"), symbol: "folder.fill",
                                        color: RemoteFilesStyle.accent, visibleSubtitle: .some(reason ?? (linked ? "Link to folder" : nil)))
                        }
                        .disabled(moving)
                    }
                    .listSectionSeparator(.hidden, edges: .top)
                }
                .listStyle(.plain)
                // Nothing here leads anywhere while the move is being made: its answer comes back to this folder.
                .disabled(working)
                .scrollContentBackground(.hidden)
                .background(Color(uiColor: .systemBackground))
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    VStack(spacing: 8) {
                        if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
                        Button { askThenMove(to: listing) } label: {
                            HStack(spacing: 8) {
                                if working { ProgressView().controlSize(.small) }
                                Label("Move Here", systemImage: "folder").frame(maxWidth: working ? nil : .infinity)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent).controlSize(.large)
                        .disabled(note != nil || working || !model.canManageFiles)
                        .accessibilityIdentifier("move-here")
                    }
                    .padding(.horizontal, 20).padding(.vertical, 10)
                    // The bar stays on screen whatever is scrolled, so at the largest text sizes it stops
                    // growing while the list still has room for the folders to choose from.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                }
            } else if let error {
                ContentUnavailableView {
                    Label("Couldn’t open folder", systemImage: "folder.badge.questionmark")
                } description: { Text(error) }
                actions: { Button("Try Again") { attempt += 1 }.buttonStyle(.bordered) }
            } else { LoadingPlaceholder(label: "Opening folder…") }
        }
        .presentationBackground(Color(uiColor: .systemBackground))
        .navigationTitle(path == "/" ? profile.name : RemotePath.displayName(RemotePath.name(of: path)))
        .navigationSubtitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(working)
        // Beside the way back up a folder, Cancel would crowd it; on the far side it reads as the sheet's.
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { model.sheet = nil }.disabled(working) } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Folder Options", systemImage: "ellipsis") {
                    Toggle("Show Hidden Folders", isOn: $showHidden)
                }.disabled(working)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("New Folder", systemImage: "folder.badge.plus") { newFolder = true }
                    .disabled(!model.canManageFiles || listing == nil || working)
            }
        }
        .modifier(NewFolderPrompt(model: model, profile: profile, listing: listing, presented: $newFolder) { attempt += 1 })
        .task(id: attempt) { await load() }
        .transferConflictDialog($conflict)
        .alert(failure?.title ?? "", item: $failure) { _ in
            Button("OK") { if closesAfterFailure { model.sheet = nil } }
        } message: { Text($0.message) }
    }
    private func load() async {
        error = nil
        do {
            let snapshot = try await model.service.listDirectory(profile: profile, path: requestedPath)
            let prepared = await Task.detached(priority: .userInitiated) { () -> (FolderListing, DestinationFolders) in
                let value = FolderListing(snapshot)
                return (value, DestinationFolders(value))
            }.value
            guard !Task.isCancelled else { return }
            listing = prepared.0; destinations = prepared.1
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            self.error = error.localizedDescription
        }
    }
    /// Asks about the names this folder already holds before anything moves, so that Cancel leaves
    /// everything where it was, then moves what was chosen in one go.
    private func askThenMove(to listing: FolderListing) {
        guard !working else { return }
        var held: [RemotePathKey: RemoteEntry] = [:]
        for row in listing.rows { held[RemotePathKey(row.entry.name)] = row.entry }
        let taken = entries.filter { held[RemotePathKey($0.name)] != nil }
        guard !taken.isEmpty else { move(to: listing) { _ in .fail }; return }
        // A folder is never replaced and never takes another item's place, so Replace is offered only
        // when it could be carried out for every name asked about.
        let canReplace = taken.allSatisfy { $0.kind != .directory && held[RemotePathKey($0.name)]?.kind != .directory }
        let asked = Set(taken.map { RemotePathKey($0.path) })
        conflict = .init(names: taken.map(\.name), total: entries.count, resolve: { answer in
            if let answer { move(to: listing) { asked.contains(RemotePathKey($0.path)) ? answer : .fail } }
            else { move(to: listing, leavingOut: asked) { _ in .fail } }
        }, cancel: {}, moving: true, canReplace: canReplace)
    }
    private func move(to listing: FolderListing, leavingOut skipped: Set<RemotePathKey> = [], conflict: @escaping (RemoteEntry) -> UploadConflictPolicy) {
        guard !working else { return }
        let moving = skipped.isEmpty ? entries : entries.filter { !skipped.contains(RemotePathKey($0.path)) }
        guard !moving.isEmpty else { model.sheet = nil; return }
        working = true
        let directory = listing.path
        Task {
            let outcome = await model.moveItems(moving, from: source, to: directory, profile: profile, conflict: conflict)
            working = false
            let moved = outcome.moved.count
            if let stopped = outcome.stopped {
                // With some of it done the selection is no longer what this sheet was opened for.
                closesAfterFailure = moved > 0
                let done = moved == 0 ? "" : moved == 1 ? "One item was moved. " : "\(moved.formatted()) items were moved. "
                failure = .init(title: "Moving stopped", message: done + stopped)
                return
            }
            // A name taken since this folder was listed was not asked about, so it was left where it was.
            if let said = AppModel.moveFailure(outcome.failures, renaming: false, moved: moved, taken: outcome.taken) {
                // Read here, over the sheet; the folders behind it have already been brought up to date.
                closesAfterFailure = moved > 0
                failure = said
                return
            }
            if moved > 0 {
                let place = directory == "/" ? profile.name : RemotePath.displayName(RemotePath.name(of: directory))
                model.files.say(moved == 1 && entries.count == 1 ? "Moved “\(RemotePath.displayName(entries[0].name))” to \(place)"
                                : "Moved \(moved.formatted()) \(moved == 1 ? "item" : "items") to \(place)")
            }
            model.sheet = nil
        }
    }
}

/// Keep the field and any server error together. The folder presents the editor or a
/// security prompt from onDismiss, once this sheet has really left the screen.
struct NewFilePrompt: View {
    struct Outcome {
        let revision: Int
        let result: Result<RemoteEntry, Error>
        var document: EditorDocument?
        static func created(path: String, version: RemoteFileVersion?, hasDraft: Bool, revision: Int) -> Self {
            let entry = RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file, size: 0, modifiedAt: version?.modifiedAt)
            var outcome = Self(revision: revision, result: .success(entry))
            if let version, version.size == 0, !hasDraft {
                outcome.document = EditorDocument(text: "", format: .init(), version: version, focusOnOpen: true)
            }
            return outcome
        }
    }
    let model: AppModel, profile: ConnectionProfile, listing: FolderListing?
    let finish: (Outcome) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var name = ""
    @State private var failure: String?
    @State private var working = false
    private var problem: String? { NewFolderPrompt.problem(name, in: listing) }
    private var canCreate: Bool {
        !working && model.canManageFiles && model.canEditFiles && listing != nil &&
            model.profile(profile.id) == profile && !name.isEmpty && problem == nil
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("File name", text: $name)
                        .focused($focused).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .disabled(working).onSubmit(create)
                        .onChange(of: RemotePathKey(name)) { failure = nil }
                } footer: {
                    if let message = problem ?? failure { Text(message).foregroundStyle(.red) }
                    else if working { ProgressView("Creating file…") }
                }
            }
            .navigationTitle("New File").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(working) }
                ToolbarItem(placement: .confirmationAction) { Button("Create", action: create).disabled(!canCreate) }
            }
        }
        .interactiveDismissDisabled(working)
        .onAppear { focused = true }
    }
    private func create() {
        guard canCreate, let listing else { return }
        let revision = model.sessionRevision, path = RemotePath.appending(name, to: listing.path)
        working = true; failure = nil
        Task {
            defer { working = false }
            do {
                let saved = try await model.saveFile(profile: profile, path: path, contents: Data(), expecting: .absent)
                // A deleted file might still have a recoverable draft. Leave recovery to the reader.
                await model.draftWork?.value
                let draft = await model.editorDrafts?.draft(for: profile, path: path)
                finish(.created(path: path, version: saved.version, hasDraft: draft != nil, revision: revision))
            } catch RemoteSaveError.changed {
                failure = "That name is already in use."
            } catch {
                if model.isSecurityError(error) { finish(.init(revision: revision, result: .failure(error))) }
                else { failure = error.localizedDescription }
            }
        }
    }
}

struct NewFolderPrompt: ViewModifier {
    let model: AppModel, profile: ConnectionProfile
    let listing: FolderListing?
    @Binding var presented: Bool
    var created: () -> Void = {}
    @State private var name = ""
    @State private var failure: String?
    @State private var working = false
    static func problem(_ name: String, in listing: FolderListing?) -> String? {
        guard !name.isEmpty else { return nil }
        guard UploadRequest.isValidName(name) else { return RenamePrompt.reason(against: name) }
        if listing?.rows.contains(where: { $0.entry.name.utf8.elementsEqual(name.utf8) }) == true {
            return "That name is already in use."
        }
        return nil
    }
    private var problem: String? { Self.problem(name, in: listing) }
    func body(content: Content) -> some View {
        content.alert("New Folder", isPresented: $presented) {
            TextField("Folder name", text: $name).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Create") {
                guard let listing, !name.isEmpty, problem == nil else { return }
                working = true
                model.createFolder(profile: profile, directory: listing.path, name: name) { error in
                    working = false; failure = error
                    if error == nil { name = ""; created() }
                }
            }.disabled(working || !model.canManageFiles || listing == nil || name.isEmpty || problem != nil)
            Button("Cancel", role: .cancel) { name = "" }
        } message: {
            Text(problem ?? "Enter a name for the new folder.")
        }
        .alert("Couldn’t create folder", item: $failure) { _ in
            Button("OK") {}
        } message: { Text($0) }
    }
}

enum SelectionAction: Sendable { case review, visible, move, delete, download, downloadFolder, copy }

struct SelectionReview: Identifiable, Sendable {
    let id = UUID()
    let entries: [RemoteEntry], downloads: [RemoteEntry], copies: [RemoteEntry], visibleMarks: FolderMarks
    let hidden: Set<RemotePathKey>
    let revision: Int, generation: Int
    var singleFolder: RemoteEntry? {
        guard entries.count == 1, let entry = entries.first, entry.isTransferFolder else { return nil }
        return entry
    }
    init(marks: FolderMarks, rows: [FolderRow], visible: [FolderRow], revision: Int, generation: Int) {
        self.revision = revision; self.generation = generation
        entries = marks.entries(in: marks.hidden == 0 ? visible : rows)
        downloads = entries.filter(DownloadManager.acceptsSelection)
        copies = entries.filter(\.canCopySelection)
        var kept = FolderMarks()
        for row in visible where marks.contains(row.pathKey) { kept.toggle(row.pathKey) }
        visibleMarks = kept
        hidden = Set(entries.lazy.map { RemotePathKey($0.path) }.filter { !kept.contains($0) })
    }
}

struct SelectionReviewView: View {
    let value: SelectionReview
    let downloadSlots: Int, copySlots: Int
    let supportsFolderTransfers: Bool
    let perform: (SelectionAction) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                if !value.hidden.isEmpty {
                    Section("\(value.hidden.count) hidden by the filter") {
                        Button("Keep Only Visible Items") { perform(.visible) }
                    }
                }
                Section {
                    if supportsFolderTransfers, value.singleFolder != nil {
                        Button("Download Folder…", systemImage: "arrow.down.circle") { perform(.downloadFolder) }
                            .accessibilityIdentifier("download-selected-folder")
                    } else {
                        Button("Download Selected (\(value.downloads.count))") { perform(.download) }
                            .disabled(value.downloads.isEmpty || value.downloads.count > downloadSlots)
                        Button("Copy Selected to Server… (\(value.copies.count))") { perform(.copy) }
                            .disabled(value.copies.isEmpty || value.copies.count > copySlots)
                    }
                } footer: {
                    if value.downloads.count > downloadSlots { Text("Space for \(downloadSlots) more downloads. Select fewer files or clear downloads.") }
                    if value.copies.count > copySlots { Text("Space for \(copySlots) more copies. Select fewer files or clear transfers.") }
                    if supportsFolderTransfers, value.singleFolder != nil {
                        Text("Includes hidden files and subfolders. Links and special files are skipped.")
                    } else if value.downloads.count < value.entries.count || value.copies.count < value.entries.count {
                        Text("Only eligible regular files are queued. Check the list below for exclusions.")
                    }
                }
                Section {
                    Button("Move All \(value.entries.count)…") { perform(.move) }
                    Button("Delete All \(value.entries.count)…", role: .destructive) { perform(.delete) }
                }
                Section("Selected Items") {
                    ForEach(value.entries, id: \.selectionID) { entry in
                        VStack(alignment: .leading) {
                            Text(RemotePath.displayName(entry.name))
                            if value.hidden.contains(entry.selectionID) { Text("Hidden by filter").foregroundStyle(.secondary) }
                            if entry.isTransferFolder, supportsFolderTransfers {
                                if value.singleFolder == nil { Text("Select just this folder to download it.").font(.caption) }
                            } else if entry.kind != .file { Text("Move or delete only").font(.caption) }
                            else {
                                if !DownloadManager.acceptsSelection(entry) { Text("Not eligible for download").font(.caption) }
                                if !entry.canCopySelection { Text("Not eligible for copy").font(.caption) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Review Selection").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

private extension RemoteEntry {
    var selectionID: RemotePathKey { RemotePathKey(path) }
    var canCopySelection: Bool {
        kind == .file && UploadRequest.isValidName(exportFilename ?? name) && (size ?? 0) <= TransferManager.maximumCopyBytes
    }
}

struct FolderSelectionBar: ToolbarContent {
    let count: Int
    let hidden: Int
    let canAct: Bool
    let move: () -> Void
    let delete: () -> Void
    let review: () -> Void
    var body: some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            Button("Move", systemImage: "folder", action: move)
                .disabled(count == 0 || !canAct)
                .accessibilityIdentifier("selection-move")
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            VStack(spacing: 1) {
                Text(count == 0 ? "Select Items" : count == 1 ? "1 Selected" : "\(count.formatted()) Selected")
                    .monospacedDigit().contentTransition(.numericText()).accessibilityIdentifier("selection-count")
                if count > 0 {
                    Button(hidden > 0 ? "\(hidden) hidden · Review" : "Review & Transfer", action: review)
                        .disabled(!canAct).font(.caption).accessibilityIdentifier("review-selection")
                }
            }.font(.subheadline)
        }
        .sharedBackgroundVisibility(.hidden)
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button("Delete", systemImage: "trash", role: .destructive, action: delete)
                .tint(.red)
                .disabled(count == 0 || !canAct)
                .accessibilityIdentifier("selection-delete")
        }
    }
}
#endif
