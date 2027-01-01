import XCTest
@testable import RemoteFilesCore

@MainActor
final class TransferManagerTests: XCTestCase {
    private let profile = ConnectionProfile(name: "Destination", host: "destination.invalid", username: "writer", identityID: UUID(), startingDirectory: "/srv")
    private let other = ConnectionProfile(name: "Source", host: "source.invalid", username: "reader", identityID: UUID(), startingDirectory: "/data")
    /// A file the queue may take, as a picker's copy is.
    private func file(_ name: String, _ bytes: Data = Data("contents".utf8)) throws -> URL {
        let folder = try temporaryFolder()
        let url = folder.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    private static func readList(_ url: URL) throws -> SavedQueue<ManagedTransfer>? {
        try TransferManager.files(in: url.deletingLastPathComponent()).read(url)
    }

    func testCopyFallbackStagesOffMainAndHonoursInterruptionsDuringTheCopy() async throws {
        let directory = temporaryURL()
        let service = UploadFixture()
        let manager = try TransferManager(directory: directory)
        manager.renameUpload = { _, _ in false } // EXDEV, even on a single-volume simulator.
        manager.availableDeviceBytes = { _ in
            XCTAssertFalse(Thread.isMainThread)
            return Int64.max
        }
        let source = try file("other-volume.txt")
        try await manager.enqueueUpload(consuming: source, named: "other-volume.txt", to: profile, directory: "/srv", service: service)
        try await waitUntil { manager.activeID == nil }
        let received = await service.received["other-volume.txt"]
        XCTAssertEqual(received, try Data(contentsOf: source))

        let copying = expectation(description: "Copy worker started")
        let resume = DispatchSemaphore(value: 0)
        manager.availableDeviceBytes = { _ in
            copying.fulfill()
            XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            return Int64.max
        }
        let pending = Task {
            try await manager.enqueueUpload(consuming: source, named: "stale.txt", to: profile, directory: "/srv", service: service)
        }
        await fulfillment(of: [copying], timeout: 5)
        await manager.interrupt(reason: "Destination changed") { $0.destination == self.profile }
        resume.signal()
        do { _ = try await pending.value; XCTFail("An interrupted copy must not start an upload") }
        catch is CancellationError {}
        XCTAssertEqual(manager.items.map(\.filename), ["other-volume.txt"])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { UUID(uuidString: $0) != nil })
    }

