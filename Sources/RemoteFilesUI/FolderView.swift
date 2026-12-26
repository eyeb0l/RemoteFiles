#if os(iOS)
import SwiftUI
import PhotosUI
import RemoteFilesCore

enum FolderSearchScope: Hashable { case folder, subfolders, contents }

/// A query waits for the local lookup. Only a confirmed absence can default
/// to Live. Once Saved is selected, a missing or unreadable index stays local.
struct FolderContentIndex {
    struct Key: Equatable {
        let root: RemotePathKey
        let revision: Int, session: Int
    }
    enum Source: Hashable { case live, saved }
    private(set) var checked: Key?
    private(set) var snapshot: SearchIndexSnapshot?
    private(set) var generation = 0
    var choice: Source?

    func source(for current: Key?) -> Source? {
        guard let current, current == checked else { return nil }
        return choice ?? .live
    }
    mutating func receive(_ value: SearchIndexSnapshot?, for key: Key, failed: Bool = false) {
        if choice == nil, value != nil || failed { choice = .saved }
        snapshot = value; checked = key
    }
    mutating func clear(keepingChoice: Bool) {
        checked = nil; snapshot = nil
        if !keepingChoice { choice = nil }
    }
    mutating func invalidate(search: inout FolderSearchState) {
        snapshot = nil
        if choice == .saved {
            if checked != nil { generation &+= 1 }
            checked = nil
            search = FolderSearchState()
        }
    }
}

/// A name found by searching subfolders, described with the folder it was found in.
struct FolderSearchRow: Identifiable, Sendable {
    let row: FolderRow
    let subtitle: String
    let snippet: String?
    /// The one-based PDF page of a content match, opened instead of the saved reading position.
    let page: Int?
    var id: String { row.id }
    init(_ entry: RemoteEntry, root: String, snippet: String? = nil, page: Int? = nil) {
        row = FolderRow(entry)
        self.snippet = snippet; self.page = page
        let parent = RemotePath.parent(of: entry.path)
        let prefix = root == "/" ? "/" : root + "/"
        let location = parent == root ? "In this folder" : "In " + (parent.hasPrefix(prefix) ? String(parent.dropFirst(prefix.count)) : parent)
        subtitle = location + " · " + row.subtitle
    }
}

/// Results of one subfolder search, replaced whenever the query, scope or folder changes.
struct FolderSearchState {
    /// What a search ran for; a finished search for the same key is kept when the folder reappears.
    struct Key: Equatable {
        let query: String, root: String, includeHidden: Bool, sessionRevision: Int, refresh: Int
        var scope: FolderSearchScope = .subfolders
        var options = SearchQueryOptions()
        var extraction = SearchExtractionOptions()
        var saved = false
        var savedAt: Date?
        var savedGeneration = 0
    }
    var key: Key?
    var rows: [FolderSearchRow] = []
    var progress = RemoteFolderSearch.Update()
    var error: String?

    /// Opening a result cancels the folder's tasks, so returning restarts them; a search that
    /// already finished for the same key is shown again instead of listing every folder again.
    func isFinished(for key: Key) -> Bool { self.key == key && progress.isFinished && error == nil }

    var summary: String {
        let limits = RemoteFolderSearch.Limits()
        let searched = progress.foldersSearched
        var parts = ["Searched \(searched.formatted()) \(searched == 1 ? "folder" : "folders")."]
        if key?.saved == true { parts = [] }
        if key?.scope == .contents {
            parts.append("Checked \(progress.filesSearched.formatted()) files.")
            if progress.skippedFiles > 0 { parts.append("Skipped \(progress.skippedFiles.formatted()) unsupported, oversized or linked files.") }
            if progress.truncatedFiles > 0 { parts.append("\(progress.truncatedFiles) files had extraction limits; matches may be missing.") }
            if progress.unreadableFiles > 0 { parts.append("\(progress.unreadableFiles.formatted()) files couldn’t be read.") }
        }
        if key?.scope != .contents, progress.skippedFiles > 0 {
            parts.append("Skipped \(progress.skippedFiles.formatted()) entries with unreadable names.")
        }
        if progress.unreadableFolders > 0 {
            parts.append("\(progress.unreadableFolders.formatted()) couldn’t be read.")
        }
        switch progress.stop {
        case .matchLimit: parts.append("Showing the first \(rows.count.formatted()) matches. Type more to narrow the search.")
        case .serverLimit: parts.append("Reached the server search limit. Search from a subfolder to go further.")
        case .folderLimit: parts.append("Stopped after \(limits.maxFolders.formatted()) folders. Search from a subfolder to go further.")
        case .timeLimit: parts.append("Stopped after \(limits.timeLimit.components.seconds) seconds. Search from a subfolder to go further.")
        case .fileLimit: parts.append("Stopped after \(RemoteFolderSearch.ContentLimits().maxFiles.formatted()) files. Search from a subfolder to go further.")
        case .byteLimit: parts.append("Reached the 16 MB read budget. Search from a subfolder to go further.")
        case nil:
            if progress.skippedDeepFolders > 0 { parts.append("Folders more than \(limits.maxDepth) levels down weren’t searched.") }
        }
        return parts.joined(separator: " ")
    }

    mutating func apply(_ update: RemoteFolderSearch.Update, for key: Key) {
        guard self.key == key else { return }
        rows += update.matches.map { FolderSearchRow($0, root: key.root) }
        rows += update.contentMatches.map { FolderSearchRow($0.destination(query: key.query, options: key.options, savedRoot: key.saved ? key.root : nil), root: key.root, snippet: ($0.page.map { "Page \($0)" } ?? "Line \($0.line)") + " · " + $0.snippet, page: $0.page) }
        progress = update
    }
}

/// Hands each listing's partial rows to the screen one at a time, skipping any overtaken while the
/// previous ones were being prepared.
private final class PartialRowsUpdate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: DirectorySnapshot?
    private var running = false
    private let show: @MainActor (DirectorySnapshot) async -> Void
    init(show: @escaping @MainActor (DirectorySnapshot) async -> Void) { self.show = show }
    func submit(_ snapshot: DirectorySnapshot) {
        lock.lock()
        waiting = snapshot
        let start = !running
        running = true
        lock.unlock()
        guard start else { return }
        Task { @MainActor in
            while let next = self.next() { await self.show(next) }
        }
    }
    private func next() -> DirectorySnapshot? {
        lock.lock(); defer { lock.unlock() }
        let value = waiting
        waiting = nil
        if value == nil { running = false }
        return value
    }
}

/// Keeps a user's sort choice while an initial listing is still resolving its canonical path.
@MainActor struct FolderSortSelection {
    private let model: AppModel
    private let connectionID: UUID
    private var userChoseSort = false
    private var pendingChoice: FolderSortOrder?
    private(set) var order: FolderSortOrder

    init(model: AppModel, connectionID: UUID, canonicalPath: String?) {
        self.model = model; self.connectionID = connectionID
        order = canonicalPath.map { model.folderSortOrder(connectionID, path: $0) } ?? .name
    }

    mutating func choose(_ order: FolderSortOrder, canonicalPath: String?) {
        self.order = order; userChoseSort = true
        if let canonicalPath {
            model.setFolderSortOrder(order, id: connectionID, path: canonicalPath)
            pendingChoice = nil
        } else { pendingChoice = order }
    }

    /// Preparing a listing does not commit its path: the request may still be cancelled.
    func orderForListing(at path: String) -> FolderSortOrder {
        userChoseSort ? order : model.folderSortOrder(connectionID, path: path)
    }

    /// Called only once the view accepts a partial or complete listing from its current request.
    mutating func receiveListing(at path: String) {
        if !userChoseSort { order = model.folderSortOrder(connectionID, path: path) }
        if let pendingChoice {
            model.setFolderSortOrder(pendingChoice, id: connectionID, path: path)
            self.pendingChoice = nil
        }
    }
}

