#if os(iOS)
import SwiftUI
import UIKit
import RemoteFilesCore

/// Cancels a subscription when its window goes away, without requiring actor-isolated work
/// in AppModel's nonisolated deinitializer.
private final class OfflineLibraryObservation {
    let task: Task<Void, Never>
    init(_ task: Task<Void, Never>) { self.task = task }
    deinit { task.cancel() }
}

/// The registration tracks one window without retaining its model or credentials.
private final class DownloadSceneRegistration {
    let id = UUID()
    let manager: DownloadManager
    /// The queue of uploads and copies, which this window is counted in as it is in the downloads'.
    let transfers: TransferManager?
    private let protectedDataObserver: NSObjectProtocol
    init(manager: DownloadManager, transfers: TransferManager?, folders: (any FolderTransferQueue)?) {
        self.manager = manager; self.transfers = transfers
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak manager, weak transfers, weak folders] _ in
            Task { @MainActor in
                manager?.finalizePendingDownloads()
                manager?.saveIfUnsaved()
                transfers?.saveIfUnsaved()
                folders?.finishLocalWork()
            }
        }
    }
    deinit {
        NotificationCenter.default.removeObserver(protectedDataObserver)
        let manager = manager, transfers = transfers, id = id
        Task { @MainActor in
            manager.removeScene(id)
            transfers?.removeScene(id)
            if !manager.isForeground, !BackgroundDownloadCoordinator.shared(for: manager).canContinueWithoutWindow() {
                manager.interruptNow(reason: "The download window closed. Retry to continue.")
            }
            guard let transfers else { return }
            if !transfers.isForeground, !BackgroundDownloadCoordinator.shared(for: transfers).canContinueWithoutWindow() {
                transfers.interruptNow(reason: "The window closed. Retry to continue.")
            }
        }
    }
}

/// One sheet per window. Keep a login's rounds together, then offer the
/// next waiting transport its turn. Each cancellation belongs to one request.
@MainActor @Observable
final class SSHSignInCoordinator {
    var foreground = false
    private(set) var request: SSHSignInPrompt?
    private(set) var earlierNotices: [SSHSignInPrompt] = []
    @ObservationIgnored weak var credentials: SSHSessionCredentials?
    @ObservationIgnored private var waiting: CheckedContinuation<[String], Error>?

    private struct Waiter {
        let prompt: SSHSignInPrompt
        let continuation: CheckedContinuation<[String], Error>
    }
    @ObservationIgnored private var queue: [Waiter] = []
    @ObservationIgnored private var owner: (login: UUID, connection: UUID)?
    var queuedCount: Int { queue.count }

    func makeCredentials() -> SSHSessionCredentials {
        let credentials = SSHSessionCredentials(dismissNotice: { [weak signIn = self] id in
            Task { @MainActor in signIn?.dismissNotice(id) }
        }, loginEnded: { [weak signIn = self] id in
            Task { @MainActor in signIn?.loginEnded(id) }
        }) { [weak signIn = self] request in
            guard let signIn else { throw CancellationError() }
            return try await signIn.ask(request)
        }
        self.credentials = credentials
        return credentials
    }

    func ask(_ request: SSHSignInPrompt) async throws -> [String] {
        guard foreground else { throw CancellationError() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation {
                let waiter = Waiter(prompt: request, continuation: $0)
                if waiting == nil, (self.request?.login ?? owner?.login ?? request.login) == request.login {
                    present(waiter)
                } else {
                    queue.append(waiter)
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(request.id, answers: nil) }
        }
    }

    private func present(_ waiter: Waiter) {
        let prompt = waiter.prompt
        if let previous = request, previous.endpoint == prompt.endpoint {
            if earlierNotices.count == 8 { earlierNotices.removeFirst() }
            earlierNotices.append(previous)
        } else {
            earlierNotices.removeAll()
        }
        waiting = waiter.continuation
        request = prompt
    }

    private func presentNext() {
        guard foreground, request == nil, owner == nil, !queue.isEmpty else { return }
        present(queue.removeFirst())
    }

    func loginEnded(_ id: UUID) {
        guard owner?.login == id else { return }
        owner = nil
        presentNext()
    }

    /// Reply once the notice is visible. Keep it on screen, with Cancel, even
    /// when the server is waiting for approval and never sends another question.
    func noticeAppeared(_ id: UUID) {
        guard let request, request.id == id, request.fields.isEmpty, foreground, let waiting else { return }
        self.waiting = nil
        waiting.resume(returning: [])
    }

    func dismissNotice(_ id: UUID) {
        guard request?.id == id, request?.fields.isEmpty == true else { return }
        request = nil
        earlierNotices.removeAll()
        let continuation = waiting
        waiting = nil
        continuation?.resume(throwing: CancellationError())
        presentNext()
    }

    func finish(_ id: UUID, answers: [String]?) {
        if let index = queue.firstIndex(where: { $0.prompt.id == id }) {
            queue.remove(at: index).continuation.resume(throwing: CancellationError())
            return
        }
        guard let current = request, current.id == id else { return }
        if current.fields.isEmpty {
            owner = nil
            credentials?.cancelNotice(current)
            dismissNotice(id)
            return
        }
        guard let waiting else { return }
        self.waiting = nil
        request = nil
        earlierNotices.removeAll()
        if let answers, foreground {
            // A submitted password can be followed immediately by another factor.
            if credentials?.isSigningIn(current.login) == true {
                owner = (current.login, current.profile.id)
            }
            waiting.resume(returning: answers)
        } else {
            owner = nil
            waiting.resume(throwing: CancellationError())
        }
        presentNext()
    }

    func cancel(connection: UUID? = nil) {
        queue.removeAll { waiter in
            guard connection == nil || waiter.prompt.profile.id == connection else { return false }
            waiter.continuation.resume(throwing: CancellationError())
            return true
        }
        if connection == nil || owner?.connection == connection { owner = nil }
        if let request, connection == nil || connection == request.profile.id {
            finish(request.id, answers: nil)
        } else {
            presentNext()
        }
    }
}

/// The decision belongs to the window that asked it. Keep what the buttons
/// and message refer to, even if a sibling edits the library or the queue.
struct ConnectionRemoval: Identifiable, Sendable {
    let id = UUID()
    fileprivate let window: UUID
    fileprivate let demo: Bool
    fileprivate let target: FolderTransferTarget
    fileprivate let downloads: [UUID]
    fileprivate let transfers: [UUID]
    fileprivate let folders: [FolderTransfer]
    var profile: ConnectionProfile { target.profile }
    private var folderDownloads: Int { folders.filter { $0.direction == .download }.count }
    var hasDownloads: Bool { !downloads.isEmpty || folderDownloads > 0 }
    /// A finished upload without its copy leaves with the connection too, but there is nothing to recover.
    var hasFolderUploads: Bool { folders.contains { $0.direction == .upload && $0.holdsLocalCopy } }
    private var releasedUploads: Bool { folders.contains { $0.direction == .upload && !$0.holdsLocalCopy } }
    var requiresConfirmation: Bool { hasDownloads || hasFolderUploads }
    var message: String {
        let count = downloads.count, folders = folderDownloads
        var explanation: String
        if folders > 0 {
            explanation = "Downloads for this connection include \(folders) \(folders == 1 ? "folder" : "folders") and \(count) individual \(count == 1 ? "file" : "files"). Keeping them lets you save completed copies to Files."
        } else if count > 0 {
            explanation = "\(count) \(count == 1 ? "file" : "files") downloaded from it \(count == 1 ? "is" : "are") on this device."
        } else {
            explanation = "This removes the saved connection, its reading history, search indexes and unsaved drafts."
        }
        if releasedUploads, folders == 0 || hasFolderUploads {
            explanation += " The connection’s folder upload history is removed from this device."
        }
        if hasFolderUploads {
            return explanation + " Deleting the connection removes staged folder uploads from this device. You can’t recover them afterwards. Uploaded files, partial files and hidden recovery markers stay on the server."
        }
        if folders > 0 { return explanation + " Uploads are removed from this device. Files on the server are unchanged." }
        return count > 0 ? explanation : explanation + " Files on the server are unchanged."
    }

    fileprivate static let changed = "The connection or its transfers changed. Check them and choose Delete Connection again."

    /// A fresh deletion choice covers copies made under previous display names.
    /// Compare a value copy so the saved record, the question and Retry still
    /// carry their exact original profiles.
    static func includesTransfer(_ recorded: ConnectionProfile, for profile: ConnectionProfile) -> Bool {
        var comparison = recorded
        comparison.name = profile.name
        return FolderTransferTarget.matches(profile, comparison)
    }

    fileprivate func matches(_ library: AppMetadata) -> Bool {
        let profiles = library.connections.filter { $0.id == profile.id }
        // A connection with a missing key can still be deleted. Replacing a
        // key under the same ID while the question is open needs a new decision.
        return profiles.count == 1 && FolderTransferTarget.matches(profile, profiles.first)
            && target.hasOriginalKeys(in: library, allowingMissing: true)
    }

