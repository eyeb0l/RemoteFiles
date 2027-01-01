#if os(iOS)
import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import RemoteFilesCore

// MARK: - The Transfers list

struct TransferActivityView: View {
    enum ListKind { case downloads, transfers, folders }
    let model: AppModel
    @State var selection: ListKind
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        Group {
            switch selection {
            case .downloads: DownloadsView(model: model)
            case .transfers: TransfersView(model: model)
            case .folders: FolderTransfersView(model: model)
            }
        }
        .safeAreaInset(edge: .top) {
            Group {
                if typeSize.isAccessibilitySize { picker.pickerStyle(.menu) }
                else { picker.pickerStyle(.segmented) }
            }
            .padding(.horizontal).padding(.vertical, 6).background(.bar)
        }
    }
    private var picker: some View {
        Picker("Activity", selection: $selection) {
            Text("Downloads").tag(ListKind.downloads)
            Text("Uploads & Copies").tag(ListKind.transfers)
            if model.supportsFolderTransfers { Text("Folders").tag(ListKind.folders) }
        }
    }
}

struct TransfersView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List {
            if let queue = model.transfers {
                let failed = queue.items.filter { $0.state == .failed && !$0.nameTaken && !queue.isActive($0.id) }
                if failed.count > 1 {
                    Button("Retry Failed Transfers") { model.retryTransfers(failed) }.disabled(!model.canTransfer)
                }
                if let error = queue.persistenceError { Text(error).foregroundStyle(.red) }
                if queue.items.isEmpty {
                    ContentUnavailableView("No Transfers", systemImage: "arrow.up.arrow.down.circle",
                        description: Text("Choose Upload Files in a folder’s menu, or touch and hold a file and choose Copy to Server… to send it to another server."))
                        .listRowSeparator(.hidden)
                }
                Section {
                    ForEach(queue.items) { item in
                        TransferRow(item: item, telemetry: queue.telemetry(for: item.id),
                                    isActive: queue.isActive(item.id), canRetry: model.canTransfer,
                                    pause: { model.pauseTransfer(item.id) },
                                    cancel: { queue.cancel(item.id) },
                                    retry: { model.retryTransfer(item, conflict: $0) },
                                    remove: { model.removeTransfer(item) })
                    }
                } footer: {
                    // Only while it matters: nothing is running once the list is all results.
                    if queue.items.contains(where: \.isPending) {
                        Text(model.backgroundTransfers.status)
                            .font(.footnote).foregroundStyle(.secondary)
                            .padding(.top, 8)
                    }
                }
            } else if let error = model.transferError ?? model.downloadError { Text(error).foregroundStyle(.red) }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemBackground))
        .presentationBackground(Color(uiColor: .systemBackground))
        .navigationTitle("Transfers")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            if model.transfers?.items.contains(where: { $0.state == .completed || $0.state == .cancelled }) == true {
                ToolbarItem(placement: .bottomBar) {
                    Button("Clear Finished") { model.transfers?.removeFinished() }
                }
            }
        }
        .modifier(deleteAllAction)
        .onAppear { model.transferProblemsSeen() }
        .onChange(of: model.transfers?.items.count) { model.transferProblemsSeen() }
    }
    var deleteAllAction: DeleteAllLocalFilesAction {
        let folders = model.supportsFolderTransfers ? " Folder transfers are managed separately in Folders and won’t be affected." : ""
        return DeleteAllLocalFilesAction(title: "Remove all uploads and copies in this list?",
            message: "This cancels queued and active uploads and copies in this list and clears their history. Files already sent stay on their servers." + folders,
            isAvailable: model.transfers?.items.isEmpty == false) { [queue = model.transfers, transport = model.uploadTransport] in
            queue?.removeAll(service: transport)
        }
    }
}

