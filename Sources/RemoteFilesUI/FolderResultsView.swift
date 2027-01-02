#if os(iOS)
import SwiftUI
import RemoteFilesCore

extension FolderTransferResult.Group {
    var title: String {
        switch self {
        case .failed: "Failed"
        case .unconfirmed: "Unconfirmed"
        case .skipped: "Skipped"
        case .notFinished: "Not Finished"
        case .completed: "Completed"
        }
    }
}

extension FolderTransferResult {
    func statusLabel(in group: Group, of direction: FolderTransfer.Direction, isLive: Bool) -> String? {
        switch group {
        case .failed: reason ?? "This item couldn’t be transferred."
        case .unconfirmed: reason ?? "The server may already have saved this file."
        case .notFinished:
            if inFlight { direction == .upload ? "Being sent" : "Being downloaded" } else { isLive ? "Waiting" : "Not finished" }
        case .skipped, .completed: nil
        }
    }
    var detailLabel: String? {
        isFolder ? "Folder" : size.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) }
    }
}

/// What one results screen shows. A late read never replaces a newer one.
@MainActor @Observable final class FolderResultsLoader {
    private let queue: any FolderTransferQueue
    private let id: UUID
    private let group: FolderTransferResult.Group?
    private(set) var results: FolderTransferResults?
    private(set) var problem: String?
    private var wanted = 1
    private var attempt = 0
    @ObservationIgnored private var latest = 0

    init(queue: any FolderTransferQueue, id: UUID, group: FolderTransferResult.Group? = nil) {
        self.queue = queue
        self.id = id
        self.group = group
    }

    var hasMore: Bool {
        guard let group, let results else { return false }
        return results.next != nil && results.rows.count < results.counts[group]
    }

    /// Reads every row on screen again, so that the rows and the counts stay in step.
    func load() async {
        latest += 1
        let read = latest
        do {
            var page = try await queue.results(id, in: group, after: 0), pages = 1
            while pages < wanted, let next = page.next {
                var more = try await queue.results(id, in: group, after: next)
                more.rows.insert(contentsOf: page.rows, at: 0)
                page = more
                pages += 1
            }
            guard read == latest, !Task.isCancelled else { return }
            results = page
            problem = nil
        } catch {
            guard read == latest, !Task.isCancelled, !(error is CancellationError) else { return }
            results = nil
            problem = error.localizedDescription
        }
    }

    // Both only change the trigger. A read of their own could outlast the screen and open the ledger again.
    func showMore() { wanted += 1 }
    func tryAgain() { attempt += 1 }

    /// A running transfer moves files between groups without any notice.
    func follow() async {
        await load()
        while !Task.isCancelled, results?.isLive == true {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            await load()
        }
    }

    /// Reload when the transfer starts, stops or changes, when a window comes back to the foreground, and when asked.
    struct Trigger: Equatable {
        let stopped: FolderTransfer?
        let isForeground: Bool
        let wanted, attempt: Int
    }
    var trigger: Trigger {
        Trigger(stopped: queue.activeID == id ? nil : queue.items.first { $0.id == id }, isForeground: queue.isForeground,
                wanted: wanted, attempt: attempt)
    }
}

private extension View {
    func following(_ loader: FolderResultsLoader) -> some View {
        task(id: loader.trigger) { if loader.trigger.isForeground { await loader.follow() } }
            // After an unlock, the app can reach the front before its files can be read.
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                loader.tryAgain()
            }
    }
}

struct FolderResultsView: View {
    let model: AppModel
    let queue: any FolderTransferQueue
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    private var item: FolderTransfer? { queue.items.first { $0.id == id } }

    var body: some View {
        NavigationStack {
            if let item {
                FolderResultsSummary(model: model, queue: queue, item: item, loader: FolderResultsLoader(queue: queue, id: id))
                    .navigationDestination(for: FolderTransferResult.Group.self) { group in
                        FolderResultsList(queue: queue, id: id, group: group, loader: FolderResultsLoader(queue: queue, id: id, group: group))
                    }
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            }
        }
        .folderUploadReview(in: model, isOnTop: true)
        .signInSheet(model.signIn)
        .modifier(WindowErrorAlert(model: model, onSheet: true, onResults: true))
        .onAppear { model.folderResultsCover = true }
        // The stack stays on screen while it shows a group, so this is the end of every read.
        .onDisappear {
            model.folderResultsCover = false
            queue.closeResults(id)
        }
        .onChange(of: item?.hasResults == true, initial: true) { _, readable in if !readable { dismiss() } }
    }
}

