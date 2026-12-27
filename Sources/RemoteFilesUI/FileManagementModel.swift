#if os(iOS)
import SwiftUI
import UIKit
import RemoteFilesCore

/// What deleting, moving, renaming and saving on servers are doing in this window, and what they changed.
@MainActor @Observable final class FileActivity {
    /// The one deletion under way. Another waits its turn in the interface: two would compete for one server.
    struct Deletion: Equatable, Identifiable {
        let id: UUID
        let connectionID: UUID
        /// The folder the items were chosen in.
        let folder: String
        /// The name of the one item chosen, or nil for several.
        let name: String?
        let count: Int
        /// What was chosen, which its folder leaves out of its rows until the deletion ends. Told apart by
        /// their bytes, as a server tells them: two names may differ only in how an accent is written.
        let paths: Set<RemotePathKey>
        var cancelling = false
    }
    struct Failure: Identifiable, Equatable {
        let id = UUID()
        let title: String
        let message: String
    }
    private(set) var deletion: Deletion?
    /// Kept apart from `deletion`: a view that only needs to know one is running isn't then drawn again
    /// each time the count moves.
    private(set) var progress = RemoteDeleteProgress()
    /// What has just finished, said for a few seconds.
    private(set) var notice: String?
    /// What went wrong, until it has been read.
    var failure: Failure?
    /// Counts the changes made to each folder, so one on screen lists itself again. Used only by a window
    /// that has no transfer queue to share the count through.
    private var changes: [String: Int] = [:]
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// Everything asked of a server that is still under way, and of which server, so that leaving the app
    /// can wait for it and disconnecting can stop it.
    @ObservationIgnored private var running: [UUID: (connection: UUID, task: Task<Void, Never>)] = [:]
    /// What was stopped because the app left the foreground, which nobody asked for: it is said in a way
    /// that is still there when the app returns.
    @ObservationIgnored private var left: Set<UUID> = []
    /// What the last move or rename took out of a folder, until the folder on screen has shown it.
    @ObservationIgnored private var departed: (key: String, moves: [(from: String, to: String)])?

    nonisolated init() {}

    private static func key(_ id: UUID, _ path: String) -> String { id.uuidString + "|" + path }
    func changeCount(_ id: UUID, path: String) -> Int { changes[Self.key(id, path), default: 0] }
    func noteChange(_ id: UUID, path: String) { changes[Self.key(id, path), default: 0] += 1 }

    /// Recorded before the folder is told it changed, so that it can show the move at once and leave the
    /// listing that follows to confirm it.
    func noteMoved(_ id: UUID, from folder: String, _ moves: [(from: String, to: String)]) {
        if moves.isEmpty { departed = nil } else { departed = (key: Self.key(id, folder), moves: moves) }
    }
    /// What has just moved out of `path` or been renamed in it. Given once.
    func takeMoved(_ id: UUID, path: String) -> [(from: String, to: String)] {
        guard let departed, departed.key == Self.key(id, path) else { return [] }
        self.departed = nil
        return departed.moves
    }

