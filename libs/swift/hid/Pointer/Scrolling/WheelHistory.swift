internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelHistory: Equatable, Sendable {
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
            func units(_ value: Double) throws(PointerError) -> Int {
                try PointerError.require(Int(exactly: Double(signOf: lines, magnitudeOf: max(least.units, value))), or: .unrepresentable(value))
            }
            return try (fractional, units(magnitude.rounded(.down)), units((pointsPerLine * magnitude).rounded(.up)), (pointsPerLine * fractional).finite)
        }
    }

    private struct Entry: Equatable, Sendable {
        let gap: Duration
        let magnitude: Double
    }

    private static let span = Duration.milliseconds(500)

    private var entries = InlineArray<8, Entry?>(repeating: nil)
    private var sign = FloatingPointSign.plus

    public init() {}
    init(steadyGap gap: Duration) { entries = .init(repeating: Entry(gap: gap, magnitude: 1)) }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.sign == rhs.sign && lhs.entries.indices.allSatisfy { lhs.entries[$0] == rhs.entries[$0] } }

    public func receiving(
        _ count: Double, elapsed: Duration?, curve: WheelTransfer, momentumRates: (dispatch: Double, systemDefault: Double)? = nil
    ) throws(PointerError) -> (history: Self, output: Output) {
        try Range.positive.check(momentumRates?.dispatch, momentumRates?.systemDefault)
        let adjustment = momentumRates.map { rates in rates.dispatch / rates.systemDefault } ?? 1
        let value = try (count * adjustment).finite
        switch (value, try elapsed?.forward) {
        case (0, _): return (self, Output(lines: 0, input: nil, entryCount: 0, isAccelerated: false))
        case (_, nil) where entries[0] != nil: throw .missingInterval
        case (_, let elapsed):
            let entry = Entry(gap: elapsed ?? Self.span, magnitude: abs(value))
            let continues = value.sign == sign && entry.gap <= Self.span
            var history = Self()
            history.sign = value.sign
            history.entries = .init { index in index == 0 ? entry : continues ? entries[index - 1] : nil }
            return (history, try history.output(of: value, adjustment: adjustment, curve: curve))
        }
    }

    private func output(of value: Double, adjustment: Double, curve: WheelTransfer) throws(PointerError) -> Output {
        func window(_ index: Int, _ span: Duration, _ total: Double) -> (Int, Duration, Double) {
            let next = index < entries.count && span < Self.span ? entries[index] : nil
            return next.map { entry in
                let elapsed = span + min(entry.gap, WheelTransfer.gapLimit)
                let amount = total + entry.magnitude
                return entry.gap > WheelTransfer.gapLimit ? (index + 1, elapsed, amount) : window(index + 1, elapsed, amount)
            } ?? (index, span, total)
        }
        let (visited, span, total) = window(0, .zero, 0)
        let input = curve.input(milliseconds: span / .milliseconds(1) / Double(visited), magnitude: total / Double(visited))
        let multiplier = curve.multiplier(input: input, magnitude: abs(value), entryCount: visited)
        let lines = try (value * multiplier * WheelTransfer.linesPerUnit / adjustment).finite
        return Output(lines: lines, input: input, entryCount: visited, isAccelerated: multiplier != 1)
    }
}
