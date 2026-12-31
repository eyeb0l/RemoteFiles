#if os(iOS)
import NIOSSH
import SwiftUI
import UIKit
import XCTest
@testable import RemoteFilesCore
@testable import RemoteFilesUI

/// One cold foreground queue per process. device-lab.py test --queue-screen download|upload
/// uses the immediate component unless --queue-guest points at a disposable rfbench guest.
/// Stage source/queue-000.bin ... source/queue-099.bin (8,192 copies of byte 0 ... 99)
/// and an empty output/ under files/avalanche. The guest owner verifies and retires output/.
/// The same synthetic bytes are checked here after timing, including a full SFTP read-back.
@MainActor final class QueueScreenTests: XCTestCase {
    func testDownloads() async throws { try await measure(upload: false) }
    func testUploads() async throws { try await measure(upload: true) }

    private func measure(upload: Bool) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let transport = environment["REMOTEFILES_QUEUE_SCREEN"] else { throw XCTSkip("Opt in with --queue-screen") }
        #if targetEnvironment(simulator)
        let platform = "simulator"
        guard transport == "component" else { throw ScreenError.configuration }
        #else
        let platform = "device"
        #endif
        let identities = IdentityStore(secretStore: FixtureIdentitySecrets(), biometricStore: nil, secureEnclave: nil)
        let local = transport == "component" ? ImmediateQueueService() : nil
        let model = try AppModel(directory: temporaryURL(), fileService: local, identities: identities)
        addTeardownBlock { await model.disconnect() }
        await model.load()
        var profile = ConnectionProfile(name: "Queue screen", host: "fixture.invalid", username: "rfbench",
                                        identityID: UUID(), startingDirectory: "/component")
        if transport == "sftp" {
            func setting(_ key: String) throws -> String {
                guard let value = environment["REMOTEFILES_QUEUE_SCREEN_" + key], !value.isEmpty else { throw ScreenError.configuration }
                return value
            }
            profile.host = try setting("HOST")
            profile.port = try XCTUnwrap(Int(setting("PORT")))
            profile.startingDirectory = try setting("ROOT")
            let identity = try await identities.importKey(name: "Disposable", openSSH: setting("KEY"))
            profile.identityID = identity.id
            model.metadata.identities = [identity]
            try await model.trust.trustUnknown(endpoint: HostEndpoint(host: profile.host, port: profile.port),
                                               key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: setting("PIN"))))
        } else if local == nil { throw ScreenError.configuration }
        model.metadata.connections = [profile]
        try await model.saveAndLoad()
        let downloads = try XCTUnwrap(model.downloads), transfers = try XCTUnwrap(model.transfers)
        let directory = profile.startingDirectory + (upload ? "/output" : "/source")
        // Preflight on the browser connection. The queue starts its own cold transport.
        let entries = try await listing(model, profile, directory, empty: upload)
        var files: [URL] = []
        if upload {
            let staging = try model.incomingUploadDirectory()
            for (name, data) in queueBytes.sorted(by: { $0.key < $1.key }) {
                let file = staging.appendingPathComponent(name)
                try data.write(to: file, options: [.withoutOverwriting, .completeFileProtection])
                files.append(file)
            }
        }

        let window = try TestWindow.show(NavigationStack {
            if upload { TransfersView(model: model) } else { DownloadsView(model: model) }
        })
        defer { window.close() }
        let frames = QueueFrames(window: window) {
            upload ? transfers.activeID != nil && transfers.items.contains(where: \.isPending)
                   : downloads.activeID != nil && downloads.items.contains(where: \.isPending)
        }
        defer { frames.stop() }
        try await waitUntil("the foreground queue and a display cadence") { frames.ready }
        let thermalStart = ProcessInfo.processInfo.thermalState.rawValue
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let start = frames.begin()
        if upload { await model.enqueueUploads(files, to: profile, directory: directory) }
        else { model.enqueueDownloads(profile: profile, entries: entries) }
        let enqueued = CACurrentMediaTime()
        try await waitUntil("the queue to drain", within: .seconds(300), every: .milliseconds(5)) {
            guard frames.foreground else { throw ScreenError.background }
            return upload ? transfers.activeID == nil && !transfers.items.contains(where: \.isPending)
                          : downloads.activeID == nil && !downloads.items.contains(where: \.isPending)
        }
        let drained = CACurrentMediaTime()
        // Include a gap spanning the final save, even if that save stalled the main run loop.
        try await waitUntil("the first display callback after drain") { frames.last > drained }
        frames.stop()
        let thermalEnd = ProcessInfo.processInfo.thermalState.rawValue
        guard frames.foreground, let firstVisible = frames.firstVisible, frames.scrolled > 0 else { throw ScreenError.noVisibleWork }
        guard model.errorMessage == nil, downloads.persistenceError == nil, transfers.persistenceError == nil else {
            throw ScreenError.queue
        }
        if upload {
            guard transfers.items.count == queueBytes.count, Set(transfers.items.map(\.filename)) == Set(queueBytes.keys),
                  transfers.items.allSatisfy({ $0.state == .completed }) else { throw ScreenError.queue }
            for entry in try await listing(model, profile, directory, empty: false) {
                let data = try await model.service.readDocumentFile(profile: profile, path: entry.path,
                                                                    allowedRoot: directory, limit: 8192)
                guard data == queueBytes[entry.name] else { throw ScreenError.contents }
            }
        } else {
            guard downloads.items.count == queueBytes.count, Set(downloads.items.map(\.filename)) == Set(queueBytes.keys),
                  downloads.items.allSatisfy({ $0.state == .completed }) else { throw ScreenError.queue }
            for item in downloads.items {
                guard try Data(contentsOf: downloads.completedURL(item.id)) == queueBytes[item.filename] else { throw ScreenError.contents }
            }
        }

        let gaps = frames.gaps.sorted()
        let maxGap = try XCTUnwrap(gaps.last)
        let sample: [String: Any] = [
            "direction": upload ? "upload" : "download", "platform": platform, "transport": transport,
            "verifiedFiles": queueBytes.count, "bytesPerFile": 8192, "systemVersion": UIDevice.current.systemVersion,
            "enqueueMS": (enqueued - start) * 1000, "elapsedMS": (drained - start) * 1000,
            "firstVisibleMS": (firstVisible - start) * 1000,
            "activeFrames": frames.active, "visibleFrames": frames.visible, "scrollFrames": frames.scrolled,
            "idleMedianMS": frames.idleMedian, "frames": gaps.count, "medianGapMS": gaps[gaps.count / 2],
            "p95GapMS": gaps[(gaps.count * 95 - 1) / 100], "maxGapMS": maxGap,
            "gapsOverTwiceIdle": gaps.filter { $0 > 2 * frames.idleMedian + 1 }.count,
            "thermalStart": thermalStart, "thermalEnd": thermalEnd, "lowPower": lowPower
        ]
        let json = try JSONSerialization.data(withJSONObject: sample, options: [.sortedKeys])
        print("DEVICE_QUEUE_SCREEN " + String(decoding: json, as: UTF8.self))
    }

    private func listing(_ model: AppModel, _ profile: ConnectionProfile, _ directory: String, empty: Bool) async throws -> [RemoteEntry] {
        let snapshot = try await model.service.listDirectory(profile: profile, path: directory)
        let entries = snapshot.entries.sorted { $0.name < $1.name }
        guard snapshot.path == directory, entries.map(\.name) == (empty ? [] : queueBytes.keys.sorted()),
              entries.allSatisfy({ $0.kind == .file && $0.path == directory + "/" + $0.name && $0.size == 8192 })
        else { throw ScreenError.contents }
        return entries
    }
}