    func say(_ message: String) {
        notice = message
        UIAccessibility.post(notification: .announcement, argument: message)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    fileprivate func begin(_ deletion: Deletion) {
        self.deletion = deletion; progress = RemoteDeleteProgress()
        noticeTask?.cancel(); notice = nil
    }
    fileprivate func report(_ value: RemoteDeleteProgress, for id: UUID) {
        guard deletion?.id == id, value != progress else { return }
        progress = value
    }
    fileprivate func end(_ id: UUID) {
        guard deletion?.id == id else { return }
        deletion = nil
    }
    func cancelDeletion() {
        guard let deletion, !deletion.cancelling else { return }
        self.deletion?.cancelling = true
        running[deletion.id]?.task.cancel()
    }
    /// Stops what is under way on one server, or on all of them: its connection is about to be closed on
    /// purpose, which is not a failure to report.
    func stop(connection: UUID? = nil) {
        if let deletion, connection == nil || deletion.connectionID == connection { cancelDeletion() }
        for work in running.values where connection == nil || work.connection == connection { work.task.cancel() }
    }

    /// Runs `work` in a task this window owns: the view that asked may go, and the work still finishes and
    /// is accounted for.
    @discardableResult fileprivate func run(_ id: UUID = UUID(), on connection: UUID,
                                            _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let task = Task { [weak self] in
            await work()
            self?.running[id] = nil
        }
        running[id] = (connection, task)
        return task
    }

    /// Called as the app leaves the foreground, before its connections close. What is under way gets a
    /// few seconds to finish, which a save and all but the largest deletions need; what is left is then
    /// stopped, and says so when the app returns.
    func settle(within limit: Duration = .seconds(5)) async {
        guard !running.isEmpty else { return }
        let ids = Set(running.keys), tasks = running.values.map(\.task)
        var assertion = UIBackgroundTaskIdentifier.invalid
        assertion = UIApplication.shared.beginBackgroundTask(withName: "Finish file changes") {
            MainActor.assumeIsolated { self.left.formUnion(ids); for task in tasks { task.cancel() } }
        }
        let timeout = Task {
            try? await Task.sleep(for: limit)
            if !Task.isCancelled { left.formUnion(ids); for task in tasks { task.cancel() } }
        }
        for task in tasks { await task.value }
        timeout.cancel()
        left.subtract(ids)
        if assertion != .invalid { UIApplication.shared.endBackgroundTask(assertion) }
    }
    /// Whether this work was stopped by the app leaving the foreground, not by a Cancel or a Disconnect.
    func wasLeft(_ id: UUID) -> Bool { left.contains(id) }
    static let leftExplanation = "The app left the foreground before this finished."
}

/// What a move or rename did, for the view that asked to finish the job: ask about taken names, say what failed.
struct MoveOutcome {
    var moved: [(from: String, to: String)] = []
    /// Items whose names the destination already holds. Nothing was done to them.
    var taken: [RemoteEntry] = []
    var failures: [(entry: RemoteEntry, error: RemoteMoveError)] = []
    /// Why the whole move stopped, when it did: a lost connection, say.
    var stopped: String?
    /// The window has already been told why, and the view that asked has nothing to add.
    var said = false
}

extension AppModel {
    // MARK: Deleting

    /// Deletes what was chosen in `folder`, and everything inside any folder among it. Returns at once: the
    /// work runs on, shows its progress in `files`, and reports there when it ends.
    func deleteItems(_ entries: [RemoteEntry], in folder: String, profile: ConnectionProfile) {
        guard canManageFiles, let manager = fileManager, files.deletion == nil, !entries.isEmpty else { return }
        let id = UUID(), paths = entries.map(\.path), startedInDemo = demo
        // Each goes as what the folder showed it to be: the name is left alone if it holds something else by then.
        let items = entries.map { RemoteDeleteItem(path: $0.path, kind: $0.kind) }
        let name = entries.count == 1 ? RemotePath.displayName(entries[0].name) : nil
        files.begin(.init(id: id, connectionID: profile.id, folder: folder, name: name, count: entries.count,
                          paths: Set(paths.map(RemotePathKey.init))))
        // What is being deleted is not shown, opened or prefetched again, whether or not all of it goes.
        itemsChanged(on: profile.id, in: [], gone: paths)
        let files = files
        files.run(id, on: profile.id) { [weak self] in
            let relay = DeleteProgressRelay { [weak files] value in files?.report(value, for: id) }
            var outcome: RemoteDeleteOutcome?, stopped: Error?
            do { outcome = try await manager.deleteItems(profile: profile, items: items) { relay.send($0) } }
            catch { stopped = error }
            let last = relay.finish()
            guard let self, self.demo == startedInDemo else { files.end(id); return }
            self.itemsChanged(on: profile.id, in: [folder], gone: paths)
            files.end(id)
            if let outcome {
                if outcome.isComplete {
                    await self.updateSavedLocations(on: profile.id, gone: paths)
                    files.say(Self.deletedNotice(name: name, removed: outcome.removed))
                } else {
                    // What did go takes what was remembered of it too, where it is known which that was.
                    let removed = Self.removedWhole(paths, outcome)
                    if !removed.isEmpty { await self.updateSavedLocations(on: profile.id, gone: removed) }
                    files.failure = Self.deleteFailure(outcome, name: name)
                }
            } else if let stopped {
                // The count is what the server had answered for. A removal it was asked for and never
                // answered may have happened too, so the rest is left to the folder, listed again.
                let removed = last.removed
                let done = removed == 0 ? "No deletion was confirmed. Check the folder for what is left."
                    : removed == 1 ? "One item was deleted for certain. Check the folder for the rest."
                    : "\(removed.formatted()) items were deleted for certain. Check the folder for the rest."
                if files.wasLeft(id) {
                    // A notice shown for a few seconds would be gone before anyone was back to read it.
                    files.failure = .init(title: "Deleting stopped", message: "\(FileActivity.leftExplanation) \(done)")
                } else if stopped is CancellationError || Task.isCancelled {
                    files.say(removed == 0 ? "Deleting stopped" : "Deleting stopped · \(removed.formatted()) deleted")
                } else {
                    self.handle(stopped, profile: profile)
                    if self.sheet == nil { files.failure = .init(title: "Deleting stopped", message: "\(stopped.localizedDescription) \(done)") }
                }
            }
        }
    }

