#if os(iOS)
import SwiftUI
import UIKit
import RemoteFilesCore

struct DownloadsView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var exporter = DownloadExporter()
    @State private var confirmClearFinished = false
    var body: some View {
        @Bindable var exporter = self.exporter
        List {
            if let manager = model.downloads {
                let failed = manager.items.filter { $0.state == .failed && !manager.isActive($0.id) }
                if failed.count > 1 {
                    Button("Retry Failed Downloads") { for item in failed { model.retryDownload(item) } }.disabled(!model.isForeground)
                }
                if let error = manager.persistenceError { Text(error).foregroundStyle(.red) }
                if manager.items.isEmpty {
                    ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle", description: Text("Touch and hold a file in a remote folder, then choose Download."))
                        .listRowSeparator(.hidden)
                }
                Section {
                    ForEach(manager.items) { item in
                        DownloadRow(item: item, isActive: manager.isActive(item.id), canRetry: model.isForeground,
                                    model: model, manager: manager, exporter: exporter)
                            .equatable()
                    }
                } footer: {
                    Text(model.backgroundDownloads.status)
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.top, 8)
                }
            } else if let error = model.downloadError { Text(error).foregroundStyle(.red) }
        }
        .listStyle(.plain)
        .accessibilityIdentifier("download-items")
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemBackground))
        .presentationBackground(Color(uiColor: .systemBackground))
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            if model.downloads?.items.contains(where: { $0.state == .completed || $0.state == .cancelled }) == true {
                ToolbarItem(placement: .bottomBar) {
                    Button("Clear Finished") { confirmClearFinished = true }
                }
            }
        }
        .confirmationDialog("Clear finished downloads?", isPresented: $confirmClearFinished, titleVisibility: .visible) {
            Button("Clear Finished", role: .destructive) {
                do { try model.downloads?.removeFinished() } catch { model.errorMessage = error.localizedDescription }
            }
        } message: {
            Text("This removes completed and cancelled downloads and their local files from this app. Copies saved to Files are unchanged.")
        }
        .modifier(DeleteAllLocalFilesAction(title: "Delete all downloads?",
            message: "This cancels queued and active downloads and removes all download files and history from this app. Copies saved to Files are unchanged.",
            isAvailable: model.downloads?.items.isEmpty == false) { [store = model.downloads] in
            try store?.removeAll()
        })
        .sheet(item: $exporter.file) { value in SaveToFilesPicker(url: value.url) }
    }
}

/// The list presents the picker even if its originating row scrolls away.
@MainActor @Observable final class DownloadExporter {
    struct File: Identifiable { let id = UUID(); let url: URL }
    var file: File?
}

struct DownloadRow: View, Equatable {
    @ScaledMetric(relativeTo: .body) private var iconColumn = RemoteFilesStyle.iconColumn
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let item: ManagedDownload
    let isActive: Bool
    let canRetry: Bool
    let model: AppModel
    let manager: DownloadManager
    let exporter: DownloadExporter

