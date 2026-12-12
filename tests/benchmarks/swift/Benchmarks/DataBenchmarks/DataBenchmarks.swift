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

@ErrorReason private enum BenchFailureReason {
    case invalidField(String)
    case quotaExceeded(Int)
    case wrapped(NSError)
}

private struct SearchCatalogItem: Sendable {
    let id: Int
    let title: String
    let keywords: [String]
    let subtitle: String
}

private struct SearchFixture: Sendable {
    let items: [SearchCatalogItem]
    let queries: [String]
    let limit: Int
}

private struct ErrorChainFixture: Sendable {
    let inputs: [Int]
    let deepError: DomainError<BenchFailureReason>
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func makeWireRecords(for regime: Regime) -> [WireRecord] {
    let count: Int =
        switch regime {
        case .easy: 32
        case .hard: 1_024
        }
    var prng = DeterministicPRNG(seed: 0xDA7A_0001)
    return (0..<count).map { index in
        switch index % 3 {
        case 0: .ping(sequence: index, timestamp: Double.random(in: 0...10_000, using: &prng))
        case 1:
            .payload(
                id: "rec-\(index)", scores: [Double.random(in: 0..<1, using: &prng), Double.random(in: 0..<1, using: &prng), Double.random(in: 0..<1, using: &prng)], active: index.isMultiple(of: 2))
        default: .fault(code: 400 + (index % 50), detail: "validation-\(index)")
        }
    }
}

private func makeJSONTree(for regime: Regime) throws -> Data {
    let count: Int =
        switch regime {
        case .easy: 16
        case .hard: 256
        }
    var prng = DeterministicPRNG(seed: 0xDA7A_0002)
    let entries: [JSONValue] = (0..<count).map { index in
        .object([
            "id": .integer(Int128(index)), "name": .string("node-\(index)"), "weight": .number(Double.random(in: 0.01...99.9, using: &prng)), "enabled": .bool(index.isMultiple(of: 2)),
            "tags": .array([.string("alpha"), .string("tier-\(index % 8)")]),
            "nested": .object(["x": .integer(Int128(index * 3)), "y": .unsignedInteger(UInt128(index * 7)), "note": index.isMultiple(of: 4) ? .null : .string("leaf-\(index)")])
        ])
    }
    let root = JSONValue.object(["version": .integer(2), "entries": .array(entries)])
    return try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(root)
}

private func makeHexBytes(for regime: Regime) -> [UInt8] {
    let count: Int =
        switch regime {
        case .easy: 256
        case .hard: 65_536
        }
    var prng = DeterministicPRNG(seed: 0xDA7A_0003)
    return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &prng) }
}

private func makeErrorFixture(for regime: Regime) -> ErrorChainFixture {
    let count: Int =
        switch regime {
        case .easy: 32
        case .hard: 2_048
        }
    let leaf = DomainError<BenchFailureReason>(subject: "leaf", reason: .quotaExceeded(42))
    let middle = DomainError<BenchFailureReason>(subject: "middle", reason: .wrapped(leaf as NSError))
    let root = DomainError<BenchFailureReason>(subject: "root", reason: .wrapped(middle as NSError))
    return ErrorChainFixture(inputs: Array(0..<count), deepError: root)
}

private func makeSearchFixture(for regime: Regime) -> SearchFixture {
    let count: Int =
        switch regime {
        case .easy: 128
        case .hard: 10_000
        }
    let prefixes = ["Window", "Shader", "Contrast", "Overlay", "Layout", "Pipeline", "Motion", "Workspace"]
    let nouns = ["Controller", "Solver", "Reducer", "Catalog", "Renderer", "Ledger", "Planner", "Arbitrator"]
    let items: [SearchCatalogItem] = (0..<count).map { index in
        let prefix = prefixes[index % prefixes.count]
        let noun = nouns[(index / prefixes.count) % nouns.count]
        return SearchCatalogItem(
            id: index, title: "\(prefix) \(noun) #\(index)", keywords: [prefix.lowercased(), noun.lowercased(), "tier-\(index % 16)"], subtitle: "subsystem.\(prefix.lowercased()).\(noun.lowercased())"
        )
    }
    return SearchFixture(items: items, queries: ["window sol", "shd cat", "over red", "tier-7 layout"], limit: 25)
}

