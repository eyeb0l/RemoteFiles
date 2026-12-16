import Foundation
import CoreGraphics
import ImageIO
import PDFKit
import Vision
import os

public struct SearchTextSegment: Codable, Sendable, Equatable {
    public let text: String
    /// One-based PDF page number; source text and images have no page number.
    public let page: Int?
    public init(text: String, page: Int? = nil) { self.text = text; self.page = page }
}

public struct SearchExtraction: Sendable {
    public let segments: [SearchTextSegment]
    public let isTruncated: Bool
    public init(segments: [SearchTextSegment], isTruncated: Bool = false) {
        self.segments = segments; self.isTruncated = isTruncated
    }
}

public struct SearchExtractionOptions: Sendable, Equatable, Codable {
    /// Read embedded PDF text. With OCR enabled, pages without included text are recognized.
    public var includePDF: Bool
    /// Recognize images and PDF pages; when includePDF is false, all PDF pages use OCR.
    public var includeOCR: Bool
    public var maxPages: Int
    public var maxTextBytes: Int
    public init(includePDF: Bool = false, includeOCR: Bool = false, maxPages: Int = 20, maxTextBytes: Int = 262_144) {
        self.includePDF = includePDF; self.includeOCR = includeOCR
        self.maxPages = maxPages; self.maxTextBytes = maxTextBytes
    }
}

public enum SearchExtractionError: Error, Sendable {
    case unsupported, invalidDocument, imageTooLarge, deadlineExceeded
}

/// Extracts searchable text locally without following document links or writing originals to disk.
/// The caller also bounds transferred bytes. Framework parsing is synchronous: cancellation and
/// deadlines are checked between stages and before publishing, and active Vision requests cancel.
public enum SearchDocumentExtractor {
    private static let maximumTextBytes = 262_144
    private static let maximumPages = 100
    private static let rasterDimension = 2_048
    /// Read past a text budget, so a key that crosses it is long enough to be recognized and hidden
    /// before the text is clipped. The text route has the whole file to go on.
    private static let keyLookahead = 1_024

    public static func supports(filename: String, options: SearchExtractionOptions) -> Bool {
        switch DocumentPolicy.kind(filename: filename) {
        case .plainText, .markdown, .html, .svg: return true
        case .pdf: return options.includePDF || options.includeOCR
        case .image: return options.includeOCR
        default: return false
        }
    }

    public enum Priority: Sendable {
        case interactive, background
    }

    public static func extract(_ data: Data, filename: String, options: SearchExtractionOptions,
                               deadline: ContinuousClock.Instant,
                               priority: Priority = .interactive) async throws -> SearchExtraction {
        try Task.checkCancellation()
        guard data.count <= DocumentPolicy.previewByteLimit else { throw RemoteFileError.tooLarge(DocumentPolicy.previewByteLimit) }
        guard supports(filename: filename, options: options) else { throw SearchExtractionError.unsupported }
        let textLimit = min(max(0, options.maxTextBytes), maximumTextBytes)
        switch DocumentPolicy.kind(filename: filename) {
        case .pdf:
            return try await onExtractionQueue(deadline: deadline, priority: priority) { job in
                try extractPDF(data, options: options, textLimit: textLimit, job: job)
            }
        case .image:
            return try await onExtractionQueue(deadline: deadline, priority: priority) { job in
                let (image, multipleFrames) = try image(data)
                try job.check()
                let recognized = try recognize(image, textLimit: textLimit > 0 ? textLimit + keyLookahead : 0, job: job)
                let text = hidingKeys(in: recognized, byteLimit: textLimit)
                return SearchExtraction(segments: text.value.isEmpty ? [] : [.init(text: text.value)],
                                        isTruncated: multipleFrames || text.truncated)
            }
        default:
            let result: SearchExtraction
            switch DocumentPolicy.decode(data, filename: filename) {
            case .text(let text, _, _):
                let clipped = prefix(text, byteLimit: textLimit)
                result = SearchExtraction(segments: clipped.value.isEmpty ? [] : [.init(text: clipped.value)], isTruncated: clipped.truncated)
            // Read and found to hold nothing to search, which doesn't make an index partial.
            case .empty, .privateKey: result = SearchExtraction(segments: [])
            default: throw SearchExtractionError.unsupported
            }
            try Task.checkCancellation()
            return result
        }
    }

