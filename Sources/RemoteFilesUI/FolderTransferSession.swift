#if os(iOS)
import Foundation
import Observation
import RemoteFilesCore

/// The shared list has one active worker, including while a stop is draining. A window
/// supplies its own connection only when it starts work. Tests can supply neither SSH
/// nor credentials and still exercise the same scene and admission paths.
@MainActor protocol FolderTransferQueue: AnyObject {
    var items: [FolderTransfer] { get }
    var activeID: UUID? { get }
    var persistenceError: String? { get }
    var isForeground: Bool { get }
    func setForeground(_ foreground: Bool, sceneID: UUID)
    func removeScene(_ sceneID: UUID)
    func finishLocalWork()
    func pause(_ id: UUID)
    func cancel(_ id: UUID)
    func interrupt(reason: String) async
    func remove(_ id: UUID) throws
    func remove(_ ids: Set<UUID>) throws
    func drainUploadInspection(for jobs: Set<UUID>) async
    func completedURL(_ id: UUID) throws -> URL
    func results(_ id: UUID, in group: FolderTransferResult.Group?, after: Int64) async throws -> FolderTransferResults
    func closeResults(_ id: UUID)
    func reviewUpload(_ id: UUID) async throws -> FolderUploadReview
    func discardUploadReview(_ jobID: UUID, reviewID: UUID?)
    func changes(on connection: UUID, in directory: String) -> Int
}

extension FolderTransferManager: FolderTransferQueue {}

extension FolderTransferQueue {
    var activeProfile: ConnectionProfile? { activeItem?.profile }
    var activeItem: FolderTransfer? {
        guard let activeID else { return nil }
        return items.first { $0.id == activeID }
    }
}

enum FolderTransferRequest {
    case download(RemoteEntry)
    case upload(source: URL, directory: String)
    case retry(UUID)
    case recover(FolderUploadReview)
}

/// The local read and the decision have distinct identities. A late read
/// cannot replace another window's review, even for the same folder.
struct FolderUploadReviewRequest {
    let id = UUID()
    let item: FolderTransfer
    let target: FolderTransferTarget
}

struct FolderUploadConfirmation: Identifiable {
    let request: FolderUploadReviewRequest
    let review: FolderUploadReview
    var id: UUID { review.id }
}

enum FolderUploadReviewState {
    case reading(FolderUploadReviewRequest, issuedID: UUID? = nil)
    case ready(FolderUploadConfirmation)
    case submitting(FolderUploadConfirmation)

    var request: FolderUploadReviewRequest {
        switch self {
        case .reading(let request, _): request
        case .ready(let value), .submitting(let value): value.request
        }
    }
    var issuedID: UUID? {
        if case .reading(_, let id) = self { return id }
        return confirmation?.id
    }
    var confirmation: FolderUploadConfirmation? {
        switch self {
        case .reading: nil
        case .ready(let value), .submitting(let value): value
        }
    }
}

/// Captured before showing a picker or confirmation. A later session must never
/// receive an earlier session's selection, even on a connection with the same ID.
struct FolderTransferTarget: Sendable {
    let profile: ConnectionProfile
    let identities: [IdentityMetadata]
    let session: Int
    let revision: Int

    func hasOriginalKeys(in library: AppMetadata, allowingMissing: Bool = false) -> Bool {
        profile.identityIDs.allSatisfy { id in
            let current = library.identities.first { $0.id == id }
            guard let key = identities.first(where: { $0.id == id }) else { return allowingMissing && current == nil }
            guard let current else { return false }
            return key == current && key.keychainReference.utf8.elementsEqual(current.keychainReference.utf8)
        }
    }

    static func matches(_ profile: ConnectionProfile, _ saved: ConnectionProfile?) -> Bool {
        guard let saved, saved == profile else { return false }
        // String equality treats different UTF-8 spellings of a login or root as equal.
        return saved.name.utf8.elementsEqual(profile.name.utf8)
            && saved.host.utf8.elementsEqual(profile.host.utf8)
            && saved.username.utf8.elementsEqual(profile.username.utf8)
            && saved.startingDirectory.utf8.elementsEqual(profile.startingDirectory.utf8)
            && (saved.jumpHost?.host ?? "").utf8.elementsEqual((profile.jumpHost?.host ?? "").utf8)
            && (saved.jumpHost?.username ?? "").utf8.elementsEqual((profile.jumpHost?.username ?? "").utf8)
    }
}

