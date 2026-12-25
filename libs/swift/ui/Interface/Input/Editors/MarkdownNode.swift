internal import Algorithms
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct MarkdownNode: Identifiable, Sendable {
    enum ID: Hashable, Sendable {
        case intent(Int)
        case text(Int)
    }

    private nonisolated(unsafe) static let lineBreak = #/(?i)<br\s*/?>/#

    let id: ID
    let kind: PresentationIntent.Kind?
    let task: (isCompleted: Bool, box: Int?)?
    let text: AttributedString
    let picture: URL?
    let children: [Self]

    static func parse(_ source: String, baseURL: URL?, depthLimit: Int = 32) -> [Self] {
        let options = AttributedString.MarkdownParsingOptions(failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true)
        let text: AttributedString =
            switch Result(catching: { try AttributedString(markdown: source, options: options, baseURL: baseURL) }) {
            case .success(let parsed): parsed
            case .failure: AttributedString(source)
            }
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
            let text = own.reduce(into: AttributedString()) { text, run in
                text.append(breakingLines(run.text))
                text.presentationIntent = nil
                text.markdownSourcePosition = nil
            }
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

struct MarkdownSection: Identifiable, Sendable {
    let id: Int
    let offset: Int
    let nodes: [MarkdownNode]

    @concurrent static func sections(of source: String, baseURL: URL?, reusing known: [MarkdownBlock: [MarkdownNode]]) async -> (sections: [Self], blocks: [MarkdownBlock: [MarkdownNode]]) {
        let blocks = MarkdownBlock.blocks(of: source)
        let nodes = Dictionary(blocks.uniqued().map { block in (block, known[block] ?? MarkdownNode.parse(block.source, baseURL: baseURL)) }, uniquingKeysWith: { first, _ in first })
        let offsets = blocks.lazy.map(\.utf16Length).reductions(0, +)
        let sections = zip(blocks, offsets).enumerated().map { index, block in Self(id: index, offset: block.1, nodes: nodes[block.0] ?? []) }
        return (sections.filter { section in !section.nodes.isEmpty }, nodes)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MarkdownNode {
    static func html(of source: String) -> String { MarkdownBlock.blocks(of: source).flatMap { block in parse(block.source, baseURL: nil) }.map(\.html).joined(separator: "\n") }

    private var html: String {
        let nested = children.map(\.html).joined(separator: "\n")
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

    private func htmlRow(_ columns: [PresentationIntent.TableColumn]) -> String {
        let tag = kind == .tableHeaderRow ? "th" : "td"
        let cells = columns.enumerated().map { index, column in
            let cell = children.first { cell in cell.kind == .tableCell(columnIndex: index) }
            return "<\(tag) align=\"\(column.alignment.html)\">\(cell?.line ?? "")</\(tag)>"
        }
        return "<tr>\(cells.joined())</tr>"
    }

    private var line: String {
        text.runs.map { run in
            let content = String(text[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            let marked = run.imageURL.map { url in "<img src=\"\(url.absoluteString.escapedForHTML)\" alt=\"\(content.escapedForHTML)\">" } ?? intent.html(around: content)
            return run.link.map { url in "<a href=\"\(url.absoluteString.escapedForHTML)\">\(marked)</a>" } ?? marked
        }.joined()
    }
}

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
