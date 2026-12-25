public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ResidualScrollCurve: Hashable, Sendable {
    public let restDuration: TimeInterval

    private let delta: Double
    private let initialVelocity: Double
    private let spring: Spring

    public init(delta: Double, spring: Spring = .snappy, restEpsilon: Double = 0.1, initialVelocity: Double = 0) {
        self.delta = delta
        self.initialVelocity = initialVelocity
        self.spring = spring
        restDuration = spring.settlingDuration(target: -delta, initialVelocity: initialVelocity, epsilon: restEpsilon)
    }

    public func residual(at elapsed: TimeInterval) -> Double {
        switch elapsed {
        case ...0: delta
        case ..<restDuration: delta + spring.value(target: -delta, initialVelocity: initialVelocity, time: elapsed)
        default: 0
        }
    }
}