extension FolderTransfer {
    /// Synthesised equality includes progress, trust and capture evidence, but
    /// Swift strings can compare equal while naming different server files.
    func matchesRecord(_ other: FolderTransfer) -> Bool {
        hasSameResult(as: other) && remotePath.utf8.elementsEqual(other.remotePath.utf8)
            && name.utf8.elementsEqual(other.name.utf8) && FolderTransferTarget.matches(profile, other.profile)
    }

    /// The same job over the same trusted route, however far it has got.
    func namesSameWork(as other: FolderTransfer) -> Bool {
        id == other.id && direction == other.direction && trusted == other.trusted
            && remotePath.utf8.elementsEqual(other.remotePath.utf8) && name.utf8.elementsEqual(other.name.utf8)
            && FolderTransferTarget.matches(profile, other.profile)
    }
}

@MainActor @Observable final class FolderTransferSession {
    let queue: any FolderTransferQueue
    fileprivate let submit: (FolderTransferRequest, ConnectionProfile, ServerHostKeys) throws -> Void
    private let sceneID = UUID()
    @ObservationIgnored private var registered = false
    @ObservationIgnored private var pendingStop: Task<Void, Never>?

    /// The session outlives its window until leave() runs. Revoke the manager's
    /// permission synchronously, including when a sibling stays in the foreground.
    /// A late dismissal must never revoke another review of the same job.
    fileprivate var uploadReview: FolderUploadReviewState? {
        didSet {
            guard let previous = oldValue, previous.request.id != uploadReview?.request.id else { return }
            queue.discardUploadReview(previous.request.item.id, reviewID: previous.issuedID)
        }
    }

    init(queue: any FolderTransferQueue, submit: @escaping (FolderTransferRequest, ConnectionProfile, ServerHostKeys) throws -> Void) {
        self.queue = queue
        self.submit = submit
    }

    convenience init(directory: URL, identities: IdentityStore, trust: HostTrustStore, metadata: MetadataStore,
                     credentials: SSHSessionCredentials) throws {
        let manager = try FolderTransferManager.shared(directory: directory.appendingPathComponent("DirectoryTransfers-v1", isDirectory: true))
        self.init(queue: manager) { request, profile, keys in
            // Share only this window’s sign-in provider. Each run gets its own SSH session and pins.
            let service = MultiHostFileService(identityStore: identities, trustStore: trust, metadataStore: metadata, credentials: credentials)
            switch request {
            case .download(let entry):
                _ = try manager.download(profile: profile, entry: entry, trusted: keys, service: service)
            case .upload(let source, let directory):
                _ = try manager.upload(source: source, name: source.lastPathComponent, profile: profile, directory: directory,
                                       trusted: keys, service: service)
            case .retry(let id):
                try manager.retry(id, profile: profile, trusted: keys, service: service)
            case .recover(let review):
                try manager.recover(review, profile: profile, trusted: keys, service: service)
            }
        }
    }

    func setForeground(_ foreground: Bool) {
        if !foreground { uploadReview = nil }
        registered = true
        queue.setForeground(foreground, sceneID: sceneID)
    }

    /// The scene relay records the departure synchronously, then waits its turn
    /// to close the session. A window arriving in between must not erase the stop.
    func foregroundChanged(_ foreground: Bool) {
        if !foreground { uploadReview = nil }
        guard registered else { return }
        queue.setForeground(foreground, sceneID: sceneID)
        if !foreground, !queue.isForeground { _ = requestStop(reason: Self.backgroundMessage) }
    }

    func leave() -> Task<Void, Never>? {
        uploadReview = nil
        guard registered else { return pendingStop }
        registered = false
        queue.removeScene(sceneID)
        return queue.isForeground ? pendingStop : requestStop(reason: Self.backgroundMessage)
    }

    /// The manager retains its slot while it drains. A Files provider can be
    /// blocked in a coordinated read, so key locking and browsing must go on.
    func requestStop(reason: String) -> Task<Void, Never>? {
        guard let id = queue.activeID else { return nil }
        let previous = pendingStop
        let stop = Task { [queue] in
            await previous?.value
            if queue.activeID == id { await queue.interrupt(reason: reason) }
        }
        pendingStop = stop
        return stop
    }
    private static let backgroundMessage = "Folder transfers need an open window in the foreground. Reconnect and retry to continue."
}

