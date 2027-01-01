import Foundation
import XCTest
@testable import RemoteFilesCore

final class DocumentPolicyTests: XCTestCase {
    func testMarkdownAndUTF8TextKinds() {
        XCTAssertEqual(DocumentPolicy.decode(Data("# Résumé 🪴".utf8), filename: "Agent Report.MD"), .text("# Résumé 🪴", markdown: true))
        for filename in ["main.swift", "config.toml", ".env", "Dockerfile", "notes.txt", "index.html", "malformed.json"] {
            XCTAssertEqual(DocumentPolicy.decode(Data("hello\n\t世界".utf8), filename: filename), .text("hello\n\t世界", markdown: false))
        }
        XCTAssertEqual(DocumentPolicy.decode(Data("%PDF text".utf8), filename: "report.pdf"), .unsupportedFileType)
    }

    func testHTMLRoutingPreservesOriginalSourceAndLimits() {
        let source = "<!doctype html>\r\n<h1>café 東京</h1>\n<script>example()</script>\n"
        for name in ["index.html", "PAGE.HTM", "preview.HTML"] {
            XCTAssertEqual(DocumentPolicy.kind(filename: name), .html)
            XCTAssertEqual(DocumentPolicy.decode(Data(source.utf8), filename: name), .text(source, markdown: false))
            XCTAssertEqual(DocumentPolicy.decode(Data(source.utf8), filename: name, maxBytes: 4), .tooLarge)
            XCTAssertEqual(DocumentPolicy.decode(Data([0xff, 0xfe]), filename: name), .unsupportedEncodingOrBinary)
        }
        XCTAssertEqual(DocumentPolicy.kind(filename: "index.html.exe"), .unsupported)
    }

    func testStandaloneImagePDFAndAdditionalTextKinds() {
        for name in ["photo.JPG", "shot.png", "phone.HEIC", "animation.gif", "scan.tiff", "web.webp", "bitmap.bmp"] {
            XCTAssertEqual(DocumentPolicy.kind(filename: name), .image, name)
            XCTAssertEqual(DocumentPolicy.decode(Data("not image bytes".utf8), filename: name), .unsupportedFileType)
        }
        XCTAssertEqual(DocumentPolicy.kind(filename: "REPORT.PDF"), .pdf)
        XCTAssertEqual(DocumentPolicy.kind(filename: "report.pdf.exe"), .unsupported)
        for name in ["changes.diff", "fix.patch", "notebook.ipynb", "settings.cfg", "main.tf"] {
            XCTAssertEqual(DocumentPolicy.decode(Data("text".utf8), filename: name), .text("text", markdown: false), name)
        }
    }

    func testAudioVideoRoutingAndNoTextOrPlaylistFallback() {
        for name in ["clip.MP4", "clip.m4v", "clip.mov", "clip.3gp", "clip.3g2"] {
            XCTAssertEqual(DocumentPolicy.kind(filename: name), .video, name)
            XCTAssertEqual(DocumentPolicy.decode(Data("text".utf8), filename: name), .unsupportedFileType)
        }
        for ext in ["mp3", "m4a", "m4b", "aac", "wav", "wave", "aif", "aiff", "aifc", "caf", "flac", "ac3", "eac3"] {
            let name = "Recording.\(ext.uppercased())"
            XCTAssertEqual(DocumentPolicy.kind(filename: name), .audio, name)
            XCTAssertEqual(DocumentPolicy.decode(Data("text".utf8), filename: name), .unsupportedFileType)
        }
        for name in ["clip.mp4.exe", "audio.mp3.zip", "stream.m3u8", "stream.m3u", "list.pls"] {
            XCTAssertEqual(DocumentPolicy.kind(filename: name), .unsupported, name)
        }
    }

