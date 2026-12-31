import Darwin
import Foundation

/// Synchronous and single-owner. The caller runs this in a cancellable worker task and discards
/// the journal on any error. No picked URL or provider access is needed once capture succeeds.
enum FolderUploadStaging {
    struct Entry: Sendable {
        let path: String
        let isDirectory: Bool
        let size: UInt64?
        let modifiedAt: Date?
    }

    enum Failure: LocalizedError {
        case tooManyEntries, tooDeep, pathTooLong, storageLimit, conflict, unavailable

        var errorDescription: String? {
            switch self {
            case .tooManyEntries: return "This folder contains more than 100,000 items."
            case .tooDeep: return "This folder contains more than 64 levels of subfolders."
            case .pathTooLong: return "A path in this folder is longer than 4,096 bytes."
            case .storageLimit: return "This folder exceeds the remaining storage for folder transfers. Remove a transfer or choose a smaller folder."
            case .conflict: return "Two items would use the same name on this device."
            case .unavailable: return "This folder couldn’t be prepared for upload. Choose it again."
            }
        }
    }

    /// Charge every name returned by the directory, including links we will skip. These limits
    /// are on the wire spelling, before any conversion to a Foundation path or URL.
    struct Scan {
        private var count = 0

        mutating func visit(_ name: String, in parent: String) throws -> String {
            guard count < 100_000 else { throw Failure.tooManyEntries }
            count += 1
            guard UploadRequest.isValidName(name), RemotePath.isSafeLocalFilename(name),
                  !name.unicodeScalars.contains(where: { (0x80...0x9F).contains($0.value) }),
                  !name.lowercased().utf8.starts(with: UploadRequest.reservedPrefix.utf8) else {
                throw RemoteUploadError.invalidName
            }
            let path = parent.isEmpty ? name : parent + "/" + name
            guard path.utf8.count <= 4096 else { throw Failure.pathTooLong }
            return path
        }
    }

    static func capture(source: URL, destination: URL, byteLimit: UInt64, reserve: UInt64,
                        totalLimit: UInt64 = UInt64(DownloadManager.maximumStoredBytes),
                        emit: ([Entry]) throws -> Void) throws -> Int {
        try Task.checkCancellation()
        guard !Thread.isMainThread, source.isFileURL, destination.isFileURL else { throw Failure.unavailable }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let worker = Capture(byteLimit: min(byteLimit, UInt64(DownloadManager.maximumFileBytes)),
                             reserve: max(reserve, 1 << 30), totalLimit: totalLimit)
        return try worker.reading(source) { url in
            try worker.stage(url, at: destination, emit: emit)
        }
    }

    private final class Capture {
        let byteLimit: UInt64
        let reserve: UInt64
        var remaining: UInt64
        var scan = Scan()
        var skipped = 0
        var pending: [Entry] = []
        var buffer = [UInt8](repeating: 0, count: LocalFileTransferSource.chunkBytes)
        #if os(iOS)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        #endif

        init(byteLimit: UInt64, reserve: UInt64, totalLimit: UInt64) {
            self.byteLimit = byteLimit
            self.reserve = reserve
            remaining = min(totalLimit, UInt64(DownloadManager.maximumStoredBytes))
        }

        // A coordinated directory read doesn't exclude writers of individual files. Coordinate
        // those reads too. .forUploading would give us a zip file for a directory.
        func reading<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
            try Task.checkCancellation()
            #if os(iOS)
            var error: NSError?
            var result: Result<T, Error>?
            coordinator.coordinate(readingItemAt: url, options: [], error: &error) { coordinated in
                result = Result {
                    try Task.checkCancellation()
                    guard try localPath(coordinated).utf8.elementsEqual(localPath(url).utf8) else {
                        throw RemoteUploadError.sourceChanged
                    }
                    return try body(coordinated)
                }
            }
            guard let result else {
                if let error { throw error }
                throw Failure.unavailable
            }
            return try result.get()
            #else
            return try body(url)
            #endif
        }

