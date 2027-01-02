#if os(iOS)
import XCTest
import Foundation
import SwiftUI
import UIKit
import enum SwiftUI.ScenePhase
import UniformTypeIdentifiers
import Crypto
import NIOSSH
@testable import RemoteFilesCore
@testable import RemoteFilesUI

private actor BackgroundExportService: RemoteFileService {
    private var blocked: CheckedContinuation<Void, Error>?
    private(set) var destination: URL?
    private(set) var disconnects = 0
    private(set) var downloads = 0
    private var bytes = Data("old server bytes".utf8)
    private var downloadFailure: Error?
    func failDownloads(_ error: Error) { downloadFailure = error }
    func setBytes(_ data: Data) { bytes = data }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        .init(path: path, entries: [])
    }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        // Fixture paths: names with an extension are files, the rest are folders.
        .init(name: RemotePath.name(of: path), path: path, kind: RemotePath.name(of: path).contains(".") ? .file : .directory)
    }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { bytes }
    /// Chosen files use the exact canonical contract; like the real transports, confine the
    /// path to its root, then transfer exactly as an ordinary download.
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        guard RemoteResourcePath.contains(path, in: canonicalRoot) else { throw RemoteDocumentLinkError.outsideConnection }
        return try await downloadFile(profile: profile, path: path, allowedRoot: canonicalRoot, destination: destination, limit: limit)
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String,
                      destination: URL, limit: Int) async throws -> RemoteEntry {
        downloads += 1
        if let downloadFailure { throw downloadFailure }
        self.destination = destination
        try bytes.write(to: destination)
        if disconnects == 0 {
            // Intentionally ignore task cancellation; only transport teardown retires it.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in blocked = continuation }
        }
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: UInt64(bytes.count))
    }
    func disconnect() {
        disconnects += 1
        bytes = Data("changed server bytes\r\n東京  ".utf8)
        blocked?.resume(throwing: CancellationError()); blocked = nil
    }
    func waiting() -> Bool { blocked != nil }
}

private actor NestedDisconnectService: RemoteFileService {
    private var readWaiter: CheckedContinuation<Data, Never>?
    private var closeWaiter: CheckedContinuation<Void, Never>?
    private(set) var disconnects = 0
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { .init(path: path, entries: []) }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { .init(name: "report.md", path: path, kind: .file) }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data {
        // Simulate an uncooperative completed request racing with explicit transport teardown.
        await withCheckedContinuation { readWaiter = $0 }
    }
    func disconnect() async {
        disconnects += 1
        readWaiter?.resume(returning: Data("late bytes".utf8)); readWaiter = nil
        await withCheckedContinuation { closeWaiter = $0 }
    }
    func reading() -> Bool { readWaiter != nil }
    func closing() -> Bool { closeWaiter != nil }
    func finishClose() { closeWaiter?.resume(); closeWaiter = nil }
}

private actor DisconnectKeyInstaller: PublicKeyInstalling {
    private(set) var cancellations = 0
    func install(_ request: PublicKeyInstallationRequest, password: String) async throws -> PublicKeyInstallationResult { .installed }
    func cancelAll() { cancellations += 1 }
}

private actor MediaConnectionService: FakeFileService {
    private var failure: Error?
    private var held: CheckedContinuation<Void, Never>?
    private var holdNext = false
    private(set) var downloads = 0
    func fail(_ error: Error?) { failure = error }
    func holdNextCheck() { holdNext = true }
    func isWaiting() -> Bool { held != nil }
    func release() { held?.resume(); held = nil }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        if holdNext {
            holdNext = false
            await withCheckedContinuation { held = $0 }
        }
        if let failure { throw failure }
        return .init(name: RemotePath.name(of: path), path: path, kind: .file)
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        downloads += 1
        try Data("cached media".utf8).write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: 12)
    }
}

/// One window's transport. A download whose path is held waits until it is released or its task is
/// cancelled, as a managed transfer drains when its worker is. `disconnect` only counts: in these tests one
/// service is both a window's browsing and its download transport, and closing browsing must not look like
/// stopping a download.
private actor WindowDownloadService: RemoteFileService {
    private var held: Set<String> = []
    private var failures: [String: Error] = [:]
    private(set) var waiting: [String] = []
    private(set) var cancelled: [String] = []
    func hold(_ path: String) { held.insert(path) }
    func release(_ path: String) { held.remove(path) }
    func fail(_ path: String, with error: Error) { failures[path] = error }
    /// Chosen files use the exact canonical contract, as in `BackgroundExportService`.
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        guard RemoteResourcePath.contains(path, in: canonicalRoot) else { throw RemoteDocumentLinkError.outsideConnection }
        return try await downloadFile(profile: profile, path: path, allowedRoot: canonicalRoot, destination: destination, limit: limit)
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        if let failure = failures[path] { throw failure }
        if held.contains(path) {
            waiting.append(path)
            defer { waiting.removeAll { $0 == path } }
            do { while held.contains(path) { try await Task.sleep(for: .milliseconds(10)) } }
            catch { cancelled.append(path); throw CancellationError() }
        }
        try Data("bytes".utf8).write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: 5)
    }
    func disconnect() {}
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { .init(path: path, entries: []) }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { Data() }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        .init(name: RemotePath.name(of: path), path: path, kind: .directory)
    }
}

/// Downloads that need a key, as the SFTP transport does: an encrypted key that isn't unlocked asks for its
/// passphrase. `disconnect()` locks every key, as `SFTPRemoteFileService.disconnect()` does; closing the
/// session while keeping unlocked identities does not. One path can be held to keep the queue busy.
private actor KeyedDownloadService: RemoteFileService, RemoteFileSessionClosing {
    private let identities: IdentityStore
    private var keys: [UUID: IdentityMetadata] = [:]
    private var held: Set<String> = []
    private(set) var finished: [String] = []
    init(identities: IdentityStore) { self.identities = identities }
    func know(_ keys: [IdentityMetadata]) { self.keys = Dictionary(uniqueKeysWithValues: keys.map { ($0.id, $0) }) }
    func hold(_ path: String) { held.insert(path) }
    func release(_ path: String) { held.remove(path) }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL,
                              limit: Int, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        guard RemoteResourcePath.contains(path, in: canonicalRoot) else { throw RemoteDocumentLinkError.outsideConnection }
        return try await downloadFile(profile: profile, path: path, allowedRoot: canonicalRoot, destination: destination, limit: limit)
    }
    func downloadFile(profile: ConnectionProfile, path: String, allowedRoot: String, destination: URL, limit: Int) async throws -> RemoteEntry {
        while held.contains(path) { try await Task.sleep(for: .milliseconds(10)) }
        if let id = profile.identityID, let key = keys[id] {
            do { _ = try await identities.unlock(key) }
            catch IdentityError.missingPassphrase { throw ConnectionIdentityUnlockRequired(identity: key) }
        }
        try Data("bytes".utf8).write(to: destination)
        finished.append(path)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: 5)
    }
    func disconnect() async { await identities.clearSession() }
    func closeSessionPreservingUnlockedIdentities() {}
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { .init(path: path, entries: []) }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { Data() }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry {
        .init(name: RemotePath.name(of: path), path: path, kind: .directory)
    }
}

private actor EditorTestService: FakeFileService, KeyExchangeReporting, RemoteFileSessionClosing {
    private var errors: [Error]
    private let hold: Bool
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var profiles: [ConnectionProfile] = []
    private(set) var closes = 0
    private(set) var disconnects = 0
    var waiting: Bool { waiter != nil }

    init(errors: [Error] = [], hold: Bool = false) { self.errors = errors; self.hold = hold }

    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        XCTAssertEqual(path, profile.startingDirectory)
        profiles.append(profile)
        if !errors.isEmpty { throw errors.removeFirst() }
        // A late success, even after cancellation, must never reach the form.
        if hold { await withCheckedContinuation { waiter = $0 } }
        return DirectorySnapshot(path: "/canonical", entries: [.init(name: "file", path: "/canonical/file", kind: .file)])
    }

    func keyExchange(of connectionID: UUID) -> ConnectionKeyExchange? {
        guard disconnects == 0, profiles.last?.id == connectionID else { return nil }
        return ConnectionKeyExchange(destination: "mlkem768x25519-sha256", jumpHost: "curve25519-sha256")
    }

    func closeSessionPreservingUnlockedIdentities() { closes += 1 }
    func disconnect() async {
        disconnects += 1
        waiter?.resume(); waiter = nil
    }
}

@MainActor final class ConnectionEditorTests: XCTestCase {
    private func setup() async throws -> (AppModel, ConnectionProfile) {
        let model = try AppModel(directory: temporaryURL(), identities: EncryptedKeyFixture.makeStore())
        let key = try await EncryptedKeyFixture.importKey(into: model.identities)
        try await model.addIdentity(key)
        model.sheet = .connection(nil)
        let profile = ConnectionProfile(name: "Private label", host: "private.invalid", port: 23456, username: "alice",
                                        identityID: key.id, startingDirectory: "/private/docs",
                                        jumpHost: JumpHost(host: "jump.invalid", username: "bob", identityID: key.id))
        return (model, profile)
    }

    private func assertUnsaved(_ model: AppModel) async {
        let saved = await model.metadataStore.snapshot()
        XCTAssertTrue(saved.connections.isEmpty)
        XCTAssertTrue(model.metadata.connections.isEmpty)
        XCTAssertTrue(model.connectionStates.isEmpty)
        XCTAssertEqual(model.sheet?.id, "connection")
        XCTAssertEqual(model.sessionRevision, 0)
        XCTAssertNil(model.errorMessage)
    }

    func testOpenSSHVerifiesThenListsUnsavedDraftWithoutReusingTheBrowsingSession() async throws {
        let fixture = try OpenSSHFixture()
        let secrets = FixtureIdentitySecrets()
        let model = try AppModel(directory: temporaryURL(), identities: IdentityStore(secretStore: secrets))
        let key = try await model.identities.generate(name: "Test Connection")
        try fixture.authorize(key.publicKey)
        try await model.addIdentity(key)
        model.sheet = .connection(nil)
        let profile = ConnectionProfile(name: "Unsaved", host: fixture.endpoint.host, port: fixture.port,
            username: fixture.username, identityID: key.id, startingDirectory: fixture.directory + "/root-alias")
        let test = ConnectionTest(profile: profile, model: model, identities: IdentityStore(secretStore: secrets))
        test.start()
        await test.operation?.value
        guard case .trust(let endpoint, let presented) = test.prompt else {
            return XCTFail(test.failure?.message ?? "Expected verification before listing")
        }
        let hostKey = try String(contentsOfFile: fixture.directory + "/host.pub", encoding: .utf8)
        let expected = try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: hostKey))
        guard endpoint == fixture.endpoint, presented == expected else { return XCTFail("Unexpected fixture host key") }
        try await model.trust.trustUnknown(endpoint: endpoint, key: expected)
        test.resolvedPrompt()
        test.promptDismissed()
        await test.operation?.value
        let result = try XCTUnwrap(test.success, test.failure?.message ?? "No listing")
        XCTAssertEqual(result.path, fixture.files)
        XCTAssertGreaterThan(result.count, 0)
        XCTAssertNotNil(result.exchange)
        XCTAssertFalse(test.running)
        await assertUnsaved(model)
    }

    func testListsDraftAndReportsCanonicalPathAndNegotiationBeforeClosing() async throws {
        let (model, profile) = try await setup()
        let service = EditorTestService()
        let test = ConnectionTest(profile: profile, model: model, service: service)
        test.start()
        await test.operation?.value
        let profiles = await service.profiles, disconnects = await service.disconnects
        XCTAssertEqual(profiles, [profile])
        XCTAssertEqual(test.success?.path, "/canonical")
        XCTAssertEqual(test.success?.count, 1)
        XCTAssertEqual(test.success?.exchange?.isPostQuantum, false)
        XCTAssertFalse(test.running)
        XCTAssertEqual(disconnects, 1)
        await assertUnsaved(model)
    }

    func testFailedCheckStillAllowsSavingAnUnverifiedHost() async throws {
        let (model, profile) = try await setup()
        let service = EditorTestService(errors: [RemoteFileError.timedOut])
        let test = ConnectionTest(profile: profile, model: model, service: service)
        test.start()
        await test.operation?.value
        XCTAssertFalse(test.running)
        XCTAssertTrue(try XCTUnwrap(test.failure).message.contains("timed out"))
        let disconnects = await service.disconnects
        XCTAssertEqual(disconnects, 1)
        await assertUnsaved(model)
        let saved = await ConnectionEditor.save(profile, in: model)
        let library = await model.metadataStore.snapshot(), trust = await model.trust.trustedKeys(for: profile)
        XCTAssertTrue(saved)
        XCTAssertEqual(library.connections, [profile])
        XCTAssertNil(trust)
    }

    func testCancellationClosesBlockedListingAndRejectsItsLateResult() async throws {
        let (model, profile) = try await setup()
        let service = EditorTestService(hold: true)
        let test = ConnectionTest(profile: profile, model: model, service: service)
        test.start()
        let listing = test.operation
        try await waitUntil { await service.waiting }
        XCTAssertTrue(test.running)
        test.cancel()
        await test.operation?.value
        await listing?.value
        let disconnects = await service.disconnects
        XCTAssertEqual(disconnects, 1)
        XCTAssertNil(test.success)
        XCTAssertNil(test.failure)
        XCTAssertFalse(test.running)
        await assertUnsaved(model)
    }

    func testVerificationRetriesOnlyAfterChildDismissalAndKeepsTheEditor() async throws {
        let (model, profile) = try await setup()
        let endpoint = HostEndpoint.destination(of: profile)
        let old = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        let key = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        let service = EditorTestService(errors: [
            HostTrustError.changed(endpoint: endpoint, previous: old, current: key),
            HostTrustError.unknown(endpoint: endpoint, key: key)
        ])
        let test = ConnectionTest(profile: profile, model: model, service: service)
        test.start()
        for (index, expected) in ["changed", "trust"].enumerated() {
            await test.operation?.value
            XCTAssertEqual(test.prompt?.id, expected)
            XCTAssertTrue(test.running)
            await assertUnsaved(model)
            test.resolvedPrompt()
            XCTAssertNil(test.prompt)
            let attempts = await service.profiles
            XCTAssertEqual(attempts.count, index + 1)
            test.promptDismissed()
        }
        await test.operation?.value
        XCTAssertNotNil(test.success)
        let attempts = await service.profiles, closes = await service.closes, disconnects = await service.disconnects
        XCTAssertEqual(attempts, [profile, profile, profile])
        XCTAssertEqual(closes, 2)
        XCTAssertEqual(disconnects, 1)
        await assertUnsaved(model)
    }

    func testRealTransportRequestsLockedJumpIdentityAndSwipeDismissalStopsTest() async throws {
        let (model, profile) = try await setup()
        let store = EncryptedKeyFixture.makeStore()
        let jumpKey = try await EncryptedKeyFixture.importKey(into: store)
        try await model.addIdentity(jumpKey)
        var draft = profile
        draft.jumpHost?.identityID = jumpKey.id
        let test = ConnectionTest(profile: draft, model: model, identities: store)
        test.start()
        await test.operation?.value
        guard case .unlock(let key) = test.prompt else { return XCTFail("Missing child unlock prompt") }
        XCTAssertEqual(key.id, jumpKey.id)
        try await EncryptedKeyFixture.unlock(key, in: store)
        test.prompt = nil
        test.promptDismissed()
        await test.operation?.value
        let unlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
        XCTAssertFalse(unlocked)
        XCTAssertFalse(test.running)
        await assertUnsaved(model)
    }

    func testSessionSignInDraftNeedsOnlyTheJumpIdentityAndPreservesTheMethod() throws {
        for method in [ConnectionAuthMethod.password, .keyboardInteractive] {
            let key = UUID()
            var draft = ConnectionDraft(defaultIdentity: key)
            draft.name = "Files"; draft.host = "files.invalid"; draft.username = "reader"
            draft.authMethod = method
            let direct = try XCTUnwrap(draft.connection)
            XCTAssertNil(direct.identityID)
            XCTAssertTrue(ConnectionEditor.valid(direct, identities: []))
            XCTAssertEqual(ConnectionDraft(existing: direct, defaultIdentity: key).connection, direct)
            draft.useJumpHost = true
            draft.jumpHost = "jump.invalid"; draft.jumpUsername = "proxy"
            draft.jumpIdentityID = nil
            XCTAssertNil(draft.connection)
            draft.jumpIdentityID = key
            let routed = try XCTUnwrap(draft.connection)
            XCTAssertNil(routed.identityID)
            XCTAssertEqual(routed.identityIDs, [key])
            XCTAssertEqual(ConnectionDraft(existing: routed).connection, routed)
        }
    }

    func testNewIdentityPreservesAllFieldsAndNeverReplacesASelection() throws {
        var draft = ConnectionDraft()
        draft.name = " Files "; draft.host = "server.invalid"; draft.port = "2222"
        draft.username = "account"; draft.directory = "~/My Folder"
        draft.useJumpHost = true; draft.jumpHost = "jump.invalid"; draft.jumpUsername = "proxy"
        draft.jumpPort = "2223"; draft.requirePostQuantum = true
        let key = IdentityMetadata(name: "Created", publicKey: "fixture", fingerprint: "fixture",
                                   requiresPassphrase: true, keychainReference: "fixture")
        var expected = draft
        expected.identityID = key.id; expected.jumpIdentityID = key.id
        draft.createdKey(key)
        XCTAssertEqual(draft, expected)
        draft.createdKey(IdentityMetadata(name: "Other", publicKey: "other", fingerprint: "other",
                                          requiresPassphrase: true, keychainReference: "other"))
        XCTAssertEqual(draft, expected)
        XCTAssertEqual(draft.connection?.startingDirectory, "~/My Folder")
    }

    func testStartingDirectoryPreservesHomeSyntaxForTestingAndSaving() async throws {
        let (model, profile) = try await setup()
        var draft = ConnectionDraft(existing: profile)
        for path in ["", "/srv/files", "~", "~/", "~/My Folder", "~/docs/", "~/\u{301}file", "~/東京"] {
            draft.directory = "  \(path)  "
            XCTAssertEqual(draft.connection?.startingDirectory, path)
        }
        draft.directory = " ~/My Folder "
        let value = try XCTUnwrap(draft.connection)
        let service = EditorTestService()
        let test = ConnectionTest(profile: value, model: model, service: service)
        test.start()
        await test.operation?.value
        let requests = await service.profiles
        XCTAssertEqual(requests.map(\.startingDirectory), ["~/My Folder"])
        await assertUnsaved(model)
        let saved = await ConnectionEditor.save(value, in: model)
        let library = await model.metadataStore.snapshot()
        XCTAssertTrue(saved)
        XCTAssertEqual(library.connections.map(\.startingDirectory), ["~/My Folder"])
    }

    func testMalformedHomePathsAreRejectedBeforeTestingOrSaving() async throws {
        let (model, profile) = try await setup()
        var draft = ConnectionDraft(existing: profile)
        let keys = model.metadata.identities
        for path in ["~other", "~other/docs", "~//x", "~/./docs", "~/../files", "~/docs/..",
                     "  ~/../files ", "~/a\u{600}/../docs", "~/docs\0extra", "/bad\tpath", "~/docs\n",
                     "~/docs\u{7f}", "~/\u{80}name", "~/name\u{85}", "~/\u{9f}/docs", "~/a\u{301}//b"] {
            draft.directory = path
            XCTAssertNil(draft.connection, path)
            var malformed = profile
            malformed.startingDirectory = path
            XCTAssertFalse(ConnectionEditor.valid(malformed, identities: keys), path)
            let problems = ConnectionEditor.problems(name: draft.name, host: draft.host, username: draft.username,
                identityID: draft.identityID, port: draft.port, useJumpHost: false, jumpHost: "", jumpUsername: "",
                jumpIdentityID: nil, jumpPort: "", identities: keys, directory: path)
            XCTAssertEqual(Set(problems.keys), [.directory], path)
            let saved = await ConnectionEditor.save(malformed, in: model)
            XCTAssertFalse(saved)
            XCTAssertEqual(model.errorMessage, problems[.directory])
        }
        let library = await model.metadataStore.snapshot()
        XCTAssertTrue(library.connections.isEmpty)
    }

    private struct KeyboardCoverProbe: View {
        @FocusedValue(\.keyboardCommandsCovered) var covered
        let record: (Bool?) -> Void
        var body: some View {
            Color.clear.onChange(of: covered, initial: true) { _, value in record(value) }
        }
    }

    func testEveryChildPromptCoversUnderlyingKeyboardCommands() async throws {
        let (model, profile) = try await setup()
        let test = ConnectionTest(profile: profile, model: model, identities: EncryptedKeyFixture.makeStore())
        let endpoint = HostEndpoint.destination(of: profile)
        let old = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        let key = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        let identity = try XCTUnwrap(model.metadata.identities.first)
        let prompts: [AppModel.Sheet] = [.trust(endpoint, key), .changed(endpoint, old, key), .unlock(identity)]
        for prompt in prompts {
            var covered: Bool?
            let window = try TestWindow.show(ConnectionTestPrompt(model: model, test: test, prompt: prompt)
                .background { KeyboardCoverProbe { covered = $0 } })
            defer { window.close() }
            try await waitUntil("keyboard commands covered by \(prompt.id)") { covered == true }
            XCTAssertEqual(model.sheet?.id, "connection")
        }
    }

    func testDiagnosticsOnlyContainSafeCategories() async throws {
        let (model, profile) = try await setup()
        let secret = "password=secret data\nError: forged server response"
        let clipboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: clipboard.name) }
        for (error, reason) in [(RemoteFileError.authenticationFailed, "SSH authentication"),
                                (.unavailable(secret), "Network"), (.permissionDenied, "Starting directory"),
                                (.operationFailed(secret), "SFTP"), (.securityFailure(secret), "SSH verification")] {
            let failure = ConnectionTest.Failure(error, profile: profile)
            XCTAssertTrue(failure.message.contains(reason))
            XCTAssertTrue(failure.diagnostics.contains(reason))
            failure.copyDiagnostics(to: clipboard)
            let copied = try XCTUnwrap(clipboard.string)
            XCTAssertEqual(copied, failure.diagnostics)
            XCTAssertEqual(copied.split(separator: "\n").count, 6)
            for value in [profile.name, profile.host, profile.username, String(profile.port), profile.startingDirectory,
                          "jump.invalid", "bob", "secret", "forged", model.metadata.identities[0].keychainReference, try XCTUnwrap(profile.identityID).uuidString] {
                XCTAssertFalse(copied.contains(value))
            }
            failure.copyDiagnostics(to: clipboard, now: Date().addingTimeInterval(-SourceClipboard.lifetime - 5))
            XCTAssertFalse(clipboard.hasStrings)
        }
    }
}

@MainActor final class AppModelLifecycleTests: XCTestCase {
    /// A model that has fetched one media file, which is still cached.
    private func loadedMedia() async throws
        -> (MediaConnectionService, AppModel, ConnectionProfile, RemoteDocumentLocation, first: RemoteResourcePreview) {
        let service = MediaConnectionService()
        let model = try AppModel(directory: temporaryURL(), fileService: service)
        let profile = ConnectionProfile(name: "Media", host: "media.invalid", username: "reader", identityID: UUID())
        let location = RemoteDocumentLocation(profile: profile, path: "/media/a.mp4")
        let first = try await model.loadMediaResource(for: "a.mp4", in: location)
        addTeardownBlock { try? FileManager.default.removeItem(at: first.file) }
        return (service, model, profile, location, first)
    }

    func testFileErrorsLeaveTheSessionAndPendingMediaCheckAlone() async throws {
        let (service, model, profile, location, first) = try await loadedMedia()
        await service.holdNextCheck()
        let check = Task { try await model.loadMediaResource(for: "a.mp4", in: location) }
        try await waitUntil { await service.isWaiting() }
        let errors: [Error] = [RemoteFileError.notFound, RemoteFileError.permissionDenied, RemoteFileError.tooLarge(10),
            RemoteFileError.invalidPath, RemoteFileError.listingTooLarge, RemoteFileError.unsupportedFile,
            RemoteResourceError.notImage, RemoteResourceError.imageTooLarge, RemoteResourceError.outsideDocument,
            RemoteDocumentLinkError.outsideConnection, OriginalFileExportError.outsideRoot, CancellationError()]
        for error in errors {
            model.handle(error, profile: profile)
            XCTAssertEqual(model.connectionStates[profile.id], "Connected", String(describing: error))
            XCTAssertNil(model.mediaSecurityFailure(profile.id))
        }
        XCTAssertTrue(model.isSecurityError(RemoteDocumentLinkError.outsideConnection))
        XCTAssertTrue(model.isSecurityError(RemoteResourceError.outsideDocument))
        await service.release()
        let verified = try await check.value
        XCTAssertEqual(verified.file, first.file)
        model.handle(RemoteFileError.connectionEnded, profile: profile)
        XCTAssertEqual(model.connectionStates[profile.id], "Disconnected")
    }

    func testWindowErrorsFollowTheFrontmostPresenter() throws {
        let model = try AppModel(directory: temporaryURL())
        let root = WindowErrorAlert(model: model, onSheet: false).presented
        let sheet = WindowErrorAlert(model: model, onSheet: true).presented
        model.errorMessage = "A save failed"
        XCTAssertTrue(root.wrappedValue); XCTAssertFalse(sheet.wrappedValue)
        model.sheet = .settings
        root.wrappedValue = false
        XCTAssertFalse(root.wrappedValue); XCTAssertTrue(sheet.wrappedValue)
        model.editorCovers = true
        XCTAssertFalse(root.wrappedValue); XCTAssertFalse(sheet.wrappedValue)
        model.editorCovers = false
        let results = WindowErrorAlert(model: model, onSheet: true, onResults: true).presented
        XCTAssertFalse(results.wrappedValue)
        model.folderResultsCover = true
        sheet.wrappedValue = false
        XCTAssertFalse(sheet.wrappedValue); XCTAssertTrue(results.wrappedValue)
        model.folderResultsCover = false
        sheet.wrappedValue = false
        XCTAssertNil(model.errorMessage)
    }

    func testSessionAuthenticationEditorAndRetry() async throws {
        let model = try AppModel(directory: temporaryURL())
        for method in [ConnectionAuthMethod.password, .keyboardInteractive] {
            var profile = ConnectionProfile(name: "Files", host: "files.invalid", username: "reader", authMethod: method)
            XCTAssertTrue(ConnectionEditor.valid(profile, identities: []))
            let saved = await ConnectionEditor.save(profile, in: model)
            XCTAssertTrue(saved)
            XCTAssertEqual(model.profile(profile.id), profile)
            model.routes = [.folder(profile.id, "/")]
            model.handle(RemoteFileError.authenticationFailed, profile: profile)
            let revision = model.sessionRevision
            model.sceneBecameActive()
            XCTAssertEqual(model.sessionRevision, revision, "A rejected credential needs an explicit retry")
            profile.jumpHost = JumpHost(host: "jump.invalid", username: "jump", identityID: UUID())
            XCTAssertFalse(ConnectionEditor.valid(profile, identities: []))
            let problems = ConnectionEditor.problems(name: "Files", host: profile.host, username: profile.username, identityID: nil,
                port: "22", useJumpHost: true, jumpHost: "jump.invalid", jumpUsername: "jump", jumpIdentityID: nil,
                jumpPort: "22", identities: [], authMethod: method)
            XCTAssertEqual(Set(problems.keys), [.jumpIdentity])
        }
    }

    func testInteractiveJumpPromptIgnoresStaleDismissalAndClearsOnBackground() async throws {
        let model = try AppModel(directory: temporaryURL())
        let hop = JumpHost(host: "jump.invalid", username: "hop", identityID: UUID())
        let profile = ConnectionProfile(name: "Remote", host: "files.invalid", username: "reader", authMethod: .password, jumpHost: hop)
        let challenge = NIOSSHKeyboardChallenge(name: "Verify", instruction: String(repeating: "x", count: 2049),
                                                prompts: [.init("Code", echo: false)])
        func round() -> SSHSignInPrompt {
            .init(profile: profile, endpoint: HostEndpoint(host: hop.host), username: hop.username, challenge: challenge)
        }
        let first = round(), next = round()
        XCTAssertTrue(first.isJumpHost)
        XCTAssertFalse(first.isPassword)
        XCTAssertEqual(first.username, "hop")
        XCTAssertEqual(first.instruction, String(repeating: "x", count: 2048) + "…")
        let response = Task { try await model.signIn.ask(first) }
        try await waitUntil { model.signIn.request?.id == first.id }
        model.signIn.finish(first.id, answers: ["one"])
        _ = try await response.value
        let pending = Task { try await model.signIn.ask(next) }
        try await waitUntil { model.signIn.request?.id == next.id }
        model.signIn.finish(first.id, answers: nil)
        XCTAssertEqual(model.signIn.request?.id, next.id)
        await model.background()
        do { _ = try await pending.value; XCTFail() } catch is CancellationError {}
        XCTAssertNil(model.signIn.request)
    }

    func testIndependentSignInsQueueAcrossFactorsAndCancelOnlyTheirOwnWaiter() async throws {
        let model = try AppModel(directory: temporaryURL())
        defer { model.clearCredentials() }
        let first = ConnectionProfile(name: "A", host: "a.invalid", username: "reader", authMethod: .password)
        let second = ConnectionProfile(name: "B", host: "b.invalid", username: "reader", authMethod: .password)
        let credentials = model.credentials, signIn = model.signIn
        let a = credentials.begin(first.id), b = credentials.begin(second.id), cancelled = credentials.begin(second.id)
        func ask(_ profile: ConnectionProfile, _ login: UUID, challenge: NIOSSHKeyboardChallenge? = nil) -> Task<[String], Error> {
            let prompt = SSHSignInPrompt(profile: profile, endpoint: .destination(of: profile),
                                         username: profile.username, challenge: challenge, login: login)
            return Task { try await credentials.answer(prompt, attempt: login, keys: nil) }
        }

        let password = ask(first, a)
        try await waitUntil { signIn.request?.login == a }
        let active = try XCTUnwrap(signIn.request)
        let withdrawn = ask(second, cancelled)
        try await waitUntil { signIn.queuedCount == 1 }
        let download = ask(second, b)
        try await waitUntil { signIn.queuedCount == 2 }
        withdrawn.cancel()
        try await waitUntil { signIn.queuedCount == 1 }
        do { _ = try await withdrawn.value; XCTFail("Queued cancellation must return immediately") }
        catch is CancellationError {}
        credentials.finish(cancelled, success: false)
        XCTAssertEqual(signIn.request?.id, active.id)

        signIn.finish(active.id, answers: ["first"])
        let submitted = try await password.value
        XCTAssertEqual(submitted, ["first"])
        XCTAssertNil(signIn.request)
        XCTAssertEqual(signIn.queuedCount, 1)
        let code = ask(first, a, challenge: .init(name: "Verify", instruction: "", prompts: [.init("Code", echo: false)]))
        try await waitUntil { signIn.request?.login == a }
        signIn.finish(try XCTUnwrap(signIn.request).id, answers: ["code"])
        let verified = try await code.value
        XCTAssertEqual(verified, ["code"])
        credentials.finish(a, success: true)

        try await waitUntil { signIn.request?.login == b }
        XCTAssertEqual(signIn.queuedCount, 0)
        signIn.finish(active.id, answers: nil) // Late dismissal of the first sheet.
        signIn.finish(try XCTUnwrap(signIn.request).id, answers: ["second"])
        let received = try await download.value
        XCTAssertEqual(received, ["second"])
        credentials.finish(b, success: true)
        XCTAssertNil(signIn.request)
    }

    func testQueuedSignInWaitsForApprovalAndClearsWithWindow() async throws {
        let model = try AppModel(directory: temporaryURL())
        defer { model.clearCredentials() }
        let profile = ConnectionProfile(name: "Files", host: "files.invalid", username: "reader", authMethod: .keyboardInteractive)
        let signIn = model.signIn
        for action in ["approved", "cancelled", "disconnect", "background"] {
            let login = model.credentials.begin(profile.id)
            let notice = SSHSignInPrompt(profile: profile, endpoint: .destination(of: profile), username: profile.username,
                                         challenge: .init(name: "Approve", instruction: "Check phone", prompts: []), login: login)
            let showing = Task { try await model.credentials.answer(notice, attempt: login, keys: nil) }
            try await waitUntil { signIn.request?.id == notice.id }
            signIn.noticeAppeared(notice.id)
            _ = try await showing.value
            let next = SSHSignInPrompt(profile: profile, endpoint: .destination(of: profile), username: profile.username,
                                       challenge: .init(name: "Verify", instruction: "", prompts: [.init("Code", echo: false)]))
            let queued = Task { try await signIn.ask(next) }
            try await waitUntil { signIn.queuedCount == 1 }
            XCTAssertEqual(signIn.request?.id, notice.id)
            switch action {
            case "approved": model.credentials.finish(login, success: true)
            case "cancelled": signIn.finish(notice.id, answers: nil)
            case "disconnect": await model.disconnect()
            default: await model.background()
            }
            if action == "approved" || action == "cancelled" {
                try await waitUntil { signIn.request?.id == next.id }
                XCTAssertTrue(signIn.earlierNotices.isEmpty)
                signIn.finish(next.id, answers: ["second"])
                let received = try await queued.value
                XCTAssertEqual(received, ["second"])
            } else {
                do { _ = try await queued.value; XCTFail("The queued request must be cleared") }
                catch is CancellationError {}
            }
            XCTAssertNil(signIn.request)
            XCTAssertEqual(signIn.queuedCount, 0)
        }
    }

    func testApprovalSheetAcknowledgesEachNoticeOnAppearance() async throws {
        let model = try AppModel(directory: temporaryURL())
        let profile = ConnectionProfile(name: "Files", host: "files.invalid", username: "reader", authMethod: .keyboardInteractive)
        let window = try TestWindow.show(Color.clear.signInSheet(model.signIn))
        let login = model.credentials.begin(profile.id)
        defer {
            model.clearCredentials()
            window.close()
        }
        for instruction in ["Open the app.", "Approve the sign-in."] {
            let notice = SSHSignInPrompt(profile: profile, endpoint: .destination(of: profile), username: profile.username,
                challenge: .init(name: "Push", instruction: instruction, prompts: []), login: login)
            let finished = LockedTestFlag()
            let response = Task {
                defer { _ = finished.setOnce() }
                return try await model.credentials.answer(notice, attempt: login, keys: nil)
            }
            // Only the real sheet's onAppear can release this response.
            try await waitUntil("The approval sheet did not acknowledge its notice") { finished.isSet }
            let answers = try await response.value
            XCTAssertTrue(answers.isEmpty)
            XCTAssertEqual(model.signIn.request?.id, notice.id)
            XCTAssertNotNil(window.rootViewController?.presentedViewController)
        }
        XCTAssertEqual(model.signIn.earlierNotices.map(\.instruction), ["Open the app."])
        try model.credentials.endNotice(login)
        try await waitUntil { model.signIn.request == nil && window.rootViewController?.presentedViewController == nil }
        model.credentials.finish(login, success: true)
    }

    func testApprovalNoticesStayVisibleUntilAnotherRoundOrSignInEnds() async throws {
        let model = try AppModel(directory: temporaryURL())
        let profile = ConnectionProfile(name: "Remote", host: "files.invalid", username: "reader", authMethod: .keyboardInteractive)
        let signIn = model.signIn
        for outcome in ["question", "approved", "cancelled", "background"] {
            let closed = LockedTestFlag()
            let login = model.credentials.begin(profile.id, cancel: { _ = closed.setOnce() })
            func request(_ text: String, questions: [NIOSSHKeyboardChallenge.Prompt] = []) -> SSHSignInPrompt {
                .init(profile: profile, endpoint: .destination(of: profile), username: profile.username,
                      challenge: .init(name: "Approval", instruction: text, prompts: questions), login: login)
            }
            func show(_ notice: SSHSignInPrompt) async throws {
                let response = Task { try await model.credentials.answer(notice, attempt: login, keys: nil) }
                try await waitUntil { signIn.request?.id == notice.id }
                signIn.noticeAppeared(notice.id)
                let acknowledged = try await response.value
                XCTAssertTrue(acknowledged.isEmpty)
                XCTAssertEqual(signIn.request?.id, notice.id)
            }
            let first = request("Check your phone.")
            try await show(first)
            XCTAssertTrue(signIn.earlierNotices.isEmpty)
            let second = request("Open the app.\r\nApprove the request.")
            try await show(second)
            signIn.finish(first.id, answers: nil)
            XCTAssertEqual(signIn.request?.instruction, "Open the app.\nApprove the request.")
            XCTAssertEqual(signIn.earlierNotices.map(\.id), [first.id])
            XCTAssertFalse(closed.isSet)
            switch outcome {
            case "question":
                let question = request("Enter the code.", questions: [.init("Code", echo: false)])
                let answer = Task { try await model.credentials.answer(question, attempt: login, keys: nil) }
                try await waitUntil { signIn.request?.id == question.id }
                XCTAssertEqual(signIn.earlierNotices.map(\.id), [first.id, second.id])
                signIn.finish(question.id, answers: ["example"])
                _ = try await answer.value
            case "approved":
                try model.credentials.endNotice(login)
                try await waitUntil { signIn.request == nil }
                signIn.finish(second.id, answers: nil)
            case "cancelled":
                signIn.finish(second.id, answers: nil)
            default:
                await model.background()
            }
            XCTAssertEqual(closed.isSet, outcome == "cancelled" || outcome == "background")
            XCTAssertNil(signIn.request)
            XCTAssertTrue(signIn.earlierNotices.isEmpty)
            model.credentials.finish(login, success: !closed.isSet)
        }
    }

    func testSessionAuthenticationClearsOnCloseAndCancelsLateAnswers() async throws {
        let model = try AppModel(directory: temporaryURL())
        // Probe the same profile even after editing so a cache key change can't mask a retained password.
        let profile = ConnectionProfile(name: "Files", host: "files.invalid", username: "reader", authMethod: .password)
        let saved = await model.saveConnection(profile)
        XCTAssertTrue(saved)
        let keys = ServerHostKeys(destination: try .init(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey))
        func ask() -> Task<[String], Error> {
            let request = SSHSignInPrompt(profile: profile, endpoint: .destination(of: profile), username: profile.username, challenge: nil)
            let id = model.credentials.begin(profile.id)
            return Task {
                let value = try await model.credentials.answer(request, attempt: id, keys: keys)
                model.credentials.finish(id, success: true)
                return value
            }
        }
        for action in 0...4 {
            let first = ask()
            try await waitUntil { model.signIn.request != nil }
            let request = try XCTUnwrap(model.signIn.request)
            XCTAssertTrue(request.isPassword)
            model.signIn.finish(request.id, answers: ["session-only"])
            _ = try await first.value
            let reused = try await ask().value
            XCTAssertEqual(reused, ["session-only"])
            switch action {
            case 0: await model.disconnect()
            case 1: await model.background(); model.sceneBecameActive()
            case 2: _ = await model.resetTrust(endpoint: .destination(of: profile), of: profile)
            case 3:
                var edited = profile
                edited.name = "Edited"
                let updated = await model.saveConnection(edited)
                XCTAssertTrue(updated)
                XCTAssertEqual(model.profile(profile.id), edited)
            default:
                // Deletion needs a fresh decision about the current saved profile.
                let current = try XCTUnwrap(model.profile(profile.id))
                await model.removeConnection(current)
                XCTAssertNil(model.profile(profile.id))
            }
        }
        let pending = ask()
        try await waitUntil { model.signIn.request != nil }
        let stale = try XCTUnwrap(model.signIn.request)
        await model.background()
        XCTAssertNil(model.signIn.request)
        model.signIn.finish(stale.id, answers: ["late"])
        do { _ = try await pending.value; XCTFail("Backgrounding must invalidate pending input") }
        catch is CancellationError {}
    }

