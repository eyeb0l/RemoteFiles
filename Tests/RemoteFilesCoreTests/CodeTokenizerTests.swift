import Foundation
import SwiftUI
import XCTest
@testable import Textual

final class CodeTokenizerTests: XCTestCase {
  func testTokenize() async {
    // given
    let tokenizer = CodeTokenizer()

    // when
    let tokens: [CodeToken] =
      if let tokenizer {
        await tokenizer.tokenize(
          code: "let greeting = \"Hello, world!\"",
          language: "swift"
        )
      } else {
        []
      }

    // then
    XCTAssertNotNil(tokenizer)
    XCTAssertEqual(tokens, [
      .init(content: "let", type: .keyword),
      .init(content: " greeting ", type: .plain),
      .init(content: "=", type: .operator),
      .init(content: " ", type: .plain),
      .init(content: "\"Hello, world!\"", type: .string),
    ])
  }

  func testTokenizeUnsupportedLanguage() async {
    // given
    let tokenizer = CodeTokenizer()

    // when
    let tokens: [CodeToken] =
      if let tokenizer {
        await tokenizer.tokenize(
          code: "let greeting = \"Hello, world!\"",
          language: "unsupported"
        )
      } else {
        []
      }

    // then
    XCTAssertNotNil(tokenizer)
    XCTAssertEqual(tokens, [
      .init(content: "let greeting = \"Hello, world!\"", type: .plain)
    ])
  }

  @MainActor
  func testConcurrentFirstUseFromMainActorPreservesCode() async throws {
    let tokenizer = try XCTUnwrap(CodeTokenizer())
    let code = "let city = \"東京\" // café"
    let outputs = await withTaskGroup(of: [CodeToken].self) { group in
      for _ in 0..<8 {
        group.addTask { await tokenizer.tokenize(code: code, language: "swift") }
      }
      var results: [[CodeToken]] = []
      for await tokens in group { results.append(tokens) }
      return results
    }
    XCTAssertEqual(outputs.count, 8)
    for tokens in outputs {
      XCTAssertEqual(tokens.map(\.content).joined(), code)
      XCTAssertTrue(tokens.contains { $0.type == .keyword })
    }
  }

  func testOversizedUTF8InputFallsBackBeforeTokenization() async throws {
    let tokenizer = try XCTUnwrap(CodeTokenizer())
    let code = String(repeating: "é", count: CodeTokenizer.maximumCodeBytes / 2 + 1)

    let tokens = await tokenizer.tokenize(code: code, language: "swift")

    XCTAssertEqual(tokens, [.init(content: code, type: .plain)])
  }

  func testExcessiveTokenOutputFallsBackLosslessly() async throws {
    let tokenizer = try XCTUnwrap(CodeTokenizer())
    let code = Array(repeating: "let value = 1", count: 4_001).joined(separator: "\n")
    XCTAssertTrue(code.utf8.count < CodeTokenizer.maximumCodeBytes)

    let tokens = await tokenizer.tokenize(code: code, language: "swift")

    XCTAssertEqual(tokens, [.init(content: code, type: .plain)])
  }

  func testSupportedLanguagesMatchLoadedPrismBundle() async throws {
    let tokenizer = try XCTUnwrap(CodeTokenizer())
    let loaded = await tokenizer.loadedNonEmptyLanguages()
    XCTAssertEqual(CodeTokenizer.supportedLanguages, loaded)
    XCTAssertFalse(CodeTokenizer.supports(language: nil))
    XCTAssertFalse(CodeTokenizer.supports(language: "plain"))
    XCTAssertFalse(CodeTokenizer.supports(language: "plaintext"))
    XCTAssertFalse(CodeTokenizer.supports(language: "text"))
    XCTAssertFalse(CodeTokenizer.supports(language: "txt"))
    XCTAssertFalse(CodeTokenizer.supports(language: "constructor"))
    XCTAssertFalse(CodeTokenizer.supports(language: "toString"))
    XCTAssertTrue(CodeTokenizer.supports(language: "swift"))
  }