private enum ScreenError: Error { case configuration, background, noVisibleWork, queue, contents }

private let queueBytes = Dictionary(uniqueKeysWithValues: (0..<100).map {
    (String(format: "queue-%03d.bin", $0), Data(repeating: UInt8($0), count: 8192))
})

/// Measure callback intervals on the main run loop. Warm up with the empty queue and keep the
/// last timestamp across synchronous admission so a freeze there is counted.
@MainActor private final class QueueFrames: NSObject {
    private let window: TestWindow
    private let running: () -> Bool
    private weak var list: UICollectionView?
    private var link: CADisplayLink?
    private(set) var gaps: [Double] = []
    private(set) var last: CFTimeInterval = 0, idleMedian = 0.0
    private(set) var active = 0, visible = 0, scrolled = 0
    private(set) var firstVisible: CFTimeInterval?
    private var lostFocus = false
    var foreground: Bool { !lostFocus && window.isKeyWindow && window.windowScene?.activationState == .foregroundActive }
    var ready: Bool { foreground && list?.window === window && gaps.count >= 12 }

    init(window: TestWindow, running: @escaping () -> Bool) {
        self.window = window
        self.running = running
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }
    func begin() -> CFTimeInterval {
        idleMedian = gaps.sorted()[gaps.count / 2]
        gaps.removeAll(keepingCapacity: true)
        NotificationCenter.default.addObserver(self, selector: #selector(resigned(_:)), name: UIApplication.willResignActiveNotification, object: nil)
        return CACurrentMediaTime()
    }
    func stop() {
        NotificationCenter.default.removeObserver(self)
        link?.invalidate()
        link = nil
    }
    @objc private func resigned(_ note: Notification) { lostFocus = true }
    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if last > 0 { gaps.append((now - last) * 1000) }
        last = now
        if list?.window !== window { list = window.views(UICollectionView.self).first }
        guard idleMedian > 0 else { return }
        guard foreground else { lostFocus = true; return }
        guard running() else { return }
        active += 1
        guard let list, list.window === window, !list.isHidden, list.visibleCells.count > 1 else { return }
        if firstVisible == nil { firstVisible = now }
        visible += 1
        let end = list.contentSize.height - list.bounds.height
        guard end > 0 else { return }
        let y = list.contentOffset.y
        list.setContentOffset(CGPoint(x: 0, y: y >= end ? 0 : min(y + 16, end)), animated: false)
        if list.contentOffset.y != y { scrolled += 1 }
    }
}

