import Foundation

// MARK: - Deleting

/// How far a deletion has got. Reported a few times a second, and once at the end.
public struct RemoteDeleteProgress: Equatable, Sendable {
    /// Files, links and folders removed so far.
    public var removed: Int
    /// Names the server refused to remove so far.
    public var failed: Int
    public init(removed: Int = 0, failed: Int = 0) { self.removed = removed; self.failed = failed }
}

/// One name to delete, and what it was when it was chosen. A deletion is agreed to for what the folder
/// showed: a name that holds something else by then is left alone, so that agreeing to delete a file
/// never empties a folder that has since taken its name.
public struct RemoteDeleteItem: Hashable, Sendable {
    public var path: String
    public var kind: RemoteEntry.Kind
    public init(path: String, kind: RemoteEntry.Kind) { self.path = path; self.kind = kind }
}

/// One name the server would not remove.
public struct RemoteDeleteFailure: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case permissionDenied
        /// The name no longer holds what was chosen: a file where a folder was, or a folder where a file was.
        case changed
        /// A folder that still holds something: one of its items could not be removed, or one was added meanwhile.
        case notEmpty
        /// The folder its name is in now leads somewhere else, so nothing under it was touched.
        case moved
        case other
    }
    public let path: String
    public let reason: Reason
    public init(path: String, reason: Reason) { self.path = path; self.reason = reason }
}

public struct RemoteDeleteOutcome: Equatable, Sendable {
    /// Failures kept to describe what went wrong. `failed` counts every one.
    public static let keptFailures = 20
    public var removed: Int
    public var failed: Int
    public var failures: [RemoteDeleteFailure]
    public init(removed: Int = 0, failed: Int = 0, failures: [RemoteDeleteFailure] = []) {
        self.removed = removed; self.failed = failed; self.failures = failures
    }
    public var isComplete: Bool { failed == 0 }
}

public typealias RemoteDeleteProgressHandler = @Sendable (RemoteDeleteProgress) -> Void

// MARK: - Moving and renaming

/// One file, link or folder to give a new place or name on the same server.
public struct RemoteMove: Hashable, Sendable {
    /// The item's path: its folder's canonical path and its name.
    public var source: String
    /// The canonical path of the folder to move it into. The item's own folder renames it in place.
    public var directory: String
    public var name: String
    public var conflict: UploadConflictPolicy
    public init(source: String, directory: String, name: String, conflict: UploadConflictPolicy = .fail) {
        self.source = source; self.directory = directory; self.name = name; self.conflict = conflict
    }
    public var destination: String { RemotePath.appending(name, to: directory) }

    /// Why this move can never be carried out, whatever the server holds; nil if it can be asked for.
    public var refusal: RemoteMoveError? {
        guard UploadRequest.isValidName(name) else { return .invalidName }
        guard RemotePath.isAbsolute(source), RemotePath.isAbsolute(directory), !source.utf8.contains(0), !directory.utf8.contains(0),
              RemotePath.isSingleName(RemotePath.name(of: source)), !RemotePath.components(of: source).isEmpty else { return .sourceMissing }
        // A folder can't be moved into itself or into anything it holds.
        let inside = RemotePath.childPrefix(of: source).utf8, target = RemotePath.childPrefix(of: directory).utf8
        if target.starts(with: inside) { return .intoItself }
        return nil
    }
    /// True when the item already has this place and name, so there is nothing to do.
    public var isUnchanged: Bool { RemotePath.childPrefix(of: destination).utf8.elementsEqual(RemotePath.childPrefix(of: source).utf8) }
}

public enum RemoteMoveError: LocalizedError, Equatable, Sendable {
    case intoItself, sourceMissing, invalidName, locationMoved, permissionDenied, refused
    case destinationIsFolder(String), cannotReplace(String), noFreeName(String)
    public var errorDescription: String? {
        switch self {
        case .intoItself: return "A folder can’t be moved into itself."
        case .sourceMissing: return "This item is no longer there. Refresh the folder and try again."
        case .invalidName: return "This name can’t be used on the server."
        case .locationMoved: return "The folder has moved or now leads somewhere else. Open it again and retry."
        case .permissionDenied: return "Permission denied. This account can’t change that folder on the server."
        case .refused: return "The server refused. The destination may be read-only, or on a different disk from the item."
        case .destinationIsFolder(let name): return "A folder named “\(RemotePath.displayName(name))” is already there, and it can’t be replaced."
        case .cannotReplace(let name): return "“\(RemotePath.displayName(name))” is already there, and a folder can’t replace it."
        case .noFreeName(let name): return "Couldn’t find a free name for “\(RemotePath.displayName(name))”. Rename or remove some copies first."
        }
    }
}

