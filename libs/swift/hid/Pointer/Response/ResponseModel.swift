internal import CasePathsCore
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public enum ResponseModel: Equatable, Sendable {
    public struct Reading: Equatable, Sendable {
        public let value: Double
        public private(set) var counts: Double?
        public private(set) var points: Double?
        public private(set) var secondStep: Double?
        public private(set) var skipsPixels = false
    }

    case pointer(PointerCalibration, PointerTransfer)
    case contact(PointerCalibration, WheelTransfer, ParametricCurve, pointsPerLine: Double)
    case wheel(WheelTransfer, pointsPerLine: Double, minimumLines: Double)
    case steps(ParametricCurve, reference: Double)

    // --- [READINGS]

    public func value(at speed: Double) throws(PointerError) -> Double { try reader()(speed).value }

    public func readings(at speeds: some Sequence<Double>) throws(PointerError) -> [Reading] {
        let read = try reader()
        return try speeds.map(read)
    }

    private func reader() throws(PointerError) -> (Double) throws(PointerError) -> Reading {
        switch self {
        case .pointer(let sensor, let transfer):
            return { speed throws(PointerError) in
                let result = try sensor.reading(at: speed, using: transfer)
                return Reading(
                    value: try PointerError.require(result.gain, or: .missingDensity), counts: Double(result.wholeCount), points: result.wholePoints, skipsPixels: result.skipsPixels == true)
            }
        case .contact(let sensor, let transfer, let curve, let pointsPerLine):
            let calibration = try CurveCalibration(scroll: sensor, through: transfer, pointsPerLine: pointsPerLine)
            return { speed throws(PointerError) in
                let (gain, counts) = (try calibration.value(at: speed, using: curve), speed / calibration.slow)
                return Reading(value: gain, counts: counts, points: sensor.pointsPerCount(forGain: gain).map { points in points * counts })
            }
        case .wheel(let transfer, let pointsPerLine, let minimumLines):
            func distance(_ output: WheelHistory.Output) throws(PointerError) -> Double { try output.distance(pointsPerLine: pointsPerLine, minimumLines: minimumLines).travel }
            return { rate throws(PointerError) in
                let output = try transfer.reading(at: rate)
                return Reading(value: try distance(output.steady), secondStep: transfer.curve.source.table == nil ? nil : try distance(output.second))
            }
        case .steps(let curve, let reference):
            let calibration = try CurveCalibration(thumbReference: reference)
            return { rate throws(PointerError) in Reading(value: try calibration.value(at: rate, using: curve)) }
        }
    }

    // --- [TRANSITIONS]

    public var onset: (rate: Double, value: Double)? {
        get throws(PointerError) {
            switch self {
            case .wheel(let transfer, let pointsPerLine, let minimumLines) where transfer.curve.source.table != nil:
                (transfer.timing.onsetRate, try transfer.reading(at: transfer.timing.onsetRate).first.distance(pointsPerLine: pointsPerLine, minimumLines: minimumLines).travel)
            case .pointer, .contact, .wheel, .steps: nil
            }
        }
    }

    public func breaks(through fastest: Double) throws(PointerError) -> [Double] {
        switch self {
        case .wheel(let transfer, _, _):
            let count = try transfer.reading(at: fastest).steady.entryCount
            let window: Double = Duration.seconds(1) / transfer.timing.span
            let rates = [transfer.timing.onsetRate] + (1..<max(1, count)).map { entries in Double(entries) * window }.filter { rate in rate > transfer.timing.onsetRate }
            return rates.flatMap { rate in [rate.nextDown, rate, rate.nextUp] }
        case .pointer, .contact, .steps: return []
        }
    }
}