  func testLongSingleLineFallsBackLosslesslyBeforePrism() async throws {
    let tokenizer = try XCTUnwrap(CodeTokenizer())
    let longLine = "let x = \"" + String(repeating: "a", count: CodeTokenizer.maximumLineBytes + 10) + "\""
    XCTAssertTrue(CodeTokenizer.hasLongLine(longLine))

    let tokens = await tokenizer.tokenize(code: longLine, language: "swift")
    XCTAssertEqual(tokens, [.init(content: longLine, type: .plain)])
  }

  func testBuildHighlightedMatchesTextPreservesIntentAndCoalescesPlainSpans() {
    let code = "let a = 1 + 2 // note"
    let tokens: [CodeToken] = [
      .init(content: "let", type: .keyword),
      .init(content: " a ", type: .plain),
      .init(content: "=", type: .operator),
      .init(content: " ", type: .plain),
      .init(content: "1", type: .number),
      .init(content: " ", type: .plain),
      .init(content: "+", type: .operator),
      .init(content: " ", type: .plain),
      .init(content: "2", type: .number),
      .init(content: " ", type: .plain),
      .init(content: "// note", type: .comment),
    ]
    let intent = PresentationIntent(.codeBlock(languageHint: "swift"), identity: 42)
    let env = TextEnvironmentValues()
    let highlighted = CodeHighlightCache.buildHighlighted(
      code: code,
      tokens: tokens,
      presentationIntent: intent,
      using: .default,
      environment: env
    )

    XCTAssertEqual(String(highlighted.characters), code)
    XCTAssertTrue(highlighted.runs.allSatisfy { $0.presentationIntent == intent })
    // " a = " (3 tokens) and " + " (3 tokens) coalesce into single unstyled spans,
    // so run count is smaller than the raw token count.
    XCTAssertTrue(highlighted.runs.count < tokens.count)
    XCTAssertNotNil(highlighted.runs.first?.foregroundColor)
  }

  func testCodeChunkSlicerRoundTripsBoundariesEmptyLinesAndDeduplicatesCrossChunkTargets() throws {
    // Short blocks stay unchunked.
    let short = (0..<36).map { "line \($0)" }.joined(separator: "\n")
    XCTAssertNil(CodeChunkSlicer.plan(for: short))

    // 100-line listing with tabs, combining marks, emoji, blank boundary lines, and a far widest line.
    let lines = (0..<100).map { i -> String in
      if i == 23 || i == 24 || i == 99 { return "" }
      if i == 95 { return "let widest = \"" + String(repeating: "w", count: 140) + "\"" }
      if i == 47 { return "\tlet café = \"🚀 e\u{0301}\"" }
      return "let value_\(i) = \(i)"
    }
    let code = lines.joined(separator: "\n")
    let plan = try XCTUnwrap(CodeChunkSlicer.plan(for: code))
    XCTAssertEqual(plan.totalLines, 100)
    XCTAssertEqual(plan.chunks.count, 4)
    XCTAssertEqual(plan.widestLines, [lines[95]])

    // Mark a Find target spanning across chunk 0 -> chunk 1 boundary (lines 22..25).
    var attributed = AttributedString(code)
    let targetID = UUID()
    let startRange = try XCTUnwrap(attributed.range(of: "value_22"))
    let endRange = try XCTUnwrap(attributed.range(of: "value_25"))
    attributed[startRange.lowerBound..<endRange.upperBound][TextualNavigationTarget.self] = targetID
    attributed[startRange.lowerBound..<endRange.upperBound].backgroundColor = .yellow

    let sliced = CodeChunkSlicer.slice(attributed, using: plan)
    XCTAssertEqual(sliced.chunks.count, plan.chunks.count)
    XCTAssertEqual(sliced.chunks.map { String($0.characters) }.joined(separator: "\n"), code)
    XCTAssertEqual(sliced.pinnedTargets, [0, 1])

    // Target UUID stays on the first chunk only, while highlight colour survives on both chunks.
    let chunk0Targets = sliced.chunks[0].runs.compactMap { $0[TextualNavigationTarget.self] }
    let chunk1Targets = sliced.chunks[1].runs.compactMap { $0[TextualNavigationTarget.self] }
    XCTAssertEqual(chunk0Targets, [targetID])
    XCTAssertTrue(chunk1Targets.isEmpty)
    XCTAssertTrue(sliced.chunks[1].runs.contains { $0.backgroundColor == .yellow })
  }

