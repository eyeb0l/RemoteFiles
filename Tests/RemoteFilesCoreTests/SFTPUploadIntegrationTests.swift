import XCTest
@testable import RemoteFilesCore

/// Uploads and copies between connections against the isolated OpenSSH fixture
/// (`scripts/test-openssh.sh swift test --filter SFTPUploadIntegrationTests`).
final class SFTPUploadIntegrationTests: XCTestCase {
    func testServerCopyUsesBoundedRequestsAndStreamingFallback() async throws {
        let server = try await connected(name: "Server copy")
        let bytes = Self.pattern(8 * 1024 * 1024 + 37)
        let path = server.folder + "/source.bin"
        try bytes.write(to: URL(fileURLWithPath: path))
        var source = RemoteFileTransferSource(service: server.service, profile: server.profile, path: path, canonicalRoot: server.folder)
        source.sameConnection = true
        await server.service.setProgressInterval(.zero)
        for enabled in [true, false] {
            await server.service.setUsesServerCopyData(enabled)
            let routes = LockedList<CopyRoute>()
            source.reportRoute = { routes.add($0) }
            let before = await server.service.metrics(), progress = ProgressRecorder()
            let copy = try await server.service.uploadFile(profile: server.profile,
                request: .init(directory: server.folder, name: "copy-\(enabled).bin", conflict: .fail,
                               partialName: UploadRequest.partialName(for: UUID()), limit: UInt64(bytes.count)),
                source: source, started: { _, _ in }, progress: { update in
                    if update.receivedBytes > 0 {
                        XCTAssertEqual(routes.values, [enabled ? .directOnServer : .relayedThroughDevice])
                    }
                    await progress.record(update)
                })
            let after = await server.service.metrics(), reports = await progress.values
            XCTAssertEqual(after.serverSideCopies - before.serverSideCopies, enabled ? 1 : 0)
            XCTAssertEqual(after.bytesSent - before.bytesSent, enabled ? 0 : bytes.count)
            XCTAssertEqual(after.bytesReceived - before.bytesReceived, enabled ? 0 : bytes.count)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy.path)), bytes)
            XCTAssertEqual(reports.last?.isComplete, true)
            if enabled { XCTAssertEqual(reports.map(\.receivedBytes), [0, 8 * 1024 * 1024, UInt64(bytes.count), UInt64(bytes.count)]) }
        }
    }

    @MainActor func testDirectSuffixPreservesTheRouteOrUnknownOriginOfAResumedPrefix() async throws {
        try await checkResumedCopyRoute(prefixRoute: nil, useCopyData: true, expected: nil)
        try await checkResumedCopyRoute(prefixRoute: .directOnServer, useCopyData: true, expected: .directOnServer)
        try await checkResumedCopyRoute(prefixRoute: .relayedThroughDevice, useCopyData: true, expected: .relayedThroughDevice)
    }

    @MainActor func testResumingADirectOrLegacyCopyByStreamingRecordsTheRelay() async throws {
        try await checkResumedCopyRoute(prefixRoute: .directOnServer, useCopyData: false, expected: .relayedThroughDevice)
        try await checkResumedCopyRoute(prefixRoute: nil, useCopyData: false, expected: .relayedThroughDevice)
    }

    @MainActor private func checkResumedCopyRoute(prefixRoute: CopyRoute?, useCopyData: Bool, expected: CopyRoute?) async throws {
        let server = try await connected(name: "Resumed copy")
        let profile = server.profile, service = server.service
        let path = server.folder + "/source.bin"
        let bytes = Self.pattern(128 * 1024), prefix = bytes.prefix(32 * 1024)
        try bytes.write(to: URL(fileURLWithPath: path))
        let version = try await service.transferVersion(profile: profile, path: path, canonicalRoot: server.folder)
        let row = ManagedTransfer(id: UUID(), destination: profile, directory: server.folder, filename: "copy.bin",
                                  source: .remote(profile: profile, path: path, canonicalRoot: server.folder),
                                  expectedBytes: version.size, conflict: .fail, state: .transferring,
                                  sentBytes: UInt64(prefix.count), copyRoute: prefixRoute, partialVersion: version, nameTaken: false)
        let partial = URL(fileURLWithPath: server.folder + "/" + row.partialName)
        try prefix.write(to: partial)
        let directory = try temporaryFolder()
        let manifest = try JSONEncoder().encode(SavedQueue(revision: 1, items: [row]))
        if prefixRoute == nil { XCTAssertFalse(String(decoding: manifest, as: UTF8.self).contains("\"copyRoute\"")) }
        try manifest.write(to: directory.appendingPathComponent(TransferManager.listName))
        let manager = try TransferManager(directory: directory)
        XCTAssertEqual(manager.items.first?.state, .interrupted)
        manager.progressSaveInterval = .seconds(3_600)
        var offsets: [UInt64] = []
        manager.didChange = { [weak manager] in
            guard let manager, let item = manager.items.first, item.state == .transferring,
                  manager.telemetry(for: item.id) != nil else { return }
            offsets.append(item.sentBytes)
            guard item.sentBytes > row.sentBytes else { return }
            XCTAssertEqual(item.copyRoute, expected)
            if prefixRoute == .directOnServer, !useCopyData {
                // A second interruption must not resurrect the old direct claim.
                let saved = try? TransferManager.files(in: directory).open()
                XCTAssertEqual(saved?.items.first?.copyRoute, .relayedThroughDevice)
            }
        }
        await service.setUsesServerCopyData(useCopyData)
        let before = await service.metrics()
        try manager.retry(row.id, profiles: [profile], service: service)
        try await waitUntil { manager.activeID == nil }
        let after = await service.metrics()
        XCTAssertEqual(offsets.first, row.sentBytes)
        XCTAssertEqual(offsets.last, version.size)
        XCTAssertEqual(after.serverSideCopies - before.serverSideCopies, useCopyData ? 1 : 0)
        XCTAssertEqual(after.bytesSent - before.bytesSent, useCopyData ? 0 : bytes.count - prefix.count)
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertEqual(manager.items.first?.copyRoute, expected)
        XCTAssertEqual(try TransferManager(directory: directory).items.first?.copyRoute, expected)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/" + row.filename)), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    }

    func testServerCopyRechecksSourceVersionBeforePublishing() async throws {
        let server = try await connected(name: "Changed source")
        let path = server.folder + "/source.bin"
        try Data(repeating: 7, count: 8192).write(to: URL(fileURLWithPath: path))
        var source = RemoteFileTransferSource(service: server.service, profile: server.profile, path: path, canonicalRoot: server.folder)
        source.sameConnection = true
        do {
            _ = try await server.service.uploadFile(profile: server.profile,
                request: .init(directory: server.folder, name: "changed.bin", conflict: .fail,
                               partialName: UploadRequest.partialName(for: UUID()), limit: 8192),
                source: source, started: { _, _ in }, progress: { update in
                    if update.receivedBytes > 0 {
                        do { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123456)], ofItemAtPath: path) }
                        catch { XCTFail("Could not modify the source: \(error)") }
                    }
                })
            XCTFail("A modified source was published")
        } catch RemoteUploadError.sourceChanged {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.folder + "/changed.bin"))
    }

    func testUploadWritesExactBytesUnderItsNameAndLeavesNoPartialCopy() async throws {
        let server = try await connected(name: "Upload exact bytes")
        let bytes = Self.pattern(3 * 1024 * 1024 + 4_321)
        let local = try stage(bytes, modified: Date(timeIntervalSince1970: 1_790_000_000))
        let id = UUID()
        let offsets = Offsets()
        let before = await server.service.metrics()
        let entry = try await server.service.uploadFile(profile: server.profile,
            request: .init(directory: server.folder, name: "Quarterly résumé.bin", conflict: .fail,
                           partialName: UploadRequest.partialName(for: id), limit: 64 * 1024 * 1024),
            source: LocalFileTransferSource(url: local), started: { await offsets.record($1) }, progress: { _ in })
        let after = await server.service.metrics()
        XCTAssertEqual(entry.name, "Quarterly résumé.bin")
        XCTAssertEqual(entry.path, server.folder + "/Quarterly résumé.bin")
        XCTAssertEqual(entry.size, UInt64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder), ["Quarterly résumé.bin"], "No partial copy is left")
        let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: entry.path)[.modificationDate] as? Date)
        XCTAssertEqual(modified.timeIntervalSince1970, 1_790_000_000, accuracy: 1, "The source's modification time goes with it")
        XCTAssertEqual(after.bytesSent - before.bytesSent, bytes.count)
        let recorded = await offsets.values
        XCTAssertEqual(recorded, [0])
        // An empty file is a file too.
        let empty = try stage(Data(), modified: .now)
        let none = try await server.service.uploadFile(profile: server.profile,
            request: .init(directory: server.folder, name: "empty.txt", conflict: .fail, partialName: UploadRequest.partialName(for: UUID()), limit: 1024),
            source: LocalFileTransferSource(url: empty), started: { _, _ in }, progress: { _ in })
        XCTAssertEqual(none.size, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: none.path)), Data())
    }

    func testUploadKeepsTheSourceVersionButSendsOnlyRepresentableSFTPTimes() async throws {
        let server = try await connected(name: "SFTP timestamp limits")
        let service = server.service, folder = server.folder
        let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
        let marker = Date(timeIntervalSince1970: 1_500_000_123)
        let cases: [(TimeInterval, Bool)] = [(-1, false), (0, true), (4_294_967_295, true), (4_294_967_296, false)]
        var names = Set<String>()
        do {
            for (seconds, representable) in cases {
                let date = Date(timeIntervalSince1970: seconds)
                let times = SFTPRemoteFileService.uploadTimes(for: date)
                if representable {
                    XCTAssertEqual(times?.accessModificationTime?.accessTime, date)
                    XCTAssertEqual(times?.accessModificationTime?.modificationTime, date)
                } else {
                    XCTAssertNil(times, "Skip the request entirely")
                }
                for bytes in [Data(), Self.pattern(1_024)] {
                    let local = try stage(bytes, modified: date)
                    let version = TransferSourceVersion(size: UInt64(bytes.count), modifiedAt: date)
                    XCTAssertEqual(try LocalFileTransferSource.version(of: local), version)
                    let name = "date-\(Int64(seconds))-\(bytes.count)", partial = UploadRequest.partialName(for: UUID())
                    names.insert(name)
                    let versions = LockedList<TransferSourceVersion>(), marked = LockedTestFlag(), completed = LockedCount()
                    let source = try FolderUploadSource(url: local, version: version)
                    let phases = LockedList<FolderMember.State>()
                    // Exercise a reviewed retry as well as the ordinary folder path.
                    let attempt = FolderUploadAttempt(requiresExclusivePublication: bytes.isEmpty) { phases.add($0) }
                    let publication = FolderUploadPublication(attempt: attempt, source: source)
                    let before = await service.metrics()
                    let entry = try await service.uploadFile(profile: server.profile,
                        request: .init(directory: folder, name: name, conflict: .fail, partialName: partial, limit: version.size),
                        source: source, batch: batch, folderUpload: publication,
                        started: { versions.add($0); XCTAssertEqual($1, 0) },
                        progress: { progress in
                            if progress.isComplete { completed.increment(); return }
                            guard progress.receivedBytes == version.size, marked.setOnce() else { return }
                            // After the last WRITE, before FSETSTAT and CLOSE. No
                            // dependence on the server's current time or precision.
                            do { try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: folder + "/" + partial) }
                            catch { XCTFail("Could not mark the uploaded file — \(error)") }
                        })
                    let after = await service.metrics()
                    XCTAssertTrue(marked.isSet)
                    XCTAssertEqual(phases.values, [.writing, .publishing])
                    XCTAssertEqual(attempt.outcome, .publication)
                    try source.validate()
                    XCTAssertEqual(versions.values, [version])
                    XCTAssertEqual(try LocalFileTransferSource.version(of: local), version)
                    let original = try FileManager.default.attributesOfItem(atPath: local.path)[.modificationDate] as? Date
                    XCTAssertEqual(original, date)
                    XCTAssertEqual(entry.modifiedAt, date)
                    XCTAssertEqual(entry.path, folder + "/" + name)
                    XCTAssertEqual(entry.size, version.size)
                    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
                    let actual = try FileManager.default.attributesOfItem(atPath: entry.path)[.modificationDate] as? Date
                    XCTAssertEqual(actual, representable ? date : marker)
                    XCTAssertEqual(after.fileOperations - before.fileOperations, 1)
                    XCTAssertEqual(after.bytesSent - before.bytesSent, bytes.count)
                    XCTAssertEqual(completed.value, 1)
                }
            }
        } catch {
            await service.endSnapshotBatch(batch)
            throw error
        }
        await service.endSnapshotBatch(batch)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder)), names)
    }

    func testATakenNameIsRefusedBeforeSendingAndKeptBesideOrReplacedOnlyWhenAsked() async throws {
        let server = try await connected(name: "Upload conflicts")
        let existing = Data("already here\n".utf8), replacement = Self.pattern(200_000)
        try existing.write(to: URL(fileURLWithPath: server.folder + "/notes.txt"))
        try FileManager.default.createDirectory(atPath: server.folder + "/folder.txt", withIntermediateDirectories: false)
        let local = try stage(replacement, modified: .now)
        func upload(_ name: String, _ conflict: UploadConflictPolicy, id: UUID = UUID(), resume: TransferSourceVersion? = nil,
                    started: @escaping UploadStartHandler = { _, _ in }) async throws -> RemoteEntry {
            try await server.service.uploadFile(profile: server.profile,
                request: .init(directory: server.folder, name: name, conflict: conflict, partialName: UploadRequest.partialName(for: id),
                               resumeVersion: resume, limit: 1024 * 1024),
                source: LocalFileTransferSource(url: local), started: started, progress: { _ in })
        }
        let before = await server.service.metrics()
        do {
            _ = try await upload("notes.txt", .fail)
            XCTFail("A taken name must not be written over")
        } catch RemoteUploadError.destinationExists(let name) { XCTAssertEqual(name, "notes.txt") }
        let refused = await server.service.metrics()
        XCTAssertEqual(refused.bytesSent, before.bytesSent, "Refused before any file byte was sent")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/notes.txt")), existing)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder).sorted(), ["folder.txt", "notes.txt"])

        let beside = try await upload("notes.txt", .keepBoth)
        XCTAssertEqual(beside.name, "notes 2.txt")
        let third = try await upload("notes.txt", .keepBoth)
        XCTAssertEqual(third.name, "notes 3.txt")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/notes.txt")), existing)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: beside.path)), replacement)

        let replaced = try await upload("notes.txt", .replace)
        XCTAssertEqual(replaced.name, "notes.txt")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/notes.txt")), replacement)

        do {
            _ = try await upload("folder.txt", .replace)
            XCTFail("A file must not replace a folder")
        } catch RemoteUploadError.destinationIsFolder {}
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: server.folder + "/folder.txt", isDirectory: &isDirectory) && isDirectory.boolValue)

        // A link is replaced as a link, whatever it leads to: here the folder, which is left as it was.
        try FileManager.default.createSymbolicLink(atPath: server.folder + "/shortcut.txt", withDestinationPath: server.folder + "/folder.txt")
        let overLink = try await upload("shortcut.txt", .replace)
        XCTAssertEqual(overLink.name, "shortcut.txt")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: server.folder + "/shortcut.txt")[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/shortcut.txt")), replacement)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder + "/folder.txt"), [])
        try FileManager.default.removeItem(atPath: server.folder + "/shortcut.txt")

        // A name taken while the bytes were on their way keeps them on the server, and the answer then
        // needs no second transfer.
        let id = UUID(), offsets = Offsets(), versions = Versions()
        let racing = Task {
            try await upload("late.txt", .fail, id: id, started: { version, offset in
                await versions.record(version); await offsets.record(offset)
                try? Data("someone else\n".utf8).write(to: URL(fileURLWithPath: server.folder + "/late.txt"))
            })
        }
        do {
            _ = try await racing.value
            XCTFail("The name was taken before the upload finished")
        } catch RemoteUploadError.destinationExists {}
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/late.txt")), Data("someone else\n".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: server.folder + "/" + UploadRequest.partialName(for: id)))
        let version = await versions.values.last
        let sentBefore = await server.service.metrics().bytesSent
        let settled = try await upload("late.txt", .keepBoth, id: id, resume: version, started: { await offsets.record($1) })
        XCTAssertEqual(settled.name, "late 2.txt")
        let sentAfter = await server.service.metrics().bytesSent
        XCTAssertEqual(sentAfter, sentBefore, "The complete partial copy is named without sending it again")
        let last = await offsets.values.last
        XCTAssertEqual(last, UInt64(replacement.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: settled.path)), replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.folder + "/" + UploadRequest.partialName(for: id)))
    }

    @MainActor func testColdRetryRefusesANewOccupantThenKeepsBothWithoutSendingThePartialAgain() async throws {
        let server = try await connected(name: "Cold conflict")
        let profile = server.profile, folder = server.folder, service = server.service
        let bytes = Self.pattern(8_192), sibling = Self.pattern(13)
        let directory = temporaryURL(), manager = try TransferManager(directory: directory)
        manager.setForeground(false)
        let id = try await manager.enqueueUpload(consuming: stage(bytes, modified: .now), named: "letter.txt",
                                                 to: profile, directory: folder, service: service)
        try await manager.enqueueUpload(consuming: stage(sibling, modified: .now), named: "peer",
                                        to: profile, directory: folder, service: service)
        // The writer reports confirmed bytes before its final cancellation
        // check and rename. Pause exactly there, with a complete hidden file.
        manager.didChange = { [weak manager] in
            guard let manager, let row = manager.items.first, row.state == .transferring,
                  row.sentBytes == UInt64(bytes.count) else { return }
            manager.pause(id)
        }
        manager.setForeground(true)
        try await waitUntil { manager.activeID == nil }
        manager.didChange = nil
        XCTAssertEqual(manager.items.map(\.state), [.paused, .completed])
        let version = try XCTUnwrap(manager.items[0].partialVersion)
        let hidden = URL(fileURLWithPath: folder + "/" + UploadRequest.partialName(for: id))
        XCTAssertEqual(try Data(contentsOf: hidden), bytes)
        let occupied = URL(fileURLWithPath: folder + "/letter.txt"), existing = Data("other writer".utf8)
        try existing.write(to: occupied, options: .withoutOverwriting)
        let before = await service.metrics()

        let restored = try TransferManager(directory: directory)
        try restored.retry(id, profiles: [profile], service: service)
        try await waitUntil { restored.activeID == nil }
        XCTAssertEqual(restored.items.map(\.state), [.failed, .completed])
        XCTAssertTrue(restored.items[0].nameTaken)
        XCTAssertEqual(restored.items[0].partialVersion, version)
        XCTAssertEqual(restored.items[0].sentBytes, UInt64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: occupied), existing)
        XCTAssertEqual(try Data(contentsOf: hidden), bytes)
        let again = try TransferManager(directory: directory)
        XCTAssertEqual(again.items, restored.items)
        try again.retry(id, profiles: [profile], conflict: .keepBoth, service: service)
        try await waitUntil { again.activeID == nil }
        XCTAssertEqual(again.items.map(\.state), [.completed, .completed])
        XCTAssertEqual(again.items[0].filename, "letter 2.txt")
        XCTAssertNil(again.items[0].partialVersion)
        XCTAssertFalse(again.items[0].nameTaken)
        XCTAssertEqual(again.arrivals(on: profile.id, in: folder), 1)
        XCTAssertEqual(try Data(contentsOf: occupied), existing)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/letter 2.txt")), bytes)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/peer")), sibling)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), ["letter 2.txt", "letter.txt", "peer"])
        let after = await service.metrics()
        XCTAssertEqual(after.bytesSent, before.bytesSent)
    }

    @MainActor func testCancellingOrRemovingAQueuedRetryChecksEveryByteBeforeCleanup() async throws {
        enum Ingress { case local, sameHost, separate }
        enum Part { case matching, changed, gone, missingSource, overLimit }
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: "Queued cleanup")
        try fixture.authorize(key.publicKey)
        try await stores.trustFixtureHost()
        let source = try await stores.profile(identity: key)
        var target = source
        target.id = UUID(); target.name = "Second profile"
        var library = AppMetadata()
        library.identities = [key]; library.connections = [source, target]
        try await stores.metadata.save(library)
        let pool = MultiHostFileService { stores.service() }
        addTeardownBlock { await pool.disconnect() }
        let root = try uploadFolder(in: fixture), modified = Date(timeIntervalSince1970: 1_790_000_000)
        let bytes = Self.pattern(72 * 1024), prefix = Data(bytes.dropLast(23))
        let cases: [(Ingress, Bool, Part)] = [
            (.local, false, .matching), (.local, false, .changed), (.local, false, .gone),
            (.local, true, .matching), (.local, true, .changed), (.local, true, .gone),
            (.sameHost, false, .matching), (.sameHost, true, .changed), (.sameHost, true, .gone),
            (.separate, true, .matching), (.separate, false, .changed), (.separate, true, .missingSource),
            (.separate, false, .overLimit), (.local, false, .overLimit)
        ]
        for (i, scenario) in cases.enumerated() {
            let (ingress, remove, part) = scenario
            let directory = temporaryURL(), folder = try uploadFolder(in: fixture), name = "report-\(i)"
            let destination = ingress == .sameHost ? source : target
            let original = URL(fileURLWithPath: root + "/" + name)
            let length = part == .overLimit ? SavedUploadCheck.limit + 1 : UInt64(bytes.count)
            let confirmed: UInt64 = part == .overLimit && ingress == .local ? length : 1
            let seed = OverlappingUploadFixture(sizes: [original.path: length], failures: [name: RemoteFileError.connectionEnded],
                                               confirmedBytes: confirmed)
            await seed.releaseAll()
            let manager = try TransferManager(directory: directory)
            let id: UUID
            try bytes.write(to: original)
            if part == .overLimit {
                let handle = try FileHandle(forWritingTo: original)
                try handle.truncate(atOffset: length)
                try handle.close()
            }
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: original.path)
            if ingress == .local {
                let file = temporaryURL()
                try FileManager.default.copyItem(at: original, to: file)
                id = try await manager.enqueueUpload(consuming: file, named: name, to: destination, directory: folder, service: seed)
            } else {
                let entry = RemoteEntry(name: name, path: original.path, kind: .file, size: length)
                id = try manager.enqueueCopy(of: entry, from: source, to: destination, directory: folder, service: seed)
            }
            try await waitUntil { manager.activeID == nil }
            XCTAssertEqual(manager.items[0].state, .failed)
            XCTAssertEqual(manager.items[0].sentBytes, confirmed)
            XCTAssertEqual(manager.items[0].partialVersion, TransferSourceVersion(size: length, modifiedAt: modified))
            let hidden = URL(fileURLWithPath: folder + "/" + UploadRequest.partialName(for: id))
            var occupant = prefix
            if part == .changed { occupant[0] ^= 0xff } // Outside the usual 64 KiB resume overlap.
            if part == .overLimit { try FileManager.default.copyItem(at: original, to: hidden) }
            else if part != .gone { try occupant.write(to: hidden) }
            if part == .missingSource { try FileManager.default.removeItem(at: original) }
            manager.setForeground(false)
            try manager.retry(id, profiles: [source, target], service: pool)
            XCTAssertEqual(manager.items[0].state, .queued)
            if remove {
                manager.remove(id, service: pool)
                XCTAssertTrue(manager.items.isEmpty)
            } else {
                manager.cancel(id)
                XCTAssertEqual(manager.items[0].state, .cancelled)
                XCTAssertNil(manager.items[0].partialVersion)
                XCTAssertEqual(manager.items[0].sentBytes, 0)
            }
            let stageDirectory = directory.appendingPathComponent(id.uuidString)
            XCTAssertEqual(FileManager.default.fileExists(atPath: stageDirectory.path), ingress == .local && !remove)
            // The sentinel cannot publish before the pending cleanup has drained.
            try await manager.enqueueUpload(consuming: stage(Data([1]), modified: modified), named: "sentinel",
                                            to: destination, directory: folder, service: pool)
            manager.setForeground(true)
            try await waitUntil { manager.items.last?.state == .completed && manager.activeID == nil }
            XCTAssertEqual(manager.items.map(\.state), remove ? [.completed] : [.cancelled, .completed])
            XCTAssertEqual(manager.arrivals(on: destination.id, in: folder), 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/" + name))
            switch part {
            case .matching, .gone: XCTAssertFalse(FileManager.default.fileExists(atPath: hidden.path), "\(scenario)")
            case .changed, .missingSource: XCTAssertEqual(try Data(contentsOf: hidden), occupant)
            case .overLimit:
                let attributes = try FileManager.default.attributesOfItem(atPath: hidden.path)
                XCTAssertEqual((attributes[.size] as? NSNumber)?.uint64Value, length)
            }
            let staged = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { UUID(uuidString: $0) != nil }
            XCTAssertEqual(staged, ingress == .local && !remove ? [id.uuidString] : [], "\(scenario)")
            if part == .overLimit {
                let reopened = try TransferManager(directory: directory)
                let fresh = reopened.items[0].partialName
                XCTAssertNotEqual(fresh, hidden.lastPathComponent)
                XCTAssertEqual(fresh, manager.items[0].partialName)
                try reopened.retry(id, profiles: [source, target], service: pool)
                try await waitUntil { reopened.activeID == nil }
                XCTAssertEqual(reopened.items[0].state, .completed)
                let expected = try Data(contentsOf: original)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + name)), expected)
                XCTAssertEqual(try Data(contentsOf: hidden), expected)
                XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/" + fresh))
            }
        }
    }

    @MainActor func testUndatedCopyRestartsExclusivelyAfterRelaunchAndANameConflict() async throws {
        let server = try await connected(name: "Undated source")
        let source = ConnectionProfile(name: "Undated", host: "source.example", username: "fixture", identityID: UUID())
        let old = Data("first".utf8), new = Data("later".utf8), other = Data("other writer".utf8)
        for policy in [UploadConflictPolicy.keepBoth, .replace] {
            let directory = temporaryURL(), name = policy.rawValue + ".bin"
            let original = URL(fileURLWithPath: server.folder + "/" + name)
            let initial = UndatedCopy(destination: server.service, bytes: old, takeName: {
                try other.write(to: original, options: .withoutOverwriting)
            })
            let first = try TransferManager(directory: directory)
            let entry = RemoteEntry(name: name, path: "/source/" + name, kind: .file, size: UInt64(old.count))
            let id = try first.enqueueCopy(of: entry, from: source, to: server.profile, directory: server.folder, service: initial)
            try await waitUntil { first.activeID == nil }
            XCTAssertEqual(first.items[0].state, .failed)
            XCTAssertTrue(first.items[0].nameTaken)
            XCTAssertEqual(first.items[0].partialVersion?.allowsResume, false)
            let saved = URL(fileURLWithPath: server.folder + "/" + UploadRequest.partialName(for: id))
            XCTAssertEqual(try Data(contentsOf: saved), old)
            XCTAssertEqual(try Data(contentsOf: original), other)

            let restored = try TransferManager(directory: directory)
            let retry = UndatedCopy(destination: server.service, bytes: new)
            try restored.retry(id, profiles: [source, server.profile], conflict: policy, service: retry)
            try await waitUntil { restored.activeID == nil }
            XCTAssertEqual(restored.items[0].state, .completed)
            XCTAssertEqual(restored.items[0].id, id)
            let request = try XCTUnwrap(retry.requests.values.first)
            XCTAssertNil(request.resumeVersion)
            XCTAssertEqual(request.confirmedPartialBytes, 0)
            XCTAssertNotEqual(request.partialName, saved.lastPathComponent)
            XCTAssertEqual(request.partialName, restored.items[0].partialName)
            XCTAssertEqual(request.backupID, id)
            XCTAssertEqual(retry.offsets.values, [0])
            XCTAssertEqual(try Data(contentsOf: saved), old)
            XCTAssertFalse(FileManager.default.fileExists(atPath: server.folder + "/" + request.partialName))
            XCTAssertEqual(try Data(contentsOf: original), policy == .replace ? new : other)
            let published = URL(fileURLWithPath: server.folder + "/" + restored.items[0].filename)
            XCTAssertEqual(published == original, policy == .replace)
            XCTAssertEqual(try Data(contentsOf: published), new)
        }
    }

    @MainActor func testRecoveredReplaceRestoresItsOriginalIndependentlyOfAnUnverifiedPartial() async throws {
        enum Action { case missingSource, removeLink, occupied }
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Interrupted Replace")
        let root = try uploadFolder(in: fixture), original = Data("original".utf8), replacement = Data("new owner".utf8)
        for action in [Action.missingSource, .removeLink, .occupied] {
            await service.setPublishesWithHardLinks(action == .missingSource)
            let directory = temporaryURL(), folder = try uploadFolder(in: fixture), name = "report.bin"
            let first = try TransferManager(directory: directory)
            let seed = OverlappingUploadFixture(failures: [name: RemoteFileError.connectionEnded])
            await seed.releaseAll()
            let entry = RemoteEntry(name: name, path: root + "/" + name, kind: .file, size: 8)
            let id = try first.enqueueCopy(of: entry, from: profile, to: profile, directory: folder,
                                           conflict: .replace, service: seed)
            try await waitUntil { first.activeID == nil }
            XCTAssertNotNil(first.items[0].partialVersion)
            let partial = UploadRequest.partialName(for: id)
            let backup = URL(fileURLWithPath: SFTPRemoteFileService.backupPaths(for: partial, in: folder)[0])
            let part = URL(fileURLWithPath: folder + "/" + partial), final = URL(fileURLWithPath: folder + "/" + name)
            let target = URL(fileURLWithPath: folder + "/target")
            try original.write(to: backup)
            if action == .removeLink {
                try replacement.write(to: target)
                try FileManager.default.createSymbolicLink(at: part, withDestinationURL: target)
            } else { try replacement.write(to: part) }
            if action == .occupied { try replacement.write(to: final) }
            let restored = try TransferManager(directory: directory)
            if action != .removeLink {
                // The copy source no longer exists. A preflight failure confers
                // no right to remove the partial, even when the backup is ours.
                try restored.retry(id, profiles: [profile], service: service)
                try await waitUntil { restored.activeID == nil }
                XCTAssertEqual(restored.items[0].state, .failed)
                XCTAssertNil(restored.items[0].partialVersion)
                XCTAssertEqual(try Data(contentsOf: final), action == .occupied ? replacement : original)
                XCTAssertEqual(try Data(contentsOf: part), replacement)
            }
            restored.remove(id, service: service)
            XCTAssertTrue(restored.items.isEmpty)
            try await restored.enqueueUpload(consuming: stage(original, modified: .now), named: "after",
                                             to: profile, directory: folder, service: service)
            try await waitUntil { restored.items.first?.state == .completed && restored.activeID == nil }
            XCTAssertEqual(try Data(contentsOf: part), replacement)
            if action == .removeLink {
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: part.path), target.path)
                XCTAssertEqual(try Data(contentsOf: target), replacement)
            }
            if action == .occupied {
                XCTAssertEqual(try Data(contentsOf: final), replacement)
                XCTAssertEqual(try Data(contentsOf: backup), original)
            } else {
                XCTAssertEqual(try Data(contentsOf: final), original)
                XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
            }
        }
    }

    @MainActor func testOnlyAnAcknowledgedRestoreConsumesTheNewestBackupAcrossRemoveAndRelaunch() async throws {
        enum Action { case link, rename, removeWhileLinked, occupied }
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Restore once")
        let root = try uploadFolder(in: fixture), name = "report"
        let older = Data("older".utf8), recent = Data("recent".utf8), unrelated = Data("occupied".utf8)
        for action in [Action.link, .rename, .removeWhileLinked, .occupied] {
            await service.setPublishesWithHardLinks(action != .rename)
            let directory = temporaryURL(), folder = try uploadFolder(in: fixture)
            let manager = try TransferManager(directory: directory)
            let seed = OverlappingUploadFixture(failures: [name: RemoteFileError.connectionEnded])
            await seed.releaseAll()
            let entry = RemoteEntry(name: name, path: root + "/" + name, kind: .file, size: 8)
            let id = try manager.enqueueCopy(of: entry, from: profile, to: profile, directory: folder, conflict: .replace, service: seed)
            try await waitUntil { manager.activeID == nil }
            let paths = SFTPRemoteFileService.backupPaths(for: UploadRequest.partialName(for: id), in: folder)
            let old = URL(fileURLWithPath: paths[0]), latest = URL(fileURLWithPath: paths[1])
            let final = URL(fileURLWithPath: folder + "/" + name), moved = URL(fileURLWithPath: folder + "/moved")
            try older.write(to: old)
            try recent.write(to: latest)
            if action == .occupied { try unrelated.write(to: final) }
            // The source disappeared. The preflight failure still has to settle
            // the newer of the two interrupted fallback replacements.
            let linked = LockedTestFlag(), proceed = ListingGate()
            try UploadCleanupProbe.$observer.withValue({ event in
                guard action == .removeWhileLinked, case .linkedBackup = event else { return }
                _ = linked.setOnce()
                await proceed.wait()
            }) {
                try manager.retry(id, profiles: [profile], service: service)
            }
            do {
                if action == .removeWhileLinked {
                    try await waitUntil { linked.isSet }
                    manager.remove(id, service: service)
                    try FileManager.default.moveItem(at: final, to: moved)
                    await proceed.open()
                    try await waitUntil { manager.activeID == nil }
                    XCTAssertTrue(manager.items.isEmpty)
                    XCTAssertEqual(try Data(contentsOf: latest), recent)
                } else {
                    try await waitUntil { manager.activeID == nil }
                    XCTAssertEqual(manager.items[0].state, .failed)
                    try FileManager.default.moveItem(at: final, to: moved)
                    let reopened = try TransferManager(directory: directory)
                    XCTAssertEqual(reopened.items[0].mayHaveBackup, action == .occupied)
                    reopened.remove(id, service: service)
                    try await reopened.enqueueUpload(consuming: stage(Data([7]), modified: .now), named: "sentinel",
                                                     to: profile, directory: folder, service: service)
                    try await waitUntil { reopened.activeID == nil && reopened.items.last?.state == .completed }
                    XCTAssertFalse(FileManager.default.fileExists(atPath: latest.path))
                }
                XCTAssertEqual(try Data(contentsOf: old), older)
                XCTAssertEqual(try Data(contentsOf: moved), action == .occupied ? unrelated : recent)
                if action == .occupied { XCTAssertEqual(try Data(contentsOf: final), recent) }
                else { XCTAssertFalse(FileManager.default.fileExists(atPath: final.path)) }
            } catch {
                await proceed.open()
                await manager.interrupt(reason: "Test cleanup")
                throw error
            }
        }
    }

    func testRestoredLinkCleanupRequiresBothNamesAndTheOriginalDirectoryEvenAfterHardLinkSucceeded() async throws {
        enum Change { case backup, final, directory, cancel }
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Linked backup")
        let original = Data("original".utf8), other = Data("another owner's file".utf8)
        for change in [Change.backup, .final, .directory, .cancel] {
            let folder = try uploadFolder(in: fixture), partial = UploadRequest.partialName(for: UUID())
            let backup = URL(fileURLWithPath: SFTPRemoteFileService.backupPaths(for: partial, in: folder)[0])
            let final = URL(fileURLWithPath: folder + "/report")
            try original.write(to: backup)
            let linked = LockedTestFlag(), proceed = ListingGate()
            let cleanup = Task {
                try await UploadCleanupProbe.$observer.withValue({ event in
                    guard case .linkedBackup = event else { return }
                    _ = linked.setOnce()
                    await proceed.wait()
                }) {
                    try await service.cleanUpUpload(profile: profile, directory: folder, partialName: partial,
                                                    backupID: nil, restoring: "report", action: .restoreOnly)
                }
            }
            do {
                try await waitUntil { linked.isSet }
                XCTAssertEqual(try Data(contentsOf: final), original)
                switch change {
                case .backup: try other.write(to: backup, options: .atomic)
                case .final: try other.write(to: final, options: .atomic)
                case .directory:
                    // Both names still report identical metadata through the redirect.
                    let moved = try uploadFolder(in: fixture) + "/moved"
                    try FileManager.default.moveItem(atPath: folder, toPath: moved)
                    try FileManager.default.createSymbolicLink(atPath: folder, withDestinationPath: moved)
                case .cancel: cleanup.cancel()
                }
                await proceed.open()
                do { try await cleanup.value } catch is CancellationError where change == .cancel {}
                XCTAssertEqual(try Data(contentsOf: final), change == .final ? other : original)
                XCTAssertEqual(try Data(contentsOf: backup), change == .backup ? other : original)
            } catch {
                cleanup.cancel()
                await proceed.open()
                _ = await cleanup.result
                throw error
            }
        }
    }

    @MainActor func testManagedRetryChecksTheSavedPrefixAndLeavesReplacementsAloneEvenOnAnotherRetry() async throws {
        enum Partial { case matching, different, shorter, link }
        let server = try await connected(name: "Saved partial"), bytes = Self.pattern(4_123)
        let prefix = Data(bytes.prefix(317)), target = URL(fileURLWithPath: server.folder + "/target")
        try prefix.write(to: target)
        for kind in [Partial.matching, .different, .shorter, .link] {
            let directory = temporaryURL(), name = "report-\(kind)"
            let seed = OverlappingUploadFixture(failures: [name: RemoteFileError.connectionEnded])
            await seed.releaseAll()
            let first = try TransferManager(directory: directory)
            let id = try await first.enqueueUpload(consuming: stage(bytes, modified: .now), named: name,
                                                   to: server.profile, directory: server.folder, service: seed)
            try await waitUntil { first.activeID == nil }
            XCTAssertEqual(first.items[0].state, .failed)
            XCTAssertEqual(first.items[0].sentBytes, 1)
            XCTAssertNotNil(first.items[0].partialVersion)
            let part = URL(fileURLWithPath: server.folder + "/" + UploadRequest.partialName(for: id))
            let final = URL(fileURLWithPath: server.folder + "/" + name)
            var occupant = prefix
            switch kind {
            case .matching: break // More bytes reached the server than the saved progress shows.
            case .different: occupant[0] ^= 0xff
            case .shorter: occupant = Data()
            case .link: try FileManager.default.createSymbolicLink(at: part, withDestinationURL: target)
            }
            if kind != .link { try occupant.write(to: part) }
            let manager = try TransferManager(directory: directory), before = await server.service.metrics()
            var failures = [RemoteUploadError](), completed = 0
            for _ in 0..<(kind == .matching ? 1 : 2) {
                try manager.retry(id, profiles: [server.profile], service: server.service, onFailure: { error, _ in
                    if let refusal = error as? RemoteUploadError { failures.append(refusal) }
                }, onCompletion: { _ in completed += 1 })
                try await waitUntil { manager.activeID == nil }
                XCTAssertNil(manager.items[0].partialVersion)
                if kind == .matching {
                    XCTAssertEqual(manager.items[0].state, .completed)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: part.path))
                    XCTAssertEqual(try Data(contentsOf: final), bytes)
                } else {
                    XCTAssertEqual(manager.items[0].state, .failed)
                    XCTAssertEqual(manager.items[0].sentBytes, 0)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
                    XCTAssertEqual(try Data(contentsOf: part), occupant)
                    if kind == .link {
                        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: part.path), target.path)
                    }
                }
            }
            let after = await server.service.metrics()
            XCTAssertEqual(after.bytesSent - before.bytesSent, kind == .matching ? bytes.count - prefix.count : 0)
            XCTAssertEqual(failures, kind == .matching ? [] : [.refused, .refused])
            XCTAssertEqual(completed, kind == .matching ? 1 : 0)
            XCTAssertEqual(try Data(contentsOf: target), prefix)
        }
    }

    @MainActor func testCancelledReplaceChecksItsClosedHandleAndParentAfterTheBackupProbes() async throws {
        enum Change { case none, tooLong, matchingButUnissued, permissions, directory }
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Stopped writer")
        let data = Data("original".utf8)
        for change in [Change.none, .tooLong, .matchingButUnissued, .permissions, .directory] {
            let folder = try uploadFolder(in: fixture), manager = try TransferManager(directory: temporaryURL())
            manager.setForeground(false)
            let id = try await manager.enqueueUpload(consuming: stage(data, modified: .now), named: "report",
                                                     to: profile, directory: folder, conflict: .replace, service: service)
            let part = URL(fileURLWithPath: folder + "/" + UploadRequest.partialName(for: id))
            let checked = LockedTestFlag(), proceed = ListingGate()
            manager.didChange = { [weak manager] in
                guard let manager, let row = manager.items.first, row.state == .transferring,
                      row.partialVersion != nil, row.sentBytes == 0 else { return }
                manager.cancel(id)
            }
            UploadCleanupProbe.$observer.withValue({ event in
                guard case .checkedBackups = event else { return }
                _ = checked.setOnce()
                await proceed.wait()
            }) { manager.setForeground(true) }
            do {
                try await waitUntil { checked.isSet || manager.activeID == nil }
                XCTAssertTrue(checked.isSet)
                manager.didChange = nil
                XCTAssertEqual(try Data(contentsOf: part), Data())
                var occupant = Data()
                switch change {
                case .none: break
                case .tooLong, .matchingButUnissued:
                    occupant = change == .tooLong ? Data(repeating: 7, count: 1_024) : Data(data.prefix(3))
                    try occupant.write(to: part, options: .atomic)
                case .permissions:
                    let attrs = try FileManager.default.attributesOfItem(atPath: part.path)
                    let mode = try XCTUnwrap(attrs[.posixPermissions] as? NSNumber).intValue
                    try FileManager.default.setAttributes([.posixPermissions: mode ^ 0o040], ofItemAtPath: part.path)
                case .directory:
                    let moved = try uploadFolder(in: fixture) + "/moved"
                    try FileManager.default.moveItem(atPath: folder, toPath: moved)
                    try FileManager.default.createSymbolicLink(atPath: folder, withDestinationPath: moved)
                }
                await proceed.open()
                try await waitUntil { manager.activeID == nil }
                XCTAssertEqual(manager.items[0].state, .cancelled)
                XCTAssertNotEqual(manager.items[0].partialName, part.lastPathComponent)
                if change == .none { XCTAssertFalse(FileManager.default.fileExists(atPath: part.path)) }
                else { XCTAssertEqual(try Data(contentsOf: part), occupant) }
                if change == .matchingButUnissued {
                    try manager.retry(id, profiles: [profile], service: service)
                    try await waitUntil { manager.activeID == nil }
                    XCTAssertEqual(manager.items[0].state, .completed)
                    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/report")), data)
                    XCTAssertEqual(try Data(contentsOf: part), occupant)
                }
            } catch {
                await proceed.open()
                await manager.interrupt(reason: "Test cleanup")
                throw error
            }
        }
    }

    @MainActor func testConfirmedEmptyCopyCanBeCancelledOrRetriedButDoesNotAuthoriseRemovingNewBytes() async throws {
        enum Action { case cancel, retry, replace }
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Empty copy")
        let root = try uploadFolder(in: fixture), bytes = Self.pattern(4_097)
        for action in [Action.cancel, .retry, .replace] {
            let folder = try uploadFolder(in: fixture), name = "copy-\(action)"
            let original = URL(fileURLWithPath: root + "/" + name)
            try bytes.write(to: original)
            let manager = try TransferManager(directory: temporaryURL())
            manager.setForeground(false)
            let entry = RemoteEntry(name: name, path: original.path, kind: .file, size: UInt64(bytes.count))
            let id = try manager.enqueueCopy(of: entry, from: profile, to: profile, directory: folder, service: service)
            let part = URL(fileURLWithPath: folder + "/" + UploadRequest.partialName(for: id))
            var stopped = false
            manager.didChange = { [weak manager] in
                guard let manager, let row = manager.items.first, row.state == .transferring,
                      row.partialVersion != nil, row.sentBytes == 0 else { return }
                stopped = true
                XCTAssertEqual(try? Data(contentsOf: part), Data())
                if action == .cancel { manager.cancel(id) } else { manager.pause(id) }
            }
            manager.setForeground(true)
            try await waitUntil { manager.activeID == nil }
            manager.didChange = nil
            XCTAssertTrue(stopped)
            if action == .cancel {
                XCTAssertEqual(manager.items[0].state, .cancelled)
                XCTAssertNil(manager.items[0].partialVersion)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [])
                continue
            }
            XCTAssertEqual(manager.items[0].state, .paused)
            XCTAssertNotNil(manager.items[0].partialVersion)
            XCTAssertEqual(try Data(contentsOf: part), Data())
            let replacement = Data("another writer".utf8)
            if action == .replace {
                try replacement.write(to: part, options: .atomic)
                try (bytes + Data([1])).write(to: original)
            }
            try manager.retry(id, profiles: [profile], service: service)
            try await waitUntil { manager.activeID == nil }
            XCTAssertNil(manager.items[0].partialVersion)
            if action == .retry {
                XCTAssertEqual(manager.items[0].state, .completed)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [name])
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + name)), bytes)
            } else {
                XCTAssertEqual(manager.items[0].state, .failed)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [part.lastPathComponent])
                XCTAssertEqual(try Data(contentsOf: part), replacement)
            }
        }
    }

    /// A queue's uploads share one SFTP channel. A file that is refused closes only its own handle, so the
    /// files after it still go over the same channel.
    func testAQueueOfUploadsSharesOneChannelAndARefusedFileLeavesItUsable() async throws {
        let server = try await connected(name: "Upload queue channel")
        try Data("taken".utf8).write(to: URL(fileURLWithPath: server.folder + "/b.bin"))
        let batch = SnapshotTransferBatch()
        func upload(_ name: String, _ bytes: Data) async throws -> RemoteEntry {
            try await server.service.uploadFile(profile: server.profile,
                request: .init(directory: server.folder, name: name, conflict: .fail, partialName: UploadRequest.partialName(for: UUID()), limit: 8 * 1024 * 1024),
                source: LocalFileTransferSource(url: try stage(bytes, modified: .now)), batch: batch, started: { _, _ in }, progress: { _ in })
        }
        let before = await server.service.metrics()
        let first = Self.pattern(1_500_000), third = Self.pattern(70_000)
        _ = try await upload("a.bin", first)
        do {
            _ = try await upload("b.bin", Self.pattern(10))
            XCTFail("A taken name must be refused")
        } catch RemoteUploadError.destinationExists {}
        _ = try await upload("c.bin", third)
        await server.service.endSnapshotBatch(batch)
        let after = await server.service.metrics()
        XCTAssertEqual(after.sftpChannels - before.sftpChannels, 1, "Three files, one channel")
        XCTAssertEqual(after.connections, 1)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/a.bin")), first)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/b.bin")), Data("taken".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/c.bin")), third)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder).sorted(), ["a.bin", "b.bin", "c.bin"])
        // Once the batch has ended nothing more starts on it; browsing's own channel is unaffected.
        do {
            _ = try await upload("d.bin", third)
            XCTFail("An ended batch must not open another channel")
        } catch is CancellationError {}
        let listing = try await server.service.listDirectory(profile: server.profile, path: server.folder)
        XCTAssertEqual(listing.entries.count, 3)
    }

    /// Without Replace a file takes its name by a hard link, which the server refuses in one step if the
    /// name exists, whatever its RENAME would do with a taken name. A server or file system without hard
    /// links falls back to looking and renaming, and still refuses a name that is taken.
    func testAFileTakesAFreeNameByHardLinkAndWithoutOneByLookingAndRenaming() async throws {
        let server = try await connected(name: "Upload publish")
        let bytes = Self.pattern(40_000)
        let local = try stage(bytes, modified: .now)
        for links in [true, false] {
            await server.service.setPublishesWithHardLinks(links)
            let before = await server.service.metrics().linkedPublishes
            let folder = server.folder + "/" + (links ? "linked" : "renamed")
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
            func send(_ name: String, _ conflict: UploadConflictPolicy) async throws -> RemoteEntry {
                try await server.service.uploadFile(profile: server.profile,
                    request: .init(directory: folder, name: name, conflict: conflict, partialName: UploadRequest.partialName(for: UUID()), limit: 1024 * 1024),
                    source: LocalFileTransferSource(url: local), started: { _, _ in }, progress: { _ in })
            }
            let first = try await send("a.bin", .fail)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: first.path)), bytes)
            let beside = try await send("a.bin", .keepBoth)
            XCTAssertEqual(beside.name, "a 2.bin")
            // A link that leads nowhere still has the name: stat says nothing is there, and the name is still refused.
            try FileManager.default.createSymbolicLink(atPath: folder + "/dangling.bin", withDestinationPath: folder + "/nowhere")
            let kept = try await send("dangling.bin", .keepBoth)
            XCTAssertEqual(kept.name, "dangling 2.bin")
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: folder + "/dangling.bin"), folder + "/nowhere")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), ["a 2.bin", "a.bin", "dangling 2.bin", "dangling.bin"],
                           "Each file has one name: its partial name went when it was linked")
            let after = await server.service.metrics().linkedPublishes
            XCTAssertEqual(after - before, links ? 3 : 0)
        }
    }

    #if os(macOS)
    func testUploadSurvivesRepeatedPostQuantumRekeys() async throws {
        let (port, logURL) = try await startLimitedSSHD(sessions: 10, options: ["LogLevel=DEBUG3", "RekeyLimit=32K"])
        let server = try await connected(name: "Upload across rekeys", port: port)
        var profile = server.profile
        profile.requiresPostQuantumKeyExchange = true
        _ = try await server.service.listDirectory(profile: profile, path: server.folder)
        // A whole window of pipelined writes can reach sshd before the client answers its first rekey.
        let bytes = Self.pattern(9 * 1024 * 1024 + 123)
        let local = try stage(bytes, modified: .now)
        let name = "rekey.bin"

        // Read only the exchanges during upload, between the two browsing requests.
        let log = try FileHandle(forReadingFrom: logURL)
        defer { try? log.close() }
        try log.seekToEnd()
        let entry = try await server.service.uploadFile(profile: profile,
            request: .init(directory: server.folder, name: name, conflict: .fail,
                           partialName: UploadRequest.partialName(for: UUID()), limit: UInt64(bytes.count)),
            source: LocalFileTransferSource(url: local), started: { _, _ in }, progress: { _ in })
        let uploadLog = String(decoding: try log.readToEnd() ?? Data(), as: UTF8.self)
        let lines = uploadLog.split(whereSeparator: \.isNewline)
        let completed = lines.filter { $0.contains("SSH2_MSG_NEWKEYS received") }.count
        XCTAssertGreaterThanOrEqual(completed, 2, "The upload must complete at least two rekeys")
        let algorithms = lines.compactMap { line in
            line.range(of: "kex: algorithm: ").flatMap { line[$0.upperBound...].split(separator: " ").first }
        }
        XCTAssertGreaterThanOrEqual(algorithms.count, completed)
        XCTAssertEqual(Set(algorithms), ["mlkem768x25519-sha256"])

        XCTAssertEqual(entry.path, server.folder + "/" + name)
        XCTAssertEqual(entry.size, UInt64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder), [name], "No partial copy is left")
        let listing = try await server.service.listDirectory(profile: profile, path: server.folder)
        XCTAssertEqual(listing.entries.map(\.name), [name])
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.bytesSent, bytes.count)
        XCTAssertEqual(metrics.connections, 1)
        let reported = await server.service.keyExchange(of: profile.id)
        XCTAssertEqual(reported, ConnectionKeyExchange(destination: "mlkem768x25519-sha256"))
    }

    /// A copy within one server reads over the channel it writes on, so a server that allows one channel can
    /// still copy a file from one of its folders to another, and continue one that was interrupted.
    func testACopyWithinAServerThatAllowsOneChannelNeedsNoSecond() async throws {
        let (port, logURL) = try await startLimitedSSHD(sessions: 1)
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "One-channel copy", port: port)
        let folder = try uploadFolder(in: fixture)
        let bytes = Self.pattern(5 * 1024 * 1024 + 3)
        let path = fixture.files + "/one-channel-source-" + UUID().uuidString + ".bin"
        try bytes.write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_000)], ofItemAtPath: path)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        // Browsing holds the only channel when the copy starts, as it does in the app.
        _ = try await service.listDirectory(profile: profile, path: folder)
        var source = RemoteFileTransferSource(service: service, profile: profile, path: path, canonicalRoot: fixture.files)
        source.sameConnection = true
        let offsets = Offsets()
        func copy(_ name: String, id: UUID, resume: TransferSourceVersion? = nil, batch: SnapshotTransferBatch) async throws -> RemoteEntry {
            try await service.uploadFile(profile: profile,
                request: .init(directory: folder, name: name, conflict: .fail, partialName: UploadRequest.partialName(for: id),
                               resumeVersion: resume, limit: 64 * 1024 * 1024),
                source: source, batch: batch, started: { await offsets.record($1) }, progress: { _ in })
        }
        let batch = SnapshotTransferBatch()
        let fresh = try await copy("fresh.bin", id: UUID(), batch: batch)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fresh.path)), bytes)
        // An interrupted copy continues: the comparison with the source is read over the same channel too.
        let id = UUID(), prefix = bytes.prefix(1024 * 1024 + 9)
        try prefix.write(to: URL(fileURLWithPath: folder + "/" + UploadRequest.partialName(for: id)))
        let version = try await service.transferVersion(profile: profile, path: path, canonicalRoot: fixture.files)
        let resumed = try await copy("resumed.bin", id: id, resume: version, batch: batch)
        await service.endSnapshotBatch(batch)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: resumed.path)), bytes)
        let starts = await offsets.values
        XCTAssertEqual(starts, [0, UInt64(prefix.count)])
        let copied = await service.metrics()
        XCTAssertEqual(copied.serverSideCopies, 2)
        XCTAssertEqual(copied.bytesSent, 0)
        // Browsing has its channel back afterwards, and everything went over one connection.
        let listing = try await service.listDirectory(profile: profile, path: folder)
        XCTAssertEqual(listing.entries.map(\.name).sorted(), ["fresh.bin", "resumed.bin"])
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertGreaterThanOrEqual(metrics.foregroundLoans, 1, "The copy borrowed browsing's channel: the server allows one")
        XCTAssertTrue(try String(contentsOf: logURL, encoding: .utf8).contains("no more sessions"), "The fixture must actually refuse a second channel")
    }

    func testALateCopyAdoptsACancelledPeersPendingOpenOnAOneSlotDestination() async throws {
        let (port, log) = try await startLimitedSSHD(sessions: 1)
        try await checkLateCopy(port: port, openings: [.withinGrace, .afterGrace])
        XCTAssertFalse(try String(contentsOf: log, encoding: .utf8).contains("no more sessions"))
    }

    func testALateCopyDoesNotInheritAnUnclaimedFailedOpen() async throws {
        let scripts = try temporaryFolder()
        let script = scripts.appendingPathComponent("sftp"), marker = scripts.appendingPathComponent("first").path
        try "#!/bin/sh\nif mkdir '\(marker)' 2>/dev/null; then exit 1; fi\nexec /usr/libexec/sftp-server\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let (port, _) = try await startLimitedSSHD(sessions: 3, options: ["ForceCommand=" + script.path])
        try await checkLateCopy(port: port, openings: [.failed(marker)])
    }

    private enum FirstOpen { case withinGrace, afterGrace, failed(String) }

    private func checkLateCopy(port: Int, openings: [FirstOpen]) async throws {
        let source = try await connected(name: "Late copy source")
        let bytes = Self.pattern(4_096), path = source.folder + "/source"
        try bytes.write(to: URL(fileURLWithPath: path))
        let local = LocalFileTransferSource(url: try stage(bytes, modified: .now))
        for opening in openings {
            let proxy = try await ReplyStallingProxy.start(target: port)
            addTeardownBlock { await proxy.stop() }
            defer { proxy.resumeReplies() }
            let destination = try await connected(name: "Late copy destination", port: proxy.port)
            let writer = destination.service, profile = destination.profile, folder = destination.folder
            let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let reads = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            // Authenticate without opening a browsing channel or recently closing a slot.
            var warm = UploadRequest(directory: folder, name: "warm", conflict: .fail,
                                     partialName: UploadRequest.partialName(for: UUID()), limit: 4_096)
            warm.overlapLimit = 0
            do {
                _ = try await writer.uploadFile(profile: profile, request: warm, source: local, batch: batch,
                    started: { _, _ in XCTFail("Unexpected warm-up OPEN") }, progress: { _ in })
                XCTFail("The warm-up should stop after authentication")
            } catch is TransferNeedsOwnSlot {}
            let before = await writer.metrics()
            XCTAssertEqual(before.connections, 1)
            XCTAssertEqual(before.sftpChannels, 0)
            await writer.setTransferTimings(idle: .seconds(5), closeGrace: .seconds(1))
            let described = LockedTestFlag(), release = LockedTestFlag(), opened = LockedList<String>()
            var remote = RemoteFileTransferSource(service: source.service, profile: source.profile, path: path, canonicalRoot: source.folder)
            remote.batch = reads
            let late = HeldCopyDescription(base: remote, described: described, release: release)
            func copy(_ name: String, from input: any TransferSource) -> Task<RemoteEntry, Error> {
                Task {
                    try await writer.uploadFile(profile: profile,
                        request: .init(directory: folder, name: name, conflict: .fail,
                                       partialName: UploadRequest.partialName(for: UUID()), limit: 4_096),
                        source: input, batch: batch, started: { _, _ in opened.add(name) }, progress: { _ in })
                }
            }
            proxy.stallReplies()
            let peer = copy("late", from: late), stopped = copy("stopped", from: remote)
            do {
                try await proxy.waitForHeldReplies()
                try await waitUntil { described.isSet }
                try await waitUntil { await writer.channelOpenWaiterCount(in: batch) == 1 }
                stopped.cancel()
                do { _ = try await stopped.value; XCTFail("The stopped copy completed") } catch is CancellationError {}
                let departed = await writer.channelOpenWaiterCount(in: batch)
                XCTAssertEqual(departed, 0)
                let unclaimed = await writer.hasPendingChannelOpen(in: batch)
                XCTAssertTrue(unclaimed)
                switch opening {
                case .failed(let marker):
                    // No claimant remains when the first subsystem exits.
                    // Admit the next file only after the service saw the error.
                    proxy.resumeReplies()
                    try await waitUntil(within: .seconds(5)) {
                        guard FileManager.default.fileExists(atPath: marker) else { return false }
                        return await !writer.hasPendingChannelOpen(in: batch)
                    }
                    XCTAssertTrue(proxy.hasConnectedClient)
                    _ = release.setOnce()
                case .withinGrace, .afterGrace:
                    _ = release.setOnce()
                    try await waitUntil(within: .seconds(2)) { await writer.channelOpenWaiterCount(in: batch) == 1 }
                    if case .afterGrace = opening { try await Task.sleep(for: .milliseconds(1_150)) }
                    XCTAssertTrue(proxy.hasConnectedClient)
                    let pending = await writer.metrics()
                    XCTAssertEqual(pending.sftpChannels, 1, "The original open must still own the only slot")
                    proxy.resumeReplies()
                }
                let result = try await peer.value
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: result.path)), bytes)
            } catch {
                proxy.resumeReplies()
                _ = release.setOnce()
                stopped.cancel(); peer.cancel()
                _ = await stopped.result; _ = await peer.result
                await source.service.endSnapshotBatch(reads)
                await writer.endSnapshotBatch(batch)
                throw error
            }
            await source.service.endSnapshotBatch(reads)
            await writer.endSnapshotBatch(batch)
            let after = await writer.metrics()
            XCTAssertEqual(after.connections, 1)
            if case .failed = opening { XCTAssertEqual(after.sftpChannels, 2) }
            else { XCTAssertEqual(after.sftpChannels, 1) }
            XCTAssertEqual(after.fileOperations, 1)
            XCTAssertEqual(after.bytesSent, bytes.count)
            XCTAssertEqual(opened.values, ["late"])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["late"])
        }
    }

    @MainActor func testCancelledOpenerReturnsALateLoanToACopyAlreadyWaitingForItsDescription() async throws {
        let (port, _) = try await startLimitedSSHD(sessions: 1)
        let proxy = try await ReplyStallingProxy.start(target: port)
        addTeardownBlock { await proxy.stop() }
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Late loan", port: proxy.port)
        let root = try uploadFolder(in: fixture), folder = try uploadFolder(in: fixture)
        let manager = try TransferManager(directory: temporaryURL())
        let admitted = LockedList<SnapshotTransferBatch>()
        let originals = ["stopped": Self.pattern(17), "waiting": Self.pattern(149), "next": Self.pattern(213)]
        var completed = [String]()
        func copy(_ name: String, conflict: UploadConflictPolicy = .fail) throws -> UUID {
            let data = try XCTUnwrap(originals[name]), path = root + "/" + name
            try data.write(to: URL(fileURLWithPath: path))
            return try manager.enqueueCopy(of: .init(name: name, path: path, kind: .file, size: UInt64(data.count)),
                from: profile, to: profile, directory: folder, conflict: conflict, service: service,
                onCompletion: { completed.append($0.filename) })
        }
        do {
            // Stall the reply to browsing's CLOSE, after the refusal but before
            // the replacement transfer channel can be attached to the batch.
            let first = try TransferChannelAdmission.$observer.withValue({ admitted.add($0) }) {
                try TransferChannelRefusal.$observer.withValue({ _ in proxy.stallReplies() }) { try copy("stopped") }
            }
            try await proxy.waitForHeldReplies()
            let batch = try XCTUnwrap(admitted.values.first)
            let second = try copy("waiting")
            _ = try copy("next", conflict: .keepBoth)
            XCTAssertEqual(manager.activeIDs, [first, second])
            try await waitUntil { await service.foregroundLoanWaiterCount == 1 }
            let opening = await service.channelOpenWaiterCount(in: batch)
            XCTAssertEqual(opening, 1)
            manager.cancel(first)
            try await waitUntil(within: .seconds(2)) { await service.channelOpenWaiterCount(in: batch) == 0 }
            let waiting = await service.foregroundLoanWaiterCount
            XCTAssertEqual(waiting, 1)
            XCTAssertTrue(proxy.hasConnectedClient)
            proxy.resumeReplies()
            try await waitUntil("The waiting copy and next group must both drain", within: .seconds(15)) {
                manager.activeID == nil
            }
        } catch {
            proxy.resumeReplies()
            await manager.interrupt(reason: "Test cleanup")
            throw error
        }
        XCTAssertEqual(manager.items.map(\.state), [.cancelled, .completed, .completed],
                       manager.items.compactMap(\.message).joined(separator: ", "))
        XCTAssertEqual(completed, ["waiting", "next"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), ["next", "waiting"])
        for (name, data) in originals {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: root + "/" + name)), data)
            if name != "stopped" { XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + name)), data) }
        }
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.serverSideCopies, 2)
        XCTAssertGreaterThanOrEqual(metrics.foregroundLoans, 3)
    }

    private func serverWithSlowExit(sessions: Int) async throws -> (port: Int, logURL: URL) {
        let slowExit = try temporaryFolder().appendingPathComponent("sftp")
        try "#!/bin/sh\n/usr/libexec/sftp-server\nexec </dev/null >/dev/null 2>&1\nsleep 1\n".write(to: slowExit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slowExit.path)
        return try await startLimitedSSHD(sessions: sessions, options: ["ForceCommand=" + slowExit.path])
    }

    func testLateCopyJoinsALiveWriterOrWaitsForItsOnlySlotWhenTheFirstCopyStops() async throws {
        let (port, _) = try await serverWithSlowExit(sessions: 1)
        let source = try await connected(name: "Late reader")
        let bytes = Self.pattern(4_096), path = source.folder + "/source"
        try bytes.write(to: URL(fileURLWithPath: path))
        for stopFirst in [false, true] {
            let proxy = try await ReplyStallingProxy.start(target: port)
            addTeardownBlock { await proxy.stop() }
            let destination = try await connected(name: "Live writer", port: proxy.port)
            let writer = destination.service, profile = destination.profile, folder = destination.folder
            await writer.setTransferTimings(idle: .seconds(30), closeGrace: .seconds(10))
            let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let reads = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            var remote = RemoteFileTransferSource(service: source.service, profile: source.profile, path: path, canonicalRoot: source.folder)
            remote.batch = reads
            let described = LockedTestFlag(), release = LockedTestFlag(), gate = ListingGate()
            let late = HeldCopyDescription(base: remote, described: described, release: release)
            let started = LockedList<String>(), queued = LockedTestFlag(), selected = LockedCount()
            let partial = UploadRequest.partialName(for: UUID())
            func copy(_ name: String, from input: any TransferSource) -> Task<RemoteEntry, Error> {
                Task {
                    try await writer.uploadFile(profile: profile,
                        request: .init(directory: folder, name: name, conflict: .fail,
                            partialName: name == "stopped" ? partial : UploadRequest.partialName(for: UUID()), limit: 4_096),
                        source: input, batch: batch, started: { _, _ in
                            started.add(name)
                            if name == "stopped" { await gate.wait() }
                        }, progress: { _ in })
                }
            }
            let stopped = copy("stopped", from: remote)
            let peer = TransferQueueing.$observer.withValue({ if $0 { _ = queued.setOnce() } }) {
                TransferChannelAdmission.$observer.withValue({ chosen in
                    guard chosen === batch else { return }
                    selected.increment()
                    // Synchronous cancellation in the former gap between
                    // selecting the live channel and joining its sharers.
                    if !stopFirst { stopped.cancel() }
                }) { copy("late", from: late) }
            }
            do {
                try await waitUntil { described.isSet && started.values == ["stopped"] }
                if stopFirst {
                    // Keep the only session slot occupied until B is waiting on
                    // its CLOSE. A's file callback is still held, even on cancel.
                    proxy.stallReplies()
                    stopped.cancel()
                    try await proxy.waitForHeldReplies()
                    _ = release.setOnce()
                    try await waitUntil(within: .seconds(2)) { queued.isSet }
                    XCTAssertEqual(selected.value, 0)
                    // Cancelling a second waiter must release just that file,
                    // without waiting for CLOSE or admitting the first waiter.
                    let events = LockedList<Bool>()
                    let withdrawing = TransferQueueing.$observer.withValue({ events.add($0) }) {
                        copy("withdrawn", from: remote)
                    }
                    defer { withdrawing.cancel() }
                    try await waitUntil(within: .seconds(2)) { events.values == [true] }
                    withdrawing.cancel()
                    try await waitUntil(within: .seconds(2)) { events.values == [true, false] }
                    do { _ = try await withdrawing.value; XCTFail("The cancelled waiter completed") } catch is CancellationError {}
                    XCTAssertTrue(proxy.hasConnectedClient)
                    XCTAssertEqual(selected.value, 0)
                    let closing = await writer.metrics()
                    XCTAssertEqual(closing.sftpChannels, 1)
                    proxy.resumeReplies()
                } else {
                    _ = release.setOnce()
                    try await waitUntil(within: .seconds(3)) { started.values == ["stopped", "late"] }
                    XCTAssertFalse(queued.isSet)
                }
                await gate.open()
                do { _ = try await stopped.value; XCTFail("The stopped copy completed") } catch is CancellationError {}
                let entry = try await peer.value
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
            } catch {
                proxy.resumeReplies()
                _ = release.setOnce()
                await gate.open()
                stopped.cancel(); peer.cancel()
                _ = await stopped.result; _ = await peer.result
                await source.service.endSnapshotBatch(reads)
                await writer.endSnapshotBatch(batch)
                throw error
            }
            await source.service.endSnapshotBatch(reads)
            await writer.endSnapshotBatch(batch)
            XCTAssertEqual(selected.value, 1)
            XCTAssertEqual(started.values, ["stopped", "late"])
            let after = await writer.metrics()
            XCTAssertEqual(after.connections, 1)
            XCTAssertEqual(after.sftpChannels, stopFirst ? 2 : 1)
            XCTAssertEqual(after.bytesSent, bytes.count)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + partial)), Data())
            try await writer.removePartialUpload(profile: profile, directory: folder, partialName: partial, restoring: nil)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["late"])
        }
    }

    @MainActor func testManagedUploadsWaitForTheOnlySlotBeforeChangingModeOrRemovingAPartial() async throws {
        let (port, _) = try await startLimitedSSHD(sessions: 1)
        for cancel in [false, true] {
            let proxy = try await ReplyStallingProxy.start(target: port)
            addTeardownBlock { await proxy.stop() }
            defer { proxy.resumeReplies() }
            let server = try await connected(name: "Managed upload handoff", port: proxy.port)
            let manager = try TransferManager(directory: temporaryURL())
            manager.setForeground(false)
            let existing = Data("original".utf8)
            try existing.write(to: URL(fileURLWithPath: server.folder + "/taken.txt"))
            let names = ["first", "large", "taken.txt", "last"]
            let bytes = [Self.pattern(8), Self.pattern(65_537), Self.pattern(300), Data()]
            for i in names.indices {
                try await manager.enqueueUpload(consuming: stage(bytes[i], modified: .now), named: names[i],
                                                to: server.profile, directory: server.folder,
                                                conflict: i == 2 ? .keepBoth : .fail, service: server.service)
            }
            let first = manager.items[0].id
            var held = false
            manager.didChange = { [weak manager] in
                guard !held, let manager, let row = manager.items.first,
                      cancel ? row.partialVersion != nil : row.state == .completed else { return }
                held = true
                // The first channel has no work left except closure. Withhold the
                // server's reply until the queue has had a chance to start another.
                proxy.stallReplies()
                if cancel { manager.cancel(first) }
            }
            manager.setForeground(true)
            try await proxy.waitForHeldReplies()
            XCTAssertTrue(held)
            XCTAssertEqual(manager.activeIDs, [first])
            XCTAssertTrue(manager.items.dropFirst().allSatisfy { $0.state == .queued })
            let blocked = await server.service.metrics()
            XCTAssertEqual(blocked.sftpChannels, 1, "No new OPEN before the only slot is released")
            proxy.resumeReplies()
            try await waitUntil { manager.activeID == nil }
            XCTAssertEqual(manager.items.map(\.state), [cancel ? .cancelled : .completed, .completed, .completed, .completed],
                           manager.items.compactMap(\.message).joined(separator: ", "))
            XCTAssertEqual(manager.items[2].filename, "taken 2.txt")
            var expected = ["taken.txt": existing, "large": bytes[1], "taken 2.txt": bytes[2], "last": bytes[3]]
            if !cancel { expected["first"] = bytes[0] }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder).sorted(), expected.keys.sorted())
            for (name, contents) in expected {
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/" + name)), contents)
            }
            let after = await server.service.metrics()
            XCTAssertEqual(after.connections, 1)
        }
    }

    @MainActor func testFailedDescriptionLeavesTheOnlySourceSlotReturnableAcrossCopyGroups() async throws {
        let (port, _) = try await startLimitedSSHD(sessions: 1)
        let from = try await ReplyStallingProxy.start(target: port)
        addTeardownBlock { await from.stop() }
        let to = try await ReplyStallingProxy.start(target: port)
        addTeardownBlock { await to.stop() }
        let fixture = try OpenSSHFixture(port: from.port), stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: "Missing copy source")
        try fixture.authorize(key.publicKey)
        try await stores.trustFixtureHost()
        try await stores.trustFixtureHost(port: to.port)
        let source = try await stores.profile(identity: key)
        var other = source
        other.id = UUID(); other.port = to.port
        var library = AppMetadata()
        library.identities = [key]; library.connections = [source, other]
        try await stores.metadata.save(library)
        let root = try uploadFolder(in: fixture)
        let names = ["first", "missing", "next", "last"]
        let bytes = names.indices.map { Self.pattern(173 + $0) }
        for index in [0, 2, 3] {
            try bytes[index].write(to: URL(fileURLWithPath: root + "/" + names[index]))
        }

        for (sameHost, duringOpen) in [(false, false), (false, true), (true, true)] {
            let pool = MultiHostFileService { stores.service() }
            addTeardownBlock { await pool.disconnect() }
            let target = sameHost ? source : other
            let reader = pool.host(source), writer = pool.host(target)
            let missing = root + "/missing"
            try bytes[1].write(to: URL(fileURLWithPath: missing))
            _ = try await reader.transferVersion(profile: source, path: missing, canonicalRoot: root)
            try FileManager.default.removeItem(atPath: missing)
            let first = try uploadFolder(in: fixture)
            // Three groups share a route and can hand off both batches.
            let folders = [first, first, try uploadFolder(in: fixture), try uploadFolder(in: fixture)]
            let manager = try TransferManager(directory: temporaryURL())
            manager.setForeground(false)
            var completed = [String]()
            func enqueue(_ index: Int) throws -> UUID {
                let name = names[index]
                let entry = RemoteEntry(name: name, path: root + "/" + name, kind: .file, size: UInt64(bytes[index].count))
                return try manager.enqueueCopy(of: entry, from: source, to: target, directory: folders[index],
                    service: pool, onCompletion: { completed.append($0.filename) })
            }
            let refused = LockedTestFlag(), retry = ListingGate()
            do {
                let a = try enqueue(0)
                if duringOpen {
                    // The metadata slot is still occupied as the first reader
                    // asks for its channel. Retire it before handling refusal.
                    TransferChannelRefusal.$observer.withValue({ _ in
                        if refused.setOnce() { await retry.wait() }
                    }) { manager.setForeground(true) }
                    try await waitUntil { refused.isSet }
                }
                let b = try enqueue(1)
                _ = try enqueue(2)
                _ = try enqueue(3)
                if !duringOpen {
                    // Hold both descriptions on the same channel. Keep the
                    // successful copy at the destination until its peer fails.
                    from.stallReplies()
                    to.stallReplies()
                    manager.setForeground(true)
                    try await from.waitForHeldReplies()
                    try await waitUntil { await reader.foregroundChannelUserCount == 2 }
                    from.resumeReplies()
                    try await to.waitForHeldReplies()
                }
                try await waitUntil { manager.items[1].state == .failed }
                XCTAssertEqual(manager.activeIDs, [a, b])
                XCTAssertEqual(manager.items.map(\.state), [.transferring, .failed, .queued, .queued])
                await retry.open()
                to.resumeReplies()
                try await waitUntil("All three compatible groups must drain", within: .seconds(20)) { manager.activeID == nil }
            } catch {
                from.resumeReplies(); to.resumeReplies()
                await retry.open()
                await manager.interrupt(reason: "Test cleanup")
                throw error
            }
            XCTAssertEqual(manager.items.map(\.state), [.completed, .failed, .completed, .completed],
                           manager.items.compactMap(\.message).joined(separator: ", "))
            XCTAssertEqual(completed, ["first", "next", "last"])
            let read = await reader.metrics(), written = await writer.metrics()
            XCTAssertEqual(read.connections, 1)
            XCTAssertEqual(written.connections, 1)
            XCTAssertGreaterThanOrEqual(read.foregroundLoans, 3)
            if sameHost { XCTAssertEqual(written.serverSideCopies, 3) }
            else {
                XCTAssertEqual(written.sftpChannels, 1, "Changing folders must not discard the healthy writer")
                XCTAssertEqual(written.bytesSent, bytes[0].count + bytes[2].count + bytes[3].count)
            }
            for index in [0, 2, 3] {
                let name = names[index]
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folders[index]), [name])
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folders[index] + "/" + name)), bytes[index])
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: root + "/" + name)), bytes[index])
            }
        }
    }

    @MainActor func testAChannelRetiredDuringAnOrdinaryLoanStillOwnsTheOnlySlotUntilClose() async throws {
        try await checkRetiredDescription(sessions: 1)
    }

    @MainActor func testTheNextGroupCanReplaceRetiredMetadataBesideAnIdleCopyChannel() async throws {
        try await checkRetiredDescription(sessions: 2)
    }

    @MainActor private func checkRetiredDescription(sessions: Int) async throws {
        let (port, log) = try await serverWithSlowExit(sessions: sessions)
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Loan during failure", port: port)
        let root = try uploadFolder(in: fixture), first = try uploadFolder(in: fixture), next = try uploadFolder(in: fixture)
        let manager = try TransferManager(directory: temporaryURL())
        let held = LockedTestFlag(), release = ListingGate(), refused = LockedCount()
        let data = ["valid": Self.pattern(521), "next": Self.pattern(827)]
        var completed = [String]()
        func enqueue(_ name: String, in folder: String) throws -> UUID {
            let path = root + "/" + name
            if let bytes = data[name] { try bytes.write(to: URL(fileURLWithPath: path)) }
            return try manager.enqueueCopy(of: .init(name: name, path: path, kind: .file, size: UInt64(data[name]?.count ?? 1)),
                from: profile, to: profile, directory: folder, service: service,
                onCompletion: { completed.append($0.filename) })
        }
        do {
            let missing = try ForegroundAdmission.$observer.withValue({ acquired in
                if acquired, held.setOnce() { await release.wait() }
            }) { try enqueue("missing", in: first) }
            try await waitUntil { held.isSet }
            let valid = try TransferChannelRefusal.$observer.withValue({ _ in refused.increment() }) {
                try enqueue("valid", in: first)
            }
            _ = try enqueue("next", in: next)
            if sessions == 1 {
                // The loan is already waiting for the cached channel.
                try await waitUntil(within: .seconds(5)) { await service.waitingForForegroundUsers }
                XCTAssertEqual(refused.value, 1)
            } else {
                // The second slot is now the idle copy channel. The next
                // group needs the first slot back to describe its source.
                try await waitUntil(within: .seconds(10)) { completed == ["valid"] }
                XCTAssertEqual(manager.items.map(\.state), [.transferring, .completed, .queued])
                let channels = await service.activeTransferChannelCount
                XCTAssertEqual(channels, 1)
                XCTAssertEqual(refused.value, 0)
            }
            let users = await service.foregroundChannelUserCount
            XCTAssertEqual(users, 1)
            XCTAssertEqual(manager.activeIDs, [missing, valid])
            await release.open()
            try await waitUntil(within: .seconds(20)) { manager.activeID == nil }
        } catch {
            await release.open()
            await manager.interrupt(reason: "Test cleanup")
            throw error
        }
        XCTAssertEqual(manager.items.map(\.state), [.failed, .completed, .completed],
                       manager.items.compactMap(\.message).joined(separator: ", "))
        XCTAssertEqual(completed, ["valid", "next"])
        for (name, folder) in [("valid", first), ("next", next)] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [name])
            let bytes = try XCTUnwrap(data[name])
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + name)), bytes)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: root + "/" + name)), bytes)
        }
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.serverSideCopies, 2)
        XCTAssertEqual(metrics.foregroundLoans, sessions == 1 ? 2 : 0)
        if sessions == 2 { XCTAssertEqual(metrics.sftpChannels, 3, "Only the metadata channel is replaced") }
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("no more sessions"))
    }

    @MainActor func testNextCopyCanDescribeItsSourceWhenEitherRetiredChannelDrains() async throws {
        let (port, log) = try await serverWithSlowExit(sessions: 2)
        for firstToDrain in [0, 1] {
            let (fixture, service, profile) = try await connectedToOpenSSH(name: "Two retired descriptions", port: port)
            let root = try uploadFolder(in: fixture), folders = try (0..<3).map { _ in try uploadFolder(in: fixture) }
            let manager = try TransferManager(directory: temporaryURL())
            let data = ["paused-0": Self.pattern(377), "paused-1": Self.pattern(449), "next": Self.pattern(529)]
            let fail = [ListingGate(), ListingGate()], drain = [ListingGate(), ListingGate()], describe = ListingGate()
            let gates = [fail[0], drain[0], fail[1], drain[1], describe], acquired = LockedCount()
            var completed = [String]()
            func enqueue(_ name: String, in folder: String) throws -> UUID {
                let path = root + "/" + name
                if let bytes = data[name] { try bytes.write(to: URL(fileURLWithPath: path)) }
                // The last returning task starts the next group. Use the same
                // observer for every admission and grant one description at a time.
                return try ForegroundAdmission.$observer.withValue({ hasChannel in
                    guard hasChannel else { return }
                    let index = acquired.add(1) - 1
                    if gates.indices.contains(index) { await gates[index].wait() }
                }) {
                    try manager.enqueueCopy(of: .init(name: name, path: path, kind: .file, size: UInt64(data[name]?.count ?? 1)),
                        from: profile, to: profile, directory: folder, service: service,
                        onCompletion: { completed.append($0.filename) })
                }
            }
            do {
                _ = try enqueue("missing-0", in: folders[0])
                for group in 0..<2 {
                    try await waitUntil { acquired.value == group * 2 + 1 }
                    let paused = try enqueue("paused-\(group)", in: folders[group])
                    try await waitUntil { acquired.value == group * 2 + 2 }
                    let users = await service.foregroundChannelUserCount
                    XCTAssertEqual(users, 2)
                    let next = try enqueue(group == 0 ? "missing-1" : "next", in: folders[group + 1])
                    await fail[group].open()
                    try await waitUntil { manager.items[group * 2].state == .failed }
                    XCTAssertEqual(manager.items[group * 2].message, RemoteFileError.notFound.localizedDescription)
                    manager.pause(paused)
                    try await waitUntil { manager.activeID == next }
                }
                try await waitUntil(within: .seconds(5)) { await service.retiredDirectoryWaiters == 1 }
                let channels = await service.activeTransferChannelCount
                XCTAssertEqual(channels, 0)
                XCTAssertEqual(acquired.value, 4)
                XCTAssertEqual(manager.items.map(\.state), [.failed, .paused, .failed, .paused, .transferring])

                // The next copy and an independent caller must both get the
                // freed slot while the other retired description is still held.
                let returned = LockedTestFlag()
                let probe = Task {
                    defer { _ = returned.setOnce() }
                    return try await service.transferVersion(profile: profile, path: root + "/next", canonicalRoot: root)
                }
                defer { probe.cancel() }
                try await waitUntil(within: .seconds(5)) { await service.retiredDirectoryWaiters == 2 }
                await drain[firstToDrain].open()
                try await waitUntil("both callers with the other channel still held", within: .seconds(8)) {
                    acquired.value == 5 && returned.isSet
                }
                let version = try await probe.value
                XCTAssertEqual(version.size, 529)
                let waiting = await service.retiredDirectoryWaiters
                XCTAssertEqual(waiting, 0)
                await drain[1 - firstToDrain].open()
                await describe.open()
                try await waitUntil(within: .seconds(15)) { manager.activeID == nil }
            } catch {
                for gate in gates { await gate.open() }
                await manager.interrupt(reason: "Test cleanup")
                throw error
            }
            XCTAssertEqual(manager.items.map(\.state), [.failed, .paused, .failed, .paused, .completed],
                           manager.items.compactMap(\.message).joined(separator: ", "))
            XCTAssertEqual(completed, ["next"])
            for folder in folders.prefix(2) { XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), []) }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folders[2]), ["next"])
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folders[2] + "/next")), data["next"])
            for (name, bytes) in data {
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: root + "/" + name)), bytes)
            }
            let metrics = await service.metrics()
            XCTAssertEqual(metrics.connections, 1)
            XCTAssertEqual(metrics.serverSideCopies, 1)
            XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("no more sessions"))
        }
    }

    @MainActor func testAPausedDescriptionKeepsItsRetiredSlotUntilTheReplyDrains() async throws {
        for slots in [1, 2] {
            let (port, log) = try await startLimitedSSHD(sessions: slots)
            let (fixture, service, profile) = try await connectedToOpenSSH(name: "Retired description", port: port)
            let root = try uploadFolder(in: fixture), first = try uploadFolder(in: fixture), next = try uploadFolder(in: fixture)
            let manager = try TransferManager(directory: temporaryURL())
            let grace = Duration.milliseconds(500)
            await service.setTransferTimings(idle: .seconds(15), closeGrace: grace)
            let missing = LockedTestFlag(), held = LockedTestFlag(), fail = ListingGate(), drain = ListingGate()
            let data = ["paused": Self.pattern(377), "valid": Self.pattern(449), "next": Self.pattern(529)]
            var completed = [String]()
            func enqueue(_ name: String, in folder: String) throws -> UUID {
                let path = root + "/" + name
                if let bytes = data[name] { try bytes.write(to: URL(fileURLWithPath: path)) }
                return try manager.enqueueCopy(of: .init(name: name, path: path, kind: .file, size: UInt64(data[name]?.count ?? 1)),
                    from: profile, to: profile, directory: folder, service: service,
                    onCompletion: { completed.append($0.filename) })
            }
            do {
                _ = try ForegroundAdmission.$observer.withValue({ acquired in
                    if acquired, missing.setOnce() { await fail.wait() }
                }) { try enqueue("missing", in: first) }
                try await waitUntil { missing.isSet }
                let paused = try ForegroundAdmission.$observer.withValue({ acquired in
                    if acquired, held.setOnce() { await drain.wait() }
                }) { try enqueue("paused", in: first) }
                try await waitUntil { held.isSet }
                let users = await service.foregroundChannelUserCount
                XCTAssertEqual(users, 2)
                if slots == 2 { _ = try enqueue("valid", in: first) }
                let last = try enqueue("next", in: next)
                if slots == 2 { try await waitUntil { completed == ["valid"] } }
                await fail.open()
                try await waitUntil { manager.items.first?.state == .failed }
                manager.pause(paused)
                try await waitUntil { manager.activeID == last }
                try await waitUntil(within: .seconds(5)) { await service.retiredDirectoryWaiters == 1 }
                // A second caller can leave the same wait immediately. Its
                // cancellation must not cost the next group its reservation.
                let probe = Task {
                    try await service.transferVersion(profile: profile, path: root + "/next", canonicalRoot: root)
                }
                defer { probe.cancel() }
                try await waitUntil(within: .seconds(5)) { await service.retiredDirectoryWaiters == 2 }
                probe.cancel()
                do { _ = try await probe.value; XCTFail("A cancelled probe completed") } catch is CancellationError {}
                try await waitUntil(within: .seconds(2)) { await service.retiredDirectoryWaiters == 1 }
                try await Task.sleep(for: grace + .milliseconds(350))
                let waiting = await service.retiredDirectoryWaiters
                XCTAssertEqual(waiting, 1)
                XCTAssertEqual(manager.activeID, last)
                XCTAssertEqual(manager.items.last?.state, .transferring)
                await drain.open()
                try await waitUntil(within: .seconds(10)) { manager.activeID == nil }
            } catch {
                await fail.open(); await drain.open()
                await manager.interrupt(reason: "Test cleanup")
                throw error
            }
            XCTAssertEqual(manager.items.map(\.state), slots == 1 ? [.failed, .paused, .completed] :
                            [.failed, .paused, .completed, .completed], manager.items.compactMap(\.message).joined(separator: ", "))
            XCTAssertEqual(completed, slots == 1 ? ["next"] : ["valid", "next"])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: first), slots == 1 ? [] : ["valid"])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: next), ["next"])
            for name in completed {
                let folder = name == "next" ? next : first
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + name)), data[name])
            }
            for (name, bytes) in data where name != "valid" || slots == 2 {
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: root + "/" + name)), bytes)
            }
            let metrics = await service.metrics()
            XCTAssertEqual(metrics.connections, 1)
            XCTAssertEqual(metrics.serverSideCopies, slots)
            XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("no more sessions"))
        }
    }

    @MainActor func testTwoHandlesAreEnoughForOverlappingSameServerCopies() async throws {
        let port = try await twoHandleServer()
        for copyData in [true, false] {
            try await checkHandleRefusals(port: port, copyData: copyData, action: .finish)
        }
    }

    @MainActor func testRefusedPairsCanPublishByRenameWithoutRemoveEvenWhenCopyDataIsDenied() async throws {
        let port = try await twoHandleServer(denying: "remove")
        for copyData in [true, false] {
            try await checkHandleRefusals(port: port, copyData: copyData, action: .finish, withoutRemove: true)
        }
        let fallback = try await twoHandleServer(denying: "remove,copy-data")
        try await checkHandleRefusals(port: fallback, copyData: true, action: .finish, withoutRemove: true, copyDataDenied: true)
    }

    func testAdmittedReaderStreamsAfterDeniedCopyDataAndNeverPublishesAShortRead() async throws {
        let port = try await twoHandleServer(denying: "remove,copy-data")
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Read first", port: port)
        await service.setPublishesWithHardLinks(false)
        let root = try uploadFolder(in: fixture), folder = try uploadFolder(in: fixture)
        let bytes = Self.pattern(65_541), path = root + "/source"
        try bytes.write(to: URL(fileURLWithPath: path))
        var source = RemoteFileTransferSource(service: service, profile: profile, path: path, canonicalRoot: root)
        source.sameConnection = true
        let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
        let opened = LockedList<String>(), starts = Offsets(), completed = LockedCount()
        let short = UploadRequest.partialName(for: UUID())
        do {
            try await CopyHandleAdmission.$observer.withValue({ name, event in
                if case .sourceOpened = event { opened.add(name) }
            }) {
                for name in ["whole", "short"] {
                    var request = UploadRequest(directory: folder, name: name, conflict: .fail,
                                                partialName: name == "short" ? short : UploadRequest.partialName(for: UUID()),
                                                limit: UInt64(bytes.count))
                    request.overlapLimit = request.limit
                    do {
                        let entry = try await service.uploadFile(profile: profile, request: request, source: source, batch: batch,
                            started: { _, offset in
                                await starts.record(offset)
                                if name == "short" {
                                    // The admitted reader is still open. Truncate its file in place.
                                    do { try Data([1]).write(to: URL(fileURLWithPath: path)) }
                                    catch { XCTFail("Could not truncate the source: \(error)") }
                                }
                            }, progress: { if $0.isComplete { completed.increment() } })
                        XCTAssertEqual(name, "whole")
                        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
                    } catch RemoteUploadError.sourceChanged where name == "short" {}
                }
            }
        } catch {
            await service.endSnapshotBatch(batch)
            throw error
        }
        await service.endSnapshotBatch(batch)
        let offsets = await starts.values, metrics = await service.metrics()
        XCTAssertEqual(opened.values, ["whole", "short"])
        XCTAssertEqual(offsets, [0, 0])
        XCTAssertEqual(completed.value, 1)
        XCTAssertEqual(metrics.serverSideCopies, 0)
        XCTAssertEqual(metrics.bytesSent, bytes.count)
        XCTAssertEqual(metrics.bytesReceived, bytes.count)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), [short, "whole"].sorted())
    }

    @MainActor func testCancellingARefusedCopyBeforeOrAfterClosePreservesItsPeers() async throws {
        let port = try await twoHandleServer()
        try await checkHandleRefusals(port: port, copyData: true, action: .cancelOpen)
        try await checkHandleRefusals(port: port, copyData: false, action: .cancelQueued)
    }

    @MainActor func testReadmittingARefusedCopyRechecksItsVersionAndFinalName() async throws {
        let port = try await twoHandleServer()
        try await checkHandleRefusals(port: port, copyData: true, action: .changeFiles)
    }

    @MainActor func testARefusedCopyNeverRemovesAReplacementEvenWhenItsSourceChanges() async throws {
        let port = try await twoHandleServer()
        try await checkHandleRefusals(port: port, copyData: true, action: .replacePartAndSource)
        try await checkHandleRefusals(port: port, copyData: false, action: .replacePart)
    }

    @MainActor func testTwoReadersOnAnotherHostDoNotStrandACopyWhereRemoveIsDenied() async throws {
        try await checkLimitedOpens(.copy)
    }

    @MainActor func testLocalUploadsRecoverFromARefusedExclusiveOpenOnATwoHandleServer() async throws {
        try await checkLimitedOpens(.upload)
    }

    @MainActor func testTruncatedAndRewrittenCrossProfileSourcesFailBeforeCreatingADestination() async throws {
        try await checkLimitedOpens(.changeSources)
    }

    private enum LimitedOpens { case copy, upload, changeSources }

    @MainActor private func checkLimitedOpens(_ action: LimitedOpens) async throws {
        let local = action == .upload
        let limited = try await twoHandleServer(denying: local ? "remove" : "")
        let fixture = try OpenSSHFixture(port: limited), stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: "Two handles")
        try fixture.authorize(key.publicKey)
        try await stores.trustFixtureHost()
        let source = try await stores.profile(identity: key)
        var target = source
        if !local {
            target.port = try await startLimitedSSHD(sessions: 4, options: ["Subsystem=sftp /usr/libexec/sftp-server -P remove"]).port
            target.id = UUID()
            target.name = "Rename only"
            try await stores.trustFixtureHost(port: target.port)
            var library = AppMetadata()
            library.identities = [key]; library.connections = [source, target]
            try await stores.metadata.save(library)
        }
        let pool = MultiHostFileService { stores.service() }
        addTeardownBlock { await pool.disconnect() }
        var writer = pool.host(target)
        await writer.setPublishesWithHardLinks(false)
        let root = try uploadFolder(in: fixture), folder = try uploadFolder(in: fixture)
        let probe = UploadRequest.partialName(for: UUID())
        try Data().write(to: URL(fileURLWithPath: root + "/" + probe))
        do {
            try await writer.removePartialUpload(profile: target, directory: root, partialName: probe, restoring: nil)
            XCTFail("The destination allowed REMOVE")
        } catch RemoteFileError.permissionDenied {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/" + probe))

        let manager = try TransferManager(directory: temporaryURL())
        let names = ["first", "second", "third"], data = [Self.pattern(65_536), Self.pattern(2_037), Self.pattern(513)]
        let modified = Date(timeIntervalSince1970: 1_790_000_000)
        let opened = LockedList<String>(), refused = LockedList<String>(), proceed = ListingGate()
        var completed = [String](), failures = [Error]()
        func enqueue(_ index: Int) async throws {
            let name = names[index], file = try stage(data[index], modified: modified)
            if local {
                try await manager.enqueueUpload(consuming: file, named: name, to: target, directory: folder, service: pool,
                                                onFailure: { error, _ in failures.append(error) },
                                                onCompletion: { completed.append($0.filename) })
            } else {
                let path = root + "/" + name
                try FileManager.default.moveItem(at: file, to: URL(fileURLWithPath: path))
                let entry = RemoteEntry(name: name, path: path, kind: .file, size: UInt64(data[index].count))
                try manager.enqueueCopy(of: entry, from: source, to: target, directory: folder, service: pool,
                                        onFailure: { error, _ in failures.append(error) },
                                        onCompletion: { completed.append($0.filename) })
            }
        }
        do {
            try await CopyHandleAdmission.$observer.withValue({ name, event in
                switch event {
                case .sourceOpened where !local, .destinationOpened where local:
                    opened.add(name)
                    await proceed.wait()
                case .sourceRefused where !local, .destinationRefused where local:
                    refused.add(name)
                default: XCTFail("Unexpected admission event for \(name)")
                }
            }) {
                try await enqueue(0)
                try await enqueue(1)
                try await waitUntil { opened.values.count == 2 }
                XCTAssertEqual(opened.values.sorted(), Array(names.prefix(2)))
                if action == .changeSources {
                    // Change the actual open files after the initial FSTAT.
                    let first = try FileHandle(forWritingTo: URL(fileURLWithPath: root + "/" + names[0]))
                    try first.truncate(atOffset: 7)
                    try first.close()
                    let path = root + "/" + names[1]
                    let second = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                    try second.write(contentsOf: Data([data[1][0] ^ 1]))
                    try second.close()
                    try FileManager.default.setAttributes([.modificationDate: modified.addingTimeInterval(60)], ofItemAtPath: path)
                } else {
                    try await enqueue(2)
                    try await waitUntil { refused.values.count == 1 && manager.items[2].state == .queued }
                    XCTAssertEqual(refused.values, [names[2]])
                    XCTAssertNil(manager.items[2].partialVersion)
                    XCTAssertEqual(manager.items[2].sentBytes, 0)
                }
                let parts = local ? manager.items.prefix(2).map { UploadRequest.partialName(for: $0.id) } : []
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), parts.sorted())
                await proceed.open()
                try await waitUntil { manager.activeID == nil }
            }
            if action == .changeSources {
                XCTAssertEqual(manager.items.map(\.state), [.failed, .failed])
                XCTAssertEqual(failures.compactMap { $0 as? RemoteUploadError }, [.sourceChanged, .sourceChanged])
                XCTAssertTrue(manager.items.allSatisfy { $0.sentBytes == 0 && $0.partialVersion == nil })
                XCTAssertTrue(refused.values.isEmpty)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [])
                // With no queued work the first drain closed both sessions and
                // retired the pool's host actors. The control gets a new writer.
                let rejected = await writer.metrics()
                XCTAssertEqual(rejected.bytesSent, 0)
                let replacement = pool.host(target)
                XCTAssertFalse(replacement === writer)
                writer = replacement
                await writer.setPublishesWithHardLinks(false)
                try await enqueue(2)
                try await waitUntil { manager.activeID == nil }
            }
        } catch {
            await proceed.open()
            await manager.interrupt(reason: "Test cleanup")
            throw error
        }
        let copied = action == .changeSources ? [2] : [0, 1, 2]
        XCTAssertEqual(failures.count, 3 - copied.count)
        XCTAssertEqual(completed.sorted(), copied.map { names[$0] })
        XCTAssertEqual(manager.arrivals(on: target.id, in: folder), copied.count)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), completed.sorted())
        for index in copied {
            XCTAssertEqual(manager.items[index].state, .completed)
            XCTAssertEqual(manager.items[index].sentBytes, UInt64(data[index].count))
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + names[index])), data[index])
            if !local { XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: root + "/" + names[index])), data[index]) }
        }
        let written = await writer.metrics()
        XCTAssertEqual(written.linkedPublishes, 0)
        XCTAssertEqual(written.bytesSent, copied.reduce(0) { $0 + data[$1].count })
    }

    @MainActor func testRefusedCrossProfileWriterChecksStagedBytesAndFolderAgainWhenAlone() async throws {
        let port = try await twoHandleServer(denying: "remove")
        let (fixture, writer, target) = try await connectedToOpenSSH(name: "Two writers", port: port)
        await writer.setPublishesWithHardLinks(false)
        let source = ConnectionProfile(name: "Scripted source", host: "source.example", username: "fixture", identityID: UUID())
        let folder = try uploadFolder(in: fixture), elsewhere = try uploadFolder(in: fixture), moved = folder + "-moved"
        addTeardownBlock { try? FileManager.default.removeItem(atPath: moved) }
        let manager = try TransferManager(directory: temporaryURL())
        let bytes = Self.pattern(32_769), service = StagedCopies(writer: writer, bytes: bytes)
        let peers = ["first", "second"], waiting = ["undated", "same-time", "unchanged", "redirect"]
        let refused = LockedList<String>()
        var completed = [String](), failures = [String: RemoteUploadError]()
        func enqueue(_ name: String) throws {
            let entry = RemoteEntry(name: name, path: "/source/" + name, kind: .file, size: UInt64(bytes.count))
            try manager.enqueueCopy(of: entry, from: source, to: target, directory: folder, service: service,
                onFailure: { error, _ in failures[name] = error as? RemoteUploadError },
                onCompletion: { completed.append($0.filename) })
        }
        do {
            for name in peers { try enqueue(name) }
            // Two acknowledged exclusive OPENs, neither yet allowed to WRITE.
            try await waitUntil { service.starts.values.count == peers.count }
            XCTAssertEqual(service.starts.values.sorted(), peers)
            try CopyHandleAdmission.$observer.withValue({ name, event in
                guard case .destinationRefused = event else { return XCTFail("Unexpected admission for \(name)") }
                refused.add(name)
            }) {
                for name in waiting { try enqueue(name) }
            }
            XCTAssertEqual(manager.activeIDs.count, peers.count + waiting.count)
            try await waitUntil {
                refused.values.count == waiting.count && manager.items.dropFirst(2).allSatisfy { $0.state == .queued }
            }
            XCTAssertEqual(refused.values.sorted(), waiting.sorted())
            XCTAssertEqual(service.groupReads.values.sorted(), (peers + waiting).sorted())
            XCTAssertTrue(manager.items.dropFirst(2).allSatisfy { $0.partialVersion == nil && $0.sentBytes == 0 })
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(),
                           manager.items.prefix(2).map(\.partialName).sorted())
            // Replace the last byte of two queued sources. One has no mtime.
            // The other retains its original whole-second timestamp.
            XCTAssertTrue(service.rewritten.setOnce())
            await service.write.open()
            try await waitUntil { service.soloReads.values.last == "redirect" }
            XCTAssertEqual(service.soloReads.values, waiting)
            try FileManager.default.moveItem(atPath: folder, toPath: moved)
            try FileManager.default.createSymbolicLink(atPath: folder, withDestinationPath: elsewhere)
            await service.finishRead.open()
            try await waitUntil { manager.activeID == nil }
        } catch {
            await service.write.open()
            await service.finishRead.open()
            await manager.interrupt(reason: "Test cleanup")
            throw error
        }
        let sent = peers + ["unchanged"], metrics = await writer.metrics()
        XCTAssertEqual(manager.items.map(\.state), [.completed, .completed, .failed, .failed, .completed, .failed],
                       manager.items.compactMap(\.message).joined(separator: ", "))
        XCTAssertEqual(failures, ["undated": .sourceChanged, "same-time": .sourceChanged, "redirect": .destinationMoved])
        XCTAssertEqual(service.starts.values.sorted(), sent.sorted())
        XCTAssertEqual(service.soloReads.values, waiting)
        XCTAssertEqual(completed.sorted(), sent.sorted())
        XCTAssertEqual(manager.arrivals(on: target.id, in: folder), sent.count)
        XCTAssertEqual(metrics.bytesSent, sent.count * bytes.count)
        XCTAssertEqual(metrics.linkedPublishes, 0)
        XCTAssertTrue(manager.items.allSatisfy { $0.partialVersion == nil })
        for item in manager.items {
            XCTAssertEqual(item.sentBytes, sent.contains(item.filename) ? UInt64(bytes.count) : 0)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: moved).sorted(), sent.sorted())
        for name in sent {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: moved + "/" + name)), service.original(name))
        }
    }

    /// A source that can omit mtime or keep it across a rewrite. All destination
    /// operations, including the refused exclusive OPENs, run against OpenSSH.
    private final class StagedCopies: OverlappedRemoteFileUploading {
        let supportsMultipleTransferHosts = true
        let writer: SFTPRemoteFileService
        let bytes: Data
        let starts = LockedList<String>(), groupReads = LockedList<String>(), soloReads = LockedList<String>()
        let rewritten = LockedTestFlag(), write = ListingGate(), finishRead = ListingGate()

        init(writer: SFTPRemoteFileService, bytes: Data) { self.writer = writer; self.bytes = bytes }

        func original(_ name: String) -> Data {
            var data = bytes
            data.replaceSubrange(0..<name.utf8.count, with: name.utf8)
            return data
        }
        func transferVersion(profile: ConnectionProfile, path: String, canonicalRoot: String) async throws -> TransferSourceVersion {
            .init(size: UInt64(bytes.count), modifiedAt: path == "/source/same-time" ? Date(timeIntervalSince1970: 1_790_000_000) : nil)
        }
        func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                        expecting version: TransferSourceVersion, batch: SnapshotTransferBatch?,
                        consume: @escaping @Sendable (Data) async throws -> Void) async throws {
            let name = RemotePath.name(of: path), sharing = try XCTUnwrap(batch).overlappingTransfers
            XCTAssertEqual(offset, 0)
            XCTAssertEqual(version.modifiedAt != nil, name == "same-time")
            var data = original(name)
            if rewritten.isSet, name == "undated" || name == "same-time" { data[data.count - 1] ^= 1 }
            if sharing {
                try await consume(data)
                groupReads.add(name)
            } else {
                // Different chunk boundaries must still match identical bytes.
                try await consume(Data(data.prefix(17)))
                soloReads.add(name)
                if name == "redirect" { await finishRead.wait() }
                try await consume(Data(data.dropFirst(17)))
            }
        }
        func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource, batch: SnapshotTransferBatch?,
                        started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
            let sharing = try XCTUnwrap(batch).overlappingTransfers
            return try await writer.uploadFile(profile: profile, request: request, source: source, batch: batch,
                started: { [starts, write] version, offset in
                    await started(version, offset)
                    starts.add(request.name)
                    if sharing { await write.wait() }
                }, progress: progress)
        }
        func endSnapshotBatch(_ batch: SnapshotTransferBatch) async { await writer.endSnapshotBatch(batch) }
        func readFileRange(profile: ConnectionProfile, path: String, canonicalRoot: String, offset: UInt64, count: Int) async throws -> Data {
            XCTFail("A refused OPEN has no partial to resume"); throw RemoteFileError.unsupportedFile
        }
        func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                        expecting version: TransferSourceVersion, consume: @escaping @Sendable (Data) async throws -> Void) async throws {
            XCTFail("Missing source batch"); throw RemoteFileError.unsupportedFile
        }
        func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                        started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
            XCTFail("Missing destination batch"); throw RemoteFileError.unsupportedFile
        }
        func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {
            XCTFail("A refused OPEN owns no partial")
        }
    }

    /// Three standard descriptors plus two files per SFTP subsystem. The SSH
    /// channel count is deliberately high enough for the metadata channel too.
    private func twoHandleServer(denying requests: String = "") async throws -> Int {
        let program = "/usr/libexec/sftp-server"
        guard FileManager.default.isExecutableFile(atPath: program) else { throw XCTSkip("No sftp-server to start with a limit") }
        let wrapper = try OpenSSHFixture().directory + "/copy-handles-\(UUID().uuidString).sh"
        let options = requests.isEmpty ? "" : " -P " + requests
        try Data("#!/bin/sh\nulimit -n 5 || exit 1\nexec \(program)\(options)\n".utf8).write(to: URL(fileURLWithPath: wrapper))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: wrapper) }
        return try await startLimitedSSHD(sessions: 4, options: ["Subsystem=sftp \(wrapper)"]).port
    }

    private enum HandleAction { case finish, cancelOpen, cancelQueued, changeFiles, replacePart, replacePartAndSource }

    @MainActor private func checkHandleRefusals(port: Int, copyData: Bool, action: HandleAction,
                                               withoutRemove: Bool = false, copyDataDenied: Bool = false) async throws {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: "Two handles", port: port)
        await service.setUsesServerCopyData(copyData)
        let root = try uploadFolder(in: fixture), folder = try uploadFolder(in: fixture)
        if withoutRemove {
            await service.setPublishesWithHardLinks(false)
            // Prove the control server really refuses REMOVE.
            let name = UploadRequest.partialName(for: UUID()), control = URL(fileURLWithPath: root + "/" + name)
            try Data().write(to: control)
            do {
                try await service.removePartialUpload(profile: profile, directory: root, partialName: name, restoring: nil)
                XCTFail("The fixture allowed REMOVE")
            } catch RemoteFileError.permissionDenied {}
            XCTAssertTrue(FileManager.default.fileExists(atPath: control.path))
        }
        let manager = try TransferManager(directory: temporaryURL())
        let names = ["first", "second", "third"]
        var data = [Self.pattern(1_031), Self.pattern(2_045), Self.pattern(513)]
        let occupant = Data("A file created while waiting".utf8)
        let opened = LockedList<String>(), refused = LockedList<String>()
        let write = ListingGate(), closeFirst = ListingGate(), closeSecond = ListingGate()
        let changed = action == .changeFiles || action == .replacePartAndSource
        let replaced = action == .replacePart || action == .replacePartAndSource
        var completed = [String](), failures = [Error]()
        func enqueue(_ index: Int) throws -> UUID {
            let name = names[index], path = root + "/" + name
            try data[index].write(to: URL(fileURLWithPath: path))
            let entry = RemoteEntry(name: name, path: path, kind: .file, size: UInt64(data[index].count))
            return try manager.enqueueCopy(of: entry, from: profile, to: profile, directory: folder, service: service,
                                           onFailure: { error, _ in failures.append(error) },
                                           onCompletion: { completed.append($0.filename) })
        }
        do {
            let first = try CopyHandleAdmission.$observer.withValue({ name, event in
                switch event {
                case .sourceOpened:
                    opened.add(name)
                    await write.wait()
                case .destinationRefused:
                    refused.add(name)
                    await (name == names[0] ? closeFirst : closeSecond).wait()
                case .sourceRefused, .destinationOpened:
                    XCTFail("Unexpected cross-profile or local admission for \(name)")
                }
            }) {
                let id = try enqueue(0)
                _ = try enqueue(1)
                return id
            }
            // Both source OPENs are acknowledged before either exclusive OPEN.
            // A third member now gets a definite refusal of its source.
            try await waitUntil { opened.values.count == 2 }
            XCTAssertEqual(opened.values.sorted(), Array(names.prefix(2)))
            let third = try enqueue(2)
            XCTAssertTrue(manager.isActive(third))
            try await waitUntil { manager.items[2].state == .queued }
            XCTAssertNil(manager.items[2].partialVersion)
            await write.open()
            try await waitUntil { refused.values.count == 2 }
            XCTAssertEqual(refused.values.sorted(), Array(names.prefix(2)))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [])
            XCTAssertTrue(manager.items.allSatisfy { $0.sentBytes == 0 && $0.partialVersion == nil })
            if action == .cancelOpen { manager.cancel(first) }
            await closeFirst.open()
            if action != .cancelOpen {
                try await waitUntil { manager.items[0].state == .queued }
                XCTAssertNil(manager.items[0].partialVersion)
                if action == .cancelQueued { manager.cancel(first) }
                if replaced {
                    let part = UploadRequest.partialName(for: first)
                    try occupant.write(to: URL(fileURLWithPath: folder + "/" + part))
                }
                if changed {
                    data[0].append(0xA5)
                    try data[0].write(to: URL(fileURLWithPath: root + "/" + names[0]))
                    try occupant.write(to: URL(fileURLWithPath: folder + "/" + names[2]))
                }
            }
            await closeSecond.open()
            try await waitUntil { manager.activeID == nil }
        } catch {
            await write.open(); await closeFirst.open(); await closeSecond.open()
            await manager.interrupt(reason: "Test cleanup")
            throw error
        }
        let copied: [Int]
        switch action {
        case .finish:
            copied = [0, 1, 2]
            XCTAssertEqual(manager.items.map(\.state), [.completed, .completed, .completed])
        case .cancelOpen, .cancelQueued:
            copied = [1, 2]
            XCTAssertEqual(manager.items.map(\.state), [.cancelled, .completed, .completed])
        case .replacePart:
            copied = [1, 2]
            XCTAssertEqual(manager.items.map(\.state), [.failed, .completed, .completed])
            XCTAssertEqual(failures.compactMap { $0 as? RemoteUploadError }, [.refused])
        case .changeFiles, .replacePartAndSource:
            copied = [1]
            XCTAssertEqual(manager.items.map(\.state), [.failed, .completed, .failed])
            XCTAssertEqual(failures.compactMap { $0 as? RemoteUploadError }, [.sourceChanged, .destinationExists(names[2])])
            XCTAssertTrue(manager.items[2].nameTaken)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + names[2])), occupant)
        }
        XCTAssertEqual(failures.count, changed ? 2 : replaced ? 1 : 0)
        XCTAssertEqual(completed, copied.map { names[$0] })
        XCTAssertEqual(manager.arrivals(on: profile.id, in: folder), copied.count)
        XCTAssertTrue(manager.items.allSatisfy { $0.partialVersion == nil })
        var expected = completed + (changed ? [names[2]] : [])
        if replaced {
            let part = UploadRequest.partialName(for: manager.items[0].id)
            expected.append(part)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + part)), occupant)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), expected.sorted())
        for index in names.indices {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: root + "/" + names[index])), data[index])
            XCTAssertEqual(manager.items[index].sentBytes, copied.contains(index) ? UInt64(data[index].count) : 0)
            if copied.contains(index) {
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + names[index])), data[index])
            }
        }
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        if withoutRemove { XCTAssertEqual(metrics.linkedPublishes, 0) }
        let serverCopy = copyData && !copyDataDenied
        for index in copied {
            XCTAssertEqual(manager.items[index].copyRoute, serverCopy ? .directOnServer : .relayedThroughDevice)
        }
        XCTAssertEqual(metrics.serverSideCopies, serverCopy ? copied.count : 0)
        let streamed = serverCopy ? 0 : copied.reduce(0) { $0 + data[$1].count }
        XCTAssertEqual(metrics.bytesSent, streamed)
        XCTAssertEqual(metrics.bytesReceived, streamed)
    }

    func testCopyReaderWaitsForGrantedAndRetiredDescriptionsOnTheOnlySlot() async throws {
        try await checkReaderAdmission([.granted, .retired])
    }

    func testWaitingForTheSourceSlotPreservesTheDestinationIdleBudget() async throws {
        try await checkReaderAdmission([.lent, .draining])
    }

    private enum ReaderSchedule { case granted, retired, lent, draining }

    private func checkReaderAdmission(_ schedules: [ReaderSchedule]) async throws {
        let (port, _) = try await startLimitedSSHD(sessions: 1)
        for schedule in schedules {
            let acquired = schedule == .retired || schedule == .draining
            let proxy = schedule == .lent ? try await ReplyStallingProxy.start(target: port) : nil
            if let proxy { addTeardownBlock { await proxy.stop() } }
            let source = try await connected(name: "Granted reader", port: proxy?.port ?? port)
            let target = try await connected(name: "Granted writer")
            let next = try uploadFolder(in: OpenSSHFixture())
            let reader = source.service, writer = target.service
            let reads = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let writes = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let grace = Duration.seconds(1)
            let idle = Duration.seconds(schedule == .lent ? 4 : schedule == .draining ? 2 : 30)
            await reader.setTransferTimings(idle: idle, closeGrace: grace)
            await writer.setTransferTimings(idle: idle, closeGrace: grace)
            if proxy != nil { await reader.setTransferWindow(floor: 1, limit: 1) }
            let names = ["leader", "granted", "ready", "next"]
            let parts = names.map { _ in UploadRequest.partialName(for: UUID()) }
            let bytes = names.indices.map { Self.pattern(1_024 + $0) }
            let inputs = try names.indices.map { index -> RemoteFileTransferSource in
                let path = source.folder + "/" + names[index]
                if !acquired || index != 0 { try bytes[index].write(to: URL(fileURLWithPath: path)) }
                var remote = RemoteFileTransferSource(service: reader, profile: source.profile, path: path, canonicalRoot: source.folder)
                remote.batch = reads
                return remote
            }
            let reading = LockedCount(), finish = LockedTestFlag(), granted = LockedTestFlag()
            let describe = ListingGate(), stream = ListingGate(), started = LockedList<String>()
            func copy(_ index: Int) -> Task<RemoteEntry, Error> {
                let input: any TransferSource
                if index == 0 { input = HeldUploadRead(base: inputs[0], arrived: reading, release: finish) }
                else { input = inputs[index] }
                let name = names[index], folder = index == 3 ? next : target.folder
                return Task {
                    try await writer.uploadFile(profile: target.profile,
                        request: .init(directory: folder, name: name, conflict: .fail,
                                       partialName: parts[index], limit: 4_096),
                        source: input, batch: writes, started: { _, _ in
                            started.add(name)
                            if index == 2 { await stream.wait() }
                        }, progress: { _ in })
                }
            }
            let waits = LockedList<Bool>()
            // Described and ready to stream before the slot is lent.
            let ready = TransferQueueing.$observer.withValue({ waits.add($0) }) { copy(2) }
            var jobs = [ready]
            do {
                try await waitUntil { started.values == ["ready"] }
                if !acquired {
                    jobs.append(copy(0))
                    try await waitUntil { reading.value == 1 }
                }
                let peer = ForegroundAdmission.$observer.withValue({ hasChannel in
                    if acquired == hasChannel, granted.setOnce() { await describe.wait() }
                }) { copy(1) }
                jobs.append(peer)
                if acquired {
                    // Retire a channel the granted description still owns. The
                    // missing file must fail before touching the destination.
                    try await waitUntil { granted.isSet }
                    do { _ = try await copy(0).value; XCTFail("The missing file was copied") }
                    catch RemoteFileError.notFound {}
                    let cached = await reader.foregroundChannelUserCount
                    XCTAssertEqual(cached, 0)
                    await stream.open()
                } else {
                    // Queue a description first, then a reader. Returning the
                    // loan grants the description before either task resumes.
                    try await waitUntil { await reader.foregroundLoanWaiterCount == 1 }
                    if proxy != nil { await describe.open() }
                    await stream.open()
                    try await waitUntil { await reader.foregroundLoanWaiterCount == 2 }
                    if let proxy {
                        // Two live intervals, each below four seconds. Only
                        // the queued reader sees their sum with no progress.
                        try await Task.sleep(for: .milliseconds(2_300))
                        proxy.stallReplies()
                        _ = finish.setOnce()
                        let partial = URL(fileURLWithPath: target.folder + "/" + parts[0])
                        try await waitUntil(within: .seconds(3)) {
                            proxy.heldReplyBytes > 0 && (try? Data(contentsOf: partial)) == bytes[0]
                        }
                        try await Task.sleep(for: .milliseconds(2_300))
                        XCTAssertEqual(waits.values, [true])
                        proxy.resumeReplies()
                    } else {
                        _ = finish.setOnce()
                    }
                    try await waitUntil { granted.isSet }
                }
                if proxy == nil {
                    try await waitUntil("A granted user must be drained before OPEN", within: .seconds(5)) {
                        await reader.waitingForForegroundUsers
                    }
                    if schedule == .draining {
                        // Both reader and writer have started their timers.
                        try await waitUntil { waits.values == [true] }
                        try await Task.sleep(for: idle + .milliseconds(250))
                        XCTAssertEqual(waits.values, [true])
                    } else if acquired {
                        try await Task.sleep(for: grace + .milliseconds(150))
                    }
                    let stillWaiting = await reader.waitingForForegroundUsers
                    let open = await reader.activeTransferChannelCount
                    XCTAssertTrue(stillWaiting)
                    XCTAssertEqual(open, 0)
                    await describe.open()
                }
                for job in jobs { _ = try await job.value }
                let events = waits.values
                XCTAssertFalse(events.isEmpty)
                XCTAssertEqual(events, Array(repeating: [true, false], count: events.count / 2).flatMap { $0 })
                // Hand both batches to another group in a different folder.
                _ = try await copy(3).value
            } catch {
                proxy?.resumeReplies()
                _ = finish.setOnce()
                await describe.open(); await stream.open()
                for job in jobs { job.cancel() }
                for job in jobs { _ = await job.result }
                await reader.endSnapshotBatch(reads)
                await writer.endSnapshotBatch(writes)
                throw error
            }
            await reader.endSnapshotBatch(reads)
            await writer.endSnapshotBatch(writes)
            let valid = acquired ? [1, 2, 3] : [0, 1, 2, 3]
            XCTAssertEqual(started.values.sorted(), valid.map { names[$0] }.sorted())
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.folder).sorted(),
                           valid.dropLast().map { names[$0] }.sorted())
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: next), ["next"])
            for index in valid {
                let folder = index == 3 ? next : target.folder
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + names[index])), bytes[index])
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: inputs[index].path)), bytes[index])
            }
            let read = await reader.metrics(), written = await writer.metrics()
            XCTAssertEqual(read.connections, 1)
            XCTAssertEqual(written.connections, 1)
            XCTAssertEqual(written.sftpChannels, 1)
            XCTAssertEqual(written.bytesSent, valid.reduce(0) { $0 + bytes[$1].count })
        }
    }

    func testCancellingTheOnlyQueuedReaderPreservesALiveDescriptionOnTheSameLogin() async throws {
        enum Withdrawal: CaseIterable { case beforeRefusal, waiting, retired, retiredDuringRefusal }
        let (port, _) = try await startLimitedSSHD(sessions: 1)
        for point in Withdrawal.allCases {
            let holdRefusal = point == .beforeRefusal || point == .retiredDuringRefusal
            let proxy = try await ReplyStallingProxy.start(target: port)
            addTeardownBlock { await proxy.stop() }
            let source = try await connected(name: "Occupied source", port: proxy.port)
            let target = try await connected(name: "Waiting writer")
            let reader = source.service, writer = target.service
            let reads = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let writes = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let grace = Duration.seconds(1)
            await reader.setTransferTimings(idle: .seconds(30), closeGrace: grace)
            let names = ["stopped", "describing", "next"], next = try uploadFolder(in: OpenSSHFixture())
            let bytes = names.indices.map { Self.pattern(1_024 + $0) }
            let parts = names.map { _ in UploadRequest.partialName(for: UUID()) }
            let inputs = try names.indices.map { index -> RemoteFileTransferSource in
                let path = source.folder + "/" + names[index]
                try bytes[index].write(to: URL(fileURLWithPath: path))
                var input = RemoteFileTransferSource(service: reader, profile: source.profile, path: path, canonicalRoot: source.folder)
                input.batch = reads
                return input
            }
            let started = LockedList<String>(), acquired = LockedTestFlag(), refused = LockedTestFlag()
            let stream = ListingGate(), describe = ListingGate(), handleRefusal = ListingGate()
            func copy(_ index: Int) -> Task<RemoteEntry, Error> {
                Task {
                    try await writer.uploadFile(profile: target.profile,
                        request: .init(directory: index == 2 ? next : target.folder, name: names[index],
                                       conflict: .fail, partialName: parts[index], limit: 4_096),
                        source: inputs[index], batch: writes, started: { _, _ in
                            started.add(names[index])
                            if index == 0 { await stream.wait() }
                        }, progress: { _ in })
                }
            }
            let waits = LockedList<Bool>()
            let stopped = TransferQueueing.$observer.withValue({ waits.add($0) }) {
                TransferChannelRefusal.$observer.withValue({ _ in
                    if holdRefusal, refused.setOnce() { await handleRefusal.wait() }
                }) { copy(0) }
            }
            func retireDescription() async throws {
                do {
                    _ = try await reader.transferVersion(profile: source.profile, path: source.folder + "/missing",
                                                         canonicalRoot: source.folder)
                    XCTFail("The missing source was described")
                } catch RemoteFileError.notFound {}
                let cached = await reader.foregroundChannelUserCount
                XCTAssertEqual(cached, 0)
            }
            var jobs = [stopped]
            do {
                try await waitUntil { started.values == ["stopped"] }
                let peer = ForegroundAdmission.$observer.withValue({ hasChannel in
                    if hasChannel, acquired.setOnce() { await describe.wait() }
                }) { copy(1) }
                jobs.append(peer)
                try await waitUntil { acquired.isSet }
                if point == .retired { try await retireDescription() }
                await stream.open()
                if holdRefusal {
                    try await waitUntil(within: .seconds(5)) { refused.isSet }
                    if point == .retiredDuringRefusal { try await retireDescription() }
                } else {
                    try await waitUntil(within: .seconds(5)) { await reader.waitingForForegroundUsers }
                    try await waitUntil(within: .seconds(5)) { waits.values == [true] }
                }
                // The only withheld replies now belong to the peer's real
                // description. Its metadata budget is longer than close grace.
                proxy.stallReplies()
                await describe.open()
                try await waitUntil(within: .seconds(5)) { proxy.heldReplyBytes > 0 }
                stopped.cancel()
                try await waitUntil(within: .seconds(2)) { await reader.channelOpenWaiterCount(in: reads) == 0 }
                if point == .retiredDuringRefusal {
                    // Start the unclaimed-open grace first. The held peer
                    // cannot issue its channel CLOSE until we release it.
                    try await Task.sleep(for: .milliseconds(200))
                    let pending = await reader.hasPendingChannelOpen(in: reads)
                    XCTAssertTrue(pending)
                }
                await handleRefusal.open()
                do { _ = try await stopped.value; XCTFail("The stopped reader completed") } catch is CancellationError {}
                XCTAssertEqual(waits.values, holdRefusal ? [] : [true, false])
                try await waitUntil(within: .seconds(2)) { await !reader.hasPendingChannelOpen(in: reads) }
                try await Task.sleep(for: grace + .milliseconds(150))
                let waiting = await reader.waitingForForegroundUsers
                XCTAssertFalse(waiting)
                XCTAssertTrue(proxy.hasConnectedClient)
                proxy.resumeReplies()
                _ = try await peer.value
                _ = try await copy(2).value
            } catch {
                proxy.resumeReplies()
                for job in jobs { job.cancel() }
                await handleRefusal.open(); await stream.open(); await describe.open()
                for job in jobs { _ = await job.result }
                await reader.endSnapshotBatch(reads)
                await writer.endSnapshotBatch(writes)
                throw error
            }
            await reader.endSnapshotBatch(reads)
            await writer.endSnapshotBatch(writes)
            let read = await reader.metrics(), written = await writer.metrics()
            XCTAssertEqual(read.connections, 1)
            XCTAssertEqual(written.connections, 1)
            XCTAssertEqual(written.fileOperations, 2)
            XCTAssertEqual(written.bytesSent, bytes[1].count + bytes[2].count)
            XCTAssertEqual(started.values, names)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target.folder + "/" + parts[0])), Data())
            try await writer.removePartialUpload(profile: target.profile, directory: target.folder, partialName: parts[0], restoring: nil)
            for index in 1...2 {
                let folder = index == 1 ? target.folder : next
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [names[index]])
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + names[index])), bytes[index])
            }
        }
    }

    /// The next group's descriptions must be able to borrow the only slot back. Exercise
    /// server-side copying, same-channel streaming and separate source/destination sessions.
    @MainActor func testManagedCopyGroupsReturnTheOnlyChannelForTheNextDescriptions() async throws {
        let (port, _) = try await startLimitedSSHD(sessions: 1)
        let fixture = try OpenSSHFixture(port: port), stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: "Grouped copies")
        try fixture.authorize(key.publicKey)
        try await stores.trustFixtureHost()
        let source = try await stores.profile(identity: key)
        var target = source
        target.id = UUID()
        target.name = "Second connection"
        var library = AppMetadata()
        library.identities = [key]; library.connections = [source, target]
        try await stores.metadata.save(library)

        let root = try uploadFolder(in: fixture)
        let count = TransferManager.filesAtOnce + 2
        var expected = [String: Data]()
        for index in 0..<count {
            let name = "source-\(index).bin"
            let bytes = Self.pattern(index == 0 ? 0 : index * 91)
            try bytes.write(to: URL(fileURLWithPath: root + "/" + name))
            expected[name] = bytes
        }
        for (same, copyData) in [(true, true), (true, false), (false, false)] {
            let pool = MultiHostFileService { stores.service() }
            addTeardownBlock { await pool.disconnect() }
            let destination = same ? source : target
            let reader = pool.host(source), writer = pool.host(destination)
            await writer.setUsesServerCopyData(copyData)
            let folder = try uploadFolder(in: fixture)
            let manager = try TransferManager(directory: temporaryURL())
            manager.setForeground(false)
            for name in expected.keys.sorted() {
                let bytes = try XCTUnwrap(expected[name])
                let entry = RemoteEntry(name: name, path: root + "/" + name, kind: .file, size: UInt64(bytes.count))
                try manager.enqueueCopy(of: entry, from: source, to: destination, directory: folder, service: pool)
            }
            manager.setForeground(true)
            XCTAssertEqual(manager.activeIDs.count, TransferManager.filesAtOnce)
            try await waitUntil { manager.activeID == nil }
            XCTAssertEqual(manager.items.map(\.state), Array(repeating: .completed, count: count),
                           manager.items.compactMap(\.message).joined(separator: ", "))
            let read = await reader.metrics(), written = await writer.metrics()
            XCTAssertEqual(read.connections, 1)
            XCTAssertEqual(written.connections, 1)
            XCTAssertGreaterThanOrEqual(read.foregroundLoans, 1)
            XCTAssertEqual(written.serverSideCopies, copyData ? count - 1 : 0)
            for item in manager.items {
                let expectedRoute: CopyRoute? = item.sentBytes == 0 ? nil : (copyData ? .directOnServer : .relayedThroughDevice)
                XCTAssertEqual(item.copyRoute, expectedRoute)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), expected.keys.sorted())
            for (name, bytes) in expected {
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + name)), bytes)
            }
        }
    }
    #endif

    /// A server without `posix-rename@openssh.com` replaces by moving the old file aside first, so that no
    /// failure part-way leaves the folder without either file.
    func testReplacingWithoutPosixRenameMovesTheOldFileAsideAndLeavesNothingBehind() async throws {
        let server = try await connected(name: "Upload replace fallback")
        await server.service.setReplacesWithPosixRename(false)
        let existing = Data("old contents\n".utf8), replacement = Self.pattern(150_000)
        let path = server.folder + "/report.bin"
        try existing.write(to: URL(fileURLWithPath: path))
        let local = try stage(replacement, modified: .now)
        func replace(id: UUID) async throws -> RemoteEntry {
            try await server.service.uploadFile(profile: server.profile,
                request: .init(directory: server.folder, name: "report.bin", conflict: .replace, partialName: UploadRequest.partialName(for: id), limit: 1024 * 1024),
                source: LocalFileTransferSource(url: local), started: { _, _ in }, progress: { _ in })
        }
        let entry = try await replace(id: UUID())
        XCTAssertEqual(entry.name, "report.bin")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), replacement)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder), ["report.bin"], "Neither the partial copy nor the old file is left")

        // An earlier attempt that moved the old file aside and stopped there: the new file takes the free
        // name, and what was moved aside is removed.
        let id = UUID()
        let aside = server.folder + "/" + String(UploadRequest.partialName(for: id).dropLast(".part".count)) + ".old"
        try FileManager.default.moveItem(atPath: path, toPath: aside)
        _ = try await replace(id: id)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), replacement)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder), ["report.bin"])

        // The same, and someone has since put another file under the name. The file already moved aside is
        // not moved over: the newcomer goes aside under a name of its own, and both go once the new file is named.
        let again = UUID()
        let stem = server.folder + "/" + String(UploadRequest.partialName(for: again).dropLast(".part".count))
        try FileManager.default.removeItem(atPath: path)
        try existing.write(to: URL(fileURLWithPath: stem + ".old"))
        try Data("put there since".utf8).write(to: URL(fileURLWithPath: path))
        _ = try await replace(id: again)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), replacement)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder), ["report.bin"])

        // Giving up on a Replace that stopped after moving the old file aside puts that file back.
        let abandoned = UUID()
        let moved = server.folder + "/" + String(UploadRequest.partialName(for: abandoned).dropLast(".part".count)) + ".old"
        try FileManager.default.removeItem(atPath: path)
        try existing.write(to: URL(fileURLWithPath: moved))
        try Data("partial".utf8).write(to: URL(fileURLWithPath: server.folder + "/" + UploadRequest.partialName(for: abandoned)))
        try await server.service.removePartialUpload(profile: server.profile, directory: server.folder,
                                                     partialName: UploadRequest.partialName(for: abandoned), restoring: "report.bin")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), existing, "The old file has its name again")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder), ["report.bin"])
        // With its name taken meanwhile, it stays where it was moved to: nothing is written over to put it back.
        try FileManager.default.moveItem(atPath: path, toPath: moved)
        try Data("put there since".utf8).write(to: URL(fileURLWithPath: path))
        try await server.service.removePartialUpload(profile: server.profile, directory: server.folder,
                                                     partialName: UploadRequest.partialName(for: abandoned), restoring: "report.bin")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("put there since".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: moved)), existing)
        try FileManager.default.removeItem(atPath: moved)

        // A link is replaced itself; what it led to is untouched.
        let target = server.folder + "/target.bin"
        try existing.write(to: URL(fileURLWithPath: target))
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        _ = try await replace(id: UUID())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), existing)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), replacement)
    }

    func testAnInterruptedUploadContinuesOnlyWhileItsSourceAndPartialCopyStillMatch() async throws {
        let server = try await connected(name: "Upload resume")
        let bytes = Self.pattern(24 * 1024 * 1024)
        let local = try stage(bytes, modified: Date(timeIntervalSince1970: 1_790_000_000))
        let id = UUID(), partial = server.folder + "/" + UploadRequest.partialName(for: id)
        let offsets = Offsets(), versions = Versions()
        func upload(resuming version: TransferSourceVersion?, source: (any TransferSource)? = nil) async throws -> RemoteEntry {
            try await server.service.uploadFile(profile: server.profile,
                request: .init(directory: server.folder, name: "archive.bin", conflict: .fail, partialName: UploadRequest.partialName(for: id),
                               resumeVersion: version, limit: 64 * 1024 * 1024),
                source: source ?? LocalFileTransferSource(url: local),
                started: { await versions.record($0); await offsets.record($1) }, progress: { _ in })
        }
        // The source's bytes stop arriving a third of the way through, and the transfer is then cancelled.
        let stalled = StallingSource(base: LocalFileTransferSource(url: local), limit: 8 * 1024 * 1024)
        let first = Task { try await upload(resuming: nil, source: stalled) }
        try await waitUntil("some of the file is on the server") {
            ((try? FileManager.default.attributesOfItem(atPath: partial)[.size] as? NSNumber)?.intValue ?? 0) >= 4 * 1024 * 1024
        }
        first.cancel()
        do {
            _ = try await first.value
            XCTFail("A cancelled upload must not finish")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.folder + "/archive.bin"), "Nothing appears under the real name until it is whole")
        let kept = try Data(contentsOf: URL(fileURLWithPath: partial))
        XCTAssertGreaterThan(kept.count, 0)
        XCTAssertLessThan(kept.count, bytes.count)
        XCTAssertEqual(kept, bytes.prefix(kept.count), "The partial copy is a prefix of the source")
        let recordedVersions = await versions.values
        let version = try XCTUnwrap(recordedVersions.first)

        // Unchanged source and matching partial copy: only the missing bytes are sent.
        let before = await server.service.metrics()
        let entry = try await upload(resuming: version)
        let after = await server.service.metrics()
        var last = await offsets.values.last
        XCTAssertEqual(last, UInt64(kept.count))
        XCTAssertEqual(after.bytesSent - before.bytesSent, bytes.count - kept.count)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial))

        // Altered final bytes are not trusted: the copy starts again.
        try FileManager.default.removeItem(atPath: entry.path)
        var altered = kept; altered[altered.count - 1] ^= 0xFF
        try altered.write(to: URL(fileURLWithPath: partial))
        _ = try await upload(resuming: version)
        last = await offsets.values.last
        XCTAssertEqual(last, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)

        // A partial copy longer than the source is never continued.
        try FileManager.default.removeItem(atPath: entry.path)
        try (bytes + Data([1])).write(to: URL(fileURLWithPath: partial))
        _ = try await upload(resuming: version)
        last = await offsets.values.last
        XCTAssertEqual(last, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)

        // A source with another modification time is another file, even at the same size.
        try FileManager.default.removeItem(atPath: entry.path)
        let prefix = bytes.prefix(6 * 1024 * 1024 + 17)
        try prefix.write(to: URL(fileURLWithPath: partial))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_003_600)], ofItemAtPath: local.path)
        _ = try await upload(resuming: version)
        last = await offsets.values.last
        XCTAssertEqual(last, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/archive.bin")), bytes)

        // A link planted under the partial name is removed, never written through.
        try FileManager.default.removeItem(atPath: entry.path)
        let victim = server.folder + "/victim.bin"
        try prefix.write(to: URL(fileURLWithPath: victim))
        try FileManager.default.createSymbolicLink(atPath: partial, withDestinationPath: victim)
        let current = try LocalFileTransferSource.version(of: local)
        _ = try await upload(resuming: current)
        last = await offsets.values.last
        XCTAssertEqual(last, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: victim)), prefix, "The link's target is untouched")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: server.folder + "/archive.bin")), bytes)
    }

    /// A source that supplies bytes slowly leaves the write window unfilled, and its confirmations must still
    /// count: the transfer shows progress and is not taken for one that has stopped.
    func testASlowSourceKeepsItsTransferAliveAndReportsWhatTheServerConfirmed() async throws {
        let server = try await connected(name: "Upload slow source")
        await server.service.setTransferTimings(idle: .milliseconds(1_200), closeGrace: .seconds(1))
        await server.service.setProgressInterval(.zero)
        let bytes = Self.pattern(12 * 16 * 1024)
        let local = try stage(bytes, modified: .now)
        // Twelve chunks, far fewer than the window, over about twice the idle limit.
        let slow = PacedSource(base: LocalFileTransferSource(url: local), chunk: 16 * 1024, pause: .milliseconds(200))
        let reports = Offsets()
        let entry = try await server.service.uploadFile(profile: server.profile,
            request: .init(directory: server.folder, name: "trickle.bin", conflict: .fail, partialName: UploadRequest.partialName(for: UUID()), limit: 1024 * 1024),
            source: slow, started: { _, _ in }, progress: { await reports.record($0.receivedBytes) })
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
        let seen = await reports.values
        XCTAssertGreaterThan(Set(seen).count, 4, "Progress follows the confirmations as they arrive: \(seen)")
        XCTAssertEqual(seen, seen.sorted())
    }

    /// A copy's source is read on a channel of its own, with its own deadline. A destination slower than the
    /// source leaves reads already answered waiting to be taken on; that wait is the destination's, and the
    /// source must not be taken for one that has stopped.
    func testACopyToASlowDestinationDoesNotTimeOutItsSource() async throws {
        let server = try await connected(name: "Copy slow destination")
        await server.service.setTransferTimings(idle: .seconds(2), closeGrace: .seconds(1))
        let bytes = Self.pattern(30 * 64 * 1024)
        let path = server.fixture + "/files/slow-destination-" + UUID().uuidString + ".bin"
        try bytes.write(to: URL(fileURLWithPath: path))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let root = server.fixture + "/files"
        let version = try await server.service.transferVersion(profile: server.profile, path: path, canonicalRoot: root)
        let taken = Collected()
        // Every read is answered at once; taking the bytes on lasts more than twice the idle limit.
        try await server.service.streamFile(profile: server.profile, path: path, canonicalRoot: root, from: 0, expecting: version) { chunk in
            try await Task.sleep(for: .milliseconds(150))
            await taken.append(chunk)
        }
        let received = await taken.data
        XCTAssertEqual(received, bytes)
    }

    /// When the source does give up with the destination still taking a chunk on, the destination is stopped
    /// with it and says only that it was stopped. The copy must end as timed out, which keeps its bytes for
    /// Retry, and not as cancelled, which removes them. A copy that is cancelled still ends as cancelled.
    func testACopyWhoseSourceGivesUpIsTimedOutAndNotCancelled() async throws {
        let server = try await connected(name: "Copy source gives up")
        let path = server.fixture + "/files/source-gives-up-" + UUID().uuidString + ".bin"
        try Self.pattern(4 * 64 * 1024).write(to: URL(fileURLWithPath: path))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let root = server.fixture + "/files"
        let version = try await server.service.transferVersion(profile: server.profile, path: path, canonicalRoot: root)
        // A destination that holds its first chunk until it is stopped.
        let copy: @Sendable (Collected) async throws -> Void = { held in
            try await server.service.streamFile(profile: server.profile, path: path, canonicalRoot: root, from: 0, expecting: version) { chunk in
                await held.append(chunk)
                try await Task.sleep(for: .seconds(300))
            }
        }

        await server.service.setTransferTimings(idle: .seconds(3), closeGrace: .seconds(1))
        let heldAtTheLimit = Collected()
        do {
            try await copy(heldAtTheLimit)
            XCTFail("The copy finished")
        } catch {
            if case RemoteFileError.timedOut = error {} else { XCTFail("A source that gave up reported \(error)") }
        }
        let reached = await heldAtTheLimit.data
        XCTAssertFalse(reached.isEmpty, "The destination was holding a chunk when the source gave up")

        await server.service.setTransferTimings(idle: .seconds(60), closeGrace: .seconds(1))
        let heldWhenCancelled = Collected()
        let cancelled = Task { try await copy(heldWhenCancelled) }
        try await waitUntil("the destination holds a chunk") { await !heldWhenCancelled.data.isEmpty }
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("The copy finished")
        } catch {
            XCTAssertTrue(error is CancellationError, "A cancelled copy reported \(error)")
        }
    }

    /// Disconnect closes a connection without cancelling what is using it. A transfer on it must end with an
    /// error, as one whose network has gone does: one left waiting would hold the queue's only slot for good.
    func testATransferWhoseConnectionIsClosedUnderItFailsAndDoesNotWait() async throws {
        let server = try await connected(name: "Upload closed under it")
        await server.service.setProgressInterval(.zero)
        let local = try stage(Self.pattern(96 * 16 * 1024), modified: .now)
        let big = server.fixture + "/files/closed-under-it-" + UUID().uuidString + ".bin"
        XCTAssertTrue(FileManager.default.createFile(atPath: big, contents: nil))
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: big))
        try handle.truncate(atOffset: 1024 * 1024 * 1024); try handle.close()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: big) }
        var copied = RemoteFileTransferSource(service: server.service, profile: server.profile, path: big, canonicalRoot: server.fixture + "/files")
        copied.sameConnection = true
        let sources: [(String, any TransferSource, Bool, Int)] = [
            ("a slow upload", PacedSource(base: LocalFileTransferSource(url: local), chunk: 16 * 1024, pause: .milliseconds(50)), false, 64 * 1024),
            ("a slow upload on a queue's channel", PacedSource(base: LocalFileTransferSource(url: local), chunk: 16 * 1024, pause: .milliseconds(50)), true, 64 * 1024),
            ("a copy within the server", copied, true, 8 * 1024 * 1024),
        ]
        for (what, source, batched, enough) in sources {
            let id = UUID(), partial = server.folder + "/" + UploadRequest.partialName(for: id)
            let request = UploadRequest(directory: server.folder, name: "closed-\(id).bin", conflict: .fail, partialName: UploadRequest.partialName(for: id),
                                        limit: 2 * 1024 * 1024 * 1024)
            let batch = SnapshotTransferBatch()
            let transfer = Task {
                if batched {
                    return try await server.service.uploadFile(profile: server.profile, request: request, source: source, batch: batch,
                                                               started: { _, _ in }, progress: { _ in })
                }
                return try await server.service.uploadFile(profile: server.profile, request: request, source: source, started: { _, _ in }, progress: { _ in })
            }
            try await waitUntil("part of \(what) is on the server") {
                ((try? FileManager.default.attributesOfItem(atPath: partial)[.size] as? NSNumber)?.intValue ?? 0) >= enough
            }
            await server.service.disconnect()
            // Only the watchdog cancels it, so a cancellation means it was still waiting. Nothing here waits
            // for the network: the bound is for a loaded machine.
            let watchdog = Task { try await Task.sleep(for: .seconds(60)); transfer.cancel() }
            do {
                _ = try await transfer.value
                XCTFail("\(what) finished over a closed connection")
            } catch {
                XCTAssertFalse(transfer.isCancelled, "\(what) was still waiting a minute after its connection closed")
                if case RemoteFileError.connectionEnded = error {} else { XCTFail("\(what): \(error)") }
            }
            watchdog.cancel()
            await server.service.endSnapshotBatch(batch)
        }
    }

    func testAFolderThatLeadsElsewhereIsRefusedAndOnlyItsOwnPartialNamesAreRemoved() async throws {
        let server = try await connected(name: "Upload boundary")
        let local = try stage(Self.pattern(10_000), modified: .now)
        let alias = server.fixture + "/upload-alias-" + UUID().uuidString
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: server.folder)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: alias) }
        func upload(to directory: String, name: String = "report.bin") async throws {
            _ = try await server.service.uploadFile(profile: server.profile,
                request: .init(directory: directory, name: name, conflict: .fail, partialName: UploadRequest.partialName(for: UUID()), limit: 1024 * 1024),
                source: LocalFileTransferSource(url: local), started: { _, _ in }, progress: { _ in })
        }
        do {
            try await upload(to: alias)
            XCTFail("A folder that is a link must be refused")
        } catch RemoteUploadError.destinationMoved {}
        do {
            try await upload(to: server.folder + "/missing")
            XCTFail("A missing folder must be refused")
        } catch RemoteFileError.notFound {}
        for name in ["../escape.bin", "a/b.bin", "..", "", ".rf-upload-anything", "bad\u{0}name"] {
            do {
                try await upload(to: server.folder, name: name)
                XCTFail("\(name.debugDescription) is not one name")
            } catch RemoteUploadError.invalidName {}
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder), [])

        // A folder moved away while the bytes were on their way, with a link left in its place, still takes
        // them: the file was opened in it. It is asked about again once they are there, and nothing is named.
        let moving = server.fixture + "/files/upload-moving-" + UUID().uuidString, moved = moving + "-moved"
        try FileManager.default.createDirectory(atPath: moving, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: moving); try? FileManager.default.removeItem(atPath: moved) }
        do {
            _ = try await server.service.uploadFile(profile: server.profile,
                request: .init(directory: moving, name: "report.bin", conflict: .fail, partialName: UploadRequest.partialName(for: UUID()), limit: 1024 * 1024),
                source: LocalFileTransferSource(url: local), started: { _, _ in
                    // Long enough for an answer asked for before this to have come back.
                    try? await Task.sleep(for: .milliseconds(300))
                    try? FileManager.default.moveItem(atPath: moving, toPath: moved)
                    try? FileManager.default.createSymbolicLink(atPath: moving, withDestinationPath: moved)
                }, progress: { _ in })
            XCTFail("A folder that was moved during the transfer must be refused")
        } catch RemoteUploadError.destinationMoved {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved + "/report.bin"))

        // Removal takes only a name this app makes, in a folder that is still where it was.
        let id = UUID(), partial = server.folder + "/" + UploadRequest.partialName(for: id)
        try Data("partial".utf8).write(to: URL(fileURLWithPath: partial))
        try Data("keep".utf8).write(to: URL(fileURLWithPath: server.folder + "/keep.txt"))
        do {
            try await server.service.removePartialUpload(profile: server.profile, directory: server.folder, partialName: "keep.txt", restoring: nil)
            XCTFail("Only a partial name may be removed")
        } catch RemoteUploadError.invalidName {}
        do {
            try await server.service.removePartialUpload(profile: server.profile, directory: alias, partialName: UploadRequest.partialName(for: id), restoring: nil)
            XCTFail("A redirected folder must be refused")
        } catch RemoteUploadError.destinationMoved {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial))
        try await server.service.removePartialUpload(profile: server.profile, directory: server.folder, partialName: UploadRequest.partialName(for: id), restoring: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial))
        // Already gone is not an error, and browsing's channel is still usable afterwards.
        try await server.service.removePartialUpload(profile: server.profile, directory: server.folder, partialName: UploadRequest.partialName(for: id), restoring: nil)
        let listing = try await server.service.listDirectory(profile: server.profile, path: server.folder)
        XCTAssertEqual(listing.entries.map(\.name), ["keep.txt"])
    }

    @MainActor func testRedirectDuringCrossProfileReadLeavesBothDestinationsUntouched() async throws {
        let fixture = try OpenSSHFixture(), stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: "Redirect during copy")
        try fixture.authorize(key.publicKey)
        try await stores.trustFixtureHost()
        let source = try await stores.profile(identity: key)
        var target = source
        target.id = UUID()
        target.name = "Redirected destination"
        var library = AppMetadata()
        library.identities = [key]; library.connections = [source, target]
        try await stores.metadata.save(library)
        let pool = MultiHostFileService { stores.service() }
        addTeardownBlock { await pool.disconnect() }
        let reader = pool.host(source), writer = pool.host(target)
        let root = try uploadFolder(in: fixture), folder = try uploadFolder(in: fixture)
        let moved = folder + "-moved", elsewhere = try uploadFolder(in: fixture)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: moved) }
        let bytes = Self.pattern(65_536), name = "copy.bin", path = root + "/" + name
        try bytes.write(to: URL(fileURLWithPath: path))
        let entry = RemoteEntry(name: name, path: path, kind: .file, size: UInt64(bytes.count))
        let manager = try TransferManager(directory: temporaryURL())
        let opened = LockedTestFlag(), proceed = ListingGate()
        var started = false, failures = [Error]()
        manager.didChange = { [weak manager] in
            if manager?.items.first?.partialVersion != nil { started = true }
        }
        do {
            _ = try CopyHandleAdmission.$observer.withValue({ file, event in
                guard case .sourceOpened = event else { return XCTFail("Unexpected admission for \(file)") }
                XCTAssertEqual(file, name)
                XCTAssertTrue(opened.setOnce())
                await proceed.wait()
            }) {
                try manager.enqueueCopy(of: entry, from: source, to: target, directory: folder, service: pool,
                                        onFailure: { error, _ in failures.append(error) })
            }
            try await waitUntil { opened.isSet }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [])
            try FileManager.default.moveItem(atPath: folder, toPath: moved)
            try FileManager.default.createSymbolicLink(atPath: folder, withDestinationPath: elsewhere)
            await proceed.open()
            try await waitUntil { manager.activeID == nil }
        } catch {
            await proceed.open()
            await manager.interrupt(reason: "Test cleanup")
            throw error
        }
        let read = await reader.metrics(), written = await writer.metrics()
        XCTAssertEqual(read.bytesReceived, bytes.count)
        XCTAssertEqual(written.bytesSent, 0)
        XCTAssertFalse(started)
        XCTAssertEqual(failures.compactMap { $0 as? RemoteUploadError }, [.destinationMoved])
        XCTAssertEqual(manager.items.map(\.state), [.failed])
        XCTAssertNil(manager.items[0].partialVersion)
        XCTAssertEqual(manager.items[0].sentBytes, 0)
        XCTAssertEqual(manager.arrivals(on: target.id, in: folder), 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: moved), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere), [])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
    }

    func testACopyBetweenTwoConnectionsStreamsExactBytesWhileBothStayConnected() async throws {
        let fixture = try OpenSSHFixture()
        let stores = try OpenSSHStores(fixture: fixture)
        let key = try await stores.identity.generate(name: "Copy between connections")
        try fixture.authorize(key.publicKey)
        try await stores.trustFixtureHost()
        // Two connections to the fixture stand for two servers: each has its own session.
        let source = ConnectionProfile(name: "Source", host: "127.0.0.1", port: fixture.port, username: fixture.username,
                                       identityID: key.id, startingDirectory: fixture.files)
        let destination = ConnectionProfile(name: "Destination", host: "127.0.0.1", port: fixture.port, username: fixture.username,
                                            identityID: key.id, startingDirectory: fixture.files)
        var library = AppMetadata()
        library.identities = [key]; library.connections = [source, destination]
        try await stores.metadata.save(library)
        let pool = MultiHostFileService { stores.service() }
        addTeardownBlock { await pool.disconnect() }
        let folder = try uploadFolder(in: fixture)
        let bytes = Self.pattern(9 * 1024 * 1024 + 99)
        let original = fixture.files + "/copy-source-" + UUID().uuidString + ".bin"
        try bytes.write(to: URL(fileURLWithPath: original))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_000)], ofItemAtPath: original)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: original) }

        let listed = try await pool.listDirectory(profile: source, path: fixture.files)
        let entry = try XCTUnwrap(listed.entries.first { $0.path == original }).selectedForTransfer
        let remote = RemoteFileTransferSource(service: pool, profile: source, path: entry.path, canonicalRoot: entry.selectionRoot)
        let copied = try await pool.uploadFile(profile: destination,
            request: .init(directory: folder, name: "copied.bin", conflict: .fail, partialName: UploadRequest.partialName(for: UUID()), limit: 64 * 1024 * 1024),
            source: remote, started: { _, _ in }, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copied.path)), bytes)
        let sourceMetrics = await pool.host(source).metrics(), destinationMetrics = await pool.host(destination).metrics()
        XCTAssertEqual(sourceMetrics.connections, 1)
        XCTAssertEqual(destinationMetrics.connections, 1)
        XCTAssertEqual(destinationMetrics.bytesSent, bytes.count)
        XCTAssertGreaterThanOrEqual(sourceMetrics.bytesReceived, bytes.count)
        let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: copied.path)[.modificationDate] as? Date)
        XCTAssertEqual(modified.timeIntervalSince1970, 1_790_000_000, accuracy: 1)

        // A partial copy of an unchanged source continues: its end is compared with the source's bytes.
        let id = UUID(), prefix = bytes.prefix(2 * 1024 * 1024 + 5)
        try prefix.write(to: URL(fileURLWithPath: folder + "/" + UploadRequest.partialName(for: id)))
        let version = try await remote.describe()
        let offsets = Offsets()
        let resumed = try await pool.uploadFile(profile: destination,
            request: .init(directory: folder, name: "resumed.bin", conflict: .fail, partialName: UploadRequest.partialName(for: id),
                           resumeVersion: version, limit: 64 * 1024 * 1024),
            source: remote, started: { await offsets.record($1) }, progress: { _ in })
        let resumedAt = await offsets.values
        XCTAssertEqual(resumedAt, [UInt64(prefix.count)])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: resumed.path)), bytes)

        // A source rewritten while it was read, at the same length, is not the file that was described.
        let rewritten = RewrittenSource(base: remote, path: original, bytes: Data(bytes.reversed()))
        do {
            _ = try await pool.uploadFile(profile: destination,
                request: .init(directory: folder, name: "rewritten.bin", conflict: .fail, partialName: UploadRequest.partialName(for: UUID()), limit: 64 * 1024 * 1024),
                source: rewritten, started: { _, _ in }, progress: { _ in })
            XCTFail("A copy of a source that changed under it must not be named")
        } catch RemoteUploadError.sourceChanged {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/rewritten.bin"))
        try bytes.write(to: URL(fileURLWithPath: original))

        // The source is bounded by the folder it was chosen from: a link out of it is refused.
        let outside = RemoteFileTransferSource(service: pool, profile: source, path: fixture.files + "/outside-export.txt", canonicalRoot: fixture.files)
        do {
            _ = try await pool.uploadFile(profile: destination,
                request: .init(directory: folder, name: "outside.txt", conflict: .fail, partialName: UploadRequest.partialName(for: UUID()), limit: 1024),
                source: outside, started: { _, _ in }, progress: { _ in })
            XCTFail("A source that leads outside its folder must be refused")
        } catch RemoteDocumentLinkError.outsideConnection {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/outside.txt"))

        // Closing one connection leaves the other open.
        await pool.closeSession(of: source.id)
        let still = try await pool.listDirectoryInBackground(profile: destination, path: folder)
        XCTAssertNotNil(still, "The destination's session is still there to list over")
        let closed = try await pool.listDirectoryInBackground(profile: source, path: fixture.files)
        XCTAssertNil(closed, "A closed connection is never reopened for background work")
    }

    // MARK: Fixture

    private struct Connected {
        let service: SFTPRemoteFileService
        let profile: ConnectionProfile
        let fixture: String
        /// An empty folder of this test's own, by its canonical path.
        let folder: String
    }

    private func connected(name: String, port: Int? = nil) async throws -> Connected {
        let (fixture, service, profile) = try await connectedToOpenSSH(name: name, port: port)
        let folder = try uploadFolder(in: fixture)
        return Connected(service: service, profile: profile, fixture: fixture.directory, folder: folder)
    }

    private func uploadFolder(in fixture: OpenSSHFixture) throws -> String {
        let folder = fixture.files + "/uploads-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: folder) }
        return folder
    }

    private func stage(_ bytes: Data, modified: Date) throws -> URL {
        let url = temporaryURL()
        try bytes.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    /// Bytes that differ at every offset a chunk boundary could fall on.
    static func pattern(_ count: Int) -> Data {
        var bytes = Data(count: count)
        bytes.withUnsafeMutableBytes { buffer in
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15
            for index in 0..<buffer.count {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                buffer[index] = UInt8(truncatingIfNeeded: state >> 33)
            }
        }
        return bytes
    }
}

/// A scripted remote source without a modification time. The destination is a real SFTP server.
private struct UndatedCopy: RemoteFileUploading, RemoteFileStreaming {
    let destination: SFTPRemoteFileService
    let bytes: Data
    var takeName: (@Sendable () throws -> Void)?
    let requests = LockedList<UploadRequest>(), offsets = LockedList<UInt64>()
    func transferVersion(profile: ConnectionProfile, path: String, canonicalRoot: String) async throws -> TransferSourceVersion {
        .init(size: UInt64(bytes.count), modifiedAt: nil)
    }
    func readFileRange(profile: ConnectionProfile, path: String, canonicalRoot: String, offset: UInt64, count: Int) async throws -> Data {
        XCTFail("The old bytes cannot be used for resume")
        throw RemoteUploadError.sourceChanged
    }
    func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                    expecting version: TransferSourceVersion, consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        offsets.add(offset)
        try await consume(bytes)
        try takeName?()
    }
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        requests.add(request)
        return try await destination.uploadFile(profile: profile, request: request, source: source, started: started, progress: progress)
    }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {
        try await destination.removePartialUpload(profile: profile, directory: directory, partialName: partialName, restoring: name)
    }
}

