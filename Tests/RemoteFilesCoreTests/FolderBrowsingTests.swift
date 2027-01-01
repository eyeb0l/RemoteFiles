#if os(iOS)
import XCTest
import SwiftUI
import Foundation
import Crypto
import NIOSSH
@testable import RemoteFilesCore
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

    /// The matcher as it was before it tried every word cheaply first, kept as the meaning of a match.
    private enum WordInTurnMatcher {
        static func matches(_ sources: QuickOpenSources, _ query: String, hidden: Bool) throws -> [QuickOpenSources.Hit] {
            let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
            let terms = words.map { word -> (String, [UInt8]?) in
                let ascii = word.utf8.allSatisfy { (32...126).contains($0) }
                return (word, ascii ? Array(word.lowercased().utf8) : nil)
            }
            var seen = Set<QuickOpenSources.Hit.ID>(), hits: [QuickOpenSources.Hit] = [], approximate: [QuickOpenSources.Hit] = []
            let short = words.count == 1 && (3...40).contains(query.utf8.count) ? Array(query.lowercased()) : []
            func fuzzy(_ name: String) -> Bool {
                guard !short.isEmpty, approximate.count < 20 else { return false }
                var i = 0
                for c in name.lowercased() where c == short[i] {
                    i += 1
                    if i == short.count { return true }
                }
                return false
            }
            func add(_ server: UUID, _ entry: RemoteEntry, pin: OfflinePin? = nil) {
                guard entry.kind == .file || entry.kind == .directory else { return }
                let exact = terms.allSatisfy { word, needle in
                    if let needle, FolderFilter.cannotContain(needle, in: entry.path, caseSensitive: false) { return false }
                    return entry.path.localizedStandardContains(word)
                }
                guard exact || fuzzy(entry.name),
                      hidden || !RemotePath.components(of: entry.path).contains(where: RemotePath.isHidden) else { return }
                let hit = QuickOpenSources.Hit(server: server, entry: entry, pin: pin)
                guard seen.insert(hit.id).inserted else { return }
                if exact { hits.append(hit) } else { approximate.append(hit) }
            }
            for (id, entry) in sources.locations {
                try Task.checkCancellation()
                add(id, entry)
                if hits.count == 100 { return hits }
            }
            for pin in sources.pins {
                try Task.checkCancellation()
                add(pin.connectionID, .init(name: pin.filename, path: pin.path, kind: .file), pin: pin)
                if hits.count == 100 { return hits }
            }
            for (id, folder) in sources.folders {
                for row in folder.rows {
                    try Task.checkCancellation()
                    add(id, row.entry)
                    if hits.count >= 100 { break }
                }
                if hits.count >= 100 { break }
            }
            return hits + approximate.prefix(max(0, 100 - hits.count))
        }
    }

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Folders, names and words chosen to meet in awkward ways: accents written both ways, names that start with
    /// a mark, letters that fold to two, words that reach across a slash, and rows whose path isn't folder and name.
    private func quickOpenCorpus(_ random: inout Seeded) -> QuickOpenSources {
        let parents = ["srv", "archive", "finance", "Finance", "2026", "Zoë", "Zoe\u{308}", "ÅR", "\u{301}x", "東京", "straße", "ﬁle",
                       "x\u{600}", "İst", "a b", "signed", ".git", ".Privé", "back\\slash"]
        let pieces = ["report", "Report", "REPORT", "signed", "budget", "Büdget", "bu\u{308}dget", "\u{301}acute", "\u{338}s", "\u{200D}join",
                      "ﬁnance", "ＳＩＧＮＥＤ", "résumé", "ß", "ss", "final", "-2026", "i", "I", "ı", " ", ".pdf", ".md", ".hidden"]
        let kinds: [RemoteEntry.Kind] = [.file, .file, .file, .file, .directory, .symlink, .other]
        let servers = [UUID(), UUID()]
        func path(_ random: inout Seeded) -> String {
            "/" + (0..<Int.random(in: 0...4, using: &random)).map { _ in parents.randomElement(using: &random)! }.joined(separator: "/")
        }
        var folders: [(UUID, FolderListing)] = [], all: [(UUID, RemoteEntry)] = []
        for _ in 0..<Int.random(in: 1...4, using: &random) {
            let folder = path(&random), server = servers.randomElement(using: &random)!
            let rows = (0..<Int.random(in: 0...40, using: &random)).map { _ -> RemoteEntry in
                let name = (0..<Int.random(in: 1...4, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
                let elsewhere = Int.random(in: 0..<12, using: &random) == 0
                return RemoteEntry(name: name, path: elsewhere ? path(&random) + "/signed.pdf" : RemotePath.appending(name, to: folder),
                                   kind: kinds.randomElement(using: &random)!)
            }
            folders.append((server, FolderListing(DirectorySnapshot(path: folder, entries: rows))))
            all += rows.map { (server, $0) }
        }
        let locations = (0..<6).compactMap { _ in all.randomElement(using: &random) }
        let pins = (0..<6).compactMap { _ in all.randomElement(using: &random) }.map { server, entry in
            OfflinePin(id: UUID(), connectionID: server, connectionName: "Server", routeKey: "", path: entry.path, filename: entry.name,
                       previewFilename: nil, byteCount: 1, savedAt: early, blobID: UUID(), digest: "")
        }
        return QuickOpenSources(locations: locations, folders: folders, pins: pins)
    }

    private func assertSameQuickOpenHits(_ sources: QuickOpenSources, _ query: String, file: StaticString = #filePath,
                                         line: UInt = #line) throws -> Int {
        var count = 0
        for hidden in [false, true] {
            let expected = try WordInTurnMatcher.matches(sources, query, hidden: hidden)
            let found = try sources.matches(query, hidden: hidden)
            XCTAssertEqual(found.map(\.id), expected.map(\.id), "\(query.debugDescription), hidden \(hidden)", file: file, line: line)
            count += expected.count
        }
        return count
    }

    func testQuickOpenFindsWhatAskingFoundationAboutEachWordInTurnFinds() throws {
        let words = ["report", "REPORT", "finance", "fi", "2026", "signed", "SIGNED", "ss", "/", "/s", "e/", "oe/", "/2026/r", "zoe", "Zoë",
                     "zoe\u{308}", "budget", "bü", ".", "\u{301}", "\u{301}a", "/\u{301}", "a", "i", "I", "İ", "md", "26/bud", "\\", "rpt", "zqx"]
        func orders(_ words: [String]) -> [[String]] {
            words.count < 2 ? [words] : words.indices.flatMap { index -> [[String]] in
                var rest = words
                let first = rest.remove(at: index)
                return orders(rest).map { [first] + $0 }
            }
        }
        var random = Seeded(state: 20_261_229), found = 0
        for _ in 0..<40 {
            let sources = quickOpenCorpus(&random)
            for word in words { found += try assertSameQuickOpenHits(sources, word) }
            for count in [2, 2, 2, 3, 3, 4] {
                let chosen = (0..<count).map { _ in words.randomElement(using: &random)! }
                for order in orders(chosen) { found += try assertSameQuickOpenHits(sources, order.joined(separator: " ")) }
            }
        }
        XCTAssertGreaterThan(found, 20_000, "The corpus must keep giving the words something to find")
        // In a path that isn't all ASCII, Foundation passes over a control character inside a word that starts with
        // a digit, so such a name matches without holding the word's bytes. Ruling names out by their bytes is safe
        // only because `cannotContain` leaves any name that isn't printable ASCII to Foundation.
        let rows = ["2\u{1}026.pdf", "20\u{7F}26.pdf", "other.pdf"].map { RemoteEntry(name: $0, path: "/srv/Zoë/" + $0, kind: .file) }
        let sources = QuickOpenSources(locations: [], folders: [(UUID(), FolderListing(DirectorySnapshot(path: "/srv/Zoë", entries: rows)))], pins: [])
        for query in ["2026", "srv 2026", "2026 pdf"] {
            XCTAssertEqual(try sources.matches(query, hidden: false).count, 2, query)
            _ = try assertSameQuickOpenHits(sources, query)
        }
    }

    func testQuickOpenLimitsHoldInAFolderOutsideASCII() async throws {
        let server = UUID()
        for folder in ["/srv/finance/2026", "/srv/Zoë/finance/2026", "/srv/Zoe\u{308}/.finance/2026"] {
            let rows = (0..<300).map { index in
                let name = index % 9 == 0 ? "Büdget-\(index).pdf" : "Budget-\(index)" + (index % 2 == 0 ? "-signed.pdf" : ".pdf")
                return RemoteEntry(name: name, path: folder + "/" + name, kind: .file)
            }
            let sources = QuickOpenSources(locations: [(server, rows[1])], folders: [(server, FolderListing(DirectorySnapshot(path: folder, entries: rows)))],
                                           pins: [])
            for query in ["", "budget", "bgt", "finance signed", "signed finance", "finance 2026 signed", "2026/budget signed", "signed zoe", "zqx budget"] {
                _ = try assertSameQuickOpenHits(sources, query)
            }
            XCTAssertEqual(try sources.matches("finance budget", hidden: true).count, 100)
            XCTAssertEqual(try sources.matches("bgt", hidden: true).count, 20, "Approximate names have their own limit")
            let stopped = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try sources.matches("finance signed", hidden: true)
            }
            do { _ = try await stopped.value; XCTFail("A cancelled search must stop") } catch { XCTAssertTrue(error is CancellationError) }
        }
    }

    /// Quick Open's matcher beside the one it replaced, on the most rows the app remembers. Opt-in, as in docs/PERFORMANCE.md.
    func testQuickOpenTiming() throws {
        let environment = ProcessInfo.processInfo.environment
        let measuring = environment["REMOTEFILES_PERFORMANCE_BENCHMARK"] == "1"
        let recorder = BenchmarkRecorder(label: environment["REMOTEFILES_BENCHMARK_LABEL"] ?? "unlabelled")
        defer { recorder.flush() }
        let sizes = (environment["REMOTEFILES_BENCHMARK_SIZES"] ?? (measuring ? "1000,40000,250000" : "100")).split(separator: ",").compactMap { Int($0) }
        let runs = measuring ? Int(environment["REMOTEFILES_BENCHMARK_RUNS"] ?? "") ?? 5 : 1
        for size in sizes {
            for (shape, folder) in [("ascii", "/srv/archive/finance/2026"), ("unicode", "/srv/Zoë/finance/2026")] {
                let rows = (0..<size).map { index in
                    let name = index == size - 1 ? "zzzend-signed.pdf" : "Budget-Q4-report-\(1_000_000 + index).pdf"
                    return RemoteEntry(name: name, path: folder + "/" + name, kind: .file)
                }
                let sources = QuickOpenSources(locations: [], folders: [(UUID(), FolderListing(DirectorySnapshot(path: folder, entries: rows)))], pins: [])
                for (kind, query) in [("first", "finance signed"), ("reversed", "signed finance"), ("three", "finance 2026 signed"),
                                      ("miss", "report forecast"), ("one", "zzzend"), ("common", "finance report")] {
                    // The first round warms both up and isn't kept.
                    for run in 0...runs {
                        for old in run % 2 == 0 ? [true, false] : [false, true] {
                            let start = ContinuousClock.now
                            let hits = try old ? WordInTurnMatcher.matches(sources, query, hidden: false) : sources.matches(query, hidden: false)
                            let elapsed = start.elapsedMilliseconds
                            XCTAssertEqual(hits.count, kind == "miss" ? 0 : kind == "common" ? min(size - 1, 100) : 1)
                            if run > 0 { recorder.add("quickopen.\(old ? "before" : "after").\(shape).\(kind).\(size)", value: elapsed) }
                        }
                    }
                }
            }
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

    @MainActor func testFolderRecoveryOffersHomeOnTheSameServerAndPreservesConnectionState() throws {
        let model = try AppModel(directory: temporaryURL(), fileService: DemoRemoteFileService(delayNanoseconds: 0))
        let profile = ConnectionProfile(name: "Studio", host: "studio.invalid", username: "reader", identityID: UUID())
        model.connectionStates[profile.id] = "Connecting…"
        let refused = FolderListingFailure(profile: profile, path: "/restricted", stage: .listingDirectory,
                                           underlying: RemoteFileError.permissionDenied)
        let recovery = FolderView.Recovery(refused, model: model, profile: profile)
        XCTAssertEqual(recovery.home, .folder(profile.id, ""))
        XCTAssertEqual(recovery.diagnostics, refused.diagnostics)
        XCTAssertEqual(model.connectionStates[profile.id], "Connected")
        XCTAssertNil(model.sheet)
        let timeout = FolderListingFailure(profile: profile, path: "", stage: .listingDirectory, underlying: RemoteFileError.timedOut)
        let home = FolderView.Recovery(timeout, model: model, profile: profile)
        XCTAssertNil(home.home)
        XCTAssertEqual(model.connectionStates[profile.id], "Disconnected")
    }

    @MainActor func testFolderRecoveryPreservesTrustPromptAndDoesNotOfferHomeBeforeSignIn() throws {
        let model = try AppModel(directory: temporaryURL(), fileService: DemoRemoteFileService(delayNanoseconds: 0))
        let profile = ConnectionProfile(name: "Studio", host: "studio.invalid", username: "reader", identityID: UUID())
        let endpoint = HostEndpoint.destination(of: profile)
        let key = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        let failure = FolderListingFailure(profile: profile, path: "/projects", stage: .hostKeyVerification,
                                           underlying: HostTrustError.unknown(endpoint: endpoint, key: key))
        let recovery = FolderView.Recovery(failure, model: model, profile: profile)
        XCTAssertNil(recovery.home)
        XCTAssertFalse(recovery.diagnostics.contains(key.publicKey))
        XCTAssertEqual(model.connectionStates[profile.id], "Disconnected")
        guard case .trust(let shown, let offered) = model.sheet else { return XCTFail("Expected host verification") }
        XCTAssertEqual(shown, endpoint)
        XCTAssertEqual(offered, key)
    }

    @MainActor func testCancellingASearchNeverCancelsTheSameFolderOpenedMeanwhile() async throws {
        let directory = temporaryURL()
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
        let directory = temporaryURL()
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        let store = FolderSortStore.shared(directory: directory, preferences: preferences)
        let id = UUID(), other = UUID()
        let canonical = "/home/reader/Projects", requested = "/project-alias"
        var sort = FolderSortSelection(model: model, connectionID: id, canonicalPath: nil)

        sort.choose(.size, canonicalPath: nil)
        XCTAssertEqual(sort.orderForListing(at: canonical), .size, "An early choice controls the arriving rows")
        XCTAssertTrue(store.entries.isEmpty, "Do not save against an unresolved alias")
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
        await store.flush()
        XCTAssertTrue(store.entries.isEmpty, "Choosing Name still removes the saved choice")
        XCTAssertNil(preferences.array(forKey: "folderSortOrders-v1"), "Remote folder paths are not kept in the preferences file")
    }

    /// Earlier versions kept sort choices, and so remote folder paths, in the preferences file.
    @MainActor func testSortChoicesMoveFromPreferencesToAProtectedFileOutsideBackups() async throws {
        let directory = temporaryURL()
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let id = UUID()
        preferences.set([[id.uuidString + "|/srv/reports", "size"], ["malformed"]], forKey: "folderSortOrders-v1")
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        let store = FolderSortStore.shared(directory: directory, preferences: preferences)
        XCTAssertEqual(model.folderSortOrder(id, path: "/srv/reports"), .size, "An earlier choice is kept")
        await store.flush()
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
        await store.flush()
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, "Set again after each write")
        XCTAssertEqual(try JSONDecoder().decode([[String]].self, from: Data(contentsOf: file)), store.entries)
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
        let directory = temporaryURL()
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        let file = directory.appendingPathComponent("folder-sort-orders-v1.json")
        let saved = [[id.uuidString + "|/srv/saved", "size"]]
        try JSONEncoder().encode(saved).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }

        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        let store = FolderSortStore.shared(directory: directory, preferences: preferences)
        XCTAssertEqual(model.folderSortOrder(id, path: "/srv/saved"), .name)
        // A write while the existing file could not be read must not wipe the saved choices on disk.
        model.setFolderSortOrder(.kind, id: id, path: "/srv/new")
        await store.flush()

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(model.folderSortOrder(id, path: "/srv/saved"), .size, "Once readable, the store loads and recovers saved choices")
        XCTAssertEqual(model.folderSortOrder(id, path: "/srv/new"), .name)
        XCTAssertEqual(try JSONDecoder().decode([[String]].self, from: Data(contentsOf: file)), saved)
    }

    @MainActor func testSortAfterPartialListingPersistsAndCompleteListingKeepsTheLatestChoice() async throws {
        let directory = temporaryURL()
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        let store = FolderSortStore.shared(directory: directory, preferences: preferences)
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
        XCTAssertEqual(store.entries.last?.first,
                       id.uuidString + "|/Other", "Repeated partial/final listings must not rewrite choices or change their eviction order")
        // A quiet refresh can update the accepted listing's canonical path. The binding
        // always supplies that current path, rather than retaining an older one.
        sort.choose(.kind, canonicalPath: "/Retargeted")
        await store.flush()
        XCTAssertEqual(model.folderSortOrder(id, path: "/Retargeted"), .kind)
        XCTAssertEqual(model.folderSortOrder(id, path: path), .modified)
    }

    @MainActor func testEarlySortChoiceInDemoRemainsTemporary() async throws {
        let directory = temporaryURL()
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        let store = FolderSortStore.shared(directory: directory, preferences: preferences)
        await model.setDemo(true)
        let id = UUID(), path = "/Projects"
        var sort = FolderSortSelection(model: model, connectionID: id, canonicalPath: nil)
        sort.choose(.size, canonicalPath: nil)
        sort.receiveListing(at: path)
        XCTAssertEqual(sort.order, .size, "Demo still applies the user's current choice")
        XCTAssertEqual(model.folderSortOrder(id, path: path), .name)
        XCTAssertTrue(store.entries.isEmpty, "Resolving a Demo listing must not save a choice")
        XCTAssertEqual(FolderSortSelection(model: model, connectionID: id, canonicalPath: path).order, .name)
    }

    @MainActor func testSortChoicesAreRememberedPerFolderBoundedAndNeverInDemo() async throws {
        let directory = temporaryURL()
        let suite = "FolderBrowsingTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        let store = FolderSortStore.shared(directory: directory, preferences: preferences)
        let profile = ConnectionProfile(name: "Studio", host: "studio", username: "reader", identityID: UUID())
        let other = UUID()
        model.metadata.connections = [profile]
        try await model.metadataStore.save(model.metadata)

        XCTAssertEqual(model.folderSortOrder(profile.id, path: "/Projects"), .name)
        model.setFolderSortOrder(.size, id: profile.id, path: "/Projects")
        model.setFolderSortOrder(.kind, id: other, path: "/Projects")
        XCTAssertEqual(model.folderSortOrder(profile.id, path: "/Projects"), .size)
        XCTAssertEqual(model.folderSortOrder(profile.id, path: "/Projects/Reports"), .name, "Choices are per folder")
        XCTAssertEqual(model.folderSortOrder(other, path: "/Projects"), .kind, "and per connection")
        let relaunched = try AppModel(directory: directory, fileService: DemoRemoteFileService(delayNanoseconds: 0), preferences: preferences)
        XCTAssertEqual(relaunched.folderSortOrder(profile.id, path: "/Projects"), .size)

        model.setFolderSortOrder(.name, id: profile.id, path: "/Projects")
        XCTAssertEqual(store.entries.count, 1, "Name is stored as no entry")

        for index in 0..<(FolderSortStore.limit + 5) {
            model.setFolderSortOrder(.modified, id: profile.id, path: "/f\(index)")
        }
        XCTAssertEqual(store.entries.count, FolderSortStore.limit)
        XCTAssertEqual(model.folderSortOrder(other, path: "/Projects"), .name, "The least recently changed choice is dropped first")
        XCTAssertEqual(model.folderSortOrder(profile.id, path: "/f\(FolderSortStore.limit + 4)"), .modified)

        await store.flush()
        let file = directory.appendingPathComponent("folder-sort-orders-v1.json")
        XCTAssertEqual(try JSONDecoder().decode([[String]].self, from: Data(contentsOf: file)), store.entries)
        await model.removeConnection(profile)
        await store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(store.entries.isEmpty, "Deleting a connection forgets its folders")

        await model.setDemo(true)
        model.setFolderSortOrder(.size, id: profile.id, path: "/Projects")
        XCTAssertEqual(model.folderSortOrder(profile.id, path: "/Projects"), .name)
        XCTAssertTrue(store.entries.isEmpty, "Demo never writes sort choices")
        XCTAssertNil(preferences.array(forKey: "folderSortOrders-v1"))
    }

    @MainActor func testEditingAndRemovingConnectionsDeleteTheirIndexesWithoutAffectingAnotherConnection() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: DemoRemoteFileService(delayNanoseconds: 0))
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
        let directory = temporaryURL()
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

