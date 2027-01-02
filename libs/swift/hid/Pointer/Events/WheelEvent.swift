public import AppKit
public import CoreGraphics
internal import Darwin
internal import Encoding
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum GesturePhase: Hashable, Sendable {
    case began
    case changed
    case ended
    case cancelled

    private static let precedence: [(phase: NSEvent.Phase, gesture: Self)] = [(.cancelled, .cancelled), (.ended, .ended), (.began, .began), ([.changed, .stationary], .changed)]

    public init?(_ phase: NSEvent.Phase) {
        switch Self.precedence.first(where: { entry in !phase.isDisjoint(with: entry.phase) }) {
        case let entry?: self = entry.gesture
        case nil: return nil
        }
    }

    public init?(gesture phase: CGGesturePhase) {
        switch phase {
        case .began: self = .began
        case .changed: self = .changed
        case .ended: self = .ended
        case .cancelled: self = .cancelled
        default: return nil
        }
    }

    public var isTerminal: Bool { self == .ended || self == .cancelled }
}

@MemberwiseInit(.public) public struct WheelEvent: Equatable, Sendable {
    public enum Unit: Equatable, Sendable {
        case points
        case lines
    }

    public enum Direction: String, CaseIterable, Codable, Sendable {
        case natural
        case reversed
    }

    public enum Axis: String, CaseIterable, Codable, Sendable {
        case horizontal
        case vertical
        case depth

        public static let allCases = [Self.horizontal, .vertical, .depth]

        private var codes: (hid: HIDScrollAxis, mask: Axes) {
            switch self {
            case .horizontal: (.horizontal, .horizontal)
            case .vertical: (.vertical, .vertical)
            case .depth: (.depth, .depth)
            }
        }

        var hid: HIDScrollAxis { codes.hid }

        public var mask: Axes { codes.mask }
        public var index: Int { Int(hid.rawValue - HIDScrollAxis.horizontal.rawValue) }

        static func dominant(in delta: SIMD3<Double>) -> Self {
            let planar: Self = abs(delta.x) > abs(delta.y) ? .horizontal : .vertical
            return abs(delta.z) > abs(delta[planar.index]) ? .depth : planar
        }

        public func vector<Scalar: SIMDScalar & AdditiveArithmetic>(_ value: Scalar) -> SIMD3<Scalar> {
            var result = SIMD3<Scalar>(repeating: .zero)
            result[index] = value
            return result
        }
    }

    public struct Transform: Codable, Equatable, Sendable {
        public enum Permutation: String, CaseIterable, Codable, Sendable {
            case xyz, xzy, yxz, yzx, zxy, zyx

            var indices: SIMD3<Int> {
                switch self {
                case .xyz: SIMD3(0, 1, 2)
                case .xzy: SIMD3(0, 2, 1)
                case .yxz: SIMD3(1, 0, 2)
                case .yzx: SIMD3(1, 2, 0)
                case .zxy: SIMD3(2, 0, 1)
                case .zyx: SIMD3(2, 1, 0)
                }
            }
        }

        public var permutation: Permutation
        public var scale: SIMD3<Double> { didSet { scale = oldValue.replacing(with: scale, where: scale - scale .== 0) } }

        public init(permutation: Permutation = .xyz, scale: SIMD3<Double> = .one) {
            self.permutation = permutation
            self.scale = SIMD3<Double>.one.replacing(with: scale, where: scale - scale .== 0)
        }

        public func output(for source: Axis) -> (axis: Axis, gain: Double) {
            let order = permutation.indices
            let axis: Axis = order.x == source.index ? .horizontal : order.y == source.index ? .vertical : .depth
            return (axis, scale[axis.index])
        }

        public func output(for sources: Axes) -> Axes { Axis.allCases.reduce(Axes()) { result, axis in sources.contains(axis) ? result.union(output(for: axis).axis.mask) : result } }

        public func callAsFunction(_ delta: SIMD3<Double>) -> SIMD3<Double> {
            let indices = permutation.indices
            return SIMD3(delta[indices.x], delta[indices.y], delta[indices.z]) * scale
        }
    }

    @MemberwiseInit(.public) public struct Axes: OptionSet, Codable, Hashable, Sendable {
        public static let horizontal = Self(rawValue: 1)
        public static let vertical = Self(rawValue: 2)
        public static let depth = Self(rawValue: 4)

        public let rawValue: UInt8

