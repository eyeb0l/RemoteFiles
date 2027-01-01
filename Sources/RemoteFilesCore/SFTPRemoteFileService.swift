import Darwin
import Foundation
import Citadel
import Crypto
import Logging
import NIOCore
import NIOPosix
import NIOSSH
import os

/// SFTP adapter for one server at a time (`MultiHostFileService` keeps one of these for each server).
/// Everything but uploads (`uploadFile`, `removePartialUpload`) and the changes in `SFTPFileManagement.swift`
/// (`deleteItems`, `moveItems`, `saveFile`) only reads. The SSH connection is reused, and
/// listings, metadata and document reads share one SFTP channel per session. Streaming downloads and
/// uploads own a child channel, so cancelling one also releases all of its remote file handles.
public actor SFTPRemoteFileService: RemoteFileService, KeyExchangeReporting, ProgressiveFolderListing, FolderWalking, BackgroundFolderListing, ServerFolderSearching, RemoteFileSessionClosing, HostKeyAttesting,
    SnapshotBatchDownloading, OverlappedRemoteFileDownloading {
    private let identityStore: IdentityStore
    private let credentials: SSHSessionCredentials
    private let trustStore: HostTrustStore
    private let metadataStore: MetadataStore
    private let timeoutSeconds: UInt64
    /// Applies to the first handshake, replacement connections and every rekey.
    private var folderKeys: ServerHostKeys?
    /// Only a folder job has a private host. Its first directory operation can start
    /// the file channel's handshake before the first member is ready for admission.
    private var expectsFolderFiles = false
    private var folderOpening: (session: LiveSession, task: Task<SFTPClient, Error>)?
    private weak var folderBatch: SnapshotTransferBatch?
    private var folderOpenTimedOut = false

    func prepareForFolder(_ job: FolderTransfer) async throws {
        #if REMOTEFILES_SFTP_BENCHMARK
        if let keys = folderKeys, let active, active.hostKeys == keys, job.matches(active.profile, trusted: keys),
           keys == (await trustedHostKeys(for: job.profile)) { return }
        #endif
        try Task.checkCancellation()
        guard let keys = job.trusted, keys == (await trustedHostKeys(for: job.profile)),
              let saved = await metadataStore.snapshot().connections.first(where: { $0.id == job.profile.id }),
              job.matches(saved, trusted: keys),
              (job.profile.jumpHost == nil) == (keys.jumpHost == nil),
              active == nil, pending == nil, retired.isEmpty, folderKeys == nil else {
            throw FolderTransferFailure.changed
        }
        folderKeys = keys
        expectsFolderFiles = !job.sealing
    }

    /// The directory channel has its slot already. Try one more on that connection,
    /// without reclaiming a slot, borrowing one or issuing any file request. Only an
    /// admitted file can act on a refusal, under the usual batch deadline.
    private func startFolderChannel(on session: LiveSession) {
        guard expectsFolderFiles, !Task.isCancelled, active === session, session.isOpen,
              session.hostKeys == folderKeys, !session.lendsForeground else { return }
        expectsFolderFiles = false
        folderOpening = (session, Task {
            try Task.checkCancellation()
            do {
                return try await session.client.openSFTP(logger: Self.sftpLogger())
            } catch SFTPError.missingResponse {
                // Citadel may have timed out before SSH confirmed CHANNEL_OPEN.
                // A late child would have no owner. End this private attempt
                // even if no file has yet claimed the speculative task.
                if self.active === session { self.folderOpenTimedOut = true }
                session.control.close()
                throw RemoteFileError.timedOut
            }
        })
    }

    /// A file and a replacement directory channel can both need this slot.
    /// Transfer ownership on the service actor, before waiting for the result.
    private func takeFolderChannel(on session: LiveSession) -> Task<SFTPClient, Error>? {
        guard let opening = folderOpening, opening.session === session else { return nil }
        folderOpening = nil
        return opening.task
    }

    func finishFolderTransfer(_ batch: SnapshotTransferBatch) async {
        expectsFolderFiles = false
        await endSnapshotBatch(batch)
        // An empty, failed or interrupted discovery can leave an unclaimed open.
        // Close the job's socket before waiting, including if INIT never answered.
        let unused = folderOpening
        folderOpening = nil
        unused?.task.cancel()
        closeSessionPreservingUnlockedIdentities()
        if let unused {
            // The normal batch counts its first attempt when it claims the open.
            measurements.sftpChannels += 1
            unused.session.control.close()
            if let client = try? await unused.task.value { try? await client.closeFuture.get() }
        }
    }
    private var active: LiveSession?
    private var pending: ConnectionAttempt?
    /// Connections given up because they went silent, until what is still running on them has ended. See `retire`.
    private var retired: [LiveSession] = []
    /// Counts closings somebody asked for: Disconnect, the background, an edited connection. See `mayRepeat`.
    private var requestedClosings: UInt64 = 0
    private var generation: UInt64 = 0
    private var measurements = TransportMetrics()
    /// Managed transfers fail after this long without receiving file bytes.
    private var managedTransferIdle: Duration = .seconds(60)
    /// How long an operation may take to drain after its channel was asked to close
    /// before the connection's socket is closed too. See `performOnDedicatedChannel`.
    private var dedicatedCloseGrace: Duration = .seconds(5)
    /// How often a transfer reports its progress. Its start, first bytes and end always report.
    private var progressInterval: Duration = .milliseconds(100)
    private var transferWindowLimit = transferReadWindowLimit
    private var transferWindowFloor = transferReadWindow

    public init(identityStore: IdentityStore, trustStore: HostTrustStore,
                metadataStore: MetadataStore, timeoutSeconds: UInt64 = 15,
                credentials: SSHSessionCredentials = .init()) {
        self.credentials = credentials
        self.identityStore = identityStore
        self.trustStore = trustStore
        self.metadataStore = metadataStore
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    public func metrics() -> TransportMetrics { measurements }
    /// Lets a test wait for requests to join a connection being opened before cancelling one.
    var connectionWaiterCount: Int { pending?.waiterCount ?? 0 }
    func channelOpenWaiterCount(in batch: SnapshotTransferBatch) -> Int { batch.pendingOpen?.waiters.count ?? 0 }
    func hasPendingChannelOpen(in batch: SnapshotTransferBatch) -> Bool { batch.pendingOpen != nil }
    var openingForegroundChannel: Bool { active?.openingSFTP[.foreground] != nil }
    var queuedFolderFiles: Int {
        guard let active, active.foregroundLoan?.drained != nil else { return 0 }
        return active.pendingFolderOpen?.waiters.count ?? 0
    }
    var foregroundLoanWaiterCount: Int { active?.foregroundLoan?.waiters.count ?? 0 }
    var activeTransferChannelCount: Int { active?.transferChannels.count ?? 0 }
    var foregroundChannelUserCount: Int { active?.sftp[.foreground]?.users ?? 0 }
    var waitingForForegroundUsers: Bool { active?.foregroundLoan?.drained != nil }
    var retiredDirectoryWaiters: Int {
        if folderKeys == nil { return active?.metadataReplacements?.waiters.count ?? 0 }
        return active?.retiredDirectory?.replacements?.waiters.count ?? 0
    }

    /// Shortens transfer timings so tests need not wait the production intervals.
    func setTransferTimings(idle: Duration, closeGrace: Duration) {
        managedTransferIdle = idle; dedicatedCloseGrace = closeGrace
    }
    /// How long a read waits without a byte from the server before asking it for a sign of life, and how long
    /// it then waits, at least, before opening another connection. See `performRead`.
    private var silenceLimits: (beforeProbe: Duration, afterProbe: Duration) = (.seconds(1), .seconds(2))
    func setSilenceLimits(beforeProbe: Duration, afterProbe: Duration) { silenceLimits = (beforeProbe, afterProbe) }
    func setProgressInterval(_ interval: Duration) { progressInterval = interval }
    /// Lets a test replace a file as a server without `posix-rename@openssh.com` has to.
    func setReplacesWithPosixRename(_ value: Bool) { replacesWithPosixRename = value }
    private(set) var replacesWithPosixRename = true
    /// Lets a test name a file as a server without `hardlink@openssh.com` has to.
    func setPublishesWithHardLinks(_ value: Bool) { publishesWithHardLinks = value }
    private var publishesWithHardLinks = true
    private(set) var usesServerCopyData = true
    func setUsesServerCopyData(_ value: Bool) { usesServerCopyData = value }
    /// Lets a benchmark compare fixed and growing read windows in one process.
    func setTransferWindow(floor: Int, limit: Int) { transferWindowFloor = floor; transferWindowLimit = limit }

    func searchFolders(query: String, root: String, profile: ConnectionProfile, includeHidden: Bool,
                       limits: RemoteFolderSearch.Limits, content: RemoteFolderSearch.ContentLimits?,
                       options: SearchQueryOptions, partial: @escaping @Sendable (RemoteFolderSearch.Update) -> Void) async throws -> RemoteFolderSearch.Update? {
        do {
            try ServerFolderSearch.validate(query: query, root: root, limits: limits, content: content, options: options)
        } catch ServerFolderSearch.Failure.unsupported { return nil }
        let session = try await session(for: profile)
        guard !session.serverSearchUnavailable else { return nil }
        measurements.serverSearchAttempts += 1
        var retried = false
        while true {
            // Channels of an earlier search, cancelled or finished, that the server may not have freed yet.
            let earlier = session.helperChannels.count, expectsRoom = retried
            do {
                let timeout = UInt64(limits.timeLimit.components.seconds + 1) + timeoutSeconds
                let helperChannels = session.helperChannels
                let (update, bytes) = try await performOnDedicatedChannel(session: session, timeout: timeout, purpose: .search(expectsRoom: expectsRoom)) { sftp in
                    let identity = try await Self.searchIdentity(root: root, sftp: sftp)
                    // The root stays held until the helper has finished with it.
                    defer { _ = identity.directory.sendClose() }
                    let helper = try ServerFolderSearch.helper(query: query, root: root, includeHidden: includeHidden,
                        limits: limits, content: content, options: options, identity: identity.value)
                    let decoder = ServerFolderSearch.OutputDecoder(query: query, root: root, includeHidden: includeHidden, limits: limits, content: content, options: options)
                    return try await self.retryingRefusal(session, expected: expectsRoom) {
                        try await Self.streamSearchCommand(client: session.client, helper: helper, timeout: timeout, decoder: decoder,
                                                           partial: partial, onChannel: { helperChannels.add($0.closeFuture) })
                    }
                }
                try Task.checkCancellation()
                guard session.client.isConnected else { throw RemoteFileError.connectionEnded }
                measurements.bytesReceived += bytes
                measurements.serverSearchOperations += 1
                return update
            } catch {
                try Task.checkCancellation()
                guard session.client.isConnected else { throw RemoteFileError.connectionEnded }
                // Failed capability checks are remembered only for this authenticated session.
                // Connection loss, deadlines and trust errors are never disguised as unsupported search.
                switch error {
                case let failure as SearchRootFailure:
                    throw Self.mapped(failure.underlying) // About this folder, not about what the server can do.
                case is SearchRootUnreadable:
                    // Also about this folder: the walk says what is wrong with it, and other folders keep the helper.
                    return nil
                case ServerFolderSearch.Failure.resourceLimit:
                    // Candidate or entry caps fall back to the SFTP walk for this search without
                    // marking the helper unavailable for smaller folders or later queries.
                    return nil
                case is ServerFolderSearch.Failure, is SSHClient.CommandFailed, is TTYSTDError:
                    session.serverSearchUnavailable = true
                    return nil
                case _ where Self.isChannelRefusal(error):
                    // The server limits session channels: a question of room, not of what it can run. The helper
                    // needs two beside browsing. Free what this connection can and try once more; remember the
                    // refusal only when browsing alone left no room, since transfers and closing channels pass.
                    await awaitHelperChannels(session)
                    if !retried {
                        retried = true
                        if earlier > 0 { continue }
                        if await reclaimWalk(for: session) { continue }
                    }
                    if session.transferChannels.count == 0, session.foregroundLoan == nil { session.serverSearchUnavailable = true }
                    return nil
                case let status as SFTPMessage.Status where [.failure, .unsupportedOperation, .noSuchFile, .permissionDenied].contains(status.errorCode):
                    session.serverSearchUnavailable = true
                    return nil
                case RemoteFileError.notFound, RemoteFileError.permissionDenied, RemoteFileError.unsupportedFile:
                    // No accessible procfs/descriptor capability: retain the ordinary SFTP search.
                    session.serverSearchUnavailable = true
                    return nil
                default: throw Self.mapped(error)
                }
            }
        }
    }

    /// After a refusal, lets the helper's channels close before SFTP search takes over, so that the slots they held
    /// are free for it. Bounded: a peer can hold a close until its process exits. (After other failures, browsing
    /// waits for them itself if the server refuses its channel; see `acquireSFTP`.)
    private func awaitHelperChannels(_ session: LiveSession) async {
        _ = await session.helperChannels.closed(within: dedicatedCloseGrace)
    }

    /// A shared OPEN must let each caller wait under its own deadline and cancellation.
    private struct OccupiedMetadata: Error {
        let channels: [SharedSFTPChannel]
        let refusal: Error
    }

    /// OpenSSH frees a session's slot only once that session's process has exited, a moment after its channel
    /// closed. Where this connection expects room (`expected`), a refusal while one of its own channels is still
    /// closing, or soon after one closed, is asked again, briefly, rather than taken for the server's limit.
    /// Nothing is sent on a refused channel, so asking again is safe.
    private func retryingRefusal<T: Sendable>(_ session: LiveSession, expected: Bool, replacingShared: Bool = false,
                                              occupiedBy directory: SharedSFTPChannel? = nil,
                                              _ open: @Sendable () async throws -> T) async throws -> T {
        let started = ContinuousClock.now
        let held = folderKeys == nil && replacingShared ? session.retiredForeground.filter(\.holdsSlot) : []
        var delay = Duration.milliseconds(25)
        while true {
            do { return try await open() } catch {
                guard expected, Self.isChannelRefusal(error), session.client.isConnected else { throw error }
                let withinGrace = started.duration(to: .now) < dedicatedCloseGrace
                if !held.isEmpty, held.allSatisfy(\.holdsSlot) {
                    // A different retired channel may already be closing. Give its
                    // slot the usual grace before waiting on the remaining users.
                    let otherSlot = session.sharedChannels.count > held.count
                        || session.sharedChannels.lastClosed.map { $0.duration(to: .now) < Self.slotReleaseAllowance } == true
                    if !withinGrace || !otherSlot { throw OccupiedMetadata(channels: held, refusal: error) }
                }
                // Let a different, recently returned slot settle first. The
                // retired directory cannot start CLOSE while its walk owns it.
                if folderKeys != nil, let directory, directory.client.isActive, !directory.closing.isSet {
                    // The adopted spare can itself be closing after a second
                    // failed probe, before the first CLOSE has been recorded.
                    let otherSlot = session.sharedChannels.count > 1
                        || session.mayStillHoldASlot(within: Self.slotReleaseAllowance, replacingShared: false)
                    if !withinGrace || !otherSlot { throw RetryFolderAdmission.directory(directory) }
                }
                guard withinGrace,
                      session.mayStillHoldASlot(within: Self.slotReleaseAllowance, replacingShared: replacingShared) else { throw error }
                try await Task.sleep(for: delay)
                delay = min(delay * 2, .milliseconds(400))
            }
        }
    }

    /// How long after one of this connection's channels closed its slot may still be counted.
    static let slotReleaseAllowance: Duration = .seconds(1)

    nonisolated static func isChannelRefusal(_ error: Error) -> Bool {
        (error as? NIOSSHError)?.type == .channelSetupRejected
    }

    nonisolated static func searchProcessPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[0].isEmpty && parts[1] == "proc"
            && !parts[2].isEmpty && parts[2].allSatisfy { $0.isASCII && $0.isNumber }
            && Int(parts[2]).map { $0 > 0 } == true
    }

    nonisolated static func searchRootHandle(process: String, root: String, before: [String: String],
                                             after: [String: String]) throws -> String {
        let added = after.filter { before[$0.key] == nil }
        guard searchProcessPath(process), added.count == 1, let descriptor = added.first,
              descriptor.value.utf8.elementsEqual(root.utf8) else { throw ServerFolderSearch.Failure.unsupported }
        return process + "/fd/" + descriptor.key
    }

    /// Descriptors looked for around the search root's OPEN, by number. The kernel gives out the lowest free
    /// number, so a server with more than this many open can't show a new one and falls back to the walk.
    static let searchDescriptorScan = 32

    /// Canonical strings alone cannot bind SFTP and exec namespaces. This private channel opens the search
    /// root and holds it, which pins its inode, and reads the kernel's mount and inode for that descriptor
    /// through its own procfs entries, so the helper can check it is looking at the same directory.
    ///
    /// Requests go together wherever nothing depends on an earlier answer: four round trips, where asking in
    /// turn took about thirty. Answers are still judged in the order that makes them safe, and a server that
    /// answers out of order can only fail the "one new descriptor" check, which falls back to the walk.
    nonisolated private static func searchIdentity(root: String, sftp: SFTPClient) async throws
        -> (value: ServerFolderSearch.RootIdentity, directory: SFTPFile) {
        let rootPath = sftp.sendRealPath(atPath: try validated(root))
        let processPath = sftp.sendRealPath(atPath: "/proc/self")
        do {
            guard try await rootPath.get().utf8.elementsEqual(root.utf8) else { throw RemoteDocumentLinkError.outsideConnection }
        } catch { throw SearchRootFailure(underlying: error) }
        let process = try await processPath.get()
        guard searchProcessPath(process) else { throw ServerFolderSearch.Failure.unsupported }
        // The scans sit either side of OPEN, so the only descriptor that can appear between them is the root's.
        let namespace = sftp.sendReadSymbolicLink(atPath: process + "/ns/mnt")
        let scan = { (0..<searchDescriptorScan).map { ("\($0)", sftp.sendReadSymbolicLink(atPath: process + "/fd/\($0)")) } }
        let scanBefore = scan()
        let opening = sftp.sendOpenFile(filePath: root, flags: .read)
        let scanAfter = scan()
        let directory: SFTPFile
        do { directory = try await opening.get() } catch {
            switch mapped(error) {
            case RemoteFileError.notFound, RemoteFileError.permissionDenied: throw SearchRootUnreadable()
            default: throw error
            }
        }
        do {
            let mountNamespace = try await namespace.get()
            let handle = try searchRootHandle(process: process, root: root, before: await searchDescriptors(scanBefore),
                                              after: await searchDescriptors(scanAfter))
            // READLINK proved the descriptor is live; REALPATH must agree on where it leads.
            let target = sftp.sendRealPath(atPath: handle)
            let openingInfo = sftp.sendOpenFile(filePath: handle.replacingOccurrences(of: "/fd/", with: "/fdinfo/"), flags: .read)
            guard try await target.get().utf8.elementsEqual(root.utf8) else { throw ServerFolderSearch.Failure.unsupported }
            let info = try await openingInfo.get()
            defer { _ = info.sendClose() }
            // One read. The helper compares these numbers with the kernel's, so a shorter answer can't pass.
            let bytes = try await info.read(from: 0, length: 4_096)
            let identity = try ServerFolderSearch.RootIdentity(fdinfo: String(buffer: bytes), namespace: mountNamespace)
            return (identity, directory)
        } catch {
            _ = directory.sendClose()
            throw error
        }
    }

    /// Open file descriptors and where they lead. Pipes and sockets have no path, so they can't be a root.
    nonisolated private static func searchDescriptors(_ scan: [(String, EventLoopFuture<String>)]) async throws -> [String: String] {
        var descriptors: [String: String] = [:]
        for (number, link) in scan {
            do {
                let target = try await link.get()
                if RemotePath.isAbsolute(target) { descriptors[number] = target }
            } catch {
                switch mapped(error) {
                case RemoteFileError.notFound, RemoteFileError.permissionDenied: continue // Not open, or not ours to see.
                case let mapped: throw mapped
                }
            }
        }
        return descriptors
    }

    /// Hands the helper's results on as they arrive. Decoding and matching happen here, off the actor and
    /// the event loop, so neither browsing nor the channel waits for them. At the match limit it stops listening,
    /// which ends the helper the next time it writes.
    nonisolated private static func streamSearchCommand(client: SSHClient, helper: ServerFolderSearch.Helper, timeout: UInt64,
                                                        decoder: ServerFolderSearch.OutputDecoder,
                                                        partial: @escaping @Sendable (RemoteFolderSearch.Update) -> Void,
                                                        onChannel: @escaping @Sendable (Channel) -> Void = { _ in }) async throws -> (RemoteFolderSearch.Update, Int) {
        // Unbuffered in effect: the whole output is capped by `outputLimit`, however fast it comes.
        let (chunks, sink) = AsyncStream.makeStream(of: ByteBuffer.self)
        let execution = Task {
            defer { sink.finish() }
            _ = try await executeSearchCommand(client: client, command: helper.command, input: helper.input, timeout: timeout,
                                               onOutput: { sink.yield($0) }, onChannel: onChannel)
        }
        return try await withTaskCancellationHandler {
            var decoder = decoder, bytes = 0
            do {
                for await chunk in chunks {
                    bytes += chunk.readableBytes
                    for update in try decoder.consume(chunk.readableBytesView) { partial(update) }
                    if decoder.isAtMatchLimit {
                        execution.cancel()
                        return (try decoder.finish(), bytes)
                    }
                }
                // Exit status, stderr, overflow and deadlines all surface here.
                try await execution.value
                return (try decoder.finish(), bytes)
            } catch CitadelError.commandOutputTooLarge {
                // Keep validated progress. Repeating the walk over SFTP would start a second budget.
                execution.cancel()
                return (decoder.stoppedAtServerLimit(), bytes)
            } catch {
                execution.cancel()
                throw error
            }
        } onCancel: { execution.cancel() }
    }

    /// A peer can defer acknowledging channel close until its process exits. Return cancellation
    /// and deadlines immediately while the owned child drains; late-created channels close too.
    /// With `onOutput`, standard output goes there as it arrives instead of into the result.
    /// `input` is what the command reads from its standard input.
    nonisolated static func executeSearchCommand(client: SSHClient, command: String, input: Data? = nil, timeout: UInt64,
                                                 maxResponseSize: Int = ServerFolderSearch.outputLimit,
                                                 onOutput: (@Sendable (ByteBuffer) -> Void)? = nil,
                                                 onChannel: @escaping @Sendable (Channel) -> Void = { _ in }) async throws -> ByteBuffer {
        let control = SocketControl()
        return try await withTaskCancellationHandler {
            defer { control.close() }
            return try await detachedDeadline(seconds: timeout, onTimeout: { control.close() }) {
                try Task.checkCancellation()
                return try await client.executeBoundedCommand(command, standardInput: input.map { ByteBuffer(bytes: $0) },
                                                              maxResponseSize: maxResponseSize, onOutput: onOutput, onChannelCreated: {
                    onChannel($0); control.install($0)
                })
            }
        } onCancel: { control.close() }
    }

    /// Most READDIR requests a listing keeps in flight. OpenSSH answers up to 100 names each, so a
    /// folder of up to 1,600 names takes one round trip of reads and a larger one keeps the sequential
    /// server busy across a cellular round trip.
    static let directoryReadWindow = 16
    /// A walk lists many small folders at once, so each sends fewer surplus requests.
    static let walkReadWindow = 8
    /// Entries a listing may hold before it fails. A folder's rows take roughly 200 bytes an entry,
    /// so even a full listing stays far below what the system allows the app.
    static let directoryEntryLimit = 250_000
    /// Decoded names, longnames and attributes that the same listing may hold in total, and the
    /// bytes of names and paths its entries may keep afterwards.
    static let directoryMetadataLimit = 128 * 1024 * 1024
    /// The same two bounds for a listing nobody is waiting to see: a search or index walk, a folder
    /// listed ahead, or a quiet check. Many of those run at once, and about 100,000 ordinary names fit.
    static let walkMetadataLimit = 16 * 1024 * 1024
    /// Bytes one name may take. File systems allow a few hundred, and SFTP's frame about a mebibyte,
    /// which is far more than a row can show or a folder of rows can sort.
    static let directoryNameLimit = 4_096
    /// Symbolic links resolved per listing; later links stay unresolved and resolve when tapped.
    static let linkResolutionLimit = 256
    /// Links resolved at once, each sending REALPATH and STAT together. Enough for the whole of
    /// `linkResolutionLimit` to go in one round trip, which the server then answers at its own pace.
    static let linkResolutionWindow = 128
    /// Time after which no new link lookups start, keeping best-effort resolution well inside the
    /// listing's deadline on slow connections. Lookups already sent still finish.
    static let linkResolutionBudget: Duration = .seconds(3)

    /// A shared SSH attempt may have several waiters. Each read then owns its own stage,
    /// including a fresh record for a retry so late replies cannot advance the new attempt.
    fileprivate struct ListingProgress: Sendable {
        let stage = LockedBox<ConnectionStage>()
        let verifying = LockedBox<VerifiedHostKey>()
        let destination: AgreedKeyExchange
        let jump: AgreedKeyExchange?
    }
    private typealias ListingAttempt = LockedBox<ListingProgress>

    public func browseDirectory(profile: ConnectionProfile, path: String,
                                partial: (@Sendable (DirectorySnapshot) -> Void)?) async throws -> DirectorySnapshot {
        let attempt = ListingAttempt()
        do {
            return try await listDirectory(profile: profile, path: path, partial: partial, resolvesLinks: true,
                                           role: .foreground, browsing: attempt)
        } catch {
            try Task.checkCancellation()
            let progress = attempt.value
            let stage: ConnectionStage
            switch error {
            case is HostTrustError: stage = .hostKeyVerification
            case is IdentityError, is ConnectionIdentityUnlockRequired: stage = .authenticating
            default: stage = progress?.stage.value ?? progress?.verifying.value?.stage ?? .connecting
            }
            // Declining a sign-in sheet ends authentication. Cancelling the browsing task
            // itself (above), or abandoning an unrelated request, remains plain cancellation.
            if error is CancellationError, stage != .authenticating { throw error }
            throw FolderListingFailure(profile: profile, path: path, stage: stage, underlying: error,
                                       destinationKEX: progress?.destination.value, jumpKEX: progress?.jump?.value)
        }
    }

    public func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        try await listDirectory(profile: profile, path: path, partial: nil, resolvesLinks: true, role: .foreground)
    }

    public func listDirectory(profile: ConnectionProfile, path: String,
                              partial: @escaping @Sendable (DirectorySnapshot) -> Void) async throws -> DirectorySnapshot {
        try await listDirectory(profile: profile, path: path, partial: partial, resolvesLinks: true, role: .foreground)
    }

    /// A folder search only needs names and kinds, and it asks only about the few links that match.
    func listDirectoryForWalk(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        try await listDirectory(profile: profile, path: path, partial: nil, resolvesLinks: false, role: .walk)
    }

    /// A transfer journals each page before accepting the next. Only success, including the directory
    /// handle's CLOSE, seals a pass. The walk channel never silently repeats a partially delivered pass.
    /// The consumer must cooperate with cancellation. It owns the skip policy and cross-page deduplication.
    func enumerateForTransfer(profile: ConnectionProfile, path: String, canonicalRoot: String,
                              reads: Int = SFTPRemoteFileService.walkReadWindow, timing: FolderTransferTiming? = nil,
                              receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        _ = try await readTransferDirectory(profile: profile, path: path, canonicalRoot: canonicalRoot,
                                             reads: reads, timing: timing, consumer: .journal(receive))
    }

    /// Each reviewed member contributes at most a final and a part, or one child directory.
    /// Include the ownership marker. Never return a partial selection, even if every name matched.
    func selectForUploadRecovery(profile: ConnectionProfile, path: String, canonicalRoot: String,
                                 names: Set<Data>) async throws -> [Data: RemoteEntry] {
        guard names.count <= 2 * FolderSFTPService.maximumReviewMembers + 1,
              names.allSatisfy({ $0.count <= Self.directoryNameLimit }) else { throw FolderTransferFailure.invalid }
        let pages = try await readTransferDirectory(profile: profile, path: path, canonicalRoot: canonicalRoot,
                                                    reads: Self.walkReadWindow, timing: nil, consumer: .recovery(names))
        let selected = await pages.selected
        try Task.checkCancellation()
        return selected
    }

    private func readTransferDirectory(profile: ConnectionProfile, path: String, canonicalRoot: String,
                                       reads: Int, timing: FolderTransferTiming?,
                                       consumer: TransferDirectoryPages.Consumer) async throws -> TransferDirectoryPages {
        try Task.checkCancellation()
        guard OfflineFolderPin.validPath(canonicalRoot), OfflineFolderPin.validPath(path) else { throw RemoteFileError.invalidPath }
        guard RemoteResourcePath.contains(path, in: canonicalRoot) else { throw RemoteDocumentLinkError.outsideConnection }
        let session = try await session(for: profile)
        let pages = TransferDirectoryPages(path: path, reads: reads, timing: timing, consumer: consumer)
        do {
            try await performRead(session: session, role: .walk) { sftp, _, progress in
                // As in snapshot, pipeline REALPATH with OPENDIR. Check both paths before the first
                // delivery and even for an empty folder. Drain both replies if either check fails.
                let paths = path.utf8.elementsEqual(canonicalRoot.utf8) ? [path] : [canonicalRoot, path]
                // Exclude login and channel setup. A delayed first page alone cannot tell
                // the worker that a short request also incurs a long round trip.
                let sent = timing.map { _ in ContinuousClock.now }, timed = LockedFlag()
                let requests = paths.map { sftp.sendRealPath(atPath: $0) }
                if let timing {
                    progress.share(timing.listings)
                    for request in requests { request.whenSuccess { _ in progress.record() } }
                }
                let checked = EventLoopFuture.whenAllComplete(requests, on: requests[0].eventLoop).flatMapThrowing { results -> ContinuousClock.Instant? in
                    for (expected, result) in zip(paths, results) {
                        guard try result.get().utf8.elementsEqual(expected.utf8) else { throw RemoteDocumentLinkError.outsideConnection }
                    }
                    return sent == nil ? nil : .now
                }
                let listed: Result<Void, Error>
                do {
                    _ = try await sftp.listDirectory(atPath: path, resolvingPath: false, concurrentReads: reads,
                                                     maximumEntries: Self.directoryEntryLimit,
                                                     maximumMetadataBytes: Self.walkMetadataLimit, onBatch: { components in
                        progress.record()
                        if let reply = try await checked.get(), let sent, !timed.isSet {
                            timed.set()
                            let lookup = sent.duration(to: reply)
                            if paths.count == 1 { timing?.record(lookup: lookup, followUp: reply.duration(to: .now)) }
                            else { timing?.record(lookup: lookup) }
                        }
                        try await pages.accept(components, on: sftp, progress: progress)
                    })
                    listed = .success(())
                } catch {
                    // Only a folder download can tell whether its own listings used up the handles.
                    let refusal = timing == nil || timed.isSet ? nil : ReadOpenRefusal(error)
                    listed = .failure(refusal ?? error)
                }
                _ = try await checked.get()
                try listed.get()
            }
            try Task.checkCancellation()
            measurements.directoryOperations += 1
            return pages
        } catch {
            // A cancelled walk can still be draining on the shared channel. Its consumer must be
            // finished before the transfer worker is free to close the journal or start a new pass.
            await pages.stop()
            if let rejection = error as? TransferDirectoryPages.Rejection { throw rejection.cause }
            throw error
        }
    }

    func resolvingLinks(in entries: [RemoteEntry], profile: ConnectionProfile) async throws -> [RemoteEntry] {
        guard entries.contains(where: { $0.kind == .symlink }) else { return entries }
        let session = try await session(for: profile)
        return try await perform(session: session) { sftp, _ in
            try await Self.resolvingLinks(in: entries) { await Self.linkResolution(for: $0, sftp: sftp) }
        }
    }

    private func listDirectory(profile: ConnectionProfile, path: String, partial: (@Sendable (DirectorySnapshot) -> Void)?,
                               resolvesLinks: Bool, role: SFTPChannelRole, browsing: ListingAttempt? = nil) async throws -> DirectorySnapshot {
        let session = try await session(for: profile, browsing: browsing)
        // Only the latest run reports rows: `performRead` may give one up and start again on another connection.
        let latestRun = LockedBox<UUID>()
        // A very large folder may take longer than one deadline: `progress` makes it run out only when replies stop.
        let result = try await performRead(session: session, role: role, browsing: browsing) { sftp, closes, progress in
            let run = UUID()
            latestRun.set(run)
            let partial = partial.map { report in { @Sendable (rows: DirectorySnapshot) in if latestRun.value == run { report(rows) } } }
            return try await Self.snapshot(path, sftp: sftp, readWindow: role == .walk ? Self.walkReadWindow : Self.directoryReadWindow,
                                    metadataLimit: role == .walk ? Self.walkMetadataLimit : Self.directoryMetadataLimit,
                                    progress: progress, closes: closes, partial: partial, resolvesLinks: resolvesLinks)
        }
        measurements.directoryOperations += 1
        return result
    }

    /// Lists a folder on the walk channel, only over a session already open for this exact profile.
    /// It never connects, unlocks a key or replaces another server's session, and a failure or slow
    /// disk on the server can't retire or queue behind the channel foreground browsing uses. Opening
    /// a channel per folder took three round trips more each time.
    public func listDirectoryInBackground(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot? {
        try await listDirectoryInBackground(profile: profile, path: path, resolvesLinks: true)
    }
    public func listDirectoryInBackground(profile: ConnectionProfile, path: String, resolvesLinks: Bool) async throws -> DirectorySnapshot? {
        try Task.checkCancellation()
        guard let session = active, session.profile == profile, !session.control.isCancelled, session.client.isConnected else { return nil }
        return try await perform(session: session, role: .walk) { sftp, closes in
            try await Self.snapshot(path, sftp: sftp, readWindow: Self.walkReadWindow, metadataLimit: Self.walkMetadataLimit,
                                    progress: nil, closes: closes, partial: nil, resolvesLinks: resolvesLinks)
        }
    }
    /// Answers from the session open now and does nothing else. See `BackgroundChannelSharing`.
    func backgroundSharesBrowsing(profile: ConnectionProfile) -> Bool {
        guard let session = active, session.profile == profile, !session.control.isCancelled, session.client.isConnected else { return false }
        return session.walkUsesForeground
    }

    /// Names are ready after two round trips: REALPATH and OPENDIR together, then the READDIRs. With
    /// `closes`, the listing returns without waiting a third for CLOSE, whose reply is checked afterwards.
    /// `partial` receives what has arrived so far before links are resolved, each time with more entries.
    private nonisolated static func snapshot(_ path: String, sftp: SFTPClient, readWindow: Int, metadataLimit: Int,
                                             progress: DeadlineExtension?, closes: DeferredCloses?,
                                             partial: (@Sendable (DirectorySnapshot) -> Void)?, resolvesLinks: Bool) async throws -> DirectorySnapshot {
        // REALPATH and OPENDIR use the same path. If REALPATH fails, the listing still
        // drains and closes its handle.
        let (requested, resolved) = try await directoryPath(path, sftp: sftp)
        let collected = CollectedEntries(nameLimit: directoryNameLimit, retainedLimit: metadataLimit)
        let listed: Result<Void, Error>
        do {
            _ = try await sftp.listDirectory(atPath: requested, resolvingPath: false, concurrentReads: readWindow,
                                             maximumEntries: directoryEntryLimit, maximumMetadataBytes: metadataLimit,
                                             onBatch: { components in
                progress?.record()
                let canonical = try await resolved.get()
                let entries = try collected.add(components, in: canonical)
                if let partial { partial(DirectorySnapshot(path: canonical, entries: entries)) }
            }, deferringClose: closes.map { closes in { closes.add($0) } })
            listed = .success(())
        } catch {
            listed = .failure(error)
        }
        let canonical = try await resolved.get()
        try listed.get()
        let entries = collected.entries
        guard resolvesLinks else { return DirectorySnapshot(path: canonical, entries: entries) }
        let linked = try await resolvingLinks(in: entries) { await linkResolution(for: $0, sftp: sftp) }
        return DirectorySnapshot(path: canonical, entries: linked)
    }

    /// Resolves symbolic links so their rows can show and open the target directly. Each link sends
    /// REALPATH and STAT together and links resolve in parallel, so a folder of links costs about one
    /// more round trip. A failed lookup leaves that link unresolved rather than failing the listing.
    /// Cancellation and the time budget stop new lookups; the remaining links resolve when tapped.
    nonisolated static func resolvingLinks(in entries: [RemoteEntry], budget: Duration = linkResolutionBudget,
                                           resolve: @escaping @Sendable (RemoteEntry) async -> LinkResolution?) async throws -> [RemoteEntry] {
        let deadline = ContinuousClock.now + budget
        var pending = entries.indices.filter { entries[$0].kind == .symlink }.prefix(linkResolutionLimit).makeIterator()
        var resolved = entries
        try await withThrowingTaskGroup(of: (Int, LinkResolution?).self) { group in
            func startNext() {
                // Lookups ignore cancellation once sent, so an abandoned or slow listing must stop adding them.
                guard ContinuousClock.now < deadline, !Task.isCancelled, let index = pending.next() else { return }
                let link = entries[index]
                _ = group.addTaskUnlessCancelled { (index, await resolve(link)) }
            }
            for _ in 0..<linkResolutionWindow { startNext() }
            while let (index, link) = try await group.next() {
                let entry = entries[index]
                if let link {
                    resolved[index] = RemoteEntry(name: entry.name, path: entry.path, kind: entry.kind, size: entry.size,
                                                  modifiedAt: entry.modifiedAt, link: link, permissions: entry.permissions)
                }
                startNext()
            }
        }
        try Task.checkCancellation()
        return resolved
    }

    private nonisolated static func linkResolution(for link: RemoteEntry, sftp: SFTPClient) async -> LinkResolution? {
        let canonical = sftp.sendRealPath(atPath: link.path)
        let attributes = sftp.sendAttributes(at: link.path)
        // Wait for both answers: this returns normally on failure, and a request left unanswered must
        // stay under the listing's deadline. REALPATH's error still comes first.
        let stat: Result<SFTPFileAttributes, Error>
        do { stat = .success(try await attributes.get()) } catch { stat = .failure(error) }
        do {
            let path = try await canonical.get(), target = try stat.get()
            return .target(entry(name: RemotePath.name(of: path), path: path, attributes: target))
        } catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile || status.errorCode == .failure {
            // A missing target, or a loop, which OpenSSH reports as a generic failure.
            return .broken
        } catch {
            // Permission errors, cancellation and transport failures leave the link to resolve on tap.
            return nil
        }
    }

    public func readFile(profile: ConnectionProfile, path: String, limit: Int = 2 * 1024 * 1024) async throws -> Data {
        // Without `since`, bytes are always transferred.
        try await boundedRead(profile: profile, path: path, allowedRoot: nil, limit: limit, since: nil).0 ?? Data()
    }

    public func readDocumentFile(profile: ConnectionProfile, path: String, allowedRoot: String, limit: Int) async throws -> Data {
        try await boundedRead(profile: profile, path: path, allowedRoot: allowedRoot, limit: limit, since: nil).0 ?? Data()
    }

    public func readSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int) async throws -> Data {
        // On the walk's channel, so many reads at once can't queue ahead of browsing or retire its channel.
        try await boundedRead(profile: profile, path: path, allowedRoot: canonicalRoot, limit: limit,
                              since: nil, requiresCanonicalRoot: true, role: .walk).0 ?? Data()
    }

    public func readVersionedSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int) async throws -> (data: Data, version: RemoteFileVersion?) {
        let (data, version) = try await boundedRead(profile: profile, path: path, allowedRoot: canonicalRoot, limit: limit,
                                                    since: nil, requiresCanonicalRoot: true, requiresCanonicalFile: true, role: .walk)
        guard let data else { throw RemoteFileError.operationFailed("The file could not be read.") }
        return (data, version)
    }

    public func readFileIfChanged(profile: ConnectionProfile, path: String, allowedRoot: String?, limit: Int,
                                  since: RemoteFileVersion?) async throws -> RemoteFileRead {
        let (bytes, version) = try await boundedRead(profile: profile, path: path, allowedRoot: allowedRoot, limit: limit, since: since)
        return bytes.map { .contents($0, version) } ?? .unchanged
    }

    /// Returns nil bytes only when `since` matches the current file. Root confinement is
    /// checked before that comparison, so an unchanged answer never skips the boundary.
    private func boundedRead(profile: ConnectionProfile, path: String, allowedRoot: String?, limit: Int,
                             since: RemoteFileVersion?, requiresCanonicalRoot: Bool = false, requiresCanonicalFile: Bool = false,
                             role: SFTPChannelRole = .foreground) async throws -> (Data?, RemoteFileVersion?) {
        guard limit >= 0, limit < Int.max else { throw RemoteFileError.tooLarge(max(0, limit)) }
        let session = try await session(for: profile)
        let result = try await performRead(session: session, role: role) { sftp, closes, _ -> (Data?, RemoteFileVersion?, Int) in
            var target = try Self.validated(path)
            var canonicalRoot: String?
            // Whatever can be answered together goes together. Each answer is still judged in the order
            // that makes it safe: root confinement before a version match, so an unchanged answer never
            // skips the boundary.
            let currentAttributes: EventLoopFuture<SFTPFileAttributes>?
            if let allowedRoot {
                let rootPath = sftp.sendRealPath(atPath: try Self.validated(allowedRoot))
                let targetPath = sftp.sendRealPath(atPath: target)
                currentAttributes = since == nil ? nil : sftp.sendAttributes(at: target)
                let root = try await rootPath.get()
                if requiresCanonicalRoot, !root.utf8.elementsEqual(allowedRoot.utf8) { throw RemoteDocumentLinkError.outsideConnection }
                target = try await targetPath.get()
                if requiresCanonicalFile, !target.utf8.elementsEqual(path.utf8) { throw RemoteDocumentLinkError.outsideConnection }
                guard RemoteResourcePath.contains(target, in: root) else { throw RemoteDocumentLinkError.outsideConnection }
                canonicalRoot = root
            } else {
                currentAttributes = since == nil ? nil : sftp.sendAttributes(at: target)
            }
            if let since, let currentAttributes, RemoteFileVersion(attributes: try await currentAttributes.get()) == since {
                return (nil, since, 0)
            }
            // The handle and the size come back together. The size only shapes the reads, so that a small
            // file needs one of them rather than a second to find out where it ended.
            let opening = sftp.sendOpenFile(filePath: target, flags: .read)
            let expected = sftp.sendAttributes(at: target)
            let file = try await opening.get()
            do {
                // The version comes from the handle and is taken before the bytes, so a concurrent
                // write reads as changed next time.
                let attributes: SFTPFileAttributes
                let handleAttributes: EventLoopFuture<SFTPFileAttributes>
                if let canonicalRoot {
                    // SFTP v3 has no portable openat/no-follow operation. Re-resolving both
                    // paths after OPEN catches stable namespace replacement before bytes move;
                    // the server must still provide a jail or immutable root for an atomic boundary.
                    let rootCheck = sftp.sendRealPath(atPath: canonicalRoot)
                    let targetCheck = sftp.sendRealPath(atPath: target)
                    handleAttributes = file.sendReadAttributes()
                    let currentRoot = try await rootCheck.get()
                    let currentTarget = try await targetCheck.get()
                    guard currentRoot.utf8.elementsEqual(canonicalRoot.utf8),
                          currentTarget.utf8.elementsEqual(target.utf8) else {
                        throw RemoteDocumentLinkError.outsideConnection
                    }
                } else {
                    handleAttributes = file.sendReadAttributes()
                }
                let hint = try? await expected.get()
                let (bytes, requests) = try await BoundedPreviewReader.read(initialSize: hint?.size, limit: limit,
                    window: hint?.size == nil ? 8 : Self.previewReadWindow) { offset, amount in
                    try await file.read(from: offset, length: amount)
                }
                attributes = try await handleAttributes.get()
                if requiresCanonicalFile, Self.entry(name: RemotePath.name(of: target), path: target, attributes: attributes).kind != .file {
                    throw RemoteFileError.unsupportedFile
                }
                if let size = attributes.size, size > UInt64(limit) { throw RemoteFileError.tooLarge(limit) }
                closes.add(file.sendClose())
                return (bytes, RemoteFileVersion(attributes: attributes), requests)
            } catch {
                // The failure also retires the shared channel, releasing this handle
                // if a failed/cancelled network request prevents SFTP CLOSE.
                try? await file.close()
                throw error
            }
        }
        measurements.fileOperations += 1
        measurements.readRequests += result.2
        measurements.bytesReceived += result.0?.count ?? 0
        return (result.0, result.1)
    }

    public func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String,
                             destination: URL, limit: Int) async throws -> RemoteEntry {
        try await downloadFile(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination, limit: limit, progress: { _ in })
    }
    public func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String,
                             destination: URL, limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await download(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination,
                           limit: limit, progress: progress, canonicalPaths: false).entry
    }
    public func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String,
                                     destination: URL, limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await download(profile: profile, path: path, allowedRoot: canonicalRoot, destination: destination,
                           limit: limit, progress: progress, canonicalPaths: true).entry
    }
    public func attestedDownloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL,
                                     limit: Int, progress: @escaping DownloadProgressHandler) async throws -> AttestedDownload {
        let result = try await download(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination,
                                        limit: limit, progress: progress, canonicalPaths: false)
        return AttestedDownload(entry: result.entry, hostKeys: result.hostKeys)
    }
    public func attestedDownloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                                             limit: Int, progress: @escaping DownloadProgressHandler) async throws -> AttestedDownload {
        let result = try await download(profile: profile, path: path, allowedRoot: canonicalRoot, destination: destination,
                                        limit: limit, progress: progress, canonicalPaths: true)
        return AttestedDownload(entry: result.entry, hostKeys: result.hostKeys)
    }
    /// Read from the trust store alone, so it answers with no connection open.
    public func trustedHostKeys(for profile: ConnectionProfile) async -> ServerHostKeys? {
        await trustStore.trustedKeys(for: profile)
    }
    func downloadManagedFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                             batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await download(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination, limit: limit,
                           progress: progress, canonicalPaths: false, managed: true, resumeVersion: resumeVersion, started: started, batch: batch).entry
    }
    func downloadManagedSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                                     batch: SnapshotTransferBatch?, resumeVersion: RemoteFileVersion?, started: @escaping ManagedDownloadStartHandler,
                                     progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await download(profile: profile, path: path, allowedRoot: canonicalRoot, destination: destination, limit: limit,
                           progress: progress, canonicalPaths: true, managed: true, resumeVersion: resumeVersion, started: started, batch: batch).entry
    }
    func downloadOverlappedFile(profile: ConnectionProfile, path: String, root: String, canonical: Bool, destination: URL, limit: Int,
                                batch: SnapshotTransferBatch, started: @escaping ManagedDownloadStartHandler,
                                progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await download(profile: profile, path: path, allowedRoot: root, destination: destination, limit: limit,
                           progress: progress, canonicalPaths: canonical, managed: true, started: started, batch: batch, overlapped: true).entry
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                              batch: SnapshotTransferBatch, overlapped: Bool, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await download(profile: profile, path: path, allowedRoot: canonicalRoot, destination: destination,
                           limit: limit, progress: progress, canonicalPaths: true, batch: batch, overlapped: overlapped).entry
    }
    /// A managed upload can immediately need the same SSH slot for a different kind
    /// of transfer or a cleanup. Wait for this channel alone, never an unrelated user.
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) async {
        measurements.lastBatchPeakFiles = batch.peakFiles; measurements.lastBatchPeakBytes = batch.peakBytes
        let session = batch.session
        batch.ended = true
        if batch.waitForChannelClose, batch.overlappingTransfers, let session,
           !batch.control.hasClient, let opening = batch.opening {
            // The last waiter can leave before anyone installs the client. Claim
            // its reply here so the next group still waits for this slot's CLOSE.
            let settled = LockedFlag()
            settled.closeIfStalled(after: dedicatedCloseGrace) { session.control.close() }
            _ = try? await batchClient(opening, id: batch.openingID, batch: batch)
            settled.set()
        }
        retireBatchChannel(batch)
        if batch.waitForChannelClose, let waiter = batch.retiring?.join(UUID()) {
            // Unlike an individual file, the final handoff owns the slot until
            // the server releases it or the close grace expires.
            _ = try? await withCheckedThrowingContinuation { waiter.install($0) }
        }
    }
    /// Reads a preview keeps in flight. A foreground read has nothing to wait behind on its channel, and
    /// knowing the size means none of them is wasted, so a preview of 2 MiB takes one round trip.
    static let previewReadWindow = 32
    /// Reads a transfer starts with, and the most it grows to on a fast, distant connection.
    static let transferReadWindow = 16
    static let transferReadWindowLimit = 64
    /// Bytes just before a resume offset that must still match the server's copy.
    static let resumeOverlapBytes = 64 * 1024

    typealias FolderDownloadCheck = (size: UInt64?, date: Date?, attempt: FolderDownloadAttempt?)

    /// A failed download still owns its slot and idle deadline until every request it sent has
    /// settled. Drain later replies on failure without letting them replace the first error.
    struct DownloadPathRequests: Sendable {
        let root: EventLoopFuture<String>
        let target: EventLoopFuture<String>
        let failure: LockedFlag?

        func resolved() async throws -> (String, String) {
            let resolvedRoot: String
            do { resolvedRoot = try await root.get() }
            catch {
                failure?.set()
                _ = try? await target.get()
                throw error
            }
            return (resolvedRoot, try await target.get())
        }

        func checkedAttributes(_ attributes: EventLoopFuture<SFTPFileAttributes>, root: String, path: String,
                               folderMember: FolderDownloadCheck? = nil) async throws -> RemoteEntry {
            let pathError: Error?
            do {
                let (currentRoot, currentTarget) = try await resolved()
                guard currentRoot.utf8.elementsEqual(root.utf8),
                      currentTarget.utf8.elementsEqual(path.utf8) else { throw RemoteResourceError.outsideDocument }
                pathError = nil
            } catch {
                failure?.set()
                pathError = error
            }
            // Even after REALPATH failed, an already-issued FSTAT can disprove
            // the saved prefix. It can never admit the file or mask the path error.
            let reply: SFTPFileAttributes
            do { reply = try await attributes.get() }
            catch { failure?.set(); throw pathError ?? error }
            let entry = SFTPRemoteFileService.entry(name: RemotePath.name(of: path), path: path, attributes: reply)
            let matches = folderMember.map {
                ($0.size == nil || $0.size == entry.size) && ($0.date == nil || $0.date == entry.modifiedAt)
            } ?? true
            if let folderMember, !matches || (entry.kind != .file && SFTPRemoteFileService.entryKind(reply) != nil) {
                failure?.set()
                await folderMember.attempt?.sourceChanged()
            }
            if let pathError { throw pathError }
            try Task.checkCancellation()
            guard entry.kind == .file else { throw RemoteFileError.unsupportedFile }
            guard matches else { throw RemoteResourceError.changed }
            // Without a size a folder GET cannot distinguish a premature EOF.
            if folderMember != nil, entry.size == nil { throw RemoteFileError.unsupportedFile }
            return entry
        }
    }

    /// SFTP v3 has no distinct "out of handles" status. Preserve only a generic refusal of the
    /// read-only OPEN itself so the managed queue can back off after trying a wider window.
    /// A folder download gets the same for a listing refused before its first page.
    /// Never infer this from the mapped message, which several quite different errors share.
    struct ReadOpenRefusal: Error {
        let reported: Error
        init?(_ error: Error) {
            let status: SFTPMessage.Status
            switch error {
            case let value as SFTPMessage.Status: status = value
            case SFTPError.errorStatus(let value): status = value
            default: return nil
            }
            guard status.errorCode == .failure, !Task.isCancelled else { return nil }
            reported = SFTPRemoteFileService.mapped(status)
        }
    }

    /// The worker has already journalled this member and owns its private staging path. Only the
    /// worker publishes it, after both handles have closed and the source has been checked again.
    func downloadFolderMember(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, expectedSize: UInt64?, expectedDate: Date?, resumeVersion: RemoteFileVersion?,
                              batch: SnapshotTransferBatch, attempt: FolderDownloadAttempt? = nil,
                              timing: FolderTransferTiming? = nil,
                              progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try Task.checkCancellation()
        guard OfflineFolderPin.validPath(canonicalRoot), OfflineFolderPin.validPath(path), destination.isFileURL else {
            throw RemoteFileError.invalidPath
        }
        guard RemoteResourcePath.contains(path, in: canonicalRoot), !path.utf8.elementsEqual(canonicalRoot.utf8) else {
            throw RemoteDocumentLinkError.outsideConnection
        }
        guard RemotePath.components(of: path, under: canonicalRoot).allSatisfy({ RemotePath.isSafeLocalFilename(String($0)) }) else {
            throw RemoteFileError.invalidPath
        }
        // A date learned only from this OPEN cannot vouch for the bytes left by an earlier one.
        let recorded = RemoteFileVersion(size: expectedSize, modifiedAt: expectedDate)
        if let recorded, let resumeVersion, recorded != resumeVersion {
            await attempt?.sourceChanged()
            throw RemoteResourceError.changed
        }
        return try await download(profile: profile, path: path, allowedRoot: canonicalRoot, destination: destination,
                                  limit: limit, progress: progress, canonicalPaths: true, managed: true,
                                  resumeVersion: recorded == nil ? nil : resumeVersion, batch: batch, overlapped: true,
                                  folderMember: (expectedSize, expectedDate, attempt), timing: timing).entry
    }

    private func download(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL,
                          limit: Int, progress: @escaping DownloadProgressHandler, canonicalPaths: Bool,
                          managed: Bool = false, resumeVersion: RemoteFileVersion? = nil,
                          started: @escaping ManagedDownloadStartHandler = { _, _ in },
                          batch: SnapshotTransferBatch? = nil, overlapped: Bool = false,
                          folderMember: FolderDownloadCheck? = nil, timing: FolderTransferTiming? = nil) async throws
        -> (entry: RemoteEntry, hostKeys: ServerHostKeys?) {
        // An extra slot for an empty managed file has no write allowance. The bounded
        // reader still probes for EOF, so even one byte of growth gets a solo retry.
        guard limit >= (managed && overlapped ? 0 : 1), limit < Int.max else { throw RemoteFileError.tooLarge(limit) }
        // Every byte below goes through this one connection, so its keys are the ones they came through.
        let session = try await session(for: profile)
        let reportInterval = progressInterval, windowFloor = transferWindowFloor
        // Files that overlap keep the starting window, so together they hold no more in flight than one growing transfer.
        let windowLimit = overlapped ? transferWindowFloor : transferWindowLimit
        // The managed queue's files follow one another without a pause, so one starts where the last left off.
        let queue = managed && folderMember == nil ? batch : nil
        let windowStart = queue?.session === session ? min(windowLimit, max(windowFloor, queue?.settledWindow ?? windowFloor)) : windowFloor
        let check = batch?.fileCheck()
        defer { if let check { batch?.settled(check) } }
        let operation: @Sendable (SFTPClient, TransferActivity) async throws -> (RemoteEntry, Int, WindowSample) = { sftp, activity in
            batch?.fileStarted()
            defer { batch?.fileEnded() }
            // Validate both arguments before either request can escape.
            let rootPath = try Self.validated(allowedRoot), targetPath = try Self.validated(path)
            let sent = timing.map { _ in ContinuousClock.now }
            let paths = DownloadPathRequests(root: sftp.sendRealPath(atPath: rootPath),
                                             target: sftp.sendRealPath(atPath: targetPath), failure: check)
            let (root, canonical) = try await paths.resolved()
            let resolved = timing.map { _ in ContinuousClock.now }
            try Task.checkCancellation()
            if canonicalPaths {
                guard root.utf8.elementsEqual(allowedRoot.utf8), canonical.utf8.elementsEqual(path.utf8) else {
                    throw RemoteDocumentLinkError.outsideConnection
                }
            }
            guard RemoteResourcePath.contains(canonical, in: root) else { throw RemoteResourceError.outsideDocument }
            let file: SFTPFile
            do {
                file = try await sftp.openFile(filePath: canonical, flags: .read)
            } catch {
                if managed, overlapped, let refusal = ReadOpenRefusal(error) { throw refusal }
                throw error
            }
            // Login and channel setup come before the first request here.
            if let sent, let resolved { timing?.record(lookup: sent.duration(to: resolved), followUp: resolved.duration(to: .now)) }
            do {
                // This post-OPEN stability check catches durable path replacement before
                // publication. Atomic confinement still requires a server-side jail or helper.
                let checks = DownloadPathRequests(root: sftp.sendRealPath(atPath: root),
                                                  target: sftp.sendRealPath(atPath: canonical), failure: check)
                let entry = try await checks.checkedAttributes(file.sendReadAttributes(), root: root, path: canonical,
                                                               folderMember: folderMember)
                if let size = entry.size, size > UInt64(limit) { throw RemoteFileError.tooLarge(limit) }
                let version = RemoteFileVersion(size: entry.size, modifiedAt: entry.modifiedAt)
                let readOverlap: (UInt64, UInt32) async throws -> ByteBuffer = { offset, amount in
                    let bytes = try await file.read(from: offset, length: amount)
                    activity.receivedBytes(bytes.readableBytes)
                    return bytes
                }
                let checkedSize = folderMember == nil ? nil : entry.size
                let handle: FileHandle
                var start = 0
                if let checkedSize {
                    (handle, start) = try await Self.folderPartial(destination, size: checkedSize, attempt: folderMember?.attempt,
                        resume: resumeVersion != nil && resumeVersion == version, readChunk: readOverlap)
                } else {
                    if let resumeVersion, resumeVersion == version {
                        start = try await Self.resumableOffset(destination: destination, size: resumeVersion.size, limit: limit, readChunk: readOverlap)
                    }
                    if start > 0 {
                        handle = try FileHandle(forWritingTo: destination)
                        try handle.truncate(atOffset: UInt64(start))
                        try handle.seekToEnd()
                    } else {
                        FileManager.default.createFile(atPath: destination.path, contents: nil)
                        handle = try FileHandle(forWritingTo: destination)
                    }
                }
                var closed = false
                defer { if !closed { try? handle.close() } }
                // The caller records the version before any byte of it reaches the destination.
                await started(version, UInt64(start))
                try Task.checkCancellation()
                var count = start
                await progress(.init(receivedBytes: UInt64(start), totalBytes: entry.size))
                var lastReport: ContinuousClock.Instant?
                var window = WindowSample()
                let readLimit = checkedSize.map { Int($0) } ?? limit
                window.settled = try await BoundedPreviewReader.stream(initialSize: entry.size, limit: readLimit, startOffset: start,
                                                                       window: windowStart, windowLimit: windowLimit, windowFloor: windowFloor,
                                                                       failure: check,
                                                                       observe: { window.add(window: $0, inFlight: $1) }, readChunk: { offset, amount in
                    batch?.requested(Int(amount))
                    defer { batch?.answered(Int(amount)) }
                    let bytes = try await file.read(from: offset, length: amount)
                    activity.receivedBytes(bytes.readableBytes)
                    // A sibling READ can fail first, leaving this reply to be discarded
                    // on drain. Record growth or premature EOF here, before that join.
                    if let checkedSize {
                        let remaining = offset < checkedSize ? checkedSize - offset : 0
                        if UInt64(bytes.readableBytes) > remaining || (remaining > 0 && bytes.readableBytes == 0) {
                            check?.set()
                            await folderMember?.attempt?.sourceChanged()
                            // An oversized payload reply retains the reader's bound error.
                            if remaining > 0, bytes.readableBytes > Int(amount) { throw RemoteFileError.tooLarge(readLimit) }
                            throw RemoteResourceError.changed
                        }
                    }
                    return bytes
                }) { chunk in
                    try handle.write(contentsOf: Data(chunk.readableBytesView))
                    count += chunk.readableBytes
                    // At full speed this would be thousands of main-actor updates a second, each
                    // invalidating every view that shows a transfer. The first bytes always show.
                    let now = ContinuousClock.now
                    if lastReport.map({ $0.duration(to: now) >= reportInterval }) ?? true {
                        lastReport = now
                        await progress(.init(receivedBytes: UInt64(count), totalBytes: entry.size))
                    }
                }.settledWindow
                if let checkedSize {
                    guard UInt64(count) == checkedSize else {
                        check?.set()
                        await folderMember?.attempt?.sourceChanged()
                        throw RemoteResourceError.changed
                    }
                    try handle.close()
                    closed = true
                    // Queue FSTAT immediately ahead of CLOSE, after the last data and EOF replies.
                    // Preserve CLOSE failure precedence, but consume the version even
                    // when CLOSE fails first or is still waiting for its reply.
                    let after = file.sendReadAttributes(), closing = file.sendClose()
                    closing.whenFailure { _ in check?.set() }
                    let checked: Result<Void, Error>
                    do {
                        let final = Self.entry(name: entry.name, path: canonical, attributes: try await after.get())
                        if final != entry {
                            check?.set()
                            await folderMember?.attempt?.sourceChanged()
                            throw RemoteResourceError.changed
                        }
                        checked = .success(())
                    } catch {
                        check?.set()
                        checked = .failure(error)
                    }
                    try await closing.get()
                    try checked.get()
                } else {
                    try await file.close()
                }
                try Task.checkCancellation()
                await progress(.init(receivedBytes: UInt64(count), totalBytes: UInt64(count), isComplete: true))
                return (entry, count - start, window)
            } catch {
                // Local validation and READ failures can also leave a CLOSE
                // outstanding. Never spend a peer's success on another refill.
                if file.isActive { check?.set() }
                try? await file.close()
                throw error
            }
        }
        let result: (RemoteEntry, Int, WindowSample)
        if let batch {
            // A folder file has its own idle clock. Its expiry still vetoes wide refills
            // immediately, while this file drains and the other files make progress.
            let checked = managed && overlapped
            result = try await performOnBatchChannel(session: session, batch: batch,
                                                     sharing: checked && folderMember == nil,
                                                     timeoutFailure: checked ? check : nil,
                                                     operation: operation)
        } else {
            result = try await performOnDedicatedChannel(session: session, budget: managed ? .idle(managedTransferIdle) : .total(180), operation: operation)
        }
        measurements.fileOperations += 1; measurements.bytesReceived += result.1
        measurements.lastTransferPeakWindow = result.2.peak; measurements.lastTransferMeanInFlight = result.2.meanInFlight
        measurements.lastTransferStartWindow = windowStart
        // A channel borrowed from browsing goes back to it between files, so the next one starts at the floor there.
        // Small files side by side never judge the connection, so they leave the window a large one settled at.
        if let queue, !overlapped, queue.session === session, queue.loan == nil, let settled = result.2.settled { queue.settledWindow = settled }
        return (result.0, session.hostKeys)
    }

    /// Use one descriptor for checking and continuing a journalled partial. A link or a
    /// special file left at the staging name must never lead us to overwrite another file.
    private static func folderPartial(_ destination: URL, size: UInt64, attempt: FolderDownloadAttempt?, resume: Bool,
                                      readChunk: (UInt64, UInt32) async throws -> ByteBuffer) async throws -> (FileHandle, Int) {
        try Task.checkCancellation()
        var path = destination.path
        guard OfflineFolderPin.validPath(path) else { throw RemoteFileError.invalidPath }
        // Apple container and temporary URLs can begin with either of these system aliases.
        if path.utf8.starts(with: "/var/".utf8) || path.utf8.starts(with: "/tmp/".utf8) { path = "/private" + path }
        let fd = Darwin.open(path, O_RDWR | O_CREAT | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_nlink == 1, info.st_size >= 0 else { throw DownloadManagerError.unavailable }
            try FileManager.default.protect(destination)
            let length = UInt64(info.st_size)
            var start = 0
            if resume, length > 0, length <= size {
                start = try await matchingOffset(reader: handle, length: length, readChunk: readChunk)
            }
            // A mismatch must discard the old prefix even if Pause raced the
            // overlap reply. A successful truncation starts a new, resumable file.
            if length != UInt64(start) {
                do { try handle.truncate(atOffset: UInt64(start)) }
                catch {
                    await attempt?.sourceChanged()
                    throw error
                }
            }
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(start))
            return (handle, start)
        } catch {
            try? handle.close()
            throw error
        }
    }

    /// The local length a transfer may continue from, or zero. The partial file must be a
    /// regular file no longer than the remote file or the limit, and its final bytes (up to
    /// `resumeOverlapBytes`) must equal the server's bytes at the same offsets. Size and
    /// modification time alone miss a same-length rewrite within one timestamp tick.
    static func resumableOffset(destination: URL, size: UInt64, limit: Int,
                                readChunk: (UInt64, UInt32) async throws -> ByteBuffer) async throws -> Int {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let length = (attributes[.size] as? NSNumber)?.uint64Value,
              length > 0, length <= size, length <= UInt64(limit) else { return 0 }
        guard let reader = try? FileHandle(forReadingFrom: destination) else { return 0 }
        defer { try? reader.close() }
        return try await matchingOffset(reader: reader, length: length, readChunk: readChunk)
    }

    private static func matchingOffset(reader: FileHandle, length: UInt64,
                                       readChunk: (UInt64, UInt32) async throws -> ByteBuffer) async throws -> Int {
        let overlap = Int(min(length, UInt64(resumeOverlapBytes)))
        let overlapStart = length - UInt64(overlap)
        guard (try? reader.seek(toOffset: overlapStart)) != nil,
              let local = try? reader.read(upToCount: overlap), local.count == overlap else { return 0 }
        // A later READ can fail. Act on a differing piece before requesting
        // the next one, so the caller can discard the prefix immediately.
        var matched = 0
        while matched < overlap {
            let bytes = try await readChunk(overlapStart + UInt64(matched), UInt32(overlap - matched))
            let count = bytes.readableBytes
            guard count > 0, count <= overlap - matched,
                  local.dropFirst(matched).prefix(count).elementsEqual(bytes.readableBytesView) else { return 0 }
            matched += count
        }
        return Int(length)
    }

    /// User-tapped document links are bounded by the connection's canonical starting folder.
    /// Canonicalizing both source and destination also rejects symlinks escaping that root.
    public func resolveDocumentLink(profile: ConnectionProfile, documentPath: String, reference: String) async throws -> RemoteEntry {
        try Task.checkCancellation()
        let session = try await session(for: profile)
        return try await performRead(session: session) { sftp, _, _ in
            // Two round trips: the root and the document are asked for together, then the target and what it is.
            // Each answer is judged in the order that makes it safe, the boundary first.
            let (_, rootPath) = try await Self.directoryPath(profile.startingDirectory, sftp: sftp)
            let documentCanonical = sftp.sendRealPath(atPath: try Self.validated(documentPath))
            let root = try await rootPath.get()
            let document = try await documentCanonical.get()
            guard RemoteResourcePath.contains(document, in: root) else { throw RemoteDocumentLinkError.outsideConnection }
            let requested = try RemoteDocumentLinkPath.resolve(reference, relativeTo: document, connectionRoot: root)
            let target = try Self.validated(requested)
            let canonicalPath = sftp.sendRealPath(atPath: target)
            // Both follow links from the same path, so they describe the same file. It is only a
            // description: reading the file checks the boundary again on the handle it opens.
            let describing = sftp.sendAttributes(at: target)
            let canonical = try await canonicalPath.get()
            guard RemoteResourcePath.contains(canonical, in: root) else { throw RemoteDocumentLinkError.outsideConnection }
            let attributes = try await describing.get()
            let entry = Self.entry(name: RemotePath.name(of: canonical), path: canonical, attributes: attributes)
            guard entry.kind == .file, DocumentPolicy.kind(filename: entry.name) != .unsupported else {
                throw RemoteDocumentLinkError.unsupportedFile
            }
            try Task.checkCancellation()
            return RemoteEntry(name: entry.name, path: entry.path, kind: entry.kind, size: entry.size,
                               modifiedAt: entry.modifiedAt, navigationRoot: root, exportFilename: RemotePath.name(of: requested),
                               permissions: entry.permissions)
        }
    }

    public func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        let session = try await session(for: profile)
        return try await performRead(session: session) { sftp, _, _ in
            // One round trip: both follow links from the same path, so they describe the same entry.
            let requested = try Self.validated(path)
            let canonicalPath = sftp.sendRealPath(atPath: requested)
            let describing = sftp.sendAttributes(at: requested)
            let canonical = try await canonicalPath.get()
            let attributes = try await describing.get()
            return Self.entry(name: RemotePath.name(of: canonical), path: canonical, attributes: attributes)
        }
    }

    /// The key exchange of the open connection, if it is the one for `connectionID`.
    public func keyExchange(of connectionID: UUID) -> ConnectionKeyExchange? {
        guard let active, active.profile.id == connectionID else { return nil }
        return active.keyExchange
    }

    public func disconnect() async {
        credentials.clear()
        closeTransport()
        await identityStore.clearSession()
    }

    /// A completed foreground download releases its socket without locking keys used
    /// by browsing or subsequent user-initiated downloads in the same app session.
    public func closeSessionPreservingUnlockedIdentities() { closeTransport() }

    /// With `profile`, only to make way for another connection of the same one: work still ending on a
    /// connection retired for it carries on.
    private func closeTransport(reconnecting profile: ConnectionProfile? = nil) {
        if profile == nil || [active?.profile, pending?.profile].contains(where: { $0 != nil && $0 != profile }) {
            requestedClosings &+= 1
        }
        generation &+= 1
        pending?.abandon()
        pending = nil
        let old = active
        active = nil
        old?.control.close()
        for session in retired where session.profile != profile { session.control.close() }
    }

    /// With `silent`, opens the connection that may take its place, leaving it in use meanwhile.
    private func session(for profile: ConnectionProfile, replacing silent: (session: LiveSession, since: ContinuousClock.Instant)? = nil,
                         readBudget: ReadBudget? = nil, browsing: ListingAttempt? = nil) async throws -> LiveSession {
        try Task.checkCancellation()
        // A queued member must not start another login after the private
        // folder's speculative SSH channel timed out. Retry owns a new host.
        guard !folderOpenTimedOut else { throw RemoteFileError.timedOut }
        guard profile.hasValidSSHEndpoints else {
            throw RemoteFileError.operationFailed("Enter a valid hostname, username, and port from 1 to 65535 for both endpoints.")
        }
        if silent == nil, let active, active.profile == profile, !active.control.isCancelled, active.client.isConnected { return active }
        if let pending, pending.profile == profile, pending.join() {
            readBudget?.follow(pending.input)
            browsing?.set(pending.progress)
            return try await session(from: pending)
        }
        // Retire a previous endpoint without clearing an identity the UI has just
        // unlocked for this attempt. Explicit disconnect/backgrounding clears it.
        if silent == nil { closeTransport(reconnecting: profile) }
        let control = SocketControl()
        let identityStore = self.identityStore
        let metadataStore = self.metadataStore
        let trustStore = self.trustStore
        let timeout = timeoutSeconds
        let folderKeys = self.folderKeys
        let destinationKey = VerifiedHostKey(), jumpHostKey = profile.jumpHost == nil ? nil : VerifiedHostKey()
        let destinationExchange = AgreedKeyExchange(), jumpExchange = profile.jumpHost == nil ? nil : AgreedKeyExchange()
        let progress = ListingProgress(destination: destinationExchange, jump: jumpExchange)
        progress.verifying.set(jumpHostKey ?? destinationKey)
        browsing?.set(progress)
        let arrivals = ConnectionArrivals()
        let credentials = self.credentials
        let input = SignInTime()
        readBudget?.follow(input)
        let login = credentials.begin(profile.id, input: input, cancel: { control.close() })
        let connecting = Task<LiveSession, Error> {
            var accepted = false
            defer { credentials.finish(login, success: accepted) }
            // Unlock both keys before opening sockets. Each error carries the identity needing UI.
            func key(_ id: UUID) async throws -> IdentityPrivateKey {
                let metadata: IdentityMetadata
                do { metadata = try await metadataStore.identity(id: id) }
                catch {
                    // The saved identity can be missing before either socket opens.
                    progress.stage.set(.authenticating)
                    throw error
                }
                do { return try await identityStore.unlock(metadata) }
                catch IdentityError.missingPassphrase { throw ConnectionIdentityUnlockRequired(identity: metadata) }
            }
            let jumpKey: IdentityPrivateKey?
            if let hop = profile.jumpHost { jumpKey = try await key(hop.identityID) } else { jumpKey = nil }
            let privateKey: IdentityPrivateKey?
            if let id = profile.identityID { privateKey = try await key(id) } else { privateKey = nil }
            let session = try await Self.deadline(seconds: timeout, inputTime: { input.elapsed }, close: { control.close() }) {
                func settings(host: String, port: Int, username: String, key: IdentityPrivateKey?, trusted: HostEndpoint,
                              verified: VerifiedHostKey?, expected: HostKeyDetails?, exchange: AgreedKeyExchange?) -> SSHClientSettings {
                    @Sendable func answer(_ challenge: NIOSSHKeyboardChallenge?) async throws -> [String] {
                        guard !control.isCancelled, let hostKey = verified?.value else { throw CancellationError() }
                        if profile.requiresPostQuantumKeyExchange, exchange?.value.map(KeyExchangeAlgorithm.isPostQuantum) != true {
                            throw RemoteFileError.securityFailure(Self.noPostQuantumKeyExchange(jumpHost: profile.jumpHost != nil))
                        }
                        let request = SSHSignInPrompt(profile: profile, endpoint: trusted, username: username, challenge: challenge, login: login)
                        let keys = ServerHostKeys(destination: hostKey, jumpHost: jumpHostKey?.value)
                        let answers = try await credentials.answer(request, attempt: login, keys: keys)
                        guard !control.isCancelled, verified?.value == hostKey else { throw CancellationError() }
                        return answers
                    }
                    var value = SSHClientSettings(
                        host: host, port: port,
                        authenticationMethod: {
                            if let key {
                                return key.authentication(username: username).withSecondFactor(username: username) { try await answer($0) }
                            }
                            if profile.authMethod == .password {
                                return .sessionPassword(username: username, password: { try await answer(nil)[0] }) { try await answer($0) }
                            }
                            return .keyboardInteractive(username: username) { try await answer($0) }
                        },
                        hostKeyValidator: .custom(TrustValidator(store: trustStore, endpoint: trusted, verified: verified, expected: expected))
                    )
                    value.connectTimeout = .seconds(Int64(timeout))
                    value.loginTimeout = .seconds(Int64(timeout) + 120)
                    // NIOSSH also uses this as its receive window, which has to hold a full transfer window.
                    value.protocolOptions = [.maximumPacketSize(1 << 23)]
                    value.onChannelCreated = { control.install($0) }
                    value.onKeyExchangeAgreed = { exchange?.record($0) }
                    value.requiresPostQuantumKeyExchange = profile.requiresPostQuantumKeyExchange
                    return value
                }
                do {
                    try Task.checkCancellation()
                    // Trusted as the server behind this jump host, not as that address reached directly.
                    var destination = settings(host: profile.host, port: profile.port, username: profile.username, key: privateKey,
                                               trusted: .destination(of: profile), verified: destinationKey, expected: folderKeys?.destination, exchange: destinationExchange)
                    destination.onChannelCreated = { control.install($0); arrivals.watch($0) }
                    let client: SSHClient
                    var bastion: SSHClient?
                    if let hop = profile.jumpHost, let jumpKey {
                        let jump = try await SSHClient.connect(to: settings(host: hop.host, port: hop.port, username: hop.username, key: jumpKey,
                                                                            trusted: HostEndpoint(host: hop.host, port: hop.port), verified: jumpHostKey, expected: folderKeys?.jumpHost,
                                                                            exchange: jumpExchange))
                        try credentials.endNotice(login)
                        bastion = jump
                        progress.verifying.set(destinationKey)
                        try Task.checkCancellation()
                        client = try await jump.jump(to: destination)
                    } else {
                        client = try await SSHClient.connect(to: destination)
                    }
                    try Task.checkCancellation()
                    // The offer already excludes classical exchanges; this holds even if an implementation slipped in.
                    let hops = [destinationExchange] + (jumpExchange.map { [$0] } ?? [])
                    if profile.requiresPostQuantumKeyExchange,
                       !hops.allSatisfy({ $0.value.map(KeyExchangeAlgorithm.isPostQuantum) ?? false }) {
                        throw RemoteFileError.securityFailure(Self.noPostQuantumKeyExchange(jumpHost: profile.jumpHost != nil))
                    }
                    try credentials.endNotice(login)
                    guard !control.isCancelled else { throw CancellationError() }
                    arrivals.connected()
                    return LiveSession(profile: profile, client: client, control: control, bastion: bastion, arrivals: arrivals,
                                       destinationKey: destinationKey, jumpHostKey: jumpHostKey,
                                       destinationExchange: destinationExchange, jumpExchange: jumpExchange)
                } catch {
                    if control.isCancelled { throw CancellationError() }
                    control.close()
                    throw error
                }
            }
            try Task.checkCancellation()
            accepted = true
            return session
        }

        let attempt = ConnectionAttempt(profile: profile, control: control, connecting: connecting, arrivals: arrivals,
                                        input: input, progress: progress, replacing: silent)
        pending = attempt
        return try await session(from: attempt)
    }

    /// Waits for `attempt`, which the caller has already joined. Giving up returns at once and leaves the
    /// attempt running for the other requests waiting on it.
    private func session(from attempt: ConnectionAttempt) async throws -> LiveSession {
        let joinedGeneration = generation
        let outcome = FirstOutcome<LiveSession>()
        Task { outcome.resolve(await settle(attempt)) }
        do {
            let session = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { outcome.install($0) }
            } onCancel: {
                if outcome.resolve(.failure(CancellationError())) { attempt.leave() }
            }
            // Disconnect, or a request for another endpoint, may have closed it since.
            guard generation == joinedGeneration, !Task.isCancelled else { throw CancellationError() }
            return session
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    /// How `attempt` ended, in the same words for every request. The first to ask puts the connection to use.
    private func settle(_ attempt: ConnectionAttempt) async -> Result<LiveSession, Error> {
        let result = await attempt.connecting.result
        let isFirst = pending === attempt
        if isFirst { pending = nil }
        guard attempt.finish() else { return .failure(CancellationError()) }
        switch result {
        case .success(let session):
            if isFirst {
                if let old = active {
                    if let silent = attempt.replacing, silent.session === old, old.isOpen, !old.arrivals.areSilent(since: silent.since) {
                        // It answered after all, so it stays, with whatever is running on it.
                        session.control.close()
                        return .failure(CancellationError())
                    }
                    retire(old)
                }
                active = session
                measurements.connections += 1
                measurements.lastConnectionSeconds = Date().timeIntervalSince(attempt.started)
            }
            return result
        case .failure(let error):
            return .failure(Self.connectionFailure(error, profile: attempt.profile))
        }
    }

    /// What a failed connection is reported as, to the caller that started it and to any that joined it.
    nonisolated static func connectionFailure(_ error: Error, profile: ConnectionProfile) -> Error {
        if profile.jumpHost != nil, isChannelRefusal(error) {
            return RemoteFileError.unavailable("The jump host couldn't reach the destination. Check its hostname and port, and that the jump host permits TCP forwarding to it.")
        }
        if let sshError = error as? NIOSSHError, sshError.type == .keyExchangeNegotiationFailure {
            if profile.requiresPostQuantumKeyExchange, sshError.isMissingCommonKeyExchangeAlgorithm {
                return RemoteFileError.securityFailure(noPostQuantumKeyExchange(jumpHost: profile.jumpHost != nil))
            }
            return RemoteFileError.securityFailure(noCommonAlgorithms(jumpHost: profile.jumpHost != nil))
        }
        return mapped(error)
    }

    /// A connection that requires a post-quantum key exchange, refused by a server, or jump host, without one.
    nonisolated static func noPostQuantumKeyExchange(jumpHost: Bool) -> String {
        "This connection requires a post-quantum key exchange, and this server\(jumpHost ? " or its jump host" : "") offers none. "
            + "RemoteFiles supports mlkem768x25519-sha256 (OpenSSH 9.9 or later) and sntrup761x25519-sha512 (OpenSSH 8.5 or later). "
            + "Update the server, or turn off Require Post-Quantum Key Exchange in the connection's Advanced settings."
    }

    /// Several negotiation failures share one error, so name the requirements without guessing which failed.
    nonisolated static func noCommonAlgorithms(jumpHost: Bool) -> String {
        "RemoteFiles and this server\(jumpHost ? " or its jump host" : "") have no secure connection method in common, so it can't connect. "
            + "RemoteFiles needs AES-GCM encryption (aes256-gcm@openssh.com or aes128-gcm@openssh.com) or ChaCha20-Poly1305 (chacha20-poly1305@openssh.com) with strict key exchange, "
            + "Curve25519 or elliptic-curve Diffie-Hellman key exchange, and an Ed25519 or ECDSA host key. "
            + "RemoteFiles doesn't fall back to weaker methods. Ask the server's administrator which of these the server lacks."
    }

    /// Short operations share the session's SFTP channel, saving the channel-open, subsystem and
    /// version round trips on every tap. A cancelled caller returns at once while its operation
    /// drains the in-flight request. Any failure retires the channel once its other users finish,
    /// so an interrupted operation cannot leave a handle open on a reused channel.
    ///
    /// A deadline marks the channel closing before the timeout is reported, so no later operation
    /// reuses it: the timed-out work holds the channel until the server confirms the close or the
    /// close grace expires, and the half-closed channel would fail the next request.
    ///
    /// An operation that has what its caller needs can leave its handles closing in `DeferredCloses`
    /// rather than wait a round trip for the replies. The channel stays in use until they arrive, and
    /// a failed close retires it just as a failed operation would. A close still unanswered after a
    /// full deadline closes the channel, which also ends anything else outstanding on it.
    ///
    /// A read that `repeats` another shares its `budget`, and leaves a connection whose channel is still opening
    /// for the next request, unless it stays silent for the close grace.
    private func perform<T: Sendable>(session: LiveSession, role: SFTPChannelRole = .foreground, progress: DeadlineExtension? = nil,
                                      budget: ReadBudget? = nil, repeats: Bool = false,
                                      managing: Bool = false,
                                      operation: @escaping @Sendable (SFTPClient, DeferredCloses) async throws -> T) async throws -> T {
        let channel = SFTPChannelControl(), asked = ContinuousClock.now
        let prepareFiles = expectsFolderFiles && (role == .walk || managing)
        do {
            // Outside the deadline: on a one-channel server this waits for a transfer, which may take a while.
            try await enterForeground(session)
            let observe = ForegroundAdmission.observer
            if let observe { await observe(false) }
            return try await Self.sharedDeadline(seconds: timeoutSeconds, from: budget?.start(waited: asked.duration(to: .now)),
                extending: progress, readBudget: budget, grace: dedicatedCloseGrace,
                closeChannel: { channel.close(); return repeats || channel.hasClient }, closeSession: { session.control.close() }) {
                let shared: SharedSFTPChannel
                do { shared = try await self.acquireSFTP(for: session, role: role) } catch {
                    await self.leaveForeground(session)
                    throw error
                }
                if repeats, channel.isClosed {
                    // Too late, but nothing was sent on the channel, and the next request may be waiting for it.
                    await self.release(shared, from: session, reusable: true, leaving: true)
                    throw CancellationError()
                }
                channel.install(shared.client, closing: shared.closing)
                if let observe { await observe(true) }
                let closes = DeferredCloses()
                do {
                    try Task.checkCancellation()
                    if prepareFiles {
                        await self.startFolderChannel(on: session)
                        try Task.checkCancellation()
                    }
                    let value = try await operation(shared.client, closes)
                    let pending = closes.take()
                    if pending.isEmpty {
                        await self.release(shared, from: session, reusable: true, leaving: true)
                    } else {
                        Task { await self.release(shared, from: session, reusable: await self.settle(pending, on: shared, session: session), leaving: true) }
                    }
                    return value
                } catch {
                    let pending = closes.take()
                    if pending.isEmpty {
                        await self.release(shared, from: session, reusable: false, leaving: true)
                    } else {
                        Task { _ = await self.settle(pending, on: shared, session: session); await self.release(shared, from: session, reusable: false, leaving: true) }
                    }
                    throw error
                }
            }
        } catch let retry as RetryFolderAdmission where !channel.hasClient {
            // acquireSFTP released our grant before any operation was issued.
            // Queue outside the request deadline and acquire a fresh grant.
            try Task.checkCancellation()
            if case .directory(let retired) = retry, retired.users > 0 {
                let started = ContinuousClock.now
                let queue = retired.replacements ?? PendingTransferChannel()
                retired.replacements = queue
                let id = UUID(), waiter = queue.join(id)
                defer { queue.waiters[id] = nil }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { waiter.install($0) }
                } onCancel: { waiter.resolve(.failure(CancellationError())) }
                try Task.checkCancellation()
                budget?.start(waited: started.duration(to: .now))
            }
            return try await perform(session: session, role: role, progress: progress, budget: budget,
                                     repeats: repeats, managing: managing, operation: operation)
        } catch {
            retireBrokenSocket(error, session: session)
            throw Self.mapped(error)
        }
    }

    /// As `perform`, for browsing's reads, which are safe to ask again. A network can go away without a word (from
    /// Wi-Fi to cellular, or a firewall that has forgotten the connection), and requests on the old connection then
    /// go unanswered while a new one would work. So a read that has had no byte from the server for a while asks it
    /// for a sign of life, and after more silence opens a second connection beside the first. Whichever answers
    /// first wins: the old connection is given up only once the new one has signed in and nothing at all has
    /// arrived on the old one meanwhile. A slow link answers on the old one first, and a server whose disk has
    /// stalled still answers the sign of life. Nothing that changes a file comes through here.
    ///
    /// Both attempts, and connecting in between, share one deadline. When it runs out, a connection still opening
    /// carries on for the next request, if the server is answering it.
    private func performRead<T: Sendable>(session: LiveSession, role: SFTPChannelRole = .foreground, browsing: ListingAttempt? = nil,
                                          operation: @escaping @Sendable (SFTPClient, DeferredCloses, DeadlineExtension) async throws -> T) async throws -> T {
        let budget = ReadBudget()
        guard role == .foreground else { return try await attemptRead(on: session, role: role, budget: budget, operation: operation) }
        let started = ContinuousClock.now, closings = requestedClosings
        let outcome = FirstOutcome<ReadAttempt<T>>()
        let first = Task { try await self.attemptRead(on: session, budget: budget, browsing: browsing, operation: operation) }
        let watch = Task {
            let replacement = ListingAttempt()
            do {
                if try await self.replaceIfSilent(session, since: started, budget: budget, browsing: replacement) {
                    outcome.resolve(.success(.repeatable(nil)))
                }
            } catch {
                // A speculative network or trust failure still leaves the original read in charge.
                // If the user was asked to sign in, don't hide rejection or cancellation behind
                // the old socket's timeout. Keep the two attempts' progress separate until one wins.
                guard !Task.isCancelled, closings == requestedClosings, active === session,
                      session.arrivals.areSilent(since: started), let progress = replacement.value,
                      progress.verifying.value?.stage == .authenticating else { return }
                switch error {
                case RemoteFileError.authenticationFailed, RemoteFileError.securityFailure, is CancellationError:
                    if outcome.resolve(.failure(error)) {
                        browsing?.set(progress)
                        retire(session)
                    }
                default: break
                }
            }
        }
        Task {
            switch await first.result {
            case .success(let value): outcome.resolve(.success(.answered(value)))
            case .failure(let error):
                outcome.resolve(self.mayRepeat(after: error, on: session, since: started, closings: closings) ? .success(.repeatable(error)) : .failure(error))
            }
        }
        var leavesConnecting = false
        defer { first.cancel(); if !leavesConnecting { watch.cancel() } }
        let reason: Error?
        do {
            switch try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { outcome.install($0) }
            }, onCancel: {
                first.cancel(); watch.cancel()
                outcome.resolve(.failure(CancellationError()))
            }) {
            case .answered(let value): return value
            case .repeatable(let error): reason = error
            }
        } catch RemoteFileError.timedOut {
            leavesConnecting = isConnecting(to: session.profile)
            throw RemoteFileError.timedOut
        }
        // The replacement, now in use, or a connection opened because the old one ended. Once: it isn't raced again.
        let original = browsing?.value
        let connecting = Task {
            guard closings == requestedClosings else { throw RemoteFileError.connectionEnded }
            return try await self.session(for: session.profile, readBudget: budget, browsing: browsing)
        }
        let replacement: LiveSession
        do {
            replacement = try await Self.detachedDeadline(seconds: timeoutSeconds, from: budget.start(), readBudget: budget, onTimeout: {}) { try await connecting.value }
        } catch RemoteFileError.timedOut {
            if !isConnecting(to: session.profile) { connecting.cancel() }
            // If reporting the first failure, keep that attempt's stage and exchange too.
            if reason != nil, let original { browsing?.set(original) }
            throw reason ?? RemoteFileError.timedOut
        } catch {
            connecting.cancel()
            throw error
        }
        let again = ContinuousClock.now, silent = LockedFlag()
        let listening = Task { if try await self.isSilent(replacement, since: again) { silent.set() } }
        defer { listening.cancel() }
        do {
            return try await attemptRead(on: replacement, budget: budget, repeats: true, browsing: browsing, operation: operation)
        } catch RemoteFileError.timedOut {
            // Dead too, so the next request connects at once.
            if silent.isSet, replacement.arrivals.areSilent(since: again), active === replacement { retire(replacement) }
            throw RemoteFileError.timedOut
        }
    }

    /// `repeatable`: ask again on another connection, because of this error or because one has replaced a silent one.
    private enum ReadAttempt<T: Sendable>: Sendable { case answered(T), repeatable(Error?) }

    private func attemptRead<T: Sendable>(on session: LiveSession, role: SFTPChannelRole = .foreground, budget: ReadBudget, repeats: Bool = false,
                                          browsing: ListingAttempt? = nil,
                                          operation: @escaping @Sendable (SFTPClient, DeferredCloses, DeadlineExtension) async throws -> T) async throws -> T {
        let progress = DeadlineExtension()
        let listing = browsing.map { attempt in
            let current = ListingProgress(destination: session.destinationExchange, jump: session.jumpExchange)
            current.stage.set(.openingSFTP)
            attempt.set(current)
            return current
        }
        return try await perform(session: session, role: role, progress: progress, budget: budget, repeats: repeats) {
            listing?.stage.set(.listingDirectory)
            return try await operation($0, $1, progress)
        }
    }

    /// Whether a connection is being opened that the server answered lately. One that has gone silent as well would
    /// only hold up the next request.
    private func isConnecting(to profile: ConnectionProfile) -> Bool {
        guard let pending, pending.profile == profile else { return false }
        return pending.arrivals.heard(since: .now - (silenceLimits.beforeProbe + silenceLimits.afterProbe))
    }

    /// Whether `session` has sent nothing since `started`, not even a sign of life when asked for one.
    private func isSilent(_ session: LiveSession, since started: ContinuousClock.Instant) async throws -> Bool {
        try await Task.sleep(for: silenceLimits.beforeProbe)
        guard session.arrivals.areSilent(since: started) else { return false }
        session.arrivals.askForSignOfLife()
        // At least two round trips, judging by how long signing in took.
        try await Task.sleep(for: max(silenceLimits.afterProbe, session.arrivals.setUp / 3))
        return session.arrivals.areSilent(since: started)
    }

    /// Whether another connection has taken the place of `session`, which had sent nothing since `started`.
    private func replaceIfSilent(_ session: LiveSession, since started: ContinuousClock.Instant, budget: ReadBudget,
                                 browsing: ListingAttempt) async throws -> Bool {
        guard try await isSilent(session, since: started) else { return false }
        if active === session {
            guard pending != nil || session.mayBeReplaced() else { return false }
            _ = try await self.session(for: session.profile, replacing: (session, started), readBudget: budget, browsing: browsing)
        }
        return active.map { $0 !== session && $0.profile == session.profile } ?? false
    }

    /// Whether a failed read should be asked again on another connection: only if its connection ended without
    /// a byte in reply, and nobody closed it on purpose. After a deadline in silence the read fails, but its
    /// connection is retired, so the next request opens another at once instead of waiting for this one to close.
    private func mayRepeat(after error: Error, on session: LiveSession, since started: ContinuousClock.Instant, closings: UInt64) -> Bool {
        guard Self.endsConnection(error), closings == requestedClosings, session.arrivals.areSilent(since: started) else { return false }
        if case RemoteFileError.timedOut = error {
            if active === session { retire(session) }
            return false
        }
        guard !session.isOpen, [active?.profile, pending?.profile].allSatisfy({ $0 == nil || $0 == session.profile }) else { return false }
        if let active, active !== session { return true }
        return pending != nil || session.mayBeReplaced()
    }

    /// Gives `session` to no more requests. What is running on it keeps its own deadlines and drain rule: a
    /// transfer may still be finishing, or need its outcome settled before it is tried again.
    private func retire(_ session: LiveSession) {
        if active === session { active = nil }
        retired.append(session)
        Task {
            while session.isOpen, session.foregroundUsers > 0 || session.transferChannels.count > 0 || session.helperChannels.count > 0 {
                try? await Task.sleep(for: dedicatedCloseGrace)
            }
            session.control.close()
            retired.removeAll { $0 === session }
        }
    }

    private enum RetryFolderAdmission: Error {
        case loan
        case directory(SharedSFTPChannel)
    }

    /// A probe can retire the directory channel after a file has already
    /// claimed the spare. Make that file slot returnable on the next demand
    /// for metadata, without inferring a permanent one-channel limit.
    private func foregroundLoan(in session: LiveSession) -> ForegroundLoan? {
        if let loan = session.foregroundLoan { return loan }
        guard session.sftp[.foreground] == nil, session.openingSFTP[.foreground] == nil,
              let batch = folderBatch, batch.session === session,
              !batch.control.hasInactiveClient, let closed = batch.control.closeFuture else { return nil }
        let loan = ForegroundLoan()
        session.foregroundLoan = loan
        closed.whenComplete { _ in Task { await self.endLoan(loan, in: session) } }
        measurements.foregroundLoans += 1
        lend(loan, to: batch)
        return loan
    }

    /// Waits while a transfer holds the session slot that browsing lent it (see `lendForeground`), then counts
    /// the caller as using the session's shared channels until `leaveForeground`. Cancellable.
    private func enterForeground(_ session: LiveSession) async throws {
        while let loan = foregroundLoan(in: session) {
            // The slot came back and `endLoan` counted this caller in, ahead of any transfer.
            if try await wait(on: loan, admitted: true) { return }
        }
        session.foregroundUsers += 1
    }

    /// A transfer waiting for the slot to come back. It isn't counted in: browsing goes first.
    private func waitWhileLent(_ session: LiveSession) async throws {
        while let loan = session.foregroundLoan { _ = try await wait(on: loan, admitted: false) }
    }

    private func wait(on loan: ForegroundLoan, admitted: Bool) async throws -> Bool {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Bool, Error>) in
                if Task.isCancelled { waiter.resume(throwing: CancellationError()); return }
                loan.waiters[id] = (waiter, admitted)
                if let borrower = loan.borrower { returnLoanIfIdle(borrower) }
            }
        } onCancel: {
            Task { await self.abandonWait(id, on: loan) }
        }
    }

    private func abandonWait(_ id: UUID, on loan: ForegroundLoan) {
        loan.waiters.removeValue(forKey: id)?.0.resume(throwing: CancellationError())
    }

    private func leaveForeground(_ session: LiveSession) {
        session.foregroundUsers -= 1
        if session.foregroundUsers == 0, let drained = session.foregroundLoan?.drained {
            session.foregroundLoan?.drained = nil
            drained.resume()
        }
    }

    /// The caller can return before the request drains, including on cancellation. Only the
    /// operation itself can disarm the fallback, never the caller leaving detachedDeadline.
    nonisolated static func sharedDeadline<T: Sendable>(seconds: UInt64, from start: ContinuousClock.Instant? = nil, extending progress: DeadlineExtension? = nil,
        readBudget: ReadBudget? = nil, grace: Duration, closeChannel: @escaping @Sendable () -> Bool, closeSession: @escaping @Sendable () -> Void,
        operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let drained = LockedFlag()
        return try await detachedDeadline(seconds: seconds, from: start, extending: progress, readBudget: readBudget, onTimeout: {
            guard closeChannel() else { closeSession(); return }
            drained.closeIfStalled(after: grace, closeSession)
        }) {
            defer { drained.set() }
            return try await operation()
        }
    }

    private func settle(_ pending: [EventLoopFuture<Void>], on shared: SharedSFTPChannel, session: LiveSession) async -> Bool {
        await DeferredCloses.succeeded(pending, within: .seconds(Int64(timeoutSeconds)), grace: dedicatedCloseGrace,
                                       closeSession: { session.control.close() }) {
            // Marked first, so that nothing reuses a channel being closed.
            shared.closing.set()
            shared.close()
        }
    }

    private func perform<T: Sendable>(session: LiveSession,
                                      operation: @escaping @Sendable (SFTPClient) async throws -> T) async throws -> T {
        try await perform(session: session, progress: nil) { sftp, _ in try await operation(sftp) }
    }

    /// Streaming transfers own a child SFTP channel. Cancelling or timing out closes it, releasing
    /// its handles without delaying browsing requests queued behind bulk reads.
    private func performOnDedicatedChannel<T: Sendable>(session: LiveSession, timeout: UInt64, purpose: DedicatedChannelPurpose = .transfer,
                                                        operation: @escaping @Sendable (SFTPClient) async throws -> T) async throws -> T {
        try await performOnDedicatedChannel(session: session, budget: .total(timeout), purpose: purpose) { sftp, _ in
            try await operation(sftp)
        }
    }

    private enum DedicatedChannelBudget { case total(UInt64), idle(Duration) }

    /// A transfer may reclaim the walk's channel, or borrow browsing's on a one-channel server, when the server
    /// refuses it a channel. The search helper does neither here: `searchFolders` decides what its refusal means.
    private enum DedicatedChannelPurpose: Equatable { case transfer, search(expectsRoom: Bool) }

    /// A search returns as soon as it has what its caller needs, instead of waiting a round trip for the channel
    /// to close. Only for work that leaves nothing behind that a later write could hit.
    private func performOnDedicatedChannel<T: Sendable>(session: LiveSession, budget: DedicatedChannelBudget,
        purpose: DedicatedChannelPurpose = .transfer,
        operation: @escaping @Sendable (SFTPClient, TransferActivity) async throws -> T) async throws -> T {
        let channel = SFTPChannelControl()
        measurements.sftpChannels += 1
        let drained = LockedFlag(), grace = dedicatedCloseGrace, closesInBackground = purpose != .transfer
        // The caller waits for `work` to drain, so a late write cannot follow a cancelled or
        // expired transfer. Closing the SFTP channel needs the server's reply, which never
        // arrives over a dead network, and the drain would then wait for TCP to give up or the
        // network to return. If the channel has not drained within the grace period, close the
        // socket: pending requests then fail locally and the caller sees the outcome.
        let close: @Sendable () -> Void = {
            channel.close()
            guard channel.hasClient else { session.control.close(); return }
            drained.closeIfStalled(after: grace) { session.control.close() }
        }
        let work: @Sendable (TransferActivity) async throws -> T = { activity in
            defer { drained.set() }
            let sftp = try await self.openTransferSFTP(for: session, purpose: purpose).sftp
            channel.install(sftp)
            do {
                try Task.checkCancellation()
                let value = try await operation(sftp, activity)
                if closesInBackground { Task { try? await sftp.close() } } else { try await sftp.close() }
                return value
            } catch {
                if closesInBackground { Task { try? await sftp.close() } } else { try? await sftp.close() }
                throw error
            }
        }
        do {
            switch budget {
            case .total(let seconds):
                return try await Self.deadline(seconds: seconds, close: close) { try await work(.ignored) }
            case .idle(let interval):
                return try await TransferIdleDeadline.run(idle: interval, clock: ContinuousClock(), close: close, operation: work)
            }
        } catch {
            retireBrokenSocket(error, session: session)
            // Search still needs the protocol status to select its ordinary SFTP walk.
            if case .search = purpose { throw error }
            throw Self.mapped(error)
        }
    }

    /// As `performOnDedicatedChannel`, on the batch's shared channel. The operation keeps its own idle deadline
    /// (`managedTransferIdle`), its caller waits for it to drain, and a channel that hasn't drained within the
    /// grace period closes the socket. A deadline or cancellation closes the channel for every file on it, and the
    /// next file opens another. Nothing starts once the batch has ended, so a cancelled file arriving late can't
    /// open a channel only to close the connection. A channel still opening isn't a reason to close the socket at
    /// once: the open is shared, and the grace period covers a dead connection.
    ///
    /// With `sharing`, for the download queue's small files, cancelling one doesn't close the channel under the
    /// others: the operation sees its cancellation once its requests are answered and closes its own handle. The
    /// channel closes at once if every file on it is stopping, or once a grace period passes with nothing arriving
    /// for any of them. Their idle deadlines are shared too (`OverlappedRemoteFileDownloading`).
    private func performOnBatchChannel<T: Sendable>(session: LiveSession, batch: SnapshotTransferBatch, sharing: Bool = false, copySource: Bool = false,
                                                    settleReplies: Bool = false, timeoutFailure: LockedFlag? = nil,
                                                    operation: @escaping @Sendable (SFTPClient, TransferActivity) async throws -> T) async throws -> T {
        // A wake-up can race another foreground loan or stop. Recheck on the
        // service actor after every suspension, then select and join without one.
        while true {
            try Task.checkCancellation()
            guard !batch.ended else { throw CancellationError() }
            guard session.isOpen else { throw RemoteFileError.connectionEnded }
            if let retiring = batch.retiring {
                TransferQueueing.observer?(true)
                defer { TransferQueueing.observer?(false) }
                let id = UUID(), waiter = retiring.join(id)
                defer { retiring.waiters[id] = nil }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { waiter.install($0) }
                } onCancel: { waiter.resolve(.failure(CancellationError())) }
                continue
            }
            // No more work on a loan browsing wants back. Queueing is outside
            // the file's idle deadline and the caller's own (see TransferQueueing).
            if let loan = session.foregroundLoan, !loan.waiters.isEmpty {
                if loan === batch.loan { returnLoanIfIdle(batch) }
                TransferQueueing.observer?(true)
                defer { TransferQueueing.observer?(false) }
                try await waitWhileLent(session)
                continue
            }
            if let current = batch.session, current !== session || batch.control.isClosed || batch.control.hasInactiveClient {
                retireBatchChannel(batch)
                continue
            }
            break
        }
        if folderKeys != nil, batch.opening == nil { folderBatch = batch }
        let openingID = batch.openingID
        let opening: Task<SFTPClient, Error>
        if let existing = batch.opening {
            opening = existing
        } else {
            let pending = batch.overlappingTransfers ? PendingTransferChannel() : nil
            batch.pendingOpen = pending
            // A private folder has one file batch. Only its pending open can
            // borrow this session's slot while directory work is in progress.
            if folderKeys != nil, let pending {
                pending.admission = TransferAdmission(clock: ContinuousClock())
                session.pendingFolderOpen = pending
            }
            opening = Task {
                defer {
                    if session.pendingFolderOpen === pending { session.pendingFolderOpen = nil }
                    pending?.finish()
                    if batch.openingID == openingID { batch.pendingOpen = nil }
                }
                let channel: TransferChannel
                do {
                    if copySource && batch.overlappingTransfers {
                        channel = try await self.openCopyReader(for: session, pending: pending)
                    } else {
                        channel = try await self.openTransferSFTP(for: session, purpose: .transfer, pending: pending)
                    }
                } catch {
                    // Every original waiter still has this task and its error.
                    // All may have left before the failure, so don't rely on
                    // one of them reaching batchClient to detach this open.
                    if let pending, batch.pendingOpen === pending {
                        batch.opening = nil
                        self.retireBatchChannel(batch)
                    }
                    throw error
                }
                if batch.openingID == openingID {
                    // Nobody may be left to claim the open. An idle loan must
                    // still have a client to close and a slot to hand back.
                    batch.control.install(channel.sftp)
                    if let loan = channel.loan { self.lend(loan, to: batch) }
                }
                return channel.sftp
            }
            batch.session = session; batch.opening = opening
            measurements.sftpChannels += 1
        }
        batch.users += 1
        defer {
            batch.users -= 1
            returnLoanIfIdle(batch)
        }
        let control = batch.control, drained = LockedFlag(), grace = dedicatedCloseGrace
        let pending = batch.pendingOpen
        let closeNow: @Sendable () -> Void = {
            control.close()
            drained.closeIfStalled(after: grace) { session.control.close() }
        }
        // Uploads and both legs of a copy share cancellation accounting, but never one
        // another's idle credit. One stalled file must time out even beside a busy one.
        let independent = batch.overlappingTransfers
        // Even a serial PUT can hand its channel to the next group after a failed probe.
        let replies = independent || settleReplies ? TransferReplies(socket: session.control, grace: grace) : nil
        let sharer = sharing || independent ? UUID() : nil
        if independent || copySource { TransferChannelAdmission.observer?(batch) }
        let waiting = sharer.flatMap { pending?.join($0) }
        if let sharer { batch.share(sharer) }
        // Set here too, for a file cancelled before its operation began.
        defer {
            if let sharer {
                if let pending, pending.waiters.removeValue(forKey: sharer) != nil, pending.waiters.isEmpty {
                    if !withdrawQueuedOpen(pending, batch: batch, session: session) {
                        // A copy may still be describing its source. Leave the open
                        // available for one grace period after the last waiter leaves.
                        pending.unclaimed = sharer
                        Task {
                            try? await Task.sleep(for: grace)
                            self.closeUnclaimedOpen(pending, last: sharer, batch: batch, session: session)
                        }
                    }
                }
                batch.leave(sharer)
                drained.set()
            }
        }
        let close: @Sendable () -> Void = {
            guard let sharer else { closeNow(); return }
            if let replies {
                if waiting?.resolve(.failure(CancellationError())) == true { return }
                // Count only work on this file's own channel. The caller may
                // still be waiting for another connection or a local callback.
                replies.stop()
                control.closeFuture?.whenComplete { [weak replies] _ in replies?.channelClosed() }
                Task { await self.stopBatchUser(sharer, batch: batch, id: openingID, drained: drained) }
                return
            }
            guard batch.stop(sharer) else { closeNow(); return }
            Task {
                var arrivals = batch.arrivals
                while true {
                    try? await Task.sleep(for: grace)
                    if drained.isSet { return }
                    let latest = batch.arrivals
                    if latest == arrivals || !batch.stop(sharer) { closeNow(); return }
                    arrivals = latest
                }
            }
        }
        do {
            // A peer can finish and refill the queue while the timed-out GET still awaits its replies.
            return try await TransferIdleDeadline.run(idle: managedTransferIdle, clock: ContinuousClock(),
                admission: pending?.admission, timeoutFailure: timeoutFailure,
                close: close) { activity in
                defer { drained.set() }
                if sharing, let sharer { batch.share(sharer, received: activity.receivedBytes) }
                if let waiting {
                    if copySource {
                        try await self.waitForCopyOpen(waiting, in: batch, id: openingID, observe: activity.queueObserver)
                    } else {
                        try await withCheckedThrowingContinuation { waiting.install($0) }
                    }
                }
                let sftp = try await self.batchClient(opening, id: openingID, batch: batch)
                try Task.checkCancellation()
                let client = replies.map { replies in
                    sftp.observingRequests { replies.request(started: $0) }
                } ?? sftp
                let credit = sharing ? TransferActivity(receivedBytes: { batch.received($0) }) : activity
                if settleReplies, let replies {
                    return try await replies.settling { try await operation(client, credit) }
                }
                return try await operation(client, credit)
            }
        } catch {
            // The deadline can throw before its worker joins the serial OPEN.
            // Keep the socket fallback armed until that task settles, then
            // retire only the channel this file selected.
            if sharer == nil, !drained.isSet {
                _ = await opening.result
                drained.set()
                if batch.openingID == openingID { retireBatchChannel(batch) }
            }
            retireBrokenSocket(error, session: session)
            throw Self.mapped(error)
        }
    }

    /// A shared opener can enter the foreground queue before or after this
    /// reader joins. Pair the wait on this ticket, even if it is cancelled
    /// while the other files are still waiting for their turn.
    private func waitForCopyOpen(_ ticket: FirstOutcome<Void>, in batch: SnapshotTransferBatch, id: UUID,
                                 observe: @escaping @Sendable (Bool) -> Void) async throws {
        let pending = batch.openingID == id ? batch.pendingOpen : nil
        let key = ObjectIdentifier(ticket)
        pending?.queueObservers[key] = observe
        if pending?.queuedLoan != nil { observe(true) }
        defer {
            pending?.queueObservers[key] = nil
            if pending?.queuedLoan != nil { observe(false) }
        }
        try await withCheckedThrowingContinuation { ticket.install($0) }
    }

    private func stopBatchUser(_ user: UUID, batch: SnapshotTransferBatch, id: UUID, drained: LockedFlag) {
        // Only the actor may decide this is the last user of the live slot.
        // A deadline and cancellation can both call close on a pending open.
        guard !drained.isSet, batch.openingID == id, batch.pendingOpen == nil else { return }
        if !batch.stop(user) { retireBatchChannel(batch) }
    }

    /// Detach the generation immediately. A later admission or the final drain
    /// can join this one bounded close without waiting for unrelated channels.
    private func retireBatchChannel(_ batch: SnapshotTransferBatch) {
        guard let session = batch.session else { return }
        let loan = batch.loan, closed = batch.control.closeFuture
        loan?.borrower = nil
        batch.retire()
        guard let closed, batch.waitForChannelClose || (batch.overlappingTransfers && (!batch.ended || loan != nil)) else { return }
        let slot = OpenChannels(), grace = dedicatedCloseGrace
        slot.add(closed)
        let retiring = PendingTransferChannel()
        batch.retiring = retiring
        Task {
            if !(await slot.closed(within: grace)) { session.control.close() }
            if let loan { self.endLoan(loan, in: session) }
            batch.retiring = nil
            retiring.finish()
        }
    }

    /// Waiting for foreground work to finish owns no request. Withdraw only
    /// this opener's loan, leaving its users and their channel alone.
    private func withdrawQueuedOpen(_ pending: PendingTransferChannel, batch: SnapshotTransferBatch,
                                    session: LiveSession) -> Bool {
        guard batch.pendingOpen === pending, let loan = pending.queuedLoan,
              session.foregroundLoan === loan, let drained = loan.drained else { return false }
        batch.opening?.cancel()
        retireBatchChannel(batch)
        loan.drained = nil
        endLoan(loan, in: session)
        drained.resume()
        return true
    }

    /// Joining again or completing the open disarms this particular grace period.
    private func closeUnclaimedOpen(_ pending: PendingTransferChannel, last: UUID,
                                    batch: SnapshotTransferBatch, session: LiveSession) {
        guard pending.unclaimed == last else { return }
        // The refusal may have arrived after the final waiter left.
        if !withdrawQueuedOpen(pending, batch: batch, session: session) { session.control.close() }
    }

    private func batchClient(_ opening: Task<SFTPClient, Error>, id: UUID, batch: SnapshotTransferBatch) async throws -> SFTPClient {
        do {
            let client = try await opening.value
            guard batch.openingID == id, !batch.control.isClosed, client.isActive else { throw RemoteFileError.connectionEnded }
            return client
        } catch {
            // Other waiters on this open may already have retired it and started a replacement.
            if batch.openingID == id { retireBatchChannel(batch) }
            throw error
        }
    }

    /// A folder save that borrowed browsing's slot gives it back as soon as none of its files is running.
    private func lend(_ loan: ForegroundLoan, to batch: SnapshotTransferBatch) {
        guard !loan.ended else { return }
        batch.loan = loan
        loan.borrower = batch
        // A foreground waiter may have arrived and the final opener left
        // while lendForeground was still replacing browsing's channel.
        returnLoanIfIdle(batch)
    }

    private func returnLoanIfIdle(_ batch: SnapshotTransferBatch) {
        guard batch.users == 0, let loan = batch.loan, !loan.waiters.isEmpty else { return }
        retireBatchChannel(batch)
    }

    /// A failed peer's description can retire the metadata channel before
    /// this copy reads. Its reader may then get the only slot without ever
    /// being refused. Make it returnable for the next group's descriptions.
    private func openCopyReader(for session: LiveSession, pending: PendingTransferChannel?) async throws -> TransferChannel {
        let channel = try await openTransferSFTP(for: session, purpose: .transfer, copySource: true, pending: pending)
        // The metadata channel may also have retired while OPEN was in flight.
        // Only an actual refusal establishes a lasting one-slot limit.
        guard channel.loan == nil, session.foregroundLoan == nil, session.sftp[.foreground] == nil else { return channel }
        let loan = ForegroundLoan()
        session.foregroundLoan = loan
        channel.sftp.closeFuture.whenComplete { _ in Task { await self.endLoan(loan, in: session) } }
        measurements.foregroundLoans += 1
        return TransferChannel(sftp: channel.sftp, loan: loan)
    }

    private struct TransferChannel { let sftp: SFTPClient; let loan: ForegroundLoan? }

    private func trackTransfer(_ client: SFTPClient, on session: LiveSession, loan: ForegroundLoan? = nil) -> TransferChannel {
        session.transferChannels.add(client.closeFuture)
        var slot = loan
        // The directory channel can retire while this open is in flight. Just
        // as when a restored file goes first, keep that slot returnable.
        if slot == nil, folderKeys != nil, session.sftp[.foreground] == nil, session.foregroundLoan == nil {
            slot = ForegroundLoan()
            session.foregroundLoan = slot
        }
        if let slot {
            client.closeFuture.whenComplete { _ in Task { await self.endLoan(slot, in: session) } }
            measurements.foregroundLoans += 1
        }
        return TransferChannel(sftp: client, loan: slot)
    }

    /// Opens a dedicated channel. When the server refuses a transfer one, makes room on this connection rather
    /// than reconnecting, in this order: wait for a finished search's channels, or a retired browsing channel, to
    /// close, or for the server to free a slot one of this connection's channels has just given up; reclaim the
    /// optional walk channel (`reclaimWalk`); on a server allowing one channel, borrow browsing's (`lendForeground`).
    /// Each happens at most once. A transfer never shares a channel with browsing, so its cancellation and
    /// deadlines stay its own. Only an explicit channel-open refusal counts as a lack of room.
    private func openTransferSFTP(for session: LiveSession, purpose: DedicatedChannelPurpose, copySource: Bool = false,
                                  pending: PendingTransferChannel? = nil) async throws -> TransferChannel {
        var waited = false, reclaimed = false, settled = false
        if purpose == .transfer, folderKeys != nil {
            // A saved file may arrive first. Never race its own open or reuse
            // a channel from a connection that has since been replaced.
            expectsFolderFiles = false
            if let opening = takeFolderChannel(on: session) {
                let result = await opening.result
                if folderOpenTimedOut { throw RemoteFileError.timedOut }
                if case .success(let client) = result, client.isActive {
                    return trackTransfer(client, on: session)
                }
                try Task.checkCancellation()
                guard session.isOpen else { throw RemoteFileError.connectionEnded }
                if case .failure(let error) = result, Self.isChannelRefusal(error),
                   let lent = try await lendForeground(session, pending: pending) { return lent }
                // An idle channel may have expired during discovery. Give this
                // first real file its normal attempt on the live connection.
                measurements.sftpChannels += 1
            }
        }
        while true {
            // A missing metadata channel does not imply a free slot. A description
            // may already have its turn, or still be using a retired channel.
            // Check again after any refusal, before attempting another OPEN.
            // A resumed folder can also admit a file before its first listing.
            let reserving = (copySource || folderKeys != nil) && session.sftp[.foreground] == nil
            if purpose == .transfer, session.lendsForeground || reserving,
               let lent = try await lendForeground(session, reserving: reserving, pending: pending) { return lent }
            do {
                let client = session.client, expected = waited || reclaimed || settled || purpose == .search(expectsRoom: true)
                let sftp = try await retryingRefusal(session, expected: expected) { try await client.openSFTP(logger: Self.sftpLogger()) }
                if purpose == .transfer { return trackTransfer(sftp, on: session) }
                session.helperChannels.add(sftp.closeFuture)
                return TransferChannel(sftp: sftp, loan: nil)
            } catch {
                guard purpose == .transfer, Self.isChannelRefusal(error) else { throw error }
                try Task.checkCancellation()
                guard session.client.isConnected else { throw RemoteFileError.connectionEnded }
                if let observe = TransferChannelRefusal.observer { await observe(session.sharedChannels) }
                if !waited, session.helperChannels.count > 0 {
                    waited = true
                    await awaitHelperChannels(session)
                } else if !settled, session.sftp.isEmpty, session.openingSFTP.isEmpty,
                          session.mayStillHoldASlot(within: Self.slotReleaseAllowance, replacingShared: true) {
                    // Browsing's channel was retired and is still closing, or a channel of this connection's has just
                    // closed: the server counts it until its session process has exited. On a loaded host the close
                    // can arrive before this refusal is handled, so having closed already is no sign of room.
                    settled = true
                    // A retired description can still own the channel. In that
                    // case go straight back to the cancellable reservation
                    // above instead of timing a CLOSE that cannot start yet.
                    if !copySource || session.foregroundUsers == 0 {
                        _ = await session.sharedChannels.closed(within: dedicatedCloseGrace)
                    }
                } else if !reclaimed, await reclaimWalk(for: session) {
                    reclaimed = true
                } else if let lent = try await lendForeground(session, pending: pending) {
                    return lent
                } else {
                    throw error
                }
                try Task.checkCancellation()
                guard session.client.isConnected else { throw RemoteFileError.connectionEnded }
                measurements.sftpChannels += 1
            }
        }
    }

    /// Reclaim the optional walk channel only after a server refuses another channel. Servers with
    /// two session slots can then keep browsing and one isolated transfer. In-flight walk requests
    /// drain normally before their channel closes; subsequent walks share browsing for this session.
    /// Returns false, having done nothing, when there is no walk channel to reclaim.
    private func reclaimWalk(for session: LiveSession) async -> Bool {
        guard session.walkReclamation != nil || session.sftp[.walk] != nil || session.openingSFTP[.walk] != nil else { return false }
        session.walkUsesForeground = true
        let draining: Task<Void, Never>
        if let pending = session.walkReclamation {
            draining = pending
        } else {
            let shared = session.sftp.removeValue(forKey: .walk)
            let opening = session.openingSFTP.removeValue(forKey: .walk)
            draining = Task {
                if let shared { await self.drain(shared) }
                if let opening, let shared = try? await opening.value { await self.drain(shared) }
            }
            session.walkReclamation = draining
        }
        await draining.value
        session.walkReclamation = nil
        return true
    }

    /// Lets a shared channel's current work finish, closes it, and waits until it has closed.
    private func drain(_ shared: SharedSFTPChannel) async {
        shared.retired = true
        if shared.users > 0 { await withCheckedContinuation { shared.idleWaiters.append($0) } }
        await shared.close().value
        try? await shared.client.closeFuture.get()
    }

    /// A server that refuses a second channel while this connection holds only browsing's allows one. A transfer
    /// then borrows that slot: new foreground work waits outside its deadline (`enterForeground`), work under
    /// way finishes, browsing's channel closes, and the transfer opens its own. The slot comes back when the
    /// transfer's channel has closed, however that happens, and browsing then opens its channel again. Browsing
    /// waits for a single file; a folder save gives the slot back between files whenever browsing is waiting.
    /// Returns nil, having done nothing, if anything else holds a channel on this connection.
    private func lendForeground(_ session: LiveSession, reserving: Bool = false,
                                pending: PendingTransferChannel? = nil) async throws -> TransferChannel? {
        guard session.foregroundLoan == nil, session.transferChannels.count == 0, session.helperChannels.count == 0,
              session.sftp[.walk] == nil, session.openingSFTP[.walk] == nil, session.walkReclamation == nil,
              reserving || session.sftp[.foreground] != nil || session.openingSFTP[.foreground] != nil || session.foregroundUsers > 0 else { return nil }
        let loan = ForegroundLoan()
        session.foregroundLoan = loan
        do {
            if session.foregroundUsers > 0 {
                // A refusal can arrive after the last file left. There is
                // no OPEN to adopt now and no reason to block foreground work.
                guard pending?.waiters.isEmpty != true else { throw CancellationError() }
                pending?.queuedLoan = loan
                pending?.admission?.beginWaiting()
                await withCheckedContinuation { loan.drained = $0 }
                pending?.admission?.endWaiting()
                pending?.queuedLoan = nil
                try Task.checkCancellation()
            }
            if let shared = session.sftp.removeValue(forKey: .foreground) { await drain(shared) }
            if let opening = session.openingSFTP.removeValue(forKey: .foreground), let shared = try? await opening.value {
                await drain(shared)
            }
            try Task.checkCancellation()
            guard session.client.isConnected else { throw RemoteFileError.connectionEnded }
            // A reservation is the initial attempt, already counted by the batch.
            if !reserving { measurements.sftpChannels += 1 }
            let client = session.client
            // A description can retire its channel before a reservation or
            // while a normal loan is waiting for it. Either can still occupy
            // the slot until SSH CLOSE. Retry only refused channel opens.
            let sftp = try await retryingRefusal(session, expected: true, replacingShared: true) {
                try await client.openSFTP(logger: Self.sftpLogger())
            }
            // Only an actual refusal establishes that directory and file work
            // cannot run in parallel on the rest of this connection.
            if !reserving { session.lendsForeground = true }
            return trackTransfer(sftp, on: session, loan: loan)
        } catch {
            endLoan(loan, in: session)
            throw error
        }
    }

    private func endLoan(_ loan: ForegroundLoan, in session: LiveSession) {
        guard !loan.ended else { return }
        loan.ended = true
        loan.borrower = nil
        if session.foregroundLoan === loan { session.foregroundLoan = nil }
        // Browsing waiting for the slot is counted in at once, so a transfer borrowing it next waits for that work.
        let waiters = loan.waiters
        loan.waiters = [:]
        for (waiter, admitted) in waiters.values {
            if admitted { session.foregroundUsers += 1 }
            waiter.resume(returning: admitted)
        }
    }

    private func acquireSFTP(for session: LiveSession, role requestedRole: SFTPChannelRole = .foreground, madeRoom: Bool = false) async throws -> SharedSFTPChannel {
        // The private folder host has no interactive browser to protect. Keep its
        // listings and metadata on one slot so a one-channel server can lend that
        // slot to the batch and give queued directory work the next turn.
        let shareForeground = requestedRole == .walk && (session.walkUsesForeground || folderKeys != nil)
        let role = shareForeground ? .foreground : requestedRole
        if let shared = session.sftp[role] {
            if !shared.retired, !shared.closing.isSet, shared.client.isActive { shared.users += 1; return shared }
            retire(shared, from: session)
        }
        let opening: Task<SharedSFTPChannel, Error>
        if let pending = session.openingSFTP[role] {
            opening = pending
        } else {
            // A copy can keep its file channel between groups while a failed
            // description retires the other slot. Allow the usual bounded
            // replacement retry for that closing or recently closed channel.
            let client = session.client
            let replacingMetadata = session.sharedChannels.count > 0
                || session.sharedChannels.lastClosed.map { $0.duration(to: .now) < Self.slotReleaseAllowance } == true
            let expected = role == .foreground && session.helperChannels.count == 0
                && session.sftp[.walk] == nil && session.openingSFTP[.walk] == nil
                && (session.transferChannels.count == 0 || (folderKeys == nil && replacingMetadata))
            // The cold directory channel owns its slot once it can send INIT.
            // Overlap its VERSION wait with the independent file-channel open.
            // A warm walk still starts the same one-shot open in perform().
            let onInitializeSent: (@Sendable () -> Void)?
            if requestedRole == .walk, expectsFolderFiles {
                onInitializeSent = { [weak self] in
                    guard let self else { return }
                    Task { await self.startFolderChannel(on: session) }
                }
            } else {
                onInitializeSent = nil
            }
            // A failed probe can retire the first channel while a long walk
            // still holds it. Give required metadata the unused second slot.
            let spare = role == .foreground ? takeFolderChannel(on: session) : nil
            opening = Task {
                if let spare {
                    // No file has used this channel. Adopt it in place, but
                    // never wait indefinitely for a speculative VERSION.
                    let settled = LockedFlag()
                    settled.closeIfStalled(after: self.dedicatedCloseGrace) { session.control.close() }
                    let ready = try? await spare.value
                    settled.set()
                    if self.folderOpenTimedOut { throw RemoteFileError.timedOut }
                    guard session.isOpen else { throw RemoteFileError.connectionEnded }
                    if let ready, ready.isActive {
                        session.sharedChannels.add(ready.closeFuture)
                        return SharedSFTPChannel(client: ready, role: role)
                    }
                    self.measurements.sftpChannels += 1
                }
                let sftp = try await self.retryingRefusal(session, expected: expected, replacingShared: true,
                                                          occupiedBy: session.retiredDirectory) {
                    try await client.openSFTP(logger: Self.sftpLogger(), onInitializeSent: onInitializeSent)
                }
                session.sharedChannels.add(sftp.closeFuture)
                return SharedSFTPChannel(client: sftp, role: role)
            }
            session.openingSFTP[role] = opening
            measurements.sftpChannels += 1
        }
        let shared: SharedSFTPChannel
        do {
            shared = try await opening.value
        } catch {
            if session.openingSFTP[role] == opening { session.openingSFTP[role] = nil }
            if let held = error as? OccupiedMetadata {
                guard !madeRoom else { throw held.refusal }
                // Any one retired channel can make room. A release between
                // the refused OPEN and joining this queue already did so.
                // Stay inside each caller's sharedDeadline and retry once.
                if held.channels.allSatisfy(\.holdsSlot) {
                    let queue = session.metadataReplacements ?? PendingTransferChannel()
                    session.metadataReplacements = queue
                    let id = UUID(), waiter = queue.join(id)
                    defer { queue.waiters[id] = nil }
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { waiter.install($0) }
                    } onCancel: { waiter.resolve(.failure(CancellationError())) }
                }
                try Task.checkCancellation()
                guard session.isOpen else { throw RemoteFileError.connectionEnded }
                return try await acquireSFTP(for: session, role: role, madeRoom: true)
            }
            // A server allowing few channels may refuse a second one. A walk then shares the first.
            if role == .walk, Self.isChannelRefusal(error) {
                session.walkUsesForeground = true
                return try await acquireSFTP(for: session, role: .foreground, madeRoom: madeRoom)
            }
            // Browsing refused its own channel. On a server allowing one, a walk or a search helper may have taken
            // the slot first: wait for the helper's channels to close, or take the walk's back (it shares browsing's
            // from then on), and try once more.
            if role == .foreground, !madeRoom, Self.isChannelRefusal(error), session.client.isConnected {
                // Retirement can also race a grant already made to this
                // caller. A lender waiting on that grant must never block it.
                if folderKeys != nil, let loan = foregroundLoan(in: session), loan.drained == nil {
                    throw RetryFolderAdmission.loan
                }
                if let observe = BrowsingChannelRefusal.observer { await observe(session.helperChannels) }
                if session.helperChannels.count > 0 {
                    await awaitHelperChannels(session)
                    return try await acquireSFTP(for: session, role: .foreground, madeRoom: true)
                }
                if await reclaimWalk(for: session) { return try await acquireSFTP(for: session, role: .foreground, madeRoom: true) }
                // What held the slot can also have closed since the refusal, so that nothing above is left to wait for.
                if session.mayStillHoldASlot(within: Self.slotReleaseAllowance, replacingShared: false) {
                    return try await acquireSFTP(for: session, role: .foreground, madeRoom: true)
                }
            }
            throw error
        }
        if role == .walk, session.walkUsesForeground {
            retire(shared, from: session)
            return try await acquireSFTP(for: session, role: .foreground)
        }
        if session.openingSFTP[role] == opening { session.openingSFTP[role] = nil; session.sftp[role] = shared }
        // Another waiter may have failed on this channel and retired it while this one resumed.
        guard !shared.retired else { return try await acquireSFTP(for: session, role: role) }
        shared.users += 1
        return shared
    }

    private func release(_ shared: SharedSFTPChannel, from session: LiveSession, reusable: Bool, leaving: Bool = false) {
        shared.users -= 1
        if !reusable { retire(shared, from: session) } else if shared.retired, shared.users == 0 { shared.close() }
        if shared.users == 0 {
            if session.retiredDirectory === shared { session.retiredDirectory = nil }
            shared.replacements?.finish()
            if folderKeys == nil, shared.retired, shared.role == .foreground { releaseMetadataSlot(shared, in: session) }
            let waiters = shared.idleWaiters; shared.idleWaiters = []
            waiters.forEach { $0.resume() }
        }
        if leaving { leaveForeground(session) }
    }

    private func retire(_ shared: SharedSFTPChannel, from session: LiveSession) {
        shared.retired = true
        if session.sftp[shared.role] === shared {
            session.sftp[shared.role] = nil
            if folderKeys != nil, shared.role == .foreground, shared.users > 0 {
                session.retiredDirectory = shared
            } else if shared.role == .foreground, shared.holdsSlot {
                session.retiredForeground.append(shared)
                // A server or a deadline can close the channel before its
                // last operation returns to the actor.
                shared.client.closeFuture.whenComplete { [weak self, weak shared, weak session] _ in
                    guard let self, let shared, let session else { return }
                    Task { await self.releaseMetadataSlot(shared, in: session) }
                }
            }
        }
        if shared.users == 0 { shared.close() }
    }

    private func releaseMetadataSlot(_ shared: SharedSFTPChannel, in session: LiveSession) {
        guard let index = session.retiredForeground.firstIndex(where: { $0 === shared }) else { return }
        session.retiredForeground.remove(at: index)
        session.metadataReplacements?.finish()
        session.metadataReplacements = nil
    }

    private nonisolated static func sftpLogger() -> Logging.Logger {
        var logger = Logging.Logger(label: "RemoteFiles.SFTP")
        logger.logLevel = .error
        return logger
    }

    /// Call from the failing caller's task: cancellation is read from that task.
    nonisolated static func mapped(_ error: Error) -> Error {
        if Task.isCancelled { return CancellationError() }
        if let failure = transportFailure(error) { return failure }
        switch error {
        case let status as SFTPMessage.Status:
            switch status.errorCode {
            case .permissionDenied: return RemoteFileError.permissionDenied
            case .noSuchFile: return RemoteFileError.notFound
            case .unsupportedOperation: return RemoteFileError.operationFailed("This server doesn’t support that SFTP operation.")
            case .badMessage: return RemoteFileError.operationFailed("The server couldn’t understand the SFTP request.")
            case .eof: return RemoteFileError.operationFailed("The file or folder ended before the request was complete.")
            default: return RemoteFileError.operationFailed("The server couldn’t complete the file operation. Check the path and account permissions.")
            }
        case SFTPError.errorStatus(let status): return mapped(status)
        case SFTPError.directoryListingEntryLimitExceeded, SFTPError.directoryListingMetadataLimitExceeded:
            return RemoteFileError.listingTooLarge
        case SFTPError.fileHandleInvalid:
            return RemoteFileError.operationFailed("The server no longer has this file open. Reopen it and try again.")
        case SFTPError.unsupportedVersion:
            return RemoteFileError.operationFailed("The server doesn’t support the required SFTP version.")
        case is SFTPError:
            return RemoteFileError.operationFailed("The server sent an invalid SFTP response.")
        case SessionAuthenticationError.passwordUnavailable:
            return RemoteFileError.securityFailure("This server does not offer password or keyboard-interactive sign-in. Choose SSH Key or contact the server administrator.")
        case SessionAuthenticationError.interactiveUnavailable:
            return RemoteFileError.securityFailure("This server does not offer keyboard-interactive sign-in. Check the authentication method.")
        case is AuthenticationFailed, CitadelError.unauthorized, is SSHClientError:
            return RemoteFileError.authenticationFailed
        case CitadelError.unsupported, CitadelError.commandOutputTooLarge:
            return RemoteFileError.operationFailed("The server couldn’t complete this SSH request.")
        case let ssh as NIOSSHError:
            switch ssh.type {
            case .invalidExchangeHashSignature, .invalidHostKeyForKeyExchange, .invalidUserAuthSignature,
                 .invalidCertificate, .invalidOpenSSHPublicKey, .unknownPublicKey, .unknownSignature,
                 .weakSharedSecret, .keyExchangeNegotiationFailure, .unsupportedVersion:
                return RemoteFileError.securityFailure("The secure SSH connection could not be verified.")
            default:
                return RemoteFileError.securityFailure("The SSH connection ended due to a protocol error.")
            }
        case is CitadelError:
            return RemoteFileError.securityFailure("The SSH connection ended due to a protocol error.")
        case is IOError, is ChannelError:
            return RemoteFileError.operationFailed("A local network or system error stopped the request.")
        default: return error
        }
    }

    /// Only recognised connectivity errors may substitute cached bytes for a live check.
    /// In particular an SSH negotiation or authentication failure is never a network outage.
    nonisolated static func transportFailure(_ error: Error) -> RemoteFileError? {
        switch error {
        case let failure as RemoteFileError:
            switch failure {
            case .connectionEnded, .timedOut, .unavailable: return failure
            default: return nil
            }
        case is NIOConnectionError:
            return .unavailable("Couldn't connect to this server. Check its address and network. For local Wi-Fi, allow RemoteFiles in Settings → Privacy & Security → Local Network, then try again.")
        case ChannelError.connectTimeout, SFTPError.missingResponse: return .timedOut
        case ChannelError.connectPending: return .unavailable("An SSH connection is already starting. Try again in a moment.")
        case let io as IOError:
            switch io.errnoCode {
            case ETIMEDOUT: return .timedOut
            case ECONNRESET, EPIPE, ENOTCONN, ECONNABORTED, ENETRESET, ESHUTDOWN: return .connectionEnded
            case ECONNREFUSED: return .unavailable("The server refused the connection. Check that SSH is running on the selected port.")
            case ENETUNREACH, EHOSTUNREACH, ENETDOWN, EHOSTDOWN, EADDRNOTAVAIL:
                return .unavailable("The server is unreachable. Check the address, network and VPN connection.")
            default: return nil
            }
        case ChannelError.alreadyClosed, ChannelError.outputClosed, ChannelError.inputClosed, ChannelError.ioOnClosedChannel,
             ChannelError.eof, SFTPError.connectionClosed:
            return .connectionEnded
        case SFTPError.errorStatus(let status): return transportFailure(status)
        case let status as SFTPMessage.Status where status.errorCode == .noConnection || status.errorCode == .connectionLost:
            return .connectionEnded
        case let ssh as NIOSSHError where ssh.type == .tcpShutdown || ssh.type == .creatingChannelAfterClosure:
            return .connectionEnded
        case SSHClientError.channelCreationFailed, CitadelError.channelCreationFailed, CitadelError.channelFailure,
             _ where isChannelRefusal(error):
            return .unavailable("The server refused an SSH channel. Check that SFTP is enabled and try again when other transfers finish.")
        default: return nil
        }
    }

    public nonisolated static func isTransportFailure(_ error: Error) -> Bool {
        if let url = error as? URLError {
            return [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost,
                    .notConnectedToInternet, .timedOut].contains(url.code)
        }
        return endsConnection(error)
    }

    nonisolated static func endsConnection(_ error: Error) -> Bool {
        transportFailure(error) != nil
    }

    /// A refused or closed child channel does not invalidate its siblings. Retire a
    /// broken socket only if it is still the one this operation was using.
    private func retireBrokenSocket(_ error: Error, session: LiveSession) {
        guard active === session, Self.endsConnection(error) else { return }
        if error is IOError || (error as? NIOSSHError)?.type == .tcpShutdown || !session.client.isConnected {
            // A connection already being opened to replace it is what the next request needs.
            if pending == nil { closeTransport(reconnecting: session.profile) } else { active = nil; session.control.close() }
        }
    }

    /// Only the remote SFTP working directory defines home. Split on separator bytes
    /// so a combining mark next to a slash cannot hide a parent component.
    private nonisolated static func directoryPath(_ path: String, sftp: SFTPClient) async throws
        -> (requested: String, resolved: EventLoopFuture<String>) {
        let requested = try validated(path)
        guard requested.utf8.first == 0x7E else { return (requested, sftp.sendRealPath(atPath: requested)) }
        let names = RemotePath.components(of: requested)
        guard names.first == "~", !hasHomePathControl(requested), !RemotePath.hasDoubledSeparator(requested),
              !names.dropFirst().contains(where: RemotePath.isDotName) else { throw RemoteFileError.invalidPath }
        // Validate the result even for bare ~, while still sending OPENDIR "." in parallel.
        let home = sftp.sendRealPath(atPath: ".").flatMapThrowing { value in
            guard RemotePath.isAbsolute(value), !hasHomePathControl(value), !RemotePath.hasDoubledSeparator(value),
                  !RemotePath.components(of: value).contains(where: RemotePath.isDotName) else { throw RemoteFileError.invalidPath }
            return value
        }
        if names.count == 1 { return (".", home) }
        let expanded = RemotePath.appending(names.dropFirst().joined(separator: "/"), to: try await home.get())
        return (expanded, sftp.sendRealPath(atPath: expanded))
    }

    private nonisolated static func hasHomePathControl(_ path: String) -> Bool {
        // C1 controls are Unicode scalars, not individual UTF-8 continuation bytes.
        RemotePath.hasControlCharacter(path) || path.unicodeScalars.contains { (0x80...0x9F).contains($0.value) }
    }

    nonisolated static func validated(_ path: String) throws -> String {
        guard !path.contains("\0") else { throw RemoteFileError.invalidPath }
        return path.isEmpty ? "." : path
    }

    /// Absent or unrecognised type bits are distinct from a known special file. Browsing can show
    /// either as "other", but a transfer must not silently skip a directory whose mode is missing.
    fileprivate nonisolated static func entryKind(_ attributes: SFTPFileAttributes) -> RemoteEntry.Kind? {
        switch (attributes.permissions ?? 0) & 0o170000 {
        case 0o040000: return .directory
        case 0o100000: return .file
        case 0o120000: return .symlink
        // FIFO, character and block devices, socket, BSD whiteout.
        case 0o010000, 0o020000, 0o060000, 0o140000, 0o160000: return .other
        default: return nil
        }
    }

    nonisolated static func entry(name: String, path: String, attributes: SFTPFileAttributes) -> RemoteEntry {
        return RemoteEntry(name: name, path: path, kind: entryKind(attributes) ?? .other, size: attributes.size,
                           modifiedAt: attributes.accessModificationTime?.modificationTime, permissions: attributes.permissions)
    }

    /// Runs `operation` in its own task so a cancelled caller need not wait for a request the
    /// transport cannot interrupt. The deadline outlives the caller: it runs until the operation
    /// itself finishes, so an unanswered request still fires `onTimeout` and releases its channel.
    /// `onTimeout` runs before the caller sees the timeout, and once it has run the result is
    /// `timedOut` even if the work fails first because of what `onTimeout` closed.
    nonisolated static func detachedDeadline<T: Sendable>(seconds: UInt64, from start: ContinuousClock.Instant? = nil, extending progress: DeadlineExtension? = nil,
                                                          readBudget: ReadBudget? = nil, onTimeout: @escaping @Sendable () -> Void,
                                                          operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let outcome = FirstOutcome<T>()
        let finished = LockedFlag()
        let fired = LockedFlag()
        let work = Task { try await operation() }
        let timer = Task {
            let interval = Duration.seconds(Int64(seconds))
            let origin = start ?? .now
            var deadline = origin + interval
            repeat {
                try await Task.sleep(until: deadline, clock: .continuous)
                // Never add input time to the idle deadline of a later reply.
                let adjusted = origin + (readBudget?.inputTime ?? .zero)
                deadline = max(adjusted, progress?.latest ?? origin) + interval
            } while deadline > .now
            guard !finished.isSet else { return }
            fired.set()
            onTimeout(); work.cancel()
            outcome.resolve(.failure(RemoteFileError.timedOut))
        }
        Task {
            let result = await work.result
            finished.set(); timer.cancel()
            outcome.resolve(fired.isSet ? .failure(RemoteFileError.timedOut) : result)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { outcome.install($0) }
        } onCancel: {
            work.cancel()
            outcome.resolve(.failure(CancellationError()))
        }
    }

    nonisolated static func deadline<T: Sendable>(seconds: UInt64, inputTime: @escaping @Sendable () -> Duration = { .zero },
                                                         close: @escaping @Sendable () -> Void,
                                                         operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let deadline = LockedFlag()
        return try await withTaskCancellationHandler {
            do {
                return try await withThrowingTaskGroup(of: T.self) { group in
                    group.addTask { try await operation() }
                    group.addTask {
                        let limit = ContinuousClock.now + .seconds(Int64(seconds))
                        var next = limit
                        repeat {
                            try await Task.sleep(until: next, clock: .continuous)
                            next = limit + inputTime()
                        } while next > .now
                        deadline.set()
                        close()
                        throw RemoteFileError.timedOut
                    }
                    defer { group.cancelAll() }
                    return try await group.next()!
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if deadline.isSet { throw RemoteFileError.timedOut }
                throw error
            }
        } onCancel: { close() }
    }
}

