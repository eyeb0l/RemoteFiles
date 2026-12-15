#if os(iOS)
import XCTest
import Foundation
import Crypto
import NIOSSH
import RemoteFilesCore
@testable import RemoteFilesUI

final class FolderBrowsingTests: XCTestCase {
    private let early = Date(timeIntervalSince1970: 1_000), late = Date(timeIntervalSince1970: 2_000)

    private func file(_ name: String, size: UInt64? = nil, modifiedAt: Date? = nil) -> RemoteEntry {
        RemoteEntry(name: name, path: "/p/" + name, kind: .file, size: size, modifiedAt: modifiedAt)
    }
    private func folder(_ name: String) -> RemoteEntry { RemoteEntry(name: name, path: "/p/" + name, kind: .directory) }
    private func link(_ name: String, to target: RemoteEntry?) -> RemoteEntry {
        RemoteEntry(name: name, path: "/p/" + name, kind: .symlink, link: target.map { .target($0) } ?? .broken)
    }
    private func names(_ rows: [FolderRow]) -> [String] { rows.map(\.entry.name) }

    func testOpeningAPassageChecksMoreThanItsDisplayedExcerptAndRespectsExtractionLimits() async throws {
        func passage(_ source: String, limit: Int = 262_144) async throws -> Passage {
            let entry = file("log.txt")
            let options = SearchExtractionOptions(maxTextBytes: limit)
            let extracted = try await SearchDocumentExtractor.extract(Data(source.utf8), filename: entry.name,
                options: options, deadline: .now + .seconds(10))
            let document = SearchIndexDocument(entry: entry, segments: extracted.segments, isTruncated: extracted.isTruncated)
            let snapshot = SearchIndexSnapshot(documents: [document], includeHidden: false, extraction: options,
                                               isPartial: extracted.isTruncated)
            let results = try RemoteFolderSearch.indexedContents(matching: "needle", snapshot: snapshot,
                                                                 includeHidden: false, root: "/p")
            let hit = try XCTUnwrap(results.contentMatches.first)
            return try XCTUnwrap(hit.destination(query: "needle", options: .init(), savedRoot: "/p").passage)
        }
        let shared = String(repeating: "x", count: 80) + " needle " + String(repeating: "y", count: 180)
        let first = "A " + shared, other = "B " + shared
        let original = first + "\n" + other
        let hit = try await passage(original)
        let changed = try DocumentTextIndex(text: other, markdown: false)
        XCTAssertTrue(try changed.locate(hit, preferRendered: false).matches.targets.isEmpty)
        let moved = try DocumentTextIndex(text: other + "\n" + first, markdown: false)
        XCTAssertEqual(try moved.locate(hit, preferRendered: false).selected, 1)

        let similar = try await passage("needle\nlonger needle")
        let inserted = try DocumentTextIndex(text: "preamble\nneedle\nlonger needle", markdown: false)
        XCTAssertEqual(try inserted.locate(similar, preferRendered: false).matches.targets.count, 2)
        let duplicate = try await passage(other + "\n" + other)
        XCTAssertTrue(try changed.locate(duplicate, preferRendered: false).matches.targets.isEmpty)
        let unique = try await passage(first)
        let pastLimit = first + "\n" + String(repeating: "unrelated needle\n", count: 1_000) + first
        let many = try DocumentTextIndex(text: pastLimit, markdown: false)
        XCTAssertTrue(try many.locate(unique, preferRendered: false).matches.targets.isEmpty)
        let prefix = "🐈 first line\nlog needle"
        let full = prefix + " trailing context"
        let clipped = try await passage(full, limit: prefix.utf8.count)
        let reader = try DocumentTextIndex(text: full, markdown: false)
        XCTAssertEqual(try reader.locate(clipped, preferRendered: false).matches.targets.count, 1)
        let different = try DocumentTextIndex(text: "🐈 first line\nnew needle trailing context", markdown: false)
        XCTAssertTrue(try different.locate(clipped, preferRendered: false).matches.targets.isEmpty)
    }

