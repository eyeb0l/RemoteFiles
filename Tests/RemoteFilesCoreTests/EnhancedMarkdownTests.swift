import XCTest
@testable import RemoteFilesCore

final class EnhancedMarkdownPolicyTests: XCTestCase {
    func testRichSyntaxSelectsOfflineRendererAndOrdinaryMarkdownStaysNative() {
        for source in ["```mermaid\ngraph TD\n A-->B\n```", "~~~mermaid\nsequenceDiagram\n A->>B: Hello\n~~~",
                       "Inline $x^2$ equation", "$$\n\\int_0^1 x dx\n$$", #"\(a+b\)"#, #"\[a+b\]"#,
                       "<details><summary>More</summary>HTML content</details>", "Hello <strong>world</strong>"] {
            XCTAssertTrue(EnhancedMarkdownPolicy.requiresEnhancedRendering(source), source)
        }
        for source in ["# Heading\n\n**ordinary** [link](Guide.md)", "![alt](image.png)", "Cost: $5", "2 < 3", "`plain code`"] {
            XCTAssertFalse(EnhancedMarkdownPolicy.requiresEnhancedRendering(source), source)
        }
        // A document the native reader refuses is not parsed for the rich renderer either.
        let wide = "$x$\n\n|" + String(repeating: "a|", count: 1_000)
        XCTAssertFalse(EnhancedMarkdownPolicy.requiresEnhancedRendering(wide))
        XCTAssertTrue(EnhancedMarkdownPolicy.requiresEnhancedRendering("$x$\n\n|a|b|"))
    }
    func testCodeExamplesAndGenericTypesStayInNativeMarkdown() {
        let examples = [
            "Use `$HOME` and `$PATH` in your shell.",
            "Inline `$x^2$`, `\\(a+b\\)` and `<details>text</details>` examples.",
            "Use ``a ` nested $x$ <strong>example</strong>`` as literal code.",
            "`multiline\n$x$ <strong>example</strong>\ncode`",
            "Array<String> and Result<T,E> are Swift types.",
            "```html\n<strong>example</strong>\n$x^2$\n```",
            "~~~markdown\n$$\nx+y\n$$\n~~~",
            "````markdown\n```mermaid\ngraph TD\n A-->B\n```\n````",
            "    $x^2$\n    <details>example</details>\n",
            "\t$x^2$\n\t<details>example</details>\n",
            "> ```html\n> <strong>example</strong> $x$\n> ```",
            #"Escaped \$x\$ and \\(x\\) stay literal."#,
            "<script>$x$</script>",
            "<!-- <details>$x$</details> -->"
        ]
        for source in examples { XCTAssertFalse(EnhancedMarkdownPolicy.requiresEnhancedRendering(source), source) }
        for source in ["`$HOME` followed by $x^2$", "```html\n<p>example</p>\n```\n\n$x$",
                       "> ```mermaid\n> graph TD\n> A-->B\n> ```", "Hello <STRONG>world</STRONG>",
                       "Inline $**x**$ equation", #"An unmatched \[ followed by $x$ still contains math."#] {
            XCTAssertTrue(EnhancedMarkdownPolicy.requiresEnhancedRendering(source), source)
        }
    }

    /// The quick pass over the bytes only answers no where the search it guards would have led to no.
    func testTheQuickPreCheckAgreesWithTheSearchItGuards() throws {
        func searched(_ source: String) -> Bool {
            source.contains("$") || source.contains("<") || source.contains("\\") || source.localizedCaseInsensitiveContains("mermaid")
        }
        let sources = ["", "# Plain\n\nNothing rich here at all.", "```MERMAID\ngraph TD\n A-->B\n```", "~~~MerMaid\nx\n~~~",
                       "```&#109;ermaid\ngraph TD\n A-->B\n```", "Fish &amp; chips", "Cost: $5", "2 < 3", #"a \ b"#,
                       "Mermaid diagrams are described in prose.", "é ü 東京 🌍 without any of them", "ends in merMAI", "MERMAID", "mermai",
                       // A capital at the very end, with fewer bytes after it than the word has.
                       "M", "Sent at 10 PM", "ends in MERMAI", "ends in Mer",
                       String(repeating: "> quoted text\n", count: 1_000)]
        for source in sources {
            XCTAssertEqual(EnhancedMarkdownPolicy.mayRequireEnhancedRendering(source), searched(source), source)
            // Where the bytes alone answer no, the full check would have said no too.
            let quickNo = !source.utf8.contains { [0x24, 0x3C, 0x5C, 0x26].contains($0) } && source.range(of: "mermaid", options: [.caseInsensitive, .literal]) == nil
            if quickNo {
                let parsed = try AttributedString(markdown: source, options: .init(appliesSourcePositionAttributes: true))
                XCTAssertFalse(EnhancedMarkdownPolicy.requiresEnhancedRendering(parsed: parsed, source: source), source)
            }
        }
        XCTAssertTrue(EnhancedMarkdownPolicy.requiresEnhancedRendering("```MERMAID\ngraph TD\n A-->B\n```"))
    }

