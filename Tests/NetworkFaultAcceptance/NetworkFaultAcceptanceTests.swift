import XCTest
@testable import RemoteFilesCore

/// Opt-in acceptance over a real network path to a disposable server, with delay, loss, rate limits and outages
/// applied on the server to the fixture's port alone. See README.md for the fixture and the fault script.
/// Kept outside the default target: it needs a provisioned host, and missing configuration fails rather than skips.
final class NetworkFaultAcceptanceTests: XCTestCase {
    private var fixture: FaultFixture!
    private var root: String { fixture.root }

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        func value(_ name: String) throws -> String { try XCTUnwrap(env["NETWORK_FAULT_" + name], "Set NETWORK_FAULT_\(name)") }
        let local = try URL(fileURLWithPath: value("LOCAL")), control = try value("CONTROL")
        func file(_ name: String) throws -> String { try String(contentsOf: local.appendingPathComponent(name), encoding: .utf8) }
        let state = local.appendingPathComponent("state-" + UUID().uuidString)
        fixture = try FaultFixture(host: value("HOST"), port: XCTUnwrap(Int(value("PORT"))), user: value("USER"), root: value("ROOT"),
                                   clientKey: file("client"), hostKey: file("host.pub"), manifest: file("manifest.sha256"),
                                   state: state, fault: { try Self.run(control + " " + $0) })
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try await fixture.fault("clear")
        addTeardownBlock {
            try? Self.run(control + " clear")
            try? FileManager.default.removeItem(at: state)
        }
    }

    /// Delay, jitter and loss on every reply, as on a distant or poor link. Every byte must still arrive intact.
    func testLatencyAndLossKeepEveryByte() async throws {
        try await fixture.fault("shape 150ms 30ms 2% none")
        let connection = try await fixture.connect(for: self), service = connection.service, profile = connection.profile
        var clock = ContinuousClock.now
        let listing = try await service.listDirectory(profile: profile, path: root)
        XCTAssertTrue(listing.entries.contains { $0.name == "big.bin" })
        let listed = clock.duration(to: .now)
        clock = .now
        var found: [String] = []
        for try await update in RemoteFolderSearch.contents(matching: "network needle", below: root, profile: profile,
                                                            service: service, includeHidden: false) {
            found += update.contentMatches.map(\.entry.name)
        }
        XCTAssertEqual(found, ["needle.txt"])
        let searched = clock.duration(to: .now)
        clock = .now
        let destination = fixture.state.appendingPathComponent("big.bin")
        _ = try await connection.startDownload(to: destination, until: 0).value
        try fixture.assertIntact(destination, "big.bin")
        let downloaded = clock.duration(to: .now)
        clock = .now
        try await saveTree(connection, in: newStore())
        let saved = clock.duration(to: .now)
        let metrics = await service.metrics()
        print("NETWORK_LOSSY list=\(listed) search=\(searched) download8MiB=\(downloaded) save48=\(saved) helper=\(metrics.serverSearchOperations) connections=\(metrics.connections)")
        XCTAssertEqual(metrics.connections, 1)
    }

    func testOutageDuringDownloadEndsAtItsIdleDeadlineAndResumes() async throws {
        try await fixture.fault("shape 0ms 0ms 0% 6mbit")
        let outage = try await fixture.connect(for: self).checkDownloadResumesAfterAnOutage()
        print("NETWORK_OUTAGE_DOWNLOAD ended=\(outage.ended) resumedFrom=\(outage.resumedFrom)")
    }

    func testBriefOutageRecoversOnTheSameConnection() async throws {
        try await fixture.fault("shape 0ms 0ms 0% 6mbit")
        try await fixture.connect(for: self).checkDownloadRidesOutABriefOutage()
    }

    /// Browsing during an outage reports a timeout at the production deadline. TCP outlives an outage this short,
    /// so only the stalled channel is replaced: browsing continues on the same authenticated connection.
    func testBrowsingDuringAnOutageTimesOutThenContinues() async throws {
        let connection = try await fixture.connect(for: self), service = connection.service, profile = connection.profile
        _ = try await service.listDirectory(profile: profile, path: root)
        try await fixture.fault("blackhole")
        let outage = ContinuousClock.now
        do {
            _ = try await service.listDirectory(profile: profile, path: root + "/tree")
            XCTFail("Listing succeeded without a network")
        } catch RemoteFileError.timedOut { }
        let ended = outage.duration(to: .now)
        print("NETWORK_OUTAGE_BROWSE ended=\(ended)")
        XCTAssertGreaterThanOrEqual(ended, .seconds(14))
        XCTAssertLessThan(ended, .seconds(15 + 10))
        try await fixture.fault("restore")
        let listing = try await service.listDirectory(profile: profile, path: root + "/tree")
        XCTAssertEqual(listing.entries.count, 4)
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
    }

    /// Cancelling a folder save stalled by an outage returns promptly and publishes nothing; the save succeeds
    /// once the network is back.
    func testCancellingASaveStalledByAnOutagePublishesNothing() async throws {
        try await fixture.fault("shape 0ms 0ms 0% 4mbit")
        let connection = try await fixture.connect(for: self), store = try newStore()
        let saving = try await connection.startSave(in: store)
        try await fixture.fault("blackhole")
        try await Task.sleep(for: .seconds(3))
        let cancelled = ContinuousClock.now
        saving.cancel()
        let result = await saving.result
        let ended = cancelled.duration(to: .now)
        print("NETWORK_OUTAGE_SAVE_CANCEL ended=\(ended) result=\(result)")
        guard case .failure(let error) = result else { return XCTFail("The save finished during the outage") }
        XCTAssertTrue(error is CancellationError, "\(error)")
        XCTAssertLessThan(ended, .seconds(5 + 10), "The close grace, with room for a loaded host")
        await store.cancelAndDrain()
        let pins = await store.snapshot()
        XCTAssertTrue(pins.isEmpty, "A cancelled save publishes no partial copy")
        try await fixture.fault("clear")
        try await saveTree(connection, in: store)
    }

    /// An outage that outlasts a folder save's idle limit fails the save within about a minute, publishing nothing.
    func testOutageDuringAFolderSaveFailsAtItsDeadline() async throws {
        try await fixture.fault("shape 0ms 0ms 0% 4mbit")
        let connection = try await fixture.connect(for: self), store = try newStore()
        let saving = try await connection.startSave(in: store)
        try await fixture.fault("blackhole")
        let outage = ContinuousClock.now
        let result = await saving.result
        let ended = outage.duration(to: .now)
        print("NETWORK_OUTAGE_SAVE ended=\(ended) result=\(result)")
        guard case .failure = result else { return XCTFail("The save finished during the outage") }
        XCTAssertLessThan(ended, .seconds(60 + 5 + 20), "A file's idle limit plus the close grace, with room for a loaded host")
        XCTAssertGreaterThanOrEqual(ended, .seconds(55), "Not before a file has gone a minute without bytes")
        // The store keeps the failed save's slot until its transfers have drained ("busy" until then).
        let draining = ContinuousClock.now
        await store.cancelAndDrain()
        print("NETWORK_OUTAGE_SAVE_DRAIN drained=\(draining.duration(to: .now))")
        let pins = await store.snapshot()
        XCTAssertTrue(pins.isEmpty, "A failed save publishes no partial copy")
        try await fixture.fault("clear")
        try await saveTree(connection, in: store)
    }

    private func newStore() throws -> OfflineFileStore {
        let store = try OfflineFileStore(directory: fixture.state.appendingPathComponent("offline"))
        addTeardownBlock { await store.cancelAndDrain() }
        return store
    }

    private func saveTree(_ connection: FaultConnection, in store: OfflineFileStore) async throws {
        let folder = try await store.pinFolder(profile: connection.profile, path: root + "/tree", service: connection.service)
        try await connection.assertComplete(folder, in: store)
    }

    private static func run(_ command: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw RemoteFileError.unavailable("Fault command failed: \(command)") }
    }
}