    func testInterruptSynchronouslySupersedesBackgroundProgressSave() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["large.bin"], confirmsBeforeHolding: true)
        let manager = try TransferManager(directory: directory)
        manager.progressSaveInterval = .zero
        let writing = expectation(description: "Progress write started")
        let resume = DispatchSemaphore(value: 0)
        let write = manager.writeList
        manager.writeList = { bytes, url in
            let next = try JSONDecoder().decode(SavedQueue<ManagedTransfer>.self, from: bytes)
            let previous = try JSONDecoder().decode(SavedQueue<ManagedTransfer>.self, from: Data(contentsOf: url))
            XCTAssertEqual(next.revision, previous.revision + 1)
            if next.items.first?.state == .transferring, next.items.first?.sentBytes == 1_000 {
                XCTAssertFalse(Thread.isMainThread)
                writing.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }
            try write(bytes, url)
        }
        let source = try file("large.bin", Data(repeating: 7, count: 4_000))
        try await manager.enqueueUpload(consuming: source, named: "large.bin", to: profile, directory: "/srv", service: service)
        await fulfillment(of: [writing], timeout: 5)
        try await waitUntil { await service.waiting == ["large.bin"] }
        resume.signal()
        let draining = manager.interruptNow(reason: "Suspending")
        let list = directory.appendingPathComponent(TransferManager.listName)
        let saved = try XCTUnwrap(Self.readList(list))
        XCTAssertEqual(saved.items.first?.state, .interrupted)
        XCTAssertEqual(saved.items.first?.sentBytes, 1_000)
        await draining.value
        let final = try XCTUnwrap(Self.readList(list))
        XCTAssertGreaterThan(final.revision, saved.revision)
        XCTAssertEqual(final.items.first?.state, .interrupted)
    }

    func testPauseKeepsRemotePartialAndResumeWaitsForForeground() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["a"], confirmsBeforeHolding: true)
        let manager = try TransferManager(directory: directory)
        let id = try await manager.enqueueUpload(consuming: file("a", Data(repeating: 9, count: 2000)), named: "a", to: profile, directory: "/srv", service: service)
        let queued = try await manager.enqueueUpload(consuming: file("b"), named: "b", to: profile, directory: "/srv", service: service)
        try await manager.enqueueUpload(consuming: file("c"), named: "c", to: profile, directory: "/srv", service: service)
        manager.pause(queued)
        try await waitUntil { await service.waiting == ["a"] }
        XCTAssertEqual(manager.telemetry(for: id)?.snapshot().remainingBytes, 1_000)
        XCTAssertNil(manager.items.first?.copyRoute)
        manager.pause(id)
        try await waitUntil { manager.activeID == nil }
        XCTAssertNil(manager.telemetry(for: id))
        XCTAssertEqual(manager.items.map(\.state), [.paused, .paused, .completed])
        let version = try XCTUnwrap(manager.items.first?.partialVersion)
        XCTAssertTrue(manager.items[0].keepsPartialBytes)
        XCTAssertFalse(manager.items[0].isPending)
        await manager.interrupt(reason: "Disconnected")
        let restored = try TransferManager(directory: directory)
        XCTAssertEqual(restored.items.map(\.state), [.paused, .paused, .completed])
        restored.setForeground(false)
        try restored.retry(id, profiles: [profile], service: service)
        XCTAssertNil(restored.activeID)
        await service.release("a")
        restored.setForeground(true)
        try await waitUntil { restored.activeID == nil }
        let resumed = await service.requests.last?.request.resumeVersion, removed = await service.removedPartials
        XCTAssertEqual(resumed, version)
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(restored.items.map(\.state), [.completed, .paused, .completed])
    }

    func testSavedCleanupHoldsTheOriginalStageOnlyUntilInterrupted() async throws {
        for active in [false, true] {
            let row = row("queued.bin", .paused, partial: true)
            let (manager, directory) = try openQueue(of: [row])
            let service = UploadFixture()
            await service.holdCleanups()
            manager.setForeground(false)
            manager.remove(row.id, service: service)
            XCTAssertTrue(manager.items.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: Self.stagedFile(row, in: directory).path))
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let held = try XCTUnwrap(files.first { UUID(uuidString: $0.lastPathComponent) != nil })
            XCTAssertEqual(try Data(contentsOf: held), Self.contents(row))
            if active {
                manager.setForeground(true)
                try await waitUntil { await service.removedPartials.count == 1 }
                XCTAssertTrue(FileManager.default.fileExists(atPath: held.path))
            }
            await manager.interrupt(reason: "Disconnected")
            try await waitUntil { !FileManager.default.fileExists(atPath: held.path) }
            let removed = await service.removedPartials
            XCTAssertEqual(removed.count, active ? 1 : 0)
        }
    }

    func testCleanupLeaseNeitherReadsNorUnlinksAReusedPath() throws {
        let directory = try temporaryFolder(), source = directory.appendingPathComponent("stage")
        let bytes = Data("original".utf8), replacement = Data("not ours".utf8)
        try bytes.write(to: source)
        let version = try LocalFileTransferSource.version(of: source)
        var lease = StagedUploadLease(file: source, in: directory)
        let retained = try XCTUnwrap(lease?.url)
        try replacement.write(to: source, options: .atomic)
        XCTAssertEqual(try lease?.prefix(bytes.count, expecting: version), bytes)
        try replacement.write(to: retained, options: .atomic)
        XCTAssertThrowsError(try lease?.prefix(bytes.count, expecting: version))
        lease = nil
        XCTAssertEqual(try Data(contentsOf: retained), replacement)
        XCTAssertEqual(try Data(contentsOf: source), replacement)
    }

    func testRemovingAPausedUploadWhileItDrainsCleansUpExactlyOnce() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["a"], confirmsBeforeHolding: true)
        let manager = try TransferManager(directory: directory)
        let id = try await manager.enqueueUpload(consuming: file("a"), named: "a", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["a"] }
        manager.pause(id)
        manager.remove(id, service: service)
        try await waitUntil { manager.activeID == nil }
        let removed = await service.removedPartials
        XCTAssertEqual(removed, [UploadRequest.partialName(for: id)])
        XCTAssertTrue(manager.items.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).path))
    }

    func testDisconnectCancelsAnActiveCleanupAndDiscardsQueuedCleanups() async throws {
        for scoped in [true, false] {
            let directory = temporaryURL()
            let service = UploadFixture(held: ["a", "b"], confirmsBeforeHolding: true)
            await service.holdCleanups()
            let manager = try TransferManager(directory: directory)
            for name in ["a", "b"] {
                let id = try await manager.enqueueUpload(consuming: file(name), named: name, to: profile, directory: "/srv", service: service)
                try await waitUntil { await service.waiting.contains(name) }
                manager.pause(id)
                try await waitUntil { manager.activeID == nil }
            }
            manager.removeAll(service: service)
            try await waitUntil { await service.removedPartials.count == 1 }
            if scoped { await manager.interrupt(reason: "Edited", where: { $0.destination.id == self.profile.id }) }
            else { await manager.interrupt(reason: "Disconnected") }
            try await waitUntil { await service.cancelledCleanup }
            try await waitUntil { await service.sessionCloses + service.disconnects >= 3 }
            let removed = await service.removedPartials
            XCTAssertEqual(removed.count, 1)
        }
    }

    func testScopedDisconnectClosesTheSessionReopenedByAnotherRoutesRemoval() async throws {
        for interruptRemoval in [false, true] {
            let paused = row("paused.bin", .paused, to: other, partial: true)
            let (manager, _) = try openQueue(of: [paused])
            let service = UploadFixture(held: ["active.bin"], holdsClose: true)
            addTeardownBlock { await service.finishClose() }
            if interruptRemoval { await service.holdCleanups() }
            try await manager.enqueueUpload(consuming: file("active.bin"), named: "active.bin", to: profile,
                                            directory: "/srv", service: service)
            try await waitUntil { await service.waiting == ["active.bin"] }
            manager.remove(paused.id, service: service)
            let interrupt = Task {
                await manager.interrupt(reason: "Forgot the active host") { $0.destination.id == self.profile.id }
            }
            try await waitUntil { await service.closing }
            let before = await service.removedPartials
            XCTAssertTrue(before.isEmpty, "The removal must wait for the interrupted pool to close")
            await service.finishClose()
            if interruptRemoval {
                try await waitUntil { await service.removedPartials.count == 1 }
                await service.holdClose()
                var returned = false
                let second = Task {
                    await manager.interrupt(reason: "Forgot the cleanup host") { $0.destination.id == self.other.id }
                    returned = true
                }
                try await waitUntil { await service.closing }
                let duringClose = await service.liveHosts
                XCTAssertEqual(duringClose, [other.id])
                XCTAssertFalse(returned, "The second interruption must wait for the new host's own close")
                await service.finishClose()
                await second.value
                XCTAssertTrue(returned)
                let remaining = await service.liveHosts
                XCTAssertTrue(remaining.isEmpty, "The second interruption must join its own cleanup session")
            }
            await interrupt.value
            XCTAssertNil(manager.activeID)
            let removed = await service.removedPartials, cancelled = await service.cancelledCleanup
            let live = await service.liveHosts, closes = await service.sessionCloses
            XCTAssertEqual(removed, [UploadRequest.partialName(for: paused.id)])
            XCTAssertEqual(cancelled, interruptRemoval)
            XCTAssertEqual(closes, 2)
            XCTAssertTrue(live.isEmpty, "The previous close cannot cover a newly authenticated session")

            try await manager.enqueueUpload(consuming: file("later.bin"), named: "later.bin", to: other,
                                            directory: "/srv", service: service)
            try await waitUntil { manager.activeID == nil }
            let logins = await service.authentications
            XCTAssertEqual(logins, [profile.id, other.id, other.id])
            XCTAssertEqual(manager.items.map(\.state), [.interrupted, .completed])
        }
    }

    func testEditingACompletedHostDoesNotCloseThePoolDuringAnotherHostsRestore() async throws {
        for forgetRemovalHost in [false, true] {
            var paused = row("replacing.bin", .paused, to: other, partial: true)
            paused.conflict = .replace
            let (manager, _) = try openQueue(of: [paused])
            let service = UploadFixture(held: ["done.bin"])
            await service.holdCleanups()
            addTeardownBlock { await service.finishCleanups() }
            let first = try await manager.enqueueUpload(consuming: file("done.bin"), named: "done.bin", to: profile,
                                                        directory: "/srv", service: service)
            try await waitUntil { await service.waiting == ["done.bin"] }
            try await manager.enqueueUpload(consuming: file("pending.bin"), named: "pending.bin", to: profile,
                                            directory: "/srv", service: service)
            manager.remove(paused.id, service: service)
            await service.release("done.bin")
            try await waitUntil { await service.removedPartials.count == 1 }
            XCTAssertEqual(manager.activeIDs, [first])
            XCTAssertEqual(manager.items.map(\.state), [.completed, .queued])

            let edit = Task {
                await manager.interrupt(reason: "Edited the completed host") { $0.destination.id == self.profile.id }
            }
            // The queued row marks the point where the scoped stop has made
            // its close decision. The other host is still mid-restoration.
            try await waitUntil { manager.items.last?.state == .interrupted }
            let during = await service.liveHosts, closes = await service.sessionCloses
            XCTAssertEqual(during, [profile.id, other.id])
            XCTAssertEqual(closes, 0)
            if forgetRemovalHost {
                await manager.interrupt(reason: "Forgot the other host") { $0.destination.id == self.other.id }
            } else {
                await service.finishCleanups()
            }
            await edit.value
            XCTAssertNil(manager.activeID)
            XCTAssertEqual(manager.items.map(\.state), [.completed, .interrupted])
            let restored = await service.restored, cancelled = await service.cancelledCleanup
            let removed = await service.removedPartials, finalCloses = await service.sessionCloses
            let live = await service.liveHosts
            XCTAssertEqual(removed, [UploadRequest.partialName(for: paused.id)])
            XCTAssertEqual(restored, forgetRemovalHost ? [] : [paused.filename])
            XCTAssertEqual(cancelled, forgetRemovalHost)
            XCTAssertEqual(finalCloses, 1)
            XCTAssertTrue(live.isEmpty)
        }
    }

    func testForgettingARemovedRowsHostWaitsForItsCleanupSessionToClose() async throws {
        let paused = row("gone.txt", .paused, partial: true)
        let (manager, _) = try openQueue(of: [paused])
        let service = UploadFixture(holdsClose: true)
        addTeardownBlock { await service.finishClose() }
        await service.holdCleanups()
        manager.remove(paused.id, service: service)
        try await waitUntil { await service.removedPartials.count == 1 }
        XCTAssertTrue(manager.items.isEmpty)
        XCTAssertNil(manager.activeID)

        var returned = false
        let reset = Task {
            await manager.interrupt(reason: "Forgotten host") { $0.destination.id == self.profile.id }
            returned = true
        }
        try await waitUntil { await service.closing }
        XCTAssertFalse(returned, "A scoped reset must not return during the matching cleanup's close")
        await service.finishClose()
        await reset.value
        let cancelled = await service.cancelledCleanup, closes = await service.sessionCloses
        XCTAssertTrue(returned)
        XCTAssertTrue(cancelled)
        XCTAssertEqual(closes, 1)
    }

    func testAnUploadTakesItsFileSendsItAndKeepsNothingOnceItIsThere() async throws {
        let directory = temporaryURL()
        let service = UploadFixture()
        let manager = try TransferManager(directory: directory)
        let bytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let picked = try file("Report final.pdf", bytes)
        var completed: [ManagedTransfer] = []
        let id = try await manager.enqueueUpload(consuming: picked, named: "Report final.pdf", to: profile, directory: "/srv/inbox",
                                           service: service, onCompletion: { completed.append($0) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: picked.path), "The queue takes the copy it was given")
        XCTAssertEqual(manager.items.first?.expectedBytes, UInt64(bytes.count))
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.completed])
        XCTAssertEqual(manager.items.first?.sentBytes, UInt64(bytes.count))
        XCTAssertNil(manager.items.first?.partialVersion)
        XCTAssertEqual(completed.map(\.id), [id])
        XCTAssertEqual(manager.arrivals(on: profile.id, in: "/srv/inbox"), 1, "Counted for every window showing the folder")
        XCTAssertEqual(manager.arrivals(on: profile.id, in: "/srv"), 0)
        let received = await service.received["Report final.pdf"]
        XCTAssertEqual(received, bytes)
        let request = try await XCTUnwrapAsync(await service.requests.first)
        XCTAssertEqual(request.request.directory, "/srv/inbox")
        XCTAssertEqual(request.request.conflict, .fail)
        XCTAssertEqual(request.request.partialName, UploadRequest.partialName(for: id))
        XCTAssertEqual(request.request.limit, TransferManager.maximumUploadBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).path), "The staged copy goes once it has been sent")
        try await waitUntil { await service.sessionCloses == 1 }
        let disconnects = await service.disconnects
        XCTAssertEqual(disconnects, 0, "Finishing must not lock keys browsing still uses")
    }

    func testABatchSharesItsConnectionsUntilTheQueueIsEmpty() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["c.txt"])
        let manager = try TransferManager(directory: directory)
        for name in ["a.txt", "b.txt", "c.txt"] {
            try await manager.enqueueUpload(consuming: try file(name), named: name, to: profile, directory: "/srv", service: service)
        }
        try await waitUntil { await service.waiting == ["c.txt"] }
        XCTAssertEqual(manager.items.map(\.state), [.completed, .completed, .transferring])
        var closes = await service.sessionCloses
        XCTAssertEqual(closes, 0, "A connection with more work queued for it stays open between files")
        await service.release("c.txt")
        try await waitUntil { manager.activeID == nil }
        try await waitUntil { await service.sessionCloses == 1 }
        closes = await service.sessionCloses
        XCTAssertEqual(closes, 1)
    }

    /// The queue closes its connections when it has nothing left for them. A transfer queued at that moment
    /// must not start on a connection that is being closed under it.
    func testATransferQueuedWhileItsConnectionsCloseWaitsForThemToClose() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(holdsClose: true)
        let manager = try TransferManager(directory: directory)
        try await manager.enqueueUpload(consuming: try file("first.txt"), named: "first.txt", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.closing }
        try await manager.enqueueUpload(consuming: try file("second.txt"), named: "second.txt", to: profile, directory: "/srv", service: service)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(manager.items.map(\.state), [.completed, .queued])
        var started = await service.requests.count
        XCTAssertEqual(started, 1, "Nothing starts until the close has finished")
        await service.finishClose()
        try await waitUntil { manager.items.last?.state == .completed }
        started = await service.requests.count
        XCTAssertEqual(started, 2)
    }

    func testAnInterruptedTransferKeepsWhatWasSentAndRetryContinuesFromThatVersion() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(failures: ["video.mov": [RemoteFileError.connectionEnded]])
        let manager = try TransferManager(directory: directory)
        var failures: [String] = []
        let id = try await manager.enqueueUpload(consuming: try file("video.mov", Data(repeating: 9, count: 5_000)), named: "video.mov",
                                           to: profile, directory: "/srv", service: service, onFailure: { error, _ in failures.append("\(error)") })
        try await waitUntil { manager.activeID == nil }
        let failed = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.message, RemoteFileError.connectionEnded.localizedDescription)
        XCTAssertEqual(failures.count, 1)
        let version = try XCTUnwrap(failed.partialVersion)
        XCTAssertEqual(version.size, 5_000)
        XCTAssertTrue(failed.keepsPartialBytes)
        var removed = await service.removedPartials
        XCTAssertEqual(removed, [], "A lost connection leaves the partial copy for Retry")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).appendingPathComponent("video.mov").path))

        // A relaunch keeps the staged file and the version, and Retry hands the version back.
        let reopened = try TransferManager(directory: directory)
        XCTAssertEqual(reopened.items.first?.partialVersion, version)
        try reopened.retry(id, profiles: [profile], service: service)
        try await waitUntil { reopened.activeID == nil }
        XCTAssertEqual(reopened.items.map(\.state), [.completed])
        let resumed = await service.requests.last?.request.resumeVersion
        XCTAssertEqual(resumed, version)
        removed = await service.removedPartials
        XCTAssertEqual(removed, [])
    }

    func testATakenNameKeepsTheBytesOnTheServerUntilItIsAnswered() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(failures: ["notes.txt": [RemoteUploadError.destinationExists("notes.txt")]], published: ["notes.txt": "notes 2.txt"])
        let manager = try TransferManager(directory: directory)
        let id = try await manager.enqueueUpload(consuming: try file("notes.txt"), named: "notes.txt", to: profile, directory: "/srv", service: service)
        try await waitUntil { manager.activeID == nil }
        var item = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(item.state, .failed)
        XCTAssertTrue(item.nameTaken)
        XCTAssertNotNil(item.partialVersion, "Only the name is undecided")
        var removed = await service.removedPartials
        XCTAssertEqual(removed, [])

        try manager.retry(id, profiles: [profile], conflict: .keepBoth, service: service)
        try await waitUntil { manager.activeID == nil }
        item = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(item.state, .completed)
        XCTAssertFalse(item.nameTaken)
        XCTAssertEqual(item.filename, "notes 2.txt", "The list shows the name the file was given")
        let last = try await XCTUnwrapAsync(await service.requests.last)
        XCTAssertEqual(last.request.conflict, .keepBoth)
        XCTAssertEqual(last.request.name, "notes.txt")
        XCTAssertNotNil(last.request.resumeVersion)
        removed = await service.removedPartials
        XCTAssertEqual(removed, [])
    }

    func testASavedVersionDoesNotAuthoriseCleanupWhenRetryFailsBeforeStart() async throws {
        for refusal in [RemoteUploadError.refused, .sourceChanged] {
            let directory = temporaryURL(), name = "report.bin"
            let service = UploadFixture(failures: [name: [RemoteFileError.connectionEnded]])
            let first = try TransferManager(directory: directory)
            let id = try await first.enqueueUpload(consuming: file(name), named: name, to: profile, directory: "/srv", service: service)
            try await waitUntil { first.activeID == nil }
            let version = try XCTUnwrap(first.items[0].partialVersion)
            XCTAssertGreaterThan(first.items[0].sentBytes, 0)
            let manager = try TransferManager(directory: directory)
            await service.refuseBeforeStart(refusal)
            var failures = [RemoteUploadError]()
            try manager.retry(id, profiles: [profile], service: service, onFailure: { error, _ in
                if let refusal = error as? RemoteUploadError { failures.append(refusal) }
            }, onCompletion: { _ in XCTFail("An unverified retry completed") })
            try await waitUntil { manager.activeID == nil }
            let requests = await service.requests
            XCTAssertEqual(requests.map(\.request.confirmedPartialBytes), [0, first.items[0].sentBytes])
            XCTAssertEqual(requests.last?.request.resumeVersion, version)
            XCTAssertEqual(failures, [refusal])
            XCTAssertEqual(manager.items[0].state, .failed)
            XCTAssertNil(manager.items[0].partialVersion)
            XCTAssertEqual(manager.items[0].sentBytes, 0)
            let removed = await service.removedPartials
            XCTAssertEqual(removed, [])
        }
    }

    func testAbandonedRetriesKeepTheirStageAndBackupButAlwaysWriteToANewName() async throws {
        enum Stop { case cancelBeforeStart, missingSource, failedWrite }
        for stop in [Stop.cancelBeforeStart, .missingSource, .failedWrite] {
            var saved = row("report", .paused, partial: true)
            saved.conflict = .replace
            let (manager, directory) = try openQueue(of: [saved])
            let service = UploadFixture(failures: ["report": [RemoteUploadError.refused]])
            if stop != .failedWrite { await service.refuseBeforeStart(.sourceUnavailable) }
            try manager.retry(saved.id, profiles: [profile], service: service)
            if stop == .cancelBeforeStart {
                // Same actor turn. The scheduled worker cannot have called started.
                XCTAssertTrue(manager.isActive(saved.id))
                manager.cancel(saved.id)
            }
            try await waitUntil { manager.activeID == nil }
            let stopped = manager.items[0]
            XCTAssertEqual(stopped.state, stop == .cancelBeforeStart ? .cancelled : .failed)
            XCTAssertEqual(stopped.id, saved.id)
            XCTAssertNotEqual(stopped.partialName, saved.partialName)
            XCTAssertNil(stopped.partialVersion)
            XCTAssertEqual(stopped.sentBytes, 0)
            XCTAssertTrue(stopped.mayHaveBackup)
            XCTAssertEqual(try Data(contentsOf: Self.stagedFile(stopped, in: directory)), Self.contents(saved))
            let reopened = try TransferManager(directory: directory), retry = UploadFixture()
            try reopened.retry(saved.id, profiles: [profile], service: retry)
            try await waitUntil { reopened.activeID == nil }
            let requests = await retry.requests
            let request = try XCTUnwrap(requests.first?.request)
            XCTAssertEqual(request.partialName, stopped.partialName)
            XCTAssertEqual(request.backupID, saved.id)
            XCTAssertNil(request.resumeVersion)
            XCTAssertEqual(reopened.items[0].state, .completed)
        }
    }

    func testCancellingAndRefusalsRemoveThePartialCopyFromTheServer() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["held.bin"], failures: ["denied.bin": [RemoteFileError.permissionDenied]])
        let manager = try TransferManager(directory: directory)
        let held = try await manager.enqueueUpload(consuming: try file("held.bin"), named: "held.bin", to: profile, directory: "/srv", service: service)
        let denied = try await manager.enqueueUpload(consuming: try file("denied.bin"), named: "denied.bin", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["held.bin"] }
        manager.cancel(held)
        XCTAssertEqual(manager.activeID, held, "A cancelled transfer keeps its slot until it has drained")
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.cancelled, .failed])
        XCTAssertNil(manager.items[0].partialVersion)
        XCTAssertNil(manager.items[1].partialVersion, "A refusal Retry would only repeat keeps nothing")
        XCTAssertEqual(manager.items[1].message, RemoteFileError.permissionDenied.localizedDescription)
        let removed = await service.removedPartials
        XCTAssertEqual(Set(removed), [UploadRequest.partialName(for: held), UploadRequest.partialName(for: denied)])
        // A cancelled upload can be sent again: its staged file is still there.
        try manager.retry(held, profiles: [profile], service: service)
        await service.release("held.bin")
        try await waitUntil { manager.items[0].state == .completed }
        // Removing one that kept bytes asks the server to drop them.
        let lost = UploadFixture(failures: ["lost.bin": [RemoteFileError.timedOut]])
        let id = try await manager.enqueueUpload(consuming: try file("lost.bin"), named: "lost.bin", to: profile, directory: "/srv", service: lost)
        try await waitUntil { manager.activeID == nil && manager.items.last?.state == .failed }
        manager.remove(id, service: lost)
        XCTAssertNil(manager.items.first { $0.id == id })
        try await waitUntil { await lost.removedPartials == [UploadRequest.partialName(for: id)] }
    }

    /// Clear Finished takes a cancelled transfer out of the list. One cancelled a moment ago still has the
    /// worker's slot, and it is the worker that asks the server to drop the partial copy.
    func testClearingFinishedTransfersLeavesOneStillStoppingToRemoveItsPartialCopy() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["held.bin"])
        let manager = try TransferManager(directory: directory)
        let held = try await manager.enqueueUpload(consuming: try file("held.bin"), named: "held.bin", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["held.bin"] }
        manager.cancel(held)
        XCTAssertEqual(manager.activeID, held)
        manager.removeFinished()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.id), [], "It goes from the list once it has stopped")
        let removed = await service.removedPartials
        XCTAssertEqual(removed, [UploadRequest.partialName(for: held)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(held.uuidString).path))

        // One that has finished and is closing its connection goes too, and the transfer after it stays.
        let slow = UploadFixture(holdsClose: true)
        let done = try await manager.enqueueUpload(consuming: try file("done.bin"), named: "done.bin", to: profile, directory: "/srv", service: slow)
        try await waitUntil { await slow.closing }
        XCTAssertEqual(manager.items.map(\.state), [.completed])
        XCTAssertEqual(manager.activeID, done)
        manager.removeFinished()
        let next = try await manager.enqueueUpload(consuming: try file("next.bin"), named: "next.bin", to: profile, directory: "/srv", service: slow)
        await slow.finishClose()
        try await waitUntil { manager.activeID == nil && manager.items.first?.state == .completed }
        XCTAssertEqual(manager.items.map(\.id), [next])
    }

    /// A full list gives up its oldest finished transfer for a new one. One cancelled a moment ago still has
    /// the worker's slot, and giving it up would leave its partial copy on the server with nothing to remove it.
    func testAFullListKeepsATransferThatIsStillStopping() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["held.bin"])
        let manager = try TransferManager(directory: directory)
        let held = try await manager.enqueueUpload(consuming: try file("held.bin"), named: "held.bin", to: profile, directory: "/srv", service: service)
        for number in 1..<TransferManager.maximumItems {
            try await manager.enqueueUpload(consuming: try file("queued.bin"), named: "queued \(number).bin", to: profile, directory: "/srv", service: service)
        }
        try await waitUntil { await service.waiting == ["held.bin"] }
        manager.cancel(held)
        XCTAssertEqual(manager.activeID, held)
        do {
            try await manager.enqueueUpload(consuming: try file("more.bin"), named: "more.bin", to: profile, directory: "/srv", service: service)
            XCTFail("The queue is full")
        } catch TransferManagerError.queueFull {}
        XCTAssertNotNil(manager.items.first { $0.id == held })
        manager.removeAll()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.count, 0)
        let removed = await service.removedPartials
        XCTAssertEqual(removed, [UploadRequest.partialName(for: held)])
    }

    /// A folder's list may be some time old when a file is copied from it. What is sent is the file as it is
    /// when the copy starts, and the progress and the time asked of iOS are measured by that.
    func testACopyWhoseSourceHasGrownSinceItWasListedIsMeasuredByWhatIsSent() async throws {
        let directory = temporaryURL()
        let bytes = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let service = UploadFixture(held: ["grown.log"], remoteFiles: ["/data/grown.log": bytes])
        let manager = try TransferManager(directory: directory)
        let listed = RemoteEntry(name: "grown.log", path: "/data/grown.log", kind: .file, size: 1_000)
        try manager.enqueueCopy(of: listed.selectedForTransfer, from: other, to: profile, directory: "/srv", service: service)
        XCTAssertEqual(manager.items.first?.expectedBytes, 1_000)
        try await waitUntil { await service.waiting == ["grown.log"] }
        XCTAssertEqual(manager.items.first?.expectedBytes, UInt64(bytes.count))
        await service.release("grown.log")
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertEqual(manager.items.first?.progress.totalBytes, UInt64(bytes.count))
    }

    func testOlderManifestWithoutRouteOpensAndNewRoutesRoundTrip() throws {
        let legacy = row("legacy", .completed, copied: true)
        let encoded = try JSONEncoder().encode(legacy)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["copyRoute"])
        var direct = row("direct", .completed, copied: true)
        direct.copyRoute = .directOnServer
        var relayed = row("relayed", .completed, copied: true)
        relayed.copyRoute = .relayedThroughDevice
        let (queue, _) = try openQueue(of: [legacy, direct, relayed])
        XCTAssertEqual(queue.items.map(\.copyRoute), [nil, .directOnServer, .relayedThroughDevice])
    }

    func testACopyReadsFromItsSourceConnectionAndIsBoundedByTheFolderItWasChosenFrom() async throws {
        let directory = temporaryURL()
        let bytes = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let service = UploadFixture(remoteFiles: ["/data/exports/dump.sql": bytes])
        let manager = try TransferManager(directory: directory)
        let entry = RemoteEntry(name: "dump.sql", path: "/data/exports/dump.sql", kind: .file, size: UInt64(bytes.count))
        let id = try manager.enqueueCopy(of: entry.selectedForTransfer, from: other, to: profile, directory: "/srv/backups", service: service)
        let queued = try XCTUnwrap(manager.items.first)
        XCTAssertTrue(queued.isCopy)
        XCTAssertEqual(queued.source, .remote(profile: other, path: "/data/exports/dump.sql", canonicalRoot: "/data/exports"))
        XCTAssertEqual(queued.profiles, [profile, other])
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertEqual(manager.items.first?.copyRoute, .relayedThroughDevice)
        XCTAssertEqual(try TransferManager(directory: directory).items.first?.copyRoute, .relayedThroughDevice)
        let received = await service.received["dump.sql"]
        XCTAssertEqual(received, bytes)
        let request = try await XCTUnwrapAsync(await service.requests.first)
        XCTAssertEqual(request.profile, profile)
        XCTAssertEqual(request.request.limit, TransferManager.maximumCopyBytes)
        let streamed = await service.streamed
        XCTAssertEqual(streamed.map(\.profile), [other])
        XCTAssertEqual(streamed.map(\.root), ["/data/exports"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).path), "A copy stores nothing on this device")
        // A folder, an oversized file and a transport that can't read a source are refused when asked.
        XCTAssertThrowsError(try manager.enqueueCopy(of: .init(name: "folder", path: "/data/folder", kind: .directory), from: other, to: profile, directory: "/srv", service: service))
        XCTAssertThrowsError(try manager.enqueueCopy(of: .init(name: "huge.img", path: "/data/huge.img", kind: .file, size: TransferManager.maximumCopyBytes + 1),
                                                     from: other, to: profile, directory: "/srv", service: service))
        XCTAssertThrowsError(try manager.enqueueCopy(of: entry, from: other, to: profile, directory: "/srv", service: UploadOnlyFixture()))
    }

    /// Editing, removing or forgetting the host key of one connection stops only the transfers that use it,
    /// as either end. Others keep running or start once the stopped one drains.
    /// iOS may suspend the app the moment it gives back its background time, so by the time `interruptNow`
    /// returns the list, in memory and as saved, must already say what happened. Only the connection closing
    /// is left to wait for.
    func testAnInterruptionIsInTheSavedListBeforeItsConnectionHasClosed() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["held.bin"])
        let manager = try TransferManager(directory: directory)
        _ = try await manager.enqueueUpload(consuming: try file("held.bin"), named: "held.bin", to: profile, directory: "/srv", service: service)
        _ = try await manager.enqueueUpload(consuming: try file("queued.bin"), named: "queued.bin", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["held.bin"] }
        let draining = manager.interruptNow(reason: "Stopped by the test")
        // Nothing has been awaited since the call.
        XCTAssertEqual(manager.items.map(\.state), [.interrupted, .interrupted])
        let saved = String(decoding: try Data(contentsOf: directory.appendingPathComponent(TransferManager.listName)), as: UTF8.self)
        XCTAssertEqual(saved.components(separatedBy: "Stopped by the test").count - 1, 2, "Both rows are saved as interrupted.")
        await service.release("held.bin")
        await draining.value
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.interrupted, .interrupted])
        let sent = await service.requests.map(\.request.name)
        XCTAssertEqual(sent, ["held.bin"], "The queued transfer never started.")
    }

    func testInterruptingOneConnectionsTransfersLeavesOthersRunning() async throws {
        let directory = temporaryURL()
        let third = ConnectionProfile(name: "Third", host: "third.invalid", username: "writer", identityID: UUID(), startingDirectory: "/srv")
        let service = UploadFixture(held: ["held.bin", "third-held.bin"], remoteFiles: ["/data/copy.bin": Data([1, 2, 3])])
        let manager = try TransferManager(directory: directory)
        let running = try await manager.enqueueUpload(consuming: try file("third-held.bin"), named: "third-held.bin", to: third, directory: "/srv", service: service)
        let copy = try manager.enqueueCopy(of: .init(name: "copy.bin", path: "/data/copy.bin", kind: .file, size: 3), from: other, to: profile, directory: "/srv", service: service)
        let queued = try await manager.enqueueUpload(consuming: try file("queued.bin"), named: "queued.bin", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["third-held.bin"] }

        // A copy is stopped by its source connection as well as its destination.
        await manager.interrupt(reason: "Changed", where: { $0.profiles.contains { $0.id == self.other.id } })
        XCTAssertEqual(manager.items.map(\.state), [.transferring, .interrupted, .queued])
        XCTAssertEqual(manager.items[1].message, "Changed")
        XCTAssertEqual(manager.activeID, running)
        var closes = await service.sessionCloses
        XCTAssertEqual(closes, 0)

        await manager.interrupt(reason: "Removed", where: { $0.profiles.contains { $0.id == third.id } })
        XCTAssertEqual(manager.items[0].state, .interrupted)
        closes = await service.sessionCloses
        XCTAssertGreaterThanOrEqual(closes, 1, "The active transfer's connections close so that it drains")
        // The queue isn't stopped: the next transfer starts and finishes.
        try await waitUntil { manager.items.first { $0.id == queued }?.state == .completed }
        XCTAssertEqual(manager.items.first { $0.id == copy }?.state, .interrupted)
        let disconnects = await service.disconnects
        XCTAssertEqual(disconnects, 0, "Stopping some transfers must not lock keys the others use")

        // A transfer can't be retried over a connection that has changed since it was queued.
        var edited = other; edited.host = "elsewhere.invalid"
        XCTAssertThrowsError(try manager.retry(copy, profiles: [profile, edited], service: service))
        XCTAssertThrowsError(try manager.retry(copy, profiles: [profile], service: service))
        try manager.retry(copy, profiles: [other, profile], service: service)
        try await waitUntil { manager.items.first { $0.id == copy }?.state == .completed }
    }

    func testDisconnectStopsEverythingAndNothingStartsInTheBackground() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["held.bin"])
        let manager = try TransferManager(directory: directory)
        let scene = UUID()
        manager.setForeground(true, sceneID: scene)
        let held = try await manager.enqueueUpload(consuming: try file("held.bin"), named: "held.bin", to: profile, directory: "/srv", service: service)
        let queued = try await manager.enqueueUpload(consuming: try file("queued.bin"), named: "queued.bin", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["held.bin"] }
        await manager.interrupt(reason: "Transfer interrupted. Retry to continue.")
        XCTAssertEqual(manager.items.map(\.state), [.interrupted, .interrupted])
        XCTAssertNil(manager.activeID)
        let disconnects = await service.disconnects
        XCTAssertGreaterThanOrEqual(disconnects, 1, "Disconnect locks keys, as it does for downloads")
        // Retried in the background, a transfer waits for the foreground, where its prompts can be shown.
        manager.setForeground(false, sceneID: scene)
        await service.release("held.bin")
        try manager.retry(queued, profiles: [profile], service: service)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(manager.items.first { $0.id == queued }?.state, .queued)
        XCTAssertNil(manager.activeID)
        manager.setForeground(true, sceneID: scene)
        try await waitUntil { manager.items.first { $0.id == queued }?.state == .completed }
        XCTAssertEqual(manager.items.first { $0.id == held }?.state, .interrupted)
    }

    func testRelaunchInterruptsPendingTransfersAndFailsAnUploadWhoseStagedFileIsGone() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["first.bin"])
        let manager = try TransferManager(directory: directory)
        let first = try await manager.enqueueUpload(consuming: try file("first.bin"), named: "first.bin", to: profile, directory: "/srv", service: service)
        let second = try await manager.enqueueUpload(consuming: try file("second.bin"), named: "second.bin", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["first.bin"] }
        try FileManager.default.removeItem(at: directory.appendingPathComponent(second.uuidString))
        let stray = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        // A file that was being copied in when the app stopped was never queued.
        let incoming = directory.appendingPathComponent(TransferManager.incomingFolderName).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        try Data("half copied".utf8).write(to: incoming.appendingPathComponent("video.mov"))

        let reopened = try TransferManager(directory: directory)
        XCTAssertEqual(reopened.items.map(\.state), [.interrupted, .failed])
        XCTAssertEqual(reopened.items[1].message, RemoteUploadError.sourceUnavailable.localizedDescription)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(first.uuidString).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path), "A folder no transfer owns is removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(TransferManager.incomingFolderName).path),
                       "Nothing owns what was being copied in for an upload that was never queued")
        XCTAssertThrowsError(try reopened.retry(second, profiles: [profile], service: service))
        manager.cancel(first)
        try await waitUntil { manager.activeID == nil }
    }

    /// The partial copy is on the server, so what the list shows after the app was closed mid-transfer is what
    /// it had saved: progress is saved while a transfer runs, not only when it stops.
    func testATransferTheAppWasClosedOnStillShowsWhatWasSent() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["large.bin"], confirmsBeforeHolding: true)
        let manager = try TransferManager(directory: directory)
        manager.progressSaveInterval = .zero
        let source = try file("large.bin", Data(repeating: 7, count: 4_000))
        let id = try await manager.enqueueUpload(consuming: source, named: "large.bin", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["large.bin"] }
        let list = directory.appendingPathComponent(TransferManager.listName)
        try await waitUntil { (try? Self.readList(list)?.items.first?.sentBytes) == 1_000 }

        // The app is closed: nothing tells the queue, and the next launch reads what was saved.
        let reopened = try TransferManager(directory: directory)
        let kept = try XCTUnwrap(reopened.items.first)
        XCTAssertEqual(kept.state, .interrupted)
        XCTAssertEqual(kept.sentBytes, 1_000)
        XCTAssertTrue(kept.keepsPartialBytes, "Transfers says how much was sent and that Retry continues from there")
        XCTAssertNotNil(kept.partialVersion)
        manager.cancel(id)
        try await waitUntil { manager.activeID == nil }
    }

    /// The saved list can't be written while the device is locked. What a transfer did then is kept in memory
    /// and written when the app is back, so closing the app afterwards doesn't forget it.
    func testAListThatCouldNotBeSavedIsSavedWhenTheAppReturns() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["report.txt"])
        let manager = try TransferManager(directory: directory)
        manager.setForeground(true)
        _ = try await manager.enqueueUpload(consuming: try file("report.txt"), named: "report.txt", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["report.txt"] }
        // As while locked: nothing can be written in the queue's folder.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        await service.release("report.txt")
        try await waitUntil { manager.items.first?.state == .completed && manager.activeID == nil }
        XCTAssertNotNil(manager.persistenceError)
        // Read as a file: on iOS a queue can't even be opened on a folder it can't write to.
        let manifest = directory.appendingPathComponent("transfers.json")
        let saved = try XCTUnwrap(Self.readList(manifest)).items
        XCTAssertNotEqual(saved.first?.state, .completed, "The saved list doesn't yet say it finished")

        // Coming to the front tries again, and on a device with a passcode that can still be too early.
        manager.setForeground(false)
        manager.setForeground(true)
        XCTAssertNotNil(manager.persistenceError)
        // Then iOS says protected files can be reached, with no change of scene and no progress to prompt a save.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        manager.saveIfUnsaved()
        XCTAssertNil(manager.persistenceError)
        XCTAssertEqual(try TransferManager(directory: directory).items.first?.state, .completed)

        // And coming to the front saves it when that is the first chance.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        manager.removeFinished()
        XCTAssertNotNil(manager.persistenceError)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        manager.setForeground(false)
        manager.setForeground(true)
        XCTAssertNil(manager.persistenceError)
        XCTAssertTrue(try TransferManager(directory: directory).items.isEmpty)
    }

    /// A transfer can finish while the device is locked, and the app can be closed before it is unlocked. On an
    /// iPhone that left the copy listed as interrupted part-way though the server held all of it, and Retry
    /// would have sent it again. What couldn't be saved to the list is written beside it and read at the next launch.
    func testATransferThatFinishedWhileTheListCouldNotBeSavedIsListedAsFinishedAtTheNextLaunch() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["report.txt"], confirmsBeforeHolding: true)
        let manager = try TransferManager(directory: directory)
        manager.progressSaveInterval = .zero
        _ = try await manager.enqueueUpload(consuming: try file("report.txt", Data(repeating: 7, count: 4_000)), named: "report.txt", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["report.txt"] }
        // The device locks: the list can no longer be rewritten.
        struct Locked: Error {}
        manager.writeList = { _, _ in throw Locked() }
        await service.release("report.txt")
        try await waitUntil { manager.items.first?.state == .completed && manager.activeID == nil }
        XCTAssertNotNil(manager.persistenceError)
        let list = directory.appendingPathComponent(TransferManager.listName), unsaved = directory.appendingPathComponent(TransferManager.unsavedListName)
        let saved = try XCTUnwrap(Self.readList(list)).items
        XCTAssertEqual(saved.first?.state, .transferring, "The list itself still has the transfer under way")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unsaved.path))

        // The app is closed and opened again, the device unlocked by then.
        let reopened = try TransferManager(directory: directory)
        XCTAssertEqual(reopened.items.map(\.state), [.completed])
        XCTAssertNil(reopened.items.first?.partialVersion)
        XCTAssertNil(reopened.persistenceError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unsaved.path), "Once the list is saved, the copy beside it goes")
        XCTAssertEqual(try TransferManager(directory: directory).items.map(\.state), [.completed])

        // Something beside the list that this didn't write is not believed over it.
        for bytes in ["[]", "not a list"] {
            try Data(bytes.utf8).write(to: unsaved)
            XCTAssertEqual(try TransferManager(directory: directory).items.map(\.state), [.completed], bytes)
        }
    }

    func testAConfirmedUploadCanFreeTheSpaceForItsOwnCompletionSaveBeforeClosing() async throws {
        struct Refused: Error {}
        enum Device: CaseIterable, Sendable { case full, locked, unwritable }
        for device in Device.allCases {
            let directory = temporaryURL(), name = "published.txt"
            let service = UploadFixture(held: [name], holdsClose: true)
            addTeardownBlock { await service.finishClose() }
            let manager = try TransferManager(directory: directory)
            manager.progressSaveInterval = .seconds(3_600)
            let id = try await manager.enqueueUpload(consuming: file(name), named: name, to: profile,
                                                      directory: "/srv", conflict: .keepBoth, service: service)
            try await waitUntil { await service.waiting == [name] }
            let list = directory.appendingPathComponent(TransferManager.listName)
            let beside = directory.appendingPathComponent(TransferManager.unsavedListName)
            let stage = Self.stagedFile(manager.items[0], in: directory)
            let start = try XCTUnwrap(Self.readList(list))
            XCTAssertNotNil(start.items[0].partialVersion)
            if device != .locked {
                try FileManager.default.createDirectory(at: beside.appendingPathComponent("blocked"), withIntermediateDirectories: true)
            }
            let atSave = LockedList<Bool>(), write = manager.writeList
            manager.writeList = { bytes, url in
                let staged = FileManager.default.fileExists(atPath: stage.path)
                atSave.add(staged)
                guard device == .full, !staged else { throw Refused() }
                try write(bytes, url)
            }
            await service.release(name)
            try await waitUntil { await service.closing }
            XCTAssertEqual(atSave.values, device == .locked ? [true] : [true, false])
            XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
            XCTAssertEqual(manager.items.map(\.state), [.completed])
            XCTAssertEqual(manager.persistenceError == nil, device == .full)
            let killed = temporaryURL()
            try FileManager.default.copyItem(at: directory, to: killed)
            await service.finishClose()
            try await waitUntil { manager.activeID == nil }
            if device != .locked {
                let obstruction = killed.appendingPathComponent(TransferManager.unsavedListName)
                if FileManager.default.fileExists(atPath: obstruction.path) { try FileManager.default.removeItem(at: obstruction) }
            }
            let reopened = try TransferManager(directory: killed)
            if device == .unwritable {
                // Neither save took. A stale transferring row must not send a second Keep Both copy.
                XCTAssertEqual(reopened.items.map(\.state), [.failed])
                XCTAssertEqual(reopened.items[0].message, RemoteUploadError.sourceUnavailable.localizedDescription)
                XCTAssertThrowsError(try reopened.retry(id, profiles: [profile], service: service))
                try FileManager.default.removeItem(at: beside)
                manager.writeList = write
                manager.saveIfUnsaved()
                XCTAssertNil(manager.persistenceError)
                XCTAssertEqual(try TransferManager(directory: directory).items, manager.items)
            } else {
                XCTAssertEqual(reopened.items, manager.items)
                XCTAssertNil(reopened.items[0].partialVersion)
                try reopened.retry(id, profiles: [profile], service: service)
            }
            XCTAssertNil(reopened.activeID)
            let requests = await service.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    private func entries(_ count: Int) -> [RemoteEntry] {
        (0..<count).map { RemoteEntry(name: "photo \($0).jpg", path: "/data/photo \($0).jpg", kind: .file, size: 8).selectedForTransfer }
    }
    /// Queues copies together, as Copy Here does.
    private func queue(_ files: [RemoteEntry], on manager: TransferManager, service: any RemoteFileUploading) {
        manager.savingOnce {
            for file in files {
                do { try manager.enqueueCopy(of: file, from: other, to: profile, directory: "/srv", service: service) } catch { XCTFail("\(error)") }
            }
            XCTAssertNil(manager.activeID, "Nothing starts until all are queued")
        }
    }
    /// Every list saved from now on, as written. Progress isn't saved while a test counts.
    private func recordSaves(of manager: TransferManager) -> LockedList<Data> {
        let saves = LockedList<Data>(), write = manager.writeList
        manager.progressSaveInterval = .seconds(3_600)
        manager.writeList = { bytes, url in try write(bytes, url); saves.add(bytes) }
        return saves
    }

    /// Every save writes the whole list, so a save for each of many files queued together cost the square of
    /// their number, all of it before the screen could be drawn again.
    func testFilesQueuedRetriedOrRemovedTogetherAreSavedOnceHoweverManyThereAre() async throws {
        for count in [3, 120] {
            let directory = temporaryURL(), list = directory.appendingPathComponent(TransferManager.listName)
            let files = entries(count)
            let service = UploadFixture(failures: Dictionary(uniqueKeysWithValues: files.map { ($0.name, [RemoteFileError.connectionEnded]) }),
                                        remoteFiles: Dictionary(uniqueKeysWithValues: files.map { ($0.path, Data(repeating: 1, count: 8)) }))
            let manager = try TransferManager(directory: directory)
            let saves = recordSaves(of: manager)
            queue(files, on: manager, service: service)
            XCTAssertEqual(saves.values.count, 1)
            XCTAssertEqual(try Self.readList(list)?.items, manager.items, "On disk before the call returns")
            XCTAssertEqual(manager.items.map(\.filename), files.map(\.name))
            XCTAssertEqual(manager.items.map(\.state), [.transferring] + Array(repeating: .queued, count: count - 1))
            XCTAssertEqual(manager.activeID, manager.items.first?.id)

            // Then two saves for each file: what its partial copy holds, before any of it is sent, and its end
            // together with the start of the next.
            try await waitUntil { manager.activeID == nil }
            XCTAssertEqual(manager.items.map(\.state), Array(repeating: .failed, count: count))
            XCTAssertEqual(saves.values.count, 1 + 2 * count)

            manager.savingOnce {
                for item in manager.items {
                    do { try manager.retry(item.id, profiles: [profile, other], service: service) } catch { XCTFail("\(error)") }
                }
            }
            XCTAssertEqual(saves.values.count, 2 + 2 * count)
            XCTAssertEqual(try Self.readList(list)?.items, manager.items)
            try await waitUntil { manager.activeID == nil }
            XCTAssertEqual(manager.items.map(\.state), Array(repeating: .completed, count: count))
            XCTAssertEqual(saves.values.count, 2 + 4 * count)

            manager.savingOnce { for item in manager.items { manager.remove(item.id) } }
            XCTAssertEqual(saves.values.count, 3 + 4 * count)
            XCTAssertEqual(try Self.readList(list)?.items, [])
            manager.savingOnce {}
            XCTAssertEqual(saves.values.count, 3 + 4 * count, "Nothing changed, so nothing is saved")
            let revisions = try saves.values.map { try JSONDecoder().decode(SavedQueue<ManagedTransfer>.self, from: $0).revision }
            XCTAssertEqual(revisions, Array(revisions[0]..<revisions[0] + UInt64(revisions.count)), "Every save counts one more")
        }
    }

    /// The app can be killed between any two saves. Whichever was the last, the next launch lists every file, those
    /// before the one under way as copied and the rest as interrupted, and knows of every partial copy on the server.
    func testAppKilledAfterAnySaveWhileManyFilesAreCopiedReopensToACorrectList() async throws {
        let files = entries(12), directory = temporaryURL(), list = directory.appendingPathComponent(TransferManager.listName)
        let manager = try TransferManager(directory: directory)
        let saves = recordSaves(of: manager)
        let service = StartedFixture { name in
            let saved = try? Self.readList(list)?.items.first { $0.filename == name }
            XCTAssertEqual(saved?.partialVersion, StartedFixture.version, "Saved before any of \(name) is sent")
        }
        queue(files, on: manager, service: service)
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(saves.values.count, 1 + 2 * files.count)
        for (index, bytes) in saves.values.enumerated() {
            guard index <= 2 * files.count else { XCTFail("Unexpected extra save at index \(index)"); continue }
            let killed = temporaryURL()
            try FileManager.default.createDirectory(at: killed, withIntermediateDirectories: false)
            try bytes.write(to: killed.appendingPathComponent(TransferManager.listName))
            let reopened = try TransferManager(directory: killed)
            let copied = index / 2, message = "Killed after save \(index)"
            XCTAssertEqual(reopened.items.map(\.id), manager.items.map(\.id), message)
            XCTAssertEqual(reopened.items.map(\.state), Array(repeating: .completed, count: copied) + Array(repeating: .interrupted, count: files.count - copied), message)
            XCTAssertEqual(reopened.items.filter { $0.partialVersion != nil }.map(\.filename), index % 2 == 1 ? [files[copied].name] : [], message)
            XCTAssertNil(reopened.persistenceError, message)
        }
    }

    /// Every string saved, as its bytes: two spellings of an accented letter are equal as strings.
    private static func spellings(_ value: Any) -> [[UInt8]] {
        if let text = value as? String { return [Array(text.utf8)] }
        return Mirror(reflecting: value).children.flatMap { spellings($0.value) }
    }

    /// An accented letter has two spellings, one character or a letter and its accent, which differ as names on a
    /// server and are equal here. An item is compared with the one last saved to see whether its bytes can be used
    /// again, so what is saved must have the spelling in the list even where that alone could tell two apart.
    func testNamesAndMessagesAreSavedInTheSpellingTheyHaveInTheList() async throws {
        struct Refused: LocalizedError { let name: String; var errorDescription: String? { "“\(name)” was refused." } }
        let composed = "caf\u{E9}.txt", decomposed = "cafe\u{301}.txt"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        let renamed = "re\u{301}sume\u{301} 2.txt", asked = "na\u{EF}ve.txt", answered = "nai\u{308}ve.txt", failing = "\u{E9}chec.txt"
        let files: [(name: String, conflict: UploadConflictPolicy)] = [
            (composed, .fail), (decomposed, .fail), ("r\u{E9}sum\u{E9}.txt", .keepBoth), (asked, .keepBoth), (failing, .fail)]
        let service = UploadFixture(failures: [failing: [Refused(name: composed), Refused(name: decomposed)]],
                                    published: ["résumé.txt": renamed, asked: answered],
                                    remoteFiles: Dictionary(files.map { ("/data/" + $0.name, Data(repeating: 1, count: 8)) }) { first, _ in first })
        let directory = temporaryURL(), list = directory.appendingPathComponent(TransferManager.listName)
        let manager = try TransferManager(directory: directory)
        let saves = recordSaves(of: manager)
        var compared = 0
        manager.didChange = { // Straight after each save.
            compared += 1
            XCTAssertEqual(try? Self.readList(list)?.items.map(Self.spellings), manager.items.map(Self.spellings), "After save \(saves.values.count)")
        }
        manager.savingOnce {
            for file in files {
                let entry = RemoteEntry(name: file.name, path: "/data/" + file.name, kind: .file, size: 8).selectedForTransfer
                do { try manager.enqueueCopy(of: entry, from: other, to: profile, directory: "/srv", conflict: file.conflict, service: service) }
                catch { XCTFail("\(error)") }
            }
        }
        try await waitUntil { manager.activeID == nil }
        let id = try XCTUnwrap(manager.items.last?.id)
        // The two messages differ only in the spelling they quote.
        for quoted in [composed, decomposed] {
            XCTAssertEqual(manager.items.map(\.state), [.completed, .completed, .completed, .completed, .failed])
            XCTAssertEqual(try Self.readList(list)?.items.last?.message.map { Array($0.utf8) }, Array("“\(quoted)” was refused.".utf8))
            manager.savingOnce { do { try manager.retry(id, profiles: [profile, other], service: service) } catch { XCTFail("\(error)") } }
            try await waitUntil { manager.activeID == nil }
        }
        XCTAssertEqual(manager.items.map(\.state), Array(repeating: .completed, count: files.count))
        XCTAssertGreaterThanOrEqual(compared, saves.values.count)
        // A name the server gave replaces the one asked for, unless they differ only in spelling.
        let names = [composed, decomposed, renamed, asked, failing].map { Array($0.utf8) }
        XCTAssertEqual(try TransferManager(directory: directory).items.map { Array($0.filename.utf8) }, names)
    }

    private func row(_ name: String, _ state: ManagedTransferState, to destination: ConnectionProfile? = nil, copied: Bool = false,
                     partial: Bool = false, message: String? = nil) -> ManagedTransfer {
        .init(id: UUID(), destination: destination ?? profile, directory: "/srv", filename: name,
              source: copied ? .remote(profile: other, path: "/data/" + name, canonicalRoot: "/data") : .local,
              expectedBytes: 8, conflict: .fail, state: state, sentBytes: partial ? 4 : 0, message: message,
              partialVersion: partial ? StartedFixture.version : nil, nameTaken: false)
    }
    /// A queue with these transfers already in it, and the file of each upload that can still be sent.
    private func openQueue(of rows: [ManagedTransfer]) throws -> (manager: TransferManager, directory: URL) {
        let directory = try temporaryFolder()
        for row in rows where row.source == .local && row.state != .completed {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(row.id.uuidString), withIntermediateDirectories: false)
            try Self.contents(row).write(to: Self.stagedFile(row, in: directory))
        }
        try JSONEncoder().encode(SavedQueue(revision: 1, items: rows)).write(to: directory.appendingPathComponent(TransferManager.listName))
        let manager = try TransferManager(directory: directory)
        XCTAssertEqual(manager.items, rows)
        return (manager, directory)
    }
    private static func contents(_ row: ManagedTransfer) -> Data { Data("What \(row.filename) holds".utf8) }
    private static func stagedFile(_ row: ManagedTransfer, in directory: URL) -> URL {
        directory.appendingPathComponent(row.id.uuidString).appendingPathComponent(row.filename)
    }
    /// What the next launch would find had the app been killed just before each save from now on: the queue's
    /// folder as it was then. `saving` is called at the same moment.
    private func recordKills(of manager: TransferManager, in directory: URL, saving: @escaping @Sendable () -> Void = {}) throws -> LockedList<URL> {
        let folders = LockedList<URL>(), root = try temporaryFolder(), write = manager.writeList
        manager.progressSaveInterval = .seconds(3_600)
        manager.writeList = { bytes, url in
            let copy = root.appendingPathComponent("\(folders.values.count)")
            try FileManager.default.copyItem(at: directory, to: copy)
            folders.add(copy); saving()
            try write(bytes, url)
        }
        return folders
    }

    /// The transfer that has finished is saved together with the start of the next, so nothing may be asked of a server
    /// until that is on disk. Killed before a save, the app reopens to the list as it was after the one before.
    func testAppKilledBeforeAnySaveHasAskedForNothingTheSavedListDoesNotShow() async throws {
        let earlier = [row("sent.txt", .completed, copied: true), row("stopped.txt", .interrupted, copied: true, partial: true, message: "Stopped.")]
        let files = entries(6), (manager, directory) = try openQueue(of: earlier), list = directory.appendingPathComponent(TransferManager.listName)
        let events = LockedList<String>()
        let kills = try recordKills(of: manager, in: directory) { events.add("save") }
        let service = StartedFixture(sending: { events.add("send " + $0) }, called: { name in
            events.add("ask " + name)
            let place = files.firstIndex { $0.name == name } ?? 0
            XCTAssertEqual(try? Self.readList(list)?.items.dropFirst(earlier.count).map(\.state),
                           Array(repeating: .completed, count: place) + [.transferring] + Array(repeating: .queued, count: files.count - place - 1), name)
        })
        queue(files, on: manager, service: service)
        XCTAssertEqual(events.values, ["save"], "Saved before anything is asked of a server")
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(events.values, ["save"] + files.flatMap { ["ask " + $0.name, "save", "send " + $0.name, "save"] })

        XCTAssertEqual(kills.values.count, 1 + 2 * files.count)
        for (index, folder) in kills.values.enumerated() {
            guard index <= 2 * files.count else { XCTFail("Unexpected extra save at index \(index)"); continue }
            let reopened = try TransferManager(directory: folder), message = "Killed before save \(index)"
            XCTAssertEqual(Array(reopened.items.prefix(earlier.count)), earlier, message)
            let added = reopened.items.dropFirst(earlier.count)
            guard index > 0 else { XCTAssertTrue(added.isEmpty, "None of the files chosen are listed yet"); continue }
            let copied = (index - 1) / 2
            XCTAssertEqual(added.map(\.state), Array(repeating: .completed, count: copied) + Array(repeating: .interrupted, count: files.count - copied), message)
            XCTAssertEqual(added.filter { $0.partialVersion != nil }.map(\.filename), index % 2 == 0 ? [files[copied].name] : [], message)
        }
    }

    func testChangingSerialServicesSavesTheResultBeforeWaitingForTheOldSessionToClose() async throws {
        let manager = try TransferManager(directory: temporaryURL())
        let saves = recordSaves(of: manager)
        let first = UploadFixture(holdsClose: true), second = UploadFixture()
        addTeardownBlock { await first.finishClose() }
        manager.setForeground(false)
        try await manager.enqueueUpload(consuming: file("first"), named: "first", to: profile, directory: "/srv", service: first)
        try await manager.enqueueUpload(consuming: file("second"), named: "second", to: profile, directory: "/srv", service: second)
        manager.setForeground(true)
        try await waitUntil { await first.closing }
        let held = try JSONDecoder().decode(SavedQueue<ManagedTransfer>.self, from: XCTUnwrap(saves.values.last))
        XCTAssertEqual(held.items.map(\.state), [.completed, .queued])
        let requests = await second.requests
        XCTAssertTrue(requests.isEmpty)
        let before = saves.values.count
        await first.finishClose()
        try await waitUntil { manager.activeID == nil }
        let later = try saves.values.dropFirst(before).map { try JSONDecoder().decode(SavedQueue<ManagedTransfer>.self, from: $0) }
        XCTAssertEqual(later.first?.items.map(\.state), [.completed, .transferring])
        XCTAssertEqual(later.last?.items.map(\.state), [.completed, .completed])
    }

    func testAppKilledBeforeARetryOfSeveralIsSavedStillListsThemAsTheyWere() async throws {
        let rows = [row("failed.txt", .failed, copied: true, partial: true, message: "The connection ended."),
                    row("upload.txt", .interrupted, partial: true, message: "Stopped."), row("cancelled.txt", .cancelled)]
        let (manager, directory) = try openQueue(of: rows)
        let kills = try recordKills(of: manager, in: directory)
        let service = StartedFixture(sending: { _ in })
        manager.savingOnce {
            for row in rows { do { try manager.retry(row.id, profiles: [profile, other], service: service) } catch { XCTFail("\(error)") } }
        }
        XCTAssertEqual(kills.values.count, 1)
        let killed = try XCTUnwrap(kills.values.first), reopened = try TransferManager(directory: killed)
        XCTAssertEqual(reopened.items, rows, "With what each knows of its partial copy")
        for row in rows.dropFirst() { XCTAssertEqual(try Data(contentsOf: Self.stagedFile(row, in: killed)), Self.contents(row)) }
        // And each can be retried again.
        for row in rows { try reopened.retry(row.id, profiles: [profile, other], service: service) }
        try await waitUntil { manager.activeID == nil && reopened.activeID == nil }
        for queue in [manager, reopened] { XCTAssertEqual(queue.items.map(\.state), [.completed, .completed, .completed]) }
    }

    /// An upload's file is deleted before the list without it is saved. Killed between the two, the app lists it as one
    /// that can't be sent: one upload if they are removed one by one, and all of them if they are removed together.
    func testAppKilledBeforeARemovalIsSavedListsOnlyWhatWasBeingRemovedAsUnavailable() throws {
        let rows = [row("first.txt", .failed, partial: true, message: "The connection ended."), row("second.txt", .interrupted, partial: true, message: "Stopped."),
                    row("sent.txt", .completed), row("copy.txt", .interrupted, copied: true, partial: true, message: "Stopped."),
                    row("elsewhere.txt", .interrupted, to: other, partial: true, message: "Stopped.")]
        let removed = rows.dropLast(), kept = rows[4]
        func unavailable(_ row: ManagedTransfer) -> ManagedTransfer {
            var row = row
            row.state = .failed; row.message = RemoteUploadError.sourceUnavailable.localizedDescription; row.partialVersion = nil
            return row
        }
        let expected = [true: [[unavailable(rows[0]), unavailable(rows[1])] + rows[2...]],
                        false: [[unavailable(rows[0])] + rows[1...], [unavailable(rows[1])] + rows[2...], Array(rows[2...]), Array(rows[3...])]]
        for together in [true, false] {
            let (manager, directory) = try openQueue(of: rows)
            let kills = try recordKills(of: manager, in: directory)
            if together { manager.savingOnce { for row in removed { manager.remove(row.id) } } } else { for row in removed { manager.remove(row.id) } }
            XCTAssertEqual(manager.items, [kept])
            for folder in kills.values + [directory] { XCTAssertTrue(FileManager.default.fileExists(atPath: Self.stagedFile(kept, in: folder).path)) }
            let reopened = try kills.values.map { try TransferManager(directory: $0) }
            XCTAssertEqual(reopened.map(\.items), expected[together])
            // What is listed again can be removed again.
            for queue in reopened {
                for item in queue.items where item.id != kept.id { queue.remove(item.id) }
                XCTAssertEqual(queue.items, [kept])
            }
        }
    }

    /// A full list: three cancelled uploads that give way first, a fourth and a failed one that don't have to, and the rest.
    private func fullList(_ rest: ManagedTransferState = .completed) -> [ManagedTransfer] {
        ["first.txt", "second.txt", "third.txt", "fourth.txt"].map { row($0, .cancelled) }
            + [row("failed.txt", .failed, partial: true, message: "The connection ended.")]
            + (5..<TransferManager.maximumItems).map { row("old \($0).txt", rest, copied: true) }
    }
    private func assertFiles(of rows: some Sequence<ManagedTransfer>, areIn directory: URL, _ present: Bool = true, message: String = "",
                             line: UInt = #line) {
        for row in rows {
            let bytes = try? Data(contentsOf: Self.stagedFile(row, in: directory))
            XCTAssertEqual(bytes, present ? Self.contents(row) : nil, "\(row.filename) \(message)", line: line)
            if !present {
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(row.id.uuidString).path), "\(row.filename) \(message)", line: line)
            }
        }
    }
    /// A copy of the queue's folder just after each save, before anything else is done.
    private func recordKillsAfterSaves(of manager: TransferManager, in directory: URL) throws -> LockedList<URL> {
        let folders = LockedList<URL>(), root = try temporaryFolder()
        manager.didChange = {
            let copy = root.appendingPathComponent("\(folders.values.count)")
            do { try FileManager.default.copyItem(at: directory, to: copy) } catch { XCTFail("\(error)") }
            folders.add(copy)
        }
        return folders
    }

    /// Files queued into a full list take the places of its oldest finished transfers, and a cancelled upload there still
    /// has its file. Those go only once the list without them is saved, so there is no moment at which a kill leaves a
    /// cancelled upload in the list without its file, whether or not a transfer starts with that save.
    func testAppKilledWhileFilesQueuedIntoAFullListAreSavedHasEveryListedUploadsFile() async throws {
        for foreground in [true, false] {
            let rows = fullList(), (manager, directory) = try openQueue(of: rows), files = entries(3)
            manager.setForeground(foreground)
            let before = try recordKills(of: manager, in: directory), after = try recordKillsAfterSaves(of: manager, in: directory)
            queue(files, on: manager, service: StartedFixture(sending: { _ in }))
            // Before the call returns, and in one save.
            XCTAssertEqual(before.values.count, 1)
            XCTAssertEqual(after.values.count, 1)
            assertFiles(of: rows[..<3], areIn: directory, false)
            assertFiles(of: rows[3...4], areIn: directory)
            let listed = manager.items.map(\.id)
            XCTAssertEqual(listed.dropLast(3), rows.map(\.id)[3...])
            XCTAssertEqual(manager.items.suffix(3).map(\.filename), files.map(\.name))
            manager.didChange = nil
            await manager.interrupt(reason: "Stopped for the test.")

            // Before the save: the list and the files as they were, and each can be sent again.
            let unsaved = try XCTUnwrap(before.values.first), earlier = try TransferManager(directory: unsaved)
            XCTAssertEqual(earlier.items, rows)
            assertFiles(of: rows[...4], areIn: unsaved)
            let service = UploadFixture()
            for row in rows[..<3] { try earlier.retry(row.id, profiles: [profile], service: service) }
            try await waitUntil { earlier.activeID == nil }
            XCTAssertEqual(earlier.items.prefix(4).map(\.state), [.completed, .completed, .completed, .cancelled])
            for row in rows[..<3] {
                let received = await service.received[row.filename]
                XCTAssertEqual(received, Self.contents(row))
            }

            // Between the save and the deletions: the new list, and no file that nothing in it owns.
            let saved = try XCTUnwrap(after.values.first)
            assertFiles(of: rows[...4], areIn: saved, message: "is still there")
            let later = try TransferManager(directory: saved)
            XCTAssertEqual(later.items.map(\.id), listed)
            XCTAssertEqual(Array(later.items.dropLast(3)), Array(rows[3...]))
            XCTAssertEqual(later.items.suffix(3).map(\.state), [.interrupted, .interrupted, .interrupted])
            assertFiles(of: rows[..<3], areIn: saved, false)
            assertFiles(of: rows[3...4], areIn: saved)
        }
    }

    /// Transfers that gave way have gone from the list even if it can't be saved, so their files go before the call
    /// returns and not at some later save. As those may be what a full device needed, the list is then saved once more.
    func testARefusedSaveOfFilesQueuedIntoAFullListIsTriedAgainOnceTheFilesThatGaveWayAreGone() async throws {
        struct Refused: Error {}
        enum Device: CaseIterable { case full, locked, lockedAndFull }
        for device in Device.allCases {
            let rows = fullList(), (manager, directory) = try openQueue(of: rows)
            manager.setForeground(true)
            let list = directory.appendingPathComponent(TransferManager.listName), unsaved = directory.appendingPathComponent(TransferManager.unsavedListName)
            let evicted = rows[..<3].map { directory.appendingPathComponent($0.id.uuidString).path }
            // Something in its place keeps the copy beside the list from being written.
            if device == .lockedAndFull { try FileManager.default.createDirectory(at: unsaved.appendingPathComponent("in the way"), withIntermediateDirectories: true) }
            let events = LockedList<String>(), write = manager.writeList
            manager.writeList = { bytes, url in
                events.add("save")
                if device != .full || evicted.contains(where: { FileManager.default.fileExists(atPath: $0) }) { throw Refused() }
                try write(bytes, url)
            }
            let after = try recordKillsAfterSaves(of: manager, in: directory)
            queue(entries(3), on: manager, service: StartedFixture(sending: { _ in }, called: { events.add("ask " + $0) }))
            XCTAssertEqual(events.values, ["save", "save"], "\(device)")
            assertFiles(of: rows[..<3], areIn: directory, false, message: "\(device)")
            assertFiles(of: rows[3...4], areIn: directory, message: "\(device)")
            let items = manager.items
            manager.didChange = nil
            switch device {
            case .full:
                XCTAssertNil(manager.persistenceError)
                XCTAssertEqual(try Self.readList(list)?.items, items)
                XCTAssertFalse(FileManager.default.fileExists(atPath: unsaved.path))
            case .locked:
                XCTAssertNotNil(manager.persistenceError)
                XCTAssertEqual(try Self.readList(list)?.items, rows)
                XCTAssertEqual(try Self.readList(unsaved)?.items, items)
            case .lockedAndFull:
                XCTAssertNotNil(manager.persistenceError)
                XCTAssertEqual(try Self.readList(list)?.items, rows)
            }
            // Killed after either try, the later of the two copies is the one opened. With neither written, all that is known
            // is the old list, and the files that gave way have gone only by the second.
            XCTAssertEqual(after.values.count, 2)
            for (index, folder) in after.values.enumerated() {
                if device == .lockedAndFull { try FileManager.default.removeItem(at: folder.appendingPathComponent(TransferManager.unsavedListName)) }
                let reopened = try TransferManager(directory: folder), message = "\(device), killed after try \(index)"
                if device == .lockedAndFull {
                    XCTAssertEqual(reopened.items.map(\.id), rows.map(\.id), message)
                    XCTAssertEqual(reopened.items.prefix(5).map(\.state), (index == 0 ? [.cancelled, .cancelled, .cancelled] : [.failed, .failed, .failed]) + [.cancelled, .failed], message)
                } else {
                    XCTAssertEqual(reopened.items.map(\.id), items.map(\.id), message)
                    assertFiles(of: rows[..<3], areIn: folder, false, message: message)
                }
                assertFiles(of: rows[3...4], areIn: folder, message: message)
            }
            // Once it can be, the list is saved as it is by then.
            if device == .lockedAndFull { try FileManager.default.removeItem(at: unsaved) }
            manager.writeList = write
            manager.saveIfUnsaved()
            try await waitUntil { manager.activeID == nil }
            XCTAssertEqual(try TransferManager(directory: directory).items, manager.items, "\(device)")
            XCTAssertEqual(manager.items.suffix(3).map(\.state), [.completed, .completed, .completed], "\(device)")
        }
    }

    /// Some of the files are refused after others have taken the places of cancelled uploads, the last for want of any more.
    func testFilesRefusedAfterOthersTookPlacesInAFullListChangeNeitherWhatIsSavedNorWhatIsDeleted() throws {
        let rows = fullList(.failed), (manager, directory) = try openQueue(of: rows)
        manager.setForeground(false)
        let before = try recordKills(of: manager, in: directory)
        let names = ["a.txt", "tab\tname", "b.txt", "c.txt", "d.txt", "e.txt", "f.txt"]
        var refused: [String] = []
        manager.savingOnce {
            for name in names {
                let entry = RemoteEntry(name: name, path: "/data/" + name, kind: .file, size: 8).selectedForTransfer
                do { try manager.enqueueCopy(of: entry, from: other, to: profile, directory: "/srv", service: StartedFixture(sending: { _ in })) }
                catch { refused.append(name + ": " + error.localizedDescription) }
            }
            assertFiles(of: rows[...4], areIn: directory, message: "until the list is saved")
        }
        let full = TransferManagerError.queueFull.localizedDescription
        XCTAssertEqual(refused, ["tab\tname: " + RemoteUploadError.invalidName.localizedDescription, "e.txt: " + full, "f.txt: " + full])
        XCTAssertEqual(manager.items.map(\.filename), rows.dropFirst(4).map(\.filename) + ["a.txt", "b.txt", "c.txt", "d.txt"])
        XCTAssertEqual(before.values.count, 1)
        assertFiles(of: rows[..<4], areIn: directory, false)
        assertFiles(of: rows[4...4], areIn: directory)
        let killed = try XCTUnwrap(before.values.first)
        XCTAssertEqual(try TransferManager(directory: killed).items, rows)
        assertFiles(of: rows[...4], areIn: killed)
        XCTAssertEqual(try TransferManager(directory: directory).items.map(\.id), manager.items.map(\.id))
    }

    /// A device can lock just as many files are queued, and unlock while they are being copied.
    func testFilesQueuedTogetherWhileTheListCannotBeSavedAreKeptBesideItAndSavedLater() async throws {
        let files = entries(6), directory = temporaryURL()
        let service = UploadFixture(held: [files[3].name], remoteFiles: Dictionary(uniqueKeysWithValues: files.map { ($0.path, Data(repeating: 1, count: 8)) }))
        let manager = try TransferManager(directory: directory), write = manager.writeList
        struct Locked: Error {}
        manager.writeList = { _, _ in throw Locked() }
        queue(files, on: manager, service: service)
        XCTAssertNotNil(manager.persistenceError)
        let list = directory.appendingPathComponent(TransferManager.listName), unsaved = directory.appendingPathComponent(TransferManager.unsavedListName)
        XCTAssertEqual(try Self.readList(list)?.items, [])
        XCTAssertEqual(try Self.readList(unsaved)?.items, manager.items)
        try await waitUntil { await service.waiting == [files[3].name] }
        XCTAssertEqual(try Self.readList(unsaved)?.items, manager.items)

        manager.writeList = write
        manager.saveIfUnsaved()
        XCTAssertNil(manager.persistenceError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unsaved.path))
        XCTAssertEqual(try Self.readList(list)?.items, manager.items, "Items last changed while nothing could be saved are saved as they are now")
        XCTAssertEqual(try TransferManager(directory: directory).items.map(\.state), [.completed, .completed, .completed, .interrupted, .interrupted, .interrupted])
        await manager.interrupt(reason: "Stopped for the test.")
    }

    /// Bytes kept from the last save are used only for an item that hasn't changed since.
    func testAListEncodedFromKeptBytesIsTheListAsItIsNow() throws {
        let encoder = SavedQueueEncoder<ManagedTransfer>()
        func check(_ items: [ManagedTransfer], _ revision: UInt64, line: UInt = #line) throws {
            let bytes = try encoder.encode(.init(revision: revision, items: items))
            let read = try JSONDecoder().decode(SavedQueue<ManagedTransfer>.self, from: bytes)
            XCTAssertEqual(read.revision, revision, line: line)
            XCTAssertEqual(read.items, items, line: line)
            let whole = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SavedQueue(revision: revision, items: items))) as? NSDictionary
            XCTAssertEqual(try JSONSerialization.jsonObject(with: bytes) as? NSDictionary, whole, line: line)
        }
        func item(_ name: String, _ source: ManagedTransfer.Source) -> ManagedTransfer {
            .init(id: UUID(), destination: profile, directory: "/srv/\"quoted\"\\", filename: name, source: source, expectedBytes: 5, conflict: .fail,
                  state: .queued, sentBytes: 0, message: nil, partialVersion: nil, nameTaken: false)
        }
        try check([], 1)
        var items = [item("café 東京 \"a\"],[{.txt", .local), item("b", .remote(profile: other, path: "/data/b", canonicalRoot: "/data")), item("c", .local)]
        try check(items, 2)
        items[0].filename = "renamed.txt"; try check(items, 3)
        items[0].expectedBytes = nil; try check(items, 4)
        items[0].conflict = .keepBoth; try check(items, 5)
        items[0].state = .failed; try check(items, 6)
        items[0].sentBytes = .max; try check(items, 7)
        items[0].message = "Line one\nline two \u{2028}"; try check(items, 8)
        items[0].partialVersion = .init(size: 9, modifiedAt: Date(timeIntervalSince1970: 1_790_000_000.123456)); try check(items, 9)
        items[0].nameTaken = true; try check(items, 10)
        items.remove(at: 1); try check(items, 11)
        items.append(item("d", .local)); try check(items, UInt64.max)
    }

    /// The list and the copy beside it can both be there, the copy having outlived a save: its removal failed,
    /// or the app ended between the two. Which was saved later is read from the count each carries and not
    /// from the files' dates, so an older one is never opened, to sweep the staged file of an upload queued
    /// since and then be saved over the newer.
    func testOfTheListAndTheCopyBesideItTheLaterSaveIsOpenedWhateverTheirDatesSay() async throws {
        let template = temporaryURL()
        let service = UploadFixture(held: ["first.txt", "second.txt"])
        let manager = try TransferManager(directory: template)
        _ = try await manager.enqueueUpload(consuming: try file("first.txt"), named: "first.txt", to: profile, directory: "/srv", service: service)
        let earlier = SavedQueue<ManagedTransfer>(revision: 40, items: manager.items)
        _ = try await manager.enqueueUpload(consuming: try file("second.txt"), named: "second.txt", to: profile, directory: "/srv", service: service)
        let later = SavedQueue<ManagedTransfer>(revision: 41, items: manager.items)
        let second = try XCTUnwrap(manager.items.first { $0.filename == "second.txt" })
        await manager.interrupt(reason: "Stopped for the test.")

        let now = Date(), before = now.addingTimeInterval(-3_600)
        func opened(list: SavedQueue<ManagedTransfer>, copy: SavedQueue<ManagedTransfer>, listDated: Date, copyDated: Date,
                    copyReadable: Bool = true) throws -> (directory: URL, manager: Result<TransferManager, Error>) {
            let fresh = temporaryURL()
            addTeardownBlock {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fresh.appendingPathComponent(TransferManager.unsavedListName).path)
            }
            try FileManager.default.copyItem(at: template, to: fresh)
            for (name, saved, date) in [(TransferManager.listName, list, listDated), (TransferManager.unsavedListName, copy, copyDated)] {
                let url = fresh.appendingPathComponent(name)
                try JSONEncoder().encode(saved).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            }
            if !copyReadable {
                try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fresh.appendingPathComponent(TransferManager.unsavedListName).path)
            }
            return (fresh, Result { try TransferManager(directory: fresh) })
        }
        func staged(in directory: URL) -> Bool {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(second.id.uuidString).appendingPathComponent("second.txt").path)
        }
        for (dates, listDated, copyDated) in [("the list dated later", now, before), ("both dated alike", now, now), ("the copy dated later", before, now)] {
            for (which, list, copy) in [("the list saved later", later, earlier), ("the copy saved later", earlier, later)] {
                let what = which + ", " + dates
                let (folder, result) = try opened(list: list, copy: copy, listDated: listDated, copyDated: copyDated)
                let reopened = try result.get()
                XCTAssertEqual(reopened.items.map(\.filename), ["first.txt", "second.txt"], what)
                XCTAssertTrue(staged(in: folder), "The upload queued since keeps its staged file: " + what)
                XCTAssertNil(reopened.persistenceError, what)
                XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(TransferManager.unsavedListName).path), what)
                let saved = try XCTUnwrap(Self.readList(folder.appendingPathComponent(TransferManager.listName)))
                XCTAssertEqual(saved.items.map(\.filename), ["first.txt", "second.txt"], what)
                XCTAssertGreaterThan(saved.revision, later.revision, "The next save counts on from the later of the two: " + what)
            }
        }
        // A copy that can't be read, as on a device still locked, may be the later: nothing is opened on the
        // list alone, so nothing of the later one is swept or saved over.
        let (folder, result) = try opened(list: earlier, copy: later, listDated: now, copyDated: before, copyReadable: false)
        XCTAssertThrowsError(try result.get())
        XCTAssertTrue(staged(in: folder))
        XCTAssertEqual(try XCTUnwrap(Self.readList(folder.appendingPathComponent(TransferManager.listName))).revision, earlier.revision)
        // Nor is a file that can't even be looked at taken for one that isn't there.
        let closed = temporaryURL()
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path)
        }
        try JSONEncoder().encode(later).write(to: closed.appendingPathComponent(TransferManager.unsavedListName))
        XCTAssertNil(try Self.readList(closed.appendingPathComponent(TransferManager.listName)))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed.path)
        XCTAssertThrowsError(try Self.readList(closed.appendingPathComponent(TransferManager.unsavedListName)))
    }

    func testOnlyOrdinaryNamesAndRegularFilesAreQueuedAndFinishedTransfersCanBeCleared() async throws {
        let directory = temporaryURL()
        let service = UploadFixture()
        let manager = try TransferManager(directory: directory)
        let source = try file("fine.txt")
        for name in ["", ".", "..", "a/b", "nul\u{0}", ".rf-upload-x", "tab\tname"] {
            do {
                try await manager.enqueueUpload(consuming: source, named: name, to: profile, directory: "/srv", service: service)
                XCTFail(name.debugDescription)
            } catch RemoteUploadError.invalidName {}
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "A refused file is left where it was")
        do {
            try await manager.enqueueUpload(consuming: source.deletingLastPathComponent(), named: "folder", to: profile, directory: "/srv", service: service)
            XCTFail("A directory cannot be uploaded")
        } catch TransferManagerError.notRegularFile {}
        XCTAssertTrue(manager.items.isEmpty)
        try await manager.enqueueUpload(consuming: source, named: "fine.txt", to: profile, directory: "/srv", service: service)
        try await waitUntil { manager.activeID == nil }
        manager.removeFinished()
        XCTAssertTrue(manager.items.isEmpty)
        XCTAssertTrue(try TransferManager(directory: directory).items.isEmpty, "The cleared list is what is saved")
    }

    func testNumberedNamesKeepTheExtensionAndPartialNamesAreOnlyTheAppsOwn() {
        XCTAssertEqual(Array(UploadRequest.numberedNames(for: "notes.txt").prefix(3)), ["notes.txt", "notes 2.txt", "notes 3.txt"])
        XCTAssertEqual(Array(UploadRequest.numberedNames(for: "archive.tar.gz").prefix(2)), ["archive.tar.gz", "archive.tar 2.gz"])
        XCTAssertEqual(Array(UploadRequest.numberedNames(for: ".profile").prefix(2)), [".profile", ".profile 2"])
        XCTAssertEqual(Array(UploadRequest.numberedNames(for: "Makefile").prefix(2)), ["Makefile", "Makefile 2"])
        XCTAssertEqual(UploadRequest.numberedNames(for: "notes.txt").count, 100)
        // A name at the length limit has no room for a number: those candidates are left out.
        let long = String(repeating: "n", count: 251) + ".txt"
        XCTAssertEqual(UploadRequest.numberedNames(for: long), [long])
        let id = UUID()
        XCTAssertTrue(UploadRequest.isPartialName(UploadRequest.partialName(for: id)))
        for name in ["notes.txt", ".rf-upload-.part", ".rf-upload-not-a-uuid.part", UploadRequest.partialName(for: id) + ".txt", "x" + UploadRequest.partialName(for: id)] {
            XCTAssertFalse(UploadRequest.isPartialName(name), name)
        }
        XCTAssertFalse(UploadRequest.isValidName(UploadRequest.partialName(for: id)), "A person's file is never given a partial copy's name")
    }

    func testRemovingAPausedUploadAfterDisconnectStillDeletesItsServerPartial() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["paused.bin"])
        let manager = try TransferManager(directory: directory)
        let id = try await manager.enqueueUpload(consuming: try file("paused.bin"), named: "paused.bin", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["paused.bin"] }
        manager.pause(id)
        try await waitUntil { manager.activeID == nil && manager.items.first?.state == .paused }
        await manager.interrupt(reason: "Disconnected.")
        XCTAssertEqual(manager.items.first?.state, .paused, "Paused uploads stay paused through Disconnect")
        manager.remove(id, service: service)
        XCTAssertTrue(manager.items.isEmpty)
        try await waitUntil { await service.removedPartials == [UploadRequest.partialName(for: id)] }
    }

    func testPausingJustAsUploadPublishesRecordsCompletionInsteadOfLeavingStalePause() async throws {
        let directory = temporaryURL()
        let manager = try TransferManager(directory: directory)
        let published = PublishRaceFixture()
        var completed = false
        let id = try await manager.enqueueUpload(consuming: try file("race.bin"), named: "race.bin", to: profile, directory: "/srv",
                                           service: published, onCompletion: { _ in completed = true })
        try await waitUntil { await published.inPublish }
        manager.pause(id)
        await published.finishPublish()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertNil(manager.items.first?.partialVersion)
        XCTAssertTrue(completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(id.uuidString).path))
    }

    func testCancelActiveFollowedByDisconnectDropsItsCleanupInsteadOfReconnecting() async throws {
        let directory = temporaryURL()
        let service = UploadFixture(held: ["active.bin"])
        let manager = try TransferManager(directory: directory)
        let id = try await manager.enqueueUpload(consuming: try file("active.bin"), named: "active.bin", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting == ["active.bin"] }
        manager.cancel(id)
        await manager.interrupt(reason: "Disconnected.")
        try await waitUntil { manager.activeID == nil }
        let removed = await service.removedPartials
        XCTAssertTrue(removed.isEmpty, "A cancel before Disconnect must not reconnect to delete the partial after Disconnect")
    }
}

