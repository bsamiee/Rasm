internal import Algorithms
internal import CasePaths
private import Darwin
internal import Foundation
internal import libxml2

// --- [TYPES] ---------------------------------------------------------------------------

struct HTMLNode {
    @CasePathable enum Kind {
        case text(String)
        case heading(Int)
        case rule, blockQuote
        case list(start: Int?)
        case item, pre, table, row, cell, paragraph, container
        case lineBreak, code
        case link(String?)
        case image(src: String?, alt: String)
        case checkbox(Bool)
        case mark(String)
        case span, inline

        static func decode(_ name: String, attributes: [String: String]) -> Self {
            switch name {
            case "h1", "h2", "h3", "h4", "h5", "h6": .heading(name.last?.wholeNumberValue ?? 1)
            case "hr": .rule
            case "blockquote": .blockQuote
            case "ul": .list(start: nil)
            case "ol": .list(start: attributes["start"].flatMap(Int.init) ?? 1)
            case "li": .item
            case "pre": .pre
            case "table": .table
            case "tr": .row
            case "td", "th": .cell
            case "p": .paragraph
            case "br": .lineBreak
            case "code", "kbd", "samp", "tt": .code
            case "a": .link(attributes["href"])
            case "img": .image(src: attributes["src"], alt: attributes["alt"] ?? "")
            case "input" where attributes["type"] == "checkbox": .checkbox(attributes["checked"] != nil)
            case "span": .span
            default: HTMLNode.marks[name].map(Self.mark) ?? (HTMLNode.containers.contains(name) ? .container : .inline)
            }
        }

        var isStructure: Bool {
            switch self {
            case .heading, .rule, .blockQuote, .list, .item, .pre, .table: true
            case .text, .row, .cell, .paragraph, .container, .lineBreak, .code, .link, .image, .checkbox, .mark, .span, .inline: false
            }
        }
    }

    private static let containers: Set = [
        "div", "section", "article", "header", "footer", "main", "nav", "aside", "figure", "figcaption", "dl", "dt", "dd", "details", "summary", "address", "html", "body"
    ]
    private static let hidden: Set = ["head", "style", "script", "title", "meta", "link", "template", "button", "svg"]
    private static let marks = ["b": "**", "strong": "**", "i": "*", "em": "*", "del": "~~", "s": "~~", "strike": "~~"]

    let kind: Kind
    let attributes: [String: String]
    let children: [Self]
    let holdsBlock: Bool

    private init(_ node: xmlNodePtr, remainingDepth: Int) {
        let isElement = unsafe node.pointee.type == XML_ELEMENT_NODE && remainingDepth > 0
        let name = unsafe isElement ? node.pointee.name.map { name in unsafe String(cString: name) } ?? "" : ""
        let properties = unsafe (isElement ? node.pointee.properties : nil).map { first in unsafe Array(sequence(first: first) { property in unsafe property.pointee.next }) } ?? []
        let children = unsafe isElement ? Self.shown(in: node).map { child in unsafe Self(child, remainingDepth: remainingDepth - 1) } : []
        self.children = children
        attributes = unsafe Dictionary(
            properties.compactMap { property in
                unsafe property.pointee.name.map { name in
                    let content = unsafe xmlNodeListGetString(node.pointee.doc, property.pointee.children, 1)
                    defer { unsafe free(content) }
                    return unsafe (String(cString: name), content.map { value in unsafe String(cString: value) } ?? "")
                }
            }, uniquingKeysWith: { first, _ in first })
        kind = unsafe isElement ? .decode(name, attributes: attributes) : .text(Self.text(under: node))
        holdsBlock = kind.isStructure || kind.is(\.paragraph) || kind.is(\.container) || children.contains(where: \.holdsBlock)
    }

    fileprivate var plain: String { kind[case: \.text] ?? (kind.is(\.lineBreak) ? "\n" : children.map(\.plain).joined()) }
    fileprivate var isBlank: Bool { kind[case: \.text]?.allSatisfy(\.isWhitespace) == true }
    fileprivate var isChecked: Bool? { kind.is(\.list) ? nil : kind[case: \.checkbox] ?? children.firstNonNil(\.isChecked) }

    private var kinds: [Kind] { [kind] + children.flatMap(\.kinds) }

    private var language: String? {
        attributes["class"]?.split(separator: " ").first { name in name.hasPrefix("language-") }.map { name in String(name.dropFirst("language-".count)) } ?? children.firstNonNil(\.language)
    }

    private var rows: [Self] { children.flatMap { child in child.kind.is(\.row) ? [child] : child.kind.is(\.table) ? [] : child.rows } }

