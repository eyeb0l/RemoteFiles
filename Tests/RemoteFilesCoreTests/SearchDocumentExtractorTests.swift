import XCTest
import Foundation
import CoreGraphics
import CoreText
import ImageIO
@testable import RemoteFilesCore

final class SearchDocumentExtractorTests: XCTestCase {
    private func extract(_ data: Data, filename: String, options: SearchExtractionOptions = .init(),
                         deadline: ContinuousClock.Instant = .now + .seconds(30)) async throws -> SearchExtraction {
        try await SearchDocumentExtractor.extract(data, filename: filename, options: options, deadline: deadline)
    }

    private func draw(_ text: String, in context: CGContext, size: CGFloat = 32) {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.textPosition = CGPoint(x: 40, y: 150)
        CTLineDraw(line, context)
    }

    private func pdf(_ pages: [String], scanned: Bool = false, textSize: CGFloat = 32) throws -> Data {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 700, height: 300)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        for text in pages {
            context.beginPDFPage(nil)
            if scanned {
                context.draw(try raster(text), in: box)
            } else {
                draw(text, in: context, size: textSize)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private func raster(_ text: String, width: Int = 1400, height: Int = 600) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(text, in: context, size: 64)
        return try XCTUnwrap(context.makeImage())
    }

    private func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testTextKeepsLiteralSourceAndValidUTF8WithinByteLimit() async throws {
        let result = try await extract(Data("\u{FEFF}<script>東京🙂</script>".utf8), filename: "page.html", options: .init(maxTextBytes: 12))
        XCTAssertEqual(result.segments, [.init(text: "<script>東")])
        XCTAssertTrue(result.isTruncated)
        XCTAssertLessThanOrEqual(result.segments[0].text.utf8.count, 12)
        let empty = try await extract(Data(), filename: "empty.txt")
        XCTAssertTrue(empty.segments.isEmpty)
        XCTAssertFalse(empty.isTruncated)
    }

    func testInvalidUTF8AndBinaryAreRejected() async throws {
        for data in [Data([0xFF]), Data([0, 0x41])] {
            do { _ = try await extract(data, filename: "invalid.txt"); XCTFail("Invalid source must not be indexed") }
            catch SearchExtractionError.unsupported { }
        }
    }

    func testAKeyOnAPDFPageIsHiddenInSearchText() async throws {
        let body = SyntheticKey.base64(bytes: 90)
        let page = "-----BEGIN " + SyntheticKey.privateWord + " KEY----- " + body + " -----END " + SyntheticKey.privateWord + " KEY-----"
        let extracted = try await SearchDocumentExtractor.extract(try pdf([page], textSize: 6), filename: "keys.pdf", options: .init(includePDF: true),
                                                                  deadline: ContinuousClock.now + .seconds(120))
        let text = extracted.segments.map(\.text).joined()
        // The whole line has to be on the page for this to be a test of anything.
        XCTAssertTrue(text.contains("END"), "The page's text was read")
        XCTAssertFalse(text.contains(body.prefix(16)))

        // Each hidden character takes three bytes, which mustn't take the text past its budget.
        let budget = text.utf8.count - 1
        let bounded = try await SearchDocumentExtractor.extract(try pdf([page], textSize: 6), filename: "keys.pdf",
            options: .init(includePDF: true, maxTextBytes: budget), deadline: ContinuousClock.now + .seconds(120))
        XCTAssertEqual(bounded.isTruncated, true)
        XCTAssertLessThanOrEqual(bounded.segments.reduce(0) { $0 + $1.text.utf8.count }, budget)
        XCTAssertFalse(bounded.segments.map(\.text).joined().contains(body.prefix(16)))

        // A budget that ends just after the marker leaves too little to recognize as a key by itself.
        let opening = "-----BEGIN " + SyntheticKey.privateWord + " KEY----- "
        let crossing = try await SearchDocumentExtractor.extract(try pdf([page], textSize: 6), filename: "keys.pdf",
            options: .init(includePDF: true, maxTextBytes: opening.utf8.count + 30), deadline: ContinuousClock.now + .seconds(120))
        XCTAssertEqual(crossing.isTruncated, true)
        XCTAssertLessThanOrEqual(crossing.segments.reduce(0) { $0 + $1.text.utf8.count }, opening.utf8.count + 30)
        XCTAssertFalse(crossing.segments.map(\.text).joined().contains(body.prefix(16)))
    }

    func testPDFAndImageExtractionRequireExplicitOptions() async throws {
        XCTAssertFalse(SearchDocumentExtractor.supports(filename: "report.PDF", options: .init()))
        XCTAssertTrue(SearchDocumentExtractor.supports(filename: "report.PDF", options: .init(includePDF: true)))
        XCTAssertTrue(SearchDocumentExtractor.supports(filename: "report.PDF", options: .init(includeOCR: true)))
        XCTAssertFalse(SearchDocumentExtractor.supports(filename: "scan.png", options: .init(includePDF: true)))
        XCTAssertTrue(SearchDocumentExtractor.supports(filename: "scan.png", options: .init(includeOCR: true)))
        XCTAssertFalse(SearchDocumentExtractor.supports(filename: "clip.mov", options: .init(includePDF: true, includeOCR: true)))
        do { _ = try await extract(try pdf(["Invoice"]), filename: "report.pdf"); XCTFail("PDF is opt-in") }
        catch SearchExtractionError.unsupported { }
    }

    func testPDFTextCarriesOneBasedPageNumbersAndPageLimit() async throws {
        let data = try pdf(["First page invoice", "Second page receipt", "Third page order"])
        let result = try await extract(data, filename: "report.pdf", options: .init(includePDF: true, maxPages: 2))
        XCTAssertEqual(result.segments.map(\.page), [1, 2])
        XCTAssertTrue(result.segments[0].text.contains("First page invoice"))
        XCTAssertTrue(result.segments[1].text.contains("Second page receipt"))
        XCTAssertTrue(result.isTruncated)
        let all = try await extract(data, filename: "report.pdf", options: .init(includePDF: true))
        XCTAssertEqual(all.segments.count, 3)
        XCTAssertFalse(all.isTruncated)
    }

    func testPDFTextBudgetAppliesAcrossPagesAndZeroLimitsArePartial() async throws {
        let data = try pdf(["Alpha", "Bravo", "Charlie"])
        let result = try await extract(data, filename: "report.pdf", options: .init(includePDF: true, maxTextBytes: 7))
        XCTAssertLessThanOrEqual(result.segments.reduce(0) { $0 + $1.text.utf8.count }, 7)
        XCTAssertEqual(result.segments.map(\.page), [1, 2])
        XCTAssertTrue(result.isTruncated)
        for options in [SearchExtractionOptions(includePDF: true, maxPages: 0), .init(includePDF: true, maxTextBytes: 0)] {
            let none = try await extract(data, filename: "report.pdf", options: options)
            XCTAssertTrue(none.segments.isEmpty)
            XCTAssertTrue(none.isTruncated)
        }
    }

    func testMalformedPDFAndImageFailWithoutOutput() async throws {
        for name in ["broken.pdf", "broken.png"] {
            do {
                _ = try await extract(Data("invalid document".utf8), filename: name, options: .init(includePDF: true, includeOCR: true))
                XCTFail("Malformed document must not become an empty successful extraction")
            } catch SearchExtractionError.invalidDocument { }
        }
    }

    /// ImageIO would pick the Photoshop decoder from these bytes, whatever the file is called.
    func testOCRRefusesAFormatTheAppDoesNotNameAsAnImage() async throws {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "com.adobe.photoshop-image" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try raster("SEARCHABLE INVOICE"), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        do {
            _ = try await extract(data as Data, filename: "invoice.png", options: .init(includeOCR: true))
            XCTFail("A Photoshop file named .png was decoded")
        } catch SearchExtractionError.invalidDocument { }
    }

    func testOCRFindsTextInImageAndScannedPDFOnlyWhenEnabled() async throws {
        let image = try png(raster("SEARCHABLE INVOICE"))
        let recognized = try await extract(image, filename: "invoice.png", options: .init(includeOCR: true))
        XCTAssertTrue(recognized.segments.contains { $0.text.localizedCaseInsensitiveContains("INVOICE") })
        XCTAssertNil(recognized.segments.first?.page)
        let scanned = try pdf(["SEARCHABLE INVOICE"], scanned: true)
        let withoutOCR = try await extract(scanned, filename: "scan.pdf", options: .init(includePDF: true))
        XCTAssertTrue(withoutOCR.segments.isEmpty)
        let withOCR = try await extract(scanned, filename: "scan.pdf", options: .init(includeOCR: true))
        XCTAssertTrue(withOCR.segments.contains { $0.text.localizedCaseInsensitiveContains("INVOICE") && $0.page == 1 })
    }

    func testOCRRejectsExcessiveSourceDimensionsBeforeDecoding() async throws {
        let image = try png(raster("", width: 32_769, height: 1))
        do { _ = try await extract(image, filename: "wide.png", options: .init(includeOCR: true)); XCTFail() }
        catch SearchExtractionError.imageTooLarge { }
    }

    func testFastOCRRecognizesTextWhenAccurateModelCannotRun() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        let image = try raster("SEARCHABLE INVOICE")
        let text = try await SearchDocumentExtractor.onExtractionQueue(deadline: deadline) { job in
            var calls = 0
            let result = try SearchDocumentExtractor.withOCRFallback(job: job) { level in
                calls += 1
                if level == .accurate { throw SearchExtractionError.invalidDocument }
                return try SearchDocumentExtractor.recognize(image, textLimit: 262_144, job: job, level: level)
            }
            XCTAssertEqual(calls, 2)
            return result
        }
        XCTAssertTrue(text.value.localizedCaseInsensitiveContains("INVOICE"))
        XCTAssertFalse(text.truncated)
    }

