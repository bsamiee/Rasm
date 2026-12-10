// --- [TYPES] ---------------------------------------------------------------------------

public struct EffectDriver: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let clock = Self(rawValue: 1 << 0)
    public static let hover = Self(rawValue: 1 << 1)
    public static let drag = Self(rawValue: 1 << 2)

    public static let interactive: Self = [.clock, .hover, .drag]
}
