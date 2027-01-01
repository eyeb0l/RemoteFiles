import Foundation
import Citadel
import NIOCore

// Deleting, moving and saving over SFTP. Like an upload, each of these names exact paths and checks that
// the folder involved still resolves to exactly its own path. SFTP v3 has no openat, so that catches a
// folder durably replaced by a link and not one swapped for an instant (docs/FILE_MANAGEMENT.md).

/// A path split into the canonical folder it is in and its single name.
struct ManagedPath: Hashable, Sendable {
    let directory: String
    let name: String
    let path: String

    /// Nil unless the path is absolute and already in the form a listing gives: no empty, `.` or `..`
    /// names, so that its folder is what the server is asked about and its name is one name inside it.
    init?(_ path: String) {
        guard RemotePath.isAbsolute(path), !path.utf8.contains(0) else { return nil }
        let names = RemotePath.components(of: path, omittingEmpty: false).dropFirst()
        guard let last = names.last, names.allSatisfy(RemotePath.isSingleName) else { return nil }
        self.path = path; name = String(last); directory = RemotePath.parent(of: path)
    }
}

// MARK: - Deleting

extension SFTPRemoteFileService: RemoteFileManaging {
    /// Folders being read and emptied at once. Each holds one directory handle on the server for two round
    /// trips, so this is also the most handles open at once. It halves each time the server, asked for
    /// that many, refuses a handle, down to one folder at a time.
    static let deleteFolderWidth = 128
    /// A selection this small is looked at, and its files and links removed, on the channel browsing uses:
    /// deleting a file then takes two round trips, where a channel of its own would take four more.
    static let deleteSharedChannelLimit = 64
    /// Removals awaiting their replies, across every folder. A round trip then carries this many, and a
    /// cancelled deletion has at most this many left for the server to carry out.
    static let deleteRequestWindow = 1_024
    /// Times a folder is read again when it is still not empty and nothing in it was refused.
    static let deletePasses = 3

    public func deleteItems(profile: ConnectionProfile, items: [RemoteDeleteItem],
                            progress: @escaping RemoteDeleteProgressHandler) async throws -> RemoteDeleteOutcome {
        var seen = Set<RemotePathKey>(), targets: [TreeRemoval.Target] = []
        for item in items where seen.insert(RemotePathKey(item.path)).inserted {
            guard let target = ManagedPath(item.path) else { throw RemoteFileError.invalidPath }
            targets.append(.init(place: target, kind: item.kind))
        }
        // Something chosen together with a folder that holds it goes with that folder.
        targets.removeAll { target in
            var parent = target.place.directory
            while !parent.utf8.elementsEqual("/".utf8) {
                if seen.contains(RemotePathKey(parent)) { return true }
                parent = RemotePath.parent(of: parent)
            }
            return false
        }
        guard !targets.isEmpty else { return RemoteDeleteOutcome() }
        let chosen = targets, tally = DeleteTally(progress: progress)
        // A deletion that stops says how far it had got: the last count shown can be a tenth of a
        // second old, and whoever reports the stop has only what was shown.
        defer { tally.report() }
        guard chosen.count <= Self.deleteSharedChannelLimit else {
            return try await manageOnOwnChannel(profile: profile) { sftp, activity in
                let removal = TreeRemoval(sftp: sftp, activity: activity, tally: tally)
                return try await removal.removeFolders(try await removal.removeAllButFolders(chosen))
            }
        }
        let extended = DeadlineExtension()
        let folders = try await manage(profile: profile, progress: extended) { sftp in
            try await TreeRemoval(sftp: sftp, activity: TransferActivity(receivedBytes: { _ in extended.record() }), tally: tally)
                .removeAllButFolders(chosen)
        }
        guard !folders.isEmpty else { return tally.finish() }
        // Each folder is checked again as it is entered, so nothing rests on the look just taken.
        return try await manageOnOwnChannel(profile: profile) { sftp, activity in
            try await TreeRemoval(sftp: sftp, activity: activity, tally: tally).removeFolders(folders)
        }
    }
}

/// Lets a bounded number of requests wait for replies at once, however many tasks are sending them.
final class RequestBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(_ count: Int) { available = max(1, count) }

    /// Returns once a request may be sent. Every `take` is matched by one `give`, when its reply arrives or
    /// fails, so a closed channel releases everyone still waiting here.
    func take() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            lock.lock()
            if available > 0 { available -= 1; lock.unlock(); waiter.resume() } else { waiters.append(waiter); lock.unlock() }
        }
    }
    func give() {
        lock.lock()
        guard !waiters.isEmpty else { available += 1; lock.unlock(); return }
        let next = waiters.removeFirst()
        lock.unlock()
        next.resume()
    }
}

/// Removes files, links and whole folders over one SFTP channel.
///
/// What makes a large folder quick is that nothing waits a round trip of its own: removals are sent as
/// their names arrive and answered together, a folder's READDIRs stay several ahead, and many folders
/// are emptied at once. A folder of only files costs three round trips whatever it holds: REALPATH and
/// OPENDIR, the names, then every REMOVE with the RMDIR behind them. A folder that holds folders hands
/// them on after two, without waiting for its own files to go.
///
/// A folder is entered only if it resolves to exactly its own path, asked with its OPENDIR. Anything else,
/// a link included, is unlinked by name, which never follows it.
final class TreeRemoval: @unchecked Sendable {
    private let sftp: SFTPClient
    private let activity: TransferActivity
    private let budget = RequestBudget(SFTPRemoteFileService.deleteRequestWindow)
    private let tally: DeleteTally

    init(sftp: SFTPClient, activity: TransferActivity, tally: DeleteTally) {
        self.sftp = sftp; self.activity = activity; self.tally = tally
    }

    /// A name to remove, and the kind it was chosen as.
    struct Target: Sendable {
        let place: ManagedPath
        let kind: RemoteEntry.Kind
    }

    /// A folder on the way to being removed. Only `run` reads or writes one.
    private final class Node {
        let path: String
        let parent: Node?
        /// How many folders were being emptied at once when this one was last started.
        var startedAtWidth = 0
        /// Folders inside still to be dealt with.
        var pending = 0
        /// A folder inside could not be removed, so neither can this.
        var blocked = false
        var passes = 0
        /// Times the server would not open it though nothing else was open.
        var refusals = 0
        /// The removals of what it held besides folders, which may still be arriving.
        var outstanding: Outstanding?
        init(path: String, parent: Node?) { self.path = path; self.parent = parent }
    }
    private enum Step { case empty, finish(Outstanding?) }
    private enum Result: Sendable {
        case removed
        /// Still there, and already counted where it was refused.
        case blocked
        /// Every name in it has been dealt with but these folders.
        case folders([String], Outstanding)
        /// Not empty, though nothing in it was refused: read it again.
        case again
        /// The server would not open it, which it does when too many folders are open at once.
        case busy
    }