    func testOCRFallbackKeepsSuccessCancellationAndTheOriginalDeadline() throws {
        let job = SearchDocumentExtractor.Job(deadline: .now + .seconds(30))
        var calls = 0
        let success: String = try SearchDocumentExtractor.withOCRFallback(job: job) { _ in
            calls += 1; return "recognized"
        }
        XCTAssertEqual(success, "recognized"); XCTAssertEqual(calls, 1)
        calls = 0
        do {
            let _: String = try SearchDocumentExtractor.withOCRFallback(job: job) { _ in
                calls += 1; throw CancellationError()
            }
            XCTFail("Cancellation must not start another model")
        } catch is CancellationError { }
        XCTAssertEqual(calls, 1)
        calls = 0
        let expiring = SearchDocumentExtractor.Job(deadline: .now + .milliseconds(250))
        do {
            let _: String = try SearchDocumentExtractor.withOCRFallback(job: expiring) { _ in
                calls += 1
                while ContinuousClock.now < expiring.deadline { Thread.sleep(forTimeInterval: 0.01) }
                throw SearchExtractionError.invalidDocument
            }
            XCTFail("A model failure must not extend the original deadline")
        } catch SearchExtractionError.deadlineExceeded { }
        XCTAssertEqual(calls, 1)
    }