    private static func extractPDF(_ data: Data, options: SearchExtractionOptions, textLimit: Int,
                                   job: Job) throws -> SearchExtraction {
        guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else {
            throw SearchExtractionError.invalidDocument
        }
        try job.check()
        let pages = min(document.pageCount, min(max(0, options.maxPages), maximumPages))
        var remaining = textLimit, segments: [SearchTextSegment] = []
        var truncated = pages < document.pageCount
        for index in 0..<pages {
            try job.check()
            guard remaining > 0 else { truncated = true; break }
            guard let page = document.page(at: index) else { throw SearchExtractionError.invalidDocument }
            let characters = options.includePDF ? page.numberOfCharacters : 0
            try job.check()
            // Selecting a bounded prefix avoids materializing an entire PDF page's text.
            let selected = min(characters, remaining + keyLookahead)
            let embedded = selected > 0 ? page.selection(for: NSRange(location: 0, length: selected))?.string ?? "" : ""
            try job.check()
            var text = prefix(embedded, byteLimit: remaining + keyLookahead)
            text.truncated = text.truncated || characters > selected
            if embedded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, options.includeOCR {
                let raster = try render(page)
                try job.check()
                text = try recognize(raster, textLimit: remaining + keyLookahead, job: job)
            }
            try job.check()
            text = hidingKeys(in: text, byteLimit: remaining)
            if !text.value.isEmpty {
                segments.append(.init(text: text.value, page: index + 1))
                remaining -= text.value.utf8.count
            }
            truncated = truncated || text.truncated
        }
        try job.check()
        return SearchExtraction(segments: segments, isTruncated: truncated)
    }

