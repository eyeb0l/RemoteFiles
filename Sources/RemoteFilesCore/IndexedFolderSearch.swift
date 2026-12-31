import Foundation
import Synchronization

public extension RemoteFolderSearch {
    static let indexLimits = Limits(timeLimit: .seconds(180))

    /// Builds a bounded, point-in-time snapshot. Callers explicitly save only successful builds;
    /// cancellation and fatal errors leave the previous snapshot intact. No server-side index exists.
    ///
    /// With `previous`, the build still lists every folder, so new files are added and removed
    /// files dropped, but it keeps a previous document's text instead of reading the file again
    /// when the listing reports the same size and modification date. Documents whose extraction
    /// was truncated, or that lack either value, are read again. A previous snapshot built with
    /// other hidden-file or extraction choices is not used. A change that keeps both the size and
    /// the modification date is not detected; a build without `previous` reads every file.
    static func buildIndex(below root: String, profile: ConnectionProfile, service: any RemoteFileService,
                           includeHidden: Bool, limits: Limits = indexLimits,
                           contentLimits: ContentLimits = .init(maxFileBytes: DocumentPolicy.previewByteLimit),
                           extraction: SearchExtractionOptions = .init(includePDF: true),
                           reusing previous: SearchIndexSnapshot? = nil,
                           report: (Update) -> Void = { _ in }) async throws -> SearchIndexSnapshot {
        var documents: [SearchIndexDocument] = []
        var final = Update()
        // Byte keys keep distinct Unicode spellings of a name apart, as the store does.
        var unchanged: [Data: SearchIndexDocument] = [:]
        if let previous, previous.includeHidden == includeHidden, previous.extraction == extraction {
            for document in previous.documents where document.entry.size != nil && document.entry.modifiedAt != nil {
                // Indexes saved before truncation was recorded are complete only if not partial.
                guard document.isTruncated == false || (document.isTruncated == nil && !previous.isPartial) else { continue }
                unchanged[Data(document.entry.path.utf8)] = document
            }
        }
        let reusable: ((RemoteEntry) -> SearchIndexDocument?)? = unchanged.isEmpty ? nil : { entry in
            guard entry.kind == .file, entry.link == nil, let document = unchanged[Data(entry.path.utf8)],
                  document.entry.size == entry.size, document.entry.modifiedAt == entry.modifiedAt else { return nil }
            return document
        }
        try await search(query: "", root: root, profile: profile, service: service, includeHidden: includeHidden,
                         limits: limits, content: contentLimits, extraction: extraction,
                         collect: { documents.append($0) }, reusable: reusable) { update in
            final = update; report(update)
        }
        try Task.checkCancellation()
        let summary = SearchIndexSnapshot.PartialSummary(final)
        return SearchIndexSnapshot(documents: documents, includeHidden: includeHidden, extraction: extraction,
                                   isPartial: summary != nil, partialSummary: summary)
    }

    /// Searches saved text only. It intentionally makes no freshness claim and performs no remote IO.
    static func indexedContents(matching query: String, snapshot: SearchIndexSnapshot, includeHidden: Bool,
                                options: SearchQueryOptions = .init(), maxMatches: Int = 500, root: String = "/",
                                report: ((Update) -> Void)? = nil) throws -> Update {
        var update = Update()
        guard !query.isEmpty else { update.isFinished = true; return update }
        let needle = ASCIIRejection(query, sensitive: options.caseSensitive)
        // Asking about 2,000 characters takes some 50 ms. Leave text with others to the full search; later searches ask.
        var reported = 0, questions = 2_000
        for document in snapshot.documents {
            try Task.checkCancellation()
            let entry = document.entry
            // A hidden `.pem` counted as text before certificate previews, so an older saved index can
            // still hold one until it's next updated. It no longer takes part in searches.
            guard RemoteResourcePath.contains(entry.path, in: root), options.accepts(entry),
                  !DocumentPolicy.kind(filename: entry.name).isCertificateFile,
                  includeHidden || !RemotePath.components(of: entry.path, under: root).contains(where: RemotePath.isHidden) else { continue }
            update.filesSearched += 1
            for segment in document.segments {
                if needle?.excludes(segment.text, questions: &questions) == true { continue }
                if let match = firstMatch(in: segment.text, query: query, entry: entry, options: options,
                                          page: segment.page, truncated: document.isTruncated ?? snapshot.isPartial) {
                    guard update.contentMatches.count < max(0, maxMatches) else {
                        update.stop = .matchLimit; update.isFinished = true; return update
                    }
                    update.contentMatches.append(match)
                    if let report, reported == 0 || update.contentMatches.count - reported >= 24 {
                        var part = update
                        part.contentMatches = Array(update.contentMatches.dropFirst(reported))
                        reported = update.contentMatches.count
                        report(part)
                    }
                    break
                }
            }
        }
        update.isFinished = true
        return update
    }
}

