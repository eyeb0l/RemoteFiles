#if os(iOS)
import XCTest
import Observation
import os
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
@testable import RemoteFilesCore
@testable import RemoteFilesUI

extension AppModel {
    /// Saves the library a test has put together in this window, and loads it as the next launch would.
    func saveAndLoad() async throws {
        _ = try await metadataStore.save(metadata)
        await load()
    }
}

/// A queue with one transfer, as the background coordinator sees it.
@MainActor private final class WatchedQueue: BackgroundTransferQueue {
    var isForeground = true
    private(set) var activeID: UUID?
    private var running: BackgroundTransferProgress?
    private var succeeded = false
    private(set) var interruptions: [String] = []
    let wording = (one: "transfer", doing: "transferring", all: "Transfers")
    private var size: UInt64?
    /// `id` is given for a row that is retried, which keeps its id.
    func start(_ id: UUID = UUID(), completed: UInt64, remaining: UInt64?) {
        activeID = id; size = remaining.map { completed + $0 }
        running = .init(title: "Uploading file", detail: "", completed: completed, total: size ?? max(completed, 1), remaining: remaining)
    }
    func progress(completed: UInt64) {
        running = .init(title: "Uploading file", detail: "", completed: completed, total: size ?? max(completed, 1),
                        remaining: size.map { $0 > completed ? $0 - completed : 0 })
    }
    func end(succeeded: Bool) { self.succeeded = succeeded; running = nil; activeID = nil }
    func runningTransfer(_ id: UUID) -> BackgroundTransferProgress? { id == activeID ? running : nil }
    func transferSucceeded(_ id: UUID) -> Bool { succeeded }
    var drain: () async -> Void = {}
    func interruptNow(reason: String) -> Task<Void, Never> {
        interruptions.append(reason); end(succeeded: false)
        return Task { await drain() }
    }
}

/// Stands in for the short time iOS gives an app as it leaves the screen and for the clock the coordinator
/// looks at a short transfer by, and records what is asked of iOS.
@MainActor private final class ShortTime {
    var held = UIBackgroundTaskIdentifier(rawValue: 41)
    private(set) var begun = 0
    private(set) var ended: [UIBackgroundTaskIdentifier] = []
    private(set) var asked: [UUID?] = []
    /// The short time taken and given back, in order.
    private(set) var log: [String] = []
    /// Run as the short time is given back, before the call returns.
    var onEnd: (() -> Void)?
    private(set) var expired: (@MainActor () -> Void)?
    func expire() { expired?() }

    /// How many times the coordinator has begun to wait for its next look.
    private(set) var waits = 0
    private let began = ContinuousClock.now
    private var elapsed = Duration.zero
    private let (looks, next) = AsyncStream<Void>.makeStream()

    /// The coordinator keeps this object: a look that was waiting when a test ended still reads its clock.
    func coordinator() -> BackgroundDownloadCoordinator {
        let coordinator = BackgroundDownloadCoordinator(wording: ("transfer", "transferring", "Transfers"))
        coordinator.beginShortTime = { _, expired in
            MainActor.assumeIsolated { self.begun += 1; self.log.append("taken"); self.expired = expired; return self.held }
        }
        coordinator.endShortTime = { id in MainActor.assumeIsolated { self.ended.append(id); self.log.append("given back"); self.onEnd?() } }
        coordinator.askedForTask = { id in MainActor.assumeIsolated { self.asked.append(id) } }
        coordinator.now = { self.began + self.elapsed }
        coordinator.pause = { _ in
            self.waits += 1
            var iterator = self.looks.makeAsyncIterator()
            guard await iterator.next() != nil else { throw CancellationError() }
            try Task.checkCancellation()
        }
        return coordinator
    }
    /// Waits until the coordinator is waiting for a look, as it is a moment after a short transfer starts.
    func waiting(_ count: Int) async -> Bool {
        for _ in 0..<400 where waits < count { try? await Task.sleep(for: .milliseconds(5)) }
        return waits >= count
    }
    /// Lets the look that is waited for happen, `seconds` later by the coordinator's clock. True if the
    /// coordinator then waits for another look, false if it has stopped looking.
    func look(after seconds: Double = 2) async -> Bool {
        let before = waits
        elapsed += .seconds(seconds)
        next.yield()
        for _ in 0..<60 where waits == before { try? await Task.sleep(for: .milliseconds(5)) }
        return waits > before
    }
}

/// A transport that keeps a session for each server and takes uploads, recording what the window asks of it.
private actor HostService: RemoteFileService, HostSessionClosing, RemoteFileSessionClosing, RemoteFileUploading {
    private(set) var closedHosts: [UUID] = []
    private(set) var listed: [String] = []
    private(set) var closes = 0, disconnects = 0
    private(set) var uploads: [(profile: ConnectionProfile, request: UploadRequest)] = []
    private(set) var waiting: [String] = []
    private var held: Set<String> = []
    func hold(_ name: String) { held.insert(name) }
    func release(_ name: String) { held.remove(name) }

    func closeSession(of connectionID: UUID) async { closedHosts.append(connectionID) }
    func closeSessionPreservingUnlockedIdentities() async { closes += 1 }
    func disconnect() async { disconnects += 1 }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        listed.append(path)
        guard held.contains(path) else { return .init(path: path, entries: []) }
        waiting.append(path)
        while held.contains(path) { try await Task.sleep(for: .milliseconds(5)) }
        return .init(path: path, entries: ["keep.txt", "other.txt"].map {
            RemoteEntry(name: $0, path: path + "/" + $0, kind: .file)
        })
    }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { Data() }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        .init(name: RemotePath.name(of: path), path: path, kind: .directory)
    }
    private var heldProgress: DownloadProgressHandler?
    private var failsNextDownload = false
    func failNextDownload() { failsNextDownload = true }
    func reportBytes() async { await heldProgress?(.init(receivedBytes: 3, totalBytes: 10)) }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int,
                      progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        if failsNextDownload { failsNextDownload = false; throw RemoteFileError.connectionEnded }
        heldProgress = progress
        defer { heldProgress = nil }
        waiting.append(path)
        while held.contains(path) { try await Task.sleep(for: .milliseconds(5)) }
        try Data(repeating: 1, count: 10).write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: 10)
    }
    func readSearchFile(profile: ConnectionProfile, path: String, canonicalRoot: String, limit: Int) async throws -> Data {
        guard canonicalRoot == profile.startingDirectory, RemotePath.parent(of: path) == canonicalRoot else {
            throw RemoteDocumentLinkError.outsideConnection
        }
        return Data(RemotePath.name(of: path).utf8.prefix(limit))
    }
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        uploads.append((profile, request))
        let version = try await source.describe()
        await started(version, 0)
        if held.contains(request.name) {
            heldProgress = progress
            defer { heldProgress = nil }
            waiting.append(request.name)
            while held.contains(request.name) { try await Task.sleep(for: .milliseconds(5)) }
        }
        try await source.send(from: 0, expecting: version) { _ in }
        return .init(name: request.name, path: request.directory + "/" + request.name, kind: .file, size: version.size)
    }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {}
}

@MainActor final class AppModelTransferTests: XCTestCase {
    private let first = ConnectionProfile(name: "Web", host: "web.invalid", username: "deploy", identityID: UUID(), startingDirectory: "/srv")
    private let second = ConnectionProfile(name: "Backup", host: "backup.invalid", username: "deploy", identityID: UUID(), startingDirectory: "/data")

    private func makeModel(_ service: any RemoteFileService, directory: URL? = nil) async throws -> AppModel {
        let directory = directory ?? temporaryURL()
        let model = try AppModel(directory: directory, fileService: service)
        await model.load()
        model.metadata.connections = [first, second]
        try await model.saveAndLoad()
        return model
    }
    func testCopyDisclosureNamesTheDeviceOnlyForRelays() {
        var copy = ManagedTransfer(id: UUID(), destination: first, directory: "/srv", filename: "a",
                                   source: .remote(profile: first, path: "/data/a", canonicalRoot: "/data"),
                                   expectedBytes: 10, conflict: .fail, state: .transferring, sentBytes: 3, nameTaken: false)
        XCTAssertNil(copy.copyRouteLabel(idiom: .phone))
        copy.copyRoute = .directOnServer
        XCTAssertEqual(copy.copyRouteLabel(idiom: .phone), "Copying directly on server")
        copy.state = .completed
        XCTAssertEqual(copy.copyRouteLabel(idiom: .pad), "Copied directly on server")
        copy.copyRoute = .relayedThroughDevice
        XCTAssertEqual(copy.copyRouteLabel(idiom: .phone), "Relayed through this iPhone")
        XCTAssertEqual(copy.copyRouteLabel(idiom: .pad), "Relayed through this iPad")
        copy.state = .transferring
        XCTAssertEqual(copy.copyRouteLabel(idiom: .pad), "Relaying through this iPad")
        copy.state = .paused
        XCTAssertNil(copy.copyRouteLabel(idiom: .phone))
    }

    func testTransferRowsFitSEWidthAndStackTelemetryAtAX5() async throws {
        let download = ManagedDownload(id: UUID(), profile: first, path: "/srv/a", canonicalRoot: nil,
                                       filename: "a", expectedBytes: 10_000_000, state: .downloading, receivedBytes: 3_000_000)
        let copy = ManagedTransfer(id: UUID(), destination: first, directory: "/srv", filename: "a",
                                   source: .remote(profile: first, path: "/data/a", canonicalRoot: "/data"),
                                   expectedBytes: 10_000_000, conflict: .fail, state: .transferring, sentBytes: 3_000_000,
                                   copyRoute: .relayedThroughDevice, nameTaken: false)
        for size in [DynamicTypeSize.large, .accessibility5] {
            for isCopy in [false, true] {
                let now = ContinuousClock.now
                var telemetry = TransferTelemetry(.init(totalBytes: 10_000_000), at: now - .seconds(3))
                for step in 1...3 {
                    telemetry.record(.init(receivedBytes: UInt64(step * 1_000_000), totalBytes: 10_000_000),
                                     at: now - .seconds(3 - step))
                }
                XCTAssertEqual(telemetry.snapshot(at: now).labels().count, 3)
                var layouts: [Text.LayoutKey.AnchoredLayout] = []
                let row = Group {
                    if isCopy {
                        TransferRow(item: copy, telemetry: telemetry, isActive: true, canRetry: true,
                                    pause: {}, cancel: {}, retry: { _ in }, remove: {})
                    } else {
                        DownloadRow(item: download, telemetry: telemetry, isActive: true, canRetry: true,
                                    save: {}, finish: {}, pause: {}, cancel: {}, retry: {}, remove: {})
                    }
                }
                .onPreferenceChange(Text.LayoutKey.self) { layouts = $0 }
                .padding(.horizontal, 20)
                .dynamicTypeSize(size)
                let window = try TestWindow.show(ScrollView { row }, width: 375, height: 667)
                defer { window.close() }
                // Name and progress, one disclosure for copies, and a separate line per metric at AX sizes.
                let minimum = 2 + (isCopy ? 1 : 0) + (size.isAccessibilitySize ? 3 : 1)
                try await waitUntil("transfer text at \(size), copy=\(isCopy), found \(layouts.count)") {
                    layouts.count >= minimum
                }
                XCTAssertFalse(layouts.contains { $0.layout.isTruncated })
            }
        }
    }

    func testRepeatedConnectionSuccessAndServiceCachesDoNotInvalidateViews() async throws {
        let model = try await makeModel(HostService())
        model.markConnected(first.id)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            XCTAssertEqual(model.connectionStates[first.id], "Connected")
        } onChange: { changes.withLock { $0 += 1 } }
        model.markConnected(first.id)
        model.noteConnected(first.id)
        XCTAssertEqual(changes.withLock { $0 }, 0)

