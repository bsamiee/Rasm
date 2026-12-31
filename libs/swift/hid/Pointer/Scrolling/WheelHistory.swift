internal import Algorithms
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) public struct WheelHistory: Equatable, Sendable {
    public struct Output: Equatable, Sendable {
        public let lines: Double
        public let input: Double?
        public let entryCount: Int
        public let isAccelerated: Bool

        public func fields(pointsPerLine: Double, minimumLines: Double) throws(PointerError) -> (fractional: Double, whole: Int, points: Int, travel: Double) {
            try Range.positive.check(pointsPerLine)
            try Range.nonnegative.check(minimumLines)
            let magnitude = (abs(lines) * Double.fixedPointScale).rounded(.down) / Double.fixedPointScale
            let least: (lines: Double, units: Double) = input == nil ? (0, 0) : (minimumLines, 1)
            let fractional = Double(signOf: lines, magnitudeOf: max(least.lines, magnitude))
            let units = try [magnitude.rounded(.down), (pointsPerLine * magnitude).rounded(.up)].map { value throws(PointerError) in
                try PointerError.require(Int(exactly: Double(signOf: lines, magnitudeOf: max(least.units, value))), or: .unrepresentable(value))
            }
            return (fractional, units[0], units[1], try (pointsPerLine * fractional).finite)
        }
    }

    private struct Entry: Equatable, Sendable {
        let gap: Duration
        let magnitude: Double
    }

    private static let capacity = 8
    private static let rest = Duration.seconds(1)
    private static let span = Duration.milliseconds(500)

    private let entries: [Entry]
    private let sign: FloatingPointSign

    public init() { self.init(entries: [], sign: .plus) }

    init(steadyGap gap: Duration) { self.init(entries: Array(repeating: Entry(gap: gap, magnitude: 1), count: Self.capacity), sign: .plus) }

    public func receiving(
        _ count: Double, elapsed: Duration?, curve: WheelTransfer, momentumRates: (dispatch: Double, systemDefault: Double)? = nil
    ) throws(PointerError) -> (history: Self, output: Output) {
        try Range.positive.check(momentumRates?.dispatch, momentumRates?.systemDefault)
        let adjustment = momentumRates.map { rates in rates.dispatch / rates.systemDefault } ?? 1
        let value = try (count * adjustment).finite
        switch (value, try elapsed?.forward) {
        case (0, _): return (self, Output(lines: 0, input: nil, entryCount: 0, isAccelerated: false))
        case (_, nil) where !entries.isEmpty: throw .missingInterval
        case (_, let elapsed):
            let entry = Entry(gap: elapsed ?? Self.rest, magnitude: abs(value))
            let kept = value.sign == sign && entry.gap <= Self.span ? entries.prefix(Self.capacity - 1) : []
            let history = Self(entries: [entry] + kept, sign: value.sign)
            return (history, try history.output(of: value, adjustment: adjustment, curve: curve))
        }
    }

    private func output(of value: Double, adjustment: Double, curve: WheelTransfer) throws(PointerError) -> Output {
        let spans = entries.reductions(Duration.zero) { span, entry in span + min(entry.gap, WheelTransfer.gapLimit) }
        let continuing = zip(entries, spans.dropFirst()).prefix { entry, span in entry.gap <= WheelTransfer.gapLimit && span < Self.span }.count
        let visited = min(continuing + 1, entries.count)
        let magnitude = entries.prefix(visited).reduce(0) { sum, entry in sum + entry.magnitude } / Double(visited)
        let input = curve.input(milliseconds: spans[visited] / .milliseconds(1) / Double(visited), magnitude: magnitude)
        let multiplier = curve.multiplier(input: input, magnitude: abs(value), entryCount: visited)
        let lines = try (value * multiplier * WheelTransfer.linesPerUnit / adjustment).finite
        return Output(lines: lines, input: input, entryCount: visited, isAccelerated: multiplier != 1)
    }
}