    func testContentsWaitsForTheMatchingLocalIndexBeforeChoosingAnyLiveSearch() {
        let first = FolderContentIndex.Key(root: RemotePathKey("/café"), revision: 1, session: 2)
        let updated = FolderContentIndex.Key(root: first.root, revision: 2, session: 2)
        let other = FolderContentIndex.Key(root: RemotePathKey("/cafe\u{301}"), revision: 1, session: 2)
        var index = FolderContentIndex()
        XCTAssertNil(index.source(for: first))
        index.receive(.init(documents: [], includeHidden: false, extraction: .init(), isPartial: false), for: first)
        XCTAssertEqual(index.source(for: first), .saved)
        XCTAssertNil(index.source(for: other))
        XCTAssertNil(index.source(for: updated))
        index.receive(nil, for: updated)
        XCTAssertEqual(index.source(for: updated), .saved, "Losing a saved index cannot start a server search")
        index.choice = .live
        XCTAssertEqual(index.source(for: updated), .live)
        index.clear(keepingChoice: false)
        index.receive(nil, for: first, failed: true)
        XCTAssertEqual(index.source(for: first), .saved, "A protected or unreadable index needs an explicit choice")
        index.clear(keepingChoice: false)
        index.receive(nil, for: first)
        XCTAssertEqual(index.source(for: first), .live, "Contents retains live search in folders without an index")
    }

    func testQuickOpenFiltersHiddenAndKeepsByteDistinctRowsAndServers() throws {
        let server = UUID(), second = UUID()
        let sources = QuickOpenSources(locations: [(server, .init(name: "café.md", path: "/A/café.md", kind: .file)),
            (server, .init(name: "cafe\u{301}.md", path: "/A/cafe\u{301}.md", kind: .file)),
            (second, .init(name: "café.md", path: "/A/café.md", kind: .file)),
            (server, .init(name: "café.md", path: "/.B/café.md", kind: .file))], folders: [], pins: [])
        XCTAssertEqual(try sources.matches("caf md", hidden: false).count, 3)
        XCTAssertEqual(try sources.matches("cfm", hidden: false).count, 3)
        XCTAssertEqual(try sources.matches("caf", hidden: true).count, 4)
        XCTAssertEqual(try sources.matches("CAFE", hidden: false).count, 3)
        let many = QuickOpenSources(locations: (0..<150).map { (server, RemoteEntry(name: "report", path: "/\($0)/report", kind: .file)) },
                                    folders: [], pins: [])
        XCTAssertEqual(try many.matches("REPORT", hidden: false).count, 100)
    }

    func testQuickOpenKeepsLiteralResultsAheadOfFuzzyNamesAcrossScripts() throws {
        let server = UUID()
        let entries = ["report-0021.md", "REPORT-21.md", "résumé.md", "re\u{301}sume\u{301}.md",
                       "one two.txt", "📄list.txt", "東京2026.csv", "项目-2.txt", "R_E_P_O_R_T.pdf",
                       "Report 21.md", "report+21.md", "report(21).md", "story.txt"].map {
            RemoteEntry(name: $0, path: "/files/" + $0, kind: .file)
        }
        let source = QuickOpenSources(locations: entries.map { (server, $0) }, folders: [], pins: [])
        for query in ["report-21.md", "RPT", "report+21", "rt2", "(21)", "rés", "resume", "京26", "项目", "📄t", "txt", "21.md"] {
            let exact = entries.filter { $0.path.localizedStandardContains(query) }
            let fuzzy = entries.filter { entry in
                guard !entry.path.localizedStandardContains(query) else { return false }
                var remaining = entry.name.lowercased()[...]
                for character in query.lowercased() {
                    guard let index = remaining.firstIndex(of: character) else { return false }
                    remaining = remaining[remaining.index(after: index)...]
                }
                return true
            }
            XCTAssertEqual(try source.matches(query, hidden: false).map(\.id.path),
                           (exact + fuzzy).map { RemotePathKey($0.path) }, query)
        }
    }

    func testRowsDescribeWhatAResolvedLinkOpens() {
        let folderLink = FolderRow(link("Current", to: RemoteEntry(name: "Reports", path: "/r/Reports", kind: .directory)))
        XCTAssertEqual(folderLink.symbol, "folder.fill")
        XCTAssertEqual(folderLink.subtitle, "Link to folder")
        let fileLink = FolderRow(link("Latest", to: RemoteEntry(name: "a.md", path: "/r/a.md", kind: .file, size: 2048, modifiedAt: late)))
        XCTAssertEqual(fileLink.symbol, "doc.richtext")
        XCTAssertTrue(fileLink.subtitle.hasPrefix("Link to file · 2 KB · "), fileLink.subtitle)
        XCTAssertEqual(FolderRow(link("Old", to: nil)).subtitle, "Broken link")
        let unresolved = FolderRow(RemoteEntry(name: "Later", path: "/p/Later", kind: .symlink))
        XCTAssertEqual(unresolved.symbol, "link")
        XCTAssertEqual(unresolved.subtitle, "Symbolic link")
        XCTAssertEqual(FolderRow(file("plain.txt")).subtitle, "File")
    }