/// Hold revalidation in flight so the test can inspect the cached rows before the answer.
private actor FolderCheckService: FakeFileService, BackgroundFolderListing {
    private let holdPull: Bool
    private var pull: CheckedContinuation<DirectorySnapshot, Never>?
    init(holdPull: Bool = false) { self.holdPull = holdPull }
    var pulling: Bool { pull != nil }
    func finishPull(_ snapshot: DirectorySnapshot) {
        pull?.resume(returning: snapshot)
        pull = nil
    }
    private var check: CheckedContinuation<DirectorySnapshot?, Error>?
    var checking: Bool { check != nil }
    private(set) var foregroundReads = 0
    func listDirectoryInBackground(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot? {
        guard check == nil else {
            XCTFail("A second check would overwrite the pending answer")
            throw CancellationError()
        }
        do { return try await withCheckedThrowingContinuation { check = $0 } }
        catch {
            XCTAssertFalse(Task.isCancelled, "The failure must reach a live quiet check")
            throw error
        }
    }
    func answer(_ result: Result<DirectorySnapshot?, Error>) {
        guard let pending = check else { return XCTFail("No quiet check is waiting") }
        check = nil
        pending.resume(with: result)
    }
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot {
        foregroundReads += 1
        if holdPull { return await withCheckedContinuation { pull = $0 } }
        return .init(path: path, entries: [.init(name: "new", path: path + "/new", kind: .file)])
    }
}

@MainActor final class FolderControlsAndFreshnessTests: XCTestCase {
    private let profile = ConnectionProfile(name: "Studio", host: "studio.invalid", username: "reader", identityID: UUID())
    private let saved = DirectorySnapshot(path: "/p", entries: [.init(name: "old", path: "/p/old", kind: .file)])
    private let date = Date.now.addingTimeInterval(-180)

    /// As in PlaybackTests, ask SwiftUI to expose the same elements as it does to UI automation.
    private func describeViews() throws {
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
            ?? dlopen((ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] ?? "") + "/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let get = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
        let set = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled")), to: (@convention(c) (Int32) -> Void).self)
        let before = get()
        set(1); addTeardownBlock { set(before) }
    }
    private func elements(_ window: UIWindow) -> [NSObject] {
        var visited = Set<ObjectIdentifier>()
        func walk(_ object: NSObject) -> [NSObject] {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return [] }
            var children = (object.accessibilityElements ?? []).compactMap { $0 as? NSObject }
            let count = object.accessibilityElementCount()
            if children.isEmpty, count > 0, count < 500 {
                children = (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject }
            }
            if let view = object as? UIView { children += view.subviews }
            return [object] + children.flatMap(walk)
        }
        return walk(window)
    }
    private func show(_ model: AppModel, size: DynamicTypeSize = .large, width: CGFloat = 375) throws -> TestWindow {
        try describeViews()
        model.routes = [.folder(profile.id, "/p")]
        model.markConnected(profile.id)
        return try TestWindow.show(NavigationStack {
            FolderView(model: model, profile: profile, requestedPath: "/p")
        }.dynamicTypeSize(size), width: width, height: 667)
    }
    private func element(_ label: String, in window: UIWindow) -> NSObject? {
        elements(window).first { $0.accessibilityLabel == label }
    }

    func testFreshFolderHasAccessibleHeaderActionsAtLargestTextSize() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: DemoRemoteFileService(delayNanoseconds: 0))
        await model.load()
        model.cache(FolderListing(saved), id: profile.id, requestedPath: "/p")
        let window = try show(model, size: .accessibility5)
        defer { window.close() }
        let labels = ["Connection, Connected", "Upload", "Select"]
        try await waitUntil("header actions among \(self.elements(window).compactMap(\.accessibilityLabel))", within: .seconds(10)) {
            labels.allSatisfy { self.element($0, in: window) != nil }
        }
        let buttons = try labels.map { try XCTUnwrap(element($0, in: window)) }
        XCTAssertTrue(buttons[0].accessibilityHint?.contains("Disconnect") == true)
        for button in buttons {
            XCTAssertTrue(button.accessibilityTraits.contains(.button))
            XCTAssertTrue(window.bounds.contains(button.accessibilityFrame), "\(button.accessibilityFrame)")
            XCTAssertGreaterThanOrEqual(button.accessibilityFrame.width, 44)
        }
        XCTAssertFalse(buttons[0].accessibilityFrame.intersects(buttons[1].accessibilityFrame))
        XCTAssertFalse(buttons[1].accessibilityFrame.intersects(buttons[2].accessibilityFrame))
        XCTAssertFalse(elements(window).contains { $0.accessibilityLabel?.contains("Cached listing") == true })
        XCTAssertTrue(buttons[2].accessibilityActivate())
        try await waitUntil("selection mode", within: .seconds(10)) { self.element("Done", in: window) != nil }
    }

    /// Both header menus use the same actions as Folder actions. SwiftUI won't open a menu
    /// through accessibilityActivate in a hosted test, so resolve its items as FolderArrivalTests does.
    private func actions(in element: UIMenuElement) -> [UIAction] {
        if let action = element as? UIAction { return [action] }
        if let menu = element as? UIMenu { return menu.children.flatMap(actions) }
        guard let later = element as? UIDeferredMenuElement,
              let block = later.value(forKeyPath: "elementProvider._providerBlock") else { return [] }
        typealias Provider = @convention(block) (@escaping @convention(block) ([UIMenuElement]) -> Void) -> Void
        var made: [UIMenuElement] = []
        unsafeBitCast(block as AnyObject, to: Provider.self)({ made = $0 })
        return made.flatMap(actions)
    }

    private func folderActions(in window: UIWindow) throws -> [UIAction] {
        let item = try XCTUnwrap(window.views(UINavigationBar.self).first?.topItem)
        let menu = try XCTUnwrap(item.trailingItemGroups.flatMap(\.barButtonItems).compactMap(\.menu).first)
        return actions(in: menu)
    }

    func testNarrowWorkspaceColumnOffersAllThreeUploadSources() async throws {
        let model = try AppModel(directory: temporaryURL())
        await model.load()
        // A fresh, files-only listing avoids both a connection and any folder prefetch.
        model.cache(FolderListing(saved), id: profile.id, requestedPath: "/p")
        let window = try show(model, width: 260)
        defer { window.close() }
        try await waitUntil("narrow header") { self.element("Upload", in: window) != nil }
        let titles = try folderActions(in: window).map(\.title)
        for title in ["Upload Files…", "Upload Photos…", "Upload Folder…"] {
            XCTAssertTrue(titles.contains(title), "\(title) among \(titles)")
        }
        for title in ["Connection, Connected", "Upload", "Select"] {
            let button = try XCTUnwrap(element(title, in: window))
            XCTAssertTrue(window.bounds.contains(button.accessibilityFrame), "\(title) \(button.accessibilityFrame)")
        }
    }

    func testSharedHeaderActionsOfferSupportedUploadsAndDisconnectInDemo() async throws {
        let model = try AppModel(directory: temporaryURL(), fileService: DemoRemoteFileService(delayNanoseconds: 0))
        await model.load()
        await model.setDemo(true)
        model.cache(FolderListing(saved), id: profile.id, requestedPath: "/p")
        let window = try show(model)
        defer { window.close() }
        try await waitUntil("Demo header") {
            self.element("Connection, Demo", in: window) != nil && self.element("Upload", in: window) != nil
        }
        let choices = try folderActions(in: window)
        let titles = choices.map(\.title)
        XCTAssertTrue(titles.contains("Upload Files…"), "\(titles)")
        XCTAssertTrue(titles.contains("Upload Photos…"))
        XCTAssertFalse(titles.contains("Upload Folder…"))
        XCTAssertTrue(titles.contains("Connection Details"))
        let disconnect = try XCTUnwrap(choices.first { $0.title == "Disconnect" })
        disconnect.performWithSender(nil, target: nil)
        try await waitUntil("return to Home") { model.routes.isEmpty }
    }

    private func startPull(in window: UIWindow, service: FolderCheckService) async throws -> UIRefreshControl {
        try await waitUntil("the folder refresh control") { window.views(UICollectionView.self).first?.refreshControl != nil }
        let control = try XCTUnwrap(window.views(UICollectionView.self).first?.refreshControl)
        control.beginRefreshing()
        control.sendActions(for: .valueChanged)
        try await waitUntil("the suspended pull") { await service.pulling }
        return control
    }

    func testPostEditListingWinsWhenThePreEditPullFinishesLast() async throws {
        try await checkOverlappingEdit(pullFirst: false)
    }

    func testPreEditPullCannotPublishWhileThePostEditCheckIsPending() async throws {
        try await checkOverlappingEdit(pullFirst: true)
    }

    private func checkOverlappingEdit(pullFirst: Bool) async throws {
        let service = FolderCheckService(holdPull: true)
        let model = try AppModel(directory: temporaryURL(), fileService: service)
        model.cache(FolderListing(saved, loadedAt: date), id: profile.id, requestedPath: "/p")
        let window = try show(model)
        defer { window.close() }
        let control = try await startPull(in: window, service: service)
        model.itemsChanged(on: profile.id, in: ["/p"])
        try await waitUntil("the post-edit check") { await service.checking }

        func cached() -> FolderListing? { model.cachedListing(profile.id, path: "/p") }
        func finishPull() async throws {
            await service.finishPull(.init(path: "/p", entries: [.init(name: "stale", path: "/p/stale", kind: .file)]))
            try await waitUntil("pull completion") { !control.isRefreshing }
        }
        if pullFirst {
            try await finishPull()
            XCTAssertEqual(cached()?.loadedAt, date)
            XCTAssertEqual(cached()?.rows.first?.id, "/p/old")
        }
        await service.answer(.success(.init(path: "/p", entries: [.init(name: "edited", path: "/p/edited", kind: .file)])))
        try await waitUntil("the edited listing") {
            cached()?.rows.first?.id == "/p/edited" && self.element("edited, File", in: window) != nil
        }
        let published = try XCTUnwrap(cached()).loadedAt
        if !pullFirst { try await finishPull() }
        XCTAssertEqual(cached()?.loadedAt, published)
        XCTAssertEqual(cached()?.rows.first?.id, "/p/edited")
        XCTAssertNotNil(element("edited, File", in: window))
        XCTAssertNil(element("Retry", in: window))
    }

    private struct Arrival: RemoteFileUploading {
        func uploadFile(profile: ConnectionProfile, request: UploadRequest, source: any TransferSource,
                        started: @escaping UploadStartHandler, progress: @escaping DownloadProgressHandler) async throws -> RemoteEntry {
            let version = try await source.describe()
            await started(version, 0)
            try await source.send(from: 0, expecting: version) { _ in }
            return .init(name: request.name, path: request.directory + "/" + request.name, kind: .file, size: version.size)
        }
        func removePartialUpload(profile: ConnectionProfile, directory: String, partialName: String, restoring name: String?) async throws {}
    }

    func testLateQuietFailureCannotCoverANewerSuccessfulPull() async throws {
        let service = FolderCheckService(holdPull: true)
        let model = try AppModel(directory: temporaryURL(), fileService: service)
        await model.load()
        let queue = try XCTUnwrap(model.transfers)
        model.cache(FolderListing(saved, loadedAt: date), id: profile.id, requestedPath: "/p")
        model.itemsChanged(on: profile.id, in: ["/p"])
        let window = try show(model)
        defer { window.close() }
        try await waitUntil("the post-edit check") { await service.checking }
        let control = try await startPull(in: window, service: service)
        await service.finishPull(.init(path: "/p", entries: [.init(name: "new", path: "/p/new", kind: .file)]))
        try await waitUntil("the newer pull to publish") {
            !control.isRefreshing && self.element("new, File", in: window) != nil
        }
        let published = try XCTUnwrap(model.cachedListing(profile.id, path: "/p")).loadedAt
        await service.answer(.failure(RemoteFileError.connectionEnded))

        // keepListed processes arrivals serially. Hold the next answer so the first
        // failure has been handled but a later success cannot have cleared its banner.
        let file = try temporaryFolder().appendingPathComponent("arrival")
        try Data("arrival".utf8).write(to: file)
        try await queue.enqueueUpload(consuming: file, named: "arrival", to: profile, directory: "/p", service: Arrival())
        try await waitUntil("the next quiet check after the failure") { await service.checking }
        model.connectionStates[profile.id] = "Connecting…"
        try await waitUntil("the next render") { self.element("Connection, Connecting…", in: window) != nil }
        let cached = try XCTUnwrap(model.cachedListing(profile.id, path: "/p"))
        XCTAssertEqual(cached.loadedAt, published)
        XCTAssertEqual(cached.rows.first?.id, "/p/new")
        XCTAssertNotNil(element("new, File", in: window))
        XCTAssertNil(element("Retry", in: window))
        XCTAssertFalse(elements(window).contains { $0.accessibilityLabel?.contains("Cached listing") == true })

        let arrival = RemoteEntry(name: "arrival", path: "/p/arrival", kind: .file)
        await service.answer(.success(.init(path: "/p", entries: cached.rows.map(\.entry) + [arrival])))
        try await waitUntil("the arrival to publish") { self.element("arrival, File", in: window) != nil }
    }

    func testFailedQuietCheckPreservesAgeAndRetryReplacesTheCachedRows() async throws {
        let service = FolderCheckService()
        let model = try AppModel(directory: temporaryURL(), fileService: service)
        model.cache(FolderListing(saved, loadedAt: date), id: profile.id, requestedPath: "/p")
        model.itemsChanged(on: profile.id, in: ["/p"])
        let window = try show(model, size: .accessibility5)
        defer { window.close() }
        try await waitUntil("quiet check") { await service.checking }
        try await waitUntil("cached timestamp among \(self.elements(window).compactMap(\.accessibilityLabel))", within: .seconds(10)) {
            self.elements(window).contains { $0.accessibilityLabel?.hasPrefix("Cached listing. Updated") == true }
        }
        XCTAssertNil(element("Retry", in: window))
        await service.answer(.failure(RemoteFileError.connectionEnded))
        let message = "Showing cached listing — couldn’t refresh."
        try await waitUntil("refresh failure", within: .seconds(10)) {
            self.element(message, in: window) != nil && self.element("Retry", in: window) != nil
        }
        XCTAssertEqual(model.cachedListing(profile.id, path: "/p")?.loadedAt, date)
        XCTAssertNil(model.errorMessage)
        let retry = try XCTUnwrap(element("Retry", in: window))
        XCTAssertTrue(window.bounds.contains(retry.accessibilityFrame), "\(retry.accessibilityFrame)")
        XCTAssertTrue(retry.accessibilityActivate())
        try await waitUntil("new listing and cleared failure", within: .seconds(10)) {
            model.cachedListing(self.profile.id, path: "/p")?.rows.first?.id == "/p/new"
                && self.element(message, in: window) == nil && self.element("Retry", in: window) == nil
        }
        let reads = await service.foregroundReads
        XCTAssertEqual(reads, 1)
        XCTAssertGreaterThan(try XCTUnwrap(model.cachedListing(profile.id, path: "/p")).loadedAt, date)
    }

    func testUnchangedAnswerRenewsTheTimestampAndClearsCachedStatus() async throws {
        let service = FolderCheckService()
        let model = try AppModel(directory: temporaryURL(), fileService: service)
        model.cache(FolderListing(saved, loadedAt: date), id: profile.id, requestedPath: "/p")
        model.itemsChanged(on: profile.id, in: ["/p"])
        let window = try show(model)
        defer { window.close() }
        try await waitUntil("quiet check") { await service.checking }
        await service.answer(.success(saved))
        try await waitUntil("renewed cache") {
            model.isListingFresh(self.profile.id, path: "/p")
                && !self.elements(window).contains { $0.accessibilityLabel?.contains("Cached listing") == true }
        }
        XCTAssertGreaterThan(try XCTUnwrap(model.cachedListing(profile.id, path: "/p")).loadedAt, date)
        XCTAssertNil(element("Retry", in: window))
    }
}
#endif
