import Crypto
import Foundation
import XCTest
@testable import RemoteFilesCore

private actor OfflineTransport: FakeFileService {
    var bytes: Data
    let canonicalName: String?
    var blocked: CheckedContinuation<Void, Never>?
    var hold = false
    var fail = false
    private(set) var requests: [(String, Int)] = []
    init(_ bytes: Data = Data("original\r\n東京  ".utf8), canonicalName: String? = nil) { self.bytes = bytes; self.canonicalName = canonicalName }
    func configure(bytes: Data? = nil, hold: Bool = false, fail: Bool = false) {
        if let bytes { self.bytes = bytes }; self.hold = hold; self.fail = fail
    }
    func release() { blocked?.resume(); blocked = nil }
    func waiting() -> Bool { blocked != nil }
    func disconnect() { release() }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        requests.append((allowedRoot, limit))
        let value = bytes, shouldFail = fail
        if hold { await withCheckedContinuation { blocked = $0 } }
        if shouldFail { throw RemoteFileError.notFound }
        // Deliberately ignore cancellation and the byte cap, as a broken adapter might.
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try value.write(to: destination)
        return .init(name: canonicalName ?? RemotePath.name(of: path), path: path, kind: .file, size: UInt64(value.count))
    }
}

final class OfflineFileTests: XCTestCase {
    /// An update whose bytes stop arriving fails after one idle interval, not after three minutes in all,
    /// and the copy saved before it stays.
    func testAnUpdateThatStopsReceivingBytesFailsAfterTheIdleInterval() async throws {
        let dir = temporaryURL()
        let idle = OfflineFileStore.fileIdleSeconds
        OfflineFileStore.fileIdleSeconds = 1
        defer { OfflineFileStore.fileIdleSeconds = idle }
        let store = try OfflineFileStore(directory: dir)
        let file = RemoteEntry(name: "report.bin", path: "/root/report.bin", kind: .file)
        let saved = try await store.pin(profile: profile, entry: file, allowedRoot: "/root", service: OfflineTransport(Data("first".utf8)))
        let stalling = SteppedTransportMock(steps: 10, interval: .milliseconds(100), stallAfter: 3)
        let started = ContinuousClock.now
        do {
            _ = try await store.pin(profile: profile, entry: file, allowedRoot: "/root", service: stalling)
            XCTFail("A stalled update finished")
        } catch OfflineFileError.timedOut { }
        let reported = await stalling.lastProgress
        let lastProgress = try XCTUnwrap(reported)
        XCTAssertGreaterThanOrEqual(lastProgress.duration(to: .now), .seconds(1), "Not before a whole idle interval without bytes")
        XCTAssertLessThan(started.duration(to: .now), .seconds(60), "Ended by the idle interval, not the three-minute limit")
        await stalling.resume()
        let lease = try await store.lease(saved.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("first".utf8), "The earlier copy stays")
    }

    func testAKeyInASavedCopyIsHiddenWhileItsOriginalBytesStay() async throws {
        let store = try OfflineFileStore(directory: temporaryURL())
        let key = SyntheticKey.pem(), fragments = SyntheticKey.fragments(of: key)
        for (name, text, keyOnly) in [("id_rsa", key, true), (".server.key", key, true), ("server.pem.txt", key, true),
                                      ("notes.txt", "first\n" + key + "\nneedle\n", false)] {
            let service = OfflineTransport(Data(text.utf8))
            let pin = try await store.pin(profile: profile, entry: .init(name: name, path: "/root/" + name, kind: .file), allowedRoot: "/root", service: service)
            let lease = try await store.lease(pin.id)
            XCTAssertEqual(try Data(contentsOf: lease.url), Data(text.utf8), "Share Original gives the whole file")
            let preview = try await store.textPreview(lease)
            if keyOnly {
                XCTAssertEqual(preview, .privateKey, name)
            } else if case .text(let shown, _, let hidden) = preview {
                XCTAssertEqual(hidden, 1)
                XCTAssertTrue(shown.contains("needle"))
                for fragment in fragments { XCTAssertFalse(shown.contains(fragment)) }
            } else { XCTFail("Should stay readable") }
        }
    }