    func testEmptyBOMBinaryAndInvalidEncodingAreDeliberateStates() {
        XCTAssertEqual(DocumentPolicy.decode(Data(), filename: "empty.md"), .empty)
        XCTAssertEqual(DocumentPolicy.decode(Data([0xEF, 0xBB, 0xBF]), filename: "empty.txt"), .empty)
        XCTAssertEqual(DocumentPolicy.decode(Data([0xEF, 0xBB, 0xBF, 0x41]), filename: "a.txt"), .text("A", markdown: false))
        XCTAssertEqual(DocumentPolicy.decode(Data([0xFF, 0xFE, 0x41, 0x00]), filename: "utf16.txt"), .unsupportedEncodingOrBinary)
        XCTAssertEqual(DocumentPolicy.decode(Data([0xC3, 0x28]), filename: "bad.md"), .unsupportedEncodingOrBinary)
        XCTAssertEqual(DocumentPolicy.decode(Data([0x41, 0x00, 0x42]), filename: "binary.txt"), .unsupportedEncodingOrBinary)
        XCTAssertEqual(DocumentPolicy.decode(Data([0x41, 0x1B, 0x42]), filename: "escape.log"), .unsupportedEncodingOrBinary)
        XCTAssertEqual(DocumentPolicy.decode(Data(" \n".utf8), filename: "blank.txt"), .text(" \n", markdown: false))
    }

    func testPreviewByteBoundaryAndCustomLimit() {
        XCTAssertEqual(DocumentPolicy.decode(Data("1234".utf8), filename: "a.txt", maxBytes: 4), .text("1234", markdown: false))
        XCTAssertEqual(DocumentPolicy.decode(Data("12345".utf8), filename: "a.txt", maxBytes: 4), .tooLarge)
        XCTAssertEqual(DocumentPolicy.decode(Data(repeating: 0x41, count: DocumentPolicy.previewByteLimit + 1), filename: "a.md"), .tooLarge)
    }

    func testOnlyAbsoluteHTTPLinksWithoutCredentialsAreAllowed() {
        for value in ["https://example.com/report?q=1#findings", "http://localhost:8080/report", "HTTPS://example.com"] {
            XCTAssertTrue(DocumentPolicy.allowsExternalLink(URL(string: value)!), value)
        }
        for value in ["javascript:alert(1)", "data:text/html,test", "file:///etc/passwd", "mailto:a@example.com", "ssh://mac",
                      "../report.md", "/report.md", "#section", "//example.com/report", "https:report", "https://user:secret@example.com"] {
            XCTAssertFalse(DocumentPolicy.allowsExternalLink(URL(string: value)!), value)
        }
        XCTAssertFalse(DocumentPolicy.allowsExternalLink(URL(string: "report", relativeTo: URL(string: "https://example.com")!)!))
    }

    func testTextNeverHoldsImageURLsAndUnsafeLinksLoseActions() throws {
        let markdown = """
        ![External alt](https://example.invalid/should-never-load.png)
        ![Local alt](file:///private/secret.png)
        ![Relative alt](images/report.png)
        ![](data:image/png;base64,aGVsbG8=)

        [Allowed](https://example.com) [Relative](other.md) [Unsafe](javascript:alert%281%29)
        """
        var texts: [AttributedString] = [], images: [String] = []
        for part in try DocumentTextIndex(text: markdown, markdown: true).parts {
            switch part.content {
            case .text(let text): texts.append(text)
            case .image(let reference, _): images.append(reference)
            }
        }
        // Each image is a part of its own, which the app loads by its own rules; the text names none.
        XCTAssertEqual(images, ["https://example.invalid/should-never-load.png", "file:///private/secret.png",
                                "images/report.png", "data:image/png;base64,aGVsbG8="])
        XCTAssertFalse(texts.contains { $0.runs.contains { $0.imageURL != nil } })
        XCTAssertEqual(texts.flatMap { $0.runs.compactMap(\.link) }.map(\.absoluteString), ["https://example.com", "other.md"])
    }