struct FolderView: View {
    @Environment(\.workspaceNavigation) private var workspaceNavigate
    @Bindable var model: AppModel
    let profile: ConnectionProfile
    let requestedPath: String
    @State private var listing: FolderListing?
    @State private var visible: [FolderRow]
    /// Changes with `visible`, so its list compares in constant time.
    @State private var visibleRevision = 0
    @State private var favouriteToggles = 0
    @State private var pullRefreshing = false
    @State private var error: String?
    /// Starts true without a remembered listing, so the first frame isn't the failure view.
    @State private var loading: Bool
    @State private var showHidden = false
    @State private var filter = ""
    @State private var sort: FolderSortSelection
    @State private var appliedFilter = ""
    @State private var appliedShowHidden = false
    @State private var appliedSearchOptions = SearchQueryOptions()
    @State private var appliedSortOrder: FolderSortOrder
    @State private var refreshID = 0
    @State private var requestID = UUID()
    @State private var sortID = UUID()
    @State private var lastSessionRevision: Int
    @State private var lastRefreshID = 0
    @State private var resolving: String?
    @State private var resolveTask: Task<Void, Never>?
    @State private var searchScope = FolderSearchScope.folder
    @State private var contentIndex = FolderContentIndex()
    @State private var pendingSearchSelection: RemotePathKey?
    @State private var pendingFolderSelection: RemotePathKey?
    @State private var editingTypes = false
    @State private var newFolder = false
    @State private var newFile = false
    @State private var afterCreation: NewFilePrompt.Outcome?
    @State private var editConnection = false
    @State private var types = ""
    @State private var search = FolderSearchState()
    @State private var searchOptions = SearchQueryOptions()
    @State private var extraction = SearchExtractionOptions()
    @State private var showingSearchIndex = false
    @State private var showingConnectionDetails = false
    @State private var searchPresented = false
    @FocusState private var searchFocused: Bool
    /// The row a hardware keyboard's arrow keys have selected; Return opens it.
    @State private var cursor = FolderCursor()
    private var keyboardSelection: RemotePathKey? { cursor.key }
    @State private var choosingUploads = false
    @State private var choosingPhotos = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    /// Photos and videos being copied out of the library before they are queued.
    @State private var preparingPhotos = false
    @State private var uploadConflict: TransferConflictPrompt?
    @State private var dropTargeted = false
    /// What uploads and copies had added to this folder when it was last listed.
    @State private var lastChangeCount = 0
    /// Marking several rows, to move or delete them together.
    @State private var selecting = false
    /// By their bytes, as a server tells names apart: marking one never marks another that differs from it
    /// only in how an accent is written.
    @State private var marked = FolderMarks()
    @State private var marksRevision = 0
    @State private var review: SelectionReview?
    @State private var reviewedAction: (SelectionReview, SelectionAction)?
    @State private var preparingSelection = false
    @State private var deleteRevision: Int?
    private var ready: Bool {
        marksRevision == visibleRevision && !preparingSelection && appliedFilter == filter
            && appliedShowHidden == showHidden && appliedSearchOptions == searchOptions && !searchingSubfolders
    }
    /// Changes with `selecting` and `marked`, so that the rows are drawn again.
    @State private var markRevision = 0
    @State private var deleteRequest: DeleteRequest?
    @State private var renaming: RemoteEntry?
    @ScaledMetric(relativeTo: .body) private var iconColumn = RemoteFilesStyle.iconColumn
    init(model: AppModel, profile: ConnectionProfile, requestedPath: String) {
        self.model = model
        self.profile = profile
        self.requestedPath = requestedPath
        let cached = model.cachedListing(profile.id, path: requestedPath)
        _listing = State(initialValue: cached)
        _loading = State(initialValue: cached == nil)
        // Views are made often, so this stays constant time. Another sort follows away from the main actor.
        _visible = State(initialValue: cached?.defaultRows ?? [])
        _sort = State(initialValue: FolderSortSelection(model: model, connectionID: profile.id, canonicalPath: cached?.path))
        _appliedSortOrder = State(initialValue: .name)
        _lastSessionRevision = State(initialValue: model.sessionRevision)
    }
    var path: String { listing?.path ?? requestedPath }
    private var sortOrder: FolderSortOrder { sort.order }
    private var folderEmpty: (title: String, symbol: String, detail: String) {
        filter.isEmpty ? ("This folder is empty", "folder", "Pull down to check for new files.")
            : ("No matching names", "magnifyingglass", "Filtering names in this folder only.")
    }
    private var folderContent: some View {
        // One view, not a Group: a Group's lifecycle modifiers would run per branch.
        VStack(spacing: 0) {
            if loading && listing == nil {
                LoadingPlaceholder(label: "Connecting and opening folder…")
            } else if listing == nil {
                ContentUnavailableView {
                    Label("Couldn’t open folder", systemImage: "folder.badge.questionmark")
                } description: { Text(error ?? "Check the connection, then try again.") }
                actions: { Button("Try Again") { refreshID += 1 }.buttonStyle(.bordered) }
            } else if searchingSubfolders {
                subfolderResults
            } else {
                FolderRowList(rows: visible, revision: visibleRevision, selection: keyboardSelection, resolving: resolving,
                              marks: markRevision, empty: visible.isEmpty ? folderEmpty : nil, drop: fileDrop, refresh: {
                    pullRefreshing = true
                    await reload()
                    pullRefreshing = false
                }) { row in
                    let subtitle = row.subtitle
                    link(for: row, subtitle: subtitle, visibleSubtitle: .some(subtitle == "Folder" ? nil : subtitle), manageable: true)
                }
                .equatable()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(RemoteFilesStyle.contentFade, value: listing == nil)
        .safeAreaBar(edge: .top, spacing: 0) {
            if searchScope == .contents, let contentSource, contentIndex.snapshot != nil || contentSource == .saved {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Search in", selection: Binding(get: { contentSource }, set: { contentIndex.choice = $0 })) {
                        Text("Live").tag(FolderContentIndex.Source.live)
                        Text("Saved").tag(FolderContentIndex.Source.saved)
                    }.pickerStyle(.segmented)
                    if contentSource == .saved, let savedIndex {
                        Text("Saved \(savedIndex.createdAt.formatted()) · \(savedIndex.documents.count) files"
                             + (savedIndex.isPartial || (showHidden && !savedIndex.includeHidden) ? " · Partial coverage" : ""))
                    }
                    let filters = [searchOptions.caseSensitive ? "Match Case" : "", searchOptions.wholeWord ? "Whole Words" : "",
                                   searchOptions.fileExtension].filter { !$0.isEmpty }
                    if !filters.isEmpty { Text(filters.joined(separator: " · ")) }
                }.font(.caption).padding(.horizontal).padding(.vertical, 5)
                // Cancel removes these controls as the keyboard hides. As with
                // ReaderFindBar, keep their removal out of the keyboard animation.
                .transition(.identity)
                .transaction { $0.animation = nil }
            } else if searchPresented, searchScope == .contents, searchQuery.isEmpty {
                Text(extraction.includePDF || extraction.includeOCR
                     ? "Searches text files, PDFs and images in this folder and its subfolders."
                     : "Searches text files in this folder and its subfolders.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.vertical, 6)
            }
        }
        // A failed first load explains itself in place.
        // Pulling to refresh has its own spinner.
        .contentStatus(progress: preparingPhotos ? "Preparing photos…" : listing != nil && loading && !pullRefreshing ? "Updating…" : nil,
                       failure: listing == nil ? nil : error.map { "Couldn’t update this folder · \($0)" },
                       retry: { refreshID += 1 })
        .navigationTitle(RemotePath.displayName(RemotePath.name(of: path)))
        .navigationSubtitle(profile.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarTitleMenu { ancestorsMenu }
        // iOS 27.2's floating search bar can intercept visible result rows after
        // keyboard dismissal. Keep search in the navigation bar.
        .searchable(text: searchText, isPresented: $searchPresented, placement: .navigationBarDrawer(displayMode: .always), prompt: searchPrompt)
        .searchFocused($searchFocused)
        .searchScopes($searchScope) {
            Text("This Folder").tag(FolderSearchScope.folder)
            Text("Subfolders").tag(FolderSearchScope.subfolders)
            Text("Contents").tag(FolderSearchScope.contents)
        }
        .toolbar {
            // Beside the folder an upload was started from, so its progress shows without leaving it.
            TransferStatus(model: model)
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(allMarked ? "Deselect All" : "Select All") { markAll(!allMarked) }.disabled(!ready)
                        .accessibilityIdentifier("selection-all")
                }
                // Pinned: in an iPad's folder column there is not room for everything beside the title, and
                // the way out of marking must never be the item that goes into the overflow menu.
                ToolbarItem(placement: .topBarPinnedTrailing) {
                    Button("Done") { stopSelecting() }.fontWeight(.semibold).accessibilityIdentifier("selection-done")
                }
                FolderSelectionBar(count: marked.count, hidden: marked.hidden,
                                   canAct: ready && canManage && model.files.deletion == nil,
                                   move: { prepareSelection(.move) }, delete: { prepareSelection(.delete) },
                                   review: { prepareSelection(.review) })
            }
            // Done takes this menu's place while rows are being marked.
            if !selecting {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Section {
                        Button(model.isFavourite(profile.id, path: path) ? "Remove Favourite" : "Add Favourite", systemImage: model.isFavourite(profile.id, path: path) ? "star.slash" : "star") {
                            favouriteToggles += 1
                            Task { await model.favourite(profile: profile, path: path) }
                        }.disabled(listing == nil)
                        Button("Refresh", systemImage: "arrow.clockwise") { refreshID += 1 }
                        if model.fileManager != nil {
                            Button("New Folder", systemImage: "folder.badge.plus") { newFolder = true }.disabled(!canManage)
                            if model.fileEditor != nil {
                                Button("New File", systemImage: "doc.badge.plus") { newFile = true }
                                    .disabled(!canManage || !model.canEditFiles)
                            }
                            Button("Select", systemImage: "checkmark.circle") { startSelecting() }
                                .disabled(listing == nil || visible.isEmpty || searchingSubfolders)
                        }
                    }
                    if model.supportsTransfers {
                        Section {
                            Button("Upload Files…", systemImage: "arrow.up.doc") { choosingUploads = true }
                                .disabled(listing == nil || !model.canTransfer)
                            Button("Upload Photos…", systemImage: "photo.on.rectangle") { choosingPhotos = true }
                                .disabled(listing == nil || !model.canTransfer || preparingPhotos)
                            Button("Downloads", systemImage: "arrow.down.circle") { model.sheet = .downloads }
                        }
                    }
                    Section {
                        Picker("Sort By", systemImage: "arrow.up.arrow.down", selection: sortSelection) {
                            ForEach(FolderSortOrder.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.pickerStyle(.menu)
                        Toggle("Show Hidden Files", systemImage: "eye", isOn: $showHidden)
                    }
                    Section {
                        Menu("Search Options", systemImage: "line.3.horizontal.decrease") {
                            SearchOptionsControls(options: $searchOptions)
                            Button("Custom Extensions…") { types = searchOptions.fileExtension; editingTypes = true }
                            Toggle("Include PDF Text", isOn: $extraction.includePDF)
                            Toggle("Recognize Text in Images and Scans", isOn: $extraction.includeOCR)
                        }
                        Button("Saved Search Index", systemImage: "doc.text.magnifyingglass") { showingSearchIndex = true }
                            .disabled(listing == nil)
                        if let listing {
                            OfflineFolderPinActions(model: model, profile: profile, path: listing.path, includeHidden: showHidden)
                        }
                    }
                    Section {
                        Button("Connection Details", systemImage: "lock.shield") { showingConnectionDetails = true }
                        Button("Disconnect", systemImage: "network.slash") { Task { await model.disconnect(profile) } }
                    }
                } label: { Label("Folder actions", systemImage: "ellipsis") }
            }
            }
        }
        .navigationBarBackButtonHidden(selecting)
        .preference(key: SelectingRowsKey.self, value: selecting)
        .modifier(NewFolderPrompt(model: model, profile: profile, listing: listing, presented: $newFolder))
        .deleteConfirmation($deleteRequest) { delete($0) }
        .renamePrompt($renaming, taken: { name in listing?.rows.contains { $0.entry.name.utf8.elementsEqual(name.utf8) } ?? false },
                      rename: { rename($0, to: $1) })
    }