        func stage(_ source: URL, at destination: URL, emit: ([Entry]) throws -> Void) throws -> Int {
            let parentURL = destination.deletingLastPathComponent()
            let name = destination.lastPathComponent
            guard RemotePath.isSafeLocalFilename(name) else { throw RemoteUploadError.invalidName }
            let parent = try openDirectory(parentURL)
            defer { close(parent) }
            let parentID = try Stamp(parent)
            var existing = stat()
            guard fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) < 0 else { throw Failure.conflict }
            guard errno == ENOENT else { throw ioError() }
            let root = try Directory(openDirectory(source))
            let original = try Stamp(root.fd)
            guard !original.sameItem(as: parentID) else { throw Failure.conflict }
            try requireSpace(on: parent, for: 0)
            let first = try root.next()

            // Setting the backup flag on APFS can change ctime again after the setter returns.
            // Keep every byte under an already excluded directory while we copy and check
            // the payload's full version. Tag the payload itself only once it has passed.
            let scratch = ".capture-" + UUID().uuidString
            guard mkdirat(parent, scratch, 0o700) == 0 else { throw ioError() }
            let containerID = try Stamp(parent, scratch)
            guard containerID.isDirectory else { throw Failure.conflict }
            defer { removeOwned(parent, scratch, containerID) }
            let container = try openDirectory(parent, scratch, expecting: containerID)
            defer { close(container) }
            let scratchURL = parentURL.appendingPathComponent(scratch, isDirectory: true)
            try scratchURL.excludeFromBackup()
            try FileManager.default.protect(scratchURL)
            try verifyDirectory(scratchURL, containerID, includingVersion: false)
            let protection = try Protection(root: container)

            let payload = "payload"
            guard mkdirat(container, payload, 0o700) == 0 else { throw ioError() }
            let created = try Stamp(container, payload)
            guard created.isDirectory else { throw Failure.conflict }
            var published = false
            var moved = false
            defer {
                if !published {
                    removeOwned(moved ? parent : container, moved ? name : payload, created)
                }
            }
            let output = try openDirectory(container, payload, expecting: created)
            defer { close(output) }
            let payloadURL = scratchURL.appendingPathComponent(payload, isDirectory: true)
            try FileManager.default.protect(payloadURL)
            try verifyDirectory(payloadURL, created, includingVersion: false)
            try protection.apply(to: output)
            var inventory: Inventory?
            defer { if !published { inventory?.discard(in: output) } }

