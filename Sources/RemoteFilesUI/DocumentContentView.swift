import SwiftUI
import Textual
import RemoteFilesCore

/// The sole integration boundary for the Markdown renderer. Source is never editable here: editing is
/// `DocumentEditorView`'s, which the reader presents over this.
public struct DocumentContentView: View {
    public let text: String
    public let markdown: Bool
    public let source: Bool
    public let filename: String?
    public let openDocumentLink: ((URL) -> Void)?
    public let readingPosition: DocumentReadingPosition?
    public let wrapLines: Bool
    private let navigation: ReaderNavigationState?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var localReadingPosition = DocumentReadingPosition()
    @State private var prepared: [MarkdownPart]?
    public let location: RemoteDocumentLocation?
    public let resolver: (any RemoteResourceResolving)?
    @State private var preparedSource: String?
    @State private var preparationFailed = false
    @State private var enhancedRendering = false
    @State private var requiresDiagramScript = false
    @State private var deferInitialOverflow = false
    /// The prepared parts are the pieces of a long document, laid out a few at a time.
    @State private var divided = false
    /// Counts the documents prepared, so a long document's view starts again with each.
    @State private var preparedRevision = 0
    /// Links in the prepared Markdown whose text shows a different address from where they lead.
    @State private var linksToConfirm: Set<URL> = []
    @State private var linkToConfirm: URL?

    public init(text: String, markdown: Bool, source: Bool, filename: String? = nil, location: RemoteDocumentLocation? = nil, resolver: (any RemoteResourceResolving)? = nil, readingPosition: DocumentReadingPosition? = nil, openDocumentLink: ((URL) -> Void)? = nil, wrapLines: Bool = true, navigation: ReaderNavigationState? = nil) {
        self.text = text
        self.markdown = markdown
        self.source = source
        self.filename = filename
        self.location = location; self.resolver = resolver
        self.readingPosition = readingPosition; self.openDocumentLink = openDocumentLink
        self.wrapLines = wrapLines
        self.navigation = navigation
    }

    public var body: some View {
        @Bindable var position = readingPosition ?? localReadingPosition
        Group {
            #if os(iOS)
            if !source, let filename, DocumentPolicy.kind(filename: filename) == .html {
                HTMLContentView(text: text, filename: filename, readingPosition: position, openDocumentLink: openDocumentLink)
            } else if !source, let filename, DocumentPolicy.kind(filename: filename) == .svg {
                SVGContentView(text: text, filename: filename)
            } else if markdown, !source, enhancedRendering {
                EnhancedMarkdownView(text: preparedSource ?? text, diagrams: requiresDiagramScript, readingPosition: position, navigation: navigation,
                                     location: location, resolver: resolver, openDocumentLink: openDocumentLink)
                    .safeAreaInset(edge: .top) { preparationNotice }
            } else if !markdown || source {
                SourceCodeView(text: text, language: markdown ? "markdown" : SourceLanguage.forFilename(filename),
                               bounded: true, readingPosition: position, reveal: navigation?.reveal,
                               wrapLines: SourceLayout.needsBoundedLayout(text) || wrapLines,
                               revealPending: navigation?.pendingRevealID != nil,
                               onReveal: { navigation?.didReveal($0) })
            } else {
                ordinaryContent(position: position)
            }
            #else
            ordinaryContent(position: position)
            #endif
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            position.overflowGeometry.clearLayoutCache()
            StructuredText.clearCodeHighlightCache()
            StructuredText.clearProseLayoutCache()
        }
        #endif
        .confirmingExternalLink($linkToConfirm)
        .task(id: ExactText(text: markdown ? text : "")) {
            await prepareMarkdownIfNeeded()
        }
        .onChange(of: dynamicTypeSize) { _, _ in
            // A long document holds its own place as its pieces take their new heights.
            guard !source, !enhancedRendering, !divided, navigation?.pendingRevealID == nil else { return }
            let position = readingPosition ?? localReadingPosition
            position.overflowGeometry.restoreReadingAnchor { position.rendered = $0 }
        }
    }

