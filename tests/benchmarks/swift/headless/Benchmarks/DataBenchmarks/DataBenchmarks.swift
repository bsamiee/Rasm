internal import Benchmark
internal import BenchmarkSupport
internal import CasePaths
internal import Containers
internal import Encoding
internal import Foundation
internal import Search

// --- [FIXTURES] ------------------------------------------------------------------------

@TaggedCodable private enum WireRecord: Equatable, Sendable {
    case ping(sequence: Int, timestamp: Double)
    case payload(id: String, scores: [Double], active: Bool)
    case fault(code: Int, detail: String)
}

@CasePathable @DomainError private enum DataBenchmarkError: AggregateError {
    case coding(CodingError)
    case rejected(slot: Int)
    indirect case wrapping(DataBenchmarkError)
    case aggregate([Self])
}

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

private func causeChain(depth: Int) -> DataBenchmarkError { (1..<depth).reduce(DataBenchmarkError.rejected(slot: 0)) { inner, _ in DataBenchmarkError.wrapping(inner) } }

private func catalog(_ count: Int) -> [SearchableCandidate] {
    let prefixes = ["Window", "Shader", "Contrast", "Overlay", "Layout", "Pipeline", "Motion", "Workspace"]
    let nouns = ["Controller", "Solver", "Reducer", "Catalog", "Renderer", "Ledger", "Planner", "Arbitrator"]
    return (0..<count).map { index in
        let (prefix, noun) = (prefixes[index % prefixes.count], nouns[index / prefixes.count % nouns.count])
        let tier = index / (prefixes.count * nouns.count) % 16
        return SearchableCandidate(title: "\(prefix) \(noun) \(index)", keywords: [prefix.lowercased(), noun.lowercased(), "tier-\(tier)"], subtitle: "\(prefix.lowercased()).\(noun.lowercased())")
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

private func lines(_ values: [some Encodable], using encoder: JSONEncoder) throws(DataBenchmarkError) -> [Data] {
    try DataBenchmarkError.catching(values.map { value throws(CodingError) in try encoder.encodeLine(value) }, as: DataBenchmarkError.coding)
}

private func decoded<Value: Decodable>(_ type: Value.Type, _ lines: [Data], using decoder: JSONDecoder) throws(DataBenchmarkError) -> [Value] {
    try DataBenchmarkError.catching(CodingError.catching { try lines.map { line in try decoder.decode(type, from: line) } }, as: DataBenchmarkError.coding)
}

private func tripled(_ value: Int) throws(DataBenchmarkError) -> Int {
    switch value % 16 {
    case 0: throw .rejected(slot: value)
    default: value &* 3
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    [64, 1_024].forEach { count in
        let tags = ["records": "\(count)"]
        Benchmark("JSONEncoder.encodeLine", configuration: .init(tags: tags)) { _, fixture in
            blackHole(try lines(fixture.records, using: fixture.encoder))
        } setup: {
            (records: wireRecords(count), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
        }
        Benchmark("TaggedCodable.decode", configuration: .init(tags: tags)) { _, fixture in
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
            blackHole(try fixture.encoder.encodeLine(fixture.document))
        } setup: {
            (document: document(count), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
        }
        Benchmark("JSONValue.decode", configuration: .init(tags: tags)) { _, fixture in
            blackHole(try fixture.decoder.decode(JSONValue.self, from: fixture.line))
        } setup: {
            (line: try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encodeLine(document(count)), decoder: JSONDecoder())
        }
    }
    [256, 65_536].forEach { count in
        let tags = ["bytes": "\(count)"]
        Benchmark("Sequence.hexEncodedString", configuration: .init(tags: tags)) { _, input in
            blackHole(input.hexEncodedString())
        } setup: {
            bytes(count)
        }
        Benchmark("RangeReplaceableCollection.init(hexEncoded:)", configuration: .init(tags: tags)) { _, input in
            blackHole(try DataBenchmarkError.catching([UInt8](hexEncoded: input), as: DataBenchmarkError.coding))
        } setup: {
            bytes(count).hexEncodedString()
        }
    }
    [4, 32].forEach { depth in
        Benchmark("EncodedError.encode", configuration: .init(tags: ["depth": "\(depth)"])) { _, fixture in
            blackHole(try fixture.encoder.encodeLine(EncodedError(fixture.chain, causes: .nested, maximumDepth: depth)))
        } setup: {
            (chain: causeChain(depth: depth), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
        }
    }
    [64, 2_048].forEach { count in
        Benchmark("Sequence.mapCollectingErrors", configuration: .init(tags: ["items": "\(count)"])) { _, inputs in
            blackHole(Result { () throws(DataBenchmarkError) in try inputs.mapCollectingErrors(tripled) })
        } setup: {
            Array(0..<count)
        }
    }
    [64, 1_024, 16_384].forEach { count in
        Benchmark("BoundedCache.insert", configuration: .init(tags: ["entries": "\(count)"])) { benchmark, held in
            var cache = held
            benchmark.startMeasurement()
            (count..<(count + 1_024)).forEach { key in blackHole(cache.insert(key, forKey: key)) }
            benchmark.stopMeasurement()
        } setup: {
            (0..<count).reduce(into: BoundedCache<Int, Int>(capacity: count)) { cache, key in cache.insert(key, forKey: key) }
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
            Benchmark("SearchIndex.ranked", configuration: .init(tags: tags)) { _, index in
                blackHole(index.ranked(query, limit: 25))
            } setup: {
                SearchIndex(catalog(count), locale: Locale(identifier: "en_US_POSIX"), candidate: Optional.some)
            }
        }
        Benchmark("SearchIndex.init", configuration: .init(tags: ["candidates": "\(count)"])) { _, catalog in
            blackHole(SearchIndex(catalog, locale: Locale(identifier: "en_US_POSIX"), candidate: Optional.some))
        } setup: {
            catalog(count)
        }
    }
    queries.forEach { regime, query in
        Benchmark("SearchMatcher.match", configuration: .init(tags: ["regime": regime])) { _, fixture in
            blackHole(fixture.top.map(fixture.matcher.match))
        } setup: {
            let matcher = SearchMatcher(query, locale: Locale(identifier: "en_US_POSIX"))
            let top = matcher.ranked(catalog(1_000), limit: 25, candidate: Optional.some)
            precondition(!top.isEmpty, "The \(regime) corpus must yield ranked candidates")
            return (matcher: matcher, top: top)
        }
    }
}
