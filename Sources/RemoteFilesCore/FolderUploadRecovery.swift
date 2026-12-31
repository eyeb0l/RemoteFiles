import Citadel
import Darwin
import Foundation
import NIOCore

enum FolderPublicationResult: Equatable, Sendable {
    case identical, absent, conflict
}

extension FolderSFTPService {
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
            var verified = [UUID: LocalStamp]()
            for member in members {
                try Task.checkCancellation()
                guard let pair = before.files[member.id] else { continue }
                do {
                    let stamp = try LocalStamp(member, in: locations)
                    let final = RemotePath.appending(member.path, to: job.remotePath)
                    if let file = pair.final {
                        try await compare(final, file, against: locations.file(member), stamp: stamp)
                    }
                    if let part = pair.part {
                        try await compare(Self.partial(member, beside: final), part, against: locations.file(member), stamp: stamp)
                    }
                    verified[member.id] = stamp
                } catch where Self.disagrees(error) { continue }
            }

            // Keep the first observations. A new stable file at the same path
            // must not inherit a comparison made against its predecessor.
            let after = try await observe(plan, root: root)
            guard before.markers == after.markers else { return conflicts }
            var expected = [UUID: Pair]()
            var removed = false
            for member in members {
                try Task.checkCancellation()
                guard let stamp = verified[member.id], var pair = before.files[member.id],
                      after.files[member.id] == pair else { continue }
                do {
                    guard try LocalStamp(member, in: locations) == stamp else { continue }
                    if pair.part != nil {
                        try await removeVerifiedPart(member, pair: pair, stamp: stamp, in: locations,
                                                     directories: directories, markers: after.markers)
                        pair.part = nil
                        removed = true
                    }
                    expected[member.id] = pair
                } catch where Self.disagrees(error) { continue }
            }
            // A lost REMOVE reply throws. A later consented pass then observes
            // the names afresh, including an already removed temporary name.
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

    private struct Branch {
        var children: [Data: UUID] = [:]
        var files: [FolderMember] = []
    }

    /// Store each edge once. A 160-member cohort can share a 100,000-entry
    /// directory. Neither the number of passes nor retained names scale with its width.
    private static func plan(_ members: [FolderMember], root: UUID,
                             directories: [Data: UUID]) throws -> [UUID: Branch] {
        guard members.count <= 160 else { throw FolderTransferFailure.invalid }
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

    private actor Selection {
        let wanted: Set<Data>
        var found: [Data: RemoteEntry] = [:]

        init(_ wanted: Set<Data>) { self.wanted = wanted }

        func accept(_ page: [RemoteEntry]) throws {
            try Task.checkCancellation()
            for entry in page {
                let key = Data(entry.name.utf8)
                guard wanted.contains(key) else { continue }
                guard found.updateValue(entry, forKey: key) == nil else { throw Mismatch.changed }
            }
        }
    }

    private func select(_ names: Set<Data>, in path: String, root: String) async throws -> [Data: RemoteEntry] {
        let selection = Selection(names)
        try await host.enumerateForTransfer(profile: job.profile, path: path, canonicalRoot: root) {
            try await selection.accept($0)
        }
        return await selection.found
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
            try locations.validateSource(member)
            var info = stat()
            guard lstat(locations.file(member).path, &info) == 0 else { throw RemoteUploadError.sourceUnavailable }
            try self.init(info)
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
            // Use the same system aliases as staging, without resolving any
            // symlinks inside the private tree between validation and OPEN.
            var path = url.path
            if path.utf8.starts(with: "/var/".utf8) || path.utf8.starts(with: "/tmp/".utf8) { path = "/private" + path }
            let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
            guard fd >= 0 else { throw RemoteUploadError.sourceUnavailable }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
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

    private func compare(_ path: String, _ observed: RemoteStamp, against url: URL, stamp: LocalStamp) async throws {
        try Task.checkCancellation()
        let reader = try Comparison(url, stamp: stamp)
        // streamFile checks canonical paths, FSTAT before and after, an EOF
        // probe even at size zero, and CLOSE. Compare with the remote version
        // observed in this pass, since setting upload times is only best effort.
        try await host.streamFile(profile: job.profile, path: path, canonicalRoot: job.remotePath,
                                  from: 0, expecting: observed.version) { bytes in
            try await reader.accept(bytes)
        }
        try await reader.finish(stamp, compared: observed.version.size)
    }

    /// SFTP v3 has no conditional REMOVE. Recheck the chain and both names
    /// immediately before the one authorised change. A concurrent swap after
    /// those checks cannot be ruled out. Never open a temporary name for writing.
    private func removeVerifiedPart(_ member: FolderMember, pair: Pair, stamp: LocalStamp, in locations: FolderLocal,
                                    directories: [Data: UUID], markers: [UUID: Marker]) async throws {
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
        // Unlike a browsing request, a cancelled mutation must drain its
        // channel before the caller can start a new attempt.
        try await host.manageOnOwnChannel(profile: job.profile) { [expected] sftp, _ in
            try Task.checkCancellation()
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
            try Task.checkCancellation()
            try await sftp.remove(at: temporary)
            try Task.checkCancellation()
        }
    }
}
