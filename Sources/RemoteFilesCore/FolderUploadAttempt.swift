import Citadel
import Foundation

/// One file, one attempt. The durable checkpoint always precedes its request.
/// Keep the outcome beside the caller as well. A cancellation or idle timeout
/// outside the transport operation can mask an already received negative reply.
final class FolderUploadAttempt: @unchecked Sendable {
    enum Outcome {
        case untouched
        case temporary
        case publication
    }

    typealias Record = @Sendable (FolderMember.State) async throws -> Void
    let requiresExclusivePublication: Bool
    private let checkpoint: Record
    private let rejected: Record
    private let lock = NSLock()
    private var recorded = Outcome.untouched
    private var preflightFailure: Error?
    private var negative = false
    private var openRefused = false
    private var observingWrites = true
    private var writeSave: Task<Void, Error>?
    var outcome: Outcome { lock.withLock { recorded } }
    var receivedRefusal: Bool { lock.withLock { negative } }
    /// The server answered the exclusive OPEN with a generic failure, its only
    /// way to report too many open files. Nothing was sent after that OPEN.
    var refusedOpen: Bool { lock.withLock { openRefused && recorded == .untouched } }
    var writeRefusalSave: Task<Void, Error>? { lock.withLock { writeSave } }

    /// A stop may overtake the drain of a different lookup. Retiring the
    /// channel can fail an unanswered request before cancellation reaches us.
    func preflightFailed(_ error: Error) {
        lock.withLock {
            guard !Task.isCancelled, !(error is CancellationError),
                  !SFTPRemoteFileService.endsConnection(error), preflightFailure == nil else { return }
            preflightFailure = error
        }
    }

    var failureBeforeStop: Error? {
        lock.withLock {
            if negative { return RemoteUploadError.refused }
            return recorded == .untouched ? preflightFailure : nil
        }
    }

    init(requiresExclusivePublication: Bool, rejected: @escaping Record = { _ in },
         checkpoint: @escaping Record) {
        self.requiresExclusivePublication = requiresExclusivePublication
        self.rejected = rejected
        self.checkpoint = checkpoint
    }

    func beforeCreation() async throws {
        try await checkpoint(.writing)
        try Task.checkCancellation()
    }

    func requestingCreation() {
        lock.withLock { recorded = .temporary }
    }

    func beforePublication() async throws {
        try await checkpoint(.publishing)
        try Task.checkCancellation()
    }

    func requestingPublication() {
        lock.withLock {
            negative = false
            recorded = .publication
        }
    }

    /// Only a definite refusal can demote a committed intent. Connection
    /// failures, missing replies and failed cleanup keep their original scope.
    static func refused(_ error: Error) -> Bool {
        switch code(error) {
        case .noSuchFile, .permissionDenied, .failure, .badMessage, .unsupportedOperation: return true
        default: return false
        }
    }

    private static func code(_ error: Error) -> SFTPStatusCode? {
        switch error {
        case let status as SFTPMessage.Status: return status.errorCode
        case SFTPError.errorStatus(let status): return status.errorCode
        default: return nil
        }
    }

    func creationFailed(_ error: Error) async throws {
        guard Self.refused(error) else { return }
        lock.withLock {
            recorded = .untouched
            negative = true
            openRefused = Self.code(error) == .failure
        }
        try await rejected(.failed)
    }

    /// A cleanup CLOSE can race a late WRITE, or follow a successful writer
    /// that has already ended its observations. Only the first refusal saves.
    func dataFailed(_ error: Error) async throws {
        guard Self.refused(error) else { return }
        let first = lock.withLock {
            guard recorded == .temporary, !negative else { return false }
            negative = true
            return true
        }
        if first { try await rejected(.writing) }
    }

    /// WRITE replies can arrive while the sender is waiting for an older
    /// reply. Notify the worker once, without running its journal operation
    /// on the event loop or tying it to cancellation of the sender.
    func observeWriteFailure(_ error: Error) {
        guard Self.refused(error) else { return }
        lock.withLock {
            guard observingWrites, recorded == .temporary, !negative else { return }
            negative = true
            writeSave = Task.detached(priority: .userInitiated) { [rejected] in
                try await rejected(.writing)
            }
        }
    }

    /// Stop accepting replies and take the task under the same lock. A late
    /// reply cannot start a new journal operation after the caller joins it.
    func endWriteObservations() -> Task<Void, Error>? {
        lock.withLock {
            observingWrites = false
            return writeSave
        }
    }

    /// Do this even when cancelled, before asking about another name or
    /// waiting for a fallback slot. A later RENAME needs its own new intent.
    func publicationFailed(_ error: Error) async throws {
        guard Self.refused(error) else { return }
        lock.withLock {
            recorded = .temporary
            negative = true
        }
        try await rejected(.writing)
    }
}

/// Only folder uploads use this contract. Pending, failed and previously
/// reviewed files all require a new, exclusively created temporary file.
struct FolderUploadPublication: Sendable {
    let attempt: FolderUploadAttempt
    let source: FolderUploadSource
    private var closedFile: SFTPFileAttributes?

    init(attempt: FolderUploadAttempt, source: FolderUploadSource) {
        self.attempt = attempt
        self.source = source
    }

    /// Compare FSTAT of the handle we wrote with no-follow LSTAT of the
    /// name we propose to publish. SFTP v3 does not expose an inode number.
    func checked(handle: SFTPFileAttributes, named: SFTPFileAttributes, size: UInt64) async throws -> Self {
        // FSTAT and LSTAT may supply different optional attribute sets.
        func agree<T: Equatable>(_ a: T?, _ b: T?) -> Bool { a == nil || b == nil || a == b }
        guard handle.size == size, named.size == size,
              let mode = handle.permissions, mode & 0o170000 == 0o100000, named.permissions == mode,
              agree(handle.uidgid, named.uidgid),
              agree(handle.accessModificationTime?.modificationTime, named.accessModificationTime?.modificationTime)
        else { throw FolderTransferFailure.conflict }
        var ready = self
        ready.closedFile = named
        try source.validate()
        return ready
    }

    /// Subsequent checks are all LSTAT. Require the original named evidence
    /// to stay stable, including which optional fields the server supplied.
    func check(_ named: SFTPFileAttributes) throws {
        guard let closedFile, named.size == closedFile.size, named.permissions == closedFile.permissions,
              named.uidgid == closedFile.uidgid,
              named.accessModificationTime?.modificationTime == closedFile.accessModificationTime?.modificationTime
        else { throw FolderTransferFailure.conflict }
    }

    /// Called only inside the granted turn. Waiting for a peer must never
    /// broaden a temporary-file review to include a matching final name.
    func perform(recheck: @Sendable () async throws -> Void,
                 _ request: @Sendable () async throws -> Void) async throws {
        guard closedFile != nil else { throw FolderTransferFailure.invalid }
        try Task.checkCancellation()
        try source.validate()
        // Wait for the last remote probes in the private-only state. Even
        // if the process dies there, no final name is eligible for review.
        // Commit only at the edge of the naming request. An SFTP request
        // and a local transaction cannot be atomic with one another.
        try await recheck()
        try source.validate()
        try await attempt.beforePublication()
        try source.validate()
        try Task.checkCancellation()
        attempt.requestingPublication()
        do { try await request() }
        catch {
            try await attempt.publicationFailed(error)
            throw error
        }
    }
}