private actor Offsets {
    private(set) var values: [UInt64] = []
    func record(_ offset: UInt64) { values.append(offset) }
}

private actor Versions {
    private(set) var values: [TransferSourceVersion] = []
    func record(_ version: TransferSourceVersion) { values.append(version) }
}

/// Hands on the first `limit` bytes of a file and then nothing more until it is cancelled, as a source
/// whose bytes have stopped arriving.
private struct StallingSource: TransferSource {
    let base: LocalFileTransferSource
    let limit: Int
    private struct Stalled: Error {}
    func describe() async throws -> TransferSourceVersion { try await base.describe() }
    func read(at offset: UInt64, count: Int) async throws -> Data { try await base.read(at: offset, count: count) }
    func send(from offset: UInt64, expecting version: TransferSourceVersion,
              to sink: @escaping @Sendable (Data) async throws -> Void) async throws {
        let handed = LockedCount()
        do {
            try await base.send(from: offset, expecting: version) { chunk in
                guard handed.add(chunk.count) <= limit else { throw Stalled() }
                try await sink(chunk)
            }
        } catch is Stalled {
            try await Task.sleep(for: .seconds(3_600))
        }
    }
}

/// A remote source whose file is written over, at the same length and with a later date, once its first
/// bytes have been handed on.
private struct RewrittenSource: TransferSource {
    let base: RemoteFileTransferSource
    let path: String
    let bytes: Data
    func describe() async throws -> TransferSourceVersion { try await base.describe() }
    func read(at offset: UInt64, count: Int) async throws -> Data { try await base.read(at: offset, count: count) }
    func send(from offset: UInt64, expecting version: TransferSourceVersion,
              to sink: @escaping @Sendable (Data) async throws -> Void) async throws {
        let once = LockedTestFlag()
        try await base.send(from: offset, expecting: version) { chunk in
            if once.setOnce() {
                let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                try handle.write(contentsOf: bytes); try handle.close()
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_600)], ofItemAtPath: path)
            }
            try await sink(chunk)
        }
    }
}
private actor Collected {
    private(set) var data = Data()
    func append(_ chunk: Data) { data.append(chunk) }
}

