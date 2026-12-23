internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

public struct MultitouchContact: Hashable, Sendable {
    public struct State: RawRepresentable, Hashable, Codable, Sendable, CaseIterable {
        public static let notTracking = Self(rawValue: 0)
        public static let startInRange = Self(rawValue: 1)
        public static let hoverInRange = Self(rawValue: 2)
        public static let makeTouch = Self(rawValue: 3)
        public static let touching = Self(rawValue: 4)
        public static let breakTouch = Self(rawValue: 5)
        public static let lingerInRange = Self(rawValue: 6)
        public static let outOfRange = Self(rawValue: 7)

        public static let allCases: [Self] = [.notTracking, .startInRange, .hoverInRange, .makeTouch, .touching, .breakTouch, .lingerInRange, .outOfRange]

        public let rawValue: UInt32

        public init(rawValue: UInt32) { self.rawValue = rawValue }

        public var isTouching: Bool { self == .makeTouch || self == .touching }
    }

    public let pathID: Int32
    public let fingerID: Int32
    public let state: State
    public let x: Double
    public let y: Double
    public let majorAxis: Double
    public let minorAxis: Double
    public let angle: Double
    public let zTotal: Double
    public let forceGrams: Double

    public init(pathID: Int32, fingerID: Int32, state: State, x: Double, y: Double, majorAxis: Double = 0, minorAxis: Double = 0, angle: Double = 0, zTotal: Double = 0, forceGrams: Double = 0) {
        (self.pathID, self.fingerID, self.state, self.x, self.y) = (pathID, fingerID, state, x, y)
        (self.majorAxis, self.minorAxis, self.angle, self.zTotal, self.forceGrams) = (majorAxis, minorAxis, angle, zTotal, forceGrams)
    }
}

extension MultitouchContact {
    init(_ touch: MTTouch) {
        self.init(
            pathID: touch.pathIndex, fingerID: touch.fingerID, state: State(rawValue: UInt32(bitPattern: touch.state)), x: Double(touch.normalized.position.x), y: Double(touch.normalized.position.y),
            majorAxis: Double(touch.majorAxis), minorAxis: Double(touch.minorAxis), angle: Double(touch.angle), zTotal: Double(touch.zTotal), forceGrams: Double(touch.force))
    }
}
