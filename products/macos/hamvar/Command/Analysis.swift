internal import Algorithms
internal import Encoding
internal import Foundation
internal import HamvarMeasurements
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

private struct Residual {
    let compared: Int
    let error: Double
    let ratio: Double

    static let empty = Self(compared: 0, error: 0, ratio: 0)

    func including(_ error: Double, tolerance: Double) -> Self { Self(compared: compared + 1, error: max(self.error, error), ratio: max(ratio, error == 0 ? 0 : error / tolerance)) }
}

// --- [ANALYSIS] ------------------------------------------------------------------------

extension Capture {
    func verify() throws(any Error) -> Bool {
        print("run: \(id.uuidString)\tclean: \(clean)\tinput failures: \(reportFailures.count)\tunsupported: \(unsupported)\tinterruptions: \(interruptions.values.reduce(0, +))")
        let streams = self.streams
        let cursor = outputs.indices.filter { outputs[$0].stage == .hid && outputs[$0].scroll == nil }
        let travel: [Int: SIMD2<Double>] = Dictionary(uniqueKeysWithValues: cursor.adjacentPairs().map { previous, current in (current, outputs[current].location - outputs[previous].location) })
        let results: [Bool] = try devices.flatMap { device -> [Bool] in
            let recordings = streams[device.id, default: []]
            let routes = Experiment.Route.allCases.filter { route in recordings.contains { $0.contains { $0.moves(route) } } }
            return try routes.map { route in
                let pairs = matches(route, from: device.id, at: .hid)
                let count = pairs.indices.count + pairs.missing + pairs.ambiguous
                let row = "device: \(device.id.uuidString)\trelation: \(route.rawValue)\tpaired: \(pairs.indices.count)/\(count)\tmissing: \(pairs.missing)\tambiguous: \(pairs.ambiguous)"
                do {
                    let sources = recordings.lazy.map { $0.filter { $0.moves(route) } }.filter { !$0.isEmpty }
                    let residual = try sources.reduce(Residual.empty) { prior, source in
                        try Task.checkCancellation()
                        return try device.comparing(route, samples: source, starting: prior, index: pairs.indices, events: outputs, travel: travel)
                    }
                    let comparable = residual.compared > 0 && pairs.missing == 0 && pairs.ambiguous == 0
                    let within = comparable && residual.ratio <= 1
                    print("\(row)\tcompared: \(residual.compared)\tworst error: \(residual.compared == 0 ? "unavailable" : String(residual.error))\twithin bound: \(within)")
                    return within
                } catch is CancellationError { throw CancellationError() } catch {
                    print("\(row)\tunavailable: \(error.localizedDescription)")
                    return false
                }
            }
        }
        try Archive.MeasurementError.require(!results.isEmpty, .missing("paired events in \(id.uuidString)"))
        return complete && results.allSatisfy(\.self)
    }

    func fit(_ route: Experiment.Route, device id: UUID?) throws(any Error) {
        let streams = self.streams
        let matching = devices.filter { device in
            (id == nil || id == device.id) && device.relations.contains(route) && (route == .scrolling || device.sensor != nil)
                && streams[device.id]?.contains { $0.contains { $0.moves(route) } } == true
        }
        let instrument = try Archive.MeasurementError.require(matching.count == 1 ? matching.first : nil, or: .unmatched(route.rawValue))
        let activity = try instrument.activity(streams[instrument.id, default: []])
        func fit(_ calibration: CurveCalibration, to speeds: [Double], value: (Double) throws(PointerError) -> Double) throws(any Error) {
            let distribution = SpeedDistribution(speeds)
            let bins = try distribution.bins(countSpeed: calibration.slow)
            let offsets = bins.map(\.count).reductions(0, +)
            let samples: [(speed: Double, value: Double, weight: Double)] = try zip(bins, offsets).map { bin, start in
                let midpoint = (Double(start) + Double(bin.count) / 2) / Double(speeds.count)
                let speed = try Archive.MeasurementError.require(distribution.quantile(midpoint), or: .unavailable)
                return (speed: speed, value: try value(speed), weight: Double(bin.count))
            }
            try Archive.MeasurementError.require(samples.count > 1, .missing("multiple speeds in \(self.id.uuidString)"))
            try Task.checkCancellation()
            let fit = try calibration.fitting(low: value(calibration.slow), samples: samples, knees: samples.map(\.speed))
            let parameters = try fit.projection.encoded()
            try Task.checkCancellation()
            print("run: \(self.id.uuidString)\tdevice: \(instrument.id.uuidString)\trelation: \(route.rawValue)\tsamples: \(speeds.count)\tbins: \(samples.count)\tcomplete: \(complete)")
            print("maximum error: \(fit.maximumError)\tsquared error: \(fit.squaredError)")
            print(String(decoding: try JSONEncoder().encode(parameters), as: UTF8.self))
        }
        switch route {
        case .tracking:
            let sensor = try Archive.MeasurementError.require(activity.sensor, or: .missing("sensor calibration"))
            let transfer = try Archive.MeasurementError.require(instrument.tracking, or: .missing("pointer transfer"))
            try fit(CurveCalibration(tracking: sensor, through: transfer), to: activity.tracking) { speed throws(PointerError) in
                try PointerError.require(sensor.reading(at: speed, using: transfer).gain, or: .missingDensity)
            }
        case .scrolling:
            let vertical = instrument.scrolling != nil && !activity.scrolling.isEmpty
            let transfer = try Archive.MeasurementError.require(vertical ? instrument.scrolling : instrument.horizontal, or: .missing("wheel transfer"))
            try fit(CurveCalibration(wheel: transfer, pointsPerLine: instrument.pointsPerLine), to: vertical ? activity.scrolling : activity.pan) { speed throws(PointerError) in
                try transfer.reading(at: speed).steady.lines * instrument.pointsPerLine
            }
        }
    }
}

