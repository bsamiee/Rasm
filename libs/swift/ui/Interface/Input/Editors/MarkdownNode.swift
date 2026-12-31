internal import Algorithms
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct MarkdownNode: Identifiable, Sendable {
    enum ID: Hashable, Sendable {
        case intent(Int)
        case text(Int)
    }

    static let empty = Self(id: .text(0), kind: nil, task: nil, text: AttributedString(), picture: nil, children: [])
    private nonisolated(unsafe) static let lineBreak = #/(?i)<br\s*/?>/#

    let id: ID
    let kind: PresentationIntent.Kind?
    let task: (isCompleted: Bool, box: Int?)?
    let text: AttributedString
    let picture: URL?
    let children: [Self]

    static func parse(_ source: String, baseURL: URL?, depthLimit: Int = 32) -> [Self] {
        let depthLimit = max(1, depthLimit)
        let text = AttributedString.markdown(source, baseURL: baseURL)
        let runs = text.runs[\.presentationIntent].map { intent, range in
            let path = intent?.components ?? []
            return (path: path.count > depthLimit ? path.prefix(1) + path.suffix(depthLimit - 1) : path[...], text: text[range])
        }
        return nodes(runs, in: source)
    }

    private static func nodes(_ runs: [(path: ArraySlice<PresentationIntent.IntentType>, text: AttributedSubstring)], in source: String) -> [Self] {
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
            let box = opening.runs.first?.markdownSourcePosition.flatMap { position in Range(position, in: source) }.map { range in NSRange(range, in: source).location + 1 }
            runs[0].text = opening[opening.characters.index(opening.startIndex, offsetBy: isCompleted == nil ? 0 : 4)...]
            let (own, nested) = runs.partitioned { run in !run.path.isEmpty }
            var text = own.reduce(into: AttributedString()) { text, run in text.append(breakingLines(run.text)) }
            text.presentationIntent = nil
            text.markdownSourcePosition = nil
            let id = intent.map { ID.intent($0.identity) } ?? .text(offset)
            return Self(
                id: id, kind: intent?.kind, task: isCompleted.map { isCompleted in (isCompleted, box) }, text: text, picture: nil,
                children: nested.isEmpty ? parts(of: text) : nodes(nested, in: source))
        }
    }

    private static func parts(of text: AttributedString) -> [Self] {
        let parts = text.runs[\.imageURL].enumerated().map { offset, run in Self(id: .text(offset), kind: nil, task: nil, text: AttributedString(text[run.1]), picture: run.0, children: []) }
        return parts.contains { part in part.picture != nil } ? parts : []
    }

    private static func breakingLines(_ text: AttributedSubstring) -> AttributedString {
        text.runs.reduce(into: AttributedString()) { broken, run in
            let breaks = unsafe run.inlinePresentationIntent == .inlineHTML && String(text[run.range].characters).wholeMatch(of: lineBreak) != nil
            broken.append(breaks ? AttributedString("\n") : AttributedString(text[run.range]))
        }
    }
}

extension MarkdownNode {
    var cells: [Int: Self] { Dictionary(children.compactMap { cell in cell.kind?.tableColumn.map { column in (column, cell) } }, uniquingKeysWith: { first, _ in first }) }
    var plainText: String { children.isEmpty ? String(text.characters) : children.map(\.plainText).joined(separator: " ") }

    private var html: String {
        var nested: String { children.map(\.html).joined(separator: "\n") }
        return switch kind {
        case .header(let level): "<h\(level)>\(line)</h\(level)>"
        case .codeBlock(let language): "<pre><code\(language.map { language in " class=\"language-\(language.escapedForHTML)\"" } ?? "")>\(String(text.characters).escapedForHTML)</code></pre>"
        case .blockQuote: "<blockquote>\n\(nested)\n</blockquote>"
        case .unorderedList: "<ul>\n\(nested)\n</ul>"
        case .orderedList: "<ol\(firstOrdinal == 1 ? "" : " start=\"\(firstOrdinal)\"")>\n\(nested)\n</ol>"
        case .listItem: "<li>\(checkbox)\(children.count == 1 && children[0].kind == .paragraph ? children[0].line : nested)</li>"
        case .thematicBreak: "<hr>"
        case .table(let columns): "<table>\n\(children.map { row in row.htmlRow(columns) }.joined(separator: "\n"))\n</table>"
        case .paragraph: "<p>\(line)</p>"
        default: line
        }
    }

    private var firstOrdinal: Int {
        switch children.first?.kind {
        case .listItem(let ordinal)?: ordinal
        default: 1
        }
    }

    private var checkbox: String { task.map { task in "<input type=\"checkbox\" disabled\(task.isCompleted ? " checked" : "")> " } ?? "" }

    private var line: String {
        text.runs[\.link].map { link, range in
            let content = text[range].runs.map { run in
                let words = String(text[run.range].characters)
                return run.imageURL.map { url in "<img src=\"\(url.absoluteString.escapedForHTML)\" alt=\"\(words.escapedForHTML)\">" } ?? (run.inlinePresentationIntent ?? []).html(around: words)
            }.joined()
            return link.map { url in "<a href=\"\(url.absoluteString.escapedForHTML)\">\(content)</a>" } ?? content
        }.joined()
    }

    static func html(of source: String) -> String { MarkdownBlock.occurrences(in: source).flatMap { _, block in parse(block.source, baseURL: nil) }.map(\.html).joined(separator: "\n") }

    private func htmlRow(_ columns: [PresentationIntent.TableColumn]) -> String {
        let tag = kind == .tableHeaderRow ? "th" : "td"
        let cells = cells
        return "<tr>\(columns.enumerated().map { index, column in "<\(tag) align=\"\(column.alignment.html)\">\(cells[index]?.line ?? "")</\(tag)>" }.joined())</tr>"
    }
}

struct MarkdownSection: Identifiable, Sendable {
    let id: Int
    let offset: Int
    let nodes: [MarkdownNode]

    @concurrent static func sections(of source: String, baseURL: URL?, reusing known: [MarkdownBlock: [MarkdownNode]]) async -> (sections: [Self], blocks: [MarkdownBlock: [MarkdownNode]]) {
        let (pieces, blocks) = await MarkdownBlock.rendered(source, reusing: known) { block in MarkdownNode.parse(block.source, baseURL: baseURL) }
        let sections = pieces.enumerated().map { index, piece in Self(id: index, offset: piece.offset, nodes: piece.output) }
        return (sections.filter { section in !section.nodes.isEmpty }, blocks)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InlinePresentationIntent {
    fileprivate func html(around text: String) -> String {
        let escaped = contains(.inlineHTML) ? text : text.escapedForHTML
        let marks: [(intent: Self, tag: String)] = [(.code, "code"), (.emphasized, "em"), (.stronglyEmphasized, "strong"), (.strikethrough, "del")]
        return marks.filter { mark in contains(mark.intent) }.reduce(contains(.code) ? escaped : escaped.replacing("\n", with: "<br>")) { text, mark in "<\(mark.tag)>\(text)</\(mark.tag)>" }
    }
}

extension PresentationIntent.TableColumn.Alignment {
    fileprivate var html: String {
        switch self {
        case .left: "left"
        case .center: "center"
        case .right: "right"
        @unknown default: "left"
        }
    }
}

extension String { fileprivate var escapedForHTML: String { replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;").replacing("\"", with: "&quot;") } }