    func testConnectionEditorShowsFieldSpecificGuidanceAndFlagsHiddenErrors() throws {
        let key = IdentityMetadata(name: "Key", publicKey: "fixture", fingerprint: "fixture",
                                   requiresPassphrase: true, keychainReference: "fixture")
        for host in ["files.local", "192.0.2.1", "2001:db8::1", "fe80::1%en0", " ssh.example. "] {
            XCTAssertNil(ConnectionEditor.hostProblem(host), host)
        }
        for (host, advice) in [("https://files", "scheme"), ("ssh://files", "scheme"), ("user@files", "username"),
                               ("[::1]", "brackets"), ("[2001:db8::1]:22", "brackets"),
                               ("files:22", "port"), ("files here", "spaces"), ("files/path", "hostname"),
                               ("files?", "hostname"), ("", "hostname"), ("bad\0host", "hostname")] {
            for jump in [false, true] {
                let hint = try XCTUnwrap(ConnectionEditor.hostProblem(host, jump: jump))
                XCTAssertTrue(hint.contains(advice), hint)
                XCTAssertTrue(hint.contains("IP address"), hint)
            }
        }
        func check(port: String, jump: Bool, identity: UUID?, name: String = "Files", host: String = "files.invalid",
                   username: String = "reader") -> [ConnectionEditor.Field: String] {
            ConnectionEditor.problems(name: name, host: host, username: username, identityID: identity, port: port,
                                      useJumpHost: jump, jumpHost: host, jumpUsername: username, jumpIdentityID: identity,
                                      jumpPort: port, identities: [key])
        }
        for port in ["1", "22", "65535"] {
            XCTAssertTrue(check(port: port, jump: true, identity: key.id).isEmpty)
        }
        for port in ["", "x", "-1", "0", "65536", "22.5"] {
            let problems = check(port: port, jump: true, identity: key.id)
            XCTAssertEqual(Set(problems.keys), [.port, .jumpPort])
            XCTAssertNotNil(ConnectionEditor.advancedProblem(problems, expanded: false))
            XCTAssertNil(ConnectionEditor.advancedProblem(problems, expanded: true))
        }
        for missing in [nil, UUID()] {
            let all = check(port: "22", jump: true, identity: missing, name: " ", host: "ssh://bad", username: " ")
            XCTAssertEqual(Set(all.keys), [.name, .host, .username, .identity, .jumpHost, .jumpUsername, .jumpIdentity])
            XCTAssertNotNil(ConnectionEditor.advancedProblem(all, expanded: false))
            let direct = check(port: "22", jump: false, identity: missing)
            XCTAssertEqual(Set(direct.keys), [.identity])
            XCTAssertNil(ConnectionEditor.advancedProblem(direct, expanded: false))
        }
    }

