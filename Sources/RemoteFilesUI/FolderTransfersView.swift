#if os(iOS)
import SwiftUI
import RemoteFilesCore

extension FolderTransfer {
    var transferring: Bool { state == .preparing || state == .running }
    var needsAttention: Bool {
        state == .failed || state == .interrupted || failed > 0 || skipped > 0 || removalGuidance != nil || awaitingConfirmation > 0
    }
    var directionLabel: String { direction == .download ? "Folder download" : "Folder upload" }
    var removingLocalFiles: Bool { isRetiring && state == .cancelled }
    var stateLabel: String {
        if isRetiring { return removingLocalFiles ? "Removing local files" : "Local removal didn’t finish" }
        if state == .completed, acceptedMatches > 0 { return "Upload complete" }
        if state == .running, awaitingConfirmation > 0 { return "Checking upload" }
        return switch state {
        case .preparing: direction == .upload ? "Preparing a protected copy" : "Looking for files"
        case .running: direction == .upload ? "Uploading" : "Downloading"
        case .paused: "Paused"
        case .cancelled: "Cancelled"
        case .interrupted: "Interrupted"
        case .failed: "Failed"
        case .completed: direction == .upload ? "Uploaded" : "Downloaded"
        }
    }
    /// More files can turn up while work is already in progress. Even when the
    /// list is final, a file may have no known length, so count finished files.
    var fileFraction: Double? {
        guard !captureIncomplete, discoveryComplete, files > 0 else { return nil }
        return min(1, Double(completedFiles) / Double(files))
    }
    /// Files capture writes batches to the private journal. Only a prepared
    /// upload has a complete count, even if an interrupted batch was saved.
    private var captureIncomplete: Bool {
        !isRetiring && direction == .upload && state != .running && state != .completed && !canRetry
    }
    var progressLabel: String {
        if isRetiring, !discoveryComplete, files == 0, bytes == 0 {
            return "Files on the server are unchanged."
        }
        if captureIncomplete {
            return state == .preparing ? "Uploading starts when the local copy is ready." : "The local copy was incomplete. No files were uploaded."
        }
        func size(_ value: UInt64) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
        }
        let count = files == 1 ? "1 file" : "\(files.formatted()) files"
        var parts = [String]()
        if !discoveryComplete {
            parts.append("\(count) found so far")
            if completedFiles > 0 { parts.append("\(completedFiles.formatted()) finished") }
        } else {
            parts.append(files == 0 ? "0 files" : "\(completedFiles.formatted()) of \(count)")
        }
        if acceptedMatches > 0 {
            parts.append("\((completedFiles - acceptedMatches).formatted()) uploaded")
            parts.append("\(acceptedMatches.formatted()) verified \(acceptedMatches == 1 ? "match" : "matches")")
            parts.append("\(size(bytes)) complete")
        } else {
            parts.append("\(size(bytes)) transferred")
        }
        if awaitingConfirmation > 0, !isRetiring { parts.append("\(awaitingConfirmation.formatted()) unconfirmed") }
        if failed > 0 { parts.append("\(failed.formatted()) failed") }
        if skipped > 0 { parts.append("\(skipped.formatted()) skipped") }
        return parts.joined(separator: " · ")
    }
    var recoveryLabel: String? {
        if let removalGuidance { return removalGuidance }
        if direction == .upload, canRetry, awaitingConfirmation > 0 {
            guard trusted != nil else { return "The original host keys are unavailable. Start a new folder transfer." }
            let action = state == .paused ? "Resume" : "Retry"
            guard discoveryComplete else { return "The file list is incomplete. \(action) to check the upload before reviewing it." }
            return "\(action) alone can’t accept existing files or remove temporary copies. Review the unconfirmed files to continue."
        }
        guard !isRetiring, !transferring, state != .completed, !canRetry else { return nil }
        return "Choose the folder again to start a new transfer."
    }
    var activityLabel: String {
        let status = "\(directionLabel), \(RemotePath.displayName(name)), \(stateLabel), \(progressLabel)"
        return status + (recoveryLabel.map { ". " + $0 } ?? "")
    }
    var uploadReviewLabel: String {
        let count = awaitingConfirmation == 1 ? "1 unconfirmed file" : "\(awaitingConfirmation.formatted()) unconfirmed files"
        return "Review \(count) for \(RemotePath.displayName(name))"
    }

    enum Action { case stop, cancelPreparation, resume, retry, save, none }
    func action(activeID: UUID?) -> Action {
        if transferring {
            guard activeID == id else { return .none }
            // Both directions enter running with a saved checkpoint. Before
            // that, stopping means choosing the folder again.
            return state == .running ? .stop : .cancelPreparation
        }
        guard activeID != id else { return .none }
        if state == .completed {
            guard direction == .download, discoveryComplete, completedFiles == files, failed == 0 else { return .none }
            return .save
        }
        guard canRetry else { return .none }
        return state == .paused ? .resume : .retry
    }
}