    private func assertLimit(_ expected: MarkdownLimitError, _ source: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try DocumentPolicy.prepareMarkdown(source), file: file, line: line) {
            XCTAssertEqual($0 as? MarkdownLimitError, expected, file: file, line: line)
        }
        // The reader's text index uses the same preparation, so it renders nothing.
        let index = try? DocumentTextIndex(text: source, markdown: true)
        XCTAssertEqual(index?.isSourceOnly, true, file: file, line: line)
        XCTAssertEqual(index?.parts.count, 0, file: file, line: line)
    }

    /// The renderer nests one view per block level, and a few hundred overflow its stack.
    func testDeeplyNestedBlocksAreNotRendered() throws {
        let quotes = { (depth: Int) in String(repeating: ">", count: depth) + " quoted" }
        XCTAssertNoThrow(try DocumentPolicy.prepareMarkdown(quotes(MarkdownLimits.maximumDepth - 1)))
        assertLimit(.tooDeeplyNested, quotes(MarkdownLimits.maximumDepth))
        assertLimit(.tooDeeplyNested, quotes(500))
        assertLimit(.tooDeeplyNested, "Before\n\n" + quotes(100_000) + "\n\nAfter")
        assertLimit(.tooDeeplyNested, (0..<40).map { String(repeating: "  ", count: $0) + "- item" }.joined(separator: "\n"))
        // Ten lists inside one another, each item quoted: deep for writing, and well within the limit.
        let nested = (0..<10).map { String(repeating: "  ", count: $0) + "- item \($0)" }.joined(separator: "\n")
        XCTAssertNoThrow(try DocumentPolicy.prepareMarkdown(nested + "\n\n> - > quoted list"))
        // A source view shows the same text whatever its structure.
        guard case .text(_, markdown: true, _) = DocumentPolicy.decode(Data(quotes(500).utf8), filename: "deep.md") else {
            return XCTFail("Decoding is unaffected")
        }
    }

    func testTablesWiderThanTheLimitAreNotParsed() throws {
        func table(columns: Int) -> String {
            let row = "|" + String(repeating: "a|", count: columns)
            return [row, "|" + String(repeating: "-|", count: columns), row].joined(separator: "\n")
        }
        let widest = try DocumentPolicy.prepareMarkdown(table(columns: MarkdownLimits.maximumBarsPerLine - 1)).document
        XCTAssertTrue(widest.runs.contains { run in
            run.presentationIntent?.components.contains { if case .table = $0.kind { return true }; return false } == true
        })
        let started = ContinuousClock.now
        assertLimit(.tableTooWide, table(columns: MarkdownLimits.maximumBarsPerLine))
        assertLimit(.tableTooWide, "# Title\n\n" + table(columns: 20_000))
        XCTAssertLessThan(started.duration(to: .now), .seconds(5), "Refused before parsing, which takes far longer")
        // Bars are counted a line at a time.
        let rows = Array(repeating: "|a|b|c|", count: 1_000)
        for ending in ["\n", "\r", "\r\n"] {
            XCTAssertNoThrow(try DocumentPolicy.prepareMarkdown((["|a|b|c|", "|-|-|-|"] + rows).joined(separator: ending)),
                             "Line ending \(ending.unicodeScalars.map { $0.value })")
        }
    }

    func testCRLFCountsAsOneLineBreak() throws {
        let lines = MarkdownLimits.maximumMarkers / 2 + 1
        XCTAssertNoThrow(try MarkdownLimits.checkSource(String(repeating: "a\r\n", count: lines)))
        XCTAssertThrowsError(try MarkdownLimits.checkSource(String(repeating: "a\r\n", count: MarkdownLimits.maximumMarkers + 1))) {
            XCTAssertEqual($0 as? MarkdownLimitError, .tooManyMarkers)
        }
        XCTAssertThrowsError(try MarkdownLimits.checkSource(String(repeating: "a\r\r", count: lines))) {
            XCTAssertEqual($0 as? MarkdownLimitError, .tooManyMarkers, "Each bare carriage return is a line of its own")
        }
    }

    func testDocumentsThatChangeFormattingEveryFewBytesAreNotParsed() throws {
        let started = ContinuousClock.now
        assertLimit(.tooManyMarkers, String(repeating: "*a* ", count: 130_000))
        assertLimit(.tooManyMarkers, String(repeating: "a\n\n", count: 130_000))
        XCTAssertLessThan(started.duration(to: .now), .seconds(5), "Refused before parsing, which takes far longer")
        // The count after parsing catches what the characters did not predict.
        let document = try AttributedString(markdown: "one *two* three **four** `five`")
        let runs = Array(document.runs)
        XCTAssertNoThrow(try MarkdownLimits.checkStructure(runs, maximumRuns: runs.count))
        XCTAssertThrowsError(try MarkdownLimits.checkStructure(runs, maximumRuns: runs.count - 1)) {
            XCTAssertEqual($0 as? MarkdownLimitError, .tooManyRuns)
        }
        // Ordinary long writing is far inside both limits.
        let prose = String(repeating: "A paragraph of ordinary prose with `code`, *emphasis* and a [link](https://example.com).\n\n", count: 3_000)
        XCTAssertGreaterThan(prose.utf8.count, 256 * 1_024)
        XCTAssertNoThrow(try DocumentPolicy.prepareMarkdown(prose))
    }

    func testImagesBeyondTheLimitBecomeTheirAlternativeText() throws {
        let source = (0..<(MarkdownLimits.maximumImages + 2)).map { "![alt \($0)](images/\($0).png)" }.joined(separator: "\n\n")
            + "\n\n![](images/unnamed.png)"
        let parts = try DocumentTextIndex(text: source, markdown: true).parts
        let references = parts.compactMap { part -> String? in
            if case .image(let reference, _) = part.content { return reference }; return nil
        }
        XCTAssertEqual(references, (0..<MarkdownLimits.maximumImages).map { "images/\($0).png" }, "The first images are kept, in order")
        guard case .text(let last) = parts.last?.content else { return XCTFail("The later images are text") }
        let text = String(last.characters)
        XCTAssertTrue(text.contains("alt \(MarkdownLimits.maximumImages) — preview unavailable"), text)
        XCTAssertTrue(text.contains("alt \(MarkdownLimits.maximumImages + 1) — preview unavailable"), text)
        XCTAssertTrue(text.contains("[Image preview unavailable]"), text)
        XCTAssertFalse(last.runs.contains { $0.imageURL != nil })
    }

    func testMarkdownStructureAndReadOnlyTasks() throws {
        let prepared = try DocumentPolicy.prepareMarkdown("""
        # Heading

        Paragraph **strong**, *emphasis*, and `code`.

        - [x] Complete
        - [ ] Pending
        - `[x]` is literal code

        1. First
        2. Second

        > Evidence quotation.

        ```swift
        let value = 1
        ```

        | Name | Result |
        | --- | --- |
        | Read | Passed |

        ---
        """).document
        let text = String(prepared.characters)
        XCTAssertTrue(text.contains("☑ Complete"))
        XCTAssertTrue(text.contains("☐ Pending"))
        XCTAssertTrue(text.contains("[x] is literal code"))
        let kinds = prepared.runs.compactMap(\.presentationIntent).flatMap(\.components).map(\.kind)
        XCTAssertTrue(kinds.contains(where: { if case .header = $0 { return true }; return false }))
        XCTAssertTrue(kinds.contains(where: { if case .codeBlock = $0 { return true }; return false }))
        XCTAssertTrue(kinds.contains(where: { if case .table = $0 { return true }; return false }))
        XCTAssertTrue(kinds.contains(where: { if case .blockQuote = $0 { return true }; return false }))
        XCTAssertTrue(kinds.contains(where: { if case .thematicBreak = $0 { return true }; return false }))
    }

    func testHTMLInsideMarkdownRemainsInactiveText() throws {
        let prepared = try DocumentPolicy.prepareMarkdown("<script>alert('never')</script>\n\n<iframe src=\"https://example.invalid\"></iframe>\n\n<img src=\"https://example.invalid/pixel.png\">").document
        XCTAssertFalse(prepared.runs.contains(where: { $0.imageURL != nil || $0.link != nil }))
        // Textual renders attributed text, never an HTML document or a web view.
        XCTAssertTrue(String(prepared.characters).contains("<script>"))
    }
}