    /// The worker keeps reporting while the question is open. Before it's told to stop, its own row
    /// need only name the same work. What it leaves behind is compared in full.
    fileprivate func covers(_ current: ConnectionRemoval, moving: UUID? = nil) -> Bool {
        window == current.window && demo == current.demo && downloads == current.downloads && transfers == current.transfers
            && folders.elementsEqual(current.folders) { asked, row in
                asked.matchesRecord(row) || (row.id == moving && asked.transferring && asked.namesSameWork(as: row))
            }
    }
}

@MainActor @Observable
final class AppModel {
    enum Route: Hashable {
        case folder(UUID, String), file(UUID, RemoteEntry)
        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case let (.folder(a, p), .folder(b, q)): a == b && p.utf8.elementsEqual(q.utf8)
            case let (.file(a, p), .file(b, q)): a == b && p.path.utf8.elementsEqual(q.path.utf8) && p == q
            default: false
            }
        }
        var connectionID: UUID {
            switch self { case .folder(let id, _), .file(let id, _): return id }
        }
    }
    enum Sheet: Identifiable {
        case connection(UUID?), settings, quickOpen, offlineDocument(OfflinePin), offlineFiles, downloads, transfers, folderTransfers, copy(ConnectionProfile, [RemoteEntry]), move(ConnectionProfile, String, [RemoteEntry], Bool), trust(HostEndpoint, HostKeyDetails), changed(HostEndpoint, HostKeyDetails, HostKeyDetails), unlock(IdentityMetadata)
        var id: String {
            switch self {
            case .connection: return "connection"
            case .settings: return "settings"
            case .quickOpen: return "quickOpen"
            case .offlineDocument: return "offlineDocument"
            case .offlineFiles: return "offlineFiles"
            case .downloads: return "downloads"
            case .transfers: return "transfers"
            case .folderTransfers: return "folderTransfers"
            case .copy: return "copy"
            case .move: return "move"
            case .trust: return "trust"
            case .changed: return "changed"
            case .unlock: return "unlock"
            }
        }
    }
    let signIn: SSHSignInCoordinator
    let credentials: SSHSessionCredentials
    let metadataStore: MetadataStore
    let readingPositions: ReadingPositionStore
    let searchIndexDirectory: URL
    func searchIndexStore() async -> SearchIndexStore {
        await SearchIndexStore.shared(directory: demo ? searchIndexDirectory.appendingPathComponent("Demo") : searchIndexDirectory)
    }
    /// Saved indexes set to update automatically, updated while this window is connected.
    let indexUpdates = AutomaticSearchIndexUpdater()
    // The metadata store identifies the library even when its directory has two spellings.
    // Injected identity stores participate only with windows using that same store.
    private static let windows = NSHashTable<AppModel>.weakObjects()
    let identities: IdentityStore
    let trust: HostTrustStore
    let publicKeyInstaller: any PublicKeyInstalling
    private(set) var service: any RemoteFileService
    /// Subfolder search lists folders without sharing in-flight requests: cancelling a search must
    /// not cancel a folder the user opens while the search happens to be listing it.
    var searchService: any RemoteFileService { (service as? CoalescingFileService)?.base ?? service }
    /// The real (or injected) transport, restored when leaving Demo.
    private let connectionService: any RemoteFileService
    let resourceDirectory: URL
    let downloadDirectory: URL
    private(set) var downloads: DownloadManager?
    private(set) var downloadError: String?
    private(set) var backgroundDownloads = BackgroundDownloadCoordinator()
    private let downloadTransport: any RemoteFileService
    private let demoDownloadTransport = DemoRemoteFileService()
    @ObservationIgnored private var downloadSceneRegistration: DownloadSceneRegistration?
    let transferDirectory: URL
    /// Uploads and copies between servers. Shared between windows, as the download queue is.
    private(set) var transfers: TransferManager?
    private(set) var transferError: String?
    private(set) var backgroundTransfers = BackgroundDownloadCoordinator(wording: ("transfer", "transferring", "Transfers"))
    /// Uploads and copies use connections of their own, one for each server they reach, apart from browsing's.
    private let transferTransport: (any RemoteFileUploading)?
    private let demoTransferTransport = DemoRemoteFileService()
    var uploadTransport: (any RemoteFileUploading)? { demo ? demoTransferTransport : transferTransport }
    let folderSession: FolderTransferSession?
    let folderTransferError: String?
    // A later window can open the manager after this window failed. Keep
    // only a stop path, independent of that window's lifetime. No registration,
    // access to its list in the UI, or permission to submit work comes with it.
    @ObservationIgnored private weak var recoveredFolderQueue: (any FolderTransferQueue)?
    private var folderQueueForStopping: (any FolderTransferQueue)? {
        demo ? nil : folderSession?.queue ?? recoveredFolderQueue
    }
    @ObservationIgnored private var folderSessionRevision = 0
    @ObservationIgnored private var folderConnectionRevisions: [UUID: Int] = [:]
    func folderTransferRevision(for id: UUID) -> Int {
        folderSessionRevision &+ folderConnectionRevisions[id, default: 0]
    }
    var exportingFolder: UUID?
    /// The queue has a single outstanding review. Only the window which asked
    /// for it may display or submit it, even if several share this connection.
    func discardFolderUploadReviews(where matches: (FolderTransfer) -> Bool = { _ in true }) {
        guard let queue = folderQueueForStopping else { return }
        for window in Self.windows.allObjects where window.metadataStore === metadataStore && window.folderSession?.queue === queue {
            if let review = window.folderUploadReview, matches(review.request.item) {
                window.folderUploadReview = nil
            }
        }
    }
    private var reviewedFolders = Set<UUID>()
    private struct ActiveFolder: Equatable {
        let queue: ObjectIdentifier
        let job: UUID
    }
    private var activeFolder: ActiveFolder? {
        guard let queue = folderQueueForStopping, let id = queue.activeID else { return nil }
        return ActiveFolder(queue: ObjectIdentifier(queue), job: id)
    }
    private struct TransferHold {
        let includesFiles: Bool
        let stoppingFolder: ActiveFolder?
        let matches: (ConnectionProfile) -> Bool
    }
    private var transferHolds: [UUID: TransferHold] = [:]
    @ObservationIgnored private var deletingConnections = Set<UUID>()
    private(set) var foldersAwaitingListing = Set<UUID>()
    /// A second window can try to start work while an edit, trust reset or disconnect
    /// is waiting for the previous worker to drain. Close admission across this library.
    private func holdTransfers(includingFiles: Bool = false, stoppingFolder: ActiveFolder? = nil,
                               where matches: @escaping (ConnectionProfile) -> Bool) -> () -> Void {
        guard !demo else { return {} }
        let id = UUID()
        transferHolds[id] = TransferHold(includesFiles: includingFiles, stoppingFolder: stoppingFolder, matches: matches)
        discardFolderUploadReviews { matches($0.profile) }
        for window in Self.windows.allObjects where window.metadataStore === metadataStore {
            for connection in window.metadata.connections where matches(connection) {
                window.folderConnectionRevisions[connection.id, default: 0] &+= 1
            }
        }
        return { [weak self] in self?.transferHolds[id] = nil }
    }
    func canStartFolderTransfer(on profile: ConnectionProfile) -> Bool {
        isForeground && !isDisconnecting && disconnectWork == nil && demoSwitch == nil && !demo
            && !foldersAwaitingListing.contains(profile.id) && !folderChangeInProgress(on: profile)
    }
    /// A successful read or preview also calls markConnected. Only a fresh
    /// listing can authorise selecting a folder again after a trust reset.
    func didListFolder(on profile: ConnectionProfile, generation: Int) {
        let id = profile.id
        guard generation == listingGeneration(id), isForeground, !isDisconnecting else { return }
        if foldersAwaitingListing.contains(id) {
            // A disconnect still waiting for a folder worker says nothing against a listing begun since.
            guard !routeChangeInProgress(on: profile), FolderTransferTarget.matches(profile, self.profile(id)) else { return }
            foldersAwaitingListing.remove(id)
            folderConnectionRevisions[id, default: 0] &+= 1
        }
        markConnected(id)
    }
    private func folderChangeInProgress(on profile: ConnectionProfile) -> Bool {
        Self.windows.allObjects.contains { window in
            window.metadataStore === metadataStore && window.transferHolds.values.contains { $0.matches(profile) }
        }
    }
    /// An edit, a removal or a trust reset, which hold back ordinary files as well.
    private func routeChangeInProgress(on profile: ConnectionProfile) -> Bool {
        Self.windows.allObjects.contains { window in
            window.metadataStore === metadataStore && window.transferHolds.values.contains { $0.includesFiles && $0.matches(profile) }
        }
    }
    /// Each ordinary queue is shared by all windows. While the old route
    /// drains, neither a new selection nor Retry may put it straight back.
    private func canQueueFile(on profile: ConnectionProfile) -> Bool {
        guard !demo, routeChangeInProgress(on: profile) else { return true }
        errorMessage = "This connection is changing. Wait until it finishes before transferring files."
        return false
    }
    /// A transfer remains visible from the toolbar until its result has been
    /// seen in this window. Never mark an active or draining job as reviewed.
    var folderTransferNotice: FolderTransfer? {
        guard let queue = folderTransfers, queue.activeID == nil else { return nil }
        let unseen = queue.items.lazy.filter {
            !$0.removingLocalFiles && !self.reviewedFolders.contains($0.id)
                && ($0.state != .cancelled || $0.removalGuidance != nil || $0.awaitingConfirmation > 0)
        }
        return unseen.first(where: \.needsAttention) ?? unseen.first
    }
    func reviewFolderTransfers() {
        guard let queue = folderTransfers else { return }
        reviewedFolders = Set(queue.items.lazy.filter { $0.id != queue.activeID && !$0.removingLocalFiles }.map(\.id))
    }
    /// Retry and detached local cleanup reuse the old row's ID. Only after
    /// admission succeeds does every sharing window have a new result to see.
    func markFolderResultsUnseen(_ ids: Set<UUID>) {
        guard let queue = folderTransfers else { return }
        for window in Self.windows.allObjects where window.metadataStore === metadataStore && window.folderSession?.queue === queue {
            window.reviewedFolders.subtract(ids)
        }
    }
    func prepareFolderExport(_ id: UUID) throws -> URL? {
        guard isForeground, !isDisconnecting, exportingFolder == nil, let queue = folderTransfers,
              let item = queue.items.first(where: { $0.id == id }), item.action(activeID: queue.activeID) == .save else { return nil }
        guard !folderChangeInProgress(on: item.profile) else {
            errorMessage = "This connection is changing. Wait until it finishes before saving the folder."
            return nil
        }
        let url = try queue.completedURL(id)
        exportingFolder = id
        return url
    }
    private func mayRemoveFolder(_ id: UUID) -> Bool {
        guard !Self.windows.allObjects.contains(where: { $0.metadataStore === metadataStore && $0.exportingFolder == id }) else {
            errorMessage = "Finish saving this folder to Files before removing it."
            return false
        }
        return true
    }
    func removeFolderTransfer(_ id: UUID) {
        guard let queue = folderTransfers else { return }
        guard queue.activeID != id else {
            errorMessage = "Wait until this transfer has stopped before removing it."
            return
        }
        guard mayRemoveFolder(id) else { return }
        discardFolderUploadReviews { $0.id == id }
        do {
            try queue.remove(id)
            markFolderResultsUnseen([id])
        } catch { errorMessage = error.localizedDescription }
    }
    /// Counts what uploads and copies have added to each folder and what was renamed, moved, deleted or
    /// saved in it, so one on screen lists itself again. The queue keeps the count, since every window
    /// shares it: the change may have been made in another. A window without a queue counts its own.
    func folderChangeCount(_ id: UUID, path: String) -> Int { folderArrivalCount(id, path: path) &+ folderEditCount(id, path: path) }
    /// The uploads and copies among them.
    func folderArrivalCount(_ id: UUID, path: String) -> Int {
        (transfers?.arrivals(on: id, in: path) ?? 0) &+ (folderTransfers?.changes(on: id, in: path) ?? 0)
    }
    /// What was renamed, moved, deleted or saved among them. A listing begun before one of these may still
    /// hold what has gone, so it is never shown after it.
    func folderEditCount(_ id: UUID, path: String) -> Int {
        (transfers?.changes(on: id, in: path) ?? 0) &+ files.changeCount(id, path: path)
    }
    /// Deletions, moves, renames and saved edits asked for on servers. See FileManagementModel.swift.
    let files = FileActivity()
    /// Nil when the transport can only read, as an injected one may.
    var fileManager: (any RemoteFileManaging)? { searchService as? any RemoteFileManaging }
    var fileEditor: (any RemoteFileEditing)? { searchService as? any RemoteFileEditing }
    var canManageFiles: Bool { isForeground && !isDisconnecting && disconnectWork == nil && fileManager != nil }
    var canEditFiles: Bool { isForeground && !isDisconnecting && disconnectWork == nil && fileEditor != nil }
    /// Edits not yet saved to their server, kept so that the app being ended doesn't lose them. Demo has its own.
    private let draftStore: EditorDraftStore, demoDraftStore: EditorDraftStore
    var editorDrafts: EditorDraftStore? { demo ? demoDraftStore : draftStore }
    /// An editor covers this window. It asks about a key or a host itself, since nothing beneath it can.
    var editorCovers = false
    /// Folder results cover the transfers sheet, so they present its alerts and sign-in.
    var folderResultsCover = false
    /// The last keeping or removing of a draft asked for, which the next waits for. It outlives the editor.
    @ObservationIgnored var draftWork: Task<Void, Never>?
    let offlineDirectory: URL
    private(set) var offlineStore: OfflineFileStore?
    private(set) var offlinePins: [OfflinePin] = []
    private(set) var offlineFolders: [OfflineFolderPin] = []
    var standaloneOfflinePins: [OfflinePin] {
        let members = Set(offlineFolders.flatMap(\.fileIDs))
        return offlinePins.filter { !members.contains($0.id) }
    }
    private(set) var offlineError: String?
    var offlineReview: OfflineFolderPin?
    var offlineSummary: String?
    private(set) var pinningName: String?
    private(set) var pinProgress = DownloadProgress()
    private(set) var folderPinProgress: OfflineFolderProgress?
    private(set) var cancellingPin = false
    @ObservationIgnored private var pinTask: Task<Void, Never>?
    @ObservationIgnored private var pinToken: UUID?
    @ObservationIgnored private var offlineObservation: OfflineLibraryObservation?
    @ObservationIgnored private var offlineLibraryToken = UUID()
    @ObservationIgnored private var libraryObservation: OfflineLibraryObservation?
    /// Names this window's own saves among those the shared library reports.
    @ObservationIgnored private let libraryOrigin = UUID()
    /// The newest save of the library this window has taken in. See `takeIn`.
    @ObservationIgnored private var libraryRevision = 0
    /// Counts the times this window's copy of the library was replaced by a saved one.
    @ObservationIgnored private var libraryReplacements = 0
    @ObservationIgnored private var resourceService: RemoteResourceResolver?
    @ObservationIgnored private var exportService: RemoteOriginalExporter?
    var originalExporter: RemoteOriginalExporter {
        if let exportService { return exportService }
        let value = RemoteOriginalExporter(service: service, directory: FileManager.default.temporaryDirectory.appendingPathComponent("RemoteOriginalExports-v1", isDirectory: true))
        exportService = value
        return value
    }
    var resources: RemoteResourceResolver {
        if let resourceService { return resourceService }
        let value = RemoteResourceResolver(service: service, directory: resourceDirectory)
        resourceService = value
        return value
    }
    var metadata = AppMetadata()
    var routes: [Route] = [] {
        didSet {
            // Full screen belongs to the file in front: opening another one brings the bars back.
            if let fullScreenFile, fullScreenFile != frontFile { self.fullScreenFile = nil }
            // And so does an editor, which closes when its file goes, as on disconnecting.
            if let editor, editor.file != frontFile { self.editor = nil }
        }
    }
    struct FullScreenFile: Hashable { var connectionID: UUID; var path: String }
    /// The file whose reader shows only its text. It is kept here rather than in the reader, because
    /// a window resized across the workspace boundary builds the reader again.
    var fullScreenFile: FullScreenFile?
    /// Whether `file` shows only its text, for its reader and the editor opened from it to share.
    func fullScreen(_ file: FullScreenFile) -> Binding<Bool> {
        Binding(get: { self.fullScreenFile == file },
                set: { on in if on { self.fullScreenFile = file } else if self.fullScreenFile == file { self.fullScreenFile = nil } })
    }
    /// The file being edited, which the reader opens. It is presented above both layouts, so that a
    /// window resized across the workspace boundary keeps the editor and what has been typed in it.
    struct EditorPresentation: Identifiable {
        let profile: ConnectionProfile
        let entry: RemoteEntry
        let document: EditorDocument
        var id: UUID { document.id }
        var file: FullScreenFile { FullScreenFile(connectionID: profile.id, path: entry.path) }
    }
    var editor: EditorPresentation?
    /// What a save has just put on the server, for the reader of that file to show without reading it back.
    struct EditorSave: Identifiable {
        let id = UUID()
        let file: FullScreenFile
        let bytes: Data
        let version: RemoteFileVersion?
    }
    var lastSave: EditorSave?
    private var frontFile: FullScreenFile? {
        if case .file(let id, let entry) = routes.last { return FullScreenFile(connectionID: id, path: entry.path) }
        return nil
    }
    var sheet: Sheet? {
        didSet {
            if let oldValue, oldValue.id != sheet?.id { folderUploadReview = nil }
        }
    }
    var errorMessage: String?
    private(set) var lastDiagnosticCategory: DiagnosticCategory?
    var sessionRevision = 0 {
        didSet { if oldValue != sessionRevision { folderUploadReview = nil } }
    }
    var connectionStates: [UUID: String] = [:]
    @ObservationIgnored private var declinedConfirmations: Set<UUID> = []
    private var mediaSecurityFailures: [UUID: String] = [:]
    @ObservationIgnored private var connectionFailureRevisions: [UUID: Int] = [:]
    func mediaSecurityFailure(_ id: UUID) -> String? { mediaSecurityFailures[id] }

    /// Owns media connection status before decoding/playback. Local preparation can
    /// neither verify a connection nor overwrite a later failed check.
    ///
    /// `arriving` gets a file that can be played while the rest of it downloads. It is offered only once this
    /// load's own connection has made every check, so it counts as connected from then on.
    func loadMediaResource(for reference: String, in location: RemoteDocumentLocation,
                           arriving: (@MainActor @Sendable (ArrivingMedia) -> Void)? = nil,
                           progress: @escaping DownloadProgressHandler = { _ in }) async throws -> RemoteResourcePreview {
        try Task.checkCancellation()
        guard isForeground, !isDisconnecting else { throw CancellationError() }
        let profile = location.profile
        let revision = sessionRevision, failureRevision = connectionFailureRevisions[profile.id, default: 0]
        func isCurrent() -> Bool {
            isForeground && !isDisconnecting && sessionRevision == revision
                && connectionFailureRevisions[profile.id, default: 0] == failureRevision
        }
        func noteVerified() {
            if mediaSecurityFailures[profile.id] != nil { mediaSecurityFailures[profile.id] = nil }
            markConnected(profile.id)
        }
        let offer: MediaArrivalHandler? = arriving.map { arriving in
            { @MainActor media in
                guard isCurrent() else { return }
                noteVerified()
                arriving(media)
            }
        }
        do {
            let result = try await resources.localFileForPreview(for: reference, in: location,
                allowCachedFallback: mediaSecurityFailures[profile.id] == nil, arriving: offer, progress: progress)
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            if let error = result.connectionFailure { handle(error, profile: profile) }
            else { noteVerified() }
            return result
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            handle(error, profile: profile)
            throw error
        }
    }
    var demo = false
    var isForeground = true {
        didSet {
            guard isForeground != oldValue else { return }
            signIn.foreground = isForeground
            if !isForeground {
                clearCredentials()
                // The scene relay calls this synchronously. No worker may hand
                // a slot to its next file while the background close is queued.
                downloads?.setForeground(false, sceneID: downloadSceneRegistration?.id)
                transfers?.setForeground(false, sceneID: downloadSceneRegistration?.id)
                folderSessionRevision &+= 1
            }
            guard !demo else { return }
            folderSession?.foregroundChanged(isForeground)
        }
    }

    func clearCredentials(_ connection: UUID? = nil) {
        credentials.clear(connection: connection)
        signIn.cancel(connection: connection)
    }
    private(set) var isDisconnecting = false
    private var disconnectWork: Task<Void, Never>?
    @ObservationIgnored private var disconnectKeepsKeys = false
    private var realMetadata = AppMetadata()
    // Read while a view is being made, and written from the background. Observing them would remake
    // every mounted folder each time one more listing is remembered.
    @ObservationIgnored private var directories: [CacheKey: (listing: FolderListing, storedAt: ContinuousClock.Instant?, nameBytes: Int)] = [:]
    @ObservationIgnored private var folderPrefetchQueue: [(profile: ConnectionProfile, path: String)] = []
    @ObservationIgnored private var folderPrefetch: Task<Void, Never>?
    @ObservationIgnored private var folderPrefetchToken: UUID?
    @ObservationIgnored private var foregroundConnectionID: UUID?
    /// Counts how often a connection's listings were forgotten, so one read before that isn't kept.
    @ObservationIgnored private var forgottenListings: [UUID: Int] = [:]
    func listingGeneration(_ id: UUID) -> Int { forgottenListings[id, default: 0] }
    @ObservationIgnored private var documents: [CacheKey: (bytes: Data, version: RemoteFileVersion?)] = [:]
    @ObservationIgnored private var directoryOrder: [CacheKey] = []
    @ObservationIgnored private var documentOrder: [CacheKey] = []

    let preferences: UserDefaults
    /// Remote folder paths, so kept beside the library with its protection, not in the preferences file.
    private let sortStore: FolderSortStore
    init(directory: URL, fileService: (any RemoteFileService)? = nil, publicKeyInstaller: (any PublicKeyInstalling)? = nil,
         preferences: UserDefaults = .standard, identities suppliedStore: IdentityStore? = nil,
         initiallyForeground: Bool = true, folderSession suppliedFolderSession: FolderTransferSession? = nil) throws {
        let identities = suppliedStore ?? IdentityStore.shared(directory: directory)
        let signIn = SSHSignInCoordinator()
        signIn.foreground = initiallyForeground
        self.signIn = signIn
        self.credentials = signIn.makeCredentials()
        self.isForeground = initiallyForeground
        searchIndexDirectory = directory.appendingPathComponent("SearchIndexes-v1", isDirectory: true)
        sortStore = FolderSortStore.shared(directory: directory, preferences: preferences)
        self.preferences = preferences
        self.identities = identities
        downloadDirectory = directory.appendingPathComponent("Downloads-v1", isDirectory: true)
        transferDirectory = directory.appendingPathComponent("Transfers-v1", isDirectory: true)
        offlineDirectory = directory.appendingPathComponent("Offline-v1", isDirectory: true)
        let drafts = directory.appendingPathComponent("EditorDrafts-v1", isDirectory: true)
        draftStore = EditorDraftStore.shared(directory: drafts)
        demoDraftStore = EditorDraftStore.shared(directory: drafts.appendingPathComponent("Demo", isDirectory: true))
        resourceDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("RemoteImages-v1")
        // Shared with every other window on this library: see `SharedFileStores`.
        metadataStore = try MetadataStore.shared(fileURL: directory.appendingPathComponent("library-v1.json"))
        readingPositions = ReadingPositionStore.shared(fileURL: directory.appendingPathComponent("reading-positions-v1.json"))
        trust = try HostTrustStore.shared(fileURL: directory.appendingPathComponent("known-hosts-v1.json"))
        self.publicKeyInstaller = publicKeyInstaller ?? SSHPublicKeyInstaller(trust: trust)
        // One session for each server, so opening a second leaves the first connected.
        connectionService = fileService ?? CoalescingFileService(base: MultiHostFileService(identityStore: identities, trustStore: trust, metadataStore: metadataStore, credentials: credentials))
        service = connectionService
        downloadTransport = fileService ?? SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadataStore, credentials: credentials)
        transferTransport = fileService.map { $0 as? any RemoteFileUploading }
            ?? MultiHostFileService(identityStore: identities, trustStore: trust, metadataStore: metadataStore, credentials: credentials)
        if fileService != nil {
            // An injected browser must never gain a route to a real server.
            folderSession = suppliedFolderSession
            folderTransferError = nil
        } else {
            do {
                folderSession = try FolderTransferSession(directory: directory, identities: identities, trust: trust, metadata: metadataStore, credentials: credentials)
                folderTransferError = nil
            } catch {
                folderSession = nil
                folderTransferError = "Couldn’t open the protected folder transfers. Unlock this device and reopen the app. " + error.localizedDescription
            }
        }
        folderSession?.setForeground(initiallyForeground)
        if fileService == nil, let queue = folderSession?.queue {
            for window in Self.windows.allObjects where window.metadataStore === metadataStore && window.folderTransferError != nil {
                window.recoveredFolderQueue = queue
            }
        }
        Self.windows.add(self)
    }
    deinit {
        credentials.clear()
        // A scene may be discarded without a background callback. Selectively lock any keys
        // no surviving foreground window is using or unlocking, or clear all when none remain.
        Task { @MainActor [identities, metadataStore, folderSession] in
            let drain = folderSession?.leave()
            let retained = Self.retainedKeys(metadataStore: metadataStore, identities: identities)
            if retained.isEmpty { await identities.clearSession() }
            else { await identities.clearSession(keeping: retained) }
            await drain?.value
        }
    }
    func load() async {
        let saved = await metadataStore.current()
        metadata = saved.metadata; libraryRevision = saved.revision
        // Before anything connects. A failure leaves the file as it was, to be tried at the next launch;
        // a connection through a jump host is then asked to verify its server's key again.
        try? await trust.adoptJumpRoutes(of: saved.metadata.connections)
        observeLibrary()
        await loadOfflineLibrary()
        loadDownloads()
        await removeLeftovers()
    }
    /// Once a process, before anything is played or exported: what a previous process left behind,
    /// and previewed files past their age or size limit.
    private static var removedLeftovers = false
    private func removeLeftovers() async {
        guard !Self.removedLeftovers else { return }
        Self.removedLeftovers = true
        RemotePlaybackController.removeLeftovers()
        RemoteOriginalExporter.removeAbandonedExports(in: FileManager.default.temporaryDirectory.appendingPathComponent("RemoteOriginalExports-v1", isDirectory: true))
        PickedLibraryFile.removeAbandoned()
        await resources.trimCache()
    }
    /// Follows the saved library, so a connection, key, favourite or recent changed in another window
    /// shows in this one.
    private func observeLibrary() {
        let store = metadataStore
        libraryObservation = OfflineLibraryObservation(Task { [weak self] in
            for await saved in await store.changes() {
                guard !Task.isCancelled, let self else { return }
                self.takeIn(saved)
            }
        })
    }
    /// Takes in a save of the library, reported by the store or returned from this window's own change.
    /// Saves are numbered. One this window already has is ignored, however late it is reported, so it
    /// can't replace what was saved since. This window's own, when nothing else was saved before it, is
    /// already in its copy. Anything else replaces the copy: it holds what another window changed.
    private func takeIn(_ saved: MetadataStore.Saved) {
        guard saved.revision > libraryRevision else { return }
        let nothingBetween = saved.revision == libraryRevision + 1
        libraryRevision = saved.revision
        if saved.origin == libraryOrigin, nothingBetween { return }
        libraryChanged(to: saved.metadata)
    }
    private func libraryChanged(to value: AppMetadata) {
        // Demo shows its own library; the real one is kept current for leaving it.
        if demo {
            libraryReplacements += 1
            let changed = realMetadata.connections.contains { !value.connections.contains($0) }
            realMetadata = value
            // Keys are kept through Demo, so one the connection edited or removed elsewhere used must go now.
            if changed { Task { await lockUnreferencedKeys() } }
            return
        }
        let previous = metadata.connections
        // A change in the UTF-8 spelling of the account or starting folder can
        // address another resource even though the strings compare equal.
        let affected = Set(previous.filter { old in
            !value.connections.contains { FolderTransferTarget.matches(old, $0) }
        }.map(\.id))
        guard value != metadata || !affected.isEmpty else { return }
        metadata = value
        libraryReplacements += 1
        // A connection edited or removed elsewhere is treated as one edited or removed here: what
        // was read through its old settings isn't shown under the new ones, and its session ends.
        guard !affected.isEmpty else { return }
        for id in affected { clearCredentials(id) }
        // Its downloads stop as they did in the window that changed it. That window stopped those it knew of;
        // these are any this one started on the connection as it was, before it heard. A download started on the
        // connection as it is now goes on, however late this window hears.
        let current = value.connections
        if let review = folderUploadReview, affected.contains(review.request.item.profile.id) { folderUploadReview = nil }
        for id in affected { folderConnectionRevisions[id, default: 0] &+= 1 }
        let retired = Task {
            guard folderQueueForStopping?.activeID != nil else { return }
            let saved = await metadataStore.snapshot().connections
            await interruptFolderTransfer(reason: Self.changedConnectionTransferMessage) { profile in
                affected.contains(profile.id) && !current.contains { FolderTransferTarget.matches(profile, $0) }
                    && !saved.contains { FolderTransferTarget.matches(profile, $0) }
            }
        }
        if let downloads {
            Task.immediate {
                await downloads.interrupt(reason: Self.changedConnectionDownloadMessage) { item in
                    affected.contains(item.profile.id) && !current.contains { FolderTransferTarget.matches(item.profile, $0) }
                }
            }
        }
        if let transfers {
            Task.immediate {
                await transfers.interrupt(reason: Self.changedConnectionTransferMessage) { item in
                    item.profiles.contains { profile in
                        affected.contains(profile.id) && !current.contains { FolderTransferTarget.matches(profile, $0) }
                    }
                }
            }
        }
        routes.removeAll { affected.contains($0.connectionID) }
        affected.forEach { forgetListings(of: $0); parkedRoutes[$0] = nil }
        guard affected.contains(where: { connectionStates[$0] != nil || foregroundConnectionID == $0 }) else {
            // No session to end, but keys are kept after a reset or Demo, so one nothing uses now is locked.
            Task { await retired.value; await lockUnreferencedKeys() }
            return
        }
        sessionRevision += 1
        Task {
            await retired.value
            await disconnect(preservingDownloads: true, keepingKeys: true)
            await lockUnreferencedKeys()
        }
    }
    /// Changes this window's copy of the library at once and then the saved one, which another window may
    /// have changed since: see `MetadataStore.update`.
    @discardableResult private func updateLibrary(_ change: @escaping @Sendable (inout AppMetadata) throws -> Void) async -> Bool {
        do {
            try change(&metadata)
            guard !demo else { return true }
            let replacements = libraryReplacements
            ownSaveFinished(try await metadataStore.update(origin: libraryOrigin, change), replacements: replacements)
            return true
        } catch {
            // Even an equal revision must replace the optimistic edit. A later save may
            // already have arrived while current() was returning to the main actor.
            let saved = await metadataStore.current()
            if saved.revision >= libraryRevision {
                libraryRevision = saved.revision
                libraryChanged(to: saved.metadata)
            }
            errorMessage = error.localizedDescription
            return false
        }
    }
    /// This window's copy held its own change before it was saved. If another window's save replaced
    /// the copy while this one waited, the copy no longer does, and the save just made is the one
    /// that holds both. A newer save already taken in holds it too.
    private func ownSaveFinished(_ saved: MetadataStore.Saved, replacements: Int) {
        guard libraryReplacements != replacements else { takeIn(saved); return }
        guard saved.revision >= libraryRevision else { return }
        libraryRevision = saved.revision
        libraryChanged(to: saved.metadata)
    }
    private func loadDownloads() {
        // A shared queue may shut down on behalf of another window. While a window
        // is in front, leave key locking to its model, including on Disconnect All.
        let foreground = { [weak metadataStore, weak identities] in
            Self.windows.allObjects.contains {
                $0.metadataStore === metadataStore && $0.identities === identities && $0.isForeground
            }
        }
        let queue: TransferManager?
        do {
            let loaded = try TransferManager.shared(directory: demo ? transferDirectory.appendingPathComponent("Demo", isDirectory: true) : transferDirectory)
            let coordinator = BackgroundDownloadCoordinator.shared(for: loaded)
            loaded.hasForegroundWindow = foreground
            backgroundTransfers = coordinator
            loaded.didChange = { [weak coordinator, weak loaded] in
                guard let loaded else { return }
                coordinator?.update(loaded)
                // The last member to stop need not be the one that succeeded.
                // Each window reports only its own completions for this queue.
                if !loaded.hasPendingTransfers {
                    for window in Self.windows.allObjects where window.transfers === loaded {
                        window.reportFinishedTransfers()
                    }
                }
            }
            queue = loaded; transferError = nil
        } catch { queue = nil; transferError = error.localizedDescription }
        if transfers !== queue {
            finishedSinceIdle.removeAll()
            transferNoticeTask?.cancel()
            transferNotice = nil
        }
        do {
            let manager = try DownloadManager.shared(directory: demo ? downloadDirectory.appendingPathComponent("Demo", isDirectory: true) : downloadDirectory)
            manager.protectedDataAvailable = { UIApplication.shared.isProtectedDataAvailable }
            let coordinator = BackgroundDownloadCoordinator.shared(for: manager)
            manager.hasForegroundWindow = foreground
            backgroundDownloads = coordinator
            manager.didChange = { [weak coordinator, weak manager] in
                guard let coordinator, let manager else { return }
                coordinator.update(manager)
            }
            if downloadSceneRegistration?.manager !== manager || downloadSceneRegistration?.transfers !== queue {
                downloadSceneRegistration = DownloadSceneRegistration(manager: manager, transfers: queue, folders: folderSession?.queue)
            }
            manager.setForeground(isForeground, sceneID: downloadSceneRegistration?.id)
            queue?.setForeground(isForeground, sceneID: downloadSceneRegistration?.id)
            downloads = manager; downloadError = nil; transfers = queue
        } catch { downloads = nil; transfers = nil; downloadSceneRegistration = nil; downloadError = error.localizedDescription }
    }
    func enqueueDownload(profile: ConnectionProfile, entry: RemoteEntry) {
        guard isForeground, !isDisconnecting, disconnectWork == nil, let downloads, canQueueFile(on: profile) else { return }
        do {
            try downloads.enqueue(profile: profile, entry: entry.selectedForTransfer, service: demo ? demoDownloadTransport : downloadTransport,
                onFailure: queueFailureHandler())
            sheet = .downloads
        }
        catch { errorMessage = error.localizedDescription }
    }
    var downloadSlots: Int { downloads.map { max(0, DownloadManager.maximumItems - $0.items.count) } ?? 0 }
    var copySlots: Int {
        guard canTransfer, let transfers else { return 0 }
        return TransferManager.maximumItems - transfers.items.filter {
            transfers.isActive($0.id) || ($0.state != .completed && $0.state != .cancelled)
        }.count
    }
    func enqueueDownloads(profile: ConnectionProfile, entries: [RemoteEntry]) {
        guard isForeground, !isDisconnecting, disconnectWork == nil, let downloads, canQueueFile(on: profile) else { return }
        let files = entries.filter { $0.kind == .file }
        let results = downloads.enqueueSelection(profile: profile, entries: files,
            service: demo ? demoDownloadTransport : downloadTransport, onFailure: queueFailureHandler())
        var failures = [String]()
        for (entry, result) in zip(files, results) {
            if case .failure(let error) = result {
                failures.append("\(RemotePath.displayName(entry.name)) — \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty { errorMessage = "\(failures.count) couldn’t be queued.\n" + failures.prefix(3).joined(separator: "\n") }
    }
    func pauseDownload(_ id: UUID) { downloads?.pause(id) }
    func retryDownload(_ item: ManagedDownload) {
        guard isForeground, !isDisconnecting, disconnectWork == nil, let profile = profile(item.profile.id),
              canQueueFile(on: profile) else { return }
        do {
            try downloads?.retry(item.id, profile: profile, service: demo ? demoDownloadTransport : downloadTransport,
                onFailure: queueFailureHandler())
        }
        catch { errorMessage = error.localizedDescription }
    }
    /// A download or transfer this window queued keeps its place if the window enters or leaves Demo, as when it
    /// goes to the background, and other windows keep the queue going. Its failure is then shown only in its list:
    /// a trust or unlock prompt for a real server doesn't appear over Demo, nor one for Demo's over the real library.
    private func queueFailureHandler() -> (Error, ConnectionProfile) -> Void {
        let queuedInDemo = demo
        return { [weak self] error, profile in
            guard let self, self.demo == queuedInDemo else { return }
            self.handleDownloadFailure(error, profile: profile)
        }
    }
    private func handleDownloadFailure(_ error: Error, profile: ConnectionProfile) {
        guard isForeground, isSecurityError(error) else { return }
        handleTransferFailure(error, profile: profile)
    }

    // MARK: Uploads and copies between servers

    var canTransfer: Bool { isForeground && !isDisconnecting && disconnectWork == nil && transfers != nil && uploadTransport != nil }
    /// Whether uploads and copies can run at all: an injected transport may only read.
    var supportsTransfers: Bool { transfers != nil && uploadTransport != nil }
    /// Where files picked or dropped for upload are copied before they are queued, inside the queue's own
    /// protected folder so that moving them into it is a rename.
    func incomingUploadDirectory() throws -> URL {
        let base = demo ? transferDirectory.appendingPathComponent("Demo", isDirectory: true) : transferDirectory
        let folder = base.appendingPathComponent(TransferManager.incomingFolderName, isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }
    /// The name in a folder that a picked file would replace, as the server spells it. Compared as text first:
    /// every name from a file URL has its accents written apart, and most servers' don't, so sending the picked
    /// spelling would add a second file. A folder can hold both; then only the exact bytes will do.
    static func heldName(for file: URL, among names: [String]) -> String? {
        let picked = file.lastPathComponent, same = names.filter { $0 == picked }
        return same.first { $0.utf8.elementsEqual(picked.utf8) } ?? (same.count == 1 ? same[0] : nil)
    }
    /// Queues copies this app owns, which are moved into the queue. `taken` are the names the folder is known
    /// to hold; a file with one of them is sent with `answer`, or left out when there is none. The server
    /// still decides when each file is named: a name taken since is never written over without being asked.
    func enqueueUploads(_ files: [URL], to profile: ConnectionProfile, directory: String,
                        taken: [String] = [], answer: UploadConflictPolicy? = nil) async {
        defer { for file in files { try? FileManager.default.removeItem(at: file) } }
        guard canTransfer, let transfers, let transport = uploadTransport else { return }
        let revision = sessionRevision
        var used = Set<String>()
        for file in files {
            guard canTransfer, self.transfers === transfers, sessionRevision == revision,
                  self.profile(profile.id) == profile, !Task.isCancelled, canQueueFile(on: profile) else { return }
            let held = Self.heldName(for: file, among: taken), name = held ?? file.lastPathComponent
            let conflict: UploadConflictPolicy
            if held != nil {
                guard let answer else { continue }
                conflict = answer
            } else { conflict = used.contains(name) ? .keepBoth : .fail } // Two files of one name were chosen together.
            used.insert(name)
            do {
                try await transfers.enqueueUpload(consuming: file, named: name, to: profile, directory: directory, conflict: conflict,
                                                  service: transport, onFailure: queueFailureHandler(), onCompletion: transferCompletionHandler())
            } catch is CancellationError { return }
            catch { errorMessage = "“\(RemotePath.displayName(name))” wasn’t queued. \(error.localizedDescription)" }
        }
    }
    /// Queues copies of files on one server into a folder on another, or elsewhere on the same one.
    func enqueueCopies(_ entries: [RemoteEntry], from source: ConnectionProfile, to profile: ConnectionProfile, directory: String,
                       taken: Set<RemotePathKey> = [], answer: UploadConflictPolicy? = nil) {
        guard canTransfer, let transfers, let transport = uploadTransport,
              canQueueFile(on: source), canQueueFile(on: profile) else { return }
        var used = Set<RemotePathKey>()
        transfers.savingOnce {
            for entry in entries {
                let name = entry.exportFilename ?? entry.name
                let key = RemotePathKey(name)
                let conflict: UploadConflictPolicy
                if taken.contains(key) {
                    guard let answer else { continue }
                    conflict = answer
                } else { conflict = used.contains(key) ? .keepBoth : .fail }
                used.insert(key)
                do {
                    try transfers.enqueueCopy(of: entry.selectedForTransfer, from: source, to: profile, directory: directory, conflict: conflict,
                                              service: transport, onFailure: queueFailureHandler(), onCompletion: transferCompletionHandler())
                } catch { errorMessage = "“\(RemotePath.displayName(name))” wasn’t queued. \(error.localizedDescription)" }
            }
        }
    }
    func pauseTransfer(_ id: UUID) { transfers?.pause(id) }
    /// Continues from the bytes the server kept, after a pause or a failure. `conflict` answers a name that turned out to be taken.
    func retryTransfer(_ item: ManagedTransfer, conflict: UploadConflictPolicy? = nil) {
        guard canTransfer, let transport = uploadTransport, item.profiles.allSatisfy({ canQueueFile(on: $0) }) else { return }
        seenTransferProblems.remove(item.id)
        do {
            try transfers?.retry(item.id, profiles: item.profiles.compactMap { profile($0.id) }, conflict: conflict, service: transport,
                                 onFailure: queueFailureHandler(), onCompletion: transferCompletionHandler())
        } catch { errorMessage = error.localizedDescription }
    }
    func retryTransfers(_ items: [ManagedTransfer]) {
        transfers?.savingOnce { for item in items { retryTransfer(item) } }
    }
    func removeTransfer(_ item: ManagedTransfer) { transfers?.remove(item.id, service: isForeground ? uploadTransport : nil) }
    /// Failed and interrupted transfers already looked at in the Transfers list, which the toolbar button no
    /// longer points to.
    private var seenTransferProblems: Set<UUID> = []
    var unseenTransferProblems: Int {
        transfers?.problemTransferIDs.subtracting(seenTransferProblems).count ?? 0
    }
    func transferProblemsSeen() {
        let problems = transfers?.problemTransferIDs ?? []
        if problems != seenTransferProblems { seenTransferProblems = problems }
    }
    func markConnected(_ id: UUID) {
        if connectionStates[id] != "Connected" { connectionStates[id] = "Connected" }
    }
    /// A server reached outside the folder and reader on screen, as when choosing where a copy goes.
    func noteConnected(_ id: UUID) {
        markConnected(id)
        // Counted among the servers kept connected, as the one used longest ago.
        if !hostOrder.contains(id) { hostOrder.insert(id, at: 0) }
    }
    /// The uploads and copies using a connection that are still in the Transfers list.
    func transfers(using profile: ConnectionProfile) -> [ManagedTransfer] {
        transfers?.items.filter { $0.profiles.contains { $0.id == profile.id } } ?? []
    }
    private func transferCompletionHandler() -> (ManagedTransfer) -> Void {
        let queuedInDemo = demo
        return { [weak self] item in
            guard let self, self.demo == queuedInDemo else { return }
            self.folderChanged(item.destination.id, path: item.directory)
            self.finishedSinceIdle.append(item)
        }
    }
    /// What the toolbar button says for a few seconds once the queue has nothing left: a transfer into a folder
    /// that isn't on screen would otherwise end without a sign.
    private(set) var transferNotice: String?
    @ObservationIgnored private var transferNoticeTask: Task<Void, Never>?
    @ObservationIgnored private var finishedSinceIdle: [ManagedTransfer] = []
    private func reportFinishedTransfers() {
        guard let item = finishedSinceIdle.last else { return }
        let finished = finishedSinceIdle
        finishedSinceIdle = []
        let folder = RemotePath.displayName(RemotePath.name(of: item.directory))
        let verb = finished.allSatisfy(\.isCopy) ? "Copied" : finished.contains(where: \.isCopy) ? "Transferred" : "Uploaded"
        transferNotice = finished.count == 1 ? "\(verb) \(RemotePath.displayName(item.filename)) to \(folder)" : "\(verb) \(finished.count) files"
        transferNoticeTask?.cancel()
        transferNoticeTask = Task { [weak self, waitForNotice = transferNoticePause] in
            try? await waitForNotice()
            if !Task.isCancelled { self?.transferNotice = nil }
        }
    }
    @ObservationIgnored var transferNoticePause: @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(4)) }
    /// A file arrived in this folder. What is remembered of it is checked with the server when next shown;
    /// a view showing it now lists it again, by `folderChangeCount`.
    private func folderChanged(_ id: UUID, path: String) {
        for key in directories.keys where key.id == id && directories[key]?.listing.path.utf8.elementsEqual(path.utf8) == true {
            directories[key]?.storedAt = nil
        }
    }
    /// Names were removed from `folders`, added to them or changed in them, and `gone` are paths that no
    /// longer hold what they did: deleted, or moved away. Nothing remembered under a path that has gone is
    /// shown again, a reader open on one closes, and each folder on screen lists itself again.
    func itemsChanged(on id: UUID, in folders: [String], gone: [String] = []) {
        // Each remembered path asks after its own ancestors, which costs its depth however many have gone.
        let goneKeys = Set(gone.map(RemotePathKey.init))
        func isGone(_ path: String) -> Bool {
            RemotePath.selfAndAncestors(of: path).contains { goneKeys.contains(RemotePathKey($0)) }
        }
        if !goneKeys.isEmpty {
            for key in directoryOrder where key.id == id {
                if let listing = directories[key]?.listing, isGone(listing.path) || isGone(key.path.path) { directories.removeValue(forKey: key) }
            }
            directoryOrder.removeAll { directories[$0] == nil }
            for key in documentOrder where key.id == id && isGone(key.path.path) { documents.removeValue(forKey: key) }
            documentOrder.removeAll { documents[$0] == nil }
            folderPrefetchQueue.removeAll { $0.profile.id == id && isGone($0.path) }
            var closed: RemoteEntry?
            routes.removeAll { route in
                guard case .file(id, let entry) = route, isGone(entry.path) else { return false }
                closed = entry
                return true
            }
            // A recent file is shown beside its folder with no route for the folder. When the file goes,
            // the folder it was chosen in stays on screen.
            if let closed, !routes.contains(where: { if case .folder(id, _) = $0 { return true }; return false }) {
                let folder = RemotePath.parent(of: closed.path)
                if !isGone(folder) { routes.append(.folder(id, folder)) }
            }
        }
        for folder in folders {
            folderChanged(id, path: folder)
            if let transfers { transfers.noteChange(on: id, in: folder) } else { files.noteChange(id, path: folder) }
        }
    }
    /// Takes paths that have gone out of the favourites and recents, or points them at where a move put them.
    func updateSavedLocations(on id: UUID, gone: [String], moved: [(from: String, to: String)] = []) async {
        // Unsaved edits kept for a file follow it, or go with it.
        if let drafts = editorDrafts { afterEarlierDraftWork { await drafts.follow(connectionID: id, gone: gone, moved: moved) } }
        let goneKeys = Set(gone.map(RemotePathKey.init))
        let destinations = Dictionary(moved.map { (RemotePathKey($0.from), $0.to) }, uniquingKeysWith: { _, last in last })
        // Nil when nothing above the path changed; otherwise where it is now, or nil within for one that has gone.
        let fate: @Sendable (String) -> String?? = { path in
            for place in RemotePath.selfAndAncestors(of: path) {
                let key = RemotePathKey(place)
                if goneKeys.contains(key) { return .some(nil) }
                // What follows the moved item's own path is kept: a favourite inside a moved folder moves with it.
                if let destination = destinations[key] {
                    return destination + String(decoding: path.utf8.dropFirst(place.utf8.count), as: UTF8.self)
                }
            }
            return nil
        }
        guard (metadata.favourites + metadata.recents).contains(where: { $0.connectionID == id && fate($0.path) != nil }) else { return }
        let rewrite: @Sendable (SavedLocation) -> SavedLocation? = { location in
            guard location.connectionID == id, let fate = fate(location.path) else { return location }
            guard let destination = fate else { return nil }
            let renamed = destinations[RemotePathKey(location.path)] != nil ? RemotePath.name(of: destination) : location.name
            return SavedLocation(id: location.id, connectionID: id, path: destination, name: renamed, visitedAt: location.visitedAt)
        }
        await updateLibrary { library in
            library.favourites = library.favourites.compactMap(rewrite)
            library.recents = library.recents.compactMap(rewrite)
        }
    }
    /// The scene is active again. Only a return from the background starts a new session. Control Centre, a system
    /// prompt and Face ID leave the scene inactive with its connection open, and need nothing read again.
    /// Retry a failure on the visible connection because the scene may have been waiting for the Local
    /// Network prompt or for Wi-Fi. A declined key confirmation waits for an explicit retry.
    func sceneBecameActive() {
        let returning = !isForeground
        isForeground = true
        downloads?.setForeground(true, sceneID: downloadSceneRegistration?.id)
        transfers?.setForeground(true, sceneID: downloadSceneRegistration?.id)
        if !returning {
            guard let id = routes.last?.connectionID, connectionStates[id] == Self.disconnectedState,
                  !declinedConfirmations.contains(id) else { return }
        }
        sessionRevision += 1
    }
    private static let disconnectedState = "Disconnected"
    func isConnected(_ connectionID: UUID) -> Bool {
        demo || (connectionStates[connectionID].map { $0 != Self.disconnectedState } ?? false)
    }
    private func loadOfflineLibrary() async {
        offlineObservation = nil
        let token = UUID(); offlineLibraryToken = token
        offlineStore = nil; offlinePins = []; offlineFolders = []; offlineError = nil; offlineReview = nil; offlineSummary = nil
        do {
            let directory = demo ? offlineDirectory.appendingPathComponent("Demo", isDirectory: true) : offlineDirectory
            let store = try await OfflineFileStore.shared(directory: directory)
            let library = await store.librarySnapshot()
            guard offlineLibraryToken == token else { return }
            offlineStore = store; offlinePins = library.files; offlineFolders = library.folders
            offlineObservation = OfflineLibraryObservation(Task { [weak self] in
                for await _ in await store.changes() {
                    let library = await store.librarySnapshot()
                    guard !Task.isCancelled, self?.offlineLibraryToken == token else { return }
                    self?.offlinePins = library.files; self?.offlineFolders = library.folders
                }
            })
        } catch { if offlineLibraryToken == token { offlineError = error.localizedDescription } }
    }
    /// A live failure can offer a standalone pin or a folder member. Only a
    /// copy from this exact server route and byte path is a candidate.
    func offlineCopy(profile: ConnectionProfile, path: String) -> OfflinePin? {
        guard !offlinePins.isEmpty else { return nil }
        let route = OfflinePin.routeKey(profile)
        return offlinePins.lazy.filter { $0.matches(profile, routeKey: route, path: path) }
            .max { $0.savedAt < $1.savedAt }
    }
    func openOfflineCopy(_ pin: OfflinePin) {
        guard isForeground, !isDisconnecting, offlinePins.contains(pin) else { return }
        switch sheet {
        case nil, .quickOpen: sheet = .offlineDocument(pin)
        default: break
        }
    }
    func offlinePin(profile: ConnectionProfile, path: String) -> OfflinePin? {
        guard !offlinePins.isEmpty else { return nil }
        let route = OfflinePin.routeKey(profile)
        return standaloneOfflinePins.first { $0.matches(profile, routeKey: route, path: path) }
    }
    func offlineFolder(profile: ConnectionProfile, path: String) -> OfflineFolderPin? {
        guard !offlineFolders.isEmpty else { return nil }
        let route = OfflinePin.routeKey(profile)
        return offlineFolders.first { $0.matches(profile, routeKey: route, path: path) }
    }
    func pinOffline(profile: ConnectionProfile, entry: RemoteEntry, includeHidden: Bool = false, incremental: Bool = false) {
        guard pinTask == nil, isForeground, !isDisconnecting, disconnectWork == nil,
              let store = offlineStore else { return }
        let token = UUID(), revision = sessionRevision
        let transport = entry.kind == .directory ? searchService : service
        offlineSummary = nil
        pinToken = token; pinningName = entry.exportFilename ?? entry.name; pinConnectionID = profile.id
        pinProgress = .init(); cancellingPin = false
        folderPinProgress = entry.kind == .directory ? .init() : nil
        pinTask = Task { [self] in
            do {
                if entry.kind == .directory {
                    let previous = incremental ? await store.librarySnapshot() : nil
                    let folder = try await store.pinFolder(profile: profile, path: entry.path, includeHidden: includeHidden,
                        incremental: incremental, service: transport, operationID: token) { [weak self] progress in
                            await self?.updateFolderPinProgress(progress, token: token)
                        }
                    if let previous, let old = previous.folders.first(where: { $0.id == folder.id }) {
                        let before = Set(old.fileIDs), after = Set(folder.fileIDs)
                        let originals = Set(previous.files)
                        let files = await store.snapshot().filter { after.contains($0.id) && !originals.contains($0) }
                        let bytes = files.reduce(0) { $0 + $1.byteCount }
                        if revision == sessionRevision, pinToken == token {
                            offlineSummary = "\(after.subtracting(before).count) added · \(before.subtracting(after).count) removed · \(files.count) downloaded (\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))"
                        }
                    }
                } else {
                    _ = try await store.pin(profile: profile, entry: entry.selectedForTransfer, allowedRoot: entry.selectionRoot,
                                            service: transport, operationID: token) { [weak self] progress in
                        await self?.updatePinProgress(progress, token: token)
                    }
                }
            } catch is CancellationError { }
            catch {
                if !Task.isCancelled, revision == sessionRevision, isForeground {
                    if isSecurityError(error) { handleTransferFailure(error, profile: profile) }
                    else if let remote = error as? RemoteFileError {
                        switch remote {
                        case .connectionEnded, .timedOut, .unavailable: handle(error, profile: profile)
                        default: break
                        }
                    }
                    if sheet == nil || sheet?.id == "offlineFiles" { errorMessage = Self.transferMessage(for: error) }
                }
            }
            // A cancelled future-backed transfer can still be draining. Keep the UI slot until
            // its private output is gone; disconnect closes the channel before waiting here.
            await store.waitForCancelledTransfer(token)
            guard pinToken == token else { return }
            await refreshOfflineSnapshot(store)
            pinTask = nil; pinToken = nil; pinningName = nil; cancellingPin = false; pinConnectionID = nil
            folderPinProgress = nil
        }
    }
    private func refreshOfflineSnapshot(_ store: OfflineFileStore) async {
        let library = await store.librarySnapshot()
        guard offlineStore === store else { return }
        offlinePins = library.files; offlineFolders = library.folders
    }
    private func updateFolderPinProgress(_ progress: OfflineFolderProgress, token: UUID) {
        guard pinToken == token, !cancellingPin else { return }
        folderPinProgress = progress
        pinProgress = .init(receivedBytes: progress.bytes)
    }
    private func updatePinProgress(_ progress: DownloadProgress, token: UUID) {
        guard pinToken == token, !cancellingPin else { return }
        pinProgress = progress
    }
    func cancelOfflinePin() {
        guard pinTask != nil else { return }
        cancellingPin = true; pinTask?.cancel()
    }
    func removeOfflinePin(_ pin: OfflinePin) async {
        guard let store = offlineStore else { return }
        do { try await store.remove(pin.id); await refreshOfflineSnapshot(store) }
        catch { errorMessage = error.localizedDescription }
    }
    func refreshOfflinePin(_ pin: OfflinePin) {
        guard let profile = profile(pin.connectionID), pin.matches(profile, path: pin.path) else {
            errorMessage = "This connection has changed or was removed. The saved copy is still available. Save a new copy from the current connection to update it."
            return
        }
        pinOffline(profile: profile, entry: .init(name: RemotePath.name(of: pin.path), path: pin.path,
                                                kind: .file, exportFilename: pin.filename))
    }
    func removeOfflineFolder(_ folder: OfflineFolderPin) async {
        guard let store = offlineStore else { return }
        do { try await store.removeFolder(folder.id); await refreshOfflineSnapshot(store) }
        catch { errorMessage = error.localizedDescription }
    }
    /// The connection a saved folder is updated from, or nil, having said why, when it's no longer the one it came from.
    func offlineProfile(for folder: OfflineFolderPin) -> ConnectionProfile? {
        guard let profile = profile(folder.connectionID), folder.matches(profile, path: folder.path) else {
            errorMessage = "This connection has changed or was removed. The saved folder is still available. Save a new copy from the current connection to update it."
            return nil
        }
        return profile
    }
    func refreshOfflineFolder(_ folder: OfflineFolderPin, incremental: Bool = false) {
        guard let profile = offlineProfile(for: folder) else { return }
        pinOffline(profile: profile, entry: .init(name: folder.name, path: folder.path, kind: .directory), includeHidden: folder.includeHidden, incremental: incremental)
    }
    func prepareReadingPosition(_ position: DocumentReadingPosition, text: String, profile: ConnectionProfile, path: String, discardingCurrent: Bool = false) async {
        await position.prepare(text: text, store: demo ? nil : readingPositions, connectionID: profile.id, path: path, discardingCurrent: discardingCurrent)
    }
    /// Returns false when the preview should open without a saved position.
    func preparePDFReadingPosition(_ position: DocumentReadingPosition, fileURL: URL, profile: ConnectionProfile, path: String) async -> Bool {
        await position.preparePDF(fileURL: fileURL, store: demo ? nil : readingPositions, connectionID: profile.id, path: path)
    }
    func profile(_ id: UUID) -> ConnectionProfile? { metadata.connections.first { $0.id == id } }
    /// Offline copies share the connected reader's history. A removed connection's history was
    /// deleted with it; its surviving copies must not start writing new history under that id.
    func offlineReadingPositions(for pin: OfflinePin) -> ReadingPositionStore? {
        demo || profile(pin.connectionID) == nil ? nil : readingPositions
    }
    /// Installation is direct: a bastion-only identity must not prefill the destination account.
    func installationConnection(for identity: IdentityMetadata) -> ConnectionProfile? {
        metadata.connections.first { $0.identityID == identity.id }
    }
    @discardableResult func saveConnection(_ value: ConnectionProfile) async -> Bool {
        guard demo || !Self.windows.allObjects.contains(where: {
            $0.metadataStore === metadataStore && $0.deletingConnections.contains(value.id)
        }) else {
            errorMessage = "This connection is being deleted. Check the saved connections before trying again."
            return false
        }
        // Its downloads stop, in every window: its server, account or key may have changed, and Retry won't
        // continue one across a changed connection. Other connections' downloads go on.
        let release = holdTransfers(includingFiles: true) { $0.id == value.id }
        defer { release() }
        await interruptTransfers { $0.id == value.id }
        // A connection being added has no session and nothing read through it, so the servers already
        // connected stay connected and their folders aren't listed again. An edit ends every session.
        let previous = profile(value.id)
        if previous != nil {
            await disconnect(preservingDownloads: true, keepingKeys: true)
            sessionRevision += 1
        }
        // The iPad sidebar can edit the connection whose reader is still on screen.
        routes.removeAll { $0.connectionID == value.id }
        parkedRoutes[value.id] = nil
        do { try await searchIndexStore().remove(connectionID: value.id) }
        catch { errorMessage = error.localizedDescription }
        let saved = await updateLibrary { library in
            library.connections.removeAll { $0.id == value.id }
            library.connections.append(value)
        }
        guard saved else { return false }
        if let previous, EditorDraft.routeKey(previous) != EditorDraft.routeKey(value), let drafts = editorDrafts {
            // A pending write from the old editor must not put its text back after removal.
            afterEarlierDraftWork { await drafts.removeAll(connectionID: value.id) }
            await draftWork?.value
        }
        // An edit may have moved the connection to another key.
        await lockUnreferencedKeys()
        return true
    }
    /// The files downloaded through a connection that are still in the Downloads list.
    func downloads(from profile: ConnectionProfile) -> [ManagedDownload] {
        downloads?.items.filter { ConnectionRemoval.includesTransfer($0.profile, for: profile) } ?? []
    }
    func connectionRemoval(for profile: ConnectionProfile) -> ConnectionRemoval {
        let matchingTransfers = transfers(using: profile).filter { item in
            item.profiles.allSatisfy { $0.id != profile.id || ConnectionRemoval.includesTransfer($0, for: profile) }
        }
        return ConnectionRemoval(window: libraryOrigin, demo: demo, target: folderTransferTarget(profile),
                                 downloads: downloads(from: profile).map(\.id), transfers: matchingTransfers.map(\.id),
                                 folders: folders(from: profile))
    }
    func removeConnection(_ profile: ConnectionProfile, removingDownloads: Bool = false) async {
        await removeConnection(connectionRemoval(for: profile), removingDownloads: removingDownloads)
    }
    func removeConnection(_ question: ConnectionRemoval, removingDownloads: Bool = false) async {
        guard !Task.isCancelled else { return }
        if !demo, let folderTransferError { errorMessage = folderTransferError; return }
        let profile = question.profile, id = profile.id
        guard question.matches(metadata), question.target.revision == folderTransferRevision(for: id),
              question.covers(connectionRemoval(for: profile), moving: folderTransfers?.activeID),
              !folderChangeInProgress(on: profile), demoSwitch == nil else {
            errorMessage = ConnectionRemoval.changed
            return
        }
        let removing = Set(question.folders.filter { removingDownloads || $0.direction == .upload }.map(\.id))
        guard removing.allSatisfy(mayRemoveFolder) else { return }
        let matches = { (candidate: ConnectionProfile) in ConnectionRemoval.includesTransfer(candidate, for: profile) }
        let release = holdTransfers(includingFiles: true, where: matches)
        defer { release() }
        let revision = folderTransferRevision(for: id)
        // Signal all three queues before suspending. A save in a sibling
        // during the drain invalidates this decision, even if it edits back.
        await interruptTransfers(where: matches)
        if !removing.isEmpty { await folderTransfers?.drainUploadInspection(for: removing) }
        let saved = demo ? metadata : await metadataStore.snapshot()
        guard !Task.isCancelled else { return }
        guard revision == folderTransferRevision(for: id), demoSwitch == nil, question.matches(saved), question.matches(metadata),
              question.covers(connectionRemoval(for: profile)) else {
            errorMessage = ConnectionRemoval.changed
            return
        }
        guard removing.allSatisfy(mayRemoveFolder) else { return }
        // No further suspension between checking the evidence and retiring
        // these rows. Keep a new edit out until cleanup by connection ID ends.
        if !demo { deletingConnections.insert(id) }
        defer { deletingConnections.remove(id) }
        if !removing.isEmpty {
            guard let folders = folderTransfers else { errorMessage = ConnectionRemoval.changed; return }
            do {
                try folders.remove(removing)
                markFolderResultsUnseen(removing)
            } catch {
                errorMessage = "The connection was kept because its folder transfers couldn’t be removed. " + error.localizedDescription
                return
            }
        }
        if removingDownloads {
            for download in question.downloads {
                do { try downloads?.remove(download) } catch { errorMessage = error.localizedDescription }
            }
        }
        // An upload or copy can't be retried once its connection is gone, so it goes with it, staged file and all.
        transfers?.savingOnce { for transfer in question.transfers { transfers?.remove(transfer) } }
        let removed = await updateLibrary { library in
            // Check inside the store's mutation too. The window can lag a
            // saved change, and a UUID survives edits to the account.
            guard question.matches(library) else { throw RemoteFileError.unavailable(ConnectionRemoval.changed) }
            library.connections.removeAll { $0.id == id }
            library.favourites.removeAll { $0.connectionID == id }
            library.recents.removeAll { $0.connectionID == id }
        }
        guard removed else { return }
        parkedRoutes[id] = nil
        await disconnect(preservingDownloads: true, keepingKeys: true)
        // Images, PDFs and media previewed from it are on disk until they age out.
        await forgetPreviewedFiles()
        routes.removeAll { $0.connectionID == id }
        sessionRevision += 1
        do { try await searchIndexStore().remove(connectionID: id) }
        catch { errorMessage = error.localizedDescription }
        await editorDrafts?.removeAll(connectionID: id)
        if !demo {
            do { try await readingPositions.remove(connectionID: id) }
            catch { errorMessage = error.localizedDescription }
            sortStore.remove(connectionID: id)
        }
        await lockUnreferencedKeys()
        await forgetUnusedHostKeys(of: profile)
    }
    /// A trusted key can only be reset from a connection that uses it. Once the last one is gone
    /// nothing in the app could remove it, so it goes with that connection.
    private func forgetUnusedHostKeys(of removed: ConnectionProfile) async {
        guard !demo else { return }
        let remaining = metadata.connections + (await metadataStore.snapshot().connections)
        for endpoint in HostEndpoint.all(of: removed) where !remaining.contains(where: { HostEndpoint.all(of: $0).contains(endpoint) }) {
            do { try await trust.reset(endpoint: endpoint) } catch { errorMessage = error.localizedDescription }
        }
    }
    private func forgetPreviewedFiles() async {
        await resources.clearCache()
        await RemoteImageDecoder.shared.clear()
    }
    func folderSortOrder(_ id: UUID, path: String) -> FolderSortOrder {
        demo ? .name : sortStore.order(for: id.uuidString + "|" + path)
    }
    func setFolderSortOrder(_ order: FolderSortOrder, id: UUID, path: String) {
        guard !demo else { return }
        sortStore.set(order, for: id.uuidString + "|" + path)
    }
    /// Forgets the trusted key of the saved endpoint, never unsaved edits in the connection form.
    func resetTrust(for profile: ConnectionProfile) async {
        await resetTrust(endpoint: .destination(of: profile), of: profile)
    }
    func resetJumpHostTrust(for profile: ConnectionProfile) async {
        guard let jump = HostEndpoint.jumpHost(of: profile) else { return }
        await resetTrust(endpoint: jump, of: profile)
    }
    /// Forgets a server's trusted key, and with it what was read through that key and kept on the
    /// device: whatever is trusted next must not be shown, or searched, as the server before it.
    /// Every way of resetting trust comes through here. Returns whether the key was forgotten.
    /// `profile` is the connection it was asked from, whose indexes go whether or not it is saved.
    @discardableResult func resetTrust(endpoint: HostEndpoint, of profile: ConnectionProfile? = nil) async -> Bool {
        for window in Self.windows.allObjects where window.trust === trust {
            for connection in window.metadata.connections where HostEndpoint.all(of: connection).contains(endpoint) {
                window.clearCredentials(connection.id)
            }
        }
        let release = holdTransfers(includingFiles: true) { HostEndpoint.all(of: $0).contains(endpoint) }
        defer { release() }
        let reason = "This server's trusted key was forgotten. Retry to check it again and continue."
        await interruptTransfers(reason: reason) { HostEndpoint.all(of: $0).contains(endpoint) }
        await disconnect(preservingDownloads: true, keepingKeys: true)
        let saved = demo ? [] : await metadataStore.snapshot().connections
        var connections = (metadata.connections + saved).filter { HostEndpoint.all(of: $0).contains(endpoint) }.map(\.id)
        if let profile { connections.insert(profile.id, at: 0) }
        var seen = Set<UUID>()
        for id in connections where seen.insert(id).inserted {
            do { try await searchIndexStore().remove(connectionID: id) }
            catch { errorMessage = error.localizedDescription }
        }
        await forgetPreviewedFiles()
        // Forgetting trust must remain possible even when the local search cache is damaged.
        do {
            try await trust.reset(endpoint: endpoint)
            await retireBrowsing(through: endpoint)
            return true
        }
        catch { errorMessage = error.localizedDescription; return false }
    }
    /// Retire only routes that used this key in sibling windows. The resetting
    /// window already closed its browser, but could have reopened a session
    /// during index cleanup. Keep admission held until every such session closes.
    private func retireBrowsing(through endpoint: HostEndpoint) async {
        var closing: [(AppModel, UUID)] = []
        for window in Self.windows.allObjects where window.metadataStore === metadataStore && !window.demo {
            for profile in window.metadata.connections where HostEndpoint.all(of: profile).contains(endpoint) {
                let id = profile.id
                window.foldersAwaitingListing.insert(id)
                window.connectionFailureRevisions[id, default: 0] &+= 1
                if window === self {
                    window.forgetListings(of: id)
                } else {
                    window.endBrowsing(id)
                }
                closing.append((window, id))
            }
        }
        for (window, id) in closing {
            await window.closeHostSession(id)
            // A sibling can reopen the route while we're closing an earlier
            // window. A listing begun on that old session must also expire.
            window.forgetListings(of: id)
        }
    }
    func interruptFolderTransfer(reason: String, where matches: (ConnectionProfile) -> Bool) async {
        guard let queue = folderQueueForStopping else { return }
        discardFolderUploadReviews { matches($0.profile) }
        guard let active = queue.activeProfile, matches(active) else { return }
        await queue.interrupt(reason: reason)
    }
    /// The scoped interrupts mark queued jobs and signal workers before their
    /// first suspension. Start them on this actor without giving a finishing
    /// file a chance to hand its connection to another matching file.
    private func interruptTransfers(reason: String? = nil, where matches: @escaping (ConnectionProfile) -> Bool) async {
        let downloadsStop = Task.immediate { [downloads] in
            guard let downloads else { return }
            await downloads.interrupt(reason: reason ?? Self.changedConnectionDownloadMessage) { matches($0.profile) }
        }
        let transferReason = reason ?? Self.changedConnectionTransferMessage
        let transfersStop = Task.immediate { [transfers] in
            guard let transfers else { return }
            await transfers.interrupt(reason: transferReason) { $0.profiles.contains(where: matches) }
        }
        let folderStop = Task.immediate { await interruptFolderTransfer(reason: transferReason, where: matches) }
        for profile in metadata.connections where matches(profile) && connectionStates[profile.id] != nil {
            await closeHostSession(profile.id)
        }
        await downloadsStop.value
        await transfersStop.value
        await folderStop.value
    }
    static let changedConnectionDownloadMessage = "This download's connection was changed or removed. Download the file again."
    static let changedConnectionTransferMessage = "A connection this transfer uses was changed or removed. Start it again."
    func addIdentity(_ value: IdentityMetadata) async throws {
        guard !demo else { throw RemoteFileError.unavailable("Leave Demo before saving keys.") }
        // Shown only once it's saved.
        let saved = try await metadataStore.update(origin: libraryOrigin) { $0.identities.append(value) }
        if !metadata.identities.contains(where: { $0.id == value.id }) { metadata.identities.append(value) }
        takeIn(saved)
    }
    func deleteIdentity(_ value: IdentityMetadata) async {
        do {
            // Asked of the saved library as well as this window's copy: a connection made in another
            // window a moment ago uses its key too.
            let saved = demo ? [] : await metadataStore.snapshot().connections
            try await identities.delete(value, referencedBy: Set((metadata.connections + saved).flatMap { $0.identityIDs }))
            let id = value.id
            await updateLibrary { $0.identities.removeAll { $0.id == id } }
        } catch { errorMessage = error.localizedDescription }
    }
    func removeFavourite(_ location: SavedLocation) async {
        await updateLibrary { $0.favourites.removeAll { $0.id == location.id } }
    }
    func favourite(profile: ConnectionProfile, path: String) async {
        let id = profile.id
        if metadata.favourites.contains(where: { $0.isAt(path, on: id) }) {
            await updateLibrary { $0.favourites.removeAll { $0.isAt(path, on: id) } }
        } else {
            // Made once, so this window's copy and the saved library hold the same entry.
            let added = SavedLocation(connectionID: id, path: path, name: RemotePath.name(of: path))
            await updateLibrary { library in
                if !library.favourites.contains(where: { $0.isAt(path, on: id) }) { library.favourites.append(added) }
            }
        }
    }
    func isFavourite(_ id: UUID, path: String) -> Bool { metadata.favourites.contains { $0.isAt(path, on: id) } }
    func recordRecent(profile: ConnectionProfile, entry: RemoteEntry) async {
        // Every load and every check of an open file comes here. When it's already the newest recent
        // there is nothing to record, and recording it anyway would rewrite the library, give the
        // row a new identity and have every screen that reads the library made again.
        if let newest = metadata.recents.first, newest.isAt(entry.path, on: profile.id),
           newest.name.utf8.elementsEqual(entry.name.utf8) { return }
        let id = profile.id, path = entry.path
        let added = SavedLocation(connectionID: id, path: path, name: entry.name)
        await updateLibrary { library in
            library.recents.removeAll { $0.isAt(path, on: id) }
            library.recents.insert(added, at: 0)
            library.recents = Array(library.recents.prefix(8))
        }
    }
    func removeRecent(_ location: SavedLocation) async {
        await updateLibrary { $0.recents.removeAll { $0.id == location.id } }
    }
    /// Escalates like `handle`, but describes a chosen file or folder that moved or now leads
    /// elsewhere in its own terms. The document-link message would blame the starting folder,
    /// which no longer bounds downloads, Keep Offline or Save Original.
    func handleTransferFailure(_ error: Error, profile: ConnectionProfile) {
        handle(error, profile: profile)
        if errorMessage == error.localizedDescription { errorMessage = Self.transferMessage(for: error) }
    }
    static func transferMessage(for error: Error) -> String {
        switch error {
        case RemoteDocumentLinkError.outsideConnection, RemoteResourceError.outsideDocument:
            return OriginalFileExportError.outsideRoot.localizedDescription
        default: return error.localizedDescription
        }
    }
    func handle(_ error: Error, profile: ConnectionProfile) {
        if !isDisconnecting, !(error is CancellationError) { lastDiagnosticCategory = DiagnosticCategory(error) }
        // A file refusal, including a link outside its allowed root, says nothing about
        // the SSH session. It must not invalidate another read or reset a declined prompt.
        guard !isDisconnecting, isConnectionSecurityError(error) || SFTPRemoteFileService.isTransportFailure(error) else { return }
        connectionFailureRevisions[profile.id, default: 0] += 1
        connectionStates[profile.id] = Self.disconnectedState
        if folderUploadReview?.request.item.profile.id == profile.id { folderUploadReview = nil }
        if case RemoteFileError.authenticationFailed = error {
            declinedConfirmations.insert(profile.id)
        } else if (error as? IdentityError) == .hardwareKeyDeclined {
            declinedConfirmations.insert(profile.id)
        } else {
            declinedConfirmations.remove(profile.id)
        }
        // A path outside its boundary says nothing about the connection; these do.
        if isConnectionSecurityError(error) {
            mediaSecurityFailures[profile.id] = error.localizedDescription
            forgetListings(of: profile.id)
        }
        if let trustError = error as? HostTrustError {
            func affected(_ target: ConnectionProfile) -> Bool {
                switch trustError {
                case .unknown(let endpoint, _), .changed(let endpoint, _, _): HostEndpoint.all(of: target).contains(endpoint)
                case .invalidKey: target.id == profile.id
                case .invalidStore: true
                }
            }
            discardFolderUploadReviews { affected($0.profile) }
            // Browsing can discover a changed key while a separate, already
            // authenticated folder worker is still using the old connection.
            if let queue = folderQueueForStopping, let active = queue.activeProfile, let id = queue.activeID, affected(active) {
                let release = holdTransfers { $0.id == active.id }
                Task {
                    defer { release() }
                    if queue.activeID == id {
                        await queue.interrupt(reason: "Host key verification failed. Verify the server before retrying.")
                    }
                }
            }
            switch trustError {
            case .unknown(let endpoint, let key): sheet = .trust(endpoint, key)
            case .changed(let endpoint, let previous, let current): sheet = .changed(endpoint, previous, current)
            default: errorMessage = error.localizedDescription
            }
        } else if let locked = error as? ConnectionIdentityUnlockRequired {
            sheet = .unlock(locked.identity)
        } else if (error as? IdentityError) == .missingPassphrase,
                  let key = metadata.identities.first(where: { $0.id == profile.identityID }) {
            sheet = .unlock(key)
        }
    }
    /// Unlocks with the passphrase, keeps a copy for `biometryName` when given, then reconnects.
    /// Throws `CancellationError` without reconnecting when the sheet is dismissed meanwhile.
    func unlockAndConnect(_ identity: IdentityMetadata, passphrase: String, rememberWith biometryName: String?) async throws {
        _ = try await identities.unlock(identity, passphrase: passphrase)
        try Task.checkCancellation()
        if let biometryName {
            // The key is already unlocked; failing to store the copy must not block connecting.
            do { try await identities.enableBiometricUnlock(identity) }
            catch {
                try Task.checkCancellation()
                errorMessage = "The key is unlocked, but \(biometryName) unlock couldn't be turned on. \(error.localizedDescription)"
            }
            // Cancelling does not interrupt the actor call, so check again before reconnecting.
            try Task.checkCancellation()
        }
        sheet = nil; sessionRevision += 1
    }
    private func isConnectionSecurityError(_ error: Error) -> Bool {
        if error is HostTrustError || error is IdentityError || error is ConnectionIdentityUnlockRequired { return true }
        if case RemoteFileError.authenticationFailed = error { return true }
        if case RemoteFileError.securityFailure = error { return true }
        return false
    }
    func isSecurityError(_ error: Error) -> Bool {
        if isConnectionSecurityError(error) { return true }
        if let boundary = error as? RemoteDocumentLinkError, boundary == .outsideConnection { return true }
        if case RemoteResourceError.outsideDocument = error { return true }
        return false
    }
    private func requestFolderDisconnect() -> Task<Void, Never>? {
        let reason = "Disconnected. Reconnect and retry to continue."
        if let folderSession { return folderSession.requestStop(reason: reason) }
        guard let queue = folderQueueForStopping else { return nil }
        return Task.immediate { await queue.interrupt(reason: reason) }
    }
    /// Ends this window's session. Unlocked keys lock again unless `keepingKeys`: that is for changes to
    /// connections, trust or Demo, which close the connection but must not make every key in this window,
    /// including those downloads and other connections use, ask for its passphrase again. Disconnect and
    /// backgrounding lock them. Returns once the folder worker it stopped has drained.
    func disconnect(preservingDownloads: Bool = false, preservingTransfers: Bool? = nil, preservingFolders: Bool? = nil,
                    keepingListings: Bool = false, keepingKeys: Bool = false) async {
        await closeConnections(preservingDownloads: preservingDownloads, preservingTransfers: preservingTransfers,
                               preservingFolders: preservingFolders, keepingListings: keepingListings, keepingKeys: keepingKeys)?.value
    }
    /// Returns once the sessions have closed and the keys have locked. A Files provider can keep the
    /// stopped folder worker waiting indefinitely, so the window mustn't wait for it. The task returned
    /// does, and keeps new folder transfers out of every window until the worker has drained.
    private func closeConnections(preservingDownloads: Bool, preservingTransfers: Bool?, preservingFolders: Bool?,
                                  keepingListings: Bool, keepingKeys: Bool) async -> Task<Void, Never>? {
        clearCredentials()
        folderUploadReview = nil
        let stopFolders = !(preservingFolders ?? preservingDownloads)
        let stoppingFolder = stopFolders ? activeFolder : nil
        let release = stopFolders ? holdTransfers(stoppingFolder: stoppingFolder) { _ in true } : nil
        let folderDrain = stoppingFolder != nil ? requestFolderDisconnect() : nil
        // Tell both queues to stop before waiting for either one. A disconnect
        // joining a close for an edit must also stop any work that close kept.
        let reason = "Transfer interrupted. Retry to continue."
        let stopDownloads = !preservingDownloads && (disconnectWork == nil || downloads?.hasPendingDownloads == true)
        let stopTransfers = !(preservingTransfers ?? preservingDownloads) && (disconnectWork == nil || transfers?.hasPendingTransfers == true)
        let downloadDrain = stopDownloads ? downloads?.interruptNow(reason: reason) : nil
        let transferDrain = stopTransfers ? transfers?.interruptNow(reason: reason) : nil
        if stopDownloads { backgroundDownloads.finish(success: false) }
        if stopTransfers { backgroundTransfers.finish(success: false) }
        if let disconnectWork {
            // Joining a close that keeps keys must not leave them unlocked for a call that locks them.
            let joinedKeepsKeys = disconnectKeepsKeys
            await disconnectWork.value
            await downloadDrain?.value
            await transferDrain?.value
            if !keepingKeys, joinedKeepsKeys || folderDrain != nil { await lockKeysAfterClose() }
        } else {
            let task = Task {
                await downloadDrain?.value
                await transferDrain?.value
                await closeSession(keepingListings: keepingListings, keepingKeys: keepingKeys)
            }
            disconnectWork = task; disconnectKeepsKeys = keepingKeys
            await task.value
            disconnectWork = nil
        }
        guard let folderDrain else { release?(); return nil }
        return Task {
            defer { release?() }
            await folderDrain.value
            // Another window may have finished using a key in the meantime, and this one may have
            // connected again: what it has opened since keeps its keys.
            if !keepingKeys { await lockKeysAfterDisconnecting() }
        }
    }
    /// Locks the keys no saved connection or jump host uses. Used after an edit or removal, so a key whose
    /// last connection moved to another key or went doesn't stay unlocked. What counts as used is the real
    /// library, even in Demo, whose own connections use no real key, and the saved one as well as this
    /// window's copy: a connection another window has just made uses its key too.
    private func lockUnreferencedKeys() async {
        let saved = await metadataStore.snapshot()
        let referenced = Set((realLibrary.connections + saved.connections).flatMap(\.identityIDs))
        await identities.clearSession(keeping: referenced)
    }
    private var realLibrary: AppMetadata { demo ? realMetadata : metadata }
    /// Explicit Disconnect differs from background suspension: discard the whole route stack.
    func disconnectAndGoHome() async {
        guard !isDisconnecting else { return }
        isDisconnecting = true
        sessionRevision += 1
        routes = []; sheet = nil; errorMessage = nil
        parkedRoutes = [:]; hostOrder = []
        connectionStates = [:]; clearCaches()
        let draining = await closeConnections(preservingDownloads: false, preservingTransfers: nil, preservingFolders: nil,
                                              keepingListings: false, keepingKeys: false)
        isDisconnecting = false
        await draining?.value
    }
    /// The key exchange of this server's open connection; nil when it isn't connected, and in Demo.
    func keyExchange(of connectionID: UUID) async -> ConnectionKeyExchange? {
        await (searchService as? any KeyExchangeReporting)?.keyExchange(of: connectionID)
    }

    /// Disconnects one server and leaves the others connected, each where it was. With no other server
    /// connected this is Disconnect: everything closes, transfers stop and keys lock.
    func disconnect(_ profile: ConnectionProfile) async {
        guard connectionStates.contains(where: { $0.key != profile.id && $0.value != Self.disconnectedState }) else {
            await disconnectAndGoHome(); return
        }
        guard !isDisconnecting, disconnectWork == nil else { return }
        let id = profile.id
        let stoppingFolder = folderQueueForStopping?.activeProfile?.id == id ? activeFolder : nil
        let release = holdTransfers(stoppingFolder: stoppingFolder) { $0.id == id }
        defer { release() }
        endBrowsing(id)
        let folderStop = stoppingFolder != nil ? Task.immediate {
            await interruptFolderTransfer(reason: "Disconnected. Reconnect and retry to continue.") { $0.id == id }
        } : nil
        await closeHostSession(id)
        await lockKeysAfterDisconnecting()
        if let folderStop {
            await folderStop.value
            // An ordinary transfer may itself have finished in the meantime.
            await lockKeysAfterDisconnecting()
        }
    }
    private func lockKeysAfterDisconnecting() async {
        let retained = identitiesInUse(includingDisconnected: true).union(otherWindowsKeys)
        await identities.clearSession(keeping: retained)
    }
    private func endBrowsing(_ id: UUID) {
        clearCredentials(id)
        indexUpdates.cancel(connection: id)
        routes.removeAll { $0.connectionID == id }
        parkedRoutes[id] = nil; hostOrder.removeAll { $0 == id }
        if foregroundConnectionID == id { foregroundConnectionID = nil; cancelPrefetch() }
        if pinConnectionID == id { cancelOfflinePin() }
        forgetListings(of: id)
        connectionStates[id] = nil; mediaSecurityFailures[id] = nil
        declinedConfirmations.remove(id)
        files.stop(connection: id)
    }
    func cancelUnlock(_ identity: IdentityMetadata) async {
        guard !identitiesInUse(includingDisconnected: false).contains(identity.id),
              !otherWindowsKeys.contains(identity.id) else { return }
        await identities.lockIdentity(identity.id)
    }
    private static func retainedKeys(metadataStore: MetadataStore, identities: IdentityStore,
                                     excluding excluded: AppModel? = nil) -> Set<UUID> {
        windows.allObjects.reduce(into: Set<UUID>()) { keys, window in
            guard window !== excluded, window.metadataStore === metadataStore,
                  window.identities === identities, window.isForeground, !window.isDisconnecting else { return }
            keys.formUnion(window.identitiesInUse(includingDisconnected: false))
            if case .unlock(let identity) = window.sheet { keys.insert(identity.id) }
        }
    }
    private var otherForegroundWindows: [AppModel] {
        Self.windows.allObjects.filter {
            $0 !== self && $0.metadataStore === metadataStore && $0.identities === identities && $0.isForeground && !$0.isDisconnecting
        }
    }
    private var otherWindowsKeys: Set<UUID> {
        Self.retainedKeys(metadataStore: metadataStore, identities: identities, excluding: self)
    }
    private func lockKeysAfterClose() async {
        let retained = otherWindowsKeys
        if retained.isEmpty { await identities.clearSession() }
        else { await identities.clearSession(keeping: retained) }
    }
    private func identitiesInUse(includingDisconnected: Bool) -> Set<UUID> {
        var inUse = Set(metadata.connections.filter {
            connectionStates[$0.id] != nil && (includingDisconnected || connectionStates[$0.id] != Self.disconnectedState)
        }.flatMap(\.identityIDs))
        for item in downloads?.items ?? [] where item.state == .queued || item.state == .downloading { inUse.formUnion(item.profile.identityIDs) }
        for item in transfers?.items ?? [] where item.isPending { inUse.formUnion(item.profiles.flatMap(\.identityIDs)) }
        // Last-scene departure immediately interrupts the row, but a Files
        // provider can hold its slot open. A disconnect hold also covers the
        // interval before its stop reaches the manager.
        if let active = folderTransfers?.activeItem, active.state == .preparing || active.state == .running,
           let activeFolder, !Self.windows.allObjects.contains(where: { window in
            window.metadataStore === metadataStore && window.transferHolds.values.contains { $0.stoppingFolder == activeFolder }
        }) { inUse.formUnion(active.profile.identityIDs) }
        return inUse
    }
    private func closeHostSession(_ id: UUID) async {
        await (service as? any HostSessionClosing)?.closeSession(of: id)
    }
    /// The split view responds to explicit destinations picked outside its own columns.
    private(set) var workspaceSelection = 0
    /// Quick Open names an exact destination, even if the server was parked
    /// elsewhere. Keep the current folder on Back when drilling into a folder.
    func quickOpen(_ route: Route) {
        workspaceSelection &+= 1
        if routes.last?.connectionID == route.connectionID, case .folder(let id, let path) = route {
            showFolder(id, path: path)
        } else {
            openFromLibrary(route, restoreParked: false)
        }
    }

    /// Opens a library row in the workspace. Leaving one server for another keeps the first one's place, and
    /// its connection: choosing that server again returns to the folder and file it was showing. Choosing the
    /// server already on screen, or a favourite or recent file, goes where the row says.
    func openFromLibrary(_ route: Route, restoreParked: Bool = true) {
        let id = route.connectionID, current = routes.last?.connectionID
        if let current, current != id { parkedRoutes[current] = routes }
        if restoreParked, current != id, let parked = parkedRoutes[id], !parked.isEmpty, case .folder(_, let path) = route,
           profile(id)?.startingDirectory.utf8.elementsEqual(path.utf8) == true {
            routes = parked
        } else { routes = [route] }
        parkedRoutes[id] = nil
    }
    private func closeSession(keepingListings: Bool, keepingKeys: Bool) async {
        let previousPin = pinTask
        // A deletion still under way stops and says how far it got: closing its connection on purpose is
        // not a failure to report.
        files.stop()
        cancelPrefetch()
        cancelOfflinePin()
        indexUpdates.cancelAll()
        let previousExporter = exportService
        await previousExporter?.cancelAll()
        await resourceService?.cancelAll(); resourceService = nil
        await publicKeyInstaller.cancelAll()
        // Only the model knows which keys the other windows still need.
        if keepingKeys || !otherForegroundWindows.isEmpty, let closer = service as? any RemoteFileSessionClosing {
            await closer.closeSessionPreservingUnlockedIdentities()
        } else { await service.disconnect() }
        await previousPin?.value
        await RemoteImageDecoder.shared.clear()
        await SourceHighlighting.shared.clear()
        await previousExporter?.cancelAndDrain()
        exportService = nil
        if !keepingKeys { await lockKeysAfterClose() }
        connectionStates = [:]; hostOrder = []
        declinedConfirmations.removeAll()
        // Names already seen stay in memory for an instant return from the background, unless they
        // were read with a key that locks again now. All are checked with the server when next
        // shown; an explicit disconnect forgets them.
        if keepingListings {
            documents.removeAll(); documentOrder.removeAll()
            for profile in metadata.connections where profile.authMethod != .sshKey || profile.identityIDs.contains(where: { id in
                metadata.identities.contains { $0.id == id && $0.needsInteractiveUnlock }
            }) { forgetListings(of: profile.id) }
            for key in directories.keys { directories[key]?.storedAt = nil }
        } else { clearCaches() }
    }
    func background() async {
        isForeground = false
        // Offline navigation owns no connection or credentials. Keep its stack while the reader
        // releases protected local resources; transient trust/key/edit sheets still disappear.
        switch sheet {
        case .offlineFiles, .offlineDocument, .downloads, .transfers, .folderTransfers: break
        default: sheet = nil
        }
        // A deletion or a save that is nearly done finishes over the connection it is using.
        await files.settle()
        // Lock after in-flight file operations settle, and again when the transport drains.
        await lockKeysAfterClose()
        await disconnect(preservingDownloads: downloads?.isForeground == true || backgroundDownloads.canContinue,
                         preservingTransfers: transfers?.isForeground == true || backgroundTransfers.canContinue,
                         preservingFolders: true, keepingListings: true)
    }
    var revealRequest: (id: UUID, connection: UUID, path: RemotePathKey)?
    /// Consume the navigation request once, independently of whether the file still exists.
    /// Subsequent filter changes belong to the person browsing the folder.
    func takeRevealRequest(on connection: UUID, directory: String) -> RemotePathKey? {
        guard let request = revealRequest, request.connection == connection,
              directory.utf8.elementsEqual(RemotePath.parent(of: request.path.path).utf8) else { return nil }
        revealRequest = nil
        return request.path
    }
    func canReveal(_ profile: ConnectionProfile, entry: RemoteEntry) -> Bool {
        guard self.profile(profile.id) == profile, RemotePath.isAbsolute(entry.path), entry.path != "/",
              RemotePath.components(of: entry.path).allSatisfy({ RemotePath.isSingleName($0) }) else { return false }
        let parent = RemotePath.parent(of: entry.path)
        return [entry.navigationRoot, entry.canonicalRoot].compactMap { $0 }.allSatisfy {
            RemoteResourcePath.contains(parent, in: $0)
        }
    }
    func reveal(_ profile: ConnectionProfile, entry: RemoteEntry) {
        guard canReveal(profile, entry: entry) else { return }
        workspaceSelection &+= 1
        revealRequest = (UUID(), profile.id, RemotePathKey(entry.path))
        showFolder(profile.id, path: RemotePath.parent(of: entry.path))
    }
    /// Breadcrumb navigation: pop back to a folder already in the stack instead of pushing a
    /// duplicate. A route may hold a non-canonical request such as ".", so its cached listing's
    /// canonical path also counts as a match.
    func showFolder(_ id: UUID, path: String) {
        let existing = routes.lastIndex { route in
            guard case .folder(let routeID, let requested) = route, routeID == id else { return false }
            return requested.utf8.elementsEqual(path.utf8) || cachedListing(id, path: requested)?.path.utf8.elementsEqual(path.utf8) == true
        }
        if let existing { routes.removeSubrange((existing + 1)...) }
        else {
            // A split-view breadcrumb can be tapped while the reader is visible.
            // Retire that preview before adding a folder, just like a folder-row selection.
            openInWorkspace(.folder(id, path))
        }
    }
    /// The folder column stays mounted when a file opens, retaining search and scroll state.
    var workspaceFolder: Route? {
        guard let last = routes.last else { return nil }
        let id = last.connectionID
        if let folder = routes.last(where: { if case .folder(let value, _) = $0 { return value == id }; return false }) { return folder }
        // A recent file has no folder route yet. Show its containing directory alongside it.
        if case .file(_, let entry) = last { return .folder(id, RemotePath.parent(of: entry.path)) }
        return nil
    }
    var workspaceFile: Route? {
        if case .file = routes.last { return routes.last }
        return nil
    }
    func openInWorkspace(_ route: Route) {
        let currentFolder = workspaceFolder
        // A compact reader may have several linked-file routes when the window widens.
        removeTrailingPreviews()
        // A recent file projects its parent without a folder route. Seed it before drilling down.
        if let currentFolder, currentFolder.connectionID == route.connectionID, !routes.contains(currentFolder) {
            routes.append(currentFolder)
        }
        if routes.last != route { routes.append(route) }
    }
    private func removeTrailingPreviews() {
        while case .file = routes.last { routes.removeLast() }
    }
    var canGoBackInWorkspace: Bool {
        routes.filter { if case .folder = $0 { return true }; return false }.count > 1
    }
    func goBackInWorkspace() {
        removeTrailingPreviews()
        guard canGoBackInWorkspace else { return }
        routes.removeLast()
        removeTrailingPreviews()
    }
    func clearCaches() {
        clearListings()
        documents.removeAll(); documentOrder.removeAll()
    }
    private func clearListings() {
        directories.removeAll(); directoryOrder.removeAll()
        cancelPrefetch()
    }
    func quickOpenSources() -> QuickOpenSources {
        QuickOpenSources(locations: metadata.recents.map { ($0.connectionID, RemoteEntry(name: $0.name, path: $0.path, kind: .file)) }
            + metadata.favourites.map { ($0.connectionID, RemoteEntry(name: $0.name, path: $0.path, kind: .directory)) },
            folders: directoryOrder.reversed().compactMap { key in
                directories[key].map { (key.id, $0.listing) }
            }, pins: offlinePins)
    }
    private struct CacheKey: Hashable { let id: UUID; let path: RemotePathKey }
    private func key(_ id: UUID, _ path: String) -> CacheKey { CacheKey(id: id, path: RemotePathKey(path)) }
    func cachedListing(_ id: UUID, path: String) -> FolderListing? { directories[key(id, path)]?.listing }
    /// Whether a remembered listing is recent enough to show without asking the server again.
    func isListingFresh(_ id: UUID, path: String) -> Bool {
        guard let stored = directories[key(id, path)]?.storedAt else { return false }
        return ContinuousClock.now - stored < Self.listingFreshness
    }
    /// A listing younger than this was very likely prefetched moments ago.
    static let listingFreshness: Duration = .seconds(20)
    static let listingLimit = 48
    /// Bytes of names and paths remembered across folders. Rows alone don't bound memory: a server
    /// chooses how long each name is.
    static let listingByteLimit = 16 * 1_024 * 1_024
    func cache(_ value: FolderListing, id: UUID, requestedPath: String) {
        let k = key(id, requestedPath)
        directories[k] = (value, .now, value.rows.reduce(0) { $0 + $1.entry.nameBytes })
        directoryOrder.removeAll { $0 == k }; directoryOrder.append(k)
        // Bound the names kept in memory as well as the folders: a few huge listings can't pile up.
        // The newest always stays, since it is on screen or about to be.
        while directoryOrder.count > Self.listingLimit
                || (directoryOrder.count > 1 && (directories.values.reduce(0, { $0 + $1.listing.rows.count }) > 40_000
                                                  || directories.values.reduce(0, { $0 + $1.nameBytes }) > Self.listingByteLimit)) {
            directories.removeValue(forKey: directoryOrder.removeFirst())
        }
    }
    /// Lists the first few subfolders of a folder on screen, one at a time, so opening one shows its
    /// rows straight away. A newer folder replaces the waiting ones without cancelling the one in
    /// flight. It stops at the first failure and leaves anything already remembered to be checked
    /// when opened, so an unreadable or slow server sees almost nothing from this.
    func prefetchFolders(in listing: FolderListing, profile: ConnectionProfile) {
        guard isForeground, !isDisconnecting, foregroundConnectionID == profile.id, !PrefetchConditions.shared.discouraged else { return }
        folderPrefetchQueue = listing.defaultRows.lazy
            .compactMap { row -> String? in
                guard row.entry.link == nil, row.entry.kind == .directory else { return nil }
                return row.entry.path
            }
            .filter { self.cachedListing(profile.id, path: $0) == nil }
            .prefix(6)
            .map { (profile, $0) }
        guard folderPrefetch == nil, !folderPrefetchQueue.isEmpty else { return }
        let revision = sessionRevision, token = UUID()
        folderPrefetchToken = token
        folderPrefetch = Task { [weak self] in
            while let self, !Task.isCancelled, !self.folderPrefetchQueue.isEmpty,
                  self.sessionRevision == revision, self.isForeground, !self.isDisconnecting {
                let next = self.folderPrefetchQueue.removeFirst()
                guard next.profile.id == self.foregroundConnectionID, !PrefetchConditions.shared.discouraged else { break }
                guard self.cachedListing(next.profile.id, path: next.path) == nil else { continue }
                let generation = self.listingGeneration(next.profile.id)
                guard let found = try? await self.quietListing(next.profile, path: next.path), !Task.isCancelled, next.profile.id == self.foregroundConnectionID else {
                    self.folderPrefetchQueue.removeAll(); break
                }
                let prepared = await Task.detached(priority: .utility) { FolderListing(found) }.value
                guard !Task.isCancelled, self.sessionRevision == revision, self.isForeground, !self.isDisconnecting else { break }
                // Nothing was remembered when this was asked for, so anything there now came from opening
                // the folder, and is newer than this.
                guard self.listingGeneration(next.profile.id) == generation,
                      self.cachedListing(next.profile.id, path: next.path) == nil else { continue }
                self.cache(prepared, id: next.profile.id, requestedPath: next.path)
            }
            if self?.folderPrefetchToken == token { self?.folderPrefetch = nil; self?.folderPrefetchToken = nil }
        }
    }
    /// A listing that won't connect, cancel or queue behind foreground work when the transport can
    /// offer that. Nil means there's no session to ask over.
    func quietListing(_ profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot? {
        if let background = searchService as? BackgroundFolderListing {
            return try await background.listDirectoryInBackground(profile: profile, path: path)
        }
        return try await service.listDirectory(profile: profile, path: path)
    }
    /// Whether the transport keeps a session for each server. One that keeps a single session, as Demo's and
    /// an injected one may, closes the first server's when a second opens.
    private var keepsSessionPerServer: Bool { searchService is any HostSessionClosing }
    /// Which connection the screen is using. Work prepared ahead for another one stops here.
    func noteForegroundConnection(_ id: UUID) {
        hostOrder.removeAll { $0 == id }; hostOrder.append(id)
        guard foregroundConnectionID != id else { return }
        foregroundConnectionID = id
        folderPrefetchQueue.removeAll()
        guard keepsSessionPerServer else {
            // Opening this server ended any other's session, so Home must not still show it connected.
            connectionStates = connectionStates.filter { $0.key == id }; hostOrder = [id]
            declinedConfirmations.formIntersection([id])
            return
        }
        // Every server keeps its own session, so the others stay connected. Past the limit, the one used
        // longest ago closes; it connects again when it is next opened.
        while hostOrder.count > Self.liveHostLimit, let oldest = hostOrder.first(where: { $0 != pinConnectionID }), oldest != id {
            hostOrder.removeAll { $0 == oldest }
            connectionStates[oldest] = nil
            declinedConfirmations.remove(oldest)
            forgetListings(of: oldest)
            Task { await closeHostSession(oldest) }
        }
    }
    /// Servers this window keeps connected at once.
    static let liveHostLimit = 6
    /// Servers used in this session, the most recent last.
    @ObservationIgnored private var hostOrder: [UUID] = []
    /// Where each server other than the one on screen was left. See `openFromLibrary`.
    @ObservationIgnored private var parkedRoutes: [UUID: [Route]] = [:]
    /// The server an offline save is reading from, which must stay connected until it ends.
    @ObservationIgnored private var pinConnectionID: UUID?
    private func cancelPrefetch() {
        folderPrefetchQueue.removeAll()
        folderPrefetch?.cancel(); folderPrefetch = nil; folderPrefetchToken = nil
    }
    /// A key or host that fails verification takes what was read through it out of memory, so
    /// reopening a folder or file can't show it without getting past that check.
    private func forgetListings(of id: UUID) {
        for key in directoryOrder where key.id == id { directories.removeValue(forKey: key) }
        directoryOrder.removeAll { $0.id == id }
        for key in documentOrder where key.id == id { documents.removeValue(forKey: key) }
        documentOrder.removeAll { $0.id == id }
        folderPrefetchQueue.removeAll { $0.profile.id == id }
        forgottenListings[id, default: 0] += 1
    }
    func cachedDocument(_ id: UUID, path: String) -> Data? { documents[key(id, path)]?.bytes }
    /// The remote version the cached bytes were read at, when the transport reports one.
    func cachedDocumentVersion(_ id: UUID, path: String) -> RemoteFileVersion? { documents[key(id, path)]?.version }
    func cache(_ value: Data, version: RemoteFileVersion? = nil, id: UUID, path: String) {
        let k = key(id, path)
        documents[k] = (value, version); documentOrder.removeAll { $0 == k }; documentOrder.append(k)
        while documentOrder.count > 4 || documents.values.reduce(0, { $0 + $1.bytes.count }) > 6 * 1024 * 1024 {
            documents.removeValue(forKey: documentOrder.removeFirst())
        }
    }
    /// Keeps a document's bytes only if reopening them can't bring back a key its preview hides.
    /// The reader then reads such a file again, and an older copy of it doesn't linger.
    func cache(_ value: Data, decodedAs preview: DocumentPreview, version: RemoteFileVersion? = nil, id: UUID, path: String) {
        if preview.allowsKeepingOriginalBytes {
            cache(value, version: version, id: id, path: path)
        } else {
            let k = key(id, path)
            documents.removeValue(forKey: k); documentOrder.removeAll { $0 == k }
        }
    }
    /// The switch under way. Requests run one at a time, so a second request made while the first
    /// is disconnecting can't save the Demo library as the one to restore.
    @ObservationIgnored private var demoSwitch: Task<Void, Never>?
    func setDemo(_ enabled: Bool) async {
        while let pending = demoSwitch { await pending.value }
        guard enabled != demo else { return }
        // Cleared by the switch itself, before any waiting request resumes: one that found it still
        // set would await the finished task again without suspending, and never let this one finish.
        let work = Task { await switchDemo(to: enabled); demoSwitch = nil }
        demoSwitch = work
        await work.value
    }
    private func switchDemo(to enabled: Bool) async {
        // Other windows' downloads go on. This window's place among the queue's windows goes when `loadDownloads`
        // replaces its registration; if no window is then left in the foreground, the queue is interrupted as when
        // the last window closes.
        folderUploadReview = nil
        folderSessionRevision &+= 1
        if enabled { await folderSession?.leave()?.value }
        await disconnect(preservingDownloads: true, keepingKeys: true); routes = []; parkedRoutes = [:]
        if enabled {
            realMetadata = metadata
            metadata = AppMetadata()
            let profile = ConnectionProfile(id: UUID(uuidString: "A0000000-0000-0000-0000-000000000001")!, name: "Studio Server · Demo", host: "demo.invalid", username: "demo", identityID: UUID(uuidString: "A0000000-0000-0000-0000-000000000002")!, startingDirectory: "/Projects")
            metadata.connections = [profile]
            metadata.favourites = [.init(connectionID: profile.id, path: "/Projects", name: "Projects"), .init(connectionID: profile.id, path: "/Projects/Reports", name: "Reports")]
            service = CoalescingFileService(base: DemoRemoteFileService())
        } else {
            metadata = realMetadata
            service = connectionService
        }
        demo = enabled
        if !enabled { folderSession?.setForeground(isForeground) }
        await loadOfflineLibrary()
        loadDownloads()
    }
}

#endif
