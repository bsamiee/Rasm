internal import AppKit
internal import Appearance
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
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map { line in String(line) }
        blocks = Self.parseBlocks(lines: lines)
    }

    // --- [PARSING]

    private static func parseBlocks(lines: [String]) -> [MarkdownBlock] {
        Array(
            sequence(state: 0) { index -> MarkdownBlock? in
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    index += 1
                }
                guard index < lines.count else { return nil }
                let line = lines[index]
                let trimmed = line.trimmingCharacters(in: .whitespaces)

                if trimmed.hasPrefix("```") {
                    let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    index += 1
                    let start = index
                    while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        index += 1
                    }
                    let code = lines[start..<index].joined(separator: "\n")
                    if index < lines.count { index += 1 }
                    return .codeBlock(language: language.isEmpty ? nil : language, code: code)
                }

                if isThematicBreak(trimmed) {
                    index += 1
                    return .thematicBreak
                }

                if let heading = parseHeading(trimmed) {
                    index += 1
                    return heading
                }

                if trimmed.hasPrefix(">") {
                    let start = index
                    while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                        index += 1
                    }
                    let inner = lines[start..<index].map { raw -> String in
                        let stripped = raw.trimmingCharacters(in: .whitespaces).dropFirst()
                        return stripped.hasPrefix(" ") ? String(stripped.dropFirst()) : String(stripped)
                    }
                    return .blockquote(parseBlocks(lines: inner))
                }

                if index + 1 < lines.count, isTableRow(trimmed), isTableSeparator(lines[index + 1]) {
                    let headers = splitTableCells(trimmed).map(parseInline)
                    index += 2
                    let start = index
                    while index < lines.count, isTableRow(lines[index].trimmingCharacters(in: .whitespaces)) {
                        index += 1
                    }
                    let rows = lines[start..<index].map { row in splitTableCells(row).map(parseInline) }
                    return .table(headers: headers, rows: rows)
                }

                if let firstItem = parseListItem(trimmed) {
                    let ordered = firstItem.ordered
                    let start = index
                    while index < lines.count, let candidate = parseListItem(lines[index].trimmingCharacters(in: .whitespaces)), candidate.ordered == ordered {
                        index += 1
                    }
                    let items = lines[start..<index].compactMap { raw in parseListItem(raw.trimmingCharacters(in: .whitespaces))?.item }
                    return .list(ordered: ordered, items: items)
                }

                let start = index
                while index < lines.count {
                    let next = lines[index].trimmingCharacters(in: .whitespaces)
                    if next.isEmpty || next.hasPrefix("```") || next.hasPrefix(">") || parseHeading(next) != nil || parseListItem(next) != nil || isThematicBreak(next) {
                        break
                    }
                    index += 1
                }
                let paragraphText = lines[start..<max(start + 1, index)].joined(separator: " ")
                if index == start { index += 1 }
                return .paragraph(parseInline(paragraphText))
            }
        )
    }

    private static func parseHeading(_ line: String) -> MarkdownBlock? {
        let hashes = line.prefix { char in char == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let remainder = line.dropFirst(hashes.count)
        guard remainder.first == " " else { return nil }
        return .heading(level: hashes.count, text: parseInline(String(remainder.dropFirst())))
    }

    private static func isThematicBreak(_ line: String) -> Bool {
        let stripped = line.filter { char in !char.isWhitespace }
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else { return false }
        return stripped.allSatisfy { char in char == first }
    }

    private static func parseListItem(_ line: String) -> (ordered: Bool, item: MarkdownListItem)? {
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
            let body = String(line.dropFirst(2))
            let task: (completed: Bool?, text: String) =
                switch body.prefix(4) {
                    case "[x] ", "[X] ": (true, String(body.dropFirst(4)))
                    case "[ ] ": (false, String(body.dropFirst(4)))
                    default: (nil, body)
                }
            return (false, MarkdownListItem(text: parseInline(task.text), isCompleted: task.completed))
        }
        let digits = line.prefix(while: \.isNumber)
        guard !digits.isEmpty else { return nil }
        let afterDigits = line.dropFirst(digits.count)
        guard afterDigits.hasPrefix(". ") else { return nil }
        return (true, MarkdownListItem(text: parseInline(String(afterDigits.dropFirst(2)))))
    }

    private static func isTableRow(_ line: String) -> Bool {
        line.contains("|") && line.trimmingCharacters(in: .whitespaces).count >= 2
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let cells = splitTableCells(line)
        return !cells.isEmpty
            && cells.allSatisfy { cell in
                let trimmed = cell.trimmingCharacters(in: .whitespaces)
                return trimmed.count >= 3 && trimmed.allSatisfy { char in char == "-" || char == ":" }
            }
    }

    private static func splitTableCells(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        return trimmed.split(separator: "|", omittingEmptySubsequences: false).map { cell in
            cell.trimmingCharacters(in: .whitespaces)
        }
    }

    private static func parseInline(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return switch Result(catching: { try AttributedString(markdown: source, options: options) }) {
            case .success(let parsed): parsed
            case .failure: AttributedString(source)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MarkdownView: View {
    private let source: String

    @Environment(\.theme) private var theme
    @Environment(\.syntaxTheme) private var syntaxTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var cachedDocument: MarkdownDocument

    public init(_ source: String) {
        self.source = source
        _cachedDocument = State(initialValue: MarkdownDocument(source: source))
    }

    public var body: some View {
        let resolvedSyntax = syntaxTheme.resolved(palette: theme.colors, colorScheme: colorScheme, contrast: contrast)
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            MarkdownBlocksView(blocks: cachedDocument.blocks, resolvedSyntax: resolvedSyntax)
        }
        .textSelection(.enabled)
        .onChange(of: source) { _, updated in
            if cachedDocument.source != updated {
                cachedDocument = MarkdownDocument(source: updated)
            }
        }
    }
}

private struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]
    let resolvedSyntax: ResolvedSyntaxTheme

    @Environment(\.theme) private var theme

    var body: some View {
        ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
            blockView(block)
        }
    }

    @ViewBuilder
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
                MarkdownCodeBlockView(language: language, code: code, resolvedSyntax: resolvedSyntax)

            case .blockquote(let inner):
                HStack(alignment: .top, spacing: theme.spacing.sm) {
                    Capsule()
                        .fill(theme.colors.accent)
                        .frame(width: 3)
                    VStack(alignment: .leading, spacing: theme.spacing.xs) {
                        Self(blocks: inner, resolvedSyntax: resolvedSyntax)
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

    @ViewBuilder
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
    @State private var copied = false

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
                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(code, forType: .string)
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(theme.typography.caption)
                        .foregroundStyle(theme.colors.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(copied ? "Copied" : "Copy code", bundle: .module))
                .task(id: copied) {
                    guard copied else { return }
                    do {
                        try await Task.sleep(for: .seconds(2))
                    } catch {
                        return
                    }
                    copied = false
                }
            }

            ScrollView(.horizontal) {
                Text(verbatim: code)
                    .font(theme.typography.code)
                    .foregroundStyle(resolvedSyntax[.plain].swiftUIColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(theme.spacing.sm)
        .background(shape.fill(resolvedSyntax.canvas.swiftUIColor))
        .hairlineBorder(theme.colors.borderSubtle, in: shape)
    }
}