    @ViewBuilder private func ordinaryContent(position: DocumentReadingPosition) -> some View {
        @Bindable var position = position
        Group {
            if !markdown || source {
                ScrollView(wrapLines ? .vertical : [.horizontal, .vertical]) {
                    SourceCodeView(text: text, language: markdown ? "markdown" : SourceLanguage.forFilename(filename))
                }
                .modifier(DocumentScrollPreservation(saved: Binding(
                    get: { CGPoint(x: wrapLines ? 0 : position.source.x, y: position.source.y) },
                    set: { position.source = $0 }), ready: true, navigationID: navigation?.pendingRevealID))
                .scrollIndicators(.visible)
                .scrollIndicatorsFlash(onAppear: !wrapLines)
                .id(wrapLines)
                .accessibilityLabel(markdown ? "Markdown source" : "Plain text document")
            } else {
                GeometryReader { viewport in
                let _ = position.noteRenderedContentBuild()
                Group {
                    #if os(iOS)
                    if divided, let prepared {
                        LongDocumentView(parts: prepared, viewportHeight: viewport.size.height, position: position,
                                         navigation: navigation) {
                            preparationNotice
                        } piece: { part in
                            partView(part, viewportHeight: viewport.size.height, position: position, readingGeometry: nil)
                        }
                        .id(preparedRevision)
                    } else {
                        wholeDocument(viewport: viewport.size, position: position)
                    }
                    #else
                    wholeDocument(viewport: viewport.size, position: position)
                    #endif
                }
                .coordinateSpace(name: "readerViewport")
                .accessibilityLabel("Rendered Markdown document")
                .onAppear {
                    deferInitialOverflow = text.utf8.count >= 64 * 1024 && position.rendered == .zero
                }
                }
            }
        }
    }

