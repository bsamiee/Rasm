internal import Algorithms
internal import AppKit
internal import Appearance
internal import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

private struct MarkdownNode: Identifiable {
    let id: Int?
    let kind: PresentationIntent.Kind?
    let isCompleted: Bool?
    let text: AttributedString
    let children: [Self]

    static func parse(_ source: String) -> [Self] {
        let text = (try? AttributedString(markdown: source, options: .init(failurePolicy: .returnPartiallyParsedIfPossible))) ?? AttributedString(source)
        return nodes(text.runs[\.presentationIntent].map { intent, range in (path: (intent?.components ?? [])[...], text: text[range]) })
    }

    private static func nodes(_ runs: [(path: ArraySlice<PresentationIntent.IntentType>, text: AttributedSubstring)]) -> [Self] {
        runs.chunked(on: { run in run.path.last }).map { intent, runs in
            var runs = runs.map { run in (path: run.path.dropLast(), text: run.text) }
            let opening = runs[0].text
            let isCompleted: Bool? =
                switch (intent?.kind, runs[0].path.last?.kind, String(opening.characters.prefix(4))) {
                case (.listItem, .paragraph, "[x] "), (.listItem, .paragraph, "[X] "): true
                case (.listItem, .paragraph, "[ ] "): false
                default: nil
                }
            runs[0].text = opening[opening.characters.index(opening.startIndex, offsetBy: isCompleted == nil ? 0 : 4)...]
            let (own, nested) = runs.partitioned { run in !run.path.isEmpty }
            let text = own.reduce(into: AttributedString()) { text, run in
                text.append(run.text)
                text.presentationIntent = nil
            }
            return Self(id: intent?.identity, kind: intent?.kind, isCompleted: isCompleted, text: text, children: nodes(nested))
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor private final class MarkdownCache {
    private var parsed: (source: String, nodes: [MarkdownNode]) = ("", [])

    func nodes(for source: String) -> [MarkdownNode] {
        parsed = parsed.source == source ? parsed : (source, MarkdownNode.parse(source))
        return parsed.nodes
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MarkdownView: View {
    private let source: String
    private let highlight: (String?, String) -> CodeSyntaxSnapshot?

    @Environment(\.theme) private var theme
    @Environment(\.syntaxTheme) private var syntaxTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var cache = MarkdownCache()

    public init(_ source: String, highlight: @escaping (String?, String) -> CodeSyntaxSnapshot? = { _, _ in nil }) {
        self.source = source
        self.highlight = highlight
    }

    public var body: some View {
        MarkdownNodesView(
            nodes: cache.nodes(for: source), spacing: theme.spacing.sm, syntax: syntaxTheme.resolved(palette: theme.colors, colorScheme: colorScheme, contrast: contrast), highlight: highlight
        ).font(theme.typography.body).foregroundStyle(theme.colors.primary).textSelection(.enabled)
    }
}

private struct MarkdownNodesView: View {
    let nodes: [MarkdownNode]
    let spacing: CGFloat
    let syntax: ResolvedSyntaxTheme
    let highlight: (String?, String) -> CodeSyntaxSnapshot?

    @Environment(\.theme) private var theme

    var body: some View { VStack(alignment: .leading, spacing: spacing) { ForEach(nodes) { node in content(node) } } }

    @ContentBuilder private func content(_ node: MarkdownNode) -> some View {
        switch node.kind {
        case .header(let level):
            Text(node.text).font(theme.typography.font(for: [Typography.Role.title, .title2, .title3, .headline][min(level, 4) - 1])).padding(.top, level <= 2 ? theme.spacing.sm : theme.spacing.xs)

        case .codeBlock(let language):
            let code = String(node.text.characters.dropLast(node.text.characters.last == "\n" ? 1 : 0))
            MarkdownCodeBlockView(language: language, code: code, syntax: syntax, snapshot: highlight(language, code))

        case .blockQuote:
            HStack(alignment: .top, spacing: theme.spacing.sm) {
                Capsule().fill(theme.colors.accent).frame(width: 3)
                Self(nodes: node.children, spacing: theme.spacing.xs, syntax: syntax, highlight: highlight).foregroundStyle(theme.colors.secondary)
            }.padding(.vertical, theme.spacing.xxs)

        case .orderedList, .unorderedList:
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                ForEach(node.children) { item in
                    HStack(alignment: .firstTextBaseline, spacing: theme.spacing.xs) {
                        Group {
                            switch (item.isCompleted, node.kind, item.kind) {
                            case (let isCompleted?, _, _):
                                Image(systemName: isCompleted ? "checkmark.square.fill" : "square").foregroundStyle(isCompleted ? theme.colors.accent : theme.colors.secondary).accessibilityHidden(
                                    true)
                            case (nil, .orderedList, .listItem(let ordinal)): Text(verbatim: "\(ordinal).").monospacedDigit()
                            default: Text(verbatim: "•")
                            }
                        }.font(theme.typography.callout).foregroundStyle(theme.colors.secondary)
                        Self(nodes: item.children, spacing: theme.spacing.xxs, syntax: syntax, highlight: highlight)
                    }
                }
            }.padding(.leading, theme.spacing.sm)

        case .thematicBreak: Divider()

        case .table(let columns):
            Grid(alignment: .leading, horizontalSpacing: theme.spacing.md, verticalSpacing: theme.spacing.xs) {
                GridRow { cells(of: node.children.first { row in row.kind == .tableHeaderRow }, count: columns.count).font(theme.typography.headline) }
                Divider()
                ForEach(node.children.filter { row in row.kind != .tableHeaderRow }) { row in GridRow { cells(of: row, count: columns.count) } }
            }.padding(theme.spacing.sm).surface(.opaque(.surface), in: theme.radii.concentricShape(tier: .control))

        default: Text(node.text)
        }
    }

    private func cells(of row: MarkdownNode?, count: Int) -> some View {
        ForEach(0..<count, id: \.self) { column in Text(row?.children.first { cell in cell.kind == .tableCell(columnIndex: column) }?.text ?? AttributedString()) }
    }
}

private struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String
    let syntax: ResolvedSyntaxTheme
    let snapshot: CodeSyntaxSnapshot?

    @Environment(\.theme) private var theme

    var body: some View {
        let shape = theme.radii.concentricShape(tier: .control)
        let spans = snapshot.flatMap { snapshot in snapshot.matches(code) ? snapshot.renderingSpans : nil } ?? []
        let text = spans.reduce(into: AttributedString(code)) { text, span in Range(span.range, in: text).map { range in text[range].foregroundColor = syntax[span.role].swiftUIColor } }

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                language.map { language in Text(verbatim: language).font(theme.typography.caption2).foregroundStyle(theme.colors.secondary) }
                Spacer(minLength: 0)
                CopyFeedbackButton(Text("Copy code", bundle: .module)) {
                    NSPasteboard.general.clearContents()
                    return NSPasteboard.general.setString(code, forType: .string)
                }
            }

            ScrollView(.horizontal) { Text(text).font(theme.typography.code).foregroundStyle(syntax[.plain].swiftUIColor).frame(maxWidth: .infinity, alignment: .leading) }
        }.padding(theme.spacing.sm).background(syntax.canvas.swiftUIColor, in: shape).hairlineBorder(theme.colors.borderSubtle, in: shape)
    }
}