private actor PublishRaceFixture: RemoteFileUploading {
    private(set) var inPublish = false
    private var release: CheckedContinuation<Void, Never>?
    func finishPublish() { release?.resume(); release = nil }
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let version = try await source.describe()
        await started(version, 0)
        inPublish = true
        await withCheckedContinuation { release = $0 }
        return RemoteEntry(name: request.name, path: request.directory + "/" + request.name, kind: .file,
                           size: version.size, modifiedAt: version.modifiedAt)
    }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {}
}

private func XCTUnwrapAsync<T>(_ value: @autoclosure () async -> T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    let unwrapped = await value()
    return try XCTUnwrap(unwrapped, file: file, line: line)
}

/// These two stateful doubles model an owned partial. Actual verification
/// against the source and a changed remote name is exercised over SFTP.
protocol SimulatedUploadCleaning: ManagedUploadCleaning {}
extension SimulatedUploadCleaning {
    func cleanUpUpload(profile: ConnectionProfile, directory: String, partialName: String, backupID: UUID?,
                       restoring name: String?, action: UploadCleanup, onRestored: UploadRestored?) async throws {
        if case .restoreOnly = action { return }
        try await removePartialUpload(profile: profile, directory: directory, partialName: partialName, restoring: name)
    }
}
extension UploadFixture: SimulatedUploadCleaning {}
extension OverlappingUploadFixture: SimulatedUploadCleaning {}

