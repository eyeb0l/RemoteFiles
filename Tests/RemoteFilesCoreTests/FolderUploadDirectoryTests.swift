import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import XCTest
@testable import RemoteFilesCore

@MainActor
final class FolderUploadDirectoryTests: XCTestCase {
    private typealias Call = UploadDirectoryServer.Call

    private func start(_ paths: [String], on server: UploadDirectoryServer, withPayload: Bool = false) throws
        -> (FolderTransferManager, FolderTransfer, FolderLocal) {
        let source = try temporaryFolder(), directory = temporaryURL()
        for path in paths {
            try FileManager.default.createDirectory(at: source.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        if withPayload { try Data([42]).write(to: source.appendingPathComponent("payload")) }
        let key = try NIOSSHPublicKey(openSSHPublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl")
        let profile = ConnectionProfile(name: "Folder", host: "folder.invalid", username: "user",
                                        identityID: UUID(), startingDirectory: "/srv")
        let job = FolderTransfer(profile: profile, name: "Bundle", remotePath: "/srv/Bundle", direction: .upload,
                                 trusted: ServerHostKeys(destination: try HostKeyDetails(publicKey: key)))
        let manager = try FolderTransferManager(directory: directory)
        manager.setForeground(true, sceneID: UUID())
        try manager.start(job, source: source, service: server)
        addTeardownBlock { @MainActor in
            if let active = manager.activeID { manager.cancel(active) }
            await server.unblock()
            try await waitUntil { manager.activeID == nil }
        }
        return (manager, job, FolderLocal(root: directory, job: job))
    }

    private func drained(_ manager: FolderTransferManager) async throws -> FolderTransfer {
        try await waitUntil { manager.activeID == nil }
        let result = try XCTUnwrap(manager.items.first)
        try result.validate()
        return result
    }

    func testSerialServiceBudgetCoversWideLevelsAndThreeRequestRetirement() {
        let deadline = Duration.seconds(15)
        for milliseconds in [40, 100, 200, 400, 500, 1000] {
            let cost = Duration.milliseconds(milliseconds)
            var window = FolderUploadDirectoryWindow(.init(lookup: cost, followUp: cost))
            // One independent request chain cannot establish parallelism.
            for _ in 0..<64 { XCTAssertFalse(window.needsTrial(ready: 1)) }
            XCTAssertLessThanOrEqual(window.creations, 8)
            XCTAssertLessThanOrEqual(window.markers, 16)
            // Serial service of every request from the first siblings. Each
            // directory uses two management calls with two requests each.
            if window.needsTrial(ready: 64) {
                window.finishTrial(elapsed: cost * (4 * window.creations))
            }
            XCTAssertLessThanOrEqual(window.creations, 8)
            XCTAssertLessThanOrEqual(window.markers, 16)
            XCTAssertEqual(window.retirementWidth(), window.markers)
            XCTAssertLessThan(cost * (2 * window.creations), deadline)
            XCTAssertLessThan(cost * (3 * window.markers), deadline)
            XCTAssertFalse(window.needsTrial(ready: 64))
            if milliseconds >= 100 { XCTAssertGreaterThan(cost * (3 * 64), deadline) }
            if milliseconds >= 200 { XCTAssertGreaterThan(cost * (2 * 64), deadline) }
        }

        // Fast parallel lookups and MKDIRs, but a FIFO RMDIR at 300 ms each.
        let lookup = Duration.milliseconds(40), removal = Duration.milliseconds(300)
        var window = FolderUploadDirectoryWindow(.init(lookup: lookup, followUp: lookup))
        window.finishTrial(elapsed: lookup * 4)
        XCTAssertEqual(window.creations, 64)
        XCTAssertEqual(window.retirementWidth(), 16)
        XCTAssertGreaterThan(lookup * 2 + removal * 50, deadline)
        let first = lookup * 2 + removal * window.retirementWidth()
        XCTAssertEqual(first, .milliseconds(4880))
        XCTAssertEqual(window.retirementWidth(after: first), 16)
    }

    func testFullTrialIsRequiredAndItsAwardStillRespectsTheSerialCeiling() {
        for (milliseconds, cap) in [(10, 32), (40, 64), (100, 32), (200, 16)] {
            let cost = Duration.milliseconds(milliseconds)
            var window = FolderUploadDirectoryWindow(.init(lookup: cost, followUp: cost))
            XCTAssertTrue(window.needsTrial(ready: 8))
            var slow = window
            slow.finishTrial(elapsed: cost * 6 + .milliseconds(1))
            XCTAssertEqual(slow.creations, 8)
            XCTAssertEqual(slow.markers, 16)
            var failed = window
            failed.backOff()
            failed.finishTrial(elapsed: cost * 4)
            XCTAssertEqual(failed.creations, 8)
            window.finishTrial(elapsed: cost * 4)
            XCTAssertEqual(window.creations, cap)
            XCTAssertEqual(window.markers, cap)
            XCTAssertEqual(window.retirementWidth(), 16)
            XCTAssertEqual(window.retirementWidth(after: .zero), 16)
            XCTAssertEqual(window.retirementWidth(after: cost * 3), cap)
            XCTAssertEqual(window.retirementWidth(after: cost * 9 / 2 + .milliseconds(1)), 16)
            XCTAssertLessThanOrEqual(cost * (3 * cap), .seconds(10))
            window.backOff()
            XCTAssertEqual(window.creations, 8)
            XCTAssertEqual(window.markers, 16)
            XCTAssertFalse(window.needsTrial(ready: 64))
        }
    }

    func testSerialServerRetiresSixtyFourSiblingsWithoutWidening() async throws {
        let paths = (0..<64).map { "empty-\($0)" }
        let releases = Set((paths + [""]).map(Call.release))
        let server = UploadDirectoryServer(delay: (200, 200), serial: true, holding: releases)
        let (manager, _, _) = try start(paths, on: server)
        try await waitUntil("the ordinary retirement window") { await server.held >= 16 }
        let held = await server.held, markers = await server.markers
        XCTAssertEqual(held, 16)
        XCTAssertEqual(markers.count, 65)
        XCTAssertLessThan(Duration.milliseconds(200) * (3 * held), .seconds(15))
        await server.unblock()
        let result = try await drained(manager)
        XCTAssertEqual(result.state, .completed, result.message ?? "")
        let remaining = await server.markers
        XCTAssertTrue(remaining.isEmpty)
    }

    func testOnlyConsistentRootDelaysWidenCreationAndCancellationKeepsEveryAcknowledgement() async throws {
        for (lookup, followUp, serial, width) in [(2, 2, false, 8), (40, 55, false, 8), (10, 11, false, 32),
                                                  (40, 42, false, 64), (40, 40, true, 8), (200, 200, true, 8)] {
            let paths = (0..<max(64, width + 11)).map { "sibling-\($0)" }
            let server = UploadDirectoryServer(delay: (lookup, followUp), serial: serial, holding: Set(paths.map(Call.established)))
            let (manager, job, locations) = try start(paths, on: server)
            try await waitUntil("the initial eight siblings") { await server.held >= 8 }
            let initial = await server.held
            XCTAssertEqual(initial, 8)
            await server.unblockCurrent()
            try await waitUntil("the expected \(width) marker acknowledgements") { await server.held >= width }
            let held = await server.held
            XCTAssertEqual(held, width)
            manager.cancel(job.id)
            XCTAssertEqual(manager.activeID, job.id)
            XCTAssertThrowsError(try manager.remove(job.id))
            await server.unblock()
            let stopped = try await drained(manager)
            XCTAssertEqual(stopped.state, .cancelled)
            let markers = await server.markers
            XCTAssertEqual(markers.count, 1 + 8 + width, "Only the root, initial siblings and issued cohort")
            let store = try FolderLedger(directory: locations.ledger, create: false)
            defer { try? store.close() }
            XCTAssertEqual(try store.totals().completedDirectories, markers.count)
            for (path, id) in markers {
                let member = try XCTUnwrap(store.member(path: path))
                XCTAssertEqual(member.id, id)
                XCTAssertEqual(member.state, .complete)
            }
        }
    }

    func testAmbiguousSiblingsAreCheckedTogetherBeforeAnyExclusiveRetry() async throws {
        let marked = (0..<9).map { "marked-\($0)" }
        let missing = (0..<9).map { "absent-\($0)" }
        let paths = marked + missing
        let server = UploadDirectoryServer(refusing: Set(marked.map(Call.established) + missing.map(Call.create)))
        let (manager, _, _) = try start(paths + ["marked-0/child", "absent-0/child"], on: server)
        let failed = try await drained(manager)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.failed, paths.count)
        let original = await server.markers
        XCTAssertEqual(Set(original.keys), Set(marked + [""]))

        await server.restart(holding: Set(paths.map(Call.confirm)))
        try manager.start(failed, source: nil, service: server)
        try await waitUntil("the ordinary retry window") { await server.held >= 16 }
        let held = await server.held
        XCTAssertEqual(held, 16)
        await server.unblock(except: .confirm("marked-0"))
        try await waitUntil("all independent probes, including later siblings") {
            await server.calls.count == paths.count + 1
        }
        let before = await server.calls
        XCTAssertEqual(Set(before), Set((paths + [""]).map(Call.confirm)))
        await server.unblock()
        let done = try await drained(manager)
        XCTAssertEqual(done.state, .completed, done.message ?? "")
        let calls = await server.calls, remaining = await server.markers
        let new = missing + ["marked-0/child", "absent-0/child"]
        XCTAssertEqual(calls.filter(\.isCreation).count, new.count)
        XCTAssertTrue(new.allSatisfy { calls.contains(.create($0)) })
        XCTAssertTrue(remaining.isEmpty)
    }

    func testRetryProbeErrorPreservesConfirmedMarkersAndDoesNotCreateMissingPeers() async throws {
        let marked = (0..<17).map { "marked-\($0)" }
        let paths = marked + ["absent", "denied"]
        let server = UploadDirectoryServer(refusing: Set(marked.map(Call.established) + [.create("absent"), .create("denied")]))
        let (manager, _, locations) = try start(paths, on: server)
        let failed = try await drained(manager)
        XCTAssertEqual(failed.failed, paths.count)
        await server.restart(holding: [.confirm("denied")], refusing: [.confirm("denied")])
        try manager.start(failed, source: nil, service: server)
        try await waitUntil("the root and every sibling have been checked") {
            await server.calls.count >= paths.count + 1
        }
        await server.unblock()
        let stopped = try await drained(manager)
        XCTAssertEqual(stopped.state, .failed)
        let calls = await server.calls
        XCTAssertEqual(Set(calls), Set((paths + [""]).map(Call.confirm)))
        let store = try FolderLedger(directory: locations.ledger, create: false)
        defer { try? store.close() }
        for path in marked { XCTAssertEqual(try store.member(path: path)?.state, .complete) }
        for path in ["absent", "denied"] { XCTAssertEqual(try store.member(path: path)?.state, .failed) }
    }

    func testSlowCompletedMarkerDoesNotBlockOtherPagesButStillFencesEveryMutation() async throws {
        let paths = (0..<130).map { "complete-\($0)" }
        let server = UploadDirectoryServer(refusing: [.create("retry")])
        let (manager, _, _) = try start(paths + ["retry"], on: server)
        let failed = try await drained(manager)
        XCTAssertEqual(failed.failed, 1)
        await server.restart(holding: [.confirm("")])
        try manager.start(failed, source: nil, service: server)
        try await waitUntil("later pages can finish while the first marker is pending") {
            await server.calls.count == paths.count + 1
        }
        await server.replaceRoot()
        await server.unblock()
        let result = try await drained(manager)
        XCTAssertEqual(result.state, .failed)
        let calls = await server.calls
        XCTAssertEqual(calls.count, paths.count + 1)
        XCTAssertEqual(Set(calls), Set((paths + [""]).map(Call.confirm)))
    }

    func testRestoredUploadBudgetsSerialConfirmationsBeforeTheFirstWrite() async throws {
        try await checkRestoredMarkers(cost: 600, serial: true, children: 15, width: 4)
    }

    func testRestoredUploadQualifiesOneMarkerWhenTwoWouldTimeOut() async throws {
        try await checkRestoredMarkers(cost: 4000, serial: true, children: 1, width: 1)
    }

    func testLastChangedMarkerStillStopsEveryRestoredMutation() async throws {
        try await checkRestoredMarkers(cost: 600, serial: true, children: 15, width: 4, replaceLast: true)
    }

    func testRestoredParallelConfirmationsRecoverSixteenSlotsAt150ms() async throws {
        try await checkRestoredMarkers(cost: 150, serial: false, children: 17, width: 16)
    }

    func testLoneColdMarkerDoesNotKeepARestoredUploadNarrow() async throws {
        try await checkRestoredRoot(cost: 150, serial: false, setup: 1800, creations: 8, releases: 16)
    }

    func testLoneMarkerStillLimitsARestoredSerialUpload() async throws {
        try await checkRestoredRoot(cost: 600, serial: true, setup: 0, creations: 4, releases: 4)
    }

    /// Stop with only the root's marker complete, either before any child's
    /// MKDIR was recorded or with a whole page of them left ambiguous.
    private func checkRestoredRoot(cost: Int, serial: Bool, setup: Int, creations: Int, releases: Int) async throws {
        let paths = (0..<64).map { "folder-\($0)" }
        for ambiguous in [false, true] {
            let server = UploadDirectoryServer(delay: (cost, cost), serial: serial,
                                               holding: ambiguous ? Set(paths.map(Call.create)) : [.established("")])
            let (manager, job, _) = try start(paths, on: server)
            try await waitUntil("the interruption after the root") { await server.held >= (ambiguous ? 4 : 1) }
            manager.pause(job.id)
            await server.unblock()
            let paused = try await drained(manager)
            XCTAssertEqual(paused.state, .paused)
            let original = await server.markers
            XCTAssertEqual(Array(original.keys), [""])

            let held = Set((paths + [""]).flatMap { [Call.confirm($0), .create($0), .release($0)] })
            await server.restart(holding: held, timeConfirmations: true, setup: setup)
            try manager.start(paused, source: nil, service: server)
            try await waitUntil("\(creations) creations on the warm connection") {
                if manager.activeID == nil { return true }
                return await server.answer(until: creations, \.isCreation)
            }
            try await waitUntil("\(releases) retirements") {
                if manager.activeID == nil { return true }
                return await server.answer(until: releases, \.isRelease)
            }
            let retiring = await server.held, peak = await server.peakCreations
            XCTAssertEqual(retiring, releases)
            XCTAssertEqual(peak, creations)
            await server.unblock()
            let result = try await drained(manager)
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            let calls = await server.calls, markers = await server.markers
            XCTAssertEqual(calls.first, .confirm(""))
            XCTAssertEqual(calls.filter(\.isCreation).count, paths.count)
            XCTAssertTrue(markers.isEmpty)
        }
    }

    private func checkRestoredMarkers(cost: Int, serial: Bool, children: Int, width: Int,
                                      replaceLast: Bool = false) async throws {
        let paths = (0..<children).map { "folder-\($0)" }
        let confirmations = Set((paths + [""]).map(Call.confirm))
        let releases = Set((paths + [""]).map(Call.release))
        let server = UploadDirectoryServer(delay: (cost, cost), serial: serial, holding: [.put])
        let (manager, job, _) = try start(paths, on: server, withPayload: true)
        try await waitUntil("the first PUT before creation") { await server.held == 1 }
        manager.pause(job.id)
        await server.unblock()
        let paused = try await drained(manager)
        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(paused.completedFiles, 0)
        XCTAssertFalse(paused.sealing)
        let original = await server.markers
        XCTAssertEqual(original.count, confirmations.count)

        // The new worker has no root timing. Advance only once an entire
        // cohort is pending, independently of the order its tasks ran in.
        await server.restart(holding: confirmations.union(releases), timeConfirmations: true)
        try manager.start(paused, source: nil, service: server)
        var remaining = confirmations.count
        while remaining > 0 {
            let first = remaining == confirmations.count
            let count = min(remaining, first ? 1 : width)
            try await waitUntil("a measured confirmation cohort or the original full window") {
                if manager.activeID == nil { return true }
                return await server.readyToConfirm(count)
            }
            guard manager.activeID != nil else { break }
            let calls = await server.calls
            XCTAssertTrue(calls.allSatisfy { confirmations.contains($0) }, "No mutation before every proof")
            let admitted = await server.answerConfirmations(replacingOne: replaceLast && count == remaining)
            XCTAssertEqual(admitted, count)
            remaining -= admitted
        }
        if !replaceLast {
            try await waitUntil("bounded retirement after the PUT") {
                if manager.activeID == nil { return true }
                return await server.held >= width
            }
            let held = await server.held
            XCTAssertEqual(held, width)
            XCTAssertLessThan(Duration.milliseconds(cost * 3 * held), .seconds(15))
            await server.unblock()
        }
        let result = try await drained(manager)
        let calls = await server.calls, markers = await server.markers
        XCTAssertEqual(Set(calls.prefix(confirmations.count)), confirmations)
        XCTAssertEqual(calls.filter { confirmations.contains($0) }.count, confirmations.count)
        if replaceLast {
            XCTAssertEqual(result.state, .failed)
            XCTAssertEqual(result.message, FolderTransferFailure.conflict.localizedDescription)
            XCTAssertEqual(calls.count, confirmations.count)
            XCTAssertEqual(markers.count, original.count - 1)
        } else {
            XCTAssertEqual(result.state, .completed, result.message ?? "")
            XCTAssertEqual(result.completedFiles, 1)
            XCTAssertEqual(result.bytes, 1)
            XCTAssertEqual(calls.dropFirst(confirmations.count).first, .put)
            XCTAssertEqual(Set(calls.suffix(releases.count)), releases)
            XCTAssertEqual(calls.count, confirmations.count + 1 + releases.count)
            XCTAssertTrue(markers.isEmpty)
        }
    }

    func testOnlyPromptActualRemovalsCanWidenRetirementAfterFastCreation() async throws {
        for (fifo, missing, width) in [(true, false, 16), (false, false, 64), (false, true, 16)] {
            let paths = (0..<(fifo ? 64 : 80)).map { "empty-\($0)" }
            let releases = Set((paths + [""]).map(Call.release))
            let server = UploadDirectoryServer(delay: (40, 40), serialRemovalMS: fifo ? 300 : nil, holding: releases)
            let (manager, _, _) = try start(paths, on: server)
            try await waitUntil("the first sixteen retirement probes") { await server.held >= 16 }
            let initial = await server.held
            XCTAssertEqual(initial, 16)
            if missing { await server.replaceRoot() }
            await server.unblockCurrent()
            try await waitUntil("the next \(width) pending replies") { await server.held >= width }
            let held = await server.held, elapsed = await server.retirementSample
            XCTAssertEqual(held, width)
            XCTAssertEqual(elapsed, missing ? nil : .milliseconds(fifo ? 4880 : 120))
            await server.unblock()
            let done = try await drained(manager)
            XCTAssertEqual(done.state, .completed, done.message ?? "")
            let remaining = await server.markers, calls = await server.calls
            XCTAssertTrue(remaining.isEmpty)
            XCTAssertEqual(calls.filter { releases.contains($0) }.count, releases.count)
        }
    }

    func testRetirementRefillsAcrossPagesAndRetriesOnlyAfterTheSealingCheckpoint() async throws {
        let paths = (0..<130).map { "empty-\($0)" }
        let releases = Set((paths + [""]).map(Call.release))
        let server = UploadDirectoryServer(delay: (40, 42), holding: releases, refusing: [.release("")])
        let (manager, _, locations) = try start(paths, on: server)
        try await waitUntil("bounded parallel marker retirement") { await server.held >= 16 }
        let held = await server.held
        XCTAssertEqual(held, 16)
        let queue = locations.directory.deletingLastPathComponent().appendingPathComponent("folders.json")
        let saved = try JSONDecoder().decode(SavedQueue<FolderTransfer>.self, from: Data(contentsOf: queue))
        XCTAssertEqual(saved.items.first?.sealing, true)
        await server.unblock(except: .release(""))
        try await waitUntil("the held root does not block later pages") { await server.markers.count == 1 }
        let sample = await server.retirementSample
        XCTAssertNil(sample, "Fast replacements cannot stand in for the original root")
        await server.unblock()
        let failed = try await drained(manager)
        XCTAssertTrue(failed.sealing)
        XCTAssertEqual(failed.state, .failed)
        let left = await server.markers
        XCTAssertEqual(Set(left.keys), [""])

        await server.restart()
        try manager.start(failed, source: nil, service: server)
        let done = try await drained(manager)
        XCTAssertEqual(done.state, .completed, done.message ?? "")
        let calls = await server.calls, remaining = await server.markers
        XCTAssertEqual(Set(calls), releases)
        XCTAssertEqual(calls.count, releases.count)
        XCTAssertTrue(remaining.isEmpty)
    }

    private func retrySealing(refuseRoot: Bool) async throws
        -> (FolderTransferManager, UploadDirectoryServer, FolderTransfer, Set<Call>) {
        let paths = (0..<16).map { "empty-\($0)" }
        let releases = Set((paths + [""]).map(Call.release))
        let server = UploadDirectoryServer(holding: releases)
        let (manager, job, _) = try start(paths, on: server)
        try await waitUntil("the initial sealing checkpoint") { await server.held == 16 }
        manager.pause(job.id)
        await server.unblock()
        let saved = try await drained(manager)
        XCTAssertEqual(saved.state, .paused)
        XCTAssertTrue(saved.sealing)
        let markers = await server.markers
        XCTAssertEqual(markers.count, 17)
        await server.restart(holding: releases, refusing: refuseRoot ? [.release("")] : [], detached: true)
        try manager.start(saved, source: nil, service: server)
        try await waitUntil("sixteen submitted RMDIRs with a seventeenth waiting") { await server.held == 16 }
        return (manager, server, saved, releases)
    }

    private func assertBusy(_ manager: FolderTransferManager, _ server: UploadDirectoryServer, _ saved: FolderTransfer) {
        XCTAssertEqual(manager.activeID, saved.id)
        XCTAssertThrowsError(try manager.remove(saved.id)) { error in
            guard case FolderTransferFailure.busy = error else { return XCTFail("Unexpected removal error: \(error)") }
        }
        XCTAssertThrowsError(try manager.start(saved, source: nil, service: server)) { error in
            guard case FolderTransferFailure.busy = error else { return XCTFail("Unexpected retry error: \(error)") }
        }
    }

    func testEarlyRetirementRefusalDrainsSubmittedPeersWithoutCancellingOrRefilling() async throws {
        let (manager, server, saved, releases) = try await retrySealing(refuseRoot: true)
        await server.reply(.release(""))
        try await waitUntil("the worker observed the refusal while siblings are pending") { await server.draining }
        let waiting = await server.held
        XCTAssertEqual(waiting, 15)
        assertBusy(manager, server, saved)
        await server.unblock()
        let failed = try await drained(manager)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.message, RemoteFileError.permissionDenied.localizedDescription)
        XCTAssertTrue(failed.sealing)
        let calls = await server.calls, remaining = await server.markers, closes = await server.closeRequests
        XCTAssertEqual(calls.count, 16)
        XCTAssertEqual(remaining.count, 2, "Only the refused and unadmitted marker remain")
        XCTAssertNotNil(remaining[""])
        XCTAssertTrue(closes.isEmpty, "An ordinary refusal must not cancel its peers")

        await server.restart()
        try manager.start(failed, source: nil, service: server)
        let done = try await drained(manager)
        XCTAssertEqual(done.state, .completed)
        let retry = await server.calls, left = await server.markers
        XCTAssertEqual(Set(retry), releases)
        XCTAssertEqual(retry.count, releases.count)
        XCTAssertTrue(left.isEmpty)
    }

    func testStoppingDetachedRetirementsKeepsOwnershipUntilTheLastReply() async throws {
        let (manager, server, saved, releases) = try await retrySealing(refuseRoot: false)
        manager.pause(saved.id)
        try await waitUntil("each detached caller requested teardown") { await server.closeRequests.count == 16 }
        assertBusy(manager, server, saved)
        await server.unblock(except: .release(""))
        try await waitUntil("all but one late RMDIR reply") { await server.markers.count == 2 }
        assertBusy(manager, server, saved)
        await server.unblock()
        let stopped = try await drained(manager)
        XCTAssertEqual(stopped.state, .paused)
        XCTAssertTrue(stopped.sealing)
        let calls = await server.calls, left = await server.markers
        XCTAssertEqual(calls.count, 16)
        XCTAssertEqual(left.count, 1)

        await server.restart()
        try manager.start(stopped, source: nil, service: server)
        let done = try await drained(manager)
        XCTAssertEqual(done.state, .completed)
        let retry = await server.calls, remaining = await server.markers
        XCTAssertEqual(Set(retry), releases)
        XCTAssertEqual(retry.count, releases.count)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testDeadlineDuringMarkerChecksDisarmsLateSubmission() async throws {
        var detached: FolderMarkerRemoval?
        do {
            try await FolderMarkerRemoval.withDrain(close: { XCTFail("No RMDIR has been submitted") }) { removal in
                detached = removal
                throw RemoteFileError.timedOut
            }
            XCTFail("Expected the original timeout")
        } catch RemoteFileError.timedOut {}
        let late = try XCTUnwrap(detached)
        do {
            try await late.submit {
                XCTFail("A detached check must not submit a late mutation")
                return MultiThreadedEventLoopGroup.singleton.next().makeSucceededFuture(())
            }
            XCTFail("Expected cancelled admission")
        } catch is CancellationError {}
    }
}

/// Real capture, journal and foreground owner. Hold selected replies on a
/// directory-only server so ordering assertions do not depend on a timer.
private actor UploadDirectoryServer: FolderMarkerRetirementReporting, FolderTransferTimingReporting, FolderUploadDirectoryClock,
                                     FolderMarkerDrainObserver {
    enum Call: Hashable, Sendable {
        case create(String), established(String), confirm(String), release(String), put
        var isCreation: Bool {
            if case .create = self { return true }
            return false
        }
        var isRelease: Bool {
            if case .release = self { return true }
            return false
        }
    }

    nonisolated let folderTiming = FolderTransferTiming()
    private let delay: (Int, Int)?
    private let serial: Bool
    private let serialRemovalMS: Int?
    private let origin = ContinuousClock.now
    private var initialMarkers: Int?
    private var creationElapsed: Duration?
    private var confirmationTime: Duration?
    private var confirmationStart: Duration?
    private var confirmationTimedOut = false
    private var confirmationSetup = Duration.zero
    private(set) var peakCreations = 0
    private var retired = 0
    private(set) var retirementSample: Duration?
    private var holding: Set<Call>
    private var refusing: Set<Call>
    private var waiting: [Call: CheckedContinuation<Void, Never>] = [:]
    private var directories: Set<String> = []
    private var detached = false
    private(set) var draining = false
    private(set) var closeRequests: Set<String> = []
    private(set) var calls: [Call] = []
    private(set) var markers: [String: UUID] = [:]
    var held: Int { waiting.count }

    init(delay: (Int, Int)? = nil, serial: Bool = false, serialRemovalMS: Int? = nil,
         holding: Set<Call> = [], refusing: Set<Call> = []) {
        self.delay = delay
        self.serial = serial
        self.serialRemovalMS = serialRemovalMS
        self.holding = holding
        self.refusing = refusing
    }

    func directoryNow() async -> ContinuousClock.Instant {
        if let confirmationTime {
            confirmationStart = confirmationTime
            return origin + confirmationTime
        }
        guard let initialMarkers, let delay else {
            self.initialMarkers = markers.count
            return origin
        }
        if let creationElapsed {
            guard retired > 0 else { return origin + creationElapsed }
            let removal = serialRemovalMS.map { $0 * retired } ?? delay.1
            let elapsed = Duration.milliseconds(2 * delay.0 + removal)
            retirementSample = elapsed
            return origin + creationElapsed + elapsed
        }
        let chains = serial ? markers.count - initialMarkers : 1
        let elapsed = Duration.milliseconds(chains * 2 * (delay.0 + delay.1))
        creationElapsed = elapsed
        return origin + elapsed
    }

    func restart(holding: Set<Call> = [], refusing: Set<Call> = [], detached: Bool = false,
                 timeConfirmations: Bool = false, setup: Int = 0) {
        XCTAssertTrue(waiting.isEmpty)
        self.holding = holding
        self.refusing = refusing
        self.detached = detached
        confirmationTime = timeConfirmations ? .zero : nil
        confirmationStart = nil
        confirmationTimedOut = false
        confirmationSetup = .milliseconds(setup)
        peakCreations = 0
        draining = false
        closeRequests.removeAll()
        calls.removeAll()
    }

    func drainingMarkerReleases() { draining = true }

    func reply(_ call: Call) {
        let gate = waiting.removeValue(forKey: call)
        XCTAssertNotNil(gate)
        gate?.resume()
    }

    func replaceRoot() { XCTAssertNotNil(markers.removeValue(forKey: "")) }

    func readyToConfirm(_ count: Int) -> Bool {
        // Without a timing observation the original worker fills sixteen
        // before it asks for a reply. Give that whole queue the same start.
        held >= (confirmationStart != nil || confirmationTime != .zero ? count : 16)
    }

    func answerConfirmations(replacingOne: Bool) -> Int {
        let count = held
        guard let delay, let start = confirmationTime else { XCTFail("Missing virtual clock"); return 0 }
        // Each marker is REALPATH then LSTAT. The last reply on a FIFO
        // server costs both requests for every pending call, even as earlier
        // replies make progress. A parallel server takes just two turns.
        // Charge a creation for the marker request that follows it as well.
        let pairs = waiting.keys.map { $0.isCreation ? 2 : 1 }
        let elapsed = Duration.milliseconds((delay.0 + delay.1) * (serial ? pairs.reduce(0, +) : pairs.max() ?? 0)) + confirmationSetup
        confirmationSetup = .zero
        confirmationTime = start + elapsed
        // Both initial requests can already be admitted even if the test
        // serves one before the other task reaches this actor.
        confirmationTimedOut = (confirmationStart == .zero ? start + elapsed : elapsed) >= .seconds(15)
        if replacingOne, case .confirm(let key)? = waiting.keys.first {
            XCTAssertNotNil(markers.removeValue(forKey: key))
        }
        unblockCurrent()
        return count
    }

    /// Answer everything pending until enough calls of one kind overlap.
    /// Retirements stay held, so a narrower window cannot refill unnoticed.
    func answer(until width: Int, _ kind: @Sendable (Call) -> Bool) -> Bool {
        guard waiting.keys.filter({ kind($0) }).count < width else { return true }
        if !waiting.isEmpty, !waiting.keys.contains(where: \.isRelease) { _ = answerConfirmations(replacingOne: false) }
        return false
    }

    func unblockCurrent() {
        for gate in waiting.values { gate.resume() }
        waiting.removeAll()
    }

    func unblock(except kept: Call? = nil) {
        holding = holding.filter { $0 == kept }
        for call in Array(waiting.keys) where call != kept { waiting.removeValue(forKey: call)?.resume() }
    }

    private func reach(_ call: Call) async throws {
        calls.append(call)
        if holding.remove(call) != nil {
            await withCheckedContinuation { (gate: CheckedContinuation<Void, Never>) in
                waiting[call] = gate
                peakCreations = max(peakCreations, waiting.keys.filter(\.isCreation).count)
            }
        }
        if refusing.remove(call) != nil { throw RemoteFileError.permissionDenied }
    }

    private func relative(_ path: String) throws -> String {
        if path == "/srv/Bundle" { return "" }
        let prefix = "/srv/Bundle/"
        guard path.utf8.starts(with: prefix.utf8) else { throw RemoteFileError.invalidPath }
        return String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    }

    func prepare(_ job: FolderTransfer) async throws { XCTAssertEqual(job.remotePath, "/srv/Bundle") }

    func create(_ path: String) async throws {
        let key = try relative(path)
        try await reach(.create(key))
        try Task.checkCancellation()
        if !key.isEmpty {
            let parent = try relative(RemotePath.parent(of: path))
            XCTAssertNotNil(markers[parent], "A child cannot precede its parent marker")
        }
        guard directories.insert(key).inserted else { throw RemoteUploadError.destinationExists(key) }
    }

    func establish(_ path: String, id: UUID) async throws {
        let key = try relative(path)
        XCTAssertTrue(directories.contains(key))
        XCTAssertNil(markers[key])
        markers[key] = id
        if key.isEmpty, let delay {
            folderTiming.record(lookup: .milliseconds(delay.0), followUp: .milliseconds(delay.1))
        }
        // Acknowledgements can arrive while cancellation is draining.
        try await reach(.established(key))
    }

    func confirm(_ path: String, id: UUID) async throws -> Bool {
        let key = try relative(path)
        try await reach(.confirm(key))
        if confirmationTimedOut { throw RemoteFileError.timedOut }
        guard directories.contains(key) else { throw RemoteFileError.notFound }
        return markers[key] == id
    }

    func retireMarkerIfPresent(_ path: String, id: UUID) async throws -> Bool {
        let key = try relative(path)
        guard detached else {
            try await reach(.release(key))
            try Task.checkCancellation()
            return removeMarker(key, id: id)
        }
        let present = markers[key] == id
        // The real management deadline can return on cancellation while the
        // event loop still owns the request. Keep its reply independently held.
        try await FolderMarkerRemoval.withDrain(close: { await self.requestClose(key) }) { removal in
            try await SFTPRemoteFileService.detachedDeadline(seconds: 15, onTimeout: {}) { [self] in
                try await removal.submit {
                    let reply = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
                    Task { await self.replyToRemoval(key, id: id, reply: reply) }
                    return reply.futureResult
                }
            }
        }
        return present
    }

    private func requestClose(_ key: String) { closeRequests.insert(key) }

    private func replyToRemoval(_ key: String, id: UUID, reply: EventLoopPromise<Void>) async {
        do {
            try await reach(.release(key))
            removeMarker(key, id: id)
            reply.succeed(())
        } catch { reply.fail(error) }
    }

    @discardableResult private func removeMarker(_ key: String, id: UUID) -> Bool {
        guard let marker = markers[key] else { return false }
        XCTAssertEqual(marker, id)
        markers[key] = nil
        retired += 1
        return true
    }

    func finish() async { XCTAssertTrue(waiting.isEmpty) }

    func list(_ path: String, receive: @escaping @Sendable ([RemoteEntry]) async throws -> Void) async throws {
        throw FolderTransferFailure.invalid
    }
    func details(_ path: String) async throws -> TransferSourceVersion { throw FolderTransferFailure.invalid }
    func get(_ path: String, into url: URL, size: UInt64?, date: Date?, limit: Int, resume: RemoteFileVersion?,
             attempt: FolderDownloadAttempt?,
             progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry { throw FolderTransferFailure.invalid }
    func put(_ path: String, from url: URL, id: UUID, version: TransferSourceVersion, resume: Bool,
             attempt: FolderUploadAttempt, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
        XCTAssertEqual(try relative(path), "payload")
        XCTAssertEqual(try Data(contentsOf: url), Data([42]))
        try await reach(.put)
        try Task.checkCancellation()
        try await attempt.beforeCreation()
        try await attempt.beforePublication()
        await progress(.init(receivedBytes: version.size, totalBytes: version.size, isComplete: true))
        return RemoteEntry(name: "payload", path: path, kind: .file, size: version.size, modifiedAt: version.modifiedAt)
    }
    func reconcile(_ members: [FolderMember], in locations: FolderLocal,
                   directories: [Data: UUID]) async throws -> [UUID: FolderPublicationResult] {
        throw FolderTransferFailure.invalid
    }
}
