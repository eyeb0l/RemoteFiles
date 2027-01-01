import Foundation

public enum DocumentKind: Equatable, Sendable {
    case markdown, plainText, html, svg, image, pdf, video, audio, certificate, protectedCertificate, unsupported

    /// Never text: these have no Source, Find or copy route, and no search reads them.
    public var isCertificateFile: Bool { self == .certificate || self == .protectedCertificate }

    /// The reader can show these rendered or as source.
    public var hasRenderedMode: Bool { self == .markdown || findsInSource }

    /// Static HTML and SVG keep their native preview; Find searches their literal source.
    public var findsInSource: Bool { self == .html || self == .svg }
}

public enum DocumentPreview: Equatable, Sendable {
    /// `hiddenKeys` counts the private keys `PrivateKeyRedaction` hid in the text.
    case text(String, markdown: Bool, hiddenKeys: Int = 0)
    /// The file is nothing but private keys, so none of its text is kept.
    case privateKey
    case empty
    case unsupportedFileType
    case unsupportedEncodingOrBinary
    case tooLarge

    /// Whether the reader may hold on to the bytes this came from. A hidden key is still in the
    /// original bytes, and text the app couldn't decode can't be checked for one.
    public var allowsKeepingOriginalBytes: Bool {
        switch self {
        case .text(_, _, let hiddenKeys): return hiddenKeys == 0
        case .empty: return true
        case .privateKey, .unsupportedFileType, .unsupportedEncodingOrBinary, .tooLarge: return false
        }
    }
}

/// Explicit reader choices. Search, editing and automatic preview always use UTF-8.
public enum ReaderEncoding: String, CaseIterable, Sendable {
    case utf8 = "UTF-8"
    case utf16 = "UTF-16 (with BOM)"
    case utf16LE = "UTF-16 LE"
    case utf16BE = "UTF-16 BE"
    case windows1252 = "Windows-1252"
    case latin1 = "ISO-8859-1 (Latin-1)"
    case shiftJIS = "Shift-JIS"

    public var allowsEditing: Bool { self == .utf8 }

    fileprivate func text(_ data: Data) -> String? {
        let little = data.starts(with: [0xff, 0xfe]), big = data.starts(with: [0xfe, 0xff])
        let encoding: String.Encoding
        switch self {
        case .utf8: encoding = .utf8
        case .windows1252: encoding = .windowsCP1252
        case .latin1: encoding = .isoLatin1
        case .shiftJIS: encoding = .shiftJIS
        case .utf16, .utf16LE, .utf16BE:
            guard data.count.isMultiple(of: 2), self != .utf16 || little || big,
                  !(little && self == .utf16BE), !(big && self == .utf16LE) else { return nil }
            encoding = little || self == .utf16LE ? .utf16LittleEndian : .utf16BigEndian
            // A wrong byte order must not turn a key into reversible, unredacted gibberish.
            // Check the ASCII envelope too, including NUL-padded ASCII in BOM-less UTF-16.
            if !little && !big {
                // With no BOM, a run of raw control bytes can otherwise masquerade as printable
                // code units (for example 00 01 02 03). Allow the high zero byte of ASCII text.
                var controls = 0
                for byte in data {
                    if byte < 32 && byte != 9 && byte != 10 && byte != 13 {
                        controls += 1
                        if controls > data.count / 2 { return nil }
                    }
                }
                let envelope = String(decoding: data.filter { $0 != 0 }, as: UTF8.self)
                if PrivateKeyRedaction.hasKeyMarker(envelope) || PrivateKeyRedaction.redact(envelope).hiddenKeys > 0 {
                    guard let decoded = String(data: data, encoding: encoding),
                          PrivateKeyRedaction.redact(decoded).hiddenKeys > 0 else { return nil }
                    return decoded
                }
            }
            return String(data: data.dropFirst(little || big ? 2 : 0), encoding: encoding)
        }
        guard !little, !big else { return nil }
        return String(data: data, encoding: encoding)
    }
}

/// The reader's local policy. The transport must also enforce the limit while receiving bytes.
public enum DocumentPolicy {
    public static let previewByteLimit = 2 * 1_024 * 1_024