/// Only visible, active rows need a clock. Expire stale estimates even when the transport falls silent.
struct TransferTelemetryView: View {
    let telemetry: TransferTelemetry
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let labels = telemetry.snapshot().labels()
            if !labels.isEmpty {
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize {
                        Text(labels.joined(separator: " · ")).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(labels.indices, id: \.self) { Text(labels[$0]) }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}

extension ManagedTransfer {
    func copyRouteLabel(idiom: UIUserInterfaceIdiom) -> String? {
        guard isCopy, let copyRoute, state == .transferring || state == .completed else { return nil }
        switch copyRoute {
        case .directOnServer:
            return state == .completed ? "Copied directly on server" : "Copying directly on server"
        case .relayedThroughDevice:
            let device = idiom == .pad ? "iPad" : "iPhone"
            return (state == .completed ? "Relayed" : "Relaying") + " through this " + device
        }
    }
}

struct TransferRow: View {
    @ScaledMetric(relativeTo: .body) private var iconColumn = RemoteFilesStyle.iconColumn
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let item: ManagedTransfer
    let telemetry: TransferTelemetry?
    let isActive: Bool
    let canRetry: Bool
    let pause: () -> Void
    let cancel: () -> Void
    let retry: (UploadConflictPolicy?) -> Void
    let remove: () -> Void
    private var progress: DownloadProgress { telemetry?.progress ?? item.progress }
    private var stateText: String {
        switch item.state {
        case .transferring: return progress.transferLabel()
        case .completed: return item.isCopy ? "Copied" : "Uploaded"
        case .failed where item.nameTaken: return "Name Taken"
        default: return item.state.rawValue.capitalized
        }
    }
    private var symbol: String {
        switch item.state {
        case .completed: return "checkmark.circle.fill"
        case .transferring: return item.isCopy ? "arrow.left.arrow.right.circle" : "arrow.up.circle"
        case .paused: return "pause.circle"
        case .queued: return "clock"
        default: return "exclamationmark.circle"
        }
    }
    private var symbolColor: Color {
        switch item.state {
        case .completed: return .green
        case .transferring, .queued, .paused: return .secondary
        default: return .orange
        }
    }
    /// Where it is going: the folder first, since a long server name is what gets cut short.
    private var route: String { "\(RemotePath.displayName(RemotePath.name(of: item.directory))) on \(item.destination.name)" }
    /// Where a copy from another server came from.
    private var origin: String? {
        guard let source = item.sourceProfile, source.id != item.destination.id else { return nil }
        return "From \(source.name)"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(symbolColor)
                    .frame(width: iconColumn).accessibilityHidden(true)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 2) {
                    Text(RemotePath.displayName(item.filename))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2).truncationMode(.middle)
                    Text("\(stateText) · \(route)")
                        .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize || item.state == .transferring ? nil : 1)
                    if let origin {
                        Text(origin).font(.footnote).foregroundStyle(.secondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1).truncationMode(.middle)
                    }
                }
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 8)
                    trailingAction
                }
            }
            if dynamicTypeSize.isAccessibilitySize, item.state != .completed {
                HStack(spacing: 12) { trailingAction }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if item.state == .transferring {
                ThinProgress(fraction: progress.fraction)
                if let telemetry { TransferTelemetryView(telemetry: telemetry) }
            }
            if let disclosure = item.copyRouteLabel(idiom: UIDevice.current.userInterfaceIdiom) {
                Text(disclosure).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if item.keepsPartialBytes, !item.nameTaken {
                Text(item.state == .paused ? item.progress.transferLabel() : "\(item.progress.transferLabel()). Retry continues from there.")
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let message = item.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Remove", systemImage: "trash", role: .destructive, action: remove).tint(.red)
        }
        .contextMenu { Button("Remove", systemImage: "trash", role: .destructive, action: remove) }
        .accessibilityActions { Button("Remove", action: remove) }
        .sensoryFeedback(.success, trigger: item.state) { _, new in new == .completed }
    }
    @ViewBuilder private var trailingAction: some View {
        Group {
            switch item.state {
            case .completed: EmptyView()
            case .paused:
                Button { retry(nil) } label: { IconTarget(symbol: "play.circle") }.accessibilityLabel("Resume Transfer").disabled(!canRetry || isActive)
            case .queued, .transferring:
                Button(action: pause) { IconTarget(symbol: "pause.circle") }.accessibilityLabel("Pause Transfer")
                Button(role: .destructive, action: cancel) { IconTarget(symbol: "xmark.circle") }.accessibilityLabel("Cancel")
            case .failed where item.nameTaken:
                // The bytes are already on the server; either answer only gives them a name.
                Menu {
                    Button("Replace", systemImage: "arrow.triangle.2.circlepath", role: .destructive) { retry(.replace) }
                    Button("Keep Both", systemImage: "plus.square.on.square") { retry(.keepBoth) }
                } label: { IconTarget(symbol: "questionmark.circle") }
                    .accessibilityLabel("Name Taken: Replace or Keep Both").disabled(!canRetry || isActive)
            default:
                Button { retry(nil) } label: { IconTarget(symbol: "arrow.clockwise") }.accessibilityLabel("Retry").disabled(!canRetry || isActive)
            }
        }
        .buttonStyle(.borderless)
    }
}

