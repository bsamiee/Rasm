internal import BenchmarkSupport
internal import Containers
internal import Encoding
internal import Foundation
internal import Search
internal import Synchronization

// --- [INPUTS] --------------------------------------------------------------------------

private let newline = UInt8(ascii: "\n")

private func session() -> [Data] {
    do {
        let recording =
            switch Bundle.module.url(forResource: "session", withExtension: "jsonl") {
            case let file?: try Data(contentsOf: file)
            case nil: throw CocoaError(.fileNoSuchFile)
            }
        return recording.split(separator: newline, omittingEmptySubsequences: false).dropLast(recording.last == newline ? 1 : 0).map { line in recording[line.startIndex...].prefix(line.count + 1) }
    } catch { preconditionFailure("Cannot read the benchmark recording: \(error)") }
}

private struct RecordedValue: DecodableWithConfiguration {
    let matches: Bool

    init(from decoder: any Decoder, configuration expected: JSONValue) throws(any Error) {
        let scalar = try decoder.singleValueContainer()
        switch expected {
        case .null: matches = scalar.decodeNil()
        case .bool(let value): matches = try scalar.decode(Bool.self) == value
        case .integer(let value): matches = try scalar.decode(Int128.self) == value
        case .unsignedInteger(let value): matches = try scalar.decode(UInt128.self) == value
        case .number(let value): matches = try scalar.decode(Double.self) == value
        case .string(let value): matches = try scalar.decode(String.self) == value
        case .array(let values):
            var items = try decoder.unkeyedContainer()
            matches = try values.allSatisfy { value in try items.decode(Self.self, configuration: value).matches } && items.isAtEnd
        case .object(let values):
            let fields = try decoder.container(keyedBy: StringCodingKey.self)
            matches =
                try fields.allKeys.count == values.count && values.allSatisfy { key, value in try fields.decode(Self.self, forKey: StringCodingKey(stringValue: key), configuration: value).matches }
        }
    }
}

private func matches(_ lines: [Data], _ frames: [JSONValue]) throws(any Error) -> Bool {
    let decoder = JSONDecoder()
    return try lines.elementsEqual(frames) { line, frame in
        try line.last == newline && !line.dropLast().contains(newline) && decoder.decode(RecordedValue.self, from: line, configuration: frame).matches
    }
}

private func catalog(_ count: Int) -> [SearchableCandidate] {
    let prefixes = ["Window", "Shader", "Contrast", "Overlay", "Layout", "Pipeline", "Motion", "Workspace"]
    let nouns = ["Controller", "Solver", "Reducer", "Catalog", "Renderer", "Ledger", "Planner", "Arbitrator"]
    return (0..<count).map { index in
        let (prefix, noun) = (prefixes[index % prefixes.count], nouns[index / prefixes.count % nouns.count])
        let keywords = [prefix.lowercased(), noun.lowercased()]
        return SearchableCandidate(title: "\(prefix) \(noun) \(index)", keywords: keywords, subtitle: keywords.joined(separator: "."))
    }
}

private final class FullCache: Sendable {
    private let state: Mutex<(cache: BoundedCache<Int, Int>, next: Int)>

    init(capacity: Int) {
        var cache = BoundedCache<Int, Int>(capacity: capacity)
        (0..<capacity).forEach { key in cache.insert(-key, forKey: key) }
        state = Mutex((cache, capacity))
    }

    func insert(_ count: Int) -> (inserted: Range<Int>, evicted: [(key: Int, value: Int)]) {
        state.withLock { held in
            let keys = held.next..<held.next + count
            held.next = keys.upperBound
            return (keys, keys.flatMap { key in held.cache.insert(-key, forKey: key) })
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    let recording = session()
    BenchmarkCase("encode-lines", "session", recording.count, "frames", moves: [.instructions, .counted, .timed]) { _ in
        let decoder = JSONDecoder()
        let frames = try recording.map { line in JSONValue.object(try decoder.decode([String: JSONValue].self, from: line)) }
        return (encoder: JSONEncoder(outputFormatting: .withoutEscapingSlashes), frames: frames)
    } run: { input in
        try input.frames.map { frame in try input.encoder.encodeLine(frame) }
    } check: { input, lines in
        try matches(lines, input.frames)
    }.register()
    BenchmarkCase("decode-lines", "session", recording.count, "frames", moves: [.instructions, .counted, .timed]) { _ in
        (decoder: JSONDecoder(), lines: recording)
    } run: { input in
        try input.lines.map { line in try input.decoder.decode(JSONValue.self, from: line) }
    } check: { input, frames in
        try matches(input.lines, frames)
    }.register()
    let limit = 25
    [(regime: "prefix", query: "window sol", found: "Window Solver"), (regime: "fuzzy", query: "shd cat", found: "Shader Catalog")].forEach { regime, query, found in
        [1_000, 100_000].forEach { count in
            BenchmarkCase("rank-commands", regime, count, "candidates", moves: [.instructions, .timed]) { count in
                SearchIndex(catalog(count), locale: Locale(identifier: "en_US_POSIX"), candidate: Optional.some)
            } run: { index in
                index.ranked(query, limit: limit)
            } check: { _, ranked in
                ranked.elementsEqual(catalog(count).lazy.filter { entry in entry.title.hasPrefix(found) }.prefix(limit))
            }.register()
        }
    }
    BenchmarkCase("index-commands", "cold", 1_000, "candidates", moves: [.instructions, .timed], input: catalog) { entries in
        SearchIndex(entries, locale: Locale(identifier: "en_US_POSIX"), candidate: Optional.some)
    } check: { entries, index in
        index.ranked("", limit: nil).count == entries.count
    }.register()
    [64, 16_384].forEach { count in
        BenchmarkCase("insert-past-capacity", "full", count, "entries", moves: [.instructions]) { count in
            FullCache(capacity: count)
        } run: { full in
            full.insert(64)
        } check: { _, batch in
            batch.evicted.elementsEqual(batch.inserted) { evicted, inserted in evicted.key == inserted - count && evicted.value == -evicted.key }
        }.register()
    }
}