public extension RemoteFolderSearch {
    /// Only deltas are delivered to the view. The synchronous API still returns every hit.
    static func savedResults(matching query: String, snapshot: SearchIndexSnapshot, includeHidden: Bool,
                             options: SearchQueryOptions, root: String) -> AsyncThrowingStream<Update, Error> {
        AsyncThrowingStream { stream in
            let worker = Task.detached(priority: .userInitiated) {
                do {
                    var delivered = 0
                    var final = try indexedContents(matching: query, snapshot: snapshot, includeHidden: includeHidden,
                                                    options: options, root: root) { batch in
                        delivered += batch.contentMatches.count
                        stream.yield(batch)
                    }
                    try Task.checkCancellation()
                    final.contentMatches.removeFirst(delivered)
                    stream.yield(final); stream.finish()
                } catch { stream.finish(throwing: error) }
            }
            stream.onTermination = { _ in worker.cancel() }
        }
    }
}

/// A literal phrase must contain each token. Use the longest eligible ASCII
/// token to reject misses. Foundation accepts a few other characters for ASCII ones:
/// ask the original matcher about each word holding one, including the delimiters.
/// Positive candidates always go through the full search with its real options.
struct ASCIIRejection {
    let query: String, bytes: [UInt8], sensitive: Bool, equivalents: ASCIIEquivalents
    init?(_ query: String, sensitive: Bool, equivalents: ASCIIEquivalents? = nil) {
        let tokens = query.utf8.split { $0 == 32 || (9...13).contains($0) }
        guard let token = tokens.lazy.filter({ $0.count <= 64 && $0.allSatisfy { (33...126).contains($0) } })
            .max(by: { $0.count < $1.count }) else { return nil }
        self.query = String(decoding: token, as: UTF8.self)
        self.sensitive = sensitive
        self.equivalents = equivalents ?? (sensitive ? .caseSensitive : .caseInsensitive)
        bytes = sensitive ? Array(token) : token.map { $0 | 32 }
    }
    /// `questions` is how many new characters this may still ask the system about.
    func excludes(_ text: String, questions: inout Int) -> Bool {
        var text = text
        return text.withUTF8 { buffer in
            let mask: UInt8 = sensitive ? 0 : 32
            var start = 0, uncertain = false, checked = 0
            for i in 0...buffer.count {
                let b = i == buffer.count ? 32 : buffer[i]
                if b == 32 || b == 10 || b == 13 || b == 9 {
                    if uncertain {
                        // Text dense with such words, or an unbroken one, is better searched directly.
                        checked += 1
                        guard checked <= 128, i - start <= 1024 else { return false }
                        let word = String(decoding: buffer[max(0, start - 1)..<min(buffer.count, i + 1)], as: UTF8.self)
                        if word.range(of: query, options: equivalents.options) != nil { return false }
                        uncertain = false
                    }
                    start = i + 1
                } else if !(33...126).contains(b) {
                    // The other bytes of a character follow its first.
                    if !uncertain, b & 0xC0 != 0x80 {
                        guard let answer = equivalents.contains(Self.scalar(in: buffer, at: i), questions: &questions) else { return false }
                        uncertain = answer
                    }
                } else if b | mask == bytes[0], buffer.count - i >= bytes.count {
                    var j = 1
                    while j < bytes.count, buffer[i + j] | mask == bytes[j] { j += 1 }
                    if j == bytes.count { return false }
                }
            }
            return true
        }
    }
    /// A string's UTF-8 is always valid, so its first byte gives a character's length.
    private static func scalar(in text: UnsafeBufferPointer<UInt8>, at i: Int) -> UInt32 {
        func next(_ offset: Int) -> UInt32 { UInt32(text[i + offset] & 0x3F) }
        let b = UInt32(text[i])
        if b < 0x80 { return b }
        if b < 0xE0 { return (b & 0x1F) << 6 | next(1) }
        if b < 0xF0 { return (b & 0x0F) << 12 | next(1) << 6 | next(2) }
        return (b & 0x07) << 18 | next(1) << 12 | next(2) << 6 | next(3)
    }
}

