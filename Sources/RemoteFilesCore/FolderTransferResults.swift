import Foundation

/// A file in a folder transfer, or a folder that isn't complete, as the job's ledger last recorded it.
public struct FolderTransferResult: Identifiable, Sendable {
    /// Each of them is in exactly one group. Skipped items have no record, only a count.
    public enum Group: CaseIterable, Sendable { case failed, unconfirmed, skipped, notFinished, completed }

    public let id: UUID
    /// Relative to the chosen folder, whose own path is empty.
    public let path: String
    public let isFolder: Bool
    public let size: UInt64?
    public let reason: String?
    /// A running transfer is sending or downloading this file.
    public let inFlight: Bool
}

/// Some rows of one group. The counts come from the same state of the ledger.
public struct FolderTransferResults: Sendable {
    public struct Counts: Equatable, Sendable {
        public let failed, unconfirmed, skipped, notFinished, completed: Int

        public init(failed: Int = 0, unconfirmed: Int = 0, skipped: Int = 0, notFinished: Int = 0, completed: Int = 0) {
            self.failed = failed
            self.unconfirmed = unconfirmed
            self.skipped = skipped
            self.notFinished = notFinished
            self.completed = completed
        }

        public subscript(_ group: FolderTransferResult.Group) -> Int {
            switch group {
            case .failed: failed
            case .unconfirmed: unconfirmed
            case .skipped: skipped
            case .notFinished: notFinished
            case .completed: completed
            }
        }
    }

    public let counts: Counts
    public var rows: [FolderTransferResult]
    /// Where the next rows start. Nil at the end of the folder.
    public let next: Int64?
    /// Read from a running transfer.
    public let isLive: Bool

    public init(counts: Counts, rows: [FolderTransferResult] = [], next: Int64? = nil, isLive: Bool = false) {
        self.counts = counts
        self.rows = rows
        self.next = next
        self.isLive = isLive
    }

    static let pageLength = 100
    /// Sequence numbers covered by one query, so that a rare result never takes one long scan.
    static let span: Int64 = 2000
}

/// What only the running worker knows about its files.
struct FolderLiveFiles {
    var inFlight: Set<UUID> = []
    /// The ledger has them as failed, but they wait for another attempt.
    var retrying: Set<UUID> = []
}

extension FolderMember {
    /// A running transfer can still finish every file that it hasn't given up on.
    func group(live: FolderLiveFiles?) -> FolderTransferResult.Group? {
        switch state {
        case .complete, .confirmed: kind == .file ? .completed : nil
        case .failed: live?.retrying.contains(id) == true ? .notFinished : .failed
        case .writing, .publishing: live == nil ? .unconfirmed : .notFinished
        case .pending, .started: .notFinished
        }
    }
}

/// Keeps a stopped job's ledger open while its results are on screen. A running job's results come from
/// its worker, because a second connection could make one of the worker's commits fail.
actor FolderResultsReader {
    private let ledger: FolderLedger
    private let stagedSkips: Int
    private let totals: FolderLedger.Totals

    init(_ job: FolderTransfer, in locations: FolderLocal) throws {
        ledger = try FolderLedger(directory: locations.ledger, restoring: job)
        stagedSkips = job.direction == .upload ? job.skipped : 0
        totals = try ledger.totals()
        guard totals.files >= job.files, totals.completedFiles >= job.completedFiles else { throw FolderTransferFailure.invalid }
    }

    /// The job's row can be older than its ledger, such as when iOS ended the app during a transfer.
    nonisolated func corrected(_ job: FolderTransfer) -> FolderTransfer? { try? job.counting(totals, stagedSkips: stagedSkips) }

    func results(in group: FolderTransferResult.Group?, after: Int64, limit: Int) throws -> FolderTransferResults {
        try ledger.results(in: group, after: after, limit: limit, stagedSkips: stagedSkips)
    }

    func close() { try? ledger.close() }
}
