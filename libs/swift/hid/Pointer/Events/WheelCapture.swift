private import AppKit
public import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WheelCapture<Owner> {
    public let owner: Owner
    public let phase: WheelEvent.CapturePhase
    public let timestamp: Duration

    public func map<Other>(_ transform: (Owner) -> Other) -> WheelCapture<Other> { WheelCapture<Other>(owner: transform(owner), phase: phase, timestamp: timestamp) }

    package func handoffDeadline(policy: WheelRoutingPolicy = WheelRoutingPolicy()) -> Duration {
        let (deadline, overflow) = timestamp.attoseconds.addingReportingOverflow(policy.momentumHandoff.attoseconds)
        return Duration(attoseconds: overflow ? .max : deadline)
    }
    package func isExpired(at time: Duration, policy: WheelRoutingPolicy = WheelRoutingPolicy()) -> Bool { phase == .handoff && time > handoffDeadline(policy: policy) }
}

extension WheelCapture: Equatable where Owner: Equatable {}
extension WheelCapture: Sendable where Owner: Sendable {}

public struct WheelRoutingPolicy: Codable, Equatable, Sendable {
    @Seconds public var momentumHandoff: Duration { didSet { momentumHandoff = max(.zero, momentumHandoff) } }
    public var admitsOrphanChange: Bool

    public init(momentumHandoff: Duration = .milliseconds(100), admitsOrphanChange: Bool = true) {
        self.momentumHandoff = max(.zero, momentumHandoff)
        self.admitsOrphanChange = admitsOrphanChange
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(momentumHandoff: try fields.decode(Seconds<Duration>.self, forKey: .momentumHandoff).wrappedValue, admitsOrphanChange: try fields.decode(Bool.self, forKey: .admitsOrphanChange))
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
            (.gesture(.changed), nil) where policy.admitsOrphanChange && direct.contains(.changed):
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