// MARK: - Uploads and copies between servers

extension SFTPRemoteFileService: OverlappedRemoteFileUploading, ManagedUploadCleaning {
    nonisolated var supportsMultipleTransferHosts: Bool { false }
    /// File bytes in one WRITE. Every server takes a request this size: the protocol asks for 34,000-byte packets.
    static let uploadChunkBytes = 32 * 1024
    /// Writes an upload starts with (1 MiB in flight), and the most it grows to on a fast, distant connection
    /// (4 MiB). It starts higher than a download's read window: a transfer's connection carries no browsing
    /// that would wait behind it, and a file of a few mebibytes is then sent in a round trip or two fewer.
    static let uploadWriteWindow = 32
    static let uploadWriteWindowLimit = 128

    /// Writes `source` into `request.directory` under a hidden partial name, then gives it its real name.
    ///
    /// Nothing is written outside that folder: the partial and final names are single names inside it, and
    /// the folder must resolve to exactly its chosen path both before the file is opened and before it is
    /// named. As for downloads, SFTP v3 has no openat, so this catches a folder durably replaced by a link
    /// and not one swapped for an instant.
    ///
    /// A partial copy left by an interrupted attempt is continued only if it is a regular file this
    /// transfer made, the source still has the version it was written from, and its final bytes equal the
    /// source's at the same offsets. A failed or cancelled attempt leaves its partial copy for the caller
    /// to continue or remove with `removePartialUpload`.
    public func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                           started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await uploadFile(profile: profile, request: request, source: source, batch: nil, started: started, progress: progress)
    }
    /// As `uploadFile`, over the batch's SFTP channel: a queue of files then opens and closes one channel,
    /// which is four of each file's round trips. Every other request is the same, in the same order.
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource, batch: SnapshotTransferBatch?,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        try await uploadFile(profile: profile, request: request, source: source, batch: batch,
                             folderUpload: nil, started: started, progress: progress)
    }

    /// A folder job journals the exact set of files that might have received their
    /// final names. The normal queue has its own checkpoints and conflict policy.
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource, batch: SnapshotTransferBatch?,
                    folderUpload: FolderUploadPublication?,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        guard UploadRequest.isValidName(request.name), UploadRequest.isPartialName(request.partialName) else { throw RemoteUploadError.invalidName }
        if folderUpload != nil {
            guard request.conflict == .fail, request.resumeVersion == nil else { throw FolderTransferFailure.invalid }
        }
        let directory = try Self.validated(request.directory)
        guard RemotePath.isAbsolute(directory) else { throw RemoteUploadError.destinationMoved }
        // A copy within one server reads over the channel it writes on. A server that allows one channel has
        // no second to give, and none is needed.
        let within = (source as? RemoteFileTransferSource).flatMap { $0.sameConnection && $0.profile == profile ? $0 : nil }
        let session: LiveSession, version: TransferSourceVersion
        if let within {
            session = try await self.session(for: profile)
            do { version = try await describeSource(session: session, path: within.path, canonicalRoot: within.canonicalRoot) }
            catch { throw Self.sourceFailure(error) }
        } else {
            version = try await source.describe()
            session = try await self.session(for: profile)
        }
        guard version.size <= request.limit, version.size < UInt64(Int.max) else { throw RemoteUploadError.tooLarge(request.limit) }
        if let allowance = request.overlapLimit, version.size > allowance { throw TransferNeedsOwnSlot(size: version.size) }
        if let original = request.retryingCopy, original.version != version { throw RemoteUploadError.sourceChanged }
        let sharingHandles = folderUpload == nil && (within != nil || request.confirmedPartialBytes == 0)
            && request.overlapLimit != nil && batch?.overlappingTransfers == true
            && request.resumeVersion == nil && request.conflict == .fail
        let usesServerCopyData = usesServerCopyData && !session.serverCopyDataUnavailable
        let reportInterval = progressInterval, atomicReplace = replacesWithPosixRename, hardLinks = publishesWithHardLinks
        let windowFloor = transferWindowFloor, windowLimit = transferWindowLimit
        let copyDataRejected = LockedFlag()
        typealias UploadResult = (entry: RemoteEntry, sent: UInt64, linked: Bool, serverCopy: Bool)
        let publishedResult = LockedBox<UploadResult>()
        let transfer: @Sendable (SFTPClient, TransferActivity, CheckedFile?) async throws -> UploadResult = { sftp, activity, reader in
            let readSource: @Sendable (UInt64, Int) async throws -> Data = { offset, count in
                guard let within else { return try await source.read(at: offset, count: count) }
                do { return try await Self.readRange(of: within.path, root: within.canonicalRoot, offset: offset, count: count, sftp: sftp) }
                catch { throw Self.sourceFailure(error) }
            }
            let streamSource: @Sendable (UInt64, CheckedFile?, @escaping @Sendable (Data) async throws -> Void) async throws -> Void = { offset, reader, sink in
                guard let within else {
                    guard let remote = source as? RemoteFileTransferSource, remote.batch?.overlappingTransfers == true else {
                        return try await source.send(from: offset, expecting: version, to: sink)
                    }
                    // The writer has no bytes in flight before its source is
                    // admitted. Only an explicit reader queue pauses its clock.
                    return try await TransferQueueing.$observer.withValue(activity.queueObserver) {
                        try await remote.send(from: offset, expecting: version, to: sink)
                    }
                }
                // What `sink` throws is the write's own failure, and passes through as it is.
                let failure = ConsumerFailure()
                do {
                    // A refused first COPY-DATA leaves the reader at our disposal.
                    // Recheck the same handle before streaming instead of racing
                    // other members for a newly freed handle.
                    var checked = reader
                    if let reader, copyDataRejected.isSet {
                        checked = try await Self.checkOpenFile(reader.file, path: within.path, root: within.canonicalRoot, sftp: sftp)
                    }
                    _ = try await Self.streamOpen(within.path, root: within.canonicalRoot, offset: offset, version: version,
                                                  windowFloor: windowFloor, windowLimit: windowLimit, sftp: sftp, activity: activity,
                                                  reader: checked) { chunk in
                        do { try await sink(chunk) } catch { failure.record(error); throw error }
                    }
                } catch { throw failure.error ?? Self.sourceFailure(error) }
            }
            let partialPath = RemotePath.appending(request.partialName, to: directory)
            let finalPath = RemotePath.appending(request.name, to: directory)
            // One round trip: where the folder is, what it is, what is under the partial name, and whether the
            // name is taken. Each answer is judged in the order that makes it safe, the folder first.
            let resolved = sftp.sendRealPath(atPath: directory)
            let described = sftp.sendAttributes(at: directory)
            let partialName = PendingOccupant(of: partialPath, sftp: sftp)
            let finalName = PendingOccupant(of: finalPath, sftp: sftp)
            do {
                guard try await resolved.get().utf8.elementsEqual(directory.utf8) else { throw RemoteUploadError.destinationMoved }
                guard Self.entry(name: "", path: directory, attributes: try await described.get()).kind == .directory else {
                    throw RemoteUploadError.destinationMoved
                }
                if let folderUpload {
                    // Never infer absence from a failed probe. LSTAT also sees
                    // dangling symlinks. A staged page is not evidence of ownership.
                    try await Self.requireAbsent(finalName.described, name: request.name)
                    try await Self.requireAbsent(partialName.described, name: request.partialName)
                    if folderUpload.attempt.requiresExclusivePublication &&
                        (!hardLinks || !sftp.supportsExtension("hardlink@openssh.com", version: "1")) {
                        throw FolderTransferFailure.exclusivePublication
                    }
                }
            } catch {
                folderUpload?.attempt.preflightFailed(Self.mapped(error))
                throw error
            }
            let partial: SFTPFileAttributes?
            let partialIsLink: Bool
            let occupied: Bool
            if folderUpload != nil {
                partial = nil
                partialIsLink = false
                occupied = false
            } else {
                let candidate = try await partialName.partialFile()
                partial = candidate.file
                partialIsLink = candidate.isLink
                occupied = try await finalName.kind() != nil
            }
            // Known before a byte is sent, so a large file isn't sent only to be refused its name.
            if request.conflict == .fail, occupied { throw RemoteUploadError.destinationExists(request.name) }
            try Task.checkCancellation()

            // Neither a fresh transfer nor a refused OPEN owns an existing name.
            if folderUpload == nil, sharingHandles || request.retryingCopy != nil, partial != nil || partialIsLink { throw RemoteUploadError.refused }
            // On separate hosts a source OPEN refusal must not strand an empty
            // destination where REMOVE is denied. Finish the checked read first.
            // The group already budgets all these bytes, including short reads.
            let prepared: Data?
            if within == nil, source is RemoteFileTransferSource, version.size > 0, sharingHandles || request.retryingCopy != nil {
                guard version.size <= TransferManager.smallFileBytes else { throw RemoteUploadError.sourceChanged }
                let bytes = OSAllocatedUnfairLock(initialState: Data())
                try await CopyHandleAdmission.$preparing.withValue(sharingHandles ? request.name : nil) {
                    try await streamSource(0, nil) { chunk in
                        try Task.checkCancellation()
                        try bytes.withLock { data in
                            guard chunk.count <= Int(version.size) - data.count else { throw RemoteUploadError.sourceChanged }
                            if data.isEmpty { data = chunk } else { data.append(chunk) }
                        }
                        activity.receivedBytes(chunk.count)
                    }
                }
                let data = bytes.withLock { $0 }
                guard data.count == Int(version.size) else { throw RemoteUploadError.sourceChanged }
                prepared = data
            } else { prepared = nil }
            if let digest = request.retryingCopy?.stagedDigest {
                guard let prepared, SHA256.hash(data: prepared) == digest else { throw RemoteUploadError.sourceChanged }
            }
            let sendSource: @Sendable (UInt64, CheckedFile?, @escaping @Sendable (Data) async throws -> Void) async throws -> Void = { offset, reader, sink in
                if let prepared { return try await sink(prepared) }
                try await streamSource(offset, reader, sink)
            }
            var start: UInt64 = 0
            var opened: SFTPFile?
            if let resume = request.resumeVersion, resume == version, version.allowsResume, let partial,
               let length = partial.size, length > 0, length <= version.size, length >= (request.confirmedPartialBytes ?? 0) {
                let candidate = try await sftp.openFile(filePath: partialPath, flags: [.read, .write])
                do {
                    // OPEN follows links. Recheck the name without following it before
                    // writing. SFTP v3 cannot detect a swap reversed in the meantime.
                    let current = PendingOccupant(of: partialPath, sftp: sftp)
                    let matches = try await Self.partialMatches(candidate, length: length, readSource: readSource, activity: activity)
                    if try await current.partialFile().file?.size == length, matches {
                        opened = candidate; start = length
                    } else { try await candidate.close() }
                } catch {
                    try? await candidate.close()
                    throw error
                }
            }
            let file: SFTPFile
            if let opened { file = opened } else {
                try Task.checkCancellation()
                if partial != nil || partialIsLink {
                    // A managed retry can restart only its own unchanged empty file.
                    // An unverified nonempty occupant must survive even a later Retry.
                    if let confirmed = request.confirmedPartialBytes {
                        guard confirmed == 0, request.resumeVersion == version, partial?.size == 0 else {
                            throw RemoteUploadError.refused
                        }
                    }
                    try await Self.removeIgnoringMissing(partialPath, sftp: sftp)
                }
                // Staging may have waited for another host since preflight. Exclusive
                // creation protects the leaf, but still follows a redirected parent.
                if prepared != nil {
                    guard try await sftp.getRealPath(atPath: directory).utf8.elementsEqual(directory.utf8) else {
                        throw RemoteUploadError.destinationMoved
                    }
                }
                // Exclusive, so the server makes a new file and never follows a name planted since.
                try Task.checkCancellation()
                if let folderUpload {
                    try await folderUpload.attempt.beforeCreation()
                    folderUpload.attempt.requestingCreation()
                }
                do { file = try await sftp.openFile(filePath: partialPath, flags: [.write, .create, .forceCreate]) }
                catch {
                    try await folderUpload?.attempt.creationFailed(error)
                    if let status = error as? SFTPMessage.Status, status.errorCode == .failure {
                        guard sharingHandles else { throw RemoteUploadError.refused }
                        await CopyHandleAdmission.observer?(request.name, .destinationRefused)
                        throw CopyOpenRefused(version: version, failure: RemoteUploadError.refused, prepared: prepared)
                    }
                    throw error
                }
            }
            var unfinishedWriter: PipelinedWriter?
            var submitted = start
            do {
                if let handle = request.managedHandle { try await handle.notifyStart(version, offset: start, to: started) }
                else { await started(version, start) }
                if sharingHandles, source is LocalFileTransferSource {
                    await CopyHandleAdmission.observer?(request.name, .destinationOpened)
                }
                try Task.checkCancellation()
                await progress(.init(receivedBytes: start, totalBytes: version.size))
                var serverCopy = false
                if let within, usesServerCopyData, start < version.size, sftp.supportsExtension("copy-data", version: "1") {
                    serverCopy = try await Self.copyOnServer(within, to: file, from: start, version: version, sftp: sftp,
                                                             activity: activity, interval: reportInterval, reader: reader,
                                                             submitted: &submitted, progress: progress)
                    if !serverCopy { copyDataRejected.set() }
                }
                if !serverCopy, start < version.size {
                    // Same-channel streaming bypasses RemoteFileTransferSource.send.
                    await within?.reportRoute?(.relayedThroughDevice)
                    let writer = PipelinedWriter(file: file, offset: start, total: version.size, activity: activity,
                                                 reportInterval: reportInterval, progress: progress)
                    defer { submitted = writer.offset }
                    if folderUpload != nil { unfinishedWriter = writer }
                    do {
                        try await writer.send(attempt: folderUpload?.attempt) { try await sendSource(start, reader, $0) }
                    } catch RemoteFileError.tooLarge {
                        throw RemoteUploadError.sourceChanged // The source grew.
                    }
                    unfinishedWriter = nil
                    guard writer.offset == version.size else { throw RemoteUploadError.sourceChanged }
                }
                try Task.checkCancellation()
                if folderUpload != nil { try UploadPublicationGate.willCheckNames?() }
                let timed = Self.uploadTimes(for: version.modifiedAt).map { file.sendSetAttributes(to: $0) }
                let handleCheck = folderUpload == nil ? nil : file.sendReadAttributes()
                let closed = file.sendClose()
                let partCheck = folderUpload == nil ? nil : sftp.sendLinkAttributes(at: partialPath)
                // Asked with the close, once every byte is there, and judged before the file takes its name: the
                // folder is still where it was. Asked as the bytes began, it would say only where it was then.
                let recheck = sftp.sendRealPath(atPath: directory)
                // Replacing needs to know what is there; asked with the close, it costs no round trip of its own.
                let nameTaken = request.conflict == .replace ? PendingOccupant(of: finalPath, sftp: sftp) : nil
                let finalCheck = folderUpload == nil ? nil : sftp.sendLinkAttributes(at: finalPath)
                // Record a definite CLOSE refusal even if the earlier, best-effort FSETSTAT is silent.
                do { try await closed.get() }
                catch {
                    try await folderUpload?.attempt.dataFailed(error)
                    throw error
                }
                _ = try? await timed?.get() // Best effort: some servers refuse to set times.
                guard try await recheck.get().utf8.elementsEqual(directory.utf8) else { throw RemoteUploadError.destinationMoved }
                try Task.checkCancellation()
                let verified: FolderUploadPublication?
                if let folderUpload {
                    guard let handleCheck, let partCheck, let finalCheck else { throw FolderTransferFailure.invalid }
                    verified = try await folderUpload.checked(handle: handleCheck.get(), named: partCheck.get(), size: version.size)
                    // Before the final intent, so that a name already taken is never eligible for review.
                    try await Self.requireAbsent(finalCheck, name: request.name)
                } else { verified = nil }
                let published = try await Self.publish(partialPath, in: directory, request: request, atomicReplace: atomicReplace,
                                                       hardLinks: hardLinks, asked: nameTaken, sftp: sftp, gate: batch?.publication,
                                                       activity: activity, folderUpload: verified)
                let entry = RemoteEntry(name: published.name, path: RemotePath.appending(published.name, to: directory), kind: .file,
                                        size: version.size, modifiedAt: version.modifiedAt)
                let outcome = (entry, serverCopy ? 0 : version.size - start, published.linked, serverCopy)
                publishedResult.set(outcome)
                await progress(.init(receivedBytes: version.size, totalBytes: version.size, isComplete: true))
                return outcome
            } catch {
                var receiptError: Error?
                if let handle = request.managedHandle {
                    await handle.closeAfterFailure(file, version: version, start: start, submitted: submitted)
                } else {
                    do { try await file.close() }
                    catch {
                        do { try await folderUpload?.attempt.dataFailed(error) }
                        catch { receiptError = error }
                    }
                }
                // Even a failed receipt save must join outstanding WRITEs before returning.
                await unfinishedWriter?.drainAfterFailure()
                if let save = folderUpload?.attempt.endWriteObservations() { try await save.value }
                if let receiptError { throw receiptError }
                if let status = error as? SFTPMessage.Status, status.errorCode == .failure { throw RemoteUploadError.refused }
                throw error
            }
        }
        let operation: @Sendable (SFTPClient, TransferActivity) async throws -> UploadResult = { sftp, activity in
            guard folderUpload == nil, let within, version.size > 0, sharingHandles || request.retryingCopy != nil else {
                return try await transfer(sftp, activity, nil)
            }
            // Two readers can fill the handle table before either writer is admitted.
            // Open them before destination preflight. Both can then leave without
            // creating a partial, even on a server that refuses REMOVE.
            let reader: CheckedFile
            do {
                reader = try await Self.openCanonicalFile(within.path, root: within.canonicalRoot, sftp: sftp,
                                                          retryOnRefusal: sharingHandles ? version : nil)
            } catch { throw Self.sourceFailure(error) }
            do {
                guard Self.transferVersion(reader.attributes) == version else { throw RemoteUploadError.sourceChanged }
                if sharingHandles { await CopyHandleAdmission.observer?(request.name, .sourceOpened) }
                try Task.checkCancellation()
                return try await transfer(sftp, activity, reader)
            } catch let refusal as CopyOpenRefused {
                // Give the peer its slot back before asking for a single solo turn.
                try await reader.file.close()
                try Task.checkCancellation()
                throw refusal
            } catch {
                try? await reader.file.close()
                throw error
            }
        }
        let result: UploadResult
        do {
            if let batch {
                result = try await performOnBatchChannel(session: session, batch: batch, copySource: within != nil,
                                                         settleReplies: true, operation: operation)
            } else {
                result = try await performOnDedicatedChannel(session: session, budget: .idle(managedTransferIdle), operation: operation)
            }
        } catch is CancellationError {
            // Once the server has already published the file under its final name, preserve that
            // result across TransferIdleDeadline's trailing cancellation check so Pause cannot
            // leave a stale paused row that would collide on Resume.
            guard let published = publishedResult.value else { throw CancellationError() }
            result = published
        } catch RemoteFileError.timedOut {
            // The deadline retired its channel. If the delay was only in the
            // completion callback, all publication and cleanup replies arrived.
            guard let published = publishedResult.value else { throw RemoteFileError.timedOut }
            result = published
        }
        if copyDataRejected.isSet { session.serverCopyDataUnavailable = true }
        measurements.fileOperations += 1; measurements.bytesSent += Int(clamping: result.sent)
        if result.serverCopy { measurements.serverSideCopies += 1 }
        else if within != nil { measurements.bytesReceived += Int(clamping: result.sent) }
        if result.linked { measurements.linkedPublishes += 1 }
        return result.entry
    }

    /// SFTP v3 timestamps are unsigned 32-bit Unix seconds. Omit only the
    /// best-effort FSETSTAT when the source date cannot be sent. Its actual
    /// value still identifies the source for validation and resume.
    nonisolated static func uploadTimes(for modified: Date?) -> SFTPFileAttributes? {
        guard let modified, UInt32(exactly: modified.timeIntervalSince1970.rounded(.down)) != nil else { return nil }
        return SFTPFileAttributes(accessModificationTime: .init(accessTime: modified, modificationTime: modified))
    }

    /// Returns false only when the server refuses the very first request as unsupported or denied
    /// (for example OpenSSH `sftp-server -P copy-data`, which still advertises `copy-data` in VERSION).
    private nonisolated static func copyOnServer(_ source: RemoteFileTransferSource, to destination: SFTPFile,
                                                 from start: UInt64, version: TransferSourceVersion, sftp: SFTPClient,
                                                 activity: TransferActivity, interval: Duration, reader: CheckedFile?,
                                                 submitted: inout UInt64, progress: @escaping DownloadProgressHandler) async throws -> Bool {
        let file: SFTPFile, attributes: SFTPFileAttributes
        if let reader { (file, attributes) = reader } else {
            do { (file, attributes) = try await openCanonicalFile(source.path, root: source.canonicalRoot, sftp: sftp) }
            catch { throw sourceFailure(error) }
        }
        do {
            guard transferVersion(attributes) == version else { throw RemoteUploadError.sourceChanged }
            var offset = start
            var lastReport: ContinuousClock.Instant?
            while offset < version.size {
                try Task.checkCancellation()
                let length = min(version.size - offset, 8 * 1024 * 1024)
                do {
                    submitted = offset + length
                    try await sftp.copyData(from: file, readOffset: offset, length: length, to: destination, writeOffset: offset)
                } catch let status as SFTPMessage.Status where offset == start && (
                    status.errorCode == .unsupportedOperation || status.errorCode == .permissionDenied || status.errorCode == .badMessage
                ) {
                    submitted = start
                    if reader == nil { try? await file.close() }
                    return false
                } catch let status as SFTPMessage.Status where status.errorCode == .eof {
                    // OpenSSH answers OK on a short read / EOF rather than SSH_FX_EOF, so the final
                    // destination and source FSTAT check below enforces exactness on OpenSSH; this
                    // branch handles servers that return SSH_FX_EOF directly.
                    throw RemoteUploadError.sourceChanged
                }
                // An advertised extension may still be refused on the first request.
                if offset == start { await source.reportRoute?(.directOnServer) }
                offset += length
                activity.receivedBytes(Int(length))
                let now = ContinuousClock.now
                if offset == version.size || lastReport.map({ $0.duration(to: now) >= interval }) ?? true {
                    lastReport = now
                    await progress(.init(receivedBytes: offset, totalBytes: version.size))
                }
            }
            let written = destination.sendReadAttributes()
            let after = file.sendReadAttributes()
            guard try await written.get().size == version.size,
                  transferVersion(try await after.get()) == version else { throw RemoteUploadError.sourceChanged }
            try? await file.close()
            return true
        } catch {
            try? await file.close()
            throw error
        }
    }

    /// Whether the last bytes of a partial copy are the source's bytes at the same offsets.
    private nonisolated static func partialMatches(_ file: SFTPFile, length: UInt64,
                                                   readSource: @Sendable (UInt64, Int) async throws -> Data,
                                                   activity: TransferActivity) async throws -> Bool {
        let overlap = Int(min(length, UInt64(resumeOverlapBytes)))
        let offset = length - UInt64(overlap)
        var remote = Data()
        while remote.count < overlap {
            let bytes = try await file.read(from: offset + UInt64(remote.count), length: UInt32(overlap - remote.count))
            guard bytes.readableBytes > 0, bytes.readableBytes <= overlap - remote.count else { return false }
            activity.receivedBytes(bytes.readableBytes)
            remote.append(contentsOf: bytes.readableBytesView)
        }
        return try await readSource(offset, overlap) == remote
    }

    nonisolated static func removeIgnoringMissing(_ path: String, sftp: SFTPClient) async throws {
        do { try await sftp.remove(at: path) }
        catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile {}
    }

    /// What is under a name, or nil if it is free. A link that leads nowhere still takes the name.
    nonisolated static func occupant(of path: String, sftp: SFTPClient) async throws -> RemoteEntry.Kind? {
        try await PendingOccupant(of: path, sftp: sftp).kind()
    }

    /// The question of what is under a name, already sent, so that its answer can come with others.
    /// LSTAT describes the name itself. Even a dangling link or a link whose target isn't UTF-8
    /// takes a name, and neither can be continued as a partial file.
    struct PendingOccupant {
        fileprivate let described: EventLoopFuture<SFTPFileAttributes>
        init(of path: String, sftp: SFTPClient) {
            described = sftp.sendLinkAttributes(at: path)
        }
        private func attributes() async throws -> SFTPFileAttributes? {
            do { return try await described.get() }
            catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile { return nil }
        }
        func kind() async throws -> RemoteEntry.Kind? {
            guard let value = try await attributes() else { return nil }
            return SFTPRemoteFileService.entryKind(value) ?? .other
        }
        /// A planted link can be removed by name but never supplies resume attributes.
        /// Leave an unidentified partial untouched, including on the check after OPEN.
        func partialFile() async throws -> (file: SFTPFileAttributes?, isLink: Bool) {
            guard let value = try await attributes() else { return (nil, false) }
            switch SFTPRemoteFileService.entryKind(value) {
            case .file: return (value, false)
            case .symlink: return (nil, true)
            default: throw RemoteUploadError.refused
            }
        }
    }

    private nonisolated static func requireAbsent(_ attributes: EventLoopFuture<SFTPFileAttributes>, name: String) async throws {
        do { _ = try await attributes.get() }
        catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile { return }
        throw RemoteUploadError.destinationExists(name)
    }

    /// Gives a file a name only if nothing has it. `hardlink@openssh.com` does that in one step: the link is
    /// refused if the name exists, whatever the server's RENAME does, and the old name is then removed.
    ///
    /// Without it, or on a file system without hard links, the name is looked at and the file renamed, which is not
    /// one step on any server: OpenSSH's RENAME can check and then rename over (sftp-server.c, `process_rename`),
    /// and others replace outright. A file created under the name in that instant is replaced. SFTP v3 offers
    /// nothing better, so this is a stated limit (docs/SECURITY.md, docs/TRANSFERS.md).
    struct NoReplaceMove {
        let sftp: SFTPClient
        var usesHardLinks: Bool
        var gate: UploadPublicationGate? = nil
        var activity: TransferActivity = .ignored
        var folderUpload: FolderUploadPublication?
        private(set) var linked = false

        /// False if the name is taken, and `source` is then untouched.
        mutating func move(_ source: String, to destination: String) async throws -> Bool {
            guard usesHardLinks else { return try await rename(source, to: destination) }
            let link: @Sendable (_ waited: Bool) async throws -> Void = { [sftp, folderUpload] waited in
                if let folderUpload {
                    try await folderUpload.perform(recheck: {
                        // The folder and both names were checked with CLOSE. Ask
                        // again only if a peer has held this file up since.
                        if waited { try await Self.recheckPart(source, destination, on: sftp, upload: folderUpload) }
                    }) {
                        UploadPublicationGate.willLink?()
                        try await sftp.hardLink(at: source, to: destination)
                    }
                } else {
                    try await sftp.hardLink(at: source, to: destination)
                }
            }
            do {
                if let gate {
                    try await gate.perform(exclusive: false, activity: activity) { [sftp, folderUpload] waited in
                        if waited && folderUpload == nil {
                            try await Self.recheckFolder(of: destination, sftp: sftp)
                        }
                        try await link(waited)
                    }
                } else {
                    try await link(false)
                }
            }
            catch let status as SFTPMessage.Status {
                if let folderUpload {
                    guard folderUpload.attempt.receivedRefusal, status.errorCode != .badMessage else { throw status }
                    if folderUpload.attempt.requiresExclusivePublication {
                        try await SFTPRemoteFileService.requireAbsent(sftp.sendLinkAttributes(at: destination),
                                                                    name: RemotePath.name(of: destination))
                        throw FolderTransferFailure.exclusivePublication
                    }
                    // The exclusive fallback will check both names without
                    // following a symlink, after any peer has left the gate.
                } else if try await SFTPRemoteFileService.occupant(of: destination, sftp: sftp) != nil { return false }
                // The name is free and the link was still refused: no hard links here.
                usesHardLinks = false
                return try await rename(source, to: destination)
            }
            // Never roll back the final name by path. It may already belong to someone else.
            if let folderUpload {
                // The link succeeded, but either name may have changed while
                // its reply was in flight. Keep this outside the refusal path:
                // failure here leaves a publication with unresolved cleanup.
                try Task.checkCancellation()
                let folder = RemotePath.parent(of: destination)
                let canonical = sftp.sendRealPath(atPath: folder)
                let part = sftp.sendLinkAttributes(at: source)
                let final = sftp.sendLinkAttributes(at: destination)
                guard try await canonical.get().utf8.elementsEqual(folder.utf8) else { throw RemoteUploadError.destinationMoved }
                try folderUpload.check(try await part.get())
                try folderUpload.check(try await final.get())
                // SFTP v3 cannot condition REMOVE on the observed file identity.
                try Task.checkCancellation()
                try await sftp.remove(at: source)
            } else {
                try? await sftp.remove(at: source)
            }
            linked = true
            return true
        }

        private static func recheckFolder(of destination: String, sftp: SFTPClient) async throws {
            let folder = RemotePath.parent(of: destination)
            guard try await sftp.getRealPath(atPath: folder).utf8.elementsEqual(folder.utf8) else {
                throw RemoteUploadError.destinationMoved
            }
            try Task.checkCancellation()
        }

        /// These requests share a round trip. Judge the canonical parent
        /// first. Missing READLINK permission must never conceal a dangling
        /// symlink behind an apparently absent destination.
        private static func recheckPart(_ source: String, _ destination: String, on sftp: SFTPClient,
                                        upload: FolderUploadPublication) async throws {
            try UploadPublicationGate.willCheckNames?()
            let folder = RemotePath.parent(of: destination)
            let expected = sftp.sendRealPath(atPath: folder)
            let part = sftp.sendLinkAttributes(at: source)
            let taken = sftp.sendLinkAttributes(at: destination)
            guard try await expected.get().utf8.elementsEqual(folder.utf8) else { throw RemoteUploadError.destinationMoved }
            try upload.check(try await part.get())
            try await SFTPRemoteFileService.requireAbsent(taken, name: RemotePath.name(of: destination))
            try Task.checkCancellation()
        }

        /// Looks, then renames. Enough where only this transfer's own names can be in the way.
        func rename(_ source: String, to destination: String) async throws -> Bool {
            if folderUpload?.attempt.requiresExclusivePublication == true {
                throw FolderTransferFailure.exclusivePublication
            }
            if let gate {
                // A server's path aliases need not be the client's. Keep the final look and
                // rename exclusive even against a peer whose hard link would succeed.
                return try await gate.perform(exclusive: true, activity: activity) { [sftp, folderUpload] _ in
                    if folderUpload == nil { try await Self.recheckFolder(of: destination, sftp: sftp) }
                    return try await Self.renameIfFree(source, to: destination, sftp: sftp, cancellable: true,
                                                       folderUpload: folderUpload)
                }
            }
            // A serial Replace may be putting the original back after cancellation.
            return try await Self.renameIfFree(source, to: destination, sftp: sftp, cancellable: false,
                                               folderUpload: folderUpload)
        }

        private static func renameIfFree(_ source: String, to destination: String, sftp: SFTPClient, cancellable: Bool,
                                         folderUpload: FolderUploadPublication?) async throws -> Bool {
            if let folderUpload {
                try await folderUpload.perform(recheck: {
                    try await recheckPart(source, destination, on: sftp, upload: folderUpload)
                }) {
                    if cancellable { UploadPublicationGate.willRename?() }
                    try await sftp.rename(at: source, to: destination)
                }
                // Acknowledging RENAME confirms a name change, not the contents
                // found there. As for HARDLINK, keep any later error outside
                // the refusal handler. Never undo a completed rename by path.
                let folder = RemotePath.parent(of: destination)
                let canonical = sftp.sendRealPath(atPath: folder)
                let final = sftp.sendLinkAttributes(at: destination)
                do {
                    guard try await canonical.get().utf8.elementsEqual(folder.utf8) else {
                        throw RemoteUploadError.destinationMoved
                    }
                } catch {
                    _ = try? await final.get()
                    throw error
                }
                try folderUpload.check(try await final.get())
                return true
            }
            guard try await SFTPRemoteFileService.occupant(of: destination, sftp: sftp) == nil else { return false }
            if cancellable {
                try Task.checkCancellation()
                UploadPublicationGate.willRename?()
            }
            do { try await sftp.rename(at: source, to: destination); return true }
            catch {
                // Taken between the look and the rename.
                if (try? await SFTPRemoteFileService.occupant(of: destination, sftp: sftp)) != nil { return false }
                throw error
            }
        }
    }

    /// The hidden names a file is moved aside under while it is replaced on a server without
    /// `posix-rename@openssh.com`: this transfer's own, the first free one each time, so that a file moved
    /// aside by an attempt that stopped there is never moved over.
    nonisolated static func backupPaths(for partialName: String, in directory: String) -> [String] {
        let stem = String(partialName.dropLast(UploadRequest.partialSuffix.count)) + UploadRequest.backupSuffix
        return [stem, stem + ".2", stem + ".3"].map { RemotePath.appending($0, to: directory) }
    }

    /// Gives a complete partial copy its name, and returns the name it took.
    ///
    /// Without Replace nothing is ever renamed over: see `NoReplaceMove`. Replacing asks for
    /// `posix-rename@openssh.com`, which swaps the file in one step. A server without it moves the old file
    /// aside under a name of this transfer's own, names the new one, and only then removes what was moved
    /// aside, so a failure part-way leaves the old file on the server, under its name or the hidden one.
    nonisolated static func publish(_ partialPath: String, in directory: String, request: UploadRequest, atomicReplace: Bool,
                                    hardLinks: Bool, asked: PendingOccupant?, sftp: SFTPClient,
                                    gate: UploadPublicationGate? = nil, activity: TransferActivity = .ignored,
                                    folderUpload: FolderUploadPublication? = nil) async throws -> (name: String, linked: Bool) {
        var mover = NoReplaceMove(sftp: sftp, usesHardLinks: hardLinks, gate: gate, activity: activity, folderUpload: folderUpload)
        switch request.conflict {
        case .fail:
            guard try await mover.move(partialPath, to: RemotePath.appending(request.name, to: directory)) else {
                throw RemoteUploadError.destinationExists(request.name)
            }
            return (request.name, mover.linked)
        case .keepBoth:
            for name in UploadRequest.numberedNames(for: request.name)
            where try await mover.move(partialPath, to: RemotePath.appending(name, to: directory)) { return (name, mover.linked) }
            throw RemoteUploadError.noFreeName(request.name)
        case .replace:
            let path = RemotePath.appending(request.name, to: directory)
            let backups = backupPaths(for: request.backupID.map(UploadRequest.partialName(for:)) ?? request.partialName, in: directory)
            for attempt in 0..<2 {
                // The look sent with the close answers the first time round.
                let occupant = attempt == 0 && asked != nil ? try await asked?.kind() : try await Self.occupant(of: path, sftp: sftp)
                switch occupant {
                case nil:
                    guard try await mover.move(partialPath, to: path) else { continue } // Taken just now: replace that.
                case .directory: throw RemoteUploadError.destinationIsFolder(request.name)
                case .other: throw RemoteUploadError.destinationExists(request.name)
                case .file, .symlink:
                    if atomicReplace {
                        do { try await sftp.sendPosixRename(at: partialPath, to: path).get(); return (request.name, false) }
                        catch let status as SFTPMessage.Status where status.errorCode == .unsupportedOperation {}
                    }
                    var aside: String?
                    for backup in backups where try await mover.rename(path, to: backup) { aside = backup; break }
                    guard let aside else { throw RemoteUploadError.refused }
                    do {
                        guard try await mover.move(partialPath, to: path) else { throw RemoteUploadError.destinationExists(request.name) }
                    } catch {
                        // Put back if its name is still free. If it isn't, it stays where it was moved to.
                        _ = try? await mover.rename(aside, to: path)
                        throw error
                    }
                }
                // The new file has the name. What was moved aside, now or by an attempt that stopped there, goes.
                for backup in backups { try? await removeIgnoringMissing(backup, sftp: sftp) }
                return (request.name, mover.linked)
            }
            throw RemoteUploadError.destinationExists(request.name)
        }
    }

    /// Restoring the original does not require opening or removing the partial. Only a
    /// positive missing-name reply lets us put it back. A newer unidentified backup
    /// stops the search, so we cannot restore an older one in its place.
    private nonisolated static func restoreBackup(for partialName: String, as name: String, in directory: String,
                                                  hardLinks: Bool, sftp: SFTPClient, onRestored: UploadRestored?) async throws {
        func describe(_ path: String) async throws -> SFTPFileAttributes? {
            do { return try await sftp.sendLinkAttributes(at: path).get() }
            catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile { return nil }
        }
        let destination = RemotePath.appending(name, to: directory)
        func mayRestore(_ backup: String, original: SFTPFileAttributes) async throws -> Bool {
            try Task.checkCancellation()
            guard try await sftp.getRealPath(atPath: directory).utf8.elementsEqual(directory.utf8) else {
                throw RemoteUploadError.destinationMoved
            }
            guard let current = try await describe(backup), sameUploadEntry(original, current) else { throw RemoteUploadError.refused }
            return try await describe(destination) == nil
        }
        func retireLink(_ backup: String, original: SFTPFileAttributes) async throws {
            try Task.checkCancellation()
            guard original.size != nil, original.uidgid != nil, original.accessModificationTime != nil else { return }
            let resolved = sftp.sendRealPath(atPath: directory)
            let visible = sftp.sendLinkAttributes(at: destination)
            let hidden = sftp.sendLinkAttributes(at: backup)
            guard try await resolved.get().utf8.elementsEqual(directory.utf8),
                  sameUploadEntry(original, try await visible.get()),
                  sameUploadEntry(original, try await hidden.get()) else { return }
            try Task.checkCancellation()
            try await sftp.remove(at: backup)
        }
        for backup in backupPaths(for: partialName, in: directory).reversed() {
            guard let original = try await describe(backup) else { continue }
            let kind = entry(name: "", path: backup, attributes: original).kind
            guard kind == .file || kind == .symlink else { throw RemoteUploadError.refused }
            guard try await mayRestore(backup, original: original) else { return }
            try Task.checkCancellation()
            if kind == .file, hardLinks, sftp.supportsExtension("hardlink@openssh.com", version: "1") {
                do {
                    try await sftp.hardLink(at: backup, to: destination)
                    // Restoration has committed. A refusal or lost response
                    // while tidying this second name must never trigger RENAME.
                    await UploadCleanupProbe.observer?(.linkedBackup)
                    await onRestored?()
                    try? await retireLink(backup, original: original)
                    return
                } catch is SFTPMessage.Status {
                    // Some servers advertise hard links but forbid them. Recheck
                    // both names without following links before the rename fallback.
                    guard try await mayRestore(backup, original: original) else { return }
                    try Task.checkCancellation()
                }
            }
            // As for NoReplaceMove, v3 cannot exclude another process creating
            // the name in the interval between the final LSTAT and RENAME.
            try await sftp.rename(at: backup, to: destination)
            await onRestored?()
            return
        }
    }

    public func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {
        try await cleanUpUpload(profile: profile, directory: directory, partialName: partialName, backupID: nil,
                                restoring: name, action: .removePartial)
    }

    func cleanUpUpload(profile: ConnectionProfile, directory: String, partialName: String, backupID: UUID?,
                       restoring name: String?, action: UploadCleanup, onRestored: UploadRestored? = nil) async throws {
        try await cleanUpUpload(profile: profile, directory: directory, partialName: partialName, backupID: backupID,
                                restoring: name, action: action, reader: nil, onRestored: onRestored)
    }

    func cleanUpUpload(profile: ConnectionProfile, directory: String, partialName: String, backupID: UUID?,
                       restoring name: String?, action: UploadCleanup, reader: SFTPRemoteFileService?,
                       onRestored: UploadRestored?) async throws {
        guard UploadRequest.isPartialName(partialName), name.map(UploadRequest.isValidName) ?? true else { throw RemoteUploadError.invalidName }
        switch action {
        case .removePartial: break
        case .verify, .restoreOnly: try await checkSavedRoute(profile)
        }
        let session = try await session(for: profile), hardLinks = publishesWithHardLinks
        try await perform(session: session) { sftp in
            let requested = try Self.validated(directory)
            guard try await sftp.getRealPath(atPath: requested).utf8.elementsEqual(requested.utf8) else { throw RemoteUploadError.destinationMoved }
            if let name {
                let backupName = backupID.map(UploadRequest.partialName(for:)) ?? partialName
                try await Self.restoreBackup(for: backupName, as: name, in: requested, hardLinks: hardLinks,
                                             sftp: sftp, onRestored: onRestored)
                await UploadCleanupProbe.observer?(.checkedBackups)
            }
            if case .restoreOnly = action { return }
            try Task.checkCancellation()
            if name != nil {
                guard try await sftp.getRealPath(atPath: requested).utf8.elementsEqual(requested.utf8) else {
                    throw RemoteUploadError.destinationMoved
                }
            }
            let path = RemotePath.appending(partialName, to: requested)
            let current = try await PendingOccupant(of: path, sftp: sftp).partialFile()
            guard !current.isLink else { throw RemoteUploadError.refused }
            guard let partial = current.file else { return }
            if case .verify(let check) = action {
                return try await Self.removeVerifiedPartial(partial, path: path, directory: requested, profile: profile,
                                                            check: check, reader: reader, sftp: sftp)
            }
            try Task.checkCancellation()
            try await Self.removeIgnoringMissing(path, sftp: sftp)
        }
    }

    /// Reads can advance atime. All other supplied evidence, including ownership,
    /// permissions and extension attributes, must agree across names and handles.
    private nonisolated static func sameUploadEntry(_ first: SFTPFileAttributes, _ next: SFTPFileAttributes) -> Bool {
        guard first.accessModificationTime?.modificationTime == next.accessModificationTime?.modificationTime else { return false }
        var lhs = first, rhs = next
        lhs.accessModificationTime = nil
        rhs.accessModificationTime = nil
        return lhs == rhs
    }

    /// A saved version and progress only identify a candidate. Compare every
    /// byte, then recheck the folder and the non-followed name just before REMOVE.
    /// SFTP v3 has no conditional unlink to exclude a subsequent substitution.
    nonisolated static func removeVerifiedPartial(_ partial: SFTPFileAttributes, path: String, directory: String,
                                                  profile: ConnectionProfile, check: SavedUploadCheck,
                                                  reader: SFTPRemoteFileService?, sftp: SFTPClient) async throws {
        guard let length = partial.size, length >= check.confirmed, length <= check.version.size,
              length <= SavedUploadCheck.limit, partial.accessModificationTime != nil, partial.uidgid != nil,
              entry(name: "", path: path, attributes: partial).kind == .file else { throw RemoteUploadError.refused }
        if let active = check.active {
            guard let closed = active.closed, closed.version == check.version,
                  closed.start <= length, length <= closed.submitted, closed.submitted <= check.version.size,
                  sameUploadEntry(closed.attributes, partial) else { throw RemoteUploadError.refused }
        }
        let count = Int(length), version = transferVersion(partial)
        let bytes: Data
        switch check.source {
        case .local(let lease):
            bytes = try lease.prefix(count, expecting: check.version)
        case .remote(let source, let original, let root):
            if source.id == profile.id {
                guard !original.utf8.elementsEqual(path.utf8) else { throw RemoteUploadError.refused }
                bytes = try await checkedPrefix(original, root: root, count: count, version: check.version, sftp: sftp)
            } else {
                guard let reader else { throw RemoteUploadError.sourceUnavailable }
                bytes = try await reader.checkedPrefix(profile: source, path: original, root: root, count: count, version: check.version)
            }
        }
        _ = try await checkedPrefix(path, root: directory, count: count, version: version, matching: bytes, expected: partial, sftp: sftp)
        let resolved = sftp.sendRealPath(atPath: directory)
        let lookup = sftp.sendLinkAttributes(at: path)
        guard try await resolved.get().utf8.elementsEqual(directory.utf8) else { throw RemoteUploadError.destinationMoved }
        let current = try await lookup.get()
        guard sameUploadEntry(partial, current) else { throw RemoteUploadError.refused }
        try Task.checkCancellation()
        try await removeIgnoringMissing(path, sftp: sftp)
    }

    private func checkSavedRoute(_ profile: ConnectionProfile) async throws {
        let saved = await metadataStore.snapshot().connections
        guard saved.contains(where: { $0 == profile && OfflinePin.routeKey($0) == OfflinePin.routeKey(profile) }) else {
            throw RemoteUploadError.sourceUnavailable
        }
    }

    private func checkedPrefix(profile: ConnectionProfile, path: String, root: String, count: Int,
                               version: TransferSourceVersion) async throws -> Data {
        try Task.checkCancellation()
        try await checkSavedRoute(profile)
        let session = try await session(for: profile)
        return try await perform(session: session) { sftp in
            try await Self.checkedPrefix(path, root: root, count: count, version: version, sftp: sftp)
        }
    }

    /// At most one saved prefix is retained. Compare the other in bounded READs
    /// on the same foreground deadline, without ever opening a writer.
    private nonisolated static func checkedPrefix(_ path: String, root: String, count: Int, version: TransferSourceVersion,
                                                  matching: Data? = nil, expected: SFTPFileAttributes? = nil, sftp: SFTPClient) async throws -> Data {
        try Task.checkCancellation()
        let (file, attributes) = try await openCanonicalFile(path, root: root, sftp: sftp)
        do {
            guard transferVersion(attributes) == version else { throw RemoteUploadError.sourceChanged }
            if let expected, !sameUploadEntry(expected, attributes) { throw RemoteUploadError.refused }
            var data = Data(), offset = 0
            // A server returning a byte at a time must not turn cleanup into
            // millions of requests. Short replies are fine within this budget.
            var readsLeft = 4 + (count + 4095) / 4096
            while offset < count {
                try Task.checkCancellation()
                guard readsLeft > 0 else { throw RemoteUploadError.refused }
                readsLeft -= 1
                let wanted = min(count - offset, 32 * 1024)
                let chunk = try await file.read(from: UInt64(offset), length: UInt32(wanted))
                guard chunk.readableBytes > 0, chunk.readableBytes <= wanted else { throw RemoteUploadError.refused }
                let end = offset + chunk.readableBytes
                if let matching {
                    guard matching[offset..<end].elementsEqual(chunk.readableBytesView) else { throw RemoteUploadError.refused }
                } else { data.append(contentsOf: chunk.readableBytesView) }
                offset = end
            }
            let after = file.sendReadAttributes()
            try await file.close()
            let final = try await after.get()
            guard sameUploadEntry(attributes, final) else { throw RemoteUploadError.sourceChanged }
            return data
        } catch {
            try? await file.close()
            throw error
        }
    }

    // MARK: Deleting, moving and saving (SFTPFileManagement.swift)

    /// A short change on the channel browsing uses: a move, or a save of a few round trips. `progress` keeps
    /// its deadline from running out while replies are still arriving.
    func manage<T: Sendable>(profile: ConnectionProfile, progress: DeadlineExtension? = nil,
                             operation: @escaping @Sendable (SFTPClient) async throws -> T) async throws -> T {
        let session = try await session(for: profile)
        let value = try await perform(session: session, progress: progress, managing: true) { sftp, _ in try await operation(sftp) }
        measurements.fileOperations += 1
        return value
    }

    /// A long change on a channel of its own, as a transfer has: it fails only after `managedTransferIdle`
    /// without a reply, browsing never queues behind it, and a cancelled caller returns once the channel has
    /// closed, so nothing more is asked of the server after that.
    func manageOnOwnChannel<T: Sendable>(profile: ConnectionProfile,
                                         operation: @escaping @Sendable (SFTPClient, TransferActivity) async throws -> T) async throws -> T {
        let session = try await session(for: profile)
        let value = try await performOnDedicatedChannel(session: session, budget: .idle(managedTransferIdle), operation: operation)
        measurements.directoryOperations += 1
        return value
    }

    /// As `manageOnOwnChannel`, for the short changes of a folder review, on the channel its files use. A server
    /// that allows two channels has no room for a third. A cancelled caller returns once every reply has arrived
    /// or the channel has closed.
    func manage<T: Sendable>(profile: ConnectionProfile, batch: SnapshotTransferBatch,
                             operation: @escaping @Sendable (SFTPClient) async throws -> T) async throws -> T {
        let session = try await session(for: profile)
        let value = try await performOnBatchChannel(session: session, batch: batch, settleReplies: true) { sftp, _ in
            try await operation(sftp)
        }
        measurements.directoryOperations += 1
        return value
    }

    /// See `ArrivingMediaDownloading`. Playing may take longer than a preview's 180 seconds, so this ends only
    /// after `managedTransferIdle` without a byte. The window starts and stays smaller than a transfer's: what it
    /// has in flight is what a jump to another part of the file waits behind.
    func downloadArrivingMedia(profile: ConnectionProfile, path: String, allowedRoot: String, canonicalPaths: Bool, destination: URL, limit: Int,
                               opened: @escaping MediaArrivalHandler, progress: @escaping DownloadProgressHandler) async throws -> AttestedDownload? {
        guard limit > 0, limit < Int.max else { throw RemoteFileError.tooLarge(limit) }
        let session = try await session(for: profile)
        let reportInterval = progressInterval, windowLimit = transferWindowLimit
        let result = try await performOnDedicatedChannel(session: session, budget: .idle(managedTransferIdle)) { sftp, activity -> (entry: RemoteEntry, bytes: Int)? in
            let rootPath = sftp.sendRealPath(atPath: try Self.validated(allowedRoot))
            let targetPath = sftp.sendRealPath(atPath: try Self.validated(path))
            let root = try await rootPath.get()
            let canonical = try await targetPath.get()
            if canonicalPaths {
                guard root.utf8.elementsEqual(allowedRoot.utf8), canonical.utf8.elementsEqual(path.utf8) else {
                    throw RemoteDocumentLinkError.outsideConnection
                }
            }
            guard RemoteResourcePath.contains(canonical, in: root) else { throw RemoteResourceError.outsideDocument }
            let file = try await sftp.openFile(filePath: canonical, flags: .read)
            do {
                let rootCheck = sftp.sendRealPath(atPath: root)
                let targetCheck = sftp.sendRealPath(atPath: canonical)
                let handleAttributes = file.sendReadAttributes()
                let currentRoot = try await rootCheck.get()
                let currentTarget = try await targetCheck.get()
                guard currentRoot.utf8.elementsEqual(root.utf8), currentTarget.utf8.elementsEqual(canonical.utf8) else {
                    throw RemoteResourceError.outsideDocument
                }
                let attributes = try await handleAttributes.get()
                let entry = Self.entry(name: RemotePath.name(of: canonical), path: canonical, attributes: attributes)
                guard entry.kind == .file else { throw RemoteFileError.unsupportedFile }
                guard let size = attributes.size, size > 0 else { try await file.close(); return nil }
                guard size <= UInt64(limit) else { throw RemoteFileError.tooLarge(limit) }
                let media = try ArrivingMedia(file: destination, size: Int(size))
                do {
                    try Task.checkCancellation()
                    await progress(.init(totalBytes: size))
                    await opened(media)
                    try await Self.fill(media, from: file, version: Self.transferVersion(attributes), windowLimit: windowLimit,
                                        reportInterval: reportInterval, activity: activity, progress: progress)
                    media.finish(nil)
                } catch {
                    media.finish(error)
                    throw error
                }
                await progress(.init(receivedBytes: size, totalBytes: size, isComplete: true))
                return (entry, Int(size))
            } catch {
                try? await file.close()
                throw error
            }
        }
        guard let result else { return nil }
        measurements.fileOperations += 1; measurements.bytesReceived += result.bytes
        return AttestedDownload(entry: result.entry, hostKeys: session.hostKeys)
    }

    /// Asks for whatever `media` wants next until it has every byte, then closes `file`. The open handle must keep
    /// the size and modification time it was opened with, looked at while playing goes on and again at the end.
    private nonisolated static func fill(_ media: ArrivingMedia, from file: SFTPFile, version: TransferSourceVersion, windowLimit: Int,
                                         reportInterval: Duration, activity: TransferActivity, progress: DownloadProgressHandler) async throws {
        enum Reply { case bytes(ByteBuffer, for: Range<Int>, sentAt: ContinuousClock.Instant), version(TransferSourceVersion) }
        let clock = ContinuousClock()
        var chunk = 64 * 1024, lastShort: Int?, received = 0, inFlight = 0
        var pacing = TransferPacing(window: 4, limit: windowLimit, chunkSize: chunk, floor: 2)
        var lastReport: ContinuousClock.Instant?, checkedAt = clock.now
        try await withThrowingTaskGroup(of: Reply.self) { group in
            while true {
                try Task.checkCancellation()
                while inFlight < pacing.window, let range = media.nextRequest(upTo: chunk) {
                    inFlight += 1
                    let sentAt = clock.now
                    group.addTask { .bytes(try await file.read(from: UInt64(range.lowerBound), length: UInt32(range.count)), for: range, sentAt: sentAt) }
                }
                if inFlight > 0, checkedAt.duration(to: clock.now) >= .seconds(2) {
                    checkedAt = clock.now
                    group.addTask { .version(transferVersion(try await file.sendReadAttributes().get())) }
                }
                guard let reply = try await group.next() else { break }
                switch reply {
                case .version(let current):
                    guard current == version else { throw RemoteResourceError.changed }
                case .bytes(let buffer, let range, let sentAt):
                    inFlight -= 1
                    let now = clock.now, count = buffer.readableBytes
                    try media.store(Data(buffer.readableBytesView), for: range)
                    activity.receivedBytes(count)
                    received += count
                    pacing.received(bytes: count, latency: sentAt.duration(to: now), at: now)
                    if count < range.count {
                        // Two alike are the most this server sends at once, so later requests ask for that.
                        if count == lastShort { chunk = min(chunk, max(count, 4 * 1024)); pacing.updateChunkSize(chunk) }
                        lastShort = count
                    }
                    if lastReport.map({ $0.duration(to: now) >= reportInterval }) ?? true {
                        lastReport = now
                        await progress(.init(receivedBytes: UInt64(received), totalBytes: UInt64(media.size)))
                    }
                }
            }
        }
        let after = file.sendReadAttributes()
        try await file.close()
        guard transferVersion(try await after.get()) == version else { throw RemoteResourceError.changed }
        try Task.checkCancellation()
    }

    private typealias CheckedFile = (file: SFTPFile, attributes: SFTPFileAttributes)

    /// Opens a regular file whose root and path must both still be exactly canonical, checked again once
    /// it is open, as a saved-index download does.
    private nonisolated static func openCanonicalFile(_ path: String, root: String, sftp: SFTPClient,
                                                      retryOnRefusal: TransferSourceVersion? = nil) async throws -> CheckedFile {
        let rootPath = sftp.sendRealPath(atPath: try validated(root))
        let targetPath = sftp.sendRealPath(atPath: try validated(path))
        let currentRoot = try await rootPath.get()
        let canonical = try await targetPath.get()
        guard currentRoot.utf8.elementsEqual(root.utf8), canonical.utf8.elementsEqual(path.utf8),
              RemoteResourcePath.contains(canonical, in: currentRoot) else { throw RemoteDocumentLinkError.outsideConnection }
        let file: SFTPFile
        do { file = try await sftp.openFile(filePath: canonical, flags: .read) }
        catch let status as SFTPMessage.Status where status.errorCode == .failure {
            guard let retryOnRefusal else { throw status }
            if let name = CopyHandleAdmission.preparing { await CopyHandleAdmission.observer?(name, .sourceRefused) }
            throw CopyOpenRefused(version: retryOnRefusal, failure: sourceFailure(status))
        }
        return try await checkOpenFile(file, path: canonical, root: root, sftp: sftp)
    }

    private nonisolated static func checkOpenFile(_ file: SFTPFile, path canonical: String, root: String, sftp: SFTPClient) async throws -> CheckedFile {
        do {
            let rootCheck = sftp.sendRealPath(atPath: root)
            let targetCheck = sftp.sendRealPath(atPath: canonical)
            let handleAttributes = file.sendReadAttributes()
            let checkedRoot = try await rootCheck.get()
            let checkedTarget = try await targetCheck.get()
            guard checkedRoot.utf8.elementsEqual(root.utf8), checkedTarget.utf8.elementsEqual(canonical.utf8) else {
                throw RemoteDocumentLinkError.outsideConnection
            }
            let attributes = try await handleAttributes.get()
            guard entry(name: "", path: canonical, attributes: attributes).kind == .file, attributes.size != nil else {
                throw RemoteFileError.unsupportedFile
            }
            return (file, attributes)
        } catch {
            try? await file.close()
            throw error
        }
    }

    private nonisolated static func transferVersion(_ attributes: SFTPFileAttributes) -> TransferSourceVersion {
        TransferSourceVersion(size: attributes.size ?? 0, modifiedAt: attributes.accessModificationTime?.modificationTime)
    }

    public func transferVersion(profile: ConnectionProfile, path: String, canonicalRoot: String) async throws -> TransferSourceVersion {
        try await transferVersion(profile: profile, path: path, canonicalRoot: canonicalRoot, listings: nil)
    }

    /// A folder download's request waits behind its `listings` on the same channel.
    func transferVersion(profile: ConnectionProfile, path: String, canonicalRoot: String,
                         listings: DeadlineExtension?) async throws -> TransferSourceVersion {
        let session = try await session(for: profile)
        do { return try await describeSource(session: session, path: path, canonicalRoot: canonicalRoot, listings: listings) }
        catch { throw Self.sourceFailure(error) }
    }

    private func describeSource(session: LiveSession, path: String, canonicalRoot: String,
                                listings: DeadlineExtension? = nil) async throws -> TransferSourceVersion {
        let folder = folderKeys != nil
        return try await perform(session: session, progress: listings) { sftp, _ in
            let rootName = try Self.validated(canonicalRoot), targetName = try Self.validated(path)
            let rootPath = sftp.sendRealPath(atPath: rootName)
            let targetPath = sftp.sendRealPath(atPath: targetName)
            let describing = sftp.sendAttributes(at: path)
            let target: String
            do {
                let root = try await rootPath.get()
                target = try await targetPath.get()
                guard root.utf8.elementsEqual(canonicalRoot.utf8), target.utf8.elementsEqual(path.utf8),
                      RemoteResourcePath.contains(target, in: root) else { throw RemoteDocumentLinkError.outsideConnection }
            } catch {
                // A folder can keep going after a missing member. Don't give
                // its probe slot back with either request still outstanding.
                // The existing shared deadline covers these replies too.
                if folder {
                    _ = try? await targetPath.get()
                    _ = try? await describing.get()
                }
                throw error
            }
            let attributes = try await describing.get()
            guard Self.entry(name: "", path: target, attributes: attributes).kind == .file, attributes.size != nil else {
                throw RemoteFileError.unsupportedFile
            }
            return Self.transferVersion(attributes)
        }
    }

    public func readFileRange(profile: ConnectionProfile, path: String, canonicalRoot: String, offset: UInt64, count: Int) async throws -> Data {
        guard count >= 0, count <= Self.resumeOverlapBytes else { throw RemoteFileError.tooLarge(Self.resumeOverlapBytes) }
        let session = try await session(for: profile)
        let bytes: Data
        do {
            bytes = try await performOnDedicatedChannel(session: session, timeout: 180) { sftp in
                try await Self.readRange(of: path, root: canonicalRoot, offset: offset, count: count, sftp: sftp)
            }
        } catch { throw Self.sourceFailure(error) }
        measurements.bytesReceived += bytes.count
        return bytes
    }

    private nonisolated static func readRange(of path: String, root: String, offset: UInt64, count: Int, sftp: SFTPClient) async throws -> Data {
        let (file, _) = try await openCanonicalFile(path, root: root, sftp: sftp)
        do {
            var bytes = Data()
            while bytes.count < count {
                let chunk = try await file.read(from: offset + UInt64(bytes.count), length: UInt32(count - bytes.count))
                guard chunk.readableBytes > 0, chunk.readableBytes <= count - bytes.count else { throw RemoteUploadError.sourceChanged }
                bytes.append(contentsOf: chunk.readableBytesView)
            }
            try await file.close()
            return bytes
        } catch {
            try? await file.close()
            throw error
        }
    }

    /// A failure reading a copy's source, in words about reading. Left as it was, a generic SFTP failure
    /// would reach the destination's upload and be reported as that server refusing to write.
    private nonisolated static func sourceFailure(_ error: Error) -> Error {
        if let status = error as? SFTPMessage.Status, status.errorCode == .failure {
            return RemoteFileError.operationFailed("The server couldn’t read the file to copy.")
        }
        if isChannelRefusal(error) {
            return RemoteFileError.unavailable("The server the file is on refused another SFTP channel, so it can’t be copied from there while its own connection is busy. Try again, or download it and upload it instead.")
        }
        return error
    }

    /// Hands `consume` the file's bytes from `offset`, in order, a chunk at a time. Reads stay a window
    /// ahead of `consume`, so a slow destination holds this back and a few mebibytes at most wait in memory.
    public func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                           expecting version: TransferSourceVersion,
                           consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        try await streamFile(profile: profile, path: path, canonicalRoot: canonicalRoot, from: offset, expecting: version, batch: nil, consume: consume)
    }
    /// As `streamFile`, over the batch's channel when it has one: a queue of copies opens one channel on
    /// the server they are read from, as it does on the server they are written to.
    func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                    expecting version: TransferSourceVersion, batch: SnapshotTransferBatch?,
                    consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        guard offset <= version.size, version.size < UInt64(Int.max) else { throw RemoteUploadError.sourceChanged }
        let session = try await session(for: profile)
        let windowFloor = transferWindowFloor, windowLimit = transferWindowLimit
        // What `consume` throws is the destination's failure, and passes through as it is.
        let failure = ConsumerFailure()
        let received: Int
        do {
            received = try await stream(session: session, path: path, canonicalRoot: canonicalRoot, offset: offset, version: version,
                                        windowFloor: windowFloor, windowLimit: windowLimit, batch: batch) { chunk in
                do { try await consume(chunk) } catch { failure.record(error); throw error }
            }
        } catch {
            // A destination stopped because this side gave up, at its idle limit say, says only that it was
            // stopped. The reason is this side's: reported as a cancellation, the copy would be listed as
            // cancelled and lose the bytes Retry continues from. A real cancellation ends this side as one too.
            if let destination = failure.error, !(destination is CancellationError) { throw destination }
            throw Self.sourceFailure(error)
        }
        measurements.fileOperations += 1; measurements.bytesReceived += received
    }

    private func stream(session: LiveSession, path: String, canonicalRoot: String, offset: UInt64, version: TransferSourceVersion,
                        windowFloor: Int, windowLimit: Int, batch: SnapshotTransferBatch?,
                        consume: @escaping @Sendable (Data) async throws -> Void) async throws -> Int {
        let operation: @Sendable (SFTPClient, TransferActivity) async throws -> Int = { sftp, activity in
            try await Self.streamOpen(path, root: canonicalRoot, offset: offset, version: version, windowFloor: windowFloor,
                                      windowLimit: windowLimit, sftp: sftp, activity: activity, consume: consume)
        }
        if let batch {
            return try await performOnBatchChannel(session: session, batch: batch, copySource: true,
                                                    settleReplies: true, operation: operation)
        }
        return try await performOnDedicatedChannel(session: session, budget: .idle(managedTransferIdle), operation: operation)
    }

    /// Opens the file on `sftp` and hands `consume` its bytes from `offset`. Returns how many it handed on.
    private nonisolated static func streamOpen(_ path: String, root: String, offset: UInt64, version: TransferSourceVersion,
                                               windowFloor: Int, windowLimit: Int, sftp: SFTPClient, activity: TransferActivity,
                                               reader: CheckedFile? = nil,
                                               consume: @escaping @Sendable (Data) async throws -> Void) async throws -> Int {
        let file: SFTPFile, attributes: SFTPFileAttributes
        if let reader { (file, attributes) = reader }
        else {
            (file, attributes) = try await openCanonicalFile(path, root: root, sftp: sftp,
                                                              retryOnRefusal: CopyHandleAdmission.preparing == nil ? nil : version)
        }
        do {
            guard transferVersion(attributes) == version else { throw RemoteUploadError.sourceChanged }
            if let name = CopyHandleAdmission.preparing {
                await CopyHandleAdmission.observer?(name, .sourceOpened)
                try Task.checkCancellation()
            }
            let end: Int
            do {
                end = try await BoundedPreviewReader.stream(initialSize: version.size, limit: Int(version.size), startOffset: Int(offset),
                                                            window: windowFloor, windowLimit: windowLimit,
                                                            readChunk: { position, amount in
                    let bytes = try await file.read(from: position, length: amount)
                    activity.receivedBytes(bytes.readableBytes)
                    return bytes
                }) { chunk in
                    try await consume(Data(chunk.readableBytesView))
                    // Bytes taken on are activity too. Reads already answered wait here for a destination slower
                    // than its source, and with none arriving this channel would be taken for one that had
                    // stopped. A destination that takes nothing still ends the copy, by its own deadline.
                    activity.receivedBytes(chunk.readableBytes)
                }.bytes
            } catch RemoteFileError.tooLarge { throw RemoteUploadError.sourceChanged } // It grew while it was read.
            guard end == Int(version.size) else { throw RemoteUploadError.sourceChanged }
            // Asked with the close: a file rewritten at the same length while it was read is not the one
            // described, and its copy would be part one and part the other.
            let after = file.sendReadAttributes()
            try await file.close()
            guard transferVersion(try await after.get()) == version else { throw RemoteUploadError.sourceChanged }
            return end - Int(offset)
        } catch {
            try? await file.close()
            throw error
        }
    }
}

