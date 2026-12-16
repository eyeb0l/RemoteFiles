import Foundation

/// Ranges use UTF-16, matching Foundation search and native text selection.
public struct DocumentTextTarget: Equatable, Sendable {
    public let partID: Int?
    public let range: NSRange
    public init(partID: Int?, range: NSRange) { self.partID = partID; self.range = range }
}

public struct DocumentHeading: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let level: Int
    public let target: DocumentTextTarget
}

public struct DocumentTextMatches: Sendable {
    public let targets: [DocumentTextTarget]
    public let truncated: Bool
}

/// Prepared once per text revision, away from the UI actor. Rendered searches use
/// visible Markdown characters rather than link destinations or formatting syntax.
public struct DocumentTextIndex: Sendable {
    public let source: String
    public let parts: [MarkdownPart]
    public let headings: [DocumentHeading]
    /// The Markdown could not be prepared, for example past a structure limit, so nothing is
    /// rendered: there are no parts or headings, and only the source can be searched.
    public let isSourceOnly: Bool
    /// The parts to render, or nil when the document was refused: no parts then means "not
    /// rendered", which a reader must not show as an empty document.
    public var renderableParts: [MarkdownPart]? { isSourceOnly ? nil : parts }
    /// Whether the rendered document needs the rich renderer (`EnhancedMarkdownPolicy`), decided from
    /// the same parse as the parts. Never for a refused document, which isn't rendered at all.
    public let requiresEnhancedRendering: Bool
    public let requiresDiagramScript: Bool
    /// The parts' links that `ExternalLinkPolicy` confirms before opening. Found here, away from the
    /// UI actor, because a document can hold a hundred thousand of them.
    public let linksNeedingConfirmation: Set<URL>
    /// The document is long enough that its text parts are pieces laid out a few at a time
    /// (`LongDocument`), rather than everything between two images.
    public let isDivided: Bool
    private let rendered: [(Int, String)]
    private struct Span: Sendable {
        let source: NSRange, part: Int, offset: Int
    }
    private var spans: [Span] = []

