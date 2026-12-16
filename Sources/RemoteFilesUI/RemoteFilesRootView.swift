#if os(iOS)
import SwiftUI
import RemoteFilesCore
#if canImport(UIKit)
import UIKit
#endif

/// Carries a window's scene phases to its model: going to the background closes what the window holds
/// open, and becoming active again, once that has finished, opens it again.
///
/// Becoming active is acted on only if nothing has happened to the window since, by the time its turn
/// comes. A device being locked reports the scene active for a few hundredths of a second on its way to
/// the background, and a view's own `scenePhase`, read in a task, is the phase the view had when the task
/// was made. Going by that, the window was told it was in front after it had been told it was in the
/// background: with the device locked it connected again, and its queues took themselves to be in front.
/// So each change is numbered, and a becoming-active that a later change has overtaken does nothing: the
/// later one, if it too is a becoming-active, waits for the leaving that is then under way. Leavings are
/// carried out one after another, so the one a return waits for is the last to finish.
@MainActor final class ScenePhaseRelay {
    private var changes = 0
    private var leaving: Task<Void, Never>?
    private(set) var latestPhase: ScenePhase?
    nonisolated init() {}
    /// The task that carries this change out, where there is one.
    @discardableResult func changed(to phase: ScenePhase, model: AppModel?) -> Task<Void, Never>? {
        latestPhase = phase
        guard let model else { return nil }
        return changed(to: phase, leave: { model.isForeground = false }, close: { await model.background() }, arrive: { model.sceneBecameActive() })
    }
    /// Reconciles the latest observed phase once `model` has finished loading, so a phase change
    /// that arrived while `model` was nil is neither lost nor overwritten by a stale task capture.
    @discardableResult func attach(_ model: AppModel, fallbackPhase: ScenePhase) -> Task<Void, Never>? {
        let phase = latestPhase ?? fallbackPhase
        latestPhase = phase
        switch phase {
        case .active:
            guard !model.isForeground else { return nil }
            guard leaving == nil else { return changed(to: .active, model: model) }
            changes += 1
            model.sceneBecameActive()
            return nil
        case .background:
            return changed(to: .background, model: model)
        default:
            model.isForeground = false
            return nil
        }
    }
    /// `leave` is done at once as the window goes to the background and `close` after it, which takes a
    /// while; `arrive` is done when the window is active, once any `close` begun before it has finished.
    @discardableResult func changed(to phase: ScenePhase, leave: () -> Void, close: @escaping @MainActor () async -> Void,
                                    arrive: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        changes += 1
        switch phase {
        case .background:
            leave()
            let earlier = leaving
            let task = Task<Void, Never> { await earlier?.value; await close() }
            leaving = task
            return task
        case .active:
            let change = changes, leaving = leaving
            return Task<Void, Never> {
                await leaving?.value
                guard self.changes == change else { return }
                arrive()
            }
        default:
            return nil
        }
    }
}