/// What uploads and copies are doing, as a button in the navigation bar: a ring that fills while they run,
/// a mark when one needs attention or has just finished. It opens Transfers. Kept small and apart from the
/// screens that show it, so a transfer's progress redraws only this, and in the bar rather than over the
/// content, so that starting a transfer covers nothing and takes no folder away.
struct TransferStatus: ToolbarContent {
    let model: AppModel
    /// Home shows it whenever there is anything in the list; a folder only while there is something to say.
    var whenListed = false
    var body: some ToolbarContent {
        // The item itself comes and goes: an empty one would still draw its place in the bar.
        if TransferStatusButton.isShown(model, whenListed: whenListed) {
            ToolbarItem(placement: .primaryAction) { TransferStatusButton(model: model) }
        }
    }
}

struct TransferStatusButton: View {
    let model: AppModel
    static func isShown(_ model: AppModel, whenListed: Bool) -> Bool {
        if let folders = model.folderTransfers {
            // While running, observe only the worker's lifetime here. The button
            // reads its progress separately, without rebuilding the folder's bar.
            if folders.activeID != nil || model.folderTransferNotice != nil || (whenListed && !folders.items.isEmpty) { return true }
        }
        if model.downloads?.hasPendingDownloads == true { return true }
        guard let queue = model.transfers else { return false }
        return queue.hasPendingTransfers || model.unseenTransferProblems > 0
            || model.transferNotice != nil || (whenListed && queue.hasTransfers)
    }
    var body: some View {
        if let folders = model.folderTransfers, folders.activeID != nil {
            FolderStatusButton(model: model, queue: folders)
        } else { fileStatus }
    }
    private var fileStatus: some View {
        let pending = model.transfers?.items.filter(\.isPending) ?? []
        let problems = model.unseenTransferProblems
        let finished = model.transferNotice
        let downloads = model.downloads?.items.filter(\.isPending) ?? []
        let notice = model.folderTransferNotice
        let folders = pending.isEmpty && downloads.isEmpty && problems == 0 && finished == nil &&
            (notice != nil || (model.folderTransfers?.items.isEmpty == false && model.transfers?.hasTransfers != true))
        let fileLabel = !downloads.isEmpty && pending.isEmpty ? "Downloads, \(downloads.count) in progress" : Self.label(pending: pending, problems: problems, finished: finished)
        return Button {
            if folders { model.sheet = .folderTransfers }
            else { model.sheet = pending.isEmpty && !downloads.isEmpty ? .downloads : .transfers }
        } label: {
            Group {
                if folders {
                    if notice?.needsAttention == true { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }
                    else if notice?.state == .completed { Image(systemName: "checkmark.circle").foregroundStyle(.green) }
                    else if notice?.state == .paused { Image(systemName: "pause.circle") }
                    else { Image(systemName: "folder") }
                } else if !pending.isEmpty { TransferRing(symbol: downloads.isEmpty ? "arrow.up" : "arrow.up.arrow.down", fraction: Self.fraction(of: pending)) }
                else if let first = downloads.first { TransferRing(symbol: "arrow.down", fraction: first.progress.fraction) }
                else if problems > 0 { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }
                else if finished != nil { Image(systemName: "checkmark.circle").foregroundStyle(.green) }
                else { Image(systemName: "arrow.up.arrow.down.circle") }
            }
            .contentTransition(.symbolEffect(.replace))
        }
        .accessibilityLabel(folders ? notice?.activityLabel ?? "Folder Transfers" : fileLabel)
        .accessibilityIdentifier("transfer-manager")
        .sensoryFeedback(.success, trigger: finished) { _, new in new != nil }
    }
    static func label(pending: [ManagedTransfer], problems: Int, finished: String?) -> String {
        if !pending.isEmpty {
            let percent = fraction(of: pending).map { ", \(Int(($0 * 100).rounded())) percent" } ?? ""
            return "Transfers, \(pending.count) in progress\(percent)"
        }
        if problems > 0 { return problems == 1 ? "Transfers, one needs attention" : "Transfers, \(problems) need attention" }
        return finished.map { "Transfers, \($0)" } ?? "Transfers"
    }
    /// Across everything still to do; unknown while any size is.
    static func fraction(of pending: [ManagedTransfer]) -> Double? {
        var sent: UInt64 = 0, total: UInt64 = 0
        for item in pending {
            guard let expected = item.expectedBytes else { return nil }
            sent += min(item.sentBytes, expected); total += expected
        }
        return total == 0 ? nil : Double(sent) / Double(total)
    }
}

/// Folder progress comes from one coalesced parent. Retain its ring while a
/// file result needs attention, without walking either file queue for progress.
struct FolderActivityStatus {
    enum Badge { case attention, success }
    let item: FolderTransfer?
    let badge: Badge?
    let label: String
    var hint: String { badge == nil ? "Opens Folder Transfers." : "Opens Uploads and Copies." }

