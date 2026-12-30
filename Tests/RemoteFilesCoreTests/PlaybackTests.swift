#if os(iOS)
import XCTest
import AVKit
import Network
import SwiftUI
@testable import RemoteFilesCore
@testable import RemoteFilesUI

@MainActor @Observable private final class NativeVideoState { var presented = false }
private struct NativeVideoFixture: View {
    let playback: RemotePlaybackController
    @Bindable var state: NativeVideoState
    var body: some View {
        Color.clear.background {
            NativeVideoPlayerPresentation(player: playback.player, isPresented: $state.presented)
                .frame(width: 0, height: 0)
        }
    }
}

private actor CachedPlaybackService: FakeFileService {
    private let demo = DemoRemoteFileService(delayNanoseconds: 0)
    private var failure: Error?
    func fail(_ error: Error) { failure = error }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        if let failure { throw failure }
        return try await demo.resolveEntry(profile: profile, path: path)
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        try await demo.downloadFile(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination, limit: limit)
    }
}

@MainActor final class PlaybackTests: XCTestCase {
    func testCachedMediaViewKeepsDisconnectedStatusAndStopsAfterSecurityFailure() async throws {
        let directory = temporaryURL()
        let service = CachedPlaybackService()
        let model = try AppModel(directory: directory, fileService: service)
        let profile = ConnectionProfile(name: "Cached playback", host: "fixture.invalid", username: "fixture", identityID: UUID())
        let entry = RemoteEntry(name: "Sample video.mp4", path: "/Projects/Sample video.mp4", kind: .file)
        let location = RemoteDocumentLocation(profile: profile, path: entry.path)
        let cached = try await model.resources.localFile(for: "Sample%20video.mp4", in: location)
        defer { try? FileManager.default.removeItem(at: cached) }
        await service.fail(RemoteFileError.unavailable("The server could not be reached."))
        model.handle(RemoteFileError.timedOut, profile: profile)
        let window = try TestWindow.show(RemoteMediaView(model: model, profile: profile,
            entry: entry, kind: .video, refreshID: 0).environment(\.scenePhase, .active))
        defer { window.close() }
        func players(_ controller: UIViewController) -> [AVPlayerViewController] {
            (controller as? AVPlayerViewController).map { [$0] } ?? controller.children.flatMap(players)
        }
        try await waitUntil {
            players(window.rootViewController!).contains { $0.player?.currentItem != nil && $0.viewIfLoaded?.window === window }
        }
        let player = try XCTUnwrap(players(window.rootViewController!).compactMap(\.player).first { $0.currentItem != nil })
        // Wait beyond player allocation: the view publishes status and recents after preparation.
        try await waitUntil {
            player.currentItem?.status == .readyToPlay && model.metadata.recents.contains { $0.path == entry.path }
        }
        XCTAssertEqual(model.connectionStates[profile.id], "Disconnected", "Preparing cached playback cannot verify SSH")
        player.play()
        model.handle(HostTrustError.invalidStore, profile: profile)
        try await waitUntil { player.currentItem == nil && player.rate == 0 }
        XCTAssertEqual(model.connectionStates[profile.id], "Disconnected")
        await model.disconnect()
    }