/// Hands on a file a small chunk at a time with a pause before each, as a slow server would.
private struct PacedSource: TransferSource {
    let base: LocalFileTransferSource
    let chunk: Int
    let pause: Duration
    func describe() async throws -> TransferSourceVersion { try await base.describe() }
    func read(at offset: UInt64, count: Int) async throws -> Data { try await base.read(at: offset, count: count) }
    func send(from offset: UInt64, expecting version: TransferSourceVersion,
              to sink: @escaping @Sendable (Data) async throws -> Void) async throws {
        try await base.send(from: offset, expecting: version) { bytes in
            for start in stride(from: 0, to: bytes.count, by: chunk) {
                try await Task.sleep(for: pause)
                try await sink(bytes.subdata(in: bytes.startIndex + start..<bytes.startIndex + min(bytes.count, start + chunk)))
            }
        }
    }
}

extension SFTPUploadIntegrationTests {
    func testCancellingOneWriterKeepsTheOtherHandlesAndBatchUsable() async throws {
        try await checkIndependentTransferCancellation(copy: false)
    }

    func testCancellingOneCopyLeavesBothSharedChannelsUsable() async throws {
        try await checkIndependentTransferCancellation(copy: true)
    }

    private func checkIndependentTransferCancellation(copy: Bool) async throws {
        let destination = try await connected(name: "Independent writers")
        let writer = destination.service, target = destination.profile, folder = destination.folder
        let reads = SnapshotTransferBatch(overlappingTransfers: true), writes = SnapshotTransferBatch(overlappingTransfers: true)
        let arrived = LockedCount(), release = LockedTestFlag()
        let bytes = (0..<3).map { Self.pattern(1_024 + $0) }
        let ids = (0..<3).map { _ in UUID() }
        var inputs: [any TransferSource] = []
        var reader: SFTPRemoteFileService?
        if copy {
            let source = try await connected(name: "Independent readers")
            reader = source.service
            for index in bytes.indices {
                let path = source.folder + "/source-\(index)"
                try bytes[index].write(to: URL(fileURLWithPath: path))
                var remote = RemoteFileTransferSource(service: source.service, profile: source.profile, path: path, canonicalRoot: source.folder)
                remote.batch = reads
                inputs.append(HeldUploadRead(base: remote, arrived: arrived, release: release))
            }
        } else {
            for data in bytes { inputs.append(LocalFileTransferSource(url: try stage(data, modified: .now))) }
        }
        let sources = inputs
        let before = await writer.metrics()
        let jobs = bytes.indices.map { index in
            Task {
                try await writer.uploadFile(profile: target,
                    request: .init(directory: folder, name: "target-\(index)", conflict: .fail,
                                   partialName: UploadRequest.partialName(for: ids[index]), limit: 65_536),
                    source: sources[index], batch: writes, started: { _, _ in
                        if !copy {
                            arrived.increment()
                            while !release.isSet, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                        }
                    }, progress: { _ in })
            }
        }
        do {
            // Uploads wait after destination OPEN. Copies wait with both handles open, on the first READ.
            try await waitUntil { arrived.value == 3 }
            jobs[1].cancel()
            do { _ = try await jobs[1].value; XCTFail("The cancelled file was published") }
            catch is CancellationError {}
            _ = release.setOnce()
            for index in [0, 2] {
                let entry = try await jobs[index].value
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes[index])
            }
            // The sources and destinations must both use the original open batches.
            let again = try await writer.uploadFile(profile: target,
                request: .init(directory: folder, name: "again", conflict: .fail,
                               partialName: UploadRequest.partialName(for: UUID()), limit: 65_536),
                source: sources[2], batch: writes, started: { _, _ in }, progress: { _ in })
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: again.path)), bytes[2])
            let after = await writer.metrics()
            XCTAssertEqual(after.sftpChannels - before.sftpChannels, 1)
            XCTAssertEqual(after.connections, 1)
            if let reader {
                let metrics = await reader.metrics()
                XCTAssertEqual(metrics.connections, 1)
                XCTAssertEqual(metrics.sftpChannels, 2, "One foreground description channel and one shared read channel")
            }
        } catch {
            for job in jobs { job.cancel() }
            _ = release.setOnce()
            for job in jobs { _ = await job.result }
            if let reader { await reader.endSnapshotBatch(reads) }
            await writer.endSnapshotBatch(writes)
            throw error
        }
        if let reader { await reader.endSnapshotBatch(reads) }
        await writer.endSnapshotBatch(writes)
        try await writer.removePartialUpload(profile: target, directory: folder, partialName: UploadRequest.partialName(for: ids[1]), restoring: nil)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), ["again", "target-0", "target-2"])
    }
}