    func testDiagramScriptRequiresAMermaidFenceOutsideLiteralExamples() throws {
        for source in ["$x$ mentions mermaid", "<p>Mermaid</p>", "inline ```mermaid", "    ```mermaid\n    literal",
                       "```mermaids\nx\n```", "```mermaid options\nx\n```", "````md\n```mermaid\nx\n```\n````"] {
            XCTAssertFalse(EnhancedMarkdownPolicy.mayContainDiagram(source), source)
            XCTAssertFalse(try DocumentTextIndex(text: source, markdown: true).requiresDiagramScript, source)
        }
        for source in ["  ~~~~ MeRmAiD  \r\ngraph TD\r\n  ~~~~", "> ```mermaid\n> graph TD\n> ```",
                       "1. ```MERMAID\n   graph TD\n   ```", "- item\n\n  ~~~mermaid\n  graph TD\n  ~~~",
                       "```mermaid\u{00A0}\ngraph TD\nA-->B\n```",
                       "```mermaid\ngraph TD\nA-->B"] {
            XCTAssertTrue(EnhancedMarkdownPolicy.mayContainDiagram(source), source)
            XCTAssertTrue(try DocumentTextIndex(text: source, markdown: true).requiresDiagramScript, source)
        }
    }

    func testAllOfflineLibrariesAreBundled() throws {
        let scripts = try EnhancedMarkdownPolicy.rendererScripts()
        XCTAssertEqual(scripts.count, 5)
        XCTAssertTrue(scripts.allSatisfy { !$0.isEmpty })
        XCTAssertTrue(scripts.last?.contains("window.RemoteFilesMarkdown") == true)
    }
}

#if os(iOS)
import SwiftUI
import WebKit
@testable import RemoteFilesUI

@MainActor final class EnhancedMarkdownDisplayTests: XCTestCase {
    private var window: UIWindow?
    private weak var previous: UIWindow?
    private var probe: MarkdownLoadProbe?

