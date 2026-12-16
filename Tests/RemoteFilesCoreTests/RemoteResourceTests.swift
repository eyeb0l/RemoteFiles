import Foundation
import XCTest
import ImageIO
import CoreGraphics
import zlib
import Crypto
import NIOSSH
import NIOCore
@testable import RemoteFilesCore

private actor PixelGate {
    private(set) var started: [Int] = []
    private var suspended: [Int: CheckedContinuation<Void, Never>] = [:]
    private var open = false
    func read(_ size: Int) async throws -> DisplayImage {
        started.append(size)
        if !open { await withCheckedContinuation { suspended[size] = $0 } }
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        return DisplayImage(image: try XCTUnwrap(context.makeImage()))
    }
    func release(_ size: Int) { suspended.removeValue(forKey: size)?.resume() }
    func releaseAll() {
        open = true
        for waiter in suspended.values { waiter.resume() }
        suspended.removeAll()
    }
}

final class RemoteResourceTests: XCTestCase {
    func testFileAndBoundaryErrorsDoNotReportTransportFailure() {
        let local: [Error] = [RemoteFileError.tooLarge(1), RemoteFileError.listingTooLarge, RemoteFileError.invalidPath,
            RemoteFileError.notFound, RemoteFileError.permissionDenied, RemoteFileError.unsupportedFile,
            RemoteResourceError.imageTooLarge, RemoteResourceError.notImage, RemoteResourceError.outsideDocument,
            RemoteDocumentLinkError.outsideConnection, OriginalFileExportError.outsideRoot, CancellationError(),
            URLError(.cancelled), CocoaError(.fileReadNoPermission)]
        for error in local { XCTAssertFalse(SFTPRemoteFileService.isTransportFailure(error), String(describing: error)) }
        let network: [Error] = [RemoteFileError.connectionEnded, RemoteFileError.timedOut, RemoteFileError.unavailable("Offline"),
                                URLError(.networkConnectionLost)]
        for error in network { XCTAssertTrue(SFTPRemoteFileService.isTransportFailure(error), String(describing: error)) }
    }

    func testDecoderBoundsWorkPrioritisesViewerAndRejectsStalePixels() async throws {
        let gate = PixelGate(), file = URL(fileURLWithPath: "/fixture.png")
        let decoder = RemoteImageDecoder { _, size in try await gate.read(size) }
        defer { Task { await gate.releaseAll() } }
        func wait(_ condition: () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await condition()) {
                guard ContinuousClock.now < deadline else { throw CocoaError(.fileReadUnknown) }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func request(_ size: Int) -> Task<DisplayImage, Error> {
            Task { try await decoder.decode(file, maxPixel: size) }
        }
        let first = request(101), second = request(102)
        try await wait { await gate.started.count == 2 }
        let cancelled = request(104)
        try await wait { await decoder.queuedCount == 1 }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("A cancelled waiter must leave the queue") } catch is CancellationError {}
        let third = request(103)
        try await wait { await decoder.queuedCount == 1 }
        let viewer = request(3072)
        try await wait { await decoder.queuedCount == 2 }
        await gate.release(101)
        _ = try await first.value
        try await wait { await gate.started.count == 3 }
        let order = await gate.started
        XCTAssertEqual(order.last, 3072)
        await decoder.invalidate(files: [file])
        await gate.release(102); await gate.release(3072)
        for work in [second, third, viewer] {
            do { _ = try await work.value; XCTFail("Invalidated decode returned pixels") } catch is RemoteImageDecoder.Invalidated {}
        }
        let fresh = request(102)
        try await wait { await gate.started.count == 4 }
        await decoder.clear()
        await gate.releaseAll()
        let clearedPixels = try await fresh.value
        XCTAssertEqual(clearedPixels.image.width, 1)
        // A clear skips repopulating the cache, so the next request decodes again.
        _ = try await decoder.decode(file, maxPixel: 102)
        let calls = await gate.started
        XCTAssertEqual(calls.filter { $0 == 102 }.count, 3)
        XCTAssertFalse(calls.contains(103))
        XCTAssertFalse(calls.contains(104))
    }