    var body: some View {
        folderContent
        .task(id: visibleRevision) { await reconcileMarks(); revealRequestedFile() }
        .onChange(of: isFrontmost ? model.revealRequest?.id : nil, initial: true) { revealRequestedFile() }
        .onChange(of: loading) { revealRequestedFile() }
        .sheet(item: $review, onDismiss: {
            if let (value, action) = reviewedAction { reviewedAction = nil; finishReview(value, action: action) }
        }) { value in
            SelectionReviewView(value: value, downloadSlots: model.downloadSlots, copySlots: model.copySlots,
                                perform: { reviewedAction = (value, $0); review = nil }).coversKeyboardCommands()
        }
        .onChange(of: model.folderChangeCount(profile.id, path: path)) { showMoved() }
        .onChange(of: searchingSubfolders) { _, searching in if searching, selecting { stopSelecting() } }
        .task(id: ReloadWork(foreground: model.isForeground, session: model.sessionRevision, refresh: refreshID,
                             changes: model.folderChangeCount(profile.id, path: path))) { await reloadIfNeeded() }
        .sheet(isPresented: $newFile, onDismiss: finishCreation) {
            NewFilePrompt(model: model, profile: profile, listing: listing) { afterCreation = $0; newFile = false }
                .coversKeyboardCommands()
        }
        .sheet(isPresented: $showingConnectionDetails, onDismiss: {
            guard editConnection else { return }
            editConnection = false
            if !model.demo, isFrontmost, model.isForeground, model.profile(profile.id) != nil {
                model.sheet = .connection(profile.id)
            }
        }) {
            NavigationStack { ConnectionDetailsView(model: model, profile: profile) { editConnection = true } }
                .coversKeyboardCommands()
        }
        .sheet(isPresented: $choosingUploads) {
            UploadFilePicker { beginUpload($0) }.ignoresSafeArea().coversKeyboardCommands()
        }
        // The system's own picker, which shows the library without the app being given access to it. Items
        // are asked for in their current format, so an original isn't converted on its way out.
        .photosPicker(isPresented: $choosingPhotos, selection: $pickedPhotos, matching: nil, preferredItemEncoding: .current)
        .task(id: pickedPhotos.count) {
            guard !pickedPhotos.isEmpty else { return }
            let items = pickedPhotos
            preparingPhotos = true
            let loaded = await PickedLibraryFile.load(items)
            preparingPhotos = false
            // Left part-way, as when the folder closes: what was copied out so far isn't sent on its own.
            guard !Task.isCancelled else {
                for file in loaded.files { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                return
            }
            pickedPhotos = []
            if loaded.failed > 0 {
                model.errorMessage = loaded.failed == 1 ? "One item couldn’t be loaded from the library and wasn’t uploaded."
                    : "\(loaded.failed) items couldn’t be loaded from the library and weren’t uploaded."
            }
            beginUpload(loaded.files, staging: loaded.files.map { $0.deletingLastPathComponent() })
        }
        .transferConflictDialog($uploadConflict)
        .overlay {
            if dropTargeted, listing != nil, model.canTransfer {
                RoundedRectangle(cornerRadius: 14).strokeBorder(RemoteFilesStyle.accent, lineWidth: 3)
                    .padding(6).allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onDisappear { resolveTask?.cancel(); resolveTask = nil }
        .task(id: VisibleWork(filter: filter, showHidden: showHidden, order: sortOrder, options: searchOptions)) { await updateVisible() }
        // A saved index of this folder set to update automatically refreshes once it is old enough,
        // whether the folder was listed again or shown from the cache.
        .task(id: SettledWork(path: listing?.path, loading: loading, failed: error != nil, foreground: model.isForeground, session: model.sessionRevision)) {
            guard let listing, !loading, error == nil else { return }
            if isFrontmost { model.prefetchFolders(in: listing, profile: profile) }
            await model.indexUpdates.updateIfDue(profile, root: listing.path, model: model)
        }
        .sheet(isPresented: $showingSearchIndex) {
            SearchIndexView(model: model, profile: profile, root: path, includeHidden: showHidden) { snapshot, query, options, selected in
                contentIndex.choice = .saved
                contentIndex.receive(snapshot, for: indexKey(path))
                searchOptions = options
                filter = query; searchScope = .contents; searchPresented = true
                // Restore the manager's results inside the folder on Back, at the opened file.
                pendingSearchSelection = selected
            }.coversKeyboardCommands()
        }
        .alert("File Extensions", isPresented: $editingTypes) {
            TextField("md, txt, swift", text: $types).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Apply") { searchOptions.fileExtension = types }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Separate extensions with commas. Leave blank for all types.") }
        .task(id: indexWork) { await observeIndex() }
        .task(id: SearchWork(source: contentSource, savedAt: savedIndex?.createdAt,
                             savedGeneration: contentSource == .saved ? contentIndex.generation : 0,
                             options: searchOptions, extraction: extraction, scope: searchScope, filter: filter,
                             showHidden: showHidden, path: listing?.path, foreground: model.isForeground,
                             session: model.sessionRevision, refresh: lastRefreshID)) {
            await searchSubfolders()
        }
        .task {
            // Let the listing's own first layout finish; a document opened sooner skips warm-up.
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { ReaderWarmUp.start() }
        }
        .focusedSceneValue(\.folderCommands, isFrontmost ? commands : nil)
        .sensoryFeedback(.selection, trigger: favouriteToggles)
        // A search left empty returns to this folder, rather than keeping a wider scope in reserve.
        .onChange(of: searchPresented) { _, presented in
            if !presented, filter.isEmpty { searchScope = .folder }
        }
    }
    private struct ReloadWork: Equatable { let foreground: Bool, session: Int, refresh: Int, changes: Int }
    /// Sends files this app holds copies of to this folder. A name the folder already shows is asked about
    /// first; one that appears on the server meanwhile is asked about in Transfers, never written over.
    /// Files dragged in from another app are uploaded to the folder whose list they are dropped on.
    private var fileDrop: FileDrop {
        FileDrop(accepts: { listing != nil && model.canTransfer }, targeted: { dropTargeted = $0 }) { providers in
            guard listing != nil, model.canTransfer else { return }
            let folder: URL
            do { folder = try model.incomingUploadDirectory() }
            catch { model.errorMessage = "The dropped files weren’t uploaded. \(error.localizedDescription)"; return }
            UploadDrop.load(providers, into: folder) { files, skipped, unread in
                if let message = UploadDrop.message(skipped: skipped, unread: unread) { model.errorMessage = message }
                beginUpload(files, staging: [folder])
            }
        }
    }

    private func beginUpload(_ files: [URL], staging: [URL] = []) {
        func discard() {
            for file in files { try? FileManager.default.removeItem(at: file) }
            for folder in staging { try? FileManager.default.removeItem(at: folder) }
        }
        guard let listing, !files.isEmpty, model.canTransfer else { discard(); return }
        let directory = listing.path, profile = profile, model = model
        let names = Set(listing.rows.map(\.entry.name))
        let taken = files.map(\.lastPathComponent).filter(names.contains)
        let send: (UploadConflictPolicy?) -> Void = { answer in
            Task {
                await model.enqueueUploads(files, to: profile, directory: directory, taken: Set(taken), answer: answer)
                for folder in staging { try? FileManager.default.removeItem(at: folder) }
            }
        }
        if taken.isEmpty { send(nil) } else { uploadConflict = .init(names: taken, total: files.count, resolve: send, cancel: discard) }
    }
    private struct VisibleWork: Equatable { let filter: String, showHidden: Bool, order: FolderSortOrder, options: SearchQueryOptions }
    private struct SettledWork: Equatable { let path: String?, loading: Bool, failed: Bool, foreground: Bool, session: Int }
    private func observeIndex() async {
        guard let work = indexWork else {
            contentIndex.clear(keepingChoice: searchScope == .contents)
            return
        }
        let store = await model.searchIndexStore()
        do {
            var first = true
            for await _ in try await store.changes(profile: profile, root: work.root.path) {
                guard !Task.isCancelled, work == indexWork else { return }
                if !first { contentIndex.invalidate(search: &search) }
                first = false
                do {
                    let value = try await store.load(profile: profile, root: work.root.path)
                    guard !Task.isCancelled, work == indexWork else { return }
                    if value == nil { contentIndex.invalidate(search: &search) }
                    contentIndex.receive(value, for: work)
                } catch {
                    guard !Task.isCancelled, work == indexWork else { return }
                    contentIndex.invalidate(search: &search)
                    contentIndex.receive(nil, for: work, failed: true)
                }
            }
        } catch {
            guard !Task.isCancelled, work == indexWork else { return }
            contentIndex.invalidate(search: &search)
            contentIndex.receive(nil, for: work, failed: true)
        }
    }
    private func indexKey(_ root: String) -> FolderContentIndex.Key {
        .init(root: RemotePathKey(root), revision: model.listingGeneration(profile.id), session: model.sessionRevision)
    }
    private var indexWork: FolderContentIndex.Key? {
        guard searchScope == .contents, model.isForeground, !showingSearchIndex, let root = listing?.path else { return nil }
        return indexKey(root)
    }
    private var contentSource: FolderContentIndex.Source? {
        searchScope == .contents ? contentIndex.source(for: indexWork) : .live
    }
    private var savedIndex: SearchIndexSnapshot? { contentSource == .saved ? contentIndex.snapshot : nil }
    private struct SearchWork: Equatable {
        let source: FolderContentIndex.Source?, savedAt: Date?, savedGeneration: Int
        let options: SearchQueryOptions, extraction: SearchExtractionOptions, scope: FolderSearchScope, filter: String
        let showHidden: Bool, path: String?, foreground: Bool, session: Int, refresh: Int
    }
    /// The workspace always shows its folder column; a stack has only its top route on screen.
    /// A library sheet covers it; sheets it presents itself use `coversKeyboardCommands()`.
    private var isFrontmost: Bool {
        guard model.sheet == nil else { return false }
        return workspaceNavigate != nil || model.routes.last == .folder(profile.id, requestedPath)
    }
    private var commands: FolderCommandActions {
        let parent = RemotePath.parent(of: path)
        return FolderCommandActions(
            context: "\(profile.id)|\(path)", refresh: { refreshID += 1 }, search: { searchPresented = true; searchFocused = true },
            toggleHidden: { showHidden.toggle() }, showsHidden: showHidden,
            enclosingFolder: path == "/" || parent == path ? nil : { model.showFolder(profile.id, path: parent) },
            moveSelection: hasKeyboardRows ? { moveKeyboardSelection($0) } : nil,
            openSelection: keyboardSelectionIsListed ? { openKeyboardSelection() } : nil)
    }
    /// The path's ancestors, nearest first, from the folder's title.
    @ViewBuilder private var ancestorsMenu: some View {
        let components = RemotePath.components(of: path)
        Section(path) {
            ForEach(Array(components.indices.dropLast().reversed()), id: \.self) { index in
                let ancestor = "/" + components.prefix(index + 1).joined(separator: "/")
                Button(String(components[index]), systemImage: "folder") { model.showFolder(profile.id, path: ancestor) }
            }
            if path != "/" {
                Button("/", systemImage: "externaldrive") { model.showFolder(profile.id, path: "/") }
            }
        }
        Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = path }
    }
    /// A user's choice is remembered for this folder once its canonical path is known.
    private var sortSelection: Binding<FolderSortOrder> {
        Binding(get: { sortOrder }, set: { order in
            sort.choose(order, canonicalPath: listing?.path)
        })
    }
    private var searchText: Binding<String> {
        Binding(get: { filter }, set: { value in
            // Observe the edit itself. Typing and clearing can happen before
            // the listing arrives or before SwiftUI delivers another update.
            if value != filter { pendingFolderSelection = nil }
            filter = value
        })
    }
    private var searchQuery: String { filter.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var searchPrompt: String {
        switch searchScope {
        case .folder: return "Filter this folder"
        case .subfolders: return "Search names in subfolders"
        case .contents: return "Search text in files"
        }
    }
    private var searchingSubfolders: Bool { searchScope != .folder && !searchQuery.isEmpty }
    private var subfolderResults: some View {
        followingKeyboardSelection(keyboardSelection) {
        List {
            if search.rows.isEmpty, search.progress.isFinished, search.error == nil {
                ContentUnavailableView(searchScope == .contents ? "No matching contents" : "No matching names", systemImage: "magnifyingglass", description: Text(search.summary))
                    .listRowSeparator(.hidden)
            } else {
                // Above the results, so it stays visible over the keyboard while typing.
                Group {
                    if let error = search.error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    } else if !search.progress.isFinished {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(searchScope == .contents ? "Searching… \(search.progress.filesSearched.formatted()) files checked"
                                 : search.progress.foldersSearched == 0 ? "Searching subfolders…"
                                 : "Searching… \(search.progress.foldersSearched.formatted()) folders")
                                .contentTransition(.numericText())
                        }
                    } else {
                        Text(search.summary)
                    }
                }
                .font(.footnote).foregroundStyle(.secondary).listRowSeparator(.hidden)
                ForEach(search.rows, id: \.row.pathKey) { result in
                    link(for: result.row, subtitle: result.subtitle, snippet: result.snippet, page: result.page).listRowInsets(.vertical, 7)
                }
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)
        .ownFocusGroup()
        }
    }
    /// Every row has one shape on purpose. A condition at the top of a List row, including one inside
    /// a view such as a navigation link that picks its form from the environment, makes SwiftUI build
    /// every row up front to count them: 530 ms of main-thread stall per 20,000 rows on iPhone 17 Pro,
    /// against 25 ms with one shape. See docs/PERFORMANCE.md.
    ///
    /// `manageable` rows are this folder's own, which can be marked, renamed, moved and deleted. A search
    /// result is somewhere below, and is managed from the folder it is in.
    private func link(for row: FolderRow, subtitle: String, visibleSubtitle: String?? = nil, snippet: String? = nil, page: Int? = nil,
                      manageable: Bool = false) -> some View {
        let entry = row.entry, selected = keyboardSelection == row.pathKey
        let destination = destination(of: entry, page: page)
        let marking = selecting && manageable, isMarked = marking && marksRevision == visibleRevision && marked.contains(row.pathKey)
        return Button { if marking { if ready { toggleMark(row.id) } } else { open(entry, page: page) } } label: {
            HStack(spacing: 8) {
                // Always there, and given no width until rows are being marked: one shape, as above.
                Image(systemName: isMarked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isMarked ? AnyShapeStyle(RemoteFilesStyle.accent) : AnyShapeStyle(.tertiary))
                    .frame(width: marking ? 26 : 0).opacity(marking ? 1 : 0)
                    .padding(.trailing, marking ? 2 : -8)
                    .accessibilityHidden(true)
                entryRow(row, subtitle: subtitle, visibleSubtitle: visibleSubtitle, snippet: snippet)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if resolving == entry.path {
                    ProgressView()
                } else if destination?.kind == .directory, workspaceNavigate == nil, !marking {
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            // Said outright: left to itself the separator kept where the name was before the marks slid in.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] + iconColumn + 12 + (marking ? 36 : 0) }
        }
        .disabled(destination == nil && resolving != nil)
        // On iPad the folder column's cells run on under the floating library, so the system's
        // preview of the whole cell, used without this shape, spread across both columns.
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 12))
        .contextMenu {
            if !marking {
                if let destination { OfflinePinActions(model: model, profile: profile, entry: destination, includeHidden: showHidden) }
                if manageable { manageActions(for: entry) }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // Not a destructive role: that takes the row away before the question has been answered.
            if manageable, !selecting, canManage, model.files.deletion == nil {
                Button("Delete", systemImage: "trash") { askToDelete([entry]) }.tint(.red)
            }
        }
        .listRowBackground(selected || isMarked ? Color.accentColor.opacity(isMarked ? 0.12 : 0.18) : nil)
        .accessibilityAddTraits(selected || isMarked ? .isSelected : [])
        .accessibilityAddTraits(workspaceNavigate != nil ? .isLink : [])
    }
    private func finishCreation() {
        defer { afterCreation = nil }
        guard let outcome = afterCreation, isFrontmost, model.editor == nil,
              model.profile(profile.id) == profile, model.isForeground, model.sessionRevision == outcome.revision else { return }
        switch outcome.result {
        case .failure(let error): model.handle(error, profile: profile)
        case .success(let entry):
            guard RemotePath.parent(of: entry.path).utf8.elementsEqual(path.utf8) else { return }
            open(entry, page: nil)
            let kind = DocumentPolicy.kind(filename: entry.name)
            let editableKind: Bool = switch kind {
            case .markdown, .plainText, .html, .svg: true
            case .image, .pdf, .video, .audio, .certificate, .protectedCertificate, .unsupported: false
            }
            if editableKind, let document = outcome.document, model.canEditFiles, model.routes.last == .file(profile.id, entry) {
                model.editor = .init(profile: profile, entry: entry, document: document)
            }
        }
    }

    private var canManage: Bool { model.canManageFiles && listing != nil }
    /// Rename, Move, Select and Delete for one of this folder's own rows. They act on the name listed here:
    /// for a link that is the link, and never what it leads to.
    @ViewBuilder private func manageActions(for entry: RemoteEntry) -> some View {
        if model.fileManager != nil {
            Section {
                Button("Rename…", systemImage: "pencil") { renaming = entry }
                Button("Move…", systemImage: "folder") { if let listing { model.sheet = .move(profile, listing.path, [entry], showHidden) } }
                Button("Select", systemImage: "checkmark.circle") { startSelecting(with: entry.id) }
            }
            .disabled(!canManage)
            Section {
                Button("Delete…", systemImage: "trash", role: .destructive) { askToDelete([entry]) }
                    .disabled(!canManage || model.files.deletion != nil)
            }
        }
    }
    private var allMarked: Bool { !visible.isEmpty && marked.count - marked.hidden == visible.count }
    private func startSelecting(with id: String? = nil) {
        cursor = FolderCursor()
        withAnimation(RemoteFilesStyle.statusSpring) {
            selecting = true; marked = FolderMarks(); marksRevision = visibleRevision
            if let id { marked.toggle(RemotePathKey(id)) }
            markRevision &+= 1
        }
    }
    private func stopSelecting() {
        withAnimation(RemoteFilesStyle.statusSpring) { selecting = false; marked = FolderMarks(); markRevision &+= 1 }
    }
    private func toggleMark(_ id: String) {
        marked.toggle(RemotePathKey(id)); markRevision &+= 1
    }
    private func markAll(_ all: Bool) {
        guard marked.hidden > 0 else {
            marked.setVisible(visible, selected: all); markRevision &+= 1
            return
        }
        let snapshot = marked, displayed = visible, revision = visibleRevision, generation = markRevision
        preparingSelection = true
        Task {
            let changed = await Task.detached {
                var result = snapshot
                result.setVisible(displayed, selected: all)
                return result
            }.value
            preparingSelection = false
            guard selecting, generation == markRevision, revision == visibleRevision else { return }
            marked = changed; markRevision &+= 1
        }
    }
    private func reconcileMarks() async {
        guard selecting, marksRevision != visibleRevision else { return }
        let old = marked, revision = visibleRevision, generation = markRevision
        let rows = listing?.rows ?? [], displayed = visible
        let kept = await Task.detached { old.reconciled(listing: rows, visible: displayed) }.value
        guard !Task.isCancelled, generation == markRevision, revision == visibleRevision else { return }
        marksRevision = revision
        if old.count > 0 && kept.count == 0 { stopSelecting() }
        else { marked = kept; markRevision &+= 1 }
    }
    private func prepareSelection(_ action: SelectionAction) {
        guard ready, let listing, canManage else { return }
        preparingSelection = true
        let snapshot = marked, displayed = visible, revision = visibleRevision, generation = markRevision
        Task {
            defer { preparingSelection = false }
            let value = await Task.detached {
                SelectionReview(marks: snapshot, rows: listing.rows, visible: displayed,
                                revision: revision, generation: generation)
            }.value
            guard selecting, generation == markRevision, revision == visibleRevision, canManage else { return }
            if action == .review || snapshot.hidden > 0 { review = value }
            else { finishReview(value, action: action) }
        }
    }
    private func finishReview(_ value: SelectionReview, action: SelectionAction) {
        review = nil
        guard selecting, value.generation == markRevision, value.revision == visibleRevision,
              appliedFilter == filter, appliedShowHidden == showHidden, appliedSearchOptions == searchOptions,
              let listing, canManage, model.files.deletion == nil else { return }
        switch action {
        case .visible: marked = value.visibleMarks; markRevision &+= 1
        case .move: model.sheet = .move(profile, listing.path, value.entries, showHidden)
        case .delete: askToDelete(value.entries)
        case .download:
            guard value.downloads.count <= model.downloadSlots else { model.errorMessage = "The download queue changed. Review your selection."; return }
            model.enqueueDownloads(profile: profile, entries: value.downloads); stopSelecting()
        case .copy: model.sheet = .copy(profile, value.copies)
        case .review: break
        }
    }
    /// Starts the deletion and takes its rows off the screen at once. What the server refuses comes back
    /// when the folder is listed again at the end, with an explanation.
    /// One deletion runs at a time, and a second is turned away before it is confirmed, not after.
    private func askToDelete(_ entries: [RemoteEntry]) {
        guard !entries.isEmpty else { return }
        guard model.files.deletion == nil else {
            model.files.failure = .init(title: "Still deleting", message: "Wait for the deletion under way to finish, or cancel it, then delete \(entries.count == 1 ? "this" : "these").")
            return
        }
        deleteRevision = selecting ? visibleRevision : nil
        deleteRequest = DeleteRequest(entries: entries)
    }
    private func delete(_ entries: [RemoteEntry]) {
        guard let listing, canManage, model.files.deletion == nil, !entries.isEmpty else { return }
        if let deleteRevision {
            guard selecting, ready, deleteRevision == visibleRevision else {
                model.files.failure = .init(title: "Selection changed", message: "Review the current selection and try again.")
                return
            }
        }
        model.deleteItems(entries, in: listing.path, profile: profile)
        guard let pending = model.files.deletion, pending.connectionID == profile.id else { return }
        let remaining = listing.removing(pending.paths)
        self.listing = remaining
        sortID = UUID() // Supersede a filter task based on the previous rows.
        withAnimation(RemoteFilesStyle.contentFade) { setVisible(visible.filter { !pending.paths.contains(RemotePathKey($0.id)) }) }
        model.cache(remaining, id: profile.id, requestedPath: requestedPath)
        if selecting { stopSelecting() }
    }
    /// Shows what a move or a rename has just done to this folder, without waiting for it to be listed
    /// again: in a folder of many thousands that takes long enough to look as if nothing had happened.
    private func showMoved() {
        guard let listing else { return }
        let moves = model.files.takeMoved(profile.id, path: listing.path)
        guard !moves.isEmpty else { return }
        // A rename stays in this folder under its new name; anything else has left it.
        let renamed = moves.count == 1 && RemotePath.parent(of: moves[0].to).utf8.elementsEqual(listing.path.utf8) ? moves[0] : nil
        let query = filter, hidden = showHidden, order = sortOrder, options = searchOptions
        let token = UUID(); sortID = token
        Task {
            let prepared = await Task.detached(priority: .userInitiated) { () -> (FolderListing, [FolderRow]) in
                let value = renamed.map { listing.renaming($0.from, to: $0.to) } ?? listing.removing(Set(moves.map { RemotePathKey($0.from) }))
                return (value, value.visible(query: query, showHidden: hidden, order: order, options: options))
            }.value
            // A listing that arrived meanwhile is the server's own word, and newer.
            guard sortID == token, self.listing?.rows.count == listing.rows.count, self.listing?.path == listing.path,
                  query == filter, hidden == showHidden, order == sortOrder, options == searchOptions else { return }
            self.listing = prepared.0
            withAnimation(RemoteFilesStyle.contentFade) { setVisible(prepared.1) }
            model.cache(prepared.0, id: profile.id, requestedPath: requestedPath)
        }
    }
    /// A listing without the rows a deletion still under way is removing, so that a check made meanwhile
    /// doesn't bring back what is about to go.
    private var pendingDeletion: Set<RemotePathKey> {
        guard let deletion = model.files.deletion, deletion.connectionID == profile.id else { return [] }
        return deletion.paths
    }
    private func rename(_ entry: RemoteEntry, to name: String) {
        guard let listing, canManage else { return }
        let folder = listing.path, profile = profile, model = model
        Task {
            let outcome = await model.moveItems([entry], from: folder, to: folder, profile: profile, named: name)
            let title = "Couldn’t rename “\(RemotePath.displayName(entry.name))”"
            if !outcome.moved.isEmpty { model.files.say("Renamed to “\(RemotePath.displayName(name))”") }
            if let stopped = outcome.stopped, outcome.moved.isEmpty {
                if model.sheet == nil, !outcome.said { model.files.failure = .init(title: title, message: stopped) }
            } else if !outcome.taken.isEmpty {
                model.files.failure = .init(title: title, message: "“\(RemotePath.displayName(name))” is already in this folder. Choose another name.")
            } else if let failure = AppModel.moveFailure(outcome.failures, renaming: true) {
                model.files.failure = failure
            }
        }
    }
    /// What a row opens, or nil for a link that must be resolved first.
    private func destination(of entry: RemoteEntry, page: Int?) -> RemoteEntry? {
        // A link resolved while listing opens its target directly.
        if let target = entry.followingLink() { return target.openingPage(page) }
        return entry.kind == .symlink ? nil : entry.openingPage(page)
    }
    private var keyboardCount: Int { listing == nil ? 0 : searchingSubfolders ? search.rows.count : visible.count }
    private var hasKeyboardRows: Bool { keyboardCount > 0 }
    private func key(at index: Int) -> RemotePathKey {
        searchingSubfolders ? search.rows[index].row.pathKey : visible[index].pathKey
    }
    private var keyboardSelectionIsListed: Bool {
        cursor.key != nil && cursor.offset < keyboardCount && key(at: cursor.offset) == cursor.key
    }
    private func moveKeyboardSelection(_ delta: Int) {
        cursor.move(delta, count: keyboardCount, keyAt: key)
    }
    private func openKeyboardSelection() {
        guard keyboardSelectionIsListed else { return }
        if searchingSubfolders {
            let hit = search.rows[cursor.offset]
            open(hit.row.entry, page: hit.page)
        } else { open(visible[cursor.offset].entry, page: nil) }
    }
    private func open(_ entry: RemoteEntry, page: Int?) {
        if let destination = destination(of: entry, page: page) {
            let route = route(destination)
            // A second tap or a held Return while pushing opens the row once.
            if let workspaceNavigate { workspaceNavigate(route) } else if model.routes.last != route { model.routes.append(route) }
        } else if resolving == nil {
            resolve(entry, page: page)
        }
    }
    private func entryRow(_ row: FolderRow, subtitle: String, visibleSubtitle: String??, snippet: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            LocationRow(name: row.entry.name, subtitle: subtitle, symbol: row.symbol,
                        color: row.entry.effectiveKind == .directory ? RemoteFilesStyle.accent : .secondary,
                        visibleSubtitle: visibleSubtitle)
            if let snippet {
                Text(snippet).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                    .padding(.leading, RemoteFilesStyle.iconColumn + 12)
            }
        }.accessibilityElement(children: .combine)
    }
    private func route(_ entry: RemoteEntry) -> AppModel.Route {
        entry.kind == .directory ? .folder(profile.id, entry.path) : .file(profile.id, entry)
    }
    private func resolve(_ entry: RemoteEntry, page: Int? = nil) {
        guard !model.isDisconnecting else { return }
        let revision = model.sessionRevision
        resolving = entry.path
        resolveTask = Task {
            defer { resolving = nil }
            do {
                let target = try await model.service.resolveEntry(profile: profile, path: entry.path)
                try Task.checkCancellation()
                guard !model.isDisconnecting, model.sessionRevision == revision else { return }
                let routed = RemoteEntry(name: target.name, path: target.path, kind: target.kind,
                                         size: target.size, modifiedAt: target.modifiedAt,
                                         navigationRoot: target.navigationRoot, exportFilename: entry.name).openingPage(page)
                if let workspaceNavigate { workspaceNavigate(route(routed)) } else { model.routes.append(route(routed)) }
            } catch {
                guard !Task.isCancelled, !model.isDisconnecting, model.sessionRevision == revision else { return }
                model.handle(error, profile: profile)
                // A trust or unlock request has its own sheet; an alert would sit on top of it.
                if model.sheet == nil, model.errorMessage == nil { model.errorMessage = error.localizedDescription }
            }
        }
    }
    private func reloadIfNeeded() async {
        let changes = model.folderChangeCount(profile.id, path: path)
        defer { lastChangeCount = changes }
        if listing == nil || lastSessionRevision != model.sessionRevision || lastRefreshID != refreshID {
            await reload()
        } else if model.isForeground, changes != lastChangeCount || !model.isListingFresh(profile.id, path: requestedPath) {
            // An upload or copy that has just arrived shows without a spinner, as any quiet check does.
            await revalidateQuietly()
        }
    }
    /// Checks a folder that's already on screen. Nothing shows unless its rows actually changed, and
    /// failing changes nothing; Refresh or the next connection reports what's wrong.
    private func revalidateQuietly() async {
        let token = requestID, revision = model.sessionRevision
        guard !model.isDisconnecting else { return }
        model.noteForegroundConnection(profile.id)
        let generation = model.listingGeneration(profile.id)
        let found: DirectorySnapshot?
        do { found = try await model.quietListing(profile, path: requestedPath) }
        catch { return }
        guard !Task.isCancelled, token == requestID, !model.isDisconnecting, model.sessionRevision == revision else { return }
        // No session to check it over yet, so this is the moment to connect.
        guard let found else { await reload(); return }
        let current = listing, pending = pendingDeletion
        let prepared = await Task.detached(priority: .utility) { () -> FolderListing? in
            let value = FolderListing(found).removing(pending)
            return value.path == current?.path && value.rows.map(\.entry) == current?.rows.map(\.entry) ? nil : value
        }.value
        guard !Task.isCancelled, token == requestID, !model.isDisconnecting, model.sessionRevision == revision else { return }
        guard model.listingGeneration(profile.id) == generation else { return }
        guard let prepared else {
            if let current { model.cache(current, id: profile.id, requestedPath: requestedPath) }
            return
        }
        let query = filter, hidden = showHidden, order = sortOrder, options = searchOptions
        let rows = await Task.detached(priority: .userInitiated) {
            prepared.visible(query: query, showHidden: hidden, order: order, options: options)
        }.value
        guard !Task.isCancelled, token == requestID, !model.isDisconnecting, model.sessionRevision == revision,
              model.listingGeneration(profile.id) == generation,
              query == filter, hidden == showHidden, order == sortOrder, options == searchOptions else { return }
        sortID = UUID()
        listing = prepared; setVisible(rows)
        appliedFilter = query; appliedShowHidden = hidden; appliedSortOrder = order; appliedSearchOptions = options
        model.cache(prepared, id: profile.id, requestedPath: requestedPath)
    }
    private func reload() async {
        guard !model.isDisconnecting else { loading = false; return }
        // Going to the background isn't a failure of a folder still on screen.
        guard model.isForeground else {
            loading = false
            if listing == nil { error = "Connection paused while the app is in the background." }
            return
        }
        let token = UUID(); requestID = token
        let revision = model.sessionRevision
        let generation = model.listingGeneration(profile.id)
        lastSessionRevision = model.sessionRevision; lastRefreshID = refreshID
        loading = true; error = nil
        model.noteForegroundConnection(profile.id)
        // A check over a live connection isn't connecting again; don't flash the state on Home.
        if model.connectionStates[profile.id] != "Connected" { model.connectionStates[profile.id] = "Connecting…" }
        do {
            let value = try await listShowingPartialRows(token: token)
            let pending = pendingDeletion
            let prepared = await Task.detached(priority: .userInitiated) { FolderListing(value).removing(pending) }.value
            let query = filter, hidden = showHidden, order = sort.orderForListing(at: prepared.path), options = searchOptions
            let rows = await Task.detached(priority: .userInitiated) {
                prepared.visible(query: query, showHidden: hidden, order: order, options: options)
            }.value
            try Task.checkCancellation()
            guard token == requestID, !model.isDisconnecting, model.sessionRevision == revision else { return }
            // This connection failed verification while the listing was on its way.
            guard model.listingGeneration(profile.id) == generation else { loading = false; return }
            sortID = UUID() // Supersede a filter task based on the previous listing.
            sort.receiveListing(at: prepared.path)
            listing = prepared; setVisible(rows)
            appliedFilter = query; appliedShowHidden = hidden; appliedSortOrder = order; appliedSearchOptions = options
            model.cache(prepared, id: profile.id, requestedPath: requestedPath)
            model.markConnected(profile.id)
            if query != filter || hidden != showHidden || order != sortOrder || options != searchOptions { await updateVisible() }
        } catch {
            guard token == requestID, !model.isDisconnecting, model.sessionRevision == revision else { return }
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
                if model.isSecurityError(error) { listing = nil; setVisible([]) }
                model.handle(error, profile: profile)
            } else if model.connectionStates[profile.id] == "Connecting…" {
                // Leaving a folder cancels its connection, so don't keep saying one is under way.
                model.connectionStates[profile.id] = nil
            }
        }
        if token == requestID { loading = false }
    }
    /// With nothing on screen yet, shows rows as they arrive rather than a spinner until the last one.
    /// A folder already on screen keeps its complete rows until the new ones are complete.
    private func listShowingPartialRows(token: UUID) async throws -> DirectorySnapshot {
        guard listing == nil, let progressive = model.service as? any ProgressiveFolderListing else {
            return try await model.service.listDirectory(profile: profile, path: requestedPath)
        }
        let gate = PartialListingGate()
        let update = PartialRowsUpdate { snapshot in await showPartialRows(snapshot, token: token) }
        return try await progressive.listDirectory(profile: profile, path: requestedPath) { snapshot in
            if gate.shouldShow(count: snapshot.entries.count) { update.submit(snapshot) }
        }
    }
    private func showPartialRows(_ snapshot: DirectorySnapshot, token: UUID) async {
        let query = filter, hidden = showHidden, options = searchOptions
        let order = sort.orderForListing(at: snapshot.path)
        let pending = pendingDeletion
        let (prepared, rows) = await Task.detached(priority: .userInitiated) { () -> (FolderListing, [FolderRow]) in
            let value = FolderListing(snapshot).removing(pending)
            return (value, value.visible(query: query, showHidden: hidden, order: order, options: options))
        }.value
        guard !Task.isCancelled, token == requestID, loading, !model.isDisconnecting, query == filter, hidden == showHidden,
              options == searchOptions, prepared.rows.count > listing?.rows.count ?? 0 else { return }
        sort.receiveListing(at: prepared.path)
        sortID = UUID() // Supersede a filter task based on the previous rows.
        listing = prepared; setVisible(rows)
        appliedFilter = query; appliedShowHidden = hidden; appliedSortOrder = order; appliedSearchOptions = options
        if order != sortOrder { await updateVisible() }
    }
    /// Lists subfolders of the canonical folder once typing pauses; a new query, scope, refresh,
    /// disconnect or backgrounding cancels the walk.
    private func searchSubfolders() async {
        let query = searchQuery
        guard searchScope != .folder, !query.isEmpty, let root = listing?.path,
              model.isForeground, !model.isDisconnecting else { search = FolderSearchState(); return }
        let revision = model.sessionRevision
        var key = FolderSearchState.Key(query: query, root: root, includeHidden: showHidden,
                                        sessionRevision: revision, refresh: lastRefreshID, scope: searchScope, options: searchOptions, extraction: extraction)
        guard let contentSource else { search = FolderSearchState(); return }
        let saved = contentSource == .saved
        key.saved = saved
        key.savedAt = saved ? savedIndex?.createdAt : nil
        key.savedGeneration = saved ? contentIndex.generation : 0
        guard !search.isFinished(for: key) else { return }
        cursor = FolderCursor()
        search = FolderSearchState(key: key)
        if saved {
            guard let savedIndex else { search.error = "Saved text is unavailable. Choose Live to search the server."; return }
            do {
                try await Task.sleep(for: .milliseconds(100))
                for try await batch in RemoteFolderSearch.savedResults(matching: query, snapshot: savedIndex,
                        includeHidden: showHidden, options: searchOptions, root: root) {
                    try Task.checkCancellation()
                    guard revision == model.sessionRevision else { return }
                    search.apply(batch, for: key)
                    if let pendingSearchSelection, batch.isFinished {
                        if let i = search.rows.firstIndex(where: { $0.row.pathKey == pendingSearchSelection }) {
                            cursor.select(search.rows[i].row, at: i)
                        }
                        self.pendingSearchSelection = nil
                    }
                }
            } catch { if !Task.isCancelled { search.error = error.localizedDescription } }
            return
        }
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        do {
            let updates = searchScope == .contents
                ? RemoteFolderSearch.contents(matching: query, below: root, profile: profile, service: model.searchService, includeHidden: showHidden,
                    contentLimits: .init(maxFileBytes: extraction.includePDF || extraction.includeOCR ? DocumentPolicy.previewByteLimit : 256 * 1_024),
                    options: searchOptions, extraction: extraction)
                : RemoteFolderSearch.names(matching: query, below: root, profile: profile, service: model.searchService, includeHidden: showHidden, options: searchOptions)
            // The walk can report over a hundred folders a second, far more often than anyone can read
            // and each report re-evaluates this view, so reports are gathered up between refreshes.
            let batcher = FolderSearchBatcher { update in
                guard !Task.isCancelled, model.sessionRevision == revision else { return }
                search.apply(update, for: key)
            }
            // A failure still shows the matches found before it.
            defer { batcher.flush() }
            for try await update in updates {
                guard !Task.isCancelled, model.sessionRevision == revision else { return }
                batcher.add(update)
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), !model.isDisconnecting,
                  model.sessionRevision == revision, search.key == key else { return }
            search.error = error.localizedDescription
            model.handle(error, profile: profile)
        }
    }
    private func revealRequestedFile() {
        guard isFrontmost else { return }
        // Consume on entry, before an uncached listing returns. A newer filter
        // must take precedence over a request to reveal a row.
        if let target = model.takeRevealRequest(on: profile.id, directory: path) {
            pendingFolderSelection = target
            filter = ""; searchScope = .folder; searchOptions = .init(); searchPresented = false
            if RemotePath.isHidden(RemotePath.name(of: target.path)) { showHidden = true }
        }
        guard let target = pendingFolderSelection else { return }
        // A subsequent search supersedes this reveal, including during a slow listing.
        guard filter.isEmpty, searchOptions == .init(), searchScope == .folder else { pendingFolderSelection = nil; return }
        guard listing != nil, !loading, appliedFilter.isEmpty, appliedSearchOptions == .init(), appliedShowHidden == showHidden else { return }
        pendingFolderSelection = nil
        if let index = visible.firstIndex(where: { $0.pathKey == target }) { cursor.select(visible[index], at: index) }
    }
    private func setVisible(_ rows: [FolderRow]) {
        visible = rows; visibleRevision &+= 1
        if !searchingSubfolders { cursor.reconcile(rows) }
        review = nil
    }
    private func updateVisible() async {
        guard let listing else { return }
        guard filter != appliedFilter || showHidden != appliedShowHidden || sortOrder != appliedSortOrder || searchOptions != appliedSearchOptions else { return }
        let token = UUID()
        sortID = token
        // Large folders wait for typing to pause, rather than filter on every keystroke.
        if listing.rows.count > 500 {
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
        }
        let query = filter, hidden = showHidden, order = sortOrder, options = searchOptions
        let results = await Task.detached(priority: .userInitiated) {
            listing.visible(query: query, showHidden: hidden, order: order, options: options)
        }.value
        guard !Task.isCancelled, token == sortID, query == filter, hidden == showHidden, order == sortOrder, options == searchOptions else { return }
        setVisible(results)
        appliedSearchOptions = options
        appliedFilter = query; appliedShowHidden = hidden; appliedSortOrder = order
    }
}

