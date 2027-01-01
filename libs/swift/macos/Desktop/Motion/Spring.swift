public import Foundation
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Spring {
    public func motionSample<Value: VectorArithmetic>(from position: Value, to target: Value, velocity initialVelocity: Value, at time: TimeInterval) -> (position: Value, velocity: Value) {
        switch time {
        case .infinity: return (target, .zero)
        case _ where time > 0: break
        default: return (position, initialVelocity)
        }
        let displacement = target - position
        var offset = Value.zero
        var change = initialVelocity
        switch dampingRatio {
        case ...1: update(value: &offset, velocity: &change, target: displacement, deltaTime: time)
        case let ratio:
            let drag = damping / mass
            let frequency = drag / ratio / 2
            let acceleration = displacement.scaled(by: frequency * frequency) - initialVelocity.scaled(by: drag)
            offset = value(target: displacement, initialVelocity: initialVelocity, time: time)
            change = initialVelocity + value(target: .zero - initialVelocity, initialVelocity: acceleration, time: time)
        }
        return (offset == displacement ? target : position + offset, change)
    }
}
