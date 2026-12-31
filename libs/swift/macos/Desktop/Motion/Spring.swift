public import Foundation
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Spring {
    public func motionSample<Value: VectorArithmetic>(from position: Value, to target: Value, velocity initialVelocity: Value, at time: TimeInterval) -> (position: Value, velocity: Value) {
        let displacement = target - position
        let offset = value(target: displacement, initialVelocity: initialVelocity, time: time)
        let change =
            dampingRatio > 1
            ? initialVelocity + value(target: .zero - initialVelocity, initialVelocity: force(target: target, position: position, velocity: initialVelocity), time: time)
            : velocity(target: displacement, initialVelocity: initialVelocity, time: time)
        return time > 0 ? (position + offset, change) : (position, initialVelocity)
    }
}