    func testDocumentLinksUseOnlyStandaloneCopiesFromTheSameSavedRouteAfterRelaunch() async throws {
        let dir = temporaryURL()
        let store = try OfflineFileStore(directory: dir), service = OfflineTransport()
        let source = try await save(store, service, "guide.md")
        var other = profile; other.host = "other.invalid"
        _ = try await store.pin(profile: other, entry: entry(), allowedRoot: "/root", service: service)
        do {
            _ = try await store.resolveDocumentLink(from: source, reference: "Notes%20%E2%80%94%20%E6%9D%B1%E4%BA%AC.txt")
            XCTFail("A different saved route must not satisfy a link")
        } catch OfflineDocumentLinkError.notSaved { }
        let target = try await save(store, service)
        let nested = try await store.pin(profile: profile,
            entry: .init(name: "child.md", path: "/root/Nested/child.md", kind: .file), allowedRoot: "/root", service: service)
        await service.disconnect()
        let reopened = try OfflineFileStore(directory: dir)
        let sibling = try await reopened.resolveDocumentLink(from: source, reference: "Notes%20%E2%80%94%20%E6%9D%B1%E4%BA%AC.txt")
        XCTAssertEqual(sibling.id, target.id)
        let parent = try await reopened.resolveDocumentLink(from: nested, reference: "../guide.md")
        XCTAssertEqual(parent.id, source.id)
        let local = try await reopened.lease(sibling.id)
        XCTAssertEqual(try Data(contentsOf: local.url), Data("original\r\n東京  ".utf8))
        let requests = await service.requests
        XCTAssertEqual(requests.count, 4, "Link resolution and leases must never call the transport")
    }

    func testDocumentLinksRejectUnsafeReferencesAndStaleOrRemovedSources() async throws {
        let store = try OfflineFileStore(directory: temporaryURL()), service = OfflineTransport()
        let source = try await save(store, service, "guide.md")
        for reference in ["file:///root/guide.md", "/root/guide.md", "//server/guide.md", "guide%00.md",
                          "../../guide.md", "guide.md?download=1", "Archive.zip", "missing.md"] {
            do { _ = try await store.resolveDocumentLink(from: source, reference: reference); XCTFail(reference) }
            catch { XCTAssertTrue(error is RemoteDocumentLinkError || error is OfflineDocumentLinkError, reference) }
        }
        let refreshed = try await save(store, service, "guide.md")
        do { _ = try await store.resolveDocumentLink(from: source, reference: "guide.md"); XCTFail("Stale source") }
        catch OfflineDocumentLinkError.sourceChanged { }
        try await store.remove(refreshed.id)
        do { _ = try await store.resolveDocumentLink(from: refreshed, reference: "guide.md"); XCTFail("Removed source") }
        catch OfflineDocumentLinkError.sourceChanged { }
    }

    private let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/root")
    private func entry(_ name: String = "Notes — 東京.txt", size: UInt64? = nil) -> RemoteEntry {
        .init(name: name, path: "/root/" + name, kind: .file, size: size)
    }
    private func save(_ store: OfflineFileStore, _ service: OfflineTransport, _ name: String = "Notes — 東京.txt") async throws -> OfflinePin {
        try await store.pin(profile: profile, entry: entry(name), allowedRoot: profile.startingDirectory, service: service)
    }

    func testSharedStoreReusesDirectoryAfterCreationAndAcrossURLVariants() async throws {
        let dir = temporaryURL()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        let first = try await OfflineFileStore.shared(directory: dir)
        let pin = try await save(first, OfflineTransport())
        let variants = [
            URL(fileURLWithPath: dir.path),
            URL(fileURLWithPath: dir.path, isDirectory: true),
            URL(fileURLWithPath: dir.path + "/unused/../", isDirectory: true),
            URL(fileURLWithPath: dir.lastPathComponent, relativeTo: dir.deletingLastPathComponent())
        ]
        for url in variants {
            let reopened = try await OfflineFileStore.shared(directory: url)
            XCTAssertTrue(first === reopened, "Directory creation and URL spelling must not change the owning actor")
            try await reopened.remove(pin.id)
            let remaining = await first.snapshot()
            XCTAssertTrue(remaining.isEmpty, "Every caller must see the same in-memory library")
        }
        let other = try await OfflineFileStore.shared(directory: dir.appendingPathComponent("Demo", isDirectory: true))
        XCTAssertFalse(first === other, "Separate libraries must keep separate actors")
    }

