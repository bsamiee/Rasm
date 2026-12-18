internal import Algorithms
internal import AppKit
private import Containers
internal import Foundation
public import SwiftUI
private import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

private struct MarkdownNode: Identifiable, Sendable {
    enum ID: Hashable, Sendable {
        case intent(Int)
        case text(Int)
    }

    private static let cache = Mutex(BoundedCache<String, [Self]>(capacity: 32))

    let id: ID
    let kind: PresentationIntent.Kind?
    let isCompleted: Bool?
    let text: AttributedString
    let children: [Self]

    static func cached(_ source: String) -> [Self]? { cache.withLock { store in store.touch(source) } }

    @concurrent static func parse(_ source: String) async -> [Self] {
        switch cached(source) {
        case let hit?: return hit
        case nil:
            let text: AttributedString =
                switch Result(catching: { try AttributedString(markdown: source, options: .init(failurePolicy: .returnPartiallyParsedIfPossible)) }) {
                case .success(let parsed): parsed
                case .failure: AttributedString(source)
                }
            let parsed = nodes(text.runs[\.presentationIntent].map { intent, range in (path: (intent?.components ?? [])[...], text: text[range]) })
            cache.withLock { store in store[source] = parsed }
            return parsed
        }
    }

    private static func nodes(_ runs: [(path: ArraySlice<PresentationIntent.IntentType>, text: AttributedSubstring)]) -> [Self] {
        runs.chunked(on: { run in run.path.last }).enumerated().map { offset, group in
            let (intent, groupRuns) = group
            var runs = groupRuns.map { run in (path: run.path.dropLast(), text: run.text) }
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
            let id = intent.map { ID.intent($0.identity) } ?? .text(offset)
            return Self(id: id, kind: intent?.kind, isCompleted: isCompleted, text: text, children: nodes(nested))
        }
    }
}

@MainActor private final class MarkdownCodeBlockCache {
    struct Key: Equatable {
        let language: String?
        let code: String
        let syntax: ResolvedSyntaxTheme
    }

    private var cached: (key: Key, text: AttributedString)?

    func text(language: String?, code: String, syntax: ResolvedSyntaxTheme, highlight: (String?, String) -> CodeSyntaxSnapshot?) -> AttributedString {
        let key = Key(language: language, code: code, syntax: syntax)
        switch cached {
        case let hit? where hit.key == key: return hit.text
        default:
            let snapshot = highlight(language, code)
            let spans = snapshot.flatMap { snapshot in snapshot.matches(code) ? snapshot.renderingSpans : nil } ?? []
            let rendered = spans.reduce(into: AttributedString(code)) { text, span in
                switch Range(span.range, in: text) {
                case let range?: text[range].foregroundColor = syntax[span.role].swiftUIColor
                case nil: break
                }
            }
            cached = (key, rendered)
            return rendered
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MarkdownView: View {
    private let source: String
    private let highlight: (String?, String) -> CodeSyntaxSnapshot?

    @Environment(\.theme) private var theme
    @Environment(\.syntaxTheme) private var syntaxTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @State private var nodes: [MarkdownNode] = []
    @State private var renderedSource: String?

    public init(_ source: String, highlight: @escaping (String?, String) -> CodeSyntaxSnapshot? = { _, _ in nil }) {
        self.source = source
        self.highlight = highlight
    }

    public var body: some View {
        let activeNodes = renderedSource == source ? nodes : (MarkdownNode.cached(source) ?? nodes)
        MarkdownNodesView(nodes: activeNodes, spacing: theme.spacing.sm, syntax: syntaxTheme.resolved(palette: theme.colors, colorScheme: colorScheme, contrast: contrast), highlight: highlight)
            .font(theme.typography.body).foregroundStyle(theme.colors.primary).textSelection(.enabled).task(id: EditorDocument.Content.source(source)) {
                let parsed = await MarkdownNode.parse(source)
                switch Task.isCancelled ? nil : parsed {
                case let current?:
                    nodes = current
                    renderedSource = source
                case nil: break
                }
            }
    }
}

private struct MarkdownNodesView: View {
    let nodes: [MarkdownNode]
    let spacing: CGFloat
    let syntax: ResolvedSyntaxTheme
    let highlight: (String?, String) -> CodeSyntaxSnapshot?

    @Environment(\.theme) private var theme
    @Environment(\.editorMetrics) private var metrics

    var body: some View { LazyVStack(alignment: .leading, spacing: spacing) { ForEach(nodes) { node in content(node) } } }

    @ContentBuilder private func content(_ node: MarkdownNode) -> some View {
        switch node.kind {
        case .header(let level):
            Text(node.text).font(theme.typography.font(for: [Typography.Role.title, .title2, .title3, .headline][min(level, 4) - 1])).padding(.top, level <= 2 ? theme.spacing.sm : theme.spacing.xs)

        case .codeBlock(let language):
            let code = String(node.text.characters.dropLast(node.text.characters.last == "\n" ? 1 : 0))
            MarkdownCodeBlockView(language: language, code: code, syntax: syntax, highlight: highlight)

        case .blockQuote:
            HStack(alignment: .top, spacing: theme.spacing.sm) {
                Capsule().fill(theme.colors.accent).frame(width: metrics.blockquoteBarWidth)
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
            }.padding(theme.spacing.sm).surface(.opaque(.surface), in: theme.surfaceShape(.control))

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
    let highlight: (String?, String) -> CodeSyntaxSnapshot?

    @Environment(\.theme) private var theme
    @State private var cache = MarkdownCodeBlockCache()

    var body: some View {
        let shape = theme.surfaceShape(.control)
        let text = cache.text(language: language, code: code, syntax: syntax, highlight: highlight)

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
