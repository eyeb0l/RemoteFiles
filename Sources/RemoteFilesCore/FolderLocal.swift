import Darwin
import Foundation

/// All working files are confined to one app-private UUID, outside the exported tree.
/// A server name is never used as a journal name, temporary name or cleanup target.
struct FolderLocal: Sendable {
    let directory: URL
    let ledger: URL
    let contents: URL
    let payload: URL
    let partials: URL

    init(root: URL, job: FolderTransfer) {
        directory = root.appendingPathComponent(job.id.uuidString, isDirectory: true)
        ledger = directory.appendingPathComponent("Ledger", isDirectory: true)
        contents = directory.appendingPathComponent("Contents", isDirectory: true)
        payload = contents.appendingPathComponent(job.name, isDirectory: true)
        partials = directory.appendingPathComponent("Partials", isDirectory: true)
    }

    static func requireDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw FolderTransferFailure.invalid
        }
    }

    private static func create(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else { throw systemFailure() }
        try FileManager.default.protect(url)
    }

    func create() throws {
        try Self.create(directory)
        try Self.create(contents)
        try Self.create(partials)
    }

    func validateContainer() throws {
        try Self.requireDirectory(directory)
        try Self.requireDirectory(contents)
        try Self.requireDirectory(partials)
    }

    func remove() throws {
        if try Self.holdsDirectory(directory) { try Self.removeTree(directory) }
    }

    /// Delete a finished upload's staged files. The ledger stays with the row until Remove.
    func releaseCopy() throws {
        guard try Self.holdsDirectory(directory) else { return }
        for part in [contents, partials] where try Self.holdsDirectory(part) { try Self.removeTree(part) }
    }

    /// False if an earlier attempt already removed it. Anything but a real directory is refused.
    private static func holdsDirectory(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw systemFailure()
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw FolderTransferFailure.invalid }
        return true
    }

    /// Foundation refuses paths beyond PATH_MAX, which a staged copy can have. Work from open
    /// folders and never follow a link. Nested folders move up to the top and are emptied there,
    /// so a deep copy can't use up the open files a running transfer needs.
    private static func removeTree(_ url: URL) throws {
        let top = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard top >= 0 else { throw systemFailure() }
        defer { close(top) }
        try removeEntries(of: top) { name in
            let folder = openat(top, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else { throw systemFailure() }
            defer { close(folder) }
            try removeEntries(of: folder) { nested in
                guard renameatx_np(folder, nested, top, UUID().uuidString, UInt32(RENAME_EXCL)) == 0 else { throw systemFailure() }
            }
            guard unlinkat(top, name, AT_REMOVEDIR) == 0 else { throw systemFailure() }
        }
        guard rmdir(url.path) == 0 else { throw systemFailure() }
    }

    /// Unlink every file and link. `folder` must take each folder away.
    private static func removeEntries(of directory: Int32, folder: (UnsafePointer<CChar>) throws -> Void) throws {
        let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw systemFailure() }
        guard let stream = fdopendir(fd) else {
            let error = systemFailure()
            close(fd)
            throw error
        }
        defer { closedir(stream) }
        // Removing names while reading can hide others. Read again until none are left.
        var found = true
        while found {
            found = false
            rewinddir(stream)
            while true {
                errno = 0
                guard let item = readdir(stream) else {
                    if errno != 0 { throw systemFailure() }
                    break
                }
                let name = UnsafeRawPointer(item.pointer(to: \.d_name)!).assumingMemoryBound(to: CChar.self)
                if strcmp(name, ".") == 0 || strcmp(name, "..") == 0 { continue }
                found = true
                if item.pointee.d_type == UInt8(DT_DIR) { try folder(name) }
                else if unlinkat(directory, name, 0) != 0 { throw systemFailure() }
            }
        }
    }

    func file(_ member: FolderMember) -> URL {
        payload.appendingPathComponent(member.path, isDirectory: member.kind == .directory)
    }

    func partial(_ member: FolderMember) -> URL {
        partials.appendingPathComponent(member.id.uuidString, isDirectory: member.kind == .directory)
    }

    /// A case- or normalisation-insensitive lookup alone cannot prove which name won. Ask
    /// Darwin for the stored leaf bytes without following a link or scanning a wide parent.
    private static func entry(_ name: String, in parent: Int32) throws -> stat? {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw systemFailure()
        }
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_NAME)
        try withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 4) { buffer in
            guard getattrlistat(parent, name, &attributes, buffer.baseAddress, buffer.count, UInt(FSOPT_NOFOLLOW)) == 0
            else { throw systemFailure() }
            // The name reference follows the length word. Its offset is relative to itself.
            let length = Int(buffer.load(as: UInt32.self))
            let header = MemoryLayout<UInt32>.size
            guard length >= header + MemoryLayout<attrreference_t>.size, length <= buffer.count
            else { throw FolderTransferFailure.conflict }
            let reference = buffer.load(fromByteOffset: header, as: attrreference_t.self)
            let start = header + Int(reference.attr_dataoffset)
            let end = start + Int(reference.attr_length) - 1
            guard start >= header + MemoryLayout<attrreference_t>.size, end >= start, end < length,
                  buffer[end] == 0, buffer[start..<end].elementsEqual(name.utf8)
            else { throw FolderTransferFailure.conflict }
        }
        return info
    }

    private static func isPrivateDirectory(_ info: stat, on device: dev_t) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o7777 == 0o700 &&
            info.st_uid == geteuid() && info.st_dev == device && info.st_ino != 0
    }

    private func withJob<T>(_ body: (Int32, dev_t) throws -> T) throws -> T {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw Self.systemFailure() }
        defer { close(root) }
        var job = stat()
        guard fstat(root, &job) == 0, Self.isPrivateDirectory(job, on: job.st_dev)
        else { throw FolderTransferFailure.conflict }
        return try body(root, job.st_dev)
    }

    private func withPartials<T>(_ body: (Int32, dev_t) throws -> T) throws -> T {
        try withJob { root, device in
            guard let saved = try Self.entry(partials.lastPathComponent, in: root),
                  Self.isPrivateDirectory(saved, on: device) else { throw FolderTransferFailure.conflict }
            let store = openat(root, partials.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard store >= 0 else { throw Self.systemFailure() }
            defer { close(store) }
            var current = stat()
            guard fstat(store, &current) == 0, Self.isPrivateDirectory(current, on: device),
                  current.st_ino == saved.st_ino else { throw FolderTransferFailure.conflict }
            return try body(store, device)
        }
    }

    /// Only an empty, exact UUID directory in the verified private store can survive a
    /// termination between mkdir and its first identity checkpoint. Never empty it ourselves.
    private static func emptyDirectory(_ name: String, in store: Int32, on device: dev_t) throws -> UInt64 {
        let fd = openat(store, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw systemFailure() }
        guard let stream = fdopendir(fd) else {
            let error = systemFailure()
            close(fd)
            throw error
        }
        defer { closedir(stream) }
        var held = stat()
        guard fstat(dirfd(stream), &held) == 0, isPrivateDirectory(held, on: device)
        else { throw FolderTransferFailure.conflict }
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw systemFailure() }
                break
            }
            let count = item.pointee.d_namlen
            guard item.pointee.d_name.0 == 46, count == 1 || (count == 2 && item.pointee.d_name.1 == 46)
            else { throw FolderTransferFailure.conflict }
        }
        guard let saved = try entry(name, in: store), isPrivateDirectory(saved, on: device),
              saved.st_ino == held.st_ino else { throw FolderTransferFailure.conflict }
        return held.st_ino
    }

    /// Do not create the payload name until the ledger has committed this inode.
    func stageDirectory(_ member: FolderMember) throws -> UInt64 {
        guard member.kind == .directory else { throw FolderTransferFailure.invalid }
        if let identity = member.versionSize { return identity }
        return try withPartials { store, device in
            let name = member.id.uuidString
            guard mkdirat(store, name, 0o700) == 0 || errno == EEXIST else { throw Self.systemFailure() }
            let identity = try Self.emptyDirectory(name, in: store, on: device)
            try FileManager.default.protect(partial(member))
            return identity
        }
    }

    /// Only expected identities are cached. Every use opens the live path
    /// from the top and checks the descriptors it will actually use.
    struct DownloadParent {
        let device: dev_t
        let directories: [UInt64]
    }

    func downloadParent(of member: FolderMember, in ledger: FolderLedger) throws -> DownloadParent {
        var job = stat()
        guard lstat(directory.path, &job) == 0, Self.isPrivateDirectory(job, on: job.st_dev)
        else { throw FolderTransferFailure.conflict }
        var identities: [UInt64] = []
        if !member.path.isEmpty {
            func append(_ path: String) throws {
                guard let folder = try ledger.member(path: path), folder.kind == .directory,
                      let inode = folder.versionSize, inode != 0 else { throw FolderTransferFailure.invalid }
                identities.append(inode)
            }
            try append("")
            // Use the original UTF-8 prefixes, including on a case-insensitive volume.
            let name = member.path.utf8
            for index in name.indices where name[index] == 0x2f {
                try append(String(decoding: name[..<index], as: UTF8.self))
            }
        }
        return DownloadParent(device: job.st_dev, directories: identities)
    }

    /// Replay either side of the exclusive rename. A completed listing must already have
    /// its published directory. No other final name, including an empty one, is adopted.
    func publishDirectory(_ member: FolderMember, parent expected: DownloadParent) throws {
        guard member.kind == .directory, let identity = member.versionSize else { throw FolderTransferFailure.invalid }
        try withPartials { store, device in
            try withParent(of: member, checking: expected) { parent, name in
                let source = member.id.uuidString
                if let final = try Self.entry(name, in: parent) {
                    guard Self.isPrivateDirectory(final, on: device), final.st_ino == identity,
                          try Self.entry(source, in: store) == nil else { throw FolderTransferFailure.conflict }
                    return
                }
                guard member.state != .complete,
                      try Self.emptyDirectory(source, in: store, on: device) == identity
                else { throw FolderTransferFailure.conflict }
                guard renameatx_np(store, source, parent, name, UInt32(RENAME_EXCL)) == 0 else { throw Self.systemFailure() }
                guard let final = try Self.entry(name, in: parent), Self.isPrivateDirectory(final, on: device),
                      final.st_ino == identity else { throw FolderTransferFailure.conflict }
            }
        }
    }

    /// Walk the *private* ancestors without following symlinks. Relative paths
    /// were checked on insertion and readback by FolderLedger.
    private func withParent<T>(of member: FolderMember, checking expected: DownloadParent? = nil,
                               _ body: (Int32, String) throws -> T) throws -> T {
        var fd: Int32
        if expected == nil {
            // Uploads also reject a link above Contents, as the sender does.
            fd = try FolderUploadPath(contents).openDirectory()
        } else {
            fd = open(contents.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Self.systemFailure() }
        }
        defer { close(fd) }
        if member.path.isEmpty {
            guard expected?.directories.isEmpty == true else { throw FolderTransferFailure.invalid }
            var container = stat()
            guard fstat(fd, &container) == 0, let expected, Self.isPrivateDirectory(container, on: expected.device)
            else { throw FolderTransferFailure.conflict }
            return try body(fd, payload.lastPathComponent)
        }
        var depth = 0
        func descend(_ name: String) throws {
            let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw Self.systemFailure() }
            close(fd)
            fd = next
            if let expected {
                var info = stat()
                guard depth < expected.directories.count, fstat(fd, &info) == 0,
                      Self.isPrivateDirectory(info, on: expected.device), info.st_ino == expected.directories[depth]
                else { throw FolderTransferFailure.conflict }
                depth += 1
            }
        }
        try descend(payload.lastPathComponent)
        let components = RemotePath.components(of: member.path)
        guard let leaf = components.last else { throw FolderTransferFailure.invalid }
        for name in components.dropLast() { try descend(String(name)) }
        if let expected, depth != expected.directories.count { throw FolderTransferFailure.invalid }
        return try body(fd, String(leaf))
    }

    /// Recovery must stamp the same no-follow observation, without reopening
    /// the full absolute path through Foundation or lstat.
    @discardableResult
    func validateSource(_ member: FolderMember) throws -> stat {
        try withParent(of: member) { parent, name in
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  UInt64(exactly: info.st_size) == member.size else { throw RemoteUploadError.sourceChanged }
            return info
        }
    }

    /// SFTP v3 dates are whole seconds in a UInt32. Servers without a usable time send zero
    /// or all ones, so keep the time of saving for those, as for no date at all.
    private static func setModificationDate(_ date: Date?, on file: URL) throws {
        guard let date, let seconds = UInt32(exactly: date.timeIntervalSince1970),
              seconds > 0, seconds < .max else { return }
        let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: Int(seconds), tv_nsec: 0)]
        guard utimensat(AT_FDCWD, file.path, times, AT_SYMLINK_NOFOLLOW) == 0 else { throw systemFailure() }
    }

    /// linkat is an exclusive, atomic publication on the same private volume.
    /// The private name survives until the ledger commits. After a crash, only
    /// the exact same inode under *both* names proves an earlier publication.
    /// The private alias is removed before export, never returned to the user.
    /// Both names share the date, so the final one never exists without it.
    func published(_ member: FolderMember, publish: Bool, date: Date? = nil,
                   parent expected: DownloadParent) throws -> UInt64? {
        let temporary = partial(member)
        return try withParent(of: member, checking: expected) { parent, name in
            var saved = stat()
            if lstat(temporary.path, &saved) != 0 {
                if !publish && errno == ENOENT { return nil }
                throw Self.systemFailure()
            }
            guard saved.st_mode & S_IFMT == S_IFREG, let size = UInt64(exactly: saved.st_size) else {
                throw FolderTransferFailure.invalid
            }
            if publish {
                guard saved.st_nlink == 1, member.size == nil || member.size == size else { throw FolderTransferFailure.conflict }
                try FileManager.default.protect(temporary)
                try Self.setModificationDate(date, on: temporary)
                guard linkat(AT_FDCWD, temporary.path, parent, name, 0) == 0 else { throw Self.systemFailure() }
                return size
            }
            if saved.st_nlink == 1 { return nil }
            guard saved.st_nlink == 2, let final = try Self.entry(name, in: parent),
                  final.st_mode & S_IFMT == S_IFREG, final.st_nlink == 2, final.st_size == saved.st_size,
                  final.st_ino == saved.st_ino, final.st_dev == saved.st_dev,
                  member.size == nil || member.size == size else { throw FolderTransferFailure.conflict }
            return size
        }
    }

    /// A rejected version has no publication. Never remove a link pair, a
    /// replacement directory or a name outside the verified private store.
    func discardChangedPartial(_ member: FolderMember) throws {
        guard member.kind == .file, member.state == .started || member.state == .failed
        else { throw FolderTransferFailure.invalid }
        try withPartials { store, device in
            let key = member.id.uuidString
            guard let saved = try Self.entry(key, in: store) else { return }
            guard saved.st_mode & S_IFMT == S_IFREG, saved.st_dev == device,
                  saved.st_uid == geteuid(), saved.st_nlink == 1 else { throw FolderTransferFailure.conflict }
            guard unlinkat(store, key, 0) == 0 else { throw Self.systemFailure() }
        }
    }

    /// Only needed if both SQLite and the private unlink failed. Put this
    /// empty marker outside both directories, keyed solely by the journal UUID.
    func markChangedPartial(_ member: FolderMember) throws {
        try withJob { root, device in
            let key = "Changed-" + member.id.uuidString
            guard mkdirat(root, key, 0o700) == 0 || errno == EEXIST else { throw Self.systemFailure() }
            _ = try Self.emptyDirectory(key, in: root, on: device)
        }
    }

    /// Staging restores the listed version before OPEN. Finish any outstanding
    /// removal first, or a second interruption could re-authorise the old bytes.
    func finishChangedPartial(_ member: FolderMember) throws {
        try withJob { root, device in
            let key = "Changed-" + member.id.uuidString
            let marker = try Self.entry(key, in: root)
            guard member.versionSize == nil || marker != nil else { return }
            if let marker, !Self.isPrivateDirectory(marker, on: device) { throw FolderTransferFailure.conflict }
            try discardChangedPartial(member)
            if marker != nil, unlinkat(root, key, AT_REMOVEDIR) != 0 { throw Self.systemFailure() }
        }
    }

    func releasePartial(_ member: FolderMember, parent expected: DownloadParent) throws {
        guard member.kind == .file, member.state == .complete else { throw FolderTransferFailure.invalid }
        // A completion row alone cannot authorise deleting the last copy. Require fresh evidence
        // even if another run already removed the UUID, since paging skips completed files.
        try withPartials { store, device in
            try withParent(of: member, checking: expected) { parent, name in
                guard member.size == member.bytes, let final = try Self.entry(name, in: parent),
                      final.st_mode & S_IFMT == S_IFREG, final.st_dev == device,
                      UInt64(exactly: final.st_size) == member.bytes else { throw FolderTransferFailure.conflict }
                let key = member.id.uuidString
                guard let saved = try Self.entry(key, in: store) else {
                    guard final.st_nlink == 1 else { throw FolderTransferFailure.conflict }
                    return
                }
                guard saved.st_mode & S_IFMT == S_IFREG, saved.st_nlink == 2, final.st_nlink == 2,
                      saved.st_size == final.st_size, saved.st_dev == final.st_dev, saved.st_ino == final.st_ino
                else { throw FolderTransferFailure.conflict }
                guard unlinkat(store, key, 0) == 0 else { throw Self.systemFailure() }
            }
        }
    }

    private static func systemFailure() -> Error {
        let code = errno
        if code == EEXIST { return FolderTransferFailure.conflict }
        if code == ENOSPC || code == EDQUOT { return FolderTransferFailure.space }
        return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