  func testCodeChunkSlicerKeepsCJKAndTabWidestCandidatesAndPinsBoundaryNewlineTarget() throws {
    // 25 CJK characters (50 display columns, 25 UTF-16) vs 35 ASCII characters (35 columns, 35 UTF-16).
    let asciiLine = String(repeating: "a", count: 35)
    let cjkLine = String(repeating: "漢", count: 25)
    var lines = (0..<60).map { "line \($0)" }
    lines[10] = asciiLine
    lines[50] = cjkLine
    let code = lines.joined(separator: "\n")
    let plan = try XCTUnwrap(CodeChunkSlicer.plan(for: code))
    XCTAssertTrue(plan.widestLines.contains(asciiLine))
    XCTAssertTrue(plan.widestLines.contains(cjkLine))

    // Combining accents count as zero display columns so 80 ASCII chars beat 60 decomposed é chars.
    let decomposedLine = String(repeating: "e\u{0301}", count: 60)
    let widerASCII = String(repeating: "a", count: 80)
    var combiningLines = (0..<60).map { "line \($0)" }
    combiningLines[10] = decomposedLine
    combiningLines[45] = widerASCII
    let combiningPlan = try XCTUnwrap(CodeChunkSlicer.plan(for: combiningLines.joined(separator: "\n")))
    XCTAssertTrue(combiningPlan.widestLines.contains(widerASCII))

    // Trailing blank runs and middle blank runs fold so no chunk is left all-blank.
    var trailingBlankLines = (0..<40).map { "let v\($0) = \($0)" } + Array(repeating: "", count: 26)
    trailingBlankLines.insert(contentsOf: Array(repeating: "", count: 26), at: 24)
    let blankCode = trailingBlankLines.joined(separator: "\n")
    let blankPlan = try XCTUnwrap(CodeChunkSlicer.plan(for: blankCode))
    let blankSliced = CodeChunkSlicer.slice(AttributedString(blankCode), using: blankPlan)
    XCTAssertEqual(blankSliced.chunks.map { String($0.characters) }.joined(separator: "\n"), blankCode)
    XCTAssertTrue(blankSliced.chunks.allSatisfy { String($0.characters).contains { $0 != "\n" } })

    // A Find target covering strictly the dropped `\n` between chunk 0 and chunk 1 must still pin.
    var attributed = AttributedString(code)
    let boundaryID = UUID()
    let sepScalarIndex = attributed.unicodeScalars.index(
      attributed.unicodeScalars.startIndex,
      offsetBy: plan.chunks[0].scalarEnd
    )
    let afterSep = attributed.unicodeScalars.index(after: sepScalarIndex)
    XCTAssertEqual(attributed.unicodeScalars[sepScalarIndex], "\n")
    attributed[sepScalarIndex..<afterSep][TextualNavigationTarget.self] = boundaryID
    let sliced = CodeChunkSlicer.slice(attributed, using: plan)
    XCTAssertTrue(sliced.pinnedTargets.contains(0))
    XCTAssertTrue(sliced.chunks[0].runs.contains { $0[TextualNavigationTarget.self] == boundaryID })
  }

