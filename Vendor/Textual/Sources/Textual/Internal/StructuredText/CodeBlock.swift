import SwiftUI

extension StructuredText {
  struct CodeBlock: View {
    @Environment(\.highlighterTheme) private var highlighterTheme
    @Environment(\.codeBlockStyle) private var codeBlockStyle

    private let content: AttributedSubstring
    private let languageHint: String?

    init(_ content: AttributedSubstring, languageHint: String?) {
      self.content = Self.trimmed(content)
      self.languageHint = languageHint
    }

    nonisolated static func trimmed(_ content: AttributedSubstring) -> AttributedSubstring {
      if let last = content.characters.indices.last, content.characters[last] == "\n" {
        return content[..<last]
      }
      return content
    }

    var body: some View {
      let configuration = CodeBlockStyleConfiguration(
        label: .init(
          HighlightedTextFragment(
            content,
            languageHint: languageHint,
            theme: highlighterTheme
          )
        ),
        indentationLevel: indentationLevel,
        languageHint: languageHint,
        codeBlock: .init(content),
        highlighterTheme: highlighterTheme
      )
      let resolvedStyle = codeBlockStyle.resolve(configuration: configuration)

      AnyView(
        resolvedStyle
          .environment(\.overflowContentRevision, AttributedString(content))
          .environment(\.overflowIsCodeBlock, true)
      )
    }

    private var indentationLevel: Int {
      content.presentationIntent?.indentationLevel ?? 0
    }
  }
}
