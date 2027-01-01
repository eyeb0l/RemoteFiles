import Crypto
import Darwin
import Foundation
import SQLite3

struct FolderMember: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case directory, file }
    enum State: String, Codable, Sendable {
        case pending, started, complete, failed
        /// An exclusive OPEN may have created a temporary file. No final name
        /// can be attributed to this attempt, even for a zero-byte file.
        case writing
        /// All bytes and CLOSE succeeded. An upload may now have either or
        /// both names, even when the reply was lost. Never resume through it.
        case publishing
        /// A user-authorised comparison established a byte-exact match.
        case confirmed

        var needsReview: Bool { self == .writing || self == .publishing }
    }

    let id: UUID
    let path: String
    let kind: Kind
    var size: UInt64?
    var modifiedAt: Date?
    var state: State
    var bytes: UInt64
    var problem: String?
    var versionSize: UInt64?
    var versionDate: Date?

    init(id: UUID = UUID(), path: String, kind: Kind, size: UInt64? = nil, modifiedAt: Date? = nil,
         state: State = .pending, bytes: UInt64 = 0, problem: String? = nil,
         versionSize: UInt64? = nil, versionDate: Date? = nil) {
        self.id = id
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedAt = modifiedAt
        self.state = state
        self.bytes = bytes
        self.problem = problem
        self.versionSize = versionSize
        self.versionDate = versionDate
    }

    fileprivate static func validate(_ path: String, kind: Kind) throws {
        if path.isEmpty && kind == .directory { return }
        guard !path.isEmpty, path.utf8.count <= 4096 else { throw FolderLedger.Failure.invalidMember }
        let names = RemotePath.components(of: path, omittingEmpty: false)
        guard names.count <= (kind == .directory ? 64 : 65), names.allSatisfy({
            $0.utf8.count <= 255 && RemotePath.isSafeLocalFilename(String($0)) &&
            !$0.unicodeScalars.contains { (0x80...0x9F).contains($0.value) }
        }) else { throw FolderLedger.Failure.invalidMember }
    }

    /// The separator can share a Swift Character with an adjacent combining mark.
    fileprivate func isChild(of directory: String) -> Bool {
        let bytes = path.utf8
        guard let slash = bytes.lastIndex(of: 0x2F) else { return directory.isEmpty && !path.isEmpty }
        return !directory.isEmpty && bytes[..<slash].elementsEqual(directory.utf8)
    }
}

/// Count the root too, so an empty capture and a capture of empty directories are distinct.
/// The worker hashes the staged inputs. Restore checks the rows against that independent
/// parent record. Transfer progress, publication intent and acknowledgement may all change.
struct FolderUploadCapture: Codable, Equatable, Sendable {
    let members: Int
    let digest: Data

    struct Builder {
        private var hash = SHA256()
        private var count = 0

        init() { hash.update(data: Data("RemoteFiles.folder-upload.v1".utf8)) }

        mutating func append(_ member: FolderMember) {
            count += 1
            var record = Data()
            record.appendIdentity(member, sequence: Int64(count))
            if let size = member.size {
                record.append(1)
                record.appendWord(size)
            } else { record.append(0) }
            if let date = member.modifiedAt {
                let seconds = date.timeIntervalSinceReferenceDate
                record.append(1)
                // SQLite may store either sign of zero as integer zero.
                record.appendWord(seconds == 0 ? 0 : seconds.bitPattern)
            } else { record.append(0) }
            hash.update(data: record)
        }

        func finish(for job: FolderTransfer, bytes: UInt64, skipped: Int) -> FolderUploadCapture {
            var result = hash
            var footer = Data()
            footer.appendUUID(job.id)
            footer.appendUUID(job.profile.id)
            footer.appendPath(job.remotePath)
            footer.appendWord(UInt64(count))
            footer.appendWord(bytes)
            footer.appendWord(UInt64(skipped))
            result.update(data: footer)
            return FolderUploadCapture(members: count, digest: Data(result.finalize()))
        }
    }
}

/// Use a stable wire representation. Swift's String equality folds canonically equivalent
/// names, and Hasher is deliberately seeded differently in a new process.
private extension Data {
    mutating func appendWord(_ value: UInt64) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func appendUUID(_ id: UUID) {
        Swift.withUnsafeBytes(of: id.uuid) { append(contentsOf: $0) }
    }

    mutating func appendPath(_ path: String) {
        appendWord(UInt64(path.utf8.count))
        append(contentsOf: path.utf8)
    }

    mutating func appendIdentity(_ member: FolderMember, sequence: Int64) {
        appendWord(UInt64(sequence))
        appendUUID(member.id)
        append(member.kind == .file ? 1 : 2)
        appendPath(member.path)
    }
}

/// One synchronous owner per job, off the main actor. The caller owns the payload and explicitly
/// inserts the root. A single apply can publish a directory's children and seal their parent.
final class FolderLedger {
    struct Row: Sendable {
        let sequence: Int64
        let member: FolderMember
    }

    struct Totals: Sendable, Equatable {
        let files, directories, completedFiles, completedDirectories, failed: Int
        let completedBytes, listedBytes: UInt64
        let skipped: Int
        let publishing, confirmed: Int

        init(files: Int, directories: Int, completedFiles: Int, completedDirectories: Int, failed: Int,
             completedBytes: UInt64, listedBytes: UInt64, skipped: Int = 0, publishing: Int = 0, confirmed: Int = 0) {
            self.files = files
            self.directories = directories
            self.completedFiles = completedFiles
            self.completedDirectories = completedDirectories
            self.failed = failed
            self.completedBytes = completedBytes
            self.listedBytes = listedBytes
            self.skipped = skipped
            self.publishing = publishing
            self.confirmed = confirmed
        }

