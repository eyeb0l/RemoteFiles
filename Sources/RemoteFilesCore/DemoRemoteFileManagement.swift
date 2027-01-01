import Foundation

/// Demo's deletions, moves and saved edits change only what `DemoUploads` remembers for this run of the app.
extension DemoRemoteFileService: RemoteFileManaging, RemoteFileEditing {
    public func deleteItems(profile: ConnectionProfile, items: [RemoteDeleteItem],
                            progress: @escaping RemoteDeleteProgressHandler) async throws -> RemoteDeleteOutcome {
        var outcome = RemoteDeleteOutcome()
        for item in items {
            let path = item.path
            guard let target = ManagedPath(path) else { throw RemoteFileError.invalidPath }
            let folder = try await listDirectory(profile: profile, path: target.directory)
            guard let entry = folder.entries.first(where: { $0.path.utf8.elementsEqual(path.utf8) }) else { continue }
            guard entry.kind == item.kind else {
                outcome.failed += 1; outcome.failures.append(.init(path: path, reason: .changed))
                continue
            }
            // A folder counts what it holds, in a few steps, so that Demo shows the progress a large one would.
            var inside = 0
            if entry.kind == .directory { inside = (try? await listDirectory(profile: profile, path: path).entries.count) ?? 0 }
            for step in 1...4 where inside > 0 {
                if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: min(delayNanoseconds, 60_000_000)) }
                try Task.checkCancellation()
                progress(RemoteDeleteProgress(removed: outcome.removed + inside * step / 4))
            }
            try Task.checkCancellation()
            await DemoUploads.shared.remove(path)
            outcome.removed += inside + 1
            progress(RemoteDeleteProgress(removed: outcome.removed))
        }
        return outcome
    }

    public func moveItems(profile: ConnectionProfile, moves: [RemoteMove]) async throws -> [RemoteMoveResult] {
        var results: [RemoteMoveResult] = []
        for move in moves {
            try Task.checkCancellation()
            results.append(try await self.move(move, profile: profile))
        }
        return results
    }

    private func move(_ move: RemoteMove, profile: ConnectionProfile) async throws -> RemoteMoveResult {
        if let refusal = move.refusal { return .failed(refusal) }
        if move.isUnchanged { return .moved(path: move.source) }
        guard let source = ManagedPath(move.source) else { return .failed(.sourceMissing) }
        let from = try await listDirectory(profile: profile, path: source.directory)
        guard let entry = from.entries.first(where: { $0.path.utf8.elementsEqual(move.source.utf8) }) else { return .failed(.sourceMissing) }
        let into = try await listDirectory(profile: profile, path: move.directory)
        let taken = Dictionary(into.entries.map { ($0.name, $0.kind) }, uniquingKeysWith: { first, _ in first })
        var name = move.name
        if let occupant = taken[name] {
            switch move.conflict {
            case .fail: return .nameTaken(occupant)
            case .keepBoth:
                guard let free = UploadRequest.numberedNames(for: name).first(where: { taken[$0] == nil }) else { return .failed(.noFreeName(name)) }
                name = free
            case .replace:
                if occupant == .directory { return .failed(.destinationIsFolder(name)) }
                if entry.kind == .directory || occupant == .other { return .failed(.cannotReplace(name)) }
            }
        }
        let destination = RemotePath.appending(name, to: move.directory)
        if entry.kind == .directory {
            await DemoUploads.shared.moveFolder(move.source, to: destination)
        } else {
            // A link moves as a link; a file takes its bytes with it, so that it still opens under a new name.
            let bytes = entry.kind == .file ? try? await readFile(profile: profile, path: move.source, limit: DemoUploads.keptBytes) : nil
            let moved = RemoteEntry(name: name, path: destination, kind: entry.kind, size: entry.size, modifiedAt: entry.modifiedAt, link: entry.link, permissions: entry.permissions)
            await DemoUploads.shared.remove(move.source)
            await DemoUploads.shared.store(moved, bytes: bytes)
            if let mode = entry.permissions { await DemoUploads.shared.setMode(mode, at: destination) }
        }
        return .moved(path: destination)
    }

    /// What a save is checked against in Demo, so that its editor is held to the check a server's is: the
    /// size of the bytes a read gives, and when they were saved, or one fixed moment for a sample that
    /// never has been.
    func demoVersion(of path: String, bytes: Data) async -> RemoteFileVersion? {
        let saved = await DemoUploads.shared.entry(at: path)?.modifiedAt
        return RemoteFileVersion(size: UInt64(bytes.count), modifiedAt: saved ?? Date(timeIntervalSince1970: 0))
    }
    /// Always the bytes, with their version.
    public func readFileIfChanged(profile: ConnectionProfile, path: String, allowedRoot: String?, limit: Int,
                                  since: RemoteFileVersion?) async throws -> RemoteFileRead {
        let bytes: Data
        if let allowedRoot { bytes = try await readDocumentFile(profile: profile, path: path, allowedRoot: allowedRoot, limit: limit) }
        else { bytes = try await readFile(profile: profile, path: path, limit: limit) }
        return .contents(bytes, await demoVersion(of: path, bytes: bytes))
    }

    public func saveFile(profile: ConnectionProfile, path: String, contents: Data, expecting: RemoteSaveExpectation,
                         limit: Int) async throws -> RemoteSaveResult {
        guard contents.count <= limit else { throw RemoteSaveError.tooLarge(limit) }
        guard let target = ManagedPath(path) else { throw RemoteFileError.invalidPath }
        let folder = try await listDirectory(profile: profile, path: target.directory)
        let existing = folder.entries.first { $0.path.utf8.elementsEqual(path.utf8) }
        if let existing, existing.kind != .file { throw RemoteSaveError.notRegularFile }
        if existing == nil, case .version = expecting { throw RemoteSaveError.missing }
        if existing != nil, expecting == .absent { throw RemoteSaveError.changed(nil) }
        if existing != nil, case .version(let expected) = expecting {
            let current = await demoVersion(of: path, bytes: try await readFile(profile: profile, path: path, limit: .max))
            if current != expected { throw RemoteSaveError.changed(current) }
        }
        try Task.checkCancellation()
        // Whole seconds, as a server keeps them.
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let entry = RemoteEntry(name: target.name, path: path, kind: .file, size: UInt64(contents.count), modifiedAt: now)
        if expecting == .absent { try await DemoUploads.shared.createFile(entry, bytes: contents) }
        else { await DemoUploads.shared.store(entry, bytes: contents) }
        return RemoteSaveResult(version: RemoteFileVersion(size: UInt64(contents.count), modifiedAt: now), replacedAtomically: true)
    }
}

