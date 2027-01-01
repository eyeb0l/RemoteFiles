import Darwin
import Foundation

/// Keep the spelling, never a parent descriptor. Every check must walk the live
/// name again, including after a read or a wait for publication.
struct FolderUploadPath: Sendable {
    private let directories: [String]
    private let last: String

    init(_ url: URL) throws {
        var path = url.path
        guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost",
              RemotePath.isAbsolute(path), !path.utf8.contains(0),
              !RemotePath.components(of: path).contains(where: { RemotePath.isDotName($0) })
        else { throw RemoteUploadError.sourceUnavailable }
        // Only expand Apple's system aliases. Resolving the URL would follow
        // a link planted anywhere in the staged tree before O_NOFOLLOW_ANY.
        if path.utf8.starts(with: "/var/".utf8) || path.utf8.starts(with: "/tmp/".utf8) {
            path = "/private" + path
        }

        // A private prefix can push even a short selected path past PATH_MAX.
        // Split only at slash bytes, leaving room for the terminating NUL. The
        // first lookup stays absolute and every subsequent lookup is relative.
        var directories = [String]()
        var remaining = path.utf8[...]
        while remaining.count >= Int(PATH_MAX) {
            guard let slash = remaining.prefix(Int(PATH_MAX)).lastIndex(of: 0x2F), slash != remaining.startIndex
            else { throw RemoteUploadError.sourceUnavailable }
            directories.append(String(decoding: remaining[..<slash], as: UTF8.self))
            remaining = remaining[slash...].drop(while: { $0 == 0x2F })
        }
        self.directories = directories
        last = directories.isEmpty ? path : String(decoding: remaining, as: UTF8.self)
    }

    private func descriptor(_ flags: Int32) throws -> Int32 {
        try Task.checkCancellation()
        var parent: Int32 = AT_FDCWD
        defer { if parent != AT_FDCWD { close(parent) } }
        func openPart(_ name: String, _ options: Int32) throws -> Int32 {
            // Each piece may span multiple ancestors. O_NOFOLLOW alone
            // would only protect its final component.
            let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | options)
            guard fd >= 0 else {
                switch errno {
                case ELOOP, ENOTDIR: throw RemoteUploadError.sourceChanged
                // Too many open files is no evidence about this one.
                case EMFILE: throw POSIXError(.EMFILE)
                case ENFILE: throw POSIXError(.ENFILE)
                default: throw RemoteUploadError.sourceUnavailable
                }
            }
            return fd
        }
        // Ordinary paths still need just one open. At most two descriptors
        // are live during a step, regardless of the depth of the captured tree.
        for directory in directories {
            let next = try openPart(directory, O_DIRECTORY)
            if parent != AT_FDCWD { close(parent) }
            parent = next
        }
        return try openPart(last, flags)
    }

    func openDirectory() throws -> Int32 { try descriptor(O_DIRECTORY) }

    func openFile() throws -> FileHandle {
        // A FIFO substituted for the staged file must not block the worker.
        try FileHandle(fileDescriptor: descriptor(O_NONBLOCK | O_NOCTTY), closeOnDealloc: true)
    }
}

/// One attempt to send a private, staged file. The journal records whole seconds,
/// so also pin the object and its precise modification and change times for this attempt.
struct FolderUploadSource: TransferSource {
    private let path: FolderUploadPath
    private let version: TransferSourceVersion
    private let stamp: FolderSFTPService.LocalStamp

    init(url: URL, version: TransferSourceVersion) throws {
        let path = try FolderUploadPath(url)
        let file = try path.openFile()
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { throw RemoteUploadError.sourceUnavailable }
        stamp = try FolderSFTPService.LocalStamp(info)
        // Match the date conversion used by staging and the worker, including
        // fractional times that round up to a whole second in Foundation.
        let time = info.st_mtimespec
        let date = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
        guard UInt64(exactly: info.st_size) == version.size,
              Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)) == version.modifiedAt
        else { throw RemoteUploadError.sourceChanged }
        self.path = path
        self.version = version
    }

    /// Reopen by name even after a successful stream. This also covers empty
    /// uploads, for which the transport need not call send before publication.
    func validate() throws {
        let file = try path.openFile()
        defer { try? file.close() }
        try stamp.check(file)
    }

    func describe() async throws -> TransferSourceVersion {
        try validate()
        return version
    }

    func read(at offset: UInt64, count: Int) async throws -> Data {
        // Range reads are used only for overlap-based resume. No matching
        // suffix can authorise writing through a previous folder upload's part.
        try Task.checkCancellation()
        throw RemoteUploadError.refused
    }

    func send(from offset: UInt64, expecting version: TransferSourceVersion,
              to sink: @escaping @Sendable (Data) async throws -> Void) async throws {
        try Task.checkCancellation()
        guard offset == 0 else { throw RemoteUploadError.refused }
        guard version == self.version else { throw RemoteUploadError.sourceChanged }
        try await stream(read: { file, count in try file.read(upToCount: count) }, to: sink)
    }

    /// The reader borrows the checked descriptor. Do not convert a read, sink
    /// or cancellation error to a short read, or mask it with a cleanup error.
    func stream(read: (FileHandle, Int) throws -> Data?, to sink: @Sendable (Data) async throws -> Void) async throws {
        let file = try path.openFile()
        do {
            try stamp.check(file)
            var remaining = version.size
            while remaining > 0 {
                try Task.checkCancellation()
                let wanted = Int(min(remaining, UInt64(LocalFileTransferSource.chunkBytes)))
                guard let data = try autoreleasepool(invoking: { try read(file, wanted) }),
                      !data.isEmpty, data.count <= wanted else { throw RemoteUploadError.sourceChanged }
                remaining -= UInt64(data.count)
                try await sink(data)
            }
            try Task.checkCancellation()
            guard try read(file, 1)?.isEmpty != false else { throw RemoteUploadError.sourceChanged }
            try stamp.check(file)
            try file.close()
        } catch {
            try? file.close()
            throw error
        }
        try validate()
    }
}
