// --- [TYPES] ---------------------------------------------------------------------------

struct FramePool<Key: Hashable & Sendable, Element: AnyObject & Sendable>: Sendable {
    private struct Group: Hashable, Sendable {
        let key: Key
        let shared: Bool
    }

    private struct Entry: Sendable {
        let element: Element
        let previous: UInt64?
        let used: UInt64
    }

    private let idleFrames: UInt64
    private var entries: [Group: [Entry]] = [:]
    private var counts: [Group: Int] = [:]
    private var loans: [ObjectIdentifier: (group: Group, index: Int)] = [:]
    private var frame: UInt64 = 1
    private var discarded = false

    init(idleFrames: Int) { self.idleFrames = UInt64(max(idleFrames, 1)) }

    var elements: [Element] { entries.values.flatMap { held in held.map(\.element) } }
    var lent: [Element] { counts.flatMap { group, count in entries[group, default: []].prefix(count).map(\.element) } }

    func sharedCapacity(for requested: Key) -> Key where Key: Comparable { entries.keys.lazy.filter { group in group.shared && group.key >= requested }.map(\.key).min() ?? requested }

    mutating func lend(_ key: Key, shared: Bool = false, _ make: () throws(RenderingError) -> Element) throws(RenderingError) -> Element {
        let group = Group(key: key, shared: shared)
        let place = shared ? 0 : counts[group, default: 0]
        let element: Element
        switch entries[group]?.dropFirst(place).first {
        case let held? where shared && held.used == frame: return held.element
        case let held?:
            element = held.element
            entries[group]?[place] = Entry(element: element, previous: held.used == frame ? held.previous : held.used, used: frame)
        case nil:
            element = try make()
            entries[group, default: []].append(Entry(element: element, previous: nil, used: frame))
        }
        counts[group] = place + 1
        loans[ObjectIdentifier(element)] = shared ? nil : (group, place)
        discarded = false
        return element
    }

    mutating func giveBack(_ element: AnyObject) {
        switch loans.removeValue(forKey: ObjectIdentifier(element)) {
        case (let group, let index)?:
            let last = counts[group, default: 0] - 1
            counts[group] = last
            entries[group]?.swapAt(index, last)
            let moved = entries[group, default: []][index].element
            loans[ObjectIdentifier(moved)]?.index = index
        case nil: ()
        }
    }

    private mutating func releaseLoans() {
        loans.removeAll(keepingCapacity: true)
        counts.removeAll(keepingCapacity: true)
    }

    mutating func beginFrame(after frames: UInt64 = 1) {
        releaseLoans()
        let elapsed = max(frames, 1) - (discarded ? 1 : 0)
        discarded = false
        frame &+= elapsed
        let keep = { [frame, idleFrames] (entry: Entry) in elapsed <= idleFrames && frame &- entry.used <= idleFrames }
        entries.filter { _, held in !held.allSatisfy(keep) }.forEach { key, held in
            let kept = held.filter(keep)
            entries[key] = kept.isEmpty ? nil : kept
        }
    }

    mutating func discardFrame() {
        releaseLoans()
        discarded = true
        entries = entries.compactMapValues { [frame] held in
            let kept = held.compactMap { entry in entry.used == frame ? entry.previous.map { Entry(element: entry.element, previous: nil, used: $0) } : entry }
            return kept.isEmpty ? nil : kept
        }
    }

    mutating func removeAll() { (entries, counts, loans) = ([:], [:], [:]) }
}