public enum RemoteMoveResult: Equatable, Sendable {
    /// Where the item is now. The name differs from the one asked for when Keep Both numbered it.
    case moved(path: String)
    /// The name is taken and the move asked to fail then. Nothing was changed; ask what to do and retry.
    case nameTaken(RemoteEntry.Kind)
    case failed(RemoteMoveError)
}

/// A move that stopped part-way, as when the connection was lost. `results` has the server's answer for
/// each move it had already answered, in the order they were asked, and nil for the rest, which may or
/// may not have been carried out. Thrown only when something had been answered.
public struct RemoteMoveInterruption: Error {
    public let results: [RemoteMoveResult?]
    public let underlying: any Error
    public init(results: [RemoteMoveResult?], underlying: any Error) { self.results = results; self.underlying = underlying }
}

/// How many folders a deletion empties at once, and what becomes of one the server would not open, which
/// it does when too many are open at once.
struct FolderBackOff {
    private(set) var width: Int
    /// Refusals since a folder was last dealt with, among those started at this width.
    private var refusedTogether = 0
    /// Whether a folder that was turned away may be asked for again while others are in hand: not until
    /// one of those has been dealt with, which is when a handle comes free. Asked for at once it would
    /// be refused again, and one folder refused twice would pass for two.
    private(set) var mayRetry = true
    init(width: Int) { self.width = width }
    /// A folder was dealt with, so the refusal before it stood alone.
    mutating func progressed() { refusedTogether = 0; mayRetry = true }
    /// A folder started when `startedAtWidth` were allowed was refused, with `running` others still in
    /// hand. True if it is to be tried again; false once it has been refused `limit` times with nothing
    /// else open, when the server simply won't open it.
    mutating func retry(startedAtWidth: Int, running: Int, refusals: inout Int, limit: Int) -> Bool {
        if running > 0 {
            // Others hold the handles: half as many at once, and this folder again when there is room. Only the second of
            // many refused together narrows it, so one burst can't take it to the floor and halving stops within a half
            // of what the server allows, where counting what is open at this instant could stop far below. A folder
            // refused alone says nothing about handles, so the width stays. None of this counts against the folder.
            mayRetry = false
            if startedAtWidth == width {
                refusedTogether += 1
                if refusedTogether > 1 { width = max(1, width / 2); refusedTogether = 0 }
            }
            return true
        }
        guard refusals < limit else { return false }
        refusals += 1
        return true
    }
}

/// Deletes, moves and renames on a server. Each call names exact paths, and nothing else is touched.
public protocol RemoteFileManaging: Sendable {
    /// Removes each item, and for a folder everything it holds. A symbolic link is removed as a link: what it
    /// leads to is never read, entered or removed. An item that is no longer the kind it was chosen as is
    /// left alone. Names the server refuses are counted and the rest still go, so the outcome says what is
    /// left. Throws only when the whole deletion stopped: a lost connection, or cancellation, after which
    /// some of it may already be gone.
    func deleteItems(profile: ConnectionProfile, items: [RemoteDeleteItem], progress: @escaping RemoteDeleteProgressHandler) async throws -> RemoteDeleteOutcome
    /// Moves or renames each item with the server's rename, so a folder of any size moves in one step. One
    /// result per move, in order. Never copies: a destination on another disk is refused.
    func moveItems(profile: ConnectionProfile, moves: [RemoteMove]) async throws -> [RemoteMoveResult]
}

// MARK: - Saving an edited file

public enum RemoteSaveError: LocalizedError, Equatable, Sendable {
    /// The server's copy is not the one that was edited. Carries what is there now, when it could be told.
    case changed(RemoteFileVersion?)
    /// The file was removed or renamed since it was read.
    case missing
    /// The path now holds a folder, a link or something else that is not a regular file.
    case notRegularFile
    case readOnly
    case locationMoved
    case tooLarge(Int)
    case refused
    /// The file had gone, and the server would not make the one put back readable by this account alone.
    case notPrivate
    /// A file that had to be rewritten in place was cut off part-way: the server's copy may be incomplete.
    case interrupted
    public var errorDescription: String? {
        switch self {
        case .changed: return "This file changed on the server after you opened it."
        case .missing: return "This file is no longer on the server."
        case .notRegularFile: return "This path no longer holds a regular file, so it wasn’t saved."
        case .readOnly: return "This file is read-only on the server."
        case .locationMoved: return "The folder has moved or now leads somewhere else, so the file wasn’t saved."
        case .tooLarge(let limit):
            return "Too large to save. The limit is \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file))."
        case .refused: return "The server couldn’t write this file. The folder may be read-only or out of space."
        case .notPrivate: return "This server wouldn’t keep the new file private to your account, so it wasn’t saved."
        case .interrupted: return "Saving was interrupted, and the server’s copy may be incomplete. Save again."
        }
    }
}