    func testConnectionEditorRequiresBothKeysAndOnlyTheCurrentSaveCanFail() async throws {
        let library = try await keyedLibrary()
        let model = library.model, profile = library.x
        XCTAssertTrue(ConnectionEditor.valid(profile, identities: library.all))
        XCTAssertFalse(ConnectionEditor.valid(profile, identities: [library.xKey]))
        XCTAssertFalse(ConnectionEditor.valid(profile, identities: [library.jumpKey]))
        var edit = profile
        edit.name = ""
        XCTAssertFalse(ConnectionEditor.valid(edit, identities: library.all))
        edit.name = "Renamed"
        model.metadata.identities.removeAll { $0.id == library.jumpKey.id }
        let refused = await ConnectionEditor.save(edit, in: model)
        XCTAssertFalse(refused)
        XCTAssertEqual(model.profile(profile.id)?.name, profile.name)
        XCTAssertNotNil(model.errorMessage)
        model.metadata.identities = library.all
        let saved = await ConnectionEditor.save(edit, in: model)
        XCTAssertTrue(saved)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.profile(profile.id)?.name, edit.name)
    }

    func testFailedLibraryChangeRestoresLatestSavedRevisionAndSubsequentSaves() async throws {
        let library = try await keyedLibrary()
        let stale = try AppModel(directory: library.directory)
        // Never loaded, so this writer has not observed the other window's save.
        await library.model.favourite(profile: library.x, path: "/saved")
        let saved = await stale.metadataStore.current()
        let url = library.directory.appendingPathComponent("library-v1.json")
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        await stale.favourite(profile: library.y, path: "/failed")
        XCTAssertNotNil(stale.errorMessage)
        XCTAssertEqual(stale.metadata, saved.metadata)
        await library.model.removeFavourite(try XCTUnwrap(saved.metadata.favourites.first))
        XCTAssertNotNil(library.model.errorMessage)
        XCTAssertEqual(library.model.metadata, saved.metadata, "Even an equal revision replaces the failed edit")
        try FileManager.default.removeItem(at: url)
        await stale.favourite(profile: library.y, path: "/later")
        let latest = await stale.metadataStore.current()
        XCTAssertEqual(latest.revision, saved.revision + 1)
        XCTAssertEqual(stale.metadata, latest.metadata)
        XCTAssertEqual(stale.metadata.favourites.map(\.path), ["/saved", "/later"])
        try await waitUntil { library.model.metadata == latest.metadata }
    }

    func testFailedRouteSaveKeepsTheOldConnectionAndItsDraft() async throws {
        let library = try await keyedLibrary()
        let model = library.model, drafts = try XCTUnwrap(model.editorDrafts)
        let draft = EditorDraft(connectionID: library.x.id, path: "/notes", text: "keep", baseVersion: nil)
        try await drafts.keep(draft)
        // A directory in place of this fixture's library makes the atomic save fail.
        let url = library.directory.appendingPathComponent("library-v1.json")
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        var edit = library.x
        edit.host = "new.invalid"
        let saved = await ConnectionEditor.save(edit, in: model)
        XCTAssertFalse(saved)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.profile(edit.id), library.x)
        XCTAssertEqual(model.metadata.connections.map(\.id), [library.x.id, library.y.id], "A failed save restores the previous connection in place.")
        let kept = await drafts.draft(for: library.x, path: draft.path)
        XCTAssertEqual(kept, draft)
    }

    func testChangingARouteRemovesItsDraftsAfterPendingWritesButRenamingStartingFolderAndKeyKeepThem() async throws {
        let library = try await keyedLibrary()
        let model = library.model, drafts = try XCTUnwrap(model.editorDrafts)
        let draft = EditorDraft(connectionID: library.x.id, path: "/notes", text: "old server", baseVersion: nil,
                                routeKey: EditorDraft.routeKey(library.x))
        try await drafts.keep(draft)
        try await drafts.keep(EditorDraft(connectionID: library.y.id, path: "/notes", text: "other", baseVersion: nil))
        var edit = library.x
        edit.name = "New name"
        edit.startingDirectory = "/var/log"
        edit.identityID = library.yKey.id
        await model.saveConnection(edit)
        let kept = await drafts.draft(for: edit, path: draft.path)
        XCTAssertEqual(kept, draft, "Changing display name, starting folder or SSH key keeps unsaved edits.")
        model.afterEarlierDraftWork { try? await drafts.keep(draft) }
        edit.jumpHost?.username = "new-account"
        await model.saveConnection(edit)
        let removed = await drafts.draft(connectionID: edit.id, path: draft.path)
        let other = await drafts.draft(for: library.y, path: draft.path)
        XCTAssertNil(removed)
        XCTAssertEqual(other?.text, "other")
    }

    func testCancellingAnUnlockPreservesOtherKeysAndTheKeyOfAnActiveSession() async throws {
        let library = try await keyedLibrary()
        let model = library.model
        model.connectionStates = [library.x.id: "Connected", library.y.id: "Disconnected"]
        await model.cancelUnlock(library.yKey)
        try await assertLocked([library.yKey], in: library.store, "The cancelled unlock cannot leave a cached key")
        await model.cancelUnlock(library.jumpKey)
        try await assertUnlocked([library.xKey, library.jumpKey], in: library.store, "X and its jump host are still connected")
    }

    func testCachedMediaAfterFailedConnectionCheckStaysDisconnectedAndRecoversWithoutDownloading() async throws {
        let (service, model, profile, location, first) = try await loadedMedia()
        XCTAssertEqual(model.connectionStates[profile.id], "Connected")
        await service.fail(RemoteFileError.timedOut)
        model.handle(RemoteFileError.timedOut, profile: profile)
        let cached = try await model.loadMediaResource(for: "a.mp4", in: location)
        XCTAssertEqual(cached.file, first.file)
        XCTAssertNotNil(cached.connectionFailure)
        XCTAssertEqual(model.connectionStates[profile.id], "Disconnected", "Cached bytes cannot verify SSH")
        await service.fail(nil)
        _ = try await model.loadMediaResource(for: "a.mp4", in: location)
        XCTAssertEqual(model.connectionStates[profile.id], "Connected")
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 1)
    }

    func testFailedSecurityCheckBlocksCachedMediaUntilLiveVerification() async throws {
        let (service, model, profile, location, first) = try await loadedMedia()
        for securityError in [HostTrustError.invalidStore as Error, IdentityError.missingSecret,
                              RemoteFileError.securityFailure("Key exchange failed"), RemoteFileError.authenticationFailed] {
            model.handle(securityError, profile: profile)
            XCTAssertNotNil(model.mediaSecurityFailure(profile.id))
            await service.fail(RemoteFileError.timedOut)
            do {
                _ = try await model.loadMediaResource(for: "a.mp4", in: location)
                XCTFail("A later network failure must not erase the failed security check")
            } catch RemoteFileError.timedOut { }
            XCTAssertNotNil(model.mediaSecurityFailure(profile.id))
            XCTAssertEqual(model.connectionStates[profile.id], "Disconnected")
            await service.fail(nil)
            let recovered = try await model.loadMediaResource(for: "a.mp4", in: location)
            XCTAssertEqual(recovered.file, first.file)
            XCTAssertNil(model.mediaSecurityFailure(profile.id))
            XCTAssertEqual(model.connectionStates[profile.id], "Connected")
        }
    }

    func testMediaCheckOvertakenByAFailureCannotVerifyOrPublishCachedBytes() async throws {
        let (service, model, profile, location, first) = try await loadedMedia()
        for error in [RemoteFileError.timedOut as Error, HostTrustError.invalidStore, RemoteFileError.authenticationFailed] {
            await service.holdNextCheck()
            let task = Task { try await model.loadMediaResource(for: "a.mp4", in: location) }
            try await waitUntil { await service.isWaiting() }
            model.handle(error, profile: profile)
            await service.release()
            do { _ = try await task.value; XCTFail("An overtaken check must not publish") } catch is CancellationError { }
            XCTAssertEqual(model.connectionStates[profile.id], "Disconnected")
            _ = try await model.loadMediaResource(for: "a.mp4", in: location)
        }
    }

    func testDownloadRetryUsesRequestingWindowsTransportAndUnlockSheet() async throws {
        let directory = temporaryURL()
        let firstService = BackgroundExportService(), secondService = BackgroundExportService()
        await firstService.failDownloads(IdentityError.missingPassphrase)
        await secondService.failDownloads(IdentityError.missingPassphrase)
        let first = try AppModel(directory: directory, fileService: firstService)
        let second = try AppModel(directory: directory, fileService: secondService)
        await first.load(); await second.load()
        let identity = IdentityMetadata(name: "Encrypted", publicKey: "fixture", fingerprint: "fixture", requiresPassphrase: true, keychainReference: "fixture")
        let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "reader", identityID: identity.id)
        first.metadata.identities = [identity]; first.metadata.connections = [profile]
        second.metadata.identities = [identity]; second.metadata.connections = [profile]
        first.enqueueDownload(profile: profile, entry: .init(name: "file.bin", path: "/file.bin", kind: .file))
        let manager = try XCTUnwrap(first.downloads)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(first.sheet?.id, "unlock"); XCTAssertNil(second.sheet)
        let item = try XCTUnwrap(manager.items.first)
        first.sheet = nil
        second.retryDownload(item)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(second.sheet?.id, "unlock"); XCTAssertNil(first.sheet)
        let firstRequests = await firstService.downloads, secondRequests = await secondService.downloads
        XCTAssertEqual(firstRequests, 1); XCTAssertEqual(secondRequests, 1)
    }

    func testBackgroundWindowKeepsOtherWindowsDownloadRunning() async throws {
        let directory = temporaryURL()
        let firstService = BackgroundExportService(), secondService = BackgroundExportService()
        let first = try AppModel(directory: directory, fileService: firstService)
        let second = try AppModel(directory: directory, fileService: secondService)
        await first.load(); await second.load()
        let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "reader", identityID: UUID())
        first.enqueueDownload(profile: profile, entry: .init(name: "file.bin", path: "/file.bin", kind: .file))
        let manager = try XCTUnwrap(first.downloads)
        try await waitUntil { await firstService.waiting() }
        second.isForeground = false
        await second.background()
        XCTAssertTrue(manager.isForeground)
        XCTAssertEqual(manager.items.first?.state, .downloading)
        let disconnects = await firstService.disconnects
        XCTAssertEqual(disconnects, 0)
        await first.disconnect()
    }

    private func file(_ name: String) -> RemoteEntry { .init(name: name, path: "/" + name, kind: .file) }
    /// Checks for a while that what must not happen doesn't.
    private func holds(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(500)
        while ContinuousClock.now < deadline {
            guard await condition() else { return XCTFail(what) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private func twoWindows(_ directory: URL) async throws -> (AppModel, WindowDownloadService, AppModel, WindowDownloadService) {
        let firstService = WindowDownloadService(), secondService = WindowDownloadService()
        let first = try AppModel(directory: directory, fileService: firstService)
        let second = try AppModel(directory: directory, fileService: secondService)
        await first.load(); await second.load()
        return (first, firstService, second, secondService)
    }

    func testEnteringDemoInOneWindowKeepsAnotherWindowsDownloadRunning() async throws {
        let (first, _, second, secondService) = try await twoWindows(temporaryURL())
        let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "reader", identityID: UUID())
        await secondService.hold("/file.bin")
        second.enqueueDownload(profile: profile, entry: file("file.bin"))
        let manager = try XCTUnwrap(second.downloads)
        try await waitUntil("The download started") { await secondService.waiting == ["/file.bin"] }
        await first.setDemo(true)
        XCTAssertFalse(first.downloads === manager, "Demo keeps its own downloads")
        try await holds("Another window entering Demo stopped this window's download") {
            manager.items.first?.state == .downloading
        }
        var cancelled = await secondService.cancelled
        XCTAssertEqual(cancelled, [])
        await first.setDemo(false)
        XCTAssertTrue(first.downloads === manager)
        XCTAssertEqual(manager.items.first?.state, .downloading)
        // The last window left on the queue entering Demo stops it, as closing that window would.
        await first.setDemo(true)
        await second.setDemo(true)
        try await waitUntil("The last window entering Demo stopped its download") { manager.items.first?.state == .interrupted }
        // The queue marks the item before the transfer's own task has seen its cancellation.
        try await waitUntil("The transfer was cancelled") { await secondService.cancelled == ["/file.bin"] }
    }

    /// Editing, removing or forgetting the host key of a connection in one window stops that connection's
    /// downloads in every window, and nothing else.
    func testChangingOneConnectionStopsOnlyItsDownloadsInEveryWindow() async throws {
        enum Change: CaseIterable { case edit, remove, resetTrust, resetJumpHostTrust }
        for change in Change.allCases {
            let (first, _, second, secondService) = try await twoWindows(temporaryURL())
            func profile(_ name: String) -> ConnectionProfile {
                ConnectionProfile(name: name, host: name + ".invalid", username: "reader", identityID: UUID(),
                                  jumpHost: JumpHost(host: "jump-" + name + ".invalid", username: "reader", identityID: UUID()))
            }
            let x = profile("x"), y = profile("y"), z = profile("z")
            first.metadata.connections = [x, y, z]
            try await first.saveAndLoad()
            try await waitUntil("The other window took in the library") { second.metadata.connections.count == 3 }
            func apply(to target: ConnectionProfile) async {
                switch change {
                case .edit: var edited = target; edited.username = "changed"; await first.saveConnection(edited)
                case .remove: await first.removeConnection(target)
                case .resetTrust: await first.resetTrust(for: target)
                case .resetJumpHostTrust: await first.resetJumpHostTrust(for: target)
                }
                if change == .edit || change == .remove {
                    try? await waitUntil("The other window took in the change") {
                        !second.metadata.connections.contains(target)
                    }
                }
            }
            await secondService.hold("/x.bin")
            second.enqueueDownload(profile: x, entry: file("x.bin"))
            second.enqueueDownload(profile: y, entry: file("y.bin"))
            second.enqueueDownload(profile: z, entry: file("z.bin"))
            let manager = try XCTUnwrap(second.downloads)
            try await waitUntil("\(change): the download started") { await secondService.waiting == ["/x.bin"] }

            await apply(to: y)
            XCTAssertEqual(manager.items.map(\.state), [.downloading, .interrupted, .queued], "\(change)")
            try await holds("\(change) of another connection stopped this one's download") {
                manager.items.map(\.state) == [.downloading, .interrupted, .queued]
            }
            var cancelled = await secondService.cancelled
            XCTAssertEqual(cancelled, [], "\(change)")

            await apply(to: x)
            XCTAssertEqual(manager.items.first?.state, .interrupted, "\(change)")
            cancelled = await secondService.cancelled
            XCTAssertEqual(cancelled, ["/x.bin"], "\(change)")
            try await waitUntil("\(change): the queue went on") { manager.items.last?.state == .completed }
            XCTAssertEqual(manager.items.map(\.state), [.interrupted, .interrupted, .completed], "\(change)")
        }
    }

    /// A window that hears another changed a connection stops its own downloads of the connection as it was,
    /// as the window that changed it did. Here the window started its download before hearing of the change.
    func testDownloadOfAConnectionChangedInAnotherWindowStops() async throws {
        let service = WindowDownloadService(), model = try AppModel(directory: temporaryURL(), fileService: service)
        await model.load()
        let x = ConnectionProfile(name: "X", host: "x.invalid", username: "reader", identityID: UUID())
        let y = ConnectionProfile(name: "Y", host: "y.invalid", username: "reader", identityID: UUID())
        model.metadata.connections = [x, y]
        try await model.saveAndLoad()
        await service.hold("/x.bin")
        model.enqueueDownload(profile: x, entry: file("x.bin"))
        model.enqueueDownload(profile: y, entry: file("y.bin"))
        let manager = try XCTUnwrap(model.downloads)
        try await waitUntil("The download started") { await service.waiting == ["/x.bin"] }
        var moved = x; moved.host = "moved.invalid"
        _ = try await model.metadataStore.update(origin: UUID()) { $0.connections = [moved, y] }
        try await waitUntil("The window took in the change") { model.metadata.connections == [moved, y] }
        try await waitUntil("The download of the connection as it was stopped") { manager.items.first?.state == .interrupted }
        let cancelled = await service.cancelled
        XCTAssertEqual(cancelled, ["/x.bin"])
        try await waitUntil("The other connection's download went on") { manager.items.last?.state == .completed }
    }

    /// Downloads a window queued keep their place when it enters Demo, as when it goes to the background. One
    /// that then needs a trust or unlock prompt fails with its message in Downloads, rather than raising a
    /// prompt for a real server over Demo.
    func testWindowInDemoDoesNotRaisePromptsForDownloadsItQueuedBefore() async throws {
        let (first, firstService, second, _) = try await twoWindows(temporaryURL())
        let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "reader", identityID: UUID())
        first.metadata.connections = [profile]
        let key = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        await firstService.hold("/held.bin")
        await firstService.fail("/trust.bin", with: HostTrustError.unknown(endpoint: .init(host: "fixture.invalid"), key: key))
        first.enqueueDownload(profile: profile, entry: file("held.bin"))
        first.enqueueDownload(profile: profile, entry: file("trust.bin"))
        first.sheet = nil
        let manager = try XCTUnwrap(first.downloads)
        try await waitUntil("The download started") { await firstService.waiting == ["/held.bin"] }
        await first.setDemo(true)
        await firstService.release("/held.bin")
        try await waitUntil("The queue went on in the other window") { manager.items.last?.state == .failed }
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertNil(first.sheet); XCTAssertNil(second.sheet)
        // Back in the real library, a download it starts raises its prompt as before.
        await first.setDemo(false)
        first.retryDownload(try XCTUnwrap(manager.items.last))
        try await waitUntil("The retried download failed") { manager.activeID == nil && manager.items.last?.state == .failed }
        XCTAssertEqual(first.sheet?.id, "trust")
    }

    func testOfflineStoreIsSharedWhenAnotherWindowOpensAfterLibraryCreation() async throws {
        let directory = temporaryURL()
        let owner = try AppModel(directory: directory, fileService: BackgroundExportService())
        await owner.load()
        let realStore = try XCTUnwrap(owner.offlineStore)
        let second = try AppModel(directory: directory, fileService: BackgroundExportService())
        await second.load()
        XCTAssertTrue(realStore === second.offlineStore)
        await owner.setDemo(true)
        let demoStore = try XCTUnwrap(owner.offlineStore)
        await second.setDemo(true)
        XCTAssertTrue(demoStore === second.offlineStore)
        XCTAssertFalse(realStore === demoStore)
        await second.setDemo(false)
        XCTAssertTrue(realStore === second.offlineStore)
    }

    func testOfflineFoldersPropagateAcrossWindowsKeepRouteChecksAndRemainLocalAfterConnectionRemoval() async throws {
        let directory = temporaryURL()
        let owner = try AppModel(directory: directory, fileService: BackgroundExportService())
        let second = try AppModel(directory: directory, fileService: BackgroundExportService())
        await owner.load(); await owner.setDemo(true)
        await second.load(); await second.setDemo(true)
        if let demo = owner.searchService as? DemoRemoteFileService {
            await demo.configure(delayNanoseconds: 0, failure: nil)
        }
        let profile = try XCTUnwrap(owner.metadata.connections.first)
        owner.pinOffline(profile: profile, entry: .init(name: "Reports", path: "/Projects/Reports", kind: .directory))
        try await waitUntil { owner.pinningName == nil && second.offlineFolders.count == 1 }
        let folder = try XCTUnwrap(owner.offlineFolders.first)
        XCTAssertEqual(folder.fileIDs.count, 5); XCTAssertEqual(owner.offlinePins.count, 5)
        XCTAssertTrue(owner.standaloneOfflinePins.isEmpty); XCTAssertNil(owner.folderPinProgress)
        XCTAssertEqual(second.offlineFolders, [folder]); XCTAssertEqual(second.offlinePins.count, 5)
        let member = try XCTUnwrap(second.offlinePins.first)
        XCTAssertEqual(second.offlineFolder(profile: profile, path: folder.path), folder)
        XCTAssertEqual(second.offlineCopy(profile: profile, path: member.path), member)
        XCTAssertNil(second.offlinePin(profile: profile, path: member.path), "A folder member is not a standalone pin")
        owner.metadata.connections[0].host = "changed.invalid"
        XCTAssertNil(owner.offlineFolder(profile: owner.metadata.connections[0], path: folder.path))
        XCTAssertNil(owner.offlineCopy(profile: owner.metadata.connections[0], path: member.path))
        XCTAssertNil(owner.offlineProfile(for: folder))
        XCTAssertNotNil(owner.errorMessage, "Reviewing changes says why it can't, as updating does")
        owner.errorMessage = nil
        owner.refreshOfflineFolder(folder)
        XCTAssertNotNil(owner.errorMessage); XCTAssertNil(owner.pinningName)
        await owner.removeConnection(owner.metadata.connections[0])
        XCTAssertEqual(owner.offlineFolders, [folder])
        let store = try XCTUnwrap(owner.offlineStore), lease = try await store.lease(try XCTUnwrap(folder.fileIDs.first))
        XCTAssertFalse(try Data(contentsOf: lease.url).isEmpty)
        await owner.removeOfflineFolder(folder)
        try await waitUntil { second.offlineFolders.isEmpty && second.offlinePins.isEmpty }
    }

    func testIncrementalRefreshReportsOnlyFilesActuallyDownloaded() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        await model.load(); await model.setDemo(true)
        let service = try XCTUnwrap(model.searchService as? DemoRemoteFileService)
        await service.configure(delayNanoseconds: 0, failure: nil)
        let profile = try XCTUnwrap(model.metadata.connections.first)
        model.pinOffline(profile: profile, entry: .init(name: "Reports", path: "/Projects/Reports", kind: .directory))
        try await waitUntil { model.pinningName == nil }
        let folder = try XCTUnwrap(model.offlineFolders.first)
        XCTAssertNil(model.offlineSummary)
        let before = model.offlinePins
        XCTAssertEqual(before.count, 5)
        let store = try XCTUnwrap(model.offlineStore)
        let estimate = try await store.estimateUpdate(profile: profile, folder: folder, service: service)
        XCTAssertEqual(estimate.added, 0)
        XCTAssertEqual(estimate.removed, 0)
        model.refreshOfflineFolder(folder, incremental: true)
        try await waitUntil { model.pinningName == nil }
        let downloaded = model.offlinePins.filter { !before.contains($0) }
        XCTAssertEqual(downloaded.count, estimate.downloads)
        let bytes = downloaded.reduce(0) { $0 + $1.byteCount }
        let amount = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        XCTAssertEqual(model.offlineSummary, "0 added · 0 removed · \(downloaded.count) downloaded (\(amount))")
    }

    func testBackgroundCancelsFolderTraversalAndDemoSwitchDoesNotMixLibraries() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        await model.load(); await model.setDemo(true)
        let profile = try XCTUnwrap(model.metadata.connections.first)
        model.pinOffline(profile: profile, entry: .init(name: "Reports", path: "/Projects/Reports", kind: .directory))
        XCTAssertNotNil(model.folderPinProgress)
        model.isForeground = false; await model.background()
        XCTAssertNil(model.pinningName); XCTAssertTrue(model.offlineFolders.isEmpty); XCTAssertTrue(model.offlinePins.isEmpty)
        model.isForeground = true
        await model.setDemo(false)
        XCTAssertTrue(model.offlineFolders.isEmpty); XCTAssertTrue(model.offlinePins.isEmpty)
    }

    func testRepeatedDemoRequestsWhileSwitchingKeepTheRealLibraryToRestore() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        await model.load()
        let profile = ConnectionProfile(name: "Real", host: "real.invalid", username: "me", identityID: UUID())
        model.metadata.connections = [profile]
        // Settings' Explore Demo stays on screen while the first request disconnects, so it can be chosen twice.
        async let first: Void = model.setDemo(true)
        async let second: Void = model.setDemo(true)
        _ = await (first, second)
        XCTAssertTrue(model.demo)
        XCTAssertNotEqual(model.metadata.connections, [profile])
        await model.setDemo(false)
        XCTAssertFalse(model.demo)
        XCTAssertEqual(model.metadata.connections, [profile], "Leaving Demo restores the library it replaced")
    }

    func testWorkspaceKeepsFolderAlongsidePreviewAndSharesRoutesWithCompactNavigation() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        let id = UUID(), folder = AppModel.Route.folder(UUID(), "/work")
        let root = AppModel.Route.folder(id, "/"), nested = AppModel.Route.folder(id, "/docs")
        model.routes = [root, nested]
        let first = RemoteEntry(name: "one.md", path: "/docs/one.md", kind: .file)
        let second = RemoteEntry(name: "two.md", path: "/docs/two.md", kind: .file)
        model.openInWorkspace(.file(id, first))
        XCTAssertEqual(model.workspaceFolder, nested); XCTAssertEqual(model.workspaceFile, .file(id, first))
        model.openInWorkspace(.file(id, second))
        XCTAssertEqual(model.routes, [root, nested, .file(id, second)], "Preview changes replace rather than grow a hidden stack")
        model.goBackInWorkspace(); XCTAssertEqual(model.routes, [root]); XCTAssertNil(model.workspaceFile)
        model.openInWorkspace(.file(id, first))
        model.showFolder(id, path: "/new")
        XCTAssertEqual(model.routes, [root, .folder(id, "/new")], "A new breadcrumb must not retain a hidden preview")
        model.goBackInWorkspace(); XCTAssertEqual(model.routes, [root]); XCTAssertNil(model.workspaceFile)
        model.routes = [folder]; XCTAssertEqual(model.workspaceFolder, folder)
        model.routes = [root, .file(id, first), .file(id, second)]
        model.openInWorkspace(.folder(id, "/next"))
        XCTAssertEqual(model.routes, [root, .folder(id, "/next")], "Widening a linked-reader stack must not retain hidden previews")
        model.goBackInWorkspace(); XCTAssertEqual(model.routes, [root]); XCTAssertNil(model.workspaceFile)
        model.routes = [.file(id, first)]; XCTAssertEqual(model.workspaceFolder, .folder(id, "/docs"))
        model.showFolder(id, path: "/docs")
        XCTAssertEqual(model.routes, [.folder(id, "/docs")], "Choosing a recent's parent breadcrumb must not duplicate it")
        model.openInWorkspace(.file(id, first))
        model.openInWorkspace(.folder(id, "/docs/subfolder"))
        model.goBackInWorkspace(); XCTAssertEqual(model.routes, [.folder(id, "/docs")], "A recent's containing folder stays in folder history")
        await model.disconnectAndGoHome(); XCTAssertNil(model.workspaceFile); XCTAssertNil(model.workspaceFolder)
    }

    /// Full screen is kept by the model for the file in front, so a reader rebuilt by a resize keeps
    /// it, and opening another file, going back or disconnecting ends it.
    func testFullScreenBelongsToTheFileInFront() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        let id = UUID()
        let first = RemoteEntry(name: "one.md", path: "/docs/one.md", kind: .file)
        let second = RemoteEntry(name: "two.md", path: "/docs/two.md", kind: .file)
        model.routes = [.folder(id, "/docs"), .file(id, first)]
        let one = AppModel.FullScreenFile(connectionID: id, path: first.path)
        model.fullScreenFile = one
        // A resize changes no route; the same file's route given again keeps it, as a refresh might.
        model.routes[1] = .file(id, RemoteEntry(name: "one.md", path: first.path, kind: .file, size: 12))
        XCTAssertEqual(model.fullScreenFile, one)
        model.openInWorkspace(.file(id, second))
        XCTAssertNil(model.fullScreenFile, "Opening another file brings the bars back")
        model.fullScreenFile = AppModel.FullScreenFile(connectionID: id, path: second.path)
        model.routes.append(.file(id, first))
        XCTAssertNil(model.fullScreenFile, "So does following a link to another file")
        model.fullScreenFile = one
        model.routes.removeLast()
        XCTAssertNil(model.fullScreenFile, "and going back from it")
        model.fullScreenFile = AppModel.FullScreenFile(connectionID: id, path: second.path)
        await model.disconnectAndGoHome()
        XCTAssertNil(model.fullScreenFile, "and disconnecting")
    }

    func testTheEditorStaysOpenUntilItsFileLeavesTheFront() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        let profile = ConnectionProfile(name: "Docs", host: "docs.invalid", username: "writer", identityID: UUID())
        let first = RemoteEntry(name: "one.md", path: "/docs/one.md", kind: .file)
        let second = RemoteEntry(name: "two.md", path: "/docs/two.md", kind: .file)
        func open() { model.editor = .init(profile: profile, entry: first, document: EditorDocument(text: "# One", format: TextFileFormat(), version: nil)) }
        model.routes = [.folder(profile.id, "/docs"), .file(profile.id, first)]
        open()
        // A resize changes no route; the same file's route given again keeps it, as a refresh might.
        model.routes[1] = .file(profile.id, RemoteEntry(name: "one.md", path: first.path, kind: .file, size: 12))
        XCTAssertNotNil(model.editor)
        model.routes.append(.file(profile.id, second))
        XCTAssertNil(model.editor, "Another file in front closes it")
        model.routes.removeLast()
        open()
        await model.disconnectAndGoHome()
        XCTAssertNil(model.editor, "and so does disconnecting")
    }

    func testWorkspaceLayoutFollowsSizeClassesRatherThanDevice() {
        XCTAssertTrue(AppNavigation.usesWorkspace(horizontal: .regular, vertical: .regular), "A regular iPad window or unfolded iPhone Duo")
        XCTAssertFalse(AppNavigation.usesWorkspace(horizontal: .regular, vertical: .compact), "A landscape phone keeps stack navigation")
        XCTAssertFalse(AppNavigation.usesWorkspace(horizontal: .compact, vertical: .regular), "A folded phone or narrow window")
        XCTAssertFalse(AppNavigation.usesWorkspace(horizontal: .compact, vertical: .compact))
        XCTAssertFalse(AppNavigation.usesWorkspace(horizontal: nil, vertical: nil))
    }

    func testEditingAndDeletingTheVisibleConnectionRetireItsWorkspaceRoutes() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        var profile = ConnectionProfile(name: "Server", host: "old.invalid", username: "reader", identityID: UUID())
        model.metadata.connections = [profile]
        model.routes = [.folder(profile.id, "/docs"), .file(profile.id, .init(name: "one.md", path: "/docs/one.md", kind: .file))]
        let revision = model.sessionRevision
        profile.host = "new.invalid"
        await model.saveConnection(profile)
        XCTAssertTrue(model.routes.isEmpty, "Old server content must not remain in the new connection's pane")
        XCTAssertEqual(model.sessionRevision, revision + 1)
        model.routes = [.folder(profile.id, "/docs")]
        await model.removeConnection(profile)
        XCTAssertTrue(model.routes.isEmpty); XCTAssertNil(model.workspaceFolder); XCTAssertNil(model.workspaceFile)
        XCTAssertTrue(model.metadata.connections.isEmpty)
    }

    func testJumpHostTrustResetAndIdentityReferencesStaySeparate() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService(), identities: IdentityStore(secretStore: FixtureIdentitySecrets()))
        let identity = try await model.identities.generate(name: "Jump")
        let profile = ConnectionProfile(name: "Target", host: "target.invalid", username: "reader", identityID: UUID(), jumpHost: JumpHost(host: "jump.invalid", port: 2222, username: "jump", identityID: identity.id))
        model.metadata.identities = [identity]; model.metadata.connections = [profile]
        XCTAssertNil(model.installationConnection(for: identity), "A jump-only identity must not suggest installation into the destination account")
        var destinationUse = profile; destinationUse.identityID = identity.id
        model.metadata.connections = [destinationUse]
        XCTAssertEqual(model.installationConnection(for: identity), destinationUse)
        model.metadata.connections = [profile]
        await model.deleteIdentity(identity)
        XCTAssertEqual(model.metadata.identities, [identity]); XCTAssertNotNil(model.errorMessage)
        let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        let hop = HostEndpoint(host: "jump.invalid", port: 2222), target = HostEndpoint.destination(of: profile)
        try await model.trust.trustUnknown(endpoint: hop, key: HostKeyDetails(publicKey: key))
        try await model.trust.trustUnknown(endpoint: target, key: HostKeyDetails(publicKey: key))
        await model.resetJumpHostTrust(for: profile)
        do { try await model.trust.validate(endpoint: hop, publicKey: key); XCTFail("Hop trust must reset") } catch HostTrustError.unknown { }
        try await model.trust.validate(endpoint: target, publicKey: key)
        model.handle(ConnectionIdentityUnlockRequired(identity: identity), profile: profile)
        guard case .unlock(let requested) = model.sheet else { return XCTFail("Missing unlock sheet") }
        XCTAssertEqual(requested.id, identity.id)
    }

    func testNestedDisconnectReturnsHomeBeforeDrainAndCancelsLateReadAndKeyWorkOnce() async throws {
        let directory = temporaryURL()
        let base = NestedDisconnectService(), keys = DisconnectKeyInstaller()
        let service = CoalescingFileService(base: base)
        let model = try AppModel(directory: directory, fileService: service, publicKeyInstaller: keys)
        let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "fixture", identityID: UUID())
        let entry = RemoteEntry(name: "report.md", path: "/nested/report.md", kind: .file)
        model.metadata.connections = [profile]
        let recent = SavedLocation(connectionID: profile.id, path: entry.path, name: entry.name); model.metadata.recents = [recent]
        model.routes = [.folder(profile.id, "/"), .folder(profile.id, "/nested"), .file(profile.id, entry)]
        model.sheet = .settings; model.errorMessage = "old failure"; model.cache(Data("stale".utf8), id: profile.id, path: entry.path)
        let read = Task { try await service.readFile(profile: profile, path: entry.path, limit: 1024) }
        try await waitUntil { await base.reading() }
        let revision = model.sessionRevision
        let disconnect = Task { await model.disconnectAndGoHome() }
        try await waitUntil { await base.closing() }
        XCTAssertTrue(model.routes.isEmpty, "Home appears while teardown is still suspended")
        XCTAssertNil(model.sheet); XCTAssertNil(model.errorMessage); XCTAssertTrue(model.isDisconnecting)
        XCTAssertEqual(model.sessionRevision, revision + 1); XCTAssertNil(model.cachedDocument(profile.id, path: entry.path))
        await model.disconnectAndGoHome()
        var joinedStarted = false
        let joined = Task { joinedStarted = true; await model.disconnect() }
        try await waitUntil { joinedStarted }
        await base.finishClose(); await disconnect.value; await joined.value
        do { _ = try await read.value; XCTFail("A completed late read must still be rejected after cancellation") } catch is CancellationError { }
        XCTAssertFalse(model.isDisconnecting); XCTAssertTrue(model.routes.isEmpty)
        XCTAssertEqual(model.metadata.recents, [recent]); XCTAssertEqual(model.metadata.connections, [profile])
        let disconnects = await base.disconnects, cancelledKeys = await keys.cancellations
        XCTAssertEqual(disconnects, 1); XCTAssertEqual(cancelledKeys, 1)
    }
    /// A build from before servers behind jump hosts had their own trusted keys saved such a
    /// server's key under its bare address. At launch the connection that reaches it through a jump
    /// host takes that record over, so opening it does not ask to verify the key again.
    func testLoadingGivesAnEarlierTrustRecordToTheConnectionBehindAJumpHost() async throws {
        let directory = try temporaryFolder()
        let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        let details = try HostKeyDetails(publicKey: key)
        struct EarlierEndpoint: Encodable { let host: String; let port: Int }
        struct EarlierRecord: Encodable { let endpoint: EarlierEndpoint; let key: HostKeyDetails }
        struct EarlierDocument: Encodable { let version = 1; let records: [EarlierRecord] }
        let earlier = EarlierDocument(records: [.init(endpoint: .init(host: "10.0.0.5", port: 22), key: details),
                                                .init(endpoint: .init(host: "hop.example", port: 22), key: details)])
        try JSONEncoder().encode(earlier).write(to: directory.appendingPathComponent("known-hosts-v1.json"))

        let model = try AppModel(directory: directory, fileService: BackgroundExportService())
        let profile = ConnectionProfile(name: "Behind the hop", host: "10.0.0.5", username: "reader", identityID: UUID(),
                                        jumpHost: JumpHost(host: "hop.example", username: "jump", identityID: UUID()))
        model.metadata.connections = [profile]
        try await model.saveAndLoad()

        try await model.trust.validate(endpoint: .destination(of: profile), publicKey: key)
        try await model.trust.validate(endpoint: HostEndpoint(host: "hop.example", port: 22), publicKey: key)
        do { try await model.trust.validate(endpoint: HostEndpoint(host: "10.0.0.5", port: 22), publicKey: key); XCTFail("Nothing reaches that address directly") }
        catch HostTrustError.unknown { }
    }

    /// A trusted key can only be reset from a connection that uses it, so the last such
    /// connection takes it with it. One still in use by another connection stays.
    func testDeletingAConnectionForgetsAHostKeyNothingElseUses() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        let shared = HostEndpoint(host: "shared.example", port: 22), lone = HostEndpoint(host: "lone.example", port: 2222)
        let hop = HostEndpoint(host: "hop.example", port: 22)
        let first = ConnectionProfile(name: "First", host: "Shared.Example", username: "reader", identityID: UUID())
        let alsoDirect = ConnectionProfile(name: "Also direct", host: "shared.example", username: "other", identityID: UUID())
        let second = ConnectionProfile(name: "Second", host: "shared.example", username: "other", identityID: UUID(),
                                       jumpHost: JumpHost(host: "hop.example", username: "jump", identityID: UUID()))
        let third = ConnectionProfile(name: "Third", host: "lone.example", port: 2222, username: "reader", identityID: UUID())
        // The same address behind the jump host is a server of its own, with its own key.
        let behindHop = HostEndpoint.destination(of: second)
        model.metadata.connections = [first, alsoDirect, second, third]
        try await model.saveAndLoad()
        for endpoint in [shared, behindHop, lone, hop] { try await model.trust.trustUnknown(endpoint: endpoint, key: HostKeyDetails(publicKey: key)) }
        func isTrusted(_ endpoint: HostEndpoint) async -> Bool { (try? await model.trust.validate(endpoint: endpoint, publicKey: key)) != nil }

        await model.removeConnection(third)
        var trusted = [await isTrusted(lone), await isTrusted(shared), await isTrusted(behindHop), await isTrusted(hop)]
        XCTAssertEqual(trusted, [false, true, true, true], "Only the key nothing else uses goes")
        await model.removeConnection(first)
        trusted = [await isTrusted(shared), await isTrusted(behindHop), await isTrusted(hop)]
        XCTAssertEqual(trusted, [true, true, true], "Another connection still reaches that server directly")
        await model.removeConnection(alsoDirect)
        trusted = [await isTrusted(shared), await isTrusted(behindHop), await isTrusted(hop)]
        XCTAssertEqual(trusted, [false, true, true], "A connection through a jump host does not keep the directly reached server's key")
        await model.removeConnection(second)
        trusted = [await isTrusted(behindHop), await isTrusted(hop)]
        XCTAssertEqual(trusted, [false, false], "The last connection takes its server's and its jump host's keys")
        XCTAssertNil(model.errorMessage)
    }

    /// The "Host Key Changed" sheet and a connection's settings reset trust the same way: what was
    /// previewed through the old key goes too, and the connection is dropped.
    func testEveryTrustResetForgetsPreviewedFilesAndDisconnects() async throws {
        let service = BackgroundExportService(), model = try AppModel(directory: temporaryURL(), fileService: service)
        let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        let endpoint = HostEndpoint(host: "studio.example", port: 22)
        try await model.trust.trustUnknown(endpoint: endpoint, key: HostKeyDetails(publicKey: key))
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("RemoteImages-v1")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let previewed = cache.appendingPathComponent(UUID().uuidString + ".resource")
        try Data("from the server trusted before".utf8).write(to: previewed)

        let forgotten = await model.resetTrust(endpoint: endpoint)
        XCTAssertTrue(forgotten)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewed.path), "A file previewed through the old key is not kept for the next one")
        do { try await model.trust.validate(endpoint: endpoint, publicKey: key); XCTFail("The key must be verified again") } catch HostTrustError.unknown { }
        let disconnects = await service.disconnects; XCTAssertEqual(disconnects, 1)
    }

    func testDeletingAConnectionRemovesItsDownloadsOnlyWhenAsked() async throws {
        for removing in [false, true] {
            let (model, service, _, _) = try await twoWindows(temporaryURL())
            let kept = ConnectionProfile(name: "Kept", host: "kept.invalid", username: "reader", identityID: UUID())
            let deleted = ConnectionProfile(name: "Deleted", host: "deleted.invalid", username: "reader", identityID: UUID())
            model.metadata.connections = [kept, deleted]
            try await model.saveAndLoad()
            await service.hold("/held.bin")
            model.enqueueDownload(profile: kept, entry: file("held.bin"))
            model.enqueueDownload(profile: deleted, entry: file("one.bin"))
            model.enqueueDownload(profile: deleted, entry: file("two.bin"))
            XCTAssertEqual(model.downloads(from: deleted).count, 2)
            await model.removeConnection(deleted, removingDownloads: removing)
            XCTAssertEqual(model.downloads(from: deleted).count, removing ? 0 : 2, removing ? "Removed on request" : "Kept unless asked")
            XCTAssertEqual(model.downloads(from: kept).count, 1, "Another connection's downloads are never touched")
            await service.release("/held.bin")
        }
    }

    func testResetTrustForgetsOnlyTheSavedConnectionEndpoint() async throws {
        let service = BackgroundExportService(), model = try AppModel(directory: temporaryURL(), fileService: service)
        let saved = ConnectionProfile(name: "Studio", host: "Studio.Example", port: 2222, username: "reader", identityID: UUID())
        let savedKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        let editedKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        // An edited, unsaved host in the form must keep its trust.
        let edited = HostEndpoint(host: "other.example", port: 22)
        try await model.trust.trustUnknown(endpoint: HostEndpoint(host: "studio.example", port: 2222), key: HostKeyDetails(publicKey: savedKey))
        try await model.trust.trustUnknown(endpoint: edited, key: HostKeyDetails(publicKey: editedKey))
        await model.resetTrust(for: saved)
        do {
            try await model.trust.validate(endpoint: HostEndpoint(host: saved.host, port: saved.port), publicKey: savedKey)
            XCTFail("The saved endpoint must require fresh verification")
        } catch HostTrustError.unknown { }
        try await model.trust.validate(endpoint: edited, publicKey: editedKey)
        XCTAssertNil(model.errorMessage)
        let disconnects = await service.disconnects; XCTAssertEqual(disconnects, 1)
    }
    func testBreadcrumbsPopToAnExistingFolderAndPushOnlyNewOnes() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        let id = UUID(), other = UUID()
        let report = RemoteEntry(name: "report.md", path: "/Projects/Reports/report.md", kind: .file)
        // The starting folder was requested as "." and canonicalized by its listing.
        model.cache(FolderListing(DirectorySnapshot(path: "/Projects", entries: [])), id: id, requestedPath: ".")
        let stack: [AppModel.Route] = [.folder(id, "."), .folder(other, "/Projects"), .folder(id, "/Projects/Reports"), .file(id, report)]
        model.routes = stack
        model.showFolder(id, path: "/Projects/Reports")
        XCTAssertEqual(model.routes, Array(stack.prefix(3)), "An ancestor already in the stack is popped to")
        model.showFolder(id, path: "/Projects")
        XCTAssertEqual(model.routes, [.folder(id, ".")], "A canonical match pops past another connection's route")
        model.showFolder(id, path: "/Projects")
        XCTAssertEqual(model.routes, [.folder(id, ".")], "Choosing the current folder is a no-op")
        model.showFolder(id, path: "/")
        XCTAssertEqual(model.routes, [.folder(id, "."), .folder(id, "/")], "A folder not in the stack is pushed")
    }
    func testLeavingDemoRestoresTheInjectedService() async throws {
        let service = BackgroundExportService(), model = try AppModel(directory: temporaryURL(), fileService: service)
        await model.setDemo(true)
        XCTAssertFalse(model.service as AnyObject === service, "Demo uses its own sample transport")
        let demoProfile = try XCTUnwrap(model.metadata.connections.first)
        let samples = try await model.service.listDirectory(profile: demoProfile, path: "/Projects")
        XCTAssertFalse(samples.entries.isEmpty)
        await model.setDemo(false)
        XCTAssertTrue(model.service as AnyObject === service, "Leaving Demo must restore the injected transport")
        XCTAssertTrue(model.metadata.connections.isEmpty)
        let disconnects = await service.disconnects
        XCTAssertEqual(disconnects, 1, "Entering Demo closes the injected transport; leaving closes only the sample one")
    }
    func testBackgroundPreservesNestedRoutesWhileExplicitDisconnectClearsThem() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        let id = UUID(); model.routes = [.folder(id, "/"), .folder(id, "/nested")]
        await model.background(); XCTAssertEqual(model.routes.count, 2)
        await model.disconnectAndGoHome(); XCTAssertTrue(model.routes.isEmpty)
    }
    func testTheDocumentCacheNeverKeepsTheBytesOfAHiddenKey() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        let id = UUID(), key = Data(SyntheticKey.pem().utf8), mixed = Data(("first\n" + SyntheticKey.pem() + "needle\n").utf8)
        let plain = Data("plain report".utf8)
        model.cache(plain, decodedAs: DocumentPolicy.decode(plain, filename: "report.txt"), id: id, path: "/report.txt")
        XCTAssertEqual(model.cachedDocument(id, path: "/report.txt"), plain)
        for (bytes, name) in [(key, "id_rsa"), (mixed, "notes.txt")] {
            let path = "/" + name
            model.cache(plain, id: id, path: path)
            let decoded = DocumentPolicy.decode(bytes, filename: name)
            model.cache(bytes, decodedAs: decoded, id: id, path: path)
            XCTAssertNil(model.cachedDocument(id, path: path), "\(name) was cached, and an older copy doesn't linger")
        }
        XCTAssertEqual(model.cachedDocument(id, path: "/report.txt"), plain, "Other documents stay")
    }
    func testRecentSwipeModelPersistsOnlyEntryRemovalWithoutDisconnectOrCacheDeletion() async throws {
        let directory = temporaryURL()
        let service = BackgroundExportService(), model = try AppModel(directory: directory, fileService: service)
        let id = UUID(), recent = SavedLocation(connectionID: UUID(), path: "/report.md", name: "report.md")
        let otherAccount = SavedLocation(connectionID: UUID(), path: recent.path, name: recent.name)
        model.metadata.recents = [recent, otherAccount]; model.metadata.favourites = [recent]; try await model.saveAndLoad()
        model.cache(Data("cached report".utf8), id: id, path: recent.path)
        await model.removeRecent(recent); await model.removeRecent(recent)
        XCTAssertEqual(model.metadata.recents, [otherAccount]); XCTAssertEqual(model.metadata.favourites, [recent])
        XCTAssertNotNil(model.cachedDocument(id, path: recent.path))
        let disconnects = await service.disconnects; XCTAssertEqual(disconnects, 0)
        let relaunched = try AppModel(directory: directory, fileService: service); await relaunched.load()
        XCTAssertEqual(relaunched.metadata.recents, [otherAccount]); XCTAssertEqual(relaunched.metadata.favourites, [recent])
        // The two models share a store while both live, so what reached the file is read separately.
        let onDisk = await (try MetadataStore(fileURL: directory.appendingPathComponent("library-v1.json"))).snapshot()
        XCTAssertEqual(onDisk.recents, [otherAccount]); XCTAssertEqual(onDisk.favourites, [recent])
    }
    func testOfflineChangesReachOtherWindowsAndDemoObserversStaySeparate() async throws {
        let directory = temporaryURL()
        let service = BackgroundExportService()
        await service.disconnect() // Complete subsequent downloads without blocking.
        let owner = try AppModel(directory: directory, fileService: service)
        var second: AppModel? = try AppModel(directory: directory, fileService: BackgroundExportService())
        await owner.load(); await second?.load()
        let profile = ConnectionProfile(name: "Shared copies", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/fixture")
        let entry = RemoteEntry(name: "copy.txt", path: "/fixture/copy.txt", kind: .file)
        let store = try XCTUnwrap(owner.offlineStore)
        let first = try await store.pin(profile: profile, entry: entry, allowedRoot: "/fixture", service: service)
        try await waitUntil { owner.offlinePins == [first] && second?.offlinePin(profile: profile, path: entry.path) == first }
        let updated = try await store.pin(profile: profile, entry: entry, allowedRoot: "/fixture", service: service)
        try await waitUntil { second?.offlinePins == [updated] }
        XCTAssertEqual(second?.offlinePins.first?.id, first.id)
        await owner.removeOfflinePin(updated)
        try await waitUntil { second?.offlinePins.isEmpty == true }
        XCTAssertNil(second?.offlinePin(profile: profile, path: entry.path))
        await second?.setDemo(true)
        _ = try await store.pin(profile: profile, entry: entry, allowedRoot: "/fixture", service: service)
        try await waitUntil { owner.offlinePins.count == 1 }
        XCTAssertTrue(second?.offlinePins.isEmpty == true, "An old observer must not publish real copies into Demo")
        await second?.setDemo(false)
        XCTAssertEqual(second?.offlinePins.count, 1)
        weak var released = second
        second = nil
        XCTAssertNil(released, "A store subscription must not retain its window model")
    }
    func testAutomaticIndexUpdateRunsOnlyWhenEnabledAndDueAndStopsWithTheSession() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        await model.load(); await model.setDemo(true)
        let demo = try XCTUnwrap(model.searchService as? DemoRemoteFileService)
        await demo.configure(delayNanoseconds: 0, failure: nil)
        let profile = try XCTUnwrap(model.metadata.connections.first), root = "/Projects/Reports"
        let store = await model.searchIndexStore(), updates = model.indexUpdates
        let built = try await RemoteFolderSearch.buildIndex(below: root, profile: profile, service: demo, includeHidden: false)
        let old = SearchIndexSnapshot(createdAt: Date().addingTimeInterval(-3_600), documents: built.documents,
                                      includeHidden: built.includeHidden, extraction: built.extraction, isPartial: built.isPartial)
        try await store.save(old, profile: profile, root: root)
        func waitUntilIdle() async throws {
            try await waitUntil("The automatic update did not finish") { !updates.isUpdating(profile, root: root) }
        }

        let whileOff = await updates.updateIfDue(profile, root: root, model: model)
        XCTAssertFalse(whileOff, "An index updates automatically only when asked to")
        try await store.setUpdatesAutomatically(true, profile: profile, root: root)
        let otherFolder = await updates.updateIfDue(profile, root: "/Projects", model: model)
        XCTAssertFalse(otherFolder, "Only the indexed folder itself starts an update")

        // An index younger than the interval is left alone.
        let fresh = await updates.updateIfDue(profile, root: root, model: model, now: old.createdAt.addingTimeInterval(60))
        XCTAssertFalse(fresh)

        // Leaving the app ends the update without saving, and it starts again on return.
        await demo.configure(delayNanoseconds: 200_000_000, failure: nil)
        let started = await updates.updateIfDue(profile, root: root, model: model)
        XCTAssertTrue(started)
        let duplicate = await updates.updateIfDue(profile, root: root, model: model)
        XCTAssertFalse(duplicate, "One index has at most one automatic update")
        model.isForeground = false; await model.background()
        XCTAssertFalse(updates.isUpdating(profile, root: root))
        let background = await updates.updateIfDue(profile, root: root, model: model)
        XCTAssertFalse(background, "Nothing updates in the background")
        let afterBackground = try await store.load(profile: profile, root: root)
        XCTAssertEqual(afterBackground?.createdAt, old.createdAt)
        XCTAssertNil(updates.outcome(profile, root: root))
        model.isForeground = true
        await demo.configure(delayNanoseconds: 0, failure: nil)

        let resumed = await updates.updateIfDue(profile, root: root, model: model)
        XCTAssertTrue(resumed, "A cancelled update does not wait out the interval")
        try await waitUntilIdle()
        let outcome = try XCTUnwrap(updates.outcome(profile, root: root))
        XCTAssertFalse(outcome.failed)
        XCTAssertEqual(outcome.message, "Updated automatically. Read 3 new or changed files and kept 2 unchanged.")
        let loaded = try await store.load(profile: profile, root: root)
        let updated = try XCTUnwrap(loaded)
        XCTAssertGreaterThan(updated.createdAt, old.createdAt)
        XCTAssertEqual(updated.documents.count, old.documents.count)
        let stillOn = try await store.updatesAutomatically(profile: profile, root: root)
        XCTAssertTrue(stillOn)
        let justUpdated = await updates.updateIfDue(profile, root: root, model: model)
        XCTAssertFalse(justUpdated, "The new snapshot is not due yet")

        // A failure is reported, keeps the saved index, and waits a full interval before retrying.
        updates.interval = 0
        await demo.configure(delayNanoseconds: 0, failure: "Server unavailable")
        let failing = await updates.updateIfDue(profile, root: root, model: model)
        XCTAssertTrue(failing)
        try await waitUntilIdle()
        XCTAssertEqual(updates.outcome(profile, root: root)?.failed, true)
        let kept = try await store.load(profile: profile, root: root)
        XCTAssertEqual(kept?.createdAt, updated.createdAt)
        updates.interval = 3_600
        let retry = await updates.updateIfDue(profile, root: root, model: model, now: Date().addingTimeInterval(2_000))
        XCTAssertFalse(retry, "A failed update waits a full interval")
        let later = await updates.updateIfDue(profile, root: root, model: model, now: Date().addingTimeInterval(3_700))
        XCTAssertTrue(later)
        try await waitUntilIdle()

        // A manual build replaces a running automatic update.
        await demo.configure(delayNanoseconds: 200_000_000, failure: nil)
        updates.interval = 0
        let replaced = await updates.updateIfDue(profile, root: root, model: model)
        XCTAssertTrue(replaced)
        updates.cancel(profile, root: root)
        XCTAssertFalse(updates.isUpdating(profile, root: root))
        let notReplaced = try await store.load(profile: profile, root: root)
        XCTAssertEqual(notReplaced?.createdAt, updated.createdAt)

        // Cancelling while the check is still reading the store stops it from starting afterwards.
        let suspended = Task { await updates.updateIfDue(profile, root: root, model: model) }
        await Task.yield()
        updates.cancel(profile, root: root)
        let startedAfterCancel = await suspended.value
        XCTAssertFalse(startedAfterCancel, "A manual build or deletion must not be superseded by a check it outran")
        XCTAssertFalse(updates.isUpdating(profile, root: root))

        // Turning the setting off stops future updates.
        try await store.setUpdatesAutomatically(false, profile: profile, root: root)
        let turnedOff = await updates.updateIfDue(profile, root: root, model: model)
        XCTAssertFalse(turnedOff)
    }

    func testIndexDeletedInAnotherWindowBeforeAnAutomaticUpdateReservesItStaysDeleted() async throws {
        let directory = temporaryURL()
        let updating = try AppModel(directory: directory, fileService: BackgroundExportService())
        let deleting = try AppModel(directory: directory, fileService: BackgroundExportService())
        await updating.load(); await updating.setDemo(true)
        await deleting.load(); await deleting.setDemo(true)
        let demo = try XCTUnwrap(updating.searchService as? DemoRemoteFileService)
        await demo.configure(delayNanoseconds: 0, failure: nil)
        let profile = try XCTUnwrap(updating.metadata.connections.first), root = "/Projects/Reports"
        let store = await updating.searchIndexStore()
        let built = try await RemoteFolderSearch.buildIndex(below: root, profile: profile, service: demo, includeHidden: false)
        try await store.save(.init(createdAt: Date().addingTimeInterval(-3_600), documents: built.documents, includeHidden: false,
                                   extraction: built.extraction, isPartial: built.isPartial), profile: profile, root: root)
        try await store.setUpdatesAutomatically(true, profile: profile, root: root)
        let otherWindowStore = await deleting.searchIndexStore()
        let started = await updating.indexUpdates.updateIfDue(profile, root: root, model: updating)
        XCTAssertTrue(started)
        // The other window deletes the index before the update task has run and reserved its build.
        try await otherWindowStore.remove(profile: profile, root: root)
        try await waitUntil { !updating.indexUpdates.isUpdating(profile, root: root) }
        let resurrected = try await store.load(profile: profile, root: root)
        XCTAssertNil(resurrected, "An automatic update must not save an index another window deleted")
        XCTAssertNil(updating.indexUpdates.outcome(profile, root: root))
    }

    func testFailedLivePDFOpensMatchingCopyAndQuickOpenSurvivesBackground() async throws {
        let service = BackgroundExportService(), model = try AppModel(directory: temporaryURL(), fileService: service)
        await service.disconnect() // Subsequent downloads complete without suspension.
        let pdf = UIGraphicsPDFRenderer(bounds: .init(x: 0, y: 0, width: 240, height: 300))
            .pdfData { $0.beginPage() }
        await service.setBytes(pdf)
        await model.load()
        let profile = ConnectionProfile(name: "Reports", host: "fixture.invalid", username: "reader",
                                        identityID: UUID(), startingDirectory: "/fixture")
        let entry = RemoteEntry(name: "report.pdf", path: "/fixture/report.pdf", kind: .file)
        model.metadata.connections = [profile]
        model.pinOffline(profile: profile, entry: entry)
        try await waitUntil { model.pinningName == nil && !model.offlinePins.isEmpty }
        await service.failDownloads(RemoteFileError.connectionEnded)
        do {
            _ = try await model.loadMediaResource(for: entry.name, in: .init(profile: profile, path: entry.path))
            XCTFail("The live preview must not silently use offline bytes")
        } catch RemoteFileError.connectionEnded {}
        var other = profile
        other.host = "another.invalid"
        XCTAssertNil(model.offlineCopy(profile: other, path: entry.path))
        XCTAssertNil(model.offlineCopy(profile: profile, path: "/elsewhere/report.pdf"))
        let pin = try XCTUnwrap(model.offlineCopy(profile: profile, path: entry.path))
        model.openOfflineCopy(pin)
        guard case .offlineDocument(let selected) = model.sheet else { return XCTFail("Expected the saved PDF") }
        XCTAssertEqual(selected.id, pin.id)
        let store = try XCTUnwrap(model.offlineStore), lease = try await store.lease(selected.id)
        XCTAssertEqual(CGPDFDocument(lease.url as CFURL)?.numberOfPages, 1)

        model.sheet = .quickOpen
        let result = try XCTUnwrap(try model.quickOpenSources().matches("report", hidden: false).first?.pin)
        model.openOfflineCopy(result)
        model.isForeground = false
        await model.background()
        model.isForeground = true
        guard case .offlineDocument(let restored) = model.sheet else { return XCTFail("Lost the offline reader") }
        XCTAssertEqual(restored.id, selected.id)
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 2, "One pin, one failed live open, no network for either local open")
    }

    func testBackgroundPreservesOfflinePresentationButDismissesCredentialSheets() async throws {
        let service = BackgroundExportService(), model = try AppModel(directory: temporaryURL(), fileService: service)
        await model.load(); model.sheet = .offlineFiles; model.isForeground = false
        await model.background()
        XCTAssertEqual(model.sheet?.id, "offlineFiles")
        let disconnects = await service.disconnects
        XCTAssertEqual(disconnects, 1, "Keeping the local reader must not keep the SSH session alive")
        model.sheet = .settings
        await model.background()
        XCTAssertNil(model.sheet, "Credential presentation remains transient")
    }

    func testLocalOfflineRejectionKeepsHealthyConnectionButTransportFailureDoesNot() async throws {
        let service = BackgroundExportService(), model = try AppModel(directory: temporaryURL(), fileService: service)
        await model.load()
        let profile = ConnectionProfile(name: "Healthy SSH", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/fixture")
        model.connectionStates[profile.id] = "Connected"
        model.pinOffline(profile: profile, entry: .init(name: "large.bin", path: "/fixture/large.bin", kind: .file,
            size: UInt64(OfflineFileStore.maximumFileBytes) + 1))
        try await waitUntil { model.pinningName == nil }
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.connectionStates[profile.id], "Connected", "A local size limit is not an SSH failure")
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 0)
        await service.failDownloads(RemoteFileError.connectionEnded)
        model.errorMessage = nil
        model.pinOffline(profile: profile, entry: .init(name: "copy.txt", path: "/fixture/copy.txt", kind: .file))
        try await waitUntil { model.pinningName == nil }
        XCTAssertEqual(model.connectionStates[profile.id], "Disconnected", "Transport failures still update connection state")
        let identity = IdentityMetadata(id: try XCTUnwrap(profile.identityID), name: "Locked", publicKey: "", fingerprint: "", requiresPassphrase: true, keychainReference: "fixture")
        await service.failDownloads(ConnectionIdentityUnlockRequired(identity: identity))
        model.pinOffline(profile: profile, entry: .init(name: "copy.txt", path: "/fixture/copy.txt", kind: .file))
        try await waitUntil { model.pinningName == nil }
        XCTAssertEqual(model.sheet?.id, "unlock", "Security failures still present the unlock flow")
    }
    func testBusySaveAndBackgroundNeverWaitForAnotherWindowsDrain() async throws {
        let directory = temporaryURL()
        let service = BackgroundExportService(), secondService = BackgroundExportService()
        let second = try AppModel(directory: directory, fileService: secondService)
        await second.load()
        let store = try XCTUnwrap(second.offlineStore)
        addTeardownBlock { await service.disconnect(); await store.cancelAndDrain() }
        let profile = ConnectionProfile(name: "Other window", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/fixture")
        let entry = RemoteEntry(name: "copy.txt", path: "/fixture/copy.txt", kind: .file)
        let owner = Task { try await store.pin(profile: profile, entry: entry, allowedRoot: "/fixture", service: service) }
        try await waitUntil { await service.waiting() }
        let waiting = await service.waiting()
        XCTAssertTrue(waiting)
        owner.cancel()
        do { _ = try await owner.value; XCTFail("Owner must return cancellation after installing its drain") }
        catch is CancellationError { }
        second.connectionStates[profile.id] = "Connected"
        second.pinOffline(profile: profile, entry: entry)
        try await waitUntil { second.pinningName == nil }
        XCTAssertNotNil(second.errorMessage)
        XCTAssertEqual(second.connectionStates[profile.id], "Connected", "Busy is local, not a connection failure")
        var backgroundFinished = false
        let background = Task { await second.background(); backgroundFinished = true }
        try await waitUntil { backgroundFinished }
        let ownerStillWaiting = await service.waiting()
        XCTAssertTrue(ownerStillWaiting, "Neither rejection nor another window's background may drain/cancel the owner")
        // Always unblock the fixture, including on a failed assertion, so a regression cannot hang tests.
        await service.disconnect(); await background.value
    }

    func testBusyOfflineSaveInAnotherWindowDoesNotCancelTheOwner() async throws {
        let directory = temporaryURL()
        let service = BackgroundExportService()
        let owner = try AppModel(directory: directory, fileService: service)
        let second = try AppModel(directory: directory, fileService: BackgroundExportService())
        await owner.load(); await second.load()
        XCTAssertTrue(owner.offlineStore === second.offlineStore)
        let profile = ConnectionProfile(name: "Shared offline", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/fixture")
        let file = RemoteEntry(name: "original.txt", path: "/fixture/original.txt", kind: .file)
        owner.pinOffline(profile: profile, entry: file)
        try await waitUntil { await service.waiting() }
        second.pinOffline(profile: profile, entry: file)
        try await waitUntil { second.pinningName == nil }
        XCTAssertNotNil(second.errorMessage)
        let waiting = await service.waiting()
        XCTAssertTrue(waiting, "A busy caller must not cancel another window’s transfer")
        XCTAssertNotNil(owner.pinningName)
        owner.isForeground = false; await owner.background()
        XCTAssertNil(owner.pinningName); XCTAssertTrue(owner.offlinePins.isEmpty)
    }

    func testOfflineShareItemRetainsTheFileWhenReaderAndPinAreRemoved() async throws {
        // Both completing an activity and cancelling its UI must release cached providers.
        for completed in [true, false] {
            let service = BackgroundExportService(), model = try AppModel(directory: temporaryURL(), fileService: service)
            await service.disconnect(); await model.load()
            let profile = ConnectionProfile(name: "Offline share", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/fixture")
            model.pinOffline(profile: profile, entry: .init(name: "copy.txt", path: "/fixture/copy.txt", kind: .file))
            try await waitUntil { model.pinningName == nil }
            let store = try XCTUnwrap(model.offlineStore), pin = try XCTUnwrap(model.offlinePins.first)
            var lease: OfflineFileLease? = try await store.lease(pin.id)
            weak var retainedLease = lease
            let url = try XCTUnwrap(lease?.url)
            var share: OfflineShareItem? = OfflineShareItem(lease: try XCTUnwrap(lease))
            // Inspect the exact input supplied to UIKit, not UIResponder's unrelated
            // activityItemsConfiguration property (which can legitimately be nil).
            let (controller, provider) = try XCTUnwrap(share).makeActivity()
            XCTAssertEqual(provider.suggestedName, "copy.txt")
            lease = nil; share = nil
            await model.removeOfflinePin(pin)
            XCTAssertNotNil(retainedLease, "An active share must outlive both its reader and its pin")
            let copy: (URL, Data) = try await withCheckedThrowingContinuation { continuation in
                provider.loadFileRepresentation(forTypeIdentifier: UTType.data.identifier) { url, error in
                    do {
                        if let error { throw error }
                        guard let url else { throw OfflineFileError.missing }
                        continuation.resume(returning: (url, try Data(contentsOf: url)))
                    } catch { continuation.resume(throwing: error) }
                }
            }
            XCTAssertEqual(copy.1, Data("changed server bytes\r\n東京  ".utf8))
            XCTAssertNotEqual(copy.0, url, "The receiving service gets a copy, not in-place access")
            XCTAssertNotNil(retainedLease)
            controller.completionWithItemsHandler?(nil, completed, nil, nil)
            try await waitUntil { retainedLease == nil }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            // Cached completed activity controllers/providers must no longer own the file.
            withExtendedLifetime((controller, provider)) {}
        }
    }

    func testOfflineSaveCancelsOnBackgroundAndLeavesNoLateCopy() async throws {
        let service = BackgroundExportService(), model = try AppModel(directory: temporaryURL(), fileService: service)
        await model.load()
        let profile = ConnectionProfile(name: "Offline lifecycle", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/fixture")
        let entry = RemoteEntry(name: "original.txt", path: "/fixture/original.txt", kind: .file)
        model.pinOffline(profile: profile, entry: entry)
        try await waitUntil { await service.waiting() }
        let partial = await service.destination
        model.isForeground = false
        await model.background()
        XCTAssertNil(model.pinningName)
        XCTAssertTrue(model.offlinePins.isEmpty)
        XCTAssertNil(model.errorMessage, "An abandoned save must not show a late failure")
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(partial).path))
        model.isForeground = true
        model.pinOffline(profile: profile, entry: entry)
        try await waitUntil { model.pinningName == nil }
        XCTAssertEqual(model.offlinePins.count, 1)
        let store = try XCTUnwrap(model.offlineStore), pin = try XCTUnwrap(model.offlinePins.first)
        let lease = try await store.lease(pin.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("changed server bytes\r\n東京  ".utf8))
    }

    func testOfflineCopySurvivesConnectionDeletionAndRejectsChangedRefreshRoute() async throws {
        let directory = temporaryURL()
        let service = BackgroundExportService(), model = try AppModel(directory: directory, fileService: service)
        await service.disconnect() // This mock's subsequent downloads complete without suspension.
        await model.load()
        var profile = ConnectionProfile(name: "Offline route", host: "fixture.invalid", username: "reader", identityID: UUID(), startingDirectory: "/fixture")
        model.metadata.connections = [profile]; try await model.saveAndLoad()
        model.pinOffline(profile: profile, entry: .init(name: "copy.txt", path: "/fixture/copy.txt", kind: .file))
        try await waitUntil { model.pinningName == nil }
        let pin = try XCTUnwrap(model.offlinePins.first)
        XCTAssertEqual(model.offlinePin(profile: profile, path: pin.path), pin)
        profile.host = "another.invalid"
        let saved = await model.saveConnection(profile)
        XCTAssertTrue(saved)
        XCTAssertNil(model.offlinePin(profile: profile, path: pin.path))
        model.refreshOfflinePin(pin)
        XCTAssertNotNil(model.errorMessage); XCTAssertNil(model.pinningName)
        await model.removeConnection(profile)
        let reopened = try AppModel(directory: directory, fileService: service); await reopened.load()
        XCTAssertTrue(reopened.metadata.connections.isEmpty)
        let onDisk = await (try MetadataStore(fileURL: directory.appendingPathComponent("library-v1.json"))).snapshot()
        XCTAssertTrue(onDisk.connections.isEmpty, "Read from the file, since the two models share a store while both live")
        XCTAssertEqual(reopened.offlinePins.count, 1)
        let store = try XCTUnwrap(reopened.offlineStore), lease = try await store.lease(pin.id)
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("changed server bytes\r\n東京  ".utf8))
        let downloads = await service.downloads
        XCTAssertEqual(downloads, 1, "Refresh on a changed route and local reading must not download")
    }

    func testProductionBackgroundCancelsAndDrainsExportClearsCacheAndNewExporterReadsChangedBytes() async throws {
        let directory = temporaryURL()
        let service = BackgroundExportService()
        let model = try AppModel(directory: directory, fileService: service)
        let profile = ConnectionProfile(name: "Lifecycle", host: "fixture.invalid", username: "fixture",
                                        identityID: UUID(), startingDirectory: "/fixture")
        let entry = RemoteEntry(name: "original.txt", path: "/fixture/original.txt", kind: .file)
        model.cache(Data("stale preview".utf8), id: profile.id, path: entry.path)
        let oldExporter = model.originalExporter
        let pending = Task { try await oldExporter.prepare(profile: profile, entry: entry, allowedRoot: "/fixture") }
        try await waitUntil { await service.waiting() }
        let waiting = await service.waiting()
        guard waiting else { pending.cancel(); await service.disconnect(); XCTFail("Export never reached transport"); return }
        let destination = await service.destination
        let partial = try XCTUnwrap(destination)
        model.isForeground = false
        await model.background()
        do { _ = try await pending.value; XCTFail("Background export must be cancelled") }
        catch is CancellationError { }
        XCTAssertNil(model.cachedDocument(profile.id, path: entry.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path), "Partial export must be removed")
        let disconnects = await service.disconnects
        XCTAssertEqual(disconnects, 1)
        model.isForeground = true; model.sessionRevision += 1
        let newExporter = model.originalExporter
        XCTAssertFalse(oldExporter === newExporter, "Reconnect must use an exporter after the old transfer drained")
        let fresh = try await newExporter.prepare(profile: profile, entry: entry, allowedRoot: "/fixture")
        XCTAssertEqual(try Data(contentsOf: fresh.url), Data("changed server bytes\r\n東京  ".utf8))
        await newExporter.release(fresh.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.url.path))
    }

    /// Control Centre, Notification Centre, a system prompt and Face ID make a scene inactive and then
    /// active again with its connection still open. Only the background ends the session.
    func testBecomingActiveStartsANewSessionOnlyAfterTheBackgroundOrAFailedConnection() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        await model.load()
        let profile = ConnectionProfile(name: "Lifecycle", host: "fixture.invalid", username: "reader", identityID: UUID())
        model.openFromLibrary(.folder(profile.id, profile.startingDirectory))
        let revision = model.sessionRevision
        model.sceneBecameActive()
        model.connectionStates[profile.id] = "Connected"
        model.sceneBecameActive()
        XCTAssertEqual(model.sessionRevision, revision, "Nothing is read again after Control Centre: folders, searches and readers key on this")
        XCTAssertTrue(model.isForeground)

        model.isForeground = false
        await model.background()
        model.sceneBecameActive()
        XCTAssertEqual(model.sessionRevision, revision + 1, "A return from the background starts a new session")
        XCTAssertTrue(model.isForeground)
        model.sceneBecameActive()
        XCTAssertEqual(model.sessionRevision, revision + 1)

        // What made the scene inactive may be what a failed connection was waiting for: the Local
        // Network prompt, or Wi-Fi turned on in Control Centre.
        model.handle(RemoteFileError.timedOut, profile: profile)
        model.sceneBecameActive()
        XCTAssertEqual(model.sessionRevision, revision + 2, "A connection that had failed is tried again")
        model.connectionStates[profile.id] = "Connected"
        model.sceneBecameActive()
        XCTAssertEqual(model.sessionRevision, revision + 2)
    }

    func testDeclinedHardwareConfirmationWaitsForRetryOrReturnFromBackground() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        await model.load()
        let protected = ConnectionProfile(name: "Protected", host: "fixture.invalid", username: "reader", identityID: UUID())
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: UUID())
        let relay = ScenePhaseRelay()
        let revision = model.sessionRevision
        model.openFromLibrary(.folder(protected.id, protected.startingDirectory))

        relay.changed(to: .inactive, model: model)
        model.handle(IdentityError.hardwareKeyDeclined, profile: protected)
        await relay.changed(to: .active, model: model)?.value
        XCTAssertEqual(model.sessionRevision, revision, "Dismissing Face ID must not restart the folder task")
        XCTAssertEqual(model.connectionStates[protected.id], "Disconnected")

        model.handle(RemoteFileError.timedOut, profile: other)
        relay.changed(to: .inactive, model: model)
        await relay.changed(to: .active, model: model)?.value
        XCTAssertEqual(model.sessionRevision, revision, "A parked server's failure must not restart the protected folder")

        // If Try Again fails at the network instead, the decline no longer describes the current failure.
        model.handle(RemoteFileError.timedOut, profile: protected)
        relay.changed(to: .inactive, model: model)
        await relay.changed(to: .active, model: model)?.value
        XCTAssertEqual(model.sessionRevision, revision + 1, "The current server can still recover after a network failure")

        model.handle(IdentityError.hardwareKeyDeclined, profile: protected)
        await relay.changed(to: .background, model: model)?.value
        await relay.changed(to: .active, model: model)?.value
        XCTAssertEqual(model.sessionRevision, revision + 2, "A genuine return starts a new foreground session")
    }

    func testRecordingTheNewestRecentAgainChangesNothing() async throws {
        let directory = temporaryURL()
        let model = try AppModel(directory: directory, fileService: BackgroundExportService())
        await model.load()
        let profile = ConnectionProfile(name: "Recents", host: "fixture.invalid", username: "reader", identityID: UUID())
        let first = RemoteEntry(name: "one.md", path: "/docs/one.md", kind: .file)
        let second = RemoteEntry(name: "two.md", path: "/docs/two.md", kind: .file)
        await model.recordRecent(profile: profile, entry: first)
        await model.recordRecent(profile: profile, entry: second)
        let library = directory.appendingPathComponent("library-v1.json")
        let recents = model.metadata.recents, saved = try Data(contentsOf: library)
        let written = try FileManager.default.attributesOfItem(atPath: library.path)[.modificationDate] as? Date
        XCTAssertEqual(recents.map(\.path), [second.path, first.path])
        // Every check of an open file records it. Recording the newest again rewrote the library and
        // gave its row a new identity each time.
        await model.recordRecent(profile: profile, entry: second)
        XCTAssertEqual(model.metadata.recents, recents)
        XCTAssertEqual(try Data(contentsOf: library), saved)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: library.path)[.modificationDate] as? Date, written)
        await model.recordRecent(profile: profile, entry: first)
        XCTAssertEqual(model.metadata.recents.map(\.path), [first.path, second.path], "An older recent still moves to the top")
    }

    /// Swift calls these two names equal. A server doesn't, and may hold both.
    func testSavedLocationsTellApartNamesThatDifferOnlyInHowAnAccentIsWritten() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: BackgroundExportService())
        await model.load()
        let profile = ConnectionProfile(name: "Accents", host: "fixture.invalid", username: "reader", identityID: UUID())
        let composed = "/docs/caf\u{E9}", decomposed = "/docs/cafe\u{301}"
        XCTAssertEqual(composed, decomposed)
        await model.favourite(profile: profile, path: composed)
        XCTAssertTrue(model.isFavourite(profile.id, path: composed))
        XCTAssertFalse(model.isFavourite(profile.id, path: decomposed))
        await model.favourite(profile: profile, path: decomposed)
        XCTAssertEqual(model.metadata.favourites.count, 2)
        await model.favourite(profile: profile, path: composed)
        XCTAssertEqual(model.metadata.favourites.map { Array($0.path.utf8) }, [Array(decomposed.utf8)], "Only the one asked about goes")
        for path in [composed, decomposed] {
            await model.recordRecent(profile: profile, entry: RemoteEntry(name: RemotePath.name(of: path), path: path, kind: .file))
        }
        XCTAssertEqual(model.metadata.recents.map { Array($0.path.utf8) }, [Array(decomposed.utf8), Array(composed.utf8)])
    }

    /// Each window has its own model. They share one library, one set of trusted host keys and one
    /// reading history; with a store apiece, each wrote its own copy back over what another had saved.
    func testWindowsShareOneLibraryAndNeverWriteAnOlderCopyOverIt() async throws {
        let directory = temporaryURL()
        let first = try AppModel(directory: directory, fileService: BackgroundExportService())
        let second = try AppModel(directory: directory, fileService: BackgroundExportService())
        // Never loaded, so its copy of the library stays as empty as a window that hasn't heard yet.
        let stale = try AppModel(directory: directory, fileService: BackgroundExportService())
        await first.load(); await second.load()
        let library = directory.appendingPathComponent("library-v1.json")
        func saved() async throws -> AppMetadata { await (try MetadataStore(fileURL: library)).snapshot() }

        let identity = IdentityMetadata(name: "Shared key", publicKey: "ssh-ed25519 fixture", fingerprint: "SHA256:fixture",
                                        requiresPassphrase: false, keychainReference: "fixture")
        var profile = ConnectionProfile(name: "Added in one window", host: "fixture.invalid", username: "reader", identityID: identity.id)
        try await first.addIdentity(identity)
        await first.saveConnection(profile)
        try await waitUntil { second.metadata.connections == [profile] && second.metadata.identities == [identity] }
        XCTAssertEqual(first.metadata.identities, [identity], "Told of its own change, a window doesn't add it twice")

        // Opening a file and favouriting a folder in windows that haven't heard of the connection.
        await stale.recordRecent(profile: profile, entry: .init(name: "one.md", path: "/docs/one.md", kind: .file))
        await stale.favourite(profile: profile, path: "/docs")
        var onDisk = try await saved()
        XCTAssertEqual(onDisk.connections, [profile], "A window's older copy must not replace a connection saved since")
        XCTAssertEqual(onDisk.identities, [identity])
        XCTAssertEqual(onDisk.recents.map(\.path), ["/docs/one.md"]); XCTAssertEqual(onDisk.favourites.map(\.path), ["/docs"])
        try await waitUntil { first.metadata == onDisk && second.metadata == onDisk }
        await second.favourite(profile: profile, path: "/docs")
        try await waitUntil { first.metadata.favourites.isEmpty }

        // The key is still in use by a connection another window made, whatever this window's copy says.
        await stale.deleteIdentity(identity)
        onDisk = try await saved()
        XCTAssertEqual(onDisk.identities, [identity]); XCTAssertNotNil(stale.errorMessage)

        // Trust and history are one store each: a reset in one window holds in every other.
        XCTAssertTrue(first.trust === second.trust); XCTAssertTrue(first.readingPositions === second.readingPositions)
        XCTAssertTrue(first.metadataStore === second.metadataStore)
        let endpoint = HostEndpoint(host: "rotated.invalid", port: 22), other = HostEndpoint(host: "other.invalid", port: 22)
        let oldKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        let otherKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        try await first.trust.trustUnknown(endpoint: endpoint, key: HostKeyDetails(publicKey: oldKey))
        try await second.trust.validate(endpoint: endpoint, publicKey: oldKey)
        try await first.trust.reset(endpoint: endpoint)
        try await second.trust.trustUnknown(endpoint: other, key: HostKeyDetails(publicKey: otherKey))
        for store in [second.trust, try HostTrustStore(fileURL: directory.appendingPathComponent("known-hosts-v1.json"))] {
            do { try await store.validate(endpoint: endpoint, publicKey: oldKey); XCTFail("A key whose trust was reset is trusted again") }
            catch HostTrustError.unknown { }
            try await store.validate(endpoint: other, publicKey: otherKey)
        }

        // A connection edited or removed in one window is retired in the others, as it is where it was edited.
        let listing = FolderListing(.init(path: "/docs", entries: []))
        second.routes = [.folder(profile.id, "/docs")]; second.cache(listing, id: profile.id, requestedPath: "/docs")
        profile.host = "moved.invalid"
        await first.saveConnection(profile)
        try await waitUntil { second.metadata.connections == [profile] && second.routes.isEmpty }
        XCTAssertNil(second.cachedListing(profile.id, path: "/docs"), "Names read from the old server aren't shown under the new one")
        second.routes = [.folder(profile.id, "/docs")]
        await first.removeConnection(profile)
        try await waitUntil { second.metadata.connections.isEmpty && second.routes.isEmpty }
        onDisk = try await saved()
        XCTAssertTrue(onDisk.connections.isEmpty); XCTAssertTrue(onDisk.recents.isEmpty)

        // Demo shows its own library and keeps the real one current for leaving it.
        await second.setDemo(true)
        let demoConnections = second.metadata.connections
        let later = ConnectionProfile(name: "Added during Demo", host: "later.invalid", username: "reader", identityID: identity.id)
        await first.saveConnection(later)
        // A favourite saved after it marks the point by which this window has heard of both.
        await first.favourite(profile: later, path: "/later")
        XCTAssertEqual(second.metadata.connections, demoConnections)
        await second.setDemo(false)
        try await waitUntil { second.metadata.connections == [later] && second.metadata.favourites.map(\.path) == ["/later"] }
        onDisk = try await saved()
        XCTAssertEqual(second.metadata, onDisk)
    }

    func testWindowsShareOnlyTheirLibrarysStoresAndReleaseModels() async throws {
        let directory = temporaryURL()
        let first = try AppModel(directory: directory)
        await first.load()
        weak var released: AppModel?
        do {
            let second = try AppModel(directory: directory)
            released = second
            await second.load()
            let separate = try AppModel(directory: directory.appendingPathComponent("Other"))
            let injected = try AppModel(directory: directory, identities: EncryptedKeyFixture.makeStore())
            XCTAssertTrue(first.identities === second.identities)
            XCTAssertFalse(first.identities === separate.identities)
            XCTAssertFalse(first.identities === injected.identities)
            let real = try XCTUnwrap(first.editorDrafts)
            XCTAssertTrue(real === second.editorDrafts)
            XCTAssertFalse(real === separate.editorDrafts)
            await first.setDemo(true)
            await second.setDemo(true)
            XCTAssertTrue(first.editorDrafts === second.editorDrafts)
            XCTAssertFalse(first.editorDrafts === real)
        }
        try await waitUntil { released == nil }
        XCTAssertNil(released)
    }

    func testBackgroundKeepsOnlyOtherForegroundWindowsActiveKeysAndLastWindowLocksAll() async throws {
        let library = try await keyedLibrary()
        let other = try AppModel(directory: library.directory, identities: library.store)
        await other.load()
        other.markConnected(library.x.id)
        library.model.markConnected(library.y.id)
        await library.model.background()
        try await assertUnlocked([library.xKey, library.jumpKey], in: other.identities, "Other window is still browsing X")
        try await assertLocked([library.yKey], in: other.identities, "Only the background window used Y")
        await other.background()
        try await assertLocked(library.all, in: library.store, "Last foreground window left")
    }

    func testDiscardingLastForegroundWindowLocksKeysStillHeldByBackgroundModel() async throws {
        let library = try await keyedLibrary()
        var other: AppModel? = try AppModel(directory: library.directory, identities: library.store)
        await other?.load()
        other?.markConnected(library.x.id)
        await library.model.background()
        try await assertUnlocked([library.xKey], in: library.store, "One foreground window")
        weak var released = other
        other = nil
        try await waitUntil { released == nil }
        try await waitUntil { try await !EncryptedKeyFixture.isUnlocked(library.xKey, in: library.store) }
        try await assertLocked(library.all, in: library.store, "Only a background model remains")
    }

    func testDiscardingForegroundWindowLocksItsExclusiveKeysWhileAnotherStaysForeground() async throws {
        let library = try await keyedLibrary()
        library.model.markConnected(library.x.id)
        var other: AppModel? = try AppModel(directory: library.directory, identities: library.store)
        await other?.load()
        other?.markConnected(library.y.id)
        weak var released = other
        other = nil
        try await waitUntil { released == nil }
        try await waitUntil { try await !EncryptedKeyFixture.isUnlocked(library.yKey, in: library.store) }
        try await assertLocked([library.yKey], in: library.store, "Discarded window's exclusive key must lock")
        try await assertUnlocked([library.xKey, library.jumpKey], in: library.store, "Surviving foreground window's keys stay unlocked")
    }

    func testDisconnectAndCancelledUnlockKeepOtherWindowsActiveKeysOnly() async throws {
        let library = try await keyedLibrary()
        let other = try AppModel(directory: library.directory, identities: library.store)
        await other.load()
        other.markConnected(library.x.id)
        library.model.markConnected(library.x.id)
        library.model.markConnected(library.y.id)
        await library.model.disconnect(library.x)
        await library.model.cancelUnlock(library.jumpKey)
        try await assertUnlocked(library.all, in: other.identities, "X in the other window, Y here")
        await library.model.disconnectAndGoHome()
        try await assertUnlocked([library.xKey, library.jumpKey], in: other.identities, "Disconnect All leaves X open elsewhere")
        try await assertLocked([library.yKey], in: other.identities, "Disconnected Y")
        other.handle(RemoteFileError.connectionEnded, profile: library.x)
        await library.model.disconnectAndGoHome()
        try await assertLocked(library.all, in: other.identities, "No remaining active session")
    }

    func testWindowCreatedInBackgroundNeverCountsAsForegroundForKeyLocking() async throws {
        let store = EncryptedKeyFixture.makeStore()
        let service = KeyedDownloadService(identities: store)
        let library = try await keyedLibrary(fileService: service, store: store)
        let backgroundScene = try AppModel(directory: library.directory, fileService: service, identities: store, initiallyForeground: false)
        await backgroundScene.load()
        XCTAssertFalse(backgroundScene.isForeground)
        XCTAssertTrue(backgroundScene.downloads?.isForeground == true, "The foreground window is still active")
        await service.hold("/bg-held.bin")
        library.model.enqueueDownload(profile: library.y, entry: file("bg-held.bin"))
        try await waitUntil("Active download") { library.model.downloads?.items.first?.state == .downloading }
        await library.model.background()
        XCTAssertFalse(backgroundScene.downloads?.isForeground == true, "No foreground window remains")
        try await assertLocked(library.all, in: store, "Background-created window must not keep queued download keys unlocked")
    }

    func testScenePhaseRelayReconcilesPhasesThatArrivedBeforeModelLoaded() async throws {
        // Case 1: scene starts inactive, becomes active while model is still nil -> attach activates it.
        let library1 = try await keyedLibrary()
        let relay1 = ScenePhaseRelay()
        relay1.changed(to: .inactive, model: nil)
        let startedInactive = try AppModel(directory: library1.directory, identities: library1.store,
                                           initiallyForeground: (relay1.latestPhase ?? .inactive) == .active)
        await startedInactive.load()
        XCTAssertFalse(startedInactive.isForeground)
        relay1.changed(to: .active, model: nil)
        _ = relay1.attach(startedInactive, fallbackPhase: .inactive)
        XCTAssertTrue(startedInactive.isForeground, "Active phase recorded before load finished must activate the model")
        XCTAssertTrue(startedInactive.downloads?.isForeground == true)
        await startedInactive.background()
        await library1.model.background()

        // Case 2: scene starts active, goes to background while model is still nil -> attach backgrounds it and locks keys.
        let library2 = try await keyedLibrary()
        let relay2 = ScenePhaseRelay()
        relay2.changed(to: .active, model: nil)
        let startedActive = try AppModel(directory: library2.directory, identities: library2.store,
                                         initiallyForeground: (relay2.latestPhase ?? .active) == .active)
        await startedActive.load()
        XCTAssertTrue(startedActive.isForeground)
        relay2.changed(to: .background, model: nil)
        let bgTask = relay2.attach(startedActive, fallbackPhase: .active)
        XCTAssertFalse(startedActive.isForeground, "Background phase recorded before load finished must clear isForeground at once")
        await bgTask?.value
        await library2.model.background()
        XCTAssertFalse(startedActive.downloads?.isForeground == true)
        try await assertLocked(library2.all, in: library2.store, "Deferred background phase must not leave keys unlocked")
    }

    func testCancelUnlockSparesIdentityWhileAnotherForegroundWindowPresentsItsUnlockSheet() async throws {
        let library = try await keyedLibrary()
        let other = try AppModel(directory: library.directory, identities: library.store)
        await other.load()
        // Window 2 has X marked Disconnected while its unlock sheet is showing.
        other.handle(RemoteFileError.connectionEnded, profile: library.x)
        other.sheet = .unlock(library.xKey)
        await library.model.cancelUnlock(library.xKey)
        try await assertUnlocked([library.xKey], in: library.store, "Other window is presenting unlock sheet for X")
        other.sheet = nil
        await library.model.cancelUnlock(library.xKey)
        try await assertLocked([library.xKey], in: library.store, "No window is unlocking or using X now")
    }

    func testDisconnectAllDrainingDownloadCannotLockAnotherWindowsKeys() async throws {
        let store = EncryptedKeyFixture.makeStore()
        let service = KeyedDownloadService(identities: store)
        let library = try await keyedLibrary(fileService: service, store: store)
        let other = try AppModel(directory: library.directory, identities: store)
        await other.load()
        other.markConnected(library.x.id)
        await service.hold("/held.bin")
        library.model.enqueueDownload(profile: library.y, entry: file("held.bin"))
        try await waitUntil("Active download") { library.model.downloads?.items.first?.state == .downloading }
        await library.model.disconnectAndGoHome()
        try await assertUnlocked([library.xKey, library.jumpKey], in: store, "The queue and browser both closed")
        try await assertLocked([library.yKey], in: store, "Interrupted download")
    }

    func testEditingTheLastReferenceLocksTheOldKeyInEveryWindow() async throws {
        let library = try await keyedLibrary()
        let other = try AppModel(directory: library.directory, identities: library.store)
        await other.load()
        other.markConnected(library.x.id)
        var edited = library.x
        edited.identityID = library.yKey.id
        await library.model.saveConnection(edited)
        try await assertLocked([library.xKey], in: other.identities, "Old key lost its last reference")
        try await assertUnlocked([library.jumpKey, library.yKey], in: other.identities, "Keys still referenced")
        try await waitUntil { other.profile(edited.id) == edited }
    }

    // MARK: Keys stay unlocked through changes to connections

    /// A window with connections X (its own key, and a jump host key) and Y (its own key), all encrypted, and
    /// the keys of Y, X and the jump host unlocked. Saved in the library, as the app has them.
    private struct KeyedLibrary {
        let model: AppModel
        let store: IdentityStore
        let x: ConnectionProfile, y: ConnectionProfile
        let xKey: IdentityMetadata, yKey: IdentityMetadata, jumpKey: IdentityMetadata
        let directory: URL
        var all: [IdentityMetadata] { [xKey, yKey, jumpKey] }
    }

    private func keyedLibrary(fileService: (any RemoteFileService)? = nil, store existing: IdentityStore? = nil) async throws -> KeyedLibrary {
        let directory = temporaryURL()
        let store = existing ?? EncryptedKeyFixture.makeStore()
        let xKey = try await EncryptedKeyFixture.importKey(into: store, name: "X")
        let yKey = try await EncryptedKeyFixture.importKey(into: store, name: "Y")
        let jumpKey = try await EncryptedKeyFixture.importKey(into: store, name: "Jump")
        for key in [xKey, yKey, jumpKey] { try await EncryptedKeyFixture.unlock(key, in: store) }
        let x = ConnectionProfile(name: "X", host: "x.invalid", username: "reader", identityID: xKey.id,
                                  jumpHost: JumpHost(host: "jump.invalid", username: "reader", identityID: jumpKey.id))
        let y = ConnectionProfile(name: "Y", host: "y.invalid", username: "reader", identityID: yKey.id)
        let model = try AppModel(directory: directory, fileService: fileService, identities: store)
        _ = try await model.metadataStore.update(origin: UUID()) { $0.identities = [xKey, yKey, jumpKey]; $0.connections = [x, y] }
        await model.load()
        return KeyedLibrary(model: model, store: store, x: x, y: y, xKey: xKey, yKey: yKey, jumpKey: jumpKey, directory: directory)
    }

    private func assertUnlocked(_ keys: [IdentityMetadata], in store: IdentityStore, _ context: String,
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        for key in keys {
            let unlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
            XCTAssertTrue(unlocked, "\(context): \(key.name) locked", file: file, line: line)
        }
    }
    private func assertLocked(_ keys: [IdentityMetadata], in store: IdentityStore, _ context: String,
                              file: StaticString = #filePath, line: UInt = #line) async throws {
        for key in keys {
            let unlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
            XCTAssertFalse(unlocked, "\(context): \(key.name) still unlocked", file: file, line: line)
        }
    }

    /// Editing, removing, forgetting trust, entering or leaving Demo and hearing another window edit a
    /// connection each close this window's connection, but the keys other connections use stay unlocked.
    func testChangingConnectionsKeepsTheKeysOfOtherConnectionsUnlocked() async throws {
        enum Action: CaseIterable { case edit, remove, resetTrust, resetJumpHostTrust, enterDemo, leaveDemo, editedElsewhere }
        for action in Action.allCases {
            let library = try await keyedLibrary()
            let model = library.model, store = library.store, context = "\(action)"
            switch action {
            case .edit:
                var edited = library.x; edited.host = "moved.invalid"
                await model.saveConnection(edited)
                try await assertUnlocked(library.all, in: store, context)
            case .remove:
                await model.removeConnection(library.x)
                try await assertUnlocked([library.yKey], in: store, context)
                // Nothing uses X's own key or its jump host's any more.
                try await assertLocked([library.xKey, library.jumpKey], in: store, context)
            case .resetTrust:
                await model.resetTrust(for: library.x)
                try await assertUnlocked(library.all, in: store, context)
            case .resetJumpHostTrust:
                await model.resetJumpHostTrust(for: library.x)
                try await assertUnlocked(library.all, in: store, context)
            case .enterDemo:
                await model.setDemo(true)
                try await assertUnlocked(library.all, in: store, context)
            case .leaveDemo:
                await model.setDemo(true)
                await model.setDemo(false)
                try await assertUnlocked(library.all, in: store, context)
            case .editedElsewhere:
                // Another window moves X to another key. This window had X open, so its session ends; the keys
                // other connections use stay unlocked, and the one no connection uses any more does not.
                let other = try await EncryptedKeyFixture.importKey(into: library.store, name: "Other")
                let second = try AppModel(directory: library.directory, identities: EncryptedKeyFixture.makeStore())
                await second.load()
                model.connectionStates = [library.x.id: "Connected"]
                var edited = library.x; edited.identityID = other.id
                _ = try await model.metadataStore.update(origin: UUID()) { $0.identities.append(other) }
                await second.saveConnection(edited)
                try await waitUntil("\(context): the window ended X's session") { model.connectionStates.isEmpty && model.metadata.connections.contains(edited) }
                try await waitUntil("\(context): X's old key locked") { (try? await EncryptedKeyFixture.isUnlocked(library.xKey, in: store)) == false }
                try await assertUnlocked([library.yKey, library.jumpKey], in: store, context)
            }
        }
    }

    /// Demo shows its own library, but the keys in use are the real library's: editing or removing a Demo
    /// connection must not lock a real connection's key.
    func testEditingInDemoKeepsTheRealLibrarysKeysUnlocked() async throws {
        let library = try await keyedLibrary()
        let model = library.model
        await model.setDemo(true)
        var demoConnection = try XCTUnwrap(model.metadata.connections.first)
        XCTAssertFalse(model.metadata.connections.contains(library.y), "Demo has its own library")
        demoConnection.name = "Renamed demo"
        await model.saveConnection(demoConnection)
        try await assertUnlocked(library.all, in: library.store, "Editing in Demo")
        await model.removeConnection(demoConnection)
        try await assertUnlocked(library.all, in: library.store, "Removing in Demo")
        await model.setDemo(false)
        XCTAssertEqual(Set(model.metadata.connections.map(\.id)), [library.x.id, library.y.id])
    }

    /// Explicit Disconnect and backgrounding still lock every key.
    func testDisconnectAndBackgroundStillLockEveryKey() async throws {
        let library = try await keyedLibrary()
        await library.model.disconnectAndGoHome()
        try await assertLocked(library.all, in: library.store, "Disconnect")
        for key in library.all { try await EncryptedKeyFixture.unlock(key, in: library.store) }
        await library.model.background()
        try await assertLocked(library.all, in: library.store, "Background")
    }

    /// An explicit Disconnect that arrives while an edit's close is still running locks the keys once it ends.
    func testDisconnectJoiningAnEditsCloseStillLocksTheKeys() async throws {
        let base = NestedDisconnectService()
        let library = try await keyedLibrary(fileService: base)
        var edited = library.x; edited.host = "moved.invalid"
        let edit = Task { await library.model.saveConnection(edited) }
        try await waitUntil { await base.closing() }
        try await assertUnlocked(library.all, in: library.store, "While the edit's close runs")
        let home = Task { await library.model.disconnectAndGoHome() }
        try await Task.sleep(for: .milliseconds(50))
        await base.finishClose()
        _ = await edit.value; await home.value
        try await assertLocked(library.all, in: library.store, "Disconnect after an edit's close")
    }

    /// An edit or removal drops the key a connection used when nothing else saved uses it, whether the
    /// other use is a connection's own key or a jump host's. The new key unlocks as usual.
    func testEditingOrRemovingAConnectionDropsItsOldKeyOnlyWhenNothingElseUsesIt() async throws {
        enum Other: CaseIterable { case nothing, connection, jumpHost }
        for removal in [false, true] {
            for other in Other.allCases {
                let store = EncryptedKeyFixture.makeStore()
                let library = try await keyedLibrary(store: store)
                let k1 = library.xKey, k2 = try await EncryptedKeyFixture.importKey(into: store, name: "K2")
                let model = library.model
                // X uses K1 alone; Z may use it too.
                let x = ConnectionProfile(name: "X", host: "x.invalid", username: "reader", identityID: k1.id)
                let z: ConnectionProfile?
                switch other {
                case .nothing: z = nil
                case .connection: z = ConnectionProfile(name: "Z", host: "z.invalid", username: "reader", identityID: k1.id)
                case .jumpHost: z = ConnectionProfile(name: "Z", host: "z.invalid", username: "reader", identityID: library.yKey.id,
                                                      jumpHost: JumpHost(host: "jump.invalid", username: "reader", identityID: k1.id))
                }
                _ = try await model.metadataStore.update(origin: UUID()) {
                    $0.identities.append(k2); $0.connections = [x, library.y] + (z.map { [$0] } ?? [])
                }
                await model.load()
                let context = "\(removal ? "Removing" : "Editing") with \(other)"
                if removal { await model.removeConnection(x) }
                else { var edited = x; edited.identityID = k2.id; await model.saveConnection(edited) }
                if other == .nothing { try await assertLocked([k1], in: store, context) }
                else { try await assertUnlocked([k1], in: store, context) }
                try await assertUnlocked([library.yKey], in: store, context)
                if !removal {
                    // The new key was not unlocked, and unlocks as any key does.
                    try await assertLocked([k2], in: store, context)
                    try await EncryptedKeyFixture.unlock(k2, in: store)
                    try await assertUnlocked([k2], in: store, context)
                }
            }
        }
    }

    /// Keys outlive the connection that used them (after a trust reset or Demo), so a window that hears of
    /// another's edit or removal of that connection locks the key even with no session to end, in Demo too.
    func testKeyOfAConnectionRemovedElsewhereLocksWithoutAnActiveSession() async throws {
        for inDemo in [false, true] {
            let library = try await keyedLibrary()
            let model = library.model
            let second = try AppModel(directory: library.directory, identities: EncryptedKeyFixture.makeStore())
            await second.load()
            await model.resetTrust(for: library.x)
            if inDemo { await model.setDemo(true) }
            try await assertUnlocked(library.all, in: library.store, "Demo \(inDemo): before")
            await second.removeConnection(library.x)
            try await waitUntil("Demo \(inDemo): X's key locked") {
                (try? await EncryptedKeyFixture.isUnlocked(library.xKey, in: library.store)) == false
            }
            try await assertLocked([library.jumpKey], in: library.store, "Demo \(inDemo)")
            try await assertUnlocked([library.yKey], in: library.store, "Demo \(inDemo)")
        }
    }

    /// A download of another connection that is queued while one connection is edited still has its key when
    /// it starts, instead of failing for a passphrase.
    func testQueuedDownloadNeedingAKeyCompletesAfterAnotherConnectionIsEdited() async throws {
        let store = EncryptedKeyFixture.makeStore()
        let service = KeyedDownloadService(identities: store)
        let library = try await keyedLibrary(fileService: service, store: store)
        await service.know(library.all)
        let model = library.model
        await service.hold("/first.bin")
        model.enqueueDownload(profile: library.y, entry: file("first.bin"))
        model.enqueueDownload(profile: library.y, entry: file("second.bin"))
        let manager = try XCTUnwrap(model.downloads)
        try await waitUntil("The first download started") { manager.items.first?.state == .downloading }
        var edited = library.x; edited.host = "moved.invalid"
        await model.saveConnection(edited)
        await model.resetTrust(for: library.x)
        await service.release("/first.bin")
        try await waitUntil("The queued download finished") { manager.items.last?.state == .completed }
        XCTAssertEqual(manager.items.map(\.state), [.completed, .completed])
        let finished = await service.finished
        XCTAssertEqual(finished, ["/first.bin", "/second.bin"])
    }

}