    func testLinkedFoldersSortWithFoldersInEveryOrder() {
        let listing = FolderListing(DirectorySnapshot(path: "/p", entries: [
            file("b.txt", size: 10, modifiedAt: early), link("Archive", to: folder("Real archive")),
            folder("Zeta"), file("a.md", size: 30, modifiedAt: late), link("Gone", to: nil)
        ]))
        for order in FolderSortOrder.allCases {
            XCTAssertEqual(Array(names(listing.visible(query: "", showHidden: false, order: order)).prefix(2)), ["Archive", "Zeta"],
                           "Folders and links to folders come first when sorting by \(order)")
        }
    }

    func testSortOrdersUseTargetValuesAndPutMissingValuesLast() {
        let entries = [
            file("small.txt", size: 1, modifiedAt: early), file("big.md", size: 900, modifiedAt: nil),
            file("unknown.swift"), link("newest", to: file("target.md", size: 500, modifiedAt: late)),
            folder("B folder"), folder("A folder")
        ]
        let listing = FolderListing(DirectorySnapshot(path: "/p", entries: entries))
        XCTAssertEqual(names(listing.visible(query: "", showHidden: false, order: .name)),
                       ["A folder", "B folder", "big.md", "newest", "small.txt", "unknown.swift"])
        XCTAssertEqual(names(listing.visible(query: "", showHidden: false, order: .modified)),
                       ["A folder", "B folder", "newest", "small.txt", "big.md", "unknown.swift"])
        XCTAssertEqual(names(listing.visible(query: "", showHidden: false, order: .size)),
                       ["A folder", "B folder", "big.md", "newest", "small.txt", "unknown.swift"])
        // Kind groups by extension; a link sorts by its own name.
        XCTAssertEqual(names(listing.visible(query: "", showHidden: false, order: .kind)),
                       ["A folder", "B folder", "newest", "big.md", "unknown.swift", "small.txt"])
    }

    func testFilteringAndHiddenFilesApplyBeforeSorting() {
        let listing = FolderListing(DirectorySnapshot(path: "/p", entries: [
            file(".env", size: 99), file("notes.md", size: 5), file("Notes old.md", size: 50), file("todo.txt", size: 1)
        ]))
        XCTAssertEqual(names(listing.visible(query: "notes", showHidden: false, order: .size)), ["Notes old.md", "notes.md"])
        XCTAssertEqual(names(listing.visible(query: "", showHidden: true, order: .size)).first, ".env")
        XCTAssertFalse(names(listing.visible(query: "", showHidden: false, order: .size)).contains(".env"))
    }

    func testThisFolderUsesCaseWholeWordAndFileTypeOptionsIncludingWithoutAQuery() {
        let listing = FolderListing(DirectorySnapshot(path: "/p", entries: [
            file("Note.txt", size: 1), file("notes.txt", size: 5), file("my note.txt", size: 10),
            file("my note.md", size: 20), file(".note.txt", size: 30), folder("notebooks")
        ]))
        XCTAssertEqual(names(listing.visible(query: "note", showHidden: false, order: .name)).count, 5)
        XCTAssertFalse(names(listing.visible(query: "note", showHidden: false, order: .name,
            options: .init(caseSensitive: true))).contains("Note.txt"))
        XCTAssertEqual(Set(names(listing.visible(query: "note", showHidden: false, order: .name,
            options: .init(wholeWord: true)))), Set(["Note.txt", "my note.txt", "my note.md"]))
        XCTAssertEqual(names(listing.visible(query: "note", showHidden: false, order: .size,
            options: .init(caseSensitive: true, wholeWord: true, fileExtension: "txt"))), ["my note.txt"])
        XCTAssertEqual(names(listing.visible(query: "", showHidden: false, order: .size,
            options: .init(fileExtension: ".TXT"))), ["my note.txt", "notes.txt", "Note.txt"],
            "The file-type filter applies even before a search term is entered")
        XCTAssertEqual(names(listing.visible(query: "note", showHidden: true, order: .size,
            options: .init(caseSensitive: true, wholeWord: true, fileExtension: "txt"))), [".note.txt", "my note.txt"])
    }