    /// Looks at each name, removes those that are not folders, and returns the folders.
    func removeAllButFolders(_ chosen: [Target]) async throws -> [String] {
        var roots: [String] = []
        let loose = Outstanding()
        // One round trip: where each folder is, and what each name is.
        var folders: [RemotePathKey: EventLoopFuture<String>] = [:]
        var looks: [(Target, EventLoopFuture<SFTPFileAttributes>)] = []
        for item in chosen {
            try Task.checkCancellation()
            let directory = RemotePathKey(item.place.directory)
            if folders[directory] == nil { folders[directory] = sftp.sendRealPath(atPath: item.place.directory) }
            await budget.take()
            let look = sftp.sendLinkAttributes(at: item.place.path)
            look.whenComplete { [budget, activity] _ in budget.give(); activity.receivedBytes(1) }
            looks.append((item, look))
        }
        var canonical: [RemotePathKey: Bool] = [:]
        for (directory, resolved) in folders {
            do { canonical[directory] = try await resolved.get().utf8.elementsEqual(directory.path.utf8) }
            catch { canonical[directory] = false; try Self.rethrowUnlessRefused(error) }
        }
        for (item, look) in looks {
            try Task.checkCancellation()
            let target = item.place
            guard canonical[RemotePathKey(target.directory)] == true else { tally.fail(target.path, .moved); _ = try? await look.get(); continue }
            do {
                let attributes = try await look.get()
                let kind = SFTPRemoteFileService.entry(name: "", path: target.path, attributes: attributes).kind
                // What was agreed to was the kind the folder showed. A folder now under a file's name is
                // not emptied on the strength of that, nor is anything else removed in place of what was chosen.
                // A listing that could not tell what a name was showed it as neither file nor folder; that
                // agrees with anything but a folder.
                guard kind == item.kind || (item.kind == .other && kind != .directory) else { tally.fail(target.path, .changed); continue }
                if kind == .directory {
                    roots.append(target.path)
                } else {
                    await unlink(target.path, counting: loose)
                }
            } catch {
                switch Self.refusal(error) {
                case .gone: break
                case .denied: tally.fail(target.path, .permissionDenied)
                case .failed: tally.fail(target.path, .other)
                case .fatal(let fatal): throw fatal
                }
            }
        }
        await loose.drained()
        if let fatal = tally.fatal { throw fatal }
        try Task.checkCancellation()
        return roots
    }

    /// Removes each folder and everything in it.
    func removeFolders(_ paths: [String]) async throws -> RemoteDeleteOutcome {
        try await withThrowingTaskGroup(of: (ObjectBox<Node>, Result).self) { group in
            // Last in, first out: a folder's own folders go before its neighbours, so what waits here stays
            // near the depth of the tree times its width and never the whole tree.
            var waiting: [(Node, Step)] = paths.reversed().map { (Node(path: $0, parent: nil), .empty) }
            /// Folders the server would not open, tried again once everything else in hand has had its turn,
            /// and not before another folder has been dealt with or nothing else is open.
            var refused: [Node] = []
            var running = 0, backOff = FolderBackOff(width: SFTPRemoteFileService.deleteFolderWidth)
            func launch() {
                while running < backOff.width {
                    let node: Node, step: Step
                    if let next = waiting.popLast() { (node, step) = next }
                    else if backOff.mayRetry || running == 0, let again = refused.popLast() { (node, step) = (again, .empty) }
                    else { break }
                    node.startedAtWidth = backOff.width
                    running += 1
                    let box = ObjectBox(node), path = node.path
                    group.addTask { [self] in
                        switch step {
                        case .empty: return (box, try await empty(path))
                        case .finish(let outstanding): return (box, try await removeFolder(path, after: outstanding))
                        }
                    }
                }
            }
            /// `node` is dealt with: tell the folder it is in, and so on up while each is thereby done too.
            func settle(_ node: Node, removed: Bool) {
                var node = node, removed = removed
                while let parent = node.parent {
                    if !removed { parent.blocked = true }
                    parent.pending -= 1
                    guard parent.pending == 0 else { return }
                    if parent.blocked { node = parent; removed = false } else { waiting.append((parent, .finish(parent.outstanding))); return }
                }
            }
            launch()
            while let (box, result) = try await group.next() {
                running -= 1
                let node = box.value
                switch result {
                case .removed: settle(node, removed: true)
                case .blocked: settle(node, removed: false)
                case .folders(let folders, let outstanding):
                    node.pending = folders.count; node.blocked = false; node.outstanding = outstanding
                    for folder in folders.reversed() { waiting.append((Node(path: folder, parent: node), .empty)) }
                case .again:
                    if node.passes < SFTPRemoteFileService.deletePasses {
                        node.passes += 1
                        waiting.append((node, .empty))
                    } else {
                        tally.fail(node.path, .notEmpty)
                        settle(node, removed: false)
                    }
                case .busy:
                    if backOff.retry(startedAtWidth: node.startedAtWidth, running: running, refusals: &node.refusals,
                                     limit: SFTPRemoteFileService.deletePasses) {
                        refused.append(node)
                    } else {
                        // Refused again and again with nothing else open: the server won't open it.
                        tally.fail(node.path, .other)
                        settle(node, removed: false)
                    }
                }
                if case .busy = result {} else { backOff.progressed() }
                if let fatal = tally.fatal { throw fatal }
                try Task.checkCancellation()
                launch()
            }
        }
        if let fatal = tally.fatal { throw fatal }
        try Task.checkCancellation()
        return tally.finish()
    }