    /// The app's temporary folder on a device is under `/private/var`, which Foundation spells without
    /// `/private` only once the folder exists. See `LocalStoreKeyFixture`.
    func testSharedStoreKeepsOneActorWhenItsPrivateDirectoryIsCreated() async throws {
        let dir = LocalStoreKeyFixture.privateDirectory("remotefiles-offline-key-")
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        let first = try await OfflineFileStore.shared(directory: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
        for url in [dir, LocalStoreKeyFixture.withoutPrivate(dir)] {
            let reopened = try await OfflineFileStore.shared(directory: url)
            XCTAssertTrue(first === reopened, "\(url.path) opened a second actor over the same library")
        }
    }

    func testOriginalBytesAndAliasPersistWithPrivateFilesAndBoundedPreview() async throws {
        let dir = temporaryURL()
        let bytes = Data(" \tCafé 東京\r\nsecond line  \r\n".utf8), service = OfflineTransport(Data(" \tCafé 東京\r\nsecond line  \r\n".utf8))
        let store = try OfflineFileStore(directory: dir)
        let pin = try await save(store, service)
        XCTAssertEqual(pin.filename, "Notes — 東京.txt")
        XCTAssertTrue(pin.matches(profile, path: entry().path))
        let requests = await service.requests
        XCTAssertEqual(requests.first?.0, "/root")
        XCTAssertEqual(requests.first?.1, OfflineFileStore.maximumFileBytes)
        let lease = try await store.lease(pin.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), bytes)
        XCTAssertEqual(lease.url.lastPathComponent, pin.filename)
        let preview = try await store.textPreview(lease)
        XCTAssertEqual(preview, .text(String(decoding: bytes, as: UTF8.self), markdown: false))
        for url in [dir, dir.appendingPathComponent("index-v1.json"), lease.url] {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, url == dir ? 0o700 : 0o600)
        }
        XCTAssertEqual(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testSelectedAliasKeepsOriginalNameButUsesCanonicalPreviewFormat() async throws {
        let dir = temporaryURL()
        let store = try OfflineFileStore(directory: dir)
        let service = OfflineTransport(Data("# Canonical report\n".utf8), canonicalName: "report.md")
        let alias = RemoteEntry(name: "Latest report", path: "/root/Latest report", kind: .symlink)
        let pin = try await store.pin(profile: profile, entry: alias, allowedRoot: "/root", service: service)
        let lease = try await store.lease(pin.id)
        XCTAssertEqual(lease.url.lastPathComponent, "Latest report")
        XCTAssertEqual(pin.documentFilename, "report.md")
        let preview = try await store.textPreview(lease)
        XCTAssertEqual(preview, .text("# Canonical report\n", markdown: true))
        // Older copies remain readable when this optional format field is absent.
        let index = dir.appendingPathComponent("index-v1.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        var pins = try XCTUnwrap(object["pins"] as? [[String: Any]])
        pins[0].removeValue(forKey: "previewFilename"); object["pins"] = pins
        try JSONSerialization.data(withJSONObject: object).write(to: index)
        let decoded = try XCTUnwrap(JSONDecoder().decode([String: [OfflinePin]].self, from: JSONSerialization.data(withJSONObject: ["pins": pins]))["pins"]?.first)
        XCTAssertEqual(decoded.documentFilename, "Latest report")
    }

    func testRelaunchUsesSavedCopyWithoutTransportAndKeepsBinaryOriginal() async throws {
        let dir = temporaryURL()
        let bytes = Data([0, 255, 128, 1]), service = OfflineTransport(Data([0, 255, 128, 1]))
        let store = try OfflineFileStore(directory: dir)
        let pin = try await save(store, service, "Archive.zip")
        let reopened = try OfflineFileStore(directory: dir)
        let restored = await reopened.snapshot()
        XCTAssertEqual(restored.first?.id, pin.id)
        let lease = try await reopened.lease(pin.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), bytes)
        let preview = try await reopened.textPreview(lease)
        XCTAssertEqual(preview, .unsupportedFileType)
        let requests = await service.requests
        XCTAssertEqual(requests.count, 1, "Opening the saved file must not call the transport")
    }

    func testRefreshIsAtomicAndExistingLeaseRetainsOldBytes() async throws {
        let store = try OfflineFileStore(directory: temporaryURL()), service = OfflineTransport(Data("old".utf8))
        let first = try await save(store, service), old = try await store.lease(first.id)
        await service.configure(bytes: Data("new".utf8))
        let second = try await save(store, service), fresh = try await store.lease(second.id)
        XCTAssertEqual(first.id, second.id); XCTAssertNotEqual(first.blobID, second.blobID)
        XCTAssertEqual(old.pin, first, "An open reader keeps the saved date of its exact bytes")
        XCTAssertEqual(fresh.pin, second, "A new reader labels the refreshed bytes with their own metadata")
        XCTAssertEqual(try Data(contentsOf: old.url), Data("old".utf8))
        XCTAssertEqual(try Data(contentsOf: fresh.url), Data("new".utf8))
        await service.configure(fail: true)
        do { _ = try await save(store, service); XCTFail("Must report failed refresh") } catch { }
        await store.cancelAndDrain()
        let kept = try await store.lease(first.id)
        XCTAssertEqual(try Data(contentsOf: kept.url), Data("new".utf8))
        let saved = await store.snapshot()
        XCTAssertEqual(saved.count, 1)
    }

    func testCancellationReturnsPromptlyButKeepsSlotUntilLateWorkerDrains() async throws {
        let store = try OfflineFileStore(directory: temporaryURL()), service = OfflineTransport()
        await service.configure(hold: true)
        let work = Task { try await self.save(store, service) }
        try await waitUntil { await service.waiting() }
        work.cancel()
        do { _ = try await work.value; XCTFail("Cancelled transfer must fail") } catch is CancellationError { }
        do { _ = try await save(store, service, "other.txt"); XCTFail("Late writer must keep its slot") }
        catch OfflineFileError.busy { }
        let saved = await store.snapshot()
        XCTAssertTrue(saved.isEmpty)
        await service.release(); await store.cancelAndDrain()
        await service.configure(bytes: Data("fresh".utf8))
        let pin = try await save(store, service)
        let lease = try await store.lease(pin.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("fresh".utf8))
        let completed = await store.snapshot()
        XCTAssertEqual(completed.count, 1)
    }

    func testRemovingPinDuringRefreshDoesNotResurrectItAndPreservesOpenLease() async throws {
        let store = try OfflineFileStore(directory: temporaryURL()), service = OfflineTransport(Data("old".utf8))
        let pin = try await save(store, service), lease = try await store.lease(pin.id)
        await service.configure(bytes: Data("new".utf8), hold: true)
        let work = Task { try await self.save(store, service) }
        try await waitUntil { await service.waiting() }
        try await store.remove(pin.id)
        await service.release()
        do { _ = try await work.value; XCTFail("Removed pin must not reappear") } catch is CancellationError { }
        await store.cancelAndDrain()
        let removed = await store.snapshot()
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("old".utf8))
    }

