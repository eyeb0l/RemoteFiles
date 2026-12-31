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

    /// Saved searches skip a document unless the system's search could match something in it.
    /// Compares the answers it gets about single characters with searches of text holding all of them.
    func testRejectionKnowsEveryCharacterTheSystemAcceptsForASCII() throws {
        // Han, Hangul and private-use characters have no ASCII equivalents and would take most of the time.
        let skipped: [ClosedRange<UInt32>] = [0x4E00...0x9FFF, 0xAC00...0xD7A3, 0xE000...0xF8FF, 0x20000...0x3FFFF, 0xE1000...0x10FFFF]
        let scalars = (128...0x10FFFF).compactMap { (value: UInt32) -> Unicode.Scalar? in
            guard !skipped.contains(where: { $0.contains(value) }), let scalar = Unicode.Scalar(value),
                  scalar.properties.generalCategory != .unassigned, !scalar.properties.isIdeographic else { return nil }
            return scalar
        }
        XCTAssertGreaterThan(scalars.count, 30_000)
        var accepted: Set<Unicode.Scalar> = []
        func check(_ scalar: Unicode.Scalar, for query: String, sensitive: Bool) throws {
            accepted.insert(scalar)
            // The texts below are too short to ask about it themselves.
            var questions = 1
            let equivalents = sensitive ? ASCIIEquivalents.caseSensitive : .caseInsensitive
            XCTAssertEqual(equivalents.contains(scalar.value, questions: &questions), true, "\(query) and U+\(String(scalar.value, radix: 16))")
            let filter = try XCTUnwrap(ASCIIRejection(query, sensitive: sensitive))
            for near in ["\(scalar)", "é\(scalar)é", "x\n(\(scalar))\r\n", "\(scalar)\u{301} \(scalar)"] {
                XCTAssertFalse(filter.excludes(near), "\(query) and U+\(String(scalar.value, radix: 16))")
            }
        }
        let text = scalars.map { String(Character($0)) }.joined(separator: " ")
        for sensitive in [false, true] {
            let options = SearchQueryOptions(caseSensitive: sensitive)
            // Every character for each printable ASCII one. Capitals add nothing when case is ignored.
            for value in UInt8(33)...126 where sensitive || !(65...90).contains(value) {
                let query = String(Character(Unicode.Scalar(value)))
                var from = text.startIndex
                while let found = options.range(in: text, query: query, from: from) {
                    for scalar in text[found].unicodeScalars { try check(scalar, for: query, sensitive: sensitive) }
                    from = found.upperBound
                }
            }
            // And for the ASCII text that its own case or compatibility mappings spell, such as "ffi".
            for scalar in scalars {
                let letter = String(Character(scalar)), properties = scalar.properties
                for query in Set([properties.lowercaseMapping, properties.uppercaseMapping, properties.titlecaseMapping,
                                  letter.decomposedStringWithCompatibilityMapping, letter.folding(options: .caseInsensitive, locale: nil)])
                where query.utf8.count > 1 && query.utf8.allSatisfy({ (33...126).contains($0) }) && options.range(in: letter, query: query) != nil {
                    try check(scalar, for: query, sensitive: sensitive)
                }
            }
        }
        // These have always matched. A later system may accept others.
        XCTAssertTrue(accepted.isSuperset(of: "ßſ\u{37E}ẞ\u{1FEF}\u{212A}ﬀﬁﬂﬃﬄﬅﬆ".unicodeScalars))
        // Asking about more than it accepts would only cost time, so a few are enough.
        var questions = 100
        for scalar in "éčžșя保한’—\u{301}\u{AD}\u{200D}\u{0}\u{7F}👩".unicodeScalars
        where !accepted.contains(scalar) && SearchQueryOptions().range(in: "a\(scalar)b", query: "ab") == nil {
            XCTAssertEqual(ASCIIEquivalents.caseInsensitive.contains(scalar.value, questions: &questions), false, "U+\(String(scalar.value, radix: 16))")
        }
    }

    /// A system whose search also ignores accents and width stands in for a later one with other rules.
    func testRejectionFollowsASystemThatAcceptsOtherCharacters() throws {
        for base in [String.CompareOptions.caseInsensitive, []] {
            let later = ASCIIEquivalents(base.union([.diacriticInsensitive, .widthInsensitive]))
            let padding = String(repeating: " -", count: 1_000)
            for (words, query) in [("un café noir", "cafe"), ("cafe\u{301}s", "cafes"), ("ｚｅｂｒａ", "zebra"), ("a zébra", "zebra")] {
                let text = words + padding
                XCTAssertNotNil(text.range(of: query, options: later.options), words)
                XCTAssertFalse(try XCTUnwrap(ASCIIRejection(query, sensitive: base.isEmpty, equivalents: later)).excludes(text), words)
                let matches = text.range(of: query, options: base) != nil
                XCTAssertEqual(try XCTUnwrap(ASCIIRejection(query, sensitive: base.isEmpty)).excludes(text), !matches, words)
            }
            XCTAssertTrue(try XCTUnwrap(ASCIIRejection("zebra", sensitive: base.isEmpty, equivalents: later)).excludes("un café noir" + padding))
        }
    }

    func testRejectionLeavesTextWithManyNewCharactersToTheFullSearch() throws {
        let filter = try XCTUnwrap(ASCIIRejection("zebra", sensitive: false, equivalents: ASCIIEquivalents(.caseInsensitive)))
        let text = String(String.UnicodeScalarView((0x4E00..<0x5000).compactMap { Unicode.Scalar($0 as UInt32) }))
        let limit = text.utf8.count / 256
        // Each search learns a few more, so the last of them passes over the text.
        let searches = (text.unicodeScalars.count + limit - 1) / limit
        for _ in 1..<searches { XCTAssertFalse(filter.excludes(text)) }
        XCTAssertTrue(filter.excludes(text))
        XCTAssertFalse(filter.excludes(text + "zebra"))
        XCTAssertFalse(filter.excludes("é"))
    }

    func testRejectionPassesOverAccentedTextHoweverMuchThereIs() throws {
        let filter = try XCTUnwrap(ASCIIRejection("zebra", sensitive: false))
        for word in ["été ", "e\u{301}te\u{301}\r\n", "“word”—’s ", "сервер\t", "保存", "שלום ", "👩\u{200D}🔬", "\u{FEFF}\u{AD}"] {
            let text = String(repeating: word, count: 2_000)
            XCTAssertTrue(filter.excludes(text), word)
            for end in ["zebra", "\u{301}zebra", "é-ZEBRA’s", "zebra\u{301} zebra"] { XCTAssertFalse(filter.excludes(text + end), word + end) }
        }
        // Text full of characters that stand for ASCII ones, and very long words with any, still get the full search.
        XCTAssertTrue(filter.excludes(String(repeating: "groß ", count: 128)))
        XCTAssertFalse(filter.excludes(String(repeating: "groß ", count: 129)))
        XCTAssertTrue(filter.excludes("ß" + String(repeating: "x", count: 1_022)))
        XCTAssertFalse(filter.excludes("ß" + String(repeating: "x", count: 1_023)))
    }

    /// Whole rows, their order and the counts, against the same matcher run on every document.
    func testSavedResultsAreThoseOfTheMatcherWithoutTheRejection() throws {
        var state: UInt64 = 0x5AFE_7E87
        func pick(_ count: Int) -> Int { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return Int(state % UInt64(count)) }
        let words = ["test", "latest", "STATION", "task_id", "kiosk", "book", "off", "file", "fluff", "class", "a;b", "x`y", "2nd", "été", "e\u{301}te\u{301}",
                     "préstation", "te\u{301}st", "test\u{301}", "s\u{200D}t", "s\u{AD}t", "ſtation", "lateſt", "Straße", "GROẞ", "\u{212A}iosk", "boo\u{212A}", "a\u{37E}b", "x\u{1FEF}y",
                     "o\u{FB00}", "\u{FB01}le", "\u{FB02}u\u{FB00}", "a\u{FB03}x", "a\u{FB04}x", "\u{FB05}ation", "te\u{FB06}", "\u{FB06}\u{301}", "сервер", "τεστ", "保存した文書", "東京", "שלום", "مرحبا", "\u{600}st",
                     "👩\u{200D}🔬", "👋🏽", "“test”", "—st—", "don’t", "\u{0}st", "st\u{0}"]
        let joins = [" ", " ", " ", " ", "\n", "\r\n", "\r", "\t", "", "-", "_", ". ", "(", ")", "/", "\u{A0}", "\u{2028}", "\u{85}", "\u{B}", " \u{301}", "\u{200F}"]
        func text(_ count: Int) -> String { (0..<count).reduce(into: "") { out, _ in out += words[pick(words.count)] + joins[pick(joins.count)] } }
        var texts = (0..<200).map { _ in text(1 + pick(12)) } + (0..<6).map { _ in text(400) }
        // The one match is far into a long word, on either side of a length limit, or beside a separator.
        for length in [900, 1_019, 1_020, 1_022, 1_024, 3_000] {
            for filler in ["é", "保", "x"] { for end in ["\u{212A}iosk", "ſtation", "kiosk", "station"] { texts.append(String(repeating: filler, count: length / filler.utf8.count) + end) } }
        }
        for join in joins { texts += ["é\(join)\u{212A}iosk\(join)é", "ſtation\(join)", "\(join)te\u{FB06}"] }
        let documents = texts.enumerated().map {
            SearchIndexDocument(entry: .init(name: "\($0).txt", path: "/r/\($0).txt", kind: .file), segments: [.init(text: $1)], isTruncated: false)
        }
        // Otherwise the short ones would leave their new characters, and so themselves, to the full search.
        for scalar in Set(texts.joined().unicodeScalars) {
            for equivalents in [ASCIIEquivalents.caseSensitive, .caseInsensitive] {
                var questions = 1
                XCTAssertNotNil(equivalents.contains(scalar.value, questions: &questions))
            }
        }
        let snapshot = SearchIndexSnapshot(documents: documents, includeHidden: false, extraction: .init(), isPartial: false)
        var queries = ["st", "station", "kiosk", "k", "s", "ss", "ff", "ffi", "fl", "file", "off", "strasse", "gross", "a;b", "x`y", ";", "`", "test", "-st", "st-", " st", "st ", "test file", "été kiosk", "zebra"]
        for _ in 0..<15 {
            let from = Array(texts[pick(texts.count)].unicodeScalars), at = pick(from.count)
            queries.append(String(String.UnicodeScalarView(from[at..<min(from.count, at + 1 + pick(9))])))
        }
        for query in queries {
            for sensitive in [false, true] {
                for whole in [false, true] {
                    let options = SearchQueryOptions(caseSensitive: sensitive, wholeWord: whole)
                    let expected = documents.compactMap { RemoteFolderSearch.firstMatch(in: $0.segments[0].text, query: query, entry: $0.entry, options: options) }
                    let found = try RemoteFolderSearch.indexedContents(matching: query, snapshot: snapshot, includeHidden: false, options: options)
                    XCTAssertEqual(found.contentMatches.map { "\($0)" }, expected.map { "\($0)" }, "\(query.debugDescription), \(options)")
                    XCTAssertEqual(found.filesSearched, documents.count)
                }
            }
        }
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
