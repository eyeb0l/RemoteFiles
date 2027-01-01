import Foundation

public enum ConnectionAuthMethod: String, Codable, Hashable, Sendable {
    case sshKey, password, keyboardInteractive
}

public struct ConnectionProfile: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: ConnectionAuthMethod
    public var identityID: UUID?
    /// Preserve existing key-based cache and offline route names.
    var authenticationScope: String { identityID?.uuidString ?? authMethod.rawValue }
    public var jumpHost: JumpHost?
    public var startingDirectory: String
    /// No longer shown, and never changed how a connection is routed. Kept so that saved profiles keep decoding.
    public var usesTailscale: Bool
    /// Connect only with a post-quantum hybrid key exchange, to the server and to its jump host, and refuse a
    /// server that has none. Absent from connections saved before the option existed.
    public var requiresPostQuantumKeyExchange: Bool
    public init(id: UUID = UUID(), name: String, host: String, port: Int = 22, username: String,
                identityID: UUID? = nil, authMethod: ConnectionAuthMethod = .sshKey, startingDirectory: String = ".", usesTailscale: Bool = false, jumpHost: JumpHost? = nil,
                requiresPostQuantumKeyExchange: Bool = false) {
        self.id = id; self.name = name; self.host = host; self.port = port
        self.username = username; self.authMethod = authMethod
        self.identityID = authMethod == .sshKey ? identityID : nil
        self.startingDirectory = startingDirectory.isEmpty ? "." : startingDirectory
        self.usesTailscale = usesTailscale
        self.jumpHost = jumpHost
        self.requiresPostQuantumKeyExchange = requiresPostQuantumKeyExchange
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        host = try values.decode(String.self, forKey: .host)
        port = try values.decode(Int.self, forKey: .port)
        username = try values.decode(String.self, forKey: .username)
        authMethod = try values.decodeIfPresent(ConnectionAuthMethod.self, forKey: .authMethod) ?? .sshKey
        identityID = authMethod == .sshKey ? try values.decode(UUID.self, forKey: .identityID) : nil
        jumpHost = try values.decodeIfPresent(JumpHost.self, forKey: .jumpHost)
        startingDirectory = try values.decode(String.self, forKey: .startingDirectory)
        usesTailscale = try values.decode(Bool.self, forKey: .usesTailscale)
        requiresPostQuantumKeyExchange = try values.decodeIfPresent(Bool.self, forKey: .requiresPostQuantumKeyExchange) ?? false
    }
}

/// One SSH bastion. The destination hostname is resolved by this server, through direct-tcpip.
/// No passwords or private key material are stored in the profile.
public struct JumpHost: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int
    public var username: String
    public var identityID: UUID
    public init(host: String, port: Int = 22, username: String, identityID: UUID) {
        self.host = host; self.port = port; self.username = username; self.identityID = identityID
    }
}

public extension ConnectionProfile {
    var identityIDs: Set<UUID> { Set([identityID, jumpHost?.identityID].compactMap { $0 }) }
    /// Checked for profiles loaded from disk as well as those typed in the editor.
    var hasValidSSHEndpoints: Bool {
        (authMethod == .sshKey) == (identityID != nil) &&
        Self.validEndpoint(host: host, port: port, username: username) &&
        (jumpHost.map { Self.validEndpoint(host: $0.host, port: $0.port, username: $0.username) } ?? true)
    }
    /// A bare host, never a URL or an SSH destination with an account or port attached.
    /// Accept unbracketed IPv6, including an interface scope for a link-local address.
    static func isValidSSHHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253, !host.contains("\0") else { return false }
        if host.contains(":") {
            let parts = host.split(separator: "%", omittingEmptySubsequences: false)
            guard parts.count == 1 || (parts.count == 2 && !parts[1].isEmpty &&
                parts[1].allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) })) else { return false }
            var address = in6_addr()
            return inet_pton(AF_INET6, String(parts[0]), &address) == 1
        }
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }
    private static func validEndpoint(host: String, port: Int, username: String) -> Bool {
        (1...65535).contains(port) && isValidSSHHost(host) && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !username.contains("\0")
    }
}

/// Identifies the locked key at either hop, so the UI never prompts for the other endpoint's key.
public struct ConnectionIdentityUnlockRequired: LocalizedError, Sendable {
    public let identity: IdentityMetadata
    public var errorDescription: String? { IdentityError.missingPassphrase.localizedDescription }
    public init(identity: IdentityMetadata) { self.identity = identity }
}

