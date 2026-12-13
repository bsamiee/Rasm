internal import Benchmark
internal import BenchmarkSupport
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

private func causeChain(depth: Int) -> DataBenchmarkError { (1..<depth).reduce(DataBenchmarkError(.rejected(slot: 0))) { inner, _ in DataBenchmarkError(.wrapping(inner)) } }

private func catalog(_ count: Int) -> [SearchableCandidate] {
    let prefixes = ["Window", "Shader", "Contrast", "Overlay", "Layout", "Pipeline", "Motion", "Workspace"]
    let nouns = ["Controller", "Solver", "Reducer", "Catalog", "Renderer", "Ledger", "Planner", "Arbitrator"]
    return (0..<count).map { index in
        let (prefix, noun) = (prefixes[index % prefixes.count], nouns[index / prefixes.count % nouns.count])
        let tier = index / (prefixes.count * nouns.count) % 16
        return SearchableCandidate(title: "\(prefix) \(noun) \(index)", keywords: [prefix.lowercased(), noun.lowercased(), "tier-\(tier)"], subtitle: "\(prefix.lowercased()).\(noun.lowercased())")
    }
}

// --- [WORKLOADS]

private func lines(_ values: [some Encodable], using encoder: JSONEncoder) throws(DataBenchmarkError) -> [Data] {
    try DataBenchmarkError.catching(as: DataBenchmarkError.Reason.coding) { () throws(CodingError) in try values.map { value throws(CodingError) in try JSONLines.encode(value, using: encoder) } }
}

private func decoded<Value: Decodable>(_ type: Value.Type, _ lines: [Data], using decoder: JSONDecoder) throws(DataBenchmarkError) -> [Value] {
    try DataBenchmarkError.catching(as: DataBenchmarkError.Reason.coding) { () throws(CodingError) in
        try lines.map { line throws(CodingError) in try JSONLines.decode(type, from: line, using: decoder) }
    }
}

private func traversed(_ inputs: [Int]) -> Result<[Int], AggregateError<DataBenchmarkError>> {
    AggregateError.traverse(inputs) { value in value.isMultiple(of: 16) ? .failure(AggregateError(first: DataBenchmarkError(.rejected(slot: value)))) : .success(value &* 3) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    [64, 1_024].forEach { count in
        let tags = ["records": "\(count)"]
        Benchmark("JSONLines.encode", configuration: .init(tags: tags)) { _, fixture in
            blackHole(try lines(fixture.records, using: fixture.encoder))
        } setup: {
            (records: wireRecords(count), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
        }
        Benchmark("JSONLines.decode", configuration: .init(tags: tags)) { _, fixture in
            blackHole(try decoded(WireRecord.self, fixture.lines, using: fixture.decoder))
        } setup: {
            let records = wireRecords(count)
            let encoded = try lines(records, using: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
            let decoder = JSONDecoder()
            let roundTrip = try decoded(WireRecord.self, encoded, using: decoder)
            precondition(roundTrip == records, "JSON Lines fixture changed its values or frame order")
            return (lines: encoded, decoder: decoder)
        }
    }
    [16, 256].forEach { count in
        let tags = ["entries": "\(count)"]
        Benchmark("JSONValue.encode", configuration: .init(tags: tags)) { _, fixture in
            blackHole(try JSONLines.encode(fixture.document, using: fixture.encoder))
        } setup: {
            (document: document(count), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
        }
        Benchmark("JSONValue.decode", configuration: .init(tags: tags)) { _, fixture in
            blackHole(try JSONLines.decode(JSONValue.self, from: fixture.line, using: fixture.decoder))
        } setup: {
            (line: try JSONLines.encode(document(count), using: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])), decoder: JSONDecoder())
        }
    }
    [256, 65_536].forEach { count in
        let tags = ["bytes": "\(count)"]
        Benchmark("Hex.encode", configuration: .init(tags: tags)) { _, input in
            blackHole(Hex.encode(input, letterCase: .lower))
        } setup: {
            bytes(count)
        }
        Benchmark("Hex.decode", configuration: .init(tags: tags)) { _, input in
            blackHole(try DataBenchmarkError.catching(as: DataBenchmarkError.Reason.coding) { () throws(CodingError) in try Hex.decode(input, as: [UInt8].self) })
        } setup: {
            Hex.encode(bytes(count), letterCase: .lower)
        }
    }
    [4, 32].forEach { depth in
        Benchmark("EncodedError.encode", configuration: .init(tags: ["depth": "\(depth)"])) { _, fixture in
            blackHole(try JSONLines.encode(EncodedError(error: fixture.chain, causes: .nest, maximumDepth: depth), using: fixture.encoder))
        } setup: {
            (chain: causeChain(depth: depth), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
        }
    }
    [64, 2_048].forEach { count in
        Benchmark("AggregateError.traverse", configuration: .init(tags: ["items": "\(count)"])) { _, inputs in
            blackHole(traversed(inputs))
        } setup: {
            Array(0..<count)
        }
    }
    let queries = [(regime: "prefix", query: "window sol"), (regime: "fuzzy", query: "shd cat"), (regime: "keywords", query: "tier-7 layout")]
    [1_000, 100_000].forEach { count in
        queries.forEach { regime, query in
            let tags = ["candidates": "\(count)", "regime": regime]
            Benchmark("SearchMatcher.ranked", configuration: .init(tags: tags)) { _, fixture in
                blackHole(fixture.matcher.ranked(fixture.catalog, limit: 25, candidate: Optional.some))
            } setup: {
                (matcher: SearchMatcher(query, locale: Locale(identifier: "en_US_POSIX")), catalog: catalog(count))
            }
            Benchmark("SearchMatcher.rankedMatches", configuration: .init(tags: tags)) { _, fixture in
                blackHole(fixture.matcher.rankedMatches(fixture.catalog, limit: 25, candidate: Optional.some))
            } setup: {
                (matcher: SearchMatcher(query, locale: Locale(identifier: "en_US_POSIX")), catalog: catalog(count))
            }
        }
    }
    queries.forEach { regime, query in
        Benchmark("SearchMatcher.emphasis", configuration: .init(tags: ["regime": regime])) { _, fixture in
            blackHole(fixture.top.map { candidate in fixture.matcher.emphasis(title: candidate.title, keywords: candidate.keywords, subtitle: candidate.subtitle) })
        } setup: {
            let matcher = SearchMatcher(query, locale: Locale(identifier: "en_US_POSIX"))
            let top = matcher.ranked(catalog(1_000), limit: 25, candidate: Optional.some)
            precondition(!top.isEmpty, "The \(regime) corpus must yield ranked candidates")
            return (matcher: matcher, top: top)
        }
    }
}