    /// Removes everything in a folder but its folders, and the folder itself if it had none.
    private func empty(_ path: String) async throws -> Result {
        // One round trip: is this still the folder it was listed as, and its handle.
        let resolved = sftp.sendRealPath(atPath: path)
        let opening = sftp.sendOpenDirectory(atPath: path)
        var canonical = false, lookFailure: Error?
        do { canonical = try await resolved.get().utf8.elementsEqual(path.utf8) } catch { lookFailure = error }
        let handle: ByteBuffer
        do { handle = try await opening.get() } catch {
            activity.receivedBytes(1)
            switch Self.refusal(error) {
            case .gone: return .removed
            case .denied: tally.fail(path, .permissionDenied)
            // Out of handles is a plain failure too, and the only one worth asking again about.
            case .failed: return .busy
            case .fatal(let fatal): throw fatal
            }
            return .blocked
        }
        activity.receivedBytes(1)
        guard canonical else {
            // It was a folder when it was listed and now leads somewhere else: it has become a link, or a
            // folder above it has. Nothing under it is touched, and its name is left too, since removing a
            // name goes through the folders above it, and one of those may be what changed.
            _ = try? await sftp.sendCloseDirectory(handle: handle).get()
            if let lookFailure, case .fatal(let fatal) = Self.refusal(lookFailure) { throw fatal }
            tally.fail(path, .moved)
            return .blocked
        }

        let outstanding = Outstanding()
        let prefix = RemotePath.childPrefix(of: path)
        var folders: [String] = []
        var window = 2, readFailure: Error?
        var reads = CircularBuffer<EventLoopFuture<[SFTPPathComponent]?>>()
        func fill() {
            while readFailure == nil, reads.count < window { reads.append(sftp.sendReadDirectory(handle: handle)) }
        }
        fill()
        while let next = reads.popFirst() {
            let names: [SFTPPathComponent]?
            do { names = try await next.get() } catch {
                if readFailure == nil { readFailure = error }
                continue
            }
            activity.receivedBytes(1)
            guard readFailure == nil else { continue }
            // The end. Reads sent beyond it are left to fail or say so again: nothing waits for them.
            guard let names else { break }
            // A server that lists names without their kind is asked about each: all of a batch's questions
            // go out before the first answer is waited for, so they cost the batch one round trip.
            var listed: [(child: String, attributes: SFTPFileAttributes, look: EventLoopFuture<SFTPFileAttributes>?)] = []
            listed.reserveCapacity(names.count)
            for component in names where !RemotePath.isDotName(component.filename) {
                try Task.checkCancellation()
                let name = component.filename
                guard RemotePath.isSingleName(name), !name.utf8.contains(0) else {
                    // Not one name inside this folder, so asking for it could reach outside.
                    tally.fail(prefix + name, .other); outstanding.refuse()
                    continue
                }
                let child = prefix + name
                var look: EventLoopFuture<SFTPFileAttributes>?
                if component.attributes.permissions == nil {
                    await budget.take()
                    let asked = sftp.sendLinkAttributes(at: child)
                    asked.whenComplete { [budget] _ in budget.give() }
                    look = asked
                }
                listed.append((child, component.attributes, look))
            }
            for (child, known, look) in listed {
                try Task.checkCancellation()
                if let fatal = tally.fatal { readFailure = fatal; break }
                var attributes = known
                if let look {
                    do { attributes = try await look.get() } catch {
                        switch Self.refusal(error) {
                        case .gone: continue
                        case .fatal(let fatal): readFailure = fatal
                        case .denied, .failed: tally.fail(child, .other); outstanding.refuse()
                        }
                        continue
                    }
                }
                if SFTPRemoteFileService.entry(name: "", path: child, attributes: attributes).kind == .directory {
                    folders.append(child)
                } else {
                    await unlink(child, counting: outstanding)
                }
            }
            // A folder that fits two batches is read in one round trip: two READDIRs, the names and the end.
            // Nothing more is asked while a reply already here may be the end, since waiting for a read sent
            // beyond it would cost every small folder a round trip. A folder that outlasts the replies in
            // hand is asked for twice as many next time, and at full width a new one for each consumed.
            if reads.isEmpty { window = min(SFTPRemoteFileService.directoryReadWindow, window * 2); fill() }
            else if window == SFTPRemoteFileService.directoryReadWindow, reads.count <= window / 2 { fill() }
        }
        let closed = sftp.sendCloseDirectory(handle: handle)
        if let readFailure {
            _ = try? await closed.get()
            await outstanding.drained()
            switch Self.refusal(readFailure) {
            case .fatal(let fatal): throw fatal
            case .denied: tally.fail(path, .permissionDenied)
            case .gone, .failed: tally.fail(path, .other)
            }
            return .blocked
        }
        // The folders inside can be started on at once: this one's own removals are waited for only when
        // it is its turn to go, and the CLOSE is already on its way.
        guard folders.isEmpty else { return .folders(folders, outstanding) }
        // Nothing but files and links was here: the RMDIR goes out behind their removals, in the same round trip.
        let removing = sftp.sendRemoveDirectory(at: path)
        _ = try? await closed.get()
        await outstanding.drained()
        return try await judge(removing, path: path, refused: outstanding.refused)
    }

    /// Removes a folder whose folders have all gone, once its other removals have been answered.
    private func removeFolder(_ path: String, after outstanding: Outstanding?) async throws -> Result {
        await outstanding?.drained()
        if let fatal = tally.fatal { throw fatal }
        // What was refused in it is already counted, and it can't go while that is there.
        if outstanding?.refused == true { return .blocked }
        return try await judge(sftp.sendRemoveDirectory(at: path), path: path, refused: false)
    }

    private func judge(_ removing: EventLoopFuture<Void>, path: String, refused: Bool) async throws -> Result {
        do {
            try await removing.get()
            activity.receivedBytes(1)
            tally.removedOne()
            return .removed
        } catch {
            activity.receivedBytes(1)
            switch Self.refusal(error) {
            case .gone: return .removed
            case .fatal(let fatal): throw fatal
            case .denied:
                if !refused { tally.fail(path, .permissionDenied) }
                return .blocked
            // OpenSSH answers a folder that is not empty with a plain failure. If nothing in it was refused,
            // the listing missed something, or something arrived since.
            case .failed: return refused ? .blocked : .again
            }
        }
    }

    /// Sends one REMOVE and returns without waiting for its reply, which is counted when it arrives.
    private func unlink(_ path: String, counting outstanding: Outstanding) async {
        await budget.take()
        outstanding.began()
        sftp.sendRemove(at: path).whenComplete { [tally, budget, activity] result in
            budget.give()
            activity.receivedBytes(1)
            switch result {
            case .success: tally.removedOne(); outstanding.ended(refused: false)
            case .failure(let error):
                switch Self.refusal(error) {
                case .gone: outstanding.ended(refused: false)
                case .denied: tally.fail(path, .permissionDenied); outstanding.ended(refused: true)
                case .failed: tally.fail(path, .other); outstanding.ended(refused: true)
                case .fatal(let fatal): tally.stop(fatal); outstanding.ended(refused: true)
                }
            }
        }
    }