public struct Passage: Hashable, Sendable {
    public let query: String, options: SearchQueryOptions
    /// Bounded, display-safe context shown when the result was selected.
    public let snippet: String
    /// Finds the same occurrence again. A PDF result has none: it opens at its page.
    let anchor: PassageAnchor?
}

public struct RemoteEntry: Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case directory, file, symlink, other }
    public var id: String { path }
    /// The bytes of the name and of the path, which holds the name again.
    public var nameBytes: Int { name.utf8.count + path.utf8.count }
    public let name: String
    public let path: String
    public let size: UInt64?
    public let kind: Kind
    /// POSIX permissions, including special bits but never the file type. Absent on older listings.
    public internal(set) var permissions: UInt32?
    public let modifiedAt: Date?
    /// What only a few entries have, kept apart so that a folder's rows stay small to hold and to sort.
    private let rare: Rare?
    /// Present only for a user-tapped document link; rechecked by every reader fetch.
    public var navigationRoot: String? { rare?.navigationRoot }
    /// For saved search results, retain the exact canonical folder used to build the index.
    public var canonicalRoot: String? { rare?.canonicalRoot }
    /// The tapped alias name, retained for exporting the original after canonical resolution.
    public var exportFilename: String? { rare?.exportFilename }
    /// A user-tapped heading link; never part of the remote filesystem path.
    public var headingFragment: String? { rare?.headingFragment }
    /// The display-safe text hit to reveal when opening a search result.
    public var passage: Passage? { rare?.passage }
    public func openingPassage(_ passage: Passage) -> RemoteEntry {
        RemoteEntry(copying: self, headingFragment: nil, openingPage: nil, canonicalRoot: canonicalRoot, passage: passage)
    }
    /// One-based PDF page from a search result, opened once instead of the saved reading position.
    public var openingPage: Int? { rare?.openingPage }
    /// For a symbolic link resolved while listing; nil when it was not resolved.
    public var link: LinkResolution? { rare?.link }
    public init(name: String, path: String, kind: Kind, size: UInt64? = nil, modifiedAt: Date? = nil, navigationRoot: String? = nil,
                exportFilename: String? = nil, link: LinkResolution? = nil, canonicalRoot: String? = nil, permissions: UInt32? = nil) {
        self.name = name; self.path = path; self.kind = kind; self.size = size; self.modifiedAt = modifiedAt
        self.permissions = permissions.map { $0 & 0o7777 }
        rare = Rare(navigationRoot: navigationRoot, canonicalRoot: canonicalRoot, exportFilename: exportFilename,
                    headingFragment: nil, openingPage: nil, link: link)
    }
    public func openingHeading(_ fragment: String) -> RemoteEntry {
        RemoteEntry(copying: self, headingFragment: fragment, openingPage: nil, canonicalRoot: canonicalRoot)
    }
    /// A one-based page; values outside 1...Int32.max are ignored rather than clamped.
    public func openingPage(_ page: Int?) -> RemoteEntry {
        RemoteEntry(copying: self, headingFragment: headingFragment,
                    openingPage: page.flatMap { (1...Int(Int32.max)).contains($0) ? $0 : nil }, canonicalRoot: canonicalRoot)
    }
    private init(copying entry: RemoteEntry, headingFragment: String?, openingPage: Int?, canonicalRoot: String?, passage: Passage? = nil) {
        name = entry.name; path = entry.path; kind = entry.kind; size = entry.size; modifiedAt = entry.modifiedAt
        permissions = entry.permissions
        rare = Rare(navigationRoot: entry.navigationRoot, canonicalRoot: canonicalRoot, exportFilename: entry.exportFilename,
                    headingFragment: headingFragment, openingPage: openingPage, link: entry.link, passage: passage ?? entry.passage)
    }
    /// One immutable box, shared between copies and absent when every field is nil, so that an
    /// entry with and without an empty box still compare equal.
    private final class Rare: Hashable, Sendable {
        let navigationRoot: String?, canonicalRoot: String?, exportFilename: String?, headingFragment: String?
        let openingPage: Int?, link: LinkResolution?, passage: Passage?
        init?(navigationRoot: String?, canonicalRoot: String?, exportFilename: String?, headingFragment: String?,
              openingPage: Int?, link: LinkResolution?, passage: Passage? = nil) {
            guard navigationRoot != nil || canonicalRoot != nil || exportFilename != nil || headingFragment != nil
                    || openingPage != nil || link != nil || passage != nil else { return nil }
            self.navigationRoot = navigationRoot; self.canonicalRoot = canonicalRoot; self.exportFilename = exportFilename
            self.headingFragment = headingFragment; self.openingPage = openingPage; self.link = link; self.passage = passage
        }
        static func == (lhs: Rare, rhs: Rare) -> Bool {
            lhs.navigationRoot == rhs.navigationRoot && lhs.canonicalRoot == rhs.canonicalRoot && lhs.exportFilename == rhs.exportFilename
                && lhs.headingFragment == rhs.headingFragment && lhs.openingPage == rhs.openingPage && lhs.link == rhs.link && lhs.passage == rhs.passage
        }
        func hash(into hasher: inout Hasher) {
            hasher.combine(navigationRoot); hasher.combine(canonicalRoot); hasher.combine(exportFilename)
            hasher.combine(headingFragment); hasher.combine(openingPage); hasher.combine(link); hasher.combine(passage)
        }
    }
    /// The boundary for a file the user explicitly chose to download, keep offline or save:
    /// a saved-search result keeps its index's canonical root, and anything else its own
    /// folder. Transports still canonicalize both paths, so a path or folder replaced by a
    /// symbolic link to somewhere else is rejected. Relative document links and images keep
    /// the connection's starting folder instead; they are chosen by a document, not the user.
    public var selectionRoot: String { canonicalRoot ?? RemotePath.parent(of: path) }
    /// This entry for a download, Keep Offline or Save Original: bounded by `selectionRoot`
    /// through the exact canonical contract saved-search results use. The root and the file
    /// must still resolve to exactly these paths, so a parent folder replaced by a symbolic
    /// link after listing is rejected rather than moving the boundary with it. Pass it only
    /// to transfers: readers use `canonicalRoot` to confine previews and their resources.
    public var selectedForTransfer: RemoteEntry {
        RemoteEntry(copying: self, headingFragment: headingFragment, openingPage: openingPage, canonicalRoot: selectionRoot)
    }
    /// The resolved target of a symbolic link, if any.
    public var linkTarget: RemoteEntry? {
        if case .target(let target) = link { return target }
        return nil
    }
    /// What this entry behaves as: a resolved link takes its target's kind.
    public var effectiveKind: Kind { linkTarget?.kind ?? kind }
    /// The canonical target to open for a resolved link, keeping the link's own name for export.
    public func followingLink() -> RemoteEntry? {
        guard let target = linkTarget else { return nil }
        return RemoteEntry(name: target.name, path: target.path, kind: target.kind, size: target.size,
                           modifiedAt: target.modifiedAt, exportFilename: name, permissions: target.permissions)
    }
}

