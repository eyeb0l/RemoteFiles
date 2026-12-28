#if os(iOS)
import SwiftUI
import WebKit
import RemoteFilesCore

/// What the HTML, SVG and rich Markdown previews share: a placeholder until WebKit reports the page finished,
/// an error with Try Again, and a deadline for a page that never finishes.
struct WebPreview<Prepared, Page: View>: View {
    private struct Request: Equatable {
        let text: ExactText
        let retry: Int
    }

    let text: String
    /// What the messages call the document.
    let format: String
    let preparing: String, rendering: String
    var shape = LoadingPlaceholder.Shape.document
    let deadline: Duration
    let prepare: @MainActor () async throws -> Prepared
    @ViewBuilder let page: (Prepared, _ onFinish: @escaping () -> Void, _ onFailure: @escaping (String) -> Void) -> Page
    @State private var prepared: Prepared?
    @State private var retry = 0
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        ZStack {
            if let error {
                ContentUnavailableView {
                    Label("Rendered Preview Unavailable", systemImage: "doc.text")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { prepared = nil; retry &+= 1 }
                }
            } else if let prepared {
                page(prepared, { loaded = true }, { error = $0 })
                    // WebKit paints before it reports the page finished, which showed the page through
                    // the placeholder's skeleton for a second on iPad. Show one or the other.
                    .opacity(loaded ? 1 : 0)
                    .accessibilityHidden(!loaded)
                if !loaded { LoadingPlaceholder(label: rendering, shape: shape) }
            } else { LoadingPlaceholder(label: preparing, shape: shape) }
        }
        .task(id: Request(text: ExactText(text: text), retry: retry)) {
            error = nil; loaded = false
            do {
                let result = try await prepare()
                try Task.checkCancellation()
                prepared = result
                try await Task.sleep(for: deadline)
                if !loaded { error = "This \(format) could not finish rendering. Use Source to inspect it." }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

struct HTMLContentView: View {
    let text: String
    let readingPosition: DocumentReadingPosition
    var openDocumentLink: ((URL) -> Void)? = nil
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .body) private var fontSize = 17.0
    @State private var needsScripts = false
    @State private var linkToConfirm: URL?
    var body: some View {
        // The deadline is a hang guard, not a performance target. Every rendered view starts a new WebKit
        // content process, and on loaded hosted runners those launches took 13 seconds or
        // more, so a 15-second guard failed documents that rendered moments later
        // (docs/CI.md). Source stays one tap away while the placeholder shows.
        WebPreview(text: text, format: "HTML", preparing: "Rendering HTML…", rendering: "Rendering HTML…", deadline: .seconds(30)) {
            needsScripts = false
            // The shared blocker denies every automatic resource request.
            return try await SVGResourceBlocker.rules()
        } page: { rules, onFinish, onFailure in
            ZStack {
                StaticHTMLWebView(text: text, rules: rules, readingPosition: readingPosition, fontScale: fontSize / 17,
                    onFinish: { needsScripts = $0; onFinish() },
                    onFailure: onFailure, openExternalLink: { openURL($0) }, confirmExternalLink: { linkToConfirm = $0 },
                    openDocumentLink: openDocumentLink)
                    .scrollsToBottomEdge()
                    .opacity(needsScripts ? 0 : 1)
                    .accessibilityHidden(needsScripts)
                if needsScripts {
                    ContentUnavailableView("This page needs JavaScript", systemImage: "globe",
                        description: Text("This file has no content to show without running its scripts. Open the running website to view the app, or choose Source to inspect the HTML."))
                }
            }
        }
        .confirmingExternalLink($linkToConfirm)
    }
}

/// An offline HTML document. Its own markup cannot run scripts or automatically
/// load resources; user-tapped HTTP links open outside this ephemeral renderer.
struct StaticHTMLWebView: UIViewRepresentable {
    let text: String
    let rules: WKContentRuleList
    let readingPosition: DocumentReadingPosition
    var fontScale: Double = 1
    let onFinish: (Bool) -> Void
    let onFailure: (String) -> Void
    let openExternalLink: (URL) -> Void
    /// Given a link whose text calls for a look at where it leads first. Without this, every link opens.
    var confirmExternalLink: ((URL) -> Void)? = nil

    var openDocumentLink: ((URL) -> Void)? = nil

    static func configuration(rules: WKContentRuleList) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        // The recommended mode is desktop on an iPad, where WebKit keeps text at its unzoomed
        // size under root `zoom`, so text size changed only the margins. Mobile matches the iPhone.
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.userContentController.add(rules)
        // about:blank has no base against which WebKit can resolve a sibling file.
        // Only the app's isolated world can ask the reader to resolve a raw reference.
        config.userContentController.addUserScript(WKUserScript(source: """
            document.addEventListener('click', event => {
              const reference = event.target.closest?.('a[href]')?.getAttribute('href')?.trim();
              if (!reference || reference.startsWith('#') || reference.startsWith('//') ||
                  /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(reference)) return;
              event.preventDefault();
              window.webkit.messageHandlers.htmlLink.postMessage({kind:'link', reference});
            });
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        return config
    }
    /// WebKit's CSS scroll anchoring requests its own native scroll after reflow,
    /// which can override or interrupt the app's text/block anchor restoration.
    ///
    /// Text size zooms the root element, not `WKWebView.pageZoom`. On iOS, pageZoom
    /// also scales the `device-width` layout viewport, so the page keeps its unzoomed
    /// width and runs off the right edge. Root `zoom` scales authored CSS too, but
    /// lays the page out within the view's width, so text wraps.
    static func html(_ source: String, textScale: Double = 1) -> String {
        """
        <!doctype html><html><head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>:root{color-scheme:light dark;overflow-anchor:none!important;zoom:\(cssNumber(textScale))}body{font:17px -apple-system,sans-serif;margin:20px;overflow-wrap:break-word}img,video,svg{max-width:100%;height:auto}</style>
        </head><body>\(source)</body></html>
        """
    }
    private static func cssNumber(_ scale: Double) -> String {
        String(format: "%.4f", scale.isFinite && scale > 0 ? scale : 1)
    }
    /// Applies a changed text size to the loaded wrapper without reloading the document.
    static func applyTextScale(_ scale: Double, in view: WKWebView) {
        view.evaluateJavaScript("document.documentElement.style.zoom = '\(cssNumber(scale))'",
                                in: nil, in: .defaultClient) { _ in }
    }
    func makeCoordinator() -> Coordinator {
        Coordinator(readingPosition: readingPosition, onFinish: onFinish, onFailure: onFailure, openExternalLink: openExternalLink)
    }
    func makeUIView(context: Context) -> WKWebView {
        let view = AnchoredHTMLWebView(frame: .zero, configuration: Self.configuration(rules: rules))
        view.configuration.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "htmlLink")
        context.coordinator.attach(view)
        context.coordinator.openDocumentLink = openDocumentLink
        context.coordinator.confirmExternalLink = confirmExternalLink
        // A long press would otherwise offer a preview of a link, which may load its destination.
        view.allowsLinkPreview = false
        view.navigationDelegate = context.coordinator
        view.scrollView.delegate = context.coordinator
        // Reading positions use native offsets, so UIKit must not shift the origin.
        // AnchoredHTMLWebView applies only the bottom edge, as an explicit inset.
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.accessibilityIdentifier = "Rendered HTML document"
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.openDocumentLink = openDocumentLink
        context.coordinator.confirmExternalLink = confirmExternalLink
        (view as? AnchoredHTMLWebView)?.bottomEdgeInset = context.environment.bottomEdgeInset
        let coordinator = context.coordinator
        coordinator.resumeTrackingIfNeeded()
        if coordinator.text.map({ sameBytes($0, text) }) != true {
            coordinator.beginLoading(text)
            coordinator.textScale = fontScale; coordinator.loadedTextScale = fontScale
            coordinator.navigation = view.loadHTMLString(Self.html(text, textScale: fontScale), baseURL: nil)
        } else if abs(coordinator.textScale - fontScale) > 0.001 {
            coordinator.restorePosition()
            coordinator.textScale = fontScale
            Self.applyTextScale(fontScale, in: view)
        }
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "htmlLink", contentWorld: .defaultClient)
        coordinator.detach()
        view.stopLoading(); view.navigationDelegate = nil; view.scrollView.delegate = nil
    }
    @MainActor final class Coordinator: WebReadingCoordinator, WKNavigationDelegate, WKScriptMessageHandler {
        var openDocumentLink: ((URL) -> Void)?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard active, message.frameInfo.isMainFrame, message.name == "htmlLink",
                  let body = message.body as? [String: String], body["kind"] == "link",
                  let reference = body["reference"], let url = URL(string: reference),
                  DocumentPolicy.isRelativeDocumentLink(url) else { return }
            openDocumentLink?(url)
        }
        /// The current text size, and the one the loading document's wrapper was built with.
        var textScale: Double = 1
        var loadedTextScale: Double = 1
        let onFinish: (Bool) -> Void
        let onFailure: (String) -> Void
        let openExternalLink: (URL) -> Void
        var confirmExternalLink: ((URL) -> Void)?
        init(readingPosition: DocumentReadingPosition, onFinish: @escaping (Bool) -> Void,
             onFailure: @escaping (String) -> Void, openExternalLink: @escaping (URL) -> Void,
             captureAnchor: @escaping (WKWebView) async throws -> SavedReadingPosition.Anchor? = { try await HTMLReadingAnchor.capture(in: $0) }) {
            self.onFinish = onFinish
            self.onFailure = onFailure; self.openExternalLink = openExternalLink
            super.init(readingPosition: readingPosition, captureAnchor: captureAnchor)
        }
        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if initialNavigation, action.navigationType == .other, action.targetFrame?.isMainFrame == true,
               action.request.url?.absoluteString == "about:blank" {
                decisionHandler(.allow); return
            }
            if action.navigationType == .linkActivated, let url = action.request.url {
                if url.scheme == "about", url.path == "blank", url.fragment != nil {
                    cancelRestoration()
                    decisionHandler(.allow); return
                }
                if DocumentPolicy.allowsExternalLink(url) {
                    ExternalLinkText.open(url, from: view, open: openExternalLink, confirm: confirmExternalLink)
                }
            }
            decisionHandler(.cancel)
        }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation else { return }
            initialNavigation = false
            // A text-size change during loading may have reached the previous document.
            if abs(textScale - loadedTextScale) > 0.001 { StaticHTMLWebView.applyTextScale(textScale, in: view) }
            // App-owned inspection still works with content JavaScript disabled.
            // This avoids displaying an empty React/Vue entry point as a successful preview.
            let hasScripts = text?.range(of: #"<script(?:\s|>)"#, options: [.regularExpression, .caseInsensitive]) != nil
            let token = generation
            view.evaluateJavaScript("""
            document.body.innerText.trim().length === 0 &&
            !Array.from(document.querySelectorAll('img,svg,video')).some(e => e.getBoundingClientRect().height > 0)
            """, in: nil, in: .defaultClient) { [weak self, weak view] result in
                guard let self, self.active, let view, self.generation == token else { return }
                switch result {
                case .success(let value):
                    let needsScripts = hasScripts && (value as? Bool ?? false)
                    if needsScripts { self.onFinish(true); return }
                    self.afterNativeGeometry(of: view) { [weak self] in
                        guard let self else { return }
                        self.finishedLoading = true
                        self.markLoadSucceeded()
                        self.resumeTrackingIfNeeded()
                        self.restorePosition()
                        self.onFinish(false)
                    }
                case .failure(let error):
                    self.onFailure("The HTML preview could not finish loading: " + error.localizedDescription)
                }
            }
        }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if navigation === self.navigation { failed() }
        }
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if navigation === self.navigation { failed() }
        }
        func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
            guard active, let text else { return }
            guard !recovered else { failed(); return }
            beginLoading(text, recovering: true)
            loadedTextScale = textScale
            navigation = view.loadHTMLString(StaticHTMLWebView.html(text, textScale: textScale), baseURL: nil)
        }
        private func failed() {
            stopTracking()
            if active { onFailure("This HTML could not be rendered. Use Source to inspect it.") }
        }
    }
}

/// Native offsets and isolated-world DOM anchors share a session across layout
/// changes. A replacement document owns a new session, even in a reused web view.
@MainActor class WebReadingCoordinator: NSObject, UIScrollViewDelegate {
    var text: String?
    private(set) var recovered = false
    private var recoveryCount = 0
    private static let maximumRecoveries = 3
    var navigation: WKNavigation?
    var initialNavigation = true
    var finishedLoading = false
    var active = true
    weak var view: AnchoredHTMLWebView?
    private var revision: String?
    private var sessionID = UUID()
    private(set) var generation = UUID()
    private var captureTask: Task<Void, Never>?
    private var geometryDeadline: Task<Void, Never>?
    private var geometryObservation: NSKeyValueObservation?
    private var restorationTask: Task<Void, Never>?
    private var resizeCapture: Task<SavedReadingPosition.Anchor?, Never>?
    private var rearmTask: Task<Void, Never>?
    var recoveryRearmDelay: Duration = .seconds(2)
    private(set) var restoring = false
    private var applyingRestoration = false
    private var expectedOffset = CGPoint.zero
    private var restorationViewport = CGSize.zero
    private var restorationContent = CGSize.zero
    let readingPosition: DocumentReadingPosition
    private let captureAnchor: (WKWebView) async throws -> SavedReadingPosition.Anchor?
    init(readingPosition: DocumentReadingPosition,
         captureAnchor: @escaping (WKWebView) async throws -> SavedReadingPosition.Anchor? = { try await HTMLReadingAnchor.capture(in: $0) }) {
        self.readingPosition = readingPosition
        self.captureAnchor = captureAnchor
    }
    func attach(_ view: AnchoredHTMLWebView) {
        self.view = view
        readingPosition.htmlSessionID = sessionID
        readingPosition.captureHTMLPosition = { [weak self] in await self?.capturePosition() }
        view.willResize = { [weak self] in self?.prepareForResize() }
        view.layoutChanged = { [weak self] in self?.restorePosition() }
        view.userScrolled = { [weak self] in self?.cancelRestoration() }
    }
    /// A resize can arrive before the last scroll's debounced DOM inspection. Submit
    /// the inspection while WebKit still has the old bounds, then await it at restoration.
    private func prepareForResize() {
        guard active, finishedLoading, !restoring, resizeCapture == nil, let view,
              readingPosition.htmlSessionID == sessionID, readingPosition.htmlAnchor == nil,
              readingPosition.rendered.y > 0, !view.scrollView.isDragging, !view.scrollView.isDecelerating else { return }
        resizeCapture = Task.immediate { [captureAnchor] in try? await captureAnchor(view) }
    }
    private func cancelResizeCapture() {
        resizeCapture?.cancel(); resizeCapture = nil
    }
    func beginLoading(_ text: String, recovering: Bool = false) {
        rearmTask?.cancel(); rearmTask = nil
        recovered = recovering
        recoveryCount = recovering ? recoveryCount + 1 : 0
        renewSession()
        revision = SavedReadingPosition.revision(for: text)
        self.text = text; initialNavigation = true; finishedLoading = false; restoring = false
        // A reused viewport can still report the previous document's full geometry.
        // Start it at WebKit's commit offset before tracking resumes, so the commit's
        // own reset cannot look like a new non-touch scroll and cancel restoration.
        if recovering { view?.scrollView.setContentOffset(.zero, animated: false) }
        cancelGeometryWait()
    }
    /// A recovered WebContent process that stays up cleanly can recover again from a later
    /// background memory kill (up to `maximumRecoveries`), while a crash during load breaks the loop.
    func markLoadSucceeded() {
        guard recovered, recoveryCount < Self.maximumRecoveries else { return }
        rearmTask?.cancel()
        let finishedNavigation = navigation, delay = recoveryRearmDelay
        rearmTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.active, self.finishedLoading, self.navigation === finishedNavigation else { return }
            self.recovered = false
            self.rearmTask = nil
        }
    }
    /// Preparation may discard replacement bytes and return to this loaded document.
    /// Reclaim only an unowned session for our revision, keeping the live viewport.
    func resumeTrackingIfNeeded() {
        let preparedRevision = readingPosition.revision
        guard active, finishedLoading, readingPosition.htmlSessionID == nil,
              let revision, revision == preparedRevision else { return }
        renewSession()
    }
    private func renewSession() {
        generation = UUID()
        cancelResizeCapture()
        captureTask?.cancel(); restorationTask?.cancel(); restoring = false
        sessionID = UUID()
        readingPosition.htmlSessionID = sessionID
        readingPosition.captureHTMLPosition = { [weak self] in await self?.capturePosition() }
    }
    @discardableResult
    func detach() -> Task<Void, Never> {
        active = false
        rearmTask?.cancel(); rearmTask = nil
        restorationTask?.cancel(); captureTask?.cancel(); cancelGeometryWait()
        cancelResizeCapture()
        view?.layoutChanged = nil; view?.userScrolled = nil; view?.willResize = nil
        // Keep only this final capture alive through representable teardown. Session
        // and generation checks prevent it writing into a replacement reader.
        return Task { [self, view] in
            await capturePosition()
            withExtendedLifetime(view) {} // Final DOM capture has a one-second deadline.
            if readingPosition.htmlSessionID == sessionID {
                readingPosition.captureHTMLPosition = nil
                readingPosition.htmlSessionID = nil
                await readingPosition.flush()
            }
        }
    }
    func capturePosition(attempt: Int = 0) async {
        guard !Task.isCancelled, finishedLoading, !restoring, let view,
              readingPosition.htmlSessionID == sessionID else { return }
        let token = generation
        let offset = view.scrollView.contentOffset
        recordCoordinateFallback(offset)
        let anchor: SavedReadingPosition.Anchor?
        do { anchor = try await captureAnchor(view) }
        catch {
            // A newly launched web process may miss the short inspection deadline.
            // Retry only while this renderer still owns the same live session.
            if active, attempt < 2, token == generation, !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                await capturePosition(attempt: attempt + 1)
            }
            return // The current coordinate fallback was saved before inspection.
        }
        guard !Task.isCancelled, token == generation, !restoring, readingPosition.htmlSessionID == sessionID,
              abs(view.scrollView.contentOffset.y - offset.y) < 1,
              abs(view.scrollView.contentOffset.x - offset.x) < 1 else { return }
        readingPosition.htmlAnchor = anchor
        readingPosition.rendered = CGPoint(x: max(0, offset.x), y: max(0, offset.y))
    }
    private func recordCoordinateFallback(_ offset: CGPoint) {
        guard finishedLoading, !restoring, readingPosition.htmlSessionID == sessionID,
              offset.x.isFinite, offset.y.isFinite else { return }
        let point = CGPoint(x: max(0, offset.x), y: max(0, offset.y))
        if point != readingPosition.rendered {
            // A previous DOM anchor or pre-resize capture must not override a newer native position if
            // inspection fails or this renderer disappears before it completes.
            cancelResizeCapture()
            readingPosition.htmlAnchor = nil
            readingPosition.rendered = point
        }
    }
    func restorePosition() {
        guard active, finishedLoading, let view, !view.scrollView.isDragging,
              !view.scrollView.isDecelerating, readingPosition.htmlSessionID == sessionID else { return }
        captureTask?.cancel(); restorationTask?.cancel()
        restoring = true
        expectedOffset = view.scrollView.contentOffset
        restorationViewport = view.bounds.size
        restorationContent = view.scrollView.contentSize
        generation = UUID()
        let token = generation
        let savedAnchor = readingPosition.htmlAnchor
        let pendingAnchor = resizeCapture
        resizeCapture = nil
        let fallback = readingPosition.rendered
        restorationTask = Task { [weak self, weak view] in
            defer {
                if let self, self.generation == token { self.restoring = false }
            }
            let inspected = await pendingAnchor?.value
            let anchor = savedAnchor ?? inspected
            // A hidden/replaced viewport must not consume its saved anchor before
            // it has a real layout. The wait is bounded and cancelled on detach.
            for _ in 0..<25 {
                guard let view else { return }
                if view.window != nil, view.bounds.width > 0, view.bounds.height > 0 { break }
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            }
            guard let view, view.window != nil, view.bounds.width > 0, view.bounds.height > 0 else { return }
            // WebKit lays out asynchronously after UIKit bounds/text-size changes.
            // Keep the original target throughout these bounded corrections.
            var corrections = 0
            for attempt in 0..<60 {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                guard let self, self.active, self.generation == token,
                      self.readingPosition.htmlSessionID == self.sessionID,
                      !view.scrollView.isDragging, !view.scrollView.isDecelerating else { return }
                let maxY = view.scrollView.maximumReadingOffset.y
                // didFinish/DOM readiness can precede delivery of WebKit's native
                // scroll geometry. Do not consume the target by clamping it to zero
                // during that interval. Truly shorter documents clamp at the deadline.
                if attempt < 59, fallback.y > 0,
                   (maxY == 0 || (anchor == nil && maxY + 1 < fallback.y)) { continue }
                let target: CGPoint?
                if let anchor { target = try? await HTMLReadingAnchor.target(for: anchor, in: view) }
                else { target = nil }
                guard !Task.isCancelled, self.active, self.generation == token,
                      self.readingPosition.htmlSessionID == self.sessionID,
                      !view.scrollView.isDragging, !view.scrollView.isDecelerating else { return }
                let scroll = view.scrollView
                // DOM work only resolves geometry. Apply scrolling natively after
                // cancellation checks so an old WebKit reply cannot undo user input.
                let limit = scroll.maximumReadingOffset
                self.expectedOffset = CGPoint(x: min(max(0, fallback.x), limit.x),
                                              y: min(max(0, target?.y ?? fallback.y), limit.y))
                self.restorationViewport = view.bounds.size
                self.restorationContent = scroll.contentSize
                self.applyingRestoration = true
                scroll.setContentOffset(self.expectedOffset, animated: false)
                self.applyingRestoration = false
                corrections += 1
                if corrections >= 3 { break }
            }
            guard let self, !Task.isCancelled, self.generation == token else { return }
            self.restoring = false
            await self.capturePosition()
        }
    }
    /// didFinish and DOM readiness can precede WebKit's first layer-tree commit,
    /// which then resets the native offset to the top. Restoration, capture and
    /// scroll tracking start only once that commit has supplied native geometry.
    /// A reused viewport keeps its geometry; its changed revision starts at the top.
    func afterNativeGeometry(of view: WKWebView, documentHeight: CGFloat = 0,
                             deadline: Duration = .seconds(5), _ ready: @escaping () -> Void) {
        cancelGeometryWait()
        let token = generation
        func committed(_ scroll: UIScrollView) -> Bool {
            scroll.contentSize.width > 0 && scroll.contentSize.height > 0 &&
                scroll.contentSize.height + 1 >= documentHeight * scroll.zoomScale
        }
        guard !committed(view.scrollView) else { ready(); return }
        let finish = { [weak self] in
            guard let self, self.active, self.generation == token, self.geometryObservation != nil else { return }
            self.cancelGeometryWait()
            ready()
        }
        geometryObservation = view.scrollView.observe(\.contentSize) { scroll, _ in
            guard MainActor.assumeIsolated({ committed(scroll) }) else { return }
            // Leave this callback and WebKit's commit, including its offset reset, first.
            Task { @MainActor in finish() }
        }
        geometryDeadline = Task {
            do { try await Task.sleep(for: deadline) } catch { return }
            finish()
        }
    }
    private func cancelGeometryWait() {
        geometryObservation = nil; geometryDeadline?.cancel(); geometryDeadline = nil
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard active, finishedLoading else { return }
        if restoring {
            let layoutChanged = restorationViewport != scrollView.bounds.size || restorationContent != scrollView.contentSize
            restorationViewport = scrollView.bounds.size
            restorationContent = scrollView.contentSize
            if applyingRestoration { return }
            if layoutChanged {
                let limit = scrollView.maximumReadingOffset
                let clamped = CGPoint(x: min(max(0, expectedOffset.x), limit.x),
                                      y: min(max(0, expectedOffset.y), limit.y))
                if abs(scrollView.contentOffset.y - clamped.y) < 1 &&
                    abs(scrollView.contentOffset.x - clamped.x) < 1 {
                    expectedOffset = clamped
                    return
                }
            }
            if abs(scrollView.contentOffset.y - expectedOffset.y) < 1 &&
                abs(scrollView.contentOffset.x - expectedOffset.x) < 1 { return }
            // Keyboard and accessibility scrolling can arrive without touch flags.
            // Only our own offset writes and reflow corrections are suppressed.
            cancelRestoration()
        }
        recordCoordinateFallback(scrollView.contentOffset)
        captureTask?.cancel()
        captureTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            await self?.capturePosition()
        }
    }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { cancelRestoration() }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { captureSettledPosition() }
    }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { captureSettledPosition() }
    func captureSettledPosition() {
        captureTask?.cancel()
        captureTask = Task { [weak self] in await self?.capturePosition() }
    }
    func cancelRestoration() {
        guard finishedLoading else { return }
        generation = UUID()
        cancelResizeCapture()
        restorationTask?.cancel(); restoring = false
    }
    func stopTracking() {
        cancelResizeCapture()
        generation = UUID(); finishedLoading = false; restoring = false
        restorationTask?.cancel(); captureTask?.cancel(); cancelGeometryWait()
    }
}

/// A viewport callback avoids retaining document layout in route-level state.
final class AnchoredHTMLWebView: BottomEdgeWebView {
    var willResize: (() -> Void)?
    override var frame: CGRect { willSet { if newValue.size != frame.size { willResize?() } } }
    override var bounds: CGRect { willSet { if newValue.size != bounds.size { willResize?() } } }
    var layoutChanged: (() -> Void)?
    var userScrolled: (() -> Void)?
    private var previousSize = CGSize.zero
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { layoutChanged?() }
    }
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        userScrolled?()
        return super.accessibilityScroll(direction)
    }
    override func layoutSubviews() {
        let changed = previousSize != .zero && previousSize != bounds.size
        previousSize = bounds.size
        super.layoutSubviews()
        if changed { layoutChanged?() }
    }
}

extension UIScrollView {
    /// The furthest offset a restored reading position may use, including the bottom inset.
    var maximumReadingOffset: CGPoint {
        CGPoint(x: max(0, contentSize.width - bounds.width),
                y: max(0, contentSize.height - bounds.height + adjustedContentInset.bottom))
    }
}
#endif