  func testCodeChunkSlicerDistinguishesCanonicallyEquivalentUnicodeScalars() throws {
    let composed = (0..<50).map { "let caf\u{00E9}\($0) = \($0)" }.joined(separator: "\n")
    let decomposed = (0..<50).map { "let cafe\u{0301}\($0) = \($0)" }.joined(separator: "\n")
    XCTAssertEqual(composed, decomposed)
    let composedPlan = try XCTUnwrap(CodeChunkSlicer.plan(for: composed))
    let decomposedPlan = try XCTUnwrap(CodeChunkSlicer.plan(for: decomposed))
    XCTAssertNotEqual(composedPlan, decomposedPlan)
    let slicedComposed = CodeChunkSlicer.slice(AttributedString(composed), using: composedPlan)
    let slicedDecomposed = CodeChunkSlicer.slice(AttributedString(decomposed), using: decomposedPlan)
    XCTAssertEqual(slicedComposed.chunks.map { String($0.characters) }.joined(separator: "\n"), composed)
    XCTAssertEqual(slicedDecomposed.chunks.map { String($0.characters) }.joined(separator: "\n"), decomposed)
  }

  func testPlainTokenPropertiesDoNotLeakIntoKeywordTokens() {
    let theme = StructuredText.HighlighterTheme(
      foregroundColor: DynamicColor(light: .black, dark: .white),
      backgroundColor: DynamicColor(light: .white, dark: .black),
      tokenProperties: [
        .plain: AnyTextProperty(.underlineStyle(.single)),
        .keyword: AnyTextProperty(.foregroundColor(DynamicColor(light: .blue, dark: .blue))),
      ]
    )
    let code = "let x"
    let tokens: [CodeToken] = [
      .init(content: "let", type: .keyword),
      .init(content: " x", type: .plain),
    ]
    let highlighted = CodeHighlightCache.buildHighlighted(
      code: code,
      tokens: tokens,
      presentationIntent: nil,
      using: theme,
      environment: TextEnvironmentValues()
    )
    let runs = Array(highlighted.runs)
    XCTAssertEqual(runs.count, 2)
    XCTAssertNil(runs[0].underlineStyle)
    XCTAssertEqual(runs[1].underlineStyle, .single)
  }

  func testHighlightCacheEnforcesEntryCapsAndPrefetchYieldsToVisibleDemand() async throws {
    let cache = CodeHighlightCache()
    let env = TextEnvironmentValues()
    let theme = StructuredText.HighlighterTheme.default
    for i in 0..<(CodeHighlightCache.maximumHighlightEntries + 50) {
      let code = "let v\(i) = \(i)"
      let key = CodeHighlightCache.HighlightKey(
        codeUTF8: Data(code.utf8),
        language: "swift",
        theme: theme,
        environment: env,
        presentationIntent: nil
      )
      cache.storeHighlight(AttributedString(code), for: key)
    }
    // Oldest entry (0) must have been evicted while the newest remains.
    let oldestKey = CodeHighlightCache.HighlightKey(
      codeUTF8: Data("let v0 = 0".utf8),
      language: "swift",
      theme: theme,
      environment: env,
      presentationIntent: nil
    )
    let newestCode = "let v\(CodeHighlightCache.maximumHighlightEntries + 49) = \(CodeHighlightCache.maximumHighlightEntries + 49)"
    let newestKey = CodeHighlightCache.HighlightKey(
      codeUTF8: Data(newestCode.utf8),
      language: "swift",
      theme: theme,
      environment: env,
      presentationIntent: nil
    )
    XCTAssertNil(cache.cachedHighlight(for: oldestKey))
    XCTAssertNotNil(cache.cachedHighlight(for: newestKey))

    let tokenizer = try XCTUnwrap(CodeTokenizer())
    CodeTokenizer.beginVisibleRequest()
    defer { CodeTokenizer.endVisibleRequest() }
    let aborted = await tokenizer.tokenizeForPrefetch(code: "let a = 1", language: "swift")
    XCTAssertNil(aborted)
  }
}