/// A folder's rows, kept apart from `FolderView` so typing, loading and status updates don't diff
/// every row. It redraws only when its rows, keyboard selection or a link being resolved change.
private struct FolderRowList<Row: View>: View, Equatable {
    let rows: [FolderRow]
    let revision: Int
    let selection: RemotePathKey?
    let resolving: String?
    /// Changes when rows are marked or unmarked.
    var marks = 0
    let empty: (title: String, symbol: String, detail: String)?
    var drop: FileDrop? = nil
    let refresh: () async -> Void
    @ViewBuilder let row: (FolderRow) -> Row
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.selection == rhs.selection && lhs.resolving == rhs.resolving
            && lhs.marks == rhs.marks && lhs.empty?.title == rhs.empty?.title
    }
    var body: some View {
        followingKeyboardSelection(selection) {
            List {
                if let empty {
                    ContentUnavailableView(empty.title, systemImage: empty.symbol, description: Text(empty.detail))
                        .listRowSeparator(.hidden)
                }
                // See `FolderRowSections` for why the rows are in sections and why each revision
                // gives the sections new identities.
                ForEach(0..<FolderRowSections.count(for: rows.count), id: \.self) { section in
                    Section {
                        ForEach(rows[FolderRowSections.rows(in: section, of: rows.count)], id: \.pathKey) { row($0).listRowInsets(.vertical, 7) }
                    }
                    .id(FolderRowSections.Identity(revision: revision, section: section))
                }
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await refresh() }
            .ownFocusGroup()
            .background { if let drop { FileDropTarget(drop: drop) } }
        }
    }
}

