internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelTransfer: Codable, Equatable, Sendable {
    @MemberwiseInit(.public) public struct Timing: Codable, Equatable, Sendable {
        public var gap: Duration = Duration.milliseconds(150)
        public var span: Duration = Duration.milliseconds(500)
        public var capacity = 8
        public var minimumInterval: Duration = Duration.milliseconds(1)
        public var coefficients: SIMD3<Double> = SIMD3<Double>(98_369, -955, 2) / 65_536
        public var tableOnset = 3

        public var onsetRate: Double { Duration.seconds(1) / gap }
    }

    public let timing: Timing

    public var curve: AccelerationCurve
    public let scale: AccelerationCurve.Scale
    public let linesPerUnit: Double
    public let resolution: Double
    public let reportRate: Double

    public init(
        _ curve: AccelerationCurve, resolution: Double, reportRate: Double, scale: AccelerationCurve.Scale = .init(), linesPerUnit: Double? = nil, timing: Timing = Timing()
    ) throws(PointerError) {
        try PointerError.require(timing.minimumInterval > .zero && timing.gap >= timing.minimumInterval && timing.span >= .zero && timing.capacity > 0 && timing.tableOnset > 0, .unsupportedDomain)
        try Range.finite.check(timing.coefficients.x, timing.coefficients.y, timing.coefficients.z)
        self.timing = timing
        let linesPerUnit = linesPerUnit ?? 6_554 / Double.fixedPointScale
        try Range.positive.check(resolution, reportRate, scale.pointsPerInch, scale.frameRate, linesPerUnit)
        (self.scale, self.linesPerUnit) = (scale, linesPerUnit)
        (self.curve, self.resolution, self.reportRate) = (curve, resolution, reportRate)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            fields.decode(forKey: .curve), resolution: fields.decode(forKey: .resolution), reportRate: fields.decode(forKey: .reportRate), scale: fields.decode(forKey: .scale),
            linesPerUnit: fields.decode(Double.self, forKey: .linesPerUnit), timing: fields.decode(forKey: .timing))
    }

    var inputScale: Double { reportRate / resolution }
    var rateMultiplier: Double { reportRate / scale.frameRate }
    private var unitsPerInput: Double { scale.pointsPerInch / scale.frameRate }
    private var unitsPerCount: Double { unitsPerInput.scaled(by: reportRate, dividedBy: resolution) }
    var linesPerInput: Double { unitsPerCount * linesPerUnit }

    public func reading(at rate: Double) throws(PointerError) -> (first: WheelHistory.Output, second: WheelHistory.Output, steady: WheelHistory.Output) {
        try Range.positive.check(rate)
        let first = try WheelHistory(span: timing.span, capacity: timing.capacity).receiving(1, elapsed: nil, curve: self)
        switch rate {
        case ..<timing.onsetRate: return (first.output, first.output, first.output)
        default:
            let span = first.history.span
            let gap =
                switch Int128(exactly: rate * (span / .seconds(1))) {
                case let count? where count > 0: Duration(attoseconds: (span.attoseconds - 1) / count + 1)
                default: Duration.seconds(1 / rate)
                }
            let second = try first.history.receiving(1, elapsed: gap, curve: self)
            let steady = try WheelHistory(span: timing.span, capacity: timing.capacity, steadyGap: gap).receiving(1, elapsed: gap, curve: self)
            return (first.output, second.output, steady.output)
        }
    }

    func input(milliseconds gap: Double, magnitude: Double) -> Double {
        let limit = timing.gap / .milliseconds(1)
        let interval = ((timing.minimumInterval / .milliseconds(1))...limit).clamping(rateMultiplier * min(gap, limit))
        let weights = timing.coefficients
        let weight = weights.x.addingProduct(interval, weights.y.addingProduct(interval, weights.z))
        return max(1 / Double.fixedPointScale, magnitude * (rateMultiplier * weight))
    }

    func multiplier(input: Double, magnitude: Double, entryCount: Int) -> Double {
        switch curve.source {
        case .table:
            let speed = entryCount >= timing.tableOnset ? input * Double(entryCount).squareRoot() : input
            return curve(speed * inputScale).scaled(by: unitsPerInput, dividedBy: magnitude)
        case .parametric: return curve.gain(at: input * inputScale, scale: unitsPerCount)
        }
    }
}
