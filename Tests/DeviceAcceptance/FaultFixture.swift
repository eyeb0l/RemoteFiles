import Crypto
import NIOSSH
import os
import XCTest
@testable import RemoteFilesCore

/// The server tree and the outages that the device and network fault suites share. Both are copied into the core
/// test target together with this file.
struct FaultFixture {
    let host: String, port: Int, user: String, root: String
    let clientKey: String, hostKey: String, manifest: String
    /// This test's stores and downloads.
    let state: URL
    /// Applies a fault to `port` alone: `shape DELAY JITTER LOSS RATE|none`, `blackhole`, `restore` or `clear`.
    let fault: (String) async throws -> Void

    func connect(for test: XCTestCase) async throws -> FaultConnection {
        let identities = IdentityStore(secretStore: FixtureIdentitySecrets())
        let identity = try await identities.importKey(name: "Fault fixture", openSSH: clientKey)
        let metadata = try MetadataStore(fileURL: state.appendingPathComponent("metadata-\(port).json"))
        let trust = try HostTrustStore(fileURL: state.appendingPathComponent("trust-\(port).json"))
        try await trust.trustUnknown(endpoint: .init(host: host, port: port),
                                     key: HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: hostKey)))
        let profile = ConnectionProfile(name: "Fault fixture", host: host, port: port, username: user,
                                        identityID: identity.id, startingDirectory: root)
        var saved = AppMetadata(); saved.identities = [identity]; saved.connections = [profile]
        try await metadata.save(saved)
        let service = SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadata, timeoutSeconds: 15)
        test.addTeardownBlock { await service.disconnect() }
        return FaultConnection(fixture: self, service: service, profile: profile)
    }

    /// Checks a downloaded file against the server's manifest, which lists files relative to `root`.
    func assertIntact(_ url: URL, _ relative: String, line: UInt = #line) throws {
        let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(manifest.split(separator: "\n").contains(Substring("\(digest)  ./\(relative)")), relative, line: line)
    }
}

struct FaultConnection {
    let fixture: FaultFixture, service: SFTPRemoteFileService, profile: ConnectionProfile

    /// Starts downloading `big.bin` (8 MiB), and returns once `bytes` have arrived.
    func startDownload(to destination: URL, until bytes: UInt64 = 2 << 20,
                       started: @escaping ManagedDownloadStartHandler = { _, _ in }) async throws -> Task<RemoteEntry, Error> {
        let received = OSAllocatedUnfairLock(initialState: UInt64(0))
        let path = fixture.root + "/big.bin", root = fixture.root
        let transfer = Task { [service, profile] in
            try await service.downloadManagedFile(profile: profile, path: path, allowedRoot: root, destination: destination,
                limit: 16 << 20, resumeVersion: nil, started: started,
                progress: { progress in received.withLock { $0 = progress.receivedBytes } })
        }
        try await waitUntil("the download has not received \(bytes) bytes", within: .seconds(120)) { received.withLock { $0 } >= bytes }
        return transfer
    }

    /// Starts saving `tree` (48 files), and returns once two files have arrived.
    func startSave(in store: OfflineFileStore) async throws -> Task<OfflineFolderPin, Error> {
        let files = OSAllocatedUnfairLock(initialState: 0)
        let path = fixture.root + "/tree"
        let saving = Task { [service, profile] in
            try await store.pinFolder(profile: profile, path: path, service: service,
                                      progress: { progress in files.withLock { $0 = progress.files } })
        }
        try await waitUntil("the save has not received two files", within: .seconds(120)) { files.withLock { $0 } >= 2 }
        return saving
    }

    /// Checks that a save of `tree` holds all 48 files, with every byte.
    func assertComplete(_ folder: OfflineFolderPin, in store: OfflineFileStore, line: UInt = #line) async throws {
        XCTAssertEqual(folder.fileIDs.count, 48, line: line)
        for id in folder.fileIDs {
            let lease = try await store.lease(id)
            try fixture.assertIntact(lease.url, String(lease.pin.path.dropFirst(fixture.root.count + 1)), line: line)
        }
    }

    /// The network disappears mid-download, on a service that has not connected yet. The transfer must end at its idle
    /// limit rather than hang, keep only part of the file, and resume from that on a fresh connection once the
    /// network returns.
    func checkDownloadResumesAfterAnOutage() async throws -> (ended: Duration, resumedFrom: UInt64) {
        // A test of the limit itself, so it may be shorter than production's 60 seconds.
        await service.setTransferTimings(idle: .seconds(10), closeGrace: .seconds(5))
        let destination = fixture.state.appendingPathComponent("resumable.bin")
        let version = OSAllocatedUnfairLock<RemoteFileVersion?>(initialState: nil)
        let transfer = try await startDownload(to: destination) { found, _ in version.withLock { $0 = found } }
        try await fixture.fault("blackhole")
        let outage = ContinuousClock.now
        let result = await transfer.result
        let ended = outage.duration(to: .now)
        switch result {
        case .success: XCTFail("The download finished during the outage")
        case .failure(RemoteFileError.timedOut), .failure(RemoteFileError.connectionEnded): break
        case .failure(let error): XCTFail("\(error)")
        }
        XCTAssertLessThan(ended, .seconds(10 + 5 + 15), "Idle limit plus close grace, with room for a loaded host")
        let partial = try XCTUnwrap(destination.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertGreaterThan(partial, 0)
        XCTAssertLessThan(partial, 8 << 20)
        try await fixture.fault("restore")
        let listing = try await service.listDirectory(profile: profile, path: fixture.root)
        XCTAssertFalse(listing.entries.isEmpty)
        let offset = OSAllocatedUnfairLock(initialState: UInt64(0))
        _ = try await service.downloadManagedFile(profile: profile, path: fixture.root + "/big.bin", allowedRoot: fixture.root,
            destination: destination, limit: 16 << 20, resumeVersion: version.withLock { $0 },
            started: { _, start in offset.withLock { $0 = start } }, progress: { _ in })
        let resumedFrom = offset.withLock { $0 }
        XCTAssertGreaterThan(resumedFrom, 0, "The second attempt continues from the bytes kept")
        try fixture.assertIntact(destination, "big.bin")
        let connections = await service.metrics().connections
        XCTAssertEqual(connections, 2, "The dead connection is replaced once")
        return (ended, resumedFrom)
    }

    /// A few seconds without network, as when walking between access points: TCP retransmits and the transfer
    /// finishes on the same connection.
    func checkDownloadRidesOutABriefOutage() async throws {
        let destination = fixture.state.appendingPathComponent("brief.bin")
        let transfer = try await startDownload(to: destination)
        let connections = await service.metrics().connections
        try await fixture.fault("blackhole")
        try await Task.sleep(for: .seconds(5))
        try await fixture.fault("restore")
        _ = try await transfer.value
        try fixture.assertIntact(destination, "big.bin")
        let after = await service.metrics().connections
        XCTAssertEqual(after, connections)
    }
}
