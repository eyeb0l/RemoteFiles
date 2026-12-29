import XCTest
import NIOSSH
import Citadel
@testable import RemoteFilesCore

/// Opt-in physical-iPhone acceptance: cancellation, outages on the phone's own socket, and a one-channel server,
/// against disposable OpenSSH daemons reached over the phone's real network. Faults are applied on the server to the
/// fixture's port alone, through a key whose forced command allows nothing else. See README.md. Kept outside the
/// default target; it is copied into the hosted test target of a snapshot and configured with `TEST_RUNNER_` variables.
final class DeviceChannelAcceptanceTests: XCTestCase {
    private struct Environment {
        let host: String, port: Int, oneChannelPort: Int, controlPort: Int, user: String
        let root: String, searchRoot: String, clientKey: String, controlKey: String, hostKey: String, manifest: String
        /// The server search helper needs Linux procfs. A macOS fixture (scripts/device-lab.py) sets DEVICE_SERVER_HELPER=0,
        /// and the search is then expected to run, and be cancelled, over plain SFTP.
        let serverHelper: Bool
        static func load() throws -> Environment {
            let env = ProcessInfo.processInfo.environment
            func value(_ name: String) throws -> String { try XCTUnwrap(env["DEVICE_" + name], "Set TEST_RUNNER_DEVICE_\(name)") }
            return try Environment(host: value("HOST"), port: XCTUnwrap(Int(value("PORT"))), oneChannelPort: XCTUnwrap(Int(value("ONE_CHANNEL_PORT"))),
                                   controlPort: XCTUnwrap(Int(value("CONTROL_PORT"))), user: value("USER"), root: value("ROOT"),
                                   searchRoot: value("SEARCH_ROOT"), clientKey: value("CLIENT_KEY"), controlKey: value("CONTROL_KEY"),
                                   hostKey: value("HOST_KEY"), manifest: value("MANIFEST"), serverHelper: env["DEVICE_SERVER_HELPER"] != "0")
        }
    }

    private var environment: Environment!
    private var state: URL!
    private var control: SSHClient?

