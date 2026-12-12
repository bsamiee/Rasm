internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct DecelerationCurve: Equatable, Sendable {
    package static let defaultRate = 0.998

    package let decayConstant: Double

    package init(rate: Double = Self.defaultRate) {
        let accepted = rate.isFinite && (0..<1).contains(rate) && rate != 0 ? rate : Self.defaultRate
        decayConstant = -1000 * log(accepted)
    }

    package func velocity(_ initial: Double, at elapsed: Double) -> Double { initial * exp(-decayConstant * max(0, elapsed)) }

    package func displacement(_ initial: Double, at elapsed: Double) -> Double { totalDisplacement(initial) * -expm1(-decayConstant * max(0, elapsed)) }

    package func totalDisplacement(_ initial: Double) -> Double { initial / decayConstant }

    package func duration(initialVelocity: Double, stopThreshold: Double) -> Double {
        let speed = abs(initialVelocity)
        return speed.isFinite && stopThreshold.isFinite && stopThreshold > 0 && speed > stopThreshold ? (log(speed) - log(stopThreshold)) / decayConstant : 0
    }
}
