import Foundation
import NIO
import NIOConcurrencyHelpers
import NIOSSH
import Logging

/// The SFTP client does not concern itself with the created SSH subsystem channel.
///
/// Per specification, SFTP could be used over other transport layers, too.
public final class SFTPClient: Sendable {
    /// The SSH child channel created for this connection.
    fileprivate let channel: Channel
    
    /// A monotonically increasing counter for gneerating request IDs.
    private let _nextRequestId = NIOLockedValueBox<UInt32>(0)

    private func incrementAndGetNextRequestId() -> UInt32 {
        _nextRequestId.withLockedValue { value in
            value &+= 1
            return value
        }
    }
    
    fileprivate let extensions = NIOLockedValueBox<[(String, String)]>([])

    public func supportsExtension(_ name: String, version: String? = nil) -> Bool {
        extensions.withLockedValue { pairs in
            pairs.contains { $0.0 == name && (version == nil || $0.1 == version) }
        }
    }

    /// In-flight request ID tracker.
    fileprivate let responses: SFTPResponses
    
    /// What it says on the tin.
    public let logger: Logger
    
    fileprivate init(channel: Channel, responses: SFTPResponses, logger: Logger) {
        self.channel = channel
        self.responses = responses
        self.logger = logger
    }

    public func close() async throws {
        try await self.channel.close()
    }
    
    fileprivate static func setupChannelHanders(channel: Channel, logger: Logger) -> EventLoopFuture<SFTPClient> {
        let responses = SFTPResponses(sftpVersion: channel.eventLoop.makePromise())
        
        let deserializeHandler = ByteToMessageHandler(
            SFTPMessageParser(),
            maximumBufferSize: SFTPMessageParser.maximumBufferSize
        )
        let serializeHandler = MessageToByteHandler(SFTPMessageSerializer())
        let sftpInboundHandler = SFTPClientInboundHandler(responses: responses, logger: logger)
        
        return channel.pipeline.addHandlers(
            SSHChannelDataUnwrapper(),
            SSHOutboundChannelDataWrapper(),
            deserializeHandler,
            serializeHandler,
            sftpInboundHandler,
            CloseErrorHandler(logger: logger)
        ).map {
            let client = SFTPClient(channel: channel, responses: responses, logger: logger)

            client.channel.closeFuture.whenComplete { _ in
                logger.info("SFTP channel closed")
                logger.trace("SFTP shutdown, failing any remaining incomplete requests")
                responses.close()
            }
            return client
        }
    }
    
    /// True if the SFTP connection is still open, false otherwise.
    public var isActive: Bool {
        self.channel.isActive
    }

    /// Completes once the SFTP channel has closed, however the close began, including when its SSH
    /// connection ends. RemoteFiles uses it to know when the server has given back a session slot.
    public var closeFuture: EventLoopFuture<Void> {
        self.channel.closeFuture
    }
    
    /// The SFTP client's event loop.
    public var eventLoop: EventLoop {
        self.channel.eventLoop
    }
    
    /// Returns a unique request ID for use in an SFTP message. Does _not_ register the ID for
    /// a response; that is handled by `sendRequest(_:)`.
    internal func allocateRequestId() -> UInt32 {
        return incrementAndGetNextRequestId()
    }
    
    /// Sends an SFTP request. The request's ID is used to track the response.
    ///
    /// - Warning: It is the caller's responsibility to ensure that only one request with any given
    ///   ID is in flight at any given time; multiple reponses to the same ID are likely to cause
    ///   unpredictable behavior.
    internal func sendRequest(_ request: SFTPRequest) async throws -> SFTPResponse {
        try await self.sendRequestFuture(request).get()
    }

    /// RemoteFiles: queues the request without waiting for its response. Event-loop tasks run in
    /// submission order, so requests issued one after another reach the server in that order.
    internal func sendRequestFuture(_ request: SFTPRequest) -> EventLoopFuture<SFTPResponse> {
        self.eventLoop.flatSubmit {
            let requestId = request.requestId
            let promise = self.channel.eventLoop.makePromise(of: SFTPResponse.self)
            
            // In release builds, silently accept overlapping request IDs, since it can accidentally work correctly.
            assert(self.responses.responses[requestId] == nil, "Attempt to send request with request ID \(requestId) already in flight.")

            let message = request.makeMessage()
            
            self.logger.trace("SFTP OUT: \(message.debugDescription)")
            //logger.trace("SFTP OUT: \(message.debugRawBytesRepresentation)")

            self.responses.responses[requestId] = promise
            return self.channel.writeAndFlush(request.makeMessage()).flatMap {
                promise.futureResult
            }
        }
    }

