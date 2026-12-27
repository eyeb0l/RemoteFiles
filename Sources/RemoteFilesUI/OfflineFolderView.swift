#if os(iOS)
import SwiftUI
import RemoteFilesCore

struct OfflineFolderPinActions: View {
    let model: AppModel
    let profile: ConnectionProfile
    let path: String
    var includeHidden = false
    var body: some View {
        let folder = model.offlineFolder(profile: profile, path: path)
        Button(folder == nil ? "Keep Folder Offline" : "Update Offline Folder", systemImage: "pin") {
            if let folder { model.refreshOfflineFolder(folder) }
            else { model.pinOffline(profile: profile, entry: .init(name: RemotePath.name(of: path).isEmpty ? "Root" : RemotePath.name(of: path), path: path, kind: .directory), includeHidden: includeHidden) }
        }
        .disabled(model.pinningName != nil || model.offlineStore == nil || !model.isForeground)
        if let folder {
            Button("Review Changes…", systemImage: "arrow.triangle.2.circlepath") { model.offlineReview = folder }
                .disabled(model.pinningName != nil || !model.isForeground)
            Button("Remove Offline Folder", systemImage: "pin.slash", role: .destructive) {
                Task { await model.removeOfflineFolder(folder) }
            }
        }
    }
}

struct OfflineFolderLibraryActions: View {
    let model: AppModel
    let folder: OfflineFolderPin
    var body: some View {
        Button("Update Offline Folder", systemImage: "arrow.clockwise") { model.refreshOfflineFolder(folder) }
            .disabled(model.pinningName != nil || !model.isForeground)
        Button("Review Changes…", systemImage: "arrow.triangle.2.circlepath") { model.offlineReview = folder }
            .disabled(model.pinningName != nil || !model.isForeground)
        Button("Remove Offline Folder", systemImage: "trash", role: .destructive) {
            Task { await model.removeOfflineFolder(folder) }
        }
    }
}

/// Byte-sensitive identity preserves distinct SFTP names with different Unicode normalization.
struct OfflineFolderRoute: Hashable {
    let folderID: UUID
    let path: String
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.folderID == rhs.folderID && lhs.path.utf8.elementsEqual(rhs.path.utf8)
    }
    func hash(into hasher: inout Hasher) { hasher.combine(folderID); hasher.combine(Data(path.utf8)) }
}

struct OfflineFolderView: View {
    let model: AppModel
    let route: OfflineFolderRoute
    private var folder: OfflineFolderPin? { model.offlineFolders.first { $0.id == route.folderID } }
    private func isChild(_ path: String) -> Bool {
        !path.utf8.elementsEqual(route.path.utf8) && RemotePath.parent(of: path).utf8.elementsEqual(route.path.utf8)
    }
    var body: some View {
        Group {
            if let folder, folder.directories.contains(where: { $0.utf8.elementsEqual(route.path.utf8) }) {
                let directories = folder.directories.filter(isChild).map { OfflineFolderRoute(folderID: folder.id, path: $0) }
                let files = model.offlinePins.filter { folder.fileIDs.contains($0.id) && isChild($0.path) }
                List {
                    Section {
                        ForEach(directories.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }), id: \.self) { child in
                            NavigationLink(value: child) {
                                LocationRow(name: RemotePath.name(of: child.path), subtitle: "Folder", symbol: "folder.fill",
                                            color: RemoteFilesStyle.accent, visibleSubtitle: .some(nil))
                            }
                            .accessibilityIdentifier("offline-subfolder-" + RemotePath.name(of: child.path))
                        }
                        ForEach(files.sorted(by: { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending })) { pin in
                            let size = ByteCountFormatter.string(fromByteCount: Int64(pin.byteCount), countStyle: .file)
                            NavigationLink(value: OfflineDocumentRoute(pin: pin)) {
                                LocationRow(name: pin.filename, subtitle: size, symbol: FileSymbol.name(forFilename: pin.documentFilename))
                            }
                            .navigationLinkIndicatorVisibility(.hidden)
                            .accessibilityIdentifier("offline-file-" + pin.filename)
                        }
                        if directories.isEmpty && files.isEmpty {
                            ContentUnavailableView("Empty saved folder", systemImage: "folder", description: Text("There are no saved files in this folder."))
                                .listRowSeparator(.hidden)
                        }
                    } footer: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Saved \(folder.savedAt.formatted(date: .abbreviated, time: .shortened)). \(folder.includeHidden ? "Hidden files included." : "Hidden files excluded.")")
                                .accessibilityIdentifier("offline-folder-date")
                            if folder.skippedLinks + folder.skippedOtherEntries > 0 {
                                Text("\(folder.skippedLinks) symbolic links and \(folder.skippedOtherEntries) special files skipped.")
                            }
                            if folder.skippedNames > 0 {
                                Text("\(folder.skippedNames) files or folders skipped because their names can’t be saved on this device, such as a file name containing a backslash or any name containing a line break.")
                            }
                        }
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.top, 8)
                    }
                }
                .listStyle(.plain)
                .navigationTitle(RemotePath.displayName(route.path.utf8.elementsEqual(folder.path.utf8) ? folder.name : RemotePath.name(of: route.path)))
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Menu { OfflineFolderLibraryActions(model: model, folder: folder) }
                        label: { Label("Saved folder actions", systemImage: "ellipsis") }
                    }
                }
            } else {
                ContentUnavailableView("Saved folder unavailable", systemImage: "folder.badge.questionmark", description: Text("This folder was removed or changed by an update. Go back to Offline Files."))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
