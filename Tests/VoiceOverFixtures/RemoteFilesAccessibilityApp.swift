import SwiftUI
import UIKit
@testable import RemoteFilesCore
import Crypto
import NIOSSH
@testable import RemoteFilesUI

// Exercise the large-document initial path before VoiceOver turns on, then the
// actual assistive fallback during heading/table/link traversal.
private let largeTableLinkFixture: String = {
    let first = "# Local Markdown heading\n\n| Area | Reference |\n| --- | --- |\n| Reader | [Local cell link](https://example.invalid/cell) |\n\n[After table link](https://example.invalid/after)"
    let tail = (0..<36).map { index in
        "\n\n## Additional section \(index)\n\n" +
        String(repeating: "Long-document selectable prose. ", count: 50) +
        "\n\n```text\n" + String(repeating: "wide_code_", count: 60) + "\n```\n\n" +
        "| Area | Reference |\n| --- | --- |\n| Section \(index) | Additional table content |"
    }.joined()
    let result = first + tail
    precondition(result.utf8.count >= 64 * 1024)
    return result
}()

private actor LocalImageResolver: RemoteResourceResolving {
    let file: URL
    private var calls = 0
    init(file: URL) { self.file = file }
    func localFile(for reference: String, in document: RemoteDocumentLocation) async throws -> URL {
        calls += 1
        if calls == 2 {
            throw NSError(domain: "VoiceOverFixture", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Local image fixture unavailable. Tap to retry."])
        }
        return file
    }
}

private struct ImageFixture: View {
    let resolver: LocalImageResolver
    let location: RemoteDocumentLocation
    init() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("voiceover-diagram.png")
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200))
        let bytes = renderer.pngData { context in
            UIColor.systemPurple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
            ("LOCAL DIAGRAM" as NSString).draw(at: CGPoint(x: 35, y: 90),
                withAttributes: [.font: UIFont.boldSystemFont(ofSize: 24), .foregroundColor: UIColor.white])
        }
        try! bytes.write(to: file)
        resolver = LocalImageResolver(file: file)
        let profile = ConnectionProfile(name: "Local fixture", host: "fixture.invalid", username: "fixture",
                                        identityID: UUID(), startingDirectory: "/fixture")
        location = .init(profile: profile, path: "/fixture/report.md")
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading) {
                    Text("Local image accessibility check").accessibilityAddTraits(.isHeader)
                    RemoteInlineImage(reference: "diagram.png", alt: "Purple local project diagram",
                                      location: location, resolver: resolver, viewportHeight: 900)
                    Text("End of local image fixture")
                }.padding()
            }.coordinateSpace(name: "readerViewport")
                .navigationTitle("Image fixture")
        }
    }
}

private actor MissingImageFixtureService: RemoteFileService {
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.notFound }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}

