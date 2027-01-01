import Citadel
import Darwin
import Foundation
import XCTest
@testable import RemoteFilesCore

/// Exercise the readback service after the worker has admitted a reviewed cohort.
/// The fixture filesystem supplies crash states and independently checks the result.
@MainActor
final class FolderUploadRecoveryTests: XCTestCase {
    func testLongPrivatePathsSupportPutAndReviewedFinalAndPrefixComparisons() async throws {
        let first = String(repeating: "A", count: 180)
        let nested = first + "/" + String(repeating: "B", count: 180)
        let shallow = try await fixture(folders: [first, nested])
        let bytes = Data([1, 2, 3, 4])
        let published = try shallow.member(nested + "/Published", bytes)
        let writing = try shallow.member(nested + "/Writing", bytes, state: .writing)
        let changed = try shallow.member(nested + "/Changed", bytes, state: .writing)

        // Move only the private job. All remote names and the original files
        // fit in PATH_MAX, including the server's own marker and part names.
        let deep = try lengthenPrivateRoot(of: shallow)
        defer { XCTAssertEqual(rename(deep.locations.directory.path, shallow.locations.directory.path), 0) }
        for member in [published, writing, changed] {
            XCTAssertLessThan(shallow.locations.file(member).path.utf8.count, Int(PATH_MAX))
            XCTAssertLessThan(deep.final(member).path.utf8.count, Int(PATH_MAX))
            XCTAssertGreaterThanOrEqual(deep.locations.file(member).path.utf8.count, Int(PATH_MAX))
        }
        let trace = UploadTrace(deep.part(published), reviewed: true)
        let entry = try await deep.put(published, resume: false, trace: trace)
        trace.check(.publication, after: [.writing, .publishing], completed: true)
        XCTAssertEqual(entry.path, deep.final(published).path)
        XCTAssertEqual(try Data(contentsOf: deep.final(published)), bytes)

        try FileManager.default.linkItem(at: deep.final(published), to: deep.part(published))
        try Data([1, 2]).write(to: deep.part(writing))
        try Data([1, 9]).write(to: deep.part(changed))
        let result = try await deep.reconcile([published, writing, changed])
        XCTAssertEqual(result, [published.id: .identical, writing.id: .absent, changed.id: .conflict])
        XCTAssertEqual(try Data(contentsOf: deep.final(published)), bytes)
        assertAbsent(deep.part(published))
        assertAbsent(deep.part(writing))
        XCTAssertEqual(try Data(contentsOf: deep.part(changed)), Data([1, 9]))
    }

    func testReopenedWorkerReviewsAndRetriesLongPrivatePathsWithoutTheSelection() async throws {
        let first = String(repeating: "A", count: 200)
        let second = first + "/" + String(repeating: "B", count: 200)
        let third = second + "/" + String(repeating: "C", count: 200)
        let folders = [first, second, third]
        let shallow = try await fixture(folders: folders)
        let bytes = Data([4, 3, 2, 1])
        let published = try shallow.member(third + "/Published", bytes)
        let writing = try shallow.member(third + "/Writing", bytes, state: .writing)
        try bytes.write(to: shallow.final(published))
        let original = try identity(shallow.final(published))
        try Data([4, 3]).write(to: shallow.part(writing))

        let members = [published, writing]
        let directories = try ([""] + folders).map { path in
            FolderMember(id: try XCTUnwrap(shallow.directories[Data(path.utf8)]), path: path,
                         kind: .directory, state: .complete)
        }
        var job = shallow.service.job
        job.files = members.count
        job.unacknowledged = members.count
        job.discoveryComplete = true
        job.totalBytes = UInt64(bytes.count * members.count)
        job.reservation = job.totalBytes
        var capture = FolderUploadCapture.Builder()
        for row in directories + members { capture.append(row) }
        job.uploadCapture = capture.finish(for: job, bytes: job.totalBytes, skipped: 0)
        let ledger = try FolderLedger(directory: shallow.locations.ledger, create: true)
        try ledger.apply(inserting: directories + members)
        try ledger.close()
        let review = FolderUploadReview(jobID: job.id, entries: try members.map { member in
            FolderUploadReview.Entry(id: member.id, path: member.path, size: try XCTUnwrap(member.size),
                                     modifiedAt: member.modifiedAt, canAcceptFinal: member.state == .publishing)
        })

        // Keep the journal itself short. Only the staged descendants cross the limit.
        let deep = try lengthenPrivateRoot(of: shallow, minimumBytes: 380)
        defer { XCTAssertEqual(rename(deep.locations.directory.path, shallow.locations.directory.path), 0) }
        for member in members {
            XCTAssertGreaterThanOrEqual(deep.locations.file(member).path.utf8.count, Int(PATH_MAX))
            XCTAssertLessThan(deep.final(member).path.utf8.count, Int(PATH_MAX))
        }
        let worker = FolderTransferWorker(job: job, locations: deep.locations, service: FolderSFTPService(job, deep.hosts),
                                          budget: job.totalBytes, available: { _ in nil }, update: { _, _ in })
        let outcome = await worker.run(source: nil, review: review)
        XCTAssertFalse(outcome.journalFailed)
        XCTAssertEqual(outcome.job.state, .completed, outcome.job.message ?? "")
        XCTAssertEqual(outcome.job.awaitingConfirmation, 0)
        XCTAssertEqual(outcome.job.acceptedMatches, 1)
        XCTAssertEqual(outcome.job.completedFiles, 2)
        XCTAssertEqual(outcome.job.bytes, job.totalBytes)
        XCTAssertEqual(try identity(deep.final(published)), original)
        let saved = try FolderLedger(directory: deep.locations.ledger, restoring: outcome.job)
        defer { try? saved.close() }
        XCTAssertEqual(try saved.member(path: published.path)?.state, .confirmed)
        XCTAssertEqual(try saved.member(path: writing.path)?.state, .complete)
        for member in members {
            XCTAssertEqual(try Data(contentsOf: deep.final(member)), bytes)
            assertAbsent(deep.part(member))
        }
    }

