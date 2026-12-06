import XCTest
@testable import RemoteFilesCore

final class TextFileFormatTests: XCTestCase {
    private func bytes(_ text: String, mark: Bool = false) -> Data { Data((mark ? [0xEF, 0xBB, 0xBF] : []) + Array(text.utf8)) }

    /// Opening a file in the editor and saving it untouched writes back the bytes that were read.
    func testUneditedTextSavesTheFileItCameFrom() throws {
        let samples: [Data] = [
            bytes("one\ntwo\n"), bytes("one\ntwo"), bytes("one\r\ntwo\r\n"), bytes("one\r\ntwo"),
            bytes("one\r\ntwo\nthree\r\n"), bytes("one\rtwo\r"), bytes("one\r\n\r\n\r\ntwo\r\n"), bytes("tail\r"),
            bytes("one\r\ntwo\r"), bytes("東京 ✨ e\u{301}\n"), bytes("# Title\r\n\r\ntext\r\n", mark: true), bytes("plain\n", mark: true),
            bytes("\u{FEFF}second mark\n", mark: true), bytes("\r\n"), bytes("\n"), bytes("\r"), bytes("a\u{2028}b\n"),
        ]
        for data in samples {
            let format = TextFileFormat(data: data)
            let preview = DocumentPolicy.decode(data, filename: "sample.md")
            let text = try DocumentEditing.text(of: preview, format: format).get()
            XCTAssertEqual(format.data(for: text), data, String(decoding: data, as: UTF8.self).debugDescription)
            XCTAssertNil(DocumentEditing.refusal(for: preview))
        }
    }

    func testEmptyFilesAndFilesHoldingOnlyAMarkOpenEmptyAndKeepTheMark() throws {
        XCTAssertEqual(try DocumentEditing.text(of: DocumentPolicy.decode(Data(), filename: "a.txt"), format: TextFileFormat(data: Data())).get(), "")
        let mark = bytes("", mark: true), format = TextFileFormat(data: mark)
        XCTAssertTrue(format.hasByteOrderMark)
        XCTAssertEqual(try DocumentEditing.text(of: DocumentPolicy.decode(mark, filename: "a.txt"), format: format).get(), "")
        XCTAssertEqual(format.data(for: "now with text\n"), bytes("now with text\n", mark: true))
    }

    func testWindowsLineEndingsAreEditedAsLineFeedsAndSavedAsTheyWere() {
        let format = TextFileFormat(data: bytes("one\r\ntwo\r\n"))
        XCTAssertTrue(format.usesCarriageReturns)
        XCTAssertEqual(format.editingText(for: "one\r\ntwo\r\n"), "one\ntwo\n")
        // A new line typed in the editor is a line feed; text pasted from elsewhere may bring CR LF with it.
        XCTAssertEqual(format.data(for: "one\nnew\ntwo\n"), bytes("one\r\nnew\r\ntwo\r\n"))
        XCTAssertEqual(format.data(for: "one\npasted\r\ntwo\n"), bytes("one\r\npasted\r\ntwo\r\n"))
    }

    func testMixedOrUnixEndingsAreLeftExactlyAsTheyAre() {
        for text in ["one\ntwo\n", "one\r\ntwo\nthree\r\n", "one\rtwo\r", "one\r\ntwo\r", "no endings"] {
            let format = TextFileFormat(data: bytes(text))
            XCTAssertFalse(format.usesCarriageReturns, text.debugDescription)
            XCTAssertEqual(format.editingText(for: text), text)
            XCTAssertEqual(format.data(for: text + "added\n"), bytes(text + "added\n"))
        }
    }

    func testFilesThatCannotBeEditedSayWhy() {
        let key = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQ==\n-----END OPENSSH PRIVATE KEY-----\n"
        let withKey = DocumentPolicy.decode(bytes("notes\n" + key + "more\n"), filename: "notes.txt")
        if case .text(_, _, let hidden) = withKey { XCTAssertGreaterThan(hidden, 0) } else { XCTFail("expected text with a hidden key") }
        XCTAssertEqual(DocumentEditing.refusal(for: withKey), .hiddenKeys)
        XCTAssertEqual(DocumentEditing.text(of: withKey, format: .init()), .failure(.hiddenKeys))

        let long = DocumentPolicy.decode(bytes(String(repeating: "x", count: DocumentEditing.lineByteLimit + 1) + "\n"), filename: "min.js.txt")
        XCTAssertEqual(DocumentEditing.refusal(for: long), .longLine)
        XCTAssertEqual(DocumentEditing.text(of: long, format: .init()), .failure(.longLine))
        let atLimit = DocumentPolicy.decode(bytes(String(repeating: "x", count: DocumentEditing.lineByteLimit) + "\nshort\n"), filename: "a.txt")
        XCTAssertNil(DocumentEditing.refusal(for: atLimit))

        for preview in [DocumentPreview.privateKey, .unsupportedFileType, .unsupportedEncodingOrBinary, .tooLarge] {
            XCTAssertEqual(DocumentEditing.refusal(for: preview), .notText)
            XCTAssertEqual(DocumentEditing.text(of: preview, format: .init()), .failure(.notText))
        }
    }

    /// What the editor saves must open again as text, within the size the app reads.
    func testSavesThatWouldNotOpenAgainAreRefused() {
        XCTAssertNil(DocumentEditing.saveRefusal(for: bytes("fine\ttext\r\n")))
        XCTAssertEqual(DocumentEditing.saveRefusal(for: bytes("bell\u{07}")), .controlCharacters)
        XCTAssertEqual(DocumentEditing.saveRefusal(for: bytes("nul\u{00}")), .controlCharacters)
        XCTAssertEqual(DocumentEditing.saveRefusal(for: Data(count: 11), limit: 10), .tooLarge(10))
        XCTAssertNil(DocumentEditing.saveRefusal(for: Data(repeating: 0x61, count: 10), limit: 10))
        // Whatever passes is something the reader shows as text.
        if case .text = DocumentPolicy.decode(bytes("fine\ttext\r\n"), filename: "a.txt") {} else { XCTFail("saved text should open") }
    }

    func testAPlaceInThePreviewIsFoundInTheTextToEdit() {
        let shown = "one\r\ntwo\r\nthree\r\n"
        let windows = TextFileFormat(data: Data(shown.utf8)), unix = TextFileFormat(data: Data("one\ntwo\n".utf8))
        XCTAssertTrue(windows.usesCarriageReturns)
        // "three" starts at 10 with its carriage returns and at 8 without them.
        XCTAssertEqual(DocumentEditing.editingOffset(of: 10, in: shown, format: windows), 8)
        XCTAssertEqual((windows.editingText(for: shown) as NSString).substring(from: 8), "three\n")
        XCTAssertEqual(DocumentEditing.editingOffset(of: 0, in: shown, format: windows), 0)
        XCTAssertEqual(DocumentEditing.editingOffset(of: 999, in: shown, format: windows), 14, "past the end is the end")
        XCTAssertEqual(DocumentEditing.editingOffset(of: 4, in: "one\ntwo\n", format: unix), 4)
        XCTAssertEqual(DocumentEditing.editingOffset(of: -3, in: "one\ntwo\n", format: unix), 0)
    }
}
