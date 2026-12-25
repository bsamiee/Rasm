public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct QuarticMomentum: Equatable, Hashable, Sendable {
    public struct Sample: Equatable, Sendable {
        public let offset: Double
        public let velocity: Double
        public let isFinished: Bool
    }

    public static let defaultDeceleration: Double = 1000.0
    public static let defaultMaxDuration: TimeInterval = 2.0

    public let initialVelocity: Double
    public let deceleration: Double
    public let maxDuration: TimeInterval

    public init(initialVelocity: Double, deceleration: Double = Self.defaultDeceleration, maxDuration: TimeInterval = Self.defaultMaxDuration) {
        self.initialVelocity = initialVelocity.isFinite ? initialVelocity : 0
        self.deceleration = deceleration.isFinite && deceleration > 0 ? deceleration : Self.defaultDeceleration
        self.maxDuration = maxDuration.isFinite && maxDuration > 0 ? maxDuration : Self.defaultMaxDuration
    }

    public var duration: TimeInterval { initialVelocity == 0 ? 0 : min(maxDuration, abs(initialVelocity) / deceleration) }

    public var totalOffset: Double { initialVelocity * (duration / 4) }

    public func sample(at elapsed: TimeInterval) -> Sample {
        let totalDuration = duration
        return switch elapsed {
        case ...0 where totalDuration > 0 && elapsed.isFinite: Sample(offset: 0, velocity: initialVelocity, isFinished: false)
        case 0..<totalDuration:
            {
                let progress = elapsed / totalDuration
                let remaining = 1 - progress
                let squared = remaining * remaining
                let offset = totalOffset * progress * (1 + remaining) * (1 + squared)
                return Sample(offset: offset, velocity: initialVelocity * squared * remaining, isFinished: false)
            }()
        default: Sample(offset: totalOffset, velocity: 0, isFinished: true)
        }
    }
}