    private func lengthenPrivateRoot(of fixture: Fixture, minimumBytes: Int = 650) throws -> Fixture {
        var root = fixture.locations.directory.deletingLastPathComponent()
        while root.path.utf8.count < minimumBytes {
            let length = min(160, minimumBytes - root.path.utf8.count)
            root.appendPathComponent(String(repeating: "p", count: length), isDirectory: true)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let locations = FolderLocal(root: root, job: fixture.service.job)
        guard rename(fixture.locations.directory.path, locations.directory.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return Fixture(service: fixture.service, hosts: fixture.hosts, locations: locations, remote: fixture.remote,
                       directories: fixture.directories)
    }

    func testReconcilesExactTreesAndOnlyRetiresMatchingTemporaryNames() async throws {
        let fixture = try await fixture(folders: ["東京"])
        let files = FileManager.default
        let data = SFTPUploadIntegrationTests.pattern(512 * 1024 + 19)
        let large = try fixture.member("東京/\u{301}file %2F.bin", data)
        let empty = try fixture.member("empty", Data())
        let missing = try fixture.member("missing", Data([1]))
        let staged = try fixture.member("東京/part only", Data([7, 8]))
        try data.write(to: fixture.final(large))
        try files.linkItem(at: fixture.final(large), to: fixture.part(large))
        let published = try identity(fixture.final(large))
        try Data().write(to: fixture.final(empty))
        try Data([7, 8]).write(to: fixture.part(staged))
        let unrelated = fixture.remote.appendingPathComponent(UploadRequest.partialName(for: UUID()))
        try Data([9]).write(to: unrelated)
        var members = [large, empty, missing, staged]
        var expected: [UUID: FolderPublicationResult] = [
            large.id: .identical, empty.id: .identical, missing.id: .absent, staged.id: .absent
        ]
        // Cross the metadata window and a server READDIR page, including names
        // the proof must not retain or treat as candidates for cleanup.
        for index in 0..<35 {
            let byte = Data([UInt8(index)])
            let member = try fixture.member("file \(index)", byte)
            try byte.write(to: fixture.final(member))
            members.append(member)
            expected[member.id] = .identical
        }
        for index in 0..<80 { try Data().write(to: fixture.remote.appendingPathComponent("unrelated \(index)")) }
        let before = await fixture.service.host.metrics()
        let outcomes = try await fixture.reconcile(members)
        let after = await fixture.service.host.metrics()
        XCTAssertEqual(outcomes, expected)
        XCTAssertEqual(after.bytesReceived - before.bytesReceived, data.count * 2 + 2 + 35)
        XCTAssertLessThan(after.directoryOperations - before.directoryOperations, members.count,
                          "Each pass must share the parent listing across all its members")
        XCTAssertEqual(try identity(fixture.final(large)), published)
        XCTAssertEqual(try Data(contentsOf: fixture.final(large)), data)
        XCTAssertEqual(try Data(contentsOf: fixture.final(empty)), Data())
        for path in [fixture.part(large), fixture.part(staged), fixture.final(staged), fixture.final(missing)] {
            XCTAssertFalse(files.fileExists(atPath: path.path), path.lastPathComponent)
        }
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([9]))
        XCTAssertEqual(try Data(contentsOf: fixture.locations.file(staged)), Data([7, 8]))
        XCTAssertTrue(files.fileExists(atPath: try fixture.marker().path))

        // The client died after REMOVE and before committing the outcomes.
        let checkedAgain = try await fixture.reconcile([large, staged])
        XCTAssertEqual(checkedAgain, [large.id: .identical, staged.id: .absent])
        XCTAssertEqual(try identity(fixture.final(large)), published)
    }

    func testSameLengthDifferencesAndStalePartsPreserveBothNames() async throws {
        let fixture = try await fixture()
        let bytes = SFTPUploadIntegrationTests.pattern(384 * 1024 + 37)
        var wrongPrefix = bytes, wrongTail = bytes
        wrongPrefix[0] ^= 1
        wrongTail[wrongTail.count - 1] ^= 1
        let wrongFinal = try fixture.member("prefix", bytes)
        let wrongPart = try fixture.member("tail", bytes)
        let stale = try fixture.member("stale", bytes)
        try wrongPrefix.write(to: fixture.final(wrongFinal))
        try bytes.write(to: fixture.part(wrongFinal))
        try bytes.write(to: fixture.final(wrongPart))
        try wrongTail.write(to: fixture.part(wrongPart))
        let truncated = Data(bytes.dropLast())
        try truncated.write(to: fixture.part(stale))
        for url in [fixture.final(wrongFinal), fixture.part(wrongFinal), fixture.final(wrongPart), fixture.part(wrongPart)] {
            try FileManager.default.setAttributes([.modificationDate: Fixture.date], ofItemAtPath: url.path)
        }
        let result = try await fixture.reconcile([wrongFinal, wrongPart, stale])
        XCTAssertEqual(result, [wrongFinal.id: .conflict, wrongPart.id: .conflict, stale.id: .conflict])
        XCTAssertEqual(try Data(contentsOf: fixture.final(wrongFinal)), wrongPrefix)
        XCTAssertEqual(try Data(contentsOf: fixture.part(wrongFinal)), bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.final(wrongPart)), bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.part(wrongPart)), wrongTail)
        XCTAssertEqual(try Data(contentsOf: fixture.part(stale)), truncated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.final(stale).path))
    }

    func testWritingRetiresOnlyVerifiedEmptyShortAndCompletePrefixes() async throws {
        let fixture = try await fixture(folders: ["nested"]), files = FileManager.default
        let bytes = SFTPUploadIntegrationTests.pattern(320 * 1024 + 19)
        let prefix = Data(bytes.prefix(256 * 1024 + 3))
        let short = try fixture.member("nested/short", bytes, state: .writing)
        let empty = try fixture.member("empty prefix", Data([1]), state: .writing)
        let zero = try fixture.member("zero", Data(), state: .writing)
        let full = try fixture.member("full", Data([2, 3]), state: .writing)
        let missing = try fixture.member("missing", Data([4]), state: .writing)
        let published = try fixture.member("published", Data([5, 6, 7]))
        // A linked prefix may also have a name elsewhere. At no point may the
        // service extend it, truncate it or touch the other name.
        let moved = fixture.remote.deletingLastPathComponent().appendingPathComponent("moved")
        try prefix.write(to: moved)
        try files.linkItem(at: moved, to: fixture.part(short))
        let original = try identity(moved)
        try Data().write(to: fixture.part(empty))
        try Data().write(to: fixture.part(zero))
        try Data([2, 3]).write(to: fixture.part(full))
        try Data([5, 6, 7]).write(to: fixture.final(published))
        try Data([5, 6, 7]).write(to: fixture.part(published))
        let writing = [short, empty, zero, full, missing]
        let before = await fixture.service.host.metrics()
        let result = try await fixture.reconcile(writing + [published])
        let after = await fixture.service.host.metrics()
        XCTAssertEqual(after.bytesReceived - before.bytesReceived, prefix.count + 2 + 2 * 3)
        XCTAssertEqual(result.count, writing.count + 1)
        for member in writing {
            XCTAssertEqual(result[member.id], .absent, member.path)
            XCTAssertFalse(files.fileExists(atPath: fixture.final(member).path), member.path)
            XCTAssertFalse(files.fileExists(atPath: fixture.part(member).path), member.path)
        }
        XCTAssertEqual(result[published.id], .identical)
        XCTAssertEqual(try Data(contentsOf: fixture.final(published)), Data([5, 6, 7]))
        XCTAssertFalse(files.fileExists(atPath: fixture.part(published).path))
        XCTAssertEqual(try identity(moved), original)
        XCTAssertEqual(try Data(contentsOf: moved), prefix)
        XCTAssertEqual(try Data(contentsOf: fixture.locations.file(short)), bytes)
    }

    func testWritingPreservesCorruptOversizedAndUnverifiedPrefixes() async throws {
        let fixture = try await fixture()
        let bytes = SFTPUploadIntegrationTests.pattern(192 * 1024 + 7)
        let prefix = Data(bytes.prefix(128 * 1024 + 3))
        var wrongHead = prefix, wrongTail = prefix
        wrongHead[0] ^= 1
        wrongTail[wrongTail.count - 1] ^= 1
        let first = try fixture.member("first", bytes, state: .writing)
        let last = try fixture.member("last", bytes, state: .writing)
        let complete = try fixture.member("complete", prefix, state: .writing)
        let oversized = try fixture.member("oversized", Data([1]), state: .writing)
        let changed = try fixture.member("changed", bytes, state: .writing)
        let published = try fixture.member("published", bytes)
        // A correct prefix still cannot represent a closed publication.
        try bytes.write(to: fixture.final(published))
        let parts = [
            (first, wrongHead), (last, wrongTail), (complete, wrongTail),
            (oversized, Data([1, 2])), (changed, prefix), (published, prefix)
        ]
        for (member, data) in parts {
            try data.write(to: fixture.part(member))
            try FileManager.default.setAttributes([.modificationDate: Fixture.date], ofItemAtPath: fixture.part(member).path)
        }
        try FileManager.default.setAttributes([.modificationDate: Fixture.date.addingTimeInterval(60)],
                                              ofItemAtPath: fixture.locations.file(changed).path)
        let result = try await fixture.reconcile(parts.map { $0.0 })
        for (member, data) in parts {
            XCTAssertEqual(result[member.id], .conflict, member.path)
            XCTAssertEqual(try Data(contentsOf: fixture.part(member)), data, member.path)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.final(published)), bytes)
    }

    func testWritingNeverReadsOrAcceptsAnUnexpectedFinal() async throws {
        let fixture = try await fixture(), files = FileManager.default
        let bytes = Data([1, 2, 3])
        let same = try fixture.member("same", bytes, state: .writing)
        let different = try fixture.member("different", bytes, state: .writing)
        let empty = try fixture.member("empty", Data(), state: .writing)
        try bytes.write(to: fixture.final(same))
        try files.linkItem(at: fixture.final(same), to: fixture.part(same))
        let original = try identity(fixture.final(same))
        try Data([7, 8, 9]).write(to: fixture.final(different))
        try Data([1, 2]).write(to: fixture.part(different))
        try Data().write(to: fixture.final(empty))
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: fixture.final(empty).path)
        let before = await fixture.service.host.metrics()
        let result = try await fixture.reconcile([same, different, empty])
        let after = await fixture.service.host.metrics()
        XCTAssertEqual(result, [same.id: .conflict, different.id: .conflict, empty.id: .conflict])
        XCTAssertEqual(after.bytesReceived, before.bytesReceived)
        XCTAssertEqual(try identity(fixture.final(same)), original)
        XCTAssertEqual(try identity(fixture.part(same)), original)
        XCTAssertEqual(try Data(contentsOf: fixture.final(same)), bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.final(different)), Data([7, 8, 9]))
        XCTAssertEqual(try Data(contentsOf: fixture.part(different)), Data([1, 2]))
        XCTAssertTrue(files.fileExists(atPath: fixture.final(empty).path))
    }

    func testWritingRequiresReadAccessEvenToAnEmptyPrefix() async throws {
        let fixture = try await fixture(), files = FileManager.default
        let member = try fixture.member("empty prefix", Data([1]), state: .writing)
        let part = fixture.part(member)
        try Data().write(to: part)
        let original = try identity(part)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: part.path)
        do {
            _ = try await fixture.reconcile([member])
            XCTFail("An unreadable zero-length prefix was eligible for cleanup")
        } catch RemoteFileError.permissionDenied {}
        XCTAssertEqual(try identity(part), original)
        XCTAssertFalse(files.fileExists(atPath: fixture.final(member).path))
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: part.path)
        let reviewedAgain = try await fixture.reconcile([member])
        XCTAssertEqual(reviewedAgain[member.id], .absent)
        XCTAssertFalse(files.fileExists(atPath: part.path))
    }

    func testWritingNeverCleansUpThroughCaseAliasesOrSymbolicLinks() async throws {
        let fixture = try await fixture(), files = FileManager.default
        let bytes = Data([1, 2, 3]), prefix = Data([1, 2])
        let final = try fixture.member("final", bytes, state: .writing)
        let part = try fixture.member("part", bytes, state: .writing)
        let link = try fixture.member("link", bytes, state: .writing)
        let otherFinal = fixture.remote.appendingPathComponent("FINAL")
        let otherPart = fixture.remote.appendingPathComponent(fixture.part(part).lastPathComponent.uppercased())
        try bytes.write(to: otherFinal)
        try prefix.write(to: fixture.part(final))
        try prefix.write(to: otherPart)
        try files.createSymbolicLink(atPath: fixture.part(link).path, withDestinationPath: otherPart.path)
        let finalAliases = try await fixture.serverFinds(fixture.final(final).path)
        let partAliases = try await fixture.serverFinds(fixture.part(part).path)
        let result = try await fixture.reconcile([final, part, link])
        XCTAssertEqual(result[final.id], finalAliases ? .conflict : .absent)
        XCTAssertEqual(result[part.id], partAliases ? .conflict : .absent)
        XCTAssertEqual(result[link.id], .conflict)
        XCTAssertEqual(files.fileExists(atPath: fixture.part(final).path), finalAliases)
        XCTAssertEqual(try Data(contentsOf: otherFinal), bytes)
        XCTAssertEqual(try Data(contentsOf: otherPart), prefix)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: fixture.part(link).path), otherPart.path)
    }

    func testLocalStampRejectsAReplacementWithMatchingSizeAndTime() async throws {
        let fixture = try await fixture(), bytes = Data([1, 2])
        let member = try fixture.member("private", bytes, state: .writing)
        let path = fixture.locations.file(member)
        let stamp = try FolderSFTPService.LocalStamp(member, in: fixture.locations)
        let original = try FileHandle(forReadingFrom: path)
        defer { try? original.close() }
        try stamp.check(original)
        var info = stat()
        XCTAssertEqual(fstat(original.fileDescriptor, &info), 0)
        XCTAssertEqual(try FolderSFTPService.LocalStamp(info), stamp)
        XCTAssertEqual(try FolderSFTPService.LocalStamp(member, in: fixture.locations), stamp)
        try FileManager.default.removeItem(at: path)
        try bytes.write(to: path, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.modificationDate: Fixture.date], ofItemAtPath: path.path)
        let replacement = try FileHandle(forReadingFrom: path)
        defer { try? replacement.close() }
        XCTAssertNotEqual(try FolderSFTPService.LocalStamp(member, in: fixture.locations), stamp)
        for handle in [original, replacement] {
            XCTAssertThrowsError(try stamp.check(handle)) { error in
                XCTAssertEqual(error as? RemoteUploadError, .sourceChanged)
            }
        }
    }

    func testLinksAndChangedPrivateVersionsAreNeverAcceptedOrRemoved() async throws {
        let fixture = try await fixture(), files = FileManager.default
        let bytes = Data([4, 2])
        let finalLink = try fixture.member("final-link", bytes)
        let partLink = try fixture.member("part-link", bytes)
        let changed = try fixture.member("changed", bytes)
        let outside = fixture.remote.deletingLastPathComponent().appendingPathComponent("outside")
        try bytes.write(to: outside)
        try files.createSymbolicLink(atPath: fixture.final(finalLink).path, withDestinationPath: outside.path)
        try bytes.write(to: fixture.part(finalLink))
        try bytes.write(to: fixture.final(partLink))
        try files.createSymbolicLink(atPath: fixture.part(partLink).path, withDestinationPath: outside.path)
        try bytes.write(to: fixture.final(changed))
        try bytes.write(to: fixture.part(changed))
        try files.setAttributes([.modificationDate: Fixture.date.addingTimeInterval(60)],
                                ofItemAtPath: fixture.locations.file(changed).path)
        let result = try await fixture.reconcile([finalLink, partLink, changed])
        XCTAssertEqual(result, [finalLink.id: .conflict, partLink.id: .conflict, changed.id: .conflict])
        for link in [fixture.final(finalLink), fixture.part(partLink)] {
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), outside.path)
        }
        for path in [outside, fixture.part(finalLink), fixture.final(partLink), fixture.final(changed), fixture.part(changed)] {
            XCTAssertEqual(try Data(contentsOf: path), bytes)
        }
    }

    func testDifferentlySpeltCaseAndUnicodeNamesCannotSupplyAnExactMatch() async throws {
        let fixture = try await fixture(), bytes = Data([1, 2])
        for (requested, existing) in [("Readme", "README"), ("Caf\u{e9}", "Cafe\u{301}")] {
            let member = try fixture.member(requested, bytes)
            let scratch = fixture.remote.appendingPathComponent("scratch")
            try bytes.write(to: scratch)
            // Supply the raw name to the filesystem without a URL round trip.
            let path = fixture.remote.path + "/" + existing
            guard rename(scratch.path, path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let aliases = try await fixture.serverFinds(fixture.remote.path + "/" + requested)
            let result = try await fixture.reconcile([member])
            XCTAssertEqual(result[member.id], aliases ? .conflict : .absent)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
        }
    }

    func testTemporaryNameWithDifferentCaseIsNeverRemoved() async throws {
        let fixture = try await fixture(), bytes = Data([9])
        let member = try fixture.member("published", bytes)
        let exact = fixture.part(member)
        let other = fixture.remote.appendingPathComponent(exact.lastPathComponent.uppercased())
        try bytes.write(to: fixture.final(member))
        try bytes.write(to: other)
        let original = try identity(other)
        let aliases = try await fixture.serverFinds(exact.path)
        let result = try await fixture.reconcile([member])
        // On a case-sensitive volume the unrelated name does not obstruct
        // the genuine final. On a folding volume LSTAT and READDIR disagree.
        XCTAssertEqual(result[member.id], aliases ? .conflict : .identical)
        XCTAssertEqual(try identity(other), original)
        XCTAssertEqual(try Data(contentsOf: other), bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.final(member)), bytes)
    }

    func testMovedParentAndReplacementMarkerCannotAuthoriseCleanup() async throws {
        let fixture = try await fixture(folders: ["parent"]), files = FileManager.default
        let member = try fixture.member("parent/file", Data([1]))
        let directory = fixture.remote.appendingPathComponent("parent"), moved = fixture.remote.appendingPathComponent("moved")
        let marker = try fixture.marker("parent")
        try Data([1]).write(to: fixture.final(member))
        try Data([1]).write(to: fixture.part(member))
        try files.moveItem(at: directory, to: moved)
        try files.createSymbolicLink(at: directory, withDestinationURL: moved)
        let linked = try await fixture.reconcile([member])
        XCTAssertEqual(linked[member.id], .conflict)
        XCTAssertEqual(try Data(contentsOf: fixture.part(member)), Data([1]))
        try files.removeItem(at: directory)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data([1]).write(to: fixture.final(member))
        try Data([1]).write(to: fixture.part(member))
        let unmarked = try await fixture.reconcile([member])
        XCTAssertEqual(unmarked[member.id], .conflict)
        try files.createSymbolicLink(at: marker, withDestinationURL: moved.appendingPathComponent(marker.lastPathComponent))
        let forged = try await fixture.reconcile([member])
        XCTAssertEqual(forged[member.id], .conflict)
        try files.removeItem(at: marker)
        try files.createDirectory(at: marker, withIntermediateDirectories: false)
        let foreign = marker.appendingPathComponent("foreign")
        try Data([2]).write(to: foreign)
        let occupied = try await fixture.reconcile([member])
        XCTAssertEqual(occupied[member.id], .conflict)
        XCTAssertEqual(try Data(contentsOf: foreign), Data([2]))
        XCTAssertEqual(try Data(contentsOf: fixture.part(member)), Data([1]))
        XCTAssertEqual(try Data(contentsOf: fixture.final(member)), Data([1]))
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(fixture.part(member).lastPathComponent)), Data([1]))
    }

    func testUnreadableEmptyFileAndRefusedCleanupDoNotCommitTheCohort() async throws {
        let fixture = try await fixture(), files = FileManager.default
        let first = try fixture.member("first", Data([7])), empty = try fixture.member("empty", Data())
        try Data([7]).write(to: fixture.final(first))
        try files.linkItem(at: fixture.final(first), to: fixture.part(first))
        try Data().write(to: fixture.final(empty))
        let original = try identity(fixture.final(first))
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: fixture.final(empty).path)
        do {
            _ = try await fixture.reconcile([first, empty])
            XCTFail("An empty file still requires a successful read through EOF")
        } catch RemoteFileError.permissionDenied {}
        XCTAssertEqual(try identity(fixture.part(first)), original, "No unlink before the entire group has been checked")
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.final(empty).path)
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.remote.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.remote.path) }
        do {
            _ = try await fixture.reconcile([first, empty])
            XCTFail("A refused REMOVE must not leave an acknowledged match")
        } catch RemoteFileError.permissionDenied {}
        XCTAssertEqual(try identity(fixture.part(first)), original)
        XCTAssertEqual(try identity(fixture.final(first)), original)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.remote.path)
        let retried = try await fixture.reconcile([first, empty])
        XCTAssertEqual(retried, [first.id: .identical, empty.id: .identical])
        XCTAssertFalse(files.fileExists(atPath: fixture.part(first).path))
        XCTAssertEqual(try identity(fixture.final(first)), original)
    }

    func testCancellationWhileListingPreservesFinalAndPart() async throws {
        let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
        addTeardownBlock { await proxy.stop() }
        let fixture = try await fixture(port: proxy.port)
        let member = try fixture.member("file", Data([1]))
        try Data([1]).write(to: fixture.final(member))
        try Data([1]).write(to: fixture.part(member))
        let done = LockedTestFlag()
        proxy.stallReplies()
        let check = Task {
            defer { _ = done.setOnce() }
            return try await fixture.reconcile([member])
        }
        defer { check.cancel(); proxy.resumeReplies() }
        try await waitUntil("the recovery listing to reach OpenSSH") { proxy.heldReplyBytes > 0 || done.isSet }
        XCTAssertGreaterThan(proxy.heldReplyBytes, 0)
        XCTAssertFalse(done.isSet)
        check.cancel()
        proxy.resumeReplies()
        try await waitUntil("the cancelled check to drain") { done.isSet }
        do {
            _ = try await check.value
            XCTFail("Cancellation must not return an accepted cohort")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: fixture.final(member)), Data([1]))
        XCTAssertEqual(try Data(contentsOf: fixture.part(member)), Data([1]))
    }

    func testOnlyAConfirmedMarkerTimesTheRouteForARestoredUpload() async throws {
        let fixture = try await fixture(), root = Data()
        let restored = FolderSFTPService(fixture.service.job, fixture.hosts)
        addTeardownBlock { await restored.finish() }
        try await restored.prepare(fixture.service.job)
        let missing = try await restored.confirm(fixture.remote.path, id: UUID())
        XCTAssertFalse(missing)
        XCTAssertNil(restored.folderTiming.sample)
        let confirmed = try await restored.confirm(fixture.remote.path, id: XCTUnwrap(fixture.directories[root]))
        XCTAssertTrue(confirmed)
        let sample = try XCTUnwrap(restored.folderTiming.sample)
        XCTAssertGreaterThan(min(sample.lookup, sample.followUp), .zero)
    }

    func testInvalidAndOversizedCohortsFailBeforeAnyListing() async throws {
        let fixture = try await fixture()
        let member = try fixture.member("member", Data())
        try Data().write(to: fixture.part(member))
        let tooMany = (0...160).map { FolderMember(path: "file-\($0)", kind: .file, size: 0, modifiedAt: Fixture.date) }
        let unknownParent = FolderMember(path: "unmarked/file", kind: .file, size: 0)
        let before = await fixture.service.host.metrics()
        for members in [[member, member], tooMany, [unknownParent]] {
            do {
                _ = try await fixture.reconcile(members)
                XCTFail("The cohort must be bounded and have unique members and known parents")
            } catch FolderTransferFailure.invalid {}
        }
        for name in ["../member", "a//b", "a/.", "/member", UploadRequest.partialName(for: UUID())] {
            do {
                _ = try await fixture.reconcile([FolderMember(path: name, kind: .file, size: 0)])
                XCTFail("An unsafe name reached the service")
            } catch FolderTransferFailure.invalid {} catch RemoteUploadError.invalidName {}
        }
        let after = await fixture.service.host.metrics()
        XCTAssertEqual(after.directoryOperations, before.directoryOperations)
        XCTAssertEqual(after.fileOperations, before.fileOperations)
        XCTAssertEqual(try Data(contentsOf: fixture.part(member)), Data())
    }

    #if os(macOS)
    func testOneChannelRetainsObservedAbsenceWhenAnIdenticalFinalAppears() async throws {
        try await checkConcurrentFinal(state: .publishing)
    }

    func testOneChannelWritingPreservesAPrefixWhenAnIdenticalFinalAppears() async throws {
        try await checkConcurrentFinal(state: .writing)
    }

    private func checkConcurrentFinal(state: FolderMember.State) async throws {
        let (port, log) = try await startLimitedSSHD(sessions: 1)
        let fixture = try await fixture(port: port), bytes = Data([4, 3, 2, 1])
        let member = try fixture.member("arrived-during-read", bytes, state: state)
        let final = fixture.final(member)
        let part = state == .writing ? Data(bytes.prefix(2)) : bytes
        try part.write(to: fixture.part(member))
        let result = try await reconcileOnOneChannel(member, in: fixture, log: log, reading: part.count) {
            try bytes.write(to: final, options: .withoutOverwriting)
        }
        XCTAssertEqual(result[member.id], .conflict)
        XCTAssertEqual(try Data(contentsOf: final), bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.part(member)), part)
    }

    func testOneChannelRechecksOwnershipAfterReadingBothNames() async throws {
        let (port, log) = try await startLimitedSSHD(sessions: 1)
        let fixture = try await fixture(port: port), bytes = Data([1, 2, 3])
        let member = try fixture.member("file", bytes)
        let marker = try fixture.marker(), moved = fixture.remote.appendingPathComponent("moved")
        try bytes.write(to: fixture.final(member))
        try bytes.write(to: fixture.part(member))
        let original = try identity(fixture.final(member))
        let result = try await reconcileOnOneChannel(member, in: fixture, log: log, reading: 2 * bytes.count) {
            try FileManager.default.moveItem(at: marker, to: moved)
        }
        XCTAssertEqual(result[member.id], .conflict)
        assertAbsent(marker)
        XCTAssertEqual(try Data(contentsOf: fixture.final(member)), bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.part(member)), bytes)

        // On a fresh review, the same one-slot connection must also support
        // the verified REMOVE and a final listing after both streams.
        try FileManager.default.moveItem(at: moved, to: marker)
        let beforeRetry = await fixture.service.host.metrics()
        let retried = try await fixture.reconcile([member])
        XCTAssertEqual(retried[member.id], .identical)
        XCTAssertEqual(try identity(fixture.final(member)), original)
        XCTAssertEqual(try Data(contentsOf: fixture.final(member)), bytes)
        assertAbsent(fixture.part(member))
        let metrics = await fixture.service.host.metrics()
        XCTAssertEqual(metrics.connections, 1)
        XCTAssertEqual(metrics.bytesReceived - beforeRetry.bytesReceived, 2 * bytes.count)
        XCTAssertGreaterThan(metrics.foregroundLoans, beforeRetry.foregroundLoans)
    }

    private func reconcileOnOneChannel(_ member: FolderMember, in fixture: Fixture, log: URL, reading bytes: Int,
                                       betweenPasses: @escaping @Sendable () throws -> Void) async throws -> [UUID: FolderPublicationResult] {
        let host = fixture.service.host
        let before = await host.metrics()
        let boundary = LockedList<TransportMetrics>()
        // A speculative channel may be refused during fixture setup. Instead,
        // use the next metadata admission after all expected streams have
        // completed on this private host, before the second listing starts.
        let result = try await ForegroundAdmission.$observer.withValue({ acquired in
            guard !acquired, boundary.values.isEmpty else { return }
            let current = await host.metrics()
            guard current.bytesReceived - before.bytesReceived == bytes else { return }
            boundary.add(current)
            do { try betweenPasses() }
            catch { XCTFail("Unable to change the fixture between observations: \(error)") }
        }) {
            try await fixture.reconcile([member])
        }
        let after = await host.metrics()
        XCTAssertEqual(boundary.values.count, 1)
        let observed = try XCTUnwrap(boundary.values.first)
        XCTAssertGreaterThan(observed.directoryOperations, before.directoryOperations)
        XCTAssertGreaterThan(after.directoryOperations, observed.directoryOperations)
        XCTAssertEqual(after.bytesReceived - before.bytesReceived, bytes)
        XCTAssertEqual(after.connections, 1)
        XCTAssertGreaterThan(after.foregroundLoans, before.foregroundLoans)
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("no more sessions"))
        return result
    }
    #endif

    private func identity(_ url: URL) throws -> ino_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        XCTAssertEqual(info.st_mode & S_IFMT, mode_t(S_IFREG))
        return info.st_ino
    }

    private struct Fixture: Sendable {
        static let date = Date(timeIntervalSince1970: 1_700_000_000)
        let service: FolderSFTPService
        let hosts: MultiHostFileService
        let locations: FolderLocal
        let remote: URL
        let directories: [Data: UUID]

        func member(_ path: String, _ bytes: Data, state: FolderMember.State = .publishing) throws -> FolderMember {
            let size = UInt64(bytes.count)
            let member = FolderMember(path: path, kind: .file, size: size, modifiedAt: Self.date, state: state,
                                      versionSize: size, versionDate: Self.date)
            let url = locations.file(member)
            try bytes.write(to: url, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.modificationDate: Self.date], ofItemAtPath: url.path)
            return member
        }

        func final(_ member: FolderMember) -> URL { remote.appendingPathComponent(member.path) }

        func part(_ member: FolderMember) -> URL {
            final(member).deletingLastPathComponent().appendingPathComponent(UploadRequest.partialName(for: member.id))
        }

        func marker(_ relative: String = "") throws -> URL {
            let id = try XCTUnwrap(directories[Data(relative.utf8)])
            let parent = relative.isEmpty ? remote : remote.appendingPathComponent(relative)
            return parent.appendingPathComponent(UploadRequest.partialName(for: id) + ".folder")
        }

        /// The server decides which spellings match. A simulator can treat case
        /// as significant on a volume where the Mac's own server does not.
        func serverFinds(_ path: String) async throws -> Bool {
            try await service.host.manage(profile: service.job.profile) { sftp in
                do { _ = try await sftp.sendLinkAttributes(at: path).get() }
                catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile { return false }
                return true
            }
        }

        func reconcile(_ members: [FolderMember]) async throws -> [UUID: FolderPublicationResult] {
            try await service.reconcile(members, in: locations, directories: directories)
        }

        func put(_ member: FolderMember, resume: Bool, trace: UploadTrace,
                 progress: @escaping DownloadProgressHandler = { _ in }) async throws -> RemoteEntry {
            let version = TransferSourceVersion(size: try XCTUnwrap(member.size), modifiedAt: member.modifiedAt)
            return try await service.put(final(member).path, from: locations.file(member), id: member.id,
                                         version: version, resume: resume, attempt: trace.attempt) {
                trace.progress.add($0)
                await progress($0)
            }
        }
    }

    private func fixture(folders: [String] = [], port: Int? = nil) async throws -> Fixture {
        let server = try OpenSSHFixture(port: port), stores = try OpenSSHStores(fixture: server)
        let identity = try await stores.identity.generate(name: "Folder recovery")
        try server.authorize(identity.publicKey)
        let profile = try await stores.profile(identity: identity)
        try await stores.trustFixtureHost()
        let keys = await stores.trust.trustedKeys(for: profile)
        let parent = URL(fileURLWithPath: server.files).appendingPathComponent(UUID().uuidString, isDirectory: true)
        let remote = parent.appendingPathComponent("Recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: parent) }
        let job = FolderTransfer(profile: profile, name: remote.lastPathComponent, remotePath: remote.path,
                                 direction: .upload, state: .interrupted, prepared: true, trusted: try XCTUnwrap(keys))
        let locations = FolderLocal(root: try temporaryFolder(), job: job)
        try locations.create()
        let hosts = MultiHostFileService { stores.service() }
        let service = FolderSFTPService(job, hosts)
        addTeardownBlock { await service.finish() }
        try await service.prepare(job)
        var directories = [Data: UUID]()
        for relative in [""] + folders {
            let local = relative.isEmpty ? locations.payload : locations.payload.appendingPathComponent(relative)
            let target = relative.isEmpty ? remote : remote.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let id = UUID()
            try await service.establish(target.path, id: id)
            directories[Data(relative.utf8)] = id
        }
        return Fixture(service: service, hosts: hosts, locations: locations, remote: remote, directories: directories)
    }
}

