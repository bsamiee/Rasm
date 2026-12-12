internal import Algorithms
public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct CodeSyntaxSpan: Hashable, Sendable {
    public let range: NSRange
    public let role: SyntaxRole

    public init(range: NSRange, role: SyntaxRole) {
        self.range = range
        self.role = role
    }
}

public struct CodeSyntaxSnapshot: Equatable, Sendable {
    public let source: String
    public let renderingSpans: [CodeSyntaxSpan]
    private let generation = UUID()

    public init(source: String, spans: [CodeSyntaxSpan]) {
        let length = source.utf16.count
        let valid = spans.filter { span in
            (0...length).contains(span.range.location) && (0...length - span.range.location).contains(span.range.length)
                && [span.range.lowerBound, span.range.upperBound].allSatisfy { offset in String.Index(utf16Offset: offset, in: source).samePosition(in: source.unicodeScalars) != nil }
        }
        let roles = valid.sorted { lhs, rhs in lhs.range.location < rhs.range.location }.reduce(into: [SyntaxRole?](repeating: nil, count: length)) { roles, span in
            roles.replaceSubrange(span.range.lowerBound..<span.range.upperBound, with: repeatElement(span.role, count: span.range.length))
        }
        self.source = source
        renderingSpans = roles.indices.chunked(on: { offset in roles[offset] }).compactMap { role, range in role.map { role in CodeSyntaxSpan(range: NSRange(range), role: role) } }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.generation == rhs.generation }

    func matches(_ text: String) -> Bool { source.utf16.count == text.utf16.count && source.utf16.elementsEqual(text.utf16) }
}

public struct CodeLinePosition: Hashable, Sendable {
    public let line: Int
    public let column: Int

    public init(line: Int, column: Int) {
        self.line = max(0, line)
        self.column = max(0, column)
    }
}

struct CodeLineIndex: Equatable, Sendable {
    // --- [STATE]

    private(set) var lineStarts = [0]
    private(set) var utf16Length = 0

    init(text: String = "") {
        let text = text as NSString
        update(text: text, editedRange: NSRange(location: 0, length: text.length))
    }

    mutating func update(text: NSString, editedRange: NSRange) {
        let shift = text.length - utf16Length
        let first = max(lineStarts.partitioningIndex { start in start >= editedRange.location }, 1)
        let last = lineStarts.partitioningIndex { start in start > editedRange.upperBound - shift }
        let inserted = sequence(first: lineStarts[first - 1]) { start in
            var (next, contentsEnd) = (0, 0)
            unsafe text.getLineStart(nil, end: &next, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            return contentsEnd < next ? next : nil
        }.dropFirst().prefix { start in start <= editedRange.upperBound }
        (last..<lineStarts.count).forEach { line in lineStarts[line] += shift }
        lineStarts.replaceSubrange(first..<last, with: inserted)
        utf16Length = text.length
    }

    // --- [QUERIES]

    var lineCount: Int { lineStarts.count }

    func lineIndex(atUTF16Offset offset: Int) -> Int { max(lineStarts.partitioningIndex { start in start > offset }, 1) - 1 }

    func lineRange(forLine line: Int) -> NSRange {
        let line = min(max(line, 0), lineStarts.count - 1)
        return NSRange(lineStarts[line]..<(lineStarts.dropFirst(line + 1).first ?? utf16Length))
    }

    func position(atUTF16Offset offset: Int) -> CodeLinePosition {
        let line = lineIndex(atUTF16Offset: offset)
        return CodeLinePosition(line: line, column: min(offset, utf16Length) - lineStarts[line])
    }

    func utf16Offset(at position: CodeLinePosition) -> Int {
        let range = lineRange(forLine: position.line)
        return range.location + min(position.column, range.length)
    }
}