    @MainActor init(model: AppModel, queue: any FolderTransferQueue) {
        item = queue.activeItem
        let problems = model.unseenTransferProblems
        let finished = model.transferNotice
        let alsoFiles = model.downloads?.hasPendingDownloads == true || model.transfers?.hasPendingTransfers == true
        var parts: [String] = []
        if problems > 0 { parts.append(TransferStatusButton.label(pending: [], problems: problems, finished: nil)) }
        if let finished { parts.append(finished) }
        if let item, !item.transferring {
            // A stopped worker may still release its entire reservation. Don't
            // announce a removal or reselection action before it has drained.
            parts.append("\(item.directionLabel), \(RemotePath.displayName(item.name)), \(item.stateLabel), finishing up")
        } else { parts.append(item?.activityLabel ?? "Folder Transfers") }
        if alsoFiles { parts.append("Other transfers in progress") }
        label = parts.joined(separator: ". ")
        badge = problems > 0 ? .attention : finished == nil ? nil : .success
    }
    @MainActor func open(in model: AppModel) {
        model.sheet = badge == nil ? .folderTransfers : .transfers
    }
}

private struct FolderStatusButton: View {
    let model: AppModel
    let queue: any FolderTransferQueue
    var body: some View {
        let status = FolderActivityStatus(model: model, queue: queue)
        Button { status.open(in: model) } label: {
            HStack(spacing: 4) {
                if let item = status.item, item.transferring {
                    TransferRing(symbol: item.direction == .upload ? "arrow.up" : "arrow.down", fraction: item.fileFraction)
                } else { Image(systemName: "clock") }
                switch status.badge {
                case .attention: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case nil: EmptyView()
                }
            }
        }
        .accessibilityLabel(status.label)
        .accessibilityHint(status.hint)
        .accessibilityIdentifier("transfer-manager")
        .sensoryFeedback(.success, trigger: model.transferNotice) { _, new in new != nil }
    }
}

/// A small ring that fills as bytes are confirmed, around an arrow that says which way they are going.
private struct TransferRing: View {
    let symbol: String
    let fraction: Double?
    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.3), lineWidth: 2.5)
            if let fraction {
                Circle().trim(from: 0, to: max(0.03, min(1, fraction)))
                    .stroke(RemoteFilesStyle.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.2), value: fraction)
            }
            Image(systemName: symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(RemoteFilesStyle.accent)
        }
        .frame(width: 22, height: 22)
    }
}

// MARK: - Choosing files to upload

/// The system's file browser, asked for copies: the files it returns are the app's own to move into the
/// transfer queue, and the originals stay where they are.
struct UploadFilePicker: UIViewControllerRepresentable {
    let picked: ([URL]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(picked: picked) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        controller.allowsMultipleSelection = true
        controller.shouldShowFileExtensions = true
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let picked: ([URL]) -> Void
        init(picked: @escaping ([URL]) -> Void) { self.picked = picked }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { picked(urls) }
    }
}

/// A photo or video chosen from the library, as the file the library hands over: the original's bytes in
/// its current format, copied to a folder of its own because the library's file goes when the hand-over ends.
struct PickedLibraryFile: Transferable {
    let url: URL
    static let folderPrefix = "remotefiles-picked-"

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try PickedLibraryFile(copying: $0.file) }
        FileRepresentation(importedContentType: .image) { try PickedLibraryFile(copying: $0.file) }
    }
    private init(copying file: URL) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(Self.folderPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent(file.lastPathComponent)
        do { try FileManager.default.copyItem(at: file, to: url) }
        catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Removes copies a previous run of the app made and never queued, as when it was closed while asking
    /// about a taken name. Called once a process, before anything can be chosen.
    static func removeAbandoned(in directory: URL = FileManager.default.temporaryDirectory) {
        let children = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for child in children where child.lastPathComponent.hasPrefix(folderPrefix) { try? FileManager.default.removeItem(at: child) }
    }

    /// The copies of what was chosen, in the order chosen, and how many items couldn't be loaded.
    static func load(_ items: [PhotosPickerItem]) async -> (files: [URL], failed: Int) {
        var files: [URL] = [], failed = 0
        for item in items {
            if Task.isCancelled { break }
            if let picked = try? await item.loadTransferable(type: PickedLibraryFile.self) { files.append(picked.url) } else { failed += 1 }
        }
        return (files, failed)
    }
}

/// Copies files dragged in from another app into the queue's own folder. A provider's file exists only
/// until its handler returns, so each is copied there and then.
enum UploadDrop {
    static let types = [UTType.item]
    /// What a link or a selection of text is offered as. Styled text comes as an archive of itself as well.
    private static func isTextOrLink(_ type: UTType) -> Bool {
        type.conforms(to: .url) || type.conforms(to: .text) || [UTType.flatRTFD, .rtfd, .webArchive].contains { type.conforms(to: $0) }
    }