/// What a copy's destination threw while it was being handed bytes.
private final class ConsumerFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var first: Error?
    var error: Error? { lock.withLock { first } }
    func record(_ error: Error) { lock.withLock { if first == nil { first = error } } }
}

/// Keeps several WRITE requests in flight on one handle, so an upload isn't held to one chunk per round
/// trip, and waits for the oldest when the window is full, so the source is read no faster than the
/// server takes it. Used by one task at a time.
///
/// Each confirmation is counted as it arrives, on the connection's event loop, not when the writing
/// task next waits for one: a source that supplies bytes slowly leaves the window unfilled for a long
/// time, and the transfer must still be seen to be moving, by its idle deadline and by its progress.
final class PipelinedWriter: @unchecked Sendable {
    private let sendWrite: (ByteBuffer, UInt64) -> EventLoopFuture<Void>
    private let total: UInt64
    private let activity: TransferActivity
    private let reportInterval: Duration
    private let progress: DownloadProgressHandler
    private let lock = NSLock()
    // Under the lock: written as confirmations arrive.
    private var confirmed: UInt64
    private var pacing = TransferPacing(window: SFTPRemoteFileService.uploadWriteWindow, limit: SFTPRemoteFileService.uploadWriteWindowLimit,
                                        chunkSize: SFTPRemoteFileService.uploadChunkBytes)
    // The writing task's own.
    private var pending: [EventLoopFuture<Void>] = []
    private var lastReport: ContinuousClock.Instant?
    /// The offset after everything handed to `write` so far.
    private(set) var offset: UInt64