            let staged: Stamp
            if let first {
                let records = try Inventory(in: output, protection: protection)
                inventory = records
                staged = try walk(root, first: first, from: source, into: output, path: "", depth: 0, original: original,
                                  parentID: parentID, records: records, emit: emit)
                try flush(emit)
                // A member copied near the start may have changed while later pages were being
                // captured. Check the recorded identities and versions again, including empty folders.
                try withExtendedLifetime(root) { try records.verify(source: root.fd, output: output) }
            } else {
                // An empty tree needs no inventory. Avoid creating, unlinking and flushing a
                // temporary child inside the very directory we are verifying as empty.
                try original.setModificationTime(on: output)
                try root.verifyEmpty(unchanged: original)
                staged = try Stamp(output)
                guard staged.sameItem(as: created), staged.sameTime(as: original) else { throw Failure.conflict }
                try Directory.requireEmpty(output)
                guard try Stamp(output) == staged else { throw Failure.conflict }
            }
            try verifyDirectory(payloadURL, staged, includingVersion: true)
            try payloadURL.excludeFromBackup()
            // Our own metadata write changes ctime. Check all other captured fields and
            // both directory names against their pinned descriptors before the exclusive move.
            if first == nil { try Directory.requireEmpty(output) }
            let excluded = try Stamp(container, payload)
            guard excluded.sameItem(as: staged), excluded.mode == staged.mode, excluded.links == staged.links,
                  excluded.size == staged.size, excluded.sameTime(as: staged) else { throw Failure.conflict }
            try verifyDirectory(source, original, includingVersion: true)
            try verifyDirectory(parentURL, parentID, includingVersion: false)
            guard try Stamp(parent, scratch).sameItem(as: containerID) else { throw Failure.conflict }
            try requireSpace(on: output, for: 0)
            try Task.checkCancellation()
            guard renameatx_np(container, payload, parent, name, UInt32(RENAME_EXCL)) == 0 else { throw ioError() }
            moved = true
            // rename acts on a final link itself. Recheck what actually won the exclusive name.
            guard try Stamp(parent, name).sameItem(as: created) else { throw Failure.conflict }
            published = true
            return skipped
        }

        @discardableResult
        func walk(_ input: Directory, first: String? = nil, from url: URL, into output: Int32, path: String, depth: Int,
                  original: Stamp, parentID: Stamp, records: Inventory, emit: ([Entry]) throws -> Void) throws -> Stamp {
            var prefetched = first
            while let name = try prefetched ?? input.next() {
                prefetched = nil
                try Task.checkCancellation()
                let relative = try scan.visit(name, in: path)
                let item = try Stamp(input.fd, name)
                if item.isDirectory {
                    guard depth < 64 else { throw Failure.tooDeep }
                    guard !item.sameItem(as: parentID) else { throw Failure.conflict }
                    let child = try Directory(openDirectory(input.fd, name, expecting: item))
                    try requireSpace(on: output, for: 0)
                    guard mkdirat(output, name, 0o700) == 0 else { throw ioError() }
                    let created = try Stamp(output, name)
                    guard created.isDirectory else { throw Failure.conflict }
                    do { try records.add(name, source: item, staged: created) }
                    catch { removeOwned(output, name, created); throw error }
                    let target = try openDirectory(output, name, expecting: created)
                    defer { close(target) }
                    try records.protection.apply(to: target)
                    try append(Entry(path: relative, isDirectory: true, size: nil, modifiedAt: item.date), emit)
                    let nested = autoreleasepool { url.appendingPathComponent(name, isDirectory: true) }
                    try walk(child, from: nested, into: target,
                             path: relative, depth: depth + 1, original: item, parentID: parentID,
                             records: records, emit: emit)
                } else if item.isRegular {
                    guard let size = UInt64(exactly: item.size) else { throw Failure.unavailable }
                    guard size <= byteLimit else { throw RemoteUploadError.tooLarge(byteLimit) }
                    guard size <= remaining else { throw Failure.storageLimit }
                    remaining -= size
                    try requireSpace(on: output, for: size)
                    try autoreleasepool {
                        #if os(iOS)
                        // Do not ask a provider to materialise a child through a redirected ancestor.
                        try verifyDirectory(url, original, includingVersion: true)
                        let file = url.appendingPathComponent(name, isDirectory: false)
                        try reading(file) { _ in
                            try copy(name, from: input.fd, into: output, expecting: item, size: size, records: records)
                        }
                        #else
                        try copy(name, from: input.fd, into: output, expecting: item, size: size, records: records)
                        #endif
                    }
                    try append(Entry(path: relative, isDirectory: false, size: size, modifiedAt: item.date), emit)
                } else {
                    skipped += 1
                }
            }
            guard try Stamp(input.fd) == original else { throw RemoteUploadError.sourceChanged }
            try original.setModificationTime(on: output)
            let final = try Stamp(output)
            guard final.sameTime(as: original) else { throw Failure.unavailable }
            try records.add("", source: original, staged: final)
            return final
        }

        func copy(_ name: String, from parent: Int32, into output: Int32, expecting item: Stamp,
                  size: UInt64, records: Inventory) throws {
            // O_NONBLOCK also covers a regular file replaced by a FIFO after fstatat.
            let input = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
            guard input >= 0 else { throw ioError() }
            defer { close(input) }
            guard try Stamp(input) == item else { throw RemoteUploadError.sourceChanged }
            let file = openat(output, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw ioError() }
            var needsClose = true
            defer { if needsClose { close(file) } }
            let created = try Stamp(file)
            var recorded = false
            defer { if !recorded { removeOwned(output, name, created) } }
            try records.protection.apply(to: file)
            try buffer.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { throw Failure.unavailable }
                var remaining = size
                while remaining > 0 {
                    try Task.checkCancellation()
                    let wanted = Int(min(remaining, UInt64(bytes.count)))
                    let count = Darwin.read(input, base, wanted)
                    if count < 0 && errno == EINTR { continue }
                    guard count >= 0 else { throw ioError() }
                    guard count > 0 else { throw RemoteUploadError.sourceChanged }
                    try requireSpace(on: file, for: remaining)
                    var offset = 0
                    while offset < count {
                        try Task.checkCancellation()
                        let written = Darwin.write(file, base.advanced(by: offset), count - offset)
                        if written < 0 && errno == EINTR { continue }
                        guard written > 0 else { throw ioError() }
                        offset += written
                    }
                    remaining -= UInt64(count)
                }
                let extra = Darwin.read(input, base, 1)
                guard extra >= 0 else { throw ioError() }
                guard extra == 0 else { throw RemoteUploadError.sourceChanged }
            }
            guard try Stamp(input) == item, try Stamp(parent, name) == item else { throw RemoteUploadError.sourceChanged }
            try item.setModificationTime(on: file)
            needsClose = false
            guard close(file) == 0 else { throw ioError() }
            let staged = try Stamp(output, name)
            guard staged.sameItem(as: created), staged.size == item.size, staged.sameTime(as: item) else {
                throw Failure.unavailable
            }
            try records.add(name, source: item, staged: staged)
            recorded = true
        }

        func append(_ entry: Entry, _ emit: ([Entry]) throws -> Void) throws {
            pending.append(entry)
            if pending.count == 128 { try flush(emit) }
        }

        func flush(_ emit: ([Entry]) throws -> Void) throws {
            try Task.checkCancellation()
            if !pending.isEmpty {
                try emit(pending)
                pending.removeAll(keepingCapacity: true)
                try Task.checkCancellation()
            }
        }

        func requireSpace(on fd: Int32, for bytes: UInt64) throws {
            var volume = statfs()
            guard fstatfs(fd, &volume) == 0, volume.f_bsize > 0 else { throw ioError() }
            let block = UInt64(volume.f_bsize)
            let (free, overflow) = UInt64(volume.f_bavail).multipliedReportingOverflow(by: block)
            let blocks = bytes / block + (bytes % block == 0 ? 0 : 1)
            guard !overflow, free >= reserve, blocks <= (free - reserve) / block else {
                throw TransferManagerError.deviceStorageFull
            }
        }
    }
}