    /// What to say of dropped items that were left out, or nil if none was. One that isn't a file (a folder,
    /// a link, selected text) is a different matter from a file that couldn't be read, as one in iCloud that
    /// didn't arrive, and the second is not told that folders can't be uploaded.
    static func message(skipped: Int, unread: Int, supportsFolders: Bool = false) -> String? {
        var said: [String] = []
        if skipped > 0 {
            said.append(skipped == 1 ? "One item wasn’t a file and wasn’t uploaded."
                : "\(skipped) items weren’t files and weren’t uploaded.")
            said.append(supportsFolders ? "To send a folder, choose Upload Folder in Folder actions." : "Folders can’t be uploaded yet.")
        }
        if unread > 0 {
            said.append(unread == 1 ? "One file couldn’t be read and wasn’t uploaded." : "\(unread) files couldn’t be read and weren’t uploaded.")
        }
        return said.isEmpty ? nil : said.joined(separator: " ")
    }

    /// Whether what a provider handed over is a regular file, or nil if that can't be told: only something
    /// known not to be one is a folder, and anything that can't be looked at is a file that couldn't be read.
    static func isRegularFile(_ url: URL) -> Bool? { (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile }

    /// Calls `done` on the main actor with the copies made, how many dropped items were not files, and how
    /// many were files that could not be read.
    @MainActor static func load(_ providers: [NSItemProvider], into folder: URL,
                                done: @escaping @MainActor ([URL], _ skipped: Int, _ unread: Int) -> Void) {
        let results = Results()
        let group = DispatchGroup()
        for (index, provider) in providers.enumerated() {
            group.enter()
            // A folder of its own for each, so two files of one name don't collide before they are queued.
            let place = folder.appendingPathComponent("\(index)", isDirectory: true)
            // A dragged link or piece of selected text is not a file someone meant to send. A file says so by
            // offering a file URL beside its contents, or failing that by having contents that aren't text, or a
            // name and no link: a link to a page can come with the page's title as its name and its address as text.
            let types = provider.registeredContentTypes
            let offersLink = types.contains { $0.conforms(to: .url) && !$0.conforms(to: .fileURL) }
            let isFile = types.contains { $0.conforms(to: .fileURL) } || !types.allSatisfy(Self.isTextOrLink)
                || (provider.suggestedName != nil && !offersLink)
            // A provider answers for the types it registered, not for one they conform to, so it is asked
            // for its own: the first that is file contents and not a reference to them.
            guard isFile, let content = types.first(where: { $0.conforms(to: .data) && !$0.conforms(to: .url) }) else {
                results.skip(); group.leave(); continue
            }
            // The file handed over has a made-up name unless the provider suggests one. Its file URL has the real one.
            let copy: @Sendable (String?) -> Void = { original in
                _ = provider.loadFileRepresentation(forTypeIdentifier: content.identifier) { url, _ in
                    defer { group.leave() }
                    guard let url, let isFile = Self.isRegularFile(url) else { results.fail(); return }
                    guard isFile else { results.skip(); return }
                    let suggested = provider.suggestedName.map { suggested in
                        // The suggestion often lacks the extension the file itself has.
                        url.pathExtension.isEmpty || suggested.hasSuffix("." + url.pathExtension) ? suggested : suggested + "." + url.pathExtension
                    }
                    let name = [suggested, original].compactMap { $0 }.first(where: UploadRequest.isValidName) ?? url.lastPathComponent
                    do {
                        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
                        let copy = place.appendingPathComponent(name)
                        try FileManager.default.copyItem(at: url, to: copy)
                        results.add(copy, at: index)
                    } catch { results.fail() }
                }
            }
            if provider.suggestedName == nil, types.contains(where: { $0.conforms(to: .fileURL) }) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    copy(url.flatMap { $0.isFileURL ? $0.lastPathComponent : nil })
                }
            } else { copy(nil) }
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated { done(results.files, results.skipped, results.unread) }
        }
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var copies: [(Int, URL)] = []
        private var missed = 0, failed = 0
        var files: [URL] { lock.withLock { copies.sorted { $0.0 < $1.0 }.map(\.1) } }
        var skipped: Int { lock.withLock { missed } }
        var unread: Int { lock.withLock { failed } }
        func add(_ url: URL, at index: Int) { lock.withLock { copies.append((index, url)) } }
        func skip() { lock.withLock { missed += 1 } }
        func fail() { lock.withLock { failed += 1 } }
    }
}

// MARK: - Names already taken

