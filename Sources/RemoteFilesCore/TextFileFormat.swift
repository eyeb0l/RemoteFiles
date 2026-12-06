import Foundation

/// What a text file's bytes hold besides the text an editor shows, so that saving puts back everything
/// editing did not change: a byte order mark, and Windows line endings.
public struct TextFileFormat: Equatable, Sendable {
    /// How many UTF-8 byte order marks the file starts with, which previews leave out. One, where there is
    /// any; a file that somehow has more gets them all back.
    public var byteOrderMarks = 0
    public var hasByteOrderMark: Bool { byteOrderMarks > 0 }
    /// Every line ends in CR LF. The editor then shows and edits plain line feeds, and each is saved as CR LF.
    /// A file that mixes endings is edited exactly as it is.
    public var usesCarriageReturns = false

    public init() {}

    static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]

    public init(data: Data) {
        var rest = data[...]
        while rest.starts(with: Self.byteOrderMark) { byteOrderMarks += 1; rest = rest.dropFirst(3) }
        var pairs = 0, previous: UInt8 = 0, uniform = true
        for byte in rest {
            if byte == 0x0A {
                if previous == 0x0D { pairs += 1 } else { uniform = false; break }
            } else if previous == 0x0D {
                uniform = false; break // A carriage return on its own.
            }
            previous = byte
        }
        usesCarriageReturns = uniform && pairs > 0 && previous != 0x0D
    }

    /// The text to edit, from the text a preview shows (which already has no byte order mark).
    public func editingText(for text: String) -> String {
        // However many marks decoding left at the front, none of them is text to edit.
        var text = text
        while text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
        guard usesCarriageReturns else { return text }
        var bytes = [UInt8]()
        bytes.reserveCapacity(text.utf8.count)
        var held = false
        for byte in text.utf8 {
            if held, byte != 0x0A { bytes.append(0x0D) }
            held = byte == 0x0D
            if !held { bytes.append(byte) }
        }
        if held { bytes.append(0x0D) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The bytes to save for edited text. Unedited text gives back the file's own bytes.
    public func data(for text: String) -> Data {
        var data = Data()
        data.reserveCapacity(text.utf8.count + (usesCarriageReturns ? text.utf8.count / 32 : 0) + 3)
        for _ in 0..<byteOrderMarks { data.append(contentsOf: Self.byteOrderMark) }
        guard usesCarriageReturns else {
            data.append(contentsOf: text.utf8)
            return data
        }
        var previous: UInt8 = 0
        for byte in text.utf8 {
            // Pasted text may bring its own CR LF, which is kept as one ending and not doubled.
            if byte == 0x0A, previous != 0x0D { data.append(0x0D) }
            data.append(byte)
            previous = byte
        }
        return data
    }
}

/// Whether a document can be edited in the app, and whether edited text can be saved as it is.
public enum DocumentEditing {
    /// A line longer than this is data, such as a minified script, and a text view lays out a whole line at
    /// every keystroke in it.
    public static let lineByteLimit = 32 * 1024

    public enum Refusal: Error, Equatable, Sendable {
        /// The preview left out a private key, so its text is not the file's.
        case hiddenKeys
        case longLine
        case notText
        public var explanation: String {
            switch self {
            case .hiddenKeys: return "This file holds a private key, which the app doesn’t show, so it can’t be edited here."
            case .longLine: return "This file has very long lines, which can’t be edited here."
            case .notText: return "Only text files can be edited."
            }
        }
    }

    /// Why a document can't be edited, or nil if it can. Reads the text once and copies nothing.
    public static func refusal(for preview: DocumentPreview) -> Refusal? {
        switch preview {
        case .empty: return nil
        case .text(let text, _, let hiddenKeys):
            if hiddenKeys != 0 { return .hiddenKeys }
            return hasLongLine(text) ? .longLine : nil
        default: return .notText
        }
    }

    /// The text to start editing from, or why the document can't be edited.
    public static func text(of preview: DocumentPreview, format: TextFileFormat) -> Result<String, Refusal> {
        switch preview {
        case .empty: return .success("")
        case .text(let text, _, let hiddenKeys):
            guard hiddenKeys == 0 else { return .failure(.hiddenKeys) }
            guard !hasLongLine(text) else { return .failure(.longLine) }
            return .success(format.editingText(for: text))
        default: return .failure(.notText)
        }
    }

    /// Where a UTF-16 offset into the text a preview shows falls in the text to edit, which has lost the
    /// carriage returns of a file that ends every line in CR LF.
    public static func editingOffset(of offset: Int, in shown: String, format: TextFileFormat) -> Int {
        guard format.usesCarriageReturns, offset > 0 else { return max(0, offset) }
        var returns = 0, index = 0
        for unit in shown.utf16 {
            if index >= offset { break }
            if unit == 0x0D { returns += 1 }
            index += 1
        }
        return max(0, min(offset, index) - returns)
    }

    public static func hasLongLine(_ text: String) -> Bool {
        var length = 0
        for byte in text.utf8 {
            if byte == 0x0A || byte == 0x0D { length = 0 } else { length += 1 }
            if length > lineByteLimit { return true }
        }
        return false
    }

    public enum SaveRefusal: Equatable, Sendable {
        case tooLarge(Int)
        /// Characters that would make the app, and most tools, take the saved file for binary data.
        case controlCharacters
        public var explanation: String {
            switch self {
            case .tooLarge(let limit):
                return "The text is larger than \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)), the most this app opens. Remove some of it to save."
            case .controlCharacters:
                return "The text holds control characters, which would make this file unreadable as text. Remove them to save."
            }
        }
    }

    /// Why these bytes can't be saved from the editor, or nil. What is saved must open again.
    public static func saveRefusal(for data: Data, limit: Int = DocumentPolicy.previewByteLimit) -> SaveRefusal? {
        guard data.count <= limit else { return .tooLarge(limit) }
        if data.contains(where: { ($0 < 0x20 && ![0x09, 0x0A, 0x0D].contains($0)) || $0 == 0x7F }) { return .controlCharacters }
        return nil
    }
}