    private var lastReported: UInt64

    convenience init(file: SFTPFile, offset: UInt64, total: UInt64, activity: TransferActivity, reportInterval: Duration,
                     progress: @escaping DownloadProgressHandler) {
        self.init(sendWrite: file.sendWrite, offset: offset, total: total, activity: activity,
                  reportInterval: reportInterval, progress: progress)
    }

    init(sendWrite: @escaping (ByteBuffer, UInt64) -> EventLoopFuture<Void>, offset: UInt64, total: UInt64,
         activity: TransferActivity, reportInterval: Duration, progress: @escaping DownloadProgressHandler) {
        self.sendWrite = sendWrite; self.offset = offset; self.confirmed = offset; self.lastReported = offset; self.total = total
        self.activity = activity; self.reportInterval = reportInterval; self.progress = progress
    }

    func send(attempt: FolderUploadAttempt?,
              _ source: (_ sink: @escaping @Sendable (Data) async throws -> Void) async throws -> Void) async throws {
        do {
            try await source { [self] in try await write($0, attempt: attempt) }
            try await finish()
        } catch {
            if let attempt {
                // The source can stop before finish, or an earlier await can
                // fail first. All WRITEs share one file's event loop. Run
                // queued observers without waiting for any outstanding reply.
                if let loop = pending.last?.eventLoop { _ = try? await loop.submit { () }.get() }
                try await attempt.writeRefusalSave?.value
            }
            throw error
        }
        // No successful WRITE schedules a save. Do not let a refused
        // attempt reach publication even if a source swallowed a sink error.
        if let save = attempt?.endWriteObservations() {
            try await save.value
            throw RemoteUploadError.refused
        }
    }

