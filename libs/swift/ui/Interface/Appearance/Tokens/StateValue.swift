public import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct ControlState: OptionSet, Hashable, Sendable {
    public static let hovered = Self(rawValue: 1)
    public static let focused = Self(rawValue: 2)
    public static let pressed = Self(rawValue: 4)
    public static let dragged = Self(rawValue: 8)
    public static let mixed = Self(rawValue: 16)
    public static let selected = Self(rawValue: 32)
    public static let filled = Self(rawValue: 64)
    public static let running = Self(rawValue: 128)
    public static let failed = Self(rawValue: 256)
    public static let disabled = Self(rawValue: 512)

    public let rawValue: Int

    public init(rawValue: Int) { self.rawValue = rawValue }
}

public struct StateValue<Value> {
    public var rest: Value
    public var overrides: OrderedDictionary<ControlState, Value>

    public init(_ rest: Value, _ overrides: OrderedDictionary<ControlState, Value> = [:]) { (self.rest, self.overrides) = (rest, overrides) }

    public subscript(state: ControlState) -> Value { overrides.elements.last { held, _ in state.isSuperset(of: held) }?.value ?? rest }
}

extension StateValue: Equatable where Value: Equatable {}
extension StateValue: Hashable where Value: Hashable {}
extension StateValue: Sendable where Value: Sendable {}