// MARK: - Folder transfers

/// Ordinary transfers use their real queues but only this synthetic service.
/// A suspended stream lets both explicit release and cancellation wake a file.
private actor FolderTransferBrowser: FakeFileService, HostSessionClosing, RemoteFileSessionClosing, RemoteFileUploading {
    private var held: [String: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)] = [:]
    private(set) var startedFiles: [String] = []
    private(set) var cancelledFiles = Set<String>()
    private(set) var closedHosts: [UUID] = []
    private(set) var sessionCloses = 0
    private var conflicts = Set<String>()
    private var closeGate: AsyncStream<Void>?
    func holdClose(until gate: AsyncStream<Void>) { closeGate = gate }
    func closeSession(of id: UUID) async {
        closedHosts.append(id)
        if let closeGate { for await _ in closeGate {} }
    }
    func closeSessionPreservingUnlockedIdentities() { sessionCloses += 1 }
    func hold(_ name: String) { held[name] = AsyncStream<Void>.makeStream() }
    func release(_ name: String) { held.removeValue(forKey: name)?.continuation.finish() }
    func conflict(_ name: String) { conflicts.insert(name) }
    private func begin(_ name: String) async throws {
        startedFiles.append(name)
        if let gate = held[name] { for await _ in gate.stream {} }
        if Task.isCancelled { cancelledFiles.insert(name); throw CancellationError() }
    }
    func downloadSnapshotFile(profile: ConnectionProfile, path: String, canonicalRoot: String, destination: URL, limit: Int,
                              progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        guard RemotePath.parent(of: path).utf8.elementsEqual(canonicalRoot.utf8), limit >= 1 else { throw RemoteFileError.invalidPath }
        try await begin(path)
        try Data([1]).write(to: destination)
        return .init(name: RemotePath.name(of: path), path: path, kind: .file, size: 1)
    }
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let version = try await source.describe()
        await started(version, 0)
        try await begin(request.name)
        if conflicts.contains(request.name) { throw RemoteUploadError.destinationExists(request.name) }
        try await source.send(from: 0, expecting: version) { _ in }
        return .init(name: request.name, path: request.directory + "/" + request.name, kind: .file, size: version.size)
    }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {}
}

/// Keep a real manager's slot occupied through cancellation, as a Files read
/// can do. The first listing is beyond the durable preparation checkpoint.
private actor FolderControlService: FolderTransferService {
    enum Phase { case preparation, listing }
    private var holds: Set<Phase> = [.preparation, .listing]
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var waiting: Phase?

    private func wait(_ phase: Phase) async throws {
        if holds.remove(phase) != nil {
            waiting = phase
            await withCheckedContinuation { waiter = $0 }
        }
        try Task.checkCancellation()
    }
    func proceed() {
        waiting = nil
        waiter?.resume()
        waiter = nil
    }
    func releaseAll() {
        holds.removeAll()
        proceed()
    }
    func prepare(_ job: FolderTransfer) async throws { try await wait(.preparation) }
    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        try await wait(.listing)
    }
    func finish() async {}
    func create(_ path: String) async throws { throw RemoteFileError.unsupportedFile }
    func establish(_ path: String, id: UUID) async throws { throw RemoteFileError.unsupportedFile }
    func confirm(_ path: String, id: UUID) async throws -> Bool { throw RemoteFileError.unsupportedFile }
    func release(_ path: String, id: UUID) async throws { throw RemoteFileError.unsupportedFile }
    func details(_ path: String) async throws -> TransferSourceVersion { throw RemoteFileError.unsupportedFile }
    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             attempt: FolderDownloadAttempt?, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        throw RemoteFileError.unsupportedFile
    }
    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        throw RemoteFileError.unsupportedFile
    }
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult] {
        throw RemoteFileError.unsupportedFile
    }
}

/// One queue, separate scene registrations. No method opens the URLs it receives
/// or has a transport, including when retrying from another window.
@MainActor private final class FolderQueueFixture: FolderTransferQueue {
    var items: [FolderTransfer] = []
    var activeID: UUID?
    var persistenceError: String?
    private(set) var scenes = Set<UUID>()
    var isForeground: Bool { !scenes.isEmpty }
    var requests: [FolderTransferRequest] = []
    var submittedKeys: [ServerHostKeys] = []
    var reviewRequests: [UUID] = []
    var reviewResult: FolderUploadReview?
    var reviewGate: AsyncStream<Void>?
    private(set) var inspecting: UUID?
    private var inspectionWaiters: [CheckedContinuation<Void, Never>] = []
    var drainingInspection: Bool { !inspectionWaiters.isEmpty }
    var refuseRemoval = false
    private(set) var outstandingReview: FolderUploadReview?
    private(set) var discardedReviews: [(jobID: UUID, reviewID: UUID?)] = []
    var refuseSubmission = false
    var interrupted: [UUID] = []
    var removed: [UUID] = []
    var arrival: (UUID, RemotePathKey)?
    var export: URL?
    var readResults: (@MainActor (FolderTransferResult.Group?, Int64) async throws -> FolderTransferResults)?
    private(set) var closedResults: [UUID] = []
    var holdStop = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func activate(_ id: UUID, on profile: ConnectionProfile) {
        activeID = id
        items = [FolderTransfer(id: id, profile: profile, name: "Notes", remotePath: "/srv/Notes", direction: .download,
                                state: .running, prepared: true)]
    }
    func session() -> FolderTransferSession {
        FolderTransferSession(queue: self) { [self] request, _, keys in
            requests.append(request)
            submittedKeys.append(keys)
            if case .recover(let review) = request { XCTAssertEqual(outstandingReview?.id, review.id) }
            if refuseSubmission { throw RemoteFileError.unavailable("This review expired.") }
            outstandingReview = nil
        }
    }
    func reviewUpload(_ id: UUID) async throws -> FolderUploadReview {
        reviewRequests.append(id)
        let result = reviewResult
        outstandingReview = result
        if let reviewGate {
            inspecting = id
            defer {
                inspecting = nil
                for waiter in inspectionWaiters { waiter.resume() }
                inspectionWaiters = []
            }
            for await _ in reviewGate {}
        }
        guard let result else { throw RemoteFileError.unavailable("Couldn’t read the protected copy.") }
        return result
    }
    func discardUploadReview(_ jobID: UUID, reviewID: UUID?) {
        discardedReviews.append((jobID, reviewID))
        guard outstandingReview?.jobID == jobID, reviewID == nil || outstandingReview?.id == reviewID else { return }
        outstandingReview = nil
    }
    func setForeground(_ foreground: Bool, sceneID: UUID) {
        if foreground { scenes.insert(sceneID) }
        else { removeScene(sceneID) }
    }
    func removeScene(_ sceneID: UUID) {
        // The real manager records the interruption synchronously. Its slot
        // stays occupied until interrupt() finishes waiting for the worker.
        guard scenes.remove(sceneID) != nil, scenes.isEmpty, let activeID else { return }
        recordInterruption(activeID, reason: FolderTransferFailure.interrupted.localizedDescription)
    }
    private func recordInterruption(_ id: UUID, reason: String) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].state == .preparing || items[index].state == .running else { return }
        items[index].recordStop(.interrupted, reason: reason)
    }
    func finishLocalWork() {}
    func pause(_ id: UUID) { XCTFail("Unexpected pause") }
    func cancel(_ id: UUID) { XCTFail("Unexpected cancellation") }
    func interrupt(reason: String) async {
        guard let id = activeID else { return }
        XCTAssertFalse(reason.isEmpty)
        interrupted.append(id)
        // Key-lifetime tests can hold the request before the worker observes
        // it. Never free the slot while leaving a running row behind.
        if holdStop { await withCheckedContinuation { waiters.append($0) } }
        guard activeID == id else { return }
        recordInterruption(id, reason: reason)
        activeID = nil
    }
    func finishStop() {
        holdStop = false
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
    func drainUploadInspection(for jobs: Set<UUID>) async {
        guard let inspecting, jobs.contains(inspecting) else { return }
        await withCheckedContinuation { inspectionWaiters.append($0) }
    }
    func remove(_ id: UUID) throws { try remove([id]) }
    func remove(_ ids: Set<UUID>) throws {
        if let activeID, ids.contains(activeID) { throw FolderTransferFailure.busy }
        if let inspecting, ids.contains(inspecting) { throw FolderTransferFailure.busy }
        if refuseRemoval { throw CocoaError(.fileWriteOutOfSpace) }
        removed += items.map(\.id).filter { ids.contains($0) }
        items.removeAll { ids.contains($0.id) }
    }
    func completedURL(_ id: UUID) throws -> URL { try XCTUnwrap(export) }
    func results(_ id: UUID, in group: FolderTransferResult.Group?, after: Int64) async throws -> FolderTransferResults {
        try await XCTUnwrap(readResults)(group, after)
    }
    func closeResults(_ id: UUID) { closedResults.append(id) }
    func changes(on connection: UUID, in directory: String) -> Int {
        guard let arrival, connection == arrival.0, RemotePathKey(directory) == arrival.1 else { return 0 }
        return 1
    }
}

@MainActor final class FolderTransferUITests: XCTestCase {
    private let server = ConnectionProfile(name: "Archive", host: "archive.invalid", username: "reader",
                                           identityID: UUID(), startingDirectory: "/srv")
    private let folder = RemoteEntry(name: "Notes", path: "/srv/Notes", kind: .directory)

    private func window(_ queue: FolderQueueFixture, directory: URL? = nil, foreground: Bool = true,
                        identities: IdentityStore? = nil, browser: FolderTransferBrowser = FolderTransferBrowser(),
                        installer: DisconnectKeyInstaller = DisconnectKeyInstaller()) throws -> AppModel {
        try AppModel(directory: directory ?? temporaryURL(), fileService: browser, publicKeyInstaller: installer, identities: identities,
                     initiallyForeground: foreground, folderSession: queue.session())
    }

    private func managedWindow(_ queue: FolderTransferManager, directory: URL,
                               browser: FolderTransferBrowser = FolderTransferBrowser()) throws -> AppModel {
        let session = FolderTransferSession(queue: queue) { _, _, _ in XCTFail("Unexpected folder submission") }
        return try AppModel(directory: directory, fileService: browser, folderSession: session)
    }

    private func grantShortTime(_ model: AppModel) {
        model.downloads?.protectedDataAvailable = { true }
        for coordinator in [model.backgroundDownloads, model.backgroundTransfers] {
            coordinator.beginShortTime = { _, _ in UIBackgroundTaskIdentifier(rawValue: 41) }
            coordinator.endShortTime = { _ in }
            coordinator.pause = { _ in
                let gate = AsyncStream<Void>.makeStream()
                defer { gate.continuation.finish() }
                for await _ in gate.stream {}
                try Task.checkCancellation()
            }
            coordinator.askedForTask = { _ in XCTFail("A one-byte fixture shouldn't request continued processing") }
        }
    }

    private func file(_ name: String) throws -> URL {
        let url = try temporaryFolder().appendingPathComponent(name)
        try Data([1]).write(to: url)
        return url
    }

    private func download(_ name: String) -> RemoteEntry {
        .init(name: name, path: "/srv/" + name, kind: .file, size: 1)
    }

    private func holdPreparation(_ job: FolderTransfer, on queue: FolderTransferManager) async throws -> FolderControlService {
        let service = FolderControlService()
        let source = job.direction == .upload ? try temporaryFolder() : nil
        try queue.start(job, source: source, service: service)
        addTeardownBlock { @MainActor in
            if let active = queue.activeID { queue.cancel(active) }
            await service.releaseAll()
            try await waitUntil("the folder control fixture to drain") { queue.activeID == nil }
        }
        try await waitUntil("the worker to enter preflight") { await service.waiting == .preparation }
        return service
    }

    @discardableResult private func connect(_ model: AppModel, to profile: ConnectionProfile) async throws -> ServerHostKeys {
        model.metadata.connections = [profile]
        model.metadata.identities = profile.identityIDs.map {
            IdentityMetadata(id: $0, name: "Fixture", publicKey: "fixture", fingerprint: "fixture",
                             requiresPassphrase: false, keychainReference: "fixture")
        }
        try await model.metadataStore.save(model.metadata)
        for endpoint in HostEndpoint.all(of: profile) {
            let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
            try await model.trust.trustUnknown(endpoint: endpoint, key: HostKeyDetails(publicKey: key))
        }
        model.markConnected(profile.id)
        let trusted = await model.trust.trustedKeys(for: profile)
        return try XCTUnwrap(trusted)
    }

    private func pendingReview(_ queue: FolderQueueFixture, in model: AppModel, profile: ConnectionProfile? = nil) async throws
        -> (FolderTransfer, FolderUploadReview) {
        let profile = profile ?? server
        let trusted = try await connect(model, to: profile)
        var item = FolderTransfer(profile: profile, name: folder.name, remotePath: folder.path, direction: .upload,
                                  state: .interrupted, files: 3, completedFiles: 1, bytes: 2, totalBytes: 14,
                                  discoveryComplete: true, prepared: true, trusted: trusted)
        item.unacknowledged = 2
        let review = FolderUploadReview(jobID: item.id, entries: [
            .init(id: UUID(), path: "Plans/Caf\u{E9}.txt", size: 5),
            .init(id: UUID(), path: "Plans/Cafe\u{301}.txt", size: 7)
        ])
        queue.items = [item]
        queue.reviewResult = review
        return (item, review)
    }

    private func failedPage(after: Int64, of total: Int, isLive: Bool = false) -> FolderTransferResults {
        let end = min(Int(after) + 100, total)
        return .init(counts: .init(failed: total), rows: (Int(after)..<end).map {
            .init(id: UUID(), path: "\($0)", isFolder: false, size: 1, reason: "Refused", inFlight: false)
        }, next: end < total ? Int64(end) : nil, isLive: isLive)
    }

