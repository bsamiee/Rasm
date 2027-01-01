private import Accelerate
private import Algorithms
private import Dispatch
private import Encoding
public import Foundation
private import NaturalLanguage

// --- [VALUES] --------------------------------------------------------------------------

private let embeddingAccess = DispatchSerialQueue(label: String(reflecting: NLEmbedding.self))

// --- [TYPES] ---------------------------------------------------------------------------

public struct SearchIndex<Entry> {
    public let folding: TextFolding
    fileprivate let rows: [(entry: Entry, title: UTF8Key, candidate: FoldedCandidate)]
    private let masks: [LetterSet]

    public init(_ entries: some Sequence<Entry>, locale: Locale = .current, folding: String.CompareOptions? = nil, candidate: (Entry) -> SearchableCandidate?) {
        self.init(entries, folding: TextFolding(options: folding, locale: locale), candidate: candidate)
    }

    public init(_ entries: some Sequence<Entry>, folding: TextFolding, candidate: (Entry) -> SearchableCandidate?) {
        lazy var breaker = WordBreaker(locale: folding.locale)
        var fields: [UTF8Key: (field: FoldedCandidate.Field, letters: LetterSet)] = [:]
        func prepared(_ source: UTF8Key) -> (field: FoldedCandidate.Field, letters: LetterSet) {
            fields.value(forKey: source) {
                let field = breaker.field(folding.folded(source.text))
                return (field, LetterSet(field.text))
            }
        }
        var masks: [LetterSet] = []
        rows = entries.compactMap { entry in
            candidate(entry).map { source in
                let key = UTF8Key(source.title)
                let title = prepared(key)
                var mask = title.letters
                func additional(_ text: String) -> FoldedCandidate.Field {
                    let value = prepared(UTF8Key(text))
                    mask.formUnion(value.letters)
                    return value.field
                }
                let folded = FoldedCandidate(title: title.field, keywords: source.keywords.map(additional), subtitle: source.subtitle.map(additional), titleLetters: title.letters)
                masks.append(mask)
                return (entry, key, folded)
            }
        }
        (self.masks, self.folding) = (masks, folding)
    }

    public func matcher(for query: some StringProtocol, matching: SearchMatcher.Matching = .fuzzy) -> SearchMatcher { SearchMatcher(query, matching: matching, folding: folding) }

    public func ranked(_ query: some StringProtocol, matching: SearchMatcher.Matching = .fuzzy, limit: Int? = nil, where isIncluded: (Entry) -> Bool = { _ in true }) -> [Entry] {
        ranked(matcher(for: query, matching: matching), over: rows.indices, limit: limit, where: isIncluded, meaning: nil)
    }

    public func ranked(_ matcher: SearchMatcher, limit: Int? = nil, where isIncluded: (Entry) -> Bool = { _ in true }) -> [Entry]? {
        matcher.folding == folding ? ranked(matcher, over: rows.indices, limit: limit, where: isIncluded, meaning: nil) : nil
    }

    func ranked(_ request: @autoclosure () -> SearchMatcher, over indices: some Sequence<Int>, limit: Int?, where isIncluded: (Entry) -> Bool, meaning: ((Int) -> Double?)?) -> [Entry] {
        let capacity = limit ?? .max
        switch capacity > 0 ? request() : nil {
        case nil: return []
        case let matcher? where matcher.isEmpty: return withoutActuallyEscaping(isIncluded) { includes in Array(indices.lazy.map { rows[$0].entry }.filter(includes).prefix(capacity)) }
        case let matcher?:
            var misses: [Int] = []
            let lexical = SearchMatcher.ordered(indices, capacity: capacity) { row, cutoff -> Double? in
                let canSpell = matcher.admits(masks[row])
                let canCompare = meaning != nil && cutoff.isInfinite
                let included = (canSpell || canCompare) && isIncluded(rows[row].entry)
                let distance = included && canSpell ? matcher.distance(in: rows[row].candidate, before: cutoff) : nil
                switch distance {
                case nil where included && canCompare:
                    misses.append(row)
                    return nil
                default: return distance
                }
            }
            let remaining = capacity - lexical.count
            let related: [Int] =
                switch meaning {
                case let meaning? where remaining > 0 && !misses.isEmpty: SearchMatcher.ordered(misses.untilCancelled, capacity: remaining) { row, _ in meaning(row) }
                default: []
                }
            return chain(lexical, related).map { rows[$0].entry }
        }
    }
}

extension SearchIndex: Sendable where Entry: Sendable {
    @concurrent public func results(for matcher: SearchMatcher, limit: Int? = nil, where isIncluded: @Sendable (Entry) -> Bool = { _ in true }) async throws(CancellationError) -> [Entry]? {
        try CancellationError.require(!Task.isCancelled, .init())
        let entries = matcher.folding == folding ? ranked(matcher, over: rows.indices.untilCancelled, limit: limit, where: isIncluded, meaning: nil) : nil
        try CancellationError.require(!Task.isCancelled, .init())
        return entries
    }
}

