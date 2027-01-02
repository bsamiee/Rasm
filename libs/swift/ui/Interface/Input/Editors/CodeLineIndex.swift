internal import Algorithms
internal import Foundation
internal import _RopeModule

// --- [TYPES] ---------------------------------------------------------------------------

struct CodeLineIndex: Equatable, Sendable {
    private var rope: Rope<LineBlock>

    init(text: String = "") {
        rope = Rope(LineBlock(lengths: [0]))
        let source = text as NSString
        update(text: source, editedRange: NSRange(location: 0, length: source.length), changeInLength: source.length)
    }

    var lineCount: Int { rope.count(in: LineCountMetric()) }
    var utf16Length: Int { rope.count(in: UTF16Metric()) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rope.isIdentical(to: rhs.rope) || (lhs.lineCount == rhs.lineCount && lhs.utf16Length == rhs.utf16Length && lhs.rope.lazy.flatMap(\.lengths).elementsEqual(rhs.rope.lazy.flatMap(\.lengths)))
    }

    // --- [EDITS]

    func applying(_ edit: EditorSourceEdit, to text: NSString) -> Self {
        edit.regions(in: self).reduce(into: self) { index, region in index.update(text: text, editedRange: NSRange(region.inserted), changeInLength: region.lengthChange) }
    }

    private mutating func update(text: NSString, editedRange: NSRange, changeInLength delta: Int) {
        let firstLine = lineIndex(atUTF16Offset: max(0, editedRange.location - 1))
        let regionStart = lineStart(forLine: firstLine)
        let oldEnd = editedRange.upperBound - delta
        let nextLine = oldEnd + 1 < utf16Length ? lineIndex(atUTF16Offset: oldEnd + 1) + 1 : lineCount
        let boundary = regionEnd(before: nextLine, after: regionStart, in: text, changeInLength: delta)
        let splitsBreak = boundary > regionStart && boundary < text.length && text.character(at: boundary - 1) == 0x0D && text.character(at: boundary) == 0x0A
        let lastLine = splitsBreak ? min(lineCount, nextLine + 1) : nextLine
        let region = regionStart..<regionEnd(before: lastLine, after: regionStart, in: text, changeInLength: delta)
        let lengths = Self.lengths(of: text, in: region, endsDocument: lastLine == lineCount)
        rope.replaceSubrange(firstLine..<lastLine, in: LineCountMetric(), with: lengths.chunks(ofCount: LineBlock.maxCount).map { chunk in LineBlock(lengths: chunk) })
    }

    private func regionEnd(before line: Int, after start: Int, in text: NSString, changeInLength delta: Int) -> Int {
        line < lineCount ? min(text.length, max(start, lineStart(forLine: line) + delta)) : text.length
    }

