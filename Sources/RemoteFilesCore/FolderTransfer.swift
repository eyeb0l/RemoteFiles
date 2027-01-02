import Foundation

/// The small saved record displayed in Activity. Membership and recovery live in the
/// job's private ledger. A directory with thousands of children is still one row.
public struct FolderTransfer: Identifiable, Codable, Equatable, Sendable {
    public enum Direction: String, Codable, Sendable { case upload, download }
    public enum State: String, Codable, Sendable {
        case preparing, running, paused, cancelled, interrupted, failed, completed
    }

    public let id: UUID
    public let profile: ConnectionProfile
    public let name: String
    public let remotePath: String
    public let direction: Direction
    public let trusted: ServerHostKeys?

    public internal(set) var state: State
    public internal(set) var files: Int
    public internal(set) var completedFiles: Int
    public internal(set) var skipped: Int
    public internal(set) var failed: Int
    public internal(set) var bytes: UInt64
    public internal(set) var totalBytes: UInt64
    public internal(set) var discoveryComplete: Bool
    public internal(set) var message: String?
    // Missing on jobs created before publication recovery was available.
    var unacknowledged: Int?
    var matching: Int?
    /// A recovered upload can never fall back to a potentially replacing
    /// RENAME, including after a second interruption. This is a restriction,
    /// never permission to accept any remote object.
    var requiresExclusivePublication: Bool?
    public var awaitingConfirmation: Int { unacknowledged ?? 0 }
    public var acceptedMatches: Int { matching ?? 0 }
    // An unprepared upload still needs the security scope of a Files selection.
    // A prepared job is resumable solely from its private copy and ledger.
    var prepared: Bool
    var reservation: UInt64 = 0
    // Saved independently of the member database. An older or damaged upload without this
    // evidence can still be displayed and removed, but cannot authorise another remote write.
    var uploadCapture: FolderUploadCapture?
    /// Written before local deletion starts. A missing key is an older record.
    /// An unprepared row alone cannot distinguish removal from failed capture.
    var retiring: Bool?
    public var isRetiring: Bool { retiring == true }
    public var removalGuidance: String? {
        if isRetiring {
            return state == .failed ? "Remove this transfer again to finish deleting its local files." : nil
        }
        guard direction == .upload, !prepared, state != .preparing, reservation > 0 else { return nil }
        return "Remove this transfer to release its private storage, then choose the folder again."
    }
    /// Both the pre-drain snapshot and the worker's final result can own a
    /// reservation. Only the worker knows whether cleanup actually succeeded.
    mutating func recordStop(_ stopped: State, reason: String?) {
        state = stopped
        message = removalGuidance ?? reason
    }
    /// True once a file or listing has timed out. The window may have been too wide for the
    /// server, so every later attempt keeps to the ordinary one.
    var timedOut: Bool?
    /// Once true the only remaining remote actions are retiring ownership
    /// markers. A retry must never start new files after this point.
    var sealing = false
    /// Saved only after a finished upload's staged files have gone. A missing key means that
    /// they may still be here. The ledger and `reservation` stay as they were.
    var releasedCopy: Bool?
    public var holdsLocalCopy: Bool { releasedCopy != true }
    /// What this row can still occupy of the shared storage limit.
    var heldBytes: UInt64 { holdsLocalCopy ? reservation : 0 }
    /// Once such a row is saved, nothing reads the staged files again. Skipped items were never among them.
    var releasesCopy: Bool {
        direction == .upload && state == .completed && prepared && sealing && discoveryComplete &&
            completedFiles == files && failed == 0 && awaitingConfirmation == 0
    }
    static let releaseFailure = "Every file was uploaded, but the copy on this device couldn’t be removed. RemoteFiles will try again. You can also choose Remove."
    /// A finished upload's copy can go while a question about the row is open. That changes nothing it asked.
    public func hasSameResult(as other: FolderTransfer) -> Bool {
        guard releasesCopy, other.releasesCopy else { return self == other }
        var current = other
        current.releasedCopy = releasedCopy
        current.message = message
        return self == current
    }
    public var canRetry: Bool {
        !isRetiring && prepared && [.paused, .cancelled, .interrupted, .failed].contains(state)
    }