public actor SearchMeaning<Entry: Sendable> {
    private let queue = DispatchSerialQueue(label: String(reflecting: SearchMeaning.self))
    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    private let index: SearchIndex<Entry>
    private let embedding: NLEmbedding
    private let dimension: Int
    private var directions: [UTF8Key: [Double]?] = [:]

    @concurrent public init?(_ index: SearchIndex<Entry>) async {
        let model =
            Task.isCancelled
            ? nil
            : await withTaskExecutorPreference(embeddingAccess, isolation: nil) {
                let language = Task.isCancelled ? nil : index.folding.locale.naturalLanguage
                return language.flatMap { NLEmbedding.sentenceEmbedding(for: $0) }.map { (embedding: $0, dimension: $0.dimension) }
            }
        switch model {
        case let model? where model.dimension > 0 && !Task.isCancelled: (self.index, embedding, dimension) = (index, model.embedding, model.dimension)
        default: return nil
        }
    }

    isolated deinit {}

    public func ranked(
        _ query: some StringProtocol & Sendable, matching: SearchMatcher.Matching = .fuzzy, limit: Int? = nil, within distance: Double = 1, where isIncluded: @Sendable (Entry) -> Bool = { _ in true }
    ) -> [Entry] { Task.isCancelled ? [] : search(index.matcher(for: query, matching: matching), limit: limit, within: distance, where: isIncluded) }

    public func ranked(_ matcher: SearchMatcher, limit: Int? = nil, within distance: Double = 1, where isIncluded: @Sendable (Entry) -> Bool = { _ in true }) -> [Entry]? {
        matcher.folding == index.folding ? search(matcher, limit: limit, within: distance, where: isIncluded) : nil
    }

    private func search(_ matcher: SearchMatcher, limit: Int?, within distance: Double, where isIncluded: @Sendable (Entry) -> Bool) -> [Entry] {
        lazy var wanted = directions[matcher.source, default: direction(for: matcher.query)]
        var scores: [UTF8Key: Double?] = [:]
        func score(_ row: Int) -> Double? {
            wanted.flatMap { wanted in
                let title = index.rows[row].title
                return scores.value(forKey: title) { cachedDirection(for: title).flatMap { Self.separation(of: $0, from: wanted, within: distance) } }
            }
        }
        let ranked = index.ranked(matcher, over: index.rows.indices.untilCancelled, limit: limit, where: isIncluded, meaning: distance >= 0 ? score : nil)
        return Task.isCancelled ? [] : ranked
    }

    private func cachedDirection(for title: UTF8Key) -> [Double]? {
        switch directions[title] {
        case let stored?: return stored
        case nil:
            let unit = direction(for: title.text)
            directions[title] = Task.isCancelled ? nil : .some(unit)
            return unit
        }
    }

    private func direction(for text: String) -> [Double]? {
        let vector = embeddingAccess.sync { Task.isCancelled ? nil : embedding.vector(for: text) }
        return Task.isCancelled ? nil : vector.flatMap { Self.direction($0, dimension: dimension) }
    }

    static func direction(_ vector: [Double], dimension: Int) -> [Double]? {
        func unit(_ values: [Double]) -> [Double]? {
            let squared = vDSP.sumOfSquares(values)
            return squared.isNormal ? vDSP.divide(values, squared.squareRoot()) : nil
        }
        var rescaled: [Double]? {
            let magnitude = vDSP.maximumMagnitude(vector)
            return magnitude.isFinite && magnitude > 0 ? unit(vector.map { $0 / magnitude }) : nil
        }
        return dimension > 0 && vector.count == dimension ? unit(vector) ?? rescaled : nil
    }

    static func separation(of stated: [Double], from wanted: [Double], within distance: Double) -> Double? {
        switch stated.count {
        case wanted.count where !stated.isEmpty && distance >= 0:
            let difference = stated == wanted && stated.allSatisfy(\.isFinite) ? 0 : 1 - vDSP.dot(stated, wanted)
            let separation = min(2, max(0, difference))
            return difference.isFinite && separation <= distance ? separation : nil
        default: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence { fileprivate var untilCancelled: some Sequence<Element> { sequence(state: makeIterator()) { Task.isCancelled ? nil : $0.next() } } }

extension Dictionary {
    fileprivate mutating func value(forKey key: Key, orInsert make: () -> Value) -> Value {
        func read(_ value: inout Value) -> Value { value }
        return read(&self[key, default: make()])
    }
}
