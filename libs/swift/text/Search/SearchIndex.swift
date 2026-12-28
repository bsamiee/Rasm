internal import Algorithms
public import Foundation
internal import NaturalLanguage
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let embeddingAccess = Mutex(())

// --- [TYPES] ---------------------------------------------------------------------------

public struct SearchIndex<Entry> {
    fileprivate let rows: [(entry: Entry, candidate: FoldedCandidate)]
    fileprivate let folding: TextFolding
    private let letters: [LetterSet]
    private let starts: [String: [String.Index]]

    public init(
        _ entries: some Sequence<Entry>, locale: Locale = .current, folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
        candidate: (Entry) -> SearchableCandidate?
    ) {
        let (folding, breaker) = (TextFolding(options: folding, locale: locale), WordBreaker(locale: locale))
        let rows = entries.compactMap { entry in candidate(entry).map { (entry: entry, candidate: folding.folded($0, title: folding.folded($0.title))) } }
        (self.rows, self.folding, letters) = (rows, folding, rows.map(\.candidate.letters))
        let fields = rows.lazy.flatMap { row in chain([row.candidate.title, row.candidate.subtitle], row.candidate.keywords) }
        starts = Dictionary(uniqueKeysWithValues: fields.uniqued().map { ($0, breaker.starts(in: $0)) })
    }

    public func ranked(_ query: some StringProtocol, matching: SearchMatcher.Matching = .fuzzy, limit: Int? = nil, where isIncluded: (Entry) -> Bool = { _ in true }) -> [Entry] {
        ranked(SearchMatcher(query, matching: matching, folding: folding), limit: limit, where: isIncluded)
    }

    fileprivate func ranked(_ matcher: SearchMatcher, limit: Int?, where isIncluded: (Entry) -> Bool, meaning: ((Int) -> Double?)? = nil) -> [Entry] {
        withoutActuallyEscaping(isIncluded) { isIncluded in
            let candidates = rows.indices.lazy.map { (row: $0, canSpell: matcher.admits(letters[$0])) }
            let eligible = candidates.filter { ($0.canSpell || meaning != nil) && isIncluded(rows[$0.row].entry) }
            return matcher.ranked(eligible, limit: limit) { item in
                let spelling = item.canSpell ? matcher.hit(in: rows[item.row].candidate) { text in starts[text] ?? [] } : nil
                return spelling?.distance ?? meaning?(item.row)
            }.map { rows[$0.row].entry }
        }
    }
}

extension SearchIndex: Sendable where Entry: Sendable {}

public actor SearchMeaning<Entry: Sendable> {
    private let index: SearchIndex<Entry>
    private let embedding: NLEmbedding
    private let directions: [[Double]?]

    @concurrent public init?(_ index: SearchIndex<Entry>) async {
        let embedding = index.folding.locale.naturalLanguage.flatMap { NLEmbedding.sentenceEmbedding(for: $0) }
        let directions = embedding.map { embedding in index.rows.map { row in Task.isCancelled ? nil : embedding.direction(of: row.candidate.source) } }
        switch (embedding, directions, Task.isCancelled) {
        case (let embedding?, let directions?, false): (self.index, self.embedding, self.directions) = (index, embedding, directions)
        case (_, _, _): return nil
        }
    }

    public func ranked(
        _ query: String, matching: SearchMatcher.Matching = .fuzzy, limit: Int? = nil, within distance: Double = 1, where isIncluded: @Sendable (Entry) -> Bool = { _ in true }
    ) -> [Entry] {
        let matcher = SearchMatcher(query, matching: matching, folding: index.folding)
        let direction = matcher.isEmpty || (limit ?? .max) <= 0 ? nil : embedding.direction(of: query)
        return index.ranked(matcher, limit: limit, where: isIncluded, meaning: direction.map { wanted in { row in self.separation(of: row, from: wanted, within: distance) } })
    }

    private func separation(of row: Int, from wanted: [Double], within distance: Double) -> Double? {
        directions[row].flatMap { stated in
            let separation = zip(wanted, stated).reduce(1.0) { rest, pair in rest - pair.0 * pair.1 }
            return separation <= distance ? Double(SearchMatcher.Tier.meaning.rawValue) + separation : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NLEmbedding {
    fileprivate func direction(of sentence: String) -> [Double]? {
        embeddingAccess.withLock { _ in vector(for: sentence) }.map { vector in
            let length = vector.reduce(0) { sum, part in sum + part * part }.squareRoot()
            return vector.map { $0 / length }
        }
    }
}