    func testFullscreenPresentsNativeControllerAndRestoresSamePlayer() async throws {
        let source = try await downloaded("Sample video.mp4")
        let playback = RemotePlaybackController()
        defer { playback.stop() }
        try await playback.prepare(source, filename: "clip.mp4")
        let player = try XCTUnwrap(playback.player)
        await player.seek(to: CMTime(seconds: 0.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        let state = NativeVideoState()
        let window = try TestWindow.show(NativeVideoFixture(playback: playback, state: state))
        defer { window.close() }
        func native(_ root: UIViewController) -> AVPlayerViewController? {
            if let value = root as? AVPlayerViewController { return value }
            if let presented = root.presentedViewController, let value = native(presented) { return value }
            return root.children.lazy.compactMap(native).first
        }
        state.presented = true
        try await waitUntil { native(window.rootViewController!)?.view.window != nil }
        let fullscreen = try XCTUnwrap(native(window.rootViewController!))
        XCTAssertEqual(fullscreen.modalPresentationStyle, .fullScreen)
        XCTAssertTrue(fullscreen.showsPlaybackControls)
        XCTAssertFalse(fullscreen.allowsPictureInPicturePlayback)
        XCTAssertTrue(fullscreen.player === player)
        XCTAssertEqual(player.currentTime().seconds, 0.5, accuracy: 0.1)
        try await waitUntil { !fullscreen.isBeingPresented }
        fullscreen.dismiss(animated: false)
        try await waitUntil { !state.presented }
        XCTAssertTrue(playback.player === player)
        XCTAssertNotNil(player.currentItem)
        XCTAssertNil(fullscreen.player, "Dismissal must release the fullscreen attachment, not the playback session")
        state.presented = true
        try await waitUntil { native(window.rootViewController!)?.view.window != nil }
        let reopened = try XCTUnwrap(native(window.rootViewController!))
        try await waitUntil { !reopened.isBeingPresented }
        playback.stop()
        try await waitUntil { !state.presented }
        XCTAssertNil(native(window.rootViewController!))
        XCTAssertNil(player.currentItem)
    }

    private func downloaded(_ name: String) async throws -> URL {
        let profile = ConnectionProfile(name: "Playback fixture", host: "fixture.invalid", username: "fixture", identityID: UUID())
        let url = temporaryURL(extension: "resource")
        _ = try await DemoRemoteFileService(delayNanoseconds: 0).downloadFile(profile: profile,
            path: "/Projects/" + name, allowedRoot: "/Projects", destination: url, limit: 128 * 1024 * 1024)
        return url
    }
    private func checkPlayback(_ name: String, mediaType: AVMediaType) async throws {
        let source = try await downloaded(name)
        let controller = RemotePlaybackController()
        defer { controller.stop() }
        try await controller.prepare(source, filename: name)
        let player = try XCTUnwrap(controller.player)
        let item = try XCTUnwrap(player.currentItem)
        let asset = try XCTUnwrap(item.asset as? AVURLAsset)
        XCTAssertTrue(asset.url.isFileURL)
        XCTAssertEqual(asset.url.pathExtension, (name as NSString).pathExtension)
        XCTAssertEqual(asset.referenceRestrictions, .forbidAll)
        let tracks = try await asset.loadTracks(withMediaType: mediaType)
        XCTAssertFalse(tracks.isEmpty)
        try await waitUntil { item.status != .unknown }
        XCTAssertEqual(item.status, .readyToPlay)
        XCTAssertEqual(player.rate, 0, "Opening a preview must not autoplay")

        // The player must survive the resource cache unlinking/replacing its copy.
        try FileManager.default.removeItem(at: source)
        XCTAssertTrue(FileManager.default.fileExists(atPath: asset.url.path))
        await player.seek(to: CMTime(seconds: 0.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        try await waitUntil { player.currentTime().seconds > 0.75 }
        controller.pause()
        XCTAssertEqual(player.rate, 0)
        controller.stop()
        XCTAssertNil(controller.player)
        XCTAssertNil(player.currentItem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: asset.url.deletingLastPathComponent().path))
    }
    func testMP4VideoPlaybackSeekingAndCleanup() async throws {
        try await checkPlayback("Sample video.mp4", mediaType: .video)
    }
    func testM4AAudioPlaybackSeekingAndCleanup() async throws {
        try await checkPlayback("Sample audio.m4a", mediaType: .audio)
    }
    func testMP3WAVFLACAIFFAndAACPlayback() async throws {
        for ext in ["mp3", "wav", "flac", "aiff", "aac"] {
            try await checkPlayback("Sample audio." + ext, mediaType: .audio)
        }
    }
    func testMOVVideoPlayback() async throws {
        try await checkPlayback("Sample video.mov", mediaType: .video)
    }
    func testRapidSkipsAccumulateAndOnlyTheLastPreciseSeekWins() async throws {
        let source = temporaryURL(extension: "wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000 * 45))
        silence.frameLength = silence.frameCapacity
        do {
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            try file.write(from: silence)
        }
        let playback = RemotePlaybackController()
        defer { playback.stop() }
        try await playback.prepare(source, filename: "fixture.wav")
        let player = try XCTUnwrap(playback.player)
        try await waitUntil { player.currentItem?.status == .readyToPlay }
        for expected in [10.0, 20, 30] {
            playback.seek(to: playback.elapsed + 10)
            XCTAssertEqual(playback.elapsed, expected)
        }
        playback.seek(to: playback.elapsed - 10)
        XCTAssertEqual(playback.elapsed, 20)
        playback.seek(to: 12.375)
        XCTAssertTrue(playback.seeking)
        XCTAssertEqual(playback.elapsed, 12.375)
        try await waitUntil { !playback.seeking }
        XCTAssertEqual(player.currentTime().seconds, 12.375, accuracy: 1.0 / 600)
        XCTAssertEqual(playback.elapsed, 12.375, accuracy: 1.0 / 600)
        XCTAssertEqual(playback.resumeTime, playback.elapsed)
        playback.seek(to: 60)
        XCTAssertEqual(playback.elapsed, playback.duration)
        XCTAssertNil(playback.resumeTime)
        try await waitUntil { !playback.seeking }
        XCTAssertEqual(player.currentTime().seconds, playback.duration, accuracy: 0.25)
        playback.seek(to: -1)
        XCTAssertEqual(playback.elapsed, 0)
        XCTAssertNil(playback.resumeTime)
    }

    func testInterruptionResumeRequiresPermissionAndRouteLossOrManualPauseCancelsIt() async throws {
        let source = try await downloaded("Sample audio.m4a")
        let playback = RemotePlaybackController()
        defer { playback.stop() }
        try await playback.prepare(source, filename: "audio.m4a")
        let player = try XCTUnwrap(playback.player)
        playback.togglePlayback()
        try await waitUntil { playback.isPlaying }
        // Own-app deactivation is ignored; system deactivation pauses and resumes only when recommended.
        playback.handleAudioSessionDeactivation(source: .app)
        XCTAssertGreaterThan(player.rate, 0)
        // Ordering A: system interruption arrives before scene inactivity.
        playback.handleAudioSessionDeactivation(source: .system)
        playback.pauseForInactivity()
        XCTAssertEqual(player.rate, 0)
        try await waitUntil { !playback.isPlaying }
        playback.noteSceneActive()
        playback.handleAudioResumption(recommendation: .shouldResume)
        try await waitUntil { playback.isPlaying && player.rate > 0 }
        // Ordering B: scene inactivity arrives before system interruption (e.g. incoming call or Siri).
        playback.pauseForInactivity()
        XCTAssertEqual(player.rate, 0)
        playback.handleAudioSessionDeactivation(source: .system)
        playback.noteSceneActive()
        playback.handleAudioResumption(recommendation: .shouldResume)
        try await waitUntil { playback.isPlaying && player.rate > 0 }
        // Plain scene inactivity (Control Centre) without an interruption stays paused on return.
        playback.pauseForInactivity()
        XCTAssertEqual(player.rate, 0)
        playback.noteSceneActive()
        playback.handleAudioResumption(recommendation: .shouldResume)
        XCTAssertEqual(player.rate, 0)
        // Route changes: new output keeps playing; losing headphones pauses.
        playback.togglePlayback()
        try await waitUntil { playback.isPlaying && player.rate > 0 }
        playback.handleRouteChange(reason: .newDeviceAvailable)
        XCTAssertGreaterThan(player.rate, 0)
        playback.handleRouteChange(reason: .oldDeviceUnavailable)
        XCTAssertEqual(player.rate, 0)
        try await waitUntil { !playback.isPlaying }
        for manualPause in [false, true] {
            playback.togglePlayback()
            try await waitUntil { playback.isPlaying }
            playback.handleAudioSessionDeactivation(source: .system)
            try await waitUntil { !playback.isPlaying }
            if manualPause { playback.pause() }
            playback.handleAudioResumption(recommendation: manualPause ? .shouldResume : .shouldNotResume)
            XCTAssertEqual(player.rate, 0)
        }
        playback.togglePlayback()
        try await waitUntil { playback.isPlaying }
        playback.handleAudioSessionDeactivation(source: .system)
        playback.stop()
        playback.handleAudioResumption(recommendation: .shouldResume)
        XCTAssertEqual(player.rate, 0)
        XCTAssertNil(player.currentItem)
    }

    func testAudioControlsPublishTimeSeekPauseAndReplay() async throws {
        let source = try await downloaded("Sample audio.m4a")
        let controller = RemotePlaybackController()
        defer { controller.stop() }
        try await controller.prepare(source, filename: "audio.m4a")
        XCTAssertGreaterThan(controller.duration, 3)
        XCTAssertFalse(controller.isPlaying)
        controller.seek(to: 1)
        try await waitUntil { controller.elapsed >= 0.9 }
        controller.togglePlayback()
        try await waitUntil { controller.isPlaying && controller.elapsed > 1.2 }
        controller.togglePlayback()
        try await waitUntil { !controller.isPlaying }
        controller.seek(to: controller.duration)
        try await waitUntil { (controller.player?.currentTime().seconds ?? 0) >= controller.duration - 0.05 }
        controller.togglePlayback()
        try await waitUntil { controller.isPlaying && controller.elapsed < 1 }
    }
    func testVideoPublishesItsShapeAndAudioHasNone() async throws {
        let video = try await downloaded("Sample video.mp4")
        let audio = try await downloaded("Sample audio.m4a")
        let playback = RemotePlaybackController()
        defer { playback.stop() }
        try await playback.prepare(video, filename: "clip.mp4")
        XCTAssertEqual(try XCTUnwrap(playback.videoAspectRatio), 16.0 / 9.0, accuracy: 0.05)
        try await playback.prepare(audio, filename: "clip.m4a")
        XCTAssertNil(playback.videoAspectRatio)
        try await playback.prepare(video, filename: "clip.mp4")
        playback.stop()
        XCTAssertNil(playback.videoAspectRatio, "Stopping releases the file, and what it said about itself")
    }
    /// A playback file goes with its player. One found from another process was left by a crash.
    func testPlaybackFilesLeftByAPreviousProcessAreRemovedAndALivePlayersIsKept() async throws {
        let fm = FileManager.default
        let directory = temporaryURL()
        let leftovers = ["RemotePlayback-" + UUID().uuidString, "RemotePlayback-" + UUID().uuidString + "-" + UUID().uuidString]
        for name in leftovers + ["unrelated"] {
            try fm.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
            try Data("media".utf8).write(to: directory.appendingPathComponent(name).appendingPathComponent("media.m4a"))
        }
        RemotePlaybackController.removeLeftovers(in: directory)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path), ["unrelated"])

        // This process's own file, in the real temporary directory, survives the same sweep.
        let source = try await downloaded("Sample audio.m4a")
        let controller = RemotePlaybackController()
        defer { controller.stop() }
        try await controller.prepare(source, filename: "recording.m4a")
        func live() throws -> [String] {
            try fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path).filter { $0.hasPrefix("RemotePlayback-") && !RemotePlaybackController.isLeftover($0) }
        }
        XCTAssertEqual(try live().count, 1)
        RemotePlaybackController.removeLeftovers()
        XCTAssertEqual(try live().count, 1, "A player's file is not taken from under it")
        XCTAssertNotNil(controller.player)
    }
    func testCorruptRefreshPreservesPreviousPlayerAndReportsCodecError() async throws {
        let source = try await downloaded("Sample audio.m4a")
        let corrupt = temporaryURL()
        try Data("damaged media".utf8).write(to: corrupt)
        let controller = RemotePlaybackController()
        defer { controller.stop() }
        try await controller.prepare(source, filename: "recording.m4a")
        let previous = controller.player
        do {
            try await controller.prepare(corrupt, filename: "recording.m4a")
            XCTFail("Damaged media must not produce a player")
        } catch {
            XCTAssertTrue(error is PlaybackError)
            XCTAssertTrue(error.localizedDescription.contains("codec"))
        }
        XCTAssertTrue(controller.player === previous)
    }
    func testStopDuringPreparationCannotPublishAPlayer() async throws {
        let source = try await downloaded("Sample video.mp4")
        let controller = RemotePlaybackController()
        let task = Task { try await controller.prepare(source, filename: "clip.mp4") }
        await Task.yield()
        controller.stop()
        task.cancel()
        do { try await task.value; XCTFail("Cancelled preparation must not publish") }
        catch { XCTAssertTrue(error is CancellationError, "Received \(error)") }
        XCTAssertNil(controller.player)
    }
    func testCancelledFilePreparationErrorIsCancellation() async throws {
        let missing = temporaryURL()
        let controller = RemotePlaybackController()
        defer { controller.stop() }
        let task = Task {
            // Detached file setup can fail independently of its cancelled caller.
            withUnsafeCurrentTask { $0?.cancel() }
            try await controller.prepare(missing, filename: "clip.mp4")
        }
        do { try await task.value; XCTFail("Cancelled preparation must not succeed") }
        catch { XCTAssertTrue(error is CancellationError, "Received \(error)") }
        XCTAssertNil(controller.player)
    }
    func testCancelledPlayableLoadErrorIsCancellation() async throws {
        try await checkCancelledPlayableLoad(throwing: AVError(.operationCancelled))
    }
    func testCancelledPlayableLoadReturningFalseIsCancellation() async throws {
        try await checkCancelledPlayableLoad(throwing: nil)
    }
    private func checkCancelledPlayableLoad(throwing error: Error?) async throws {
        let source = try await downloaded("Sample video.mp4")
        let controller = RemotePlaybackController()
        defer { controller.stop() }
        let entered = expectation(description: "Preparation reached the playable load")
        var completion: CheckedContinuation<Bool, Error>?
        let task = Task {
            try await controller.prepare(source, filename: "clip.mp4", loadPlayable: { _ in
                try await withCheckedThrowingContinuation {
                    completion = $0
                    entered.fulfill()
                }
            })
        }
        // Synchronize at the load rather than relying on a yield or a short sleep.
        await fulfillment(of: [entered], timeout: 180)
        controller.stop()
        task.cancel()
        if let error { completion?.resume(throwing: error) }
        else { completion?.resume(returning: false) }
        do { try await task.value; XCTFail("Cancelled preparation must not publish") }
        catch { XCTAssertTrue(error is CancellationError, "Received \(error)") }
        XCTAssertNil(controller.player)
    }
    func testRuntimePlaybackFailureRemovesPlayerAndLocalCopy() async throws {
        let source = try await downloaded("Sample video.mp4")
        let controller = RemotePlaybackController()
        try await controller.prepare(source, filename: "clip.mp4")
        let item = try XCTUnwrap(controller.player?.currentItem)
        let url = try XCTUnwrap((item.asset as? AVURLAsset)?.url)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        try await waitUntil { controller.failure != nil }
        XCTAssertNil(controller.player)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(controller.failure?.contains("save the original") == true)
    }
    func testConnectedAndOfflineReadersRestorePausedPlaybackAfterBackground() async throws {
        let directory = temporaryURL()
        let service = DemoRemoteFileService(delayNanoseconds: 0)
        let model = try AppModel(directory: directory, fileService: service)
        let profile = ConnectionProfile(name: "Playback", host: "fixture.invalid", username: "fixture", identityID: UUID())
        let entry = RemoteEntry(name: "Sample video.mp4", path: "/Projects/Sample video.mp4", kind: .file)
        let store = try OfflineFileStore(directory: directory.appendingPathComponent("saved"))
        let pin = try await store.pin(profile: profile, entry: entry, allowedRoot: "/Projects", service: service)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }, window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func mountedPlayer(_ controller: UIViewController) -> AVPlayer? {
            if let video = controller as? AVPlayerViewController, video.viewIfLoaded?.window === window,
               let player = video.player, player.currentItem?.status == .readyToPlay { return player }
            return controller.children.lazy.compactMap { mountedPlayer($0) }.first
        }
        func offline(_ phase: ScenePhase) -> some View {
            OfflineReaderView(pin: pin, store: store, initialFragment: nil, openDocument: { _ in })
                .environment(\.scenePhase, phase)
        }
        for saved in [false, true] {
            let local = UIHostingController(rootView: offline(.active))
            let remote = UIHostingController(rootView: RemoteMediaView(model: model, profile: profile, entry: entry,
                kind: .video, refreshID: 0).environment(\.scenePhase, .active))
            let host: UIViewController = saved ? local : remote
            window.rootViewController = host
            window.makeKeyAndVisible()
            try await waitUntil { mountedPlayer(host) != nil }
            let original = try XCTUnwrap(mountedPlayer(host))
            original.play()
            try await waitUntil { original.currentTime().seconds >= 1 }
            if saved {
                local.rootView = offline(.inactive)
                try await waitUntil { original.rate == 0 }
                XCTAssertNotNil(original.currentItem)
            } else { original.pause() }
            let stoppedAt = original.currentTime().seconds
            if saved { local.rootView = offline(.background) }
            else { model.isForeground = false }
            try await waitUntil { original.currentItem == nil && original.rate == 0 }
            if saved { local.rootView = offline(.active) }
            else { model.isForeground = true }
            try await waitUntil {
                guard let replacement = mountedPlayer(host), replacement !== original else { return false }
                return abs(replacement.currentTime().seconds - stoppedAt) < 0.35
            }
            XCTAssertEqual(mountedPlayer(host)?.rate, 0, "Restoration must never autoplay")
            window.rootViewController = nil
        }
        await model.disconnect()
    }

