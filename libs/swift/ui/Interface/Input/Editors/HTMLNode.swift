internal import Algorithms
private import Darwin
internal import Foundation
internal import libxml2

// --- [TYPES] ---------------------------------------------------------------------------

struct HTMLNode {
    private static let structure: Set = ["ul", "ol", "li", "h1", "h2", "h3", "h4", "h5", "h6", "table", "blockquote", "pre", "hr"]

    private static let blocks = structure.union([
        "p", "div", "section", "article", "header", "footer", "main", "nav", "aside", "figure", "figcaption", "dl", "dt", "dd", "details", "summary", "address", "html", "body"
    ])

    private static let hidden: Set = ["head", "style", "script", "title", "meta", "link", "template", "button", "svg"]
    private static let deepest = 48
    private static let marks = ["b": "**", "strong": "**", "i": "*", "em": "*", "del": "~~", "s": "~~", "strike": "~~"]

    let name: String
    let text: String
    let attributes: [String: String]
    let children: [Self]
    let holdsBlock: Bool

    private init(_ node: xmlNodePtr, depth: Int = 0) {
        let isElement = unsafe node.pointee.type == XML_ELEMENT_NODE && depth < Self.deepest
        let name = unsafe isElement ? node.pointee.name.map { name in unsafe String(cString: name) } ?? "" : ""
        let properties = unsafe (isElement ? node.pointee.properties : nil).map { first in unsafe Array(sequence(first: first) { property in unsafe property.pointee.next }) } ?? []
        let children = unsafe isElement ? Self.shown(in: node).map { child in unsafe Self(child, depth: depth + 1) } : []
        self.name = name
        self.children = children
        text = unsafe isElement ? "" : Self.text(under: node)
        attributes = unsafe Dictionary(
            properties.compactMap { property in
                unsafe property.pointee.name.map { name in
                    let content = unsafe xmlNodeListGetString(node.pointee.doc, property.pointee.children, 1)
                    defer { unsafe free(content) }
                    return unsafe (String(cString: name), content.map { value in unsafe String(cString: value) } ?? "")
                }
            }, uniquingKeysWith: { first, _ in first })
        holdsBlock = Self.blocks.contains(name) || children.contains(where: \.holdsBlock)
    }

    fileprivate var plain: String { name == "br" ? "\n" : text + children.map(\.plain).joined() }
    fileprivate var isBlank: Bool { name.isEmpty && text.allSatisfy(\.isWhitespace) }
    fileprivate var isList: Bool { name == "ul" || name == "ol" }

    fileprivate var isChecked: Bool? {
        switch name {
        case "ul", "ol": nil
        case "input" where attributes["type"] == "checkbox": attributes["checked"] != nil
        default: children.firstNonNil(\.isChecked)
        }
    }

    private var names: [String] { [name] + children.flatMap(\.names) }

    private var language: String? {
        attributes["class"]?.split(separator: " ").first { name in name.hasPrefix("language-") }.map { name in String(name.dropFirst("language-".count)) } ?? children.firstNonNil(\.language)
    }

    private var rows: [Self] {
        children.flatMap { child -> [Self] in
            switch child.name {
            case "tr": [child]
            case "table": []
            default: child.rows
            }
        }
    }

    static func parse(_ html: String) -> [Self] {
        let options = [HTML_PARSE_RECOVER, HTML_PARSE_NOERROR, HTML_PARSE_NOWARNING, HTML_PARSE_NONET].reduce(0) { options, option in options | Int32(option.rawValue) }
        let document = unsafe Int32(exactly: html.utf8.count).flatMap { length in unsafe htmlReadMemory(html, length, nil, "UTF-8", options) }
        defer { unsafe xmlFreeDoc(document) }
        return unsafe document.flatMap { document in unsafe xmlDocGetRootElement(document) }.map { root in unsafe [Self(root)] } ?? []
    }