/// Data travels through the real protected queues, but neither calls nor bytes leave the host.
private actor ImmediateQueueService: FakeFileService, RemoteFileUploading {
    private var uploaded: [String: Data] = [:]
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        let files = path == "/component/source" ? queueBytes : uploaded
        return .init(path: path, entries: files.map {
            .init(name: $0.key, path: path + "/" + $0.key, kind: .file, size: UInt64($0.value.count))
        })
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let name = RemotePath.name(of: path)
        guard canonicalRoot == "/component/source", let bytes = queueBytes[name], bytes.count <= limit else { throw ScreenError.contents }
        try bytes.write(to: destination, options: .completeFileProtectionUnlessOpen)
        let count = UInt64(bytes.count)
        await progress(.init(receivedBytes: count, totalBytes: count, isComplete: true))
        return .init(name: name, path: path, kind: .file, size: count)
    }
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let version = try await source.describe()
        guard version.size == 8192, request.directory == "/component/output" else { throw ScreenError.contents }
        await started(version, 0)
        let data = try await source.read(at: 0, count: 8192)
        guard uploaded[request.name] == nil else { throw ScreenError.contents }
        uploaded[request.name] = data
        await progress(.init(receivedBytes: version.size, totalBytes: version.size, isComplete: true))
        return .init(name: request.name, path: request.directory + "/" + request.name, kind: .file, size: version.size)
    }
    func readDocumentFile(profile: ConnectionProfile, path: String, allowedRoot: String, limit: Int) async throws -> Data {
        guard let bytes = uploaded[RemotePath.name(of: path)], bytes.count <= limit else { throw ScreenError.contents }
        return bytes
    }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {}
}
#endif
