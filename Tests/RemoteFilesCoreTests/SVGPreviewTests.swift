import Foundation
import XCTest
@testable import RemoteFilesCore
#if os(iOS)
import SwiftUI
@testable import RemoteFilesUI
#endif

final class SVGPreviewTests: XCTestCase {
    func testStaticPathsGradientsTextAndStylesAreReserialized() throws {
        let source = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512">
        <defs><linearGradient id="paint"><stop offset="0" stop-color="#7047eb"/><stop offset="1" stop-color="#24b4aa"/></linearGradient></defs>
        <rect width="512" height="512" rx="80" fill="url(#paint)"/>
        <path d="M178 142l-74 58 42 65 38-23z" style="fill:#fff;stroke-width:2" transform="translate(1,2)"/>
        <text x="20" y="40">Safe &amp; local 東京</text></svg>
        """
        let result = try SVGPreviewPolicy.prepare(source)
        XCTAssertTrue(result.contains("url(#paint)"))
        XCTAssertTrue(result.contains("Safe &amp; local 東京"))
        XCTAssertTrue(result.contains("</rect>"))
        XCTAssertEqual(DocumentPolicy.kind(filename: "Icon.SVG"), .svg)
        XCTAssertEqual(DocumentPolicy.decode(Data(source.utf8), filename: "icon.svg"), .text(source, markdown: false))
        XCTAssertTrue(try SVGPreviewPolicy.prepare("<svg viewBox=\"0 0 1 1\"><circle r=\"1\"/></svg>").contains("xmlns=\"http://www.w3.org/2000/svg\""))
        XCTAssertTrue(try SVGPreviewPolicy.prepare("<svg width=\"512\" height=\"512px\"><rect width=\"512\" height=\"512\"/></svg>").contains("viewBox=\"0 0 512.0 512.0\""))
    }

    func testScriptExternalResourcesAndCSSCannotEnterRenderer() {
        let unsafe = [
            "<script>alert(1)</script>", "<rect onload=\"alert(1)\"/>",
            "<image href=\"https://example.invalid/pixel\"/>", "<image href=\"file:///private/data\"/>",
            "<use href=\"//example.invalid/icon.svg#x\"/>", "<use href=\"data:image/svg+xml,attack\"/>",
            "<use href=\"javascript:alert(1)\"/>", "<foreignObject><iframe/></foreignObject>",
            "<style>@import url(https://example.invalid/style)</style>",
            "<rect fill=\"url(https://example.invalid/image)\"/>",
            "<rect style=\"fill:url(https://example.invalid/image)\"/>",
            "<rect style=\"fill:u\\72l(https://example.invalid/image)\"/>",
            "<rect style=\"fill:red;animation:spin 1s\"/>", "<animate attributeName=\"href\"/>",
            "<a href=\"https://example.invalid\"><text>Open</text></a>",
            "<svg xmlns=\"http://www.w3.org/1999/xhtml\"/>"
        ]
        for markup in unsafe {
            let source = "<svg xmlns=\"http://www.w3.org/2000/svg\">" + markup + "</svg>"
            XCTAssertThrowsError(try SVGPreviewPolicy.prepare(source), markup)
            XCTAssertEqual(DocumentPolicy.decode(Data(source.utf8), filename: "unsafe.svg"), .text(source, markdown: false), "Source must remain readable")
        }
    }

    func testDeclarationsMalformedAndComplexDocumentsFailWithoutLosingSource() {
        for source in [
            "<!DOCTYPE svg [<!ENTITY attack SYSTEM 'file:///private/data'>]><svg>&attack;</svg>",
            "<?xml-stylesheet href='https://example.invalid/style'?><svg/>",
            "<svg><path></svg>", "<html/>", "<svg/><svg/>",
            "<svg>" + String(repeating: "<g>", count: SVGPreviewPolicy.depthLimit) + String(repeating: "</g>", count: SVGPreviewPolicy.depthLimit) + "</svg>",
            "<svg>" + String(repeating: "<path/>", count: SVGPreviewPolicy.elementLimit) + "</svg>",
            "<svg>" + String(repeating: " ", count: SVGPreviewPolicy.byteLimit) + "</svg>"
        ] { XCTAssertThrowsError(try SVGPreviewPolicy.prepare(source)) }
        XCTAssertNoThrow(try SVGPreviewPolicy.prepare("<svg><title>&lt;script&gt; inert</title><![CDATA[<script>also inert</script>]]></svg>"))
    }

    /// The parser would re-read the bytes in a declared encoding, where a declaration the text
    /// check looks for can be spelled differently.
    func testOnlyUTF8MayBeDeclared() {
        for declaration in ["<?xml version=\"1.0\" encoding=\"UTF-7\"?>", "<?xml version='1.0' encoding='utf-16'?>",
                            "\u{FEFF}<?xml version=\"1.0\" encoding = \"ISO-8859-1\" ?>", "<?xml version=\"1.0\" encoding=UTF-8?>"] {
            XCTAssertThrowsError(try SVGPreviewPolicy.prepare(declaration + "<svg xmlns=\"http://www.w3.org/2000/svg\"/>"), declaration) {
                XCTAssertEqual($0 as? SVGPreviewPolicy.Failure, .unsupported)
            }
        }
        XCTAssertThrowsError(try SVGPreviewPolicy.prepare("<?xml version=\"1.0\" encoding=\"UTF-7\"?><svg>+ADwAIQ-DOCTYPE svg+AD4-</svg>"))
        for declaration in ["<?xml version=\"1.0\"?>", "<?xml version=\"1.0\" encoding=\"UTF-8\"?>", "<?xml version='1.0' encoding='utf-8' standalone='yes'?>\n", ""] {
            XCTAssertNoThrow(try SVGPreviewPolicy.prepare(declaration + "<svg xmlns=\"http://www.w3.org/2000/svg\"><title>encoding=\"UTF-7\"</title></svg>"), declaration)
        }
    }
}

#if os(iOS)
/// What the HTML, SVG and rich Markdown previews share.
@MainActor final class WebPreviewTests: XCTestCase {
    @Observable final class Fixture {
        var text = "one"
        var deadline = Duration.seconds(60)
        @ObservationIgnored var failsToPrepare = false
        @ObservationIgnored var preparations = 0
        @ObservationIgnored var finish: () -> Void = {}
        @ObservationIgnored var fail: (String) -> Void = { _ in }
    }
    struct Page: UIViewRepresentable {
        final class Drawn: UIView {}
        func makeUIView(context: Context) -> Drawn { Drawn() }
        func updateUIView(_ view: Drawn, context: Context) {}
    }
    struct Preview: View {
        let fixture: Fixture
        var body: some View {
            WebPreview(text: fixture.text, format: "SVG", preparing: "Preparing…", rendering: "Rendering…", deadline: fixture.deadline) {
                fixture.preparations += 1
                if fixture.failsToPrepare { throw SVGPreviewPolicy.Failure.unsupported }
                return fixture.preparations
            } page: { _, onFinish, onFailure in
                let _ = (fixture.finish, fixture.fail) = (onFinish, onFailure)
                Page()
            }
        }
    }

    func testAFailedOrStalledPageIsReplacedByTheErrorAndNewTextShowsThePageAgain() async throws {
        let fixture = Fixture()
        let window = try TestWindow.show(Preview(fixture: fixture))
        defer { window.close() }
        func showsPage() -> Bool { !window.views(Page.Drawn.self).isEmpty }

        try await waitUntil("the first page") { showsPage() }
        fixture.fail("The process stopped.")
        try await waitUntil("the page gives way to its failure") { !showsPage() }

        fixture.text = "two"
        try await waitUntil("new text tries again") { showsPage() }
        fixture.failsToPrepare = true
        fixture.text = "three"
        try await waitUntil("a failed preparation is an error") { !showsPage() }

        fixture.failsToPrepare = false
        fixture.deadline = .milliseconds(200)
        fixture.text = "four"
        try await waitUntil("the fourth preparation") { fixture.preparations == 4 }
        try await waitUntil("a page that never finishes is an error") { !showsPage() }

        fixture.deadline = .seconds(1)
        fixture.text = "five"
        try await waitUntil("the fifth page") { showsPage() }
        fixture.finish()
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertTrue(showsPage(), "A page that finished outlives the deadline")
        XCTAssertEqual(fixture.preparations, 5)
    }
}
#endif