private struct HeldCopyDescription: TransferSource {
    let base: RemoteFileTransferSource
    let described: LockedTestFlag
    let release: LockedTestFlag

    func describe() async throws -> TransferSourceVersion {
        let version = try await base.describe()
        _ = described.setOnce()
        while !release.isSet { try await Task.sleep(for: .milliseconds(5)) }
        return version
    }
    func read(at offset: UInt64, count: Int) async throws -> Data { try await base.read(at: offset, count: count) }
    func send(from offset: UInt64, expecting version: TransferSourceVersion,
              to sink: @escaping @Sendable (Data) async throws -> Void) async throws {
        try await base.send(from: offset, expecting: version, to: sink)
    }
}

private struct HeldUploadRead: TransferSource {
    let base: RemoteFileTransferSource
    let arrived: LockedCount
    let release: LockedTestFlag

    func describe() async throws -> TransferSourceVersion { try await base.describe() }
    func read(at offset: UInt64, count: Int) async throws -> Data { try await base.read(at: offset, count: count) }
    func send(from offset: UInt64, expecting version: TransferSourceVersion,
              to sink: @escaping @Sendable (Data) async throws -> Void) async throws {
        let first = LockedTestFlag()
        try await base.send(from: offset, expecting: version) { bytes in
            if first.setOnce() {
                arrived.increment()
                while !release.isSet { try await Task.sleep(for: .milliseconds(5)) }
            }
            try Task.checkCancellation()
            try await sink(bytes)
        }
    }
}