    /// Set the attributes of a file on the SFTP server.
    ///
    /// - Parameters:
    ///   - filePath: Path to the file
    ///   - attributes: The new file attributes to set (such as permissions, size, or timestamps).
    /// - Throws: SFTPError if the request fails
    ///
    /// ## Example
    /// ```swift
    /// try await sftp.setAttributes(at: "test.txt", to: .init(permissions: 0o644))
    /// ```
    public func setAttributes(at filePath: String, to attributes: SFTPFileAttributes) async throws {
        self.logger.info("SFTP requesting to set attributes at '\(filePath)' to \(attributes)")

        let response = try await sendRequest(.setstat(.init(
            requestId: allocateRequestId(),
            path: filePath,
            attributes: attributes
        )))

        guard case .status(let status) = response else {
            throw SFTPError.invalidResponse
        }

        guard status.errorCode == .ok else {
            throw SFTPError.errorStatus(status)
        }
    }
    
    /// List the contents of a directory on the SFTP server.
    ///
    /// - Parameters:
    ///   - path: The path to list
    ///   - resolvingPath: Whether to canonicalize `path` with `realpath` first
    ///   - concurrentReads: The most READDIR requests kept in flight; 1 reads one batch at a time
    ///   - maximumEntries: Maximum entries retained across all returned batches
    ///   - maximumMetadataBytes: Maximum cumulative decoded filename, longname, and attribute metadata
    /// - Returns: Array of directory entries
    /// - Throws: SFTPError if the request fails
    ///
    /// ## Example
    /// ```swift
    /// let contents = try await sftp.listDirectory(atPath: "/home/user")
    /// for item in contents {
    ///     print(item.filename)
    ///     print(item.longname) // ls -l style output
    ///     print(item.attributes) // File attributes
    /// }
    /// ```
    public func listDirectory(
        atPath path: String,
        resolvingPath: Bool = true,
        concurrentReads: Int = 1,
        maximumEntries: Int = 10_000,
        maximumMetadataBytes: Int = 16 * 1024 * 1024,
        onBatch: (@Sendable ([SFTPPathComponent]) async throws -> Void)? = nil,
        deferringClose: (@Sendable (EventLoopFuture<Void>) -> Void)? = nil
    ) async throws -> [SFTPMessage.Name] {
        guard maximumEntries >= 0 else {
            throw SFTPError.directoryListingEntryLimitExceeded(maximumEntries)
        }
        guard maximumMetadataBytes >= 0 else {
            throw SFTPError.directoryListingMetadataLimitExceeded(maximumMetadataBytes)
        }
        var path = path
        var oldPath: String

        // RemoteFiles: callers that already hold a canonical path skip the realpath round trips.
        while resolvingPath {
            oldPath = path
            guard case .name(let realpath) = try await sendRequest(.realpath(.init(requestId: self.allocateRequestId(), path: path))) else {
                self.logger.warning("SFTP server returned bad response to open file request, this is a protocol error")
                throw SFTPError.invalidResponse
            }

            path = realpath.path
            if path == oldPath { break }
        }
        
        guard case .handle(let handle) = try await sendRequest(.opendir(.init(requestId: self.allocateRequestId(), handle: path))) else {
            self.logger.warning("SFTP server returned bad response to open file request, this is a protocol error")
            throw SFTPError.invalidResponse
        }
        
        // RemoteFiles: keep `concurrentReads` READDIR requests in flight, so a folder within one batch needs
        // one round trip and a large one is paced by the server rather than the RTT. Responses are consumed
        // in request order, and every issued request is awaited. Each READDIR takes a distinct batch from
        // the server's directory stream, so the listing stays complete even if a server answered them out of
        // order; only the order of whole batches could then differ. After EOF no READDIR is issued, and
        // CLOSE goes out behind those still in flight, so the surplus reads cost no extra round trip.
        let window = max(1, concurrentReads)
        var inFlight = CircularBuffer<EventLoopFuture<SFTPResponse>>()
        var names = [SFTPMessage.Name]()
        var returned: Set<String>?
        var closing: EventLoopFuture<SFTPResponse>?
        var failure: Error?
        var entryCount = 0
        var metadataBytes = 0
        // RemoteFiles: with `onBatch`, each batch's attributes and longnames are released as soon as the
        // caller has them. Filenames stay, for the rare server that answers after EOF.
        var deliveredFilenames = [String]()
        func append(_ name: SFTPMessage.Name) async throws {
            let nextEntryCount = entryCount.addingReportingOverflow(name.components.count)
            guard !nextEntryCount.overflow, nextEntryCount.partialValue <= maximumEntries else {
                throw SFTPError.directoryListingEntryLimitExceeded(maximumEntries)
            }

            var nextMetadataBytes = metadataBytes
            for component in name.components {
                let componentBytes = component.directoryListingMetadataBytes
                let sum = nextMetadataBytes.addingReportingOverflow(componentBytes)
                guard !sum.overflow, sum.partialValue <= maximumMetadataBytes else {
                    throw SFTPError.directoryListingMetadataLimitExceeded(maximumMetadataBytes)
                }
                nextMetadataBytes = sum.partialValue
            }
            entryCount = nextEntryCount.partialValue
            metadataBytes = nextMetadataBytes
            if let onBatch {
                deliveredFilenames.append(contentsOf: name.components.lazy.map(\.filename))
                try await onBatch(name.components)
            } else {
                names.append(name)
            }
        }
        func fill() {
            while failure == nil, closing == nil, inFlight.count < window {
                if Task.isCancelled { failure = CancellationError(); return }
                inFlight.append(self.sendRequestFuture(.readdir(.init(requestId: self.allocateRequestId(), handle: handle.handle))))
            }
        }
        fill()
        while let next = inFlight.popFirst() {
            do {
                let response = try await next.get()
                guard failure == nil else { continue }
                switch response {
                case .name(let name) where closing == nil:
                    // RemoteFiles: a server with nothing left to list answers EOF (SFTP v3, section 6.7). A
                    // batch with no names moves neither limit and refills the window, so a server answering
                    // every READDIR with one kept the listing running for as long as it liked.
                    guard !name.components.isEmpty else { throw SFTPError.invalidResponse }
                    try await append(name)
                    // Any request sent now keeps the listing waiting a round trip for its reply, even if the
                    // next answer is the EOF. Half a window still keeps the server busy, so top up from there.
                    if inFlight.count <= window / 2 { fill() }
                case .name(let name):
                    // Only a server that reorders one handle's requests, or rewinds after EOF, answers names
                    // after EOF. Keep those not already returned, so no entry is lost or repeated.
                    var seen = returned ?? Set(names.flatMap { $0.components.map(\.filename) } + deliveredFilenames)
                    let fresh = name.components.filter { seen.insert($0.filename).inserted }
                    returned = seen
                    if !fresh.isEmpty { try await append(.init(requestId: name.requestId, components: fresh)) }
                case .status(let status) where status.errorCode == .eof && closing == nil:
                    closing = self.sendRequestFuture(.closeFile(.init(requestId: self.allocateRequestId(), handle: handle.handle)))
                case .status(let status) where status.errorCode == .eof:
                    break
                default:
                    throw SFTPError.invalidResponse
                }
            } catch is SFTPMessage.Status where closing != nil {
                // A server may reject READDIR on an exhausted or closed handle; the listing is already complete.
            } catch {
                failure = failure ?? error
            }
        }
        if let failure {
            _ = try? await (closing ?? self.sendRequestFuture(.closeFile(.init(requestId: self.allocateRequestId(), handle: handle.handle)))).get()
            throw failure
        }

        // RemoteFiles: close the directory handle so a reused SFTP channel does not accumulate handles.
        // The inbound handler passes `.eof` statuses through as responses, so require `.ok` explicitly.
        let close = closing ?? self.sendRequestFuture(.closeFile(.init(requestId: self.allocateRequestId(), handle: handle.handle)))
        if let deferringClose {
            // The listing is complete. The caller retires the channel if this fails.
            deferringClose(close.flatMapThrowing { response in
                guard case .status(let status) = response else { throw SFTPError.invalidResponse }
                guard status.errorCode == .ok else { throw SFTPError.errorStatus(status) }
            })
            return names
        }
        guard case .status(let status) = try await close.get() else {
            throw SFTPError.invalidResponse
        }
        guard status.errorCode == .ok else {
            throw SFTPError.errorStatus(status)
        }

        return names
    }
    