    /// Parses Markdown once. Throws only `CancellationError`, between its phases; the parse itself
    /// can't be interrupted.
    ///
    /// `dividedAbove` is the cost of laying the text out past which it is divided into pieces.
    public init(text: String, markdown: Bool, dividedAbove: Int = LongDocument.dividedAbove, mappingSource: Bool = false) throws {
        source = text
        guard markdown else {
            self.parts = []; self.headings = []; self.rendered = []; self.isSourceOnly = false; self.requiresEnhancedRendering = false
            requiresDiagramScript = false
            self.linksNeedingConfirmation = []; self.isDivided = false
            return
        }
        // Index the original structure before splitting images into their own views.
        // An inline image can divide one heading across several rendering parts.
        let document: AttributedString
        let plan: LongDocument.Plan
        do {
            let enhanced: Bool
            (document, enhanced) = try DocumentPolicy.prepareMarkdown(text, preserveImages: true, preserveDocumentLinks: true,
                                                                      checkingEnhancedRendering: true, keepingSourcePositions: mappingSource)
            // The rich renderer lays its page out itself: it has no pieces, and what one may cost is no
            // bound on it.
            plan = enhanced ? LongDocument.Plan() : try LongDocument.plan(document, dividedAbove: dividedAbove)
            requiresEnhancedRendering = enhanced
            requiresDiagramScript = enhanced && EnhancedMarkdownPolicy.mayContainDiagram(text, parsed: document)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Source is then the only way to read the document, so Find must still work there.
            self.parts = []; self.headings = []; self.rendered = []; self.isSourceOnly = true; self.requiresEnhancedRendering = false
            requiresDiagramScript = false
            self.linksNeedingConfirmation = []; self.isDivided = false
            return
        }
        let divided = plan.isDivided
        var preparedParts: [MarkdownPart] = []
        var textSlices: [(id: Int, range: Range<AttributedString.Index>)] = []
        var rendered: [(Int, String)] = []
        var mapped: [Span] = []
        let original = mappingSource ? text as NSString : nil
        var cuts = plan.cuts[...], stretch = 0
        func appendPiece(_ range: Range<AttributedString.Index>, after: LongDocument.Cut?, before: LongDocument.Cut?, charactersBefore: inout Int) {
            guard !range.isEmpty else { return }
            var value = AttributedString(document[range])
            let id = preparedParts.count
            if let original {
                var offset = 0
                for run in value.runs {
                    let literal = String(value[run.range].characters)
                    defer { offset += literal.utf16.count }
                    guard let position = run.markdownSourcePosition, let indices = Range(position, in: text) else { continue }
                    let range = NSRange(indices, in: text)
                    // Escapes, replacements and synthetic newlines can make a run's
                    // offsets differ. Only an exact copy has a one-to-one mapping.
                    guard range.length == literal.utf16.count, NSMaxRange(range) <= original.length,
                          original.substring(with: range).utf8.elementsEqual(literal.utf8) else { continue }
                    mapped.append(Span(source: range, part: id, offset: offset))
                }
                value.markdownSourcePosition = nil
            }
            let string = String(value.characters)
            var piece: MarkdownPart.Piece?
            if divided {
                let metrics = LongDocument.measure(value)
                piece = .init(blocks: metrics.blocks, cost: metrics.cost, length: string.utf16.count,
                              codeBlocks: metrics.codeBlocks, codeLines: metrics.codeLines, proseLength: metrics.proseLength,
                              continuesListBefore: after?.insideList ?? false,
                              continuesListAfter: before?.insideList ?? false, stretch: stretch,
                              charactersBefore: charactersBefore, characters: string.count)
                charactersBefore += string.count
            }
            preparedParts.append(.init(id: id, content: .text(value), piece: piece))
            textSlices.append((id, range))
            rendered.append((id, string))
        }
        /// The text between two images: one part, or for a long document its pieces.
        func appendText(_ range: Range<AttributedString.Index>) {
            guard !range.isEmpty else { return }
            var start = range.lowerBound, after: LongDocument.Cut?, charactersBefore = 0
            while let cut = cuts.first, cut.index < range.upperBound {
                cuts.removeFirst()
                guard cut.index > start else { continue }
                appendPiece(start..<cut.index, after: after, before: cut, charactersBefore: &charactersBefore)
                start = cut.index; after = cut
            }
            appendPiece(start..<range.upperBound, after: after, before: nil, charactersBefore: &charactersBefore)
            stretch += 1
        }
        var start = document.startIndex
        for run in document.runs where run.imageURL != nil {
            try Task.checkCancellation()
            appendText(start..<run.range.lowerBound)
            preparedParts.append(.init(id: preparedParts.count, content: .image(reference: run.imageURL!.absoluteString,
                alt: String(document[run.range].characters).replacingOccurrences(of: "\u{FFFC}", with: ""))))
            start = run.range.upperBound
        }
        appendText(start..<document.endIndex)

        var headings: [DocumentHeading] = []
        var usedIDs: Set<String> = []
        var nextSuffix: [String: Int] = [:]
        var currentID: Int?
        var currentLevel = 0
        var currentTitle = ""
        var currentTarget: DocumentTextTarget?
        func finishHeading() {
            let title = currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            // An image-only heading has no selectable text geometry to reveal.
            guard !title.isEmpty, let target = currentTarget else { return }
            let base = Self.slug(title)
            var suffix = nextSuffix[base, default: 0]
            var id = suffix == 0 ? base : "\(base)-\(suffix)"
            while usedIDs.contains(id) { suffix += 1; id = "\(base)-\(suffix)" }
            nextSuffix[base] = suffix + 1
            usedIDs.insert(id)
            headings.append(.init(id: id, title: title, level: currentLevel, target: target))
        }
        var sliceIndex = 0, sliceOffset = 0
        for run in document.runs {
            try Task.checkCancellation()
            let value = String(document[run.range].characters)
            let heading = run.presentationIntent?.components.first(where: {
                if case .header = $0.kind { return true }; return false
            })
            if heading?.identity != currentID {
                finishHeading(); currentTitle = ""; currentTarget = nil
                currentID = heading?.identity
            }
            var runTarget: DocumentTextTarget?
            if run.imageURL == nil {
                while sliceIndex < textSlices.count, run.range.lowerBound >= textSlices[sliceIndex].range.upperBound {
                    sliceIndex += 1; sliceOffset = 0
                }
                if sliceIndex < textSlices.count {
                    runTarget = .init(partID: textSlices[sliceIndex].id,
                        range: NSRange(location: sliceOffset, length: value.utf16.count))
                    sliceOffset += value.utf16.count
                }
            }
            if let heading, case .header(let level) = heading.kind {
                currentLevel = level
                currentTitle += value.replacingOccurrences(of: "\u{FFFC}", with: "")
                if let target = runTarget {
                    if let previous = currentTarget {
                        if previous.partID == target.partID, NSMaxRange(previous.range) == target.range.location {
                            currentTarget = .init(partID: previous.partID,
                                range: NSRange(location: previous.range.location, length: previous.range.length + target.range.length))
                        }
                    } else if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { currentTarget = target }
                }
            }
        }
        finishHeading()
        try Task.checkCancellation()
        linksNeedingConfirmation = ExternalLinkPolicy.linksNeedingConfirmation(in: preparedParts)
        parts = preparedParts; self.rendered = rendered; self.headings = headings; isSourceOnly = false
        spans = mapped
        isDivided = divided
    }

