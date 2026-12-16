#if os(iOS)
import SwiftUI
import WebKit
import OSLog
import RemoteFilesCore

private let svgRenderingLog = Logger(subsystem: "dev.iris.RemoteFiles", category: "SVGPreview")

struct SVGContentView: View {
    let text: String
    let filename: String
    @AppStorage("svgDarkCanvas") private var darkCanvas = false
    @State private var prepared: String?
    @State private var revision = 0
    @State private var rules: WKContentRuleList?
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
            } else if let prepared, let rules {
                StaticSVGWebView(svg: prepared, revision: revision, rules: rules, filename: filename,
                                 onFinish: { loaded = true }, onFailure: { error = $0 })
                    // Keep the navigation title and status bar on the system background.
                    .background(darkCanvas ? Color(white: 0.1) : Color.white, ignoresSafeAreaEdges: [])
                    .overlay(alignment: .bottomTrailing) {
                        Button { darkCanvas.toggle() } label: {
                            Image(systemName: darkCanvas ? "sun.max" : "moon")
                                .frame(width: 44, height: 44)
                                .glassEffect(.regular, in: .circle)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .environment(\.colorScheme, darkCanvas ? .dark : .light)
                        .accessibilityLabel(darkCanvas ? "Switch to light canvas" : "Switch to dark canvas")
                        .accessibilityIdentifier("svg-canvas-toggle")
                        .padding(12)
                    }
                    .opacity(loaded ? 1 : 0)
                    .accessibilityHidden(!loaded)
                if !loaded { LoadingPlaceholder(label: "Preparing image…", shape: .plain) }
            } else { LoadingPlaceholder(label: "Preparing image…", shape: .plain) }
        }
        .task(id: PreviewRequest(text: ExactText(text: text), retry: retry)) {
            error = nil; loaded = false
            do {
                let svg = try await SVGPreparation.shared.prepare(text)
                let blockers = try await SVGResourceBlocker.rules()
                try Task.checkCancellation()
                rules = blockers; prepared = svg; revision &+= 1
                try await Task.sleep(for: .seconds(15))
                if !loaded {
                    svgRenderingLog.error("SVG rendering exceeded its fifteen-second deadline")
                    error = "This SVG could not finish rendering. Use Source to inspect it."
                }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private actor SVGPreparation {
    static let shared = SVGPreparation()
    func prepare(_ source: String) throws -> String { try SVGPreviewPolicy.prepare(source) }
}

@MainActor enum SVGResourceBlocker {
    static var cached: WKContentRuleList?
    static func rules() async throws -> WKContentRuleList {
        if let cached { return cached }
        let result: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "RemoteFiles.StaticSVG.NoResources.v1",
                encodedContentRuleList: #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#) { rules, error in
                if let rules { continuation.resume(returning: rules) }
                else { continuation.resume(throwing: error ?? SVGPreviewPolicy.Failure.unsupported) }
            }
        }
        cached = result
        return result
    }
}

/// No original markup enters WebKit. Static allowlisted SVG, JavaScript disabled,
/// CSP, all-resource blocking and denied navigation are independent boundaries.
struct StaticSVGWebView: UIViewRepresentable {
    let svg: String
    var revision = 0
    let rules: WKContentRuleList
    let filename: String
    let onFinish: () -> Void
    let onFailure: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish, onFailure: onFailure) }
    static func configuration(rules: WKContentRuleList) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.userContentController.add(rules)
        return config
    }
    func makeUIView(context: Context) -> WKWebView {
        let config = Self.configuration(rules: rules)
        let view = WKWebView(frame: .zero, configuration: config)
        view.allowsLinkPreview = false
        view.navigationDelegate = context.coordinator
        view.isOpaque = false; view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.isAccessibilityElement = true
        view.accessibilityLabel = "Rendered SVG image, " + filename
        view.accessibilityIdentifier = "Rendered SVG image"
        view.accessibilityTraits = .image
        context.coordinator.trace("created", view)
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.revision != revision || coordinator.svg.map({ sameBytes($0, svg) }) != true else { return }
        coordinator.revision = revision
        coordinator.load(svg, in: view)
    }
    static func html(_ svg: String) -> String {
        """
        <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src 'none'; font-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; sandbox">
        <style>html,body{margin:0;width:100%;height:100%;background:transparent}body{display:flex;align-items:center;justify-content:center}body>svg{width:calc(100% - 40px);height:calc(100% - 40px);max-width:1600px;max-height:1600px}</style></head><body>\(svg)</body></html>
        """
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.cancelRearm()
        coordinator.trace("dismantled", view)
        view.stopLoading(); view.navigationDelegate = nil
    }
    final class Coordinator: NSObject, WKNavigationDelegate {
        var svg: String?
        var revision = 0
        private var navigation: WKNavigation?
        private var recovered = false
        private var recoveryCount = 0
        private static let maximumRecoveries = 3
        private var rearmTask: Task<Void, Never>?
        func cancelRearm() { rearmTask?.cancel(); rearmTask = nil }
        func load(_ svg: String, in view: WKWebView, recovering: Bool = false) {
            cancelRearm()
            self.svg = svg; recovered = recovering
            recoveryCount = recovering ? recoveryCount + 1 : 0
            trace("load requested", view)
            navigation = view.loadHTMLString(StaticSVGWebView.html(svg), baseURL: nil)
        }
        private let diagnosticID = UUID().uuidString
        func trace(_ event: String, _ view: WKWebView) {
            svgRenderingLog.notice("SVG \(self.diagnosticID, privacy: .public) \(event, privacy: .public): attached=\(view.window != nil, privacy: .public) width=\(Double(view.bounds.width), privacy: .public) height=\(Double(view.bounds.height), privacy: .public) loading=\(view.isLoading, privacy: .public) progress=\(view.estimatedProgress, privacy: .public)")
        }
        let onFinish: () -> Void
        let onFailure: (String) -> Void
        init(onFinish: @escaping () -> Void, onFailure: @escaping (String) -> Void) {
            self.onFinish = onFinish; self.onFailure = onFailure
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let initial = action.navigationType == .other && action.targetFrame?.isMainFrame == true && action.request.url?.absoluteString == "about:blank"
            trace(initial ? "navigation allowed" : "navigation denied", webView)
            decisionHandler(initial ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { trace("started", webView) }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { trace("committed", webView) }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation else { return }
            if recovered, recoveryCount < Self.maximumRecoveries {
                cancelRearm()
                let finishedNavigation = navigation
                rearmTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard let self, self.navigation === finishedNavigation else { return }
                    self.recovered = false; self.rearmTask = nil
                }
            }
            trace("finished", webView); onFinish()
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard navigation === self.navigation else { return }
            trace("failed", webView); onFailure("This SVG could not be rendered. Use Source to inspect it.")
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            self.webView(webView, didFail: navigation, withError: error)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            trace("process terminated", webView)
            guard let svg, !recovered else { onFailure("The image preview stopped. Use Source to inspect it."); return }
            load(svg, in: webView, recovering: true)
        }
    }
}
#endif
