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

extension EnvironmentValues {
    /// Has a folder treat its rows as it does with VoiceOver on, which a test can't turn on for itself.
    @Entry var assumesAssistiveFocus = false
}

struct FolderView: View {
    @Environment(\.workspaceNavigation) private var workspaceNavigate
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.assumesAssistiveFocus) private var assumesAssistiveFocus
    @Bindable var model: AppModel
    let profile: ConnectionProfile
    let requestedPath: String
    @State private var listing: FolderListing?
    @State private var freshness = FolderFreshness.current
    @State private var displayedListingGeneration: Int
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
    @State private var applied = VisibleWork()
    @State private var refreshID = 0
    @State private var requestID = 0
    @State private var sortID = UUID()
    @State private var lastSessionRevision: Int
    @State private var lastRefreshID = 0
    @State private var resolving: String?
    @State private var resolveTask: Task<Void, Never>?
    @State private var searchScope = FolderSearchScope.folder
    @State private var contentIndex = FolderContentIndex()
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
    @State private var choosingFolder: FolderTransferLocation?
    @State private var folderChoice: FolderTransferChoice?
    @State private var choosingPhotos = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    /// Photos and videos being copied out of the library before they are queued.
    @State private var preparingPhotos = false
    @State private var uploadConflict: TransferConflictPrompt?
    @State private var dropTargeted = false
    /// `folderChangeCount` as this folder was last listed.
    @State private var lastChangeCount = 0
    /// Marking several rows, to move or delete them together.
    @State private var selecting = false
    @State private var marked = FolderMarks()
    @State private var marksRevision = 0
    @State private var review: SelectionReview?
    @State private var reviewedAction: (SelectionReview, SelectionAction)?
    @State private var preparingSelection = false
    @State private var deleteRevision: Int?
    private var ready: Bool {
        marksRevision == visibleRevision && !preparingSelection && applied == wanted && !searchingSubfolders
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
        _displayedListingGeneration = State(initialValue: model.listingGeneration(profile.id))
        _loading = State(initialValue: cached == nil)
        // Views are made often, so this stays constant time. Another sort follows away from the main actor.
        _visible = State(initialValue: cached?.defaultRows ?? [])
        _sort = State(initialValue: FolderSortSelection(model: model, connectionID: profile.id, canonicalPath: cached?.path))
        _lastSessionRevision = State(initialValue: model.sessionRevision)
    }
    var path: String { listing?.path ?? requestedPath }
    @State private var recovery: Recovery?

    /// Keep only presentation data in the view. The original cause still drives the
    /// trust and unlock sheets, listing invalidation and transport failure handling.
    struct Recovery {
        let home: AppModel.Route?
        let diagnostics: String

        @MainActor init(_ failure: FolderListingFailure, model: AppModel, profile: ConnectionProfile) {
            home = failure.canOpenHome ? .folder(profile.id, "") : nil
            diagnostics = failure.diagnostics
            if failure.stage.signedIn { model.markConnected(profile.id) }
            else if model.connectionStates[profile.id] == "Connecting…" { model.connectionStates[profile.id] = nil }
            model.handle(failure.underlying, profile: profile)
        }
    }

    private var sortOrder: FolderSortOrder { sort.order }
    private var folderEmpty: (title: String, symbol: String, detail: String) {
        filter.isEmpty ? ("This folder is empty", "folder", "Pull down to check for new files.")
            : ("No matching names", "magnifyingglass", "Filtering names in this folder only.")
    }
    @ViewBuilder private var uploadActions: some View {
        if model.supportsTransfers {
            Button("Upload Files…", systemImage: "arrow.up.doc") { choosingUploads = true }
                .disabled(listing == nil || !model.canTransfer)
            Button("Upload Photos…", systemImage: "photo.on.rectangle") { choosingPhotos = true }
                .disabled(listing == nil || !model.canTransfer || preparingPhotos)
        }
        if model.supportsFolderTransfers {
            Button("Upload Folder…", systemImage: "folder.badge.plus") { chooseFolder() }
                .disabled(listing == nil || !model.isForeground)
                .accessibilityIdentifier("upload-folder")
        }
    }
    @ViewBuilder private var connectionActions: some View {
        Button("Connection Details", systemImage: "lock.shield") { showingConnectionDetails = true }
        Button("Disconnect", systemImage: "network.slash") { Task { await model.disconnect(profile) } }
    }
    private var canSelect: Bool { listing != nil && !visible.isEmpty && !searchingSubfolders }
    private var folderControls: some View {
        FolderControls(status: model.demo ? "Demo" : model.connectionStates[profile.id] ?? "Disconnected",
                       supportsUpload: model.supportsTransfers || model.supportsFolderTransfers,
                       select: model.fileManager == nil ? nil : { startSelecting() }, canSelect: canSelect,
                       connection: { connectionActions }, upload: { uploadActions })
    }
    private var folderContent: some View {
        // One view, not a Group: a Group's lifecycle modifiers would run per branch.
        VStack(spacing: 0) {
            // Keep controls outside the list's scrolling insets as its sections are replaced.
            if !selecting && !searchPresented { folderControls }
            if let listing, freshness != .current, !searchingSubfolders {
                FolderListingAge(loadedAt: listing.loadedAt)
            }
            if loading && listing == nil {
                LoadingPlaceholder(label: "Connecting and opening folder…")
            } else if listing == nil {
                ContentUnavailableView {
                    Label("Couldn’t open folder", systemImage: "folder.badge.questionmark")
                } description: { Text(error ?? "Check the connection, then try again.") }
                actions: {
                    VStack {
                        Button("Try Again") { refreshID += 1 }.buttonStyle(.borderedProminent)
                        if let home = recovery?.home {
                            Button("Open Home") {
                                if let workspaceNavigate { workspaceNavigate(home) } else { model.routes.append(home) }
                            }
                        }
                        if !model.demo { Button("Edit Connection") { model.sheet = .connection(profile.id) } }
                        if let diagnostics = recovery?.diagnostics {
                            Button("Copy Diagnostics") { SourceClipboard.copy(diagnostics) }
                        }
                    }.buttonStyle(.bordered)
                }
            } else if searchingSubfolders {
                subfolderResults
            } else {
                FolderRowList(rows: visible, revision: visibleRevision, selection: keyboardSelection, resolving: resolving,
                              marks: markRevision, empty: visible.isEmpty ? folderEmpty : nil, drop: fileDrop, refresh: {
                    await reload(pulling: true)
                }) { row in
                    link(for: row, subtitle: row.subtitle, manageable: true)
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
                       failure: listing == nil ? nil : freshness.failure ?? error.map { "Couldn’t update this folder · \($0)" },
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
                                .disabled(!canSelect)
                        }
                    }
                    if model.supportsTransfers || model.supportsFolderTransfers {
                        Section {
                            uploadActions
                            if model.supportsFolderTransfers {
                                Button("Folder Transfers", systemImage: "folder") { model.sheet = .folderTransfers }
                                    .accessibilityIdentifier("folder-transfers")
                            }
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
                        connectionActions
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
                                supportsFolderTransfers: model.supportsFolderTransfers,
                                perform: { reviewedAction = (value, $0); review = nil }).coversKeyboardCommands()
        }
        .onChange(of: model.folderEditCount(profile.id, path: path)) { showMoved() }
        .onChange(of: searchingSubfolders) { _, searching in if searching, selecting { stopSelecting() } }
        .task(id: ReloadWork(foreground: model.isForeground, session: model.sessionRevision, refresh: refreshID,
                             edits: model.folderEditCount(profile.id, path: path),
                             arrivals: focusIsOnRows ? model.folderArrivalCount(profile.id, path: path) : 0)) { await keepListed() }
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
        .modifier(FolderTransferPrompts(model: model, directory: path, picking: $choosingFolder, choice: $folderChoice))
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
        .task(id: wanted) { await updateVisible() }
        // A saved index of this folder set to update automatically refreshes once it is old enough,
        // whether the folder was listed again or shown from the cache.
        .task(id: SettledWork(path: listing?.path, loading: loading, failed: error != nil, foreground: model.isForeground, session: model.sessionRevision)) {
            guard let listing, !loading, error == nil else { return }
            if isFrontmost { model.prefetchFolders(in: listing, profile: profile) }
            await model.indexUpdates.updateIfDue(profile, root: listing.path, model: model)
        }
        .sheet(isPresented: $showingSearchIndex) {
            SearchIndexView(model: model, profile: profile, root: path, includeHidden: showHidden).coversKeyboardCommands()
        }
        .alert("File Extensions", isPresented: $editingTypes) {
            TextField("md, txt, swift", text: $types).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Apply") { searchOptions.fileExtension = types }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Separate extensions with commas. Leave blank for all types.") }
        .task(id: indexWork) { await observeIndex() }
        .task(id: searchKey) {
            await searchSubfolders()
        }
        .task {
            // Let the listing's own first layout finish; a document opened sooner skips warm-up.
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { ReaderWarmUp.start() }
        }
        .task(id: markRevision) { await updateDownloadCommand() }
        .focusedSceneValue(\.folderCommands, isFrontmost ? commands : nil)
        .sensoryFeedback(.selection, trigger: favouriteToggles)
        // A search left empty returns to this folder, rather than keeping a wider scope in reserve.
        .onChange(of: searchPresented) { _, presented in
            if !presented, filter.isEmpty { searchScope = .folder }
        }
    }
    /// What cancels the listing under way and starts again. An arrival doesn't: see `keepListed`.
    private struct ReloadWork: Equatable { let foreground: Bool, session: Int, refresh: Int, edits: Int, arrivals: Int }
    /// Replacing the rows makes VoiceOver land again, and speak, on whatever is then in the same place. With it
    /// or Switch Control on, each arrival cancels the listing too, so a large folder's rows change once a batch.
    private var focusIsOnRows: Bool { voiceOver || switchControl || assumesAssistiveFocus }
    /// Files dragged in from another app are uploaded to the folder whose list they are dropped on.
    private var fileDrop: FileDrop {
        FileDrop(accepts: { listing != nil && model.canTransfer }, targeted: { dropTargeted = $0 }) { providers in
            guard listing != nil, model.canTransfer else { return }
            let folder: URL
            do { folder = try model.incomingUploadDirectory() }
            catch { model.errorMessage = "The dropped files weren’t uploaded. \(error.localizedDescription)"; return }
            UploadDrop.load(providers, into: folder) { files, skipped, unread in
                if let message = UploadDrop.message(skipped: skipped, unread: unread, supportsFolders: model.supportsFolderTransfers) {
                    model.errorMessage = message
                }
                beginUpload(files, staging: [folder])
            }
        }
    }

    /// Sends files this app holds copies of to this folder. A name the folder already shows is asked about
    /// first; one that appears on the server meanwhile is asked about in Transfers, never written over.
    private func beginUpload(_ files: [URL], staging: [URL] = []) {
        func discard() {
            for file in files { try? FileManager.default.removeItem(at: file) }
            for folder in staging { try? FileManager.default.removeItem(at: folder) }
        }
        guard let listing, !files.isEmpty, model.canTransfer else { discard(); return }
        let directory = listing.path, profile = profile, model = model
        let picked = Set(files.map(\.lastPathComponent))
        let names = listing.rows.map(\.entry.name).filter(picked.contains) // Every spelling of each.
        let taken = files.compactMap { AppModel.heldName(for: $0, among: names) }
        let send: (UploadConflictPolicy?) -> Void = { answer in
            Task {
                await model.enqueueUploads(files, to: profile, directory: directory, taken: names, answer: answer)
                for folder in staging { try? FileManager.default.removeItem(at: folder) }
            }
        }
        if taken.isEmpty { send(nil) } else { uploadConflict = .init(names: taken, total: files.count, resolve: send, cancel: discard) }
    }
    /// What decides which of the listing's rows are shown, and in what order.
    private struct VisibleWork: Equatable {
        var filter = "", showHidden = false, order = FolderSortOrder.name, options = SearchQueryOptions()
        func rows(of listing: FolderListing) -> [FolderRow] {
            listing.visible(query: filter, showHidden: showHidden, order: order, options: options)
        }
    }
    /// What is asked for now; `applied` is what the rows on screen were made for.
    private var wanted: VisibleWork { .init(filter: filter, showHidden: showHidden, order: sortOrder, options: searchOptions) }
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
                var value: SearchIndexSnapshot?, failed = false
                do { value = try await store.load(profile: profile, root: work.root.path) } catch { failed = true }
                guard !Task.isCancelled, work == indexWork else { return }
                if value == nil { contentIndex.invalidate(search: &search) }
                contentIndex.receive(value, for: work, failed: failed)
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
    /// What a wider search would run for now, or nil while there is nothing to search for or in.
    private var searchKey: FolderSearchState.Key? {
        guard searchingSubfolders, model.isForeground, let root = listing?.path, let contentSource else { return nil }
        let saved = contentSource == .saved
        return .init(query: searchQuery, root: root, includeHidden: showHidden, sessionRevision: model.sessionRevision,
                     refresh: lastRefreshID, scope: searchScope, options: searchOptions, extraction: extraction,
                     saved: saved, savedAt: savedIndex?.createdAt, savedGeneration: saved ? contentIndex.generation : 0)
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
            openSelection: keyboardSelectionIsListed ? { openKeyboardSelection() } : nil,
            cancelSelection: selecting && !rowsAreHeld ? { stopSelecting() } : nil,
            fileCommands: fileCommands, performFileCommand: performFileCommand)
    }

    /// Marks take precedence over the arrow cursor. Never silently substitute a different row
    /// for a mark hidden by the filter, or a folder for an ambiguous multi-selection.
    private var focusedEntry: RemoteEntry? {
        guard keyboardSelectionIsListed else { return nil }
        return searchingSubfolders ? search.rows[cursor.offset].row.entry : visible[cursor.offset].entry
    }
    /// A sparse selection can require checking the whole listing. Do that once per mark
    /// change, off the main actor, using the same rows and eligibility as SelectionReview.
    @State private var downloadableMarkRevision: Int?
    private func updateDownloadCommand() async {
        guard marked.count > 0, let listing else { return }
        let revision = markRevision, snapshot = marked
        let rows = snapshot.hidden == 0 ? visible : listing.rows
        let eligible = await Task.detached {
            rows.contains { snapshot.contains($0.pathKey) && DownloadManager.acceptsSelection($0.entry) }
        }.value
        guard !Task.isCancelled, revision == markRevision else { return }
        downloadableMarkRevision = eligible ? revision : nil
    }
    private var fileCommands: Set<FolderFileCommand> {
        guard isFrontmost, !model.editorCovers, !searchFocused, !rowsAreHeld, !newFolder, !newFile,
              renaming == nil, uploadConflict == nil, !choosingUploads, !choosingPhotos, choosingFolder == nil,
              !showingSearchIndex, !showingConnectionDetails, !editingTypes, model.files.failure == nil,
              model.errorMessage == nil, model.isForeground, !model.isDisconnecting,
              model.profile(profile.id) == profile, model.isConnected(profile.id), listing != nil,
              displayedListingGeneration == model.listingGeneration(profile.id),
              !model.foldersAwaitingListing.contains(profile.id) else { return [] }

        var result: Set<FolderFileCommand> = []
        if model.supportsTransfers { result.insert(.transfers) }
        if canManage, model.fileManager is any RemoteFolderCreating { result.insert(.newFolder) }
        if model.canTransfer { result.insert(.upload) }
        guard applied == wanted, !selecting || ready else { return result }
        let focus = focusedEntry
        let count = marked.count
        if count <= 1 && marked.hidden == 0 { result.insert(.copyPath) }
        if canManage, !searchingSubfolders {
            if !visible.isEmpty { result.insert(.selectAll) }
            if count == 1 && marked.hidden == 0 || (count == 0 && focus != nil) { result.insert(.rename) }
            if (count > 0 || focus != nil) && model.files.deletion == nil { result.insert(.delete) }
        }
        // Reading downloadSlots here would redraw the folder on every progress update.
        // The queue checks capacity at submission and SelectionReview filters marked files off-main.
        let canDownload = count > 0 ? canManage && model.files.deletion == nil && downloadableMarkRevision == markRevision
            : focus.map(DownloadManager.acceptsSelection) == true
        if model.downloads != nil, canDownload { result.insert(.download) }
        return result
    }

    /// Resolve the target at invocation. Moving between two files can leave exactly the same
    /// commands enabled, so SwiftUI may still be holding a closure published for the first.
    private func performFileCommand(_ command: FolderFileCommand) {
        guard fileCommands.contains(command), let listing else { return }
        func singleEntry() -> RemoteEntry? {
            if marked.count == 0 { return focusedEntry }
            return visible.first { marked.contains($0.pathKey) }?.entry
        }
        switch command {
        case .selectAll:
            // Replace any marks from an earlier filter, then use the toolbar's off-main work.
            startSelecting()
            markAll(true)
        case .newFolder: newFolder = true
        case .upload: choosingUploads = true
        case .transfers: model.sheet = .transfers
        case .download:
            if marked.count > 0 { prepareSelection(.download) }
            else if let entry = focusedEntry { model.enqueueDownload(profile: profile, entry: entry) }
        case .rename: renaming = singleEntry()
        case .delete:
            if marked.count > 0 { prepareSelection(.delete) }
            else if let entry = focusedEntry { askToDelete([entry]) }
        case .copyPath:
            UIPasteboard.general.string = singleEntry()?.path ?? listing.path
            model.files.say("Path copied")
        }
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
    private func link(for row: FolderRow, subtitle: String, snippet: String? = nil, page: Int? = nil,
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
                entryRow(row, subtitle: subtitle, snippet: snippet)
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
        .modifier(FileInfoMenu(model: model, profile: profile, entry: entry,
                               readOnly: !manageable || displayedListingGeneration != model.listingGeneration(profile.id)) { showInfo in
            if !marking {
                Button("Get Info", systemImage: "info.circle", action: showInfo)
                folderDownloadAction(entry)
                if let destination { OfflinePinActions(model: model, profile: profile, entry: destination, includeHidden: showHidden) }
                if manageable { manageActions(for: entry) }
            }
        })
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // Not a destructive role: that takes the row away before the question has been answered.
            if manageable, !selecting, canManage, model.files.deletion == nil {
                Button("Delete", systemImage: "trash") { askToDelete([entry]) }.tint(.red)
            }
        }
        .listRowBackground(selected || isMarked ? Color.accentColor.opacity(isMarked ? 0.12 : 0.18) : nil)
        .accessibilityAddTraits(selected || isMarked ? .isSelected : [])
        .accessibilityAddTraits(workspaceNavigate != nil ? .isLink : [])
        .accessibilityActions { if !marking { folderDownloadAction(entry) } }
    }
    @ViewBuilder private func folderDownloadAction(_ entry: RemoteEntry) -> some View {
        if entry.isTransferFolder, model.supportsFolderTransfers {
            Button("Download Folder…", systemImage: "arrow.down.circle") { chooseFolder(entry) }
                .accessibilityIdentifier("download-folder")
        }
    }
    private func chooseFolder(_ entry: RemoteEntry? = nil) {
        guard let listing, model.supportsFolderTransfers else { return }
        guard displayedListingGeneration == model.listingGeneration(profile.id) else {
            model.errorMessage = "Refresh this folder and check the connection before transferring it."
            return
        }
        if let problem = model.folderTransferProblem(for: profile) { model.errorMessage = problem; return }
        let location = FolderTransferLocation(target: model.folderTransferTarget(profile), directory: listing.path)
        if let entry { folderChoice = .init(location: location, source: .remote(entry)) }
        else { choosingFolder = location }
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
              applied == wanted, let listing, canManage, model.files.deletion == nil else { return }
        switch action {
        case .visible: marked = value.visibleMarks; markRevision &+= 1
        case .move: model.sheet = .move(profile, listing.path, value.entries, showHidden)
        case .delete: askToDelete(value.entries)
        case .download:
            guard !value.downloads.isEmpty else { return }
            guard value.downloads.count <= model.downloadSlots else { model.errorMessage = "The download queue changed. Review your selection."; return }
            model.enqueueDownloads(profile: profile, entries: value.downloads); stopSelecting()
        case .downloadFolder:
            guard let folder = value.singleFolder else { return }
            chooseFolder(folder)
            if folderChoice != nil { stopSelecting() }
        case .copy: model.sheet = .copy(profile, value.copies)
        case .review: break
        }
    }
    /// One deletion runs at a time, and a second is turned away before it is confirmed, not after.
    private func askToDelete(_ entries: [RemoteEntry]) {
        guard let listing, !entries.isEmpty else { return }
        guard model.files.deletion == nil else {
            model.files.failure = .init(title: "Still deleting", message: "Wait for the deletion under way to finish, or cancel it, then delete \(entries.count == 1 ? "this" : "these").")
            return
        }
        deleteRevision = selecting ? visibleRevision : nil
        deleteRequest = DeleteRequest(entries: entries, profile: profile, folder: listing.path)
    }
    /// Starts the deletion and takes its rows off the screen at once. What the server refuses comes back
    /// when the folder is listed again at the end, with an explanation.
    private func delete(_ request: DeleteRequest) {
        guard let listing, request.matches(listing, on: profile) else {
            model.files.failure = .init(title: "Folder changed", message: "Review the folder and try again.")
            return
        }
        guard canManage, model.files.deletion == nil else { return }
        if let deleteRevision {
            guard selecting, ready, deleteRevision == visibleRevision else {
                model.files.failure = .init(title: "Selection changed", message: "Review the current selection and try again.")
                return
            }
        }
        model.deleteItems(request.entries, in: listing.path, profile: profile)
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
        let work = wanted
        let token = UUID(); sortID = token
        Task {
            let prepared = await Task.detached(priority: .userInitiated) { () -> (FolderListing, [FolderRow]) in
                let value = renamed.map { listing.renaming($0.from, to: $0.to) } ?? listing.removing(Set(moves.map { RemotePathKey($0.from) }))
                return (value, work.rows(of: value))
            }.value
            // A listing that arrived meanwhile is the server's own word, and newer.
            guard sortID == token, self.listing?.rows.count == listing.rows.count, self.listing?.path == listing.path, work == wanted else { return }
            self.listing = prepared.0
            withAnimation(RemoteFilesStyle.contentFade) { setVisible(prepared.1, for: work) }
            model.cache(prepared.0, id: profile.id, requestedPath: requestedPath)
        }
    }
    /// The rows a deletion still under way is removing, left out so that a check made meanwhile doesn't
    /// bring back what is about to go.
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
    private func entryRow(_ row: FolderRow, subtitle: String, snippet: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            // A plain folder's icon already says "Folder", so its row shows only the name.
            LocationRow(name: row.entry.name, subtitle: subtitle, symbol: row.symbol,
                        color: row.entry.effectiveKind == .directory ? RemoteFilesStyle.accent : .secondary,
                        visibleSubtitle: .some(subtitle == "Folder" ? nil : subtitle))
            if let snippet {
                Text(snippet).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                    .padding(.leading, RemoteFilesStyle.iconColumn + 12)
            }
        }.accessibilityElement(children: .combine)
    }
    private func route(_ entry: RemoteEntry) -> AppModel.Route {
        entry.kind == .directory ? .folder(profile.id, entry.path) : .file(profile.id, entry)
    }
    private func resolve(_ entry: RemoteEntry, page: Int?) {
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
    /// Lists the folder if it needs it, then again as uploads and copies arrive in it. What arrives during
    /// a listing waits for it to finish and is covered by one more, so files landing faster than the folder
    /// lists still show as they come, no two listings run at once, and the last always began after the last
    /// arrival. A listing that stalls holds up the next only until the transport's deadline ends it.
    private func keepListed() async {
        // Disconnect changes the session while removing the route. Don't start an arrival
        // observer whose initial value could reopen the folder once the close finishes.
        guard !model.isDisconnecting else { return }
        await reloadIfNeeded()
        let arrivals = Observations { model.folderArrivalCount(profile.id, path: path) }
        for await _ in arrivals where model.folderChangeCount(profile.id, path: path) != lastChangeCount {
            await reloadIfNeeded(forArrivals: true)
        }
    }
    private func reloadIfNeeded(forArrivals: Bool = false) async {
        if forArrivals {
            do { try await arrivalsGathered() } catch { return }
        }
        let changes = model.folderChangeCount(profile.id, path: path)
        if listing == nil || lastSessionRevision != model.sessionRevision || lastRefreshID != refreshID
            || displayedListingGeneration != model.listingGeneration(profile.id) || model.foldersAwaitingListing.contains(profile.id) {
            await reload()
        } else if model.isForeground, changes != lastChangeCount || !model.isListingFresh(profile.id, path: requestedPath) {
            // An upload or copy that has just arrived shows without a spinner, as any quiet check does.
            await revalidateQuietly(forArrivals: forArrivals)
        }
    }
    /// Waits for a moment without another arrival, but no more than half a second for that. Replacing the rows
    /// takes the main thread, which the transfers need too: small files over a fast link would otherwise wait
    /// for rows that the next one replaces. Rows replaced under a question about them would drop it, and a
    /// pull to refresh is listing already, so what has arrived also waits for both.
    private func arrivalsGathered() async throws {
        let limit = ContinuousClock.now + .milliseconds(500)
        var seen: Int
        repeat {
            seen = model.folderArrivalCount(profile.id, path: path)
            try await Task.sleep(for: .milliseconds(100))
        } while rowsAreHeld || pullRefreshing || (seen != model.folderArrivalCount(profile.id, path: path) && ContinuousClock.now < limit)
    }
    /// Whether something chosen among the rows on screen is being asked about or acted on.
    private var rowsAreHeld: Bool {
        preparingSelection || review != nil || reviewedAction != nil || deleteRequest != nil || folderChoice != nil
    }
    /// A pull runs outside keepListed's task. Either can supersede the other, even when
    /// neither has been cancelled. Compare edits too, before SwiftUI restarts keepListed.
    private struct ListingRequest {
        let id: Int, session: Int, generation: Int
        let path: String, edits: Int, changes: Int
    }
    private enum ListingMode { case quiet, pull, foreground }
    private func beginListing(_ mode: ListingMode) -> ListingRequest {
        requestID += 1
        loading = mode != .quiet
        pullRefreshing = mode == .pull
        model.noteForegroundConnection(profile.id)
        return ListingRequest(id: requestID, session: model.sessionRevision, generation: model.listingGeneration(profile.id),
                              path: path, edits: model.folderEditCount(profile.id, path: path),
                              changes: model.folderChangeCount(profile.id, path: path))
    }
    private func isCurrent(_ request: ListingRequest) -> Bool {
        request.id == requestID && model.isForeground && !model.isDisconnecting
            && model.sessionRevision == request.session && model.listingGeneration(profile.id) == request.generation
            && model.folderEditCount(profile.id, path: request.path) == request.edits
    }
    private func finishListing(_ request: ListingRequest) {
        guard request.id == requestID else { return }
        loading = false
        pullRefreshing = false
        // One cut short covered nothing. One that failed isn't tried again until something else changes.
        if !Task.isCancelled, isCurrent(request) { lastChangeCount = request.changes }
    }
    /// Keep the rows on screen. A failed check offers a foreground retry without interrupting
    /// browsing or opening a connection prompt from a background operation.
    private func revalidateQuietly(forArrivals: Bool) async {
        guard !Task.isCancelled, model.isForeground, !model.isDisconnecting else { return }
        let request = beginListing(.quiet)
        defer { finishListing(request) }
        let found: DirectorySnapshot?
        if !forArrivals, freshness == .current { freshness = .cached }
        do { found = try await model.quietListing(profile, path: requestedPath) }
        catch {
            guard !Task.isCancelled, isCurrent(request), !(error is CancellationError) else { return }
            freshness = .refreshFailed
            return
        }
        guard !Task.isCancelled, isCurrent(request) else { return }
        // No session to check it over yet, so this is the moment to connect.
        guard let found else { await reload(); return }
        let loadedAt = Date.now
        while !Task.isCancelled, isCurrent(request) {
            if forArrivals, rowsAreHeld {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                continue
            }
            let current = listing, pending = pendingDeletion, work = wanted
            let prepared = await Task.detached(priority: .utility) { () -> FolderListing? in
                let value = FolderListing(found, loadedAt: loadedAt).removing(pending)
                return value.path == current?.path && value.rows.map(\.entry) == current?.rows.map(\.entry) ? nil : value
            }.value
            let rows = if let prepared { await Task.detached(priority: .userInitiated) { work.rows(of: prepared) }.value } else { [FolderRow]() }
            guard !Task.isCancelled, isCurrent(request) else { return }
            // Rows filtered, sorted, deleted or asked about meanwhile: prepare the same answer again to suit.
            guard work == wanted, pending == pendingDeletion, !(forArrivals && rowsAreHeld) else { continue }
            freshness = .current
            error = nil
            if let prepared {
                sortID = UUID()
                listing = prepared; setVisible(rows, for: work)
            } else {
                // Renew the date without replacing the buffers shared with the visible rows.
                listing?.loadedAt = loadedAt
            }
            if let listing { model.cache(listing, id: profile.id, requestedPath: requestedPath) }
            return
        }
    }
    private func reload(pulling: Bool = false) async {
        guard !Task.isCancelled else { return }
        recovery = nil
        guard !model.isDisconnecting else { loading = false; return }
        // Going to the background isn't a failure of a folder still on screen.
        guard model.isForeground else {
            loading = false
            if listing == nil { error = "Connection paused while the app is in the background." }
            return
        }
        let request = beginListing(pulling ? .pull : .foreground)
        defer { finishListing(request) }
        lastSessionRevision = request.session; lastRefreshID = refreshID
        error = nil
        if listing != nil { freshness = .cached }
        // A check over a live connection isn't connecting again; don't flash the state on Home.
        if model.connectionStates[profile.id] != "Connected" { model.connectionStates[profile.id] = "Connecting…" }
        do {
            let value = try await listShowingPartialRows(request: request)
            try Task.checkCancellation()
            guard isCurrent(request) else { return }
            let pending = pendingDeletion
            let prepared = await Task.detached(priority: .userInitiated) { FolderListing(value).removing(pending) }.value
            var work = wanted
            work.order = sort.orderForListing(at: prepared.path)
            let rows = await Task.detached(priority: .userInitiated) { [work] in work.rows(of: prepared) }.value
            try Task.checkCancellation()
            guard isCurrent(request) else { return }
            sortID = UUID() // Supersede a filter task based on the previous listing.
            sort.receiveListing(at: prepared.path)
            displayedListingGeneration = request.generation
            freshness = .current
            listing = prepared; setVisible(rows, for: work)
            model.cache(prepared, id: profile.id, requestedPath: requestedPath)
            model.didListFolder(on: profile, generation: request.generation)
            await updateVisible() // For anything typed or chosen meanwhile.
        } catch {
            guard isCurrent(request) else { return }
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
                let failure = error as? FolderListingFailure
                if model.isSecurityError(failure?.underlying ?? error) { listing = nil; setVisible([]) }
                if let failure { recovery = Recovery(failure, model: model, profile: profile) }
                else { model.handle(error, profile: profile) }
            } else if model.connectionStates[profile.id] == "Connecting…" {
                // Leaving a folder cancels its connection, so don't keep saying one is under way.
                model.connectionStates[profile.id] = nil
            }
        }
    }
    /// With nothing on screen yet, shows rows as they arrive rather than a spinner until the last one.
    /// A folder already on screen keeps its complete rows until the new ones are complete.
    private func listShowingPartialRows(request: ListingRequest) async throws -> DirectorySnapshot {
        guard listing == nil else {
            return try await model.service.browseDirectory(profile: profile, path: requestedPath, partial: nil)
        }
        let gate = PartialListingGate()
        // Rows overtaken while the previous ones were being prepared are skipped.
        let (partial, continuation) = AsyncStream<DirectorySnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { continuation.finish() }
        Task { for await snapshot in partial { await showPartialRows(snapshot, request: request) } }
        return try await model.service.browseDirectory(profile: profile, path: requestedPath) { snapshot in
            if gate.shouldShow(count: snapshot.entries.count) { continuation.yield(snapshot) }
        }
    }
    private func showPartialRows(_ snapshot: DirectorySnapshot, request: ListingRequest) async {
        let asked = wanted, pending = pendingDeletion
        var work = asked
        work.order = sort.orderForListing(at: snapshot.path)
        let (prepared, rows) = await Task.detached(priority: .userInitiated) { [work] () -> (FolderListing, [FolderRow]) in
            let value = FolderListing(snapshot).removing(pending)
            return (value, work.rows(of: value))
        }.value
        guard !Task.isCancelled, isCurrent(request), loading, asked == wanted,
              prepared.rows.count > listing?.rows.count ?? 0 else { return }
        sort.receiveListing(at: prepared.path)
        sortID = UUID() // Supersede a filter task based on the previous rows.
        listing = prepared; setVisible(rows, for: work)
    }
    /// Lists subfolders of the canonical folder once typing pauses; a new query, scope, refresh,
    /// disconnect or backgrounding cancels the walk.
    private func searchSubfolders() async {
        guard let key = searchKey, !model.isDisconnecting else { search = FolderSearchState(); return }
        guard !search.isFinished(for: key) else { return }
        cursor = FolderCursor()
        search = FolderSearchState(key: key)
        if key.saved {
            guard let savedIndex else { search.error = "Saved text is unavailable. Choose Live to search the server."; return }
            do {
                try await Task.sleep(for: .milliseconds(100))
                for try await batch in RemoteFolderSearch.savedResults(matching: key.query, snapshot: savedIndex,
                        includeHidden: key.includeHidden, options: key.options, root: key.root) {
                    try Task.checkCancellation()
                    guard model.sessionRevision == key.sessionRevision else { return }
                    search.apply(batch, for: key)
                }
            } catch { if !Task.isCancelled { search.error = error.localizedDescription } }
            return
        }
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        do {
            let updates = key.scope == .contents
                ? RemoteFolderSearch.contents(matching: key.query, below: key.root, profile: profile, service: model.searchService, includeHidden: key.includeHidden,
                    contentLimits: .init(maxFileBytes: key.extraction.includePDF || key.extraction.includeOCR ? DocumentPolicy.previewByteLimit : 256 * 1_024),
                    options: key.options, extraction: key.extraction)
                : RemoteFolderSearch.names(matching: key.query, below: key.root, profile: profile, service: model.searchService, includeHidden: key.includeHidden, options: key.options)
            // The walk can report over a hundred folders a second, far more often than anyone can read
            // and each report re-evaluates this view, so reports are gathered up between refreshes.
            let batcher = FolderSearchBatcher { update in
                guard !Task.isCancelled, model.sessionRevision == key.sessionRevision else { return }
                search.apply(update, for: key)
            }
            // A failure still shows the matches found before it.
            defer { batcher.flush() }
            for try await update in updates {
                guard !Task.isCancelled, model.sessionRevision == key.sessionRevision else { return }
                batcher.add(update)
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), !model.isDisconnecting,
                  model.sessionRevision == key.sessionRevision, search.key == key else { return }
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
        guard listing != nil, !loading, applied == wanted else { return }
        pendingFolderSelection = nil
        if let index = visible.firstIndex(where: { $0.pathKey == target }) { cursor.select(visible[index], at: index) }
    }
    /// `work` is what the rows were made for; without it they are a cut of those already shown.
    private func setVisible(_ rows: [FolderRow], for work: VisibleWork? = nil) {
        visible = rows; visibleRevision &+= 1
        if let work { applied = work }
        if !searchingSubfolders { cursor.reconcile(rows) }
        review = nil
    }
    private func updateVisible() async {
        guard let listing, applied != wanted else { return }
        let token = UUID()
        sortID = token
        // Large folders wait for typing to pause, rather than filter on every keystroke.
        if listing.rows.count > 500 {
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
        }
        let work = wanted
        let rows = await Task.detached(priority: .userInitiated) { work.rows(of: listing) }.value
        guard !Task.isCancelled, token == sortID, work == wanted else { return }
        setVisible(rows, for: work)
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
    let marks: Int
    let empty: (title: String, symbol: String, detail: String)?
    let drop: FileDrop?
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

    /// Answers for the list as its drop delegate, in front of the one SwiftUI gave it, which forbids a drop on a
    /// row. A second drop interaction beside the list's loses to it wherever there is a row, so there is only the
    /// list's: this answers it for files while the folder can take them and hands the rest to SwiftUI's delegate.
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
/// To draw each new cell's separator, SwiftUI's `List` counts the rows of its section from the start,
/// so in one long section a cell costs more the further down it is. Thousands of small sections are
/// slow to appear. A power of two near the square root of the count keeps both costs small.
///
/// A row arriving or filtered out shifts every row after it across section boundaries, which SwiftUI
/// diffs slowly, as moves between sections. So each revision of the rows gets new section identities
/// and replaces the sections whole. UIKit keeps the scroll offset, so unchanged rows stay where they
/// were. docs/PERFORMANCE.md has the measurements.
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
