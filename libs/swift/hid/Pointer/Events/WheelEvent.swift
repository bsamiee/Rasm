public import AppKit
public import CoreGraphics
internal import Darwin
internal import Encoding
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WheelEvent: Equatable, Sendable {
    public enum Unit: Equatable, Sendable {
        case points
        case lines
    }

    public enum Direction: Equatable, Sendable {
        case unchanged
        case natural
        case reversed
        case suppress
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
            let direct: NSEvent.Phase? =
                switch words.x {
                case 0: []
                case Int64(CGScrollPhase.began.rawValue): .began
                case Int64(CGScrollPhase.changed.rawValue): .changed
                case Int64(CGScrollPhase.ended.rawValue): .ended
                case Int64(CGScrollPhase.cancelled.rawValue): .cancelled
                case Int64(CGScrollPhase.mayBegin.rawValue): .mayBegin
                default: nil
                }
            let momentum: NSEvent.Phase? =
                switch words.y {
                case Int64(CGMomentumScrollPhase.none.rawValue): []
                case Int64(CGMomentumScrollPhase.begin.rawValue): .began
                case Int64(CGMomentumScrollPhase.continuous.rawValue): .changed
                case Int64(CGMomentumScrollPhase.end.rawValue): .ended
                default: nil
                }
            switch (direct, momentum) {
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
        public var fractionalDelta: SIMD3<Double> { SIMD3<Double>(fixedPointDelta) / Double.fixedPointScale }

        public func displacement(pointsPerLine: Double) -> SIMD2<Double> {
            let lines = fractionalDelta.replacing(with: SIMD3<Double>(lineDelta), where: fixedPointDelta .== 0)
            let points = SIMD3<Double>(pointDelta).replacing(with: lines * pointsPerLine, where: pointDelta .== 0)
            return SIMD2(points.x, points.y)
        }

        public func timing(readAt now: Duration) -> Timing? { Timing(phaseWords, at: Duration(eventTime: timestamp, readAt: now)) }

        public func makeEvent(source: CGEventSource, at location: CGPoint, mirroringVertical: Bool = false) throws(PointerError) -> CGEvent {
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
            try write(.horizontal, to: event)
            try write(.vertical, to: event, mirror: mirroringVertical)
            try write(.depth, to: event)
            event.setIntegerValueField(.scrollWheelEventScrollCount, value: scrollCount)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phaseWords.x)
            event.setIntegerValueField(.scrollWheelEventMomentumOptionPhase, value: phaseWords.z)
            try PointerError.require(event.getIntegerValueField(.scrollWheelEventMomentumPhase) == phaseWords.y, .unrepresentable(Double(phaseWords.y)))
            event.isDirectionInvertedFromDevice = isDirectionInvertedFromDevice
            event.setIntegerValueField(.eventSourceUserData, value: source.userData)
            event.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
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
    public let unit: Unit
    public let timing: Timing
    @Init(default: false) public let isDirectionInvertedFromDevice: Bool
    @Init(default: NSEvent.ModifierFlags()) public let modifiers: NSEvent.ModifierFlags
    @Init(default: CGPoint.zero) public let locationInWindow: CGPoint

    public init?(_ event: NSEvent) {
        switch (event.type, Duration(secondCount: event.timestamp)) {
        case (.scrollWheel, let timestamp?):
            self.init(
                delta: CGVector(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY), unit: event.hasPreciseScrollingDeltas ? .points : .lines,
                timing: Timing(direct: event.phase, timestamp: timestamp, momentum: event.momentumPhase), isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
                modifiers: event.modifierFlags, locationInWindow: event.locationInWindow)
        default: return nil
        }
    }

    public var hasMotion: Bool { delta.dx.isFinite && delta.dy.isFinite && delta != .zero }

    public func points(lineSize: CGSize) -> CGVector {
        switch unit {
        case .points: delta
        case .lines: CGVector(dx: delta.dx * lineSize.width, dy: delta.dy * lineSize.height)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDScrollAxis {
    private var fields: (line: CGEventField, fixed: CGEventField, point: CGEventField, motion: (raw: CGEventField, accelerated: CGEventField)?) {
        switch self {
        case .horizontal: (.scrollWheelEventDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventPointDeltaAxis2, (.scrollWheelEventRawDeltaAxis2, .scrollWheelEventAcceleratedDeltaAxis2))
        case .vertical: (.scrollWheelEventDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventPointDeltaAxis1, (.scrollWheelEventRawDeltaAxis1, .scrollWheelEventAcceleratedDeltaAxis1))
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
        let fields = fields
        event.setIntegerValueField(fields.line, value: Int64(line))
        event.setIntegerValueField(fields.fixed, value: Int64(fixed))
        event.setIntegerValueField(fields.point, value: Int64(point))
        switch fields.motion {
        case let motion?:
            event.setDoubleValueField(motion.raw, value: raw)
            event.setDoubleValueField(motion.accelerated, value: accelerated)
        case nil: ()
        }
    }
}

extension CGEvent {
    fileprivate var phaseWords: SIMD3<Int64> {
        SIMD3(getIntegerValueField(.scrollWheelEventScrollPhase), getIntegerValueField(.scrollWheelEventMomentumPhase), getIntegerValueField(.scrollWheelEventMomentumOptionPhase))
    }
}