    static func markdown(from html: String) -> String? {
        let nodes = parse(html)
        let names = nodes.flatMap(\.names)
        let isProse = names.count { name in name == "p" } > 1 && names.contains { name in marks[name] != nil || name == "a" || name == "code" }
        return isProse || names.contains(where: structure.contains) ? nodes.markdownBlocks.joined(separator: "\n\n") : nil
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
        switch name {
        case "h1", "h2", "h3", "h4", "h5", "h6":
            [String(repeating: "#", count: name.last?.wholeNumberValue ?? 1) + " " + children.markdownLine.replacing("\\\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)]
        case "hr": ["---"]
        case "blockquote": [children.markdownBlocks.joined(separator: "\n\n").indented(by: "> ", then: "> ")]
        case "ul": [children.markdownList(from: nil)]
        case "ol": [children.markdownList(from: attributes["start"].flatMap { start in Int(start) } ?? 1)]
        case "pre":
            [String(plain.trimmingSuffix(while: \.isNewline))].map { code in
                let fence = code.fence(ofAtLeast: 3)
                return "\(fence)\(language ?? "")\n\(code)\n\(fence)"
            }
        case "table": [markdownTable]
        default: children.markdownBlocks
        }
    }

    private var markdownTable: String {
        let rows = rows.map { row in row.children.filter { cell in cell.name == "td" || cell.name == "th" } }
        let columns = rows.map(\.count).max() ?? 0
        let lines = rows.map { cells in (0..<columns).map { column in cells.indices.contains(column) ? cells[column].markdownCell : "" } }
        let rule = (0..<columns).map { column in rows.first.flatMap { cells in cells.indices.contains(column) ? cells[column].alignment : nil } ?? "---" }
        return (lines.prefix(1) + [rule] + lines.dropFirst()).map { cells in "| \(cells.joined(separator: " | ")) |" }.joined(separator: "\n")
    }

    private var markdownCell: String { children.markdownBlocks.joined(separator: "<br>").replacing("\\\n", with: "<br>").replacing("\n", with: "<br>").replacing("|", with: "\\|") }

    private var alignment: String? {
        switch unsafe attributes["align"] ?? attributes["style"]?.firstMatch(of: MarkdownPattern.alignment).map({ match in String(match.1) }) {
        case "center": ":-:"
        case "right", "end": "--:"
        default: nil
        }
    }

    // --- [TEXT]

    fileprivate var markdownText: String {
        let (content, description) = (children.markdownLine, attributes["alt"]?.escapingMarks ?? "")
        return switch name {
        case "": text.escapingMarks
        case "br": "\\\n"
        case "img": attributes["src"].flatMap { address in address.hasPrefix("data:") ? nil : "![\(description)](\(address.markdownTarget))" } ?? description
        case "code", "kbd", "samp", "tt": plain.markdownCode
        case "a": attributes["href"].map { address in "[\(content)](\(address.markdownTarget))" } ?? content
        case "span": unsafe content.marked(isStyled(MarkdownPattern.slant) ? "*" : nil).marked(isStyled(MarkdownPattern.weight) ? "**" : nil)
        default: unsafe content.marked(isStyled(MarkdownPattern.lightness) ? nil : Self.marks[name])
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
    fileprivate var markdownLine: String { map(\.markdownText).joined() }

    fileprivate var markdownBlocks: [String] {
        let holdsItems = contains { node in node.name == "li" }
        let shown = filter { node in !(holdsItems && node.isBlank) }
        return shown.chunked { left, right in left.holdsBlock ? left.name == "li" && right.name == "li" : !right.holdsBlock }.flatMap { group in
            switch group.first {
            case let first? where first.name == "li": [Array(group).markdownList(from: nil)]
            case let first? where first.holdsBlock: first.markdownBlock
            case .some, nil: [Array(group).markdownLine.trimmingCharacters(in: .whitespacesAndNewlines).escapingOpening].filter { line in !line.isEmpty }
            }
        }
    }

    fileprivate func markdownList(from start: Int?) -> String {
        let items = filter { node in !node.isBlank }.chunked { _, right in right.isList }
        let separator = contains { item in item.children.count { child in child.name == "p" } > 1 } ? "\n\n" : "\n"
        return items.enumerated().map { index, group in
            let box = group.first?.isChecked.map { isChecked in isChecked ? "[x] " : "[ ] " } ?? ""
            let marker = start.map { start in "\(start + index). " } ?? "- "
            let content = group.flatMap { node in node.name == "li" ? node.children.markdownBlocks : [node].markdownBlocks }.joined(separator: separator)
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
