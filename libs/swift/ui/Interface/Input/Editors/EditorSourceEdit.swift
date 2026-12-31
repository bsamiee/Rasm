internal import Algorithms
internal import AppKit
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct EditorSourceEdit {
    enum InsertionAffinity { case before, after }

    struct Replacement {
        let range: NSRange
        let text: String
    }

    private let changes: [(replacement: Replacement, inserted: NSRange)]
    let breaksLine: Bool

    init(_ replacements: [Replacement]) {
        let shifts = replacements.reductions(0) { shift, replacement in shift + replacement.text.utf16.count - replacement.range.length }
        changes = zip(replacements, shifts).map { replacement, shift in (replacement, NSRange(location: replacement.range.location + shift, length: replacement.text.utf16.count)) }
        breaksLine = replacements.contains { replacement in replacement.text.utf8.contains(where: \.isLineBreak) }
    }

    static func proposed(_ ranges: [NSRange], _ texts: [String], in length: Int) -> Self? {
        let ordered = zip(ranges, texts).map { range, text in Replacement(range: range, text: text) }.sorted { left, right in left.range.location < right.range.location }
        let isDisjoint = ordered.allSatisfy { change in change.range.clamped(in: length) == change.range } && ordered.adjacentPairs().allSatisfy { left, right in left.range.upperBound <= right.range.location }
        return ranges.count == texts.count && isDisjoint ? Self(ordered) : nil
    }

    var isEmpty: Bool { changes.isEmpty }
    var lengthChange: Int { shift(before: changes.endIndex) }
    var span: NSRange { changes.first.flatMap { first in changes.last.map { last in NSUnionRange(first.replacement.range, last.replacement.range) } } ?? NSRange() }

    private func shift(before index: Int) -> Int { changes[..<index].last.map { change in change.inserted.upperBound - change.replacement.range.upperBound } ?? 0 }

    // --- [APPLICATION]

    func applying(to text: String) -> String { isEmpty ? text : (text as NSString).replacingCharacters(in: span, with: replacement(in: text as NSString)) }

    func replacement(in text: NSString) -> String {
        zip([span.location] + changes.map(\.replacement.range.upperBound), changes).map { start, change in
            text.substring(with: NSRange(start..<change.replacement.range.location)) + change.replacement.text
        }.joined()
    }

    func inverted(in text: String) -> Self {
        let source = text as NSString
        return Self(changes.map { change in Replacement(range: change.inserted, text: source.substring(with: change.replacement.range)) })
    }

    func effective(in text: String) -> Self {
        let source = text as NSString
        return Self(changes.map(\.replacement).filter { change in !source.substring(with: change.range).hasSameBytes(as: change.text) })
    }

    @MainActor func apply(to storage: NSTextStorage) -> Bool {
        let isValid = !isEmpty && changes.allSatisfy { change in change.replacement.range.clamped(in: storage.length) == change.replacement.range }
        (isValid ? changes : []).reversed().forEach { change in storage.replaceCharacters(in: change.replacement.range, with: change.replacement.text) }
        return isValid
    }

    // --- [COMPOSITION]

    func followed(by next: Self) -> Self { isEmpty ? next : next.changes.reversed().reduce(self) { whole, change in whole.adding(change.replacement) } }

    private func adding(_ next: Replacement) -> Self {
        let first = changes.partitioningIndex { change in change.inserted.upperBound >= next.range.location }
        let end = changes.partitioningIndex { change in change.inserted.location > next.range.upperBound }
        let touched = changes[first..<end]
        let lower = min(next.range.location, touched.first?.inserted.location ?? .max)
        let upper = max(next.range.upperBound, touched.last?.inserted.upperBound ?? 0)
        let head = touched.first.map { change in (change.replacement.text as NSString).substring(to: next.range.location - lower) } ?? ""
        let tail = touched.last.map { change in (change.replacement.text as NSString).substring(from: change.inserted.length - (upper - next.range.upperBound)) } ?? ""
        let whole = Replacement(range: NSRange((lower - shift(before: first))..<(upper - shift(before: end))), text: head + next.text + tail)
        let kept = whole.range.length == 0 && whole.text.isEmpty ? [] : [whole]
        return Self([changes[..<first].map(\.replacement), kept, changes[end...].map(\.replacement)].flatMap(\.self))
    }

    func isOneCharacter(over inverse: Self) -> Bool {
        !isEmpty && zip(changes, inverse.changes).allSatisfy { change, removed in change.replacement.text.count + removed.replacement.text.count == 1 }
    }

    func joined(to earlier: Self) -> Self? {
        let whole = followed(by: earlier)
        let parts = [changes, earlier.changes].flatMap(\.self).map(\.replacement)
        let isRun = parts.allSatisfy(\.text.isEmpty) || parts.allSatisfy { part in part.range.length == 0 }
        return isRun && changes.count == earlier.changes.count && changes.count == whole.changes.count ? whole : nil
    }

    // --- [TRANSLATION]

    func translate(_ range: NSRange, start: InsertionAffinity = .after) -> NSRange { NSRange(offset(range.lowerBound, affinity: start)..<offset(range.upperBound, affinity: .after)) }

    func translate(_ ranges: RangeSet<Int>) -> RangeSet<Int> { RangeSet(ranges.ranges.map { range in offset(range.lowerBound, affinity: .before)..<offset(range.upperBound, affinity: .after) }) }

    func translate(_ folds: Set<Range<Int>>) -> Set<Range<Int>> {
        Set(
            folds.compactMap { fold in
                let (start, end) = (offset(fold.lowerBound), offset(fold.upperBound))
                return start < end ? start..<end : nil
            })
    }

    func offset(_ offset: Int, affinity: InsertionAffinity = .after) -> Int {
        let index = changes.partitioningIndex { change in affinity == .before ? change.replacement.range.location >= offset : change.replacement.range.location > offset }
        return changes[..<index].last.map { change in
            offset < change.replacement.range.upperBound ? change.inserted.location : offset + shift(before: index)
        } ?? offset
    }

    func following(_ range: NSRange, documentLength: Int) -> NSRange? {
        let index = changes.partitioningIndex { change in change.replacement.range.upperBound > range.location }
        let isUntouched = index == changes.endIndex || changes[index].replacement.range.location >= range.upperBound
        let moved = breaksLine ? (isUntouched ? NSRange(location: range.location + shift(before: index), length: range.length) : nil) : translate(range)
        return moved.flatMap { moved in moved.length > 0 && moved.clamped(in: documentLength) == moved ? moved : nil }
    }

    // --- [LINES]

    func regions(in index: CodeLineIndex) -> [(inserted: Range<Int>, lengthChange: Int)] {
        let lines = changes.map { change in
            (first: index.lineIndex(atUTF16Offset: change.replacement.range.location), last: index.lineIndex(atUTF16Offset: change.replacement.range.upperBound))
        }
        return Array(zip(changes, lines)).chunked { left, right in right.1.first <= left.1.last + 3 }.map { group in
            let inserted = group[group.startIndex].0.inserted.location..<group[group.index(before: group.endIndex)].0.inserted.upperBound
            return (inserted, group.reduce(0) { sum, entry in sum + entry.0.inserted.length - entry.0.replacement.range.length })
        }
    }

    func changedLines(from old: CodeLineIndex, to new: CodeLineIndex) -> RangeSet<Int> { RangeSet(regions(in: old).map { region in new.wholeLines(region.inserted) }) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSRange {
    func clamped(in length: Int) -> NSRange? { (0...length).contains(location) ? NSRange(location: location, length: min(max(0, self.length), length - location)) : nil }

    func shifted(by offset: Int) -> NSRange { NSRange(location: location + offset, length: length) }
}

extension RandomAccessCollection {
    func overlapping(_ range: NSRange, at place: (Element) -> NSRange) -> SubSequence {
        let start = partitioningIndex { element in place(element).upperBound > range.location }
        return self[start...].prefix { element in place(element).location < range.upperBound }
    }
}

extension NSString { func isScalarBoundary(_ offset: Int) -> Bool { offset == length || !UTF16.isTrailSurrogate(character(at: offset)) } }

extension String { func hasSameBytes(as other: String) -> Bool { isTriviallyIdentical(to: other) || utf8.elementsEqual(other.utf8) } }
