#if os(iOS)
import XCTest
import RemoteFilesCore
@testable import RemoteFilesUI

@MainActor private final class ReaderPublicationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    func suspend() async {
        await withCheckedContinuation { self.continuation = $0 }
    }
    func waitUntilSuspended() async throws {
        try await waitUntil { continuation != nil }
    }
    func resume() { continuation?.resume(); continuation = nil }
}

@MainActor final class ReaderCancellationTests: XCTestCase {
    func testSearchIndexPreparesWhilePositionIsSuspendedAndPassagesSkipHistory() async throws {
        let gate = ReaderPublicationGate(), navigation = ReaderNavigationState()
        defer { gate.resume() }
        let work = Task {
            await ReaderView.prepareReading(text: "# Heading", markdown: true, navigation: navigation, mappingSource: false) {
                await gate.suspend()
            }
        }
        try await gate.waitUntilSuspended()
        try await waitUntil { navigation.index != nil }
        XCTAssertEqual(navigation.index?.headings.first?.title, "Heading")
        gate.resume()
        await work.value
        await ReaderView.prepareReading(text: "Another text", markdown: false, navigation: navigation, mappingSource: true) {
            XCTFail("Opening a passage must skip history")
        }
        XCTAssertEqual(navigation.index?.source, "Another text")
    }

    private enum Stage { case resources, decoded }
    private func verifyRejectedPublication(stage: Stage, cancel: Bool) async throws {
        let gate = ReaderPublicationGate()
        defer { gate.resume() }
        var current = true
        var operations: [String] = []
        let task = Task {
            try await ReaderReloadPublication.perform(
                clearImages: true,
                isCurrent: { current },
                clearResources: {
                    operations.append("resources")
                    if stage == .resources { await gate.suspend() }
                },
                clearDecoded: {
                    operations.append("decoded")
                    if stage == .decoded { await gate.suspend() }
                },
                publish: { operations.append("publish") })
        }
        try await gate.waitUntilSuspended()
        if cancel { task.cancel() } else { current = false }
        gate.resume()
        if cancel {
            do { _ = try await task.value; XCTFail("Cancelled publication must throw CancellationError") }
            catch is CancellationError { }
        } else {
            let published = try await task.value
            XCTAssertFalse(published, "A superseded request must not publish")
        }
        XCTAssertEqual(operations, stage == .resources ? ["resources"] : ["resources", "decoded"])
    }
    func testPreviewLimitIsContentForAnyFileButOnlyLogsOfferTailing() {
        let tooLarge = RemoteFileError.tooLarge(DocumentPolicy.previewByteLimit)
        XCTAssertEqual(ReaderView.previewForReadError(tooLarge), .tooLarge)
        XCTAssertNil(ReaderView.previewForReadError(tooLarge, filename: "notes.md", hasTextPreview: true, allowLogTail: true),
                     "Refreshing a cached non-log document that grew past the preview limit must keep the cached copy with a status banner")
        XCTAssertEqual(ReaderView.previewForReadError(tooLarge, filename: "events.log", hasTextPreview: true, allowLogTail: true), .tooLarge,
                       "Refreshing a cached log that grew past the preview limit switches to the Large Log tail view")
        XCTAssertNil(ReaderView.previewForReadError(tooLarge, filename: "events.log", hasTextPreview: true, allowLogTail: false))
        XCTAssertNil(ReaderView.previewForReadError(RemoteFileError.connectionEnded))
        XCTAssertNil(ReaderView.previewForReadError(CancellationError()))
        XCTAssertTrue(ReaderView.largeDocumentMessage(size: 3 << 20).contains("Save Original to Files"))
        XCTAssertTrue(ReaderView.largeDocumentMessage(size: 1 << 30).contains("download"))
        XCTAssertTrue(LogWindow.supports("events.log"))
        XCTAssertFalse(LogWindow.supports("notes.md"))
    }

    func testCancellationDuringResourceClearDoesNotPublish() async throws {
        try await verifyRejectedPublication(stage: .resources, cancel: true)
    }
    func testCancellationDuringDecodedClearDoesNotPublish() async throws {
        try await verifyRejectedPublication(stage: .decoded, cancel: true)
    }
    func testSupersessionDuringResourceClearDoesNotPublish() async throws {
        try await verifyRejectedPublication(stage: .resources, cancel: false)
    }
    func testSupersessionDuringDecodedClearDoesNotPublish() async throws {
        try await verifyRejectedPublication(stage: .decoded, cancel: false)
    }
    func testValidRefreshClearsThenPublishes() async throws {
        var operations: [String] = []
        let published = try await ReaderReloadPublication.perform(
            clearImages: true, isCurrent: { true },
            clearResources: { operations.append("resources") },
            clearDecoded: { operations.append("decoded") },
            publish: { operations.append("publish") })
        XCTAssertTrue(published)
        XCTAssertEqual(operations, ["resources", "decoded", "publish"])
    }
    func testNonRefreshPublishesWithoutClearingImages() async throws {
        var operations: [String] = []
        let published = try await ReaderReloadPublication.perform(
            clearImages: false, isCurrent: { true },
            clearResources: { operations.append("resources") },
            clearDecoded: { operations.append("decoded") },
            publish: { operations.append("publish") })
        XCTAssertTrue(published)
        XCTAssertEqual(operations, ["publish"])
    }
    func testAlreadyCancelledRequestDoesNoWork() async throws {
        var operations: [String] = []
        let task = Task {
            try await ReaderReloadPublication.perform(
                clearImages: true, isCurrent: { true },
                clearResources: { operations.append("resources") },
                clearDecoded: { operations.append("decoded") },
                publish: { operations.append("publish") })
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Already-cancelled work must throw CancellationError") }
        catch is CancellationError { }
        XCTAssertTrue(operations.isEmpty)
    }
}
#endif