extension Instrument {
    fileprivate func comparing(
        _ route: Experiment.Route, samples: [Capture.Input], starting total: Residual, index: [Duration: Int], events: [Capture.Output], travel: [Int: SIMD2<Double>]
    ) throws(any Error) -> Residual {
        switch route {
        case .tracking:
            let transfer = try Archive.MeasurementError.require(tracking, or: .missing("pointer transfer for \(name)"))
            return try samples.indices.reduce(total) { prior, position in
                let report = samples[position]
                let elapsed = position > 0 ? report.time - samples[position - 1].time : nil
                switch index[report.time].flatMap({ travel[$0] }) {
                case let actual? where elapsed != nil || transfer.reportRate == nil || transfer.fixedMultiplier != 1:
                    let counts = SIMD2<Double>(report.counts)
                    let expected = try transfer.displacement(for: counts, elapsed: elapsed)
                    let difference = actual - expected
                    let tolerance = hypot(counts.x, counts.y) < 4 ? 2.0.squareRoot() / 256 : hypot(expected.x, expected.y) * 0.006
                    return prior.including(hypot(difference.x, difference.y), tolerance: tolerance)
                default: return prior
                }
            }
        case .scrolling:
            let axes: [(transfer: WheelTransfer?, direction: Double)] = [(horizontal, -1), (scrolling, 1)]
            return try axes.indices.reduce(total) { prior, axis in
                let active = samples.filter { $0.wheel[axis] != 0 }
                let measured: (WheelHistory, Residual) = try active.indices.reduce((WheelHistory(), prior)) { previous, position in
                    let report = active[position]
                    let elapsed = position > 0 ? report.time - active[position - 1].time : nil
                    let curve = try Archive.MeasurementError.require(axes[axis].transfer, or: .missing("wheel transfer for \(name)"))
                    let next = try previous.0.receiving(axes[axis].direction * Double(report.wheel[axis]), elapsed: elapsed, curve: curve)
                    let event = index[report.time].flatMap { events[$0].scroll }
                    let compared: Residual? = try event.map { actual in
                        try Archive.MeasurementError.require(!actual.isContinuous, .missing("discrete wheel deltas for \(name)"))
                        let expected = try next.output.fields(pointsPerLine: pointsPerLine, minimumLines: minimumLines)
                        let sign = actual.isDirectionInvertedFromDevice ? -1.0 : 1.0
                        let whole = abs(Double(actual.lineDelta[axis]) - sign * Double(expected.whole))
                        let points = abs(Double(actual.pointDelta[axis]) - sign * Double(expected.points))
                        let fractional = abs(actual.fractionalDelta[axis] - sign * expected.fractional)
                        return previous.1.including(max(whole, points, fractional), tolerance: 1 / (Double(UInt16.max) + 1))
                    }
                    return (next.history, compared ?? previous.1)
                }
                return measured.1
            }
        }
    }
}