    override func setUp() async throws {
        environment = try Environment.load()
        state = FileManager.default.temporaryDirectory.appendingPathComponent("device-acceptance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try await fault(environment.port, "clear")
        try await fault(environment.oneChannelPort, "clear")
        let state = state!
        addTeardownBlock { [self] in
            try? await fault(environment.port, "clear")
            try? await fault(environment.oneChannelPort, "clear")
            try? await control?.close()
            try? FileManager.default.removeItem(at: state)
        }
    }

    /// Cancelling a download, a folder save and a server search on the phone returns promptly, publishes nothing
    /// and leaves the authenticated connection browsing and searching.
    func testCancellationOnThePhone() async throws {
        try await fault(environment.port, "shape 0ms 0ms 0% 8mbit")
        let connection = try await fixture(environment.port).connect(for: self), service = connection.service, profile = connection.profile
        _ = try await service.listDirectory(profile: profile, path: environment.root)

        let download = try await connection.startDownload(to: state.appendingPathComponent("cancelled.bin"), until: 1 << 20)
        var cancelled = ContinuousClock.now
        download.cancel()
        let downloadResult = await download.result
        let downloadEnded = cancelled.duration(to: .now)
        XCTAssertTrue(Self.isCancellation(downloadResult), "\(downloadResult)")

        let store = try OfflineFileStore(directory: state.appendingPathComponent("offline"))
        addTeardownBlock { await store.cancelAndDrain() }
        let save = try await connection.startSave(in: store)
        cancelled = .now
        save.cancel()
        let saveResult = await save.result
        let saveEnded = cancelled.duration(to: .now)
        XCTAssertTrue(Self.isCancellation(saveResult), "\(saveResult)")
        await store.cancelAndDrain()
        let pins = await store.snapshot()
        XCTAssertTrue(pins.isEmpty, "A cancelled save publishes no partial copy")

        try await fault(environment.port, "clear")
        let readsBefore = await service.metrics().readRequests
        let search = Task { [environment] in
            for try await _ in RemoteFolderSearch.contents(matching: "needle", below: environment!.searchRoot + "/large", profile: profile,
                                                            service: service, includeHidden: false) { }
            try Task.checkCancellation()
        }
        while await service.metrics().serverSearchAttempts == 0 { try await Task.sleep(for: .milliseconds(5)) }
        if environment.serverHelper {
            try await Task.sleep(for: .milliseconds(150))
        } else {
            // No helper: cancel once the SFTP content walk is reading files, not while it is still deciding.
            try await waitUntil { await service.metrics().readRequests > readsBefore }
        }
        cancelled = .now
        search.cancel()
        let searchResult = await search.result
        let searchEnded = cancelled.duration(to: .now)
        XCTAssertTrue(Self.isCancellation(searchResult), "\(searchResult)")

        let listing = try await service.listDirectory(profile: profile, path: environment.root + "/tree")
        XCTAssertEqual(listing.entries.count, 4)
        var names: [String] = []
        for try await update in RemoteFolderSearch.names(matching: "needle", below: environment.root, profile: profile, service: service, includeHidden: false) {
            names += update.matches.map(\.name)
        }
        XCTAssertEqual(names, ["needle.txt"])
        let metrics = await service.metrics()
        print("DEVICE_CANCEL download=\(downloadEnded) save=\(saveEnded) search=\(searchEnded) helper=\(metrics.serverSearchOperations) connections=\(metrics.connections)")
        for ended in [downloadEnded, saveEnded, searchEnded] { XCTAssertLessThan(ended, .seconds(3)) }
        if environment.serverHelper {
            XCTAssertGreaterThanOrEqual(metrics.serverSearchOperations, 1, "The helper still runs after a cancelled search")
        } else {
            XCTAssertEqual(metrics.serverSearchOperations, 0, "This fixture was declared to have no search helper")
        }
        XCTAssertEqual(metrics.connections, 1)
    }

    /// The phone's own socket loses the server mid-download: the transfer ends at its idle limit, then resumes
    /// from the kept bytes; a short outage is ridden out; cancelling during an outage returns after the close grace.
    func testOutagesOnThePhonesSocket() async throws {
        try await fault(environment.port, "shape 0ms 0ms 0% 6mbit")
        let connection = try await fixture(environment.port).connect(for: self), service = connection.service, profile = connection.profile
        let resumed = try await connection.checkDownloadResumesAfterAnOutage()

        // Production allowances from here: these must succeed or end by cancellation.
        await service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(5))
        try await connection.checkDownloadRidesOutABriefOutage()

        let stuck = try await connection.startDownload(to: state.appendingPathComponent("stuck.bin"))
        try await fault(environment.port, "blackhole")
        try await Task.sleep(for: .seconds(2))
        let cancelled = ContinuousClock.now
        stuck.cancel()
        let stuckResult = await stuck.result
        let cancelEnded = cancelled.duration(to: .now)
        XCTAssertTrue(Self.isCancellation(stuckResult), "\(stuckResult)")
        XCTAssertLessThan(cancelEnded, .seconds(5 + 5), "The close grace, with room for a loaded phone")
        try await fault(environment.port, "clear")
        let listing = try await service.listDirectory(profile: profile, path: environment.root + "/tree")
        XCTAssertEqual(listing.entries.count, 4)
        let metrics = await service.metrics()
        print("DEVICE_OUTAGE idle=\(resumed.ended) resumedFrom=\(resumed.resumedFrom) cancelDuringOutage=\(cancelEnded) connections=\(metrics.connections)")
    }

    /// The phone's network changes without a word: open connections go silent and new ones work. One tap must succeed,
    /// by itself, on a new connection; the next is ordinary; and a slow link must keep its connection.
    func testASilentConnectionIsReplacedOnThePhone() async throws {
        guard !environment.serverHelper else { throw XCTSkip("Only the lab's proxy can forget connections (scripts/device-lab.py)") }
        var taps: [Duration] = []
        for round in 1...5 {
            let connection = try await fixture(environment.port).connect(for: self), service = connection.service, profile = connection.profile
            _ = try await service.listDirectory(profile: profile, path: environment.root)
            try await fault(environment.port, "forget")
            let tapped = ContinuousClock.now
            let listing = try await service.listDirectory(profile: profile, path: environment.root + "/tree")
            taps.append(tapped.duration(to: .now))
            XCTAssertEqual(listing.entries.count, 4)
            _ = try await service.listDirectory(profile: profile, path: environment.root)
            let connections = await service.metrics().connections
            XCTAssertEqual(connections, 2, "Round \(round)")
            await service.disconnect()
        }
        XCTAssertLessThan(try XCTUnwrap(taps.max()), .seconds(12), "Well inside the 15-second deadline")
        let slow = try await fixture(environment.port).connect(for: self)
        _ = try await slow.service.listDirectory(profile: slow.profile, path: environment.root)
        try await fault(environment.port, "shape 3000ms 0ms 0% none")
        _ = try await slow.service.listDirectory(profile: slow.profile, path: environment.root + "/tree")
        let kept = await slow.service.metrics().connections
        XCTAssertEqual(kept, 1, "Three seconds a round trip is slow, not dead")
        print("DEVICE_SILENT taps=\(taps)")
    }