// Observe the actual upload at the same two checkpoints that the worker journals.
extension FolderUploadRecoveryTests {
    private struct UploadTrace: Sendable {
        let attempt: FolderUploadAttempt
        let phases: LockedList<FolderMember.State>
        let refusals: LockedList<FolderMember.State>
        let closedInodes: LockedList<ino_t>
        let progress = LockedList<DownloadProgress>()

        init(_ part: URL, reviewed: Bool, checkpoint: @escaping @Sendable (FolderMember.State) throws -> Void = { _ in }) {
            let phases = LockedList<FolderMember.State>(), closed = LockedList<ino_t>()
            self.phases = phases
            closedInodes = closed
            let refusals = LockedList<FolderMember.State>()
            self.refusals = refusals
            attempt = FolderUploadAttempt(requiresExclusivePublication: reviewed, rejected: { refusals.add($0) }) { phase in
                phases.add(phase)
                if phase == .publishing { closed.add(try ItemStamp(part).inode) }
                try checkpoint(phase)
            }
        }

        func check(_ outcome: FolderUploadAttempt.Outcome, after expected: [FolderMember.State], completed: Bool = false,
                   file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(phases.values, expected, file: file, line: line)
            XCTAssertEqual(attempt.outcome, outcome, file: file, line: line)
            XCTAssertEqual(progress.values.isEmpty, outcome == .untouched, file: file, line: line)
            XCTAssertEqual(progress.values.filter(\.isComplete).count, completed ? 1 : 0, file: file, line: line)
        }
    }