        fileprivate func counting(_ member: FolderMember, removing: Bool = false) throws -> Self {
            func adjust(_ total: UInt64, by value: UInt64) throws -> UInt64 {
                let (result, overflow) = removing ? total.subtractingReportingOverflow(value) : total.addingReportingOverflow(value)
                guard !overflow else { throw Failure.limit }
                return result
            }
            let delta = removing ? -1 : 1
            let file = member.kind == .file, complete = member.state == .complete || member.state == .confirmed
            if member.state.needsReview || member.state == .confirmed {
                guard file, let size = member.size, member.versionSize == size,
                      member.versionDate == member.modifiedAt,
                      member.bytes == (complete ? size : 0) else { throw Failure.invalidMember }
            }
            let count = files + directories + delta
            let omitted = try adjust(UInt64(skipped), by: !file && complete ? member.bytes : 0)
            guard (0...maximumCount).contains(count), omitted <= UInt64(maximumCount - count) else { throw Failure.limit }
            return Self(files: files + (file ? delta : 0),
                        directories: directories + (file ? 0 : delta),
                        completedFiles: completedFiles + (file && complete ? delta : 0),
                        completedDirectories: completedDirectories + (!file && complete ? delta : 0),
                        failed: failed + (member.state == .failed ? delta : 0),
                        completedBytes: try adjust(completedBytes, by: file && complete ? member.bytes : 0),
                        listedBytes: try adjust(listedBytes, by: file ? member.size ?? 0 : 0),
                        skipped: Int(omitted),
                        publishing: publishing + (member.state.needsReview ? delta : 0),
                        confirmed: confirmed + (member.state == .confirmed ? delta : 0))
        }
    }

    enum Failure: LocalizedError {
        case closed, invalidLedger, invalidMember, conflict, limit, protection, database(Int32)

        var errorDescription: String? {
            switch self {
            case .closed: return "The folder transfer list is closed."
            case .invalidLedger: return "The saved folder transfer list cannot be read."
            case .invalidMember: return "This folder contains an invalid file or folder entry."
            case .conflict: return "An entry in the folder transfer conflicts with another entry."
            case .limit: return "The folder transfer exceeds the storage or entry limit."
            case .protection: return "The folder transfer list could not be protected."
            case .database(let code): return "The folder transfer list is unavailable (SQLite \(code))."
            }
        }
    }

    /// A protection failure can roll back an otherwise valid change. Preserve its
    /// origin after SQLite has successfully rolled back and the ledger is closed.
    /// A Foundation error may also contain the private path to the journal.
    static func requireProtection(_ apply: () throws -> Void) throws {
        do { try apply() }
        catch { throw Failure.protection }
    }

    private static let maximumCount = 100_001
    private static let maximumProblemBytes = 4096
    // SQLite's INTEGER is signed. Keep UInt64 fields as canonical decimal text, including values
    // from a listing that have yet to pass the transfer's size checks. Only Swift adds them up.
    private static let columns = "id, path, kind, state, size, modified, bytes, problem, versionSize, versionDate"
    private static let version: Int64 = 2
    private static func schema(version: Int64) -> [String] {
        // Jobs begun with the first schema keep their on-disk uniqueness indexes. No migration
        // or destructive rewrite is needed to finish an interrupted job.
        let unique = version == 1 ? " UNIQUE" : ""
        var definitions = [
            """
            CREATE TABLE members (
                sequence INTEGER PRIMARY KEY CHECK(sequence BETWEEN 1 AND \(maximumCount)),
                id TEXT NOT NULL\(unique), path TEXT COLLATE BINARY NOT NULL\(unique),
                kind TEXT NOT NULL, state TEXT NOT NULL,
                size TEXT, modified REAL, bytes TEXT NOT NULL, problem TEXT, versionSize TEXT, versionDate REAL,
                discoveredIn INTEGER REFERENCES members(sequence), seenPass TEXT, firstSize TEXT, firstModified REAL,
                sealedPass TEXT,
                CHECK ((discoveredIn IS NULL AND seenPass IS NULL AND firstSize IS NULL AND firstModified IS NULL)
                    OR (discoveredIn IS NOT NULL AND discoveredIn < sequence AND seenPass IS NOT NULL)),
                CHECK (sealedPass IS NULL OR (kind='directory' AND state='complete'))
            ) STRICT
            """,
            "CREATE INDEX byKind ON members(kind, sequence)",
            "CREATE INDEX remaining ON members(kind, sequence) WHERE state <> 'complete'",
            "CREATE INDEX byParentPass ON members(discoveredIn, seenPass) WHERE discoveredIn IS NOT NULL"
        ]
        if version == 2 {
            definitions.append("""
                CREATE TABLE membership (
                    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
                    members INTEGER NOT NULL CHECK(members BETWEEN 0 AND \(maximumCount)),
                    digest BLOB NOT NULL CHECK(length(digest)=32)
                ) STRICT
                """)
        }
        return definitions
    }

    // Keep the complete identity in each durable row. Random UUIDs and unordered path inserts
    // would otherwise rewrite scattered index leaves and their rollback copies on every page.
    // These private, fixed-width search keys vanish on close and are rebuilt before any reads.
    // Neither index holds filenames. A digest only narrows the search, never defines equality.
    private static let byPath = """
        lookup.paths AS hits CROSS JOIN main.members ON members.sequence=hits.member
        WHERE hits.digest=?1 AND members.path=?2
        """
    private static let byID = """
        lookup.ids AS hits CROSS JOIN main.members ON members.sequence=hits.member WHERE hits.uid=?1
        """