/// Files chosen for a folder that already holds some of their names, waiting for an answer.
struct TransferConflictPrompt: Identifiable {
    let id = UUID()
    /// The names already in the folder.
    let names: [String]
    /// How many files were chosen in all.
    let total: Int
    /// The answer for the taken names, or nil to leave those files out and send the rest.
    let resolve: (UploadConflictPolicy?) -> Void
    /// Nothing is sent.
    let cancel: () -> Void
    /// The items are being moved on one server, not sent to it, and may be folders.
    var moving = false
    /// Whether what holds a name can give way to what was chosen. A folder never does, and never takes
    /// another's place.
    var canReplace = true

    var skipTitle: String? {
        guard total > names.count else { return nil }
        let noun = moving ? "Item" : "File"
        return names.count == 1 ? "Skip This \(noun)" : "Skip These \(noun)s"
    }

    func title(at size: DynamicTypeSize) -> String {
        if names.count == 1 {
            let name = RemotePath.compactDisplayName(names[0], maxCharacters: size.isAccessibilitySize ? 16 : 24)
            return size.isAccessibilitySize ? "“\(name)” already exists" : "“\(name)” is already in this folder"
        }
        let noun = moving ? "items" : "files"
        return size.isAccessibilitySize ? "\(names.count) \(noun) already exist"
            : "\(names.count) of these \(noun) are already in this folder"
    }

    func message(at size: DynamicTypeSize) -> String {
        // Leave room for all four actions. The title already names a single conflict.
        var summary = ""
        if names.count > 1 {
            let examples = names.prefix(size.isAccessibilitySize ? 1 : 3)
            summary = examples.map { RemotePath.compactDisplayName($0, maxCharacters: size.isAccessibilitySize ? 16 : 20) }
                .joined(separator: ", ")
            if names.count > examples.count { summary += " and \(names.count - examples.count) more" }
            summary += ". "
        }
        if !canReplace { return summary + "Folders can’t replace other items or be replaced. Keep Both adds a number." }
        if moving { return summary + "Replace deletes existing files or symbolic links. Keep Both adds a number." }
        return summary + "Replace overwrites existing files. Keep Both adds a number to the name."
    }
}

struct TransferConflictDialog: ViewModifier {
    @Binding var prompt: TransferConflictPrompt?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Kept while the dialog closes, when the binding is already nil.
    @State private var shown: TransferConflictPrompt?
    @State private var answered = false
    @State private var afterDismiss: (() -> Void)?
    func body(content: Content) -> some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let current = prompt ?? shown
        content
            .onChange(of: prompt?.id) { old, _ in
                guard let asked = prompt else { return }
                // A question that takes another's place is put up afresh. On an iPad the first may have
                // been put away by a tap outside it without this binding being told, and a binding that
                // was never false presents nothing new. The first, if it was never answered, is cancelled
                // here, before the binding goes false: whatever closing it then reports is about a
                // question already settled, and can't be taken for an answer to the new one.
                guard old == nil else {
                    if !answered { answered = true; shown?.cancel() }
                    prompt = nil
                    Task { @MainActor in if prompt == nil { prompt = asked } }
                    return
                }
                shown = asked; answered = false
            }
            .confirmationDialog(current?.title(at: dynamicTypeSize) ?? "",
                                isPresented: presented(!large), titleVisibility: .visible) {
                if let current {
                    if current.canReplace {
                        Button("Replace", role: .destructive) { answer { current.resolve(.replace) } }
                    }
                    Button("Keep Both") { answer { current.resolve(.keepBoth) } }
                    if let skip = current.skipTitle { Button(skip) { answer { current.resolve(nil) } } }
                    Button("Cancel", role: .cancel) { answer(current.cancel) }
                }
            } message: { Text(current?.message(at: dynamicTypeSize) ?? "") }
            // A system action sheet can omit the visible Cancel button. Only the question scrolls here.
            .sheet(isPresented: presented(large), onDismiss: {
                // A copy can dismiss the enclosing picker or present an error of its own.
                let action = afterDismiss
                afterDismiss = nil
                action?()
            }) {
                if let current = prompt ?? shown {
                    Question(prompt: current, answer: answer).coversKeyboardCommands()
                }
            }
    }
    private func presented(_ enabled: Bool) -> Binding<Bool> {
        Binding(get: { enabled && prompt != nil }, set: { presented in
            guard !presented else { return }
            // Closed without choosing counts as Cancel, including a swipe down on the sheet.
            if !answered { answered = true; (prompt ?? shown)?.cancel() }
            prompt = nil
        })
    }
    private func answer(_ action: @escaping () -> Void) {
        guard !answered else { return }
        answered = true
        if dynamicTypeSize.isAccessibilitySize {
            afterDismiss = action
            prompt = nil
        } else {
            action()
        }
    }

    struct Question: View {
        let prompt: TransferConflictPrompt
        let answer: (@escaping () -> Void) -> Void
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        var body: some View {
            VStack(spacing: 8) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(prompt.title(at: dynamicTypeSize)).font(.headline).accessibilityAddTraits(.isHeader)
                        Text(prompt.message(at: dynamicTypeSize))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                if prompt.canReplace {
                    choice("Replace", role: .destructive) { prompt.resolve(.replace) }
                }
                choice("Keep Both") { prompt.resolve(.keepBoth) }
                if let skip = prompt.skipTitle { choice(skip) { prompt.resolve(nil) } }
                choice("Cancel", role: .cancel, action: prompt.cancel)
            }
            .padding()
        }
        private func choice(_ title: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
            Button(role: role) { answer(action) } label: {
                Text(title).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            }
        }
    }
}