/// A destination that takes whatever its source sends, with failures and holds a test asks for.
private actor UploadFixture: RemoteFileUploading, RemoteFileStreaming, FakeFileService, RemoteFileSessionClosing {
    struct Request { let profile: ConnectionProfile; let request: UploadRequest }
    struct Stream { let profile: ConnectionProfile; let path: String; let root: String }
    private(set) var requests: [Request] = []
    private(set) var received: [String: Data] = [:]
    private(set) var removedPartials: [String] = []
    private(set) var waiting: [String] = []
    private(set) var streamed: [Stream] = []
    private(set) var sessionCloses = 0, disconnects = 0
    private(set) var liveHosts = Set<UUID>()
    private(set) var authentications = [UUID]()
    private func use(_ profile: ConnectionProfile) {
        if liveHosts.insert(profile.id).inserted { authentications.append(profile.id) }
    }
    private var held: Set<String>
    private var preflightFailure: RemoteUploadError?
    func refuseBeforeStart(_ error: RemoteUploadError) { preflightFailure = error }
    /// Errors to throw, in turn, once the transfer has started.
    private var failures: [String: [Error]]
    /// The name a file is given when it isn't the one asked for.
    private let published: [String: String]
    private let remoteFiles: [String: Data]
    /// Whether closing waits to be told to finish, as closing a real connection takes a moment.
    private var holdsClose: Bool
    private(set) var closing = false

    /// Whether a held transfer has had some of its bytes confirmed before it stops moving.
    private let confirmsBeforeHolding: Bool

    init(held: Set<String> = [], failures: [String: [Error]] = [:], published: [String: String] = [:], remoteFiles: [String: Data] = [:],
         holdsClose: Bool = false, confirmsBeforeHolding: Bool = false) {
        self.held = held; self.failures = failures; self.published = published; self.remoteFiles = remoteFiles
        self.holdsClose = holdsClose; self.confirmsBeforeHolding = confirmsBeforeHolding
    }
    func holdClose() { holdsClose = true }
    func finishClose() { holdsClose = false }
    func release(_ name: String) { held.remove(name) }
    private func isHeld(_ name: String) -> Bool { held.contains(name) }
    private func nextFailure(_ name: String) -> Error? {
        guard var queue = failures[name], !queue.isEmpty else { return nil }
        let error = queue.removeFirst()
        failures[name] = queue
        return error
    }
    private func append(_ data: Data, to name: String) { received[name, default: Data()].append(data) }

    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        use(profile)
        requests.append(.init(profile: profile, request: request))
        if let preflightFailure { throw preflightFailure }
        let version = try await source.describe()
        await started(version, 0)
        if isHeld(request.name) {
            if confirmsBeforeHolding { await progress(.init(receivedBytes: min(1_000, version.size), totalBytes: version.size)) }
            waiting.append(request.name)
            while isHeld(request.name) { try await Task.sleep(for: .milliseconds(5)) }
        }
        if let failure = nextFailure(request.name) {
            // Some of it arrived before the failure.
            await progress(.init(receivedBytes: min(1_000, version.size), totalBytes: version.size))
            throw failure
        }
        received[request.name] = Data()
        try await source.send(from: 0, expecting: version) { [self] chunk in
            await append(chunk, to: request.name)
            await progress(.init(receivedBytes: UInt64(await received[request.name]?.count ?? 0), totalBytes: version.size))
        }
        try Task.checkCancellation()
        let name = request.conflict == .keepBoth ? published[request.name] ?? request.name : request.name
        return RemoteEntry(name: name, path: request.directory + "/" + name, kind: .file, size: version.size, modifiedAt: version.modifiedAt)
    }
    private var holdsCleanup = false
    private(set) var cancelledCleanup = false
    private(set) var restored = [String]()
    func holdCleanups() { holdsCleanup = true }
    func finishCleanups() { holdsCleanup = false }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {
        use(profile)
        removedPartials.append(partialName)
        if holdsCleanup {
            do { try await waitUntil(within: .seconds(10)) { !self.holdsCleanup } }
            catch is CancellationError { cancelledCleanup = true; throw CancellationError() }
        }
        guard liveHosts.contains(profile.id) else { throw RemoteFileError.connectionEnded }
        if let name { restored.append(name) }
    }

    func transferVersion(profile: ConnectionProfile, path: String, canonicalRoot: String) async throws -> TransferSourceVersion {
        guard let bytes = remoteFiles[path] else { throw RemoteFileError.notFound }
        return TransferSourceVersion(size: UInt64(bytes.count), modifiedAt: Date(timeIntervalSince1970: 1_790_000_000))
    }
    func readFileRange(profile: ConnectionProfile, path: String, canonicalRoot: String, offset: UInt64, count: Int) async throws -> Data {
        guard let bytes = remoteFiles[path] else { throw RemoteFileError.notFound }
        return bytes.subdata(in: Int(offset)..<Int(offset) + count)
    }
    func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                    expecting version: TransferSourceVersion, consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        guard let bytes = remoteFiles[path] else { throw RemoteFileError.notFound }
        streamed.append(.init(profile: profile, path: path, root: canonicalRoot))
        for start in stride(from: Int(offset), to: bytes.count, by: 16_384) {
            try await consume(bytes.subdata(in: start..<min(bytes.count, start + 16_384)))
        }
    }

    func closeSessionPreservingUnlockedIdentities() async {
        closing = true
        while holdsClose { try? await Task.sleep(for: .milliseconds(5)) }
        liveHosts.removeAll()
        closing = false
        sessionCloses += 1
    }
    func disconnect() async { liveHosts.removeAll(); disconnects += 1 }
}