    func write(_ data: Data, attempt: FolderUploadAttempt? = nil) async throws {
        var buffer = ByteBuffer(data: data)
        while let slice = buffer.readSlice(length: min(SFTPRemoteFileService.uploadChunkBytes, buffer.readableBytes)), slice.readableBytes > 0 {
            guard offset + UInt64(slice.readableBytes) <= total else { throw RemoteUploadError.sourceChanged }
            while pending.count >= lock.withLock({ pacing.window }) { try await pending.removeFirst().get() }
            try Task.checkCancellation()
            let bytes = slice.readableBytes, sent = ContinuousClock.now
            let done = sendWrite(slice, offset)
            done.whenComplete { [self] result in
                switch result {
                case .success: confirm(bytes, sentAt: sent)
                case .failure(let error): attempt?.observeWriteFailure(error)
                }
            }
            pending.append(done)
            offset += UInt64(bytes)
        }
        await report()
    }

    /// After a source or WRITE failure, send cleanup CLOSE first. Then join any remaining
    /// WRITE observers without reporting more progress or replacing the original error.
    func drainAfterFailure() async {
        for write in pending { try? await write.get() }
        pending.removeAll()
    }

    /// Waits for every write to be confirmed, in order, and throws the first that wasn't.
    func finish() async throws {
        while !pending.isEmpty {
            try await pending.removeFirst().get()
            await report()
        }
        await report(force: true)
    }