final class ReaderEncodingAndChmodTests: XCTestCase {
    func testTextExtensionsAndExplicitFallbackKeepTheSameSafetyChecks() {
        for suffix in "service timer socket mount plist hcl tf tfvars nix org zig ex exs caddy dockerfile containerfile editorconfig gitattributes gitignore dockerignore npmrc yarnrc prettierrc eslintrc".split(separator: " ") {
            XCTAssertEqual(DocumentPolicy.kind(filename: "x.\(suffix)"), .plainText)
        }
        let bytes = Data("hello".utf8)
        XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "a.xyz"), .unsupportedFileType)
        XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "a.xyz", openAsText: true), .text("hello", markdown: false))
        XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "a.xyz", maxBytes: 4, openAsText: true), .tooLarge)
        for name in ["x.pem", "x.pfx", "x.pdf", "x.mp3", "x.png"] {
            XCTAssertEqual(DocumentPolicy.decode(bytes, filename: name, openAsText: true), .unsupportedFileType)
        }
        for binary in [Data([65, 0, 66]), Data([65, 27, 66]), Data([0, 0, 0, 0]), Data([0, 1, 2, 3, 0, 0]), Data("bplist00".utf8), Data([0x7f, 0x45, 0x4c, 0x46])] {
            for encoding in ReaderEncoding.allCases {
                XCTAssertEqual(DocumentPolicy.decode(binary, filename: "x.xyz", encoding: encoding, openAsText: true),
                               .unsupportedEncodingOrBinary, encoding.rawValue)
            }
        }
    }

    func testLegacyDecodingIsExplicitAndReadOnly() throws {
        let cases: [(ReaderEncoding, Data, String)] = [
            (.utf16, Data([0xff, 0xfe, 65, 0]), "A"), (.utf16, Data([0xfe, 0xff, 0, 65]), "A"),
            (.utf16LE, Data([65, 0, 0xe9, 0]), "Aé"), (.utf16BE, Data([0, 65, 0, 0xe9]), "Aé"),
            (.windows1252, Data([0x93, 0x80, 0x94]), "“€”"), (.latin1, Data([99, 97, 102, 233]), "café"),
            (.shiftJIS, Data([0x93, 0xfa, 0x96, 0x7b]), "日本")
        ]
        XCTAssertTrue(ReaderEncoding.utf8.allowsEditing)
        for (encoding, bytes, text) in cases {
            XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "a.txt"), .unsupportedEncodingOrBinary)
            XCTAssertFalse(encoding.allowsEditing)
            XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "a.txt", encoding: encoding), .text(text, markdown: false))
            XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "a.xyz", maxBytes: 1, encoding: encoding, openAsText: true), .tooLarge)
        }
        for bytes in [[0xff, 0xfe, 0], [0xff, 0xfe, 0, 0], [0xff, 0xfe, 27, 0], [0xfe, 0xff, 0, 65], [0, 0xd8]] as [[UInt8]] {
            XCTAssertEqual(DocumentPolicy.decode(Data(bytes), filename: "a.txt", encoding: .utf16LE), .unsupportedEncodingOrBinary)
        }
    }

    func testBOMLessUTF16ChecksScalarsInBothByteOrders() throws {
        for (encoding, codec) in [(ReaderEncoding.utf16LE, String.Encoding.utf16LittleEndian), (.utf16BE, .utf16BigEndian)] {
            for text in ["АБВГ", "日本語", "مرحبا", "नमस्ते", "🪴", "Ā\u{302}"] {
                let bytes = try XCTUnwrap(text.data(using: codec))
                XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "x.txt", encoding: encoding), .text(text, markdown: false))
            }
            for unit: UInt16 in [0xd800, 0xdc00] {
                let bytes = withUnsafeBytes(of: encoding == .utf16LE ? unit.littleEndian : unit.bigEndian) { Data($0) }
                XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "x.txt", encoding: encoding), .unsupportedEncodingOrBinary)
            }
            for text in ["A\u{0}B", "A\u{1b}B", "A\u{fffd}B"] {
                let bytes = try XCTUnwrap(text.data(using: codec))
                XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "x.txt", encoding: encoding), .unsupportedEncodingOrBinary)
            }
        }
        // 00 01 02 03 is Ā + combining circumflex in LE, but starts with a control character in BE.
        let bytes = Data([0, 1, 2, 3])
        for encoding in ReaderEncoding.allCases where encoding != .utf16LE {
            XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "x.txt", encoding: encoding), .unsupportedEncodingOrBinary)
        }
    }

    func testARecognizedKeyNeverExcusesAnUnmaskedSecondMarker() throws {
        let key = SyntheticKey.pem()
        let unknown = SyntheticKey.begin("UNKNOWN") + "\n" + String(repeating: "A", count: 64) + "\n" + SyntheticKey.end("UNKNOWN")
        let incomplete = SyntheticKey.begin("EC") + "\nabc123"
        let codecs: [(ReaderEncoding, String.Encoding)] = [
            (.utf8, .utf8), (.utf16, .utf16), (.utf16LE, .utf16LittleEndian), (.utf16BE, .utf16BigEndian),
            (.windows1252, .windowsCP1252), (.latin1, .isoLatin1), (.shiftJIS, .shiftJIS)
        ]
        XCTAssertEqual(DocumentPolicy.decode(Data(incomplete.utf8), filename: "example.swift"), .text(incomplete, markdown: false))
        for (encoding, codec) in codecs {
            for text in [key + unknown, key + incomplete, unknown + "\n" + key, key + "Private-Lines: 2\nabc123",
                         key.trimmingCharacters(in: .newlines) + " " + incomplete] {
                let bytes = try XCTUnwrap(("notes\n" + text).data(using: codec))
                XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "a.txt", encoding: encoding), .privateKey, encoding.rawValue)
                XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "x.key", encoding: encoding, openAsText: true), .privateKey, encoding.rawValue)
            }
        }
        let known = "notes\n" + key + SyntheticKey.ppk()
        guard case .text(let text, false, 2) = DocumentPolicy.decode(Data(known.utf8), filename: "x.key", openAsText: true)
        else { return XCTFail("Both keys should be masked without hiding the notes") }
        XCTAssertTrue(text.hasPrefix("notes"))
    }

    func testOpenAsTextHidesKeysBeforeDisplayAndCaching() throws {
        let unknown = SyntheticKey.begin("UNKNOWN") + "\n" + String(repeating: "A", count: 64) + "\n" + SyntheticKey.end("UNKNOWN")
        XCTAssertEqual(DocumentPolicy.decode(Data(unknown.utf8), filename: "x.xyz", openAsText: true), .privateKey)
        let key = SyntheticKey.pem()
        let wrongOrder = try XCTUnwrap(key.data(using: .utf16LittleEndian))
        XCTAssertEqual(DocumentPolicy.decode(wrongOrder, filename: "x.xyz", encoding: .utf16BE, openAsText: true),
                       .unsupportedEncodingOrBinary)
        for (encoding, codec) in [(ReaderEncoding.utf8, String.Encoding.utf8), (.utf16LE, .utf16LittleEndian),
                                   (.utf16BE, .utf16BigEndian), (.windows1252, .windowsCP1252), (.latin1, .isoLatin1), (.shiftJIS, .shiftJIS)] {
            let bytes = try XCTUnwrap(key.data(using: codec))
            XCTAssertEqual(DocumentPolicy.decode(bytes, filename: "x.xyz", encoding: encoding, openAsText: true), .privateKey)
            let mixed = try XCTUnwrap(("notes\n" + key).data(using: codec))
            let preview = DocumentPolicy.decode(mixed, filename: "x.xyz", encoding: encoding, openAsText: true)
            guard case .text(let text, false, 1) = preview else { return XCTFail("Expected redaction for \(encoding)") }
            XCTAssertTrue(text.hasPrefix("notes"))
            for fragment in SyntheticKey.fragments(of: key) { XCTAssertFalse(text.contains(fragment)) }
            XCTAssertFalse(preview.allowsKeepingOriginalBytes)
        }
    }

    func testPermissionsRoundTripAndOldListing() throws {
        let old = try JSONDecoder().decode(RemoteEntry.self, from: Data(#"{"name":"x","path":"/x","kind":"file"}"#.utf8))
        XCTAssertNil(old.permissions)
        let item = RemoteEntry(name: "x", path: "/x", kind: .file, permissions: 0o104644)
        XCTAssertEqual(item.permissions, 0o4644)
        XCTAssertEqual(try item.checkedPermissions(0o177755, current: item), 0o4755)
        let routed = item.selectedForTransfer.openingPage(2)
        XCTAssertEqual(routed.permissions, item.permissions)
        XCTAssertEqual(try JSONDecoder().decode(RemoteEntry.self, from: JSONEncoder().encode(routed)), routed)
        XCTAssertThrowsError(try routed.permissionTarget())
        XCTAssertLessThanOrEqual(MemoryLayout<RemoteEntry>.stride, 80)
    }
}
