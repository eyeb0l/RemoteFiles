import Foundation

/// Bytes successfully written locally, with the server's size when it is available.
public struct DownloadProgress: Equatable, Sendable {
    public let receivedBytes: UInt64
    public let totalBytes: UInt64?
    public let isComplete: Bool
    public init(receivedBytes: UInt64 = 0, totalBytes: UInt64? = nil, isComplete: Bool = false) {
        self.receivedBytes = receivedBytes
        // A growing file can outstrip its initial stat; don't display a misleading total.
        self.totalBytes = totalBytes.flatMap { $0 >= receivedBytes ? $0 : nil }
        self.isComplete = isComplete
    }
    public var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return isComplete ? 1 : nil }
        return min(1, Double(receivedBytes) / Double(totalBytes))
    }
    public var remainingBytes: UInt64? { totalBytes.map { $0 - receivedBytes } }

    static func formatBytes(_ bytes: Double, scale: Double? = nil, locale: Locale) -> String {
        let largest = scale ?? bytes
        let unit: (Double, String)
        switch largest {
        case 1_000_000_000...: unit = (1_000_000_000, "GB")
        case 1_000_000...: unit = (1_000_000, "MB")
        case 1_000...: unit = (1_000, "KB")
        default: unit = (1, "bytes")
        }
        let digits = unit.0 == 1 ? 0 : 1
        return (bytes / unit.0).formatted(.number.locale(locale).precision(.fractionLength(digits))) + " " + unit.1
    }
    public func sizeLabel(locale: Locale = .current, done: String = "downloaded") -> String {
        let scale = Double(totalBytes ?? receivedBytes)
        func size(_ bytes: UInt64) -> String { Self.formatBytes(Double(bytes), scale: scale, locale: locale) }
        if let totalBytes { return size(receivedBytes) + " / " + size(totalBytes) }
        return size(receivedBytes) + " " + done
    }
    /// As `sizeLabel`, for bytes a server has confirmed writing.
    public func transferLabel(locale: Locale = .current) -> String { sizeLabel(locale: locale, done: "sent") }
}

public typealias DownloadProgressHandler = @Sendable (DownloadProgress) async -> Void