    func testMediaViewStopsWhenAppBackgrounds() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: DemoRemoteFileService(delayNanoseconds: 0))
        let profile = ConnectionProfile(name: "Playback UI", host: "fixture.invalid", username: "fixture", identityID: UUID())
        let entry = RemoteEntry(name: "Sample video.mp4", path: "/Projects/Sample video.mp4", kind: .file)
        let window = try TestWindow.show(RemoteMediaView(model: model, profile: profile,
            entry: entry, kind: .video, refreshID: 0).environment(\.scenePhase, .active))
        defer { window.close() }
        func players(_ controller: UIViewController) -> [AVPlayerViewController] {
            (controller as? AVPlayerViewController).map { [$0] } ?? controller.children.flatMap(players)
        }
        // A representable may allocate its controller before SwiftUI finishes
        // mounting the view and its lifecycle observers. It can also still hold a player that has
        // been stopped, whose play() leaves a rate of 1 with nothing to pause it later.
        do {
            try await waitUntil {
                players(window.rootViewController!).contains { $0.player?.currentItem != nil && $0.viewIfLoaded?.window === window }
            }
        } catch {
            print("PLAYBACK MOUNT controllers=\(players(window.rootViewController!).count) foreground=\(model.isForeground)")
            await model.disconnect()
            throw error
        }
        let player = try XCTUnwrap(players(window.rootViewController!).lazy.compactMap(\.player).first { $0.currentItem != nil })
        player.play()
        model.isForeground = false
        // See "Playback background rate" in docs/CI_HISTORY.md. A player that keeps playing fails here.
        do {
            try await waitUntil { player.currentItem == nil && player.rate == 0 }
        } catch {
            print("PLAYBACK BACKGROUND foreground=\(model.isForeground) rate=\(player.rate) itemStatus=\(String(describing: player.currentItem?.status.rawValue)) attached=\(players(window.rootViewController!).first?.viewIfLoaded?.window === window) controllers=\(players(window.rootViewController!).count)")
            await model.disconnect()
            throw error
        }
        await model.disconnect()
    }
}

