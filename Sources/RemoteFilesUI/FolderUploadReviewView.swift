#if os(iOS)
import SwiftUI
import RemoteFilesCore

private func reviewSize(_ bytes: UInt64) -> String {
    bytes == 1 ? "1 byte" : "\(bytes.formatted()) bytes"
}

extension FolderUploadConfirmation {
    var destination: String {
        let profile = request.item.profile
        func address(_ username: String, _ host: String, _ port: Int) -> String {
            let server = host.contains(":") ? "[\(host)]" : host
            return "\(RemotePath.displayName(username))@\(server):\(port)"
        }
        var lines = [RemotePath.displayName(profile.name), address(profile.username, profile.host, profile.port)]
        if let jump = profile.jumpHost {
            lines.append("Via \(address(jump.username, jump.host, jump.port))")
        }
        lines.append(RemotePath.displayName(request.item.remotePath))
        return lines.joined(separator: "\n")
    }
    var readLimit: String {
        "The checks can read up to \(reviewSize(review.maximumReadBytes)) of these files from the server in total, including a check for file growth. If too many files are open at once, some may be read again."
    }
    var checksFinals: Bool { review.entries.contains(where: \.canAcceptFinal) }
    var checksTemporaryPrefixes: Bool { review.entries.contains { !$0.canAcceptFinal } }
    static let finalCheck = "“Check final file”: RemoteFiles compares every byte with the protected copy and checks that modification times don’t change meanwhile. An identical final file counts as a verified match. A temporary file must also match in full before it’s removed."
    static let prefixCheck = "“Temporary file only”: any existing final file blocks recovery, even if identical. The temporary file can be empty or shorter. Every byte must match the start of the protected copy before it’s removed."
    static let consequence = "Anything different, unexpected or impossible to check stays untouched and blocks recovery. The server may refuse cleanup or resending. A file sent again gets its final name only if the server can do that without replacing anything. Otherwise that file isn’t uploaded, and sending it can leave a new temporary file."
    var consent: String {
        guard checksFinals else {
            return "I agree to remove only the listed temporary files that match the start of the protected copies. No existing final file will count."
        }
        if checksTemporaryPrefixes {
            return "I agree to count identical files marked “Check final file”, even if someone else wrote them, and to remove only the listed temporary files that match in full or, for “Temporary file only”, match the start of the protected copy."
        }
        return "I agree to count identical files, even if someone else wrote them, and to remove only the listed temporary files that match the protected copies in full."
    }
    var confirmationHint: String {
        checksFinals
            ? "Counts only eligible identical files, removes matching temporary files and tries to resume the upload."
            : "Removes only matching temporary files and tries to resend. Existing final files are never accepted."
    }
}

extension FolderUploadReview.Entry {
    var scopeLabel: String { canAcceptFinal ? "Check final file" : "Temporary file only" }
    var finalLabel: String { canAcceptFinal ? "Final file" : "Final name, must be free" }
    var temporaryLabel: String { canAcceptFinal ? "Temporary file, must match in full" : "Temporary file, must match from the start" }
    var reviewLabel: String {
        "\(scopeLabel). Protected copy, \(reviewSize(size)). \(finalLabel), \(path). \(temporaryLabel), \(temporaryPath)"
    }
}

extension View {
    /// The list and the results can both ask for a review. Only the one on top can present it.
    func folderUploadReview(in model: AppModel, isOnTop: Bool) -> some View {
        let requestID = model.folderUploadReview?.request.id
        let value = Binding(get: { isOnTop ? model.folderUploadReview?.confirmation : nil }, set: { value in
            if isOnTop, value == nil, let requestID { model.cancelFolderUploadReview(requestID) }
        })
        return sheet(item: value) { value in
            FolderUploadReviewView(model: model, value: value)
                .id(value.id).presentationSizing(.page).coversKeyboardCommands()
        }
    }
}

struct FolderReviewControls: View {
    let model: AppModel
    let item: FolderTransfer
    var body: some View {
        if case .reading(let request, _) = model.folderUploadReview, request.item.id == item.id {
            ProgressView("Reading unconfirmed file names…")
            Button("Cancel Review", role: .cancel) { model.cancelFolderUploadReview(request.id) }
        } else if model.canReviewFolderUpload(item) {
            Button("Review Unconfirmed Files…", systemImage: "doc.text.magnifyingglass") {
                Task.immediate { await model.reviewFolderUpload(item) }
            }
            .accessibilityLabel(item.uploadReviewLabel)
            .accessibilityHint("Shows the file names and read limit before any server checks or changes.")
            .disabled(model.folderUploadReview != nil)
        }
    }
}

/// The sheet belongs to one review nonce. Never retain a selection for
/// another review of the same folder, even when the names have not changed.
struct FolderUploadReviewView: View {
    let model: AppModel
    let value: FolderUploadConfirmation
    @State private var accepted = false

    private var submitting: Bool {
        if case .submitting = model.folderUploadReview { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Upload destination") {
                    exactText(value.destination)
                    Text(value.readLimit).monospacedDigit()
                }
                Section("What will be checked") {
                    if value.checksFinals { Text(FolderUploadConfirmation.finalCheck) }
                    if value.checksTemporaryPrefixes { Text(FolderUploadConfirmation.prefixCheck) }
                    Text(FolderUploadConfirmation.consequence)
                }
                Section {
                    ForEach(value.review.entries) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(entry.scopeLabel).font(.headline)
                            Text("Protected copy · \(reviewSize(entry.size))").monospacedDigit()
                            Text(entry.finalLabel).font(.subheadline).foregroundStyle(.secondary)
                            exactText(entry.path)
                            Text(entry.temporaryLabel).font(.subheadline).foregroundStyle(.secondary)
                            exactText(entry.temporaryPath)
                        }
                        .padding(.vertical, 4)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: entry.reviewLabel).speechAlwaysIncludesPunctuation())
                        .accessibilityIdentifier("upload-review-entry-\(entry.id.uuidString)")
                    }
                } header: {
                    Text(value.request.item.uploadReviewLabel).textCase(nil)
                } footer: {
                    Text("All names are relative to the upload destination.")
                }
                Section {
                    // The switch says all of it to VoiceOver, so that nobody can agree without hearing it.
                    Text(value.consent).lineLimit(nil).fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
                    Toggle("I agree", isOn: $accepted)
                        .accessibilityLabel(value.consent)
                        .accessibilityInputLabels(["I agree"])
                        .accessibilityIdentifier("upload-review-consent")
                        .disabled(submitting)
                    if submitting {
                        ProgressView("Checking connection…")
                    } else {
                        Button("Check Files and Continue Upload", role: .destructive) {
                            let decision = accepted
                            Task.immediate { await model.confirmFolderUpload(value.id, acceptingMatches: decision) }
                        }
                        .disabled(!accepted || model.folderUploadReview?.confirmation?.id != value.id)
                        .accessibilityHint(value.confirmationHint)
                        .accessibilityIdentifier("upload-review-confirm")
                    }
                }
            }
            .navigationTitle("Review Unconfirmed Files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { model.cancelFolderUploadReview(value.request.id) }
                }
            }
        }
        .onDisappear { model.cancelFolderUploadReview(value.request.id) }
    }

    private func exactText(_ text: String) -> some View {
        Text(verbatim: text)
            .speechAlwaysIncludesPunctuation()
            .font(.system(.body, design: .monospaced))
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}
#endif
