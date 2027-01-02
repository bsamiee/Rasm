private import Algorithms
private import Concurrency
private import Encoding
public import Foundation
private import HIDDevices
public import Host
internal import MemberwiseInit
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

extension InputCapture {
    @MemberwiseInit(.public) public struct Device: Codable, Identifiable, Sendable {
        public struct Filter: Codable, Sendable {
            public let serviceID: UInt64
            public let subject: PointerFilter.Subject
            public let index: Double?
            public let algorithms: [WheelEvent.Axis: PointerFilter.Snapshot.Algorithm]

            init(_ snapshot: PointerFilter.Snapshot) {
                serviceID = snapshot.serviceID
                subject = snapshot.subject
                index = snapshot.index
                algorithms = Dictionary(uniqueKeysWithValues: WheelEvent.Axis.allCases.compactMap { axis in snapshot.diagnostic(along: axis)?.algorithm.map { (axis, $0) } })
            }
        }

        public let id: UUID
        public let name: String
        public let model: DeviceModel.Identifier?
        public let isConnected: Bool
        public let batteries: [Battery]
        public let sensor: PointerCalibration?
        public let fineStepsPerNotch: Double?
        public let defaultDPI: Int?
        public let pointsPerLine: Double
        public let minimumLines: Double
        public let filters: [Filter]
        public let tracking: PointerTransfer?
        public let scrolling: [WheelEvent.Axis: WheelTransfer]
        public let failures: [Issue]

        public init(id: UUID, name: String, model: DeviceModel.Identifier?, isConnected: Bool, batteries: [Battery], response: PointerResponse?, pointsPerLine: Double) {
            (self.id, self.name, self.model, self.isConnected, self.batteries) = (id, name, model, isConnected, batteries)
            let calibration = Result { () throws(PointerError) in try response?.calibration }
            let subdivision = Result { () throws(PointerError) in try response?.subdivision(along: .vertical, usesFineSteps: true) }
            sensor = calibration.success.flatMap(\.self)
            fineStepsPerNotch = subdivision.success.flatMap(\.self).map { wheel in 1 / wheel.stepsPerIncrement }
            defaultDPI = response?.hardware.sensors.first?.defaultDPI.map(Int.init)
            self.pointsPerLine = response?.pointsPerLine ?? pointsPerLine
            minimumLines = response?.minimumLines ?? 1 / pointsPerLine
            let filters = PointerFilter.Subject.allCases.compactMap { response?.live($0) }
            self.filters = filters.map(Filter.init)
            let (tracker, wheel) = (filters.first { $0.subject == .tracking }, filters.first { $0.subject == .scrolling })
            let pointer = Result { () throws(PointerError) in try tracker?.pointerTransfer() }
            let axes = WheelEvent.Axis.allCases.map { axis in (axis, Result { () throws(PointerError) in try wheel?.wheelTransfer(along: axis) }) }
            tracking = pointer.success.flatMap(\.self)
            scrolling = Dictionary(uniqueKeysWithValues: axes.compactMap { axis, transfer in transfer.success.flatMap(\.self).map { transfer in (axis, transfer) } })
            let refused: [PointerError?] = [calibration.failure, subdivision.failure, pointer.failure] + axes.map { _, transfer in transfer.failure }
            failures = refused.compactMap(\.self).map(Issue.init)
        }

        fileprivate func activity(_ streams: [[Input]]) throws(PointerError) -> Activity {
            let intervals = streams.flatMap { stream in
                stream.filter { $0.moves(.tracking) }.adjacentPairs().compactMap { start, next in next.time > start.time ? (counts: next.counts, gap: next.time - start.time) : nil }
            }
            let calibration = try sensor.map { sensor throws(PointerError) in
                try PointerCalibration(
                    dpi: sensor.dpi, reportRate: sensor.reportRate ?? PointerCalibration.reportRate(from: intervals.lazy.map(\.gap)), pointsPerMillimeter: sensor.pointsPerMillimeter,
                    backingScale: sensor.backingScale)
            }
            let speeds =
                try calibration.map { sensor throws(PointerError) in
                    try intervals.map { counts, gap throws(PointerError) in try PointerCalibration.measure(counts, horizontal: sensor, vertical: sensor, elapsed: gap).centimetersPerSecond }
                        .compactMap(\.self)
                } ?? []
            let rates = Dictionary(
                uniqueKeysWithValues: WheelEvent.Axis.allCases.map { axis in
                    (axis, streams.flatMap { stream in SpeedDistribution.stepRates(of: stream.lazy.map { (Double($0.wheel[axis.index]), $0.time) }) })
                })
            return Activity(sensor: calibration, tracking: speeds, scrolling: rates)
        }
    }