    static let searchTextExtensions: Set<String> = [
        "txt", "text", "log", "json", "jsonl", "ndjson", "yaml", "yml", "toml", "ini", "conf", "config",
        "env", "properties", "csv", "tsv", "xml", "html", "htm", "css", "scss", "less", "svg", "sql",
        "swift", "m", "mm", "h", "c", "cc", "cpp", "hpp", "rs", "go", "py", "rb", "php", "java", "kt",
        "kts", "js", "jsx", "ts", "tsx", "sh", "bash", "zsh", "fish", "ps1", "r", "lua", "dart",
        "vue", "svelte", "graphql", "gql", "gitignore", "gitattributes", "editorconfig", "lock",
        "rst", "adoc", "diff", "patch", "ipynb", "proto", "tf", "tfvars", "cfg", "bat", "mk",
        "service", "timer", "socket", "mount", "plist", "hcl", "nix", "org", "zig", "ex", "exs",
        "caddy", "dockerfile", "containerfile", "dockerignore", "npmrc", "yarnrc", "prettierrc", "eslintrc",
    ]

    static let searchExcludedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "webp", "bmp", "pdf",
        "mp4", "m4v", "mov", "3gp", "3g2", "mp3", "m4a", "m4b", "aac", "wav", "wave", "aif",
        "aiff", "aifc", "caf", "flac", "ac3", "eac3",
        "pem", "crt", "cer", "der", "p7b", "p7c", "csr", "p12", "pfx"
    ]

    /// Told apart by their content, since `.cer` and `.crt` are commonly either PEM or DER.
    static let certificateExtensions: Set<String> = ["pem", "crt", "cer", "der", "p7b", "p7c", "csr"]
    /// Password-protected PKCS #12 containers, which are never opened.
    static let protectedCertificateExtensions: Set<String> = ["p12", "pfx"]

    public static func kind(filename: String) -> DocumentKind {
        let name = RemotePath.components(of: filename).last.map(String.init)?.lowercased() ?? ""
        let suffix = name.split(separator: ".", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        if ["md", "markdown"].contains(suffix) { return .markdown }
        if ["jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "webp", "bmp"].contains(suffix) { return .image }
        if suffix == "pdf" { return .pdf }
        if ["mp4", "m4v", "mov", "3gp", "3g2"].contains(suffix) { return .video }
        if ["mp3", "m4a", "m4b", "aac", "wav", "wave", "aif", "aiff", "aifc", "caf", "flac", "ac3", "eac3"].contains(suffix) { return .audio }
        if suffix == "svg" { return .svg }
        if ["html", "htm"].contains(suffix) { return .html }
        // Ahead of the dotfile rule, which would otherwise show `.server.pem` as text. A file
        // that is only named `pem` has no extension, so it stays a text candidate.
        if name.contains(".") {
            if certificateExtensions.contains(suffix) { return .certificate }
            if protectedCertificateExtensions.contains(suffix) { return .protectedCertificate }
        }

        // Extensionless names (including dotfiles) are candidates; byte validation remains mandatory.
        if !name.contains(".") || RemotePath.isHidden(name) || searchTextExtensions.contains(suffix) { return .plainText }
        return .unsupported
    }

    public static func decode(_ data: Data, filename: String, maxBytes: Int = previewByteLimit,
                              encoding: ReaderEncoding = .utf8, openAsText: Bool = false) -> DocumentPreview {
        guard data.count <= max(0, maxBytes) else { return .tooLarge }
        guard !data.isEmpty else { return .empty }
        let kind = kind(filename: filename)
        guard kind == .plainText || kind.hasRenderedMode || (openAsText && kind == .unsupported) else { return .unsupportedFileType }
        // Check Unicode scalars, not raw bytes: ASCII characters in UTF-16 contain a zero byte.
        // A binary plist or archive may otherwise look like printable pairs of UTF-16 bytes.
        guard !data.starts(with: "bplist00".utf8), !data.starts(with: [0x50, 0x4b, 3, 4]),
              !data.starts(with: [0x89, 0x50, 0x4e, 0x47]), !data.starts(with: [0x7f, 0x45, 0x4c, 0x46]),
              var text = encoding.text(data),
              !text.unicodeScalars.contains(where: { scalar in
                  switch scalar.value {
                  case 9, 10, 13: false
                  case 0...31, 127...159, 0xfffe, 0xffff: true
                  default: false
                  }
              }) else { return .unsupportedEncodingOrBinary }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        guard !text.isEmpty else { return .empty }
        // Every text route comes through here, so a key is gone before any view, cache or index
        // sees it, and before a search clips the text to its budget.
        let redacted = PrivateKeyRedaction.redact(text)
        if redacted.isOnlyKeys { return .privateKey }
        // For an explicit fallback, fail closed on an unfamiliar or incomplete key block that
        // couldn't be masked. The ordinary UTF-8 document route still allows marker examples.
        if (openAsText || encoding != .utf8), redacted.hiddenKeys == 0,
           PrivateKeyRedaction.hasKeyMarker(text) || PrivateKeyRedaction.hasPuTTYPrivateField(text) { return .privateKey }
        return .text(redacted.text, markdown: kind == .markdown, hiddenKeys: redacted.hiddenKeys)
    }

    /// Whether a link is an absolute web address without credentials. No relative resource resolution.
    public static func allowsExternalLink(_ url: URL) -> Bool {
        guard url.baseURL == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return false }
        return true
    }

    /// Relative link actions are retained only for an explicitly injected remote navigation handler.
    /// Full confinement and file validation happen after the user taps, using the server's canonical root.
    public static func isRelativeDocumentLink(_ url: URL) -> Bool {
        guard url.baseURL == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == nil, parts.host == nil, parts.user == nil, parts.password == nil,
              let path = parts.percentEncodedPath.removingPercentEncoding,
              !RemotePath.isAbsolute(path), !RemotePath.hasBackslash(path),
              !RemotePath.hasControlCharacter(path),
              !RemotePath.startsWithDoubledSeparator(url.absoluteString) else { return false }
        // Keep fragments/queries actionable so the navigation policy can explain their limitation.
        return !path.isEmpty || parts.fragment != nil || parts.query != nil
    }

    /// Foundation is the same CommonMark/GFM parser used by Textual. This performs only
    /// attributed-output policy/formatting, never Markdown syntax parsing or resource loading.
    /// Invoke away from the main actor for substantial reports.
    ///
    /// Throws `MarkdownLimitError` for a document whose structure costs far more than its size
    /// suggests; the reader then offers its source instead. Throws `CancellationError` when the
    /// task is cancelled: preparation stops between its phases, though not inside Foundation's parse.
    ///
    /// The same parse tells whether the document needs the rich renderer, so the reader parses it once.
    static func prepareMarkdown(_ source: String, keepingSourcePositions: Bool = false) throws -> (document: AttributedString, requiresEnhancedRendering: Bool) {
        try Task.checkCancellation()
        try MarkdownLimits.checkSource(source)
        // A passage needs source positions to map the actual hit to visible text.
        // Ordinary readers only pay for positions for a potential rich document.
        let checkRenderer = EnhancedMarkdownPolicy.mayRequireEnhancedRendering(source)
        let positions = keepingSourcePositions || checkRenderer
        var document = try AttributedString(markdown: source, options: .init(appliesSourcePositionAttributes: positions))
        // The parse can take seconds. A reader that has gone since needs nothing more.
        try Task.checkCancellation()
        var requiresEnhancedRendering = false
        if checkRenderer {
            requiresEnhancedRendering = EnhancedMarkdownPolicy.requiresEnhancedRendering(parsed: document, source: source)
            if !keepingSourcePositions { document.markdownSourcePosition = nil }
        }
        try Task.checkCancellation()
        let runs = Array(document.runs)
        try MarkdownLimits.checkStructure(runs)
        // Each image becomes a view of its own and divides the text around it. Those past the limit
        // become readable alt text.
        var extraImages = max(0, runs.count { $0.imageURL != nil } - MarkdownLimits.maximumImages)
        for run in runs.reversed() {
            try Task.checkCancellation()
            if run.imageURL != nil, extraImages > 0 {
                extraImages -= 1
                // Foundation uses an object-replacement character for an image with no alt text.
                let alt = String(document[run.range].characters)
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var replacement = AttributedString(alt.isEmpty ? "[Image preview unavailable]" : "[Image: \(alt) — preview unavailable]")
                replacement.setAttributes(run.attributes)
                replacement.imageURL = nil
                replacement.link = nil
                replacement.inlinePresentationIntent = .emphasized
                document.replaceSubrange(run.range, with: replacement)
            } else if let link = run.link, !allowsExternalLink(link), !isRelativeDocumentLink(link) {
                document[run.range].link = nil
            }
        }

        // Foundation preserves GFM task markers as list-item text. Format the first marker in
        // each parsed item as a read-only checkbox; code spans and continuation paragraphs stay intact.
        var seenItems = Set<Int>()
        var markers: [(Range<AttributedString.Index>, String, AttributeContainer)] = []
        for run in document.runs {
            try Task.checkCancellation()
            guard let intent = run.presentationIntent,
                  let item = intent.components.first(where: { if case .listItem = $0.kind { return true }; return false }),
                  seenItems.insert(item.identity).inserted,
                  run.inlinePresentationIntent?.contains(.code) != true else { continue }
            let characters = document[run.range].characters
            let prefix = String(characters.prefix(4))
            guard prefix == "[ ] " || prefix == "[x] " || prefix == "[X] " else { continue }
            let end = characters.index(characters.startIndex, offsetBy: 3)
            markers.append((run.range.lowerBound..<end, prefix == "[ ] " ? "☐" : "☑", run.attributes))
        }
        for (range, marker, attributes) in markers.reversed() {
            try Task.checkCancellation()
            var replacement = AttributedString(marker)
            replacement.setAttributes(attributes)
            document.replaceSubrange(range, with: replacement)
        }
        return (document, requiresEnhancedRendering)
    }
}