    // Progress elsewhere in the queue doesn't change this row. Include its window and
    // picker as well as its presentation, since SwiftUI can retain all of its actions.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.manager === rhs.manager && lhs.exporter === rhs.exporter
            && lhs.isActive == rhs.isActive && lhs.canRetry == rhs.canRetry
            && lhs.item.id == rhs.item.id && lhs.item.state == rhs.item.state
            && lhs.item.progress == rhs.item.progress && lhs.item.keepsPartialBytes == rhs.item.keepsPartialBytes
            && lhs.item.profile == rhs.item.profile && lhs.item.filename.utf8.elementsEqual(rhs.item.filename.utf8)
            && lhs.item.message.map(RemotePathKey.init) == rhs.item.message.map(RemotePathKey.init)
    }

    // A menu can outlive a queue update or a switch between the library and Demo.
    private var current: ManagedDownload? {
        guard model.downloads === manager else { return nil }
        return manager.items.first { $0.id == item.id }
    }
    func save() {
        guard let current, current.state == .completed else { return }
        do { exporter.file = .init(url: try manager.completedURL(current.id)) }
        catch { model.errorMessage = error.localizedDescription }
    }
    func finish() {
        guard model.isForeground, current?.state == .pendingFinalization else { return }
        manager.finalizePendingDownloads()
    }
    func pause() {
        guard let current, current.isPending else { return }
        model.pauseDownload(current.id)
    }
    func cancel() {
        guard let current, current.isPending else { return }
        manager.cancel(current.id)
    }
    func retry() {
        guard let current, current.state == item.state, !manager.isActive(current.id) else { return }
        model.retryDownload(current)
    }
    func remove() {
        guard let current, !manager.isActive(current.id) else { return }
        do { try manager.remove(current.id) } catch { model.errorMessage = error.localizedDescription }
    }

    private var stateText: String {
        switch item.state {
        case .downloading: return item.progress.sizeLabel()
        case .pendingFinalization: return "Waiting for Unlock"
        default: return item.state.rawValue.capitalized
        }
    }
    private var symbol: String {
        switch item.state {
        case .completed: return "checkmark.circle.fill"
        case .downloading: return "arrow.down.circle"
        case .paused: return "pause.circle"
        case .queued: return "clock"
        case .pendingFinalization: return "lock"
        default: return "exclamationmark.circle"
        }
    }
    private var symbolColor: Color {
        switch item.state {
        case .completed: return .green
        case .downloading, .queued, .paused, .pendingFinalization: return .secondary
        default: return .orange
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(symbolColor)
                    .frame(width: iconColumn).accessibilityHidden(true)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 2) {
                    Text(RemotePath.displayName(item.filename)).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    Text("\(stateText) · \(item.profile.name)")
                        .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                }
                Spacer(minLength: 8)
                trailingAction
            }
            if item.state == .downloading { ThinProgress(fraction: item.progress.fraction) }
            if item.keepsPartialBytes {
                let kept = item.progress.sizeLabel(done: "downloaded and") + " kept."
                Text(item.state == .paused ? kept : kept + " Retry continues from there.")
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let message = item.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isActive { Button("Remove", systemImage: "trash", role: .destructive, action: remove).tint(.red) }
        }
        .contextMenu {
            if !isActive { Button("Remove", systemImage: "trash", role: .destructive, action: remove) }
        }
        .accessibilityActions {
            if !isActive { Button("Remove", action: remove) }
        }
        .sensoryFeedback(.success, trigger: item.state) { _, new in new == .completed }
    }
    @ViewBuilder private var trailingAction: some View {
        Group {
            if item.state == .completed {
                Button(action: save) { IconTarget(symbol: "square.and.arrow.down") }.accessibilityLabel("Save to Files")
            } else if item.state == .pendingFinalization {
                Button(action: finish) { IconTarget(symbol: "lock.open") }.accessibilityLabel("Finish Download").disabled(!canRetry)
            } else if item.state == .paused {
                Button(action: retry) { IconTarget(symbol: "play.circle") }.accessibilityLabel("Resume Download").disabled(!canRetry || isActive)
            } else if item.state == .queued || item.state == .downloading {
                Button(action: pause) { IconTarget(symbol: "pause.circle") }.accessibilityLabel("Pause Download")
                Button(role: .destructive, action: cancel) { IconTarget(symbol: "xmark.circle") }.accessibilityLabel("Cancel")
            } else {
                Button(action: retry) { IconTarget(symbol: "arrow.clockwise") }.accessibilityLabel("Retry").disabled(!canRetry || isActive)
            }
        }
        .buttonStyle(.borderless)
    }
}
/// The system's sheet for saving a copy of a local file to Files.
struct SaveToFilesPicker: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        controller.shouldShowFileExtensions = true
        return controller
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
#endif