    func testSearchResultsSayWhereEachNameWasFound() {
        XCTAssertEqual(FolderSearchRow(file("n.md"), root: "/p").subtitle, "In this folder · File")
        XCTAssertEqual(FolderSearchRow(RemoteEntry(name: "n.md", path: "/p/a/b/n.md", kind: .file, size: 2048), root: "/p").subtitle,
                       "In a/b · 2 KB")
        XCTAssertEqual(FolderSearchRow(RemoteEntry(name: "Docs", path: "/x/Docs", kind: .directory), root: "/").subtitle, "In x · Folder")
        XCTAssertEqual(FolderSearchRow(RemoteEntry(name: "n.md", path: "/n.md", kind: .file), root: "/").subtitle, "In this folder · File")
    }

    func testPartialIndexExplainsSpecificLimitAndKeepsLegacyCopy() async throws {
        let legacy = SearchIndexSnapshot(documents: [], includeHidden: false, extraction: .init(), isPartial: true)
        XCTAssertEqual(legacy.partialExplanation, "Some files were skipped or a limit was reached.")
        let profile = ConnectionProfile(name: "Index", host: "example.invalid", username: "reader", identityID: UUID())
        let service = TreeService(["/p": [folder("nested"), file("clip.mp4")]])
        let byDepth = try await RemoteFolderSearch.buildIndex(below: "/p", profile: profile, service: service,
                                                             includeHidden: false, limits: .init(maxDepth: 0))
        XCTAssertEqual(byDepth.partialExplanation, "1 file skipped. 1 folder beyond the depth limit.")
        let expired = try await RemoteFolderSearch.buildIndex(below: "/p", profile: profile, service: service,
                                                             includeHidden: false, limits: .init(timeLimit: .zero))
        XCTAssertEqual(expired.partialExplanation, "The build ran out of time. Update the index to continue.")
    }

    func testSearchSummariesReportUnreadableFoldersAndWhyTheSearchStopped() {
        var state = FolderSearchState()
        state.progress.foldersSearched = 1
        XCTAssertEqual(state.summary, "Searched 1 folder.")
        state.progress.foldersSearched = 1_200; state.progress.unreadableFolders = 2; state.progress.skippedDeepFolders = 3
        XCTAssertEqual(state.summary, "Searched 1,200 folders. 2 couldn’t be read. Folders more than 16 levels down weren’t searched.")
        state.progress.stop = .serverLimit
        XCTAssertTrue(state.summary.hasSuffix("Reached the server search limit. Search from a subfolder to go further."))
        state.progress.stop = .folderLimit
        XCTAssertEqual(state.summary, "Searched 1,200 folders. 2 couldn’t be read. Stopped after 1,000 folders. Search from a subfolder to go further.")
        state.progress.stop = .timeLimit
        XCTAssertTrue(state.summary.hasSuffix("Stopped after 30 seconds. Search from a subfolder to go further."))
        state.rows = [FolderSearchRow(file("n.md"), root: "/p")]; state.progress.stop = .matchLimit
        XCTAssertTrue(state.summary.hasSuffix("Showing the first 1 matches. Type more to narrow the search."))
    }

    func testAFinishedSearchIsKeptOnlyForTheSameQueryFolderAndSession() {
        let key = FolderSearchState.Key(query: "review", root: "/p", includeHidden: false, sessionRevision: 1, refresh: 0)
        var state = FolderSearchState(key: key)
        XCTAssertFalse(state.isFinished(for: key), "A search still running is started again")
        state.progress.isFinished = true
        XCTAssertTrue(state.isFinished(for: key))
        for other in [FolderSearchState.Key(query: "notes", root: "/p", includeHidden: false, sessionRevision: 1, refresh: 0),
                      FolderSearchState.Key(query: "review", root: "/p", includeHidden: true, sessionRevision: 1, refresh: 0),
                      FolderSearchState.Key(query: "review", root: "/p", includeHidden: false, sessionRevision: 2, refresh: 0),
                      FolderSearchState.Key(query: "review", root: "/p", includeHidden: false, sessionRevision: 1, refresh: 0, scope: .contents),
                      FolderSearchState.Key(query: "review", root: "/p", includeHidden: false, sessionRevision: 1, refresh: 1)] {
            XCTAssertFalse(state.isFinished(for: other))
        }
        state.error = "The SSH connection ended."
        XCTAssertFalse(state.isFinished(for: key), "A failed search is tried again")
    }

