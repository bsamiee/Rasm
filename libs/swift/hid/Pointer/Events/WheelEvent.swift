public import AppKit
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WheelEvent: Equatable, Sendable {
    public enum Unit: Equatable, Sendable {
        case points
        case lines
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

        private static let directPhases: [UInt32: NSEvent.Phase] = [
            0: [], CGScrollPhase.began.rawValue: .began, CGScrollPhase.changed.rawValue: .changed, CGScrollPhase.ended.rawValue: .ended, CGScrollPhase.cancelled.rawValue: .cancelled,
            CGScrollPhase.mayBegin.rawValue: .mayBegin
        ]

        private static let momentumPhases: [UInt32: NSEvent.Phase] = [
            CGMomentumScrollPhase.none.rawValue: [], CGMomentumScrollPhase.begin.rawValue: .began, CGMomentumScrollPhase.continuous.rawValue: .changed, CGMomentumScrollPhase.end.rawValue: .ended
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

        fileprivate init?(_ words: SIMD3<Int64>, at timestamp: Duration) {
            let direct = UInt32(exactly: words.x).flatMap { word in Self.directPhases[word] }
            let momentum = UInt32(exactly: words.y).flatMap { word in Self.momentumPhases[word] }
            switch (direct, momentum) {
            case (let direct?, let momentum?) where words.z == 0 || !direct.union(momentum).isEmpty: self.init(direct: direct, timestamp: timestamp, momentum: momentum)
            default: return nil
            }
        }

        public var phase: NSEvent.Phase { isMomentum ? momentum : direct }
        public var isMomentum: Bool { !momentum.isEmpty }
        public var startsSequence: Bool { stage == .impulse || stage == .gesture(.began) }

        public var stage: Stage {
            switch (GesturePhase(phase), phase) {
            case (let phase?, _): isMomentum ? .momentum(phase) : .gesture(phase)
            case (nil, []): .impulse
            case (nil, .mayBegin) where !isMomentum: .preview
            case (nil, _): .ignored
            }
        }

        var hasChanged: Bool { phase.contains(.changed) }
    }

    @MemberwiseInit(.private) public struct Quartz: Equatable, Sendable {
        public let timestamp: CGEventTimestamp
        public let location: CGPoint
        public let flags: CGEventFlags
        public let sourceUserData: Int64
        public let isContinuous: Bool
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
                self.init(
                    timestamp: event.timestamp, location: event.location, flags: event.flags, sourceUserData: event.getIntegerValueField(.eventSourceUserData),
                    isContinuous: event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0, scrollCount: event.getIntegerValueField(.scrollWheelEventScrollCount), phaseWords: event.phaseWords,
                    lineDelta: event.words(.scrollWheelEventDeltaAxis2, .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis3),
                    fixedPointDelta: event.words(.scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis3),
                    pointDelta: event.words(.scrollWheelEventPointDeltaAxis2, .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis3),
                    rawDelta: SIMD2(event.getDoubleValueField(.scrollWheelEventRawDeltaAxis2), event.getDoubleValueField(.scrollWheelEventRawDeltaAxis1)),
                    acceleratedDelta: SIMD2(event.getDoubleValueField(.scrollWheelEventAcceleratedDeltaAxis2), event.getDoubleValueField(.scrollWheelEventAcceleratedDeltaAxis1)))
            default: return nil
            }
        }

        public var fractionalDelta: SIMD3<Double> { SIMD3<Double>(fixedPointDelta) / Double.fixedPointScale }

        public func timing(readAt now: Duration) -> Timing? { Timing(phaseWords, at: Duration(eventTime: timestamp, readAt: now)) }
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

extension CGEvent {
    fileprivate var phaseWords: SIMD3<Int64> { words(.scrollWheelEventScrollPhase, .scrollWheelEventMomentumPhase, .scrollWheelEventMomentumOptionPhase) }

    fileprivate func words(_ x: CGEventField, _ y: CGEventField, _ z: CGEventField) -> SIMD3<Int64> { SIMD3(getIntegerValueField(x), getIntegerValueField(y), getIntegerValueField(z)) }
}
