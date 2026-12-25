internal import BenchmarkSupport
internal import Containers
internal import Encoding
internal import Foundation
internal import Search

// --- [INPUTS] --------------------------------------------------------------------------

private func session() throws(any Error) -> [Data] {
    let recording =
        switch Bundle.module.url(forResource: "session", withExtension: "jsonl") {
        case let file?: try Data(contentsOf: file)
        case nil: throw CocoaError(.fileNoSuchFile)
        }
    return recording.split(separator: UInt8(ascii: "\n")).map { line in Data(line + [UInt8(ascii: "\n")]) }
}

private func holdSameBytes(_ lines: [Data], _ recording: [Data]) -> Bool { lines.map { line in line.sorted() } == recording.map { line in line.sorted() } }

private func catalog(_ count: Int) -> [SearchableCandidate] {
    let prefixes = ["Window", "Shader", "Contrast", "Overlay", "Layout", "Pipeline", "Motion", "Workspace"]
    let nouns = ["Controller", "Solver", "Reducer", "Catalog", "Renderer", "Ledger", "Planner", "Arbitrator"]
    return (0..<count).map { index in
        let (prefix, noun) = (prefixes[index % prefixes.count], nouns[index / prefixes.count % nouns.count])
        return SearchableCandidate(title: "\(prefix) \(noun) \(index)", keywords: [prefix.lowercased(), noun.lowercased()], subtitle: "\(prefix.lowercased()).\(noun.lowercased())")
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    BenchmarkCase("encode-lines", "session", 10, "frames", moves: [.instructions, .counted, .timed]) { _ in
        (encoder: JSONEncoder(outputFormatting: .withoutEscapingSlashes), frames: try session().map { line in try JSONDecoder().decode(JSONValue.self, from: line) })
    } run: { input in
        try input.frames.map { frame in try input.encoder.encodeLine(frame) }
    } check: { _, lines in
        try holdSameBytes(lines, session())
    }.register()
    BenchmarkCase("decode-lines", "session", 10, "frames", moves: [.instructions, .counted, .timed]) { _ in
        (decoder: JSONDecoder(), lines: try session())
    } run: { input in
        try input.lines.map { line in try input.decoder.decode(JSONValue.self, from: line) }
    } check: { input, frames in
        let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes)
        return try holdSameBytes(frames.map { frame in try encoder.encodeLine(frame) }, input.lines)
    }.register()
    [(regime: "prefix", query: "window sol", found: "Window Solver"), (regime: "fuzzy", query: "shd cat", found: "Shader Catalog")].forEach { regime, query, found in
        [1_000, 100_000].forEach { count in
            BenchmarkCase("rank-commands", regime, count, "candidates", moves: [.instructions, .timed]) { count in
                SearchIndex(catalog(count), locale: Locale(identifier: "en_US_POSIX"), candidate: Optional.some)
            } run: { index in
                index.ranked(query, limit: 25)
            } check: { _, ranked in
                ranked == Array(catalog(count).filter { entry in entry.title.hasPrefix(found) }.prefix(25))
            }.register()
        }
    }
    BenchmarkCase("index-commands", "cold", 1_000, "candidates", moves: [.instructions, .timed]) { count in
        catalog(count)
    } run: { entries in
        SearchIndex(entries, locale: Locale(identifier: "en_US_POSIX"), candidate: Optional.some)
    } check: { entries, index in
        index.ranked("", limit: nil).count == entries.count
    }.register()
    [64, 16_384].forEach { count in
        BenchmarkCase("insert-past-capacity", "full", count, "entries", moves: [.instructions]) { count in
            (0..<count).reduce(into: BoundedCache<Int, Int>(capacity: count)) { cache, key in cache.insert(-key, forKey: key) }
        } run: { full in
            var cache = full
            return (count..<count + 64).flatMap { key in cache.insert(-key, forKey: key) }.map { evicted in evicted.key }
        } check: { _, evicted in
            evicted == Array(0..<64)
        }.register()
    }
}