    fileprivate struct Activity {
        let sensor: PointerCalibration?
        let tracking: [Double]
        let scrolling: [WheelEvent.Axis: [Double]]
    }

    public struct Characteristics: Codable, Sendable {
        public let device: Device
        public let calibration: PointerCalibration?
        public let tracking: SpeedDistribution.Summary?
        public let scrolling: [WheelEvent.Axis: SpeedDistribution.Summary]

        public var isReportRateInferred: Bool { device.sensor?.reportRate == nil && calibration?.reportRate != nil }

        fileprivate init(_ device: Device, activity: Activity, quantiles: [Double]) throws(PointerError) {
            self.device = device
            calibration = activity.sensor
            tracking =
                try activity.tracking.isEmpty
                ? nil : activity.sensor.map { sensor throws(PointerError) in try SpeedDistribution(activity.tracking).summary(countSpeed: sensor.countSpeed, quantiles: quantiles) }
            scrolling = try activity.scrolling.mapValues { rates throws(PointerError) in
                try rates.min().map { step throws(PointerError) in try SpeedDistribution(rates).summary(countSpeed: step, quantiles: quantiles) }
            }.compactMapValues(\.self)
        }
    }

    public struct Summary: Codable, Sendable {
        public struct StageCount: Codable, Sendable {
            public let events: Int
            public let unknownSenders: Int
            public let interruptions: Int
        }

        public let id: UUID
        public let date: Date
        public let reports: Int
        public let rawPackets: Int
        public let unsupported: Int
        public let failures: [UUID: [Issue]]
        public let stages: [Stage: StageCount]
        public let comparisons: [Comparison]
        public let isClean: Bool
        public let isComplete: Bool

        public var isVerified: Bool { isComplete && !comparisons.isEmpty && comparisons.allSatisfy(\.isWithinBound) }
    }

    public struct Comparison: Codable, Sendable {
        public let device: UUID
        public let subject: PointerFilter.Subject
        public let stage: Stage
        public let paired: Int
        public let missing: Int
        public let ambiguous: Int
        public let residual: Residual?
        public let failure: Failure?
        public let issue: Issue?
        public var total: Int { paired + missing + ambiguous }
        public var isWithinBound: Bool { missing == 0 && ambiguous == 0 && residual.map { $0.compared > 0 && $0.maximumRatio <= 1 } == true }
    }

    public struct Residual: Codable, Sendable {
        public let compared: Int
        public let maximumError: Double
        public let maximumRatio: Double

        fileprivate static let empty = Self(compared: 0, maximumError: 0, maximumRatio: 0)

        fileprivate func including(_ error: Double, tolerance: Double) -> Self {
            let ratio = error == 0 ? 0 : error / tolerance
            return Self(compared: compared + 1, maximumError: max(maximumError, error), maximumRatio: max(maximumRatio, ratio.isFinite ? ratio : .greatestFiniteMagnitude))
        }
    }

    @MemberwiseInit(.public) public struct Tolerance: Sendable {
        public let minimumCounts: Double
        public let pointResolution: Double
        public let relativeError: Double
        public let wheelResolution: Double
        public let reversedAxes: WheelEvent.Axes
        public let history: WheelHistory
    }