    func testPerFileStorageAndCountLimitsIncludeActualBytes() async throws {
        let store = try OfflineFileStore(directory: temporaryURL(), fileLimit: 8, storageLimit: 10, countLimit: 2)
        let service = OfflineTransport(Data(repeating: 1, count: 6))
        _ = try await save(store, service, "one.bin")
        do { _ = try await save(store, service, "two.bin"); XCTFail("Actual bytes exceed remaining quota") }
        catch OfflineFileError.storageFull { }
        await store.cancelAndDrain()
        await service.configure(bytes: Data(repeating: 2, count: 4))
        _ = try await save(store, service, "two.bin")
        do { _ = try await save(store, service, "three.bin"); XCTFail("Count must be bounded") }
        catch OfflineFileError.tooManyFiles { }
        await service.configure(bytes: Data(repeating: 3, count: 9))
        do { _ = try await save(store, service, "one.bin"); XCTFail("Refresh must enforce byte cap") }
        catch OfflineFileError.storageFull { }
        await store.cancelAndDrain()
        let saved = await store.snapshot()
        XCTAssertEqual(saved.reduce(0) { $0 + $1.byteCount }, 10)
    }

    func testOversizedMetadataAndDirectoriesStartNoTransfer() async throws {
        let store = try OfflineFileStore(directory: temporaryURL(), fileLimit: 8), service = OfflineTransport()
        do { _ = try await store.pin(profile: profile, entry: entry(size: 9), allowedRoot: "/root", service: service); XCTFail() }
        catch OfflineFileError.tooLarge(8) { }
        do { _ = try await store.pin(profile: profile, entry: .init(name: "folder", path: "/root/folder", kind: .directory), allowedRoot: "/root", service: service); XCTFail() }
        catch OriginalFileExportError.notRegularFile { }
        await store.cancelAndDrain()
        let requests = await service.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testTamperedBytesAndSymlinkedBlobAreRejected() async throws {
        let dir = temporaryURL()
        let store = try OfflineFileStore(directory: dir), service = OfflineTransport(Data("old".utf8))
        let pin = try await save(store, service)
        let original = dir.appendingPathComponent(pin.blobID.uuidString).appendingPathComponent("original")
        try Data("bad".utf8).write(to: original)
        do { _ = try await store.lease(pin.id); XCTFail("Digest must reject same-sized corruption") } catch OfflineFileError.damaged { }
        try FileManager.default.removeItem(at: original)
        let other = dir.appendingPathComponent("unrelated.txt"); try Data("old".utf8).write(to: other)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: other)
        do { _ = try await store.lease(pin.id); XCTFail("Never follow an on-disk symlink") } catch OfflineFileError.damaged { }
    }