/// One serial session across the queue. Its identity lets the next file start without an intervening disconnect.
private final class StartedFixture: RemoteFileUploading, RemoteFileStreaming, FakeFileService {
    static let version = TransferSourceVersion(size: 8, modifiedAt: Date(timeIntervalSince1970: 1_790_000_000))
    let sending: @MainActor @Sendable (String) -> Void
    /// As the queue first asks for the file, before anything of it is known.
    let called: @MainActor @Sendable (String) -> Void
    init(sending: @escaping @MainActor @Sendable (String) -> Void,
         called: @escaping @MainActor @Sendable (String) -> Void = { _ in }) {
        self.sending = sending
        self.called = called
    }
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        await called(request.name)
        await started(Self.version, 0)
        await sending(request.name)
        return RemoteEntry(name: request.name, path: request.directory + "/" + request.name, kind: .file, size: Self.version.size)
    }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {}
    func transferVersion(profile: ConnectionProfile, path: String, canonicalRoot: String) async throws -> TransferSourceVersion { Self.version }
    func readFileRange(profile: ConnectionProfile, path: String, canonicalRoot: String, offset: UInt64, count: Int) async throws -> Data { Data(count: count) }
    func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                    expecting version: TransferSourceVersion, consume: @escaping @Sendable (Data) async throws -> Void) async throws {}
}

