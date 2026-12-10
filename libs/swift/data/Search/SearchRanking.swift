internal import HeapModule

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum SearchRanking: Sendable {
    private struct Ranked<Value>: Comparable {
        let entry: Value
        let score: Double
        let ordinal: Int

        static func == (lhs: Self, rhs: Self) -> Bool { (lhs.score, lhs.ordinal) == (rhs.score, rhs.ordinal) }
        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.score, lhs.ordinal) < (rhs.score, rhs.ordinal) }
    }

    package static func ranked<Data: Sequence>(
        _ data: Data,
        limit: Int? = nil,
        score: (Data.Element) -> Double?,
    ) -> [Data.Element] {
        let ordered: [Ranked<Data.Element>] =
            switch limit {
                case nil:
                    data.enumerated().compactMap { offset, element in
                        score(element).flatMap { value in value.isFinite ? Ranked(entry: element, score: value, ordinal: offset) : nil }
                    }
                    .sorted()
                case let count? where count > 0:
                    data.enumerated().reduce(into: Heap<Ranked<Data.Element>>()) { best, item in
                        guard let value = score(item.element), value.isFinite else { return }
                        let hit = Ranked(entry: item.element, score: value, ordinal: item.offset)
                        if best.count < count {
                            best.insert(hit)
                        } else if let last = best.max, hit < last {
                            _ = best.replaceMax(with: hit)
                        }
                    }
                    .unordered
                    .sorted()
                default:
                    []
            }
        return ordered.map(\.entry)
    }
}
