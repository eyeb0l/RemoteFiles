import Foundation

/// One attempt's confirmed bytes. Keep this beside the running task, never in its saved manifest.
/// Supply monotonic instants to replay a trace, including the time since the last callback.
public struct TransferTelemetry: Sendable {
    public struct Snapshot: Equatable, Sendable {
        public let bytesPerSecond: Double?
        public let remainingBytes: UInt64?
        public let secondsRemaining: Double?

        public func labels(locale: Locale = .current) -> [String] {
            var result: [String] = []
            if let bytesPerSecond {
                result.append(DownloadProgress.formatBytes(max(1, bytesPerSecond), locale: locale) + "/s")
            }
            if let remainingBytes, remainingBytes > 0 {
                result.append(DownloadProgress.formatBytes(Double(remainingBytes), locale: locale) + " left")
            }
            if let secondsRemaining {
                let duration = Duration.seconds(secondsRemaining.rounded(.up))
                let style = Duration.UnitsFormatStyle(allowedUnits: [.days, .hours, .minutes, .seconds],
                                                      width: .abbreviated, maximumUnitCount: 1)
                result.append("About " + duration.formatted(style.locale(locale)))
            }
            return result
        }
    }

    public private(set) var progress: DownloadProgress
    private var start: ContinuousClock.Instant
    private var lastAdvance: ContinuousClock.Instant
    private var sampleTime: ContinuousClock.Instant
    private var sampleBytes: UInt64
    private var samples = 0
    private var rate: Double?
    private static let stall: Duration = .seconds(3)

    public init(_ progress: DownloadProgress, at now: ContinuousClock.Instant = .now) {
        self.progress = progress
        start = now
        lastAdvance = now
        sampleTime = now
        sampleBytes = progress.receivedBytes
    }

    public mutating func record(_ next: DownloadProgress, at now: ContinuousClock.Instant = .now) {
        guard now >= lastAdvance else { return }
        // A restart, or the first burst after a stall, establishes a fresh baseline.
        if next.receivedBytes < progress.receivedBytes || progress.isComplete
            || (next.receivedBytes > progress.receivedBytes && now - lastAdvance >= Self.stall) {
            self = Self(next, at: now)
            return
        }
        let advanced = next.receivedBytes > progress.receivedBytes
        progress = next
        guard advanced else { return }
        lastAdvance = now

        // Batch short bursts, then weight the moving average by elapsed time, not callback count.
        let elapsed = now - sampleTime
        guard elapsed >= .milliseconds(500) else { return }
        let seconds = elapsed / .seconds(1)
        let measured = Double(next.receivedBytes - sampleBytes) / seconds
        if let previous = rate {
            rate = previous + (measured - previous) * (1 - exp(-seconds / 2))
        } else {
            rate = measured
        }
        sampleTime = now
        sampleBytes = next.receivedBytes
        samples += 1
    }

    public func snapshot(at now: ContinuousClock.Instant = .now, isActive: Bool = true) -> Snapshot {
        let remaining = progress.remainingBytes
        guard isActive, !progress.isComplete, remaining != 0, now >= lastAdvance,
              now - lastAdvance < Self.stall, let rate, rate > 0 else {
            return Snapshot(bytesPerSecond: nil, remainingBytes: remaining, secondsRemaining: nil)
        }
        let stable = samples >= 3 && lastAdvance - start >= .seconds(2)
        let eta = stable ? remaining.map { Double($0) / rate } : nil
        return Snapshot(bytesPerSecond: rate, remainingBytes: remaining, secondsRemaining: eta)
    }
}