    /// Use LSTAT so that two links to the same target are still distinguishable.
    private struct ItemStamp: Equatable, Sendable {
        let inode: ino_t
        let links: nlink_t
        let mode: mode_t
        let size: off_t
        let seconds, nanos: Int

        init(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            inode = info.st_ino
            links = info.st_nlink
            mode = info.st_mode
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
        }
    }

    private func assertAbsent(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        var info = stat()
        let result = lstat(url.path, &info), code = errno
        XCTAssertEqual(result, -1, url.lastPathComponent, file: file, line: line)
        if result == -1 { XCTAssertEqual(code, ENOENT, url.lastPathComponent, file: file, line: line) }
    }

    // Vary the flags independently, which the stock OpenSSH fixture cannot do.
    private func attributeFixture() throws -> (FolderUploadPublication, SFTPFileAttributes) {
        let url = try temporaryFolder().appendingPathComponent("staged")
        try Data([1, 2, 3]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Fixture.date], ofItemAtPath: url.path)
        let source = try FolderUploadSource(url: url, version: .init(size: 3, modifiedAt: Fixture.date))
        let attempt = FolderUploadAttempt(requiresExclusivePublication: true) { _ in }
        var file = SFTPFileAttributes(size: 3)
        file.permissions = 0o100644
        file.uidgid = .init(userId: 17, groupId: 23)
        file.accessModificationTime = .init(accessTime: Fixture.date, modificationTime: Fixture.date)
        return (FolderUploadPublication(attempt: attempt, source: source), file)
    }

    func testUploadComparesSharedOptionalFieldsAndRetainsTheFirstNamedObservation() async throws {
        let (publication, full) = try attributeFixture()
        var noOwner = full, noTime = full, minimal = full, readAgain = full
        noOwner.uidgid = nil
        noTime.accessModificationTime = nil
        minimal.uidgid = nil
        minimal.accessModificationTime = nil
        readAgain.accessModificationTime = .init(accessTime: Fixture.date.addingTimeInterval(1), modificationTime: Fixture.date)
        for (handle, named) in [(noOwner, full), (full, noOwner), (noTime, full), (full, noTime),
                                (minimal, full), (full, minimal), (noOwner, noTime), (full, readAgain)] {
            let verified = try await publication.checked(handle: handle, named: named, size: 3)
            try verified.check(named)
        }
        let verified = try await publication.checked(handle: minimal, named: full, size: 3)
        try verified.check(readAgain)
        for weaker in [noOwner, noTime, minimal] {
            XCTAssertThrowsError(try verified.check(weaker)) { error in
                guard case FolderTransferFailure.conflict = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }

    func testUploadRejectsContradictoryMetadataAndRequiresACompleteRegularFile() async throws {
        let (publication, full) = try attributeFixture()
        let verified = try await publication.checked(handle: full, named: full, size: 3)
        var owner = full, group = full, modified = full, mode = full, link = full
        var short = full, unknownLength = full, unknownType = full
        owner.uidgid = .init(userId: 18, groupId: 23)
        group.uidgid = .init(userId: 17, groupId: 24)
        modified.accessModificationTime = .init(accessTime: Fixture.date, modificationTime: Fixture.date.addingTimeInterval(1))
        mode.permissions = 0o100600
        link.permissions = 0o120777
        short.size = 2
        unknownLength.size = nil
        unknownType.permissions = nil
        for changed in [owner, group, modified, mode, link, short, unknownLength, unknownType] {
            for (handle, named) in [(full, changed), (changed, full)] {
                do {
                    _ = try await publication.checked(handle: handle, named: named, size: 3)
                    XCTFail("Conflicting handle and name attributes were accepted")
                } catch FolderTransferFailure.conflict {}
            }
            XCTAssertThrowsError(try verified.check(changed)) { error in
                guard case FolderTransferFailure.conflict = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
        for invalid in [link, short, unknownLength, unknownType] {
            do {
                _ = try await publication.checked(handle: invalid, named: invalid, size: 3)
                XCTFail("Agreement alone cannot prove a regular file of the expected length")
            } catch FolderTransferFailure.conflict {}
        }
    }

    func testPutRefusesExistingPartsWithoutResumingOrRemovingThem() async throws {
        try await checkOccupiedParts(afterProbes: false)
    }

    func testPutUsesExclusiveOpenIfAPartAppearsAfterBothProbes() async throws {
        try await checkOccupiedParts(afterProbes: true)
    }

    func testPutRejectsAShorterPartSubstitutedAfterExclusiveOpen() async throws {
        try await checkSubstitutedPart(symbolic: false)
    }

    func testPutRejectsASymlinkSubstitutedAfterExclusiveOpen() async throws {
        try await checkSubstitutedPart(symbolic: true)
    }

    private func checkSubstitutedPart(symbolic: Bool) async throws {
        let fixture = try await fixture(), files = FileManager.default
        let bytes = SFTPUploadIntegrationTests.pattern(128 * 1024 + 19)
        let parent = fixture.remote.deletingLastPathComponent()
        let before = await fixture.service.host.metrics()
        for reviewed in [false, true] {
            let member = try fixture.member("replaced-\(reviewed)", bytes, state: .started)
            let part = fixture.part(member), moved = parent.appendingPathComponent("moved-\(reviewed)")
            let parked = parent.appendingPathComponent("substitute-\(reviewed)")
            let target = parent.appendingPathComponent("target-\(reviewed)")
            // A following STAT of the symlink sees exactly the expected data,
            // length and modification time. The regular substitute is one byte short.
            let substitute = symbolic ? bytes : Data(bytes.dropLast())
            let dataFile = symbolic ? target : parked
            try substitute.write(to: dataFile)
            try files.setAttributes([.modificationDate: Fixture.date], ofItemAtPath: dataFile.path)
            if symbolic { try files.createSymbolicLink(atPath: parked.path, withDestinationPath: target.path) }
            let replacement = try ItemStamp(parked)
            let linkTarget = symbolic ? try ItemStamp(target) : nil
            let trace = UploadTrace(part, reviewed: reviewed), opened = LockedList<ino_t>()
            let swapped = LockedTestFlag()
            do {
                _ = try await fixture.put(member, resume: false, trace: trace) { update in
                    guard !update.isComplete, update.receivedBytes == 0, swapped.setOnce() else { return }
                    do {
                        let handle = try ItemStamp(part)
                        XCTAssertEqual(handle.size, 0)
                        opened.add(handle.inode)
                        try FileManager.default.moveItem(at: part, to: moved)
                        try FileManager.default.moveItem(at: parked, to: part)
                    } catch { XCTFail("Unable to substitute the open part: \(error)") }
                }
                XCTFail("An open handle does not establish ownership of its old name")
            } catch FolderTransferFailure.conflict, is RemoteUploadError {
                // Require an upload refusal. A transport error or cancellation
                // cannot demonstrate that the changed name was detected.
            }
            XCTAssertTrue(swapped.isSet)
            trace.check(.temporary, after: [.writing])
            assertAbsent(fixture.final(member))
            XCTAssertEqual(opened.values, [try identity(moved)])
            XCTAssertEqual(try Data(contentsOf: moved), bytes)
            XCTAssertEqual(try ItemStamp(part), replacement)
            if let linkTarget {
                XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: part.path), target.path)
                XCTAssertEqual(try ItemStamp(target), linkTarget)
            }
            XCTAssertEqual(try Data(contentsOf: part), substitute)
        }
        let refused = await fixture.service.host.metrics()
        XCTAssertEqual(refused.bytesSent, before.bytesSent)
        // An unchanged part on the same connection still publishes normally.
        let control = try fixture.member("unchanged", bytes, state: .started)
        let trace = UploadTrace(fixture.part(control), reviewed: true)
        let entry = try await fixture.put(control, resume: false, trace: trace)
        trace.check(.publication, after: [.writing, .publishing], completed: true)
        XCTAssertEqual(entry.path, fixture.final(control).path)
        XCTAssertEqual(trace.closedInodes.values, [try identity(fixture.final(control))])
        XCTAssertEqual(try Data(contentsOf: fixture.final(control)), bytes)
        assertAbsent(fixture.part(control))
    }

    func testPutPreservesAReplacementPartWhileTheHardLinkReplyIsInFlight() async throws {
        try await checkHardLinkCleanup(.part)
    }

    func testPutRejectsAFinalSymlinkToTheOriginalFileBeforeCleanup() async throws {
        try await checkHardLinkCleanup(.final)
    }

    func testPutRejectsARedirectedParentEvenWhenBothLinkedNamesStillMatch() async throws {
        try await checkHardLinkCleanup(.parent)
    }

    private enum Replacement { case part, final, parent }

    private func checkHardLinkCleanup(_ replacement: Replacement) async throws {
        let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
        addTeardownBlock { await proxy.stop() }
        let fixture = try await fixture(port: proxy.port), files = FileManager.default
        let bytes = Data([1, 2, 3]), substitute = Data([9])
        let member = try fixture.member("linked", bytes, state: .started)
        let part = fixture.part(member), final = fixture.final(member)
        let moved = fixture.remote.deletingLastPathComponent().appendingPathComponent("moved")
        let trace = UploadTrace(part, reviewed: replacement != .part)
        let before = await fixture.service.host.metrics()
        let done = LockedTestFlag()
        let upload = Task {
            defer { _ = done.setOnce() }
            return try await UploadPublicationGate.$willLink.withValue({ proxy.stallReplies() }) {
                try await fixture.put(member, resume: false, trace: trace)
            }
        }
        defer { proxy.resumeReplies(); upload.cancel() }
        // Only server replies are held. Confirm that OpenSSH has made the
        // second link before changing either name, never racing the request.
        try await waitUntil("the withheld HARDLINK reply and both names", within: .seconds(15)) {
            done.isSet || (proxy.heldReplyBytes > 0 && files.fileExists(atPath: final.path))
        }
        guard !done.isSet else {
            _ = try await upload.value
            return XCTFail("The upload completed before the link reply was released")
        }
        let linked = try ItemStamp(final)
        XCTAssertEqual(try ItemStamp(part), linked)
        XCTAssertEqual(linked.links, 2)
        XCTAssertEqual(trace.closedInodes.values, [linked.inode])
        XCTAssertEqual(try Data(contentsOf: final), bytes)
        switch replacement {
        case .part:
            try files.moveItem(at: part, to: moved)
            try substitute.write(to: part, options: .withoutOverwriting)
        case .final:
            // A following STAT would still describe exactly the original file.
            try files.moveItem(at: final, to: moved)
            try files.createSymbolicLink(atPath: final.path, withDestinationPath: moved.path)
        case .parent:
            try files.moveItem(at: fixture.remote, to: moved)
            try files.createSymbolicLink(atPath: fixture.remote.path, withDestinationPath: moved.path)
        }
        let privateName = try ItemStamp(part), publishedName = try ItemStamp(final)
        let saved = try ItemStamp(moved)
        proxy.resumeReplies()
        try await waitUntil("post-link cleanup to finish", within: .seconds(15)) { done.isSet }
        do {
            _ = try await upload.value
            XCTFail("An uncertain cleanup cannot complete the publication")
        } catch FolderTransferFailure.conflict where replacement != .parent {
        } catch RemoteUploadError.destinationMoved where replacement == .parent {}

        trace.check(.publication, after: [.writing, .publishing])
        XCTAssertFalse(trace.attempt.receivedRefusal)
        XCTAssertTrue(trace.refusals.values.isEmpty)
        let after = await fixture.service.host.metrics()
        XCTAssertEqual(after.bytesSent, before.bytesSent)
        XCTAssertEqual(after.linkedPublishes, before.linkedPublishes)
        XCTAssertEqual(try ItemStamp(part), privateName)
        XCTAssertEqual(try ItemStamp(final), publishedName)
        XCTAssertEqual(try ItemStamp(moved), saved)
        XCTAssertEqual(try Data(contentsOf: part), replacement == .part ? substitute : bytes)
        XCTAssertEqual(try Data(contentsOf: final), bytes)
        if replacement != .parent {
            XCTAssertEqual(saved, linked)
            XCTAssertEqual(try Data(contentsOf: moved), bytes)
        }
        if replacement != .part {
            let symlink = replacement == .parent ? fixture.remote : final
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: symlink.path), moved.path)
        }
    }

    func testPutKeepsAcknowledgedPublicationWhenOnlyFinalProgressExceedsIdleLimit() async throws {
        let fixture = try await fixture(), bytes = Data([1, 2, 3])
        let member = try fixture.member("acknowledged", bytes, state: .started)
        let part = fixture.part(member), final = fixture.final(member)
        let trace = UploadTrace(part, reviewed: true)
        let entered = LockedTestFlag(), expired = LockedTestFlag(), drained = LockedTestFlag()
        let (hold, release) = AsyncStream<Void>.makeStream()
        // An independent waiter keeps the callback suspended even when the
        // transfer's deadline cancels its structured operation.
        let barrier = Task { for await _ in hold {} }
        let host = fixture.service.host
        await host.setTransferTimings(idle: .seconds(2), closeGrace: .seconds(5))
        let before = await host.metrics()
        let upload = Task {
            defer { _ = drained.setOnce() }
            return try await fixture.put(member, resume: false, trace: trace) { update in
                guard update.isComplete else { return }
                XCTAssertFalse(Task.isCancelled)
                XCTAssertTrue(entered.setOnce())
                await withTaskCancellationHandler {
                    await barrier.value
                } onCancel: { _ = expired.setOnce() }
            }
        }
        defer { release.finish(); barrier.cancel(); upload.cancel() }
        try await waitUntil("idle expiry during final progress", within: .seconds(15)) { expired.isSet || drained.isSet }
        XCTAssertTrue(entered.isSet)
        XCTAssertTrue(expired.isSet)
        XCTAssertFalse(drained.isSet)
        XCTAssertEqual(trace.closedInodes.values, [try identity(final)])
        XCTAssertEqual(try Data(contentsOf: final), bytes)
        assertAbsent(part)
        release.finish()
        try await waitUntil("the acknowledged upload to drain", within: .seconds(15)) { drained.isSet }
        let entry = try await upload.value
        XCTAssertEqual(entry.path, final.path)
        XCTAssertEqual(entry.size, member.size)
        trace.check(.publication, after: [.writing, .publishing], completed: true)
        let after = await host.metrics()
        XCTAssertEqual(after.bytesSent - before.bytesSent, bytes.count)
        XCTAssertEqual(after.linkedPublishes - before.linkedPublishes, 1)
        XCTAssertEqual(try Data(contentsOf: final), bytes)
        assertAbsent(part)
    }

    private func checkOccupiedParts(afterProbes: Bool) async throws {
        enum Occupant: CaseIterable { case file, linkedPrefix, linkedWrongHead, symlink, dangling }
        let fixture = try await fixture(), files = FileManager.default
        let bytes = SFTPUploadIntegrationTests.pattern(96 * 1024 + 7)
        var wrongHead = bytes
        wrongHead[0] ^= 1 // A full-length impostor with an identical last 64 KiB.
        let parent = fixture.remote.deletingLastPathComponent()
        for (resume, reviewed) in [(false, false), (true, false), (false, true), (true, true)] {
            for kind in Occupant.allCases {
                let name = "\(kind)-\(resume)-\(reviewed)"
                let member = try fixture.member(name, bytes, state: .started)
                let part = fixture.part(member), candidate = parent.appendingPathComponent("candidate-" + name)
                let other = parent.appendingPathComponent("unrelated-" + name)
                let existing = kind == .linkedWrongHead ? wrongHead : Data(bytes.prefix(65_539))
                if kind != .dangling { try existing.write(to: other) }
                switch kind {
                case .file: try existing.write(to: candidate)
                case .linkedPrefix, .linkedWrongHead: try files.linkItem(at: other, to: candidate)
                case .symlink, .dangling: try files.createSymbolicLink(atPath: candidate.path, withDestinationPath: other.path)
                }
                let planted = try ItemStamp(candidate)
                let unrelated = kind == .dangling ? nil : try ItemStamp(other)
                if !afterProbes { try files.moveItem(at: candidate, to: part) }
                let trace = UploadTrace(part, reviewed: reviewed) { phase in
                    // This runs after both NO_SUCH_FILE replies, before OPEN.
                    if afterProbes, phase == .writing { try FileManager.default.moveItem(at: candidate, to: part) }
                }
                do {
                    _ = try await fixture.put(member, resume: resume, trace: trace)
                    XCTFail("An occupied temporary name was accepted for \(name)")
                } catch let error as RemoteUploadError {
                    XCTAssertEqual(error, afterProbes ? .refused : .destinationExists(part.lastPathComponent), name)
                }
                trace.check(.untouched, after: afterProbes ? [.writing] : [])
                assertAbsent(fixture.final(member))
                XCTAssertEqual(try ItemStamp(part), planted, name)
                if kind == .symlink || kind == .dangling {
                    XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: part.path), other.path, name)
                } else {
                    XCTAssertEqual(try Data(contentsOf: part), existing, name)
                }
                if let unrelated {
                    XCTAssertEqual(try ItemStamp(other), unrelated, name)
                    XCTAssertEqual(try Data(contentsOf: other), existing, name)
                } else { assertAbsent(other) }
            }
        }
    }

    func testPutPreservesACompetingFinalAndRecordsADefiniteRefusal() async throws {
        let fixture = try await fixture(), bytes = Data([1, 2, 3]), competing = Data([3, 2, 1])
        for reviewed in [false, true] {
            let member = try fixture.member("winner-\(reviewed)", bytes, state: .started)
            let part = fixture.part(member), final = fixture.final(member)
            let winner = fixture.remote.appendingPathComponent("competing")
            try competing.write(to: winner, options: .withoutOverwriting)
            let original = try ItemStamp(winner)
            let trace = UploadTrace(part, reviewed: reviewed) { phase in
                if phase == .publishing { try FileManager.default.moveItem(at: winner, to: final) }
            }
            do {
                _ = try await fixture.put(member, resume: false, trace: trace)
                XCTFail("The other writer won publication")
            } catch let error as RemoteUploadError {
                XCTAssertEqual(error, .destinationExists(member.path))
            }
            trace.check(.temporary, after: [.writing, .publishing])
            XCTAssertEqual(try ItemStamp(final), original)
            XCTAssertEqual(try Data(contentsOf: final), competing)
            XCTAssertEqual(trace.closedInodes.values, [try identity(part)])
            XCTAssertEqual(try Data(contentsOf: part), bytes)
        }
    }

    func testReviewedPutStopsOnHardLinkRefusalAndCanRetryAfterAnotherReview() async throws {
        let fixture = try await fixture(), bytes = Data([1, 2, 3])
        let member = try fixture.member("reviewed", bytes, state: .writing)
        let part = fixture.part(member), final = fixture.final(member)
        try Data(bytes.prefix(2)).write(to: part)
        let reviewed = try await fixture.reconcile([member])
        XCTAssertEqual(reviewed[member.id], .absent)
        assertAbsent(part)
        assertAbsent(final)

        // The normal server advertises HARDLINK. Refuse it after CLOSE while
        // leaving lookup available, so the final name is still provably free.
        let directory = fixture.remote.path
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
        let denied = UploadTrace(part, reviewed: true) { phase in
            if phase == .publishing {
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
            }
        }
        do {
            _ = try await fixture.put(member, resume: false, trace: denied)
            XCTFail("A reviewed resend cannot fall back to RENAME")
        } catch FolderTransferFailure.exclusivePublication {}
        denied.check(.temporary, after: [.writing, .publishing])
        assertAbsent(final)
        XCTAssertEqual(denied.closedInodes.values, [try identity(part)])
        XCTAssertEqual(try Data(contentsOf: part), bytes)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
        let checkedAgain = try await fixture.reconcile([member])
        XCTAssertEqual(checkedAgain[member.id], .absent)
        assertAbsent(part)
        let retry = UploadTrace(part, reviewed: true)
        let entry = try await fixture.put(member, resume: true, trace: retry)
        retry.check(.publication, after: [.writing, .publishing], completed: true)
        XCTAssertEqual(entry.path, final.path)
        XCTAssertEqual(entry.size, member.size)
        XCTAssertEqual(retry.closedInodes.values, [try identity(final)])
        XCTAssertEqual(try Data(contentsOf: final), bytes)
        assertAbsent(part)
    }

    func testNoPublicationIntentWhileAnExclusiveWriterHoldsTheGate() async throws {
        let fixture = try await fixture(), bytes = Data([1, 2, 3])
        let member = try fixture.member("waiting", bytes, state: .started)
        let part = fixture.part(member), final = fixture.final(member)
        let trace = UploadTrace(part, reviewed: false)
        let host = fixture.service.host, profile = fixture.service.job.profile
        let source = try FolderUploadSource(url: fixture.locations.file(member),
                                            version: .init(size: 3, modifiedAt: Fixture.date))
        let request = UploadRequest(directory: fixture.remote.path, name: member.path, conflict: .fail,
                                    partialName: UploadRequest.partialName(for: member.id), resumeVersion: nil, limit: 3)
        let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
        let gate = try XCTUnwrap(batch.publication)
        let publication = FolderUploadPublication(attempt: trace.attempt, source: source)
        do {
            try await gate.perform(exclusive: true) { _ in
                let task = Task {
                    try await host.uploadFile(profile: profile, request: request, source: source, batch: batch,
                                              folderUpload: publication, started: { _, _ in },
                                              progress: { trace.progress.add($0) })
                }
                do { try await waitUntil(within: .seconds(10)) { await gate.waiterCount == 1 } }
                catch { task.cancel(); _ = await task.result; throw error }
                XCTAssertEqual(trace.phases.values, [.writing])
                XCTAssertEqual(trace.attempt.outcome, .temporary)
                XCTAssertEqual(try Data(contentsOf: part), bytes)
                XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
                task.cancel()
                do { _ = try await task.value; XCTFail("An ungranted writer published") }
                catch is CancellationError {}
            }
        } catch {
            await host.endSnapshotBatch(batch)
            throw error
        }
        await host.endSnapshotBatch(batch)
        trace.check(.temporary, after: [.writing])
        XCTAssertEqual(try Data(contentsOf: part), bytes)
        assertAbsent(final)
    }

    func testPutThatWaitedForAPeerChecksItsNamesAgainBeforeTheFinalIntent() async throws {
        for change in [Replacement.final, .part, .parent] {
            let fixture = try await fixture(), files = FileManager.default
            let bytes = Data([1, 2, 3]), other = Data([9])
            let member = try fixture.member("waited", bytes, state: .started)
            let part = fixture.part(member), final = fixture.final(member)
            let moved = fixture.remote.deletingLastPathComponent().appendingPathComponent("moved")
            let trace = UploadTrace(part, reviewed: false)
            let host = fixture.service.host, profile = fixture.service.job.profile
            let source = try FolderUploadSource(url: fixture.locations.file(member),
                                                version: .init(size: 3, modifiedAt: Fixture.date))
            let request = UploadRequest(directory: fixture.remote.path, name: member.path, conflict: .fail,
                                        partialName: UploadRequest.partialName(for: member.id), resumeVersion: nil, limit: 3)
            let batch = SnapshotTransferBatch(overlappingTransfers: true, waitForChannelClose: true)
            let gate = try XCTUnwrap(batch.publication), occupied = ListingGate(), release = ListingGate()
            let peer = Task {
                try await gate.perform(exclusive: true) { _ in
                    await occupied.open()
                    await release.wait()
                }
            }
            await occupied.wait()
            let upload = Task {
                try await host.uploadFile(profile: profile, request: request, source: source, batch: batch,
                                          folderUpload: FolderUploadPublication(attempt: trace.attempt, source: source),
                                          started: { _, _ in }, progress: { trace.progress.add($0) })
            }
            do {
                // The checks sent with CLOSE have passed. Change what they saw.
                try await waitUntil("the upload to wait for its peer", within: .seconds(10)) { await gate.waiterCount == 1 }
                switch change {
                case .final: try other.write(to: final, options: .withoutOverwriting)
                case .part:
                    try files.moveItem(at: part, to: moved)
                    try other.write(to: part, options: .withoutOverwriting)
                case .parent:
                    try files.moveItem(at: fixture.remote, to: moved)
                    try files.createSymbolicLink(atPath: fixture.remote.path, withDestinationPath: moved.path)
                }
            } catch {
                upload.cancel()
                await release.open()
                _ = await upload.result
                await host.endSnapshotBatch(batch)
                throw error
            }
            await release.open()
            let result = await upload.result
            await host.endSnapshotBatch(batch)
            try await peer.value
            do {
                _ = try result.get()
                XCTFail("Checks from before the wait allowed publication: \(change)")
            } catch RemoteUploadError.destinationExists(let name) where change == .final {
                XCTAssertEqual(name, member.path)
            } catch FolderTransferFailure.conflict where change == .part {
            } catch RemoteUploadError.destinationMoved where change == .parent {}
            // Without a new look, the final intent would already be saved.
            trace.check(.temporary, after: [.writing])
            XCTAssertTrue(trace.refusals.values.isEmpty)
            XCTAssertEqual(try Data(contentsOf: part), change == .part ? other : bytes)
            if change == .part { XCTAssertEqual(try Data(contentsOf: moved), bytes) }
            if change == .final { XCTAssertEqual(try Data(contentsOf: final), other) } else { assertAbsent(final) }
        }
    }

    func testDirectPublicationChecksBothNamesBeforeGrantingReview() async throws {
        try await checkPrivatePreflight(fixture(), fallback: false)
    }

    #if os(macOS)
    func testFallbackChecksBothNamesBeforeRearmingReview() async throws {
        try await checkPrivatePreflight(fixture(denying: "hardlink"), fallback: true)
    }
    #endif

    private func checkPrivatePreflight(_ fixture: Fixture, fallback: Bool) async throws {
        let member = try fixture.member("recheck", Data([1, 2, 3]), state: .started)
        let part = fixture.part(member), original = part.appendingPathExtension("previous")
        let once = LockedTestFlag()
        let trace = UploadTrace(part, reviewed: false)
        do {
            _ = try await UploadPublicationGate.$willCheckNames.withValue({
                if fallback && once.setOnce() { return }
                // An earlier HARDLINK has already been refused before a
                // fallback check. The first attempt is still private too.
                XCTAssertEqual(trace.attempt.outcome, .temporary)
                XCTAssertEqual(trace.phases.values, fallback ? [.writing, .publishing] : [.writing])
                XCTAssertEqual(trace.refusals.values, fallback ? [.writing] : [])
                try FileManager.default.moveItem(at: part, to: original)
                try Data([7]).write(to: part, options: .withoutOverwriting)
            }) {
                try await fixture.put(member, resume: false, trace: trace)
            }
            XCTFail("A persistent substitution cannot be published")
        } catch FolderTransferFailure.conflict {}
        trace.check(.temporary, after: fallback ? [.writing, .publishing] : [.writing])
        XCTAssertEqual(try Data(contentsOf: part), Data([7]))
        XCTAssertEqual(try Data(contentsOf: original), Data([1, 2, 3]))
        assertAbsent(fixture.final(member))
    }

    func testWaitingForFinalNameProbesKeepsTheUploadPrivate() async throws {
        let proxy = try await ReplyStallingProxy.start(target: OpenSSHFixture().port)
        addTeardownBlock { await proxy.stop() }
        let fixture = try await fixture(port: proxy.port)
        let bytes = Data([7, 8, 9])
        let member = try fixture.member("occupied", bytes, state: .started)
        let part = fixture.part(member), final = fixture.final(member)
        let trace = UploadTrace(part, reviewed: false), reached = LockedTestFlag()
        let task = Task {
            try await UploadPublicationGate.$willCheckNames.withValue({
                try bytes.write(to: final, options: .withoutOverwriting)
                proxy.stallReplies()
                _ = reached.setOnce()
            }) {
                try await fixture.put(member, resume: false, trace: trace)
            }
        }
        defer { proxy.resumeReplies(); task.cancel() }
        try await waitUntil(within: .seconds(15)) { reached.isSet && proxy.heldReplyBytes > 0 }
        XCTAssertEqual(trace.phases.values, [.writing])
        XCTAssertEqual(trace.attempt.outcome, .temporary)
        let other = try ItemStamp(final)
        proxy.resumeReplies()
        do {
            _ = try await task.value
            XCTFail("A pre-existing final cannot be published")
        } catch let error as RemoteUploadError {
            XCTAssertEqual(error, .destinationExists(member.path))
        }
        trace.check(.temporary, after: [.writing])
        XCTAssertEqual(try ItemStamp(final), other)
        XCTAssertEqual(try Data(contentsOf: part), bytes)
    }

    func testPutRechecksTheStagedInodeAfterThePublicationCheckpoint() async throws {
        let fixture = try await fixture()
        for bytes in [Data(), Data([1, 2, 3])] {
            let member = try fixture.member("source-\(bytes.count)", bytes, state: .started)
            let source = fixture.locations.file(member), part = fixture.part(member)
            let moved = source.appendingPathExtension("original")
            let replacement = Data(bytes.reversed())
            let trace = UploadTrace(part, reviewed: true) { phase in
                guard phase == .publishing else { return }
                // Keep the old inode allocated. Even the empty replacement
                // has the same journal version and different file identity.
                try FileManager.default.moveItem(at: source, to: moved)
                try replacement.write(to: source, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.modificationDate: Fixture.date], ofItemAtPath: source.path)
            }
            do {
                _ = try await fixture.put(member, resume: false, trace: trace)
                XCTFail("A replacement staged file cannot authorise publication")
            } catch RemoteUploadError.sourceChanged {}
            trace.check(.temporary, after: [.writing, .publishing])
            XCTAssertNotEqual(try identity(source), try identity(moved))
            XCTAssertEqual(try Data(contentsOf: source), replacement)
            XCTAssertEqual(try Data(contentsOf: moved), bytes)
            XCTAssertEqual(trace.closedInodes.values, [try identity(part)])
            XCTAssertEqual(try Data(contentsOf: part), bytes)
            assertAbsent(fixture.final(member))
        }
    }

    #if os(macOS)
    private func fixture(denying requests: String) async throws -> Fixture {
        let (port, _) = try await startLimitedSSHD(sessions: 2, options: [
            "ForceCommand=/usr/libexec/sftp-server -P " + requests
        ])
        return try await fixture(port: port)
    }

    /// The server logs each request before it replies.
    private func startLoggingSSHD(options: String = "") async throws -> (port: Int, log: URL) {
        let root = try OpenSSHFixture().directory
        let log = URL(fileURLWithPath: root).appendingPathComponent("requests-" + UUID().uuidString)
        let quoted = "'" + log.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let (port, _) = try await startLimitedSSHD(sessions: 2, options: [
            "ForceCommand=/usr/libexec/sftp-server \(options) -e -l DEBUG3 2>>" + quoted
        ])
        return (port, log)
    }

    func testPutLooksAtItsNamesOnceBetweenTheWriteAndTheHardLink() async throws {
        let (port, log) = try await startLoggingSSHD()
        let fixture = try await fixture(port: port), bytes = Data([1, 2, 3])
        var logged = 0, requests = [String: Int]()
        // The first file also opens the channel, so count only the second.
        for name in ["first", "second"] {
            let member = try fixture.member(name, bytes, state: .started)
            let trace = UploadTrace(fixture.part(member), reviewed: false)
            _ = try await fixture.put(member, resume: false, trace: trace)
            trace.check(.publication, after: [.writing, .publishing], completed: true)
            XCTAssertEqual(try Data(contentsOf: fixture.final(member)), bytes)
            let lines = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)
            requests = [:]
            for line in lines.dropFirst(logged) {
                // Such as "request 7: lstat". Its reply is "request 7: sent status 0".
                guard let range = line.range(of: "request [0-9]+: [a-z-]+", options: .regularExpression),
                      let kind = line[range].split(separator: " ").last, kind != "sent" else { continue }
                requests[String(kind), default: 0] += 1
            }
            logged = lines.count
        }
        // Look at the folder and both names before OPEN, with CLOSE and before REMOVE.
        XCTAssertEqual(requests, ["realpath": 3, "stat": 1, "lstat": 6, "open": 1, "write": 1, "fsetstat": 1,
                                  "fstat": 1, "close": 1, "hardlink": 1, "remove": 1])
    }

    func testPutAsksAboutTheFinalNameWithoutWaitingForItsClose() async throws {
        let (port, log) = try await startLoggingSSHD()
        let proxy = try await ReplyStallingProxy.start(target: port)
        addTeardownBlock { await proxy.stop() }
        let fixture = try await fixture(port: proxy.port), bytes = Data([1, 2, 3])
        let member = try fixture.member("asked", bytes, state: .started)
        let part = fixture.part(member), final = fixture.final(member)
        let trace = UploadTrace(part, reviewed: false), done = LockedTestFlag()
        let upload = Task {
            defer { _ = done.setOnce() }
            return try await fixture.put(member, resume: false, trace: trace) { update in
                // Every WRITE is answered. Hold all the replies after it.
                if !update.isComplete, update.receivedBytes == 3 { proxy.stallReplies() }
            }
        }
        defer { proxy.resumeReplies(); upload.cancel() }
        let look = "lstat name \"\(final.path)\""
        // The first look came before OPEN.
        try await waitUntil("a second look at the final name beside the unanswered CLOSE", within: .seconds(15)) {
            let lines = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)
            return done.isSet || lines.filter { $0.contains(look) }.count == 2
        }
        XCTAssertFalse(done.isSet)
        XCTAssertEqual(trace.phases.values, [.writing])
        XCTAssertEqual(trace.attempt.outcome, .temporary)
        assertAbsent(final)
        proxy.resumeReplies()
        let entry = try await upload.value
        XCTAssertEqual(entry.path, final.path)
        trace.check(.publication, after: [.writing, .publishing], completed: true)
        XCTAssertEqual(try Data(contentsOf: final), bytes)
        assertAbsent(part)
    }

    func testPutFallbackNeverRequestsRenameOverADanglingFinalWithoutReadlink() async throws {
        let (port, log) = try await startLoggingSSHD(options: "-P hardlink,readlink")
        let fixture = try await fixture(port: port), bytes = Data([3, 4, 5])
        let member = try fixture.member("occupied", bytes, state: .started)
        let part = fixture.part(member), final = fixture.final(member)
        let missing = fixture.remote.appendingPathComponent("missing")
        let parked = fixture.remote.appendingPathComponent("parked")
        try FileManager.default.createSymbolicLink(atPath: parked.path, withDestinationPath: missing.path)
        let original = try ItemStamp(parked), opened = LockedList<ino_t>()
        let trace = UploadTrace(part, reviewed: false), planted = LockedTestFlag()
        do {
            _ = try await fixture.put(member, resume: false, trace: trace) { update in
                guard !update.isComplete, update.receivedBytes == 0, planted.setOnce() else { return }
                do {
                    opened.add(try ItemStamp(part).inode)
                    try FileManager.default.moveItem(at: parked, to: final)
                } catch { XCTFail("Unable to install the dangling final: \(error)") }
            }
            XCTFail("The final name was already occupied before CLOSE")
        } catch let error as RemoteUploadError {
            XCTAssertEqual(error, .destinationExists(member.path))
        }
        XCTAssertTrue(planted.isSet)
        XCTAssertEqual(trace.attempt.outcome, .temporary)
        XCTAssertFalse(trace.progress.values.contains(where: \.isComplete))
        XCTAssertEqual(opened.values, [try identity(part)])
        XCTAssertEqual(try Data(contentsOf: part), bytes)
        XCTAssertEqual(try ItemStamp(final), original)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: final.path), missing.path)
        assertAbsent(missing)

        // OpenSSH may reject RENAME even if the client wrongly sends it.
        // Prove this log sees real rename requests using a free-name control.
        let free = try fixture.member("free", bytes, state: .started)
        let sent = UploadTrace(fixture.part(free), reviewed: false)
        let entry = try await fixture.put(free, resume: false, trace: sent)
        XCTAssertEqual(entry.path, fixture.final(free).path)
        XCTAssertEqual(try Data(contentsOf: fixture.final(free)), bytes)
        let requests = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)
        func renamed(to path: String) -> Bool {
            requests.contains { $0.contains("rename") && $0.contains(path) }
        }
        XCTAssertTrue(renamed(to: entry.path), "The server must log the control RENAME and its destination")
        XCTAssertFalse(renamed(to: final.path), "A dangling link still occupies its name")
    }

    func testPutRequiresDefiniteAbsenceAndAnAcknowledgedExclusiveOpen() async throws {
        for request in ["lstat", "open"] {
            let fixture = try await fixture(denying: request)
            let member = try fixture.member("denied-" + request, Data([1]), state: .started)
            let trace = UploadTrace(fixture.part(member), reviewed: false)
            do {
                _ = try await fixture.put(member, resume: false, trace: trace)
                XCTFail("OpenSSH denied \(request)")
            } catch RemoteFileError.permissionDenied {}
            trace.check(.untouched, after: request == "lstat" ? [] : [.writing])
            assertAbsent(fixture.final(member))
            assertAbsent(fixture.part(member))
        }
    }

    func testPutRequiresAcknowledgedWritesAndCloseBeforePublication() async throws {
        for request in ["write", "close"] {
            let fixture = try await fixture(denying: request), bytes = Data([1, 2, 3])
            let member = try fixture.member("denied-" + request, bytes, state: .started)
            let part = fixture.part(member)
            let trace = UploadTrace(part, reviewed: false)
            do {
                _ = try await fixture.put(member, resume: false, trace: trace)
                XCTFail("OpenSSH denied \(request)")
            } catch RemoteFileError.permissionDenied {}
            trace.check(.temporary, after: [.writing])
            XCTAssertTrue(trace.attempt.receivedRefusal)
            XCTAssertEqual(trace.refusals.values, [.writing])
            XCTAssertEqual(try Data(contentsOf: part), request == "write" ? Data() : bytes)
            XCTAssertEqual(try ItemStamp(part).links, 1)
            assertAbsent(fixture.final(member))
        }
    }

    func testPutRequiresHandleEvidenceEvenWhenTheNamedFileIsComplete() async throws {
        let fixture = try await fixture(denying: "fstat"), bytes = Data([1, 2, 3])
        let member = try fixture.member("denied-fstat", bytes, state: .started)
        let part = fixture.part(member)
        let trace = UploadTrace(part, reviewed: false)
        do {
            _ = try await fixture.put(member, resume: false, trace: trace)
            XCTFail("A matching LSTAT cannot replace a refused FSTAT of the write handle")
        } catch RemoteFileError.permissionDenied {}
        trace.check(.temporary, after: [.writing])
        XCTAssertEqual(try Data(contentsOf: part), bytes)
        assertAbsent(fixture.final(member))
    }

    func testPutCanRenameOnlyAnOrdinaryUploadWhenOpenSSHDeniesHardLink() async throws {
        let fixture = try await fixture(denying: "hardlink"), bytes = Data([1, 2, 3])
        let host = fixture.service.host
        let advertised = try await host.manage(profile: fixture.service.job.profile) {
            $0.supportsExtension("hardlink@openssh.com", version: "1")
        }
        let before = await host.metrics()
        let ordinary = try fixture.member("ordinary", bytes, state: .started)
        let sent = UploadTrace(fixture.part(ordinary), reviewed: false)
        let result = try await fixture.put(ordinary, resume: false, trace: sent)
        sent.check(.publication, after: [.writing, .publishing, .publishing], completed: true)
        XCTAssertEqual(sent.refusals.values, [.writing])
        XCTAssertEqual(result.path, fixture.final(ordinary).path)
        XCTAssertEqual(sent.closedInodes.values, Array(repeating: try identity(fixture.final(ordinary)), count: 2))
        XCTAssertEqual(try Data(contentsOf: fixture.final(ordinary)), bytes)
        assertAbsent(fixture.part(ordinary))
        let after = await host.metrics()
        XCTAssertEqual(after.bytesSent - before.bytesSent, bytes.count)
        XCTAssertEqual(after.linkedPublishes, before.linkedPublishes)

        let reviewed = try fixture.member("reviewed", bytes, state: .started)
        let part = fixture.part(reviewed)
        let denied = UploadTrace(part, reviewed: true)
        do {
            _ = try await fixture.put(reviewed, resume: false, trace: denied)
            XCTFail("RENAME is available but unsafe for reviewed uploads")
        } catch FolderTransferFailure.exclusivePublication {}
        assertAbsent(fixture.final(reviewed))
        if advertised {
            denied.check(.temporary, after: [.writing, .publishing])
            XCTAssertEqual(denied.closedInodes.values, [try identity(part)])
            XCTAssertEqual(try Data(contentsOf: part), bytes)
        } else {
            denied.check(.untouched, after: [])
            assertAbsent(part)
        }
    }

    func testFallbackDoesNotCreditAFileChangedWhileSavingTheFinalIntent() async throws {
        let fixture = try await fixture(denying: "hardlink"), bytes = Data([1, 2, 3])
        let member = try fixture.member("changed", bytes, state: .started)
        let part = fixture.part(member), original = part.appendingPathExtension("previous")
        let first = LockedTestFlag()
        let trace = UploadTrace(part, reviewed: false) { phase in
            guard phase == .publishing, !first.setOnce() else { return }
            // A concurrent writer replaces the temporary file while the
            // fallback's checkpoint is committing, after its last probe.
            try FileManager.default.moveItem(at: part, to: original)
            try Data([4]).write(to: part, options: .withoutOverwriting)
        }

        do {
            _ = try await fixture.put(member, resume: false, trace: trace)
            XCTFail("RENAME alone cannot confirm that the expected file landed")
        } catch FolderTransferFailure.conflict {}
        trace.check(.publication, after: [.writing, .publishing, .publishing])
        XCTAssertEqual(trace.refusals.values, [.writing])
        XCTAssertFalse(trace.attempt.receivedRefusal)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.final(member)), Data([4]))
        assertAbsent(part)
    }

    func testPutRecordsDeniedRenameAsATemporaryFileOnly() async throws {
        let fixture = try await fixture(denying: "hardlink,rename"), bytes = Data([9, 8, 7])
        let member = try fixture.member("denied-final", bytes, state: .started)
        let part = fixture.part(member)
        let trace = UploadTrace(part, reviewed: false)
        do {
            _ = try await fixture.put(member, resume: false, trace: trace)
            XCTFail("Neither HARDLINK nor RENAME was permitted")
        } catch RemoteFileError.permissionDenied {}
        trace.check(.temporary, after: [.writing, .publishing, .publishing])
        XCTAssertEqual(trace.refusals.values, [.writing, .writing])
        XCTAssertEqual(trace.closedInodes.values, Array(repeating: try identity(part), count: 2))
        XCTAssertEqual(try Data(contentsOf: part), bytes)
        assertAbsent(fixture.final(member))
    }

    func testPutRetainsPublicationWhenOpenSSHDeniesRemoveAfterHardLink() async throws {
        let fixture = try await fixture(denying: "remove"), bytes = Data([9, 8, 7])
        for reviewed in [false, true] {
            let member = try fixture.member("denied-cleanup-\(reviewed)", bytes, state: .started)
            let part = fixture.part(member), final = fixture.final(member)
            let trace = UploadTrace(part, reviewed: reviewed)
            do {
                _ = try await fixture.put(member, resume: false, trace: trace)
                XCTFail("The link succeeded but the temporary name is still present")
            } catch RemoteFileError.permissionDenied {}
            trace.check(.publication, after: [.writing, .publishing])
            XCTAssertEqual(trace.closedInodes.values, [try identity(part)])
            XCTAssertEqual(try ItemStamp(part), try ItemStamp(final))
            XCTAssertEqual(try ItemStamp(final).links, 2)
            XCTAssertEqual(try Data(contentsOf: final), bytes)
            XCTAssertEqual(try Data(contentsOf: part), bytes)
        }
    }
    #endif
}

