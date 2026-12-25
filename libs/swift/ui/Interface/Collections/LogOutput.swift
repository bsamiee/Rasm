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
    struct Block: Identifiable, Equatable {
        let id: Int
        let query: String
        var lines: [LogLine<ID>] = []
        var matches: [LogLine<ID>] = []

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.query == rhs.query && lhs.lines.count == rhs.lines.count }
    }

    private(set) var blocks = [Block(id: 0, query: "")]
    public private(set) var count = 0
    public private(set) var matchCount = 0
    public var query = "" { didSet { rematch(within: query.contains(oldValue) ? \.matches : \.lines) } }
    public let capacity: Int
    private let blockSize: Int

    public init(capacity: Int = 100_000) {
        self.capacity = max(1, capacity)
        blockSize = min(256, max(1, capacity / 4))
    }

    public var isEmpty: Bool { blocks.allSatisfy { block in block.lines.isEmpty } }
    public var lines: [LogLine<ID>] { blocks.flatMap(\.lines) }

    public func append(_ line: LogLine<ID>) { append(contentsOf: CollectionOfOne(line)) }

    public func append(contentsOf lines: some Sequence<LogLine<ID>>) {
        let arrivals = Array(lines)
        let room = blockSize - blocks[blocks.endIndex - 1].lines.count
        extend(by: arrivals.prefix(room))
        arrivals.dropFirst(room).chunks(ofCount: blockSize).forEach { chunk in
            blocks.append(Block(id: blocks[blocks.endIndex - 1].id + 1, query: query))
            extend(by: chunk)
        }
        let excess = count - capacity
        retire(Array(blocks.lazy.reductions(0) { total, block in total + block.lines.count }.prefix { $0 < excess }).count)
    }

    public func removeAll() { (blocks, count, matchCount) = ([Block(id: blocks[blocks.endIndex - 1].id + 1, query: query)], 0, 0) }

    private func extend(by arrivals: ArraySlice<LogLine<ID>>) {
        let matches = arrivals.filter(isMatch)
        let last = blocks.endIndex - 1
        blocks[last].lines += arrivals
        blocks[last].matches += matches
        (count, matchCount) = (count + arrivals.count, matchCount + matches.count)
    }

    private func retire(_ oldest: Int) {
        (count, matchCount) = blocks.prefix(oldest).reduce((count, matchCount)) { totals, block in (totals.0 - block.lines.count, totals.1 - block.matches.count) }
        blocks.removeFirst(oldest)
    }

    private func isMatch(_ line: LogLine<ID>) -> Bool { query.isEmpty || line.text.localizedStandardContains(query) }

    private func rematch(within candidates: KeyPath<Block, [LogLine<ID>]>) {
        blocks = blocks.map { block in Block(id: block.id, query: query, lines: block.lines, matches: block[keyPath: candidates].filter(isMatch)) }
        matchCount = blocks.reduce(0) { total, block in total + block.matches.count }
    }
}