    /// RemoteFiles: queues REALPATH at once and returns without waiting, so that it travels with the next
    /// request. Event-loop tasks run in submission order, so requests reach the server in the order issued.
    public func sendRealPath(atPath path: String) -> EventLoopFuture<String> {
        sendRequestFuture(.realpath(.init(requestId: allocateRequestId(), path: path))).flatMapThrowing { response in
            guard case .name(let name) = response else { throw SFTPError.invalidResponse }
            return name.path
        }
    }

    /// RemoteFiles: queues READLINK at once and returns without waiting.
    public func sendReadSymbolicLink(atPath path: String) -> EventLoopFuture<String> {
        sendRequestFuture(.readlink(.init(requestId: allocateRequestId(), path: path))).flatMapThrowing { response in
            guard case .name(let target) = response, target.components.count == 1 else { throw SFTPError.invalidResponse }
            return target.path
        }
    }

    /// RemoteFiles: queues STAT at once and returns without waiting.
    public func sendAttributes(at filePath: String) -> EventLoopFuture<SFTPFileAttributes> {
        sendRequestFuture(.stat(.init(requestId: allocateRequestId(), path: filePath))).flatMapThrowing { response in
            guard case .attributes(let attributes) = response else { throw SFTPError.invalidResponse }
            return attributes.attributes
        }
    }