// Review a whole cohort, as after a folder upload that stopped with many files in doubt.
extension FolderUploadRecoveryTests {
    private enum State: CaseIterable { case final, part, both, absent }

    /// Small files in every state. Returns what a review must report for each.
    private func cohort(_ count: Int, in fixture: Fixture, states: [State] = State.allCases,
                        bytes: Int = 3) throws -> (members: [FolderMember], expected: [UUID: FolderPublicationResult]) {
        var members = [FolderMember](), expected = [UUID: FolderPublicationResult]()
        for index in 0..<count {
            let state = states[index % states.count], data = Data(repeating: UInt8(index), count: bytes)
            let member = try fixture.member("file \(index)", data)
            if state == .final || state == .both { try data.write(to: fixture.final(member)) }
            if state == .part || state == .both { try data.write(to: fixture.part(member)) }
            members.append(member)
            expected[member.id] = state == .final || state == .both ? .identical : .absent
        }
        return (members, expected)
    }

    private func parts(_ members: [FolderMember], in fixture: Fixture) -> Set<UUID> {
        Set(members.filter { FileManager.default.fileExists(atPath: fixture.part($0).path) }.map(\.id))
    }

    func testReviewReadsAndRemovesEveryNameOnOneFileChannel() async throws {
        let fixture = try await fixture(), (members, expected) = try cohort(40, in: fixture)
        let before = await fixture.service.host.metrics()
        let result = try await fixture.reconcile(members)
        let after = await fixture.service.host.metrics()
        XCTAssertEqual(result, expected)
        XCTAssertEqual(parts(members, in: fixture), [])
        XCTAssertEqual(after.sftpChannels - before.sftpChannels, 1)
        XCTAssertEqual(after.connections, 1)
    }

