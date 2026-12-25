internal import Algorithms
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

@MainActor @Observable public final class LogOutput<ID: Hashable & Sendable> {
    struct Row: Identifiable {
        let number: Int
        let line: LogLine<ID>

        var id: ID { line.id }
    }

    struct Selection: Equatable {
        let anchor: Int
        let focus: Int

        var rows: Range<Int> { min(anchor, focus)..<max(anchor, focus) + 1 }
    }

    struct Block: Identifiable, Equatable {
        let id: Int
        let query: String
        var lines: [Row] = []
        var matches: [Row] = []
        var errors: [Row] = []

        var numbers: Range<Int> { (lines.first?.number ?? 0)..<(lines.last?.number ?? -1) + 1 }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.query == rhs.query && lhs.lines.count == rhs.lines.count }
    }

    private(set) var blocks = [Block(id: 0, query: "")]
    private(set) var selection: Selection?
    public private(set) var count = 0
    public private(set) var matchCount = 0
    public var query = "" { didSet { rematch(within: query.contains(oldValue) ? \.matches : \.lines) } }
    public let capacity: Int
    private let blockSize: Int
    @ObservationIgnored private var received = 0

    public init(capacity: Int = 100_000) {
        self.capacity = max(1, capacity)
        blockSize = min(256, max(1, capacity / 4))
    }

    public var isEmpty: Bool { blocks.allSatisfy { block in block.lines.isEmpty } }
    public var lines: [LogLine<ID>] { blocks.flatMap { block in block.lines.map(\.line) } }
    public var selectedLines: [LogLine<ID>] {
        let selected = selection?.rows ?? 0..<0
        return blocks.lazy.filter { $0.numbers.overlaps(selected) }.flatMap { block in block.matches.filter { selected.contains($0.number) }.map(\.line) }
    }

    public func append(_ line: LogLine<ID>) { append(contentsOf: CollectionOfOne(line)) }

    public func append(contentsOf lines: some Sequence<LogLine<ID>>) {
        let arrivals = zip(received..., lines).map(Row.init)
        received += arrivals.count
        let room = blockSize - blocks[blocks.endIndex - 1].lines.count
        extend(by: arrivals.prefix(room))
        arrivals.dropFirst(room).chunks(ofCount: blockSize).forEach { chunk in
            blocks.append(Block(id: blocks[blocks.endIndex - 1].id + 1, query: query))
            extend(by: chunk)
        }
        let excess = count - capacity
        retire(Array(blocks.lazy.reductions(0) { total, block in total + block.lines.count }.prefix { $0 < excess }).count)
    }

    public func removeAll() { (blocks, count, matchCount, selection) = ([Block(id: blocks[blocks.endIndex - 1].id + 1, query: query)], 0, 0, nil) }

    private func extend(by arrivals: ArraySlice<Row>) {
        let matches = arrivals.filter(isMatch)
        let last = blocks.endIndex - 1
        blocks[last].lines += arrivals
        blocks[last].matches += matches
        blocks[last].errors += matches.filter(\.isError)
        (count, matchCount) = (count + arrivals.count, matchCount + matches.count)
    }

    private func retire(_ oldest: Int) {
        (count, matchCount) = blocks.prefix(oldest).reduce((count, matchCount)) { totals, block in (totals.0 - block.lines.count, totals.1 - block.matches.count) }
        blocks.removeFirst(oldest)
        dropEmptySelection()
    }

    private func isMatch(_ row: Row) -> Bool { query.isEmpty || row.line.text.localizedStandardContains(query) }

    private func rematch(within candidates: KeyPath<Block, [Row]>) {
        blocks = blocks.map { block in
            let matches = block[keyPath: candidates].filter(isMatch)
            return Block(id: block.id, query: query, lines: block.lines, matches: matches, errors: matches.filter(\.isError))
        }
        matchCount = blocks.reduce(0) { total, block in total + block.matches.count }
        dropEmptySelection()
    }

    // --- [SELECTION]

    public func selectAll() {
        let ends = (blocks.lazy.compactMap(\.matches.first).first, blocks.lazy.reversed().compactMap(\.matches.last).first)
        switch ends {
        case (let first?, let last?): select(from: first.number, to: last.number)
        case (nil, _), (_, nil): deselectAll()
        }
    }

    public func deselectAll() { selection = nil }

    func select(from anchor: Int, to focus: Int) { selection = Selection(anchor: anchor, focus: focus) }

    func stepSelection(by offset: Int, extending: Bool) -> ID? {
        let next = selection.flatMap { selection in row(offset, from: selection.focus).map { row in (row: row, anchor: extending ? selection.anchor : row.number) } }
        selection = next.map { next in Selection(anchor: next.anchor, focus: next.row.number) } ?? selection
        return next?.row.id
    }

    private func row(_ offset: Int, from number: Int) -> Row? {
        switch offset > 0 {
        case true: blocks.firstNonNil { (block: Block) -> Row? in block.numbers.upperBound > number ? block.matches.first { row in row.number > number } : nil }
        case false: blocks.reversed().firstNonNil { (block: Block) -> Row? in block.numbers.lowerBound < number ? block.matches.last { row in row.number < number } : nil }
        }
    }

    private func dropEmptySelection() {
        let selected = selection?.rows ?? 0..<0
        selection = blocks.contains { block in block.numbers.overlaps(selected) && block.matches.contains { selected.contains($0.number) } } ? selection : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogOutput.Row { fileprivate var isError: Bool { line.level == .error } }
