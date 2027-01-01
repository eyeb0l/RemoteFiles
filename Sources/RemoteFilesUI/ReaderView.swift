#if os(iOS)
import SwiftUI
import RemoteFilesCore
import UIKit
import Textual

struct ReaderView: View {
    /// Set only by the accessibility fixture, which records the request separately from actual
    /// cursor events. Not behind `#if DEBUG`: the lanes' test inventory accepts only `os()`
    /// conditionals in the fixture's sources.
    static var observeTitleFocusRequest: (@MainActor (Bool) -> Void)?
    @Environment(\.workspaceNavigation) private var workspaceNavigate
    @Bindable var model: AppModel
    let profile: ConnectionProfile
    let entry: RemoteEntry
    @State private var preview: DocumentPreview?
    @State private var openAsText = false
    @State private var encoding: ReaderEncoding = .utf8
    @State private var choosingEncoding = false
    @State private var showingInfo = false
    @State private var source = false
    @State private var viewingLog = false
    @AppStorage("readerWrapLines") private var wrapLines = true
    @State private var imageVersion = 0
    @State private var lastImageRefresh = 0
    /// Starts true so the first frame is the placeholder, not the failure view.
    @State private var loading = true
    /// Coming back to this reader checks it quietly, as coming back to a folder does.
    @State private var returning = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    /// Full Screen has a button of its own at the leading end of a wide reader bar. On an iPhone
    /// that end already holds Back, and a second button there would crowd the title, so it is in
    /// Document actions instead.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var titleLanding = ReaderTitleLanding()
    @State private var error: String?
    @State private var refreshID = 0
    @State private var requestID = UUID()
    @State private var copied = false
    @State private var loadedAt: Date?
    /// The remote version of the displayed text, used to revalidate it without a transfer.
    @State private var displayedVersion: RemoteFileVersion?
    @State private var readingPosition = DocumentReadingPosition()
    @State private var lastSessionRevision = -1
    @State private var lastRefreshID = -1
    @State private var linkTask: Task<Void, Never>?
    @State private var linkRequestID = UUID()
    @State private var openingLink = false
    @State private var linkError: String?
    @State private var navigation = ReaderNavigationState()
    @State private var pdfNavigation = PDFNavigationState()
    @State private var headingsPresented = false
    @State private var appliedInitialFragment = false
    @State private var contentRevision = UUID()
    @State private var openedAt = ContinuousClock.now
    @State private var documentArrivedAt: ContinuousClock.Instant?
    /// What saving an edit must put back around the text on screen: a byte order mark, Windows line endings.
    @State private var textFormat = TextFileFormat()
    /// Why the document on screen can't be edited here, or nil if it can.
    @State private var editRefusal: DocumentEditing.Refusal?
    @State private var preparingEdit = false
    /// Changes typed earlier and never saved, waiting to be restored or discarded.
    @State private var recovery: EditRecovery?
    /// Only the text shows, in the reader and in the editor opened from it. The model keeps it, so
    /// that the reader built when a window crosses the workspace boundary carries on full screen.
    private var fullScreen: Bool {
        get { fullScreenBinding.wrappedValue }
        nonmutating set { fullScreenBinding.wrappedValue = newValue }
    }
    private var file: AppModel.FullScreenFile { .init(connectionID: profile.id, path: entry.path) }
    private var fullScreenBinding: Binding<Bool> { model.fullScreen(file) }
    /// The editor is presented above both layouts, so it is the model's rather than this reader's.
    private var editing: EditorDocument? {
        get { model.editor.flatMap { $0.file == file ? $0.document : nil } }
        nonmutating set { model.editor = newValue.map { .init(profile: profile, entry: entry, document: $0) } }
    }
    private struct EditRecovery: Identifiable {
        let id = UUID()
        let draft: EditorDraft
        let document: EditorDocument
    }
    /// A file's bytes as the reader shows them, with what an editor needs to know about them.
    private struct Decoded: Sendable {
        let preview: DocumentPreview
        let format: TextFileFormat
        let refusal: DocumentEditing.Refusal?
    }
    private static func decode(_ bytes: Data, filename: String, encoding: ReaderEncoding, openAsText: Bool) async -> Decoded {
        await Task.detached(priority: .userInitiated) {
            let preview = DocumentPolicy.decode(bytes, filename: filename, encoding: encoding, openAsText: openAsText)
            return Decoded(preview: preview, format: TextFileFormat(data: bytes), refusal: DocumentEditing.refusal(for: preview))
        }.value
    }
    private struct ContentIdentity: Hashable { let revision: UUID; let images: Int }
    private struct VoiceOverArrival: Equatable {
        let documentArrivedAt: ContinuousClock.Instant?
        let highlights: Int
    }
    private var bottomBar: ReaderBottomBar {
        if kind == .pdf { return pdfNavigation.bottomBar }
        return ReaderBottomBar(findTitle: kind.findTitle, find: startFind,
                               headings: navigation.headings.isEmpty ? nil : { headingsPresented = true },
                               source: kind.hasRenderedMode ? $source : nil)
    }
    var body: some View {
        // One view, not a Group: a Group's lifecycle modifiers would run per branch, and leaving the
        // placeholder would count as disappearing and release what just loaded.
        VStack(spacing: 0) {
            if isMedia {
                RemoteMediaView(model: model, profile: profile, entry: entry,
                                kind: kind, refreshID: refreshID,
                                readingPosition: readingPosition, pdfNavigation: pdfNavigation)
            } else if kind == .certificate {
                RemoteCertificateView(model: model, profile: profile, entry: entry, refreshID: refreshID)
            } else if kind == .protectedCertificate {
                ProtectedCertificateView(filename: entry.name, saveAction: "Save Original to Files")
                    .task { await model.recordRecent(profile: profile, entry: entry) }
            } else if let preview, model.isForeground {
                switch preview {
                case .text(let text, let markdown, let hiddenKeys):
                    if let readOnlyReason {
                        Text(readOnlyReason)
                            .font(.footnote).foregroundStyle(.secondary).padding(.vertical, 4)
                    }
                    if hiddenKeys > 0 { HiddenPrivateKeyNotice(count: hiddenKeys, saveAction: "Save Original to Files") }
                    DirectionCharacterNotice(text: text)
                    DocumentContentView(text: text, markdown: markdown, source: source, filename: entry.name, location: .init(profile: profile, path: entry.path, canonicalRoot: entry.canonicalRoot), resolver: model.resources, readingPosition: readingPosition, openDocumentLink: openLink, wrapLines: wrapLines, navigation: navigation).id(ContentIdentity(revision: contentRevision, images: imageVersion))
                    .textual.structuredTextStyle(.reader)
                    .transition(.opacity)
                case .privateKey: PrivateKeyFileView(filename: entry.name, saveAction: "Save Original to Files")
                case .empty: ContentUnavailableView("This file is empty", systemImage: "doc", description: Text("Refresh after it has been updated on the server."))
                case .unsupportedFileType:
                    ContentUnavailableView {
                        Label("Preview not available", systemImage: "doc")
                    } description: {
                        Text("This file type has no preview. Try reading it as plain text up to 2 MiB.")
                    } actions: {
                        Button("Open as Text") { reopen(as: .utf8) }.buttonStyle(.borderedProminent)
                    }
                case .unsupportedEncodingOrBinary:
                    ContentUnavailableView {
                        Label("Can’t display this file", systemImage: "doc")
                    } description: {
                        Text("This file contains binary data or isn’t valid \(encoding.rawValue) text.")
                    } actions: {
                        encodingButton.buttonStyle(.bordered)
                    }
                case .tooLarge:
                    if LogWindow.canRead(entry) {
                        ContentUnavailableView {
                            Label("Large Log", systemImage: "text.alignleft")
                        } description: {
                            Text("Read up to 8 MiB to check for private keys before showing the last 200 lines.")
                        } actions: {
                            Button("Last 200 Lines") { viewingLog = true }.buttonStyle(.borderedProminent)
                        }
                    } else {
                        infoView("Too Large to Preview", detail: Self.largeDocumentMessage(size: entry.size))
                    }
                }
            } else if loading || preview != nil {
                // A kept document isn't shown only while the app is returning from the background.
                LoadingPlaceholder(label: "Reading document…", shape: .document)
            } else {
                ContentUnavailableView {
                    Label("Couldn’t read document", systemImage: "doc.badge.ellipsis")
                } description: { Text(error ?? "You can return to the folder or try again.") }
                actions: {
                    Button("Try Again") { refreshID += 1 }.buttonStyle(.bordered)
                    OpenOfflineCopyButton(model: model, profile: profile, entry: entry)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(RemoteFilesStyle.contentFade, value: preview == nil)
        .safeAreaBar(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if navigation.isFinding { ReaderFindBar(navigation: navigation, inSource: showsSource, isCovered: headingsPresented) }
                if openingLink {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Opening linked file…").font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                        Button { cancelLink() } label: {
                            Text("Cancel").font(.footnote).frame(minHeight: 44).padding(.horizontal, 6).contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                    }.padding(.leading, 20).padding(.trailing, 14)
                }
            }
        }
        // The native bottom toolbar spans the split view's folder and reader columns.
        // In the workspace, keep the controls and their scroll edge inside the reader.
        .safeAreaBar(edge: .bottom, spacing: 0) {
            if workspaceNavigate != nil, !fullScreen, hasBottomBar {
                bottomBar.workspaceControls
            }
        }
        .contentStatus(progress: !loadsOwnContent && preview != nil && loading && !returning ? "Updating…" : nil,
                       failure: !loadsOwnContent && preview != nil ? error.map { "Previously loaded copy · \($0)" } : nil,
                       retry: { refreshID += 1 })
        // Outside the Find and status bars, so that its controls stay above them.
        .textFullScreen(fullScreenBinding, identifier: "reader-exit-full-screen") {
            if canEdit {
                Button("Edit", systemImage: "square.and.pencil") { beginEditing() }
                    .disabled(!model.canEditFiles || preparingEdit)
                    .accessibilityIdentifier("full-screen-edit")
            }
        }
        .background(Color(uiColor: .systemBackground))
        .sheet(isPresented: $showingInfo) {
            FileInfoView(model: model, profile: profile, entry: entry, readOnly: error != nil || readOnlyReason != nil)
        }
        .sheet(isPresented: $choosingEncoding) {
            NavigationStack {
                List {
                    Section {
                        ForEach(ReaderEncoding.allCases, id: \.self) { choice in
                            Button(choice.rawValue) { choosingEncoding = false; reopen(as: choice) }
                        }
                    } footer: {
                        Text(openAsText ? "Open as Text is read-only in every encoding." : "Other encodings open read-only. Editing requires UTF-8.")
                    }
                }
                .navigationTitle("Open with Encoding")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { choosingEncoding = false } } }
            }.coversKeyboardCommands()
        }
        .sheet(isPresented: $viewingLog) {
            LogViewer(model: model, profile: profile, entry: entry).coversKeyboardCommands()
        }
        .navigationTitle(RemotePath.displayName(entry.name))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                ReaderTitle(text: RemotePath.displayName(entry.name), landing: titleLanding, isActive: isFrontmost && model.isForeground)
                    .fitsToolbarSlot()
            }
            if showsText, horizontalSizeClass == .regular {
                ToolbarItem(placement: .topBarLeading) {
                    EnterFullScreenButton(isOn: fullScreenBinding).accessibilityIdentifier("reader-full-screen")
                }
            }
            if canEdit {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit", systemImage: "square.and.pencil") { beginEditing() }
                        .disabled(!model.canEditFiles || preparingEdit)
                        .accessibilityIdentifier("reader-edit")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if showsText, horizontalSizeClass != .regular {
                        EnterFullScreenButton(isOn: fullScreenBinding).accessibilityIdentifier("reader-full-screen")
                    }
                    Section {
                        Button("Get Info", systemImage: "info.circle") { showingInfo = true }
                        if showsText { encodingButton }
                        Button("Refresh", systemImage: "arrow.clockwise") { refreshID += 1 }
                        if model.canReveal(profile, entry: entry) {
                            Button("Show in Folder", systemImage: "folder") { model.reveal(profile, entry: entry) }
                        }
                        OfflinePinActions(model: model, profile: profile, entry: entry)
                    }
                    if voiceOverEnabled, pdfNavigation.ready { Section { pdfNavigation.menu } }
                    if let editObstacle {
                        Section(editObstacle) {
                            Button("Can’t Edit Here", systemImage: "pencil.slash") {}.disabled(true)
                        }
                    }
                    if case .text(let text, _, _) = preview {
                        // VoiceOver reaches the bottom bar after the whole document; these are a shortcut.
                        if voiceOverEnabled {
                            Section {
                                Button(kind.findTitle, systemImage: "magnifyingglass") { startFind() }
                                if !navigation.headings.isEmpty {
                                    Button("Headings", systemImage: "list.bullet.indent") { headingsPresented = true }
                                }
                            }
                        }
                        Section {
                            if showsSource {
                                if SourceLayout.needsBoundedLayout(text) {
                                    Label("Long documents always wrap", systemImage: "arrow.turn.down.left")
                                } else {
                                    Toggle("Wrap Lines", systemImage: "arrow.turn.down.left", isOn: $wrapLines)
                                }
                            }
                            Button(copied ? "Source Copied" : "Copy Source", systemImage: copied ? "checkmark" : "doc.on.doc") { SourceClipboard.copy(text); copied = true }
                        }
                    }
                    Section(loadedAt.map { "Loaded \($0.formatted(date: .omitted, time: .shortened)) · \(profile.name)" } ?? profile.name) {
                        Button("Disconnect", systemImage: "network.slash") { Task { await model.disconnect(profile) } }
                    }
                } label: { Label("Document actions", systemImage: "ellipsis") }
            }
            if workspaceNavigate == nil, hasBottomBar { bottomBar }
        }
        .background {
            ReaderAppearance(appeared: {
                titleLanding.appeared = true
                titleLanding.focusIfReady()
            }, disappeared: { titleLanding.appeared = false })
                .frame(width: 0, height: 0)
        }
        .sensoryFeedback(.success, trigger: copied) { _, now in now }
        .modifier(OriginalFileExportControl(profile: profile, entry: entry.selectedForTransfer, allowedRoot: entry.selectionRoot,
                                            exporter: model.originalExporter, isEnabled: model.isForeground && !model.isDisconnecting,
                                            onError: { error in
                                                model.handleTransferFailure(error, profile: profile)
                                                return model.sheet != nil || model.errorMessage != nil
                                            }))
        .alert("Couldn’t open link", item: $linkError) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
        .onChange(of: model.lastSave?.id) { _, _ in
            guard readOnlyReason == nil, let save = model.lastSave, save.file == file else { return }
            Task { await showSaved(save.bytes, version: save.version) }
        }
        .alert("Restore unsaved changes?", item: $recovery) { found in
            Button("Restore") {
                let document = found.document
                editing = EditorDocument(text: document.text, format: document.format, version: found.draft.baseVersion ?? document.version,
                                         recovered: found.draft.text, opening: document.opening)
            }
            Button("Discard", role: .destructive) {
                // In turn with the editor's own keeping and removing, so nothing kept earlier comes after it.
                if let drafts = model.editorDrafts {
                    let id = profile.id, path = entry.path
                    model.afterEarlierDraftWork { await drafts.remove(connectionID: id, path: path) }
                }
                editing = found.document
            }
            Button("Cancel", role: .cancel) {}
        } message: { found in
            Text("Changes from \(QuietDate.saved(found.draft.keptAt)) were kept on this device and never saved to the server.")
        }
        .readerHeadings(isPresented: $headingsPresented, navigation: navigation, source: $source)
        .task(id: navigation.findWork(inSource: showsSource)) {
            await navigation.search(inSource: showsSource)
        }
        .onAppear { openedAt = .now }
        .onChange(of: showsLoadingPlaceholder) { wasShown, isShown in
            if wasShown, !isShown { documentArrivedAt = .now }
        }
        .task(id: VoiceOverArrival(documentArrivedAt: documentArrivedAt, highlights: readingPosition.sourceHighlights)) {
            await moveVoiceOverToArrivedDocument()
        }
        .task(id: "\(model.isForeground)-\(model.sessionRevision)-\(refreshID)") { await reloadIfNeeded() }
        .onChange(of: loading) { _, isLoading in if !isLoading { returning = false } }
        .onDisappear {
            returning = true
            releaseInactiveContent()
            Task { await readingPosition.flush() }
        }
        .onChange(of: model.isForeground) { _, active in
            cancelLink()
            if !active { releaseInactiveContent(keepPreview: true); Task { await readingPosition.flush() } }
        }
        .onChange(of: model.sessionRevision) { _, _ in cancelLink() }
        .onChange(of: source) { _, source in navigation.readingModeChanged(source: source, kind: kind) }
        // Full screen is for reading text; anything else the file turns out to be gets the bars back.
        .onChange(of: showsText) { _, text in if !text { fullScreen = false } }
        .preference(key: ReaderFullScreenKey.self, value: fullScreen)
        .focusedSceneValue(\.readerCommands, isFrontmost ? commands : nil)
    }
    /// The workspace shows one reader; a stack has only its top route on screen. A library sheet
    /// covers it; sheets it presents itself use `coversKeyboardCommands()`.
    private var isFrontmost: Bool {
        guard model.sheet == nil else { return false }
        return workspaceNavigate != nil || model.routes.last == .file(profile.id, entry)
    }
    /// Text, or a text file saved empty: only text files reach the preview as empty.
    private var showsText: Bool {
        switch preview {
        case .text, .empty: return true
        default: return false
        }
    }
    private var hasBottomBar: Bool {
        if case .text = preview { return true }
        return pdfNavigation.ready
    }
    private func startFind() { navigation.startFind(kind: kind, source: &source) }
    private var commands: ReaderCommandActions {
        var actions = ReaderCommandActions(context: "\(profile.id)|\(entry.path)", refresh: { refreshID += 1 }, showsSource: source)
        if case .text = preview {
            actions.find = startFind
            navigation.configure(&actions, inSource: showsSource) { headingsPresented = true }
        }
        if kind == .pdf { pdfNavigation.configure(&actions) }
        if kind.hasRenderedMode { actions.toggleSource = { source.toggle() } }
        if showsText || fullScreen { actions.toggleFullScreen = { withAnimation { fullScreen.toggle() } } }
        actions.isFullScreen = fullScreen
        if canEdit, model.canEditFiles, !preparingEdit { actions.edit = { beginEditing() } }
        return actions
    }
    /// A manual preview has no matching editor conflict-comparison route.
    private var readOnlyReason: String? {
        if !encoding.allowsEditing { return "\(encoding.rawValue) · Read-only. Editing requires UTF-8." }
        if openAsText { return "Open as Text is read-only. Editing requires a supported text file." }
        return nil
    }
    private var canEdit: Bool { showsEditableText && editObstacle == nil }
    private var showsEditableText: Bool { model.fileEditor != nil && !loadsOwnContent && showsText }
    /// Why text on screen can't be edited from here, for the menu to say. A save is checked against the
    /// version that was read, so text is edited only when the server has just given it with one.
    private var editObstacle: String? {
        guard showsEditableText else { return nil }
        if let readOnlyReason { return readOnlyReason }
        return Self.editObstacle(refusal: editRefusal, fromSavedSearch: entry.canonicalRoot != nil, stale: error != nil, version: displayedVersion)
    }
    static func editObstacle(refusal: DocumentEditing.Refusal?, fromSavedSearch: Bool, stale: Bool, version: RemoteFileVersion?) -> String? {
        if let refusal { return refusal.explanation }
        if fromSavedSearch { return "This file was opened from a saved search. Open it from its folder to edit it." }
        if stale { return "This copy was loaded earlier, and the server can’t be reached. Refresh to edit." }
        if version == nil {
            return "The server didn’t say when this file was last changed, so a save couldn’t tell whether someone else had changed it."
        }
        return nil
    }
    private func beginEditing() {
        guard canEdit, !preparingEdit, model.editor == nil, let preview else { return }
        let format = textFormat, version = displayedVersion
        // The source view's own place: its text is the editor's, in the same font and measure.
        let anchor = showsSource ? readingPosition.sourceAnchor : nil
        preparingEdit = true
        Task {
            defer { preparingEdit = false }
            let prepared = await Task.detached(priority: .userInitiated) { () -> (Result<String, DocumentEditing.Refusal>, EditorOpeningPosition?) in
                var opening: EditorOpeningPosition?
                if let anchor, case .text(let shown, _, _) = preview {
                    opening = EditorOpeningPosition(character: DocumentEditing.editingOffset(of: anchor.character, in: shown, format: format),
                                                    viewportY: anchor.viewportY)
                }
                return (DocumentEditing.text(of: preview, format: format), opening)
            }.value
            guard case .success(let text) = prepared.0 else { return }
            let document = EditorDocument(text: text, format: format, version: version, opening: prepared.1)
            // A draft still being kept or removed for the editor that has just closed is settled first.
            await model.draftWork?.value
            if let drafts = model.editorDrafts, let draft = await drafts.draft(for: profile, path: entry.path) {
                // Nothing to restore when what was kept is what the server holds.
                if sameBytes(draft.text, text) {
                    let id = profile.id, path = entry.path
                    model.afterEarlierDraftWork { await drafts.remove(connectionID: id, path: path) }
                } else { recovery = EditRecovery(draft: draft, document: document); return }
            }
            guard canEdit, model.editor == nil else { return }
            editing = document
        }
    }
    /// Shows what the editor has just saved, without reading it back: the bytes are the server's now.
    private func showSaved(_ bytes: Data, version: RemoteFileVersion?) async {
        // A read still under way began before the save, so what it brings is older than this; and so
        // is an earlier save still being prepared when this one lands, which must not be shown over it.
        let token = UUID(); requestID = token
        let saved = await Self.decode(bytes, filename: entry.name, encoding: .utf8, openAsText: openAsText)
        guard token == requestID else { return }
        await prepareReading(saved.preview)
        guard token == requestID else { return }
        if case .text = saved.preview {} else { navigation.clear() }
        preview = saved.preview; textFormat = saved.format; editRefusal = saved.refusal
        contentRevision = navigation.revision; loadedAt = .now; copied = false
        displayedVersion = version
        loading = false; error = nil
        model.cache(bytes, decodedAs: saved.preview, version: version, id: profile.id, path: entry.path)
    }
    /// Bounded source's syntax colours replace its accessibility elements and can send focus
    /// to a tall later line. Keep its first-line correction, after the push and text layout.
    /// Rendered content instead keeps the title as its stable opening target. An untargeted
    /// screen change here can relocate focus to the opening row's old position in the toolbar.
    private func moveVoiceOverToArrivedDocument() async {
        guard showsSource, let documentArrivedAt, ContinuousClock.now < documentArrivedAt + .seconds(10),
              UIAccessibility.isVoiceOverRunning else { return }
        let settled = max(openedAt + .milliseconds(1500), .now + .milliseconds(250))
        try? await Task.sleep(until: settled, clock: .continuous)
        guard !Task.isCancelled, !showsLoadingPlaceholder else { return }
        if let start = readingPosition.sourceVoiceOverStart?() {
            UIAccessibility.post(notification: .screenChanged, argument: start)
        }
        await keepVoiceOverOnTheDocumentStart(arrivedAt: documentArrivedAt)
    }
    /// VoiceOver can land on a later line after that post, with nothing left to send it back. So
    /// check where it lands until it reaches the first line. See "First line not reached" in
    /// docs/CI_HISTORY.md.
    private func keepVoiceOverOnTheDocumentStart(arrivedAt: ContinuousClock.Instant) async {
        var watch = VoiceOverLandingWatch(arrivedAt: arrivedAt)
        while !Task.isCancelled {
            try? await Task.sleep(for: VoiceOverLandingWatch.pollInterval)
            guard !Task.isCancelled, let line = readingPosition.sourceVoiceOverLine else { return }
            switch watch.next(line: line(), now: .now) {
            case .wait: continue
            case .stop: return
            case .correct:
                guard let start = readingPosition.sourceVoiceOverStart?() else { return }
                UIAccessibility.post(notification: .screenChanged, argument: start)
            }
        }
    }
    private func releaseInactiveContent(keepPreview: Bool = false) {
        cancelLink(); requestID = UUID()
        // Keep only the selected reader's bounded original text across suspension,
        // so a failed reconnect can still explain and display the previous copy.
        if !keepPreview { preview = nil; displayedVersion = nil }
        navigation.clear()
        readingPosition.overflowGeometry.releaseInactiveContent()
    }

    private var showsLoadingPlaceholder: Bool {
        !loadsOwnContent && loading && (preview == nil || !model.isForeground)
    }
    private var kind: DocumentKind { openAsText ? .plainText : DocumentPolicy.kind(filename: entry.name) }
    private var encodingButton: some View {
        Button("Open with Encoding…", systemImage: "character.book.closed") { choosingEncoding = true }
            .disabled(preparingEdit || loading)
    }
    private func reopen(as choice: ReaderEncoding) {
        // Invalidate the old request, text, index and version together. Switching back to UTF-8 must
        // never make the previous legacy preview editable, even when the new read fails.
        releaseInactiveContent()
        openAsText = DocumentPolicy.kind(filename: entry.name) == .unsupported
        encoding = choice
        loading = true; error = nil; copied = false
        refreshID += 1
    }
    private var isMedia: Bool { [.image, .pdf, .video, .audio].contains(kind) }
    /// Media and certificates read their own bytes. A certificate file's never reach `preview`, the
    /// document cache, Find or Copy Source, because it can hold a private key.
    private var loadsOwnContent: Bool { isMedia || kind.isCertificateFile }
    private var showsSource: Bool { source || !kind.hasRenderedMode }
    static func largeDocumentMessage(size: UInt64?) -> String {
        let limit = "The document exceeds the 2 MiB preview limit."
        if let size, size > UInt64(DownloadManager.maximumFileBytes) { return limit }
        if let size, size > UInt64(RemoteOriginalExporter.maximumFileBytes) {
            return limit + " Return to the folder to download the original."
        }
        return limit + " Use Save Original to Files to open it in another app."
    }

    static func previewForReadError(
        _ error: Error, filename: String = "", hasTextPreview: Bool = false, allowLogTail: Bool = false
    ) -> DocumentPreview? {
        if case RemoteFileError.tooLarge = error {
            if !hasTextPreview || (allowLogTail && LogWindow.supports(filename)) {
                return .tooLarge
            }
        }
        return nil
    }
    private func infoView(_ title: String, detail: String) -> some View {
        ContentUnavailableView(title, systemImage: "doc", description: Text("\(detail)\n\n\(RemotePath.displayName(entry.name))\n\(entry.size.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) } ?? "Size unavailable")"))
    }
    private func cancelLink() {
        linkRequestID = UUID()
        linkTask?.cancel(); linkTask = nil
        openingLink = false
    }
    private func openLink(_ url: URL) {
        cancelLink()
        let reference: String, fragment: String?
        do {
            switch try DocumentLinkTarget(url) {
            case nil: return
            case .heading(let heading): revealHeading(heading); return
            case .file(let file, let heading): (reference, fragment) = (file, heading)
            }
        } catch { linkError = error.localizedDescription; return }
        guard model.isForeground else {
            linkError = "Connection paused while the app is in the background. Try the link again after returning."
            return
        }
        let token = UUID(); linkRequestID = token
        let revision = model.sessionRevision
        openingLink = true; linkError = nil
        linkTask = Task {
            defer {
                if linkRequestID == token { openingLink = false; linkTask = nil }
            }
            do {
                let target = try await model.service.resolveDocumentLink(profile: profile, documentPath: entry.path, reference: reference)
                try Task.checkCancellation()
                guard linkRequestID == token, model.isForeground, model.sessionRevision == revision else { return }
                if fragment != nil, DocumentPolicy.kind(filename: target.name) != .markdown {
                    linkError = RemoteDocumentLinkError.headingNeedsMarkdown.localizedDescription
                    return
                }
                if target.path.utf8.elementsEqual(entry.path.utf8), let fragment { revealHeading(fragment) }
                else {
                    let route = AppModel.Route.file(profile.id, fragment.map { target.openingHeading($0) } ?? target)
                    if let workspaceNavigate { workspaceNavigate(route) } else { model.routes.append(route) }
                }
            } catch {
                guard !Task.isCancelled, linkRequestID == token, model.isForeground, model.sessionRevision == revision else { return }
                if !(error is RemoteDocumentLinkError) { model.handle(error, profile: profile) }
                // A trust or unlock request has its own sheet; an alert would sit on top of it.
                if model.sheet == nil, model.errorMessage == nil { linkError = error.localizedDescription }
            }
        }
    }
    private func revealHeading(_ fragment: String) {
        if let problem = navigation.show(fragment: fragment) { linkError = problem } else { source = false }
    }
    private func applyInitialFragment() async {
        if !appliedInitialFragment, let passage = entry.passage, let index = navigation.index {
            let rendered = kind == .markdown && !source
            let worker = Task.detached(priority: .userInitiated) { try index.locate(passage, preferRendered: rendered) }
            let result = await withTaskCancellationHandler { try? await worker.value } onCancel: { worker.cancel() }
            guard let result, !Task.isCancelled else { return }
            appliedInitialFragment = true
            if result.source { source = true }
            navigation.locate(passage, result: result)
            return
        }
        guard !appliedInitialFragment, let fragment = entry.headingFragment else { return }
        appliedInitialFragment = true
        revealHeading(fragment)
    }
    private func prepareReading(_ decoded: DocumentPreview, discardingCurrent: Bool = false) async {
        guard case .text(let text, let markdown, _) = decoded else { return }
        await Self.prepareReading(text: text, markdown: markdown, navigation: navigation, mappingSource: entry.passage != nil) {
            await model.prepareReadingPosition(readingPosition, text: text, profile: profile, path: entry.path,
                                               discardingCurrent: discardingCurrent)
        }
    }
    /// Passage navigation supplies its own location. Otherwise the fingerprint and the
    /// search index can be prepared independently before the preview is published.
    static func prepareReading(text: String, markdown: Bool, navigation: ReaderNavigationState, mappingSource: Bool,
                               preparePosition: @MainActor () async -> Void) async {
        async let preparedIndex: Void = navigation.prepare(text: text, markdown: markdown, mappingSource: mappingSource)
        if !mappingSource { await preparePosition() }
        await preparedIndex
    }
    private func reloadIfNeeded() async {
        guard !model.isForeground || preview == nil || lastSessionRevision != model.sessionRevision || lastRefreshID != refreshID else { return }
        await reload()
    }
    private func reload() async {
        guard !model.isDisconnecting else { loading = false; return }
        guard !loadsOwnContent else { return }
        // Going to the background isn't a failure of a document still on screen.
        guard model.isForeground else {
            loading = false
            if preview == nil { error = "Connection paused while the app is in the background." }
            return
        }
        guard kind != .unsupported else {
            preview = (entry.size ?? 0) > UInt64(DocumentPolicy.previewByteLimit) ? .tooLarge : .unsupportedFileType
            loading = false
            return
        }
        model.noteForegroundConnection(profile.id)
        // Opening, returning to the foreground and unlocking revalidate; an explicit Refresh always reads.
        let explicitRefresh = lastRefreshID >= 0 && lastRefreshID != refreshID
        if explicitRefresh { returning = false }
        let token = UUID(); requestID = token
        let revision = model.sessionRevision
        let generation = model.listingGeneration(profile.id)
        // Another request can fail a host-key or key check while this one is under way; what this
        // one read through that connection is then neither shown as new nor cached.
        let isCurrent = { token == requestID && !model.isDisconnecting && model.sessionRevision == revision
            && model.listingGeneration(profile.id) == generation }
        defer { if token == requestID, model.listingGeneration(profile.id) != generation { loading = false } }
        lastSessionRevision = model.sessionRevision; lastRefreshID = refreshID
        loading = true; error = nil
        if let preview, navigation.index == nil {
            await prepareReading(preview)
            guard !Task.isCancelled, isCurrent() else { return }
            contentRevision = navigation.revision
        }
        var knownVersion = preview == nil ? nil : displayedVersion
        if encoding == .utf8, !explicitRefresh, entry.navigationRoot == nil, entry.canonicalRoot == nil, preview == nil, let bytes = model.cachedDocument(profile.id, path: entry.path) {
            let version = model.cachedDocumentVersion(profile.id, path: entry.path)
            let kept = await Self.decode(bytes, filename: entry.name, encoding: encoding, openAsText: openAsText)
            let cached = kept.preview
            await prepareReading(cached)
            guard !Task.isCancelled, isCurrent() else {
                // Nothing is on screen for what was just prepared to describe.
                if token == requestID, model.listingGeneration(profile.id) != generation { navigation.clear() }
                return
            }
            preview = cached; contentRevision = navigation.revision; displayedVersion = version
            textFormat = kept.format; editRefusal = kept.refusal
            knownVersion = version
        }
        do {
            let read = try await model.service.readFileIfChanged(profile: profile, entry: entry,
                                                                 limit: DocumentPolicy.previewByteLimit,
                                                                 since: explicitRefresh ? nil : knownVersion)
            guard case .contents(let bytes, let version) = read else {
                try Task.checkCancellation()
                guard isCurrent() else { return }
                loadedAt = .now
                model.markConnected(profile.id)
                await model.recordRecent(profile: profile, entry: entry)
                await applyInitialFragment()
                if token == requestID { loading = false }
                return
            }
            let fresh = await Self.decode(bytes, filename: entry.name, encoding: encoding, openAsText: openAsText)
            let decoded = fresh.preview
            try Task.checkCancellation()
            guard isCurrent() else { return }
            let oldParts = navigation.index?.parts ?? []
            await prepareReading(decoded)
            try Task.checkCancellation()
            // Nothing newer will replace what was just prepared if this read is discarded, so Find
            // and Headings go back to matching the document still on screen.
            func restoreDiscardedPreparation() async {
                guard token == requestID, model.listingGeneration(profile.id) != generation else { return }
                guard let preview, case .text = preview else { navigation.clear(); return }
                await prepareReading(preview, discardingCurrent: true)
            }
            guard isCurrent() else { await restoreDiscardedPreparation(); return }
            let refreshImages = refreshID != lastImageRefresh
            let references = (oldParts + (navigation.index?.parts ?? [])).compactMap { part -> String? in
                if case .image(let reference, _) = part.content { return reference }; return nil
            }
            var invalidatedFiles: [URL] = []
            let published = try await ReaderReloadPublication.perform(
                clearImages: refreshImages,
                isCurrent: isCurrent,
                clearResources: { invalidatedFiles = await model.resources.invalidateResources(references, in: .init(profile: profile, path: entry.path, canonicalRoot: entry.canonicalRoot)) },
                clearDecoded: { await RemoteImageDecoder.shared.invalidate(files: invalidatedFiles) },
                publish: {
                    if refreshImages { lastImageRefresh = refreshID; imageVersion += 1 }
                    if case .text = decoded {} else { navigation.clear() }
                    preview = decoded; contentRevision = navigation.revision; loadedAt = .now; copied = false
                    textFormat = fresh.format; editRefusal = fresh.refusal
                    displayedVersion = version
                    // Other readers assume cached bytes are UTF-8. Evict any previous copy on a legacy read.
                    model.cache(bytes, decodedAs: encoding == .utf8 ? decoded : .unsupportedEncodingOrBinary,
                                version: version, id: profile.id, path: entry.path)
                    model.markConnected(profile.id)
                    await model.recordRecent(profile: profile, entry: entry)
                })
            guard published else { await restoreDiscardedPreparation(); return }
            await applyInitialFragment()
        } catch {
            guard token == requestID, !model.isDisconnecting, model.sessionRevision == revision else { return }
            let hasTextPreview: Bool = if case .text = preview { true } else { false }
            if !Task.isCancelled, let refusal = Self.previewForReadError(
                error, filename: entry.name, hasTextPreview: hasTextPreview, allowLogTail: entry.navigationRoot == nil
            ) {
                guard isCurrent() else { return }
                preview = refusal; navigation.clear(); displayedVersion = nil; loading = false
                return
            }
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
                if model.isSecurityError(error) { preview = nil; displayedVersion = nil; navigation.clear() }
                model.handle(error, profile: profile)
            }
        }
        if token == requestID { loading = false }
    }
}

