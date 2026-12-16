#if os(iOS)
import SwiftUI
import WebKit
import RemoteFilesCore

struct EnhancedMarkdownView: View {
    let text: String
    let diagrams: Bool
    let readingPosition: DocumentReadingPosition
    let navigation: ReaderNavigationState?
    let location: RemoteDocumentLocation?
    let resolver: (any RemoteResourceResolving)?
    let openDocumentLink: ((URL) -> Void)?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var scripts: [String]?
    @State private var loadedDiagrams: Bool?
    @State private var rules: WKContentRuleList?
    @State private var retry = 0
    @State private var error: String?
    @State private var loaded = false
    @State private var imagePresentation: ImagePresentation?
    @State private var linkToConfirm: URL?

    var body: some View {
        ZStack {
            if let error {
                ContentUnavailableView {
                    Label("Rendered Preview Unavailable", systemImage: "doc.text")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { retry &+= 1 }
                }
            } else if loadedDiagrams == diagrams, let scripts, let rules {
                EnhancedMarkdownWebView(text: text, scripts: scripts, rules: rules, diagrams: diagrams,
                    readingPosition: readingPosition, navigation: navigation,
                    location: location, resolver: resolver, active: scenePhase == .active,
                    onFinish: { loaded = true }, onFailure: { error = $0 },
                    openExternalLink: { openURL($0) }, openDocumentLink: openDocumentLink,
                    openImage: { reference, alt in
                        guard let location else { return }
                        imagePresentation = .init(reference: reference,
                            filename: URLComponents(string: reference)?.path.split(separator: "/").last.map(String.init) ?? reference,
                            location: location, alt: alt)
                    }, confirmExternalLink: { linkToConfirm = $0 })
                    // Scripts are fixed when a web view is made. New text that needs others gets a new one.
                    .id(diagrams)
                    .scrollsToBottomEdge()
                    // WebKit paints before it reports the page finished, which showed the text through
                    // the placeholder's skeleton for a second on iPad. Show one or the other.
                    .opacity(loaded ? 1 : 0)
                    .accessibilityHidden(!loaded)
                if !loaded { LoadingPlaceholder(label: "Rendering Markdown…", shape: .document) }
            } else { LoadingPlaceholder(label: "Preparing Markdown…", shape: .document) }
        }
        .confirmingExternalLink($linkToConfirm)
        .task(id: PreviewRequest(text: ExactText(text: text), retry: retry)) {
            error = nil; loaded = false
            do {
                let assets = try await MarkdownRendererAssets.shared.load(diagrams: diagrams)
                let blockers = try await SVGResourceBlocker.rules()
                try Task.checkCancellation()
                scripts = assets; loadedDiagrams = diagrams; rules = blockers
                try await Task.sleep(for: .seconds(20))
                if !loaded { error = "This Markdown could not finish rendering. Use Source to inspect it." }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .fullScreenCover(item: $imagePresentation) { item in
            if let resolver { RemoteImageViewer(item: item, resolver: resolver).coversKeyboardCommands() }
        }
    }
}

actor MarkdownRendererAssets {
    static let shared = MarkdownRendererAssets()
    private var scripts: [Bool: [String]] = [:]
    var cachedCount: Int { scripts.count }
    func clear() { scripts.removeAll() }
    func load(diagrams: Bool) throws -> [String] {
        if let cached = scripts[diagrams] { return cached }
        let result = try EnhancedMarkdownPolicy.rendererScripts(includingDiagrams: diagrams)
        scripts[diagrams] = result
        return result
    }
}

struct EnhancedMarkdownWebView: UIViewRepresentable {
    let text: String
    let scripts: [String]
    let rules: WKContentRuleList
    var diagrams = false
    let readingPosition: DocumentReadingPosition
    let navigation: ReaderNavigationState?
    let location: RemoteDocumentLocation?
    let resolver: (any RemoteResourceResolving)?
    let active: Bool
    let onFinish: () -> Void
    let onFailure: (String) -> Void
    let openExternalLink: (URL) -> Void
    let openDocumentLink: ((URL) -> Void)?
    let openImage: (String, String) -> Void
    /// Given a link whose text calls for a look at where it leads first. Without this, every link opens.
    var confirmExternalLink: ((URL) -> Void)? = nil

    static let html = """
    <!doctype html><html><head><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <style>:root{color-scheme:light dark;overflow-anchor:none!important}body{font:var(--rf-body-size,17px) -apple-system,sans-serif;-webkit-text-size-adjust:100%;margin:20px;overflow-wrap:break-word;line-height:1.5}main{max-width:720px;margin-inline:auto}h1,h2,h3{line-height:1.2;margin-block:1.3em .5em;font-weight:700}h1{font-size:1.65em;margin-block-start:.6em}h2{font-size:1.38em}h3{font-size:1.18em;font-weight:600}pre{overflow:auto;padding:12px 14px;background:rgba(128,128,128,.12);border-radius:12px;font-size:.86em}code{font-family:ui-monospace,monospace}table{display:block;overflow:auto;border-collapse:collapse}td,th{border:1px solid rgba(128,128,128,.35);padding:6px 10px}blockquote{margin-inline:0;padding-inline:14px;border-inline-start:3px solid rgba(128,128,128,.35);opacity:.72}img,svg{max-width:100%;height:auto}.rf-diagram,.rf-math-display{display:block;overflow:auto;margin-block:16px}.rf-error{display:block;color:GrayText}.rf-image{display:block;border:0;border-radius:8px;padding:8px;width:100%;min-height:80px;background:rgba(128,128,128,.1);color:inherit;font:inherit}math{font-size:1.15em}a{color:LinkText}</style>
    </head><body><main id="rf-content"></main></body></html>
    """

    static func configuration(rules: WKContentRuleList, scripts: [String]) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // Document-supplied JavaScript never runs. App-owned scripts are injected into an isolated world.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.userContentController.add(rules)
        for source in scripts {
            configuration.userContentController.addUserScript(WKUserScript(source: source,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        return configuration
    }
    static func bodyPointSize(for size: DynamicTypeSize) -> CGFloat {
        let category: UIContentSizeCategory
        switch size {
        case .xSmall: category = .extraSmall
        case .small: category = .small
        case .medium: category = .medium
        case .large: category = .large
        case .xLarge: category = .extraLarge
        case .xxLarge: category = .extraExtraLarge
        case .xxxLarge: category = .extraExtraExtraLarge
        case .accessibility1: category = .accessibilityMedium
        case .accessibility2: category = .accessibilityLarge
        case .accessibility3: category = .accessibilityExtraLarge
        case .accessibility4: category = .accessibilityExtraExtraLarge
        case .accessibility5: category = .accessibilityExtraExtraExtraLarge
        @unknown default: category = .large
        }
        return UIFont.preferredFont(forTextStyle: .body,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: category)).pointSize
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = Self.configuration(rules: rules, scripts: scripts)
        configuration.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "markdownImage")
        let view = AnchoredHTMLWebView(frame: .zero, configuration: configuration)
        // A long press would otherwise offer a preview of a link, which may load its destination.
        view.allowsLinkPreview = false
        view.navigationDelegate = context.coordinator; view.scrollView.delegate = context.coordinator
        view.accessibilityIdentifier = "Rendered Markdown document"
        view.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.attach(view)
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        let wasActive = coordinator.parent.active
        coordinator.parent = self
        (view as? BottomEdgeWebView)?.bottomEdgeInset = context.environment.bottomEdgeInset
        coordinator.isDark = context.environment.colorScheme == .dark
        coordinator.bodyPointSize = Self.bodyPointSize(for: context.environment.dynamicTypeSize)
        if active, !wasActive, coordinator.finished {
            view.evaluateJavaScript("RemoteFilesMarkdown.resumeImages()", in: nil, in: .defaultClient) { _ in }
        }
        if !active { coordinator.cancelImages() }
        coordinator.resumeTrackingIfNeeded()
        if coordinator.text.map({ sameBytes($0, text) }) != true {
            coordinator.loadDocument(in: view)
        } else { coordinator.updateTheme(); coordinator.updateTextSize(); coordinator.revealIfNeeded() }
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.cancelImages(); coordinator.textSizeTask?.cancel(); coordinator.detach()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "markdownImage", contentWorld: .defaultClient)
        view.stopLoading(); view.navigationDelegate = nil; view.scrollView.delegate = nil
    }

    @MainActor final class Coordinator: WebReadingCoordinator, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: EnhancedMarkdownWebView
        var finished: Bool { finishedLoading }
        var isDark = false
        private var renderedDark = false
        var imageGeneration = 0
        var textSizeTask: Task<Void, Never>?
        var bodyPointSize: CGFloat = 17
        private var appliedBodyPointSize: CGFloat?
        var images: [(reference: String, alt: String)] = []
        var imageTasks: [Int: Task<Void, Never>] = [:]
        var pendingImages: [Int] = []
        var lastReveal: UUID?
        init(parent: EnhancedMarkdownWebView) {
            self.parent = parent
            super.init(readingPosition: parent.readingPosition)
        }
        func loadDocument(in view: WKWebView, recovering: Bool = false) {
            cancelImages(); images = []; textSizeTask?.cancel(); lastReveal = nil
            beginLoading(parent.text, recovering: recovering)
            navigation = view.loadHTMLString(EnhancedMarkdownWebView.html, baseURL: nil)
        }
        func cancelImages() {
            pendingImages.removeAll()
            // Keep slots occupied until even a non-interruptible encoder has actually returned.
            imageTasks.values.forEach { $0.cancel() }
        }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation, let source = text else { return }
            initialNavigation = false
            appliedBodyPointSize = bodyPointSize
            renderedDark = isDark
            view.callAsyncJavaScript("document.documentElement.style.setProperty('--rf-body-size', bodySize + 'px'); return await RemoteFilesMarkdown.render(source, dark)",
                arguments: ["source": source, "bodySize": bodyPointSize, "dark": isDark],
                in: nil, in: .defaultClient) { [weak self, weak view] result in
                guard let self, self.active, let view, navigation === self.navigation else { return }
                switch result {
                case .success(let result):
                    guard let result = result as? [String: Any], let generation = result["generation"] as? Int else {
                        self.parent.onFailure("The Markdown renderer returned no content. Use Source to inspect it."); return
                    }
                    self.imageGeneration = generation
                    self.images = (result["images"] as? [[String: String]] ?? []).prefix(EnhancedMarkdownPolicy.maximumImages).map {
                        ($0["reference"] ?? "", $0["alt"] ?? "")
                    }
                    let height = CGFloat((result["height"] as? NSNumber)?.doubleValue ?? 0)
                    self.afterNativeGeometry(of: view, documentHeight: height) { [weak self, weak view] in
                        guard let self, self.active, let view, navigation === self.navigation else { return }
                        let scroll = view.scrollView
                        let geometryCommitted = scroll.contentSize.height + 1 >= height * scroll.zoomScale
                        // During process recovery this can still be the old document's geometry.
                        // Keep WebKit's commit offset until the shared restorer resolves the passage,
                        // so its reset to the top cannot look like a user cancelling restoration.
                        let restoreAfterCommit = self.recovered || !geometryCommitted
                        if !restoreAfterCommit {
                            let limit = scroll.maximumReadingOffset, saved = self.readingPosition.rendered
                            let target = CGPoint(x: min(max(0, saved.x), limit.x), y: min(max(0, saved.y), limit.y))
                            scroll.setContentOffset(target, animated: false)
                        }
                        self.finishedLoading = true
                        self.markLoadSucceeded()
                        self.resumeTrackingIfNeeded()
                        if self.readingPosition.htmlAnchor != nil || restoreAfterCommit { self.restorePosition() }
                        else { self.captureSettledPosition() }
                        self.updateTheme(); self.updateTextSize(); self.parent.onFinish(); self.revealIfNeeded()
                        // On a slow runner, IntersectionObserver can post `load` before callAsyncJavaScript's
                        // reply sets `imageGeneration`, causing Swift to drop the first request. Re-observe
                        // any images not already queued or loading.
                        if !self.images.isEmpty {
                            let received = Array(Set(self.pendingImages).union(self.imageTasks.keys))
                            view.callAsyncJavaScript("RemoteFilesMarkdown.resumeImages(received)",
                                arguments: ["received": received], in: nil, in: .defaultClient) { _ in }
                        }
                        self.drainImages()
                    }
                case .failure:
                    self.parent.onFailure("This Markdown could not be rendered. Use Source or refresh to try again.")
                }
            }
        }
        func updateTheme() {
            guard active, finished, parent.diagrams, let view, renderedDark != isDark else { return }
            renderedDark = isDark
            view.callAsyncJavaScript("await RemoteFilesMarkdown.setTheme(dark, adjustScroll)",
                                     arguments: ["dark": isDark, "adjustScroll": !restoring],
                                     in: nil, in: .defaultClient) { _ in }
        }
        func updateTextSize() {
            guard active, finished, let view, appliedBodyPointSize != bodyPointSize else { return }
            let size = bodyPointSize
            appliedBodyPointSize = size
            textSizeTask?.cancel()
            textSizeTask = Task { [weak self, weak view] in
                guard let self, let view else { return }
                await self.capturePosition()
                guard !Task.isCancelled, self.active, self.finished else { return }
                self.restorePosition()
                view.callAsyncJavaScript("document.documentElement.style.setProperty('--rf-body-size', bodySize + 'px')",
                    arguments: ["bodySize": size], in: nil, in: .defaultClient) { _ in }
            }
        }
        func revealIfNeeded() {
            guard finished, let view, let navigation = parent.navigation else { return }
            if !navigation.isFinding, navigation.reveal == nil, lastReveal != nil {
                lastReveal = nil
                view.evaluateJavaScript("RemoteFilesMarkdown.clearSelection()", in: nil, in: .defaultClient) { _ in }
            }
            guard let reveal = navigation.reveal, !reveal.inSource,
                  navigation.pendingRevealID == reveal.id, lastReveal != reveal.id else { return }
            cancelRestoration()
            lastReveal = reveal.id
            let heading = navigation.index?.headings.first { $0.target == reveal.target }
            var text = navigation.query, occurrence = navigation.selected
            if text.isEmpty, let part = navigation.index?.parts.first(where: { $0.id == reveal.target.partID }),
               case .text(let attributed) = part.content {
                text = (String(attributed.characters) as NSString).substring(with: reveal.target.range); occurrence = 0
            }
            view.callAsyncJavaScript("return RemoteFilesMarkdown.reveal(text, occurrence, heading)",
                arguments: ["text": text, "occurrence": occurrence, "heading": heading?.id as Any? ?? NSNull()],
                in: nil, in: .defaultClient) { result in
                    // A missing rendered match remains pending; Source can reveal the original notation.
                    if case .success(let value) = result, value as? Bool == true { navigation.didReveal(reveal.id) }
                }
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard active, parent.active, message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any] else { return }
            if body["kind"] as? String == "link", let reference = body["reference"] as? String,
               let url = URL(string: reference) {
                if DocumentPolicy.allowsExternalLink(url) {
                    ExternalLinkText.open(url, from: message.webView, open: parent.openExternalLink, confirm: parent.confirmExternalLink)
                }
                else if DocumentPolicy.isRelativeDocumentLink(url) { parent.openDocumentLink?(url) }
                return
            }
            guard let index = body["index"] as? Int,
                  index >= 0, index < EnhancedMarkdownPolicy.maximumImages,
                  let revision = body["generation"] as? Int else { return }
            guard revision == imageGeneration, images.indices.contains(index) else { return }
            switch body["kind"] as? String {
            case "open" where finished: parent.openImage(images[index].reference, images[index].alt)
            case "load": loadImage(index)
            case "unload":
                pendingImages.removeAll { $0 == index }
                imageTasks[index]?.cancel()
            default: break
            }
        }
        func loadImage(_ index: Int) {
            guard imageTasks[index]?.isCancelled != false, !pendingImages.contains(index) else { return }
            pendingImages.append(index)
            drainImages()
        }
        private func drainImages() {
            guard active, parent.active, finished, let resolver = parent.resolver, let location = parent.location else { return }
            while imageTasks.count < 2, let next = pendingImages.firstIndex(where: { imageTasks[$0] == nil }) {
                let index = pendingImages.remove(at: next)
                guard images.indices.contains(index) else { continue }
                let image = images[index], generation = imageGeneration, load = navigation
                imageTasks[index] = Task { [weak self] in
                    defer { self?.imageTasks[index] = nil; self?.drainImages() }
                    var data = "", failureMessage = ""
                    do {
                        try Task.checkCancellation()
                        let file = try await resolver.localFile(for: image.reference, in: location)
                        let decoded = try await RemoteImageDecoder.shared.decode(file, maxPixel: 1600)
                        try Task.checkCancellation()
                        data = try await Self.dataURL(for: decoded)
                    } catch is CancellationError { return }
                    catch { failureMessage = error.localizedDescription }
                    guard let self, self.active, load === self.navigation, !Task.isCancelled, let view = self.view else { return }
                    _ = try? await view.callAsyncJavaScript("RemoteFilesMarkdown.setImage(index, generation, data, error)",
                        arguments: ["index": index, "generation": generation, "data": data, "error": failureMessage], in: nil, contentWorld: .defaultClient)
                }
            }
        }
        nonisolated static func dataURL(for image: DisplayImage) async throws -> String {
            try await Task.detached(priority: .userInitiated) {
                let uiImage = UIImage(cgImage: image.image)
                let opaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.image.alphaInfo)
                guard let encoded = opaque ? uiImage.jpegData(compressionQuality: 0.82) : uiImage.pngData() else {
                    throw RemoteResourceError.notImage
                }
                return (opaque ? "data:image/jpeg;base64," : "data:image/png;base64,") + encoded.base64EncodedString()
            }.value
        }
        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if initialNavigation, action.navigationType == .other, action.targetFrame?.isMainFrame == true,
               action.request.url?.absoluteString == "about:blank" { decisionHandler(.allow); return }
            if action.navigationType == .linkActivated, let url = action.request.url {
                if url.scheme == "about", url.path == "blank", url.fragment != nil { cancelRestoration(); decisionHandler(.allow); return }
                if DocumentPolicy.allowsExternalLink(url) {
                    ExternalLinkText.open(url, from: view, open: parent.openExternalLink, confirm: parent.confirmExternalLink)
                }
                else if DocumentPolicy.isRelativeDocumentLink(url) { parent.openDocumentLink?(url) }
            }
            decisionHandler(.cancel)
        }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(navigation) }
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(navigation) }
        func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
            guard active else { return }
            guard !recovered else { failed(navigation); return }
            loadDocument(in: view, recovering: true)
        }
        private func failed(_ navigation: WKNavigation?) {
            guard active, navigation === self.navigation else { return }
            stopTracking(); cancelImages()
            parent.onFailure("This Markdown could not be rendered. Use Source to inspect it.")
        }
    }
}
#endif