    /// RemoteFiles: queues LSTAT at once and returns without waiting. Unlike STAT it describes a symbolic link
    /// itself, which is what a caller about to remove or rename the name needs to know.
    public func sendLinkAttributes(at filePath: String) -> EventLoopFuture<SFTPFileAttributes> {
        sendRequestFuture(.lstat(.init(requestId: allocateRequestId(), path: filePath))).flatMapThrowing { response in
            guard case .attributes(let attributes) = response else { throw SFTPError.invalidResponse }
            return attributes.attributes
        }
    }

    /// RemoteFiles: queues REMOVE at once and returns without waiting, so many removals share a round trip.
    public func sendRemove(at filePath: String) -> EventLoopFuture<Void> {
        sendRequestFuture(.remove(.init(requestId: allocateRequestId(), filename: filePath)))
            .flatMapThrowing { try Self.requireOK($0) }
    }

    /// RemoteFiles: queues RMDIR at once and returns without waiting.
    public func sendRemoveDirectory(at filePath: String) -> EventLoopFuture<Void> {
        sendRequestFuture(.rmdir(.init(requestId: allocateRequestId(), filePath: filePath)))
            .flatMapThrowing { try Self.requireOK($0) }
    }

    /// RemoteFiles: queues a version 3 RENAME at once and returns without waiting.
    public func sendRename(at oldPath: String, to newPath: String) -> EventLoopFuture<Void> {
        sendRequestFuture(.rename(.init(requestId: allocateRequestId(), oldPath: oldPath, newPath: newPath, flags: 0)))
            .flatMapThrowing { try Self.requireOK($0) }
    }

    /// RemoteFiles: queues `posix-rename@openssh.com` at once and returns without waiting.
    public func sendPosixRename(at oldPath: String, to newPath: String) -> EventLoopFuture<Void> {
        sendRequestFuture(.posixRename(.init(requestId: allocateRequestId(), oldPath: oldPath, newPath: newPath)))
            .flatMapThrowing { try Self.requireOK($0) }
    }

    /// RemoteFiles: queues OPENDIR at once and returns without waiting.
    public func sendOpenDirectory(atPath path: String) -> EventLoopFuture<ByteBuffer> {
        sendRequestFuture(.opendir(.init(requestId: allocateRequestId(), handle: path))).flatMapThrowing { response in
            guard case .handle(let handle) = response else { throw SFTPError.invalidResponse }
            return handle.handle
        }
    }

    /// RemoteFiles: queues one READDIR on a handle from `sendOpenDirectory`. `nil` is the end of the folder.
    public func sendReadDirectory(handle: ByteBuffer) -> EventLoopFuture<[SFTPPathComponent]?> {
        sendRequestFuture(.readdir(.init(requestId: allocateRequestId(), handle: handle))).flatMapThrowing { response in
            switch response {
            case .name(let name):
                // A batch with no names would keep a caller reading for as long as the server liked.
                guard !name.components.isEmpty else { throw SFTPError.invalidResponse }
                return name.components
            case .status(let status) where status.errorCode == .eof: return nil
            default: throw SFTPError.invalidResponse
            }
        }
    }

    /// RemoteFiles: queues CLOSE for a handle from `sendOpenDirectory`.
    public func sendCloseDirectory(handle: ByteBuffer) -> EventLoopFuture<Void> {
        sendRequestFuture(.closeFile(.init(requestId: allocateRequestId(), handle: handle)))
            .flatMapThrowing { try Self.requireOK($0) }
    }

    /// RemoteFiles: queues OPEN at once and returns without waiting. `attributes` apply to a file it creates.
    public func sendOpenFile(filePath: String, flags: SFTPOpenFileFlags, attributes: SFTPFileAttributes = .none) -> EventLoopFuture<SFTPFile> {
        sendRequestFuture(.openFile(.init(requestId: allocateRequestId(), filePath: filePath, pFlags: flags, attributes: attributes)))
            .flatMapThrowing { response in
                guard case .handle(let handle) = response else { throw SFTPError.invalidResponse }
                return SFTPFile(client: self, path: filePath, handle: handle.handle)
            }
    }

