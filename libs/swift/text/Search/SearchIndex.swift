internal import Algorithms
public import Foundation
internal import NaturalLanguage
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let embeddingAccess = Mutex(())

// --- [TYPES] ---------------------------------------------------------------------------

public struct SearchIndex<Entry> {
    fileprivate struct Row {
        let entry: Entry
        let candidate: FoldedCandidate
    }

    fileprivate let rows: [Row]
    fileprivate let folding: TextFolding
    private let letters: [LetterSet]
    private let starts: [String: [String.Index]]

    public init(
        _ entries: some Sequence<Entry>, locale: Locale = .current, folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
        candidate: (Entry) -> SearchableCandidate?
    ) {
        let (folding, breaker) = (TextFolding(options: folding, locale: locale), WordBreaker(locale: locale))
        let rows = entries.compactMap { entry in candidate(entry).map { Row(entry: entry, candidate: folding.folded($0, title: folding.folded($0.title))) } }
        (self.rows, self.folding, letters) = (rows, folding, rows.map(\.candidate.letters))
        starts = rows.lazy.flatMap { row in chain([row.candidate.title, row.candidate.subtitle], row.candidate.keywords) }.reduce(into: [:]) { starts, text in
            starts[text] = starts[text] ?? breaker.starts(in: text)
        }
    }

    public func ranked(_ query: some StringProtocol, matching: SearchMatcher.Matching = .fuzzy, limit: Int? = nil, where isIncluded: (Entry) -> Bool = { _ in true }) -> [Entry] {
        let matcher = SearchMatcher(query, matching: matching, folding: folding)
        return matcher.ranked(rows.indices, limit: limit) { row in distance(of: row, from: matcher, where: isIncluded) }.map { rows[$0].entry }
    }

    fileprivate func distance(of row: Int, from matcher: SearchMatcher, where isIncluded: (Entry) -> Bool) -> Double? {
        matcher.admits(letters[row]) && isIncluded(rows[row].entry) ? matcher.hit(in: rows[row].candidate) { text in starts[text] ?? [] }?.distance : nil
    }
}

extension SearchIndex: Sendable where Entry: Sendable {}

extension SearchIndex.Row: Sendable where Entry: Sendable {}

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
        switch matcher.isEmpty ? nil : embedding.direction(of: query) {
        case let wanted?:
            let nearest = matcher.ranked(index.rows.indices, limit: limit) { row -> Double? in
                let spelled = index.distance(of: row, from: matcher, where: isIncluded)
                return spelled ?? (isIncluded(index.rows[row].entry) ? separation(of: row, from: wanted, within: distance) : nil)
            }
            return nearest.map { row in index.rows[row].entry }
        case nil: return index.ranked(query, matching: matching, limit: limit, where: isIncluded)
        }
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
