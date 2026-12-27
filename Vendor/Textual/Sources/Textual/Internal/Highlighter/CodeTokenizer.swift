import Foundation
import SwiftUI
import os

#if canImport(JavaScriptCore)
  import JavaScriptCore
#endif

// MARK: - Overview
//
// CodeTokenizer wraps Prism.js via JavaScriptCore for syntax highlighting. The actor
// ensures thread-safe access to the JavaScript context.
//
// The tokenizer gracefully degrades when JavaScriptCore is unavailable, when the
// Prism bundle is missing, or when tokenization fails. In all cases, it returns
// a single plain token containing the entire code string.

struct CodeToken: Hashable, Sendable {
  let content: String
  let type: StructuredText.HighlighterTheme.TokenType
}

#if canImport(JavaScriptCore)
  actor CodeTokenizer {
    /// Keep rendered Markdown code fences within the same work budget as the
    /// app's standalone source highlighter. The byte check happens before the
    /// string crosses the JavaScriptCore bridge.
    static let maximumCodeBytes = 256 * 1024
    static let maximumTokenCount = 16_000
    /// Prism's regex grammars grow quadratically with single-line length; skip
    /// minified/data lines matching the standalone source highlighter's bound.
    static let maximumLineBytes = 4_096

    /// Non-empty grammars actually registered by `prism-bundle.js`. Checked
    /// synchronously on the main actor so plain, unknown, and empty-grammar
    /// (`text`, `plain`, `txt`) fences avoid spinning up JavaScriptCore or
    /// scheduling a second frame. Verified against `prism-bundle.js` in
    /// `HighlighterTests`.
    static let supportedLanguages: Set<String> = [
      "atom", "bash", "c", "clike", "clojure", "context", "cpp", "crystal",
      "cs", "csharp", "css", "dart", "diff", "docker", "dockerfile", "dotnet",
      "elisp", "elixir", "emacs", "emacs-lisp", "erlang", "fsharp", "git",
      "go", "graphql", "groovy", "haskell", "hs", "html", "http", "java",
      "javascript", "js", "json", "jsx", "kotlin", "kt", "kts", "latex",
      "less", "lisp", "lua", "markdown", "markup", "mathml", "md", "nginx",
      "objc", "objectivec", "ocaml", "perl", "php", "powershell", "py",
      "python", "rb", "reason", "regex", "rss", "ruby", "rust", "sass",
      "scala", "scheme", "scss", "sh", "shell", "sql", "ssml", "svg", "swift",
      "tex", "toml", "ts", "tsx", "typescript", "wasm", "webmanifest", "wgsl",
      "xml", "yaml", "yml", "zig",
    ]

    nonisolated static func supports(language: String?) -> Bool {
      guard let language else { return false }
      return supportedLanguages.contains(language)
    }

    nonisolated static func hasLongLine(_ code: String) -> Bool {
      var length = 0
      for byte in code.utf8 {
        if byte == 0x0A || byte == 0x0D {
          length = 0
        } else {
          length += 1
          if length > maximumLineBytes { return true }
        }
      }
      return false
    }

    // Tracks in-flight visible (on-screen) requests so speculative prefetching
    // yields immediately whenever a visible code block needs tokenization.
    private static let visibleDemand = OSAllocatedUnfairLock(initialState: 0)

    nonisolated static var hasVisibleDemand: Bool {
      visibleDemand.withLock { $0 > 0 }
    }

    nonisolated static func beginVisibleRequest() {
      visibleDemand.withLock { $0 += 1 }
    }

    nonisolated static func endVisibleRequest() {
      visibleDemand.withLock { $0 = max(0, $0 - 1) }
    }

    // A synchronous actor initializer runs on its caller. Defer the expensive
    // JavaScriptCore/Prism setup until actor-isolated tokenization requests it.
    private lazy var context: JSContext? = makeContext()
    private let logger = Logger(category: .codeTokenizer)

    static let shared = CodeTokenizer()

    init?() {}

    private func makeContext() -> JSContext? {
      guard let context = JSContext() else {
        logger.error("JavascriptCore is not available.")
        return nil
      }

      guard
        let bundleURL = Bundle.textual?.url(
          forResource: "prism-bundle",
          withExtension: "js"
        ),
        let script = try? String(contentsOf: bundleURL, encoding: .utf8)
      else {
        logger.error("Prism JavaScript bundle is missing.")
        return nil
      }

      context.evaluateScript(script)
      if let exception = context.exception {
        // The grammars before the failure still work.
        logger.error("Prism JavaScript bundle failed part-way: \(exception.toString() ?? "", privacy: .public)")
        context.exception = nil
      }
      return context
    }

    /// Returns the non-empty grammar keys actually loaded by `prism-bundle.js` (for tests).
    func loadedNonEmptyLanguages() -> Set<String> {
      guard
        let context,
        let result = context.evaluateScript(
          "Object.keys(Prism.languages).filter(k => Prism.languages[k] && typeof Prism.languages[k] === 'object' && Object.keys(Prism.languages[k]).length > 0)"
        ),
        let array = result.toArray() as? [String]
      else {
        return []
      }
      return Set(array)
    }

    func tokenizeForPrefetch(code: String, language: String) -> [CodeToken]? {
      guard !Task.isCancelled, !Self.hasVisibleDemand else { return nil }
      return tokenize(code: code, language: language)
    }

    func tokenize(code: String, language: String) -> [CodeToken] {
      guard
        Self.supports(language: language),
        code.utf8.count <= Self.maximumCodeBytes,
        !Self.hasLongLine(code)
      else {
        return [CodeToken(content: code, type: .plain)]
      }

      let codeUTF8 = Data(code.utf8)
      if let cached = CodeHighlightCache.shared.cachedTokens(codeUTF8: codeUTF8, language: language) {
        return cached
      }

      guard
        let context,
        let tokenizeCode = context.objectForKeyedSubscript("tokenizeCode"),
        let result = tokenizeCode.call(withArguments: [
          code, language, Self.maximumTokenCount, code.utf16.count,
        ]),
        !result.isNull && !result.isUndefined,
        let array = result.toArray() as? [[String: String]],
        array.count <= Self.maximumTokenCount
      else {
        logger.error("Tokenization failed.")
        return [CodeToken(content: code, type: .plain)]
      }

      var tokens: [CodeToken] = []
      tokens.reserveCapacity(array.count)
      for token in array {
        guard let content = token["content"], let type = token["type"] else {
          return [CodeToken(content: code, type: .plain)]
        }
        tokens.append(CodeToken(content: content, type: .init(rawValue: type)))
      }
      guard tokens.map(\.content).joined() == code else {
        logger.error("Tokenization produced a lossy result.")
        return [CodeToken(content: code, type: .plain)]
      }
      CodeHighlightCache.shared.storeTokens(tokens, codeUTF8: codeUTF8, language: language)
      return tokens
    }
  }
