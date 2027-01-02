private import AppKit
public import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WheelCapture<Owner> {
    public let owner: Owner
    public let phase: WheelEvent.CapturePhase
    public let timestamp: Duration

    public func map<Other>(_ transform: (Owner) -> Other) -> WheelCapture<Other> { WheelCapture<Other>(owner: transform(owner), phase: phase, timestamp: timestamp) }

    public func handoffDeadline(policy: WheelRoutingPolicy = WheelRoutingPolicy()) -> Duration {
        let (deadline, overflow) = timestamp.attoseconds.addingReportingOverflow(policy.momentumHandoff.attoseconds)
        return Duration(attoseconds: overflow ? .max : deadline)
    }

    public func isExpired(at time: Duration, policy: WheelRoutingPolicy = WheelRoutingPolicy()) -> Bool { phase == .handoff && time > handoffDeadline(policy: policy) }
}

extension WheelCapture: Equatable where Owner: Equatable {}
extension WheelCapture: Sendable where Owner: Sendable {}

public struct WheelRoutingPolicy: Codable, Equatable, Sendable {
    @Seconds public var momentumHandoff: Duration { didSet { momentumHandoff = max(.zero, momentumHandoff) } }
    public var admitsChangeWithoutBegan: Bool

    public init(momentumHandoff: Duration = .milliseconds(100), admitsChangeWithoutBegan: Bool = true) {
        self.momentumHandoff = max(.zero, momentumHandoff)
        self.admitsChangeWithoutBegan = admitsChangeWithoutBegan
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            momentumHandoff: try fields.decode(Seconds<Duration>.self, forKey: .momentumHandoff).wrappedValue, admitsChangeWithoutBegan: try fields.decode(Bool.self, forKey: .admitsChangeWithoutBegan)
        )
    }
}

public struct ScrollGesture: Sendable {
    public struct Sample: Equatable, Sendable {
        public let axis: WheelEvent.Axis
        public let phase: GesturePhase?
        public let releaseVelocity: SIMD3<Double>?
        public let isReplacedMomentum: Bool
    }

    private struct Track: Sendable {
        let axis: WheelEvent.Axis
        var velocity: SIMD3<Double>?
        var replacesMomentum: Bool
    }

    private let policy: WheelRoutingPolicy
    private var held: WheelCapture<Track>?

    public init(policy: WheelRoutingPolicy = WheelRoutingPolicy()) { self.policy = policy }

    public mutating func receive(_ delta: SIMD3<Double>, at timing: WheelEvent.Timing, replacingMomentum: Bool = false) -> Sample? {
        let prior = held
        let route = timing.route(prior, policy: policy) { _ in delta == .zero ? nil : Track(axis: .dominant(in: delta), velocity: nil, replacesMomentum: replacingMomentum) }
        let speed = Self.velocity(delta, at: timing, after: prior, policy: policy)
        held = route.capture?.map { track in Track(axis: track.axis, velocity: speed ?? track.velocity, replacesMomentum: track.replacesMomentum) }
        let phase: GesturePhase? =
            switch timing.stage {
            case .gesture(.began), .gesture(.changed): route.startsSequence ? .began : .changed
            case .momentum(.began), .momentum(.changed): prior?.phase == .handoff ? .began : .changed
            case .gesture(let phase), .momentum(let phase): phase
            case .impulse, .ignored, .preview: nil
            }
        return route.owner.map { track in
            let releases = timing.stage == .gesture(.ended) && track.replacesMomentum
            return Sample(axis: track.axis, phase: phase, releaseVelocity: releases ? speed ?? track.velocity ?? .zero : nil, isReplacedMomentum: timing.isMomentum && track.replacesMomentum)
        }
    }

    public mutating func keepMomentum() { held = held?.map { track in Track(axis: track.axis, velocity: nil, replacesMomentum: false) } }

    public mutating func cancel() { held = nil }

    private static func velocity(_ delta: SIMD3<Double>, at timing: WheelEvent.Timing, after prior: WheelCapture<Track>?, policy: WheelRoutingPolicy) -> SIMD3<Double>? {
        switch (timing.stage, prior) {
        case (.gesture(.changed), let held?) where held.phase == .gesture, (.gesture(.ended), let held?) where held.phase == .gesture:
            let gap = timing.timestamp - held.timestamp
            return timing.timestamp > held.handoffDeadline(policy: policy) ? .zero : delta == .zero || gap <= .zero ? nil : delta / (gap / .seconds(1))
        default: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WheelEvent.Timing {
    public func route<Owner>(
        _ held: WheelCapture<Owner>?, policy: WheelRoutingPolicy = WheelRoutingPolicy(), admit: (_ replaced: Owner?) -> Owner?
    ) -> (capture: WheelCapture<Owner>?, owner: Owner?, startsSequence: Bool) {
        let capture = held.flatMap { capture in capture.isExpired(at: timestamp, policy: policy) ? nil : capture }
        let isEarlier = capture.map { capture in timestamp < capture.timestamp } == true
        var coasts: Bool { capture.map { capture in timestamp <= capture.handoffDeadline(policy: policy) } == true }
        func pass(to phase: WheelEvent.CapturePhase) -> (WheelCapture<Owner>?, Owner?, Bool) {
            (capture.map { capture in WheelCapture(owner: capture.owner, phase: phase, timestamp: timestamp) }, capture?.owner, false)
        }
        switch (stage, capture?.phase) {
        case (.impulse, _):
            let owner = admit(nil)
            return (capture, owner, owner != nil)
        case (.gesture(.began), _),
            (.gesture(.changed), nil) where policy.admitsChangeWithoutBegan && direct.contains(.changed):
            let owner = admit(capture?.owner)
            return (owner.map { owner in WheelCapture(owner: owner, phase: .gesture, timestamp: timestamp) }, owner, owner != nil)
        case _ where isEarlier: return (capture, nil, false)
        case (.gesture(.changed), .gesture): return pass(to: .gesture)
        case (.gesture(.ended), .gesture): return pass(to: .handoff)
        case (.momentum(.began), .gesture) where coasts, (.momentum(.began), .handoff), (.momentum(.changed), .handoff), (.momentum(.changed), .momentum): return pass(to: .momentum)
        case (.gesture(.cancelled), .gesture), (.gesture(.cancelled), .handoff),
            (.momentum(.cancelled), .gesture) where coasts, (.momentum(.cancelled), .handoff), (.momentum(.cancelled), .momentum), (.momentum(.ended), .handoff), (.momentum(.ended), .momentum):
            return (nil, capture?.owner, false)
        default: return (capture, nil, false)
        }
    }
}