    func testManifestFailurePreservesPreviousCopyAndUnrelatedFiles() async throws {
        let dir = temporaryURL()
        let store = try OfflineFileStore(directory: dir), service = OfflineTransport(Data("old".utf8))
        let pin = try await save(store, service)
        let index = dir.appendingPathComponent("index-v1.json")
        try FileManager.default.removeItem(at: index)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        await service.configure(bytes: Data("new".utf8))
        do { _ = try await save(store, service); XCTFail("Manifest commit should fail") } catch { }
        await store.cancelAndDrain()
        let lease = try await store.lease(pin.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("old".utf8))
        let saved = await store.snapshot()
        XCTAssertEqual(saved.first, pin)
        XCTAssertThrowsError(try OfflineFileStore(directory: dir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease.url.path))
    }

    /// Names were once compared by Character, which let a separator through when a combining mark or
    /// joiner sat beside it. A copy saved under such a name could never be opened. It still can't,
    /// but it no longer takes the rest of the library with it.
    func testACopySavedUnderANameHoldingASeparatorFailsAloneAndNeverMakesAPath() async throws {
        let dir = temporaryURL()
        let store = try OfflineFileStore(directory: dir), service = OfflineTransport(Data("kept".utf8))
        let affected = try await save(store, service, "first.txt"), other = try await save(store, service, "second.txt")
        let index = dir.appendingPathComponent("index-v1.json")
        for name in ["docs/\u{200D}join.txt", "saved\\\u{301}name.txt", "../\u{301}above.txt"] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
            var entries = try XCTUnwrap(object["pins"] as? [[String: Any]])
            let position = try XCTUnwrap(entries.firstIndex { $0["id"] as? String == affected.id.uuidString })
            entries[position]["filename"] = name; object["pins"] = entries
            try JSONSerialization.data(withJSONObject: object).write(to: index)
            let reopened = try OfflineFileStore(directory: dir)
            let saved = await reopened.snapshot()
            XCTAssertEqual(Set(saved.map(\.id)), [affected.id, other.id], "The library still opens")
            do { _ = try await reopened.lease(affected.id); XCTFail("\(name.debugDescription) must not become a local path") }
            catch OfflineFileError.damaged { }
            let lease = try await reopened.lease(other.id)
            XCTAssertEqual(try Data(contentsOf: lease.url), Data("kept".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".leases/\u{301}above.txt").path))
        }
    }

    func testInvalidManifestCannotRedirectLocalFilesAndPreservesExistingBytes() async throws {
        let dir = temporaryURL()
        let store = try OfflineFileStore(directory: dir), service = OfflineTransport(Data("kept".utf8))
        let pin = try await save(store, service)
        let index = dir.appendingPathComponent("index-v1.json")
        let original = dir.appendingPathComponent(pin.blobID.uuidString).appendingPathComponent("original")
        let valid = try Data(contentsOf: index)
        for (field, value) in [("filename", "../escaped.txt" as Any), ("byteCount", -1 as Any), ("digest", "bad" as Any)] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
            var entries = try XCTUnwrap(object["pins"] as? [[String: Any]])
            entries[0][field] = value; object["pins"] = entries
            try JSONSerialization.data(withJSONObject: object).write(to: index)
            XCTAssertThrowsError(try OfflineFileStore(directory: dir))
            XCTAssertEqual(try Data(contentsOf: original), Data("kept".utf8))
        }
        try valid.write(to: index)
        let unrelated = dir.appendingPathComponent("keep-me.txt")
        try Data("unrelated".utf8).write(to: unrelated)
        let orphan = dir.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: false)
        _ = try OfflineFileStore(directory: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("unrelated".utf8))
    }

    func testIndexCannotGrowBeyondItsReadableLimitDuringRefresh() async throws {
        let dir = temporaryURL()
        let store = try OfflineFileStore(directory: dir), service = OfflineTransport(Data("old".utf8))
        let first = try await save(store, service)
        var large = profile; large.name = String(repeating: "n", count: 2 * 1_024 * 1_024)
        await service.configure(bytes: Data("new".utf8))
        do {
            _ = try await store.pin(profile: large, entry: entry(), allowedRoot: "/root", service: service)
            XCTFail("Never publish a manifest that the next launch cannot read")
        } catch OfflineFileError.metadataTooLarge { }
        await store.cancelAndDrain()
        let restored = try OfflineFileStore(directory: dir), lease = try await restored.lease(first.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("old".utf8))
    }

    func testLeaseCountIsBoundedAndReleasedLeaseIsRemoved() async throws {
        let store = try OfflineFileStore(directory: temporaryURL()), service = OfflineTransport()
        let pin = try await save(store, service)
        var leases: [OfflineFileLease] = []
        for _ in 0..<4 { leases.append(try await store.lease(pin.id)) }
        do { _ = try await store.lease(pin.id); XCTFail("Readers must be bounded") } catch OfflineFileError.tooManyReaders { }
        let released = leases.removeLast().url
        XCTAssertFalse(FileManager.default.fileExists(atPath: released.path))
        leases.append(try await store.lease(pin.id))
        try await store.remove(pin.id)
        XCTAssertTrue(leases.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
    }

    func testTextPreviewDoesNotReadAnUnboundedOriginal() async throws {
        let store = try OfflineFileStore(directory: temporaryURL())
        let service = OfflineTransport(Data(repeating: 65, count: DocumentPolicy.previewByteLimit + 100))
        let pin = try await save(store, service), lease = try await store.lease(pin.id)
        let preview = try await store.textPreview(lease)
        XCTAssertEqual(preview, .tooLarge)
    }

    func testRouteAssociationIncludesAccountKeyRootAndJumpHostButNotLabel() {
        let key = OfflinePin.routeKey(profile)
        var renamed = profile; renamed.name = "Renamed"; renamed.usesTailscale = true
        XCTAssertEqual(OfflinePin.routeKey(renamed), key)
        var changes: [ConnectionProfile] = []
        var host = profile; host.host = "elsewhere.invalid"; changes.append(host)
        var user = profile; user.username = "another"; changes.append(user)
        var port = profile; port.port = 2222; changes.append(port)
        var identity = profile; identity.identityID = UUID(); changes.append(identity)
        var root = profile; root.startingDirectory = "/other"; changes.append(root)
        var hop = profile; hop.jumpHost = .init(host: "jump.invalid", username: "bastion", identityID: UUID()); changes.append(hop)
        for change in changes { XCTAssertNotEqual(OfflinePin.routeKey(change), key) }
    }
}