    private static func lengths(of text: NSString, in region: Range<Int>, endsDocument: Bool) -> [Int] {
        let lines = Array(
            sequence(state: region.isEmpty ? nil : region.lowerBound) { cursor -> (length: Int, isTerminated: Bool)? in
                let start = cursor
                return start.flatMap { start in
                    var (next, contentsEnd) = (start, start)
                    unsafe text.getLineStart(nil, end: &next, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
                    let end = min(next, region.upperBound)
                    cursor = end > start && end < region.upperBound ? end : nil
                    return end > start ? (end - start, contentsEnd < end) : nil
                }
            })
        return lines.map(\.length) + (endsDocument && lines.last?.isTerminated != false ? [0] : [])
    }

    // --- [POSITIONS]

    func lineStart(forLine line: Int) -> Int { lineRange(forLine: line).location }

    func lineIndex(atUTF16Offset offset: Int) -> Int {
        switch offset {
        case ...0: return 0
        case utf16Length...: return lineCount - 1
        default:
            let (index, remaining) = rope.find(at: offset, in: UTF16Metric(), preferEnd: false)
            return rope.offset(of: index, in: LineCountMetric()) + rope[index].lineOffset(containingUTF16: remaining)
        }
    }

    func lineRange(forLine line: Int) -> NSRange {
        let clamped = min(max(line, 0), lineCount - 1)
        let (index, local) = rope.find(at: clamped, in: LineCountMetric(), preferEnd: false)
        let block = rope[index]
        let start = rope.offset(of: index, in: UTF16Metric()) + block.prefixUTF16(upTo: local)
        return NSRange(location: start, length: block.lengths[local])
    }

    func position(atUTF16Offset offset: Int) -> CodeLinePosition {
        let line = lineIndex(atUTF16Offset: offset)
        return CodeLinePosition(line: line, column: min(max(offset, 0), utf16Length) - lineStart(forLine: line))
    }

    func utf16Offset(at position: CodeLinePosition) -> Int {
        let range = lineRange(forLine: position.line)
        return range.location + min(position.column, range.length)
    }
}

extension CodeLineIndex {
    func covering(_ selections: [NSRange]) -> RangeSet<Int> {
        RangeSet(
            selections.map { range in
                let first = lineIndex(atUTF16Offset: range.location)
                let last = lineIndex(atUTF16Offset: max(range.location, range.upperBound - 1))
                return first..<(last + 1)
            })
    }

    func wholeLines(_ range: Range<Int>) -> Range<Int> {
        lineStart(forLine: lineIndex(atUTF16Offset: range.lowerBound))..<lineRange(forLine: lineIndex(atUTF16Offset: max(range.lowerBound, range.upperBound - 1))).upperBound
    }

    func completeLineFolds(_ folds: Set<Range<Int>>) -> Set<Range<Int>> {
        Set(
            folds.compactMap { fold in
                let first = lineRange(forLine: lineIndex(atUTF16Offset: fold.lowerBound)).location
                let last = lineRange(forLine: lineIndex(atUTF16Offset: fold.upperBound - 1)).upperBound
                return first > 0 && last > first ? first..<last : nil
            })
    }

    func moving(_ position: EditorSession.Position, down: Bool, in text: String) -> (change: EditorChange, position: EditorSession.Position) {
        let source = text as NSString
        let lastLine = lineCount - (lineCount > 1 && lineStart(forLine: lineCount - 1) == utf16Length ? 2 : 1)
        let moves = covering(position.ranges).ranges.compactMap { block -> (slots: Range<Int>, order: [Int])? in
            let lines = block.clamped(to: 0..<(lastLine + 1))
            let step: (isMovable: Bool, slots: Range<Int>, order: [Int]) =
                down
                ? (block.upperBound <= lastLine, lines.lowerBound..<(lines.upperBound + 1), [lines.upperBound] + Array(lines))
                : (lines.lowerBound > 0 && !lines.isEmpty, (lines.lowerBound - 1)..<lines.upperBound, Array(lines) + [lines.lowerBound - 1])
            return step.isMovable ? (step.slots, step.order) : nil
        }
        let edit = EditorSourceEdit(
            moves.map { slots, order in
                let parts = slots.map { line -> (body: String, ending: String) in
                    let range = lineRange(forLine: line)
                    var end = range.upperBound
                    unsafe source.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: range.location, length: 0))
                    return (source.substring(with: NSRange(range.location..<end)), source.substring(with: NSRange(end..<range.upperBound)))
                }
                let lines = zip(order, slots).map { line, slot in parts[line - slots.lowerBound].body + parts[slot - slots.lowerBound].ending }
                return .init(range: NSRange(lineStart(forLine: slots.lowerBound)..<lineRange(forLine: slots.upperBound - 1).upperBound), text: lines.joined())
            })
        let next = edit.applying(to: text)
        let index = applying(edit, to: next as NSString)
        let destinations = Dictionary(uniqueKeysWithValues: moves.flatMap { slots, order in zip(order, slots) })
        func moved(_ offset: Int, isEnd: Bool) -> Int {
            let line = lineIndex(atUTF16Offset: max(0, offset - (isEnd ? 1 : 0)))
            return index.utf16Offset(at: CodeLinePosition(line: destinations[line] ?? line, column: offset - lineStart(forLine: line)))
        }
        let selections = position.selections.map { selection in
            var next = selection
            next.ranges = selection.ranges.map { range in
                let (start, end) = (moved(range.location, isEnd: false), moved(range.upperBound, isEnd: range.length > 0))
                return NSRange(min(start, end)..<max(start, end))
            }
            next.secondary = selection.secondary.map { offset in moved(offset, isEnd: false) }
            return next
        }
        let folds = position.folds.compactMap { fold -> Range<Int>? in
            let lines = (lineIndex(atUTF16Offset: fold.lowerBound)...lineIndex(atUTF16Offset: fold.upperBound - 1)).map { line in destinations[line] ?? line }
            let (start, end) = (moved(fold.lowerBound, isEnd: false), moved(fold.upperBound, isEnd: true))
            return lines.adjacentPairs().allSatisfy { line, following in following == line + 1 } && start < end ? start..<end : nil
        }
        return (EditorChange(edit: edit, text: next, lines: index), EditorSession.Position(folds: Set(folds)).selecting(selections, in: next))
    }
}