/// Persist listing metadata and confinement. A search passage is transient reader state and
/// must never put document contents in a listing.
extension RemoteEntry: Codable {
    private enum CodingKeys: CodingKey {
        case name, path, kind, size, modifiedAt, permissions, navigationRoot, exportFilename, link, canonicalRoot, headingFragment, openingPage
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let entry = try RemoteEntry(name: values.decode(String.self, forKey: .name), path: values.decode(String.self, forKey: .path),
                                    kind: values.decode(Kind.self, forKey: .kind), size: values.decodeIfPresent(UInt64.self, forKey: .size),
                                    modifiedAt: values.decodeIfPresent(Date.self, forKey: .modifiedAt),
                                    navigationRoot: values.decodeIfPresent(String.self, forKey: .navigationRoot),
                                    exportFilename: values.decodeIfPresent(String.self, forKey: .exportFilename),
                                    link: values.decodeIfPresent(LinkResolution.self, forKey: .link),
                                    canonicalRoot: values.decodeIfPresent(String.self, forKey: .canonicalRoot),
                                    permissions: values.decodeIfPresent(UInt32.self, forKey: .permissions))
        let heading = try values.decodeIfPresent(String.self, forKey: .headingFragment)
        self = try (heading.map(entry.openingHeading) ?? entry).openingPage(values.decodeIfPresent(Int.self, forKey: .openingPage))
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(name, forKey: .name)
        try values.encode(path, forKey: .path)
        try values.encode(kind, forKey: .kind)
        try values.encodeIfPresent(size, forKey: .size)
        try values.encodeIfPresent(modifiedAt, forKey: .modifiedAt)
        try values.encodeIfPresent(permissions, forKey: .permissions)
        try values.encodeIfPresent(navigationRoot, forKey: .navigationRoot)
        try values.encodeIfPresent(exportFilename, forKey: .exportFilename)
        try values.encodeIfPresent(link, forKey: .link)
        try values.encodeIfPresent(canonicalRoot, forKey: .canonicalRoot)
        try values.encodeIfPresent(headingFragment, forKey: .headingFragment)
        try values.encodeIfPresent(openingPage, forKey: .openingPage)
    }
}

