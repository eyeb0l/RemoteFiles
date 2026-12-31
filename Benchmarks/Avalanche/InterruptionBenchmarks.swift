#if os(macOS) && REMOTEFILES_SFTP_BENCHMARK
import Darwin
import Foundation
import NIOSSH
import XCTest
@testable import RemoteFilesCore

/// Each invocation is one process. Only scripts/avalanche_interruption.py supplies
/// the fixture, interrupts the initial process or relay, and launches the retry.
final class InterruptionBenchmarks: XCTestCase {
    private static let count = 10_000

    private struct Request: Decodable {
        enum Fault: String, Decodable { case disconnect, crash }
        let fault: Fault
        let direction: FolderTransfer.Direction
        let retryID: UUID?
        let timeout: Int
        // Only the opted-in retry process receives this exact, nonempty cohort.
        let reviewUpload: [ReviewEntry]?
    }

    private struct ReviewEntry: Codable, Equatable {
        let id: UUID
        let path: String
        let temporaryPath: String
        let size: UInt64
        let canAcceptFinal: Bool

        init(_ entry: FolderUploadReview.Entry) {
            id = entry.id
            path = entry.path
            temporaryPath = entry.temporaryPath
            size = entry.size
            canAcceptFinal = entry.canAcceptFinal
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.size == rhs.size && lhs.canAcceptFinal == rhs.canAcceptFinal &&
                lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.temporaryPath.utf8.elementsEqual(rhs.temporaryPath.utf8)
        }
    }

