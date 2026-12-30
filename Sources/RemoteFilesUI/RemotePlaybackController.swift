#if os(iOS)
import AVKit
import Observation
import UniformTypeIdentifiers
import RemoteFilesCore

/// A player owns a stable local file: cache eviction/refresh must not unlink bytes it still needs. One that
/// starts before its file has arrived owns the download's open file instead.
@MainActor @Observable
final class RemotePlaybackController {
    private(set) var player: AVPlayer?
    private(set) var failure: String?
    private(set) var isPlaying = false
    private(set) var elapsed: Double = 0
    private(set) var duration: Double = 0
    /// Width over height as shown, after any rotation the file asks for; nil without a video track.
    private(set) var videoAspectRatio: CGFloat?
    /// The player was asked to play or seek and is waiting for bytes.
    private(set) var isBuffering = false
    /// The rest of this player's file will never come. It plays as far as it had arrived.
    private(set) var isCutShort = false
    /// Playing or seeking went past what a video that was cut short has.
    private(set) var ranOut = false
    @ObservationIgnored private var file: PlaybackFile?
    @ObservationIgnored private var arriving: ArrivingMediaLoader?
    /// The player's file is still on its way, so playing on depends on the connection.
    var isArriving: Bool { !isCutShort && arriving?.media.isComplete == false }
    @ObservationIgnored private var runningOut: Task<Void, Never>?
    @ObservationIgnored private var observation: NSKeyValueObservation?
    @ObservationIgnored private var playbackObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var seekGeneration = 0
    @ObservationIgnored private(set) var seeking = false { didSet { updateBuffering() } }
    @ObservationIgnored private var pendingReadySeek: Double?
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    @ObservationIgnored private var pausedForInactivityWhilePlaying = false
    @ObservationIgnored private var requestID = UUID()
    @ObservationIgnored private var playbackID = UUID()

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        player?.pause()
    }

    func prepare(_ source: URL, filename: String,
                 loadPlayable: (AVURLAsset) async throws -> Bool = { try await $0.load(.isPlayable) }) async throws {
        let token = UUID(); requestID = token
        // Linking/copying up to 128 MiB must not block scrolling or navigation.
        let local: PlaybackFile
        do {
            local = try await Task.detached(priority: .userInitiated) {
                try PlaybackFile(source: source, filename: filename)
            }.value
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        guard token == requestID else { throw CancellationError() }
        try await prepare(Self.asset(at: local.url), token: token, loadPlayable: loadPlayable) { $0.file = local }
    }

    /// Prepares a file that is still downloading. The bytes come from that download and nowhere else: the
    /// player's own address means nothing outside this app, and references to other media stay forbidden.
    func prepare(_ media: ArrivingMedia, filename: String) async throws {
        let token = UUID(); requestID = token
        // A playlist or anything else under a video's name could send the player elsewhere for its media.
        guard Self.playsWhileArriving(filename), Self.isMovie(try await media.read(at: 0, upTo: 8)) else { throw PlaybackError.unplayable }
        guard token == requestID else { throw CancellationError() }
        let loader = ArrivingMediaLoader(media: media, filename: filename)
        do {
            let asset = Self.asset(at: loader.url)
            asset.resourceLoader.setDelegate(loader, queue: loader.queue)
            try await prepare(asset, token: token, loadPlayable: { try await $0.load(.isPlayable) }) { $0.arriving = loader }
        } catch { loader.stop(); throw error }
    }

    /// The containers that have been shown to play in this way. The rest download first.
    static func playsWhileArriving(_ filename: String) -> Bool {
        ["mp4", "m4v", "mov", "3gp", "3g2"].contains((filename as NSString).pathExtension.lowercased())
    }

    /// The first box of an MP4 or QuickTime file: its length, then one of these.
    static func isMovie(_ start: Data) -> Bool {
        ["ftyp", "moov", "mdat", "wide", "free", "skip"].contains(String(decoding: start.dropFirst(4).prefix(4), as: UTF8.self))
    }

    private static func asset(at url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    /// `own` keeps what the asset reads from for as long as its player lasts.
    private func prepare(_ asset: AVURLAsset, token: UUID, loadPlayable: (AVURLAsset) async throws -> Bool,
                         own: (RemotePlaybackController) -> Void) async throws {
        do {
            let playable = try await withTaskCancellationHandler {
                try await loadPlayable(asset)
            } onCancel: { asset.cancelLoading() }
            guard playable else { throw PlaybackError.unplayable }
        } catch is CancellationError { throw CancellationError() }
        catch { try Task.checkCancellation(); throw PlaybackError.unplayable }
        try Task.checkCancellation()
        guard token == requestID else { throw CancellationError() }

        let seconds: Double
        do { seconds = try await asset.load(.duration).seconds }
        catch { try Task.checkCancellation(); throw PlaybackError.unplayable }
        try Task.checkCancellation()
        guard token == requestID else { throw CancellationError() }

        // Only the layout depends on this, so a file that won't say still plays.
        let aspectRatio = await Self.displayAspectRatio(of: asset)
        try Task.checkCancellation()
        guard token == requestID else { throw CancellationError() }

        stop(deactivateAudioSession: false)
        requestID = token
        playbackID = token
        own(self)
        let item = AVPlayerItem(asset: asset)
        player = AVPlayer(playerItem: item) // The user starts playback with the native controls.
        duration = seconds.isFinite && seconds > 0 ? seconds : 0
        videoAspectRatio = aspectRatio
        playbackObservation = player?.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackID == token else { return }
                self.isPlaying = self.player?.timeControlStatus != .paused
                self.updateBuffering()
            }
        }
        timeObserver = player?.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.playbackID == token, !self.seeking, self.pendingReadySeek == nil, time.seconds.isFinite else { return }
                self.elapsed = max(0, time.seconds)
            }
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            Task { @MainActor [weak self] in
                guard let self, self.playbackID == token else { return }
                if status == .failed { self.playbackFailed(token: token) }
                else if status == .readyToPlay, let target = self.pendingReadySeek {
                    self.pendingReadySeek = nil
                    self.seek(to: target)
                }
            }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.playbackFailed(token: token) }
            })
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: session, queue: .main) { [weak self] note in
            guard let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext else { return }
            MainActor.assumeIsolated {
                guard self?.playbackID == token else { return }
                self?.handleAudioSessionDeactivation(source: context.source)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.resumptionRecommendationNotification, object: session, queue: .main) { [weak self] note in
            guard let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext else { return }
            MainActor.assumeIsolated {
                guard self?.playbackID == token else { return }
                self?.handleAudioResumption(recommendation: context.recommendation)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            MainActor.assumeIsolated {
                guard self?.playbackID == token else { return }
                self?.handleRouteChange(reason: reason)
            }
        })
    }

    private static func displayAspectRatio(of asset: AVURLAsset) async -> CGFloat? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
        let shown = size.applying(transform)
        let width = abs(shown.width), height = abs(shown.height)
        return width > 0 && height > 0 ? width / height : nil
    }

    /// A local file has nothing to wait for, whatever AVFoundation says while it starts one.
    private func updateBuffering() {
        let waiting = arriving != nil && (seeking || player?.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        if waiting != isBuffering { isBuffering = waiting }
        guard waiting, isCutShort else { runningOut?.cancel(); runningOut = nil; return }
        guard runningOut == nil else { return }
        // What it has is on this device, and takes a moment to start. The rest would be waited for without end.
        runningOut = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(2))) != nil, let self else { return }
            self.pause()
            self.player?.currentItem?.cancelPendingSeeks()
            self.ranOut = true
        }
    }

    /// Keeps an arriving video, paused, once its download has been given up for another copy's.
    func cutShort() {
        guard isArriving else { return }
        pause()
        if pendingReadySeek != nil { pendingReadySeek = nil; elapsed = 0 }
        player?.currentItem?.cancelPendingSeeks()
        isCutShort = true
    }

    var resumeTime: Double? {
        guard player != nil, elapsed > 0, duration <= 0 || elapsed < duration - 0.5 else { return nil }
        return elapsed
    }

    func pause() {
        wasPlayingBeforeInterruption = false
        pausedForInactivityWhilePlaying = false
        ranOut = false
        player?.pause()
        isPlaying = false
    }

    /// Scene inactivity (Control Centre, Siri, an incoming call) pauses playback without cancelling
    /// a pending system interruption resume; a plain Control Centre dismissal never auto-resumes.
    func pauseForInactivity() {
        if player?.timeControlStatus != .paused { pausedForInactivityWhilePlaying = true }
        player?.pause()
        isPlaying = false
    }

    func noteSceneActive() {
        pausedForInactivityWhilePlaying = false
    }

    func handleAudioSessionDeactivation(source: AVAudioSession.DeactivationSource) {
        guard source == .system else { return }
        let activelyPlaying = (player?.timeControlStatus != .paused) || pausedForInactivityWhilePlaying
        wasPlayingBeforeInterruption = wasPlayingBeforeInterruption || activelyPlaying
        pausedForInactivityWhilePlaying = false
        player?.pause()
        isPlaying = false
    }

    func handleAudioResumption(recommendation: AVAudioSession.ResumptionRecommendation) {
        defer { wasPlayingBeforeInterruption = false; pausedForInactivityWhilePlaying = false }
        guard wasPlayingBeforeInterruption, recommendation == .shouldResume, let player else { return }
        AVAudioSession.sharedInstance().activate(options: []) { _, _ in }
        player.play()
    }

    func handleRouteChange(reason: AVAudioSession.RouteChangeReason) {
        if reason == .oldDeviceUnavailable { pause() }
    }

    func togglePlayback() {
        wasPlayingBeforeInterruption = false
        pausedForInactivityWhilePlaying = false
        ranOut = false
        guard let player else { return }
        if player.timeControlStatus != .paused {
            player.pause()
            isPlaying = false
        } else {
            AVAudioSession.sharedInstance().activate(options: []) { _, _ in }
            if pendingReadySeek == nil {
                let current = seeking ? elapsed : player.currentTime().seconds
                if duration > 0 && current >= duration - 0.05 { seek(to: 0) }
            }
            player.play()
        }
    }

    /// Applies an initial restored timestamp once the item is ready to seek, avoiding a rejected
    /// seek before `readyToPlay`.
    func seekWhenReady(to seconds: Double) {
        seek(to: seconds)
    }

    func seek(to seconds: Double) {
        guard let player, seconds.isFinite else { return }
        let target = max(0, min(seconds, duration))
        if player.currentItem?.status != .readyToPlay {
            pendingReadySeek = target
            elapsed = target
            return
        }
        pendingReadySeek = nil
        seekGeneration += 1
        ranOut = false
        runningOut?.cancel(); runningOut = nil
        let generation = seekGeneration
        seeking = true
        elapsed = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekGeneration == generation else { return }
                self.seeking = false
                if !finished, let current = self.player?.currentTime().seconds, current.isFinite {
                    self.elapsed = max(0, current)
                }
            }
        }
    }

    func stop(deactivateAudioSession: Bool = true) {
        let hadPlayer = player != nil
        requestID = UUID()
        playbackID = UUID()
        observation = nil
        playbackObservation = nil
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        pendingReadySeek = nil
        wasPlayingBeforeInterruption = false
        pausedForInactivityWhilePlaying = false
        seekGeneration += 1
        seeking = false
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        file = nil
        arriving?.stop(); arriving = nil
        runningOut?.cancel(); runningOut = nil
        isBuffering = false; isCutShort = false; ranOut = false
        failure = nil
        isPlaying = false; elapsed = 0; duration = 0; videoAspectRatio = nil
        if deactivateAudioSession && hadPlayer {
            AVAudioSession.sharedInstance().deactivate(options: .notifyOthersOnDeactivation) { _, _ in }
        }
    }

    private func playbackFailed(token: UUID) {
        guard playbackID == token else { return }
        // The download failed, not the file. Whoever is loading it stops the player and says why.
        if arriving?.media.hasFailed == true { return }
        stop()
        failure = PlaybackError.unplayable.localizedDescription
    }
}

