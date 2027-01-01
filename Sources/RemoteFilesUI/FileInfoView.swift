#if os(iOS)
import SwiftUI
import RemoteFilesCore

/// Keep presentation on the row, outside the menu that disappears when an action is chosen.
struct FileInfoMenu<Actions: View>: ViewModifier {
    let model: AppModel
    let profile: ConnectionProfile
    let entry: RemoteEntry
    let readOnly: Bool
    @ViewBuilder let actions: (@escaping () -> Void) -> Actions
    @State private var presented = false

    func body(content: Content) -> some View {
        content.contextMenu {
            actions { presented = true }
        }
        .sheet(isPresented: $presented) {
            FileInfoView(model: model, profile: profile, entry: entry, readOnly: readOnly)
        }
    }
}

struct FileInfoView: View {
    let model: AppModel
    let profile: ConnectionProfile
    let entry: RemoteEntry
    var readOnly = false
    @Environment(\.dismiss) private var dismiss
    @State private var verified: RemoteEntry?
    @State private var editing = false
    @State private var mode: UInt32 = 0
    @State private var saving = false
    @State private var failure: String?
    @State private var verificationFailure: PermissionVerificationError?

    private var displayedPermissions: UInt32? {
        if let verificationFailure { return verificationFailure.actual }
        return item.permissions
    }

    private var item: RemoteEntry { verified ?? entry }
    private var canInspect: Bool {
        !readOnly && (entry.kind == .file || entry.kind == .directory) && entry.exportFilename == nil &&
        entry.canonicalRoot == nil && entry.navigationRoot == nil && model.isForeground && !model.isDisconnecting &&
        model.isConnected(profile.id) && model.profile(profile.id) == profile
    }
    private var manager: (any RemotePermissionChanging)? {
        guard canInspect, model.canManageFiles, verified?.permissions != nil else { return nil }
        return model.fileManager as? any RemotePermissionChanging
    }
    private var kind: String {
        switch entry.kind {
        case .file: "File"
        case .directory: "Folder"
        case .symlink: "Symbolic link"
        case .other: "Other"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let failure { Section { Text(failure).foregroundStyle(.red) } }
                if editing {
                    Section {
                        Text(Self.modeDescription(mode)).monospaced().accessibilityIdentifier("permission-mode")
                    } header: { Text(RemotePath.displayName(item.name)) }
                    footer: { Text("Save changes access to this item only. Special permission bits are kept.") }
                    permissions("Owner", shift: 6)
                    permissions("Group", shift: 3)
                    permissions("Other", shift: 0)
                } else {
                    Section {
                        LabeledContent("Name", value: RemotePath.displayName(item.name))
                        LabeledContent("Path", value: RemotePath.displayName(item.path))
                        LabeledContent("Kind", value: kind)
                        LabeledContent("Size", value: item.size.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) } ?? "Unknown")
                        LabeledContent("Modified", value: item.modifiedAt?.formatted(date: .abbreviated, time: .standard) ?? "Unknown")
                    }.textSelection(.enabled)
                    Section("POSIX Permissions") {
                        Text(displayedPermissions.map(Self.modeDescription) ?? "Unavailable").monospaced()
                        Button("Change Permissions (chmod)") {
                            guard let current = verified?.permissions else { return }
                            mode = current
                            editing = true
                        }.disabled(manager == nil)
                    }
                }
            }
            .disabled(saving)
            .navigationTitle(editing ? "Change Permissions" : "Get Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(editing ? "Cancel" : "Done") {
                        if editing { editing = false } else { dismiss() }
                    }.disabled(saving)
                }
                if editing {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            guard let manager, let verified, !saving else { return }
                            saving = true
                            Task { await save(manager, verified) }
                        }.disabled(saving || manager == nil || mode == verified?.permissions)
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .task(id: model.sessionRevision) { await inspect() }
        .coversKeyboardCommands()
    }

    private func inspect() async {
        verified = nil
        editing = false
        failure = nil
        verificationFailure = nil
        guard canInspect else { return }
        do {
            let current = try await model.service.resolveEntry(profile: profile, path: entry.path)
            guard !Task.isCancelled, canInspect else { return }
            guard current.path.utf8.elementsEqual(entry.path.utf8), current.kind == entry.kind else {
                throw RemoteMoveError.locationMoved
            }
            verified = current
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
            model.handle(error, profile: profile)
        }
    }

    private func save(_ service: any RemotePermissionChanging, _ current: RemoteEntry) async {
        defer { saving = false }
        guard manager != nil, current == verified else { return }
        do {
            try await service.setPermissions(profile: profile, entry: current, permissions: mode)
            model.itemsChanged(on: profile.id, in: [RemotePath.parent(of: current.path)])
            dismiss()
        } catch let error as PermissionVerificationError {
            verified = nil
            editing = false
            verificationFailure = error
            failure = error.localizedDescription
            model.handle(error, profile: profile)
            model.itemsChanged(on: profile.id, in: [RemotePath.parent(of: current.path)])
        } catch {
            failure = error.localizedDescription
            model.handle(error, profile: profile)
        }
    }

    private func permissions(_ title: String, shift: Int) -> some View {
        Section(title) {
            permission("Read", for: title, bit: 4 << shift)
            permission("Write", for: title, bit: 2 << shift)
            permission(entry.kind == .directory ? "Enter" : "Execute", for: title, bit: 1 << shift)
        }
    }
    private func permission(_ name: String, for group: String, bit: UInt32) -> some View {
        Toggle(name, isOn: Binding(get: { mode & bit != 0 }, set: { enabled in
            if enabled { mode |= bit } else { mode &= ~bit }
        }))
        .accessibilityLabel("\(group) \(name)")
    }

    static func modeDescription(_ mode: UInt32) -> String {
        var symbols = ""
        for shift in [6, 3, 0] {
            symbols += mode & (4 << shift) != 0 ? "r" : "-"
            symbols += mode & (2 << shift) != 0 ? "w" : "-"
            let execute = mode & (1 << shift) != 0
            let special = shift == 0 ? "t" : "s"
            symbols += mode & (0o1000 << (shift / 3)) != 0 ? (execute ? special : special.uppercased()) : (execute ? "x" : "-")
        }
        return symbols + String(format: " (%04o)", mode & 0o7777)
    }
}
#endif
