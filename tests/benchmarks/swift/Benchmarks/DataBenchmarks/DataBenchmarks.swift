internal import BenchmarkSupport
internal import Containers
internal import Encoding
internal import Foundation
internal import Search
internal import Synchronization

// --- [FIXTURES] ------------------------------------------------------------------------

private let newline = UInt8(ascii: "\n")

private struct RecordedValue: Decodable {
    let value: JSONValue

    init(from decoder: any Decoder) throws(any Error) {
        let scalar = try decoder.singleValueContainer()
        let literal = scalar.decodeNil() ? JSONValue.null : (try? scalar.decode(String.self)).map(JSONValue.string) ?? (try? scalar.decode(Bool.self)).map(JSONValue.bool)
        func number() -> JSONValue? {
            (try? scalar.decode(Int128.self)).map(JSONValue.integer) ?? (try? scalar.decode(UInt128.self)).map(JSONValue.unsignedInteger) ?? (try? scalar.decode(Double.self)).map(JSONValue.number)
        }
        value = try literal ?? number() ?? (try? scalar.decode([Self].self)).map { .array($0.map(\.value)) } ?? .object(scalar.decode([String: Self].self).mapValues(\.value))
    }
}

private final class FullCache: Sendable {
    private let state: Mutex<(cache: BoundedCache<Int, Int>, next: Int, positive: Bool)>

    init(capacity: Int) {
        var cache = BoundedCache<Int, Int>(capacity: capacity)
        (0..<capacity).forEach { key in cache.insert(-key, forKey: key) }
        state = Mutex((cache, capacity, false))
    }

    func insert(_ count: Int) -> (inserted: Range<Int>, evicted: [(key: Int, value: Int)]) {
        state.withLock { held in
            let keys = held.next..<held.next + count
            held.next = keys.upperBound
            return (keys, keys.flatMap { key in held.cache.insert(-key, forKey: key).displaced })
        }
    }

    func replace(_ count: Int) -> (positive: Bool, previous: [(key: Int, value: Int)]) {
        state.withLock { held in
            held.positive.toggle()
            let positive = held.positive
            return (positive, (0..<count).flatMap { key in held.cache.insert(positive ? key + 1 : -key, forKey: key).displaced })
        }
    }

    func contains(_ count: Int, afterReplacing keys: Range<Int>, positive: Bool) -> Bool {
        state.withLock { held in held.cache.count == count && keys.allSatisfy { key in held.cache.peek(key) == (positive ? key + 1 : -key) } }
    }
}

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

private func matches(_ lines: [Data], _ frames: [JSONValue]) throws(any Error) -> Bool {
    let decoder = JSONDecoder()
    return try lines.elementsEqual(frames) { line, frame in try line.last == newline && !line.dropLast().contains(newline) && decoder.decode(RecordedValue.self, from: line).value == frame }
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

// --- [BENCHMARKS] ----------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    BenchmarkSupport.Measurement.current.map { measurement in
        let recording = session()
        BenchmarkCase(
            "encode-lines", "session", recording.count, "frames", moves: [.instructions, .counted, .timed],
            input: { _ in
                let decoder = JSONDecoder()
                let frames = try recording.map { line in try decoder.decode(RecordedValue.self, from: line).value }
                return (encoder: JSONEncoder(outputFormatting: .withoutEscapingSlashes), frames: frames)
            }, run: .synchronous { input in try input.frames.map { frame in try input.encoder.encodeLine(frame) } }
        ) { input, lines in try matches(lines, input.frames) }.register(measuring: measurement)
        BenchmarkCase(
            "decode-lines", "session", recording.count, "frames", moves: [.instructions, .counted, .timed], input: { _ in (decoder: JSONDecoder(), lines: recording) },
            run: .synchronous { input in try input.lines.map { line in try input.decoder.decode(JSONValue.self, from: line) } }
        ) { input, frames in try matches(input.lines, frames) }.register(measuring: measurement)

        let index = { @Sendable (entries: [SearchableCandidate]) in SearchIndex(entries, locale: Locale(identifier: "en_US_POSIX"), candidate: Optional.some) }
        [("prefix", "window sol", 8, "Window Solver"), ("fuzzy", "shd cat", 25, "Shader Catalog")].forEach { regime, query, first, title in
            [(suffix: "", limit: 25, count: 1_000), ("", 25, 100_000), ("-first-5", 5, 100_000), ("-first-100", 100, 100_000)].forEach { suffix, limit, count in
                BenchmarkCase(
                    "rank-commands", regime + suffix, count, "candidates", moves: [.instructions, .timed], input: { count in index(catalog(count)) },
                    run: .synchronous { index in index.ranked(query, limit: limit) }
                ) { _, ranked in
                    let keywords = title.lowercased().components(separatedBy: " ")
                    return ranked.elementsEqual(stride(from: first, to: count, by: 64).prefix(limit)) { entry, suffix in
                        entry == SearchableCandidate(title: "\(title) \(suffix)", keywords: keywords, subtitle: keywords.joined(separator: "."))
                    }
                }.register(measuring: measurement)
            }
        }
        BenchmarkCase("index-commands", "cold", 1_000, "candidates", moves: [.instructions, .timed], input: catalog, run: .synchronous(index)) { entries, index in
            index.ranked("") == entries && index.ranked("window sol", limit: 1) == [entries[8]] && index.ranked("shd cat", limit: 1) == [entries[25]]
        }.register(measuring: measurement)

        [64, 16_384].forEach { count in
            BenchmarkCase(
                "insert-past-capacity", "full", count, "entries", moves: [.instructions, .counted], input: { count in FullCache(capacity: count) }, run: .synchronous { full in full.insert(64) }
            ) { _, batch in batch.evicted.elementsEqual(batch.inserted) { evicted, inserted in evicted.key == inserted - count && evicted.value == -evicted.key } }.register(measuring: measurement)
            BenchmarkCase(
                "replace-resident", "full", count, "entries", moves: [.instructions, .counted], input: { count in FullCache(capacity: count) }, run: .synchronous { full in full.replace(64) }
            ) { full, batch in
                let keys = 0..<64
                return batch.previous.elementsEqual(keys) { old, key in old.key == key && old.value == (batch.positive ? -key : key + 1) }
                    && full.contains(count, afterReplacing: keys, positive: batch.positive)
            }.register(measuring: measurement)
        }
    }
}