    /// A Markdown image can point at any file beside its document, and this cache is on disk.
    func testAnImageReferenceCantPullAKeyOrOtherFileIntoTheDiskCache() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let doc = location
        for name in ["id_rsa", "server.key", ".server.key", "server.pem.txt", "notes.md", "config.yaml"] {
            let service = FixedBytesTransportMock(bytes: Data(SyntheticKey.pem().utf8))
            let resolver = RemoteResourceResolver(service: service, directory: dir)
            do {
                _ = try await resolver.localFile(for: name, in: doc)
                XCTFail("\(name) isn't an image")
            } catch RemoteResourceError.notImage {}
            let left = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for file in left where !file.hasDirectoryPath {
                let bytes = (try? Data(contentsOf: file)) ?? Data()
                XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("BEGIN RSA"), "\(name) left \(file.lastPathComponent)")
            }
        }
    }

    /// Named oddly, or not an extension this app treats as an image, but really an image.
    func testAnImageWithAnUnusualNameStillLoads() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: image) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(image as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let bytes = try Data(contentsOf: image)
        let resolver = RemoteResourceResolver(service: FixedBytesTransportMock(bytes: bytes), directory: dir)
        for name in ["favicon.ico", "logo"] {
            let file = try await resolver.localFile(for: name, in: location)
            XCTAssertEqual(try Data(contentsOf: file), bytes, name)
        }
    }

    /// An older version kept what it fetched, so opening the same reference clears that copy.
    func testACopyAnOlderVersionKeptIsRemoved() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let doc = location
        // A real image is fetched first, to learn where this reference's copy is kept.
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: image) }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(image as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let resolver = RemoteResourceResolver(service: FixedBytesTransportMock(bytes: try Data(contentsOf: image)), directory: dir)
        let kept = try await resolver.localFile(for: "id_rsa", in: doc)
        try Data(SyntheticKey.pem().utf8).write(to: kept)
        let later = RemoteResourceResolver(service: FixedBytesTransportMock(bytes: Data(SyntheticKey.pem().utf8)), directory: dir)
        do {
            _ = try await later.localFile(for: "id_rsa", in: doc)
            XCTFail("It isn't an image")
        } catch RemoteResourceError.notImage {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path))
    }

    private var location: RemoteDocumentLocation {
        .init(profile: .init(name: "Test", host: "mac", username: "reader", identityID: UUID()),
              path: "/Users/iris/wardrobe/data/ui-audit-2026-09-21/audit.md")
    }
    /// The age limit was applied only when something new was fetched, so files from a server no
    /// longer visited stayed for as long as nothing was. It is also applied at launch.
    func testTrimmingRemovesPreviewedFilesPastTheirAgeWithoutAFetch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("old.resource"), fresh = dir.appendingPathComponent("fresh.resource")
        try Data("previewed two days ago".utf8).write(to: old)
        try Data("previewed just now".utf8).write(to: fresh)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: old.path)
        let resolver = RemoteResourceResolver(service: FixedBytesTransportMock(bytes: Data()), directory: dir)
        await resolver.trimCache()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        await RemoteResourceResolver(service: FixedBytesTransportMock(bytes: Data()), directory: dir.appendingPathComponent("missing")).trimCache()
    }

    /// Each window has its own resolver over one folder. Clearing what is kept must not take the
    /// file another window is still receiving.
    func testClearingKeepsATransferAnotherWindowIsPartWayThrough() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let live = RemoteResourceResolver.partialProcessPrefix + UUID().uuidString + ".partial"
        for name in ["kept.resource", "debris-of-an-earlier-process.partial", live] {
            try Data("bytes".utf8).write(to: dir.appendingPathComponent(name))
        }
        await RemoteResourceResolver(service: FixedBytesTransportMock(bytes: Data()), directory: dir).clearCache()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [live])
    }

    /// The transfer left to finish must not put back what the clearing removed, which a trust reset
    /// or a deleted connection asked to be gone from the device.
    func testATransferBegunBeforeAClearingIsNotKeptForLaterReaders() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let document = location // One identity, so one cache key, for both readers.
        let slow = SuspendedDestinationTransportMock()
        let otherWindow = RemoteResourceResolver(service: slow, directory: dir)
        let reading = Task { try await otherWindow.localFile(for: "first.png", in: document) }
        await slow.waitUntilStarted()

        await RemoteResourceResolver(service: FixedBytesTransportMock(bytes: Data()), directory: dir).clearCache()
        let current = Data("from the server trusted now".utf8)
        let later = RemoteResourceResolver(service: FixedBytesTransportMock(bytes: current), directory: dir)
        let fetched = try await later.localFile(for: "first.png", in: document)
        XCTAssertEqual(try Data(contentsOf: fetched), current)

        await slow.release()
        let finished = try await reading.value
        XCTAssertEqual(try Data(contentsOf: finished), Data("first image".utf8), "Its own reader still gets the file")
        XCTAssertNotEqual(fetched, finished)
        XCTAssertEqual(try Data(contentsOf: fetched), current, "Finishing must not remove or replace the copy kept since the clearing")
        let again = try await RemoteResourceResolver(service: FixedBytesTransportMock(bytes: Data("not fetched".utf8)), directory: dir)
            .localFile(for: "first.png", in: document)
        XCTAssertEqual(again, fetched)
        XCTAssertEqual(try Data(contentsOf: again), current)
    }

    private func hostKey() throws -> HostKeyDetails {
        try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
    }
    private func trustStore(in dir: URL) throws -> HostTrustStore {
        try HostTrustStore(fileURL: dir.appendingPathComponent("trust-\(UUID().uuidString).json"))
    }

    /// On iPad, resetting trust disconnects only the window that asked. Another window still
    /// connected to the server goes on reading over the connection that verified the old key. What
    /// it previews then must not become the copy of the key accepted at that address next.
    func testAWindowStillConnectedAfterATrustResetCannotGiveTheNextTrustedServerItsBytes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let document = location // One identity, so one location, for both windows.
        let endpoint = HostEndpoint(host: document.profile.host, port: document.profile.port)
        let trust = try trustStore(in: dir)
        let old = try hostKey(), new = try hostKey()
        try await trust.trustUnknown(endpoint: endpoint, key: old)
        let resetting = AttestingTransportMock(trust: trust, keys: .init(destination: old), bytes: Data("old server, first window".utf8))
        let stillConnected = AttestingTransportMock(trust: trust, keys: .init(destination: old), bytes: Data("from the server no longer trusted".utf8))
        let firstWindow = RemoteResourceResolver(service: resetting, directory: dir.appendingPathComponent("cache"))
        let otherWindow = RemoteResourceResolver(service: stillConnected, directory: dir.appendingPathComponent("cache"))

        // As `AppModel.resetTrust`: the asking window clears what is kept, then the key is forgotten.
        await firstWindow.clearCache()
        try await trust.reset(endpoint: endpoint)
        let previewed = try await otherWindow.localFile(for: "a.png", in: document)
        XCTAssertEqual(try Data(contentsOf: previewed), Data("from the server no longer trusted".utf8), "The connected window still reads its own server")
        // Nor does that window's next look find it, while no key is trusted.
        _ = try await otherWindow.localFile(for: "a.png", in: document)
        var previews = await stillConnected.downloads
        XCTAssertEqual(previews, 2)

        // Its next transfer is still under way when the new key is accepted, so the key trusted
        // when it finishes is the new one, though its bytes came through the old.
        await stillConnected.holdNextDownload()
        let finishing = Task { try await otherWindow.localFile(for: "b.png", in: document) }
        await stillConnected.waitUntilHeld()
        try await trust.trustUnknown(endpoint: endpoint, key: new)
        await stillConnected.release()
        _ = try await finishing.value

        await resetting.reconnect(keys: .init(destination: new), bytes: Data("from the server trusted now".utf8))
        for name in ["a.png", "b.png"] {
            let opened = try await firstWindow.localFile(for: name, in: document)
            XCTAssertEqual(try Data(contentsOf: opened), Data("from the server trusted now".utf8), name)
        }
        let fetched = await resetting.downloads
        XCTAssertEqual(fetched, 2, "No copy from the old key may be served under the new one")
        previews = await stillConnected.downloads
        XCTAssertEqual(previews, 3)
    }

    /// A copy is served only while the key it came through is the one trusted for its server.
    func testACopyIsServedOnlyWhileTheKeyItCameThroughIsTrusted() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let document = location
        let endpoint = HostEndpoint(host: document.profile.host, port: document.profile.port)
        let trust = try trustStore(in: dir)
        let first = try hostKey(), second = try hostKey()
        try await trust.trustUnknown(endpoint: endpoint, key: first)
        let service = AttestingTransportMock(trust: trust, keys: .init(destination: first), bytes: Data("first server".utf8))
        let resolver = RemoteResourceResolver(service: service, directory: dir.appendingPathComponent("cache"))
        let kept = try await resolver.localFile(for: "a.png", in: document)
        let again = try await resolver.localFile(for: "a.png", in: document)
        XCTAssertEqual(again, kept)
        var downloads = await service.downloads
        XCTAssertEqual(downloads, 1, "Served from the cache while its key stays trusted")

        // Not cleared here: only the key decides.
        try await trust.reset(endpoint: endpoint)
        _ = try await resolver.localFile(for: "a.png", in: document)
        downloads = await service.downloads
        XCTAssertEqual(downloads, 2, "With no key trusted, nothing kept may be served")

        try await trust.trustUnknown(endpoint: endpoint, key: second)
        await service.reconnect(keys: .init(destination: second), bytes: Data("second server".utf8))
        let other = try await resolver.localFile(for: "a.png", in: document)
        XCTAssertNotEqual(other, kept)
        XCTAssertEqual(try Data(contentsOf: other), Data("second server".utf8))
        downloads = await service.downloads
        XCTAssertEqual(downloads, 3)

        try await trust.reset(endpoint: endpoint)
        try await trust.trustUnknown(endpoint: endpoint, key: first)
        let back = try await resolver.localFile(for: "a.png", in: document)
        XCTAssertEqual(back, kept)
        XCTAssertEqual(try Data(contentsOf: back), Data("first server".utf8))
        downloads = await service.downloads
        XCTAssertEqual(downloads, 3, "The first key's copy is its own again once that key is trusted again")
    }

    /// The trusted key is asked for when bytes are looked up, not once when a transfer starts:
    /// first-use trust is accepted while the connection is made, after the transfer has begun.
    func testACopyIsKeptUnderTheKeyItsConnectionVerifiedEvenIfAcceptedDuringTheTransfer() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let document = location
        let endpoint = HostEndpoint(host: document.profile.host, port: document.profile.port)
        let trust = try trustStore(in: dir)
        let key = try hostKey()
        let service = AttestingTransportMock(trust: trust, keys: .init(destination: key), bytes: Data("first use".utf8),
                                             acceptOnConnect: endpoint)
        let resolver = RemoteResourceResolver(service: service, directory: dir.appendingPathComponent("cache"))
        let first = try await resolver.localFile(for: "a.png", in: document)
        let second = try await resolver.localFile(for: "a.png", in: document)
        XCTAssertEqual(second, first)
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 1)
    }

    /// Played with no connection, so the trust store alone decides which copy may play.
    func testOfflinePlaybackUsesOnlyACopyFromTheKeyTrustedNow() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let document = location
        let endpoint = HostEndpoint(host: document.profile.host, port: document.profile.port)
        let trust = try trustStore(in: dir)
        let first = try hostKey(), second = try hostKey()
        try await trust.trustUnknown(endpoint: endpoint, key: first)
        let service = AttestingTransportMock(trust: trust, keys: .init(destination: first), bytes: Data("first server".utf8))
        let resolver = RemoteResourceResolver(service: service, directory: dir.appendingPathComponent("cache"))
        let kept = try await resolver.localFileForPreview(for: "a.mp4", in: document)
        await service.setLookupError(RemoteFileError.connectionEnded)
        let offline = try await resolver.localFileForPreview(for: "a.mp4", in: document)
        XCTAssertEqual(offline.file, kept.file, "Its key is still trusted")
        XCTAssertNotNil(offline.connectionFailure)

        try await trust.reset(endpoint: endpoint)
        do {
            _ = try await resolver.localFileForPreview(for: "a.mp4", in: document)
            XCTFail("With no key trusted, nothing kept may play")
        } catch RemoteFileError.connectionEnded { }
        try await trust.trustUnknown(endpoint: endpoint, key: second)
        do {
            _ = try await resolver.localFileForPreview(for: "a.mp4", in: document)
            XCTFail("The first key's copy must not play as the second server's")
        } catch RemoteFileError.connectionEnded { }
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 1)
    }

    /// A jump host's key is part of what the bytes came through.
    func testAJumpHostsKeyIsPartOfWhatACopyIsKeptUnder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var profile = location.profile
        profile.jumpHost = JumpHost(host: "bastion.example", username: "jump", identityID: UUID())
        let document = RemoteDocumentLocation(profile: profile, path: location.path)
        let destination = HostEndpoint.destination(of: profile)
        let hop = try XCTUnwrap(profile.jumpHost), bastion = HostEndpoint(host: hop.host, port: hop.port)
        let trust = try trustStore(in: dir)
        let server = try hostKey(), firstJump = try hostKey(), secondJump = try hostKey()
        try await trust.trustUnknown(endpoint: destination, key: server)
        try await trust.trustUnknown(endpoint: bastion, key: firstJump)
        let service = AttestingTransportMock(trust: trust, keys: .init(destination: server, jumpHost: firstJump), bytes: Data("through the first".utf8))
        let resolver = RemoteResourceResolver(service: service, directory: dir.appendingPathComponent("cache"))
        let kept = try await resolver.localFile(for: "a.png", in: document)
        let again = try await resolver.localFile(for: "a.png", in: document)
        XCTAssertEqual(again, kept)
        var downloads = await service.downloads
        XCTAssertEqual(downloads, 1)

        try await trust.reset(endpoint: bastion)
        _ = try await resolver.localFile(for: "a.png", in: document)
        downloads = await service.downloads
        XCTAssertEqual(downloads, 2, "With the jump host's key not trusted, nothing kept may be served")
        try await trust.trustUnknown(endpoint: bastion, key: secondJump)
        await service.reconnect(keys: .init(destination: server, jumpHost: secondJump), bytes: Data("through the second".utf8))
        let other = try await resolver.localFile(for: "a.png", in: document)
        XCTAssertNotEqual(other, kept)
        XCTAssertEqual(try Data(contentsOf: other), Data("through the second".utf8))
        downloads = await service.downloads
        XCTAssertEqual(downloads, 3)
    }

    /// A connection that cannot name its keys keeps nothing for later readers.
    func testATransferWhoseConnectionCannotNameItsKeysIsNotKept() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let document = location
        let trust = try trustStore(in: dir)
        try await trust.trustUnknown(endpoint: HostEndpoint(host: document.profile.host, port: document.profile.port), key: try hostKey())
        let service = AttestingTransportMock(trust: trust, keys: nil, bytes: Data("unnamed".utf8))
        let resolver = RemoteResourceResolver(service: service, directory: dir.appendingPathComponent("cache"))
        let first = try await resolver.localFile(for: "a.png", in: document)
        XCTAssertEqual(try Data(contentsOf: first), Data("unnamed".utf8), "Its own reader still gets the bytes")
        let second = try await resolver.localFile(for: "a.png", in: document)
        XCTAssertNotEqual(second, first)
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 2)
    }

    /// Copies kept before their names included host keys came through a key nobody recorded.
    func testACopyKeptUnderTheNameBeforeHostKeysIsNeverServed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let document = location
        let trust = try trustStore(in: dir)
        try await trust.trustUnknown(endpoint: HostEndpoint(host: document.profile.host, port: document.profile.port), key: try hostKey())
        let service = AttestingTransportMock(trust: trust, keys: nil, bytes: Data("current".utf8))
        let cache = dir.appendingPathComponent("cache")
        let resolver = RemoteResourceResolver(service: service, directory: cache)
        // Learn this reference's location from where its transfer's own copy was put aside.
        let aside = try await resolver.localFile(for: "a.png", in: document).lastPathComponent
        let key = try XCTUnwrap(aside.split(separator: "-").first)
        let legacy = cache.appendingPathComponent(key + ".resource")
        try Data("kept by the previous scheme".utf8).write(to: legacy)
        let served = try await resolver.localFile(for: "a.png", in: document)
        XCTAssertNotEqual(served.lastPathComponent, legacy.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: served), Data("current".utf8))
        // A refresh removes it, as it does every copy of that reference.
        let removed = await resolver.invalidateResources(["a.png"], in: document)
        XCTAssertEqual(removed.map(\.lastPathComponent), [legacy.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    /// The app reaches its transport through a coalescing wrapper, which must not hide its keys.
    func testTheAppsTransportBindsCopiesToHostKeysAndDemoDoesNot() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sftp = SFTPRemoteFileService(identityStore: IdentityStore(), trustStore: try trustStore(in: dir),
                                         metadataStore: try MetadataStore(fileURL: dir.appendingPathComponent("metadata.json")))
        let app = RemoteResourceResolver(service: CoalescingFileService(base: sftp), directory: dir)
        let direct = RemoteResourceResolver(service: sftp, directory: dir)
        let demo = RemoteResourceResolver(service: CoalescingFileService(base: DemoRemoteFileService()), directory: dir)
        let appBinds = await app.bindsCopiesToHostKeys, directBinds = await direct.bindsCopiesToHostKeys
        let demoBinds = await demo.bindsCopiesToHostKeys
        XCTAssertTrue(appBinds)
        XCTAssertTrue(directBinds)
        XCTAssertFalse(demoBinds)
    }

    /// A connection's key is the one its first exchange verified; a different one later is not
    /// a key its bytes can be said to come through.
    func testAConnectionRecordsOneVerifiedKey() throws {
        let first = try hostKey(), second = try hostKey()
        let verified = VerifiedHostKey()
        XCTAssertNil(verified.value)
        verified.record(first); verified.record(first)
        XCTAssertEqual(verified.value, first)
        verified.record(second)
        XCTAssertNil(verified.value)
        verified.record(first)
        XCTAssertNil(verified.value)
    }

    func testDecoderDownsamplesLargeDimensionsAndRejectsCorruptData() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 4096, height: 1024, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let source = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, source, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let decoded = try await RemoteImageDecoder.shared.decode(file, maxPixel: 400)
        XCTAssertEqual(decoded.image.width, 400)
        XCTAssertEqual(decoded.image.height, 100)
        XCTAssertLessThanOrEqual(decoded.cost, 200_000)
        try Data("not an image".utf8).write(to: file)
        await RemoteImageDecoder.shared.clear()
        do { _ = try await RemoteImageDecoder.shared.decode(file, maxPixel: 400); XCTFail() }
        catch RemoteResourceError.notImage { }
    }

    private func writeImage(_ type: String, to file: URL, side: Int = 16) -> Bool {
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(file as CFURL, type as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }
    private func detectedType(_ file: URL) -> String? {
        CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { CGImageSourceGetType($0) as String? }
    }

    /// ImageIO chooses a decoder from a file's bytes, so its name must not decide what is decoded.
    func testDecoderRefusesFormatsTheAppDoesNotNameWhateverTheFileIsCalled() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let decoder = RemoteImageDecoder()
        var refused: [String] = []
        for type in ["com.adobe.photoshop-image", "public.jpeg-2000", "com.ilm.openexr-image", "com.truevision.tga-image",
                     "public.avif", "com.apple.icns", "public.jpeg-xl", "com.microsoft.dds", "public.pbm"] {
            let file = dir.appendingPathComponent("diagram-\(refused.count).png")
            guard writeImage(type, to: file), let detected = detectedType(file) else { continue }
            XCTAssertFalse(RemoteImageFormat.allowedTypes.contains(detected), "\(type) was read back as \(detected)")
            do {
                _ = try await decoder.decode(file, maxPixel: 400)
                XCTFail("\(type) was decoded from a file named .png")
            } catch RemoteResourceError.notImage { }
            refused.append(type)
        }
        XCTAssertGreaterThanOrEqual(refused.count, 2, "ImageIO wrote too few other formats to prove the rule: \(refused)")

        // The disk cache applies the same rule to a file whose name does not say it is media.
        let photoshop = dir.appendingPathComponent("logo.psd")
        XCTAssertTrue(writeImage("com.adobe.photoshop-image", to: photoshop))
        let cache = dir.appendingPathComponent("cache")
        let resolver = RemoteResourceResolver(service: FixedBytesTransportMock(bytes: try Data(contentsOf: photoshop)), directory: cache)
        do {
            _ = try await resolver.localFile(for: "logo", in: location)
            XCTFail("A Photoshop file is not an image this app displays")
        } catch RemoteResourceError.notImage { }
    }

    func testDecoderAcceptsEveryFormatTheAppNames() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let decoder = RemoteImageDecoder()
        var accepted = Set<String>()
        for type in RemoteImageFormat.allowedTypes.sorted() {
            // The name is deliberately unhelpful: only the contents count.
            let file = dir.appendingPathComponent("image-\(accepted.count).bin")
            guard writeImage(type, to: file) else { continue }
            let decoded = try await decoder.decode(file, maxPixel: 400)
            XCTAssertEqual(decoded.image.width, 16, type)
            accepted.insert(type)
        }
        XCTAssertTrue(accepted.isSuperset(of: ["public.jpeg", "public.png", "public.tiff", "com.compuserve.gif", "com.microsoft.bmp"]),
                      "Only \(accepted.sorted()) could be written and decoded")
        // ImageIO reads WebP but cannot write it: a one-pixel lossless file.
        let webp = dir.appendingPathComponent("pixel.bin")
        try XCTUnwrap(Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==")).write(to: webp)
        XCTAssertEqual(detectedType(webp), "org.webmproject.webp")
        let pixel = try await decoder.decode(webp, maxPixel: 400)
        XCTAssertEqual(pixel.image.width, 1)
    }

    /// One-bit greyscale and all black: real pixels that compress to a few kilobytes. ImageIO
    /// reports no size at all for a file that only declares large dimensions.
    private func blackPNG(width: Int, height: Int) throws -> Data {
        func bytes(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        func chunk(_ type: String, _ payload: Data) -> Data {
            let checked = Data(type.utf8) + payload
            let checksum = checked.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(checked.count)) }
            return bytes(UInt32(payload.count)) + checked + bytes(UInt32(checksum))
        }
        let rows = Data(count: (1 + (width + 7) / 8) * height)
        var length = compressBound(uLong(rows.count))
        var packed = Data(count: Int(length))
        let status = packed.withUnsafeMutableBytes { output in
            rows.withUnsafeBytes { input in
                compress2(output.bindMemory(to: Bytef.self).baseAddress, &length,
                          input.bindMemory(to: Bytef.self).baseAddress, uLong(rows.count), 9)
            }
        }
        XCTAssertEqual(status, Z_OK)
        return Data([137, 80, 78, 71, 13, 10, 26, 10])
            + chunk("IHDR", bytes(UInt32(width)) + bytes(UInt32(height)) + Data([1, 0, 0, 0, 0]))
            + chunk("IDAT", packed.prefix(Int(length))) + chunk("IEND", Data())
    }

    func testDecoderRefusesSourcesWithTooManyPixelsBeforeDecodingThem() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let decoder = RemoteImageDecoder()
        for (width, height) in [(9_000, 9_000), (32_769, 16), (16, 32_769), (20_000, 20_000)] {
            try blackPNG(width: width, height: height).write(to: file)
            do {
                _ = try await decoder.decode(file, maxPixel: 400)
                XCTFail("\(width) x \(height) was decoded")
            } catch RemoteResourceError.imageTooLarge { }
        }
        // 48-megapixel phone photos and 61-megapixel camera photos are within the limit.
        XCTAssertTrue(RemoteImageFormat.isWithinLimits(width: 8_064, height: 6_048))
        XCTAssertTrue(RemoteImageFormat.isWithinLimits(width: 9_504, height: 6_336))
        XCTAssertTrue(RemoteImageFormat.isWithinLimits(width: 8_000, height: 8_000))
        XCTAssertFalse(RemoteImageFormat.isWithinLimits(width: 8_001, height: 8_000))
        XCTAssertFalse(RemoteImageFormat.isWithinLimits(width: .nan, height: 8))
        XCTAssertFalse(RemoteImageFormat.isWithinLimits(width: 0, height: 8))
    }

    /// Valid RGB PNG with uncompressed DEFLATE rows. The fixture has actual image
    /// bytes over 70 MB rather than padding, and generation retains only one row.
    private func largePNG(at file: URL) throws {
        let width = 7000, height = 3500
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        func bytes(_ value: UInt32) -> Data {
            var bigEndian = value.bigEndian
            return withUnsafeBytes(of: &bigEndian) { Data($0) }
        }
        func chunk(_ type: String, _ payload: Data) throws {
            let kind = Data(type.utf8)
            var checksum = kind.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(kind.count)) }
            if !payload.isEmpty {
                checksum = payload.withUnsafeBytes { crc32(checksum, $0.bindMemory(to: Bytef.self).baseAddress, uInt(payload.count)) }
            }
            var framed = bytes(UInt32(payload.count))
            framed.append(kind); framed.append(payload); framed.append(bytes(UInt32(checksum)))
            try handle.write(contentsOf: framed)
        }
        try handle.write(contentsOf: Data([137, 80, 78, 71, 13, 10, 26, 10]))
        var header = bytes(UInt32(width)); header.append(bytes(UInt32(height)))
        header.append(contentsOf: [8, 2, 0, 0, 0])
        try chunk("IHDR", header)
        try chunk("IDAT", Data([0x78, 0x01])) // zlib header, no compression.
        var row = Data([0]) // PNG filter: none.
        for _ in 0..<width { row.append(contentsOf: [42, 125, 190]) }
        let length = UInt16(row.count)
        var checksum = adler32(0, nil, 0)
        for index in 0..<height {
            checksum = row.withUnsafeBytes { adler32(checksum, $0.bindMemory(to: Bytef.self).baseAddress, uInt(row.count)) }
            var block = Data([index == height - 1 ? 1 : 0,
                              UInt8(truncatingIfNeeded: length), UInt8(truncatingIfNeeded: length >> 8),
                              UInt8(truncatingIfNeeded: ~length), UInt8(truncatingIfNeeded: ~length >> 8)])
            block.append(row)
            try chunk("IDAT", block)
        }
        try chunk("IDAT", bytes(UInt32(checksum)))
        try chunk("IEND", Data())
    }

    func testSeventyMegabyteImageUsesBoundedDisplayPixels() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        try largePNG(at: file)
        let bytes = try XCTUnwrap(file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertGreaterThan(bytes, 70_000_000)
        let decoder = RemoteImageDecoder()
        let inline = try await decoder.decode(file, maxPixel: 1600)
        XCTAssertEqual(inline.image.width, 1600)
        XCTAssertEqual(inline.image.height, 800)
        XCTAssertLessThanOrEqual(inline.cost, 6 * 1024 * 1024)
        let viewer = try await decoder.decode(file, maxPixel: 3072)
        XCTAssertEqual(viewer.image.width, 3072)
        XCTAssertEqual(viewer.image.height, 1536)
        XCTAssertLessThanOrEqual(viewer.cost, 20 * 1024 * 1024)
        print("Large image: sourceBytes=\(bytes), inlineDecodedBytes=\(inline.cost), viewerDecodedBytes=\(viewer.cost), platform=\(ProcessInfo.processInfo.operatingSystemVersionString)")
    }

    func testRelativePathsAndBoundary() throws {
        let doc = location, root = doc.resourceRoot
        for value in ["01-wardrobe-before.png", "./01-wardrobe-before.png", "images/../01-wardrobe-before.png", root + "/01-wardrobe-before.png"] {
            XCTAssertEqual(try RemoteResourcePath.resolve(value, relativeTo: doc), root + "/01-wardrobe-before.png")
        }
        XCTAssertEqual(try RemoteResourcePath.resolve("images/caf%C3%A9%20one.png", relativeTo: doc), root + "/images/café one.png")
        for value in ["../../secret.png", "../secret.png", "%2e%2e/secret.png", "images/../../secret.png", "/etc/a.png", "//host/a.png", "https://host/a.png", "file:///a", "data:image/png,a", "a.png?q=1", "a.png#x", "%00.png", "%2Fetc/a", "a%5Cb.png"] {
            XCTAssertThrowsError(try RemoteResourcePath.resolve(value, relativeTo: doc), value)
        }
        XCTAssertFalse(RemoteResourcePath.contains(root + "-other/a.png", in: root))
    }
    func testParsedImagesPreserveOrderAndKeepURLsOutOfTextual() throws {
        let parts = try DocumentPolicy.remoteMarkdownParts("# Heading\n\n![one](./foo.png)\n\nAfter **bold** ![two](images/bar.png) end.\n\n[unsafe](file:///secret)")
        let references = parts.compactMap { part -> String? in if case .image(let ref, _) = part.content { return ref }; return nil }
        XCTAssertEqual(references, ["./foo.png", "images/bar.png"])
        for part in parts {
            if case .text(let value) = part.content {
                XCTAssertFalse(value.runs.contains { $0.imageURL != nil || $0.link != nil })
            }
        }
    }
    func testDownloadSizeFormattingAndUnknownTotals() {
        let locale = Locale(identifier: "en_GB")
        let progress = DownloadProgress(receivedBytes: 18_400_000, totalBytes: 63_100_000)
        XCTAssertEqual(progress.sizeLabel(locale: locale), "18.4 MB / 63.1 MB")
        XCTAssertEqual(progress.fraction!, 18.4 / 63.1, accuracy: 0.0001)
        XCTAssertEqual(DownloadProgress(receivedBytes: 18_400_000).sizeLabel(locale: locale), "18.4 MB downloaded")
        XCTAssertNil(DownloadProgress(receivedBytes: 20, totalBytes: 10).fraction)
        XCTAssertEqual(DownloadProgress(totalBytes: 0).sizeLabel(locale: locale), "0 bytes / 0 bytes")
        XCTAssertEqual(DownloadProgress(totalBytes: 0, isComplete: true).fraction, 1)
    }
    func testChunkProgressSharedCancellationAndCacheCompletion() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ProgressTransportMock()
        let resolver = RemoteResourceResolver(service: CoalescingFileService(base: service), directory: dir)
        let doc = location
        let cancelled = ProgressRecorder(), surviving = ProgressRecorder()
        let first = Task { try await resolver.localFile(for: "a.mp4", in: doc, progress: { await cancelled.record($0) }) }
        let second = Task { try await resolver.localFile(for: "a.mp4", in: doc, progress: { await surviving.record($0) }) }
        try await Task.sleep(for: .milliseconds(150))
        first.cancel()
        do { _ = try await first.value; XCTFail("Cancelled waiter must leave") } catch is CancellationError { }
        let atCancellation = await cancelled.values
        XCTAssertFalse(atCancellation.isEmpty)
        let file = try await second.value
        let updates = await surviving.values
        XCTAssertTrue(updates.contains { $0.receivedBytes > 0 && !$0.isComplete }, "Forward live progress, not only final size")
        XCTAssertEqual(updates.last, .init(receivedBytes: 12, totalBytes: 12, isComplete: true))
        let after = await cancelled.values
        XCTAssertEqual(after, atCancellation, "Cancelled observers cannot receive later chunk updates")
        XCTAssertEqual(try Data(contentsOf: file).count, 12)
        let cached = ProgressRecorder()
        _ = try await resolver.localFile(for: "a.mp4", in: doc, progress: { await cached.record($0) })
        let cacheUpdates = await cached.values, downloads = await service.downloads
        XCTAssertEqual(cacheUpdates, [.init(receivedBytes: 12, totalBytes: 12, isComplete: true)])
        XCTAssertEqual(downloads, 1)
    }

    func testOpenFileReportsMissingStaleAbsolutePathBeforeFolderRestriction() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock(lookupError: RemoteFileError.notFound)
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = RemoteDocumentLocation(profile: location.profile,
            path: "/Users/iris/Developer/wardrobe/data/ui-audit-2026-09-21/audit.md")
        let stalePath = "/Users/iris/wardrobe/data/ui-audit-2026-09-21/02-item-before.png"
        do {
            _ = try await resolver.localFile(for: stalePath, in: doc)
            XCTFail("Automatic loading must still reject the stale outside-folder reference")
        } catch RemoteResourceError.outsideDocument { }
        let automaticLookups = await service.lookups
        XCTAssertTrue(automaticLookups.isEmpty, "Automatic previews must not probe other folders")
        do {
            _ = try await resolver.localFileForOpening(for: stalePath, in: doc)
            XCTFail("An explicit opening must identify the missing target")
        } catch RemoteResourceError.missingFile(let path) {
            XCTAssertEqual(path, stalePath)
            XCTAssertTrue(RemoteResourceError.missingFile(path).localizedDescription.contains("File not found"))
        }
        let lookups = await service.lookups, downloads = await service.downloads
        XCTAssertEqual(lookups, [stalePath])
        XCTAssertEqual(downloads, 0)
    }
    func testOpenFileCannotDownloadAnExistingFileOutsideDocumentFolder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        do {
            _ = try await resolver.localFileForOpening(for: "/other/image.png", in: location)
            XCTFail("A metadata lookup must not widen download access")
        } catch RemoteResourceError.outsideDocument { }
        let lookups = await service.lookups, downloads = await service.downloads
        XCTAssertEqual(lookups, ["/other/image.png"])
        XCTAssertEqual(downloads, 0)
    }
    func testCertificateFilesNeverEnterTheDiskCacheAsImages() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        for reference in ["server.pem", ".server.key.pem", "identity.p12", "chain.CRT"] {
            do {
                _ = try await resolver.localFile(for: reference, in: location)
                XCTFail("Reading \(reference) as an image would keep its bytes on disk")
            } catch RemoteResourceError.notImage { }
        }
        do {
            _ = try await resolver.localFileForOpening(for: "server.pem", in: location)
            XCTFail("Opening the same reference from its button must refuse it too")
        } catch RemoteResourceError.notImage { }
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 0)
    }
    func testOpenFileRejectsUnsafeReferencesWithoutServerAccess() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        for reference in ["https://host/a.png", "file:///a.png", "data:image/png,a", "//host/a.png", "%2F%2Fhost/a.png",
                          "a.png?q=1", "a.png#x", "%00.png", "a%5Cb.png", "/../a.png"] {
            do {
                _ = try await resolver.localFileForOpening(for: reference, in: location)
                XCTFail("Unsafe reference accepted: \(reference)")
            } catch RemoteResourceError.outsideDocument { }
        }
        let lookups = await service.lookups, downloads = await service.downloads
        XCTAssertTrue(lookups.isEmpty)
        XCTAssertEqual(downloads, 0)
    }
    func testExistenceCheckUsesExactDecodedRemotePath() throws {
        let doc = location
        XCTAssertEqual(try RemoteResourcePath.pathForExistenceCheck("images/../caf%C3%A9%20one.png", relativeTo: doc),
                       doc.resourceRoot + "/café one.png")
        XCTAssertEqual(try RemoteResourcePath.pathForExistenceCheck("../outside.png", relativeTo: doc),
                       RemotePath.parent(of: doc.resourceRoot) + "/outside.png")
        XCTAssertEqual(try RemoteResourcePath.pathForExistenceCheck("/old/./images/../one.png", relativeTo: doc), "/old/one.png")
        XCTAssertEqual(try RemoteResourcePath.pathForExistenceCheck("%252e%252e.png", relativeTo: doc),
                       doc.resourceRoot + "/%2e%2e.png")
    }
    func testOpenFileChecksExistenceEvenWhenImageBytesAreCached() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        _ = try await resolver.localFileForOpening(for: "a.png", in: doc)
        await service.setLookupError(RemoteFileError.notFound)
        do {
            _ = try await resolver.localFileForOpening(for: "a.png", in: doc)
            XCTFail("Cached bytes must not hide a missing remote target during explicit opening")
        } catch RemoteResourceError.missingFile(let path) {
            XCTAssertEqual(path, doc.resourceRoot + "/a.png")
        }
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 1)
    }
    func testFreshMediaCacheDoesNotHideAFailedSecurityCheck() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        _ = try await resolver.localFile(for: "a.mp4", in: doc)
        let identity = IdentityMetadata(name: "Locked", publicKey: "fixture", fingerprint: "fixture",
                                        requiresPassphrase: true, keychainReference: "fixture")
        let errors: [Error] = [HostTrustError.invalidStore, IdentityError.missingSecret,
            ConnectionIdentityUnlockRequired(identity: identity), RemoteFileError.authenticationFailed,
            RemoteFileError.permissionDenied, RemoteFileError.notFound, RemoteResourceError.outsideDocument,
            RemoteFileError.securityFailure("Key exchange refused"), RemoteFileError.operationFailed("File refused"),
            RemoteDocumentLinkError.outsideConnection, IOError(errnoCode: EACCES, reason: "local refusal")]
        for expected in errors {
            await service.setLookupError(expected)
            do {
                _ = try await service.resolveEntry(profile: doc.profile, path: doc.resourceRoot + "/a.mp4")
                XCTFail("The simulated connection check must fail")
            } catch { }
            do {
                _ = try await resolver.localFileForPreview(for: "a.mp4", in: doc)
                XCTFail("A fresh cached media file must not hide \(expected)")
            } catch {
                if case RemoteFileError.notFound = expected {
                    guard case RemoteResourceError.missingFile(let path) = error else { return XCTFail("Expected missing-file guidance, got \(error)") }
                    XCTAssertEqual(path, doc.resourceRoot + "/a.mp4")
                } else {
                    XCTAssertEqual(String(reflecting: type(of: error)), String(reflecting: type(of: expected)))
                    XCTAssertEqual(error.localizedDescription, expected.localizedDescription)
                }
            }
        }
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 1, "Rejected previews must not redownload or discard the useful bytes")
    }

    func testFreshMediaCachePreservesPlaybackButReportsConnectivityFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        let first = try await resolver.localFileForPreview(for: "a.mp4", in: doc)
        XCTAssertNil(first.connectionFailure)
        let modified = try FileManager.default.attributesOfItem(atPath: first.file.path)[.modificationDate] as? Date
        for error in [RemoteFileError.unavailable("Offline"), .timedOut, .connectionEnded] {
            await service.setLookupError(error)
            let recorder = ProgressRecorder()
            let cached = try await resolver.localFileForPreview(for: "a.mp4", in: doc, progress: { await recorder.record($0) })
            XCTAssertEqual(cached.file, first.file)
            XCTAssertEqual(cached.connectionFailure?.localizedDescription, error.localizedDescription)
            XCTAssertEqual(try Data(contentsOf: cached.file), Data("image bytes".utf8))
            let progress = await recorder.values
            XCTAssertEqual(progress.last?.isComplete, true)
            XCTAssertEqual(progress.last?.receivedBytes, 11)
            let attributes = try FileManager.default.attributesOfItem(atPath: cached.file.path)
            XCTAssertEqual(attributes[.modificationDate] as? Date, modified, "Offline playback must not extend freshness")
        }
        for code in [ECONNRESET, EPIPE] {
            await service.setLookupError(IOError(errnoCode: code, reason: "fixture"))
            let cached = try await resolver.localFileForPreview(for: "a.mp4", in: doc)
            XCTAssertEqual(cached.file, first.file)
            guard case .connectionEnded? = cached.connectionFailure else { return XCTFail("Reset went unreported") }
        }
        await service.setLookupError(nil)
        let recovered = try await resolver.localFileForPreview(for: "a.mp4", in: doc, allowCachedFallback: false)
        XCTAssertEqual(recovered.file, first.file)
        XCTAssertNil(recovered.connectionFailure)
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 1)
    }

    func testMediaConnectivityFallbackRequiresFreshBytesAndPermissionToUseThem() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        let file = try await resolver.localFile(for: "a.mp4", in: doc)
        await service.setLookupError(RemoteFileError.timedOut)
        for (reference, allowed) in [("missing.mp4", true), ("a.mp4", false)] {
            do {
                _ = try await resolver.localFileForPreview(for: reference, in: doc, allowCachedFallback: allowed)
                XCTFail("Unavailable or security-blocked cache must not play")
            } catch RemoteFileError.timedOut { }
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -301)], ofItemAtPath: file.path)
        do {
            _ = try await resolver.localFileForPreview(for: "a.mp4", in: doc)
            XCTFail("Expired cache must not be silently treated as fresh")
        } catch RemoteFileError.timedOut { }
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 1, "Fallback must never initiate an unchecked transfer")
    }

    func testMediaConnectivityFallbackKeepsCanonicalAndSizeLimits() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        let file = try await resolver.localFile(for: "a.mp4", in: doc)
        await service.setLookupError(RemoteFileError.timedOut)
        let restricted = RemoteDocumentLocation(profile: doc.profile, path: doc.path, canonicalRoot: doc.resourceRoot)
        do {
            _ = try await resolver.localFileForPreview(for: "a.mp4", in: restricted)
            XCTFail("Saved results must never bypass canonical server checks")
        } catch RemoteFileError.timedOut { }
        let smaller = RemoteResourceResolver(service: service, directory: dir, fileLimit: 10)
        do {
            _ = try await smaller.localFileForPreview(for: "a.mp4", in: doc)
            XCTFail("Cached bytes must obey this resolver's file limit")
        } catch RemoteFileError.timedOut { }
        let smallerDisk = RemoteResourceResolver(service: service, directory: dir, diskLimit: 10)
        do {
            _ = try await smallerDisk.localFileForPreview(for: "a.mp4", in: doc)
            XCTFail("Cached bytes must obey this resolver's disk limit")
        } catch RemoteFileError.timedOut { }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testMediaCheckCancellationCannotFallBackToFreshBytes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock(lookupDelay: .seconds(30))
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        _ = try await resolver.localFile(for: "a.mp4", in: doc)
        let task = Task { try await resolver.localFileForPreview(for: "a.mp4", in: doc) }
        let deadline = ContinuousClock.now + .seconds(30)
        while await service.lookups.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must not become offline playback") } catch is CancellationError { }
    }

    func testMediaPreviewRechecksRedirectedPathInsteadOfTrustingFreshBytes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = VersionedResourceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        _ = try await resolver.localFile(for: "a.mp4", in: doc)
        await service.redirectLookups(to: "/outside/a.mp4")
        _ = try await resolver.localFileForPreview(for: "a.mp4", in: doc)
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 2, "A redirect must pass through the bounded canonical download path again")
    }

    func testOpenFilePreservesPermissionErrors() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock(lookupError: RemoteFileError.unavailable("Permission denied."))
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        do {
            _ = try await resolver.localFileForOpening(for: "/other/image.png", in: location)
            XCTFail()
        } catch RemoteFileError.unavailable(let message) {
            XCTAssertEqual(message, "Permission denied.")
        }
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 0)
    }
    func testOpenFileCancelsPendingMetadataLookup() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageExistenceTransportMock(lookupDelay: .seconds(10))
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        let task = Task { try await resolver.localFileForOpening(for: "a.png", in: doc) }
        for _ in 0..<100 {
            if await !service.lookups.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch is CancellationError { }
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 0)
    }
    func testDedupAndIndependentCancellationAndDiskHit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        let first = Task { try await resolver.localFile(for: "a.png", in: doc) }
        let second = Task { try await resolver.localFile(for: "./a.png", in: doc) }
        try await Task.sleep(for: .milliseconds(50)); first.cancel()
        do { _ = try await first.value; XCTFail("Cancelled subscriber must leave promptly") } catch is CancellationError { }
        let file = try await second.value
        XCTAssertEqual(try Data(contentsOf: file), Data("image bytes".utf8))
        _ = try await resolver.localFile(for: "a.png", in: doc)
        let count = await service.downloads
        XCTAssertEqual(count, 1)
        let listed = await service.listings
        XCTAssertEqual(listed, 0, "Image resolution must not download/list sibling directories")
    }
    func testLivePreviewVersionOverridesFreshCacheEvenForSameSizeRewrite() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = VersionedResourceTransportMock(), document = location
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let first = try await resolver.localFileForPreview(for: "a.png", in: document)
        XCTAssertEqual(try Data(contentsOf: first.file), Data("version one".utf8))
        _ = try await resolver.localFileForPreview(for: "a.png", in: document)
        let before = await service.downloads
        XCTAssertEqual(before, 1)
        await service.update(Data("version two".utf8), modifiedAt: Date(timeIntervalSince1970: 2_000))
        let refreshed = try await resolver.localFileForPreview(for: "a.png", in: document)
        XCTAssertEqual(try Data(contentsOf: refreshed.file), Data("version two".utf8))
        let after = await service.downloads
        XCTAssertEqual(after, 2)

        await service.update(Data("unversioned".utf8), modifiedAt: nil)
        _ = try await resolver.localFile(for: "b.png", in: document)
        await service.update(Data("version now".utf8), modifiedAt: Date(timeIntervalSince1970: 3_000))
        let versioned = try await resolver.localFileForPreview(for: "b.png", in: document)
        XCTAssertEqual(try Data(contentsOf: versioned.file), Data("version now".utf8))
    }

    func testStaleCopyRevalidatesWithMetadataBeforeTransferringAgain() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = VersionedResourceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir, freshness: 0)
        let doc = location
        let first = try await resolver.localFile(for: "a.png", in: doc)
        let unchanged = try await resolver.localFile(for: "a.png", in: doc)
        XCTAssertEqual(unchanged, first)
        XCTAssertEqual(try Data(contentsOf: unchanged), Data("version one".utf8))
        var downloads = await service.downloads, lookups = await service.lookups
        XCTAssertEqual(downloads, 1, "A matching size and modification time must reuse the cached bytes")
        XCTAssertEqual(lookups, 1)
        await service.update(Data("version two".utf8), modifiedAt: Date(timeIntervalSince1970: 2_000))
        let changed = try await resolver.localFile(for: "a.png", in: doc)
        XCTAssertEqual(try Data(contentsOf: changed), Data("version two".utf8))
        downloads = await service.downloads; lookups = await service.lookups
        XCTAssertEqual(downloads, 2)
        XCTAssertEqual(lookups, 2)
    }
    func testRevalidationDownloadsWhenMetadataPointsOutsideDocumentFolder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = VersionedResourceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir, freshness: 0)
        let doc = location
        _ = try await resolver.localFile(for: "a.png", in: doc)
        // Same size and time, but the link now resolves elsewhere: only a full download rechecks the boundary.
        await service.redirectLookups(to: "/etc/a.png")
        _ = try await resolver.localFile(for: "a.png", in: doc)
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 2)
    }
    func testLastWaiterCancelsTransferAndCanRetry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        let task = Task { try await resolver.localFile(for: "a.png", in: doc) }
        try await Task.sleep(for: .milliseconds(50)); task.cancel()
        do { _ = try await task.value; XCTFail() } catch is CancellationError { }
        _ = try await resolver.localFile(for: "a.png", in: doc)
        let count = await service.downloads
        XCTAssertEqual(count, 2)
    }
    func testQueuedTransfersRunTwoAtATimeInOrderAndCancelledWaiterTakesNoSlot() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ScopedResourceTransportMock(blockDownloads: true)
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location, root = doc.resourceRoot
        func path(_ name: String) -> String { root + "/" + name }
        let a = Task { try await resolver.localFile(for: "a.png", in: doc) }
        // Task creation order does not guarantee actor arrival order. Establish
        // the first active transfer before asserting the queue's FIFO behavior.
        try await service.waitForDownloads(1)
        let b = Task { try await resolver.localFile(for: "b.png", in: doc) }
        try await service.waitForDownloads(2)
        // Queue c, d and e behind the two active transfers, in that order.
        var queued: [Task<URL, Error>] = []
        for name in ["c.png", "d.png", "e.png"] {
            queued.append(Task { try await resolver.localFile(for: name, in: doc) })
            try await Task.sleep(for: .milliseconds(30))
        }
        var started = await service.downloads.count
        XCTAssertEqual(started, 2, "Only two transfers may stream at once")
        queued[1].cancel()
        do { _ = try await queued[1].value; XCTFail("A queued waiter must leave promptly when cancelled") } catch is CancellationError { }
        await service.release(path: path("a.png"), occurrence: 1)
        _ = try await a.value
        try await service.waitForDownloads(3)
        await service.release(path: path("b.png"), occurrence: 1)
        _ = try await b.value
        try await service.waitForDownloads(4)
        // Give a leaked slot time to show up as an extra transfer.
        try await Task.sleep(for: .milliseconds(50))
        let order = await service.downloads
        XCTAssertEqual(order, [path("a.png"), path("b.png"), path("c.png"), path("e.png")],
                       "Freed slots go to waiters in order, skipping the cancelled one")
        await service.release(path: path("c.png"), occurrence: 1)
        await service.release(path: path("e.png"), occurrence: 1)
        _ = try await queued[0].value; _ = try await queued[2].value
        // Both slots are free again: two new transfers start at once.
        let f = Task { try await resolver.localFile(for: "f.png", in: doc) }
        let g = Task { try await resolver.localFile(for: "g.png", in: doc) }
        try await service.waitForDownloads(6)
        started = await service.downloads.count
        XCTAssertEqual(started, 6)
        await service.release(path: path("f.png"), occurrence: 1)
        await service.release(path: path("g.png"), occurrence: 1)
        _ = try await f.value; _ = try await g.value
    }
    func testScopedRefreshPreservesUnrelatedDocumentsAndConnections() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ScopedResourceTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        let sibling = RemoteDocumentLocation(profile: doc.profile, path: doc.resourceRoot + "/other.md")
        let otherConnection = location
        _ = try await resolver.localFile(for: "a.png", in: doc)
        let unrelated = try await resolver.localFile(for: "b.png", in: sibling)
        let otherProfile = try await resolver.localFile(for: "a.png", in: otherConnection)
        await service.setBytes(Data("updated".utf8))
        let invalidated = await resolver.invalidateResources(["a.png", "./a.png", "../outside.png"], in: doc)
        XCTAssertEqual(invalidated.count, 1, "Normalize aliases and reject outside-folder references")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherProfile.path))
        let refreshed = try await resolver.localFile(for: "a.png", in: doc)
        XCTAssertEqual(try Data(contentsOf: refreshed), Data("updated".utf8))
        _ = try await resolver.localFile(for: "b.png", in: sibling)
        _ = try await resolver.localFile(for: "a.png", in: otherConnection)
        let count = await service.downloads.count
        XCTAssertEqual(count, 4, "Only the refreshed document resource downloads again")
        // Explicit references invalidate disk entries even after a resolver restart.
        let restarted = RemoteResourceResolver(service: service, directory: dir)
        await restarted.invalidateResources(["b.png"], in: sibling)
        _ = try await restarted.localFile(for: "b.png", in: sibling)
        let afterRestart = await service.downloads.count
        XCTAssertEqual(afterRestart, 5)
    }
    func testScopedRefreshKeepsSharedAndUnrelatedFlightsAliveWithoutPublishingStaleBytes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ScopedResourceTransportMock(blockDownloads: true)
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        let sibling = RemoteDocumentLocation(profile: doc.profile, path: doc.resourceRoot + "/other.md")
        let old = Task { try await resolver.localFile(for: "a.png", in: doc) }
        try await service.waitForDownloads(1)
        let shared = Task { try await resolver.localFile(for: "./a.png", in: sibling) }
        let unrelated = Task { try await resolver.localFile(for: "b.png", in: sibling) }
        try await service.waitForDownloads(2)
        // Let the shared consumer join before advancing the generation.
        try await Task.sleep(for: .milliseconds(30))
        await resolver.invalidateResources(["a.png"], in: doc)
        await service.setBytes(Data("updated".utf8))
        let refreshed = Task { try await resolver.localFile(for: "a.png", in: doc) }
        await service.release(path: doc.resourceRoot + "/b.png", occurrence: 1)
        let unrelatedFile = try await unrelated.value
        XCTAssertEqual(try Data(contentsOf: unrelatedFile), Data("original".utf8))
        try await service.waitForDownloads(3)
        await service.release(path: doc.resourceRoot + "/a.png", occurrence: 2)
        let freshFile = try await refreshed.value
        XCTAssertEqual(try Data(contentsOf: freshFile), Data("updated".utf8))
        await service.release(path: doc.resourceRoot + "/a.png", occurrence: 1)
        let oldFile = try await old.value, sharedFile = try await shared.value
        XCTAssertEqual(oldFile, sharedFile, "Documents sharing an asset still share their original transfer")
        XCTAssertNotEqual(oldFile, freshFile)
        XCTAssertEqual(try Data(contentsOf: oldFile), Data("original".utf8))
        let current = try await resolver.localFile(for: "a.png", in: sibling)
        XCTAssertEqual(try Data(contentsOf: current), Data("updated".utf8), "An older flight must not overwrite the refreshed cache")
        let count = await service.downloads.count
        XCTAssertEqual(count, 3)
    }
    func testDecoderInvalidationPreservesUnrelatedImagesEvenWithIdenticalFileTimestamps() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = dir.appendingPathComponent("first.png"), second = dir.appendingPathComponent("second.png")
        func writeImage(_ file: URL, width: Int) throws {
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 2, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: file.path)
        }
        try writeImage(first, width: 2); try writeImage(second, width: 3)
        let decoder = RemoteImageDecoder()
        _ = try await decoder.decode(first, maxPixel: 100)
        let unrelated = try await decoder.decode(second, maxPixel: 100)
        try writeImage(first, width: 5)
        await decoder.invalidate(files: [first])
        let refreshed = try await decoder.decode(first, maxPixel: 100)
        let retained = try await decoder.decode(second, maxPixel: 100)
        XCTAssertEqual(refreshed.image.width, 5)
        XCTAssertTrue(unrelated.image === retained.image, "Scoped invalidation retains unrelated decoded pixels")
    }
    func testCacheSurvivesRenamesButNeverCrossesAccounts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location
        let first = try await resolver.localFile(for: "a.png", in: doc)
        var renamed = doc.profile
        renamed.name = "Renamed"; renamed.startingDirectory = "/Users/iris"; renamed.usesTailscale.toggle()
        renamed.host = renamed.host.uppercased()
        let reused = try await resolver.localFile(for: "a.png", in: .init(profile: renamed, path: doc.path))
        XCTAssertEqual(reused, first)
        var downloads = await service.downloads
        XCTAssertEqual(downloads, 1, "Display-only edits must keep cached bytes")
        for change in [{ (p: inout ConnectionProfile) in p.username = "other" }, { $0.port = 2222 },
                       { $0.host = "other-mac" }, { $0.identityID = UUID() }] {
            var other = doc.profile; change(&other)
            _ = try await resolver.localFile(for: "a.png", in: .init(profile: other, path: doc.path))
        }
        downloads = await service.downloads
        XCTAssertEqual(downloads, 5, "A different account, endpoint or identity must never share bytes")
        var tunneled = doc.profile
        tunneled.jumpHost = JumpHost(host: "bastion.example", username: "jump", identityID: UUID())
        let routed = try await resolver.localFile(for: "a.png", in: .init(profile: tunneled, path: doc.path))
        XCTAssertNotEqual(routed, first, "Direct and tunneled private hostnames must not share cached bytes")
        var normalized = tunneled; normalized.jumpHost?.host = "BASTION.EXAMPLE"
        let sameRoute = try await resolver.localFile(for: "a.png", in: .init(profile: normalized, path: doc.path))
        XCTAssertEqual(sameRoute, routed)
        for change in [{ (p: inout JumpHost) in p.host = "other-bastion.example" }, { $0.port = 2222 },
                       { $0.username = "another-jump-account" }, { $0.identityID = UUID() }] {
            var other = tunneled, hop = try XCTUnwrap(tunneled.jumpHost)
            change(&hop); other.jumpHost = hop
            _ = try await resolver.localFile(for: "a.png", in: .init(profile: other, path: doc.path))
        }
        downloads = await service.downloads
        XCTAssertEqual(downloads, 10, "Every jump endpoint, account and identity has isolated cached resources")
        let directAgain = try await resolver.localFile(for: "a.png", in: doc)
        XCTAssertEqual(directAgain, first, "Direct connections retain their existing cache keys")
    }
    func testDiskBudgetAndProfileIsolation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = ImageTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir, diskLimit: 15)
        let doc = location
        _ = try await resolver.localFile(for: "a.png", in: doc)
        _ = try await resolver.localFile(for: "b.png", in: doc)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "resource" }
        XCTAssertEqual(files.count, 1)
        _ = try await resolver.localFile(for: "b.png", in: location)
        let count = await service.downloads
        XCTAssertEqual(count, 3, "Different connection identities must never share cached bytes")
    }
    func testCacheIsProtectedBeforeTransferAndRevalidatedBeforeHit() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o755])
        let stale = dir.appendingPathComponent(UUID().uuidString + ".partial")
        try Data("abandoned".utf8).write(to: stale)
        let service = ProtectedDestinationTransportMock()
        let resolver = RemoteResourceResolver(service: service, directory: dir)
        let doc = location

        let file = try await resolver.localFile(for: "protected.png", in: doc)

        XCTAssertFalse(fm.fileExists(atPath: stale.path), "Previous-lifecycle partials must be removed before transfer")
        let capturedAttributes = await service.destinationAttributes
        let observed = try XCTUnwrap(capturedAttributes)
        XCTAssertEqual(observed[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual(((observed[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)
        var directoryAttributes = try fm.attributesOfItem(atPath: dir.path)
        XCTAssertEqual(((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o700)
        XCTAssertEqual(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        #if os(iOS)
        // iOS Simulator can accept protection attributes without reporting a
        // Data Protection class; physical devices must report `.complete`.
        if let protection = observed[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, .complete)
        }
        if let protection = directoryAttributes[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, .complete)
        }
        #endif

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let reused = try await resolver.localFile(for: "protected.png", in: doc)
        XCTAssertEqual(reused, file)
        directoryAttributes = try fm.attributesOfItem(atPath: dir.path)
        let fileAttributes = try fm.attributesOfItem(atPath: file.path)
        XCTAssertEqual(((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o700)
        XCTAssertEqual(((fileAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 1)

        let outside = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: outside) }
        try Data("not cached".utf8).write(to: outside)
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: outside)
        let replaced = try await resolver.localFile(for: "protected.png", in: doc)
        XCTAssertEqual(replaced, file)
        XCTAssertEqual(try Data(contentsOf: replaced), Data("protected image".utf8))
        XCTAssertEqual(try Data(contentsOf: outside), Data("not cached".utf8), "Cache validation must not follow a substituted symlink")
        let redownloads = await service.downloads
        XCTAssertEqual(redownloads, 2)
    }

    func testSharedCacheSweepPreservesAnotherResolverActivePartial() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let suspendedService = SuspendedDestinationTransportMock()
        let firstResolver = RemoteResourceResolver(service: suspendedService, directory: dir)
        let first = Task { try await firstResolver.localFile(for: "first.png", in: location) }
        await suspendedService.waitUntilStarted()

        let secondService = ProtectedDestinationTransportMock()
        let secondResolver = RemoteResourceResolver(service: secondService, directory: dir)
        let second = try await secondResolver.localFile(for: "second.png", in: location)
        XCTAssertEqual(try Data(contentsOf: second), Data("protected image".utf8))
        XCTAssertEqual(
            try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "partial" }.count,
            1,
            "A second window must not sweep an active same-process transfer"
        )

        await suspendedService.release()
        let firstFile = try await first.value
        XCTAssertEqual(try Data(contentsOf: firstFile), Data("first image".utf8))
        XCTAssertTrue(try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .allSatisfy { $0.pathExtension != "partial" })
    }
}
private actor ImageExistenceTransportMock: RemoteFileService {
    private var lookupError: Error?
    private let lookupDelay: Duration
    private(set) var lookups: [String] = []
    private(set) var downloads = 0
    init(lookupError: Error? = nil, lookupDelay: Duration = .zero) {
        self.lookupError = lookupError; self.lookupDelay = lookupDelay
    }
    func setLookupError(_ error: Error?) { lookupError = error }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        lookups.append(path)
        try await Task.sleep(for: lookupDelay)
        if let lookupError { throw lookupError }
        return .init(name: RemotePath.name(of: path), path: path, kind: .file)
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        downloads += 1
        try Data("image bytes".utf8).write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file)
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}
private actor FixedBytesTransportMock: RemoteFileService {
    let bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        try bytes.write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: UInt64(bytes.count))
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}

private actor ImageTransportMock: RemoteFileService {
    var downloads = 0
    var listings = 0
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        downloads += 1
        try await Task.sleep(for: .milliseconds(180))
        try Task.checkCancellation()
        try Data("image bytes".utf8).write(to: destination)
        return .init(name: "a.png", path: path, kind: .file, size: 11)
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { listings += 1; throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}

private actor ProtectedDestinationTransportMock: RemoteFileService {
    private(set) var downloads = 0
    private(set) var destinationAttributes: [FileAttributeKey: Any]?
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String,
                      destination: URL, limit: Int) async throws -> RemoteEntry {
        downloads += 1
        destinationAttributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data("protected image".utf8))
        return .init(name: "protected.png", path: path, kind: .file, size: 15)
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}

private actor SuspendedDestinationTransportMock: RemoteFileService {
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String,
                      destination: URL, limit: Int) async throws -> RemoteEntry {
        started = true
        let waiters = startedWaiters
        startedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { releaseContinuation = $0 }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data("first image".utf8))
        return .init(name: "first.png", path: path, kind: .file, size: 11)
    }

    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}