    enum Refusal {
        /// Already gone, which is what was asked for.
        case gone
        case denied, failed
        /// Not about this name: the connection ended, or the reply made no sense.
        case fatal(Error)
    }
    static func refusal(_ error: Error) -> Refusal {
        guard let status = error as? SFTPMessage.Status else { return .fatal(error) }
        switch status.errorCode {
        case .noSuchFile: return .gone
        case .permissionDenied: return .denied
        case .noConnection, .connectionLost: return .fatal(error)
        // OpenSSH answers a path too long for it with `badMessage`: that is about the name, like any other failure.
        default: return .failed
        }
    }
    private static func rethrowUnlessRefused(_ error: Error) throws {
        if case .fatal(let fatal) = refusal(error) { throw fatal }
    }

    /// Replies still to come for one folder's removals.
    private final class Outstanding: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var anyRefused = false
        private var waiter: CheckedContinuation<Void, Never>?
        var refused: Bool { lock.withLock { anyRefused } }
        func began() { lock.withLock { count += 1 } }
        func refuse() { lock.withLock { anyRefused = true } }
        func ended(refused: Bool) {
            let done: CheckedContinuation<Void, Never>? = lock.withLock {
                count -= 1
                if refused { anyRefused = true }
                guard count == 0 else { return nil }
                defer { waiter = nil }
                return waiter
            }
            done?.resume()
        }
        /// Returns once every removal begun so far has its reply. Called by the one task that began them.
        func drained() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if count == 0 { lock.unlock(); continuation.resume() } else { waiter = continuation; lock.unlock() }
            }
        }
    }
}

/// What a deletion has removed and been refused so far, across the channels it used.
final class DeleteTally: @unchecked Sendable {
    private let lock = NSLock()
    private let progress: RemoteDeleteProgressHandler
    private var outcome = RemoteDeleteOutcome()
    private var stopped: Error?
    private var lastReport: ContinuousClock.Instant?
    init(progress: @escaping RemoteDeleteProgressHandler) { self.progress = progress }

    var fatal: Error? { lock.withLock { stopped } }
    func stop(_ error: Error) { lock.withLock { if stopped == nil { stopped = error } } }
    func removedOne() {
        let report: RemoteDeleteProgress? = lock.withLock { outcome.removed += 1; return due() }
        if let report { progress(report) }
    }
    func fail(_ path: String, _ reason: RemoteDeleteFailure.Reason) {
        let report: RemoteDeleteProgress? = lock.withLock {
            outcome.failed += 1
            if outcome.failures.count < RemoteDeleteOutcome.keptFailures { outcome.failures.append(.init(path: path, reason: reason)) }
            return due()
        }
        if let report { progress(report) }
    }
    /// Under the lock. Counts only grow, and a listener keeps the largest it has seen.
    private func due() -> RemoteDeleteProgress? {
        let now = ContinuousClock.now
        if let lastReport, lastReport.duration(to: now) < .milliseconds(100) { return nil }
        lastReport = now
        return RemoteDeleteProgress(removed: outcome.removed, failed: outcome.failed)
    }
    func finish() -> RemoteDeleteOutcome {
        let result = lock.withLock { outcome }
        progress(RemoteDeleteProgress(removed: result.removed, failed: result.failed))
        return result
    }
    /// Shows the counts as they are now, whenever they were last shown.
    func report() { _ = finish() }
}

/// Carries a reference a task only hands back to the task that made it.
private struct ObjectBox<Value: AnyObject>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

// MARK: - Moving and renaming

extension SFTPRemoteFileService {
    /// Moves looked at and renamed together, in two round trips. As many as a deletion's removals, so a
    /// folder's worth of rows moves in a handful of round trips.
    static let moveRequestWindow = 1_024

    public func moveItems(profile: ConnectionProfile, moves: [RemoteMove]) async throws -> [RemoteMoveResult] {
        guard !moves.isEmpty else { return [] }
        let progress = DeadlineExtension(), atomicReplace = replacesWithPosixRename
        // What the server has answered so far, kept where a failure can still reach it: a move that stops
        // part-way must not forget the items that did move.
        let answered = AnsweredMoves(count: moves.count)
        do {
            return try await manage(profile: profile, progress: progress) { sftp in
                for start in stride(from: 0, to: moves.count, by: Self.moveRequestWindow) {
                    try Task.checkCancellation()
                    let chunk = Array(moves[start..<min(moves.count, start + Self.moveRequestWindow)])
                    try await Self.move(chunk, atomicReplace: atomicReplace, sftp: sftp, progress: progress) { answered.record($1, at: start + $0) }
                }
                return answered.results.map { $0 ?? .failed(.refused) }
            }
        } catch {
            let known = answered.results
            guard known.contains(where: { if case .moved = $0 { return true } else { return false } }) else { throw error }
            throw RemoteMoveInterruption(results: known, underlying: error)
        }
    }

