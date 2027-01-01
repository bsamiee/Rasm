internal import Algorithms
public import CoreGraphics
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct MultitouchContact: Hashable, Sendable {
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
        fileprivate var isKnown: Bool { rawValue <= Self.outOfRange.rawValue }

        func continues(_ previous: Self) -> Bool { self == .touching && previous.isTouching || self == .makeTouch && previous == .makeTouch }
    }

    @MemberwiseInit(.public) public struct Identity: Comparable, Hashable, Sendable {
        public let pathID: Int32
        public let fingerID: Int32

        public static func < (lhs: Self, rhs: Self) -> Bool { (lhs.pathID, lhs.fingerID) < (rhs.pathID, rhs.fingerID) }
    }

    public let pathID: Int32
    public let fingerID: Int32
    public let handID: Int32
    public let state: State
    public let position: CGPoint
    public let velocity: CGVector?
    public let majorAxis: Double?
    public let minorAxis: Double?
    public let angle: Double?
    public let zTotal: Double?
    public let zDensity: Double?
    public let force: Double?
    public let absolutePosition: CGPoint?
    public let absoluteVelocity: CGVector?
    public let flags: UInt16?
    public let secondaryAngle: Double?
    fileprivate let hasSelectionGeometry: Bool

    public init(
        pathID: Int32, fingerID: Int32, handID: Int32 = 0, state: State, position: CGPoint, velocity: CGVector? = nil, majorAxis: Double? = nil, minorAxis: Double? = nil, angle: Double? = nil,
        zTotal: Double? = nil, zDensity: Double? = nil, force: Double? = nil, absolutePosition: CGPoint? = nil, absoluteVelocity: CGVector? = nil, flags: UInt16? = nil, secondaryAngle: Double? = nil
    ) {
        func vector(_ value: CGVector) -> CGVector? { value.dx.isFinite && value.dy.isFinite ? value : nil }
        func magnitude(_ value: Double) -> Double? { value.isFinite && value >= 0 ? value : nil }
        func orientation(_ value: Double) -> Double? { value.isFinite ? value : nil }
        (self.pathID, self.fingerID, self.handID) = (pathID, fingerID, handID)
        self.state = state
        self.position = position
        self.velocity = velocity.flatMap(vector)
        let major = majorAxis.flatMap(magnitude)
        self.majorAxis = major
        hasSelectionGeometry = position.x.isFinite && position.y.isFinite && (majorAxis == nil || major != nil)
        self.minorAxis = minorAxis.flatMap(magnitude)
        self.angle = angle.flatMap(orientation)
        self.zTotal = zTotal.flatMap(magnitude)
        self.zDensity = zDensity.flatMap(magnitude)
        self.force = force.flatMap(magnitude)
        self.absolutePosition = absolutePosition.flatMap { $0.x.isFinite && $0.y.isFinite ? $0 : nil }
        self.absoluteVelocity = absoluteVelocity.flatMap(vector)
        self.flags = flags
        self.secondaryAngle = secondaryAngle.flatMap(orientation)
    }

    public var identity: Identity { Identity(pathID: pathID, fingerID: fingerID) }

    public var area: Double? {
        switch (majorAxis, minorAxis) {
        case (let major?, let minor?):
            let area = major * minor * .pi
            return area.isFinite && area > 0 ? area : nil
        default: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MultitouchContact {
    init(_ touch: mt_touch, supportsForce: Bool) {
        func position(_ point: mt_point) -> CGPoint { CGPoint(x: Double(point.x), y: Double(point.y)) }
        func velocity(_ point: mt_point) -> CGVector { CGVector(dx: Double(point.x), dy: Double(point.y)) }
        self.init(
            pathID: touch.path_index, fingerID: touch.finger_id, handID: touch.hand_id, state: State(rawValue: UInt32(bitPattern: touch.state)), position: position(touch.normalized.position),
            velocity: velocity(touch.normalized.velocity), majorAxis: Double(touch.major_axis), minorAxis: Double(touch.minor_axis), angle: Double(touch.angle), zTotal: Double(touch.z_total),
            zDensity: Double(touch.z_density), force: supportsForce ? Double(touch.force) : nil, absolutePosition: position(touch.absolute.position),
            absoluteVelocity: velocity(touch.absolute.velocity), flags: touch.flags, secondaryAngle: Double(touch.secondary_angle))
    }
}

extension MultitouchDevice.Frame {
    public var touching: some Collection<MultitouchContact> { contacts.lazy.filter(\.state.isTouching) }
    public var touchingCount: Int { touching.count }
    public var maximumForce: Double? { aggregate(\.force, by: max) }
    public var totalForce: Double? { aggregate(\.force, by: +) }
    public var totalArea: Double? { aggregate(\.area, by: +) }

    public func motion(since previous: Self) -> (translation: CGVector, elapsed: Duration)? {
        func sameTouch(_ current: MultitouchContact, _ prior: MultitouchContact) -> Bool { current.identity == prior.identity && current.state.continues(prior.state) }
        let interval = deviceID == previous.deviceID && previous.timestamp >= .zero && timestamp > previous.timestamp ? timestamp - previous.timestamp : nil
        return interval.flatMap { elapsed in
            switch (orderedTouches, previous.orderedTouches) {
            case (let current?, let prior?) where !current.isEmpty && current.elementsEqual(prior, by: sameTouch):
                let sum = zip(current, prior).reduce(CGVector.zero) { total, pair in
                    let (end, start) = pair
                    return CGVector(dx: total.dx + (end.position.x - start.position.x), dy: total.dy + (end.position.y - start.position.y))
                }
                let count = Double(current.count)
                return sum.dx.isFinite && sum.dy.isFinite ? (CGVector(dx: sum.dx / count, dy: sum.dy / count), elapsed) : nil
            default: return nil
            }
        }
    }

    private func aggregate(_ measure: (MultitouchContact) -> Double?, by combine: (Double, Double) -> Double) -> Double? {
        orderedTouches.flatMap { rows in
            let result = rows.dropFirst().reduce(rows.first.flatMap(measure)) { total, contact in total.flatMap { prior in measure(contact).map { combine(prior, $0) } } }
            return result.flatMap { $0.isFinite ? $0 : nil }
        }
    }

    var orderedTouches: [MultitouchContact]? {
        func precedes(_ first: MultitouchContact, _ second: MultitouchContact) -> Bool { first.identity < second.identity }
        let ordered = contacts.adjacentPairs().allSatisfy(precedes)
        let rows = ordered ? contacts : contacts.sorted(by: precedes)
        let unique = ordered || rows.adjacentPairs().allSatisfy(precedes)
        switch rows {
        case _ where !unique: return nil
        case _ where rows.allSatisfy({ $0.state.isTouching && $0.hasSelectionGeometry }): return rows
        case _ where rows.contains(where: { !$0.state.isKnown || $0.state.isTouching && !$0.hasSelectionGeometry }): return nil
        default: return rows.filter(\.state.isTouching)
        }
    }
}

extension [MultitouchContact] {
    var centroid: CGPoint {
        let sum = reduce(CGPoint.zero) { sum, contact in CGPoint(x: sum.x + contact.position.x, y: sum.y + contact.position.y) }
        return CGPoint(x: sum.x / Double(count), y: sum.y / Double(count))
    }
}