/// A local file is read in pieces so that a large one never sits in memory whole. Each block Foundation reads
/// goes to the thread's autorelease pool, so a loop that doesn't empty it holds the file all the same.
///
/// The tests that measure print a `FILE-MEMORY` line. The lifetime peak in it only means something when the test has a
/// process to itself, so select one test at a time to compare builds or devices.
/// `REMOTEFILES_FILE_MEMORY_MIB` changes the size of the file.
final class LocalFileMemoryTests: XCTestCase {
    private static let mebibyte = 1_048_576
    private let size = max(96, Int(ProcessInfo.processInfo.environment["REMOTEFILES_FILE_MEMORY_MIB"] ?? "") ?? 96) * mebibyte

    func testHashingAPDFDoesNotHoldTheFile() throws {
        let url = try largeFile()
        try assertBounded("pdf") { _ in
            XCTAssertEqual(try SavedReadingPosition.revision(forFileAt: url).count, 64)
        }
    }

    func testCheckingAnOfflineFileDoesNotHoldTheFile() throws {
        let url = try largeFile()
        try assertBounded("offline") { sample in
            // Asked before each block is counted.
            let (count, _) = try OfflineFileStore.fingerprint(url, limit: size) { sample(); return false }
            XCTAssertEqual(count, size)
        }
    }

