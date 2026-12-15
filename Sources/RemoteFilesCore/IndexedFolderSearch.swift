import Foundation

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
        var reported = 0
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
                if needle?.excludes(segment.text) == true { continue }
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
/// token to reject misses. For each word with Unicode or control
/// bytes ask the original matcher about that word, including the delimiters.
/// Positive candidates always go through the full search with its real options.
struct ASCIIRejection {
    let query: String, bytes: [UInt8], sensitive: Bool
    init?(_ query: String, sensitive: Bool) {
        let tokens = query.utf8.split { $0 == 32 || (9...13).contains($0) }
        guard let token = tokens.lazy.filter({ $0.count <= 64 && $0.allSatisfy { (33...126).contains($0) } })
            .max(by: { $0.count < $1.count }) else { return nil }
        self.query = String(decoding: token, as: UTF8.self)
        self.sensitive = sensitive
        bytes = sensitive ? Array(token) : token.map { $0 | 32 }
    }
    func excludes(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { buffer in
            let mask: UInt8 = sensitive ? 0 : 32
            let options: String.CompareOptions = sensitive ? [] : .caseInsensitive
            var start = 0, unknown = false, checked = 0
            for i in 0...buffer.count {
                let b = i == buffer.count ? 32 : buffer[i]
                if b == 32 || b == 10 || b == 13 || b == 9 {
                    if unknown {
                        // A dense or unbroken non-ASCII segment is better searched directly.
                        checked += 1
                        guard checked <= 128, i - start <= 1024 else { return false }
                        let word = String(decoding: buffer[max(0, start - 1)..<min(buffer.count, i + 1)], as: UTF8.self)
                        if word.range(of: query, options: options) != nil { return false }
                        unknown = false
                    }
                    start = i + 1
                } else if !(33...126).contains(b) {
                    unknown = true
                } else if b | mask == bytes[0], buffer.count - i >= bytes.count {
                    var j = 1
                    while j < bytes.count, buffer[i + j] | mask == bytes[j] { j += 1 }
                    if j == bytes.count { return false }
                }
            }
            return true
        }
    }
}