/// A transport that can write and can't read a file from another server.
private struct UploadOnlyFixture: RemoteFileUploading {
    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        throw RemoteFileError.unsupportedFile
    }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {}
}

// The fixture deliberately finishes an already-issued OPEN
// after the queue marks the row cancelled. No bytes can subsequently be sent.
extension TransferManagerTests {
    func testCancelledUploadWhoseOpenRepliesLateStillOwnsItsPartialUntilCleanup() async throws {
        for action in ["cancel", "remove", "disconnect"] {
            let service = LateUploadOpen()
            let manager = try TransferManager(directory: temporaryURL())
            let id = try await manager.enqueueUpload(consuming: file("late.bin"), named: "late.bin", to: profile,
                                                     directory: "/srv", service: service)
            do { try await waitUntil { await service.opening } }
            catch {
                let draining = manager.interruptNow(reason: "Fixture failed")
                await service.confirmOpen()
                await draining.value
                throw error
            }
            manager.cancel(id)
            if action == "remove" { manager.remove(id, service: service) }
            let disconnect = action == "disconnect" ? manager.interruptNow(reason: "Disconnect") : nil
            XCTAssertEqual(manager.items.first?.state, .cancelled)
            await service.confirmOpen()
            await disconnect?.value
            try await waitUntil { manager.activeID == nil }
            let removed = await service.removed
            XCTAssertEqual(removed, action == "disconnect" ? [] : [UploadRequest.partialName(for: id)], action)
            XCTAssertEqual(manager.items.map(\.state), action == "remove" ? [] : [.cancelled])
            XCTAssertNil(manager.items.first?.partialVersion)
            XCTAssertEqual(manager.arrivals(on: profile.id, in: "/srv"), 0)
        }
    }
}

private actor LateUploadOpen: RemoteFileUploading {
    private var reply: CheckedContinuation<Void, Never>?
    private var confirmed = false
    var opening: Bool { reply != nil }
    private(set) var removed: [String] = []

    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let version = try await source.describe()
        if !confirmed { await withCheckedContinuation { reply = $0 } }
        await started(version, 0)
        try Task.checkCancellation()
        XCTFail("A cancelled transfer cannot write after OPEN")
        throw RemoteFileError.unsupportedFile
    }

    func confirmOpen() {
        confirmed = true
        let pending = reply
        reply = nil
        pending?.resume()
    }

    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {
        removed.append(partialName)
        XCTAssertNil(name)
    }
}