    func testLanguageSupportCachedPerLevelAndFailuresAreRetryable() throws {
        let cache = SearchDocumentExtractor.LanguageCache()
        XCTAssertThrowsError(try cache.languages(for: .fast) { throw SearchExtractionError.invalidDocument })
        XCTAssertEqual(cache.languages(for: .accurate) { ["en-US", "ja-JP"] }, ["en-US", "ja-JP"])
        XCTAssertEqual(cache.languages(for: .fast) { ["en-US"] }, ["en-US"])
        XCTAssertEqual(cache.languages(for: .accurate) { XCTFail("Repeated query"); return [] }, ["en-US", "ja-JP"])
        XCTAssertEqual(cache.languages(for: .fast) { XCTFail("Repeated query"); return [] }, ["en-US"])
        XCTAssertTrue(SearchDocumentExtractor.prefersCPU(.fast))
        XCTAssertEqual(SearchDocumentExtractor.prefersCPU(.accurate), !SearchDocumentExtractor.runsOnPhysicalIOSDevice)
        XCTAssertFalse(SearchDocumentExtractor.prefersCPU(.accurate, onPhysicalIOSDevice: true))
        XCTAssertTrue(SearchDocumentExtractor.prefersCPU(.fast, onPhysicalIOSDevice: true))
        XCTAssertTrue(SearchDocumentExtractor.prefersCPU(.accurate, onPhysicalIOSDevice: false))
    }