/// What a symbolic link pointed to when its folder was listed. Like the listing itself, it can be
/// stale; opening the target reads the server again.
public indirect enum LinkResolution: Hashable, Codable, Sendable {
    /// The canonical target, with its own kind, size and modification time.
    case target(RemoteEntry)
    /// The target is missing, or the link is part of a loop.
    case broken
}

/// Size and modification time observed when a file's bytes were read. SFTP v3 reports whole
/// seconds, so a same-size rewrite within one second looks unchanged; explicit refreshes always read.
public struct RemoteFileVersion: Hashable, Codable, Sendable {
    public let size: UInt64
    public let modifiedAt: Date
    public init?(size: UInt64?, modifiedAt: Date?) {
        guard let size, let modifiedAt else { return nil }
        self.size = size; self.modifiedAt = modifiedAt
    }
}

public enum RemoteFileRead: Sendable {
    case unchanged
    case contents(Data, RemoteFileVersion?)
}

public struct DirectorySnapshot: Sendable {
    public let path: String
    public let entries: [RemoteEntry]
    public init(path: String, entries: [RemoteEntry]) { self.path = path; self.entries = entries }
    /// The bytes its names and paths take, which is what a held or remembered listing costs.
    public var nameBytes: Int { entries.reduce(0) { $0 + $1.nameBytes } }
}

public struct SavedLocation: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var connectionID: UUID
    public var path: String
    public var name: String
    public var visitedAt: Date
    public init(id: UUID = UUID(), connectionID: UUID, path: String, name: String, visitedAt: Date = .now) {
        self.id = id; self.connectionID = connectionID; self.path = path; self.name = name; self.visitedAt = visitedAt
    }
    /// Paths are told apart by their bytes, as a server tells them: two may differ only in how an accent is written.
    public func isAt(_ path: String, on connectionID: UUID) -> Bool {
        self.connectionID == connectionID && self.path.utf8.elementsEqual(path.utf8)
    }
}

public protocol RemoteFileService: Sendable {
    /// Interactive listings can report the stage reached without changing the typed errors
    /// relied on by searches, transfers and other callers of listDirectory.
    func browseDirectory(profile: ConnectionProfile, path: String,
                         partial: (@Sendable (DirectorySnapshot) -> Void)?) async throws -> DirectorySnapshot
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry
    func readDocumentFile(profile: ConnectionProfile, path: String, allowedRoot: String, limit: Int) async throws -> Data
    /// Search roots are already canonical: reject a root redirected since the listing was read.
    func readSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int) async throws -> Data
    /// A bounded canonical read. Only metadata taken from the opened file can vouch for the returned bytes.
    func readVersionedSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int) async throws -> (data: Data, version: RemoteFileVersion?)
    /// Returns `.unchanged` without transferring bytes when `since` still matches the file.
    /// A non-nil `allowedRoot` applies the same canonical confinement as `readDocumentFile`.
    func readFileIfChanged(profile: ConnectionProfile, path: String, allowedRoot: String?, limit: Int, since: RemoteFileVersion?) async throws -> RemoteFileRead
    func resolveDocumentLink(profile: ConnectionProfile, documentPath: String, reference: String) async throws -> RemoteEntry
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
    /// Snapshot roots and files are already canonical. Reject redirects rather than following a
    /// link that appeared after traversal. Adapters opt in to this stronger download contract.
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry
    func disconnect() async
}

public extension RemoteFileService {
    func browseDirectory(profile: ConnectionProfile, path: String,
                         partial: (@Sendable (DirectorySnapshot) -> Void)?) async throws -> DirectorySnapshot {
        if let partial, let progressive = self as? any ProgressiveFolderListing {
            return try await progressive.listDirectory(profile: profile, path: path, partial: partial)
        }
        return try await listDirectory(profile: profile, path: path)
    }

