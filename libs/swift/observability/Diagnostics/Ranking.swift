internal import HeapModule

// --- [MODELS] --------------------------------------------------------------------------

private struct Ranked<Element, Key: Comparable>: Comparable {
    let element: Element
    let key: Key
    let ordinal: Int

    static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.key, lhs.ordinal) == (rhs.key, rhs.ordinal)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key ? lhs.ordinal < rhs.ordinal : lhs.key > rhs.key
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection {
    func top<Key: Comparable>(limit: Int, by key: (Element) -> Key) -> [Element] {
        guard limit > 0 else { return [] }
        guard limit < count else { return sorted { first, second in key(first) > key(second) } }
        let best = enumerated().reduce(into: Heap<Ranked<Element, Key>>(minimumCapacity: limit)) { heap, item in
            let ranked = Ranked(element: item.element, key: key(item.element), ordinal: item.offset)
            switch (heap.count < limit, heap.max) {
                case (true, _): heap.insert(ranked)
                case (false, let worst?) where ranked < worst: _ = heap.replaceMax(with: ranked)
                case (false, _): break
            }
        }
        return best.unordered.sorted().map(\.element)
    }
}