#else
  actor CodeTokenizer {
    static let maximumCodeBytes = 256 * 1024
    static let maximumTokenCount = 16_000
    static let maximumLineBytes = 4_096
    static let supportedLanguages: Set<String> = []

    nonisolated static func supports(language: String?) -> Bool { false }
    nonisolated static func hasLongLine(_ code: String) -> Bool { false }
    nonisolated static var hasVisibleDemand: Bool { false }
    nonisolated static func beginVisibleRequest() {}
    nonisolated static func endVisibleRequest() {}

    private let logger = Logger(category: .codeTokenizer)

    static let shared = CodeTokenizer()

    init?() {
      logger.error("JavascriptCore is not available in this platform.")
      return nil
    }

    func tokenizeForPrefetch(code: String, language: String) -> [CodeToken]? {
      guard !Task.isCancelled, !Self.hasVisibleDemand else { return nil }
      return tokenize(code: code, language: language)
    }

    func tokenize(code: String, language: String) -> [CodeToken] {
      [CodeToken(content: code, type: .plain)]
    }
  }
#endif

/// Thread-safe, byte-bounded LRU cache for Prism tokens and highlighted `AttributedString`s.
/// Synchronous lookups let mounted or remounted code blocks render their final highlighted text
/// on frame 1 without a second layout/rasterization pass.
final class CodeHighlightCache: Sendable {
  static let shared = CodeHighlightCache()