    /// Preparation writes the ledger in batches, and removal deletes it.
    public var hasResults: Bool { prepared && !isRetiring }
    /// Nothing else can be sent while a file is unconfirmed.
    public var canRetryFailed: Bool { canRetry && failed > 0 && awaitingConfirmation == 0 }

    /// This row with the totals that its ledger holds.
    func counting(_ totals: FolderLedger.Totals, stagedSkips: Int) throws -> FolderTransfer {
        var job = self
        job.files = totals.files
        job.completedFiles = totals.completedFiles
        job.unacknowledged = totals.publishing == 0 ? nil : totals.publishing
        job.matching = totals.confirmed == 0 ? nil : totals.confirmed
        job.bytes = totals.completedBytes
        job.totalBytes = totals.listedBytes
        job.failed = totals.failed
        job.skipped = totals.skipped + stagedSkips
        job.discoveryComplete = direction == .upload || (totals.directories > 0 && totals.completedDirectories == totals.directories)
        try job.validate()
        return job
    }

    init(id: UUID = UUID(), profile: ConnectionProfile, name: String, remotePath: String, direction: Direction,
         state: State = .preparing, files: Int = 0, completedFiles: Int = 0, skipped: Int = 0, failed: Int = 0,
         bytes: UInt64 = 0, totalBytes: UInt64 = 0, discoveryComplete: Bool = false, message: String? = nil,
         prepared: Bool = false, trusted: ServerHostKeys? = nil) {
        self.id = id
        self.profile = profile
        self.name = name
        self.remotePath = remotePath
        self.direction = direction
        self.state = state
        self.files = files
        self.completedFiles = completedFiles
        self.skipped = skipped
        self.failed = failed
        self.bytes = bytes
        self.totalBytes = totalBytes
        self.discoveryComplete = discoveryComplete
        self.message = message
        self.prepared = prepared
        self.trusted = trusted
    }

    func matches(_ other: ConnectionProfile, trusted keys: ServerHostKeys) -> Bool {
        profile == other && trusted == keys &&
        profile.host.utf8.elementsEqual(other.host.utf8) &&
        profile.name.utf8.elementsEqual(other.name.utf8) &&
        profile.username.utf8.elementsEqual(other.username.utf8) &&
        profile.startingDirectory.utf8.elementsEqual(other.startingDirectory.utf8) &&
        (profile.jumpHost?.host ?? "").utf8.elementsEqual((other.jumpHost?.host ?? "").utf8) &&
        (profile.jumpHost?.username ?? "").utf8.elementsEqual((other.jumpHost?.username ?? "").utf8)
    }

    func validate() throws {
        guard profile.hasValidSSHEndpoints, let trusted,
              (trusted.jumpHost == nil) == (profile.jumpHost == nil),
              OfflineFolderPin.validPath(remotePath), remotePath.utf8.count <= 4096,
              RemotePath.name(of: remotePath).utf8.elementsEqual(name.utf8),
              RemotePath.isSafeLocalFilename(name), name.utf8.count <= 255,
              !name.unicodeScalars.contains(where: { (0x80...0x9F).contains($0.value) }),
              direction == .download || UploadRequest.isValidName(name),
              (0...100_000).contains(files), (0...files).contains(completedFiles),
              (0...min(160, files - completedFiles)).contains(awaitingConfirmation),
              (0...completedFiles).contains(acceptedMatches),
              direction == .upload || (awaitingConfirmation == 0 && acceptedMatches == 0 && requiresExclusivePublication == nil),
              (0...100_000 - files).contains(skipped), (0...100_001).contains(failed),
              bytes <= totalBytes, totalBytes <= UInt64(DownloadManager.maximumStoredBytes),
              reservation <= UInt64(DownloadManager.maximumStoredBytes), bytes <= reservation,
              !isRetiring || (!prepared && (state == .cancelled || state == .failed)),
              !sealing || (prepared && direction == .upload && discoveryComplete &&
                           failed == 0 && completedFiles == files && bytes == totalBytes),
              releasedCopy == nil || releasesCopy || (isRetiring && direction == .upload),
              state != .running || prepared,
              state != .completed || (prepared && discoveryComplete && failed == 0 && completedFiles == files && bytes == totalBytes)
        else { throw FolderTransferFailure.invalid }
    }
}

