#if os(iOS)
import SwiftUI
import UIKit
import RemoteFilesCore

struct DownloadsView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var saving: DownloadSaveFile?
    @State private var confirmClearFinished = false
    var body: some View {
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
                        DownloadRow(item: item, telemetry: manager.telemetry(for: item.id),
                                    isActive: manager.isActive(item.id), canRetry: model.isForeground,
                                    save: {
                                        do { saving = .init(url: try manager.completedURL(item.id)) }
                                        catch { model.errorMessage = error.localizedDescription }
                                    },
                                    finish: { manager.finalizePendingDownloads() },
                                    pause: { model.pauseDownload(item.id) },
                                    cancel: { manager.cancel(item.id) },
                                    retry: { model.retryDownload(item) },
                                    remove: {
                                        do { try manager.remove(item.id) } catch { model.errorMessage = error.localizedDescription }
                                    })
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
        .modifier(deleteAllAction)
        .sheet(item: $saving) { value in SaveToFilesPicker(url: value.url) }
    }
    var deleteAllAction: DeleteAllLocalFilesAction {
        let folders = model.supportsFolderTransfers ? " Folder downloads stay in Folders, where you can remove them separately." : ""
        return DeleteAllLocalFilesAction(title: "Delete all individual downloads?",
            message: "This cancels downloads and removes files and history in this list only. Copies saved to Files are unchanged." + folders,
            isAvailable: model.downloads?.items.isEmpty == false) { [store = model.downloads] in
            try store?.removeAll()
        }
    }
}
struct DownloadRow: View {
    @ScaledMetric(relativeTo: .body) private var iconColumn = RemoteFilesStyle.iconColumn
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let item: ManagedDownload
    let telemetry: TransferTelemetry?
    let isActive: Bool
    let canRetry: Bool
    let save: () -> Void
    let finish: () -> Void
    let pause: () -> Void
    let cancel: () -> Void
    let retry: () -> Void
    let remove: () -> Void
    private var progress: DownloadProgress { telemetry?.progress ?? item.progress }
    private var stateText: String {
        switch item.state {
        case .downloading: return progress.sizeLabel()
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
                        .lineLimit(dynamicTypeSize.isAccessibilitySize || item.state == .downloading ? nil : 1)
                }
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 8)
                    trailingAction
                }
            }
            if dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: 12) { trailingAction }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if item.state == .downloading {
                ThinProgress(fraction: progress.fraction)
                if let telemetry { TransferTelemetryView(telemetry: telemetry) }
            }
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
private struct DownloadSaveFile: Identifiable { let id = UUID(); let url: URL }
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