  static let maximumTokenCacheBytes = 2 * 1024 * 1024
  static let maximumHighlightCacheBytes = 4 * 1024 * 1024
  static let maximumTokenEntries = 256
  static let maximumHighlightEntries = 128

  struct TokenKey: Hashable, Sendable {
    let codeUTF8: Data
    let language: String
  }

  struct HighlightKey: Hashable, Sendable {
    let codeUTF8: Data
    let language: String?
    let theme: StructuredText.HighlighterTheme
    let environment: TextEnvironmentValues
    let presentationIntent: PresentationIntent?
  }

  struct ObservedStyle: Sendable {
    let theme: StructuredText.HighlighterTheme
    let environment: TextEnvironmentValues
  }

  private struct TokenEntry {
    let tokens: [CodeToken]
    let cost: Int
    var stamp: UInt64
  }

  private struct HighlightEntry {
    let attributed: AttributedString
    let cost: Int
    var stamp: UInt64
  }

  private struct State {
    var tokens: [TokenKey: TokenEntry] = [:]
    var tokenBytes = 0
    var highlights: [HighlightKey: HighlightEntry] = [:]
    var highlightBytes = 0
    var clock: UInt64 = 0
    var observedStyle: ObservedStyle?
  }

  private let lock = OSAllocatedUnfairLock(initialState: State())

  func noteObservedStyle(
    theme: StructuredText.HighlighterTheme,
    environment: TextEnvironmentValues
  ) {
    lock.withLock { $0.observedStyle = ObservedStyle(theme: theme, environment: environment) }
  }

  var observedStyle: ObservedStyle? {
    lock.withLock { $0.observedStyle }
  }

  func clear() {
    lock.withLock { state in
      state.tokens.removeAll()
      state.tokenBytes = 0
      state.highlights.removeAll()
      state.highlightBytes = 0
    }
  }

  func cachedTokens(codeUTF8: Data, language: String) -> [CodeToken]? {
    let key = TokenKey(codeUTF8: codeUTF8, language: language)
    return lock.withLock { state in
      guard var entry = state.tokens[key] else { return nil }
      state.clock &+= 1
      entry.stamp = state.clock
      state.tokens[key] = entry
      return entry.tokens
    }
  }

  func storeTokens(_ tokens: [CodeToken], codeUTF8: Data, language: String) {
    let cost = max(128, codeUTF8.count + tokens.count * 32)
    guard cost <= Self.maximumTokenCacheBytes / 2 else { return }
    let key = TokenKey(codeUTF8: codeUTF8, language: language)
    lock.withLock { state in
      if let existing = state.tokens.removeValue(forKey: key) {
        state.tokenBytes -= existing.cost
      }
      if state.tokenBytes + cost > Self.maximumTokenCacheBytes
        || state.tokens.count >= Self.maximumTokenEntries
      {
        let ordered = state.tokens.map { ($0.key, $0.value.stamp) }.sorted { $0.1 < $1.1 }
        for (oldestKey, _) in ordered {
          guard state.tokenBytes + cost > Self.maximumTokenCacheBytes
            || state.tokens.count >= Self.maximumTokenEntries
          else { break }
          if let removed = state.tokens.removeValue(forKey: oldestKey) {
            state.tokenBytes -= removed.cost
          }
        }
      }
      state.clock &+= 1
      state.tokens[key] = TokenEntry(tokens: tokens, cost: cost, stamp: state.clock)
      state.tokenBytes += cost
    }
  }

  func cachedHighlight(for key: HighlightKey) -> AttributedString? {
    lock.withLock { state in
      guard var entry = state.highlights[key] else { return nil }
      state.clock &+= 1
      entry.stamp = state.clock
      state.highlights[key] = entry
      return entry.attributed
    }
  }