        public init(horizontal: Bool = false, vertical: Bool = false, depth: Bool = false) { self = [horizontal ? .horizontal : [], vertical ? .vertical : [], depth ? .depth : []] }

        public init(_ axes: some Sequence<Axis>) { self = axes.reduce([]) { mask, axis in mask.union(axis.mask) } }

        public func contains(_ axis: Axis) -> Bool { contains(axis.mask) }
    }

    public enum CapturePhase: Equatable, Sendable {
        case gesture
        case handoff
        case momentum
    }

    @MemberwiseInit(.public) public struct Timing: Equatable, Sendable {
        public enum Stage: Equatable, Sendable {
            case ignored
            case preview
            case impulse
            case gesture(GesturePhase)
            case momentum(GesturePhase)
        }

        private static let directPhases: [Int64: NSEvent.Phase] = [
            0: [], Int64(CGScrollPhase.began.rawValue): .began, Int64(CGScrollPhase.changed.rawValue): .changed, Int64(CGScrollPhase.ended.rawValue): .ended,
            Int64(CGScrollPhase.cancelled.rawValue): .cancelled, Int64(CGScrollPhase.mayBegin.rawValue): .mayBegin
        ]
        private static let momentumPhases: [Int64: NSEvent.Phase] = [
            Int64(CGMomentumScrollPhase.none.rawValue): [], Int64(CGMomentumScrollPhase.begin.rawValue): .began, Int64(CGMomentumScrollPhase.continuous.rawValue): .changed,
            Int64(CGMomentumScrollPhase.end.rawValue): .ended
        ]

        public let direct: NSEvent.Phase
        public let timestamp: Duration
        @Init(default: NSEvent.Phase()) public let momentum: NSEvent.Phase

        public init?(scrollEvent event: CGEvent, readAt now: Duration) {
            switch event.type {
            case .scrollWheel: self.init(event.phaseWords, at: event.uptime(readAt: now))
            default: return nil
            }
        }

        init?(_ words: SIMD3<Int64>, at timestamp: @autoclosure () -> Duration) {
            switch (Self.directPhases[words.x], Self.momentumPhases[words.y]) {
            case (let direct?, let momentum?) where words.z == 0 || !direct.isEmpty || !momentum.isEmpty: self.init(direct: direct, timestamp: timestamp(), momentum: momentum)
            default: return nil
            }
        }

        public var phase: NSEvent.Phase { isMomentum ? momentum : direct }
        public var isMomentum: Bool { !momentum.isEmpty }
        public var startsSequence: Bool {
            let stage = stage
            return stage == .impulse || stage == .gesture(.began)
        }

        public var stage: Stage {
            switch (GesturePhase(phase), phase) {
            case (let phase?, _): isMomentum ? .momentum(phase) : .gesture(phase)
            case (nil, []): .impulse
            case (nil, .mayBegin) where !isMomentum: .preview
            case (nil, _): .ignored
            }
        }
    }

    @MemberwiseInit(.private) public struct Quartz: Codable, Equatable, Sendable {
        public let timestamp: CGEventTimestamp
        public let location: CGPoint
        private let flagBits: CGEventFlags.RawValue
        public let senderID: UInt64?
        public let sourceUserData: Int64
        public let isContinuous: Bool
        public let isDirectionInvertedFromDevice: Bool
        public let scrollCount: Int64
        public let phaseWords: SIMD3<Int64>
        public let lineDelta: SIMD3<Int64>
        public let fixedPointDelta: SIMD3<Int64>
        public let pointDelta: SIMD3<Int64>
        public let rawDelta: SIMD2<Double>
        public let acceleratedDelta: SIMD2<Double>

        public init?(_ event: CGEvent) {
            switch event.type {
            case .scrollWheel:
                let (x, y, z) = (HIDScrollAxis.horizontal.read(event), HIDScrollAxis.vertical.read(event), HIDScrollAxis.depth.read(event))
                self.init(
                    timestamp: event.timestamp, location: event.location, flagBits: event.flags.rawValue, senderID: event.senderID, sourceUserData: event.getIntegerValueField(.eventSourceUserData),
                    isContinuous: event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0, isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
                    scrollCount: event.getIntegerValueField(.scrollWheelEventScrollCount), phaseWords: event.phaseWords, lineDelta: SIMD3(x.line, y.line, z.line),
                    fixedPointDelta: SIMD3(x.fixed, y.fixed, z.fixed), pointDelta: SIMD3(x.point, y.point, z.point), rawDelta: SIMD2(x.raw, y.raw),
                    acceleratedDelta: SIMD2(x.accelerated, y.accelerated))
            default: return nil
            }
        }