extension DemoRemoteFileService: RemoteFolderCreating {
    public func createFolder(profile: ConnectionProfile, directory: String, name: String) async throws {
        let path = try ManagedPath.newFolder(in: directory, name: name)
        let parent = try await listDirectory(profile: profile, path: directory)
        guard !parent.entries.contains(where: { $0.path.utf8.elementsEqual(path.utf8) }) else { throw RemoteMoveError.refused }
        try Task.checkCancellation()
        try await DemoUploads.shared.createFolder(path)
    }
}

extension DemoRemoteFileService: RemotePermissionChanging {
    public func setPermissions(profile: ConnectionProfile, entry: RemoteEntry, permissions: UInt32) async throws {
        let target = try entry.permissionTarget()
        // Walk the real Demo hierarchy so a sample path through a link can't name another folder.
        let parent = try await resolveEntry(profile: profile, path: target.directory)
        guard parent.kind == .directory, parent.path.utf8.elementsEqual(target.directory.utf8) else { throw RemoteMoveError.locationMoved }
        let listing = try await listDirectory(profile: profile, path: target.directory)
        guard let current = listing.entries.first(where: { $0.path.utf8.elementsEqual(target.path.utf8) }) else {
            throw RemoteFileError.notFound
        }
        let mode = try entry.checkedPermissions(permissions, current: current)
        try Task.checkCancellation()
        await DemoUploads.shared.setMode(mode, at: target.path)
    }
}