extension AppModel {
    var folderUploadReview: FolderUploadReviewState? {
        get { folderSession?.uploadReview }
        set { folderSession?.uploadReview = newValue }
    }
    var folderTransfers: (any FolderTransferQueue)? { demo ? nil : folderSession?.queue }
    var supportsFolderTransfers: Bool { !demo && (folderSession != nil || folderTransferError != nil) }

    func folderTransferTarget(_ profile: ConnectionProfile) -> FolderTransferTarget {
        let ids = profile.identityIDs
        return FolderTransferTarget(profile: profile, identities: metadata.identities.filter { ids.contains($0.id) },
                                    session: sessionRevision, revision: folderTransferRevision(for: profile.id))
    }

    func folderTransferProblem(for profile: ConnectionProfile) -> String? {
        guard FolderTransferTarget.matches(profile, self.profile(profile.id)) else {
            return "This connection was changed or removed. Start a new folder transfer from the current connection."
        }
        guard let queue = folderTransfers else {
            return folderTransferError ?? "Folder transfers are unavailable in this window."
        }
        if foldersAwaitingListing.contains(profile.id) {
            return "The server or jump host trust was reset. Reopen the connection and refresh the folder before transferring it."
        }
        // Checked first: the connection may be open again while a stopped folder still drains.
        guard queue.activeID == nil else {
            return "Another folder transfer is still running or stopping. Open Folder Transfers to check its progress."
        }
        guard canStartFolderTransfer(on: profile), queue.isForeground, connectionStates[profile.id] == "Connected" else {
            return "Open this connection and finish any host key or unlock checks. Then try again."
        }
        return nil
    }

    /// Recheck both the saved library and this window after crossing the actor
    /// boundary. The window can have an optimistic edit or be behind another save.
    private func checkedFolderKeys(for target: FolderTransferTarget) async throws -> ServerHostKeys {
        try Task.checkCancellation()
        let profile = target.profile
        let saved = await metadataStore.snapshot()
        let trusted = await trust.trustedKeys(for: profile)
        guard !Task.isCancelled, isForeground, !demo else { throw CancellationError() }
        guard sessionRevision == target.session, folderTransferRevision(for: profile.id) == target.revision,
              FolderTransferTarget.matches(profile, saved.connections.first { $0.id == profile.id }),
              target.hasOriginalKeys(in: metadata), target.hasOriginalKeys(in: saved) else {
            throw RemoteFileError.unavailable("The connection changed. Open it again and repeat the folder transfer.")
        }
        if let problem = folderTransferProblem(for: profile) { throw RemoteFileError.unavailable(problem) }
        guard let trusted else {
            throw RemoteFileError.unavailable("Open this connection to verify the host keys before transferring a folder.")
        }
        return trusted
    }

    func startFolderTransfer(_ request: FolderTransferRequest, to target: FolderTransferTarget) async {
        guard isForeground, !demo, let folderSession else {
            if !demo, isForeground { errorMessage = folderTransferError }
            return
        }
        let profile = target.profile
        let trusted: ServerHostKeys
        do { trusted = try await checkedFolderKeys(for: target) }
        catch is CancellationError { return }
        catch { errorMessage = Self.transferMessage(for: error); return }
        let checked: FolderTransferRequest
        switch request {
        case .download(let entry):
            guard entry.isTransferFolder else {
                errorMessage = "Choose a folder directly. Folder transfers skip symbolic links."
                return
            }
            checked = .download(entry.selectedForTransfer)
        case .upload(let source, let directory):
            guard source.isFileURL, UploadRequest.isValidName(source.lastPathComponent),
                  !RemotePath.hasBackslash(source.lastPathComponent), RemotePath.isAbsolute(directory) else {
                errorMessage = "Choose a folder with a valid name in Files and try again."
                return
            }
            checked = request
        case .retry(let id):
            guard let item = folderSession.queue.items.first(where: { $0.id == id }), item.canRetry,
                  FolderTransferTarget.matches(item.profile, profile) else {
                errorMessage = "This folder transfer can’t be retried. Choose the folder again."
                return
            }
            guard item.trusted == trusted else {
                errorMessage = "The server or jump host key no longer matches this transfer. Verify the connection and start a new folder transfer."
                return
            }
            checked = request
        case .recover:
            // Only confirmFolderUpload can consume this window's live review.
            errorMessage = "Review and confirm these files before continuing."
            return
        }
        do {
            discardFolderUploadReviews()
            try folderSession.submit(checked, profile, trusted)
            if case .retry(let id) = checked { markFolderResultsUnseen([id]) }
        }
        catch { errorMessage = Self.transferMessage(for: error) }
    }