  func storeHighlight(_ attributed: AttributedString, for key: HighlightKey) {
    let cost = max(128, key.codeUTF8.count * 4 + attributed.runs.count * 48)
    guard cost <= Self.maximumHighlightCacheBytes / 2 else { return }
    lock.withLock { state in
      if let existing = state.highlights.removeValue(forKey: key) {
        state.highlightBytes -= existing.cost
      }
      if state.highlightBytes + cost > Self.maximumHighlightCacheBytes
        || state.highlights.count >= Self.maximumHighlightEntries
      {
        let ordered = state.highlights.map { ($0.key, $0.value.stamp) }.sorted { $0.1 < $1.1 }
        for (oldestKey, _) in ordered {
          guard state.highlightBytes + cost > Self.maximumHighlightCacheBytes
            || state.highlights.count >= Self.maximumHighlightEntries
          else { break }
          if let removed = state.highlights.removeValue(forKey: oldestKey) {
            state.highlightBytes -= removed.cost
          }
        }
      }
      state.clock &+= 1
      state.highlights[key] = HighlightEntry(attributed: attributed, cost: cost, stamp: state.clock)
      state.highlightBytes += cost
    }
  }

  /// Builds a highlighted `AttributedString` off the main thread in a single pass:
  /// pre-resolves each `TokenType`'s `AttributeContainer` once, coalesces consecutive
  /// tokens of the same style, and skips unstyled spans already covered by `baseAttributes`.
  static func buildHighlighted(
    code: String,
    tokens: [CodeToken],
    presentationIntent: PresentationIntent?,
    using theme: StructuredText.HighlighterTheme,
    environment: TextEnvironmentValues
  ) -> AttributedString {
    var baseAttributes = AttributeContainer()
    baseAttributes.presentationIntent = presentationIntent
    ForegroundColorProperty(theme.foregroundColor)
      .apply(in: &baseAttributes, environment: environment)

    var result = AttributedString(code, attributes: baseAttributes)
    var resolvedByType: [StructuredText.HighlighterTheme.TokenType: AttributeContainer] = [:]
    resolvedByType.reserveCapacity(min(tokens.count, theme.tokenProperties.count))

    let scalars = result.unicodeScalars
    var cursor = scalars.startIndex
    var pendingStart: AttributedString.Index?
    var pendingType: StructuredText.HighlighterTheme.TokenType?

    func flushPending(upTo end: AttributedString.Index) {
      guard let start = pendingStart, let type = pendingType, start < end else {
        pendingStart = nil
        pendingType = nil
        return
      }
      let attrs: AttributeContainer
      if let existing = resolvedByType[type] {
        attrs = existing
      } else {
        var container = AttributeContainer()
        theme.tokenProperties[type]?.apply(in: &container, environment: environment)
        resolvedByType[type] = container
        attrs = container
      }
      result[start..<end].mergeAttributes(attrs)
      pendingStart = nil
      pendingType = nil
    }

    for token in tokens {
      let scalarCount = token.content.unicodeScalars.count
      guard scalarCount > 0 else { continue }
      let next = scalars.index(cursor, offsetBy: scalarCount)
      if theme.tokenProperties[token.type] != nil {
        if pendingType != token.type {
          flushPending(upTo: cursor)
          pendingStart = cursor
          pendingType = token.type
        }
      } else {
        flushPending(upTo: cursor)
      }
      cursor = next
    }
    flushPending(upTo: cursor)

    return result
  }