    /// Indexed results must recheck the original canonical boundary, including on refresh.
    /// Ordinary navigation keeps its existing conditional-read and document-link behavior.
    func readFileIfChanged(profile: ConnectionProfile, entry: RemoteEntry, limit: Int,
                           since: RemoteFileVersion?) async throws -> RemoteFileRead {
        if let root = entry.canonicalRoot {
            return .contents(try await readSearchFile(profile: profile, path: entry.path, canonicalRoot: root, limit: limit), nil)
        }
        return try await readFileIfChanged(profile: profile, path: entry.path, allowedRoot: entry.navigationRoot,
                                          limit: limit, since: since)
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        throw RemoteFileError.unsupportedFile
    }
    /// Older adapters can finish without chunk progress. Read the actual local size at completion.
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL,
                      limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let entry = try await downloadFile(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination, limit: limit)
        try Task.checkCancellation()
        let size = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        await progress(.init(receivedBytes: UInt64(size), totalBytes: UInt64(size), isComplete: true))
        return entry
    }
    func readDocumentFile(profile: ConnectionProfile, path: String, allowedRoot: String, limit: Int) async throws -> Data {
        throw RemoteFileError.unsupportedFile
    }
    func readSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int) async throws -> Data {
        // Adapters must opt in to preserving the original canonical boundary, not just a root alias.
        throw RemoteFileError.unsupportedFile
    }
    func readVersionedSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int) async throws -> (data: Data, version: RemoteFileVersion?) {
        // A path stat cannot establish what an intervening OPEN actually read.
        throw RemoteFileError.unsupportedFile
    }

    /// Comparison and log snapshots require the same regular file before, during and after OPEN.
    func readVerifiedSnapshot(profile: ConnectionProfile, entry: RemoteEntry,
                              limit: Int) async throws -> (data: Data, version: RemoteFileVersion) {
        func version(at path: String) async throws -> RemoteFileVersion {
            let target = try await resolveEntry(profile: profile, path: path)
            guard target.kind == .file, target.path.utf8.elementsEqual(path.utf8),
                  let version = RemoteFileVersion(size: target.size, modifiedAt: target.modifiedAt) else {
                throw RemoteFileError.operationFailed("The file moved or its version can’t be verified.")
            }
            return version
        }
        try Task.checkCancellation()
        let before = try await version(at: entry.path)
        guard limit >= 0, before.size <= UInt64(limit) else { throw RemoteFileError.tooLarge(max(0, limit)) }
        try Task.checkCancellation()
        let opened = try await readVersionedSearchFile(profile: profile, path: entry.path,
                                                       canonicalRoot: entry.selectionRoot, limit: limit)
        try Task.checkCancellation()
        let after = try await version(at: entry.path)
        try Task.checkCancellation()
        guard let actual = opened.version, actual == before, actual == after, actual.size == UInt64(opened.data.count) else {
            throw RemoteFileError.operationFailed("The file changed or its version couldn’t be verified. Try again.")
        }
        return (opened.data, actual)
    }

    /// Adapters without file versions always transfer the bytes.
    func readFileIfChanged(profile: ConnectionProfile, path: String, allowedRoot: String?, limit: Int, since: RemoteFileVersion?) async throws -> RemoteFileRead {
        if let allowedRoot {
            return .contents(try await readDocumentFile(profile: profile, path: path, allowedRoot: allowedRoot, limit: limit), nil)
        }
        return .contents(try await readFile(profile: profile, path: path, limit: limit), nil)
    }
    /// Adapters must opt in with canonical connection-root confinement.
    func resolveDocumentLink(profile: ConnectionProfile, documentPath: String, reference: String) async throws -> RemoteEntry {
        throw RemoteFileError.unsupportedFile
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        throw RemoteFileError.unsupportedFile
    }
}

/// The last step reached by this request, independent of any other open connection.
public enum ConnectionStage: String, Sendable {
    case connecting, hostKeyVerification, authenticating, openingSFTP, listingDirectory

    public var signedIn: Bool { self == .openingSFTP || self == .listingDirectory }
}

/// Retain the typed cause for trust, unlock and disconnect handling. Only the allowlisted
/// fields below go to the pasteboard, never an error description, identity or account.
public struct FolderListingFailure: LocalizedError {
    public let stage: ConnectionStage
    public let underlying: Error
    public let canOpenHome: Bool
    public let errorDescription: String?
    public let diagnostics: String