enum PlaybackError: LocalizedError {
    case unplayable, cutShort
    var errorDescription: String? {
        switch self {
        case .unplayable: return "This file can’t be played on this device. Its codec may be unsupported, or the file may be damaged. You can save the original to Files to open it in another app."
        case .cutShort: return "The rest of this video wasn’t downloaded, because you refreshed first. Try again to get all of it."
        }
    }
}

extension RemotePlaybackController {
    /// Removes the playback files of a previous process. One is removed when its player goes, so
    /// any left were left by a crash, and may be a second copy of up to 128 MiB. This process's
    /// own are told apart by their prefix and left alone.
    static func removeLeftovers(in directory: URL = FileManager.default.temporaryDirectory) {
        let fm = FileManager.default
        for child in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where isLeftover(child.lastPathComponent) {
            try? fm.removeItem(at: child)
        }
    }
    static func isLeftover(_ name: String) -> Bool {
        name.hasPrefix(PlaybackFile.prefix) && !name.hasPrefix(PlaybackFile.processPrefix)
    }
}

/// Answers AVFoundation from a file still being downloaded, as its bytes arrive.
private final class ArrivingMediaLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let media: ArrivingMedia
    let url: URL
    let queue = DispatchQueue(label: "Arriving media")
    private let contentType: String
    /// Used on `queue` alone, where AVFoundation makes and withdraws its requests.
    private var answers: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var stopped = false
    private struct Request: @unchecked Sendable { let value: AVAssetResourceLoadingRequest }

    init(media: ArrivingMedia, filename: String) {
        self.media = media
        let suffix = (filename as NSString).pathExtension.lowercased()
        // The file's own name and address stay out of it: AVFoundation may write this in its logs.
        url = URL(string: "remotefiles-arriving://\(UUID().uuidString)/media.\(suffix)")!
        contentType = (UTType(filenameExtension: suffix) ?? .mpeg4Movie).identifier
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource loading: AVAssetResourceLoadingRequest) -> Bool {
        guard !stopped, loading.request.url == url else { return false }
        if let information = loading.contentInformationRequest {
            information.contentType = contentType
            information.contentLength = Int64(media.size)
            information.isByteRangeAccessSupported = true
            // Not `isEntireLengthAvailableOnDemand`: with that the player's clock runs on through bytes that aren't here.
        }
        guard let wanted = loading.dataRequest else { loading.finishLoading(); return true }
        let request = Request(value: loading), media = media, queue = queue
        let start = Int(wanted.requestedOffset)
        // It asks again when it wants more, and otherwise would hold much more of the clip in memory than it needs.
        let end = min(media.size, start + (wanted.requestsAllDataToEndOfResource ? 1024 * 1024 : wanted.requestedLength))
        answers[ObjectIdentifier(loading)] = Task { [weak self] in
            var failure: Error?, offset = start
            do {
                while offset < end {
                    let bytes = try await media.read(at: offset, upTo: min(256 * 1024, end - offset))
                    // A withdrawn request can't be answered, and its withdrawal arrives on this queue.
                    offset = await withCheckedContinuation { next in
                        queue.async {
                            guard !request.value.isCancelled, !request.value.isFinished else { next.resume(returning: end); return }
                            request.value.dataRequest?.respond(with: bytes)
                            next.resume(returning: offset + bytes.count)
                        }
                    }
                    try Task.checkCancellation()
                }
            } catch { failure = error }
            queue.async { [failure] in
                self?.answers[ObjectIdentifier(request.value)] = nil
                guard !request.value.isCancelled, !request.value.isFinished else { return }
                if let failure { request.value.finishLoading(with: failure) } else { request.value.finishLoading() }
            }
        }
        return true
    }
    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loading: AVAssetResourceLoadingRequest) {
        answers.removeValue(forKey: ObjectIdentifier(loading))?.cancel()
    }
    func stop() {
        queue.async { [self] in
            stopped = true
            for answer in answers.values { answer.cancel() }
        }
    }
}

/// A hard link retains the downloaded inode without another large allocation. A copy is the
/// fallback across volumes. The resolver always replaces cache files rather than editing them.
private final class PlaybackFile: @unchecked Sendable {
    static let prefix = "RemotePlayback-"
    static let processPrefix = prefix + UUID().uuidString + "-"
    let directory: URL
    let url: URL
    init(source: URL, filename: String) throws {
        guard source.isFileURL else { throw PlaybackError.unplayable }
        let fm = FileManager.default
        directory = fm.temporaryDirectory.appendingPathComponent(Self.processPrefix + UUID().uuidString, isDirectory: true)
        let suffix = (filename as NSString).pathExtension.lowercased()
        url = directory.appendingPathComponent("media").appendingPathExtension(suffix)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            do { try fm.linkItem(at: source, to: url) }
            catch { try fm.copyItem(at: source, to: url) }
            try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            var folder = directory; try folder.setResourceValues(values)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}
#endif
