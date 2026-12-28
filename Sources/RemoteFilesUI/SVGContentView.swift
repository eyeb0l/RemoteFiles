#if os(iOS)
import SwiftUI
import WebKit
import RemoteFilesCore

struct SVGContentView: View {
    let text: String
    let filename: String
    @AppStorage("svgDarkCanvas") private var darkCanvas = false
    var body: some View {
        WebPreview(text: text, format: "SVG", preparing: "Preparing image…", rendering: "Preparing image…", shape: .plain, deadline: .seconds(15)) {
            (svg: try await SVGPreparation.shared.prepare(text), rules: try await SVGResourceBlocker.rules(), revision: UUID())
        } page: { prepared, onFinish, onFailure in
            StaticSVGWebView(svg: prepared.svg, revision: prepared.revision, rules: prepared.rules, filename: filename,
                             onFinish: onFinish, onFailure: onFailure)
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
        guard let result = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "RemoteFiles.StaticSVG.NoResources.v1",
            encodedContentRuleList: #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
        ) else { throw SVGPreviewPolicy.Failure.unsupported }
        cached = result
        return result
    }
}

/// No original markup enters WebKit. Static allowlisted SVG, JavaScript disabled,
/// CSP, all-resource blocking and denied navigation are independent boundaries.
struct StaticSVGWebView: UIViewRepresentable {
    let svg: String
    /// New each time the text is prepared, so that a document prepared again loads again.
    let revision: UUID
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
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.revision != revision else { return }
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
        view.stopLoading(); view.navigationDelegate = nil
    }
    final class Coordinator: NSObject, WKNavigationDelegate {
        private var svg: String?
        var revision: UUID?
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
            navigation = view.loadHTMLString(StaticSVGWebView.html(svg), baseURL: nil)
        }
        let onFinish: () -> Void
        let onFailure: (String) -> Void
        init(onFinish: @escaping () -> Void, onFailure: @escaping (String) -> Void) {
            self.onFinish = onFinish; self.onFailure = onFailure
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let initial = action.navigationType == .other && action.targetFrame?.isMainFrame == true && action.request.url?.absoluteString == "about:blank"
            decisionHandler(initial ? .allow : .cancel)
        }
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
            onFinish()
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard navigation === self.navigation else { return }
            onFailure("This SVG could not be rendered. Use Source to inspect it.")
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            self.webView(webView, didFail: navigation, withError: error)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard let svg, !recovered else { onFailure("The image preview stopped. Use Source to inspect it."); return }
            load(svg, in: webView, recovering: true)
        }
    }
}
#endif