extension View {
    /// Gives a folder's list its own keyboard focus group.
    ///
    /// UIKit puts the list under a navigation bar's search field in the field's focus group, as its
    /// results. Tab moves between focus groups, so it could reach the search field but never the
    /// rows, and the field was the only stop in the window. SwiftUI has no focus group modifier on
    /// iOS, so this sets UIKit's on the list's collection view.
    func ownFocusGroup() -> some View { background(FocusGroupClaim()) }
}

/// Sits behind a list, which SwiftUI draws as a collection view beside it, and sets that
/// collection view's focus group: the nearest collection view that covers this view's frame.
private struct FocusGroupClaim: UIViewRepresentable {
    static let identifier = "dev.iris.RemoteFiles.folder-rows"
    func makeUIView(context: Context) -> Marker { Marker() }
    func updateUIView(_ marker: Marker, context: Context) { marker.listMayHaveChanged() }
    final class Marker: ListBackgroundMarker {
        override func listMayHaveChanged() {
            guard let list = nearestList(), list.focusGroupIdentifier != FocusGroupClaim.identifier else { return }
            list.focusGroupIdentifier = FocusGroupClaim.identifier
        }
    }
}

/// A view that sits behind a list and finds the collection view SwiftUI draws that list as: the nearest
/// collection view that covers this view's frame, on this view's own screen.
class ListBackgroundMarker: UIView {
    init() { super.init(frame: .zero); isUserInteractionEnabled = false; isAccessibilityElement = false }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func didMoveToWindow() { super.didMoveToWindow(); listMayHaveChanged() }
    override func layoutSubviews() { super.layoutSubviews(); listMayHaveChanged() }
    func listMayHaveChanged() {}
    /// The view of the view controller this marker is in: one screen's own views. A push or pop puts another
    /// screen's list beside this one for a moment, in the same place, and the search must not reach it.
    var screen: UIView? { screenController?.viewIfLoaded }
    var screenController: UIViewController? {
        var responder = next
        while let current = responder {
            if let controller = current as? UIViewController { return controller }
            responder = current.next
        }
        return nil
    }
    func nearestList() -> UICollectionView? {
        guard let window, bounds.width > 0, bounds.height > 0 else { return nil }
        let frame = convert(bounds, to: window), screen = screen
        var ancestor = superview
        while let view = ancestor {
            if let list = Self.list(in: view, matching: frame, window: window) { return list }
            if view === screen { return nil }
            ancestor = view.superview
        }
        return nil
    }
    private static func list(in view: UIView, matching frame: CGRect, window: UIWindow) -> UICollectionView? {
        if let list = view as? UICollectionView {
            // A list runs on under the bars, beyond the frame SwiftUI lays it out in. Its bounds
            // move as it scrolls, so compare where it sits, not what it shows.
            let placed = list.superview?.convert(list.frame, to: window) ?? .null
            return placed.contains(frame.insetBy(dx: 1, dy: 1)) ? list : nil
        }
        for child in view.subviews where !(child is ListBackgroundMarker) {
            if let found = list(in: child, matching: frame, window: window) { return found }
        }
        return nil
    }
}