/// An in-memory, one-use review of an interrupted upload. Equal content does
/// not prove who published an object, so only an explicit decision can accept
/// it. Neither the decision nor the permission to clean up a part is persisted.
public struct FolderUploadReview: Identifiable, Sendable {
    public struct Entry: Identifiable, Sendable {
        public let id: UUID
        public let path: String
        public let size: UInt64
        public let canAcceptFinal: Bool
        let modifiedAt: Date?

        init(id: UUID, path: String, size: UInt64, modifiedAt: Date? = nil, canAcceptFinal: Bool = true) {
            self.id = id
            self.path = path
            self.size = size
            self.canAcceptFinal = canAcceptFinal
            self.modifiedAt = modifiedAt
        }

        public var temporaryPath: String {
            let parent = RemotePath.components(of: path).dropLast().joined(separator: "/")
            return (parent.isEmpty ? "" : parent + "/") + UploadRequest.partialName(for: id)
        }

        func matches(_ member: FolderMember) -> Bool {
            member.kind == .file && member.state == (canAcceptFinal ? .publishing : .writing) && member.id == id &&
                member.path.utf8.elementsEqual(path.utf8) && member.size == size &&
                member.modifiedAt == modifiedAt && member.versionSize == size && member.versionDate == modifiedAt
        }
    }

    public let id: UUID
    public let jobID: UUID
    public let entries: [Entry]
    /// A private write can only require a comparison of the temporary name.
    /// Publication can require reads of both the final and the temporary name.
    /// Each comparison probes one byte past the expected end, even for
    /// empty files. A concurrent append can make that probe return data.
    /// The job budget bounds sizes and the ledger bounds the name count.
    public var maximumReadBytes: UInt64 {
        entries.reduce(0) { $0 + ($1.size + 1) * ($1.canAcceptFinal ? 2 : 1) }
    }

    init(id: UUID = UUID(), jobID: UUID, entries: [Entry]) {
        self.id = id
        self.jobID = jobID
        self.entries = entries
    }
}

enum FolderTransferFailure: LocalizedError {
    case busy, full, space, invalid, changed, unavailable, interrupted, conflict, incomplete, publication, exclusivePublication, save(String)
    var errorDescription: String? {
        switch self {
        case .busy: return "Wait for the current folder transfer to stop."
        case .full: return "Remove a folder transfer before starting another."
        case .space: return "There isn’t enough available storage for this folder."
        case .invalid: return "This folder transfer contains an invalid name, path or saved record."
        case .changed: return "The connection or its trusted host keys changed. Start a new folder transfer."
        case .unavailable: return "Open RemoteFiles to continue the folder transfer."
        case .interrupted: return "The transfer was interrupted. Open the connection and retry."
        case .conflict: return "Another item uses this name, or an interrupted creation could not be confirmed. Choose a new folder."
        case .incomplete: return "Some items could not be transferred. Retry to continue."
        case .publication: return "The server may already have saved some files. Review them before continuing."
        case .exclusivePublication: return "The server couldn’t safely give this recovered file its name without replacing another item. Choose a new folder."
        case .save(let reason): return "Couldn’t save the folder transfer. " + reason
        }
    }
}