        public var flags: CGEventFlags { CGEventFlags(rawValue: flagBits) }
        public static var resolution: Double { 1 / Double.fixedPointScale }
        public var fractionalDelta: SIMD3<Double> { SIMD3<Double>(fixedPointDelta) * Self.resolution }

        public func displacement(pointsPerLine: Double) -> SIMD3<Double> {
            let lines = fractionalDelta.replacing(with: SIMD3<Double>(lineDelta), where: fixedPointDelta .== 0)
            return SIMD3<Double>(pointDelta).replacing(with: lines * pointsPerLine, where: pointDelta .== 0)
        }

        public func timing(readAt now: Duration) -> Timing? { Timing(phaseWords, at: Duration(eventTime: timestamp, readAt: now)) }

        public func consumeImpulses(pointsPerLine: Double, _ consume: (Axis, Double) -> Bool) -> Axes {
            let delta = displacement(pointsPerLine: pointsPerLine)
            return Axis.allCases.reduce(Axes()) { axes, axis in
                let amount = delta[axis.index]
                return amount != 0 && consume(axis, amount) ? axes.union(axis.mask) : axes
            }
        }

        public var steps: SIMD3<Double> {
            let raw = SIMD3(rawDelta.x, rawDelta.y, 0)
            let lines = fractionalDelta.replacing(with: SIMD3<Double>(lineDelta), where: fixedPointDelta .== 0)
            return raw.replacing(with: lines, where: raw .== 0)
        }

        public var hasDepth: Bool { pointDelta.z != 0 || lineDelta.z != 0 || fixedPointDelta.z != 0 }

