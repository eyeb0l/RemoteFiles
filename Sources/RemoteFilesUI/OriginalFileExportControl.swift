#if os(iOS)
import SwiftUI
import RemoteFilesCore

/// Downloads a file's original bytes to a temporary copy and offers it to the system's Save to Files sheet.
/// The copy is deleted when the sheet has gone, or at once if the export is cancelled.
struct OriginalFileExportControl: ViewModifier {
    let profile: ConnectionProfile
    let entry: RemoteEntry
    let allowedRoot: String
    let exporter: RemoteOriginalExporter
    var isEnabled = true
    /// Return true when the owner presents its own trust/unlock/error UI.
    var onError: (Error) -> Bool = { _ in false }
    @Environment(\.scenePhase) private var scenePhase
    @State private var preparation: Task<Void, Never>?
    @State private var file: PreparedOriginalFile?
    /// The prepared copy and the exporter that must delete it. `file` can be cleared before its sheet ever
    /// appears, and until the copy is released the exporter refuses to prepare another.
    @State private var held: (file: PreparedOriginalFile, exporter: RemoteOriginalExporter)?
    @State private var errorMessage: String?

    private struct Request: Equatable {
        let profile: ConnectionProfile
        let entry: RemoteEntry
        let root: String
    }
    private var preparing: Bool { preparation != nil }
    private var request: Request { .init(profile: profile, entry: entry, root: allowedRoot) }

    func body(content: Content) -> some View {
        content
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if preparing { cancel() } else { start() }
                } label: {
                    Label(preparing ? "Cancel Export Preparation" : "Save Original to Files",
                          systemImage: preparing ? "xmark.circle" : "square.and.arrow.down")
                }
                .disabled(!preparing && (!isEnabled || held != nil || scenePhase != .active))
                .accessibilityHint(preparing ? "Stops downloading the original file for export."
                                   : "Downloads the unmodified file, then lets you choose where to save it.")
            }
        }
        .sheet(item: $file, onDismiss: release) { value in
            SaveToFilesPicker(url: value.url).ignoresSafeArea().presentationSizing(.page).coversKeyboardCommands()
        }
        .alert("Couldn’t Export File", item: $errorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
        .onChange(of: request) { _, _ in cancel() }
        .onChange(of: ObjectIdentifier(exporter)) { _, _ in cancel() }
        .onChange(of: isEnabled) { _, enabled in if !enabled { cancel() } }
        .onChange(of: scenePhase) { _, phase in if phase == .background { cancel() } }
        .onDisappear(perform: cancel)
        .task(id: file?.id) {
            guard let value = file else { return }
            do { try await Task.sleep(for: .seconds(max(0, value.expiresAt.timeIntervalSinceNow))) }
            catch { return }
            guard file?.id == value.id else { return }
            cancel()
        }
    }

    private func start() {
        guard isEnabled, scenePhase == .active, preparation == nil, held == nil else { return }
        let selected = request, selectedExporter = exporter
        errorMessage = nil
        preparation = Task { @MainActor in
            // Cancelling clears `preparation` itself, and another may have started since.
            defer { if !Task.isCancelled { preparation = nil } }
            do {
                let value = try await selectedExporter.prepare(profile: selected.profile, entry: selected.entry,
                                                       allowedRoot: selected.root)
                guard !Task.isCancelled else {
                    await selectedExporter.release(value.id)
                    return
                }
                held = (value, selectedExporter); file = value
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                if !onError(error), !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func cancel() {
        preparation?.cancel(); preparation = nil
        file = nil; errorMessage = nil
        release()
    }

    private func release() {
        guard let held else { return }
        Task { @MainActor in
            await held.exporter.release(held.file.id)
            if self.held?.file.id == held.file.id { self.held = nil }
        }
    }
}
#endif
