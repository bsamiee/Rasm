private import Encoding
public import Foundation
internal import NaturalLanguage
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let embeddingAccess = Mutex(())

// --- [TYPES] ---------------------------------------------------------------------------

public struct SearchIndex<Entry> {
    fileprivate let rows: [(entry: Entry, candidate: FoldedCandidate)]
    fileprivate let folding: TextFolding
    private let masks: [LetterSet]

    public init(
        _ entries: some Sequence<Entry>, locale: Locale = .current, folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
        candidate: (Entry) -> SearchableCandidate?
    ) {
        let folding = TextFolding(options: folding, locale: locale)
        let breaker = WordBreaker(locale: folding.locale)
        var fields: [UTF8Key: (field: FoldedCandidate.Field, letters: LetterSet)] = [:]
        func prepared(_ source: String) -> (field: FoldedCandidate.Field, letters: LetterSet) {
            fields.value(forKey: UTF8Key(source)) {
                let field = breaker.field(folding.folded(source))
                return (field, LetterSet(field.text))
            }
        }
        var masks: [LetterSet] = []
        rows = entries.compactMap { entry in
            candidate(entry).map { source in
                let (title, keywords, subtitle) = (prepared(source.title), source.keywords.map(prepared), source.subtitle.map(prepared))
                masks.append(keywords.reduce(title.letters.union(subtitle?.letters ?? [])) { mask, field in mask.union(field.letters) })
                return (entry, FoldedCandidate(source: source.title, title: title.field, keywords: keywords.map(\.field), subtitle: subtitle?.field, titleLetters: title.letters))
            }
        }
        (self.masks, self.folding) = (masks, folding)
    }

    public func ranked(_ query: some StringProtocol, matching: SearchMatcher.Matching = .fuzzy, limit: Int? = nil, where isIncluded: (Entry) -> Bool = { _ in true }) -> [Entry] {
        ranked(SearchMatcher(query, matching: matching, folding: folding), over: rows.indices, limit: limit, where: isIncluded, meaning: nil)
    }

    package func ranked(_ matcher: SearchMatcher, where isIncluded: (Entry) -> Bool = { _ in true }) -> [Entry]? {
        matcher.folding == folding ? ranked(matcher, over: rows.indices, limit: nil, where: isIncluded, meaning: nil) : nil
    }

    func ranked(_ matcher: SearchMatcher, over indices: some Sequence<Int>, limit: Int?, where isIncluded: (Entry) -> Bool, meaning: ((Int) -> Double?)?) -> [Entry] {
        var remaining = limit ?? .max
        return switch remaining {
        case ...0: []
        case _ where matcher.isEmpty: withoutActuallyEscaping(isIncluded) { includes in Array(indices.lazy.map { rows[$0].entry }.filter(includes).prefix(remaining)) }
        default:
            SearchMatcher.select(indices, limit: limit) { row -> Double? in
                let canSpell = matcher.admits(masks[row])
                let canCompare = remaining > 0 && meaning != nil
                let isEligible = (canSpell || canCompare) && isIncluded(rows[row].entry)
                let spelled = isEligible && canSpell ? matcher.hit(in: rows[row].candidate)?.distance : nil
                remaining -= spelled == nil ? 0 : 1
                return spelled ?? (isEligible && canCompare ? (meaning?(row)).map { Double(SearchMatcher.Tier.meaning.rawValue) + $0 } : nil)
            }.entries.map { rows[$0].entry }
        }
    }
}

extension SearchIndex: Sendable where Entry: Sendable {}

public actor SearchMeaning<Entry: Sendable> {
    private let embedding: NLEmbedding
    private let dimension: Int
    private let index: SearchIndex<Entry>
    private let directions: [[Double]?]

    @concurrent public init?(_ index: SearchIndex<Entry>) async {
        let language = Task.isCancelled ? nil : index.folding.locale.naturalLanguage
        let model = language.flatMap { NLEmbedding.sentenceEmbedding(for: $0) }.flatMap { embedding in embedding.lockedDimension.map { (embedding: embedding, dimension: $0) } }
        var titles: [UTF8Key: [Double]?] = [:]
        let directions = model.map { model -> [[Double]?] in
            let rows = IteratorSequence(index.rows.makeIterator()).lazy.prefix { _ in !Task.isCancelled }
            return rows.map { row -> [Double]? in
                titles.value(forKey: UTF8Key(row.candidate.source)) { model.embedding.lockedVector(for: row.candidate.source).flatMap { Self.direction($0, dimension: model.dimension) } }
            }
        }
        switch (model, directions) {
        case (let model?, let directions?) where !Task.isCancelled: (embedding, dimension, self.index, self.directions) = (model.embedding, model.dimension, index, directions)
        default: return nil
        }
    }

    public func ranked(
        _ query: String, matching: SearchMatcher.Matching = .fuzzy, limit: Int? = nil, within distance: Double = 1, where isIncluded: @Sendable (Entry) -> Bool = { _ in true }
    ) -> [Entry] {
        let matcher = SearchMatcher(query, matching: matching, folding: index.folding)
        let indices = IteratorSequence(index.rows.indices.makeIterator()).lazy.prefix { _ in !Task.isCancelled }
        let isSemantic = !matcher.isEmpty && distance >= 0 && (limit ?? .max) > 0
        let directions = directions
        let wanted = isSemantic ? embedding.lockedVector(for: query).flatMap { Self.direction($0, dimension: dimension) } : nil
        let meaning = wanted.map { wanted -> (Int) -> Double? in { row in directions[row].flatMap { Self.separation(of: $0, from: wanted, within: distance) } } }
        let ranked = index.ranked(matcher, over: indices, limit: limit, where: isIncluded, meaning: meaning)
        return Task.isCancelled ? [] : ranked
    }

    static func direction(_ vector: [Double], dimension: Int) -> [Double]? {
        let magnitude = vector.count == dimension ? vector.lazy.map(\.magnitude).max() ?? 0 : 0
        let scaled = vector.lazy.map { $0 / magnitude }
        let length = magnitude.isFinite && magnitude > 0 ? scaled.reduce(0.0) { sum, part in sum + part * part }.squareRoot() : .nan
        return length.isFinite ? scaled.map { $0 / length } : nil
    }

    static func separation(of stated: [Double], from wanted: [Double], within distance: Double) -> Double? {
        let isComparable = !stated.isEmpty && stated.count == wanted.count
        let isIdentical = stated == wanted && stated.allSatisfy(\.isFinite)
        let difference = isIdentical ? 0 : 1 - zip(stated, wanted).reduce(0.0) { sum, pair in sum + pair.0 * pair.1 }
        let separation = min(2, max(0, difference))
        return isComparable && difference.isFinite && separation <= distance ? separation : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary {
    fileprivate mutating func value(forKey key: Key, orInsert make: () -> Value) -> Value {
        func read(_ value: inout Value) -> Value { value }
        return read(&self[key, default: make()])
    }
}

extension NLEmbedding {
    fileprivate var lockedDimension: Int? { embeddingAccess.withLock { _ in Task.isCancelled || dimension <= 0 ? nil : dimension } }

    fileprivate func lockedVector(for sentence: String) -> [Double]? {
        let value = Task.isCancelled ? nil : embeddingAccess.withLock { _ in Task.isCancelled ? nil : vector(for: sentence) }
        return Task.isCancelled ? nil : value
    }
}