/// What a folder's list does with files dragged onto it from another app.
struct FileDrop {
    /// Asked when a drag arrives and again when it is dropped.
    let accepts: @MainActor () -> Bool
    /// Whether a drag this list would take is over it.
    let targeted: @MainActor (Bool) -> Void
    let perform: @MainActor ([NSItemProvider]) -> Void
}

/// Sits behind a folder's list and takes drops for it. A SwiftUI `onDrop` around the list was not offered
/// a file dragged from Files and held over the list, which is all of a folder's screen (iOS 27.2), so the
/// list's collection view is answered for directly, as its drop delegate (`Coordinator`).
struct FileDropTarget: UIViewRepresentable {
    let drop: FileDrop
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> Marker {
        let marker = Marker(); marker.coordinator = context.coordinator; context.coordinator.marker = marker; return marker
    }
    func updateUIView(_ marker: Marker, context: Context) {
        context.coordinator.drop = drop
        marker.listMayHaveChanged()
    }
    /// Takes the target off its list and parts the two for good: a look for the list that was already
    /// waiting to run, after a return to the screen or a transition, then finds nothing to put back.
    static func dismantleUIView(_ marker: Marker, coordinator: Coordinator) {
        coordinator.attach(to: nil)
        coordinator.marker = nil; coordinator.drop = nil
        marker.coordinator = nil
    }