    /// The chosen paths a deletion that refused something still removed whole: those with no refusal at or
    /// under them. None when more was refused than the outcome lists, since which is then not known.
    static func removedWhole(_ chosen: [String], _ outcome: RemoteDeleteOutcome) -> [String] {
        guard outcome.failed == outcome.failures.count else { return [] }
        var kept = Set<RemotePathKey>()
        for failure in outcome.failures { for place in RemotePath.selfAndAncestors(of: failure.path) { kept.insert(RemotePathKey(place)) } }
        return chosen.filter { !kept.contains(RemotePathKey($0)) }
    }

    static func deletedNotice(name: String?, removed: Int) -> String {
        if let name { return removed > 1 ? "Deleted “\(name)” · \(removed.formatted()) items" : "Deleted “\(name)”" }
        return removed == 1 ? "Deleted 1 item" : "Deleted \(removed.formatted()) items"
    }

    static func deleteFailure(_ outcome: RemoteDeleteOutcome, name: String?) -> FileActivity.Failure {
        let title = outcome.removed == 0 ? (name.map { "Couldn’t delete “\($0)”" } ?? "Couldn’t delete these items") : "Some items weren’t deleted"
        var parts: [String] = []
        if outcome.removed > 0 {
            parts.append(outcome.removed == 1 ? "One item was deleted." : "\(outcome.removed.formatted()) items were deleted.")
        }
        func names(_ reason: RemoteDeleteFailure.Reason) -> String? {
            let found = outcome.failures.filter { $0.reason == reason }.map { "“\(RemotePath.displayName(RemotePath.name(of: $0.path)))”" }
            guard !found.isEmpty else { return nil }
            return found.prefix(3).joined(separator: ", ") + (found.count > 3 ? " and \(found.count - 3) more" : "")
        }
        if let denied = names(.permissionDenied) { parts.append("This account isn’t allowed to delete \(denied).") }
        if let changed = names(.changed) { parts.append("\(changed) is no longer what this folder showed, so it was left alone. Refresh and look again.") }
        if let moved = names(.moved) { parts.append("\(moved) now leads somewhere else, so nothing in it was touched.") }
        if let other = names(.other) { parts.append("The server refused to delete \(other).") }
        // A folder is left when something in it was: said only when nothing above already explains it.
        if parts.count == (outcome.removed > 0 ? 1 : 0), let left = names(.notEmpty) {
            parts.append("\(left) still holds something. It may have been added to while it was being deleted.")
        }
        if outcome.failed > outcome.failures.count {
            parts.append("\(outcome.failed.formatted()) names couldn’t be removed in all.")
        }
        return .init(title: title, message: parts.joined(separator: " "))
    }

    /// `completion` is always called, so that the view that asked can offer New Folder again.
    func createFolder(profile: ConnectionProfile, directory: String, name: String, completion: @escaping (String?) -> Void) {
        guard canManageFiles, let manager = fileManager as? any RemoteFolderCreating,
              self.profile(profile.id) == profile else { completion("Open this connection again and retry."); return }
        let revision = sessionRevision
        files.run(on: profile.id) { [weak self] in
            do {
                try Task.checkCancellation()
                try await manager.createFolder(profile: profile, directory: directory, name: name)
                // It exists now, whatever has happened to the session since.
                self?.itemsChanged(on: profile.id, in: [directory])
                completion(nil)
            } catch {
                guard let self, self.sessionRevision == revision else {
                    completion("The connection closed before the folder was confirmed. Check whether it was made.")
                    return
                }
                if self.isSecurityError(error) { self.handle(error, profile: profile) }
                completion(error.localizedDescription)
            }
        }
    }

    // MARK: Moving and renaming

