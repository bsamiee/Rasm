public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public struct PixelStepAccumulator: Equatable, Sendable {
    public let stepSize: CGFloat
    public private(set) var remainder: CGFloat = 0

    public init?(stepSize: CGFloat) {
        switch stepSize {
        case 0... where stepSize > 0 && stepSize.isFinite: self.stepSize = stepSize
        default: return nil
        }
    }

    public mutating func accumulate(_ delta: CGFloat) -> Int {
        switch delta {
        case 0: return 0
        case _ where delta.isFinite:
            let carried = delta.sign == remainder.sign ? remainder : 0
            let total = carried + delta
            let steps = (total / stepSize).rounded(.towardZero)
            let bounded = Int(exactly: steps) ?? (steps < 0 ? .min : .max)
            remainder = (total.isFinite ? total : delta).truncatingRemainder(dividingBy: stepSize)
            return bounded
        default: return 0
        }
    }

    public mutating func reset() { remainder = 0 }
}