  /// Computes and caches the highlighted `AttributedString` off the main thread.
  func highlight(
    code: String,
    codeUTF8: Data,
    language: String?,
    theme: StructuredText.HighlighterTheme,
    environment: TextEnvironmentValues,
    presentationIntent: PresentationIntent?,
    isVisible: Bool
  ) async -> AttributedString? {
    let key = HighlightKey(
      codeUTF8: codeUTF8,
      language: language,
      theme: theme,
      environment: environment,
      presentationIntent: presentationIntent
    )
    if let cached = cachedHighlight(for: key) {
      return cached
    }
    guard
      codeUTF8.count <= CodeTokenizer.maximumCodeBytes,
      !CodeTokenizer.hasLongLine(code)
    else {
      return nil
    }

    let tokens: [CodeToken]
    if let language, CodeTokenizer.supports(language: language), let tokenizer = CodeTokenizer.shared {
      if isVisible {
        CodeTokenizer.beginVisibleRequest()
        defer { CodeTokenizer.endVisibleRequest() }
        tokens = await tokenizer.tokenize(code: code, language: language)
      } else {
        guard !Task.isCancelled, !CodeTokenizer.hasVisibleDemand else { return nil }
        guard let prefetched = await tokenizer.tokenizeForPrefetch(code: code, language: language) else {
          return nil
        }
        tokens = prefetched
      }
    } else {
      tokens = [CodeToken(content: code, type: .plain)]
    }

    guard !Task.isCancelled else { return nil }
    let highlighted = Self.buildHighlighted(
      code: code,
      tokens: tokens,
      presentationIntent: presentationIntent,
      using: theme,
      environment: environment
    )
    storeHighlight(highlighted, for: key)
    return highlighted
  }
}

extension StructuredText {
  /// Clears cached code tokens and highlighted code strings (e.g. on memory warning).
  nonisolated public static func clearCodeHighlightCache() {
    CodeHighlightCache.shared.clear()
  }

  /// Speculatively tokenizes and pre-highlights code blocks inside `document` away from the main
  /// actor so that mounting them hits the synchronous cache on frame 1. Yields immediately if a
  /// visible code block requests tokenization or the calling task is cancelled.
  nonisolated public static func prehighlightCodeBlocks(in document: AttributedString) async {
    guard let tokenizer = CodeTokenizer.shared else { return }
    let observed = CodeHighlightCache.shared.observedStyle

    var currentLeafID: Int?
    var currentLanguage: String?
    var currentStart: AttributedString.Index?
    var currentEnd: AttributedString.Index?
    var blocks: [(AttributedSubstring, String)] = []

    func flushBlock() {
      guard let language = currentLanguage, let start = currentStart, let end = currentEnd, start < end else {
        currentLeafID = nil; currentLanguage = nil; currentStart = nil; currentEnd = nil
        return
      }
      blocks.append((StructuredText.CodeBlock.trimmed(document[start..<end]), language))
      currentLeafID = nil; currentLanguage = nil; currentStart = nil; currentEnd = nil
    }

    for run in document.runs {
      let leaf = run.presentationIntent?.components.first
      if let leaf, case .codeBlock(let hint) = leaf.kind, CodeTokenizer.supports(language: hint), let hint {
        if currentLeafID == leaf.identity {
          currentEnd = run.range.upperBound
        } else {
          flushBlock()
          currentLeafID = leaf.identity
          currentLanguage = hint
          currentStart = run.range.lowerBound
          currentEnd = run.range.upperBound
        }
      } else {
        flushBlock()
      }
    }
    flushBlock()

    for (slice, language) in blocks {
      guard !Task.isCancelled, !CodeTokenizer.hasVisibleDemand else { return }
      let code = String(slice.characters)
      let codeUTF8 = Data(code.utf8)
      guard codeUTF8.count <= CodeTokenizer.maximumCodeBytes, !CodeTokenizer.hasLongLine(code) else {
        continue
      }
      if let observed {
        _ = await CodeHighlightCache.shared.highlight(
          code: code,
          codeUTF8: codeUTF8,
          language: language,
          theme: observed.theme,
          environment: observed.environment,
          presentationIntent: slice.presentationIntent,
          isVisible: false
        )
      } else if CodeHighlightCache.shared.cachedTokens(codeUTF8: codeUTF8, language: language) == nil {
        _ = await tokenizer.tokenizeForPrefetch(code: code, language: language)
      }
    }
  }
}

extension Logger.Textual.Category {
  fileprivate static let codeTokenizer = Self(rawValue: "codeTokenizer")
}