extension View {
    func transferConflictDialog(_ prompt: Binding<TransferConflictPrompt?>) -> some View { modifier(TransferConflictDialog(prompt: prompt)) }
}

// MARK: - Choosing where a copy goes

extension FolderListing {
    /// Only retain the requested names while checking a potentially large destination.
    func copyConflicts(for entries: [RemoteEntry]) -> [String] {
        let requested = entries.map { $0.exportFilename ?? $0.name }
        var free = Set(requested.map(RemotePathKey.init))
        for row in rows {
            free.remove(RemotePathKey(row.entry.name))
            if free.isEmpty { break }
        }
        return requested.filter { !free.contains(RemotePathKey($0)) }
    }
}

/// Picks a folder on any connection, including the one the file is on, to copy files into.
struct TransferDestinationPicker: View {
    let model: AppModel
    let source: ConnectionProfile
    let entries: [RemoteEntry]
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Place] = []
    @State private var showHidden = false
    struct Place: Hashable {
        let connectionID: UUID
        let folder: RemotePathKey
        init(connectionID: UUID, path: String) { self.connectionID = connectionID; folder = RemotePathKey(path) }
    }
    static func ancestors(of path: String) -> [RemotePathKey] {
        guard RemotePath.isAbsolute(path) else { return [] }
        return RemotePath.selfAndAncestors(of: path).dropFirst().map(RemotePathKey.init)
    }
    static func guidance(count: Int, holdsSource: Bool) -> String {
        if holdsSource {
            return count == 1 ? "This is the folder the file is in. Choose another." : "This folder contains selected files. Choose another."
        }
        return count == 1 ? "Copy Here puts the file in this folder." : "Copy Here puts the files in this folder."
    }
    private var title: String {
        entries.count == 1 ? "Copy “\(RemotePath.compactDisplayName(entries[0].exportFilename ?? entries[0].name))”" : "Copy \(entries.count) Files"
    }
    var body: some View {
        NavigationStack(path: $path) { servers }
    }
    private var servers: some View {
        List {
            Section {
                ForEach(model.metadata.connections) { profile in
                    NavigationLink(value: Place(connectionID: profile.id, path: profile.startingDirectory)) {
                        LocationRow(name: profile.name, subtitle: profile.id == source.id ? "\(profile.host) · This server" : profile.host,
                                    symbol: "server.rack")
                    }
                }
            } header: { Text("Choose a server, then a folder") }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemBackground))
        .presentationBackground(Color(uiColor: .systemBackground))
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .navigationDestination(for: Place.self) { place in
            if let profile = model.profile(place.connectionID) {
                TransferDestinationFolder(model: model, source: source, entries: entries, profile: profile, requestedPath: place.folder.path, showHidden: $showHidden) { destination in
                    let target = Place(connectionID: profile.id, path: destination)
                    if let existing = path.lastIndex(of: target) {
                        path.removeSubrange((existing + 1)...)
                    } else {
                        path.append(target)
                    }
                }
            }
        }
    }
}