private struct MissingImageFixture: View {
    let resolver: RemoteResourceResolver
    let location: RemoteDocumentLocation
    init() {
        let profile = ConnectionProfile(name: "Moved audit fixture", host: "fixture.invalid", username: "fixture", identityID: UUID())
        location = .init(profile: profile, path: "/new/wardrobe/audit.md")
        resolver = RemoteResourceResolver(
            service: MissingImageFixtureService(),
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }
    var body: some View {
        NavigationStack {
            DocumentContentView(text: "# Moved audit\n\n![Audit screenshot](/old/wardrobe/02-item-before.png)",
                                markdown: true, source: false, filename: "audit.md", location: location, resolver: resolver)
                .navigationTitle("audit.md")
        }
    }
}

private struct StaleReaderFixture: View {
    @State private var model: AppModel?
    var body: some View {
        Group {
            if let model, let profile = model.metadata.connections.first {
                NavigationStack {
                    ReaderView(model: model, profile: profile,
                        entry: .init(name: "Too large.md", path: "/Projects/Too large.md", kind: .file))
                }
            } else { ProgressView("Preparing local cached fixture") }
        }.task {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let value = try! AppModel(directory: directory)
            await value.setDemo(true)
            let profile = value.metadata.connections[0]
            value.cache(Data("# Cached local report\n\nPreviously loaded report text.".utf8),
                        id: profile.id, path: "/Projects/Too large.md")
            if ProcessInfo.processInfo.arguments.contains("--voiceover-delayed-fixture"),
               let service = value.service as? CoalescingFileService,
               let demo = Mirror(reflecting: service).children.first(where: { $0.label == "base" })?.value as? DemoRemoteFileService {
                // Reuse the preceding reader probe's immutable fixture-actor lookup.
                await demo.configure(delayNanoseconds: 15_000_000_000, failure: nil)
            }
            model = value
        }
    }
}

/// A reader with nothing cached over a read slow enough for VoiceOver to focus its placeholder.
private struct SlowReaderFixture: View {
    @State private var model: AppModel?
    var body: some View {
        Group {
            if let model, let profile = model.metadata.connections.first {
                NavigationStack {
                    List {
                        NavigationLink("Long lines.json") {
                            ReaderView(model: model, profile: profile,
                                entry: .init(name: "Long lines.json", path: "/Projects/Long lines.json", kind: .file))
                        }
                    }.navigationTitle("Slow reader fixture")
                }
            } else { ProgressView("Preparing slow reader fixture") }
        }.task {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let value = try! AppModel(directory: directory)
            await value.setDemo(true)
            if let service = value.service as? CoalescingFileService,
               let demo = Mirror(reflecting: service).children.first(where: { $0.label == "base" })?.value as? DemoRemoteFileService {
                await demo.configure(delayNanoseconds: 3_000_000_000, failure: nil)
            }
            model = value
        }
    }
}

/// Records what VoiceOver focuses, which its speech can lag behind, for the tests to read.
/// The path is shared because both the app and its test runner see the host's file system.
private enum VoiceOverFocusLog {
    @MainActor static func start() {
        guard let path = ProcessInfo.processInfo.environment["VOICEOVER_FOCUS_LOG"] else { return }
        FileManager.default.createFile(atPath: path, contents: nil)
        // A request must never count as a focus event or reset the quiet interval.
        let requests = path + ".requests"
        FileManager.default.createFile(atPath: requests, contents: nil)
        ReaderView.observeTitleFocusRequest = { posted in
            guard let file = FileHandle(forWritingAtPath: requests) else { return }
            defer { try? file.close() }
            let event = posted ? "posted screenChanged" : "skipped with VoiceOver off"
            file.seekToEndOfFile()
            file.write(Data("VO READER TITLE \(Date().timeIntervalSince1970) \(event)\n".utf8))
        }
        NotificationCenter.default.addObserver(forName: UIAccessibility.elementFocusedNotification, object: nil, queue: .main) { notification in
            guard let element = notification.userInfo?[UIAccessibility.focusedElementUserInfoKey] as? NSObject,
                  let file = FileHandle(forWritingAtPath: path) else { return }
            MainActor.assumeIsolated {
                let value = (element.accessibilityValue ?? "").prefix(24).replacingOccurrences(of: "\n", with: " ")
                let label = (element.accessibilityLabel ?? "").prefix(24).replacingOccurrences(of: "\n", with: " ")
                let line = String(format: "%.3f ", Date().timeIntervalSince1970)
                    + "\(type(of: element)) value='\(value)' label='\(label)' header=\(element.accessibilityTraits.contains(.header)) frame=\(element.accessibilityFrame)\n"
                file.seekToEndOfFile(); file.write(Data(line.utf8)); try? file.close()
            }
        }
    }
}

/// Records the touches that reach the app although VoiceOver is on. The simulator gives the app only
/// the start of such a touch, so UIKit cancels it. VoiceOver's own presses end instead.
private enum LeakedTouchLog {
    @MainActor static func start() {
        guard ProcessInfo.processInfo.environment["VOICEOVER_TOUCH_LOG"] != nil,
              let original = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.sendEvent(_:))),
              let recording = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.recordLeakedTouches(_:))) else { return }
        method_exchangeImplementations(original, recording)
    }
}
private extension UIApplication {
    /// Exchanged with `sendEvent`, so the call below is to UIKit's own.
    @objc dynamic func recordLeakedTouches(_ event: UIEvent) {
        if UIAccessibility.isVoiceOverRunning, let touches = event.allTouches, touches.contains(where: { $0.phase == .cancelled }),
           let path = ProcessInfo.processInfo.environment["VOICEOVER_TOUCH_LOG"] {
            if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
            if let file = FileHandle(forWritingAtPath: path) {
                file.seekToEndOfFile(); file.write(Data("\(Date().timeIntervalSince1970)\n".utf8)); try? file.close()
            }
        }
        recordLeakedTouches(event)
    }
}