    private static func prepareLookup(_ db: OpaquePointer) throws {
        try execute(db, """
            ATTACH DATABASE ':memory:' AS lookup;
            PRAGMA lookup.page_size=4096;
            PRAGMA lookup.max_page_count=4096;
            PRAGMA lookup.synchronous=FULL;
            CREATE TABLE lookup.ids (
                uid BLOB PRIMARY KEY CHECK(length(uid)=16), member INTEGER NOT NULL
            ) WITHOUT ROWID, STRICT;
            CREATE TABLE lookup.paths (
                digest INTEGER NOT NULL, member INTEGER NOT NULL, PRIMARY KEY(digest, member)
            ) WITHOUT ROWID, STRICT;
            """)
        // At most two fixed-width keys per member, plus an independent 16 MiB ceiling on pages.
        guard try integer(db, "PRAGMA lookup.page_size") == 4096,
              try integer(db, "PRAGMA lookup.max_page_count") == 4096,
              try integer(db, "PRAGMA main.synchronous") == 2 else { throw Failure.invalidLedger }
    }

    private var handle: OpaquePointer?
    private let journal: URL
    private var dataVersion: Int64?
    private var membership: Membership? = Membership()
    private var counts = Totals(files: 0, directories: 0, completedFiles: 0, completedDirectories: 0,
                                failed: 0, completedBytes: 0, listedBytes: 0, skipped: 0)
    private(set) var commits = 0
    private(set) var changes = 0

    /// The ledger has a dedicated leaf below the job directory. Never adopt an existing folder on
    /// creation, or open with SQLITE_OPEN_CREATE when restoring an interrupted transfer.
    convenience init(directory: URL, create: Bool) throws {
        try self.init(directory: directory, create: create, upload: nil)
    }

    /// Both the worker and the local inspection for a recovery review must pass this check
    /// before adopting any member, including a directory needing only marker cleanup.
    convenience init(directory: URL, restoring job: FolderTransfer) throws {
        try job.validate()
        guard job.prepared, (job.direction == .upload) == (job.uploadCapture != nil) else { throw Failure.invalidLedger }
        try self.init(directory: directory, create: false, upload: job.direction == .upload ? job : nil)
        try validateForRestore(direction: job.direction)
    }

    private init(directory: URL, create: Bool, upload: FolderTransfer?) throws {
        let files = FileManager.default
        guard directory.isFileURL else { throw Failure.invalidLedger }
        if create && mkdir(directory.path, 0o700) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        journal = directory.appendingPathComponent("members.sqlite-journal")
        do {
            let attributes = try files.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw Failure.invalidLedger }
            // Resolve trusted system aliases such as /var before asking SQLite to refuse symlinks.
            guard let resolved = realpath(directory.path, nil) else { throw Failure.invalidLedger }
            defer { free(resolved) }
            let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            let database = root.appendingPathComponent("members.sqlite")
            if !create {
                let names = try files.contentsOfDirectory(atPath: root.path)
                guard names.contains(database.lastPathComponent),
                      names.allSatisfy({ $0 == database.lastPathComponent || $0 == journal.lastPathComponent })
                else { throw Failure.invalidLedger }
                for name in names {
                    let info = try files.attributesOfItem(atPath: root.appendingPathComponent(name).path)
                    guard info[.type] as? FileAttributeType == .typeRegular,
                          (info[.referenceCount] as? NSNumber)?.intValue == 1 else { throw Failure.invalidLedger }
                }
            }
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try root.excludeFromBackup()
            try Self.requireProtection { try files.protect(root, as: .complete) }
            if create { try Data().write(to: database, options: [.withoutOverwriting, .protected]) }
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: database.path)
            try database.excludeFromBackup()
            try Self.requireProtection {
                try files.protect(database, as: .complete)
                if files.fileExists(atPath: journal.path) { try files.protect(journal, as: .complete) }
            }