actor ProgressRecorder {
    var values: [DownloadProgress] = []
    func record(_ value: DownloadProgress) { values.append(value) }
}
private actor ProgressTransportMock: RemoteFileService {
    var downloads = 0
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL,
                      limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        downloads += 1
        await progress(.init(totalBytes: 12))
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        for count in [4, 8, 12] {
            try await Task.sleep(for: .milliseconds(100))
            try Task.checkCancellation()
            try handle.write(contentsOf: Data(repeating: 1, count: 4))
            await progress(.init(receivedBytes: UInt64(count), totalBytes: 12))
        }
        await progress(.init(receivedBytes: 12, totalBytes: 12, isComplete: true))
        return .init(name: "a.mp4", path: path, kind: .file, size: 12)
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}

/// Controlled transfers let refresh tests finish an old generation after the new one.
private actor ScopedResourceTransportMock: RemoteFileService {
    private var bytes = Data("original".utf8)
    private let blockDownloads: Bool
    private var gates: [String: CheckedContinuation<Void, Never>] = [:]
    private(set) var downloads: [String] = []
    init(blockDownloads: Bool = false) { self.blockDownloads = blockDownloads }
    func setBytes(_ value: Data) { bytes = value }
    func waitForDownloads(_ count: Int) async throws {
        for _ in 0..<200 {
            if downloads.count >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw RemoteFileError.unavailable("Timed out waiting for controlled resource transfers")
    }
    func release(path: String, occurrence: Int) { gates.removeValue(forKey: path + ":" + String(occurrence))?.resume() }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        let snapshot = bytes
        downloads.append(path)
        let occurrence = downloads.filter { $0 == path }.count
        if blockDownloads {
            await withCheckedContinuation { gates[path + ":" + String(occurrence)] = $0 }
        }
        try Task.checkCancellation()
        try snapshot.write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: UInt64(snapshot.count))
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}