/// The characters that the system's search accepts for ASCII text, such as "ß" for "ss", or passes over inside a word.
/// They belong to the system and can change with it, so ask its search about each character the first time one is seen,
/// and keep the answer until the app quits. This can't find a character that only matches next to certain others,
/// or one that matches several ASCII characters its Unicode mappings don't spell.
final class ASCIIEquivalents: Sendable {
    static let caseSensitive = ASCIIEquivalents([]), caseInsensitive = ASCIIEquivalents(.caseInsensitive)

    let options: String.CompareOptions
    private let ascii: [String]
    /// Two bits for each scalar: whether it has been asked about, then the answer. Searches running at the same time
    /// share these. At worst both ask, and get the same answer.
    private nonisolated(unsafe) let answers: UnsafeMutablePointer<Atomic<UInt64>>
    private static let words = 0x110000 / 32

    init(_ options: String.CompareOptions) {
        self.options = options
        // Capitals add nothing when case is ignored.
        ascii = (UInt8(33)...126).filter { !options.contains(.caseInsensitive) || !(65...90).contains($0) }
            .map { String(Unicode.Scalar($0)) }
        answers = .allocate(capacity: Self.words)
        for i in 0..<Self.words { (answers + i).initialize(to: Atomic(0)) }
    }
    deinit { answers.deinitialize(count: Self.words); answers.deallocate() }

    /// Nil if the character is new and there are no questions left.
    func contains(_ value: UInt32, questions: inout Int) -> Bool? {
        let word = Int(value / 32), shift = UInt64(value % 32) * 2
        let known = answers[word].load(ordering: .relaxed) >> shift & 3
        if known != 0 { return known == 3 }
        guard questions > 0, let scalar = Unicode.Scalar(value) else { return nil }
        questions -= 1
        let answer = ask(about: scalar)
        answers[word].bitwiseOr((answer ? 3 : 1) << shift, ordering: .relaxed)
        return answer
    }
    private func ask(about scalar: Unicode.Scalar) -> Bool {
        let text = String(Character(scalar)), properties = scalar.properties
        func accepts(_ text: String, _ query: String) -> Bool { text.range(of: query, options: options) != nil }
        // Passed over, one ASCII character, then ASCII text that its own mappings spell, such as "ffi".
        if accepts("a\(text)b", "ab") || ascii.contains(where: { accepts(text, $0) }) { return true }
        return [properties.lowercaseMapping, properties.uppercaseMapping, properties.titlecaseMapping,
                text.decomposedStringWithCompatibilityMapping, text.folding(options: .caseInsensitive, locale: nil)]
            .contains { $0.utf8.count > 1 && $0.utf8.allSatisfy { (33...126).contains($0) } && accepts(text, $0) }
    }
}