/// What the server holds once a save has finished.
public struct RemoteSaveResult: Equatable, Sendable {
    /// The saved file's size and modification time, for telling a later change apart. Nil if the server gave none.
    public var version: RemoteFileVersion?
    /// True when the file was replaced in one step. False when it was rewritten in place (its folder refused
    /// a new file, or a new file could not be given the original's owner and mode), and when a server
    /// without `posix-rename@openssh.com` had the old file moved aside before the new one took its name.
    public var replacedAtomically: Bool
    public init(version: RemoteFileVersion?, replacedAtomically: Bool) {
        self.version = version; self.replacedAtomically = replacedAtomically
    }
}

public enum RemoteSaveExpectation: Equatable, Sendable {
    /// Save only if the server still holds this version; otherwise fail with `RemoteSaveError.changed` or `.missing`.
    case version(RemoteFileVersion)
    /// Save over whatever regular file is there, or create the file if it is gone.
    case anything
    /// Create only under an unused name.
    case absent
}

public protocol RemoteFileEditing: Sendable {
    /// Replaces the contents of the regular file at `path`, which must be its folder's canonical path and
    /// its name. The bytes are written to a hidden file beside it and take its name in one step, so a
    /// reader never finds half a file; the original's permissions are kept. See `RemoteSaveResult` for the
    /// one case that rewrites in place.
    func saveFile(profile: ConnectionProfile, path: String, contents: Data, expecting: RemoteSaveExpectation,
                  limit: Int) async throws -> RemoteSaveResult
}

public protocol RemoteFolderCreating: Sendable {
    func createFolder(profile: ConnectionProfile, directory: String, name: String) async throws
}

extension ManagedPath {
    static func newFolder(in directory: String, name: String) throws -> String {
        guard UploadRequest.isValidName(name) else { throw RemoteMoveError.invalidName }
        let destination = RemotePath.appending(name, to: directory)
        guard let target = ManagedPath(destination), target.directory.utf8.elementsEqual(directory.utf8),
              target.name.utf8.elementsEqual(name.utf8) else { throw RemoteMoveError.locationMoved }
        return destination
    }
}

// MARK: - Permissions

/// A separate capability so read-only transports and managers without chmod never offer Save.
public protocol RemotePermissionChanging: RemoteFileManaging {
    /// Change only the nine access bits of this exact listing entry, preserving any special bits.
    /// Files and directories only. Refuse symlinks and redirected parents at preflight.
    /// In SFTP v3, LSTAT and path-based SETSTAT are not atomic. A concurrent swap after
    /// LSTAT can redirect the write. Read the mode back before reporting success, and
    /// never repeat the write automatically if verification fails.
    func setPermissions(profile: ConnectionProfile, entry: RemoteEntry, permissions: UInt32) async throws
}

/// SETSTAT succeeded, but the server did not confirm the requested mode.
public struct PermissionVerificationError: LocalizedError, Equatable, Sendable {
    public let expected: UInt32
    public let actual: UInt32?

    public var errorDescription: String? {
        if let actual {
            let modes = String(format: "%04o instead of %04o", actual, expected)
            return "The server accepted the change but reported permissions of \(modes). Refresh the folder before making another change."
        }
        return "The server accepted the change, but the new permissions couldn’t be verified. Refresh the folder before making another change."
    }
}

extension RemoteEntry {
    func permissionTarget() throws -> ManagedPath {
        guard let target = ManagedPath(path), target.name.utf8.elementsEqual(name.utf8),
              kind == .file || kind == .directory, exportFilename == nil, canonicalRoot == nil, navigationRoot == nil
        else { throw RemoteFileError.invalidPath }
        return target
    }

    /// A v3 listing supplies no inode. Check all available identity signals before changing a mode.
    func checkedPermissions(_ requested: UInt32, current: RemoteEntry) throws -> UInt32 {
        guard current.path.utf8.elementsEqual(path.utf8), current.kind == kind,
              let mode = current.permissions, mode == permissions,
              size == nil || size == current.size, modifiedAt == nil || modifiedAt == current.modifiedAt else {
            throw RemoteFileError.operationFailed("This item has changed. Refresh the folder and check its permissions again.")
        }
        return (mode & 0o7000) | (requested & 0o777)
    }
}