            var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
            #if os(iOS)
            flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETE
            #endif
            var opened: OpaquePointer?
            let result = sqlite3_open_v2(database.path, &opened, flags, nil)
            handle = opened
            try Self.check(result)
            let db = try connection
            guard sqlite3_db_readonly(db, "main") == 0 else { throw Failure.invalidLedger }
            // Bound a damaged record before SQLite or Swift tries to materialise it.
            _ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 1_048_576)
            try Self.execute(db, "PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY; PRAGMA synchronous=FULL")
            let mode = try Statement(db, create ? "PRAGMA main.journal_mode=DELETE" : "PRAGMA main.journal_mode")
            guard try mode.step(), try mode.text(0) == "delete" else { throw Failure.invalidLedger }
            try mode.reset()
            try Self.prepareLookup(db)
            try transaction(db) {
                if create {
                    for sql in Self.schema(version: Self.version) { try Self.execute(db, sql) }
                    try membership?.save(db, creating: true)
                    try Self.execute(db, "PRAGMA main.user_version=\(Self.version)")
                } else {
                    try restore(db, upload: upload)
                }
            }
        } catch {
            if let handle { sqlite3_close_v2(handle) }
            self.handle = nil
            if create { try? files.removeItem(at: directory) }
            throw error
        }
    }

    deinit { if let handle { sqlite3_close_v2(handle) } }

    func close() throws {
        guard let handle else { return }
        try Self.check(sqlite3_close(handle))
        self.handle = nil
    }

    private var connection: OpaquePointer {
        get throws {
            guard let handle else { throw Failure.closed }
            return handle
        }
    }

    private func restore(_ db: OpaquePointer, upload: FolderTransfer?) throws {
        let version = try Self.integer(db, "PRAGMA main.user_version")
        guard version == 1 || version == Self.version else { throw Failure.invalidLedger }
        if version == 1 { membership = nil }
        let definitions = try Statement(db, "SELECT sql FROM main.sqlite_schema WHERE sql IS NOT NULL")
        var expected = Set(Self.schema(version: version))
        while try definitions.step() {
            guard let sql = try definitions.text(0), expected.remove(sql) != nil else { throw Failure.invalidLedger }
        }
        guard expected.isEmpty else { throw Failure.invalidLedger }
        let integrity = try Statement(db, "PRAGMA main.integrity_check(1)")
        guard try integrity.step(), try integrity.text(0) == "ok" else { throw Failure.invalidLedger }
        try integrity.reset()
        // Rebuild both identity checks in the same validated pass as the progress totals.
        let keys = try IdentityWriter(db)
        var capture = upload.map { _ in FolderUploadCapture.Builder() }
        let rows = try Statement(db, """
            SELECT child.*, parent.path, parent.kind, parent.state, parent.sealedPass
            FROM members AS child LEFT JOIN members AS parent ON parent.sequence=child.discoveredIn
            ORDER BY child.sequence
            """)
        while try rows.step() {
            try Task.checkCancellation()
            let row = try rows.row()
            guard row.sequence == Int64(counts.files + counts.directories + 1) else { throw Failure.invalidLedger }
            try rows.validateDiscovery(of: row.member)
            try keys.record(row.member, sequence: row.sequence)
            try membership?.append(row.member, sequence: row.sequence)
            counts = try counts.counting(row.member)
            capture?.append(row.member)
        }
        try membership?.verify(db)
        if let upload {
            guard let capture, let saved = upload.uploadCapture,
                  saved == capture.finish(for: upload, bytes: counts.listedBytes, skipped: upload.skipped),
                  counts.listedBytes == upload.totalBytes, upload.totalBytes == upload.reservation
            else { throw Failure.invalidLedger }
        }
    }

    func totals() throws -> Totals {
        _ = try connection
        return counts
    }

    /// The schema also supports ordinary, unsealed insertions for upload staging. Only the
    /// worker knows which role the restored rows must satisfy. Check before touching payloads.
    func validateForRestore(direction: FolderTransfer.Direction) throws {
        let db = try connection
        guard let root = try row(path: ""), root.sequence == 1, root.member.kind == .directory
        else { throw Failure.invalidLedger }
        let invalidRole: String
        switch direction {
        case .upload:
            invalidRole = """
                discoveredIn IS NOT NULL OR sealedPass IS NOT NULL OR
                (kind='file' AND size IS NULL) OR
                (kind='directory' AND (bytes<>'0' OR versionSize IS NOT NULL OR state IN ('writing','publishing','confirmed')))
                """
        case .download:
            // restore() already checks each present discovery tuple and parent/pass relationship.
            // A probe can fill gaps in a listing, but replay relies on every known file value.
            // A directory may lack an inode only before publication, with no recorded children.
            invalidRole = """
                state IN ('writing','publishing','confirmed') OR (sequence<>1 AND discoveredIn IS NULL) OR
                (kind='file' AND (
                    (firstSize IS NOT NULL AND firstSize IS NOT size) OR
                    (firstModified IS NOT NULL AND firstModified IS NOT modified))) OR
                (kind='directory' AND (
                    (state='complete' AND sealedPass IS NULL) OR
                    (state='pending' AND versionSize IS NOT NULL) OR versionSize='0' OR
                    (versionSize IS NULL AND (state IN ('started','complete') OR EXISTS
                        (SELECT 1 FROM members AS child WHERE child.discoveredIn=members.sequence)))))
                """
        }
        // Sizes and byte counts are canonical decimal text, already validated on open.
        let invalid = try Statement(db, """
            SELECT 1 FROM members WHERE
                (kind='file' AND state IN ('complete','confirmed') AND size IS NOT bytes) OR
                (state NOT IN ('complete','confirmed') AND bytes<>'0') OR
                (kind='directory' AND (size IS NOT NULL OR versionDate IS NOT NULL)) OR
                (\(invalidRole)) LIMIT 1
            """)
        guard try !invalid.step() else { throw Failure.invalidLedger }
    }

    func apply(inserting: [FolderMember] = [], replacing: [FolderMember] = []) throws {
        let db = try connection
        guard !inserting.isEmpty || !replacing.isEmpty else { return }
        let count = counts.files + counts.directories
        guard inserting.count <= Self.maximumCount - count else { throw Failure.limit }
        guard replacing.count <= count else { throw Failure.conflict }
        var next = counts
        var nextMembership = membership
        try transaction(db) {
            if !replacing.isEmpty {
                let lookup = try Statement(db, "SELECT sequence, \(Self.columns) FROM \(Self.byID)")
                let update = try Statement(db, """
                    UPDATE members SET state=?4, size=?5, modified=?6, bytes=?7, problem=?8, versionSize=?9, versionDate=?10
                    WHERE sequence=?11 AND id=?1 AND path=?2 AND kind=?3
                        AND sealedPass IS NULL
                        AND (?3='file' OR ?4<>'complete' OR NOT EXISTS
                            (SELECT 1 FROM members AS child WHERE child.discoveredIn=members.sequence))
                    """)
                var seen = Set<UUID>()
                for member in replacing {
                    guard seen.insert(member.id).inserted else { throw Failure.conflict }
                    try lookup.bind(member.id, 1)
                    guard try lookup.step() else { throw Failure.conflict }
                    let old = try lookup.row()
                    try lookup.reset()
                    next = try next.counting(old.member, removing: true)
                    try update.bind(old.sequence, 11)
                    try update.write(member)
                }
                // Subtract every old contribution before adding the new ones, even near UInt64.max.
                for member in replacing { next = try next.counting(member) }
            }
            if !inserting.isEmpty {
                let insert = try Statement(db, "INSERT INTO members (\(Self.columns)) VALUES (?,?,?,?,?,?,?,?,?,?)")
                let keys = try IdentityWriter(db)
                for member in inserting {
                    try insert.write(member)
                    let sequence = sqlite3_last_insert_rowid(db)
                    try keys.record(member, sequence: sequence)
                    try nextMembership?.append(member, sequence: sequence)
                    next = try next.counting(member)
                }
                try nextMembership?.save(db)
            }
        }
        counts = next
        membership = nextMembership
        commits += 1
        changes += inserting.count + replacing.count
    }

    /// A listing attempt owns one pass, with old deliveries drained before a retry starts a new one.
    /// Publish checked pages immediately. A retry must account for every child already published,
    /// even ones that finished transferring while their parent was still being listed.
    @discardableResult
    func discover(_ children: [FolderMember], in parent: FolderMember, pass: UUID, finishing: Bool = false) throws -> Int {
        let db = try connection
        guard parent.kind == .directory, parent.state == .started else { throw Failure.conflict }
        guard children.count < Self.maximumCount else { throw Failure.limit }
        var next = counts
        var nextMembership = membership
        var inserted = 0
        try transaction(db) {
            guard let saved = try row(path: parent.path), saved.member.id == parent.id,
                  saved.member.kind == .directory, saved.member.state == .started else { throw Failure.conflict }
            if !children.isEmpty {
                let lookup = try Statement(db, """
                    SELECT sequence, kind, discoveredIn, seenPass, firstSize, firstModified,
                           EXISTS(SELECT 1 FROM lookup.ids AS other WHERE other.uid=?3 AND other.member<>members.sequence)
                    FROM \(Self.byPath)
                    """)
                let mark = try Statement(db, "UPDATE members SET seenPass=?1 WHERE sequence=?2")
                // Retain the first listing independently of the size and time saved by a transfer.
                let insert = try Statement(db, """
                    INSERT INTO members (\(Self.columns), discoveredIn, seenPass, firstSize, firstModified)
                    VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?5,?6)
                    """)
                try mark.bind(pass.uuidString, 1)
                try insert.bind(saved.sequence, 11)
                try insert.bind(pass.uuidString, 12)
                let keys = try IdentityWriter(db)
                for child in children {
                    guard child.path.utf8.count <= 4096, child.isChild(of: parent.path), child.state == .pending, child.bytes == 0,
                          child.problem == nil, child.versionSize == nil, child.versionDate == nil,
                          child.modifiedAt?.timeIntervalSinceReferenceDate.isFinite != false else { throw Failure.invalidMember }
                    if let sequence = try lookup.previous(child, parent: saved.sequence, pass: pass) {
                        try mark.bind(sequence, 2)
                        try mark.change()
                    } else {
                        next = try next.counting(child)
                        try insert.write(child)
                        let sequence = sqlite3_last_insert_rowid(db)
                        try keys.record(child, sequence: sequence)
                        try nextMembership?.append(child, sequence: sequence)
                        inserted += 1
                    }
                }
                if inserted > 0 { try nextMembership?.save(db) }
            }
            if finishing {
                // Two index range probes also cover the case where this pass saw no children.
                let missing = try Statement(db, """
                    SELECT 1 FROM members WHERE discoveredIn=?1 AND seenPass<?2
                    UNION ALL SELECT 1 FROM members WHERE discoveredIn=?1 AND seenPass>?2 LIMIT 1
                    """)
                try missing.bind(saved.sequence, 1)
                try missing.bind(pass.uuidString, 2)
                guard try !missing.step() else { throw Failure.conflict }
                var complete = saved.member
                complete.state = .complete
                complete.bytes = parent.bytes
                next = try next.counting(saved.member, removing: true).counting(complete)
                let seal = try Statement(db, "UPDATE members SET state='complete', bytes=?1, sealedPass=?2 WHERE sequence=?3")
                try seal.bind(String(complete.bytes), 1)
                try seal.bind(pass.uuidString, 2)
                try seal.bind(saved.sequence, 3)
                try seal.change()
            }
        }
        if !children.isEmpty || finishing {
            counts = next
            membership = nextMembership
            commits += 1
            changes += children.count + (finishing ? 1 : 0)
        }
        return inserted
    }

    /// The saved versions that this listing page contradicts, for files with a partial to resume.
    /// Rejecting the page rolls back everything it wrote, and a write can fail before reaching them.
    func changedPartials(in entries: [RemoteEntry], of parent: FolderMember) throws -> [FolderMember] {
        let db = try connection
        let query = try Statement(db, """
            SELECT sequence, \(Self.columns), firstSize, firstModified FROM \(Self.byPath)
                AND kind='file' AND state IN ('started','failed') AND versionSize IS NOT NULL
            """)
        let prefix = parent.path.isEmpty ? "" : parent.path + "/"
        // Take one read lock for the page, not one for each name.
        try Self.execute(db, "BEGIN")
        defer { try? Self.execute(db, "ROLLBACK") }
        return try entries.compactMap { try query.partial(at: prefix + $0.name, contradicting: $0) }
    }

    /// Every file below this folder that a Retry would resume.
    func resumablePartials(under parent: FolderMember) throws -> [FolderMember] {
        guard let sequence = try row(path: parent.path)?.sequence else { return [] }
        let query = try Statement(try connection, """
            WITH RECURSIVE folders(id) AS (
                SELECT ?1 UNION ALL SELECT child.sequence FROM members AS child
                JOIN folders ON child.discoveredIn=folders.id WHERE child.kind='directory')
            SELECT sequence, \(Self.columns) FROM members
            WHERE discoveredIn IN (SELECT folders.id FROM folders)
                AND kind='file' AND state IN ('started','failed') AND versionSize IS NOT NULL
            ORDER BY sequence
            """)
        try query.bind(sequence, 1)
        var result: [FolderMember] = []
        while try query.step() { result.append(try query.row().member) }
        return result
    }

    func page(kind: FolderMember.Kind, after: Int64, limit: Int, omitCompleted: Bool = true) throws -> [Row] {
        let db = try connection
        guard limit >= 0 else { throw Failure.limit }
        let filter = omitCompleted ? "AND state <> 'complete' AND state <> 'confirmed'" : ""
        let query = try Statement(db, """
            SELECT sequence, \(Self.columns) FROM members
            WHERE kind=?1 AND sequence>?2 \(filter) ORDER BY sequence LIMIT ?3
            """)
        try query.bind(kind.rawValue, 1)
        try Self.check(sqlite3_bind_int64(query.value, 2, after))
        try Self.check(sqlite3_bind_int64(query.value, 3, Int64(limit)))
        var rows = [Row]()
        while try query.step() { rows.append(try query.row()) }
        return rows
    }

    func member(path: String) throws -> FolderMember? {
        try row(path: path)?.member
    }

    /// After the first missing acknowledgement no further files are admitted.
    /// One file window and one unfinished commit are the largest possible set.
    func unresolvedPublications() throws -> [FolderMember] {
        guard counts.publishing <= 160 else { throw Failure.invalidLedger }
        if counts.publishing == 0 { return [] }
        let query = try Statement(try connection, """
            SELECT sequence, \(Self.columns) FROM members
            WHERE kind='file' AND state IN ('writing','publishing') ORDER BY sequence LIMIT 161
            """)
        var result: [FolderMember] = []
        while try query.step() { result.append(try query.row().member) }
        guard result.count == counts.publishing else { throw Failure.invalidLedger }
        return result
    }

    /// The next rows of a group, from one short range of the folder, and every group's count. There can
    /// be more even if this returns none. Without a group it reads only the counts, which need no query.
    func results(in group: FolderTransferResult.Group?, after: Int64, limit: Int = FolderTransferResults.pageLength,
                 stagedSkips: Int, live: FolderLiveFiles? = nil) throws -> FolderTransferResults {
        let db = try connection
        let failed = counts.failed - (live?.retrying.count ?? 0), unconfirmed = live == nil ? counts.publishing : 0
        let members = counts.files + counts.directories
        let all = FolderTransferResults.Counts(
            failed: failed, unconfirmed: unconfirmed, skipped: counts.skipped + stagedSkips,
            notFinished: members - counts.completedFiles - counts.completedDirectories - failed - unconfirmed,
            completed: counts.completedFiles)
        let filter: String
        switch group {
        case nil, .skipped: return FolderTransferResults(counts: all, isLive: live != nil)
        case .failed: filter = "state='failed'"
        case .unconfirmed: filter = "state IN ('writing','publishing')"
        case .notFinished: filter = "state NOT IN ('complete','confirmed')"
        case .completed: filter = "kind='file' AND state IN ('complete','confirmed')"
        }
        let query = try Statement(db, """
            SELECT sequence, \(Self.columns) FROM members NOT INDEXED
            WHERE sequence>?1 AND sequence<=?2 AND \(filter) ORDER BY sequence
            """)
        var end = min(after + FolderTransferResults.span, Int64(members))
        try query.bind(after, 1)
        try query.bind(end, 2)
        var rows: [FolderTransferResult] = []
        while try query.step() {
            let row = try query.row(), member = row.member
            guard member.group(live: live) == group else { continue }
            rows.append(FolderTransferResult(id: member.id, path: member.path, isFolder: member.kind == .directory, size: member.size,
                                             reason: member.problem, inFlight: live?.inFlight.contains(member.id) == true))
            if rows.count >= limit { end = row.sequence; break }
        }
        return FolderTransferResults(counts: all, rows: rows, next: end < Int64(members) ? end : nil, isLive: live != nil)
    }

    private func row(path: String) throws -> Row? {
        let db = try connection
        try FolderMember.validate(path, kind: path.isEmpty ? .directory : .file)
        let query = try Statement(db, "SELECT sequence, \(Self.columns) FROM \(Self.byPath)")
        try query.bindPath(path)
        guard try query.step() else { return nil }
        return try query.row()
    }

    private func transaction(_ db: OpaquePointer, _ body: () throws -> Void) throws {
        try Self.execute(db, "BEGIN IMMEDIATE")
        do {
            // A second writer would invalidate this owner's derived keys and totals. Check after
            // acquiring the writer lock, including before rebuilding the keys on reopen.
            let current = try Self.integer(db, "PRAGMA main.data_version")
            if let dataVersion, dataVersion != current { throw Failure.invalidLedger }
            dataVersion = current
            try body()
            #if os(iOS)
            // The directory and SQLite's open flags protect files from creation. Reassert the class
            // on the rollback journal as well. SQLite may omit it for an unchanged update.
            if FileManager.default.fileExists(atPath: journal.path) {
                try Self.requireProtection { try FileManager.default.protect(journal, as: .complete) }
            }
            #endif
            try Self.execute(db, "COMMIT")
        } catch {
            if sqlite3_get_autocommit(db) == 0 {
                do { try Self.execute(db, "ROLLBACK") } catch { try? close() }
            } else {
                // SQLite ended the transaction itself, e.g. after an I/O failure. Only a fresh
                // open can establish which durable rows the derived keys should describe.
                try? close()
            }
            throw error
        }
    }

    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private static func integer(_ db: OpaquePointer, _ sql: String) throws -> Int64 {
        let query = try Statement(db, sql)
        guard try query.step(), sqlite3_column_type(query.value, 0) == SQLITE_INTEGER else { throw Failure.invalidLedger }
        return sqlite3_column_int64(query.value, 0)
    }

    private static func check(_ result: Int32) throws {
        if result == SQLITE_CONSTRAINT { throw Failure.conflict }
        guard result == SQLITE_OK else { throw Failure.database(result) }
    }

    /// A rebuilt index alone would accept a damaged but still valid UUID or name. Keep one
    /// independent, stable digest of the ordered identities on disk. Appends update it once per
    /// transaction. A rollback discards the tentative hash along with the rows and search keys.
    /// Replay, progress and file metadata changes preserve the original identity.
    private struct Membership {
        private var hash = SHA256()
        private var count: Int64 = 0

        init() { hash.update(data: Data("RemoteFiles.folder-members.v2".utf8)) }

        mutating func append(_ member: FolderMember, sequence: Int64) throws {
            guard sequence == count + 1 else { throw Failure.invalidLedger }
            var record = Data()
            record.appendIdentity(member, sequence: sequence)
            hash.update(data: record)
            count = sequence
        }

        func save(_ db: OpaquePointer, creating: Bool = false) throws {
            let update = try Statement(db, creating
                ? "INSERT INTO membership(singleton, members, digest) VALUES (1, ?1, ?2)"
                : "UPDATE membership SET members=?1, digest=?2 WHERE singleton=1")
            try update.bind(count, 1)
            try update.bind(hash.finalize(), 2)
            try update.change()
        }

        func verify(_ db: OpaquePointer) throws {
            let check = try Statement(db, "SELECT 1 FROM membership WHERE singleton=1 AND members=?1 AND digest=?2")
            try check.bind(count, 1)
            try check.bind(hash.finalize(), 2)
            guard try check.step() else { throw Failure.invalidLedger }
        }
    }

    /// Both new rows and restored rows go through the same two uniqueness checks. Only rows
    /// already indexed can collide, so the row just inserted into main cannot match itself.
    /// Any conflict rolls back this connection's keys together with the durable batch.
    private struct IdentityWriter {
        let ids: Statement
        let paths: Statement

        init(_ db: OpaquePointer) throws {
            ids = try Statement(db, "INSERT INTO lookup.ids(uid, member) VALUES (?1, ?2)")
            paths = try Statement(db, """
                INSERT INTO lookup.paths(digest, member)
                SELECT ?1, ?3 WHERE NOT EXISTS (SELECT 1 FROM \(FolderLedger.byPath))
                """)
        }

        func record(_ member: FolderMember, sequence: Int64) throws {
            try ids.bind(member.id, 1)
            try ids.bind(sequence, 2)
            try ids.change()
            try paths.bindPath(member.path)
            try paths.bind(sequence, 3)
            try paths.change()
        }
    }

    /// A reset reuses the query plan and the batch's parent and pass bindings. Every member
    /// parameter is rebound on each write, including NULLs, so metadata cannot leak between rows.
    private final class Statement {
        let value: OpaquePointer

        init(_ db: OpaquePointer, _ sql: String) throws {
            var statement: OpaquePointer?
            try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
            guard let statement else { throw Failure.invalidLedger }
            value = statement
        }

        deinit { sqlite3_finalize(value) }

        func reset() throws { try check(sqlite3_reset(value)) }

        func bind(_ number: Int64, _ index: Int32) throws {
            try check(sqlite3_bind_int64(value, index, number))
        }

        func bind(_ id: UUID, _ index: Int32) throws {
            var uuid = id.uuid
            try withUnsafeBytes(of: &uuid) { try bindBlob($0, index) }
        }

        func bind(_ digest: SHA256.Digest, _ index: Int32) throws {
            try digest.withUnsafeBytes { try bindBlob($0, index) }
        }

        private func bindBlob(_ bytes: UnsafeRawBufferPointer, _ index: Int32) throws {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            try check(sqlite3_bind_blob(value, index, bytes.baseAddress, Int32(bytes.count), transient))
        }

        func bindPath(_ path: String) throws {
            // Hash raw bytes so canonically equivalent names need not share a bucket. The hash
            // has process-local seeding and is never persisted. SQL checks the full BINARY key.
            var name = path
            var hasher = Hasher()
            name.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
            try bind(Int64(hasher.finalize()), 1)
            try bind(path, 2)
        }

        func step() throws -> Bool {
            switch sqlite3_step(value) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            case let result: throw result == SQLITE_CONSTRAINT ? Failure.conflict : Failure.database(result)
            }
        }

        func bind(_ string: String?, _ index: Int32) throws {
            guard let string else { return try check(sqlite3_bind_null(value, index)) }
            guard let count = Int32(exactly: string.utf8.count) else { throw Failure.limit }
            // SQLITE_TRANSIENT makes SQLite copy Swift's temporary UTF-8 buffer before it goes away.
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            try check(sqlite3_bind_text(value, index, string, count, transient))
        }

        private func bind(_ date: Date?, _ index: Int32) throws {
            guard let date else { return try check(sqlite3_bind_null(value, index)) }
            guard date.timeIntervalSinceReferenceDate.isFinite else { throw Failure.invalidMember }
            try check(sqlite3_bind_double(value, index, date.timeIntervalSinceReferenceDate))
        }

        /// A single Character can span thousands of combining marks. Bound the stored UTF-8
        /// without splitting a scalar, or letting a diagnostic prevent the failure checkpoint.
        private func diagnostic(_ problem: String?) -> String? {
            guard let problem, problem.utf8.count > maximumProblemBytes else { return problem }
            let bytes = problem.utf8
            var end = bytes.index(bytes.startIndex, offsetBy: maximumProblemBytes)
            while bytes[end] & 0xc0 == 0x80 { bytes.formIndex(before: &end) }
            return String(decoding: bytes[..<end], as: UTF8.self)
        }

        func write(_ member: FolderMember) throws {
            try FolderMember.validate(member.path, kind: member.kind)
            try bind(member.id.uuidString, 1)
            try bind(member.path, 2)
            try bind(member.kind.rawValue, 3)
            try bind(member.state.rawValue, 4)
            try bind(member.size.map { String($0) }, 5)
            try bind(member.modifiedAt, 6)
            try bind(String(member.bytes), 7)
            try bind(diagnostic(member.problem), 8)
            try bind(member.versionSize.map { String($0) }, 9)
            try bind(member.versionDate, 10)
            try change()
        }

        func change() throws {
            guard try !step(), sqlite3_changes(sqlite3_db_handle(value)) == 1 else { throw Failure.conflict }
            try reset()
        }

        func text(_ index: Int32) throws -> String? {
            if sqlite3_column_type(value, index) == SQLITE_NULL { return nil }
            guard sqlite3_column_type(value, index) == SQLITE_TEXT, let start = sqlite3_column_text(value, index),
                  let string = String(bytes: UnsafeBufferPointer(start: start, count: Int(sqlite3_column_bytes(value, index))),
                                      encoding: .utf8) else { throw Failure.invalidLedger }
            return string
        }

        private func number(_ index: Int32) throws -> UInt64? {
            guard let string = try text(index) else { return nil }
            guard let result = UInt64(string), String(result) == string else { throw Failure.invalidLedger }
            return result
        }

        private func date(_ index: Int32) throws -> Date? {
            let type = sqlite3_column_type(value, index)
            if type == SQLITE_NULL { return nil }
            guard type == SQLITE_FLOAT || type == SQLITE_INTEGER else { throw Failure.invalidLedger }
            let seconds = sqlite3_column_double(value, index)
            guard seconds.isFinite else { throw Failure.invalidLedger }
            return Date(timeIntervalSinceReferenceDate: seconds)
        }

        private func uuid(_ index: Int32) throws -> UUID? {
            guard let identifier = try text(index) else { return nil }
            guard let id = UUID(uuidString: identifier), identifier == id.uuidString else { throw Failure.invalidLedger }
            return id
        }

        func previous(_ child: FolderMember, parent: Int64, pass: UUID) throws -> Int64? {
            try bindPath(child.path)
            try bind(child.id, 3)
            guard try step() else { try reset(); return nil }
            // The new UUID does not identify an existing observation. It cannot claim another row.
            guard try text(1) == child.kind.rawValue, sqlite3_column_int64(value, 2) == parent,
                  let seen = try uuid(3), seen != pass, sqlite3_column_int(value, 6) == 0 else { throw Failure.conflict }
            if child.kind == .file {
                guard try number(4) == child.size, try date(5) == child.modifiedAt else { throw Failure.conflict }
            }
            let sequence = sqlite3_column_int64(value, 0)
            try reset()
            return sequence
        }

        /// changedPartials adds the first listed size and time after the member columns. A link or
        /// a directory now at this name is a change too, even though the walk skips links.
        func partial(at path: String, contradicting entry: RemoteEntry) throws -> FolderMember? {
            try bindPath(path)
            guard try step() else { try reset(); return nil }
            let saved = try row().member
            let size = try number(11), date = try date(12)
            try reset()
            let agrees = entry.kind == .file && entry.link == nil && entry.size == size && entry.modifiedAt == date
            return agrees ? nil : saved
        }

        /// restore's join adds the parent's path, kind, state and seal after the member columns.
        func validateDiscovery(of child: FolderMember) throws {
            _ = try uuid(15)
            guard sqlite3_column_type(value, 11) != SQLITE_NULL else { return }
            guard let seen = try uuid(12), let parent = try text(16), try text(17) == "directory",
                  child.isChild(of: parent) else { throw Failure.invalidLedger }
            if try text(18) == "complete" {
                guard try uuid(19) == seen else { throw Failure.invalidLedger }
            }
            _ = try number(13)
            _ = try date(14)
        }

        func row() throws -> Row {
            let sequence = sqlite3_column_int64(value, 0)
            guard sequence > 0, sequence <= Int64(maximumCount),
                  sqlite3_column_bytes(value, 8) <= Int32(maximumProblemBytes),
                  let id = try uuid(1),
                  let path = try text(2), let kind = try text(3).flatMap(FolderMember.Kind.init(rawValue:)),
                  let state = try text(4).flatMap(FolderMember.State.init(rawValue:)),
                  let bytes = try number(7) else { throw Failure.invalidLedger }
            try FolderMember.validate(path, kind: kind)
            let member = try FolderMember(id: id, path: path, kind: kind, size: number(5), modifiedAt: date(6),
                                          state: state, bytes: bytes, problem: text(8), versionSize: number(9), versionDate: date(10))
            return Row(sequence: sequence, member: member)
        }
    }
}