private struct TransferDestinationFolder: View {
    let model: AppModel
    let source: ConnectionProfile
    let entries: [RemoteEntry]
    let profile: ConnectionProfile
    let requestedPath: String
    @Binding var showHidden: Bool
    let jump: (String) -> Void
    @State private var listing: FolderListing?
    @State private var destinations: DestinationFolders?
    private var folders: [FolderRow] { (showHidden ? destinations?.all : destinations?.visible) ?? [] }
    @State private var takenNames: [String] = []
    @State private var error: String?
    @State private var attempt = 0
    @State private var newFolder = false
    @State private var conflict: TransferConflictPrompt?
    private var path: String { listing?.path ?? requestedPath }
    /// Copying a file onto itself would replace it with a file that is being read.
    private var holdsSource: Bool {
        guard profile.id == source.id, let listing else { return false }
        return entries.contains { RemotePath.parent(of: $0.path).utf8.elementsEqual(listing.path.utf8) }
    }
    var body: some View {
        Group {
            if let listing {
                List {
                    if folders.isEmpty {
                        ContentUnavailableView("No folders here", systemImage: "folder", description: holdsSource ? nil : Text(TransferDestinationPicker.guidance(count: entries.count, holdsSource: false)))
                            .listRowSeparator(.hidden)
                    }
                    ForEach(folders, id: \.pathKey) { row in
                        // A link to a folder says so, as it does in the folder itself: it leads somewhere else.
                        let linked = row.entry.kind == .symlink
                        NavigationLink(value: TransferDestinationPicker.Place(connectionID: profile.id, path: row.entry.followingLink()?.path ?? row.entry.path)) {
                            LocationRow(name: row.entry.name, subtitle: linked ? "Link to folder" : "Folder", symbol: "folder.fill",
                                        color: RemoteFilesStyle.accent, visibleSubtitle: .some(linked ? "Link to folder" : nil))
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(Color(uiColor: .systemBackground))
                .safeAreaInset(edge: .bottom) {
                    VStack(spacing: 6) {
                        if holdsSource {
                            Text(TransferDestinationPicker.guidance(count: entries.count, holdsSource: true)).font(.footnote).foregroundStyle(.secondary)
                        }
                        Button { copyHere(listing) } label: {
                            Label("Copy Here", systemImage: "arrow.down.doc").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(holdsSource || !model.canTransfer)
                        .accessibilityIdentifier("copy-here")
                    }
                    .padding(.horizontal, 20).padding(.vertical, 10)
                    .background(.bar)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                }
            } else if let error {
                ContentUnavailableView {
                    Label("Couldn’t open folder", systemImage: "folder.badge.questionmark")
                } description: { Text(error) }
                actions: { Button("Try Again") { attempt += 1 }.buttonStyle(.bordered) }
            } else { LoadingPlaceholder(label: "Connecting and opening folder…") }
        }
        .presentationBackground(Color(uiColor: .systemBackground))
        .navigationTitle(RemotePath.displayName(RemotePath.name(of: path)))
        .navigationSubtitle(profile.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { model.sheet = nil } }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Folder Options", systemImage: "ellipsis") {
                    Toggle("Show Hidden Folders", isOn: $showHidden)
                    let ancestors = TransferDestinationPicker.ancestors(of: path)
                    if !ancestors.isEmpty {
                        Section("Enclosing Folders") {
                            ForEach(ancestors, id: \.self) { parent in
                                Button(RemotePath.displayName(parent.path), systemImage: "folder") { jump(parent.path) }
                            }
                        }
                    }
                    let favourites = model.metadata.favourites.filter { $0.connectionID == profile.id }
                    if !favourites.isEmpty {
                        Section("Favourites") {
                            ForEach(favourites) { location in
                                Button(RemotePath.displayName(location.path), systemImage: "star") { jump(location.path) }
                            }
                        }
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("New Folder", systemImage: "folder.badge.plus") { newFolder = true }
                    .disabled(!model.canManageFiles || listing == nil)
            }
        }
        .modifier(NewFolderPrompt(model: model, profile: profile, listing: listing, presented: $newFolder) { attempt += 1 })
        .task(id: attempt) { await load() }
        .transferConflictDialog($conflict)
    }
    private func load() async {
        error = nil
        do {
            let snapshot = try await model.service.listDirectory(profile: profile, path: requestedPath)
            let prepared = await Task.detached(priority: .userInitiated) { [entries] in
                let value = FolderListing(snapshot)
                let folders = DestinationFolders(value)
                return (value, folders, value.copyConflicts(for: entries))
            }.value
            guard !Task.isCancelled else { return }
            listing = prepared.0; destinations = prepared.1; takenNames = prepared.2
            model.noteConnected(profile.id)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            // A key to trust or unlock is asked for from the library, where its sheet can be shown.
            self.error = model.isSecurityError(error)
                ? "Open “\(profile.name)” from the library first, to check its host key or unlock its key. \(error.localizedDescription)"
                : error.localizedDescription
        }
    }
    private func copyHere(_ listing: FolderListing) {
        let taken = takenNames
        let directory = listing.path
        let send: (UploadConflictPolicy?) -> Void = { answer in
            guard entries.count <= model.copySlots else {
                model.sheet = nil; model.errorMessage = "There isn’t enough space in Transfers. Clear finished items or select fewer files."
                return
            }
            model.enqueueCopies(entries, from: source, to: profile, directory: directory, taken: Set(taken.map(RemotePathKey.init)), answer: answer)
            model.sheet = nil
        }
        if taken.isEmpty { send(nil) } else { conflict = .init(names: taken, total: entries.count, resolve: send, cancel: {}) }
    }
}
#endif