    func testResultsAddPagesInOrderAndReplaceCountsWithAnError() async throws {
        let queue = FolderQueueFixture(), loader = FolderResultsLoader(queue: queue, id: UUID(), group: .failed)
        queue.readResults = { [self] _, after in failedPage(after: after, of: 250) }
        await loader.follow()
        XCTAssertEqual(loader.results?.rows.map(\.path), (0..<100).map(String.init))
        XCTAssertTrue(loader.hasMore)
        let first = loader.trigger
        loader.showMore()
        XCTAssertNotEqual(loader.trigger, first, "The screen's own task reads the next rows")
        loader.showMore()
        await loader.load()
        XCTAssertEqual(loader.results?.rows.map(\.path), (0..<250).map(String.init))
        XCTAssertFalse(loader.hasMore)

        queue.readResults = { _, _ in throw RemoteFileError.unavailable("The record is damaged.") }
        await loader.load()
        XCTAssertNil(loader.results, "An unreadable record has no counts to show")
        XCTAssertEqual(loader.problem, RemoteFileError.unavailable("The record is damaged.").localizedDescription)
        queue.readResults = { _, _ in throw CancellationError() }
        await loader.load()
        XCTAssertNotNil(loader.problem)
        let failed = loader.trigger
        loader.tryAgain()
        XCTAssertNotEqual(loader.trigger, failed)
        queue.readResults = { [self] _, after in failedPage(after: after, of: 1) }
        await loader.load()
        XCTAssertEqual(loader.results?.rows.count, 1)
        XCTAssertNil(loader.problem)
    }

    func testALateResultsReadCannotReplaceANewerOne() async throws {
        let queue = FolderQueueFixture(), loader = FolderResultsLoader(queue: queue, id: UUID(), group: .failed)
        let gate = AsyncStream<Void>.makeStream()
        queue.readResults = { [self] _, after in
            for await _ in gate.stream {}
            return failedPage(after: after, of: 9)
        }
        let late = Task.immediate { await loader.load() }
        queue.readResults = { [self] _, after in failedPage(after: after, of: 2) }
        await loader.load()
        gate.continuation.finish()
        await late.value
        XCTAssertEqual(loader.results?.counts.failed, 2)
    }

    func testLiveResultsReloadUntilTheTransferStops() async throws {
        let queue = FolderQueueFixture(), loader = FolderResultsLoader(queue: queue, id: UUID(), group: .failed)
        var reads = 0
        queue.readResults = { [self] _, after in
            reads += 1
            return failedPage(after: after, of: reads, isLive: reads < 2)
        }
        await loader.follow()
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(loader.results?.counts.failed, 2)
    }

    func testResultsReloadWhenTheTransferOrTheForegroundChanges() async throws {
        let queue = FolderQueueFixture(), id = UUID()
        queue.activate(id, on: server)
        let loader = FolderResultsLoader(queue: queue, id: id), running = loader.trigger
        XCTAssertFalse(running.isForeground)
        queue.items[0].message = "Progress"
        XCTAssertEqual(loader.trigger, running, "Progress must not restart a live read")
        queue.setForeground(true, sceneID: UUID())
        let returned = loader.trigger
        XCTAssertNotEqual(returned, running)
        queue.activeID = nil
        XCTAssertNotEqual(loader.trigger, returned)
    }