    private func confirm(_ bytes: Int, sentAt: ContinuousClock.Instant) {
        let now = ContinuousClock.now
        lock.withLock {
            confirmed += UInt64(bytes)
            pacing.received(bytes: bytes, latency: sentAt.duration(to: now), at: now)
        }
        activity.receivedBytes(bytes)
    }

    private func report(force: Bool = false) async {
        let now = ContinuousClock.now
        guard force || lastReport.map({ $0.duration(to: now) >= reportInterval }) ?? true else { return }
        let bytes = lock.withLock { confirmed }
        guard bytes > lastReported else { return }
        lastReport = now; lastReported = bytes
        await progress(.init(receivedBytes: bytes, totalBytes: total))
    }
}

/// The search root itself failed: the error belongs to the caller, and says nothing about server search.
private struct SearchRootFailure: Error { let underlying: Error }
/// The folder to search is there, but this account can't open it, or it was deleted a moment ago.
private struct SearchRootUnreadable: Error {}

/// Keeps an operation's deadline from expiring while it is still receiving what it asked for.
final class DeadlineExtension: @unchecked Sendable {
    private let lock = NSLock()
    private var last: ContinuousClock.Instant?
    private var shared: DeadlineExtension?
    var latest: ContinuousClock.Instant? {
        let (own, shared) = lock.withLock { (last, shared) }
        return [own, shared?.latest].compactMap { $0 }.max()
    }
    func record() {
        let now = ContinuousClock.now
        lock.withLock { last = now; return shared }?.record()
    }
    /// From now on, whatever extends one operation extends all that share `other`.
    func share(_ other: DeadlineExtension) { lock.withLock { shared = other } }
}