private extension FolderUploadStaging {
    static func ioError() -> Error {
        switch errno {
        case EEXIST: return Failure.conflict
        case ENOSPC, EDQUOT: return TransferManagerError.deviceStorageFull
        default: return POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func localPath(_ url: URL) throws -> String {
        var path = url.path
        guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost",
              RemotePath.isAbsolute(path), !path.utf8.contains(0),
              !RemotePath.components(of: path).contains(where: { RemotePath.isDotName($0) }) else {
            throw Failure.unavailable
        }
        // Apple's temporary and container URLs can use these system aliases. Do not resolve
        // symlinks in a picked path, even in a component above the selected folder.
        if path.utf8.starts(with: "/var/".utf8) || path.utf8.starts(with: "/tmp/".utf8) {
            path = "/private" + path
        }
        return path
    }

    static func openDirectory(_ url: URL) throws -> Int32 {
        let path = try localPath(url)
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw ioError() }
        return fd
    }

    static func openDirectory(_ parent: Int32, _ name: String, expecting item: Stamp) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ioError() }
        guard (try? Stamp(fd)) == item else { close(fd); throw RemoteUploadError.sourceChanged }
        return fd
    }

    static func verifyDirectory(_ url: URL, _ item: Stamp, includingVersion: Bool) throws {
        let fd = try openDirectory(url)
        defer { close(fd) }
        let current = try Stamp(fd)
        guard includingVersion ? current == item : current.sameItem(as: item) else { throw RemoteUploadError.sourceChanged }
    }

    /// Take the candidate out of its public name before comparing its identity for deletion.
    /// A replacement is put back exclusively. Never recursively remove an unexamined subtree.
    static func removeOwned(_ parent: Int32, _ name: String, _ item: Stamp) {
        guard let current = try? Stamp(parent, name), current.sameItem(as: item) else { return }
        let temporary = ".discard-" + UUID().uuidString
        guard renameatx_np(parent, name, parent, temporary, UInt32(RENAME_EXCL)) == 0 else { return }
        if let moved = try? Stamp(parent, temporary), moved.sameItem(as: item),
           unlinkat(parent, temporary, item.isDirectory ? AT_REMOVEDIR : 0) == 0 { return }
        _ = renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL))
    }

    final class Directory {
        let stream: UnsafeMutablePointer<DIR>
        var fd: Int32 { dirfd(stream) }

        init(_ fd: Int32) throws {
            guard fd >= 0 else { throw ioError() }
            guard let stream = fdopendir(fd) else {
                let error = ioError()
                close(fd)
                throw error
            }
            self.stream = stream
        }

        deinit { closedir(stream) }

        static func requireEmpty(_ fd: Int32) throws {
            let listing = try Directory(openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
            guard try listing.next() == nil else { throw Failure.conflict }
        }

        func verifyEmpty(unchanged original: Stamp) throws {
            let fresh = try Directory(openDirectory(fd, ".", expecting: original))
            guard try fresh.next() == nil, try Stamp(fresh.fd) == original else { throw RemoteUploadError.sourceChanged }
        }

        func next() throws -> String? {
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw ioError() }
                    return nil
                }
                let count = Int(entry.pointee.d_namlen)
                guard (1...255).contains(count) else { throw RemoteUploadError.invalidName }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    String(validating: UnsafeRawBufferPointer(start: $0, count: count), as: UTF8.self)
                }
                guard let name else { throw RemoteUploadError.invalidName }
                if !RemotePath.isDotName(name) { return name }
            }
        }
    }

    /// Ignore access time, which our own read may change. Compare nanosecond modification and
    /// status-change times, so even a same-size rewrite that restores mtime invalidates the copy.
    struct Stamp: Equatable {
        let device: dev_t
        let mode: mode_t
        let links: nlink_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
        let changedSeconds: Int
        let changedNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            mode = info.st_mode
            links = info.st_nlink
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }

        init(_ fd: Int32) throws {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw ioError() }
            self.init(info)
        }

        init(_ parent: Int32, _ name: String) throws {
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw ioError() }
            self.init(info)
        }

        var isDirectory: Bool { mode & mode_t(S_IFMT) == mode_t(S_IFDIR) }
        var isRegular: Bool { mode & mode_t(S_IFMT) == mode_t(S_IFREG) }
        var date: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000) }

        func sameItem(as other: Stamp) -> Bool {
            device == other.device && inode == other.inode && mode & mode_t(S_IFMT) == other.mode & mode_t(S_IFMT)
        }

        func sameTime(as other: Stamp) -> Bool { seconds == other.seconds && nanos == other.nanos }

        func setModificationTime(on fd: Int32) throws {
            let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: seconds, tv_nsec: nanos)]
            guard futimens(fd, times) == 0 else { throw ioError() }
        }
    }

    /// Get the platform's class for .complete from the protected root. Set it on the actual
    /// opened object before writing any content, without reopening a provider-controlled name.
    struct Protection {
        #if os(iOS) && !targetEnvironment(simulator)
        let value: Int32
        #endif

        init(root: Int32) throws {
            #if os(iOS) && !targetEnvironment(simulator)
            value = fcntl(root, F_GETPROTECTIONCLASS)
            guard value > 0 else { throw Failure.unavailable }
            #endif
        }

        func apply(to fd: Int32) throws {
            #if os(iOS) && !targetEnvironment(simulator)
            if fcntl(fd, F_GETPROTECTIONCLASS) != value {
                guard fcntl(fd, F_SETPROTECTIONCLASS, value) == 0,
                      fcntl(fd, F_GETPROTECTIONCLASS) == value else { throw Failure.unavailable }
            }
            #endif
        }
    }

    /// A bounded-memory record of what *we* created and what we read. Unlink before writing:
    /// it lives only as long as this capture and cannot collide with a member or survive a crash.
    /// Only this process reads these fixed-width, reference-free fields. An empty name closes a
    /// directory and records its final timestamps after creating all its children.
    final class Inventory {
        private struct Record {
            var source: Stamp
            var staged: Stamp
            var length: Int
        }

        private let stream: UnsafeMutablePointer<FILE>
        let protection: Protection

        init(in directory: Int32, protection: Protection) throws {
            self.protection = protection
            let name = UUID().uuidString
            let fd = openat(directory, name, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw ioError() }
            do {
                guard unlinkat(directory, name, 0) == 0 else { throw ioError() }
                try protection.apply(to: fd)
                guard let file = fdopen(fd, "w+b") else { throw ioError() }
                stream = file
            } catch {
                close(fd)
                throw error
            }
        }

        deinit { fclose(stream) }

        func add(_ name: String, source: Stamp, staged: Stamp) throws {
            let record = Record(source: source, staged: staged, length: name.utf8.count)
            try withUnsafePointer(to: record) { header in
                guard fwrite(header, MemoryLayout<Record>.size, 1, stream) == 1 else { throw ioError() }
            }
            try name.withCString { bytes in
                guard fwrite(bytes, 1, record.length, stream) == record.length else { throw ioError() }
            }
        }

        private func next() throws -> (Record, String)? {
            let blank = Stamp(stat())
            var record = Record(source: blank, staged: blank, length: 0)
            let count = withUnsafeMutablePointer(to: &record) { fread($0, 1, MemoryLayout<Record>.size, stream) }
            if count == 0 && feof(stream) != 0 { return nil }
            guard count == MemoryLayout<Record>.size, (0...255).contains(record.length) else { throw Failure.unavailable }
            if record.length == 0 { return (record, "") }
            var bytes = [UInt8](repeating: 0, count: record.length)
            let read = bytes.withUnsafeMutableBufferPointer { fread($0.baseAddress!, 1, $0.count, stream) }
            guard read == record.length,
                  let name = String(validating: bytes, as: UTF8.self), RemotePath.isSafeLocalFilename(name) else {
                throw Failure.unavailable
            }
            return (record, name)
        }

        func verify(source: Int32, output: Int32) throws {
            guard fflush(stream) == 0, fseek(stream, 0, SEEK_SET) == 0 else { throw ioError() }
            try replay(source: source, output: output)
            guard try next() == nil else { throw Failure.unavailable }
        }

        func discard(in output: Int32) {
            guard fseek(stream, 0, SEEK_SET) == 0 else { return }
            try? replay(source: nil, output: output)
        }

        // On rollback, stop at the first unverified directory. An incomplete stream is expected
        // after an error. Never let cancellation stop cleanup or follow a replacement link.
        private func replay(source: Int32?, output: Int32) throws {
            var children = 0
            while let (record, name) = try next() {
                if let source {
                    try Task.checkCancellation()
                    if name.isEmpty {
                        guard try Stamp(source) == record.source else { throw RemoteUploadError.sourceChanged }
                        guard try Stamp(output) == record.staged else { throw Failure.conflict }
                        let listing = try Directory(openat(output, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC))
                        while try listing.next() != nil {
                            try Task.checkCancellation()
                            children -= 1
                            guard children >= 0 else { throw Failure.conflict }
                        }
                        guard children == 0 else { throw Failure.conflict }
                        return
                    }
                    guard try Stamp(source, name) == record.source else { throw RemoteUploadError.sourceChanged }
                } else if name.isEmpty {
                    return
                }
                children += 1
                if record.staged.isDirectory {
                    let current = try Stamp(output, name)
                    guard current.sameItem(as: record.staged) else { throw Failure.conflict }
                    let child = try openDirectory(output, name, expecting: current)
                    defer { close(child) }
                    let input = try source.map { try openDirectory($0, name, expecting: record.source) }
                    defer { if let input { close(input) } }
                    try replay(source: input, output: child)
                } else if source != nil {
                    guard try Stamp(output, name) == record.staged else { throw Failure.conflict }
                }
                if source == nil { removeOwned(output, name, record.staged) }
            }
            if source != nil { throw Failure.unavailable }
        }
    }
}