private actor VersionedResourceTransportMock: RemoteFileService {
    private var bytes = Data("version one".utf8)
    private var modifiedAt: Date? = Date(timeIntervalSince1970: 1_000)
    private var lookupPath: String?
    private(set) var downloads = 0
    private(set) var lookups = 0
    func update(_ value: Data, modifiedAt date: Date?) { bytes = value; modifiedAt = date }
    func redirectLookups(to path: String) { lookupPath = path }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        lookups += 1
        let canonical = lookupPath ?? path
        return .init(name: RemotePath.name(of: canonical), path: canonical, kind: .file, size: UInt64(bytes.count), modifiedAt: modifiedAt)
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        downloads += 1
        try bytes.write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: UInt64(bytes.count), modifiedAt: modifiedAt)
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}

/// One window's connection: it verified `keys` when it connected, whatever is trusted since.
private actor AttestingTransportMock: RemoteFileService, HostKeyAttesting {
    private let trust: HostTrustStore
    private var keys: ServerHostKeys?
    private var bytes: Data
    private var lookupError: Error?
    /// Accepts the session's key on first use while connecting, as the app's trust prompt does.
    private let acceptOnConnect: HostEndpoint?
    private(set) var downloads = 0
    private var holdsNext = false
    private var held: CheckedContinuation<Void, Never>?
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    init(trust: HostTrustStore, keys: ServerHostKeys?, bytes: Data, acceptOnConnect: HostEndpoint? = nil) {
        self.trust = trust; self.keys = keys; self.bytes = bytes; self.acceptOnConnect = acceptOnConnect
    }
    /// The next transfer stops, with its bytes written, until `release`.
    func holdNextDownload() { holdsNext = true }
    func waitUntilHeld() async {
        guard held == nil else { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }
    func release() { held?.resume(); held = nil }
    func reconnect(keys: ServerHostKeys?, bytes: Data) { self.keys = keys; self.bytes = bytes }
    func setLookupError(_ error: Error?) { lookupError = error }
    func trustedHostKeys(for profile: ConnectionProfile) async -> ServerHostKeys? { await trust.trustedKeys(for: profile) }
    func attestedDownloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> AttestedDownload {
        if let acceptOnConnect, let key = keys?.destination { try await trust.trustUnknown(endpoint: acceptOnConnect, key: key) }
        let verified = keys
        let entry = try await downloadFile(profile: profile, path: path, allowedRoot: allowedRoot, destination: destination, limit: limit)
        if holdsNext {
            holdsNext = false
            await withCheckedContinuation { continuation in
                held = continuation
                heldWaiters.forEach { $0.resume() }; heldWaiters.removeAll()
            }
        }
        return AttestedDownload(entry: entry, hostKeys: verified)
    }
    func attestedDownloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                                      limit: Int, progress: @escaping DownloadProgressHandler) async throws -> AttestedDownload {
        throw RemoteFileError.unsupportedFile
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        if let lookupError { throw lookupError }
        return .init(name: RemotePath.name(of: path), path: path, kind: .file)
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        downloads += 1
        try bytes.write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: UInt64(bytes.count))
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}
