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
            (0..<length).contains(span.range.location) && (1...length - span.range.location).contains(span.range.length)
                && [span.range.lowerBound, span.range.upperBound].allSatisfy { offset in String.Index(utf16Offset: offset, in: source).samePosition(in: source.unicodeScalars) != nil }
        }
        let priority = valid.sorted { first, second in first.range.location < second.range.location }.reversed()
        let resolved = priority.reduce(into: (covered: RangeSet<Int>(), spans: [CodeSyntaxSpan]())) { resolved, span in
            let region = span.range.lowerBound..<span.range.upperBound
            let uncovered = RangeSet(region).subtracting(resolved.covered)
            resolved.spans.append(contentsOf: uncovered.ranges.map { CodeSyntaxSpan(range: NSRange($0), role: span.role) })
            resolved.covered.insert(contentsOf: region)
        }
        self.source = source
        renderingSpans = resolved.spans.sorted { first, second in first.range.location < second.range.location }.chunked { first, next in
            first.role == next.role && first.range.upperBound == next.range.location
        }.compactMap { run in run.first.flatMap { first in run.last.map { last in CodeSyntaxSpan(range: NSUnionRange(first.range, last.range), role: first.role) } } }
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
        let first = lineIndex(atUTF16Offset: max(0, editedRange.location - 1)) + 1
        let oldEnd = editedRange.upperBound - shift
        let last = lineStarts.partitioningIndex { start in start - 1 > oldEnd }
        let suffix = lineStarts[last...].map { $0 + shift }
        let inserted = sequence(first: lineStarts[first - 1]) { start in
            switch start {
            case ..<text.length:
                var (next, contentsEnd) = (0, 0)
                unsafe text.getLineStart(nil, end: &next, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
                return contentsEnd < next ? next : nil
            default: return nil
            }
        }.dropFirst().prefix { start in suffix.first.map { start < $0 } ?? true }
        lineStarts.replaceSubrange(first..., with: Array(inserted) + suffix)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CodeLineIndex {
    func covering(_ selections: [NSRange]) -> RangeSet<Int> {
        RangeSet(
            selections.map { range in
                let first = lineIndex(atUTF16Offset: range.location)
                let last = lineIndex(atUTF16Offset: max(range.location, range.upperBound - 1))
                return first..<(last + 1)
            })
    }

    func completeLineFolds(_ folds: Set<Range<Int>>) -> Set<Range<Int>> {
        Set(
            folds.compactMap { fold in
                let first = lineRange(forLine: lineIndex(atUTF16Offset: fold.lowerBound)).location
                let last = lineRange(forLine: lineIndex(atUTF16Offset: fold.upperBound - 1)).upperBound
                return first > 0 && last > first ? first..<last : nil
            })
    }

    func moving(_ selected: RangeSet<Int>, down: Bool, in text: String, selections: [NSRange], folds: Set<Range<Int>>) -> (text: String, selections: [NSRange], folds: Set<Range<Int>>) {
        let source = text as NSString
        let lastLine = lineCount - (lineStarts.last == utf16Length && lineCount > 1 ? 2 : 1)
        let indices = 0...lastLine
        let blocks = selected.ranges.filter { block in down ? block.upperBound <= lastLine : block.lowerBound > 0 && block.lowerBound <= lastLine }
        let changes = Dictionary(
            uniqueKeysWithValues: blocks.flatMap { block in
                let neighbor = down ? block.upperBound : block.lowerBound - 1
                let slots = min(neighbor, block.lowerBound)..<min(lastLine + 1, max(neighbor + 1, block.upperBound))
                let lines = down ? [neighbor] + Array(block) : Array(block.lowerBound..<min(block.upperBound, lastLine + 1)) + [neighbor]
                return Array(zip(slots, lines))
            })
        let order = indices.map { changes[$0] ?? $0 }
        let parts = indices.map { line in
            let range = lineRange(forLine: line)
            var end = range.upperBound
            unsafe source.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: range.location, length: 0))
            return (body: source.substring(with: NSRange(range.location..<end)), ending: source.substring(with: NSRange(end..<range.upperBound)))
        }
        let next = zip(order, parts).map { line, slot in parts[line].body + slot.ending }.joined()
        let index = Self(text: next)
        let destinations = Dictionary(uniqueKeysWithValues: zip(order, indices))
        let offset = { (position: Int, isEnd: Bool) in
            let line = lineIndex(atUTF16Offset: max(0, position - (isEnd ? 1 : 0)))
            let target = destinations[line] ?? line
            return index.lineStarts[target] + min(position - lineStarts[line], index.lineRange(forLine: target).length)
        }
        let movedSelections = selections.map { range in
            let start = offset(range.location, false)
            let end = offset(range.upperBound, range.length > 0)
            return NSRange(min(start, end)..<max(start, end))
        }
        let movedFolds = Set(
            folds.compactMap { fold in
                let first = lineIndex(atUTF16Offset: fold.lowerBound)
                let last = lineIndex(atUTF16Offset: fold.upperBound - 1)
                let mapped = (first...last).map { line in destinations[line] ?? line }
                let start = offset(fold.lowerBound, false)
                let end = offset(fold.upperBound, true)
                return mapped.adjacentPairs().allSatisfy { first, next in next == first + 1 } && start < end ? start..<end : nil
            })
        return (next, movedSelections, movedFolds)
    }
}