/// A server that sends a video in the order it is asked for, and stops, fails or changes it when told to.
private actor TrickleService: FakeFileService, ArrivingMediaDownloading {
    let bytes: Data
    private(set) var early = 0, whole = 0, sent = 0
    /// Downloads going on now, and the most there have been at once.
    private(set) var running = 0, mostRunning = 0
    private var limit: Int?
    private var failure: Error?, refusal: Error?
    private var replacement: Data?
    private var holdsWhole = false
    private struct Weak { weak var media: ArrivingMedia? }
    private var offered: [Weak] = []
    /// Files still open for a player.
    var open: Int { offered.count { $0.media != nil } }
    init(_ bytes: Data, holdingAfter limit: Int? = nil) { self.bytes = bytes; self.limit = limit }
    /// Sends only what its reader waits for, and no more than `limit` bytes of each download; nil lets it finish.
    func hold(after limit: Int?) { self.limit = limit }
    func fail(_ error: Error?) { failure = error }
    /// Answers new requests with this. A download already going on isn't touched.
    func refuse(_ error: Error?) { refusal = error }
    /// From now on the server has these bytes instead.
    func replace(with bytes: Data) { replacement = bytes }
    /// Keeps whole-file downloads from ending.
    func holdWhole(_ holds: Bool) { holdsWhole = holds }
    /// Closing takes a moment, as it does with a server.
    func disconnect() async { try? await Task.sleep(for: .milliseconds(50)) }
    private func begin() { running += 1; mostRunning = max(mostRunning, running) }
    private func entry(_ path: String) -> RemoteEntry {
        RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file, size: UInt64((replacement ?? bytes).count))
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        if let failure = failure ?? refusal { throw failure }
        return entry(path)
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        if let failure = failure ?? refusal { throw failure }
        whole += 1
        begin(); defer { running -= 1 }
        while holdsWhole, failure == nil { try await Task.sleep(for: .milliseconds(5)) }
        if let failure { throw failure }
        try (replacement ?? bytes).write(to: destination)
        return entry(path)
    }
    func downloadArrivingMedia(profile: ConnectionProfile, path: String, allowedRoot: String, canonicalPaths: Bool, destination: URL, limit: Int,
                               opened: @escaping MediaArrivalHandler, progress: @escaping DownloadProgressHandler) async throws -> AttestedDownload? {
        early += 1; sent = 0
        begin(); defer { running -= 1 }
        let bytes = replacement ?? bytes
        let media = try ArrivingMedia(file: destination, size: bytes.count)
        offered.append(Weak(media: media))
        await opened(media)
        do {
            while true {
                while failure == nil, let held = self.limit, sent >= held || media.readerCount == 0 { try await Task.sleep(for: .milliseconds(1)) }
                if let failure { throw failure }
                try Task.checkCancellation()
                guard let range = media.nextRequest(upTo: 64 * 1024) else { break }
                try media.store(bytes[range], for: range)
                sent += range.count
                await progress(.init(receivedBytes: UInt64(sent), totalBytes: UInt64(bytes.count)))
            }
            media.finish(nil)
        } catch { media.finish(error); throw error }
        return AttestedDownload(entry: entry(path), hostKeys: nil)
    }
}

/// Remembers who connected. It never completes a TLS handshake: trying to is enough to be caught.
private final class ElsewhereServer: Sendable {
    let visits = LockedCount()
    private let listener: NWListener
    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [visits] connection in visits.increment(); connection.cancel() }
        listener.start(queue: .global())
    }
    func address() async throws -> String {
        try await waitUntil { self.listener.port.map { $0.rawValue > 0 } == true }
        return "https://127.0.0.1:\(listener.port!.rawValue)" // iOS lets nothing go to a plain http address.
    }
    func stop() { listener.cancel() }
}