/// The title survives replacement of the loading placeholder and document. The native label
/// is a concrete accessibility target; a SwiftUI toolbar focus binding can be ignored even
/// after viewDidAppear. Both the reader's appearance and the title's layout must be ready.
@MainActor private final class ReaderTitleLanding {
    weak var label: UILabel?
    var appeared = false
    var active = false
    private var delivered = false
    func focusIfReady() {
        guard appeared, active, !delivered,
              let label, label.window != nil, !label.bounds.isEmpty else { return }
        // Decide once even in touch mode; enabling VoiceOver later must not hijack reading.
        delivered = true
        let running = UIAccessibility.isVoiceOverRunning
        if running { UIAccessibility.post(notification: .screenChanged, argument: label) }
        ReaderView.observeTitleFocusRequest?(running)
    }
}

private struct ReaderTitle: UIViewRepresentable {
    let text: String
    let landing: ReaderTitleLanding
    let isActive: Bool
    func makeUIView(context: Context) -> Label {
        let label = Label()
        label.font = .preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .label
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.isAccessibilityElement = true
        label.accessibilityTraits.insert(.header)
        label.landing = landing
        return label
    }
    func updateUIView(_ label: Label, context: Context) {
        label.text = text
        landing.label = label
        landing.active = isActive
        landing.focusIfReady()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Label, context: Context) -> CGSize? {
        let size = uiView.intrinsicContentSize
        return CGSize(width: min(proposal.width ?? size.width, size.width), height: size.height)
    }
    static func dismantleUIView(_ label: Label, coordinator: ()) {
        if label.landing?.label === label { label.landing?.label = nil }
        label.landing = nil
    }
    final class Label: UILabel {
        weak var landing: ReaderTitleLanding?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            landing?.focusIfReady()
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            landing?.focusIfReady()
        }
    }
}