/// Shared by a handshake and the reads waiting for it. The final duration
/// survives removal of the login's credentials, never its answers.
final class SignInTime: @unchecked Sendable {
    private let lock = NSLock()
    private var began: ContinuousClock.Instant?
    private var total = Duration.zero

    func start() { lock.withLock { if began == nil { began = .now } } }
    func stop() {
        lock.withLock {
            if let began { total += began.duration(to: .now) }
            began = nil
        }
    }
    var elapsed: Duration {
        lock.withLock { min(.seconds(120), total + (began?.duration(to: .now) ?? .zero)) }
    }
}

/// When the one deadline of a read and its repeat began to run (see `performRead`).
final class ReadBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var started: ContinuousClock.Instant?
    private var input: SignInTime?
    private var baseline = Duration.zero

    /// A read can join an existing replacement. Exclude only the part of
    /// its sign-in wait that this read actually sees.
    func follow(_ clock: SignInTime) {
        lock.withLock {
            guard input !== clock else { return }
            baseline = clock.elapsed
            input = clock
        }
    }
    var inputTime: Duration { lock.withLock { (input?.elapsed ?? .zero) - baseline } }

    /// Begins it, or moves it on by what the repeat `waited` for a transfer, which counts for neither.
    @discardableResult func start(waited: Duration = .zero) -> ContinuousClock.Instant {
        lock.withLock {
            let start = started.map { $0 + waited } ?? .now
            started = start
            return start
        }
    }
}

/// Handles an operation has asked the server to close without waiting for its replies.
final class DeferredCloses: @unchecked Sendable {
    private let lock = NSLock()
    private var futures: [EventLoopFuture<Void>] = []
    func add(_ future: EventLoopFuture<Void>) { lock.lock(); futures.append(future); lock.unlock() }
    func take() -> [EventLoopFuture<Void>] {
        lock.lock(); defer { lock.unlock() }
        let taken = futures
        futures = []
        return taken
    }
    /// Whether every close succeeded. Replies can't be cancelled, so `onTimeout` must make them fail by
    /// closing what they are waiting on. Anything that outlasted `limit` counts as failed.
    static func succeeded(_ futures: [EventLoopFuture<Void>], within limit: Duration, grace: Duration,
                          closeSession: @escaping @Sendable () -> Void, onTimeout: @escaping @Sendable () -> Void) async -> Bool {
        let fired = LockedFlag(), drained = LockedFlag()
        defer { drained.set() }
        let watchdog = Task {
            try await Task.sleep(for: limit)
            fired.set()
            onTimeout()
            drained.closeIfStalled(after: grace, closeSession)
        }
        var succeeded = true
        for future in futures where (try? await future.get()) == nil { succeeded = false }
        watchdog.cancel()
        return succeeded && !fired.isSet
    }
}

/// Journal walks charge every path. Recovery keeps only selected entries between pages.
/// Citadel awaits each call in sequence. Only cancellation or a deadline can race delivery.
private actor TransferDirectoryPages {
    enum Consumer: Sendable {
        case journal(@Sendable ([RemoteEntry]) async throws -> Void)
        case recovery(Set<Data>)
    }

    /// Keep a consumer's error out of the transport's error mapping and socket retirement logic.
    struct Rejection: Error { let cause: Error }
    private let prefix: String
    private let reads: Int
    private let timing: FolderTransferTiming?
    private var consumer: Consumer?
    private(set) var selected: [Data: RemoteEntry] = [:]
    private var retained = 0
    private var delivered = false
    private var delivering = false
    private var stopWaiter: CheckedContinuation<Void, Never>?

    init(path: String, reads: Int, timing: FolderTransferTiming?, consumer: Consumer) {
        self.prefix = RemotePath.childPrefix(of: path)
        self.reads = reads
        self.timing = timing
        self.consumer = consumer
    }

    func accept(_ components: [SFTPPathComponent], on sftp: SFTPClient, progress: DeadlineExtension) async throws {
        try Task.checkCancellation()
        var page = [RemoteEntry]()
        var missingTypes = [Int]()
        for component in components {
            let name = component.filename
            if RemotePath.isDotName(name) { continue }
            guard RemotePath.isSingleName(name), !name.utf8.contains(0) else { throw RemoteFileError.invalidPath }
            let bytes = name.utf8.count
            guard bytes <= SFTPRemoteFileService.directoryNameLimit else { throw RemoteFileError.listingTooLarge }
            retained += prefix.utf8.count + 2 * bytes
            guard retained <= SFTPRemoteFileService.walkMetadataLimit else { throw RemoteFileError.listingTooLarge }
            let kind = SFTPRemoteFileService.entryKind(component.attributes)
            if kind == nil { missingTypes.append(page.count) }
            page.append(RemoteEntry(name: name, path: prefix + name, kind: kind ?? .other, size: component.attributes.size,
                                    modifiedAt: component.attributes.accessModificationTime?.modificationTime))
            // OpenSSH usually sends up to 100 names. Bound the journal batch on other servers too.
            if page.count == 128 {
                try await deliver(&page, missingTypes: missingTypes, on: sftp, progress: progress)
                page.removeAll(keepingCapacity: true)
                missingTypes.removeAll(keepingCapacity: true)
            }
        }
        // An empty first page still shows that the folder has opened. It has only "." and "..", or nothing.
        if !page.isEmpty || !delivered { try await deliver(&page, missingTypes: missingTypes, on: sftp, progress: progress) }
    }

    private func deliver(_ page: inout [RemoteEntry], missingTypes: [Int], on sftp: SFTPClient, progress: DeadlineExtension) async throws {
        // LSTAT does not follow a final link. Use the channel already holding this listing and
        // drain every issued request, even if one fails or the caller leaves during the lookup.
        delivered = true
        if !missingTypes.isEmpty { timing?.omitsTypes = true }
        let window = max(1, reads)
        for start in stride(from: 0, to: missingTypes.count, by: window) {
            try Task.checkCancellation()
            let indices = missingTypes[start...].prefix(window)
            let requests = indices.map { sftp.sendLinkAttributes(at: page[$0].path) }
            let replies = try await EventLoopFuture.whenAllComplete(requests, on: requests[0].eventLoop).get()
            try Task.checkCancellation()
            for (index, result) in zip(indices, replies) {
                guard let kind = SFTPRemoteFileService.entryKind(try result.get()) else {
                    throw RemoteFileError.operationFailed("The server didn’t identify the type of an item in this folder.")
                }
                // Only supply the kind. Keep the original listing version for replay and leave
                // an unknown length to the worker's checked size lookup before a download.
                let listed = page[index]
                page[index] = RemoteEntry(name: listed.name, path: listed.path, kind: kind,
                                          size: listed.size, modifiedAt: listed.modifiedAt)
            }
            progress.record()
        }
        try Task.checkCancellation()
        guard let consumer else { throw CancellationError() }
        switch consumer {
        case .journal(let receive):
            // Only an active consumer can still touch the journal. Cancellation need not wait here
            // for a pending LSTAT, which drains under the shared channel's existing deadline.
            delivering = true
            defer { delivering = false; stopWaiter?.resume(); stopWaiter = nil }
            do { try await receive(page) } catch { throw Rejection(cause: error) }
        case .recovery(let wanted):
            // The full page and all earlier matches fit together before this point. Only release
            // discarded paths after validating every entry, including its type. Use byte keys.
            for entry in page {
                guard let index = wanted.firstIndex(of: Data(entry.name.utf8)) else {
                    retained -= entry.nameBytes
                    continue
                }
                guard selected.updateValue(entry, forKey: wanted[index]) == nil else {
                    throw FolderTransferFailure.conflict
                }
            }
        }
        try Task.checkCancellation()
        progress.record()
    }

    func stop() async {
        consumer = nil
        if delivering { await withCheckedContinuation { stopWaiter = $0 } }
    }
}

/// Maps a listing's batches to entries as they arrive, and keeps them.
///
/// The server chooses every byte kept here: each name, and the folder's path that goes in front of
/// each one. So one name may not exceed `nameLimit`, and the names and paths together may not
/// exceed `retainedLimit`; past either, the listing fails rather than growing.
final class CollectedEntries: @unchecked Sendable {
    private let lock = NSLock()
    private let nameLimit: Int, retainedLimit: Int
    private var collected: [RemoteEntry] = []
    private var prefix: String?
    private var retained = 0
    init(nameLimit: Int, retainedLimit: Int) { self.nameLimit = nameLimit; self.retainedLimit = retainedLimit }
    var entries: [RemoteEntry] { lock.lock(); defer { lock.unlock() }; return collected }
    /// Returns everything so far. Batches arrive one at a time, in the order the server gave them.
    func add(_ components: [SFTPPathComponent], in canonical: String) throws -> [RemoteEntry] {
        lock.lock(); defer { lock.unlock() }
        let prefix = self.prefix ?? RemotePath.childPrefix(of: canonical)
        self.prefix = prefix
        let prefixBytes = prefix.utf8.count
        for component in components where component.filename != "." && component.filename != ".." {
            let nameBytes = component.filename.utf8.count
            guard nameBytes <= nameLimit else { throw RemoteFileError.listingTooLarge }
            // Counted before the path is built, so that an oversized one is never allocated.
            retained += 2 * nameBytes + prefixBytes
            guard retained <= retainedLimit else { throw RemoteFileError.listingTooLarge }
            collected.append(SFTPRemoteFileService.entry(name: component.filename, path: prefix + component.filename, attributes: component.attributes))
        }
        return collected
    }
}

public struct TransportMetrics: Sendable {
    public fileprivate(set) var serverSideCopies = 0
    public fileprivate(set) var serverSearchAttempts = 0
    public fileprivate(set) var serverSearchOperations = 0
    public fileprivate(set) var connections = 0
    public fileprivate(set) var sftpChannels = 0
    public fileprivate(set) var directoryOperations = 0
    public fileprivate(set) var fileOperations = 0
    public fileprivate(set) var readRequests = 0
    public fileprivate(set) var bytesReceived = 0
    /// File bytes a server has confirmed writing, across uploads and copies.
    public fileprivate(set) var bytesSent = 0
    /// Uploads given their name by a hard link, which refuses a taken name in one step.
    public fileprivate(set) var linkedPublishes = 0
    public fileprivate(set) var lastConnectionSeconds: TimeInterval = 0
    /// The read window the last download began with, the largest it reached, and the reads it had in flight on
    /// average when one returned.
    public fileprivate(set) var lastTransferStartWindow = 0
    public fileprivate(set) var lastTransferPeakWindow = 0
    public fileprivate(set) var lastTransferMeanInFlight: Double = 0
    /// The most files, and bytes of reads, the last snapshot batch had in flight at once.
    public fileprivate(set) var lastBatchPeakFiles = 0
    public fileprivate(set) var lastBatchPeakBytes = 0
    /// Transfers that borrowed browsing's channel on a server allowing one. See `lendForeground`.
    public fileprivate(set) var foregroundLoans = 0
}

/// Saves a folder's files over one SFTP channel of their own, several at a time. See `SnapshotTransferBatch`.
protocol SnapshotBatchDownloading: RemoteFileService {
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                              batch: SnapshotTransferBatch, overlapped: Bool, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) async
}

/// Uploads a queue's files over one SFTP channel of their own, and reads its copies over one of their own on
/// the server they come from. See `SnapshotTransferBatch`.
protocol BatchedTransferring: RemoteFileUploading, RemoteFileStreaming {
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource, batch: SnapshotTransferBatch?,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
    func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                    expecting version: TransferSourceVersion, batch: SnapshotTransferBatch?,
                    consume: @escaping @Sendable (Data) async throws -> Void) async throws
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) async
}

/// Only these transports isolate a stop on either side of an overlapping batch and honour
/// UploadRequest.overlapLimit before any destination mutation.
protocol OverlappedRemoteFileUploading: AnyObject, BatchedTransferring {
    var supportsMultipleTransferHosts: Bool { get }
}

/// Only before a partial has been opened or changed. It is safe to try the file by itself.
struct TransferNeedsOwnSlot: Error {
    let size: UInt64
}

/// Only a definite refusal of OPEN before any destination has been opened.
struct CopyOpenRefused: Error {
    struct Source: Sendable {
        let version: TransferSourceVersion
        let stagedDigest: SHA256.Digest?
    }
    let source: Source
    let failure: Error

    init(version: TransferSourceVersion, failure: Error, prepared: Data? = nil) {
        // An absent or coarse timestamp cannot distinguish same-length rewrites.
        // Hash only on refusal, without retaining the payload while queued.
        source = Source(version: version, stagedDigest: prepared.map { SHA256.hash(data: $0) })
        self.failure = failure
    }
}

/// One per bounded writer batch. Hard links can proceed together, but a server that
/// refuses them may implement RENAME by replacing an existing file. No peer may publish
/// between the fallback's occupant check and rename. Waiting remains cancellable.
actor UploadPublicationGate {
    private struct Waiter {
        let exclusive: Bool
        let turn: FirstOutcome<Void>
    }
    private var users = 0
    private var renaming = false
    private var waiters: [Waiter] = []
    /// Test observations for queue admission and a withheld RENAME reply.
    var waiterCount: Int { waiters.count }
    @TaskLocal static var willRename: (@Sendable () -> Void)?
    @TaskLocal static var willLink: (@Sendable () -> Void)?
    @TaskLocal static var willCheckNames: (@Sendable () throws -> Void)?

    func perform<T: Sendable>(exclusive: Bool, activity: TransferActivity = .ignored,
                              _ operation: @Sendable (_ waited: Bool) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let waited = !waiters.isEmpty || renaming || (exclusive && users > 0)
        if waited {
            // Only this wait is local queue time. Resume before the folder
            // recheck, occupant lookup and publication, even on cancellation.
            guard activity.setQueued?(true) != false else { throw RemoteFileError.timedOut }
            defer { _ = activity.setQueued?(false) }
            let turn = FirstOutcome<Void>()
            waiters.append(Waiter(exclusive: exclusive, turn: turn))
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { turn.install($0) }
                } onCancel: { turn.resolve(.failure(CancellationError())) }
            } catch {
                waiters.removeAll { $0.turn === turn }
                admitWaiters()
                throw error
            }
        } else {
            users += 1
            renaming = exclusive
        }
        // A grant can win the race with cancellation. Return the reservation
        // in that case too, before any request goes to the server.
        defer {
            users -= 1
            if users == 0 { renaming = false }
            admitWaiters()
        }
        try Task.checkCancellation()
        return try await operation(waited)
    }

    /// Reserve in arrival order, admitting consecutive hard links together.
    /// A later link cannot keep an earlier fallback rename waiting.
    private func admitWaiters() {
        while let first = waiters.first, !renaming, !first.exclusive || users == 0 {
            waiters.removeFirst()
            if first.turn.resolve(.success(())) {
                users += 1
                renaming = first.exclusive
            }
        }
    }
}

/// Waiters for one channel's OPEN or CLOSE. Only the service actor touches
/// the collection. A caller can withdraw through its own FirstOutcome without
/// cancelling the shared operation or losing another file's slot.
private final class PendingTransferChannel {
    var queueObservers = [ObjectIdentifier: @Sendable (Bool) -> Void]()
    var queuedLoan: ForegroundLoan? {
        didSet { for observe in queueObservers.values { observe(queuedLoan != nil) } }
    }
    var admission: TransferAdmission<ContinuousClock>?
    var unclaimed: UUID?
    var waiters = [UUID: FirstOutcome<Void>]()
    func join(_ id: UUID) -> FirstOutcome<Void> {
        unclaimed = nil
        let waiter = FirstOutcome<Void>()
        waiters[id] = waiter
        return waiter
    }
    func finish() {
        unclaimed = nil
        // For OPEN the opening task itself supplies the result, including errors.
        for waiter in waiters.values { waiter.resolve(.success(())) }
        waiters.removeAll()
    }
}

/// The files of one offline folder share an SFTP channel, opened by the first of them and closed by
/// `endSnapshotBatch`. Each file still sends every request it sent on a channel of its own, in the same order
/// and judged the same way; what it saves is the channel's open, subsystem, version and close, four of about
/// nine round trips. Files may overlap on it. One that fails closes only its own handle, so those beside it
/// finish and the folder reports what a save of one file at a time would have.
final class SnapshotTransferBatch: @unchecked Sendable {
    let publication: UploadPublicationGate?
    var overlappingTransfers: Bool { publication != nil }
    fileprivate let waitForChannelClose: Bool
    init(overlappingTransfers: Bool = false, waitForChannelClose: Bool = false) {
        publication = overlappingTransfers ? UploadPublicationGate() : nil
        self.waitForChannelClose = waitForChannelClose
    }
    // Actor-isolated to SFTPRemoteFileService.
    fileprivate var session: LiveSession?
    fileprivate var openingID = UUID()
    fileprivate var opening: Task<SFTPClient, Error>?
    fileprivate var retiring: PendingTransferChannel?
    fileprivate var pendingOpen: PendingTransferChannel?
    fileprivate var control = SFTPChannelControl()
    fileprivate var ended = false
    /// Browsing's slot, when this batch's channel borrowed it, and the files using or waiting for the channel.
    fileprivate var loan: ForegroundLoan?
    fileprivate var users = 0
    /// The read window the download queue's last file settled at on `session`, for its next file to start at.
    var settledWindow: Int?
    /// Veto further speculative downloads as soon as a check fails. Its owner
    /// still holds the slot, byte reservation and deadline through reply drain.
    let downloadCheckFailed = LockedFlag()
    private let lock = NSLock()
    private var files = 0, bytes = 0, mostFiles = 0, mostBytes = 0, failing = 0
    deinit { Self.close(control, opening: opening) }

    /// A folder may widen again once the files whose checks failed have settled.
    var drainsFailedCheck: Bool { lock.lock(); defer { lock.unlock() }; return failing > 0 }
    func fileCheck() -> LockedFlag {
        LockedFlag { [weak self] in
            guard let self else { return }
            downloadCheckFailed.set()
            count(failing: 1)
        }
    }
    func settled(_ check: LockedFlag) { if check.retire() { count(failing: -1) } }
    private func count(failing change: Int) { lock.lock(); failing += change; lock.unlock() }

    var peakFiles: Int { lock.lock(); defer { lock.unlock() }; return mostFiles }
    var peakBytes: Int { lock.lock(); defer { lock.unlock() }; return mostBytes }
    func fileStarted() { lock.lock(); files += 1; mostFiles = max(mostFiles, files); heard += 1; lock.unlock() }
    func fileEnded() { lock.lock(); files -= 1; heard += 1; lock.unlock() }
    func requested(_ amount: Int) { lock.lock(); bytes += amount; mostBytes = max(mostBytes, bytes); lock.unlock() }
    func answered(_ amount: Int) { lock.lock(); bytes -= amount; lock.unlock() }

    /// The download queue's files side by side on the channel: whether each is stopping, and what restarts its
    /// idle deadline. `arrivals` rises whenever the server answers one of them, so standing still means silence.
    private var sharers: [UUID: (stopping: Bool, received: @Sendable (Int) -> Void)] = [:]
    private var heard = 0
    var arrivals: Int { lock.withLock { heard } }
    func share(_ id: UUID, received: @escaping @Sendable (Int) -> Void = { _ in }) {
        lock.withLock { sharers[id] = (sharers[id]?.stopping ?? false, received) }
    }
    func leave(_ id: UUID) { lock.withLock { _ = sharers.removeValue(forKey: id) } }
    /// Marks a file as stopping. Returns whether another is staying, and so needs the channel.
    func stop(_ id: UUID) -> Bool {
        lock.withLock { sharers[id]?.stopping = true; return sharers.contains { $0.key != id && !$0.value.stopping } }
    }
    func received(_ bytes: Int) {
        let all = lock.withLock { heard += 1; return sharers.values.map(\.received) }
        for received in all { received(bytes) }
    }

    /// Closes the channel, including one still opening, so that the next file opens another.
    fileprivate func retire() {
        Self.close(control, opening: opening)
        openingID = UUID()
        session = nil; opening = nil; pendingOpen = nil; control = SFTPChannelControl(); loan = nil; settledWindow = nil
    }
    private static func close(_ control: SFTPChannelControl, opening: Task<SFTPClient, Error>?) {
        control.close()
        guard !control.hasClient, let opening else { return }
        Task { if let client = try? await opening.value { control.install(client) } }
    }
}

private struct WindowSample {
    var settled: Int?
    private(set) var peak = 0
    private var inFlightTotal = 0, samples = 0
    var meanInFlight: Double { samples == 0 ? 0 : Double(inFlightTotal) / Double(samples) }
    mutating func add(window: Int, inFlight: Int) { peak = max(peak, window); inFlightTotal += inFlight; samples += 1 }
}

private final class LiveSession: @unchecked Sendable {
    let profile: ConnectionProfile
    let client: SSHClient
    let control: SocketControl
    let bastion: SSHClient?
    let arrivals: ConnectionArrivals
    var isOpen: Bool { !control.isCancelled && client.isConnected }
    /// A connection opened in place of this one, at most once a minute, so that a poor link can't cause a run of logins.
    private var replacementOpened: ContinuousClock.Instant?
    func mayBeReplaced() -> Bool {
        let now = ContinuousClock.now
        if let replacementOpened, replacementOpened.duration(to: now) < .seconds(60) { return false }
        replacementOpened = now
        return true
    }
    // Actor-isolated to SFTPRemoteFileService; closing the SSH socket also closes these channels.
    var sftp: [SFTPChannelRole: SharedSFTPChannel] = [:]
    /// A private folder walk waits on its own directory channel outside the request deadline.
    weak var retiredDirectory: SharedSFTPChannel?
    /// Several failed descriptions can retire successive channels while peers still hold them.
    var retiredForeground: [SharedSFTPChannel] = []
    var metadataReplacements: PendingTransferChannel?
    var openingSFTP: [SFTPChannelRole: Task<SharedSFTPChannel, Error>] = [:]
    var walkUsesForeground = false
    var walkReclamation: Task<Void, Never>?
    var serverSearchUnavailable = false
    var serverCopyDataUnavailable = false
    /// Operations using or opening the shared channels, and the slot browsing has lent a transfer, if any.
    var foregroundUsers = 0
    var foregroundLoan: ForegroundLoan?
    weak var pendingFolderOpen: PendingTransferChannel?
    /// Set once browsing has had to lend its slot: the server allows one channel.
    var lendsForeground = false
    /// Dedicated channels the server may still count: the search helper's, and transfers'.
    let helperChannels = OpenChannels()
    let transferChannels = OpenChannels()
    /// Browsing's and the walk's channels, open or closing.
    let sharedChannels = OpenChannels()
    /// Whether a channel of this connection's closed within `allowance`, or, when browsing replaces its channel,
    /// whether the one it replaces (or a walk's) is still closing. See `retryingRefusal`.
    func mayStillHoldASlot(within allowance: Duration, replacingShared: Bool) -> Bool {
        if replacingShared, sharedChannels.count > 0 { return true }
        let now = ContinuousClock.now
        return [sharedChannels, helperChannels, transferChannels].contains { $0.lastClosed.map { $0.duration(to: now) < allowance } ?? false }
    }
    /// What the trust store accepted while this connection was set up.
    let destinationKey: VerifiedHostKey
    let jumpHostKey: VerifiedHostKey?
    /// What each hop's key exchange agreed while this connection was set up, and at any re-key since.
    let destinationExchange: AgreedKeyExchange
    let jumpExchange: AgreedKeyExchange?
    var keyExchange: ConnectionKeyExchange? {
        guard let destination = destinationExchange.value else { return nil }
        guard let jumpExchange else { return ConnectionKeyExchange(destination: destination) }
        guard let jump = jumpExchange.value else { return nil }
        return ConnectionKeyExchange(destination: destination, jumpHost: jump)
    }
    /// The keys this connection's bytes come through, or nil if either was not recorded.
    var hostKeys: ServerHostKeys? {
        guard let destination = destinationKey.value else { return nil }
        guard let jumpHostKey else { return ServerHostKeys(destination: destination) }
        guard let jump = jumpHostKey.value else { return nil }
        return ServerHostKeys(destination: destination, jumpHost: jump)
    }
    init(profile: ConnectionProfile, client: SSHClient, control: SocketControl, bastion: SSHClient? = nil, arrivals: ConnectionArrivals,
         destinationKey: VerifiedHostKey, jumpHostKey: VerifiedHostKey?,
         destinationExchange: AgreedKeyExchange = AgreedKeyExchange(), jumpExchange: AgreedKeyExchange? = nil) {
        self.destinationExchange = destinationExchange; self.jumpExchange = jumpExchange
        self.profile = profile; self.client = client; self.control = control; self.bastion = bastion; self.arrivals = arrivals
        self.destinationKey = destinationKey; self.jumpHostKey = jumpHostKey
    }
}

