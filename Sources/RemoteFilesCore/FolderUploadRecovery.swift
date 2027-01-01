import Citadel
import Darwin
import Foundation
import NIOCore

enum FolderPublicationResult: Equatable, Sendable {
    case identical, absent, conflict
}

/// How many members of a review to check together. A server may answer one
/// request at a time, and a slow route carries one file after another. Each
/// file has 60 seconds to receive its first byte, so allow only as many as
/// would take ten seconds in turn. Removals get a third of that. Cancelling
/// closes the connection after five seconds, and no REMOVE may still be queued
/// by then. Both limits at most double after a group that proved them, since
/// files checked earlier can have been far cheaper.
struct FolderReviewWindow {
    private(set) var width = 1
    /// A server can turn slow just as the widest group starts. At two seconds
    /// for each OPEN the last of 16 waits for 32 seconds, but the last of 32
    /// would wait for over 60.
    private var most = 16
    private var bytes: UInt64
    private let requests: Int

    init(removing: Bool) {
        // A REMOVE carries no file bytes, so it has none to measure.
        bytes = removing ? 1 << 20 : 64 << 10
        requests = removing ? 1 : 3
    }

    /// A file larger than the byte limit has a turn of its own.
    func next(_ waiting: ArraySlice<FolderMember>) -> ArraySlice<FolderMember> {
        var room = bytes, count = 0
        for member in waiting.prefix(width) {
            let size = member.size ?? 0
            guard size <= room else { break }
            room -= size
            count += 1
        }
        return waiting.prefix(max(1, count))
    }

    /// Count only files checked to the end, and time all of each check. Any of
    /// its requests may be the slow one, and a check cut short proves nothing.
    /// A file with two names has two checks, one after the other.
    mutating func finished(files: Int, checks: Int, bytes read: UInt64, in elapsed: Duration) {
        guard checks > 0 else { return }
        width = min(most, max(width, 2 * files), serialProbeLimit(elapsed: elapsed, requests: requests * checks))
        if elapsed > .seconds(10) { bytes = max(1 << 10, bytes / 2) }
        else if read >= bytes / 2 { bytes = min(1 << 20, 2 * bytes) }
    }

    /// The server or this device may allow fewer open files than this.
    mutating func refused(_ count: Int) {
        most = max(1, count / 2)
        width = min(width, most)
    }
}

extension FolderSFTPService {
    static let maximumReviewMembers = 160