    private func files(_ sizes: [UInt64]) -> [FolderMember] {
        sizes.enumerated().map { FolderMember(path: "\($0.offset)", kind: .file, size: $0.element) }
    }

    func testReviewWindowFollowsTheTimeOfWholeChecks() {
        let many = files(Array(repeating: 0, count: 160))[...]
        var window = FolderReviewWindow(removing: false)
        XCTAssertEqual(window.next(many).count, 1)
        window.finished(files: 0, checks: 0, bytes: 0, in: .zero)
        XCTAssertEqual(window.width, 1, "Checks cut short prove nothing")
        for width in [2, 4, 8, 16, 16] {
            window.finished(files: window.width, checks: window.width, bytes: 0, in: .milliseconds(300))
            XCTAssertEqual(window.next(many).count, width)
        }
        window.finished(files: 1, checks: 1, bytes: 0, in: .milliseconds(1))
        XCTAssertEqual(window.width, 16, "A short last group is no reason to narrow")
        // 16 together that took as long as 16 in turn.
        window.finished(files: 16, checks: 16, bytes: 0, in: .seconds(16))
        XCTAssertEqual(window.width, 8)
        window.finished(files: 8, checks: 8, bytes: 0, in: .seconds(8))
        XCTAssertEqual(window.width, 8)
        window.finished(files: 1, checks: 1, bytes: 0, in: .seconds(11))
        XCTAssertEqual(window.width, 1)

        window = FolderReviewWindow(removing: false)
        for _ in 0..<5 { window.finished(files: window.width, checks: window.width, bytes: 0, in: .zero) }
        window.refused(16)
        window.finished(files: 8, checks: 8, bytes: 0, in: .zero)
        XCTAssertEqual(window.width, 8, "A server that refused more must not be asked again")

        // The five seconds a cancelled REMOVE has to settle must cover them all.
        window = FolderReviewWindow(removing: true)
        for _ in 0..<4 { window.finished(files: window.width, checks: window.width, bytes: 0, in: .milliseconds(500) * window.width) }
        XCTAssertEqual(window.width, 4)
    }