/// Keep the first payload on the source side until its EOF probe is answered.
/// The destination has an open handle but cannot have submitted a WRITE.
private struct BufferedUploadRead: TransferSource {
    let base: HeldUploadRead
    func describe() async throws -> TransferSourceVersion { try await base.describe() }
    func read(at offset: UInt64, count: Int) async throws -> Data { try await base.read(at: offset, count: count) }
    func send(from offset: UInt64, expecting version: TransferSourceVersion,
              to sink: @escaping @Sendable (Data) async throws -> Void) async throws {
        let buffer = Collected()
        try await base.send(from: offset, expecting: version) { await buffer.append($0) }
        try Task.checkCancellation()
        try await sink(await buffer.data)
    }
}

/// Hold the source after reading the resume overlap, or just after the first
/// call to the pipelined sink. Cancellation must not release this barrier.
private struct HeldSourceReply: TransferSource {
    let base: RemoteFileTransferSource
    let reached: LockedTestFlag
    let release: ListingGate

    func describe() async throws -> TransferSourceVersion { try await base.describe() }
    func read(at offset: UInt64, count: Int) async throws -> Data {
        let bytes = try await base.read(at: offset, count: count)
        _ = reached.setOnce()
        await release.wait()
        try Task.checkCancellation()
        return bytes
    }
    func send(from offset: UInt64, expecting version: TransferSourceVersion,
              to sink: @escaping @Sendable (Data) async throws -> Void) async throws {
        try await base.send(from: offset, expecting: version) { bytes in
            try await sink(bytes)
            _ = reached.setOnce()
            await release.wait()
            try Task.checkCancellation()
        }
    }
}

