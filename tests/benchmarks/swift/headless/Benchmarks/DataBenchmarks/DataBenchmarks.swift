internal import Benchmark
internal import Encoding
internal import Foundation
internal import Search

// --- [MODELS] --------------------------------------------------------------------------

@TaggedEncodable @TaggedDecodable private enum WireRecord: Equatable, Sendable {
    case ping(sequence: Int, timestamp: Double)
    case payload(id: String, scores: [Double], active: Bool)
    case fault(code: Int, detail: String)
}

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage private struct DataBenchmarkError: DomainError {
    @ErrorReason enum Reason {
        case coding(CodingError)
        case rejected(slot: Int)
        indirect case wrapping(DataBenchmarkError)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func wireRecords(_ count: Int) -> [WireRecord] {
    (0..<count).map { index -> WireRecord in
        switch index % 3 {
        case 0: .ping(sequence: index, timestamp: Double(index) * 0.125)
        case 1: .payload(id: "record-\(index)", scores: [0.25, 0.5, 0.75].map { weight in weight * Double(index % 17) }, active: index.isMultiple(of: 2))
        default: .fault(code: 400 + index % 50, detail: "validation-\(index)")
        }
    }
}

private func document(_ count: Int) -> JSONValue {
    .object([
        "version": .integer(2),
        "entries": .array(
            (0..<count).map { index in
                .object([
                    "id": .integer(Int128(index)), "name": .string("node-\(index)"), "weight": .number(Double(index % 997) / 10), "enabled": .bool(index.isMultiple(of: 2)),
                    "tags": .array([.string("alpha"), .string("tier-\(index % 8)")]),
                    "nested": .object(["x": .integer(Int128(index * 3)), "y": .unsignedInteger(UInt128(index * 7)), "note": index.isMultiple(of: 4) ? .null : .string("leaf-\(index)")])
                ])
            })
    ])
}

private func bytes(_ count: Int) -> [UInt8] { (0..<count).map { index in UInt8(truncatingIfNeeded: (index &* 2_654_435_761) >> 7) } }

private func causeChain(depth: Int) -> DataBenchmarkError {
    (1..<depth).reduce(DataBenchmarkError(subject: "leaf", reason: .rejected(slot: 0))) { inner, level in DataBenchmarkError(subject: "level-\(level)", reason: .wrapping(inner)) }
}

private func catalog(_ count: Int) -> [SearchableCandidate] {
    let prefixes = ["Window", "Shader", "Contrast", "Overlay", "Layout", "Pipeline", "Motion", "Workspace"]
    let nouns = ["Controller", "Solver", "Reducer", "Catalog", "Renderer", "Ledger", "Planner", "Arbitrator"]
    return (0..<count).map { index in
        let (prefix, noun) = (prefixes[index % prefixes.count], nouns[index / prefixes.count % nouns.count])
        return SearchableCandidate(title: "\(prefix) \(noun) \(index)", keywords: [prefix.lowercased(), noun.lowercased(), "tier-\(index % 16)"], subtitle: "\(prefix.lowercased()).\(noun.lowercased())")
    }
}

// --- [WORKLOADS]

private func lines(_ values: [some Encodable], using encoder: JSONEncoder) throws(DataBenchmarkError) -> [Data] {
    try DataBenchmarkError.catching(as: DataBenchmarkError.Reason.coding) { () throws(CodingError) in try values.map { value throws(CodingError) in try JSONLines.encode(value, using: encoder) } }
}

private func decoded<Value: Decodable>(_ type: Value.Type, _ lines: [Data], using decoder: JSONDecoder) throws(DataBenchmarkError) -> [Value] {
    try DataBenchmarkError.catching(as: DataBenchmarkError.Reason.coding) { () throws(CodingError) in try lines.map { line throws(CodingError) in try JSONLines.decode(type, from: line, using: decoder) } }
}

private func traversed(_ inputs: [Int]) -> Result<[Int], AggregateError<DataBenchmarkError>> {
    AggregateError.traverse(inputs) { value in
        value.isMultiple(of: 16) ? .failure(AggregateError(first: DataBenchmarkError(subject: "item-\(value)", reason: .rejected(slot: value)))) : .success(value &* 3)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    [64, 1_024].forEach { count in
        let tags = ["records": "\(count)"]
        Benchmark("JSONLines.encode", configuration: .init(tags: tags)) { benchmark, fixture in blackHole(try lines(fixture.records, using: fixture.encoder)) } setup: {
            (records: wireRecords(count), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
        }
        Benchmark("JSONLines.decode", configuration: .init(tags: tags)) { benchmark, fixture in blackHole(try decoded(WireRecord.self, fixture.lines, using: fixture.decoder)) } setup: {
            (lines: try lines(wireRecords(count), using: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])), decoder: JSONDecoder())
        }
    }
    [16, 256].forEach { count in
        let tags = ["entries": "\(count)"]
        Benchmark("JSONValue.encode", configuration: .init(tags: tags)) { benchmark, fixture in blackHole(try lines([fixture.document], using: fixture.encoder)) } setup: {
            (document: document(count), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
        }
        Benchmark("JSONValue.decode", configuration: .init(tags: tags)) { benchmark, fixture in blackHole(try decoded(JSONValue.self, fixture.lines, using: fixture.decoder)) } setup: {
            (lines: try lines([document(count)], using: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])), decoder: JSONDecoder())
        }
    }
    [256, 65_536].forEach { count in
        let tags = ["bytes": "\(count)"]
        Benchmark("Hex.encode", configuration: .init(tags: tags)) { benchmark, input in blackHole(Hex.encode(input, letterCase: .lower)) } setup: { bytes(count) }
        Benchmark("Hex.decode", configuration: .init(tags: tags)) { benchmark, input in
            blackHole(try DataBenchmarkError.catching(as: DataBenchmarkError.Reason.coding) { () throws(CodingError) in try Hex.decode(input, as: [UInt8].self) })
        } setup: {
            Hex.encode(bytes(count), letterCase: .lower)
        }
    }
    [4, 32].forEach { depth in
        Benchmark("EncodedError.encode", configuration: .init(tags: ["depth": "\(depth)"])) { benchmark, fixture in
            blackHole(try lines([EncodedError(error: fixture.chain, causes: .nest, maximumDepth: depth)], using: fixture.encoder))
        } setup: {
            (chain: causeChain(depth: depth), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
        }
    }
    [64, 2_048].forEach { count in Benchmark("AggregateError.traverse", configuration: .init(tags: ["items": "\(count)"])) { benchmark, inputs in blackHole(traversed(inputs)) } setup: { Array(0..<count) } }
    [1_000, 10_000].forEach { count in
        ["window sol", "shd cat", "tier-7 layout"].forEach { query in
            let tags = ["candidates": "\(count)", "query": query]
            Benchmark("SearchMatcher.ranked", configuration: .init(tags: tags)) { benchmark, fixture in blackHole(fixture.matcher.ranked(fixture.catalog, limit: 25, candidate: Optional.some)) } setup: {
                (matcher: SearchMatcher(query, locale: Locale(identifier: "en_US_POSIX")), catalog: catalog(count))
            }
            Benchmark("SearchMatcher.rankedMatches", configuration: .init(tags: tags)) { benchmark, fixture in
                blackHole(fixture.matcher.rankedMatches(fixture.catalog, limit: 25, candidate: Optional.some))
            } setup: {
                (matcher: SearchMatcher(query, locale: Locale(identifier: "en_US_POSIX")), catalog: catalog(count))
            }
        }
    }
    ["window sol", "shd cat", "tier-7 layout"].forEach { query in
        Benchmark("SearchMatcher.emphasis", configuration: .init(tags: ["query": query])) { benchmark, fixture in
            blackHole(fixture.top.map { candidate in fixture.matcher.emphasis(title: candidate.title, keywords: candidate.keywords, subtitle: candidate.subtitle) })
        } setup: {
            let matcher = SearchMatcher(query, locale: Locale(identifier: "en_US_POSIX"))
            return (matcher: matcher, top: matcher.ranked(catalog(1_000), limit: 25, candidate: Optional.some))
        }
    }
}