// --- [WORKLOADS]

private func measureTaggedJSONLines(_ records: [WireRecord]) throws -> Int {
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    let decoder = JSONDecoder()
    var digest = Hasher()
    for record in records {
        let line = try JSONLines.encode(record, using: encoder)
        let decoded = try JSONLines.decode(WireRecord.self, from: line, using: decoder)
        precondition(decoded == record, "TaggedCodable round-trip parity")
        digest.combine(line.count)
        digest.combine(line.prefix(8))
    }
    return digest.finalize()
}

private func measureJSONValueRoundTrip(_ payload: Data) throws -> Int {
    let decoder = JSONDecoder()
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    let value = try decoder.decode(JSONValue.self, from: payload)
    let reencoded = try encoder.encode(value)
    var digest = Hasher()
    digest.combine(reencoded.count)
    digest.combine(reencoded.prefix(64))
    digest.combine(reencoded.suffix(64))
    return digest.finalize()
}

private func measureHexRoundTrip(_ bytes: [UInt8]) -> Int {
    let encoded = Hex.encode(bytes, letterCase: .lower)
    let decoded: [UInt8] = Hex.decode(encoded, as: [UInt8].self) ?? []
    precondition(decoded.count == bytes.count, "Hex round-trip byte length")
    var digest = Hasher()
    digest.combine(encoded.utf8.count)
    digest.combine(decoded.prefix(32))
    digest.combine(decoded.suffix(32))
    return digest.finalize()
}

private func measureErrorEncodingAndTraversal(_ fixture: ErrorChainFixture) throws -> Int {
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    let walker = EncodedError(error: fixture.deepError).causes()
    let wire = try encoder.encode(EncodedError(error: fixture.deepError, causes: .nest))
    let traversed: Result<[Int], AggregateError<DomainError<BenchFailureReason>>> = AggregateError.traverse(fixture.inputs) { value in
        value.isMultiple(of: 16) ? .failure(AggregateError(first: DomainError<BenchFailureReason>(subject: "item-\(value)", reason: .invalidField("slot")))) : .success(value &* 3)
    }
    let summary: (succeeded: Int, failed: Int) =
        switch traversed {
        case .success(let values): (values.count, 0)
        case .failure(let aggregate): (0, aggregate.errors.count)
        }
    var digest = Hasher()
    digest.combine(walker.count)
    digest.combine(wire.count)
    digest.combine(summary.succeeded)
    digest.combine(summary.failed)
    return digest.finalize()
}

private func measureSearchRanking(_ fixture: SearchFixture) -> Int {
    let locale = Locale(identifier: "en_US_POSIX")
    var digest = Hasher()
    for query in fixture.queries {
        let matcher = SearchMatcher(query, locale: locale)
        let top = matcher.ranked(fixture.items, limit: fixture.limit) { item in .init(title: item.title, keywords: item.keywords, subtitle: item.subtitle) }
        digest.combine(top.count)
        for item in top.prefix(5) {
            digest.combine(item.id)
            let ranges = matcher.emphasis(title: item.title, keywords: item.keywords, subtitle: item.subtitle)
            digest.combine(ranges.title.count)
            digest.combine(ranges.subtitle.count)
        }
    }
    return digest.finalize()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    register("Encoding/TaggedJSONLines", over: .regimes, profile: .alloc, maxIterations: 500, build: makeWireRecords) { fixture, _ in try measureTaggedJSONLines(fixture) }
    register("Encoding/JSONValue", over: .regimes, profile: .alloc, maxIterations: 500, build: makeJSONTree) { fixture, _ in try measureJSONValueRoundTrip(fixture) }
    register("Encoding/HexRoundTrip", over: .regimes, profile: .alloc, maxIterations: 1_000, build: makeHexBytes) { fixture, _ in measureHexRoundTrip(fixture) }
    register("Errors/EncodedErrorAndAggregate", over: .regimes, profile: .cpu, maxIterations: 1_000, build: makeErrorFixture) { fixture, _ in try measureErrorEncodingAndTraversal(fixture) }
    register("Search/RankedAndEmphasis", over: .regimes, profile: .alloc, maxIterations: 250, build: makeSearchFixture) { fixture, _ in measureSearchRanking(fixture) }
}