/// Videos shown while the rest of them downloads.
@MainActor final class ArrivingPlaybackTests: XCTestCase {
    private static var made: [Bool: Data] = [:]
    /// Six seconds of noise, about 3 MB, so that a player needs far from all of it to begin.
    private func clip(indexFirst: Bool = false) async throws -> Data {
        if let made = Self.made[indexFirst] { return made }
        let url = temporaryURL(extension: "mp4"), writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = indexFirst
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_000_000, AVVideoMaxKeyFrameIntervalKey: 30]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 360])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<180 {
            try await waitUntil { input.isReadyForMoreMediaData }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            arc4random_buf(CVPixelBufferGetBaseAddress(pixels)!, CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        let data = try Data(contentsOf: url)
        XCTAssertGreaterThan(data.count, 1_500_000)
        Self.made[indexFirst] = data
        return data
    }

    private struct Shown { let model: AppModel, profile: ConnectionProfile, entry: RemoteEntry, window: TestWindow, host: UIHostingController<AnyView>, copies: [String] }
    private func view(_ model: AppModel, _ profile: ConnectionProfile, _ entry: RemoteEntry, refreshID: Int = 0) -> AnyView {
        AnyView(RemoteMediaView(model: model, profile: profile, entry: entry, kind: .video, refreshID: refreshID).environment(\.scenePhase, .active))
    }
    private func show(_ service: TrickleService) async throws -> Shown {
        let model = try AppModel(directory: temporaryURL(), fileService: service)
        let profile = ConnectionProfile(name: "Arriving", host: "fixture.invalid", username: "fixture", identityID: UUID())
        let entry = RemoteEntry(name: "clip.mp4", path: "/Videos/clip.mp4", kind: .file, size: UInt64(service.bytes.count))
        let host = UIHostingController(rootView: view(model, profile, entry))
        let copies = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("RemotePlayback-") }
        return Shown(model: model, profile: profile, entry: entry, window: try TestWindow.show(host), host: host, copies: copies)
    }
    private func controller(_ root: UIViewController) -> AVPlayerViewController? {
        if let found = root as? AVPlayerViewController, found.player?.currentItem != nil { return found }
        return root.children.lazy.compactMap { self.controller($0) }.first
    }
    private func readyPlayer(_ shown: Shown) async throws -> AVPlayer {
        try await waitUntil("no picture") { self.controller(shown.host)?.isReadyForDisplay == true }
        return try XCTUnwrap(controller(shown.host)?.player)
    }

    func testVideoShowsBeforeItHasArrivedWaitsForPlayAndPlaysToItsEnd() async throws {
        for indexFirst in [false, true] {
            let bytes = try await clip(indexFirst: indexFirst), half = bytes.count / 2
            let service = TrickleService(bytes, holdingAfter: half), shown = try await show(service)
            defer { shown.window.close() }
            let player = try await readyPlayer(shown), item = try XCTUnwrap(player.currentItem)
            let sent = await service.sent
            XCTAssertLessThan(sent, bytes.count * 2 / 3, "The picture must not have needed the whole file")
            XCTAssertEqual(player.rate, 0, "Opening a preview must not autoplay")
            XCTAssertEqual((item.asset as? AVURLAsset)?.referenceRestrictions, .forbidAll)
            XCTAssertEqual(item.duration.seconds, 6, accuracy: 0.1)
            try await waitUntil { shown.model.metadata.recents.contains { $0.path == shown.entry.path } }
            XCTAssertEqual(shown.model.connectionStates[shown.profile.id], "Connected")
            await service.hold(after: nil)
            player.play()
            try await waitUntil { player.currentTime().seconds >= 5.9 }
            XCTAssertNil(item.error)
            XCTAssertTrue(controller(shown.host)?.player === player, "The end of the download changes nothing on screen")
            let whole = await service.whole, early = await service.early
            XCTAssertEqual([early, whole], [1, 0])
            await shown.model.disconnect()
        }
    }

    func testLosingTheConnectionOrItsTrustStopsTheVideoAndReturningGoesOnFromThere() async throws {
        let bytes = try await clip()
        for error in [RemoteFileError.connectionEnded as Error, HostTrustError.invalidStore] {
            let service = TrickleService(bytes, holdingAfter: bytes.count * 3 / 4), shown = try await show(service)
            defer { shown.window.close() }
            let player = try await readyPlayer(shown)
            player.play()
            try await waitUntil { player.currentTime().seconds > 1 }
            await service.fail(error)
            try await waitUntil { player.currentItem == nil && player.rate == 0 }
            try await waitUntil { shown.model.connectionStates[shown.profile.id] == "Disconnected" }
            let secure = !(error is HostTrustError)
            XCTAssertEqual(shown.model.mediaSecurityFailure(shown.profile.id) == nil, secure)
            await service.fail(nil)
            await service.hold(after: nil)
            shown.model.isForeground = false
            try await waitUntil { self.controller(shown.host) == nil }
            try await Task.sleep(for: .milliseconds(200)) // The view has to see that it left.
            shown.model.isForeground = true
            let next = try await readyPlayer(shown)
            XCTAssertEqual(next.rate, 0)
            // A failure of trust forgets the video altogether.
            if secure { try await waitUntil { next.currentTime().seconds > 0.9 } }
            else { XCTAssertEqual(next.currentTime().seconds, 0, accuracy: 0.1) }
            await shown.model.disconnect()
        }
    }

    func testBackgroundingPartWayEndsTheDownloadAndReturningGoesOnFromThere() async throws {
        let bytes = try await clip()
        let service = TrickleService(bytes, holdingAfter: bytes.count * 3 / 4), shown = try await show(service)
        defer { shown.window.close() }
        let player = try await readyPlayer(shown)
        player.play()
        try await waitUntil { player.currentTime().seconds > 1 }
        shown.model.isForeground = false
        try await waitUntil { player.currentItem == nil && player.rate == 0 }
        shown.model.isForeground = true
        // Still held after three quarters, so what it shows came from the place it is asked for first.
        let next = try await readyPlayer(shown)
        XCTAssertFalse(next === player)
        try await waitUntil { next.currentTime().seconds > 0.9 }
        XCTAssertEqual(next.rate, 0, "Restoration must never autoplay")
        let early = await service.early
        XCTAssertEqual(early, 2)
        await shown.model.disconnect()
    }

    func testAFailedRefreshKeepsTheVideoAlreadyShown() async throws {
        let bytes = try await clip(), service = TrickleService(bytes), shown = try await show(service)
        defer { shown.window.close() }
        let player = try await readyPlayer(shown)
        // What finished arriving is this view's own copy, so a refresh replaces it only with a whole one.
        try await Task.sleep(for: .milliseconds(200))
        await service.fail(RemoteFileError.operationFailed("Refused"))
        shown.host.rootView = view(shown.model, shown.profile, shown.entry, refreshID: 1)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(controller(shown.host)?.player === player)
        XCTAssertNotNil(player.currentItem)
        await service.fail(nil)
        shown.host.rootView = view(shown.model, shown.profile, shown.entry, refreshID: 2)
        try await waitUntil { self.controller(shown.host)?.player !== player && self.controller(shown.host)?.isReadyForDisplay == true }
        let whole = await service.whole, early = await service.early
        XCTAssertEqual([early, whole], [1, 1])
        await shown.model.disconnect()
    }

    func testAChangedFileIsNotPlayedAndTheNextOpeningWaitsForTheWholeOfIt() async throws {
        let bytes = try await clip()
        let service = TrickleService(bytes, holdingAfter: bytes.count / 2), shown = try await show(service)
        defer { shown.window.close() }
        let player = try await readyPlayer(shown)
        await service.fail(RemoteResourceError.changed)
        try await waitUntil { player.currentItem == nil }
        await service.fail(nil)
        shown.model.isForeground = false
        try await waitUntil { self.controller(shown.host) == nil }
        try await Task.sleep(for: .milliseconds(200)) // The view has to see that it left.
        shown.model.isForeground = true
        _ = try await readyPlayer(shown)
        let whole = await service.whole, early = await service.early
        XCTAssertEqual([early, whole], [1, 1])
        await shown.model.disconnect()
    }

    private func refresh(_ shown: Shown, _ id: Int) { shown.host.rootView = view(shown.model, shown.profile, shown.entry, refreshID: id) }
    /// Another video, a different length from `clip()`: its first three seconds.
    private func otherClip() async throws -> Data {
        let source = temporaryURL(extension: "mp4"), url = temporaryURL(extension: "mp4")
        try await clip().write(to: source)
        let export = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough))
        export.timeRange = CMTimeRange(start: .zero, duration: CMTime(value: 3, timescale: 1))
        try await export.export(to: url, as: .mp4)
        return try Data(contentsOf: url)
    }
    /// A video on screen a second in, with three quarters of it here and no more coming for now.
    private func showPartOfAVideo() async throws -> (service: TrickleService, shown: Shown, player: AVPlayer) {
        let bytes = try await clip()
        let service = TrickleService(bytes, holdingAfter: bytes.count * 3 / 4), shown = try await show(service)
        let player = try await readyPlayer(shown)
        player.play()
        try await waitUntil { player.currentTime().seconds > 1 }
        return (service, shown, player)
    }
    /// The frame a screen is showing.
    private func hasPicture(_ window: TestWindow) -> Bool {
        func layers(_ layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(layers) }
        return layers(window.layer).contains { ($0 as? AVPlayerLayer)?.displayedReadOnlyPixelBuffer() != nil }
    }
    /// SwiftUI describes its views only once something asks as a UI test does.
    private func describeViews() throws {
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
            ?? dlopen((ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] ?? "") + "/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let get = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
        let set = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled")), to: (@convention(c) (Int32) -> Void).self)
        let before = get()
        set(1); addTeardownBlock { set(before) }
    }
    /// What the screen says, and what can be pressed on it.
    private func described(_ shown: Shown) -> [NSObject] {
        func walk(_ object: NSObject, _ depth: Int) -> [NSObject] {
            guard depth < 40 else { return [] }
            var children = (object.accessibilityElements ?? []).compactMap { $0 as? NSObject }
            let count = object.accessibilityElementCount()
            if children.isEmpty, count > 0, count < 500 { children = (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject } }
            if let view = object as? UIView { children += view.subviews }
            return [object] + children.flatMap { walk($0, depth + 1) }
        }
        return walk(shown.window, 0)
    }
    private func says(_ words: String, _ shown: Shown) -> Bool { described(shown).contains { $0.accessibilityLabel?.contains(words) == true } }
    private func press(_ label: String, _ shown: Shown, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(try XCTUnwrap(described(shown).first { $0.accessibilityLabel == label }, "no \(label)", file: file, line: line).accessibilityActivate(),
                      label, file: file, line: line)
    }
    private func assertKept(_ player: AVPlayer, _ shown: Shown, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(controller(shown.host)?.player === player, "\(what): another player, or none", file: file, line: line)
        XCTAssertEqual(player.currentItem?.status, .readyToPlay, what, file: file, line: line)
        XCTAssertTrue(hasPicture(shown.window), "\(what): no picture", file: file, line: line)
        XCTAssertEqual(player.rate, 0, "\(what): paused", file: file, line: line)
        XCTAssertGreaterThan(player.currentTime().seconds, 0.9, "\(what): where it was", file: file, line: line)
    }
    /// Nothing goes on, and nothing is left behind.
    private func assertNothingLeft(_ service: TrickleService, _ shown: Shown, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("a download still runs, or its file is still open", within: .seconds(10), file: file, line: line) {
            await service.running == 0 ? await service.open == 0 : false
        }
        try await waitUntil("a player's copy is left", within: .seconds(10), file: file, line: line) {
            try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
                .filter { $0.hasPrefix("RemotePlayback-") && !shown.copies.contains($0) }.isEmpty
        }
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("RemoteImages-v1")
        let partial = ((try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []).filter { $0.hasSuffix(".partial") }
        XCTAssertEqual(partial, [], file: file, line: line)
    }

    func testRefreshingAnUnfinishedVideoKeepsItUntilTheNewOneIsWhole() async throws {
        let other = try await otherClip()
        try describeViews()
        let (service, shown, player) = try await showPartOfAVideo()
        defer { shown.window.close() }
        try await waitUntil { self.says("Downloading the rest…", shown) }
        await service.replace(with: other)
        await service.holdWhole(true)
        refresh(shown, 1)
        try await waitUntil { await service.whole == 1 }
        try await Task.sleep(for: .milliseconds(700))
        assertKept(player, shown, "While the new copy arrives")
        XCTAssertTrue(says("Updating…", shown))
        let running = await service.running
        XCTAssertEqual(running, 1, "The first download ended when the refresh began")
        await service.holdWhole(false)
        try await waitUntil("the new copy never showed", within: .seconds(10)) {
            self.controller(shown.host)?.player !== player && self.controller(shown.host)?.isReadyForDisplay == true
        }
        let next = try XCTUnwrap(controller(shown.host)?.player)
        XCTAssertEqual(try XCTUnwrap(next.currentItem).duration.seconds, 3, accuracy: 0.2, "The new bytes")
        XCTAssertEqual([next.rate, Float(next.currentTime().seconds)], [0, 0])
        let early = await service.early, whole = await service.whole, most = await service.mostRunning
        XCTAssertEqual([early, whole, most], [1, 1, 1], "The new copy is never played early")
        XCTAssertNil(player.currentItem)
        shown.window.rootViewController = nil
        try await assertNothingLeft(service, shown)
        await shown.model.disconnect()
    }

    func testAFailedRefreshOfAnUnfinishedVideoKeepsItAndSoDoesAFailedRetry() async throws {
        try describeViews()
        let (service, shown, player) = try await showPartOfAVideo()
        defer { shown.window.close() }
        // One is refused at the check, the next part-way through its download, and the last for want of a connection.
        await service.refuse(RemoteFileError.operationFailed("Refused"))
        refresh(shown, 1)
        try await waitUntil(within: .seconds(10)) { self.says("Previously loaded copy · Refused", shown) }
        assertKept(player, shown, "Refused at the check")
        await service.refuse(nil)
        await service.holdWhole(true)
        try press("Retry", shown)
        try await waitUntil(within: .seconds(10)) { await service.whole == 1 }
        await service.fail(RemoteFileError.permissionDenied)
        try await waitUntil(within: .seconds(10)) { self.says("Previously loaded copy · Permission denied", shown) }
        assertKept(player, shown, "Refused part-way")
        await service.fail(RemoteFileError.connectionEnded)
        try press("Retry", shown)
        try await waitUntil(within: .seconds(10)) { self.says("Previously loaded copy · The SSH connection ended", shown) }
        assertKept(player, shown, "With no connection")
        // It plays as far as it got, and then says so instead of waiting for what won't come.
        let ended = "Previously loaded copy · The rest of this video wasn’t downloaded"
        await player.seek(to: CMTime(value: 1, timescale: 1), toleranceBefore: .zero, toleranceAfter: .zero)
        for time in ["first", "second"] {
            try press("Play", shown)
            if time == "first" { try await waitUntil("it doesn't play on", within: .seconds(5)) { player.currentTime().seconds > 1.5 } }
            try await waitUntil("it hangs where its bytes end, the \(time) time", within: .seconds(15)) { self.says(ended, shown) }
            assertKept(player, shown, "Where its bytes end")
            XCTAssertLessThan(player.currentTime().seconds, 5.5)
            try await waitUntil { !self.says("Buffering", shown) }
        }
        await service.fail(nil)
        await service.holdWhole(false)
        try press("Retry", shown)
        try await waitUntil("a later retry must still work", within: .seconds(10)) {
            self.controller(shown.host)?.player !== player && self.controller(shown.host)?.isReadyForDisplay == true
        }
        try await waitUntil { !self.says("Previously loaded copy", shown) }
        let early = await service.early
        XCTAssertEqual(early, 1)
        shown.window.rootViewController = nil
        try await assertNothingLeft(service, shown)
        await shown.model.disconnect()
    }

    /// Its player has asked for bytes that then never come.
    func testRefreshingAVideoThatIsWaitingForBytesKeepsItsPicture() async throws {
        for jumps in [false, true] {
            let (service, shown, player) = try await showPartOfAVideo()
            defer { shown.window.close() }
            if jumps { player.pause(); player.seek(to: CMTime(value: 11, timescale: 2), toleranceBefore: .zero, toleranceAfter: .zero) { _ in } }
            else { try await waitUntil(within: .seconds(10)) { player.timeControlStatus == .waitingToPlayAtSpecifiedRate && player.currentTime().seconds > 2 } }
            try await Task.sleep(for: .milliseconds(300))
            await service.refuse(RemoteFileError.operationFailed("Refused"))
            refresh(shown, 1)
            try await Task.sleep(for: .seconds(3))
            assertKept(player, shown, jumps ? "Jumping" : "Stalled")
            await player.seek(to: CMTime(value: 1, timescale: 1), toleranceBefore: .zero, toleranceAfter: .zero)
            player.play()
            try await waitUntil("what is here must still play", within: .seconds(5)) { player.currentTime().seconds > 1.5 }
            shown.window.rootViewController = nil
            try await assertNothingLeft(service, shown)
            await shown.model.disconnect()
        }
    }

    /// Full screen takes the view away, and the refresh with it. Coming back makes it again.
    func testFullScreenDuringARefreshKeepsAnUnfinishedVideoAndTheRefreshIsMadeOnReturn() async throws {
        try describeViews()
        let (service, shown, player) = try await showPartOfAVideo()
        defer { shown.window.close() }
        await service.holdWhole(true)
        refresh(shown, 1)
        try await waitUntil { await service.whole == 1 }
        try press("Full Screen", shown)
        try await waitUntil(within: .seconds(10)) { (shown.window.rootViewController?.presentedViewController as? AVPlayerViewController)?.isBeingPresented == false }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(player.currentItem)
        await service.holdWhole(false)
        shown.window.rootViewController?.presentedViewController?.dismiss(animated: false)
        try await waitUntil("the refresh is forgotten", within: .seconds(10)) {
            self.controller(shown.host).map { $0.player !== player && $0.isReadyForDisplay } == true
        }
        let early = await service.early
        XCTAssertEqual(early, 1)
        shown.window.rootViewController = nil
        try await assertNothingLeft(service, shown)
        await shown.model.disconnect()
    }

    func testASecurityFailureWhileRefreshingAnUnfinishedVideoReleasesIt() async throws {
        for error in [HostTrustError.invalidStore as Error, RemoteFileError.authenticationFailed, RemoteResourceError.outsideDocument] {
            let (service, shown, player) = try await showPartOfAVideo()
            defer { shown.window.close() }
            await service.refuse(error)
            refresh(shown, 1)
            try await waitUntil("\(error) must release it", within: .seconds(10)) { player.currentItem == nil && self.controller(shown.host) == nil }
            try await assertNothingLeft(service, shown)
            await shown.model.disconnect()
        }
    }

    func testRefreshingTwiceQuicklyKeepsTheVideoAndDownloadsOnce() async throws {
        let (service, shown, player) = try await showPartOfAVideo()
        defer { shown.window.close() }
        await service.holdWhole(true)
        for id in 1...4 {
            refresh(shown, id)
            // From before the first has begun to well into its download.
            try await Task.sleep(for: .milliseconds([0, 1, 20, 200][id - 1]))
            XCTAssertTrue(controller(shown.host)?.player === player, "Refresh \(id)")
        }
        try await waitUntil { await service.running == 1 }
        assertKept(player, shown, "After four refreshes")
        await service.holdWhole(false)
        try await waitUntil(within: .seconds(10)) { self.controller(shown.host)?.player !== player && self.controller(shown.host)?.isReadyForDisplay == true }
        // And once more just as that one has been put on screen.
        let second = try XCTUnwrap(controller(shown.host)?.player)
        refresh(shown, 5); refresh(shown, 6)
        XCTAssertNotNil(second.currentItem)
        try await waitUntil(within: .seconds(10)) { self.controller(shown.host)?.player !== second && self.controller(shown.host)?.isReadyForDisplay == true }
        let early = await service.early, most = await service.mostRunning
        XCTAssertEqual([early, most], [1, 1])
        shown.window.rootViewController = nil
        try await assertNothingLeft(service, shown)
        await shown.model.disconnect()
    }

    func testLeavingBackgroundingOrDisconnectingWhileRefreshingReleasesAnUnfinishedVideo() async throws {
        for way in ["leave", "background", "disconnect"] {
            let (service, shown, player) = try await showPartOfAVideo()
            defer { shown.window.close() }
            await service.holdWhole(true)
            refresh(shown, 1)
            try await waitUntil { await service.whole == 1 }
            assertKept(player, shown, "Before: \(way)")
            switch way {
            case "leave": shown.window.rootViewController = nil
            case "background": shown.model.isForeground = false
            default: await shown.model.disconnectAndGoHome()
            }
            try await waitUntil("\(way) must release it", within: .seconds(10)) { player.currentItem == nil }
            await service.holdWhole(false)
            try await assertNothingLeft(service, shown)
            if way == "background" {
                shown.model.isForeground = true
                let next = try await readyPlayer(shown)
                XCTAssertEqual(next.rate, 0)
                try await waitUntil { next.currentTime().seconds > 0.9 }
            }
            await shown.model.disconnect()
        }
    }

    /// The first download ends at about the time the refresh begins, on either side of it.
    func testRefreshingAsTheFirstDownloadEndsLosesNothing() async throws {
        for delay in [-1, -1, -1, 0, 0, 1, 2, 5, 20, 100] {
            let (service, shown, player) = try await showPartOfAVideo()
            defer { shown.window.close() }
            await service.holdWhole(true)
            if delay < 0 { refresh(shown, 1) }
            await service.hold(after: nil)
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            if delay >= 0 { refresh(shown, 1) }
            try await waitUntil("no refresh after \(delay) ms", within: .seconds(10)) { await service.whole == 1 }
            assertKept(player, shown, "Refreshed after \(delay) ms")
            await service.fail(RemoteFileError.operationFailed("Refused"))
            try await Task.sleep(for: .milliseconds(300))
            assertKept(player, shown, "Refused, \(delay) ms")
            let early = await service.early, most = await service.mostRunning
            XCTAssertEqual([early, most], [1, 1])
            shown.window.rootViewController = nil
            try await assertNothingLeft(service, shown)
            await shown.model.disconnect()
        }
    }

    /// A feed for the controller alone.
    private func arriving(_ bytes: Data, holdingAfter limit: Int? = nil) async throws -> (media: ArrivingMedia, service: TrickleService, load: Task<Void, Never>) {
        let service = TrickleService(bytes, holdingAfter: limit), destination = temporaryURL(), opened = LockedList<ArrivingMedia>()
        XCTAssertTrue(FileManager.default.createFile(atPath: destination.path, contents: nil))
        let profile = ConnectionProfile(name: "Feed", host: "fixture.invalid", username: "fixture", identityID: UUID())
        let load = Task {
            _ = try? await service.downloadArrivingMedia(profile: profile, path: "/clip.mp4", allowedRoot: "/", canonicalPaths: false, destination: destination,
                                                         limit: .max - 1, opened: { opened.add($0) }, progress: { _ in })
        }
        addTeardownBlock { load.cancel(); await load.value }
        try await waitUntil { !opened.values.isEmpty }
        return (opened.values[0], service, load)
    }

    func testWaitingForBytesShowsAsBufferingAndEndsWhenTheyArrive() async throws {
        let bytes = try await clip(indexFirst: true)
        let feed = try await arriving(bytes, holdingAfter: bytes.count / 4)
        let playback = RemotePlaybackController()
        defer { playback.stop() }
        try await playback.prepare(feed.media, filename: "clip.mp4")
        let player = try XCTUnwrap(playback.player)
        // On screen, as in the app: a player that shows its picture nowhere has nothing to wait for.
        let window = try TestWindow.show(VideoStage(playback: playback, player: player))
        defer { window.close() }
        try await waitUntil { self.controller(window.rootViewController!)?.isReadyForDisplay == true }
        XCTAssertFalse(playback.isBuffering)
        XCTAssertTrue(playback.isArriving)
        playback.togglePlayback()
        // A quarter of the clip is about a second, whether the player starts on it or waits for more.
        try await Task.sleep(for: .seconds(3))
        XCTAssertTrue(playback.isBuffering)
        XCTAssertLessThan(playback.elapsed, 2)
        XCTAssertTrue(playback.isPlaying, "It goes on by itself, so the button still offers to pause it")
        playback.togglePlayback()
        try await waitUntil { !playback.isPlaying && !playback.isBuffering }
        playback.seek(to: 5)
        XCTAssertTrue(playback.isBuffering, "A jump to what isn't here yet is a wait too")
        await feed.service.hold(after: nil)
        try await waitUntil { !playback.isBuffering && !playback.isArriving }
        XCTAssertEqual(player.currentTime().seconds, 5, accuracy: 0.05)
        XCTAssertNil(playback.failure)
    }

    func testAVideoCutShortStopsWhereItsBytesEndAndCanGoBack() async throws {
        let bytes = try await clip()
        let feed = try await arriving(bytes, holdingAfter: bytes.count * 3 / 4)
        let playback = RemotePlaybackController()
        defer { playback.stop() }
        try await playback.prepare(feed.media, filename: "clip.mp4")
        let player = try XCTUnwrap(playback.player)
        let window = try TestWindow.show(VideoStage(playback: playback, player: player))
        defer { window.close() }
        playback.togglePlayback()
        try await waitUntil { playback.elapsed > 1 }
        playback.cutShort()
        feed.load.cancel()
        XCTAssertEqual([playback.isCutShort, playback.isArriving, playback.isPlaying, playback.ranOut], [true, false, false, false])
        for jumps in [true, false] {
            if jumps { playback.seek(to: 5.4) } else { playback.togglePlayback() }
            try await waitUntil("it waits for what won't come", within: .seconds(15)) { playback.ranOut }
            try await waitUntil { !playback.isPlaying && !playback.isBuffering }
            XCTAssertTrue(playback.player === player && self.hasPicture(window))
            XCTAssertNil(playback.failure)
            playback.seek(to: 1)
            XCTAssertFalse(playback.ranOut)
            try await waitUntil("what is here can't be reached", within: .seconds(5)) { !playback.seeking }
            XCTAssertEqual(player.currentTime().seconds, 1, accuracy: 0.05)
        }
        try await Task.sleep(for: .seconds(3))
        XCTAssertFalse(playback.ranOut, "It isn't waiting for anything")
    }

    func testWhatIsNotAMovieIsLeftToTheWholeFileAndItsOwnMessage() async throws {
        let demo = DemoRemoteFileService(delayNanoseconds: 0), source = temporaryURL(extension: "resource")
        let profile = ConnectionProfile(name: "Feed", host: "fixture.invalid", username: "fixture", identityID: UUID())
        _ = try await demo.downloadFile(profile: profile, path: "/Projects/Sample video.mp4", allowedRoot: "/Projects", destination: source, limit: 128 << 20)
        var damaged = try Data(contentsOf: source).prefix(200_000)
        damaged.replaceSubrange(40..., with: Data(repeating: 7, count: damaged.count - 40))
        for bytes in [Data(damaged), Data("#EXTM3U\n#EXTINF:4,\nhttp://fixture.invalid/a.ts\n#EXT-X-ENDLIST\n".utf8), Data("tiny".utf8)] {
            let feed = try await arriving(bytes), playback = RemotePlaybackController()
            XCTAssertEqual(RemotePlaybackController.isMovie(bytes), bytes == Data(damaged), "Only what starts as a movie may reach the player")
            do { try await playback.prepare(feed.media, filename: "clip.mp4"); XCTFail("Not a movie") }
            catch { XCTAssertEqual(error.localizedDescription, PlaybackError.unplayable.localizedDescription) }
            XCTAssertNil(playback.player)
        }
        // Through the view, the finished file is then judged as before.
        let service = TrickleService(Data(damaged)), shown = try await show(service)
        defer { shown.window.close() }
        try await waitUntil { await service.sent == damaged.count }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(controller(shown.host))
        XCTAssertTrue(shown.model.metadata.recents.isEmpty)
        for name in ["clip.mp3", "clip.wav", "clip.m4a", "clip.avi", "clip"] { XCTAssertFalse(RemotePlaybackController.playsWhileArriving(name)) }
        await shown.model.disconnect()
    }

    private func box(_ type: String, _ body: Data) -> Data {
        var size = UInt32(body.count + 8).bigEndian
        return Data(bytes: &size, count: 4) + Data(type.utf8) + body
    }
    /// A QuickTime reference movie: a movie file that holds nothing but the address of another.
    private func referenceMovie(to address: String) -> Data {
        var length = UInt32(address.utf8.count + 1).bigEndian
        let reference = Data(count: 4) + Data("url ".utf8) + Data(bytes: &length, count: 4) + Data(address.utf8) + Data([0])
        return box("ftyp", Data("qt  ".utf8) + Data(count: 4) + Data("qt  ".utf8))
            + box("moov", box("rmra", box("rmda", box("rdrf", reference))))
    }
    func testAMovieOrPlaylistThatPointsElsewhereMakesNoOtherRequest() async throws {
        let elsewhere = try ElsewhereServer()
        defer { elsewhere.stop() }
        let address = try await elsewhere.address(), movie = referenceMovie(to: address + "/media.mov")
        let playlist = Data("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n\(address)/segment.ts\n#EXT-X-ENDLIST\n".utf8)
        let playback = RemotePlaybackController()
        defer { playback.stop() }
        for bytes in [movie, playlist] {
            for name in ["clip.mov", "clip.mp4", "clip.m4v"] {
                let feed = try await arriving(bytes)
                do { try await playback.prepare(feed.media, filename: name); XCTFail("There is nothing here to play") }
                catch { XCTAssertTrue(error is PlaybackError, "Received \(error)") }
                await feed.load.value
            }
        }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(elsewhere.visits.value, 0)
        // Without the restriction this movie does go there, so the silence above means something.
        let file = temporaryURL(extension: "mov")
        try movie.write(to: file)
        let open = AVPlayer(playerItem: AVPlayerItem(asset: AVURLAsset(url: file, options: [AVURLAssetReferenceRestrictionsKey: 0])))
        open.play()
        try await waitUntil { elsewhere.visits.value > 0 }
        open.replaceCurrentItem(with: nil)
    }

    private struct FullScreenFixture: View {
        let player: AVPlayer
        @Bindable var state: NativeVideoState
        let loads: OutlivingLoad
        let load: @MainActor () async -> Void
        var body: some View {
            Color.clear
                .task(id: 1) { await loads.follow("video", keeping: { state.presented }, load: load) }
                .background { NativeVideoPlayerPresentation(player: player, isPresented: $state.presented).frame(width: 0, height: 0) }
        }
    }
    func testFullScreenKeepsTheDownloadAndLeavingEndsIt() async throws {
        let source = temporaryURL(extension: "mp4")
        try await clip().write(to: source)
        let state = NativeVideoState(), started = LockedCount(), cancelled = LockedCount(), loads = OutlivingLoad()
        let window = try TestWindow.show(FullScreenFixture(player: AVPlayer(url: source), state: state, loads: loads) {
            started.increment()
            do { try await Task.sleep(for: .seconds(600)) } catch { cancelled.increment() }
        })
        defer { window.close() }
        try await waitUntil { started.value == 1 }
        state.presented = true
        try await waitUntil { window.rootViewController?.presentedViewController is AVPlayerViewController }
        try await waitUntil { window.rootViewController?.presentedViewController?.isBeingPresented == false }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(cancelled.value, 0)
        window.rootViewController?.presentedViewController?.dismiss(animated: false)
        try await waitUntil { !state.presented }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual([started.value, cancelled.value], [1, 0], "The view takes the same load up again")
        window.rootViewController = nil
        try await waitUntil { cancelled.value == 1 }
    }
}
#endif