    /// Get the attributes of a file on the SFTP server.
    ///
    /// - Parameter filePath: Path to the file
    /// - Returns: File attributes including size, permissions, etc
    /// - Throws: SFTPError if the file doesn't exist or request fails
    ///
    /// ## Example
    /// ```swift
    /// let attrs = try await sftp.getAttributes(at: "test.txt")
    /// print("Size:", attrs.size)
    /// print("Permissions:", attrs.permissions)
    /// print("Modified:", attrs.modificationTime)
    /// ```
    public func getAttributes(
        at filePath: String
    ) async throws -> SFTPFileAttributes {
        self.logger.info("SFTP requesting file attributes at '\(filePath)'")
        
        let response = try await sendRequest(.stat(.init(
            requestId: allocateRequestId(),
            path: filePath
        )))
        
        guard case .attributes(let attributes) = response else {
            self.logger.warning("SFTP server returned bad response to open file request, this is a protocol error")
            throw SFTPError.invalidResponse
        }
        
        return attributes.attributes
    }
    
    /// Open a file at the specified path on the SFTP server.
    ///
    /// - Parameters:
    ///   - filePath: Path to the file
    ///   - flags: File open flags (.read, .write, .create, etc)
    ///   - attributes: File attributes to set if creating file
    /// - Returns: An SFTPFile object for performing operations
    /// - Throws: SFTPError if open fails
    ///
    /// ## Example
    /// ```swift
    /// // Open file for reading
    /// let file = try await sftp.openFile(
    ///     filePath: "test.txt",
    ///     flags: .read
    /// )
    /// 
    /// // Read entire contents
    /// let data = try await file.readToEnd()
    /// 
    /// // Don't forget to close
    /// try await file.close()
    /// ```
    public func openFile(
        filePath: String,
        flags: SFTPOpenFileFlags,
        attributes: SFTPFileAttributes = .none
    ) async throws -> SFTPFile {
        self.logger.info("SFTP requesting to open file at '\(filePath)' with flags \(flags)")
        
        let response = try await sendRequest(.openFile(.init(
            requestId: self.allocateRequestId(),
            filePath: filePath,
            pFlags: flags,
            attributes: attributes
        )))

        guard case .handle(let handle) = response else {
            self.logger.warning("SFTP server returned bad response to open file request, this is a protocol error")
            throw SFTPError.invalidResponse
        }
            
        self.logger.debug("SFTP opened file \(filePath), file handle \(handle.handle.sftpHandleDebugDescription)")
        return SFTPFile(client: self, path: filePath, handle: handle.handle)
    }
    
    /// Open and automatically close a file with the given closure.
    ///
    /// - Parameters:
    ///   - filePath: Path to the file
    ///   - flags: File open flags (.read, .write, .create, etc)
    ///   - attributes: File attributes to set if creating file
    ///   - closure: Operation to perform with the open file
    /// - Returns: The value returned by the closure
    /// - Throws: SFTPError if open fails or closure throws
    ///
    /// ## Example
    /// ```swift
    /// // Read file contents
    /// let contents = try await sftp.withFile(
    ///     filePath: "test.txt",
    ///     flags: .read
    /// ) { file in
    ///     try await file.readToEnd()
    /// }
    /// 
    /// // Write file contents
    /// try await sftp.withFile(
    ///     filePath: "new.txt",
    ///     flags: [.write, .create]
    /// ) { file in
    ///     try await file.write(ByteBuffer(string: "Hello World"))
    /// }
    /// ```
    public func withFile<R>(
        filePath: String,
        flags: SFTPOpenFileFlags,
        attributes: SFTPFileAttributes = .none,
        _ closure: @escaping @Sendable (SFTPFile) async throws -> R
    ) async throws -> R {
        let file = try await self.openFile(filePath: filePath, flags: flags, attributes: attributes)
        
        do {
            let result = try await closure(file)
            try await file.close() // should we ignore errors from this? always been a question for the close(2) syscall too
            return result
        } catch {
            try await file.close() // if this errors, should we throw it as an underlying error? or just ignore?
            throw error
        }
    }
    
