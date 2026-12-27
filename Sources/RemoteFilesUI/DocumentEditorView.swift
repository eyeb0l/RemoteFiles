#if os(iOS)
import SwiftUI
import UIKit
import RemoteFilesCore

/// A text file handed to the editor: the text to type into, and what saving must put back around it.
struct EditorDocument: Identifiable {
    let id = UUID()
    /// The text to edit, with plain line feeds where the file has Windows line endings throughout.
    let text: String
    let format: TextFileFormat
    /// The server's copy the text was read from, which a save must still find there.
    let version: RemoteFileVersion?
    /// Changes typed earlier and never saved, to start from in place of `text`.
    var recovered: String? = nil
    /// Where the reader's source was scrolled to, so that the editor opens on the same lines.
    var opening: EditorOpeningPosition? = nil
    var focusOnOpen = false
}

/// A character of the text, and how far below the top of the view its line was showing.
struct EditorOpeningPosition: Equatable {
    var character: Int
    var viewportY: CGFloat
}

/// Edits one text file over the whole window, so that nothing else in the app can take its place while
/// there are unsaved changes. Save writes to the server and stays; Close asks before discarding anything.
struct DocumentEditorView: View {
    let model: AppModel
    let profile: ConnectionProfile
    let entry: RemoteEntry
    let document: EditorDocument
    /// Only the text shows. Shared with the reader beneath, so that the two go in and out of it together.
    @Binding var fullScreen: Bool
    /// Called after each save with the bytes now on the server, for the reader beneath to show.
    let onSaved: (Data, RemoteFileVersion?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var session: DocumentEditorSession
    @State private var format: TextFileFormat
    @State private var expectation: RemoteSaveExpectation
    @State private var saving = false
    @State private var failure: String?
    @State private var conflict: Conflict?
    @State private var reviewedVersion: RemoteFileVersion?
    @State private var compare = false
    @State private var preview = false
    @State private var copyName = ""
    @State private var copying = false
    @State private var copyNotice: String?
    @State private var line = ""
    @State private var jumping = false
    @AppStorage("editorLineNumbers") private var numbers = false
    @AppStorage("editorWrapLines") private var wrap = true
    @State private var confirmingClose = false
    @State private var closeAfterSave = false
    @State private var saves = 0
    @State private var savedSelection: NSRange?
    /// A save was cut off, so the server may hold it even though it was reported as failed.
    @State private var uncertain = false
    @State private var draftTask: Task<Void, Never>?
    /// Why the last draft couldn't be written. What was typed is then only in this editor.
    @State private var draftFailure: String?

    private enum Conflict: Identifiable {
        case changed, missing
        var id: Self { self }
    }

    init(model: AppModel, profile: ConnectionProfile, entry: RemoteEntry, document: EditorDocument,
         fullScreen: Binding<Bool>, onSaved: @escaping (Data, RemoteFileVersion?) -> Void) {
        self.model = model; self.profile = profile; self.entry = entry; self.document = document; self.onSaved = onSaved
        _fullScreen = fullScreen
        let session = DocumentEditorSession(filename: entry.name, text: document.recovered ?? document.text,
                                            saved: document.recovered == nil ? nil : document.text)
        session.opening = document.opening
        _session = State(initialValue: session)
        _format = State(initialValue: document.format)
        _expectation = State(initialValue: document.version.map { .version($0) } ?? .anything)
    }

    var body: some View {
        NavigationStack {
            EditorTextArea(session: session, numbers: numbers, wrap: wrap)
                .id(ObjectIdentifier(session))
                .ignoresSafeArea(.container, edges: .bottom)
                .contentStatus(progress: saving ? "Saving…" : nil, failure: statusFailure,
                               retry: { if failure == nil { keepDraftNow() } else { save() } })
                .textFullScreen($fullScreen, identifier: "editor-exit-full-screen") {
                    // The bar's Save and its Edited and Saved go with it, so Save stays here, greyed
                    // out while there is nothing to save. Close is in the bar, after leaving full screen.
                    if saving {
                        ProgressView().accessibilityLabel("Saving").frame(width: 38, height: 38)
                    } else {
                        Button("Save", systemImage: "square.and.arrow.down") { save() }
                            .keyboardShortcut("s", modifiers: .command)
                            .disabled(!session.isDirty || !model.canEditFiles)
                            .accessibilityIdentifier("full-screen-save")
                    }
                }
                .background(Color(uiColor: .systemBackground))
                .navigationTitle(RemotePath.displayName(entry.name))
                .navigationSubtitle(subtitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .bottomBar) {
                        Menu("Editor Options", systemImage: "textformat") {
                            Toggle("Line Numbers", isOn: $numbers)
                            Toggle("Wrap Lines", isOn: $wrap)
                            Button("Go to Line…") { line = ""; jumping = true }
                            if DocumentPolicy.kind(filename: entry.name) == .markdown {
                                Button("Preview Markdown") { preview = true }
                            }
                            Button("Save a Copy…") { copying = true }.disabled(saving)
                        }
                        .labelStyle(.titleAndIcon)
                        .accessibilityIdentifier("editor-options")
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button(session.isDirty ? "Cancel" : "Close") { close() }
                            .disabled(saving)
                            .accessibilityIdentifier("editor-close")
                            .confirmationDialog("Save changes to “\(RemotePath.displayName(entry.name))”?", isPresented: $confirmingClose, titleVisibility: .visible) {
                                Button("Save") { closeAfterSave = true; save() }
                                Button("Discard Changes", role: .destructive) { session.discarded = true; discardDraft(); dismiss() }
                                Button("Keep Editing", role: .cancel) {}
                            } message: { Text("Your changes haven’t been saved to the server.") }
                    }
                    // Find is here as well as on the keyboard's own bar and ⌘F, so that it can be reached
                    // with the keyboard put away.
                    ToolbarItem(placement: .topBarTrailing) {
                        EnterFullScreenButton(isOn: $fullScreen)
                            .accessibilityIdentifier("editor-full-screen")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Find", systemImage: "magnifyingglass") { session.view?.showFind() }
                            .accessibilityIdentifier("editor-find")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if saving {
                            ProgressView().accessibilityLabel("Saving")
                        } else {
                            // The shortcut is the button's own as well as the text view's, so ⌘S saves
                            // whether or not the text has the keyboard.
                            Button("Save") { save() }
                                .keyboardShortcut("s", modifiers: .command)
                                .disabled(!session.isDirty || !model.canEditFiles)
                                .accessibilityIdentifier("editor-save")
                        }
                    }
                }
        }
        .tint(RemoteFilesStyle.accent)
        .interactiveDismissDisabled()
        .coversKeyboardCommands()
        .background {
            PresentationKeyHost(keys: editorKeys, enabled: {
                model.isForeground && model.sheet == nil && !jumping && !copying && !confirmingClose &&
                    !preview && !compare && conflict == nil && copyNotice == nil &&
                    session.view?.findInteraction?.isFindNavigatorVisible != true
            }).frame(width: 0, height: 0)
        }
        .focusedSceneValue(\.editorFullScreen, FullScreenCommand(isOn: fullScreen) { [fullScreen = $fullScreen] in
            withAnimation { fullScreen.wrappedValue.toggle() }
        })
        .sensoryFeedback(.success, trigger: saves)
        .onChange(of: session.cursor) {
            if savedSelection != session.view?.selectedRange { savedSelection = nil }
        }
        // The alert leaving says nothing about which answer was given, and it may be told before the
        // button is: only Keep Editing gives up closing after the save.
        .alert(conflictTitle, isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } })) {
            if conflict == .changed { Button("Compare Changes") { followConflict { compare = true } } }
            Button("Save a Copy…") { followConflict { copying = true } }
            if conflict == .missing || reviewedVersion != nil {
                Button(conflict == .missing ? "Save Anyway" : "Replace Server Copy", role: .destructive) {
                    save(checking: reviewedVersion.map(RemoteSaveExpectation.version) ?? .absent)
                }
            }
            Button("Keep Editing", role: .cancel) { conflict = nil; closeAfterSave = false }
        } message: { Text(conflictMessage) }
        .alert("Go to Line", isPresented: $jumping) {
            TextField("Line number", text: $line).keyboardType(.numberPad)
            Button("Go") { session.view?.go(to: Int(line) ?? 1) }.disabled((Int(line) ?? 0) < 1)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Save a Copy", isPresented: $copying) {
            TextField("New file name", text: $copyName).autocorrectionDisabled().textInputAutocapitalization(.never)
            Button("Save Copy") { saveCopy() }.disabled(!UploadRequest.isValidName(copyName) || saving)
            Button("Cancel", role: .cancel) {}
        } message: { Text("The original and its draft will stay unchanged. Choose an unused name in this folder.") }
        .alert("Save a Copy", isPresented: Binding(get: { copyNotice != nil }, set: { if !$0 { copyNotice = nil } })) {
            Button("OK") { copyNotice = nil }
        } message: { Text(copyNotice ?? "") }
        .sheet(isPresented: $compare) {
            EditorReview(model: model, profile: profile, entry: entry, draft: session.text,
                         canLoad: model.canEditFiles && !saving, load: loadServerCopy) { version in
                compare = false
                save(checking: .version(version))
            }
        }
        .sheet(isPresented: $preview) {
            EditorPreview(text: session.view?.text ?? session.initialText, filename: entry.name)
        }
        // A key to unlock or a host to verify is asked for here: nothing beneath this cover can show it.
        .sheet(item: Binding(get: { model.sheet.flatMap { $0.isSecurityPrompt ? $0 : nil } }, set: { if $0 == nil { model.sheet = nil } })) { sheet in
            NavigationStack {
                switch sheet {
                case .trust(let endpoint, let key): TrustView(model: model, endpoint: endpoint, key: key)
                case .changed(let endpoint, let previous, let current): ChangedHostView(model: model, endpoint: endpoint, previous: previous, current: current)
                case .unlock(let identity): UnlockKeyView(model: model, identity: identity)
                default: EmptyView()
                }
            }
            .tint(RemoteFilesStyle.accent)
        }
        .onAppear {
            model.editorCovers = true
            attachSession()
            if document.focusOnOpen { session.view?.becomeFirstResponder() }
            // Recovered changes are still unsaved, so they stay kept until they are saved or discarded.
        }
        .onDisappear {
            model.editorCovers = false
            session.save = nil; session.edited = nil
            if session.needsDraft || draftTask != nil { keepDraftNow() }
        }
        .onChange(of: scenePhase) { _, phase in
            // The app can be ended without warning once it is in the background.
            if phase != .active { keepDraftNow() }
        }
    }

    private var editorKeys: [PresentationKeyHost.Key] {
        [
            .init("Go to Line…", "l", .command) { line = ""; jumping = true },
            .init("Save a Copy…", "s", [.shift, .command]) { if !saving { copying = true } },
            .init("Close", "w", .command) { close() },
            .init("Exit Full Screen", UIKeyCommand.inputEscape, available: fullScreen,
                  when: { session.view?.markedTextRange == nil }) {
                withAnimation { fullScreen = false }
            }
        ]
    }
    private func attachSession() {
        session.save = { save() }
        session.edited = { scheduleDraft() }
    }
    private func loadServerCopy(_ copy: EditorLines.Comparison) {
        guard !saving, model.canEditFiles, model.profile(profile.id) == profile else { return }
        // A fresh text view also retires the discarded draft's undo stack and highlighting work.
        session.save = nil; session.edited = nil; session.discarded = true
        session = DocumentEditorSession(filename: entry.name, text: copy.text)
        attachSession()
        format = copy.format; expectation = .version(copy.version)
        uncertain = false; conflict = nil; reviewedVersion = nil; failure = nil
        compare = false; closeAfterSave = false; savedSelection = nil
        discardDraft()
        onSaved(copy.bytes, copy.version)
    }

    private var subtitle: String {
        if saving { return "Saving…" }
        if session.isDirty { return "Edited" }
        if savedSelection != nil { return "Saved" }
        return session.cursor.subtitle(format: format)
    }
    private var conflictTitle: String {
        conflict == .missing ? "This file is no longer on the server" : "This file changed on the server"
    }
    private var conflictMessage: String {
        switch conflict {
        case .missing: return "It was deleted, moved or renamed after you opened it. Saving puts it back with your text."
        default:
            return "It was changed after you opened it. Replacing puts your text in place of what is there now."
                + (uncertain ? " If an earlier save was cut off or could not be confirmed, it may be that save that changed it." : "")
        }
    }

    private func followConflict(_ present: @escaping @MainActor () -> Void) {
        closeAfterSave = false
        conflict = nil
        Self.afterConflict(in: session.view?.window, present: present)
    }

    /// Allow SwiftUI to dismiss the alert first. If UIKit is still animating it, wait for
    /// the transition before asking the same presenter for another alert or sheet.
    static func afterConflict(in window: UIWindow?, present: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            var controller = window?.rootViewController
            while let presented = controller?.presentedViewController { controller = presented }
            if let transition = controller?.transitionCoordinator,
               transition.animate(alongsideTransition: nil, completion: { _ in present() }) { return }
            present()
        }
    }

    private func close() {
        guard !saving else { return }
        guard session.isDirty else { discardDraft(); dismiss(); return }
        if fullScreen { fullScreen = false }
        // The question hangs from the button and leaves the keyboard live beneath it, so typing is put
        // away first: nothing more goes into the text while it is being asked what to do with it.
        session.view?.resignFirstResponder()
        confirmingClose = true
    }

    private func saveCopy() {
        guard !saving, UploadRequest.isValidName(copyName) else { return }
        let name = copyName, text = session.text, format = self.format
        let path = RemotePath.appending(name, to: RemotePath.parent(of: entry.path))
        saving = true; closeAfterSave = false
        Task {
            defer { saving = false }
            let bytes = await Task.detached { format.data(for: text) }.value
            if let refusal = DocumentEditing.saveRefusal(for: bytes) { copyNotice = refusal.explanation; return }
            do {
                _ = try await model.saveFile(profile: profile, path: path, contents: bytes, expecting: .absent)
                copyName = ""
                copyNotice = "Saved “\(RemotePath.displayName(name))”. You’re still editing the original."
            } catch RemoteSaveError.changed { copyNotice = "That name is already in use." }
            catch {
                copyNotice = error.localizedDescription
                if model.isSecurityError(error) { model.handle(error, profile: profile) }
            }
        }
    }

    private func save(checking checked: RemoteSaveExpectation? = nil) {
        guard !saving else { return }
        guard session.isDirty || checked != nil else {
            if closeAfterSave { dismiss() }
            return
        }
        let sent = session.textForSaving(), text = sent.text, format = self.format, expecting = checked ?? expectation
        saving = true; failure = nil
        Task {
            defer { saving = false }
            let data = await Task.detached(priority: .userInitiated) { format.data(for: text) }.value
            if let refusal = DocumentEditing.saveRefusal(for: data) {
                failure = refusal.explanation; closeAfterSave = false
                return
            }
            do {
                let result = try await model.saveFile(profile: profile, path: entry.path, contents: data, expecting: expecting)
                session.markSaved(sent)
                if let version = result.version {
                    expectation = .version(version); uncertain = false
                } else {
                    // The server did not say what it now holds, so the next save has nothing to be checked
                    // against. It keeps the old version to compare with, which will no longer match: the
                    // save then asks before replacing, where it would otherwise replace unasked.
                    uncertain = true
                }
                session.view?.updateCursor()
                saves += 1; savedSelection = session.isDirty ? nil : session.view?.selectedRange
                UIAccessibility.post(notification: .announcement, argument: "Saved")
                onSaved(data, result.version)
                if session.isDirty {
                    // More was typed while this was being sent. It is not on the server, so the editor
                    // stays, with what it holds kept on this device at once.
                    closeAfterSave = false
                    keepDraftNow()
                } else {
                    discardDraft()
                    if closeAfterSave { dismiss() }
                }
            } catch RemoteSaveError.changed(let version) {
                reviewedVersion = version; conflict = .changed
            } catch RemoteSaveError.missing {
                reviewedVersion = nil; conflict = .missing
            } catch let error as RemoteSaveError {
                closeAfterSave = false
                if error == .interrupted { uncertain = true }
                failure = error.localizedDescription
            } catch {
                closeAfterSave = false
                uncertain = true
                if error is CancellationError {
                    failure = "Saving was interrupted. Your text is still here."
                } else {
                    model.handle(error, profile: profile)
                    failure = model.errorMessage ?? error.localizedDescription
                    model.errorMessage = nil
                }
            }
        }
    }

    // MARK: Unsaved changes kept on this device

    private var statusFailure: String? {
        failure.map { "Not saved · \($0)" } ?? draftFailure.map { "Edits aren’t being kept on this device · \($0)" }
    }
    /// Keeps what has been typed a moment after typing pauses, so that the app being ended in the
    /// background costs at most the last couple of seconds.
    private func scheduleDraft() {
        draftTask?.cancel()
        draftTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            keepDraftNow()
        }
    }
    private func keepDraftNow() {
        draftTask?.cancel(); draftTask = nil
        guard !session.discarded, let drafts = model.editorDrafts else { return }
        guard session.isDirty else { discardDraft(); return }
        let base: RemoteFileVersion?
        if case .version(let version) = expectation { base = version } else { base = nil }
        guard let current = model.profile(profile.id), EditorDraft.routeKey(current) == EditorDraft.routeKey(profile) else { return }
        let draft = EditorDraft(connectionID: profile.id, path: entry.path, text: session.text, baseVersion: base,
                                routeKey: EditorDraft.routeKey(profile))
        model.afterEarlierDraftWork {
            var problem: String?
            do { try await drafts.keep(draft) } catch { problem = error.localizedDescription }
            // A save or a discard may have happened since, leaving nothing to keep.
            await MainActor.run { [problem] in draftFailure = session.needsDraft ? problem : nil }
        }
    }
    private func discardDraft() {
        draftTask?.cancel(); draftTask = nil; draftFailure = nil
        guard let drafts = model.editorDrafts else { return }
        let id = profile.id, path = entry.path
        model.afterEarlierDraftWork { await drafts.remove(connectionID: id, path: path) }
    }
}

extension AppModel.Sheet {
    /// A question about a key or a host, which whatever is in front has to be able to ask.
    var isSecurityPrompt: Bool {
        switch self {
        case .trust, .changed, .unlock: return true
        default: return false
        }
    }
}
#endif