@main struct RemoteFilesApp: App {
    init() { VoiceOverFocusLog.start(); LeakedTouchLog.start(); XCTestAnimationCount.repair() }
    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("--small-features-fixture") { SmallFeatureFixture() }
            else if ProcessInfo.processInfo.arguments.contains("--folder-results-fixture") { FolderResultsFixture() }
            else if ProcessInfo.processInfo.arguments.contains("--missing-image-fixture") { MissingImageFixture() }
            else if ProcessInfo.processInfo.arguments.contains("--voiceover-image-fixture") { ImageFixture() }
            else if ProcessInfo.processInfo.arguments.contains("--voiceover-stale-fixture") { StaleReaderFixture() }
            else if ProcessInfo.processInfo.arguments.contains("--voiceover-slow-reader-fixture") { SlowReaderFixture() }
            else if ProcessInfo.processInfo.arguments.contains("--voiceover-table-links-fixture") {
                NavigationStack {
                    DocumentContentView(text: largeTableLinkFixture, markdown: true, source: false)
                        .navigationTitle("Local Markdown fixture")
                }
            }
            else { RemoteFilesRootView() }
        }
    }
}

/// A stopped download with 150 failed files. Nothing here reaches a server or a ledger.
@MainActor @Observable private final class FolderResultsQueue: FolderTransferQueue {
    private(set) var items: [FolderTransfer]
    private(set) var activeID: UUID?
    let persistenceError: String? = nil
    let isForeground = true
    @ObservationIgnored private var submitted = false
    /// 255 bytes, the longest name a transfer accepts.
    static let longName = "Open-" + String(repeating: "long-name-", count: 24) + "-finish.md"

    init(profile: ConnectionProfile, trusted: ServerHostKeys) {
        items = [FolderTransfer(profile: profile, name: Self.longName, remotePath: "/Projects/" + Self.longName, direction: .download,
                                state: .failed, files: 351, completedFiles: 200, skipped: 3, failed: 150, bytes: 200, totalBytes: 351,
                                discoveryComplete: true, prepared: true, trusted: trusted)]
    }
    func submit() throws {
        guard !submitted else { throw FolderTransferFailure.busy }
        submitted = true
        activeID = items[0].id
        items[0].state = .running
        items[0].failed = 0
    }
    func results(_ id: UUID, in group: FolderTransferResult.Group?, after: Int64) async throws -> FolderTransferResults {
        let live = activeID != nil
        let counts = FolderTransferResults.Counts(failed: live ? 0 : 150, skipped: 3, notFinished: live ? 151 : 1, completed: 200)
        guard let group, group != .skipped else { return .init(counts: counts, isLive: live) }
        let end = min(Int(after) + 100, counts[group])
        return .init(counts: counts, rows: (Int(after)..<max(Int(after), end)).map { index in
            .init(id: UUID(uuidString: String(format: "F4000000-0000-0000-0000-%012d", index))!,
                  path: index == 0 ? Self.longName : "Notes/File \(index + 1).md", isFolder: false, size: 1,
                  reason: group == .failed ? "Permission denied." : nil, inFlight: live && index == 0)
        }, next: end < counts[group] ? Int64(end) : nil, isLive: live)
    }
    func closeResults(_ id: UUID) {}
    func setForeground(_ foreground: Bool, sceneID: UUID) {}
    func removeScene(_ sceneID: UUID) {}
    func finishLocalWork() {}
    func pause(_ id: UUID) {}
    func cancel(_ id: UUID) {}
    func interrupt(reason: String) async {}
    func remove(_ id: UUID) throws {}
    func remove(_ ids: Set<UUID>) throws {}
    func drainUploadInspection(for jobs: Set<UUID>) async {}
    func completedURL(_ id: UUID) throws -> URL { throw FolderTransferFailure.unavailable }
    func reviewUpload(_ id: UUID) async throws -> FolderUploadReview { throw FolderTransferFailure.unavailable }
    func discardUploadReview(_ jobID: UUID, reviewID: UUID?) {}
    func changes(on connection: UUID, in directory: String) -> Int { 0 }
}