    /// Create a directory at the specified path.
    ///
    /// - Parameters:
    ///   - path: Path where directory should be created
    ///   - attributes: Attributes to set on the new directory
    /// - Throws: SFTPError if creation fails
    ///
    /// ## Example
    /// ```swift
    /// // Create simple directory
    /// try await sftp.createDirectory(atPath: "new_folder")
    /// 
    /// // Create with specific permissions
    /// try await sftp.createDirectory(
    ///     atPath: "private_folder",
    ///     attributes: .init(permissions: 0o700)
    /// )
    /// ```
    public func createDirectory(
        atPath path: String,
        attributes: SFTPFileAttributes = .none
    ) async throws {
        self.logger.info("SFTP requesting mkdir at '\(path)'")
        
        try Self.requireOK(try await sendRequest(.mkdir(.init(
            requestId: self.allocateRequestId(),
            filePath: path,
            attributes: attributes
        ))))
        
        self.logger.debug("SFTP created directory \(path)")
    }

    /// Remove a file at the specified path.
    ///
    /// - Parameter filePath: Path to the file to remove
    /// - Throws: SFTPError if removal fails
    ///
    /// ## Example
    /// ```swift
    /// try await sftp.remove(at: "file_to_delete.txt")
    /// ```
    public func remove(
        at filePath: String
    ) async throws {
        self.logger.info("SFTP requesting remove file at '\(filePath)'")

        try Self.requireOK(try await sendRequest(.remove(.init(
            requestId: allocateRequestId(),
            filename: filePath
        ))))

        self.logger.debug("SFTP removed file at \(filePath)")
    }

    /// Remove a directory at the specified path.
    ///
    /// - Parameter filePath: Path to the directory to remove
    /// - Throws: SFTPError if removal fails
    ///
    /// ## Example
    /// ```swift
    /// try await sftp.rmdir(at: "empty_directory")
    /// ```
    public func rmdir(
        at filePath: String
    ) async throws {
        self.logger.info("SFTP requesting remove directory at '\(filePath)'")

        // RemoteFiles: upstream discarded the reply, so a directory the server refused to remove counted as removed.
        try Self.requireOK(try await sendRequest(.rmdir(.init(
            requestId: allocateRequestId(),
            filePath: filePath
        ))))

        self.logger.debug("SFTP removed directory at \(filePath)")
    }

    /// Rename a file or directory.
    ///
    /// - Parameters:
    ///   - oldPath: Current path of the file
    ///   - newPath: Desired new path
    ///   - flags: Must be zero. RemoteFiles: flags belong to SFTP version 5 and this client speaks version 3,
    ///     whose rename has none, so asking for any is refused before a request is sent.
    /// - Throws: SFTPError if rename fails
    ///
    /// ## Example
    /// ```swift
    /// try await sftp.rename(
    ///     at: "old_name.txt",
    ///     to: "new_name.txt"
    /// )
    /// ```
    public func rename(
        at oldPath: String,
        to newPath: String,
        flags: UInt32 = 0
    ) async throws {
        try Self.requireNoRenameFlags(flags)
        self.logger.info("SFTP requesting rename file at '\(oldPath)' to '\(newPath)'")

        try Self.requireOK(try await sendRequest(.rename(.init(
            requestId: allocateRequestId(),
            oldPath: oldPath,
            newPath: newPath,
            flags: flags
        ))))

        self.logger.debug("SFTP renamed file at \(oldPath) to \(newPath)")
    }

    /// RemoteFiles: a version 3 rename carries no flags, so a caller that wants some must not be told a plain
    /// rename did what it asked.
    static func requireNoRenameFlags(_ flags: UInt32) throws {
        guard flags == 0 else { throw SFTPError.unsupportedVersion(.v3) }
    }

    /// RemoteFiles: both handles must belong to this SFTP channel.
    public func copyData(from source: SFTPFile, readOffset: UInt64, length: UInt64,
                         to destination: SFTPFile, writeOffset: UInt64) async throws {
        guard source.client === self, destination.client === self, source.isActive, destination.isActive else {
            throw SFTPError.fileHandleInvalid
        }
        try Self.requireOK(try await sendRequest(.copyData(.init(
            requestId: allocateRequestId(), source: source.handle, readOffset: readOffset,
            length: length, destination: destination.handle, writeOffset: writeOffset
        ))))
    }

    /// RemoteFiles: renames with `posix-rename@openssh.com`, which replaces an existing `newPath` atomically.
    /// A server without the extension answers `unsupportedOperation` (thrown as its status).
    public func posixRename(at oldPath: String, to newPath: String) async throws {
        try Self.requireOK(try await sendRequest(.posixRename(.init(
            requestId: allocateRequestId(),
            oldPath: oldPath,
            newPath: newPath
        ))))
    }