    func canReviewFolderUpload(_ item: FolderTransfer) -> Bool {
        guard item.direction == .upload, item.canRetry, item.discoveryComplete, item.awaitingConfirmation > 0, item.trusted != nil,
              folderTransferProblem(for: item.profile) == nil,
              let current = folderTransfers?.items.first(where: { $0.id == item.id }), current.matchesRecord(item) else { return false }
        return true
    }

    private func checkUploadReview(_ request: FolderUploadReviewRequest) async throws -> ServerHostKeys {
        let keys = try await checkedFolderKeys(for: request.target)
        guard folderUploadReview?.request.id == request.id else { throw CancellationError() }
        guard canReviewFolderUpload(request.item) else {
            throw RemoteFileError.unavailable("The transfer changed. Review its files again before continuing.")
        }
        guard request.item.trusted == keys else {
            throw RemoteFileError.unavailable("The server or jump host key no longer matches this upload. Verify the connection and start a new folder transfer.")
        }
        return keys
    }

    /// Only the row's Review button asks the local journal for names. The
    /// selection and the connection must still agree when the read returns.
    func reviewFolderUpload(_ item: FolderTransfer) async {
        guard !Task.isCancelled, folderUploadReview == nil, canReviewFolderUpload(item), let queue = folderTransfers else { return }
        let request = FolderUploadReviewRequest(item: item, target: folderTransferTarget(item.profile))
        discardFolderUploadReviews()
        folderUploadReview = .reading(request)
        do {
            _ = try await checkUploadReview(request)
            let review = try await queue.reviewUpload(item.id)
            guard folderUploadReview?.request.id == request.id else {
                queue.discardUploadReview(item.id, reviewID: review.id)
                return
            }
            // A review has been issued, but it must stay off screen until the
            // connection has been checked again after the local inspection.
            folderUploadReview = .reading(request, issuedID: review.id)
            _ = try await checkUploadReview(request)
            guard review.jobID == item.id, review.entries.count == item.awaitingConfirmation,
                  Set(review.entries.map(\.id)).count == review.entries.count else {
                throw RemoteFileError.unavailable("The list of unconfirmed files changed. Review the upload again.")
            }
            folderUploadReview = .ready(.init(request: request, review: review))
        } catch { endUploadReview(request, error: error) }
    }

    func cancelFolderUploadReview(_ id: UUID) {
        if folderUploadReview?.request.id == id { folderUploadReview = nil }
    }

    /// Consume the choice before the first await. Neither a second tap nor a
    /// dismissed sheet can authorise a subsequent attempt.
    func confirmFolderUpload(_ id: UUID, acceptingMatches: Bool) async {
        guard acceptingMatches, case .ready(let value) = folderUploadReview,
              value.id == id, let folderSession else { return }
        folderUploadReview = .submitting(value)
        do {
            let keys = try await checkUploadReview(value.request)
            guard case .submitting(let current) = folderUploadReview, current.id == id else { return }
            try Task.checkCancellation()
            try folderSession.submit(.recover(value.review), value.request.item.profile, keys)
            discardFolderUploadReviews()
            markFolderResultsUnseen([value.review.jobID])
        } catch { endUploadReview(value.request, error: error) }
    }

    private func endUploadReview(_ request: FolderUploadReviewRequest, error: Error) {
        guard folderUploadReview?.request.id == request.id else { return }
        folderUploadReview = nil
        if !(error is CancellationError), isForeground, !demo { errorMessage = Self.transferMessage(for: error) }
    }

    func folders(from profile: ConnectionProfile) -> [FolderTransfer] {
        folderTransfers?.items.filter { ConnectionRemoval.includesTransfer($0.profile, for: profile) } ?? []
    }

    func folderDownloads(from profile: ConnectionProfile) -> [FolderTransfer] {
        folders(from: profile).filter { $0.direction == .download }
    }
}

extension RemoteEntry {
    /// A resolved link can be browsed, but it is not the selected directory.
    var isTransferFolder: Bool { kind == .directory && link == nil && exportFilename == nil }
}
#endif
