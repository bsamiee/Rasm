internal import Algorithms

// --- [TYPES] ---------------------------------------------------------------------------

struct FramePool<Key: Hashable & Sendable, Element: Sendable>: Sendable {
    private struct Entry: Sendable {
        let element: Element
        let made: UInt64
        var used: UInt64
    }

    private let idleFrames: UInt64
    private var entries: [Key: [Entry]] = [:]
    private var frame: UInt64 = 0

    init(idleFrames: Int) { self.idleFrames = UInt64(max(idleFrames, 1)) }

    var elements: [Element] { entries.values.flatMap { held in held.map(\.element) } }

    mutating func lend(_ key: Key, shared: Bool = false, _ make: () throws(RenderingError) -> Element) throws(RenderingError) -> Element {
        let place = shared ? 0 : entries[key]?.partitioningIndex { [frame] entry in entry.used != frame } ?? 0
        switch entries[key]?.dropFirst(place).first?.element {
        case let element?:
            entries[key]?[place].used = frame
            return element
        case nil:
            let element = try make()
            entries[key, default: []].append(Entry(element: element, made: frame, used: frame))
            return element
        }
    }

    mutating func beginFrame() {
        frame += 1
        let oldest = frame - min(frame, idleFrames)
        keep { entry in entry.used >= oldest }
    }

    mutating func discardFrame() { keep { [frame] entry in entry.made != frame } }

    mutating func removeAll() { entries = [:] }

    private mutating func keep(_ isKept: (Entry) -> Bool) {
        entries.filter { _, held in !held.allSatisfy(isKept) }.forEach { key, held in
            let kept = held.filter(isKept)
            entries[key] = kept.isEmpty ? nil : kept
        }
    }
}