    /// Moves what was chosen in `folder` into `directory`, or with `name` renames the one item chosen. The
    /// work is this window's own, so it finishes and is accounted for even if the view that asked has gone.
    /// `conflict` answers, for each item, what to do if its name is taken there; unanswered, it is left.
    func moveItems(_ entries: [RemoteEntry], from folder: String, to directory: String, profile: ConnectionProfile,
                   named name: String? = nil, conflict: (RemoteEntry) -> UploadConflictPolicy = { _ in .fail }) async -> MoveOutcome {
        guard canManageFiles, let manager = fileManager, !entries.isEmpty else { return MoveOutcome(stopped: "The connection is busy. Try again.") }
        let moves = entries.map { RemoteMove(source: $0.path, directory: directory, name: name ?? $0.name, conflict: conflict($0)) }
        let startedInDemo = demo
        var outcome = MoveOutcome()
        let id = UUID()
        await files.run(id, on: profile.id) { [weak self] in
            let results: [RemoteMoveResult]
            do { results = try await manager.moveItems(profile: profile, moves: moves) }
            catch {
                guard let self, self.demo == startedInDemo else { return }
                var cause = error
                if let interruption = error as? RemoteMoveInterruption {
                    // What the server had answered before it stopped did move, and is followed as such.
                    cause = interruption.underlying
                    for (entry, result) in zip(entries, interruption.results) {
                        if case .moved(let path)? = result, !path.utf8.elementsEqual(entry.path.utf8) { outcome.moved.append((entry.path, path)) }
                    }
                }
                // Others may have moved unanswered, so both folders are listed again.
                if !outcome.moved.isEmpty { self.files.noteMoved(profile.id, from: folder, outcome.moved) }
                self.itemsChanged(on: profile.id, in: [folder, directory], gone: outcome.moved.map(\.from))
                if !outcome.moved.isEmpty { await self.updateSavedLocations(on: profile.id, gone: [], moved: outcome.moved) }
                if !(cause is CancellationError) { self.handle(cause, profile: profile) }
                outcome.stopped = cause.localizedDescription
                if self.files.wasLeft(id) {
                    // The sheet that asked has been closed by then, so it is said by the window itself.
                    // As for a deletion: what the server answered for is certain, and no more is.
                    let moved = outcome.moved.count, renaming = entries.count == 1 && name != nil
                    let done = renaming ? (moved == 1 ? "The name was changed." : "The new name was not confirmed. Check the folder for which it has.")
                        : moved == 0 ? "No move was confirmed. Check both folders."
                        : moved == 1 ? "One item was moved for certain. Check both folders for the rest."
                        : "\(moved.formatted()) items were moved for certain. Check both folders for the rest."
                    outcome.stopped = FileActivity.leftExplanation
                    self.files.failure = .init(title: renaming ? "Renaming stopped" : "Moving stopped",
                                               message: "\(FileActivity.leftExplanation) \(done)")
                    outcome.said = true
                }
                return
            }
            for (entry, result) in zip(entries, results) {
                switch result {
                case .moved(let path): if !path.utf8.elementsEqual(entry.path.utf8) { outcome.moved.append((entry.path, path)) }
                case .nameTaken: outcome.taken.append(entry)
                case .failed(let error): outcome.failures.append((entry, error))
                }
            }
            guard let self, self.demo == startedInDemo, !outcome.moved.isEmpty else { return }
            self.files.noteMoved(profile.id, from: folder, outcome.moved)
            self.itemsChanged(on: profile.id, in: [folder, directory], gone: outcome.moved.map(\.from))
            await self.updateSavedLocations(on: profile.id, gone: [], moved: outcome.moved)
        }.value
        return outcome
    }