public enum MarkdownLimitError: Error, Equatable, Sendable {
    case tooManyMarkers, tableTooWide, tooDeeplyNested, tooManyRuns
    /// One table or list item of a long document costs more to lay out than a piece of it may.
    case blockTooLarge
}

/// Bounds on what one Markdown document may ask of the parser and the renderer. A file within the
/// preview's byte limit can still nest hundreds of blocks, give a table thousands of columns or
/// change formatting every few bytes, and each of those costs far more than ordinary writing.
public enum MarkdownLimits {
    /// Images shown from one document; later ones become their alternative text.
    public static let maximumImages = 128
    /// Block levels around any text. The renderer builds a view inside a view for each, and a few
    /// hundred overflow its stack. Ten nested lists use about twenty.
    public static let maximumDepth = 32
    /// Stretches of text that differ in formatting or block. Each costs the parser about ten
    /// microseconds and 700 bytes. The densest real document measured would have about 83,000 at
    /// the 2 MiB a document may be.
    public static let maximumRuns = 100_000
    /// Line breaks and formatting characters, counted before parsing: no run begins without one,
    /// so this bounds the parse itself, which cannot be interrupted once started. Reference
    /// documents that are mostly tables would have up to about 170,000 at 2 MiB.
    public static let maximumMarkers = 175_000
    /// Vertical bars on one line. Parsing a table row costs the square of its columns.
    public static let maximumBarsPerLine = 256