    func testAFileThatChangesWhileItIsCheckedKeepsItsOutcome() throws {
        let url = temporaryURL(), block = 64 * 1_024
        let bytes = Data((0..<(8 * block)).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 11) })
        /// Checks the file with room for twice its size, running `change` once three blocks have been read.
        func check(_ change: () throws -> Bool) throws -> (Int, String) {
            try bytes.write(to: url)
            var asked = 0, failure: Error?
            let result = Result {
                try OfflineFileStore.fingerprint(url, limit: 2 * bytes.count) {
                    asked += 1 // Once before opening the file, then after each block.
                    guard asked == 4 else { return false }
                    do { return try change() } catch { failure = error; return true }
                }
            }
            if let failure { throw failure }
            return try result.get()
        }
        func edit(_ body: (FileHandle) throws -> Void) throws -> Bool {
            let handle = try FileHandle(forWritingTo: url)
            try body(handle); try handle.close()
            return false
        }
        func digest(_ data: Data) -> String { SHA256.hash(data: data).hex }

        XCTAssertTrue(try check { false } == (bytes.count, digest(bytes)))
        XCTAssertThrowsError(try check { true }) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let grown = try check { try edit { try $0.seekToEnd(); try $0.write(contentsOf: Data("more".utf8)) } }
        XCTAssertTrue(grown == (bytes.count + 4, digest(bytes + Data("more".utf8))))
        XCTAssertThrowsError(try check { try edit { try $0.seekToEnd(); try $0.write(contentsOf: bytes + Data("more".utf8)) } }) {
            guard case OfflineFileError.damaged = $0 else { return XCTFail("\($0)") }
        }
        let shrunk = try check { try edit { try $0.truncate(atOffset: UInt64(3 * block + 10)) } }
        XCTAssertTrue(shrunk == (3 * block + 10, digest(bytes.prefix(3 * block + 10))))
        // The file that was opened is the one that is read.
        let replaced = try check { try Data("other".utf8).write(to: url, options: .atomic); return false }
        XCTAssertTrue(replaced == (bytes.count, digest(bytes)))
    }

    /// Runs `body` in a pool of its own, as a task or a dispatch queue does, and measures while that pool is
    /// still full. Heap in use, because the footprint hardly moves once earlier tests have grown the allocator.
    private func assertBounded(_ name: String, file: StaticString = #filePath, line: UInt = #line,
                               _ body: (_ sample: () -> Void) throws -> Void) throws {
        let start = BenchmarkMemory.heapInUse(), lifetime = BenchmarkMemory.lifetimePeakFootprint()
        var most = start
        let sample = { most = max(most, BenchmarkMemory.heapInUse()) }
        let clock = ContinuousClock.now
        try autoreleasepool { try body(sample); sample() }
        let elapsed = clock.elapsedMilliseconds
        func mebibytes(_ bytes: Int) -> String { String(format: "%.1f", Double(bytes) / Double(Self.mebibyte)) }
        print("FILE-MEMORY \(name) file=\(size / Self.mebibyte)MiB heapGrowth=\(mebibytes(most - start))MiB "
              + "lifetimePeak=\(mebibytes(lifetime))->\(mebibytes(BenchmarkMemory.lifetimePeakFootprint()))MiB ms=\(String(format: "%.1f", elapsed))")
        XCTAssertLessThan(most - start, 32 * Self.mebibyte, "Bytes held while reading a file of \(size)", file: file, line: line)
    }

    /// Zeroes that take no room on disk, and as much memory as anything else once read.
    private func largeFile() throws -> URL {
        let url = temporaryURL()
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size)); try handle.close()
        return url
    }
}
