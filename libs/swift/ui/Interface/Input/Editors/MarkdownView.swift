internal import Algorithms
internal import AppKit
internal import Appearance
internal import Combine
public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct MarkdownListItem: Equatable, Hashable, Sendable {
    public let text: AttributedString
    public let isCompleted: Bool?

    public init(text: AttributedString, isCompleted: Bool? = nil) {
        self.text = text
        self.isCompleted = isCompleted
    }
}

public enum MarkdownBlock: Equatable, Hashable, Sendable {
    case heading(level: Int, text: AttributedString)
    case paragraph(AttributedString)
    case codeBlock(language: String?, code: String)
    case blockquote([Self])
    case list(ordered: Bool, items: [MarkdownListItem])
    case thematicBreak
    case table(headers: [AttributedString], rows: [[AttributedString]])
}

public struct MarkdownDocument: Equatable, Hashable, Sendable {
    // --- [STATE]

    public let source: String
    public let blocks: [MarkdownBlock]

    public init(source: String) {
        self.source = source
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        blocks =
            switch Result(catching: { try AttributedString(markdown: source, options: options) }) {
                case .success(let parsed):
                    Self.parseBlocks(
                        parsed.runs.map { run in
                            (text: AttributedString(parsed[run.range]), path: Array(run.presentationIntent?.components.reversed() ?? []))
                        }[...],
                        depth: 0,
                    )
                case .failure: [.paragraph(AttributedString(source))]
            }
    }

    // --- [PARSING]

    private static func parseBlocks(_ runs: ArraySlice<(text: AttributedString, path: [PresentationIntent.IntentType])>, depth: Int) -> [MarkdownBlock] {
        runs.chunked(on: { run in run.path.dropFirst(depth).first?.identity }).map { _, group in
            switch group.first?.path.dropFirst(depth).first?.kind {
                case .header(let level): .heading(level: level, text: inlineText(group))
                case .codeBlock(let language):
                    codeBlock(language: language, runs: group)
                case .blockQuote: .blockquote(parseBlocks(group, depth: depth + 1))
                case .orderedList: .list(ordered: true, items: listItems(group, depth: depth + 1))
                case .unorderedList: .list(ordered: false, items: listItems(group, depth: depth + 1))
                case .thematicBreak: .thematicBreak
                case .table(let columns):
                    table(group, columns: columns.count, depth: depth + 1)
                case .paragraph, .listItem, .tableHeaderRow, .tableRow, .tableCell, nil:
                    .paragraph(inlineText(group))
                @unknown default: .paragraph(inlineText(group))
            }
        }
    }

    private static func codeBlock(language: String?, runs: ArraySlice<(text: AttributedString, path: [PresentationIntent.IntentType])>) -> MarkdownBlock {
        let code = String(inlineText(runs).characters)
        return .codeBlock(language: language, code: code.hasSuffix("\n") ? String(code.dropLast()) : code)
    }

    private static func inlineText(_ runs: ArraySlice<(text: AttributedString, path: [PresentationIntent.IntentType])>) -> AttributedString {
        var text = runs.reduce(into: AttributedString()) { text, run in text.append(run.text) }
        text.presentationIntent = nil
        return text
    }

    private static func listItems(_ runs: ArraySlice<(text: AttributedString, path: [PresentationIntent.IntentType])>, depth: Int) -> [MarkdownListItem] {
        runs.chunked(on: { run in run.path.dropFirst(depth).first?.identity }).map { _, group in
            let paragraphs = group.chunked(on: { run in run.path.dropFirst(depth + 1).first?.identity }).map { _, paragraph in inlineText(paragraph) }
            let text = paragraphs.reduce(into: AttributedString()) { content, paragraph in
                if !content.characters.isEmpty { content.append(AttributedString("\n")) }
                content.append(paragraph)
            }
            let completed: Bool? =
                switch String(text.characters.prefix(4)) {
                    case "[x] ", "[X] ": true
                    case "[ ] ": false
                    default: nil
                }
            let content = completed == nil ? text : AttributedString(text[text.characters.index(text.startIndex, offsetBy: 4)...])
            return MarkdownListItem(text: content, isCompleted: completed)
        }
    }