public struct RemoteFilesRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: AppModel?
    @State private var startupError: String?
    @State private var keyboardWindow: KeyboardWindowReference?
    @State private var lifecycle = ScenePhaseRelay()
    public init() {}
    public var body: some View {
        Group {
            if let model { AppNavigation(model: model) }
            else if let startupError {
                ContentUnavailableView("Library unavailable", systemImage: "exclamationmark.folder", description: Text(startupError))
            } else { LoadingPlaceholder(label: "Opening library…") }
        }
        .background { KeyboardWindowReader { keyboardWindow = $0.map { KeyboardWindowReference(window: $0) } }.frame(width: 0, height: 0) }
        .focusedSceneValue(\.keyboardWindow, keyboardWindow)
        .privacySensitive()
        .task {
            guard model == nil, startupError == nil else { return }
            do {
                let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("RemoteFiles", isDirectory: true)
                let initialPhase = lifecycle.latestPhase ?? scenePhase
                let loaded = try AppModel(directory: directory, initiallyForeground: initialPhase == .active)
                await loaded.load()
                let arguments = ProcessInfo.processInfo.arguments
                if arguments.contains("--demo") {
                    await loaded.setDemo(true)
                    // Demo-only, for acceptance: let saved indexes update automatically without waiting.
                    if let flag = arguments.firstIndex(of: "--index-update-interval"), flag + 1 < arguments.count,
                       let seconds = TimeInterval(arguments[flag + 1]), seconds >= 0 {
                        loaded.indexUpdates.interval = seconds
                    }
                }
                lifecycle.attach(loaded, fallbackPhase: scenePhase)
                model = loaded
            } catch { startupError = error.localizedDescription }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .background {
                ReaderWarmUp.cancel()
                Task { await SearchIndexStore.clearAllMemoryCaches() }
            }
            lifecycle.changed(to: phase, model: model)
        }
        #if canImport(UIKit)
        .background(RootWindowPrivacyInstaller(isVisible: scenePhase != .active))
        #endif
        #if canImport(UIKit)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            model?.clearCaches()
            Task {
                await SearchIndexStore.clearAllMemoryCaches()
                await RemoteImageDecoder.shared.clear()
                await MarkdownRendererAssets.shared.clear()
                await SourceHighlighting.shared.clear()
            }
        }
        #endif
    }
}

#if canImport(UIKit)
/// SwiftUI overlays live beneath a presented sheet. This zero-sized bridge also
/// installs the same shield directly on the window, above every presentation,
/// so connection editors and readers cannot leak through an app-switcher snapshot.
struct RootWindowPrivacyInstaller: UIViewRepresentable {
    let isVisible: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIView { UIView(frame: .zero) }
    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.update(anchor: view, isVisible: isVisible)
    }
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.dismantle()
    }

    @MainActor final class Coordinator {
        private weak var window: UIWindow?
        private var desiredVisibility = false
        private var revision = 0
        private let shield: UIView = {
            let shield = UIView(frame: .zero)
            shield.backgroundColor = .systemBackground
            shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            shield.isAccessibilityElement = true
            shield.accessibilityLabel = "RemoteFiles is hidden while inactive"
            shield.accessibilityIdentifier = "privacy-cover"
            shield.accessibilityViewIsModal = true

            let image = UIImageView(image: UIImage(systemName: "lock.fill"))
            image.tintColor = .tertiaryLabel
            image.contentMode = .scaleAspectFit
            image.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 28, weight: .regular)
            let label = UILabel()
            label.text = "RemoteFiles Locked"
            label.textColor = .secondaryLabel
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.adjustsFontForContentSizeCategory = true
            let stack = UIStackView(arrangedSubviews: [image, label])
            stack.axis = .vertical; stack.alignment = .center; stack.spacing = 12
            stack.translatesAutoresizingMaskIntoConstraints = false
            shield.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: shield.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: shield.centerYAnchor),
            ])
            return shield
        }()

        func update(anchor: UIView, isVisible: Bool) {
            desiredVisibility = isVisible
            revision &+= 1
            let scheduledRevision = revision
            guard isVisible else { removeShield(); return }
            guard let target = anchor.window else {
                DispatchQueue.main.async { [weak self, weak anchor] in
                    guard let self, let anchor else { return }
                    guard self.desiredVisibility, self.revision == scheduledRevision,
                          let target = anchor.window else { return }
                    self.install(in: target)
                }
                return
            }
            install(in: target)
        }

        private func install(in target: UIWindow) {
            if window !== target || shield.superview !== target {
                shield.removeFromSuperview()
                window = target
                shield.frame = target.bounds
                target.addSubview(shield)
            } else {
                target.bringSubviewToFront(shield)
            }
        }

        func dismantle() {
            desiredVisibility = false
            revision &+= 1
            removeShield()
        }

        private func removeShield() {
            shield.removeFromSuperview()
            window = nil
        }
    }
}
#endif

