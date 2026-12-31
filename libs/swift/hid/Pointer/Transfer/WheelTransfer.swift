internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelTransfer: Equatable, Sendable {
    static let linesPerUnit = 6_554 / Double.fixedPointScale
    static let gapLimit = Duration.milliseconds(150)

    public var curve: AccelerationCurve
    public let resolution: Double
    public let reportRate: Double

    public init(_ curve: AccelerationCurve, resolution: Double, reportRate: Double) throws(PointerError) {
        try Range.positive.check(resolution, reportRate)
        (self.curve, self.resolution, self.reportRate) = (curve, resolution, reportRate)
    }

    var rateMultiplier: Double { reportRate / PointerTransfer.normalizationRate }
    var unitsPerInput: Double { PointerTransfer.pointRate / PointerTransfer.normalizationRate }
    var linesPerInput: Double { unitsPerInput * inputScale * Self.linesPerUnit }
    var inputScale: Double { reportRate / resolution }

    public func reading(at rate: Double) throws(PointerError) -> (first: WheelHistory.Output, second: WheelHistory.Output, steady: WheelHistory.Output) {
        try Range.positive.check(rate)
        let gap = Duration.seconds(min(1, 1 / rate))
        let first = try WheelHistory().receiving(1, elapsed: nil, curve: self)
        let second = try first.history.receiving(1, elapsed: gap, curve: self)
        let steady = try WheelHistory(steadyGap: gap).receiving(1, elapsed: gap, curve: self)
        return (first.output, second.output, steady.output)
    }

    func input(milliseconds gap: Double, magnitude: Double) -> Double {
        let limit = Self.gapLimit / .milliseconds(1)
        let interval = (1...limit).clamping(rateMultiplier * min(gap, limit))
        let weight = (2 * interval * interval - 955 * interval + 98_369) / Double.fixedPointScale
        return max(PointerTransfer.minimumInput, rateMultiplier * magnitude * weight)
    }

    func multiplier(input: Double, magnitude: Double, entryCount: Int) -> Double {
        let output = { (input: Double) in curve(input * inputScale) * unitsPerInput }
        return curve.isTabulated ? output(entryCount > 2 ? input * Double(entryCount).squareRoot() : input) / magnitude : output(input) / input
    }
}