/// A walk over many folders has a channel of its own. OpenSSH runs one server process per channel,
/// answering in turn, so this keeps a folder someone taps from queueing behind the walk's listings,
/// and a stalled walk from retiring the channel everything else is using.
private enum SFTPChannelRole: Hashable, Sendable { case foreground, walk }

/// One of the session's reusable SFTP channels. Mutable state is actor-isolated to SFTPRemoteFileService.
private final class SharedSFTPChannel: @unchecked Sendable {
    let client: SFTPClient
    let role: SFTPChannelRole
    /// Set from a deadline outside the actor, before the timeout is reported.
    let closing = LockedFlag()
    var users = 0
    var retired = false
    var replacements: PendingTransferChannel?
    var holdsSlot: Bool { users > 0 && client.isActive && !closing.isSet }
    var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private let closeLock = NSLock()
    private var closeTask: Task<Void, Never>?
    init(client: SFTPClient, role: SFTPChannelRole) { self.client = client; self.role = role }
    @discardableResult func close() -> Task<Void, Never> {
        closeLock.lock(); defer { closeLock.unlock() }
        if let closeTask { return closeTask }
        let client = client
        let task = Task { try? await client.close(); return () }
        closeTask = task
        return task
    }
}

/// Browsing's session slot, lent to a transfer on a server allowing one channel. Actor-isolated to
/// SFTPRemoteFileService. See `lendForeground`.
private final class ForegroundLoan: @unchecked Sendable {
    /// Work waiting for the slot to come back; browsing's is counted in as it returns.
    var waiters: [UUID: (CheckedContinuation<Bool, Error>, admitted: Bool)] = [:]
    /// The borrower, waiting for foreground work under way to finish.
    var drained: CheckedContinuation<Void, Never>?
    /// Set by a borrower that can give the slot back early, between its own operations.
    weak var borrower: SnapshotTransferBatch?
    var ended = false
}

/// Called when the server refuses a transfer's channel, before the connection decides how to make room, with
/// browsing's channels that are open or closing. A test uses it to handle the refusal only once a retired
/// browsing channel has closed, as a loaded host may. Nil outside tests.
enum TransferChannelRefusal {
    @TaskLocal static var observer: (@Sendable (_ browsing: OpenChannels) async -> Void)?
}

/// A synchronous test observation between selecting and joining an upload
/// channel. It must not yield the service actor during that decision.
enum TransferChannelAdmission {
    @TaskLocal static var observer: (@Sendable (SnapshotTransferBatch) -> Void)?
}

/// The queue and the writer share this for one attempt only. The failure
/// snapshot comes from the original handle, before anybody reopens the path.
final class UploadHandleState: Sendable {
    struct Closed: Sendable {
        let version: TransferSourceVersion
        let start: UInt64
        let submitted: UInt64
        let attributes: SFTPFileAttributes
    }
    private enum Phase: Sendable { case idle, notifying, stopped, closed(Closed) }
    private let phase = OSAllocatedUnfairLock(initialState: Phase.idle)

    var closed: Closed? {
        phase.withLock { if case .closed(let item) = $0 { return item } else { return nil } }
    }

    /// Cancelling the last user normally retires the channel. During the
    /// synchronous start notification, let this worker stop before WRITE
    /// and collect its own handle attributes while the channel is still open.
    func stopDuringStart() -> Bool {
        phase.withLock {
            guard case .notifying = $0 else { return false }
            $0 = .stopped
            return true
        }
    }
    func notifyStart(_ version: TransferSourceVersion, offset: UInt64, to started: UploadStartHandler) async throws {
        phase.withLock { $0 = .notifying }
        await started(version, offset)
        try phase.withLock { state in
            if case .stopped = state { throw CancellationError() }
            state = .idle
        }
    }

    func closeAfterFailure(_ file: SFTPFile, version: TransferSourceVersion, start: UInt64, submitted: UInt64) async {
        guard file.isActive else { return }
        let observed = file.sendReadAttributes(), closing = file.sendClose()
        let attributes = try? await observed.get()
        let acknowledged: Void? = try? await closing.get()
        guard let attributes, acknowledged != nil else { return }
        phase.withLock { $0 = .closed(Closed(version: version, start: start, submitted: submitted, attributes: attributes)) }
    }
}

/// Tests can stop between restoration and a subsequent destructive request.
enum UploadCleanupProbe: Sendable {
    case linkedBackup, checkedBackups
    @TaskLocal static var observer: (@Sendable (UploadCleanupProbe) async -> Void)?
}

/// Only the source read before destination creation may report a retryable refusal.
enum CopyHandleAdmission {
    @TaskLocal static var preparing: String?
    // Test barriers after the server replies and before releasing either handle.
    case sourceOpened, sourceRefused, destinationOpened, destinationRefused
    @TaskLocal static var observer: (@Sendable (_ name: String, _ event: CopyHandleAdmission) async -> Void)?
}

/// Test barriers on either side of acquiring a shared channel after a grant.
enum ForegroundAdmission {
    @TaskLocal static var observer: (@Sendable (_ acquired: Bool) async -> Void)?
}

/// The same for browsing's own channel, with the search helper's channels that are open or closing.
enum BrowsingChannelRefusal {
    @TaskLocal static var observer: (@Sendable (_ helpers: OpenChannels) async -> Void)?
}

/// Channels that the server may still count against its session limit: open, or closing but not yet closed.
final class OpenChannels: @unchecked Sendable {
    private let lock = NSLock()
    private var futures: [ObjectIdentifier: EventLoopFuture<Void>] = [:]
    private var closedAt: ContinuousClock.Instant?
    var count: Int { lock.withLock { futures.count } }
    /// When one of these channels last closed.
    var lastClosed: ContinuousClock.Instant? { lock.withLock { closedAt } }

    func add(_ closed: EventLoopFuture<Void>) {
        let id = ObjectIdentifier(closed)
        lock.withLock { futures[id] = closed }
        closed.whenComplete { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { _ = self.futures.removeValue(forKey: id); self.closedAt = .now }
        }
    }

    /// Waits for every channel tracked now to close. False if some were still open when the time ran out.
    func closed(within limit: Duration) async -> Bool {
        let pending = lock.withLock { Array(futures.values) }
        guard let loop = pending.first?.eventLoop else { return true }
        let all = EventLoopFuture.andAllComplete(pending, on: loop)
        let outcome = FirstOutcome<Bool>()
        let timer = Task { try? await Task.sleep(for: limit); outcome.resolve(.success(false)) }
        // Resolved before the timer is cancelled, which ends its sleep and would report false.
        all.whenComplete { _ in outcome.resolve(.success(true)); timer.cancel() }
        return (try? await withCheckedThrowingContinuation { outcome.install($0) }) ?? false
    }
}

extension RemoteFileVersion {
    init?(attributes: SFTPFileAttributes) {
        self.init(size: attributes.size, modifiedAt: attributes.accessModificationTime?.modificationTime)
    }
}

struct TrustValidator: NIOSSHClientServerAuthenticationDelegate {
    let store: HostTrustStore
    let endpoint: HostEndpoint
    /// Told the key the store accepted, so the connection knows which key its bytes came through.
    var verified: VerifiedHostKey? = nil
    var expected: HostKeyDetails? = nil
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        // The event loop receives a promise immediately. Key lookup never blocks it,
        // and unknown/changed keys fail before NIOSSH can offer user authentication.
        verified?.beginVerification()
        validationCompletePromise.completeWithTask {
            let accepted = try await store.validate(endpoint: endpoint, publicKey: hostKey)
            if let expected, accepted != expected {
                throw HostTrustError.changed(endpoint: endpoint, previous: expected, current: accepted)
            }
            verified?.record(accepted)
        }
    }
}

/// The host key one end of a connection was authenticated with. What is trusted can change while
/// the connection stays open; this cannot. A key exchange later presenting a different key, even
/// one trusted by then, leaves the connection with no key it can name.
final class VerifiedHostKey: @unchecked Sendable {
    private let lock = NSLock()
    private var key: HostKeyDetails?
    private var conflicting = false
    private var checking = false
    func beginVerification() { lock.withLock { checking = true } }
    /// Only consulted during login, for the hop currently being opened.
    var stage: ConnectionStage {
        lock.withLock { key != nil ? .authenticating : checking ? .hostKeyVerification : .connecting }
    }
    var value: HostKeyDetails? { lock.withLock { conflicting ? nil : key } }
    func record(_ accepted: HostKeyDetails) {
        lock.withLock {
            if let key { conflicting = conflicting || key != accepted } else { key = accepted }
        }
    }
}

/// When anything last arrived from a server, on any of its channels. A jump host's own replies don't count: this
/// watches the connection inside, to the server itself.
final class ConnectionArrivals: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = NIOAny
    private let lock = NSLock()
    private var channel: Channel?
    private var opened = ContinuousClock.now
    private var last: ContinuousClock.Instant?
    private var setUpTime = Duration.zero
    /// How long the connection took to open and sign in: several round trips.
    var setUp: Duration { lock.withLock { setUpTime } }

    /// On the channel's event loop, before anything has arrived.
    func watch(_ channel: Channel) {
        lock.withLock { self.channel = channel; opened = .now }
        try? channel.pipeline.syncOperations.addHandler(self, position: .first)
    }
    func connected() { lock.withLock { setUpTime = opened.duration(to: .now) } }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        lock.withLock { last = .now }
        context.fireChannelRead(data)
    }
    /// False if nothing was ever seen to arrive, which a connection that signed in rules out.
    func areSilent(since start: ContinuousClock.Instant) -> Bool { lock.withLock { last.map { $0 < start } ?? false } }
    func heard(since start: ContinuousClock.Instant) -> Bool { lock.withLock { last.map { $0 >= start } ?? false } }
    /// The SSH server answers this itself, whatever its SFTP process or disk is doing.
    func askForSignOfLife() {
        guard let channel = lock.withLock({ channel }) else { return }
        channel.eventLoop.execute { try? channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self).sendKeepAlive() }
    }
}

final class SocketControl: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [Channel] = []
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func install(_ channel: Channel) {
        lock.lock()
        let shouldClose = cancelled
        if !shouldClose { channels.append(channel) }
        lock.unlock()
        if shouldClose { channel.close(promise: nil) }
    }
    func close() {
        lock.lock()
        cancelled = true
        let old = channels
        channels.removeAll()
        lock.unlock()
        for channel in old.reversed() { channel.close(promise: nil) }
    }
}

/// A connection being opened, and the number of requests waiting for it. It is given up when the last of them
/// leaves, or for all of them at once by `abandon()`.
private final class ConnectionAttempt: @unchecked Sendable {
    let profile: ConnectionProfile
    let connecting: Task<LiveSession, Error>
    let progress: SFTPRemoteFileService.ListingProgress
    let started = Date()
    let arrivals: ConnectionArrivals
    let input: SignInTime
    /// The connection this one takes the place of if it stays silent until this one is ready.
    let replacing: (session: LiveSession, since: ContinuousClock.Instant)?
    private let control: SocketControl
    private let lock = NSLock()
    private var waiters = 1
    private var finished = false
    private var abandoned = false
    init(profile: ConnectionProfile, control: SocketControl, connecting: Task<LiveSession, Error>, arrivals: ConnectionArrivals,
         input: SignInTime, progress: SFTPRemoteFileService.ListingProgress,
         replacing: (session: LiveSession, since: ContinuousClock.Instant)?) {
        self.input = input
        self.progress = progress
        self.profile = profile; self.control = control; self.connecting = connecting; self.arrivals = arrivals; self.replacing = replacing
    }
    var waiterCount: Int { lock.withLock { waiters } }
    /// False once it has been given up. The caller then needs an attempt of its own.
    func join() -> Bool {
        lock.withLock {
            if !abandoned { waiters += 1 }
            return !abandoned
        }
    }
    func leave() { giveUp { waiters -= 1; return waiters == 0 } }
    func abandon() { giveUp { true } }
    /// False if it was given up first. Afterwards, neither `leave` nor `abandon` closes the connection.
    func finish() -> Bool {
        lock.withLock {
            finished = !abandoned
            return finished
        }
    }
    private func giveUp(if condition: () -> Bool) {
        let ends = lock.withLock {
            guard condition(), !finished, !abandoned else { return false }
            abandoned = true
            return true
        }
        if ends { connecting.cancel(); control.close() }
    }
}

/// A stopped file may force its socket closed only while this connection
/// continuously owes it replies. A late file CLOSE after the other leg drains
/// starts a fresh wait. Once the channel closes, its generation is finished.
final class TransferReplies: @unchecked Sendable {
    private let lock = NSLock()
    private let socket: SocketControl
    private let grace: Duration
    private var pending = 0
    private var drain: FirstOutcome<Void>?
    private var stopped = false, closed = false
    private var watchdog: Task<Void, Never>?

    init(socket: SocketControl, grace: Duration) {
        self.socket = socket
        self.grace = grace
    }

    func request(started: Bool) {
        let ready = lock.withLock { () -> FirstOutcome<Void>? in
            pending += started ? 1 : -1
            if stopped { updateWatchdog() }
            guard pending == 0, let waiting = drain else { return nil }
            drain = nil
            return waiting
        }
        ready?.resolve(.success(()))
    }

    /// Once the file has stopped submitting requests, keep its slot and original idle deadline
    /// until all its own replies arrive or the channel fails them. A rejected prerequisite
    /// can leave several later probes in flight. Their results cannot replace the file's result.
    func settling<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        let result: Result<T, Error>
        do { result = .success(try await operation()) }
        catch { result = .failure(error) }
        let waiting = lock.withLock { () -> FirstOutcome<Void>? in
            guard pending > 0 else { return nil }
            let waiter = FirstOutcome<Void>()
            drain = waiter
            return waiter
        }
        if let waiting { try await withCheckedThrowingContinuation { waiting.install($0) } }
        return try result.get()
    }

    var isDraining: Bool { lock.withLock { drain != nil } }

    func stop() {
        lock.withLock { stopped = true; updateWatchdog() }
    }

    func channelClosed() {
        lock.withLock { closed = true; updateWatchdog() }
    }

    private func updateWatchdog() {
        guard !closed, pending > 0 else {
            watchdog?.cancel()
            watchdog = nil
            return
        }
        guard watchdog == nil else { return }
        let deadline = ContinuousClock.now + grace
        watchdog = Task { [socket] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            if !Task.isCancelled { socket.close() }
        }
    }
}

private final class SFTPChannelControl: @unchecked Sendable {
    private let lock = NSLock()
    private var client: SFTPClient?
    private var closing: LockedFlag?
    private var cancelled = false
    var hasInactiveClient: Bool { lock.withLock { client?.isActive == false } }
    var closeFuture: EventLoopFuture<Void>? { lock.withLock { client?.closeFuture } }
    var hasClient: Bool { lock.lock(); defer { lock.unlock() }; return client != nil }
    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    /// `closing` is set synchronously on close, before the asynchronous channel close begins.
    func install(_ client: SFTPClient, closing: LockedFlag? = nil) {
        lock.lock()
        let shouldClose = cancelled
        self.client = client
        self.closing = closing
        lock.unlock()
        if shouldClose { closing?.set(); Task { try? await client.close() } }
    }
    func close() {
        lock.lock()
        cancelled = true
        let old = client
        let closing = closing
        lock.unlock()
        closing?.set()
        if let old { Task { try? await old.close() } }
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var onSet: (@Sendable () -> Void)?
    init(onSet: (@Sendable () -> Void)? = nil) { self.onSet = onSet }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() {
        lock.lock()
        value = true
        let call = onSet
        onSet = nil
        lock.unlock()
        call?()
    }
    /// True if `onSet` has run or is about to. No later `set()` runs it.
    func retire() -> Bool { lock.lock(); defer { lock.unlock() }; onSet = nil; return value }

    /// A channel close needs a reply. Closing the underlying socket fails requests locally.
    func closeIfStalled(after grace: Duration, _ closeSession: @escaping @Sendable () -> Void) {
        Task {
            try? await Task.sleep(for: grace)
            if !isSet { closeSession() }
        }
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ newValue: T) { lock.lock(); stored = newValue; lock.unlock() }
}

/// Grows a transfer's read window to cover what the connection delivers in a round trip, and half as
/// much again so that a faster link shows itself. The shortest latency seen stands for the round trip
/// itself, so requests queueing at a slow link don't count: the window settles at a little over the
/// link's capacity, and browsing over the same connection doesn't wait behind a long queue.
///
/// A transfer may start above its floor. Its window then shrinks as far as the floor if the link carries less
/// than it did.
struct TransferPacing {
    private(set) var window: Int
    /// Whether the window is what the connection was last seen to carry, and not only where it started.
    private(set) var isJudged = false
    private let floor: Int, limit: Int
    private var chunkSize: Int
    mutating func updateChunkSize(_ size: Int) { chunkSize = max(1, size) }
    private var shortestLatency: Duration?
    private var intervalStart: ContinuousClock.Instant?
    private var intervalBytes = 0

    init(window: Int, limit: Int, chunkSize: Int, floor: Int? = nil) {
        self.window = window; self.floor = min(window, floor ?? window); self.limit = max(window, limit); self.chunkSize = chunkSize
    }

    mutating func received(bytes: Int, latency: Duration, at now: ContinuousClock.Instant) {
        guard limit > floor else { return }
        let shortest = min(shortestLatency ?? latency, latency)
        shortestLatency = shortest
        guard let start = intervalStart else { intervalStart = now; return }
        intervalBytes += bytes
        let elapsed = start.duration(to: now)
        guard elapsed >= shortest, elapsed > .zero else { return }
        let deliveredInRoundTrip = Double(intervalBytes) * (shortest / elapsed)
        let wanted = (deliveredInRoundTrip * 1.5 / Double(chunkSize)).rounded(.up)
        window = max(floor, min(limit, wanted >= Double(limit) ? limit : Int(wanted)))
        isJudged = true
        intervalStart = now; intervalBytes = 0
    }
}

/// Shared receive-time bound, independent of the server's initial size hint.
/// Kept internal so controlled chunks can exercise growth and short-read behavior.
enum BoundedPreviewReader {
    static func read(initialSize: UInt64?, limit: Int, window: Int = 8,
                     readChunk: @escaping @Sendable (UInt64, UInt32) async throws -> ByteBuffer) async throws -> (Data, Int) {
        guard limit >= 0, limit < Int.max else { throw RemoteFileError.tooLarge(max(0, limit)) }
        var bytes = Data()
        bytes.reserveCapacity(min(limit, Int(clamping: initialSize ?? 0)))
        let result = try await stream(initialSize: initialSize, limit: limit, window: window, readChunk: readChunk) { chunk in
            bytes.append(contentsOf: chunk.readableBytesView)
        }
        return (bytes, result.requests)
    }

    /// Keeps at most `window` reads in flight so throughput is not capped at one chunk per round
    /// trip, and hands bytes to `consume` strictly in file order. A short read is not EOF: its gap
    /// is queued as soon as it arrives and takes the next free slots, and once a filled gap confirms
    /// the server's maximum read size, later requests use it. Requests never extend more than one
    /// probe byte past `limit`.
    /// `startOffset` continues a transfer whose earlier bytes are already held; offsets, the
    /// limit and the returned byte count are all absolute file positions.
    ///
    /// A known size shapes the requests: they end exactly where the file should, with one probe just
    /// past it, so reading a small file takes one round trip. Growth past the size carries on as without one.
    /// With `windowLimit`, `window` grows towards it for as long as the connection delivers more, and with a
    /// `windowFloor` below `window` it also shrinks towards that. `settledWindow` is the window when the last new
    /// range went out with a whole window in flight, if the connection had been judged by then. The final window
    /// says nothing: the end of a file always shrinks it, because fewer reads are left to ask for.
    static func stream(initialSize: UInt64?, limit: Int, startOffset: Int = 0, chunkSize: Int = 64 * 1024, window: Int = 8, windowLimit: Int? = nil,
                       windowFloor: Int? = nil, failure: LockedFlag? = nil,
                       beforeRead: (@Sendable (UInt64) async -> Void)? = nil,
                       observe: (_ window: Int, _ inFlight: Int) -> Void = { _, _ in },
                       readChunk: @escaping @Sendable (UInt64, UInt32) async throws -> ByteBuffer,
                       consume: (ByteBuffer) async throws -> Void) async throws -> (bytes: Int, requests: Int, settledWindow: Int?) {
        guard limit >= 0, limit < Int.max else { throw RemoteFileError.tooLarge(max(0, limit)) }
        guard startOffset >= 0, startOffset <= limit else { throw RemoteFileError.tooLarge(limit) }
        if let size = initialSize, size > UInt64(limit) { throw RemoteFileError.tooLarge(limit) }
        struct Request { let offset: Int; let amount: Int; let fillsShortRead: Int? }
        struct UnsentRead: Error {}
        let clock = ContinuousClock()
        var pacing = TransferPacing(window: max(1, window), limit: windowLimit ?? max(1, window), chunkSize: max(1, chunkSize), floor: windowFloor)
        var settledWindow: Int?
        return try await withThrowingTaskGroup(of: (Int, ByteBuffer).self) { group in
            var issued: [Int: Request] = [:]
            var order: [Int] = []       // Unconsumed request IDs by ascending offset.
            var received: [Int: ByteBuffer] = [:]
            var waiting: [Int] = []     // Registered gap pieces not yet sent, by ascending offset.
            var nextID = 0, sent = 0, nextOffset = startOffset, inFlight = 0, consumed = startOffset
            var endOfFile = Int.max     // Lowest offset already answered with EOF.
            var chunk = max(1, chunkSize)
            var expectedEnd = initialSize.map { Int(clamping: $0) } // Nil once the file has outgrown it.
            var sentAt: [Int: ContinuousClock.Instant] = [:]
            func register(_ request: Request, at position: Int) -> Int {
                let id = nextID
                nextID += 1
                issued[id] = request
                order.insert(id, at: position)
                return id
            }
            func send(_ id: Int) {
                let request = issued[id]!
                inFlight += 1; sent += 1
                sentAt[id] = clock.now
                group.addTask {
                    let offset = UInt64(request.offset)
                    await beforeRead?(offset)
                    // The group may have stopped before this child first ran.
                    guard !Task.isCancelled else { throw UnsentRead() }
                    return (id, try await readChunk(offset, UInt32(request.amount)))
                }
            }
            // Signal a rejection here, before the group joins the other reads.
            // A child can still fail harmlessly after the reader has accepted EOF.
            func rejected(_ error: Error) -> Error {
                if !Task.isCancelled, !(error is CancellationError) { failure?.set() }
                return error
            }
            while true {
                try Task.checkCancellation()
                // Gaps hold back in-order delivery, so they take free slots before new ranges.
                while inFlight < pacing.window, !waiting.isEmpty { send(waiting.removeFirst()) }
                while inFlight < pacing.window, nextOffset <= limit, nextOffset < endOfFile, nextOffset <= expectedEnd ?? Int.max {
                    var amount = min(chunk, limit - nextOffset + 1)
                    if let expectedEnd, nextOffset < expectedEnd { amount = min(amount, expectedEnd - nextOffset) }
                    send(register(Request(offset: nextOffset, amount: amount, fillsShortRead: nil), at: order.endIndex))
                    nextOffset += amount
                    if pacing.isJudged, inFlight >= pacing.window { settledWindow = pacing.window }
                }
                let reply: (Int, ByteBuffer)?
                do { reply = try await group.next() }
                catch is UnsentRead { throw CancellationError() }
                catch { throw rejected(error) }
                // Every byte through the probe was requested and accepted: only growth gets here.
                guard let (id, buffer) = reply else { throw RemoteFileError.tooLarge(limit) }
                observe(pacing.window, inFlight)
                inFlight -= 1
                let request = issued[id]!
                // Refused on arrival, not when its turn comes: replies wait here for the ones before them, and a
                // server answering each read with far more than was asked could otherwise fill memory meanwhile.
                guard buffer.readableBytes <= request.amount else { throw rejected(RemoteFileError.tooLarge(limit)) }
                received[id] = buffer
                if let started = sentAt.removeValue(forKey: id) {
                    let now = clock.now
                    pacing.received(bytes: buffer.readableBytes, latency: started.duration(to: now), at: now)
                }
                if let end = expectedEnd, request.offset >= end, buffer.readableBytes > 0 { expectedEnd = nil }
                if buffer.readableBytes == 0 {
                    endOfFile = min(endOfFile, request.offset)
                } else if let short = request.fillsShortRead {
                    // A nonempty gap reply proves the earlier short read wasn't EOF.
                    chunk = min(chunk, max(short, 4 * 1024))
                    pacing.updateChunkSize(chunk)
                }
                if buffer.readableBytes > 0, buffer.readableBytes < request.amount {
                    var offset = request.offset + buffer.readableBytes
                    var position = order.firstIndex(of: id)! + 1
                    while offset < request.offset + request.amount {
                        let amount = min(chunk, request.offset + request.amount - offset)
                        waiting.append(register(Request(offset: offset, amount: amount, fillsShortRead: buffer.readableBytes), at: position))
                        offset += amount; position += 1
                    }
                    waiting.sort { issued[$0]!.offset < issued[$1]!.offset }
                }
                while let head = order.first, let buffer = received.removeValue(forKey: head) {
                    order.removeFirst()
                    issued[head] = nil
                    if buffer.readableBytes == 0 {
                        if inFlight > 0 {
                            group.cancelAll()
                            // EOF is final. Join issued reads without using their late data
                            // or errors, and exclude only requests that never went out.
                            while let result = await group.nextResult() {
                                if case .failure(let error) = result, error is UnsentRead { sent -= 1 }
                            }
                        }
                        return (consumed, sent, settledWindow)
                    }
                    guard buffer.readableBytes <= limit - consumed else { throw rejected(RemoteFileError.tooLarge(limit)) }
                    do { try await consume(buffer) }
                    catch { throw rejected(error) }
                    consumed += buffer.readableBytes
                }
            }
        }
    }
}

/// Only display data crosses into the presentation layer. Neither prompts nor
/// answers are part of a connection profile, a transfer record or a diagnostic.
public struct SSHSignInPrompt: Identifiable, Sendable {
    public struct Field: Sendable {
        public let label: String
        public let echo: Bool
    }
    public let id = UUID()
    public let login: UUID
    public let profile: ConnectionProfile
    public let endpoint: HostEndpoint
    public let username: String
    public let isJumpHost: Bool
    public let isPassword: Bool
    public let name: String
    public let instruction: String
    public let fields: [Field]

    init(profile: ConnectionProfile, endpoint: HostEndpoint, username: String, challenge: NIOSSHKeyboardChallenge?, login: UUID = UUID()) {
        self.login = login
        self.profile = profile
        self.endpoint = endpoint
        self.username = Self.safe(username)
        isJumpHost = endpoint == HostEndpoint.jumpHost(of: profile)
        isPassword = challenge == nil
        name = Self.safe(challenge?.name ?? "")
        let lines = (challenge?.instruction ?? "").replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        instruction = Self.safe(lines, multiline: true)
        fields = challenge?.prompts.map { Field(label: Self.safe($0.text), echo: $0.echo) }
            ?? [Field(label: "Account password", echo: false)]
    }

    private static func safe(_ value: String, multiline: Bool = false) -> String {
        let limit = multiline ? 2048 : 512
        var result = String.UnicodeScalarView()
        for scalar in value.unicodeScalars.prefix(limit) {
            if multiline && scalar == "\n" { result.append(scalar); continue }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: result.append("�")
            default: result.append(scalar)
            }
        }
        if value.unicodeScalars.count > limit { result.append("…") }
        return String(result)
    }
}

/// One foreground window shares accepted passwords across browsing, downloads and transfers.
/// A password is checked out to just one login at a time and returned only on success.
/// Clearing also invalidates late UI answers and late authentication successes.
public final class SSHSessionCredentials: @unchecked Sendable {
    public typealias Prompt = @Sendable (SSHSignInPrompt) async throws -> [String]
    private let prompt: Prompt
    private let dismissNotice: @Sendable (UUID) -> Void
    private let loginEnded: @Sendable (UUID) -> Void
    private let lock = NSLock()
    private struct Password {
        let profile: ConnectionProfile
        let keys: ServerHostKeys
        let value: String
    }
    private struct Pending {
        let connection: UUID
        let cancel: @Sendable () -> Void
        // During a handoff either the old or the incoming sheet can still be visible.
        var notices: Set<UUID> = []
        var task: Task<[String], Error>?
        var password: Password?
        let input: SignInTime
    }
    private var attempts: [UUID: Pending] = [:]
    private var passwords: [UUID: Password] = [:]

    public init(dismissNotice: @escaping @Sendable (UUID) -> Void = { _ in },
                loginEnded: @escaping @Sendable (UUID) -> Void = { _ in },
                prompt: @escaping Prompt = { _ in throw RemoteFileError.authenticationFailed }) {
        self.dismissNotice = dismissNotice
        self.loginEnded = loginEnded
        self.prompt = prompt
    }

    public func clear(connection: UUID? = nil) {
        let cleared = lock.withLock {
            if let connection { passwords[connection] = nil } else { passwords.removeAll() }
            let ids = attempts.keys.filter { connection == nil || attempts[$0]?.connection == connection }
            return ids.compactMap { id in attempts.removeValue(forKey: id).map { (id, $0) } }
        }
        for (id, pending) in cleared {
            pending.input.stop()
            pending.task?.cancel()
            if !pending.notices.isEmpty { pending.cancel() }
            pending.notices.forEach(dismissNotice)
            loginEnded(id)
        }
    }

    public func isSigningIn(_ login: UUID) -> Bool { lock.withLock { attempts[login] != nil } }

    func begin(_ connection: UUID, input: SignInTime = .init(), cancel: @escaping @Sendable () -> Void = {}) -> UUID {
        let id = UUID()
        lock.withLock { attempts[id] = Pending(connection: connection, cancel: cancel, input: input) }
        return id
    }

    /// Once the empty response is on its way there is no prompt task left to
    /// cancel. Close only the socket still waiting on this particular notice.
    public func cancelNotice(_ request: SSHSignInPrompt) {
        let pending = lock.withLock { () -> Pending? in
            guard attempts[request.login]?.notices.contains(request.id) == true else { return nil }
            passwords[request.profile.id] = nil
            return attempts.removeValue(forKey: request.login)
        }
        pending?.input.stop()
        pending?.task?.cancel()
        pending?.cancel()
        if pending != nil { loginEnded(request.login) }
    }

    /// Approval is scoped to a single hop. Never display a jump host notice
    /// during the destination handshake.
    func endNotice(_ id: UUID) throws {
        let notices = try lock.withLock { () -> Set<UUID> in
            guard var pending = attempts[id] else { throw CancellationError() }
            let notices = pending.notices
            pending.notices.removeAll()
            pending.input.stop()
            attempts[id] = pending
            return notices
        }
        notices.forEach(dismissNotice)
    }

    func finish(_ id: UUID, success: Bool) {
        let finished = lock.withLock { () -> Pending? in
            guard let pending = attempts.removeValue(forKey: id) else { return nil }
            if !success { passwords[pending.connection] = nil }
            else if let password = pending.password { passwords[pending.connection] = password }
            return pending
        }
        finished?.input.stop()
        finished?.task?.cancel()
        finished?.notices.forEach(dismissNotice)
        if finished != nil { loginEnded(id) }
    }

    func answer(_ request: SSHSignInPrompt, attempt: UUID, keys: ServerHostKeys?) async throws -> [String] {
        let task: Task<[String], Error> = try lock.withLock {
            guard var pending = attempts[attempt], pending.connection == request.profile.id,
                  pending.task == nil else { throw CancellationError() }
            if request.isPassword, let saved = passwords.removeValue(forKey: pending.connection),
               saved.profile == request.profile, saved.keys == keys {
                pending.password = saved
                attempts[attempt] = pending
                return Task { [saved.value] }
            }
            let task = Task { [prompt] in
                try Task.checkCancellation()
                return try await prompt(request)
            }
            pending.task = task
            if request.fields.isEmpty { pending.notices.insert(request.id) }
            pending.input.start()
            attempts[attempt] = pending
            return task
        }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        return try lock.withLock {
            guard var pending = attempts[attempt] else { throw CancellationError() }
            guard result.count == request.fields.count, result.allSatisfy({ $0.utf8.count <= 2048 }) else {
                throw RemoteFileError.authenticationFailed
            }
            if request.isPassword, let keys {
                pending.password = Password(profile: request.profile, keys: keys, value: result[0])
            }
            pending.task = nil
            pending.notices = request.fields.isEmpty ? [request.id] : []
            if pending.notices.isEmpty { pending.input.stop() }
            attempts[attempt] = pending
            return result
        }
    }
}
