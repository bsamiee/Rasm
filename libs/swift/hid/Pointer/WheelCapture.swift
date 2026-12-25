internal import AppKit
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WheelCapture<Owner> {
    public let owner: Owner
    public let phase: WheelEvent.CapturePhase
    public let timestamp: TimeInterval

    public func map<Other>(_ transform: (Owner) -> Other) -> WheelCapture<Other> { WheelCapture<Other>(owner: transform(owner), phase: phase, timestamp: timestamp) }
}

extension WheelCapture: Equatable where Owner: Equatable {}
extension WheelCapture: Sendable where Owner: Sendable {}

@MemberwiseInit(.public) public struct WheelRoutingPolicy: Equatable, Sendable {
    public var momentumHandoff: Duration = .milliseconds(100)
    public var admitsOrphanChange: Bool = true
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WheelEvent.Timing {
    public func route<Owner>(
        _ held: WheelCapture<Owner>?, policy: WheelRoutingPolicy = WheelRoutingPolicy(), admit: (_ replaced: Owner?) -> Owner?
    ) -> (capture: WheelCapture<Owner>?, owner: Owner?, startsSequence: Bool) {
        let elapsed = held.map { capture in timestamp - capture.timestamp } ?? 0
        let coasts = elapsed <= policy.momentumHandoff / .seconds(1)
        let capture = held.flatMap { capture in capture.phase == .handoff && elapsed >= 0 && !coasts ? nil : capture }
        func pass(to phase: WheelEvent.CapturePhase) -> (WheelCapture<Owner>?, Owner?, Bool) {
            (capture.map { capture in WheelCapture(owner: capture.owner, phase: phase, timestamp: timestamp) }, capture?.owner, false)
        }
        switch (stage, capture?.phase) {
        case _ where !timestamp.isFinite: return (held, nil, false)
        case (.impulse, _):
            let owner = admit(nil)
            return (capture, owner, owner != nil)
        case _ where elapsed < 0: return (capture, nil, false)
        case (.gesture(.began), _),
            (.gesture(.changed), nil) where policy.admitsOrphanChange && phase.contains(.changed):
            let owner = admit(capture?.owner)
            return (owner.map { owner in WheelCapture(owner: owner, phase: .gesture, timestamp: timestamp) }, owner, owner != nil)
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
