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
        var isKnown: Bool { rawValue <= Self.outOfRange.rawValue }
    }

    @MemberwiseInit(.public) public struct Identity: Comparable, Hashable, Sendable {
        public let pathID: Int32
        public let fingerID: Int32

        public static func < (lhs: Self, rhs: Self) -> Bool { (lhs.pathID, lhs.fingerID) < (rhs.pathID, rhs.fingerID) }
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
    @Init(default: nil) public let forceGrams: Double?
    @Init(default: nil) public let absolutePosition: CGPoint?
    @Init(default: nil) public let absoluteVelocity: CGVector?
    @Init(default: nil) public let flags: UInt16?
    @Init(default: nil) public let secondaryAngle: Double?

    public var identity: Identity { Identity(pathID: pathID, fingerID: fingerID) }
}

extension MultitouchContact {
    init(_ touch: mt_touch) {
        func position(_ point: mt_point) -> CGPoint { CGPoint(x: Double(point.x), y: Double(point.y)) }
        func velocity(_ point: mt_point) -> CGVector { CGVector(dx: Double(point.x), dy: Double(point.y)) }
        self.init(
            pathID: touch.path_index, fingerID: touch.finger_id, handID: touch.hand_id, state: State(rawValue: UInt32(bitPattern: touch.state)),
            position: position(touch.normalized.position), velocity: velocity(touch.normalized.velocity), majorAxis: Double(touch.major_axis), minorAxis: Double(touch.minor_axis),
            angle: Double(touch.angle), zTotal: Double(touch.z_total), zDensity: Double(touch.z_density), forceGrams: Double(touch.force),
            absolutePosition: position(touch.absolute.position), absoluteVelocity: velocity(touch.absolute.velocity), flags: touch.flags, secondaryAngle: Double(touch.secondary_angle))
    }
}
