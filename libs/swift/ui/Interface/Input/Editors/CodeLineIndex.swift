internal import Algorithms
public import Foundation
internal import _RopeModule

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

struct CodeLineEdit: Equatable, Sendable {
    static let empty = Self(oldLines: 0..<0, newLines: 0..<0, affectedUTF16Range: 0..<0, utf16Delta: 0)

    let oldLines: Range<Int>
    let newLines: Range<Int>
    let affectedUTF16Range: Range<Int>
    let utf16Delta: Int

    var lineDelta: Int { newLines.count - oldLines.count }
}

extension Array where Element == CodeSyntaxSpan {
    func shifted(replacing range: NSRange, delta: Int, documentLength: Int) -> Self {
        let oldUpper = range.upperBound
        return compactMap { span in
            switch (span.range.upperBound <= range.location, span.range.location >= oldUpper) {
            case (true, _): span.range.upperBound <= documentLength ? span : nil
            case (_, true):
                let next = NSRange(location: span.range.location + delta, length: span.range.length)
                return next.location >= 0 && next.upperBound <= documentLength ? CodeSyntaxSpan(range: next, role: span.role) : nil
            default: nil
            }
        }
    }

    func shifted(by edit: EditorSourceEdit, documentLength: Int) -> Self {
        switch edit.isEmpty {
        case true: return self
        case false:
            return compactMap { span in
                edit.shiftedUntouchedRange(span.range, documentLength: documentLength).map { CodeSyntaxSpan(range: $0, role: span.role) }
            }
        }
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

    var lengths: [Int]
    var summary: LineSummary

    var isEmpty: Bool { lengths.isEmpty }
    var isUndersized: Bool { lengths.count < Self.minCount }

    init(lengths: [Int]) {
        self.lengths = lengths
        summary = Self.summarize(lengths)
    }

    static func summarize(_ lengths: [Int]) -> LineSummary { LineSummary(lineCount: lengths.count, utf16Length: lengths.reduce(0, +)) }

    static func chunked(_ lengths: [Int]) -> [Self] {
        switch lengths.count {
        case 0: []
        case ...maxCount: [Self(lengths: lengths)]
        default:
            stride(from: 0, to: lengths.count, by: maxCount).map { start in
                let end = min(start + maxCount, lengths.count)
                return Self(lengths: Array(lengths[start..<end]))
            }
        }
    }

    func invariantCheck() {}

    mutating func split(at index: Int) -> Self {
        let right = Array(lengths[index...])
        lengths.removeSubrange(index...)
        summary = Self.summarize(lengths)
        return Self(lengths: right)
    }

    mutating func rebalance(nextNeighbor right: inout Self) -> Bool {
        let combined = lengths + right.lengths
        switch combined.count {
        case ...Self.maxCount:
            lengths = combined
            summary = Self.summarize(combined)
            right = Self(lengths: [])
            return true
        default:
            let midpoint = combined.count / 2
            lengths = Array(combined[..<midpoint])
            summary = Self.summarize(lengths)
            right = Self(lengths: Array(combined[midpoint...]))
            return false
        }
    }

    func prefixUTF16(upTo localLine: Int) -> Int { lengths.prefix(localLine).reduce(0, +) }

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

struct CodeLineIndex: Equatable, Sendable {
    // --- [STATE]

    private var rope: Rope<LineBlock>

    var lineCount: Int { rope.count(in: LineCountMetric()) }
    var utf16Length: Int { rope.count(in: UTF16Metric()) }

    init(text: String = "") {
        rope = Rope(LineBlock(lengths: [0]))
        let source = text as NSString
        update(text: source, editedRange: NSRange(location: 0, length: source.length))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rope.isIdentical(to: rhs.rope)
            || (lhs.lineCount == rhs.lineCount && lhs.utf16Length == rhs.utf16Length && lhs.rope.lazy.flatMap(\.lengths).elementsEqual(rhs.rope.lazy.flatMap(\.lengths)))
    }

    // --- [MUTATIONS]

    @discardableResult mutating func update(text: NSString, editedRange: NSRange) -> CodeLineEdit {
        update(text: text, editedRange: editedRange, changeInLength: text.length - utf16Length)
    }

    @discardableResult mutating func update(text: NSString, editedRange: NSRange, changeInLength delta: Int) -> CodeLineEdit {
        let clampedStart = min(max(0, editedRange.location), text.length)
        let clampedUpper = min(text.length, clampedStart + max(0, editedRange.length))
        let firstLine = lineIndex(atUTF16Offset: max(0, clampedStart - 1))
        let oldEnd = min(utf16Length, max(0, clampedUpper - delta))
        let baseLastLine = oldEnd + 1 < utf16Length ? min(lineCount, lineIndex(atUTF16Offset: oldEnd + 1) + 1) : lineCount
        let regionStart = lineStart(forLine: firstLine)
        let lastLine =
            baseLastLine < lineCount
            ? {
                let candidateEnd = min(text.length, max(regionStart, lineStart(forLine: baseLastLine) + delta))
                let crossesCRLF = candidateEnd > regionStart && candidateEnd < text.length && text.character(at: candidateEnd - 1) == 0x0D && text.character(at: candidateEnd) == 0x0A
                return crossesCRLF ? min(lineCount, baseLastLine + 1) : baseLastLine
            }()
            : baseLastLine
        let reachesEnd = lastLine >= lineCount
        let regionEnd = reachesEnd ? text.length : min(text.length, max(regionStart, lineStart(forLine: lastLine) + delta))
        let scanned = Self.scanLineLengths(in: text, from: regionStart, to: regionEnd, includeTrailingEmptyLine: reachesEnd)
        rope.replaceSubrange(firstLine..<lastLine, in: LineCountMetric(), with: LineBlock.chunked(scanned))
        return CodeLineEdit(oldLines: firstLine..<lastLine, newLines: firstLine..<(firstLine + scanned.count), affectedUTF16Range: regionStart..<regionEnd, utf16Delta: delta)
    }

    @discardableResult mutating func apply(_ edit: EditorSourceEdit, to text: NSString) -> CodeLineEdit {
        let groups = edit.localizedGroups(in: self)
        switch groups.isEmpty {
        case true: return .empty
        case false:
            let results = groups.map { group in
                update(text: text, editedRange: NSRange(location: group.newRange.lowerBound, length: group.newRange.count), changeInLength: group.delta)
            }
            return results.first.flatMap { first in
                results.last.map { last in
                    let priorLineDelta = results.dropLast().reduce(0) { sum, item in sum + item.lineDelta }
                    let oldUpper = max(first.oldLines.lowerBound, last.oldLines.upperBound - priorLineDelta)
                    let newUpper = max(first.newLines.lowerBound, last.newLines.upperBound)
                    return CodeLineEdit(
                        oldLines: first.oldLines.lowerBound..<oldUpper, newLines: first.newLines.lowerBound..<newUpper,
                        affectedUTF16Range: first.affectedUTF16Range.lowerBound..<max(first.affectedUTF16Range.lowerBound, last.affectedUTF16Range.upperBound),
                        utf16Delta: results.reduce(0) { total, item in total + item.utf16Delta })
                }
            } ?? .empty
        }
    }

    private static func scanLineLengths(in text: NSString, from start: Int, to end: Int, includeTrailingEmptyLine: Bool) -> [Int] {
        switch start {
        case ..<end:
            let steps = sequence(state: (cursor: start, emittedTrailing: false)) { state -> Int? in
                switch state.cursor {
                case ..<end:
                    var (next, contentsEnd) = (0, 0)
                    unsafe text.getLineStart(nil, end: &next, contentsEnd: &contentsEnd, for: NSRange(location: state.cursor, length: 0))
                    let bounded = max(state.cursor + 1, min(next, end))
                    let length = bounded - state.cursor
                    state.cursor = bounded
                    state.emittedTrailing = bounded == end && includeTrailingEmptyLine && contentsEnd < bounded
                    return length
                case _ where state.emittedTrailing:
                    state.emittedTrailing = false
                    return 0
                default: return nil
                }
            }
            return Array(steps)
        default: return includeTrailingEmptyLine ? [0] : []
        }
    }

    // --- [QUERIES]

    func lineStart(forLine line: Int) -> Int {
        let clamped = min(max(line, 0), lineCount - 1)
        let (index, local) = rope.find(at: clamped, in: LineCountMetric(), preferEnd: false)
        return rope.offset(of: index, in: UTF16Metric()) + rope[index].prefixUTF16(upTo: local)
    }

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

    func moving(
        _ selected: RangeSet<Int>, down: Bool, in text: String, selections: [NSRange], folds: Set<Range<Int>>
    ) -> (text: String, selections: [NSRange], folds: Set<Range<Int>>, edit: EditorSourceEdit) {
        let source = text as NSString
        let hasTrailingEmptyLine = lineCount > 1 && lineStart(forLine: lineCount - 1) == utf16Length
        let lastLine = lineCount - (hasTrailingEmptyLine ? 2 : 1)
        let blocks = selected.ranges.filter { block in down ? block.upperBound <= lastLine : block.lowerBound > 0 && block.lowerBound <= lastLine }
        switch blocks.isEmpty {
        case true: return (text, selections, folds, EditorSourceEdit([]))
        case false:
            let moved = blocks.map { block -> (replacement: EditorSourceEdit.Replacement, mapping: [(Int, Int)]) in
                let neighbor = down ? block.upperBound : block.lowerBound - 1
                let slots = min(neighbor, block.lowerBound)..<min(lastLine + 1, max(neighbor + 1, block.upperBound))
                let ordered = down ? [neighbor] + Array(block) : Array(block.lowerBound..<min(block.upperBound, lastLine + 1)) + [neighbor]
                let parts = slots.map { line -> (body: String, ending: String) in
                    let range = lineRange(forLine: line)
                    var end = range.upperBound
                    unsafe source.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: range.location, length: 0))
                    return (body: source.substring(with: NSRange(range.location..<end)), ending: source.substring(with: NSRange(end..<range.upperBound)))
                }
                let spanStart = lineStart(forLine: slots.lowerBound)
                let spanEnd = lineRange(forLine: slots.upperBound - 1).upperBound
                let replacementText = zip(ordered, slots).map { sourceLine, targetSlot in
                    parts[sourceLine - slots.lowerBound].body + parts[targetSlot - slots.lowerBound].ending
                }.joined()
                return (EditorSourceEdit.Replacement(range: NSRange(spanStart..<spanEnd), text: replacementText), Array(zip(ordered, slots)))
            }
            let edit = EditorSourceEdit(moved.map(\.replacement))
            let next = edit.applying(to: text)
            var index = self
            index.apply(edit, to: next as NSString)
            let destinations = Dictionary(uniqueKeysWithValues: moved.flatMap(\.mapping))
            let offset = { (position: Int, isEnd: Bool) in
                let line = lineIndex(atUTF16Offset: max(0, position - (isEnd ? 1 : 0)))
                let target = destinations[line] ?? line
                return index.utf16Offset(at: CodeLinePosition(line: target, column: position - lineStart(forLine: line)))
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
            return (next, movedSelections, movedFolds, edit)
        }
    }

    static func utf8Offset(forUTF16Offset offset: Int, in text: String) -> Int {
        let clamped = min(max(0, offset), text.utf16.count)
        let index = String.Index(utf16Offset: clamped, in: text)
        return index.samePosition(in: text.utf8).map { text.utf8.distance(from: text.utf8.startIndex, to: $0) }
            ?? text.utf8.distance(from: text.utf8.startIndex, to: text.unicodeScalars.index(before: index))
    }

    static func utf16Offset(forUTF8Offset offset: Int, in text: String) -> Int {
        let clamped = min(max(0, offset), text.utf8.count)
        let index = String.Index(utf8Offset: clamped, in: text)
        return index.samePosition(in: text.utf16).map { text.utf16.distance(from: text.utf16.startIndex, to: $0) }
            ?? text.utf16.distance(from: text.utf16.startIndex, to: text.unicodeScalars.index(before: index))
    }

    static func utf8Range(forUTF16Range range: NSRange, in text: String) -> Range<Int>? {
        let length = text.utf16.count
        return range.location >= 0 && range.length >= 0 && range.upperBound <= length
            ? utf8Offset(forUTF16Offset: range.location, in: text)..<utf8Offset(forUTF16Offset: range.upperBound, in: text) : nil
    }

    static func utf16Range(forUTF8Range range: Range<Int>, in text: String) -> NSRange? {
        let length = text.utf8.count
        return range.lowerBound >= 0 && range.upperBound <= length
            ? NSRange(utf16Offset(forUTF8Offset: range.lowerBound, in: text)..<utf16Offset(forUTF8Offset: range.upperBound, in: text)) : nil
    }
}
