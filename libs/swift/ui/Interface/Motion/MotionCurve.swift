internal import CoreGraphics
public import Encoding
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct MotionCurve: Hashable, Sendable {
    public enum Shape: Hashable, Codable, Sendable {
        case linear
        case easeIn
        case easeOut
        case easeInOut
        case circularEaseIn
        case circularEaseOut
        case circularEaseInOut
        case bezier(start: CGPoint, end: CGPoint)
        case spring(bounce: Double = 0)

        public var unitCurve: UnitCurve? {
            switch self {
            case .linear: .linear
            case .easeIn: .easeIn
            case .easeOut: .easeOut
            case .easeInOut: .easeInOut
            case .circularEaseIn: .circularEaseIn
            case .circularEaseOut: .circularEaseOut
            case .circularEaseInOut: .circularEaseInOut
            case .bezier(let start, let end): .bezier(startControlPoint: UnitPoint(x: start.x, y: start.y), endControlPoint: UnitPoint(x: end.x, y: end.y))
            case .spring: nil
            }
        }

        fileprivate var bounce: Double? {
            switch self {
            case .spring(let bounce): bounce.isFinite ? min(max(-1, bounce), 1) : 0
            case .linear, .easeIn, .easeOut, .easeInOut, .circularEaseIn, .circularEaseOut, .circularEaseInOut, .bezier: nil
            }
        }
    }

    public var shape: Shape = .easeOut
    @Init @Seconds public var duration: Duration = .milliseconds(180)

    public var clamped: Self { Self(shape: shape.bounce.map { bounce in .spring(bounce: bounce) } ?? shape, duration: max(.zero, duration)) }

    private var seconds: TimeInterval { max(.zero, duration) / .seconds(1) }

    public var animation: Animation { shape.unitCurve.map { curve in .timingCurve(curve, duration: seconds) } ?? .spring(duration: seconds, bounce: shape.bounce ?? 0) }

    public func frames(every interval: Duration? = nil, epsilon: Double = 0.001) -> FrameMotion {
        shape.unitCurve.map { curve in .eased(curve, over: max(.zero, duration), every: interval) } ?? .spring(Spring(duration: seconds, bounce: shape.bounce ?? 0), epsilon: epsilon, every: interval)
    }
}