    // Reimport the launcher's disposable key in memory on each launch. Nothing
    // touches the user's keychain or copies a secret into the saved queue.
    private final class Secrets: IdentitySecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Data] = [:]
        func save(_ data: Data, reference: String) { lock.withLock { values[reference] = data } }
        func load(reference: String) throws -> Data {
            guard let data = lock.withLock({ values[reference] }) else { throw IdentityError.missingSecret }
            return data
        }
        func delete(reference: String) { lock.withLock { values[reference] = nil } }
    }

    private struct Fixture {
        let profile: ConnectionProfile
        let trusted: ServerHostKeys
        let service: MultiHostFileService
        let queue, source, output: URL

        init(_ request: Request) async throws {
            let env = ProcessInfo.processInfo.environment
            guard let root = env["REMOTEFILES_SFTP_FIXTURE"],
                  root.range(of: #"^/private/tmp/remotefiles-openssh\.[a-zA-Z0-9]{6}$"#, options: .regularExpression) != nil,
                  let username = env["REMOTEFILES_SFTP_USER"], username == NSUserName(),
                  let port = Int(env["REMOTEFILES_SFTP_PORT"] ?? ""), (1024...65535).contains(port)
            else { throw Failure("Expected a private loopback fixture") }
            let base = URL(fileURLWithPath: root, isDirectory: true)
            let tree = base.appendingPathComponent("files/avalanche")
            let work = base.appendingPathComponent("client")
            source = tree.appendingPathComponent("source")
            output = tree.appendingPathComponent("output")
            queue = work.appendingPathComponent("queue")
            for directory in [base, base.appendingPathComponent("files"), tree, source, output, work] {
                try FolderLocal.requireDirectory(directory)
            }
            let secrets = Secrets()
            let identity = IdentityStore(secretStore: secrets, biometricStore: nil, secureEnclave: nil)
            let imported = try await identity.importKey(name: "Avalanche", openSSH:
                String(contentsOf: base.appendingPathComponent("plain"), encoding: .utf8))
            let metadata = try MetadataStore(fileURL: work.appendingPathComponent("metadata.json"))
            let trust = try HostTrustStore(fileURL: work.appendingPathComponent("trust.json"))
            let hostKey = try String(contentsOf: base.appendingPathComponent("host.pub"), encoding: .utf8)
            let pin = try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: hostKey))
            trusted = ServerHostKeys(destination: pin)
            if request.retryID == nil {
                try await trust.trustUnknown(endpoint: HostEndpoint(host: "127.0.0.1", port: port), key: pin)
                var initial = AppMetadata()
                initial.identities = [imported]
                initial.connections = [ConnectionProfile(name: "Fixture", host: "127.0.0.1", port: port, username: username,
                                                         identityID: imported.id, startingDirectory: tree.path)]
                try await metadata.save(initial)
            }
            let saved = await metadata.snapshot()
            guard saved.connections.count == 1, let connection = saved.connections.first,
                  saved.identities.count == 1, let key = saved.identities.first,
                  key.publicKey == imported.publicKey, key.fingerprint == imported.fingerprint,
                  key.keychainReference == key.id.uuidString, !key.requiresPassphrase, key.secureEnclave == nil,
                  connection == ConnectionProfile(id: connection.id, name: "Fixture", host: "127.0.0.1", port: port,
                                                  username: username, identityID: key.id, startingDirectory: tree.path)
            else { throw Failure("Saved identity or loopback profile changed") }
            secrets.save(try secrets.load(reference: imported.keychainReference), reference: key.keychainReference)
            profile = connection
            service = MultiHostFileService(identityStore: identity, trustStore: trust, metadataStore: metadata)
            try require(await service.trustedHostKeys(for: connection) == trusted, "Missing or changed fixture pin")
        }
    }

    @MainActor func testFolderRecovery() async throws {
        guard let input = ProcessInfo.processInfo.environment["REMOTEFILES_AVALANCHE_INTERRUPTION"] else {
            throw XCTSkip("Use scripts/avalanche_interruption.py with a fresh OpenSSH fixture.")
        }
        let request = try JSONDecoder().decode(Request.self, from: Data(input.utf8))
        if let entries = request.reviewUpload {
            try require(request.direction == .upload && request.retryID != nil && (1...160).contains(entries.count) &&
                        Set(entries.map(\.id)).count == entries.count && entries.allSatisfy { $0.size == 1024 },
                        "Invalid upload review request")
        }
        let fixture = try await Fixture(request)
        addTeardownBlock { await fixture.service.disconnect() }
        let manager = try FolderTransferManager(directory: fixture.queue)
        try require(manager.activeID == nil, "Unexpected automatic restart")
        manager.setForeground(true, sceneID: UUID())
        let id: UUID
        if let retry = request.retryID {
            let saved = try checkedJob(manager, id: retry, fixture: fixture, request: request)
            try require(saved.canRetry && (request.fault == .crash ? saved.state == .interrupted :
                        [.interrupted, .failed].contains(saved.state)), "Wrong restored state: \(saved.state)")
            var resumed = false
            manager.benchmarkUpdate = { job in
                guard !resumed, job.id == retry, job.state == .running else { return }
                resumed = true
                // This first update follows the worker's actual journal recovery.
                Self.report("RESUMED \(job.id) \(job.completedFiles) \(job.bytes)")
            }
            id = retry
            if let expected = request.reviewUpload {
                // A crash can leave the saved summary behind the durable ledger.
                // Compare the public review before allowing any reconciliation.
                let review = try await manager.reviewUpload(retry)
                let entries = review.entries.map(ReviewEntry.init).sorted { $0.id.uuidString < $1.id.uuidString }
                let json = String(decoding: try JSONEncoder().encode(entries), as: UTF8.self)
                Self.report("REVIEW \(review.jobID) \(review.maximumReadBytes) \(json)")
                let maximum = expected.reduce(UInt64(0)) { $0 + ($1.size + 1) * ($1.canAcceptFinal ? 2 : 1) }
                try require(review.jobID == retry && entries == expected && review.maximumReadBytes == maximum,
                            "Upload review differs from ledger")
                try manager.recover(review, profile: fixture.profile, trusted: fixture.trusted, service: fixture.service)
            } else {
                try manager.retry(retry, profile: fixture.profile, trusted: fixture.trusted, service: fixture.service)
            }
        } else {
            try require(manager.items.isEmpty, "Expected a fresh transfer queue")
            var armed = true
            manager.benchmarkUpdate = { job in
                // completedFiles comes from a committed ledger snapshot. The UI's
                // byte counter also includes data buffered or still in flight.
                guard armed, job.prepared, job.state == .running, job.failed == 0, job.skipped == 0,
                      (Self.count / 2..<Self.count).contains(job.completedFiles) else { return }
                armed = false
                Self.report("CUT \(job.id) \(job.completedFiles)")
                // Hold the reporting turn until the relay is gone. In crash mode
                // the runner must kill this process here, before any clean exit.
                var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                var ack: UInt8 = 0
                guard poll(&input, 1, 15_000) == 1, read(STDIN_FILENO, &ack, 1) == 1,
                      ack == 1, request.fault == .disconnect else {
                    XCTFail("Missing or unexpected interruption acknowledgement")
                    return
                }
            }
            switch request.direction {
            case .download:
                id = try manager.download(profile: fixture.profile,
                    entry: RemoteEntry(name: "source", path: fixture.source.path, kind: .directory),
                    trusted: fixture.trusted, service: fixture.service)
            case .upload:
                id = try manager.upload(source: fixture.source, name: "source", profile: fixture.profile,
                    directory: fixture.output.path, trusted: fixture.trusted, service: fixture.service)
            }
        }
        let deadline = ContinuousClock.now + .seconds(request.timeout)
        while manager.activeID != nil {
            try require(.now < deadline, "Folder worker did not drain")
            try await Task.sleep(for: .milliseconds(10))
        }
        let job = try checkedJob(manager, id: id, fixture: fixture, request: request)
        let restored = try FolderTransferManager(directory: fixture.queue)
        try require(restored.activeID == nil && restored.items == [job], "Saved job differs from drained job")
        if request.retryID == nil {
            try require(request.fault == .disconnect && job.canRetry && [.failed, .interrupted].contains(job.state) &&
                        !(job.message ?? "").isEmpty, "Disconnect did not leave a diagnosed, retryable job")
        } else {
            if request.reviewUpload == nil, job.direction == .upload, job.canRetry, job.state == .failed,
               job.awaitingConfirmation > 0, job.acceptedMatches == 0,
               job.message == FolderTransferFailure.publication.localizedDescription {
                // Diagnose the strict control, then still fail the completion check.
                Self.report("REFUSED \(id) \(job.awaitingConfirmation)")
            }
            try require(job.state == .completed && job.discoveryComplete && job.files == Self.count &&
                        job.completedFiles == Self.count && job.failed == 0 && job.skipped == 0 &&
                        job.awaitingConfirmation == 0 &&
                        job.acceptedMatches <= (request.reviewUpload?.filter(\.canAcceptFinal).count ?? 0) &&
                        job.bytes == UInt64(Self.count * 1024) && job.totalBytes == job.bytes,
                        "Retry \(job.state): \(job.message ?? "incomplete transfer")")
            if job.direction == .download {
                let local = FolderLocal(root: fixture.queue, job: job)
                try require(try restored.completedURL(id) == local.payload, "Wrong restored download URL")
            }
        }
        Self.report("DRAINED \(id) \(job.completedFiles)")
    }

    @MainActor private func checkedJob(_ manager: FolderTransferManager, id: UUID, fixture: Fixture,
                                       request: Request) throws -> FolderTransfer {
        let remote = request.direction == .download ? fixture.source : fixture.output.appendingPathComponent("source")
        guard manager.persistenceError == nil, manager.items.count == 1, let job = manager.items.first,
              job.id == id, job.name == "source", job.direction == request.direction,
              job.remotePath.utf8.elementsEqual(remote.path.utf8), job.matches(fixture.profile, trusted: fixture.trusted)
        else { throw Failure(manager.persistenceError ?? "Unexpected folder job or connection") }
        return job
    }

    private static func report(_ event: String) {
        FileHandle.standardOutput.write(Data("AVALANCHE INTERRUPTION \(getpid()) \(event)\n".utf8))
    }
}
#endif