    init(profile: ConnectionProfile, path: String, stage: ConnectionStage, underlying: Error,
         destinationKEX: String? = nil, jumpKEX: String? = nil) {
        self.stage = stage
        self.underlying = underlying
        let home = ["", ".", "./", "~", "~/"].contains(path)
        canOpenHome = stage.signedIn && !home
        let server = Self.displayField(profile.name.isEmpty ? profile.host : profile.name)
        let folder = path.isEmpty ? "home" : Self.displayField(path)
        let summary: String
        switch underlying {
        case RemoteFileError.permissionDenied: summary = "Permission denied."
        case RemoteFileError.notFound: summary = "Folder not found."
        case RemoteFileError.timedOut: summary = "The request timed out."
        case RemoteFileError.connectionEnded: summary = "The SSH connection ended."
        case RemoteFileError.listingTooLarge: summary = RemoteFileError.listingTooLarge.localizedDescription
        case RemoteFileError.invalidPath: summary = "Invalid path. Use ~ or ~/folder for your home directory."
        case RemoteFileError.unavailable: summary = "The server or channel is unavailable."
        case RemoteFileError.securityFailure: summary = "SSH security check failed."
        case HostTrustError.changed: summary = "The host key changed."
        case HostTrustError.unknown: summary = "Host key verification required."
        case is HostTrustError: summary = "Host key verification failed."
        case is IdentityError, is ConnectionIdentityUnlockRequired: summary = "Could not use the SSH identity."
        case is CancellationError where stage == .authenticating: summary = "Sign-in cancelled."
        case RemoteFileError.authenticationFailed where !stage.signedIn: summary = "SSH authentication failed."
        default: summary = "The server could not complete the request."
        }
        switch stage {
        case .openingSFTP:
            errorDescription = "Signed in to \(server). Could not open SFTP: \(summary) Check that SFTP is enabled."
        case .listingDirectory:
            errorDescription = "Signed in to \(server). Could not list \(home ? "the home directory" : folder): \(summary)"
        case .connecting, .hostKeyVerification, .authenticating:
            // Keep the app's specific network, algorithm, trust and key recovery instructions.
            let detail: String
            switch underlying {
            case IdentityError.unsupportedFormat: detail = summary
            case is RemoteFileError:
                let message = underlying.localizedDescription
                detail = Self.displayField(message) == message ? message : summary
            case is HostTrustError, is IdentityError, is ConnectionIdentityUnlockRequired:
                detail = underlying.localizedDescription
            default: detail = summary
            }
            switch stage {
            case .hostKeyVerification: errorDescription = "Could not verify \(server). \(detail)"
            case .authenticating: errorDescription = "Could not sign in to \(server). \(detail)"
            default: errorDescription = "Could not connect to \(server). \(detail)"
            }
        }

        // Build the export separately from the on-screen message. A name or a single
        // path component can itself be a credential, regardless of how it is spelt.
        func endpoint(_ host: String, _ port: Int) -> String {
            guard ConnectionProfile.isValidSSHHost(host), (1...65535).contains(port) else { return "[redacted]" }
            return (host.contains(":") ? "[\(host)]" : host) + ":\(port)"
        }
        let shape: String
        if home { shape = "home" }
        else if RemotePath.isAbsolute(path) { shape = "absolute" }
        else if path.utf8.starts(with: "~/".utf8) { shape = "home-relative" }
        else { shape = "relative" }
        var lines = ["Host: \(endpoint(profile.host, profile.port))"]
        if let jump = profile.jumpHost { lines.append("Jump host: \(endpoint(jump.host, jump.port))") }
        lines += ["Requested path: \(shape)", "Stage: \(stage.rawValue)"]
        if let destinationKEX, Self.knownExchanges.contains(destinationKEX) { lines.append("KEX: \(destinationKEX)") }
        if let jumpKEX, Self.knownExchanges.contains(jumpKEX) { lines.append("Jump KEX: \(jumpKEX)") }
        lines.append("Error: \(summary)")
        diagnostics = lines.joined(separator: "\n")
    }

    private static let knownExchanges = KeyExchangeAlgorithm.postQuantumNames.union([
        "curve25519-sha256", "curve25519-sha256@libssh.org", "ecdh-sha2-nistp256", "ecdh-sha2-nistp384", "ecdh-sha2-nistp521"
    ])

    /// For the local failure view only. Never export this free text.
    private static func displayField(_ value: String) -> String {
        let lower = value.lowercased()
        guard !RemotePath.hasControlCharacter(value), !RemotePath.hasDirectionControl(value),
              value.rangeOfCharacter(from: .newlines) == nil,
              !["private key", "openssh-key-v1", "password", "passphrase", "://", "token=", "secret="].contains(where: lower.contains),
              !(value.contains("@") && value.contains(":")) else { return "[redacted]" }
        return value
    }
}

public enum RemoteFileError: LocalizedError, Sendable {
    case tooLarge(Int), unavailable(String), notFound, permissionDenied, connectionEnded, timedOut, invalidPath, unsupportedFile, authenticationFailed
    /// A folder whose names are longer, or together larger, than a listing may keep in memory.
    case listingTooLarge
    /// Neither a file refusal nor a failed security check permits offline playback.
    case operationFailed(String), securityFailure(String)
    public var errorDescription: String? {
        switch self {
        case .tooLarge(let limit): return "Too Large to Preview. The limit is \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file))."
        case .unavailable(let message), .operationFailed(let message), .securityFailure(let message): return message
        case .notFound: return "This file or folder no longer exists at that path. Refresh the folder and try again."
        case .authenticationFailed: return "SSH authentication failed. Check the account and sign-in details, then try again."
        case .permissionDenied: return "Permission denied. This account cannot read that location on the server."
        case .connectionEnded: return "The SSH connection ended. Refresh to reconnect."
        case .timedOut: return "The connection timed out. Check the address, server availability, network permissions, and Tailscale connection if used."
        case .invalidPath: return "This remote path cannot be resolved."
        case .unsupportedFile: return "Preview is not available for this file type."
        case .listingTooLarge: return "This folder’s names are too long or too many to list."
        }
    }
}

