public import CoreGraphics
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MultitouchContact: Hashable, Sendable {
    @MemberwiseInit(.public) public struct State: RawRepresentable, Hashable, Codable, Sendable, CaseIterable {
        public static let notTracking = Self(rawValue: 0)
        public static let startInRange = Self(rawValue: 1)
        public static let hoverInRange = Self(rawValue: 2)
        public static let makeTouch = Self(rawValue: 3)
        public static let touching = Self(rawValue: 4)
        public static let breakTouch = Self(rawValue: 5)
        public static let lingerInRange = Self(rawValue: 6)
        public static let outOfRange = Self(rawValue: 7)

        public static let allCases: [Self] = (notTracking.rawValue...outOfRange.rawValue).map(Self.init(rawValue:))

        public let rawValue: UInt32

        public var isTouching: Bool { self == .makeTouch || self == .touching }
    }

    public let pathID: Int32
    public let fingerID: Int32
    @Init(default: Int32(0)) public let handID: Int32
    public let state: State
    public let position: CGPoint
    @Init(default: CGVector.zero) public let velocity: CGVector
    @Init(default: 0.0) public let majorAxis: Double
    @Init(default: 0.0) public let minorAxis: Double
    @Init(default: 0.0) public let angle: Double
    @Init(default: 0.0) public let zTotal: Double
    @Init(default: 0.0) public let zDensity: Double
    @Init(default: 0.0) public let forceGrams: Double
}

extension MultitouchContact {
    init(_ touch: mt_touch) {
        let (position, velocity) = (touch.normalized.position, touch.normalized.velocity)
        self.init(
            pathID: touch.path_index, fingerID: touch.finger_id, handID: touch.hand_id, state: State(rawValue: UInt32(bitPattern: touch.state)),
            position: CGPoint(x: Double(position.x), y: Double(position.y)), velocity: CGVector(dx: Double(velocity.x), dy: Double(velocity.y)), majorAxis: Double(touch.major_axis),
            minorAxis: Double(touch.minor_axis), angle: Double(touch.angle), zTotal: Double(touch.z_total), zDensity: Double(touch.z_density), forceGrams: Double(touch.force))
    }
}