    static func checkSource(_ source: String) throws {
        var markers = 0, bars = 0, previous: UInt8 = 0
        for byte in source.utf8 {
            defer { previous = byte }
            switch byte {
            case 0x0A where previous == 0x0D: // The line feed of CRLF ends the same line.
                continue
            case 0x0A, 0x0D: // Line feed or carriage return, both line endings in Markdown
                markers += 1; bars = 0
            case 0x7C: // |
                markers += 1; bars += 1
                if bars > maximumBarsPerLine { throw MarkdownLimitError.tableTooWide }
            case 0x2A, 0x5F, 0x60, 0x5B, 0x7E, 0x3C: // * _ ` [ ~ <
                markers += 1
            default: continue
            }
            if markers > maximumMarkers { throw MarkdownLimitError.tooManyMarkers }
        }
    }

    static func checkStructure(_ runs: [AttributedString.Runs.Run], maximumRuns: Int = maximumRuns) throws {
        guard runs.count <= maximumRuns else { throw MarkdownLimitError.tooManyRuns }
        for run in runs where (run.presentationIntent?.components.count ?? 0) > maximumDepth {
            throw MarkdownLimitError.tooDeeplyNested
        }
    }
}

public struct MarkdownPart: Identifiable, Sendable {
    public enum Content: Sendable { case text(AttributedString), image(reference: String, alt: String) }
    /// What the reader needs to know of a text part that is one piece of a long document.
    public struct Piece: Equatable, Sendable {
        public let blocks: Int
        /// What the piece costs to lay out: `LongDocument.cost(of:)` for each of its blocks.
        public let cost: Int
        /// UTF-16 units of rendered text, for estimating the piece's height.
        public let length: Int
        /// Fenced code blocks in this piece, their displayed lines, and the UTF-16 length of
        /// non-code text, so height estimates do not treat unwrapped short lines of code as prose.
        public let codeBlocks: Int
        public let codeLines: Int
        public let proseLength: Int
        /// The piece begins, or ends, between two items of one list.
        public let continuesListBefore: Bool
        public var continuesListAfter: Bool
        /// Which stretch of text between images the piece is from, and the characters of that
        /// stretch before it: where a position saved before documents were divided now lies.
        public let stretch: Int
        public let charactersBefore: Int
        public let characters: Int
    }
    public let id: Int
    public let content: Content
    /// Nil for a document laid out at once, and for an image.
    public internal(set) var piece: Piece?

    init(id: Int, content: Content, piece: Piece? = nil) { self.id = id; self.content = content; self.piece = piece }
}