    func testDispatchWorkReceivesTaskCancellationBeforeFallbackOrPublication() async throws {
        let started = expectation(description: "The dedicated queue started")
        let resume = DispatchSemaphore(value: 0)
        let task = Task {
            try await SearchDocumentExtractor.onExtractionQueue(deadline: .now + .seconds(30)) { job in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertFalse(withUnsafeCurrentTask { $0 != nil })
                return try SearchDocumentExtractor.withOCRFallback(job: job) { level -> String in
                    XCTAssertEqual(level, .accurate)
                    started.fulfill()
                    XCTAssertEqual(resume.wait(timeout: .now() + 10), .success)
                    throw SearchExtractionError.invalidDocument
                }
            }
        }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        resume.signal()
        do { _ = try await task.value; XCTFail("A cancelled job returned text") }
        catch is CancellationError { }
    }

    func testCancelledQueuedJobReturnsImmediatelyAndLiveSearchDoesNotWaitBehindIndexBuild() async throws {
        let indexStarted = expectation(description: "Index extraction started")
        let releaseIndex = DispatchSemaphore(value: 0)
        // Even late in an index build (< 45 s remaining), background extraction stays on indexQueue.
        let indexTask = Task {
            try await SearchDocumentExtractor.onExtractionQueue(deadline: .now + .seconds(15), priority: .background) { _ in
                indexStarted.fulfill()
                XCTAssertEqual(releaseIndex.wait(timeout: .now() + 10), .success)
                return "index"
            }
        }
        await fulfillment(of: [indexStarted], timeout: 5)
        // An interactive search stays on liveQueue regardless of deadline length and finishes immediately.
        let liveResult = try await SearchDocumentExtractor.onExtractionQueue(deadline: .now + .seconds(180), priority: .interactive) { _ in "live" }
        XCTAssertEqual(liveResult, "live")
        // A second background job waiting behind the busy index job (even with < 45 s left) cancels immediately.
        let queued = Task {
            try await SearchDocumentExtractor.onExtractionQueue(deadline: .now + .seconds(15), priority: .background) { _ in "queued" }
        }
        try await Task.sleep(for: .milliseconds(25))
        queued.cancel()
        do { _ = try await queued.value; XCTFail("Cancelled queued job should throw") }
        catch is CancellationError {}
        releaseIndex.signal()
        let indexResult = try await indexTask.value
        XCTAssertEqual(indexResult, "index")
    }

    func testExpiredDeadlineStopsPDFButRetainsAlreadyReadBoundedText() async throws {
        let expired = ContinuousClock.now - .seconds(1)
        do {
            _ = try await extract(try pdf(["Invoice"]), filename: "report.pdf", options: .init(includePDF: true), deadline: expired)
            XCTFail("An expired search must not start PDF extraction")
        } catch SearchExtractionError.deadlineExceeded { }
        let text = try await extract(Data("needle".utf8), filename: "a.txt", deadline: expired)
        XCTAssertEqual(text.segments, [.init(text: "needle")])
    }

    func testCancellationDoesNotPublishExtractedText() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await extract(Data("needle".utf8), filename: "a.txt")
        }
        do { _ = try await task.value; XCTFail("Cancellation must propagate") }
        catch is CancellationError { }
    }
}
