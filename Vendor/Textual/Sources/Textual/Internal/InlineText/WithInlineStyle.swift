import SwiftUI

// MARK: - Overview
//
// `WithInlineStyle` applies an `InlineStyle` to an `AttributedString` before it reaches the
// rendering pipeline.
//
// The input `AttributedString` is expected to carry inline semantics using standard Foundation
// attributes:
// - `inlinePresentationIntent` identifies spans like code, emphasis, strong, and strikethrough.
// - `link` identifies URLs.
//
// The view reads `InlineStyle` and `TextEnvironmentValues` from the environment, then produces a
// styled copy of the attributed string by merging attributes into each matching span.
//
// Styling is recomputed whenever the input, style, or environment snapshot changes. The styled
// copy is made while the view's body is evaluated, so the text is there for the first layout.

struct WithInlineStyle<Content: View>: View {
  @Environment(\.overflowReadinessTracking) private var overflowReadinessTracking
  @Environment(\.inlineStyle) private var style
  @Environment(\.textEnvironment) private var environment

  @State private var resolved = Resolved()

  private let input: AttributedString
  private let content: (AttributedString) -> Content

  init(
    _ input: AttributedString,
    @ViewBuilder content: @escaping (AttributedString) -> Content
  ) {
    self.input = input
    self.content = content
  }

  var body: some View {
    let readiness = overflowReadinessTracking
      ? OverflowContentReadiness(ready: true) : OverflowContentReadiness()
    content(resolved.output(for: Tuple(input, style, environment)))
      .transformPreference(OverflowContentReadyKey.self) { $0.merge(readiness) }
  }
}

/// The styled copy of the last input, kept so an unchanged input is not styled again.
@MainActor private final class Resolved {
  private var last: (key: Tuple<AttributedString, InlineStyle, TextEnvironmentValues>, output: AttributedString)?

  func output(
    for key: Tuple<AttributedString, InlineStyle, TextEnvironmentValues>
  ) -> AttributedString {
    if let last, last.key == key { return last.output }
    let output = Self.resolve(attributedString: key.values.0, style: key.values.1, in: key.values.2)
    last = (key, output)
    return output
  }

  private static func resolve(
    attributedString: AttributedString,
    style: InlineStyle,
    in environment: TextEnvironmentValues
  ) -> AttributedString {
    var output = attributedString

    for run in attributedString.runs {
      var attributes = AttributeContainer()
      var hasStyle = false

      if let intent = run.inlinePresentationIntent {
        if intent.contains(.code) {
          style.code.apply(in: &attributes, environment: environment)
          hasStyle = true
        }

        if intent.contains(.emphasized) {
          style.emphasis.apply(in: &attributes, environment: environment)
          hasStyle = true
        }

        if intent.contains(.stronglyEmphasized) {
          style.strong.apply(in: &attributes, environment: environment)
          hasStyle = true
        }

        if intent.contains(.strikethrough) {
          style.strikethrough.apply(in: &attributes, environment: environment)
          hasStyle = true
        }
      }

      // A revealed match keeps its own colours, so it stays readable over its highlight.
      if run.link != nil, run.attributes[TextualNavigationTarget.self] == nil {
        style.link.apply(in: &attributes, environment: environment)
        hasStyle = true
      }

      if hasStyle {
        output[run.range].mergeAttributes(attributes, mergePolicy: .keepNew)
      }
    }

    return output
  }
}
