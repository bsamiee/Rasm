internal import Algorithms
internal import CasePathsCore
internal import Encoding
internal import HIDDevices

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerResponse: Sendable {
    public struct Extent: Equatable, Sendable {
        public let speeds: ClosedRange<Double>
        public let values: ClosedRange<Double>
    }

    public enum Source: Equatable, Sendable {
        case system(index: Double? = nil, isAccelerated: Bool = true)
        case curve(ParametricCurve, isPosted: Bool = false)
    }

    private enum Mode {
        case hand
        case wheel
        case fingers(PointerFilter.Subject)
    }

    public static let slowestSpeed = 0.15
    public static let slowestRate = 0.5
    public static let trackpadGains = 0.4...12

    public let destination: PointerFilter.Destination
    public let pointsPerLine: Double
    public var hardware = PointerHardware()
    public private(set) var measured = PointerMeasurement.Reading()
    public var resolution: Double?
    public var pointsPerMillimeter: Double?
    public var backingScale: Double?
    private var held: [PointerFilter.Subject: HeldSettings<PointerFilter.Snapshot>] = [:]
    private var seeds: [WheelEvent.Axis?: CurveCalibration.Request] = [:]

    public init(_ destination: PointerFilter.Destination, pointsPerLine: Double) throws(PointerError) {
        try Range.positive.check(pointsPerLine)
        (self.destination, self.pointsPerLine) = (destination, pointsPerLine)
    }

    public var isTrackpad: Bool { destination == .trackpad }

    private func mode(of subject: PointerFilter.Subject) -> Mode {
        switch (subject, destination) {
        case (_, .trackpad): .fingers(subject)
        case (.tracking, .mouse), (.tracking, .shared): .hand
        case (.scrolling, .mouse), (.scrolling, .shared): .wheel
        }
    }

    public var minimumLines: Double { 1 / pointsPerLine }
    public var wasReplaced: Bool { hardware.wasReplaced || held.values.contains { reading in reading.replaced != nil } }

    public subscript(subject: PointerFilter.Subject) -> HeldSettings<PointerFilter.Snapshot>? {
        get { held[subject] }
        set { held[subject] = newValue }
    }

    public func system(_ subject: PointerFilter.Subject) -> PointerFilter.Snapshot? { held[subject]?.original }
    public func live(_ subject: PointerFilter.Subject) -> PointerFilter.Snapshot? { held[subject]?.live }
    public func indices(for subject: PointerFilter.Subject, along axis: WheelEvent.Axis = .vertical) throws(PointerError) -> [Double] {
        let snapshot = system(subject)
        let table = try snapshot?.accelerationTable(along: axis)
        let stops = try snapshot?.diagnostic(along: axis)?.algorithm == .table ? table?.rows.map(\.index) : snapshot?.driverCurves?.map(\.index) ?? table?.rows.map(\.index)
        return stops.flatMap { $0.count > 1 ? $0 : nil } ?? subject.systemIndices(for: destination)
    }

    public mutating func receive(_ reading: PointerMeasurement.Reading) throws(PointerError) {
        measured = reading
        let candidates: [(WheelEvent.Axis?, CurveCalibration.Request?)] = try [(nil, trackingSeed()), (.vertical, scrollingSeed(along: .vertical)), (.horizontal, scrollingSeed(along: .horizontal))]
        candidates.forEach { axis, seed in seeds[axis] = seeds[axis] ?? seed }
    }

    // --- [TRANSFERS]

    public func pointerTransfer(at index: Double? = nil, accelerated: Bool = true) throws(PointerError) -> PointerTransfer? {
        try system(.tracking)?.pointerTransfer(systemIndex: index, accelerated: accelerated)
    }

    public func wheelTransfer(along axis: WheelEvent.Axis, at index: Double? = nil) throws(PointerError) -> WheelTransfer? { try system(.scrolling)?.wheelTransfer(along: axis, systemIndex: index) }

    public func model(
        of source: Source, for subject: PointerFilter.Subject, along axis: WheelEvent.Axis = .vertical, usesFineSteps: Bool = false, dpi: Double? = nil
    ) throws(PointerError) -> ResponseModel {
        switch (mode(of: subject), axis, source) {
        case (.hand, _, _), (.fingers(.tracking), _, _): .pointer(try PointerError.require(calibration(dpi: dpi), or: .missingDensity), try pointerTransfer(of: source))
        case (.fingers(.scrolling), _, _):
            .contact(
                try PointerError.require(calibration(dpi: dpi), or: .missingDensity), try PointerError.require(wheelTransfer(along: axis), or: .unsupportedDomain),
                try PointerError.require(wheelTransfer(of: source, along: axis).curve.source.parametric, or: .unsupportedDomain), pointsPerLine: pointsPerLine)
        case (.wheel, .horizontal, .curve(let curve, isPosted: true)):
            .steps(curve, reference: try PointerError.require(subdivision(along: axis, usesFineSteps: usesFineSteps), or: .missingInterval).referenceSpeed)
        case (.wheel, _, _): .wheel(try wheelTransfer(of: source, along: axis), pointsPerLine: pointsPerLine, minimumLines: minimumLines)
        }
    }

    private func pointerTransfer(of source: Source) throws(PointerError) -> PointerTransfer {
        switch source {
        case .system(let index, let isAccelerated): return try PointerError.require(pointerTransfer(at: index, accelerated: isAccelerated), or: .unsupportedDomain)
        case .curve(let curve, _):
            var transfer = try PointerError.require(pointerTransfer(), or: .unsupportedDomain)
            transfer.curve = .parametric(curve)
            return transfer
        }
    }

    private func wheelTransfer(of source: Source, along axis: WheelEvent.Axis) throws(PointerError) -> WheelTransfer {
        switch source {
        case .system(let index, _): return try PointerError.require(wheelTransfer(along: axis, at: index), or: .unsupportedDomain)
        case .curve(let curve, _):
            var transfer = try PointerError.require(wheelTransfer(along: axis), or: .unsupportedDomain)
            transfer.curve = .parametric(curve)
            return transfer
        }
    }

    public func subdivision(along axis: WheelEvent.Axis, usesFineSteps: Bool) throws(PointerError) -> WheelSubdivision? {
        let delivery: WheelSubdivision.Delivery = usesFineSteps ? .eachCount : .wholeSteps
        switch (axis, hardware.thumbwheel, hardware.wheel) {
        case (.horizontal, let sensor?, _): return try WheelSubdivision(stepsPerTurn: Int(sensor.nativeCountsPerTurn), countsPerTurn: Int(sensor.divertedCountsPerTurn), delivery: delivery)
        case (.vertical, _, _) where usesFineSteps && measured.subdivision != nil: return measured.subdivision
        case (.vertical, _, let sensor?):
            let steps = max(1, Int(sensor.ratchetsPerTurn ?? 0))
            return try WheelSubdivision(stepsPerTurn: steps, countsPerTurn: usesFineSteps ? steps * Int(sensor.multiplier) : steps, delivery: delivery)
        default: return try usesFineSteps ? nil : WheelSubdivision(stepsPerTurn: 1, countsPerTurn: 1, delivery: delivery)
        }
    }

    // --- [INDICES]

    public func hasContinuousIndex(for subject: PointerFilter.Subject, isAccelerated: Bool = true) throws(PointerError) -> Bool {
        let table = try pointerTransfer()?.curve.source.table
        return switch mode(of: subject) {
        case .hand: !isAccelerated || table != nil
        case .wheel, .fingers: false
        }
    }

    public func index(
        delivering value: Double, at speed: Double, for subject: PointerFilter.Subject, along axis: WheelEvent.Axis = .vertical, isAccelerated: Bool = true, dpi: Double? = nil, current: Double
    ) throws(PointerError) -> Double {
        let (indices, transfer) = try (indices(for: subject, along: axis), pointerTransfer())
        switch (try hasContinuousIndex(for: subject, isAccelerated: isAccelerated), isAccelerated ? transfer?.curve.source.table : nil) {
        case (false, _):
            return try AccelerationCurve.selection(among: indices, nearest: value, current: current) { index throws(PointerError) in
                try model(of: .system(index: index, isAccelerated: isAccelerated), for: subject, along: axis, dpi: dpi).value(at: speed)
            }.index
        case (true, let (table, _)?):
            let (sensor, target) = try pointsPerCount(delivering: value, dpi: dpi)
            let allowed = try PointerError.require(indices.first, or: .unresolvedDestination(subject))...PointerError.require(indices.last, or: .unresolvedDestination(subject))
            return try sensor.index(in: table, matchingPointsPerCount: target, at: speed, through: pointerTransfer(of: .system(index: current)), allowed: allowed, current: current).encoded.index
        case (true, nil): return try max(pointsPerCount(delivering: value, dpi: dpi).target, PointerError.require(system(subject)?.minimum, or: .unsupportedDomain))
        }
    }

    private func pointsPerCount(delivering gain: Double, dpi: Double?) throws(PointerError) -> (sensor: PointerCalibration, target: Double) {
        let sensor = try PointerError.require(calibration(dpi: dpi), or: .missingDensity)
        return (sensor, try PointerError.require(sensor.pointsPerCount(forGain: gain), or: .missingDensity))
    }

    // --- [CALIBRATION]

    public var calibration: PointerCalibration? { get throws(PointerError) { try calibration() } }

    public func calibration(dpi: Double? = nil) throws(PointerError) -> PointerCalibration? {
        let transfer = try isTrackpad ? pointerTransfer() : nil
        let sensor = hardware.sensors.first.map { sensor in Double(sensor.current) }
        return try (dpi ?? sensor ?? transfer?.resolution ?? resolution).map { dpi throws(PointerError) in
            try PointerCalibration(dpi: dpi, reportRate: measured.reportRate ?? transfer?.reportRate, pointsPerMillimeter: pointsPerMillimeter, backingScale: backingScale)
        }
    }

    public func limits(for subject: PointerFilter.Subject, along axis: WheelEvent.Axis = .vertical) -> CurveCalibration.Limits {
        switch mode(of: subject) {
        case .fingers: .trackpad
        case .hand: .mouse
        case .wheel: .wheel(along: axis, pointsPerLine: pointsPerLine)
        }
    }

    public func wholeValues(
        for subject: PointerFilter.Subject, along axis: WheelEvent.Axis = .vertical, usesFineSteps: Bool = false, dpi: Double? = nil, near value: Double
    ) throws(PointerError) -> (values: [Double], suggestion: Double?) {
        switch mode(of: subject) {
        case .hand:
            let guides = try calibration(dpi: dpi)?.guides() ?? []
            return (guides.map(\.gain), guides.first { guide in guide.pixelsPerCount == 1 }?.gain)
        case .wheel:
            let (steps, base) = (try subdivision(along: axis, usesFineSteps: usesFineSteps), Int(exactly: pointsPerLine))
            let range = try PointerError.require(limits(for: subject, along: axis).low, or: .infeasible)
            let spacing = try base.flatMap { line throws(PointerError) in try steps?.suggestion(near: pointsPerLine, multipleOf: line) } ?? pointsPerLine
            let suggestion = try base.flatMap { line throws(PointerError) in try steps?.suggestion(near: value, multipleOf: line, within: range) }
            return (base == nil ? [] : Array(stride(from: spacing, through: range.upperBound, by: spacing)), suggestion)
        case .fingers: return ([], nil)
        }
    }

    public func curveCalibration(for subject: PointerFilter.Subject, along axis: WheelEvent.Axis = .vertical, usesFineSteps: Bool = false, dpi: Double? = nil) throws(PointerError) -> CurveCalibration?
    {
        let limits = limits(for: subject, along: axis)
        switch (mode(of: subject), axis) {
        case (.wheel, .horizontal):
            return try subdivision(along: axis, usesFineSteps: usesFineSteps).map { steps throws(PointerError) in try CurveCalibration(thumbReference: steps.referenceSpeed, limits: limits) }
        case (.wheel, .vertical), (.wheel, .depth):
            return try wheelTransfer(along: axis).map { transfer throws(PointerError) in try CurveCalibration(wheel: transfer, pointsPerLine: pointsPerLine, limits: limits) }
        case (.fingers(.scrolling), _):
            return try calibration(dpi: dpi).flatMap { sensor throws(PointerError) in
                try wheelTransfer(along: axis).map { transfer throws(PointerError) in try CurveCalibration(scroll: sensor, through: transfer, pointsPerLine: pointsPerLine, limits: limits) }
            }
        case (.hand, _), (.fingers(.tracking), _):
            return try calibration(dpi: dpi).flatMap { sensor throws(PointerError) in
                try pointerTransfer().map { transfer throws(PointerError) in try CurveCalibration(tracking: sensor, through: transfer, limits: limits) }
            }
        }
    }

    public func extent(for subject: PointerFilter.Subject, along axis: WheelEvent.Axis = .vertical) throws(PointerError) -> Extent {
        let limits = limits(for: subject, along: axis)
        let values = try PointerError.require(limits.low, or: .infeasible)
        switch mode(of: subject) {
        case .wheel:
            let fastest = [limits.knee?.upperBound, measured.rates(along: axis).maximum, axis == .vertical ? hardware.releaseRates.last : nil].compactMap(\.self).max()
            return Extent(speeds: Self.slowestRate...max(Self.slowestRate, fastest ?? 0), values: Self.slowestRate...max(Self.slowestRate, values.upperBound))
        case .hand, .fingers:
            let sensor = try PointerError.require(calibration, or: .missingDensity)
            let resolutions = subject == .tracking ? hardware.sensors.first?.resolutions.minAndMax().map { ends in [Double(ends.min), Double(ends.max)] } : nil
            let counts = try (resolutions ?? [sensor.dpi]).map(sensor.countSpeed(dpi:))
            let distribution = subject == .tracking ? measured.speeds : measured.rates(along: axis)
            let fastest = [limits.knee?.upperBound, distribution.maximum].compactMap(\.self) + counts
            let speeds = min(Self.slowestSpeed, counts.min() ?? Self.slowestSpeed)...(fastest.max() ?? Self.slowestSpeed)
            return Extent(speeds: speeds, values: isTrackpad ? Self.trackpadGains : values)
        }
    }

    // --- [SETTINGS]

    public func observed(_ subject: PointerFilter.Subject, along axis: WheelEvent.Axis = .vertical) throws(PointerError) -> ResponseSettings {
        let index = system(subject)?.index
        return switch mode(of: subject) {
        case .hand: ResponseSettings(path: .system, speed: index, isAccelerated: live(.tracking).map { snapshot in !snapshot.isLinear }, curve: seeds[nil], buttonMode: live(.tracking)?.buttonMode)
        case .fingers(.tracking): ResponseSettings(path: .system, speed: index, parameters: try runningParameters(of: .tracking))
        case .fingers(.scrolling): ResponseSettings(path: .system, speed: index, parameters: try runningParameters(of: .scrolling), direction: measured.direction, duration: measured.timeConstant)
        case .wheel: ResponseSettings(path: .system, speed: index, curve: seeds[axis], direction: measured.direction, usesFineSteps: axis == .vertical ? hardware.wheel?.highResolution : nil)
        }
    }

    private func runningParameters(of subject: PointerFilter.Subject) throws(PointerError) -> ParametricCurve? {
        let snapshot = live(subject)
        switch (try snapshot?.diagnostic()?.parameters, snapshot?.index) {
        case (let running?, _): return running
        case (nil, let index?): return try snapshot?.driverCurves.map { rows throws(PointerError) in try ParametricCurve(interpolating: rows, at: index) }
        case (nil, nil): return nil
        }
    }

    private func trackingSeed() throws(PointerError) -> CurveCalibration.Request? {
        switch (isTrackpad, system(.tracking)?.index, try calibration) {
        case (false, let index?, let sensor?):
            let points = try pointerTransfer(at: index, accelerated: false)?.displacement(for: SIMD2(1, 0), elapsed: nil).x
            return points.flatMap(sensor.gain(pointsPerCount:)).flatMap { low in CurveCalibration.Request(low: low, bendingWithin: measured.speeds) }
        default: return nil
        }
    }

    private func scrollingSeed(along axis: WheelEvent.Axis) throws(PointerError) -> CurveCalibration.Request? {
        let rates = measured.rates(along: axis)
        switch (isTrackpad ? nil : rates.median, try wheelTransfer(along: axis)) {
        case (let rate?, let transfer?):
            let model = ResponseModel.wheel(transfer, pointsPerLine: pointsPerLine, minimumLines: minimumLines)
            return CurveCalibration.Request(low: try model.value(at: rate), bendingWithin: rates)
        case (.some, nil), (nil, _): return nil
        }
    }

    // --- [REQUESTS]

    public func curve(
        _ request: CurveCalibration.Request?, for subject: PointerFilter.Subject, along axis: WheelEvent.Axis = .vertical, usesFineSteps: Bool = false
    ) throws(PointerError) -> ParametricCurve {
        let proposal = try PointerError.require(request, or: .missingInterval)
        return try PointerError.require(curveCalibration(for: subject, along: axis, usesFineSteps: usesFineSteps), or: .unsupportedDomain).projecting(.low(proposal.low), from: proposal).encoded()
    }

    public func request(for subject: PointerFilter.Subject, _ settings: ResponseSettings) -> @Sendable (PointerFilter.Snapshot) throws(PointerError) -> PointerFilter.Change? {
        { [self] snapshot throws(PointerError) in
            var response = self
            response[subject] = HeldSettings<PointerFilter.Snapshot>(original: snapshot, live: held[subject]?.live ?? snapshot, replaced: nil)
            return try response.change(for: subject, settings)
        }
    }

    public func change(for subject: PointerFilter.Subject, _ settings: ResponseSettings) throws(PointerError) -> PointerFilter.Change? {
        let choosesAcceleration = subject == .tracking && !isTrackpad && settings.isAccelerated != nil
        switch (settings.path, settings.speed) {
        case (nil, nil) where !choosesAcceleration: return settings.buttonMode.map { PointerFilter.Change(buttonMode: $0) }
        default:
            let merged = try settings.merging(observed(subject))
            let index = try PointerError.require(merged.speed, or: .unresolvedDestination(subject))
            let curves: PointerFilter.Curves =
                switch (mode(of: subject), settings.path) {
                case (.fingers, .custom): .uniform(try PointerError.require(merged.parameters, or: .unsupportedDomain).encoded())
                case (.hand, .custom),
                    (.wheel, .custom) where !settings.requiresPosting:
                    .uniform(try curve(merged.curve, for: subject))
                case (.hand, .system) where merged.isAccelerated == false, (.hand, nil) where merged.isAccelerated == false: .uniform(try linearCurve(at: index))
                case (.hand, _), (.wheel, _), (.fingers, _): .empty
                }
            return PointerFilter.Change(destination: isTrackpad ? .trackpad : subject == .tracking ? .shared : .mouse, index: index, curves: curves, buttonMode: settings.buttonMode)
        }
    }

    private func linearCurve(at index: Double) throws(PointerError) -> ParametricCurve {
        try PointerError.require(pointerTransfer(at: index, accelerated: false)?.curve.source.parametric, or: .unsupportedDomain).encoded()
    }

    public func channel(along axis: WheelEvent.Axis, _ settings: ResponseSettings) throws(PointerError) -> ScrollSession.Channel {
        let isCustom = settings.path == .custom
        let merged = try settings.merging(observed(.scrolling, along: axis))
        let usesFineSteps = isCustom && settings.usesFineSteps == true
        let steps = try PointerError.require(subdivision(along: axis, usesFineSteps: usesFineSteps), or: .missingInterval)
        let parameters = try isCustom ? curve(merged.curve, for: .scrolling, along: axis, usesFineSteps: usesFineSteps) : nil
        let response: WheelMotion.Response =
            switch (axis, parameters) {
            case (.horizontal, let parameters?): .curve(parameters, reference: steps.referenceSpeed)
            case (.vertical, let parameters?), (.depth, let parameters?): .system(try wheelTransfer(of: .curve(parameters), along: axis), pointsPerLine: pointsPerLine, minimumLines: minimumLines)
            case (_, nil): .system(try wheelTransfer(of: .system(index: settings.speed), along: axis), pointsPerLine: pointsPerLine, minimumLines: minimumLines)
            }
        return try ScrollSession.Channel(motion: WheelMotion(steps, response), smoothing: settings.smoothing, direction: merged.direction)
    }
}
