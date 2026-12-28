import SwiftUI
import Textual

/// How rendered Markdown looks in the reader: restrained headings, roomier prose, and quotes and
/// code that sit on the page without boxes around them.
struct ReaderMarkdownStyle: StructuredText.Style {
    /// Shared typography constants used by both SwiftUI styles and the native CoreText prose renderer.
    static let proseMetrics = StructuredText.ProseStyle()

    let inlineStyle: InlineStyle = .default
    let headingStyle = ReaderHeadingStyle()
    let paragraphStyle = ReaderParagraphStyle()
    let blockQuoteStyle = ReaderBlockQuoteStyle()
    let codeBlockStyle = ReaderCodeBlockStyle()
    let listItemStyle: StructuredText.DefaultListItemStyle = .default
    let unorderedListMarker: StructuredText.SymbolListMarker = .disc
    let orderedListMarker: StructuredText.DecimalListMarker = .decimal
    let tableStyle: StructuredText.DefaultTableStyle = .default
    let tableCellStyle: StructuredText.DefaultTableCellStyle = .default
    let thematicBreakStyle: StructuredText.DividerThematicBreakStyle = .divider
    let proseStyle: StructuredText.ProseStyle? = Self.proseMetrics
}

extension StructuredText.Style where Self == ReaderMarkdownStyle {
    static var reader: Self { .init() }
}

struct ReaderHeadingStyle: StructuredText.HeadingStyle {
    private static let fontScales = ReaderMarkdownStyle.proseMetrics.headingFontScales
    func makeBody(configuration: Configuration) -> some View {
        let level = min(configuration.headingLevel, 6)
        let metrics = ReaderMarkdownStyle.proseMetrics
        configuration.label
            .textual.fontScale(Self.fontScales[level - 1])
            .textual.lineSpacing(.fontScaled(metrics.headingLineSpacing))
            .textual.blockSpacing(.fontScaled(
                top: level == 1 ? metrics.headingTopSpacingLevel1 : metrics.headingTopSpacingOther,
                bottom: metrics.headingBottomSpacing
            ))
            .fontWeight(level <= metrics.headingBoldMaxLevel ? .bold : .semibold)
    }
}

struct ReaderParagraphStyle: StructuredText.ParagraphStyle {
    func makeBody(configuration: Configuration) -> some View {
        let metrics = ReaderMarkdownStyle.proseMetrics
        configuration.label
            .textual.lineSpacing(.fontScaled(metrics.paragraphLineSpacing))
            .textual.blockSpacing(.fontScaled(top: metrics.paragraphTopSpacing))
    }
}

struct ReaderBlockQuoteStyle: StructuredText.BlockQuoteStyle {
    func makeBody(configuration: Configuration) -> some View {
        let metrics = ReaderMarkdownStyle.proseMetrics
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(.secondary)
            .textual.lineSpacing(.fontScaled(metrics.blockQuoteLineSpacing))
            .padding(.leading, metrics.blockQuoteLeadingPadding)
            .overlay(alignment: .leading) {
                Capsule().fill(.quaternary).frame(width: metrics.blockQuoteBarWidth)
            }
    }
}

struct ReaderCodeBlockStyle: StructuredText.CodeBlockStyle {
    func makeBody(configuration: Configuration) -> some View {
        Overflow {
            configuration.label
                .textual.lineSpacing(.fontScaled(0.35))
                .textual.fontScale(0.86)
                .fixedSize(horizontal: false, vertical: true)
                .monospaced()
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
        }
        .background(.fill.quaternary)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .textual.blockSpacing(.fontScaled(top: 0.9, bottom: 0))
    }
}