    /// The document laid out at once: every block has its views from the start.
    private func wholeDocument(viewport: CGSize, position: DocumentReadingPosition) -> some View {
        @Bindable var position = position
        return ScrollView {
            // Textual installs prepared content after its first layout. A lazy stack
            // can retain that initial zero-height row for image-free documents.
            // Mount text eagerly; RemoteInlineImage still gates I/O by viewport geometry.
            VStack(alignment: .leading, spacing: 12) {
                if let prepared {
                    preparationNotice
                    ForEach(prepared) { part in
                        partView(part, viewportHeight: viewport.height, position: position, readingGeometry: position.overflowGeometry)
                    }
                } else if preparationFailed {
                    ContentUnavailableView("Rendered Preview Unavailable", systemImage: "doc.text",
                                           description: Text("Use Source to read or copy this document."))
                } else {
                    #if os(iOS)
                    LoadingPlaceholder(label: "Preparing document…", shape: .document)
                        .padding(-20)
                        .frame(minHeight: 280, alignment: .top)
                    #else
                    ProgressView("Preparing document…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 32)
                    #endif
                }
            }
            #if os(iOS)
            .textual.viewportOverflowRendering(in: "readerViewport", viewportHeight: viewport.height,
                deferInitialOffscreenContent: deferInitialOverflow, geometryCache: position.overflowGeometry)
            #endif
            .padding(20)
            // A wide iPad window keeps lines at a comfortable length.
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .modifier(DocumentScrollPreservation(saved: $position.rendered, ready: prepared != nil,
                                             overflowGeometry: position.overflowGeometry,
                                             navigationID: navigation?.pendingRevealID))
    }

    /// Shown above a rendering that an updated document has yet to replace, or couldn't.
    @ViewBuilder private var preparationNotice: some View {
        if preparationFailed {
            Label("The updated document could not be rendered. Showing the previous rendering.", systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if preparedSource.map({ sameBytes($0, text) }) != true {
            ProgressView("Preparing updated document…")
                .font(.callout)
        }
    }

    @ViewBuilder private func partView(_ part: MarkdownPart, viewportHeight: CGFloat, position: DocumentReadingPosition,
                                       readingGeometry: OverflowGeometryCache?) -> some View {
        switch part.content {
        case .text(let attributed):
            let decorated = navigation?.decorated(attributed, partID: part.id) ?? attributed
            StructuredText(decorated)
                .id(part.id)
                .textual.revealNavigationTarget(navigation?.reveal?.inSource == false ? navigation?.pendingRevealID : nil,
                    onReveal: { navigation?.didReveal($0) })
                .textual.textSelection(.enabled)
                .textual.tableStyle(.overflow(relativeWidth: 3))
                .textual.overflowMode(.scroll)
                .textual.imageAttachmentLoader(NoImageLoader())
                .textual.emojiAttachmentLoader(NoImageLoader())
                .environment(\.openURL, OpenURLAction { url in
                    if DocumentPolicy.allowsExternalLink(url) {
                        guard linksToConfirm.contains(url) else { return .systemAction }
                        linkToConfirm = url
                        return .handled
                    }
                    if DocumentPolicy.isRelativeDocumentLink(url), let openDocumentLink {
                        openDocumentLink(url)
                        return .handled
                    }
                    return .discarded
                })
                .frame(maxWidth: .infinity, alignment: .leading)
        case .image(let reference, let alt):
            #if os(iOS)
            if let location, let resolver {
                RemoteInlineImage(reference: reference, alt: alt, location: location,
                                  resolver: resolver, viewportHeight: viewportHeight,
                                  readingAnchorID: "image-\(part.id)", readingGeometry: readingGeometry)
            } else { Text(alt.isEmpty ? reference : alt).foregroundStyle(.secondary) }
            #else
            Text(alt.isEmpty ? reference : alt).foregroundStyle(.secondary)
            #endif
        }
    }

    private func prepareMarkdownIfNeeded() async {
        guard markdown, preparedSource.map({ sameBytes($0, text) }) != true else { return }
        let input = text
        (readingPosition ?? localReadingPosition).overflowGeometry.documentDidChange(input)
        // Small documents and coordinate restoration keep precise eager layout.
        // Freeze this choice for the mount; ordinary scrolling must not switch renderers.
        deferInitialOverflow = input.utf8.count >= 64 * 1024 &&
            (readingPosition ?? localReadingPosition).rendered == .zero
        preparationFailed = false
        do {
            // The reader's index parsed this text already, and a refused document stays refused. Only
            // a view without a matching index, as in tests and fixtures, parses the text itself.
            let index: DocumentTextIndex
            if let existing = navigation?.index, existing.source.utf8.elementsEqual(input.utf8) { index = existing }
            else { index = try await MarkdownPreparation.shared.prepare(input) }
            guard let result = index.renderableParts else { throw MarkdownPreparation.Refused() }
            guard !Task.isCancelled else { return }
            enhancedRendering = index.requiresEnhancedRendering
            requiresDiagramScript = index.requiresDiagramScript
            linksToConfirm = index.linksNeedingConfirmation
            divided = index.isDivided
            preparedRevision += 1
            prepared = result
            preparedSource = input
            preparationFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            preparationFailed = true
        }
    }
}

private actor MarkdownPreparation {
    static let shared = MarkdownPreparation()
    struct Refused: Error {}
    func prepare(_ text: String) throws -> DocumentTextIndex {
        try Task.checkCancellation()
        return try DocumentTextIndex(text: text, markdown: true)
    }
}

/// Defense in depth: even if a later attributed-content change reintroduces an attachment URL,
/// this loader performs no file or network access. The policy replaces current images with alt text.
private struct NoImageLoader: AttachmentLoader {
    func attachment(for url: URL, text: String, environment: ColorEnvironmentValues) async throws -> BlockedImage {
        throw ImagesDisabled()
    }
    private struct ImagesDisabled: Error {}
}

private struct BlockedImage: Attachment {
    var description: String { "Image preview unavailable" }
    var body: some View { Text(description) }
    func sizeThatFits(_ proposal: ProposedViewSize, in environment: TextEnvironmentValues) -> CGSize { .zero }
}