    /// Only for the previously journalled attempts the person agreed to check.
    /// A write intent permits checking a private prefix only. A publication
    /// intent permits checking both complete names, regardless of their writer.
    /// The caller keeps the entire cohort in doubt until this method returns.
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult] {
        try Task.checkCancellation()
        guard !members.isEmpty else { return [:] }
        guard job.direction == .upload, !job.sealing, locations.directory.lastPathComponent == job.id.uuidString,
              let root = directories[Data()] else { throw FolderTransferFailure.invalid }
        try job.validate()
        try locations.validateContainer()
        let plan = try Self.plan(members, root: root, directories: directories)
        let conflicts = Dictionary(uniqueKeysWithValues: members.map { ($0.id, FolderPublicationResult.conflict) })
        do {
            let before = try await observe(plan, root: root)
            let verified = try await together(members.filter { before.files[$0.id] != nil }, removing: false) { member, turn in
                guard let pair = before.files[member.id] else { throw Mismatch.changed }
                let stamp = try LocalStamp(member, in: locations)
                let final = RemotePath.appending(member.path, to: job.remotePath)
                var checks = 0
                for (path, file) in [(final, pair.final), (Self.partial(member, beside: final), pair.part)] {
                    guard let file else { continue }
                    try await compare(path, file, against: locations.file(member), stamp: stamp, turn: turn)
                    checks += 1
                }
                return (stamp, checks)
            }

            // Keep the first observations. A new stable file at the same path
            // must not inherit a comparison made against its predecessor.
            let after = try await observe(plan, root: root)
            guard before.markers == after.markers else { return conflicts }
            let agreed = members.filter { verified[$0.id] != nil && after.files[$0.id] == before.files[$0.id] }
            let expected = try await together(agreed, removing: true) { member, turn in
                guard let stamp = verified[member.id], var pair = after.files[member.id],
                      try LocalStamp(member, in: locations) == stamp else { throw Mismatch.changed }
                guard pair.part != nil else { return (pair, 0) }
                try await removeVerifiedPart(member, pair: pair, stamp: stamp, in: locations, directories: directories,
                                             markers: after.markers, turn: turn)
                pair.part = nil
                return (pair, 1)
            }
            // A lost REMOVE reply throws. A later consented pass then observes
            // the names afresh, including an already removed temporary name.
            let removed = expected.contains { after.files[$0.key] != $0.value }
            let last = removed ? try await observe(plan, root: root) : after
            guard last.markers == before.markers else { return conflicts }
            var results = conflicts
            for member in members {
                try Task.checkCancellation()
                guard let pair = expected[member.id], last.files[member.id] == pair,
                      let stamp = verified[member.id] else { continue }
                do {
                    guard try LocalStamp(member, in: locations) == stamp else { continue }
                    if pair.final == nil { results[member.id] = .absent }
                    else if member.state != .writing { results[member.id] = .identical }
                } catch where Self.disagrees(error) { continue }
            }
            try Task.checkCancellation()
            return results
        } catch where Self.disagrees(error) {
            try Task.checkCancellation()
            return conflicts
        }
    }

    /// A mismatch is evidence of a conflict. A timeout, permission error or
    /// unknown protocol failure must instead abort the pass, never imply absence.
    private enum Mismatch: Error { case changed }

    private static func disagrees(_ error: Error) -> Bool {
        switch error {
        case Mismatch.changed, FolderTransferFailure.conflict, RemoteMoveError.locationMoved,
             RemoteDocumentLinkError.outsideConnection, RemoteFileError.notFound, RemoteFileError.unsupportedFile,
             RemoteUploadError.sourceChanged, RemoteUploadError.sourceUnavailable:
            return true
        default: return false
        }
    }

    /// Too many files were open, here or perhaps on the server. That says
    /// nothing about this one, and no REMOVE has been sent for it.
    private static func lacksRoom(_ error: Error) -> Bool {
        if let local = error as? POSIXError { return local.code == .EMFILE || local.code == .ENFILE }
        return error is CopyOpenRefused
    }

    /// What one member needs to know of those checked beside it.
    private struct Turn: Sendable {
        let alone: Bool
        /// Set when another has failed or the review is cancelled. Send nothing new.
        let stop = LockedFlag()
        struct Stopped: Error {}

        func check() throws { if stop.isSet { throw Stopped() } }
    }

    /// Runs one stage of a review and returns the members that passed it. A
    /// mismatch leaves out its own member only. After any other error nothing
    /// new starts, and what was sent is answered before the error is thrown.
    private func together<T: Sendable>(_ members: [FolderMember], removing: Bool,
        check: @escaping @Sendable (FolderMember, Turn) async throws -> (value: T, checks: Int)) async throws -> [UUID: T] {
        var results = [UUID: T](), window = FolderReviewWindow(removing: removing), waiting = members[...]
        while !waiting.isEmpty {
            try Task.checkCancellation()
            let group = window.next(waiting), turn = Turn(alone: group.count == 1)
            waiting = waiting.dropFirst(group.count)
            var files = 0, checks = 0, bytes: UInt64 = 0, refused = [FolderMember](), failure: Error?
            let start = ContinuousClock.now
            await withTaskCancellationHandler {
                await withTaskGroup(of: (FolderMember, Result<(value: T, checks: Int), Error>).self) { tasks in
                    for member in group {
                        tasks.addTask {
                            do { return (member, .success(try await check(member, turn))) }
                            catch {
                                if !Self.disagrees(error), turn.alone || !Self.lacksRoom(error) { turn.stop.set() }
                                return (member, .failure(error))
                            }
                        }
                    }
                    for await (member, result) in tasks {
                        switch result {
                        case .success(let passed):
                            results[member.id] = passed.value
                            guard passed.checks > 0 else { continue }
                            files += 1
                            checks += passed.checks
                            bytes += member.size ?? 0
                        case .failure(let error) where !turn.alone && Self.lacksRoom(error): refused.append(member)
                        case .failure(let error) where error is Turn.Stopped || Self.disagrees(error): break
                        case .failure(let error): failure = failure ?? error
                        }
                    }
                }
            } onCancel: { turn.stop.set() }
            try Task.checkCancellation()
            if let failure { throw failure }
            window.finished(files: files, checks: checks, bytes: bytes, in: start.duration(to: .now))
            if !refused.isEmpty {
                // Try again with fewer files open, until one refused on its
                // own ends the review.
                window.refused(group.count)
                waiting = refused + waiting
            }
        }
        return results
    }

    private struct Branch {
        var children: [Data: UUID] = [:]
        var files: [FolderMember] = []
    }

    /// Store each edge once. A 160-member cohort can share a 100,000-entry
    /// directory. Neither the number of passes nor retained names scale with its width.
    private static func plan(_ members: [FolderMember], root: UUID,
                             directories: [Data: UUID]) throws -> [UUID: Branch] {
        guard members.count <= maximumReviewMembers else { throw FolderTransferFailure.invalid }
        var branches = [root: Branch()]
        var names = Set<Data>(), ids = Set<UUID>()
        var remaining = UInt64(DownloadManager.maximumStoredBytes)
        var scan = FolderUploadStaging.Scan()
        for member in members {
            try Task.checkCancellation()
            guard member.kind == .file, member.path.utf8.count <= 4096,
                  let size = member.size, size <= UInt64(DownloadManager.maximumFileBytes), size <= remaining,
                  ids.insert(member.id).inserted, names.insert(Data(member.path.utf8)).inserted,
                  directories[Data(member.path.utf8)] == nil else { throw FolderTransferFailure.invalid }
            remaining -= size
            let components = RemotePath.components(of: member.path, omittingEmpty: false)
            guard let leaf = components.last, components.count <= 65 else { throw FolderTransferFailure.invalid }
            var parent = root, relative = ""
            for component in components.dropLast() {
                relative = try scan.visit(String(component), in: relative)
                guard let child = directories[Data(relative.utf8)] else { throw FolderTransferFailure.invalid }
                let key = Data(component.utf8)
                if let known = branches[parent]?.children[key] {
                    guard known == child else { throw FolderTransferFailure.invalid }
                } else {
                    guard branches[child] == nil else { throw FolderTransferFailure.invalid }
                    branches[parent]?.children[key] = child
                    branches[child] = Branch()
                }
                parent = child
            }
            _ = try scan.visit(String(leaf), in: relative)
            branches[parent]?.files.append(member)
        }
        guard ids.isDisjoint(with: branches.keys) else { throw FolderTransferFailure.invalid }
        return branches
    }

    private static func partial(_ member: FolderMember, beside final: String) -> String {
        RemotePath.appending(UploadRequest.partialName(for: member.id), to: RemotePath.parent(of: final))
    }

    private static func markerName(_ id: UUID) -> String { UploadRequest.partialName(for: id) + ".folder" }

    private func select(_ names: Set<Data>, in path: String, root: String) async throws -> [Data: RemoteEntry] {
        try await host.selectForUploadRecovery(profile: job.profile, path: path, canonicalRoot: root, names: names)
    }

    private struct Pair: Equatable, Sendable {
        let final: RemoteStamp?
        var part: RemoteStamp?
    }

    /// Do not retain a full absolute path for every ancestor in a deep tree.
    /// Each pass already required its exact spelling under the recorded parent.
    private struct Marker: Equatable, Sendable {
        let size: UInt64?
        let modifiedAt: Date?

        func matches(_ attributes: SFTPFileAttributes?) -> Bool {
            guard let attributes, (attributes.permissions ?? 0) & 0o170000 == 0o040000 else { return false }
            return (size == nil || attributes.size == size) &&
                (modifiedAt == nil || attributes.accessModificationTime?.modificationTime == modifiedAt)
        }
    }

    private struct Observation {
        var markers: [UUID: Marker] = [:]
        var files: [UUID: Pair] = [:]
    }

    /// READDIR checks the actual spelling, including the root and the hidden names.
    /// LSTAT also has to agree, since a folding server may resolve an unlisted alias.
    private func observe(_ plan: [UUID: Branch], root: UUID) async throws -> Observation {
        let container = RemotePath.parent(of: job.remotePath), rootName = Data(job.name.utf8)
        let top = try await select([rootName], in: container, root: container)
        guard top[rootName]?.kind == .directory else { throw Mismatch.changed }
        var result = Observation()
        var pending = [(root, job.remotePath)]
        while let (id, path) = pending.popLast() {
            try Task.checkCancellation()
            guard let branch = plan[id], try await confirm(path, id: id) else { throw Mismatch.changed }
            let marker = Data(Self.markerName(id).utf8)
            var wanted = Set(branch.children.keys)
            wanted.insert(marker)
            for file in branch.files {
                wanted.insert(Data(RemotePath.name(of: file.path).utf8))
                wanted.insert(Data(UploadRequest.partialName(for: file.id).utf8))
            }
            let names = try await select(wanted, in: path, root: job.remotePath)
            guard let entry = names[marker], entry.kind == .directory else { throw Mismatch.changed }
            try await host.enumerateForTransfer(profile: job.profile, path: entry.path,
                                                canonicalRoot: job.remotePath) { rows in
                guard rows.isEmpty else { throw Mismatch.changed }
            }
            result.markers[id] = Marker(size: entry.size, modifiedAt: entry.modifiedAt)
            for (key, child) in branch.children {
                guard let folder = names[key], folder.kind == .directory else { throw Mismatch.changed }
                pending.append((child, folder.path))
            }
            for start in stride(from: 0, to: branch.files.count, by: 32) {
                try Task.checkCancellation()
                let batch = branch.files[start...].prefix(32)
                let paths = batch.flatMap { member in
                    let final = RemotePath.appending(member.path, to: job.remotePath)
                    return [final, Self.partial(member, beside: final)]
                }
                let attributes = try await host.manage(profile: job.profile) { sftp in
                    try await Self.attributes(paths, on: sftp)
                }
                for (index, member) in batch.enumerated() {
                    let first = index * 2
                    func observed(_ i: Int, allowingPrefix: Bool = false) throws -> RemoteStamp? {
                        let name = Data(RemotePath.name(of: paths[i]).utf8)
                        return try RemoteStamp.observe(names[name], attributes[i], size: member.size,
                                                       allowingPrefix: allowingPrefix)
                    }
                    do {
                        let final = try observed(first)
                        // Check this on every pass, before reading either file.
                        // The review for a write never covered an existing final.
                        let writing = member.state == .writing
                        guard !writing || final == nil else { continue }
                        let part = try observed(first + 1, allowingPrefix: writing)
                        result.files[member.id] = Pair(final: final, part: part)
                    } catch Mismatch.changed { continue }
                }
            }
        }
        try Task.checkCancellation()
        return result
    }

    private static func attributes(_ paths: [String], on sftp: SFTPClient) async throws -> [SFTPFileAttributes?] {
        try Task.checkCancellation()
        let requests = paths.map { sftp.sendLinkAttributes(at: $0) }
        guard let first = requests.first else { return [] }
        let replies = try await EventLoopFuture.whenAllComplete(requests, on: first.eventLoop).get()
        try Task.checkCancellation()
        return try replies.map { reply in
            do { return try reply.get() }
            catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile { return nil }
        }
    }

    private struct RemoteStamp: Equatable, Sendable {
        let listing: RemoteEntry
        let version: TransferSourceVersion
        let permissions: UInt32
        let owner: SFTPFileAttributes.UserGroupId?

        static func observe(_ listing: RemoteEntry?, _ attributes: SFTPFileAttributes?, size: UInt64?,
                            allowingPrefix: Bool = false) throws -> RemoteStamp? {
            if listing == nil, attributes == nil { return nil }
            guard let listing, listing.kind == .file, let attributes, let mode = attributes.permissions,
                  mode & 0o170000 == 0o100000, let length = attributes.size, let size,
                  length == size || (allowingPrefix && length < size),
                  let date = attributes.accessModificationTime?.modificationTime,
                  listing.size == nil || listing.size == length,
                  listing.modifiedAt == nil || listing.modifiedAt == date else { throw Mismatch.changed }
            return RemoteStamp(listing: listing, version: .init(size: length, modifiedAt: date),
                               permissions: mode, owner: attributes.uidgid)
        }
    }

    /// The upload journal uses whole seconds. Also pin the private inode and
    /// subsecond modification and change times for the duration of this pass.
    struct LocalStamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds, nanos, changedSeconds, changedNanos: Int

        init(_ member: FolderMember, in locations: FolderLocal) throws {
            try self.init(locations.validateSource(member))
            // Derive the journal version from the same inode snapshot as the
            // comparison stamp, rounding exactly as staging does.
            let modified = Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000)
            guard let size = member.size, UInt64(exactly: self.size) == size,
                  let date = member.modifiedAt, date.timeIntervalSince1970 == modified.timeIntervalSince1970.rounded(.down),
                  member.versionSize == nil || member.versionSize == size,
                  member.versionDate == nil || member.versionDate == date
            else { throw RemoteUploadError.sourceChanged }
        }

        init(_ info: stat) throws {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw RemoteUploadError.sourceChanged }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }

        func check(_ file: FileHandle) throws {
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0, try LocalStamp(info) == self else {
                throw RemoteUploadError.sourceChanged
            }
        }
    }

    private actor Comparison {
        let file: FileHandle

        init(_ url: URL, stamp: LocalStamp) throws {
            let handle = try FolderUploadPath(url).openFile()
            try stamp.check(handle)
            file = handle
        }

        func accept(_ bytes: Data) throws {
            var remaining = bytes[...]
            while !remaining.isEmpty {
                try Task.checkCancellation()
                guard let chunk = try file.read(upToCount: remaining.count), !chunk.isEmpty,
                      remaining.prefix(chunk.count) == chunk else { throw Mismatch.changed }
                remaining = remaining.dropFirst(chunk.count)
            }
        }

        func finish(_ stamp: LocalStamp, compared length: UInt64) throws {
            // The remote EOF has already been probed. The staged file can
            // legitimately have more bytes after a verified write prefix.
            guard length <= UInt64(stamp.size), try file.offset() == length else { throw Mismatch.changed }
            if length == UInt64(stamp.size), try file.read(upToCount: 1)?.isEmpty == false { throw Mismatch.changed }
            try stamp.check(file)
            try file.close()
        }
    }

    private func compare(_ path: String, _ observed: RemoteStamp, against url: URL, stamp: LocalStamp,
                         turn: Turn) async throws {
        try turn.check()
        let reader = try Comparison(url, stamp: stamp)
        // streamFile checks canonical paths, FSTAT before and after, an EOF
        // probe even at size zero, and CLOSE. Compare with the remote version
        // observed in this pass, since setting upload times is only best effort.
        try await CopyHandleAdmission.$preparing.withValue(turn.alone ? nil : path) {
            try await host.streamFile(profile: job.profile, path: path, canonicalRoot: job.remotePath,
                                      from: 0, expecting: observed.version, batch: batch) { bytes in
                try await reader.accept(bytes)
            }
        }
        try await reader.finish(stamp, compared: observed.version.size)
    }

    /// SFTP v3 has no conditional REMOVE. Recheck the chain and both names
    /// immediately before the one authorised change. A concurrent swap after
    /// those checks cannot be ruled out. Never open a temporary name for writing.
    private func removeVerifiedPart(_ member: FolderMember, pair: Pair, stamp: LocalStamp, in locations: FolderLocal,
                                    directories: [Data: UUID], markers: [UUID: Marker], turn: Turn) async throws {
        guard let part = pair.part else { throw Mismatch.changed }
        let final = RemotePath.appending(member.path, to: job.remotePath)
        let temporary = Self.partial(member, beside: final)
        var chain = [String](), expected = [Marker]()
        var relative = ""
        for component in [""] + RemotePath.components(of: member.path).dropLast().map(String.init) {
            relative = relative.isEmpty ? component : relative + "/" + component
            guard let id = directories[Data(relative.utf8)], let marker = markers[id] else {
                throw FolderTransferFailure.invalid
            }
            let path = relative.isEmpty ? job.remotePath : RemotePath.appending(relative, to: job.remotePath)
            chain.append(path)
            chain.append(RemotePath.appending(Self.markerName(id), to: path))
            expected.append(marker)
        }
        let paths = [final, temporary] + chain
        // Unlike a browsing request, a cancelled mutation must drain before
        // the caller can start a new attempt.
        try await host.manage(profile: job.profile, batch: batch) { [expected] sftp in
            try turn.check()
            let canonical = try await sftp.sendRealPath(atPath: temporary).get()
            guard canonical.utf8.elementsEqual(temporary.utf8) else { throw Mismatch.changed }
            let current = try await Self.attributes(paths, on: sftp)
            for (index, marker) in expected.enumerated() {
                let folder = 2 + 2 * index
                guard (current[folder]?.permissions ?? 0) & 0o170000 == 0o040000,
                      marker.matches(current[folder + 1]) else { throw Mismatch.changed }
            }
            guard try RemoteStamp.observe(pair.final?.listing, current[0], size: member.size) == pair.final,
                  try RemoteStamp.observe(part.listing, current[1], size: part.version.size) == part,
                  try LocalStamp(member, in: locations) == stamp else { throw Mismatch.changed }
            try turn.check()
            try await sftp.remove(at: temporary)
        }
    }
}