struct AppNavigation: View {
    @Bindable var model: AppModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// Three columns need room in both directions, whatever the device: a regular iPad window or
    /// an unfolded iPhone Duo. A landscape phone is regular-width but compact-height, so it keeps
    /// the stack. Both layouts share `routes`, so folding or resizing keeps the current folder/file.
    static func usesWorkspace(horizontal: UserInterfaceSizeClass?, vertical: UserInterfaceSizeClass?) -> Bool {
        horizontal == .regular && vertical == .regular
    }
    var body: some View {
        Group {
            if Self.usesWorkspace(horizontal: horizontalSizeClass, vertical: verticalSizeClass) {
                IPadWorkspace(model: model)
            } else {
                NavigationStack(path: $model.routes) {
                    HomeView(model: model)
                        .listStyle(.plain)
                        .navigationDestination(for: AppModel.Route.self) { route in
                            // Quick Open can replace a destination at the same stack depth.
                            // Its document, draft eligibility and listing belong to that route alone.
                            RouteDestination(model: model, route: route).id(route)
                        }
                }
            }
        }
        .tint(RemoteFilesStyle.accent)
        .disabled(model.isDisconnecting)
        // A sheet publishes its own navigation, if it has any.
        .focusedSceneValue(\.navigationCommands, model.sheet == nil && !model.isDisconnecting ? navigationCommands : nil)
        .safeAreaInset(edge: .bottom) {
            if model.sheet == nil {
                VStack(spacing: 0) {
                    FileActivityBar(files: model.files)
                    OfflinePinProgress(model: model)
                }
            }
        }
        // Above both layouts, so that a window resized across the workspace boundary keeps it open.
        .fullScreenCover(item: $model.editor) { editor in
            DocumentEditorView(model: model, profile: editor.profile, entry: editor.entry, document: editor.document,
                               fullScreen: model.fullScreen(editor.file)) { bytes, version in
                model.lastSave = AppModel.EditorSave(file: editor.file, bytes: bytes, version: version)
            }
        }
        // An editor in front shows a key or host prompt itself; anything else waits until it has closed.
        .sheet(item: Binding(get: { model.editorCovers ? nil : model.sheet }, set: { if !model.editorCovers { model.sheet = $0 } })) { sheet in
            Group {
                if case .offlineFiles = sheet { OfflineFilesView(model: model) }
                else if case .offlineDocument(let pin) = sheet { OfflineFilesView(model: model, initial: pin) }
                else if case .copy(let source, let entries) = sheet {
                    TransferDestinationPicker(model: model, source: source, entries: entries)
                } else if case .move(let profile, let folder, let entries, let showHidden) = sheet {
                    // Its stack starts several folders deep, so it keeps its own path.
                    MoveDestinationPicker(model: model, profile: profile, folder: folder, entries: entries, showHidden: showHidden)
                } else {
                    NavigationStack {
                        switch sheet {
                        case .connection(let id): ConnectionEditor(model: model, existing: id.flatMap(model.profile))
                        case .settings: SettingsView(model: model)
                        case .quickOpen: QuickOpenView(model: model)
                        case .offlineDocument, .offlineFiles: EmptyView()
                        case .downloads: TransferActivityView(model: model, downloads: true)
                        case .transfers: TransferActivityView(model: model, downloads: false)
                        case .copy, .move: EmptyView()
                        case .trust(let endpoint, let key): TrustView(model: model, endpoint: endpoint, key: key)
                        case .changed(let endpoint, let previous, let current): ChangedHostView(model: model, endpoint: endpoint, previous: previous, current: current)
                        case .unlock(let identity): UnlockKeyView(model: model, identity: identity)
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    FileActivityBar(files: model.files)
                    OfflinePinProgress(model: model)
                }
            }
            .tint(RemoteFilesStyle.accent)
            .modifier(WindowErrorAlert(model: model, onSheet: true))
        }
        // Said once nothing is in front of it: an editor covering the window would hide it, and it waits.
        .alert(model.files.failure?.title ?? "", isPresented: Binding(get: { model.files.failure != nil && model.sheet == nil && !model.editorCovers },
                                                                     set: { if !$0 { model.files.failure = nil } })) {
            Button("OK") { model.files.failure = nil }
        } message: { Text(model.files.failure?.message ?? "") }
        .modifier(WindowErrorAlert(model: model, onSheet: false))
    }
    static func stackBack(_ model: AppModel) -> (() -> Void)? {
        model.routes.isEmpty ? nil : { if !model.routes.isEmpty { model.routes.removeLast() } }
    }
    /// Back matches the workspace's Previous Folder button, or pops the stack.
    private var navigationCommands: NavigationCommandActions {
        let back: (() -> Void)?
        let workspace = Self.usesWorkspace(horizontal: horizontalSizeClass, vertical: verticalSizeClass)
        if workspace {
            back = model.canGoBackInWorkspace ? { model.goBackInWorkspace() } : nil
        } else {
            back = Self.stackBack(model)
        }
        return NavigationCommandActions(context: workspace ? "workspace" : "stack", back: back, downloads: { model.sheet = .downloads }, offlineFiles: { model.sheet = .offlineFiles }, quickOpen: { model.sheet = .quickOpen })
    }
}

/// Only the frontmost presenter owns the message. An editor handles its own failures.
struct WindowErrorAlert: ViewModifier {
    let model: AppModel
    let onSheet: Bool
    var presented: Binding<Bool> {
        Binding(get: { model.errorMessage != nil && !model.editorCovers && (model.sheet != nil) == onSheet },
                set: { if !$0, !model.editorCovers, (model.sheet != nil) == onSheet { model.errorMessage = nil } })
    }
    func body(content: Content) -> some View {
        content.alert("Something went wrong", isPresented: presented) {
            Button("OK") {}
        } message: { Text(model.errorMessage ?? "") }
    }
}

/// Links push on iPhone; in the split workspace they select the appropriate column instead.
private struct WorkspaceNavigationKey: EnvironmentKey {
    static let defaultValue: ((AppModel.Route) -> Void)? = nil
}
extension EnvironmentValues {
    var workspaceNavigation: ((AppModel.Route) -> Void)? {
        get { self[WorkspaceNavigationKey.self] }
        set { self[WorkspaceNavigationKey.self] = newValue }
    }
}
struct WorkspaceLink<Label: View>: View {
    @Environment(\.workspaceNavigation) private var navigate
    let route: AppModel.Route
    @ViewBuilder var label: () -> Label
    var body: some View {
        if let navigate {
            // The default style makes the button its list cell's action, which is what lets a
            // keyboard focus the row; with `.plain`, Tab could never reach the library.
            Button { navigate(route) } label: { label().frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
                .accessibilityAddTraits(.isLink)
        } else {
            NavigationLink(value: route, label: label)
        }
    }
}

private struct RouteDestination: View {
    @Bindable var model: AppModel
    let route: AppModel.Route
    @ViewBuilder var body: some View {
        switch route {
        case .folder(let id, let path):
            if let profile = model.profile(id) { FolderView(model: model, profile: profile, requestedPath: path) }
        case .file(let id, let entry):
            if let profile = model.profile(id) { ReaderView(model: model, profile: profile, entry: entry) }
        }
    }
}

/// Where each workspace column was last laid out. A plain class so layout updates don't redraw.
final class WorkspaceColumnFrames {
    var library = CGRect.zero, folder = CGRect.zero, reader = CGRect.zero
    func selectionVisibility(file: Bool, current: NavigationSplitViewVisibility) -> NavigationSplitViewVisibility? {
        if !file && current == .detailOnly { return .doubleColumn }
        if file && (Self.overlaps(folder, reader) || (current == .all && Self.overlaps(library, reader))) { return .detailOnly }
        if current == .all && (Self.overlaps(library, folder) || Self.overlaps(library, reader)) { return .doubleColumn }
        return nil
    }
    /// Side-by-side columns only touch; an overlaid column covers the one beneath it.
    static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool { a.intersection(b).width > 1 }
}

/// Whether a folder on screen is marking rows, for the workspace around it.
struct SelectingRowsKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct IPadWorkspace: View {
    @Bindable var model: AppModel
    @State private var visibility: NavigationSplitViewVisibility = .all
    @State private var frames = WorkspaceColumnFrames()
    @State private var collapsedAfterSelection = false
    /// The folder column is marking rows, and its leading edge is Select All's.
    @State private var selectingRows = false
    /// The reader has its text full screen, so it has the window to itself.
    @State private var readerFullScreen = false
    /// The columns to show again when the reader leaves full screen.
    @State private var columnsBeforeFullScreen: NavigationSplitViewVisibility?
    /// Those columns, asked for again until the split view shows them: from the reader alone, the
    /// first request can bring back only the folder.
    @State private var restoringColumns: ColumnRestore?
    private struct ColumnRestore: Equatable { let columns: NavigationSplitViewVisibility; let attempts: Int }
    private struct ColumnRequest: Equatable { let visibility: NavigationSplitViewVisibility; let restore: ColumnRestore? }
    @State private var libraryRevealAttempts = 0
    @State private var libraryRevealRequest = 0
    private struct LibraryReveal: Equatable { let visibility: NavigationSplitViewVisibility; let request: Int }
    init(model: AppModel) {
        self.model = model
        // A window widened into the workspace builds it again around a reader that may already be full
        // screen. Start with that reader alone: closing columns as the split view first lays out is lost.
        let fullScreen = model.fullScreenFile != nil
        _visibility = State(initialValue: fullScreen ? .detailOnly : .all)
        _readerFullScreen = State(initialValue: fullScreen)
        _columnsBeforeFullScreen = State(initialValue: fullScreen ? .all : nil)
    }
    /// A window too narrow for three columns, such as an unfolded iPhone Duo, slides the library
    /// and folder over the reader. Close those overlays once they've done their job. A hidden
    /// library or folder keeps its last frame, so each check reads only columns on screen: the
    /// selecting one, the folder whenever the library shows, and the reader, which as the detail
    /// column is never hidden and so follows every resize.
    private func openFromLibrary(_ route: AppModel.Route) {
        // A server left earlier comes back where it was, which may be on a file.
        model.openFromLibrary(route)
        if model.workspaceFile != nil, WorkspaceColumnFrames.overlaps(frames.library, frames.reader) {
            collapse(to: .detailOnly)
        } else if WorkspaceColumnFrames.overlaps(frames.library, frames.folder) || WorkspaceColumnFrames.overlaps(frames.library, frames.reader) {
            collapse(to: .doubleColumn)
        }
    }
    private func openFromFolder(_ route: AppModel.Route) {
        model.openInWorkspace(route)
        if case .file = route, WorkspaceColumnFrames.overlaps(frames.folder, frames.reader) { collapse(to: .detailOnly) }
    }
    private func collapse(to columns: NavigationSplitViewVisibility) {
        // A later choice than the columns full screen is still bringing back.
        restoringColumns = nil
        collapsedAfterSelection = true
        visibility = columns
    }
    private func revealLibrary() {
        guard model.workspaceFolder == nil else { return }
        libraryRevealAttempts = 3
        libraryRevealRequest += 1
    }
    // Each column is a container element carrying its identifier. An identifier set on the column itself
    // replaced the identifier of every element inside it, so the reader's source text read
    // `workspace-reader` rather than `Bounded source text`, and UI tests could not find it on iPad.
    var body: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            HomeView(model: model, inSidebar: true)
                .listStyle(.sidebar)
                .environment(\.workspaceNavigation, openFromLibrary)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
                .accessibilityElement(children: .contain).accessibilityIdentifier("workspace-library")
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.library = $0 }
        } content: {
            NavigationStack {
                if let folder = model.workspaceFolder {
                    RouteDestination(model: model, route: folder)
                        .id(folder)
                        .toolbar {
                            // Not while rows are being marked: Select All has that place, and leaving the
                            // folder would drop the marks.
                            if model.canGoBackInWorkspace, !selectingRows {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button("Previous Folder", systemImage: "chevron.left") { model.goBackInWorkspace() }
                                }
                            }
                        }
                        .onPreferenceChange(SelectingRowsKey.self) { [selecting = $selectingRows] in selecting.wrappedValue = $0 }
                } else {
                    ContentUnavailableView("Choose a folder", systemImage: "folder", description: Text("Pick a connection or favourite."))
                }
            }
            .environment(\.workspaceNavigation, openFromFolder)
            .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 420)
            .accessibilityElement(children: .contain).accessibilityIdentifier("workspace-folder")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.folder = $0 }
        } detail: {
            NavigationStack {
                // On the column's content rather than the reader, so that a reader going away reports it too.
                Group {
                    if let file = model.workspaceFile {
                        RouteDestination(model: model, route: file).id(file)
                    } else {
                        ContentUnavailableView("Choose a file", systemImage: "doc.text", description: Text("It opens here, beside its folder."))
                            .navigationTitle("")
                    }
                }
                .onPreferenceChange(ReaderFullScreenKey.self) { [fullScreen = $readerFullScreen] in fullScreen.wrappedValue = $0 }
            }
            .environment(\.workspaceNavigation, { model.openInWorkspace($0) })
            .accessibilityElement(children: .contain).accessibilityIdentifier("workspace-reader")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.reader = $0 }
        }
        .navigationSplitViewStyle(.balanced)
        // A reader that leaves, or a file that is no longer text, ends full screen through the same preference.
        .onChange(of: readerFullScreen) { _, fullScreen in
            if fullScreen {
                restoringColumns = nil
                columnsBeforeFullScreen = visibility
                visibility = .detailOnly
            } else if let columns = columnsBeforeFullScreen {
                columnsBeforeFullScreen = nil
                visibility = columns
                restoringColumns = ColumnRestore(columns: columns, attempts: 2)
            }
        }
        .task(id: ColumnRequest(visibility: visibility, restore: restoringColumns)) {
            guard let restore = restoringColumns else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, restoringColumns == restore else { return }
            if visibility == restore.columns || restore.attempts == 0 {
                restoringColumns = nil
            } else {
                restoringColumns = ColumnRestore(columns: restore.columns, attempts: restore.attempts - 1)
                visibility = restore.columns
            }
        }
        // A narrow window collapses the library at launch, leaving only empty placeholders.
        // While there's no folder, open it once the system has settled on its columns; that
        // can take two requests, since a reader-only window first opens just the folder.
        // Each launch, resize or cleared folder reveals it once, so closing it again sticks.
        .task(id: LibraryReveal(visibility: visibility, request: libraryRevealRequest)) {
            guard libraryRevealAttempts > 0, model.workspaceFolder == nil else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, model.workspaceFolder == nil else { return }
            if visibility == .all { libraryRevealAttempts = 0 } else { libraryRevealAttempts -= 1; visibility = .all }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { old, width in
            // Narrowing already collapses columns; a wider window may now fit what we closed.
            if collapsedAfterSelection, width > old, !readerFullScreen { collapsedAfterSelection = false; visibility = .all }
            revealLibrary()
        }
        // Sheet selections can name the very same file again, without changing routes.
        .onChange(of: model.workspaceSelection) {
            if let columns = frames.selectionVisibility(file: model.workspaceFile != nil, current: visibility) {
                collapse(to: columns)
            }
        }
        .onChange(of: model.workspaceFolder == nil) { _, noFolder in if noFolder { revealLibrary() } }
    }
}