    /// RemoteFiles: gives `oldPath` a second name with `hardlink@openssh.com`. Unlike RENAME, whose handling
    /// of a taken name differs between servers, this refuses an existing `newPath` in one step wherever it
    /// is supported. A server without the extension answers `unsupportedOperation` (thrown as its status).
    public func hardLink(at oldPath: String, to newPath: String) async throws {
        try Self.requireOK(try await sendRequest(.posixRename(.init(
            requestId: allocateRequestId(),
            oldPath: oldPath,
            newPath: newPath,
            request: SFTPMessage.PosixRename.hardLinkName
        ))))
    }

    /// RemoteFiles: the inbound handler lets `eof` through as well as `ok`, and a request that changes the
    /// server must not count anything but `ok` as done.
    private static func requireOK(_ response: SFTPResponse) throws {
        guard case .status(let status) = response else { throw SFTPError.invalidResponse }
        guard status.errorCode == .ok else { throw SFTPError.errorStatus(status) }
    }

    /// Get the canonical absolute path.
    ///
    /// - Parameter path: Path to resolve
    /// - Returns: Absolute canonical path
    /// - Throws: SFTPError if path resolution fails
    ///
    /// ## Example
    /// ```swift
    /// // Resolve current directory
    /// let pwd = try await sftp.getRealPath(atPath: ".")
    /// 
    /// // Resolve relative path
    /// let absolute = try await sftp.getRealPath(atPath: "../some/path")
    /// ```
    public func getRealPath(atPath path: String) async throws -> String {
        guard case let .name(realpath) = try await sendRequest(.realpath(.init(requestId: self.allocateRequestId(), path: path))) else {
            self.logger.warning("SFTP server returned bad response to open file request, this is a protocol error")
            throw SFTPError.invalidResponse
        }
        return realpath.path
    }

    /// Reads a symbolic link target without resolving it.
    public func readSymbolicLink(atPath path: String) async throws -> String {
        guard case let .name(target) = try await sendRequest(.readlink(.init(requestId: self.allocateRequestId(), path: path))),
              target.components.count == 1 else { throw SFTPError.invalidResponse }
        return target.path
    }


}

extension SSHClient {
    /// Open a SFTP subchannel over the SSH connection using the `sftp` subsystem.
    ///
    /// - Parameters:
    ///   - logger: A logger to use for logging SFTP operations. Creates a new logger by default.
    ///   - closure: A closure to execute with the opened SFTP client. The client is automatically closed when the closure returns.
    ///
    /// ## Logging levels
    /// Several events in the lifetime of an SFTP connection are logged to the provided logger at various levels:
    /// - `.critical`, `.error`: Unused.
    /// - `.warning`: Logs non-`ok` SFTP status responses and SSH-level errors.
    /// - `.info`: Logs major interesting events in the SFTP connection lifecycle (opened, closed, etc.)
    /// - `.debug`: Logs detailed connection events (opened file, read from file, wrote to file, etc.)
    /// - `.trace`: Logs a protocol-level packet trace.
    ///
    /// ## Example
    /// ```swift
    /// let client = try await SSHClient(/* ... */)
    /// 
    /// try await client.withSFTP { sftp in
    ///     // List directory contents
    ///     let contents = try await sftp.listDirectory(atPath: "/home/user")
    ///     
    ///     // Read a file
    ///     try await sftp.withFile(filePath: "test.txt", flags: .read) { file in
    ///         let data = try await file.readToEnd()
    ///         print(String(buffer: data))
    ///     }
    /// }
    /// ```
    public func withSFTP<ReturnType>(
        logger: Logger = .init(label: "nl.orlandos.citadel.sftp"),
        _ closure: @escaping @Sendable (SFTPClient) async throws -> ReturnType
    ) async throws -> ReturnType {
        let client = try await self.openSFTP(logger: logger)
        do {
            let result = try await closure(client)
            try await client.close()
            return result
        } catch {
            try await client.close()
            throw error
        }
    }
    