    private final class AnsweredMoves: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [RemoteMoveResult?]
        init(count: Int) { held = .init(repeating: nil, count: count) }
        func record(_ result: RemoteMoveResult, at index: Int) { lock.withLock { held[index] = result } }
        var results: [RemoteMoveResult?] { lock.withLock { held } }
    }

    /// Taken names settled side by side, when they can be: see `settlesTogether`.
    static let moveSettleWidth = 64

    /// Two round trips for any number of moves whose names are free: every look, then every rename.
    /// Each answer is handed to `record` as the server gives it, so what is known survives a failure
    /// part-way, whenever and however the move stops.
    private nonisolated static func move(_ moves: [RemoteMove], atomicReplace: Bool, sftp: SFTPClient, progress: DeadlineExtension,
                                         record: @escaping @Sendable (Int, RemoteMoveResult) -> Void) async throws {
        struct Look {
            let source: EventLoopFuture<SFTPFileAttributes>
            let taken: PendingOccupant
        }
        var folders: [RemotePathKey: EventLoopFuture<String>] = [:], destinations: [RemotePathKey: EventLoopFuture<SFTPFileAttributes>] = [:]
        var looks: [Int: Look] = [:]
        for (index, move) in moves.enumerated() {
            if let refusal = move.refusal { record(index, .failed(refusal)); continue }
            if move.isUnchanged { record(index, .moved(path: move.source)); continue }
            guard let source = ManagedPath(move.source), ManagedPath(move.destination) != nil else {
                record(index, .failed(.sourceMissing)); continue
            }
            for folder in [source.directory, move.directory] where folders[RemotePathKey(folder)] == nil {
                folders[RemotePathKey(folder)] = sftp.sendRealPath(atPath: folder)
            }
            if destinations[RemotePathKey(move.directory)] == nil { destinations[RemotePathKey(move.directory)] = sftp.sendAttributes(at: move.directory) }
            looks[index] = Look(source: sftp.sendLinkAttributes(at: move.source), taken: PendingOccupant(of: move.destination, sftp: sftp))
        }
        var usable: [RemotePathKey: Bool] = [:]
        for (folder, resolved) in folders {
            do { usable[folder] = try await resolved.get().utf8.elementsEqual(folder.path.utf8) }
            catch { usable[folder] = false; if case .fatal(let fatal) = TreeRemoval.refusal(error) { throw fatal } }
        }
        for (folder, described) in destinations where usable[folder] == true {
            do { usable[folder] = entry(name: "", path: folder.path, attributes: try await described.get()).kind == .directory }
            catch { usable[folder] = false; if case .fatal(let fatal) = TreeRemoval.refusal(error) { throw fatal } }
        }
        progress.record()

        // What each look found, and the renames that can go at once: a free name nothing else here is taking.
        var kinds: [Int: RemoteEntry.Kind] = [:], occupants: [Int: RemoteEntry.Kind] = [:]
        var renames: [(Int, EventLoopFuture<Void>)] = [], claimed = Set<RemotePathKey>(), later: [Int] = []
        for index in moves.indices {
            guard let look = looks[index] else { continue }
            let move = moves[index]
            guard usable[RemotePathKey(RemotePath.parent(of: move.source))] == true, usable[RemotePathKey(move.directory)] == true else {
                record(index, .failed(.locationMoved))
                _ = try? await look.source.get(); _ = try? await look.taken.kind()
                continue
            }
            do { kinds[index] = entry(name: "", path: move.source, attributes: try await look.source.get()).kind }
            catch {
                _ = try? await look.taken.kind()
                switch TreeRemoval.refusal(error) {
                case .gone: record(index, .failed(.sourceMissing))
                case .denied: record(index, .failed(.permissionDenied))
                case .failed: record(index, .failed(.refused))
                case .fatal(let fatal): throw fatal
                }
                continue
            }
            do { occupants[index] = try await look.taken.kind() }
            catch {
                if case .fatal(let fatal) = TreeRemoval.refusal(error) { throw fatal }
                record(index, .failed(.refused))
                continue
            }
            if occupants[index] == nil, claimed.insert(RemotePathKey(move.destination)).inserted {
                let renamed = sftp.sendRename(at: move.source, to: move.destination)
                // Noted as its answer comes: a server may answer out of order, and a rename it confirmed
                // is known even when an earlier one's answer is lost with the connection.
                renamed.whenSuccess { record(index, .moved(path: move.destination)) }
                renames.append((index, renamed))
            } else {
                later.append(index)
            }
        }
        progress.record()
        for (index, renamed) in renames {
            do { try await renamed.get(); record(index, .moved(path: moves[index].destination)) }
            catch {
                if case .fatal(let fatal) = TreeRemoval.refusal(error) { throw fatal }
                // Taken between the look and the rename, or refused for a reason of the server's own.
                if let occupant = try? await occupant(of: moves[index].destination, sftp: sftp) {
                    occupants[index] = occupant
                    later.append(index)
                } else {
                    record(index, .failed(moveError(error)))
                }
            }
        }
        progress.record()

        // Names that are taken each need their own answer. Where no one of them can touch what another
        // does, they are settled side by side, so replacing a folder's worth of older copies costs a few
        // round trips and not three for each; otherwise one at a time, in the order asked.
        let order = later.sorted(), kindOf = kinds, occupantOf = occupants
        @Sendable func settled(_ index: Int) async throws -> RemoteMoveResult {
            do {
                return try await settle(moves[index], kind: kindOf[index] ?? .other, occupant: occupantOf[index],
                                        atomicReplace: atomicReplace, sftp: sftp)
            } catch {
                if case .fatal(let fatal) = TreeRemoval.refusal(error), !(error is RemoteUploadError) { throw fatal }
                return .failed(moveError(error))
            }
        }
        if order.count > 1, settlesTogether(order, of: moves) {
            for start in stride(from: 0, to: order.count, by: moveSettleWidth) {
                try Task.checkCancellation()
                let wave = order[start..<min(order.count, start + moveSettleWidth)]
                try await gather(Array(wave), work: settled, record: record)
                progress.record()
            }
        } else {
            for index in order {
                try Task.checkCancellation()
                record(index, try await settled(index))
                progress.record()
            }
        }
    }

    /// Does `work` for every index side by side, and hands each answer to `record` as it arrives. If one
    /// fails, the answers of the others are still handed over before the first failure is thrown: a move
    /// the server carried out is never forgotten because the one beside it was cut off.
    nonisolated static func gather(_ indices: [Int], work: @escaping @Sendable (Int) async throws -> RemoteMoveResult,
                                   record: @escaping @Sendable (Int, RemoteMoveResult) -> Void) async throws {
        var failure: (any Error)?
        await withTaskGroup(of: (any Error)?.self) { group in
            for index in indices {
                group.addTask {
                    // Handed over by the task the answer came to, so it is known even if whoever asked
                    // for the move has stopped waiting for the rest.
                    do { record(index, try await work(index)); return nil } catch { return error }
                }
            }
            for await failed in group where failure == nil { failure = failed }
        }
        if let failure { throw failure }
    }

    /// Whether the moves at `indices` can be settled in any order, or all at once, with the same result.
    /// They can when all were given one answer, each goes to a name of its own, none goes to a name
    /// another move in the batch starts from, and none starts from or goes to a place inside what another
    /// moves: then a replacement only ever meets what was there before the batch, a numbered name that two
    /// reach for goes to one of them and never over the other, and no folder leaves with a path under it
    /// that another move still has to use.
    nonisolated static func settlesTogether(_ indices: [Int], of moves: [RemoteMove]) -> Bool {
        guard let first = indices.first else { return true }
        let sources = Set(moves.map { RemotePathKey($0.source) })
        var destinations = Set<RemotePathKey>()
        for index in indices {
            let move = moves[index], destination = RemotePathKey(move.destination)
            guard move.conflict == moves[first].conflict, !sources.contains(destination),
                  destinations.insert(destination).inserted else { return false }
        }
        let ends = sources.union(destinations)
        for move in moves {
            for path in [move.source, move.destination] {
                for above in RemotePath.selfAndAncestors(of: path).dropFirst() where ends.contains(RemotePathKey(above)) { return false }
            }
        }
        return true
    }

    private nonisolated static func settle(_ move: RemoteMove, kind: RemoteEntry.Kind, occupant: RemoteEntry.Kind?, atomicReplace: Bool,
                                           sftp: SFTPClient) async throws -> RemoteMoveResult {
        let mover = NoReplaceMove(sftp: sftp, usesHardLinks: false)
        switch move.conflict {
        case .fail:
            // Tried even if the name was taken at the first look: another move in this batch may have
            // left it since, and a move that replaces nothing does no harm if it has not.
            if try await mover.rename(move.source, to: move.destination) { return .moved(path: move.destination) }
            return .nameTaken(try await Self.occupant(of: move.destination, sftp: sftp) ?? occupant ?? .other)
        case .keepBoth:
            for name in UploadRequest.numberedNames(for: move.name) {
                let path = RemotePath.appending(name, to: move.directory)
                if try await mover.rename(move.source, to: path) { return .moved(path: path) }
            }
            return .failed(.noFreeName(move.name))
        case .replace:
            // Looked at again, now: another move in this batch may have taken the name, or left it, since
            // the first look, and what is replaced must be what is there.
            let asked = PendingOccupant(of: move.destination, sftp: sftp)
            let occupant = try await asked.kind()
            // Only a file or a link is ever replaced, and only by a file or a link: a folder is neither
            // moved over anything nor moved over.
            if occupant == .directory { return .failed(.destinationIsFolder(move.name)) }
            if occupant != nil, kind == .directory || occupant == .other { return .failed(.cannotReplace(move.name)) }
            // The same replacement an upload makes, with the item itself in place of an uploaded copy: see `publish`.
            let request = UploadRequest(directory: move.directory, name: move.name, conflict: .replace,
                                        partialName: UploadRequest.partialName(for: UUID()), limit: 0)
            // The same look answers the replacement, which is sent on its heels.
            _ = try await publish(move.source, in: move.directory, request: request, atomicReplace: atomicReplace,
                                  hardLinks: false, asked: asked, sftp: sftp)
            return .moved(path: move.destination)
        }
    }

    private nonisolated static func moveError(_ error: Error) -> RemoteMoveError {
        if let upload = error as? RemoteUploadError {
            switch upload {
            case .destinationIsFolder(let name): return .destinationIsFolder(name)
            case .destinationExists(let name): return .cannotReplace(name)
            case .noFreeName(let name): return .noFreeName(name)
            case .destinationMoved: return .locationMoved
            case .invalidName: return .invalidName
            default: return .refused
            }
        }
        switch TreeRemoval.refusal(error) {
        case .gone: return .sourceMissing
        case .denied: return .permissionDenied
        case .failed, .fatal: return .refused
        }
    }
}