/// Kept small and apart from Home, so a download's progress redraws only this.
private struct DownloadsBarButton: View {
    let model: AppModel
    private var active: Int {
        model.downloads?.items.filter { $0.state == .queued || $0.state == .downloading }.count ?? 0
    }
    var body: some View {
        Button { model.sheet = .downloads } label: {
            BarLabel(title: active > 0 ? "Downloads · \(active)" : "Downloads", symbol: "arrow.down.circle")
        }
        .accessibilityLabel(active > 0 ? "Downloads, \(active) in progress" : "Downloads")
        .accessibilityIdentifier("download-manager")
    }
}

struct HomeView: View {
    @Bindable var model: AppModel
    var inSidebar = false
    /// A connection being deleted that still has downloads, which are kept or removed by choice.
    @State private var connectionToDelete: ConnectionProfile?
    /// Connection names only help tell servers apart when there's more than one.
    private var showsConnectionNames: Bool { model.metadata.connections.count > 1 }
    /// Servers with a connection open or opening.
    private var connectedCount: Int { model.connectionStates.values.filter { $0 == "Connected" || $0 == "Connecting…" }.count }
    private func removeFavourite(_ location: SavedLocation) -> some View {
        Button("Remove Favourite", systemImage: "star.slash", role: .destructive) {
            Task { await model.removeFavourite(location) }
        }
    }
    @ViewBuilder private func connectionActions(_ profile: ConnectionProfile, confirmDelete: Bool) -> some View {
        if !model.demo {
            Button("Edit Connection", systemImage: "pencil") { model.sheet = .connection(profile.id) }
            if confirmDelete {
                // Not a destructive role on swipe: that takes the row away before the dialog is answered.
                Button("Delete Connection", systemImage: "trash") { connectionToDelete = profile }.tint(.red)
            } else {
                Button("Delete Connection", systemImage: "trash", role: .destructive) {
                    if model.downloads(from: profile).isEmpty { Task { await model.removeConnection(profile) } }
                    else { connectionToDelete = profile }
                }
            }
        }
    }
    private func state(_ profile: ConnectionProfile) -> (label: String, color: Color?) {
        switch model.connectionStates[profile.id] {
        case "Connected": return ("Connected", .green)
        case "Connecting…": return ("Connecting…", .orange)
        default: return ("Disconnected", nil)
        }
    }
    var body: some View {
        List {
            if !model.metadata.connections.isEmpty || !model.offlinePins.isEmpty {
                Button("Quick Open…", systemImage: "magnifyingglass") { model.sheet = .quickOpen }
                    .accessibilityHint("Search recent files, favourites, cached folders and offline copies")
            }
            if model.metadata.connections.isEmpty {
                Section {
                    VStack(spacing: 14) {
                        Image(systemName: "externaldrive.connected.to.line.below")
                            .font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(spacing: 6) {
                            Text("Browse your remote files").font(.title3.weight(.semibold))
                            Text("Connect to a server you control over SFTP.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Button("Add Connection", systemImage: "plus") { model.sheet = .connection(nil) }
                            .buttonStyle(.borderedProminent)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 4)
                        Button("Explore Demo", systemImage: "sparkles") {
                            Task { await model.setDemo(true) }
                        }.buttonStyle(.bordered)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 40)
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                }
            }
            if !model.metadata.favourites.isEmpty {
                Section("Favourites") {
                    ForEach(model.metadata.favourites) { location in
                        let server = model.profile(location.connectionID)?.name ?? "Server"
                        WorkspaceLink(route: AppModel.Route.folder(location.connectionID, location.path)) {
                            LocationRow(name: location.name, subtitle: "\(server) · \(location.path)", symbol: "folder.fill",
                                        color: RemoteFilesStyle.accent,
                                        visibleSubtitle: showsConnectionNames ? "\(server) · \(location.path)" : location.path)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) { removeFavourite(location) }
                        .contextMenu { removeFavourite(location) }
                    }
                }
            }
            if !model.metadata.connections.isEmpty {
                Section {
                    ForEach(model.metadata.connections) { profile in
                        let state = state(profile)
                        WorkspaceLink(route: AppModel.Route.folder(profile.id, profile.startingDirectory)) {
                            LocationRow(name: profile.name, subtitle: "\(profile.host) · \(state.label)", symbol: "server.rack",
                                        visibleSubtitle: state.color == nil ? profile.host : "\(profile.host) · \(state.label)",
                                        statusColor: state.color)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) { connectionActions(profile, confirmDelete: true) }
                        .contextMenu {
                            connectionActions(profile, confirmDelete: false)
                            Button("Disconnect", systemImage: "network.slash") { Task { await model.disconnect(profile) } }
                            if connectedCount > 1 {
                                Button("Disconnect All", systemImage: "network.slash") { Task { await model.disconnectAndGoHome() } }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Connections")
                        if inSidebar && !model.demo {
                            Spacer()
                            Button { model.sheet = .connection(nil) } label: { IconTarget(symbol: "plus") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Add Connection")
                        }
                    }
                }
            }
            if !model.metadata.recents.isEmpty {
                Section("Recently opened") {
                    ForEach(model.metadata.recents) { location in
                        let server = model.profile(location.connectionID)?.name ?? "Server"
                        WorkspaceLink(route: AppModel.Route.file(location.connectionID, .init(name: location.name, path: location.path, kind: .file))) {
                            LocationRow(name: location.name, subtitle: server, symbol: FileSymbol.name(forFilename: location.name),
                                        visibleSubtitle: showsConnectionNames ? server : .some(nil))
                        }
                        .navigationLinkIndicatorVisibility(.hidden)
                        .accessibilityIdentifier("recent-\(location.id.uuidString)")
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button("Remove from Recents", systemImage: "clock.badge.xmark", role: .destructive) {
                                Task { await model.removeRecent(location) }
                            }
                        }
                        .accessibilityAction(named: Text("Remove from Recents")) {
                            Task { await model.removeRecent(location) }
                        }
                    }
                }
            }
        }
        // First navigation resolves many types at once; do what can be done ahead, away from
        // the main thread, as soon as the library has had its own first layout.
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { ReaderWarmUp.start() }
        }
        .navigationTitle("RemoteFiles")
        .confirmationDialog("Delete “\(connectionToDelete?.name ?? "")”?", isPresented: Binding(
            get: { connectionToDelete != nil }, set: { if !$0 { connectionToDelete = nil } }),
            titleVisibility: .visible, presenting: connectionToDelete) { profile in
            let count = model.downloads(from: profile).count
            if count > 0 {
                Button("Delete Connection and Its Downloads", role: .destructive) {
                    Task { await model.removeConnection(profile, removingDownloads: true) }
                }
                Button("Delete Connection Only", role: .destructive) { Task { await model.removeConnection(profile) } }
            } else {
                Button("Delete Connection", role: .destructive) { Task { await model.removeConnection(profile) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { profile in
            let count = model.downloads(from: profile).count
            if count > 0 {
                Text("\(count) \(count == 1 ? "file" : "files") downloaded from it \(count == 1 ? "is" : "are") on this device.")
            } else {
                Text("This removes the saved connection, its reading history, search indexes and unsaved drafts. Files on the server are unchanged.")
            }
        }
        .navigationSubtitle(model.demo ? "Demo workspace · sample files" : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !inSidebar && !model.demo && !model.metadata.connections.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Connection", systemImage: "plus") { model.sheet = .connection(nil) }
                }
            }
            // Only once something has been uploaded or copied, so the bar is no busier for anyone who hasn't.
            TransferStatus(model: model, whenListed: true)
            ToolbarItem(placement: .primaryAction) {
                Button("Settings", systemImage: "gearshape") { model.sheet = .settings }
            }
            ToolbarItem(placement: .bottomBar) {
                Button { model.sheet = .offlineFiles } label: { BarLabel(title: "Offline", symbol: "pin") }
                    .accessibilityLabel("Offline Files, \(model.offlinePins.count) files, \(model.offlineFolders.count) folders saved")
                    .accessibilityIdentifier("offline-library")
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                DownloadsBarButton(model: model)
            }
        }
    }
}

#endif
