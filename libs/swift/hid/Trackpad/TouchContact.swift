internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

public struct TouchContactState: RawRepresentable, Hashable, Codable, Sendable, CaseIterable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let notTracking = Self(rawValue: 0)
    public static let startInRange = Self(rawValue: 1)
    public static let hoverInRange = Self(rawValue: 2)
    public static let makeTouch = Self(rawValue: 3)
    public static let touching = Self(rawValue: 4)
    public static let breakTouch = Self(rawValue: 5)
    public static let lingerInRange = Self(rawValue: 6)
    public static let outOfRange = Self(rawValue: 7)

    public static let allCases: [Self] = [
        .notTracking,
        .startInRange,
        .hoverInRange,
        .makeTouch,
        .touching,
        .breakTouch,
        .lingerInRange,
        .outOfRange,
    ]

    public var isTouching: Bool { self == .makeTouch || self == .touching }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct MultitouchContact: Hashable, Sendable {
    public let pathID: Int32
    public let fingerID: Int32
    public let state: TouchContactState
    public let x: Double
    public let y: Double
    public internal(set) var majorAxis: Double
    public internal(set) var minorAxis: Double
    public internal(set) var angle: Double
    public internal(set) var pressure: Double

    public init(
        pathID: Int32,
        fingerID: Int32,
        state: TouchContactState,
        x: Double,
        y: Double,
        majorAxis: Double = 0,
        minorAxis: Double = 0,
        angle: Double = 0,
        pressure: Double = 1
    ) {
        (self.pathID, self.fingerID, self.state, self.x, self.y) = (pathID, fingerID, state, x, y)
        (self.majorAxis, self.minorAxis, self.angle, self.pressure) = (majorAxis, minorAxis, angle, pressure)
    }
}

extension MultitouchContact {
    init(_ touch: MTTouch) {
        self.init(
            pathID: touch.path_index,
            fingerID: touch.finger_id,
            state: TouchContactState(rawValue: UInt32(bitPattern: touch.state)),
            x: Double(touch.normalized.position.x),
            y: Double(touch.normalized.position.y),
            majorAxis: Double(touch.major_axis),
            minorAxis: Double(touch.minor_axis),
            angle: Double(touch.angle),
            pressure: Double(touch.z_total)
        )
    }
}