    /// Open a SFTP subchannel over the SSH connection using the `sftp` subsystem.
    ///
    /// - Parameters:
    ///   - logger: A logger to use for logging SFTP operations. Creates a new logger by default.
    /// - Returns: An initialized SFTP client
    /// - Throws: SFTPError if connection fails or version is unsupported
    ///
    /// ## Example
    /// ```swift
    /// let client = try await SSHClient(/* ... */)
    /// let sftp = try await client.openSFTP()
    /// 
    /// // Use SFTP client
    /// let contents = try await sftp.listDirectory(atPath: "/home/user")
    /// 
    /// // Remember to close when done
    /// try await sftp.close()
    /// ```
    public func openSFTP(
        logger: Logger = .init(label: "nl.orlandos.citadel.sftp")
    ) async throws -> SFTPClient {
        try await eventLoop.flatSubmit { [eventLoop, sshHandler = session.sshHandler] in
            let createChannel = eventLoop.makePromise(of: Channel.self)
            let createClient = eventLoop.makePromise(of: SFTPClient.self)
            let timeoutCheck = eventLoop.makePromise(of: Void.self)
            
            sshHandler.value.createChannel(createChannel) { channel, _ in
                SFTPClient.setupChannelHanders(channel: channel, logger: logger)
                    .map { client in
                        createClient.succeed(client)
                    }
            }
            
            timeoutCheck.futureResult.whenFailure { _ in
                logger.warning("SFTP subsystem request or initialize message received no reply after 15 seconds. Likely the result of opening too many SFTPClient handles.")
            }
            
            eventLoop.scheduleTask(in: .seconds(15)) {
                timeoutCheck.fail(SFTPError.missingResponse)
                createChannel.fail(SFTPError.missingResponse)
                createClient.fail(SFTPError.missingResponse)
            }
            
            return createChannel.futureResult.flatMap { channel in
                let openSubsystem = eventLoop.makePromise(of: Void.self)

                logger.debug("SFTP requesting subsystem")

                channel.triggerUserOutboundEvent(
                    SSHChannelRequestEvent.SubsystemRequest(
                        subsystem: "sftp",
                        wantReply: true
                    ),
                    promise: openSubsystem
                )
                return openSubsystem.futureResult
            }.flatMap {
                logger.debug("SFTP subsystem request completed")
                return createClient.futureResult
            }.flatMap { (client: SFTPClient) in
                timeoutCheck.succeed(())
                
                let initializeMessage = SFTPMessage.initialize(.init(version: .v3))
                
                logger.debug("SFTP start with version \(SFTPProtocolVersion.v3)")
                logger.trace("SFTP OUT: \(initializeMessage.debugDescription)")
                //logger.trace("SFTP OUT: \(initializeMessage.debugRawBytesRepresentation)")

                return client.channel.writeAndFlush(initializeMessage).flatMap {
                    return client.responses.sftpVersion.futureResult
                }.flatMapThrowing { serverVersion in
                    guard serverVersion.version >= .v3 else {
                        logger.warning("SFTP ERROR: Server version is unrecognized: \(serverVersion.version.rawValue)")
                        throw SFTPError.unsupportedVersion(serverVersion.version)
                    }
                    
                    client.extensions.withLockedValue { $0 = serverVersion.extensionData }
                    logger.info("SFTP connection opened and ready")
                    return client
                }
            }
        }.get()
    }
}

private extension SFTPPathComponent {
    /// A conservative accounting of heap-backed decoded metadata retained by a directory listing.
    var directoryListingMetadataBytes: Int {
        var bytes = MemoryLayout<SFTPPathComponent>.stride
        for value in [filename, longname] {
            let sum = bytes.addingReportingOverflow(value.utf8.count)
            if sum.overflow { return .max }
            bytes = sum.partialValue
        }
        for (key, value) in attributes.extended {
            let element = bytes.addingReportingOverflow(MemoryLayout<(String, String)>.stride)
            if element.overflow { return .max }
            bytes = element.partialValue
            for string in [key, value] {
                let sum = bytes.addingReportingOverflow(string.utf8.count)
                if sum.overflow { return .max }
                bytes = sum.partialValue
            }
        }
        return bytes
    }
}

/// A tracker for in-flight SFTP requests. Request IDs are allocated by `SFTPClient`.
final class SFTPResponses: Sendable {
    let _initialized: NIOLockedValueBox<Bool> = NIOLockedValueBox<Bool>(false)
    var isInitialized: Bool {
        get { _initialized.withLockedValue { $0 } }
        set { _initialized.withLockedValue { $0 = newValue } }
    }
    let sftpVersion: EventLoopPromise<SFTPMessage.Version>
    let _responses = NIOLockedValueBox<[UInt32: EventLoopPromise<SFTPResponse>]>([:])
    var responses: [UInt32: EventLoopPromise<SFTPResponse>] {
        get { _responses.withLockedValue { $0 } }
        set { _responses.withLockedValue { $0 = newValue } }
    }
    
    init(sftpVersion: EventLoopPromise<SFTPMessage.Version>) {
        self.sftpVersion = sftpVersion
        
        sftpVersion.futureResult.whenSuccess { [weak self] _ in
            self?.isInitialized = true
        }
    }
    
    func close() {
        self.isInitialized = false
        self.sftpVersion.fail(SFTPError.connectionClosed)
        
        for promise in self.responses.values {
            promise.fail(SFTPError.connectionClosed)
        }
    }

    deinit {
        close()
    }
}