        public func makeEvent(source: CGEventSource, at location: CGPoint, mirroring mirrored: Axes = [], timestamp: CGEventTimestamp? = nil) throws(PointerError) -> CGEvent {
            try Range.finite.check(Double(location.x), Double(location.y))
            try PointerError.require(UInt32(exactly: flagBits) != nil, .unrepresentable(Double(flagBits)))
            try PointerError.require(Int32(exactly: scrollCount) != nil, .unrepresentable(Double(scrollCount)))
            try PointerError.require(UInt32(exactly: phaseWords.x) != nil, .unrepresentable(Double(phaseWords.x)))
            try PointerError.require(UInt32(exactly: phaseWords.z) != nil, .unrepresentable(Double(phaseWords.z)))
            let wheel = CGEvent(scrollWheelEvent2Source: source, units: isContinuous ? .pixel : .line, wheelCount: UInt32(lineDelta.scalarCount), wheel1: 0, wheel2: 0, wheel3: 0)
            let event = try PointerError.require(wheel, or: .eventCreation)
            event.location = location
            event.flags = flags
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: isContinuous ? 1 : 0)
            try Axis.allCases.forEach { axis throws(PointerError) in try write(axis.hid, to: event, mirror: mirrored.contains(axis)) }
            event.setIntegerValueField(.scrollWheelEventScrollCount, value: scrollCount)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phaseWords.x)
            event.setIntegerValueField(.scrollWheelEventMomentumOptionPhase, value: phaseWords.z)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: phaseWords.y)
            try PointerError.require(event.phaseWords == phaseWords, .unrepresentable(Double(phaseWords.y)))
            event.isDirectionInvertedFromDevice = isDirectionInvertedFromDevice
            event.setIntegerValueField(.eventSourceUserData, value: source.userData)
            event.timestamp = timestamp ?? clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            return event
        }

        private func write(_ axis: HIDScrollAxis, to event: CGEvent, mirror: Bool = false) throws(PointerError) {
            let component = Int(axis.rawValue - HIDScrollAxis.horizontal.rawValue)
            func integer<Word: FixedWidthInteger & SignedInteger>(_ vector: SIMD3<Int64>) throws(PointerError) -> Word {
                let value = vector[component]
                let word = try PointerError.require(Word(exactly: value), or: .unrepresentable(Double(value)))
                try PointerError.require(!mirror || word != .min, .unrepresentable(-Double(value)))
                return mirror ? -word : word
            }
            func scalar(_ vector: SIMD2<Double>) throws(PointerError) -> Double {
                let value = axis == .depth ? 0 : vector[component]
                try PointerError.require(value.isFinite && Float(exactly: value) != nil, .unrepresentable(value))
                return mirror ? -value : value
            }
            try axis.write(to: event, line: integer(lineDelta), fixed: integer(fixedPointDelta), point: integer(pointDelta), raw: scalar(rawDelta), accelerated: scalar(acceleratedDelta))
        }
    }

    public let delta: CGVector
    @Init(default: 0) public let depth: Double
    public let unit: Unit
    public let timing: Timing
    @Init(default: false) public let isDirectionInvertedFromDevice: Bool
    @Init(default: NSEvent.ModifierFlags()) public let modifiers: NSEvent.ModifierFlags
    @Init(default: CGPoint.zero) public let locationInWindow: CGPoint

    public init?(_ event: NSEvent) {
        switch (event.type, Duration(secondCount: event.timestamp)) {
        case (.scrollWheel, let timestamp?):
            self.init(
                delta: CGVector(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY), depth: event.deltaZ, unit: event.hasPreciseScrollingDeltas ? .points : .lines,
                timing: Timing(direct: event.phase, timestamp: timestamp, momentum: event.momentumPhase), isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
                modifiers: event.modifierFlags, locationInWindow: event.locationInWindow)
        default: return nil
        }
    }

    public var hasMotion: Bool { delta.dx.isFinite && delta.dy.isFinite && depth.isFinite && (delta != .zero || depth != 0) }

    public func points(perLine size: SIMD3<Double>) -> SIMD3<Double> {
        let vector = SIMD3(Double(delta.dx), Double(delta.dy), depth)
        return unit == .lines ? vector * size : vector
    }

    public func points(lineSize: CGSize) -> CGVector {
        let vector = points(perLine: SIMD3(Double(lineSize.width), Double(lineSize.height), 0))
        return CGVector(dx: vector.x, dy: vector.y)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDScrollAxis {
    private struct Motion {
        let raw: CGEventField
        let accelerated: CGEventField

        func write(to event: CGEvent, raw: Double, accelerated: Double) {
            event.setDoubleValueField(self.raw, value: raw)
            event.setDoubleValueField(self.accelerated, value: accelerated)
        }
    }

    private var fields: (line: CGEventField, fixed: CGEventField, point: CGEventField, motion: Motion?) {
        switch self {
        case .horizontal:
            (
                .scrollWheelEventDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventPointDeltaAxis2,
                Motion(raw: .scrollWheelEventRawDeltaAxis2, accelerated: .scrollWheelEventAcceleratedDeltaAxis2)
            )
        case .vertical:
            (
                .scrollWheelEventDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventPointDeltaAxis1,
                Motion(raw: .scrollWheelEventRawDeltaAxis1, accelerated: .scrollWheelEventAcceleratedDeltaAxis1)
            )
        case .depth: (.scrollWheelEventDeltaAxis3, .scrollWheelEventFixedPtDeltaAxis3, .scrollWheelEventPointDeltaAxis3, nil)
        }
    }

    func read(_ event: CGEvent) -> (line: Int64, fixed: Int64, point: Int64, raw: Double, accelerated: Double) {
        let fields = fields
        return (
            event.getIntegerValueField(fields.line), event.getIntegerValueField(fields.fixed), event.getIntegerValueField(fields.point), fields.motion.map { event.getDoubleValueField($0.raw) } ?? 0,
            fields.motion.map { event.getDoubleValueField($0.accelerated) } ?? 0
        )
    }

    func write(to event: CGEvent, line: Int16, fixed: Int32, point: Int32, raw: Double = 0, accelerated: Double = 0) {
        let (lineField, fixedField, pointField, motion) = fields
        event.setIntegerValueField(lineField, value: Int64(line))
        event.setIntegerValueField(fixedField, value: Int64(fixed))
        event.setIntegerValueField(pointField, value: Int64(point))
        motion?.write(to: event, raw: raw, accelerated: accelerated)
    }
}

extension CGEvent {
    fileprivate var phaseWords: SIMD3<Int64> {
        SIMD3(getIntegerValueField(.scrollWheelEventScrollPhase), getIntegerValueField(.scrollWheelEventMomentumPhase), getIntegerValueField(.scrollWheelEventMomentumOptionPhase))
    }
}