// MARK: - Saving an edited file

extension SFTPRemoteFileService: RemoteFileEditing {
    public func saveFile(profile: ConnectionProfile, path: String, contents: Data, expecting: RemoteSaveExpectation,
                         limit: Int) async throws -> RemoteSaveResult {
        guard contents.count <= limit else { throw RemoteSaveError.tooLarge(limit) }
        guard let target = ManagedPath(path) else { throw RemoteFileError.invalidPath }
        let progress = DeadlineExtension(), atomicReplace = replacesWithPosixRename
        return try await manage(profile: profile, progress: progress) { sftp in
            do {
                return try await Self.save(contents, to: target, expecting: expecting, atomicReplace: atomicReplace, sftp: sftp, progress: progress)
            } catch let status as SFTPMessage.Status where status.errorCode == .permissionDenied || status.errorCode == .failure {
                throw RemoteSaveError.refused
            } catch let upload as RemoteUploadError {
                throw upload == .destinationMoved ? RemoteSaveError.locationMoved : RemoteSaveError.refused
            }
        }
    }

    /// Four round trips for a file that fits one window of writes: the look, the hidden file, its bytes
    /// with the second look, and the rename.
    ///
    /// The file is looked at twice, before a byte is sent and again once every byte is there, and takes the
    /// new contents only if it is still the version that was edited both times. A change in the instant
    /// between the second look and the rename is not seen; SFTP offers nothing that compares and replaces
    /// in one step.
    private nonisolated static func save(_ contents: Data, to target: ManagedPath, expecting: RemoteSaveExpectation, atomicReplace: Bool,
                                         sftp: SFTPClient, progress: DeadlineExtension) async throws -> RemoteSaveResult {
        let directory = target.directory, path = target.path
        let resolved = sftp.sendRealPath(atPath: directory)
        let described = sftp.sendLinkAttributes(at: path)
        guard try await resolved.get().utf8.elementsEqual(directory.utf8) else {
            _ = try? await described.get()
            throw RemoteSaveError.locationMoved
        }
        let original: SFTPFileAttributes?
        do { original = try await described.get() }
        catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile { original = nil }
        progress.record()
        if let original {
            if expecting == .absent { throw RemoteSaveError.changed(RemoteFileVersion(attributes: original)) }
            guard entry(name: "", path: path, attributes: original).kind == .file else { throw RemoteSaveError.notRegularFile }
            if case .version(let expected) = expecting, RemoteFileVersion(attributes: original) != expected {
                throw RemoteSaveError.changed(RemoteFileVersion(attributes: original))
            }
            // Replacing the file would get round a mode that says not to write it.
            if let permissions = original.permissions, permissions & 0o222 == 0 { throw RemoteSaveError.readOnly }
        } else if case .version = expecting {
            throw RemoteSaveError.missing
        }

        // Nobody else may read the hidden copy until it has the original's own mode. A file that has gone
        // and is put back stays private to this account: what its mode was is no longer there to ask, and
        // the server's default could show the text to others who could not read it before.
        let partialName = UploadRequest.partialName(for: UUID())
        let partialPath = RemotePath.appending(partialName, to: directory)
        var creation = SFTPFileAttributes()
        creation.permissions = 0o600
        let file: SFTPFile
        do {
            // Exclusive, so the server makes a new file and never follows a name planted there.
            file = try await sftp.sendOpenFile(filePath: partialPath, flags: [.write, .create, .forceCreate], attributes: creation).get()
        } catch let status as SFTPMessage.Status where status.errorCode == .permissionDenied || status.errorCode == .failure {
            // The folder takes no new file. A file this account may still write is rewritten where it is.
            guard let original else { throw RemoteSaveError.refused }
            return try await rewriteInPlace(contents, in: directory, path: path, original: original, sftp: sftp, progress: progress)
        }
        progress.record()
        do {
            // Asked for again ahead of the first byte, in case the server made the file with a mode of its
            // own. Where everyone can read the original anyway that costs no round trip. Where someone
            // can't, or the file had gone and what its mode was is no longer there to ask, no byte is sent
            // until the server has agreed: the text is never in a copy that more people could read than
            // could read the file. If the server will not keep the copy private, the file is rewritten
            // where it is, behind its own mode, and one that had gone is not put back.
            let secluded = file.sendSetAttributes(to: creation)
            if !readableByEveryone(original?.permissions), (try? await secluded.get()) == nil {
                let made = try await file.sendReadAttributes().get()
                if Self.copyIsOpen(made.permissions) {
                    try? await file.close()
                    // A file that had gone has nothing to be rewritten behind, and its text is not put
                    // where others could read it: nothing is sent, and the empty copy goes below.
                    guard let original else { throw RemoteSaveError.notPrivate }
                    // The empty copy goes afterwards: if the folder turns out to lead somewhere else by
                    // then, nothing is removed through it.
                    let rewritten = try await rewriteInPlace(contents, in: directory, path: path, original: original, sftp: sftp, progress: progress)
                    try? await removeIgnoringMissing(partialPath, sftp: sftp)
                    return rewritten
                }
            }
            let writer = PipelinedWriter(file: file, offset: 0, total: UInt64(contents.count),
                                         activity: TransferActivity(receivedBytes: { _ in progress.record() }),
                                         reportInterval: .seconds(3_600), progress: { _ in })
            try await writer.write(contents)
            // Sent behind the last write and answered with it: the original's owner and mode, what the copy
            // then is, the close, and both looks again. The owner goes first: giving a file an owner, even
            // the one it has, clears its set-user-ID and set-group-ID bits, which the mode then puts back.
            var mode = SFTPFileAttributes(), owner = SFTPFileAttributes()
            mode.permissions = original?.permissions.map { $0 & 0o7777 }
            owner.uidgid = original?.uidgid
            let owned = owner.uidgid == nil ? nil : file.sendSetAttributes(to: owner)
            let moded = mode.permissions == nil ? nil : file.sendSetAttributes(to: mode)
            let made = file.sendReadAttributes()
            let closed = file.sendClose()
            let recheck = sftp.sendRealPath(atPath: directory)
            let again = sftp.sendLinkAttributes(at: path)
            try await writer.finish()
            _ = try? await owned?.get() // Only the owner or root can give a file away; judged by what it then is.
            var kept = moded == nil ? true : (try? await moded?.get()) != nil
            let copy = try await made.get()
            // A server may accept a mode and still drop bits of it, as one does for a set-group-ID file
            // whose group this account is not in. The copy must have the mode itself.
            if let wanted = mode.permissions, let has = copy.permissions, has & 0o7777 != wanted { kept = false }
            try await closed.get()
            progress.record()
            guard try await recheck.get().utf8.elementsEqual(directory.utf8) else {
                _ = try? await again.get()
                throw RemoteSaveError.locationMoved
            }
            let current: SFTPFileAttributes?
            do { current = try await again.get() }
            catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile { current = nil }
            guard sameFile(original, current) else {
                throw current == nil ? RemoteSaveError.missing : RemoteSaveError.changed(current.flatMap(RemoteFileVersion.init(attributes:)))
            }
            if let original, !kept || (original.uidgid != nil && copy.uidgid != nil && original.uidgid != copy.uidgid) {
                // A new file here would belong to someone else, or lose the original's mode. Whoever could
                // read or write the file must still be able to, so it keeps its identity and is rewritten.
                try? await removeIgnoringMissing(partialPath, sftp: sftp)
                return try await rewriteInPlace(contents, in: directory, path: path, original: original, sftp: sftp, progress: progress)
            }
            try Task.checkCancellation()
            if expecting == .absent {
                // Standard SFTP rename refuses an occupied destination. POSIX rename replaces it.
                try await sftp.sendRename(at: partialPath, to: path).get()
                return RemoteSaveResult(version: RemoteFileVersion(attributes: copy), replacedAtomically: true)
            }
            let inOneStep = try await replace(path, with: partialPath, partialName: partialName, target: target,
                                              atomicReplace: atomicReplace, sftp: sftp)
            progress.record()
            // The version is the copy's own, read through its handle once every byte was in it. Looking at
            // the name afterwards could find a file someone else has since put there, and take it for ours.
            return RemoteSaveResult(version: RemoteFileVersion(attributes: copy), replacedAtomically: inOneStep)
        } catch {
            try? await file.close()
            // The hidden copy is this save's own, and is not left behind. If the connection has gone, it is;
            // and if the folder now leads somewhere else, nothing is removed through it. A save that
            // stopped before its own look at the folder has it looked at here.
            if error as? RemoteSaveError != .locationMoved,
               (try? await sftp.sendRealPath(atPath: directory).get())?.utf8.elementsEqual(directory.utf8) == true {
                try? await removeIgnoringMissing(partialPath, sftp: sftp)
            }
            throw error
        }
    }

