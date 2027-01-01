// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelTransfer: Equatable, Sendable {
    static let gapLimit = Duration.milliseconds(150)

    public var curve: AccelerationCurve
    public let scale: AccelerationCurve.Scale
    public let linesPerUnit: Double
    public let resolution: Double
    public let reportRate: Double

    public init(_ curve: AccelerationCurve, resolution: Double, reportRate: Double, scale: AccelerationCurve.Scale = .init(), linesPerUnit: Double? = nil) throws(PointerError) {
        let linesPerUnit = linesPerUnit ?? 6_554 / Double.fixedPointScale
        try Range.positive.check(resolution, reportRate, scale.pointsPerInch, scale.frameRate, linesPerUnit)
        (self.scale, self.linesPerUnit) = (scale, linesPerUnit)
        (self.curve, self.resolution, self.reportRate) = (curve, resolution, reportRate)
    }

    var inputScale: Double { reportRate / resolution }
    var rateMultiplier: Double { reportRate / scale.frameRate }
    var unitsPerInput: Double { scale.pointsPerInch / scale.frameRate }
    var linesPerInput: Double { unitsPerInput * inputScale * linesPerUnit }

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
        return max(1 / Double.fixedPointScale, rateMultiplier * magnitude * weight)
    }

    func multiplier(input: Double, magnitude: Double, entryCount: Int) -> Double {
        let speed = curve.isTabulated && entryCount > 2 ? input * Double(entryCount).squareRoot() : input
        return curve(speed * inputScale) * unitsPerInput / (curve.isTabulated ? magnitude : input)
    }
}
