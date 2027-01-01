#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import RemoteFilesCore

/// Open the original URL in place. The stager balances security scope
/// around its coordinated read and never consumes or removes the selected folder.
struct UploadFolderPicker: UIViewControllerRepresentable {
    let picked: (URL?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(picked: picked) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var picked: ((URL?) -> Void)?
        init(picked: @escaping (URL?) -> Void) { self.picked = picked }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls.count == 1 ? urls.first : nil)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }
        private func finish(_ url: URL?) {
            let completion = picked
            picked = nil
            completion?(url)
        }
    }
}

struct FolderTransferLocation: Identifiable {
    let id = UUID()
    let target: FolderTransferTarget
    let directory: String
}

struct FolderTransferChoice: Identifiable {
    enum Source { case local(URL), remote(RemoteEntry) }
    let location: FolderTransferLocation
    let source: Source
    var id: UUID { location.id }
    var request: FolderTransferRequest {
        switch source {
        case .local(let url): .upload(source: url, directory: location.directory)
        case .remote(let entry): .download(entry)
        }
    }
    var action: String {
        switch source {
        case .local: "Upload Folder"
        case .remote: "Download Folder"
        }
    }
    var message: String {
        let server = RemotePath.displayName(location.target.profile.name)
        let detail: String
        switch source {
        case .local(let url):
            let path = RemotePath.appending(url.lastPathComponent, to: location.directory)
            detail = "RemoteFiles will make a protected copy on this device and upload it to “\(RemotePath.displayName(path))” on \(server). The upload stops if the name is taken. Existing folders won’t be merged or replaced. An interrupted upload can leave partial files and hidden recovery markers on the server. Leave the markers in place to retry."
        case .remote(let entry):
            detail = "Download “\(RemotePath.displayName(entry.path))” from \(server) into protected app storage. When it finishes, choose Save to Files in Folder Transfers to save a copy elsewhere."
        }
        return detail + "\n\nIncludes hidden files and subfolders. Links and special files are skipped. Keep RemoteFiles in the foreground."
    }
}

/// Ask after the Files picker has gone. Choosing a folder never sends it without
/// explaining hidden files and showing the exact destination first.
struct FolderTransferPrompts: ViewModifier {
    let model: AppModel
    let directory: String
    @Binding var picking: FolderTransferLocation?
    @Binding var choice: FolderTransferChoice?
    @State private var picked: FolderTransferChoice?

    func body(content: Content) -> some View {
        content
            .sheet(item: $picking, onDismiss: {
                defer { picked = nil }
                if let picked, model.isForeground, !model.demo, model.sheet == nil { choice = picked }
            }) { location in
                UploadFolderPicker { url in
                    guard picking?.id == location.id else { return }
                    if let url { picked = .init(location: location, source: .local(url)) }
                    picking = nil
                }
                .ignoresSafeArea().coversKeyboardCommands()
            }
            .alert(choice?.action ?? "", item: $choice) { transfer in
                Button(transfer.action) {
                    guard directory.utf8.elementsEqual(transfer.location.directory.utf8) else {
                        model.errorMessage = "The folder changed. Choose it again."
                        return
                    }
                    Task { await model.startFolderTransfer(transfer.request, to: transfer.location.target) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.message) }
            .onChange(of: model.isForeground) { _, foreground in
                if !foreground { picking = nil; picked = nil; choice = nil }
            }
    }
}
#endif
