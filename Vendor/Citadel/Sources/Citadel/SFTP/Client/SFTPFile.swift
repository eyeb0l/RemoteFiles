import NIO
import Logging

/// A "handle" for accessing a file that has been successfully opened on an SFTP server. File handles support
/// reading (if opened with read access) and writing/appending (if opened with write/append access).
public final class SFTPFile {
    /// A typealias to clarify when a buffer is being used as a file handle.
    ///
    /// This should probably be a `struct` wrapping a buffer for stronger type safety.
    public typealias SFTPFileHandle = ByteBuffer
    
    /// Indicates whether the file's handle was still valid at the time the getter was called.
    public private(set) var isActive: Bool
    
    /// The raw buffer whose contents are were contained in the `.handle()` result from the SFTP server.
    /// Used for performing operations on the open file.
    ///
    /// - Note: Make this `private` when concurrency isn't in a separate file anymore.
    internal let handle: SFTPFileHandle
    
    internal let path: String
    
    /// The `SFTPClient` this handle belongs to.
    ///
    /// - Note: Make this `private` when concurrency isn't in a separate file anymore.
    internal let client: SFTPClient
    
    /// Wrap a file handle received from an SFTP server in an `SFTPFile`. The object should be treated as
    /// having taken ownership of the handle; nothing else should continue to use the handle.
    ///
    /// Do not create instances of `SFTPFile` yourself; use `SFTPClient.openFile()`.
    internal init(client: SFTPClient, path: String, handle: SFTPFileHandle) {
        self.isActive = true
        self.handle = handle
        self.client = client
        self.path = path
    }
    
    /// A `Logger` for the file. Uses the logger of the client that opened the file.
    public var logger: Logging.Logger { self.client.logger }
    
    deinit {
        if client.isActive && self.isActive {
            self.logger.warning("SFTPFile deallocated without being closed first")
        }
    }

    /// RemoteFiles: queues FSTAT at once and returns without waiting, so that it travels ahead of the next
    /// request. It describes the opened object, whatever has since happened to the path.
    public func sendReadAttributes() -> EventLoopFuture<SFTPFileAttributes> {
        guard isActive else { return client.eventLoop.makeFailedFuture(SFTPError.fileHandleInvalid) }
        return client.sendRequestFuture(.fstat(.init(requestId: client.allocateRequestId(), handle: handle))).flatMapThrowing { response in
            guard case .attributes(let attributes) = response else { throw SFTPError.invalidResponse }
            return attributes.attributes
        }
    }

    /// RemoteFiles: queues CLOSE at once and returns without waiting. The result fails unless the status is `ok`.
    public func sendClose() -> EventLoopFuture<Void> {
        guard isActive else { return client.eventLoop.makeFailedFuture(SFTPError.fileHandleInvalid) }
        isActive = false
        return client.sendRequestFuture(.closeFile(.init(requestId: client.allocateRequestId(), handle: handle))).flatMapThrowing { try SFTPClient.requireOK($0) }
    }
    
    /// Read up to the given number of bytes from the file, starting at the given byte offset.
    ///
    /// - Parameters:
    ///   - offset: Starting position in the file (defaults to 0)
    ///   - length: Maximum number of bytes to read (defaults to UInt32.max)
    /// - Returns: ByteBuffer containing the read data
    /// - Throws: SFTPError if the file handle is invalid or read fails
    ///
    /// ## Example
    /// ```swift
    /// let file = try await sftp.openFile(filePath: "test.txt", flags: .read)
    /// let start = try await file.read(from: 0, length: 1024)
    /// let middle = try await file.read(from: 1024, length: 1024)
    /// try await file.close()
    /// ```
    public func read(from offset: UInt64 = 0, length: UInt32 = .max) async throws -> ByteBuffer {
        guard self.isActive else { throw SFTPError.fileHandleInvalid }

        let response = try await self.client.sendRequest(.read(.init(
            requestId: self.client.allocateRequestId(),
            handle: self.handle, offset: offset, length: length
        )))
        
        switch response {
        case .data(let data):
            self.logger.debug("SFTP read \(data.data.readableBytes) bytes from file \(self.handle.sftpHandleDebugDescription)")
            return data.data
        case .status(let status) where status.errorCode == .eof:
            return .init()
        default:
            self.logger.warning("SFTP server returned bad response to read file request, this is a protocol error")
            throw SFTPError.invalidResponse
        }
    }

    /// RemoteFiles: queues one WRITE of the whole buffer at `offset` and returns without waiting, so a caller
    /// can keep several in flight. The caller chooses a size every server takes in one request (32 KiB of data
    /// fits the 34,000-byte packet the protocol asks servers to accept). The result fails unless the status is `ok`.
    public func sendWrite(_ data: ByteBuffer, at offset: UInt64) -> EventLoopFuture<Void> {
        guard isActive else { return client.eventLoop.makeFailedFuture(SFTPError.fileHandleInvalid) }
        return client.sendRequestFuture(.write(.init(requestId: client.allocateRequestId(), handle: handle, offset: offset, data: data))).flatMapThrowing { try SFTPClient.requireOK($0) }
    }

    /// RemoteFiles: queues FSETSTAT at once and returns without waiting, so it can go out with the CLOSE
    /// that follows it. The result fails unless the status is `ok`.
    public func sendSetAttributes(to attributes: SFTPFileAttributes) -> EventLoopFuture<Void> {
        guard isActive else { return client.eventLoop.makeFailedFuture(SFTPError.fileHandleInvalid) }
        return client.sendRequestFuture(.fsetstat(.init(requestId: client.allocateRequestId(), handle: handle, attributes: attributes))).flatMapThrowing { try SFTPClient.requireOK($0) }
    }

    /// Close the file handle.
    ///
    /// - Throws: SFTPError if close fails
    public func close() async throws -> Void {
        guard self.isActive else {
            // Don't blow up if close is called on an invalid handle; it's too easy for it to happen by accident.
            return
        }
        
        self.logger.debug("SFTP closing and invalidating file \(self.handle.sftpHandleDebugDescription)")
        
        self.isActive = false
        try SFTPClient.requireOK(try await self.client.sendRequest(.closeFile(.init(requestId: self.client.allocateRequestId(), handle: self.handle))))
        
        self.logger.debug("SFTP closed file \(self.handle.sftpHandleDebugDescription)")
    }
}

extension ByteBuffer {

    /// Assumes the buffer contains an SFTP file handle (usually a file descriptor number, but can be
    /// any arbitrary identifying value the server cares to use, such as the integer representation of
    /// a Windows `HANDLE`) and prints it in as readable as form as is reasonable.
    internal var sftpHandleDebugDescription: String {
        // TODO: This is an appallingly ineffecient way to do a byte-to-hex conversion.
        return self.readableBytesView.flatMap { [Int($0 >> 8), Int($0 & 0x0f)] }.map { ["0","1","2","3","4","5","6","7","8","9","a","b","c","d","e","f"][$0] }.joined()
    }
}