/// SwiftUI's onAppear precedes completion of a navigation push. UIKit's appearance
/// callbacks gate the title hand-off, also for an inserted workspace detail with no push.
private struct ReaderAppearance: UIViewControllerRepresentable {
    var appeared: () -> Void
    var disappeared: () -> Void
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.appeared = appeared
        controller.disappeared = disappeared
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.disappeared?()
        controller.appeared = nil
        controller.disappeared = nil
    }
    final class Controller: UIViewController {
        var appeared: (() -> Void)?
        var disappeared: (() -> Void)?
        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            appeared?()
        }
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            disappeared?()
        }
    }
}

/// Decides when VoiceOver has landed partway through a document instead of on its first line.
/// Holding first lets a return already under way finish. Focus reaching any other line means the
/// reader chose it, so that is left alone, as it is once the window ends. The window runs from the
/// document's arrival, so syntax colours restarting the watch cannot extend it.
struct VoiceOverLandingWatch {
    enum Action: Equatable { case wait, stop, correct }
    static let pollInterval: Duration = .milliseconds(250)
    /// Longer than VoiceOver's own return from a tall line, which took under a second in CI.
    static let hold: Duration = .milliseconds(1250)
    static let window: Duration = .seconds(6)
    static let maximumCorrections = 2
    private let deadline: ContinuousClock.Instant
    private var landedLine: Int?
    private var heldSince: ContinuousClock.Instant?
    private var corrections = 0
    init(arrivedAt: ContinuousClock.Instant) { deadline = arrivedAt + Self.window }
    mutating func next(line: Int?, now: ContinuousClock.Instant) -> Action {
        guard line != 0, now < deadline else { return .stop }
        guard let line else {
            heldSince = nil
            return .wait
        }
        if let landedLine, landedLine != line { return .stop }
        landedLine = line
        guard let heldSince else {
            self.heldSince = now
            return .wait
        }
        guard now - heldSince >= Self.hold else { return .wait }
        guard corrections < Self.maximumCorrections else { return .stop }
        corrections += 1
        self.heldSince = now
        return .correct
    }
}
#endif