    static func parse(_ html: String, depthLimit: Int = 48) -> [Self] {
        let options = [HTML_PARSE_RECOVER, HTML_PARSE_NOERROR, HTML_PARSE_NOWARNING, HTML_PARSE_NONET].reduce(0) { options, option in options | Int32(option.rawValue) }
        let document = unsafe Int32(exactly: html.utf8.count).flatMap { length in unsafe htmlReadMemory(html, length, nil, "UTF-8", options) }
        defer { unsafe xmlFreeDoc(document) }
        return unsafe document.flatMap { document in unsafe xmlDocGetRootElement(document) }.map { root in unsafe [Self(root, remainingDepth: depthLimit)] } ?? []
    }

    static func markdown(from html: String) -> String? {
        let nodes = parse(html)
        let kinds = nodes.flatMap(\.kinds)
        let isProse = kinds.count { $0.is(\.paragraph) } > 1 && kinds.contains { $0.is(\.mark) || $0.is(\.link) || $0.is(\.code) }
        return isProse || kinds.contains(where: \.isStructure) ? nodes.document : nil
    }

    private static func shown(in node: xmlNodePtr) -> [xmlNodePtr] {
        let children = unsafe node.pointee.children.map { first in unsafe Array(sequence(first: first) { child in unsafe child.pointee.next }) } ?? []
        return unsafe children.filter { child in
            unsafe [XML_ELEMENT_NODE, XML_TEXT_NODE, XML_CDATA_SECTION_NODE].contains(child.pointee.type) && child.pointee.name.map { name in unsafe !hidden.contains(String(cString: name)) } ?? true
        }
    }

    private static func text(under node: xmlNodePtr) -> String {
        let parts = unsafe sequence(state: [node]) { pending in
            unsafe pending.popLast().map { next -> String in
                unsafe pending.append(contentsOf: shown(in: next).reversed())
                return unsafe next.pointee.content.map { text in unsafe String(cString: text) } ?? ""
            }
        }
        return unsafe parts.joined()
    }

    // --- [BLOCKS]