    func testOnlyExplicitConsentSubmitsTheReviewedNamesAndKeysOnce() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        var profile = server
        profile.jumpHost = JumpHost(host: "jump.invalid", port: 2200, username: "hop", identityID: UUID())
        let (item, review) = try await pendingReview(queue, in: model, profile: profile)
        model.reviewFolderTransfers()
        XCTAssertNil(model.folderTransferNotice)
        XCTAssertTrue(model.canReviewFolderUpload(item))
        XCTAssertTrue(queue.reviewRequests.isEmpty, "Rendering the row must not open the journal")
        await model.reviewFolderUpload(item)
        let page = try XCTUnwrap(model.folderUploadReview?.confirmation)
        XCTAssertEqual(page.id, review.id)
        XCTAssertEqual(page.destination, "Archive\nreader@archive.invalid:22\nVia hop@jump.invalid:2200\n/srv/Notes")
        XCTAssertTrue(page.readLimit.contains("\(review.maximumReadBytes.formatted()) bytes"))
        XCTAssertEqual(item.uploadReviewLabel, "Review 2 unconfirmed files for Notes")
        XCTAssertTrue(page.checksFinals)
        XCTAssertFalse(page.checksTemporaryPrefixes)
        XCTAssertEqual(page.review.maximumReadBytes, 28)
        XCTAssertTrue(page.readLimit.contains("check for file growth"))
        XCTAssertTrue(page.readLimit.contains("some may be read again"))
        XCTAssertTrue(page.consent.contains("even if someone else wrote them"))
        XCTAssertTrue(page.consent.contains("only the listed temporary files that match the protected copies in full"))
        // Times are only checked for changes. Setting them on an upload is best effort, so they needn't match the copy's.
        XCTAssertTrue(FolderUploadConfirmation.finalCheck.contains("modification times don’t change meanwhile"))
        XCTAssertTrue(FolderUploadConfirmation.finalCheck.contains("compares every byte with the protected copy"))
        XCTAssertTrue(FolderUploadConfirmation.finalCheck.contains("counts as a verified match"))
        XCTAssertEqual(page.review.entries.map { Data($0.path.utf8) }, review.entries.map { Data($0.path.utf8) })
        XCTAssertEqual(Set(page.review.entries.map(\.temporaryPath)).count, 2)
        XCTAssertTrue(page.review.entries.allSatisfy { $0.temporaryPath.hasPrefix("Plans/.") })
        for entry in page.review.entries {
            let label = "Check final file. Protected copy, \(entry.size.formatted()) bytes. Final file, \(entry.path). Temporary file, must match in full, \(entry.temporaryPath)"
            XCTAssertTrue(entry.reviewLabel.utf8.elementsEqual(label.utf8))
        }
        await model.confirmFolderUpload(review.id, acceptingMatches: false)
        await model.confirmFolderUpload(UUID(), acceptingMatches: true)
        await model.startFolderTransfer(.recover(review), to: model.folderTransferTarget(profile))
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertEqual(model.folderUploadReview?.confirmation?.id, review.id)
        model.errorMessage = nil
        let first = Task.immediate { await model.confirmFolderUpload(review.id, acceptingMatches: true) }
        await model.confirmFolderUpload(review.id, acceptingMatches: true)
        await first.value
        await model.confirmFolderUpload(review.id, acceptingMatches: true)
        guard case .recover(let accepted) = queue.requests.first else { return XCTFail("Missing explicit recovery") }
        XCTAssertEqual(accepted.id, review.id)
        XCTAssertEqual(accepted.jobID, item.id)
        XCTAssertEqual(accepted.entries.map(\.id), review.entries.map(\.id))
        XCTAssertEqual(queue.requests.count, 1)
        XCTAssertEqual(queue.submittedKeys, [try XCTUnwrap(item.trusted)])
        XCTAssertNil(model.folderUploadReview)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.folderTransferNotice, item)
    }

    func testTheReviewSwitchSaysAllOfItsConsent() async throws {
        try describeViews()
        let queue = FolderQueueFixture(), model = try window(queue)
        let (item, _) = try await pendingReview(queue, in: model)
        await model.reviewFolderUpload(item)
        let page = try XCTUnwrap(model.folderUploadReview?.confirmation)
        let screen = try TestWindow.show(FolderUploadReviewView(model: model, value: page), width: 375, height: 2000)
        defer { screen.close() }
        try await waitUntil("the consent switch") {
            screen.spoken.contains { $0.accessibilityLabel == page.consent && $0.accessibilityTraits.contains(.toggleButton) }
        }
    }

    func testTemporaryOnlyReviewCanRemoveAMatchingPrefixButNeverAcceptAFinal() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        let (item, original) = try await pendingReview(queue, in: model)
        let entries = original.entries.map {
            FolderUploadReview.Entry(id: $0.id, path: $0.path, size: $0.size, canAcceptFinal: false)
        }
        queue.reviewResult = .init(jobID: item.id, entries: entries)
        await model.reviewFolderUpload(item)
        let page = try XCTUnwrap(model.folderUploadReview?.confirmation)
        XCTAssertFalse(page.checksFinals)
        XCTAssertTrue(page.checksTemporaryPrefixes)
        XCTAssertEqual(page.review.maximumReadBytes, 14)
        XCTAssertTrue(page.readLimit.contains("\(page.review.maximumReadBytes.formatted()) bytes"))
        XCTAssertTrue(page.consent.contains("match the start"))
        XCTAssertTrue(page.consent.contains("No existing final file will count"))
        XCTAssertFalse(page.consent.contains("count identical files"))
        XCTAssertTrue(page.confirmationHint.contains("never accepted"))
        XCTAssertTrue(FolderUploadConfirmation.prefixCheck.contains("empty or shorter"))
        XCTAssertTrue(FolderUploadConfirmation.prefixCheck.contains("even if identical"))
        XCTAssertTrue(FolderUploadConfirmation.consequence.contains("without replacing"))
        XCTAssertTrue(FolderUploadConfirmation.consequence.contains("may refuse cleanup or resending"))
        // A server can offer hard links and still refuse one after the whole file has been sent.
        XCTAssertTrue(FolderUploadConfirmation.consequence.contains("can leave a new temporary file"))
        for entry in page.review.entries {
            let label = "Temporary file only. Protected copy, \(entry.size.formatted()) bytes. Final name, must be free, \(entry.path). Temporary file, must match from the start, \(entry.temporaryPath)"
            XCTAssertTrue(entry.reviewLabel.utf8.elementsEqual(label.utf8))
        }
        await model.confirmFolderUpload(page.id, acceptingMatches: true)
        guard case .recover(let submitted) = queue.requests.first else { return XCTFail("Missing temporary-file check") }
        XCTAssertEqual(submitted.id, page.id)
        XCTAssertEqual(submitted.entries.map(\.canAcceptFinal), [false, false])
    }

    func testMixedReviewNamesTheFinalEligibleForAcceptanceAndBoundsEachRead() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        let (item, original) = try await pendingReview(queue, in: model)
        let part = original.entries[1]
        queue.reviewResult = .init(jobID: item.id, entries: [
            original.entries[0], .init(id: part.id, path: part.path, size: part.size, canAcceptFinal: false)
        ])
        await model.reviewFolderUpload(item)
        let page = try XCTUnwrap(model.folderUploadReview?.confirmation)
        XCTAssertTrue(page.checksFinals && page.checksTemporaryPrefixes)
        XCTAssertEqual(page.review.maximumReadBytes, 20)
        XCTAssertTrue(page.readLimit.contains("\(page.review.maximumReadBytes.formatted()) bytes"))
        XCTAssertEqual(page.review.entries.map(\.scopeLabel), ["Check final file", "Temporary file only"])
        XCTAssertTrue(page.consent.contains("marked “Check final file”, even if someone else wrote them"))
        XCTAssertTrue(page.consent.contains("for “Temporary file only”, match the start"))
        await model.confirmFolderUpload(page.id, acceptingMatches: true)
        guard case .recover(let submitted) = queue.requests.first else { return XCTFail("Missing mixed review") }
        XCTAssertEqual(submitted.entries.map(\.canAcceptFinal), [true, false])
        XCTAssertEqual(submitted.entries.map(\.id), original.entries.map(\.id))
    }

    func testReviewUnavailableForUnpreparedBusyUntrustedAndUnrelatedRows() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        let (item, _) = try await pendingReview(queue, in: model)
        var unprepared = item, incomplete = item, noPending = item, retiring = item, running = item
        unprepared.prepared = false
        incomplete.discoveryComplete = false
        noPending.unacknowledged = 0
        retiring.retiring = true
        running.state = .running
        var download = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .download,
                                      state: .paused, discoveryComplete: true, prepared: true, trusted: item.trusted)
        var missingKeys = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .upload,
                                         state: .failed, discoveryComplete: true, prepared: true)
        download.unacknowledged = 1
        missingKeys.unacknowledged = 1
        for unavailable in [unprepared, incomplete, noPending, retiring, running, download, missingKeys] {
            queue.items = [unavailable]
            XCTAssertFalse(model.canReviewFolderUpload(unavailable))
            await model.reviewFolderUpload(unavailable)
        }
        XCTAssertTrue(missingKeys.recoveryLabel?.contains("host keys") == true)
        XCTAssertTrue(incomplete.recoveryLabel?.contains("file list is incomplete") == true)
        queue.items = [item]
        queue.activeID = UUID()
        await model.reviewFolderUpload(item)
        queue.activeID = nil
        model.isForeground = false
        await model.reviewFolderUpload(item)
        model.isForeground = true
        model.demo = true
        await model.reviewFolderUpload(item)
        model.demo = false
        model.connectionStates[server.id] = nil
        await model.reviewFolderUpload(item)
        XCTAssertTrue(queue.reviewRequests.isEmpty)
        XCTAssertNil(model.folderUploadReview)
        XCTAssertTrue(queue.requests.isEmpty)
    }

    func testLateReviewCannotReplaceANewerReviewAfterWindowBackgroundsAndReturns() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let model = try window(queue, directory: directory), sibling = try window(queue, directory: directory)
        let (item, first) = try await pendingReview(queue, in: model)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        queue.reviewGate = gate.stream
        let reading = Task.immediate { await model.reviewFolderUpload(item) }
        try await waitUntil("Reading the first local review") { queue.reviewRequests == [item.id] }
        queue.reviewGate = nil
        await model.reviewFolderUpload(item)
        XCTAssertEqual(queue.reviewRequests, [item.id])
        model.isForeground = false
        XCTAssertTrue(sibling.isForeground && queue.isForeground)
        XCTAssertNil(model.folderUploadReview)
        XCTAssertEqual(queue.discardedReviews.count, 1)
        XCTAssertEqual(queue.discardedReviews.first?.jobID, item.id)
        XCTAssertNil(queue.discardedReviews.first?.reviewID, "No manager nonce was available during inspection")
        XCTAssertNil(queue.outstandingReview)
        model.isForeground = true
        let second = FolderUploadReview(jobID: item.id, entries: first.entries)
        queue.reviewResult = second
        await model.reviewFolderUpload(item)
        gate.continuation.finish()
        await reading.value
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, first.id, "The late result must be revoked by nonce")
        XCTAssertEqual(queue.outstandingReview?.id, second.id)
        await model.confirmFolderUpload(first.id, acceptingMatches: true)
        await sibling.confirmFolderUpload(second.id, acceptingMatches: true)
        XCTAssertEqual(model.folderUploadReview?.confirmation?.id, second.id)
        model.isForeground = false
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, second.id)
        XCTAssertNil(queue.outstandingReview)
        model.isForeground = true
        await model.confirmFolderUpload(second.id, acceptingMatches: true)
        XCTAssertNil(model.folderUploadReview)
        XCTAssertTrue(queue.requests.isEmpty)
    }

    func testScopedIdleInterruptAndParentSheetDismissalRevokeTheManagerReview() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let model = try window(queue, directory: directory), sibling = try window(queue, directory: directory)
        let (item, first) = try await pendingReview(queue, in: model)
        model.sheet = .folderTransfers
        await model.reviewFolderUpload(item)
        XCTAssertEqual(queue.outstandingReview?.id, first.id)
        XCTAssertNil(queue.activeID)
        await sibling.interruptFolderTransfer(reason: "Another route") { $0.id != item.profile.id }
        XCTAssertTrue(queue.discardedReviews.isEmpty)
        XCTAssertEqual(model.folderUploadReview?.confirmation?.id, first.id)
        await sibling.interruptFolderTransfer(reason: "Route closed") { $0.id == item.profile.id }
        XCTAssertEqual(queue.discardedReviews.last?.jobID, item.id)
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, first.id)
        XCTAssertNil(queue.outstandingReview)
        XCTAssertNil(model.folderUploadReview)
        let next = FolderUploadReview(jobID: item.id, entries: first.entries)
        queue.reviewResult = next
        await model.reviewFolderUpload(item)
        XCTAssertEqual(queue.outstandingReview?.id, next.id)
        model.sheet = nil
        XCTAssertNil(queue.outstandingReview)
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, next.id)
        await model.confirmFolderUpload(next.id, acceptingMatches: true)
        XCTAssertTrue(queue.requests.isEmpty)
    }

    func testLateSceneRetirementCanOnlyRevokeItsOwnManagerNonce() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let model = try window(queue, directory: directory), sibling = try window(queue, directory: directory)
        let (item, first) = try await pendingReview(queue, in: model)
        await model.reviewFolderUpload(item)
        let oldRequestID = try XCTUnwrap(model.folderUploadReview?.request.id)
        // The old scene can retire after the manager has issued another
        // window a fresh review, even when both requests are for this job.
        let next = FolderUploadReview(jobID: item.id, entries: first.entries)
        queue.reviewResult = next
        _ = try await queue.reviewUpload(item.id)
        _ = model.folderSession?.leave()
        model.cancelFolderUploadReview(oldRequestID)
        XCTAssertTrue(sibling.isForeground && queue.isForeground)
        XCTAssertNil(model.folderUploadReview)
        XCTAssertEqual(queue.discardedReviews.count, 1)
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, first.id)
        XCTAssertEqual(queue.outstandingReview?.id, next.id)
    }

    func testCancelledConfirmationRevokesManagerPermissionBeforeSubmission() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        let (item, review) = try await pendingReview(queue, in: model)
        await model.reviewFolderUpload(item)
        XCTAssertEqual(queue.outstandingReview?.id, review.id)
        let confirming = Task { await model.confirmFolderUpload(review.id, acceptingMatches: true) }
        confirming.cancel()
        await confirming.value
        XCTAssertNil(model.folderUploadReview)
        XCTAssertNil(queue.outstandingReview)
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, review.id)
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    func testStrictRetryAnotherReviewAndRemovalInvalidateSiblingConsent() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let model = try window(queue, directory: directory), other = try window(queue, directory: directory)
        let (item, review) = try await pendingReview(queue, in: model)
        other.metadata = model.metadata
        other.markConnected(server.id)
        await model.reviewFolderUpload(item)
        XCTAssertNotNil(model.folderUploadReview?.confirmation)
        let retiredRequest = try XCTUnwrap(model.folderUploadReview?.request.id)
        let second = FolderUploadReview(jobID: item.id, entries: review.entries)
        queue.reviewResult = second
        await other.reviewFolderUpload(item)
        XCTAssertNil(model.folderUploadReview)
        XCTAssertEqual(other.folderUploadReview?.confirmation?.id, second.id)
        model.cancelFolderUploadReview(retiredRequest)
        XCTAssertEqual(queue.discardedReviews.count, 1)
        XCTAssertEqual(queue.discardedReviews.first?.reviewID, review.id)
        XCTAssertEqual(queue.outstandingReview?.id, second.id)
        await model.confirmFolderUpload(review.id, acceptingMatches: true)
        await model.startFolderTransfer(.retry(item.id), to: model.folderTransferTarget(server))
        XCTAssertNil(other.folderUploadReview)
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, second.id)
        await other.confirmFolderUpload(second.id, acceptingMatches: true)
        guard case .retry(let id) = queue.requests.first else { return XCTFail("Retry must stay strict") }
        XCTAssertEqual(id, item.id)
        XCTAssertEqual(queue.reviewRequests.count, 2)
        queue.reviewResult = .init(jobID: item.id, entries: review.entries)
        await model.reviewFolderUpload(item)
        let third = try XCTUnwrap(model.folderUploadReview?.confirmation)
        other.removeFolderTransfer(item.id)
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, third.id)
        await model.confirmFolderUpload(third.id, acceptingMatches: true)
        XCTAssertNil(model.folderUploadReview)
        XCTAssertEqual(queue.removed, [item.id])
        XCTAssertEqual(queue.requests.count, 1)
    }

    func testRemovingAnotherRowPreservesTheSameUploadReviewThroughReadingAndConfirmation() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let owner = try window(queue, directory: directory), removing = try window(queue, directory: directory)
        let (upload, review) = try await pendingReview(queue, in: owner)
        removing.metadata = owner.metadata
        let downloads = ["One", "Two"].map {
            FolderTransfer(profile: server, name: $0, remotePath: "/srv/" + $0, direction: .download,
                           state: .completed, discoveryComplete: true, prepared: true)
        }
        queue.items += downloads
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        queue.reviewGate = gate.stream
        let reading = Task.immediate { await owner.reviewFolderUpload(upload) }
        try await waitUntil("the upload journal to open") { queue.inspecting == upload.id }
        let requestID = try XCTUnwrap(owner.folderUploadReview?.request.id)

        for download in downloads {
            queue.refuseRemoval = true
            removing.removeFolderTransfer(download.id)
            XCTAssertNotNil(removing.errorMessage)
            XCTAssertTrue(queue.items.contains(download))
            XCTAssertEqual(owner.folderUploadReview?.request.id, requestID)
            XCTAssertEqual(queue.outstandingReview?.id, review.id)
            removing.errorMessage = nil
            queue.refuseRemoval = false
            removing.removeFolderTransfer(download.id)
            XCTAssertNil(removing.errorMessage)
            XCTAssertFalse(queue.items.contains(download))
            XCTAssertEqual(owner.folderUploadReview?.request.id, requestID)
            XCTAssertTrue(queue.discardedReviews.isEmpty)
            if download.id == downloads[0].id {
                XCTAssertEqual(queue.inspecting, upload.id)
                gate.continuation.finish()
                await reading.value
            }
            XCTAssertEqual(owner.folderUploadReview?.confirmation?.id, review.id)
            XCTAssertEqual(queue.outstandingReview?.id, review.id)
        }
        XCTAssertEqual(queue.reviewRequests, [upload.id])
        XCTAssertEqual(queue.removed, downloads.map(\.id))
        await owner.confirmFolderUpload(review.id, acceptingMatches: true)
        await owner.confirmFolderUpload(review.id, acceptingMatches: true)
        XCTAssertEqual(queue.requests.count, 1)
        guard case .recover(let accepted) = queue.requests.first else { return XCTFail("The original review must still work") }
        XCTAssertEqual(accepted.jobID, upload.id)
        XCTAssertEqual(accepted.id, review.id)
        XCTAssertNil(owner.folderUploadReview)
        XCTAssertNil(queue.outstandingReview)
    }

    func testConfirmationRechecksBothHostKeysEvenWhenTheirReplacementsAreTrusted() async throws {
        var profile = server
        profile.jumpHost = JumpHost(host: "jump.invalid", username: "hop", identityID: UUID())
        for endpoint in HostEndpoint.all(of: profile) {
            let queue = FolderQueueFixture(), model = try window(queue)
            let (item, review) = try await pendingReview(queue, in: model, profile: profile)
            await model.reviewFolderUpload(item)
            XCTAssertEqual(model.folderUploadReview?.confirmation?.id, review.id)
            let replacement = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
            try await model.trust.reset(endpoint: endpoint)
            try await model.trust.trustUnknown(endpoint: endpoint, key: HostKeyDetails(publicKey: replacement))
            model.markConnected(profile.id)
            await model.confirmFolderUpload(review.id, acceptingMatches: true)
            XCTAssertNil(model.folderUploadReview)
            XCTAssertTrue(model.errorMessage?.contains("no longer matches") == true, endpoint.displayName)
            model.errorMessage = nil
            await model.reviewFolderUpload(item)
            XCTAssertTrue(model.errorMessage?.contains("no longer matches") == true, endpoint.displayName)
            XCTAssertEqual(queue.reviewRequests, [item.id])
            XCTAssertTrue(queue.requests.isEmpty)
        }
    }

    func testSiblingTrustResetDiscardsConfirmationEvenIfTheSameJumpKeyReturns() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let model = try window(queue, directory: directory), resetting = try window(queue, directory: directory)
        var profile = server
        profile.jumpHost = JumpHost(host: "jump.invalid", username: "hop", identityID: UUID())
        let (item, review) = try await pendingReview(queue, in: model, profile: profile)
        resetting.metadata = model.metadata
        await model.reviewFolderUpload(item)
        XCTAssertEqual(model.folderUploadReview?.confirmation?.id, review.id)
        await resetting.resetJumpHostTrust(for: profile)
        XCTAssertNil(model.folderUploadReview)
        XCTAssertFalse(model.canReviewFolderUpload(item))
        let endpoint = try XCTUnwrap(HostEndpoint.jumpHost(of: profile))
        try await model.trust.trustUnknown(endpoint: endpoint, key: XCTUnwrap(item.trusted?.jumpHost))
        model.didListFolder(on: profile, generation: model.listingGeneration(profile.id))
        XCTAssertTrue(model.canReviewFolderUpload(item))
        await model.confirmFolderUpload(review.id, acceptingMatches: true)
        XCTAssertTrue(queue.requests.isEmpty)
    }

    func testConfirmationRequiresTheExactSavedRouteAndOriginalIdentities() async throws {
        var profile = server
        let hop = JumpHost(host: "jump.invalid", username: "Jos\u{E9}", identityID: UUID())
        profile.jumpHost = hop
        let queue = FolderQueueFixture(), model = try window(queue)
        let (item, review) = try await pendingReview(queue, in: model, profile: profile)
        for change in 0..<3 {
            let current = FolderUploadReview(jobID: item.id, entries: review.entries)
            queue.reviewResult = current
            model.errorMessage = nil
            await model.reviewFolderUpload(item)
            XCTAssertEqual(model.folderUploadReview?.confirmation?.id, current.id)
            var library = model.metadata
            switch change {
            case 0:
                library.connections[0].jumpHost?.username = "Jose\u{301}"
                XCTAssertEqual(library.connections[0], profile)
            case 1: library.identities.removeAll { $0.id == hop.identityID }
            default: library.identities.removeAll { $0.id == profile.identityID }
            }
            try await model.metadataStore.save(library)
            await model.confirmFolderUpload(current.id, acceptingMatches: true)
            XCTAssertNil(model.folderUploadReview)
            XCTAssertTrue(model.errorMessage?.contains("changed") == true)
            XCTAssertTrue(queue.requests.isEmpty)
            try await model.metadataStore.save(model.metadata)
        }
    }

    func testReviewCancellationRevisionAndBackgroundWhileSubmittingConsumeNoConsent() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let model = try window(queue, directory: directory), other = try window(queue, directory: directory)
        let (item, first) = try await pendingReview(queue, in: model)
        await model.reviewFolderUpload(item)
        let cancelled = try XCTUnwrap(model.folderUploadReview?.request.id)
        model.cancelFolderUploadReview(cancelled)
        XCTAssertNil(queue.outstandingReview)
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, first.id)
        await model.confirmFolderUpload(first.id, acceptingMatches: true)
        let second = FolderUploadReview(jobID: item.id, entries: first.entries)
        queue.reviewResult = second
        await model.reviewFolderUpload(item)
        model.cancelFolderUploadReview(cancelled)
        XCTAssertEqual(model.folderUploadReview?.confirmation?.id, second.id)
        model.sessionRevision += 1
        XCTAssertNil(model.folderUploadReview)
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, second.id)
        await model.confirmFolderUpload(second.id, acceptingMatches: true)
        let third = FolderUploadReview(jobID: item.id, entries: first.entries)
        queue.reviewResult = third
        await model.reviewFolderUpload(item)
        let confirming = Task.immediate { await model.confirmFolderUpload(third.id, acceptingMatches: true) }
        model.isForeground = false
        XCTAssertTrue(other.isForeground && queue.isForeground)
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, third.id)
        XCTAssertNil(queue.outstandingReview)
        model.isForeground = true
        await confirming.value
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertNil(model.folderUploadReview)
        XCTAssertNil(model.errorMessage)
    }

    func testInvalidChangedOrRejectedReviewsDoNotAuthoriseAnotherAttempt() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        let (item, first) = try await pendingReview(queue, in: model)
        let bad: [FolderUploadReview?] = [
            nil, .init(jobID: UUID(), entries: first.entries),
            .init(jobID: item.id, entries: [first.entries[0]]),
            .init(jobID: item.id, entries: [first.entries[0], first.entries[0]])
        ]
        for invalid in bad {
            queue.reviewResult = invalid
            model.errorMessage = nil
            await model.reviewFolderUpload(item)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertNil(model.folderUploadReview)
        }
        queue.reviewResult = first
        await model.reviewFolderUpload(item)
        queue.items[0].unacknowledged = 1
        await model.confirmFolderUpload(first.id, acceptingMatches: true)
        XCTAssertNil(model.folderUploadReview)
        XCTAssertTrue(queue.requests.isEmpty)
        queue.items = [item]
        let retry = FolderUploadReview(jobID: item.id, entries: first.entries)
        queue.reviewResult = retry
        await model.reviewFolderUpload(item)
        queue.refuseSubmission = true
        await model.confirmFolderUpload(retry.id, acceptingMatches: true)
        XCTAssertEqual(model.errorMessage, "This review expired.")
        XCTAssertNil(model.folderUploadReview)
        XCTAssertEqual(queue.discardedReviews.last?.reviewID, retry.id)
        XCTAssertNil(queue.outstandingReview)
        queue.refuseSubmission = false
        await model.confirmFolderUpload(retry.id, acceptingMatches: true)
        XCTAssertEqual(queue.requests.count, 1)
    }

    func testActivitySeparatesUploadedFilesFromVerifiedMatchesAndUnconfirmedFiles() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        let (initial, _) = try await pendingReview(queue, in: model)
        var item = initial
        item.state = .cancelled
        queue.items = [item]
        XCTAssertTrue(item.needsAttention)
        XCTAssertEqual(model.folderTransferNotice, item)
        XCTAssertTrue(item.activityLabel.contains("2 unconfirmed"))
        XCTAssertTrue(item.activityLabel.contains("Retry alone can’t accept existing files"))
        item.state = .running
        item.unacknowledged = 1
        item.matching = 1
        item.completedFiles = 2
        item.bytes = 7
        queue.items = [item]
        queue.activeID = item.id
        let label = FolderActivityStatus(model: model, queue: queue).label
        XCTAssertTrue(label.contains("1 uploaded"))
        XCTAssertTrue(label.contains("1 verified match"))
        XCTAssertTrue(label.contains("1 unconfirmed"))
        XCTAssertFalse(label.contains("transferred"))
        XCTAssertEqual(item.fileFraction, 2.0 / 3.0)
        item.state = .completed
        item.unacknowledged = 0
        item.matching = 2
        item.completedFiles = 3
        item.bytes = item.totalBytes
        XCTAssertEqual(item.stateLabel, "Upload complete")
        XCTAssertTrue(item.activityLabel.contains("1 uploaded"))
        XCTAssertTrue(item.activityLabel.contains("2 verified matches"))
        XCTAssertFalse(item.activityLabel.contains("unconfirmed"))
        XCTAssertEqual(item.fileFraction, 1)
        queue.activeID = nil
    }

    func testOnlyOneDirectFolderOffersASeparateDownload() throws {
        let file = RemoteEntry(name: "one", path: "/srv/one", kind: .file)
        let link = RemoteEntry(name: "alias", path: "/srv/alias", kind: .symlink, link: .target(folder))
        let second = RemoteEntry(name: "Two", path: "/srv/Two", kind: .directory)
        func review(_ entries: [RemoteEntry]) -> SelectionReview {
            let rows = entries.map(FolderRow.init)
            var marks = FolderMarks()
            marks.setVisible(rows, selected: true)
            return SelectionReview(marks: marks, rows: rows, visible: rows, revision: 1, generation: 1)
        }
        XCTAssertEqual(review([folder]).singleFolder, folder)
        XCTAssertTrue(review([folder]).downloads.isEmpty)
        XCTAssertNil(review([folder, second]).singleFolder)
        XCTAssertNil(review([folder, file]).singleFolder)
        XCTAssertEqual(review([folder, file]).downloads, [file])
        XCTAssertNil(review([link]).singleFolder)
        XCTAssertFalse(try XCTUnwrap(link.followingLink()).isTransferFolder)
        XCTAssertNil(review([file]).singleFolder)
    }

    func testPickerCancellationAndDuplicateCallbacksNeverSelectExtraFolders() throws {
        let first = temporaryURL(), other = temporaryURL()
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        var received = [URL?]()
        let cancelled = UploadFolderPicker { received.append($0) }.makeCoordinator()
        cancelled.documentPickerWasCancelled(picker)
        cancelled.documentPicker(picker, didPickDocumentsAt: [first])
        XCTAssertEqual(received, [nil])
        let picked = UploadFolderPicker { received.append($0) }.makeCoordinator()
        picked.documentPicker(picker, didPickDocumentsAt: [first])
        picked.documentPicker(picker, didPickDocumentsAt: [other])
        XCTAssertEqual(received, [nil, first])
        let extra = UploadFolderPicker { received.append($0) }.makeCoordinator()
        extra.documentPicker(picker, didPickDocumentsAt: [first, other])
        XCTAssertEqual(received, [nil, first, nil])
        XCTAssertTrue(try XCTUnwrap(UploadDrop.message(skipped: 1, unread: 0, supportsFolders: true)).contains("Upload Folder"))
        XCTAssertFalse(try XCTUnwrap(UploadDrop.message(skipped: 1, unread: 0, supportsFolders: true)).contains("can’t be uploaded"))
    }

    func testCaptureHasNoCountUntilThePreparedUploadReplacesIt() throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        // The worker publishes no intermediate row for batches in its private journal.
        let staging = FolderTransfer(profile: server, name: "Photos", remotePath: "/srv/Photos", direction: .upload)
        queue.activeID = staging.id
        queue.items = [staging]
        let capturing = FolderActivityStatus(model: model, queue: queue)
        XCTAssertNil(staging.fileFraction)
        XCTAssertEqual(staging.stateLabel, "Preparing a protected copy")
        XCTAssertTrue(staging.progressLabel.contains("local copy"))
        XCTAssertTrue(capturing.label.contains(staging.progressLabel))
        XCTAssertTrue(capturing.label.contains(staging.stateLabel))
        XCTAssertFalse(capturing.label.contains("0 files"))
        XCTAssertFalse(capturing.label.contains("transferred"))
        let prepared = FolderTransfer(id: staging.id, profile: server, name: staging.name, remotePath: staging.remotePath,
                                      direction: .upload, state: .running, files: 3, skipped: 2, totalBytes: 1024,
                                      discoveryComplete: true, prepared: true)
        queue.items = [prepared]
        let uploading = FolderActivityStatus(model: model, queue: queue)
        XCTAssertEqual(prepared.fileFraction, 0)
        XCTAssertEqual(prepared.stateLabel, "Uploading")
        XCTAssertTrue(uploading.label.contains("0 of 3 files"))
        XCTAssertTrue(uploading.label.contains("2 skipped"))
        XCTAssertTrue(uploading.label.contains(prepared.progressLabel))
        XCTAssertFalse(uploading.label.contains("local copy"))
        let interrupted = FolderTransfer(id: staging.id, profile: server, name: staging.name, remotePath: staging.remotePath,
                                         direction: .upload, state: .interrupted, files: 3, discoveryComplete: true)
        XCTAssertNil(interrupted.fileFraction)
        XCTAssertFalse(interrupted.activityLabel.contains("3 files"), "A committed batch is not the whole selection")
        XCTAssertTrue(interrupted.progressLabel.contains("incomplete"))
        XCTAssertEqual(interrupted.action(activeID: nil), .none)
    }

    func testDiscoveryNeverClaimsAnUnverifiedTotal() {
        let scanning = FolderTransfer(profile: server, name: "Notes", remotePath: folder.path, direction: .download, state: .running,
                                      files: 2, completedFiles: 2, bytes: 1024, totalBytes: 1024)
        XCTAssertNil(scanning.fileFraction, "All files seen so far have finished, but another page can still arrive")
        XCTAssertTrue(scanning.progressLabel.contains("2 finished"))
        let final = FolderTransfer(profile: server, name: "Notes", remotePath: folder.path, direction: .download, state: .running,
                                   files: 4, completedFiles: 2, failed: 1, bytes: 1024, totalBytes: 1024, discoveryComplete: true)
        XCTAssertEqual(final.fileFraction, 0.5, "A file without a known size can still be outstanding")
        XCTAssertTrue(final.activityLabel.contains("2 of 4 files"))
        XCTAssertTrue(final.activityLabel.contains("1 failed"))
        XCTAssertTrue(final.activityLabel.contains("Folder download"))
    }

    func testStoppedCaptureOffersRemovalOnlyOnceItsReservationSurvivesDrain() throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        var item = FolderTransfer(profile: server, name: "Photos", remotePath: "/srv/Photos", direction: .upload)
        item.reservation = 1
        item.recordStop(.cancelled, reason: nil)
        queue.items = [item]
        queue.activeID = item.id
        let draining = FolderActivityStatus(model: model, queue: queue)
        XCTAssertTrue(draining.label.contains("finishing up"))
        XCTAssertFalse(draining.label.contains("Remove this transfer"))
        XCTAssertNil(model.folderTransferNotice)
        queue.activeID = nil
        XCTAssertEqual(model.folderTransferNotice, item)
        XCTAssertTrue(item.recoveryLabel?.hasPrefix("Remove this transfer") == true)
        XCTAssertTrue(item.activityLabel.contains("Remove this transfer"))
        item.reservation = 0
        item.recordStop(.cancelled, reason: nil)
        queue.items = [item]
        XCTAssertNil(model.folderTransferNotice)
        XCTAssertFalse(item.activityLabel.contains("Remove this transfer"))
        XCTAssertTrue(item.activityLabel.contains("Choose the folder again"))
    }

    func testDownloadOffersPauseOnlyAfterTheWorkerHasSavedAResumableCheckpoint() async throws {
        let directory = try temporaryFolder(), queue = try FolderTransferManager(directory: directory)
        queue.setForeground(true, sceneID: UUID())
        let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        let job = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .download,
                                 trusted: ServerHostKeys(destination: try HostKeyDetails(publicKey: key)))
        let service = try await holdPreparation(job, on: queue)
        let preparing = try XCTUnwrap(queue.activeItem)
        XCTAssertFalse(preparing.prepared)
        XCTAssertEqual(preparing.action(activeID: queue.activeID), .cancelPreparation)
        await service.proceed()
        try await waitUntil("the prepared download's first listing") { await service.waiting == .listing }
        let running = try XCTUnwrap(queue.activeItem)
        XCTAssertTrue(running.prepared)
        XCTAssertFalse(running.discoveryComplete)
        XCTAssertEqual(running.action(activeID: queue.activeID), .stop)
        queue.pause(job.id)
        XCTAssertEqual(queue.activeID, job.id)
        XCTAssertEqual(try XCTUnwrap(queue.activeItem).action(activeID: queue.activeID), .none)
        await service.proceed()
        try await waitUntil("the paused download to drain") { queue.activeID == nil }
        let restored = try FolderTransferManager(directory: directory)
        let paused = try XCTUnwrap(restored.items.first)
        XCTAssertEqual(paused.id, job.id)
        XCTAssertEqual(paused.action(activeID: nil), .resume)
        try queue.start(paused, source: nil, service: service)
        try await waitUntil("the resumed download to complete") { queue.activeID == nil }
        XCTAssertEqual(try XCTUnwrap(queue.items.first).action(activeID: nil), .save)
        XCTAssertNoThrow(try queue.completedURL(job.id))
    }

    func testControlsWaitForDrainAndExportOnlyCompleteDownloads() {
        func action(_ state: FolderTransfer.State, _ direction: FolderTransfer.Direction = .download,
                    active: Bool = false, prepared: Bool = true, discovered: Bool = true,
                    files: Int = 1, completed: Int = 1, failed: Int = 0) -> FolderTransfer.Action {
            let item = FolderTransfer(profile: server, name: "Notes", remotePath: folder.path, direction: direction, state: state,
                                      files: files, completedFiles: completed, skipped: 1, failed: failed,
                                      discoveryComplete: discovered, prepared: prepared)
            return item.action(activeID: active ? item.id : nil)
        }
        XCTAssertEqual(action(.preparing, .upload, active: true, discovered: false), .cancelPreparation)
        XCTAssertEqual(action(.preparing, active: true, prepared: false, discovered: false), .cancelPreparation)
        XCTAssertEqual(action(.preparing, active: true, discovered: false), .cancelPreparation)
        XCTAssertEqual(action(.running, active: true, discovered: false), .stop)
        XCTAssertEqual(action(.running, .upload, active: true), .stop)
        for state: FolderTransfer.State in [.paused, .cancelled, .failed, .interrupted, .completed] {
            XCTAssertEqual(action(state, active: true), .none, "No new work until the service drains")
        }
        XCTAssertEqual(action(.paused), .resume)
        XCTAssertEqual(action(.interrupted), .retry)
        XCTAssertEqual(action(.cancelled, prepared: true), .retry)
        XCTAssertEqual(action(.failed, .upload, prepared: false), .none)
        XCTAssertEqual(action(.completed, .upload), .none)
        XCTAssertEqual(action(.completed, discovered: false), .none)
        XCTAssertEqual(action(.completed, completed: 0), .none)
        XCTAssertEqual(action(.completed, failed: 1), .none)
        XCTAssertEqual(action(.completed), .save, "Skipped links do not prevent saving the regular files")
        XCTAssertEqual(action(.completed, files: 0, completed: 0), .save)
    }

    func testToolbarCombinesActiveFolderWithFileSuccessExpiryAndConflict() async throws {
        let queue = FolderQueueFixture(), browser = FolderTransferBrowser()
        let model = try window(queue, browser: browser)
        try await connect(model, to: server)
        await model.load()
        grantShortTime(model)
        let transfers = try XCTUnwrap(model.transfers)
        let id = UUID()
        queue.activate(id, on: server)
        let (expiry, expire) = AsyncStream<Void>.makeStream()
        defer { expire.finish() }
        model.transferNoticePause = { for await _ in expiry {} }
        await model.enqueueUploads(try [file("sent.txt")], to: server, directory: "/srv")
        try await waitUntil("the completed file's toolbar notice") {
            transfers.activeID == nil && model.transferNotice != nil
        }
        let success = FolderActivityStatus(model: model, queue: queue)
        XCTAssertEqual(success.item?.id, id)
        XCTAssertEqual(success.badge, .success)
        XCTAssertTrue(success.label.contains("Uploaded sent.txt"))
        XCTAssertTrue(success.label.contains("Folder download, Notes"))
        success.open(in: model)
        XCTAssertEqual(model.sheet?.id, "transfers")
        model.sheet = nil
        expire.finish()
        try await waitUntil("the simulated four-second notice to expire") { model.transferNotice == nil }
        let after = FolderActivityStatus(model: model, queue: queue)
        XCTAssertNil(after.badge)
        XCTAssertFalse(after.label.contains("sent.txt"))
        XCTAssertTrue(after.label.contains("Folder download, Notes"))
        after.open(in: model)
        XCTAssertEqual(model.sheet?.id, "folderTransfers")
        model.sheet = nil
        await browser.conflict("taken.txt")
        await model.enqueueUploads(try [file("taken.txt")], to: server, directory: "/srv")
        try await waitUntil("the last upload to need a conflict decision") {
            transfers.activeID == nil && model.unseenTransferProblems == 1
        }
        XCTAssertTrue(transfers.items.contains { $0.nameTaken && $0.filename == "taken.txt" })
        let conflict = FolderActivityStatus(model: model, queue: queue)
        XCTAssertEqual(conflict.item?.id, id)
        XCTAssertEqual(conflict.badge, .attention)
        XCTAssertTrue(conflict.label.contains("one needs attention"))
        XCTAssertTrue(conflict.label.contains("Folder download, Notes"))
        conflict.open(in: model)
        XCTAssertEqual(model.sheet?.id, "transfers")
        model.transferProblemsSeen()
        XCTAssertNil(FolderActivityStatus(model: model, queue: queue).badge)
        XCTAssertEqual(queue.activeID, id)
    }

    func testClearingEachFileListLeavesFolderHistoryExportAndRunningUploadIntact() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        try await connect(model, to: server)
        await model.load()
        grantShortTime(model)
        let downloads = try XCTUnwrap(model.downloads), transfers = try XCTUnwrap(model.transfers)
        let saved = FolderTransfer(profile: server, name: "Notes", remotePath: folder.path, direction: .download,
                                   state: .completed, files: 1, completedFiles: 1, discoveryComplete: true, prepared: true)
        let active = FolderTransfer(profile: server, name: "New", remotePath: "/srv/New", direction: .upload,
                                    state: .running, files: 1, discoveryComplete: true, prepared: true)
        queue.items = [saved, active]
        queue.activeID = active.id
        let exported = temporaryURL().appendingPathComponent("Notes", isDirectory: true)
        queue.export = exported
        model.enqueueDownload(profile: server, entry: download("one"))
        await model.enqueueUploads(try [file("sent")], to: server, directory: "/srv")
        try await waitUntil("both individual lists to contain completed files") {
            downloads.activeID == nil && downloads.items.first?.state == .completed
                && transfers.activeID == nil && transfers.items.first?.state == .completed
        }
        let delete = DownloadsView(model: model).deleteAllAction
        XCTAssertTrue(delete.isAvailable)
        XCTAssertTrue(delete.title.contains("individual downloads"))
        XCTAssertTrue(delete.message.contains("this list only"))
        XCTAssertTrue(delete.message.contains("Folder downloads stay in Folders"))
        try await delete.remove()
        XCTAssertTrue(downloads.items.isEmpty)
        XCTAssertEqual(transfers.items.count, 1)
        XCTAssertEqual(queue.items, [saved, active])
        let clear = TransfersView(model: model).deleteAllAction
        XCTAssertTrue(clear.isAvailable)
        XCTAssertTrue(clear.title.contains("uploads and copies in this list"))
        XCTAssertTrue(clear.message.contains("managed separately in Folders"))
        try await clear.remove()
        XCTAssertTrue(transfers.items.isEmpty)
        XCTAssertEqual(queue.items, [saved, active])
        XCTAssertEqual(queue.activeID, active.id)
        XCTAssertTrue(queue.interrupted.isEmpty)
        XCTAssertTrue(queue.removed.isEmpty)
        XCTAssertEqual(try model.prepareFolderExport(saved.id), exported)
    }

    func testStagedUploadAloneNeedsAReversibleConnectionDeletionQuestion() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let reviewing = try window(queue, directory: directory), asking = try window(queue, directory: directory)
        let (item, review) = try await pendingReview(queue, in: reviewing)
        asking.metadata = reviewing.metadata
        await reviewing.reviewFolderUpload(item)
        let question = asking.connectionRemoval(for: server)
        XCTAssertTrue(question.requiresConfirmation)
        XCTAssertFalse(question.hasDownloads)
        XCTAssertTrue(question.message.contains("staged folder uploads"))
        XCTAssertTrue(question.message.contains("can’t recover"))
        XCTAssertTrue(question.message.contains("partial files and hidden recovery markers stay on the server"))
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await asking.removeConnection(question)
        }
        await cancelled.value
        XCTAssertEqual(reviewing.folderUploadReview?.confirmation?.id, review.id)
        XCTAssertEqual(queue.outstandingReview?.id, review.id)
        XCTAssertEqual(queue.items, [item])
        XCTAssertTrue(queue.removed.isEmpty)
        XCTAssertEqual(asking.profile(server.id), server)

        await reviewing.removeConnection(question)
        XCTAssertNotNil(reviewing.errorMessage, "Another window cannot consume this question")
        XCTAssertEqual(queue.outstandingReview?.id, review.id)
        let fresh = asking.connectionRemoval(for: server)
        XCTAssertNotEqual(fresh.id, question.id)
        await asking.removeConnection(fresh)
        XCTAssertNil(asking.profile(server.id))
        XCTAssertNil(reviewing.folderUploadReview)
        XCTAssertNil(queue.outstandingReview)
        XCTAssertEqual(queue.removed, [item.id])
        XCTAssertTrue(queue.requests.isEmpty)
    }

    func testStaleDeleteCannotRemoveAnotherWindowsEditedConnectionOrNewFolderCopy() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let asking = try window(queue, directory: directory), editing = try window(queue, directory: directory)
        try await connect(asking, to: server)
        editing.metadata = asking.metadata
        let original = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .download,
                                      state: .completed, discoveryComplete: true)
        queue.items = [original]
        let question = asking.connectionRemoval(for: server)
        var edited = server
        edited.username = "different"
        edited.name = "Renamed"
        let saved = await editing.saveConnection(edited)
        XCTAssertTrue(saved)
        let replacement = FolderTransfer(profile: edited, name: folder.name, remotePath: folder.path, direction: .download,
                                         state: .completed, discoveryComplete: true)
        queue.items.append(replacement)
        // This window hasn't subscribed yet. Both the original question and
        // a decision based on its stale local profile must be refused.
        XCTAssertEqual(asking.profile(server.id), server)
        await asking.removeConnection(question, removingDownloads: true)
        XCTAssertNotNil(asking.errorMessage)
        asking.errorMessage = nil
        await asking.removeConnection(server, removingDownloads: true)
        XCTAssertNotNil(asking.errorMessage)
        await asking.load()
        XCTAssertEqual(asking.profile(server.id), edited)
        await asking.removeConnection(server, removingDownloads: true)
        let library = await asking.metadataStore.snapshot()
        XCTAssertEqual(library.connections, [edited])
        XCTAssertEqual(queue.items, [original, replacement])
        XCTAssertTrue(queue.removed.isEmpty)
    }

    func testDeletingARenamedConnectionIncludesEarlierCopiesAndHonoursBothChoicesAfterReopening() async throws {
        for removeDownloads in [false, true] {
            let directory = try temporaryFolder(), browser = FolderTransferBrowser()
            let setup = try AppModel(directory: directory, fileService: browser)
            let trusted = try await connect(setup, to: server)
            let root = directory.appendingPathComponent("DirectoryTransfers-v1", isDirectory: true)
            try FileManager.default.createTransferDirectory(at: root)
            var copy = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .download,
                                      state: .completed, files: 1, completedFiles: 1, bytes: 1, totalBytes: 1,
                                      discoveryComplete: true, prepared: true, trusted: trusted)
            var stage = FolderTransfer(profile: server, name: "Stage", remotePath: "/srv/Stage", direction: .upload,
                                       state: .interrupted, files: 1, totalBytes: 1, discoveryComplete: true,
                                       prepared: true, trusted: trusted)
            copy.reservation = 1
            stage.reservation = 1
            for item in [copy, stage] {
                let local = FolderLocal(root: root, job: item)
                try local.create()
                try FileManager.default.createDirectory(at: local.payload, withIntermediateDirectories: false)
                try Data([7]).write(to: local.payload.appendingPathComponent("member"))
            }
            try JSONEncoder().encode(SavedQueue(revision: 1, items: [copy, stage]))
                .write(to: root.appendingPathComponent("folders.json"), options: [.atomic, .protected])
            let queue = try FolderTransferManager(directory: root)
            let session = FolderTransferSession(queue: queue) { _, _, _ in XCTFail("A rename must not authorise retry") }
            let model = try AppModel(directory: directory, fileService: browser, folderSession: session)
            await model.load()
            grantShortTime(model)
            let downloads = try XCTUnwrap(model.downloads), transfers = try XCTUnwrap(model.transfers)
            model.enqueueDownload(profile: server, entry: download("old"))
            await model.enqueueUploads(try [file("old-put")], to: server, directory: "/srv")
            try await waitUntil("the original file transfers to finish") {
                downloads.activeID == nil && downloads.items.first?.state == .completed &&
                    transfers.activeID == nil && transfers.items.first?.state == .completed
            }
            let oldFile = try XCTUnwrap(downloads.items.first)
            let stale = model.connectionRemoval(for: server)
            var renamed = server
            renamed.name = "Renamed"
            let saved = await model.saveConnection(renamed)
            XCTAssertTrue(saved)
            await model.removeConnection(stale, removingDownloads: true)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertEqual(model.profile(server.id), renamed)
            XCTAssertEqual(queue.items, [copy, stage])
            model.errorMessage = nil
            model.markConnected(renamed.id)
            await model.startFolderTransfer(.retry(stage.id), to: model.folderTransferTarget(renamed))
            XCTAssertTrue(model.errorMessage?.contains("can’t be retried") == true)
            model.errorMessage = nil

            let earlier = model.connectionRemoval(for: renamed)
            XCTAssertTrue(earlier.requiresConfirmation && earlier.hasDownloads && earlier.hasFolderUploads)
            XCTAssertTrue(earlier.message.contains("1 folder and 1 individual file"))
            XCTAssertEqual(model.downloads(from: renamed).map(\.id), [oldFile.id])
            XCTAssertEqual(model.folders(from: renamed), [copy, stage])
            if removeDownloads {
                model.enqueueDownload(profile: renamed, entry: download("new"))
                try await waitUntil("the new download to finish") {
                    downloads.activeID == nil && downloads.items.count == 2 && downloads.items.allSatisfy { $0.state == .completed }
                }
            }
            let question = model.connectionRemoval(for: renamed)
            XCTAssertTrue(question.message.contains(removeDownloads ? "1 folder and 2 individual files" : "1 folder and 1 individual file"))
            XCTAssertTrue(question.message.contains("staged folder uploads"))
            await model.removeConnection(question, removingDownloads: removeDownloads)
            XCTAssertNil(model.errorMessage)
            XCTAssertNil(model.profile(renamed.id))
            try await waitUntil("the selected private directories to retire") { !queue.items.contains { $0.isRetiring } }
            let reopened = try FolderTransferManager(directory: root)
            XCTAssertEqual(reopened.items, removeDownloads ? [] : [copy])
            XCTAssertFalse(FileManager.default.fileExists(atPath: FolderLocal(root: root, job: stage).directory.path))
            let files = try DownloadManager(directory: model.downloadDirectory)
            XCTAssertEqual(files.items.map(\.id), removeDownloads ? [] : [oldFile.id])
            XCTAssertTrue(try TransferManager(directory: model.transferDirectory).items.isEmpty)
            if removeDownloads {
                XCTAssertFalse(FileManager.default.fileExists(atPath: FolderLocal(root: root, job: copy).directory.path))
                XCTAssertThrowsError(try files.completedURL(oldFile.id))
            } else {
                XCTAssertEqual(files.items.first?.profile, server)
                XCTAssertEqual(try Data(contentsOf: files.completedURL(oldFile.id)), Data([1]))
                XCTAssertEqual(try Data(contentsOf: reopened.completedURL(copy.id).appendingPathComponent("member")), Data([7]))
            }
        }
    }

    func testRemovalIgnoresOnlyTheDisplayNameEvenWhenRouteStringsCompareEqual() throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        var previous = server
        previous.host = "caf\u{E9}.invalid"
        previous.username = "Jos\u{E9}"
        previous.startingDirectory = "/Caf\u{E9}"
        previous.jumpHost = JumpHost(host: "entr\u{E9}e.invalid", username: "Ren\u{E9}", identityID: UUID())
        let item = FolderTransfer(profile: previous, name: folder.name, remotePath: folder.path, direction: .upload,
                                  state: .interrupted, prepared: true)
        queue.items = [item]
        var renamed = previous
        renamed.name = "New label"
        XCTAssertTrue(model.connectionRemoval(for: renamed).hasFolderUploads)
        XCTAssertFalse(FolderTransferTarget.matches(previous, renamed))
        func excludes(_ edit: (inout ConnectionProfile) -> Void, line: UInt = #line) {
            var changed = renamed
            edit(&changed)
            XCTAssertFalse(model.connectionRemoval(for: changed).requiresConfirmation, line: line)
        }
        excludes { $0.id = UUID() }
        excludes { $0.host = "cafe\u{301}.invalid" }
        excludes { $0.username = "Jose\u{301}" }
        excludes { $0.startingDirectory = "/Cafe\u{301}" }
        excludes { $0.port += 1 }
        excludes { $0.identityID = UUID() }
        excludes { $0.jumpHost?.host = "entre\u{301}e.invalid" }
        excludes { $0.jumpHost?.username = "Rene\u{301}" }
        excludes { $0.jumpHost?.port += 1 }
        excludes { $0.jumpHost?.identityID = UUID() }
        excludes { $0.requiresPostQuantumKeyExchange.toggle() }
        excludes { $0.usesTailscale.toggle() }
        XCTAssertEqual(queue.items, [item])
    }

    func testFreshDeleteKeepsSameIDTransfersForAByteDistinctAccount() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        var previous = server
        previous.username = "Jos\u{E9}"
        var current = previous
        current.username = "Jose\u{301}"
        XCTAssertEqual(previous, current, "Swift equality alone cannot authorise deletion")
        try await connect(model, to: previous)
        await model.load()
        grantShortTime(model)
        model.enqueueDownload(profile: previous, entry: download("old"))
        await model.enqueueUploads(try [file("old-put")], to: previous, directory: "/srv")
        try await waitUntil {
            model.downloads?.items.first?.state == .completed && model.transfers?.items.first?.state == .completed
        }
        let saved = await model.saveConnection(current)
        XCTAssertTrue(saved)
        let oldDownload = FolderTransfer(profile: previous, name: folder.name, remotePath: folder.path, direction: .download,
                                         state: .completed, discoveryComplete: true)
        let oldUpload = FolderTransfer(profile: previous, name: folder.name, remotePath: folder.path, direction: .upload,
                                       state: .interrupted, prepared: true)
        let currentDownload = FolderTransfer(profile: current, name: folder.name, remotePath: folder.path, direction: .download,
                                             state: .completed, discoveryComplete: true)
        let currentUpload = FolderTransfer(profile: current, name: folder.name, remotePath: folder.path, direction: .upload,
                                           state: .interrupted, prepared: true)
        queue.items = [oldDownload, oldUpload]
        XCTAssertFalse(model.connectionRemoval(for: current).requiresConfirmation)
        queue.items += [currentDownload, currentUpload]
        let question = model.connectionRemoval(for: current)
        XCTAssertTrue(question.hasDownloads && question.hasFolderUploads)
        XCTAssertTrue(question.message.contains("1 folder"))
        XCTAssertTrue(question.message.contains("staged folder uploads"))
        await model.removeConnection(question, removingDownloads: true)
        XCTAssertNil(model.profile(current.id))
        XCTAssertEqual(queue.items, [oldDownload, oldUpload])
        XCTAssertEqual(Set(queue.removed), [currentDownload.id, currentUpload.id])
        XCTAssertEqual(model.downloads?.items.map(\.filename), ["old"])
        XCTAssertEqual(model.transfers?.items.map(\.filename), ["old-put"])
    }

    func testDeleteRechecksFolderIdentityPathAndRecoveryEvidenceBeforeStopping() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        try await connect(model, to: server)
        let empty = model.connectionRemoval(for: server)
        XCTAssertFalse(empty.requiresConfirmation)
        func upload(_ name: String, id: UUID = UUID()) -> FolderTransfer {
            FolderTransfer(id: id, profile: server, name: name, remotePath: "/srv/" + name, direction: .upload,
                           state: .interrupted, files: 1, discoveryComplete: true, prepared: true)
        }
        let item = upload("Caf\u{E9}")
        queue.items = [item]
        await model.removeConnection(empty)
        XCTAssertNotNil(model.errorMessage, "A new upload now needs confirmation")
        let question = model.connectionRemoval(for: server)
        var changed = item
        changed.unacknowledged = 1
        let renamed = upload("Cafe\u{301}", id: item.id)
        XCTAssertEqual(renamed, item)
        for replacement in [upload(item.name), changed, renamed] {
            model.errorMessage = nil
            queue.items = [replacement]
            await model.removeConnection(question)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertEqual(model.profile(server.id), server)
            XCTAssertEqual(queue.items, [replacement])
            XCTAssertTrue(queue.removed.isEmpty)
            XCTAssertTrue(queue.interrupted.isEmpty)
        }
    }

    func testDeleteRechecksSavedAccountAndFolderEvidenceAfterTheDrain() async throws {
        enum Change: CaseIterable { case none, account, label, key, folder, cancellation }
        for change in Change.allCases {
            let queue = FolderQueueFixture(), model = try window(queue), id = UUID()
            var profile = server
            profile.username = "Jos\u{E9}"
            if change == .label { profile.name = "Caf\u{E9}" }
            try await connect(model, to: profile)
            queue.activate(id, on: profile)
            // Join an existing interruption. The stop itself must not invalidate
            // this question or it would mask a missing account, label or key check.
            queue.items[0].recordStop(.interrupted, reason: AppModel.changedConnectionTransferMessage)
            let stopped = queue.items
            queue.holdStop = true
            defer { queue.finishStop() }
            let question = model.connectionRemoval(for: profile)
            let operation = Task.immediate { await model.removeConnection(question, removingDownloads: true) }
            try await waitUntil("delete to request a stop") { queue.interrupted == [id] }
            switch change {
            case .none: break
            case .account:
                // The store changes before this window receives a notification.
                try await model.metadataStore.update { $0.connections[0].username = "Jose\u{301}" }
            case .label:
                try await model.metadataStore.update { $0.connections[0].name = "Cafe\u{301}" }
            case .key:
                try await model.metadataStore.update { library in
                    library.identities[0] = IdentityMetadata(id: library.identities[0].id, name: "Replacement", publicKey: "other",
                                                             fingerprint: "other", requiresPassphrase: false, keychainReference: "other")
                }
            case .folder:
                queue.items[0].state = .completed
                queue.items[0].discoveryComplete = true
            case .cancellation: operation.cancel()
            }
            queue.finishStop()
            await operation.value
            let library = await model.metadataStore.snapshot()
            if change == .none {
                XCTAssertNil(model.errorMessage)
                XCTAssertTrue(library.connections.isEmpty)
                XCTAssertTrue(queue.items.isEmpty)
                XCTAssertEqual(queue.removed, [id])
                continue
            }
            if change != .folder { XCTAssertEqual(queue.items, stopped) }
            let kept = try XCTUnwrap(library.connections.first)
            XCTAssertEqual(Data(kept.username.utf8), Data((change == .account ? "Jose\u{301}" : profile.username).utf8))
            XCTAssertEqual(Data(kept.name.utf8), Data((change == .label ? "Cafe\u{301}" : profile.name).utf8))
            XCTAssertEqual(queue.items.map(\.id), [id])
            XCTAssertTrue(queue.removed.isEmpty)
            if change != .cancellation { XCTAssertNotNil(model.errorMessage) }
            XCTAssertTrue(model.canStartFolderTransfer(on: profile), "The admission hold must be released")
        }
    }

    func testConnectionDeletionDrainsTheRevokedInspectionAndRechecksItsDecision() async throws {
        enum Change: CaseIterable { case none, edit, evidence, cancel }
        for change in Change.allCases {
            let queue = FolderQueueFixture(), directory = temporaryURL()
            let owner = try window(queue, directory: directory), deleting = try window(queue, directory: directory)
            let (item, review) = try await pendingReview(queue, in: owner)
            deleting.metadata = owner.metadata
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            queue.reviewGate = gate.stream
            let reading = Task.immediate { await owner.reviewFolderUpload(item) }
            try await waitUntil("held local inspection") { queue.inspecting == item.id }
            let question = deleting.connectionRemoval(for: server)
            let operation = Task.immediate { await deleting.removeConnection(question) }
            try await waitUntil("connection removal to join the inspection") { queue.drainingInspection }
            XCTAssertNil(owner.folderUploadReview)
            XCTAssertNil(queue.outstandingReview)
            XCTAssertThrowsError(try queue.remove(item.id), "Revoking consent hasn't closed the local reader")
            XCTAssertFalse(owner.canStartFolderTransfer(on: server))
            XCTAssertTrue(queue.removed.isEmpty)
            let before = await deleting.metadataStore.snapshot()
            XCTAssertEqual(before.connections, [server])
            var expected = server
            switch change {
            case .none: break
            case .edit:
                expected.username = "edited"
                let saved = await owner.saveConnection(expected)
                XCTAssertTrue(saved)
            case .evidence: queue.items[0].unacknowledged = 1
            case .cancel: operation.cancel()
            }
            gate.continuation.finish()
            await reading.value
            await operation.value
            await owner.confirmFolderUpload(review.id, acceptingMatches: true)
            XCTAssertNil(owner.folderUploadReview)
            XCTAssertNil(queue.outstandingReview)
            XCTAssertTrue(queue.requests.isEmpty)
            XCTAssertNil(queue.inspecting)
            let after = await deleting.metadataStore.snapshot()
            if change == .none {
                XCTAssertEqual(queue.removed, [item.id])
                XCTAssertTrue(queue.items.isEmpty)
                XCTAssertTrue(after.connections.isEmpty)
                XCTAssertNil(deleting.errorMessage)
            } else {
                XCTAssertTrue(queue.removed.isEmpty)
                XCTAssertEqual(queue.items.map(\.id), [item.id])
                XCTAssertEqual(after.connections, [expected])
                XCTAssertTrue(owner.canStartFolderTransfer(on: expected))
            }
        }
    }

    func testDeletingAnotherConnectionLeavesAHeldUploadReviewAlone() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let owner = try window(queue, directory: directory), deleting = try window(queue, directory: directory)
        let (item, review) = try await pendingReview(queue, in: owner)
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: UUID())
        owner.metadata.connections.append(other)
        try await owner.metadataStore.save(owner.metadata)
        deleting.metadata = owner.metadata
        let stage = FolderTransfer(profile: other, name: folder.name, remotePath: folder.path, direction: .upload,
                                   state: .paused, prepared: true)
        queue.items.append(stage)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        queue.reviewGate = gate.stream
        let reading = Task.immediate { await owner.reviewFolderUpload(item) }
        try await waitUntil { queue.inspecting == item.id }
        let operation = Task.immediate { await deleting.removeConnection(other) }
        try await waitUntil("unrelated stage to retire before releasing the reader") { queue.removed == [stage.id] }
        await operation.value
        XCTAssertNil(deleting.profile(other.id))
        XCTAssertEqual(queue.inspecting, item.id)
        XCTAssertTrue(queue.discardedReviews.isEmpty)
        gate.continuation.finish()
        await reading.value
        XCTAssertEqual(owner.folderUploadReview?.confirmation?.id, review.id)
        XCTAssertEqual(queue.outstandingReview?.id, review.id)
    }

    func testFailedFolderRetirementKeepsTheConnectionAndBothFileListsForRetry() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        let (upload, _) = try await pendingReview(queue, in: model)
        await model.load()
        grantShortTime(model)
        let copy = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .download,
                                  state: .completed, discoveryComplete: true)
        queue.items.append(copy)
        model.enqueueDownload(profile: server, entry: download("keep"))
        await model.enqueueUploads(try [file("keep-put")], to: server, directory: "/srv")
        try await waitUntil {
            model.downloads?.activeID == nil && model.transfers?.activeID == nil
                && model.downloads?.items.first?.state == .completed && model.transfers?.items.first?.state == .completed
        }
        queue.refuseRemoval = true
        await model.removeConnection(server, removingDownloads: true)
        XCTAssertTrue(model.errorMessage?.contains("connection was kept") == true)
        let saved = await model.metadataStore.snapshot()
        XCTAssertEqual(saved.connections, [server])
        XCTAssertEqual(model.profile(server.id), server)
        XCTAssertEqual(queue.items, [upload, copy])
        XCTAssertTrue(queue.removed.isEmpty)
        XCTAssertEqual(model.downloads?.items.map(\.filename), ["keep"])
        XCTAssertEqual(model.transfers?.items.map(\.filename), ["keep-put"])
        XCTAssertTrue(model.canStartFolderTransfer(on: server))
        queue.refuseRemoval = false
        model.errorMessage = nil
        await model.removeConnection(server, removingDownloads: true)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.profile(server.id))
        XCTAssertEqual(queue.removed, [upload.id, copy.id])
        XCTAssertTrue(model.downloads?.items.isEmpty == true)
        XCTAssertTrue(model.transfers?.items.isEmpty == true)
    }

    func testRemovalWaitsForTheWorkerAndAnyOtherWindowsFilesPicker() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL(), id = UUID()
        let saving = try window(queue, directory: directory), removing = try window(queue, directory: directory)
        try await connect(removing, to: server)
        queue.items = [FolderTransfer(id: id, profile: server, name: folder.name, remotePath: folder.path,
                                      direction: .download, state: .completed, discoveryComplete: true)]
        let url = temporaryURL()
        queue.export = url
        queue.activeID = id
        XCTAssertNil(try saving.prepareFolderExport(id))
        removing.removeFolderTransfer(id)
        XCTAssertTrue(queue.removed.isEmpty)
        XCTAssertNotNil(removing.errorMessage)
        queue.activeID = nil
        XCTAssertEqual(try saving.prepareFolderExport(id), url)
        XCTAssertEqual(saving.exportingFolder, id)
        removing.removeFolderTransfer(id)
        XCTAssertTrue(removing.errorMessage?.contains("Files") == true)
        await removing.removeConnection(server, removingDownloads: true)
        XCTAssertEqual(removing.profile(server.id), server, "A delete-all request cannot split the connection and its downloads")
        XCTAssertTrue(queue.removed.isEmpty)
        saving.exportingFolder = nil
        await removing.removeConnection(server, removingDownloads: true)
        XCTAssertNil(removing.profile(server.id))
        XCTAssertEqual(queue.removed, [id])
    }

    func testKeepingDownloadsOnConnectionRemovalDropsStagingButAllowsOfflineExport() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        try await connect(model, to: server)
        let download = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .download,
                                      state: .completed, files: 2, completedFiles: 2, discoveryComplete: true)
        let upload = FolderTransfer(profile: server, name: "Scan", remotePath: "/srv/Scan", direction: .upload,
                                    state: .paused, prepared: true)
        queue.items = [download, upload]
        let url = temporaryURL()
        queue.export = url
        XCTAssertNil(try model.prepareFolderExport(upload.id))
        XCTAssertEqual(model.folderDownloads(from: server), [download])
        await model.removeConnection(server)
        XCTAssertNil(model.profile(server.id))
        XCTAssertEqual(queue.removed, [upload.id])
        XCTAssertEqual(try model.prepareFolderExport(download.id), url)
        model.exportingFolder = nil
        model.removeFolderTransfer(download.id)
        XCTAssertTrue(queue.items.isEmpty)
    }

    func testReleasingAFinishedUploadDoesNotInvalidateAnOpenQuestion() async throws {
        for releasedFirst in [true, false] {
            let directory = try temporaryFolder(), root = try temporaryFolder()
            let setup = try AppModel(directory: directory, fileService: FolderTransferBrowser())
            let trusted = try await connect(setup, to: server)
            var upload = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .upload,
                                        state: .completed, files: 1, completedFiles: 1, bytes: 1, totalBytes: 1,
                                        discoveryComplete: true, prepared: true, trusted: trusted)
            upload.reservation = 1
            upload.sealing = true
            let local = FolderLocal(root: root, job: upload)
            try local.create()
            try JSONEncoder().encode(SavedQueue(revision: 1, items: [upload]))
                .write(to: root.appendingPathComponent("folders.json"), options: [.atomic, .protected])
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            let queue = try FolderTransferManager(directory: root, willDelete: { _ in for await _ in gate.stream {} })
            let model = try managedWindow(queue, directory: directory)
            await model.load()
            let question = model.connectionRemoval(for: server), asked = try XCTUnwrap(queue.items.first)
            XCTAssertTrue(question.requiresConfirmation && question.hasFolderUploads)
            XCTAssertTrue(question.message.contains("staged folder uploads"))
            if releasedFirst {
                gate.continuation.finish()
                try await waitUntil("the release to be recorded") { queue.items.first?.holdsLocalCopy == false }
                XCTAssertNotEqual(queue.items.first, asked)
                XCTAssertEqual(queue.items.first.map(asked.matchesRecord), true)
                // Nothing on this device is left to lose, so the same connection needs no warning now.
                let fresh = model.connectionRemoval(for: server)
                XCTAssertFalse(fresh.hasFolderUploads || fresh.requiresConfirmation)
                XCTAssertFalse(fresh.message.contains("staged"))
                XCTAssertTrue(fresh.message.contains("folder upload history"), "Its row still goes")
            }
            await model.removeConnection(question)
            XCTAssertNil(model.errorMessage)
            XCTAssertNil(model.profile(server.id))
            gate.continuation.finish()
            try await waitUntil("the finished upload to leave with its connection") { queue.items.isEmpty }
            XCTAssertFalse(FileManager.default.fileExists(atPath: local.directory.path))
        }
    }

    func testUnlockingFinishesAReleaseRefusedWhileTheDeviceWasLocked() async throws {
        let directory = try temporaryFolder(), root = try temporaryFolder(), refuse = LockedTestFlag()
        let trusted = try await connect(try AppModel(directory: directory, fileService: FolderTransferBrowser()), to: server)
        var upload = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .upload,
                                    state: .completed, discoveryComplete: true, prepared: true, trusted: trusted)
        upload.sealing = true
        try FolderLocal(root: root, job: upload).create()
        try JSONEncoder().encode(SavedQueue(revision: 1, items: [upload]))
            .write(to: root.appendingPathComponent("folders.json"), options: [.atomic, .protected])
        let queue = try FolderTransferManager(directory: root, willDelete: { _ in
            if refuse.setOnce() { throw CocoaError(.fileWriteNoPermission) }
        })
        try await waitUntil("the refused release") { queue.items.first?.message == FolderTransfer.releaseFailure }
        let session = FolderTransferSession(queue: queue) { _, _, _ in XCTFail("Unexpected folder submission") }
        // Without a foreground window, only the unlock can start it again.
        let model = try AppModel(directory: directory, fileService: FolderTransferBrowser(), initiallyForeground: false, folderSession: session)
        await model.load()
        XCTAssertEqual(queue.items.first?.holdsLocalCopy, true)
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        try await waitUntil("the release to be recorded") { queue.items.first?.holdsLocalCopy == false }
        XCTAssertNil(queue.items.first?.message)
        withExtendedLifetime(model) {}
    }

    func testARealChangeToAFinishedUploadStillInvalidatesAnOpenQuestion() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        try await connect(model, to: server)
        var upload = FolderTransfer(profile: server, name: "Scan", remotePath: "/srv/Scan", direction: .upload, state: .completed,
                                    discoveryComplete: true, prepared: true)
        upload.sealing = true
        queue.items = [upload]
        let question = model.connectionRemoval(for: server)
        var changed = upload
        changed.releasedCopy = true
        changed.skipped = 1
        queue.items = [changed]
        await model.removeConnection(question)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(queue.items, [changed])
        XCTAssertEqual(model.profile(server.id), server)
    }

    func testFailedLocalRemovalNotifiesSharingWindowsAfterConnectionDeletionAndAnotherRemove() async throws {
        let directory = try temporaryFolder(), root = try temporaryFolder()
        let setup = try AppModel(directory: directory, fileService: FolderTransferBrowser())
        let trusted = try await connect(setup, to: server)
        let kept = FolderTransfer(profile: server, name: "Keep", remotePath: "/srv/Keep", direction: .download,
                                  state: .interrupted, prepared: true, trusted: trusted)
        var upload = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .upload,
                                    state: .completed, files: 1, completedFiles: 1, bytes: 1, totalBytes: 1,
                                    discoveryComplete: true, prepared: true, trusted: trusted)
        upload.reservation = 1
        try JSONEncoder().encode(SavedQueue(revision: 1, items: [kept, upload]))
            .write(to: root.appendingPathComponent("folders.json"), options: [.atomic, .protected])
        // The primary save can succeed, but detached cleanup must refuse a regular file at this UUID.
        let unexpected = root.appendingPathComponent(upload.id.uuidString)
        try Data([9]).write(to: unexpected)
        let queue = try FolderTransferManager(directory: root)
        let model = try managedWindow(queue, directory: directory), sibling = try managedWindow(queue, directory: directory)
        await model.load()
        await sibling.load()
        let separate = FolderQueueFixture()
        separate.items = [upload]
        let otherQueue = try window(separate, directory: directory)
        let otherLibrary = try managedWindow(queue, directory: temporaryURL())
        for scene in [model, sibling, otherQueue, otherLibrary] {
            scene.sheet = .folderTransfers
            scene.reviewFolderTransfers()
            scene.sheet = nil
            XCTAssertFalse(TransferStatusButton.isShown(scene, whenListed: false))
        }

        let write = queue.writeList
        queue.writeList = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        model.removeFolderTransfer(upload.id)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNotNil(queue.persistenceError)
        model.errorMessage = nil
        for scene in [model, sibling] { XCTAssertNil(scene.folderTransferNotice) }
        await model.removeConnection(model.connectionRemoval(for: server))
        XCTAssertTrue(model.errorMessage?.contains("connection was kept") == true)
        XCTAssertEqual(model.profile(server.id), server)
        XCTAssertEqual(queue.items, [kept, upload])
        for scene in [model, sibling] { XCTAssertNil(scene.folderTransferNotice) }
        queue.writeList = write
        model.errorMessage = nil

        @MainActor func checkFailure() async throws {
            try await waitUntil("the local removal to fail") { queue.items.last?.state == .failed }
            let failed = try XCTUnwrap(queue.items.last)
            XCTAssertEqual(failed.id, upload.id)
            XCTAssertTrue(failed.isRetiring)
            XCTAssertEqual(failed.reservation, 1)
            XCTAssertEqual(queue.items, [kept, failed])
            XCTAssertEqual(try Data(contentsOf: unexpected), Data([9]))
            XCTAssertNil(otherQueue.folderTransferNotice)
            XCTAssertNil(otherLibrary.folderTransferNotice)
            for scene in [model, sibling] {
                XCTAssertTrue(TransferStatusButton.isShown(scene, whenListed: false))
                let notice = try XCTUnwrap(scene.folderTransferNotice)
                XCTAssertEqual(notice, failed, "The kept download was already reviewed")
                XCTAssertTrue(notice.needsAttention)
                XCTAssertTrue(notice.activityLabel.contains("Folder upload, Notes, Local removal didn’t finish"))
                XCTAssertTrue(notice.activityLabel.contains("Remove this transfer again to finish deleting its local files."))
                scene.reviewFolderTransfers()
                XCTAssertFalse(TransferStatusButton.isShown(scene, whenListed: false))
            }
        }

        let question = model.connectionRemoval(for: server)
        XCTAssertTrue(question.hasDownloads && question.hasFolderUploads)
        await model.removeConnection(question)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.profile(server.id))
        try await checkFailure()

        model.sheet = .folderTransfers
        model.removeFolderTransfer(upload.id)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(try XCTUnwrap(queue.items.last).removingLocalFiles)
        // The sheet can review the list and disappear before finishRemoval gets the main actor.
        model.reviewFolderTransfers()
        model.sheet = nil
        for scene in [model, sibling] { XCTAssertNil(scene.folderTransferNotice) }
        try await checkFailure()
        XCTAssertEqual(try FolderTransferManager(directory: root).items, queue.items)
    }

    func testUnconfirmedUploadAwaitsLocalRemovalResultBeforeReview() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        let (initial, _) = try await pendingReview(queue, in: model)
        var removing = initial
        removing.retiring = true
        removing.prepared = false
        removing.state = .cancelled
        queue.items = [removing]
        XCTAssertGreaterThan(removing.awaitingConfirmation, 0)
        XCTAssertNil(model.folderTransferNotice, "Removal is still in progress")
        model.reviewFolderTransfers()
        queue.items[0].state = .failed
        XCTAssertEqual(model.folderTransferNotice, queue.items[0])
        model.reviewFolderTransfers()
        XCTAssertNil(model.folderTransferNotice)
    }

    func testRetryRequiresDrainedPreparedWorkAndPublishesTheNewResultAcrossWindows() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let model = try window(queue, directory: directory), other = try window(queue, directory: directory)
        let trusted = try await connect(model, to: server)
        let target = model.folderTransferTarget(server)
        let paused = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path,
                                    direction: .download, state: .paused, prepared: true, trusted: trusted)
        let incomplete = FolderTransfer(profile: server, name: "Scan", remotePath: "/srv/Scan",
                                        direction: .upload, state: .failed, message: "Choose the folder again.")
        queue.items = [paused, incomplete]
        XCTAssertEqual(model.folderTransferNotice, incomplete, "A failure has priority over a paused job")
        for scene in [model, other] {
            XCTAssertTrue(TransferStatusButton.isShown(scene, whenListed: false))
            scene.reviewFolderTransfers()
            XCTAssertFalse(TransferStatusButton.isShown(scene, whenListed: false))
            XCTAssertTrue(TransferStatusButton.isShown(scene, whenListed: true))
        }
        await model.startFolderTransfer(.retry(incomplete.id), to: target)
        queue.activeID = paused.id
        await model.startFolderTransfer(.retry(paused.id), to: target)
        XCTAssertTrue(queue.requests.isEmpty)
        queue.activeID = nil
        await model.startFolderTransfer(.retry(paused.id), to: target)
        guard case .retry(let id) = queue.requests.first else { return XCTFail("Expected a resume") }
        XCTAssertEqual(id, paused.id)
        XCTAssertEqual(queue.requests.count, 1)
        XCTAssertEqual(queue.submittedKeys, [trusted])
        let done = FolderTransfer(id: id, profile: server, name: folder.name, remotePath: folder.path, direction: .download,
                                  state: .completed, skipped: 1, discoveryComplete: true)
        queue.items = [done, incomplete]
        XCTAssertTrue(done.needsAttention)
        XCTAssertEqual(model.folderTransferNotice, done)
        model.reviewFolderTransfers()
        XCTAssertNil(model.folderTransferNotice)
        XCTAssertEqual(other.folderTransferNotice, done, "Review is local to each window")
        XCTAssertNil(other.sheet)
    }

    func testAdmissionPinsCanonicalSelectionAndOriginalUploadDestination() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        let trusted = try await connect(model, to: server)
        let target = model.folderTransferTarget(server)
        let entry = RemoteEntry(name: folder.name, path: folder.path, kind: .directory, canonicalRoot: "/srv")
        await model.startFolderTransfer(.download(entry), to: target)
        guard case .download(let selected) = queue.requests.first else { return XCTFail("Missing folder download") }
        XCTAssertEqual(selected.canonicalRoot, "/srv")
        XCTAssertEqual(selected.path, entry.path)
        let picked = temporaryURL().appendingPathComponent("Photos", isDirectory: true)
        let location = FolderTransferLocation(target: target, directory: "/srv/Cafe\u{301}")
        let choice = FolderTransferChoice(location: location, source: .local(picked))
        XCTAssertTrue(choice.message.contains("hidden files"))
        XCTAssertTrue(choice.message.contains("won’t be merged or replaced"))
        XCTAssertTrue(choice.message.contains("hidden recovery markers"))
        XCTAssertTrue(choice.message.contains("partial files"))
        await model.startFolderTransfer(choice.request, to: location.target)
        guard case .upload(let url, let path) = queue.requests.last else { return XCTFail("Missing folder upload") }
        XCTAssertEqual(url, picked)
        XCTAssertTrue(path.utf8.elementsEqual(location.directory.utf8))
        XCTAssertEqual(queue.requests.count, 2)
        XCTAssertEqual(queue.submittedKeys, [trusted, trusted])
        XCTAssertNil(model.sheet, "Folder work must not replace browsing with Activity")
        XCTAssertNil(model.errorMessage)
    }

    func testStalePickerMissingTrustAndUnreviewedConnectionAreRefused() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        var profile = server
        profile.username = "Jos\u{E9}"
        try await connect(model, to: profile)
        let original = model.folderTransferTarget(profile)
        var changed = profile
        changed.username = "Jose\u{301}"
        XCTAssertEqual(profile, changed, "Swift text equality alone would pass")
        XCTAssertFalse(FolderTransferTarget.matches(profile, changed))
        var library = model.metadata
        library.connections = [changed]
        try await model.metadataStore.save(library)
        await model.startFolderTransfer(.download(folder), to: original)
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertNotNil(model.errorMessage)
        try await model.metadataStore.save(model.metadata)
        model.errorMessage = nil
        model.sessionRevision += 1
        await model.startFolderTransfer(.upload(source: temporaryURL(), directory: "/srv"), to: original)
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertNotNil(model.errorMessage)
        model.errorMessage = nil
        try await model.trust.reset(endpoint: .destination(of: profile))
        await model.startFolderTransfer(.download(folder), to: model.folderTransferTarget(profile))
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertTrue(model.errorMessage?.contains("host keys") == true)
        changed = profile
        changed.requiresPostQuantumKeyExchange.toggle()
        XCTAssertFalse(FolderTransferTarget.matches(profile, changed))
    }

    func testRetryRejectsChangedKeysJumpRoutesAndMissingJumpTrust() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        var profile = server
        let hop = JumpHost(host: "jump.invalid", username: "Jos\u{E9}", identityID: UUID())
        profile.jumpHost = hop
        let trusted = try await connect(model, to: profile)
        let target = model.folderTransferTarget(profile)
        let id = UUID()
        func interrupted(_ connection: ConnectionProfile) -> FolderTransfer {
            FolderTransfer(id: id, profile: connection, name: folder.name, remotePath: folder.path,
                           direction: .upload, state: .interrupted, prepared: true, trusted: trusted)
        }
        var changed = profile
        changed.identityID = UUID()
        queue.items = [interrupted(changed)]
        await model.startFolderTransfer(.retry(id), to: target)
        changed = profile
        changed.jumpHost?.username = "Jose\u{301}"
        XCTAssertEqual(profile, changed)
        queue.items = [interrupted(changed)]
        await model.startFolderTransfer(.retry(id), to: target)
        changed = profile
        changed.jumpHost?.identityID = UUID()
        queue.items = [interrupted(changed)]
        await model.startFolderTransfer(.retry(id), to: target)
        queue.items = [interrupted(profile)]
        try await model.metadataStore.update { $0.identities.removeAll { $0.id == hop.identityID } }
        await model.startFolderTransfer(.retry(id), to: target)
        try await model.metadataStore.save(model.metadata)
        try await model.trust.reset(endpoint: XCTUnwrap(HostEndpoint.jumpHost(of: profile)))
        await model.startFolderTransfer(.retry(id), to: target)
        XCTAssertTrue(model.errorMessage?.contains("host keys") == true)
        XCTAssertTrue(queue.requests.isEmpty)
    }

    func testRetryRejectsAReplacedDestinationOrBastionEvenAfterTheNewKeyWasTrusted() async throws {
        var profile = server
        profile.jumpHost = JumpHost(host: "jump.invalid", username: "hop", identityID: UUID())
        for endpoint in HostEndpoint.all(of: profile) {
            let queue = FolderQueueFixture(), model = try window(queue)
            let trusted = try await connect(model, to: profile)
            XCTAssertNotNil(trusted.jumpHost)
            let missing = FolderTransfer(profile: profile, name: folder.name, remotePath: folder.path, direction: .download,
                                         state: .interrupted, prepared: true)
            let original = FolderTransfer(profile: profile, name: folder.name, remotePath: folder.path, direction: .download,
                                          state: .interrupted, prepared: true, trusted: trusted)
            queue.items = [missing, original]
            await model.startFolderTransfer(.retry(missing.id), to: model.folderTransferTarget(profile))
            XCTAssertTrue(queue.requests.isEmpty)
            await model.startFolderTransfer(.retry(original.id), to: model.folderTransferTarget(profile))
            XCTAssertEqual(queue.submittedKeys, [trusted])
            let replacement = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
            try await model.trust.reset(endpoint: endpoint)
            try await model.trust.trustUnknown(endpoint: endpoint, key: HostKeyDetails(publicKey: replacement))
            model.markConnected(profile.id)
            model.errorMessage = nil
            await model.startFolderTransfer(.retry(original.id), to: model.folderTransferTarget(profile))
            XCTAssertTrue(model.errorMessage?.contains("no longer matches") == true, endpoint.displayName)
            XCTAssertEqual(queue.submittedKeys, [trusted], endpoint.displayName)
        }
    }

    func testOtherWindowResettingTheJumpKeyInvalidatesAnOutstandingPickerEvenIfTheSameKeyReturns() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let picker = try window(queue, directory: directory), resetting = try window(queue, directory: directory)
        var profile = server
        profile.jumpHost = JumpHost(host: "jump.invalid", username: "hop", identityID: UUID())
        let trusted = try await connect(picker, to: profile)
        resetting.metadata = picker.metadata
        let target = picker.folderTransferTarget(profile)
        let source = temporaryURL().appendingPathComponent("Reports", isDirectory: true)
        await resetting.resetJumpHostTrust(for: profile)
        let endpoint = try XCTUnwrap(HostEndpoint.jumpHost(of: profile))
        try await picker.trust.trustUnknown(endpoint: endpoint, key: XCTUnwrap(trusted.jumpHost))
        picker.didListFolder(on: profile, generation: picker.listingGeneration(profile.id))
        await picker.startFolderTransfer(.upload(source: source, directory: "/srv"), to: target)
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertNotEqual(picker.folderTransferTarget(profile).revision, target.revision)
        await picker.startFolderTransfer(.upload(source: source, directory: "/srv"), to: picker.folderTransferTarget(profile))
        XCTAssertEqual(queue.submittedKeys, [trusted])
    }

    func testReplacingEitherHostKeyRetiresOnlyTheAffectedSiblingListingUntilRelisted() async throws {
        var profile = server
        profile.jumpHost = JumpHost(host: "jump.invalid", username: "hop", identityID: UUID())
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: profile.identityID)
        for endpoint in HostEndpoint.all(of: profile) {
            let queue = FolderQueueFixture(), directory = temporaryURL(), browser = FolderTransferBrowser()
            let picker = try window(queue, directory: directory, browser: browser)
            let resetting = try window(queue, directory: directory)
            let original = try await connect(picker, to: profile)
            picker.metadata.connections.append(other)
            try await picker.metadataStore.save(picker.metadata)
            try await picker.trust.trustUnknown(endpoint: .destination(of: other), key: original.destination)
            picker.markConnected(other.id)
            resetting.metadata = picker.metadata
            picker.routes = [.folder(profile.id, "/srv")]
            let listing = FolderListing(.init(path: "/srv", entries: [folder]))
            for id in [profile.id, other.id] { picker.cache(listing, id: id, requestedPath: "/srv") }
            let generation = picker.listingGeneration(profile.id)
            let unaffected = picker.folderTransferTarget(other)
            let (closeGate, releaseClose) = AsyncStream<Void>.makeStream()
            defer { releaseClose.finish() }
            await browser.holdClose(until: closeGate)
            let resettingKey = Task { await resetting.resetTrust(endpoint: endpoint) }
            try await waitUntil("the affected session to begin closing") { await browser.closedHosts == [profile.id] }
            let whileClosing = picker.listingGeneration(profile.id)
            picker.cache(listing, id: profile.id, requestedPath: "/srv")
            picker.didListFolder(on: profile, generation: whileClosing)
            XCTAssertNil(picker.connectionStates[profile.id])
            releaseClose.finish()
            let reset = await resettingKey.value
            XCTAssertTrue(reset)
            let closed = await browser.closedHosts
            XCTAssertEqual(closed, [profile.id])
            XCTAssertTrue(picker.routes.isEmpty)
            XCTAssertNil(picker.cachedListing(profile.id, path: "/srv"))
            XCTAssertNil(picker.connectionStates[profile.id])
            XCTAssertNotNil(picker.cachedListing(other.id, path: "/srv"))
            XCTAssertEqual(picker.connectionStates[other.id], "Connected")
            let replacement = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
            try await resetting.trust.trustUnknown(endpoint: endpoint, key: HostKeyDetails(publicKey: replacement))
            let pair = await resetting.trust.trustedKeys(for: profile)
            let verified = try XCTUnwrap(pair)
            XCTAssertNotEqual(original, verified)
            let target = picker.folderTransferTarget(profile)
            let upload = FolderTransferRequest.upload(source: temporaryURL().appendingPathComponent("Photos"), directory: "/srv")
            await picker.startFolderTransfer(upload, to: target)
            await picker.startFolderTransfer(.download(folder), to: target)
            XCTAssertTrue(queue.requests.isEmpty, endpoint.displayName)
            XCTAssertTrue(picker.errorMessage?.contains("refresh") == true)
            picker.didListFolder(on: profile, generation: generation)
            picker.didListFolder(on: profile, generation: whileClosing)
            XCTAssertNil(picker.connectionStates[profile.id], "A late K1 listing cannot mark the new route connected")
            picker.markConnected(profile.id)
            await picker.startFolderTransfer(upload, to: picker.folderTransferTarget(profile))
            XCTAssertTrue(queue.requests.isEmpty, "A preview alone cannot validate the displayed listing")
            await picker.startFolderTransfer(.download(folder), to: unaffected)
            XCTAssertEqual(queue.submittedKeys, [ServerHostKeys(destination: original.destination)])
            picker.cache(listing, id: profile.id, requestedPath: "/srv")
            picker.didListFolder(on: profile, generation: picker.listingGeneration(profile.id))
            await picker.startFolderTransfer(upload, to: target)
            XCTAssertEqual(queue.requests.count, 1, "A selection made before the new listing must stay invalid")
            let current = picker.folderTransferTarget(profile)
            await picker.startFolderTransfer(upload, to: current)
            await picker.startFolderTransfer(.download(folder), to: current)
            XCTAssertEqual(Array(queue.submittedKeys.dropFirst()), [verified, verified], endpoint.displayName)
        }
    }

    func testInjectedBrowserAndDemoHaveNoFolderTransport() async throws {
        let injected = try AppModel(directory: temporaryURL(), fileService: FolderTransferBrowser())
        XCTAssertFalse(injected.supportsFolderTransfers)
        XCTAssertNil(injected.folderTransfers)
        let queue = FolderQueueFixture(), model = try window(queue)
        try await connect(model, to: server)
        let target = model.folderTransferTarget(server)
        await model.setDemo(true)
        XCTAssertFalse(model.supportsFolderTransfers)
        XCTAssertNil(model.folderTransfers)
        XCTAssertTrue(queue.scenes.isEmpty)
        await model.startFolderTransfer(.download(folder), to: target)
        await model.setDemo(false)
        XCTAssertTrue(model.supportsFolderTransfers)
        XCTAssertTrue(queue.isForeground)
        model.markConnected(server.id)
        await model.startFolderTransfer(.download(folder), to: target)
        XCTAssertTrue(queue.requests.isEmpty, "Leaving Demo must not revive a pending real picker")
    }

    func testAdmissionRequiresOneAvailableWorkerAndAConnectedDirectSelection() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        try await connect(model, to: server)
        let target = model.folderTransferTarget(server)
        queue.activate(UUID(), on: server)
        await model.startFolderTransfer(.download(folder), to: target)
        XCTAssertTrue(model.errorMessage?.contains("stopping") == true)
        queue.activeID = nil
        model.connectionStates[server.id] = "Connecting…"
        await model.startFolderTransfer(.download(folder), to: target)
        XCTAssertTrue(model.errorMessage?.contains("unlock") == true)
        model.markConnected(server.id)
        let link = RemoteEntry(name: "alias", path: "/srv/alias", kind: .symlink, link: .target(folder))
        await model.startFolderTransfer(.download(try XCTUnwrap(link.followingLink())), to: target)
        XCTAssertTrue(model.errorMessage?.contains("symbolic links") == true)
        await model.startFolderTransfer(.upload(source: temporaryURL(), directory: "relative"), to: target)
        await model.startFolderTransfer(.retry(UUID()), to: target)
        XCTAssertTrue(queue.requests.isEmpty)
    }

    private func windowWithFailedFolderQueue(in directory: URL, installer: DisconnectKeyInstaller = DisconnectKeyInstaller()) async throws -> AppModel {
        let obstacle = directory.appendingPathComponent("DirectoryTransfers-v1")
        try Data([7]).write(to: obstacle, options: .withoutOverwriting)
        let model = try AppModel(directory: directory, publicKeyInstaller: installer)
        await model.load()
        XCTAssertNotNil(model.folderTransferError)
        XCTAssertNil(model.folderSession)
        XCTAssertEqual(try Data(contentsOf: obstacle), Data([7]))
        try FileManager.default.removeItem(at: obstacle)
        return model
    }

    func testFailedFolderOpenStillDrainsTheLibraryWorkerBeforeEditingResettingOrDisconnecting() async throws {
        enum Change: CaseIterable { case edit, destination, jump, disconnect, disconnectAll }
        for change in Change.allCases {
            let directory = try temporaryFolder()
            let changing = try await windowWithFailedFolderQueue(in: directory)
            var profile = server
            profile.jumpHost = JumpHost(host: "jump.invalid", username: "hop", identityID: UUID())
            let trusted = try await connect(changing, to: profile)
            let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: profile.identityID)
            changing.metadata.connections.append(other)
            try await changing.metadataStore.save(changing.metadata)
            changing.markConnected(other.id)
            let working = try AppModel(directory: directory)
            await working.load()
            let queue = try XCTUnwrap(working.folderTransfers as? FolderTransferManager)
            let job = FolderTransfer(profile: profile, name: folder.name, remotePath: folder.path, direction: .upload, trusted: trusted)
            let service = try await holdPreparation(job, on: queue)
            await changing.load()
            XCTAssertNil(changing.folderTransfers)
            XCTAssertNil(changing.folderTransferNotice)
            XCTAssertTrue(changing.folders(from: profile).isEmpty)
            XCTAssertNotNil(changing.folderTransferError)
            XCTAssertEqual(changing.folderTransferProblem(for: profile), changing.folderTransferError)
            let target = working.folderTransferTarget(profile)

            var finished = false
            let operation = Task.immediate {
                switch change {
                case .edit:
                    var edited = profile
                    edited.username = "new"
                    let saved = await changing.saveConnection(edited)
                    XCTAssertTrue(saved)
                case .destination: await changing.resetTrust(for: profile)
                case .jump: await changing.resetJumpHostTrust(for: profile)
                case .disconnect: await changing.disconnect(profile)
                case .disconnectAll: await changing.disconnectAndGoHome()
                }
                finished = true
            }
            try await waitUntil("the failed-open window to signal \(change)") {
                queue.activeItem?.state == .interrupted || finished
            }
            let before = await changing.metadataStore.snapshot()
            let keys = await changing.trust.trustedKeys(for: profile)
            XCTAssertEqual(before.connections, [profile, other], "\(change)")
            XCTAssertEqual(keys, trusted, "\(change)")
            XCTAssertFalse(finished, "\(change) returned while the worker was held")
            XCTAssertEqual(queue.activeID, job.id)
            XCTAssertEqual(queue.activeItem?.state, .interrupted)
            XCTAssertFalse(working.canStartFolderTransfer(on: profile))
            XCTAssertEqual(working.canStartFolderTransfer(on: other), change != .disconnectAll)
            XCTAssertNotEqual(working.folderTransferTarget(profile).revision, target.revision)
            if change == .disconnect { XCTAssertEqual(changing.connectionStates[other.id], "Connected") }
            // Only the call waits for the worker. The window is usable once browsing has closed.
            try await waitUntil("the window to be usable during \(change)") { !changing.isDisconnecting }
            XCTAssertFalse(finished, "\(change) returned while the worker was held")

            await service.releaseAll()
            await operation.value
            XCTAssertTrue(finished)
            XCTAssertNil(queue.activeID, "\(change) must wait for the worker")
            XCTAssertEqual(queue.items.first?.state, .interrupted)
            let after = await changing.metadataStore.snapshot()
            let remainingKeys = await changing.trust.trustedKeys(for: profile)
            XCTAssertEqual(after.connections.first { $0.id == profile.id }?.username, change == .edit ? "new" : profile.username)
            XCTAssertTrue(after.connections.contains(other))
            XCTAssertEqual(remainingKeys, change == .destination || change == .jump ? nil : trusted)
            XCTAssertFalse(changing.isDisconnecting)
            XCTAssertTrue(working.isForeground)
        }
    }

    func testFailedFolderOpenKeepsOtherRoutesLibrariesAndDemoSeparate() async throws {
        let directory = try temporaryFolder()
        let failed = try await windowWithFailedFolderQueue(in: directory)
        let trusted = try await connect(failed, to: server)
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: server.identityID)
        failed.metadata.connections.append(other)
        try await failed.metadataStore.save(failed.metadata)
        failed.markConnected(other.id)
        let working = try AppModel(directory: directory)
        let queue = try XCTUnwrap(working.folderTransfers as? FolderTransferManager)
        let elsewhere = try AppModel(directory: temporaryURL())
        let unrelated = try XCTUnwrap(elsewhere.folderTransfers as? FolderTransferManager)
        let job = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .upload, trusted: trusted)
        let service = try await holdPreparation(job, on: queue)
        let independent = try await holdPreparation(job, on: unrelated)
        let injected = try AppModel(directory: directory, fileService: FolderTransferBrowser())
        var finished = false
        let controls = Task.immediate {
            await failed.disconnect(other)
            await failed.resetTrust(for: other)
            await failed.setDemo(true)
            await failed.disconnectAndGoHome()
            await failed.setDemo(false)
            await injected.disconnectAndGoHome()
            finished = true
        }
        try await waitUntil("unrelated operations to leave both workers running") {
            finished || queue.activeItem?.state != .preparing || unrelated.activeItem?.state != .preparing
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(queue.activeItem?.state, .preparing)
        XCTAssertEqual(unrelated.activeItem?.state, .preparing)
        if finished {
            let endpoint = HostEndpoint.destination(of: server)
            let replacement = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
            failed.handle(HostTrustError.changed(endpoint: endpoint, previous: trusted.destination,
                                                  current: try HostKeyDetails(publicKey: replacement)), profile: server)
            XCTAssertFalse(working.canStartFolderTransfer(on: server))
            try await waitUntil("a verification failure to interrupt only this library") {
                queue.activeItem?.state == .interrupted || working.canStartFolderTransfer(on: server)
            }
            XCTAssertEqual(queue.activeItem?.state, .interrupted)
            XCTAssertEqual(unrelated.activeItem?.state, .preparing)
        }
        unrelated.cancel(job.id)
        await independent.releaseAll()
        await service.releaseAll()
        await controls.value
        try await waitUntil("both local workers to drain") { queue.activeID == nil && unrelated.activeID == nil }
        XCTAssertTrue(failed.isForeground && working.isForeground && elsewhere.isForeground)
    }

    func testFailedFolderOpenJoinsTheDrainEvenAfterTheOwningSceneWasDiscarded() async throws {
        let directory = try temporaryFolder(), installer = DisconnectKeyInstaller()
        let failed = try await windowWithFailedFolderQueue(in: directory, installer: installer)
        let trusted = try await connect(failed, to: server)
        var owner: AppModel? = try AppModel(directory: directory)
        weak var discarded = owner
        let queue = try XCTUnwrap(owner?.folderTransfers as? FolderTransferManager)
        let job = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .upload, trusted: trusted)
        let service = try await holdPreparation(job, on: queue)
        owner = nil
        try await waitUntil("the last eligible window to leave") {
            discarded == nil && !queue.isForeground && queue.activeItem?.state == .interrupted
        }
        let closing = Task.immediate { await failed.disconnectAndGoHome() }
        try await waitUntil("browsing to close independently of the provider") { await installer.cancellations > 0 }
        let arriving = try AppModel(directory: directory)
        await arriving.load()
        XCTAssertTrue(arriving.folderTransfers === queue)
        XCTAssertEqual(queue.activeID, job.id)
        try await waitUntil("the closed window to be usable") { !failed.isDisconnecting }
        XCTAssertEqual(queue.activeID, job.id)
        XCTAssertFalse(arriving.canStartFolderTransfer(on: server))
        await service.releaseAll()
        await closing.value
        XCTAssertNil(queue.activeID)
        XCTAssertFalse(failed.isDisconnecting)
        XCTAssertTrue(arriving.canStartFolderTransfer(on: server))
        XCTAssertTrue(arriving.isForeground)
    }

    func testAProfileEditFencesOldSelectionsInEveryWindowUntilTheWorkerDrains() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let picker = try window(queue, directory: directory), editing = try window(queue, directory: directory)
        try await connect(picker, to: server)
        editing.metadata = picker.metadata
        let target = picker.folderTransferTarget(server)
        let id = UUID()
        queue.activate(id, on: server)
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "other", identityID: UUID())
        let added = await editing.saveConnection(other)
        XCTAssertTrue(added)
        XCTAssertEqual(queue.activeID, id)
        XCTAssertEqual(picker.folderTransferTarget(server).revision, target.revision)
        var changed = server
        changed.requiresPostQuantumKeyExchange.toggle()
        queue.holdStop = true
        defer { queue.finishStop() }
        let save = Task { await editing.saveConnection(changed) }
        try await waitUntil("profile edit to request a stop") { queue.interrupted == [id] }
        XCTAssertFalse(picker.canStartFolderTransfer(on: server))
        XCTAssertTrue(picker.canStartFolderTransfer(on: other))
        XCTAssertNotEqual(picker.folderTransferTarget(server).revision, target.revision)
        let before = await picker.metadataStore.snapshot()
        XCTAssertTrue(before.connections.contains(server), "The edit must wait for the old worker")
        queue.finishStop()
        let saved = await save.value
        XCTAssertTrue(saved)
        XCTAssertNil(queue.activeID)
        XCTAssertTrue(picker.canStartFolderTransfer(on: server))
        await picker.startFolderTransfer(.download(folder), to: target)
        XCTAssertTrue(queue.requests.isEmpty)
    }

    func testObservedAccountChangeWithEquivalentUnicodeStillRetiresTheOldWorker() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        var original = server
        original.username = "Jos\u{E9}"
        try await connect(model, to: original)
        await model.load()
        let id = UUID()
        queue.activate(id, on: original)
        let target = model.folderTransferTarget(original)
        try await model.metadataStore.update { $0.connections[0].username = "Jose\u{301}" }
        try await waitUntil("the saved account change to retire the old folder worker") {
            queue.interrupted == [id] && model.profile(original.id)?.username.utf8.elementsEqual("Jose\u{301}".utf8) == true
        }
        XCTAssertNil(queue.activeID)
        XCTAssertNotEqual(model.folderTransferTarget(original).revision, target.revision)
        await model.startFolderTransfer(.download(folder), to: target)
        XCTAssertTrue(queue.requests.isEmpty)
    }

    func testJumpHostResetAndVerificationFailureStopOnlyAffectedWork() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        var profile = server
        profile.jumpHost = JumpHost(host: "jump.invalid", username: "hop", identityID: UUID())
        try await connect(model, to: profile)
        let id = UUID()
        queue.activate(id, on: profile)
        let endpoint = try XCTUnwrap(HostEndpoint.jumpHost(of: profile))
        let old = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        let new = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        model.handle(HostTrustError.changed(endpoint: HostEndpoint(host: "other.invalid"), previous: old, current: new), profile: profile)
        XCTAssertEqual(queue.activeID, id)
        model.handle(HostTrustError.changed(endpoint: endpoint, previous: old, current: new), profile: profile)
        try await waitUntil("changed bastion key to interrupt the folder") { queue.activeID == nil }
        XCTAssertEqual(queue.interrupted, [id])
        let next = UUID()
        queue.activate(next, on: profile)
        await model.resetJumpHostTrust(for: profile)
        XCTAssertEqual(queue.interrupted, [id, next])
        let keys = await model.trust.trustedKeys(for: profile)
        XCTAssertNil(keys)
    }

    func testDisconnectStopsTheSelectedConnectionAndDisconnectAllDrainsTheRest() async throws {
        let queue = FolderQueueFixture(), model = try window(queue)
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "other", identityID: UUID())
        model.metadata.connections = [server, other]
        model.markConnected(server.id)
        model.markConnected(other.id)
        let first = UUID()
        queue.activate(first, on: server)
        await model.disconnect(other)
        XCTAssertTrue(queue.interrupted.isEmpty)
        model.markConnected(other.id)
        await model.disconnect(server)
        XCTAssertEqual(queue.interrupted, [first])
        let next = UUID()
        queue.activate(next, on: other)
        await model.disconnectAndGoHome()
        XCTAssertEqual(queue.interrupted, [first, next])
        XCTAssertNil(queue.activeID)
    }

    private enum RouteChange { case edit, deletion, destination, jump }

    func testEditingARouteStopsItsFilesBeforeFolderDrain() async throws {
        try await checkScopedStops(.edit)
    }

    func testDeletingARouteStopsItsFilesBeforeFolderDrain() async throws {
        try await checkScopedStops(.deletion)
    }

    func testStoppingAPreparedFolderDownloadRequiresANewConnectionDeletionDecision() async throws {
        let root = try temporaryFolder(), queue = try FolderTransferManager(directory: root)
        let model = try managedWindow(queue, directory: temporaryURL())
        let trusted = try await connect(model, to: server)
        let job = FolderTransfer(profile: server, name: folder.name, remotePath: folder.path, direction: .download,
                                 trusted: trusted)
        let service = try await holdPreparation(job, on: queue)
        await service.proceed()
        try await waitUntil("the prepared download to hold its first listing") { await service.waiting == .listing }
        XCTAssertTrue(try XCTUnwrap(queue.activeItem).prepared)
        XCTAssertEqual(queue.activeItem?.state, .running)
        let question = model.connectionRemoval(for: server)
        XCTAssertTrue(question.hasDownloads)
        var finished = false
        let operation = Task.immediate {
            await model.removeConnection(question)
            finished = true
        }
        try await waitUntil("deletion to stop the live worker") { queue.activeItem?.state == .interrupted || finished }
        XCTAssertFalse(finished)
        XCTAssertEqual(queue.activeID, job.id)
        XCTAssertEqual(model.profile(server.id), server)
        XCTAssertFalse(model.canStartFolderTransfer(on: server))
        await service.proceed()
        await operation.value
        XCTAssertNil(queue.activeID)
        XCTAssertTrue(model.errorMessage?.contains("choose Delete Connection again") == true)
        let kept = await model.metadataStore.snapshot()
        XCTAssertEqual(kept.connections, [server])
        let stopped = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(stopped.id, job.id)
        XCTAssertEqual(stopped.state, .interrupted)
        XCTAssertTrue(stopped.canRetry)
        XCTAssertEqual(try FolderTransferManager(directory: root).items, [stopped])
        let local = FolderLocal(root: root, job: stopped)
        XCTAssertNoThrow(try local.validateContainer())

        model.errorMessage = nil
        let fresh = model.connectionRemoval(for: server)
        XCTAssertTrue(fresh.hasDownloads)
        await model.removeConnection(fresh)
        XCTAssertNil(model.errorMessage)
        let deleted = await model.metadataStore.snapshot()
        XCTAssertTrue(deleted.connections.isEmpty)
        XCTAssertEqual(queue.items, [stopped])
        XCTAssertEqual(try FolderTransferManager(directory: root).items, [stopped])
        XCTAssertNoThrow(try local.validateContainer())
    }

    func testDeletingAConnectionStopsAFolderThatKeepsMovingAndThenAsksAgain() async throws {
        for asked in [FolderTransfer.State.preparing, .running] {
            let queue = FolderQueueFixture(), model = try window(queue), id = UUID()
            try await connect(model, to: server)
            func moving(_ state: FolderTransfer.State, files: Int, completed: Int) -> FolderTransfer {
                FolderTransfer(id: id, profile: server, name: folder.name, remotePath: folder.path, direction: .download,
                               state: state, files: files, completedFiles: completed, bytes: UInt64(completed),
                               totalBytes: UInt64(files), prepared: state == .running)
            }
            queue.items = [moving(asked, files: 3, completed: 0)]
            queue.activeID = id
            let question = model.connectionRemoval(for: server)
            // The worker reports up to ten times a second, so the dialog is always behind it.
            queue.items = [moving(.running, files: 9, completed: 4)]
            await model.removeConnection(question, removingDownloads: true)
            XCTAssertEqual(queue.interrupted, [id], "The first answer must stop the worker")
            XCTAssertNil(queue.activeID)
            XCTAssertTrue(model.errorMessage?.contains("choose Delete Connection again") == true)
            XCTAssertEqual(model.profile(server.id), server)
            XCTAssertEqual(queue.items.map(\.state), [.interrupted])
            XCTAssertTrue(queue.removed.isEmpty)
            XCTAssertTrue(model.canStartFolderTransfer(on: server))

            model.errorMessage = nil
            await model.removeConnection(question, removingDownloads: true)
            XCTAssertNotNil(model.errorMessage, "The first question never described the stopped result")
            XCTAssertTrue(queue.removed.isEmpty)
            model.errorMessage = nil
            await model.removeConnection(model.connectionRemoval(for: server), removingDownloads: true)
            XCTAssertNil(model.errorMessage)
            XCTAssertNil(model.profile(server.id))
            XCTAssertEqual(queue.removed, [id])
        }
    }

    func testDeletingAConnectionNeverStopsAFolderItsQuestionDidNotDescribe() async throws {
        let queue = FolderQueueFixture(), model = try window(queue), id = UUID()
        let trusted = try await connect(model, to: server)
        func row(_ name: String = "Caf\u{E9}", id: UUID, direction: FolderTransfer.Direction = .download,
                 state: FolderTransfer.State = .running, completed: Int = 2, keys: ServerHostKeys? = nil) -> FolderTransfer {
            FolderTransfer(id: id, profile: server, name: name, remotePath: "/srv/" + name, direction: direction, state: state,
                           files: 3, completedFiles: completed, prepared: true, trusted: keys)
        }
        @MainActor func refuses(_ asked: FolderTransfer, then current: FolderTransfer, active: Bool = true, line: UInt = #line) async {
            queue.items = [asked]
            queue.activeID = asked.transferring ? asked.id : nil
            let question = model.connectionRemoval(for: server)
            queue.items = [current]
            queue.activeID = active ? current.id : nil
            model.errorMessage = nil
            await model.removeConnection(question, removingDownloads: true)
            XCTAssertNotNil(model.errorMessage, line: line)
            XCTAssertTrue(queue.interrupted.isEmpty, line: line)
            XCTAssertTrue(queue.removed.isEmpty, line: line)
            XCTAssertEqual(queue.items, [current], line: line)
            XCTAssertEqual(model.profile(server.id), server, line: line)
        }
        let asked = row(id: id, completed: 1)
        await refuses(asked, then: row(id: UUID()))
        await refuses(asked, then: row("Other", id: id))
        await refuses(asked, then: row("Cafe\u{301}", id: id))
        await refuses(asked, then: row(id: id, direction: .upload))
        await refuses(asked, then: row(id: id, keys: trusted))
        await refuses(asked, then: row(id: id, state: .completed, completed: 3), active: false)
        // Retry is a later decision than a question asked about the stopped row.
        await refuses(row(id: id, state: .interrupted, completed: 1), then: row(id: id))
    }

    func testResettingDestinationTrustStopsItsFilesBeforeFolderDrain() async throws {
        try await checkScopedStops(.destination)
    }

    func testResettingJumpTrustStopsItsFilesBeforeFolderDrain() async throws {
        try await checkScopedStops(.jump)
    }

    private func checkScopedStops(_ change: RouteChange) async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let browser = FolderTransferBrowser(), files = FolderTransferBrowser()
        let changing = try window(queue, directory: directory, browser: browser)
        let working = try window(queue, directory: directory, browser: files)
        var profile = server
        profile.jumpHost = JumpHost(host: "jump.invalid", username: "hop", identityID: UUID())
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader",
                                      identityID: profile.identityID, startingDirectory: "/srv")
        let trusted = try await connect(changing, to: profile)
        changing.metadata.connections.append(other)
        try await changing.metadataStore.save(changing.metadata)
        await changing.load()
        await working.load()
        grantShortTime(working)
        let downloads = try XCTUnwrap(working.downloads), transfers = try XCTUnwrap(working.transfers)
        XCTAssertTrue(downloads === changing.downloads)
        XCTAssertTrue(transfers === changing.transfers)
        let id = UUID()
        queue.activate(id, on: profile)
        queue.holdStop = true
        let (gate, releaseClose) = AsyncStream<Void>.makeStream()
        defer { queue.finishStop(); releaseClose.finish() }
        await browser.holdClose(until: gate)
        await files.hold("/srv/one")
        await files.hold("upload")
        working.enqueueDownload(profile: profile, entry: download("one"))
        working.enqueueDownload(profile: profile, entry: download("two"))
        working.enqueueDownload(profile: other, entry: download("safe"))
        await working.enqueueUploads(try [file("upload"), file("later")], to: profile, directory: "/srv")
        await working.enqueueUploads(try [file("safe-put")], to: other, directory: "/srv")
        try await waitUntil("one active file in each ordinary queue") {
            Set(await files.startedFiles) == ["/srv/one", "upload"]
        }
        let operation = Task.immediate {
            switch change {
            case .edit:
                var edited = profile
                edited.username = "updated"
                let saved = await changing.saveConnection(edited)
                XCTAssertTrue(saved)
            case .deletion: await changing.removeConnection(profile)
            case .destination: await changing.resetTrust(for: profile)
            case .jump: await changing.resetJumpHostTrust(for: profile)
            }
        }
        // The operation has not yielded the main actor to a finishing file yet.
        let stoppedDownloads = downloads.items.filter { $0.profile.id == profile.id }
        let stoppedUploads = transfers.items.filter { $0.destination.id == profile.id }
        XCTAssertEqual(stoppedDownloads.count, 2)
        XCTAssertEqual(stoppedUploads.count, 2)
        XCTAssertTrue(stoppedDownloads.allSatisfy { $0.state == .interrupted })
        XCTAssertTrue(stoppedUploads.allSatisfy { $0.state == .interrupted })
        try await waitUntil("matching cancellations, scoped browsing close and both unaffected successors") {
            let cancelled = await files.cancelledFiles
            let closed = await browser.closedHosts
            return cancelled == ["/srv/one", "upload"] && closed == [profile.id] && queue.interrupted == [id]
                && downloads.items.contains { $0.profile.id == other.id && $0.state == .completed }
                && transfers.items.contains { $0.destination.id == other.id && $0.state == .completed }
        }
        releaseClose.finish()
        let saved = await changing.metadataStore.snapshot()
        let keys = await changing.trust.trustedKeys(for: profile)
        XCTAssertEqual(keys, trusted)
        XCTAssertTrue(saved.connections.contains(profile))
        XCTAssertEqual(queue.activeID, id)
        XCTAssertFalse(working.canStartFolderTransfer(on: profile))
        XCTAssertTrue(working.canStartFolderTransfer(on: other))
        // A second window cannot recreate matching work during the drain.
        working.enqueueDownload(profile: profile, entry: download("fresh"))
        working.enqueueDownloads(profile: profile, entries: [download("selection")])
        working.retryDownload(try XCTUnwrap(stoppedDownloads.first))
        working.retryTransfer(try XCTUnwrap(stoppedUploads.first))
        working.enqueueCopies([download("source")], from: profile, to: other, directory: "/srv")
        working.enqueueCopies([download("target")], from: other, to: profile, directory: "/srv")
        await working.enqueueUploads(try [file("fresh-put")], to: profile, directory: "/srv")
        XCTAssertEqual(downloads.items.count, 3)
        XCTAssertEqual(transfers.items.count, 3)
        XCTAssertTrue(working.errorMessage?.contains("connection is changing") == true)
        working.enqueueDownload(profile: other, entry: download("more"))
        await working.enqueueUploads(try [file("more-put")], to: other, directory: "/srv")
        try await waitUntil("fresh work on the unaffected route to finish") {
            downloads.activeID == nil && transfers.activeID == nil
                && downloads.items.contains { $0.path == "/srv/more" && $0.state == .completed }
                && transfers.items.contains { $0.filename == "more-put" && $0.state == .completed }
        }
        let started = await files.startedFiles
        XCTAssertEqual(started.sorted(), ["/srv/one", "upload", "/srv/safe", "safe-put", "/srv/more", "more-put"].sorted())
        XCTAssertEqual(queue.activeID, id)
        queue.finishStop()
        await operation.value
        XCTAssertNil(queue.activeID)
        let after = await changing.metadataStore.snapshot()
        switch change {
        case .edit: XCTAssertEqual(after.connections.first { $0.id == profile.id }?.username, "updated")
        case .deletion:
            XCTAssertTrue(after.connections.contains(profile))
            XCTAssertEqual(changing.profile(profile.id), profile)
            XCTAssertTrue(changing.errorMessage?.contains("choose Delete Connection again") == true)
            let retained = queue.items
            XCTAssertEqual(retained.map(\.id), [id])
            XCTAssertEqual(retained.first?.state, .interrupted)
            XCTAssertEqual(downloads.items.filter { $0.profile.id == profile.id }.map(\.id), stoppedDownloads.map(\.id))
            XCTAssertEqual(transfers.items.filter { $0.destination.id == profile.id }.map(\.id), stoppedUploads.map(\.id))
            let fresh = changing.connectionRemoval(for: profile)
            XCTAssertTrue(fresh.message.contains("1 folder and 2 individual files"))
            changing.errorMessage = nil
            await changing.removeConnection(fresh)
            XCTAssertNil(changing.errorMessage)
            let deleted = await changing.metadataStore.snapshot()
            XCTAssertFalse(deleted.connections.contains { $0.id == profile.id })
            XCTAssertTrue(deleted.connections.contains(other))
            XCTAssertEqual(queue.items, retained)
            XCTAssertEqual(downloads.items.filter { $0.profile.id == profile.id }.map(\.id), stoppedDownloads.map(\.id))
            XCTAssertFalse(transfers.items.contains { $0.destination.id == profile.id })
        case .destination, .jump:
            let reset = await changing.trust.trustedKeys(for: profile)
            XCTAssertNil(reset)
        }
        XCTAssertTrue(after.connections.contains(other))
    }

    func testSingleDisconnectClosesAndLocksOnlyUnusedKeysWhileTheFolderDrains() async throws {
        for ordinaryUsesRoute in [false, true] {
            let queue = FolderQueueFixture(), browser = FolderTransferBrowser(), store = EncryptedKeyFixture.makeStore()
            let key = try await EncryptedKeyFixture.importKey(into: store)
            let otherKey = try await EncryptedKeyFixture.importKey(into: store)
            let unused = try await EncryptedKeyFixture.importKey(into: store)
            var profile = server
            profile.identityID = key.id
            let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader",
                                          identityID: otherKey.id, startingDirectory: "/srv")
            let model = try window(queue, identities: store, browser: browser)
            model.metadata.connections = [profile, other]
            model.metadata.identities = [key, otherKey, unused]
            try await model.metadataStore.save(model.metadata)
            await model.load()
            grantShortTime(model)
            for identity in [key, otherKey, unused] { try await EncryptedKeyFixture.unlock(identity, in: store) }
            model.markConnected(profile.id)
            model.markConnected(other.id)
            let id = UUID()
            queue.activate(id, on: profile)
            queue.holdStop = true
            defer { queue.finishStop() }
            await browser.hold("/srv/one")
            model.enqueueDownload(profile: ordinaryUsesRoute ? profile : other, entry: download("one"))
            try await waitUntil { await browser.startedFiles == ["/srv/one"] }
            let closing = Task { await model.disconnect(profile) }
            try await waitUntil("the browser and unused keys to close before the folder drains") {
                let closed = await browser.closedHosts
                let kept = try await EncryptedKeyFixture.isUnlocked(unused, in: store)
                return !kept && closed == [profile.id] && queue.interrupted == [id]
            }
            XCTAssertEqual(queue.activeID, id)
            let selectedUnlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
            let otherUnlocked = try await EncryptedKeyFixture.isUnlocked(otherKey, in: store)
            XCTAssertEqual(selectedUnlocked, ordinaryUsesRoute)
            XCTAssertTrue(otherUnlocked)
            XCTAssertEqual(model.connectionStates[other.id], "Connected")
            let cancelled = await browser.cancelledFiles
            XCTAssertTrue(cancelled.isEmpty, "A single-host disconnect preserves ordinary jobs")
            await browser.release("/srv/one")
            try await waitUntil { model.downloads?.activeID == nil && model.downloads?.items.first?.state == .completed }
            queue.finishStop()
            await closing.value
            let remaining = try await EncryptedKeyFixture.isUnlocked(key, in: store)
            XCTAssertFalse(remaining)
        }
    }

    func testDisconnectAllLocksBothKeysBeforeAProviderReturnsUnlessASiblingUsesThem() async throws {
        enum Scenario: CaseIterable { case idle, joiningEdit, connected, unlockingHop }
        for scenario in Scenario.allCases {
            let store = EncryptedKeyFixture.makeStore(), queue = FolderQueueFixture(), browser = FolderTransferBrowser()
            let key = try await EncryptedKeyFixture.importKey(into: store)
            let hop = try await EncryptedKeyFixture.importKey(into: store)
            let unused = try await EncryptedKeyFixture.importKey(into: store)
            let directory = temporaryURL()
            let first = try window(queue, directory: directory, identities: store, browser: browser)
            let sibling = try window(queue, directory: directory, identities: store)
            var profile = server
            profile.identityID = key.id
            profile.jumpHost = .init(host: "jump.invalid", username: "hop", identityID: hop.id)
            first.metadata.connections = [profile]
            first.metadata.identities = [key, hop, unused]
            sibling.metadata = first.metadata
            first.markConnected(profile.id)
            if scenario == .connected { sibling.markConnected(profile.id) }
            if scenario == .unlockingHop { sibling.sheet = .unlock(hop) }
            let id = UUID()
            queue.items = [FolderTransfer(id: id, profile: profile, name: "Notes", remotePath: folder.path,
                                          direction: .upload, state: .preparing)]
            queue.activeID = id
            queue.holdStop = true
            defer { queue.finishStop() }
            for identity in [key, hop, unused] { try await EncryptedKeyFixture.unlock(identity, in: store) }

            // Start both calls on this actor before the edit's close task can run.
            let edit = scenario == .joiningEdit ? Task.immediate {
                await first.disconnect(preservingDownloads: true, keepingKeys: true)
            } : nil
            let closing = Task.immediate { await first.disconnect(profile) }
            try await waitUntil("the first key lock during \(scenario)") {
                let closed = await browser.sessionCloses
                let kept = try await EncryptedKeyFixture.isUnlocked(unused, in: store)
                return !kept && closed == 1 && queue.interrupted == [id]
            }
            try await waitUntil("the window to be usable during \(scenario)") { !first.isDisconnecting }
            XCTAssertEqual(queue.activeID, id)
            let destinationUnlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
            let jumpUnlocked = try await EncryptedKeyFixture.isUnlocked(hop, in: store)
            XCTAssertEqual(destinationUnlocked, scenario == .connected, "\(scenario)")
            XCTAssertEqual(jumpUnlocked, scenario == .connected || scenario == .unlockingHop, "\(scenario)")

            sibling.sheet = nil
            queue.finishStop()
            await closing.value
            await edit?.value
            XCTAssertNil(queue.activeID)
            XCTAssertTrue(sibling.isForeground)
            for identity in [key, hop] {
                let unlocked = try await EncryptedKeyFixture.isUnlocked(identity, in: store)
                XCTAssertEqual(unlocked, scenario == .connected, "After the provider returned during \(scenario)")
            }
        }
    }

    func testSiblingDisconnectLocksTheLastSharedKeyBeforeTheStoppedFolderDrains() async throws {
        for disconnectAll in [true, false] {
            let store = EncryptedKeyFixture.makeStore(), queue = FolderQueueFixture(), directory = temporaryURL()
            let key = try await EncryptedKeyFixture.importKey(into: store)
            let hop = try await EncryptedKeyFixture.importKey(into: store)
            let otherKey = try await EncryptedKeyFixture.importKey(into: store)
            let browser = FolderTransferBrowser(), siblingBrowser = FolderTransferBrowser()
            let first = try window(queue, directory: directory, identities: store, browser: browser)
            let sibling = try window(queue, directory: directory, identities: store, browser: siblingBrowser)
            var profile = server
            profile.identityID = key.id
            profile.jumpHost = .init(host: "jump.invalid", username: "hop", identityID: hop.id)
            let shared = ConnectionProfile(name: "Shared", host: "shared.invalid", username: "reader", identityID: key.id)
            let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: otherKey.id)
            first.metadata.connections = [profile, shared, other]
            first.metadata.identities = [key, hop, otherKey]
            sibling.metadata = first.metadata
            first.markConnected(profile.id)
            if !disconnectAll { first.markConnected(other.id) }
            sibling.markConnected(shared.id)
            sibling.markConnected(other.id)
            let id = UUID()
            queue.items = [FolderTransfer(id: id, profile: profile, name: "Notes", remotePath: folder.path,
                                          direction: .upload, state: .preparing)]
            queue.activeID = id
            queue.holdStop = true
            defer { queue.finishStop() }
            for identity in [key, hop, otherKey] { try await EncryptedKeyFixture.unlock(identity, in: store) }

            let closing = Task.immediate { await first.disconnect(profile) }
            try await waitUntil("the first browser close to lock the unused jump key") {
                let closed: Bool
                if disconnectAll { closed = await browser.sessionCloses == 1 }
                else { closed = await browser.closedHosts == [profile.id] }
                let hopUnlocked = try await EncryptedKeyFixture.isUnlocked(hop, in: store)
                return closed && !hopUnlocked && queue.interrupted == [id]
            }
            let retained = try await EncryptedKeyFixture.isUnlocked(key, in: store)
            XCTAssertTrue(retained, "The sibling is still using this key for a different server")
            await sibling.disconnect(shared)
            let closed = await siblingBrowser.closedHosts
            XCTAssertEqual(closed, [shared.id])
            XCTAssertNil(sibling.connectionStates[shared.id])
            XCTAssertEqual(sibling.connectionStates[other.id], "Connected")
            try await waitUntil("the first window to be usable") { !first.isDisconnecting }
            XCTAssertEqual(queue.activeID, id)
            XCTAssertEqual(queue.interrupted, [id])
            let stillUnlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
            let otherUnlocked = try await EncryptedKeyFixture.isUnlocked(otherKey, in: store)
            XCTAssertFalse(stillUnlocked, "The cancelled transfer is no longer a use of this key")
            XCTAssertTrue(otherUnlocked)

            queue.finishStop()
            await closing.value
            XCTAssertNil(queue.activeID)
            // A later retry owns its keys again even though it has the same job ID.
            queue.items[0].prepared = true
            queue.items[0].state = .running
            queue.activeID = id
            try await EncryptedKeyFixture.unlock(key, in: store)
            await sibling.cancelUnlock(key)
            let retryUnlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
            XCTAssertTrue(retryUnlocked)
            await queue.interrupt(reason: "End the retried transfer")
        }
    }

    func testActiveFolderRetainsBothKeysForAnotherWindowUntilLastBackground() async throws {
        let store = EncryptedKeyFixture.makeStore()
        let key = try await EncryptedKeyFixture.importKey(into: store)
        let hop = try await EncryptedKeyFixture.importKey(into: store)
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let first = try window(queue, directory: directory, identities: store)
        let other = try window(queue, directory: directory, identities: store)
        var profile = server
        profile.identityID = key.id
        profile.jumpHost = .init(host: "jump.invalid", username: "hop", identityID: hop.id)
        queue.activate(UUID(), on: profile)
        for identity in [key, hop] { try await EncryptedKeyFixture.unlock(identity, in: store) }
        await first.background()
        await other.cancelUnlock(hop)
        for identity in [key, hop] {
            let unlocked = try await EncryptedKeyFixture.isUnlocked(identity, in: store)
            XCTAssertTrue(unlocked, "The folder is the remaining window’s only use of either key")
        }
        await other.background()
        try await waitUntil("last-window cancellation to finish") { queue.activeID == nil }
        XCTAssertNil(queue.activeID)
        for identity in [key, hop] {
            let unlocked = try await EncryptedKeyFixture.isUnlocked(identity, in: store)
            XCTAssertFalse(unlocked)
        }
    }

    func testSlowFolderDoesNotDelayLastSceneCloseOrLetTheNextFileStartInBackground() async throws {
        let queue = FolderQueueFixture(), browser = FolderTransferBrowser(), installer = DisconnectKeyInstaller()
        let relay = ScenePhaseRelay(), store = EncryptedKeyFixture.makeStore()
        let key = try await EncryptedKeyFixture.importKey(into: store)
        var profile = server
        profile.identityID = key.id
        let model = try window(queue, identities: store, browser: browser, installer: installer)
        try await connect(model, to: profile)
        await model.load()
        grantShortTime(model)
        let downloads = try XCTUnwrap(model.downloads), transfers = try XCTUnwrap(model.transfers)
        let id = UUID()
        queue.activate(id, on: profile)
        queue.holdStop = true
        defer { queue.finishStop() }
        try await EncryptedKeyFixture.unlock(key, in: store)
        await browser.hold("/srv/one")
        model.enqueueDownload(profile: profile, entry: download("one"))
        model.enqueueDownload(profile: profile, entry: download("two"))
        try await waitUntil("a download and a queued successor") {
            let started = await browser.startedFiles
            return started == ["/srv/one"] && downloads.items.contains { $0.path == "/srv/two" && $0.state == .queued }
        }
        XCTAssertTrue(model.backgroundDownloads.canContinue)
        let leaving = relay.changed(to: .background, model: model)
        XCTAssertFalse(queue.isForeground)
        XCTAssertFalse(downloads.isForeground)
        XCTAssertFalse(transfers.isForeground)
        try await waitUntil("the browser and key to close independently of the Files provider") {
            let cancelled = await installer.cancellations
            let unlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
            return queue.interrupted == [id] && cancelled > 0 && !unlocked
        }
        XCTAssertEqual(queue.activeID, id)
        await browser.release("/srv/one")
        try await waitUntil("the granted download to finish and release its lane") {
            downloads.activeID == nil && downloads.items.contains { $0.path == "/srv/one" && $0.state == .completed }
        }
        let started = await browser.startedFiles
        XCTAssertEqual(started, ["/srv/one"])
        XCTAssertTrue(downloads.items.contains { $0.path == "/srv/two" && $0.state == .queued })
        let returning = relay.changed(to: .active, model: model)
        try await waitUntil("return to browsing while the folder is still draining") {
            model.isForeground && downloads.isForeground && transfers.isForeground && queue.isForeground
        }
        XCTAssertEqual(queue.activeID, id)
        queue.finishStop()
        await leaving?.value
        await returning?.value
        try await waitUntil("the old worker to finish and the next foreground download to run") {
            queue.activeID == nil && downloads.activeID == nil && downloads.items.allSatisfy { $0.state == .completed }
        }
        XCTAssertEqual(queue.interrupted, [id])
        XCTAssertTrue(queue.requests.isEmpty)
    }

    func testOtherForegroundSceneKeepsOrdinaryHandoffAndFolderCredentials() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL(), browser = FolderTransferBrowser()
        let store = EncryptedKeyFixture.makeStore()
        let key = try await EncryptedKeyFixture.importKey(into: store)
        var profile = server
        profile.identityID = key.id
        let first = try window(queue, directory: directory, identities: store, browser: browser)
        let other = try window(queue, directory: directory, identities: store)
        try await connect(first, to: profile)
        await first.load()
        await other.load()
        grantShortTime(first)
        let downloads = try XCTUnwrap(first.downloads), transfers = try XCTUnwrap(first.transfers)
        XCTAssertTrue(downloads === other.downloads)
        XCTAssertTrue(transfers === other.transfers)
        let id = UUID()
        queue.activate(id, on: profile)
        try await EncryptedKeyFixture.unlock(key, in: store)
        await browser.hold("/srv/one")
        first.enqueueDownload(profile: profile, entry: download("one"))
        first.enqueueDownload(profile: profile, entry: download("two"))
        try await waitUntil("the first window's held file") { await browser.startedFiles == ["/srv/one"] }
        await first.background()
        XCTAssertTrue(downloads.isForeground)
        XCTAssertTrue(transfers.isForeground)
        XCTAssertTrue(queue.isForeground)
        XCTAssertEqual(queue.activeID, id)
        XCTAssertTrue(queue.interrupted.isEmpty)
        let unlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
        XCTAssertTrue(unlocked)
        await browser.release("/srv/one")
        try await waitUntil("a successor admitted by the foreground sibling") {
            downloads.activeID == nil && downloads.items.count == 2 && downloads.items.allSatisfy { $0.state == .completed }
        }
        let started = await browser.startedFiles
        XCTAssertEqual(started, ["/srv/one", "/srv/two"])
        XCTAssertEqual(queue.activeID, id)
        await other.background()
        try await waitUntil("the last sibling to stop folder work") { queue.activeID == nil }
    }

    func testDisconnectAllCancelsBothQueuesAndClosesBrowsingBeforeTheFolderDrains() async throws {
        try await checkFileStopsBeforeFolderDrain(disconnectAll: true)
    }

    func testLastBackgroundWithoutTimeCancelsBothQueuesBeforeTheFolderDrains() async throws {
        try await checkFileStopsBeforeFolderDrain(disconnectAll: false)
    }

    private func checkFileStopsBeforeFolderDrain(disconnectAll: Bool) async throws {
        let queue = FolderQueueFixture(), browser = FolderTransferBrowser(), installer = DisconnectKeyInstaller()
        let model = try window(queue, browser: browser, installer: installer)
        try await connect(model, to: server)
        await model.load()
        grantShortTime(model)
        let downloads = try XCTUnwrap(model.downloads), transfers = try XCTUnwrap(model.transfers)
        let id = UUID()
        queue.activate(id, on: server)
        queue.holdStop = true
        defer { queue.finishStop() }
        await browser.hold("/srv/one")
        await browser.hold("upload")
        model.enqueueDownload(profile: server, entry: download("one"))
        model.enqueueDownload(profile: server, entry: download("two"))
        await model.enqueueUploads(try [file("upload"), file("later")], to: server, directory: "/srv")
        try await waitUntil("an active file in each queue") { await browser.startedFiles.count == 2 }
        if !disconnectAll {
            model.backgroundDownloads.finish(success: false)
            model.backgroundTransfers.finish(success: false)
        }
        let close = Task {
            if disconnectAll { await model.disconnectAndGoHome() }
            else { await model.background() }
        }
        try await waitUntil("both file cancellations and browser close before folder drain") {
            let cancelled = await browser.cancelledFiles
            let closed = await installer.cancellations
            return cancelled == ["/srv/one", "upload"] && closed > 0 && queue.interrupted == [id]
        }
        try await waitUntil("the window to stop waiting for the provider") { !model.isDisconnecting }
        XCTAssertFalse(model.canStartFolderTransfer(on: server))
        XCTAssertEqual(queue.activeID, id)
        XCTAssertEqual(downloads.items.count, 2)
        XCTAssertEqual(transfers.items.count, 2)
        XCTAssertTrue(downloads.items.allSatisfy { $0.state == .interrupted })
        XCTAssertTrue(transfers.items.allSatisfy { $0.state == .interrupted })
        let started = await browser.startedFiles
        XCTAssertEqual(started.count, 2)
        XCTAssertFalse(model.backgroundDownloads.canContinue)
        XCTAssertFalse(model.backgroundTransfers.canContinue)
        queue.finishStop()
        await close.value
        // Only Disconnect waits for the worker. Leaving the foreground just tells it to stop.
        if !disconnectAll { try await waitUntil("the stopped folder to drain") { queue.activeID == nil } }
        XCTAssertNil(queue.activeID)
        XCTAssertFalse(model.isDisconnecting)
    }

    func testDisconnectLeavesTheWindowUsableWhileAProviderHoldsTheFolder() async throws {
        let store = EncryptedKeyFixture.makeStore(), queue = FolderQueueFixture()
        let key = try await EncryptedKeyFixture.importKey(into: store)
        let otherKey = try await EncryptedKeyFixture.importKey(into: store)
        let model = try window(queue, identities: store)
        var profile = server
        profile.identityID = key.id
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: otherKey.id)
        try await connect(model, to: profile)
        let id = UUID()
        queue.activate(id, on: profile)
        queue.holdStop = true
        defer { queue.finishStop() }
        try await EncryptedKeyFixture.unlock(key, in: store)
        let earlier = model.folderTransferTarget(profile)
        let closing = Task.immediate { await model.disconnect(profile) }
        try await waitUntil("the window to be usable while the provider holds the folder") {
            !model.isDisconnecting && queue.interrupted == [id]
        }
        XCTAssertEqual(queue.activeID, id)
        XCTAssertNil(model.connectionStates[profile.id])
        let kept = try await EncryptedKeyFixture.isUnlocked(key, in: store)
        XCTAssertFalse(kept)
        XCTAssertFalse(model.canStartFolderTransfer(on: profile))

        // A host can be added and the same server opened again straight away.
        let added = await model.saveConnection(other)
        XCTAssertTrue(added)
        for identity in [key, otherKey] { try await EncryptedKeyFixture.unlock(identity, in: store) }
        model.didListFolder(on: profile, generation: model.listingGeneration(profile.id))
        XCTAssertEqual(model.connectionStates[profile.id], "Connected")
        for connection in [profile, other] { XCTAssertFalse(model.canStartFolderTransfer(on: connection)) }
        await model.startFolderTransfer(.download(folder), to: model.folderTransferTarget(profile))
        XCTAssertTrue(model.errorMessage?.contains("still running or stopping") == true)
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertEqual(queue.activeID, id)

        queue.finishStop()
        await closing.value
        XCTAssertNil(queue.activeID)
        XCTAssertEqual(model.connectionStates[profile.id], "Connected")
        let reconnected = try await EncryptedKeyFixture.isUnlocked(key, in: store)
        let unused = try await EncryptedKeyFixture.isUnlocked(otherKey, in: store)
        XCTAssertTrue(reconnected, "The late drain must not lock a key the new session uses")
        XCTAssertFalse(unused)
        await model.startFolderTransfer(.download(folder), to: earlier)
        XCTAssertTrue(queue.requests.isEmpty, "A selection from before Disconnect stays invalid")
        await model.startFolderTransfer(.download(folder), to: model.folderTransferTarget(profile))
        XCTAssertEqual(queue.requests.count, 1)
    }

    func testRouteChangesWaitForAFolderStillDrainingAfterDisconnect() async throws {
        for editing in [true, false] {
            let queue = FolderQueueFixture(), model = try window(queue), id = UUID()
            let trusted = try await connect(model, to: server)
            queue.activate(id, on: server)
            queue.holdStop = true
            defer { queue.finishStop() }
            let closing = Task.immediate { await model.disconnectAndGoHome() }
            try await waitUntil("the window to be usable before the folder drains") {
                !model.isDisconnecting && queue.interrupted == [id]
            }
            await model.removeConnection(server, removingDownloads: true)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertEqual(queue.interrupted, [id])
            var edited = server
            edited.username = "edited"
            var finished = false
            let changing = Task.immediate {
                if editing {
                    let saved = await model.saveConnection(edited)
                    XCTAssertTrue(saved)
                } else { await model.resetTrust(for: server) }
                finished = true
            }
            try await waitUntil("the change to join the stop") { queue.interrupted == [id, id] }
            let before = await model.metadataStore.snapshot()
            let keys = await model.trust.trustedKeys(for: server)
            XCTAssertEqual(before.connections, [server])
            XCTAssertEqual(keys, trusted)
            XCTAssertFalse(finished)
            XCTAssertEqual(queue.activeID, id)
            queue.finishStop()
            await changing.value
            await closing.value
            XCTAssertNil(queue.activeID)
            XCTAssertTrue(queue.removed.isEmpty)
            let after = await model.metadataStore.snapshot()
            let remaining = await model.trust.trustedKeys(for: server)
            XCTAssertEqual(after.connections, [editing ? edited : server])
            XCTAssertEqual(remaining, editing ? trusted : nil)
        }
    }

    func testAHostTrustedAgainConnectsWhileAnotherServersFolderDrains() async throws {
        let queue = FolderQueueFixture(), model = try window(queue), id = UUID()
        try await connect(model, to: server)
        let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: UUID())
        let added = await model.saveConnection(other)
        XCTAssertTrue(added)
        queue.activate(id, on: other)
        await model.resetTrust(for: server)
        XCTAssertTrue(queue.interrupted.isEmpty)
        XCTAssertTrue(model.foldersAwaitingListing.contains(server.id))
        queue.holdStop = true
        defer { queue.finishStop() }
        let closing = Task.immediate { await model.disconnectAndGoHome() }
        try await waitUntil("the window to be usable before the folder drains") {
            !model.isDisconnecting && queue.interrupted == [id]
        }
        let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        try await model.trust.trustUnknown(endpoint: .destination(of: server), key: HostKeyDetails(publicKey: key))
        model.didListFolder(on: server, generation: model.listingGeneration(server.id))
        XCTAssertEqual(model.connectionStates[server.id], "Connected")
        XCTAssertFalse(model.foldersAwaitingListing.contains(server.id))
        XCTAssertFalse(model.canStartFolderTransfer(on: server))
        queue.finishStop()
        await closing.value
        XCTAssertTrue(model.canStartFolderTransfer(on: server))
    }

    func testDisconnectKeepsTheWindowBusyUntilBrowsingHasClosed() async throws {
        let queue = FolderQueueFixture(), browser = NestedDisconnectService(), id = UUID()
        let model = try AppModel(directory: temporaryURL(), fileService: browser, publicKeyInstaller: DisconnectKeyInstaller(),
                                 folderSession: queue.session())
        try await connect(model, to: server)
        queue.activate(id, on: server)
        let closing = Task.immediate { await model.disconnectAndGoHome() }
        try await waitUntil("the folder to drain while browsing is still closing") {
            let held = await browser.closing()
            return held && queue.activeID == nil
        }
        XCTAssertTrue(model.isDisconnecting)
        XCTAssertFalse(model.canStartFolderTransfer(on: server))
        await browser.finishClose()
        await closing.value
        XCTAssertEqual(queue.interrupted, [id])
        XCTAssertFalse(model.isDisconnecting)
        XCTAssertTrue(model.canStartFolderTransfer(on: server))
    }

    func testForegroundBelongsToTheLibraryAndTheLastDepartureKeepsTheSlotUntilDrain() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let first = try window(queue, directory: directory), other = try window(queue, directory: directory)
        let background = try window(queue, directory: directory, foreground: false)
        let id = UUID()
        queue.activate(id, on: server)
        queue.arrival = (server.id, RemotePathKey("/srv/Cafe\u{301}"))
        for model in [first, other] {
            XCTAssertEqual(model.folderArrivalCount(server.id, path: "/srv/Cafe\u{301}"), 1)
            XCTAssertEqual(model.folderArrivalCount(server.id, path: "/srv/Caf\u{E9}"), 0)
            XCTAssertEqual(model.folderArrivalCount(UUID(), path: "/srv/Cafe\u{301}"), 0)
            XCTAssertTrue(TransferStatusButton.isShown(model, whenListed: false))
        }
        XCTAssertFalse(background.isForeground)
        await first.background()
        XCTAssertTrue(queue.isForeground)
        XCTAssertEqual(queue.activeID, id)
        XCTAssertTrue(queue.interrupted.isEmpty)
        queue.holdStop = true
        defer { queue.finishStop() }
        let leaving = Task { await other.background() }
        try await waitUntil("the last foreground scene to stop the folder") { !queue.interrupted.isEmpty }
        XCTAssertFalse(queue.isForeground)
        XCTAssertEqual(queue.activeID, id, "Still draining")
        first.sceneBecameActive()
        queue.finishStop()
        await leaving.value
        try await waitUntil("the held worker to release its slot") { queue.activeID == nil }
        XCTAssertTrue(queue.isForeground)
        XCTAssertEqual(queue.interrupted, [id])
        XCTAssertNil(queue.activeID)
        XCTAssertTrue(queue.requests.isEmpty, "Returning to the foreground must not restart work")
        XCTAssertTrue(first.isForeground)
        XCTAssertFalse(other.isForeground)
        XCTAssertFalse(background.isForeground)
    }

    func testAnotherWindowArrivingBeforeTheCloseTaskRunsStillDrainsThePreviousJob() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL(), relay = ScenePhaseRelay()
        let first = try window(queue, directory: directory), second = try window(queue, directory: directory, foreground: false)
        let id = UUID()
        queue.activate(id, on: server)
        let leaving = relay.changed(to: .background, model: first)
        XCTAssertFalse(queue.isForeground)
        second.sceneBecameActive()
        XCTAssertTrue(queue.isForeground)
        await leaving?.value
        try await waitUntil("the interrupted folder to drain") { queue.activeID == nil }
        XCTAssertTrue(queue.isForeground)
        XCTAssertEqual(queue.interrupted, [id])
        XCTAssertNil(queue.activeID)
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertTrue(second.isForeground)
        XCTAssertFalse(first.isForeground)
    }

    func testLoadingWindowCannotHideTheLastDepartureByReturningBeforeAttachment() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let first = try window(queue, directory: directory)
        let firstRelay = ScenePhaseRelay(), relay = ScenePhaseRelay()
        let id = UUID()
        queue.activate(id, on: server)
        queue.holdStop = true
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish(); queue.finishStop() }
        relay.changed(to: .active, model: nil)
        let second = try window(queue, directory: directory, foreground: relay.latestPhase == .active)
        let loading = Task.immediate {
            relay.loadingModel = second
            for await _ in gate.stream {}
            await second.load()
            await relay.attach(second, fallbackPhase: .background)?.value
        }
        XCTAssertTrue(relay.loadingModel === second)
        XCTAssertEqual(queue.scenes.count, 2)
        let secondClose = try XCTUnwrap(relay.changed(to: .background, model: nil))
        XCTAssertFalse(second.isForeground)
        XCTAssertTrue(queue.isForeground, "The first window still owns the running transfer")
        XCTAssertEqual(queue.activeItem?.state, .running)
        let firstClose = try XCTUnwrap(firstRelay.changed(to: .background, model: first))
        XCTAssertFalse(queue.isForeground)
        XCTAssertEqual(queue.activeItem?.state, .interrupted, "The stop must be recorded before another scene can arrive")
        let returned = try XCTUnwrap(relay.changed(to: .active, model: nil))
        var finished = false
        let closes = Task { await firstClose.value; await secondClose.value; await returned.value; finished = true }
        try await waitUntil("both closes and the return while loading is suspended") {
            finished && queue.interrupted == [id]
        }
        await closes.value
        XCTAssertTrue(second.isForeground)
        XCTAssertEqual(second.sessionRevision, 1)
        XCTAssertTrue(queue.isForeground)
        XCTAssertEqual(queue.activeID, id)
        XCTAssertNil(second.downloads)
        gate.continuation.finish()
        await loading.value
        XCTAssertNil(relay.loadingModel)
        XCTAssertEqual(second.sessionRevision, 1, "Attachment must not repeat a return already handled by the relay")
        XCTAssertTrue(second.downloads?.isForeground == true)
        XCTAssertEqual(queue.activeID, id)
        XCTAssertEqual(queue.activeItem?.state, .interrupted)
        queue.finishStop()
        try await waitUntil("the interrupted job to drain after attachment") { queue.activeID == nil }
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertEqual(queue.interrupted, [id])
        XCTAssertEqual(queue.scenes.count, 1)
        XCTAssertTrue(second.isForeground)
        XCTAssertFalse(first.isForeground)
    }

    func testTemporaryInactivityAtAttachmentKeepsTheLastActiveWindowAndRunningFolder() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        let first = try window(queue, directory: directory), firstRelay = ScenePhaseRelay()
        let id = UUID(), relay = ScenePhaseRelay()
        queue.activate(id, on: server)
        relay.changed(to: .inactive, model: nil)
        let second = try window(queue, directory: directory, foreground: relay.latestPhase == .active)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let loading = Task.immediate {
            relay.loadingModel = second
            for await _ in gate.stream {}
            await second.load()
            await relay.attach(second, fallbackPhase: .active)?.value
        }
        XCTAssertFalse(second.isForeground)
        XCTAssertEqual(queue.scenes.count, 1)
        let activated = try XCTUnwrap(relay.changed(to: .active, model: nil))
        await activated.value
        XCTAssertEqual(queue.scenes.count, 2)
        let revision = second.sessionRevision
        XCTAssertEqual(revision, 1)
        await firstRelay.changed(to: .background, model: first)?.value
        XCTAssertEqual(queue.scenes.count, 1)
        XCTAssertEqual(queue.activeItem?.state, .running)

        // Control Centre covers the only foreground scene as loading finishes.
        XCTAssertNil(relay.changed(to: .inactive, model: nil))
        XCTAssertTrue(second.isForeground)
        gate.continuation.finish()
        await loading.value
        XCTAssertNil(relay.loadingModel)
        XCTAssertTrue(second.isForeground)
        XCTAssertTrue(second.downloads?.isForeground == true)
        XCTAssertTrue(second.transfers?.isForeground == true)
        XCTAssertEqual(queue.scenes.count, 1)
        XCTAssertEqual(queue.activeItem?.state, .running)
        await relay.changed(to: .active, model: second)?.value
        XCTAssertEqual(second.sessionRevision, revision)
        XCTAssertEqual(queue.activeID, id)
        XCTAssertEqual(queue.activeItem?.state, .running)
        XCTAssertTrue(queue.interrupted.isEmpty)
        XCTAssertTrue(queue.requests.isEmpty)
        XCTAssertFalse(first.isForeground)

        let close = try XCTUnwrap(relay.changed(to: .background, model: second))
        XCTAssertFalse(queue.isForeground)
        XCTAssertEqual(queue.activeItem?.state, .interrupted)
        await close.value
        try await waitUntil("the genuine last departure to interrupt the job") { queue.activeID == nil }
        XCTAssertEqual(queue.interrupted, [id])
        XCTAssertFalse(second.isForeground)
    }

    func testInactiveAttachmentDoesNotActivateANewOrBackgroundedWindow() async throws {
        let queue = FolderQueueFixture(), first = ScenePhaseRelay(), directory = temporaryURL()
        let initial = try window(queue, directory: directory)
        XCTAssertNil(first.attach(initial, fallbackPhase: .inactive))
        XCTAssertFalse(initial.isForeground)
        XCTAssertFalse(queue.isForeground)

        let relay = ScenePhaseRelay(), installer = DisconnectKeyInstaller()
        let leaving = try window(queue, directory: directory, installer: installer)
        relay.loadingModel = leaving
        let close = try XCTUnwrap(relay.changed(to: .background, model: nil))
        XCTAssertNil(relay.changed(to: .inactive, model: nil))
        await leaving.load()
        await relay.attach(leaving, fallbackPhase: .active)?.value
        await close.value
        XCTAssertFalse(leaving.isForeground)
        XCTAssertFalse(queue.isForeground)
        XCTAssertEqual(leaving.downloads?.isForeground, false)
        XCTAssertEqual(leaving.transfers?.isForeground, false)
        XCTAssertEqual(leaving.sessionRevision, 0)
        let closes = await installer.cancellations
        XCTAssertEqual(closes, 1)
        XCTAssertFalse(initial.isForeground)
    }

    func testLoadingModelHonoursInitialPhasesAndClosesOnlyOnceOnBackground() async throws {
        let cases: [(ScenePhase, ScenePhase?)] = [
            (.active, nil), (.inactive, nil), (.background, nil), (.active, .background), (.inactive, .active)
        ]
        for (initial, change) in cases {
            let relay = ScenePhaseRelay(), queue = FolderQueueFixture(), installer = DisconnectKeyInstaller()
            XCTAssertNil(relay.changed(to: initial, model: nil))
            let model = try window(queue, foreground: relay.latestPhase == .active, installer: installer)
            relay.loadingModel = model
            XCTAssertEqual(model.isForeground, initial == .active)
            XCTAssertEqual(queue.isForeground, initial == .active)
            let forwarded = change.flatMap { relay.changed(to: $0, model: nil) }
            await model.load()
            let attached = relay.attach(model, fallbackPhase: initial)
            await forwarded?.value
            await attached?.value
            let final = change ?? initial
            XCTAssertNil(relay.loadingModel)
            XCTAssertEqual(model.isForeground, final == .active)
            XCTAssertEqual(queue.isForeground, final == .active)
            XCTAssertEqual(model.downloads?.isForeground, final == .active)
            XCTAssertEqual(model.transfers?.isForeground, final == .active)
            let closes = await installer.cancellations
            XCTAssertEqual(closes, final == .background ? 1 : 0)
            XCTAssertEqual(model.sessionRevision, initial == .inactive && final == .active ? 1 : 0)
        }
    }

    func testLastBackgroundLocksInterruptedFolderKeysWhenAnotherWindowArrivesBeforeClose() async throws {
        for connected in [false, true] {
            let store = EncryptedKeyFixture.makeStore(), queue = FolderQueueFixture(), directory = temporaryURL()
            let key = try await EncryptedKeyFixture.importKey(into: store)
            let hop = try await EncryptedKeyFixture.importKey(into: store)
            let first = try window(queue, directory: directory, identities: store)
            let second = try window(queue, directory: directory, foreground: false, identities: store)
            var profile = server
            profile.identityID = key.id
            profile.jumpHost = .init(host: "jump.invalid", username: "hop", identityID: hop.id)
            let other = ConnectionProfile(name: "Other", host: "other.invalid", username: "reader", identityID: key.id)
            first.metadata.connections = [profile, other]
            first.metadata.identities = [key, hop]
            second.metadata = first.metadata
            first.markConnected(profile.id)
            let id = UUID(), relay = ScenePhaseRelay()
            queue.items = [FolderTransfer(id: id, profile: profile, name: "Notes", remotePath: folder.path,
                                          direction: .upload, state: .preparing)]
            queue.activeID = id
            queue.holdStop = true
            defer { queue.finishStop() }
            for identity in [key, hop] { try await EncryptedKeyFixture.unlock(identity, in: store) }

            let leaving = try XCTUnwrap(relay.changed(to: .background, model: first))
            XCTAssertFalse(queue.isForeground)
            XCTAssertEqual(queue.activeItem?.state, .interrupted)
            second.sceneBecameActive()
            if connected { second.markConnected(other.id) }
            var closed = false
            let waitForClose = Task { await leaving.value; closed = true }
            try await waitUntil("background close while the interrupted upload is still draining") {
                closed && queue.interrupted == [id]
            }
            await waitForClose.value
            XCTAssertEqual(queue.activeID, id)
            for draining in [true, false] {
                if !draining {
                    queue.finishStop()
                    try await waitUntil("the provider to release the folder slot") { queue.activeID == nil }
                }
                let destinationUnlocked = try await EncryptedKeyFixture.isUnlocked(key, in: store)
                let jumpUnlocked = try await EncryptedKeyFixture.isUnlocked(hop, in: store)
                XCTAssertEqual(destinationUnlocked, connected, "Only a genuine sibling session retains the destination key")
                XCTAssertFalse(jumpUnlocked, "The interrupted transfer cannot retain the jump key")
            }
            XCTAssertTrue(queue.requests.isEmpty)
            XCTAssertFalse(first.isForeground)
            XCTAssertTrue(second.isForeground)
        }
    }

    func testDiscardWithoutBackgroundAndDemoReleaseOnlyTheirOwnScene() async throws {
        let queue = FolderQueueFixture(), directory = temporaryURL()
        var windowToDiscard: AppModel? = try window(queue, directory: directory)
        weak var discarded = windowToDiscard
        let remaining = try window(queue, directory: directory)
        let id = UUID()
        queue.activate(id, on: server)
        windowToDiscard = nil
        try await waitUntil("discarded scene released") { discarded == nil && queue.scenes.count == 1 }
        XCTAssertEqual(queue.activeID, id)
        await remaining.setDemo(true)
        XCTAssertTrue(queue.scenes.isEmpty)
        XCTAssertEqual(queue.interrupted, [id])
        XCTAssertNil(queue.activeID)
    }
}
#endif
