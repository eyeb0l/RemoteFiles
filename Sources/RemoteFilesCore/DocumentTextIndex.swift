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
    /// The parts' links that `ExternalLinkPolicy` confirms before opening. Found here, away from the
    /// UI actor, because a document can hold a hundred thousand of them.
    public let linksNeedingConfirmation: Set<URL>
    /// The document is long enough that its text parts are pieces laid out a few at a time
    /// (`LongDocument`), rather than everything between two images.
    public let isDivided: Bool
    private let rendered: [(Int, String)]

    /// Parses Markdown once. Throws only `CancellationError`, between its phases; the parse itself
    /// can't be interrupted.
    ///
    /// `dividedAbove` is the cost of laying the text out past which it is divided into pieces.
    public init(text: String, markdown: Bool, dividedAbove: Int = LongDocument.dividedAbove) throws {
        source = text
        guard markdown else {
            self.parts = []; self.headings = []; self.rendered = []; self.isSourceOnly = false; self.requiresEnhancedRendering = false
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
                                                                      checkingEnhancedRendering: true)
            // The rich renderer lays its page out itself: it has no pieces, and what one may cost is no
            // bound on it.
            plan = enhanced ? LongDocument.Plan() : try LongDocument.plan(document, dividedAbove: dividedAbove)
            requiresEnhancedRendering = enhanced
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Source is then the only way to read the document, so Find must still work there.
            self.parts = []; self.headings = []; self.rendered = []; self.isSourceOnly = true; self.requiresEnhancedRendering = false
            self.linksNeedingConfirmation = []; self.isDivided = false
            return
        }
        let divided = plan.isDivided
        var preparedParts: [MarkdownPart] = []
        var textSlices: [(id: Int, range: Range<AttributedString.Index>)] = []
        var rendered: [(Int, String)] = []
        var cuts = plan.cuts[...], stretch = 0
        func appendPiece(_ range: Range<AttributedString.Index>, after: LongDocument.Cut?, before: LongDocument.Cut?, charactersBefore: inout Int) {
            guard !range.isEmpty else { return }
            let value = AttributedString(document[range]), id = preparedParts.count
            let string = String(value.characters)
            var piece: MarkdownPart.Piece?
            if divided {
                var blocks = 0, cost = 0, last: Int?, first = true
                for run in value.runs {
                    let components = run.presentationIntent?.components ?? []
                    let leaf = components.first?.identity
                    if first || leaf != last { blocks += 1; cost += LongDocument.cost(of: components) }
                    first = false; last = leaf
                }
                piece = .init(blocks: blocks, cost: cost, length: string.utf16.count, continuesListBefore: after?.insideList ?? false,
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
        isDivided = divided
    }

    public func matches(_ query: String, inSource: Bool, limit: Int = 1_000) throws -> DocumentTextMatches {
        guard !query.isEmpty, limit > 0 else { return .init(targets: [], truncated: false) }
        var targets: [DocumentTextTarget] = []
        let texts: [(Int?, String)] = inSource ? [(nil, source)] : rendered.map { ($0.0, $0.1) }
        for (part, text) in texts {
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