    /// Gives the complete hidden copy the file's name. True when that took one step.
    private nonisolated static func replace(_ path: String, with partialPath: String, partialName: String, target: ManagedPath,
                                            atomicReplace: Bool, sftp: SFTPClient) async throws -> Bool {
        if atomicReplace {
            do {
                try await sftp.sendPosixRename(at: partialPath, to: path).get()
                return true
            } catch let status as SFTPMessage.Status where status.errorCode == .unsupportedOperation {}
        }
        // Without `posix-rename@openssh.com` the old file is moved aside first: see `publish`.
        let request = UploadRequest(directory: target.directory, name: target.name, conflict: .replace, partialName: partialName, limit: 0)
        _ = try await publish(partialPath, in: target.directory, request: request, atomicReplace: false, hardLinks: false, asked: nil, sftp: sftp)
        return false
    }

    /// Writes the new bytes over the old ones in the file itself, then cuts it to the new length. The file
    /// keeps its owner, mode and links. It is not one step: a connection lost part-way leaves some of each,
    /// which is reported as `RemoteSaveError.interrupted` so that it is saved again.
    private nonisolated static func rewriteInPlace(_ contents: Data, in directory: String, path: String, original: SFTPFileAttributes,
                                                   sftp: SFTPClient, progress: DeadlineExtension) async throws -> RemoteSaveResult {
        // Asked with the open and answered just ahead of it: the folder must still be the one that was
        // looked at when the file is opened through it, however long ago that look was.
        let resolved = sftp.sendRealPath(atPath: directory)
        let opening = sftp.sendOpenFile(filePath: path, flags: [.write])
        let canonical = (try? await resolved.get()).map { $0.utf8.elementsEqual(directory.utf8) } ?? false
        let file: SFTPFile
        do { file = try await opening.get() }
        catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile { throw canonical ? RemoteSaveError.missing : RemoteSaveError.locationMoved }
        progress.record()
        guard canonical else {
            try? await file.close()
            throw RemoteSaveError.locationMoved
        }
        do {
            // An open follows a link. What was opened must be the file that was looked at, before it is written.
            guard sameFile(original, try await file.sendReadAttributes().get()) else { throw RemoteSaveError.changed(nil) }
            try Task.checkCancellation()
        } catch {
            try? await file.close()
            throw error
        }
        do {
            let writer = PipelinedWriter(file: file, offset: 0, total: UInt64(contents.count),
                                         activity: TransferActivity(receivedBytes: { _ in progress.record() }),
                                         reportInterval: .seconds(3_600), progress: { _ in })
            try await writer.write(contents)
            let cut = file.sendSetAttributes(to: SFTPFileAttributes(size: UInt64(contents.count)))
            // Read through the handle, as a replaced file's version is: a look at the name after the close
            // could find a file someone else has since put there, and take it for this one.
            let after = file.sendReadAttributes()
            let closed = file.sendClose()
            try await writer.finish()
            try await cut.get()
            try await closed.get()
            progress.record()
            return RemoteSaveResult(version: (try? await after.get()).flatMap(RemoteFileVersion.init(attributes:)), replacedAtomically: false)
        } catch {
            try? await file.close()
            throw RemoteSaveError.interrupted
        }
    }

