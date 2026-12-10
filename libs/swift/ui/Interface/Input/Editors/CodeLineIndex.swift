internal import Algorithms
public import Foundation
internal import HeapModule

// --- [MODELS] --------------------------------------------------------------------------

public struct CodeSyntaxSpan: Equatable, Hashable, Sendable {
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

    public init(source: String, spans: [CodeSyntaxSpan]) {
        self.source = source
        let totalLength = source.utf16.count
        let filtered = spans.filter { span in
            guard
                span.range.location >= 0,
                span.range.location < totalLength,
                span.range.length > 0,
                span.range.length <= totalLength - span.range.location
            else { return false }
            let lower = String.Index(utf16Offset: span.range.location, in: source)
            let upper = String.Index(utf16Offset: span.range.upperBound, in: source)
            return lower.samePosition(in: source.unicodeScalars) != nil
                && upper.samePosition(in: source.unicodeScalars) != nil
        }
        let valid = filtered.sorted { lhs, rhs in lhs.range.location < rhs.range.location }

        let initial = (
            active: Heap<Int>(),
            next: valid.startIndex,
            lower: valid.first?.range.location ?? totalLength,
        )
        let rawSegments = Array(
            sequence(state: initial) { state -> CodeSyntaxSpan? in
                while state.lower < totalLength {
                    while state.next < valid.endIndex, valid[state.next].range.location == state.lower {
                        state.active.insert(state.next)
                        state.next += 1
                    }
                    while let top = state.active.max, valid[top].range.upperBound <= state.lower {
                        _ = state.active.removeMax()
                    }
                    let nextStart = state.next < valid.endIndex ? valid[state.next].range.location : totalLength
                    guard let top = state.active.max else {
                        state.lower = nextStart
                        continue
                    }
                    let upper = min(nextStart, valid[top].range.upperBound)
                    let span = CodeSyntaxSpan(range: NSRange(location: state.lower, length: upper - state.lower), role: valid[top].role)
                    state.lower = upper
                    return span
                }
                return nil
            }
        )

        renderingSpans = rawSegments.reduce(into: []) { merged, span in
            if let last = merged.last, last.role == span.role, last.range.upperBound == span.range.location {
                merged[merged.count - 1] = CodeSyntaxSpan(
                    range: NSRange(location: last.range.location, length: span.range.upperBound - last.range.location),
                    role: last.role,
                )
            } else {
                merged.append(span)
            }
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source.utf16.elementsEqual(rhs.source.utf16) && lhs.renderingSpans == rhs.renderingSpans
    }
}

public struct CodeLinePosition: Equatable, Hashable, Sendable {
    public let line: Int
    public let column: Int

    public init(line: Int, column: Int) {
        self.line = max(0, line)
        self.column = max(0, column)
    }
}

public struct CodeLineIndex: Equatable, Hashable, Sendable {
    // --- [STATE]

    public private(set) var lineStarts: [Int]
    public private(set) var utf16Length: Int

    public init(text: String = "") {
        let nsText = text as NSString
        lineStarts = [0] + Self.lineBreaks(in: nsText, range: 0..<nsText.length)
        utf16Length = nsText.length
    }

    // --- [QUERIES]

    public var lineCount: Int {
        lineStarts.count
    }

    public func lineIndex(atUTF16Offset offset: Int) -> Int {
        let clamped = min(max(offset, 0), utf16Length)
        return max(lineStarts.partitioningIndex { start in start > clamped } - 1, 0)
    }

    public func lineRange(forLine line: Int) -> NSRange {
        guard !lineStarts.isEmpty else { return NSRange(location: 0, length: 0) }
        let clampedLine = min(max(line, 0), lineStarts.count - 1)
        let start = lineStarts[clampedLine]
        let end = clampedLine + 1 < lineStarts.count ? lineStarts[clampedLine + 1] : utf16Length
        return NSRange(location: start, length: max(0, end - start))
    }

    public func position(atUTF16Offset offset: Int) -> CodeLinePosition {
        let clamped = min(max(offset, 0), utf16Length)
        let line = lineIndex(atUTF16Offset: clamped)
        let column = max(0, clamped - lineStarts[line])
        return CodeLinePosition(line: line, column: column)
    }

    public func utf16Offset(at position: CodeLinePosition) -> Int {
        let range = lineRange(forLine: position.line)
        return min(range.location + position.column, range.upperBound)
    }

    // --- [UPDATES]

    public mutating func update(
        text: NSString,
        editedRange: NSRange,
        changeInLength delta: Int,
    ) {
        guard editedRange.location != NSNotFound, text.length - delta == utf16Length else {
            lineStarts = [0] + Self.lineBreaks(in: text, range: 0..<text.length)
            utf16Length = text.length
            return
        }
        let first = lineIndex(atUTF16Offset: max(0, editedRange.location - 1))
        let previousEnd = editedRange.upperBound - delta
        let suffix = lineStarts.partitioningIndex { start in start > min(utf16Length, previousEnd + 1) }
        let scanEnd = suffix == lineStarts.endIndex ? text.length : lineStarts[suffix] + delta
        let scanStart = lineStarts[first]
        let updated = Self.lineBreaks(in: text, range: scanStart..<scanEnd)
        let shiftedTail = lineStarts[min(suffix + 1, lineStarts.count)...].map { start in start + delta }
        lineStarts = Array(lineStarts[...first]) + updated + shiftedTail
        utf16Length = text.length
    }

    private static func lineBreaks(in text: NSString, range: Range<Int>) -> [Int] {
        guard range.lowerBound < range.upperBound else { return [] }
        var breaks: [Int] = []
        unsafe text.enumerateSubstrings(in: NSRange(range), options: [.byLines, .substringNotRequired]) { _, lineRange, enclosingRange, _ in
            if lineRange.upperBound < enclosingRange.upperBound {
                breaks.append(enclosingRange.upperBound)
            }
        }
        return breaks
    }
}