    func testChangingMatchingOrExtractionOptionsInvalidatesCompletedSearchAndRejectsOldUpdates() {
        let original = FolderSearchState.Key(query: "note", root: "/p", includeHidden: false,
            sessionRevision: 1, refresh: 0, scope: .contents)
        var finished = FolderSearchState(key: original)
        finished.progress.isFinished = true
        var variants: [FolderSearchState.Key] = []
        var key = original; key.options.caseSensitive = true; variants.append(key)
        key = original; key.options.wholeWord = true; variants.append(key)
        key = original; key.options.fileExtension = "pdf"; variants.append(key)
        key = original; key.extraction.includePDF = true; variants.append(key)
        key = original; key.extraction.includeOCR = true; variants.append(key)
        key = original; key.saved = true; variants.append(key) // Still loading the local snapshot.
        key.savedAt = Date(); variants.append(key)
        for changed in variants {
            XCTAssertFalse(finished.isFinished(for: changed))
            var current = FolderSearchState(key: changed)
            var late = RemoteFolderSearch.Update()
            late.isFinished = true
            late.contentMatches = [.init(entry: file("old.txt"), line: 1, snippet: "old note")]
            current.apply(late, for: original)
            XCTAssertTrue(current.rows.isEmpty, "Results from previous options must not leak into the new search")
            XCTAssertFalse(current.progress.isFinished)
        }
    }

    func testPDFResultsShowPagesTextResultsKeepLinesAndExtractionLimitsRemainVisible() {
        let key = FolderSearchState.Key(query: "needle", root: "/p", includeHidden: false,
            sessionRevision: 1, refresh: 0, scope: .contents, extraction: .init(includePDF: true))
        var state = FolderSearchState(key: key)
        var update = RemoteFolderSearch.Update()
        update.contentMatches = [
            .init(entry: file("report.pdf"), line: 2, snippet: "PDF needle", page: 3),
            .init(entry: file("note.txt"), line: 7, snippet: "source needle")
        ]
        update.filesSearched = 2; update.truncatedFiles = 1; update.isFinished = true
        state.apply(update, for: key)
        XCTAssertEqual(state.rows.map(\.snippet), ["Page 3 · PDF needle", "Line 7 · source needle"])
        XCTAssertTrue(state.summary.contains("Checked 2 files."))
        XCTAssertTrue(state.summary.contains("extraction limits; matches may be missing."))
        XCTAssertTrue(state.isFinished(for: key))
    }

    func testContentSearchProgressAndStaleUpdatesDoNotReplaceAnotherScope() async throws {
        let profile = ConnectionProfile(name: "Demo", host: "demo", username: "reader", identityID: UUID())
        let key = FolderSearchState.Key(query: "distance disappear", root: "/Projects/Reports", includeHidden: false,
                                       sessionRevision: 1, refresh: 0, scope: .contents)
        var state = FolderSearchState(key: key)
        for try await update in RemoteFolderSearch.contents(matching: key.query, below: key.root, profile: profile,
            service: DemoRemoteFileService(delayNanoseconds: 0), includeHidden: false) {
            state.apply(update, for: key)
        }
        XCTAssertTrue(state.isFinished(for: key)); XCTAssertEqual(state.rows.count, 3)
        XCTAssertTrue(state.rows.allSatisfy { $0.snippet?.contains("Line 13") == true })
        XCTAssertTrue(state.summary.contains("Checked 5 files."))
        var other = key; other.scope = .subfolders
        state = FolderSearchState(key: other)
        var late = RemoteFolderSearch.Update(); late.isFinished = true; late.matches = [file("old.md")]
        state.apply(late, for: key)
        XCTAssertTrue(state.rows.isEmpty); XCTAssertFalse(state.progress.isFinished)
    }

