internal import Algorithms
internal import DequeModule

// --- [TYPES] ---------------------------------------------------------------------------

public struct History<Value: Equatable>: Equatable {
    public struct Group<Key: Equatable> {
        public let key: Key
        public let opening: History
        public private(set) var accepted: History

        public init(_ key: Key, in history: History) { (self.key, opening, accepted) = (key, history, history) }

        public func taking(_ next: Value) -> History {
            switch next {
            case opening.current: opening.replacing(next)
            case _ where accepted.current == opening.current: opening.recording(next)
            default: accepted.replacing(next)
            }
        }

        public consuming func accepting(_ history: History) -> Self {
            accepted = history
            return self
        }
    }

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
    public mutating func amend(_ next: Value) { self = replacing(next) }
    @discardableResult public mutating func undo() -> Bool { Self.step(&current, from: &past, to: &future) }
    @discardableResult public mutating func redo() -> Bool { Self.step(&current, from: &future, to: &past) }

    public func mapping<Output: Equatable, Failure: Error>(_ transform: (Value) throws(Failure) -> Output) throws(Failure) -> History<Output> {
        var mapped = History<Output>(try transform(current), limit: limit)
        let latest = CollectionOfOne(mapped.current)
        func steps(_ values: Deque<Value>) throws(Failure) -> Deque<Output> {
            let pairs = chain(try values.map(transform), latest).adjacentPairs()
            return Deque(pairs.lazy.filter { earlier, later in earlier != later }.map(\.0))
        }
        mapped.past = try steps(past)
        mapped.future = try steps(future)
        return mapped
    }

    private consuming func replacing(_ next: Value) -> Self {
        current = next
        return self
    }

    private consuming func recording(_ next: Value) -> Self {
        past.removeFirst(past.count == limit ? 1 : 0)
        past.append(exchange(&current, with: next))
        future = []
        return self
    }

    private static func step(_ current: inout Value, from source: inout Deque<Value>, to destination: inout Deque<Value>) -> Bool {
        switch source.popLast() {
        case let next?:
            destination.append(exchange(&current, with: next))
            return true
        case nil: return false
        }
    }
}

extension History: Sendable where Value: Sendable {}
extension History.Group: Sendable where Value: Sendable, Key: Sendable {}