struct FolderTransfersView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var saving: Export?
    @State private var confirmation: Confirmation?

    private struct Export: Identifiable { let id: UUID, url: URL }
    private struct Results: Identifiable { let id: UUID }
    @State private var results: Results?
    private struct Confirmation: Identifiable {
        let item: FolderTransfer
        let removing: Bool
        var id: UUID { item.id }
        var title: String { "\(removing ? "Remove" : "Cancel") “\(RemotePath.displayName(item.name))”?" }
        var message: String {
            if removing, !item.holdsLocalCopy {
                return "This removes the transfer and its history from this device. Uploaded files will stay on the server."
            }
            if removing {
                return item.direction == .upload
                    ? "This removes the transfer and any staged files from this device. Uploaded files, partial files and hidden recovery markers on the server will stay there."
                    : "This removes the folder and its downloads from this app, including any unfinished work. Copies saved to Files and files on the server are unchanged."
            }
            return item.direction == .upload
                ? "This stops the upload. Anything already sent stays on the server. You may need to choose the folder again."
                : "This stops the download. Remove the transfer to discard the files already downloaded."
        }
    }

    var body: some View {
        List {
            if let queue = model.folderTransfers {
                if let error = queue.persistenceError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
                if queue.items.isEmpty {
                    ContentUnavailableView("No Folder Transfers", systemImage: "folder", description: Text("Touch and hold a folder to download it, or choose Upload Folder in Folder actions."))
                        .listRowSeparator(.hidden)
                } else {
                    Section {
                        ForEach(queue.items) { item in
                            FolderTransferRow(model: model, item: item, queue: queue,
                                showResults: { results = Results(id: item.id) }, save: { save(item) },
                                cancel: { confirmation = .init(item: item, removing: false) },
                                remove: { confirmation = .init(item: item, removing: true) })
                        }
                    } footer: {
                        Text("RemoteFiles transfers one folder at a time. Keep a window in the foreground. Locking this device can interrupt access to protected files. Reconnect and retry when you return.")
                            .padding(.top, 8)
                    }
                }
            } else if !model.demo, let error = model.folderTransferError {
                Label(error, systemImage: "lock.trianglebadge.exclamationmark").foregroundStyle(.red)
            }
        }
        .listStyle(.plain)
        .accessibilityIdentifier("folder-transfer-items")
        .navigationTitle("Folder Transfers")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .alert(confirmation?.title ?? "", item: $confirmation) { question in
            Button(question.removing ? "Remove" : "Cancel Transfer", role: .destructive) {
                guard let queue = model.folderTransfers else { return }
                if question.removing {
                    guard queue.activeID != question.id, queue.items.contains(where: question.item.matchesRecord) else {
                        model.errorMessage = "This transfer changed. Check its status and try again."
                        return
                    }
                    model.removeFolderTransfer(question.id)
                } else if let current = queue.activeItem, current.id == question.id, current.transferring {
                    queue.cancel(question.id)
                }
            }
            Button(question.removing ? "Cancel" : "Keep Transferring", role: .cancel) {}
        } message: { Text($0.message) }
        .sheet(item: $saving, onDismiss: { model.exportingFolder = nil }) { file in
            SaveToFilesPicker(url: file.url).ignoresSafeArea().presentationSizing(.page).coversKeyboardCommands()
        }
        .sheet(item: $results) { shown in
            if let queue = model.folderTransfers {
                FolderResultsView(model: model, queue: queue, id: shown.id).presentationSizing(.page).coversKeyboardCommands()
            }
        }
        .folderUploadReview(in: model, isOnTop: results == nil)
        .onDisappear {
            if case .reading(let request, _) = model.folderUploadReview { model.cancelFolderUploadReview(request.id) }
        }
        .onChange(of: model.folderTransfers?.activeID, initial: true) { _, active in
            if active != nil { model.folderUploadReview = nil }
            if let question = confirmation, !question.removing, question.id != active { confirmation = nil }
            model.reviewFolderTransfers()
        }
    }

    private func save(_ item: FolderTransfer) {
        do {
            if let url = try model.prepareFolderExport(item.id) { saving = Export(id: item.id, url: url) }
        } catch { model.errorMessage = error.localizedDescription }
    }
}