public enum RemotePath {
    public static func appending(_ name: String, to parent: String) -> String { childPrefix(of: parent) + name }
    /// What goes before a child's name. Work out once when building many paths under one parent.
    public static func childPrefix(of parent: String) -> String {
        if parent == "/" { return "/" }
        let bytes = parent.utf8
        let start = bytes.firstIndex { $0 != 0x2F } ?? bytes.endIndex
        let end = bytes[start...].lastIndex { $0 != 0x2F }.map(bytes.index(after:)) ?? start
        return (isAbsolute(parent) ? "/" : "") + parent[start..<end] + "/"
    }
    public static func parent(of path: String) -> String {
        "/" + components(of: path).dropLast().joined(separator: "/")
    }
    public static func name(of path: String) -> String { components(of: path).last.map(String.init) ?? "/" }
    /// `path`, then each folder above it, nearest first and the root last. Asking a set of paths after each
    /// of these finds whether `path` is under any of them at the cost of its depth, not of their number.
    public static func selfAndAncestors(of path: String) -> UnfoldFirstSequence<String> {
        sequence(first: path) { current in
            let above = parent(of: current)
            return above.utf8.count < current.utf8.count ? above : nil
        }
    }

    // SFTP names are bytes, and only the byte 0x2F separates them. Swift compares Strings by Character,
    // and a slash next to a combining or prepended mark is part of a longer Character: split that way,
    // "/r/\u{301}x" has one name, and "a\u{600}/../b" has no "..". Everything below goes by bytes.