    /// What to say of the items a move left where they were. `moved` is how many did go, said first so
    /// that the count of what failed is not taken for the whole of what happened.
    static func moveFailure(_ failures: [(entry: RemoteEntry, error: RemoteMoveError)], renaming: Bool, moved: Int = 0,
                            taken: [RemoteEntry] = []) -> FileActivity.Failure? {
        let done = moved == 0 ? "" : moved == 1 ? "One item was moved. " : "\(moved.formatted()) items were moved. "
        // A name taken after the folder was looked at: nothing was asked about it, so nothing was done to it.
        let late = taken.isEmpty ? "" : taken.count == 1 ? "“\(RemotePath.displayName(taken[0].name))” is already there now."
            : "\(taken.count.formatted()) names are already there now."
        guard let first = failures.first else {
            guard let item = taken.first else { return nil }
            return .init(title: taken.count == 1 ? "Couldn’t move “\(RemotePath.displayName(item.name))”" : "\(taken.count.formatted()) items weren’t moved",
                         message: done + late)
        }
        let name = RemotePath.displayName(first.entry.name)
        let verb = renaming ? "rename" : "move"
        if failures.count == 1, taken.isEmpty {
            return .init(title: "Couldn’t \(verb) “\(name)”", message: done + first.error.localizedDescription)
        }
        // One sentence for each different reason, most common first.
        var counts: [(error: RemoteMoveError, count: Int)] = []
        for failure in failures {
            if let index = counts.firstIndex(where: { $0.error == failure.error }) { counts[index].count += 1 }
            else { counts.append((failure.error, 1)) }
        }
        let reasons = counts.sorted { $0.count > $1.count }.prefix(3).map { $0.error.localizedDescription }
        return .init(title: "\((failures.count + taken.count).formatted()) items weren’t moved",
                     message: done + (reasons + (late.isEmpty ? [] : [late])).joined(separator: " "))
    }

    // MARK: Unsaved edits kept on this device

    /// Keeps, removes and moves drafts one after another, in the order asked: one kept just before a save
    /// must not outlive the removal that follows the save, and a look for one waits for both. Each is
    /// given the time to reach the disk, since the app leaving the foreground is when most are asked for.
    func afterEarlierDraftWork(_ work: @escaping @Sendable () async -> Void) {
        let earlier = draftWork, time = BackgroundTime("Keep unsaved edits")
        draftWork = Task {
            await earlier?.value
            await work()
            time.end()
        }
    }

    // MARK: Saving an edited file

    /// Saves an edited file, and has its folder and what is remembered of it follow.
    func saveFile(profile: ConnectionProfile, path: String, contents: Data, expecting: RemoteSaveExpectation) async throws -> RemoteSaveResult {
        guard canEditFiles, let editor = fileEditor else { throw RemoteFileError.unavailable("The connection is paused. Try again once the app is back in front.") }
        let startedInDemo = demo
        var result: Result<RemoteSaveResult, Error> = .failure(CancellationError())
        await files.run(on: profile.id) { [weak self] in
            do {
                let saved = try await editor.saveFile(profile: profile, path: path, contents: contents, expecting: expecting,
                                                      limit: DocumentPolicy.previewByteLimit)
                result = .success(saved)
                guard let self, self.demo == startedInDemo else { return }
                self.itemsChanged(on: profile.id, in: [RemotePath.parent(of: path)])
            } catch {
                result = .failure(error)
                guard let self, self.demo == startedInDemo else { return }
                // A save cut off part-way may have changed the file, or left it as it was.
                self.itemsChanged(on: profile.id, in: [RemotePath.parent(of: path)])
            }
        }.value
        return try result.get()
    }
}

/// Time to finish something once the app has left the foreground, given back when it is done or when
/// the system says there is no more.
@MainActor final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid
    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id); id = .invalid
    }
}

/// Carries a deletion's progress, reported from the connection's own threads, to the main actor: the newest
/// count each time the main actor has a moment, and never a queue of them. Counts only grow, and two
/// threads can report out of order, the older count after the newer: the largest of each is kept.
final class DeleteProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = RemoteDeleteProgress()
    private var scheduled = false, finished = false
    private let deliver: @MainActor (RemoteDeleteProgress) -> Void
    init(deliver: @escaping @MainActor (RemoteDeleteProgress) -> Void) { self.deliver = deliver }
    func send(_ value: RemoteDeleteProgress) {
        lock.lock()
        latest = RemoteDeleteProgress(removed: max(latest.removed, value.removed), failed: max(latest.failed, value.failed))
        let start = !scheduled && !finished
        if start { scheduled = true }
        lock.unlock()
        guard start else { return }
        Task { @MainActor in
            let (value, live) = self.lock.withLock { () -> (RemoteDeleteProgress, Bool) in
                self.scheduled = false
                return (self.latest, !self.finished)
            }
            if live { self.deliver(value) }
        }
    }
    /// Stops deliveries, and gives the last count reported.
    func finish() -> RemoteDeleteProgress {
        lock.withLock { finished = true; return latest }
    }
}
#endif