/// Holds individual transfers after a confirmed byte, without holding the other files' actor.
/// The ordinary serial fixtures above do not opt in to overlap.
actor OverlappingUploadFixture: OverlappedRemoteFileUploading, FakeFileService, RemoteFileSessionClosing {
    nonisolated var supportsMultipleTransferHosts: Bool { true }
    struct Call: Sendable {
        let request: UploadRequest
        let writer: SnapshotTransferBatch
        let reader: SnapshotTransferBatch?
        let sameConnection: Bool
    }
    private(set) var calls = [Call]()
    private(set) var waiting = Set<String>()
    private(set) var ended = [SnapshotTransferBatch]()
    private(set) var removed = [String]()
    private(set) var closes = 0, disconnects = 0, peak = 0
    private var live = 0
    private var released = Set<String>()
    private var unblocked = false
    private var holdsRemovals = false
    func holdRemovals(_ value: Bool) { holdsRemovals = value }
    private(set) var published = [String]()
    private var heldPublication: String?
    private var publicationReply: CheckedContinuation<Void, Never>?
    func holdReplyAfterPublishing(_ name: String) { heldPublication = name }
    func returnPublication() {
        heldPublication = nil
        let reply = publicationReply
        publicationReply = nil
        reply?.resume()
    }
    private var failures: [String: Error]
    private let sizes: [String: UInt64]
    private let confirmedBytes: UInt64
    private var previous = [String: DownloadProgressHandler]()

    init(sizes: [String: UInt64] = [:], failures: [String: Error] = [:], confirmedBytes: UInt64 = 1) {
        self.sizes = sizes
        self.failures = failures
        self.confirmedBytes = confirmedBytes
    }
    func release(_ ids: [UUID]) { released.formUnion(ids.map { UploadRequest.partialName(for: $0) }) }
    func releaseAll() { unblocked = true }
    func lateProgress(_ id: UUID) async {
        await previous[UploadRequest.partialName(for: id)]?(.init(receivedBytes: 99, totalBytes: 100))
    }

    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        XCTFail("A batch-capable transport was given no batch")
        throw RemoteFileError.unsupportedFile
    }

    func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource, batch: SnapshotTransferBatch?,
                    started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        let writer = try XCTUnwrap(batch)
        let remote = source as? RemoteFileTransferSource
        calls.append(.init(request: request, writer: writer, reader: remote?.batch, sameConnection: remote?.sameConnection ?? false))
        live += 1
        peak = max(peak, live)
        defer { live -= 1 }
        let version = try await source.describe()
        if let allowance = request.overlapLimit, version.size > allowance { throw TransferNeedsOwnSlot(size: version.size) }
        let confirmed = min(version.size, confirmedBytes)
        await started(version, request.resumeVersion == nil ? 0 : confirmed)
        await progress(.init(receivedBytes: confirmed, totalBytes: version.size))
        let partial = request.partialName
        if previous[partial] == nil { previous[partial] = progress }
        waiting.insert(partial)
        defer { waiting.remove(partial) }
        while !unblocked && !released.contains(partial) { try await Task.sleep(for: .milliseconds(5)) }
        try Task.checkCancellation()
        if let error = failures.removeValue(forKey: request.name) { throw error }
        await progress(.init(receivedBytes: version.size, totalBytes: version.size, isComplete: true))
        published.append(request.name)
        // Publication has committed. Cancelling this task cannot undo the result.
        if heldPublication == request.name { await withCheckedContinuation { publicationReply = $0 } }
        return .init(name: request.name, path: RemotePath.appending(request.name, to: request.directory),
                     kind: .file, size: version.size, modifiedAt: version.modifiedAt)
    }

    func transferVersion(profile: ConnectionProfile, path: String, canonicalRoot: String) async throws -> TransferSourceVersion {
        .init(size: sizes[path] ?? 8, modifiedAt: Date(timeIntervalSince1970: 1_790_000_000))
    }
    func readFileRange(profile: ConnectionProfile, path: String, canonicalRoot: String, offset: UInt64, count: Int) async throws -> Data {
        throw RemoteFileError.unsupportedFile
    }
    func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                    expecting version: TransferSourceVersion, consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        throw RemoteFileError.unsupportedFile
    }
    func streamFile(profile: ConnectionProfile, path: String, canonicalRoot: String, from offset: UInt64,
                    expecting version: TransferSourceVersion, batch: SnapshotTransferBatch?,
                    consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        throw RemoteFileError.unsupportedFile
    }
    func endSnapshotBatch(_ batch: SnapshotTransferBatch) async {
        XCTAssertEqual(live, 0)
        XCTAssertFalse(ended.contains { $0 === batch })
        ended.append(batch)
    }
    func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {
        XCTAssertEqual(live, 0, "Cleanup overlapped an outstanding worker")
        removed.append(partialName)
        while holdsRemovals { try await Task.sleep(for: .milliseconds(5)) }
    }
    func closeSessionPreservingUnlockedIdentities() async { closes += 1 }
    func disconnect() async { disconnects += 1 }
}

extension TransferManagerTests {
    private func heldUploads(_ sizes: [Int], manager: TransferManager, service: OverlappingUploadFixture) async throws -> [UUID] {
        var ids = [UUID]()
        for (number, bytes) in sizes.enumerated() {
            let name = "file-\(number)"
            let id = try await manager.enqueueUpload(consuming: file(name, Data(count: bytes)), named: name, to: profile,
                                                     directory: "/srv", service: service)
            ids.append(id)
        }
        return ids
    }

    func testSmallUploadsBoundEmptyFilesAndBytesAndReuseOneChannelBetweenGroups() async throws {
        let manager = try TransferManager(directory: temporaryURL())
        let service = OverlappingUploadFixture()
        let files = TransferManager.filesAtOnce, size = 64 * 1_024
        let fits = Int(TransferManager.bytesAtOnce) / size
        let ids = try await heldUploads(Array(repeating: 0, count: files) + Array(repeating: size, count: fits + 1),
                                        manager: manager, service: service)
        try await waitUntil { await service.waiting.count == files }
        XCTAssertEqual(manager.activeIDs, Set(ids.prefix(files)))
        await service.release([ids[0]])
        try await waitUntil { manager.items[0].state == .completed }
        XCTAssertEqual(manager.activeID, ids[0])
        XCTAssertEqual(manager.items[files].state, .queued, "The next group must wait even after the first file finished")
        await service.release(Array(ids.prefix(files)))
        try await waitUntil { manager.activeID == ids[files] }
        XCTAssertEqual(manager.activeIDs, Set(ids[files..<(files + fits)]))
        XCTAssertEqual(manager.items.last?.state, .queued)
        await service.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let calls = await service.calls, ended = await service.ended, closes = await service.closes, peak = await service.peak
        XCTAssertEqual(peak, files)
        XCTAssertEqual(calls.count, ids.count)
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(closes, 1)
        let writer = try XCTUnwrap(ended.first)
        XCTAssertTrue(calls.allSatisfy { $0.writer === writer && $0.writer.overlappingTransfers && $0.reader == nil })
        XCTAssertEqual(calls.compactMap(\.request.overlapLimit).reduce(0, +), UInt64((fits + 1) * size))
        XCTAssertTrue(manager.items.allSatisfy { $0.state == .completed })
        XCTAssertEqual(manager.arrivals(on: profile.id, in: "/srv"), ids.count)
    }

    func testPausingCancellingRemovingAndResumingIndividualUploadsWhilePeersFinish() async throws {
        let directory = temporaryURL(), service = OverlappingUploadFixture()
        let manager = try TransferManager(directory: directory)
        let ids = try await heldUploads([8, 8, 8, 8], manager: manager, service: service)
        try await waitUntil { await service.waiting.count == 4 }
        let version = try XCTUnwrap(manager.items[0].partialVersion)
        manager.pause(ids[0])
        manager.cancel(ids[1])
        manager.remove(ids[2], service: service)
        try await waitUntil { await service.waiting.count == 1 }
        try manager.retry(ids[0], profiles: [profile], service: service)
        XCTAssertEqual(manager.items.map(\.state), [.paused, .cancelled, .cancelled, .transferring])
        let early = await service.removed
        XCTAssertTrue(early.isEmpty)
        XCTAssertTrue(manager.items[0].keepsPartialBytes)
        manager.removeFinished()
        manager.setForeground(false)
        await service.release([ids[3]])
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.paused, .completed])
        let kept = try TransferManager(directory: directory)
        XCTAssertEqual(kept.items, manager.items)
        try manager.retry(ids[0], profiles: [profile], service: service)
        XCTAssertNil(manager.activeID)
        manager.setForeground(true)
        try await waitUntil { await service.waiting.count == 1 }
        await service.lateProgress(ids[0])
        XCTAssertEqual(manager.items[0].sentBytes, 1, "A callback from the paused attempt cannot update Retry")
        let retry = await service.calls.last, cleanup = await service.removed
        XCTAssertEqual(retry?.request.resumeVersion, version)
        XCTAssertEqual(retry?.writer.overlappingTransfers, false)
        XCTAssertNil(retry?.request.overlapLimit)
        XCTAssertEqual(cleanup.sorted(), ids[1...2].map { UploadRequest.partialName(for: $0) }.sorted())
        await service.releaseAll()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.state), [.completed, .completed])
        XCTAssertEqual(manager.arrivals(on: profile.id, in: "/srv"), 2)
    }
}

extension TransferManagerTests {
    func testSmallUploadsStopAtEachNameConflictSizeRouteAndTransportBarrier() async throws {
        let manager = try TransferManager(directory: temporaryURL())
        manager.setForeground(false)
        let service = OverlappingUploadFixture(), secondService = OverlappingUploadFixture()
        var first = profile
        first.username = "caf\u{E9}"
        var edited = first
        edited.username = "cafe\u{301}"
        XCTAssertEqual(first, edited)
        XCTAssertNotEqual(OfflinePin.routeKey(first), OfflinePin.routeKey(edited))
        var stronger = edited
        stronger.requiresPostQuantumKeyExchange.toggle()
        var ids = [UUID]()
        func add(_ name: String, conflict: UploadConflictPolicy = .fail, count: Int = 1,
                 to target: ConnectionProfile? = nil, otherService: Bool = false) async throws {
            let id = try await manager.enqueueUpload(consuming: file(name, Data(count: count)), named: name, to: target ?? first,
                                                     directory: "/srv", conflict: conflict, service: otherService ? secondService : service)
            ids.append(id)
        }
        try await add("caf\u{E9}.txt")
        try await add("CAFE\u{301}.txt")
        try await add("keep", conflict: .keepBoth)
        try await add("replace", conflict: .replace)
        try await add("large", count: 65_537)
        try await add("before")
        try await add("after", to: edited)
        try await add("policy", to: stronger)
        try await add("window", to: stronger, otherService: true)
        manager.setForeground(true)
        for id in ids {
            try await waitUntil { manager.activeID == id }
            XCTAssertEqual(manager.activeIDs, [id])
            await service.release([id])
            await secondService.release([id])
        }
        try await waitUntil { manager.activeID == nil }
        let calls = await service.calls
        XCTAssertEqual(calls.map { $0.writer.overlappingTransfers }, [true, true, false, false, false, true, true, true])
        XCTAssertEqual(calls.map { Array($0.request.name.utf8) }, manager.items.dropLast().map { Array($0.filename.utf8) })
        XCTAssertTrue(manager.items.allSatisfy { $0.state == .completed })
    }