    public func matches(_ query: String, inSource: Bool, limit: Int = 1_000, options: SearchQueryOptions? = nil) throws -> DocumentTextMatches {
        guard !query.isEmpty, limit > 0 else { return .init(targets: [], truncated: false) }
        var targets: [DocumentTextTarget] = []
        let texts: [(Int?, String)] = inSource ? [(nil, source)] : rendered.map { ($0.0, $0.1) }
        for (part, text) in texts {
            if let options {
                var start = text.startIndex
                while let range = options.range(in: text, query: query, from: start) {
                    try Task.checkCancellation()
                    guard targets.count < limit else { return .init(targets: targets, truncated: true) }
                    targets.append(.init(partID: part, range: NSRange(range, in: text)))
                    guard range.upperBound > start else { break }
                    start = range.upperBound
                }
                continue
            }
            let string = text as NSString
            var start = 0
            while start < string.length {
                try Task.checkCancellation()
                let range = string.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                    range: NSRange(location: start, length: string.length - start))
                guard range.location != NSNotFound, range.length > 0 else { break }
                if targets.count == limit { return .init(targets: targets, truncated: true) }
                targets.append(.init(partID: part, range: range))
                start = NSMaxRange(range)
            }
        }
        return .init(targets: targets, truncated: false)
    }

    /// Prefer the exact display-safe context, even if earlier lines were inserted.
    /// If that passage is gone, another occurrence of the query is not its replacement.
    public func locate(_ passage: Passage, preferRendered: Bool) throws -> (matches: DocumentTextMatches, selected: Int, source: Bool) {
        let raw = try matches(passage.query, inSource: true, options: passage.options)
        var selected = 0
        if let snippet = passage.snippet {
            let changed = (DocumentTextMatches(targets: [], truncated: false), 0, true)
            var found: Int?
            var context: Range<String.Index>?
            for (index, target) in raw.targets.enumerated() {
                try Task.checkCancellation()
                let start = String.Index(utf16Offset: target.range.location, in: source)
                if let anchor = passage.anchor {
                    guard let verified = anchor.verifiedContext(in: source, at: start) else { continue }
                    context = verified
                } else if !RemoteFolderSearch.snippet(in: source, at: start).utf8.elementsEqual(snippet.utf8) {
                    continue
                }
                guard found == nil else { return changed }
                found = index
            }
            guard let found else { return changed }
            // Find stops at its limit and skips overlaps. A multiline context
            // can overlap another on either side of the sole verified hit.
            let multiline = passage.query.contains(where: \.isNewline)
            if raw.truncated || multiline, let anchor = passage.anchor, let context,
               anchor.hasDuplicate(of: context, in: source, includingEarlier: multiline) { return changed }
            selected = found
        } else if raw.targets.count > 1, passage.line > 1 {
            var line = 1, offset = 0
            for character in source {
                if character.isNewline { line += 1 }
                offset += character.utf16.count
                if line >= passage.line { break }
            }
            if let target = raw.targets.firstIndex(where: { $0.range.location >= offset }) { selected = target }
        }
        guard preferRendered, !raw.targets.isEmpty else { return (raw, selected, true) }
        // Project the source occurrences themselves. An unrelated rendered phrase
        // may have the same spelling and count as a hidden link destination.
        var visible: [DocumentTextTarget] = []
        var span = spans.startIndex
        for target in raw.targets {
            try Task.checkCancellation()
            while span < spans.endIndex, NSMaxRange(spans[span].source) <= target.range.location { span += 1 }
            guard span < spans.endIndex, spans[span].source.location <= target.range.location,
                  NSMaxRange(spans[span].source) >= NSMaxRange(target.range) else { return (raw, selected, true) }
            let location = spans[span].offset + target.range.location - spans[span].source.location
            visible.append(.init(partID: spans[span].part, range: NSRange(location: location, length: target.range.length)))
        }
        return (.init(targets: visible, truncated: raw.truncated), selected, false)
    }

    public func heading(fragment: String) -> DocumentHeading? {
        // URLComponents.fragment is already percent-decoded. Do not decode a second time.
        if fragment.isEmpty, let first = rendered.first, let character = first.1.first {
            return .init(id: "", title: "Top", level: 1,
                         target: .init(partID: first.0, range: NSRange(location: 0, length: String(character).utf16.count)))
        }
        return headings.first { $0.id == fragment }
    }

    public static func slug(_ title: String) -> String {
        String(title.lowercased().filter { $0.isLetter || $0.isNumber || $0.isWhitespace || $0 == "-" || $0 == "_" }
            .map { $0.isWhitespace ? "-" : $0 })
    }
}