    func testReviewWindowEarnsItsBytesAndReadsALargerFileAlone() {
        var window = FolderReviewWindow(removing: false)
        func widen() { for _ in 0..<5 { window.finished(files: window.width, checks: window.width, bytes: 0, in: .zero) } }
        widen()
        func together(_ sizes: [UInt64]) -> Int { window.next(files(sizes)[...]).count }
        let start: UInt64 = 64 << 10, most: UInt64 = 1 << 20
        XCTAssertEqual(together([start - 1, 1, 0, 1]), 3)
        XCTAssertEqual(together([start + 1, 0]), 1)
        XCTAssertEqual(together([0, start + 1]), 1)
        window.finished(files: 16, checks: 16, bytes: start / 2 - 1, in: .seconds(1))
        XCTAssertEqual(together([start, 1]), 1, "Fewer bytes than half prove nothing about more")
        for _ in 0..<6 {
            window.finished(files: 16, checks: 16, bytes: most, in: .seconds(1))
        }
        XCTAssertEqual(together([most, 1]), 1)
        XCTAssertEqual(together([most - 1, 1, 1]), 2)
        window.finished(files: 16, checks: 16, bytes: most, in: .seconds(11))
        widen()
        XCTAssertEqual(together([most / 2, 1]), 1)
        XCTAssertEqual(together([most / 2 - 1, 1, 1]), 2)
    }

    /// The longest that any file waits on a server, or a route, that handles
    /// one file at a time and takes `cost` for each.
    private func longestWait(_ sizes: [UInt64], cost: (_ index: Int, _ size: UInt64) -> Duration) -> Duration {
        var window = FolderReviewWindow(removing: false), waiting = files(sizes)[...], index = 0, longest = Duration.zero
        while !waiting.isEmpty {
            let group = window.next(waiting)
            waiting = waiting.dropFirst(group.count)
            var elapsed = Duration.zero, bytes: UInt64 = 0
            for file in group {
                elapsed += cost(index, file.size ?? 0)
                bytes += file.size ?? 0
                index += 1
            }
            longest = max(longest, elapsed)
            window.finished(files: group.count, checks: group.count, bytes: bytes, in: elapsed)
        }
        return longest
    }

    func testReviewWindowKeepsEveryFileFarFromTheIdleLimit() {
        // A fast route limited to 16 KiB a second.
        func throttled(_ index: Int, _ size: UInt64) -> Duration { .milliseconds(5) + .seconds(1) * Double(size) / 16384 }
        for small in [1, 2, 3, 31, 63, 96] {
            let sizes = Array(repeating: UInt64(3), count: small) + Array(repeating: UInt64(32 << 10), count: 32)
            XCTAssertLessThan(longestWait(sizes, cost: throttled), .seconds(25), "After \(small) small files")
        }
        // Only the first files open quickly.
        for quick in 1...3 {
            let wait = longestWait(Array(repeating: 3, count: 33)) { index, _ in index < quick ? .milliseconds(5) : .seconds(2) }
            XCTAssertLessThan(wait, .seconds(25), "After \(quick) quick files")
        }
        // The widest group can be the first to meet a server that has turned slow.
        for quick in [31, 32, 63, 96] {
            let wait = longestWait(Array(repeating: 3, count: quick + 64)) { index, _ in index < quick ? .milliseconds(5) : .seconds(2) }
            XCTAssertLessThan(wait, .seconds(35), "After \(quick) quick files")
        }
    }