    override func tearDown() {
        window?.isHidden = true; window?.rootViewController = nil; window = nil
        previous?.makeKey(); probe = nil
        super.tearDown()
    }
    private func renderer() async throws -> WKWebView {
        let rules = try await SVGResourceBlocker.rules()
        let scripts = try EnhancedMarkdownPolicy.rendererScripts()
        let config = EnhancedMarkdownWebView.configuration(rules: rules, scripts: scripts)
        let probe = MarkdownLoadProbe(); self.probe = probe
        config.setURLSchemeHandler(probe, forURLScheme: "fixture")
        config.userContentController.add(probe, name: "attack")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
        view.navigationDelegate = probe
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); self.window = window
        let controller = UIViewController(); controller.view = view; window.rootViewController = controller
        window.makeKeyAndVisible()
        view.loadHTMLString(EnhancedMarkdownWebView.html, baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(20)
        while !probe.finished, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(probe.finished, "The offline renderer must initialize")
        return view
    }
    private func render(_ source: String, in view: WKWebView) async throws -> [String: Any] {
        let value = try await view.callAsyncJavaScript("return await RemoteFilesMarkdown.render(source)",
            arguments: ["source": source], in: nil, contentWorld: .defaultClient)
        return try XCTUnwrap(value as? [String: Any])
    }
    private func inspect(_ script: String, in view: WKWebView) async throws -> Any? {
        try await view.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
    }
    private func assertScript<T: Equatable>(_ script: String, in view: WKWebView, equals expected: T,
                                             file: StaticString = #filePath, line: UInt = #line) async throws {
        let actual = try await inspect(script, in: view) as? T
        XCTAssertEqual(actual, expected, file: file, line: line)
    }
    func testMermaidMathAndEmbeddedHTMLRenderOffline() async throws {
        let view = try await renderer()
        _ = try await render(#"""
        # Rich document

        Inline $x^2 + y^2 = z^2$ and \(\frac{1}{2}\).

        $$
        \int_0^1 x^2\,dx = \frac{1}{3}
        $$

        ```mermaid
        graph TD
          A[Start] --> B[Finish]
        ```

        <details open><summary>Details</summary><p>Visible <strong>HTML</strong></p></details>

        `literal $code$` and <em>inline emphasis</em>.
        """#, in: view)
        try await assertScript("document.querySelectorAll('math').length", in: view, equals: 3)
        try await assertScript("document.querySelectorAll('.rf-diagram svg').length", in: view, equals: 1)
        try await assertScript("document.querySelectorAll('.rf-error').length", in: view, equals: 0)
        try await assertScript("document.querySelector('details strong').textContent", in: view, equals: "HTML")
        try await assertScript("document.querySelector('em').textContent", in: view, equals: "inline emphasis")
        try await assertScript("document.querySelector('code').textContent", in: view, equals: "literal $code$")
        let size = try await inspect("document.querySelector('.rf-diagram svg').getBoundingClientRect().height", in: view) as? Double
        XCTAssertGreaterThan(size ?? 0, 30, "A Mermaid diagram must have actual laid-out geometry")
        let revealed = try await inspect("RemoteFilesMarkdown.reveal('Rich document',0,'rich-document')", in: view) as? Bool
        XCTAssertEqual(revealed, true)
        XCTAssertFalse(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertEqual(probe?.resources, 0)
    }
    func testRevealSeparatesAdjacentBlocksAndKeepsInlineUnicodeRanges() async throws {
        let view = try await renderer()
        _ = try await render("<div><p>first</p><p>second</p><p>caf<strong>é</strong> 🌍</p></div>", in: view)
        try await assertScript("RemoteFilesMarkdown.reveal('firstsecond',0,null)", in: view, equals: false)
        try await assertScript("RemoteFilesMarkdown.reveal('second',0,null)", in: view, equals: true)
        try await assertScript("window.getSelection().toString()", in: view, equals: "second")
        try await assertScript("RemoteFilesMarkdown.reveal('CAFE 🌍',0,null)", in: view, equals: true)
        try await assertScript("window.getSelection().toString()", in: view, equals: "café 🌍")
        try await assertScript("RemoteFilesMarkdown.clearSelection(); window.getSelection().rangeCount", in: view, equals: 0)
    }

    func testThemeChangeReplacesOnlyTheDiagramAndClosingFindClearsSelection() async throws {
        let rules = try await SVGResourceBlocker.rules()
        let scripts = try EnhancedMarkdownPolicy.rendererScripts()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); self.window = window
        let source = "Find needle here.\n\n![Sample](fixture.png)\n\n```mermaid\ngraph TD\nA --> B\n```"
        let navigation = ReaderNavigationState(), position = DocumentReadingPosition()
        await navigation.prepare(text: source, markdown: true)
        var loads = 0
        func content(_ scheme: ColorScheme) -> some View {
            EnhancedMarkdownWebView(text: source, scripts: scripts, rules: rules, diagrams: true,
                readingPosition: position, navigation: navigation, location: nil, resolver: nil, active: true,
                onFinish: { loads += 1 }, onFailure: { XCTFail($0) }, openExternalLink: { _ in },
                openDocumentLink: nil, openImage: { _, _ in })
                .environment(\.colorScheme, scheme)
        }
        let controller = UIHostingController(rootView: content(.light))
        window.rootViewController = controller; window.makeKeyAndVisible()
        func wait(_ condition: () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                if try await condition() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("Timed out waiting for Markdown rendering, theme or selection")
        }
        func web(_ root: UIView) -> WKWebView? {
            if let view = root as? WKWebView { return view }
            return root.subviews.lazy.compactMap { web($0) }.first
        }
        try await wait { loads == 1 }
        let view = try XCTUnwrap(web(window))
        _ = try await inspect("""
            window.firstDiagram = document.querySelector('.rf-diagram svg');
            window.firstImage = document.querySelector('.rf-image');
            window.firstParagraph = document.querySelector('p');
            window.firstFill = getComputedStyle(firstDiagram.querySelector('.node rect')).fill; true
            """, in: view)
        controller.rootView = content(.dark)
        try await wait {
            try await self.inspect("document.querySelector('.rf-diagram svg') !== firstDiagram", in: view) as? Bool == true
        }
        try await assertScript("getComputedStyle(document.querySelector('.rf-diagram svg .node rect')).fill !== firstFill", in: view, equals: true)
        try await assertScript("firstImage.isConnected && firstParagraph.isConnected", in: view, equals: true)
        try await assertScript("document.querySelectorAll('.rf-diagram :is(foreignObject,image,a,[href])').length", in: view, equals: 0)
        XCTAssertEqual(loads, 1)
        navigation.startFind()
        navigation.query = "needle"
        await navigation.search(inSource: false)
        try await wait { try await self.inspect("getSelection().toString()", in: view) as? String == "needle" }
        navigation.closeFind()
        try await wait { try await self.inspect("getSelection().rangeCount", in: view) as? Int == 0 }
    }

    func testDisplayMathWithinParagraphPreservesSurroundingProse() async throws {
        let view = try await renderer()
        let paragraphs = [
            ("Here $$x+y$$ and text", "Here [math] and text", 1),
            ("Here $$x+y$$", "Here [math]", 1),
            ("A$$x+y$$", "A[math]", 1),
            ("$$x+y$$ and text", "[math] and text", 1),
            ("Here $$x+y$$ then $$a+b$$ and text", "Here [math] then [math] and text", 2),
            ("First line\nHere $$x+y$$ and text\nLast line", "First line Here [math] and text Last line", 1),
            ("Literal `$$x+y$$`, math $$a+b$$ and text", "Literal $$x+y$$, math [math] and text", 1)
        ]
        for (source, expected, count) in paragraphs {
            _ = try await render(source, in: view)
            try await assertScript("document.querySelectorAll('.rf-math-display math').length", in: view, equals: count)
            try await assertScript("document.querySelectorAll('#rf-content > p').length", in: view, equals: 1)
            try await assertScript(#"(() => { const copy = document.getElementById('rf-content').cloneNode(true); copy.querySelectorAll('.rf-math-display').forEach(e => e.replaceWith('[math]')); return copy.textContent.trim().replace(/\s+/g, ' '); })()"#,
                in: view, equals: expected)
        }
        for source in ["Before\n$$x+y$$\nAfter", "Before\n\\[x+y\\]\nAfter"] {
            _ = try await render(source, in: view)
            try await assertScript("document.querySelectorAll('.rf-math-display math').length", in: view, equals: 1)
            try await assertScript("Array.from(document.querySelectorAll('#rf-content > p')).map(e => e.textContent).join('|')", in: view, equals: "Before|After")
        }
        let successiveExpressions = [
            ("$$x+y$$ and text\n\n$$a+b$$", 2, "[math] and text"),
            ("Before\n$$x+y$$ and text\n\n$$a+b$$\nAfter", 2, "Before [math] and text|After"),
            ("$$x+y$$ and $$a+b$$\n\n$$c+d$$", 3, "[math] and [math]"),
            ("\\[x+y\\] and text\n\n\\[a+b\\]", 1, "[x+y] and text"),
            ("Before\n$$\nx+y\n$$\n\n$$a+b$$\nAfter", 2, "Before|After"),
            ("Before\n\\[\nx+y\n\\]\n\n\\[a+b\\]\nAfter", 2, "Before|After")
        ]
        for (source, count, prose) in successiveExpressions {
            _ = try await render(source, in: view)
            try await assertScript("document.querySelectorAll('.rf-math-display math').length", in: view, equals: count)
            try await assertScript("document.querySelectorAll('.rf-error').length", in: view, equals: 0)
            try await assertScript(#"(() => { const copy = document.getElementById('rf-content').cloneNode(true); copy.querySelectorAll('.rf-math-display').forEach(e => e.replaceWith('[math]')); return Array.from(copy.querySelectorAll('p')).map(e => e.textContent.trim().replace(/\s+/g, ' ')).join('|'); })()"#,
                in: view, equals: prose)
        }
    }
    func testMultilineCodeSpansKeepDisplayNotationLiteral() async throws {
        let view = try await renderer()
        for notation in ["$$x+y$$", "\\[x+y\\]"] {
            for (prefix, delimiter, firstLine) in [("A ", "`", "multiline"), ("", "`", "multiline"), ("A ", "``", "multi`line")] {
                let literal = "\(firstLine)\n\(notation)\ncode"
                _ = try await render("\(prefix)\(delimiter)\(literal)\(delimiter) and $z$\n\n$$a+b$$", in: view)
                try await assertScript("document.querySelectorAll('code').length", in: view, equals: 1)
                try await assertScript("document.querySelector('code')?.textContent ?? ''", in: view, equals: literal.replacingOccurrences(of: "\n", with: " "))
                try await assertScript("document.querySelectorAll('math').length", in: view, equals: 2)
                try await assertScript("document.querySelectorAll('#rf-content > p').length", in: view, equals: 1)
                try await assertScript("document.querySelectorAll('.rf-error').length", in: view, equals: 0)
            }
        }
    }
    func testTaskListsRetainReadOnlyCompletionMarkers() async throws {
        let view = try await renderer()
        for list in ["- [x] Done\n- [ ] Pending", "- [x] Done\n\n- [ ] Pending", "- Parent\n  - [x] Done\n  - [ ] Pending"] {
            _ = try await render(list + "\n\n$x$\n\n<input type=checkbox checked><form><input></form>", in: view)
            try await assertScript("Array.from(document.querySelectorAll('li')).filter(e => !e.querySelector('li')).map(e => e.textContent.trim()).join('|')", in: view, equals: "☑ Done|☐ Pending")
            try await assertScript("document.querySelectorAll('input,form').length", in: view, equals: 0)
            try await assertScript("document.querySelectorAll('math').length", in: view, equals: 1)
        }
        XCTAssertEqual(probe?.resources, 0)
    }
    func testEmbeddedHTMLCannotExecuteOrLoadAndInvalidNotationStaysReadable() async throws {
        let view = try await renderer()
        let result = try await render(#"""
        <script>window.webkit.messageHandlers.attack.postMessage('script')</script>
        <img src="fixture://blocked/image" onerror="window.webkit.messageHandlers.attack.postMessage('event')">
        <iframe src="fixture://blocked/frame"></iframe>
        <style>@import 'fixture://blocked/css';</style>
        <svg onload="window.webkit.messageHandlers.attack.postMessage('svg')"><use href="fixture://blocked/svg"></use></svg>
        <div style="background-image:url(fixture://blocked/background)">No authored CSS</div>
        <form action="fixture://blocked/form"><input autofocus onfocus="window.webkit.messageHandlers.attack.postMessage('focus')"></form>
        <a href="javascript:window.webkit.messageHandlers.attack.postMessage('link')">Bad link</a>
        <p onclick="window.webkit.messageHandlers.attack.postMessage('click')">Safe visible text</p>
        <img src="relative.png" alt="Bounded local image">

        $\def\a{\a}\a$

        ```mermaid
        %%{init: {securityLevel: 'loose'}}%%
        graph TD
          A-->B
        ```
        """#, in: view)
        XCTAssertEqual((result["images"] as? [[String:String]])?.first?["reference"], "relative.png")
        XCTAssertEqual((result["images"] as? [[String:String]])?.count, 1)
        try await assertScript("document.getElementById('rf-content').querySelectorAll('script,iframe,form,input,style,svg,[style],[onclick],[onerror],[onfocus],[onload]').length", in: view, equals: 0)
        try await assertScript("document.querySelector('a').hasAttribute('href')", in: view, equals: false)
        try await assertScript("document.querySelectorAll('.rf-error').length", in: view, equals: 2)
        let body = try await inspect("document.body.innerText", in: view) as? String
        XCTAssertTrue(body?.contains("Safe visible text") == true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(probe?.attacks, 0)
        XCTAssertEqual(probe?.resources, 0)
    }
    func testOpaqueImageUsesJPEGAndTransparencyUsesPNG() async throws {
        for (alpha, mime) in [(CGImageAlphaInfo.noneSkipLast, "jpeg"), (.premultipliedLast, "png")] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alpha.rawValue))
            let image = DisplayImage(image: try XCTUnwrap(context.makeImage()))
            let data = try await EnhancedMarkdownWebView.Coordinator.dataURL(for: image)
            XCTAssertTrue(data.hasPrefix("data:image/\(mime);base64,"))
            let bytes = try XCTUnwrap(Data(base64Encoded: String(data.split(separator: ",")[1])))
            XCTAssertNotNil(UIImage(data: bytes))
        }
    }

    func testImageQueueBoundsAndDeduplicatesWorkEvenAcrossCancellation() async throws {
        let rules = try await SVGResourceBlocker.rules()
        let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "test", identityID: UUID())
        let resolver = MarkdownImageResolver(file: URL(fileURLWithPath: "/fixture.png"))
        let parent = EnhancedMarkdownWebView(text: "", scripts: [], rules: rules, readingPosition: .init(),
            navigation: nil, location: .init(profile: profile, path: "/docs/index.md"), resolver: resolver, active: true,
            onFinish: {}, onFailure: { XCTFail($0) }, openExternalLink: { _ in }, openDocumentLink: nil, openImage: { _, _ in })
        let coordinator = parent.makeCoordinator()
        coordinator.images = (0..<12).map { ("\($0).png", "picture") }
        coordinator.finishedLoading = true
        for i in 0..<12 { coordinator.loadImage(i); coordinator.loadImage(i) }
        XCTAssertEqual(coordinator.imageTasks.count, 2)
        XCTAssertEqual(coordinator.pendingImages, Array(2..<12))
        coordinator.cancelImages()
        coordinator.loadImage(0)
        XCTAssertEqual(coordinator.pendingImages, [0])
        while let task = coordinator.imageTasks.values.first { await task.value }
        let references = await resolver.references
        XCTAssertEqual(references, ["0.png"])
    }

    func testRelativeLinksImagesAndDuplicateHeadingsUseNativeIntegration() async throws {
        let rules = try await SVGResourceBlocker.rules()
        let scripts = try EnhancedMarkdownPolicy.rendererScripts()
        let source = "![Bounded image](picture.png)\n\n# Repeat\n\n$x$\n\n[Next](Guide.md#chapter) [Web](https://example.com)\n\n# Repeat\n\n# Repeat-1\n\n# Math $x$" + String(repeating: "\n\nMore text", count: 120)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try image.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let resolver = MarkdownImageResolver(file: file)
        let profile = ConnectionProfile(name: "Fixture", host: "fixture.invalid", username: "test", identityID: UUID())
        let location = RemoteDocumentLocation(profile: profile, path: "/docs/index.md")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); self.window = window
        var loaded = false, links: [URL] = [], external: [URL] = [], openedImages: [String] = []
        window.rootViewController = UIHostingController(rootView: EnhancedMarkdownWebView(text: source,
            scripts: scripts, rules: rules, readingPosition: DocumentReadingPosition(), navigation: nil,
            location: location, resolver: resolver, active: true,
            onFinish: { loaded = true }, onFailure: { XCTFail($0) },
            openExternalLink: { external.append($0) }, openDocumentLink: { links.append($0) },
            openImage: { reference, _ in openedImages.append(reference) }))
        window.makeKeyAndVisible()
        let deadline = ContinuousClock.now + .seconds(20)
        while !loaded, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(loaded)
        func web(_ root: UIView) -> WKWebView? {
            if let view = root as? WKWebView { return view }
            return root.subviews.lazy.compactMap { web($0) }.first
        }
        let view = try XCTUnwrap(web(window))
        XCTAssertFalse(view.allowsLinkPreview, "A long press must not offer a preview that loads a link's destination")
        let expectedIDs = try DocumentTextIndex(text: source, markdown: true).headings.map(\.id).joined(separator: ",")
        try await assertScript("Array.from(document.querySelectorAll('h1')).map(e=>e.id).join(',')", in: view, equals: expectedIDs)
        _ = try await inspect("Array.from(document.querySelectorAll('a')).find(e=>e.textContent==='Next').click(); Array.from(document.querySelectorAll('a')).find(e=>e.textContent==='Web').click(); document.querySelector('.rf-image').click()", in: view)
        let callbackDeadline = ContinuousClock.now + .seconds(5)
        while (links.isEmpty || external.isEmpty || openedImages.isEmpty), ContinuousClock.now < callbackDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(links.map(\.absoluteString), ["Guide.md#chapter"])
        XCTAssertEqual(external.map(\.absoluteString), ["https://example.com"])
        XCTAssertEqual(openedImages, ["picture.png"])
        XCTAssertEqual(view.url?.absoluteString, "about:blank")
        var imageReady = false
        let imageDeadline = ContinuousClock.now + .seconds(10)
        while !imageReady, ContinuousClock.now < imageDeadline {
            imageReady = try await inspect("(document.querySelector('.rf-image img')?.naturalWidth || 0) > 0", in: view) as? Bool ?? false
            if !imageReady { try await Task.sleep(for: .milliseconds(25)) }
        }
        XCTAssertTrue(imageReady, "Native decoded image bytes must display through the resource blocker")
        let references = await resolver.references
        XCTAssertEqual(references, ["picture.png"])
        let before = try await inspect("document.querySelector('.rf-image').getBoundingClientRect().height", in: view) as? Double
        view.scrollView.setContentOffset(CGPoint(x: 0, y: 3000), animated: false)
        func waitForImage(_ visible: Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let ready = try await inspect("!!document.querySelector('.rf-image img')", in: view) as? Bool
                if ready == visible { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("Image did not change after scrolling")
        }
        try await waitForImage(false)
        let reserved = try await inspect("parseFloat(document.querySelector('.rf-image').style.minHeight)", in: view) as? Double
        XCTAssertEqual(try XCTUnwrap(reserved), try XCTUnwrap(before), accuracy: 1)
        view.scrollView.setContentOffset(.zero, animated: false)
        try await waitForImage(true)
        let reloaded = await resolver.references
        XCTAssertEqual(reloaded, ["picture.png", "picture.png"])
        let lockDeadline = ContinuousClock.now + .seconds(3)
        var lockCleared = false
        while ContinuousClock.now < lockDeadline {
            if (try await inspect("document.querySelector('.rf-image').style.minHeight", in: view) as? String) == "" {
                lockCleared = true; break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(lockCleared, "The height lock clears once the reloaded image decodes")
    }

    func testDocumentWithoutDiagramsRendersWithoutLoadingMermaid() async throws {
        XCTAssertTrue(EnhancedMarkdownPolicy.mayContainDiagram("```MerMaid\nflowchart LR\n```"))
        XCTAssertFalse(EnhancedMarkdownPolicy.mayContainDiagram("# Title\n\n$x^2$ and <kbd>K</kbd>"))
        let full = try EnhancedMarkdownPolicy.rendererScripts()
        let lean = try EnhancedMarkdownPolicy.rendererScripts(includingDiagrams: false)
        XCTAssertEqual(full.count, lean.count + 1)
        XCTAssertLessThan(lean.reduce(0) { $0 + $1.utf8.count }, 1_000_000, "Mermaid alone is 5.5 MB")
        let rules = try await SVGResourceBlocker.rules()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.windows.first { $0.isKeyWindow }
        func render(_ source: String, scripts: [String]) async throws -> (WKWebView, Duration) {
            let window = UIWindow(windowScene: scene); self.window = window
            var loaded = false
            window.rootViewController = UIHostingController(rootView: EnhancedMarkdownWebView(text: source,
                scripts: scripts, rules: rules, readingPosition: DocumentReadingPosition(), navigation: nil,
                location: nil, resolver: nil, active: true,
                onFinish: { loaded = true }, onFailure: { XCTFail($0) },
                openExternalLink: { _ in }, openDocumentLink: { _ in }, openImage: { _, _ in }))
            window.makeKeyAndVisible()
            let start = ContinuousClock.now, deadline = start + .seconds(60)
            while !loaded, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let elapsed = ContinuousClock.now - start
            XCTAssertTrue(loaded)
            func web(_ root: UIView) -> WKWebView? {
                if let view = root as? WKWebView { return view }
                return root.subviews.lazy.compactMap { web($0) }.first
            }
            return (try XCTUnwrap(web(window)), elapsed)
        }
        let source = "# Math\n\nInline $x^2$ and <kbd>K</kbd>.\n\n```swift\nlet mathOnly = true\n```"
        let (view, leanTime) = try await render(source, scripts: lean)
        try await assertScript("typeof mermaid", in: view, equals: "undefined")
        try await assertScript("document.querySelectorAll('.rf-math math').length", in: view, equals: 1)
        try await assertScript("document.querySelector('kbd')?.textContent", in: view, equals: "K")
        // Both configurations are measured warm, so this records Mermaid's cost, not WebKit's cold start.
        let (_, fullTime) = try await render(source, scripts: full)
        let (_, secondLeanTime) = try await render(source, scripts: lean)
        print("RICH MARKDOWN LOAD lean(cold)=\(leanTime) full=\(fullTime) lean=\(secondLeanTime)")
    }

    func testDynamicTypeChangesRichTextSizeWithoutReloadingDocument() async throws {
        let rules = try await SVGResourceBlocker.rules()
        let scripts = try EnhancedMarkdownPolicy.rendererScripts()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); self.window = window
        var loads = 0
        func content(_ size: DynamicTypeSize) -> some View {
            EnhancedMarkdownWebView(text: "<p>Accessible rich text wraps into more lines when the reader increases the text size.</p>\n\n$x^2$",
                scripts: scripts, rules: rules, readingPosition: DocumentReadingPosition(), navigation: nil,
                location: nil, resolver: nil, active: true, onFinish: { loads += 1 }, onFailure: { XCTFail($0) },
                openExternalLink: { _ in }, openDocumentLink: nil, openImage: { _, _ in })
                .environment(\.dynamicTypeSize, size)
        }
        let controller = UIHostingController(rootView: content(.large))
        window.rootViewController = controller; window.makeKeyAndVisible()
        let deadline = ContinuousClock.now + .seconds(20)
        while loads == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(loads, 1)
        func web(_ root: UIView) -> WKWebView? {
            if let view = root as? WKWebView { return view }
            return root.subviews.lazy.compactMap { web($0) }.first
        }
        let view = try XCTUnwrap(web(window))
        let fontValue = try await inspect("parseFloat(getComputedStyle(document.body).fontSize)", in: view) as? Double
        let heightValue = try await inspect("document.querySelector('p').getBoundingClientRect().height", in: view) as? Double
        let originalFont = try XCTUnwrap(fontValue), originalHeight = try XCTUnwrap(heightValue)
        XCTAssertEqual(originalFont, Double(EnhancedMarkdownWebView.bodyPointSize(for: .large)), accuracy: 0.1)
        controller.rootView = content(.accessibility5)
        let expectedSize = Double(EnhancedMarkdownWebView.bodyPointSize(for: .accessibility5))
        var updatedFont = originalFont
        let updateDeadline = ContinuousClock.now + .seconds(5)
        while abs(updatedFont - expectedSize) > 0.1, ContinuousClock.now < updateDeadline {
            try await Task.sleep(for: .milliseconds(25))
            updatedFont = try await inspect("parseFloat(getComputedStyle(document.body).fontSize)", in: view) as? Double ?? 0
        }
        XCTAssertEqual(updatedFont, expectedSize, accuracy: 0.1)
        XCTAssertGreaterThan(updatedFont, originalFont * 2)
        let updatedHeightValue = try await inspect("document.querySelector('p').getBoundingClientRect().height", in: view) as? Double
        let updatedHeight = try XCTUnwrap(updatedHeightValue)
        XCTAssertGreaterThan(updatedHeight, originalHeight * 2, "Accessibility sizing must change real text layout")
        XCTAssertTrue(web(window) === view, "Changing Dynamic Type must keep the current renderer")
        XCTAssertEqual(loads, 1, "Dynamic Type updates CSS without reloading the document or its images")
    }

    func testMarkdownClampsBounceAndRestoresAnAnchorAcrossReflowAndOneRecovery() async throws {
        let rules = try await SVGResourceBlocker.rules()
        let scripts = try EnhancedMarkdownPolicy.rendererScripts(includingDiagrams: false)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); self.window = window
        let position = DocumentReadingPosition()
        position.rendered = CGPoint(x: 999_999, y: 999_999)
        var loads = 0, failures = 0
        let source = (0..<160).map { "Paragraph \($0) with enough words to wrap across several lines when reflowed.\n\n" }.joined()
        func content(_ size: DynamicTypeSize, width: CGFloat) -> some View {
            EnhancedMarkdownWebView(text: source, scripts: scripts, rules: rules, readingPosition: position,
                navigation: nil, location: nil, resolver: nil, active: true, onFinish: { loads += 1 },
                onFailure: { _ in failures += 1 }, openExternalLink: { _ in }, openDocumentLink: nil, openImage: { _, _ in })
                .environment(\.dynamicTypeSize, size).frame(width: width, height: 400)
        }
        let host = UIHostingController(rootView: content(.large, width: 360))
        window.rootViewController = host; window.makeKeyAndVisible()
        func wait(_ stage: String, _ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(20)
            while !ready() {
                guard ContinuousClock.now < deadline else {
                    let scroll = web(window)?.scrollView
                    let details = "Timed out at \(stage), loads=\(loads), failures=\(failures), position=\(position.rendered)"
                        + ", anchor=\(String(describing: position.htmlAnchor)), native=\(String(describing: scroll?.contentOffset))"
                        + ", size=\(String(describing: scroll?.contentSize))"
                    throw NSError(domain: "MarkdownRecovery", code: 1, userInfo: [NSLocalizedDescriptionKey: details])
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        func web(_ root: UIView) -> WKWebView? {
            if let view = root as? WKWebView { return view }
            return root.subviews.lazy.compactMap { web($0) }.first
        }
        try await wait("initial render") { loads == 1 }
        let view = try XCTUnwrap(web(window)), scroll = view.scrollView
        let coordinator = try XCTUnwrap(scroll.delegate as? EnhancedMarkdownWebView.Coordinator)
        XCTAssertEqual(scroll.contentInsetAdjustmentBehavior, .never)
        XCTAssertEqual(scroll.contentOffset.y, scroll.maximumReadingOffset.y, accuracy: 1)
        XCTAssertEqual(scroll.contentOffset.x, 0, accuracy: 1)
        scroll.setContentOffset(CGPoint(x: -10, y: -40), animated: false)
        coordinator.scrollViewDidScroll(scroll)
        XCTAssertEqual(position.rendered, .zero)
        scroll.setContentOffset(CGPoint(x: 0, y: 1300), animated: false)
        coordinator.scrollViewDidEndDecelerating(scroll)
        try await wait("scroll capture") { position.htmlAnchor != nil && abs(position.rendered.y - 1300) < 2 }
        let original = try XCTUnwrap(position.htmlAnchor)
        XCTAssertGreaterThan(original.ordinal, 0, "A scroll of 1,300 points cannot still be in the first paragraph. Captured \(original) at \(scroll.contentOffset)")
        host.rootView = content(.large, width: 230)
        try await wait("width reflow") { position.rendered.y > 1400 && position.htmlAnchor != nil }
        let afterWidth = position.rendered.y
        host.rootView = content(.xxxLarge, width: 230)
        try await wait("font reflow") { position.rendered.y > afterWidth + 100 && position.htmlAnchor != nil }
        let target = try await HTMLReadingAnchor.target(for: original, in: view)
        XCTAssertEqual(try XCTUnwrap(target).y, scroll.contentOffset.y, accuracy: 5)
        let before = scroll.contentOffset.y
        coordinator.webViewWebContentProcessDidTerminate(view)
        try await wait("process recovery") { loads == 2 && abs(scroll.contentOffset.y - before) < 3 }
        XCTAssertEqual(failures, 0)
        // Capturing at the very bottom with a bottom edge inset (native offset past WebKit's scrollY max) must still succeed.
        (view as? BottomEdgeWebView)?.bottomEdgeInset = 64
        scroll.contentInset.bottom = 64
        let bottomOffset = scroll.maximumReadingOffset.y
        scroll.setContentOffset(CGPoint(x: 0, y: bottomOffset), animated: false)
        position.htmlAnchor = nil
        coordinator.scrollViewDidEndDecelerating(scroll)
        try await wait("bottom capture with edge inset") { position.htmlAnchor != nil }
        coordinator.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(failures, 1)
    }

    func testSavedPositionWaitsForRenderedGeometryAndSurvivesTheCommit() async throws {
        let rules = try await SVGResourceBlocker.rules()
        let scripts = try EnhancedMarkdownPolicy.rendererScripts()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); self.window = window
        let position = DocumentReadingPosition()
        position.rendered = CGPoint(x: 0, y: 500)
        var finishedGeometry: (offset: CGFloat, content: CGFloat, viewport: CGFloat)?
        func web(_ root: UIView) -> WKWebView? {
            if let view = root as? WKWebView { return view }
            return root.subviews.lazy.compactMap { web($0) }.first
        }
        let text = "# Saved place\n\n$x$\n\n" + (0..<80).map { "Paragraph \($0) of the saved document.\n\n" }.joined()
        window.rootViewController = UIHostingController(rootView: EnhancedMarkdownWebView(text: text,
            scripts: scripts, rules: rules, readingPosition: position, navigation: nil,
            location: nil, resolver: nil, active: true,
            onFinish: {
                guard let scroll = web(window)?.scrollView else { return }
                finishedGeometry = (scroll.contentOffset.y, scroll.contentSize.height, scroll.bounds.height)
            }, onFailure: { XCTFail($0) },
            openExternalLink: { _ in }, openDocumentLink: nil, openImage: { _, _ in }))
        window.makeKeyAndVisible()
        let deadline = ContinuousClock.now + .seconds(20)
        while finishedGeometry == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        let finished = try XCTUnwrap(finishedGeometry, "The reader must finish rendering")
        // Before WebKit commits the rendered layout, the native scroll view still has the empty
        // template's height and that commit can reset an applied offset to the top.
        XCTAssertGreaterThanOrEqual(finished.content - finished.viewport, 500,
                                    "The saved position must be applied to the rendered document's geometry")
        XCTAssertEqual(finished.offset, 500, accuracy: 1)
        try await Task.sleep(for: .milliseconds(500))
        let view = try XCTUnwrap(web(window))
        XCTAssertEqual(view.scrollView.contentOffset.y, 500, accuracy: 1)
        XCTAssertEqual(position.rendered.y, 500, accuracy: 1, "Layout commits must not replace the saved position")
    }

    func testNotationBudgetsAndSourceLimitFailClosed() async throws {
        let view = try await renderer()
        _ = try await render(Array(repeating: "$x$", count: 129).joined(separator: "\n\n"), in: view)
        try await assertScript("document.querySelectorAll('math').length", in: view, equals: 128)
        try await assertScript("document.querySelectorAll('.rf-error').length", in: view, equals: 1)
        do {
            _ = try await render(String(repeating: "x", count: EnhancedMarkdownPolicy.maximumSourceBytes + 1), in: view)
            XCTFail("Oversized Markdown must fail before parsing")
        } catch { }
    }
}

private actor MarkdownImageResolver: RemoteResourceResolving {
    let file: URL
    private(set) var references: [String] = []
    init(file: URL) { self.file = file }
    func localFile(for reference: String, in document: RemoteDocumentLocation) async throws -> URL {
        references.append(reference); return file
    }
}

@MainActor private final class MarkdownLoadProbe: NSObject, WKNavigationDelegate, WKURLSchemeHandler, WKScriptMessageHandler {
    var finished = false, resources = 0, attacks = 0
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        resources += 1; urlSchemeTask.didFailWithError(CocoaError(.fileReadNoPermission))
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { attacks += 1 }
}
#endif
