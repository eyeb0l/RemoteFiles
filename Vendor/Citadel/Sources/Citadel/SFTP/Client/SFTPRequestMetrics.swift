#if REMOTEFILES_SFTP_BENCHMARK
import Dispatch
import NIOConcurrencyHelpers

/// RemoteFiles benchmark only. One capture spans all SFTP clients in the process.
/// Counts numbered requests submitted to the channel, including unsuccessful attempts.
/// Times run from submission through write and response completion, including backpressure.
public enum SFTPRequestMetrics {
    private static let bounds: [UInt64] = [
        50, 100, 250, 500, 1_000, 2_000, 5_000, 10_000, 20_000, 40_000, 50_000, 75_000,
        100_000, 125_000, 150_000, 175_000, 200_000, 250_000, 300_000, 350_000, 500_000,
        750_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000
    ]

    public struct Operation: Codable, Sendable {
        public fileprivate(set) var count = 0
        public fileprivate(set) var outstanding = 0
        public fileprivate(set) var maximumOutstanding = 0
        /// Failed writes, disconnected requests and error statuses. An EOF is a separate reply.
        public fileprivate(set) var failed = 0
        public fileprivate(set) var eof = 0
        public fileprivate(set) var totalLatencyUS: UInt64 = 0
        public fileprivate(set) var maximumLatencyUS: UInt64 = 0
        /// Non-cumulative counts of completed requests, including failures. Last bin is overflow.
        public fileprivate(set) var latencyHistogram = Array(repeating: 0, count: bounds.count + 1)

        fileprivate mutating func begin() {
            count += 1
            outstanding += 1
            maximumOutstanding = max(maximumOutstanding, outstanding)
        }

        fileprivate mutating func finish(_ result: Result<SFTPResponse, Error>, elapsedUS: UInt64, isClose: Bool) {
            outstanding -= 1
            switch result {
            case .failure: failed += 1
            case .success(.status(let status)) where status.errorCode == .eof: eof += 1
            // The raw reply future precedes deferred directory CLOSE validation.
            // Count malformed replies as failures even when the raw future succeeded.
            case .success(let response) where isClose:
                do { try SFTPClient.requireOK(response) } catch { failed += 1 }
            default: break
            }
            totalLatencyUS += elapsedUS
            maximumLatencyUS = max(maximumLatencyUS, elapsedUS)
            latencyHistogram[bounds.firstIndex { elapsedUS <= $0 } ?? bounds.count] += 1
        }
    }

    public struct Snapshot: Codable, Sendable {
        public fileprivate(set) var total = 0
        public fileprivate(set) var outstanding = 0
        public fileprivate(set) var maximumOutstanding = 0
        public fileprivate(set) var latencyBucketUpperBoundsUS = bounds
        public fileprivate(set) var operations: [String: Operation] = [:]
    }

    private struct Capture: Sendable {
        var generation: UInt64 = 0
        var active = false
        var sample = Snapshot()
    }

    private static let capture = NIOLockedValueBox(Capture())

    /// Starts a fresh sample. Late replies from previous samples never enter this one.
    public static func start() {
        capture.withLockedValue {
            $0.generation &+= 1
            $0.sample = Snapshot()
            $0.active = true
        }
    }

    public static func snapshot() -> Snapshot {
        capture.withLockedValue { $0.sample }
    }

    /// Does not wait for outstanding work. The benchmark controls its own drain boundary.
    public static func stop() -> Snapshot {
        capture.withLockedValue {
            $0.active = false
            return $0.sample
        }
    }

    struct Observation: Sendable {
        fileprivate let generation: UInt64
        fileprivate let operation: String
        fileprivate let startedNS: UInt64
    }

    static func begin(_ request: SFTPRequest) -> Observation? {
        capture.withLockedValue { state in
            guard state.active else { return nil }
            let name = request.metricName
            state.sample.total += 1
            state.sample.outstanding += 1
            state.sample.maximumOutstanding = max(state.sample.maximumOutstanding, state.sample.outstanding)
            state.sample.operations[name, default: Operation()].begin()
            return Observation(generation: state.generation, operation: name, startedNS: DispatchTime.now().uptimeNanoseconds)
        }
    }

    static func finish(_ observation: Observation, _ result: Result<SFTPResponse, Error>) {
        let elapsedUS = (DispatchTime.now().uptimeNanoseconds - observation.startedNS) / 1_000
        capture.withLockedValue { state in
            guard state.active, state.generation == observation.generation else { return }
            state.sample.outstanding -= 1
            state.sample.operations[observation.operation]?.finish(result, elapsedUS: elapsedUS,
                                                                  isClose: observation.operation == "CLOSE")
        }
    }
}

private extension SFTPRequest {
    var metricName: String {
        switch self {
        case .openFile: return "OPEN"
        case .closeFile: return "CLOSE"
        case .read: return "READ"
        case .write: return "WRITE"
        case .mkdir: return "MKDIR"
        case .stat: return "STAT"
        case .lstat: return "LSTAT"
        case .fstat: return "FSTAT"
        case .readdir: return "READDIR"
        case .opendir: return "OPENDIR"
        case .realpath: return "REALPATH"
        case .readlink: return "READLINK"
        case .remove: return "REMOVE"
        case .rmdir: return "RMDIR"
        case .rename: return "RENAME"
        case .fsetstat: return "FSETSTAT"
        case .setstat: return "SETSTAT"
        case .copyData: return "COPY-DATA"
        case .posixRename(let message):
            return message.request == SFTPMessage.PosixRename.hardLinkName ? "HARDLINK" : "POSIX-RENAME"
        }
    }
}
#endif
