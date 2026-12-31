internal import Algorithms
internal import DequeModule

// --- [TYPES] ---------------------------------------------------------------------------

public struct History<Value: Equatable>: Equatable {
    public private(set) var current: Value
    public let limit: Int
    private var past: Deque<Value> = []
    private var future: Deque<Value> = []

    public init(_ current: Value, limit: Int = 64) {
        self.current = current
        self.limit = max(1, limit)
    }

    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    public mutating func commit(_ next: Value) { self = next == current ? self : recording(next) }

    private consuming func recording(_ next: Value) -> Self {
        past.removeFirst(past.count == limit ? 1 : 0)
        past.append(exchange(&current, with: next))
        future = []
        return self
    }

    public mutating func amend(_ next: Value) { current = next }

    @discardableResult public mutating func undo() -> Bool { Self.step(&current, from: &past, to: &future) }

    @discardableResult public mutating func redo() -> Bool { Self.step(&current, from: &future, to: &past) }

    private static func step(_ current: inout Value, from source: inout Deque<Value>, to destination: inout Deque<Value>) -> Bool {
        switch source.popLast() {
        case let next?:
            destination.append(exchange(&current, with: next))
            return true
        case nil: return false
        }
    }

    public func mapping(_ transform: (Value) -> Value) -> Self {
        var mapped = Self(transform(current), limit: limit)
        let latest = CollectionOfOne(mapped.current)
        func steps(_ values: Deque<Value>) -> Deque<Value> {
            let pairs = chain(values.map(transform), latest).adjacentPairs()
            return Deque(pairs.lazy.filter { $0.0 != $0.1 }.map(\.0))
        }
        mapped.past = steps(past)
        mapped.future = steps(future)
        return mapped
    }
}

extension History: Sendable where Value: Sendable {}