    /// Whether a file of this mode can be read by its group and by everyone else as well. Only then may
    /// its text be in a copy before the server has confirmed that the copy is private. A mode the server
    /// did not report is taken to be one that keeps somebody out.
    nonisolated static func readableByEveryone(_ permissions: UInt32?) -> Bool {
        permissions.map { $0 & 0o044 == 0o044 } ?? false
    }

    /// Whether a hidden copy the server would not confirm as private can be read by anyone but its
    /// owner. A mode the server did not report is taken to be one that lets somebody in.
    nonisolated static func copyIsOpen(_ permissions: UInt32?) -> Bool {
        permissions.map { $0 & 0o077 != 0 } ?? true
    }

    /// Whether two looks at a name saw the same file in the same state, as far as SFTP v3 can tell.
    private nonisolated static func sameFile(_ first: SFTPFileAttributes?, _ second: SFTPFileAttributes?) -> Bool {
        guard let first, let second else { return first == nil && second == nil }
        return first.size == second.size && first.permissions == second.permissions && first.uidgid == second.uidgid
            && first.accessModificationTime?.modificationTime == second.accessModificationTime?.modificationTime
    }
}

extension SFTPRemoteFileService: RemoteFolderCreating {
    public func createFolder(profile: ConnectionProfile, directory: String, name: String) async throws {
        let path = try ManagedPath.newFolder(in: directory, name: name)
        try await manage(profile: profile) { sftp in
            let actual = try await sftp.sendRealPath(atPath: directory).get()
            guard actual.utf8.elementsEqual(directory.utf8) else { throw RemoteMoveError.locationMoved }
            try Task.checkCancellation()
            // MKDIR is exclusive. Never remove, reuse or replace a conflicting item.
            do { try await sftp.createDirectory(atPath: path) }
            catch let status as SFTPMessage.Status where status.errorCode == .permissionDenied {
                throw RemoteMoveError.permissionDenied
            } catch let status as SFTPMessage.Status where status.errorCode == .failure {
                // SFTP v3 has no "already exists" status. LSTAT also sees a dangling link.
                try Task.checkCancellation()
                do { _ = try await sftp.sendLinkAttributes(at: path).get() }
                catch let lookup as SFTPMessage.Status where !Self.endsConnection(lookup) {
                    throw RemoteFileError.operationFailed("The server couldn’t create the folder. Check write permissions and free space.")
                }
                throw RemoteFileError.operationFailed("An item with this name already exists. Choose another name.")
            }
        }
    }
}

extension SFTPRemoteFileService: RemotePermissionChanging {
    /// SETSTAT follows links. SFTP v3 has no atomic no-follow SETSTAT, so a swap
    /// between the final LSTAT and SETSTAT can redirect the write. Reading back the
    /// mode confirms what the path reports afterwards, not which inode was changed.
    public func setPermissions(profile: ConnectionProfile, entry: RemoteEntry, permissions: UInt32) async throws {
        let target = try entry.permissionTarget()
        try await manage(profile: profile) { sftp in
            guard try await sftp.sendRealPath(atPath: target.directory).get().utf8.elementsEqual(target.directory.utf8),
                  try await sftp.sendRealPath(atPath: target.path).get().utf8.elementsEqual(target.path.utf8)
            else { throw RemoteMoveError.locationMoved }
            try await Self.changePermissions(of: entry, to: permissions) { mode in
                var change = SFTPFileAttributes.none
                change.permissions = mode
                try await sftp.setAttributes(at: target.path, to: change)
            } lstat: {
                let attributes = try await sftp.sendLinkAttributes(at: target.path).get()
                return Self.entry(name: target.name, path: target.path, attributes: attributes)
            }
        }
    }

    static func changePermissions(of entry: RemoteEntry, to permissions: UInt32,
                                  setstat: (UInt32) async throws -> Void, lstat: () async throws -> RemoteEntry) async throws {
        let mode = try await entry.checkedPermissions(permissions, current: lstat())
        try Task.checkCancellation()
        try await setstat(mode)
        // Even a successful SETSTAT may silently clear setuid/setgid or ignore access bits.
        guard let after = try? await lstat(), after.kind == entry.kind, after.path.utf8.elementsEqual(entry.path.utf8) else {
            throw PermissionVerificationError(expected: mode, actual: nil)
        }
        guard after.permissions == mode else {
            throw PermissionVerificationError(expected: mode, actual: after.permissions)
        }
    }
}