    @MainActor func testCancellingASearchNeverCancelsTheSameFolderOpenedMeanwhile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tree = TreeService(["/r": [RemoteEntry(name: "a", path: "/r/a", kind: .directory)],
                                "/r/a": [RemoteEntry(name: "needle", path: "/r/a/needle", kind: .file)]], delay: .milliseconds(300))
        let model = try AppModel(directory: directory, fileService: CoalescingFileService(base: tree))
        let profile = ConnectionProfile(name: "Studio", host: "studio", username: "reader", identityID: UUID())
        let search = Task {
            for try await _ in RemoteFolderSearch.names(matching: "needle", below: "/r", profile: profile,
                                                        service: model.searchService, includeHidden: false) {}
        }
        while await tree.listed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let opened = Task { try await model.service.listDirectory(profile: profile, path: "/r") }
        try await Task.sleep(for: .milliseconds(50))
        search.cancel()
        let snapshot = try await opened.value
        XCTAssertEqual(snapshot.entries.map(\.name), ["a"], "The folder the user opened still loads")
        let listings = await tree.listed
        XCTAssertEqual(listings.filter { $0 == "/r" }.count, 2, "The search made its own request instead of sharing one")
    }

    @MainActor func testSortChosenBeforeInitialListingIsSavedUnderItsCanonicalPath() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); preferences.removePersistentDomain(forName: suite) }
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        let id = UUID(), other = UUID()
        let canonical = "/home/reader/Projects", requested = "/project-alias"
        var sort = FolderSortSelection(model: model, connectionID: id, canonicalPath: nil)

        sort.choose(.size, canonicalPath: nil)
        XCTAssertEqual(sort.orderForListing(at: canonical), .size, "An early choice controls the arriving rows")
        XCTAssertTrue(model.folderSortOrders().isEmpty, "Do not save against an unresolved alias")
        // A newer choice can arrive while rows are being prepared off the main actor.
        sort.choose(.kind, canonicalPath: nil)
        sort.receiveListing(at: canonical)
        XCTAssertEqual(sort.order, .kind)
        XCTAssertEqual(model.folderSortOrder(id, path: canonical), .kind)
        XCTAssertEqual(model.folderSortOrder(id, path: requested), .name)
        XCTAssertEqual(model.folderSortOrder(other, path: canonical), .name)

        let relaunched = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        let reopened = FolderSortSelection(model: relaunched, connectionID: id, canonicalPath: canonical)
        XCTAssertEqual(reopened.order, .kind, "The choice survives leaving the view and relaunching")
        sort.choose(.name, canonicalPath: canonical)
        sort.receiveListing(at: canonical)
        await model.flushFolderSortOrders()
        XCTAssertTrue(model.folderSortOrders().isEmpty, "Choosing Name still removes the saved choice")
        XCTAssertNil(preferences.array(forKey: "folderSortOrders-v1"), "Remote folder paths are not kept in the preferences file")
    }

    /// Earlier versions kept sort choices, and so remote folder paths, in the preferences file.
    @MainActor func testSortChoicesMoveFromPreferencesToAProtectedFileOutsideBackups() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); preferences.removePersistentDomain(forName: suite) }
        let id = UUID()
        preferences.set([[id.uuidString + "|/srv/reports", "size"], ["malformed"]], forKey: "folderSortOrders-v1")
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        XCTAssertEqual(model.folderSortOrder(id, path: "/srv/reports"), .size, "An earlier choice is kept")
        await model.flushFolderSortOrders()
        XCTAssertNil(preferences.array(forKey: "folderSortOrders-v1"), "And leaves the preferences file")
        let file = directory.appendingPathComponent("folder-sort-orders-v1.json")
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        // A simulator does not report file protection.
        if ProcessInfo.processInfo.environment["SIMULATOR_UDID"] == nil {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.protectionKey] as? FileProtectionType, .complete)
        }

        model.setFolderSortOrder(.kind, id: id, path: "/srv/other")
        let second = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        XCTAssertEqual(second.folderSortOrder(id, path: "/srv/other"), .kind, "Another window reads what this one saved")
        XCTAssertEqual(second.folderSortOrder(id, path: "/srv/reports"), .size)
        second.setFolderSortOrder(.modified, id: id, path: "/srv/third")
        XCTAssertEqual(model.folderSortOrder(id, path: "/srv/third"), .modified)
        await model.flushFolderSortOrders()
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, "Set again after each write")
        XCTAssertEqual(try JSONDecoder().decode([[String]].self, from: Data(contentsOf: file)), model.folderSortOrders())
        // A changed file would be visible to a lookup that reopened it, or to a new per-window cache.
        try Data("[]".utf8).write(to: file)
        let alias = directory.appendingPathComponent(".", isDirectory: true)
        let third = try AppModel(directory: alias, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        for window in [model, second, third] {
            XCTAssertEqual(window.folderSortOrder(id, path: "/srv/other"), .kind)
            XCTAssertEqual(window.folderSortOrder(id, path: "/srv/third"), .modified)
        }
        let isolated = try AppModel(directory: directory.appendingPathComponent("separate"), preferences: preferences)
        XCTAssertEqual(isolated.folderSortOrder(id, path: "/srv/other"), .name)
    }

    @MainActor func testUnreadableSortFileIsNotOverwrittenAndRecoversWhenReadable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); preferences.removePersistentDomain(forName: suite) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        let file = directory.appendingPathComponent("folder-sort-orders-v1.json")
        let saved = [[id.uuidString + "|/srv/saved", "size"]]
        try JSONEncoder().encode(saved).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }

        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        XCTAssertEqual(model.folderSortOrder(id, path: "/srv/saved"), .name)
        // A write while the existing file could not be read must not wipe the saved choices on disk.
        model.setFolderSortOrder(.kind, id: id, path: "/srv/new")
        await model.flushFolderSortOrders()

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(model.folderSortOrder(id, path: "/srv/saved"), .size, "Once readable, the store loads and recovers saved choices")
        XCTAssertEqual(model.folderSortOrder(id, path: "/srv/new"), .name)
        XCTAssertEqual(try JSONDecoder().decode([[String]].self, from: Data(contentsOf: file)), saved)
    }

    @MainActor func testSortAfterPartialListingPersistsAndCompleteListingKeepsTheLatestChoice() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); preferences.removePersistentDomain(forName: suite) }
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        let id = UUID(), path = "/Projects"
        model.setFolderSortOrder(.size, id: id, path: path)
        var sort = FolderSortSelection(model: model, connectionID: id, canonicalPath: nil)
        XCTAssertEqual(sort.orderForListing(at: path), .size, "Without a user choice, restore the canonical folder's preference")
        XCTAssertEqual(sort.order, .name, "Preparing a cancelled listing must not commit its state")
        sort.receiveListing(at: path) // The first accepted partial rows resolve the folder.
        XCTAssertEqual(sort.order, .size)
        sort.choose(.modified, canonicalPath: path)
        XCTAssertEqual(model.folderSortOrder(id, path: path), .modified, "Choices after partial rows save immediately")
        model.setFolderSortOrder(.kind, id: id, path: "/Other")
        sort.receiveListing(at: path) // The complete listing must retain the later choice.
        XCTAssertEqual(sort.order, .modified)
        XCTAssertEqual(model.folderSortOrder(id, path: path), .modified)
        XCTAssertEqual(model.folderSortOrders().last?.first,
                       id.uuidString + "|/Other", "Repeated partial/final listings must not rewrite choices or change their eviction order")
        // A quiet refresh can update the accepted listing's canonical path. The binding
        // always supplies that current path, rather than retaining an older one.
        sort.choose(.kind, canonicalPath: "/Retargeted")
        await model.flushFolderSortOrders()
        XCTAssertEqual(model.folderSortOrder(id, path: "/Retargeted"), .kind)
        XCTAssertEqual(model.folderSortOrder(id, path: path), .modified)
    }

    @MainActor func testEarlySortChoiceInDemoRemainsTemporary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); preferences.removePersistentDomain(forName: suite) }
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        await model.setDemo(true)
        let id = UUID(), path = "/Projects"
        var sort = FolderSortSelection(model: model, connectionID: id, canonicalPath: nil)
        sort.choose(.size, canonicalPath: nil)
        sort.receiveListing(at: path)
        XCTAssertEqual(sort.order, .size, "Demo still applies the user's current choice")
        XCTAssertEqual(model.folderSortOrder(id, path: path), .name)
        XCTAssertTrue(model.folderSortOrders().isEmpty, "Resolving a Demo listing must not save a choice")
        XCTAssertEqual(FolderSortSelection(model: model, connectionID: id, canonicalPath: path).order, .name)
    }

    @MainActor func testSortChoicesAreRememberedPerFolderBoundedAndNeverInDemo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); preferences.removePersistentDomain(forName: suite) }
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        let profile = ConnectionProfile(name: "Studio", host: "studio", username: "reader", identityID: UUID())
        let other = UUID()
        model.metadata.connections = [profile]

        XCTAssertEqual(model.folderSortOrder(profile.id, path: "/Projects"), .name)
        model.setFolderSortOrder(.size, id: profile.id, path: "/Projects")
        model.setFolderSortOrder(.kind, id: other, path: "/Projects")
        XCTAssertEqual(model.folderSortOrder(profile.id, path: "/Projects"), .size)
        XCTAssertEqual(model.folderSortOrder(profile.id, path: "/Projects/Reports"), .name, "Choices are per folder")
        XCTAssertEqual(model.folderSortOrder(other, path: "/Projects"), .kind, "and per connection")
        let relaunched = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        XCTAssertEqual(relaunched.folderSortOrder(profile.id, path: "/Projects"), .size)

        model.setFolderSortOrder(.name, id: profile.id, path: "/Projects")
        XCTAssertEqual(model.folderSortOrders().count, 1, "Name is stored as no entry")

        for index in 0..<(AppModel.folderSortLimit + 5) {
            model.setFolderSortOrder(.modified, id: profile.id, path: "/f\(index)")
        }
        XCTAssertEqual(model.folderSortOrders().count, AppModel.folderSortLimit)
        XCTAssertEqual(model.folderSortOrder(other, path: "/Projects"), .name, "The least recently changed choice is dropped first")
        XCTAssertEqual(model.folderSortOrder(profile.id, path: "/f\(AppModel.folderSortLimit + 4)"), .modified)

        await model.flushFolderSortOrders()
        let file = directory.appendingPathComponent("folder-sort-orders-v1.json")
        XCTAssertEqual(try JSONDecoder().decode([[String]].self, from: Data(contentsOf: file)), model.folderSortOrders())
        await model.removeConnection(profile)
        await model.flushFolderSortOrders()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(model.folderSortOrders().isEmpty, "Deleting a connection forgets its folders")

        await model.setDemo(true)
        model.setFolderSortOrder(.size, id: profile.id, path: "/Projects")
        XCTAssertEqual(model.folderSortOrder(profile.id, path: "/Projects"), .name)
        XCTAssertTrue(model.folderSortOrders().isEmpty, "Demo never writes sort choices")
        XCTAssertNil(preferences.array(forKey: "folderSortOrders-v1"))
    }

    @MainActor func testEditingAndRemovingConnectionsDeleteTheirIndexesWithoutAffectingAnotherConnection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0))
        let profile = ConnectionProfile(name: "Studio", host: "studio", username: "reader", identityID: UUID())
        let other = ConnectionProfile(name: "Archive", host: "archive", username: "reader", identityID: UUID())
        model.metadata.connections = [profile, other]
        let snapshot = SearchIndexSnapshot(documents: [.init(entry: file("note.txt"), segments: [.init(text: "private note")])],
            includeHidden: false, extraction: .init(), isPartial: false)
        let store = await model.searchIndexStore()
        try await store.save(snapshot, profile: profile, root: "/p")
        try await store.save(snapshot, profile: other, root: "/p")
        var edited = profile; edited.host = "new-studio"
        await model.saveConnection(edited)
        let oldIndex = try await store.load(profile: profile, root: "/p")
        let retained = try await store.load(profile: other, root: "/p")
        XCTAssertNil(oldIndex, "Changing a connection also deletes its previously indexed text")
        XCTAssertEqual(retained?.documents.first?.segments.first?.text, "private note")
        try await store.save(snapshot, profile: edited, root: "/p")
        await model.removeConnection(edited)
        let removed = try await store.load(profile: edited, root: "/p")
        let stillRetained = try await store.load(profile: other, root: "/p")
        XCTAssertNil(removed)
        XCTAssertNotNil(stillRetained)
        XCTAssertEqual(model.metadata.connections.map(\.id), [other.id])
        XCTAssertNil(model.errorMessage)
    }

    @MainActor func testTrustResetStillForgetsDestinationAndJumpKeysWhenIndexCleanupFails() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0))
        let profile = ConnectionProfile(name: "Studio", host: "studio.invalid", username: "reader", identityID: UUID(),
            jumpHost: JumpHost(host: "jump.invalid", port: 2222, username: "jump", identityID: UUID()))
        let target = HostEndpoint.destination(of: profile)
        let jump = HostEndpoint(host: "jump.invalid", port: 2222)
        let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        let details = try HostKeyDetails(publicKey: key)
        try await model.trust.trustUnknown(endpoint: target, key: details)
        try await model.trust.trustUnknown(endpoint: jump, key: details)
        // A regular file at the cache directory makes cleanup fail deterministically on iOS.
        try Data("invalid index directory".utf8).write(to: model.searchIndexDirectory)

        await model.resetTrust(for: profile)
        do {
            try await model.trust.validate(endpoint: target, publicKey: key)
            XCTFail("An index cleanup error must not prevent forgetting the destination host key")
        } catch HostTrustError.unknown { }
        try await model.trust.validate(endpoint: jump, publicKey: key)
        XCTAssertNotNil(model.errorMessage, "The independent index cleanup error remains visible")

        await model.resetJumpHostTrust(for: profile)
        let restored = try HostTrustStore(fileURL: directory.appendingPathComponent("known-hosts-v1.json"))
        for endpoint in [target, jump] {
            do {
                try await restored.validate(endpoint: endpoint, publicKey: key)
                XCTFail("Both explicit trust resets must persist even when index cleanup fails")
            } catch HostTrustError.unknown { }
        }
    }
}
#endif
