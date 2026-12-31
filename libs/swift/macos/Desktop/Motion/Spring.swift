public import Foundation
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Spring {
    public func motionSample<Value: VectorArithmetic>(from position: Value, to target: Value, velocity initialVelocity: Value, at time: TimeInterval) -> (position: Value, velocity: Value) {
        let displacement = target - position
        let offset = value(target: displacement, initialVelocity: initialVelocity, time: time)
        let change: Value
        switch dampingRatio {
        case ...1: change = velocity(target: displacement, initialVelocity: initialVelocity, time: time)
        default:
            let drag = damping / mass
            let frequency = drag / (2 * dampingRatio)
            let acceleration = displacement.scaled(by: frequency * frequency) - initialVelocity.scaled(by: drag)
            change = initialVelocity + value(target: .zero - initialVelocity, initialVelocity: acceleration, time: time)
        }
        return time > 0 ? (position + offset, change) : (position, initialVelocity)
    }
}