        let resources = model.resources, exporter = model.originalExporter
        withObservationTracking {
            XCTAssertTrue(model.resources === resources)
            XCTAssertTrue(model.originalExporter === exporter)
        } onChange: { XCTFail("Replacing a private service cache must not invalidate the reader") }
        await model.disconnect()
        XCTAssertEqual(changes.withLock { $0 }, 1, "A real connection transition still invalidates")
        XCTAssertFalse(model.resources === resources)
        XCTAssertFalse(model.originalExporter === exporter)
    }

    func testToolbarVisibilityObservesTransitionsButNotUploadOrDownloadBytes() async throws {
        let service = HostService()
        let model = try await makeModel(service)
        let downloads = try XCTUnwrap(model.downloads), transfers = try XCTUnwrap(model.transfers)
        func observeVisibility() -> OSAllocatedUnfairLock<Bool> {
            let changed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                XCTAssertTrue(TransferStatusButton.isShown(model, whenListed: true))
                XCTAssertTrue(TransferStatusButton.isShown(model, whenListed: false))
            } onChange: { changed.withLock { $0 = true } }
            return changed
        }
        XCTAssertFalse(TransferStatusButton.isShown(model, whenListed: true))
        await service.hold("/srv/in.txt")
        try downloads.enqueue(profile: first, entry: .init(name: "in.txt", path: "/srv/in.txt", kind: .file, size: 10), service: service)
        try await waitUntil { await service.waiting.contains("/srv/in.txt") }
        let downloading = observeVisibility()
        await service.reportBytes()
        XCTAssertEqual(downloads.items.first?.receivedBytes, 3)
        XCTAssertFalse(downloading.withLock { $0 })
        await service.release("/srv/in.txt")
        try await waitUntil { downloads.activeID == nil }
        XCTAssertTrue(downloading.withLock { $0 })
        XCTAssertFalse(TransferStatusButton.isShown(model, whenListed: true))

        await service.hold("out.txt")
        await model.enqueueUploads([try file("out.txt")], to: first, directory: "/srv")
        try await waitUntil { await service.waiting.contains("out.txt") }
        let uploading = observeVisibility()
        await service.reportBytes()
        XCTAssertEqual(transfers.items.first?.sentBytes, 3)
        XCTAssertFalse(uploading.withLock { $0 })
        await transfers.interrupt(reason: "Stopped")
        XCTAssertTrue(uploading.withLock { $0 })
        XCTAssertTrue(TransferStatusButton.isShown(model, whenListed: false), "An unseen interruption needs attention")
        model.transferProblemsSeen()
        XCTAssertFalse(TransferStatusButton.isShown(model, whenListed: false))
        XCTAssertTrue(TransferStatusButton.isShown(model, whenListed: true))
        transfers.removeAll()
        XCTAssertFalse(TransferStatusButton.isShown(model, whenListed: true))
    }

    func testRemovingAnIndexInAnotherWindowClearsSavedContentsWithoutALiveWalk() async throws {
        let directory = temporaryURL(), service = HostService(), profile = first
        let model = try await makeModel(service, directory: directory)
        let other = try await makeModel(HostService(), directory: directory)
        let root = "/srv"
        let store = await model.searchIndexStore()
        let document = SearchIndexDocument(entry: .init(name: "notes.txt", path: "/srv/notes.txt", kind: .file),
                                            segments: [.init(text: "saved only")])
        let index = SearchIndexSnapshot(documents: [document], includeHidden: false, extraction: .init(), isPartial: false)
        try await store.save(index, profile: profile, root: root)
        model.routes = [.folder(profile.id, root)]
        let window = try TestWindow.show(NavigationStack {
            FolderView(model: model, profile: profile, requestedPath: root)
        })
        defer { window.close() }
        try await waitUntil("the folder search bar") {
            model.cachedListing(profile.id, path: root) != nil && !window.views(UISearchBar.self).isEmpty
        }
        let bar = try XCTUnwrap(window.views(UISearchBar.self).first)
        bar.searchTextField.becomeFirstResponder()
        try await waitUntil("the Contents scope") { bar.scopeButtonTitles?.contains("Contents") == true }
        let indexOfContents = try XCTUnwrap(bar.scopeButtonTitles?.firstIndex(of: "Contents"))
        bar.selectedScopeButtonIndex = indexOfContents
        bar.delegate?.searchBar?(bar, selectedScopeButtonIndexDidChange: indexOfContents)
        func enter(_ query: String) {
            bar.text = query
            bar.delegate?.searchBar?(bar, textDidChange: query)
        }
        func shows(_ count: Int) -> Bool {
            window.views(UICollectionView.self).contains { self.rows($0) == count }
        }
        enter("saved")
        try await waitUntil("the summary and one saved result") { shows(2) }
        try await other.searchIndexStore().remove(profile: profile, root: root)
        try await waitUntil("the unavailable message without a result") { shows(1) && !shows(2) }
        enter("only")
        XCTAssertTrue(shows(1)); XCTAssertFalse(shows(2))
        // A rebuild in that window should restore the local query, too.
        let second = SearchIndexDocument(entry: .init(name: "new.txt", path: "/srv/new.txt", kind: .file),
                                         segments: [.init(text: "only the new snapshot")])
        let replacement = SearchIndexSnapshot(createdAt: index.createdAt, documents: [document, second],
                                              includeHidden: false, extraction: .init(), isPartial: false)
        try await other.searchIndexStore().save(replacement, profile: profile, root: root)
        try await waitUntil("the restored query and both new snapshot results") { shows(3) }
        let listed = await service.listed
        XCTAssertEqual(listed, [root], "Only the initial folder should have been opened")
        XCTAssertEqual(bar.text, "only")
    }

    private struct FolderCommandsProbe: View {
        @FocusedValue(\.folderCommands) var commands
        let record: (FolderCommandActions?) -> Void
        var body: some View {
            Color.clear.onChange(of: commands, initial: true) { _, value in record(value) }
        }
    }

    private func heldReveal(record: @escaping (FolderCommandActions?) -> Void = { _ in }) async throws
        -> (HostService, AppModel, UIWindow, UISearchBar) {
        let service = HostService(), model = try await makeModel(service)
        let profile = first
        await service.hold("/srv")
        let entry = RemoteEntry(name: "other.txt", path: "/srv/other.txt", kind: .file, canonicalRoot: "/srv")
        model.routes = [.folder(profile.id, "/srv"), .file(profile.id, entry)]
        model.reveal(profile, entry: entry)
        let window = try TestWindow.show(NavigationStack {
            FolderView(model: model, profile: profile, requestedPath: "/srv")
        }.background { FolderCommandsProbe(record: record) })
        addTeardownBlock { @MainActor in window.close() }
        try await waitUntil("the first uncached request") { await service.waiting.contains("/srv") }
        try await waitUntil("the folder search bar") {
            !window.views(UISearchBar.self).isEmpty
        }
        let bar = try XCTUnwrap(window.views(UISearchBar.self).first)
        XCTAssertNil(model.revealRequest, "The pending reveal belongs to this folder before its rows arrive")
        return (service, model, window, bar)
    }

    func testTypingWhileShowInFolderWaitsForAListingKeepsTheNewFilter() async throws {
        let (service, model, window, bar) = try await heldReveal()
        let profile = first
        bar.text = "keep"
        bar.delegate?.searchBar?(bar, textDidChange: "keep")
        await service.release("/srv")
        try await waitUntil("the filtered remote listing") {
            model.cachedListing(profile.id, path: "/srv") != nil &&
                window.views(UICollectionView.self).contains { self.rows($0) == 1 }
        }
        XCTAssertEqual(bar.text, "keep")
    }

    func testUneditedShowInFolderSelectsTheRequestedRowAfterTheListingArrives() async throws {
        var commands: FolderCommandActions?
        let (service, model, window, _) = try await heldReveal { commands = $0 }
        await service.release("/srv")
        try await waitUntil("the revealed row to accept Return") {
            commands?.openSelection != nil && window.views(UICollectionView.self).contains { self.rows($0) == 2 }
        }
        try XCTUnwrap(commands?.openSelection)()
        XCTAssertEqual(model.routes.last, .file(first.id, .init(name: "other.txt", path: "/srv/other.txt", kind: .file)))
    }

    func testClearingANewFilterDoesNotReselectThePendingReveal() async throws {
        var commands: FolderCommandActions?
        let (service, model, window, bar) = try await heldReveal { commands = $0 }
        for value in ["keep", ""] {
            bar.text = value
            bar.delegate?.searchBar?(bar, textDidChange: value)
        }
        await service.release("/srv")
        try await waitUntil("both rows and the folder’s keyboard commands") {
            commands?.moveSelection != nil && window.views(UICollectionView.self).contains { self.rows($0) == 2 }
        }
        XCTAssertEqual(bar.text, "")
        XCTAssertNil(commands?.openSelection, "Clearing a new filter must not select either row")
        try XCTUnwrap(commands?.moveSelection)(1)
        try await waitUntil("a selection after pressing Down") { commands?.openSelection != nil }
        try XCTUnwrap(commands?.openSelection)()
        XCTAssertEqual(model.routes.last, .file(first.id, .init(name: "keep.txt", path: "/srv/keep.txt", kind: .file)))
    }

    func testQuickOpenDefaultsOnlyToAnActiveOrSoleSavedConnection() {
        XCTAssertEqual(QuickOpenView.defaultServer(active: second.id, connections: [first, second]), second.id)
        XCTAssertEqual(QuickOpenView.defaultServer(active: nil, connections: [first]), first.id)
        XCTAssertNil(QuickOpenView.defaultServer(active: nil, connections: [first, second]))
        XCTAssertNil(QuickOpenView.defaultServer(active: UUID(), connections: [first, second]))
        XCTAssertNil(QuickOpenView.defaultServer(active: second.id, connections: []))
    }

    func testCopyPickerOffersAncestorsThroughRootAndCountsFiles() {
        XCTAssertEqual(TransferDestinationPicker.ancestors(of: "/srv/app").map(\.path), ["/srv", "/"])
        XCTAssertTrue(TransferDestinationPicker.ancestors(of: "/").isEmpty)
        XCTAssertTrue(TransferDestinationPicker.ancestors(of: ".").isEmpty)
        for held in [true, false] {
            XCTAssertTrue(TransferDestinationPicker.guidance(count: 1, holdsSource: held).contains("the file "))
            XCTAssertTrue(TransferDestinationPicker.guidance(count: 2, holdsSource: held).contains("files"))
        }
    }

    // Install the probe inside the sheet. A style on the presenting view doesn't cross that boundary.
    private struct MeasureButtons: ButtonStyle {
        let record: (UUID, ButtonRole?, CGRect) -> Void
        struct Label: View {
            let configuration: ButtonStyleConfiguration
            let record: (UUID, ButtonRole?, CGRect) -> Void
            @State private var id = UUID()
            var body: some View {
                configuration.label.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    record(id, configuration.role, $0)
                }
            }
        }
        func makeBody(configuration: Configuration) -> some View {
            Label(configuration: configuration, record: record)
        }
    }

    func testPromptButtonsStayVisibleAtAX5() async throws {
        let names = ["a", "b", "c"].map { $0 + String(repeating: "W", count: 250) + ".txt" }
        for count in [1, 3, 0] {
            var buttons: [UUID: (ButtonRole?, CGRect)] = [:]
            var checked: String?
            let question: AnyView
            if count == 0 {
                let item = RemoteEntry(name: names[0], path: "/" + names[0], kind: .file)
                question = AnyView(RenamePrompt.Question(target: item, taken: { checked = $0; return true },
                                                         confirm: { _ in }, cancel: {}))
            } else {
                let prompt = TransferConflictPrompt(names: Array(names.prefix(count)), total: count + 1, resolve: { _ in }, cancel: {})
                question = AnyView(TransferConflictDialog.Question(prompt: prompt, answer: { $0() }))
            }
            let root = UIViewController()
            let window = try TestWindow.show(root, width: 375, height: 667)
            defer { window.close() }
            window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            let sheet = UIHostingController(rootView: question
                .buttonStyle(MeasureButtons { buttons[$0] = ($1, $2) })
                .dynamicTypeSize(.accessibility5))
            sheet.modalPresentationStyle = .pageSheet
            await withCheckedContinuation { continuation in
                root.present(sheet, animated: false) { continuation.resume() }
            }
            try await waitUntil("the presented question and its actions") {
                sheet.view.window != nil && buttons.count == (count == 0 ? 2 : 4)
            }
            let scroll = try XCTUnwrap(sheet.view.views(UIScrollView.self).first)
            if count == 0 {
                let field = try XCTUnwrap(sheet.view.views(UITextField.self).first)
                XCTAssertEqual(field.text, names[0])
                try await waitUntil("the focused rename field and software keyboard") {
                    field.isFirstResponder && sheet.view.keyboardLayoutGuide.layoutFrame.height > 100
                }
                field.text = names[1]
                field.sendActions(for: .editingChanged)
                try await waitUntil("the name-taken warning above the keyboard") {
                    checked == names[1] && scroll.contentSize.height > scroll.bounds.height
                }
            }
            let frames = buttons.values.map { $0.1 }.sorted { $0.minY < $1.minY }
            XCTAssertTrue(buttons.values.contains { $0.0 == .cancel })
            XCTAssertEqual(buttons.values.contains { $0.0 == .destructive }, count > 0)
            XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
            XCTAssertGreaterThan(scroll.bounds.height, 44)
            // SwiftUI's global frames are in window coordinates. Convert UIKit's local rectangles once.
            let keyboard = sheet.view.convert(sheet.view.keyboardLayoutGuide.layoutFrame, to: window)
            let visible = sheet.view.convert(sheet.view.bounds, to: window).intersection(window.bounds)
            var bottom = scroll.convert(scroll.bounds, to: window).maxY
            if count == 0 {
                let field = try XCTUnwrap(sheet.view.views(UITextField.self).first)
                let frame = field.convert(field.bounds, to: window)
                XCTAssertTrue(visible.contains(frame))
                XCTAssertGreaterThanOrEqual(frame.minY, bottom)
                bottom = frame.maxY
            }
            print("AX5 prompt with \(count) conflicts, visible \(visible), keyboard \(keyboard), buttons \(frames)")
            for frame in frames {
                XCTAssertGreaterThanOrEqual(frame.minY, bottom)
                XCTAssertGreaterThanOrEqual(frame.height, 44)
                XCTAssertTrue(visible.contains(frame), "\(frame) outside \(visible)")
                XCTAssertLessThanOrEqual(frame.maxY, keyboard.minY)
                let hit = try XCTUnwrap(window.hitTest(CGPoint(x: frame.midX, y: frame.midY), with: nil))
                XCTAssertTrue(hit.isDescendant(of: sheet.view))
                bottom = frame.maxY
            }
            await withCheckedContinuation { continuation in
                sheet.dismiss(animated: false) { continuation.resume() }
            }
        }
    }

    func testPromptPresentationChoosesSheetsOnlyAtAccessibilitySizes() async throws {
        struct Presenter: View {
            let name: String
            let rename: Bool
            @State private var entry: RemoteEntry?
            @State private var prompt: TransferConflictPrompt?
            var body: some View {
                Color.clear
                    .renamePrompt($entry, taken: { _ in true }, rename: { _, _ in })
                    .transferConflictDialog($prompt)
                    .onAppear {
                        if rename { entry = .init(name: name, path: "/" + name, kind: .file) }
                        else { prompt = .init(names: [name], total: 2, resolve: { _ in }, cancel: {}) }
                    }
            }
        }
        let name = String(repeating: "W", count: 251) + ".txt"
        for size in [DynamicTypeSize.large, .accessibility5] {
            for rename in [false, true] {
                let host = UIHostingController(rootView: Presenter(name: name, rename: rename).dynamicTypeSize(size))
                let window = try TestWindow.show(host, width: 375, height: 667)
                defer { window.close() }
                window.traitOverrides.preferredContentSizeCategory = size.isAccessibilitySize ? .accessibilityExtraExtraExtraLarge : .large
                try await waitUntil("the prompt to finish presenting") {
                    guard let presented = host.presentedViewController else { return false }
                    return presented.view.window != nil && !presented.isBeingPresented && presented.transitionCoordinator == nil
                }
                let presented = try XCTUnwrap(host.presentedViewController)
                if size.isAccessibilitySize {
                    XCTAssertFalse(presented is UIAlertController)
                    XCTAssertFalse(presented.view.views(UIScrollView.self).isEmpty)
                    if rename {
                        let field = try XCTUnwrap(presented.view.views(UITextField.self).first)
                        try await waitUntil("the full name with the stem selected") {
                            guard field.isFirstResponder, let selection = field.selectedTextRange else { return false }
                            return field.text == name && field.text(in: selection) == String(name.dropLast(4))
                        }
                    }
                } else {
                    let alert = try XCTUnwrap(presented as? UIAlertController)
                    XCTAssertEqual(alert.actions.compactMap(\.title), rename ? ["Rename", "Cancel"] : ["Replace", "Keep Both", "Skip This File", "Cancel"])
                    if rename { XCTAssertEqual(alert.textFields?.first?.text, name) }
                }
                await withCheckedContinuation { continuation in
                    presented.dismiss(animated: false) { continuation.resume() }
                }
            }
        }
    }

    func testFolderPromptsKeepTheirAnswersInReachAtAX5() async throws {
        let long = Array(repeating: "Every word of this has to be readable.", count: 12).joined(separator: " ")
        let few = ["Cancel Transfer"], many = ["Delete Connection and Its Downloads", "Delete Connection and Keep Downloads"]
        for (titles, pinned) in [(few, true), (many, false)] {
            var buttons: [UUID: (ButtonRole?, CGRect)] = [:]
            let answers = titles.map { PromptAnswer(title: $0, role: .destructive) } + [PromptAnswer(title: "Cancel", role: .cancel)]
            let host = UIHostingController(rootView: PromptQuestion(title: "Cancel “" + String(repeating: "W", count: 251) + "”?",
                                                                    message: long, answers: answers, choose: { _ in })
                .buttonStyle(MeasureButtons { buttons[$0] = ($1, $2) })
                .dynamicTypeSize(.accessibility5))
            let window = try TestWindow.show(host, width: 375, height: 647)
            defer { window.close() }
            window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            try await waitUntil("the question and its answers") { buttons.count == answers.count }
            let scroll = try XCTUnwrap(host.view.views(UIScrollView.self).first)
            XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
            if !pinned {
                // These answers need most of the screen, so they come after the question in one scroll view.
                scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentSize.height - scroll.bounds.height), animated: false)
                try await waitUntil("the last answer") { buttons.values.contains { $0.0 == .cancel && $0.1.maxY <= window.bounds.maxY } }
            }
            let reachable = pinned ? Array(buttons.values) : buttons.values.filter { $0.0 == .cancel }
            for (_, frame) in reachable {
                XCTAssertGreaterThanOrEqual(frame.height, 44)
                XCTAssertTrue(window.bounds.contains(frame), "\(frame) outside \(window.bounds)")
            }
            if pinned { XCTAssertGreaterThanOrEqual(scroll.bounds.height, 120) }
        }
    }

    func testFolderPromptsAreSheetsOnlyAtAccessibilitySizes() async throws {
        struct Asked: Identifiable { let id = UUID() }
        struct Presenter: View {
            let asDialog: Bool
            @State private var asked: Asked?
            var body: some View {
                Color.clear
                    .prompt($asked, asDialog: asDialog, title: { _ in "Remove?" }, message: { _ in "It goes." }) { _ in
                        [PromptAnswer(title: "Remove", role: .destructive), PromptAnswer(title: "Cancel", role: .cancel)]
                    }
                    .onAppear { asked = Asked() }
            }
        }
        for size in [DynamicTypeSize.large, .accessibility1] {
            for asDialog in [false, true] {
                let host = UIHostingController(rootView: Presenter(asDialog: asDialog).dynamicTypeSize(size))
                let window = try TestWindow.show(host, width: 375, height: 667)
                defer { window.close() }
                try await waitUntil("the prompt to finish presenting") {
                    guard let presented = host.presentedViewController else { return false }
                    return presented.view.window != nil && !presented.isBeingPresented && presented.transitionCoordinator == nil
                }
                let presented = try XCTUnwrap(host.presentedViewController)
                if size.isAccessibilitySize {
                    XCTAssertFalse(presented is UIAlertController)
                    XCTAssertFalse(presented.view.views(UIScrollView.self).isEmpty)
                } else {
                    let alert = try XCTUnwrap(presented as? UIAlertController)
                    XCTAssertEqual(alert.preferredStyle, asDialog ? .actionSheet : .alert)
                    XCTAssertEqual(alert.actions.compactMap(\.title), ["Remove", "Cancel"])
                    XCTAssertEqual(alert.actions.map(\.style), [.destructive, .cancel])
                }
                await withCheckedContinuation { continuation in presented.dismiss(animated: false) { continuation.resume() } }
            }
        }
    }

    @Observable final class PromptState {
        struct Asked: Identifiable { let id = UUID() }
        var asked: Asked?
        var size = DynamicTypeSize.accessibility1
        @ObservationIgnored var ran: [String] = []
    }

    private struct PromptPresenter: View {
        @Bindable var state: PromptState
        let asDialog: Bool
        var onAnswer: () -> Void = {}
        var body: some View {
            Color.clear
                .prompt($state.asked, asDialog: asDialog, title: { _ in "Remove?" }, message: { _ in "It goes." }) { _ in
                    [PromptAnswer(title: "Remove", role: .destructive) { state.ran.append("Remove"); onAnswer() },
                     PromptAnswer(title: "Cancel", role: .cancel) { state.ran.append("Cancel"); onAnswer() }]
                }
                .dynamicTypeSize(state.size)
        }
    }

    private func presentedPrompt(_ host: UIViewController, sheet: Bool) async throws -> UIViewController {
        try await waitUntil(sheet ? "the sheet" : "the alert") {
            guard let presented = host.presentedViewController, (presented is UIAlertController) != sheet else { return false }
            return presented.view.window != nil && !presented.isBeingPresented && !presented.isBeingDismissed
                && presented.transitionCoordinator == nil
        }
        return try XCTUnwrap(host.presentedViewController)
    }

    func testAPromptSheetRunsOnlyItsFirstAnswerOnceItHasGone() async throws {
        try describeViews()
        let state = PromptState()
        var showing: [Bool] = []
        weak var root: UIViewController?
        let host = UIHostingController(rootView: PromptPresenter(state: state, asDialog: false) {
            showing.append(root?.presentedViewController != nil)
        })
        root = host
        let window = try TestWindow.show(host, width: 375, height: 667)
        defer { window.close() }

        for (taps, expected) in [(["Remove"], ["Remove"]), (["Cancel", "Remove"], ["Cancel"])] {
            state.ran = []
            state.asked = .init()
            let sheet = try await presentedPrompt(host, sheet: true)
            let buttons = try taps.map { title in
                try XCTUnwrap(sheet.view.spoken.first { $0.accessibilityLabel == title }, "No \(title)")
            }
            for button in buttons { XCTAssertTrue(button.accessibilityActivate()) }
            XCTAssertEqual(state.ran, [], "An answer must wait for its sheet to close")
            try await waitUntil("the answer") { !state.ran.isEmpty && host.presentedViewController == nil }
            XCTAssertEqual(state.ran, expected)
        }
        XCTAssertEqual(showing, [false, false])

        state.ran = []
        state.asked = .init()
        let sheet = try await presentedPrompt(host, sheet: true)
        sheet.dismiss(animated: true)
        try await waitUntil("the sheet to close") { host.presentedViewController == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.ran, [], "Closing the sheet without an answer runs nothing")
    }

    func testAnOpenPromptSurvivesATextSizeChange() async throws {
        for asDialog in [false, true] {
            let state = PromptState()
            let host = UIHostingController(rootView: PromptPresenter(state: state, asDialog: asDialog))
            let window = try TestWindow.show(host, width: 375, height: 667)
            defer { window.close() }
            for (size, other) in [(DynamicTypeSize.large, DynamicTypeSize.accessibility1), (.accessibility1, .large), (.large, .accessibility1)] {
                state.size = size
                state.asked = .init()
                let prompt = try await presentedPrompt(host, sheet: size.isAccessibilitySize)
                state.size = other
                try await Task.sleep(for: .milliseconds(700))
                XCTAssertNotNil(state.asked, "The question went away")
                XCTAssertTrue(host.presentedViewController === prompt, "The prompt was replaced")
                XCTAssertEqual(state.ran, [])
                state.asked = nil
                try await waitUntil("the prompt to close", within: .seconds(10)) { host.presentedViewController == nil }
            }
        }
    }

    func testLongRenameAndSingleConflictPromptsBoundOnlyTheDisplayedName() {
        let name = "backup-\u{202E}" + String(repeating: "x", count: 236) + "ab.tar.gz"
        XCTAssertEqual(name.utf8.count, 255)
        let prompt = TransferConflictPrompt(names: [name], total: 2, resolve: { _ in }, cancel: {})
        for size in [DynamicTypeSize.large, .accessibility5] {
            let display = RemotePath.compactDisplayName(name, maxCharacters: size.isAccessibilitySize ? 16 : 24)
            let title = prompt.title(at: size)
            XCTAssertTrue(title.contains("“\(display)”"))
            XCTAssertLessThanOrEqual(title.count, size.isAccessibilitySize ? 34 : 52)
            XCTAssertFalse(RemotePath.hasDirectionControl(title))
            XCTAssertFalse(prompt.message(at: size).contains(display))
            XCTAssertEqual(RenamePrompt.message(for: name, taken: false, at: size), "Enter a new name for “\(display)”.")
            XCTAssertEqual(RenamePrompt.message(for: name, taken: true, at: size), "“\(display)” is already in this folder.")
        }
        XCTAssertEqual(Array(prompt.names[0].utf8), Array(name.utf8))
    }

    func testBatchConflictPromptsBoundExamplesAndKeepTheDecisionVisibleInTheText() {
        let names = ["a", "b", "c"].map { $0 + String(repeating: "x", count: 250) + ".pdf" }
        var prompt = TransferConflictPrompt(names: names, total: 4, resolve: { _ in }, cancel: {})
        XCTAssertEqual(prompt.title(at: .large), "3 of these files are already in this folder")
        let regular = prompt.message(at: .large)
        for name in names { XCTAssertTrue(regular.contains(RemotePath.compactDisplayName(name, maxCharacters: 20))) }
        XCTAssertLessThanOrEqual(regular.count, 140)
        let large = prompt.message(at: .accessibility5)
        XCTAssertTrue(large.hasPrefix(RemotePath.compactDisplayName(names[0], maxCharacters: 16) + " and 2 more. "))
        XCTAssertTrue(large.contains("Replace overwrites"))
        XCTAssertTrue(large.contains("Keep Both"))
        XCTAssertLessThanOrEqual(large.count, 105)

        prompt.moving = true
        XCTAssertTrue(prompt.message(at: .accessibility5).contains("files or symbolic links"))
        prompt.canReplace = false
        XCTAssertEqual(prompt.title(at: .accessibility5), "3 items already exist")
        let move = prompt.message(at: .accessibility5)
        XCTAssertTrue(move.contains("Keep Both"))
        XCTAssertFalse(move.contains("Replace overwrites"))
        XCTAssertLessThanOrEqual(move.count, 105)
    }

    func testRevealingQuickOpenAndLinkedFilesRespectsBothRoots() async throws {
        let model = try await makeModel(HostService())
        let file = RemoteEntry(name: "note", path: "/srv/sub/note", kind: .file)
        model.quickOpen(.file(first.id, file))
        let selection = model.workspaceSelection
        model.reveal(first, entry: file)
        XCTAssertEqual(model.routes, [.folder(first.id, "/srv/sub")])
        XCTAssertNotEqual(model.workspaceSelection, selection)
        XCTAssertEqual(model.takeRevealRequest(on: first.id, directory: "/srv/sub"), RemotePathKey(file.path))
        XCTAssertTrue(model.canReveal(first, entry: .init(name: "note", path: file.path, kind: .file, navigationRoot: "/srv")))
        for bad in [RemoteEntry(name: "note", path: "/srv-other/note", kind: .file, navigationRoot: "/srv"),
                    RemoteEntry(name: "note", path: "/srv/../note", kind: .file, navigationRoot: "/srv"),
                    RemoteEntry(name: "note", path: "/srv/note", kind: .file, canonicalRoot: "/srv/sub")] {
            model.reveal(first, entry: bad)
            XCTAssertNil(model.revealRequest)
        }
    }

    func testRemovingAStaleFavouriteNeverTogglesItBackOn() async throws {
        let model = try await makeModel(HostService())
        let stale = SavedLocation(connectionID: UUID(), path: "/gone", name: "gone")
        let other = SavedLocation(connectionID: first.id, path: "/gone", name: "gone")
        model.metadata.favourites = [stale, other]
        try await model.saveAndLoad()
        await model.removeFavourite(stale)
        await model.removeFavourite(stale)
        XCTAssertEqual(model.metadata.favourites, [other])
    }

    func testRevealRequestIsConsumedByTheRightFolderEvenIfTheFileHasDisappeared() async throws {
        let model = try await makeModel(HostService())
        let entry = RemoteEntry(name: "gone.txt", path: "/srv/gone.txt", kind: .file, canonicalRoot: "/srv")
        model.routes = [.folder(first.id, "/srv"), .file(first.id, entry)]
        model.reveal(first, entry: entry)
        XCTAssertEqual(model.routes, [.folder(first.id, "/srv")])
        XCTAssertNil(model.takeRevealRequest(on: second.id, directory: "/srv"))
        XCTAssertNil(model.takeRevealRequest(on: first.id, directory: "/"))
        XCTAssertEqual(model.takeRevealRequest(on: first.id, directory: "/srv"), RemotePathKey(entry.path))
        XCTAssertNil(model.takeRevealRequest(on: first.id, directory: "/srv"),
                     "A later filter revision must not start the reveal again, even if no row matched")
    }

    private func connect(_ model: AppModel, _ profile: ConnectionProfile) {
        model.noteForegroundConnection(profile.id)
        model.connectionStates[profile.id] = "Connected"
    }
    private func file(_ name: String) throws -> URL {
        let folder = try temporaryFolder()
        let url = folder.appendingPathComponent(name)
        try Data("contents of \(name)".utf8).write(to: url)
        return url
    }

    func testOpeningAnotherServerKeepsTheFirstConnectedAndItsRowReturnsToItsPlace() async throws {
        let service = HostService()
        let model = try await makeModel(service)
        let report = RemoteEntry(name: "report.md", path: "/srv/logs/report.md", kind: .file)
        connect(model, first)
        let place: [AppModel.Route] = [.folder(first.id, "/srv"), .folder(first.id, "/srv/logs"), .file(first.id, report)]
        model.routes = place

        model.openFromLibrary(.folder(second.id, second.startingDirectory))
        XCTAssertEqual(model.routes, [.folder(second.id, "/data")])
        connect(model, second)
        XCTAssertEqual(model.connectionStates[first.id], "Connected", "Opening a second server leaves the first connected")
        var closed = await service.closedHosts
        XCTAssertEqual(closed, [])

        // The first server's row returns to the folder and file it was showing.
        model.routes.append(.folder(second.id, "/data/archive"))
        model.openFromLibrary(.folder(first.id, first.startingDirectory))
        XCTAssertEqual(model.routes, place)
        XCTAssertEqual(model.workspaceFile, .file(first.id, report))
        // Chosen again while it is on screen, it goes to its starting folder.
        model.openFromLibrary(.folder(first.id, first.startingDirectory))
        XCTAssertEqual(model.routes, [.folder(first.id, "/srv")])
        // And the second server is where it was left.
        model.openFromLibrary(.folder(second.id, second.startingDirectory))
        XCTAssertEqual(model.routes, [.folder(second.id, "/data"), .folder(second.id, "/data/archive")])
        // A favourite or recent file goes where it says, whatever was left on that server.
        model.openFromLibrary(.folder(first.id, "/srv/releases"))
        XCTAssertEqual(model.routes, [.folder(first.id, "/srv/releases")])
        // Quick Open explicitly chooses a path, even when it is a parked server's starting directory.
        model.quickOpen(.folder(second.id, second.startingDirectory))
        XCTAssertEqual(model.routes, [.folder(second.id, "/data")])
        model.quickOpen(.folder(second.id, "/data/new"))
        XCTAssertEqual(model.routes, [.folder(second.id, "/data"), .folder(second.id, "/data/new")])
        closed = await service.closedHosts
        XCTAssertEqual(closed, [])
    }

    /// Adding a server is how a second one comes to be open, so it must not close the first.
    func testAddingAConnectionLeavesConnectedServersConnectedAndEditingOneStillEndsEverySession() async throws {
        let service = HostService()
        let model = try await makeModel(service)
        connect(model, first)
        model.routes = [.folder(first.id, "/srv")]
        let revision = model.sessionRevision

        let third = ConnectionProfile(name: "Staging", host: "staging.invalid", username: "deploy", identityID: UUID(), startingDirectory: "/var")
        await model.saveConnection(third)
        XCTAssertEqual(model.metadata.connections.map(\.id), [first.id, second.id, third.id])
        XCTAssertEqual(model.connectionStates[first.id], "Connected")
        XCTAssertEqual(model.routes, [.folder(first.id, "/srv")])
        XCTAssertEqual(model.sessionRevision, revision, "The folder on screen has no reason to list itself again")
        var closes = await service.closes, disconnects = await service.disconnects
        XCTAssertEqual([closes, disconnects], [0, 0])

        // An edit may have changed the server, the account or the key: every session ends, as before.
        var edited = second; edited.host = "moved.invalid"
        await model.saveConnection(edited)
        XCTAssertNil(model.connectionStates[first.id])
        XCTAssertGreaterThan(model.sessionRevision, revision)
        closes = await service.closes; disconnects = await service.disconnects
        XCTAssertEqual(closes + disconnects, 1)
    }

    func testDisconnectStopsOnlyThatServersAutomaticIndexUpdate() async throws {
        let service = HostService(), model = try await makeModel(service)
        let store = await model.searchIndexStore()
        let snapshot = SearchIndexSnapshot(createdAt: Date().addingTimeInterval(-86400), documents: [],
                                           includeHidden: false, extraction: .init(), isPartial: false)
        for profile in [first, second] {
            connect(model, profile)
            let root = profile.startingDirectory
            try await store.save(snapshot, profile: profile, root: root)
            try await store.setUpdatesAutomatically(true, profile: profile, root: root)
            await service.hold(root)
            let started = await model.indexUpdates.updateIfDue(profile, root: root, model: model)
            XCTAssertTrue(started)
        }
        try await waitUntil { await service.waiting.count == 2 }
        await model.disconnect(first)
        XCTAssertFalse(model.indexUpdates.isUpdating(first, root: "/srv"))
        XCTAssertTrue(model.indexUpdates.isUpdating(second, root: "/data"))
        let restartedAfterDisconnect = await model.indexUpdates.updateIfDue(first, root: "/srv", model: model)
        XCTAssertFalse(restartedAfterDisconnect, "A disconnected server must not start an automatic index update")
        await service.release("/srv"); await service.release("/data")
        try await waitUntil { !model.indexUpdates.isUpdating(self.second, root: "/data") }
        let outcome = try XCTUnwrap(model.indexUpdates.outcome(second, root: "/data"))
        XCTAssertFalse(outcome.failed, outcome.message)
        let updated = try await store.load(profile: second, root: "/data")
        XCTAssertEqual(updated?.documents.count, 2)
        let cancelled = try await store.load(profile: first, root: "/srv")
        XCTAssertTrue(try XCTUnwrap(cancelled).documents.isEmpty)
    }

    func testPausingAnUploadReleasesBackgroundTimeAndResumeUsesTheWindow() async throws {
        let service = HostService(), model = try await makeModel(service)
        await service.hold("pause.txt")
        await model.enqueueUploads([try file("pause.txt")], to: first, directory: "/srv")
        try await waitUntil { await service.waiting == ["pause.txt"] }
        let queue = try XCTUnwrap(model.transfers)
        let id = try XCTUnwrap(queue.activeID)
        model.pauseTransfer(id)
        XCTAssertFalse(model.backgroundTransfers.canContinue)
        try await waitUntil { queue.activeID == nil }
        let paused = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(paused.state, .paused)
        await service.release("pause.txt")
        model.retryTransfer(paused)
        try await waitUntil { queue.activeID == nil }
        XCTAssertEqual(queue.items.first?.state, .completed)
        XCTAssertEqual(model.folderChangeCount(first.id, path: "/srv"), 1)
    }

    func testDisconnectingOneServerLeavesTheOthersAndTheLastOneDisconnectsEverything() async throws {
        let service = HostService()
        let model = try await makeModel(service)
        connect(model, first)
        model.routes = [.folder(first.id, "/srv")]
        model.openFromLibrary(.folder(second.id, second.startingDirectory))
        connect(model, second)

        await model.disconnect(first)
        var closed = await service.closedHosts, disconnects = await service.disconnects
        XCTAssertEqual(closed, [first.id])
        XCTAssertEqual(disconnects, 0, "The other server's session and keys are untouched")
        XCTAssertNil(model.connectionStates[first.id])
        XCTAssertEqual(model.connectionStates[second.id], "Connected")
        XCTAssertEqual(model.routes, [.folder(second.id, "/data")], "The server on screen stays where it is")
        // Its place went with its connection: the row opens its starting folder.
        model.openFromLibrary(.folder(first.id, first.startingDirectory))
        XCTAssertEqual(model.routes, [.folder(first.id, "/srv")])
        model.openFromLibrary(.folder(second.id, second.startingDirectory))

        // With nothing else connected, Disconnect is what it has always been.
        await model.disconnect(second)
        closed = await service.closedHosts; disconnects = await service.disconnects
        XCTAssertEqual(closed, [first.id])
        XCTAssertGreaterThanOrEqual(disconnects, 1)
        XCTAssertEqual(model.routes, [])
        XCTAssertTrue(model.connectionStates.isEmpty)
    }

    func testPastTheLimitTheServerUsedLongestAgoCloses() async throws {
        let service = HostService()
        let model = try await makeModel(service)
        let profiles = (0...AppModel.liveHostLimit).map {
            ConnectionProfile(name: "Server \($0)", host: "s\($0).invalid", username: "deploy", identityID: UUID())
        }
        for profile in profiles.dropLast() { connect(model, profile) }
        var closed = await service.closedHosts
        XCTAssertEqual(closed, [], "Up to the limit every server stays connected")
        // The first is used again, so the second is now the one used longest ago.
        connect(model, profiles[0])
        connect(model, profiles[AppModel.liveHostLimit])
        try await waitUntil { await service.closedHosts.count == 1 }
        closed = await service.closedHosts
        XCTAssertEqual(closed, [profiles[1].id])
        XCTAssertNil(model.connectionStates[profiles[1].id])
        XCTAssertEqual(model.connectionStates[profiles[0].id], "Connected")
    }

    /// Windows share the queue and each has its own folders. A file sent from one window arrives in a folder
    /// another may be showing, and that window must hear of it too.
    func testAFinishedTransferRefreshesItsFolderInEveryWindow() async throws {
        let service = HostService()
        let directory = temporaryURL()
        let window = try await makeModel(service, directory: directory)
        let beside = try await makeModel(service, directory: directory)
        XCTAssertTrue(window.transfers === beside.transfers)
        await window.enqueueUploads([try file("sent.txt")], to: first, directory: "/srv")
        try await waitUntil { window.transfers?.items.allSatisfy { $0.state == .completed } == true }
        XCTAssertEqual(window.folderChangeCount(first.id, path: "/srv"), 1)
        XCTAssertEqual(beside.folderChangeCount(first.id, path: "/srv"), 1)
        XCTAssertEqual(beside.folderChangeCount(first.id, path: "/data"), 0)
        XCTAssertEqual(beside.folderChangeCount(second.id, path: "/srv"), 0)
    }

    func testOutOfOrderUploadNoticesEndAtIdleEvenWhenTheLastRowPausesOrFails() async throws {
        for fail in [false, true] {
            let directory = temporaryURL()
            let service = OverlappingUploadFixture(failures: fail ? ["a.txt": RemoteFileError.timedOut] : [:])
            let window = try await makeModel(service, directory: directory)
            let beside = try await makeModel(service, directory: directory)
            let queue = try XCTUnwrap(window.transfers)
            XCTAssertTrue(queue === beside.transfers)
            func label(_ model: AppModel) -> String {
                TransferStatusButton.label(pending: queue.items.filter(\.isPending), problems: model.unseenTransferProblems,
                                           finished: model.transferNotice)
            }
            await window.enqueueUploads([try file("a.txt"), try file("b.txt")], to: first, directory: "/srv")
            await beside.enqueueUploads([try file("other.txt")], to: first, directory: "/srv")
            try await waitUntil { await service.waiting.count == 3 }
            let ids = queue.items.map(\.id)
            await service.release(Array(ids.dropFirst()))
            try await waitUntil { queue.items.map(\.state) == [.transferring, .completed, .completed] }
            XCTAssertNil(window.transferNotice)
            XCTAssertNil(beside.transferNotice)
            if fail { await service.release([ids[0]]) } else { window.pauseTransfer(ids[0]) }
            try await waitUntil { queue.activeID == nil }
            XCTAssertEqual(queue.items[0].state, fail ? .failed : .paused)
            if fail {
                XCTAssertEqual(label(window), "Transfers, one needs attention")
                window.transferProblemsSeen()
                beside.transferProblemsSeen()
            }
            XCTAssertEqual(label(window), "Transfers, Uploaded b.txt to srv")
            XCTAssertEqual(label(beside), "Transfers, Uploaded other.txt to srv")
            queue.removeAll(service: service)
            await window.enqueueUploads([try file("c.txt")], to: first, directory: "/srv")
            await service.releaseAll()
            try await waitUntil { queue.activeID == nil && queue.items.map(\.state) == [.completed] }
            XCTAssertEqual(window.transferNotice, "Uploaded c.txt to srv")
            XCTAssertEqual(label(window), "Transfers, Uploaded c.txt to srv")
        }
    }

    func testBatchCopyConflictsApplyOnlyToTheReviewedByteName() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: DemoRemoteFileService(delayNanoseconds: 0))
        await model.load()
        model.metadata.connections = [first, second]
        let names = ["café.txt", "cafe\u{301}.txt"]
        let entries = names.map { RemoteEntry(name: $0, path: "/srv/" + $0, kind: .file) }
        let existing = RemoteEntry(name: names[0], path: "/data/" + names[0], kind: .file)
        let folder = FolderListing(DirectorySnapshot(path: "/data", entries: [existing]))
        let taken = folder.copyConflicts(for: entries).map(RemotePathKey.init)
        XCTAssertEqual(taken, [RemotePathKey(names[0])])
        model.enqueueCopies(entries, from: first, to: second, directory: "/data", taken: Set(taken), answer: .replace)
        let transfers = try XCTUnwrap(model.transfers)
        XCTAssertEqual(transfers.items.map(\.conflict), [.replace, .fail])
        XCTAssertEqual(transfers.items.map { RemotePathKey($0.filename) }, names.map(RemotePathKey.init))
        XCTAssertNotEqual(TransferDestinationPicker.Place(connectionID: second.id, path: names[0]),
                          TransferDestinationPicker.Place(connectionID: second.id, path: names[1]))
        await transfers.interrupt(reason: "Reviewed policies recorded before sending")
    }

    func testSelectedDownloadsShareOneSaveAndReportOnlyRejectedFiles() async throws {
        let model = try await makeModel(HostService())
        let downloads = try XCTUnwrap(model.downloads)
        downloads.availableDeviceBytes = { _ in Int64(DownloadManager.reservedDeviceBytes + 1_024) }
        let write = downloads.writeList
        var saves = 0
        downloads.writeList = { bytes, url in saves += 1; try write(bytes, url) }
        model.enqueueDownloads(profile: first, entries: [
            .init(name: "one", path: "/srv/one", kind: .file, size: 1),
            .init(name: "folder", path: "/srv/folder", kind: .directory),
            .init(name: "huge", path: "/srv/huge", kind: .file, size: .max),
            .init(name: "two", path: "/srv/sub/two", kind: .file, size: 1, canonicalRoot: "/srv")
        ])
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(downloads.items.map(\.filename), ["one", "two"])
        XCTAssertEqual(downloads.items.map(\.canonicalRoot), ["/srv", "/srv"])
        XCTAssertEqual(model.downloadSlots, DownloadManager.maximumItems - 2)
        XCTAssertEqual(model.errorMessage, "1 couldn’t be queued.\nhuge — "
                       + OriginalFileExportError.tooLarge(DownloadManager.maximumFileBytes).localizedDescription)
        await downloads.interrupt(reason: "Stopped for the test.")
        XCTAssertEqual(downloads.items.map(\.state), [.interrupted, .interrupted])
    }

    /// Files copied together are saved together, and one that is refused holds back none of the others.
    func testFilesCopiedTogetherAreSavedOnceAndARefusedOneLeavesTheRestQueued() async throws {
        let model = try await makeModel(DemoRemoteFileService(delayNanoseconds: 0))
        let transfers = try XCTUnwrap(model.transfers)
        let saves = LockedCount(), write = transfers.writeList
        transfers.writeList = { bytes, url in saves.increment(); try write(bytes, url) }
        func entry(_ name: String, _ kind: RemoteEntry.Kind = .file, size: UInt64 = 1) -> RemoteEntry {
            RemoteEntry(name: name, path: "/srv/" + name, kind: kind, size: size)
        }
        func queue(_ entries: [RemoteEntry]) { model.enqueueCopies(entries, from: first, to: second, directory: "/data") }

        // None accepted: nothing is saved and nothing starts.
        queue([entry("folder", .directory), entry("huge.iso", size: .max)])
        XCTAssertEqual(saves.value, 0)
        XCTAssertTrue(transfers.items.isEmpty)
        XCTAssertNil(transfers.activeID)
        XCTAssertEqual(model.errorMessage, "“huge.iso” wasn’t queued. " + RemoteUploadError.tooLarge(TransferManager.maximumCopyBytes).localizedDescription)

        model.errorMessage = nil
        queue([entry("one.txt"), entry("folder", .directory), entry("tab\tname"), entry("two.txt"), entry("two.txt")])
        XCTAssertEqual(saves.value, 1)
        XCTAssertEqual(transfers.items.map(\.filename), ["one.txt", "two.txt", "two.txt"])
        XCTAssertEqual(transfers.items.map(\.conflict), [.fail, .fail, .keepBoth])
        XCTAssertEqual(transfers.items.map(\.state), [.transferring, .queued, .queued])
        XCTAssertEqual(model.errorMessage?.hasSuffix(RemoteUploadError.invalidName.localizedDescription), true)
        await transfers.interrupt(reason: "Stopped for the test.")

        // Of a list with room for two more, the first two are taken and the rest refused.
        queue((0..<TransferManager.maximumItems - 5).map { entry("fill \($0).txt") })
        await transfers.interrupt(reason: "Stopped for the test.")
        XCTAssertEqual(transfers.items.count, TransferManager.maximumItems - 2)
        let before = saves.value
        model.errorMessage = nil
        queue([entry("a.txt"), entry("b.txt"), entry("c.txt"), entry("d.txt")])
        XCTAssertEqual(saves.value, before + 1)
        XCTAssertEqual(transfers.items.suffix(2).map(\.filename), ["a.txt", "b.txt"])
        XCTAssertEqual(transfers.items.count, TransferManager.maximumItems)
        XCTAssertEqual(model.errorMessage, "“d.txt” wasn’t queued. " + TransferManagerError.queueFull.localizedDescription)
        await transfers.interrupt(reason: "Stopped for the test.")

        // Retry Failed Transfers, and removing the connection, are one save too.
        let interrupted = saves.value
        model.retryTransfers(transfers.items)
        XCTAssertEqual(saves.value, interrupted + 1)
        XCTAssertTrue(transfers.items.allSatisfy(\.isPending))
        await transfers.interrupt(reason: "Stopped for the test.")
        let stopped = saves.value
        await model.removeConnection(second)
        XCTAssertEqual(saves.value, stopped + 1)
        XCTAssertTrue(transfers.items.isEmpty)
    }

    func testUploadsLeaveOutOrAnswerTakenNamesAndAFinishedOneRefreshesItsFolder() async throws {
        let service = HostService()
        let model = try await makeModel(service)
        XCTAssertTrue(model.supportsTransfers)
        let kept = try file("kept.txt"), taken = try file("taken.txt")
        XCTAssertEqual(model.folderChangeCount(first.id, path: "/srv"), 0)
        // No answer for a taken name: that file is left out, and the rest are sent.
        await model.enqueueUploads([kept, taken], to: first, directory: "/srv", taken: ["taken.txt"], answer: nil)
        XCTAssertEqual(model.transfers?.items.map(\.filename), ["kept.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: taken.path), "A copy that isn't sent isn't kept")
        try await waitUntil { model.transfers?.items.allSatisfy { $0.state == .completed } == true }
        XCTAssertEqual(model.folderChangeCount(first.id, path: "/srv"), 1)
        XCTAssertEqual(model.transferNotice, "Uploaded kept.txt to srv")
        XCTAssertNil(model.sheet, "Starting an upload doesn't take the folder away")

        // An answer goes with the taken name only, and two files of one name are kept beside each other.
        let again = try file("taken.txt"), one = try file("same.txt"), two = try file("same.txt")
        await model.enqueueUploads([again, one, two], to: first, directory: "/srv", taken: ["taken.txt"], answer: .replace)
        try await waitUntil { model.transfers?.items.allSatisfy { $0.state == .completed } == true }
        let conflicts = await service.uploads.suffix(3).map(\.request.conflict)
        XCTAssertEqual(conflicts, [.replace, .fail, .keepBoth])
        XCTAssertEqual(model.folderChangeCount(first.id, path: "/srv"), 4)
        XCTAssertEqual(model.transferNotice, "Uploaded 3 files")

        // A file URL writes an accent apart from its letter. Replacing has to use the name the server has.
        let composed = "caf\u{E9}.txt"
        let accent = try file(composed)
        XCTAssertFalse(accent.lastPathComponent.utf8.elementsEqual(composed.utf8))
        await model.enqueueUploads([accent], to: first, directory: "/srv", taken: [composed], answer: .replace)
        try await waitUntil { model.transfers?.items.allSatisfy { $0.state == .completed } == true }
        let sent = await service.uploads.last?.request
        XCTAssertEqual(sent.map { Array($0.name.utf8) }, Array(composed.utf8))
        XCTAssertEqual(sent?.conflict, .replace)
        XCTAssertEqual(model.transfers?.items.count, 5)

        // A folder can hold both spellings. Only the one with the same bytes may be replaced, and when none
        // has them, nothing is.
        let apart = "cafe\u{301}.txt"
        for names in [[composed, apart], [apart, composed]] {
            let held = AppModel.heldName(for: accent, among: names)
            XCTAssertEqual(held.map { Array($0.utf8) }, Array(apart.utf8))
        }
        let marks = URL(fileURLWithPath: "/a\u{323}\u{302}.txt")
        XCTAssertNil(AppModel.heldName(for: marks, among: ["\u{1EAD}.txt", "\u{1EA1}\u{302}.txt"]))

        // Nothing is queued from the background, and what was offered is not kept.
        model.isForeground = false
        let late = try file("late.txt")
        await model.enqueueUploads([late], to: first, directory: "/srv")
        XCTAssertEqual(model.transfers?.items.count, 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.path))
    }

    /// A photo or video copied out of the library and never queued, as when the app is closed while it asks
    /// about a taken name, has no transfer to own it. The next launch removes it and nothing else.
    func testCopiesOfLibraryItemsLeftByAnEarlierRunAreRemoved() throws {
        let directory = try temporaryFolder()
        let abandoned = directory.appendingPathComponent(PickedLibraryFile.folderPrefix + UUID().uuidString)
        let other = directory.appendingPathComponent("something-else")
        for folder in [abandoned, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("video".utf8).write(to: folder.appendingPathComponent("IMG_0001.mov"))
        }
        PickedLibraryFile.removeAbandoned(in: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.appendingPathComponent("IMG_0001.mov").path))
    }

    /// What a drag from another app hands over: files are copied out under their own names while the
    /// provider's copy still exists, and a dragged link or piece of selected text is not taken for a file.
    func testDroppedFilesAreCopiedUnderTheirNamesAndLinksAndSelectedTextAreLeftOut() async throws {
        let sources = try temporaryFolder()
        let incoming = try temporaryFolder()
        let report = sources.appendingPathComponent("Quarterly report.pdf"), notes = sources.appendingPathComponent("notes.txt")
        let pdf = Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        try pdf.write(to: report); try Data("plain notes".utf8).write(to: notes)
        // A link dragged from a page can carry the page's title as its name and its address as text, and a
        // selection of styled text an archive of itself. Neither is a file, whatever else it offers.
        func offering(_ types: [UTType], named name: String?) -> NSItemProvider {
            let provider = NSItemProvider()
            for type in types {
                provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { done in
                    done(Data("https://example.com/page".utf8), nil); return nil
                }
            }
            provider.suggestedName = name
            return provider
        }
        // A file whose bytes never arrive, as one in iCloud that can't be fetched, and a folder.
        let unreadable = NSItemProvider()
        unreadable.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [], visibility: .all) { done in
            done(nil, false, CocoaError(.fileReadNoSuchFile)); return nil
        }
        unreadable.suggestedName = "Not here.pdf"
        let folder = sources.appendingPathComponent("A folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let providers = [try XCTUnwrap(NSItemProvider(contentsOf: report)), NSItemProvider(object: "some selected text" as NSString),
                         NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.com/page")) as NSURL),
                         offering([.url, .utf8PlainText], named: "Example page"),
                         offering([.webArchive, .flatRTFD, .html, .utf8PlainText], named: nil),
                         unreadable, try XCTUnwrap(NSItemProvider(contentsOf: folder)),
                         try XCTUnwrap(NSItemProvider(contentsOf: notes))]
        let dropped: (files: [URL], skipped: Int, unread: Int) = await withCheckedContinuation { continuation in
            UploadDrop.load(providers, into: incoming) { files, skipped, unread in continuation.resume(returning: (files, skipped, unread)) }
        }
        XCTAssertEqual(dropped.files.map(\.lastPathComponent), ["Quarterly report.pdf", "notes.txt"],
                       "In the order dropped, under their own names. Providers: \(providers.map { "\($0.registeredTypeIdentifiers) \($0.suggestedName ?? "-")" })")
        XCTAssertEqual(dropped.skipped, 5, "The selected text, the link, the named link, the styled selection and the folder")
        XCTAssertEqual(dropped.unread, 1, "The file that couldn't be read is not counted as something that wasn't a file")
        // What is handed over is a folder only if it is known to be one: something that can't be looked at
        // is a file that couldn't be read, and is not told that folders can't be uploaded.
        XCTAssertEqual(UploadDrop.isRegularFile(report), true)
        XCTAssertEqual(UploadDrop.isRegularFile(folder), false)
        XCTAssertNil(UploadDrop.isRegularFile(sources.appendingPathComponent("gone since.pdf")))
        XCTAssertNil(UploadDrop.message(skipped: 0, unread: 0))
        XCTAssertEqual(UploadDrop.message(skipped: 0, unread: 1), "One file couldn’t be read and wasn’t uploaded.")
        XCTAssertEqual(UploadDrop.message(skipped: 1, unread: 0), "One item wasn’t a file and wasn’t uploaded. Folders can’t be uploaded yet.")
        XCTAssertEqual(UploadDrop.message(skipped: 2, unread: 3),
                       "2 items weren’t files and weren’t uploaded. Folders can’t be uploaded yet. 3 files couldn’t be read and weren’t uploaded.")
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(dropped.files.first)), pdf)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(dropped.files.last)), Data("plain notes".utf8))
        XCTAssertTrue(dropped.files.allSatisfy { $0.path.hasPrefix(incoming.path) }, "Copies live in the queue's own folder")
        // The copies are the app's own to queue: the originals are untouched.
        XCTAssertEqual(try Data(contentsOf: report), pdf)
    }

    /// A drag from another app is taken by the list's own collection view, where a SwiftUI `onDrop` around
    /// the list was not offered it, and only while the folder can take an upload. It is taken as the list's
    /// drop delegate, in front of SwiftUI's: beside it, as a second drop interaction, it lost every drop made
    /// on a row to SwiftUI's refusal of one.
    func testAFoldersListTakesFilesDroppedOnItOnlyWhileTheFolderAccepts() async throws {
        var accepts = true, targeted: [Bool] = [], dropped: [NSItemProvider] = []
        let drop = FileDrop(accepts: { accepts }, targeted: { targeted.append($0) }) { dropped += $0 }
        let window = try TestWindow.show(List { Text("row") }.background(FileDropTarget(drop: drop)))
        defer { window.close() }
        var found: UICollectionView?
        try await waitUntil("the list's drop target") {
            found = window.views(UICollectionView.self).first { self.target(on: $0) != nil }
            return found != nil
        }
        let list = try XCTUnwrap(found), coordinator = try XCTUnwrap(target(on: list))
        XCTAssertTrue(list.interactions.filter { $0 is UIDropInteraction }.count == 1, "One drop interaction, the list's own: \(list.interactions)")
        let file = temporaryURL(extension: "bin")
        try Data([1, 2, 3]).write(to: file)
        let session = DropSession(items: [UIDragItem(itemProvider: try XCTUnwrap(NSItemProvider(contentsOf: file)))])

        XCTAssertTrue(coordinator.collectionView(list, canHandle: session))
        coordinator.collectionView(list, dropSessionDidEnter: session)
        // Over a row as over the space below the rows: the folder is where the file goes.
        for destination in [IndexPath(item: 0, section: 0), nil] {
            XCTAssertEqual(coordinator.collectionView(list, dropSessionDidUpdate: session, withDestinationIndexPath: destination).operation, .copy,
                           "Over \(destination.map { "row \($0.item)" } ?? "no row")")
        }
        XCTAssertEqual(targeted, [true], "The folder marks itself as the place the files will go")
        coordinator.collectionView(list, performDropWith: DropCoordinator(session: session))
        XCTAssertEqual(dropped.count, 1)
        XCTAssertEqual(targeted.last, false)

        // A folder that can't take an upload now, as while disconnecting, takes neither the drag nor a drop:
        // the list's own delegate answers, as it would have with no target here. SwiftUI's is stood in for,
        // so that what reaches it can be seen, and the target finds its way back in front of it.
        let own = OwnDelegate()
        list.dropDelegate = own
        try XCTUnwrap(coordinator.marker).listMayHaveChanged()
        XCTAssertTrue(target(on: list) === coordinator, "Put back in front of a delegate the list was given since")
        accepts = false
        XCTAssertFalse(coordinator.takes(session, on: list))
        XCTAssertTrue(coordinator.collectionView(list, canHandle: session))
        XCTAssertEqual(coordinator.collectionView(list, dropSessionDidUpdate: session, withDestinationIndexPath: nil).operation, .forbidden)
        coordinator.collectionView(list, performDropWith: DropCoordinator(session: session))
        XCTAssertEqual(own.asked, ["canHandle", "update", "perform"])
        XCTAssertEqual(dropped.count, 1)
        // And while it can, it answers itself and the list's own delegate hears nothing of the drop.
        accepts = true
        XCTAssertEqual(coordinator.collectionView(list, dropSessionDidUpdate: session, withDestinationIndexPath: IndexPath(item: 0, section: 0)).operation, .copy)
        XCTAssertEqual(own.asked, ["canHandle", "update", "perform"])

        // Once the view is taken down, a look for the list that was already waiting to run puts nothing back,
        // even with the marker still in the window; the list has its own delegate again, and the target that
        // answered for it takes nothing.
        let marker = try XCTUnwrap(coordinator.marker)
        FileDropTarget.dismantleUIView(marker, coordinator: coordinator)
        XCTAssertNotNil(marker.window)
        marker.listMayHaveChanged(); marker.didMoveToWindow()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(target(on: list))
        XCTAssertTrue(list.dropDelegate === own, "The list is left with the delegate it had")
        XCTAssertFalse(coordinator.takes(session, on: list))
        coordinator.collectionView(list, performDropWith: DropCoordinator(session: session))
        XCTAssertEqual(dropped.count, 1, "Nothing more than the one drop made while the view was up")
        XCTAssertEqual(own.asked, ["canHandle", "update", "perform"], "Nor is anything passed on by a target that has let go")
    }
    /// The drop target answering for a list, if one is.
    private func target(on list: UICollectionView) -> FileDropTarget.Coordinator? { list.dropDelegate as? FileDropTarget.Coordinator }
    private func rows(_ list: UICollectionView) -> Int { (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) } }

    /// A push or pop has two folders' lists in the same place for a moment. A drop target that took the other
    /// folder's list would send a file to a folder that isn't the one it was dropped on.
    func testADropTargetNeverTakesAListOnAnotherScreenAndAListItHasLeftTakesNothing() async throws {
        var dropped = 0
        let drop = FileDrop(accepts: { true }, targeted: { _ in }) { dropped += $0.count }
        // Two screens in the same place, as during a push: one with a list, one with only a drop target.
        let container = UIViewController()
        let alone = UIHostingController(rootView: Color.clear.background(FileDropTarget(drop: drop)))
        let other = UIHostingController(rootView: List { Text("another folder's row") })
        for child in [other, alone] {
            container.addChild(child); container.view.addSubview(child.view)
            child.view.frame = container.view.bounds; child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            child.didMove(toParent: container)
        }
        let window = try TestWindow.show(container)
        defer { window.close() }
        var marker: FileDropTarget.Marker?, list: UICollectionView?
        try await waitUntil("both screens to be laid out") {
            marker = alone.view.views(FileDropTarget.Marker.self).first { $0.bounds.width > 0 }
            list = other.view.views(UICollectionView.self).first { $0.bounds.width > 0 }
            return marker != nil && list != nil
        }
        let own = try XCTUnwrap(marker), foreign = try XCTUnwrap(list)
        XCTAssertTrue(foreign.superview?.convert(foreign.frame, to: window).contains(own.convert(own.bounds, to: window).insetBy(dx: 1, dy: 1)) == true,
                      "The other screen's list covers the marker, so only the screen boundary keeps them apart")
        own.listMayHaveChanged()
        XCTAssertNil(own.nearestList())
        XCTAssertNil(target(on: foreign))

        // Left answering for a list it is no longer behind, however that came about, it takes neither the
        // drag nor the drop, which go to the delegate that list had.
        let coordinator = try XCTUnwrap(own.coordinator)
        let listsOwn = OwnDelegate()
        foreign.dropDelegate = listsOwn
        coordinator.attach(to: foreign)
        XCTAssertTrue(target(on: foreign) === coordinator)
        let file = temporaryURL(extension: "bin")
        try Data([1]).write(to: file)
        let session = DropSession(items: [UIDragItem(itemProvider: try XCTUnwrap(NSItemProvider(contentsOf: file)))])
        XCTAssertFalse(coordinator.takes(session, on: foreign))
        XCTAssertEqual(coordinator.collectionView(foreign, dropSessionDidUpdate: session, withDestinationIndexPath: nil).operation, .forbidden)
        coordinator.collectionView(foreign, performDropWith: DropCoordinator(session: session))
        XCTAssertEqual(listsOwn.asked, ["update", "perform"])
        XCTAssertEqual(dropped, 0)

        // Were a second target ever behind the same list, neither passes on to the other, however often
        // each puts itself back in front: what neither takes reaches the list's own delegate once.
        let second = FileDropTarget.Coordinator()
        second.attach(to: foreign); coordinator.attach(to: foreign); second.attach(to: foreign); coordinator.attach(to: foreign)
        XCTAssertTrue(target(on: foreign) === coordinator)
        listsOwn.asked = []
        XCTAssertTrue(coordinator.collectionView(foreign, canHandle: session))
        XCTAssertTrue(second.collectionView(foreign, canHandle: session))
        XCTAssertEqual(listsOwn.asked, ["canHandle", "canHandle"])
        // Letting go in either order leaves the list with its own delegate.
        second.attach(to: nil)
        XCTAssertTrue(target(on: foreign) === coordinator, "One that isn't in front changes nothing by letting go")
        coordinator.attach(to: nil)
        XCTAssertTrue(foreign.dropDelegate === listsOwn)
        coordinator.attach(to: foreign); second.attach(to: foreign); coordinator.attach(to: nil); second.attach(to: nil)
        XCTAssertTrue(foreign.dropDelegate === listsOwn)
    }

    /// Through a real push and pop, each folder's list carries its own folder's drop target and no other.
    func testEachPushedFoldersListCarriesItsOwnDropTarget() async throws {
        var asked: String?, dropped: [String] = []
        func drop(_ name: String) -> FileDrop { FileDrop(accepts: { true }, targeted: { _ in asked = name }) { _ in dropped.append(name) } }
        let path = DropTargetPath()
        let window = try TestWindow.show(DropTargetStack(path: path, first: drop("first"), second: drop("second")))
        defer { window.close() }
        // Every drop target on every list in the window belongs to the folder that list shows.
        func checkOwnership() {
            for list in window.views(UICollectionView.self) {
                if let target = target(on: list) {
                    asked = nil; target.drop?.targeted(true)
                    XCTAssertEqual(asked, rows(list) == 3 ? "first" : "second", "A list of \(rows(list)) rows")
                }
            }
        }
        func visibleTarget(rows count: Int) -> (list: UICollectionView, coordinator: FileDropTarget.Coordinator)? {
            for list in window.views(UICollectionView.self) where rows(list) == count && list.window != nil {
                if let target = target(on: list) { return (list, target) }
            }
            return nil
        }
        try await waitUntil("the first folder's drop target") { visibleTarget(rows: 3) != nil }
        let firstScreen = try XCTUnwrap(visibleTarget(rows: 3)?.coordinator.marker?.screen)
        checkOwnership()

        path.pushed = true
        try await waitUntil("the pushed folder's drop target") { checkOwnership(); return visibleTarget(rows: 7) != nil }
        for _ in 0..<40 { checkOwnership(); try await Task.sleep(for: .milliseconds(25)) }
        let second = try XCTUnwrap(visibleTarget(rows: 7))
        XCTAssertFalse(try XCTUnwrap(second.coordinator.marker?.screen) === firstScreen, "A pushed folder is a screen of its own, which is what bounds each target's search")
        let file = temporaryURL(extension: "bin")
        try Data([1]).write(to: file)
        let session = DropSession(items: [UIDragItem(itemProvider: try XCTUnwrap(NSItemProvider(contentsOf: file)))])
        XCTAssertTrue(second.coordinator.takes(session, on: second.list))
        second.coordinator.collectionView(second.list, performDropWith: DropCoordinator(session: session))
        XCTAssertEqual(dropped, ["second"])

        path.pushed = false
        for _ in 0..<40 { checkOwnership(); try await Task.sleep(for: .milliseconds(25)) }
        try await waitUntil("the first folder to take drops again after going back") {
            visibleTarget(rows: 3).map { $0.coordinator.takes(session, on: $0.list) } == true
        }
        let first = try XCTUnwrap(visibleTarget(rows: 3))
        first.coordinator.collectionView(first.list, performDropWith: DropCoordinator(session: session))
        XCTAssertEqual(dropped, ["second", "first"])
    }

    /// A lock, as UIKit reports it, passes through active for a few hundredths of a second on its way to the
    /// background. The window must end up in the background: left in front, it connects again with the
    /// device locked and its queues start what they should hold.
    func testALockThatPassesThroughActiveOnItsWayToTheBackgroundLeavesTheWindowInTheBackground() async throws {
        let service = HostService()
        let model = try await makeModel(service)
        let relay = ScenePhaseRelay()
        XCTAssertTrue(model.isForeground)
        XCTAssertEqual(model.transfers?.isForeground, true)
        let revision = model.sessionRevision

        relay.changed(to: .inactive, model: model)
        let blip = relay.changed(to: .active, model: model)
        relay.changed(to: .inactive, model: model)
        let left = relay.changed(to: .background, model: model)
        await left?.value; await blip?.value
        XCTAssertFalse(model.isForeground, "Becoming active was overtaken by the background and is not acted on.")
        XCTAssertEqual(model.transfers?.isForeground, false)
        XCTAssertEqual(model.downloads?.isForeground, false)
        XCTAssertEqual(model.sessionRevision, revision, "Nothing is asked to connect again.")

        // Unlocked: active for good, and acted on once the leaving has finished.
        relay.changed(to: .inactive, model: model)
        let back = relay.changed(to: .active, model: model)
        await back?.value
        XCTAssertTrue(model.isForeground)
        XCTAssertEqual(model.transfers?.isForeground, true)
        XCTAssertEqual(model.sessionRevision, revision + 1)

        // Active while it lasts is acted on: the Home Screen and straight back.
        let away = relay.changed(to: .background, model: model)
        let returned = relay.changed(to: .active, model: model)
        await away?.value; await returned?.value
        XCTAssertTrue(model.isForeground)
        XCTAssertEqual(model.transfers?.isForeground, true)
    }

    /// Two leavings and two returns in quick succession, the closing of the first leaving still under way
    /// when the second return arrives. The first return must not be acted on when the first closing ends,
    /// while the second is still closing; the second return is, once it has.
    func testAReturnOvertakenByAnotherLeavingWaitsForThatLeavingToFinish() async throws {
        let relay = ScenePhaseRelay()
        var log: [String] = []
        var gates: [String: CheckedContinuation<Void, Never>] = [:]
        func change(_ phase: ScenePhase, _ name: String) -> Task<Void, Never>? {
            relay.changed(to: phase, leave: { log.append("left \(name)") },
                          close: { await withCheckedContinuation { gates[name] = $0 }; log.append("closed \(name)") },
                          arrive: { log.append("arrived \(name)") })
        }
        func open(_ name: String) async throws {
            try await waitUntil("\(name) to be closing") { gates[name] != nil }
            gates.removeValue(forKey: name)?.resume()
        }
        let firstLeaving = change(.background, "1"), firstReturn = change(.active, "1")
        let secondLeaving = change(.background, "2"), secondReturn = change(.active, "2")
        try await waitUntil("1 to be closing") { gates["1"] != nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(gates["2"], "The second closing does not begin while the first is under way.")
        XCTAssertEqual(log, ["left 1", "left 2"], "Both leavings were marked at once.")
        try await open("1")
        await firstLeaving?.value; await firstReturn?.value
        XCTAssertEqual(log, ["left 1", "left 2", "closed 1"], "The first return is not acted on: the window has left again and is still closing.")
        try await open("2")
        await secondLeaving?.value; await secondReturn?.value
        XCTAssertEqual(log, ["left 1", "left 2", "closed 1", "closed 2", "arrived 2"], "The return follows both closings.")

        // A return that nothing overtakes waits for the closing begun before it, and no longer.
        log = []
        let leaving = change(.background, "3"), returned = change(.active, "3")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(log, ["left 3"], "Not acted on while the window is still closing.")
        try await open("3")
        await leaving?.value; await returned?.value
        XCTAssertEqual(log, ["left 3", "closed 3", "arrived 3"])
        // Becoming inactive after it, as when Control Centre is pulled down before its turn comes, overtakes it too.
        log = []
        let last = change(.background, "4"), back = change(.active, "4")
        _ = change(.inactive, "4")
        try await open("4")
        await last?.value; await back?.value
        XCTAssertEqual(log, ["left 4", "closed 4"])
        let again = change(.active, "5")
        await again?.value
        XCTAssertEqual(log, ["left 4", "closed 4", "arrived 5"])
    }

    /// What iOS is asked for as a transfer starts decides what it shows: a continued processing task puts a
    /// banner over an iPad's folder for as long as it runs, and the short time shows nothing.
    func testATransferOverInAMomentAsksForNoTaskAndHoldsTheShortTimeUntilItEnds() async throws {
        let queue = WatchedQueue(), system = ShortTime()
        let coordinator = system.coordinator()
        queue.start(completed: 0, remaining: BackgroundDownloadCoordinator.shortBytes - 1)
        coordinator.update(queue)
        XCTAssertEqual(system.asked, [], "Nothing is asked for that iOS would show.")
        XCTAssertEqual(system.begun, 1)
        XCTAssertTrue(coordinator.canContinue, "Left for the Home Screen or locked, the transfer has the short time to finish in.")
        XCTAssertFalse(coordinator.canContinueWithoutWindow(inBackground: false), "Short time alone does not keep a transfer running while the app stays active without a real window.")
        XCTAssertTrue(coordinator.canContinueWithoutWindow(inBackground: true), "A window discarded while the app is already backgrounded still lets short time finish.")
        // Progress is not a new transfer.
        queue.progress(completed: 1_000_000); coordinator.update(queue)
        XCTAssertEqual(system.begun, 1); XCTAssertEqual(system.ended, [])

        XCTAssertEqual(coordinator.status, "This transfer has a short time to finish in the background.")
        queue.end(succeeded: true); coordinator.update(queue)
        XCTAssertEqual(system.ended, [system.held], "The short time is given back as the transfer ends.")
        XCTAssertFalse(coordinator.canContinue)
        XCTAssertEqual(coordinator.status, "Transfers continue while the app is open.", "What was said of that transfer is not left on screen once it is over.")
        XCTAssertEqual(system.asked, [])
        XCTAssertEqual(queue.interruptions, [])
    }

    func testATransferWithMoreToMoveOrOfUnknownSizeAsksAsItStarts() async throws {
        for remaining in [BackgroundDownloadCoordinator.shortBytes, 4 << 30, nil] as [UInt64?] {
            let queue = WatchedQueue(), system = ShortTime()
            let coordinator = system.coordinator()
            queue.start(completed: 0, remaining: remaining)
            coordinator.update(queue)
            XCTAssertEqual(system.asked, [queue.activeID], "Asked at once, while the app is in front: \(String(describing: remaining))")
            XCTAssertEqual(system.begun, 1)
            queue.isForeground = false
            XCTAssertTrue(coordinator.canContinue, "An immediate lock is covered while iOS considers the request.")
            queue.end(succeeded: true); coordinator.update(queue)
            XCTAssertEqual(system.ended, [system.held])
            XCTAssertFalse(coordinator.canContinue)
        }
        // A transfer that is retried with little left to move is a short one.
        let queue = WatchedQueue(), system = ShortTime()
        let coordinator = system.coordinator()
        queue.start(completed: 4 << 30, remaining: 1_000_000)
        coordinator.update(queue)
        XCTAssertEqual(system.asked, []); XCTAssertEqual(system.begun, 1)
        queue.end(succeeded: true); coordinator.update(queue)
    }

    func testExpirationCompletesAfterDrainAndLeavesTheNextTransferAlone() async {
        let queue = WatchedQueue(), system = ShortTime()
        let coordinator = system.coordinator()
        queue.start(completed: 0, remaining: 100)
        coordinator.update(queue)
        var events: [String] = []
        queue.drain = {
            events.append("drained")
            queue.start(completed: 0, remaining: 200)
            coordinator.update(queue)
        }
        await coordinator.interruptForExpiration { events.append("completed") }
        XCTAssertEqual(events, ["drained", "completed"])
        XCTAssertEqual(queue.interruptions.count, 1)
        XCTAssertTrue(coordinator.canContinue)
        queue.end(succeeded: true); coordinator.update(queue)
    }

    func testExpirationDoesNotWaitIndefinitelyForAStalledSocket() async {
        let queue = WatchedQueue(), system = ShortTime()
        let coordinator = system.coordinator()
        let (held, release) = AsyncStream<Void>.makeStream()
        queue.drain = { for await _ in held {} }
        queue.start(completed: 0, remaining: 100)
        coordinator.update(queue)
        var completed = false
        let started = ContinuousClock.now
        await coordinator.interruptForExpiration(grace: .milliseconds(60)) { completed = true }
        let elapsed = started.duration(to: .now)
        release.finish()
        XCTAssertTrue(completed)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(45), "Expiration waits out its grace window before giving up on a stalled drain.")
        XCTAssertLessThan(elapsed, .seconds(1), "Expiration does not wait indefinitely for a stalled socket.")
        XCTAssertEqual(queue.interruptions.count, 1)
    }

    /// Each look is two seconds after the last by the coordinator's clock, which the test moves.
    func testAShortTransferIsLookedAtAndAsksOnlyOnceItIsNotNearItsEndAtTheRateItHasKept() async throws {
        let queue = WatchedQueue(), system = ShortTime()
        let coordinator = system.coordinator()
        queue.start(completed: 0, remaining: 6_000_000)
        coordinator.update(queue)
        let started = await system.waiting(1)
        XCTAssertTrue(started, "A short transfer is looked at again.")

        // 2 MB in two seconds, 4 MB left: four seconds from its end. Left alone.
        queue.progress(completed: 2_000_000)
        var looking = await system.look()
        XCTAssertEqual(system.asked, [], "Looked at, moving, and near its end.")
        XCTAssertTrue(looking)
        XCTAssertEqual(system.waits, 2, "The look was made, and another is waited for.")
        // 2 MB more: two seconds from its end.
        queue.progress(completed: 4_000_000)
        looking = await system.look()
        XCTAssertEqual(system.asked, []); XCTAssertTrue(looking)
        // It slows: 100 KB in two seconds, 1.9 MB left, 38 seconds from its end. Asked for now.
        queue.progress(completed: 4_100_000)
        looking = await system.look()
        XCTAssertEqual(system.asked, [queue.activeID])
        XCTAssertFalse(looking, "Once asked for, it is not looked at again.")
        XCTAssertEqual(system.ended, [], "The short time is kept until iOS has started the task.")
        looking = await system.look()
        XCTAssertEqual(system.asked.count, 1, "Asked once.")
        queue.end(succeeded: true); coordinator.update(queue)
        XCTAssertEqual(system.ended, [system.held])
    }

    func testAShortTransferThatHasStoppedMovingAsksHoweverNearItsEndItIs() async throws {
        let queue = WatchedQueue(), system = ShortTime()
        let coordinator = system.coordinator()
        queue.start(completed: 0, remaining: 6_000_000)
        coordinator.update(queue)
        _ = await system.waiting(1)
        queue.progress(completed: 5_900_000)
        var looking = await system.look()
        XCTAssertEqual(system.asked, []); XCTAssertTrue(looking)
        // Nothing more has arrived by the next look.
        looking = await system.look()
        XCTAssertEqual(system.asked, [queue.activeID]); XCTAssertFalse(looking)
        queue.end(succeeded: true); coordinator.update(queue)
    }

    func testAShortTransferIsNotAskedForWhileTheAppIsAwayWhereIOSWouldRefuse() async throws {
        let queue = WatchedQueue(), system = ShortTime()
        let coordinator = system.coordinator()
        queue.start(completed: 0, remaining: 6_000_000)
        coordinator.update(queue)
        _ = await system.waiting(1)
        queue.isForeground = false
        var looking = await system.look()
        XCTAssertEqual(system.asked, [], "Not moving, but the app is away.")
        XCTAssertTrue(looking, "It goes on being looked at.")
        looking = await system.look()
        XCTAssertEqual(system.asked, []); XCTAssertTrue(looking)
        queue.isForeground = true
        looking = await system.look()
        XCTAssertEqual(system.asked, [queue.activeID], "Asked for at the first look with the app back in front.")
        queue.end(succeeded: true); coordinator.update(queue)
    }

    func testWhenTheShortTimeRunsOutTheTransferIsInterruptedBeforeTheTimeIsGivenBack() async throws {
        let queue = WatchedQueue(), system = ShortTime()
        let coordinator = system.coordinator()
        queue.start(completed: 0, remaining: 6_000_000)
        coordinator.update(queue)
        _ = await system.waiting(1)
        queue.isForeground = false
        var interruptedByThen: [String]?
        system.onEnd = { interruptedByThen = queue.interruptions }
        system.expire()
        // All of it has happened by the time iOS's call returns: nothing here has been awaited.
        XCTAssertEqual(interruptedByThen, ["iOS stopped this background transfer. Retry to continue."],
                       "iOS may suspend the app once the time is given back, so the queue is put right first.")
        XCTAssertEqual(system.ended, [system.held])
        XCTAssertFalse(coordinator.canContinue)
        XCTAssertEqual(coordinator.status, "iOS stopped the background transfer. Retry the interrupted transfer when ready.")
        // The time of a transfer that has ended is not this one's to run out.
        system.expire()
        XCTAssertEqual(queue.interruptions.count, 1); XCTAssertEqual(system.ended.count, 1)
        let looking = await system.look()
        XCTAssertFalse(looking, "Nothing is looked at once the transfer has been stopped.")
        XCTAssertEqual(system.asked, [])
        // That iOS stopped it stays said until the next transfer starts.
        queue.isForeground = true
        queue.start(completed: 0, remaining: 1_000); coordinator.update(queue)
        XCTAssertEqual(coordinator.status, "This transfer has a short time to finish in the background.")
        queue.end(succeeded: true); coordinator.update(queue)
        XCTAssertEqual(coordinator.status, "Transfers continue while the app is open.")
    }

    /// A download that finishes with the device locked has all its bytes and waits for the unlock to be
    /// secured and listed as completed. Its background task is told it succeeded, not that it failed.
    func testADownloadReceivedWhileTheDeviceIsLockedIsItsTasksSuccess() async throws {
        let directory = temporaryURL()
        let service = HostService()
        let manager = try DownloadManager(service: service, directory: directory)
        var unlocked = false
        manager.protectedDataAvailable = { unlocked }
        let id = try manager.enqueue(profile: first, entry: .init(name: "received.bin", path: "/srv/received.bin", kind: .file, size: 10))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .pendingFinalization)
        XCTAssertTrue(manager.transferSucceeded(id), "Every byte has arrived: the transfer did what its task was for.")
        unlocked = true
        manager.finalizePendingDownloads()
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertTrue(manager.transferSucceeded(id))
        // One that failed is still a failure.
        await service.failNextDownload()
        let failed = try manager.enqueue(profile: first, entry: .init(name: "lost.bin", path: "/srv/lost.bin", kind: .file, size: 10))
        try await waitUntil { manager.activeID == nil }
        XCTAssertNotEqual(manager.items.first { $0.id == failed }?.state, .completed)
        XCTAssertFalse(manager.transferSucceeded(failed))
        XCTAssertFalse(manager.transferSucceeded(UUID()), "Nor is one the queue has never heard of.")
    }

    /// The same, with the upload queue itself: its row says interrupted, and is saved so, by the time the
    /// short time is given back.
    func testWhenTheShortTimeRunsOutOnAnUploadItsRowIsInterruptedBeforeTheTimeIsGivenBack() async throws {
        let service = HostService()
        let model = try await makeModel(service)
        let system = ShortTime(), coordinator = model.backgroundTransfers
        let real = (coordinator.beginShortTime, coordinator.endShortTime)
        addTeardownBlock { @MainActor in (coordinator.beginShortTime, coordinator.endShortTime) = real }
        var expired: (@MainActor () -> Void)?, given: [ManagedTransferState]?
        coordinator.beginShortTime = { _, handler in MainActor.assumeIsolated { expired = handler; return system.held } }
        coordinator.endShortTime = { _ in MainActor.assumeIsolated { given = model.transfers?.items.map(\.state) } }
        await service.hold("slow.txt")
        await model.enqueueUploads([try file("slow.txt")], to: first, directory: "/srv")
        try await waitUntil { await service.waiting == ["slow.txt"] }
        try await waitUntil { model.transfers?.items.first?.state == .transferring }
        XCTAssertTrue(coordinator.canContinue, "A few bytes to send: the short time is held.")
        XCTAssertNotNil(expired)
        model.isForeground = false
        expired?()
        XCTAssertEqual(given, [.interrupted], "The row was interrupted when the short time was given back.")
        XCTAssertEqual(model.transfers?.items.first?.message, "iOS stopped this background transfer. Retry to continue.")
        XCTAssertFalse(coordinator.canContinue)
        await service.release("slow.txt")
        try await waitUntil { model.transfers?.activeID == nil }
        XCTAssertEqual(model.transfers?.items.map(\.state), [.interrupted])
    }

    func testUploadGroupKeepsOneShortTimeAndItsProgressWhenTheLeaderLeaves() async throws {
        let model = try await makeModel(HostService())
        let queue = try XCTUnwrap(model.transfers)
        let service = OverlappingUploadFixture(), system = ShortTime()
        let coordinator = system.coordinator(), original = queue.didChange
        defer { queue.didChange = original }
        queue.didChange = { [weak queue] in if let queue { coordinator.update(queue) } }
        var ids = [UUID]()
        for name in ["first", "stop", "last"] {
            ids.append(try await queue.enqueueUpload(consuming: file(name), named: name, to: first,
                                                     directory: "/srv", service: service))
        }
        try await waitUntil { await service.waiting.count == 3 }
        XCTAssertEqual(system.log, ["taken"])
        let initial = try XCTUnwrap(queue.runningTransfer(ids[0]))
        XCTAssertEqual(initial.title, "Uploading 3 files")
        XCTAssertEqual(initial.completed, 3)
        XCTAssertEqual(initial.total, queue.items.reduce(0) { $0 + ($1.expectedBytes ?? 0) })
        await service.release([ids[0]])
        try await waitUntil { queue.items[0].state == .completed }
        queue.cancel(ids[1])
        queue.removeFinished()
        let running = try XCTUnwrap(queue.runningTransfer(ids[0]))
        let sent = try XCTUnwrap(queue.items[0].expectedBytes)
        let left = try XCTUnwrap(queue.items[2].expectedBytes)
        XCTAssertEqual(running.title, "Uploading file")
        XCTAssertEqual(running.completed, sent + 1)
        XCTAssertEqual(running.total, sent + left)
        XCTAssertEqual(running.remaining, left - 1)
        XCTAssertEqual(model.copySlots, TransferManager.maximumItems - 3)
        XCTAssertEqual(system.log, ["taken"])
        XCTAssertTrue(coordinator.canContinue)
        await service.releaseAll()
        try await waitUntil { queue.activeID == nil }
        XCTAssertEqual(queue.items.map(\.id), [ids[2]])
        XCTAssertTrue(queue.transferSucceeded(ids[0]))
        XCTAssertEqual(model.copySlots, TransferManager.maximumItems)
        XCTAssertEqual(system.log, ["taken", "given back"])
    }

    func testOutgrownCopyLeaderGetsFreshBackgroundCoverageAfterItsPeerFails() async throws {
        let queue = try TransferManager(directory: temporaryURL())
        let size = BackgroundDownloadCoordinator.shortBytes
        let service = OverlappingUploadFixture(sizes: ["/data/leader": size], failures: ["peer": RemoteFileError.timedOut])
        let system = ShortTime(), coordinator = system.coordinator()
        queue.didChange = { [weak queue] in if let queue { coordinator.update(queue) } }
        let leader = try queue.enqueueCopy(of: .init(name: "leader", path: "/data/leader", kind: .file, size: 0),
                                           from: second, to: first, directory: "/srv", service: service)
        let peer = try queue.enqueueCopy(of: .init(name: "peer", path: "/data/peer", kind: .file, size: 8),
                                         from: second, to: first, directory: "/srv", service: service)
        try await waitUntil { queue.items[0].state == .queued && queue.items[1].sentBytes == 1 }
        XCTAssertEqual(queue.items[0].expectedBytes, size)
        XCTAssertEqual(system.log, ["taken"])
        XCTAssertTrue(system.asked.isEmpty)
        let staleExpiry = try XCTUnwrap(system.expired)
        var outcomes: [Bool] = []
        system.onEnd = { outcomes.append(queue.transferSucceeded(leader)) }
        await service.release([peer])
        try await waitUntil { queue.activeIDs == [leader] && queue.items[0].sentBytes == 1 }
        XCTAssertEqual(queue.items[1].state, .failed)
        XCTAssertEqual(system.log, ["taken", "given back", "taken"])
        XCTAssertEqual(outcomes, [false])
        XCTAssertEqual(system.asked, [leader], "The solo request uses the measured size before its first byte")
        XCTAssertEqual(queue.runningTransfer(leader)?.total, size)
        staleExpiry()
        XCTAssertEqual(queue.items[0].state, .transferring, "An expired request for the previous run cannot stop this one")
        XCTAssertTrue(coordinator.canContinue)
        await service.releaseAll()
        try await waitUntil { queue.activeID == nil }
        XCTAssertEqual(outcomes, [false, true])
        XCTAssertEqual(queue.items.map(\.state), [.completed, .failed])
        XCTAssertEqual(system.log, ["taken", "given back", "taken", "given back"])
    }

    func testUploadGroupExpiryAfterPausingLeaderSavesEveryOtherMemberFirst() async throws {
        let directory = temporaryURL(), queue = try TransferManager(directory: directory)
        let service = OverlappingUploadFixture(), system = ShortTime()
        let coordinator = system.coordinator()
        queue.didChange = { [weak queue] in if let queue { coordinator.update(queue) } }
        let ids = try ["a", "b", "c"].map { name in
            try queue.enqueueCopy(of: .init(name: name, path: "/data/" + name, kind: .file, size: 8),
                                  from: second, to: first, directory: "/srv", service: service)
        }
        try await waitUntil { await service.waiting.count == 3 }
        queue.pause(ids[0])
        XCTAssertEqual(queue.runningTransfer(ids[0])?.title, "Copying 2 files")
        XCTAssertEqual(system.log, ["taken"])
        let list = directory.appendingPathComponent(TransferManager.listName)
        var atRelease: [ManagedTransferState]?
        system.onEnd = { atRelease = try? TransferManager.files(in: directory).read(list)?.items.map(\.state) }
        queue.setForeground(false)
        system.expire()
        XCTAssertEqual(atRelease, [.paused, .interrupted, .interrupted])
        try await waitUntil { queue.activeID == nil }
        XCTAssertFalse(queue.transferSucceeded(ids[0]))
        XCTAssertEqual(system.log, ["taken", "given back"])
        XCTAssertTrue(queue.items.allSatisfy(\.keepsPartialBytes))
    }

    func testOneTransferEndingAndTheNextStartingGivesBackTheFirstsShortTimeBeforeTakingTheSeconds() async throws {
        let queue = WatchedQueue(), system = ShortTime()
        let coordinator = system.coordinator()
        queue.start(completed: 0, remaining: 1_000)
        coordinator.update(queue)
        // The queue reports both changes at once.
        queue.end(succeeded: true); queue.start(completed: 0, remaining: 2_000)
        coordinator.update(queue)
        XCTAssertEqual(system.log, ["taken", "given back", "taken"])
        XCTAssertTrue(coordinator.canContinue)
        // Disconnect ends whatever is held, and a row retried under the id it had is a transfer like any other.
        let id = try XCTUnwrap(queue.activeID)
        coordinator.finish(success: false)
        XCTAssertEqual(system.log, ["taken", "given back", "taken", "given back"])
        XCTAssertFalse(coordinator.canContinue)
        queue.end(succeeded: false); coordinator.update(queue)
        XCTAssertEqual(system.log.count, 4, "Nothing is given back twice.")
        queue.start(id, completed: 500, remaining: 1_500)
        coordinator.update(queue)
        XCTAssertEqual(system.log, ["taken", "given back", "taken", "given back", "taken"])
        XCTAssertEqual(system.asked, [])
        queue.end(succeeded: true); coordinator.update(queue)
        XCTAssertEqual(system.log.count, 6)
    }

    func testWhereIOSGivesNoShortTimeAShortTransferAsksForATask() async throws {
        let queue = WatchedQueue(), system = ShortTime()
        system.held = .invalid
        let coordinator = system.coordinator()
        queue.start(completed: 0, remaining: 1_000)
        coordinator.update(queue)
        XCTAssertEqual(system.asked, [queue.activeID])
        XCTAssertEqual(system.ended, [])
        queue.end(succeeded: true); coordinator.update(queue)
    }

    func testEditingOrRemovingAConnectionStopsOnlyTheTransfersThatUseIt() async throws {
        let service = HostService()
        let model = try await makeModel(service)
        await service.hold("held.bin")
        await model.enqueueUploads([try file("held.bin")], to: first, directory: "/srv")
        await model.enqueueUploads([try file("other.bin")], to: second, directory: "/data")
        try await waitUntil { await service.waiting == ["held.bin"] }

        var edited = first; edited.host = "moved.invalid"
        await model.saveConnection(edited)
        let stopped = try XCTUnwrap(model.transfers?.items.first)
        XCTAssertEqual(stopped.state, .interrupted)
        XCTAssertEqual(stopped.message, AppModel.changedConnectionTransferMessage)
        try await waitUntil { model.transfers?.items.last?.state == .completed }
        // Made for the connection as it was, it can't be sent over the connection as it is.
        model.retryTransfer(stopped)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.transfers?.items.first?.state, .interrupted)
        model.errorMessage = nil

        // A removed connection takes its transfers with it; the other's stay.
        await model.removeConnection(second)
        // The queue lets go of a transfer it has just finished a moment after marking it finished.
        try await waitUntil("the removed connection's transfer to go") { model.transfers?.items.map(\.filename) == ["held.bin"] }
        XCTAssertEqual(model.transfers(using: edited).count, 1)
    }
}