    fileprivate var markdownBlock: [String] {
        switch kind {
        case .heading(let level): return [String(repeating: "#", count: level) + " " + children.markdownLine.replacing("\\\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)]
        case .rule: return ["---"]
        case .blockQuote: return [children.markdownBlocks.joined(separator: "\n\n").indented(by: "> ", then: "> ")]
        case .list(let start): return [children.markdownList(from: start)]
        case .pre:
            let code = String(plain.trimmingSuffix(while: \.isNewline))
            let fence = code.fence(ofAtLeast: 3)
            return ["\(fence)\(language ?? "")\n\(code)\n\(fence)"]
        case .table: return [markdownTable]
        case .text, .item, .row, .cell, .paragraph, .container, .lineBreak, .code, .link, .image, .checkbox, .mark, .span, .inline: return children.markdownBlocks
        }
    }

    private var markdownTable: String {
        let rows = rows.map { row in row.children.filter { cell in cell.kind.is(\.cell) } }
        let columns = rows.map(\.count).max() ?? 0
        let lines = rows.map { cells in (0..<columns).map { column in cells.indices.contains(column) ? cells[column].markdownCell : "" } }
        let rule = (0..<columns).map { column in rows.first.flatMap { cells in cells.indices.contains(column) ? cells[column].alignment : nil } ?? "---" }
        let table = [lines.prefix(1), [rule][...], lines.dropFirst()].joined()
        return table.map { cells in "| \(cells.joined(separator: " | ")) |" }.joined(separator: "\n")
    }

    private var markdownCell: String { children.markdownBlocks.joined(separator: "<br>").replacing("\\\n", with: "<br>").replacing("\n", with: "<br>").replacing("|", with: "\\|") }

    private static let alignments = ["center": ":-:", "right": "--:", "end": "--:"]
    private var alignment: String? { (unsafe attributes["align"] ?? attributes["style"]?.firstMatch(of: MarkdownPattern.alignment).map { String($0.1) }).flatMap { Self.alignments[$0] } }

    // --- [TEXT]

    fileprivate var markdownText: String {
        var content: String { children.markdownLine }
        return switch kind {
        case .text(let text): text.escapingMarks
        case .lineBreak: "\\\n"
        case .image(let src, let alt): src.flatMap { address in address.hasPrefix("data:") ? nil : "![\(alt.escapingMarks)](\(address.markdownTarget))" } ?? alt.escapingMarks
        case .code: plain.markdownCode
        case .link(let href): href.map { address in "[\(content)](\(address.markdownTarget))" } ?? content
        case .span: unsafe content.marked(isStyled(MarkdownPattern.slant) ? "*" : nil).marked(isStyled(MarkdownPattern.weight) ? "**" : nil)
        case .mark(let mark): unsafe content.marked(isStyled(MarkdownPattern.lightness) ? nil : mark)
        case .heading, .rule, .blockQuote, .list, .item, .pre, .table, .row, .cell, .paragraph, .container, .checkbox, .inline: content
        }
    }

    private func isStyled(_ pattern: some RegexComponent) -> Bool { attributes["style"]?.replacing(" ", with: "").contains(pattern) ?? false }
}

private enum MarkdownPattern {
    nonisolated(unsafe) static let opening = #/(?m)^(>|[-=](?=[-= ]*$)|(?:#{1,6}|[-+]|\d{1,9}(?=[.)]))(?=[.)]?(?:\s|$)))/#
    nonisolated(unsafe) static let blank = /\s+/
    nonisolated(unsafe) static let special = /[\\`*_\[\]<~]|&(?=#?\w+;)/
    nonisolated(unsafe) static let ticks = /`+/
    nonisolated(unsafe) static let spaced = /[\s()]/
    nonisolated(unsafe) static let box = #/^\\\[([ xX])\\\]/#
    nonisolated(unsafe) static let alignment = /text-align:\s*(\w+)/
    nonisolated(unsafe) static let slant = /font-style:italic/
    nonisolated(unsafe) static let weight = /font-weight:(bold|[6-9]00)/
    nonisolated(unsafe) static let lightness = /font-weight:(normal|400)/
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [HTMLNode] {
    var document: String { markdownBlocks.joined(separator: "\n\n") }

    fileprivate var markdownLine: String { map(\.markdownText).joined() }

    fileprivate var markdownBlocks: [String] {
        let holdsItems = contains { node in node.kind.is(\.item) }
        let shown = filter { node in !(holdsItems && node.isBlank) }
        return shown.chunked { left, right in left.holdsBlock ? left.kind.is(\.item) && right.kind.is(\.item) : !right.holdsBlock }.flatMap { group in
            switch group.first {
            case let first? where first.kind.is(\.item): [Array(group).markdownList(from: nil)]
            case let first? where first.holdsBlock: first.markdownBlock
            case .some, nil: [Array(group).markdownLine.trimmingCharacters(in: .whitespacesAndNewlines).escapingOpening].filter { line in !line.isEmpty }
            }
        }
    }

    fileprivate func markdownList(from start: Int?) -> String {
        let items = filter { node in !node.isBlank }.chunked { _, right in right.kind.is(\.list) }
        let separator = contains { item in item.children.count { child in child.kind.is(\.paragraph) } > 1 } ? "\n\n" : "\n"
        return items.enumerated().map { index, group in
            let box = group.first?.isChecked.map { isChecked in isChecked ? "[x] " : "[ ] " } ?? ""
            let marker = start.map { start in "\(start + index). " } ?? "- "
            let content = group.flatMap { node in node.kind.is(\.item) ? node.children.markdownBlocks : [node].markdownBlocks }.joined(separator: separator)
            let text = unsafe start == nil ? content.replacing(MarkdownPattern.box) { match in "[\(match.1.lowercased())]" } : content
            return (box + text).indented(by: marker, then: String(repeating: " ", count: marker.count))
        }.joined(separator: separator)
    }
}

extension String {
    var markdownCodeMarks: (opening: String, closing: String) {
        let (fence, padding) = (fence(ofAtLeast: 1), hasPrefix("`") || hasSuffix("`") ? " " : "")
        return (fence + padding, padding + fence)
    }

    fileprivate var escapingMarks: String { unsafe replacing(MarkdownPattern.blank, with: " ").replacing(MarkdownPattern.special) { match in "\\\(match.0)" } }
    fileprivate var escapingOpening: String { unsafe replacing(MarkdownPattern.opening) { match in match.1.first?.isNumber == true ? "\(match.1)\\" : "\\\(match.1)" } }
    fileprivate var markdownTarget: String { unsafe contains(MarkdownPattern.spaced) ? "<\(self)>" : self }
    fileprivate var markdownCode: String {
        let (opening, closing) = markdownCodeMarks
        return opening + self + closing
    }

    fileprivate func fence(ofAtLeast count: Int) -> String { String(repeating: "`", count: Swift.max(count, 1 + (unsafe matches(of: MarkdownPattern.ticks).map(\.0.count).max() ?? 0))) }

    fileprivate func marked(_ mark: String?) -> String {
        let core = trimming(while: \.isWhitespace)
        return mark.map { mark in core.isEmpty || (core.hasPrefix(mark) && core.hasSuffix(mark)) ? self : "\(self[..<core.startIndex])\(mark)\(core)\(mark)\(self[core.endIndex...])" } ?? self
    }

    fileprivate func indented(by first: String, then rest: String) -> String {
        let blank = String(rest.trimmingSuffix(while: \.isWhitespace))
        return split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { index, line in (index == 0 ? first : line.isEmpty ? blank : rest) + line }.joined(separator: "\n")
    }
}