private struct FolderResultsFixture: View {
    @State private var model: AppModel?
    var body: some View {
        Group {
            if let model { AppNavigation(model: model) }
            else { ProgressView("Preparing folder results fixture…") }
        }
        .task {
            guard model == nil else { return }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FolderResults-" + UUID().uuidString)
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let key = try! HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
            let identity = IdentityMetadata(id: UUID(), name: "Fixture", publicKey: key.publicKey, fingerprint: key.fingerprint,
                                            requiresPassphrase: false, keychainReference: "never-read")
            let profile = ConnectionProfile(name: "Fixture Mac", host: "fixture.invalid", username: "fixture",
                                            identityID: identity.id, startingDirectory: "/Projects")
            var metadata = AppMetadata(); metadata.connections = [profile]; metadata.identities = [identity]
            let trust = try! HostTrustStore.shared(fileURL: directory.appendingPathComponent("known-hosts-v1.json"))
            for endpoint in HostEndpoint.all(of: profile) { try! await trust.trustUnknown(endpoint: endpoint, key: key) }
            let queue = FolderResultsQueue(profile: profile, trusted: await trust.trustedKeys(for: profile)!)
            let value = try! AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0),
                                      folderSession: FolderTransferSession(queue: queue) { _, _, _ in try queue.submit() })
            try! await value.metadataStore.save(metadata)
            await value.load()
            value.markConnected(profile.id)
            value.sheet = .folderTransfers
            model = value
        }
    }
}

/// All transports here are mocks. These fixtures never connect to a server or read a private key.
private actor SmallFeatureKeyInstaller: PublicKeyInstalling {
    let directory: URL
    init(directory: URL) { self.directory = directory }
    func install(_ request: PublicKeyInstallationRequest, password: String) async throws -> PublicKeyInstallationResult {
        let file = directory.appendingPathComponent("mock-installed-public-keys.json")
        var keys = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: file))) ?? []
        if keys.contains(request.publicKey) { return .alreadyInstalled }
        keys.append(request.publicKey); try JSONEncoder().encode(keys).write(to: file, options: .atomic)
        return .installed
    }
    func cancelAll() {}
}

private actor SmallFeatureFileService: RemoteFileService {
    let base = DemoRemoteFileService(delayNanoseconds: 0)
    let slow: Bool
    private var generation = 0
    init(slow: Bool) { self.slow = slow }
    private func delay(_ path: String) async throws {
        let before = generation
        if slow && path != "/Projects" { try await Task.sleep(for: .seconds(15)) }
        try Task.checkCancellation()
        guard before == generation else { throw CancellationError() }
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        try await delay(path); return try await base.listDirectory(profile: profile, path: path)
    }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data {
        try await delay(path); return try await base.readFile(profile: profile, path: path, limit: limit)
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        try await delay(path); return try await base.resolveEntry(profile: profile, path: path)
    }
    func disconnect() { generation += 1 }
}

private struct SmallFeatureFixture: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: AppModel?
    var body: some View {
        Group {
            if let model { AppNavigation(model: model) }
            else { ProgressView("Preparing local feature fixtures…") }
        }
        .task {
            guard model == nil else { return }
            let args = ProcessInfo.processInfo.arguments
            let label = args.first(where: { $0.hasPrefix("--feature-case=") })?.dropFirst("--feature-case=".count) ?? "default"
            let safe = String(label).replacingOccurrences(of: "[^a-zA-Z0-9-]", with: "", options: .regularExpression)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteFilesFeatureFixture-" + safe)
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let key = try! Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))
            let details = try! HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: key).publicKey)
            let identity = IdentityMetadata(id: UUID(uuidString: "F1000000-0000-0000-0000-000000000001")!, name: "Fixture Public Identity",
                publicKey: details.publicKey, fingerprint: details.fingerprint, requiresPassphrase: false, keychainReference: "never-read")
            let profile = ConnectionProfile(id: UUID(uuidString: "F2000000-0000-0000-0000-000000000001")!, name: "Fixture Mac", host: "fixture.invalid",
                username: "fixture", identityID: identity.id, startingDirectory: "/Projects")
            let value = try! AppModel(directory: directory,
                fileService: CoalescingFileService(base: SmallFeatureFileService(slow: args.contains("--feature-slow-read"))),
                publicKeyInstaller: SmallFeatureKeyInstaller(directory: directory))
            if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("library-v1.json").path) {
                var metadata = AppMetadata(); metadata.connections = [profile]; metadata.identities = [identity]
                metadata.favourites = [.init(connectionID: profile.id, path: "/Projects", name: "Projects")]
                metadata.recents = [.init(id: UUID(uuidString: "F3000000-0000-0000-0000-000000000001")!, connectionID: profile.id,
                    path: "/Projects/Weekly review.md", name: "Weekly review.md")]
                try! await value.metadataStore.save(metadata)
            }
            await value.load(); model = value
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model?.isForeground = false; Task { await model?.background() } }
            if phase == .active { model?.isForeground = true; model?.sessionRevision += 1 }
        }
    }
}