    /// A server allowing one session channel: search before browsing, browsing during a folder save, a download, and
    /// cancelling a save that borrowed browsing's channel, all on one connection from the phone.
    func testOneChannelServerOnThePhone() async throws {
        try await fault(environment.oneChannelPort, "shape 0ms 0ms 0% 20mbit")
        let connection = try await fixture(environment.oneChannelPort).connect(for: self), service = connection.service, profile = connection.profile
        var found: [String] = []
        for try await update in RemoteFolderSearch.names(matching: "file-11", below: environment.root + "/tree", profile: profile,
                                                         service: service, includeHidden: false) {
            found += update.matches.map(\.name)
        }
        XCTAssertEqual(found.count, 4)
        let tree = try await service.listDirectory(profile: profile, path: environment.root + "/tree").path
        _ = try await service.listDirectoryForWalk(profile: profile, path: tree)
        let store = try OfflineFileStore(directory: state.appendingPathComponent("one-channel"))
        addTeardownBlock { await store.cancelAndDrain() }
        let saving = Task { try await store.pinFolder(profile: profile, path: tree, service: service) }
        try await waitUntil { await service.metrics().foregroundLoans > 0 }
        let browsed = ContinuousClock.now
        let listing = try await service.listDirectory(profile: profile, path: tree + "/folder 3")
        let browseWaited = browsed.duration(to: .now)
        XCTAssertEqual(listing.entries.count, 12)
        let folder = try await saving.value
        let loans = await service.metrics().foregroundLoans
        XCTAssertGreaterThanOrEqual(loans, 2, "The save gave the channel back for browsing, then borrowed it again")
        try await connection.assertComplete(folder, in: store)
        _ = try await service.listDirectory(profile: profile, path: tree)
        let destination = state.appendingPathComponent("one-channel.bin")
        _ = try await service.downloadSnapshotFile(profile: profile, path: environment.root + "/big.bin", canonicalRoot: environment.root,
                                                   destination: destination, limit: 16 << 20, progress: { _ in })
        try connection.fixture.assertIntact(destination, "big.bin")

        let cancelStore = try OfflineFileStore(directory: state.appendingPathComponent("one-channel-cancelled"))
        addTeardownBlock { await cancelStore.cancelAndDrain() }
        let before = await service.metrics().foregroundLoans
        let cancelling = Task { try await cancelStore.pinFolder(profile: profile, path: tree, service: service) }
        try await waitUntil { await service.metrics().foregroundLoans > before }
        let cancelled = ContinuousClock.now
        cancelling.cancel()
        let result = await cancelling.result
        let cancelEnded = cancelled.duration(to: .now)
        XCTAssertTrue(Self.isCancellation(result), "\(result)")
        await cancelStore.cancelAndDrain()
        let pins = await cancelStore.snapshot()
        XCTAssertTrue(pins.isEmpty)
        let after = try await service.listDirectory(profile: profile, path: tree + "/folder 1")
        XCTAssertEqual(after.entries.count, 12)
        let metrics = await service.metrics()
        print("DEVICE_ONE_CHANNEL loans=\(metrics.foregroundLoans) browseWaited=\(browseWaited) cancel=\(cancelEnded) connections=\(metrics.connections)")
        XCTAssertLessThan(cancelEnded, .seconds(3))
        XCTAssertEqual(metrics.connections, 1)
    }

    // MARK: - Fixture

    private func fixture(_ port: Int) -> FaultFixture {
        FaultFixture(host: environment.host, port: port, user: environment.user, root: environment.root,
                     clientKey: environment.clientKey, hostKey: environment.hostKey, manifest: environment.manifest,
                     state: state, fault: { try await self.fault(port, $0) })
    }

    /// The control daemon runs only a gate script that accepts these fault actions for the fixture ports.
    private func fault(_ port: Int, _ action: String) async throws {
        if control == nil || control?.isConnected != true {
            let identities = IdentityStore(secretStore: FixtureIdentitySecrets())
            let key = try await identities.unlock(try await identities.importKey(name: "Fault control", openSSH: environment.controlKey))
            let trust = try HostTrustStore(fileURL: state.appendingPathComponent("control-trust.json"))
            let endpoint = HostEndpoint(host: environment.host, port: environment.controlPort)
            try await trust.trustUnknown(endpoint: endpoint, key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: environment.hostKey)))
            control = try await SSHClient.connect(to: SSHClientSettings(host: environment.host, port: environment.controlPort,
                authenticationMethod: { key.authentication(username: self.environment.user) },
                hostKeyValidator: .custom(TrustValidator(store: trust, endpoint: endpoint))))
        }
        _ = try await SFTPRemoteFileService.executeSearchCommand(client: try XCTUnwrap(control), command: "\(port) \(action)", timeout: 20)
    }

    private static func isCancellation<T>(_ result: Result<T, Error>) -> Bool {
        if case .failure(let error) = result { return error is CancellationError }
        return false
    }
}