private struct FolderTransferRow: View {
    let model: AppModel
    let item: FolderTransfer
    let queue: any FolderTransferQueue
    let showResults: () -> Void
    let save: () -> Void
    let cancel: () -> Void
    let remove: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    private var draining: Bool { queue.activeID == item.id && !item.transferring }
    private var action: FolderTransfer.Action { item.action(activeID: queue.activeID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if item.hasResults {
                Button(action: showResults) {
                    HStack {
                        summary.frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.forward").foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows the result for each file.")
                .accessibilityIdentifier("folder-transfer-results")
            } else { summary.accessibilityElement(children: .combine) }
            if item.skipped > 0 {
                Label("Links and special files are skipped.", systemImage: "exclamationmark.triangle")
            }
            if let message = item.message, message != item.recoveryLabel { Text(message) }
            if draining {
                Text("Finishing up. Controls will be available when the transfer stops.")
            } else if let advice = item.recoveryLabel {
                Text(advice)
            }
            if action == .resume || action == .retry {
                if let problem = model.folderTransferProblem(for: item.profile) { Text(problem) }
                FolderReviewControls(model: model, item: item)
                if FolderTransferTarget.matches(item.profile, model.profile(item.profile.id)),
                   model.connectionStates[item.profile.id] != "Connected" || model.foldersAwaitingListing.contains(item.profile.id)
                    || item.state == .failed || item.state == .interrupted {
                    Button("Open Connection", systemImage: "server.rack") {
                        guard model.isForeground, !model.isDisconnecting, !model.demo,
                              FolderTransferTarget.matches(item.profile, model.profile(item.profile.id)) else { return }
                        model.sheet = nil
                        model.quickOpen(.folder(item.profile.id, item.profile.startingDirectory))
                        model.sessionRevision += 1
                    }
                }
            }
            controls
        }
        .font(.subheadline)
        .padding(.vertical, 6)
        .buttonStyle(.borderless)
    }

    /// The results show both names in full.
    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(RemotePath.displayName(item.name), systemImage: item.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
                .font(.headline)
                .lineLimit(typeSize.isAccessibilitySize ? 4 : 2).truncationMode(.middle)
            Text("\(item.directionLabel) · \(RemotePath.displayName(item.profile.name))")
            Text(RemotePath.displayName(item.remotePath)).foregroundStyle(.secondary)
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 2).truncationMode(.middle)
            Text(item.stateLabel).fontWeight(.medium)
            Text(item.progressLabel).monospacedDigit()
            if item.transferring { ThinProgress(fraction: item.fileFraction).accessibilityHidden(true) }
        }
    }

    private var controls: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 20))
        return layout {
            switch action {
            case .stop, .cancelPreparation:
                if action == .stop { Button("Pause", systemImage: "pause.circle") { queue.pause(item.id) } }
                Button("Cancel", systemImage: "xmark.circle", role: .destructive, action: cancel)
            case .resume, .retry:
                Button(action == .resume ? "Resume" : item.canRetryFailed ? "Retry Failed" : "Retry", systemImage: action == .resume ? "play.circle" : "arrow.clockwise") {
                    let target = model.folderTransferTarget(item.profile)
                    Task { await model.startFolderTransfer(.retry(item.id), to: target) }
                }
                .disabled(model.folderTransferProblem(for: item.profile) != nil)
            case .save:
                Button("Save to Files", systemImage: "square.and.arrow.down", action: save)
                    .accessibilityHint("Saves a copy of this folder outside RemoteFiles.")
            case .none: EmptyView()
            }
            if !item.transferring && !draining && !item.removingLocalFiles {
                Button("Remove", systemImage: "trash", role: .destructive, action: remove)
            }
        }
        .disabled(!model.isForeground || model.isDisconnecting)
    }
}
#endif
