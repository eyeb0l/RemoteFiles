import Foundation
import ImageIO
import CoreGraphics

/// Immutable decoded pixels; ImageIO work and the 32 MiB decoded LRU live off MainActor.
public struct DisplayImage: @unchecked Sendable {
    public let image: CGImage
    public var cost: Int { image.bytesPerRow * image.height }
}
/// What ImageIO may decode for this app. ImageIO chooses a decoder from a file's bytes, not its
/// name, so without this a file called `diagram.png` could reach its RAW, OpenEXR or Photoshop
/// decoders. Only the formats the app names as images are let through, plus the icon format.
public enum RemoteImageFormat {
    static let allowedTypes: Set<String> = [
        "public.jpeg", "public.png", "public.heic", "public.heif", "com.compuserve.gif",
        "public.tiff", "org.webmproject.webp", "com.microsoft.bmp", "com.microsoft.ico"
    ]
    /// A whole frame can be held in memory while it is decoded, at four or more bytes a pixel.
    /// This admits 48 and 61 megapixel camera photos and keeps that frame near 256 MiB.
    public static let maximumPixels = 64_000_000.0
    public static let maximumDimension = 32_768.0

    /// Reads only enough of the source to identify its format.
    static func isAllowed(_ source: CGImageSource) -> Bool {
        guard let type = CGImageSourceGetType(source) as String? else { return false }
        return allowedTypes.contains(type)
    }
    static func isWithinLimits(width: Double, height: Double) -> Bool {
        width.isFinite && height.isFinite && width > 0 && height > 0
            && width <= maximumDimension && height <= maximumDimension && width * height <= maximumPixels
    }
}
public actor RemoteImageDecoder {
    public static let shared = RemoteImageDecoder()
    private var images: [String: DisplayImage] = [:]
    private var order: [String] = []
    /// Callers silently ignore cancellation when the requesting view has gone away.
    /// A still-visible view needs a recoverable error if its pixels were invalidated.
    struct Invalidated: LocalizedError {
        var errorDescription: String? { "The image was cleared while it was loading. Try again." }
    }
    private var generation = 0
    private var clearEpoch = 0
    private var requests: [String: (generation: Int, count: Int)] = [:]
    private var running = 0
    private struct Waiter {
        let id: UUID
        let viewer: Bool
        let continuation: CheckedContinuation<Void, Error>
    }
    private var queue: [Waiter] = []
    var queuedCount: Int { queue.count }
    typealias Decode = @Sendable (URL, Int) async throws -> DisplayImage
    private let read: Decode
    init(read: @escaping Decode = { try thumbnail($0, maxPixel: $1) }) { self.read = read }

    /// A memory warning drops cached pixels and stops in-flight decodes from repopulating the cache,
    /// without failing an image that is already on its way to a visible view.
    public func clear() {
        clearEpoch &+= 1
        images.removeAll(); order.removeAll()
    }
    public func invalidate(files: [URL]) {
        generation &+= 1
        for file in files { requests[file.path] = nil }
        let prefixes = files.map { $0.path + ":" }
        let invalidated = Set(images.keys.filter { key in prefixes.contains { key.hasPrefix($0) } })
        for key in invalidated { images.removeValue(forKey: key) }
        order.removeAll { invalidated.contains($0) }
    }

    // Keep ImageIO off this actor and hand the next free slot to a full-screen viewer first.
    private func acquire(viewer: Bool) async throws {
        if running < 2 { running += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.append(Waiter(id: id, viewer: viewer, continuation: continuation))
            }
        } onCancel: { Task { await self.cancelWaiter(id) } }
    }
    private func cancelWaiter(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).continuation.resume(throwing: CancellationError())
    }
    private func release() {
        if queue.isEmpty { running -= 1 }
        else { queue.remove(at: queue.firstIndex(where: { $0.viewer }) ?? 0).continuation.resume() }
    }

    public func decode(_ file: URL, maxPixel: Int) async throws -> DisplayImage {
        try Task.checkCancellation()
        let stamp = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = "\(file.path):\(stamp):\(maxPixel)"
        if let image = cached(key) { return image }
        // Track only outstanding files. Scoped invalidation leaves unrelated work alive,
        // while a memory-warning clear skips caching without throwing on visible views.
        let epoch = requests[file.path]?.generation ?? generation
        let cacheEpoch = clearEpoch
        requests[file.path, default: (epoch, 0)].count += 1
        defer {
            if requests[file.path]?.generation == epoch {
                requests[file.path]?.count -= 1
                if requests[file.path]?.count == 0 { requests[file.path] = nil }
            }
        }
        try await acquire(viewer: maxPixel > 1600)
        defer { release() }
        try Task.checkCancellation()
        guard requests[file.path]?.generation == epoch else { throw Invalidated() }
        if let image = cached(key) { return image }
        let worker = Task.detached(priority: Task.currentPriority) { [read] in try await read(file, maxPixel) }
        let value = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard requests[file.path]?.generation == epoch else { throw Invalidated() }
        if let image = cached(key) { return image }
        let limit = 32 * 1024 * 1024
        if cacheEpoch == clearEpoch, value.cost <= limit {
            while !order.isEmpty && images.values.reduce(value.cost, { $0 + $1.cost }) > limit {
                images.removeValue(forKey: order.removeFirst())
            }
            images[key] = value; order.append(key)
        }
        return value
    }

    private func cached(_ key: String) -> DisplayImage? {
        guard let image = images[key] else { return nil }
        order.removeAll { $0 == key }; order.append(key)
        return image
    }

    private static func thumbnail(_ file: URL, maxPixel: Int) throws -> DisplayImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              RemoteImageFormat.isAllowed(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { throw RemoteResourceError.notImage }
        guard RemoteImageFormat.isWithinLimits(width: width.doubleValue, height: height.doubleValue) else {
            throw RemoteResourceError.imageTooLarge
        }
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel
              ] as CFDictionary) else { throw RemoteResourceError.notImage }
        try Task.checkCancellation()
        return DisplayImage(image: thumbnail)
    }
}