/// Two folders' worth of list, the second pushed over the first, each with a drop target of its own.
private final class DropTargetPath: ObservableObject { @Published var pushed = false }
private struct DropTargetStack: View {
    @ObservedObject var path: DropTargetPath
    let first: FileDrop, second: FileDrop
    var body: some View {
        NavigationStack {
            List(0..<3, id: \.self) { Text("first \($0)") }.background(FileDropTarget(drop: first))
                .navigationDestination(isPresented: $path.pushed) {
                    List(0..<7, id: \.self) { Text("second \($0)") }.background(FileDropTarget(drop: second))
                }
        }
    }
}

/// A list's own drop delegate, as SwiftUI's is: it forbids every drop, and notes what it is asked.
@MainActor private final class OwnDelegate: NSObject, UICollectionViewDropDelegate {
    var asked: [String] = []
    func collectionView(_ collectionView: UICollectionView, canHandle session: any UIDropSession) -> Bool { asked.append("canHandle"); return true }
    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: any UIDropSession,
                        withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
        asked.append("update"); return UICollectionViewDropProposal(operation: .forbidden)
    }
    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: any UICollectionViewDropCoordinator) { asked.append("perform") }
}

/// What a collection view hands its drop delegate when a drag is let go over it. Only the session is used.
private final class DropCoordinator: NSObject, UICollectionViewDropCoordinator {
    let session: any UIDropSession
    init(session: any UIDropSession) { self.session = session }
    var items: [any UICollectionViewDropItem] { [] }
    var destinationIndexPath: IndexPath? { nil }
    var proposal: UICollectionViewDropProposal { UICollectionViewDropProposal(operation: .copy) }
    func drop(_ dragItem: UIDragItem, to placeholder: UICollectionViewDropPlaceholder) -> any UICollectionViewDropPlaceholderContext { fatalError("Not used") }
    func drop(_ dragItem: UIDragItem, toItemAt indexPath: IndexPath) -> any UIDragAnimating { fatalError("Not used") }
    func drop(_ dragItem: UIDragItem, intoItemAt indexPath: IndexPath, rect: CGRect) -> any UIDragAnimating { fatalError("Not used") }
    func drop(_ dragItem: UIDragItem, to target: UIDragPreviewTarget) -> any UIDragAnimating { fatalError("Not used") }
}

/// A drag session as UIKit hands one to a drop interaction, holding the given items.
private final class DropSession: NSObject, UIDropSession {
    let items: [UIDragItem]
    init(items: [UIDragItem]) { self.items = items }
    let progress = Progress()
    var localDragSession: (any UIDragSession)? { nil }
    var progressIndicatorStyle = UIDropSessionProgressIndicatorStyle.none
    var allowsMoveOperation: Bool { false }
    var isRestrictedToDraggingApplication: Bool { false }
    func location(in view: UIView) -> CGPoint { .zero }
    func hasItemsConforming(toTypeIdentifiers identifiers: [String]) -> Bool {
        items.contains { item in identifiers.contains { item.itemProvider.hasItemConformingToTypeIdentifier($0) } }
    }
    func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool { items.contains { $0.itemProvider.canLoadObject(ofClass: aClass) } }
    func loadObjects(ofClass aClass: any NSItemProviderReading.Type, completion: @escaping ([any NSItemProviderReading]) -> Void) -> Progress {
        completion([]); return Progress()
    }
}
#endif
