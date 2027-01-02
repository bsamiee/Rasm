internal import Algorithms
private import Concurrency

// --- [TYPES] ---------------------------------------------------------------------------

struct MarkdownBlock: Hashable, Sendable {
    let text: String
    let definitions: String
    let utf16Length: Int

    var source: String { definitions.isEmpty ? text : "\(text)\n\n\(definitions)" }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.text.hasSameBytes(as: rhs.text) && lhs.definitions.hasSameBytes(as: rhs.definitions) }

    func hash(into hasher: inout Hasher) {
        hasher.combine(text)
        hasher.combine(definitions)
    }
}

extension MarkdownBlock {
    private nonisolated(unsafe) static let definition = /[ ]{0,3}\[([^\[\]]+)\]:[ \t]*(?:<[^<>]*>|[^\s<]\S*)(?:[ \t]+(?:"[^"]*"|'[^']*'|\([^()]*\)))?\s*/

    static func occurrences(in source: String) -> [(offset: Int, block: Self)] {
        let bytes = Array(source.utf8)
        let scan = bytes.lines.reduce(into: (starts: [0], container: MarkdownContainer.root, afterBlank: false)) { scan, units in
            let line = MarkdownLine(units)
            let (next, startsBlock) = scan.container.reading(line, afterBlank: scan.afterBlank)
            scan.starts += startsBlock ? [units.startIndex] : []
            (scan.container, scan.afterBlank) = (next, line.body.isEmpty)
        }
        let texts = (scan.starts + [bytes.count]).adjacentPairs().map { start, end in String(decoding: bytes[start..<end], as: UTF8.self) }
        let definitions = Dictionary(texts.flatMap(Self.definitions), uniquingKeysWith: { first, _ in first })
        let blocks = texts.enumerated().map { index, text in
            let isOpen = scan.container.isVerbatim && index == texts.count - 1
            let used = definitions.isEmpty || isOpen ? [] : labels(in: text).uniqued().compactMap { label in definitions[label] }
            return Self(text: text, definitions: used.joined(separator: "\n"), utf16Length: text.utf16.count)
        }
        return zip(blocks.reductions(0) { offset, block in offset + block.utf16Length }, blocks).map { offset, block in (offset, block) }
    }

    @concurrent static func rendered<Output: Sendable>(
        _ source: String, reusing known: [Self: Output], _ render: @escaping @Sendable (Self) async -> Output
    ) async -> (pieces: [(offset: Int, output: Output)], blocks: [Self: Output]) {
        let occurrences = occurrences(in: source)
        let blocks = Set(occurrences.map(\.block))
        let fresh = await blocks.subtracting(known.keys).concurrentMap { block in (block, await render(block)) }
        let outputs = known.filter { block, _ in blocks.contains(block) }.merging(fresh) { first, _ in first }
        return (occurrences.compactMap { offset, block in outputs[block].map { output in (offset, output) } }, outputs)
    }

    private static func definitions(in text: String) -> [(String, String)] {
        let isCandidate = text.utf8.first { byte in byte != 32 && !byte.isLineBreak } == 91
        let lines = isCandidate ? text.split(whereSeparator: \.isNewline).filter { line in !line.allSatisfy(\.isWhitespace) } : []
        let found = lines.compactMap { line in unsafe line.wholeMatch(of: definition).map { match in (normalized(match.output.1), String(line)) } }
        return found.count == lines.count ? found : []
    }

    private static func labels(in text: String) -> [String] { text.utf8.split(separator: 91).compactMap { part in part.firstIndex(of: 93).flatMap { end in Substring(part[..<end]) }.map(normalized) } }

    private static func normalized(_ label: Substring) -> String { label.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

struct MarkdownLineOpening {
    private nonisolated(unsafe) static let pattern = /(?<indent>[ \t]*)(?:(?<quote>>(?:[ \t]?>)*)[ \t]?|(?:(?<bullet>[-*+])|(?<number>\d{1,9})(?<mark>[.)]))[ \t]+(?<box>\[[ xX]\][ \t]+)?)/

    let length: Int
    let isEmpty: Bool
    let next: String

    init?(_ line: Substring) {
        switch unsafe line.prefixMatch(of: Self.pattern) {
        case let match?:
            let output = match.output
            let number = output.number.flatMap { digits in Int(digits) }.map { number in "\(number + 1)\(output.mark ?? ".")" }
            length = output.0.utf16.count
            isEmpty = line[match.range.upperBound...].allSatisfy(\.isWhitespace)
            next = "\(output.indent)\(number ?? String(output.quote ?? output.bullet ?? "")) \(output.box == nil ? "" : "[ ] ")"
        case nil: return nil
        }
    }
}

private struct MarkdownLine {
    private static let elements = ["<pre", "<script", "<style", "<textarea"]
    private static let elementEnds = ["</pre>", "</script>", "</style>", "</textarea>"]
    private static let marks = [(opening: "<!--", end: "-->"), (opening: "<?", end: "?>"), (opening: "<![cdata[", end: "]]>")]

    let indent: Int
    let body: ArraySlice<UInt8>

    init(_ bytes: ArraySlice<UInt8>) {
        let blanks = bytes.prefix(while: \.isBlank)
        indent = blanks.reduce(0) { column, byte in byte == 9 ? (column / 4 + 1) * 4 : column + 1 }
        body = bytes.dropFirst(blanks.count).prefix { byte in !byte.isLineBreak }
    }

    var opened: MarkdownContainer? { indent < 4 ? fence ?? html ?? item : nil }

    private var fence: MarkdownContainer? {
        body.first.flatMap { mark in
            let count = body.prefix { byte in byte == mark }.count
            let opens = mark == 126 || (mark == 96 && !body.dropFirst(count).contains(96))
            return count >= 3 && opens ? .fence(mark: mark, count: count) : nil
        }
    }

    private var html: MarkdownContainer? {
        let ends: [String] = body.first == 60 ? (opensElement ? Self.elementEnds : Self.marks.filter { mark in matches(mark.opening, at: body.startIndex) }.map(\.end)) : []
        return ends.isEmpty || holds(ends) ? nil : .html(ends: ends)
    }

    private var opensElement: Bool {
        Self.elements.contains { tag in
            let next = body.dropFirst(tag.utf8.count).first
            return matches(tag, at: body.startIndex) && (next == nil || next?.isBlank == true || next == 62)
        }
    }

    private var item: MarkdownContainer? {
        let digits = body.prefix { byte in (48...57).contains(byte) }.count
        let isMarker = body.dropFirst(digits).first.map { byte in digits == 0 ? byte == 42 || byte == 43 || byte == 45 : digits <= 9 && (byte == 41 || byte == 46) } ?? false
        let rest = body.dropFirst(digits + 1)
        let gap = rest.prefix(while: \.isBlank).count
        let padding = gap == rest.count || gap > 4 ? 1 : gap
        return isMarker && (rest.isEmpty || gap > 0) && !isRule ? .list(indent: indent + digits + 1 + padding) : nil
    }

    private var isRule: Bool {
        let marks = body.lazy.filter { byte in !byte.isBlank }
        return body.first.map { mark in marks.allSatisfy { byte in byte == mark } && marks.prefix(3).count == 3 } ?? false
    }

    func holds(_ ends: [String]) -> Bool { body.contains(62) && body.indices.contains { index in ends.contains { end in matches(end, at: index) } } }

    private func matches(_ text: String, at index: Int) -> Bool { body[index...].starts(with: text.utf8) { byte, other in byte == other || ((65...90).contains(byte) && byte + 32 == other) } }
}

private enum MarkdownContainer {
    case root
    case list(indent: Int)
    case fence(mark: UInt8, count: Int)
    case html(ends: [String])

    var isVerbatim: Bool {
        switch self {
        case .fence, .html: true
        case .root, .list: false
        }
    }

    func reading(_ line: MarkdownLine, afterBlank: Bool) -> (next: Self, startsBlock: Bool) {
        switch (self, line.body.isEmpty) {
        case (.fence(let mark, let count), _):
            let marks = line.body.prefix { byte in byte == mark }.count
            return (line.indent < 4 && marks >= count && line.body.dropFirst(marks).allSatisfy(\.isBlank) ? .root : self, false)
        case (.html(let ends), _): return (line.holds(ends) ? .root : self, false)
        case (.root, true), (.list, true): return (self, false)
        case (.list(let indent), false) where line.indent >= indent: return (self, false)
        case (.root, false): return (line.opened ?? .root, afterBlank && line.indent < 4)
        case (.list, false):
            let opened = line.opened
            return switch opened {
            case .list(let indent)?: (.list(indent: indent), false)
            case nil where !afterBlank: (self, false)
            case .fence?, .html?, .root?, nil: (opened ?? .root, afterBlank && line.indent < 4)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UInt8 {
    var isLineBreak: Bool { self == 10 || self == 13 }
    fileprivate var isBlank: Bool { self == 32 || self == 9 }
}

extension ArraySlice<UInt8> {
    func contentOffset(inQuotes depth: Int) -> Int {
        let content = (0..<depth).reduce(drop(while: \.isBlank)) { (rest: Self, _: Int) -> Self in rest.first == 62 ? rest.dropFirst().drop(while: \.isBlank) : rest }
        return content.startIndex - startIndex
    }
}

extension [UInt8] { var lines: [ArraySlice<UInt8>] { chunked { byte, next in byte != 10 && (byte != 13 || next == 10) } } }
