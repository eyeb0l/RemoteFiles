#if os(iOS)
import SwiftUI
import XCTest
@testable import RemoteFilesCore
@testable import RemoteFilesUI

/// Serves one folder, `/docs`, holding the given files.
actor OfflineReaderTransport: FakeFileService {
    let files: [String: Data]
    init(files: [String: Data]) { self.files = files }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        .init(path: path, entries: files.keys.sorted().map { .init(name: $0, path: "/docs/" + $0, kind: .file) })
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        .init(name: "docs", path: path, kind: .directory)
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let name = RemotePath.name(of: path)
        try XCTUnwrap(files[name]).write(to: destination)
        return .init(name: name, path: path, kind: .file)
    }
}

@MainActor @Observable final class OfflineReaderFixtureState {
    var path: [OfflineDocumentRoute] = []
    var phase = ScenePhase.active
}

struct OfflineReaderFixture: View {
    @Bindable var state: OfflineReaderFixtureState
    let store: OfflineFileStore
    var positions: ReadingPositionStore?
    var body: some View {
        NavigationStack(path: $state.path) {
            Text("Offline library")
                .navigationDestination(for: OfflineDocumentRoute.self) { route in
                    OfflineReaderView(pin: route.pin, store: store, initialFragment: route.fragment,
                                      readingPositions: positions, openDocument: { state.path.append($0) })
                }
        }.environment(\.scenePhase, state.phase)
    }
}

/// The copies a store kept in `directory` has lent to readers.
func offlineLeaseURLs(_ directory: URL) -> [URL] {
    let base = directory.appendingPathComponent(".leases")
    return (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey]))?.filter {
        (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    } ?? []
}
#endif