private struct FolderResultsSummary: View {
    let model: AppModel
    let queue: any FolderTransferQueue
    let item: FolderTransfer
    @State var loader: FolderResultsLoader
    @State private var starting = false
    @AccessibilityFocusState private var statusFocused: Bool

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(RemotePath.displayName(item.name)).font(.headline)
                    Text(RemotePath.displayName(item.remotePath)).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.stateLabel).font(.headline)
                    Text(item.progressLabel).monospacedDigit()
                    if let message = item.message { Text(message) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($statusFocused)
                .accessibilityIdentifier("folder-results-status")
            }
            if queue.activeID != item.id { nextStep }
            Section {
                if let counts = loader.results?.counts {
                    ForEach(FolderTransferResult.Group.allCases, id: \.self) { group in
                        let count = LabeledContent(group.title, value: counts[group].formatted())
                        if group == .skipped || counts[group] == 0 { count.accessibilityElement(children: .combine) }
                        else { NavigationLink(value: group) { count }.accessibilityIdentifier("folder-group-\(group)") }
                    }
                } else { FolderResultsStatus(loader: loader) }
            } footer: {
                if item.skipped > 0 { Text("Links and special files are skipped.") }
            }
        }
        .font(.subheadline)
        .accessibilityIdentifier("folder-results")
        .navigationTitle("Transfer Results")
        .navigationBarTitleDisplayMode(.inline)
        .following(loader)
    }

    @ViewBuilder private var nextStep: some View {
        let problem = model.folderTransferProblem(for: item.profile)
        if item.canRetryFailed {
            Section {
                Button("Retry Failed", systemImage: "arrow.clockwise") {
                    starting = true
                    let target = model.folderTransferTarget(item.profile)
                    Task {
                        await model.startFolderTransfer(.retry(item.id), to: target)
                        starting = false
                        // The button goes away once the transfer starts.
                        if queue.activeID == item.id { statusFocused = true }
                    }
                }
                .disabled(starting || problem != nil || !model.isForeground || model.isDisconnecting)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tries failed and unfinished items again. Completed files are kept.")
                    if let problem { Text(problem) }
                }
            }
        } else if item.canRetry, item.awaitingConfirmation > 0 {
            Section {
                FolderReviewControls(model: model, item: item)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.discoveryComplete && item.trusted != nil
                        ? "Review these files first. Nothing else can be sent until you do." : item.recoveryLabel ?? "")
                    if let problem { Text(problem) }
                }
            }
        }
    }
}

private struct FolderResultsList: View {
    let queue: any FolderTransferQueue
    let id: UUID
    let group: FolderTransferResult.Group
    @State var loader: FolderResultsLoader

    var body: some View {
        List {
            if let item = queue.items.first(where: { $0.id == id }), let results = loader.results {
                ForEach(results.rows) { result in
                    VStack(alignment: .leading, spacing: 4) {
                        // Never cut. Two long names can differ only in the middle.
                        Text(RemotePath.displayName(result.path.isEmpty ? item.name : result.path))
                        if let detail = result.detailLabel { Text(detail).font(.footnote).foregroundStyle(.secondary) }
                        if let status = result.statusLabel(in: group, of: item.direction, isLive: results.isLive) {
                            Text(status).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("folder-result")
                }
                if loader.hasMore {
                    Button("Show More") { loader.showMore() }
                        .accessibilityIdentifier("folder-results-more")
                } else if results.rows.isEmpty {
                    Text("No files are in this group now.").foregroundStyle(.secondary)
                }
            } else { FolderResultsStatus(loader: loader) }
        }
        .listStyle(.plain)
        .accessibilityIdentifier("folder-results-\(group)")
        .navigationTitle(group.title)
        .navigationBarTitleDisplayMode(.inline)
        .following(loader)
    }
}

/// Never show a count that couldn't be read.
private struct FolderResultsStatus: View {
    let loader: FolderResultsLoader
    var body: some View {
        if let problem = loader.problem {
            Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            Button("Try Again", systemImage: "arrow.clockwise") { loader.tryAgain() }
        } else { ProgressView("Reading results…") }
    }
}
#endif