    private static func table(_ runs: ArraySlice<(text: AttributedString, path: [PresentationIntent.IntentType])>, columns: Int, depth: Int) -> MarkdownBlock {
        let rows = runs.chunked(on: { run in run.path.dropFirst(depth).first?.identity }).compactMap { _, row -> (isHeader: Bool, cells: [AttributedString])? in
            let isHeader: Bool
            switch row.first?.path.dropFirst(depth).first?.kind {
                case .tableHeaderRow: isHeader = true
                case .tableRow: isHeader = false
                default: return nil
            }
            let fields = Dictionary(
                uniqueKeysWithValues: row.chunked(on: { run in run.path.dropFirst(depth + 1).first?.identity }).compactMap { _, cell -> (Int, AttributedString)? in
                    guard case .tableCell(let column)? = cell.first?.path.dropFirst(depth + 1).first?.kind else { return nil }
                    return (column, inlineText(cell))
                }
            )
            return (isHeader, (0..<columns).map { fields[$0] ?? AttributedString() })
        }
        let (body, headers) = rows.partitioned(by: \.isHeader)
        return .table(headers: headers.first?.cells ?? Array(repeating: AttributedString(), count: columns), rows: body.map(\.cells))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
private final class MarkdownCache: ObservableObject {
    @Published private(set) var document: MarkdownDocument

    init(source: String) {
        document = MarkdownDocument(source: source)
    }

    func update(_ source: String) {
        if document.source != source {
            document = MarkdownDocument(source: source)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MarkdownView: View {
    private let source: String
    private let highlight: ((String?, String) -> CodeSyntaxSnapshot?)?

    @Environment(\.theme) private var theme
    @Environment(\.syntaxTheme) private var syntaxTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @StateObject private var cache: MarkdownCache

    public init(_ source: String, highlight: ((String?, String) -> CodeSyntaxSnapshot?)? = nil) {
        self.source = source
        self.highlight = highlight
        _cache = StateObject(wrappedValue: MarkdownCache(source: source))
    }

    public var body: some View {
        let resolvedSyntax = syntaxTheme.resolved(palette: theme.colors, colorScheme: colorScheme, contrast: contrast)
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            MarkdownBlocksView(blocks: cache.document.blocks, resolvedSyntax: resolvedSyntax, highlight: highlight)
        }
        .textSelection(.enabled)
        .onChange(of: source) { _, updated in
            cache.update(updated)
        }
    }
}

private struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]
    let resolvedSyntax: ResolvedSyntaxTheme
    let highlight: ((String?, String) -> CodeSyntaxSnapshot?)?

    @Environment(\.theme) private var theme

    var body: some View {
        ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
            blockView(block)
        }
    }

    @ContentBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
            case .heading(let level, let text):
                Text(text)
                    .font(headingFont(for: level))
                    .foregroundStyle(theme.colors.primary)
                    .padding(.top, level <= 2 ? theme.spacing.sm : theme.spacing.xs)

            case .paragraph(let text):
                Text(text)
                    .font(theme.typography.body)
                    .foregroundStyle(theme.colors.primary)

            case .codeBlock(let language, let code):
                MarkdownCodeBlockView(language: language, code: code, resolvedSyntax: resolvedSyntax, snapshot: highlight?(language, code))

            case .blockquote(let inner):
                HStack(alignment: .top, spacing: theme.spacing.sm) {
                    Capsule()
                        .fill(theme.colors.accent)
                        .frame(width: 3)
                    VStack(alignment: .leading, spacing: theme.spacing.xs) {
                        Self(blocks: inner, resolvedSyntax: resolvedSyntax, highlight: highlight)
                    }
                    .foregroundStyle(theme.colors.secondary)
                }
                .padding(.vertical, theme.spacing.xxs)

            case .list(let ordered, let items):
                VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                    ForEach(Array(items.enumerated()), id: \.offset) { offset, item in
                        HStack(alignment: .firstTextBaseline, spacing: theme.spacing.xs) {
                            listMarker(ordered: ordered, index: offset + 1, isCompleted: item.isCompleted)
                            Text(item.text)
                                .font(theme.typography.body)
                                .foregroundStyle(theme.colors.primary)
                        }
                    }
                }
                .padding(.leading, theme.spacing.sm)

            case .thematicBreak:
                Divider()

            case .table(let headers, let rows):
                let tableShape = theme.radii.concentricShape(tier: .control)
                Grid(alignment: .leading, horizontalSpacing: theme.spacing.md, verticalSpacing: theme.spacing.xs) {
                    GridRow {
                        ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                            Text(header)
                                .font(theme.typography.headline)
                                .foregroundStyle(theme.colors.primary)
                        }
                    }
                    Divider()
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(cell)
                                    .font(theme.typography.body)
                                    .foregroundStyle(theme.colors.primary)
                            }
                        }
                    }
                }
                .padding(theme.spacing.sm)
                .surface(.opaque(.surface), in: tableShape)
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
            case 1: theme.typography.title
            case 2: theme.typography.title2
            case 3: theme.typography.title3
            default: theme.typography.headline
        }
    }

    @ContentBuilder
    private func listMarker(ordered: Bool, index: Int, isCompleted: Bool?) -> some View {
        switch (isCompleted, ordered) {
            case (let completed?, _):
                Image(systemName: completed ? "checkmark.square.fill" : "square")
                    .font(theme.typography.callout)
                    .foregroundStyle(completed ? theme.colors.accent : theme.colors.secondary)
                    .accessibilityHidden(true)
            case (nil, true):
                Text(verbatim: "\(index).")
                    .font(theme.typography.callout)
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.secondary)
            case (nil, false):
                Text(verbatim: "•")
                    .font(theme.typography.callout)
                    .foregroundStyle(theme.colors.secondary)
        }
    }
}

private struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String
    let resolvedSyntax: ResolvedSyntaxTheme

    @Environment(\.theme) private var theme
    let snapshot: CodeSyntaxSnapshot?

    var body: some View {
        let shape = theme.radii.concentricShape(tier: .control)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                if let language {
                    Text(verbatim: language)
                        .font(theme.typography.caption2)
                        .foregroundStyle(theme.colors.secondary)
                }
                Spacer(minLength: 0)
                CopyFeedbackButton(Text("Copy code", bundle: .module)) {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    return pasteboard.setString(code, forType: .string)
                }
            }

            ScrollView(.horizontal) {
                Text(highlightedCode)
                    .font(theme.typography.code)
                    .foregroundStyle(resolvedSyntax[.plain].swiftUIColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(theme.spacing.sm)
        .background(shape.fill(resolvedSyntax.canvas.swiftUIColor))
        .hairlineBorder(theme.colors.borderSubtle, in: shape)
    }

    private var highlightedCode: AttributedString {
        var text = AttributedString(code)
        text.foregroundColor = resolvedSyntax[.plain].swiftUIColor
        guard let snapshot, snapshot.source.utf16.elementsEqual(code.utf16) else { return text }
        for span in snapshot.renderingSpans {
            guard let range = Range(span.range, in: code),
                let lower = AttributedString.Index(range.lowerBound, within: text),
                let upper = AttributedString.Index(range.upperBound, within: text)
            else { continue }
            text[lower..<upper].foregroundColor = resolvedSyntax[span.role].swiftUIColor
        }
        return text
    }
}
