internal import DequeModule
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelHistory: Equatable, Sendable {
    public struct Output: Equatable, Sendable {
        public let lines: Double
        public let input: Double?
        public let entryCount: Int
        public let isAccelerated: Bool

        func distance(pointsPerLine: Double, minimumLines: Double) throws(PointerError) -> (magnitude: Double, fractional: Double, travel: Double) {
            let magnitude = abs(lines).fixedPoint(.down)
            let fractional = Double(signOf: lines, magnitudeOf: input == nil ? magnitude : max(minimumLines, magnitude))
            return try (magnitude, fractional, (pointsPerLine * fractional).finite)
        }

        public func fields(pointsPerLine: Double, minimumLines: Double) throws(PointerError) -> (fractional: Double, whole: Int, points: Int, travel: Double) {
            try Range.positive.check(pointsPerLine)
            try Range.nonnegative.check(minimumLines)
            let (magnitude, fractional, travel) = try distance(pointsPerLine: pointsPerLine, minimumLines: minimumLines)
            func units(_ value: Double) throws(PointerError) -> Int {
                let signed = Double(signOf: lines, magnitudeOf: input == nil ? value : max(1, value))
                return try PointerError.require(Int(exactly: signed), or: .unrepresentable(signed))
            }
            return try (fractional, units(magnitude.rounded(.down)), units((pointsPerLine * magnitude).rounded(.up)), travel)
        }
    }

    private struct Entry: Equatable, Sendable {
        let gap: Duration
        let magnitude: Double
    }

    public let span: Duration
    public let capacity: Int
    private var entries: Deque<Entry>
    private var sign = FloatingPointSign.plus

    public init(span: Duration = WheelTransfer.Timing().span, capacity: Int = WheelTransfer.Timing().capacity, steadyGap gap: Duration? = nil) {
        self.span = max(.zero, span)
        self.capacity = max(1, capacity)
        entries = gap.map { gap in Deque(repeating: Entry(gap: max(.zero, gap), magnitude: 1), count: max(1, capacity)) } ?? []
    }

    public func receiving(
        _ count: Double, elapsed: Duration?, curve: WheelTransfer, momentumRates: (dispatch: Double, systemDefault: Double)? = nil
    ) throws(PointerError) -> (history: Self, output: Output) {
        let value =
            try momentumRates.map { rates throws(PointerError) in
                try Range.positive.check(rates.dispatch, rates.systemDefault)
                return count.scaled(by: rates.dispatch, dividedBy: rates.systemDefault)
            } ?? count
        try PointerError.require(value.isFinite && (value != 0 || count == 0), .unsupportedDomain)
        switch (value, try elapsed?.forward) {
        case (0, _): return (self, Output(lines: 0, input: nil, entryCount: 0, isAccelerated: false))
        case (_, nil) where !entries.isEmpty: throw .missingInterval
        case (_, let elapsed):
            let entry = Entry(gap: elapsed ?? max(span, curve.timing.gap), magnitude: abs(value))
            let continues = value.sign == sign && entry.gap <= span
            var history = self
            history.sign = value.sign
            history.entries = continues ? entries : []
            history.entries.prepend(entry)
            history.entries.removeLast(max(0, history.entries.count - capacity))
            return (history, try history.output(of: count, magnitude: entry.magnitude, curve: curve))
        }
    }

    private func output(of count: Double, magnitude: Double, curve: WheelTransfer) throws(PointerError) -> Output {
        let sample = entries.reduce((count: 0, span: Duration.zero, total: 0.0, ended: false)) { prior, entry in
            let span = prior.span + min(entry.gap, curve.timing.gap)
            return prior.ended ? prior : (prior.count + 1, span, prior.total + entry.magnitude, span >= self.span || entry.gap > curve.timing.gap)
        }
        let (visited, span, total) = (sample.count, sample.span, sample.total)
        let input = try curve.input(milliseconds: span / .milliseconds(1) / Double(visited), magnitude: total / Double(visited)).finite
        let multiplier = curve.multiplier(input: input, magnitude: magnitude, entryCount: visited)
        let lines = try (count * multiplier * curve.linesPerUnit).finite
        return Output(lines: lines, input: input, entryCount: visited, isAccelerated: multiplier != 1)
    }
}