    func testCopyHandleRecoveryCannotReplayConfirmedBytesOrAnUncertainEmptyPublication() async throws {
        let manager = try TransferManager(directory: temporaryURL())
        let version = TransferSourceVersion(size: 8, modifiedAt: Date(timeIntervalSince1970: 1_790_000_000))
        let service = OverlappingUploadFixture(sizes: ["/data/empty": 0], failures: [
            // Even a misreported OPEN refusal cannot override the byte already confirmed.
            "written": CopyOpenRefused(version: version, failure: RemoteFileError.connectionEnded),
            "empty": RemoteFileError.timedOut
        ])
        for name in ["written", "empty"] {
            try manager.enqueueCopy(of: .init(name: name, path: "/data/" + name, kind: .file, size: name == "empty" ? 0 : 8),
                                    from: profile, to: profile, directory: "/srv", service: service)
        }
        try await waitUntil { await service.waiting.count == 2 }
        XCTAssertEqual(manager.items.map(\.sentBytes), [1, 0])
        XCTAssertEqual(manager.items[0].partialVersion, version)
        await service.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let calls = await service.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls.allSatisfy { $0.writer.overlappingTransfers && $0.sameConnection })
        XCTAssertEqual(manager.items.map(\.state), [.failed, .failed])
        XCTAssertEqual(manager.items.map(\.message), [RemoteFileError.connectionEnded.localizedDescription,
                                                     RemoteFileError.timedOut.localizedDescription])
        XCTAssertEqual(manager.items.map(\.sentBytes), [1, 0])
        XCTAssertEqual(manager.arrivals(on: profile.id, in: "/srv"), 0)
    }

    func testGrowingSmallCopyRunsAloneAndOnlyBeforeItOpenedAPartial() async throws {
        let manager = try TransferManager(directory: temporaryURL())
        let service = OverlappingUploadFixture(sizes: ["/data/grown": 123_456])
        let grown = try manager.enqueueCopy(of: .init(name: "grown", path: "/data/grown", kind: .file, size: 0),
                                            from: other, to: profile, directory: "/srv", service: service)
        let peer = try manager.enqueueCopy(of: .init(name: "peer", path: "/data/peer", kind: .file, size: 8),
                                           from: other, to: profile, directory: "/srv", service: service)
        XCTAssertEqual(manager.activeIDs, [grown, peer])
        try await waitUntil { manager.items.first?.state == .queued && manager.items.last?.sentBytes == 1 }
        XCTAssertNil(manager.items[0].partialVersion)
        XCTAssertEqual(manager.items[0].expectedBytes, 123_456, "Re-admission must use the size seen before OPEN")
        await service.release([peer])
        try await waitUntil { manager.activeIDs == [grown] && manager.items[0].sentBytes == 1 }
        XCTAssertEqual(manager.items[0].expectedBytes, 123_456)
        let calls = await service.calls
        XCTAssertEqual(calls.count, 3)
        let first = try XCTUnwrap(calls.first)
        XCTAssertNotNil(first.reader)
        XCTAssertTrue(calls.prefix(2).allSatisfy { $0.reader === first.reader && $0.writer === first.writer && !$0.sameConnection })
        XCTAssertFalse(first.writer === first.reader)
        XCTAssertEqual(calls.last?.request.name, "grown")
        XCTAssertNil(calls.last?.request.overlapLimit)
        XCTAssertEqual(calls.last?.request.limit, TransferManager.maximumCopyBytes)
        XCTAssertEqual(calls.last?.writer.overlappingTransfers, false)
        await service.releaseAll()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.map(\.sentBytes), [123_456, 8])
        let ended = await service.ended
        XCTAssertEqual(ended.count, 4, "Both ends of each batch were retired once")
    }

    func testPublicationIsDurableWhileACancelledPeersRemovalIsStillPending() async throws {
        struct Locked: Error {}
        for copy in [false, true] {
            for locked in [false, true] {
                let directory = temporaryURL(), service = OverlappingUploadFixture()
                let manager = try TransferManager(directory: directory)
                manager.progressSaveInterval = .seconds(3_600)
                await service.holdRemovals(true)
                let ids: [UUID]
                if copy {
                    ids = try ["a", "b"].map { name in
                        try manager.enqueueCopy(of: .init(name: name, path: "/data/" + name, kind: .file, size: 8),
                                                from: other, to: profile, directory: "/srv", service: service)
                    }
                } else {
                    ids = try await heldUploads([8, 8], manager: manager, service: service)
                }
                try await waitUntil { await service.waiting.count == 2 }
                manager.cancel(ids[0])
                try await waitUntil { manager.items[0].partialVersion == nil }
                let staged = Self.stagedFile(manager.items[1], in: directory)
                let write = manager.writeList, existedAtSave = LockedList<Bool>()
                manager.writeList = { bytes, url in
                    existedAtSave.add(FileManager.default.fileExists(atPath: staged.path))
                    if locked { throw Locked() }
                    try write(bytes, url)
                }
                await service.release([ids[1]])
                try await waitUntil { await service.removed.count == 1 }
                XCTAssertEqual(manager.activeIDs, Set(ids))
                XCTAssertEqual(existedAtSave.values, [!copy], "The staged upload lives through its terminal save")
                XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
                let killed = temporaryURL()
                try FileManager.default.copyItem(at: directory, to: killed)
                await service.holdRemovals(false)
                try await waitUntil { manager.activeID == nil }
                let primary = try XCTUnwrap(Self.readList(killed.appendingPathComponent(TransferManager.listName)))
                XCTAssertEqual(primary.items[1].state, locked ? .transferring : .completed)
                let fallback = try Self.readList(killed.appendingPathComponent(TransferManager.unsavedListName))
                XCTAssertEqual(fallback != nil, locked)
                if locked {
                    XCTAssertGreaterThan(try XCTUnwrap(fallback).revision, primary.revision)
                    XCTAssertEqual(fallback?.items[1].state, .completed)
                }
                let reopened = try TransferManager(directory: killed)
                XCTAssertEqual(reopened.items.map(\.state), [.cancelled, .completed])
                XCTAssertNil(reopened.items[1].partialVersion)
                XCTAssertEqual(reopened.items[1].sentBytes, 8)
            }
        }
    }

    func testOneFailureDoesNotCancelOrReplayOtherWritesAndOnlyIrrecoverableBytesAreRemoved() async throws {
        let directory = temporaryURL()
        let service = OverlappingUploadFixture(failures: [
            "file-0": RemoteFileError.timedOut, "file-1": RemoteUploadError.destinationExists("file-1"),
            "file-2": RemoteFileError.permissionDenied, "file-3": RemoteUploadError.sourceChanged,
            "file-4": CancellationError() // A request lost with a peer's connection, without a user stop.
        ])
        let manager = try TransferManager(directory: directory)
        let ids = try await heldUploads([8, 8, 8, 8, 8, 8], manager: manager, service: service)
        try await waitUntil { await service.waiting.count == 6 }
        let saved = try XCTUnwrap(Self.readList(directory.appendingPathComponent(TransferManager.listName)))
        XCTAssertTrue(saved.items.allSatisfy { $0.partialVersion?.size == 8 && $0.state == .transferring })
        await service.release(Array(ids.prefix(5)))
        try await waitUntil { manager.problemTransferIDs == Set(ids.prefix(5)) }
        XCTAssertEqual(manager.items[4].state, .failed)
        XCTAssertEqual(manager.items[4].message, RemoteFileError.connectionEnded.localizedDescription)
        XCTAssertEqual(manager.items.last?.state, .transferring)
        let whileBusy = await service.removed
        XCTAssertTrue(whileBusy.isEmpty)
        await service.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let calls = await service.calls, removed = await service.removed
        XCTAssertEqual(calls.count, 6)
        XCTAssertEqual(removed.sorted(), ids[2...3].map { UploadRequest.partialName(for: $0) }.sorted())
        XCTAssertEqual(manager.items.map(\.keepsPartialBytes), [true, true, false, false, true, false])
        XCTAssertEqual(manager.items.map(\.nameTaken), [false, true, false, false, false, false])
        XCTAssertEqual(manager.items.last?.state, .completed)
        XCTAssertEqual(manager.arrivals(on: profile.id, in: "/srv"), 1)
        try manager.retry(ids[1], profiles: [profile], conflict: .keepBoth, service: service)
        try await waitUntil { manager.activeID == nil }
        let last = await service.calls.last
        XCTAssertEqual(last?.request.resumeVersion, saved.items[1].partialVersion)
        XCTAssertEqual(last?.request.conflict, .keepBoth)
        XCTAssertEqual(last?.writer.overlappingTransfers, false)
    }

    func testLatePublicationKeepsTheGroupUntilItsReplyAcrossPauseCancelAndScopedInterrupt() async throws {
        enum Stop: CaseIterable { case pause, cancel, interrupt }
        for stop in Stop.allCases {
            let directory = temporaryURL(), manager = try TransferManager(directory: directory)
            let service = OverlappingUploadFixture(failures: ["fails": RemoteFileError.timedOut])
            await service.holdReplyAfterPublishing("late")
            addTeardownBlock { await service.returnPublication(); await service.releaseAll() }
            manager.setForeground(false)
            var ids = [UUID](), completed = [String]()
            for name in ["late", "fails", "peer", "next"] {
                let id = try await manager.enqueueUpload(consuming: file(name), named: name, to: profile,
                    directory: "/srv", conflict: name == "next" ? .keepBoth : .fail, service: service,
                    onCompletion: { completed.append($0.filename) })
                ids.append(id)
            }
            manager.setForeground(true)
            try await waitUntil { await service.waiting.count == 3 }
            await service.release([ids[0]])
            try await waitUntil { await service.published == ["late"] }
            let late = manager.items[0]
            XCTAssertEqual(late.sentBytes, 8)
            XCTAssertNotNil(late.partialVersion)
            let stopping: Task<Void, Never>?
            switch stop {
            case .pause:
                manager.pause(late.id)
                stopping = nil
            case .cancel:
                manager.cancel(late.id)
                stopping = nil
            case .interrupt:
                stopping = Task { await manager.interrupt(reason: "Edited") { $0.id == late.id } }
                try await waitUntil { manager.items[0].state == .interrupted }
            }
            await service.release([ids[1], ids[2]])
            try await waitUntil { manager.items[1].state == .failed && manager.items[2].state == .completed }
            XCTAssertEqual(manager.activeIDs, Set(ids.prefix(3)))
            XCTAssertEqual(manager.items[3].state, .queued)
            XCTAssertEqual(completed, ["peer"])
            XCTAssertEqual(manager.arrivals(on: profile.id, in: "/srv"), 1)
            let ended = await service.ended, removedBeforeReply = await service.removed
            XCTAssertTrue(ended.isEmpty)
            XCTAssertTrue(removedBeforeReply.isEmpty)

            await service.returnPublication()
            await stopping?.value
            try await waitUntil { manager.activeIDs == [ids[3]] && manager.items[3].sentBytes == 1 }
            let expected: ManagedTransferState = switch stop {
            case .pause: .completed
            case .cancel: .cancelled
            case .interrupt: .interrupted
            }
            XCTAssertEqual(manager.items.map(\.state), [expected, .failed, .completed, .transferring])
            XCTAssertEqual(completed, stop == .pause ? ["peer", "late"] : ["peer"])
            XCTAssertEqual(manager.arrivals(on: profile.id, in: "/srv"), completed.count)
            XCTAssertNil(manager.items[2].partialVersion)
            XCTAssertEqual(manager.items[0].partialVersion, stop == .interrupt ? late.partialVersion : nil)
            XCTAssertEqual(manager.items[0].sentBytes, stop == .cancel ? 0 : 8)
            XCTAssertEqual(FileManager.default.fileExists(atPath: Self.stagedFile(late, in: directory).path), stop != .pause)
            let removed = await service.removed
            XCTAssertEqual(removed, stop == .cancel ? [UploadRequest.partialName(for: late.id)] : [])
            await service.releaseAll()
            try await waitUntil { manager.activeID == nil }
            let mutations = await service.published, calls = await service.calls
            XCTAssertEqual(mutations, ["late", "peer", "next"])
            XCTAssertEqual(calls.count, 4)
            XCTAssertEqual(completed, stop == .pause ? ["peer", "late", "next"] : ["peer", "next"])
            XCTAssertEqual(manager.arrivals(on: profile.id, in: "/srv"), completed.count)
            XCTAssertEqual(try TransferManager(directory: directory).items, manager.items)
        }
    }

    func testColdRetryOfOneMixedGroupMemberChecksBothRoutesAndLeavesEveryPeerAlone() async throws {
        var source = other, target = profile
        target.username = "caf\u{E9}"
        source.jumpHost = JumpHost(host: "bastion.invalid", username: "r\u{E9}seau", identityID: UUID())
        let service = OverlappingUploadFixture(failures: [
            "timeout": RemoteFileError.timedOut, "taken": RemoteUploadError.destinationExists("taken"),
            "denied": RemoteFileError.permissionDenied
        ])
        let directory = temporaryURL(), manager = try TransferManager(directory: directory)
        let ids = try ["timeout", "taken", "denied", "arrived"].map { name in
            try manager.enqueueCopy(of: .init(name: name, path: "/data/" + name, kind: .file, size: 8),
                                    from: source, to: target, directory: "/srv", service: service)
        }
        try await waitUntil { await service.waiting.count == ids.count }
        await service.releaseAll()
        try await waitUntil { manager.activeID == nil }
        let restored = try TransferManager(directory: directory)
        let rows = restored.items
        XCTAssertEqual(rows, manager.items)
        XCTAssertEqual(rows.map(\.state), [.failed, .failed, .failed, .completed])
        XCTAssertEqual(rows.map(\.sentBytes), [1, 1, 0, 8])
        XCTAssertEqual(rows.map(\.partialVersion), [StartedFixture.version, StartedFixture.version, nil, nil])
        XCTAssertEqual(rows.map(\.nameTaken), [false, true, false, false])
        let fresh = OverlappingUploadFixture()
        var otherAccount = target, otherHop = source
        otherAccount.username = "cafe\u{301}"
        otherHop.jumpHost?.username = "re\u{301}seau"
        for routes in [[source, otherAccount], [otherHop, target]] {
            XCTAssertEqual(routes, [source, target], "The spellings are equal as Swift strings")
            XCTAssertThrowsError(try restored.retry(ids[1], profiles: routes, conflict: .keepBoth, service: fresh)) {
                guard case TransferManagerError.unavailable = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
            XCTAssertNil(restored.activeID)
            XCTAssertEqual(restored.items, rows)
        }
        let refused = await fresh.calls
        XCTAssertTrue(refused.isEmpty)
        try restored.retry(ids[1], profiles: [source, target], conflict: .keepBoth, service: fresh)
        try await waitUntil { await fresh.waiting.count == 1 }
        XCTAssertEqual(restored.activeIDs, [ids[1]])
        let calls = await fresh.calls
        XCTAssertEqual(calls.count, 1)
        let retry = try XCTUnwrap(calls.first)
        XCTAssertEqual(retry.request.partialName, UploadRequest.partialName(for: ids[1]))
        XCTAssertEqual(retry.request.resumeVersion, rows[1].partialVersion)
        XCTAssertEqual(retry.request.conflict, .keepBoth)
        XCTAssertNil(retry.request.overlapLimit)
        XCTAssertFalse(retry.writer.overlappingTransfers)
        XCTAssertEqual(retry.reader?.overlappingTransfers, false)
        await fresh.releaseAll()
        try await waitUntil { restored.activeID == nil }
        let allCalls = await fresh.calls
        XCTAssertEqual(allCalls.map(\.request.name), ["taken"])
        XCTAssertEqual(restored.items.filter { $0.id != ids[1] }, rows.filter { $0.id != ids[1] })
        XCTAssertEqual(restored.items[1].state, .completed)
        XCTAssertNil(restored.items[1].partialVersion)
        XCTAssertFalse(restored.items[1].nameTaken)
        XCTAssertEqual(restored.arrivals(on: target.id, in: "/srv"), 1)
    }

    func testScopedInterruptionOfOneReaderThenItsWholeRouteLeavesNextDestinationAlone() async throws {
        let service = OverlappingUploadFixture()
        let manager = try TransferManager(directory: temporaryURL())
        let ids = try ["one", "two", "three"].map { name in
            try manager.enqueueCopy(of: .init(name: name, path: "/data/" + name, kind: .file, size: 8), from: other,
                                    to: profile, directory: "/srv", service: service)
        }
        let next = try await manager.enqueueUpload(consuming: file("next"), named: "next", to: profile, directory: "/srv", service: service)
        try await waitUntil { await service.waiting.count == 3 }
        await manager.interrupt(reason: "One affected") { $0.id == ids[1] }
        let before = await service.closes
        XCTAssertEqual(before, 0)
        XCTAssertEqual(manager.items.map(\.state), [.transferring, .interrupted, .transferring, .queued])
        manager.cancel(ids[0])
        await manager.interrupt(reason: "Source key forgotten") { $0.sourceProfile?.id == self.other.id }
        try await waitUntil { manager.activeIDs == [next] && manager.items.last?.sentBytes == 1 }
        let closed = await service.closes, removed = await service.removed
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(removed, [], "The earlier Cancel cannot reconnect after its source was invalidated")
        XCTAssertEqual(manager.items.map(\.state), [.cancelled, .interrupted, .interrupted, .transferring])
        XCTAssertEqual(manager.items[1].message, "One affected")
        XCTAssertEqual(manager.items[2].message, "Source key forgotten")
        XCTAssertTrue(manager.items[2].keepsPartialBytes)
        await service.releaseAll()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.last?.state, .completed)
    }

    func testInterruptSnapshotsEveryRunningAndQueuedUploadAndWaitsForAllWorkers() async throws {
        let service = OverlappingUploadFixture(), directory = temporaryURL()
        let manager = try TransferManager(directory: directory)
        let ids = try await heldUploads(Array(repeating: 8, count: TransferManager.filesAtOnce + 1), manager: manager, service: service)
        try await waitUntil { await service.waiting.count == TransferManager.filesAtOnce }
        let drain = manager.interruptNow(reason: "Background time expired")
        let saved = try XCTUnwrap(Self.readList(directory.appendingPathComponent(TransferManager.listName)))
        XCTAssertEqual(saved.items.map(\.state), Array(repeating: .interrupted, count: ids.count))
        XCTAssertTrue(saved.items.dropLast().allSatisfy { $0.keepsPartialBytes })
        XCTAssertNil(saved.items.last?.partialVersion)
        let later = try await manager.enqueueUpload(consuming: file("later"), named: "later", to: profile,
                                                    directory: "/srv", service: service)
        await drain.value
        try await waitUntil { manager.activeIDs == [later] && manager.items.last?.sentBytes == 1 }
        let calls = await service.calls, disconnects = await service.disconnects
        XCTAssertEqual(calls.count, ids.count, "The old queued file never ran")
        XCTAssertEqual(disconnects, 1)
        XCTAssertEqual(manager.items.dropLast().map(\.state), saved.items.map(\.state))
        await service.releaseAll()
        try await waitUntil { manager.activeID == nil }
        XCTAssertEqual(manager.items.last?.state, .completed)
    }

    func testRemoveAllDoesNotStartWaitingTransfersWhilePeersStop() async throws {
        let manager = try TransferManager(directory: temporaryURL())
        let service = OverlappingUploadFixture()
        let ids = try await heldUploads(Array(repeating: 2, count: TransferManager.filesAtOnce + 2), manager: manager, service: service)
        try await waitUntil { await service.waiting.count == TransferManager.filesAtOnce }
        manager.removeAll(service: service)
        try await waitUntil { manager.activeID == nil }
        let calls = await service.calls, removed = await service.removed
        XCTAssertTrue(manager.items.isEmpty)
        XCTAssertEqual(calls.count, TransferManager.filesAtOnce)
        XCTAssertEqual(removed.sorted(), ids.dropLast(2).map { UploadRequest.partialName(for: $0) }.sorted())
    }
}

final class TransferTelemetryTests: XCTestCase {
    private let start = ContinuousClock.now
    private let locale = Locale(identifier: "en_GB")

    func testRequiresElapsedTimeAndSeveralAdvancesBeforeEstimating() {
        var tracker = TransferTelemetry(.init(receivedBytes: 40_000, totalBytes: 50_000), at: start)
        for step in 1...4 {
            let now = start + .milliseconds(step * 500)
            tracker.record(.init(receivedBytes: 40_000 + UInt64(step * 500), totalBytes: 50_000), at: now)
            let value = tracker.snapshot(at: now)
            XCTAssertEqual(value.bytesPerSecond, 1_000, "The resumed prefix is not new traffic")
            XCTAssertEqual(value.secondsRemaining, step == 4 ? 8 : nil)
        }
        let now = start + .seconds(2)
        let labels = tracker.snapshot(at: now).labels(locale: locale)
        XCTAssertEqual(labels.prefix(2), ["1.0 KB/s", "8.0 KB left"])
        XCTAssertTrue(labels.last?.hasPrefix("About 8") == true)
        XCTAssertNil(tracker.snapshot(at: now, isActive: false).secondsRemaining)
        XCTAssertNil(tracker.snapshot(at: now, isActive: false).bytesPerSecond)

        var sparse = TransferTelemetry(.init(totalBytes: 10_000), at: start)
        sparse.record(.init(receivedBytes: 1_000, totalBytes: 10_000), at: now)
        XCTAssertNil(sparse.snapshot(at: now).secondsRemaining)
    }

    func testDuplicatesCannotPreventStallOrReviveOldEstimate() {
        var tracker = TransferTelemetry(.init(totalBytes: 10_000), at: start)
        for step in 1...3 {
            tracker.record(.init(receivedBytes: UInt64(step * 1_000), totalBytes: 10_000), at: start + .seconds(step))
        }
        XCTAssertEqual(tracker.snapshot(at: start + .seconds(3)).secondsRemaining, 7)
        tracker.record(tracker.progress, at: start + .seconds(5))
        let stalled = tracker.snapshot(at: start + .seconds(6))
        XCTAssertNil(stalled.bytesPerSecond)
        XCTAssertNil(stalled.secondsRemaining)
        XCTAssertEqual(stalled.remainingBytes, 7_000)
        tracker.record(.init(receivedBytes: 5_000, totalBytes: 10_000), at: start + .seconds(7))
        XCTAssertNil(tracker.snapshot(at: start + .seconds(7)).bytesPerSecond)
        tracker.record(.init(receivedBytes: 6_000, totalBytes: 10_000), at: start + .seconds(8))
        XCTAssertNil(tracker.snapshot(at: start + .seconds(8)).secondsRemaining)
        tracker.record(.init(receivedBytes: 0, totalBytes: 10_000), at: start + .seconds(9))
        XCTAssertNil(tracker.snapshot(at: start + .seconds(9)).bytesPerSecond)
    }

    func testUnknownAndOutgrownTotalsNeverEstimateAndBurstsAreSmoothed() throws {
        var tracker = TransferTelemetry(.init(), at: start)
        tracker.record(.init(receivedBytes: 900_000), at: start + .milliseconds(10))
        XCTAssertNil(tracker.snapshot(at: start + .milliseconds(10)).bytesPerSecond)
        for step in 1...3 {
            tracker.record(.init(receivedBytes: UInt64(step * 1_000_000)), at: start + .seconds(step))
        }
        let unknown = tracker.snapshot(at: start + .seconds(3))
        XCTAssertEqual(unknown.labels(locale: locale), ["1.0 MB/s"])
        XCTAssertNil(unknown.remainingBytes)
        XCTAssertNil(unknown.secondsRemaining)
        tracker.record(.init(receivedBytes: 7_000_000, totalBytes: 6_000_000), at: start + .seconds(4))
        let grown = tracker.snapshot(at: start + .seconds(4))
        XCTAssertNil(grown.secondsRemaining)
        XCTAssertNil(grown.remainingBytes)
        let rate = try XCTUnwrap(grown.bytesPerSecond)
        XCTAssertGreaterThan(rate, 1_000_000)
        XCTAssertLessThan(rate, 4_000_000)
        tracker.record(.init(receivedBytes: 7_000_000, totalBytes: 7_000_000, isComplete: true), at: start + .seconds(5))
        XCTAssertTrue(tracker.snapshot(at: start + .seconds(5)).labels().isEmpty)
    }

    func testLargeRatesUseDecimalUnitsWithoutOverflow() {
        var tracker = TransferTelemetry(.init(totalBytes: .max), at: start)
        tracker.record(.init(receivedBytes: 1_500_000_000, totalBytes: .max), at: start + .seconds(1))
        let value = tracker.snapshot(at: start + .seconds(1))
        XCTAssertEqual(value.remainingBytes, UInt64.max - 1_500_000_000)
        XCTAssertEqual(value.labels(locale: locale).first, "1.5 GB/s")
    }
}