public struct CodeLinePosition: Hashable, Sendable {
    public let line: Int
    public let column: Int

    public init(line: Int, column: Int) {
        self.line = max(0, line)
        self.column = max(0, column)
    }
}

private struct LineSummary: RopeSummary {
    static let maxNodeSize = 16
    static let zero = Self(lineCount: 0, utf16Length: 0)

    var lineCount: Int
    var utf16Length: Int

    var isZero: Bool { lineCount == 0 && utf16Length == 0 }

    mutating func add(_ other: Self) {
        lineCount += other.lineCount
        utf16Length += other.utf16Length
    }

    mutating func subtract(_ other: Self) {
        lineCount -= other.lineCount
        utf16Length -= other.utf16Length
    }
}

private struct LineBlock: RopeElement, Equatable, Sendable {
    static let maxCount = 64
    static let minCount = 32

    let lengths: [Int]
    let summary: LineSummary

    init(lengths: some Collection<Int>) {
        self.lengths = Array(lengths)
        summary = LineSummary(lineCount: lengths.count, utf16Length: lengths.reduce(0) { sum, length in sum + length })
    }

    var isEmpty: Bool { lengths.isEmpty }
    var isUndersized: Bool { lengths.count < Self.minCount }

    func invariantCheck() {}

    mutating func split(at index: Int) -> Self {
        let right = Self(lengths: lengths[index...])
        self = Self(lengths: lengths[..<index])
        return right
    }

    mutating func rebalance(nextNeighbor right: inout Self) -> Bool {
        let combined = lengths + right.lengths
        let middle = combined.count <= Self.maxCount ? combined.count : combined.count / 2
        (self, right) = (Self(lengths: combined[..<middle]), Self(lengths: combined[middle...]))
        return right.isEmpty
    }

    func prefixUTF16(upTo localLine: Int) -> Int { lengths.prefix(localLine).reduce(0) { sum, length in sum + length } }

    func lineOffset(containingUTF16 offset: Int) -> Int { lengths.lazy.reductions(0, +).dropFirst().prefix { end in end <= offset }.count }
}

private struct LineCountMetric: RopeMetric {
    func size(of summary: LineSummary) -> Int { summary.lineCount }

    func index(at offset: Int, in _: LineBlock) -> Int { offset }
}

private struct UTF16Metric: RopeMetric {
    func size(of summary: LineSummary) -> Int { summary.utf16Length }

    func index(at offset: Int, in element: LineBlock) -> Int { offset >= element.summary.utf16Length ? element.lengths.count : element.lineOffset(containingUTF16: offset) }
}
