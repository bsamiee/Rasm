internal import Algorithms

// --- [TYPES] ---------------------------------------------------------------------------

public struct History<Value: Equatable>: Equatable {
    public private(set) var current: Value
    public let limit: Int
    private var past: [Value] = []
    private var future: [Value] = []

    public init(_ current: Value, limit: Int = 64) {
        self.current = current
        self.limit = max(1, limit)
    }

    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    public mutating func commit(_ next: Value) {
        switch next == current {
        case true: break
        case false:
            past = past.suffix(limit - 1) + [exchange(&current, with: next)]
            future = []
        }
    }

    public mutating func amend(_ next: Value) { current = next }

    @discardableResult public mutating func undo() -> Bool { Self.step(&current, from: &past, to: &future) }

    @discardableResult public mutating func redo() -> Bool { Self.step(&current, from: &future, to: &past) }

    private static func step(_ current: inout Value, from source: inout [Value], to destination: inout [Value]) -> Bool {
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
        func steps(_ values: [Value]) -> [Value] {
            let pairs = chain(values.map(transform), latest).adjacentPairs()
            return pairs.lazy.filter { $0.0 != $0.1 }.map(\.0)
        }
        mapped.past = steps(past)
        mapped.future = steps(future)
        return mapped
    }
}

extension History: Sendable where Value: Sendable {}