    final class Marker: ListBackgroundMarker {
        weak var coordinator: Coordinator?
        /// Puts the target on this screen's list once the list can be found. It stays there while the screen
        /// is covered by another, so going back needs nothing, and comes off only with the view; a target
        /// left on a list it is no longer behind declines every drag (`Coordinator.accepts`).
        override func listMayHaveChanged() {
            guard window != nil, let list = nearestList() else { return }
            coordinator?.attach(to: list)
        }
        /// Coming back on screen, the list may be put back after this view, with no layout of this view to
        /// follow, so look again once the views are in place and once any push or pop has finished.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.listMayHaveChanged() }
            screenController?.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in self?.listMayHaveChanged() }
        }
    }

    /// Answers for the list as its drop delegate, in front of the one SwiftUI gave it.
    ///
    /// A collection view with a drop delegate has a drop interaction of its own, and SwiftUI's list always
    /// gives it one, which forbids a drop on a row. A second interaction beside that one lost to it wherever
    /// there was a row: it took a file dropped on the empty part of a folder and never one dropped on a row,
    /// which is where a file dropped on a folder with anything in it lands (found on an iPad; the callbacks
    /// were enter, one update, exit, and no drop). So there is one interaction, the list's, and this answers
    /// it for files while the folder can take them and hands everything else to SwiftUI's delegate.
    @MainActor final class Coordinator: NSObject, UICollectionViewDropDelegate {
        var drop: FileDrop?
        weak var marker: Marker?
        private weak var list: UICollectionView?
        /// The delegate the list had, which still answers for whatever this doesn't take.
        private weak var listsOwn: (any UICollectionViewDropDelegate)?
        func attach(to list: UICollectionView?) {
            if let old = self.list, old !== list, old.dropDelegate === self { old.dropDelegate = listsOwn }
            if list !== self.list { listsOwn = nil }
            self.list = list
            // Also when the list is the same one: SwiftUI may have put its own delegate back.
            guard let list, list.dropDelegate !== self else { return }
            // Never another target: were two ever behind one list, each would otherwise come to pass on to the
            // other. Whichever is in front passes on to the list's own.
            var own = list.dropDelegate
            while let other = own as? Coordinator { own = other.listsOwn }
            listsOwn = own
            list.dropDelegate = self
        }
        /// Whether a drag may be taken here now: the folder can take an upload, and the list the drag is over
        /// is still the one this target is behind. A list this target was once behind takes nothing for it.
        private func accepts(_ list: UICollectionView) -> Bool {
            guard let marker, marker.window != nil, let own = marker.nearestList(), list === own else {
                DispatchQueue.main.async { [weak self] in self?.marker?.listMayHaveChanged() }
                return false
            }
            return drop?.accepts() == true
        }
        func takes(_ session: any UIDropSession, on list: UICollectionView) -> Bool {
            accepts(list) && session.hasItemsConforming(toTypeIdentifiers: UploadDrop.types.map(\.identifier))
        }
        func collectionView(_ list: UICollectionView, canHandle session: any UIDropSession) -> Bool {
            // A delegate that doesn't say is taken by UIKit to handle every session.
            takes(session, on: list) || (listsOwn?.collectionView?(list, canHandle: session) ?? (listsOwn != nil))
        }
        func collectionView(_ list: UICollectionView, dropSessionDidEnter session: any UIDropSession) {
            if takes(session, on: list) { drop?.targeted(true) }
            listsOwn?.collectionView?(list, dropSessionDidEnter: session)
        }
        func collectionView(_ list: UICollectionView, dropSessionDidUpdate session: any UIDropSession,
                            withDestinationIndexPath destination: IndexPath?) -> UICollectionViewDropProposal {
            // The whole folder is the destination, whichever row the file is over.
            if takes(session, on: list) { return UICollectionViewDropProposal(operation: .copy) }
            return listsOwn?.collectionView?(list, dropSessionDidUpdate: session, withDestinationIndexPath: destination)
                ?? UICollectionViewDropProposal(operation: .cancel)
        }
        func collectionView(_ list: UICollectionView, dropSessionDidExit session: any UIDropSession) {
            drop?.targeted(false)
            listsOwn?.collectionView?(list, dropSessionDidExit: session)
        }
        func collectionView(_ list: UICollectionView, dropSessionDidEnd session: any UIDropSession) {
            drop?.targeted(false)
            listsOwn?.collectionView?(list, dropSessionDidEnd: session)
        }
        func collectionView(_ list: UICollectionView, performDropWith coordinator: any UICollectionViewDropCoordinator) {
            drop?.targeted(false)
            guard takes(coordinator.session, on: list) else {
                listsOwn?.collectionView(list, performDropWith: coordinator); return
            }
            drop?.perform(coordinator.session.items.map(\.itemProvider))
        }
    }
}

