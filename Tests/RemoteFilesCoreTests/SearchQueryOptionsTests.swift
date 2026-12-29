import XCTest
@testable import RemoteFilesCore

final class SearchQueryOptionsTests: XCTestCase {
    func testRejectionPicksLongestEligibleASCIITokenWithoutChangingThePhrase() throws {
        let query = " café\tlongest\r\n" + String(repeating: "z", count: 65) + " foo "
        let filter = try XCTUnwrap(ASCIIRejection(query, sensitive: false))
        XCTAssertEqual(filter.query, "longest")
        XCTAssertTrue(filter.excludes("only short words"))
        XCTAssertFalse(filter.excludes("LONGEST"))
        XCTAssertTrue(try XCTUnwrap(ASCIIRejection(query, sensitive: true)).excludes("LONGEST"))
        XCTAssertNil(ASCIIRejection("東京 café \t", sensitive: false))
        XCTAssertNil(ASCIIRejection("a\u{0}b", sensitive: false))
        XCTAssertFalse(try XCTUnwrap(ASCIIRejection("a kelvin", sensitive: false)).excludes("a Kelvin"))
    }

    func testLiteralMatchingAndCaseSensitivity() {
        let text = "Find NEEDLE and a.*b literally"
        XCTAssertNotNil(SearchQueryOptions().range(in: text, query: "needle"))
        XCTAssertNil(SearchQueryOptions(caseSensitive: true).range(in: text, query: "needle"))
        XCTAssertNotNil(SearchQueryOptions(caseSensitive: true).range(in: text, query: "NEEDLE"))
        XCTAssertNotNil(SearchQueryOptions().range(in: text, query: "a.*b"))
        XCTAssertNil(SearchQueryOptions().range(in: text, query: "a.+b"))
        XCTAssertNil(SearchQueryOptions().range(in: text, query: ""))
    }

    func testWholeWordSkipsEmbeddedMatchesAndUsesUnicodeBoundaries() {
        let options = SearchQueryOptions(wholeWord: true)
        let text = "needles _needle needle_ 2needle needle2 éneedle needleé [NEEDLE]"
        let match = options.range(in: text, query: "needle")
        XCTAssertEqual(match.map { String(text[$0]) }, "NEEDLE")
        XCTAssertNotNil(options.range(in: "東京", query: "東京"))
        XCTAssertNil(options.range(in: "東京都", query: "東京"))
        XCTAssertNotNil(options.range(in: "👋needle✨", query: "needle"))
        XCTAssertNotNil(options.range(in: "needle", query: "needle"))
        XCTAssertNil(options.range(in: "needle\u{301}", query: "needle"))
    }

    func testEditingExtensionsUpdatesOnlyThatCopyOfTheQuery() {
        let report = RemoteEntry(name: "Report.MD", path: "/Report.MD", kind: .file)
        let original = SearchQueryOptions(fileExtension: " .Md, md, .TXT. , ")
        var edited = original
        edited.fileExtension = "pdf"
        XCTAssertFalse(edited.accepts(report))
        XCTAssertEqual(edited, SearchQueryOptions(fileExtension: "pdf"))
        XCTAssertEqual(original.extensions, ["md", "txt"])
        XCTAssertTrue(original.accepts(report))

        edited.fileExtension.append(", .md")
        XCTAssertTrue(edited.accepts(report))
        for empty in ["  , ... ", ""] {
            edited.fileExtension = empty
            XCTAssertTrue(edited.extensions.isEmpty)
            XCTAssertTrue(edited.accepts(.init(name: "folder", path: "/folder", kind: .directory)))
            XCTAssertEqual(edited.fileExtension, empty)
        }
    }

    func testExtensionFilterAcceptsFilesOnlyAndNormalizesUserInput() {
        let options = SearchQueryOptions(fileExtension: " .Md ")
        XCTAssertTrue(options.accepts(.init(name: "Report.MD", path: "/Report.MD", kind: .file)))
        XCTAssertFalse(options.accepts(.init(name: "Report.txt", path: "/Report.txt", kind: .file)))
        XCTAssertFalse(options.accepts(.init(name: "Report.md", path: "/Report.md", kind: .directory)))
        XCTAssertFalse(options.accepts(.init(name: "Report.md", path: "/Report.md", kind: .symlink)))
        XCTAssertTrue(SearchQueryOptions().accepts(.init(name: "folder", path: "/folder", kind: .directory)))
    }
}
