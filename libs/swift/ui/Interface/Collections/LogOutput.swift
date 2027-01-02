internal import Algorithms
internal import DequeModule
public import Foundation
internal import MemberwiseInit
public import Observation

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LogLine<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public enum Level: Hashable, CaseIterable, Sendable {
        case output
        case error
        case system
    }

    public let id: ID
    public let text: String
    @Init(default: Level.output) public let level: Level
    @Init(default: nil) public let timestamp: Date?
}

struct LogBuffer<Row: Identifiable> {
    private(set) var rows = Deque<Row>()
    var selection: Row.ID?

    mutating func receive(_ entries: [Row], capacity: Int) {
        rows.prepend(contentsOf: entries.reversed())
        rows.removeLast(max(0, rows.count - max(0, capacity)))
        selection = selection.flatMap { selected in rows.contains { $0.id == selected } ? selected : nil }
    }

    mutating func clear() { self = Self() }
}

@MainActor @Observable public final class LogOutput<ID: Hashable & Sendable> {
    struct Row: Identifiable, Sendable {
        let number: Int
        let line: LogLine<ID>

        var id: Int { number }
    }

    struct Selection: Equatable, Sendable {
        let anchor: Int
        let focus: Int

        var rows: Range<Int> { min(anchor, focus)..<max(anchor, focus) + 1 }
    }

    struct Pattern: Equatable, Sendable {
        let query: String
        private let locale: Locale?

        init(_ query: String = "") { (self.query, locale) = (query, query.isEmpty ? nil : .current) }

        func matches(_ row: Row) -> Bool { query.isEmpty || row.line.text.localizedStandardContains(query) }
    }

    struct Block: Identifiable, Sendable {
        let id: Int
        var revision = 0
        var lines: [Row] = []
        var matches: [Row] = []
        var errors: [Row] = []

        var numbers: Range<Int> { lines.first.map { first in first.number..<first.number + lines.count } ?? 0..<0 }
    }

    struct Transcript: Sendable {
        private(set) var blocks: Deque<Block> = []
        private(set) var pattern = Pattern()
        private(set) var selection: Selection?
        private(set) var count = 0
        private(set) var matchCount = 0
        private var received = 0
        private var opened = 0
        private var revision = 0

        var blockIDs: Range<Int> { opened - blocks.count..<opened }

        subscript(block id: Int) -> Block? { blockIDs.contains(id) ? blocks[id - blockIDs.lowerBound] : nil }

        // --- [BUFFER]

        mutating func append(_ lines: some Sequence<LogLine<ID>>, within capacity: Int, by blockSize: Int) {
            match(Pattern(pattern.query))
            var arrivals = lines.makeIterator()
            while let first = arrivals.next() {
                let room = blockSize - (blocks.last?.lines.count ?? blockSize)
                let arriving = room == 0 ? [Block(id: opened)] : []
                blocks += arriving
                opened += arriving.count
                let chunk = sequence(first: first) { _ in arrivals.next() }.prefix(room == 0 ? blockSize : room)
                let rows = zip(received..., chunk).map(Row.init)
                let evicted = count + rows.count > capacity ? blocks.popFirst() : nil
                let matches = pattern.query.isEmpty ? rows : rows.filter(pattern.matches)
                (received, revision) = (received + rows.count, revision + 1)
                (count, matchCount) = (count + rows.count - (evicted?.lines.count ?? 0), matchCount + matches.count - (evicted?.matches.count ?? 0))
                let last = blocks.endIndex - 1
                blocks[last].lines += rows
                blocks[last].matches += matches
                blocks[last].errors += matches.filter { $0.line.level == .error }
                blocks[last].revision = revision
            }
            settle()
        }

        mutating func match(_ next: Pattern) {
            let stale = pattern == next ? 0..<0 : blocks.indices
            pattern = next
            revision += stale.isEmpty ? 0 : 1
            stale.forEach { index in
                let matches = next.query.isEmpty ? blocks[index].lines : blocks[index].lines.filter(next.matches)
                matchCount += matches.count - blocks[index].matches.count
                blocks[index].errors = matches.filter { $0.line.level == .error }
                (blocks[index].matches, blocks[index].revision) = (matches, revision)
            }
            settle()
        }

        mutating func removeAll() { (blocks, selection, count, matchCount) = ([], nil, 0, 0) }

        // --- [SELECTION]

        mutating func select(_ next: Selection?) {
            selection = next
            settle()
        }

        mutating func selectAll() { select(Selection(anchor: 0, focus: received)) }

        mutating func step(by offset: Int, extending: Bool) -> Int? {
            let next = selection.flatMap { held in
                (offset > 0 ? row(from: held.focus + 1) : row(before: held.focus)).map { row in Selection(anchor: extending ? held.anchor : row.number, focus: row.number) }
            }
            selection = next ?? selection
            return next?.focus
        }

        func row(from number: Int) -> Row? {
            blocks[blocks.partitioningIndex { $0.numbers.upperBound > number }...].firstNonNil { block in block.matches[block.matches.partitioningIndex { $0.number >= number }...].first }
        }

        private func row(before number: Int) -> Row? {
            blocks[..<blocks.partitioningIndex { $0.numbers.lowerBound >= number }].reversed().firstNonNil { block in block.matches[..<block.matches.partitioningIndex { $0.number >= number }].last }
        }

        private mutating func settle() {
            selection = selection.flatMap { held in
                switch (row(from: held.rows.lowerBound)?.number, row(before: held.rows.upperBound)?.number) {
                case (let first?, let last?) where first <= last: held.anchor <= held.focus ? Selection(anchor: first, focus: last) : Selection(anchor: last, focus: first)
                case (.some, _), (nil, _): nil
                }
            }
        }
    }

    private(set) var transcript = Transcript()
    public let capacity: Int
    private let blockSize: Int

    @ObservationIgnored private var localeChange: NotificationCenter.ObservationToken?

    public init(capacity: Int = 100_000, blockSize: Int? = nil) {
        self.capacity = max(1, capacity)
        self.blockSize = min(max(1, blockSize ?? min(256, capacity / 4)), self.capacity)
    }

    public var count: Int { transcript.count }
    public var matchCount: Int { transcript.matchCount }
    public var isEmpty: Bool { count == 0 }
    public var lines: [LogLine<ID>] { transcript.blocks.flatMap { block in block.lines.map(\.line) } }
    public var selectedLines: [LogLine<ID>] { selectedRows.joined().map(\.line) }

    public var query: String {
        get { transcript.pattern.query }
        set {
            transcript.match(Pattern(newValue))
            localeChange =
                newValue.isEmpty ? nil : localeChange ?? NotificationCenter.default.addObserver(of: Locale.self, for: .currentLocaleDidChange) { [weak self] _ in self?.query = self?.query ?? "" }
        }
    }

    var selectedRows: [[Row]] {
        let selected = transcript.selection?.rows ?? 0..<0
        return transcript.blocks.lazy.filter { $0.numbers.overlaps(selected) }.map { block in block.matches.filter { selected.contains($0.number) } }
    }

    public func append(contentsOf lines: some Sequence<LogLine<ID>>) { transcript.append(lines, within: capacity, by: blockSize) }

    public func removeAll() { transcript.removeAll() }
    public func selectAll() { transcript.selectAll() }
    public func deselectAll() { select(nil) }

    func select(_ next: Selection?) { transcript.select(next) }
    func stepSelection(by offset: Int, extending: Bool) -> Int? { transcript.step(by: offset, extending: extending) }
}