extension SFTPUploadIntegrationTests {
    func testCancellingAWaiterForTheSharedOpenLeavesTheWriterAndCopyReaderAlive() async throws {
        for reading in [false, true] {
            let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
            addTeardownBlock { await proxy.stop() }
            defer { proxy.resumeReplies() }
            let server = try await connected(name: "Shared open cancellation", port: proxy.port)
            let service = server.service, profile = server.profile, folder = server.folder
            let bytes = Self.pattern(4_096), local = try stage(bytes, modified: .now)
            let path = folder + "/source"
            try bytes.write(to: URL(fileURLWithPath: path))
            // Warm the connection and the description channel, then withhold only
            // replies for a new batch. Neither participant can yet issue a file OPEN.
            let version = try await service.transferVersion(profile: profile, path: path, canonicalRoot: folder)
            await service.setTransferTimings(idle: .seconds(2), closeGrace: .milliseconds(100))
            let before = await service.metrics()
            let batch = SnapshotTransferBatch(overlappingTransfers: true)
            proxy.stallReplies()
            func start(_ index: Int) -> Task<Data, Error> {
                Task {
                    if reading {
                        let result = Collected()
                        try await service.streamFile(profile: profile, path: path, canonicalRoot: folder, from: 0,
                                                     expecting: version, batch: batch) { await result.append($0) }
                        return await result.data
                    }
                    let entry = try await service.uploadFile(profile: profile,
                        request: .init(directory: folder, name: "target-\(index)", conflict: .fail,
                                       partialName: UploadRequest.partialName(for: UUID()), limit: 65_536),
                        source: LocalFileTransferSource(url: local), batch: batch, started: { _, _ in
                            XCTAssertEqual(index, 1, "A stopped waiter must never open its file")
                        }, progress: { _ in })
                    return try Data(contentsOf: URL(fileURLWithPath: entry.path))
                }
            }
            let stopped = start(0), peer = start(1)
            do {
                try await proxy.waitForHeldReplies()
                try await waitUntil(within: .seconds(2)) { await service.channelOpenWaiterCount(in: batch) == 2 }
                stopped.cancel()
                try await waitUntil(within: .seconds(1)) { await service.channelOpenWaiterCount(in: batch) == 1 }
                do { _ = try await stopped.value; XCTFail("The stopped waiter completed") } catch is CancellationError {}
                // Longer than the cancelled waiter's close grace, shorter than its peer's idle budget.
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertTrue(proxy.hasConnectedClient)
                let waiting = await service.channelOpenWaiterCount(in: batch)
                XCTAssertEqual(waiting, 1)
                proxy.resumeReplies()
                let result = try await peer.value
                XCTAssertEqual(result, bytes)
                let after = await service.metrics()
                XCTAssertEqual(after.connections, before.connections)
                XCTAssertEqual(after.sftpChannels, before.sftpChannels + 1)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(),
                               reading ? ["source"] : ["source", "target-1"])
            } catch {
                proxy.resumeReplies()
                stopped.cancel(); peer.cancel()
                _ = await stopped.result; _ = await peer.result
                await service.endSnapshotBatch(batch)
                throw error
            }
            await service.endSnapshotBatch(batch)
        }
    }

    func testCancellingASerialCopyBeforeItsWorkerStartsClosesTheSocketOnlyForAnUnansweredOpen() async throws {
        enum Opening: CaseIterable, Sendable { case reused, delayed, unanswered }
        for opening in Opening.allCases {
            let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
            addTeardownBlock { await proxy.stop() }
            defer { proxy.resumeReplies() }
            let server = try await connected(name: "Serial copy admission", port: proxy.port)
            let service = server.service, profile = server.profile, folder = server.folder
            let batch = SnapshotTransferBatch(waitForChannelClose: true)
            let bytes = Self.pattern(513), path = folder + "/source"
            try bytes.write(to: URL(fileURLWithPath: path))
            var remote = RemoteFileTransferSource(service: service, profile: profile, path: path, canonicalRoot: folder)
            remote.sameConnection = true
            let source = remote, version = try await source.describe()
            let grace = Duration.seconds(1), starts = LockedList<String>()
            await service.setTransferTimings(idle: .seconds(15), closeGrace: grace)
            let before = await service.metrics()
            @Sendable func copy(_ name: String) async throws -> RemoteEntry {
                var request = UploadRequest(directory: folder, name: name, conflict: .fail,
                    partialName: UploadRequest.partialName(for: UUID()), limit: version.size)
                request.retryingCopy = .init(version: version, stagedDigest: nil)
                return try await service.uploadFile(profile: profile, request: request, source: source, batch: batch,
                    started: { _, _ in
                        starts.add(name)
                        // Keep a real handle live on the replacement past the old grace.
                        if name == "next" { try? await Task.sleep(for: grace + .milliseconds(250)) }
                    }, progress: { _ in })
            }
            if opening == .reused { _ = try await copy("first") }
            let selected = LockedCount(), done = LockedTestFlag(), started = ContinuousClock.now
            let stopped = Task {
                defer { _ = done.setOnce() }
                return try await TransferChannelAdmission.$observer.withValue({ chosen in
                    XCTAssertTrue(chosen === batch)
                    selected.increment()
                    // The service has selected the OPEN, but cannot run the
                    // deadline worker before this synchronous cancellation.
                    if opening != .reused { proxy.stallReplies() }
                    withUnsafeCurrentTask { $0?.cancel() }
                }) { try await copy("stopped") }
            }
            do {
                if opening != .reused {
                    try await waitUntil(within: .seconds(4)) { proxy.heldReplyBytes > 0 }
                    if opening == .delayed {
                        XCTAssertFalse(done.isSet, "The serial file still owns the pending OPEN")
                        proxy.resumeReplies()
                    }
                }
                try await waitUntil(within: .seconds(4)) { done.isSet }
                do { _ = try await stopped.value; XCTFail("A cancelled copy completed") }
                catch is CancellationError {}
                XCTAssertEqual(selected.value, 1)
                let cancelled = await service.metrics()
                XCTAssertEqual(cancelled.sftpChannels, before.sftpChannels + 1)
                if opening == .unanswered {
                    try await waitUntil(within: .seconds(4)) { !proxy.hasConnectedClient }
                    XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, grace)
                } else {
                    _ = try await copy("next")
                    let after = await service.metrics()
                    XCTAssertEqual(after.connections, 1)
                    XCTAssertEqual(after.sftpChannels, cancelled.sftpChannels + 1)
                }
            } catch {
                proxy.resumeReplies()
                stopped.cancel()
                _ = await stopped.result
                await service.endSnapshotBatch(batch)
                throw error
            }
            await service.endSnapshotBatch(batch)
            let expected: [String] = switch opening {
            case .reused: ["first", "next"]
            case .delayed: ["next"]
            case .unanswered: []
            }
            XCTAssertEqual(starts.values, expected)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), expected + ["source"])
            for name in expected + ["source"] {
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + name)), bytes)
            }
        }
    }

    func testLastWaiterOnAnUnansweredUploadChannelOpenDrainsOnCancelOrIdleDeadline() async throws {
        for cancel in [true, false] {
            let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
            addTeardownBlock { await proxy.stop() }
            defer { proxy.resumeReplies() }
            let server = try await connected(name: "Last upload opener", port: proxy.port)
            let service = server.service, profile = server.profile, folder = server.folder
            _ = try await service.listDirectory(profile: profile, path: folder)
            await service.setTransferTimings(idle: cancel ? .seconds(30) : .seconds(1), closeGrace: .milliseconds(100))
            let batch = SnapshotTransferBatch(overlappingTransfers: true)
            let local = try stage(Self.pattern(1_024), modified: .now), done = LockedTestFlag()
            proxy.stallReplies()
            let job = Task {
                defer { _ = done.setOnce() }
                return try await service.uploadFile(profile: profile,
                    request: .init(directory: folder, name: "never", conflict: .fail,
                                   partialName: UploadRequest.partialName(for: UUID()), limit: 1_024),
                    source: LocalFileTransferSource(url: local), batch: batch,
                    started: { _, _ in XCTFail("No file request may start") }, progress: { _ in })
            }
            defer { job.cancel() }
            try await proxy.waitForHeldReplies()
            try await waitUntil(within: .seconds(2)) { await service.channelOpenWaiterCount(in: batch) == 1 }
            if cancel { job.cancel() }
            try await waitUntil("The final waiter must close an unanswered open", within: .seconds(4)) {
                done.isSet && !proxy.hasConnectedClient
            }
            do { _ = try await job.value; XCTFail("The unanswered open succeeded") }
            catch is CancellationError where cancel {}
            catch RemoteFileError.timedOut where !cancel {}
            await service.endSnapshotBatch(batch)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [])
        }
    }

    func testManagedUploadCloseWithNoReplyRetiresItsSocketWithinTheGraceWindow() async throws {
        let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
        addTeardownBlock { await proxy.stop() }
        defer { proxy.resumeReplies() }
        let server = try await connected(name: "Missing channel close", port: proxy.port)
        await server.service.setTransferTimings(idle: .seconds(5), closeGrace: .milliseconds(250))
        let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
        let data = Self.pattern(300)
        let entry = try await server.service.uploadFile(profile: server.profile,
            request: .init(directory: server.folder, name: "first", conflict: .fail,
                           partialName: UploadRequest.partialName(for: UUID()), limit: 1_024),
            source: LocalFileTransferSource(url: try stage(data, modified: .now)), batch: batch,
            started: { _, _ in }, progress: { _ in })
        proxy.stallReplies()
        let drained = LockedTestFlag()
        let closing = Task {
            await server.service.endSnapshotBatch(batch)
            _ = drained.setOnce()
        }
        try await proxy.waitForHeldReplies()
        try await waitUntil("A withheld channel close must not hold the queue", within: .seconds(3)) {
            drained.isSet && !proxy.hasConnectedClient
        }
        await closing.value
        proxy.resumeReplies()
        let listing = try await server.service.listDirectory(profile: server.profile, path: server.folder)
        XCTAssertEqual(listing.entries.map(\.name), ["first"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), data)
        let metrics = await server.service.metrics()
        XCTAssertEqual(metrics.connections, 2, "A stalled close must not leave a reusable socket")
        XCTAssertEqual(metrics.bytesSent, data.count, "No write is replayed")
    }

    func testAStoppedReaderOutlivingItsWriterDoesNotCloseTheReplacementWriter() async throws {
        try await checkStalledReaders(replaceWriter: true, count: 1)
    }

    func testStoppedReadersDoNotCloseTheWriterTheirPeerIsUsing() async throws {
        try await checkStalledReaders(replaceWriter: false, count: 1)
        try await checkStalledReaders(replaceWriter: false, count: 2)
    }

    private func checkStalledReaders(replaceWriter: Bool, count: Int) async throws {
        let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
        addTeardownBlock { await proxy.stop() }
        let source = try await connected(name: "Slow source drain", port: proxy.port)
        let target = try await connected(name: "Surviving writer")
        let reader = source.service, writer = target.service
        let grace = Duration.seconds(replaceWriter ? 3 : 1)
        await writer.setTransferTimings(idle: .seconds(30), closeGrace: grace)
        await reader.setTransferTimings(idle: .seconds(30), closeGrace: .seconds(15))
        // The EOF probe is a separate READ, sent only after consuming the payload.
        await reader.setTransferWindow(floor: 1, limit: 1)
        let reads = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
        let writes = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
        func input(_ name: String, bytes: Data) throws -> RemoteFileTransferSource {
            let path = source.folder + "/" + name
            try bytes.write(to: URL(fileURLWithPath: path))
            var remote = RemoteFileTransferSource(service: reader, profile: source.profile, path: path, canonicalRoot: source.folder)
            remote.batch = reads
            return remote
        }
        let read = LockedCount(), send = LockedTestFlag(), described = LockedTestFlag(), admit = LockedTestFlag()
        let names = count == 1 ? ["first"] : ["first", "another"]
        let partials = names.map { _ in UploadRequest.partialName(for: UUID()) }
        let payload = Self.pattern(4_096)
        let sources = try names.map { name -> any TransferSource in
            let held = HeldUploadRead(base: try input(name, bytes: payload), arrived: read, release: send)
            if !replaceWriter, name == "first" { return BufferedUploadRead(base: held) }
            return held
        }
        // The second file already has its description and needs no further source traffic.
        let second = HeldCopyDescription(base: try input("second", bytes: Data()), described: described, release: admit)
        let stoppedDone = LockedCount(), started = LockedList<String>(), publish = ListingGate()
        let stopped = names.indices.map { index in
            Task {
                defer { stoppedDone.increment() }
                return try await writer.uploadFile(profile: target.profile,
                    request: .init(directory: target.folder, name: names[index], conflict: .fail, partialName: partials[index], limit: 4_096),
                    source: sources[index], batch: writes, started: { _, _ in started.add(names[index]) }, progress: { _ in })
            }
        }
        let peer = Task {
            try await writer.uploadFile(profile: target.profile,
                request: .init(directory: target.folder, name: "second", conflict: .fail,
                               partialName: UploadRequest.partialName(for: UUID()), limit: 4_096),
                source: second, batch: writes, started: { _, _ in started.add("second"); await publish.wait() }, progress: { _ in })
        }
        do {
            try await waitUntil { described.isSet && read.value == count }
            if !replaceWriter {
                _ = admit.setOnce()
                try await waitUntil { started.values.last == "second" }
            }
            proxy.stallReplies()
            _ = send.setOnce()
            try await proxy.waitForHeldReplies()
            if replaceWriter || count == 2 {
                let written = URL(fileURLWithPath: target.folder + "/" + partials[count - 1])
                try await waitUntil { try Data(contentsOf: written) == payload }
            }
            let probe = proxy.heldReplyBytes
            for job in stopped { job.cancel() }
            let expiry = ContinuousClock.now + grace
            try await waitUntil("Only the source must still be closing", within: .seconds(2)) {
                let remaining = await writer.activeTransferChannelCount
                return remaining == (replaceWriter ? 0 : 1) && proxy.heldReplyBytes > probe
            }
            if replaceWriter {
                _ = admit.setOnce()
                try await waitUntil(within: .seconds(2)) { started.values == ["first", "second"] }
                XCTAssertLessThan(ContinuousClock.now, expiry)
            }
            let current = await writer.metrics()
            XCTAssertEqual(current.sftpChannels, replaceWriter ? 2 : 1)
            XCTAssertEqual(current.connections, 1)
            try await Task.sleep(until: expiry + .milliseconds(250), clock: .continuous)
            XCTAssertEqual(stoppedDone.value, 0, "The stopped copies must still be waiting on the source")
            let stillOpen = await writer.activeTransferChannelCount
            XCTAssertEqual(stillOpen, 1)
            await publish.open()
            let entry = try await peer.value
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), Data())
            proxy.resumeReplies()
            for job in stopped {
                do { _ = try await job.value; XCTFail("The stopped copy completed") } catch is CancellationError {}
            }
        } catch {
            proxy.resumeReplies()
            _ = send.setOnce(); _ = admit.setOnce()
            await publish.open()
            for job in stopped { job.cancel() }
            peer.cancel()
            for job in stopped { _ = await job.result }
            _ = await peer.result
            await reader.endSnapshotBatch(reads)
            await writer.endSnapshotBatch(writes)
            throw error
        }
        await reader.endSnapshotBatch(reads)
        await writer.endSnapshotBatch(writes)
        let after = await writer.metrics()
        XCTAssertEqual(after.connections, 1)
        XCTAssertEqual(after.sftpChannels, replaceWriter ? 2 : 1)
        XCTAssertEqual(started.values.sorted(), (names + ["second"]).sorted())
        XCTAssertEqual(started.values.last, "second")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.folder).sorted(), (partials + ["second"]).sorted())
        for (index, partial) in partials.enumerated() {
            let data = try Data(contentsOf: URL(fileURLWithPath: target.folder + "/" + partial))
            XCTAssertEqual(data, !replaceWriter && index == 0 ? Data() : payload)
            try await writer.removePartialUpload(profile: target.profile, directory: target.folder, partialName: partial, restoring: nil)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.folder), ["second"])
    }

    func testAStoppedWriterStillBoundsAnUnansweredWriteOrLateResumeHandleClose() async throws {
        let source = try await connected(name: "Held source reply")
        let bytes = Self.pattern(2_048), path = source.folder + "/input"
        try bytes.write(to: URL(fileURLWithPath: path))
        let input = RemoteFileTransferSource(service: source.service, profile: source.profile, path: path, canonicalRoot: source.folder)
        let version = try await input.describe()
        XCTAssertTrue(version.allowsResume)
        let empty = LocalFileTransferSource(url: try stage(Data(), modified: .now))
        for resume in [false, true] {
            let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
            addTeardownBlock { await proxy.stop() }
            let target = try await connected(name: "Bound stopped requests", port: proxy.port)
            let writer = target.service, folder = target.folder, grace = Duration.seconds(1)
            await writer.setTransferTimings(idle: .seconds(30), closeGrace: grace)
            let writes = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let partial = UploadRequest.partialName(for: UUID()), other = UploadRequest.partialName(for: UUID())
            let original = Data("original".utf8), prefix = Data(bytes.prefix(97))
            let existing = URL(fileURLWithPath: folder + "/existing")
            try original.write(to: existing)
            if resume { try prefix.write(to: URL(fileURLWithPath: folder + "/" + partial)) }
            let ready = LockedTestFlag(), reached = LockedTestFlag(), opened = LockedTestFlag()
            let publish = ListingGate(), release = ListingGate()
            // Keep another writer on this channel throughout. No other request
            // can account for the reply held after the tested barrier.
            let peer = Task {
                try await writer.uploadFile(profile: target.profile,
                    request: .init(directory: folder, name: "peer", conflict: .fail, partialName: other, limit: 4_096),
                    source: empty, batch: writes, started: { _, _ in _ = ready.setOnce(); await publish.wait() }, progress: { _ in })
            }
            var stopped: Task<RemoteEntry, Error>?
            do {
                try await waitUntil { ready.isSet }
                let job = Task {
                    try await writer.uploadFile(profile: target.profile,
                        request: .init(directory: folder, name: "existing", conflict: .replace, partialName: partial,
                                       resumeVersion: resume ? version : nil, limit: 4_096),
                        source: HeldSourceReply(base: input, reached: reached, release: release), batch: writes,
                        started: { _, _ in _ = opened.setOnce(); if !resume { proxy.stallReplies() } }, progress: { _ in })
                }
                stopped = job
                try await waitUntil { reached.isSet }
                XCTAssertEqual(opened.isSet, !resume)
                if !resume { try await proxy.waitForHeldReplies() } // WRITE was issued before the stop.
                job.cancel()
                if resume {
                    // No local request while comparing the source bytes. Only
                    // when the read unwinds can cleanup submit the file CLOSE.
                    try await Task.sleep(for: grace + .milliseconds(250))
                    XCTAssertTrue(proxy.hasConnectedClient)
                    proxy.stallReplies()
                    await release.open()
                    try await waitUntil("The file CLOSE must be sent", within: .seconds(3)) { proxy.heldReplyBytes > 0 }
                }
                try await waitUntil("An unanswered request must still release the socket", within: .seconds(4)) {
                    !proxy.hasConnectedClient
                }
                await release.open()
                do { _ = try await job.value; XCTFail("A stopped writer published") } catch is CancellationError {}
                peer.cancel()
                await publish.open()
                do { _ = try await peer.value; XCTFail("The interrupted peer published") } catch is CancellationError {}
            } catch {
                proxy.resumeReplies()
                peer.cancel(); stopped?.cancel()
                await release.open(); await publish.open()
                _ = await peer.result; _ = await stopped?.result
                await writer.endSnapshotBatch(writes)
                throw error
            }
            proxy.resumeReplies()
            await writer.endSnapshotBatch(writes)
            let metrics = await writer.metrics()
            XCTAssertEqual(metrics.connections, 1)
            XCTAssertEqual(metrics.sftpChannels, 1)
            XCTAssertEqual(try Data(contentsOf: existing), original)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + partial)), resume ? prefix : bytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), ["existing", partial, other].sorted())
            try await writer.removePartialUpload(profile: target.profile, directory: folder, partialName: partial, restoring: "existing")
            try await writer.removePartialUpload(profile: target.profile, directory: folder, partialName: other, restoring: nil)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["existing"])
            XCTAssertEqual(try Data(contentsOf: existing), original)
        }
    }

    func testATricklingPeerCannotKeepASilentUploadAlive() async throws {
        let server = try await connected(name: "Independent transfer deadlines")
        let service = server.service, profile = server.profile, folder = server.folder
        let batch = SnapshotTransferBatch(overlappingTransfers: true)
        await service.setTransferTimings(idle: .seconds(2), closeGrace: .seconds(1))
        await service.setProgressInterval(.zero)
        let bytes = Self.pattern(32 * 1_024)
        let base = LocalFileTransferSource(url: try stage(bytes, modified: .now))
        let busy = PacedSource(base: base, chunk: 1_024, pause: .milliseconds(200))
        let silent = StallingSource(base: base, limit: 0)
        let confirmed = LockedTestFlag(), complete = LockedTestFlag()
        let stalledName = UploadRequest.partialName(for: UUID())
        let before = await service.metrics()
        let peer = Task {
            try await service.uploadFile(profile: profile,
                request: .init(directory: folder, name: "trickle", conflict: .fail,
                               partialName: UploadRequest.partialName(for: UUID()), limit: 65_536),
                source: busy, batch: batch, started: { _, _ in }, progress: { update in
                    if update.receivedBytes > 0 { _ = confirmed.setOnce() }
                    if update.isComplete { _ = complete.setOnce() }
                })
        }
        do {
            try await waitUntil { confirmed.isSet }
            do {
                _ = try await service.uploadFile(profile: profile,
                    request: .init(directory: folder, name: "silent", conflict: .fail, partialName: stalledName, limit: 65_536),
                    source: silent, batch: batch, started: { _, _ in }, progress: { _ in })
                XCTFail("The silent upload was published")
            } catch RemoteFileError.timedOut {}
            // Only a stopped member should time out. A shared-idle implementation would fail here.
            XCTAssertFalse(complete.isSet, "The silent job borrowed its peer's idle credit")
            let entry = try await peer.value
            XCTAssertTrue(complete.isSet)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
            let after = await service.metrics()
            XCTAssertEqual(after.sftpChannels - before.sftpChannels, 1)
            XCTAssertEqual(after.connections, 1)
        } catch {
            peer.cancel()
            _ = await peer.result
            await service.endSnapshotBatch(batch)
            throw error
        }
        await service.endSnapshotBatch(batch)
        try await service.removePartialUpload(profile: profile, directory: folder, partialName: stalledName, restoring: nil)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["trickle"])
    }
}

