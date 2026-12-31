internal import Algorithms

// --- [TYPES] ---------------------------------------------------------------------------

struct FramePool<Key: Hashable & Sendable, Element: Sendable>: Sendable {
    private struct Entry: Sendable {
        let element: Element
        let made: UInt64
        var used: UInt64
        var lent: UInt64
    }

    private let idleFrames: UInt64
    private var entries: [Key: [Entry]] = [:]
    private var loans: [ObjectIdentifier: (key: Key, index: Int)] = [:]
    private var frame: UInt64 = 1

    init(idleFrames: Int) { self.idleFrames = UInt64(max(idleFrames, 1)) }

    var elements: [Element] { entries.values.flatMap { held in held.map(\.element) } }

    var lent: [Element] { entries.values.flatMap { [frame] held in held.prefix { entry in entry.lent == frame }.map(\.element) } }

    private func lentCount(of key: Key) -> Int { entries[key]?.partitioningIndex { [frame] entry in entry.lent != frame } ?? 0 }

    mutating func lend(_ key: Key, shared: Bool = false, _ make: () throws(RenderingError) -> Element) throws(RenderingError) -> Element {
        let place = shared ? 0 : lentCount(of: key)
        let known = entries[key]?.dropFirst(place).first
        let element = try known.map(\.element).value(orMaking: make)
        let entry = Entry(element: element, made: known?.made ?? frame, used: frame, lent: frame)
        entries[key, default: []].replaceSubrange(place..<(known == nil ? place : place + 1), with: [entry])
        loans[ObjectIdentifier(element as AnyObject)] = shared ? nil : (key, place)
        return element
    }

    mutating func giveBack(_ element: AnyObject) {
        loans.removeValue(forKey: ObjectIdentifier(element)).map { key, index in
            let last = lentCount(of: key) - 1
            entries[key]?[index].lent = 0
            entries[key]?.swapAt(index, last)
            entries[key]?[index..<last].first.map { moved in loans[ObjectIdentifier(moved.element as AnyObject)] = (key, index) }
        }
    }

    mutating func beginFrame(after frames: UInt64 = 1) {
        loans = [:]
        frame += frames
        let oldest = frame - min(frame, idleFrames)
        keep { entry in entry.used >= oldest }
    }

    mutating func discardFrame() {
        loans = [:]
        keep { [frame] entry in entry.made != frame }
    }

    mutating func removeAll() { (entries, loans) = ([:], [:]) }

    private mutating func keep(_ isKept: (Entry) -> Bool) {
        entries.filter { _, held in !held.allSatisfy(isKept) }.forEach { key, held in
            let kept = held.filter(isKept)
            entries[key] = kept.isEmpty ? nil : kept
        }
    }
}