/// Splits a folder's rows into header-less sections, which look the same as one long list.
///
/// To draw each new cell's separator, SwiftUI's `List` finds the cell's row by counting the rows of
/// its section from the start (`ListDiffable.rowIndex(at:)`), so in one long section a cell costs
/// more the further down it is. Scrolled 70% of the way down on an iPad Simulator, the 95th
/// percentile frame was 57 ms in 10,000 rows and 268 ms in 100,000; in sections it was 17 ms in both.
/// Sections have a cost of their own: 2,000 sections of 50 rows took 1.9 s to show 100,000 rows'
/// first cells. A power of two near the square root of the count keeps both small.
///
/// Rows stay sorted, so a row arriving or filtered out shifts every row after it across section
/// boundaries, which SwiftUI diffs as moves between sections: one update while 100,000 rows arrived
/// took 958 ms. So each revision of the rows gets new section identities and replaces the sections
/// whole, which costs about what one long section's update did (143 ms against 112 ms). UIKit keeps
/// the scroll offset, so unchanged rows stay where they were.
enum FolderRowSections {
    struct Identity: Hashable { let revision: Int; let section: Int }

    /// Rows per section: the smallest power of two, at least 32, whose square covers `count`.
    /// It changes only when the count crosses a power of four.
    static func size(for count: Int) -> Int {
        var size = 32
        while size * size < count { size *= 2 }
        return size
    }
    static func count(for rows: Int) -> Int {
        let size = size(for: rows)
        return (rows + size - 1) / size
    }
    static func rows(in section: Int, of count: Int) -> Range<Int> {
        let size = size(for: count)
        return section * size ..< min(count, section * size + size)
    }
}

/// Scrolls `list` to keep the keyboard selection in view. The ScrollViewReader is added only once
/// a row is selected, so folders browsed by touch keep their list unchanged. Down and Up start at
/// the first and last row, so the scroll offset this resets doesn't matter.
@MainActor @ViewBuilder private func followingKeyboardSelection(_ selection: RemotePathKey?, @ViewBuilder _ list: () -> some View) -> some View {
    let list = list()
    if selection == nil { list } else {
        ScrollViewReader { proxy in
            list.onChange(of: selection, initial: true) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }
}

#endif