    public struct Fit: Codable, Sendable {
        public let run: UUID
        public let device: UUID
        public let subject: PointerFilter.Subject
        public let axis: WheelEvent.Axis?
        public let isComplete: Bool
        public let curve: SpeedDistribution.Fit
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputCapture {
    public func characteristics(quantiles: [Double]) throws(PointerError) -> [Characteristics] {
        let streams = self.streams
        return try devices.map { device throws(PointerError) in
            try PointerError.checkCancellation()
            return try Characteristics(device, activity: device.activity(streams[device.id, default: []]), quantiles: quantiles)
        }
    }

    public func summarize(stages: [Stage] = Stage.allCases, matching tolerance: Duration, verifying bounds: Tolerance? = nil) throws(MeasurementError) -> Summary {
        try MeasurementError.catching {
            let quantities = bounds.map { [$0.minimumCounts, $0.pointResolution, $0.relativeError, $0.wheelResolution] } ?? []
            try Failure.require(tolerance >= .zero && quantities.allSatisfy { $0.isFinite && $0 >= 0 }, .invalidTolerance)
            let sources = streams
            let grouped = Dictionary(grouping: outputs.indices, by: { outputs[$0].stage })
            let totals = Dictionary(
                uniqueKeysWithValues: stages.uniqued().map { stage in
                    let events = grouped[stage, default: []]
                    return (stage, Summary.StageCount(events: events.count, unknownSenders: events.count { outputs[$0].device == nil }, interruptions: interruptions[stage, default: 0]))
                })
            let comparisons = try stages.uniqued().flatMap { stage -> [Comparison] in
                let events = grouped[stage, default: []]
                let pointer = events.filter { outputs[$0].measures(.tracking) }
                let travel = Dictionary(uniqueKeysWithValues: pointer.adjacentPairs().map { before, after in (after, outputs[after].location - outputs[before].location) })
                return try devices.flatMap { device in
                    try PointerFilter.Subject.allCases.compactMap { subject -> Comparison? in
                        try Task.checkCancellation()
                        let streams = sources[device.id, default: []].map { stream in stream.filter { $0.moves(subject) } }.filter { !$0.isEmpty }
                        let reports = streams.flatMap { $0.map(\.time) }
                        let arrivals = events.filter { outputs[$0].device == device.id && outputs[$0].measures(subject) }
                        let pairs = try Pairing(reports: reports, arrivals: arrivals.map { ($0, outputs[$0].time) }, tolerance: tolerance)
                        func comparison(_ residual: Residual? = nil, failure: Failure? = nil, issue: Issue? = nil) -> Comparison {
                            Comparison(
                                device: device.id, subject: subject, stage: stage, paired: pairs.indices.count, missing: pairs.missing, ambiguous: pairs.ambiguous, residual: residual,
                                failure: failure, issue: issue)
                        }
                        switch (reports.isEmpty, bounds) {
                        case (true, _): return nil
                        case (_, nil): return comparison()
                        case (false, let bounds?):
                            do {
                                return try comparison(
                                    streams.reduce(Residual.empty) { total, stream in
                                        try device.compare(subject, stream: stream, from: total, bounds: bounds) { time in pairs.indices[time].map { index in (travel[index], outputs[index].scroll) } }
                                    })
                            } catch let failure as Failure { return comparison(failure: failure) } catch PointerError.cancelled { throw CancellationError() } catch let error as PointerError {
                                return comparison(issue: Issue(error))
                            }
                        }
                    }
                }
            }
            return Summary(
                id: id, date: date, reports: reports.samples.count, rawPackets: reports.samples.count { $0.report != nil }, unsupported: reports.unsupported, failures: reports.failures,
                stages: totals, comparisons: comparisons, isClean: isClean, isComplete: isComplete)
        }
    }

    public func fit(_ subject: PointerFilter.Subject, device id: UUID? = nil, axis: WheelEvent.Axis? = nil) throws(MeasurementError) -> Fit {
        try MeasurementError.catching {
            let streams = self.streams
            let candidates = devices.filter { device in
                let supported = subject == .tracking ? device.sensor != nil && device.tracking != nil : !device.scrolling.isEmpty
                return supported && (id == nil || id == device.id) && streams[device.id]?.contains { $0.contains { $0.moves(subject) } } == true
            }
            let device = try Failure.require(candidates.count == 1 ? candidates.first : nil, or: .unmatched)
            let activity = try device.activity(streams[device.id, default: []])
            switch subject {
            case .tracking:
                let sensor = try Failure.require(activity.sensor, or: .missingCalibration)
                let transfer = try Failure.require(device.tracking, or: .missingTransfer(subject))
                let curve = try SpeedDistribution(activity.tracking).fit(CurveCalibration(tracking: sensor, through: transfer)) { speed throws(PointerError) in
                    try PointerError.require(sensor.reading(at: speed, using: transfer).gain, or: .missingDensity)
                }
                return Fit(run: self.id, device: device.id, subject: subject, axis: nil, isComplete: isComplete, curve: curve)
            case .scrolling:
                let axes = axis.map { [$0] } ?? WheelEvent.Axis.allCases
                let axis = try Failure.require(axes.first { device.scrolling[$0] != nil && activity.scrolling[$0]?.isEmpty == false }, or: .missingTransfer(subject))
                let transfer = try Failure.require(device.scrolling[axis], or: .missingTransfer(subject))
                let curve = try SpeedDistribution(activity.scrolling[axis, default: []]).fit(CurveCalibration(wheel: transfer, pointsPerLine: device.pointsPerLine)) { speed throws(PointerError) in
                    try transfer.reading(at: speed).steady.lines * device.pointsPerLine
                }
                return Fit(run: self.id, device: device.id, subject: subject, axis: axis, isComplete: isComplete, curve: curve)
            }
        }
    }
}

extension InputCapture.Device {
    fileprivate func compare(
        _ subject: PointerFilter.Subject, stream: [InputCapture.Input], from total: InputCapture.Residual, bounds: InputCapture.Tolerance,
        observed: (Duration) -> (travel: SIMD2<Double>?, scroll: WheelEvent.Quartz?)?
    ) throws(any Error) -> InputCapture.Residual {
        func timed(_ stream: [InputCapture.Input]) -> [(report: InputCapture.Input, elapsed: Duration?)] {
            let gaps = stream.adjacentPairs().map { prior, next in Optional(next.time - prior.time) }
            return zip(stream, chain(CollectionOfOne(Duration?.none), gaps)).map { (report: $0, elapsed: $1) }
        }
        switch subject {
        case .tracking:
            let transfer = try InputCapture.Failure.require(tracking, or: .missingTransfer(subject))
            let isTimed = transfer.reportRate != nil && transfer.fixedMultiplier == 1
            let moves = timed(stream).compactMap { report, elapsed in
                observed(report.time)?.travel.flatMap { travel in elapsed == nil && isTimed ? nil : (counts: SIMD2<Double>(report.counts), elapsed: elapsed, travel: travel) }
            }
            return try moves.reduce(total) { residual, move in
                let expected = try transfer.displacement(for: move.counts, elapsed: move.elapsed)
                let difference = move.travel - expected
                let isShort = hypot(move.counts.x, move.counts.y) < bounds.minimumCounts
                let tolerance = isShort ? hypot(bounds.pointResolution, bounds.pointResolution) : hypot(expected.x, expected.y) * bounds.relativeError
                return residual.including(hypot(difference.x, difference.y), tolerance: tolerance)
            }
        case .scrolling:
            return try WheelEvent.Axis.allCases.reduce(total) { prior, axis in
                let active = stream.filter { $0.wheel[axis.index] != 0 }
                return try timed(active).reduce((history: bounds.history, residual: prior)) { state, sample in
                    let transfer = try InputCapture.Failure.require(scrolling[axis], or: .missingTransfer(subject))
                    let steps = Double(sample.report.wheel[axis.index])
                    let next = try state.history.receiving(bounds.reversedAxes.contains(axis) ? -steps : steps, elapsed: sample.elapsed, curve: transfer)
                    let compared = try observed(sample.report.time)?.scroll.map { actual in
                        try InputCapture.Failure.require(!actual.isContinuous, .continuousWheel)
                        let fields = try next.output.fields(pointsPerLine: pointsPerLine, minimumLines: minimumLines)
                        let sign: Double = actual.isDirectionInvertedFromDevice ? -1 : 1
                        let measured = [Double(actual.lineDelta[axis.index]), Double(actual.pointDelta[axis.index]), actual.fractionalDelta[axis.index]]
                        let errors = zip(measured, [Double(fields.whole), Double(fields.points), fields.fractional]).map { value, expected in abs(value - sign * expected) }
                        return state.residual.including(errors.reduce(0, max), tolerance: bounds.wheelResolution)
                    }
                    return (next.history, compared ?? state.residual)
                }.residual
            }
        }
    }
}