    private static func image(_ data: Data) throws -> (CGImage, Bool) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              RemoteImageFormat.isAllowed(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { throw SearchExtractionError.invalidDocument }
        let w = width.doubleValue, h = height.doubleValue
        guard w.isFinite, h.isFinite, w > 0, h > 0, w <= 32_768, h <= 32_768, w * h <= 40_000_000 else {
            throw SearchExtractionError.imageTooLarge
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: rasterDimension
        ] as CFDictionary) else { throw SearchExtractionError.invalidDocument }
        return (image, CGImageSourceGetCount(source) > 1)
    }

    private static func render(_ page: PDFPage) throws -> CGImage {
        let bounds = page.bounds(for: .mediaBox)
        guard let reference = page.pageRef, bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
            throw SearchExtractionError.invalidDocument
        }
        let scale = min(CGFloat(rasterDimension) / bounds.width, CGFloat(rasterDimension) / bounds.height)
        guard scale.isFinite, scale > 0 else { throw SearchExtractionError.invalidDocument }
        let quarterTurn = abs(page.rotation % 180) == 90
        let width = max(1, min(rasterDimension, Int(ceil((quarterTurn ? bounds.height : bounds.width) * scale))))
        let height = max(1, min(rasterDimension, Int(ceil((quarterTurn ? bounds.width : bounds.height) * scale))))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw SearchExtractionError.invalidDocument
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.fill(target)
        context.concatenate(reference.getDrawingTransform(.mediaBox, rect: target, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(reference)
        guard let image = context.makeImage() else { throw SearchExtractionError.invalidDocument }
        return image
    }

    // Keep interactive searches separate from long background index builds so an automatic OCR
    // index update never starves a live search, while still keeping PDFKit/Vision off Swift's
    // cooperative thread pool.
    private static let liveQueue = DispatchQueue(label: "RemoteFiles.search.extraction.live", qos: .userInitiated,
                                                 autoreleaseFrequency: .workItem)
    private static let indexQueue = DispatchQueue(label: "RemoteFiles.search.extraction.index", qos: .utility,
                                                  autoreleaseFrequency: .workItem)

    /// Dispatch work has no current Swift task. Carry cancellation across the hop explicitly.
    /// Only cancel() touches an active request from outside the queue.
    final class Job: Sendable {
        let deadline: ContinuousClock.Instant
        private struct State {
            var cancelled = false
            var active: VNRecognizeTextRequest?
        }
        private let state = OSAllocatedUnfairLock(uncheckedState: State())
        init(deadline: ContinuousClock.Instant) { self.deadline = deadline }

        func check() throws {
            if state.withLock({ $0.cancelled }) { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw SearchExtractionError.deadlineExceeded }
        }
        func cancel() {
            let active = state.withLockUnchecked { state in
                state.cancelled = true
                return state.active
            }
            active?.cancel()
        }
        func perform(_ request: VNRecognizeTextRequest, on image: CGImage) throws {
            state.withLockUnchecked { $0.active = request }
            defer { state.withLockUnchecked { $0.active = nil } }
            try check()
            let duration = ContinuousClock.now.duration(to: deadline).components
            let seconds = max(0, Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
            let timeout = DispatchWorkItem { [weak request] in request?.cancel() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + min(seconds, 86_400), execute: timeout)
            defer { timeout.cancel() }
            do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) }
            catch { try check(); throw error }
            try check()
        }
    }

    private final class PendingContinuation<T: Sendable>: @unchecked Sendable {
        private struct State {
            var continuation: CheckedContinuation<T, Error>?
            var result: Result<T, Error>?
        }
        private let state = OSAllocatedUnfairLock(uncheckedState: State())
        func install(_ continuation: CheckedContinuation<T, Error>, cancelled: Bool) {
            let immediate: Result<T, Error>? = state.withLockUnchecked { state in
                if let existing = state.result { return existing }
                if cancelled {
                    let failure = Result<T, Error>.failure(CancellationError())
                    state.result = failure
                    return failure
                }
                state.continuation = continuation
                return nil
            }
            if let immediate { continuation.resume(with: immediate) }
        }
        func complete(_ outcome: Result<T, Error>) {
            let waiting: CheckedContinuation<T, Error>? = state.withLockUnchecked { state in
                guard state.result == nil else { return nil }
                state.result = outcome
                let current = state.continuation
                state.continuation = nil
                return current
            }
            waiting?.resume(with: outcome)
        }
    }

    static func onExtractionQueue<T: Sendable>(deadline: ContinuousClock.Instant,
                                               priority: Priority = .interactive,
                                               _ work: @escaping @Sendable (Job) throws -> T) async throws -> T {
        let job = Job(deadline: deadline)
        let pending = PendingContinuation<T>()
        let targetQueue = priority == .background ? indexQueue : liveQueue
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: T = try await withCheckedThrowingContinuation { continuation in
                pending.install(continuation, cancelled: Task.isCancelled)
                targetQueue.async {
                    pending.complete(Result {
                        try job.check()
                        let value = try work(job)
                        try job.check()
                        return value
                    })
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            job.cancel()
            pending.complete(.failure(CancellationError()))
        }
    }

    private static func recognize(_ image: CGImage, textLimit: Int, job: Job) throws -> (value: String, truncated: Bool) {
        try withOCRFallback(job: job) { level in
            try recognize(image, textLimit: textLimit, job: job, level: level)
        }
    }

    /// The fast CPU model gets one attempt inside the original budget, never after cancellation.
    static func withOCRFallback<T>(job: Job, recognize: (VNRequestTextRecognitionLevel) throws -> T) throws -> T {
        try job.check()
        do { return try recognize(.accurate) }
        catch {
            if error is CancellationError { throw error }
            try job.check()
            return try recognize(.fast)
        }
    }

    struct LanguageCache: Sendable {
        private let values = OSAllocatedUnfairLock(initialState: [VNRequestTextRecognitionLevel: [String]]())
        func languages(for level: VNRequestTextRecognitionLevel, load: () throws -> [String]) rethrows -> [String] {
            if let cached = values.withLock({ $0[level] }) { return cached }
            let languages = try load()
            return values.withLock { cache in
                if let existing = cache[level] { return existing }
                cache[level] = languages
                return languages
            }
        }
    }
    private static let languageCache = LanguageCache()

    static let runsOnPhysicalIOSDevice: Bool = {
        #if os(iOS) && !targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }()

    static func prefersCPU(_ level: VNRequestTextRecognitionLevel, onPhysicalIOSDevice: Bool = runsOnPhysicalIOSDevice) -> Bool {
        onPhysicalIOSDevice ? level != .accurate : true
    }

    static func recognize(_ image: CGImage, textLimit: Int, job: Job,
                          level: VNRequestTextRecognitionLevel) throws -> (value: String, truncated: Bool) {
        try job.check()
        guard textLimit > 0 else { return ("", true) }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        // Automatic script detection may compile additional language models beyond the search
        // deadline. Recognize up to three supported device languages, with English as fallback.
        let supportedLanguages = try languageCache.languages(for: level) { try request.supportedRecognitionLanguages() }
        var languages = Locale.preferredLanguages.compactMap { preferred in
            supportedLanguages.first { $0.caseInsensitiveCompare(preferred) == .orderedSame }
                ?? supportedLanguages.first { $0.split(separator: "-").first == preferred.split(separator: "-").first }
        }
        if languages.isEmpty, supportedLanguages.contains("en-US") { languages = ["en-US"] }
        var seenLanguages: Set<String> = []
        languages = languages.filter { seenLanguages.insert($0).inserted }
        request.recognitionLanguages = Array(languages.prefix(3))
        if prefersCPU(level) {
            for (stage, devices) in try request.supportedComputeStageDevices {
                if let cpu = devices.first(where: { if case .cpu = $0 { return true }; return false }) {
                    request.setComputeDevice(cpu, for: stage)
                }
            }
        }
        try job.perform(request, on: image)
        var text = "", truncated = false
        for observation in request.results ?? [] {
            try job.check()
            guard let candidate = observation.topCandidates(1).first?.string, !candidate.isEmpty else { continue }
            let separator = text.isEmpty ? "" : "\n"
            let clipped = prefix(separator + candidate, byteLimit: textLimit - text.utf8.count)
            text += clipped.value
            if clipped.truncated { truncated = true; break }
        }
        return (text, truncated)
    }

    /// A page or scan can show a key too. Each hidden character takes more bytes than it had, so
    /// the text is clipped again to stay within its budget.
    private static func hidingKeys(in text: (value: String, truncated: Bool), byteLimit: Int) -> (value: String, truncated: Bool) {
        let clipped = prefix(PrivateKeyRedaction.redact(text.value).text, byteLimit: byteLimit)
        return (clipped.value, text.truncated || clipped.truncated)
    }

    private static func prefix(_ text: String, byteLimit: Int) -> (value: String, truncated: Bool) {
        guard text.utf8.count > byteLimit else { return (text, false) }
        // Drop incomplete UTF-8 trailing bytes; never introduce a replacement character.
        var bytes = Array(text.utf8.prefix(max(0, byteLimit)))
        while !bytes.isEmpty {
            if let value = String(bytes: bytes, encoding: .utf8) { return (value, true) }
            bytes.removeLast()
        }
        return ("", true)
    }
}