    #if os(macOS)
    /// Leaves this process room for only a few more descriptors. Those already
    /// open stay open, whatever their number.
    private func withSpareDescriptors<T>(_ spare: Int, _ body: () async throws -> T) async throws -> T {
        var original = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &original), 0)
        var limits = original, free = 0, limit: Int32 = 0
        while free < spare || fcntl(limit, F_GETFD) != -1 {
            if fcntl(limit, F_GETFD) == -1 { free += 1 }
            limit += 1
        }
        limits.rlim_cur = rlim_t(limit)
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &limits), 0)
        defer { XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &original), 0) }
        return try await body()
    }

    func testReviewUsesFewerFilesWhenThisDeviceHasFewDescriptorsLeft() async throws {
        let fixture = try await fixture(), (members, expected) = try cohort(60, in: fixture, states: [.both])
        let result = try await withSpareDescriptors(7) { try await fixture.reconcile(members) }
        XCTAssertEqual(result, expected)
        XCTAssertEqual(parts(members, in: fixture), [])
    }

    func testNoDescriptorsLeftStopsTheReviewWithoutAConflict() async throws {
        let fixture = try await fixture(), (members, expected) = try cohort(3, in: fixture, states: [.both])
        do {
            _ = try await withSpareDescriptors(0) { try await fixture.reconcile(members) }
            XCTFail("A file that could not be opened here was compared")
        } catch let error as POSIXError { XCTAssertEqual(error.code, .EMFILE) }
        XCTAssertEqual(parts(members, in: fixture).count, members.count)
        let retried = try await fixture.reconcile(members)
        XCTAssertEqual(retried, expected)
    }

    private func checkReview(sessions: Int) async throws {
        let (port, _) = try await startLimitedSSHD(sessions: sessions)
        let fixture = try await fixture(port: port), (members, expected) = try cohort(24, in: fixture)
        let result = try await fixture.reconcile(members)
        XCTAssertEqual(result, expected)
        XCTAssertEqual(parts(members, in: fixture), [])
        // The channel must also serve the uploads that follow a review.
        let member = try XCTUnwrap(members.last), trace = UploadTrace(fixture.part(member), reviewed: true)
        XCTAssertEqual(expected[member.id], .absent)
        _ = try await fixture.put(member, resume: false, trace: trace)
        trace.check(.publication, after: [.writing, .publishing], completed: true)
        let connections = await fixture.service.host.metrics().connections
        XCTAssertEqual(connections, 1)
    }

    func testReviewOfManyFilesOnAServerWithOneChannel() async throws { try await checkReview(sessions: 1) }
    func testReviewOfManyFilesOnAServerWithTwoChannels() async throws { try await checkReview(sessions: 2) }

    /// An SFTP server that takes one request at a time, in order, and records each as it does.
    private struct SerialServer {
        enum Kind: UInt8 { case open = 3, close = 4, read = 5, opendir = 11, remove = 13 }
        let port: Int, directory: URL
        private var log: URL { directory.appendingPathComponent("requests") }
        var paused: Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent("paused").path) }
        func resume() { _ = FileManager.default.createFile(atPath: directory.appendingPathComponent("go").path, contents: nil) }

        /// Each row is the server process, one for a channel, and the request.
        func requests() throws -> [(channel: Substring, kind: UInt8)] {
            try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap { line in
                let fields = line.split(separator: " ")
                return fields.count == 2 ? UInt8(fields[1]).map { (fields[0], $0) } : nil
            }
        }
        func count(_ kind: Kind) throws -> Int { try requests().filter { $0.kind == kind.rawValue }.count }
        /// The most handles that one channel had asked for and not yet given up.
        func mostHandles() throws -> Int {
            var open = [Substring: Int](), most = 0
            for (channel, kind) in try requests() {
                switch Kind(rawValue: kind) {
                case .open, .opendir: open[channel, default: 0] += 1
                case .close: open[channel, default: 0] -= 1
                default: continue
                }
                most = max(most, open[channel] ?? 0)
            }
            return most
        }
    }

    /// `onRemove` is Perl, run with $n as the number of this REMOVE on any channel, counted
    /// from 1, and $behind as the number of those that already wait behind it.
    private func startSerialServer(delaying kind: SerialServer.Kind? = nil, by delay: Double = 0,
                                   onRemove: String = "", setup: String = "") async throws -> SerialServer {
        let directory = URL(fileURLWithPath: try OpenSSHFixture().directory)
            .appendingPathComponent("serial-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let filter = directory.appendingPathComponent("filter.pl"), script = directory.appendingPathComponent("sftp")
        try """
        use strict; use Time::HiRes qw(sleep time);
        my $dir = "\(directory.path)";
        $SIG{PIPE} = "IGNORE";
        open(my $log, ">>", "$dir/requests") or die; select($log); $| = 1;
        open(my $server, "|-", "/usr/libexec/sftp-server") or die; binmode $server; binmode STDIN;
        select($server); $| = 1;
        my ($data, $ended, @queue) = ("", 0);
        # Take requests as they come, until a time or until there is one, to know what waits behind each.
        sub receive { my $until = shift;
          while (!$ended) {
            my $left = defined $until ? $until - time() : @queue ? 0 : undef;
            my $ready = ""; vec($ready, 0, 1) = 1;
            last if !select($ready, undef, undef, defined $left && $left < 0 ? 0 : $left);
            $ended = !sysread(STDIN, $data, 65536, length($data));
            while (length($data) >= 4 && length($data) >= 4 + unpack("N", $data)) {
              push @queue, substr($data, 0, 4 + unpack("N", $data), ""); }
          } }
        while (1) {
          receive(); exit if !@queue;
          my $request = shift(@queue); my $kind = ord(substr($request, 4));
          print $log "$$ $kind\\n";
          if ($kind == \(kind?.rawValue ?? 0)) {
            my $until = time() + \(delay); receive($until);
            # A closed channel ends the wait for requests, not the server's work on this one.
            my $left = $until - time(); sleep($left) if $left > 0;
          }
          if ($kind == 13) {
            open(my $seen, "<", "$dir/requests"); my $n = grep { / 13$/ } <$seen>;
            my $behind = grep { ord(substr($_, 4)) == 13 } @queue;
            \(onRemove)
          }
          print $server $request;
        }
        """.write(to: filter, atomically: true, encoding: .utf8)
        try "#!/bin/sh\n\(setup)\nexec /usr/bin/perl '\(filter.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let (port, _) = try await startLimitedSSHD(sessions: 10, options: ["ForceCommand=" + script.path])
        return SerialServer(port: port, directory: directory)
    }

    func testReviewComparesSmallFilesTogetherButNeverMoreThan16() async throws {
        let server = try await startSerialServer(delaying: .open, by: 0.002)
        let fixture = try await fixture(port: server.port), (members, expected) = try cohort(128, in: fixture)
        let result = try await fixture.reconcile(members)
        XCTAssertEqual(result, expected)
        let most = try server.mostHandles()
        XCTAssertGreaterThan(most, 4)
        XCTAssertLessThanOrEqual(most, 16)
    }

    func testReviewKeepsFilesReadTogetherWithinOneMebibyte() async throws {
        let server = try await startSerialServer(delaying: .open, by: 0.002)
        let fixture = try await fixture(port: server.port)
        let (members, expected) = try cohort(8, in: fixture, states: [.final], bytes: 400 * 1024)
        let result = try await fixture.reconcile(members)
        XCTAssertEqual(result, expected)
        XCTAssertEqual(try server.mostHandles(), 2)
    }

    /// Only OPEN is slow. Two files together could take longer than ten seconds.
    func testReviewKeepsToOneFileWhenOnlyOpeningItIsSlow() async throws {
        let server = try await startSerialServer(delaying: .open, by: 5.1)
        let fixture = try await fixture(port: server.port)
        let (members, expected) = try cohort(3, in: fixture, states: [.final])
        let result = try await fixture.reconcile(members)
        XCTAssertEqual(result, expected)
        XCTAssertEqual(try server.mostHandles(), 1)
    }

    func testReviewSucceedsWhenTheServerAllowsFewOpenFiles() async throws {
        // Three standard descriptors and the log leave room for a few handles.
        let server = try await startSerialServer(delaying: .open, by: 0.002, setup: "ulimit -n 9")
        let fixture = try await fixture(port: server.port), (members, expected) = try cohort(40, in: fixture)
        let result = try await fixture.reconcile(members)
        XCTAssertEqual(result, expected)
        XCTAssertEqual(parts(members, in: fixture), [])
    }

    func testOneUnreadableFileAmongManyPreventsEveryRemoval() async throws {
        let server = try await startSerialServer()
        let fixture = try await fixture(port: server.port), (members, expected) = try cohort(40, in: fixture, states: [.both])
        let unreadable = fixture.final(members[20]), all = Set(members.map(\.id))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        do {
            _ = try await fixture.reconcile(members)
            XCTFail("A file that could not be compared was accepted")
        } catch RemoteFileError.permissionDenied {}
        XCTAssertEqual(try server.count(.remove), 0)
        XCTAssertEqual(parts(members, in: fixture), all)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path)
        let retried = try await fixture.reconcile(members)
        XCTAssertEqual(retried, expected)
        XCTAssertEqual(parts(members, in: fixture), [])
    }

    func testARefusedRemovalAmongManyCommitsNothingAndASecondReviewSucceeds() async throws {
        let fixture = try await fixture(folders: ["locked"])
        var (members, expected) = try cohort(20, in: fixture, states: [.both])
        let locked = try fixture.member("locked/file", Data([1])), folder = fixture.final(locked).deletingLastPathComponent()
        try Data([1]).write(to: fixture.part(locked))
        members.insert(locked, at: 10)
        expected[locked.id] = .absent
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        do {
            _ = try await fixture.reconcile(members)
            XCTFail("A refused REMOVE must not leave an acknowledged match")
        } catch RemoteFileError.permissionDenied {}
        XCTAssertTrue(parts(members, in: fixture).contains(locked.id))
        for member in members where member.id != locked.id {
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.final(member).path))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let retried = try await fixture.reconcile(members)
        XCTAssertEqual(retried, expected)
        XCTAssertEqual(parts(members, in: fixture), [])
    }

    func testAChannelLostDuringRemovalsCommitsNothingAndASecondReviewSucceeds() async throws {
        let server = try await startSerialServer(onRemove: #"exit if $n == 5 && mkdir("$dir/lost");"#)
        let fixture = try await fixture(port: server.port), (members, expected) = try cohort(20, in: fixture, states: [.both])
        do {
            _ = try await fixture.reconcile(members)
            XCTFail("A lost REMOVE must not leave an acknowledged match")
        } catch is CancellationError { XCTFail("Nobody cancelled this review") } catch {}
        XCTAssertEqual(try server.count(.remove), 5)
        XCTAssertFalse(parts(members, in: fixture).isEmpty)
        let retried = try await fixture.reconcile(members)
        XCTAssertEqual(retried, expected)
        XCTAssertEqual(parts(members, in: fixture), [])
    }

    /// The last look has passed for every file when the first REMOVE is sent.
    func testNamesReplacedDuringRemovalsAreKeptAsConflicts() async throws {
        let server = try await startSerialServer(onRemove: #"""
            if ($n == 1 && mkdir("$dir/paused")) { sleep(0.02) until -e "$dir/go"; }
            """#)
        let fixture = try await fixture(folders: ["moved"], port: server.port), files = FileManager.default
        var (members, expected) = try cohort(20, in: fixture, states: [.both])
        let final = members[7], part = members[13], nested = try fixture.member("moved/file", Data([1]))
        try Data([1]).write(to: fixture.part(nested))
        members.append(nested)
        for member in [final, part, nested] { expected[member.id] = .conflict }
        let marker = try fixture.marker("moved"), members_ = members
        let review = Task { try await fixture.reconcile(members_) }
        defer { server.resume(); review.cancel() }
        try await waitUntil("the first REMOVE", within: .seconds(20)) { server.paused }
        XCTAssertEqual(parts(members, in: fixture).count, members.count)
        let other = Data([9, 9, 9])
        for url in [fixture.final(final), fixture.part(part)] {
            try files.removeItem(at: url)
            try other.write(to: url)
            // SFTP v3 gives whole seconds, and this one may not have passed yet.
            try files.setAttributes([.modificationDate: Fixture.date], ofItemAtPath: url.path)
        }
        try files.moveItem(at: marker, to: marker.appendingPathExtension("moved"))
        server.resume()
        let result = try await review.value
        // A missing marker puts the folder's ownership in doubt, so nothing is accepted.
        XCTAssertEqual(result, Dictionary(uniqueKeysWithValues: members.map { ($0.id, .conflict) }))
        XCTAssertEqual(try Data(contentsOf: fixture.final(final)), other)
        XCTAssertEqual(try Data(contentsOf: fixture.part(part)), other)
        XCTAssertEqual(parts(members, in: fixture), [final.id, part.id, nested.id])

        // With the marker back, only the replaced names stay in conflict.
        try files.moveItem(at: marker.appendingPathExtension("moved"), to: marker)
        expected[nested.id] = .absent
        let retried = try await fixture.reconcile(members)
        XCTAssertEqual(retried, expected)
        XCTAssertEqual(parts(members, in: fixture), [final.id, part.id])
    }

    /// A late REMOVE could take away the temporary file of the next attempt.
    func testCancellingDuringRemovalsReturnsOnlyOnceTheyHaveSettled() async throws {
        // Say once that a REMOVE has another behind it, which cancelling can no longer take back.
        let server = try await startSerialServer(delaying: .remove, by: 0.5, onRemove: #"""
            if ($behind && mkdir("$dir/noted")) { open(my $note, ">", "$dir/behind"); print $note "$n\n"; }
            """#)
        let fixture = try await fixture(port: server.port), (members, _) = try cohort(24, in: fixture, states: [.both])
        func noted() -> Int? {
            let text = try? String(contentsOf: server.directory.appendingPathComponent("behind"), encoding: .utf8)
            return text.flatMap { $0.hasSuffix("\n") ? Int($0.dropLast()) : nil }
        }
        let review = Task { try await fixture.reconcile(members) }
        defer { review.cancel() }
        try await waitUntil("a REMOVE queued behind another", within: .seconds(20)) { noted() != nil }
        review.cancel()
        do {
            _ = try await review.value
            XCTFail("Cancellation must not return an accepted cohort")
        } catch is CancellationError {}
        let left = parts(members, in: fixture), handled = try server.count(.remove)
        XCTAssertGreaterThan(handled, try XCTUnwrap(noted()))
        XCTAssertLessThan(handled, members.count)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(try server.count(.remove), handled, "The server still had a REMOVE to handle")
        XCTAssertEqual(parts(members, in: fixture), left, "A REMOVE ran after the cancelled review returned")
        XCTAssertEqual(members.filter { FileManager.default.fileExists(atPath: fixture.final($0).path) }.count, members.count)
    }
    #endif
}