extension SFTPUploadIntegrationTests {
    /// Fifteen earlier fallback turns need at least 15 * 3 * 75 ms, longer
    /// than the whole idle interval even before this file gets its turn.
    func testQueuedFallbackRenamesDoNotConsumeTheWaitingFilesIdleTime() async throws {
        for size in [1_024, 0] {
            let network = try await ChangingNetwork.start(target: OpenSSHFixture().port)
            addTeardownBlock { await network.stop() }
            let server = try await connected(name: "Queued publication", port: network.port)
            let service = server.service, profile = server.profile, folder = server.folder
            _ = try await service.listDirectory(profile: profile, path: folder)
            await service.setPublishesWithHardLinks(false)
            let idle = Duration.seconds(2)
            await service.setTransferTimings(idle: idle, closeGrace: .seconds(2))
            network.setDelay(oneWay: .microseconds(37_500))
            let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let inputs = (0..<16).map { Data(repeating: UInt8($0), count: size) }
            let urls = try inputs.map { try stage($0, modified: Date(timeIntervalSince1970: 1_790_000_000)) }
            let arrived = LockedCount(), renames = LockedCount(), release = ListingGate()
            let before = await service.metrics()
            let jobs = inputs.indices.map { index in
                Task {
                    try await UploadPublicationGate.$willRename.withValue({ renames.increment() }) {
                        let source: any TransferSource
                        let publication: FolderUploadPublication?
                        let phases = LockedList<FolderMember.State>()
                        if size == 0 {
                            // No positive WRITE to retire the original admission
                            // clock. Use the actual folder intent and source checks.
                            let url = urls[index]
                            let staged = try FolderUploadSource(url: url, version: LocalFileTransferSource.version(of: url))
                            let attempt = FolderUploadAttempt(requiresExclusivePublication: false) { phases.add($0) }
                            source = staged
                            publication = FolderUploadPublication(attempt: attempt, source: staged)
                        } else {
                            source = LocalFileTransferSource(url: urls[index])
                            publication = nil
                        }
                        let entry = try await service.uploadFile(profile: profile,
                            request: .init(directory: folder, name: "file-\(index)", conflict: .fail,
                                           partialName: UploadRequest.partialName(for: UUID()), limit: 1_024),
                            source: source, batch: batch, folderUpload: publication, started: { _, _ in
                                arrived.increment()
                                await release.wait()
                            }, progress: { _ in })
                        if let publication {
                            XCTAssertEqual(phases.values, [.writing, .publishing])
                            XCTAssertEqual(publication.attempt.outcome, .publication)
                        }
                        return entry
                    }
                }
            }
            do {
                try await waitUntil(within: .seconds(10)) { arrived.value == inputs.count }
                let start = ContinuousClock.now
                await release.open()
                for index in jobs.indices {
                    let entry = try await jobs[index].value
                    XCTAssertEqual(entry.name, "file-\(index)")
                    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), inputs[index])
                }
                XCTAssertGreaterThan(start.duration(to: .now), idle)
            } catch {
                for job in jobs { job.cancel() }
                await release.open()
                for job in jobs { _ = await job.result }
                await service.endSnapshotBatch(batch)
                throw error
            }
            await service.endSnapshotBatch(batch)
            let after = await service.metrics()
            XCTAssertEqual(arrived.value, inputs.count)
            XCTAssertEqual(renames.value, inputs.count)
            XCTAssertEqual(after.fileOperations - before.fileOperations, inputs.count)
            XCTAssertEqual(after.bytesSent - before.bytesSent, inputs.count * size)
            XCTAssertEqual(after.linkedPublishes, before.linkedPublishes)
            XCTAssertEqual(after.sftpChannels - before.sftpChannels, 1)
            XCTAssertEqual(after.connections, 1)
            let names = try FileManager.default.contentsOfDirectory(atPath: folder)
            XCTAssertEqual(Set(names), Set(inputs.indices.map { "file-\($0)" }))
        }
    }

    func testCancellingAWaitingPublisherDrainsBeforeItsPeerGetsTheGate() async throws {
        let server = try await connected(name: "Withdraw a queued rename")
        let service = server.service, profile = server.profile, folder = server.folder
        await service.setPublishesWithHardLinks(false)
        await service.setTransferTimings(idle: .seconds(2), closeGrace: .seconds(1))
        let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
        let gate = try XCTUnwrap(batch.publication), occupied = ListingGate(), release = ListingGate()
        let bytes = Self.pattern(1_024), partial = UploadRequest.partialName(for: UUID())
        let source = LocalFileTransferSource(url: try stage(bytes, modified: .now))
        let holder = Task {
            try await gate.perform(exclusive: true) { _ in
                await occupied.open()
                await release.wait()
            }
        }
        await occupied.wait()
        let stopped = LockedTestFlag()
        let cancelled = Task {
            defer { _ = stopped.setOnce() }
            return try await service.uploadFile(profile: profile,
                request: .init(directory: folder, name: "stopped", conflict: .fail, partialName: partial, limit: 1_024),
                source: source, batch: batch, started: { _, _ in }, progress: { _ in })
        }
        let peer = Task {
            try await service.uploadFile(profile: profile,
                request: .init(directory: folder, name: "peer", conflict: .fail,
                               partialName: UploadRequest.partialName(for: UUID()), limit: 1_024),
                source: source, batch: batch, started: { _, _ in }, progress: { _ in })
        }
        do {
            try await waitUntil(within: .seconds(5)) { await gate.waiterCount == 2 }
            // Both timers have now reached their original wake-up point.
            try await Task.sleep(for: .milliseconds(2_100))
            cancelled.cancel()
            try await waitUntil(within: .seconds(2)) { stopped.isSet }
            do { _ = try await cancelled.value; XCTFail("A cancelled waiter published") }
            catch is CancellationError {}
            let waiting = await gate.waiterCount
            XCTAssertEqual(waiting, 1)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + partial)), bytes)
            await release.open()
            try await holder.value
            let entry = try await peer.value
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
        } catch {
            cancelled.cancel(); peer.cancel()
            await release.open()
            _ = await holder.result; _ = await cancelled.result; _ = await peer.result
            await service.endSnapshotBatch(batch)
            throw error
        }
        await service.endSnapshotBatch(batch)
        let after = await service.metrics()
        XCTAssertEqual(after.sftpChannels, 1)
        XCTAssertEqual(after.connections, 1)
        try await service.removePartialUpload(profile: profile, directory: folder, partialName: partial, restoring: nil)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["peer"])
    }

    func testConfirmedUploadSurvivesIdleExpiryDuringFinalProgress() async throws {
        let server = try await connected(name: "Slow final progress")
        let service = server.service, profile = server.profile, folder = server.folder
        await service.setTransferTimings(idle: .seconds(2), closeGrace: .seconds(5))
        let before = await service.metrics()
        let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
        let bytes = Self.pattern(1_024), source = LocalFileTransferSource(url: try stage(bytes, modified: .now))
        let release = ListingGate(), completed = LockedCount(), expired = LockedTestFlag(), returned = LockedTestFlag()
        let job = Task {
            defer { _ = returned.setOnce() }
            return try await service.uploadFile(profile: profile,
                request: .init(directory: folder, name: "confirmed", conflict: .fail,
                               partialName: UploadRequest.partialName(for: UUID()), limit: 1_024),
                source: source, batch: batch, started: { _, _ in }, progress: { update in
                    guard update.isComplete else { return }
                    XCTAssertFalse(Task.isCancelled)
                    completed.increment()
                    await withTaskCancellationHandler {
                        await release.wait()
                    } onCancel: { _ = expired.setOnce() }
                })
        }
        do {
            try await waitUntil(within: .seconds(10)) { expired.isSet || returned.isSet }
            XCTAssertTrue(expired.isSet)
            XCTAssertFalse(returned.isSet)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["confirmed"])
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/confirmed")), bytes)
            await release.open()
            let entry = try await job.value
            XCTAssertEqual(entry.path, folder + "/confirmed")
            XCTAssertEqual(entry.size, UInt64(bytes.count))
        } catch {
            job.cancel()
            await release.open()
            _ = await job.result
            await service.endSnapshotBatch(batch)
            throw error
        }
        await service.endSnapshotBatch(batch)
        let after = await service.metrics()
        XCTAssertEqual(completed.value, 1)
        XCTAssertEqual(after.fileOperations - before.fileOperations, 1)
        XCTAssertEqual(after.bytesSent - before.bytesSent, bytes.count)
    }

    func testRenameAcknowledgedDuringDrainCompletesOnceBesideAWaitingPeer() async throws {
        let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
        addTeardownBlock { await proxy.stop() }
        let server = try await connected(name: "Late rename acknowledgement", port: proxy.port)
        let service = server.service, profile = server.profile, folder = server.folder
        await service.setPublishesWithHardLinks(false)
        let idle = Duration.seconds(2)
        await service.setTransferTimings(idle: idle, closeGrace: .seconds(8))
        let before = await service.metrics()
        let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
        let gate = try XCTUnwrap(batch.publication), occupied = ListingGate(), release = ListingGate()
        let bytes = Self.pattern(1_024), source = LocalFileTransferSource(url: try stage(bytes, modified: .now))
        let attempts = LockedList<String>(), completed = LockedList<String>()
        let holder = Task {
            try await gate.perform(exclusive: true) { _ in
                await occupied.open()
                await release.wait()
            }
        }
        func upload(_ name: String) -> Task<RemoteEntry, Error> {
            Task {
                try await UploadPublicationGate.$willRename.withValue({
                    attempts.add(name)
                    if name == "late" { proxy.stallReplies() }
                }) {
                    try await service.uploadFile(profile: profile,
                        request: .init(directory: folder, name: name, conflict: .fail,
                                       partialName: UploadRequest.partialName(for: UUID()), limit: 1_024),
                        source: source, batch: batch, started: { _, _ in }, progress: { update in
                            guard update.isComplete else { return }
                            // Only the first writer's deadline fired while its
                            // real RENAME reply was still held by the proxy.
                            XCTAssertEqual(Task.isCancelled, name == "late")
                            completed.add(name)
                        })
                }
            }
        }
        await occupied.wait()
        var jobs = [upload("late")]
        do {
            try await waitUntil(within: .seconds(5)) { await gate.waiterCount == 1 }
            jobs.append(upload("peer"))
            try await waitUntil(within: .seconds(5)) { await gate.waiterCount == 2 }
            await release.open()
            try await holder.value
            try await waitUntil(within: .seconds(5)) { proxy.heldReplyBytes > 0 }
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/late")), bytes)
            try await Task.sleep(for: idle + .milliseconds(500))
            let waiting = await gate.waiterCount
            XCTAssertEqual(waiting, 1)
            XCTAssertEqual(attempts.values, ["late"])
            XCTAssertTrue(completed.values.isEmpty)
            XCTAssertTrue(proxy.hasConnectedClient)
            proxy.resumeReplies()
            for (job, name) in zip(jobs, ["late", "peer"]) {
                let entry = try await job.value
                XCTAssertEqual(entry.path, folder + "/" + name)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
            }
        } catch {
            proxy.resumeReplies()
            await release.open()
            for job in jobs { job.cancel() }
            _ = await holder.result
            for job in jobs { _ = await job.result }
            await service.endSnapshotBatch(batch)
            throw error
        }
        await service.endSnapshotBatch(batch)
        let after = await service.metrics()
        XCTAssertEqual(attempts.values, ["late", "peer"])
        XCTAssertEqual(completed.values.sorted(), ["late", "peer"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), ["late", "peer"])
        XCTAssertEqual(after.fileOperations - before.fileOperations, 2)
        XCTAssertEqual(after.bytesSent - before.bytesSent, 2 * bytes.count)
        XCTAssertEqual(after.connections, 1)
        XCTAssertEqual(after.sftpChannels - before.sftpChannels, 1)
    }

    func testAnUnansweredRenameStillTimesOutAfterTakingThePublicationGate() async throws {
        let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
        addTeardownBlock { await proxy.stop() }
        let server = try await connected(name: "Missing rename acknowledgement", port: proxy.port)
        let service = server.service, profile = server.profile, folder = server.folder
        await service.setPublishesWithHardLinks(false)
        await service.setTransferTimings(idle: .seconds(2), closeGrace: .seconds(1))
        let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
        let bytes = Self.pattern(1_024), source = LocalFileTransferSource(url: try stage(bytes, modified: .now))
        let attempts = LockedCount(), completed = LockedCount(), returned = LockedTestFlag()
        let job = Task {
            defer { _ = returned.setOnce() }
            return try await UploadPublicationGate.$willRename.withValue({
                attempts.increment()
                proxy.stallReplies()
            }) {
                try await service.uploadFile(profile: profile,
                    request: .init(directory: folder, name: "renamed", conflict: .fail,
                                   partialName: UploadRequest.partialName(for: UUID()), limit: 1_024),
                    source: source, batch: batch, started: { _, _ in },
                    progress: { if $0.isComplete { completed.increment() } })
            }
        }
        do {
            try await waitUntil(within: .seconds(6)) { proxy.heldReplyBytes > 0 }
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/renamed")), bytes)
            try await waitUntil(within: .seconds(7)) { returned.isSet && !proxy.hasConnectedClient }
            do { _ = try await job.value; XCTFail("A missing RENAME reply was ignored") }
            catch RemoteFileError.timedOut {}
        } catch {
            job.cancel()
            proxy.resumeReplies()
            _ = await job.result
            await service.endSnapshotBatch(batch)
            throw error
        }
        await service.endSnapshotBatch(batch)
        XCTAssertEqual(attempts.value, 1)
        XCTAssertEqual(completed.value, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["renamed"])
    }

    /// Both writers must get past the early name check. A later fallback rename must
    /// recheck after its peer and leave exactly one complete, untouched file.
    func testOverlappingFallbackPublicationRefusesTheSecondWriter() async throws {
        let server = try await connected(name: "Fallback publication")
        let service = server.service, profile = server.profile, folder = server.folder
        await service.setPublishesWithHardLinks(false)
        let batch = SnapshotTransferBatch(overlappingTransfers: true)
        let inputs = [Data(), Self.pattern(8_192)]
        let sources = try inputs.map { LocalFileTransferSource(url: try stage($0, modified: .now)) }
        let ids = inputs.map { _ in UUID() }
        let arrived = LockedCount(), release = LockedTestFlag()
        let jobs = inputs.indices.map { index in
            Task {
                try await service.uploadFile(profile: profile,
                    request: .init(directory: folder, name: "target", conflict: .fail,
                                   partialName: UploadRequest.partialName(for: ids[index]), limit: 8_192),
                    source: sources[index], batch: batch, started: { _, _ in
                        arrived.increment()
                        while !release.isSet, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                    }, progress: { _ in })
            }
        }
        do { try await waitUntil { arrived.value == 2 } }
        catch {
            for job in jobs { job.cancel() }
            _ = release.setOnce()
            for job in jobs { _ = await job.result }
            await service.endSnapshotBatch(batch)
            throw error
        }
        _ = release.setOnce()
        var winners = [Int](), conflicts = [Int]()
        for index in jobs.indices {
            do { _ = try await jobs[index].value; winners.append(index) }
            catch RemoteUploadError.destinationExists("target") { conflicts.append(index) }
            catch { XCTFail("Unexpected outcome for \(index) — \(error)") }
        }
        await service.endSnapshotBatch(batch)
        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(conflicts.count, 1)
        let winner = try XCTUnwrap(winners.first), loser = try XCTUnwrap(conflicts.first)
        let partial = UploadRequest.partialName(for: ids[loser])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/target")), inputs[winner])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: folder + "/" + partial)), inputs[loser])
        try await service.removePartialUpload(profile: profile, directory: folder, partialName: partial, restoring: nil)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["target"])
    }

    func testOutgrownReservationReturnsBeforeAnyDestinationMutation() async throws {
        let server = try await connected(name: "Grown transfer")
        let batch = SnapshotTransferBatch(overlappingTransfers: true)
        var request = UploadRequest(directory: server.folder, name: "grown", conflict: .fail,
                                    partialName: UploadRequest.partialName(for: UUID()), limit: 4_096)
        request.overlapLimit = 0
        let source = LocalFileTransferSource(url: try stage(Self.pattern(4_096), modified: .now))
        do {
            _ = try await server.service.uploadFile(profile: server.profile, request: request, source: source, batch: batch,
                started: { _, _ in XCTFail("Opened before obtaining the full reservation") },
                progress: { _ in XCTFail("Reported bytes without a reservation") })
            XCTFail("The file grew beyond its reservation")
        } catch let grown as TransferNeedsOwnSlot {
            XCTAssertEqual(grown.size, 4_096)
        }
        request.limit -= 1
        do {
            _ = try await server.service.uploadFile(profile: server.profile, request: request, source: source, batch: batch,
                started: { _, _ in XCTFail("Opened an oversized file") }, progress: { _ in })
            XCTFail("The file exceeded the hard limit")
        } catch RemoteUploadError.tooLarge(4_095) {}
        await server.service.endSnapshotBatch(batch)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.folder), [])
    }
}