    /// The names in a path. Empty ones, from doubled, leading or trailing slashes, are left out unless asked for.
    public static func components(of path: String, omittingEmpty: Bool = true) -> [Substring] {
        components(of: path[...], omittingEmpty: omittingEmpty)
    }
    public static func components(of path: Substring, omittingEmpty: Bool = true) -> [Substring] {
        path.utf8.split(separator: 0x2F, omittingEmptySubsequences: omittingEmpty).map { Substring($0) }
    }
    /// The names leading from `root` to `path`, which must lie under it.
    public static func components(of path: String, under root: String) -> [Substring] {
        let prefix = root.utf8.elementsEqual("/".utf8) ? 1 : root.utf8.count + 1
        return components(of: Substring(path.utf8.dropFirst(prefix)))
    }
    public static func isAbsolute<Path: StringProtocol>(_ path: Path) -> Bool { path.utf8.first == 0x2F }
    public static func endsWithSeparator(_ path: String) -> Bool { path.utf8.last == 0x2F }
    public static func startsWithDoubledSeparator<Path: StringProtocol>(_ path: Path) -> Bool {
        path.utf8.starts(with: [0x2F, 0x2F])
    }
    public static func hasDoubledSeparator<Path: StringProtocol>(_ path: Path) -> Bool {
        var previous: UInt8 = 0
        for byte in path.utf8 {
            if byte == 0x2F, previous == 0x2F { return true }
            previous = byte
        }
        return false
    }
    /// Whether any byte is a slash or backslash, which no name made into a file on this device may hold. A file
    /// saved or shared from here can reach a share or provider that takes a backslash to separate folders.
    public static func hasSeparator<Name: StringProtocol>(_ name: Name) -> Bool { name.utf8.contains { $0 == 0x2F || $0 == 0x5C } }
    public static func hasBackslash<Path: StringProtocol>(_ path: Path) -> Bool { path.utf8.contains(0x5C) }
    /// Whether any byte is a C0 control character or DEL, as `OfflineFolderPin.validPath` refuses in a saved path.
    /// Every such character is one byte below 0x80 in UTF-8, so its scalar and its byte are the same.
    public static func hasControlCharacter<Name: StringProtocol>(_ name: Name) -> Bool { name.utf8.contains { $0 < 0x20 || $0 == 0x7F } }
    /// Whether a file on this device may be given this name. By bytes: a slash beside a combining mark still
    /// separates folders. A direction control would save the file under a name that reads as another type.
    static func isSafeLocalFilename(_ name: String) -> Bool {
        !name.isEmpty && !isDotName(name) && !hasSeparator(name) && !hasControlCharacter(name) &&
        !name.unicodeScalars.contains(where: isDirectionControl)
    }
    /// Whether this is one name from a listing: not empty, "." or "..", and holding no slash byte. A backslash
    /// is a byte of the name.
    public static func isSingleName<Name: StringProtocol>(_ name: Name) -> Bool {
        !name.utf8.isEmpty && !isDotName(name) && !name.utf8.contains(0x2F)
    }
    /// "." or "..", which name a folder by position and never a file.
    public static func isDotName<Name: StringProtocol>(_ name: Name) -> Bool {
        name.utf8.elementsEqual(".".utf8) || name.utf8.elementsEqual("..".utf8)
    }
    public static func isParentName<Name: StringProtocol>(_ name: Name) -> Bool { name.utf8.elementsEqual("..".utf8) }
    public static func isCurrentName<Name: StringProtocol>(_ name: Name) -> Bool { name.utf8.elementsEqual(".".utf8) }
    /// What a version that compared names by Character let through as one local file name, and so
    /// may have saved. Only for reading what was saved then: a name this accepts and `hasSeparator`
    /// refuses holds a separator and is never used to make a path, but one such entry must not make
    /// the whole of a saved library unreadable.
    static func wasAcceptedAsFilename(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains("\\") &&
        !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
    /// The same for a remote path, as `OfflineFolderPin.validPath` once judged it, but for the leading
    /// slash, which goes by its byte: a path it refused for a first name starting with a mark is a path.
    /// A backslash, which earlier versions refused and this one saves, is a byte of a name.
    static func wasAcceptedAsPath(_ path: String) -> Bool {
        isAbsolute(path) && !path.hasPrefix("//") && (path == "/" || !path.hasSuffix("/")) &&
        !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) &&
        !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) && !path.contains("//")
    }
    /// Hidden as servers and shells mean it: the name's first byte is a full stop.
    public static func isHidden<Name: StringProtocol>(_ name: Name) -> Bool { name.utf8.first == 0x2E }

    /// Characters that change the order text is drawn in and are not themselves drawn: the
    /// embeddings, overrides and isolates, and the left-to-right, right-to-left and Arabic letter
    /// marks. `invoice` + U+202E + `fdp.html` is drawn as `invoicelmth.pdf`.
    public static func isDirectionControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x202A...0x202E, 0x2066...0x2069, 0x200E, 0x200F, 0x061C: return true
        default: return false
        }
    }
    public static func hasDirectionControl<Name: StringProtocol>(_ name: Name) -> Bool {
        name.unicodeScalars.contains(where: isDirectionControl)
    }
    /// A name as it should be shown: each direction control becomes a visible replacement
    /// character, so the letters appear in the order they are stored and the name's real ending
    /// is at its end. The stored name is unchanged; only use this for display.
    public static func displayName<Name: StringProtocol>(_ name: Name) -> String {
        guard hasDirectionControl(name) else { return String(name) }
        var shown = String.UnicodeScalarView()
        for scalar in name.unicodeScalars { shown.append(isDirectionControl(scalar) ? "\u{FFFD}" : scalar) }
        return String(shown)
    }

    /// For prompts with limited space, never for a path or an editable field. Count whole Characters,
    /// including the ellipsis, and don't let a server-supplied line break force an extra line.
    public static func compactDisplayName(_ name: String, maxCharacters: Int = 24) -> String {
        let shown = String(displayName(name).map { $0.isNewline ? "\u{FFFD}" : $0 })
        guard maxCharacters > 0 else { return "" }
        guard shown.count > maxCharacters else { return shown }
        guard maxCharacters > 1 else { return "…" }
        // Reserve half for the ending (including compound extensions like .tar.gz). Give a longer
        // extension more room if it still leaves a recognisable prefix. A leading dot belongs to it.
        var tail = maxCharacters / 2
        if let dot = shown.lastIndex(of: "."), dot != shown.startIndex {
            let length = shown[dot...].count
            if length <= maxCharacters - 4 { tail = max(tail, length) }
        }
        return "\(shown.prefix(maxCharacters - tail - 1))…\(shown.suffix(tail))"
    }
}

/// A path as a dictionary key that tells apart names differing only in Unicode normalisation.
/// `String` equality treats them as equal, and a server's file system does not: two files could
/// otherwise share one cache entry.
public struct RemotePathKey: Hashable, Sendable {
    public let path: String
    public init(_ path: String) { self.path = path }
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.path.utf8.elementsEqual(rhs.path.utf8) }
    // Equal bytes are equal strings, so this agrees with `==`; canonically equal names only collide.
    public func hash(into hasher: inout Hasher) { hasher.combine(path) }
}
